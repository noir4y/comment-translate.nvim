# comment-translate.nvim

[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Neovim](https://img.shields.io/badge/Neovim-%3E=0.10-blue)](https://neovim.io)

Translate a comment or string in a Neovim popup, read comments alongside your
code, or replace a Visual selection with its translation.

![Hover translation demo](assets/demo.gif)

## Security and privacy

**The default `setup({})` enables automatic hover and uses Google.** Pausing
on a comment or string in Normal or Insert mode can send that text to Google.
The installation examples below start with automatic hover off.

- Google, OpenAI, Anthropic, and Gemini receive text remotely.
- For local translation, use [Ollama](#local-ollama) with its default endpoint.
- A custom `llm.endpoint` receives your text and, for OpenAI, Anthropic,
  and Gemini, your API key. Use a trusted HTTPS endpoint.
- Existing remote HTTP URLs no longer work. Switch to HTTPS. HTTP works
  only for `localhost`, `127.0.0.1`, and `[::1]` with an optional numeric
  port and no username or password in the URL.
- The plugin passes text and API keys to curl through standard input and keeps
  cached translations in memory only.
- Translation requests ignore curl's default configuration file, such as
  `~/.curlrc`. This prevents tracing configured there from recording text
  or API keys. If you set a proxy or a custom CA certificate only in that
  file, curl may connect directly or fail to connect.

Check the destination before translating sensitive text. See
`:help comment-translate-privacy` for cache behavior and data handling.

## Requirements

- Neovim 0.10 or later, [plenary.nvim](https://github.com/nvim-lua/plenary.nvim), and `curl`
- Access to your translation service. Local Ollama can work offline.

For more precise detection, install Tree-sitter parsers and injection queries
for your languages. You can use bundled parsers, manual installs, or
`nvim-treesitter`. The plugin uses Neovim's built-in Tree-sitter APIs.

## Installation

Choose one plugin manager. Both examples use Google for manual requests.
For a different service, replace the `setup()` call with a
[provider example](#llm-provider-examples) before translating.

### lazy.nvim

```lua
{
	'noir4y/comment-translate.nvim',
	dependencies = { 'nvim-lua/plenary.nvim' },
	config = function()
		require('comment-translate').setup({ hover = { auto = false } })
	end,
}
```

### packer.nvim

```lua
use {
	'noir4y/comment-translate.nvim',
	requires = { 'nvim-lua/plenary.nvim' },
	config = function()
		require('comment-translate').setup({ hover = { auto = false } })
	end,
}
```

## Usage

Open a file and put the cursor on a comment. Press `<leader>th` to see its
translation in a popup. The target language defaults to your system locale
and falls back to English. To translate into Japanese, for example, add
`target_language = 'ja'` to your `setup()` options.

### Commands

| Default key | Command | Action |
| --- | --- | --- |
| `<leader>th` | `:CommentTranslateHover` | Translate the comment or string at the cursor. |
| `<leader>tc` | | Request a hover translation on demand. |
| | `:CommentTranslateHoverToggle` | Turn automatic hover on or off. |
| `<leader>tt` | `:CommentTranslateToggle` | Toggle inline comment translation globally. |
| | `:CommentTranslateUpdate` | Refresh inline translations in the current buffer. |
| `<leader>tr` | `:CommentTranslateReplace` | Replace the Visual selection with its translation. |
| | `:CommentTranslateHealth` | Check setup, dependencies, and parser support for this buffer. |
| | `:CommentTranslateSetup` | Reset to defaults, including Google and automatic hover. |

To replace a Visual selection, press `<leader>tr`. If you type the command
in Visual mode, press `:` then `Ctrl-U` to clear the automatic range before
typing `CommentTranslateReplace`. The command rejects line ranges.

Run `:checkhealth comment-translate` for general checks. To customize or
disable a mapping, see `:help comment-translate-keymaps`.

### Translation targets and parsing

- Hover uses `targets.comment` and `targets.string`. Both default to `true`.
  Automatic hover can send text after `CursorHold` or `CursorHoldI`.
  Editing the buffer, reloading it, or changing its filetype cancels a
  pending hover.
  Scrolling with `zz` or `zt` keeps the popup beside the same text without
  requesting another translation. If folding moves the text on screen,
  automatic hover repositions the popup on the next pause. If you change
  the filetype, the next pause can send different text at the same cursor
  position. Automatic hover and immersive mode skip text in an open
  translation popup, including edits. You can still translate it manually.
- Immersive mode translates comments only. It starts in the current buffer
  and can send comments as you enter or save other buffers. Changing a
  buffer's filetype stops its pending batch. Use `:CommentTranslateUpdate`
  to translate comments detected under the new filetype.
- Visual replacement sends the selection independently of the target settings.
  If a characterwise selection splits a tab, the plugin treats the selected
  cells as spaces and keeps the remaining cells as spaces. If you select
  only whitespace, replacement removes it without an HTTP request.
  A block selection sends only the rectangle. If you edit the buffer before
  the result arrives, the plugin skips replacement. If an LLM reports that
  it hit its output limit, the plugin leaves your text unchanged and skips
  caching the partial translation.

Tree-sitter identifies translation targets. Where the plugin falls back to
regular expressions, it can mistake text inside a string for a comment.
Triggering `FileType` for another language also cancels pending hover and
immersive translations.
If you clear the filetype, the plugin can skip targets when a retained
parser and regular expressions disagree.
Ambiguous or incomplete embedded code can also prevent translation.
See `:help comment-translate-parsing` for language-specific limits and
`:help comment-translate-selection` for Visual replacement behavior.

### Reconfiguring translation

Each `setup()` call starts with the defaults. Omitting `translate_service`
selects Google. If you select `'llm'` and omit `llm.provider`, the plugin
uses OpenAI.

If you specify an unsupported service or an unsupported provider for
`'llm'`, the plugin reports the option and stops all translation. It sends
no new requests to the previous service or a default service. Correct the
option and call `setup()` again to resume translation.

Enabling immersive mode with comments enabled can send text to the new
service immediately. A buffer event can also trigger a request before your
autocommand switches services.

Applying a configuration cancels pending work. Requests already sent can
finish, but the plugin discards late results without caching them.
If the destination is valid and the plugin rejects another option during
validation, the previous configuration stays active.
See `:help comment-translate-reconfigure`.

## LLM provider examples

Choose a model available to your provider. Both examples keep automatic
hover off. For the full option reference, run `:help comment-translate-config`
or read the [Vim help file](doc/comment-translate.txt).

### Local Ollama

Start Ollama with the model installed. The default endpoint is
`http://localhost:11434/api/chat`. Ollama requires no API key.

```lua
require('comment-translate').setup({
	translate_service = 'llm',
	hover = { auto = false },
	llm = { provider = 'ollama', model = 'translategemma:4b' },
})
```

### Hosted OpenAI

Set `OPENAI_API_KEY` in Neovim's environment. The plugin reads it when
`llm.api_key` is unset.

```lua
require('comment-translate').setup({
	translate_service = 'llm',
	hover = { auto = false },
	llm = { provider = 'openai', model = 'gpt-5.2' },
})
```

For Anthropic or Gemini, set `llm.provider` to `'anthropic'` or `'gemini'`,
choose a matching model, and set `ANTHROPIC_API_KEY` or `GEMINI_API_KEY`.

## Development

Run these commands at the repository root. Translation tests use fake jobs.

| Task | Command |
| --- | --- |
| Install test dependencies | `make deps` |
| Format or check formatting | `make fmt` or `make fmt-check` |
| Lint | `make lint` |
| Run quick tests | `make test` |
| Run one spec | `make test-file FILE=tests/parser_targets_spec.lua` |
| Exercise mappings, editor events, and delayed replies | `make test-real-parsers FILE=tests/workflows_spec.lua` |
| Check workflow requests and replay logic | `make test-real-parsers FILE=tests/replay_spec.lua` |
| Run the full suite with pinned parsers | `make test-real-parsers` |
| [Compare translation requests across revisions](tests/replay/README.md) | `tests/replay/compare HEAD main HEAD` |
| Generate Vim help tags | `make docs` |

For parser changes, start with `make test-real-parsers FILE=tests/parser_targets_spec.lua`
and `make test-real-parsers FILE=tests/parser_spec.lua`. Then run the full
strict suite. CI runs it on Neovim 0.10.0, stable, and nightly.
Strict mode fails if a parser is missing, a file fails to load, a test is
pending, or a spec runs no tests.
In quick tests, a pending case can count as successful without running.

The first strict run needs network access, Git, curl, gzip, tar, a C compiler,
and Node.js. CI uses Node.js 22. The [test dependencies](tests/parser_requirements.lua)
pin the parser tooling and the Tree-sitter CLI used for Swift. Setup reuses
the parsers and queries in `/tmp/comment-translate-test-deps`. Strict tests
exclude personal parser installations. If setup rejects stale files, set
`TEST_DEPS_DIR` to a fresh directory.

Use `NVIM=/path/to/nvim` to choose a test executable. For quick tests, set
`COMMENT_TRANSLATE_TEST_RTP` to a runtime directory with parsers and queries.

### Request comparison in pull requests

For changes to plugin code, tests, the Makefile, or the comparison workflow,
[CI](.github/workflows/request-comparison.yml) runs `tests/replay/compare`
once alongside the strict matrix. It uses the PR head's fixtures for both
the merge base and the head. CI does not infer a pre-fix commit.

The [replay guide](tests/replay/README.md) maps public workflows to tests
and explains how to add cases. The comparison checks each translation
attempt and fake HTTP body in order, including multi-comment batches.

CI blocks new or worsening failures and incomplete comparisons. An unchanged
difference from a historical fixture can give a local exit code of 1 without
failing CI. A continuing failure worsens if it gains a failure reason, makes
extra attempts or requests, or changes one incorrect body to another.

CI also checks the [current PHP hover rules](doc/comment-translate.txt#L410-L421).
Any attempt or fake HTTP request for an excluded HTML attribute fails the
job, even if it satisfies a historical expectation. Review each increase
in fake HTTP requests, including a verified comment after a button.

Run `python3 -I .github/scripts/test_request_summary.py` to check the job
summary and exit codes locally.

### Replay the PHP hover regression

Run `make test-php-hover-replay` to reproduce the failure in
[issue #38](https://github.com/noir4y/comment-translate.nvim/issues/38).
When HTML implicitly closed a tag that PHP helped generate, hover could
send text from a string even with string translation disabled.

If either commit is missing, run `git fetch origin refs/pull/32/head` first.
The replay loads each revision in a temporary directory. Both runs use the
same local tests and pinned parsers. The regular suite needs no Git history.

The table applies to both `native` and `separate` HTML injections for each
hover entry point (`CursorHold`, `CursorHoldI`, `manual`, and `command`).

| Case ID | `81e62fb` (faulty) | `c91bcf0` (corrected) |
| --- | --- | --- |
| `implicit close blocked` | Unexpected translation attempt detected | 0 attempts, 0 fake requests |
| `implicit close preceding` | 1 attempt, 1 fake request, exact match | 1 attempt, 1 fake request, exact match |

The replay compares both bodies with the expected comment in memory.
It fails if it misses the bug, the comment fails either check, or a case
cannot run.

## License

[MIT](LICENSE)
