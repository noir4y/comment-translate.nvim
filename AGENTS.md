# comment-translate.nvim

Reply in Japanese. Write tracked documentation in English.

## Scope of work

- Derive the expected behavior and checks from the request, linked issue and
  public contract. Include existing behavior that callers rely on.
- For each proposed fix, ask what would still fail without it. Keep the smallest
  change that meets the goal and fixes regressions caused by the PR, including
  those in other callers. Leave independent improvements for separate work.
- If the same failure recurs, test the assumption behind the fixes. Before
  adding another exception, cache or state transition, check whether removing
  or simplifying part of the PR would meet the same requirements. Preserve
  required behavior and regression tests.
- Stop when the agreed checks pass and the in-scope findings are resolved.
  Report blockers and unverified cases. Keep regression cases in tests and
  decision history in the PR. Reopen settled decisions only for new evidence,
  changed requirements or an explicit request.

## Code Review Rules

- Keep reviews read-only unless the user requests changes. Verify the target
  branch and revision. Compare the PR with its merge base and include local
  changes when requested.
- Report only a missed acceptance criterion or a defect the PR introduces,
  makes reachable or worsens.
  Cite the affected line and show how the change or omission causes an
  observable failure, using a reproduction or a concrete code path. Group
  cases with one cause into one finding.
- After addressing feedback, get an independent review of the latest changes,
  affected callers and open findings. Identify the revision and local changes
  reviewed. Recheck each finding against its original trigger before closing it.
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

### PHP recovery checks

For a new boundary case, use the same input and expected requests with a
clean prefix, XML and an earlier error. Derive the expectation from PHP
and the target settings. A clean prefix can also misclassify text.

| Rule | Enforced by `tests/parser_php_requests_spec.lua` |
| --- | --- |
| Resolve PHP insertion hover on the tree that owns the cursor before applying target settings. | At the end of a comment in an interpolation, both original and recovered PHP send only the enabled comment or nothing. Editing between the two keeps disabled comments silent and a real multiline string eligible. |
| Verify a PHP restart from the source through the close. | After XML, a syntax error or a clean prefix, valid restarts send the exact target once. Invalid openers, unfinished literals and compiler stops produce zero attempts and requests. |
| Verify heredoc and nowdoc ends against the source. | A label after Unicode whitespace leaves the apparent comment silent. A real terminator, including one after CR, restores the next comment once. Check repeated false labels with shortened markers both inside and outside the body. An unfinished body never permits a restart. |
| Preserve complete statements across template tags. | Braces, nested blocks and alternative syntax spanning markup retain the enabled comment or string once, including a comment before a later branch error. |
| Repair every shortened line comment, regardless of marker. | Repeated CR endings and mixed hash and slash comments send only the later real target. An omitted tail also excludes any nested string spanning it. |
| Keep the same targets when only markup after a line-comment close changes. | Changing the following text to emoji, HTML or an empty line preserves the next comment. Hover and immersive checks also verify earlier comments and exclude disabled strings. |
| Reject markup from a stale PHP tree after recovery. | A real HTML comment after a normal close sends once. Apparent markup inside an unfinished string or after a compiler stop sends nothing. |
| Verify individual targets inside a recovered expression. | Hover sends the inner key and following literal separately. Complete nested literals retain their normal extraction, including quoted fragments in nowdocs. |
| Reject a false comment without splitting a valid string. | Heredoc prose stays silent as a comment across edits. Hover still sends the complete enclosing string. Braced expressions send actual comments bounded by CR, LF or a closing tag. |
| Bound PHP hover work on both successful and failed recovery. | Adjacent comments bound child visits on first and repeated hover. CR-separated omissions bound substring copies. Check reads and parser input for repeated errors before and after a tag, nested blocks and hidden tags while retaining the next comment exactly once. |

## Verification

Use the Make targets in [Development](README.md#development) and
[CI](.github/workflows/ci.yml) in place of generic script commands.

- Reproduce a bug on the affected revision. Add a regression test that fails
  there and passes after the fix. Check a working neighbor that differs in
  one relevant condition. Compare the merge base when origin matters.
- For request changes, use synthetic input and a fake `plenary.job`. Never call
  real translation services in tests. With caching off, verify zero translation
  attempts and zero HTTP requests for excluded text. For allowed text, check
  the exact bodies, order and count at both boundaries without printing payloads.
  Use the [workflow tests](tests/replay/README.md#run-focused-checks) for
  editor events and delayed replies. Judge each request against the current
  contract even when a historical fixture passes.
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
