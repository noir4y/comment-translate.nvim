local M = {}

local buffer_revision = require('comment-translate.buffer_revision')

local active
local opening
local hover_buffers = {}
local pending_focus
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

local function autocmd_buffer()
  local ok, buf = pcall(vim.fn.expand, '<abuf>')
  return ok and tonumber(buf) or nil
end

function M.defer_immersive(bufnr)
  if opening or closing == 'cleanup' or M.is_hover_buffer(bufnr) then
    return true
  end
  return next(hover_buffers) ~= nil and M.is_hover_buffer(autocmd_buffer())
end

function M.skip_immersive_entry(bufnr)
  local popup = hover_buffers[bufnr]
  if popup and popup.pending then
    pending_focus = popup
  end
  if closing or popup then
    return true
  end
  local previous = pending_focus
  if not previous then
    return false
  end
  if previous.winid == vim.api.nvim_get_current_win() then
    return true
  end
  pending_focus = nil
  return previous.source_bufnr == bufnr or not vim.api.nvim_win_is_valid(previous.winid)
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
  if not vim.api.nvim_buf_is_valid(buf) or edited(popup) then
    return
  end
  if #vim.fn.win_findbuf(buf) == 0 then
    vim.api.nvim_buf_delete(buf, {})
  end
end

local function close_resources(popup)
  if focused(popup) and not edited(popup) then
    local previous = vim.fn.winnr('#')
    closing = 'restore_focus'
    vim.api.nvim_set_current_win(vim.fn.win_getid(previous > 0 and previous or 1))
  end

  closing = 'cleanup'
  if owns_window(popup) then
    if focused(popup) or edited(popup) then
      return
    end
    vim.api.nvim_win_close(popup.winid, false)
  end
  release_buffer(popup)
end

local function dispose(popup)
  local previous = closing
  local ok, err = pcall(close_resources, popup)
  closing = previous
  if pending_focus == popup then
    pending_focus = nil
  end
  hover_buffers[popup.bufnr] = nil
  if not ok then
    error(err)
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

function M.reset()
  manual_generation = manual_generation + 1
  local popup = detach()
  if not popup then
    return
  end
  popup.pending = true
  if focused(popup) then
    pending_focus = popup
  end
  local function finish()
    -- vim.wait() can run scheduled callbacks mid-close or before the returning BufEnter.
    if vim.fn.state('x') ~= '' then
      vim.defer_fn(finish, 10)
      return
    end
    dispose(popup)
  end
  vim.schedule(finish)
end

function M.close()
  local popup = detach()
  if popup then
    dispose(popup)
  end
end

local function open(popup, previous, lines, opts)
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
  local popup = { source_bufnr = vim.api.nvim_get_current_buf() }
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
