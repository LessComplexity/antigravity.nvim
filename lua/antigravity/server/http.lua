---Pure-Lua HTTP/1.1 Streamable HTTP MCP server over vim.loop TCP.
---Binds strictly to 127.0.0.1, enforces constant-time bearer auth and localhost Origin checks,
---supports Content-Length and Transfer-Encoding: chunked, keep-alive, and SSE streaming
---with keepalives for blocking tools (such as openDiff) and server notifications.
---@module 'antigravity.server.http'

local M = {}

local uv = vim.uv or vim.loop
local bit = bit or bit32

local MAX_HEADER_BYTES = 64 * 1024
local MAX_BODY_BYTES = 64 * 1024 * 1024

local STATUS_TEXT = {
  [200] = "OK",
  [202] = "Accepted",
  [204] = "No Content",
  [400] = "Bad Request",
  [401] = "Unauthorized",
  [403] = "Forbidden",
  [404] = "Not Found",
  [405] = "Method Not Allowed",
  [413] = "Payload Too Large",
  [431] = "Request Header Fields Too Large",
  [500] = "Internal Server Error",
}

---Constant-time string comparison to avoid timing leaks on auth tokens.
---@param a string|nil
---@param b string|nil
---@return boolean
local function constant_time_equal(a, b)
  if type(a) ~= "string" or type(b) ~= "string" then
    return false
  end
  local diff = bit.bxor(#a, #b)
  local max_len = math.max(#a, #b)
  for i = 1, max_len do
    local ba = a:byte(i) or 0
    local bb = b:byte(i) or 0
    diff = bit.bor(diff, bit.bxor(ba, bb))
  end
  return diff == 0
end

---Validate Origin header to defend against DNS rebinding from browser pages.
---@param origin string|nil
---@return boolean
local function is_allowed_origin(origin)
  if not origin or origin == "" or origin == "null" then
    return true
  end
  local lower = origin:lower()
  if
    lower:match("^https?://localhost$")
    or lower:match("^https?://localhost:%d+$")
    or lower:match("^https?://127%.0%.0%.1$")
    or lower:match("^https?://127%.0%.0%.1:%d+$")
    or lower:match("^https?://%[::1%]$")
    or lower:match("^https?://%[::1%]:%d+$")
  then
    return true
  end
  return false
end

---Validate request path (accepts /mcp, /mcp/, or /, ignoring query string).
---@param raw_path string
---@return boolean
local function is_mcp_path(raw_path)
  local path = raw_path:match("^([^?]*)") or raw_path
  return path == "/mcp" or path == "/mcp/" or path == "/"
end

---Check Bearer or custom auth header against expected token.
---@param headers table<string, string>
---@param auth_token string|nil
---@return boolean
local function check_auth(headers, auth_token)
  if not auth_token or auth_token == "" then
    return true
  end
  local auth = headers["authorization"]
  if auth then
    local bearer = auth:match("^[Bb][Ee][Aa][Rr][Ee][Rr]%s+(.+)$")
    if bearer and constant_time_equal(vim.trim(bearer), auth_token) then
      return true
    end
  end
  local custom = headers["x-antigravity-auth-token"]
  if custom and constant_time_equal(vim.trim(custom), auth_token) then
    return true
  end
  return false
end

---Generate a random session ID.
---@return string
function M.generate_session_id()
  if uv and uv.random then
    local ok, bytes = pcall(uv.random, 16)
    if ok and type(bytes) == "string" and #bytes == 16 then
      return (bytes:gsub(".", function(c)
        return string.format("%02x", string.byte(c))
      end))
    end
  end
  return string.format("%x-%x-%x", os.time(), math.random(0, 0x7fffffff), math.floor(uv.hrtime() % 0x7fffffff))
end

---Safely close a libuv handle.
---@param handle userdata|nil
local function safe_close(handle)
  if handle and not handle:is_closing() then
    pcall(handle.read_stop, handle)
    pcall(handle.close, handle)
  end
end

---Safely write data to a TCP handle.
---@param socket userdata
---@param data string
---@param cb? fun(err: string|nil)
---@return boolean
local function safe_write(socket, data, cb)
  if not socket or socket:is_closing() then
    if cb then
      cb("socket closed")
    end
    return false
  end
  local ok, err = pcall(function()
    socket:write(data, cb)
  end)
  if not ok then
    if cb then
      cb(tostring(err))
    end
    return false
  end
  return true
end

---Build and write a standard HTTP response.
---@param conn table
---@param status integer
---@param body string|nil
---@param content_type string|nil
---@param extra_headers table<string, string>|nil
---@param close_after boolean|nil
function M.send_http_response(conn, status, body, content_type, extra_headers, close_after)
  body = body or ""
  local reason = STATUS_TEXT[status] or "OK"
  local lines = {
    string.format("HTTP/1.1 %d %s", status, reason),
    "Content-Length: " .. tostring(#body),
  }
  if content_type then
    table.insert(lines, "Content-Type: " .. content_type)
  end
  if close_after then
    table.insert(lines, "Connection: close")
  else
    table.insert(lines, "Connection: keep-alive")
  end
  if extra_headers then
    for k, v in pairs(extra_headers) do
      table.insert(lines, k .. ": " .. tostring(v))
    end
  end
  table.insert(lines, "")
  table.insert(lines, "")
  local raw = table.concat(lines, "\r\n") .. body
  safe_write(conn.socket, raw, function()
    if close_after then
      conn.close()
    end
  end)
end

---Convenience helper to send a JSON HTTP response.
---@param req_ctx table
---@param status integer
---@param payload string|table
---@param extra_headers table<string, string>|nil
function M.send_http_json(req_ctx, status, payload, extra_headers)
  local body = type(payload) == "string" and payload or vim.json.encode(payload)
  local close_after = req_ctx.close_after == true
  M.send_http_response(req_ctx.conn, status, body, "application/json; charset=utf-8", extra_headers, close_after)
end

---Begin an SSE stream response on an HTTP connection.
---@param req_ctx table
---@param extra_headers table<string, string>|nil
---@param on_disconnect fun()|nil
---@param keepalive_ms integer|nil
---@return table|nil sse_ctx
function M.begin_sse_response(req_ctx, extra_headers, on_disconnect, keepalive_ms)
  local conn = req_ctx.conn
  if not conn or conn.closed or not conn.socket or conn.socket:is_closing() then
    return nil
  end
  conn.streaming = true

  local lines = {
    "HTTP/1.1 200 OK",
    "Content-Type: text/event-stream",
    "Cache-Control: no-cache, no-transform",
    "Connection: close",
  }
  if extra_headers then
    for k, v in pairs(extra_headers) do
      table.insert(lines, k .. ": " .. tostring(v))
    end
  end
  table.insert(lines, "")
  table.insert(lines, "")

  local sse_ctx = {
    conn = conn,
    closed = false,
    timer = nil,
    on_disconnect = on_disconnect,
  }

  local ok = safe_write(conn.socket, table.concat(lines, "\r\n"))
  if not ok then
    sse_ctx.closed = true
    return nil
  end

  local interval = keepalive_ms or 15000
  local timer = uv.new_timer()
  if timer then
    sse_ctx.timer = timer
    timer:start(interval, interval, function()
      if sse_ctx.closed or conn.closed or conn.socket:is_closing() then
        M.cleanup_sse(sse_ctx)
        return
      end
      safe_write(conn.socket, ": keepalive\n\n")
    end)
  end

  conn.active_sse = sse_ctx
  return sse_ctx
end

---Stop SSE keepalive timer without closing socket (used on cleanup).
---@param sse_ctx table|nil
function M.cleanup_sse(sse_ctx)
  if not sse_ctx then
    return
  end
  sse_ctx.closed = true
  if sse_ctx.timer then
    local t = sse_ctx.timer
    sse_ctx.timer = nil
    pcall(t.stop, t)
    pcall(t.close, t)
  end
end

---Send a single SSE event frame on an open SSE stream.
---@param sse_ctx table
---@param event_name string|nil
---@param data string
---@param cb? fun(err: string|nil)
---@return boolean
function M.send_sse_event(sse_ctx, event_name, data, cb)
  if not sse_ctx or sse_ctx.closed or not sse_ctx.conn or sse_ctx.conn.closed then
    if cb then
      cb("sse closed")
    end
    return false
  end
  local parts = {}
  if event_name and event_name ~= "" then
    table.insert(parts, "event: " .. event_name)
  end
  for line in (data .. "\n"):gmatch("(.-)\n") do
    table.insert(parts, "data: " .. line)
  end
  local frame = table.concat(parts, "\n") .. "\n\n"
  return safe_write(sse_ctx.conn.socket, frame, cb)
end

---Finish an SSE response stream and close the underlying connection.
---@param sse_ctx table
function M.end_sse_response(sse_ctx)
  if not sse_ctx then
    return
  end
  local conn = sse_ctx.conn
  sse_ctx.on_disconnect = nil
  M.cleanup_sse(sse_ctx)
  if conn then
    conn.active_sse = nil
    conn.close()
  end
end

---Parse chunked transfer encoding from `buf` starting at `start_idx`.
---Returns (decoded_body, next_idx) when complete, (nil, nil) if incomplete, or (nil, "error") on syntax error.
---@param buf string
---@param start_idx integer
---@return string|nil body
---@return integer|string|nil next_or_err
local function parse_chunked_body(buf, start_idx)
  local pos = start_idx
  local chunks = {}
  local total_len = 0

  while true do
    local line_end = buf:find("\r\n", pos, true)
    if not line_end then
      return nil, nil
    end
    local size_line = buf:sub(pos, line_end - 1)
    local hex_str = size_line:match("^%s*([0-9a-fA-F]+)")
    if not hex_str then
      return nil, "invalid chunk size"
    end
    local chunk_size = tonumber(hex_str, 16)
    if not chunk_size then
      return nil, "invalid chunk size"
    end
    pos = line_end + 2

    if chunk_size == 0 then
      -- Consume optional trailers until blank line (\r\n)
      if buf:sub(pos, pos + 1) == "\r\n" then
        return table.concat(chunks), pos + 2
      end
      local trailer_end = buf:find("\r\n\r\n", pos, true)
      if not trailer_end then
        return nil, nil
      end
      return table.concat(chunks), trailer_end + 4
    end

    total_len = total_len + chunk_size
    if total_len > MAX_BODY_BYTES then
      return nil, "payload too large"
    end

    if #buf < pos + chunk_size + 1 then
      return nil, nil
    end
    if buf:sub(pos + chunk_size, pos + chunk_size + 1) ~= "\r\n" then
      return nil, "missing chunk CRLF"
    end

    table.insert(chunks, buf:sub(pos, pos + chunk_size - 1))
    pos = pos + chunk_size + 2
  end
end

---Attempt to parse one full HTTP request from `buf`.
---Returns (req, rest_buf) on complete request, (nil, nil) if more bytes needed, or (nil, err_status) on parse error.
---@param buf string
---@return table|nil req
---@return string|integer|nil rest_or_status
local function try_parse_request(buf)
  local header_end = buf:find("\r\n\r\n", 1, true)
  if not header_end then
    if #buf > MAX_HEADER_BYTES then
      return nil, 431
    end
    return nil, nil
  end
  if header_end > MAX_HEADER_BYTES then
    return nil, 431
  end

  local header_block = buf:sub(1, header_end - 1)
  local first_crlf = header_block:find("\r\n", 1, true)
  local req_line = first_crlf and header_block:sub(1, first_crlf - 1) or header_block
  local method, raw_path, http_ver = req_line:match("^(%u+)%s+(%S+)%s+HTTP/(%d+%.%d+)$")
  if not method or not raw_path then
    return nil, 400
  end

  local headers = {}
  if first_crlf then
    local rest_headers = header_block:sub(first_crlf + 2) .. "\r\n"
    for line in rest_headers:gmatch("(.-)\r\n") do
      if line ~= "" then
        local k, v = line:match("^([^:]+):%s*(.*)$")
        if k then
          local lk = k:lower()
          if headers[lk] then
            headers[lk] = headers[lk] .. ", " .. v
          else
            headers[lk] = v
          end
        end
      end
    end
  end

  local body_start = header_end + 4
  local body = ""
  local next_pos = body_start

  local te = headers["transfer-encoding"]
  if te and te:lower():find("chunked", 1, true) then
    local decoded, next_or_err = parse_chunked_body(buf, body_start)
    if not decoded then
      if next_or_err == nil then
        return nil, nil
      end
      if next_or_err == "payload too large" then
        return nil, 413
      end
      return nil, 400
    end
    body = decoded
    next_pos = next_or_err --[[@as integer]]
  elseif headers["content-length"] then
    local cl = tonumber(headers["content-length"])
    if not cl or cl < 0 or math.floor(cl) ~= cl then
      return nil, 400
    end
    if cl > MAX_BODY_BYTES then
      return nil, 413
    end
    if #buf < body_start + cl - 1 then
      return nil, nil
    end
    body = buf:sub(body_start, body_start + cl - 1)
    next_pos = body_start + cl
  end

  local conn_hdr = (headers["connection"] or ""):lower()
  local close_after = conn_hdr:find("close", 1, true) ~= nil or (http_ver == "1.0" and not conn_hdr:find("keep-alive", 1, true))

  return {
    method = method,
    path = raw_path,
    version = http_ver,
    headers = headers,
    body = body,
    close_after = close_after,
  }, buf:sub(next_pos)
end

---Register or update an MCP session client record.
---@param server table
---@param session_id string
---@param pid integer|nil
---@return table client
function M.ensure_session(server, session_id, pid)
  local client = server.clients[session_id]
  if not client then
    client = {
      id = session_id,
      pid = pid,
      connected_at = uv.now(),
      state = "connected",
      handshake_complete = true,
      sse_streams = {},
    }
    server.clients[session_id] = client
  elseif pid and not client.pid then
    client.pid = pid
  end
  return client
end

---Remove a session and close any attached GET SSE notification streams.
---@param server table
---@param session_id string
---@return table|nil removed
function M.remove_session(server, session_id)
  local client = server.clients[session_id]
  if not client then
    return nil
  end
  server.clients[session_id] = nil
  client.state = "closed"
  for _, sse_ctx in ipairs(client.sse_streams or {}) do
    M.end_sse_response(sse_ctx)
  end
  client.sse_streams = {}
  return client
end

---Attach a GET SSE notification stream to a session.
---@param client table
---@param sse_ctx table
function M.attach_notification_stream(client, sse_ctx)
  client.sse_streams = client.sse_streams or {}
  table.insert(client.sse_streams, sse_ctx)
  local orig_on_disconnect = sse_ctx.on_disconnect
  sse_ctx.on_disconnect = function()
    for i = #client.sse_streams, 1, -1 do
      if client.sse_streams[i] == sse_ctx then
        table.remove(client.sse_streams, i)
      end
    end
    if orig_on_disconnect then
      orig_on_disconnect()
    end
  end
end

---Send a JSON-RPC notification over all open GET SSE streams of a specific client.
---@param server table
---@param client_id string
---@param json_message string
---@param on_written fun(err: string|nil)|nil
---@return boolean sent
function M.send_to_client(server, client_id, json_message, on_written)
  local client = server and server.clients and server.clients[client_id]
  if not client or client.state ~= "connected" then
    return false
  end
  local sent = false
  for _, sse_ctx in ipairs(client.sse_streams or {}) do
    if not sse_ctx.closed then
      if M.send_sse_event(sse_ctx, "message", json_message, on_written) then
        sent = true
      end
    end
  end
  return sent
end

---Broadcast a JSON-RPC notification to all connected clients with open GET SSE streams.
---@param server table
---@param json_message string
---@param on_written fun(written: integer)|nil
---@return integer count
function M.broadcast(server, json_message, on_written)
  if not server or not server.clients then
    return 0
  end
  local targets = {}
  for _, client in pairs(server.clients) do
    if client.state == "connected" then
      for _, sse_ctx in ipairs(client.sse_streams or {}) do
        if not sse_ctx.closed then
          table.insert(targets, sse_ctx)
        end
      end
    end
  end
  if #targets == 0 then
    return 0
  end
  local pending = #targets
  local succeeded = 0
  for _, sse_ctx in ipairs(targets) do
    M.send_sse_event(sse_ctx, "message", json_message, function(err)
      if not err then
        succeeded = succeeded + 1
      end
      pending = pending - 1
      if pending == 0 and on_written then
        on_written(succeeded)
      end
    end)
  end
  return #targets
end

---Get connected client count.
---@param server table
---@return integer
function M.get_client_count(server)
  if not server or not server.clients then
    return 0
  end
  local count = 0
  for _, client in pairs(server.clients) do
    if client.state == "connected" then
      count = count + 1
    end
  end
  return count
end

---Get connected clients metadata list.
---@param server table
---@return table[]
function M.get_clients_info(server)
  local list = {}
  if not server or not server.clients then
    return list
  end
  for _, client in pairs(server.clients) do
    table.insert(list, {
      id = client.id,
      pid = client.pid,
      state = client.state,
      handshake_complete = client.handshake_complete,
      connected_at = client.connected_at,
    })
  end
  return list
end

---Create and start the loopback HTTP/1.1 Streamable HTTP MCP server.
---@param config AntigravityConfig
---@param callbacks table { on_post, on_get, on_delete, on_error }
---@param auth_token string|nil
---@return table|nil server
---@return string|nil error_msg
function M.create_server(config, callbacks, auth_token)
  local min_port = (config and config.port_range and config.port_range.min) or 10000
  local max_port = (config and config.port_range and config.port_range.max) or 65535

  local range_size = max_port - min_port + 1
  local start_offset = math.random(0, math.max(0, range_size - 1))
  local max_attempts = math.min(range_size, 256)

  local server = {
    tcp = nil,
    port = nil,
    auth_token = auth_token,
    callbacks = callbacks or {},
    clients = {},
    connections = {},
    stopped = false,
  }

  local function handle_connection(client_sock)
    local conn = {
      socket = client_sock,
      buffer = "",
      closed = false,
      streaming = false,
      active_sse = nil,
      on_close = nil,
    }
    server.connections[conn] = true

    function conn.close()
      if conn.closed then
        return
      end
      conn.closed = true
      server.connections[conn] = nil
      local active_sse = conn.active_sse
      conn.active_sse = nil
      if active_sse then
        local disc = active_sse.on_disconnect
        active_sse.on_disconnect = nil
        M.cleanup_sse(active_sse)
        if disc then
          vim.schedule(disc)
        end
      end
      local on_close = conn.on_close
      conn.on_close = nil
      if on_close then
        vim.schedule(on_close)
      end
      safe_close(client_sock)
    end

    client_sock:read_start(function(read_err, chunk)
      if read_err or not chunk then
        conn.close()
        return
      end
      if conn.streaming then
        -- Ignore client payload once connection switched to server SSE stream.
        return
      end
      conn.buffer = conn.buffer .. chunk

      while not conn.closed and not conn.streaming and #conn.buffer > 0 do
        local req, rest_or_status = try_parse_request(conn.buffer)
        if not req then
          if type(rest_or_status) == "number" then
            M.send_http_response(conn, rest_or_status, "", "text/plain", nil, true)
            return
          end
          -- Incomplete request; wait for more bytes.
          return
        end

        conn.buffer = rest_or_status --[[@as string]]

        if not is_allowed_origin(req.headers["origin"]) then
          M.send_http_response(
            conn,
            403,
            vim.json.encode({ error = "Forbidden origin" }),
            "application/json",
            nil,
            true
          )
          return
        end

        if not is_mcp_path(req.path) then
          M.send_http_response(
            conn,
            404,
            vim.json.encode({ error = "Not Found" }),
            "application/json",
            nil,
            req.close_after
          )
        elseif req.method == "OPTIONS" then
          M.send_http_response(conn, 204, "", nil, {
            ["Allow"] = "POST, GET, DELETE, OPTIONS",
          }, req.close_after)
        elseif not check_auth(req.headers, server.auth_token) then
          M.send_http_response(
            conn,
            401,
            vim.json.encode({ error = "Unauthorized" }),
            "application/json",
            { ["WWW-Authenticate"] = 'Bearer realm="antigravity-neovim"' },
            true
          )
          return
        else
          local accept = (req.headers["accept"] or ""):lower()
          local req_ctx = {
            conn = conn,
            method = req.method,
            path = req.path,
            headers = req.headers,
            body = req.body,
            close_after = req.close_after,
            accepts_sse = accept:find("text/event-stream", 1, true) ~= nil,
            session_id = req.headers["mcp-session-id"],
            client_pid = tonumber(req.headers["x-antigravity-nvim-pid"]),
          }

          if req.method == "POST" then
            if server.callbacks.on_post then
              vim.schedule(function()
                if not server.stopped and not conn.closed then
                  server.callbacks.on_post(req_ctx)
                end
              end)
            else
              M.send_http_response(conn, 500, "", "text/plain", nil, true)
            end
          elseif req.method == "GET" then
            if req_ctx.accepts_sse and server.callbacks.on_get then
              conn.streaming = true
              vim.schedule(function()
                if not server.stopped and not conn.closed then
                  server.callbacks.on_get(req_ctx)
                end
              end)
              return
            else
              M.send_http_response(conn, 405, "", "text/plain", { ["Allow"] = "POST, GET, DELETE" }, req.close_after)
            end
          elseif req.method == "DELETE" then
            if server.callbacks.on_delete then
              vim.schedule(function()
                if not server.stopped and not conn.closed then
                  server.callbacks.on_delete(req_ctx)
                end
              end)
            else
              M.send_http_response(conn, 200, "", "text/plain", nil, req.close_after)
            end
          else
            M.send_http_response(conn, 405, "", "text/plain", { ["Allow"] = "POST, GET, DELETE" }, req.close_after)
          end
        end
      end
    end)
  end

  local listener = uv.new_tcp()
  if not listener then
    return nil, "Failed to create TCP listener"
  end

  local final_port = nil
  local last_err = nil
  for attempt = 0, max_attempts - 1 do
    local candidate = min_port + ((start_offset + attempt) % range_size)
    local ok_b, b_err = listener:bind("127.0.0.1", candidate)
    if ok_b then
      local ok_l, l_err = listener:listen(128, function(err)
        if err then
          if server.callbacks.on_error then
            vim.schedule(function()
              server.callbacks.on_error("TCP accept error: " .. tostring(err))
            end)
          end
          return
        end
        local client_sock = uv.new_tcp()
        if not client_sock then
          return
        end
        local accept_ok = pcall(function()
          listener:accept(client_sock)
        end)
        if not accept_ok then
          safe_close(client_sock)
          return
        end
        handle_connection(client_sock)
      end)
      if ok_l then
        final_port = candidate
        break
      else
        last_err = l_err
        safe_close(listener)
        listener = uv.new_tcp()
        if not listener then
          return nil, "Failed to recreate TCP listener"
        end
      end
    else
      last_err = b_err
    end
  end

  if not final_port then
    safe_close(listener)
    return nil, string.format("No free port in %d-%d (%s)", min_port, max_port, tostring(last_err or "bind failed"))
  end

  server.tcp = listener
  server.port = final_port
  return server, nil
end

---Stop the HTTP server and close all active connections and sessions.
---@param server table|nil
function M.stop_server(server)
  if not server or server.stopped then
    return
  end
  server.stopped = true

  for session_id in pairs(server.clients) do
    M.remove_session(server, session_id)
  end

  local conns = {}
  for conn in pairs(server.connections) do
    table.insert(conns, conn)
  end
  for _, conn in ipairs(conns) do
    conn.on_close = nil
    if conn.active_sse then
      conn.active_sse.on_disconnect = nil
    end
    conn.close()
  end

  safe_close(server.tcp)
  server.tcp = nil
end

return M
