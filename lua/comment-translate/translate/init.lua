local M = {}

M.SERVICES = {
  google = 'google',
  llm = 'llm',
}

---@param service_name string
---@return table?
---@return string?
local function get_service(service_name)
  if service_name == M.SERVICES.google then
    return require('comment-translate.translate.google'), nil
  elseif service_name == M.SERVICES.llm then
    return require('comment-translate.translate.llm'), nil
  else
    return nil, 'Unknown translate service'
  end
end

---Translate text using configured service
---@param text string Text to translate
---@param target_lang? string Target language code
---@param source_lang? string Source language code
---@param callback fun(result: string?) Callback with translated text or nil on error
---@param service_name? string Override translation service
---@param can_send? fun(): boolean
function M.translate(text, target_lang, source_lang, callback, service_name, can_send)
  if not callback then
    vim.notify('comment-translate: callback is required for translate()', vim.log.levels.ERROR)
    return
  end

  local config = require('comment-translate.config')
  local settings = config.config
  target_lang = target_lang or settings.target_language
  if service_name == nil then
    service_name = settings.translate_service
  end

  local service, err = get_service(service_name)
  if not service or settings ~= config.config then
    if err then
      vim.notify('comment-translate: ' .. err, vim.log.levels.ERROR)
    end
    vim.schedule(function()
      callback(nil)
    end)
    return
  end

  service.translate(text, target_lang, source_lang, callback, can_send)
end

---@return string[]
function M.get_available_services()
  return { M.SERVICES.google, M.SERVICES.llm }
end

return M
