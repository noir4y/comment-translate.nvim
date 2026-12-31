---@diagnostic disable: undefined-global
describe('config', function()
  local config, original_notify

  before_each(function()
    original_notify = vim.notify
    -- Reset module cache
    package.loaded['comment-translate.config'] = nil
    config = require('comment-translate.config')
    config.reset()
  end)

  after_each(function()
    vim.notify = original_notify
  end)

  describe('setup', function()
    it('should use default values when no config provided', function()
      config.setup()

      assert.is_not_nil(config.config)
      assert.equals('google', config.config.translate_service)
      assert.is_true(config.config.hover.enabled)
      assert.equals(500, config.config.hover.delay)
      assert.is_false(config.config.immersive.enabled)
      assert.is_true(config.config.cache.enabled)
      assert.equals(1000, config.config.cache.max_entries)
      assert.equals(5000, config.config.max_length)
      assert.is_true(config.config.targets.comment)
      assert.is_true(config.config.targets.string)
      assert.equals('openai', config.config.llm.provider)
      assert.is_nil(config.config.llm.api_key)
      assert.equals('gpt-5.2', config.config.llm.model)
      assert.is_nil(config.config.llm.endpoint)
      assert.equals(20, config.config.llm.timeout)
      assert.equals('<leader>th', config.config.keymaps.hover)
      assert.equals('<leader>tc', config.config.keymaps.hover_manual)
      assert.equals('<leader>tr', config.config.keymaps.replace)
      assert.equals('<leader>tt', config.config.keymaps.toggle)
    end)

    it('should merge user config with defaults', function()
      config.setup({
        target_language = 'ja',
        translate_service = 'google',
        hover = {
          delay = 1000,
        },
        llm = {
          provider = 'anthropic',
          model = 'claude-sonnet-4-0',
        },
      })

      assert.equals('ja', config.config.target_language)
      assert.equals(1000, config.config.hover.delay)
      assert.equals('anthropic', config.config.llm.provider)
      assert.equals('claude-sonnet-4-0', config.config.llm.model)
      -- Default values should be preserved
      assert.is_true(config.config.hover.enabled)
      assert.is_true(config.config.hover.auto)
      assert.equals(20, config.config.llm.timeout)
    end)

    it('should handle nested config correctly', function()
      config.setup({
        immersive = {
          enabled = true,
        },
      })

      assert.is_true(config.config.immersive.enabled)
    end)

    it('should handle empty config', function()
      config.setup({})

      assert.is_not_nil(config.config)
      assert.equals('google', config.config.translate_service)
      assert.equals('openai', config.config.llm.provider)
      assert.is_not_nil(config.config.hover)
      assert.is_not_nil(config.config.immersive)
    end)

    it('rejects true and empty keymaps and preserves custom and disabled mappings', function()
      local keymaps = { hover = ' ', hover_manual = false, replace = '<F9>', toggle = false }
      config.setup({ target_language = 'ja', keymaps = keymaps })
      assert.same(keymaps, config.get().keymaps)

      for name in pairs(keymaps) do
        for _, value in ipairs({ true, '' }) do
          local options = { target_language = 'fr', keymaps = { [name] = value } }
          local ok, err = pcall(config.setup, options)
          assert.is_false(ok)
          assert.matches('keymaps%.' .. name, err)
          assert.equals('ja', config.get().target_language)
          assert.same(keymaps, config.get().keymaps)
        end
      end
    end)

    it('reports unsupported destinations without echoing or rewriting the value', function()
      local notices = {}
      vim.notify = function(message)
        notices[#notices + 1] = message
      end
      local service = { translate_service = 'invalid-service' }
      local provider = { translate_service = 'llm', llm = { provider = 'invalid-provider' } }
      config.setup(service)
      config.setup(provider)

      assert.equals(2, #notices)
      for i, name in ipairs({ 'translate_service', 'llm.provider' }) do
        assert.is_true(notices[i]:find(name, 1, true) ~= nil)
        assert.is_true(notices[i]:find('setup', 1, true) ~= nil)
        assert.is_nil(notices[i]:find('invalid-', 1, true))
      end
      assert.equals('invalid-service', service.translate_service)
      assert.equals('invalid-provider', provider.llm.provider)
    end)
  end)

  describe('get', function()
    it('should return current config', function()
      config.setup({ target_language = 'fr' })

      local current = config.get()
      assert.equals('fr', current.target_language)
    end)
  end)

  describe('reset', function()
    it('should reset to default config', function()
      config.setup({ target_language = 'zh' })
      config.reset()

      -- Should be back to default (system locale or 'en')
      assert.is_not_nil(config.config.target_language)
      assert.equals('google', config.config.translate_service)
    end)
  end)
end)
