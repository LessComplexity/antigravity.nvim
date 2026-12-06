---Helper for registering/unregistering the antigravity.nvim stdio MCP bridge
---in Antigravity CLI's ~/.gemini/config/mcp_config.json.
---@module 'antigravity.mcp_config'

local M = {}

local utils = require("antigravity.utils")
local uv = vim.uv or vim.loop

M.SERVER_NAME = "neovim"

M.EAGER_TOOLS = {
  getCurrentSelection = { eager = true },
  getLatestSelection = { eager = true },
  getOpenEditors = { eager = true },
  getDiagnostics = { eager = true },
  openFile = { eager = true },
  openDiff = { eager = true },
}

---Resolve default Antigravity MCP config path.
---@param opts? { config_path?: string }
---@return string
function M.get_config_path(opts)
  if opts and type(opts.config_path) == "string" and opts.config_path ~= "" then
    return utils.expand_tilde(opts.config_path)
  end
  return vim.fn.expand("~/.gemini/config/mcp_config.json")
end

---Resolve the bundled scripts/mcp_stdio_bridge.lua path.
---@return string|nil
function M.get_bridge_script_path()
  local root = utils.plugin_root()
  if not root then
    return nil
  end
  return root .. "scripts/mcp_stdio_bridge.lua"
end

---@param path string
---@return table|nil data
---@return string|nil err
local function read_config(path)
  local stat = uv.fs_stat(path)
  if not stat then
    return { mcpServers = {} }, nil
  end
  local f, open_err = io.open(path, "r")
  if not f then
    return nil, "Failed to read " .. path .. ": " .. tostring(open_err)
  end
  local content = f:read("*a")
  f:close()
  if not content or vim.trim(content) == "" then
    return { mcpServers = {} }, nil
  end
  local ok, decoded = pcall(vim.json.decode, content)
  if not ok or type(decoded) ~= "table" then
    return nil, "Failed to parse JSON in " .. path .. ": " .. tostring(decoded)
  end
  if type(decoded.mcpServers) ~= "table" then
    decoded.mcpServers = {}
  end
  return decoded, nil
end

---@param path string
---@param data table
---@return boolean ok
---@return string|nil err
local function write_config_atomic(path, data)
  local dir = vim.fn.fnamemodify(path, ":h")
  local mk_ok, mk_err = pcall(vim.fn.mkdir, dir, "p")
  if not mk_ok then
    return false, "Failed to create directory " .. dir .. ": " .. tostring(mk_err)
  end

  local ok_json, encoded = pcall(vim.json.encode, data)
  if not ok_json or not encoded then
    return false, "Failed to encode JSON: " .. tostring(encoded)
  end

  local tmp = path .. ".tmp." .. vim.fn.getpid() .. "." .. string.format("%d", uv.hrtime())
  local f, open_err = io.open(tmp, "wb")
  if not f then
    return false, "Failed to write temp file " .. tmp .. ": " .. tostring(open_err)
  end
  f:write(encoded .. "\n")
  f:close()

  local ren_ok, ren_err = os.rename(tmp, path)
  if not ren_ok then
    pcall(os.remove, tmp)
    return false, "Failed to replace " .. path .. ": " .. tostring(ren_err)
  end
  return true, nil
end

---Inspect current registration status in mcp_config.json.
---@param opts? { config_path?: string, server_name?: string }
---@return table status
function M.status(opts)
  local config_path = M.get_config_path(opts)
  local server_name = (opts and opts.server_name) or M.SERVER_NAME
  local bridge_path = M.get_bridge_script_path()
  local bridge_exists = bridge_path ~= nil and vim.fn.filereadable(bridge_path) == 1

  local data, err = read_config(config_path)
  if not data then
    return {
      registered = false,
      matches_current = false,
      config_path = config_path,
      bridge_path = bridge_path,
      bridge_exists = bridge_exists,
      error = err,
    }
  end

  local entry = data.mcpServers and data.mcpServers[server_name]
  if type(entry) ~= "table" then
    return {
      registered = false,
      matches_current = false,
      config_path = config_path,
      bridge_path = bridge_path,
      bridge_exists = bridge_exists,
    }
  end

  local matches = false
  if bridge_path and type(entry.args) == "table" then
    for _, arg in ipairs(entry.args) do
      if arg == bridge_path then
        matches = true
        break
      end
    end
  end

  return {
    registered = true,
    disabled = entry.disabled == true,
    matches_current = matches,
    config_path = config_path,
    bridge_path = bridge_path,
    bridge_exists = bridge_exists,
    entry = entry,
  }
end

---Register the antigravity.nvim stdio MCP bridge in mcp_config.json.
---@param opts? { config_path?: string, server_name?: string, nvim_cmd?: string }
---@return boolean ok
---@return string message
function M.install(opts)
  local config_path = M.get_config_path(opts)
  local server_name = (opts and opts.server_name) or M.SERVER_NAME
  local bridge_path = M.get_bridge_script_path()
  if not bridge_path or vim.fn.filereadable(bridge_path) ~= 1 then
    return false, "Bridge script not found: " .. tostring(bridge_path)
  end

  local data, read_err = read_config(config_path)
  if not data then
    return false, read_err or "Failed to read MCP config"
  end

  local nvim_cmd = (opts and opts.nvim_cmd) or "nvim"
  data.mcpServers[server_name] = {
    command = nvim_cmd,
    args = { "--clean", "-l", bridge_path },
    timeoutSeconds = -1,
    tools = vim.deepcopy(M.EAGER_TOOLS),
  }

  local ok, write_err = write_config_atomic(config_path, data)
  if not ok then
    return false, write_err or "Failed to write MCP config"
  end

  return true, string.format("Registered MCP server '%s' in %s", server_name, config_path)
end

---Remove the antigravity.nvim stdio MCP bridge from mcp_config.json.
---@param opts? { config_path?: string, server_name?: string }
---@return boolean ok
---@return string message
function M.uninstall(opts)
  local config_path = M.get_config_path(opts)
  local server_name = (opts and opts.server_name) or M.SERVER_NAME

  local data, read_err = read_config(config_path)
  if not data then
    return false, read_err or "Failed to read MCP config"
  end

  if not data.mcpServers or data.mcpServers[server_name] == nil then
    return true, string.format("MCP server '%s' is not registered in %s", server_name, config_path)
  end

  data.mcpServers[server_name] = nil
  local ok, write_err = write_config_atomic(config_path, data)
  if not ok then
    return false, write_err or "Failed to write MCP config"
  end

  return true, string.format("Removed MCP server '%s' from %s", server_name, config_path)
end

return M
