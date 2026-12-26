local M = {}
local config = require('comment-translate.config')

-- Match the source bytes, not just the grammar token. A line boundary is
-- LF or EOF. PHP does not accept VT or FF after the long opening tag.
local function long_open(line, col)
  local after = col + 5
  return line:sub(col + 1, after):lower() == '<?php'
    and (#line == after or line:sub(after + 1, after + 1):match('[ \t\r]') ~= nil)
end

function M.valid_tag(mark, bufnr, echo)
  local row, col = mark:start()
  local last, stop = mark:end_()
  if row ~= last then
    return false
  end
  local tag = vim.api.nvim_buf_get_text(bufnr, row, col, row, stop + 1, {})[1]
  return (stop == col + 5 and long_open(tag, 0))
    or (echo and stop == col + 3 and tag:sub(1, 3) == '<?=')
end

local function scan_simple(lines, spans)
  for _, line in ipairs(lines) do
    if line:find('?>', 1, true) then
      return false
    end
  end
  local close, sr, sc
  for i, line in ipairs(lines) do
    local row, p = i - 1, 1
    local cr = line:find('\r', 1, true)
    if cr then
      line = line:sub(1, cr - 1)
    end
    while p <= #line do
      if not close then
        local start = line:find('[\'"`/#<_]', p)
        if not start then
          break
        end
        local c, pair = line:sub(start, start), line:sub(start, start + 1)
        sr, sc = row, start - 1
        if c == "'" or c == '"' then
          close, p = c, start + 1
        elseif pair == '/*' then
          close, p = '*/', start + 2
        elseif pair == '//' or (c == '#' and pair ~= '#[') then
          close, p = '', #line + 1
        elseif
          c == '/'
          or (c == '<' and line:sub(start, start + 2) ~= '<<<')
          or (c == '_' and line:sub(start, start + 14):lower() ~= '__halt_compiler')
        then
          p = start + 1
        else
          return false
        end
      end
      if close then
        local stop = line:find(close, p, true)
        -- Escapes and interpolation can change where the next quote belongs.
        if #close == 1 and line:sub(p, stop and stop - 1 or -1):find('[\\{[]') then
          return false
        end
        if not stop then
          break
        end
        p = stop + #close
        local kind = #close == 1 and 'string' or 'comment'
        if spans and (kind == 'comment' or sr == row) then
          table.insert(
            spans,
            { sr, sc, row, p - 1, kind = kind, eol = kind == 'comment' and not cr and p > #line }
          )
        end
        close = nil
      end
    end
    if cr then
      return false
    end
  end
  return close == nil
end

-- No PHP parser: accept only a known prefix of pure PHP. Never restart on
-- the next line after an unsupported construct. Store byte ranges, not text.
local function simple_ranges(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local spans = {}
  if long_open(lines[1] or '', 0) then
    scan_simple(lines, spans)
  end
  return spans
end

-- Default unsliced PHP host, or one explicit range spanning the whole buffer.
function M.whole_host(parser, bufnr)
  local regions = parser:included_regions()
  if not regions or vim.tbl_count(regions) ~= 1 or not regions[1] then
    return false
  end
  local ranges = regions[1]
  if not next(ranges) then
    return true
  end
  local r = ranges[1]
  if not r or vim.tbl_count(ranges) ~= 1 or r[1] ~= 0 or r[2] ~= 0 then
    return false
  end
  local row, col = r[#r == 6 and 4 or 3], r[#r == 6 and 5 or 4]
  local n = vim.api.nvim_buf_line_count(bufnr)
  return row == n and col == 0
    or row == n - 1 and col == #vim.api.nvim_buf_get_lines(bufnr, n - 1, n, false)[1]
end

function M.language(ft)
  local resolve = vim.treesitter.language.get_lang
  return ft == 'php' or (resolve and resolve(ft) == 'php') or ft:match('^php%.') ~= nil
end

local function buffer_version(bufnr)
  local id = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
  return id, vim.api.nvim_buf_get_changedtick(id)
end

-- Both scans produce disjoint spans in source order. Only the last span
-- starting at or before the cursor can contain it.
local function span_at(spans, row, col)
  local first, last = 1, #spans
  while first <= last do
    local middle = math.floor((first + last) / 2)
    local span = spans[middle]
    if span[1] < row or span[1] == row and span[2] <= col then
      first = middle + 1
    else
      last = middle - 1
    end
  end
  local span = spans[last]
  if not span or not span[3] or row < span[3] then
    return span
  end
  if row == span[3] and (col < span[4] or col == span[4] and span.eol) then
    return span
  end
end

-- Error recovery can produce a complete text_interpolation and php_tag
-- inside an unfinished literal.
local function can_resume(bufnr, opener, row, col, original)
  local sr, sc = opener:start()
  local lines = vim.api.nvim_buf_get_text(bufnr, sr, sc, row, col + 2, {})
  local last = lines[#lines]
  if last:sub(-2) ~= '?>' then
    return false
  end
  if M.valid_tag(opener, bufnr, true) then
    lines[#lines] = last:sub(1, -3)
    return scan_simple(lines)
  end
  local block = table.concat(lines, '\n')
  local _, rest = block:match([[^<%?xml%s+version%s*=%s*(["'])1%.%d+%1(.*)%?>$]])
  local host = original and original:tree():included_ranges(true)[1]
  if not host or not rest or sr ~= host[1] or sc > host[2] + 3 then
    return false
  end
  if
    sc ~= host[2]
    and vim.api.nvim_buf_get_text(bufnr, sr, host[2], sr, sc, {})[1] ~= '\239\187\191'
  then
    return false
  end
  rest = rest:gsub([[^%s+encoding%s*=%s*(["'])%a[%w._-]*%1]], '')
  local _, standalone = rest:match([[^%s+standalone%s*=%s*(["'])(%a+)%1%s*$]])
  return rest:match('^%s*$') ~= nil or standalone == 'yes' or standalone == 'no'
end

-- PHP line comments stop at the first closing tag, CR or LF. The parser
-- can miss an overlapping tag in ??> or include the following newline.
local function line_end(raw)
  if raw:sub(1, 2) == '//' or raw:sub(1, 1) == '#' then
    local tag, newline = raw:find('?>', 1, true), raw:find('[\r\n]')
    if tag and (not newline or tag < newline) then
      return tag, true
    end
    return newline, false
  end
end

-- A subscript in a simple interpolation can contain a grammar comment
-- without switching PHP back into expression mode. Check the innermost
-- literal, including its own braces, before trusting a comment or close.
local function literal_comment(node, context)
  local parent = node:parent()
  while parent do
    local kind = parent:type()
    if kind == 'heredoc' or kind == 'nowdoc' then
      return true
    end
    if
      kind == 'heredoc_body'
      or kind == 'encapsed_string'
      or kind == 'shell_command_expression'
    then
      -- Walk the direct children once per literal, even for a long run
      -- of adjacent comments. Node identities are local to this tree.
      if context[node:id()] == nil then
        local braced = false
        for child in parent:iter_children() do
          local t = child:type()
          if t == '{' or t == '}' then
            braced = t == '{'
          end
          context[child:id()] = not braced and t ~= 'dynamic_variable_name'
        end
      end
      return context[node:id()]
    end
    node, parent = parent, parent:parent()
  end
  return false
end

local function line_bounds(bufnr, row, col, er, ec, interrupted)
  local last = er == row and math.min(ec, col + 2) or col + 2
  local prefix = vim.api.nvim_buf_get_text(bufnr, row, col, row, last, {})[1]
  if prefix ~= '//' and prefix:sub(1, 1) ~= '#' then
    return
  end
  local limit = er == row and ec + 2 or -1
  local line = vim.api.nvim_buf_get_text(bufnr, row, col, row, limit, {})[1]
  local boundary, tag = line_end(line)
  if tag and (interrupted or er > row or col + boundary - 1 < ec) then
    return 'close', col + boundary - 1
  end
  if interrupted then
    return
  end
  if er == row + 1 and ec == 0 and (not boundary or boundary == #line) then
    return
  end
  -- A shortened hash comment may hide a close just beyond the parsed text.
  while not boundary and col + #line == limit do
    limit = limit + #line
    line = vim.api.nvim_buf_get_text(bufnr, row, col, row, limit, {})[1]
    boundary = line_end(line)
  end
  local stop = boundary and col + boundary - 1 or col + #line
  if er ~= row or ec ~= stop then
    return 'omit', stop
  end
end

local function comment_bounds(mark, bufnr, context, interrupted)
  if literal_comment(mark, context) then
    return 'literal'
  end
  local row, col = mark:start()
  local er, ec = mark:end_()
  return line_bounds(bufnr, row, col, er, ec, interrupted)
end

local boundaries_query = [[
  [(php_tag) (text_interpolation) (heredoc_end) (comment) (ERROR)] @boundary
  (function_call_expression function: (name) @callee)
]]

local function heredoc_end_pattern(name)
  return '[\r\n][ \t]*()' .. name .. '%f[^%w_\128-\255]'
end

-- A partial parse may skip the first terminator. Only a braced expression
-- can contain an earlier, identically named operand at a physical line start.
local function valid_heredoc_end(mark, source)
  local literal = mark:parent()
  local id = literal:field('identifier')[1]
  if not id or id:has_error() then
    return false
  end
  local name = vim.treesitter.get_node_text(id, source)
  local sr, sc, start = id:start()
  local row, last, finish = mark:end_()
  local byte = select(3, mark:start())
  local text = type(source) == 'string' and source:sub(start + 1, finish + 1)
    or table.concat(vim.api.nvim_buf_get_text(source, sr, sc, row, last + 1, {}), '\n')
  local body = literal:field('value')[1]
  local next_child = body and body:iter_children()
  local child, context = nil, {}
  for pos in text:gmatch(heredoc_end_pattern(name)) do
    local offset = start + pos - 1
    if offset == byte then
      return finish == byte + #name
    end
    while not child or select(3, child:end_()) <= offset do
      child = next_child and next_child()
      if not child then
        return false
      end
    end
    if select(3, child:start()) > offset or literal_comment(child, context) then
      return false
    end
  end
  return false
end

local function compiler_stop(mark, source)
  return mark:type() == 'name'
    and vim.treesitter.get_node_text(mark, source):lower() == '__halt_compiler'
end

local function discovery_tree(source)
  local parser = vim.treesitter.get_string_parser(source, 'php', { injections = { php = '' } })
  return parser:parse(true)[1]:root()
end

-- An interrupted interpolation can put the whole statement in ERROR.
-- Use unmatched delimiters only to propose a completion. The PHP grammar
-- must accept the real prefix and recognize this exact comment in a string.
local function completion(root, source, opener, mark, prefix)
  local sr, _, start = opener:start()
  local row, _, byte = mark:start()
  local stack, previous = {}, start
  local closing = { ['('] = ')', ['['] = ']', ['{'] = '}' }
  local tokens = vim.treesitter.query.parse('php', '_ @token')
  for _, token in tokens:iter_captures(root, source, sr, row + 1) do
    local offset = select(3, token:start())
    if offset >= byte then
      break
    end
    if offset >= previous and token:child_count() == 0 and not token:missing() then
      -- The grammar hides the opening b" or B" of binary strings. Only
      -- examine gaps between leaves, never text inside a literal or comment.
      local pos = offset - start
      if offset >= previous + 2 and prefix:sub(pos - 1, pos):match('[bB]"') then
        stack[#stack + 1] = '"'
      end
      previous = select(3, token:end_())
      local kind = token:type()
      if kind == '<<<' then
        -- Keep the actual label as a closing delimiter. Skip both quotes
        -- in the header so they cannot open a separate string on the stack.
        local quote, label, after =
          prefix:match('^<<<[ \t]*(["\']?)([%a_\128-\255][%w_\128-\255]*)%1\r?\n()', pos + 1)
        if not quote then
          return
        end
        stack[#stack + 1] = '\n' .. label
        previous = start + after - 1
      elseif kind == 'heredoc_end' then
        stack[#stack] = nil
      elseif closing[kind] then
        stack[#stack + 1] = closing[kind]
      elseif stack[#stack] == kind then
        stack[#stack] = nil
      elseif kind == '"' or kind == '`' then
        stack[#stack + 1] = kind
      end
    end
  end
  -- Close the expression before terminating the surrounding statement.
  local literal
  for i, delimiter in ipairs(stack) do
    if delimiter == '"' or delimiter == '`' or delimiter:sub(1, 1) == '\n' then
      literal = i
      break
    end
  end
  if not literal then
    return
  end
  local suffix = {}
  for i = #stack, 1, -1 do
    if literal and i < literal and stack[i] == '}' then
      suffix[#suffix + 1] = ';'
      literal = nil
    end
    suffix[#suffix + 1] = stack[i]
  end
  return table.concat(suffix)
end

-- Reuse the ordered buffer exclusions. Assemble each byte once, even
-- when many physical CR-delimited comments share a single editor line.
local function mask_ranges(prefix, start, byte, omitted)
  local shortened = {}
  if omitted then
    local parts, pos = {}, 1
    for _, first in ipairs(omitted.offsets) do
      if first > byte then
        break
      end
      if first >= start then
        local _, c, boundary, last, label = unpack(omitted[first])
        local offset = first - start
        if not label then
          shortened[#shortened + 1] = offset
        end
        parts[#parts + 1] = prefix:sub(pos, offset + last - c)
        parts[#parts + 1] = (' '):rep(boundary - last)
        pos = offset + boundary - c + 1
      end
    end
    parts[#parts + 1] = prefix:sub(pos)
    prefix = table.concat(parts)
  end
  return prefix, shortened
end

local function probe_interpolation(root, bufnr, opener, mark, stop, omitted)
  local row, col, byte = mark:start()
  local sr, sc, start = opener:start()
  local lines = vim.api.nvim_buf_get_text(bufnr, sr, sc, row, stop, {})
  local prefix, shortened = mask_ranges(table.concat(lines, '\n'), start, byte, omitted)
  local suffix = completion(root, bufnr, opener, mark, prefix)
  local endings = {}
  if suffix then
    local function add_endings(delimiters)
      local tail = delimiters .. ';'
      -- An operator may need an operand, and a nested function may need
      -- a statement terminator before its closing brace.
      endings[#endings + 1] = '0' .. tail
      endings[#endings + 1] = tail
      if tail:find('}.*}') then
        local statement = tail:gsub('}', ';}', 1)
        endings[#endings + 1] = '0' .. statement
        endings[#endings + 1] = statement
      end
    end
    local label, outer = suffix:match('\n([%w_\128-\255]+)(.*)$')
    if label then
      local _, last = prefix:find(heredoc_end_pattern(label))
      if last then
        -- Stand in for the preceding value only to infer delimiters.
        -- The full prefix must still prove the comment below.
        local tail = '<?php 0' .. prefix:sub(last + 1)
        local tree = discovery_tree(tail)
        local r, c = tree:end_()
        local comment = tree:named_descendant_for_range(r, c - 1, r, c)
        local inner = comment
          and comment:type() == 'comment'
          and completion(tree, tail, tree, comment, tail)
        if inner then
          add_endings(inner .. outer)
        end
      end
    end
    add_endings(suffix)
  elseif prefix:sub(-1) == '?' and select(3, mark:end_()) > start + #prefix then
    -- An overlapping close can swallow a control block's closing brace.
    -- Separate the comment from the real tag and require the actual tail
    -- to complete the block. The inserted newline is never extracted.
    local er, ec = root:end_()
    if er == vim.api.nvim_buf_line_count(bufnr) then
      er, ec = er - 1, -1
    end
    endings[1] = table.concat(vim.api.nvim_buf_get_text(bufnr, row, stop, er, ec, {}), '\n')
  end
  for _, ending in ipairs(endings) do
    local source = prefix .. '\n' .. ending
    local proof = discovery_tree(source)
    if not proof:has_error() then
      local context = {}
      local line, pos = row - sr, col - (row == sr and sc or 0)
      local node = proof:named_descendant_for_range(line, pos, line, pos + 1)
      if
        not node
        or node:type() ~= 'comment'
        or literal_comment(node, context)
        or select(3, node:start()) ~= byte - start
        or select(3, node:end_()) < #prefix
      then
        return
      end
      -- Tree-sitter can skip a real heredoc end in favor of the synthetic one.
      local query = vim.treesitter.query.parse('php', boundaries_query)
      for _, prior in query:iter_captures(proof, source) do
        if not suffix and prior == node then
          break
        end
        if
          prior:type() == 'text_interpolation'
          or compiler_stop(prior, source)
          or prior:type() == 'heredoc_end' and not valid_heredoc_end(prior, source)
        then
          return
        end
        if prior:type() == 'comment' and not literal_comment(prior, context) then
          local raw = vim.treesitter.get_node_text(prior, source)
          local _, tag = line_end(raw)
          if tag then
            return
          end
        end
      end
      local container
      while node do
        if
          not suffix and node:type():match('_statement$')
          or node:type() == 'encapsed_string'
          or node:type() == 'shell_command_expression'
          or node:type() == 'heredoc'
        then
          container = node
        end
        node = node:parent()
      end
      return container, source, shortened, context
    end
  end
end

local literals = [[(string) (encapsed_string) (shell_command_expression) (heredoc) (nowdoc)]]

-- The interrupted string owns one interval. Its complete children can nest,
-- so record their exact identities separately from the disjoint span index.
local function interrupted_comment(root, bufnr, opener, mark, stop, spans, recovered, omitted)
  local ok, container, source, shortened, context =
    pcall(probe_interpolation, root, bufnr, opener, mark, stop, omitted)
  if not ok or not container then
    return
  end
  local sr, sc, start = opener:start()
  local row, _, byte = mark:start()
  local cr, cc = container:start()
  local targets, original_context = {}, {}
  local function admit(node)
    local first = select(3, node:start())
    targets[first] = { node:type(), select(3, node:end_()) }
    if recovered and node:type() == 'comment' then
      table.insert(spans.comments, node)
    end
  end
  local tokens = vim.treesitter.query.parse('php', '[' .. literals .. ' (comment)] @token')
  -- Captures start in source order. A complete inner string can cover
  -- a shortened comment even when its endpoints agree in both trees.
  local i = 1
  for _, token in tokens:iter_captures(container, source) do
    local first, last = select(3, token:start()), select(3, token:end_())
    while shortened[i] and shortened[i] < first do
      i = i + 1
    end
    if last <= byte - start and (not shortened[i] or last <= shortened[i]) then
      local r, c, er, ec = token:range()
      local span = { sr + r, c + (r == 0 and sc or 0), sr + er, ec + (er == 0 and sc or 0) }
      local original = root:named_descendant_for_range(unpack(span))
      if
        original
        and not original:has_error()
        and original:type() == token:type()
        and vim.deep_equal({ original:range() }, span)
        and (
          token:type() ~= 'comment'
          or not literal_comment(token, context)
            and not comment_bounds(original, bufnr, original_context)
        )
      then
        admit(original)
      end
    end
  end
  if not (omitted and omitted[byte]) then
    admit(mark)
  end
  table.insert(spans, {
    sr + cr,
    cc + (cr == 0 and sc or 0),
    row,
    stop,
    root = recovered and root,
    targets = targets,
    context = original_context,
  })
  return true
end

local function in_block(mark)
  local kind = mark:parent():type()
  return kind == 'compound_statement' or kind == 'colon_block'
end

local function scan_php(root, bufnr, spans, original, omitted)
  local recovered = root ~= original
  local context = {}
  local opener, current, transition
  local error_end = 0
  local pattern = boundaries_query
  if root:has_error() then
    -- Missing nodes do not produce ERROR captures. A binary-prefixed
    -- heredoc can look like a shift with a missing operand.
    pattern = pattern .. '[' .. literals .. '] @literal (binary_expression right: (name) @operand)'
  end
  local query = vim.treesitter.query.parse('php', pattern)
  for capture, mark in query:iter_captures(root, bufnr) do
    local row, col, byte = mark:start()
    local kind, failed = mark:type(), mark:has_error()
    local halt = query.captures[capture] == 'callee' and compiler_stop(mark, bufnr)
    if kind == 'heredoc_end' and not valid_heredoc_end(mark, bufnr) then
      -- Neither later PHP tokens nor apparent markup have a trusted owner.
      spans.markup_end = math.min(spans.markup_end or byte, byte)
      if current then
        current[3], current[4] = row, col
      end
      spans.repair = row
      return
    end
    if current and (kind == 'php_tag' or kind == 'text_interpolation' or failed or halt) then
      current[3], current[4] = row, col
    end
    if kind == 'php_tag' then
      if opener or (transition and mark:parent() ~= transition) then
        break
      end
      opener = mark
      if select(3, mark:end_()) >= error_end and M.valid_tag(mark, bufnr, true) then
        current = { row, col, root = recovered and root, context = context }
        table.insert(spans, current)
      end
    elseif kind == 'text_interpolation' then
      local comment = omitted and omitted.transitions[byte]
      if current and comment then
        local r, c = comment:start()
        current[3], current[4] = r, c
        table.insert(spans, { r, c, row, col, root = not original and comment, context = {} })
        if not original then
          table.insert(spans.comments, comment)
        end
      end
      if not opener or (current and failed) then
        break
      end
      -- An ERROR can enclose the next block. The source up to this close
      -- must still establish the boundary independently of the error extent.
      if not current then
        if not can_resume(bufnr, opener, row, col, original) then
          break
        end
        -- A fresh parse can already contain the next intact transition.
        -- Continue only when the error ends before the independently
        -- verified close and no possible opener is skipped.
        local count = mark:named_child_count()
        local tag = count > 0 and mark:named_child(count - 1)
        if
          not recovered
          or omitted
          or failed
          or byte < error_end
          or not tag
          or tag:type() ~= 'php_tag'
        then
          return row, col + 2, opener
        end
        local r, c = tag:start()
        local gap = vim.api.nvim_buf_get_text(bufnr, row, col + 2, r, c, {})
        if table.concat(gap, '\n'):find('<?', 1, true) then
          return row, col + 2, opener
        end
      end
      transition, opener, current = mark, nil, nil
    elseif kind == 'comment' and opener and not current then
      local action, stop = comment_bounds(mark, bufnr, context, true)
      -- A verified omission may reach a close beyond the shortened marker.
      local skip = omitted and omitted[byte]
      if
        skip and vim.api.nvim_buf_get_text(bufnr, row, skip[3], row, skip[3] + 2, {})[1] == '?>'
      then
        action, stop = 'close', skip[3]
      end
      if action == 'close' and M.valid_tag(opener, bufnr, true) then
        if interrupted_comment(root, bufnr, opener, mark, stop, spans, recovered, omitted) then
          return row, stop + 2
        end
        if can_resume(bufnr, opener, row, stop) then
          return row, stop + 2, opener
        end
        -- A later marker cannot prove a prefix containing this close. Only
        -- a wider parse can show that the marker was inside a literal.
        break
      end
    elseif kind == 'comment' and current then
      -- The buffer reparse already verified the marker and its exact end.
      local skip = omitted and omitted[byte]
      local action, stop
      if skip then
        action, stop = 'omit', skip[3]
      else
        action, stop = comment_bounds(mark, bufnr, context)
      end
      -- Original nodes would keep the weak cache key alive.
      if recovered and (not action or action == 'close') then
        table.insert(spans.comments, mark)
      end
      if action == 'close' then
        current[3], current[4] = row, stop
        if in_block(mark) then
          spans.repair = row
          return row, stop + 2, opener
        end
        return row, stop + 2
      elseif action == 'omit' then
        current[3], current[4] = row, col
        if not omitted then
          spans.repair = row
          return
        end
        if not skip then
          break
        end
        current = { row, stop, root = current.root, context = context }
        table.insert(spans, current)
      end
    elseif halt then
      break
    elseif failed then
      if not opener then
        local tag = mark:named_child(0)
        -- A fresh region may start with markup inside the same ERROR.
        -- Advance only over contiguous text with no possible PHP opener.
        if
          mark == root
          and tag
          and tag:type() == 'text'
          and select(3, tag:start()) == byte
          and not vim.treesitter.get_node_text(tag, bufnr):find('<?', 1, true)
        then
          byte = select(3, tag:end_())
          tag = mark:named_child(1)
        end
        if not tag or tag:type() ~= 'php_tag' or select(3, tag:start()) ~= byte then
          break
        end
      end
      error_end = math.max(error_end, select(3, mark:end_()))
      current = nil
    end
  end
end

-- The original tree can hide whole blocks in a single literal. Hints only
-- limit the input to a fresh parse. scan_php determines where to restart.
local function restart_hints(bufnr, first, er, ec)
  local hints = {}
  for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, first, er + 1, false)) do
    local row = first + i - 1
    for after in line:gmatch('%?>()') do
      if row < er or after - 1 <= ec then
        table.insert(hints, { row, after - 1, vim.api.nvim_buf_get_offset(bufnr, row) + after - 1 })
      end
    end
  end
  return hints
end

-- Unicode White_Space at the edges of a verified comment.
local whitespace = ' \t\n\v\f\r'
  .. vim.fn.list2str({ 0x0085, 0x00a0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 })
  .. vim.fn.list2str(vim.fn.range(0x2000, 0x200a))

-- Vim's trim() also consumes combining marks attached to a space.
-- Match individual UTF-8 code points and preserve the original interior.
local function after_space(body)
  local first, last = 1, #body
  while first <= last do
    local char = body:match('^.[\128-\191]*', first)
    if not whitespace:find(char, 1, true) then
      break
    end
    first = first + #char
  end
  return first
end

local function trim(body)
  local first, last = after_space(body), #body
  while last >= first do
    local start = last
    while start > first and body:byte(start) >= 128 and body:byte(start) < 192 do
      start = start - 1
    end
    if not whitespace:find(body:sub(start, last), 1, true) then
      break
    end
    last = start - 1
  end
  return body:sub(first, last)
end

-- Discovery preserves offsets. Its nodes never own buffer text.
local function discovery_text(source)
  local probe = source:gsub('#%?()', function(after)
    if source:sub(after, after) ~= '>' then
      return '# '
    end
  end)
  return (probe:gsub('%?%?>', ' ?>'))
end

-- A masked word at the end of a line can fall outside string_content.
-- Its indentation survives in both trees, including at a CR boundary.
local function label_owner(tree, row, col)
  local node = tree:named_descendant_for_range(row, col - 1, row, col)
  if node and (node:type() == 'string_content' or node:type() == 'nowdoc_string') then
    local body = node:parent()
    if body:type() == 'heredoc_body' or body:type() == 'nowdoc_body' then
      return body:parent()
    end
  end
end

-- Tree-sitter accepts Unicode indentation on a closing label. Hide
-- those candidates in the same discovery pass as shortened comments.
local function mask_labels(source)
  local candidates, names = {}, {}
  local row, base = 0, 1
  local masked = source:gsub('()([^\r\n]*)([\r\n]?)', function(pos, line, sep)
    local at = after_space(line)
    if at > 1 and line:sub(1, at - 1):find('[^ \t]') then
      local word = line:match('^([%a_\128-\255][%w_\128-\255]*)', at)
      if names[word] then
        candidates[#candidates + 1] = { row, pos - base + at - 1, pos + at - 2, word }
        line = line:sub(1, at - 1) .. (' '):rep(#word) .. line:sub(at + #word)
      end
    end
    local quote, name = line:match('<<<[ \t]*(["\']?)([%a_\128-\255][%w_\128-\255]*)%1$')
    if quote then
      names[name] = true
    end
    if sep == '\n' then
      row, base = row + 1, pos + #line + 1
    end
    return line .. sep
  end)
  return masked, candidates
end

local function repair_region(root, bufnr, first, parse_region)
  local sr, sc, start = root:start()
  local er, ec = root:end_()
  local offsets, context = {}, {}
  local omitted = { offsets = offsets, transitions = {} }
  local function exclude(byte, row, col, stop, boundary, label)
    offsets[#offsets + 1] = byte
    omitted[byte] = { row, col, boundary, stop, label }
  end
  -- A discovery parse can hide an overlapping close. Keep its original
  -- comment and leave the actual ?> in the statement for verification.
  local candidates = vim.treesitter.query.parse('php', '[(comment) (heredoc_start)] @candidate')
  local source = ''
  for _, mark in candidates:iter_captures(root, bufnr) do
    local row, col, byte = mark:start()
    if source == '' and (mark:type() == 'heredoc_start' or select(3, mark:end_()) == byte + 1) then
      source = vim.treesitter.get_node_text(root, bufnr)
    end
    if
      mark:type() == 'comment'
      and (not first or row >= first)
      and (in_block(mark) or mark:parent():type() == 'ERROR')
    then
      local raw = vim.treesitter.get_node_text(mark, bufnr)
      local at, tag = line_end(raw)
      if tag and raw:find('<?', at + 2, true) and not literal_comment(mark, context) then
        exclude(byte, row, col, col, col + at - 1)
        omitted.transitions[byte + at - 1] = mark
      end
    end
  end
  local probe, labels = source, {}
  if source:find('<<<', 1, true) then
    probe, labels = mask_labels(source)
  end
  if probe ~= source or source:find('#?', 1, true) then
    probe = discovery_text(probe)
  end
  local tree = probe ~= source and discovery_tree(probe) or root
  for _, candidate in ipairs(labels) do
    local r, c, offset, word = unpack(candidate)
    local owner = label_owner(tree, r, c)
    local id = owner and owner:field('identifier')[1]
    local closing = owner and owner:field('end_tag')[1]
    if id and closing and vim.treesitter.get_node_text(id, probe) == word then
      local col = c + (r == 0 and sc or 0)
      exclude(start + offset, sr + r, col, col, col + #word, owner)
    end
  end
  local query = vim.treesitter.query.parse('php', '(comment) @comment')
  local input = tree == root and bufnr or probe
  context = {}
  for _, mark in query:iter_captures(tree, input) do
    local r, c, offset = mark:start()
    local last, stop = mark:end_()
    local row, col, byte = r, c, offset
    if tree ~= root then
      local base = r == 0 and sc or 0
      row, col, byte = sr + r, base + c, start + offset
      stop = base + stop
      if source:sub(offset + 1, offset + 2) == '#?' then
        last, stop = r, col + 1
      end
    end
    if
      not omitted[byte]
      and (not first or row >= first)
      and last == r
      and not literal_comment(mark, context)
    then
      local action, boundary = line_bounds(bufnr, row, col, row, stop)
      if action == 'omit' and stop < boundary then
        exclude(byte, row, col, stop, boundary)
      end
    end
  end
  if #offsets == 0 then
    return
  end
  table.sort(offsets)
  local ranges = {}
  for _, byte in ipairs(offsets) do
    local row, col, boundary, stop = unpack(omitted[byte])
    if row < sr or row == sr and col < sc or row == er and boundary > ec then
      return
    end
    ranges[#ranges + 1] = { sr, sc, row, stop }
    sr, sc = row, boundary
  end
  if sr < er or sr == er and sc < ec then
    ranges[#ranges + 1] = { sr, sc, er, ec }
  end

  -- Only the original buffer can prove the owning literal or comment
  -- and the exact extent of each omission.
  local parsed = parse_region(ranges)
  context = {}
  local checked = {}
  for _, byte in ipairs(offsets) do
    local row, col, boundary, stop, label = unpack(omitted[byte])
    if omitted.transitions[byte + boundary - col] then
      local close = parsed:named_descendant_for_range(row, boundary, row, boundary + 2)
      if
        not close
        or close:type() ~= 'text_interpolation'
        or select(3, close:start()) ~= byte + boundary - col
        or not in_block(close)
        or close:parent():has_error()
      then
        return
      end
    elseif label then
      local owner = label_owner(parsed, row, col)
      if not owner or select(3, owner:start()) ~= start + select(3, label:start()) then
        return
      end
      if not checked[owner:id()] then
        local closing = owner:field('end_tag')[1]
        if
          owner:has_error()
          or owner:type() ~= label:type()
          or not closing
          or select(3, closing:start()) ~= start + select(3, label:field('end_tag')[1]:start())
          or not valid_heredoc_end(closing, bufnr)
        then
          return
        end
        checked[owner:id()] = true
      end
    else
      local candidate = parsed:named_descendant_for_range(row, col, row, col + 1)
      if
        not candidate
        or candidate:type() ~= 'comment'
        or select(3, candidate:start()) ~= byte
        or select(3, candidate:end_()) ~= byte + stop - col
      then
        return
      end
      local action, physical = comment_bounds(candidate, bufnr, context)
      if action ~= 'omit' or physical ~= boundary then
        return
      end
    end
  end
  return parsed, omitted
end

local function verify_region(bufnr, parse_region, sr, sc, er, ec, original)
  local spans = { comments = {} }
  local root = original
  if not root then
    local ok, parsed = pcall(parse_region, { { sr, sc, er, ec } })
    if not ok then
      return spans
    end
    root = parsed
  end
  local row, col, opener = scan_php(root, bufnr, spans, original)
  -- An ERROR can enclose a shortened comment and end the scan before its marker.
  if spans.repair or root:has_error() then
    local ok, parsed, omitted = pcall(repair_region, root, bufnr, spans.repair, parse_region)
    if ok and parsed then
      spans = { comments = {}, markup_end = omitted.offsets[1] }
      root = parsed
      row, col, opener = scan_php(parsed, bufnr, spans, original, omitted)
    end
  end
  return spans, row, col, opener, root
end

local function statement_end(root, start, row, col)
  local close = root:named_descendant_for_range(row, col - 2, row, col)
  -- Once the restart has moved past an owner, its extent is spent.
  -- A single opaque node may conceal arbitrarily many subsequent tags.
  if not close or select(3, close:start()) < start then
    return
  end
  if close:type() == 'comment' then
    -- An overlapping tag can be hidden with the rest of the statement.
    return select(3, close:end_())
  end
  if close:type() ~= 'text_interpolation' then
    return
  end
  local owner = close:parent()
  local child = close
  local finish
  while owner and owner ~= root and select(3, owner:start()) >= start do
    if owner:type() == 'ERROR' then
      break
    end
    -- A later error in a sibling branch can coexist with a complete
    -- prefix. An earlier one already explains the restart at this tag.
    if owner:has_error() then
      for sibling in owner:iter_children() do
        if sibling == child then
          break
        end
        if sibling:has_error() then
          return
        end
      end
    end
    finish = select(3, owner:end_())
    child, owner = owner, owner:parent()
  end
  return finish
end

-- A previous parse can cover the entire suffix while hiding its first
-- opener in a comment. Anchor one sizing tree at the verified restart.
local function statement_hints(bufnr, row, col, er, ec)
  local base = vim.api.nvim_buf_get_offset(bufnr, row) + col
  if er == vim.api.nvim_buf_line_count(bufnr) then
    er, ec = er - 1, -1
  end
  local lines = vim.api.nvim_buf_get_text(bufnr, row, col, er, ec, {})
  local ok, root = pcall(discovery_tree, discovery_text(table.concat(lines, '\n')))
  return function(start, r, c)
    if not ok then
      return
    end
    local finish = statement_end(root, start - base, r - row, c - (r == row and col or 0))
    return finish and base + finish
  end
end

local function php_ranges(tree, bufnr)
  local parser
  local function parse_region(ranges)
    if parser then
      -- Neovim 0.10 can reuse nodes from a previous, shorter range.
      parser:invalidate(true)
    else
      parser =
        require('vim.treesitter.languagetree').new(bufnr, 'php', { injections = { php = '' } })
    end
    parser:set_included_regions({ ranges })
    return parser:parse(true)[1]:root()
  end
  local root = tree:root()
  local sr, sc = root:start()
  local er, ec = root:end_()
  local spans, row, col = verify_region(bufnr, parse_region, sr, sc, er, ec, root)
  if not row then
    return spans
  end
  -- Injections still belong to the original tree. A PHP restart invalidates
  -- its view of later markup, even in gaps with no eligible PHP target.
  local restart = vim.api.nvim_buf_get_offset(bufnr, row) + col
  spans.markup_end = math.min(spans.markup_end or restart, restart)
  local surveyed, revisited, reference = restart, restart, root
  local extent
  local hints, first = restart_hints(bufnr, row, er, ec), 1
  while row and (row < er or row == er and col < ec) do
    local start = vim.api.nvim_buf_get_offset(bufnr, row) + col
    -- Only a verified close consumes hints. A wider parse can end well
    -- before its last hint, leaving the others for the next block.
    while hints[first] and hints[first][3] <= start do
      first = first + 1
    end
    local i, verified, nr, nc, opener, parsed = first
    while true do
      local cut = hints[i]
      verified, nr, nc, opener, parsed =
        verify_region(bufnr, parse_region, row, col, cut and cut[1] or er, cut and cut[2] or ec)
      if not cut or nr and not opener then
        break
      end
      if nr and cut[3] <= surveyed then
        if cut[3] <= revisited then
          break
        end
        local tag = reference:named_descendant_for_range(opener:range())
        local finish
        if
          tag
          and tag:type() == 'php_tag'
          and select(3, tag:start()) == select(3, opener:start())
        then
          finish = statement_end(reference, start, nr, nc)
        else
          extent = extent or statement_hints(bufnr, row, col, er, ec)
          finish = extent(start, nr, nc)
        end
        if not finish or finish <= cut[3] then
          break
        end
        revisited = cut[3]
      end
      -- A run of apparent closing tags may be inside a literal. Double
      -- the byte budget even if a long prefix precedes many short tags.
      local budget = 2 * cut[3] - start
      i = i + 1
      while hints[i + 1] and hints[i + 1][3] <= budget do
        i = i + 1
      end
    end
    -- Charge speculation to previously unseen input. Advancing a single
    -- block after a wide parse does not reset the surveyed suffix.
    local through = hints[i] and hints[i][3] or select(3, root:end_())
    if through > surveyed and parsed then
      surveyed, reference = through, parsed
    end
    vim.list_extend(spans, verified)
    vim.list_extend(spans.comments, verified.comments)
    row, col = nr, nc
  end
  return spans
end

local boundaries = setmetatable({}, { __mode = 'k' })
function M.ownership(tree, bufnr, row, col, missing)
  local id, tick = buffer_version(bufnr)
  local cached = boundaries[tree]
  if not cached or cached.bufnr ~= id or cached.tick ~= tick then
    cached = { bufnr = id, tick = tick, checked = 0 }
    boundaries[tree] = cached
  end
  -- An overlapping close or shortened hash comment can hide a target even
  -- in an error-free tree. Check each line up to the cursor at most once.
  if missing and not cached.spans and not tree:root():has_error() then
    if row < cached.checked then
      return
    end
    if not vim.fn.matchbufline(id, [[\V??>\|#?\|<<<\|?\r]], cached.checked + 1, row + 1)[1] then
      cached.checked = row + 1
      return
    end
  end
  cached.spans = cached.spans or php_ranges(tree, id)
  local cursor = row and span_at(cached.spans, row, col)
  local function owned(node)
    if node:type() == 'text' then
      local limit = cached.spans.markup_end
      return not (cursor and cursor.root) and (not limit or select(3, node:end_()) <= limit)
    end
    local sr, sc, byte = node:start()
    local span = span_at(cached.spans, sr, sc)
    if not span or (row and cursor ~= span) then
      return false
    end
    if span.root and not row and node:tree() ~= span.root:tree() then
      return false
    end
    -- A marker in heredoc prose invalidates only the apparent comment.
    -- Splitting the interval there would also reject the complete string.
    if node:type() == 'comment' and literal_comment(node, span.context) then
      return false
    end
    local kind = node:type()
    local container = (kind == 'string_content' or kind == 'nowdoc_string') and node:parent()
      or node
    if container:type() == 'heredoc_body' or container:type() == 'nowdoc_body' then
      container = container:parent()
    end
    if span.targets then
      local target = span.targets[select(3, container:start())]
      return target and target[1] == container:type() and target[2] == select(3, container:end_())
    end
    local er, ec, last = node:end_()
    if span[3] and node:type() ~= 'comment' then
      local end_row, end_col = container:end_()
      if end_row > span[3] or end_row == span[3] and end_col > span[4] then
        return false
      end
    end
    if span.root then
      local _, _, limit = span.root:end_()
      if last > limit then
        if node:type() ~= 'comment' or not line_end(vim.treesitter.get_node_text(node, id)) then
          return false
        end
        er, ec, last = span.root:end_()
      end
      local target = span.root:named_descendant_for_range(sr, sc, er, ec)
      return target
        and target:type() == node:type()
        and not target:has_error()
        and select(3, target:start()) == byte
        and select(3, target:end_()) == last
    end
    return true
  end
  return owned, cached.spans.comments, cursor and cursor.root
end

-- Remove exactly one delimiter pair, independent of the host commentstring.
function M.comment(raw, is_php)
  local close = is_php and line_end(raw)
  if close then
    raw = raw:sub(1, close - 1)
  end
  local body = raw:match('^//(.*)$')
    or raw:match('^#(.*)$')
    or raw:match('^/%*(.*)%*/$')
    or raw:match('^<!%-%-(.*)%-%->$')
  local clean = body and trim(body)
  return clean ~= '' and clean or nil
end

function M.quoted(raw, keep_quotes)
  local quote = raw:sub(1, 1)
  if #raw >= 2 and quote:find('[\'"`]') and raw:sub(-1) == quote then
    local inside = raw:sub(2, -2)
    if trim(inside) ~= '' then
      return keep_quotes and raw or inside
    end
  end
end

local function read(bufnr, span)
  local raw =
    table.concat(vim.api.nvim_buf_get_text(bufnr, span[1], span[2], span[3], span[4], {}), '\n')
  if span.kind == 'comment' then
    return M.comment(raw)
  end
  return M.quoted(raw)
end

local last_fallback
local function fallback_ranges(bufnr)
  local id, tick = buffer_version(bufnr)
  if not last_fallback or last_fallback.bufnr ~= id or last_fallback.tick ~= tick then
    last_fallback = { bufnr = id, tick = tick, spans = simple_ranges(id) }
  end
  return last_fallback
end

function M.at_position(bufnr, row, col)
  local cached = fallback_ranges(bufnr)
  local span = span_at(cached.spans, row, col)
  if span and config.config.targets[span.kind] then
    return read(cached.bufnr, span), span.kind
  end
end

function M.comments(bufnr)
  local cached = fallback_ranges(bufnr)
  local comments = {}
  for _, span in ipairs(cached.spans) do
    if span.kind == 'comment' then
      comments[span[1]] = read(cached.bufnr, span) or comments[span[1]]
    end
  end
  return comments
end

return M
