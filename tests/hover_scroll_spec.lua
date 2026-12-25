describe('open hover on WinScrolled', function()
  local channel

  local function exec(code)
    return vim.rpcrequest(channel, 'nvim_exec_lua', code, {})
  end

  before_each(function()
    channel = vim.fn.jobstart(
      { vim.v.progpath, '--embed', '--headless', '--noplugin', '-n', '-i', 'NONE', '-u', 'NONE' },
      { rpc = true }
    )
    exec([[
      vim.opt.rtp:prepend('.')
      vim.o.columns = 120
      vim.o.lines = 40
      vim.o.laststatus = 2
      vim.wo.conceallevel = 2
      vim.wo.concealcursor = 'nc'
      vim.cmd('syntax match Hidden /x\\+/ conceal')
      local lines = vim.fn['repeat']({ '' }, 1000)
      lines[990] = '-- ' .. string.rep('x', 45) .. 'fixture'
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.api.nvim_win_set_cursor(0, { 990, 48 })
      vim.fn.winrestview({ topline = 955 })
      vim.cmd('redraw!')
      require('comment-translate').setup({ hover = { enabled = false } })
      hover = require('comment-translate.ui.hover')
      hover.show('ok')
      popup = hover.winid()
    ]])
  end)

  after_each(function()
    vim.fn.jobstop(channel)
  end)

  local function scroll(keys)
    exec([[
      vim.g.scrolled = false
      vim.api.nvim_create_autocmd('WinScrolled', {
        once = true,
        callback = function()
          vim.schedule(function() vim.g.scrolled = true end)
        end,
      })
    ]])
    vim.rpcrequest(channel, 'nvim_input', keys)
    assert.is_true(vim.wait(1000, function()
      return exec('return vim.g.scrolled')
    end))
  end

  for _, keys in ipairs({ 'zz', 'zt' }) do
    it('matches a fresh popup after ' .. keys .. ' with concealed text', function()
      scroll(keys)
      local moved = exec('return vim.api.nvim_win_get_position(popup)')
      assert.equals(exec('return vim.fn.winline()'), moved[1])
      exec("hover.show('ok')")
      assert.same(exec('return vim.api.nvim_win_get_position(hover.winid())'), moved)
    end)
  end

  for _, move in ipairs({ false, true }) do
    it('releases a popup converted to a split, cursor moved=' .. tostring(move), function()
      if move then
        exec("vim.cmd('normal! l')")
      end
      exec('vim.api.nvim_set_current_win(popup)')
      scroll('<C-W>J')
      assert.is_true(exec('return vim.api.nvim_win_is_valid(popup)'))
      assert.equals('', exec('return vim.api.nvim_win_get_config(popup).relative'))
      exec('hover.close()')
      assert.is_true(exec('return vim.api.nvim_get_current_win() == popup'))
    end)
  end
end)
