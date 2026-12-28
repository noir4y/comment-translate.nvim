# Compare translation requests across revisions

## Run focused checks

Run these commands at the repository root. The strict suite uses pinned
parsers. The tests use synthetic buffers and a fake `plenary.job`.

```sh
make test-real-parsers FILE=tests/workflows_spec.lua
make test-real-parsers FILE=tests/replay_spec.lua
python3 -I .github/scripts/test_request_summary.py
```

The first spec runs default mappings and editor events in headless Neovim.
It controls hover dispatch and job completion so edits can occur before
either step. The second checks the [workflow fixtures](workflows.lua) and
[PHP attribute cases](php_attributes.lua) against the working tree. It
requires silence inside attributes and the exact comment after each
button. The Python tests check the CI summary and exit status.

| Workflow | Existing specs in `tests/` | Focused checks |
| --- | --- | --- |
| Automatic and manual hover | `parser_php_requests_spec.lua`, `parser_targets_spec.lua`, `autocmds_spec.lua` | PHP recovery, injected JavaScript, and fallback with each target on and off. Move or edit before dispatch. Check the popup. |
| Immersive | `async_results_spec.lua`, `commands_spec.lua` | Check comment order, skip strings, verify inline text, and stop a refreshed batch after an edit. |
| Visual replacement | `commands_spec.lua` | Send only the selected characters or rectangle with both hover targets off. Preserve a later edit. |
| Setup, providers, and cache | `setup_spec.lua`, `cache_spec.lua`, `google_spec.lua`, `llm_spec.lua` | Switch between Google and Ollama, discard a late reply, and check reuse separately with caching enabled. |

## Compare commits

Run `make deps` once from the repository root. Use only trusted local
commits. The command runs their Lua code in separate Neovim processes.
It reads committed files into a temporary directory and leaves the branch
and working tree unchanged. After setup, the comparison runs offline.

```sh
tests/replay/compare HEAD main HEAD > /tmp/requests.json
```

The arguments select the test revision, target branch, and candidate, in
that order. The command runs the test revision's fixtures against the merge
base of the target and candidate, then the candidate. Set `NVIM`,
`TEST_DEPS_DIR`, or `PLENARY_DIR` to override the test defaults.

To include the revision before a fix, pass it explicitly. This example
compares the three commits from [#40](https://github.com/noir4y/comment-translate.nvim/pull/40)
using the tests in `HEAD`.

```sh
tests/replay/compare HEAD 1cffae2 705db9e --pre-fix 99f7615 > /tmp/requests.json
```

## Read the results

The report on stderr lists new, continuing, and resolved failures for each
pair. Counts show translation attempts and fake HTTP requests. `REVIEW`
marks an increase in requests, even when the change fixes a failure.
Compare case IDs even when the failure totals match.

JSON on stdout records the resolved commits, Neovim version, parser and
query revisions, and the following results.

- `cases` groups outcomes by `base`, optional `before`, and `candidate`.
  Each key combines the suite, case ID, parser profile, and entry point.
  Compare `attempts` and `http` to `expected` for each case.
- `targets` maps each `php_attributes` key to `attribute` or `neighbor`.
  The checkout supplies these labels even when you select older fixtures.
- `comparisons` lists failed case IDs by transition, requests to review,
  and changes to counts and bodies. The runner disables caching, uses
  fake jobs for Google, and compares exact bodies in memory. Each
  `attempt_body` or `http_body` failure means a body differs at its
  position in the batch. A count failure identifies missing or extra work.
  In `changes`, `attempt_corrected` and `http_corrected` mark a partial
  fix. Only corrected bodies changed, but another mismatch remains.

| Exit | Status | Result against the selected fixtures |
| --- | --- | --- |
| 0 | `pass` | The candidate passed, even if an older revision failed. |
| 1 | `fail` | At least one candidate case failed. |
| 2 | `incomplete` | Check the reported stage for missing history, dependencies, missing or duplicate cases, pending tests, or runner errors. |

### Check historical PHP differences

The PHP attribute and tag boundary cases preserve the expectations from
[#32](https://github.com/noir4y/comment-translate.nvim/pull/32). The local
exit code follows the selected fixtures. Check the current PHP rules
separately, even when the candidate passes those fixtures.

Run the [#69](https://github.com/noir4y/comment-translate.nvim/issues/69)
comparison with both tags available.

```sh
tests/replay/compare v1.0.15 v1.0.14 v1.0.15 > /tmp/requests.json
```

On Neovim 0.13.0 both revisions fail the same 50 of 480 cases. The command
exits with 1. All 50 cases expected one attempt and one request but saw
neither.

| Target | Cases | How to read the difference |
| --- | ---: | --- |
| Inside an HTML attribute | 26 | Hover correctly skips the attribute, including at two insertion points. Any attempt or request here violates the current rules. |
| HTML comment after a button | 24 | Hover missed an eligible comment. After [#68](https://github.com/noir4y/comment-translate.nvim/issues/68), each comment should appear once at both boundaries. Review the increase. |

The other 58 attribute cases already expect silence.
[CI](../../README.md#request-comparison-in-pull-requests) allows unchanged
differences because it checks for new or worsening failures. It also blocks
incomplete comparisons and any candidate that tries to translate an
excluded attribute, even if the historical report calls the case resolved.

## Reproduce past regressions

To check [#49](https://github.com/noir4y/comment-translate.nvim/issues/49),
compare the parent of the fix with the merge commit.

```sh
tests/replay/compare HEAD 50c9a5a 8b9be0c > /tmp/requests.json
```

Find `workflows/php-xml-comment-enabled/native/immersive` under
`resolved`. The base sends no comments. The candidate sends both comments
in order. The historical PHP attribute failures still give exit 1.
The #40 example above shows how a regression can go unnoticed in the
totals. It resolves 136 tag boundary failures but introduces 18 failures
in the workflow suite.

To reproduce [#35](https://github.com/noir4y/comment-translate.nvim/issues/35),
use the history of #32. If the commits are missing, fetch them with
`git fetch origin refs/pull/32/head` during setup. The following comparison
shows 136 resolved and 128 new tag boundary failures between `base` and
`before`. The candidate passes the historical fixtures but sends text
from attributes that hover now excludes.

```sh
tests/replay/compare HEAD main a1e891d --pre-fix 81e62fb > /tmp/requests.json
```

## Add a workflow case

1. Derive the expected text from the [README](../../README.md#usage)
   and [Vim help](../../doc/comment-translate.txt). Pair an allowed case
   with an exclusion that changes one condition.
2. Add a synthetic fixture to [workflows.lua](workflows.lua). Give it a
   stable ID without source text. Set `lines`, the one-based `row`, the
   cursor marker `at`, and `targets`. The default flows run both automatic
   events, manual hover, and the command. Set `flows` for `immersive` or
   `replace`. For replacement, supply Visual motions in `keys`.
3. Set `expect` to `false` for zero attempts and requests, a string for one,
   or an ordered list of strings for a batch. A function can select the
   expectation by profile and flow. Keep payloads out of diagnostics.
4. Update the `workflows` count in [sizes.json](sizes.json). Count one
   case per ID, profile, and flow. The runner and CI both check the count.
5. Run the focused checks. Commit the fixtures before using `HEAD` as
   the test revision.
