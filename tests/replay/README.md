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
either step. The second checks the [workflow fixtures](workflows.lua)
against the working tree and tests the comparison logic. The Python tests
check the CI summary and exit status.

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
Check the IDs in each group even when the total number of failures falls.

JSON on stdout records the resolved commits, Neovim version, parser and
query revisions, and the following results.

- `cases` groups outcomes by `base`, optional `before`, and `candidate`.
  Each key combines the suite, case ID, parser profile, and entry point.
  Compare `attempts` and `http` to `expected` for each case.
- `comparisons` lists failed case IDs by transition, requests to review,
  and changes to counts and bodies. The runner disables caching, uses
  fake jobs for Google, and compares exact bodies in memory. Each
  `attempt_body` or `http_body` failure means a body differs at its
  position in the batch. A count failure identifies missing or extra work.
  In `changes`, `attempt_corrected` and `http_corrected` mark a partial
  fix. Only corrected bodies changed, but another mismatch remains.

| Exit | Status | Meaning |
| --- | --- | --- |
| 0 | `pass` | The candidate passed, even if an older revision failed. |
| 1 | `fail` | At least one candidate case failed. |
| 2 | `incomplete` | Check the reported stage for missing history, dependencies, missing or duplicate cases, pending tests, or runner errors. |

The 388 PHP attribute and tag boundary checks preserve the expectations
from [#32](https://github.com/noir4y/comment-translate.nvim/pull/32).
Some expect hover to send text that current PHP detection skips. A local
comparison can therefore exit with 1 even when `make test-real-parsers`
passes. [CI](../../README.md#request-comparison-in-pull-requests) blocks
new failures, worsening failures, and incomplete comparisons.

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
`before`. The candidate passes.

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
