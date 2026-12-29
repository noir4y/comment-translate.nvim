local M = {}
local php = require('comment-translate.parser.php')

local config = require('comment-translate.config')
local regex = require('comment-translate.parser.regex')

local comment_node_types = {
  comment = true,
  line_comment = true,
  single_line_comment = true,
  js_comment = true,
  block_comment = true,
  documentation_comment = true,
  multiline_comment = true,
  doc_comment = true,
  marginalia = true,
}

local string_node_types = {
  string = true,
  string_literal = true,
  string_content = true,
  text = true,
}

-- These forms previously relied on regex for their quoted content. Keep that
-- extraction, but restrict it to the string node, never the surrounding code.
local quoted_node_types = {
  char_literal = true,
  template_string = true,
  encapsed_string = true,
  template_literal_type = true,
  attribute_backtick_string = true,
  raw_string_literal = true,
  interpreted_string_literal = true,
  raw_string = true,
  double_quote_scalar = true,
  single_quote_scalar = true,
  system_lib_string = true,
  quoted_attribute_value = true,
  double_quoted_string = true,
  json_string = true,
  single_quoted_string = true,
  double_quote_string = true,
  single_quote_string = true,
  string_value = true,
  quoted_key = true,
  character_literal = true,
  ansi_c_string = true,
  line_string_literal = true,
  string_expression = true,
  indented_string_expression = true,
  multi_line_string_literal = true,
  link_title = true,
  heredoc_body = true,
  block_scalar = true,
  string_scalar = true,
  literal = true,
}

local function is_quoted_node(node)
  local kind = node:type()
  if quoted_node_types[kind] then
    return true
  end
  if kind == 'nowdoc_string' or kind == 'nowdoc_body' then
    -- Keep the host category even when its enclosing node is incomplete.
    return true
  end
  local parent = node:parent()
  if kind == 'body' and parent and parent:type() == 'heredoc' then
    local statement = parent:parent()
    local statement_type = statement and statement:type()
    return statement_type == 'let_statement' or statement_type == 'const_statement'
  end
  return false
end

local function is_complete_quoted_node(node)
  local kind = node:type()
  local parent = node:parent()
  if kind == 'nowdoc_string' or kind == 'nowdoc_body' then
    local nowdoc = kind == 'nowdoc_string' and parent and parent:parent() or parent
    -- A body can survive under ERROR when the closing marker is missing.
    return nowdoc and nowdoc:type() == 'nowdoc' and not nowdoc:has_error()
  end
  if kind == 'body' then
    return parent and not parent:has_error()
  end
  return true
end

-- A parser is released with its buffer; do not retain it through this cache.
local python3_cache = setmetatable({}, { __mode = 'k' })

local function child_of_type(node, kind)
  for child in node:iter_children() do
    if child:type() == kind then
      return child
    end
  end
end

local function recover_python3(bufnr, parser, trees)
  if not parser.lang or parser:lang() ~= 'vim' then
    return parser
  end
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local regions = parser:included_regions()
  local cached = python3_cache[parser]
  if
    cached
    and cached.tick == tick
    and vim.deep_equal(cached.regions, regions)
    and cached.query == parser._injection_query
  then
    return cached.parser or parser, cached.blocked
  end
  local function finish(result, blocked)
    python3_cache[parser] = {
      tick = tick,
      parser = result ~= parser and result or nil,
      blocked = blocked,
      regions = vim.deepcopy(regions),
      query = parser._injection_query,
    }
    return result, blocked
  end

  local candidates = {}
  local function inspect(node)
    local kind = node:type()
    -- Host strings/comments and already recognized script bodies are opaque.
    if
      kind == 'script'
      or kind == 'heredoc'
      or comment_node_types[kind]
      or string_node_types[kind]
      or quoted_node_types[kind]
    then
      return
    end
    if kind == 'python_statement' and not child_of_type(node, 'script') then
      local row, col = node:start()
      local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
      local content = (line or ''):sub(col + 1)
      local command, space, tail = content:match('^([%a%d]+)([ \t]*)<<[ \t]*(.-)[ \t]*$')
      if command == 'python3' or command == 'py3' then
        local trimmed = tail == 'trim' or tail:match('^trim[ \t]+') ~= nil
        local marker_text = trimmed and tail:sub(5):match('^[ \t]*(.-)[ \t]*$') or tail
        local trim_start = trimmed and content:find('trim', #command + #space + 3, true)
        table.insert(candidates, {
          row = row,
          col = col,
          digit = col + #command,
          trailing = #(content:match('[ \t]*$')),
          marker = marker_text == '' and '.' or marker_text,
          indent = trimmed and line:match('^[ \t]*') or '',
          trim_start = trim_start and col + trim_start,
        })
      end
    end
    for child in node:iter_children() do
      if child:named() then
        inspect(child)
      end
    end
  end
  for _, tree in pairs(trees) do
    inspect(tree:root())
  end
  if #candidates == 0 then
    return finish(parser)
  end
  table.sort(candidates, function(a, b)
    return a.row < b.row
  end)
  -- A preceding heredoc also needs recovery, so the first candidate bounds
  -- safe host text even when a later candidate causes the failure.
  local blocked_from = candidates[1].row
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local accepted, last_close = {}, -1
  for _, candidate in ipairs(candidates) do
    -- A malformed host tree can misclassify code inside an earlier heredoc.
    if candidate.row > last_close then
      if candidate.marker:find('%s') then
        return finish(parser, blocked_from)
      end
      local closing
      for index = candidate.row + 2, #lines do
        if lines[index] == candidate.indent .. candidate.marker then
          closing = index - 1
          break
        end
      end
      if not closing then
        return finish(parser, blocked_from)
      end
      candidate.closing = closing
      last_close = closing
      table.insert(accepted, candidate)
      local line = lines[candidate.row + 1]
      line = line:sub(1, candidate.digit - 1) .. ' ' .. line:sub(candidate.digit + 1)
      if candidate.trim_start then
        line = line:sub(1, candidate.trim_start - 1) .. '    ' .. line:sub(candidate.trim_start + 4)
      end
      -- Old scanners include trailing header whitespace in the end marker.
      -- Move that trivia into command spacing without changing line length.
      if candidate.trailing > 0 then
        line = line:sub(1, candidate.digit)
          .. string.rep(' ', candidate.trailing)
          .. line:sub(candidate.digit + 1, #line - candidate.trailing)
      end
      lines[candidate.row + 1] = line
    end
  end

  -- Only headers change. All target text and byte positions stay intact.
  local created, shadow =
    pcall(vim.treesitter.get_string_parser, table.concat(lines, '\n') .. '\n', 'vim', parser._opts)
  if not created then
    return finish(parser, blocked_from)
  end
  local parsed, shadow_trees = pcall(function()
    -- Keep custom injection options and root coverage from the original parser.
    -- An explicit empty region differs from default whole-source coverage on
    -- newer Neovim versions: it can discard child injection boundaries.
    if not vim.deep_equal(regions, { {} }) then
      shadow:set_included_regions(vim.deepcopy(regions))
    end
    return shadow:parse(true)
  end)
  if not parsed or not shadow_trees or not shadow_trees[1] then
    return finish(parser, blocked_from)
  end
  local confirmed = {}
  local function confirm(node)
    if node:type() == 'python_statement' then
      local script = child_of_type(node, 'script')
      local ending = script and child_of_type(script, 'endmarker')
      if ending and not script:has_error() then
        local row, col = node:start()
        local closing = ending:start()
        confirmed[row] = { col = col, closing = closing }
      end
    end
    for child in node:iter_children() do
      if child:named() then
        confirm(child)
      end
    end
  end
  for _, tree in pairs(shadow_trees) do
    confirm(tree:root())
  end
  for _, candidate in ipairs(accepted) do
    local proof = confirmed[candidate.row]
    if not proof or proof.col ~= candidate.col or proof.closing ~= candidate.closing then
      return finish(parser, blocked_from)
    end
  end
  return finish(shadow)
end

local function get_parser(bufnr, parser)
  if not parser then
    local ok
    ok, parser = pcall(vim.treesitter.get_parser, bufnr)
    if not ok or not parser then
      return nil
    end
  end
  -- Parse all injection ranges on first use, including on Neovim 0.10.
  local lang = parser.lang and parser:lang()
  if lang ~= 'php' and php.language(vim.bo[bufnr].filetype) then
    return nil, true
  end
  local parsed, trees = pcall(parser.parse, parser, true)
  -- A bad injection range can abort a child after PHP has finished. Only
  -- trust a current host tree, never the partially updated injection graph.
  local comments_only = false
  if
    not parsed
    and lang == 'php'
    and type(trees) == 'string'
    and trees:find('Range value out of bounds', 1, true)
    and parser:is_valid(true)
  then
    trees = parser:trees()
    parsed, comments_only = true, true
  end
  if not parsed or not trees or not trees[1] or not trees[1]:root() then
    return nil, lang == 'php' or lang == 'markdown'
  end
  if lang == 'php' then
    local ok_scope, whole = pcall(php.whole_host, parser, bufnr)
    if not ok_scope or not whole then
      return nil, true
    end
    return parser, nil, comments_only
  end
  local recovered, result, blocked = pcall(recover_python3, bufnr, parser, trees)
  -- A compatibility failure must never reactivate whole-buffer regex fallback.
  if not recovered then
    python3_cache[parser] = {
      tick = vim.api.nvim_buf_get_changedtick(bufnr),
      blocked = true,
    }
    return parser, true
  end
  return result, blocked
end

local function dockerfile_escape(node, bufnr)
  while node:parent() do
    node = node:parent()
  end
  local next_row = node:start()
  for child in node:iter_children() do
    local row = child:start()
    if child:type() ~= 'comment' or row ~= next_row then
      break
    end
    local text = vim.treesitter.get_node_text(child, bufnr)
    local name, value = text:match('^#%s*([%a]+)%s*=%s*(.-)%s*$')
    name = name and name:lower()
    if name == 'escape' and (value == '\\' or value == '`') then
      return value
    end
    if name ~= 'syntax' and name ~= 'check' then
      break
    end
    next_row = row + 1
  end
  return '\\'
end

local function dockerfile_path_range(node, row, col, bufnr)
  local kind = node:type()
  if
    (kind ~= 'copy_instruction' and kind ~= 'add_instruction')
    or not row
    or not col
    or node:has_error()
  then
    return nil
  end
  -- This grammar splits quoted paths at whitespace. Join only consecutive
  -- path nodes on the cursor's line, excluding options, comments and heredocs.
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  local escape = dockerfile_escape(node, bufnr)
  local range
  local function selected()
    if not range or col < range[2] or col >= range[4] then
      return nil
    end
    local quote_escape = escape
    if line:sub(range[2] + 1, range[2] + 1) == '[' then
      local ok, json = pcall(vim.json.decode, line:sub(range[2] + 1, range[4]))
      if ok and type(json) == 'table' then
        -- JSON strings retain backslash escapes regardless of shell directives.
        quote_escape = '\\'
      end
    end
    local pos = range[2] + 1
    while pos <= range[4] do
      local char = line:sub(pos, pos)
      if char == quote_escape then
        pos = pos + 2
      elseif char == '"' or char == "'" then
        local first, quote = pos, char
        pos = pos + 1
        while pos <= range[4] do
          char = line:sub(pos, pos)
          if quote == '"' and char == quote_escape then
            pos = pos + 2
          elseif char == quote then
            if col >= first - 1 and col < pos then
              return { row, first - 1, row, pos }
            end
            break
          else
            pos = pos + 1
          end
        end
        pos = pos + 1
      else
        pos = pos + 1
      end
    end
  end
  for child in node:iter_children() do
    local sr, sc, er, ec = child:range()
    if child:type() == 'path' and sr == row and er == row and line:sub(sc + 1, sc + 2) ~= '<<' then
      range = range or { sr, sc, er, ec }
      range[4] = ec
    else
      local selected_range = selected()
      if selected_range then
        return selected_range
      end
      range = nil
    end
  end
  return selected() or nil
end

local function dockerfile_command(node, root, bufnr, escape)
  local row, col, _, finish = node:range()
  local root_row, root_col = root:start()
  local first = row == root_row and root_col or 0
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  local prefix = line:sub(first + 1, col):upper()
  return (prefix:match('^[ \t]*$') or prefix:match('^[ \t]*ONBUILD[ \t]+$'))
    and (
      line:sub(finish + 1, finish + 1):match('[ \t]')
      or line:sub(finish + 1):gsub('[ \t]+$', '') == escape
    )
end

local function dockerfile_candidate(language_tree, tree, row, bufnr, cache)
  if not tree or not language_tree.lang or language_tree:lang() ~= 'dockerfile' then
    return nil
  end
  if not cache[tree] then
    local commands, continued, tokens = {}, {}, {}
    local root = tree:root()
    local escape = dockerfile_escape(root, bufnr)
    local function index(node)
      local kind = node:type()
      if kind == 'COPY' or kind == 'ADD' then
        if dockerfile_command(node, root, bufnr, escape) then
          local command_row = node:start()
          commands[command_row] = commands[command_row] or {}
          table.insert(commands[command_row], node)
          table.insert(tokens, node)
        end
      elseif
        kind == 'source_file'
        or kind == 'ERROR'
        or kind == 'copy_instruction'
        or kind == 'add_instruction'
        or kind == 'onbuild_instruction'
      then
        for child in node:iter_children() do
          index(child)
        end
      end
    end
    index(root)
    local _, _, end_row, end_col = root:range()
    -- The grammar knows only backslash continuations. Track Docker's actual
    -- escape directive within this tree, without permitting new extraction.
    for _, token in ipairs(tokens) do
      local command_row = token:start()
      if not continued[command_row] then
        local next_row = command_row
        while next_row <= end_row do
          local next_line = vim.api.nvim_buf_get_lines(bufnr, next_row, next_row + 1, false)[1]
            or ''
          if next_row == end_row then
            next_line = next_line:sub(1, end_col)
          end
          if next_row > command_row then
            continued[next_row] = token
          end
          if
            next_row == command_row
            or (not next_line:match('^[ \t]*#') and not next_line:match('^[ \t]*$'))
          then
            local tail = next_line:gsub('[ \t]+$', '')
            if tail:sub(-1) ~= escape or tail:sub(-2, -2) == escape then
              break
            end
          end
          next_row = next_row + 1
        end
      end
    end
    cache[tree] = { commands = commands, continued = continued }
  end
  if cache[tree][row] ~= nil then
    return cache[tree][row] or nil
  end
  local root = tree:root()
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  local root_row, root_col, end_row, end_col = root:range()
  local first = root_row == row and root_col or 0
  local last = end_row == row and math.min(end_col, #line) or #line
  local borrowed = cache[tree].continued[row]
  if borrowed and line:sub(first + 1, last):match('^[ \t]*#') then
    cache[tree][row] = false
    return nil
  end
  local commands = cache[tree].commands[row]
  local command = borrowed or (commands and commands[#commands])
  if not command then
    cache[tree][row] = false
    return nil
  end
  local start_col = borrowed and first or select(2, command:end_())
  local function skip_space(col)
    while col < last and line:sub(col + 1, col + 1):match('[ \t]') do
      col = col + 1
    end
    return col
  end
  start_col = skip_space(start_col)
  local escape = dockerfile_escape(root, bufnr)
  local candidate = {
    command = command,
    proof = { row, select(2, command:start()), row, last },
    quotes = {},
    valid = true,
    borrowed = borrowed ~= nil and borrowed ~= false,
  }
  local function word_end(pos, option)
    local marker = line:sub(pos, pos + 1) == '<<'
    while pos <= last do
      local char = line:sub(pos, pos)
      if char:match('[ \t]') then
        break
      end
      if char == escape then
        candidate.valid = candidate.valid and pos < last
        pos = pos + 2
      elseif char == '"' or char == "'" then
        local opening, quote = pos, char
        pos = pos + 1
        while pos <= last do
          char = line:sub(pos, pos)
          if (quote == '"' or option) and char == escape then
            pos = pos + 2
          elseif char == quote then
            break
          else
            pos = pos + 1
          end
        end
        table.insert(candidate.quotes, {
          row,
          opening - 1,
          row,
          math.min(pos, last),
          excluded = option or marker,
        })
        candidate.valid = candidate.valid and pos <= last
        pos = pos + 1
      else
        pos = pos + 1
      end
    end
    return pos
  end
  local pos = start_col + 1
  -- The grammar truncates quoted options at spaces and misses boolean flags.
  -- Lex complete leading flag words, retaining their quotes only to suppress
  -- false comments; option values are never eligible string targets.
  while pos <= last and line:sub(pos, pos + 1) == '--' do
    local first_option, finish = pos, word_end(pos, true)
    pos = skip_space(finish - 1) + 1
    if line:sub(first_option, finish - 1) == '--' then
      break
    end
  end
  start_col = pos - 1
  local json_form = line:sub(pos, pos) == '['
  escape = json_form and '\\' or escape
  local words = 0
  while pos <= last do
    words = words + 1
    pos = skip_space(word_end(pos, false) - 1) + 1
  end
  if json_form then
    local ok, json = pcall(vim.json.decode, line:sub(start_col + 1, last))
    candidate.valid = candidate.valid and ok and type(json) == 'table' and #json >= 2
    if candidate.valid then
      for _, value in ipairs(json) do
        candidate.valid = candidate.valid and type(value) == 'string'
      end
    end
  else
    candidate.valid = candidate.valid and words >= 2
  end
  -- A valid parsed instruction may continue its destination on another line.
  -- Keep its existing path-node extraction; error recovery stays single-line.
  local parent = command:parent()
  candidate.continued = not json_form
    and line:sub(last, last) == escape
    and not parent:has_error()
    and select(1, parent:end_()) > row
  cache[tree][row] = candidate
  return candidate
end

local function find_target(node, row, col, bufnr, candidate)
  if candidate then
    for _, range in ipairs(candidate.quotes) do
      if col >= range[2] and col < range[4] then
        if range.excluded then
          return nil, nil, nil, true
        end
        -- Continuation rows use proven path nodes for extraction. The command
        -- context is retained here only to withhold misparsed quoted comments.
        if candidate.borrowed then
          break
        end
        if not candidate.valid then
          if candidate.continued then
            break
          end
          return nil, nil, nil, true
        end
        return candidate.command, 'string', range
      end
    end
  end
  while node do
    local kind = node:type()
    if comment_node_types[kind] then
      -- Docker treats inline # in COPY/ADD arguments as data. Full-line
      -- comments never receive a candidate, including on continuation rows.
      if candidate then
        return nil, nil, nil, true
      end
      return node, 'comment'
    end
    if string_node_types[kind] or is_quoted_node(node) then
      return node, 'string'
    end
    local path_range = dockerfile_path_range(node, row, col, bufnr)
    if path_range then
      return node, 'string', path_range
    end
    node = node:parent()
  end
end

local function php_fence(content, bufnr)
  if not content or content:type() ~= 'code_fence_content' then
    return false
  end
  local parent = content:parent()
  local info = parent and child_of_type(parent, 'info_string')
  local lang = info and child_of_type(info, 'language')
  return lang and php.language(vim.treesitter.get_node_text(lang, bufnr):lower())
end

-- Validate the whole host fence once per injected tree, including the
-- bytes preceding the first opening tag. Adjacent line ranges are common.
local function php_scope(parser, bufnr, regions)
  local first = regions[1]
  if not first then
    return false
  end
  local row, col = first[1], first[2]
  for _, r in ipairs(regions) do
    if row ~= r[1] or col ~= r[2] then
      return false
    end
    row, col = r[3], r[4]
  end
  if parser:lang() ~= 'markdown' then
    return true
  end
  local tree = parser:tree_for_range({ first[1], first[2], row, col })
  local content = tree and tree:root():named_descendant_for_range(first[1], first[2], row, col)
  return php_fence(content, bufnr)
    and vim.deep_equal({ content:range() }, { first[1], first[2], row, col })
end

local function opaque_node_range(node, bufnr)
  if php_fence(node, bufnr) then
    return
  end
  local kind = node:type()
  if kind == 'frontmatter_js_block' then
    return { node:range() }
  end
  if kind == 'shell_fragment' then
    local parent = node:parent()
    if parent and parent:type() == 'shell_command' then
      return { node:range() }
    end
  end
  if kind == 'inline' then
    local parent = node:parent()
    local parent_type = parent and parent:type()
    -- markdown_inline has a parsed root named inline; it is not opaque.
    if
      parent_type == 'paragraph'
      or parent_type == 'atx_heading'
      or parent_type == 'setext_heading'
    then
      return { node:range() }
    end
  end
  if kind == 'heredoc_block' then
    local parent = node:parent()
    if parent and parent:type() == 'run_instruction' then
      -- Dockerfile block ranges include heredoc markers; keep only body lines.
      local first, last
      for child in node:iter_children() do
        if child:type() == 'heredoc_line' then
          first, last = first or child, child
        end
      end
      if first then
        local start_row, start_col = first:start()
        local end_row, end_col = last:end_()
        return { start_row, start_col, end_row, end_col }
      end
    end
  end
  if kind == 'raw_text' then
    local parent = node:parent()
    if parent and (parent:type() == 'script_element' or parent:type() == 'style_element') then
      return { node:range() }
    end
  end
  if kind == 'minus_metadata' or kind == 'plus_metadata' then
    local start_row, _, end_row = node:range()
    -- Frontmatter delimiters are Markdown structure, not embedded comments.
    return { start_row + 1, 0, end_row - 1, 0 }
  end
  if
    kind == 'code_fence_content'
    or kind == 'html_block'
    or kind == 'indented_code_block'
    or kind == 'pipe_table_cell'
  then
    return { node:range() }
  end
  if kind == 'body' or kind == 'chunk' then
    local parent = node:parent()
    if parent and parent:type() == 'script' then
      parent = parent:parent()
    end
    local parent_type = parent and parent:type()
    if
      parent_type == 'lua_statement'
      or parent_type == 'python_statement'
      or parent_type == 'ruby_statement'
    then
      return { node:range() }
    end
  end
end

local function opaque_range(node, bufnr)
  while node do
    local range = opaque_node_range(node, bufnr)
    if range then
      return range
    end
    node = node:parent()
  end
end

local function before(row, col, other_row, other_col)
  return row < other_row or (row == other_row and col < other_col)
end

local function contains(outer, inner)
  return not before(inner[1], inner[2], outer[1], outer[2])
    and not before(outer[3], outer[4], inner[3], inner[4])
end

local function safe_prefix_target(node, blocked_from, included)
  local range = { node:range() }
  if not contains({ 0, 0, blocked_from, 0 }, range) then
    return false
  end
  local ancestor = node
  -- The root can be erroneous solely because of the later heredoc. All
  -- other ancestors must prove the selected host target's classification.
  while ancestor:parent() do
    if ancestor:has_error() then
      return false
    end
    ancestor = ancestor:parent()
  end
  if #included == 0 then
    return true
  end
  for _, region in ipairs(included) do
    if contains(region, range) then
      return true
    end
  end
  return false
end

local function included_ranges(cache, language_tree, tree)
  local by_tree = cache[language_tree]
  if not by_tree then
    by_tree = {}
    cache[language_tree] = by_tree
    local regions = language_tree:included_regions() or {}
    for index, candidate in pairs(language_tree:trees()) do
      local ranges = {}
      for _, range in ipairs(regions[index] or {}) do
        -- LanguageTree regions include absolute byte offsets on some versions.
        table.insert(ranges, #range == 6 and { range[1], range[2], range[4], range[5] } or range)
      end
      by_tree[candidate] = ranges
    end
  end
  return by_tree[tree] or {}
end

local function intersect(range, included)
  local clipped = {}
  for _, region in ipairs(included) do
    local start = before(range[1], range[2], region[1], region[2]) and region or range
    local finish = before(range[3], range[4], region[3], region[4]) and range or region
    if before(start[1], start[2], finish[3], finish[4]) then
      table.insert(clipped, { start[1], start[2], finish[3], finish[4] })
    end
  end
  return clipped
end

-- Keep owners distinct while indexing their regions. The subtree end bound
-- also handles overlapping owners without scanning unrelated earlier regions.
local function region_index(groups)
  local entries = {}
  for owner, ranges in ipairs(groups) do
    for _, range in ipairs(ranges) do
      table.insert(entries, { range = range, owner = owner, order = #entries + 1 })
    end
  end
  table.sort(entries, function(a, b)
    return before(a.range[1], a.range[2], b.range[1], b.range[2])
  end)
  local function build(first, last)
    if first > last then
      return
    end
    local middle = math.floor((first + last) / 2)
    local entry = entries[middle]
    entry.left, entry.right = build(first, middle - 1), build(middle + 1, last)
    entry.finish = entry.range
    for _, child in pairs({ entry.left, entry.right }) do
      if before(entry.finish[3], entry.finish[4], child.finish[3], child.finish[4]) then
        entry.finish = child.finish
      end
    end
    return entry
  end
  local root = build(1, #entries)
  return {
    query = function(_, range)
      local matches = {}
      local function visit(entry)
        if not entry or before(entry.finish[3], entry.finish[4], range[1], range[2]) then
          return
        end
        visit(entry.left)
        if before(range[3], range[4], entry.range[1], entry.range[2]) then
          return
        end
        if not before(entry.range[3], entry.range[4], range[1], range[2]) then
          table.insert(matches, entry)
        end
        visit(entry.right)
      end
      visit(root)
      -- Retain the original tree/region order when several owners overlap.
      table.sort(matches, function(a, b)
        return a.order < b.order
      end)
      return matches
    end,
  }
end

local function effective_ranges(cache, language_tree, tree, parent_ranges, for_fallback)
  local included = included_ranges(cache, language_tree, tree)
  if not parent_ranges then
    return included
  end
  -- Older LanguageTree implementations did not clip nested injection ranges
  -- to their parent's disjoint regions. Preserve each parent tree's ownership;
  -- pooling regions would let a nested capture claim a different parent's code.
  local clipped = {}
  for _, range in ipairs(included) do
    local owned, overlapping = {}, {}
    local candidates = parent_ranges
    if parent_ranges.query then
      candidates = {}
      local by_owner = {}
      for _, entry in ipairs(parent_ranges:query(range)) do
        local regions = by_owner[entry.owner]
        if not regions then
          regions = {}
          by_owner[entry.owner] = regions
          table.insert(candidates, regions)
        end
        table.insert(regions, entry.range)
      end
    end
    for _, parent_regions in ipairs(candidates) do
      local start_owned, end_owned = false, false
      for _, region in ipairs(parent_regions) do
        start_owned = start_owned or contains(region, { range[1], range[2], range[1], range[2] })
        end_owned = end_owned or contains(region, { range[3], range[4], range[3], range[4] })
      end
      if start_owned and end_owned then
        vim.list_extend(owned, intersect(range, parent_regions))
      elseif for_fallback then
        vim.list_extend(overlapping, intersect(range, parent_regions))
      end
    end
    -- Unknown ownership permits no extraction. Its parsed overlap must also
    -- prevent regex fallback from reclassifying that content as unparsed.
    vim.list_extend(clipped, #owned > 0 and owned or overlapping)
  end
  return clipped
end

local function tree_in_regions(cache, language_tree, position, parent_ranges)
  for _, tree in pairs(language_tree:trees()) do
    for _, region in ipairs(effective_ranges(cache, language_tree, tree, parent_ranges)) do
      if contains(region, position) then
        return tree
      end
    end
  end
end

local function subtract(ranges, covered)
  local remaining = {}
  for _, range in ipairs(ranges) do
    if
      not before(range[1], range[2], covered[3], covered[4])
      or not before(covered[1], covered[2], range[3], range[4])
    then
      table.insert(remaining, range)
    else
      if before(range[1], range[2], covered[1], covered[2]) then
        table.insert(remaining, { range[1], range[2], covered[1], covered[2] })
      end
      if before(covered[3], covered[4], range[3], range[4]) then
        table.insert(remaining, { covered[3], covered[4], range[3], range[4] })
      end
    end
  end
  return remaining
end

local function merge_coverage(ranges)
  table.sort(ranges, function(a, b)
    return before(a[1], a[2], b[1], b[2])
  end)
  local merged = {}
  for _, range in ipairs(ranges) do
    local last = merged[#merged]
    if last and not before(last[3], last[4], range[1], range[2]) then
      if before(last[3], last[4], range[3], range[4]) then
        last[3], last[4] = range[3], range[4]
      end
    else
      -- Never mutate included-region metadata shared with another owner.
      table.insert(merged, { range[1], range[2], range[3], range[4] })
    end
  end
  return merged
end

local function uncovered_ranges(range, coverage)
  coverage = coverage or {}
  local first, last = 1, #coverage
  while first <= last do
    local middle = math.floor((first + last) / 2)
    local covered = coverage[middle]
    if before(range[1], range[2], covered[3], covered[4]) then
      last = middle - 1
    else
      first = middle + 1
    end
  end
  if
    first > #coverage or not before(coverage[first][1], coverage[first][2], range[3], range[4])
  then
    return { range }
  end

  local remaining, row, col = {}, range[1], range[2]
  for index = first, #coverage do
    local covered = coverage[index]
    if
      not before(covered[1], covered[2], range[3], range[4])
      or not before(row, col, range[3], range[4])
    then
      break
    end
    if before(row, col, covered[1], covered[2]) then
      table.insert(remaining, { row, col, covered[1], covered[2] })
    end
    row, col = covered[3], covered[4]
  end
  if before(row, col, range[3], range[4]) then
    table.insert(remaining, { row, col, range[3], range[4] })
  end
  return remaining
end

-- php_scope already proved adjacency and the exact Markdown fence.
local function fenced_comment(parser, included, node)
  if parser:lang() == 'markdown' and #included > 1 then
    local first, last = included[1], included[#included]
    return contains({ first[1], first[2], last[3], last[4] }, { node:range() })
  end
end

local function get_target_text(node, bufnr, injected, php_comment)
  local text = vim.treesitter.get_node_text(node, bufnr)
  if php_comment then
    return php.comment(text, true)
  end
  local slash_comment = node:type() == 'single_line_comment' or node:type() == 'js_comment'
  -- Restored comment forms need node-bounded cleaning even in the host tree.
  if
    not comment_node_types[node:type()]
    or (not injected and node:type() ~= 'marginalia' and not slash_comment)
  then
    return text
  end
  -- Clean only a proven comment node. The host commentstring and a generic
  -- list of prefixes can otherwise strip punctuation from the actual body.
  local range = { node:range() }
  local cleaned
  if range[1] == range[3] then
    cleaned = regex.get_comment_at_line(bufnr, range[1], nil, range)
  else
    cleaned = regex.get_all_comments(bufnr, range)[range[1]]
  end
  return cleaned or (slash_comment and '' or text)
end

-- Restrict admission to the first top-level markup with a known starting context.
-- A plain assignment can inject its own HTML heredoc. It does not emit markup.
local function initial_markup(node, bufnr)
  if not node:parent() then
    return false
  end
  local n = node:parent():type() == 'text_interpolation' and node:parent() or node
  if not n:parent() or n:parent():type() ~= 'program' then
    return false
  end
  for sibling in n:parent():iter_children() do
    if sibling == n then
      return true
    end
    local kind = sibling:type()
    if kind == 'expression_statement' then
      local assignment = sibling:named_child(0)
      local value = assignment
        and assignment:type() == 'assignment_expression'
        and assignment:named_child(1)
      if not value or assignment:named_child(0):type() ~= 'variable_name' then
        return false
      end
      local t = value:type()
      if t == 'heredoc' then
        local body = child_of_type(value, 'heredoc_body')
        if not body then
          return false
        end
        for part in body:iter_children() do
          if part:type() ~= 'string_content' then
            return false
          end
        end
      end
      if t ~= 'integer' and t ~= 'nowdoc' and t ~= 'heredoc' and t ~= 'string' then
        return false
      end
    elseif kind == 'php_tag' then
      if not php.valid_tag(sibling, bufnr, false) then
        return false
      end
    elseif kind ~= 'comment' then
      return false
    end
    if sibling:has_error() then
      return false
    end
  end
end

local wrapper = {
  p = true,
  div = true,
  span = true,
  main = true,
  body = true,
  html = true,
  head = true,
  section = true,
  a = true,
  button = true,
}
local embedded = { script_element = 'javascript', style_element = 'css' }

-- Only accept complete, simple units. Attributes are context, never targets.
local function simple_unit(node, bufnr, depth)
  if depth > 64 then
    return false
  end
  local kind = node:type()
  local function source(n)
    return vim.treesitter.get_node_text(n, bufnr)
  end
  if kind == 'text' then
    return not source(node):find('<', 1, true)
  end
  if kind == 'doctype' then
    return source(node):lower() == '<!doctype html>'
  end
  if kind == 'comment' then
    return source(node):match('^<!%-%-[^<>]*%-%->$') ~= nil
  end
  if kind ~= 'element' and not embedded[kind] then
    return false
  end
  local last = node:named_child_count() - 1
  if last < 1 then
    return false
  end
  local open = node:named_child(0)
  local tag = child_of_type(open, 'tag_name')
  if not tag or open:type() ~= 'start_tag' then
    return false
  end
  local name = source(tag):lower()
  local start = source(open):lower()
  if
    start:sub(2, -2):find('[<>\v]')
    or source(node:named_child(last)):lower() ~= '</' .. name .. '>'
  then
    return false
  end
  if embedded[kind] then
    local body = node:named_child(1)
    if
      name .. '_element' ~= kind
      or start ~= '<' .. name .. '>'
      or last ~= 2
      or body:type() ~= 'raw_text'
    then
      return false
    end
    local raw = source(body):lower()
    return not raw:find('<!--', 1, true) and not raw:find('</' .. name .. '[>/ \t\n\f\r]')
  end
  if not wrapper[name] or start:match('^<([^> \t\n\f\r]+)') ~= name then
    return false
  end
  local has_button = name == 'button'
  for i = 1, last - 1 do
    local valid, child_button = simple_unit(node:named_child(i), bufnr, depth + 1)
    if not valid or (name == 'button' and child_button) then
      return false
    end
    has_button = has_button or child_button
  end
  return true, has_button
end

-- Remember only the continuous prefix of complete HTML units. Recheck the
-- PHP fragment and selected injection on every lookup, even without edits.
local prefixes = setmetatable({}, { __mode = 'k' })
local function valid_prefix(owner, fragment, node, bufnr)
  local root = owner:root()
  if node == root then
    return false
  end
  local buf = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local prefix = prefixes[owner]
  if
    not prefix
    or prefix.buf ~= buf
    or prefix.tick ~= tick
    or not vim.deep_equal(prefix.fragment, fragment)
  then
    prefix = { buf = buf, tick = tick, fragment = fragment, index = 0, stop = -1 }
    prefixes[owner] = prefix
  end

  local _, _, finish = node:end_()
  while finish > prefix.stop do
    -- Once a unit is ambiguous, only nodes before it can still be verified.
    if prefix.blocked then
      return false
    end
    local part = root:child(prefix.index)
    local valid, has_button
    if part and not part:has_error() and contains(fragment, { part:range() }) then
      valid, has_button = simple_unit(part, buf, 1)
    end
    if not valid then
      prefix.blocked = true
      return false
    end
    if has_button and not prefix.before_button then
      prefix.before_button = prefix.stop
    end
    prefix.index = prefix.index + 1
    prefix.stop = select(3, part:end_())
  end
  return node:type() ~= 'raw_text' or not prefix.before_button or finish <= prefix.before_button
end

local function embedded_target(tree, body, pos)
  if tree:root():has_error() then
    return
  end
  local node = tree:root():named_descendant_for_range(unpack(pos))
  while node and contains(body, { node:range() }) do
    local kind = node:type()
    if kind == 'template_substitution' then
      return
    end
    if kind == 'template_string' and child_of_type(node, 'template_substitution') then
      return
    end
    if kind == 'template_string' or kind == 'string' or kind == 'string_value' then
      return node, 'string'
    end
    if comment_node_types[kind] then
      return node, 'comment'
    end
    node = node:parent()
  end
end

-- HTML may combine later fragments. Only the first can establish context.
-- A script or style tree must cover just its own raw_text.
local function matching_tree(cache, language, range, combined)
  local match
  for _, tree in pairs(language:trees()) do
    local ranges = included_ranges(cache, language, tree)
    if vim.deep_equal(ranges[1], range) then
      if #ranges == 1 then
        return tree
      end
      if combined then
        if match then
          return nil
        end
        match = tree
      end
    end
  end
  return match
end

local function php_target(host, markup, cache, bufnr, position)
  local html = host:children().html
  local fragment = { markup:range() }
  if not html or not contains(fragment, position) or not initial_markup(markup, bufnr) then
    return
  end
  local owner = matching_tree(cache, html, fragment, true)
  if not owner then
    return
  end
  local node = owner:root():named_descendant_for_range(unpack(position))
  if not node or not valid_prefix(owner, fragment, node, bufnr) then
    return
  end
  if node:type() == 'text' or node:type() == 'comment' then
    local parent = node:parent():type()
    if parent ~= 'document' and parent ~= 'element' then
      return
    end
    return node, node:type() == 'text' and 'string' or 'comment'
  end
  if node:type() ~= 'raw_text' then
    return
  end
  local lang = embedded[node:parent():type()]
  local child = lang and html:children()[lang]
  if not child then
    return
  end
  local body = { node:range() }
  local tree = matching_tree(cache, child, body, false)
  if tree then
    return embedded_target(tree, body, position)
  end
end

local function extract_php_markup(node, kind, bufnr)
  local raw = vim.treesitter.get_node_text(node, bufnr)
  if kind == 'comment' then
    return php.comment(raw), 'bounded_comment', true
  end
  if node:type() == 'text' then
    return raw, 'string', true
  end
  return php.quoted(raw, node:type() == 'string'), 'bounded_string', true
end

---@param bufnr number
---@param row number
---@param col number
---@param active? vim.treesitter.LanguageTree
---@return string?, string?, boolean handled, table? fallback_range
function M.get_text_at_position(bufnr, row, col, active)
  if not config.config.targets.comment and not config.config.targets.string then
    return nil, nil, true
  end
  local parser, blocked, comments_only = get_parser(bufnr, active)
  if blocked == true or (blocked and row >= blocked) then
    return nil, nil, true
  end
  if not parser then
    return nil, nil, false
  end

  -- Cache raw regions only for this fully parsed request. Parent clipping is
  -- context-dependent and must still be computed for each use.
  local range_cache = {}
  local dockerfile_cache = {}
  local range = { row, col, row, col + 1 }
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
  local previous_range = col > 0 and line and col == #line and { row, col - 1, row, col } or nil
  local function tree_at(language_tree, position, parent_ranges)
    if language_tree == parser then
      return language_tree:tree_for_range(position)
    end
    -- Neovim 0.10 contains/tree_for_range use the envelope of combined
    -- regions. Gaps belong to the host or a sibling, not this injection.
    return tree_in_regions(range_cache, language_tree, position, parent_ranges)
  end
  -- Resolve the insertion point before walking up to an enclosing PHP string.
  -- The original and recovery trees must give the comment the same priority.
  local function hover_node(root, is_php)
    if is_php and previous_range then
      local prev = root:named_descendant_for_range(unpack(previous_range))
      if prev and prev:type() == 'comment' then
        return prev
      end
    end
    return root:named_descendant_for_range(row, col, row, col)
  end
  local function resolve(language_tree, parent_ranges, ownership_ranges)
    local is_php = language_tree.lang and language_tree:lang() == 'php'
    local tree = tree_at(language_tree, range, parent_ranges)
    local node = tree and hover_node(tree:root(), is_php)
    local path_candidate = dockerfile_candidate(language_tree, tree, row, bufnr, dockerfile_cache)
    local target, category, target_range, withheld =
      find_target(node, row, col, bufnr, path_candidate)
    if withheld then
      return nil, nil, true
    end
    -- Insert-mode EOL lies at a comment's half-open end. Resolve only comments
    -- (or unparsed embedded content) there; do not expand string/code targets.
    if not target and previous_range then
      local previous_tree = tree_at(language_tree, previous_range, parent_ranges)
      local previous_node = previous_tree
        and previous_tree:root():named_descendant_for_range(row, col - 1, row, col - 1)
      local previous_candidate =
        dockerfile_candidate(language_tree, previous_tree, row, bufnr, dockerfile_cache)
      local previous_target, previous_category, _, previous_withheld =
        find_target(previous_node, row, col - 1, bufnr, previous_candidate)
      if previous_withheld then
        return nil, nil, true
      end
      if previous_category == 'comment' then
        local end_row, end_col = previous_target:end_()
        if end_row == row and end_col == col then
          tree, node, target, category =
            previous_tree, previous_node, previous_target, previous_category
        end
      elseif
        previous_target
        and previous_target:type() == 'text'
        and language_tree == parser
        and is_php
      then
        -- An explicit EOF can exclude the insertion point. Recover the
        -- container only; the markup resolver still requires an ending comment.
        tree, node, target = previous_tree, previous_node, previous_target
      elseif not previous_target and opaque_range(previous_node, bufnr) then
        tree, node = previous_tree, previous_node
      elseif not tree and is_php then
        tree = previous_tree
      end
    end
    local included = effective_ranges(range_cache, language_tree, tree, parent_ranges)
    if is_php then
      if not tree or blocked then
        return nil, nil, true
      end
      local injected = language_tree ~= parser
      if injected and not php_scope(parser, bufnr, included) then
        return nil, nil, true
      end
      local owned, _, recovered = php.ownership(tree, bufnr, row, col, not target)
      if recovered then
        node = hover_node(recovered, true)
        target, category = find_target(node, row, col, bufnr)
      end
      if not target or (comments_only and category ~= 'comment') or not owned(target) then
        return nil, nil, true
      end
      if target:type() == 'text' and injected then
        if
          parser:lang() ~= 'markdown'
          or not initial_markup(target, bufnr)
          or not vim.treesitter.get_node_text(target, bufnr):match('^[^<>\n\r]+\r?\n?$')
        then
          return nil, nil, true
        end
      elseif target:type() == 'text' then
        local picked, kind = php_target(language_tree, target, range_cache, bufnr, range)
        if not picked and previous_range then
          local prev, previous_kind =
            php_target(language_tree, target, range_cache, bufnr, previous_range)
          if previous_kind == 'comment' then
            local er, ec = prev:end_()
            if er == row and ec == col then
              picked, kind = prev, previous_kind
            end
          end
        end
        if not picked or not config.config.targets[kind] then
          return nil, nil, true
        end
        return extract_php_markup(picked, kind, bufnr)
      end
    end
    if target then
      if blocked and not safe_prefix_target(target, blocked, included) then
        return nil, nil, true
      end
      if not config.config.targets[category] then
        return nil, nil, true
      end
      if language_tree ~= parser or (#included > 0 and target_range) then
        local contained = is_php
          and category == 'comment'
          and fenced_comment(parser, included, target)
        for _, region in ipairs(included) do
          local proof = path_candidate and target == path_candidate.command and path_candidate.proof
            or target_range
            or { target:range() }
          contained = contained or contains(region, proof)
        end
        if not contained then
          return nil, nil, true
        end
      end
      if target_range then
        local text = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
        return text and text:sub(target_range[2] + 2, target_range[4] - 1), 'string', true
      end
      if target:type() == 'encapsed_string' then
        -- PHP interpolation may contain quotes and span lines. Its parser
        -- already owns the complete string; do not rescan delimiters with regex.
        local text = not target:has_error() and vim.treesitter.get_node_text(target, bufnr)
        return text and text:match('^[bB]?"(.*)"$') or nil, 'string', true
      end
      if is_quoted_node(target) then
        if not is_complete_quoted_node(target) then
          return nil, 'string', true
        end
        local text = regex.get_string_at_position(bufnr, row, col, { target:range() })
        return text, 'string', true
      end
      if target:type() == 'marginalia' then
        return get_target_text(target, bufnr, language_tree ~= parser), 'bounded_comment', true
      end
      if is_php and category == 'comment' then
        return get_target_text(target, bufnr, false, true), 'bounded_comment', true
      end
      return get_target_text(target, bufnr, language_tree ~= parser),
        language_tree == parser and node:type() or category,
        true
    end
    if blocked then
      -- A known compatibility boundary permits host targets only, never
      -- injected classifications or regex fallback in unparsed content.
      return nil, nil, true
    end

    -- Coverage ownership needs every parent tree, even when the cursor has
    -- selected only one. A sibling's valid hull must not become ambiguous here.
    local child_ownership
    if language_tree ~= parser then
      child_ownership = {}
      for _, candidate in pairs(language_tree:trees()) do
        table.insert(
          child_ownership,
          effective_ranges(range_cache, language_tree, candidate, ownership_ranges)
        )
      end
      child_ownership = region_index(child_ownership)
    end

    -- Host strings/comments retain their existing translation unit and targets.
    -- Only descend into injections when the host has no eligible category.
    local child_ranges = language_tree ~= parser and region_index({ included }) or nil
    for _, child in pairs(language_tree:children()) do
      if
        tree_at(child, range, child_ranges)
        or (previous_range and tree_at(child, previous_range, child_ranges))
      then
        return resolve(child, child_ranges, child_ownership)
      end
    end

    local fallback_range = opaque_range(node, bufnr)
    if not fallback_range then
      return nil, nil, true
    end
    local remaining = language_tree ~= parser and intersect(fallback_range, included)
      or { fallback_range }
    -- A neighboring parsed child can occupy part of the same opaque line.
    -- Regex may inspect only the unparsed fragment containing the cursor.
    for _, child in pairs(language_tree:children()) do
      for _, child_tree in pairs(child:trees()) do
        for _, covered in
          ipairs(effective_ranges(range_cache, child, child_tree, child_ownership, true))
        do
          remaining = subtract(remaining, covered)
        end
      end
    end
    for _, fragment in ipairs(remaining) do
      if contains(fragment, previous_range or range) then
        return nil, nil, false, fragment
      end
    end
    return nil, nil, true
  end

  return resolve(parser)
end

---@param bufnr number
---@param active? vim.treesitter.LanguageTree
---@return table<number, string>, boolean handled, table fallback_ranges, table? php_comments
function M.get_all_comments(bufnr, active)
  if not config.config.targets.comment then
    return {}, true, {}
  end
  local parser, blocked, comments_only = get_parser(bufnr, active)
  if blocked == true then
    return {}, true, {}
  end
  if not parser then
    return {}, false, {}
  end

  local comments, opaque, coverage, range_cache, dockerfile_cache = {}, {}, {}, {}, {}
  local ancestors, php_comments = {}, {}
  local function inside_host_target(node)
    local row, col = node:start()
    local point = { row, col, row, col + 1 }
    for _, ancestor in ipairs(ancestors) do
      local host, tree = ancestor.language_tree
      if host == parser then
        tree = host:tree_for_range(point)
      else
        for _, entry in ipairs(ancestor.index:query(point)) do
          if contains(entry.range, point) then
            tree = ancestor.trees[entry.owner]
            break
          end
        end
      end
      local host_node = tree and tree:root():named_descendant_for_range(row, col, row, col)
      local candidate = dockerfile_candidate(host, tree, row, bufnr, dockerfile_cache)
      local target, _, _, withheld = find_target(host_node, row, col, bufnr, candidate)
      if target or withheld then
        return true
      end
    end
    return false
  end

  local function collect(language_tree, parent_ranges)
    local language_ranges, trees = {}, {}
    for _, tree in pairs(language_tree:trees()) do
      table.insert(
        language_ranges,
        effective_ranges(range_cache, language_tree, tree, parent_ranges)
      )
      table.insert(trees, tree)
    end
    local index = region_index(language_ranges)
    for owner, tree in ipairs(trees) do
      local included = language_ranges[owner]
      local is_php = language_tree.lang and language_tree:lang() == 'php'
      local owned, recovered_comments
      if is_php and (language_tree == parser or php_scope(parser, bufnr, included)) then
        owned, recovered_comments = php.ownership(tree, bufnr)
      end
      local function candidates(range)
        if #included <= 1 then
          return included
        end
        local ranges = {}
        for _, entry in ipairs(index:query(range)) do
          if entry.owner == owner then
            table.insert(ranges, entry.range)
          end
        end
        return ranges
      end
      for _, range in
        ipairs(effective_ranges(range_cache, language_tree, tree, parent_ranges, true))
      do
        for _, ancestor in ipairs(ancestors) do
          local host = ancestor.language_tree
          coverage[host] = coverage[host] or {}
          table.insert(coverage[host], range)
        end
      end

      local function traverse(node)
        if blocked and node:start() >= blocked then
          return
        end
        if comment_node_types[node:type()] then
          if is_php and (not owned or not owned(node)) then
            return
          end
          if blocked and not safe_prefix_target(node, blocked, included) then
            return
          end
          local candidate =
            dockerfile_candidate(language_tree, tree, node:start(), bufnr, dockerfile_cache)
          if candidate then
            return
          end
          if inside_host_target(node) then
            return
          end
          if #ancestors > 0 then
            local contained = is_php and fenced_comment(parser, included, node)
            local node_range = { node:range() }
            for _, range in ipairs(candidates(node_range)) do
              contained = contained or contains(range, node_range)
            end
            -- A combined injection can span disjoint regions. Do not extract
            -- intervening host code as part of a contiguous comment node.
            if not contained then
              return
            end
          end
          local text = get_target_text(node, bufnr, #ancestors > 0, is_php)
          if text and text ~= '' then
            comments[node:start()] = text
            php_comments[node:start()] = is_php
          end
          return
        end

        local range = opaque_node_range(node, bufnr)
        if range and not blocked and not comments_only and not inside_host_target(node) then
          local ranges = #ancestors > 0 and intersect(range, candidates(range)) or { range }
          for _, clipped in ipairs(ranges) do
            table.insert(opaque, { range = clipped, language_tree = language_tree })
          end
        end
        for child in node:iter_children() do
          traverse(child)
        end
      end
      traverse(tree:root())
      if recovered_comments then
        for _, comment in ipairs(recovered_comments) do
          traverse(comment)
        end
      end
    end
    if blocked or comments_only then
      return
    end

    table.insert(ancestors, { language_tree = language_tree, index = index, trees = trees })
    for _, child in pairs(language_tree:children()) do
      collect(child, language_tree ~= parser and index or nil)
    end
    table.remove(ancestors)
  end
  collect(parser)

  for host, ranges in pairs(coverage) do
    coverage[host] = merge_coverage(ranges)
  end
  local fallback_ranges = {}
  for _, region in ipairs(opaque) do
    vim.list_extend(fallback_ranges, uncovered_ranges(region.range, coverage[region.language_tree]))
  end
  return comments, true, fallback_ranges, php_comments
end

return M
