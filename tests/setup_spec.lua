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

  local function buffer()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = 'lua'
    vim.bo[buf].commentstring = '-- %s'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '-- 日本語', 'local x = 1', '-- second' })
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
    vim.api.nvim_del_augroup_by_name('CommentTranslateHoverFocus')
    vim.api.nvim_del_augroup_by_name('CommentTranslateImmersive')
    hover.close()
    for _, buf in ipairs({ bufnr, other }) do
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    other = nil
    package.loaded['plenary.job'] = original_job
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

  it('disables all buffers before closing a focused hover', function()
    plugin.setup(ollama(true))
    other = buffer()
    assert.equals(2, #jobs)
    hover.show('popup')
    vim.api.nvim_set_current_win(hover.winid())
    plugin.setup({})
    assert.is_nil(hover.winid())
    finish(1)
    finish(2)
    vim.api.nvim_set_current_buf(bufnr)
    assert.is_false(commands.is_immersive_globally_enabled())
    assert.is_false(commands.is_immersive_enabled(bufnr))
    assert.is_false(commands.is_immersive_enabled(other))
    assert.equals(2, #jobs)
  end)

  local function return_from_hover()
    plugin.setup(ollama(false))
    hover.show('popup')
    vim.api.nvim_set_current_win(hover.winid())
    plugin.setup({ immersive = { enabled = true } })
    flush()
    assert.equals(bufnr, vim.api.nvim_get_current_buf())
    assert.is_true(commands.is_immersive_globally_enabled())
    assert.is_false(commands.is_immersive_enabled(bufnr))
  end

  it('does not start immersive translation in the buffer exposed by a closing hover', function()
    return_from_hover()
    vim.api.nvim_exec_autocmds('BufWritePost', { buffer = bufnr })
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
    other = buffer()
    assert.equals(1, #jobs)
    assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
  end)

  for _, order in ipairs({
    'close first',
    'restore focus first',
    'nested WinLeave',
    'WinEnter with vim.wait',
    'plugin first',
  }) do
    it('skips the return from a pending hover with ' .. order, function()
      plugin.setup(ollama(false))
      local source = vim.api.nvim_get_current_win()
      commands.hover_translate()
      finish(1)
      local win = hover.winid()
      vim.api.nvim_set_current_win(win)
      if order == 'nested WinLeave' then
        vim.api.nvim_create_autocmd('WinLeave', {
          buffer = hover.bufnr(),
          once = true,
          nested = true,
          callback = function()
            vim.cmd('enew')
            vim.bo.bufhidden = 'wipe'
          end,
        })
      elseif order == 'WinEnter with vim.wait' then
        vim.api.nvim_create_autocmd('WinEnter', {
          buffer = bufnr,
          once = true,
          callback = flush,
        })
      end
      local function close()
        if order ~= 'close first' and order ~= 'plugin first' then
          vim.api.nvim_set_current_win(source)
        end
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, false)
        end
      end
      if order ~= 'plugin first' then
        vim.schedule(close)
      end
      plugin.setup({ immersive = { enabled = true } })
      if order == 'plugin first' then
        vim.schedule(close)
      end
      flush()
      assert.equals(bufnr, vim.api.nvim_get_current_buf())
      assert.is_false(vim.api.nvim_win_is_valid(win))
      assert.is_false(commands.is_immersive_enabled(bufnr))
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
      assert.is_true(jobs[1].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
      other = buffer()
      assert.equals(2, #jobs)
      assert.is_true(jobs[2].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
    end)
  end

  for _, timing in ipairs({ 'after cleanup', 'immediately', 'with a prior BufLeave setup' }) do
    it('translates a normal window and a subsequent return ' .. timing, function()
      local target = vim.api.nvim_get_current_win()
      other = buffer()
      vim.api.nvim_buf_set_lines(other, 0, -1, false, { '-- another' })
      vim.cmd.vsplit()
      vim.api.nvim_set_current_buf(bufnr)
      local same_window = timing == 'with a prior BufLeave setup'
      if same_window then
        vim.api.nvim_create_autocmd('BufLeave', {
          buffer = other,
          once = true,
          callback = function()
            plugin.setup(ollama(true))
          end,
        })
      end
      plugin.setup(ollama(false))
      hover.show('popup')
      vim.api.nvim_set_current_win(hover.winid())
      plugin.setup({ immersive = { enabled = true } })
      vim.api.nvim_set_current_win(target)
      if timing == 'after cleanup' then
        flush()
      end
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
      assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == 'another')
      if same_window then
        vim.api.nvim_set_current_buf(bufnr)
      end
      vim.api.nvim_win_close(target, false)
      flush()
      assert.equals(same_window and 3 or 2, #jobs)
      assert.is_true(attempts[#jobs] == '日本語')
      if same_window then
        assert.is_true(jobs[3].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
      else
        assert.is_true(jobs[2].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
      end
    end)
  end

  it('turns global mode off without sending from a deferred buffer', function()
    return_from_hover()
    vim.cmd.CommentTranslateToggle()
    other = buffer()
    assert.is_false(commands.is_immersive_globally_enabled())
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
  end)

  it('honors an explicit update after returning from a hover', function()
    return_from_hover()
    assert.equals(0, #attempts)
    vim.cmd.CommentTranslateUpdate()
    assert.equals(1, #jobs)
    assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
  end)

  it('lets BufEnter restore the local provider after focusing a hover', function()
    local function configure()
      if vim.bo.filetype == 'lua' then
        plugin.setup(ollama(true))
      else
        plugin.setup({ immersive = { enabled = true }, hover = { delay = 0 } })
      end
    end
    local event = vim.api.nvim_create_autocmd('BufEnter', { callback = configure })
    configure()
    hover.show('popup')
    vim.api.nvim_set_current_win(hover.winid())
    flush()
    vim.api.nvim_del_autocmd(event)
    assert.equals(bufnr, vim.api.nvim_get_current_buf())
    assert.equals('llm', require('comment-translate.config').config.translate_service)
    assert.equals(2, #attempts)
    assert.equals(2, #jobs)
    for _, job in ipairs(jobs) do
      assert.is_true(job.opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
    end
    finish(1)
    assert.equals(0, marks(bufnr))
    finish(2)
    assert.equals(1, marks(bufnr))
    assert.equals(3, #jobs)
    assert.is_true(attempts[3] == 'second')
  end)

  for _, scenario in ipairs({
    'setup',
    'manual close',
    'external close first',
    'external close',
    'external close with automatic hover',
    'nested wait',
    'disabled last',
    'Google last',
    'WinEnter only',
  }) do
    it('uses only the final configuration on focus restoration (' .. scenario .. ')', function()
      local initial = ollama(false)
      initial.hover.enabled = scenario == 'external close with automatic hover'
      plugin.setup(initial)
      hover.show('popup')
      local win = hover.winid()
      vim.api.nvim_set_current_win(win)
      local google = { immersive = { enabled = true }, cache = { enabled = false } }
      local entered, early = 0, 0
      vim.api.nvim_create_autocmd('WinEnter', {
        buffer = bufnr,
        once = true,
        callback = function()
          entered = entered + 1
          plugin.setup(scenario == 'Google last' and ollama(true) or google)
          if scenario == 'nested wait' then
            flush()
          end
          early = #attempts
        end,
      })
      if scenario ~= 'WinEnter only' then
        vim.api.nvim_create_autocmd('BufEnter', {
          buffer = bufnr,
          once = true,
          callback = function()
            entered = entered + 1
            plugin.setup(
              scenario == 'Google last' and google or ollama(scenario ~= 'disabled last')
            )
            early = #attempts
          end,
        })
      end
      local function close()
        vim.api.nvim_win_close(win, false)
      end
      if scenario == 'manual close' then
        hover.close()
      elseif scenario == 'external close' or scenario == 'external close with automatic hover' then
        close()
      else
        if scenario == 'external close first' then
          vim.schedule(close)
        end
        plugin.setup({})
      end
      flush()
      assert.equals(bufnr, vim.api.nvim_get_current_buf())
      assert.equals(scenario == 'WinEnter only' and 1 or 2, entered)
      assert.equals(0, early)
      local enabled = scenario ~= 'disabled last'
      assert.equals(enabled, commands.is_immersive_globally_enabled())
      assert.equals(enabled, commands.is_immersive_enabled(bufnr))
      assert.equals(enabled and 1 or 0, #attempts)
      assert.equals(#attempts, #jobs)
      if enabled then
        assert.is_true(attempts[1] == '日本語')
        local writer = jobs[1].opts.writer
        if scenario == 'Google last' or scenario == 'WinEnter only' then
          assert.is_true(writer:match('data%-urlencode = "q=(.-)"') == '日本語')
        else
          assert.is_true(writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
          local body = vim.json.decode(vim.json.decode(writer:match('data%-raw = ([^\n]+)')))
          assert.is_true(body.messages[2].content:match('\n\n(.*)$') == '日本語')
        end
      end
    end)
  end

  for _, reconfigure in ipairs({ true, false }) do
    local name = reconfigure and 'a later BufEnter setup' or 'no configuration change'
    it('guards a manual hover closed externally with ' .. name, function()
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'local x = 1' })
      plugin.setup({
        hover = { enabled = false },
        immersive = { enabled = true },
        cache = { enabled = false },
      })
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { '-- 日本語' })
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      vim.api.nvim_set_current_win(win)
      if reconfigure then
        vim.api.nvim_create_autocmd('BufEnter', {
          buffer = bufnr,
          once = true,
          callback = function()
            plugin.setup(ollama(true))
          end,
        })
      end
      vim.api.nvim_win_close(win, false)
      flush()
      assert.equals(reconfigure and 1 or 0, #attempts)
      assert.equals(#attempts, #jobs)
      if reconfigure then
        assert.is_true(attempts[1] == '日本語')
        assert.is_true(jobs[1].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
      end
      assert.is_false(vim.api.nvim_buf_is_valid(buf))
    end)
  end

  local function translated_code()
    vim.cmd.CommentTranslateHover()
    finish(#jobs, '```lua\n-- nested\n```')
    local win = hover.winid()
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { 2, 4 })
    return win
  end

  for _, path in ipairs({
    'manual',
    'replacement',
    'same buffer',
    'split',
    'retained split',
    'nested result',
    'same window',
    'auto save',
    'save all',
    'auto hover',
  }) do
    it('waits for the last setup when returning from a hover (' .. path .. ')', function()
      local source = vim.api.nvim_get_current_win()
      if path == 'same buffer' then
        vim.cmd.vsplit()
      end
      local manual = path == 'manual' or path == 'same window'
      local automatic = path == 'auto save' or path == 'save all' or path == 'auto hover'
      local initial = ollama(manual)
      initial.hover.enabled = not manual
      if automatic then
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'local a = 1' })
        initial.translate_service = 'google'
        initial.immersive.enabled = true
        initial.hover = { enabled = true, auto = true, delay = 1 }
      end
      plugin.setup(initial)
      local split, shared, pending
      if path == 'same buffer' then
        hover.show('popup')
        split, shared = vim.api.nvim_get_current_win(), hover.bufnr()
        vim.api.nvim_set_current_buf(shared)
        local enters = 0
        local id = vim.api.nvim_create_autocmd('BufEnter', {
          buffer = shared,
          callback = function()
            enters = enters + 1
          end,
        })
        vim.api.nvim_set_current_win(hover.winid())
        vim.api.nvim_del_autocmd(id)
        assert.equals(0, enters)
      elseif automatic then
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { '-- 日本語' })
        vim.api.nvim_win_set_cursor(0, { 1, 3 })
        hover.show('popup')
        pending = hover.bufnr()
        vim.api.nvim_set_current_win(hover.winid())
        vim.api.nvim_create_autocmd('WinEnter', {
          buffer = bufnr,
          once = true,
          nested = true,
          callback = function()
            if path == 'save all' then
              other = vim.api.nvim_create_buf(false, true)
              vim.api.nvim_exec_autocmds('BufWritePost', { buffer = other })
            end
            local event = path == 'auto hover' and 'CursorHold' or 'BufWritePost'
            vim.api.nvim_exec_autocmds(event, { buffer = bufnr })
            vim.wait(40, function()
              return #jobs > 0
            end)
          end,
        })
      else
        local first = translated_code()
        if path == 'replacement' then
          local second = translated_code()
          assert.is_false(vim.api.nvim_win_is_valid(first))
          assert.equals(second, hover.winid())
          assert.is_true(attempts[2] == 'nested')
        elseif path == 'split' or path == 'retained split' or path == 'nested result' then
          vim.cmd.vsplit()
          split, shared = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
          if path == 'retained split' then
            plugin.setup(ollama(false))
          end
          flush()
          if path == 'nested result' then
            translated_code()
          end
        end
      end
      local before = #jobs
      local function configure(event, settings)
        vim.api.nvim_create_autocmd(event, {
          buffer = bufnr,
          once = true,
          callback = function()
            plugin.setup(settings)
          end,
        })
      end
      if not automatic then
        configure(manual and 'BufEnter' or 'WinEnter', {
          immersive = { enabled = true },
          cache = { enabled = false },
        })
      end
      configure('BufEnter', ollama(true))
      if path == 'same window' then
        vim.api.nvim_set_current_buf(bufnr)
      else
        vim.api.nvim_set_current_win(source)
      end
      flush()
      if pending then
        assert.is_true(vim.wait(1000, function()
          return not vim.api.nvim_buf_is_valid(pending) and commands.is_immersive_enabled(bufnr)
        end))
      elseif split then
        assert.equals(shared, vim.api.nvim_win_get_buf(split))
        vim.api.nvim_win_close(split, false)
        vim.api.nvim_buf_delete(shared, {})
      elseif path == 'same window' then
        assert.equals(bufnr, vim.api.nvim_get_current_buf())
        vim.api.nvim_win_close(0, false)
      end
      assert.equals(before + 1, #attempts)
      assert.equals(#attempts, #jobs)
      assert.is_true(attempts[before + 1] == '日本語')
      assert.is_true(
        jobs[before + 1].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil
      )
    end)
  end

  for _, path in ipairs({ 'replacement', 'pending split', 'external close', 'close during save' }) do
    it('retains the actual return target across another window (' .. path .. ')', function()
      plugin.setup(ollama(false))
      local src = vim.api.nvim_get_current_win()
      vim.cmd.vsplit()
      local split = vim.api.nvim_get_current_win()
      other = buffer()
      vim.api.nvim_buf_set_lines(other, 0, -1, false, { '-- another' })
      vim.api.nvim_set_current_win(src)
      local first = translated_code()
      local replace = path == 'replacement' or path == 'pending split'
      local shared
      if path == 'pending split' then
        shared = hover.bufnr()
        vim.api.nvim_win_set_buf(split, shared)
        vim.api.nvim_set_current_win(split)
        vim.api.nvim_win_set_cursor(split, { 2, 4 })
        vim.api.nvim_create_autocmd('User', {
          pattern = 'NestedHover',
          once = true,
          callback = function()
            plugin.setup(ollama(false))
            vim.cmd.CommentTranslateHover()
            finish(#jobs)
          end,
        })
        vim.api.nvim_exec_autocmds('User', { pattern = 'NestedHover' })
        assert.is_true(vim.wait(1000, function()
          return not vim.api.nvim_win_is_valid(first)
        end))
        vim.api.nvim_set_current_win(hover.winid())
      else
        vim.api.nvim_set_current_win(split)
        vim.api.nvim_set_current_win(first)
        flush()
        if replace then
          translated_code()
          assert.is_false(vim.api.nvim_win_is_valid(first))
        end
      end
      local target = replace and bufnr or other
      local before = #jobs
      vim.api.nvim_create_autocmd('WinEnter', {
        buffer = target,
        once = true,
        nested = true,
        callback = function()
          if path == 'close during save' then
            local third = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_exec_autocmds('BufWritePost', { buffer = third })
            vim.api.nvim_buf_delete(third, {})
          end
          plugin.setup({ immersive = { enabled = true }, cache = { enabled = false } })
        end,
      })
      vim.api.nvim_create_autocmd('BufEnter', {
        buffer = target,
        once = true,
        callback = function()
          plugin.setup(ollama(true))
        end,
      })
      if replace then
        vim.api.nvim_set_current_win(src)
      else
        vim.api.nvim_win_close(first, false)
      end
      flush()
      assert.equals(target, vim.api.nvim_get_current_buf())
      local count = #jobs
      plugin.setup({})
      vim.api.nvim_win_close(split, false)
      if shared then
        vim.api.nvim_buf_delete(shared, {})
      end
      assert.equals(before + 1, count)
      assert.equals(count, #attempts)
      assert.is_true(attempts[count] == (replace and '日本語' or 'another'))
      assert.is_true(
        jobs[count].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil
      )
    end)
  end

  for _, phase in ipairs({ 'before', 'during' }) do
    it('ignores preview changes ' .. phase .. ' a hover return', function()
      plugin.setup(ollama(false))
      local src = vim.api.nvim_get_current_win()
      vim.cmd.vsplit()
      local preview = vim.api.nvim_get_current_win()
      other = buffer()
      local shared
      if phase == 'before' then
        hover.show('first')
        shared = hover.bufnr()
        vim.api.nvim_win_set_buf(preview, shared)
        plugin.setup(ollama(false))
        flush()
        assert.is_true(hover.is_shared_result(shared))
      end
      vim.api.nvim_set_current_win(src)
      translated_code()
      local third = vim.api.nvim_create_buf(false, true)
      if shared then
        flush()
        vim.api.nvim_win_set_buf(preview, third)
      end
      vim.api.nvim_create_autocmd('WinEnter', {
        buffer = bufnr,
        nested = true,
        once = true,
        callback = function()
          if not shared then
            vim.api.nvim_win_set_buf(preview, third)
          end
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
      vim.api.nvim_set_current_win(src)
      flush()
      assert.equals(third, vim.api.nvim_win_get_buf(preview))
      vim.api.nvim_win_close(preview, false)
      vim.api.nvim_buf_delete(third, {})
      if shared then
        vim.api.nvim_buf_delete(shared, {})
      end
      assert.equals(2, #attempts)
      assert.equals(2, #jobs)
      assert.is_true(attempts[2] == '日本語')
      assert.is_true(jobs[2].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
    end)
  end

  for _, order in ipairs({
    'plugin first',
    'save first',
    'edit after save',
    'setup after save',
    'save source',
    'manual close',
    'manual close and save source',
  }) do
    it('refreshes a separate saved buffer during closure (' .. order .. ')', function()
      local src = vim.api.nvim_get_current_win()
      vim.cmd.vsplit()
      local target = vim.api.nvim_get_current_win()
      other = buffer()
      vim.api.nvim_set_current_win(src)
      local third = order:find('save source') and bufnr or vim.api.nvim_create_buf(false, true)
      local ready = false
      if order == 'plugin first' then
        plugin.setup(ollama(false))
      end
      local id = vim.api.nvim_create_autocmd('WinEnter', {
        buffer = other,
        nested = true,
        callback = function()
          if ready then
            vim.api.nvim_exec_autocmds('BufWritePost', { buffer = other })
            vim.api.nvim_exec_autocmds('BufWritePost', { buffer = third })
            if order == 'edit after save' then
              vim.api.nvim_buf_set_lines(third, 0, -1, false, { '-- unsaved' })
            elseif order == 'setup after save' then
              plugin.setup({})
            end
          end
        end,
      })
      plugin.setup(ollama(false))
      local win = translated_code()
      vim.api.nvim_set_current_win(target)
      vim.api.nvim_set_current_win(win)
      flush()
      vim.bo[third].filetype = 'lua'
      vim.bo[third].commentstring = '-- %s'
      vim.api.nvim_buf_set_lines(third, 0, -1, false, { 'local x = 1' })
      commands.enable_immersive(third)
      vim.api.nvim_buf_set_lines(third, 0, -1, false, { '-- saved' })
      ready = true
      if order:find('manual close') then
        hover.close()
      else
        vim.api.nvim_win_close(win, false)
      end
      vim.api.nvim_del_autocmd(id)
      flush()
      assert.equals(target, vim.api.nvim_get_current_win())
      plugin.setup({})
      vim.api.nvim_win_close(target, false)
      if third ~= bufnr then
        vim.api.nvim_buf_delete(third, {})
      end
      local stale = order == 'edit after save' or order == 'setup after save'
      assert.equals(stale and 1 or 2, #jobs)
      assert.equals(#jobs, #attempts)
      if not stale then
        assert.is_true(attempts[2] == 'saved')
        assert.is_true(jobs[2].opts.writer:find('http://localhost:11434/api/chat', 1, true) ~= nil)
      end
    end)
  end

  it('guards shared results when an earlier BufLeave handler calls setup', function()
    plugin.setup(ollama(false))
    translated_code()
    vim.cmd.vsplit()
    local buf = vim.api.nvim_get_current_buf()
    plugin.setup(ollama(false))
    flush()
    local configured = false
    vim.api.nvim_create_autocmd('BufLeave', {
      buffer = buf,
      once = true,
      callback = function()
        plugin.setup({ immersive = { enabled = true } })
        configured = true
      end,
    })
    plugin.setup(ollama(false))
    flush()
    vim.api.nvim_set_current_buf(bufnr)
    flush()
    vim.api.nvim_win_close(0, false)
    vim.api.nvim_buf_delete(buf, {})
    assert.is_true(configured)
    assert.equals(1, #attempts)
    assert.equals(1, #jobs)
  end)

  for _, event in ipairs({ 'BufNew', 'FileType', 'WinNew', 'BufWinEnter', 'WinClosed' }) do
    it('cancels an unfinished hover when ' .. event .. ' calls setup', function()
      plugin.setup(ollama(false))
      local wins = #vim.api.nvim_list_wins()
      local buffers = #vim.api.nvim_list_bufs()
      if event == 'WinClosed' then
        hover.show('previous')
        vim.api.nvim_set_current_win(hover.winid())
      end
      local reconfigured = false
      vim.api.nvim_create_autocmd(event, {
        pattern = event == 'FileType' and 'markdown' or '*',
        once = true,
        callback = function()
          plugin.setup({})
          plugin.setup({ immersive = { enabled = true } })
          reconfigured = true
        end,
      })
      hover.show('<!-- popup -->')
      flush()
      assert.is_true(reconfigured)
      assert.equals(buffers, #vim.api.nvim_list_bufs())
      assert.equals(wins, #vim.api.nvim_list_wins())
      assert.is_nil(hover.winid())
      assert.is_nil(hover.bufnr())
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
      hover.show('fresh')
      assert.is_true(vim.api.nvim_win_is_valid(hover.winid()))
    end)
  end

  it('defers translation when wiping the old hover calls setup', function()
    plugin.setup(ollama(false))
    hover.show('popup')
    local reconfigured = false
    vim.api.nvim_create_autocmd('BufWipeout', {
      buffer = hover.bufnr(),
      once = true,
      callback = function()
        plugin.setup({ immersive = { enabled = true } })
        reconfigured = true
      end,
    })
    plugin.setup({})
    flush()
    assert.is_true(reconfigured)
    assert.equals(0, #attempts)
    assert.equals(0, #jobs)
  end)

  for _, scenario in ipairs({ 'BufWinLeave', 'BufWipeout', 'BufWinLeave with vim.wait' }) do
    it('finishes setup during an external hover ' .. scenario, function()
      plugin.setup(ollama(false))
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      if scenario == 'BufWipeout' then
        vim.bo[buf].bufhidden = 'wipe'
      end
      local configured = false
      vim.api.nvim_create_autocmd(scenario == 'BufWipeout' and 'BufWipeout' or 'BufWinLeave', {
        buffer = buf,
        once = true,
        callback = function()
          plugin.setup({ immersive = { enabled = true } })
          if scenario == 'BufWinLeave with vim.wait' then
            flush()
          end
          configured = true
        end,
      })
      vim.api.nvim_win_close(win, false)
      assert.is_true(configured)
      assert.is_nil(hover.bufnr())
      assert.is_true(commands.is_immersive_globally_enabled())
      hover.show('fresh')
      local fresh = hover.winid()
      flush()
      assert.is_true(vim.wait(1000, function()
        return not vim.api.nvim_buf_is_valid(buf)
      end))
      assert.equals(fresh, hover.winid())
      assert.is_true(vim.api.nvim_win_is_valid(fresh))
      assert.is_false(commands.is_immersive_enabled(bufnr))
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
      vim.cmd.CommentTranslateUpdate()
      assert.equals(1, #jobs)
      assert.is_true(jobs[1].opts.writer:match('data%-urlencode = "q=(.-)"') == '日本語')
    end)
  end

  it('leaves a hover buffer converted to an unsaved document open', function()
    plugin.setup({})
    hover.show('popup')
    local win, buf = hover.winid(), hover.bufnr()
    vim.api.nvim_set_current_win(win)
    vim.cmd('setlocal buftype= bufhidden=wipe noswapfile')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '未保存' })
    plugin.setup({})
    flush()
    assert.is_true(vim.api.nvim_win_is_valid(win))
    assert.equals(buf, vim.api.nvim_win_get_buf(win))
    assert.is_true(vim.bo[buf].modified)
    assert.is_true(vim.api.nvim_get_current_line() == '未保存')
    assert.is_nil(hover.winid())
    vim.api.nvim_win_close(win, true)
  end)

  it('keeps a newer hover opened during FileType reconfiguration', function()
    plugin.setup({})
    local first, second
    vim.api.nvim_create_autocmd('FileType', {
      pattern = 'markdown',
      once = true,
      callback = function(args)
        -- Nvim 0.10 can re-enter a once handler before it returns.
        if first then
          return
        end
        first = args.buf
        plugin.setup({})
        hover.show('fresh')
        second = hover.bufnr()
      end,
    })
    local wins = #vim.api.nvim_list_wins()
    hover.show('stale')
    flush()
    assert.is_false(vim.api.nvim_buf_is_valid(first))
    assert.equals(wins + 1, #vim.api.nvim_list_wins())
    assert.equals(second, vim.api.nvim_win_get_buf(hover.winid()))
  end)

  for _, action in ipairs({ 'setup', 'close', 'replace', 'setup across tabs' }) do
    it('keeps a user window sharing the hover buffer during ' .. action, function()
      plugin.setup(ollama(false))
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      vim.api.nvim_set_current_win(win)
      vim.cmd(action == 'setup across tabs' and 'tab split' or 'vsplit')
      local split = vim.api.nvim_get_current_win()
      vim.bo[buf].bufhidden = 'wipe'
      assert.equals(buf, vim.api.nvim_win_get_buf(split))
      local left = false
      local id = vim.api.nvim_create_autocmd('WinLeave', {
        buffer = buf,
        callback = function()
          if vim.api.nvim_get_current_win() == split then
            left = true
            vim.cmd('enew')
            vim.cmd('setlocal bufhidden=wipe noswapfile')
            vim.api.nvim_buf_set_lines(0, 0, -1, false, { '未保存' })
          end
        end,
      })
      if action == 'close' then
        hover.close()
      elseif action == 'replace' then
        hover.show('fresh')
      else
        plugin.setup({})
      end
      flush()
      pcall(vim.api.nvim_del_autocmd, id)
      assert.is_false(left)
      assert.is_false(vim.api.nvim_win_is_valid(win))
      assert.equals(split, vim.api.nvim_get_current_win())
      assert.equals(buf, vim.api.nvim_win_get_buf(split))
      assert.equals('wipe', vim.bo[buf].bufhidden)
      assert.is_true(vim.api.nvim_get_current_line() == 'popup')
      assert.is_false(hover.is_hover_buffer(buf))
      assert.equals(0, #jobs)
      hover.close()
      vim.api.nvim_win_close(split, false)
      assert.is_false(vim.api.nvim_buf_is_valid(buf))
    end)
  end

  for _, scenario in ipairs({ 'CursorHold', 'CursorHoldI', 'document', 'same text' }) do
    it('skips automatic requests for unchanged split results (' .. scenario .. ')', function()
      local event = scenario == 'CursorHoldI' and 'CursorHoldI' or 'CursorHold'
      plugin.setup(ollama(false))
      local hover_window = translated_code()
      vim.cmd.vsplit()
      local split, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
      if scenario == 'document' then
        vim.cmd('setlocal buftype= noswapfile modified')
        assert.is_true(vim.bo[buf].modified)
      elseif scenario == 'same text' then
        vim.api.nvim_buf_set_lines(buf, 1, 2, false, { '-- nested' })
      end
      local google = {
        hover = { enabled = true, auto = true, delay = 1 },
        immersive = { enabled = true },
        cache = { enabled = false },
      }
      plugin.setup(google)
      flush()
      assert.is_nil(hover.winid())
      assert.equals(buf, vim.api.nvim_win_get_buf(split))
      if scenario == 'same text' then
        vim.api.nvim_buf_set_lines(buf, 1, 2, false, { '-- nested' })
      end
      plugin.setup(google)
      vim.api.nvim_exec_autocmds('BufEnter', { buffer = buf })
      vim.api.nvim_exec_autocmds('BufWritePost', { buffer = buf })
      vim.api.nvim_win_set_cursor(split, { 2, 4 })
      vim.api.nvim_exec_autocmds(event, { buffer = buf })
      vim.wait(60, function()
        return #attempts > 1
      end)
      assert.equals(1, #attempts)
      assert.equals(1, #jobs)
      assert.is_false(commands.is_immersive_enabled(buf))
      assert.is_true(hover.is_shared_result(buf))

      vim.cmd.CommentTranslateHover()
      assert.equals(2, #jobs)
      assert.is_true(attempts[2] == 'nested')
      assert.is_true(jobs[2].opts.writer:match('data%-urlencode = "q=(.-)"') == 'nested')

      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { '-- changed' })
      assert.is_false(hover.is_shared_result(buf))
      vim.api.nvim_win_set_cursor(split, { 2, 4 })
      vim.api.nvim_exec_autocmds(event, { buffer = buf })
      assert.is_true(vim.wait(1000, function()
        return #jobs == 3
      end))
      assert.equals(3, #attempts)
      assert.is_true(attempts[3] == 'changed')
      assert.is_true(jobs[3].opts.writer:match('data%-urlencode = "q=(.-)"') == 'changed')
      plugin.setup({})
      if vim.api.nvim_win_is_valid(hover_window) then
        vim.api.nvim_win_close(hover_window, false)
      end
      vim.api.nvim_win_close(split, false)
      vim.api.nvim_buf_delete(buf, { force = true })
    end)
  end

  for _, changed in ipairs({ false, true }) do
    local name = changed and 'different' or 'unchanged'
    it('checks the text after reloading a shared result with ' .. name .. ' contents', function()
      plugin.setup(ollama(false))
      translated_code()
      vim.cmd.vsplit()
      local buf = vim.api.nvim_get_current_buf()
      plugin.setup(ollama(false))
      flush()
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      vim.cmd('setlocal buftype= noswapfile bufhidden=unload')
      vim.api.nvim_buf_set_name(buf, 'fixture://result.md')
      vim.bo[buf].modified = false
      vim.api.nvim_create_autocmd('BufReadCmd', {
        buffer = buf,
        once = true,
        callback = function()
          if changed then
            lines[2] = '-- changed'
          end
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
          vim.bo[buf].filetype = 'markdown'
          vim.bo[buf].modified = false
        end,
      })
      vim.cmd.hide()
      flush()
      assert.is_false(vim.api.nvim_buf_is_loaded(buf))
      plugin.setup({
        hover = { enabled = true, auto = true, delay = 1 },
        cache = { enabled = false },
      })
      vim.api.nvim_set_current_buf(buf)
      assert.is_true(vim.deep_equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false)))
      vim.api.nvim_win_set_cursor(0, { 2, 4 })
      vim.api.nvim_exec_autocmds('CursorHold', { buffer = buf })
      vim.wait(changed and 1000 or 60, function()
        return #attempts > 1
      end)
      plugin.setup({})
      vim.api.nvim_buf_delete(buf, { force = true })
      assert.equals(changed and 2 or 1, #jobs)
      assert.equals(#jobs, #attempts)
      if changed then
        assert.is_true(jobs[2].opts.writer:match('data%-urlencode = "q=(.-)"') == 'changed')
      end
    end)
  end

  for _, mode in ipairs({ 'hide', 'wipe', 'delete', 'unload' }) do
    it('releases unused hover buffers with bufhidden=' .. mode, function()
      plugin.setup(ollama(false))
      local id = vim.api.nvim_create_autocmd('FileType', {
        pattern = 'markdown',
        callback = function(args)
          vim.bo[args.buf].bufhidden = mode
        end,
      })
      local buffers = {}
      for _ = 1, 5 do
        hover.show('popup')
        table.insert(buffers, hover.bufnr())
        hover.close()
      end
      vim.api.nvim_del_autocmd(id)
      flush()
      assert.equals(5, #buffers)
      for _, buf in ipairs(buffers) do
        assert.is_false(vim.api.nvim_buf_is_valid(buf))
      end
      assert.equals(0, #jobs)
    end)
  end

  for _, mode in ipairs({ 'hide', 'wipe', 'delete', 'unload' }) do
    it('retains edits made in BufWinLeave with bufhidden=' .. mode, function()
      plugin.setup(ollama(false))
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      vim.bo[buf].bufhidden = mode
      local modified, tick
      vim.api.nvim_create_autocmd('BufWinLeave', {
        buffer = buf,
        once = true,
        callback = function()
          vim.bo[buf].buftype = ''
          if mode == 'wipe' then
            vim.bo[buf].bufhidden = 'hide'
          end
          vim.bo[buf].swapfile = false
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '未保存' })
          modified = vim.bo[buf].modified
          tick = vim.api.nvim_buf_get_changedtick(buf)
        end,
      })
      plugin.setup({})
      flush()
      assert.is_true(modified)
      assert.is_false(vim.api.nvim_win_is_valid(win))
      assert.is_true(vim.api.nvim_buf_is_loaded(buf))
      vim.cmd.vsplit()
      vim.api.nvim_set_current_buf(buf)
      vim.cmd.hide()
      assert.is_true(vim.api.nvim_buf_is_loaded(buf))
      assert.equals('hide', vim.bo[buf].bufhidden)
      assert.is_true(vim.bo[buf].modified)
      assert.equals(tick, vim.api.nvim_buf_get_changedtick(buf))
      assert.is_true(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == '未保存')
      assert.is_false(hover.is_hover_buffer(buf))
      assert.equals(0, #jobs)
      vim.api.nvim_buf_delete(buf, { force = true })
    end)
  end

  for _, edit in ipairs({ 'replace', 'modify', 'edit in place' }) do
    it('keeps edits made during WinLeave (' .. edit .. ')', function()
      plugin.setup(ollama(false))
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      vim.api.nvim_set_current_win(win)
      local edited, tick
      vim.api.nvim_create_autocmd('WinLeave', {
        buffer = buf,
        once = true,
        callback = function()
          if edit == 'replace' then
            vim.cmd('enew')
          end
          edited = vim.api.nvim_get_current_buf()
          if edit ~= 'edit in place' then
            vim.cmd('setlocal buftype= bufhidden=wipe noswapfile')
          end
          vim.api.nvim_buf_set_lines(edited, 0, -1, false, { '未保存' })
          tick = vim.api.nvim_buf_get_changedtick(edited)
        end,
      })
      plugin.setup({ immersive = { enabled = true } })
      flush()
      assert.equals(bufnr, vim.api.nvim_get_current_buf())
      assert.is_true(vim.api.nvim_win_is_valid(win))
      assert.equals(edited, vim.api.nvim_win_get_buf(win))
      assert.equals(edit ~= 'edit in place', vim.bo[edited].modified)
      assert.equals(tick, vim.api.nvim_buf_get_changedtick(edited))
      assert.is_true(vim.api.nvim_buf_get_lines(edited, 0, -1, false)[1] == '未保存')
      assert.equals(edit ~= 'replace', vim.api.nvim_buf_is_valid(buf))
      assert.is_false(hover.is_hover_buffer(edited))
      assert.equals(0, #attempts)
      assert.equals(0, #jobs)
      vim.api.nvim_win_close(win, true)
      if vim.api.nvim_buf_is_valid(edited) then
        vim.api.nvim_buf_delete(edited, { force = true })
      end
    end)
  end

  for _, when in ipairs({ 'before', 'after' }) do
    it('preserves edits in a hover window repurposed ' .. when .. ' setup', function()
      plugin.setup(ollama(false))
      hover.show('popup')
      local win, buf = hover.winid(), hover.bufnr()
      vim.api.nvim_set_current_win(win)
      if when == 'after' then
        plugin.setup({})
      end
      assert.equals(win, vim.api.nvim_get_current_win())
      vim.cmd('enew')
      local replacement = vim.api.nvim_get_current_buf()
      vim.bo[replacement].bufhidden = 'wipe'
      vim.bo[replacement].swapfile = false
      vim.api.nvim_buf_set_lines(replacement, 0, -1, false, { '未保存' })
      if when == 'before' then
        plugin.setup({})
      end
      flush()
      assert.is_true(vim.api.nvim_win_is_valid(win))
      assert.equals(replacement, vim.api.nvim_win_get_buf(win))
      assert.is_true(vim.bo[replacement].modified)
      assert.is_true(vim.api.nvim_get_current_line() == '未保存')
      assert.is_false(vim.api.nvim_buf_is_valid(buf))
      assert.is_nil(hover.winid())
      assert.equals(0, #jobs)
      vim.api.nvim_win_close(win, true)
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
