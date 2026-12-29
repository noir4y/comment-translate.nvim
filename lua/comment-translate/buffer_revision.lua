local M = {}

local tracked = {}

-- Track text updates separately from changedtick, which can advance on a save.
local function track(bufnr)
  local state = tracked[bufnr]
  if not state then
    state = { revision = 0 }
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

function M.forget(bufnr)
  tracked[bufnr] = nil
end

local function capture_highlighter(bufnr)
  return setmetatable({ highlighter = vim.treesitter.highlighter.active[bufnr] }, { __mode = 'v' })
end

-- An earlier FileType handler can clear a language before we see it.
-- Distinguish a nested clear from a separate assignment of the empty value.
local function nested_filetype()
  if vim.fn.exists('*getstacktrace') == 1 then
    local found = false
    for _, frame in ipairs(vim.fn.getstacktrace()) do
      if frame.event and frame.event:match('^FileType ') then
        if found then
          return true
        end
        found = true
      end
    end
    return false
  end
  -- Neovim 0.10 only exposes the formatted call stack.
  local _, depth = ('..' .. vim.fn.expand('<stack>')):gsub('%.%.FileType ', '')
  return depth > 1
end

function M.filetype_revision(bufnr, match)
  local filetype = vim.bo[bufnr].filetype
  local state = track(bufnr)
  local previous = state.filetype
  if not previous or previous.value ~= filetype then
    state.filetype = { value = filetype, redirects = 0 }
  elseif match and match ~= filetype then
    -- An earlier handler may already have restored the original option.
    previous.redirects = previous.redirects + 1
  end
  local current = state.filetype
  if filetype ~= '' then
    return current
  end

  if previous and previous.value ~= '' then
    current.cleared = capture_highlighter(bufnr)
  end
  if match and match ~= '' then
    current.cleared = current.empty_event or current.cleared
    current.empty_event = nil
  elseif not current.empty_event and vim.fn.did_filetype() == 1 and nested_filetype() then
    current.empty_event = capture_highlighter(bufnr)
    require('comment-translate.autocmds').after_autocmds(function()
      current.empty_event = nil
    end)
  end
  return current
end

---@return vim.treesitter.LanguageTree? selected
---@return boolean confirm_with_fallback
function M.parser_context(bufnr)
  local cleared = M.filetype_revision(bufnr).cleared
  if not cleared then
    return nil, false
  end
  local active = vim.treesitter.highlighter.active[bufnr]
  if active and active ~= cleared.highlighter then
    return active.tree, false
  end
  return nil, true
end

function M.capture(bufnr, allow_unload)
  local same_text = M.capture_text(bufnr)
  local revision = M.filetype_revision(bufnr)
  local redirects = revision.redirects
  local cancelled = false
  if allow_unload or (vim.fn.state('x') ~= '' and vim.fn.did_filetype() == 1) then
    -- New handlers skip FileType events already in progress. Ignore their
    -- redirects, but never replace the revision captured for this request.
    redirects = nil
    -- A popup can detach before BufUnload or BufWipeout changes its filetype.
    local events = allow_unload and { 'FileType', 'BufUnload', 'BufWipeout' } or 'FileType'
    local listener = vim.api.nvim_create_autocmd(events, {
      buffer = bufnr,
      callback = function(args)
        if
          (args.event == 'FileType' and args.match ~= revision.value)
          or vim.bo[bufnr].filetype ~= revision.value
        then
          cancelled = true
        end
      end,
    })
    require('comment-translate.autocmds').after_autocmds(function()
      pcall(vim.api.nvim_del_autocmd, listener)
      if same_text() and M.filetype_revision(bufnr) ~= revision then
        cancelled = true
      end
      redirects = revision.redirects
    end)
  end
  return function()
    if cancelled or not same_text(allow_unload) then
      return false
    end
    if allow_unload and not vim.api.nvim_buf_is_loaded(bufnr) then
      return true
    end
    return revision == M.filetype_revision(bufnr)
      and (not redirects or redirects == revision.redirects)
  end
end

return M
