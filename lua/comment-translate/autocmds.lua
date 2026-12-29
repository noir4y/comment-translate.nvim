local M = {}
local buffer_revision = require('comment-translate.buffer_revision')

---@type table<number, uv_timer_t>
local hover_timers = {}

---@type table Stored references for manual hover
local manual_hover_refs = {
  config = nil,
  parser = nil,
  translate = nil,
  ui = nil,
}

function M.after_autocmds(callback)
  local function run()
    require('comment-translate.config').after_setup(function()
      if vim.fn.state('x') ~= '' then
        vim.defer_fn(run, 10)
      else
        callback()
      end
    end)
  end
  vim.schedule(run)
end

-- A nested FileType handler can request a refresh before the outer event
-- identifies which language was cleared. Wait before extracting any targets.
function M.defer_untyped(bufnr, is_current, resume)
  if vim.bo[bufnr].filetype ~= '' or vim.fn.state('x') == '' or vim.fn.did_filetype() == 0 then
    return false
  end
  M.after_autocmds(function()
    if is_current() then
      resume(bufnr)
    end
  end)
  return true
end

---@param bufnr number
local function cleanup_timer(bufnr)
  if hover_timers[bufnr] then
    hover_timers[bufnr]:stop()
    hover_timers[bufnr]:close()
    hover_timers[bufnr] = nil
  end
end

local function is_hover_buffer(ui, bufnr)
  if ui.hover.is_hover_buffer and ui.hover.is_hover_buffer(bufnr) then
    return true
  end

  return ui.hover.bufnr and bufnr == ui.hover.bufnr()
end

local function is_hover_context(ui)
  local current_win = vim.api.nvim_get_current_win()
  local current_buf = vim.api.nvim_get_current_buf()

  if ui.hover.is_hover_window and ui.hover.is_hover_window(current_win) then
    return true
  end
  if is_hover_buffer(ui, current_buf) then
    return true
  end
  if ui.hover.winid and current_win == ui.hover.winid() then
    return true
  end
  return current_buf == ui.hover.bufnr()
end

local function close_stale_hover(ui)
  if is_hover_context(ui) then
    return
  end

  local hover_bufnr = ui.hover.bufnr()
  if hover_bufnr and vim.api.nvim_get_current_buf() ~= hover_bufnr then
    ui.hover.close()
  end
end

function M.setup_hover(config, parser, translate, ui)
  M.cleanup_all_timers()
  local hover_group = vim.api.nvim_create_augroup('CommentTranslateHover', { clear = true })

  manual_hover_refs.config = config
  manual_hover_refs.parser = parser
  manual_hover_refs.translate = translate
  manual_hover_refs.ui = ui

  vim.api.nvim_create_autocmd('WinScrolled', {
    group = hover_group,
    callback = ui.hover.reposition,
  })

  -- An earlier FileType handler can request a translation before ours runs.
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].filetype ~= '' then
      buffer_revision.filetype_revision(bufnr)
    end
  end
  vim.api.nvim_create_autocmd('FileType', {
    group = hover_group,
    callback = function(args)
      buffer_revision.filetype_revision(args.buf, args.match)
    end,
  })

  -- On older Neovim versions did_filetype() is also true on an empty
  -- assignment. OptionSet marks its end before a separate :doautocmd.
  vim.api.nvim_create_autocmd('OptionSet', {
    group = hover_group,
    pattern = 'filetype',
    callback = function()
      if vim.v.option_old == '' and vim.v.option_new == '' and vim.fn.did_filetype() == 0 then
        buffer_revision.finish_empty_event(vim.api.nvim_get_current_buf())
      end
    end,
  })

  local settings = config.config
  if not settings.hover.enabled then
    return
  end

  vim.api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI' }, {
    group = hover_group,
    callback = function()
      if not config.config.hover.auto then
        return
      end
      if is_hover_context(ui) then
        return
      end

      local bufnr = vim.api.nvim_get_current_buf()
      cleanup_timer(bufnr)

      local uv = vim.uv or vim.loop
      local timer = uv.new_timer()
      hover_timers[bufnr] = timer

      local winid = vim.api.nvim_get_current_win()
      local cursor = vim.api.nvim_win_get_cursor(winid)
      local same_revision = buffer_revision.capture(bufnr)
      local function is_current()
        return hover_timers[bufnr] == timer
          and settings == config.config
          and settings.hover.enabled
          and settings.hover.auto
          and vim.api.nvim_get_current_win() == winid
          and vim.api.nvim_get_current_buf() == bufnr
          and same_revision()
          and vim.deep_equal(vim.api.nvim_win_get_cursor(winid), cursor)
      end

      timer:start(config.config.hover.delay, 0, function()
        M.after_autocmds(function()
          local ok = pcall(function()
            if not is_current() or is_hover_context(ui) then
              return
            end
            local text, _ = parser.get_text_at_cursor()
            if not is_current() then
              return
            end
            if not text then
              ui.hover.close()
              return
            end
            local request_current = ui.hover.begin_auto_request(text)
            if not request_current then
              return
            end
            local function still_current()
              return is_current() and request_current()
            end
            translate.translate(text, nil, nil, function(result)
              if result and still_current() then
                ui.hover.show(result, { source_text = text })
              end
            end, nil, still_current)
          end)
          if not ok then
            vim.notify('comment-translate: hover error', vim.log.levels.DEBUG)
          end
        end)
      end)
    end,
  })

  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
    group = hover_group,
    callback = function()
      if is_hover_context(ui) then
        return
      end
      local bufnr = vim.api.nvim_get_current_buf()
      cleanup_timer(bufnr)

      vim.defer_fn(function()
        if settings ~= config.config or is_hover_context(ui) then
          return
        end
        local text, _ = parser.get_text_at_cursor()
        if not text then
          ui.hover.close()
        end
      end, 100)
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufLeave', 'WinLeave' }, {
    group = hover_group,
    callback = function(args)
      cleanup_timer(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufEnter', 'WinEnter' }, {
    group = hover_group,
    callback = function()
      close_stale_hover(ui)
    end,
  })

  vim.api.nvim_create_autocmd('BufDelete', {
    group = hover_group,
    callback = function()
      local bufnr = vim.api.nvim_get_current_buf()
      cleanup_timer(bufnr)
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = hover_group,
    callback = function(args)
      cleanup_timer(args.buf)
      local hover_bufnr = ui.hover.bufnr()
      if hover_bufnr and hover_bufnr ~= args.buf then
        ui.hover.close()
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = hover_group,
    callback = function()
      for bufnr, _ in pairs(hover_timers) do
        cleanup_timer(bufnr)
      end
      ui.hover.close()
    end,
  })
end

function M.setup_immersive(commands, ui, enabled)
  local immersive_group = vim.api.nvim_create_augroup('CommentTranslateImmersive', { clear = true })

  local returning
  if
    enabled
    and vim.fn.state('x') ~= ''
    and is_hover_buffer(ui, vim.api.nvim_get_current_buf())
  then
    returning = { first_left = {} }
    M.after_autocmds(function()
      returning = nil
    end)
  end

  vim.api.nvim_create_autocmd({ 'BufLeave', 'WinLeave' }, {
    group = immersive_group,
    callback = function(args)
      if returning and not returning.buf and args.event == 'BufLeave' then
        local winid = vim.api.nvim_get_current_win()
        returning.first_left[winid] = returning.first_left[winid] or args.buf
      end
      if is_hover_buffer(ui, args.buf) then
        commands.defer_immersive()
      elseif returning and not returning.buf and args.event == 'WinLeave' then
        -- A nested window visit can start before the returning buffer's BufEnter.
        returning.buf = args.buf
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufEnter', {
    group = immersive_group,
    callback = function()
      local bufnr = vim.api.nvim_get_current_buf()
      if is_hover_buffer(ui, bufnr) then
        return
      end
      local transition = returning
      if transition and not transition.buf then
        local winid = vim.api.nvim_get_current_win()
        local original = transition.first_left[winid]
        if original then
          commands.enable_immersive(bufnr, function()
            if transition.buf then
              return transition.buf ~= bufnr
            end
            -- A same-window preview can switch back without firing WinLeave.
            return vim.api.nvim_get_current_win() == winid
              and vim.api.nvim_get_current_buf() == original
              and bufnr ~= original
          end)
          return
        end
        transition.buf = bufnr
      end
      if transition and transition.buf == bufnr then
        return
      end

      if commands.is_immersive_globally_enabled() and not commands.is_immersive_enabled(bufnr) then
        commands.enable_immersive(bufnr)
      elseif commands.is_immersive_enabled(bufnr) then
        commands.update_immersive(bufnr)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWritePost', {
    group = immersive_group,
    callback = function(args)
      if commands.is_immersive_enabled(args.buf) then
        commands.update_immersive(args.buf)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = immersive_group,
    callback = function(args)
      local bufnr = args.buf
      -- Renaming a buffer also emits BufWipeout, including on its first save.
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(bufnr) then
          buffer_revision.forget(bufnr)
          ui.virtual_text.clear_buf(bufnr)
          commands.cleanup_buffer(bufnr)
        end
      end)
    end,
  })
end

function M.cleanup_all_timers()
  for bufnr, _ in pairs(hover_timers) do
    cleanup_timer(bufnr)
  end
end

function M.show_hover_on_demand()
  local refs = manual_hover_refs
  if not refs.parser or not refs.translate or not refs.ui then
    vim.notify('comment-translate: hover not initialized', vim.log.levels.WARN)
    return
  end

  local is_current = refs.ui.hover.begin_manual_request()
  if M.defer_untyped(vim.api.nvim_get_current_buf(), is_current, M.show_hover_on_demand) then
    return
  end
  local text, _ = refs.parser.get_text_at_cursor()
  if refs.config.translation_error() or not is_current() then
    return
  end
  if not text then
    vim.notify('No comment or string found', vim.log.levels.INFO)
    return
  end

  refs.translate.translate(text, nil, nil, function(result)
    if not is_current() then
      return
    end
    if result then
      refs.ui.hover.show(result, { source_text = text })
    else
      vim.notify('Translation failed', vim.log.levels.ERROR)
    end
  end, nil, is_current)
end

return M
