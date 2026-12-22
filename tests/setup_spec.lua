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
