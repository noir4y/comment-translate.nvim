local M = {}
local request = require('comment-translate.translate.request')
local curl_config = require('comment-translate.translate.curl_config')

local function build(text, target_lang, source_lang)
  local url = string.format(
    'https://translate.googleapis.com/translate_a/single?client=gtx&sl=%s&tl=%s&dt=t',
    source_lang,
    target_lang
  )
  return curl_config.build({
    'silent',
    'show-error',
    'fail',
    'get',
    curl_config.option('max-time', '10'),
    curl_config.option('data-urlencode', 'q=' .. text),
    curl_config.option('url', url),
  })
end

local function extract(json)
  if type(json) ~= 'table' or type(json[1]) ~= 'table' then
    return nil
  end
  local parts = {}
  for i, item in ipairs(json[1]) do
    if type(item) ~= 'table' or type(item[1]) ~= 'string' then
      return nil
    end
    parts[i] = item[1]
  end
  return table.concat(parts)
end

M.translate = request.backend('google', function()
  return {
    namespace = { 'google' },
    build = build,
    extract = extract,
    curl_error = 'Translation failed (curl error)',
    parse_error = 'Failed to parse translation response',
  }
end)

return M
