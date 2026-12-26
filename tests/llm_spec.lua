---@diagnostic disable: undefined-global
describe('translate.llm', function()
  local config
  local llm
  local cache
  local original_notify
  local original_executable
  local original_env = {}
  local notify_messages
  local job_state

  local function restore_env()
    for key, value in pairs(original_env) do
      vim.env[key] = value
    end
    original_env = {}
  end

  local function set_env(key, value)
    if original_env[key] == nil then
      original_env[key] = os.getenv(key)
    end
    vim.env[key] = value
  end

  local function setup_fake_job()
    job_state = {
      new_calls = 0,
      start_calls = 0,
      exit_code = 0,
      stdout = '',
      stderr_lines = {},
      last_opts = nil,
    }

    local FakeJob = {}
    function FakeJob.new(_, opts)
      job_state.new_calls = job_state.new_calls + 1
      job_state.last_opts = opts
      return setmetatable({
        _opts = opts,
      }, {
        __index = {
          result = function()
            return { job_state.stdout }
          end,
          start = function(job)
            job_state.start_calls = job_state.start_calls + 1
            for _, line in ipairs(job_state.stderr_lines or {}) do
              job._opts.on_stderr(nil, line)
            end
            job._opts.on_exit(job, job_state.exit_code)
          end,
        },
      })
    end

    package.loaded['plenary.job'] = FakeJob
  end

  local function await_callback(fn)
    local done = false
    local value = nil
    fn(function(result)
      value = result
      done = true
    end)
    assert.is_true(vim.wait(1000, function()
      return done
    end))
    return value
  end

  local function decode_curl_config_string(value)
    local result = {}
    local i = 1
    while i <= #value do
      local char = value:sub(i, i)
      if char == '\\' then
        local next_char = value:sub(i + 1, i + 1)
        if next_char == 'n' then
          table.insert(result, '\n')
        elseif next_char == 'r' then
          table.insert(result, '\r')
        elseif next_char == 't' then
          table.insert(result, '\t')
        else
          table.insert(result, next_char)
        end
        i = i + 2
      else
        table.insert(result, char)
        i = i + 1
      end
    end
    return table.concat(result, '')
  end

  local function config_values(writer, option)
    local values = {}
    local prefix = option .. ' = "'
    for line in writer:gmatch('[^\n]+') do
      if line:sub(1, #prefix) == prefix then
        table.insert(values, decode_curl_config_string(line:sub(#prefix + 1, -2)))
      end
    end
    return values
  end

  local function config_value(writer, option)
    return config_values(writer, option)[1]
  end

  local function has_config_value(writer, option, expected)
    for _, value in ipairs(config_values(writer, option)) do
      if value == expected then
        return true
      end
    end
    return false
  end

  local function extract_request_body(opts)
    return vim.fn.json_decode(config_value(opts.writer, 'data-raw'))
  end

  local function assert_uses_stdin_config(opts)
    assert.is_true(opts.command == 'curl')
    assert.is_true(
      vim.deep_equal(opts.args, { '--disable', '--config', '-' }),
      'Unexpected curl arguments'
    )
    assert.is_true(type(opts.writer) == 'string')
  end

  local function assert_args_do_not_contain(opts, needle)
    assert.is_nil(table.concat(opts.args, '\n'):find(needle, 1, true))
  end

  before_each(function()
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.translate.cache'] = nil
    package.loaded['comment-translate.translate.llm'] = nil
    package.loaded['plenary.job'] = nil

    setup_fake_job()

    config = require('comment-translate.config')
    config.reset()
    cache = require('comment-translate.translate.cache')
    cache.clear()
    llm = require('comment-translate.translate.llm')

    notify_messages = {}
    original_notify = vim.notify
    original_executable = vim.fn.executable
    vim.notify = function(msg, level)
      table.insert(notify_messages, { msg = msg, level = level })
    end
  end)

  after_each(function()
    vim.notify = original_notify
    vim.fn.executable = original_executable
    restore_env()
  end)

  it('should build openai request and parse response', function()
    config.setup({
      llm = {
        provider = 'openai',
        api_key = 'openai-key',
        model = 'gpt-5.2',
        timeout = 12,
      },
    })
    job_state.stdout = vim.fn.json_encode({
      choices = {
        { message = { content = 'こんにちは' } },
      },
    })

    local result = await_callback(function(cb)
      llm.translate('hello', 'ja', 'en', cb)
    end)

    assert.equals('こんにちは', result)
    assert.equals(1, job_state.new_calls)
    assert_uses_stdin_config(job_state.last_opts)
    assert_args_do_not_contain(job_state.last_opts, 'openai-key')
    assert_args_do_not_contain(job_state.last_opts, 'hello')
    assert.equals(
      'https://api.openai.com/v1/chat/completions',
      config_value(job_state.last_opts.writer, 'url')
    )
    assert.is_true(
      has_config_value(job_state.last_opts.writer, 'header', 'Authorization: Bearer openai-key')
    )
    local body = extract_request_body(job_state.last_opts)
    assert.equals('gpt-5.2', body.model)
    assert.equals('system', body.messages[1].role)
    assert.equals('user', body.messages[2].role)
  end)

  it('should use OPENAI_API_KEY for openai provider', function()
    set_env('OPENAI_API_KEY', 'env-openai-key')
    config.setup({
      llm = {
        provider = 'openai',
        model = 'my-model',
        endpoint = 'https://example.com/v1/chat/completions',
      },
    })
    job_state.stdout = vim.fn.json_encode({
      choices = {
        { message = { content = '訳文' } },
      },
    })

    local result = await_callback(function(cb)
      llm.translate('text', 'ja', nil, cb)
    end)

    assert.equals('訳文', result)
    assert_uses_stdin_config(job_state.last_opts)
    assert_args_do_not_contain(job_state.last_opts, 'env-openai-key')
    assert.equals(
      'https://example.com/v1/chat/completions',
      config_value(job_state.last_opts.writer, 'url')
    )
    assert.is_true(
      has_config_value(job_state.last_opts.writer, 'header', 'Authorization: Bearer env-openai-key')
    )
  end)

  it('should build anthropic request and parse response', function()
    config.setup({
      llm = {
        provider = 'anthropic',
        api_key = 'anthropic-key',
        model = 'claude-sonnet-4-0',
      },
    })
    job_state.stdout = vim.fn.json_encode({
      content = {
        { type = 'text', text = '翻訳結果' },
      },
    })

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', 'en', cb)
    end)

    assert.equals('翻訳結果', result)
    assert_uses_stdin_config(job_state.last_opts)
    assert_args_do_not_contain(job_state.last_opts, 'anthropic-key')
    assert.equals(
      'https://api.anthropic.com/v1/messages',
      config_value(job_state.last_opts.writer, 'url')
    )
    assert.is_true(
      has_config_value(job_state.last_opts.writer, 'header', 'x-api-key: anthropic-key')
    )
    assert.is_true(
      has_config_value(job_state.last_opts.writer, 'header', 'anthropic-version: 2023-06-01')
    )
    local body = extract_request_body(job_state.last_opts)
    assert.equals('claude-sonnet-4-0', body.model)
    assert.equals('user', body.messages[1].role)
  end)

  it('should build gemini request and parse response', function()
    config.setup({
      llm = {
        provider = 'gemini',
        api_key = 'gemini-key',
        model = 'gemini-2.5-flash',
      },
    })
    job_state.stdout = vim.fn.json_encode({
      candidates = {
        {
          content = {
            parts = {
              { text = 'Gemini訳' },
            },
          },
        },
      },
    })

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.equals('Gemini訳', result)
    assert_uses_stdin_config(job_state.last_opts)
    assert_args_do_not_contain(job_state.last_opts, 'gemini-key')
    assert.matches(
      '^https://generativelanguage%.googleapis%.com/.+:generateContent$',
      config_value(job_state.last_opts.writer, 'url')
    )
    assert.is_true(
      has_config_value(job_state.last_opts.writer, 'header', 'x-goog-api-key: gemini-key')
    )
    assert.is_false(
      has_config_value(job_state.last_opts.writer, 'header', 'Authorization: Bearer gemini-key')
    )
    assert.is_false(has_config_value(job_state.last_opts.writer, 'header', 'x-api-key: gemini-key'))
    local body = extract_request_body(job_state.last_opts)
    assert.equals(
      'Translate the following text from auto to ja. Return only translated text.\n\nsource',
      body.contents[1].parts[1].text
    )
  end)

  it('should use GEMINI_API_KEY for gemini provider', function()
    set_env('GEMINI_API_KEY', 'env-gemini-key')
    config.setup({
      llm = {
        provider = 'gemini',
        model = 'gemini-2.5-flash',
      },
    })
    job_state.stdout = vim.fn.json_encode({
      candidates = {
        {
          content = {
            parts = {
              { text = 'Gemini訳' },
            },
          },
        },
      },
    })

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.equals('Gemini訳', result)
    assert_uses_stdin_config(job_state.last_opts)
    assert_args_do_not_contain(job_state.last_opts, 'env-gemini-key')
    assert.matches(
      '^https://generativelanguage%.googleapis%.com/.+:generateContent$',
      config_value(job_state.last_opts.writer, 'url')
    )
    assert.is_true(
      has_config_value(job_state.last_opts.writer, 'header', 'x-goog-api-key: env-gemini-key')
    )
  end)

  it('should allow ollama without api key', function()
    config.setup({
      llm = {
        provider = 'ollama',
        model = 'translategemma:4b',
      },
    })
    job_state.stdout = vim.fn.json_encode({
      message = {
        content = 'ローカル翻訳',
      },
    })

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.equals('ローカル翻訳', result)
    assert_uses_stdin_config(job_state.last_opts)
    assert.equals(
      'http://localhost:11434/api/chat',
      config_value(job_state.last_opts.writer, 'url')
    )
    assert.is_false(
      has_config_value(job_state.last_opts.writer, 'header', 'Authorization: Bearer ')
    )
  end)

  it('rejects a direct request to an unsupported provider even with an OpenAI key', function()
    config.setup({
      cache = { enabled = false },
      llm = {
        provider = 'invalid-provider',
        api_key = 'fixture-key',
      },
    })

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.is_nil(result)
    assert.equals(0, job_state.new_calls)
    assert.is_true(notify_messages[1].msg:find('llm.provider', 1, true) ~= nil)
  end)

  it('should fail when api key is missing for non-ollama provider', function()
    set_env('ANTHROPIC_API_KEY', nil)
    config.setup({
      llm = {
        provider = 'anthropic',
      },
    })

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.is_nil(result)
    assert.equals(0, job_state.new_calls)
    assert.matches('API key is missing', notify_messages[1].msg)
  end)

  it('should fail when curl is not installed', function()
    config.setup({
      llm = {
        provider = 'openai',
        api_key = 'openai-key',
      },
    })
    vim.fn.executable = function(bin)
      if bin == 'curl' then
        return 0
      end
      return original_executable(bin)
    end

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.is_nil(result)
    assert.equals(0, job_state.new_calls)
    assert.matches('curl is required for translation', notify_messages[1].msg)
  end)

  describe('endpoint policy', function()
    local function request(provider, endpoint)
      config.setup({
        translate_service = 'llm',
        cache = { enabled = false },
        llm = {
          provider = provider,
          endpoint = endpoint,
          model = 'fixture-model',
          api_key = 'fixture-key',
          system_prompt = 'fixture-system',
        },
      })
      return await_callback(function(cb)
        require('comment-translate.translate').translate('fixture-input', 'ja', 'en', cb)
      end)
    end

    for _, case in ipairs({
      { 'remote HTTP', 'openai', 'http://remote.example.test' },
      { 'remote HTTP', 'anthropic', 'http://remote.example.test:8080' },
      { 'remote HTTP', 'gemini', 'HTTP://remote.example.test' },
      { 'remote HTTP', 'ollama', 'http://remote.example.test:11434' },
      { 'a hostname prefix', 'ollama', 'http://localhost.example.test' },
      { 'an IPv4 prefix', 'ollama', 'http://127.0.0.1.example.test' },
      { 'an IPv6 prefix', 'ollama', 'http://[::1].example.test' },
      { 'misleading userinfo', 'openai', 'http://localhost:11434@remote.example.test' },
      { 'loopback userinfo', 'ollama', 'http://user@localhost' },
      { 'a nonnumeric port', 'ollama', 'http://localhost:bad' },
      { 'a non-HTTP scheme', 'ollama', 'file:///tmp/comment-translate' },
    }) do
      it('rejects ' .. case[1] .. ' for ' .. case[2] .. ' before curl', function()
        local result = request(case[2], case[3] .. '/private-path')
        assert.equals(0, job_state.new_calls)
        assert.is_true(result == nil)
        assert.equals(1, #notify_messages)
        local message = notify_messages[1].msg
        assert.is_true(message:lower():find('use https', 1, true) ~= nil)
        for _, value in ipairs({ case[3], 'private-path', 'fixture-key', 'fixture-input' }) do
          assert.is_nil(message:find(value, 1, true))
        end
      end)
    end

    local prompt =
      'Translate the following text from en to ja. Return only translated text.\n\nfixture-input'
    local system = { role = 'system', content = 'fixture-system' }
    local user = { role = 'user', content = prompt }
    local json = 'Content-Type: application/json'
    local headers = {
      openai = { json, 'Authorization: Bearer fixture-key' },
      anthropic = { json, 'x-api-key: fixture-key', 'anthropic-version: 2023-06-01' },
      gemini = { json, 'x-goog-api-key: fixture-key' },
      ollama = { json },
    }
    local bodies = {
      openai = { model = 'fixture-model', temperature = 0, messages = { system, user } },
      anthropic = {
        model = 'fixture-model',
        max_tokens = 1024,
        temperature = 0,
        system = system.content,
        messages = { user },
      },
      gemini = {
        systemInstruction = { parts = { { text = system.content } } },
        contents = { { parts = { { text = prompt } } } },
        generationConfig = { temperature = 0 },
      },
      ollama = {
        model = 'fixture-model',
        stream = false,
        messages = { system, user },
        options = { temperature = 0 },
      },
    }
    local https = 'HTTPS://trusted.example.test:8443/Chat?version=V1'
    for _, case in ipairs({
      { 'openai', 'HTTPS', https },
      { 'anthropic', 'HTTPS', https },
      { 'gemini', 'HTTPS', https },
      { 'ollama', 'HTTPS', https },
      { 'ollama', 'default' },
      { 'ollama', 'localhost', 'HTTP://LOCALHOST:11435/Chat' },
      { 'openai', 'IPv4 loopback', 'http://127.0.0.1?model=local' },
      { 'ollama', 'IPv6 loopback', 'http://[::1]:11434/api/chat' },
    }) do
      it('sends one exact request to the ' .. case[1] .. ' ' .. case[2] .. ' endpoint', function()
        local provider, endpoint = case[1], case[3]
        request(provider, endpoint)
        assert.equals(1, job_state.new_calls)
        assert.equals(1, job_state.start_calls)
        local opts = job_state.last_opts
        assert_uses_stdin_config(opts)
        local urls = config_values(opts.writer, 'url')
        assert.is_true(vim.deep_equal({ endpoint or 'http://localhost:11434/api/chat' }, urls))
        assert.is_true(vim.deep_equal(headers[provider], config_values(opts.writer, 'header')))
        assert.equals(1, #config_values(opts.writer, 'data-raw'))
        local ok, body = pcall(extract_request_body, opts)
        assert.is_true(ok and vim.deep_equal(bodies[provider], body))
      end)
    end
  end)

  it('should return nil when curl exits with error', function()
    config.setup({
      llm = {
        provider = 'openai',
        api_key = 'openai-key',
      },
    })
    job_state.exit_code = 22
    job_state.stderr_lines = { 'curl failed with source and openai-key' }
    job_state.stdout = ''

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.is_nil(result)
    assert.matches('LLM translation failed', notify_messages[1].msg)
    assert.is_nil(notify_messages[1].msg:find('source', 1, true))
    assert.is_nil(notify_messages[1].msg:find('openai-key', 1, true))
    assert.is_nil(notify_messages[1].msg:find('curl failed', 1, true))
  end)

  it('should return nil for invalid json response', function()
    config.setup({
      llm = {
        provider = 'openai',
        api_key = 'openai-key',
      },
    })
    job_state.stdout = 'not-json'

    local result = await_callback(function(cb)
      llm.translate('source', 'ja', nil, cb)
    end)

    assert.is_nil(result)
    assert.matches('Failed to parse LLM response', notify_messages[1].msg)
  end)

  describe('Visual replacement', function()
    local bufnr
    local source = { 'first line', 'second line', 'third line' }

    before_each(function()
      package.loaded['comment-translate.commands'] = nil
      bufnr = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_set_current_buf(bufnr)
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, source)
      vim.cmd('let &l:undolevels = &l:undolevels')
    end)

    after_each(function()
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end)

    local function replace()
      notify_messages = {}
      vim.cmd('normal! gg0V2j')
      require('comment-translate.commands').replace_selection()
      assert.is_true(vim.wait(1000, function()
        return #notify_messages > 0
      end))
      return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    end

    local responses = {
      openai = function(limited)
        local reason = limited and 'length' or 'stop'
        return { choices = { { finish_reason = reason, message = { content = 'short' } } } }
      end,
      anthropic = function(limited)
        local reason = limited and 'max_tokens' or 'end_turn'
        return { stop_reason = reason, content = { { type = 'text', text = 'short' } } }
      end,
      gemini = function(limited)
        local reason = limited and 'MAX_TOKENS' or 'STOP'
        local content = { parts = { { text = 'short' } } }
        return { candidates = { { finishReason = reason, content = content } } }
      end,
      ollama = function(limited)
        local reason = limited and 'length' or 'stop'
        return { done = true, done_reason = reason, message = { content = 'short' } }
      end,
    }

    for provider, response in pairs(responses) do
      it('rejects truncated ' .. provider .. ' output and caches a completed retry', function()
        config.setup({
          translate_service = 'llm',
          llm = { provider = provider, api_key = 'fixture-key' },
          cache = { enabled = true },
        })
        job_state.stdout = vim.fn.json_encode(response(true))
        local tick = vim.b[bufnr].changedtick
        assert.is_true(vim.deep_equal(source, replace()))
        assert.equals(tick, vim.b[bufnr].changedtick)
        assert.equals(1, job_state.new_calls)
        assert.equals(0, cache.size())
        assert.equals(1, #notify_messages)
        assert.is_true(notify_messages[1].msg == 'Translation failed')

        job_state.stdout = vim.fn.json_encode(response(false))
        assert.is_true(vim.deep_equal({ 'short' }, replace()))
        assert.equals(2, job_state.new_calls)
        assert.equals(1, cache.size())

        vim.cmd('silent undo')
        assert.is_true(vim.deep_equal(source, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)))
        assert.is_true(vim.deep_equal({ 'short' }, replace()))
        assert.equals(2, job_state.new_calls)
      end)
    end
  end)

  it('should reuse cache and avoid duplicate requests', function()
    config.setup({
      llm = {
        provider = 'openai',
        api_key = 'openai-key',
      },
    })
    job_state.stdout = vim.fn.json_encode({
      choices = {
        { message = { content = 'cached-translation' } },
      },
    })

    local first = await_callback(function(cb)
      llm.translate('cache-me', 'ja', nil, cb)
    end)
    local second = await_callback(function(cb)
      llm.translate('cache-me', 'ja', nil, cb)
    end)

    assert.equals('cached-translation', first)
    assert.equals('cached-translation', second)
    assert.equals(1, job_state.new_calls)
  end)
end)
