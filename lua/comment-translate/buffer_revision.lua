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

function M.filetype_revision(bufnr, match)
  local state = tracked[bufnr]
  if not state then
    return
  end
  local filetype = vim.bo[bufnr].filetype
  if state.filetype ~= filetype or (match and match ~= filetype) then
    state.had_filetype = state.had_filetype or filetype ~= ''
    state.filetype = filetype
    state.filetype_revision = state.filetype_revision + 1
  end
  return state.filetype_revision
end

function M.filetype_was_cleared(bufnr)
  local state = tracked[bufnr]
  return state and state.had_filetype and state.filetype == ''
end

function M.capture(bufnr)
  local same_text = M.capture_text(bufnr)
  local revision = M.filetype_revision(bufnr)
  if revision and vim.fn.state('x') ~= '' and vim.fn.did_filetype() == 1 then
    -- Neovim skips newly registered handlers for FileType events already in
    -- progress. Watch only subsequent changes until the outer handlers finish.
    local filetype = vim.bo[bufnr].filetype
    local cancelled = false
    revision = nil
    local listener = vim.api.nvim_create_autocmd('FileType', {
      buffer = bufnr,
      callback = function(args)
        if args.match ~= filetype then
          cancelled = true
        end
      end,
    })
    require('comment-translate.autocmds').after_autocmds(function()
      pcall(vim.api.nvim_del_autocmd, listener)
      if same_text() then
        revision = M.filetype_revision(bufnr)
      end
    end)
    return function()
      return same_text()
        and not cancelled
        and vim.bo[bufnr].filetype == filetype
        and (not revision or revision == M.filetype_revision(bufnr))
    end
  end
  return function()
    return same_text() and M.filetype_revision(bufnr) == revision
  end
end

return M
