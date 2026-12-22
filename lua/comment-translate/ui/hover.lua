local M = {}

local buffer_revision = require('comment-translate.buffer_revision')

local active
local opening
local hover_buffers = {}
local shared_results = {}
local departure
local closing

local manual_generation = 0

-- Both manual entry points share one generation and source context.
function M.begin_manual_request()
  manual_generation = manual_generation + 1
  local generation = manual_generation
  local winid = vim.api.nvim_get_current_win()
  local bufnr = vim.api.nvim_get_current_buf()
  local same_revision = buffer_revision.capture(bufnr)
  local cursor = vim.api.nvim_win_get_cursor(winid)
  return function()
    return generation == manual_generation
      and vim.api.nvim_win_is_valid(winid)
      and vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_get_current_win() == winid
      and vim.api.nvim_get_current_buf() == bufnr
      and same_revision()
      and vim.deep_equal(vim.api.nvim_win_get_cursor(winid), cursor)
  end
end

function M.bufnr()
  return active and active.bufnr
end

local function owns_window(popup)
  return popup.winid
    and vim.api.nvim_win_is_valid(popup.winid)
    and vim.api.nvim_win_get_buf(popup.winid) == popup.bufnr
end

function M.winid()
  if active and owns_window(active) then
    return active.winid
  end
end

function M.is_hover_window(winid)
  return winid ~= nil and winid == M.winid()
end

function M.is_hover_buffer(bufnr)
  return hover_buffers[bufnr] ~= nil and vim.api.nvim_buf_is_valid(bufnr)
end

local function fingerprint(lines)
  return vim.fn.sha256(vim.json.encode(lines))
end

-- A result can outlive the window and even be unloaded and read again.
-- Keep only its fingerprint and source until the buffer is wiped.
function M.is_shared_result(bufnr)
  local result = shared_results[bufnr]
  if not result or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return true
  end
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  if tick ~= result.tick then
    result.matches = vim.api.nvim_buf_line_count(bufnr) == result.count
      and fingerprint(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) == result.fingerprint
    result.tick = tick
  end
  return result.matches
end

function M.forget_result(bufnr)
  shared_results[bufnr] = nil
end

local function result_for(bufnr)
  return hover_buffers[bufnr] or (M.is_shared_result(bufnr) and shared_results[bufnr])
end

local function autocmd_buffer()
  local ok, buf = pcall(vim.fn.expand, '<abuf>')
  return ok and tonumber(buf) or nil
end

local function after_events(callback)
  local function finish()
    -- vim.wait() can run scheduled callbacks mid-close or before the returning BufEnter.
    if vim.fn.state('x') ~= '' then
      vim.defer_fn(finish, 10)
      return
    end
    callback()
  end
  vim.schedule(finish)
end

-- A return can start in any window showing the result, even after the
-- floating window is gone. Its lifetime is the event sequence, not the popup.
local function begin_return(popup)
  if not popup or popup == closing or (departure and departure.popup == popup) then
    return
  end
  local move = { popup = popup }
  departure = move
  after_events(function()
    if departure == move then
      departure = nil
      if move.on_return then
        move.on_return()
      end
    end
  end)
end

function M.on_enter(bufnr)
  local move = closing or departure
  if not move then
    return
  end
  move.destination = bufnr
  local writes = move.writes
  move.writes = nil
  if writes then
    for buf, refresh in pairs(writes) do
      if buf ~= bufnr then
        refresh()
      end
    end
  end
end

function M.on_leave(bufnr, changing_window)
  local result = result_for(bufnr)
  if result then
    begin_return(result)
    if changing_window and departure then
      departure.destination = nil
      departure.changing_window = true
    end
  else
    -- Leaving an ordinary window starts a new move, even in the same
    -- event loop turn. Saving another buffer does not.
    departure = nil
  end
end

function M.defer_automatic(bufnr, start, refresh)
  if
    opening
    or hover_buffers[bufnr]
    or M.is_shared_result(bufnr)
    or (closing and not closing.restoring)
  then
    return true
  end
  if next(hover_buffers) and M.is_hover_buffer(autocmd_buffer()) then
    return true
  end

  local move = closing or departure
  if not move then
    return false
  end

  -- During WinEnter the only saved document that needs the return guard
  -- is the one actually exposed, regardless of which result was focused.
  if refresh and (closing or move.changing_window) then
    if move.destination then
      return move.destination == bufnr
    end
    -- An earlier WinEnter handler can save documents before we know the
    -- destination. Replay only independent writes that are still current.
    local current = buffer_revision.capture(bufnr)
    move.writes = move.writes or {}
    move.writes[bufnr] = function()
      if current() then
        refresh(bufnr)
      end
    end
    return true
  end
  if not closing then
    local previous = move.popup
    -- External closure can expose a different window. No automatic request
    -- (including a nested save) gets to choose or consume the return target.
    local closed = previous.winid and not vim.api.nvim_win_is_valid(previous.winid)
    local exposed = closed and (not move.destination or move.destination == bufnr)
    if not exposed and not previous.sources[bufnr] then
      return previous.winid == vim.api.nvim_get_current_win()
    end
  end
  -- WinEnter and BufEnter can both configure the destination before focus settles.
  if start then
    move.on_return = start
  end
  return true
end

local function focused(popup)
  return popup.winid == vim.api.nvim_get_current_win() and owns_window(popup)
end

local function edited(popup)
  -- Unloading can advance changedtick without changing the text.
  return vim.bo[popup.bufnr].modified
    or (
      vim.api.nvim_buf_is_loaded(popup.bufnr)
      and popup.tick
      and vim.api.nvim_buf_get_changedtick(popup.bufnr) ~= popup.tick
    )
end

local function release_buffer(popup)
  local buf = popup.bufnr
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not edited(popup) and #vim.fn.win_findbuf(buf) == 0 then
    vim.api.nvim_buf_delete(buf, {})
  elseif popup.lines then
    shared_results[buf] = {
      sources = popup.sources,
      count = #popup.lines,
      fingerprint = fingerprint(popup.lines),
    }
  end
end

local function can_close(popup)
  return owns_window(popup) and popup.winid ~= vim.api.nvim_get_current_win() and not edited(popup)
end

local function hide_window(popup)
  if not can_close(popup) then
    return
  end
  local buf = popup.bufnr
  local policy = vim.bo[buf].bufhidden
  if policy == 'hide' then
    vim.api.nvim_win_close(popup.winid, false)
    return
  end

  -- Nvim can discard edits made by BufWinLeave before nvim_win_close returns.
  vim.bo[buf].bufhidden = 'hide'
  local ok, err = pcall(function()
    if can_close(popup) and vim.bo[buf].bufhidden == 'hide' then
      vim.api.nvim_win_close(popup.winid, false)
    end
  end)
  -- An edited document must also survive its next :hide.
  if vim.api.nvim_buf_is_valid(buf) and not edited(popup) and vim.bo[buf].bufhidden == 'hide' then
    vim.bo[buf].bufhidden = policy
  end
  if not ok then
    error(err)
  end
end

local function close_resources(popup)
  if focused(popup) and not edited(popup) then
    local previous = vim.fn.winnr('#')
    popup.restoring = true
    vim.api.nvim_set_current_win(vim.fn.win_getid(previous > 0 and previous or 1))
    popup.restoring = false
  end

  hide_window(popup)
  release_buffer(popup)
end

local function dispose(popup)
  local previous = closing
  closing = popup
  local ok, err = pcall(close_resources, popup)
  closing = previous
  hover_buffers[popup.bufnr] = nil
  if not ok then
    error(err)
  end
  if popup.on_return then
    popup.on_return()
  end
end

local function detach()
  if opening then
    opening.cancelled = true
  end
  local popup = active
  active = nil
  return popup
end

local function schedule_dispose(popup)
  if focused(popup) then
    begin_return(popup)
  end
  after_events(function()
    dispose(popup)
  end)
end

function M.schedule_close()
  local popup = detach()
  if popup then
    schedule_dispose(popup)
  end
end

function M.reset()
  manual_generation = manual_generation + 1
  if departure then
    departure.writes = nil
  end
  if closing then
    closing.writes = nil
  end
  M.schedule_close()
end

function M.close()
  local popup = detach()
  if not popup then
    return
  end
  if departure and departure.popup == popup and vim.fn.state('x') ~= '' then
    schedule_dispose(popup)
  else
    dispose(popup)
  end
end

local function remember_source(popup)
  local source = vim.api.nvim_get_current_buf()
  local result = result_for(source)
  if result then
    for buf in pairs(result.sources) do
      popup.sources[buf] = true
    end
  end
  popup.sources[source] = true
end

local function open(popup, previous, lines, opts)
  -- The request can originate in a result whose cleanup restores a
  -- different window. Both buffers and their origins are return targets.
  remember_source(popup)
  if previous then
    dispose(previous)
  end
  if popup.cancelled then
    return
  end
  popup.bufnr = vim.api.nvim_create_buf(false, true)
  hover_buffers[popup.bufnr] = popup
  if popup.cancelled then
    return
  end
  vim.api.nvim_buf_set_lines(popup.bufnr, 0, -1, false, lines)
  popup.lines = lines
  popup.tick = vim.api.nvim_buf_get_changedtick(popup.bufnr)
  vim.bo[popup.bufnr].filetype = 'markdown'
  if popup.cancelled then
    return
  end
  vim.bo[popup.bufnr].buftype = 'nofile'

  local max_width = math.floor(vim.o.columns * 0.8)
  local max_height = math.floor(vim.o.lines * 0.6)

  local width = 0
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  width = math.min(width + 2, max_width)

  local height = math.min(#lines, max_height)

  local popup_opts = vim.lsp.util.make_floating_popup_options(width, height, {
    relative = 'cursor',
    anchor_bias = 'below',
    offset_x = 2,
    border = opts.border or 'rounded',
    focusable = true,
    zindex = 50,
  })
  -- The standard helper can return zero height for a very short split.
  popup_opts.width = math.max(1, popup_opts.width)
  popup_opts.height = math.max(1, popup_opts.height)
  remember_source(popup)
  local hover_winid = vim.api.nvim_open_win(popup.bufnr, false, popup_opts)
  popup.winid = hover_winid
  if popup.cancelled or not owns_window(popup) then
    return
  end

  vim.wo[hover_winid].wrap = true
  vim.wo[hover_winid].number = false
  vim.wo[hover_winid].relativenumber = false
  vim.wo[hover_winid].cursorline = false
  vim.wo[hover_winid].winhighlight = 'Normal:NormalFloat'
end

---@param text string
---@param opts? table
function M.show(text, opts)
  if not text or text == '' then
    M.close()
    return
  end

  -- Autocommands can call setup() or show() again before Nvim returns a handle.
  local lines = vim.split(text, '\n')
  local previous = detach()
  local parent = opening
  local popup = { sources = {} }
  opening = popup
  local ok, err = pcall(open, popup, previous, lines, opts or {})
  opening = parent
  if ok and not popup.cancelled and owns_window(popup) then
    active = popup
  elseif popup.bufnr then
    dispose(popup)
  end
  if not ok then
    error(err)
  end
end

return M
