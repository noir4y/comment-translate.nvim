# comment-translate.nvim

Reply in Japanese. Write tracked documentation in English.

## Scope of work

- Use the request, linked issue and public contract to identify the outcome,
  behavior to preserve and checks that would prove both. Keep reviews read-only
  unless the user requests changes.
- For each proposed fix, ask what would still fail without it. Keep the smallest
  change that meets the goal and fixes regressions caused by the PR, including
  those in other callers. Leave independent improvements for separate work.
- If the same failure recurs, test the assumption behind the fixes. Before
  adding another exception, cache or state transition, check whether removing
  or simplifying part of the PR would meet the same requirements. Preserve
  required behavior and regression tests.
- Re-review the latest changes, affected callers and open findings. Stop when
  the agreed checks pass and the in-scope findings are resolved. Report any
  blockers. Reopen settled decisions only for new evidence, changed requirements
  or an explicit request. Keep case history in tests or the PR.

## Code Review Rules

- Verify the target branch and revision. Compare the PR with its merge base
  and include local changes when requested. Report only a missed acceptance
  criterion or a defect the PR introduces, makes reachable or worsens.
  Cite the affected line and show how the change or omission causes an
  observable failure, using a reproduction or a concrete code path. Group
  cases with one cause into one finding.
- Omit unrelated defects, speculative extensions and style advice. Reserve
  serious unrelated privacy or data-loss risks for a private handoff to the
  user. A review can end with zero findings.
- For changes affecting translation, flag any path that can send disabled,
  unintended or extra text, or use the wrong provider. Trace the validated
  target to the actual request. Explicit selection is independent of hover
  filters. Immersive mode translates comments only.
- For changes to deferred work or UI ownership, check that stale callbacks
  cannot send new requests, apply results to changed text, overwrite edits or
  close a window repurposed by the user. Already dispatched requests may finish.

## Implementation safeguards

- Support Neovim 0.10+ and Lua 5.1. Keep plugin loading lightweight and defer
  timers, autocmds and translation until setup. Use existing dependencies.
- Keep secrets, personal data and source text out of argv, logs, diagnostics,
  persistent storage and test output. Pass curl config via stdin with `--config -`.
  Keep the translation cache in memory and isolated by service and settings.
- Keep public behavior and privacy guidance consistent across both guides.
  Use `README.md` for getting started and common workflows. Keep detailed
  options, behavior and limitations in `doc/comment-translate.txt`.
  Update only the affected sections. Run `make docs` after help changes.
- Before an authorized GitHub write, verify the login with the writing client
  (`gh api user --jq .login` for gh). Stop unless it is `noir4y`. Verify the
  returned author after creation.

## Verification

Use the Make targets in [Development](README.md#development) and
`.github/workflows/ci.yml` in place of generic script commands.

- Reproduce a bug on the affected revision and check the same case after the
  fix alongside a working neighbor. Compare the merge base when origin matters.
- For request changes, use synthetic input and a fake `plenary.job`. Never call
  real translation services in tests. With caching off, verify zero translation
  attempts and zero HTTP requests for excluded text. For allowed text, check
  the exact body and request count at both boundaries without printing payloads.
- For parser changes, check first use with real parsers, relevant injections
  and fallback configurations. Include multibyte text when ranges change.
- For code changes, start with the affected spec, then run `make fmt-check`,
  `make lint` and `make test-real-parsers` before handoff.
  Skipped cases are unverified. For documentation alone, check the affected
  instructions, links or commands. Report evidence and remaining limits briefly.

### Hover regression checks

| Rule | Enforced by |
| --- | --- |
| Reuse a translation only for the same source, text and settings. Revalidate the request after closing the previous popup. | `tests/setup_spec.lua` covers manual refresh, filetype changes, `setup()` during `WinClosed` and cursor movement during `BufWipeout`. |
| Display manual translations requested inside the popup without associating them with the document that regains focus. | `tests/setup_spec.lua` exercises both manual entry points with identical text in the popup and the document. |
| Exclude a live popup from automatic translation even after edits or replacement. | `tests/setup_spec.lua` checks attempts and HTTP requests after `WinScrolled` and `BufWipeout`, then verifies explicit translation and edited splits. |
| Preserve embedded NUL bytes when comparing targets or building cache keys. | `utils.content_hash` encodes values before hashing. `tests/setup_spec.lua` and `tests/cache_spec.lua` cover both cache modes and distinct suffixes on Neovim 0.10+. |
| Recheck placement even when reusing a result. Preserve user edits and repurposed windows. | `tests/setup_spec.lua` covers scrolling, folding and edits. `tests/hover_scroll_spec.lua` covers concealed text and conversion to a split. |
