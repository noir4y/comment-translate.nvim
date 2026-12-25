local M = {}
local request = require('comment-translate.translate.request')
local curl_config = require('comment-translate.translate.curl_config')
local utils = require('comment-translate.utils')

---@param provider string
---@param llm_config table
---@return string?
local function resolve_api_key(provider, llm_config)
  local api_key = llm_config.api_key

  if api_key and utils.trim(api_key) ~= '' then
    return api_key
  end

  local env_candidates = {
    openai = { 'OPENAI_API_KEY' },
    anthropic = { 'ANTHROPIC_API_KEY' },
    gemini = { 'GEMINI_API_KEY' },
    ollama = {},
  }

  for _, env_name in ipairs(env_candidates[provider] or {}) do
    local value = vim.env[env_name]
    if value and utils.trim(value) ~= '' then
      return value
    end
  end

  return nil
end

---@param provider string
---@param llm_config table
---@return string
local function resolve_endpoint(provider, llm_config)
  if llm_config.endpoint and utils.trim(llm_config.endpoint) ~= '' then
    return llm_config.endpoint
  end

  if provider == 'openai' then
    return 'https://api.openai.com/v1/chat/completions'
  end
  if provider == 'anthropic' then
    return 'https://api.anthropic.com/v1/messages'
  end
  if provider == 'gemini' then
    return string.format(
      'https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent',
      llm_config.model
    )
  end
  return 'http://localhost:11434/api/chat'
end

---@param provider string
---@param response table
---@return string?
local function extract_translated_text(provider, response)
  if type(response) ~= 'table' then
    return nil
  end

  if provider == 'anthropic' then
    if response.stop_reason == 'max_tokens' then
      return nil
    end
    local content = response.content
    if type(content) ~= 'table' then
      return nil
    end
    local chunks = {}
    for _, item in ipairs(content) do
      if type(item) == 'table' and type(item.text) == 'string' and item.text ~= '' then
        table.insert(chunks, item.text)
      end
    end
    if #chunks > 0 then
      return utils.trim(table.concat(chunks, ''))
    end
    return nil
  end

  if provider == 'gemini' then
    local candidates = response.candidates
    if type(candidates) ~= 'table' or type(candidates[1]) ~= 'table' then
      return nil
    end
    if candidates[1].finishReason == 'MAX_TOKENS' then
      return nil
    end
    local content = candidates[1].content
    if type(content) ~= 'table' or type(content.parts) ~= 'table' then
      return nil
    end
    local chunks = {}
    for _, part in ipairs(content.parts) do
      if type(part) == 'table' and type(part.text) == 'string' and part.text ~= '' then
        table.insert(chunks, part.text)
      end
    end
    if #chunks > 0 then
      return utils.trim(table.concat(chunks, ''))
    end
    return nil
  end

  if provider == 'ollama' then
    if response.done_reason == 'length' then
      return nil
    end
    local message = response.message
    if type(message) ~= 'table' or type(message.content) ~= 'string' then
      return nil
    end
    return utils.trim(message.content)
  end

  -- OpenAI response format
  local choices = response.choices
  if type(choices) ~= 'table' or type(choices[1]) ~= 'table' then
    return nil
  end
  if choices[1].finish_reason == 'length' then
    return nil
  end

  local message = choices[1].message
  if type(message) ~= 'table' then
    return nil
  end

  local content = message.content
  if type(content) == 'string' then
    return utils.trim(content)
  end

  if type(content) == 'table' then
    local chunks = {}
    for _, item in ipairs(content) do
      if type(item) == 'table' and type(item.text) == 'string' and item.text ~= '' then
        table.insert(chunks, item.text)
      end
    end
    if #chunks > 0 then
      return utils.trim(table.concat(chunks, ''))
    end
  end

  return nil
end

---@param provider string
---@param model string
---@param system_prompt string
---@param user_prompt string
---@return table
local function build_payload(provider, model, system_prompt, user_prompt)
  if provider == 'anthropic' then
    return {
      model = model,
      max_tokens = 1024,
      temperature = 0,
      system = system_prompt,
      messages = {
        { role = 'user', content = user_prompt },
      },
    }
  end

  if provider == 'gemini' then
    return {
      systemInstruction = {
        parts = {
          { text = system_prompt },
        },
      },
      contents = {
        {
          parts = {
            { text = user_prompt },
          },
        },
      },
      generationConfig = {
        temperature = 0,
      },
    }
  end

  if provider == 'ollama' then
    return {
      model = model,
      stream = false,
      messages = {
        { role = 'system', content = system_prompt },
        { role = 'user', content = user_prompt },
      },
      options = {
        temperature = 0,
      },
    }
  end

  return {
    model = model,
    temperature = 0,
    messages = {
      { role = 'system', content = system_prompt },
      { role = 'user', content = user_prompt },
    },
  }
end

---@param provider string
---@param api_key string?
---@return string[]
local function build_headers(provider, api_key)
  local headers = {
    'Content-Type: application/json',
  }

  if provider == 'openai' then
    if api_key then
      table.insert(headers, 'Authorization: Bearer ' .. api_key)
    end
  elseif provider == 'anthropic' then
    if api_key then
      table.insert(headers, 'x-api-key: ' .. api_key)
    end
    table.insert(headers, 'anthropic-version: 2023-06-01')
  elseif provider == 'gemini' then
    if api_key then
      table.insert(headers, 'x-goog-api-key: ' .. api_key)
    end
  end

  return headers
end

M.translate = request.backend('llm', function(settings)
  local llm_config = settings.llm
  local provider = llm_config.provider
  local model = llm_config.model
  local endpoint = resolve_endpoint(provider, llm_config)
  local system_prompt = llm_config.system_prompt
    or 'You are a translation engine. Return only the translated text. Do not add explanations.'

  local function build(text, target_lang, source_lang)
    if not endpoint:lower():match('^https://') and not utils.is_loopback_endpoint(endpoint) then
      return nil,
        'Use HTTPS for llm.endpoint. HTTP is allowed only for localhost, 127.0.0.1, or [::1].'
    end

    local api_key = resolve_api_key(provider, llm_config)
    if provider ~= 'ollama' and not api_key then
      return nil, 'LLM API key is missing for provider ' .. provider
    end

    local user_prompt = string.format(
      'Translate the following text from %s to %s. Return only translated text.\n\n%s',
      source_lang,
      target_lang,
      text
    )
    local payload = build_payload(provider, model, system_prompt, user_prompt)
    local headers = build_headers(provider, api_key)

    local request_body = vim.fn.json_encode(payload)

    local request_config_lines = {
      'silent',
      'show-error',
      'fail',
      curl_config.option('max-time', tostring(llm_config.timeout)),
      curl_config.option('request', 'POST'),
    }

    for _, header in ipairs(headers) do
      table.insert(request_config_lines, curl_config.option('header', header))
    end

    table.insert(request_config_lines, curl_config.option('data-raw', request_body))
    table.insert(request_config_lines, curl_config.option('url', endpoint))

    return curl_config.build(request_config_lines)
  end

  return {
    namespace = { 'llm', provider, model, endpoint, system_prompt },
    build = build,
    extract = function(json)
      return extract_translated_text(provider, json)
    end,
    curl_error = 'LLM translation failed (curl error)',
    parse_error = 'Failed to parse LLM response',
  }
end)

return M
