local M = {}

---@type table<number, uv_timer_t>
local hover_timers = {}

---@type table Stored references for manual hover
local manual_hover_refs = {
  config = nil,
  parser = nil,
  translate = nil,
  ui = nil,
}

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

local function skip_auto_hover(ui)
  return is_hover_context(ui) or ui.hover.defer_automatic(vim.api.nvim_get_current_buf())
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

  -- Keep navigation listeners in place when an earlier handler calls setup()
  -- during the same event. Replacing them would skip that event entirely.
  if manual_hover_refs.ui ~= ui then
    local focus_group = vim.api.nvim_create_augroup('CommentTranslateHoverFocus', { clear = true })
    local focused_window = vim.api.nvim_get_current_win()
    vim.api.nvim_create_autocmd({ 'WinLeave', 'BufLeave' }, {
      group = focus_group,
      callback = function(args)
        -- nvim_win_set_buf can run BufLeave in an unfocused preview window.
        if args.event == 'WinLeave' then
          focused_window = nil
          ui.hover.on_leave(args.buf, true)
        elseif vim.api.nvim_get_current_win() == focused_window then
          ui.hover.on_leave(args.buf, false)
        end
        cleanup_timer(args.buf)
      end,
    })
    vim.api.nvim_create_autocmd('WinEnter', {
      group = focus_group,
      callback = function(args)
        focused_window = vim.api.nvim_get_current_win()
        ui.hover.on_enter(args.buf)
      end,
    })
  end

  manual_hover_refs.config = config
  manual_hover_refs.parser = parser
  manual_hover_refs.translate = translate
  manual_hover_refs.ui = ui

  vim.api.nvim_create_autocmd('WinClosed', {
    group = hover_group,
    callback = function(args)
      if ui.hover.is_hover_window and ui.hover.is_hover_window(tonumber(args.match)) then
        ui.hover.schedule_close()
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
      if skip_auto_hover(ui) then
        return
      end

      local bufnr = vim.api.nvim_get_current_buf()
      cleanup_timer(bufnr)

      local uv = vim.uv or vim.loop
      local timer = uv.new_timer()
      hover_timers[bufnr] = timer

      timer:start(config.config.hover.delay, 0, function()
        vim.schedule(function()
          local ok = pcall(function()
            if
              config.config.hover.enabled
              and config.config.hover.auto
              and hover_timers[bufnr] == timer
            then
              if skip_auto_hover(ui) then
                return
              end
              local text, _ = parser.get_text_at_cursor()
              if text then
                translate.translate(text, nil, nil, function(result)
                  if
                    result
                    and config.config.hover.enabled
                    and config.config.hover.auto
                    and hover_timers[bufnr] == timer
                  then
                    ui.hover.show(result)
                  end
                end)
              else
                ui.hover.close()
              end
            end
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
      if hover_bufnr and not is_hover_buffer(ui, args.buf) then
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

function M.setup_immersive(commands, ui)
  local immersive_group = vim.api.nvim_create_augroup('CommentTranslateImmersive', { clear = true })

  vim.api.nvim_create_autocmd('BufEnter', {
    group = immersive_group,
    callback = function()
      local bufnr = vim.api.nvim_get_current_buf()
      if ui.hover.defer_automatic(bufnr) then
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
      -- On Nvim 0.10 a nested write event can target a non-current buffer.
      if
        commands.is_immersive_enabled(args.buf)
        and not ui.hover.defer_automatic(args.buf, nil, commands.update_immersive)
      then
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
          ui.hover.forget_result(bufnr)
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
  local text, _ = refs.parser.get_text_at_cursor()
  if not text then
    vim.notify('No comment or string found', vim.log.levels.INFO)
    return
  end

  refs.translate.translate(text, nil, nil, function(result)
    if not is_current() then
      return
    end
    if result then
      refs.ui.hover.show(result)
    else
      vim.notify('Translation failed', vim.log.levels.ERROR)
    end
  end)
end

return M
