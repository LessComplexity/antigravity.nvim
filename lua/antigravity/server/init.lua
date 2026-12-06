---@brief Streamable HTTP MCP server router for Antigravity Neovim integration
---@module 'antigravity.server.init'
local antigravity_main = require("antigravity")
local http_server = require("antigravity.server.http")
local logger = require("antigravity.logger")
local tools = require("antigravity.tools.init")
local utils = require("antigravity.utils")

local SUPPORTED_PROTOCOL_VERSIONS = {
  ["2025-03-26"] = true,
  ["2024-11-05"] = true,
}
local DEFAULT_PROTOCOL_VERSION = "2025-03-26"

local SERVER_INSTRUCTIONS = table.concat({
  "You are connected to the user's live Neovim editor via antigravity.nvim.",
  "Use these IDE tools when editor context or visual interaction is helpful:",
  "- getCurrentSelection / getLatestSelection: inspect the user's cursor or visual selection in Neovim.",
  "- getOpenEditors / getWorkspaceFolders / checkDocumentDirty: inspect open buffers and unsaved changes.",
  "- getDiagnostics: fetch live LSP diagnostics (errors and warnings) from Neovim.",
  "- openFile / saveDocument: open files (with optional line/text selection) or save buffers in Neovim.",
  "- openDiff / closeAllDiffTabs: show proposed file edits in a native Neovim diff view and wait for the user to accept or reject them.",
}, "\n")

local islist = vim.islist or vim.tbl_islist

local M = {}

---@class AntigravityServerState
---@field server table|nil The HTTP server instance
---@field port number|nil The port server is running on
---@field auth_token string|nil The bearer authentication token
---@field handlers table Message handlers by method name
---@field in_flight table<table, boolean> Active synchronous requests
M.state = {
  server = nil,
  port = nil,
  auth_token = nil,
  handlers = {},
  in_flight = {},
}

local function encode_jsonrpc_response(id, result, error_data)
  local response = {
    jsonrpc = "2.0",
    id = id == nil and vim.NIL or id,
  }
  if error_data then
    response.error = error_data
  else
    response.result = result
  end
  return vim.json.encode(response)
end

---@param value any
---@return string
local function describe_size(value)
  if type(value) == "string" then
    return #value .. " bytes"
  elseif type(value) ~= "table" then
    return type(value)
  end
  local count = 0
  for _ in pairs(value) do
    count = count + 1
  end
  return count .. " entries"
end

---@param value any
---@return string
local function describe_fields(value)
  if type(value) ~= "table" then
    return describe_size(value)
  end
  local fields = {}
  for key, field in pairs(value) do
    table.insert(fields, tostring(key) .. "=" .. describe_size(field))
  end
  table.sort(fields)
  return "{" .. table.concat(fields, ", ") .. "}"
end

local function handle_session_disconnect(session_id)
  if not session_id then
    return
  end
  local diff = package.loaded["antigravity.diff"]
  if diff then
    vim.schedule(function()
      utils.when_windows_allowed(function()
        diff.close_diffs_for_client(session_id, "client disconnected")
      end)
    end)
  end
end

---Initialize and start the Streamable HTTP MCP server
---@param config AntigravityConfig
---@param auth_token string|nil
---@return boolean success
---@return number|string port_or_error
function M.start(config, auth_token)
  if M.state.server then
    return false, "Server already running"
  end

  M.state.auth_token = auth_token

  if auth_token then
    logger.debug("server", "Starting Streamable HTTP MCP server with bearer authentication enabled")
  else
    logger.debug("server", "Starting Streamable HTTP MCP server WITHOUT authentication")
  end

  M.register_handlers()
  tools.setup(M)

  local callbacks = {
    on_post = function(req_ctx)
      M._handle_http_post(req_ctx)
    end,
    on_get = function(req_ctx)
      M._handle_http_get(req_ctx)
    end,
    on_delete = function(req_ctx)
      M._handle_http_delete(req_ctx)
    end,
    on_error = function(error_msg)
      logger.one_line("error", "server", error_msg)
    end,
  }

  local server, error_msg = http_server.create_server(config, callbacks, M.state.auth_token)
  if not server then
    return false, error_msg or "Unknown server creation error"
  end

  M.state.server = server
  M.state.port = server.port

  return true, server.port
end

---Stop the Streamable HTTP MCP server
---@return boolean success
---@return string|nil error_message
function M.stop()
  if not M.state.server then
    return false, "Server not running"
  end

  local diff = package.loaded["antigravity.diff"]
  if diff then
    diff.close_pending_diffs("server stopping")
  end

  for in_flight in pairs(M.state.in_flight) do
    M.state.in_flight[in_flight] = nil
    if in_flight.reply then
      pcall(in_flight.reply, nil, {
        code = -32603,
        message = "Internal error",
        data = "The server stopped before the call finished",
      })
    end
  end

  http_server.stop_server(M.state.server)

  if _G.antigravity_deferred_responses then
    _G.antigravity_deferred_responses = {}
  end

  M.state.server = nil
  M.state.port = nil
  M.state.auth_token = nil
  return true
end

---Handle HTTP GET /mcp (SSE notification stream)
---@param req_ctx table
function M._handle_http_get(req_ctx)
  if not M.state.server then
    return
  end
  local session_id = req_ctx.session_id
  if not session_id or session_id == "" then
    session_id = http_server.generate_session_id()
  end
  local client = http_server.ensure_session(M.state.server, session_id, req_ctx.client_pid)
  local sse_ctx = http_server.begin_sse_response(req_ctx, { ["Mcp-Session-Id"] = session_id }, nil, 30000)
  if sse_ctx then
    http_server.attach_notification_stream(client, sse_ctx)
  end
end

---Handle HTTP DELETE /mcp (session teardown)
---@param req_ctx table
function M._handle_http_delete(req_ctx)
  if not M.state.server then
    return
  end
  local session_id = req_ctx.session_id
  if session_id and session_id ~= "" then
    local removed = http_server.remove_session(M.state.server, session_id)
    if removed then
      logger.debug("server", "MCP session closed via DELETE:", session_id)
      handle_session_disconnect(session_id)
    end
  end
  http_server.send_http_json(req_ctx, 200, { ok = true })
end

---Handle HTTP POST /mcp (JSON-RPC 2.0 request or notification)
---@param req_ctx table
function M._handle_http_post(req_ctx)
  if not M.state.server then
    return
  end

  local ok_json, parsed = pcall(vim.json.decode, req_ctx.body)
  if not ok_json or type(parsed) ~= "table" then
    local err_body = encode_jsonrpc_response(nil, nil, {
      code = -32700,
      message = "Parse error",
      data = "Invalid JSON",
    })
    http_server.send_http_json(req_ctx, 400, err_body)
    return
  end

  -- Handle JSON-RPC batch array (only synchronous items supported in batch)
  if islist(parsed) and #parsed > 0 then
    local session_id = req_ctx.session_id
    if not session_id or session_id == "" then
      session_id = http_server.generate_session_id()
    end
    local client = http_server.ensure_session(M.state.server, session_id, req_ctx.client_pid)
    local responses = {}
    for _, item in ipairs(parsed) do
      if type(item) ~= "table" or item.jsonrpc ~= "2.0" then
        table.insert(responses, {
          jsonrpc = "2.0",
          id = type(item) == "table" and item.id ~= nil and item.id or vim.NIL,
          error = { code = -32600, message = "Invalid Request", data = "Not a valid JSON-RPC 2.0 request" },
        })
      elseif item.id ~= nil then
        local res, err = M._dispatch_sync_request(client, item)
        if err then
          table.insert(responses, { jsonrpc = "2.0", id = item.id, error = err })
        else
          table.insert(responses, { jsonrpc = "2.0", id = item.id, result = res })
        end
      else
        M._handle_notification(client, item)
      end
    end
    if #responses == 0 then
      http_server.send_http_response(req_ctx.conn, 202, "", nil, { ["Mcp-Session-Id"] = session_id }, req_ctx.close_after)
    else
      http_server.send_http_json(req_ctx, 200, vim.json.encode(responses), { ["Mcp-Session-Id"] = session_id })
    end
    return
  end

  if parsed.jsonrpc ~= "2.0" then
    local err_body = encode_jsonrpc_response(parsed.id, nil, {
      code = -32600,
      message = "Invalid Request",
      data = "Not a valid JSON-RPC 2.0 request",
    })
    http_server.send_http_json(req_ctx, 400, err_body)
    return
  end

  local is_initialize = parsed.method == "initialize"
  local session_id = req_ctx.session_id
  local created_session = false
  if is_initialize or not session_id or session_id == "" then
    if not session_id or session_id == "" then
      session_id = http_server.generate_session_id()
      created_session = true
    end
  end

  local existed_before = M.state.server.clients[session_id] ~= nil
  local client = http_server.ensure_session(M.state.server, session_id, req_ctx.client_pid)
  if is_initialize and not existed_before then
    created_session = true
  end

  local resp_headers = { ["Mcp-Session-Id"] = session_id }

  if parsed.id == nil then
    -- Notification
    M._handle_notification(client, parsed)
    http_server.send_http_response(req_ctx.conn, 202, "", nil, resp_headers, req_ctx.close_after)
    return
  end

  local function send_reply(result, error_data)
    local payload = encode_jsonrpc_response(parsed.id, result, error_data)
    http_server.send_http_json(req_ctx, 200, payload, resp_headers)
  end

  M._handle_request(client, parsed, req_ctx, resp_headers, send_reply)

  if created_session then
    local main_mod = require("antigravity")
    if main_mod.process_mention_queue then
      vim.schedule(function()
        main_mod.process_mention_queue(true)
      end)
    end
  end
end

---Execute a synchronous JSON-RPC request (used by batch requests).
---@param client table
---@param request table
---@return any result
---@return table|nil error_data
function M._dispatch_sync_request(client, request)
  local method = request.method
  local params = request.params or {}
  local handler = M.state.handlers[method]
  if not handler then
    return nil, { code = -32601, message = "Method not found", data = "Unknown method: " .. tostring(method) }
  end
  local ok, result, err_data = pcall(handler, client, params)
  if not ok then
    return nil, { code = -32603, message = "Internal error", data = tostring(result) }
  end
  if err_data then
    return nil, err_data
  end
  return result, nil
end

---Handle a single JSON-RPC request (may respond immediately or via deferred coroutine stream).
---@param client table
---@param request table
---@param req_ctx table
---@param resp_headers table<string, string>
---@param reply fun(result: any, error_data: table|nil)
function M._handle_request(client, request, req_ctx, resp_headers, reply)
  local method = request.method
  local params = request.params or {}
  local id = request.id

  local handler = M.state.handlers[method]
  if not handler then
    reply(nil, {
      code = -32601,
      message = "Method not found",
      data = "Unknown method: " .. tostring(method),
    })
    return
  end

  local in_flight = { client = client, id = id, reply = reply }
  M.state.in_flight[in_flight] = true
  local success, result, error_data = pcall(handler, client, params)
  if not M.state.in_flight[in_flight] then
    return
  end
  M.state.in_flight[in_flight] = nil

  if success then
    if result and result._deferred then
      logger.debug("server", "Handler returned deferred response - setting up streaming/held reply")
      M._setup_deferred_response({
        client = result.client,
        id = id,
        coroutine = result.coroutine,
        method = method,
        params = result.params,
        req_ctx = req_ctx,
        resp_headers = resp_headers,
      })
      return
    end

    if error_data then
      reply(nil, error_data)
    else
      reply(result, nil)
    end
  else
    reply(nil, {
      code = -32603,
      message = "Internal error",
      data = tostring(result),
    })
  end
end

function M._setup_deferred_response(deferred_info)
  local co = deferred_info.coroutine
  local co_key = tostring(co)
  local req_ctx = deferred_info.req_ctx
  local client = deferred_info.client
  local session_id = client and client.id or nil
  local responded = false

  local sse_ctx = nil
  if req_ctx and req_ctx.accepts_sse then
    sse_ctx = http_server.begin_sse_response(req_ctx, deferred_info.resp_headers, function()
      if not responded then
        responded = true
        if _G.antigravity_deferred_responses then
          _G.antigravity_deferred_responses[co_key] = nil
        end
        handle_session_disconnect(session_id)
      end
    end, 15000)
  elseif req_ctx and req_ctx.conn then
    req_ctx.conn.on_close = function()
      if not responded then
        responded = true
        if _G.antigravity_deferred_responses then
          _G.antigravity_deferred_responses[co_key] = nil
        end
        handle_session_disconnect(session_id)
      end
    end
  end

  local response_sender = function(result)
    if responded then
      return
    end
    responded = true

    local payload
    if result and result.content then
      payload = encode_jsonrpc_response(deferred_info.id, result, nil)
    elseif result and result.error then
      payload = encode_jsonrpc_response(deferred_info.id, nil, result.error)
    else
      payload = encode_jsonrpc_response(deferred_info.id, nil, {
        code = -32603,
        message = "Internal error",
        data = "Deferred response completed with unexpected format",
      })
    end

    if sse_ctx then
      http_server.send_sse_event(sse_ctx, "message", payload, function()
        http_server.end_sse_response(sse_ctx)
      end)
    elseif req_ctx and req_ctx.conn and not req_ctx.conn.closed then
      req_ctx.conn.on_close = nil
      http_server.send_http_json(req_ctx, 200, payload, deferred_info.resp_headers)
    end
  end

  if not _G.antigravity_deferred_responses then
    _G.antigravity_deferred_responses = {}
  end
  _G.antigravity_deferred_responses[co_key] = response_sender
end

---Handle JSON-RPC notification (no response)
---@param client table
---@param notification table
function M._handle_notification(client, notification)
  local method = notification.method
  local params = notification.params or {}
  local handler = M.state.handlers[method]
  if handler then
    pcall(handler, client, params)
  end
end

---Register MCP JSON-RPC message handlers
function M.register_handlers()
  M.state.handlers = {
    ["initialize"] = function(client, params)
      local requested = type(params) == "table" and params.protocolVersion or nil
      local protocol_version = (type(requested) == "string" and SUPPORTED_PROTOCOL_VERSIONS[requested]) and requested
        or DEFAULT_PROTOCOL_VERSION
      return {
        protocolVersion = protocol_version,
        capabilities = {
          logging = vim.empty_dict(),
          prompts = { listChanged = true },
          tools = { listChanged = true },
        },
        serverInfo = {
          name = "antigravity-neovim",
          version = antigravity_main.version:string(),
        },
        instructions = SERVER_INSTRUCTIONS,
      }
    end,

    ["notifications/initialized"] = function(_client, _params) end,

    ["notifications/cancelled"] = function(_client, _params) end,

    ["ping"] = function(_client, _params)
      return vim.empty_dict()
    end,

    ["ide_connected"] = function(client, params)
      if type(params) == "table" and type(params.pid) == "number" then
        client.pid = params.pid
        logger.debug("server", "Client", client.id, "reported PID:", params.pid)
      end
    end,

    ["prompts/list"] = function(_client, _params)
      return {
        prompts = {},
      }
    end,

    ["resources/list"] = function(_client, _params)
      return {
        resources = {},
      }
    end,

    ["tools/list"] = function(_client, _params)
      return {
        tools = tools.get_tool_list(),
      }
    end,

    ["tools/call"] = function(client, params)
      local invalid
      if type(params) ~= "table" or islist(params) then
        invalid = "params (an object is required)"
      elseif type(params.name) ~= "string" then
        invalid = "name (a string is required)"
      elseif params.arguments ~= nil and (type(params.arguments) ~= "table" or islist(params.arguments)) then
        invalid = "arguments (an object is required)"
      end
      if invalid then
        logger.debug("server", "Rejected tools/call:", invalid)
        return nil,
          {
            code = tools.ERROR_CODES.INVALID_PARAMS,
            message = "Invalid params",
            data = "Missing or invalid parameter: " .. invalid,
          }
      end

      logger.debug("server", "Received tools/call:", params.name, "arguments:", describe_fields(params.arguments))
      local result_or_error_table = tools.handle_invoke(client, params)

      if result_or_error_table and result_or_error_table._deferred then
        logger.debug("server", "Tool is blocking - setting up deferred response")
        return result_or_error_table
      end

      local err = result_or_error_table.error
      local outcome = err and ("error " .. tostring(err.code) .. " " .. tostring(err.message))
        or ("result " .. describe_fields(result_or_error_table.result))
      logger.debug("server", "Response - tools/call", params.name .. ":", outcome)

      if result_or_error_table.error then
        return nil, result_or_error_table.error
      elseif result_or_error_table.result then
        return result_or_error_table.result, nil
      else
        return nil,
          {
            code = -32603,
            message = "Internal error",
            data = "Tool handler returned unexpected format",
          }
      end
    end,
  }
end

---Send a JSON-RPC notification to a specific connected client by ID (over its GET SSE stream if open).
---@param client_id string
---@param method string
---@param params table|nil
---@param on_written fun(written: integer)|nil
---@return boolean
function M.send_to_client_id(client_id, method, params, on_written)
  if not M.state.server or type(client_id) ~= "string" then
    return false
  end
  local message = {
    jsonrpc = "2.0",
    method = method,
    params = params or vim.empty_dict(),
  }
  local json_message = vim.json.encode(message)
  local cb = nil
  if on_written then
    cb = function(err)
      on_written(err and 0 or 1)
    end
  end
  return http_server.send_to_client(M.state.server, client_id, json_message, cb)
end

---Broadcast a JSON-RPC notification to all connected clients with open GET SSE streams.
---@param method string
---@param params table|nil
---@param on_written fun(written: integer)|nil
---@return boolean
function M.broadcast(method, params, on_written)
  if not M.state.server then
    return false
  end
  local message = {
    jsonrpc = "2.0",
    method = method,
    params = params or vim.empty_dict(),
  }
  local json_message = vim.json.encode(message)
  return http_server.broadcast(M.state.server, json_message, on_written) > 0
end

---Get server status information
---@return AntigravityServerStatus
function M.get_status()
  if not M.state.server then
    return {
      running = false,
      port = nil,
      client_count = 0,
    }
  end

  return {
    running = true,
    port = M.state.port,
    client_count = http_server.get_client_count(M.state.server),
    clients = http_server.get_clients_info(M.state.server),
  }
end

return M
