local M = {}

local config = require('comment-translate.config')
local regex = require('comment-translate.parser.regex')
local php_paths = require('comment-translate.parser.php_paths')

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

local function get_parser(bufnr)
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
  if not ok or not parser then
    return nil
  end
  -- Parse all injection ranges on first use, including on Neovim 0.10.
  local parsed, trees = pcall(parser.parse, parser, true)
  if not parsed or not trees or not trees[1] or not trees[1]:root() then
    return nil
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

-- Tree-sitter HTML can parse a quoted value as a comment child.
local function quoted_attribute(node)
  while node do
    if node:type() == 'quoted_attribute_value' then
      return node
    end
    node = node:parent()
  end
end

local function find_target(node, row, col, bufnr, candidate, php_html)
  if php_html then
    local value = quoted_attribute(node)
    if value then
      return value, 'string'
    end
    if node and node:type() == 'attribute_value' then
      -- The interpolation query can inject only the middle of an unquoted value.
      return nil, nil, nil, true
    end
  end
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

local function opaque_node_range(node)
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

local function opaque_range(node)
  while node do
    local range = opaque_node_range(node)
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

-- Unicode White_Space applies only to injected HTML comment boundaries.
local html_comment_whitespace = ' \t\n\v\f\r'
  .. vim.fn.list2str({ 0x0085, 0x00a0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 })
  .. vim.fn.list2str(vim.fn.range(0x2000, 0x200a))

-- Vim's trim() also consumes combining marks attached to a space.
-- Match individual UTF-8 code points and preserve the original interior.
local function trim_html_comment(body)
  local first, last = 1, #body
  while first <= last do
    local char = body:match('^.[\128-\191]*', first)
    if not html_comment_whitespace:find(char, 1, true) then
      break
    end
    first = first + #char
  end
  while last >= first do
    local start = last
    while start > first and body:byte(start) >= 128 and body:byte(start) < 192 do
      start = start - 1
    end
    if not html_comment_whitespace:find(body:sub(start, last), 1, true) then
      break
    end
    last = start - 1
  end
  return body:sub(first, last)
end

local function get_target_text(node, bufnr, injected, lang)
  local text = vim.treesitter.get_node_text(node, bufnr)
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
    if injected and lang == 'html' then
      local body = text:match('^<!%-%-(.*)%-%->$')
      if body then
        return trim_html_comment(body), 'html_comment'
      end
    end
    cleaned = regex.get_comment_at_line(bufnr, range[1], nil, range)
  else
    cleaned = regex.get_all_comments(bufnr, range)[range[1]]
  end
  return cleaned or (slash_comment and '' or text)
end

-- A separately parsed HTML fragment can look like plain text even inside a
-- script. Reconstruct only the owning PHP tree's HTML regions as a veto.
-- Never extract from this combined tree or replace the buffer's parser.
local html_context_cache = setmetatable({}, { __mode = 'k' })

local function current_injections(queries)
  for lang, previous in pairs(queries) do
    local ok, current = pcall(vim.treesitter.query.get, lang, 'injections')
    if not ok or previous ~= (current or false) then
      return false
    end
  end
  return true
end

local function parse_regions(bufnr, lang, ranges, projections, slot)
  local ok, root, language_tree = pcall(function()
    local cached = projections and projections[slot]
    if cached and vim.deep_equal(cached.ranges, ranges) then
      return cached.root, cached.parser
    end
    local region = vim.deepcopy(ranges)
    table.sort(region, function(a, b)
      return before(a[1], a[2], b[1], b[2])
    end)
    local parser = require('vim.treesitter.languagetree').new(bufnr, lang, {})
    parser:set_included_regions({ region })
    local parsed = parser:parse(true)[1]:root()
    if projections then
      parser:for_each_tree(function(_, owner)
        projections.queries[owner:lang()] = true
      end)
      projections[slot] = { ranges = vim.deepcopy(ranges), root = parsed, parser = parser }
    end
    return parsed, parser
  end)
  if ok then
    return root, language_tree
  end
end

local function php_html_context(bufnr, child, tree, parent_ranges, cache)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local projections = html_context_cache[child]
  if not projections or projections.tick ~= tick or not current_injections(projections.queries) then
    projections = { tick = tick, queries = {} }
    html_context_cache[child] = projections
  end
  local trees = child:trees()
  local first = next(trees)
  if not next(trees, first) then
    return tree:root(), effective_ranges(cache, child, tree, parent_ranges), nil, projections
  end
  local ranges = {}
  for _, candidate in pairs(trees) do
    vim.list_extend(ranges, effective_ranges(cache, child, candidate, parent_ranges))
  end
  local root, parser = parse_regions(bufnr, 'html', ranges, projections, 'combined')
  return root, ranges, parser, projections
end

-- In PHP templates these HTML nodes contain code even if no nested
-- injection is installed. Let only the embedded parser select a target.
local function html_code_container(node, bufnr)
  local container, language
  local parent = node:parent()
  if node:type() == 'quoted_attribute_value' and parent and parent:type() == 'attribute' then
    local attr = child_of_type(parent, 'attribute_name')
    local name = attr and vim.treesitter.get_node_text(attr, bufnr):lower()
    if name and (name == 'style' or name:match('^on[a-z]+$')) then
      container, language = node, name == 'style' and 'css' or 'javascript'
    end
  end
  -- Python source can parse as nested HTML, even another Python element.
  -- Keep the outermost owner, excluding its own opening and closing tags.
  local child
  while node do
    if node:type() == 'element' and child ~= 'start_tag' and child ~= 'end_tag' then
      local opening = child_of_type(node, 'start_tag')
      local tag = opening and child_of_type(opening, 'tag_name')
      local name = tag and vim.treesitter.get_node_text(tag, bufnr):lower()
      if name == 'py-script' or name == 'py-repl' then
        container, language = node, 'python'
      end
    end
    child, node = node:type(), node:parent()
  end
  return container, language
end

local function code_at(html, bufnr, row, col)
  local node = html:named_descendant_for_range(row, col, row, col)
  if node and node:type() == 'raw_text' then
    return node:parent()
  end
  if node and (node:type() == 'script_element' or node:type() == 'style_element') then
    return node
  end
  if node then
    return html_code_container(quoted_attribute(node) or node, bufnr)
  end
end

local function conditional(node)
  return node and (node:type() == 'if_statement' or node:type() == 'switch_statement')
end

-- HTML text modes can outlive the element node during Tree-sitter error recovery.
local text_elements = {
  script = 'code',
  style = 'code',
  title = 'rcdata',
  textarea = 'rcdata',
  iframe = 'raw',
  xmp = 'raw',
  noembed = 'raw',
  noframes = 'raw',
  plaintext = 'raw',
  noscript = 'unknown',
}

local function in_html_namespace(tag, bufnr)
  local ancestor = tag:parent()
  while ancestor do
    if ancestor:type() == 'element' then
      local opening = child_of_type(ancestor, 'start_tag')
      local name_node = opening and opening ~= tag and child_of_type(opening, 'tag_name')
      local name = name_node and vim.treesitter.get_node_text(name_node, bufnr):lower()
      if name == 'svg' or name == 'math' then
        return false
      end
      if name == 'foreignobject' or name == 'desc' or name == 'title' then
        return true
      end
    end
    ancestor = ancestor:parent()
  end
  return true
end

local text_mode_cache = setmetatable({}, { __mode = 'k' })

-- In double-escaped script data, </script> changes escape state without
-- closing the element. A recovered HTML tree cannot prove where it ends.
local function ambiguous_script_end(span, closing, regions, bufnr)
  local start = span.escaped or span.start
  local content = { start[1], start[2], closing:start() }
  local included, parts = {}, {}
  for _, entry in ipairs(regions:query(content)) do
    table.insert(included, entry.range)
  end
  for _, range in ipairs(intersect(content, included)) do
    local lines = vim.api.nvim_buf_get_text(bufnr, range[1], range[2], range[3], range[4], {})
    table.insert(parts, table.concat(lines, '\n'))
  end
  local text = table.concat(parts)
  local reset
  for after in text:gmatch('%-%->()') do
    reset = after
  end
  local escaped = not reset and span.escaped and 1 or text:find('<!--', reset or 1, true)
  return escaped and text:lower():find('<script[ \t\r\n\f/>]', escaped)
end

local function closing_position(name, tag, capture, bufnr)
  local pattern = '^</' .. name .. '[ \t\r\n\f]*>'
  if capture == 'close' then
    if vim.treesitter.get_node_text(tag, bufnr):lower():match(pattern .. '$') then
      return { tag:end_() }
    end
  elseif capture == 'orphan' and text_elements[name] == 'code' then
    local row, col = tag:start()
    local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
    local token = line:sub(col + 1):lower():match(pattern)
    if token then
      return { row, col + #token }
    end
  end
end

local function html_text_modes(tree, bufnr, included)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local modes = text_mode_cache[tree]
  if modes and modes.tick == tick and vim.deep_equal(modes.ranges, included) then
    return modes
  end
  modes = { tick = tick, ranges = included }
  local tags = vim.treesitter.query.parse(
    'html',
    '[(start_tag) @open (self_closing_tag) @open (end_tag) @close (ERROR "</" @orphan)]'
  )
  local active, regions
  for id, tag in tags:iter_captures(tree:root(), bufnr) do
    local name_node = child_of_type(tag, 'tag_name')
    local name = name_node and vim.treesitter.get_node_text(name_node, bufnr):lower()
    if
      not active
      and tags.captures[id] == 'open'
      and text_elements[name]
      and in_html_namespace(tag, bufnr)
    then
      active = { name = name, start = { tag:end_() } }
      if text_elements[name] == 'code' then
        -- HTML recovery can detach nodes after a false end tag such as </script-item>.
        local body = tag:next_named_sibling()
        if body and body:type() == 'raw_text' then
          active.body = { body:range() }
        end
      end
      table.insert(modes, active)
    elseif active and active.name ~= 'plaintext' then
      local finish = closing_position(active.name, tag, tags.captures[id], bufnr)
      if finish then
        if active.name == 'script' then
          regions = regions or region_index({ included })
        end
        if active.name == 'script' and ambiguous_script_end(active, tag, regions, bufnr) then
          active.escaped = finish
        else
          active.finish = finish
          active = nil
        end
      end
    end
  end
  text_mode_cache[tree] = modes
  return modes
end

local function html_text_mode(tree, bufnr, row, col, included)
  for _, span in ipairs(html_text_modes(tree, bufnr, included)) do
    if before(row, col, unpack(span.start)) then
      break
    end
    if not span.finish or before(row, col, unpack(span.finish)) then
      if span.body and contains(span.body, { row, col, row, col }) then
        return nil
      end
      local mode = text_elements[span.name]
      return mode == 'code' and 'unknown' or mode
    end
  end
end

-- Recovery can drop an opener (implicit close) or manufacture a closer by
-- joining fragments. Check the source at every gap before trusting either tree.
local function uncertain_tag(ranges, bufnr, row, col)
  local ordered = vim.list_extend({}, ranges)
  table.sort(ordered, function(a, b)
    return before(a[1], a[2], b[1], b[2])
  end)
  local pending
  for _, region in ipairs(ordered) do
    local sr, sc, er, ec = unpack(region)
    if not before(sr, sc, row, col) then
      break
    end
    local gap = before(er, ec, row, col)
    if not gap and not pending then
      break
    end
    if not gap then
      er, ec = row, col
    end
    local fragment = table.concat(vim.api.nvim_buf_get_text(bufnr, sr, sc, er, ec, {}), '\n')
    if pending then
      -- Resume only for a simple, fully delimited element. Never guess the
      -- output of an expression or accept an unrelated nested closing tag.
      local php =
        table.concat(vim.api.nvim_buf_get_text(bufnr, pending.row, pending.col, sr, sc, {}), '\n')
      local literal = php:match('^<%?=%s*"([%w%-]+)"%s*%?>$')
        or php:match("^<%?=%s*'([%w%-]+)'%s*%?>$")
        or (php:match('^<%?php%s+%?>$') and '')
      local suffix, close = fragment:match('^([%w%-]*)>[^<]*</([%w%-]+)%s*>')
      if
        not literal
        or not suffix
        or pending.prefix .. suffix == ''
        or close:lower() == 'plaintext'
        or (pending.prefix .. literal .. suffix):lower() ~= close:lower()
      then
        return true
      end
      pending = nil
    end
    if gap then
      if fragment:match('</[^<>]*$') then
        return true
      end
      local prefix = fragment:match('<([^%s/<>]*)$')
      if prefix and (prefix == '' or prefix:match('^[a-zA-Z]')) then
        pending = { prefix = prefix, row = er, col = ec }
      end
    end
  end
  return pending ~= nil
end

-- A later iteration can read an apparent HTML comment as raw text and
-- expose a different opener inside it. Check the source across all arms.
local function changes_loop_mode(loop, modes, bufnr, row, col)
  for _, span in ipairs(modes) do
    if
      contains(loop, { span.start[1], span.start[2], unpack(span.start) })
      and (not span.finish or before(loop[3], loop[4], unpack(span.finish)))
    then
      if before(row, col, loop[3], loop[4]) then
        return true
      end
      local lines = vim.api.nvim_buf_get_text(bufnr, loop[1], loop[2], loop[3], loop[4], {})
      for name in table.concat(lines, '\n'):lower():gmatch('<([a-z][^%s/>]*)') do
        if name ~= span.name then
          return true
        end
      end
    end
  end
  return false
end

local function ambiguous_php_markup(target, html, context, ranges, boundaries, row, col, bufnr)
  if not context or uncertain_tag(ranges, bufnr, row, col) then
    return true
  end
  if boundaries.loops then
    for _, loop in ipairs(boundaries.loops) do
      if
        before(loop[1], loop[2], row, col)
        and changes_loop_mode(loop, html_text_modes(context:tree(), bufnr, ranges), bufnr, row, col)
      then
        return true
      end
    end
  end
  -- A PHP gap in the attribute name can disguise an event handler or style.
  local node = context:named_descendant_for_range(row, col, row, col)
  local value = quoted_attribute(node)
  if value then
    local attribute = value:parent()
    if attribute then
      local ar, ac = attribute:start()
      local tr, tc = target:start()
      -- PHP may have emitted a prefix immediately before the visible name.
      local prefix = ar == tr
        and ac == tc
        and (
          ac == 0
          or vim.api.nvim_buf_get_lines(bufnr, ar, ar + 1, false)[1]:sub(ac, ac):match('%S')
        )
      if prefix or not contains({ target:range() }, { attribute:range() }) then
        return true
      end
    end
  end
  -- Require the entire token, from "<" through the separator after the
  -- name. A PHP gap at either edge can supply a prefix or suffix.
  while node do
    local opening = node:type() ~= 'document' and child_of_type(node, 'start_tag')
    local tag = opening and child_of_type(opening, 'tag_name')
    if tag then
      local sr, sc = opening:start()
      local er, ec = tag:end_()
      local token = { sr, sc, er, ec + 1 }
      local proven = false
      for _, region in ipairs(ranges) do
        if contains(region, token) then
          proven = true
          break
        end
      end
      if not proven then
        return true
      end
    end
    node = node:parent()
  end
  local owner = code_at(context, bufnr, row, col)
  if owner then
    local span = { owner:range() }
    if context ~= html and not contains({ target:range() }, span) then
      return true
    end
    for _, boundary in ipairs(boundaries) do
      if not contains(boundary, span) and #intersect(span, { boundary }) > 0 then
        return true
      end
    end
  end
  -- A combined HTML tree joins mutually exclusive branches. If one closed
  -- an enclosing code container, the next one's code can look like HTML.
  local parent = target:parent()
  while parent do
    if conditional(parent) then
      if html:has_error() and contains({ target:range() }, { html:range() }) then
        return true
      end
      local element = code_at(context, bufnr, parent:start())
      if element then
        local end_row, end_col = element:end_()
        if before(end_row, end_col, target:start()) then
          return true
        end
      end
    end
    parent = parent:parent()
  end
  return false
end

-- HTML names that allow an omitted semicolon (the keys without ";" in
-- Python's html.entities.html5).
local legacy_names = [[
AElig AMP Aacute Acirc Agrave Aring Atilde Auml COPY Ccedil ETH Eacute Ecirc Egrave Euml GT
Iacute Icirc Igrave Iuml LT Ntilde Oacute Ocirc Ograve Oslash Otilde Ouml QUOT REG THORN Uacute
Ucirc Ugrave Uuml Yacute aacute acirc acute aelig agrave amp aring atilde auml brvbar ccedil
cedil cent copy curren deg divide eacute ecirc egrave eth euml frac12 frac14 frac34 gt iacute
icirc iexcl igrave iquest iuml laquo lt macr micro middot nbsp not ntilde oacute ocirc ograve
ordf ordm oslash otilde ouml para plusmn pound quot raquo reg sect shy sup1 sup2 sup3 szlig
thorn times uacute ucirc ugrave uml uuml yacute yen yuml
]]
local legacy_references = {}
for name in legacy_names:gmatch('%w+') do
  legacy_references[name] = true
end

-- The embedded parser sees raw source. HTML may decode a reference into
-- syntax, and a PHP gap can split a reference or change the quote context.
local function ambiguous_html_attribute(attribute, bufnr, included)
  local range = { attribute:range() }
  for _, region in ipairs(included) do
    if contains(region, range) then
      local value = vim.treesitter.get_node_text(attribute, bufnr)
      if value:find('&#%d') or value:find('&#[xX]%x') or value:find('&%a%w*;') then
        return true
      end
      -- Within attributes a following ASCII letter, digit or "=" blocks decoding.
      for name in value:gmatch('&(%a%w*)%f[^%w=]') do
        if legacy_references[name] then
          return true
        end
      end
      return false
    end
  end
  return true
end

-- Separate injections can parse a suffix of a string as a comment or
-- truncate an earlier target. Require a single, uninterrupted body.
local function python_body_range(element, included)
  if element:named_child_count() ~= 3 then
    return
  end
  local opening, body, closing =
    element:named_child(0), element:named_child(1), element:named_child(2)
  if opening:type() ~= 'start_tag' or body:type() ~= 'text' or closing:type() ~= 'end_tag' then
    return
  end
  local row, col = opening:end_()
  local content = { row, col, closing:start() }
  for _, region in ipairs(included) do
    if contains(region, content) then
      return { body:range() }
    end
  end
end

---@param bufnr number
---@param row number
---@param col number
---@return string?, string?, boolean handled, table? fallback_range
function M.get_text_at_position(bufnr, row, col)
  local parser, blocked = get_parser(bufnr)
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
  local resolve
  local function php_hover(target, child, tree, parents, owners)
    local original = {}
    local text, kind = resolve(child, parents, owners, true, original)
    if not text or not original.range then
      return nil, nil, true
    end
    local context, ranges, combined, projections =
      php_html_context(bufnr, child, tree, parents, range_cache)
    local function finish(verified)
      -- On Neovim 0.10 the query.get cache can lose
      -- an entry during a long parse, even when the parser holds the query.
      for lang, pending in pairs(projections.queries) do
        if pending == true then
          local ok, query = pcall(vim.treesitter.query.get, lang, 'injections')
          if not ok then
            html_context_cache[child] = nil
            return nil, nil, true
          end
          projections.queries[lang] = query or false
        end
      end
      if verified then
        return text, kind, true
      end
      return nil, nil, true
    end
    if not context then
      return finish(false)
    end
    local paths, boundaries, prior = php_paths(target, ranges)
    if
      not paths
      or ambiguous_php_markup(target, tree:root(), context, ranges, boundaries, row, col, bufnr)
    then
      return finish(false)
    end
    local function agrees(projection)
      local projected = {}
      local candidate, category = resolve(projection, parents, owners, true, projected)
      return candidate == text and category == kind and vim.deep_equal(original, projected)
    end
    if combined and not agrees(combined) then
      return finish(false)
    end
    for index, path in ipairs(paths) do
      local html, projection = parse_regions(bufnr, 'html', path, projections, index)
      if
        ambiguous_php_markup(target, html, html, path, boundaries, row, col, bufnr)
        or not agrees(projection)
      then
        return finish(false)
      end
    end
    for index, path in ipairs(prior) do
      local html = parse_regions(bufnr, 'html', path, projections, #paths + index)
      if ambiguous_php_markup(target, html, html, path, boundaries, row, col, bufnr) then
        return finish(false)
      end
    end
    return finish(true)
  end

  function resolve(language_tree, parent_ranges, ownership_ranges, in_php_markup, selection, pinned)
    local tree = pinned or tree_at(language_tree, range, parent_ranges)
    local node = tree and tree:root():named_descendant_for_range(row, col, row, col)
    local path_candidate = dockerfile_candidate(language_tree, tree, row, bufnr, dockerfile_cache)
    local lang = language_tree.lang and language_tree:lang()
    local php_html = in_php_markup and lang == 'html'
    local target, category, target_range, withheld =
      find_target(node, row, col, bufnr, path_candidate, php_html)
    if withheld then
      return nil, nil, true
    end
    local inline_html_eol = false
    -- Insert-mode EOL lies at a comment's half-open end. Resolve only comments
    -- (or unparsed embedded content) there; do not expand string/code targets.
    if not target and previous_range then
      local previous_tree = pinned or tree_at(language_tree, previous_range, parent_ranges)
      local previous_node = previous_tree
        and previous_tree:root():named_descendant_for_range(row, col - 1, row, col - 1)
      local previous_candidate =
        dockerfile_candidate(language_tree, previous_tree, row, bufnr, dockerfile_cache)
      local previous_target, previous_category, _, previous_withheld =
        find_target(previous_node, row, col - 1, bufnr, previous_candidate, php_html)
      if previous_withheld then
        return nil, nil, true
      end
      if previous_category == 'comment' then
        local end_row, end_col = previous_target:end_()
        if end_row == row and end_col == col then
          tree, node, target, category =
            previous_tree, previous_node, previous_target, previous_category
        end
      elseif not previous_target and opaque_range(previous_node) then
        tree, node = previous_tree, previous_node
      elseif
        not tree
        and not previous_target
        and lang == 'markdown_inline'
        and previous_node
        and previous_node:type() == 'html_tag'
      then
        -- The inline tree ends before the insertion byte. Retain its ownership
        -- only to resolve a parsed HTML comment, never the tag or regex fallback.
        tree, inline_html_eol = previous_tree, true
      end
    end
    local included = effective_ranges(range_cache, language_tree, tree, parent_ranges)
    -- PHP's text node spans all markup between PHP tags, including embedded code.
    local php_markup = lang == 'php' and target and target:type() == 'text'
    local html_code, language
    local literal_text = php_html and tree and html_text_mode(tree, bufnr, row, col, included)
    if php_html and node then
      html_code, language = html_code_container(target or node, bufnr)
    end
    if literal_text then
      if
        literal_text == 'unknown'
        or html_code
        or not target
        or (target:type() ~= 'text' and target:type() ~= 'comment')
        or not contains({ target:range() }, range)
      then
        return nil, nil, true
      end
      category = 'string'
    end
    if
      html_code
      and html_code:type() == 'quoted_attribute_value'
      and ambiguous_html_attribute(html_code, bufnr, included)
    then
      return nil, nil, true
    end
    if target and not php_markup and not html_code then
      if blocked and not safe_prefix_target(target, blocked, included) then
        return nil, nil, true
      end
      if not config.config.targets[category] then
        return nil, nil, true
      end
      if language_tree ~= parser or (#included > 0 and target_range) then
        local contained = false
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
      if selection then
        selection.lang, selection.kind = lang, target:type()
        selection.range = target_range or { target:range() }
      end
      if literal_text then
        return vim.treesitter.get_node_text(target, bufnr), 'string', true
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
      if
        php_html
        and target:type() == 'quoted_attribute_value'
        and target:start() == target:end_()
      then
        local value = vim.treesitter.get_node_text(target, bufnr)
        return value:match('^"([^"]*)"$') or value:match("^'([^']*)'$"), 'string', true
      end
      if is_quoted_node(target) then
        if not is_complete_quoted_node(target) then
          return nil, 'string', true
        end
        local text = regex.get_string_at_position(bufnr, row, col, { target:range() })
        return text, 'string', true
      end
      local text, kind = get_target_text(target, bufnr, language_tree ~= parser, lang)
      return text, kind or (language_tree == parser and node:type() or category), true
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

    -- Preserve host targets except for the code containers identified above.
    local child_ranges = language_tree ~= parser and region_index({ included }) or nil
    if html_code then
      local embedded = language_tree:children()[language]
      local body
      if language == 'python' then
        body = python_body_range(html_code, included)
      elseif not html_code:has_error() then
        local sr, sc, er, ec = html_code:range()
        body = { sr, sc + 1, er, ec - 1 }
      end
      if not embedded or not body or not contains(body, previous_range or range) then
        return nil, nil, true
      end
      -- An interpolation query may also inject a shorter tree at the cursor.
      for _, candidate in pairs(embedded:trees()) do
        if vim.deep_equal(included_ranges(range_cache, embedded, candidate), { body }) then
          return resolve(embedded, child_ranges, child_ownership, false, selection, candidate)
        end
      end
      return nil, nil, true
    end
    for _, child in pairs(language_tree:children()) do
      local child_tree = tree_at(child, range, child_ranges)
        or (previous_range and tree_at(child, previous_range, child_ranges))
      if child_tree then
        if php_markup and child:lang() == 'html' then
          return php_hover(target, child, child_tree, child_ranges, child_ownership)
        end
        if php_markup or inline_html_eol then
          local text, kind = resolve(child, child_ranges, child_ownership, php_markup, selection)
          if inline_html_eol and kind ~= 'html_comment' then
            return nil, nil, true
          end
          return text, kind, true
        end
        -- Neovim 0.10 parses a nested capture across gaps in its parent.
        -- Clipping after parsing cannot undo tokens read from a different arm.
        if selection and child_ranges then
          local owned = effective_ranges(range_cache, child, child_tree, child_ranges)
          if not vim.deep_equal(owned, included_ranges(range_cache, child, child_tree)) then
            local _, clipped = parse_regions(bufnr, child:lang(), owned)
            if not clipped then
              return nil, nil, true
            end
            return resolve(clipped, child_ranges, child_ownership, false, selection)
          end
        end
        return resolve(child, child_ranges, child_ownership, false, selection)
      end
    end

    local fallback_range = opaque_range(node)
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
---@return table<number, string>, boolean handled, table fallback_ranges, table<number, string>? kinds
function M.get_all_comments(bufnr)
  if not config.config.targets.comment then
    return {}, true, {}
  end
  local parser, blocked = get_parser(bufnr)
  if blocked == true then
    return {}, true, {}
  end
  if not parser then
    return {}, false, {}
  end

  local comments, kinds = {}, {}
  local opaque, coverage, range_cache, dockerfile_cache = {}, {}, {}, {}
  local ancestors = {}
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
    local lang = language_tree.lang and language_tree:lang()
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
            local contained = false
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
          local text, kind = get_target_text(node, bufnr, #ancestors > 0, lang)
          if text and text ~= '' then
            local row = node:start()
            comments[row], kinds[row] = text, kind
          end
          return
        end

        local range = opaque_node_range(node)
        if range and not blocked and not inside_host_target(node) then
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
    end
    if blocked then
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
  return comments, true, fallback_ranges, kinds
end

return M
