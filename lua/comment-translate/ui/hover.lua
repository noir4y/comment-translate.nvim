local M = {}

local buffer_revision = require('comment-translate.buffer_revision')

local hover_bufnr = nil
local hover_winid = nil
local hover_tick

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
  if not hover_winid or M.winid() then
    return hover_bufnr
  end
end

function M.winid()
  if M.is_hover_window(hover_winid) then
    return hover_winid
  end
end

function M.is_hover_window(winid)
  return hover_winid ~= nil
    and winid == hover_winid
    and vim.api.nvim_win_is_valid(winid)
    and vim.api.nvim_win_get_buf(winid) == hover_bufnr
end

local function result_hash(lines)
  return vim.fn.sha256(vim.json.encode(lines))
end

function M.is_hover_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if bufnr == hover_bufnr and M.bufnr() then
    return true
  end
  -- A user split can keep a result after the popup has been replaced.
  local results = vim.b[bufnr].comment_translate_results
  return results ~= nil
    and results[result_hash(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))] == true
end

function M.cancel_pending()
  manual_generation = manual_generation + 1
end

function M.close()
  local winid = M.winid()
  local bufnr, tick = hover_bufnr, hover_tick
  hover_winid = nil
  hover_bufnr = nil

  local function unchanged()
    return bufnr
      and vim.api.nvim_buf_is_valid(bufnr)
      and not vim.bo[bufnr].modified
      and (not vim.api.nvim_buf_is_loaded(bufnr) or vim.api.nvim_buf_get_changedtick(bufnr) == tick)
  end
  if winid and unchanged() then
    vim.api.nvim_win_close(winid, false)
  end
  if unchanged() and #vim.fn.win_findbuf(bufnr) == 0 then
    vim.api.nvim_buf_delete(bufnr, {})
  end
end

---@param text string
---@param opts? table
function M.show(text, opts)
  opts = opts or {}

  M.close()

  if not text or text == '' then
    return
  end

  local lines = vim.split(text, '\n')
  if #lines == 0 then
    return
  end

  hover_bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(hover_bufnr, 0, -1, false, lines)
  local original_tick = vim.api.nvim_buf_get_changedtick(hover_bufnr)
  vim.bo[hover_bufnr].filetype = 'markdown'
  hover_tick = vim.api.nvim_buf_get_changedtick(hover_bufnr)
  vim.bo[hover_bufnr].buftype = 'nofile'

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
  hover_winid = vim.api.nvim_open_win(hover_bufnr, false, popup_opts)

  local results = { [result_hash(lines)] = true }
  if vim.api.nvim_buf_get_changedtick(hover_bufnr) ~= original_tick then
    local formatted = vim.api.nvim_buf_get_lines(hover_bufnr, 0, -1, false)
    results[result_hash(formatted)] = true
  end
  vim.b[hover_bufnr].comment_translate_results = results

  vim.wo[hover_winid].wrap = true
  vim.wo[hover_winid].number = false
  vim.wo[hover_winid].relativenumber = false
  vim.wo[hover_winid].cursorline = false
  vim.wo[hover_winid].winhighlight = 'Normal:NormalFloat'
end

return M
