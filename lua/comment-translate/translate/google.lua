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
  local translated_text = ''
  if json[1] and type(json[1]) == 'table' then
    for _, item in ipairs(json[1]) do
      if item[1] then
        translated_text = translated_text .. item[1]
      end
    end
  end
  return translated_text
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
