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

-- Observe changes on FileType and on access, including inside earlier handlers
-- and after a :noautocmd change.
function M.filetype_revision(bufnr)
  local state = tracked[bufnr]
  if not state then
    return
  end
  local filetype = vim.bo[bufnr].filetype
  if state.filetype ~= filetype then
    state.filetype = filetype
    state.filetype_revision = state.filetype_revision + 1
  end
  return state.filetype_revision
end

function M.capture(bufnr)
  local same_text = M.capture_text(bufnr)
  local filetype_revision = M.filetype_revision(bufnr)
  return function()
    return same_text() and M.filetype_revision(bufnr) == filetype_revision
  end
end

return M
