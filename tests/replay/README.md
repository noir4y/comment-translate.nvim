# Compare translation requests across revisions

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

JSON on stdout records the resolved commits, Neovim version, parser and
query revisions, and the following results.

- `cases` groups outcomes by `base`, optional `before`, and `candidate`.
  Each key combines the suite, case ID, parser profile, and entry point.
  Compare `attempts` and `http` to `expected` for each case.
- `comparisons` lists failed case IDs by transition, requests to review,
  and changes to counts and bodies. The runner disables caching, uses a
  fake `plenary.job`, and compares exact bodies in memory.

| Exit | Status | Meaning |
| --- | --- | --- |
| 0 | `pass` | The candidate passed, even if an older revision failed. |
| 1 | `fail` | At least one candidate case failed. |
| 2 | `incomplete` | Check the reported stage for missing history, dependencies, missing or duplicate cases, pending tests, or runner errors. |

The 388 PHP attribute and tag boundary checks preserve the expectations
from [#32](https://github.com/noir4y/comment-translate.nvim/pull/32).
Some expect hover to send text that current PHP detection skips. The #40
example therefore exits with 1 even when `make test-real-parsers` passes.

To reproduce [#35](https://github.com/noir4y/comment-translate.nvim/issues/35),
use the history of #32. If the commits are missing, fetch them with
`git fetch origin refs/pull/32/head` during setup. The following comparison
shows 136 resolved and 128 new tag boundary failures between `base` and
`before`. The candidate passes.

```sh
tests/replay/compare HEAD main a1e891d --pre-fix 81e62fb > /tmp/requests.json
```

Register new suites with their expected case counts in [matrix.lua](matrix.lua).
Use stable IDs without source text. Run `make test-file FILE=tests/replay_spec.lua`
to test the comparison logic.
