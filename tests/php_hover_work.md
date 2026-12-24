# PHP hover work per lookup

Run `make test-real-parsers FILE=tests/parser_php_requests_spec.lua` to check
[issue #39](https://github.com/noir4y/comment-translate.nvim/issues/39).
The [test](parser_php_requests_spec.lua) keeps two PHP branches fixed.
It varies the number of equal-sized markup fragments after the branches
rejoin. Four other HTML ranges stay fixed. The pinned native query combines
all ranges in one HTML tree. The separate query creates one tree per range.

Input sizes include line breaks. Each row counts the bytes returned by
`nvim_buf_get_lines` and `nvim_buf_get_text` during one `:CommentTranslateHover`,
excluding line breaks. The counter misses scans of text already in memory
and work inside the native parser.

Both profiles gave the same counts in five runs each on Neovim 0.10.0,
0.13.0, and 0.14.0-dev-97+g361fa347bb with the parsers pinned in
[parser_requirements.lua](parser_requirements.lua).

| Lookup | 16 fragments, 382 bytes | 128 fragments, 2,286 bytes |
| --- | ---: | ---: |
| First | 176 | 400 |
| Same position | 126 | 126 |
| Move to the next comment | 149 | 149 |
| Recheck that comment after an edit excludes it | 172 | 396 |
| Revisit the valid neighbor | 126 | 126 |
| Check the excluded comment after the fragments | 12 | 12 |

On the first lookup and after the edit, two HTML query predicates each read
one tag name byte per extra fragment. This accounts for the 224 extra bytes.

Each lookup has its own limit. An eightfold increase in fragments allows
up to 16 times the bytes read, twice the linear growth rate. The control
reads the entire buffer once per fragment. Its first lookup grows from
6,032 to 276,624 bytes. All six lookups exceed the limit in both profiles.
