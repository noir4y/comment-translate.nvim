local M = {}

local tracked = {}

-- Track text updates separately from changedtick, which can advance on a save.
local function track(bufnr)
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

  return state
end

function M.capture_text(bufnr)
  local state = track(bufnr)
  local revision = state.revision
  return function(allow_unload)
    return state.revision == revision
      and (tracked[bufnr] == state or (allow_unload and not vim.api.nvim_buf_is_loaded(bufnr)))
  end
end

function M.filetype_revision(bufnr, match)
  local state = track(bufnr)
  local filetype = vim.bo[bufnr].filetype
  if state.filetype ~= filetype or (match and match ~= filetype) then
    if filetype ~= '' then
      state.cleared = nil
    elseif state.filetype and state.filetype ~= '' then
      -- A highlighter already active when 'filetype' clears can belong to the old language.
      state.cleared = setmetatable(
        { highlighter = vim.treesitter.highlighter.active[bufnr] },
        { __mode = 'v' }
      )
    end
    state.filetype = filetype
    state.filetype_revision = state.filetype_revision + 1
  end
  return state.filetype_revision
end

---@return vim.treesitter.LanguageTree? selected
---@return boolean confirm_with_fallback
function M.parser_context(bufnr)
  M.filetype_revision(bufnr)
  local state = tracked[bufnr]
  if not state or not state.cleared then
    return nil, false
  end
  local active = vim.treesitter.highlighter.active[bufnr]
  if active and active ~= state.cleared.highlighter then
    return active.tree, false
  end
  return nil, true
end

function M.capture(bufnr, allow_unload)
  local same_text = M.capture_text(bufnr)
  local revision = M.filetype_revision(bufnr)
  if allow_unload or (vim.fn.state('x') ~= '' and vim.fn.did_filetype() == 1) then
    -- Neovim skips newly registered handlers for FileType events already in
    -- progress. Watch only subsequent changes until the outer handlers finish.
    local filetype = vim.bo[bufnr].filetype
    local cancelled = false
    revision = nil
    -- A popup can detach before BufUnload or BufWipeout changes its filetype.
    local events = allow_unload and { 'FileType', 'BufUnload', 'BufWipeout' } or 'FileType'
    local listener = vim.api.nvim_create_autocmd(events, {
      buffer = bufnr,
      callback = function(args)
        if
          (args.event == 'FileType' and args.match ~= filetype)
          or vim.bo[bufnr].filetype ~= filetype
        then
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
      if cancelled or not same_text(allow_unload) then
        return false
      end
      if allow_unload and not vim.api.nvim_buf_is_loaded(bufnr) then
        return true
      end
      return vim.bo[bufnr].filetype == filetype
        and (not revision or revision == M.filetype_revision(bufnr))
    end
  end
  return function()
    return same_text() and M.filetype_revision(bufnr) == revision
  end
end

return M
