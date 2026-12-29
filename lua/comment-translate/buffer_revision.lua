local M = {}

local tracked = {}

-- Track text updates separately from changedtick, which can advance on a save.
function M.capture_text(bufnr)
  local state = tracked[bufnr]
  if not state then
    state = { revision = 0, filetype_revision = 0 }
    local function advance()
      state.revision = state.revision + 1
    end
    local attached = vim.api.nvim_buf_is_loaded(bufnr)
      and vim.api.nvim_buf_attach(bufnr, false, {
        on_lines = advance,
        on_reload = advance,
        on_detach = function()
          tracked[bufnr] = nil
        end,
      })
    if attached then
      tracked[bufnr] = state
    end
  end

  local revision = state.revision
  return function()
    return tracked[bufnr] == state and state.revision == revision
  end
end

-- An earlier FileType handler can restore the old value before we see the event.
function M.filetype_revision(bufnr, match)
  local state = tracked[bufnr]
  if not state then
    return
  end
  local filetype = vim.bo[bufnr].filetype
  if state.filetype ~= filetype or (match and match ~= filetype and match ~= state.match) then
    state.filetype = filetype
    state.filetype_revision = state.filetype_revision + 1
  end
  if match then
    state.match = match
  end
  return state.filetype_revision
end

function M.capture(bufnr)
  local same_text = M.capture_text(bufnr)
  local match
  if vim.fn.did_filetype() == 1 and tonumber(vim.fn.expand('<abuf>')) == bufnr then
    match = vim.fn.expand('<amatch>')
  end
  local filetype_revision = M.filetype_revision(bufnr, match)
  return function()
    return same_text() and M.filetype_revision(bufnr) == filetype_revision
  end
end

return M
