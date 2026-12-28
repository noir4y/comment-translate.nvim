local plugin = ...
assert(vim.fn.isdirectory(vim.env.PLENARY_DIR) == 1)
dofile('tests/minimal_init.lua')
if plugin then
  vim.opt.rtp:append(plugin)
end

local api = vim.api
local uv = vim.uv or vim.loop
local query = require('vim.treesitter.query')
local original_query, original_timer = query.get, uv.new_timer
local original_virtualedit = vim.o.virtualedit
local attempts, requests, timer, failed

package.loaded['plenary.job'] = {
  new = function(_, opts)
    return {
      result = function()
        return { '[[["ok"]]]' }
      end,
      start = function(job)
        local data = {}
        local writer = type(opts.writer) == 'string' and opts.writer or ''
        for line in writer:gmatch('[^\n]+') do
          if line:match('^%s*data') then
            table.insert(data, line)
          end
        end
        local valid = opts.command == 'curl'
          and (
            vim.deep_equal(opts.args, { '--disable', '--config', '-' })
            or vim.deep_equal(opts.args, { '--config', '-' })
          )
        table.insert(requests, valid and table.concat(data, '\n') or false)
        opts.on_exit(job, 0)
      end,
    }
  end,
}
local translate = require('comment-translate.translate')
local original_translate = translate.translate
translate.translate = function(body, ...)
  table.insert(attempts, body or false)
  return original_translate(body, ...)
end
vim.notify = function(message, level)
  if level == vim.log.levels.ERROR or message:find('hover error', 1, true) then
    failed = true
  end
end
require('comment-translate.ui.hover').show = function() end
vim.schedule = function(callback)
  callback()
end

local function profile(name)
  local overrides = {
    ['PHP only'] = { php = '' },
    ['HTML only'] = { html = '' },
    separate = { php = '((text) @injection.content (#set! injection.language "html"))' },
    native = {},
    fallback = {},
  }
  local queries = assert(overrides[name])
  query.get = function(lang, kind)
    if kind == 'injections' and queries[lang] then
      return query.parse(lang, queries[lang])
    end
    return original_query(lang, kind)
  end
end

local function invoke(buf, flow, case)
  if flow == 'manual' then
    require('comment-translate.commands').hover_translate_on_demand()
  elseif flow == 'command' then
    vim.cmd('CommentTranslateHover')
  elseif flow == 'immersive' then
    require('comment-translate.commands').enable_immersive(buf)
  elseif flow == 'replace' then
    local keys = api.nvim_replace_termcodes(case.keys .. '<Leader>tr', true, false, true)
    api.nvim_feedkeys(keys, 'xt', false)
  else
    assert(flow == 'CursorHold' or flow == 'CursorHoldI')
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
    timer()
  end
end

local function run(case, name, flow)
  attempts, requests, timer, failed = {}, {}, nil, false
  local buf = api.nvim_create_buf(false, true)
  api.nvim_set_current_buf(buf)
  profile(name)
  local ft = case.ft or 'php'
  vim.bo[buf].filetype = ft
  vim.bo[buf].commentstring = case.commentstring or (ft == 'php' and '// %s' or '<!-- %s -->')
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
  assert(vim.deep_equal({ row, col }, api.nvim_win_get_cursor(0)))
  require('comment-translate').setup({
    cache = { enabled = false },
    targets = case.targets,
    translate_service = 'google',
  })
  invoke(buf, flow, case)
  assert(not failed and vim.v.errmsg == '')

  if name == 'fallback' then
    local ok, parser = pcall(vim.treesitter.get_parser, buf)
    assert(not ok or not parser)
  elseif
    flow ~= 'replace'
    and not (flow == 'immersive' and case.targets and case.targets.comment == false)
  then
    local root = vim.treesitter.get_parser(buf)
    assert(next(root:trees()))
    if case.injected then
      assert(next(root:children()[case.injected]:trees()))
    end
    if ft == 'php' then
      local html = root:children().html
      assert((name ~= 'PHP only') == (html ~= nil))
      if html then
        assert(next(html:trees()))
      end
      if name == 'HTML only' then
        assert(not next(html:children()))
      end
    end
  end
  vim.o.virtualedit = original_virtualedit
  require('comment-translate.autocmds').cleanup_all_timers()
  api.nvim_buf_delete(buf, { force = true })
  return { attempts = attempts, requests = requests }
end

local sizes = vim.json.decode(table.concat(vim.fn.readfile('tests/replay/sizes.json'), '\n'))
local required = { 'php_attributes', 'php_boundaries', 'workflows' }
assert(vim.tbl_count(sizes) == #required)
local suites = {}
for _, name in ipairs(required) do
  local size = sizes[name]
  assert(type(size) == 'number' and size > 0)
  if plugin or name == 'workflows' or name == 'php_attributes' then
    suites[name] = { size = size, cases = dofile('tests/replay/' .. name .. '.lua') }
  end
end
local cells = dofile('tests/replay/suites.lua')(run, suites)
if plugin then
  return cells
end

local outcome = dofile('tests/replay/outcome.lua')
io.stdout:write(vim.json.encode(vim.tbl_map(outcome.check, cells)))
