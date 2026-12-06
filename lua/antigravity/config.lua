---@brief [[
--- Manages configuration for the Antigravity Neovim integration.
--- Provides default settings, validation, and application of user-defined configurations.
---@brief ]]
---@module 'antigravity.config'

local M = {}

---@type AntigravityConfig
M.defaults = {
  port_range = { min = 10000, max = 65535 },
  auto_start = true,
  terminal_cmd = nil,
  env = {}, -- Custom environment variables for Antigravity terminal
  log_level = "info",
  track_selection = true,
  focus_after_send = false,
  visual_demotion_delay_ms = 50,
  connection_wait_delay = 1200, -- Milliseconds to wait after launch/connection before flushing queued @ mentions
  connection_timeout = 10000,
  queue_timeout = 5000, -- Kept for config compatibility
  diff_opts = {
    layout = "vertical",
    open_in_new_tab = false,
    keep_terminal_focus = false,
    hide_terminal_in_new_tab = false,
    on_new_file_reject = "keep_empty",
    auto_resize_terminal = true,
  },
  -- `value` is passed verbatim to `agy --model`. Matches `agy models`.
  models = {
    { name = "Gemini 4 Neon (High)", value = "gemini-4-neon-high" },
    { name = "Gemini 4 Neon (XHigh)", value = "gemini-4-neon-xhigh" },
    { name = "Gemini 4 Neon (Medium)", value = "gemini-4-neon-medium" },
    { name = "Gemini 4 Neon (Low)", value = "gemini-4-neon-low" },
    { name = "Gemini 4 Carbon (High)", value = "gemini-4-carbon-high" },
    { name = "Gemini 4 Carbon (Medium)", value = "gemini-4-carbon-medium" },
    { name = "Gemini 4 Carbon (Low)", value = "gemini-4-carbon-low" },
    { name = "Gemini 4 Hydrogen (High)", value = "gemini-4-hydrogen-high" },
    { name = "Gemini 4 Hydrogen (XHigh)", value = "gemini-4-hydrogen-xhigh" },
    { name = "Gemini 4 Hydrogen (Medium)", value = "gemini-4-hydrogen-medium" },
    { name = "Gemini 4 Hydrogen (Low)", value = "gemini-4-hydrogen-low" },
    { name = "Orchestrator (Neon)", value = "gemini-pro-orchestrator-neon" },
    { name = "Orchestrator (Carbon)", value = "gemini-pro-orchestrator" },
    { name = "Orchestrator (Argon)", value = "gemini-pro-orchestrator-argon" },
    { name = "Claude Opus 5.5 (High)", value = "claude-opus-5-5-high" },
    { name = "Claude Opus 5.5 (Medium)", value = "claude-opus-5-5-medium" },
    { name = "Claude Opus 5.5 (Low)", value = "claude-opus-5-5-low" },
    { name = "Claude Sonnet 5.5 (High)", value = "claude-sonnet-5-5-high" },
    { name = "Claude Sonnet 5.5 (Medium)", value = "claude-sonnet-5-5-medium" },
    { name = "Claude Sonnet 5.5 (Low)", value = "claude-sonnet-5-5-low" },
  },
  terminal = {
    provider = "auto",
    provider_opts = {
      external_terminal_cmd = nil,
    },
    tabs = {
      enabled = true,
      show_winbar = true,
      show_when_single = false,
      show_close_button = true,
      show_new_button = true,
      show_index = true,
      max_name_length = 18,
      keymaps = false,
      unlist_buffers = false,
      use_term_title = true,
      sync_cli_title = "auto",
      route_mentions_to_active = true,
    },
  },
}

---Validates the provided configuration table.
---Throws an error if any validation fails.
---@param config table
---@return boolean
function M.validate(config)
  assert(
    type(config.port_range) == "table"
      and type(config.port_range.min) == "number"
      and type(config.port_range.max) == "number"
      and config.port_range.min > 0
      and config.port_range.max <= 65535
      and config.port_range.min <= config.port_range.max,
    "Invalid port range"
  )

  assert(type(config.auto_start) == "boolean", "auto_start must be a boolean")

  assert(config.terminal_cmd == nil or type(config.terminal_cmd) == "string", "terminal_cmd must be nil or a string")

  assert(type(config.terminal) == "table", "terminal must be a table")

  if config.terminal.provider_opts then
    assert(type(config.terminal.provider_opts) == "table", "terminal.provider_opts must be a table")

    if config.terminal.provider_opts.external_terminal_cmd then
      local cmd_type = type(config.terminal.provider_opts.external_terminal_cmd)
      assert(
        cmd_type == "string" or cmd_type == "function",
        "terminal.provider_opts.external_terminal_cmd must be a string or function"
      )
      if cmd_type == "string" and config.terminal.provider_opts.external_terminal_cmd ~= "" then
        assert(
          config.terminal.provider_opts.external_terminal_cmd:find("%%s"),
          "terminal.provider_opts.external_terminal_cmd must contain '%s' placeholder for the Antigravity command"
        )
      end
    end
  end

  if config.terminal.tabs ~= nil then
    assert(type(config.terminal.tabs) == "table", "terminal.tabs must be a table")
    local bool_keys = {
      "enabled",
      "show_winbar",
      "show_when_single",
      "show_close_button",
      "show_new_button",
      "show_index",
      "keymaps",
      "unlist_buffers",
      "use_term_title",
      "route_mentions_to_active",
    }
    for _, key in ipairs(bool_keys) do
      if config.terminal.tabs[key] ~= nil then
        assert(type(config.terminal.tabs[key]) == "boolean", "terminal.tabs." .. key .. " must be a boolean")
      end
    end
    if config.terminal.tabs.sync_cli_title ~= nil then
      local v = config.terminal.tabs.sync_cli_title
      assert(
        type(v) == "boolean" or v == "auto",
        "terminal.tabs.sync_cli_title must be a boolean or 'auto'"
      )
    end
    if config.terminal.tabs.max_name_length ~= nil then
      assert(
        type(config.terminal.tabs.max_name_length) == "number" and config.terminal.tabs.max_name_length >= 2,
        "terminal.tabs.max_name_length must be a number >= 2"
      )
    end
  end

  local valid_log_levels = { "trace", "debug", "info", "warn", "error" }
  local is_valid_log_level = false
  for _, level in ipairs(valid_log_levels) do
    if config.log_level == level then
      is_valid_log_level = true
      break
    end
  end
  assert(is_valid_log_level, "log_level must be one of: " .. table.concat(valid_log_levels, ", "))

  assert(type(config.track_selection) == "boolean", "track_selection must be a boolean")
  if config.focus_after_send ~= nil then
    assert(type(config.focus_after_send) == "boolean", "focus_after_send must be a boolean")
  end

  assert(
    type(config.visual_demotion_delay_ms) == "number" and config.visual_demotion_delay_ms >= 0,
    "visual_demotion_delay_ms must be a non-negative number"
  )

  assert(
    type(config.connection_wait_delay) == "number" and config.connection_wait_delay >= 0,
    "connection_wait_delay must be a non-negative number"
  )

  assert(
    type(config.connection_timeout) == "number" and config.connection_timeout > 0,
    "connection_timeout must be a positive number"
  )

  assert(type(config.queue_timeout) == "number" and config.queue_timeout > 0, "queue_timeout must be a positive number")

  assert(type(config.diff_opts) == "table", "diff_opts must be a table")
  if config.diff_opts.layout ~= nil then
    assert(
      config.diff_opts.layout == "vertical"
        or config.diff_opts.layout == "horizontal"
        or config.diff_opts.layout == "unified",
      "diff_opts.layout must be 'vertical', 'horizontal', or 'unified'"
    )
  end
  if config.diff_opts.open_in_new_tab ~= nil then
    assert(type(config.diff_opts.open_in_new_tab) == "boolean", "diff_opts.open_in_new_tab must be a boolean")
  end
  if config.diff_opts.keep_terminal_focus ~= nil then
    assert(type(config.diff_opts.keep_terminal_focus) == "boolean", "diff_opts.keep_terminal_focus must be a boolean")
  end
  if config.diff_opts.hide_terminal_in_new_tab ~= nil then
    assert(
      type(config.diff_opts.hide_terminal_in_new_tab) == "boolean",
      "diff_opts.hide_terminal_in_new_tab must be a boolean"
    )
  end
  if config.diff_opts.on_new_file_reject ~= nil then
    assert(
      type(config.diff_opts.on_new_file_reject) == "string"
        and (
          config.diff_opts.on_new_file_reject == "keep_empty" or config.diff_opts.on_new_file_reject == "close_window"
        ),
      "diff_opts.on_new_file_reject must be 'keep_empty' or 'close_window'"
    )
  end
  if config.diff_opts.auto_resize_terminal ~= nil then
    assert(type(config.diff_opts.auto_resize_terminal) == "boolean", "diff_opts.auto_resize_terminal must be a boolean")
  end

  if config.diff_opts.auto_close_on_accept ~= nil then
    assert(type(config.diff_opts.auto_close_on_accept) == "boolean", "diff_opts.auto_close_on_accept must be a boolean")
  end
  if config.diff_opts.show_diff_stats ~= nil then
    assert(type(config.diff_opts.show_diff_stats) == "boolean", "diff_opts.show_diff_stats must be a boolean")
  end
  if config.diff_opts.vertical_split ~= nil then
    assert(type(config.diff_opts.vertical_split) == "boolean", "diff_opts.vertical_split must be a boolean")
  end
  if config.diff_opts.open_in_current_tab ~= nil then
    assert(type(config.diff_opts.open_in_current_tab) == "boolean", "diff_opts.open_in_current_tab must be a boolean")
  end

  assert(type(config.env) == "table", "env must be a table")
  for key, value in pairs(config.env) do
    assert(type(key) == "string", "env keys must be strings")
    assert(type(value) == "string", "env values must be strings")
  end

  assert(type(config.models) == "table", "models must be a table")
  assert(#config.models > 0, "models must not be empty")

  for i, model in ipairs(config.models) do
    assert(type(model) == "table", "models[" .. i .. "] must be a table")
    assert(type(model.name) == "string" and model.name ~= "", "models[" .. i .. "].name must be a non-empty string")
    assert(type(model.value) == "string" and model.value ~= "", "models[" .. i .. "].value must be a non-empty string")
  end

  return true
end

---Applies user configuration on top of default settings and validates the result.
---@param user_config table|nil
---@return AntigravityConfig
function M.apply(user_config)
  local config = vim.deepcopy(M.defaults)

  if user_config then
    if vim.tbl_deep_extend then
      config = vim.tbl_deep_extend("force", config, user_config)
    else
      for k, v in pairs(user_config) do
        config[k] = v
      end
    end
  end

  if config.diff_opts then
    local d = config.diff_opts
    if type(d.vertical_split) == "boolean" then
      d.layout = d.vertical_split and "vertical" or "horizontal"
    end
    if type(d.open_in_current_tab) == "boolean" then
      d.open_in_new_tab = not d.open_in_current_tab
    end
  end

  M.validate(config)

  return config
end

return M
