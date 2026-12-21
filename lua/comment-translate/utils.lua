local M = {}

---@param text string
---@return string
function M.trim(text)
  if not text then
    return ''
  end
  -- Splitting the two ends avoids backtracking over runs of interior spaces.
  local first = text:find('%S')
  return first and text:match('^.*%S', first) or ''
end

---@param lines string[]
---@return string
function M.merge_lines(lines)
  local cleaned = {}
  for _, line in ipairs(lines) do
    local trimmed = M.trim(line)
    if trimmed ~= '' then
      table.insert(cleaned, trimmed)
    end
  end
  return table.concat(cleaned, '\n')
end

---@param text string
---@param comment_chars string[]
---@return string
function M.remove_comment_chars(text, comment_chars)
  local result = text
  for _, char in ipairs(comment_chars) do
    result = result:gsub('^%s*' .. vim.pesc(char) .. '%s*', '')
    result = result:gsub('%s*' .. vim.pesc(char) .. '%s*$', '')
  end
  return M.trim(result)
end

---@param text string
---@return boolean
function M.is_empty(text)
  return not text or not text:find('%S')
end

---@param lang string
---@return string
function M.normalize_lang_code(lang)
  lang = lang:lower()
  lang = lang:gsub('_', '-')
  return lang
end

return M
