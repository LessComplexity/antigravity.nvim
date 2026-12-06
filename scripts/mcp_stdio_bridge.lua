#!/usr/bin/env -S nvim --clean -l
---Zero-dependency stdio-to-Streamable-HTTP MCP bridge for antigravity.nvim.
---Executed by Antigravity CLI (`agy`) via:
---  nvim --clean -l /path/to/antigravity.nvim/scripts/mcp_stdio_bridge.lua
---
---Discovers the parent Neovim instance via ANTIGRAVITY_NVIM_LOCKFILE,
---ANTIGRAVITY_NVIM_PORT + ANTIGRAVITY_NVIM_TOKEN, or ~/.gemini/antigravity-nvim/*.lock
---matching the current working directory.

local uv = vim.uv or vim.loop

local function get_ppid()
  if uv.os_getppid then
    local ok, p = pcall(uv.os_getppid)
    if ok and type(p) == "number" and p > 0 then
      return p
    end
  end
  local f = io.open("/proc/self/stat", "r")
  if f then
    local content = f:read("*a")
    f:close()
    local ppid = content and tonumber(content:match("^%d+%s+%(.+%)%s+%S+%s+(%d+)"))
    if ppid and ppid > 0 then
      return ppid
    end
  end
  return nil
end

local function pid_alive(pid)
  if type(pid) ~= "number" or pid <= 0 then
    return false
  end
  local ok, res = pcall(uv.kill, pid, 0)
  return ok and res == 0
end

local function read_lockfile(path)
  if not path or path == "" then
    return nil
  end
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  if not content or content == "" then
    return nil
  end
  local ok, data = pcall(vim.json.decode, content)
  if not ok or type(data) ~= "table" then
    return nil
  end
  local port = tonumber(data.port)
  if not port then
    port = tonumber(path:match("(%d+)%.lock$"))
  end
  if not port or port <= 0 or type(data.authToken) ~= "string" then
    return nil
  end
  return {
    port = port,
    token = data.authToken,
    pid = tonumber(data.pid),
    workspaceFolders = type(data.workspaceFolders) == "table" and data.workspaceFolders or {},
  }
end

local function normalize_dir(p)
  if type(p) ~= "string" then
    return ""
  end
  local s = p:gsub("/+$", "")
  return s == "" and "/" or s
end

local function path_matches_workspace(cwd, ws)
  local nc = normalize_dir(cwd)
  local nw = normalize_dir(ws)
  if nw == "" then
    return 0
  end
  if nc == nw then
    return #nw + 1
  end
  if nw == "/" then
    return 1
  end
  if nc:sub(1, #nw + 1) == nw .. "/" then
    return #nw
  end
  return 0
end

local function discover_target()
  local lock_env = os.getenv("ANTIGRAVITY_NVIM_LOCKFILE")
  if lock_env and lock_env ~= "" then
    local info = read_lockfile(lock_env)
    if info then
      return info
    end
  end

  local port_env = tonumber(os.getenv("ANTIGRAVITY_NVIM_PORT") or "")
  local token_env = os.getenv("ANTIGRAVITY_NVIM_TOKEN")
  if port_env and port_env > 0 then
    return { port = port_env, token = token_env or "" }
  end

  local custom_dir = os.getenv("ANTIGRAVITY_NVIM_DIR")
  local lock_dir
  if custom_dir and custom_dir ~= "" then
    lock_dir = custom_dir .. "/ide"
  else
    local home = os.getenv("HOME") or (uv.os_homedir and uv.os_homedir()) or ""
    lock_dir = home .. "/.gemini/antigravity-nvim"
  end

  local req = uv.fs_scandir(lock_dir)
  if not req then
    return nil
  end

  local cwd = uv.cwd() or ""
  local best = nil
  local best_score = -1
  local best_mtime = -1

  while true do
    local name, ftype = uv.fs_scandir_next(req)
    if not name then
      break
    end
    if (ftype == "file" or ftype == nil) and name:match("^%d+%.lock$") then
      local full = lock_dir .. "/" .. name
      local info = read_lockfile(full)
      if info and (not info.pid or pid_alive(info.pid)) then
        local score = 0
        for _, ws in ipairs(info.workspaceFolders) do
          local s = path_matches_workspace(cwd, ws)
          if s > score then
            score = s
          end
        end
        local stat = uv.fs_stat(full)
        local mtime = (stat and stat.mtime and stat.mtime.sec) or 0
        if score > best_score or (score == best_score and mtime > best_mtime) then
          best_score = score
          best_mtime = mtime
          best = info
        end
      end
    end
  end

  return best
end

local function write_stdout_line(text)
  io.stdout:write(text .. "\n")
  io.stdout:flush()
end

local function decode_chunked(raw)
  local pos = 1
  local parts = {}
  while pos <= #raw do
    local line_end = raw:find("\r\n", pos, true)
    if not line_end then
      break
    end
    local hex = raw:sub(pos, line_end - 1):match("^%s*([0-9a-fA-F]+)")
    local size = hex and tonumber(hex, 16)
    if not size then
      break
    end
    pos = line_end + 2
    if size == 0 then
      break
    end
    table.insert(parts, raw:sub(pos, pos + size - 1))
    pos = pos + size + 2
  end
  return table.concat(parts)
end

local session_id = nil
local ppid = get_ppid()
local in_flight = 0
local stdin_eof = false
local done = false
local delete_sent = false

local function maybe_finish()
  if not stdin_eof or in_flight > 0 then
    return
  end
  if session_id and not delete_sent then
    delete_sent = true
    local target = discover_target()
    if target then
      local sock = uv.new_tcp()
      local finished_del = false
      local timer = uv.new_timer()
      local function finish_del()
        if finished_del then
          return
        end
        finished_del = true
        if timer and not timer:is_closing() then
          pcall(timer.stop, timer)
          pcall(timer.close, timer)
        end
        if sock and not sock:is_closing() then
          pcall(sock.close, sock)
        end
        done = true
      end
      if timer then
        timer:start(500, 0, finish_del)
      end
      if sock then
        sock:connect("127.0.0.1", target.port, function(cerr)
          if cerr then
            finish_del()
            return
          end
          local lines = {
            "DELETE /mcp HTTP/1.1",
            "Host: 127.0.0.1:" .. tostring(target.port),
            "Mcp-Session-Id: " .. session_id,
            "Connection: close",
          }
          if target.token and target.token ~= "" then
            table.insert(lines, "Authorization: Bearer " .. target.token)
          end
          table.insert(lines, "")
          table.insert(lines, "")
          sock:write(table.concat(lines, "\r\n"), function()
            sock:read_start(function(rerr, chunk)
              if rerr or not chunk then
                finish_del()
              end
            end)
          end)
        end)
        return
      end
    end
  end
  done = true
end

local function handle_offline_fallback(msg)
  if msg.id == nil then
    return
  end
  local method = msg.method
  if method == "initialize" then
    local req_ver = type(msg.params) == "table" and msg.params.protocolVersion or nil
    local ver = (req_ver == "2024-11-05" or req_ver == "2025-03-26") and req_ver or "2025-03-26"
    write_stdout_line(vim.json.encode({
      jsonrpc = "2.0",
      id = msg.id,
      result = {
        protocolVersion = ver,
        capabilities = { tools = { listChanged = true } },
        serverInfo = { name = "antigravity-neovim", version = "0.1.0" },
        instructions = "No running Neovim instance with antigravity.nvim was found.",
      },
    }))
  elseif method == "ping" then
    write_stdout_line(vim.json.encode({ jsonrpc = "2.0", id = msg.id, result = vim.empty_dict() }))
  elseif method == "tools/list" then
    write_stdout_line(vim.json.encode({ jsonrpc = "2.0", id = msg.id, result = { tools = {} } }))
  elseif method == "prompts/list" then
    write_stdout_line(vim.json.encode({ jsonrpc = "2.0", id = msg.id, result = { prompts = {} } }))
  elseif method == "resources/list" then
    write_stdout_line(vim.json.encode({ jsonrpc = "2.0", id = msg.id, result = { resources = {} } }))
  else
    write_stdout_line(vim.json.encode({
      jsonrpc = "2.0",
      id = msg.id,
      error = {
        code = -32000,
        message = "No running Neovim instance found for antigravity.nvim",
      },
    }))
  end
end

local function forward_message(raw_json, parsed)
  local target = discover_target()
  if not target then
    handle_offline_fallback(parsed)
    return
  end

  local is_notification = parsed.id == nil
  in_flight = in_flight + 1

  local sock = uv.new_tcp()
  if not sock then
    in_flight = in_flight - 1
    handle_offline_fallback(parsed)
    maybe_finish()
    return
  end

  local finished = false
  local function finish_req()
    if finished then
      return
    end
    finished = true
    if not sock:is_closing() then
      pcall(sock.read_stop, sock)
      pcall(sock.close, sock)
    end
    in_flight = in_flight - 1
    maybe_finish()
  end

  sock:connect("127.0.0.1", target.port, function(cerr)
    if cerr then
      finish_req()
      if not is_notification then
        handle_offline_fallback(parsed)
      end
      return
    end

    local headers = {
      "POST /mcp HTTP/1.1",
      "Host: 127.0.0.1:" .. tostring(target.port),
      "Content-Type: application/json",
      "Accept: application/json, text/event-stream",
      "Content-Length: " .. tostring(#raw_json),
      "Connection: close",
    }
    if target.token and target.token ~= "" then
      table.insert(headers, "Authorization: Bearer " .. target.token)
    end
    if session_id then
      table.insert(headers, "Mcp-Session-Id: " .. session_id)
    end
    if ppid then
      table.insert(headers, "X-Antigravity-Nvim-Pid: " .. tostring(ppid))
    end
    table.insert(headers, "")
    table.insert(headers, "")

    local request_bytes = table.concat(headers, "\r\n") .. raw_json
    local resp_buf = ""
    local headers_parsed = false
    local resp_status = 200
    local resp_headers = {}
    local is_sse = false
    local sse_buf = ""
    local body_buf = ""

    local function process_sse_buffer()
      while true do
        local sep = sse_buf:find("\n\n", 1, true)
        local sep_len = 2
        local crlf_sep = sse_buf:find("\r\n\r\n", 1, true)
        if crlf_sep and (not sep or crlf_sep < sep) then
          sep = crlf_sep
          sep_len = 4
        end
        if not sep then
          break
        end
        local block = sse_buf:sub(1, sep - 1)
        sse_buf = sse_buf:sub(sep + sep_len)

        local data_lines = {}
        for line in (block .. "\n"):gmatch("(.-)\n") do
          line = line:gsub("\r$", "")
          if line:sub(1, 5) == "data:" then
            local val = line:sub(6)
            if val:sub(1, 1) == " " then
              val = val:sub(2)
            end
            table.insert(data_lines, val)
          end
        end
        if #data_lines > 0 then
          local payload = table.concat(data_lines, "\n")
          if payload ~= "" then
            write_stdout_line(payload)
          end
        end
      end
    end

    sock:write(request_bytes, function(werr)
      if werr then
        finish_req()
        if not is_notification then
          write_stdout_line(vim.json.encode({
            jsonrpc = "2.0",
            id = parsed.id,
            error = { code = -32000, message = "Failed to write to Neovim MCP server: " .. tostring(werr) },
          }))
        end
        return
      end

      sock:read_start(function(rerr, chunk)
        if rerr then
          finish_req()
          return
        end
        if chunk then
          if not headers_parsed then
            resp_buf = resp_buf .. chunk
            local hend = resp_buf:find("\r\n\r\n", 1, true)
            if hend then
              headers_parsed = true
              local hblock = resp_buf:sub(1, hend - 1)
              local first_nl = hblock:find("\r\n", 1, true)
              local status_line = first_nl and hblock:sub(1, first_nl - 1) or hblock
              resp_status = tonumber(status_line:match("HTTP/%d+%.%d+%s+(%d+)")) or 200
              if first_nl then
                for line in (hblock:sub(first_nl + 2) .. "\r\n"):gmatch("(.-)\r\n") do
                  local k, v = line:match("^([^:]+):%s*(.*)$")
                  if k then
                    resp_headers[k:lower()] = v
                  end
                end
              end
              if resp_headers["mcp-session-id"] and resp_headers["mcp-session-id"] ~= "" then
                session_id = resp_headers["mcp-session-id"]
              end
              local ct = (resp_headers["content-type"] or ""):lower()
              is_sse = ct:find("text/event-stream", 1, true) ~= nil
              local remainder = resp_buf:sub(hend + 4)
              resp_buf = ""
              if is_sse then
                sse_buf = sse_buf .. remainder
                process_sse_buffer()
              else
                body_buf = body_buf .. remainder
              end
            end
          else
            if is_sse then
              sse_buf = sse_buf .. chunk
              process_sse_buffer()
            else
              body_buf = body_buf .. chunk
            end
          end
        else
          -- EOF on response
          if headers_parsed then
            if is_sse then
              if sse_buf ~= "" then
                sse_buf = sse_buf .. "\n\n"
                process_sse_buffer()
              end
            elseif not is_notification and resp_status ~= 202 and resp_status ~= 204 then
              local te = (resp_headers["transfer-encoding"] or ""):lower()
              local final_body = te:find("chunked", 1, true) and decode_chunked(body_buf) or body_buf
              final_body = vim.trim(final_body)
              if final_body ~= "" then
                write_stdout_line(final_body)
              end
            end
          elseif not is_notification then
            write_stdout_line(vim.json.encode({
              jsonrpc = "2.0",
              id = parsed.id,
              error = { code = -32000, message = "Empty response from Neovim MCP server" },
            }))
          end
          finish_req()
        end
      end)
    end)
  end)
end

-- Framer supporting both newline-delimited JSON-RPC (standard MCP stdio) and Content-Length headers.
local input_buf = ""

local function dispatch_json_text(text)
  text = vim.trim(text)
  if text == "" then
    return
  end
  local ok, parsed = pcall(vim.json.decode, text)
  if not ok or type(parsed) ~= "table" then
    return
  end
  forward_message(text, parsed)
end

local function consume_input()
  while #input_buf > 0 do
    -- Skip leading blank lines
    local lead_ws = input_buf:match("^[ \t\r\n]+")
    if lead_ws then
      input_buf = input_buf:sub(#lead_ws + 1)
      if #input_buf == 0 then
        break
      end
    end

    if input_buf:match("^[Cc]ontent%-[Ll]ength:") then
      local hend = input_buf:find("\r\n\r\n", 1, true)
      if not hend then
        break
      end
      local cl = tonumber(input_buf:sub(1, hend - 1):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
      if not cl then
        input_buf = input_buf:sub(hend + 4)
      else
        local total = hend + 3 + cl
        if #input_buf < total then
          break
        end
        local payload = input_buf:sub(hend + 4, total)
        input_buf = input_buf:sub(total + 1)
        dispatch_json_text(payload)
      end
    else
      local nl = input_buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = input_buf:sub(1, nl - 1):gsub("\r$", "")
      input_buf = input_buf:sub(nl + 1)
      dispatch_json_text(line)
    end
  end
end

local stdin_kind = uv.guess_handle(0)
if stdin_kind == "pipe" or stdin_kind == "tcp" or stdin_kind == "tty" then
  local stdin = uv.new_pipe(false)
  stdin:open(0)
  stdin:read_start(function(err, chunk)
    if err or not chunk then
      if #input_buf > 0 then
        dispatch_json_text(input_buf)
        input_buf = ""
      end
      stdin_eof = true
      if not stdin:is_closing() then
        pcall(stdin.read_stop, stdin)
        pcall(stdin.close, stdin)
      end
      maybe_finish()
      return
    end
    input_buf = input_buf .. chunk
    consume_input()
  end)
else
  -- Redirected regular file on fd 0
  local all = io.stdin:read("*a") or ""
  input_buf = all
  consume_input()
  if #input_buf > 0 then
    dispatch_json_text(input_buf)
    input_buf = ""
  end
  stdin_eof = true
  maybe_finish()
end

while not done do
  vim.wait(60000, function()
    return done
  end, 10)
end
