---@brief [[
--- Antigravity Neovim Integration
--- Integrates Google Antigravity CLI (`agy`) with Neovim: multi-session tabs,
--- context @-mentions, visual & explorer selection sending, Streamable HTTP MCP
--- server with zero-dependency stdio bridge, live selection tracking, and native
--- blocking Neovim diffs.
---@brief ]]

---@module 'antigravity'
local M = {}

local logger = require("antigravity.logger")
local uv = vim.uv or vim.loop

--- Current plugin version loaded from VERSION at repository root.
---@type AntigravityVersion
M.version = {
  major = 0,
  minor = 0,
  patch = 0,
  prerelease = "unknown",
  string = function(self)
    local version = string.format("%d.%d.%d", self.major, self.minor, self.patch)
    if self.prerelease then
      version = version .. "-" .. self.prerelease
    end
    return version
  end,
}

do
  local root = debug.getinfo(1, "S").source:match("^@(.-)lua[/\\]antigravity[/\\]init%.lua$")
  local file = root and io.open(root .. "VERSION", "r")
  if file then
    local text = file:read("*l") or ""
    file:close()
    local major, minor, patch, prerelease = text:match("^(%d+)%.(%d+)%.(%d+)%-?(%S*)%s*$")
    if major then
      M.version.major, M.version.minor, M.version.patch = tonumber(major), tonumber(minor), tonumber(patch)
      M.version.prerelease = prerelease ~= "" and prerelease or nil
    end
  end
end

---@type AntigravityState
M.state = {
  config = require("antigravity.config").defaults,
  server = nil,
  port = nil,
  auth_token = nil,
  lock_path = nil,
  initialized = false,
  mention_queue = {},
  recent_mentions = {},
  mention_timer = nil,
  connection_timer = nil,
}

---Check if any MCP client is connected to the Streamable HTTP server.
---@return boolean
function M.is_mcp_connected()
  if not M.state.server then
    return false
  end
  local server_module = require("antigravity.server.init")
  local status = server_module.get_status()
  if not status.running then
    return false
  end
  if status.clients and #status.clients > 0 then
    for _, info in ipairs(status.clients) do
      if info.state == "connected" and info.handshake_complete == true then
        return true
      end
    end
    return false
  end
  return status.client_count and status.client_count > 0
end

---Check if Antigravity is connected (either via MCP client or live in-editor terminal).
---@return boolean
function M.is_connected()
  if M.is_mcp_connected() then
    return true
  end
  local ok_t, terminal = pcall(require, "antigravity.terminal")
  if ok_t and terminal and type(terminal.is_active_terminal_alive) == "function" then
    return terminal.is_active_terminal_alive()
  end
  return false
end

local debounce_delay = 50
local inter_message_delay = 25

---@return AntigravityMention[]
local function mention_queue()
  M.state.mention_queue = M.state.mention_queue or {}
  return M.state.mention_queue
end

---@param name "mention_timer"|"connection_timer"
local function stop_timer(name)
  local timer = M.state[name]
  if timer then
    M.state[name] = nil
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

---@param name "mention_timer"|"connection_timer"
---@param delay number
---@param fn function
local function start_timer(name, delay, fn)
  stop_timer(name)
  local timer = assert(uv.new_timer(), "cannot create the @ mention " .. name)
  M.state[name] = timer
  timer:start(math.max(0, math.floor(delay)), 0, function()
    vim.schedule(function()
      if M.state[name] == timer then
        stop_timer(name)
        fn()
      end
    end)
  end)
end

local function clear_mention_queue()
  local queue = mention_queue()
  if #queue > 0 then
    logger.debug("queue", "Clearing " .. #queue .. " queued @ mentions")
  end
  M.state.mention_queue = {}
  stop_timer("mention_timer")
  stop_timer("connection_timer")
end

---Fire `User AntigravitySendComplete` autocmd synchronously.
---@param file_path string
---@param start_line number|nil
---@param end_line number|nil
---@param mention_text string
---@param context string|nil
local function fire_send_complete(file_path, start_line, end_line, mention_text, context)
  if not (vim.api and vim.api.nvim_exec_autocmds) then
    return
  end
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = "AntigravitySendComplete",
    modeline = false,
    data = {
      file_path = file_path,
      start_line = start_line,
      end_line = end_line,
      mention_text = mention_text,
      context = context,
    },
  })
end

---Format a file path for @ mention (absolute path, trailing `/` for directories).
---@param file_path string
---@return string formatted_path
---@return boolean is_directory
function M._format_path_for_at_mention(file_path)
  if not file_path or type(file_path) ~= "string" or file_path == "" then
    error("format_path_for_at_mention: file_path must be a non-empty string")
  end

  if not package.loaded["busted"] and not M._skip_path_existence_check_for_test then
    if vim.fn.filereadable(file_path) == 0 and vim.fn.isdirectory(file_path) == 0 then
      error("format_path_for_at_mention: path does not exist: " .. file_path)
    end
  end

  local input = file_path:sub(1, 1) == "~" and ("./" .. file_path) or file_path
  local formatted_path = vim.fn.fnamemodify(input, ":p")
  local is_windows = vim.fn.has("win32") == 1
  local is_directory = vim.fn.isdirectory(formatted_path) == 1
  if is_directory and not formatted_path:match(is_windows and "[/\\]$" or "/$") then
    formatted_path = formatted_path .. "/"
  end
  assert(is_windows or formatted_path:sub(1, 1) == "/", "expected an absolute path, got: " .. formatted_path)

  return formatted_path, is_directory
end

---Format a CLI `@` mention string suitable for Antigravity CLI's prompt box.
---Converts paths strictly inside `base_cwd` to workspace-relative paths, quotes paths
---containing whitespace, converts 0-indexed lines to 1-indexed `#L<start>[-<end>]`,
---and appends a trailing space.
---@param formatted_path string Absolute path (directories end with `/`)
---@param start_line number|nil 0-indexed start line
---@param end_line number|nil 0-indexed end line
---@param base_cwd string|nil Optional workspace root (defaults to `vim.fn.getcwd()`)
---@return string mention_text
function M._format_cli_mention(formatted_path, start_line, end_line, base_cwd)
  local cwd = base_cwd or (vim.fn and vim.fn.getcwd and vim.fn.getcwd()) or ""
  local display_path = formatted_path

  if cwd ~= "" then
    local norm_cwd = cwd:gsub("[/\\]+$", "")
    if norm_cwd ~= "" and norm_cwd ~= "/" then
      local prefix_slash = norm_cwd .. "/"
      if formatted_path:sub(1, #prefix_slash) == prefix_slash then
        display_path = formatted_path:sub(#prefix_slash + 1)
      end
    end
  end

  if display_path:find("%s") then
    display_path = '"' .. display_path:gsub('"', '\\"') .. '"'
  end

  local line_suffix = ""
  if type(start_line) == "number" then
    local s1 = math.floor(start_line) + 1
    local e1 = (type(end_line) == "number" and end_line >= start_line) and (math.floor(end_line) + 1) or s1
    if e1 > s1 then
      line_suffix = string.format("#L%d-%d", s1, e1)
    else
      line_suffix = string.format("#L%d", s1)
    end
  end

  return "@" .. display_path .. line_suffix .. " "
end

---@param file_path string
---@param start_line number|nil
---@param end_line number|nil
---@return table|nil mention
---@return string|nil err
local function format_mention(file_path, start_line, end_line)
  local ok, formatted_path, is_directory = pcall(M._format_path_for_at_mention, file_path)
  if not ok then
    return nil, formatted_path
  end

  if is_directory and (start_line or end_line) then
    logger.debug("command", "Line numbers ignored for directory: " .. formatted_path)
    start_line = nil
    end_line = nil
  end

  local mention_text = M._format_cli_mention(formatted_path, start_line, end_line)
  return {
    file_path = formatted_path,
    start_line = start_line,
    end_line = end_line,
    is_directory = is_directory,
    mention_text = mention_text,
  }
end

---Record a mention in `M.state.recent_mentions` (capped at 50 entries).
---@param mention table
local function record_recent_mention(mention)
  M.state.recent_mentions = M.state.recent_mentions or {}
  table.insert(M.state.recent_mentions, {
    filePath = mention.file_path,
    lineStart = mention.start_line,
    lineEnd = mention.end_line,
    mentionText = mention.mention_text,
    timestamp = os.time(),
  })
  while #M.state.recent_mentions > 50 do
    table.remove(M.state.recent_mentions, 1)
  end
end

---Resolve the MCP client ID belonging to the active terminal session tab (when matched by PID).
---@return string|nil
local function resolve_active_client_id()
  if not M.state.server then
    return nil
  end
  local tabs_cfg = M.state.config and M.state.config.terminal and M.state.config.terminal.tabs
  if type(tabs_cfg) == "table" and tabs_cfg.route_mentions_to_active == false then
    return nil
  end
  local term_ok, terminal = pcall(require, "antigravity.terminal")
  if not term_ok or not terminal or type(terminal.get_active_terminal_bufnr) ~= "function" then
    return nil
  end
  local active_bufnr = terminal.get_active_terminal_bufnr()
  if not (active_bufnr and vim.api and vim.api.nvim_buf_is_valid and vim.api.nvim_buf_is_valid(active_bufnr)) then
    return nil
  end
  local chan = (vim.b and vim.b[active_bufnr] and vim.b[active_bufnr].terminal_job_id) or nil
  if (not chan or chan == 0) and vim.bo and vim.bo[active_bufnr] then
    chan = vim.bo[active_bufnr].channel
  end
  if not chan or chan == 0 or not (vim.fn and vim.fn.jobpid) then
    return nil
  end
  local ok_pid, job_pid = pcall(vim.fn.jobpid, chan)
  if not ok_pid or type(job_pid) ~= "number" or job_pid <= 0 then
    return nil
  end

  local status_ok, status = pcall(M.state.server.get_status)
  if not status_ok or type(status) ~= "table" or type(status.clients) ~= "table" then
    return nil
  end

  local owned = require("antigravity.terminal.owned")
  local best_id = nil
  local best_connected_at = -1
  for _, info in ipairs(status.clients) do
    if
      info.state == "connected"
      and info.handshake_complete == true
      and type(info.pid) == "number"
      and owned.pid_is_descendant(info.pid, job_pid)
    then
      local connected_at = type(info.connected_at) == "number" and info.connected_at or 0
      if connected_at >= best_connected_at then
        best_connected_at = connected_at
        best_id = info.id
      end
    end
  end
  return best_id
end

---Broadcast an `at_mentioned` notification over MCP SSE if any client is listening.
---@param mention table
local function notify_mcp_mention(mention)
  if not M.state.server then
    return
  end
  local params = {
    filePath = mention.file_path,
    lineStart = mention.start_line,
    lineEnd = mention.end_line,
    mentionText = mention.mention_text,
  }
  local target_id = resolve_active_client_id()
  if target_id and type(M.state.server.send_to_client_id) == "function" then
    if M.state.server.send_to_client_id(target_id, "at_mentioned", params) then
      return
    end
  end
  if type(M.state.server.broadcast) == "function" then
    M.state.server.broadcast("at_mentioned", params)
  end
end

---Calculate milliseconds until the active in-editor terminal is ready to receive pasted mentions.
---Returns 0 when ready, >0 when still starting up, or nil when no live terminal exists.
---@return number|nil wait_ms
local function ms_until_terminal_ready()
  local terminal = require("antigravity.terminal")
  if not terminal.is_active_terminal_alive() then
    return nil
  end
  if M.state.config and M.state.config.disable_broadcast_debouncing then
    return 0
  end
  local wait_delay = (M.state.config and M.state.config.connection_wait_delay) or 1200
  local started_at = terminal.get_active_session_started_at()
  if not started_at then
    return 0
  end
  local elapsed = uv.now() - started_at
  if elapsed >= wait_delay then
    return 0
  end
  return math.max(0, wait_delay - elapsed)
end

local schedule_mention_flush

local function expire_mentions()
  if ms_until_terminal_ready() == 0 then
    schedule_mention_flush(inter_message_delay)
    return
  end
  local queue = mention_queue()
  local now = uv.now()
  local expired = 0
  while expired < #queue and queue[expired + 1].deadline <= now do
    expired = expired + 1
  end
  if expired > 0 then
    logger.error("queue", "Timeout - clearing " .. expired .. " queued @ mention(s) before Antigravity became ready")
    for _ = 1, expired do
      table.remove(queue, 1)
    end
  end
  if #queue == 0 then
    clear_mention_queue()
  else
    start_timer("connection_timer", math.max(1, queue[1].deadline - now), expire_mentions)
  end
end

local function deliver_mention_to_terminal(mention)
  local terminal = require("antigravity.terminal")
  local ok = terminal.send_to_terminal(mention.mention_text, {
    submit = false,
    bracketed_paste = true,
  })
  if not ok then
    return false
  end
  notify_mcp_mention(mention)
  if M.state.config and M.state.config.focus_after_send then
    terminal.open()
  else
    terminal.ensure_visible()
  end
  fire_send_complete(
    mention.file_path,
    mention.start_line,
    mention.end_line,
    mention.mention_text,
    mention.context
  )
  return true
end

local function flush_mention_queue()
  local queue = mention_queue()
  if #queue == 0 then
    clear_mention_queue()
    return
  end

  local wait = ms_until_terminal_ready()
  if wait == nil then
    expire_mentions()
    if #mention_queue() > 0 then
      start_timer("mention_timer", 100, flush_mention_queue)
    end
    return
  end
  if wait > 0 then
    expire_mentions()
    if #mention_queue() > 0 then
      start_timer("mention_timer", wait, flush_mention_queue)
    end
    return
  end

  local mention = queue[1]
  if not deliver_mention_to_terminal(mention) then
    logger.debug("queue", "Terminal not ready for queued @ mention: " .. mention.file_path)
    expire_mentions()
    return
  end
  table.remove(queue, 1)
  logger.debug("queue", "Sent queued @ mention: " .. mention.mention_text)
  schedule_mention_flush(inter_message_delay)
end

schedule_mention_flush = function(delay)
  if #mention_queue() == 0 then
    stop_timer("mention_timer")
    stop_timer("connection_timer")
  elseif not M.state.mention_timer then
    start_timer("mention_timer", delay, flush_mention_queue)
  end
end

---@param mention table
---@param context string|nil
local function queue_mention(mention, context)
  local queue = mention_queue()
  local timeout = (M.state.config.connection_timeout or 10000) + (M.state.config.connection_wait_delay or 1200)
  local deadline = uv.now() + timeout
  table.insert(queue, {
    file_path = mention.file_path,
    start_line = mention.start_line,
    end_line = mention.end_line,
    mention_text = mention.mention_text,
    context = context,
    deadline = deadline,
  })
  logger.debug("queue", "Queued @ mention: " .. mention.mention_text .. " (queue size: " .. #queue .. ")")
  if not M.state.connection_timer then
    start_timer("connection_timer", timeout, expire_mentions)
  end
  local wait = ms_until_terminal_ready()
  schedule_mention_flush(wait and math.max(wait, debounce_delay) or (M.state.config.connection_wait_delay or 1200))
end

---Process the mention queue (called when an MCP client connects or manually).
---@param from_new_connection boolean|nil
function M.process_mention_queue(from_new_connection)
  if #mention_queue() == 0 then
    return
  end
  if from_new_connection then
    schedule_mention_flush(debounce_delay)
  else
    flush_mention_queue()
  end
end

---Send an `@` mention to Antigravity CLI, launching the terminal if needed.
---@param file_path string
---@param start_line number|nil 0-indexed start line
---@param end_line number|nil 0-indexed end line
---@param context string|nil
---@return boolean success
---@return string|nil error
function M.send_at_mention(file_path, start_line, end_line, context)
  context = context or "command"

  local mention, format_error = format_mention(file_path, start_line, end_line)
  if not mention then
    return false, format_error
  end
  mention.context = context
  record_recent_mention(mention)

  local terminal = require("antigravity.terminal")
  if terminal.is_external_provider() then
    notify_mcp_mention(mention)
    if M.state.config and M.state.config.terminal and M.state.config.terminal.provider == "external" then
      terminal.open()
    end
    fire_send_complete(
      mention.file_path,
      mention.start_line,
      mention.end_line,
      mention.mention_text,
      context
    )
    return true, nil
  end

  local wait = ms_until_terminal_ready()
  if wait == 0 and #mention_queue() == 0 then
    local ok = deliver_mention_to_terminal(mention)
    if ok then
      return true, nil
    end
    return false, "Failed to write @ mention to Antigravity terminal"
  end

  local was_alive = terminal.is_active_terminal_alive()
  queue_mention(mention, context)
  if not was_alive then
    terminal.open()
    logger.debug(context, "Queued @ mention and launched Antigravity: " .. mention.file_path)
  end

  return true, nil
end

---Warn once at setup when focus_after_send=true with external/none provider.
---@param config table|nil
function M._maybe_warn_unfocusable_provider(config)
  if not (config and config.focus_after_send == true) then
    return
  end
  local terminal = config.terminal
  local provider = terminal and terminal.provider

  local unfocusable = provider == "none"
  if provider == "external" then
    local cmd = terminal.provider_opts and terminal.provider_opts.external_terminal_cmd
    unfocusable = type(cmd) == "function" or (type(cmd) == "string" and cmd ~= "" and cmd:find("%%s") ~= nil)
  end

  if unfocusable then
    logger.warn(
      "config",
      string.format(
        "focus_after_send=true does not focus an Antigravity session running outside Neovim "
          .. "(terminal.provider=%q). Use a `User AntigravitySendComplete` autocmd to focus it yourself.",
        provider
      )
    )
  end
end

---Set up the plugin with user configuration
---@param opts PartialAntigravityConfig|nil
---@return table module
function M.setup(opts)
  opts = opts or {}

  local config = require("antigravity.config")
  M.state.config = config.apply(opts)

  logger.setup(M.state.config)

  do
    local t = opts.terminal or {}
    local had_alias = false
    if opts.git_repo_cwd ~= nil then
      t.git_repo_cwd = opts.git_repo_cwd
      had_alias = true
    end
    if opts.cwd ~= nil then
      t.cwd = opts.cwd
      had_alias = true
    end
    if opts.cwd_provider ~= nil then
      t.cwd_provider = opts.cwd_provider
      had_alias = true
    end
    if had_alias then
      opts.terminal = t
    end
  end

  local terminal_setup_ok, terminal_module = pcall(require, "antigravity.terminal")
  if terminal_setup_ok then
    if type(terminal_module.setup) == "function" then
      terminal_module.setup(opts.terminal, M.state.config.terminal_cmd, M.state.config.env)
    end
  else
    logger.error("init", "Failed to load antigravity.terminal module for setup.")
  end

  M._maybe_warn_unfocusable_provider(M.state.config)

  local diff = require("antigravity.diff")
  diff.setup(M.state.config)

  if M.state.config.auto_start then
    M.start(false)
  elseif M.state.config.track_selection then
    -- Track selections locally even if MCP HTTP server is not started automatically
    local selection = require("antigravity.selection")
    selection.enable(nil, M.state.config.visual_demotion_delay_ms)
  end

  M._create_commands()

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("AntigravityShutdown", { clear = true }),
    callback = function()
      if M.state.server then
        M.stop()
      else
        clear_mention_queue()
      end
    end,
    desc = "Automatically stop Antigravity integration when exiting Neovim",
  })

  M.state.initialized = true
  return M
end

---Start the Antigravity Streamable HTTP MCP server & lockfile
---@param show_startup_notification? boolean
---@return boolean success
---@return number|string port_or_error
function M.start(show_startup_notification)
  if show_startup_notification == nil then
    show_startup_notification = true
  end
  if M.state.server then
    local msg = "Antigravity integration is already running on port " .. tostring(M.state.port)
    logger.warn("init", msg)
    return false, "Already running"
  end

  local server = require("antigravity.server.init")
  local lockfile = require("antigravity.lockfile")

  local auth_success, auth_result = pcall(function()
    return lockfile.generate_auth_token()
  end)
  if not auth_success then
    local error_msg = "Failed to generate authentication token: " .. (auth_result or "unknown error")
    logger.error("init", error_msg)
    return false, error_msg
  end
  local auth_token = auth_result

  if not auth_token or type(auth_token) ~= "string" or #auth_token < 10 then
    local error_msg = "Invalid authentication token generated"
    logger.error("init", error_msg)
    return false, error_msg
  end

  local success, result = server.start(M.state.config, auth_token)
  if not success then
    local error_msg = "Server not started: " .. (result or "unknown error")
    logger.one_line("error", "init", result or "Server not started")
    return false, error_msg
  end

  M.state.server = server
  M.state.port = tonumber(result)
  M.state.auth_token = auth_token

  local lock_success, lock_result, returned_auth_token = lockfile.create(M.state.port, auth_token)
  if not lock_success then
    server.stop()
    M.state.server = nil
    M.state.port = nil
    M.state.auth_token = nil
    M.state.lock_path = nil

    local error_msg = "Failed to create lock file: " .. (lock_result or "unknown error")
    logger.error("init", error_msg)
    return false, error_msg
  end

  if returned_auth_token ~= auth_token then
    local remove_success, remove_error = lockfile.remove(M.state.port)
    if not remove_success then
      logger.warn("init", tostring(remove_error))
    end
    server.stop()
    M.state.server = nil
    M.state.port = nil
    M.state.auth_token = nil
    M.state.lock_path = nil

    local error_msg = "Authentication token mismatch between server and lock file"
    logger.error("init", error_msg)
    return false, error_msg
  end

  M.state.lock_path = lock_result

  if M.state.config.track_selection then
    local selection = require("antigravity.selection")
    selection.enable(M.state.server, M.state.config.visual_demotion_delay_ms)
  end

  if show_startup_notification then
    logger.info("init", "Antigravity integration started on port " .. tostring(M.state.port))
  end

  return true, M.state.port
end

---Stop the Antigravity MCP server and remove its lockfile
---@return boolean success
---@return string|nil error
function M.stop()
  if not M.state.server then
    logger.warn("init", "Antigravity integration is not running")
    return false, "Not running"
  end

  local lockfile = require("antigravity.lockfile")
  local lock_success, lock_error = lockfile.remove(M.state.port)
  if not lock_success then
    logger.warn("init", tostring(lock_error))
  end

  if M.state.config.track_selection then
    local selection = require("antigravity.selection")
    selection.disable()
  end

  local success, err = M.state.server.stop()
  if not success then
    logger.error("init", "Failed to stop Antigravity integration: " .. tostring(err))
    return false, err
  end

  M.state.server = nil
  M.state.port = nil
  M.state.auth_token = nil
  M.state.lock_path = nil

  clear_mention_queue()

  logger.info("init", "Antigravity integration stopped")
  return true
end

---Register the bundled stdio MCP bridge in ~/.gemini/config/mcp_config.json.
---@param opts? table
---@return boolean ok
---@return string message
function M.install_mcp(opts)
  local mcp_config = require("antigravity.mcp_config")
  local ok, msg = mcp_config.install(opts)
  if ok then
    logger.info("mcp", msg)
  else
    logger.error("mcp", msg)
  end
  return ok, msg
end

---Remove the bundled stdio MCP bridge from ~/.gemini/config/mcp_config.json.
---@param opts? table
---@return boolean ok
---@return string message
function M.uninstall_mcp(opts)
  local mcp_config = require("antigravity.mcp_config")
  local ok, msg = mcp_config.uninstall(opts)
  if ok then
    logger.info("mcp", msg)
  else
    logger.error("mcp", msg)
  end
  return ok, msg
end

---Set up user commands
---@private
function M._create_commands()
  vim.api.nvim_create_user_command("AntigravityStart", function()
    M.start()
  end, {
    desc = "Start Antigravity MCP server integration",
  })

  vim.api.nvim_create_user_command("AntigravityStop", function()
    M.stop()
  end, {
    desc = "Stop Antigravity MCP server integration",
  })

  vim.api.nvim_create_user_command("AntigravityStatus", function()
    local parts = {}
    if M.state.server and M.state.port then
      local status = M.state.server.get_status()
      table.insert(
        parts,
        string.format(
          "Antigravity MCP server running on port %d (%d MCP client%s)",
          M.state.port,
          status.client_count or 0,
          (status.client_count == 1) and "" or "s"
        )
      )
    else
      table.insert(parts, "Antigravity MCP server is not running")
    end
    local term_ok, terminal = pcall(require, "antigravity.terminal")
    if term_ok and terminal and type(terminal.list_sessions) == "function" then
      local sessions = terminal.list_sessions()
      if #sessions > 0 then
        local active = terminal.get_active_session and terminal.get_active_session() or nil
        local active_desc = active and string.format(", active: #%d %s", active.index, active.name) or ""
        table.insert(parts, string.format("(%d session%s%s)", #sessions, #sessions == 1 and "" or "s", active_desc))
      end
    end
    logger.info("command", table.concat(parts, " "))
  end, {
    desc = "Show Antigravity integration status",
  })

  vim.api.nvim_create_user_command("AntigravityMcpInstall", function()
    M.install_mcp()
  end, {
    desc = "Register antigravity.nvim MCP bridge in ~/.gemini/config/mcp_config.json",
  })

  vim.api.nvim_create_user_command("AntigravityMcpUninstall", function()
    M.uninstall_mcp()
  end, {
    desc = "Remove antigravity.nvim MCP bridge from ~/.gemini/config/mcp_config.json",
  })

  ---@param file_paths table
  ---@param options table|nil
  ---@return number success_count
  ---@return number total_count
  local function add_paths_to_antigravity(file_paths, options)
    options = options or {}
    local delay = options.delay or 0
    local show_summary = options.show_summary ~= false
    local context = options.context or "command"

    if not file_paths or #file_paths == 0 then
      return 0, 0
    end

    local success_count = 0
    local total_count = #file_paths

    if delay > 0 then
      local function send_files_sequentially(index)
        if index > total_count then
          if show_summary then
            local message = success_count == 1 and "Added 1 file to Antigravity context"
              or string.format("Added %d files to Antigravity context", success_count)
            if total_count > success_count then
              message = message .. string.format(" (%d failed)", total_count - success_count)
              if success_count > 0 then
                logger.warn(context, message)
              else
                logger.error(context, message)
              end
            elseif success_count > 0 then
              logger.info(context, message)
            else
              logger.debug(context, message)
            end
          end
          return
        end

        local file_path = file_paths[index]
        local success, error_msg = M.send_at_mention(file_path, nil, nil, context)
        if success then
          success_count = success_count + 1
        else
          logger.error(context, "Failed to add file: " .. file_path .. " - " .. (error_msg or "unknown error"))
        end

        if index < total_count then
          vim.defer_fn(function()
            send_files_sequentially(index + 1)
          end, delay)
        else
          send_files_sequentially(index + 1)
        end
      end

      send_files_sequentially(1)
    else
      for _, file_path in ipairs(file_paths) do
        local success, error_msg = M.send_at_mention(file_path, nil, nil, context)
        if success then
          success_count = success_count + 1
        else
          logger.error(context, "Failed to add file: " .. file_path .. " - " .. (error_msg or "unknown error"))
        end
      end

      if show_summary and success_count > 0 then
        local message = success_count == 1 and "Added 1 file to Antigravity context"
          or string.format("Added %d files to Antigravity context", success_count)
        if total_count > success_count then
          message = message .. string.format(" (%d failed)", total_count - success_count)
        end
        logger.debug(context, message)
      end
    end

    return success_count, total_count
  end

  local function handle_send_normal(opts)
    local current_ft = (vim.bo and vim.bo.filetype) or ""
    local is_tree_buffer = current_ft == "NvimTree"
      or current_ft == "neo-tree"
      or current_ft == "oil"
      or current_ft == "minifiles"
      or current_ft == "netrw"
      or current_ft == "snacks_picker_list"

    if is_tree_buffer then
      local integrations = require("antigravity.integrations")
      local files, err = integrations.get_selected_files_from_tree()
      if err then
        logger.error("command", "AntigravitySend->TreeAdd: " .. err)
        return
      end
      if not files or #files == 0 then
        logger.warn("command", "AntigravitySend->TreeAdd: No files selected")
        return
      end
      add_paths_to_antigravity(files, { context = "AntigravitySend->TreeAdd" })
      return
    end

    local selection_module_ok, selection_module = pcall(require, "antigravity.selection")
    if selection_module_ok then
      local line1, line2 = nil, nil
      if opts and opts.range and opts.range > 0 then
        line1, line2 = opts.line1, opts.line2
      end
      local sent_successfully = selection_module.send_at_mention_for_visual_selection(line1, line2)
      if sent_successfully then
        pcall(function()
          if vim.api and vim.api.nvim_feedkeys then
            local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
            vim.api.nvim_feedkeys(esc, "i", true)
          end
        end)
      end
    else
      logger.error("command", "AntigravitySend: Failed to load selection module.")
    end
  end

  local function handle_send_visual(visual_data, _opts)
    local current_ft = (vim.bo and vim.bo.filetype) or ""
    local is_tree_buffer = current_ft == "NvimTree"
      or current_ft == "neo-tree"
      or current_ft == "oil"
      or current_ft == "minifiles"
      or current_ft == "netrw"

    if is_tree_buffer then
      local integrations = require("antigravity.integrations")
      local visual_cmd_module = require("antigravity.visual_commands")
      local files, err

      if current_ft == "minifiles" then
        local start_line = vim.fn.line("'<")
        local end_line = vim.fn.line("'>")
        if start_line > 0 and end_line > 0 and start_line <= end_line then
          files, err = integrations._get_mini_files_selection_with_range(start_line, end_line)
        else
          files, err = visual_cmd_module.get_files_from_visual_selection(visual_data)
        end
      else
        files, err = visual_cmd_module.get_files_from_visual_selection(visual_data)
        if (not files or #files == 0) and not err then
          files, err = integrations.get_selected_files_from_tree()
        end
      end

      if err then
        logger.error("command", "AntigravitySend_visual->TreeAdd: " .. err)
        return
      end
      if not files or #files == 0 then
        logger.warn("command", "AntigravitySend_visual->TreeAdd: No files selected")
        return
      end
      add_paths_to_antigravity(files, { context = "AntigravitySend_visual->TreeAdd" })
      return
    end

    if visual_data then
      local visual_commands = require("antigravity.visual_commands")
      local files, err = visual_commands.get_files_from_visual_selection(visual_data)
      if not err and files and #files > 0 then
        local success_count = add_paths_to_antigravity(files, {
          delay = 10,
          context = "AntigravitySend_visual",
          show_summary = false,
        })
        if success_count > 0 then
          local message = success_count == 1 and "Added 1 file to Antigravity context from visual selection"
            or string.format("Added %d files to Antigravity context from visual selection", success_count)
          logger.debug("command", message)
        end
        return
      end
    end

    local selection_module_ok, selection_module = pcall(require, "antigravity.selection")
    if not selection_module_ok then
      return
    end

    local line1, line2 = vim.fn.line("'<"), vim.fn.line("'>")
    if line1 and line2 and line1 > 0 and line2 > 0 then
      selection_module.send_at_mention_for_visual_selection(line1, line2)
    else
      selection_module.send_at_mention_for_visual_selection()
    end
  end

  local visual_commands = require("antigravity.visual_commands")
  local unified_send_handler = visual_commands.create_visual_command_wrapper(handle_send_normal, handle_send_visual)

  vim.api.nvim_create_user_command("AntigravitySend", unified_send_handler, {
    desc = "Send current visual selection as an @ mention to Antigravity (supports tree visual selection)",
    range = true,
  })

  local function handle_tree_add_normal()
    local integrations = require("antigravity.integrations")
    local files, err = integrations.get_selected_files_from_tree()
    if err then
      logger.error("command", "AntigravityTreeAdd: " .. err)
      return
    end
    if not files or #files == 0 then
      logger.warn("command", "AntigravityTreeAdd: No files selected")
      return
    end

    local success_count = 0
    local total_count = #files
    for _, file_path in ipairs(files) do
      local success, error_msg = M.send_at_mention(file_path, nil, nil, "AntigravityTreeAdd")
      if success then
        success_count = success_count + 1
      else
        logger.error(
          "command",
          "AntigravityTreeAdd: Failed to add file: " .. file_path .. " - " .. (error_msg or "unknown error")
        )
      end
    end

    if success_count == 0 then
      logger.error("command", "AntigravityTreeAdd: Failed to add any files")
    elseif success_count < total_count then
      logger.debug("command", string.format("Added %d/%d files to Antigravity context", success_count, total_count))
    else
      local message = success_count == 1 and "Added 1 file to Antigravity context"
        or string.format("Added %d files to Antigravity context", success_count)
      logger.debug("command", message)
    end
  end

  local function handle_tree_add_visual(visual_data)
    local visual_cmd_module = require("antigravity.visual_commands")
    local files, err = visual_cmd_module.get_files_from_visual_selection(visual_data)
    if err then
      logger.error("command", "AntigravityTreeAdd_visual: " .. err)
      return
    end
    if not files or #files == 0 then
      logger.warn("command", "AntigravityTreeAdd_visual: No files selected in visual range")
      return
    end

    local success_count = 0
    local total_count = #files
    for _, file_path in ipairs(files) do
      local success, error_msg = M.send_at_mention(file_path, nil, nil, "AntigravityTreeAdd_visual")
      if success then
        success_count = success_count + 1
      else
        logger.error(
          "command",
          "AntigravityTreeAdd_visual: Failed to add file: " .. file_path .. " - " .. (error_msg or "unknown error")
        )
      end
    end

    if success_count > 0 then
      local message = success_count == 1 and "Added 1 file to Antigravity context from visual selection"
        or string.format("Added %d files to Antigravity context from visual selection", success_count)
      logger.debug("command", message)
      if success_count < total_count then
        logger.warn("command", string.format("Added %d/%d files from visual selection", success_count, total_count))
      end
    else
      logger.error("command", "AntigravityTreeAdd_visual: Failed to add any files from visual selection")
    end
  end

  local unified_tree_add_handler =
    visual_commands.create_visual_command_wrapper(handle_tree_add_normal, handle_tree_add_visual)

  vim.api.nvim_create_user_command("AntigravityTreeAdd", unified_tree_add_handler, {
    desc = "Add selected file(s) from tree explorer to Antigravity context (supports visual selection)",
  })

  vim.api.nvim_create_user_command("AntigravityAdd", function(opts)
    if not opts.args or opts.args == "" then
      logger.error("command", "AntigravityAdd: No file path provided")
      return
    end

    local args = opts.fargs
    local file_path = args[1]
    local start_line = args[2] and tonumber(args[2]) or nil
    local end_line = args[3] and tonumber(args[3]) or nil

    if #args > 3 then
      logger.error(
        "command",
        "AntigravityAdd: Too many arguments. Usage: AntigravityAdd <file-path> [start-line] [end-line]"
      )
      return
    end

    if args[2] and not start_line then
      logger.error("command", "AntigravityAdd: Invalid start line number: " .. args[2])
      return
    end

    if args[3] and not end_line then
      logger.error("command", "AntigravityAdd: Invalid end line number: " .. args[3])
      return
    end

    if start_line and start_line < 1 then
      logger.error("command", "AntigravityAdd: Start line must be positive: " .. start_line)
      return
    end

    if end_line and end_line < 1 then
      logger.error("command", "AntigravityAdd: End line must be positive: " .. end_line)
      return
    end

    if start_line and end_line and start_line > end_line then
      logger.error(
        "command",
        "AntigravityAdd: Start line (" .. start_line .. ") must be <= end line (" .. end_line .. ")"
      )
      return
    end

    if file_path:match("^[%%#<]") then
      file_path = vim.fn.expand(file_path)
    else
      file_path = require("antigravity.utils").expand_tilde(file_path)
    end
    if vim.fn.filereadable(file_path) == 0 and vim.fn.isdirectory(file_path) == 0 then
      logger.error("command", "AntigravityAdd: File or directory does not exist: " .. file_path)
      return
    end

    local zero_start_line = start_line and (start_line - 1) or nil
    local zero_end_line = end_line and (end_line - 1) or nil

    local success, error_msg = M.send_at_mention(file_path, zero_start_line, zero_end_line, "AntigravityAdd")
    if not success then
      logger.error("command", "AntigravityAdd: " .. (error_msg or "Failed to add file"))
    else
      local message = "AntigravityAdd: Successfully added " .. file_path
      if start_line or end_line then
        if start_line and end_line then
          message = message .. " (lines " .. start_line .. "-" .. end_line .. ")"
        elseif start_line then
          message = message .. " (from line " .. start_line .. ")"
        end
      end
      logger.debug("command", message)
    end
  end, {
    nargs = "+",
    complete = "file",
    desc = "Add specified file or directory to Antigravity context with optional line range",
  })

  local terminal_ok, terminal = pcall(require, "antigravity.terminal")
  if terminal_ok then
    vim.api.nvim_create_user_command("Antigravity", function(opts)
      local current_mode = vim.fn.mode()
      if current_mode == "v" or current_mode == "V" or current_mode == "\22" then
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
      end
      local cmd_args = opts.args and opts.args ~= "" and opts.args or nil
      terminal.simple_toggle({}, cmd_args)
    end, {
      nargs = "*",
      desc = "Toggle the Antigravity terminal window (simple show/hide) with optional arguments",
    })

    vim.api.nvim_create_user_command("AntigravityFocus", function(opts)
      local current_mode = vim.fn.mode()
      if current_mode == "v" or current_mode == "V" or current_mode == "\22" then
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
      end
      local cmd_args = opts.args and opts.args ~= "" and opts.args or nil
      terminal.focus_toggle({}, cmd_args)
    end, {
      nargs = "*",
      desc = "Smart focus/toggle Antigravity terminal (switches to terminal if not focused, hides if focused)",
    })

    vim.api.nvim_create_user_command("AntigravityOpen", function(opts)
      local cmd_args = opts.args and opts.args ~= "" and opts.args or nil
      terminal.open({}, cmd_args)
    end, {
      nargs = "*",
      desc = "Open the Antigravity terminal window with optional arguments",
    })

    vim.api.nvim_create_user_command("AntigravityClose", function()
      terminal.close()
    end, {
      desc = "Stop the Antigravity session and close its terminal",
    })

    vim.api.nvim_create_user_command("AntigravityCloseAll", function()
      terminal.close_all()
    end, {
      desc = "Stop all Antigravity sessions and close the Antigravity window",
    })

    vim.api.nvim_create_user_command("AntigravityNewSession", function(opts)
      local current_mode = vim.fn.mode()
      if current_mode == "v" or current_mode == "V" or current_mode == "\22" then
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
      end
      local cmd_args = opts.args and opts.args ~= "" and opts.args or nil
      terminal.new_session({}, cmd_args)
    end, {
      nargs = "*",
      desc = "Start a new Antigravity session in a new tab inside the Antigravity window",
    })

    vim.api.nvim_create_user_command("AntigravityNextSession", function()
      terminal.next_session({ preserve_mode = true })
    end, {
      desc = "Switch to the next Antigravity session tab",
    })

    vim.api.nvim_create_user_command("AntigravityPrevSession", function()
      terminal.prev_session({ preserve_mode = true })
    end, {
      desc = "Switch to the previous Antigravity session tab",
    })

    vim.api.nvim_create_user_command("AntigravitySelectSession", function(opts)
      local idx = tonumber(opts.args)
      if not idx or idx < 1 or math.floor(idx) ~= idx then
        logger.warn(
          "command",
          "AntigravitySelectSession: expected a positive session number, got: " .. tostring(opts.args)
        )
        return
      end
      terminal.select_session(idx)
    end, {
      nargs = 1,
      desc = "Switch to an Antigravity session tab by its 1-based index",
    })

    vim.api.nvim_create_user_command("AntigravityListSessions", function()
      terminal.pick_session()
    end, {
      desc = "Open an interactive picker to switch between or create Antigravity sessions",
    })

    vim.api.nvim_create_user_command("AntigravityRenameSession", function(opts)
      if opts.args and opts.args ~= "" then
        terminal.rename_session(opts.args)
        return
      end
      local active = terminal.get_active_session and terminal.get_active_session() or nil
      if not active then
        logger.warn("command", "No active Antigravity session to rename.")
        return
      end
      vim.ui.input({ prompt = "Rename Antigravity session: ", default = active.name or "" }, function(input)
        if input == nil then
          return
        end
        terminal.rename_session(input)
      end)
    end, {
      nargs = "?",
      desc = "Rename the active Antigravity session tab",
    })

    vim.api.nvim_create_user_command("AntigravityCloseSession", function(opts)
      if opts.args and opts.args ~= "" then
        local idx = tonumber(opts.args)
        if not idx or idx < 1 or math.floor(idx) ~= idx then
          logger.warn(
            "command",
            "AntigravityCloseSession: expected a positive session number, got: " .. tostring(opts.args)
          )
          return
        end
        terminal.close_session(idx)
      else
        terminal.close_session(nil)
      end
    end, {
      nargs = "?",
      desc = "Close an Antigravity session tab (defaults to active session)",
    })

    vim.api.nvim_create_user_command("AntigravitySendText", function(opts)
      local text = opts.args
      if not text or text == "" then
        logger.warn("command", "AntigravitySendText: no text provided")
        return
      end
      terminal.send_to_terminal(text, { submit = not opts.bang })
    end, {
      nargs = "+",
      bang = true,
      desc = "Send text to the open Antigravity terminal and submit it (! to insert without submitting; native/snacks providers only)",
    })
  else
    logger.error("init", "Terminal module not found. Terminal commands not registered.")
  end

  vim.api.nvim_create_user_command("AntigravityDiffAccept", function()
    require("antigravity.diff").accept_current_diff()
  end, {
    desc = "Accept the current diff changes",
  })

  vim.api.nvim_create_user_command("AntigravityDiffDeny", function()
    require("antigravity.diff").deny_current_diff()
  end, {
    desc = "Deny/reject the current diff changes",
  })

  vim.api.nvim_create_user_command("AntigravityCloseAllDiffs", function()
    local diff = require("antigravity.diff")
    local pending = diff.close_pending_diffs("user command")
    local rejected = diff.close_rejected_diffs("user command")
    local saved, unsaved, kept = diff.close_saved_diffs("user command")
    if pending > 0 then
      vim.notify(("Closed %d pending Antigravity diff(s)"):format(pending), vim.log.levels.INFO)
    end
    if rejected > 0 then
      vim.notify(("Closed %d rejected Antigravity diff(s)"):format(rejected), vim.log.levels.INFO)
    end
    if saved > #unsaved then
      vim.notify(
        ("Closed %d accepted Antigravity diff(s). Their files hold the accepted text."):format(saved - #unsaved),
        vim.log.levels.INFO
      )
    end
    for _, entry in ipairs(unsaved) do
      local msg = ("The accepted Antigravity edits for %s are in its buffer, not saved: "):format(
        vim.fn.fnamemodify(entry.path, ":~:.")
      )
      if entry.fileencoding then
        msg = msg .. (":set fileencoding=utf-8 (%s cannot hold them), then "):format(entry.fileencoding)
      end
      vim.notify(msg .. ("%s writes them, :e! drops them"):format(entry.write), vim.log.levels.WARN)
    end
    for _, entry in ipairs(kept) do
      vim.notify(
        ("Kept the accepted Antigravity diff for %s: %s"):format(vim.fn.fnamemodify(entry.path, ":~:."), entry.why),
        vim.log.levels.WARN
      )
    end
    if pending + rejected + saved + #kept == 0 then
      vim.notify("No Antigravity diffs to close", vim.log.levels.WARN)
    end
  end, {
    desc = "Close Antigravity diffs: reject pending ones, close rejected ones, and close accepted ones once the file or its buffer holds the accepted text",
  })

  vim.api.nvim_create_user_command("AntigravitySelectModel", function(opts)
    local cmd_args = opts.args and opts.args ~= "" and opts.args or nil
    M.open_with_model(cmd_args)
  end, {
    nargs = "*",
    desc = "Select and open Antigravity terminal with chosen model and optional arguments",
  })
end

---Open a model picker and launch `agy --model <value> [additional_args]`.
---@param additional_args string|nil
M.open_with_model = function(additional_args)
  local models = M.state.config.models
  if not models or #models == 0 then
    logger.error("command", "No models configured for selection")
    return
  end

  vim.ui.select(models, {
    prompt = "Select Antigravity model:",
    format_item = function(item)
      return item.name
    end,
  }, function(choice)
    if not choice then
      return
    end
    if not choice.value or type(choice.value) ~= "string" then
      logger.error("command", "Invalid model value selected")
      return
    end

    local model_arg = "--model " .. choice.value
    local final_args = additional_args and (model_arg .. " " .. additional_args) or model_arg
    local term_ok, terminal = pcall(require, "antigravity.terminal")
    if
      term_ok
      and terminal
      and type(terminal.get_active_terminal_bufnr) == "function"
      and terminal.get_active_terminal_bufnr() ~= nil
    then
      vim.cmd("AntigravityNewSession " .. final_args)
    else
      vim.cmd("Antigravity " .. final_args)
    end
  end)
end

---Get version information
---@return { version: string, major: integer, minor: integer, patch: integer, prerelease: string|nil }
function M.get_version()
  return {
    version = M.version:string(),
    major = M.version.major,
    minor = M.version.minor,
    patch = M.version.patch,
    prerelease = M.version.prerelease,
  }
end

return M
