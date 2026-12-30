local M = {}
local utils = require('comment-translate.utils')

local function read_response(job, exit_code, request)
  if exit_code ~= 0 then
    vim.notify('comment-translate: ' .. request.curl_error, vim.log.levels.WARN)
    return nil
  end

  local result = table.concat(job:result(), '')
  if result == '' then
    return nil
  end
  local ok, json = pcall(vim.fn.json_decode, result)
  if not ok or not json then
    vim.notify('comment-translate: ' .. request.parse_error, vim.log.levels.WARN)
    return nil
  end

  local translated = request.extract(json)
  if translated and translated ~= '' then
    return translated
  end
end

function M.backend(service, prepare)
  local cache = require('comment-translate.translate.cache')
  local curl_available

  ---@param text string
  ---@param target_lang string
  ---@param source_lang? string
  ---@param callback fun(result: string?)
  ---@param can_send? fun(): boolean
  return function(text, target_lang, source_lang, callback, can_send)
    if not callback then
      error('callback is required')
    end
    local config = require('comment-translate.config')
    local settings = config.config

    local function schedule(deliver)
      local function run()
        deliver(settings == config.config)
      end
      if can_send then
        require('comment-translate.autocmds').after_autocmds(run)
      else
        vim.schedule(function()
          config.after_setup(run)
        end)
      end
    end

    local function finish(result, err)
      schedule(function(current)
        if not current then
          callback(nil)
          return
        end
        if err then
          vim.notify('comment-translate: ' .. err, vim.log.levels.ERROR)
        end
        callback(result)
      end)
    end

    local err = config.translation_error(service)
    if err then
      return finish(nil, service == 'llm' and err or nil)
    end

    target_lang = utils.normalize_lang_code(target_lang)
    source_lang = utils.normalize_lang_code(source_lang or 'auto')
    local request = prepare(settings)
    local namespace = cache.namespace(request.namespace)
    local cached = cache.get(text, target_lang, source_lang, namespace)
    if cached then
      return finish(cached)
    end
    if utils.is_empty(text) then
      return finish('')
    end
    if #text > settings.max_length then
      return finish(nil)
    end

    local writer, build_error = request.build(text, target_lang, source_lang)
    if not writer then
      return finish(nil, build_error)
    end
    if curl_available == nil then
      curl_available = vim.fn.executable('curl') == 1
    end
    if not curl_available then
      return finish(nil, 'curl is required for translation')
    end

    local function is_current()
      return settings == config.config and not config.translation_error(service)
    end

    local ok, Job = pcall(require, 'plenary.job')
    if not ok then
      return finish(nil, 'plenary.nvim is required for translation')
    end
    if not is_current() then
      return finish(nil)
    end

    local start_failed = false
    local created, job = pcall(Job.new, Job, {
      command = 'curl',
      args = { '--disable', '--config', '-' },
      writer = writer,
      on_stderr = function() end,
      on_exit = function(j, exit_code)
        schedule(function(current)
          if start_failed then
            return
          end
          local result = current and read_response(j, exit_code, request)
          if not result or not is_current() then
            callback(nil)
            return
          end
          cache.set(text, result, target_lang, source_lang, namespace)
          callback(result)
        end)
      end,
    })
    if not created then
      return finish(nil, request.curl_error)
    end
    if not is_current() or (can_send and not can_send()) then
      return finish(nil)
    end
    if not pcall(job.start, job) then
      start_failed = true
      return finish(nil, request.curl_error)
    end
  end
end

return M
