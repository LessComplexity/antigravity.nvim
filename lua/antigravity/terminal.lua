--- Module to manage a dedicated split/floating terminal for Antigravity CLI (`agy`).
--- Supports Snacks.nvim, native Neovim terminal, external terminal, none, and custom providers.
---@module 'antigravity.terminal'

local M = {}

local antigravity_server_module = require("antigravity.server.init")
local owned = require("antigravity.terminal.owned")
local tabs_module = require("antigravity.terminal.tabs")
local utils = require("antigravity.utils")

---@type AntigravityTerminalConfig
local defaults = {
  split_side = "right",
  split_width_percentage = 0.30,
  diff_split_width_percentage = nil,
  provider = "auto",
  show_native_term_exit_tip = true,
  terminal_cmd = nil,
  provider_opts = {
    external_terminal_cmd = nil,
  },
  auto_close = true,
  auto_insert = true,
  env = {},
  snacks_win_opts = {},
  fix_streamed_paste = "auto",
  cwd = nil,
  git_repo_cwd = false,
  cwd_provider = nil,
  tabs = tabs_module.merge_config(nil),
}

M.defaults = defaults

local providers = {}

local NON_TUI_SUBCOMMANDS = {
  acp = true,
  agent = true,
  agents = true,
  changelog = true,
  conversations = true,
  help = true,
  install = true,
  mcp = true,
  ["mic-serve"] = true,
  models = true,
  plugin = true,
  plugins = true,
  ["remote-control"] = true,
  update = true,
  usage = true,
}

---@param provider_name string
---@return AntigravityTerminalProvider?
local function load_provider(provider_name)
  if not providers[provider_name] then
    local ok, provider = pcall(require, "antigravity.terminal." .. provider_name)
    if ok then
      providers[provider_name] = provider
    else
      return nil
    end
  end
  return providers[provider_name]
end

---@param provider AntigravityTerminalProvider
---@return AntigravityTerminalProvider?
---@return string?
local function validate_and_enhance_provider(provider)
  if type(provider) ~= "table" then
    return nil, "Custom provider must be a table"
  end

  local required_functions = {
    "setup",
    "open",
    "close",
    "simple_toggle",
    "focus_toggle",
    "get_active_bufnr",
    "is_available",
  }

  for _, func_name in ipairs(required_functions) do
    local func = provider[func_name]
    if not func then
      return nil, "Custom provider missing required function: " .. func_name
    end
    local is_callable = type(func) == "function"
      or (type(func) == "table" and getmetatable(func) and getmetatable(func).__call)
    if not is_callable then
      return nil, "Custom provider field '" .. func_name .. "' must be callable, got: " .. type(func)
    end
  end

  local enhanced_provider = provider
  if not enhanced_provider.toggle then
    enhanced_provider.toggle = function(cmd_string, env_table, effective_config)
      return enhanced_provider.simple_toggle(cmd_string, env_table, effective_config)
    end
  end
  if not enhanced_provider._get_terminal_for_test then
    enhanced_provider._get_terminal_for_test = function()
      return nil
    end
  end

  return enhanced_provider, nil
end

---@return AntigravityTerminalProvider
local function get_provider()
  local logger = require("antigravity.logger")

  if type(defaults.provider) == "table" then
    local custom_provider = defaults.provider --[[@as AntigravityTerminalProvider]]
    local enhanced_provider, error_msg = validate_and_enhance_provider(custom_provider)
    if enhanced_provider then
      local is_available_ok, is_available = pcall(enhanced_provider.is_available)
      if is_available_ok and is_available then
        logger.debug("terminal", "Using custom table provider")
        return enhanced_provider
      else
        local availability_msg = is_available_ok and "provider reports not available" or "error checking availability"
        logger.warn(
          "terminal",
          "Custom table provider configured but " .. availability_msg .. ". Falling back to 'native'."
        )
      end
    else
      logger.warn("terminal", "Invalid custom table provider: " .. error_msg .. ". Falling back to 'native'.")
    end
  elseif defaults.provider == "auto" then
    local snacks_provider = load_provider("snacks")
    if snacks_provider and snacks_provider.is_available() then
      return snacks_provider
    end
  elseif defaults.provider == "snacks" then
    local snacks_provider = load_provider("snacks")
    if snacks_provider and snacks_provider.is_available() then
      return snacks_provider
    else
      logger.warn("terminal", "'snacks' provider configured, but Snacks.nvim not available. Falling back to 'native'.")
    end
  elseif defaults.provider == "external" then
    local external_provider = load_provider("external")
    if external_provider then
      local external_cmd = defaults.provider_opts and defaults.provider_opts.external_terminal_cmd
      local has_external_cmd = false
      if type(external_cmd) == "function" then
        has_external_cmd = true
      elseif type(external_cmd) == "string" and external_cmd ~= "" and external_cmd:find("%%s") then
        has_external_cmd = true
      end
      if has_external_cmd then
        return external_provider
      else
        logger.warn(
          "terminal",
          "'external' provider configured, but provider_opts.external_terminal_cmd not properly set. Falling back to 'native'."
        )
      end
    end
  elseif defaults.provider == "native" then
    logger.debug("terminal", "Using native terminal provider")
  elseif defaults.provider == "none" then
    local none_provider = load_provider("none")
    if none_provider then
      logger.debug("terminal", "Using no-op terminal provider ('none')")
      return none_provider
    else
      logger.warn("terminal", "'none' provider configured but failed to load. Falling back to 'native'.")
    end
  elseif type(defaults.provider) == "string" then
    logger.warn(
      "terminal",
      "Invalid provider configured: " .. tostring(defaults.provider) .. ". Defaulting to 'native'."
    )
  else
    logger.warn(
      "terminal",
      "Invalid provider type: " .. type(defaults.provider) .. ". Must be string or table. Defaulting to 'native'."
    )
  end

  local native_provider = load_provider("native")
  if not native_provider then
    error("Antigravity: Critical error - native terminal provider failed to load")
  end
  return native_provider
end

---@param opts_override table?
---@return table
local function build_config(opts_override)
  local effective_config = vim.deepcopy(defaults)
  if type(opts_override) == "table" then
    local validators = {
      split_side = function(val)
        return val == "left" or val == "right"
      end,
      split_width_percentage = function(val)
        return type(val) == "number" and val > 0 and val < 1
      end,
      snacks_win_opts = function(val)
        return type(val) == "table"
      end,
      tabs = function(val)
        return type(val) == "table"
      end,
      cwd = function(val)
        return val == nil or type(val) == "string"
      end,
      git_repo_cwd = function(val)
        return type(val) == "boolean"
      end,
      cwd_provider = function(val)
        local t = type(val)
        if t == "function" then
          return true
        end
        if t == "table" then
          local mt = getmetatable(val)
          return mt and mt.__call ~= nil
        end
        return false
      end,
    }
    for key, val in pairs(opts_override) do
      if effective_config[key] ~= nil and validators[key] and validators[key](val) then
        effective_config[key] = val
      end
    end
  end

  local cwd_ctx = {
    file = (function()
      local path = vim.fn.expand("%:p")
      if type(path) == "string" and path ~= "" then
        return path
      end
      return nil
    end)(),
    cwd = vim.fn.getcwd(),
  }
  cwd_ctx.file_dir = cwd_ctx.file and vim.fn.fnamemodify(cwd_ctx.file, ":h") or nil

  local resolved_cwd = nil
  local requested_cwd = nil
  if effective_config.cwd_provider then
    local ok_p, res = pcall(effective_config.cwd_provider, cwd_ctx)
    if ok_p and type(res) == "string" and res ~= "" then
      requested_cwd = res
    end
  end
  if not requested_cwd and type(effective_config.cwd) == "string" and effective_config.cwd ~= "" then
    requested_cwd = effective_config.cwd
  end
  if requested_cwd then
    resolved_cwd = require("antigravity.cwd").expand_leading(requested_cwd)
  end
  if not resolved_cwd and effective_config.git_repo_cwd then
    local ok_r, cwd_mod = pcall(require, "antigravity.cwd")
    if ok_r and cwd_mod and type(cwd_mod.git_root) == "function" then
      resolved_cwd = cwd_mod.git_root(cwd_ctx.file_dir or cwd_ctx.cwd)
    end
  end

  return {
    split_side = effective_config.split_side,
    split_width_percentage = effective_config.split_width_percentage,
    auto_close = effective_config.auto_close,
    auto_insert = effective_config.auto_insert,
    snacks_win_opts = effective_config.snacks_win_opts,
    cwd = resolved_cwd,
    tabs = tabs_module.merge_config(effective_config.tabs, defaults.tabs),
  }
end

---@param bufnr number?
---@return boolean
local function is_terminal_visible(bufnr)
  if not bufnr then
    return false
  end

  local bufinfo = vim.fn.getbufinfo(bufnr)
  if not (bufinfo and #bufinfo > 0) then
    return false
  end
  for _, win in ipairs(bufinfo[1].windows or {}) do
    if vim.api.nvim_win_is_valid(win) then
      local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
      if not (ok and cfg and cfg.hide == true) then
        return true
      end
    end
  end
  return false
end

---@param ... string?
---@return string
local function no_proxy_with_loopback(...)
  local entries = {}
  local seen = {}

  local function add_entry(entry)
    entry = entry:gsub("^%s+", ""):gsub("%s+$", "")
    if entry ~= "" and not seen[entry] then
      seen[entry] = true
      entries[#entries + 1] = entry
    end
  end

  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" then
      for entry in value:gmatch("[^,]+") do
        add_entry(entry)
      end
    end
  end

  for _, host in ipairs({ "localhost", "127.0.0.1", "::1" }) do
    add_entry(host)
  end

  return table.concat(entries, ",")
end

---Check whether the user's ~/.gemini/antigravity-cli/settings.json already configures a `title` command.
---@return boolean
local function user_has_custom_title_setting()
  local ok_path, settings_path = pcall(vim.fn.expand, "~/.gemini/antigravity-cli/settings.json")
  if not ok_path or type(settings_path) ~= "string" then
    return false
  end
  local f = io.open(settings_path, "r")
  if not f then
    return false
  end
  local content = f:read("*a")
  f:close()
  if not content or content == "" then
    return false
  end
  local ok_json, decoded = pcall(vim.json.decode, content)
  if ok_json and type(decoded) == "table" and type(decoded.title) == "table" and type(decoded.title.command) == "string" then
    return decoded.title.command ~= "" and decoded.title.enabled ~= false
  end
  return false
end

---Write/return cached session-only --settings JSON file that wires `scripts/agy_title.lua`.
---@return string|nil path
local function ensure_title_settings_file()
  local root = utils.plugin_root()
  if not root then
    return nil
  end
  local script_path = root .. "scripts/agy_title.lua"
  if vim.fn.filereadable(script_path) ~= 1 then
    return nil
  end

  local cache_dir = vim.fn.stdpath("cache") .. "/antigravity_nvim"
  local ok_mk = pcall(vim.fn.mkdir, cache_dir, "p")
  if not ok_mk then
    return nil
  end

  local escaped_script = script_path:gsub("\\", "\\\\"):gsub('"', '\\"')
  local payload = vim.json.encode({
    title = {
      type = "command",
      command = 'nvim --clean -l "' .. escaped_script .. '"',
    },
  })

  local settings_file = cache_dir .. "/title_settings.json"
  local existing_f = io.open(settings_file, "r")
  if existing_f then
    local existing = existing_f:read("*a")
    existing_f:close()
    if existing == payload then
      return settings_file
    end
  end

  local f = io.open(settings_file, "wb")
  if not f then
    return nil
  end
  f:write(payload)
  f:close()
  return settings_file
end

---Determine whether session-only `--settings` title sync should be injected for `base_cmd` + `cmd_args`.
---@param base_cmd string
---@param cmd_args string?
---@return string|nil settings_file
local function resolve_title_settings_file(base_cmd, cmd_args)
  local tabs_cfg = defaults.tabs or {}
  if tabs_cfg.enabled == false or tabs_cfg.use_term_title == false or tabs_cfg.sync_cli_title == false then
    return nil
  end

  -- Only inject when running agy/antigravity (not a custom test/shell binary like `sh -c ...`).
  local argv = utils.parse_command(base_cmd)
  local exe = argv[1] and vim.fn.fnamemodify(argv[1], ":t"):lower() or ""
  if exe ~= "agy" and exe ~= "agy.exe" and exe ~= "antigravity" and exe ~= "antigravity.exe" then
    return nil
  end

  local full = cmd_args and (base_cmd .. " " .. cmd_args) or base_cmd
  if
    full:find("%-%-settings", 1)
    or full:find("%-%-help", 1)
    or full:find("%s%-h%s", 1)
    or full:match("%s%-h$")
    or full:find("%-%-version", 1)
  then
    return nil
  end

  if cmd_args and cmd_args ~= "" then
    local first_arg = utils.parse_command(cmd_args)[1]
    if first_arg and NON_TUI_SUBCOMMANDS[first_arg] then
      return nil
    end
  end

  if tabs_cfg.sync_cli_title == "auto" and user_has_custom_title_setting() then
    return nil
  end

  return ensure_title_settings_file()
end

---Gets the Antigravity CLI command string and necessary environment variables.
---@param cmd_args string?
---@return string cmd_string
---@return table env_table
local function get_antigravity_command_and_env(cmd_args)
  local cmd_from_config = defaults.terminal_cmd
  local base_cmd = (cmd_from_config and cmd_from_config ~= "") and cmd_from_config or "agy"

  local settings_file = resolve_title_settings_file(base_cmd, cmd_args)
  local cmd_string = base_cmd
  if settings_file then
    local escaped = settings_file:gsub("\\", "\\\\"):gsub('"', '\\"')
    cmd_string = cmd_string .. ' --settings "' .. escaped .. '"'
  end
  if cmd_args and cmd_args ~= "" then
    cmd_string = cmd_string .. " " .. cmd_args
  end

  local env_table = {
    ANTIGRAVITY_NVIM_INTEGRATION = "true",
  }

  local port_val = antigravity_server_module.state.port
  if port_val then
    env_table["ANTIGRAVITY_NVIM_PORT"] = tostring(port_val)
  end

  local ok_main, main_mod = pcall(require, "antigravity")
  if ok_main and main_mod and main_mod.state then
    if main_mod.state.lock_path then
      env_table["ANTIGRAVITY_NVIM_LOCKFILE"] = tostring(main_mod.state.lock_path)
    end
  end

  for key, value in pairs(defaults.env) do
    env_table[key] = value
  end

  local combined_no_proxy =
    no_proxy_with_loopback(os.getenv("no_proxy"), os.getenv("NO_PROXY"), env_table["no_proxy"], env_table["NO_PROXY"])
  env_table["no_proxy"] = combined_no_proxy
  env_table["NO_PROXY"] = combined_no_proxy

  return cmd_string, env_table
end

---Exposed helper for testing command & env generation.
M._get_command_and_env = get_antigravity_command_and_env

---@param opts_override table?
---@param cmd_args string?
---@return boolean
local function ensure_terminal_visible_no_focus(opts_override, cmd_args)
  local provider = get_provider()

  if provider.ensure_visible then
    provider.ensure_visible()
    return true
  end

  local active_bufnr = provider.get_active_bufnr()
  if is_terminal_visible(active_bufnr) then
    return true
  end

  local effective_config = build_config(opts_override)
  local cmd_string, env_table = get_antigravity_command_and_env(cmd_args)
  provider.open(cmd_string, env_table, effective_config, false)
  return true
end

---@param user_term_config AntigravityTerminalConfig?
---@param p_terminal_cmd string?
---@param p_env table?
function M.setup(user_term_config, p_terminal_cmd, p_env)
  if user_term_config == nil then
    user_term_config = {}
  elseif type(user_term_config) ~= "table" then
    vim.notify("antigravity.terminal.setup expects a table or nil for user_term_config", vim.log.levels.WARN)
    user_term_config = {}
  end

  if p_terminal_cmd == nil or type(p_terminal_cmd) == "string" then
    defaults.terminal_cmd = p_terminal_cmd
  else
    vim.notify(
      "antigravity.terminal.setup: Invalid terminal_cmd provided: " .. tostring(p_terminal_cmd) .. ". Using default.",
      vim.log.levels.WARN
    )
    defaults.terminal_cmd = nil
  end

  if p_env == nil or type(p_env) == "table" then
    defaults.env = p_env or {}
  else
    vim.notify(
      "antigravity.terminal.setup: Invalid env provided: " .. tostring(p_env) .. ". Using empty table.",
      vim.log.levels.WARN
    )
    defaults.env = {}
  end

  for k, v in pairs(user_term_config) do
    if k == "split_side" then
      if v == "left" or v == "right" then
        defaults.split_side = v
      else
        vim.notify("antigravity.terminal.setup: Invalid value for split_side: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "split_width_percentage" then
      if type(v) == "number" and v > 0 and v < 1 then
        defaults.split_width_percentage = v
      else
        vim.notify(
          "antigravity.terminal.setup: Invalid value for split_width_percentage: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "diff_split_width_percentage" then
      if v == nil or (type(v) == "number" and v > 0 and v < 1) then
        defaults.diff_split_width_percentage = v
      else
        vim.notify(
          "antigravity.terminal.setup: Invalid value for diff_split_width_percentage: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "provider" then
      if type(v) == "table" or v == "snacks" or v == "native" or v == "external" or v == "auto" or v == "none" then
        defaults.provider = v
      else
        local kept = type(defaults.provider) == "table" and "the custom provider table"
          or ("'" .. tostring(defaults.provider) .. "'")
        vim.notify(
          "antigravity.terminal.setup: Invalid value for provider: " .. tostring(v) .. ". Keeping " .. kept .. ".",
          vim.log.levels.WARN
        )
      end
    elseif k == "provider_opts" then
      if type(v) == "table" then
        defaults[k] = defaults[k] or {}
        for opt_k, opt_v in pairs(v) do
          if opt_k == "external_terminal_cmd" then
            if opt_v == nil or type(opt_v) == "string" or type(opt_v) == "function" then
              defaults[k][opt_k] = opt_v
            else
              vim.notify(
                "antigravity.terminal.setup: Invalid value for provider_opts.external_terminal_cmd: "
                  .. tostring(opt_v),
                vim.log.levels.WARN
              )
            end
          else
            defaults[k][opt_k] = opt_v
          end
        end
      else
        vim.notify("antigravity.terminal.setup: Invalid value for provider_opts: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "show_native_term_exit_tip" then
      if type(v) == "boolean" then
        defaults.show_native_term_exit_tip = v
      else
        vim.notify(
          "antigravity.terminal.setup: Invalid value for show_native_term_exit_tip: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "auto_close" then
      if type(v) == "boolean" then
        defaults.auto_close = v
      else
        vim.notify("antigravity.terminal.setup: Invalid value for auto_close: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "auto_insert" then
      if type(v) == "boolean" then
        defaults.auto_insert = v
      else
        vim.notify("antigravity.terminal.setup: Invalid value for auto_insert: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "snacks_win_opts" then
      if type(v) == "table" then
        defaults.snacks_win_opts = v
      else
        vim.notify("antigravity.terminal.setup: Invalid value for snacks_win_opts", vim.log.levels.WARN)
      end
    elseif k == "fix_streamed_paste" then
      if type(v) == "boolean" or v == "auto" then
        defaults.fix_streamed_paste = v
      else
        vim.notify(
          "antigravity.terminal.setup: Invalid value for fix_streamed_paste: "
            .. tostring(v)
            .. " (expected true, false, or 'auto')",
          vim.log.levels.WARN
        )
      end
    elseif k == "cwd" then
      if v == nil or type(v) == "string" then
        defaults.cwd = v
      else
        vim.notify("antigravity.terminal.setup: Invalid value for cwd: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "git_repo_cwd" then
      if type(v) == "boolean" then
        defaults.git_repo_cwd = v
      else
        vim.notify("antigravity.terminal.setup: Invalid value for git_repo_cwd: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "cwd_provider" then
      local t = type(v)
      if t == "function" then
        defaults.cwd_provider = v
      elseif t == "table" then
        local mt = getmetatable(v)
        if mt and mt.__call then
          defaults.cwd_provider = v
        else
          vim.notify(
            "antigravity.terminal.setup: cwd_provider table is not callable (missing __call)",
            vim.log.levels.WARN
          )
        end
      else
        vim.notify("antigravity.terminal.setup: Invalid cwd_provider type: " .. tostring(t), vim.log.levels.WARN)
      end
    elseif k == "tabs" then
      defaults.tabs = tabs_module.merge_config(v, defaults.tabs)
    else
      if k ~= "terminal_cmd" then
        vim.notify("antigravity.terminal.setup: Unknown configuration key: " .. k, vim.log.levels.WARN)
      end
    end
  end

  tabs_module.setup_highlights()
  get_provider().setup(defaults)
  require("antigravity.terminal.paste_fix").apply(defaults.fix_streamed_paste)
end

function M.open(opts_override, cmd_args)
  local effective_config = build_config(opts_override)
  local cmd_string, env_table = get_antigravity_command_and_env(cmd_args)
  get_provider().open(cmd_string, env_table, effective_config)
end

function M.close()
  get_provider().close()
end

function M.simple_toggle(opts_override, cmd_args)
  local effective_config = build_config(opts_override)
  local cmd_string, env_table = get_antigravity_command_and_env(cmd_args)
  get_provider().simple_toggle(cmd_string, env_table, effective_config)
end

function M.focus_toggle(opts_override, cmd_args)
  local effective_config = build_config(opts_override)
  local cmd_string, env_table = get_antigravity_command_and_env(cmd_args)
  get_provider().focus_toggle(cmd_string, env_table, effective_config)
end

function M.toggle_open_no_focus(opts_override, cmd_args)
  ensure_terminal_visible_no_focus(opts_override, cmd_args)
end

function M.ensure_visible(opts_override, cmd_args)
  ensure_terminal_visible_no_focus(opts_override, cmd_args)
end

function M.hide_float(tab)
  local provider = get_provider()
  if not provider.hide_float then
    return false
  end
  return provider.hide_float(tab) == true
end

function M.toggle(opts_override, cmd_args)
  M.simple_toggle(opts_override, cmd_args)
end

function M.get_active_terminal_bufnr()
  return get_provider().get_active_bufnr()
end

function M.get_all_terminal_bufnrs()
  local provider = get_provider()
  if type(provider.get_all_bufnrs) == "function" then
    return provider.get_all_bufnrs()
  end
  local active = provider.get_active_bufnr()
  return active and { active } or {}
end

---Returns whether an active in-editor terminal buffer exists with a live job channel.
---@return boolean
function M.is_active_terminal_alive()
  local bufnr = M.get_active_terminal_bufnr()
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return false
  end
  if owned.job_ended(bufnr) then
    return false
  end
  local chan = (vim.b[bufnr] and vim.b[bufnr].terminal_job_id) or (vim.bo[bufnr] and vim.bo[bufnr].channel)
  return chan ~= nil and chan ~= 0
end

---Returns the `vim.loop.now()` timestamp (ms) when the active terminal session started, if known.
---@return number|nil
function M.get_active_session_started_at()
  local provider = get_provider()
  if type(provider.get_active_started_at_ms) == "function" then
    return provider.get_active_started_at_ms()
  end
  return nil
end

---Returns whether the configured provider runs Antigravity outside Neovim ("external" or "none").
---@return boolean
function M.is_external_provider()
  local p = defaults.provider
  if p == "none" then
    return true
  end
  if p == "external" then
    local cmd = defaults.provider_opts and defaults.provider_opts.external_terminal_cmd
    return type(cmd) == "function" or (type(cmd) == "string" and cmd ~= "" and cmd:find("%%s") ~= nil)
  end
  return false
end

function M.new_session(opts_override, cmd_args)
  local logger = require("antigravity.logger")
  local effective_config = build_config(opts_override)
  local cmd_string, env_table = get_antigravity_command_and_env(cmd_args)
  local provider = get_provider()

  if type(provider.new_session) == "function" then
    return provider.new_session(cmd_string, env_table, effective_config, {
      focus = opts_override and opts_override.focus,
      name = opts_override and opts_override.name,
      cmd_args = cmd_args,
    })
  end

  logger.warn("terminal", "Configured terminal provider does not support multiple session tabs; falling back to open.")
  provider.open(cmd_string, env_table, effective_config)
  return nil
end

function M.list_sessions()
  local provider = get_provider()
  if type(provider.list_sessions) == "function" then
    return provider.list_sessions()
  end
  local active = provider.get_active_bufnr()
  if active then
    return {
      {
        index = 1,
        id = 1,
        bufnr = active,
        name = "Antigravity",
        active = true,
        alive = true,
        created_at = os.time(),
        cmd_args = nil,
      },
    }
  end
  return {}
end

function M.get_active_session()
  local provider = get_provider()
  if type(provider.get_active_session) == "function" then
    return provider.get_active_session()
  end
  local sessions = M.list_sessions()
  return sessions[1]
end

function M.select_session(index, opts)
  local logger = require("antigravity.logger")
  local provider = get_provider()
  if type(provider.switch_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  local sessions = M.list_sessions()
  if #sessions == 0 then
    logger.info("terminal", "No Antigravity sessions running")
    return false
  end
  if type(index) ~= "number" or index < 1 or index > #sessions then
    logger.warn("terminal", string.format("Antigravity session %s does not exist (%d open)", tostring(index), #sessions))
    return false
  end
  return provider.switch_session(index, build_config(), opts)
end

function M.select_session_by_id(id, opts)
  local provider = get_provider()
  if type(provider.switch_session_by_id) ~= "function" then
    return false
  end
  return provider.switch_session_by_id(id, build_config(), opts)
end

function M.next_session(opts)
  local logger = require("antigravity.logger")
  local provider = get_provider()
  if type(provider.next_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  if not provider.next_session(build_config(), opts) then
    logger.info("terminal", "No Antigravity sessions running")
    return false
  end
  return true
end

function M.prev_session(opts)
  local logger = require("antigravity.logger")
  local provider = get_provider()
  if type(provider.prev_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  if not provider.prev_session(build_config(), opts) then
    logger.info("terminal", "No Antigravity sessions running")
    return false
  end
  return true
end

function M.close_session(index)
  local provider = get_provider()
  if type(provider.close_session) == "function" then
    return provider.close_session(index)
  end
  provider.close()
  return true
end

function M.close_session_by_id(id)
  local provider = get_provider()
  if type(provider.close_session_by_id) == "function" then
    return provider.close_session_by_id(id)
  end
  return false
end

function M.close_all()
  local provider = get_provider()
  if type(provider.close_all) == "function" then
    provider.close_all()
  else
    provider.close()
  end
end

function M.rename_session(name, index)
  local logger = require("antigravity.logger")
  local provider = get_provider()
  if type(provider.rename_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  if not provider.rename_session(index, name) then
    logger.warn("terminal", "No active Antigravity session to rename.")
    return false
  end
  return true
end

function M.pick_session()
  local sessions = M.list_sessions()
  local items = {}
  for _, sess in ipairs(sessions) do
    table.insert(items, sess)
  end
  table.insert(items, { is_new = true })

  vim.ui.select(items, {
    prompt = "Antigravity Sessions:",
    format_item = function(item)
      if item.is_new then
        return "+ New Antigravity session"
      end
      return tabs_module.format_session_label(item)
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.is_new then
      M.new_session()
    else
      M.select_session_by_id(choice.id, { focus = true })
    end
  end)
end

---Sends raw text to the active Antigravity terminal's PTY job channel.
---@param text string
---@param opts { submit?: boolean, focus?: boolean, bracketed_paste?: boolean }?
---@return boolean success
function M.send_to_terminal(text, opts)
  local logger = require("antigravity.logger")

  if type(text) ~= "string" or text == "" then
    logger.warn("terminal", "send_to_terminal: no text provided")
    return false
  end

  opts = opts or {}
  local submit = opts.submit ~= false
  local force_bracketed_paste = opts.bracketed_paste == true

  local bufnr = M.get_active_terminal_bufnr()
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    local provider_name = type(defaults.provider) == "string" and defaults.provider or "custom"
    if provider_name == "none" or provider_name == "external" then
      logger.warn(
        "terminal",
        string.format(
          "Cannot send text: terminal.provider=%q runs Antigravity outside Neovim, so there is no pane to "
            .. "write to. Use the 'native' or 'snacks' provider to send text programmatically.",
          provider_name
        )
      )
    else
      logger.warn("terminal", "Cannot send text: no Antigravity terminal is currently running.")
    end
    return false
  end

  local chan = vim.b[bufnr] and vim.b[bufnr].terminal_job_id
  if not chan or chan == 0 then
    chan = vim.bo[bufnr].channel
  end
  if not chan or chan == 0 then
    logger.warn("terminal", "Cannot send text: no terminal job channel for buffer " .. tostring(bufnr))
    return false
  end

  local normalized = (text:gsub("\r\n", "\n"):gsub("\r", "\n"))
  local payload = normalized
  if force_bracketed_paste or string.find(normalized, "\n", 1, true) then
    payload = "\27[200~" .. normalized .. "\27[201~"
  end
  if submit then
    payload = payload .. "\r"
  end

  local ok_send, written = pcall(vim.fn.chansend, chan, payload)
  if not ok_send or written == 0 then
    logger.warn(
      "terminal",
      "Cannot send text: the Antigravity terminal channel is closed (the process may have exited)."
    )
    return false
  end
  logger.debug(
    "terminal",
    string.format(
      "send_to_terminal: wrote %d byte(s) to channel %s (submit=%s, bracketed_paste=%s)",
      #payload,
      tostring(chan),
      tostring(submit),
      tostring(force_bracketed_paste)
    )
  )

  if opts.focus then
    M.open()
  end

  return true
end

function M._get_managed_terminal_for_test()
  local provider = get_provider()
  if provider and provider._get_terminal_for_test then
    return provider._get_terminal_for_test()
  end
  return nil
end

return M
