describe('translation work across setup', function()
  local plugin, commands, hover, bufnr, other, original_job, jobs, attempts

  local function ollama(immersive)
    return {
      translate_service = 'llm',
      llm = { provider = 'ollama', model = 'fixture' },
      hover = { enabled = false },
      immersive = { enabled = immersive },
      cache = { enabled = false },
    }
  end

  local function buffer(first)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = 'lua'
    vim.bo[buf].commentstring = '-- %s'
    local lines = { '-- ' .. (first or '日本語'), 'local x = 1', '-- second' }
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_win_set_cursor(0, { 1, 3 })
    return buf
  end

  local function marks(buf)
    local ns = vim.api.nvim_get_namespaces().comment_translate_immersive
    return #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
  end

  local function flush()
    local done = false
    vim.schedule(function()
      done = true
    end)
    assert.is_true(vim.wait(1000, function()
      return done
    end))
  end

  local function finish(index, result)
    local job = jobs[index]
    job.response = result or 'fresh'
    job.opts.on_exit(job, 0)
    flush()
  end

  before_each(function()
    for name in pairs(package.loaded) do
      if name:match('^comment%-translate') then
        package.loaded[name] = nil
      end
    end
    jobs, attempts = {}, {}
    original_job = package.loaded['plenary.job']
    package.loaded['plenary.job'] = {
      new = function(_, opts)
        local job = { opts = opts }
        function job:start()
          jobs[#jobs + 1] = self
        end
        function job:result()
          if opts.writer:find('translate.googleapis.com', 1, true) then
            return { vim.fn.json_encode({ { { self.response } } }) }
          end
          return { vim.fn.json_encode({ message = { content = self.response } }) }
        end
        return job
      end,
    }
    local translate = require('comment-translate.translate')
    local send = translate.translate
    translate.translate = function(text, ...)
      attempts[#attempts + 1] = text
      return send(text, ...)
    end
    plugin = require('comment-translate')
    commands = require('comment-translate.commands')
    hover = require('comment-translate.ui.hover')
    bufnr = buffer()
  end)

  after_each(function()
    require('comment-translate.autocmds').cleanup_all_timers()
    vim.api.nvim_del_augroup_by_name('CommentTranslateHover')
    vim.api.nvim_del_augroup_by_name('CommentTranslateImmersive')
    hover.close()
    for _, buf in ipairs({ bufnr, other }) do
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    other = nil
    package.loaded['plenary.job'] = original_job
  end)

  describe('translation destinations', function()
    local original_key, original_notify, original_loader

    before_each(function()
      original_key, original_notify = vim.env.OPENAI_API_KEY, vim.notify
      original_loader = package.preload['plenary.job']
      vim.env.OPENAI_API_KEY = 'fixture-key'
      vim.notify = function() end
    end)

    after_each(function()
      vim.env.OPENAI_API_KEY, vim.notify = original_key, original_notify
      package.preload['plenary.job'] = original_loader
    end)

    local function expect_llm(index, endpoint)
      assert.equals(index, #attempts)
      assert.equals(index, #jobs)
      assert.is_true(attempts[index] == '日本語')
      local writer = jobs[index].opts.writer
      assert.is_true(writer:find(endpoint, 1, true) ~= nil)
      local body = vim.json.decode(vim.json.decode(writer:match('data%-raw = ([^\n]+)')))
      local prompt =
        'Translate the following text from auto to ja. Return only translated text.\n\n日本語'
      assert.is_true(body.messages[2].content == prompt)
    end

    for _, service in ipairs({ 'google', 'ollama' }) do
      it('stops ' .. service .. ' if loading plenary.job disables translation', function()
        local settings = service == 'ollama' and ollama(false) or { cache = { enabled = false } }
        plugin.setup(settings)
        local fake = package.loaded['plenary.job']
        package.loaded['plenary.job'] = nil
        package.preload['plenary.job'] = function()
          vim.api.nvim_exec_autocmds('User', { pattern = 'LoadTranslationJob' })
          return fake
        end
        local disabled = false
        vim.api.nvim_create_autocmd('User', {
          pattern = 'LoadTranslationJob',
          once = true,
          callback = function()
            plugin.setup({ translate_service = 'unsupported', cache = { enabled = false } })
            disabled = true
          end,
        })
        vim.cmd.CommentTranslateHover()
        flush()
        assert.is_true(disabled)
        assert.equals(1, #attempts)
        assert.is_true(attempts[1] == '日本語')
        assert.equals(0, #jobs)
        vim.cmd.CommentTranslateHover()
        assert.equals(1, #attempts)
        assert.equals(0, #jobs)
      end)
    end

    it('does not start a job if its constructor replaces the configuration', function()
      plugin.setup(ollama(false))
      local fake = package.loaded['plenary.job']
      local new = fake.new
      function fake:new(opts)
        local job = new(self, opts)
        plugin.setup({ cache = { enabled = false } })
        return job
      end
      vim.cmd.CommentTranslateHover()
      flush()
      assert.equals(1, #attempts)
      assert.is_true(attempts[1] == '日本語')
      assert.equals(0, #jobs)
    end)

    local function on_entry_during_notice(level, callback)
      other = buffer()
      vim.api.nvim_set_current_buf(bufnr)
      vim.api.nvim_create_autocmd('BufEnter', {
        buffer = other,
        once = true,
        callback = callback,
      })
      vim.notify = function(_, severity)
        if severity == level then
          vim.api.nvim_set_current_buf(other)
        end
      end
    end

    it('sends a deferred batch only to the provider selected during a warning', function()
      on_entry_during_notice(vim.log.levels.WARN, function()
        local settings = ollama(true)
        settings.target_language = 'ja'
        plugin.setup(settings)
      end)
      plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
      flush()
      expect_llm(1, 'http://localhost:11434/api/chat')
    end)

    it('waits for the last setup when a warning defers work into another window change', function()
      local src = vim.api.nvim_get_current_win()
      plugin.setup(ollama(false))
      hover.show('popup')
      vim.api.nvim_set_current_win(hover.winid())
      vim.api.nvim_set_current_win(src)
      vim.api.nvim_set_current_win(hover.winid())
      vim.notify = flush
      plugin.setup({ hover = { enabled = false }, cache = { enabled = false, max_entries = 0 } })
      vim.api.nvim_create_autocmd('WinEnter', {
        buffer = bufnr,
        once = true,
        callback = function()
          plugin.setup({ immersive = { enabled = true }, cache = { enabled = false } })
          flush()
        end,
      })
      vim.api.nvim_create_autocmd('BufEnter', {
        buffer = bufnr,
        once = true,
        callback = function()
          local settings = ollama(true)
          settings.target_language = 'ja'
          plugin.setup(settings)
        end,
      })
      vim.api.nvim_set_current_win(src)
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
      assert.is_true(vim.wait(1000, function()
        return #jobs > 0
      end))
      expect_llm(1, 'http://localhost:11434/api/chat')
    end)

    for _, event in ipairs({ 'BufEnter', 'BufWritePost' }) do
      it('resumes the ' .. event .. ' update when a warning handler raises an error', function()
        vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, { '-- 日本語' })
        local settings = ollama(true)
        settings.target_language = 'ja'
        plugin.setup(settings)
        expect_llm(1, 'http://localhost:11434/api/chat')
        finish(1)
        assert.equals(1, marks(bufnr))
        expect_llm(2, 'http://localhost:11434/api/chat')
        vim.notify = function(_, level)
          if level == vim.log.levels.WARN then
            if event == 'BufEnter' then
              other = vim.api.nvim_create_buf(false, true)
              vim.api.nvim_set_current_buf(other)
              vim.api.nvim_set_current_buf(bufnr)
            else
              vim.api.nvim_exec_autocmds(event, { buffer = bufnr })
            end
            plugin.setup({ hover = { delay = 'invalid' } })
          end
        end
        assert.has_error(function()
          plugin.setup({ cache = { enabled = false, max_entries = 0 } })
        end)
        expect_llm(2, 'http://localhost:11434/api/chat')
        finish(2)
        expect_llm(3, 'http://localhost:11434/api/chat')
        finish(3)
        expect_llm(4, 'http://localhost:11434/api/chat')
        finish(4)
        assert.equals(2, marks(bufnr))
      end)
    end

    it('stops the previous batch before a validation warning can resume it', function()
      local settings = ollama(true)
      settings.target_language = 'ja'
      plugin.setup(settings)
      expect_llm(1, 'http://localhost:11434/api/chat')
      local warned = false
      vim.notify = function(_, level)
        if level == vim.log.levels.WARN then
          warned = true
          finish(1)
        end
      end
      plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      assert.is_true(warned)
      flush()
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
      assert.equals(0, marks(bufnr))
    end)

    it('blocks a pending automatic hover during a validation warning', function()
      local settings = ollama(false)
      settings.hover = { delay = 1 }
      plugin.setup(settings)
      vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
      vim.notify = function(_, level)
        if level == vim.log.levels.WARN then
          vim.wait(50, function()
            return #attempts > 0
          end)
        end
      end
      plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      flush()
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
    end)

    it('honors an immersive stop during a rejected setup', function()
      local settings = ollama(true)
      settings.target_language = 'ja'
      plugin.setup(settings)
      expect_llm(1, 'http://localhost:11434/api/chat')
      vim.notify = function(_, level)
        if level == vim.log.levels.WARN then
          vim.cmd.CommentTranslateToggle()
          finish(1)
          plugin.setup({ hover = { delay = 'invalid' } })
        end
      end
      assert.has_error(function()
        plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      end)
      flush()
      assert.is_false(commands.is_immersive_globally_enabled())
      assert.equals(0, marks(bufnr))
      expect_llm(1, 'http://localhost:11434/api/chat')
    end)

    for _, phase in ipairs({ 'before dispatch', 'before display', 'unchanged' }) do
      it('checks the automatic hover source after a rejected setup (' .. phase .. ')', function()
        local settings = ollama(false)
        settings.hover = { delay = 1 }
        settings.target_language = 'ja'
        plugin.setup(settings)
        if phase == 'before dispatch' then
          vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { 'local x = 1' })
        end
        vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
        if phase ~= 'before dispatch' then
          assert.is_true(vim.wait(1000, function()
            return #jobs > 0
          end))
          expect_llm(1, 'http://localhost:11434/api/chat')
        end
        vim.notify = function(_, level)
          if level == vim.log.levels.WARN then
            if phase == 'before dispatch' then
              vim.wait(50, function()
                return #attempts > 0
              end)
              vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { '-- 日本語' })
            else
              finish(1)
              if phase == 'before display' then
                vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { 'local x = 1' })
              end
            end
            plugin.setup({ hover = { delay = 'invalid' } })
          end
        end
        assert.has_error(function()
          plugin.setup({ cache = { enabled = false, max_entries = 0 } })
        end)
        if phase == 'before display' then
          vim.cmd.CommentTranslateHover()
        end
        flush()
        if phase == 'before dispatch' then
          assert.equals(0, #attempts)
          assert.equals(0, #jobs)
        else
          expect_llm(1, 'http://localhost:11434/api/chat')
          assert.equals(phase == 'unchanged', hover.winid() ~= nil)
        end
      end)
    end

    it('keeps translation stopped when a warning triggers an invalid setup', function()
      on_entry_during_notice(vim.log.levels.WARN, function()
        local settings = ollama(true)
        settings.llm.provider = 'olama'
        plugin.setup(settings)
      end)
      plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      assert.equals(other, vim.api.nvim_get_current_buf())
      vim.cmd.CommentTranslateHover()
      flush()
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
    end)

    it('respects a toggle after recovery during a destination error', function()
      on_entry_during_notice(vim.log.levels.ERROR, function()
        plugin.setup(ollama(true))
        vim.cmd.CommentTranslateToggle()
      end)
      plugin.setup({ translate_service = 'llmm', cache = { enabled = false } })
      assert.equals(other, vim.api.nvim_get_current_buf())
      flush()
      assert.is_false(commands.is_immersive_globally_enabled())
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
    end)

    for name, rejected_setup in pairs({
      ['a keymap is empty'] = function()
        plugin.setup({ keymaps = { replace = '' } })
      end,
      ['option validation throws'] = function()
        plugin.setup({ hover = { delay = 'invalid' } })
      end,
      ['a warning handler raises a validation error'] = function()
        vim.notify = function(_, level)
          if level == vim.log.levels.WARN then
            plugin.setup({ hover = { delay = 'invalid' } })
          end
        end
        plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      end,
    }) do
      it('keeps inline translations and the original provider when ' .. name, function()
        vim.api.nvim_buf_set_lines(bufnr, 1, -1, false, {})
        local settings = ollama(true)
        settings.target_language = 'ja'
        plugin.setup(settings)
        expect_llm(1, 'http://localhost:11434/api/chat')
        finish(1)
        assert.equals(1, marks(bufnr))
        assert.has_error(rejected_setup)
        assert.equals(1, marks(bufnr))
        vim.cmd.CommentTranslateUpdate()
        expect_llm(2, 'http://localhost:11434/api/chat')
      end)
    end

    it('keeps a pending manual hover when option validation throws', function()
      local settings = ollama(false)
      settings.target_language = 'ja'
      plugin.setup(settings)
      vim.cmd.CommentTranslateHover()
      expect_llm(1, 'http://localhost:11434/api/chat')
      assert.has_error(function()
        plugin.setup({ hover = { delay = 'invalid' } })
      end)
      finish(1)
      assert.is_not_nil(hover.winid())
    end)

    it('keeps a pending hover and skips new mappings when a keymap is invalid', function()
      local settings = ollama(false)
      settings.target_language = 'ja'
      plugin.setup(settings)
      vim.cmd.CommentTranslateHover()
      expect_llm(1, 'http://localhost:11434/api/chat')
      assert.has_error(function()
        plugin.setup({ keymaps = { hover = '<F11>', hover_manual = true } })
      end)
      assert.has_error(function()
        plugin.setup({ keymaps = { hover = '<F11>', replace = '' } })
      end)
      finish(1)
      assert.is_not_nil(hover.winid())
      assert.equals('', vim.fn.maparg('<F11>', 'n'))
    end)

    for name, mode in pairs({
      ['resumes manual hover after a rejected setup'] = 'manual',
      ['resumes the batch after a rejected setup'] = 'immersive',
      ['discards a deferred hover if another setup succeeds'] = 'retry',
    }) do
      it(name, function()
        vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, { '-- 日本語' })
        local settings = ollama(mode == 'immersive')
        settings.target_language = 'ja'
        plugin.setup(settings)
        if mode ~= 'immersive' then
          vim.cmd.CommentTranslateHover()
        end
        expect_llm(1, 'http://localhost:11434/api/chat')
        vim.notify = function(_, level)
          if level == vim.log.levels.WARN then
            finish(1)
            plugin.setup({ hover = { delay = 'invalid' } })
          end
        end
        assert.has_error(function()
          plugin.setup({ cache = { enabled = false, max_entries = 0 } })
        end)
        if mode == 'retry' then
          vim.notify = flush
          plugin.setup({ cache = { enabled = false, max_entries = 0 } })
        end
        flush()
        if mode == 'retry' then
          assert.is_nil(hover.winid())
          expect_llm(1, 'http://localhost:11434/api/chat')
        elseif mode == 'manual' then
          assert.is_not_nil(hover.winid())
          expect_llm(1, 'http://localhost:11434/api/chat')
        else
          assert.equals(1, marks(bufnr))
          expect_llm(2, 'http://localhost:11434/api/chat')
        end
      end)
    end

    it('keeps Google available with an unused unsupported provider', function()
      plugin.setup({ llm = { provider = 'olama' }, cache = { enabled = false } })
      vim.cmd.CommentTranslateHover()
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
      assert.is_true(attempts[1] == '日本語')
      local writer = jobs[1].opts.writer
      assert.is_true(writer:find('https://translate.googleapis.com/', 1, true) ~= nil)
      assert.is_true(writer:match('data%-urlencode = "q=(.-)"') == '日本語')
    end)

    for name, options in pairs({
      ['non-string service'] = { translate_service = false },
      ['non-string provider'] = { translate_service = 'llm', llm = { provider = false } },
      ['invalid service and delay'] = { translate_service = 'llmm', hover = { delay = 'invalid' } },
      ['invalid service and empty keymap'] = {
        translate_service = 'llmm',
        keymaps = { replace = '' },
      },
      ['invalid provider and empty keymap'] = {
        translate_service = 'llm',
        llm = { provider = 'olama' },
        keymaps = { replace = '' },
      },
    }) do
      it('does not reuse the previous destination for ' .. name, function()
        plugin.setup(ollama(false))
        options.cache = { enabled = false }
        plugin.setup(options)
        vim.cmd.CommentTranslateHover()
        assert.equals(0, #attempts)
        assert.equals(0, #jobs)
      end)
    end

    for name, options in pairs({
      ['the configuration error'] = { translate_service = 'llmm' },
      ['a validation warning'] = { cache = { max_entries = 0 } },
    }) do
      it('discards a queued cache hit before reporting ' .. name, function()
        plugin.setup({})
        vim.cmd.CommentTranslateHover()
        finish(1)
        hover.close()
        vim.cmd.CommentTranslateHover()
        vim.notify = flush
        plugin.setup(options)
        flush()
        assert.is_nil(hover.winid())
        assert.equals(1, #jobs)
      end)
    end

    it('discards the selection when leaving Visual mode changes the destination', function()
      plugin.setup(ollama(false))
      vim.cmd('normal! viw')
      vim.api.nvim_create_autocmd('ModeChanged', {
        pattern = 'v:n',
        once = true,
        callback = function()
          plugin.setup({ translate_service = 'llmm', cache = { enabled = false } })
        end,
      })
      commands.replace_selection()
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
    end)

    it('does not replace a selection with a result received during a warning', function()
      local settings = ollama(false)
      settings.target_language = 'ja'
      plugin.setup(settings)
      vim.cmd('normal! viw')
      commands.replace_selection()
      expect_llm(1, 'http://localhost:11434/api/chat')
      local tick = vim.b.changedtick
      vim.notify = function(_, level)
        if level == vim.log.levels.WARN then
          finish(1)
        end
      end
      plugin.setup({ cache = { enabled = false, max_entries = 0 } })
      flush()
      assert.equals(tick, vim.b.changedtick)
    end)

    for _, case in ipairs({
      {
        field = 'translate_service',
        invalid = { translate_service = 'llmm' },
        endpoint = 'https://api.openai.com/v1/chat/completions',
      },
      {
        field = 'llm.provider',
        invalid = { translate_service = 'llm', llm = { provider = 'olama' } },
        recovery = { provider = 'ollama', model = 'fixture' },
        endpoint = 'http://localhost:11434/api/chat',
      },
    }) do
      local function invalid()
        return vim.tbl_extend('force', case.invalid, {
          hover = { delay = 1 },
          immersive = { enabled = true },
          cache = { enabled = false },
        })
      end

      it('blocks automatic and manual requests with an unsupported ' .. case.field, function()
        plugin.setup(invalid())
        for _, event in ipairs({ 'CursorHold', 'CursorHoldI' }) do
          vim.api.nvim_exec_autocmds(event, { buffer = bufnr })
          vim.wait(50, function()
            return #attempts > 0
          end)
        end
        vim.cmd.CommentTranslateHover()
        commands.hover_translate_on_demand()
        vim.cmd('normal! viw')
        commands.replace_selection()
        vim.cmd('normal! \27')
        vim.cmd.CommentTranslateUpdate()
        vim.cmd.CommentTranslateToggle()
        vim.cmd.CommentTranslateToggle()
        other = buffer()
        vim.api.nvim_exec_autocmds('BufWritePost', { buffer = other })
        flush()
        assert.equals(0, #attempts)
        assert.equals(0, #jobs)
      end)

      it(
        'cancels pending work on invalid ' .. case.field .. ' and resumes on valid setup',
        function()
          plugin.setup({
            immersive = { enabled = true },
            hover = { delay = 1 },
            cache = { enabled = false },
          })
          assert.equals(1, #attempts)
          assert.equals(1, #jobs)
          assert.is_true(attempts[1] == '日本語')
          assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
          vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
          vim.notify = function()
            vim.wait(50, function()
              return #attempts > 1
            end)
          end
          local options = invalid()
          options.hover.unknown = true
          plugin.setup(options)
          finish(1)
          assert.equals(1, #attempts)
          assert.equals(1, #jobs)
          assert.equals(0, marks(bufnr))

          plugin.setup({
            translate_service = 'llm',
            llm = case.recovery,
            target_language = 'ja',
            immersive = { enabled = true },
            cache = { enabled = false },
          })
          expect_llm(2, case.endpoint)
        end
      )
    end
  end)

  for _, service in ipairs({ 'google', 'ollama' }) do
    it('keeps a late ' .. service .. ' response out of the new cache', function()
      local settings = service == 'ollama' and ollama(false) or {}
      settings.cache = { enabled = true }
      plugin.setup(settings)
      commands.hover_translate()
      plugin.setup(settings)
      commands.hover_translate()
      finish(2)
      finish(1, 'old')
      hover.close()
      commands.hover_translate()
      flush()
      assert.equals(2, #jobs)
      assert.is_true(vim.api.nvim_buf_get_lines(hover.bufnr(), 0, -1, false)[1] == 'fresh')
    end)

    it('stops the old batch when comments are disabled with ' .. service, function()
      plugin.setup(ollama(true))
      assert.equals(1, #jobs)
      assert.is_true(attempts[1] == '日本語')
      assert.is_true(jobs[1].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
      local settings = service == 'ollama' and ollama(true)
        or { immersive = { enabled = false }, hover = { enabled = false, auto = false } }
      settings.targets = { comment = false, string = false }
      plugin.setup(settings)
      finish(1)
      assert.equals(1, #jobs)
      assert.equals(1, #attempts)
      assert.equals(0, marks(bufnr))
      assert.equals(settings.immersive.enabled, commands.is_immersive_globally_enabled())
      assert.equals(settings.immersive.enabled, commands.is_immersive_enabled(bufnr))
    end)
  end

  it('refreshes only the current buffer and starts a new batch on re-entry', function()
    plugin.setup(ollama(true))
    finish(1)
    assert.equals(1, marks(bufnr))
    other = buffer()
    assert.equals(3, #jobs)
    plugin.setup({ immersive = { enabled = true }, cache = { enabled = false } })
    assert.equals(4, #jobs)
    assert.equals(0, marks(bufnr))
    assert.is_false(commands.is_immersive_enabled(bufnr))
    finish(2)
    finish(3)
    assert.equals(0, marks(bufnr))
    assert.equals(0, marks(other))
    assert.equals(4, #jobs)
    finish(4)
    finish(5)
    assert.equals(2, marks(other))
    vim.api.nvim_set_current_buf(bufnr)
    assert.is_true(commands.is_immersive_enabled(bufnr))
    assert.equals(6, #jobs)
    for i, expected in ipairs({ '日本語', 'second', '日本語' }) do
      local writer = jobs[i + 3].opts.writer
      assert.is_true(writer:find('https://translate.googleapis.com/', 1, true) ~= nil)
      assert.is_true(writer:match('data%-urlencode = "q=(.-)"') == expected)
    end
  end)

  it('disables all buffers without closing a focused hover', function()
    plugin.setup(ollama(true))
    other = buffer()
    assert.equals(2, #jobs)
    hover.show('popup')
    local win = hover.winid()
    vim.api.nvim_set_current_win(win)
    vim.bo.bufhidden = 'wipe'
    plugin.setup({})
    finish(1)
    finish(2)
    assert.equals(win, vim.api.nvim_get_current_win())
    assert.equals(hover.bufnr(), vim.api.nvim_win_get_buf(win))
    assert.is_false(commands.is_immersive_globally_enabled())
    assert.is_false(commands.is_immersive_enabled(bufnr))
    assert.is_false(commands.is_immersive_enabled(other))
    assert.equals(2, #jobs)
  end)

  it('leaves the window and shared result alone during setup', function()
    plugin.setup(ollama(false))
    vim.api.nvim_create_autocmd('FileType', {
      pattern = 'markdown',
      once = true,
      callback = function()
        plugin.setup({})
      end,
    })
    hover.show('```lua\n-- nested\n```')
    local win, buf = hover.winid(), hover.bufnr()
    vim.api.nvim_set_current_win(win)
    vim.cmd.vsplit()
    local split = vim.api.nvim_get_current_win()
    plugin.setup({
      immersive = { enabled = true },
      hover = { enabled = true, auto = true, delay = 1 },
    })
    vim.api.nvim_win_set_cursor(split, { 2, 4 })
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = buf })
    vim.wait(60, function()
      return #jobs > 0
    end)
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
    assert.equals(buf, vim.api.nvim_win_get_buf(win))
    assert.equals(buf, vim.api.nvim_win_get_buf(split))
    vim.cmd.CommentTranslateToggle()
    assert.is_false(commands.is_immersive_globally_enabled())
    assert.equals(0, #jobs)
    hover.close()
    assert.equals(split, vim.api.nvim_get_current_win())
    vim.cmd.CommentTranslateHover()
    assert.equals(1, #jobs)
    assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == 'nested')
    plugin.setup({})
    vim.api.nvim_win_close(split, false)
    vim.api.nvim_buf_delete(buf, {})
  end)

  for _, path in ipairs({ 'window', 'same buffer', 'silent focus', 'split and save' }) do
    it('uses the last setup on return from a hover (' .. path .. ')', function()
      local src = vim.api.nvim_get_current_win()
      local same = path == 'same buffer'
      if same then
        vim.cmd.vsplit()
      end
      plugin.setup(ollama(true))
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      local split = same and vim.api.nvim_get_current_win()
      if same then
        vim.api.nvim_set_current_buf(buf)
      end
      if path == 'silent focus' then
        vim.api.nvim_create_autocmd('User', {
          pattern = 'FocusHover',
          once = true,
          callback = function()
            vim.api.nvim_set_current_win(win)
          end,
        })
        vim.api.nvim_exec_autocmds('User', { pattern = 'FocusHover' })
      else
        vim.api.nvim_set_current_win(win)
      end
      flush()
      if path == 'split and save' then
        vim.cmd.vsplit()
        split = vim.api.nvim_get_current_win()
      end
      local switch_buf = path == 'silent focus' or path == 'split and save'
      vim.api.nvim_create_autocmd(switch_buf and 'BufEnter' or 'WinEnter', {
        buffer = bufnr,
        once = true,
        nested = true,
        callback = function()
          vim.api.nvim_exec_autocmds('BufWritePost', { buffer = bufnr })
          plugin.setup({ immersive = { enabled = true } })
        end,
      })
      vim.api.nvim_create_autocmd('BufEnter', {
        buffer = bufnr,
        once = true,
        callback = function()
          plugin.setup(ollama(true))
        end,
      })
      if switch_buf then
        vim.api.nvim_set_current_buf(bufnr)
      else
        vim.api.nvim_set_current_win(src)
      end
      flush()
      assert.equals(2, #jobs)
      assert.equals(2, #attempts)
      assert.is_true(attempts[2] == '日本語')
      assert.is_true(jobs[2].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
      plugin.setup({})
      if split then
        vim.api.nvim_win_close(split, false)
      end
      if path == 'silent focus' then
        vim.api.nvim_win_close(win, false)
      end
    end)
  end

  for _, action in ipairs({ 'explicit update', 'immediate switch' }) do
    it('skips only the entry from a hover BufLeave setup (' .. action .. ')', function()
      plugin.setup(ollama(false))
      local src = vim.api.nvim_get_current_win()
      hover.show('popup')
      vim.api.nvim_set_current_win(hover.winid())
      vim.api.nvim_create_autocmd('BufLeave', {
        buffer = hover.bufnr(),
        once = true,
        callback = function()
          plugin.setup({ immersive = { enabled = true } })
          flush()
        end,
      })
      vim.api.nvim_set_current_win(src)
      assert.is_true(commands.is_immersive_globally_enabled())
      assert.is_false(commands.is_immersive_enabled(bufnr))
      assert.equals(0, #jobs)
      local expected = '日本語'
      if action == 'explicit update' then
        vim.cmd.CommentTranslateUpdate()
      else
        expected = 'other document'
        other = buffer(expected)
        assert.is_false(commands.is_immersive_enabled(bufnr))
      end
      assert.is_true(commands.is_immersive_enabled(other or bufnr))
      assert.is_true(vim.wait(1000, function()
        return #jobs > 0
      end))
      assert.equals(1, #jobs)
      assert.equals(1, #attempts)
      assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == expected)
    end)
  end

  local function on_return(event, buf, callback)
    vim.api.nvim_create_autocmd(
      event,
      { buffer = buf, once = true, nested = true, callback = callback }
    )
  end

  it('skips the returning document when WinEnter visits an existing quickfix window', function()
    local src = vim.api.nvim_get_current_win()
    vim.cmd('copen 3')
    local quickfix = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(src)
    plugin.setup(ollama(false))
    hover.show('popup')
    vim.api.nvim_set_current_win(hover.winid())
    on_return('BufLeave', hover.bufnr(), function()
      plugin.setup({ immersive = { enabled = true }, hover = { enabled = false } })
    end)
    local visited = false
    on_return('WinEnter', bufnr, function()
      if not visited then
        vim.api.nvim_set_current_win(quickfix)
        visited = vim.api.nvim_get_current_win() == quickfix
        vim.api.nvim_set_current_win(src)
      end
    end)
    vim.api.nvim_set_current_win(src)
    flush()
    vim.api.nvim_win_close(quickfix, false)
    assert.is_true(visited)
    assert.equals(0, #jobs)
    assert.equals(0, #attempts)

    vim.cmd.CommentTranslateUpdate()
    assert.equals(1, #jobs)
    assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
  end)

  it('skips only the returning document when WinEnter previews in the same window', function()
    local src = vim.api.nvim_get_current_win()
    other = buffer('preview')
    vim.api.nvim_set_current_buf(bufnr)
    plugin.setup(ollama(false))
    hover.show('popup')
    vim.api.nvim_set_current_win(hover.winid())
    on_return('BufLeave', hover.bufnr(), function()
      plugin.setup({ immersive = { enabled = true }, hover = { enabled = false } })
    end)
    on_return('WinEnter', bufnr, function()
      vim.api.nvim_win_set_buf(src, other)
      vim.api.nvim_win_set_buf(src, bufnr)
    end)
    vim.api.nvim_set_current_win(src)
    flush()
    assert.equals(1, #attempts)
    assert.equals(1, #jobs)
    assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == 'preview')

    vim.cmd.CommentTranslateUpdate()
    assert.equals(2, #jobs)
    assert.is_true(jobs[2].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
  end)

  local function return_with_preview(same_buffer, event)
    local src = vim.api.nvim_get_current_win()
    vim.cmd.vsplit()
    local preview = vim.api.nvim_get_current_win()
    other = buffer('preview')
    if not same_buffer then
      vim.api.nvim_set_current_buf(bufnr)
    end
    local nested
    if event == 'nested' then
      vim.cmd.vsplit()
      nested = vim.api.nvim_get_current_win()
    end
    vim.api.nvim_set_current_win(src)
    plugin.setup(ollama(false))
    hover.show('popup')
    vim.api.nvim_set_current_win(hover.winid())
    local function show_preview()
      if vim.api.nvim_get_current_win() == src then
        vim.api.nvim_win_set_buf(preview, same_buffer and bufnr or other)
        if event == 'update' then
          vim.cmd.CommentTranslateUpdate()
        elseif event == 'save' then
          vim.api.nvim_exec_autocmds('BufWritePost', { buffer = bufnr })
        end
      end
    end
    on_return('BufLeave', hover.bufnr(), function()
      plugin.setup({ immersive = { enabled = true }, hover = { enabled = false } })
      if nested then
        on_return('BufLeave', bufnr, function()
          if vim.api.nvim_get_current_win() == preview then
            vim.api.nvim_win_set_buf(nested, other)
          end
        end)
      elseif event == 'BufEnter' then
        on_return(event, bufnr, show_preview)
      end
    end)
    if event and event ~= 'BufEnter' then
      on_return('WinEnter', bufnr, show_preview)
    end
    vim.api.nvim_set_current_win(src)
    flush()
    vim.api.nvim_win_close(preview, false)
    if nested then
      assert.equals(other, vim.api.nvim_win_get_buf(nested))
      vim.api.nvim_win_close(nested, false)
    end
  end

  for _, event in ipairs({ 'WinEnter', 'nested' }) do
    it('skips only the returning document during preview updates (' .. event .. ')', function()
      return_with_preview(false, event)
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
      assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == 'preview')
      assert.is_false(commands.is_immersive_enabled(bufnr))
    end)
  end

  for _, event in ipairs({ 'WinEnter', 'BufEnter', 'save' }) do
    it('does not submit the returning document through a ' .. event .. ' preview', function()
      return_with_preview(true, event)
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
    end)
  end

  it('skips the returning document without WinEnter notifications', function()
    local previous = vim.o.eventignore
    vim.o.eventignore = 'WinEnter'
    local ok, err = pcall(return_with_preview, false)
    vim.o.eventignore = previous
    assert.is_true(ok, err)
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
  end)

  it('keeps an explicit update that supersedes a preview of the same document', function()
    return_with_preview(true, 'update')
    assert.equals(1, #attempts)
    assert.equals(1, #jobs)
    assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
  end)

  local function prepare_scroll()
    local source = vim.api.nvim_get_current_win()
    local lines = vim.fn['repeat']({ '' }, 1000)
    lines[990] = '-- fixture'
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(source, { 990, 4 })
    vim.fn.winrestview({ topline = 990 - vim.api.nvim_win_get_height(source) + 3 })
    vim.cmd('redraw!')
    return source
  end

  local function scroll(keys)
    local source = vim.api.nvim_get_current_win()
    vim.cmd('normal! ' .. vim.api.nvim_replace_termcodes(keys, true, false, true))
    vim.cmd('redraw!')
    vim.api.nvim_exec_autocmds('WinScrolled', { pattern = tostring(source) })
    flush()
    vim.cmd('redraw!')
  end

  local function expect_request(index, expected)
    assert.is_true(vim.wait(1000, function()
      return #jobs == index
    end))
    assert.equals(index, #attempts)
    assert.is_true(attempts[index] == expected)
    local option = require('comment-translate.translate.curl_config').option
    local fields = {}
    for field in jobs[index].opts.writer:gmatch('data%-urlencode = [^\n]+') do
      table.insert(fields, field)
    end
    assert.is_true(vim.deep_equal(fields, { option('data-urlencode', 'q=' .. expected) }))
  end

  local function expect_no_resend(event, count)
    vim.api.nvim_exec_autocmds(event, { buffer = 0 })
    vim.wait(50, function()
      return #jobs > count
    end, 1)
    assert.equals(count, #attempts)
    assert.equals(count, #jobs)
  end

  for _, entry in ipairs({ 'CursorHold', 'CursorHoldI', 'CommentTranslateHover' }) do
    it('keeps an open ' .. entry .. ' beside its source across zz and zt', function()
      local auto = entry ~= 'CommentTranslateHover'
      plugin.setup({ hover = { enabled = auto, delay = 1 }, cache = { enabled = false } })
      local source = prepare_scroll()
      local result = entry == 'CursorHoldI' and 'a\nb\nc\nd' or 'ok'
      local function open(index)
        if auto and index == 1 then
          vim.api.nvim_exec_autocmds(entry, { buffer = bufnr })
        else
          vim.cmd.CommentTranslateHover()
        end
        expect_request(index, 'fixture')
        finish(index, result)
        vim.cmd('redraw!')
      end

      open(1)
      local float = hover.winid()
      local positions = {}
      for _, keys in ipairs({ 'zz', 'zt' }) do
        local before = vim.fn.screenpos(source, 990, 5).row
        scroll(keys)
        local row = vim.fn.screenpos(source, 990, 5).row
        assert.is_true(row > 0 and row < before)
        assert.equals(source, vim.api.nvim_get_current_win())
        assert.equals(float, hover.winid())
        positions[keys] = vim.api.nvim_win_get_position(float)
        assert.equals(row, positions[keys][1])
        if auto then
          expect_no_resend(entry, 1)
        end
      end

      scroll('<C-e>')
      assert.equals(0, vim.fn.screenpos(source, 990, 5).row)
      assert.is_false(vim.api.nvim_win_is_valid(float))
      assert.equals(source, vim.api.nvim_get_current_win())
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)

      vim.api.nvim_win_set_cursor(source, { 990, 4 })
      for index, keys in ipairs({ 'zz', 'zt' }) do
        hover.close()
        scroll(keys)
        open(index + 1)
        assert.same(positions[keys], vim.api.nvim_win_get_position(hover.winid()))
      end
    end)
  end

  it('moves the same popup on the next pause after folding without scrolling', function()
    plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
    local source = prepare_scroll()
    local view = vim.fn.winsaveview()
    vim.cmd('980,987fold')
    vim.cmd('normal! zR')
    vim.fn.winrestview(view)
    vim.cmd('redraw!')
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(1, 'fixture')
    finish(1)
    vim.cmd('redraw!')
    local float = hover.winid()
    local before = vim.fn.screenpos(source, 990, 5).row
    assert.equals(before, vim.api.nvim_win_get_position(float)[1])

    vim.cmd('normal! zM')
    vim.cmd('redraw!')
    local row = vim.fn.screenpos(source, 990, 5).row
    assert.is_true(row > 0 and row < before)
    assert.equals(view.topline, vim.fn.line('w0'))
    expect_no_resend('CursorHold', 1)
    vim.cmd('redraw!')
    assert.equals(source, vim.api.nvim_get_current_win())
    assert.equals(float, hover.winid())
    assert.equals(row, vim.api.nvim_win_get_position(float)[1])
  end)

  for _, entry in ipairs({ 'CommentTranslateHover', 'hover_translate_on_demand' }) do
    local function request_manual_hover()
      if entry == 'CommentTranslateHover' then
        vim.cmd.CommentTranslateHover()
      else
        commands.hover_translate_on_demand()
      end
    end

    it('does not resend the same target while ' .. entry .. ' refreshes it', function()
      plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
      prepare_scroll()
      vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
      expect_request(1, 'fixture')
      finish(1)
      request_manual_hover()
      expect_request(2, 'fixture')
      scroll('zz')
      expect_no_resend('CursorHold', 2)
      finish(2, 'manual')
      assert.is_true(vim.api.nvim_buf_get_lines(hover.bufnr(), 0, 1, false)[1] == 'manual')
      expect_no_resend('CursorHold', 2)
    end)

    it('displays the result of ' .. entry .. ' from inside the focused popup', function()
      plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
      local parent = vim.api.nvim_get_current_win()
      hover.show('```lua\n-- 日本語\n```')
      local popup = hover.winid()
      vim.api.nvim_set_current_win(popup)
      vim.api.nvim_win_set_cursor(popup, { 2, 3 })
      expect_no_resend('CursorHold', 0)

      request_manual_hover()
      expect_request(1, '日本語')
      finish(1, 'nested')
      assert.is_not_nil(hover.winid())
      assert.is_true(vim.api.nvim_buf_get_lines(hover.bufnr(), 0, 1, false)[1] == 'nested')
      assert.equals(parent, vim.api.nvim_get_current_win())
      assert.is_false(vim.api.nvim_win_is_valid(popup))
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)

      vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
      expect_request(2, '日本語')
      finish(2, 'parent')
      expect_no_resend('CursorHold', 2)
    end)
  end

  for _, cached in ipairs({ false, true }) do
    it('displays and repositions a target containing NUL, cache=' .. tostring(cached), function()
      plugin.setup({ hover = { delay = 1 }, cache = { enabled = cached } })
      local text = 'left' .. string.char(0) .. 'right'
      vim.bo[bufnr].filetype = 'gitconfig'
      vim.bo[bufnr].commentstring = '# %s'
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { '# ' .. text })
      vim.api.nvim_win_set_cursor(0, { 1, 2 })
      vim.cmd.CommentTranslateHover()
      expect_request(1, text)
      finish(1)
      vim.cmd('redraw!')
      local popup = hover.winid()
      assert.is_not_nil(popup)
      local before = vim.api.nvim_win_get_position(popup)[2]
      local numbered = vim.wo.number
      vim.wo.number = not numbered
      vim.cmd('redraw!')
      expect_no_resend('CursorHold', 1)
      vim.cmd('redraw!')
      local after = vim.api.nvim_win_get_position(popup)[2]
      vim.wo.number = numbered
      assert.equals(popup, hover.winid())
      assert.are_not.equal(before, after)
    end)
  end

  it('keeps a pending hover when a save sets the same filetype and refreshes comments', function()
    vim.api.nvim_create_autocmd('BufWritePost', {
      buffer = bufnr,
      once = true,
      callback = function()
        vim.bo[bufnr].filetype = 'lua'
      end,
    })
    plugin.setup({ cache = { enabled = false }, immersive = { enabled = true } })
    expect_request(1, '日本語')
    vim.cmd.CommentTranslateHover()
    expect_request(2, '日本語')
    vim.api.nvim_exec_autocmds('BufWritePost', { buffer = bufnr })
    expect_request(3, '日本語')
    finish(2, 'manual')
    assert.is_not_nil(hover.winid())
    finish(3)
    expect_request(4, 'second')
    finish(4)
    assert.equals(2, marks(bufnr))
  end)

  for _, event in ipairs({ 'BufLeave', 'BufUnload', 'BufWipeout' }) do
    it('discards a popup translation if ' .. event .. ' changes its filetype', function()
      plugin.setup({ cache = { enabled = false } })
      hover.show('```lua\n-- 日本語\n```')
      local popup = hover.bufnr()
      vim.api.nvim_set_current_win(hover.winid())
      vim.api.nvim_win_set_cursor(0, { 2, 3 })
      vim.cmd.CommentTranslateHover()
      expect_request(1, '日本語')
      local changed = false
      on_return(event, popup, function()
        vim.bo[popup].filetype = 'c'
        changed = true
      end)
      finish(1, 'nested')
      assert.is_true(changed)
      assert.is_false(vim.api.nvim_buf_is_loaded(popup))
      assert.is_nil(hover.winid())
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
    end)
  end

  it('checks the original popup if its buffer survives in a split', function()
    plugin.setup({ cache = { enabled = false } })
    hover.show('```lua\n-- 日本語\n```')
    other = hover.bufnr()
    vim.api.nvim_set_current_win(hover.winid())
    vim.cmd.vsplit()
    local split = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(hover.winid())
    vim.api.nvim_win_set_cursor(0, { 2, 3 })
    vim.cmd.CommentTranslateHover()
    expect_request(1, '日本語')
    vim.api.nvim_create_autocmd('WinNew', {
      once = true,
      callback = function()
        vim.bo[other].filetype = 'c'
      end,
    })
    finish(1, 'nested')
    assert.equals('c', vim.bo[other].filetype)
    assert.equals(other, vim.api.nvim_win_get_buf(split))
    local displayed = hover.winid()
    vim.api.nvim_win_close(split, false)
    assert.is_nil(displayed)
    assert.equals(1, #attempts)
    assert.equals(1, #jobs)
  end)

  it('keeps a popup translation when WinNew changes the returning document filetype', function()
    plugin.setup({ cache = { enabled = false } })
    hover.show('```lua\n-- 日本語\n```')
    vim.api.nvim_set_current_win(hover.winid())
    vim.api.nvim_win_set_cursor(0, { 2, 3 })
    vim.cmd.CommentTranslateHover()
    expect_request(1, '日本語')
    vim.api.nvim_create_autocmd('WinNew', {
      once = true,
      callback = function()
        vim.bo[bufnr].filetype = 'c'
      end,
    })
    finish(1, 'nested')
    assert.equals('c', vim.bo[bufnr].filetype)
    assert.is_not_nil(hover.winid())
    assert.is_true(vim.api.nvim_buf_get_lines(hover.bufnr(), 0, 1, false)[1] == 'nested')
  end)

  it('allows automatic hover at the same position after changing languages', function()
    plugin.setup({ target_language = 'ja', hover = { delay = 1 }, cache = { enabled = false } })
    vim.cmd.CommentTranslateHover()
    expect_request(1, '日本語')
    finish(1)
    plugin.setup({ target_language = 'fr', hover = { delay = 1 }, cache = { enabled = false } })
    assert.is_not_nil(hover.winid())
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(2, '日本語')
    assert.is_true(jobs[2].opts.writer:find('&tl=fr&', 1, true) ~= nil)
  end)

  it('uses the new language when WinClosed reconfigures a hover during refresh', function()
    plugin.setup({ target_language = 'ja', hover = { delay = 1 }, cache = { enabled = false } })
    vim.cmd.CommentTranslateHover()
    expect_request(1, '日本語')
    finish(1)
    vim.api.nvim_create_autocmd('WinClosed', {
      pattern = tostring(hover.winid()),
      once = true,
      callback = function()
        plugin.setup({ target_language = 'fr', hover = { delay = 1 }, cache = { enabled = false } })
      end,
    })
    vim.cmd.CommentTranslateHover()
    expect_request(2, '日本語')
    assert.is_true(jobs[2].opts.writer:find('&tl=ja&', 1, true) ~= nil)
    finish(2)
    assert.is_nil(hover.winid())

    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(3, '日本語')
    assert.is_true(jobs[3].opts.writer:find('&tl=fr&', 1, true) ~= nil)
    finish(3, 'updated')
    assert.is_true(vim.api.nvim_buf_get_lines(hover.bufnr(), 0, 1, false)[1] == 'updated')
    expect_no_resend('CursorHold', 3)
  end)

  it('does not reuse a refresh at a matching comment selected during BufWipeout', function()
    plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
    vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, { '-- 日本語' })
    commands.hover_translate_on_demand()
    expect_request(1, '日本語')
    finish(1)
    vim.api.nvim_create_autocmd('BufWipeout', {
      buffer = hover.bufnr(),
      once = true,
      callback = function()
        vim.api.nvim_win_set_cursor(0, { 3, 3 })
      end,
    })
    commands.hover_translate_on_demand()
    expect_request(2, '日本語')
    finish(2)
    assert.same({ 3, 3 }, vim.api.nvim_win_get_cursor(0))
    assert.is_nil(hover.winid())
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(3, '日本語')
    finish(3)
    expect_no_resend('CursorHold', 3)
  end)

  it('ignores a queued scroll after a new popup has opened', function()
    plugin.setup(ollama(false))
    local source = prepare_scroll()
    hover.show('first')
    vim.api.nvim_win_set_cursor(source, { 990, 5 })
    vim.api.nvim_exec_autocmds('WinScrolled', { pattern = tostring(source) })
    hover.show('second')
    local replacement = hover.winid()
    flush()
    assert.equals(replacement, hover.winid())
    assert.is_true(vim.api.nvim_win_is_valid(replacement))
  end)

  it('translates a different target at the same position after a filetype change', function()
    plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
    vim.bo[bufnr].filetype = 'python'
    vim.bo[bufnr].commentstring = '#%s'
    local line = '#include "fixture"'
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { line })
    vim.api.nvim_win_set_cursor(0, { 1, 11 })
    vim.cmd.CommentTranslateHover()
    expect_request(1, 'include "fixture"')
    finish(1)
    vim.bo[bufnr].filetype = 'c'
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(2, 'fixture')
    finish(2, 'updated')
    assert.is_true(vim.api.nvim_buf_get_lines(hover.bufnr(), 0, 1, false)[1] == 'updated')
  end)

  it('allows a fresh hover after the source changes while a request is pending', function()
    plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(1, '日本語')
    vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { '-- changed' })
    vim.api.nvim_win_set_cursor(0, { 1, 3 })
    finish(1)
    assert.is_nil(hover.winid())
    vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
    expect_request(2, 'changed')
    finish(2)
    assert.is_not_nil(hover.winid())
    vim.cmd.CommentTranslateHover()
    expect_request(3, 'changed')
  end)

  for _, event in ipairs({ 'WinScrolled', 'BufWipeout' }) do
    it('only translates an edited popup on explicit request after ' .. event, function()
      plugin.setup({ hover = { delay = 1 }, cache = { enabled = false } })
      local source = prepare_scroll()
      vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
      expect_request(1, 'fixture')
      finish(1, '```lua\n-- nested\n```')
      local popup = hover.winid()
      other = hover.bufnr()
      vim.api.nvim_set_current_win(popup)
      vim.api.nvim_win_set_cursor(popup, { 2, 4 })
      vim.api.nvim_buf_set_lines(other, -1, -1, false, { '' })
      expect_no_resend('CursorHold', 1)

      if event == 'WinScrolled' then
        vim.api.nvim_win_call(source, function()
          scroll('zt')
          scroll('<C-e>')
        end)
        assert.equals(0, vim.fn.screenpos(source, 990, 5).row)
      else
        vim.api.nvim_buf_delete(vim.api.nvim_create_buf(false, true), {})
      end
      assert.equals(popup, vim.api.nvim_get_current_win())
      assert.equals(4, vim.api.nvim_buf_line_count(other))
      expect_no_resend('CursorHold', 1)
      expect_no_resend('CursorHoldI', 1)

      vim.cmd.CommentTranslateHover()
      expect_request(2, 'nested')
      finish(2)
      hover.close()
      assert.equals(other, vim.api.nvim_win_get_buf(popup))
      plugin.setup({
        hover = { delay = 1 },
        immersive = { enabled = true },
        cache = { enabled = false },
      })
      vim.cmd.CommentTranslateUpdate()
      expect_no_resend('CursorHold', 2)
    end)
  end

  for _, action in ipairs({ 'edited', 'repurposed' }) do
    it('leaves the popup alone after the user ' .. action .. ' it', function()
      plugin.setup(ollama(false))
      local source = prepare_scroll()
      hover.show('popup')
      local float = hover.winid()
      other = hover.bufnr()
      if action == 'repurposed' then
        other = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_win_set_buf(float, other)
      end
      vim.api.nvim_buf_set_lines(other, 0, -1, false, { 'edited' })
      vim.cmd('redraw!')
      local pos = vim.api.nvim_win_get_position(float)
      scroll('zt')
      assert.same(pos, vim.api.nvim_win_get_position(float))
      scroll('<C-e>')
      assert.equals(0, vim.fn.screenpos(source, 990, 5).row)
      assert.equals(other, vim.api.nvim_win_get_buf(float))
      assert.is_true(vim.api.nvim_buf_get_lines(other, 0, -1, false)[1] == 'edited')
      vim.api.nvim_win_close(float, false)
    end)
  end

  it('closes a FileType-formatted hover but preserves later edits', function()
    plugin.setup(ollama(false))
    local function show_formatted()
      vim.api.nvim_create_autocmd('FileType', {
        pattern = 'markdown',
        once = true,
        callback = function(args)
          vim.api.nvim_buf_set_lines(args.buf, -1, -1, false, { '' })
        end,
      })
      hover.show('popup')
      assert.equals(2, vim.api.nvim_buf_line_count(hover.bufnr()))
      return hover.winid(), hover.bufnr()
    end

    local float, buf = show_formatted()
    hover.close()
    assert.is_false(vim.api.nvim_win_is_valid(float))
    assert.is_false(vim.api.nvim_buf_is_valid(buf))

    float, other = show_formatted()
    vim.api.nvim_buf_set_lines(other, 0, 1, false, { 'edited' })
    hover.close()
    assert.is_true(vim.api.nvim_win_is_valid(float))
    assert.is_true(vim.api.nvim_buf_get_lines(other, 0, 1, false)[1] == 'edited')
    vim.api.nvim_win_close(float, false)
  end)

  it('keeps a result private while FileType formats it before opening the window', function()
    plugin.setup(ollama(false))
    vim.api.nvim_create_autocmd('FileType', {
      pattern = 'markdown',
      once = true,
      callback = function(args)
        vim.api.nvim_buf_set_lines(args.buf, -1, -1, false, { '' })
        plugin.setup({ immersive = { enabled = true } })
      end,
    })
    hover.show('```lua\n-- nested\n```')
    flush()
    assert.is_not_nil(hover.winid())
    other = hover.bufnr()
    local float = hover.winid()
    vim.api.nvim_set_current_win(float)
    vim.cmd.vsplit()
    local split = vim.api.nvim_get_current_win()
    vim.api.nvim_win_close(float, false)
    flush()
    plugin.setup({ immersive = { enabled = true } })
    vim.cmd.CommentTranslateUpdate()
    assert.equals(0, #jobs)
    vim.api.nvim_buf_set_lines(other, -2, -1, false, {})
    vim.cmd.CommentTranslateUpdate()
    flush()
    vim.api.nvim_win_close(split, false)
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
  end)

  local function share_result()
    plugin.setup(ollama(false))
    hover.show('-- result')
    other = hover.bufnr()
    vim.api.nvim_set_current_win(hover.winid())
    vim.cmd.vsplit()
    return vim.api.nvim_get_current_win()
  end

  it('discards an automatic hover fired inside WinEnter before the last setup', function()
    local src = vim.api.nvim_get_current_win()
    local split = share_result()
    hover.close()
    on_return('BufLeave', other, function()
      plugin.setup({ hover = { enabled = true, auto = true, delay = 1 } })
    end)
    on_return('WinEnter', bufnr, function()
      vim.api.nvim_exec_autocmds('CursorHold', { buffer = bufnr })
      vim.wait(50, function()
        return #jobs > 0
      end, 1)
    end)
    on_return('BufEnter', bufnr, function()
      plugin.setup(ollama(true))
    end)
    vim.api.nvim_set_current_win(src)
    vim.api.nvim_win_close(split, false)
    assert.is_true(vim.wait(1000, function()
      return jobs[#jobs]
        and jobs[#jobs].opts.writer:find('http://localhost:11434/api/chat', 1, true)
    end))
    assert.equals(1, #jobs)
    assert.equals(1, #attempts)
    assert.is_true(attempts[1] == '日本語')
  end)

  for _, close in ipairs({ 'plugin', 'external' }) do
    it('refreshes the edited split until undo (' .. close .. ')', function()
      local split = share_result()
      if close == 'external' then
        vim.api.nvim_set_current_win(hover.winid())
        vim.cmd.close()
        vim.api.nvim_set_current_win(split)
      else
        hover.close()
      end
      flush()
      vim.bo[other].buftype = ''
      vim.bo[other].filetype = 'lua'
      vim.cmd('let &l:undolevels = &l:undolevels')
      vim.api.nvim_buf_set_lines(other, 0, -1, false, { '-- edited' })
      plugin.setup({ immersive = { enabled = true }, cache = { enabled = false } })
      vim.cmd.CommentTranslateUpdate()
      vim.api.nvim_exec_autocmds('BufWritePost', { buffer = other })
      assert.equals(3, #jobs)
      for _, job in ipairs(jobs) do
        assert.is_true(job.opts.writer:match('data%-urlencode = "q=(.-)"') == 'edited')
      end
      finish(3)
      assert.equals(1, marks(other))
      vim.cmd('silent undo')
      assert.is_true(vim.api.nvim_get_current_line() == '-- result')
      vim.api.nvim_exec_autocmds('BufWritePost', { buffer = other })
      assert.equals(0, marks(other))
      vim.api.nvim_win_close(split, false)
      assert.equals(3, #attempts)
      assert.equals(3, #jobs)
    end)
  end

  for _, entry in ipairs({ 'hover_translate', 'hover_translate_on_demand' }) do
    it('ignores late ' .. entry .. ' results and allows a new manual hover', function()
      plugin.setup(ollama(false))
      commands[entry]()
      plugin.setup({ hover = { enabled = false } })
      finish(1)
      assert.is_nil(hover.winid())
      commands[entry]()
      finish(2)
      assert.is_true(vim.api.nvim_win_is_valid(hover.winid()))
      hover.close()
      commands[entry]()
      plugin.setup({})
      flush()
      assert.equals(2, #jobs)
      assert.is_nil(hover.winid())
    end)
  end

  it('rejects an explicit line range without translating the previous Visual selection', function()
    plugin.setup(ollama(false))
    local before = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    vim.cmd('normal! ggV\27')
    local ok, err = pcall(vim.cmd, '2CommentTranslateReplace')
    flush()
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
    assert.is_true(vim.deep_equal(before, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)))
    assert.is_false(ok)
    assert.matches('E481:', err)
  end)

  it('leaves the selection intact until a new replacement is requested', function()
    plugin.setup(ollama(false))
    vim.cmd('normal! viw')
    commands.replace_selection()
    plugin.setup({})
    finish(1)
    assert.is_true(vim.api.nvim_get_current_line() == '-- 日本語')
    vim.cmd.CommentTranslateReplace()
    finish(2)
    assert.is_true(vim.api.nvim_get_current_line() == '-- fresh')
  end)

  it('discards a queued cache hit on CommentTranslateSetup and reuses it on request', function()
    vim.cmd('runtime plugin/comment-translate.lua')
    plugin.setup({})
    commands.hover_translate()
    finish(1)
    hover.close()
    vim.cmd('normal! viw')
    commands.replace_selection()
    vim.cmd.CommentTranslateSetup()
    flush()
    assert.is_true(vim.api.nvim_get_current_line() == '-- 日本語')
    vim.cmd.CommentTranslateReplace()
    flush()
    assert.equals(1, #jobs)
    assert.is_true(vim.api.nvim_get_current_line() == '-- fresh')
  end)
end)
