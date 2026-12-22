# comment-translate.nvim

[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Neovim](https://img.shields.io/badge/Neovim-%3E=0.10-blue)](https://neovim.io)

Translate comments and strings directly in Neovim using hover or immersive inline views.
Supports classic translation APIs as well as LLM backends, including fully local models via Ollama.

![Hover translation demo](assets/demo.gif)

## Why This Plugin

Many translation plugins rely on external services only. `comment-translate.nvim` is designed for teams and individuals who want a practical choice:

- Use hosted providers when you want quality and speed.
- Use local LLMs when you need stronger privacy and control.
- Keep your translation workflow inside Neovim.

## Key Benefits

- LLM translation support (`openai`, `anthropic`, `gemini`, `ollama`)
- Local LLM workflow via Ollama (no source text sent to cloud APIs)
- Hover translation for quick understanding
- Immersive inline translation mode
- Replace selected text with translation
- Tree-sitter aware comment/string detection

## Security and Privacy

This plugin gives you control over where your text goes:

- `translate_service = 'google'` or hosted `llm` providers: text is sent to the configured remote service.
- `llm.provider = 'ollama'` with the default local endpoint keeps translation local; if `llm.endpoint` is set to a remote host, text is sent there.
- API keys and source text/request bodies are passed to `curl` through stdin config, not through process arguments.
- Cache is in-memory only and is not persisted to disk by this plugin. Results are
  separated by translation service and effective LLM provider, model, endpoint, and
  system prompt. Changing these settings can cause a new request on the next
  translation; returning to matching settings can reuse a cached result.

For sensitive repositories, local Ollama models are the recommended setup.

## Requirements

- Neovim 0.10+
- `curl`
- [plenary.nvim](https://github.com/nvim-lua/plenary.nvim) (required)
- Tree-sitter parser support for the languages you want to inspect (recommended)

Note: Internet is not required when you use local translation only (for example, Ollama running locally).

Parsers may come from bundled Neovim parsers, manual installation, or
parser-providing plugin setups such as `nvim-treesitter`.
`comment-translate.nvim` uses Neovim's built-in Tree-sitter APIs and does not
require the `nvim-treesitter` plugin itself.

## Installation

### lazy.nvim

```lua
{
  'noir4y/comment-translate.nvim',
  dependencies = {
    'nvim-lua/plenary.nvim',
  },
  config = function()
    require('comment-translate').setup({})
  end,
}
```

### packer.nvim

```lua
use {
  'noir4y/comment-translate.nvim',
  requires = {
    'nvim-lua/plenary.nvim',
  },
  config = function()
    require('comment-translate').setup({})
  end,
}
```

If you already manage parsers through `nvim-treesitter`, you can keep doing so.

## Usage

### Hover Translation

Hover popups are positioned near the displayed cursor, including after scrolling.
They may overlap neighboring splits when space is limited.

```lua
vim.keymap.set('n', '<leader>th', '<cmd>CommentTranslateHover<CR>', { silent = true })
```

### Immersive Translation

```vim
:CommentTranslateToggle
```

### Replace Selected Text

```vim
:CommentTranslateReplace
```

Characterwise (`v`), linewise (`V`), and Visual Block (`Ctrl-V`) selections are
supported. Characterwise selections preserve UTF-8 character boundaries and
respect the `selection` option (`inclusive`, `exclusive`, or `old`).
A block sends only the selected rectangle in one translation request.
Result lines replace the selected portions from top to bottom, preserving the
text on either side. If the result has fewer lines, the remaining selected
portions are removed; additional lines are inserted after the selected rows,
indented to the block's left edge. Tabs and wide characters that cross a block
boundary use Neovim's native block semantics: the unselected cells are retained
as spaces. All block changes can be undone together with one `u`.

Manual hover requires the original window, buffer, and cursor position. A text
edit, buffer reload, or newer manual attempt invalidates the pending result.
Saving without changing the buffer text preserves it.

Turning off auto hover with `:CommentTranslateHoverToggle` cancels pending timers
and suppresses their late results. HTTP requests already sent can still finish.
Manual hover remains available with auto hover off.

Editing or reloading the buffer stops the pending immersive batch. A normal
save, re-entering the buffer, or running `:CommentTranslateUpdate` refreshes
immersive translation. `:noautocmd write` preserves the pending batch if the
buffer text stays the same. Editing alone does not start new requests. Already
displayed inline translations remain until refreshed or immersive mode is
disabled.

### Translation Targets and Parsing

Hover detection uses `targets.comment` and `targets.string`. Immersive mode
translates comments only and uses `targets.comment`. Selection replacement
translates the explicitly selected text independently of these detection settings.
With automatic hover enabled, detected text can be submitted on `CursorHold` or
`CursorHoldI`; manual hover submits it when invoked.

A successful Tree-sitter parse is authoritative: excluded targets and a buffer
with no comments are not reclassified by regex. If parsing is unavailable or fails,
regex fallback remains available and uses the target settings.
At an end-of-line insertion position, hover can resolve the preceding comment;
this does not extend string detection beyond its node. Quoted-node extraction
is restricted to the classified string node, including quoted content in
Bash heredoc bodies, PHP nowdoc bodies, Vim assignment heredoc bodies,
YAML block or plain string scalars, SQL literals, Dockerfile JSON instruction
arguments, and PHP interpolated strings. Dockerfile COPY/ADD compatibility uses a
parsed command token to validate its arguments on the same line, including compact
JSON arrays and quoted paths containing # that older grammars misparse.
Only complete single/double quoted fragments in valid path arguments are
extracted; options, unquoted paths, and heredoc markers are excluded. Dockerfile
escape directives are respected, and JSON forms keep JSON backslash escapes.
Inline # in COPY/ADD arguments is data, so misparsed comments there are withheld
from hover and immersive detection, including when string targets are disabled.
This also applies to logical continuation rows under either escape directive;
genuine full-line comments are preserved. Continuation rows retain parsed
path-node extraction; recovery from grammar errors stays on the command's own line.
Recovery cannot span gaps in the command's owning parse regions.
Nowdoc and assignment heredoc extraction
keeps the existing line-based quoted fragment and requires a complete enclosing
node; it does not submit the whole body. With a PHP
parser, hovering on an interpolation or its outer quote extracts the selected
string node's complete content, including inner quotes and newlines. Outer quotes
and an optional `b`/`B` prefix are removed; escape sequences remain unchanged.
Literal fragments and strings inside an interpolation keep their existing
nearest-node selection. Incomplete or erroneous selected string nodes are not
extracted, and disabling `targets.string` suppresses extraction. Without a PHP
parser, regex extraction remains line-based and may truncate nested quotes.

Injected languages are parsed on first use. A host comment or string keeps its
existing translation unit and target category, including strings used by
`vim.cmd`. In Vim language heredocs, Markdown fenced or indented code, metadata,
HTML blocks, inline content and table cells, HTML script/style content, Astro
frontmatter, and Dockerfile shell fragments and RUN heredoc bodies, a missing
injected parser or injection query allows regex fallback only within the unparsed
embedded content. Unparsed fallback excludes Markdown metadata
and heredoc delimiters. Hover and immersive fallback both subtract
parsed child coverage, including partial coverage on the same line. Block
comments cannot cross fallback ranges.
Hover chooses injected languages by their individual included regions, so gaps
between combined regions remain available to the host or another injected language.
Nested targets and unparsed content are clipped to their owning parent tree's
regions at each level; regions from separate parent trees are not pooled.
Immersive ancestor exclusions use those same effective owning regions.
When a nested query extends beyond provable parent ownership, its parsed overlap
is withheld from fallback rather than extracted.
A child owned by another parent does not suppress fallback in a sibling tree.
Targets spanning disjoint combined injection regions are not submitted, because
extracting their contiguous text could include intervening host code.

With a PHP parser, automatic and manual hover treat markup outside PHP tags
as a container. Hover submits only enabled targets that an injected parser
identifies, such as HTML text, a JavaScript comment, or a CSS string.

In PHP templates, quoted HTML attributes such as `title` follow
`targets.string` even if their contents look like HTML comments. For
a single-line value, hover removes the outer quotes and preserves the
comment markers and inner quotes.

In these templates, hover treats event handler attributes such as `onclick`,
inline `style` values, and the contents of `py-script` and `py-repl` elements
as code. Only a nested parser can select a comment or string within them.
Hover uses the syntax tree for the entire value or body. If only a
partial or combined injection covers the cursor, hover skips the target.
Hover skips unquoted attribute values, including partial injections.
An HTML comment inside an executable attribute cannot by itself trigger
translation. Hover also skips executable attributes that span PHP gaps
or contain potential HTML character references. This includes names
such as `&nbsp` that HTML can decode without a semicolon.

Inside `script` and `style` elements, the HTML parser can mistake a longer
name such as `</script-item>` for the end of the code. Hover skips markup
recovered this way until it can verify a matching end tag. In a
double-escaped script, the first matching tag can leave the script open.

Hover skips quoted values when PHP splits an attribute name, can supply
its prefix, or separates the name from its value. Literal whitespace
between PHP output and a complete attribute name keeps the name separate.

Hover checks the source on both sides of PHP gaps, even when HTML
implicitly closes an element. A gap in an opening tag name blocks its
body. For a partial name, hover can resume after a matching explicit
close if the gap is empty PHP or a simple quoted name fragment and the
remaining element has no attributes, nested markup or further gaps.
A wholly generated name or a PHP gap inside an end tag blocks subsequent
markup in that PHP tree. This can also suppress legitimate later comments.
Earlier targets remain eligible.

Inside HTML `title` and `textarea` elements, `<!-- example -->` is literal
text. Hover requires `targets.string` and preserves the markers. The same
rule applies to literal text in `iframe`, `xmp`, `noembed`, `noframes` and
`plaintext`. Hover skips ambiguous nested code and `noscript` content.
SVG titles retain their normal comment handling.
A real HTML comment after a closing `title` or `textarea` tag still follows
`targets.comment`.

Python elements require a single uninterrupted text body covered by the
Python parser. HTML-shaped children and entity-split bodies are withheld
even if the parser finds a target in one fragment.
Unparsed markup, including script and style bodies, stays excluded from regex
fallback. Immersive mode continues to skip this markup.

PHP template branches can change both the HTML structure and the meaning
of embedded code. For example, a JavaScript string can look like a comment
when the parser joins two alternatives. Hover checks the markup paths
through `if`, `switch`, `for`, `foreach`, `while` and `do` that contain the
cursor. It includes skipped branches, possible switch fallthrough and
zero iterations where allowed. A `break` or `continue` can skip markup that
would otherwise close a code region. Hover checks the resulting paths
and skips targets whose context it cannot verify. Each parse must agree
on the language, node type, source range, target category and exact text.

For a jump with an explicit level, hover checks all enclosing loops and
switches as possible destinations. A previous iteration can leave an
element open even if it never reaches the cursor. Hover checks those
paths too. When markup precedes a `continue`, hover can skip the entire
loop. If a loop can carry a text or code element into another iteration
and expose different tags, hover can also skip later markup.

Hover skips code regions that cross a loop boundary because repetition
can change their syntax. A complete script inside the loop can still
provide comments. Hover also skips code split by PHP statements whose
output it cannot verify. This can hide a real comment even when the PHP
statement only assigns a variable.

Hover can reuse parsed paths while the buffer, source ranges and
injection queries stay the same. It checks the target at each position.
Hover checks up to 16 markup paths per target. It skips the target if the
limit is exceeded or a parser cannot verify the classification. Markup in
an unsupported scope, such as a function declaration or a try block, can
prevent verification of other markup in the same PHP tree. These checks
do not evaluate conditions or predict HTML generated by PHP code.

For separate HTML injections, hover also checks the combined markup of
the owning PHP tree. Both parses must agree on the language, node type,
source range, target category and exact text. For example, hover skips
a comment inside a quoted attribute if a separate fragment treats it as
a standalone comment. It also skips fragments of scripts, styles, executable
attributes and Python bodies that span PHP gaps. These checks can only
exclude targets. Hover uses the original fragment for translation.

When an injected HTML parser identifies a single-line comment, hover and
immersive mode remove `<!--` and `-->` and trim surrounding Unicode whitespace.
Both ignore comments that contain only Unicode White_Space characters,
including em and thin spaces. They preserve combining marks next to spaces,
internal spacing and markers such as `//` and `#`. In Markdown this applies to
parsed HTML blocks, inline comments, and HTML code fences. Hover also
recognizes an inline comment when the insertion cursor is just after `-->`
at the end of the line.

In Vim buffers, `python3` and `py3` heredocs, including `trim`, are also detected
with older Vim grammars. Detection preserves the buffer text and byte positions.
The closing marker must be confirmed: with `trim`, its indentation must match
the opening command's indentation exactly, including tabs. Without `trim`, the
marker must occupy its own unindented line. A missing marker or a known
compatibility failure preserves only complete host comments and strings before
the first heredoc requiring recovery, subject to the target settings. The target
must fit within one owning parse region and have no erroneous non-root ancestor.
The header line and everything after it, erroneous prefix targets, and injected
content remain withheld; unparsed prefix content does not use regex fallback.
An unexpected compatibility error without a proven boundary still withholds
hover and immersive requests for the entire buffer.

Regex detection is approximate and can mistake delimiters inside strings for
comments. Unparsed Markdown inline content and table cells also retain regex
detection of quoted text or comment-like delimiters in ordinary prose, including
automatic hover and immersive comment detection. Install the relevant parsers and
injection queries for more precise detection; target settings alone cannot resolve
ambiguous syntax in unparsed text.

## Configuration Example

If `target_language` is omitted, comment-translate uses your system locale and falls back to `en`.

```lua
require('comment-translate').setup({
  target_language = 'ja', -- example override; default is system locale or 'en'
  translate_service = 'google', -- 'google' or 'llm'

  hover = {
    enabled = true,
    delay = 500,
    auto = true,
  },

  immersive = {
    enabled = false,
  },

  cache = {
    enabled = true,
    max_entries = 1000,
  },

  max_length = 5000,

  targets = {
    comment = true,
    string = true,
  },

  llm = {
    provider = 'openai', -- 'openai' | 'anthropic' | 'gemini' | 'ollama'
    model = 'gpt-5.2',
    api_key = nil, -- can also use provider-specific env vars
    timeout = 20,
    endpoint = nil, -- optional, http(s) only
    system_prompt = nil,
  },

  keymaps = {
    hover = '<leader>th',
    hover_manual = '<leader>tc',
    replace = '<leader>tr',
    toggle = '<leader>tt',
  },
})
```

## LLM Provider Examples

### Local (Ollama)

```lua
require('comment-translate').setup({
  translate_service = 'llm',
  llm = {
    provider = 'ollama',
    model = 'translategemma:4b',
  },
})
```

### Hosted (OpenAI)

```lua
require('comment-translate').setup({
  translate_service = 'llm',
  llm = {
    provider = 'openai',
    api_key = vim.env.OPENAI_API_KEY,
    model = 'gpt-5.2',
  },
})
```

## Commands

- `:CommentTranslateHover`       — Display translation under cursor
- `:CommentTranslateHoverToggle` — Toggle auto hover on/off
- `:CommentTranslateReplace`     — Replace selected text with translation
- `:CommentTranslateToggle`      — Toggle immersive translation globally
- `:CommentTranslateUpdate`      — Update immersive translation for current buffer
- `:CommentTranslateSetup`       — Setup plugin with default settings
- `:CommentTranslateHealth`      — Health check, including parser availability for the buffer that invoked it

Use `:checkhealth comment-translate` for general dependency and configuration checks.
Use `:CommentTranslateHealth` from the file buffer you want to inspect when you
also want parser availability checked for that buffer.

## Development

- Setup test dependencies: `make deps`
- Format: `make fmt`
- Format check: `make fmt-check`
- Lint: `make lint`
- Quick tests: `make test`
- Full tests with required real parsers: `make test-real-parsers`

For parser changes, run
`make test-real-parsers FILE=tests/parser_targets_spec.lua` and
`make test-real-parsers FILE=tests/parser_spec.lua` first, then run the full strict
suite. CI runs strict tests on Neovim 0.10.0, stable, and nightly. Missing required
parsers, load failures, and pending cases fail strict tests.

Setup requires git, curl, gzip, tar, a C compiler, and Node (CI uses Node 22).
It fetches fixed test-only nvim-treesitter tooling, its locked grammar revisions
and matching queries/helpers, and Tree-sitter CLI 0.25.10 for Swift generation with ABI 14.
All 25 fixture languages are installed under `/tmp/comment-translate-test-deps`
by default; override this with `TEST_DEPS_DIR`. Personal parser installations
are excluded from strict tests, and setup does not install into your Neovim
configuration. These are development dependencies only; the plugin still does
not require nvim-treesitter or a Tree-sitter CLI at runtime. The first setup needs
network access; subsequent runs reuse the fixed artifacts. Setup rejects foreign
or stale query/helper cache entries; select a fresh `TEST_DEPS_DIR` in that case.
Translation requests
in tests use fakes and do not contact translation services.

`make test-file FILE=tests/parser_targets_spec.lua` remains available for quick
checks. Optional parsers and queries can be supplied via
`COMMENT_TRANSLATE_TEST_RTP`. Cases reported as `Pending` are unverified, even
if also counted as `Success`. Strict summaries report executed and pending counts
separately. Use `NVIM=/path/to/nvim` to select a test executable.

## License

MIT
