-- Load inside a Plenary describe block. Each cell starts with an unparsed buffer.
local api = vim.api
local uv = vim.uv or vim.loop
local query = require('vim.treesitter.query')
local original_query, original_timer, original_schedule = query.get, uv.new_timer, vim.schedule
local original_notify, original_job = vim.notify, package.loaded['plenary.job']
local original_virtualedit = vim.o.virtualedit
local hover = require('comment-translate.ui.hover')
local original_show = hover.show
local translate = require('comment-translate.translate')
local original_translate = translate.translate
local buf, attempts, requests, failed, timer

before_each(function()
  attempts, requests, failed, timer = {}, {}, false, nil
  translate.translate = function(body, ...)
    table.insert(attempts, body)
    return original_translate(body, ...)
  end
  package.loaded['plenary.job'] = {
    new = function(_, opts)
      return {
        result = function()
          return { '[[["ok"]]]' }
        end,
        start = function(job)
          table.insert(requests, opts)
          opts.on_exit(job, 0)
        end,
      }
    end,
  }
  vim.notify = function(message, level)
    if level == vim.log.levels.ERROR or message:find('hover error', 1, true) then
      failed = true
    end
  end
  hover.show = function() end
  buf = api.nvim_create_buf(false, true)
  api.nvim_set_current_buf(buf)
end)

after_each(function()
  query.get, uv.new_timer, vim.schedule = original_query, original_timer, original_schedule
  vim.notify, hover.show, translate.translate = original_notify, original_show, original_translate
  vim.o.virtualedit = original_virtualedit
  require('comment-translate.autocmds').cleanup_all_timers()
  api.nvim_buf_delete(buf, { force = true })
  package.loaded['plenary.job'] = original_job
end)

local function profile(name)
  local overrides = {
    ['PHP only'] = { php = '' },
    ['HTML only'] = { html = '' },
    separate = { php = '((text) @injection.content (#set! injection.language "html"))' },
    native = {},
  }
  local queries = assert(overrides[name])
  query.get = function(lang, kind)
    if kind == 'injections' and queries[lang] then
      return query.parse(lang, queries[lang])
    end
    return original_query(lang, kind)
  end
end

local function invoke(flow)
  vim.schedule = function(callback)
    callback()
  end
  if flow == 'manual' then
    require('comment-translate.commands').hover_translate_on_demand()
  elseif flow == 'command' then
    vim.cmd('CommentTranslateHover')
  elseif flow == 'immersive' then
    require('comment-translate.commands').enable_immersive(buf)
  else
    uv.new_timer = function()
      return {
        start = function(_, _, _, callback)
          timer = callback
        end,
        stop = function() end,
        close = function() end,
      }
    end
    api.nvim_exec_autocmds(flow, { buffer = buf })
    uv.new_timer = original_timer
    assert.is_function(timer)
    timer()
  end
end

local function verify(expected)
  assert.is_true(expected == false or type(expected) == 'string', 'Expect false or the exact body')
  assert.is_false(failed)
  assert.equals(expected and 1 or 0, #attempts, 'Unexpected translation target count')
  assert.equals(expected and 1 or 0, #requests, 'Unexpected translation request count')
  if expected then
    assert.is_true(attempts[1] == expected, 'Unexpected translation target body')
    local job = requests[1]
    assert.is_true(job.command == 'curl' and vim.deep_equal(job.args, { '--config', '-' }))
    -- Never include the writer or expected payload in assertion diagnostics.
    local value, count = nil, 0
    for line in job.writer:gmatch('[^\n]+') do
      if line:match('^data%-urlencode') then
        value, count = line, count + 1
      end
    end
    assert.equals(1, count)
    local option = require('comment-translate.translate.curl_config').option
    assert.is_true(
      value == option('data-urlencode', 'q=' .. expected),
      'Unexpected translation body'
    )
  end
end

return function(case)
  for _, name in ipairs(case.profiles or { 'native' }) do
    for _, flow in ipairs(case.flows or { 'CursorHold', 'CursorHoldI', 'manual', 'command' }) do
      it(case.name .. ' / ' .. name .. ' / ' .. flow, function()
        if os.getenv('COMMENT_TRANSLATE_TEST_REQUIRE_PARSERS') ~= '1' then
          pending('Requires the pinned queries from make test-real-parsers')
          return
        end
        profile(name)
        local ft = case.ft or 'php'
        vim.bo[buf].filetype = ft
        vim.bo[buf].commentstring = ft == 'php' and '// %s' or '<!-- %s -->'
        local row = case.row or 1
        local col
        if case.eol then
          vim.o.virtualedit = 'onemore'
          col = #case.lines[row]
        else
          col = assert(case.lines[row]:find(case.at, 1, true)) - 1
        end
        api.nvim_buf_set_lines(buf, 0, -1, false, case.lines)
        api.nvim_win_set_cursor(0, { row, col })
        assert.same({ row, col }, api.nvim_win_get_cursor(0))
        require('comment-translate').setup({ cache = { enabled = false }, targets = case.targets })
        invoke(flow)
        local expected = case.expect
        if type(expected) == 'function' then
          expected = expected(name, flow)
        end
        verify(expected)
        if flow == 'immersive' and case.targets and case.targets.comment == false then
          return
        end
        local root = vim.treesitter.get_parser(buf)
        assert.is_true(next(root:trees()) ~= nil)
        if ft == 'php' then
          local html = root:children().html
          assert.equals(name ~= 'PHP only', html ~= nil)
          if html then
            assert.is_true(next(html:trees()) ~= nil)
          end
          if name == 'HTML only' then
            assert.is_nil(next(html:children()))
          end
        end
      end)
    end
  end
end
