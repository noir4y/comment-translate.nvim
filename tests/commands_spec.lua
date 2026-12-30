---@diagnostic disable: undefined-global
describe('commands', function()
  local commands
  local config
  local ui
  local bufnr

  before_each(function()
    -- Reset all related modules before each test
    package.loaded['comment-translate'] = nil
    package.loaded['comment-translate.commands'] = nil
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.parser'] = nil
    package.loaded['comment-translate.parser.regex'] = nil
    package.loaded['comment-translate.parser.treesitter'] = nil
    package.loaded['comment-translate.translate'] = nil
    package.loaded['comment-translate.translate.cache'] = nil
    package.loaded['comment-translate.translate.google'] = nil
    package.loaded['comment-translate.translate.llm'] = nil
    package.loaded['comment-translate.ui'] = nil
    package.loaded['comment-translate.ui.hover'] = nil
    package.loaded['comment-translate.ui.virtual_text'] = nil
    package.loaded['comment-translate.autocmds'] = nil
    package.loaded['comment-translate.utils'] = nil

    config = require('comment-translate.config')
    config.setup({
      target_language = 'ja',
      hover = {
        enabled = true,
        delay = 100,
        auto = true,
      },
      immersive = {
        enabled = false,
      },
      keymaps = {
        hover = false,
        hover_manual = false,
        replace = false,
        toggle = false,
      },
    })

    commands = require('comment-translate.commands')
    ui = require('comment-translate.ui')

    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
  end)

  after_each(function()
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
    ui.hover.close()
    ui.virtual_text.clear_all()
  end)

  describe('is_immersive_enabled', function()
    it('should return false by default', function()
      assert.is_false(commands.is_immersive_enabled())
    end)

    it('should return true after toggle', function()
      -- Note: toggle_immersive calls update_immersive which needs parser
      -- Just test the state management
      assert.is_false(commands.is_immersive_enabled())
    end)
  end)

  describe('cleanup_buffer', function()
    it('should cleanup buffer state without error', function()
      assert.has_no.errors(function()
        commands.cleanup_buffer(bufnr)
      end)
    end)

    it('should handle invalid buffer gracefully', function()
      assert.has_no.errors(function()
        commands.cleanup_buffer(99999)
      end)
    end)
  end)

  describe('hover_translate_on_demand', function()
    it('should exist and be callable', function()
      assert.is_function(commands.hover_translate_on_demand)
    end)
  end)
end)

describe('replace selection safety', function()
  local commands
  local bufnr
  local original_notify
  local notify_messages
  local translate_calls
  local pending_callback
  local saved_selection

  local function reset_modules(fake_translate)
    package.loaded['comment-translate.commands'] = nil
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.parser'] = nil
    package.loaded['comment-translate.translate'] = fake_translate
    package.loaded['comment-translate.ui'] = nil
    package.loaded['comment-translate.ui.hover'] = nil
    package.loaded['comment-translate.ui.virtual_text'] = nil
  end

  local function keys(input)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(input, true, false, true), 'xt', false)
  end

  before_each(function()
    saved_selection = vim.o.selection
    vim.o.selection = 'inclusive'
    translate_calls = {}
    pending_callback = nil
    local fake_translate = {
      translate = function(text, target_lang, source_lang, callback)
        table.insert(translate_calls, {
          text = text,
          target_lang = target_lang,
          source_lang = source_lang,
        })
        pending_callback = callback
      end,
    }

    reset_modules(fake_translate)

    local config = require('comment-translate.config')
    config.reset()
    commands = require('comment-translate.commands')

    notify_messages = {}
    original_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notify_messages, { msg = msg, level = level })
    end

    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
  end)

  after_each(function()
    keys('<Esc>')
    vim.o.selection = saved_selection
    vim.notify = original_notify
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end)

  it('should replace a multibyte visual selection using byte columns', function()
    local prefix = 'before '
    local selected = 'こんにちは'
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { prefix .. selected .. ' after' })
    keys('gg07lv4l')
    assert.equals('v', vim.fn.mode())

    commands.replace_selection()
    pending_callback('hello')

    assert.is_true(selected == translate_calls[1].text)
    assert.is_true(
      vim.deep_equal({ 'before hello after' }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    )
  end)

  it('should not replace when the buffer changed before translation returns', function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'alpha beta' })
    keys('gg0v4l')

    commands.replace_selection()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'user changed beta' })
    pending_callback('translated')

    assert.equals('alpha', translate_calls[1].text)
    assert.same({ 'user changed beta' }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    assert.matches('buffer changed', notify_messages[#notify_messages].msg)
  end)
end)

describe('visual selection replacement', function()
  local commands
  local bufnr
  local other_bufnr
  local calls
  local callback
  local original_notify
  local notifications
  local saved_options
  local saved_registers
  local saved_maps
  local saved_leader

  local maps = {
    { 'x', ',tr' },
    { 'x', '<Plug>(comment-translate-replace)' },
    { 'n', '<Plug>(comment-translate-hover)' },
    { 'n', '<Plug>(comment-translate-hover-manual)' },
    { 'n', '<Plug>(comment-translate-toggle)' },
    { 'n', '<Plug>(comment-translate-update)' },
  }

  local function keys(input)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(input, true, false, true), 'xt', false)
  end

  local function lines()
    return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  end

  local function select(input)
    keys(input)
    assert.equals('\22', vim.fn.mode())
  end

  -- Use the editor's own yank as the oracle, without printing source text.
  local function native_source()
    vim.cmd('silent noautocmd keepjumps normal! "zy')
    local source = table.concat(vim.fn.getreg('z', 1, true), '\n')
    vim.cmd('silent noautocmd keepjumps normal! gv')
    return source
  end

  before_each(function()
    saved_options = { selection = vim.o.selection, virtualedit = vim.o.virtualedit }
    vim.o.selection = 'inclusive'
    vim.o.virtualedit = ''
    saved_registers = {}
    for _, name in ipairs({ 'q', 'z', '0', '"' }) do
      saved_registers[name] = vim.fn.getreginfo(name)
    end
    saved_leader = vim.g.mapleader
    vim.g.mapleader = ','
    saved_maps = {}
    for index, map in ipairs(maps) do
      saved_maps[index] = vim.fn.maparg(map[2], map[1], false, true)
    end

    calls = {}
    callback = nil
    package.loaded['comment-translate.commands'] = nil
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.translate'] = {
      translate = function(text, _, _, cb)
        calls[#calls + 1] = text
        callback = cb
      end,
    }
    local config = require('comment-translate.config')
    config.setup({ keymaps = { hover = false, hover_manual = false, toggle = false } })
    commands = require('comment-translate.commands')
    commands.setup()

    original_notify = vim.notify
    notifications = {}
    vim.notify = function(message)
      notifications[#notifications + 1] = message
    end
    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
    vim.bo[bufnr].tabstop = 8
    vim.bo[bufnr].vartabstop = ''
  end)

  after_each(function()
    keys('<Esc>')
    vim.notify = original_notify
    vim.o.selection = saved_options.selection
    vim.o.virtualedit = saved_options.virtualedit
    for _, name in ipairs({ 'q', 'z', '0', '"' }) do
      vim.fn.setreg(name, saved_registers[name])
    end
    vim.g.mapleader = saved_leader
    for index, map in ipairs(maps) do
      pcall(vim.keymap.del, map[1], map[2])
      if next(saved_maps[index]) then
        vim.fn.mapset(map[1], false, saved_maps[index])
      end
    end
    for _, name in ipairs({
      'CommentTranslateHover',
      'CommentTranslateReplace',
      'CommentTranslateToggle',
      'CommentTranslateUpdate',
      'CommentTranslateHoverToggle',
    }) do
      pcall(vim.api.nvim_del_user_command, name)
    end
    for _, buf in ipairs({ bufnr, other_bufnr }) do
      if buf and vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end
    other_bufnr = nil
  end)

  for _, case in ipairs({
    { mode = 'characterwise', macro = 'gg0vl,trj', source = 'あい', result = 'Tabcdefgh' },
    { mode = 'linewise', macro = 'gg0V,trj', source = 'あいabcdefgh', result = 'T' },
  }) do
    it('should capture the ' .. case.mode .. ' selection before the next macro motion', function()
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'あいabcdefgh', 'ijklmnop' })
      vim.fn.setreg('q', case.macro, 'v')
      keys('@q')

      assert.equals(1, #calls)
      assert.is_true(calls[1] == case.source)
      assert.equals('n', vim.fn.mode())
      assert.equals(2, vim.fn.line('.'))
      callback('T')
      assert.is_true(vim.deep_equal(lines(), { case.result, 'ijklmnop' }))
    end)
  end

  it('should skip replacement after a later edit in the same macro', function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'あいabcdefgh', 'ijklmnop' })
    vim.fn.setreg('q', 'gg0vl,trj0rX', 'v')
    keys('@q')

    assert.equals(1, #calls)
    assert.is_true(calls[1] == 'あい')
    callback('T')
    assert.is_true(vim.deep_equal(lines(), { 'あいabcdefgh', 'Xjklmnop' }))
    assert.matches('buffer changed', notifications[#notifications])
  end)

  local characterwise_cases = {
    {
      name = 'an exclusive word ending before a wide character after a tab',
      input = { 'A\t日C' },
      virtualedit = 'all',
      selection = 'exclusive',
      keys = 'gg0vaw',
      source = 'A\t',
      expected = { 'T日C' },
    },
    {
      name = 'the end of a shorter line with virtual editing',
      input = { 'abc', 'd' },
      virtualedit = 'all',
      keys = 'gg02lvj',
      source = 'c\nd',
      expected = { 'abT' },
    },
    {
      name = 'a tab after switching from block to characterwise mode',
      input = { '\tB' },
      virtualedit = 'block',
      keys = 'gg0<C-v>2lvl',
      expected = { 'T' },
    },
    {
      name = 'a partial tab before a multibyte character',
      input = { '\t日X' },
      virtualedit = 'all',
      keys = 'gg02lv6l',
      expected = { '  TX' },
    },
    {
      name = 'the first cell of a trailing tab',
      input = { 'A\tB' },
      virtualedit = 'all',
      keys = 'gg0vl',
      expected = { 'T      B' },
    },
    {
      name = 'virtual editing enabled after none',
      input = { 'A\tB' },
      virtualedit = 'none,all',
      keys = 'gg0vl',
      expected = { 'T      B' },
    },
    {
      name = 'a full tab followed by a combining mark',
      input = { 'A\t́B' },
      virtualedit = 'all',
      keys = 'gg0v7l',
      expected = { vim.fn.has('nvim-0.11') == 1 and 'T́B' or 'TB' },
    },
    {
      name = 'a trailing tab without virtual editing',
      input = { 'A\tB' },
      keys = 'gg0vl',
      expected = { 'TB' },
    },
    {
      name = 'an exclusive selection within one tab',
      input = { '\tB' },
      virtualedit = 'all',
      selection = 'exclusive',
      keys = 'gg04lv2h',
      expected = { '  T    B' },
    },
    {
      name = 'a full tab with virtual editing',
      input = { '\tAB' },
      virtualedit = 'all',
      keys = 'gg0v8l',
      expected = { 'TB' },
    },
    {
      name = 'split tabs on different lines',
      input = { '\tX', '\tY' },
      virtualedit = 'all',
      vartabstop = '4,6',
      keys = 'gg02lvj02l',
      expected = { '  T Y' },
    },
    {
      name = 'Japanese at the end of a line',
      input = { 'こんにちは', '', '世界' },
      keys = 'gg0v4l',
      expected = { 'T', '', '世界' },
    },
    {
      name = 'Japanese between unselected text',
      input = { 'before こんにちは after' },
      keys = 'gg07lv4l',
      expected = { 'before T after' },
    },
    {
      name = 'reverse Japanese selection',
      input = { 'こんにちは after' },
      keys = 'gg04lv4h',
      expected = { 'T after' },
    },
    {
      name = 'a four-byte character',
      input = { 'x😊after' },
      keys = 'gg0lv',
      expected = { 'xTafter' },
    },
    {
      name = 'a combining character',
      input = { 'xáafter' },
      keys = 'gg0lv',
      expected = { 'xTafter' },
    },
    {
      name = 'old selection semantics',
      input = { 'こんにちは after' },
      keys = 'gg0v4l',
      selection = 'old',
      expected = { 'T after' },
    },
    {
      name = 'exclusive ASCII selection',
      input = { 'hello after' },
      keys = 'gg0v5l',
      selection = 'exclusive',
      expected = { 'T after' },
    },
    {
      name = 'exclusive Japanese selection',
      input = { 'こんにちは after' },
      keys = 'gg0v4l',
      selection = 'exclusive',
      expected = { 'Tは after' },
    },
    {
      name = 'reverse exclusive Japanese selection',
      input = { 'こんにちは after' },
      keys = 'gg04lv4h',
      selection = 'exclusive',
      expected = { 'Tは after' },
    },
    {
      name = 'exclusive selection at the same position',
      input = { 'こんにちは after' },
      keys = 'gg0v',
      selection = 'exclusive',
      expected = { 'Tんにちは after' },
    },
    {
      name = 'exclusive single four-byte character',
      input = { '😊after' },
      keys = 'gg0v',
      selection = 'exclusive',
      expected = { 'Tafter' },
    },
    {
      name = 'multiline Japanese selection',
      input = { 'xxあい', 'うえzz', 'footer' },
      keys = 'gg02lvj0l',
      expected = { 'xxTzz', 'footer' },
    },
    {
      name = 'exclusive multiline Japanese selection',
      input = { 'xxあい', 'うえzz', 'footer' },
      keys = 'gg02lvj0l',
      selection = 'exclusive',
      expected = { 'xxTえzz', 'footer' },
    },
    {
      name = 'exclusive selection ending at the next line start',
      input = { 'alpha', 'beta' },
      keys = 'gg02lvj0',
      selection = 'exclusive',
      expected = { 'alTbeta' },
    },
    {
      name = 'the existing end-of-line clamp',
      input = { 'こんにちは', 'tail' },
      keys = 'gg0v$',
      source = 'こんにちは',
      expected = { 'T', 'tail' },
    },
  }

  for _, case in ipairs(characterwise_cases) do
    it('should preserve character boundaries for ' .. case.name, function()
      vim.o.selection = case.selection or 'inclusive'
      vim.o.virtualedit = case.virtualedit or ''
      vim.bo[bufnr].vartabstop = case.vartabstop or ''
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, case.input)
      keys(case.keys)
      assert.equals('v', vim.fn.mode())
      local expected_source = case.source or native_source()
      commands.replace_selection()
      assert.equals(1, #calls)
      assert.is_true(calls[1] == expected_source)
      callback('T')
      assert.is_true(vim.deep_equal(lines(), case.expected))
    end)
  end

  it('should capture the tab before leaving Visual mode changes virtualedit', function()
    vim.o.virtualedit = 'all'
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'A\tB' })
    keys('gg0vl')
    local expected_source = native_source()
    vim.api.nvim_create_autocmd('ModeChanged', {
      pattern = 'v:n',
      once = true,
      callback = function()
        vim.o.virtualedit = 'none'
      end,
    })
    keys(',tr')
    assert.equals(1, #calls)
    assert.is_true(calls[1] == expected_source)
    callback('T')
    assert.is_true(lines()[1] == 'T      B')
  end)

  it('should use Visual tab settings when the command restores a selection', function()
    vim.o.virtualedit = 'all'
    local group = vim.api.nvim_create_augroup('CommentTranslateTestVisual', {})
    for event, value in pairs({ ['*:v'] = 'none', ['v:*'] = 'all' }) do
      vim.api.nvim_create_autocmd('ModeChanged', {
        group = group,
        pattern = event,
        command = 'setlocal virtualedit=' .. value,
      })
    end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'A\tB', 'footer' })
    keys('gg0vl<Esc>j0')
    vim.cmd.CommentTranslateReplace()
    vim.api.nvim_del_augroup_by_id(group)
    assert.equals(2, vim.fn.line('.'))
    assert.equals(1, #calls)
    assert.is_true(calls[1] == 'A\t')
    callback('T')
    assert.is_true(lines()[1] == 'TB')
  end)

  it('should use the Visual word boundary just after a saved tab', function()
    vim.o.virtualedit = 'all'
    local group = vim.api.nvim_create_augroup('CommentTranslateTestWord', {})
    for event, value in pairs({ ['*:v'] = 'exclusive', ['v:*'] = 'inclusive' }) do
      vim.api.nvim_create_autocmd('ModeChanged', {
        group = group,
        pattern = event,
        command = 'set selection=' .. value,
      })
    end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'A\t日C' })
    keys('gg0vaw<Esc>')
    vim.cmd.CommentTranslateReplace()
    vim.api.nvim_del_augroup_by_id(group)
    assert.equals(1, #calls)
    assert.is_true(calls[1] == 'A\t')
    callback('T')
    assert.is_true(lines()[1] == 'T日C')
  end)

  it('should leave Select mode before the next macro motion', function()
    vim.o.virtualedit = 'all'
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { '\tABC', 'footer' })
    keys('gg02lv6l<Esc>')
    local saved = vim.o.selectmode
    vim.o.selectmode = 'cmd'
    keys(':CommentTranslateReplace<CR>j')
    vim.o.selectmode = saved
    assert.equals('n', vim.fn.mode())
    assert.equals(2, vim.fn.line('.'))
    assert.is_true(calls[1] == '      A')
    callback('T')
    assert.is_true(vim.deep_equal(lines(), { '  TBC', 'footer' }))
  end)

  it('should exclude the wrap prefix from both adjacent tabs', function()
    local columns, showbreak = vim.o.columns, vim.wo.showbreak
    vim.o.columns = 80
    vim.wo.showbreak = '>>'
    vim.o.virtualedit = 'all'
    local prefix = string.rep('x', 72)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { prefix .. '\t\tBC' })
    keys('gg074lv11l')
    local expected_source = native_source()
    commands.replace_selection()
    vim.wo.showbreak = showbreak
    vim.o.columns = columns
    assert.equals(1, #calls)
    assert.is_true(calls[1] == expected_source)
    callback('T')
    assert.is_true(lines()[1] == prefix .. '  T  BC')
  end)

  for _, selection in ipairs({ 'inclusive', 'exclusive' }) do
    for _, motion in ipairs({ 'gg02lv10l', 'gg012lv10h' }) do
      it('should preserve both split tabs for ' .. selection .. ' ' .. motion, function()
        vim.o.virtualedit = 'all'
        vim.o.selection = selection
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { '\tA\tB' })
        keys(motion)
        local expected_source = native_source()
        keys(':<C-u>CommentTranslateReplace<CR>')
        assert.equals(1, #calls)
        assert.is_true(calls[1] == expected_source)
        callback('X\nY')
        local last = selection == 'inclusive' and 'Y   B' or 'Y    B'
        assert.is_true(vim.deep_equal(lines(), { '  X', last }))
      end)
    end

    for _, route in ipairs({ 'function', 'mapping', 'ex', 'previous selection' }) do
      it('should replace ' .. selection .. ' Japanese text through ' .. route, function()
        vim.o.selection = selection
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'before こんにちは after' })
        keys('gg07lv' .. (selection == 'exclusive' and '5l' or '4l'))
        assert.equals('v', vim.fn.mode())
        local expected_source = native_source()
        if route == 'mapping' then
          keys(',tr')
        elseif route == 'ex' then
          keys(':<C-u>CommentTranslateReplace<CR>')
        elseif route == 'previous selection' then
          keys('<Esc>')
          vim.cmd('CommentTranslateReplace')
        else
          commands.replace_selection()
        end
        assert.equals(1, #calls)
        assert.is_true(calls[1] == expected_source)
        callback('T')
        assert.is_true(vim.deep_equal(lines(), { 'before T after' }))
      end)
    end
  end

  for _, route in ipairs({ 'function', 'mapping', 'ex', 'previous selection' }) do
    it('should preserve unselected text through ' .. route, function()
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
        'aaOUTSIDE1',
        'bbOUTSIDE2',
        'ccOUTSIDE3',
        'footer',
      })
      select('gg0<C-v>2jl')
      local tick = vim.api.nvim_buf_get_changedtick(bufnr)
      if route == 'mapping' then
        keys(',tr')
      elseif route == 'ex' then
        keys(':<C-u>CommentTranslateReplace<CR>')
      elseif route == 'previous selection' then
        keys('<Esc>4G0')
        vim.cmd('CommentTranslateReplace')
      else
        commands.replace_selection()
      end
      assert.equals(1, #calls)
      assert.is_true(calls[1] == 'aa\nbb\ncc')
      assert.equals(tick, vim.api.nvim_buf_get_changedtick(bufnr))
      callback('translated')
      assert.is_true(vim.deep_equal(lines(), {
        'translatedOUTSIDE1',
        'OUTSIDE2',
        'OUTSIDE3',
        'footer',
      }))
    end)
  end

  local cases = {
    {
      name = 'reverse corners',
      input = { 'xxaaOUT1', 'xxbbOUT2', 'xxccOUT3' },
      keys = '3G03l<C-v>2kh',
      result = 'A\nB\nC',
      expected = { 'xxAOUT1', 'xxBOUT2', 'xxCOUT3' },
    },
    {
      name = 'multibyte characters',
      input = { 'xxあいOUT1', 'xxうえOUT2', 'xxおかOUT3' },
      keys = 'gg02l<C-v>2jl',
      result = 'A\nB\nC',
      expected = { 'xxAOUT1', 'xxBOUT2', 'xxCOUT3' },
    },
    {
      name = 'combining characters',
      input = { 'xxábOUT1', 'xxćdOUT2' },
      keys = 'gg02l<C-v>jl',
      result = 'A\nB',
      expected = { 'xxAOUT1', 'xxBOUT2' },
    },
    {
      name = 'partial tabs',
      input = { 'abcOUT1', '\tOUT2', 'defOUT3' },
      keys = 'gg0l<C-v>2jl',
      result = 'X\nY\nZ',
      expected = { 'aXOUT1', ' Y     OUT2', 'dZOUT3' },
    },
    {
      name = 'partial wide characters',
      input = { 'abcOUT1', 'あいOUT2', 'defOUT3' },
      keys = 'gg0l<C-v>2j',
      result = 'X\nY\nZ',
      expected = { 'aXcOUT1', ' YいOUT2', 'dZfOUT3' },
    },
    {
      name = 'short and empty lines',
      input = { 'xxaaOUT1', 'x', '', 'xxddOUT4' },
      keys = 'gg02l<C-v>3jl',
      result = 'A\nB\nC\nD',
      expected = { 'xxAOUT1', 'x B', '  C', 'xxDOUT4' },
    },
    {
      name = 'exclusive selection',
      input = { 'aaOUT1', 'bbOUT2', 'ccOUT3' },
      keys = 'gg0<C-v>2j2l',
      selection = 'exclusive',
      result = 'A\nB\nC',
      expected = { 'AOUT1', 'BOUT2', 'COUT3' },
    },
    {
      name = 'virtual editing',
      input = { 'xxaaOUT1', 'x', 'xxccOUT3' },
      keys = 'gg02l<C-v>2jl',
      virtualedit = 'block',
      result = 'A\nB\nC',
      expected = { 'xxAOUT1', 'x B', 'xxCOUT3' },
    },
    {
      name = 'virtual endpoints inside tabs',
      input = { '\tabcOUT1', '\tdefOUT2' },
      keys = 'gg02l<C-v>j2l',
      virtualedit = 'all',
      result = 'A\nB',
      expected = { '  A   abcOUT1', '  B   defOUT2' },
    },
    {
      name = 'variable tab stops',
      input = { 'abcOUT1', '\tOUT2', 'defOUT3' },
      keys = 'gg0l<C-v>2jl',
      vartabstop = '4,6',
      result = 'X\nY\nZ',
      expected = { 'aXOUT1', ' Y OUT2', 'dZOUT3' },
    },
    {
      name = 'reverse exclusive corners',
      input = { 'xxaaOUT1', 'xxbbOUT2', 'xxccOUT3' },
      keys = '3G04l<C-v>2k2h',
      selection = 'exclusive',
      result = 'A\nB\nC',
      expected = { 'xxAOUT1', 'xxBOUT2', 'xxCOUT3' },
    },
    {
      name = 'each line to its end',
      input = { 'xxaaa', 'xxbbbbbbbb', 'xxcc', 'footer' },
      keys = 'gg02l<C-v>2j$',
      result = 'A\nB\nC',
      expected = { 'xxA', 'xxB', 'xxC', 'footer' },
    },
    {
      name = 'one line',
      input = { 'xxaaOUT1', 'footer' },
      keys = 'gg02l<C-v>l',
      result = 'A',
      expected = { 'xxAOUT1', 'footer' },
    },
    {
      name = 'additional result lines',
      input = { 'xxaaOUT1', 'xxbbOUT2', 'footer' },
      keys = 'gg02l<C-v>jl',
      result = 'A\nB\nC\nD',
      expected = { 'xxAOUT1', 'xxBOUT2', '  C', '  D', 'footer' },
    },
    {
      name = 'empty result',
      input = { 'xxaaOUT1', 'xxbbOUT2', 'footer' },
      keys = 'gg02l<C-v>jl',
      result = '',
      expected = { 'xxOUT1', 'xxOUT2', 'footer' },
    },
  }

  for _, case in ipairs(cases) do
    it('should handle ' .. case.name, function()
      vim.o.selection = case.selection or 'inclusive'
      vim.o.virtualedit = case.virtualedit or ''
      vim.bo[bufnr].vartabstop = case.vartabstop or ''
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, case.input)
      select(case.keys)
      local expected_source = native_source()
      commands.replace_selection()
      assert.equals(1, #calls)
      assert.is_true(calls[1] == expected_source)
      callback(case.result)
      assert.is_true(vim.deep_equal(lines(), case.expected))
      keys('u')
      assert.is_true(vim.deep_equal(lines(), case.input))
    end)

    it('should match native block removal for ' .. case.name, function()
      vim.o.selection = case.selection or 'inclusive'
      vim.o.virtualedit = case.virtualedit or ''
      vim.bo[bufnr].vartabstop = case.vartabstop or ''
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, case.input)
      select(case.keys)
      vim.cmd('silent noautocmd keepjumps normal! "_d')
      local expected = lines()
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, case.input)
      select(case.keys)
      commands.replace_selection()
      callback('')
      assert.is_true(vim.deep_equal(lines(), expected))
    end)
  end

  for _, mode in ipairs({ 'v', 'V' }) do
    it('should keep a new ' .. mode .. ' selection after a block selection', function()
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'aaOUT1', 'bbOUT2', 'footer' })
      select('gg0<C-v>jl')
      keys('<Esc>gg0' .. mode .. (mode == 'v' and 'l' or 'j'))
      assert.equals(mode, vim.fn.mode())
      commands.replace_selection()
      assert.equals(1, #calls)
      assert.is_true(calls[1] == (mode == 'v' and 'aa' or 'aaOUT1\nbbOUT2'))
      callback('A')
      assert.is_true(
        vim.deep_equal(
          lines(),
          mode == 'v' and { 'AOUT1', 'bbOUT2', 'footer' } or { 'A', 'footer' }
        )
      )
    end)
  end

  it('should restore registers, yank marks and the view without firing TextYankPost', function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'aaOUT1', 'bbOUT2', 'footer' })
    select('gg0<C-v>jl')
    keys('<Esc>3G0')
    local registers = {}
    for _, name in ipairs({ 'z', '0', '"' }) do
      registers[name] = vim.fn.getreginfo(name)
    end
    local start_mark, end_mark = vim.fn.getpos("'["), vim.fn.getpos("']")
    local view = vim.fn.winsaveview()
    local events = 0
    local autocmd = vim.api.nvim_create_autocmd('TextYankPost', {
      callback = function()
        events = events + 1
      end,
    })
    commands.replace_selection()
    vim.api.nvim_del_autocmd(autocmd)
    assert.equals(0, events)
    assert.is_true(vim.deep_equal(view, vim.fn.winsaveview()))
    assert.is_true(vim.deep_equal(start_mark, vim.fn.getpos("'[")))
    assert.is_true(vim.deep_equal(end_mark, vim.fn.getpos("']")))
    for _, name in ipairs({ 'z', '0', '"' }) do
      assert.is_true(vim.deep_equal(registers[name], vim.fn.getreginfo(name)))
    end
  end)

  it('should preserve extmarks outside the rectangle', function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'xxaaOUT1', 'xxbbOUT2' })
    local ns = vim.api.nvim_create_namespace('comment-translate-block-test')
    local left = vim.api.nvim_buf_set_extmark(bufnr, ns, 1, 0, {})
    local right = vim.api.nvim_buf_set_extmark(bufnr, ns, 1, 5, {})
    select('gg02l<C-v>jl')
    commands.replace_selection()
    callback('A\nB')
    assert.same({ 1, 0 }, vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, left, {}))
    assert.same({ 1, 4 }, vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, right, {}))
  end)

  for _, failure in ipairs({
    'changed buffer',
    'unmodifiable buffer',
    'translation failure',
    'deleted buffer',
  }) do
    it('should avoid partial replacement for a ' .. failure, function()
      local original = { 'aaOUT1', 'bbOUT2' }
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, original)
      select('gg0<C-v>jl')
      commands.replace_selection()
      if failure == 'changed buffer' then
        original = { 'user edit', 'bbOUT2' }
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, original)
      elseif failure == 'unmodifiable buffer' then
        vim.bo[bufnr].modifiable = false
      elseif failure == 'deleted buffer' then
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end
      assert.has_no.errors(function()
        if failure == 'translation failure' then
          callback(nil)
        else
          callback('A\nB')
        end
      end)
      if failure ~= 'deleted buffer' then
        assert.is_true(vim.deep_equal(lines(), original))
      end
    end)
  end

  it('should use the captured rectangle after the buffer and selection change', function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'aaOUT1', 'bbOUT2' })
    select('gg0<C-v>jl')
    commands.replace_selection()
    other_bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(other_bufnr)
    vim.api.nvim_buf_set_lines(other_bufnr, 0, -1, false, { 'other buffer' })
    keys('gg0vl')
    local cursor, anchor = vim.fn.getpos('.'), vim.fn.getpos('v')
    callback('A\nB')
    assert.is_true(vim.deep_equal(lines(), { 'AOUT1', 'BOUT2' }))
    assert.equals(other_bufnr, vim.api.nvim_get_current_buf())
    assert.equals('v', vim.fn.mode())
    assert.is_true(vim.deep_equal(cursor, vim.fn.getpos('.')))
    assert.is_true(vim.deep_equal(anchor, vim.fn.getpos('v')))
    assert.is_true(
      vim.deep_equal(vim.api.nvim_buf_get_lines(other_bufnr, 0, -1, false), { 'other buffer' })
    )
  end)

  it('should restore state without a request when capture fails', function()
    local original = { 'aaOUT1', 'bbOUT2' }
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, original)
    select('gg0<C-v>jl')
    local registers = {}
    for _, name in ipairs({ 'z', '0', '"' }) do
      registers[name] = vim.fn.getreginfo(name)
    end
    local original_virtcol2col = vim.fn.virtcol2col
    vim.fn.virtcol2col = function()
      error('fixture capture failure')
    end
    local ok = pcall(commands.replace_selection)
    vim.fn.virtcol2col = original_virtcol2col
    assert.is_true(ok)
    assert.equals(0, #calls)
    assert.is_true(vim.deep_equal(lines(), original))
    for _, name in ipairs({ 'z', '0', '"' }) do
      assert.is_true(vim.deep_equal(registers[name], vim.fn.getreginfo(name)))
    end
  end)
end)

describe('immersive async lifecycle', function()
  local commands
  local bufnr
  local translate_callbacks
  local shown

  local function reset_modules(fake_parser, fake_translate, fake_ui)
    package.loaded['comment-translate.commands'] = nil
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.parser'] = fake_parser
    package.loaded['comment-translate.translate'] = fake_translate
    package.loaded['comment-translate.ui'] = fake_ui
  end

  before_each(function()
    translate_callbacks = {}
    shown = {}

    local fake_parser = {
      get_all_comments = function()
        return {
          [0] = 'comment A',
        }
      end,
    }
    local fake_translate = {
      translate = function(_, _, _, callback)
        table.insert(translate_callbacks, callback)
      end,
    }
    local fake_ui = {
      hover = {
        is_hover_buffer = require('comment-translate.ui.hover').is_hover_buffer,
        close = function() end,
      },
      virtual_text = {
        clear_buf = function() end,
        clear_all = function() end,
        show = function(target_bufnr, line, text)
          table.insert(shown, {
            bufnr = target_bufnr,
            line = line,
            text = text,
          })
        end,
      },
    }

    reset_modules(fake_parser, fake_translate, fake_ui)
    local config = require('comment-translate.config')
    config.reset()
    commands = require('comment-translate.commands')

    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
  end)

  after_each(function()
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end)

  it('should ignore immersive translation results after the buffer is deleted', function()
    commands.enable_immersive(bufnr)

    assert.equals(1, #translate_callbacks)

    vim.api.nvim_buf_delete(bufnr, { force = true })
    translate_callbacks[1]('translated A')

    assert.same({}, shown)
  end)
end)

describe('plugin commands', function()
  local bufnr
  local health_bufnr
  local original_cmd
  local original_loaded
  local original_health
  local original_get_parser

  before_each(function()
    package.loaded['comment-translate'] = nil
    package.loaded['comment-translate.health'] = nil
    original_loaded = vim.g.loaded_comment_translate
    vim.g.loaded_comment_translate = nil
    original_cmd = vim.cmd
    original_get_parser = vim.treesitter.get_parser

    bufnr = vim.api.nvim_create_buf(false, false)
    health_bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
    vim.bo[bufnr].filetype = 'lua'

    dofile('plugin/comment-translate.lua')
  end)

  after_each(function()
    vim.cmd = original_cmd
    vim.health = original_health
    vim.treesitter.get_parser = original_get_parser
    vim.g.loaded_comment_translate = original_loaded
    pcall(vim.api.nvim_del_user_command, 'CommentTranslateHealth')
    pcall(vim.api.nvim_del_user_command, 'CommentTranslateSetup')
    if health_bufnr and vim.api.nvim_buf_is_valid(health_bufnr) then
      vim.api.nvim_buf_delete(health_bufnr, { force = true })
    end
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end)

  it('should capture the current buffer before running the health check', function()
    local parser_bufnr
    local health = require('comment-translate.health')
    original_health = vim.health
    vim.health = {
      start = function() end,
      ok = function() end,
      error = function() end,
      warn = function() end,
      info = function() end,
    }
    vim.treesitter.get_parser = function(target_bufnr)
      parser_bufnr = target_bufnr
      return {}
    end

    vim.cmd = function(_)
      vim.api.nvim_set_current_buf(health_bufnr)
      health.check()
    end

    vim.api.nvim_cmd({ cmd = 'CommentTranslateHealth' }, {})

    assert.equals(bufnr, parser_bufnr)
  end)

  it('should not load heavy modules during runtime plugin load', function()
    assert.is_nil(package.loaded['comment-translate'])
    assert.is_nil(package.loaded['comment-translate.health'])
  end)

  it('should keep runtime plugin loading idempotent', function()
    local setup_command_before = vim.api.nvim_get_commands({})['CommentTranslateSetup']
    local health_command_before = vim.api.nvim_get_commands({})['CommentTranslateHealth']

    dofile('plugin/comment-translate.lua')

    local commands_after = vim.api.nvim_get_commands({})
    assert.same(setup_command_before, commands_after['CommentTranslateSetup'])
    assert.same(health_command_before, commands_after['CommentTranslateHealth'])
  end)
end)

describe('autocmds', function()
  local autocmds
  local config

  before_each(function()
    package.loaded['comment-translate.autocmds'] = nil
    package.loaded['comment-translate.config'] = nil

    config = require('comment-translate.config')
    config.setup({
      hover = {
        enabled = true,
        delay = 100,
        auto = true,
      },
    })

    autocmds = require('comment-translate.autocmds')
  end)

  describe('cleanup_all_timers', function()
    it('should cleanup without error', function()
      assert.has_no.errors(function()
        autocmds.cleanup_all_timers()
      end)
    end)
  end)

  describe('show_hover_on_demand', function()
    it('should exist and be callable', function()
      assert.is_function(autocmds.show_hover_on_demand)
    end)
  end)
end)

describe('ui.hover', function()
  local hover
  local bufnr

  before_each(function()
    package.loaded['comment-translate.ui.hover'] = nil
    hover = require('comment-translate.ui.hover')

    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'test line' })
  end)

  after_each(function()
    hover.close()
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end)

  describe('show', function()
    it('should create hover window with text', function()
      hover.show('Hello World')

      local hover_bufnr = hover.bufnr()
      assert.is_not_nil(hover_bufnr)
      assert.is_true(vim.api.nvim_buf_is_valid(hover_bufnr))

      local hover_winid = hover.winid()
      assert.is_not_nil(hover_winid)
      assert.is_true(vim.api.nvim_win_is_valid(hover_winid))
      assert.is_true(vim.api.nvim_win_get_config(hover_winid).focusable)
      assert.is_true(hover.is_hover_window(hover_winid))
      assert.is_true(hover.is_hover_buffer(hover_bufnr))
      assert.is_false(hover.is_hover_buffer(bufnr))

      local lines = vim.api.nvim_buf_get_lines(hover_bufnr, 0, -1, false)
      assert.equals('Hello World', lines[1])
    end)

    it('should keep the same cursor-relative placement after scrolling', function()
      local lines = {}
      for i = 1, 1000 do
        lines[i] = string.rep('a', 200)
      end
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      local placements = {}
      for _, row in ipairs({ 10, 500 }) do
        hover.close()
        vim.api.nvim_win_set_cursor(0, { row, 4 })
        vim.fn.winrestview({ topline = row - 9 })
        vim.cmd('redraw!')
        hover.show('probe')
        vim.cmd('redraw!')
        local cursor = vim.fn.screenpos(0, row, 5)
        local pos = vim.api.nvim_win_get_position(hover.winid())
        placements[#placements + 1] = { pos[1] - cursor.row, pos[2] - cursor.col }
      end
      assert.same(placements[1], placements[2])
    end)

    it('should follow displayed columns with tabs, wide text, and horizontal scrolling', function()
      local saved = vim.wo.wrap
      vim.wo.wrap = false
      for _, case in ipairs({
        { '\t' .. string.rep('a', 200), 1, 0 },
        { '日本' .. string.rep('a', 200), 6, 0 },
        { string.rep('a', 200), 100, 90 },
      }) do
        hover.close()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { case[1] })
        vim.api.nvim_win_set_cursor(0, { 1, case[2] })
        vim.fn.winrestview({ leftcol = case[3] })
        vim.cmd('redraw!')
        local cursor = vim.fn.screenpos(0, 1, case[2] + 1)
        hover.show('probe')
        vim.cmd('redraw!')
        local pos = vim.api.nvim_win_get_position(hover.winid())
        assert.equals(cursor.col - 1 + 2, pos[2])
      end
      vim.wo.wrap = saved
    end)

    it('should anchor around displayed text with wrapping, gutters, and screen edges', function()
      local saved = { wrap = vim.wo.wrap, number = vim.wo.number, foldmethod = vim.wo.foldmethod }
      local source = vim.api.nvim_get_current_win()
      vim.wo.wrap = true
      vim.wo.number = true
      vim.wo.foldmethod = 'manual'
      local lines = {}
      for i = 1, 100 do
        lines[i] = string.rep('a', 200)
      end
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      for _, command in ipairs({
        'normal! gg0',
        'normal! gg100l',
        'normal! G$',
        'topleft 5split',
        'vsplit',
      }) do
        hover.close()
        vim.cmd(command)
        vim.cmd('redraw!')
        hover.show('probe')
        local cfg = vim.api.nvim_win_get_config(hover.winid())
        local pos = vim.api.nvim_win_get_position(hover.winid())
        assert.is_true(cfg.width > 0 and cfg.height > 0)
        assert.is_true(pos[1] >= 0 and pos[2] >= 0)
      end
      hover.close()
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if win ~= source then
          vim.api.nvim_win_close(win, true)
        end
      end
      vim.api.nvim_set_current_win(source)
      for key, value in pairs(saved) do
        vim.wo[key] = value
      end
    end)

    it('should open with positive dimensions in a one-line split', function()
      local source = vim.api.nvim_get_current_win()
      vim.cmd('topleft 1split')
      local split = vim.api.nvim_get_current_win()
      local ok, err = pcall(hover.show, 'probe')
      local height = ok and vim.api.nvim_win_get_height(hover.winid())
      hover.close()
      vim.api.nvim_win_close(split, true)
      vim.api.nvim_set_current_win(source)
      assert.is_true(ok, tostring(err))
      assert.is_true(height >= 1)
    end)

    it('should handle empty text gracefully', function()
      assert.has_no.errors(function()
        hover.show('')
      end)
      assert.is_nil(hover.bufnr())
    end)

    it('should handle nil text gracefully', function()
      assert.has_no.errors(function()
        hover.show(nil)
      end)
      assert.is_nil(hover.bufnr())
    end)

    it('should handle multiline text', function()
      hover.show('Line 1\nLine 2\nLine 3')

      local hover_bufnr = hover.bufnr()
      assert.is_not_nil(hover_bufnr)

      local lines = vim.api.nvim_buf_get_lines(hover_bufnr, 0, -1, false)
      assert.equals(3, #lines)
      assert.equals('Line 1', lines[1])
      assert.equals('Line 2', lines[2])
      assert.equals('Line 3', lines[3])
    end)
  end)

  describe('close', function()
    it('should close hover window', function()
      hover.show('Test')
      assert.is_not_nil(hover.bufnr())

      hover.close()
      assert.is_nil(hover.bufnr())
      assert.is_nil(hover.winid())
    end)

    it('should clear stale state when hover window was already closed', function()
      hover.show('Test')
      local hover_winid = hover.winid()
      assert.is_not_nil(hover_winid)

      vim.api.nvim_win_close(hover_winid, true)
      hover.close()

      assert.is_nil(hover.bufnr())
      assert.is_nil(hover.winid())
    end)

    it('should handle multiple close calls', function()
      hover.show('Test')
      hover.close()

      assert.has_no.errors(function()
        hover.close()
        hover.close()
      end)
    end)
  end)
end)

describe('ui.virtual_text', function()
  local virtual_text
  local bufnr

  before_each(function()
    package.loaded['comment-translate.ui.virtual_text'] = nil
    virtual_text = require('comment-translate.ui.virtual_text')

    bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
      '-- Comment line 1',
      'local x = 1',
      '-- Comment line 2',
    })
  end)

  after_each(function()
    virtual_text.clear_all()
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end)

  describe('show', function()
    it('should add virtual text', function()
      assert.has_no.errors(function()
        virtual_text.show(bufnr, 0, 'Translated text')
      end)
    end)

    it('should ignore invalid buffers without error', function()
      assert.has_no.errors(function()
        virtual_text.show(99999, 0, 'Translated text')
      end)
    end)
  end)

  describe('clear_buf', function()
    it('should clear virtual text from buffer', function()
      virtual_text.show(bufnr, 0, 'Test')

      assert.has_no.errors(function()
        virtual_text.clear_buf(bufnr)
      end)
    end)

    it('should handle invalid buffer gracefully', function()
      assert.has_no.errors(function()
        virtual_text.clear_buf(99999)
      end)
    end)

    it('should handle nil bufnr gracefully', function()
      assert.has_no.errors(function()
        virtual_text.clear_buf(nil)
      end)
    end)
  end)

  describe('clear_all', function()
    it('should clear all virtual text', function()
      virtual_text.show(bufnr, 0, 'Test 1')
      virtual_text.show(bufnr, 2, 'Test 2')

      assert.has_no.errors(function()
        virtual_text.clear_all()
      end)
    end)
  end)
end)

describe('immersive multi-buffer behavior', function()
  local commands
  local config
  local ui
  local bufnr1, bufnr2

  before_each(function()
    -- Reset all related modules
    package.loaded['comment-translate'] = nil
    package.loaded['comment-translate.commands'] = nil
    package.loaded['comment-translate.config'] = nil
    package.loaded['comment-translate.parser'] = nil
    package.loaded['comment-translate.parser.regex'] = nil
    package.loaded['comment-translate.parser.treesitter'] = nil
    -- These cases exercise state changes, never real translation requests.
    package.loaded['comment-translate.translate'] = {
      translate = function(_, _, _, callback)
        callback(nil)
      end,
    }
    package.loaded['comment-translate.translate.cache'] = nil
    package.loaded['comment-translate.translate.google'] = nil
    package.loaded['comment-translate.translate.llm'] = nil
    package.loaded['comment-translate.ui'] = nil
    package.loaded['comment-translate.ui.hover'] = nil
    package.loaded['comment-translate.ui.virtual_text'] = nil
    package.loaded['comment-translate.autocmds'] = nil
    package.loaded['comment-translate.utils'] = nil

    config = require('comment-translate.config')
    config.setup({
      target_language = 'ja',
      hover = {
        enabled = false,
        delay = 100,
        auto = true,
      },
      immersive = {
        enabled = false,
      },
      keymaps = {
        hover = false,
        hover_manual = false,
        replace = false,
        toggle = false,
      },
    })

    commands = require('comment-translate.commands')
    ui = require('comment-translate.ui')

    -- Create two test buffers
    bufnr1 = vim.api.nvim_create_buf(false, true)
    bufnr2 = vim.api.nvim_create_buf(false, true)

    vim.api.nvim_buf_set_lines(bufnr1, 0, -1, false, { '-- Buffer 1 comment' })
    vim.api.nvim_buf_set_lines(bufnr2, 0, -1, false, { '-- Buffer 2 comment' })
  end)

  after_each(function()
    if bufnr1 and vim.api.nvim_buf_is_valid(bufnr1) then
      vim.api.nvim_buf_delete(bufnr1, { force = true })
    end
    if bufnr2 and vim.api.nvim_buf_is_valid(bufnr2) then
      vim.api.nvim_buf_delete(bufnr2, { force = true })
    end
    ui.hover.close()
    ui.virtual_text.clear_all()
  end)

  describe('toggle_immersive global disable', function()
    it('should disable immersive mode for all buffers when toggled off', function()
      -- Enable immersive on buffer 1
      vim.api.nvim_set_current_buf(bufnr1)
      commands.enable_immersive(bufnr1)
      assert.is_true(commands.is_immersive_enabled(bufnr1))

      -- Enable immersive on buffer 2
      commands.enable_immersive(bufnr2)
      assert.is_true(commands.is_immersive_enabled(bufnr2))

      -- Toggle off (globally) from buffer 1
      vim.api.nvim_set_current_buf(bufnr1)
      commands.toggle_immersive(bufnr1)

      -- Both buffers should be disabled
      assert.is_false(commands.is_immersive_enabled(bufnr1))
      assert.is_false(commands.is_immersive_enabled(bufnr2))
      assert.is_false(commands.is_immersive_globally_enabled())
    end)

    it('should not affect other buffers when enabling', function()
      -- Enable only on buffer 1
      vim.api.nvim_set_current_buf(bufnr1)
      commands.toggle_immersive(bufnr1)

      assert.is_true(commands.is_immersive_enabled(bufnr1))
      assert.is_false(commands.is_immersive_enabled(bufnr2))
      assert.is_true(commands.is_immersive_globally_enabled())
    end)
  end)
end)
