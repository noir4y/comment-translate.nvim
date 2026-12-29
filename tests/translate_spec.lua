---@diagnostic disable: undefined-global
describe('translate', function()
  local translate

  before_each(function()
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.translate'] = nil
    package.loaded['comment-translate.translate.google'] = nil
    package.loaded['comment-translate.translate.llm'] = nil
    package.loaded['comment-translate.translate.cache'] = nil

    local config = require('comment-translate.config')
    config.reset()
    translate = require('comment-translate.translate')
  end)

  it('should include google and llm in available services', function()
    local services = translate.get_available_services()
    local found_google = false
    local found_llm = false

    for _, service in ipairs(services) do
      if service == 'google' then
        found_google = true
      end
      if service == 'llm' then
        found_llm = true
      end
    end

    assert.is_true(found_google)
    assert.is_true(found_llm)
  end)
end)

describe('backend cache isolation', function()
  local config, translate, original_job, original_notify, original_google_loader
  local jobs
  local function await_request(service, target, source)
    local done, value = false, nil
    translate.translate('fixture input', target or 'ja', source, function(result)
      done, value = true, result
    end, service)
    assert.is_true(vim.wait(1000, function()
      return done
    end))
    return value
  end

  before_each(function()
    for _, name in ipairs({
      'config',
      'translate',
      'translate.cache',
      'translate.google',
      'translate.llm',
    }) do
      package.loaded['comment-translate.' .. name] = nil
    end
    config = require('comment-translate.config')
    config.setup({
      translate_service = 'llm',
      llm = { provider = 'ollama', model = 'fixture-a', api_key = 'fixture-key' },
    })
    translate = require('comment-translate.translate')
    original_job = package.loaded['plenary.job']
    original_notify = vim.notify
    original_google_loader = package.preload['comment-translate.translate.google']
    jobs = {}
    package.loaded['plenary.job'] = {
      new = function(_, opts)
        local marker = 'result-' .. (#jobs + 1)
        local response
        local job = {
          result = function()
            return { vim.fn.json_encode(response) }
          end,
        }
        local google = opts.writer:find('translate.googleapis.com', 1, true)
        if google then
          response = { { { marker } } }
        elseif config.config.llm.provider == 'ollama' then
          response = { message = { content = marker } }
        else
          response = { choices = { { message = { content = marker } } } }
        end
        function job.start() end
        function job.finish()
          opts.on_exit(job, 0)
        end
        table.insert(jobs, job)
        vim.schedule(function()
          if not job.deferred then
            job:finish()
          end
        end)
        return job
      end,
    }
  end)

  after_each(function()
    package.loaded['plenary.job'] = original_job
    package.preload['comment-translate.translate.google'] = original_google_loader
    vim.notify = original_notify
  end)

  it('abandons service selection if loading the backend changes the configuration', function()
    local name = 'comment-translate.translate.google'
    local google = require(name)
    package.loaded[name] = nil
    config.setup({ cache = { enabled = false } })
    package.preload[name] = function()
      config.setup({
        translate_service = 'llm',
        llm = { provider = 'ollama' },
        cache = { enabled = false },
      })
      return google
    end
    assert.is_nil(await_request())
    assert.equals(0, #jobs)
    assert.equals('result-1', await_request())
    assert.equals(1, #jobs)
  end)

  local function flush()
    local done = false
    vim.schedule(function()
      done = true
    end)
    assert.is_true(vim.wait(1000, function()
      return done
    end))
  end

  for _, stage in ipairs({ 'new', 'start', 'start after exit' }) do
    it('completes a failed Job:' .. stage .. ' once and allows a retry', function()
      local fake = package.loaded['plenary.job']
      local new = fake.new
      function fake:new(opts)
        if stage == 'new' then
          error('private job details')
        end
        local job = new(self, opts)
        job.deferred = true
        function job.start()
          if stage == 'start after exit' then
            job:finish()
          end
          error('private job details')
        end
        return job
      end

      local calls, value, notices = 0, nil, {}
      vim.notify = function(message, level)
        notices[#notices + 1] = { message, level }
      end
      translate.translate('fixture input', 'ja', nil, function(result)
        calls, value = calls + 1, result
      end)
      assert.equals(0, calls)
      flush()
      if stage == 'start' then
        jobs[1]:finish()
        flush()
      end
      assert.equals(1, calls)
      assert.is_nil(value)
      assert.is_true(vim.deep_equal(notices, {
        { 'comment-translate: LLM translation failed (curl error)', vim.log.levels.ERROR },
      }))

      fake.new = new
      local expected = stage == 'new' and 'result-1' or 'result-2'
      assert.equals(expected, await_request())
      assert.equals(expected, await_request())
    end)
  end

  it('discards a response if the job reapplies settings while returning it', function()
    local calls, value = 0, nil
    local llm = require('comment-translate.translate.llm')
    llm.translate('fixture input', 'ja', nil, function(result)
      calls, value = calls + 1, result
    end)
    local job = jobs[1]
    job.deferred = true
    local result = job.result
    function job:result()
      config.setup(config.config)
      return result(self)
    end
    job:finish()
    flush()
    assert.equals(1, calls)
    assert.is_nil(value)
    assert.equals('result-2', await_request())
    assert.equals(2, #jobs)
  end)

  for _, service in ipairs({ 'google', 'llm' }) do
    for _, outcome in ipairs({ 'applied', 'rejected' }) do
      it('delivers one ' .. service .. ' callback after setup is ' .. outcome, function()
        local settings = { translate_service = service, llm = { provider = 'ollama' } }
        config.setup(settings)
        local calls, value = 0, nil
        translate.translate('fixture input', 'ja', nil, function(result)
          calls, value = calls + 1, result
        end)
        jobs[1].deferred = true
        local during
        vim.notify = function(_, level)
          if level == vim.log.levels.WARN then
            jobs[1]:finish()
            flush()
            during = calls
            if outcome == 'rejected' then
              config.setup({ hover = { delay = 'invalid' } })
            end
          end
        end
        local ok, err = pcall(config.setup, {
          translate_service = service == 'google' and 'llm' or 'google',
          llm = { provider = 'ollama' },
          cache = { max_entries = 0 },
        })
        assert.equals(outcome == 'applied', ok)
        if not ok then
          assert.is_true(tostring(err):find('hover.delay', 1, true) ~= nil)
        end
        assert.equals(0, during)
        flush()
        assert.equals(1, calls)
        if ok then
          assert.is_nil(value)
          config.setup(settings)
          assert.equals('result-2', await_request())
          assert.equals(2, #jobs)
        else
          assert.equals('result-1', value)
          assert.equals('result-1', await_request())
          assert.equals(1, #jobs)
        end
      end)
    end

    it('discards a scheduled ' .. service .. ' cache hit after reapplying settings', function()
      local settings = { translate_service = service, llm = { provider = 'ollama' } }
      config.setup(settings)
      assert.equals('result-1', await_request())
      local calls, value = 0, nil
      translate.translate('fixture input', 'ja', nil, function(result)
        calls, value = calls + 1, result
      end)
      config.setup(settings)
      flush()
      assert.equals(1, calls)
      assert.is_nil(value)
      assert.equals('result-1', await_request())
      assert.equals(1, #jobs)
    end)
  end

  it('blocks service overrides while the active destination is invalid', function()
    vim.notify = function() end
    config.setup({
      translate_service = 'llm',
      llm = { provider = 'invalid-provider', api_key = 'fixture-key' },
      cache = { enabled = false },
    })
    assert.is_nil(await_request('google'))
    assert.is_nil(await_request('llm'))
    assert.equals(0, #jobs)
  end)

  it('separates per-call services and reuses matching entries', function()
    assert.equals('result-1', await_request('google'))
    assert.equals('result-2', await_request('llm'))
    assert.equals('result-1', await_request('google'))
    assert.equals('result-2', await_request('llm'))
    assert.equals(2, #jobs)
  end)

  for _, change in ipairs({
    { 'provider', 'openai' },
    { 'model', 'fixture-b' },
    { 'endpoint', 'http://localhost:11435/api/chat' },
    { 'system_prompt', 'Use formal language.' },
  }) do
    it('isolates changes to ' .. change[1] .. ' and reuses restored settings', function()
      local initial = vim.deepcopy(config.config)
      assert.equals('result-1', await_request())
      local updated = vim.deepcopy(initial)
      updated.llm[change[1]] = change[2]
      config.setup(updated)
      assert.equals('result-2', await_request())
      config.setup(initial)
      assert.equals('result-1', await_request())
      assert.equals(2, #jobs)
    end)
  end

  it('separates configured services after setup', function()
    config.setup({ translate_service = 'google' })
    assert.equals('result-1', await_request())
    config.setup({ translate_service = 'llm', llm = { provider = 'ollama' } })
    assert.equals('result-2', await_request())
  end)

  it('keeps a late response in its original namespace', function()
    local old_result
    translate.translate('fixture input', 'ja', nil, function(value)
      old_result = value
    end)
    jobs[1].deferred = true
    config.config.llm.model = 'fixture-b'
    assert.equals('result-2', await_request())
    jobs[1]:finish()
    assert.is_true(vim.wait(1000, function()
      return old_result ~= nil
    end))
    assert.equals('result-2', await_request())
    assert.equals(2, #jobs)
  end)

  it('matches normalized languages, defaults, and irrelevant settings', function()
    assert.equals('result-1', await_request(nil, 'JA', 'EN'))
    assert.equals('result-1', await_request(nil, 'ja', 'en'))
    assert.equals('result-2', await_request())
    config.config.llm.endpoint = 'http://localhost:11434/api/chat'
    config.config.llm.system_prompt =
      'You are a translation engine. Return only the translated text. Do not add explanations.'
    config.config.llm.timeout = 30
    config.config.llm.api_key = 'another-fixture-key'
    assert.equals('result-2', await_request(nil, 'ja', 'auto'))
    assert.equals(2, #jobs)
  end)
end)
