from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys


CASE = re.compile(r"php_(?:attributes|boundaries)/[A-Za-z0-9_-]{1,96}/"
                  r"(?:native|separate)/(?:CursorHoldI?|manual|command)"
                  r"|workflows/[A-Za-z0-9_-]{1,96}/(?:native|fallback)/"
                  r"(?:CursorHoldI?|manual|command|immersive|replace)")
BODY = {"attempt_body", "http_body"}
OUTCOMES = BODY | {"attempt_count", "http_count"}
CORRECTIONS = {"attempt_corrected", "http_corrected"}


def require(condition):
    if not condition:
        raise ValueError()


def unique_object(items):
    obj = dict(items)
    require(len(obj) == len(items))
    return obj


def git(*args):
    return subprocess.check_output(["git", *args], text=True, stderr=subprocess.DEVNULL).strip()


def revisions():
    target, head = os.environ["BASE_SHA"], os.environ["HEAD_SHA"]
    for sha in (target, head):
        require(re.fullmatch("[0-9a-f]{40}", sha))
    require(git("rev-parse", "HEAD") == head)
    require(git("rev-parse", "--is-shallow-repository") == "false")
    base = git("merge-base", "--all", target, head)
    require(re.fullmatch("[0-9a-f]{40}", base))
    return dict(base=base, target=target, candidate=head, tests=head)


def identifiers(values, allowed):
    require(isinstance(values, list))
    result = set(values)
    require(len(values) == len(result) and result <= allowed)
    return result


def failed_cases(cases):
    failed = set()
    for key, cell in cases.items():
        require(CASE.fullmatch(key))
        for field in ("expected", "attempts", "http"):
            require(type(cell[field]) is int and 0 <= cell[field] <= 1_000_000)
        require(key.endswith("/immersive") or cell["expected"] in (0, 1))
        reasons = identifiers(cell["failures"], OUTCOMES)
        require(("attempt_count" in reasons) == (cell["attempts"] != cell["expected"]))
        require(("http_count" in reasons) == (cell["http"] != cell["expected"]))
        if reasons:
            failed.add(key)
    return failed


def summarize(report, code, refs):
    config = report["config"]
    require(config["revisions"] == refs)
    require(config["cache"] is False and config["service"] == "google")
    require(re.fullmatch(r"(0\.[0-9]{1,3}\.[0-9]{1,3})(?:\+v\1)?", config["nvim"]))
    before, after = report["cases"]["base"], report["cases"]["candidate"]
    require(before and before.keys() == after.keys())
    sizes = json.loads(Path("tests/replay/sizes.json").read_text(), object_pairs_hook=unique_object)
    require(sizes.keys() == {"php_attributes", "php_boundaries", "workflows"})
    require(Counter(key.split("/")[0] for key in before) == sizes)
    old, current = failed_cases(before), failed_cases(after)
    require((report["status"], code) == (("fail", 1) if current else ("pass", 0)))
    targets = report["targets"]
    require(targets.keys() == {key for key in after if key.startswith("php_attributes/")})
    require(set(targets.values()) <= {"attribute", "neighbor"})
    attributes = {key for key, target in targets.items() if target == "attribute"}
    violations = {key for key in attributes if after[key]["attempts"] or after[key]["http"]}
    historical = (current & attributes) - violations
    neighbors = targets.keys() - attributes

    diff = report["comparisons"]["base_to_candidate"]
    new, continuing, resolved, review = (
        identifiers(diff[name], after.keys()) for name in ("new", "continuing", "resolved", "review")
    )
    require(new | continuing == current and resolved | continuing == old)
    require(len(new) + len(continuing) + len(resolved) == len(old | current))
    changes = diff["changes"]
    for key, outcomes in changes.items():
        require(key in after)
        allowed = OUTCOMES | CORRECTIONS if after[key]["expected"] > 1 else OUTCOMES
        require(identifiers(outcomes, allowed))
    for key, cell in after.items():
        require(cell["expected"] == before[key]["expected"])
        require((key in review) == (cell["http"] > before[key]["http"]))

    worsened = set()
    for key in continuing:
        previous, now = before[key], after[key]
        reasons = set(now["failures"])
        if (reasons.difference(previous["failures"])
                or now["attempts"] > max(previous["attempts"], now["expected"])
                or key in review
                or BODY.intersection(changes.get(key, []), reasons)):
            worsened.add(key)
    mismatches = {key for key in current if BODY.intersection(after[key]["failures"])}
    blocked = bool(new or worsened or violations)
    groups = [
        ("New", new),
        ("Worsened", worsened),
        ("Resolved", resolved),
        ("Continuing", continuing - worsened),
        ("Passed", violations - old - current),
    ]
    lines = [
        f"{len(after)} cases on Neovim {config['nvim']}",
        "",
        "| New failures | Continuing | Worsened | Resolved | Newly permitted or extra requests | Body mismatches |",
        "|---:|---:|---:|---:|---:|---:|",
        f"| {len(new)} | {len(continuing)} | {len(worsened)} "
        f"| {len(resolved)} | {len(review)} | {len(mismatches)} |",
        "",
        "| Historical-only attribute differences | Neighboring comment failures | Current violations |",
        "|---:|---:|---:|",
        f"| {len(historical)} | {len(current & neighbors)} | {len(violations)} |",
        "",
        "Unchanged replay differences alone do not block CI. CI blocks new or worsened failures "
        "and any attempt or fake HTTP request for an excluded attribute.",
    ]
    if review:
        lines += ["", "Review each increase in fake HTTP requests, including those expected by the tests."]
    if old or current or violations:
        lines += ["", "| Case | Replay outcome | Attempts | Fake HTTP | Failures, base → head "
                  "| Request review | Current contract |",
                  "|---|---|---|---|---|---|---|"]
    for outcome, keys in groups:
        for key in sorted(keys):
            left, right = before[key], after[key]
            request = ""
            if key in review:
                request = "Failure" if key in current or key in violations else "Expected by tests"
            contract = ""
            if key in violations:
                contract = "Current violation (excluded attribute)"
            elif key in historical:
                contract = "Excluded attribute (historical only)"
            elif key in neighbors:
                contract = "Neighboring comment"
            lines.append(
                f"| `{key}` | {outcome} | {left['attempts']} → {right['attempts']} "
                f"| {left['http']} → {right['http']} | {', '.join(left['failures']) or 'pass'} "
                f"→ {', '.join(right['failures']) or 'pass'} | {request} | {contract} |"
            )
    return int(blocked), "\n".join(lines)


def main():
    metadata = ""
    stage = "revision history"
    try:
        refs = revisions()
        metadata = (f"\n\n- Merge base `{refs['base']}`\n- PR head `{refs['candidate']}`"
                    f"\n- Tests `{refs['tests']}`")
        stage = "comparison result"
        run = subprocess.run(
            ["tests/replay/compare", refs["tests"], refs["target"], refs["candidate"]],
            env={key: os.environ[key] for key in ("HOME", "PATH")},
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=300,
        )
        report = json.loads(run.stdout, object_pairs_hook=unique_object)
        status, details = summarize(report, run.returncode, refs)
        require(len(details.encode()) < 1_000_000)
        title = "Regression or current violation" if status else "No regressions"
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError,
            AttributeError, RecursionError):
        status, title, details = 2, "Comparison incomplete", f"Check the {stage}."
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as file:
        print(f"## Translation requests · {title}{metadata}\n\n{details}", file=file)
    return status


if __name__ == "__main__":
    sys.exit(main())
