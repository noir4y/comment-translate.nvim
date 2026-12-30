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

local function tab_width(pos, line)
  local row, col = pos[2], pos[3]
  if line:sub(col, col) ~= '\t' then
    return 0
  end
  -- Without virtual editing the cursor covers the entire tab.
  local cells = vim.fn.virtcol({ row, col }, 1)
  if cells[1] ~= cells[2] then
    return pos[4] <= cells[2] - cells[1] and 0 or nil
  end
  -- A wrap prefix inside the tab cannot be distinguished from selected cells.
  if vim.wo.wrap and (vim.o.showbreak ~= '' or vim.wo.breakindent) then
    local right = vim.fn.win_screenpos(0)[2] + vim.fn.winwidth(0) - 1
    local endcol = vim.fn.screenpos(0, row, col).endcol
    if endcol == 0 or endcol > right then
      return nil
    end
  end
  local start = cells[1]
  local bytes = vim.fn.byteidx(line:sub(col), 1)
  local past = vim.fn.virtcol({ row, col + bytes }, 1)[1]
  -- A wrap prefix or padding before a wide character belongs to the next byte.
  while past > start and vim.fn.virtcol2col(0, row, past - 1) > col do
    past = past - 1
  end
  if pos[4] >= past - start then
    return nil
  end
  return past - start, bytes
end

local function span_positions(mode)
  if mode ~= 'v' then
    return vim.fn.getpos("'<"), vim.fn.getpos("'>")
  end
  local first, last = vim.fn.getpos('v'), vim.fn.getpos('.')
  for i = 2, 4 do
    if first[i] > last[i] then
      return last, first
    elseif first[i] < last[i] then
      break
    end
  end
  return first, last
end

local function capture_span(bufnr, first, last)
  if first[2] == 0 or last[2] == 0 then
    return nil
  end
  local start_line, start_col, left_pad = first[2] - 1, first[3] - 1, first[4]
  local end_line, end_col, offset = last[2] - 1, last[3] - 1, last[4]
  local same_byte = start_line == end_line and start_col == end_col
  local line = vim.fn.getline(last[2])
  local start_width, start_bytes
  if left_pad > 0 then
    start_width, start_bytes = tab_width(first, vim.fn.getline(first[2]))
    if start_width == 0 then
      left_pad = 0
    elseif not start_width or start_bytes ~= 1 then
      return nil
    end
  end
  local end_width, end_bytes = tab_width(last, line)
  if not end_width then
    return nil
  elseif end_width == 0 then
    offset = 0
  end
  local include = vim.o.selection ~= 'exclusive' or (same_byte and left_pad == offset)

  local past, right_pad = math.min(end_col, #line), 0
  local covered = offset + (include and 1 or 0)
  if end_width > 0 and covered > 0 then
    past = end_col + end_bytes
    right_pad = end_width - covered
    if right_pad > 0 and end_bytes ~= 1 then
      return nil
    end
  elseif include and end_col < #line then
    -- Include the entire final character and its composing characters.
    past = end_col + vim.fn.byteidx(line:sub(end_col + 1), 1)
  end

  local lines = vim.api.nvim_buf_get_text(bufnr, start_line, start_col, end_line, past, {})
  -- Expand only split tabs. Both marks can refer to the same byte.
  if left_pad > 0 then
    lines[1] = string.rep(' ', start_width) .. lines[1]:sub(2)
  end
  if right_pad > 0 and not (same_byte and left_pad > 0) then
    lines[#lines] = lines[#lines]:sub(1, -2) .. string.rep(' ', end_width)
  end
  local text = table.concat(lines, '\n')
  return {
    start_line = start_line,
    start_col = start_col,
    end_line = end_line,
    end_col = past,
    left_pad = left_pad,
    right_pad = right_pad,
    text = text:sub(left_pad + 1, #text - right_pad),
  }
end

local function capture_saved_span(bufnr, first, last)
  local restore = false
  for _, pos in ipairs({ first, last }) do
    local line, col = vim.fn.getline(pos[2]), pos[3]
    local byte = line:sub(col, col)
    if col > #line + 1 or byte:match('[\128-\191]') then
      return nil
    end
    if byte ~= '\t' and byte ~= '' and pos[4] > 0 then
      local char = vim.fn.strcharpart(line:sub(col), 0, 1)
      if pos[4] >= vim.fn.strwidth(char) then
        return nil
      end
    end
    if byte == '\t' or (pos == last and col > 1 and line:sub(col - 1, col - 1) == '\t') then
      restore = true
    end
  end
  if not restore then
    return capture_span(bufnr, first, last)
  end

  local winid, view = vim.api.nvim_get_current_win(), vim.fn.winsaveview()
  local changedtick = vim.b[bufnr].changedtick
  local function same_window()
    return vim.api.nvim_get_current_win() == winid and vim.api.nvim_get_current_buf() == bufnr
  end
  local function same_position(saved, active)
    local row, col = saved[2], saved[3]
    return row == active[2]
      and col == active[3]
      and (saved[4] == active[4] or vim.fn.getline(row):sub(col, col) ~= '\t')
  end

  -- ModeChanged can enable or disable virtual editing while Visual is active.
  vim.cmd('silent keepjumps normal! gv')
  if same_window() and vim.fn.mode() == 's' then
    vim.cmd('silent keepjumps normal! \7')
  end
  if not same_window() or vim.fn.mode() ~= 'v' then
    return nil
  end
  local start, finish = span_positions('v')
  local selection
  if same_position(first, start) and same_position(last, finish) then
    selection = capture_span(bufnr, first, last)
  end
  vim.cmd('silent keepjumps normal! \27')
  if same_window() then
    -- gv can clamp a saved tab offset. Keep the original marks on retry.
    if not selection and vim.b[bufnr].changedtick == changedtick then
      vim.fn.setpos("'<", first)
      vim.fn.setpos("'>", last)
    end
    vim.fn.winrestview(view)
  end
  return selection
end

local function replace_span(bufnr, span, lines)
  lines[1] = string.rep(' ', span.left_pad) .. lines[1]
  lines[#lines] = lines[#lines] .. string.rep(' ', span.right_pad)
  vim.api.nvim_buf_set_text(
    bufnr,
    span.start_line,
    span.start_col,
    span.end_line,
    span.end_col,
    lines
  )
end

function M.replace_selection()
  if config.translation_error() then
    return
  end
  local settings = config.config
  local mode = vim.fn.mode()
  local visual_mode = mode:match('[vV\22]') and mode or vim.fn.visualmode()
  local bufnr = vim.api.nvim_get_current_buf()
  local changedtick = vim.b[bufnr].changedtick
  local block, selection
  if visual_mode == '\22' then
    block = require('comment-translate.selection.block')
    selection = block.capture()
  else
    if mode == 'V' then
      vim.cmd('normal! \27')
      if vim.api.nvim_get_current_buf() ~= bufnr then
        return
      end
    end
    local first, last = span_positions(mode)
    if visual_mode == 'v' and mode ~= 'v' then
      selection = capture_saved_span(bufnr, first, last)
    else
      selection = capture_span(bufnr, first, last)
    end
    if mode == 'v' then
      -- ModeChanged can change how the selected tab cells are displayed.
      vim.cmd('normal! \27')
    end
  end

  if
    settings ~= config.config
    or vim.api.nvim_get_current_buf() ~= bufnr
    or vim.b[bufnr].changedtick ~= changedtick
  then
    return
  end
  if not selection then
    vim.notify('No text selected', vim.log.levels.WARN)
    return
  end
  local text = selection.text
  if not text or text == '' then
    vim.notify('Selected text is empty', vim.log.levels.WARN)
    return
  end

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
    if block then
      block.replace(bufnr, selection, result_lines)
    else
      replace_span(bufnr, selection, result_lines)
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
