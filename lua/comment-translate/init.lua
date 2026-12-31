local M = {}

local setup_complete = false
local config
local commands
local parser
local translate
local ui
local autocmds

local function load_modules()
  if config then
    return true
  end

  local ok, err = pcall(function()
    config = require('comment-translate.config')
    commands = require('comment-translate.commands')
    parser = require('comment-translate.parser')
    translate = require('comment-translate.translate')
    ui = require('comment-translate.ui')
    autocmds = require('comment-translate.autocmds')
  end)

  if not ok then
    vim.notify(
      'comment-translate: Failed to load modules - ' .. tostring(err),
      vim.log.levels.ERROR
    )
    return false
  end

  return true
end

local function cancel_pending()
  ui.hover.cancel_pending()
  commands.disable_immersive_globally()
end

---@param user_config? table
function M.setup(user_config)
  if not load_modules() or not config.setup(user_config, cancel_pending) then
    return
  end

  commands.setup()

  autocmds.setup_hover(config, parser, translate, ui)
  autocmds.setup_immersive(commands, ui, config.config.immersive.enabled)

  if config.config.immersive.enabled then
    commands.init_immersive_globally()
  end

  setup_complete = true
end

function M._is_setup()
  return setup_complete
end

return M
