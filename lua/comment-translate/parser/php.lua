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
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  return (stop == col + 5 and long_open(line, col))
    or (echo and stop == col + 3 and line:sub(col + 1, stop) == '<?=')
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
local function can_resume(bufnr, opener, row, col)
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
  if sr ~= 0 or sc ~= 0 or not rest then
    return false
  end
  rest = rest:gsub([[^%s+encoding%s*=%s*(["'])%a[%w._-]*%1]], '')
  rest = rest:gsub([[^%s+standalone%s*=%s*(["'])%a+%1]], '')
  return rest:match('^%s*$') ~= nil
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

-- The grammar can attach trailing literal text directly to a heredoc as
-- a comment. Only a braced interpolation switches its body back to PHP.
local function literal_comment(node)
  local parent = node:parent()
  while parent do
    if parent:type() == 'heredoc' or parent:type() == 'nowdoc' then
      return true
    end
    if parent:type() == 'heredoc_body' then
      local prev = node:prev_sibling()
      while prev and prev:type() ~= '{' and prev:type() ~= '}' do
        prev = prev:prev_sibling()
      end
      return not prev or prev:type() ~= '{'
    end
    node, parent = parent, parent:parent()
  end
  return false
end

local function comment_bounds(mark, bufnr)
  if literal_comment(mark) then
    return 'literal'
  end
  local row, col = mark:start()
  local er, ec = mark:end_()
  local last = er == row and math.min(ec, col + 2) or col + 2
  local prefix = vim.api.nvim_buf_get_text(bufnr, row, col, row, last, {})[1]
  if prefix ~= '//' and prefix:sub(1, 1) ~= '#' then
    return
  end
  local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
  local boundary, tag = line_end(line:sub(col + 1))
  local stop = boundary and col + boundary - 1 or #line
  if er == row and ec == stop or not boundary and er == row + 1 and ec == 0 then
    return
  end
  if tag and (er > row or ec > stop) then
    return 'close', stop
  end
  return 'omit', stop
end

local function scan_php(root, bufnr, spans, recovered, omitted)
  local opener, current, transition
  local error_end = 0
  local pattern = [[
    [(php_tag) (text_interpolation) (comment) (ERROR)] @boundary
    (function_call_expression function: (name) @callee)
  ]]
  if root:has_error() then
    -- A missing closing delimiter can mark a literal erroneous without an ERROR node.
    pattern = pattern
      .. [[
      [(string) (encapsed_string) (shell_command_expression) (heredoc) (nowdoc)] @literal
    ]]
  end
  local query = vim.treesitter.query.parse('php', pattern)
  for _, mark in query:iter_captures(root, bufnr) do
    local row, col, byte = mark:start()
    local kind, failed = mark:type(), mark:has_error()
    local halt = kind == 'name'
      and vim.treesitter.get_node_text(mark, bufnr):lower() == '__halt_compiler'
    if current and (kind == 'php_tag' or kind == 'text_interpolation' or failed or halt) then
      current[3], current[4] = row, col
    end
    if kind == 'php_tag' then
      if opener or (transition and mark:parent() ~= transition) then
        break
      end
      opener = mark
      if M.valid_tag(mark, bufnr, true) then
        current = { row, col, root = recovered and root }
        table.insert(spans, current)
      end
    elseif kind == 'text_interpolation' then
      if not opener or byte < error_end or failed then
        break
      end
      if not current then
        if can_resume(bufnr, opener, row, col) then
          return row, col + 2
        end
        break
      end
      transition, opener, current = mark, nil, nil
    elseif kind == 'comment' and current then
      local action, stop = comment_bounds(mark, bufnr)
      -- Original nodes would keep the weak cache key alive.
      if recovered and (not action or action == 'close') then
        table.insert(spans.comments, mark)
      end
      if action == 'close' then
        current[3], current[4] = row, stop
        return row, stop + 2
      elseif action then
        current[3], current[4] = row, col
        local er, ec = mark:end_()
        if action == 'omit' then
          if not omitted then
            return row, col, true
          end
          if not omitted[byte] or omitted[byte][3] ~= stop then
            break
          end
          er, ec = row, stop
        end
        current = { er, ec, root = current.root }
        table.insert(spans, current)
      end
    elseif halt or failed then
      if not opener or halt then
        break
      end
      error_end = math.max(error_end, select(3, mark:end_()))
      current = nil
    end
  end
end

-- The original tree can suggest where to split the work. A split is valid
-- only if the new tree independently reaches the same restart point.
local function restart_hints(root, bufnr)
  local hints = {}
  local pending = false
  local query = vim.treesitter.query.parse('php', '[(ERROR) (text_interpolation) (comment)] @mark')
  for _, mark in query:iter_captures(root, bufnr) do
    local row, col = mark:start()
    if mark:type() == 'ERROR' then
      pending = true
    elseif mark:type() == 'text_interpolation' then
      if pending then
        table.insert(hints, { row, col + 2 })
      end
      pending = false
    else
      local action, close = comment_bounds(mark, bufnr)
      if action == 'close' then
        table.insert(hints, { row, close + 2 })
      end
    end
  end
  return hints
end

local function parse_region(bufnr, ranges)
  local parser =
    require('vim.treesitter.languagetree').new(bufnr, 'php', { injections = { php = '' } })
  parser:set_included_regions({ ranges })
  return parser:parse(true)[1]:root()
end

-- Keep each comment marker but omit its unparsed tail, including any
-- unmatched quotes. Recheck all markers before trusting the new tree.
local function repair_comments(root, bufnr, first)
  local ranges, omitted = {}, {}
  local sr, sc = root:start()
  local er, ec = root:end_()
  local query = vim.treesitter.query.parse('php', '(comment) @comment')
  for _, mark in query:iter_captures(root, bufnr, first) do
    local row, col, byte = mark:start()
    local last, stop = mark:end_()
    local action, boundary = comment_bounds(mark, bufnr)
    if action == 'omit' and last == row and stop < boundary and (row > sr or col >= sc) then
      table.insert(ranges, { sr, sc, row, stop })
      omitted[byte] = { row, col, boundary }
      sr, sc = row, boundary
    end
  end
  if not next(omitted) then
    return
  end
  if sr < er or sr == er and sc < ec then
    table.insert(ranges, { sr, sc, er, ec })
  end
  local parsed = parse_region(bufnr, ranges)
  for byte, skip in pairs(omitted) do
    local row, col = unpack(skip)
    local candidate = parsed:named_descendant_for_range(row, col, row, col + 1)
    if
      not candidate
      or candidate:type() ~= 'comment'
      or select(3, candidate:start()) ~= byte
      or literal_comment(candidate)
    then
      return
    end
  end
  return parsed, omitted
end

local function verify_region(bufnr, sr, sc, er, ec, original)
  local spans = { comments = {} }
  local root = original
  if not root then
    local ok, parsed = pcall(parse_region, bufnr, { { sr, sc, er, ec } })
    if not ok then
      return spans
    end
    root = parsed
  end
  local row, col, repair = scan_php(root, bufnr, spans, root ~= original)
  -- An ERROR can enclose a shortened comment and end the scan before its marker.
  if repair or root:has_error() then
    local ok, parsed, omitted = pcall(repair_comments, root, bufnr, repair and row or nil)
    if ok and parsed then
      local verified = { comments = {} }
      return verified, scan_php(parsed, bufnr, verified, true, omitted)
    end
    if repair then
      return spans
    end
  end
  return spans, row, col
end

local function php_ranges(tree, bufnr)
  local root = tree:root()
  local sr, sc = root:start()
  local er, ec = root:end_()
  local spans, row, col = verify_region(bufnr, sr, sc, er, ec, root)
  if not row then
    return spans
  end
  local hints, i = restart_hints(root, bufnr), 1
  while row and (row < er or row == er and col < ec) do
    while hints[i] and (hints[i][1] < row or hints[i][1] == row and hints[i][2] <= col) do
      i = i + 1
    end
    local cut = hints[i]
    local verified, nr, nc =
      verify_region(bufnr, row, col, cut and cut[1] or er, cut and cut[2] or ec)
    if cut and (nr ~= cut[1] or nc ~= cut[2]) then
      i = #hints + 1
    else
      vim.list_extend(spans, verified)
      vim.list_extend(spans.comments, verified.comments)
      row, col = nr, nc
    end
  end
  return spans
end

local boundaries = setmetatable({}, { __mode = 'k' })
function M.ownership(tree, bufnr, row, col)
  local id, tick = buffer_version(bufnr)
  local cached = boundaries[tree]
  if not cached or cached.bufnr ~= id or cached.tick ~= tick then
    cached = { bufnr = id, tick = tick, spans = php_ranges(tree, id) }
    boundaries[tree] = cached
  end
  local cursor = row and span_at(cached.spans, row, col)
  local function owned(node)
    local sr, sc, byte = node:start()
    local span = span_at(cached.spans, sr, sc)
    if not span or (row and cursor ~= span) then
      return false
    end
    if span.root then
      if not row and node:tree() ~= span.root:tree() then
        return false
      end
      local er, ec, last = node:end_()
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

-- Unicode White_Space at the edges of a verified comment.
local whitespace = ' \t\n\v\f\r'
  .. vim.fn.list2str({ 0x0085, 0x00a0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 })
  .. vim.fn.list2str(vim.fn.range(0x2000, 0x200a))

-- Vim's trim() also consumes combining marks attached to a space.
-- Match individual UTF-8 code points and preserve the original interior.
local function trim(body)
  local first, last = 1, #body
  while first <= last do
    local char = body:match('^.[\128-\191]*', first)
    if not whitespace:find(char, 1, true) then
      break
    end
    first = first + #char
  end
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
