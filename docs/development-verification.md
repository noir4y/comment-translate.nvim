# Verifying parser changes

Parser fixes must preserve both translation eligibility and the exact text sent
to a provider. Use the pinned real parsers and queries from `make deps` when
verifying these contracts.

## Choose cases before implementation

For a shared parser change, write down the existing and intended behavior at
each affected entry point. Choose representative cases from the following
dimensions. Add cases for the dimensions the change affects.

| Dimension | Representative cases |
| --- | --- |
| Language ownership | Host target, nested injected target, code identifier, opaque or ambiguous content |
| Parser configuration | Native queries, host parser alone, missing inner query, separate and combined regions |
| Target settings | Both enabled, comment disabled, string disabled, both disabled where relevant |
| Source and position | First use, multibyte byte columns, node boundaries, insertion EOL, disjoint regions |
| Equivalent source forms | Literal and entity-encoded syntax, conditional branches, nested elements |
| Translation path | Automatic normal and insert hover, manual hover, hover command, immersive |
| Observable result | Zero targets and requests for exclusions, exact body and one request for eligible targets |

Include a valid neighboring target when testing an exclusion. A parser change
that rejects an entire language or region can otherwise pass negative tests.
Use a fresh buffer for the first invocation of each applicable path and parser
configuration. Do not preparse fixtures to prepare the expected result.

When a host node can denote executable embedded content, establish its
language and range ownership before treating it as a translation target.
An error-free parse alone cannot establish that separate regions share the
same syntax context. Entity references and mutually exclusive template
branches can alter the meaning of a valid nested parse. Determine the expected
classification from the source semantics and the documented extraction
contract. Where ownership cannot be proved, preserve the documented
withholding behavior and test the adjacent eligible content.

## Run the checks

Add request-boundary cases to `tests/parser_requests_spec.lua` or
`tests/parser_template_requests_spec.lua`. Use `tests/parser_php_paths_spec.lua`
for PHP control flow. Include a case where the combined parse and each
branch parse are valid but classify the same bytes differently. Pair it
with a target that all paths classify identically.

Use `tests/parser_php_html_spec.lua` for HTML text modes and generated
tag names. Compare identical bytes inside and outside a text element.
Include a PHP gap that removes the entire tag name. Agreement between
parses cannot establish ownership when all parses lose the same opener
or classify the same literal text as a comment.

| Boundary rule | Enforcement |
| --- | --- |
| An implicit close cannot establish the end of a PHP-generated tag. A closing token must occupy one uninterrupted HTML region. | `parser_php_boundaries_spec.lua` checks lost ancestors, unrelated closes and gaps at both edges and inside end tags in native and separate injections. |
| Preserve verified neighbors around uncertain tags. | `parser_php_boundaries_spec.lua` checks earlier comments and `parser_template_requests_spec.lua` checks following text after simple matched elements. |
| An executable attribute must use its full injection tree. | `parser_php_attributes_spec.lua` pairs overlapping JavaScript injections with real comments, character references and ordinary operators. |
| A recovered HTML node cannot end a script or style body. | `parser_php_html_spec.lua` checks false end tags, detached nodes and a real following comment. |
| An early exit can skip closing markup. | `parser_php_paths_spec.lua` checks loop and switch exits, nested levels and reachable neighbors. |
| Cursor movement must not reparse every unchanged path or reuse a past translation decision. | `parser_php_reuse_spec.lua` checks repeated lookups, changes to queries, edits and target settings. `autocmds_spec.lua` covers stale movement callbacks. |

These specs use `tests/request_matrix.lua`
to exercise the real entry points with a fake `plenary.job`. The helper checks
the attempted translation body, request count, and exact text in curl's stdin
configuration. Checking attempts also catches misclassifications that the
provider's length limit would hide. Assertions report counts and equality
results without printing payloads.

Run the relevant focused suites, followed by the complete strict suite.

```sh
make test-real-parsers FILE=tests/parser_requests_spec.lua
make test-real-parsers FILE=tests/parser_template_requests_spec.lua
make test-real-parsers FILE=tests/parser_php_paths_spec.lua
make test-real-parsers FILE=tests/parser_php_html_spec.lua
make test-real-parsers FILE=tests/parser_php_boundaries_spec.lua
make test-real-parsers FILE=tests/parser_php_attributes_spec.lua
make test-real-parsers FILE=tests/parser_php_reuse_spec.lua
make test-real-parsers FILE=tests/parser_targets_spec.lua
make test-real-parsers FILE=tests/parser_spec.lua
make test-real-parsers
make fmt-check
make lint
```

For whitespace processing changes, also run
`make test-real-parsers FILE=tests/utils_performance_spec.lua`.
The CPU-time budget detects excessive backtracking on a synthetic long input
and allows generous headroom for slower runners.
Run `make docs` if Vim help changes.

CI already discovers these specs through `make test-real-parsers` on Neovim
0.10, stable, and nightly. The quick suite cannot verify the pinned query
configurations. The request suites report pending without counting their
cases as successful in quick mode.

## Review and completion

1. Compare the merge base, the revision immediately before the fix, and the
   candidate fix using the same relevant fixtures. Record new regressions,
   pre-existing unresolved defects, and intentional behavior changes.
2. Before changing code for another finding of the same class, check its
   common cause and the affected paths in the table above. Group the relevant
   cases in one regression test set and fix the shared decision or extraction
   boundary.
3. Run the entire strict suite once the focused cases pass. Review the
   integrated diff against the affected contracts. Require concrete
   reproduction evidence and user impact for further findings. Track any
   unrelated or deferred findings with their reason and reopening condition.
4. End the review loop when the required contracts pass, accepted in-scope
   findings are resolved, and remaining limitations are accounted for. A new
   evidenced safety or correctness failure in an affected contract requires
   another fix. A stylistic preference or untested hypothetical variant does
   not by itself justify another review round.

## Evidence from PR #32

The fixes in PR #17 (`81853f5`, `5fabad0`, `84b90df`, `4825310`) and the
successive fixes in PR #32 show recurring failures in ownership and
classification, body normalization across callers, boundary variants, and
processing cost. PR #32's first review batch passed 1,550 tests, but the
subsequent review found three unresolved ownership defects.

The following results were reproduced on Neovim 0.13.0 on December 21, 2026.
The same final request specs were copied into archived revisions and run with
the pinned fixture runtime.

| Revision | `parser_requests_spec.lua` (144 cases) |
| --- | ---: |
| `2824589` | 114 failures |
| `52e1299` | 54 failures |
| `97f40b6` | 22 failures |
| `c71223e` | 16 failures |
| Working tree with the first review batch | 0 failures |

At `52e1299`, the failing HTML body checks include hover and immersive.
At `97f40b6`, the remaining body failures are specific to immersive.
At `c71223e`, insertion EOL and Unicode whitespace checks still fail.
The whitespace processing cost spec also fails on `c71223e` and passes with
the first review batch.

The independent PHP ownership spec contains 320 cases. Comparing the last
pushed revision with the working tree before R1–R3 were addressed gave the
following results.

| Finding | `c71223e` failures | First review batch failures | Required behavior |
| --- | ---: | ---: | --- |
| R1 | 0 | 24 | Exclude a disabled JavaScript, CSS, or Python string whose syntax changes through HTML entities. |
| R2 | 32 | 16 | Withhold code in a conditional script fragment when separate HTML injection loses the enclosing context. Preserve ordinary conditional HTML. |
| R3 | 24 | 24 | Withhold HTML-shaped nodes in Python code regions without Python coverage. |
| Positive controls | 24 | 0 | Preserve actual embedded comments. |

The full strict run on that working tree executed 2,015 cases with 1,951
successes, 64 failures, and zero pending. All 64 failures corresponded to
R1–R3.

These cases remain ordinary CI tests. A failing case represents an unresolved
contract. Resolve the affected behavior before the PR can pass the strict
suite.
