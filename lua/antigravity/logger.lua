---@brief [[
--- Centralized logger for Antigravity Neovim integration.
--- Provides level-based logging.
---@brief ]]
---@module 'antigravity.logger'
local M = {}

M.levels = {
  ERROR = 1,
  WARN = 2,
  INFO = 3,
  DEBUG = 4,
  TRACE = 5,
}

local level_values = {
  error = M.levels.ERROR,
  warn = M.levels.WARN,
  info = M.levels.INFO,
  debug = M.levels.DEBUG,
  trace = M.levels.TRACE,
}

local current_log_level_value = M.levels.INFO

---Setup the logger module
---@param plugin_config AntigravityConfig The configuration table.
function M.setup(plugin_config)
  local conf = plugin_config

  if conf and conf.log_level and level_values[conf.log_level] then
    current_log_level_value = level_values[conf.log_level]
  else
    vim.notify(
      "Antigravity Logger: Invalid or missing log_level in configuration (received: "
        .. tostring(conf and conf.log_level)
        .. "). Defaulting to INFO.",
      vim.log.levels.WARN
    )
    current_log_level_value = M.levels.INFO
  end
end

local NAME = "[Antigravity] "

local SHORT_LEVEL = { [M.levels.ERROR] = "ERROR: ", [M.levels.WARN] = "WARN: " }

---@param level integer
---@param prefix string "[Antigravity] [component] [LEVEL]"
---@param message string
---@return string
local function fit_command_line(level, prefix, message)
  message = message:gsub("%s+", " ")
  local width = vim.v.echospace
  local text = prefix .. " " .. message
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  text = (width >= 2 * #NAME and NAME or "") .. (SHORT_LEVEL[level] or "") .. message
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local ellipsis = width >= 3 and "..." or ""
  local room = math.max(width - #ellipsis, 0)
  local count = room
  local cut = vim.fn.strcharpart(text, 0, count)
  while vim.fn.strdisplaywidth(cut) > room do
    count = count - 1
    cut = vim.fn.strcharpart(text, 0, count)
  end
  return cut .. ellipsis
end

local function log(level, component, message_parts, one_line)
  if level > current_log_level_value then
    return
  end

  local prefix = "[Antigravity]"
  if component then
    prefix = prefix .. " [" .. component .. "]"
  end

  local level_name = "UNKNOWN"
  for name, val in pairs(M.levels) do
    if val == level then
      level_name = name
      break
    end
  end
  prefix = prefix .. " [" .. level_name .. "]"

  local message = ""
  for i, part in ipairs(message_parts) do
    if i > 1 then
      message = message .. " "
    end
    if type(part) == "table" or type(part) == "boolean" then
      message = message .. vim.inspect(part)
    else
      message = message .. tostring(part)
    end
  end

  vim.schedule(function()
    local text = one_line and fit_command_line(level, prefix, message) or prefix .. " " .. message
    if level == M.levels.ERROR then
      vim.notify(text, vim.log.levels.ERROR, { title = "Antigravity Error" })
    elseif level == M.levels.WARN then
      vim.notify(text, vim.log.levels.WARN, { title = "Antigravity Warning" })
    else
      vim.api.nvim_echo({ { text, "Normal" } }, true, {})
    end
  end)
end

function M.error(component, ...)
  if type(component) ~= "string" then
    log(M.levels.ERROR, nil, { component, ... })
  else
    log(M.levels.ERROR, component, { ... })
  end
end

function M.warn(component, ...)
  if type(component) ~= "string" then
    log(M.levels.WARN, nil, { component, ... })
  else
    log(M.levels.WARN, component, { ... })
  end
end

function M.info(component, ...)
  if type(component) ~= "string" then
    log(M.levels.INFO, nil, { component, ... })
  else
    log(M.levels.INFO, component, { ... })
  end
end

---@param level_name "error"|"warn"|"info"
---@param component string
---@param message string
function M.one_line(level_name, component, message)
  local level = level_values[level_name]
  assert(level and level <= M.levels.INFO, "one_line takes error, warn or info, not " .. tostring(level_name))
  log(level, component, { message }, current_log_level_value < M.levels.DEBUG)
end

---@param level_name AntigravityLogLevel
---@return boolean
function M.is_level_enabled(level_name)
  local level_value = level_values[level_name]
  if not level_value then
    return false
  end
  return level_value <= current_log_level_value
end

function M.debug(component, ...)
  if type(component) ~= "string" then
    log(M.levels.DEBUG, nil, { component, ... })
  else
    log(M.levels.DEBUG, component, { ... })
  end
end

function M.trace(component, ...)
  if type(component) ~= "string" then
    log(M.levels.TRACE, nil, { component, ... })
  else
    log(M.levels.TRACE, component, { ... })
  end
end

return M
