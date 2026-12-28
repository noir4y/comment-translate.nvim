import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().with_name("request_summary.py")
EXCLUDED = "php_boundaries/implicit-close-blocked/native/manual"
CONTROL = "php_boundaries/implicit-close-preceding/separate/CursorHold"
ATTRIBUTE = "php_attributes/actual-line-comment-at-insertion-EOL/separate/CursorHoldI"
NEIGHBOR = "php_attributes/unquoted-onclick-neighbor/native/command"
BATCH = "workflows/php-xml-comment-enabled/native/immersive"
BLOCK = "workflows/visual-block/native/replace"


def outcome(expected, count, *failures):
    return dict(expected=expected, attempts=count, http=count, failures=failures)


class RequestSummary(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.summary = self.root / "summary"
        self.env = {"PATH": os.environ["PATH"], "HOME": directory.name}
        self.git("init", "-q")
        self.base = self.commit("common ancestor")
        self.target = self.commit("target moved")
        self.git("checkout", "-q", "--detach", self.base)
        self.head = self.commit("PR head")
        self.env.update(BASE_SHA=self.target, HEAD_SHA=self.head,
                        GITHUB_STEP_SUMMARY=str(self.summary))
        runner = self.root / "tests/replay/compare"
        runner.parent.mkdir(parents=True)
        runner.write_text("""#!/bin/sh
set -eu
test -z "${GITHUB_STEP_SUMMARY-}${SECRET-}"
test "$*" = "$(cat expected)"
test ! -f invoked
touch invoked
echo 'private diagnostic' >&2
cat report.json
exit "$(cat status)"
""")
        runner.chmod(0o700)
        runner.with_name("sizes.json").write_text(json.dumps({
            "php_boundaries": 2, "php_attributes": 2, "workflows": 3,
        }))
        (self.root / "expected").write_text(f"{self.head} {self.target} {self.head}")
        self.env["SECRET"] = "private"
        self.diff = dict(new=[], continuing=[], resolved=[], review=[], changes={})
        self.old = {
            EXCLUDED: outcome(0, 0), CONTROL: outcome(1, 1),
            ATTRIBUTE: outcome(0, 0), NEIGHBOR: outcome(1, 1),
            "workflows/plain-string-disabled/fallback/manual": outcome(0, 0),
            BATCH: outcome(2, 2), BLOCK: outcome(1, 1),
        }
        self.new = self.old.copy()
        self.revisions = dict(base=self.base, target=self.target,
                              candidate=self.head, tests=self.head)
        self.report = dict(
            status="pass",
            config=dict(revisions=self.revisions, nvim="0.13.0", cache=False, service="google"),
            targets={ATTRIBUTE: "attribute", NEIGHBOR: "neighbor"},
            cases=dict(base=self.old, candidate=self.new),
            comparisons=dict(base_to_candidate=self.diff),
        )

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, env=self.env,
                                       stderr=subprocess.DEVNULL, text=True).strip()

    def commit(self, message):
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                 "commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def check_job(self, status, *, output=None, code=None):
        if code is None:
            code = {"pass": 0, "fail": 1, "incomplete": 2}[self.report["status"]]
        (self.root / "status").write_text(str(code))
        (self.root / "report.json").write_text(
            json.dumps(self.report) if output is None else output)
        result = subprocess.run([sys.executable, "-I", str(SCRIPT)], cwd=self.root,
                                env=self.env, capture_output=True)
        self.assertEqual(result.returncode, status)
        self.assertEqual(len(result.stdout) + len(result.stderr), 0)
        summary = self.summary.read_text()
        self.assertFalse("private" in summary)
        if status == 2:
            self.assertIn("incomplete", summary.lower())
        return summary

    def test_unavailable_history(self):
        self.env["BASE_SHA"] = "0" * 40
        self.check_job(2)
        self.assertFalse((self.root / "invoked").exists())

    def test_checkout_must_be_the_event_head(self):
        self.env["GITHUB_SHA"] = self.commit("synthetic checkout")
        self.check_job(2)
        self.assertFalse((self.root / "invoked").exists())

    def test_clean(self):
        self.report["diagnostic"] = "private"
        summary = self.check_job(0)
        self.assertIn(self.base, summary)
        self.assertNotIn(self.target, summary)
        self.assertEqual(summary.count(self.head), 2)
        self.assertNotIn("pre-fix", summary.lower())
        self.assertIn("No regressions", summary)

    def test_official_neovim_release_build(self):
        self.report["config"]["nvim"] = "0.13.0+v0.13.0"
        self.assertIn("Neovim 0.13.0+v0.13.0", self.check_job(0))

    def test_mismatched_release_tag(self):
        self.report["config"]["nvim"] = "0.13.0+v0.12.0"
        self.check_job(2)

    def test_arbitrary_build_metadata(self):
        self.report["config"]["nvim"] = "0.13.0+private"
        self.check_job(2)

    def test_expected_request_resolves_a_failure(self):
        self.old[CONTROL] = outcome(1, 0, "attempt_count", "http_count")
        self.diff.update(resolved=[CONTROL], review=[CONTROL],
                         changes={CONTROL: ["attempt_count", "http_count"]})
        summary = self.check_job(0)
        self.assertIn(f"`{CONTROL}` | Resolved | 0 → 1 | 0 → 1", summary)
        self.assertIn("Expected by tests", summary)

    def test_unchanged_silence_distinguishes_attributes_from_neighboring_comments(self):
        self.report["status"] = "fail"
        for key in (ATTRIBUTE, NEIGHBOR):
            self.old[key] = self.new[key] = outcome(1, 0, "attempt_count", "http_count")
        self.diff.update(continuing=[ATTRIBUTE, NEIGHBOR])
        summary = self.check_job(0)
        self.assertIn("Historical-only attribute differences | Neighboring comment failures", summary)
        self.assertIn("| 1 | 1 | 0 |", summary)
        self.assertIn("Unchanged replay differences alone do not block CI", summary)
        self.assertIn("Excluded attribute (historical only)", summary)

    def test_excluded_attribute_resolves_historical_failure_but_blocks_ci(self):
        self.old[ATTRIBUTE] = outcome(1, 0, "attempt_count", "http_count")
        self.new[ATTRIBUTE] = outcome(1, 1)
        self.diff.update(resolved=[ATTRIBUTE], review=[ATTRIBUTE],
                         changes={ATTRIBUTE: ["attempt_count", "http_count"]})
        summary = self.check_job(1)
        self.assertIn(f"`{ATTRIBUTE}` | Resolved | 0 → 1 | 0 → 1", summary)
        self.assertIn("| Failure | Current violation (excluded attribute) |", summary)
        self.assertNotIn("Expected by tests", summary)

    def test_verified_neighbor_is_reviewed_without_blocking(self):
        self.old[NEIGHBOR] = outcome(1, 0, "attempt_count", "http_count")
        self.diff.update(resolved=[NEIGHBOR], review=[NEIGHBOR],
                         changes={NEIGHBOR: ["attempt_count", "http_count"]})
        summary = self.check_job(0)
        self.assertIn(f"`{NEIGHBOR}` | Resolved | 0 → 1 | 0 → 1", summary)
        self.assertIn("| Expected by tests | Neighboring comment |", summary)

    def test_excluded_attribute_blocks_even_when_both_revisions_pass(self):
        self.old[ATTRIBUTE] = self.new[ATTRIBUTE] = outcome(1, 1)
        summary = self.check_job(1)
        self.assertIn(ATTRIBUTE, summary)
        self.assertIn("Current violation (excluded attribute)", summary)

    def test_excluded_attempt_without_http_blocks_ci(self):
        self.report["status"] = "fail"
        self.old[ATTRIBUTE] = outcome(1, 0, "attempt_count", "http_count")
        self.new[ATTRIBUTE] = dict(expected=1, attempts=1, http=0, failures=["http_count"])
        self.diff.update(continuing=[ATTRIBUTE], changes={ATTRIBUTE: ["attempt_count"]})
        self.assertIn("Current violation (excluded attribute)", self.check_job(1))

    def test_excluded_http_without_attempt_blocks_ci(self):
        self.report["status"] = "fail"
        self.old[ATTRIBUTE] = self.new[ATTRIBUTE] = dict(
            expected=1, attempts=0, http=1, failures=["attempt_count"])
        self.diff.update(continuing=[ATTRIBUTE])
        self.assertIn("Current violation (excluded attribute)", self.check_job(1))

    def test_missing_target(self):
        del self.report["targets"][ATTRIBUTE]
        self.check_job(2)

    def test_unknown_target(self):
        self.report["targets"][ATTRIBUTE] = "private"
        self.check_job(2)

    def test_new_request_and_changed_body_fail(self):
        self.report["status"] = "fail"
        self.new[EXCLUDED] = outcome(0, 1, "attempt_count", "http_count")
        self.new[CONTROL] = outcome(1, 1, "http_body")
        self.diff.update(new=[EXCLUDED, CONTROL], review=[EXCLUDED],
                         changes={EXCLUDED: ["attempt_count", "http_count"], CONTROL: ["http_body"]})
        summary = self.check_job(1)
        for label in ("New failures", "Newly permitted", "Body mismatches", "http_body"):
            self.assertIn(label, summary)
        self.assertIn("| 2 | 0 | 0 | 0 | 1 | 1 |", summary)
        self.assertIn(f"`{EXCLUDED}` | New | 0 → 1 | 0 → 1", summary)
        self.assertIn(f"`{CONTROL}` | New | 1 → 1 | 1 → 1", summary)

    def test_new_batch_failure_blocks_two_recoveries(self):
        self.report["status"] = "fail"
        for key in (CONTROL, BLOCK):
            self.old[key] = outcome(1, 1, "attempt_body")
        self.new[BATCH] = outcome(2, 2, "http_body")
        self.diff.update(new=[BATCH], resolved=[CONTROL, BLOCK],
                         changes={BATCH: ["http_body"], CONTROL: ["attempt_body"],
                                  BLOCK: ["attempt_body"]})
        summary = self.check_job(1)
        self.assertIn(f"`{BATCH}` | New | 2 → 2 | 2 → 2", summary)
        self.assertIn("| 1 | 0 | 0 | 2 | 0 | 1 |", summary)

    def test_extra_request_in_a_continuing_batch_failure_blocks_ci(self):
        self.report["status"] = "fail"
        self.old[BATCH] = outcome(2, 3, "attempt_count", "http_count")
        self.new[BATCH] = outcome(2, 4, "attempt_count", "http_count")
        self.diff.update(continuing=[BATCH], review=[BATCH],
                         changes={BATCH: ["attempt_count", "http_count"]})
        self.assertIn(f"`{BATCH}` | Worsened", self.check_job(1))

    def test_partial_batch_correction_is_not_a_regression(self):
        self.report["status"] = "fail"
        self.old[BATCH] = self.new[BATCH] = outcome(2, 2, "attempt_body", "http_body")
        self.diff.update(continuing=[BATCH], changes={BATCH: ["attempt_corrected", "http_corrected"]})
        self.assertIn(f"`{BATCH}` | Continuing", self.check_job(0))

    def test_continuing_failure_without_regression(self):
        self.report["status"] = "fail"
        self.old[CONTROL] = self.new[CONTROL] = outcome(1, 0, "attempt_count", "http_count")
        self.diff["continuing"] = [CONTROL]
        summary = self.check_job(0)
        self.assertIn(f"`{CONTROL}` | Continuing", summary)

    def test_continuing_failure_can_get_worse(self):
        self.report["status"] = "fail"
        self.old[CONTROL] = outcome(1, 0, "attempt_count", "http_count")
        self.new[CONTROL] = outcome(1, 1, "http_body")
        self.diff.update(continuing=[CONTROL], review=[CONTROL],
                         changes={CONTROL: ["attempt_count", "http_count"]})
        self.assertIn(f"`{CONTROL}` | Worsened", self.check_job(1))

    def test_changed_incorrect_body_is_visible_even_with_the_same_failure(self):
        self.report["status"] = "fail"
        self.old[CONTROL] = self.new[CONTROL] = outcome(1, 1, "http_body")
        self.diff.update(continuing=[CONTROL], changes={CONTROL: ["http_body"]})
        self.assertIn(f"`{CONTROL}` | Worsened", self.check_job(1))

    def test_fixing_one_body_mismatch_does_not_worsen_the_other(self):
        self.report["status"] = "fail"
        self.old[CONTROL] = outcome(1, 1, "attempt_body", "http_body")
        self.new[CONTROL] = outcome(1, 1, "http_body")
        self.diff.update(continuing=[CONTROL], changes={CONTROL: ["attempt_body"]})
        self.assertIn("No regressions", self.check_job(0))

    def test_invalid_json(self):
        self.check_job(2, output="private diagnostic")

    def test_duplicate_json_key(self):
        self.check_job(2, output='{"status":"fail",' + json.dumps(self.report)[1:])

    def test_missing_review_entry(self):
        self.old[CONTROL] = outcome(1, 0, "attempt_count", "http_count")
        self.diff.update(resolved=[CONTROL], changes={CONTROL: ["attempt_count", "http_count"]})
        self.check_job(2)

    def test_count_cannot_contradict_a_pass(self):
        self.new[EXCLUDED] = outcome(0, 1)
        self.check_job(2)

    def test_count_cannot_be_a_boolean(self):
        self.new[EXCLUDED] = outcome(0, False)
        self.check_job(2)

    def test_wrong_revision(self):
        self.revisions["base"] = self.target
        self.check_job(2)

    def test_incomplete(self):
        self.report["status"] = "incomplete"
        self.check_job(2)

    def test_exit_disagrees_with_result(self):
        self.check_job(2, code=1)

    def test_missing_case(self):
        del self.new[CONTROL]
        self.check_job(2)

    def test_case_missing_on_both_sides(self):
        del self.old[BATCH], self.new[BATCH]
        self.check_job(2)

    def test_multiple_expected_requests_outside_immersive(self):
        self.old[BLOCK] = self.new[BLOCK] = outcome(2, 2)
        self.check_job(2)

    def test_unsafe_identifier(self):
        key = "php_boundaries/private\n# heading/native/manual"
        for cases in (self.old, self.new):
            cases[key] = cases.pop(EXCLUDED)
        self.check_job(2)

    def test_unsafe_identifier_in_workflows(self):
        key = "workflows/private\n# heading/native/replace"
        for cases in (self.old, self.new):
            cases[key] = cases.pop(BLOCK)
        self.check_job(2)

    def test_unsafe_failure(self):
        self.new[CONTROL] = outcome(1, 1, "private")
        self.diff["new"] = [CONTROL]
        self.report["status"] = "fail"
        self.check_job(2)


if __name__ == "__main__":
    unittest.main()
