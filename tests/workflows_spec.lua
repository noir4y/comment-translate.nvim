describe('public translation workflows', function()
  local api = vim.api
  local original_job, original_notify = package.loaded['plenary.job'], vim.notify
  local translate, send
  local buf, attempts, jobs, failed

  local function configure(options)
    require('comment-translate').setup(vim.tbl_extend('force', {
      target_language = 'ja',
      cache = { enabled = false },
    }, options or {}))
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

  local function keys(input)
    api.nvim_feedkeys(api.nvim_replace_termcodes(input, true, false, true), 'xt', false)
  end

  before_each(function()
    attempts, jobs, failed = {}, {}, false
    package.loaded['plenary.job'] = {
      new = function(_, opts)
        return {
          start = function()
            jobs[#jobs + 1] = opts
          end,
        }
      end,
    }
    translate = require('comment-translate.translate')
    send = translate.translate
    translate.translate = function(text, ...)
      attempts[#attempts + 1] = text or false
      return send(text, ...)
    end
    vim.notify = function(message, level)
      if level == vim.log.levels.ERROR or message:find('hover error', 1, true) then
        failed = message
      end
    end

    buf = api.nvim_create_buf(false, true)
    api.nvim_set_current_buf(buf)
    vim.bo[buf].filetype = 'lua'
    vim.bo[buf].commentstring = '-- %s'
    api.nvim_buf_set_lines(buf, 0, -1, false, { '-- first', 'local x = "middle"', '-- last' })
    api.nvim_win_set_cursor(0, { 1, 3 })
  end)

  after_each(function()
    configure({ hover = { enabled = false } })
    require('comment-translate.ui.hover').close()
    api.nvim_buf_delete(buf, { force = true })
    package.loaded['plenary.job'], translate.translate, vim.notify =
      original_job, send, original_notify
  end)

  local function idle(expected_error)
    assert.equals(0, #attempts, 'Unexpected translation attempts')
    assert.equals(0, #jobs, 'Unexpected HTTP requests')
    assert.is_true(failed == (expected_error or false), 'Unexpected translation error')
  end

  local function requested(text)
    assert.equals(1, #attempts, 'Translation attempts')
    assert.is_true(attempts[1] == text, 'Translation body or order')
    assert.equals(1, #jobs, 'HTTP requests')
  end

  local function finish(text, result, provider)
    requested(text)
    local opts = jobs[1]
    attempts, jobs = {}, {}
    assert.is_true(
      opts.command == 'curl' and vim.deep_equal(opts.args, { '--disable', '--config', '-' })
    )
    local data, urls = {}, {}
    for line in opts.writer:gmatch('[^\n]+') do
      if line:match('^%s*data') then
        data[#data + 1] = line
      elseif line:match('^%s*url') then
        urls[#urls + 1] = line
      end
    end
    local response
    if provider == 'ollama' then
      assert.is_true(vim.deep_equal(urls, { 'url = "http://localhost:11434/api/chat"' }))
      assert.equals(1, #data)
      local valid, body = pcall(function()
        return vim.json.decode(vim.json.decode(data[1]:match('^data%-raw = (.+)$')))
      end)
      assert.is_true(valid)
      assert.is_true(vim.deep_equal(body, {
        model = 'fixture',
        messages = {
          { role = 'system', content = 'translate' },
          {
            role = 'user',
            content = 'Translate the following text from auto to ja. Return only translated text.\n\n'
              .. text,
          },
        },
        stream = false,
        options = { temperature = 0 },
      }))
      response = { message = { content = result } }
    else
      assert.is_true(vim.deep_equal(urls, {
        'url = "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=ja&dt=t"',
      }))
      assert.is_true(
        vim.deep_equal(data, { 'data-urlencode = "q=' .. text:gsub('\n', '\\n') .. '"' })
      )
      response = { { { result } } }
    end
    opts.on_exit({
      result = function()
        return { vim.json.encode(response) }
      end,
    }, 0)
    flush()
  end

  local function popup(expected)
    local popups = {}
    for _, win in ipairs(api.nvim_list_wins()) do
      if api.nvim_win_get_config(win).relative ~= '' then
        popups[#popups + 1] = api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false)
      end
    end
    assert.is_true(vim.deep_equal(popups, expected and { { expected } } or {}), 'Popup contents')
    idle()
  end

  local function inline(expected)
    local actual = {}
    for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
      local chunks = mark[4].virt_text
      if chunks then
        local text = {}
        for _, chunk in ipairs(chunks) do
          text[#text + 1] = chunk[1]
        end
        actual[#actual + 1] = { mark[2], table.concat(text) }
      end
    end
    assert.is_true(vim.deep_equal(actual, expected), 'Inline text and rows')
    idle()
  end

  local function hold(event)
    local new_timer, dispatch = vim.uv.new_timer
    vim.uv.new_timer = function()
      return {
        start = function(_, _, _, callback)
          dispatch = callback
        end,
        stop = function() end,
        close = function() end,
      }
    end
    local ok = pcall(api.nvim_exec_autocmds, event or 'CursorHold', { buffer = buf })
    vim.uv.new_timer = new_timer
    assert.is_true(ok and type(dispatch) == 'function')
    idle()
    return dispatch
  end

  it('checks the first refresh after clearing a parser used before setup', function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first', '-- second' })
    api.nvim_win_set_cursor(0, { 1, 7 })
    assert(vim.treesitter.get_parser(buf, 'lua'))
    local refreshed = false
    api.nvim_create_autocmd('FileType', {
      buffer = buf,
      once = true,
      callback = function()
        vim.cmd.CommentTranslateHover()
        refreshed = true
      end,
    })
    configure()
    vim.bo[buf].filetype = ''
    assert.is_true(refreshed)
    popup(nil)
    vim.cmd.CommentTranslateHover()
    popup(nil)
    keys('<Leader>tt')
    finish('second', 'new')
    inline({ { 1, ' → new' } })
  end)

  for _, change in ipairs({ 'none', 'move', 'edit' }) do
    it('checks automatic hover before dispatch, change=' .. change, function()
      configure()
      local dispatch = hold()
      if change == 'move' then
        keys('2j')
        api.nvim_exec_autocmds('CursorMoved', { buffer = buf })
      elseif change == 'edit' then
        api.nvim_buf_set_lines(buf, 2, 3, false, { '-- edited' })
      end
      dispatch()
      flush()
      if change == 'none' then
        finish('first', 'one')
        popup('one')
      else
        popup(nil)
      end
    end)
  end

  for _, mapping in ipairs({ '<Leader>th', '<Leader>tc' }) do
    it('keeps the neighboring comment reachable with strings disabled via ' .. mapping, function()
      configure({ hover = { auto = false }, targets = { string = false } })
      keys('j0fm' .. mapping)
      popup(nil)
      keys('j0w' .. mapping)
      finish('last', 'two')
      popup('two')
    end)
  end

  local function python_comments()
    configure()
    vim.bo[buf].filetype = 'python'
    vim.bo[buf].commentstring = ''
    api.nvim_buf_set_lines(buf, 0, -1, false, { '# define FIRST 1 // current', '# define LAST 2' })
    api.nvim_win_set_cursor(0, { 1, 21 })
  end

  it('cancels a hover timer when the filetype changes before dispatch', function()
    python_comments()
    local dispatch = hold()
    vim.cmd('noautocmd setlocal filetype=c')
    dispatch()
    flush()
    popup(nil)
    vim.cmd.CommentTranslateHover()
    finish('current', 'new')
    popup('new')
  end)

  for _, entry in ipairs({ 'CursorHold', '<Leader>th', '<Leader>tc', '<Leader>tt' }) do
    it('checks the filetype before starting the HTTP job for ' .. entry, function()
      python_comments()
      local fake = package.loaded['plenary.job']
      local new = fake.new
      function fake:new(opts)
        vim.bo[buf].filetype = 'c'
        return new(self, opts)
      end
      if entry == 'CursorHold' then
        local dispatch = hold()
        dispatch()
      else
        keys(entry)
      end
      flush()
      assert.equals(1, #attempts)
      assert.is_true(attempts[1] == 'define FIRST 1 // current')
      assert.equals(0, #jobs)
      fake.new = new
      attempts = {}
      vim.cmd.CommentTranslateHover()
      finish('current', 'new')
      popup('new')
    end)
  end

  for _, entry in ipairs({ 'CursorHold', 'CursorHoldI', '<Leader>th', '<Leader>tc' }) do
    it('discards a pending ' .. entry .. ' and refreshes with the new filetype', function()
      python_comments()
      if entry == 'CursorHold' or entry == 'CursorHoldI' then
        local dispatch = hold(entry)
        dispatch()
        flush()
      else
        keys(entry)
      end
      requested('define FIRST 1 // current')
      vim.bo[buf].filetype = 'c'
      finish('define FIRST 1 // current', 'late')
      popup(nil)

      vim.cmd.CommentTranslateHover()
      finish('current', 'new')
      popup('new')
    end)
  end

  for _, event in ipairs({ 'FileType', 'WinNew' }) do
    it('discards a hover if ' .. event .. ' changes the source filetype during display', function()
      python_comments()
      vim.cmd.CommentTranslateHover()
      api.nvim_create_autocmd(event, {
        pattern = event == 'FileType' and 'markdown' or '*',
        once = true,
        callback = function()
          vim.bo[buf].filetype = 'c'
        end,
      })
      finish('define FIRST 1 // current', 'late')
      assert.equals('c', vim.bo[buf].filetype)
      popup(nil)
    end)
  end

  it('stops a pending batch and refreshes only comments in the new filetype', function()
    python_comments()
    keys('<Leader>tt')
    requested('define FIRST 1 // current')
    vim.bo[buf].filetype = 'c'
    finish('define FIRST 1 // current', 'late')
    inline({})

    vim.cmd.CommentTranslateUpdate()
    finish('current', 'new')
    inline({ { 0, ' → new' } })
  end)

  it('does not resume a pending batch when the original filetype returns', function()
    python_comments()
    keys('<Leader>tt')
    vim.bo[buf].filetype = 'c'
    vim.bo[buf].filetype = 'python'
    finish('define FIRST 1 // current', 'late')
    inline({})
  end)

  for _, timing in ipairs({ 'during', 'after' }) do
    it(
      'drops a reply ' .. timing .. ' an earlier FileType handler that restores the filetype',
      function()
        api.nvim_create_autocmd('FileType', {
          pattern = 'c',
          once = true,
          callback = function()
            vim.bo[buf].filetype = 'python'
            if timing == 'during' then
              finish('define FIRST 1 // current', 'late')
            end
          end,
        })
        python_comments()
        keys('<Leader>tt')
        vim.bo[buf].filetype = 'c'
        if timing == 'after' then
          finish('define FIRST 1 // current', 'late')
        else
          vim.wait(50, function()
            return #jobs > 0
          end, 1)
        end
        inline({})
      end
    )
  end

  it('keeps a fresh hover started by the handler that restored the filetype', function()
    api.nvim_create_autocmd('FileType', {
      pattern = 'c',
      once = true,
      callback = function()
        vim.bo[buf].filetype = 'python'
        vim.cmd.CommentTranslateHover()
      end,
    })
    python_comments()
    vim.bo[buf].filetype = 'c'
    finish('define FIRST 1 // current', 'new')
    popup('new')
  end)

  it('cancels each batch across repeated filetype redirects', function()
    local id = api.nvim_create_autocmd('FileType', {
      pattern = 'c',
      callback = function()
        vim.cmd('noautocmd setlocal filetype=python')
        vim.bo[buf].commentstring = ''
      end,
    })
    python_comments()
    keys('<Leader>tt')
    vim.bo[buf].filetype = 'c'
    finish('define FIRST 1 // current', 'late')
    inline({})
    vim.cmd.CommentTranslateUpdate()
    vim.bo[buf].filetype = 'c'
    api.nvim_del_autocmd(id)
    finish('define FIRST 1 // current', 'late')
    inline({})
  end)

  it('keeps a fresh hover started inside a nested FileType event', function()
    api.nvim_create_autocmd('FileType', {
      pattern = 'c',
      once = true,
      callback = function()
        vim.bo[buf].filetype = 'ruby'
      end,
    })
    api.nvim_create_autocmd('FileType', {
      pattern = 'ruby',
      once = true,
      callback = function()
        vim.cmd.CommentTranslateHover()
      end,
    })
    python_comments()
    vim.bo[buf].filetype = 'c'
    finish('define FIRST 1 // current', 'new')
    popup('new')
  end)

  it('uses fallback on refresh after clearing the filetype', function()
    configure()
    vim.bo[buf].filetype = 'lua'
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first', '-- second' })
    api.nvim_win_set_cursor(0, { 1, 7 })
    keys('<Leader>tt')
    vim.bo[buf].filetype = ''
    finish('first', 'late')
    inline({})
    vim.cmd.CommentTranslateHover()
    popup(nil)
    vim.cmd.CommentTranslateUpdate()
    finish('second', 'new')
    inline({ { 1, ' → new' } })
  end)

  it('distinguishes a highlighter retained during hover delay from a restart', function()
    configure()
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first', '-- second' })
    api.nvim_win_set_cursor(0, { 1, 7 })
    local dispatch = hold()
    vim.treesitter.start(buf, 'lua')
    vim.cmd('noautocmd setlocal filetype=')
    dispatch()
    flush()
    popup(nil)
    vim.cmd.CommentTranslateHover()
    popup(nil)
    keys('<Leader>tt')
    finish('second', 'new')
    inline({ { 1, ' → new' } })

    vim.treesitter.stop(buf)
    vim.treesitter.start(buf, 'lua')
    vim.cmd.CommentTranslateHover()
    finish('first', 'current')
    popup('current')
  end)

  it('forgets the parser used by CursorMoved before the first request', function()
    configure()
    vim.bo[buf].filetype = 'c'
    vim.bo[buf].commentstring = ''
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1;// first', '// second' })
    api.nvim_win_set_cursor(0, { 1, 6 })
    local defer, check = vim.defer_fn
    vim.defer_fn = function(callback)
      check = callback
    end
    local ok = pcall(api.nvim_exec_autocmds, 'CursorMoved', { buffer = buf })
    vim.defer_fn = defer
    assert.is_true(ok and type(check) == 'function')
    check()
    vim.bo[buf].filetype = ''
    hold()()
    flush()
    popup(nil)
    keys('<Leader>tt')
    finish('second', 'new')
    inline({ { 1, ' → new' } })
  end)

  it('keeps the selected highlighter when another caller looks up a different parser', function()
    configure({ targets = { string = false } })
    api.nvim_buf_set_lines(buf, 0, -1, false, { '-- first', 'value = [[', 'x=1;// hidden', ']]' })
    api.nvim_win_set_cursor(0, { 1, 3 })
    vim.cmd.CommentTranslateHover()
    vim.bo[buf].filetype = ''
    vim.treesitter.stop(buf)
    vim.treesitter.start(buf, 'lua')
    assert(vim.treesitter.get_parser(buf, 'c'))
    finish('first', 'late')
    popup(nil)
    api.nvim_win_set_cursor(0, { 3, 7 })
    hold()()
    flush()
    popup(nil)
    keys('<Leader>tt')
    finish('first', 'new')
    inline({ { 0, ' → new' } })
  end)

  it('rejects a comment found only inside a retained Markdown table cell', function()
    configure()
    local query = vim.treesitter.query
    local get = query.get
    query.get = function(lang, name)
      if lang == 'markdown' and name == 'injections' then
        return query.parse(lang, '')
      end
      return get(lang, name)
    end
    vim.bo[buf].filetype = 'markdown'
    vim.bo[buf].commentstring = ''
    api.nvim_buf_set_lines(buf, 0, -1, false, { '| a | b |', '|---|---|', '|# first|second|' })
    api.nvim_win_set_cursor(0, { 3, 4 })
    local ok = pcall(vim.cmd.CommentTranslateHover)
    query.get = get
    assert.is_true(ok)
    vim.bo[buf].filetype = ''
    finish('first', 'late')
    popup(nil)
    hold()()
    flush()
    popup(nil)
    keys('<Leader>tt')
    inline({})
  end)

  for _, check in ipairs({ 'hover', 'scheduled check' }) do
    it('keeps a filetype change observed by ' .. check .. ' while leaving FileType', function()
      configure()
      vim.bo[buf].filetype = 'python'
      api.nvim_create_autocmd('FileType', {
        buffer = buf,
        once = true,
        callback = function()
          vim.cmd.CommentTranslateToggle()
        end,
      })
      vim.bo[buf].filetype = 'lua'
      requested('first')
      vim.cmd('noautocmd setlocal filetype=c')
      if check == 'hover' then
        vim.cmd.CommentTranslateHover()
      else
        flush()
      end
      vim.bo[buf].filetype = 'lua'
      finish('first', 'late')
      inline({})
    end)
  end

  local function untyped_buffer()
    local old = buf
    buf = api.nvim_create_buf(false, true)
    api.nvim_set_current_buf(buf)
    api.nvim_buf_delete(old, { force = true })
  end

  it('skips empty SQL block comments before and after clearing filetype', function()
    configure({ targets = { string = false } })
    untyped_buffer()
    vim.bo[buf].filetype = 'sql'
    vim.bo[buf].commentstring = ''
    api.nvim_buf_set_lines(buf, 0, -1, false, { '/**/', '/* */', 'SELECT 1;' })
    for _, filetype in ipairs({ 'sql', '' }) do
      vim.bo[buf].filetype = filetype
      for row = 1, 2 do
        api.nvim_win_set_cursor(0, { row, 2 })
        vim.cmd.CommentTranslateHover()
        flush()
        popup(nil)
      end
    end
  end)

  it('accepts a SQL block comment when both parsers agree after clearing filetype', function()
    configure({ targets = { string = false } })
    untyped_buffer()
    vim.bo[buf].filetype = 'sql'
    vim.bo[buf].commentstring = ''
    api.nvim_buf_set_lines(buf, 0, -1, false, { '/* first */', 'SELECT 1;' })
    api.nvim_win_set_cursor(0, { 1, 4 })
    vim.cmd.CommentTranslateHover()
    vim.bo[buf].filetype = ''
    finish('first', 'late')
    popup(nil)
    vim.cmd.CommentTranslateHover()
    finish('first', 'fresh')
    popup('fresh')
  end)

  for _, pending in ipairs({ false, true }) do
    it(
      'checks the first filetype cleared by an earlier handler, pending=' .. tostring(pending),
      function()
        api.nvim_create_autocmd('FileType', {
          pattern = 'lua',
          once = true,
          callback = function(event)
            assert(vim.treesitter.get_parser(event.buf, 'lua'))
            vim.bo[event.buf].filetype = ''
          end,
        })
        configure()
        untyped_buffer()
        vim.bo[buf].commentstring = '-- %s'
        api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first', '-- second' })
        if pending then
          api.nvim_win_set_cursor(0, { 2, 4 })
          vim.cmd.CommentTranslateHover()
          requested('second')
        end
        vim.bo[buf].filetype = 'lua'
        assert.equals('', vim.bo[buf].filetype)
        if pending then
          finish('second', 'late')
          popup(nil)
        end
        api.nvim_win_set_cursor(0, { 1, 7 })
        vim.cmd.CommentTranslateHover()
        popup(nil)
        keys('<Leader>tt')
        finish('second', 'new')
        inline({ { 1, ' → new' } })
      end
    )
  end

  for _, timing in ipairs({ 'during clear', 'after clear', 'after restart' }) do
    it('refreshes in an earlier FileType handler, ' .. timing, function()
      local restart = timing == 'after restart'
      api.nvim_create_autocmd('FileType', {
        pattern = 'lua',
        once = true,
        callback = function(event)
          assert(vim.treesitter.get_parser(event.buf, 'lua'))
          vim.bo[event.buf].filetype = ''
          if restart then
            vim.treesitter.stop(event.buf)
            vim.treesitter.start(event.buf, 'lua')
          end
          if timing ~= 'during clear' then
            vim.cmd.CommentTranslateToggle()
          end
        end,
      })
      if timing == 'during clear' then
        api.nvim_create_autocmd('FileType', {
          once = true,
          callback = function(event)
            if event.match == '' then
              vim.cmd.CommentTranslateToggle()
            end
          end,
        })
      end
      configure()
      untyped_buffer()
      vim.bo[buf].commentstring = '-- %s'
      api.nvim_buf_set_lines(buf, 0, -1, false, { '-- first', 'x=1-- second' })
      vim.bo[buf].filetype = 'lua'
      flush()
      finish('first', 'one')
      if restart then
        finish('second', 'two')
        inline({ { 0, ' → one' }, { 1, ' → two' } })
      else
        inline({ { 0, ' → one' } })
      end
      api.nvim_win_set_cursor(0, { 2, 7 })
      vim.cmd.CommentTranslateHover()
      if restart then
        finish('second', 'new')
        popup('new')
      else
        popup(nil)
      end
    end)
  end

  it('drops a deferred manual hover if the cursor moves before classification', function()
    api.nvim_create_autocmd('FileType', {
      pattern = 'lua',
      once = true,
      callback = function(event)
        vim.bo[event.buf].filetype = ''
        vim.cmd.CommentTranslateHover()
      end,
    })
    configure()
    untyped_buffer()
    vim.bo[buf].commentstring = '-- %s'
    api.nvim_buf_set_lines(buf, 0, -1, false, { '-- first', '-- second' })
    api.nvim_win_set_cursor(0, { 1, 4 })
    vim.bo[buf].filetype = 'lua'
    api.nvim_win_set_cursor(0, { 2, 4 })
    flush()
    popup(nil)
    vim.cmd.CommentTranslateHover()
    finish('second', 'fresh')
    popup('fresh')
  end)

  it('checks the latest clear after an explicit restart and another redirect', function()
    local restart = true
    local id = api.nvim_create_autocmd('FileType', {
      pattern = 'c',
      nested = true,
      callback = function(event)
        assert(vim.treesitter.get_parser(event.buf, 'c'))
        vim.bo[event.buf].filetype = ''
        vim.bo[event.buf].filetype = ''
        if restart then
          vim.treesitter.stop(event.buf)
          vim.treesitter.start(event.buf, 'c')
        end
      end,
    })
    configure()
    untyped_buffer()
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1;// first', '// second' })
    api.nvim_win_set_cursor(0, { 1, 9 })
    vim.bo[buf].filetype = 'c'
    vim.cmd.CommentTranslateHover()
    requested('first')
    restart = false
    vim.bo[buf].filetype = 'c'
    api.nvim_del_autocmd(id)
    finish('first', 'late')
    popup(nil)
    vim.cmd.CommentTranslateHover()
    popup(nil)
    keys('<Leader>tt')
    finish('second', 'new')
    inline({ { 1, ' → new' } })
  end)

  for _, initial in ipairs({
    'typed',
    'untyped',
    'empty assignment',
    'User',
    'replay',
    'nested replay',
    'late hover',
  }) do
    it('keeps a parser restarted inside the clear handler after ' .. initial, function()
      if initial ~= 'typed' then
        untyped_buffer()
      end
      if initial == 'User' then
        api.nvim_create_autocmd('User', {
          pattern = 'TestHover',
          once = true,
          callback = function()
            vim.cmd.CommentTranslateHover()
          end,
        })
      elseif initial == 'late hover' then
        api.nvim_create_autocmd('FileType', {
          pattern = 'text',
          once = true,
          nested = true,
          callback = function()
            vim.bo[buf].filetype = 'c'
          end,
        })
      end
      local clearing = false
      api.nvim_create_autocmd('FileType', {
        pattern = 'c',
        nested = true,
        once = true,
        callback = function(event)
          clearing = true
          assert(vim.treesitter.get_parser(event.buf, 'c'))
          vim.bo[event.buf].filetype = ''
          if initial == 'replay' then
            vim.cmd('doautocmd FileType')
          end
        end,
      })
      api.nvim_create_autocmd('FileType', {
        buffer = buf,
        nested = true,
        callback = function(event)
          if not clearing or event.match ~= '' then
            return
          end
          if initial == 'User' then
            api.nvim_exec_autocmds('User', { pattern = 'TestHover' })
          else
            vim.cmd.CommentTranslateHover()
          end
          vim.treesitter.stop(buf)
          vim.treesitter.start(buf, 'lua')
          assert(vim.treesitter.get_parser(buf, 'c'))
          if initial == 'nested replay' then
            clearing = false
            vim.cmd('doautocmd FileType')
          end
          return true
        end,
      })
      configure({ targets = { string = false } })
      vim.bo[buf].commentstring = ''
      api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first', 'value = [[', '// hidden', ']]' })
      api.nvim_win_set_cursor(0, { 3, 4 })
      if initial == 'empty assignment' then
        api.nvim_create_autocmd('BufEnter', {
          buffer = buf,
          nested = true,
          once = true,
          callback = function()
            vim.bo[buf].filetype = ''
            vim.bo[buf].filetype = 'c'
          end,
        })
        api.nvim_exec_autocmds('BufEnter', { buffer = buf })
      elseif initial == 'late hover' then
        api.nvim_create_autocmd('FileType', {
          pattern = 'c',
          once = true,
          callback = function()
            vim.cmd.CommentTranslateHover()
          end,
        })
        vim.bo[buf].filetype = 'text'
      else
        vim.bo[buf].filetype = 'c'
      end
      flush()
      popup(nil)
      vim.cmd.CommentTranslateHover()
      popup(nil)
      keys('<Leader>tt')
      finish('first', 'new')
      inline({ { 0, ' → new' } })
      api.nvim_win_set_cursor(0, { 1, 7 })
      vim.cmd.CommentTranslateHover()
      finish('first', 'fresh')
      popup('fresh')
    end)
  end

  it('does not reuse an earlier empty assignment across a nested clear', function()
    local old = buf
    buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1;// first', '// second' })
    api.nvim_create_autocmd('FileType', {
      pattern = 'c',
      once = true,
      callback = function(event)
        vim.treesitter.start(event.buf, 'c')
        vim.bo[event.buf].filetype = ''
      end,
    })
    api.nvim_create_autocmd('BufEnter', {
      buffer = buf,
      nested = true,
      once = true,
      callback = function()
        vim.bo[buf].filetype = ''
        vim.bo[buf].filetype = 'c'
      end,
    })
    configure()
    api.nvim_set_current_buf(buf)
    api.nvim_buf_delete(old, { force = true })
    api.nvim_win_set_cursor(0, { 1, 9 })
    vim.cmd.CommentTranslateHover()
    popup(nil)
    keys('<Leader>tt')
    finish('second', 'new')
    inline({ { 1, ' → new' } })
  end)

  for _, outer in ipairs({ 'BufEnter', 'FileType', 'separate FileType handlers', 'wildcards' }) do
    it('isolates successive clears inside ' .. outer, function()
      local wildcard = outer == 'wildcards'
      if outer == 'BufEnter' then
        untyped_buffer()
      end
      api.nvim_buf_set_lines(buf, 0, -1, false, { 'value = [[', 'x=1;// hidden', ']]' })
      api.nvim_win_set_cursor(0, { 2, 7 })
      api.nvim_create_autocmd('FileType', {
        pattern = wildcard and '*' or 'c',
        callback = function(event)
          if event.match ~= 'c' then
            return
          end
          vim.treesitter.start(event.buf, 'c')
          vim.bo[event.buf].filetype = ''
          assert(vim.treesitter.get_parser(event.buf, 'lua'))
          return true
        end,
      })
      local separate = wildcard or outer == 'separate FileType handlers'
      local function register_clear()
        api.nvim_create_autocmd(outer == 'BufEnter' and 'BufEnter' or 'FileType', {
          pattern = (wildcard or outer == 'BufEnter') and '*' or 'text',
          nested = true,
          callback = function(event)
            if wildcard and event.match ~= 'text' then
              return
            end
            vim.bo[buf].filetype = ''
            if not separate then
              vim.bo[buf].filetype = 'c'
            end
            return true
          end,
        })
      end
      if not separate then
        register_clear()
      end
      configure({ targets = { string = false } })
      if separate then
        register_clear()
        vim.bo[buf].filetype = 'text'
        vim.bo[buf].filetype = 'c'
      elseif outer == 'FileType' then
        vim.bo[buf].filetype = 'text'
      else
        api.nvim_create_autocmd('FileType', {
          buffer = buf,
          once = true,
          callback = function(event)
            assert.equals('', event.match)
            vim.cmd.CommentTranslateHover()
          end,
        })
        api.nvim_exec_autocmds('BufEnter', { buffer = buf })
      end
      flush()
      popup(nil)
      vim.cmd.CommentTranslateHover()
      popup(nil)
      keys('<Leader>tt')
      flush()
      inline({})
    end)
  end

  for _, variant in ipairs({ 'inside', 'replay', 'other', 'other with replay' }) do
    it('keeps nested clears scoped to their source ' .. variant, function()
      untyped_buffer()
      local other, replaying
      local inside = variant == 'inside'
      if variant == 'other' or variant == 'other with replay' then
        other = api.nvim_create_buf(false, true)
        api.nvim_create_autocmd('FileType', {
          buffer = other,
          once = true,
          nested = true,
          callback = function()
            vim.bo[buf].filetype = ''
          end,
        })
      end
      api.nvim_create_autocmd('FileType', {
        pattern = 'c',
        once = true,
        nested = true,
        callback = function()
          if replaying then
            return
          end
          assert(vim.treesitter.get_parser(buf, 'c'))
          if other then
            vim.bo[other].filetype = 'text'
            if variant == 'other with replay' then
              vim.cmd('doautocmd FileType text')
            end
          else
            vim.bo[buf].filetype = ''
          end
          if variant == 'replay' then
            replaying = true
            vim.cmd('doautocmd FileType c')
          end
        end,
      })
      if inside then
        api.nvim_create_autocmd('FileType', {
          buffer = buf,
          once = true,
          nested = true,
          callback = function(event)
            if replaying then
              return
            end
            replaying = true
            assert.equals('', event.match)
            vim.cmd('doautocmd FileType')
            vim.treesitter.stop(buf)
            vim.treesitter.start(buf, 'lua')
            assert(vim.treesitter.get_parser(buf, 'c'))
          end,
        })
      end
      configure({ targets = { string = false } })
      vim.bo[buf].commentstring = ''
      local lines = inside and { 'value = [[', '// hidden', ']]' } or { 'x=1;// hidden' }
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      api.nvim_win_set_cursor(0, inside and { 2, 4 } or { 1, 8 })
      vim.bo[buf].filetype = 'c'
      assert.equals('', vim.bo[buf].filetype)
      if other then
        api.nvim_buf_delete(other, { force = true })
      end
      vim.cmd.CommentTranslateHover()
      popup(nil)
      keys('<Leader>tt')
      flush()
      inline({})
    end)
  end

  it('keeps an explicit parser when BufEnter assigns the same empty filetype', function()
    local old = buf
    buf = api.nvim_create_buf(false, true)
    vim.bo[buf].commentstring = '-- %s'
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first' })
    assert(vim.treesitter.get_parser(buf, 'lua'))
    api.nvim_create_autocmd('BufEnter', {
      buffer = buf,
      once = true,
      callback = function()
        vim.bo[buf].filetype = ''
      end,
    })
    api.nvim_buf_set_lines(old, 0, -1, false, { '' })
    configure({ immersive = { enabled = true } })
    idle()
    api.nvim_set_current_buf(buf)
    api.nvim_buf_delete(old, { force = true })
    flush()
    finish('first', 'new')
    inline({ { 0, ' → new' } })
  end)

  for _, replay in ipairs({ 'none', 'only', 'same turn', 'after reset' }) do
    it('keeps an explicit parser on an untyped buffer, event=' .. replay, function()
      configure()
      untyped_buffer()
      assert.equals('', vim.bo[buf].filetype)
      vim.bo[buf].commentstring = '-- %s'
      api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first' })
      api.nvim_win_set_cursor(0, { 1, 7 })
      assert(vim.treesitter.get_parser(buf, 'lua'))
      if replay == 'after reset' or replay == 'same turn' then
        vim.bo[buf].filetype = ''
        if replay == 'after reset' then
          flush()
        end
      end
      if replay ~= 'none' then
        vim.cmd('doautocmd FileType lua')
        assert.equals('', vim.bo[buf].filetype)
      end
      vim.cmd.CommentTranslateHover()
      finish('first', 'new')
      popup('new')
    end)
  end

  it('uses a parser started explicitly after clearing the filetype', function()
    configure()
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'x=1-- first' })
    api.nvim_win_set_cursor(0, { 1, 7 })
    vim.cmd.CommentTranslateHover()
    vim.bo[buf].filetype = ''
    vim.treesitter.start(buf, 'lua')
    finish('first', 'late')
    popup(nil)
    vim.cmd.CommentTranslateHover()
    finish('first', 'new')
    popup('new')
  end)

  for _, restart in ipairs({ false, true }) do
    it(
      'keeps disabled strings private after clearing the filetype, restart=' .. tostring(restart),
      function()
        configure({ targets = { string = false } })
        api.nvim_buf_set_lines(buf, 0, -1, false, { '-- first', 'value = [[', '-- hidden', ']]' })
        api.nvim_win_set_cursor(0, { 1, 3 })
        vim.cmd.CommentTranslateHover()
        vim.bo[buf].filetype = ''
        assert(vim.treesitter.get_parser(buf, 'lua'))
        if restart then
          vim.treesitter.start(buf, 'lua')
        end
        finish('first', 'late')
        popup(nil)
        api.nvim_win_set_cursor(0, { 3, 4 })
        vim.cmd.CommentTranslateHover()
        popup(nil)
        keys('<Leader>tt')
        finish('first', 'new')
        inline({ { 0, ' → new' } })
      end
    )
  end

  it('keeps a pending batch when the filetype is set to the same value', function()
    configure()
    keys('<Leader>tt')
    vim.bo[buf].filetype = 'lua'
    finish('first', 'one')
    finish('last', 'two')
    inline({ { 0, ' → one' }, { 2, ' → two' } })
  end)

  it('reuses an open hover when the new filetype selects the same text', function()
    configure()
    vim.bo[buf].filetype = 'python'
    api.nvim_buf_set_lines(buf, 0, -1, false, { '# same' })
    api.nvim_win_set_cursor(0, { 1, 3 })
    vim.cmd.CommentTranslateHover()
    finish('same', 'one')
    vim.bo[buf].filetype = 'ruby'
    local dispatch = hold()
    dispatch()
    flush()
    popup('one')
  end)

  it('shows comments in order and stops the refreshed batch after an edit', function()
    configure()
    keys('<Leader>tt')
    finish('first', 'one')
    finish('last', 'two')
    inline({ { 0, ' → one' }, { 2, ' → two' } })
    vim.cmd.CommentTranslateUpdate()
    requested('first')
    api.nvim_buf_set_lines(buf, 0, 1, false, { '-- edited' })
    finish('first', 'late')
    inline({})
    keys('<Leader>tt')
    idle()
  end)

  it('continues immersive translation when the first curl job cannot start', function()
    configure()
    local fake = package.loaded['plenary.job']
    local new = fake.new
    function fake:new()
      self.new = new
      return {
        start = function()
          error('job startup failed')
        end,
      }
    end
    keys('<Leader>tt')
    assert.is_true(vim.deep_equal(attempts, { 'first' }))
    assert.equals(0, #jobs)
    attempts = {}
    flush()
    assert.is_true(failed == 'comment-translate: Translation failed (curl error)')
    failed = false
    finish('last', 'two')
    inline({ { 2, ' → two' } })
  end)

  it('continues immersive translation after a malformed Google segment', function()
    configure()
    keys('<Leader>tt')
    finish('first', true)
    finish('last', 'two')
    inline({ { 2, ' → two' } })
  end)

  it('preserves the selection after a malformed Google segment', function()
    configure()
    local before = api.nvim_buf_get_lines(buf, 0, -1, false)
    keys('gg0wve<Leader>tr')
    finish('first', 42)
    assert.is_true(vim.deep_equal(before, api.nvim_buf_get_lines(buf, 0, -1, false)))
    idle('Translation failed')
  end)

  it('sends nothing in immersive mode with only strings enabled', function()
    configure({ targets = { comment = false } })
    keys('<Leader>tt')
    inline({})
    keys('<Leader>tt')
    idle()
  end)

  it('skips a selection changed while leaving Visual mode', function()
    configure({ targets = { comment = false, string = false } })
    local saved = vim.wo.virtualedit
    vim.wo.virtualedit = 'all'
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'A\tB' })
    api.nvim_create_autocmd('ModeChanged', {
      pattern = 'v:n',
      once = true,
      callback = function()
        api.nvim_buf_set_lines(buf, 0, -1, false, { 'changed' })
      end,
    })
    keys('gg0vl<Leader>tr')
    vim.wo.virtualedit = saved
    idle()
    assert.is_true(api.nvim_get_current_line() == 'changed')
  end)

  it('skips a tab split by a wrap prefix', function()
    configure()
    local columns, showbreak, virtualedit = vim.o.columns, vim.wo.showbreak, vim.wo.virtualedit
    vim.o.columns, vim.wo.showbreak, vim.wo.virtualedit = 78, '>>', 'all'
    vim.bo[buf].tabstop = 8
    local line = string.rep('x', 72) .. '\tB'
    api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    keys('gg0v72l<Leader>tr')
    vim.o.columns, vim.wo.showbreak, vim.wo.virtualedit = columns, showbreak, virtualedit
    idle()
    assert.is_true(api.nvim_get_current_line() == line)
  end)

  it('rejects saved tab marks inside the UTF-8 replacement', function()
    configure()
    local saved = vim.wo.virtualedit
    vim.wo.virtualedit = 'all'
    vim.bo[buf].tabstop = 8
    api.nvim_buf_set_lines(buf, 0, -1, false, { '\tABC' })
    keys('gg02lv8l<Leader>tr')
    finish('      ABC', '日')
    vim.cmd.CommentTranslateReplace()
    vim.wo.virtualedit = saved
    idle()
    assert.is_true(api.nvim_get_current_line() == '  日')
  end)

  it('keeps an invalid tab offset unchanged across retries', function()
    configure()
    local saved = vim.wo.virtualedit
    vim.wo.virtualedit = 'all'
    vim.bo[buf].tabstop = 8
    api.nvim_buf_set_lines(buf, 0, -1, false, { '\tABC' })
    keys('gg08lv4h<Esc>')
    local group = api.nvim_create_augroup('CommentTranslateTestTabstop', {})
    for event, value in pairs({ ['*:v'] = 2, ['v:*'] = 8 }) do
      api.nvim_create_autocmd('ModeChanged', {
        group = group,
        pattern = event,
        command = 'setlocal tabstop=' .. value,
      })
    end
    vim.cmd.CommentTranslateReplace()
    vim.cmd.CommentTranslateReplace()
    api.nvim_del_augroup_by_id(group)
    vim.wo.virtualedit = saved
    idle()
    assert.equals(4, vim.fn.getpos("'<")[4])
    assert.is_true(api.nvim_get_current_line() == '\tABC')
  end)

  it('removes only selected whitespace without an HTTP request', function()
    configure()
    local saved = vim.wo.virtualedit
    vim.wo.virtualedit = 'all'
    vim.bo[buf].tabstop = 8
    api.nvim_buf_set_lines(buf, 0, -1, false, { '\tB' })
    keys('gg02lvl<Leader>tr')
    vim.wo.virtualedit = saved
    flush()
    assert.equals(1, #attempts)
    assert.is_true(attempts[1] == '  ')
    assert.equals(0, #jobs)
    assert.is_true(api.nvim_get_current_line() == '      B')
  end)

  it('sends only selected tab cells and preserves a later edit', function()
    configure({ targets = { comment = false, string = false } })
    local saved = vim.wo.virtualedit
    vim.wo.virtualedit = 'all'
    api.nvim_buf_set_lines(buf, 0, -1, false, { '\tABC' })
    vim.bo[buf].tabstop = 8
    keys('gg04lv4l<Esc>')
    vim.bo[buf].tabstop = 2
    vim.cmd.CommentTranslateReplace()
    vim.cmd.CommentTranslateReplace()
    vim.wo.virtualedit = saved
    idle()
    assert.is_true(api.nvim_get_current_line() == '\tABC')

    vim.bo[buf].tabstop = 8
    for _, edit in ipairs({ false, true }) do
      api.nvim_buf_set_lines(buf, 0, -1, false, { '\tABC' })
      vim.wo.virtualedit = 'all'
      keys('gg02lv6l<Leader>tr')
      vim.wo.virtualedit = saved
      if edit then
        api.nvim_buf_set_lines(buf, 0, -1, false, { 'changed' })
      end
      finish('      A', 'X')
      assert.is_true(api.nvim_get_current_line() == (edit and 'changed' or '  XBC'))
      idle()
    end
  end)

  for _, case in ipairs({
    {
      mode = 'characters',
      keys = 'vl',
      text = '日本',
      result = 'X',
      lines = { 'aXb', 'c英語d' },
    },
    {
      mode = 'block',
      keys = '<C-v>jl',
      text = '日本\n英語',
      result = 'X\nY',
      lines = { 'aXb', 'cYd' },
    },
  }) do
    it('replaces only the selected ' .. case.mode .. ' and preserves a later edit', function()
      configure({ targets = { comment = false, string = false } })
      for _, edit in ipairs({ false, true }) do
        api.nvim_buf_set_lines(buf, 0, -1, false, { 'a日本b', 'c英語d' })
        keys('gg0l' .. case.keys .. '<Leader>tr')
        if edit then
          requested(case.text)
          api.nvim_buf_set_lines(buf, 1, 2, false, { 'changed' })
        end
        finish(case.text, case.result)
        local expected = edit and { 'a日本b', 'changed' } or case.lines
        assert.is_true(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), expected))
        idle()
      end
    end)
  end

  it('keeps Visual replacement on Ollama after setup rejects an empty keymap', function()
    configure({
      translate_service = 'llm',
      llm = { provider = 'ollama', model = 'fixture', system_prompt = 'translate' },
      hover = { auto = false },
    })
    assert.has_error(function()
      configure({ keymaps = { hover = '<F11>', replace = '' } })
    end)
    idle()
    keys('viw<Leader>tr')
    finish('first', 'local', 'ollama')
    assert.is_true(api.nvim_get_current_line() == '-- local')
    idle()
  end)

  for _, cached in ipairs({ false, true }) do
    it('isolates providers on setup, cache=' .. tostring(cached), function()
      local google = { cache = { enabled = cached } }
      local ollama = {
        cache = { enabled = cached },
        translate_service = 'llm',
        llm = { provider = 'ollama', model = 'fixture', system_prompt = 'translate' },
      }
      configure(google)
      keys('<Leader>th')
      requested('first')
      configure(ollama)
      finish('first', 'stale')
      popup(nil)
      keys('<Leader>th')
      finish('first', 'local', 'ollama')
      popup('local')
      configure(google)
      keys('<Leader>th')
      finish('first', 'remote')
      popup('remote')
      configure(ollama)
      keys('<Leader>th')
      if cached then
        assert.is_true(vim.deep_equal(attempts, { 'first' }))
        attempts = {}
        flush()
        popup('local')
      else
        finish('first', 'new', 'ollama')
        popup('new')
      end
    end)
  end
end)
