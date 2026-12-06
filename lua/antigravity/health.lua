--- Health check for antigravity.nvim, run via :checkhealth antigravity
--- Verifies prerequisites (Neovim version, `agy` CLI, terminal provider)
--- and reports live integration state (Streamable HTTP MCP server, lock file,
--- MCP bridge registration, active sessions, connected clients) without launching anything.
---@module 'antigravity.health'
local M = {}

local health = vim.health or require("health")
local start = health.start or health.report_start
local ok = health.ok or health.report_ok
local warn = health.warn or health.report_warn
local error_ = health.error or health.report_error
local info = health.info or health.report_info or ok

---@param cmd string
---@return string executable
local function executable_of(cmd)
  assert(type(cmd) == "string" and cmd ~= "", "cmd must be a non-empty string")
  return cmd:match("^(%S+)") or cmd
end

local function check_neovim()
  if vim.fn.has("nvim-0.8.0") == 1 then
    ok("Neovim >= 0.8.0")
  else
    error_("Neovim >= 0.8.0 is required")
  end
end

---@param antigravity table
local function check_setup(antigravity)
  if antigravity.state.initialized then
    ok("antigravity.nvim " .. antigravity.version:string() .. " is set up")
    return true
  end
  error_("setup() has not been called", { 'Call require("antigravity").setup() (or use your plugin manager\'s opts)' })
  return false
end

---@param config table
local function check_cli(config)
  local terminal_cmd = config.terminal_cmd
  local cmd = (terminal_cmd and terminal_cmd ~= "") and terminal_cmd or "agy"
  local exe = executable_of(cmd)

  if vim.fn.executable(exe) ~= 1 then
    error_(("Antigravity CLI not found: '%s' is not executable"):format(exe), {
      "Install Antigravity CLI: https://antigravity.google/docs/install",
      "Or set `terminal_cmd` in setup() to the full path of the CLI",
    })
    return
  end

  ok(("Antigravity CLI found: %s (%s)"):format(exe, vim.fn.exepath(exe)))

  local version_ok, output = pcall(vim.fn.system, { exe, "--version" })
  if version_ok and vim.v.shell_error == 0 then
    info("CLI version: " .. vim.trim(output))
  else
    warn(("'%s --version' failed; the configured command may not be the Antigravity CLI"):format(exe))
  end
end

---@param config table
local function check_terminal_provider(config)
  local provider = config.terminal and config.terminal.provider or "auto"
  if type(provider) == "table" then
    info("Terminal provider: custom (table)")
    return
  end

  if provider == "auto" or provider == "snacks" then
    local has_snacks = pcall(require, "snacks")
    if has_snacks then
      ok(("Terminal provider '%s': snacks.nvim available"):format(provider))
    elseif provider == "snacks" then
      error_("Terminal provider 'snacks' configured but snacks.nvim is not installed")
    else
      ok("Terminal provider 'auto': snacks.nvim not installed, will fall back to native terminal")
    end
  elseif provider == "external" then
    local cmd = config.terminal.provider_opts and config.terminal.provider_opts.external_terminal_cmd
    if cmd and (type(cmd) == "function" or cmd:find("%%s")) then
      ok("Terminal provider 'external' configured")
    else
      error_("Terminal provider 'external' requires provider_opts.external_terminal_cmd containing '%s'")
    end
  else
    ok(("Terminal provider: %s"):format(provider))
  end
end

---@param antigravity table
local function check_server_and_mcp(antigravity)
  local server = require("antigravity.server.init")
  local status = server.get_status()

  if not status.running then
    warn("Streamable HTTP MCP server is not running", {
      "The server starts automatically when auto_start = true (default)",
      "Or start it manually with :AntigravityStart",
    })
  else
    ok(("Streamable HTTP MCP server running on http://127.0.0.1:%d/mcp"):format(status.port))

    local lockfile = require("antigravity.lockfile")
    local lock_path = lockfile.lock_dir .. "/" .. tostring(status.port) .. ".lock"
    if vim.fn.filereadable(lock_path) == 1 then
      ok("Lock file present: " .. lock_path)
    else
      local uv = vim.uv or vim.loop
      local stat = uv.fs_stat(lock_path)
      if stat and stat.type ~= "directory" then
        error_("Lock file exists but cannot be read: " .. lock_path, {
          "Make the file readable by you (mode 600), or restart with :AntigravityStop and :AntigravityStart",
        })
      else
        error_("Lock file missing: " .. lock_path, {
          "Restart the integration with :AntigravityStop and :AntigravityStart",
        })
      end
    end

    if antigravity.is_mcp_connected() then
      ok(("MCP client(s) connected: %d"):format(status.client_count))
    else
      info("No MCP client connected yet (launch Antigravity with :Antigravity)")
    end
  end

  local mcp_ok, mcp_config = pcall(require, "antigravity.mcp_config")
  if mcp_ok and mcp_config then
    local mstatus = mcp_config.status()
    if mstatus.error then
      warn("Could not read Antigravity MCP config: " .. tostring(mstatus.error))
    elseif mstatus.registered then
      if mstatus.disabled then
        warn("MCP bridge is registered in " .. mstatus.config_path .. " but disabled")
      elseif mstatus.matches_current and mstatus.bridge_exists then
        ok("MCP stdio bridge registered in " .. mstatus.config_path)
      else
        warn("MCP bridge entry in " .. mstatus.config_path .. " points to a different path", {
          "Run :AntigravityMcpInstall to update it to " .. tostring(mstatus.bridge_path),
        })
      end
    else
      info("MCP stdio bridge not yet registered in " .. mstatus.config_path .. " (run :AntigravityMcpInstall to enable IDE tools in `agy`)")
    end
  end

  local term_ok, terminal = pcall(require, "antigravity.terminal")
  if term_ok and terminal and type(terminal.list_sessions) == "function" then
    local sessions = terminal.list_sessions()
    info(("Active terminal session(s): %d"):format(#sessions))
  end
end

function M.check()
  start("antigravity.nvim")

  check_neovim()

  local loaded, antigravity = pcall(require, "antigravity")
  if not loaded then
    error_("Could not load antigravity module: " .. tostring(antigravity))
    return
  end

  if not check_setup(antigravity) then
    return
  end

  check_cli(antigravity.state.config)
  check_terminal_provider(antigravity.state.config)
  check_server_and_mcp(antigravity)
end

return M
