local M = {}

local autocmds = require('comment-translate.autocmds')
local buffer_revision = require('comment-translate.buffer_revision')
local config = require('comment-translate.config')
local parser = require('comment-translate.parser')
local translate = require('comment-translate.translate')
local ui = require('comment-translate.ui')

local immersive_state = {}
local immersive_global_enabled = false
local pending_starts

-- Autocommands on the same transition can call setup() more than once.
-- Batch tokens still decide which requests are current when the event ends.
function M.defer_immersive()
  if pending_starts then
    return
  end
  pending_starts = {}
  autocmds.after_autocmds(function()
    local pending = pending_starts
    pending_starts = nil
    for _, start in pairs(pending) do
      start()
    end
  end)
end

local function normalize_bufnr(bufnr)
  if type(bufnr) ~= 'number' then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function get_state(bufnr)
  bufnr = normalize_bufnr(bufnr)

  if not immersive_state[bufnr] then
    immersive_state[bufnr] = {
      enabled = false,
      token = 0,
    }
  end

  return immersive_state[bufnr]
end

local function bump_token(state)
  state.token = (state.token or 0) + 1
  return state.token
end

local function capture_batch(bufnr, state)
  local token = bump_token(state)
  local same_revision = buffer_revision.capture(bufnr)
  return function()
    return immersive_state[bufnr] == state
      and token == state.token
      and vim.api.nvim_buf_is_valid(bufnr)
      and same_revision()
  end
end

---@return boolean
function M.is_immersive_enabled(bufnr)
  return get_state(bufnr).enabled
end

---@return boolean
function M.is_immersive_globally_enabled()
  return immersive_global_enabled
end

function M.init_immersive_globally()
  immersive_global_enabled = true
  local bufnr = vim.api.nvim_get_current_buf()
  local in_hover = ui.hover.is_hover_buffer(bufnr)
  if vim.fn.state('x') ~= '' then
    M.defer_immersive()
  end
  if not in_hover then
    M.enable_immersive(bufnr)
  end
end

---@param bufnr? number
---@param can_start? fun(): boolean
function M.enable_immersive(bufnr, can_start)
  bufnr = normalize_bufnr(bufnr)
  local state = get_state(bufnr)

  if state.enabled then
    return
  end

  if can_start then
    if not immersive_global_enabled then
      return
    end
    M.defer_immersive()
    local is_current = capture_batch(bufnr, state)
    pending_starts[bufnr] = function()
      if is_current() and can_start() then
        M.enable_immersive(bufnr)
      end
    end
    return
  end

  state.enabled = true
  bump_token(state)
  M.update_immersive(bufnr)
end

---@param bufnr number
function M.cleanup_buffer(bufnr)
  if immersive_state[bufnr] then
    immersive_state[bufnr] = nil
  end
end

function M.hover_translate()
  local is_current = ui.hover.begin_manual_request()
  if autocmds.defer_untyped(vim.api.nvim_get_current_buf(), is_current, M.hover_translate) then
    return
  end
  local text, _ = parser.get_text_at_cursor()
  if config.translation_error() or not is_current() then
    return
  end
  if not text then
    ui.hover.close()
    vim.notify('No comment or string found', vim.log.levels.INFO)
    return
  end

  translate.translate(text, nil, nil, function(result)
    if not is_current() then
      return
    end
    if result then
      ui.hover.show(result, { source_text = text })
    else
      vim.notify('Translation failed', vim.log.levels.ERROR)
    end
  end, nil, is_current)
end

function M.toggle_auto_hover()
  if not config.config.hover.enabled then
    vim.notify('Auto hover is disabled in config (hover.enabled = false)', vim.log.levels.WARN)
    return
  end

  config.config.hover.auto = not config.config.hover.auto
  if config.config.hover.auto then
    vim.notify('Auto hover enabled', vim.log.levels.INFO)
  else
    autocmds.cleanup_all_timers()
    ui.hover.close()
    vim.notify('Auto hover disabled', vim.log.levels.INFO)
  end
end

---@return number bufnr
---@return number start_line (0-based)
---@return number start_col (0-based)
---@return number end_line (0-based)
---@return number end_col (exclusive, 0-based)
---@return boolean success
local function get_visual_selection_range()
  local bufnr = vim.api.nvim_get_current_buf()
  local mode = vim.fn.mode()

  if mode:match('[vV\22]') then
    vim.cmd('normal! \27')
  end

  local start_pos = vim.api.nvim_buf_get_mark(bufnr, '<')
  local end_pos = vim.api.nvim_buf_get_mark(bufnr, '>')

  local start_line = start_pos[1] - 1
  local start_col = start_pos[2]
  local end_line = end_pos[1] - 1
  local end_col = end_pos[2]

  if start_line < 0 or end_line < 0 then
    return bufnr, 0, 0, 0, 0, false
  end

  if start_line > end_line or (start_line == end_line and start_col > end_col) then
    start_line, end_line = end_line, start_line
    start_col, end_col = end_col, start_col
  end

  local end_line_content = vim.api.nvim_buf_get_lines(bufnr, end_line, end_line + 1, false)[1] or ''
  local end_col_excl = math.min(end_col, #end_line_content)
  local same_position = start_line == end_line and start_col == end_col
  if end_col < #end_line_content and (vim.o.selection ~= 'exclusive' or same_position) then
    -- Visual marks point to the first byte; include the whole final character,
    -- including composing characters. Even exclusive selections include one
    -- character when both endpoints are the same.
    end_col_excl = end_col + vim.fn.byteidx(end_line_content:sub(end_col + 1), 1)
  end

  return bufnr, start_line, start_col, end_line, end_col_excl, true
end

function M.replace_selection()
  if config.translation_error() then
    return
  end
  local settings = config.config
  local mode = vim.fn.mode()
  local visual_mode = mode:match('[vV\22]') and mode or vim.fn.visualmode()
  local bufnr, start_line, start_col, end_line, end_col_excl
  local block, block_selection, text
  if visual_mode == '\22' then
    bufnr = vim.api.nvim_get_current_buf()
    block = require('comment-translate.selection.block')
    block_selection = block.capture()
    if not block_selection then
      vim.notify('No text selected', vim.log.levels.WARN)
      return
    end
    text = block_selection.text
  else
    local success
    bufnr, start_line, start_col, end_line, end_col_excl, success = get_visual_selection_range()
    if not success then
      vim.notify('No text selected', vim.log.levels.WARN)
      return
    end
    local lines =
      vim.api.nvim_buf_get_text(bufnr, start_line, start_col, end_line, end_col_excl, {})
    if #lines == 0 then
      vim.notify('No text selected', vim.log.levels.WARN)
      return
    end
    text = table.concat(lines, '\n')
  end

  if settings ~= config.config then
    return
  end
  if not text or text == '' then
    vim.notify('Selected text is empty', vim.log.levels.WARN)
    return
  end

  local changedtick = vim.b[bufnr].changedtick

  translate.translate(text, nil, nil, function(result)
    if settings ~= config.config then
      return
    end
    if not result then
      vim.notify('Translation failed', vim.log.levels.ERROR)
      return
    end

    if not vim.api.nvim_buf_is_valid(bufnr) then
      return
    end

    if vim.b[bufnr].changedtick ~= changedtick then
      vim.notify('Skipped replacement because the buffer changed', vim.log.levels.WARN)
      return
    end

    if not vim.bo[bufnr].modifiable then
      vim.notify('Skipped replacement because the buffer is not modifiable', vim.log.levels.WARN)
      return
    end

    local result_lines = vim.split(result, '\n', { plain = true })
    if block_selection then
      block.replace(bufnr, block_selection, result_lines)
    else
      vim.api.nvim_buf_set_text(bufnr, start_line, start_col, end_line, end_col_excl, result_lines)
    end

    vim.notify('Replaced with translation', vim.log.levels.INFO)
  end)
end

function M.disable_immersive_globally()
  immersive_global_enabled = false
  ui.virtual_text.clear_all()

  for _, state in pairs(immersive_state) do
    state.enabled = false
    bump_token(state)
  end
end

function M.toggle_immersive(bufnr)
  bufnr = normalize_bufnr(bufnr)
  local state = get_state(bufnr)

  if not immersive_global_enabled and not state.enabled then
    if config.translation_error() then
      return
    end
    immersive_global_enabled = true
    M.enable_immersive(bufnr)
    vim.notify('Immersive translation enabled (globally)', vim.log.levels.INFO)
  else
    M.disable_immersive_globally()
    vim.notify('Immersive translation disabled (globally)', vim.log.levels.INFO)
  end
end

function M.update_immersive(bufnr)
  bufnr = normalize_bufnr(bufnr)
  if ui.hover.is_hover_buffer(bufnr) then
    ui.virtual_text.clear_buf(bufnr)
    return
  end

  local state = get_state(bufnr)
  if not state.enabled then
    -- An explicit update can start a buffer whose initial entry was skipped.
    if not immersive_global_enabled then
      return
    end
    state.enabled = true
  end

  if not vim.api.nvim_buf_is_valid(bufnr) then
    immersive_state[bufnr] = nil
    return
  end

  local is_current = capture_batch(bufnr, state)
  if autocmds.defer_untyped(bufnr, is_current, M.update_immersive) then
    return
  end
  ui.virtual_text.clear_buf(bufnr)

  local comments = parser.get_all_comments(bufnr)
  local items = {}

  for line, text in pairs(comments) do
    if text and text ~= '' then
      table.insert(items, { line = line, text = text })
    end
  end

  table.sort(items, function(a, b)
    return a.line < b.line
  end)

  local total = #items
  if total == 0 then
    -- Use DEBUG level to avoid noise when navigating files without comments
    vim.notify('No comments found', vim.log.levels.DEBUG)
    return
  end

  local index = 1

  local function process_next()
    if not is_current() or config.translation_error() then
      return
    end

    local item = items[index]
    if not item then
      return
    end

    translate.translate(item.text, nil, nil, function(result)
      if not is_current() then
        return
      end

      if result and result ~= '' then
        ui.virtual_text.show(bufnr, item.line, result)
      end

      index = index + 1

      if index <= total then
        process_next()
      end
    end, nil, is_current)
  end

  if config.is_configuring() then
    M.defer_immersive()
  end
  if pending_starts then
    pending_starts[bufnr] = process_next
  else
    process_next()
  end
end

function M.hover_translate_on_demand()
  autocmds.show_hover_on_demand()
end

local function setup_plug_mappings()
  vim.keymap.set('n', '<Plug>(comment-translate-hover)', M.hover_translate, {
    desc = 'Comment Translate: Hover',
    silent = true,
  })

  vim.keymap.set('n', '<Plug>(comment-translate-hover-manual)', M.hover_translate_on_demand, {
    desc = 'Comment Translate: Hover (manual)',
    silent = true,
  })

  vim.keymap.set('x', '<Plug>(comment-translate-replace)', M.replace_selection, {
    desc = 'Comment Translate: Replace selection',
    silent = true,
  })

  vim.keymap.set('n', '<Plug>(comment-translate-toggle)', M.toggle_immersive, {
    desc = 'Comment Translate: Toggle immersive',
    silent = true,
  })

  vim.keymap.set('n', '<Plug>(comment-translate-update)', M.update_immersive, {
    desc = 'Comment Translate: Update immersive',
    silent = true,
  })
end

function M.setup()
  vim.api.nvim_create_user_command('CommentTranslateHover', M.hover_translate, {
    desc = 'Translate comment/string at cursor',
    force = true,
  })

  vim.api.nvim_create_user_command('CommentTranslateReplace', M.replace_selection, {
    desc = 'Replace selected text with translation',
    force = true,
  })

  vim.api.nvim_create_user_command('CommentTranslateToggle', M.toggle_immersive, {
    desc = 'Toggle immersive translation ON/OFF',
    force = true,
  })

  vim.api.nvim_create_user_command('CommentTranslateUpdate', M.update_immersive, {
    desc = 'Update immersive translation',
    force = true,
  })

  vim.api.nvim_create_user_command('CommentTranslateHoverToggle', M.toggle_auto_hover, {
    desc = 'Toggle auto hover ON/OFF',
    force = true,
  })

  setup_plug_mappings()

  local keymaps = config.config.keymaps or {}

  if keymaps.hover and keymaps.hover ~= false then
    vim.keymap.set('n', keymaps.hover, '<Plug>(comment-translate-hover)', {
      desc = 'Comment Translate: Hover',
      remap = true,
    })
  end

  if keymaps.replace and keymaps.replace ~= false then
    vim.keymap.set('x', keymaps.replace, '<Plug>(comment-translate-replace)', {
      desc = 'Comment Translate: Replace',
      remap = true,
    })
  end

  if keymaps.toggle and keymaps.toggle ~= false then
    vim.keymap.set('n', keymaps.toggle, '<Plug>(comment-translate-toggle)', {
      desc = 'Comment Translate: Toggle',
      remap = true,
    })
  end

  if keymaps.hover_manual and keymaps.hover_manual ~= false then
    vim.keymap.set('n', keymaps.hover_manual, '<Plug>(comment-translate-hover-manual)', {
      desc = 'Comment Translate: Hover (manual)',
      remap = true,
    })
  end
end

return M
