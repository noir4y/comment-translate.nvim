---@diagnostic disable: undefined-global
describe('health', function()
  local health
  local plugin
  local captured
  local bufnr
  local health_bufnr
  local original_bufnr
  local original_health, original_notify
  local original_get_parser
  local original_treesitter
  local original_has
  local original_env = {}

  local function restore_env()
    for key, value in pairs(original_env) do
      vim.env[key] = value
    end
    original_env = {}
  end

  local function set_env(key, value)
    if original_env[key] == nil then
      original_env[key] = vim.env[key]
    end
    vim.env[key] = value
  end

  local function contains_message(messages, pattern)
    for _, msg in ipairs(messages) do
      if msg:match(pattern) then
        return true
      end
    end
    return false
  end

  before_each(function()
    for name in pairs(package.loaded) do
      if name:match('^comment%-translate') then
        package.loaded[name] = nil
      end
    end
    package.loaded['plenary'] = true

    plugin = require('comment-translate')
    health = require('comment-translate.health')
    original_bufnr = vim.api.nvim_get_current_buf()
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    health_bufnr = vim.api.nvim_create_buf(false, true)
    original_treesitter = vim.treesitter
    original_get_parser = vim.treesitter.get_parser
    original_has = vim.fn.has
    health.set_target_bufnr(nil)

    captured = {
      ok = {},
      error = {},
      warn = {},
      info = {},
    }
    original_health = vim.health
    original_notify = vim.notify
    vim.health = {
      start = function() end,
      ok = function(msg)
        table.insert(captured.ok, msg)
      end,
      error = function(msg)
        table.insert(captured.error, msg)
      end,
      warn = function(msg)
        table.insert(captured.warn, msg)
      end,
      info = function(msg)
        table.insert(captured.info, msg)
      end,
    }
  end)

  after_each(function()
    vim.health = original_health
    vim.notify = original_notify
    vim.treesitter = original_treesitter
    vim.treesitter.get_parser = original_get_parser
    vim.fn.has = original_has
    health.set_target_bufnr(nil)
    if original_bufnr and vim.api.nvim_buf_is_valid(original_bufnr) then
      vim.api.nvim_set_current_buf(original_bufnr)
    end
    if health_bufnr and vim.api.nvim_buf_is_valid(health_bufnr) then
      vim.api.nvim_buf_delete(health_bufnr, { force = true })
    end
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
    restore_env()
  end)

  local function check_missing_setup()
    health.check()
    assert.is_true(contains_message(captured.warn, 'Plugin setup%(%) has not completed'))
    assert.is_false(contains_message(captured.ok, 'Plugin is configured'))
  end

  it('warns before setup even when defaults are available', function()
    check_missing_setup()
  end)

  it('does not count internal configuration as public setup', function()
    require('comment-translate.config').setup({})
    check_missing_setup()
  end)

  it('warns when the first setup fails validation', function()
    assert.has_error(function()
      plugin.setup({ hover = 1 })
    end)
    check_missing_setup()
  end)

  it('reports the default service and dependencies after setup', function()
    plugin.setup({})
    health.check()
    assert.is_true(contains_message(captured.ok, 'Plugin is configured'))
    assert.is_false(contains_message(captured.warn, 'Plugin setup'))
    assert.is_true(contains_message(captured.info, 'Translate service: google'))
    assert.is_true(contains_message(captured.ok, 'plenary%.nvim is installed'))
  end)

  it('keeps the configured provider when reconfiguration fails validation', function()
    plugin.setup({ translate_service = 'llm', llm = { provider = 'ollama' } })
    assert.has_error(function()
      plugin.setup({ hover = 1 })
    end)
    health.check()
    assert.is_true(contains_message(captured.ok, 'Plugin is configured'))
    assert.is_true(contains_message(captured.info, 'LLM provider: ollama'))
  end)

  for _, supported in ipairs({ true, false }) do
    it(
      'reports ' .. (supported and 'supported' or 'unsupported') .. ' Neovim versions against 0.10',
      function()
        vim.fn.has = function(feature)
          if feature == 'nvim-0.10' then
            return supported and 1 or 0
          end
          return original_has(feature)
        end
        health.check()
        if supported then
          assert.is_true(contains_message(captured.ok, 'Neovim version is 0%.10 or later'))
        else
          assert.is_true(contains_message(captured.error, 'Neovim 0%.10%+ is required'))
        end
      end
    )
  end

  it('should report parser availability for the requested buffer filetype', function()
    vim.bo[bufnr].filetype = 'lua'
    vim.api.nvim_set_current_buf(health_bufnr)
    health.set_target_bufnr(bufnr)
    vim.treesitter.get_parser = function(target_bufnr)
      assert.equals(bufnr, target_bufnr)
      return {}
    end

    health.check()

    assert.is_true(
      contains_message(
        captured.ok,
        'Tree%-sitter parser is available for the requested buffer filetype: lua'
      )
    )
  end)

  it('should warn when parser is unavailable for the requested buffer filetype', function()
    vim.bo[bufnr].filetype = 'lua'
    vim.api.nvim_set_current_buf(health_bufnr)
    health.set_target_bufnr(bufnr)
    vim.treesitter.get_parser = function()
      error('parser not found')
    end

    health.check()

    assert.is_true(
      contains_message(
        captured.warn,
        'Tree%-sitter parser is not available for the requested buffer filetype: lua'
      )
    )
  end)

  it('should report info when the requested buffer has no filetype', function()
    vim.bo[bufnr].filetype = ''
    vim.api.nvim_set_current_buf(health_bufnr)
    health.set_target_bufnr(bufnr)
    vim.treesitter.get_parser = function()
      error('should not be called')
    end

    health.check()

    assert.is_true(
      contains_message(
        captured.info,
        'The requested buffer has no filetype; skipped parser validation'
      )
    )
  end)

  it('should report info when no requested buffer was provided', function()
    vim.api.nvim_set_current_buf(health_bufnr)
    vim.bo[health_bufnr].filetype = 'checkhealth'
    vim.treesitter.get_parser = function()
      error('should not be called')
    end

    health.check()

    assert.is_true(
      contains_message(
        captured.info,
        'Parser validation was skipped because no target buffer was provided'
      )
    )
  end)

  it('should report info when the requested buffer is not a normal file buffer', function()
    vim.bo[bufnr].buftype = 'nofile'
    vim.bo[bufnr].filetype = 'lua'
    vim.api.nvim_set_current_buf(health_bufnr)
    health.set_target_bufnr(bufnr)
    vim.treesitter.get_parser = function()
      error('should not be called')
    end

    health.check()

    assert.is_true(
      contains_message(
        captured.info,
        'The requested buffer is not a normal file buffer %(buftype=nofile%); skipped parser validation'
      )
    )
  end)

  it('should warn when Tree-sitter API is unavailable', function()
    vim.treesitter = {}

    health.check()

    assert.is_true(
      contains_message(captured.warn, 'Tree%-sitter API is not available in this Neovim build')
    )
  end)

  it('reports an unsupported service even after successful setup', function()
    plugin.setup({})
    vim.notify = function() end
    plugin.setup({ translate_service = 'invalid-service' })
    health.check()
    assert.is_true(contains_message(captured.error, 'unsupported translate_service'))
    assert.is_false(contains_message(captured.ok, 'Plugin is configured'))
  end)

  it('reports an unsupported provider without displaying it or asking for a key', function()
    vim.notify = function() end
    plugin.setup({ translate_service = 'llm', llm = { provider = 'invalid-provider' } })
    health.check()
    assert.is_true(contains_message(captured.error, 'llm%.provider'))
    assert.is_false(contains_message(captured.ok, 'Plugin is configured'))
    assert.is_false(contains_message(captured.warn, 'Plugin setup'))
    assert.is_false(contains_message(captured.error, 'API key is missing'))
    assert.is_false(contains_message(captured.info, 'invalid%-provider'))
  end)

  it('should report missing api key for llm openai provider', function()
    plugin.setup({
      translate_service = 'llm',
      llm = {
        provider = 'openai',
        api_key = nil,
      },
    })
    set_env('OPENAI_API_KEY', nil)

    health.check()

    assert.is_true(contains_message(captured.error, 'LLM API key is missing'))
  end)

  it('should report ok when ollama provider is used without api key', function()
    plugin.setup({
      translate_service = 'llm',
      llm = {
        provider = 'ollama',
      },
    })

    health.check()

    assert.is_true(contains_message(captured.ok, 'not required for ollama'))
  end)

  it('should report local ollama does not require internet connectivity', function()
    plugin.setup({
      translate_service = 'llm',
      llm = {
        provider = 'ollama',
        endpoint = 'http://localhost:11434/api/chat',
      },
    })

    health.check()

    assert.is_true(
      contains_message(
        captured.info,
        'Local Ollama translation does not require internet connectivity'
      )
    )
  end)

  it('should report network access is required for non-local translation', function()
    plugin.setup({
      translate_service = 'llm',
      llm = {
        provider = 'ollama',
        endpoint = 'https://ollama.example.test/api/chat',
      },
    })

    health.check()

    assert.is_true(
      contains_message(
        captured.info,
        'Translation requires network access to the configured service'
      )
    )
  end)

  for _, case in ipairs({
    { 'userinfo', 'http://localhost:11434@remote.example/api/chat' },
    { 'an IPv6 suffix', 'http://[::1].example.test/api/chat' },
  }) do
    it('reports network access when ' .. case[1] .. ' makes loopback a prefix', function()
      plugin.setup({
        translate_service = 'llm',
        llm = { provider = 'ollama', endpoint = case[2] },
      })

      health.check()

      assert.is_false(
        contains_message(
          captured.info,
          'Local Ollama translation does not require internet connectivity'
        )
      )
      assert.is_true(
        contains_message(
          captured.info,
          'Translation requires network access to the configured service'
        )
      )
    end)
  end

  it('should report ok when provider key exists in env', function()
    plugin.setup({
      translate_service = 'llm',
      llm = {
        provider = 'anthropic',
      },
    })
    set_env('ANTHROPIC_API_KEY', 'anthropic-env-key')

    health.check()

    assert.is_true(contains_message(captured.ok, '^LLM API key is configured$'))
  end)

  it('should treat whitespace api key as missing', function()
    plugin.setup({
      translate_service = 'llm',
      llm = {
        provider = 'openai',
        api_key = '   ',
      },
    })
    set_env('OPENAI_API_KEY', nil)

    health.check()

    assert.is_true(contains_message(captured.error, 'LLM API key is missing'))
  end)
end)
