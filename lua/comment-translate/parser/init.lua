local M = {}
local buffer_revision = require('comment-translate.buffer_revision')
local php = require('comment-translate.parser.php')
local treesitter = require('comment-translate.parser.treesitter')
local regex = require('comment-translate.parser.regex')
local utils = require('comment-translate.utils')

local comment_tokens = {
  '//',
  '#',
  '--',
  '%',
  '/**',
  '/*',
  '*/',
  '--[[',
  ']]--',
}

local function get_comment_tokens(bufnr)
  local cs = vim.bo[bufnr or 0].commentstring
  if cs and cs:find('%%s') then
    local tokens = {}
    local prefix = cs:match('^(.*)%%s')
    local suffix = cs:match('%%s(.*)$')
    if prefix and prefix ~= '' then
      table.insert(tokens, prefix)
    end
    if suffix and suffix ~= '' then
      table.insert(tokens, suffix)
    end
    if #tokens > 0 then
      return tokens
    end
  end
  return comment_tokens
end

local function clean_comment_text(text, bufnr)
  if not text or text == '' then
    return text
  end

  local lines = vim.split(text, '\n', { plain = true })
  local stripped = {}

  local tokens = get_comment_tokens(bufnr)
  for _, line in ipairs(lines) do
    local cleaned = utils.remove_comment_chars(line, tokens)
    if not utils.is_empty(cleaned) then
      table.insert(stripped, cleaned)
    end
  end

  return utils.merge_lines(stripped)
end

local function normalize_text(text, node_type, bufnr)
  if not text then
    return nil
  end

  if node_type and node_type:find('comment') then
    return clean_comment_text(text, bufnr)
  end

  return utils.trim(text)
end

local function fallback_at_cursor(bufnr, row, col, fallback_range)
  if not fallback_range and php.language(vim.bo[bufnr].filetype) then
    return php.at_position(bufnr, row, col)
  end
  local comment = regex.get_comment_at_line(bufnr, row, col, fallback_range)
  if comment then
    local cleaned = normalize_text(clean_comment_text(comment, bufnr), 'comment')
    if utils.is_empty(cleaned) then
      return nil, 'comment'
    end
    return cleaned, 'comment'
  end

  local str = regex.get_string_at_position(bufnr, row, col, fallback_range)
  if str then
    local cleaned = normalize_text(str)
    if utils.is_empty(cleaned) then
      return nil, 'string'
    end
    return cleaned, 'string'
  end

  return nil, nil
end

-- Neovim can retain a parser and even its highlighter after 'filetype'
-- is cleared. vim.treesitter.start() can activate the same parser again.
local typed_highlighters = setmetatable({}, { __mode = 'k' })

local function needs_confirmation(bufnr)
  local active = vim.treesitter.highlighter.active[bufnr]
  if vim.bo[bufnr].filetype == '' then
    return buffer_revision.filetype_was_cleared(bufnr)
      and (not active or typed_highlighters[active])
  end
  if active then
    typed_highlighters[active] = true
  end
  return false
end

---@param bufnr? number
---@return string?, string?
function M.get_text_at_cursor(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  row = row - 1

  local confirm = needs_confirmation(bufnr)
  local text, node_type, handled, fallback_range = treesitter.get_text_at_position(bufnr, row, col)
  if not text then
    if handled then
      return nil, node_type
    end
    return fallback_at_cursor(bufnr, row, col, fallback_range)
  end

  if node_type == 'bounded_string' then
    node_type = 'string'
  elseif node_type == 'bounded_comment' then
    node_type = 'comment'
  else
    text = normalize_text(text, node_type, bufnr)
    if utils.is_empty(text) then
      return nil, node_type
    end
  end
  if confirm then
    local fallback, kind = fallback_at_cursor(bufnr, row, col)
    local category = node_type and node_type:find('comment') and 'comment' or 'string'
    if text ~= fallback or category ~= kind then
      return nil, node_type
    end
  end
  return text, node_type
end

---@param bufnr? number
---@return table<number, string>
function M.get_all_comments(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()

  local confirm = needs_confirmation(bufnr)
  local comments, handled, fallback_ranges, bounded = treesitter.get_all_comments(bufnr)
  if not handled then
    if php.language(vim.bo[bufnr].filetype) then
      return php.comments(bufnr)
    end
    comments = regex.get_all_comments(bufnr)
  else
    for _, range in ipairs(fallback_ranges) do
      for line, text in pairs(regex.get_all_comments(bufnr, range)) do
        if not comments[line] then
          comments[line] = text
        end
      end
    end
  end

  local fallback = handled and confirm and regex.get_all_comments(bufnr)
  local cleaned = {}
  for line, text in pairs(comments) do
    local normalized = bounded and bounded[line] and text or clean_comment_text(text, bufnr)
    if
      not utils.is_empty(normalized)
      and (not fallback or clean_comment_text(fallback[line], bufnr) == normalized)
    then
      cleaned[line] = normalized
    end
  end
  return cleaned
end

return M
