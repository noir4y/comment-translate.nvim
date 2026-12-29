local M = {}

local buffer_revision = require('comment-translate.buffer_revision')
local content_hash = require('comment-translate.utils').content_hash

local hover_bufnr = nil
local hover_winid = nil
local hover_tick
local hover_source

local manual_generation = 0

local function capture_source()
  local bufnr = vim.api.nvim_get_current_buf()
  return {
    winid = vim.api.nvim_get_current_win(),
    bufnr = bufnr,
    same_revision = buffer_revision.capture(bufnr),
    cursor = vim.api.nvim_win_get_cursor(0),
  }
end

local function same_position(source)
  return vim.api.nvim_win_is_valid(source.winid)
    and vim.api.nvim_win_get_buf(source.winid) == source.bufnr
    and source.same_revision()
    and vim.deep_equal(vim.api.nvim_win_get_cursor(source.winid), source.cursor)
end

local function is_current(source)
  return vim.api.nvim_get_current_win() == source.winid and same_position(source)
end

local function request_guard()
  local generation = manual_generation
  local source = capture_source()
  return function()
    return generation == manual_generation and is_current(source)
  end
end

function M.begin_manual_request()
  manual_generation = manual_generation + 1
  return request_guard()
end

function M.begin_auto_request(text)
  if M.winid() and is_current(hover_source) and hover_source.target_hash == content_hash(text) then
    M.reposition()
    return
  end
  return request_guard()
end

function M.bufnr()
  if not hover_winid or M.winid() then
    return hover_bufnr
  end
end

function M.winid()
  if M.is_hover_window(hover_winid) then
    return hover_winid
  end
end

local function is_popup(winid, bufnr)
  return winid ~= nil
    and vim.api.nvim_win_is_valid(winid)
    and vim.api.nvim_win_get_buf(winid) == bufnr
    and vim.api.nvim_win_get_config(winid).relative ~= ''
end

function M.is_hover_window(winid)
  return winid == hover_winid and is_popup(winid, hover_bufnr)
end

function M.is_hover_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if bufnr == hover_bufnr and M.bufnr() then
    return true
  end
  local results = vim.b[bufnr].comment_translate_results
  if not results then
    return false
  end
  return is_popup(results.winid, bufnr)
    or results[content_hash(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))] == true
end

function M.cancel_pending()
  manual_generation = manual_generation + 1
  if hover_source then
    hover_source.target_hash = nil
  end
end

local function unchanged(bufnr, tick)
  return bufnr
    and vim.api.nvim_buf_is_valid(bufnr)
    and not vim.bo[bufnr].modified
    and (not vim.api.nvim_buf_is_loaded(bufnr) or vim.api.nvim_buf_get_changedtick(bufnr) == tick)
end

function M.close()
  local winid = M.winid()
  local bufnr, tick = hover_bufnr, hover_tick
  hover_winid = nil
  hover_bufnr = nil
  hover_source = nil

  if winid and unchanged(bufnr, tick) then
    vim.api.nvim_win_close(winid, false)
  end
  if unchanged(bufnr, tick) and #vim.fn.win_findbuf(bufnr) == 0 then
    vim.api.nvim_buf_delete(bufnr, {})
  end
end

local function popup_options(source)
  local width = math.min(source.width, math.floor(vim.o.columns * 0.8))
  local height = math.min(source.height, math.floor(vim.o.lines * 0.6))
  local opts = vim.lsp.util.make_floating_popup_options(width, height, {
    relative = 'cursor',
    anchor_bias = 'below',
    offset_x = 2,
    border = source.border,
    focusable = true,
    zindex = 50,
  })
  -- The standard helper can return zero height for a very short split.
  opts.width = math.max(1, opts.width)
  opts.height = math.max(1, opts.height)
  return opts
end

function M.reposition(args)
  local source = hover_source
  local winid = M.winid()
  if not winid then
    return
  end
  local key = tostring(source.winid)
  if args and args.match ~= key and not vim.v.event[key] then
    return
  end
  vim.schedule(function()
    if not M.is_hover_window(winid) or not unchanged(hover_bufnr, hover_tick) then
      return
    end
    if
      not same_position(source)
      or vim.fn.screenpos(source.winid, source.cursor[1], source.cursor[2] + 1).row == 0
    then
      M.close()
    else
      vim.api.nvim_win_call(source.winid, function()
        vim.api.nvim_win_set_config(winid, popup_options(source))
      end)
    end
  end)
end

---@param text string
---@param opts? table
function M.show(text, opts)
  opts = opts or {}

  local generation = manual_generation
  local request = capture_source()
  local source = request
  local from_popup = M.is_hover_window(source.winid)
  M.close()

  if not text or text == '' or generation ~= manual_generation then
    return
  end

  local restored = from_popup and not vim.api.nvim_win_is_valid(source.winid)
  if restored then
    source = capture_source()
  elseif not is_current(source) then
    return
  elseif opts.source_text then
    source.target_hash = content_hash(opts.source_text)
  end

  local lines = vim.split(text, '\n')
  if #lines == 0 then
    return
  end

  hover_source = source
  hover_bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(hover_bufnr, 0, -1, false, lines)
  local original_tick = vim.api.nvim_buf_get_changedtick(hover_bufnr)
  vim.bo[hover_bufnr].filetype = 'markdown'
  hover_tick = vim.api.nvim_buf_get_changedtick(hover_bufnr)
  vim.bo[hover_bufnr].buftype = 'nofile'

  local width = 0
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  source.width = width + 2
  source.height = #lines
  source.border = opts.border or 'rounded'
  local function valid_request()
    return request.same_revision() or (restored and not vim.api.nvim_buf_is_loaded(request.bufnr))
  end
  if valid_request() then
    hover_winid = vim.api.nvim_open_win(hover_bufnr, false, popup_options(source))
  end

  local results = { winid = hover_winid, [content_hash(lines)] = true }
  if vim.api.nvim_buf_get_changedtick(hover_bufnr) ~= original_tick then
    local formatted = vim.api.nvim_buf_get_lines(hover_bufnr, 0, -1, false)
    results[content_hash(formatted)] = true
  end
  vim.b[hover_bufnr].comment_translate_results = results

  if not valid_request() then
    if hover_source == source then
      M.close()
    end
    return
  end
  source.same_revision = buffer_revision.capture_text(source.bufnr)

  vim.wo[hover_winid].wrap = true
  vim.wo[hover_winid].number = false
  vim.wo[hover_winid].relativenumber = false
  vim.wo[hover_winid].cursorline = false
  vim.wo[hover_winid].winhighlight = 'Normal:NormalFloat'
end

return M
