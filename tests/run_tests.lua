#!/usr/bin/env -S nvim --clean --headless -u NONE -l
---Comprehensive self-contained headless Neovim test suite for antigravity.nvim.
---Run via: nvim --clean --headless -u NONE -l tests/run_tests.lua

local uv = vim.uv or vim.loop

-- Locate plugin root relative to this test script
local script_source = debug.getinfo(1, "S").source
local plugin_root = script_source:match("^@(.-)tests[/\\]run_tests%.lua$")
if not plugin_root or plugin_root == "" then
  plugin_root = vim.fn.getcwd() .. "/"
end
plugin_root = vim.fn.fnamemodify(plugin_root, ":p")
if plugin_root:sub(-1) ~= "/" then
  plugin_root = plugin_root .. "/"
end

vim.opt.runtimepath:prepend(plugin_root)
package.path = plugin_root .. "lua/?.lua;" .. plugin_root .. "lua/?/init.lua;" .. package.path

-- Isolated temporary directory for test lockfiles, files, and mcp_config.json
local tmp_root = vim.fn.tempname()
vim.fn.mkdir(tmp_root, "p")
vim.env.ANTIGRAVITY_NVIM_DIR = tmp_root .. "/nvim_dir"

local passed = 0
local failed = 0
local failures = {}

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      string.format(
        "%s: expected %s, got %s",
        msg or "assertion failed",
        vim.inspect(expected),
        vim.inspect(actual)
      ),
      2
    )
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
  end
end

local function assert_false(cond, msg)
  if cond then
    error(msg or ("expected falsy value, got " .. vim.inspect(cond)), 2)
  end
end

local function assert_error(fn, msg)
  local ok = pcall(fn)
  if ok then
    error(msg or "expected function to raise an error", 2)
  end
end

local function run_test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.stdout:write("  [PASS] " .. name .. "\n")
  else
    failed = failed + 1
    table.insert(failures, { name = name, err = tostring(err) })
    io.stdout:write("  [FAIL] " .. name .. "\n         " .. tostring(err) .. "\n")
  end
  io.stdout:flush()
end

-- Simple async HTTP/1.1 loopback test client using libuv TCP + vim.wait
local function http_request(port, method, path, headers, body, timeout_ms)
  timeout_ms = timeout_ms or 5000
  local done = false
  local result = { status = nil, headers = {}, body = "", raw = "", err = nil }

  local sock = uv.new_tcp()
  sock:connect("127.0.0.1", port, function(cerr)
    if cerr then
      result.err = "connect: " .. tostring(cerr)
      done = true
      pcall(sock.close, sock)
      return
    end
    local req_lines = {
      string.format("%s %s HTTP/1.1", method, path),
      "Host: 127.0.0.1:" .. tostring(port),
      "Connection: close",
    }
    if body and #body > 0 then
      table.insert(req_lines, "Content-Length: " .. tostring(#body))
    end
    for k, v in pairs(headers or {}) do
      table.insert(req_lines, k .. ": " .. tostring(v))
    end
    table.insert(req_lines, "")
    table.insert(req_lines, "")
    local raw_req = table.concat(req_lines, "\r\n") .. (body or "")
    sock:write(raw_req, function(werr)
      if werr then
        result.err = "write: " .. tostring(werr)
        done = true
        pcall(sock.close, sock)
        return
      end
      sock:read_start(function(rerr, chunk)
        if rerr then
          result.err = "read: " .. tostring(rerr)
          done = true
          pcall(sock.close, sock)
          return
        end
        if chunk then
          result.raw = result.raw .. chunk
        else
          done = true
          pcall(sock.close, sock)
        end
      end)
    end)
  end)

  vim.wait(timeout_ms, function()
    return done
  end, 10)

  if not done then
    pcall(sock.close, sock)
    result.err = "timeout"
    return result
  end

  local hend = result.raw:find("\r\n\r\n", 1, true)
  if hend then
    local hblock = result.raw:sub(1, hend - 1)
    local first_nl = hblock:find("\r\n", 1, true)
    local status_line = first_nl and hblock:sub(1, first_nl - 1) or hblock
    result.status = tonumber(status_line:match("HTTP/%d+%.%d+%s+(%d+)"))
    if first_nl then
      for line in (hblock:sub(first_nl + 2) .. "\r\n"):gmatch("(.-)\r\n") do
        local k, v = line:match("^([^:]+):%s*(.*)$")
        if k then
          result.headers[k:lower()] = v
        end
      end
    end
    result.body = result.raw:sub(hend + 4)
  end

  return result
end

-- Async streaming HTTP client (for blocking SSE tools like openDiff)
local function start_http_request(port, method, path, headers, body)
  local state = { done = false, headers_received = false, status = nil, headers = {}, raw = "", body = "", err = nil }
  local sock = uv.new_tcp()
  state.sock = sock

  sock:connect("127.0.0.1", port, function(cerr)
    if cerr then
      state.err = "connect: " .. tostring(cerr)
      state.done = true
      pcall(sock.close, sock)
      return
    end
    local req_lines = {
      string.format("%s %s HTTP/1.1", method, path),
      "Host: 127.0.0.1:" .. tostring(port),
      "Connection: close",
    }
    if body and #body > 0 then
      table.insert(req_lines, "Content-Length: " .. tostring(#body))
    end
    for k, v in pairs(headers or {}) do
      table.insert(req_lines, k .. ": " .. tostring(v))
    end
    table.insert(req_lines, "")
    table.insert(req_lines, "")
    sock:write(table.concat(req_lines, "\r\n") .. (body or ""), function(werr)
      if werr then
        state.err = "write: " .. tostring(werr)
        state.done = true
        pcall(sock.close, sock)
        return
      end
      sock:read_start(function(rerr, chunk)
        if rerr then
          state.err = "read: " .. tostring(rerr)
          state.done = true
          pcall(sock.close, sock)
          return
        end
        if chunk then
          state.raw = state.raw .. chunk
          if not state.headers_received then
            local hend = state.raw:find("\r\n\r\n", 1, true)
            if hend then
              state.headers_received = true
              local hblock = state.raw:sub(1, hend - 1)
              local first_nl = hblock:find("\r\n", 1, true)
              local status_line = first_nl and hblock:sub(1, first_nl - 1) or hblock
              state.status = tonumber(status_line:match("HTTP/%d+%.%d+%s+(%d+)"))
              if first_nl then
                for line in (hblock:sub(first_nl + 2) .. "\r\n"):gmatch("(.-)\r\n") do
                  local k, v = line:match("^([^:]+):%s*(.*)$")
                  if k then
                    state.headers[k:lower()] = v
                  end
                end
              end
              state.body = state.raw:sub(hend + 4)
            end
          else
            state.body = state.body .. chunk
          end
        else
          state.done = true
          pcall(sock.close, sock)
        end
      end)
    end)
  end)

  return state
end

io.stdout:write("Running antigravity.nvim headless test suite...\n")

-- ============================================================================
-- 1. Plugin load, setup(), version, commands, health check
-- ============================================================================
run_test("1. plugin load, setup(), version, all 25 commands, and health check", function()
  vim.cmd("source " .. vim.fn.fnameescape(plugin_root .. "plugin/antigravity.lua"))
  assert_eq(vim.g.loaded_antigravity, 1, "loaded_antigravity guard")

  local ag = require("antigravity")
  local ver = ag.get_version()
  assert_eq(ver.version, "0.1.0", "version from VERSION file")

  ag.setup({
    auto_start = true,
    log_level = "error",
    terminal = {
      provider = "native",
      show_native_term_exit_tip = false,
      tabs = {
        enabled = true,
        show_winbar = true,
        show_when_single = true,
        keymaps = true,
      },
    },
  })

  assert_true(ag.state.initialized, "initialized flag")
  assert_true(ag.state.server ~= nil, "server started")
  assert_true(type(ag.state.port) == "number" and ag.state.port >= 10000, "valid port")
  assert_true(type(ag.state.auth_token) == "string" and #ag.state.auth_token == 32, "32-char auth token")

  local expected_cmds = {
    "Antigravity",
    "AntigravityFocus",
    "AntigravityOpen",
    "AntigravityClose",
    "AntigravityCloseAll",
    "AntigravityNewSession",
    "AntigravityNextSession",
    "AntigravityPrevSession",
    "AntigravitySelectSession",
    "AntigravityListSessions",
    "AntigravityRenameSession",
    "AntigravityCloseSession",
    "AntigravitySelectModel",
    "AntigravityAdd",
    "AntigravitySend",
    "AntigravitySendText",
    "AntigravityTreeAdd",
    "AntigravityStatus",
    "AntigravityStart",
    "AntigravityStop",
    "AntigravityDiffAccept",
    "AntigravityDiffDeny",
    "AntigravityCloseAllDiffs",
    "AntigravityMcpInstall",
    "AntigravityMcpUninstall",
  }
  local cmds = vim.api.nvim_get_commands({})
  for _, name in ipairs(expected_cmds) do
    assert_true(cmds[name] ~= nil, "missing command :" .. name)
  end

  -- Check health module runs cleanly without raising
  local health = require("antigravity.health")
  health.check()
end)

-- ============================================================================
-- 2. Config defaults, validation, legacy diff_opts mapping, tabs validation
-- ============================================================================
run_test("2. config defaults, validation errors, legacy diff_opts, tabs config", function()
  local config = require("antigravity.config")
  local applied = config.apply({
    diff_opts = { vertical_split = false, open_in_current_tab = false },
    terminal = { tabs = { sync_cli_title = false, max_name_length = 24 } },
  })
  assert_eq(applied.diff_opts.layout, "horizontal", "legacy vertical_split=false -> horizontal")
  assert_eq(applied.diff_opts.open_in_new_tab, true, "legacy open_in_current_tab=false -> open_in_new_tab=true")
  assert_eq(applied.terminal.tabs.sync_cli_title, false, "sync_cli_title applied")
  assert_true(#applied.models >= 10, "default agy models populated")

  assert_error(function()
    config.apply({ port_range = { min = 5000, max = 4000 } })
  end, "invalid port range")
  assert_error(function()
    config.apply({ log_level = "bogus" })
  end, "invalid log_level")
  assert_error(function()
    config.apply({ terminal = { tabs = { sync_cli_title = "invalid" } } })
  end, "invalid sync_cli_title")
  assert_error(function()
    config.apply({ terminal = { tabs = { max_name_length = 1 } } })
  end, "max_name_length < 2")
  assert_error(function()
    config.apply({ terminal = { provider_opts = { external_terminal_cmd = "alacritty -e agy" } } })
  end, "external_terminal_cmd missing %s")
end)

-- ============================================================================
-- 3. Lockfile CSPRNG, atomic 0600 create/read/remove, workspace folders
-- ============================================================================
run_test("3. lockfile CSPRNG token, atomic 0600 create/read/remove, workspace folders", function()
  local lockfile = require("antigravity.lockfile")
  local t1 = lockfile.generate_auth_token()
  local t2 = lockfile.generate_auth_token()
  assert_eq(#t1, 32, "token length 32")
  assert_true(t1:match("^[0-9a-f]+$") ~= nil, "lowercase hex")
  assert_true(t1 ~= t2, "tokens differ")

  local test_port = 59991
  local ok, path, tok = lockfile.create(test_port, t1)
  assert_true(ok, "lockfile.create ok")
  assert_eq(tok, t1, "returned token matches")

  local stat = uv.fs_stat(path)
  assert_true(stat ~= nil, "lockfile exists")
  assert_eq(bit.band(stat.mode, tonumber("777", 8)), tonumber("600", 8), "lockfile mode 0600")

  local rok, rtok = lockfile.get_auth_token(test_port)
  assert_true(rok, "get_auth_token ok")
  assert_eq(rtok, t1, "read token matches")

  local f = assert(io.open(path, "r"))
  local data = vim.json.decode(f:read("*a"))
  f:close()
  assert_eq(data.transport, "http", "lockfile transport is http")
  assert_eq(data.url, "http://127.0.0.1:" .. test_port .. "/mcp", "lockfile url")
  assert_true(#data.workspaceFolders >= 1, "workspaceFolders populated")

  local rm_ok = lockfile.remove(test_port)
  assert_true(rm_ok, "lockfile.remove ok")
  assert_true(uv.fs_stat(path) == nil, "lockfile removed")
end)

-- ============================================================================
-- 4. Streamable HTTP MCP Server (auth, origin, path, tools, blocking openDiff)
-- ============================================================================
run_test("4a. Streamable HTTP MCP auth, origin, path, initialize, tools/list, and sync tools", function()
  local ag = require("antigravity")
  local port = ag.state.port
  local token = ag.state.auth_token
  local auth_hdr = {
    ["Authorization"] = "Bearer " .. token,
    ["Content-Type"] = "application/json",
    ["Accept"] = "application/json, text/event-stream",
  }

  -- Auth rejection
  local r401 = http_request(port, "POST", "/mcp", { ["Content-Type"] = "application/json" }, "{}")
  assert_eq(r401.status, 401, "missing auth -> 401")

  local r401b = http_request(port, "POST", "/mcp", { ["Authorization"] = "Bearer wrongtoken" }, "{}")
  assert_eq(r401b.status, 401, "wrong auth -> 401")

  -- Origin rejection
  local r403 = http_request(port, "POST", "/mcp", {
    ["Authorization"] = "Bearer " .. token,
    ["Origin"] = "https://evil.example.com",
  }, "{}")
  assert_eq(r403.status, 403, "non-localhost origin -> 403")

  -- Path rejection
  local r404 = http_request(port, "POST", "/unknown", auth_hdr, "{}")
  assert_eq(r404.status, 404, "unknown path -> 404")

  -- initialize
  local init_body = vim.json.encode({
    jsonrpc = "2.0",
    id = 1,
    method = "initialize",
    params = { protocolVersion = "2025-03-26", clientInfo = { name = "test", version = "1.0" } },
  })
  local r_init = http_request(port, "POST", "/mcp", auth_hdr, init_body)
  assert_eq(r_init.status, 200, "initialize -> 200")
  local sid = r_init.headers["mcp-session-id"]
  assert_true(type(sid) == "string" and #sid >= 16, "Mcp-Session-Id returned")
  local init_json = vim.json.decode(r_init.body)
  assert_eq(init_json.result.serverInfo.name, "antigravity-neovim", "serverInfo.name")
  assert_true(type(init_json.result.instructions) == "string" and #init_json.result.instructions > 20, "instructions set")

  local sess_hdr = vim.tbl_extend("force", auth_hdr, { ["Mcp-Session-Id"] = sid })

  -- notifications/initialized -> 202
  local notif_body = vim.json.encode({ jsonrpc = "2.0", method = "notifications/initialized" })
  local r_notif = http_request(port, "POST", "/mcp", sess_hdr, notif_body)
  assert_eq(r_notif.status, 202, "notifications/initialized -> 202")

  -- tools/list
  local list_body = vim.json.encode({ jsonrpc = "2.0", id = 2, method = "tools/list" })
  local r_list = http_request(port, "POST", "/mcp", sess_hdr, list_body)
  assert_eq(r_list.status, 200, "tools/list -> 200")
  local list_json = vim.json.decode(r_list.body)
  local tool_names = {}
  for _, t in ipairs(list_json.result.tools) do
    tool_names[t.name] = true
  end
  local expected_tools = {
    "openFile",
    "openDiff",
    "getCurrentSelection",
    "getLatestSelection",
    "getOpenEditors",
    "getDiagnostics",
    "getWorkspaceFolders",
    "checkDocumentDirty",
    "saveDocument",
    "closeAllDiffTabs",
  }
  for _, tn in ipairs(expected_tools) do
    assert_true(tool_names[tn], "tools/list includes " .. tn)
  end
  assert_false(tool_names["close_tab"], "close_tab is internal and excluded from tools/list")

  -- Create a real sample file and test openFile, getOpenEditors, checkDocumentDirty, saveDocument, getCurrentSelection, getWorkspaceFolders, getDiagnostics, closeAllDiffTabs
  local sample_file = tmp_root .. "/sample_mcp.lua"
  local sf = assert(io.open(sample_file, "wb"))
  sf:write("local a = 1\nlocal b = 2\nlocal c = 3\n")
  sf:close()

  local function call_tool(id, name, args)
    local req = vim.json.encode({
      jsonrpc = "2.0",
      id = id,
      method = "tools/call",
      params = { name = name, arguments = args or vim.empty_dict() },
    })
    local resp = http_request(port, "POST", "/mcp", sess_hdr, req)
    assert_eq(resp.status, 200, "tools/call " .. name .. " -> 200")
    local decoded = vim.json.decode(resp.body)
    assert_true(decoded.error == nil, "tools/call " .. name .. " error: " .. vim.inspect(decoded.error))
    return decoded.result
  end

  local ws_res = call_tool(3, "getWorkspaceFolders")
  local ws_data = vim.json.decode(ws_res.content[1].text)
  assert_true(ws_data.success, "getWorkspaceFolders success")

  local open_res = call_tool(4, "openFile", { filePath = sample_file, startLine = 2, endLine = 3 })
  assert_true(open_res.content[1].text:find("Opened file", 1, true) ~= nil, "openFile text")

  local ed_res = call_tool(5, "getOpenEditors")
  local ed_data = vim.json.decode(ed_res.content[1].text)
  local found_sample = false
  for _, tab in ipairs(ed_data.tabs) do
    if tab.fileName == sample_file then
      found_sample = true
    end
  end
  assert_true(found_sample, "getOpenEditors includes opened sample file")

  local dirty_res = call_tool(6, "checkDocumentDirty", { filePath = sample_file })
  local dirty_data = vim.json.decode(dirty_res.content[1].text)
  assert_true(dirty_data.success, "checkDocumentDirty success")
  assert_eq(dirty_data.isDirty, false, "sample file clean")

  -- Modify buffer and verify checkDocumentDirty -> true, then saveDocument -> false
  local bufnr = vim.fn.bufnr(sample_file)
  vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "local a = 42" })
  local dirty2 = vim.json.decode(call_tool(7, "checkDocumentDirty", { filePath = sample_file }).content[1].text)
  assert_eq(dirty2.isDirty, true, "modified buffer is dirty")

  local save_res = vim.json.decode(call_tool(8, "saveDocument", { filePath = sample_file }).content[1].text)
  assert_true(save_res.success and save_res.saved, "saveDocument succeeded")
  local dirty3 = vim.json.decode(call_tool(9, "checkDocumentDirty", { filePath = sample_file }).content[1].text)
  assert_eq(dirty3.isDirty, false, "buffer clean after saveDocument")

  local cur_sel = vim.json.decode(call_tool(10, "getCurrentSelection").content[1].text)
  assert_true(cur_sel.success, "getCurrentSelection success")

  local latest_sel = call_tool(11, "getLatestSelection")
  assert_true(latest_sel.content[1].text ~= nil, "getLatestSelection returned content")

  local diag_res = call_tool(12, "getDiagnostics")
  assert_true(type(vim.json.decode(diag_res.content[1].text)) == "table", "getDiagnostics returns JSON array")

  local close_diffs = call_tool(13, "closeAllDiffTabs")
  assert_true(close_diffs.content[1].text:find("CLOSED_", 1, true) ~= nil, "closeAllDiffTabs text")

  -- DELETE /mcp closes session
  local r_del = http_request(port, "DELETE", "/mcp", sess_hdr, "")
  assert_eq(r_del.status, 200, "DELETE /mcp -> 200")
end)

run_test("4b. blocking openDiff over Streamable HTTP SSE (accept, deny, and DELETE cancel)", function()
  local ag = require("antigravity")
  local diff = require("antigravity.diff")
  local port = ag.state.port
  local token = ag.state.auth_token
  local base_hdr = {
    ["Authorization"] = "Bearer " .. token,
    ["Content-Type"] = "application/json",
    ["Accept"] = "application/json, text/event-stream",
  }

  local diff_file = tmp_root .. "/diff_target.lua"
  local f = assert(io.open(diff_file, "wb"))
  f:write("return 'old'\n")
  f:close()
  vim.cmd("edit " .. vim.fn.fnameescape(diff_file))

  -- Initialize session
  local r_init = http_request(
    port,
    "POST",
    "/mcp",
    base_hdr,
    vim.json.encode({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
  )
  local sid = r_init.headers["mcp-session-id"]
  local sess_hdr = vim.tbl_extend("force", base_hdr, { ["Mcp-Session-Id"] = sid })

  -- 1) Accept path
  local accept_req = start_http_request(
    port,
    "POST",
    "/mcp",
    sess_hdr,
    vim.json.encode({
      jsonrpc = "2.0",
      id = 101,
      method = "tools/call",
      params = {
        name = "openDiff",
        arguments = {
          old_file_path = diff_file,
          new_file_path = diff_file,
          new_file_contents = "return 'accepted'\n",
          tab_name = "Test Accept Diff",
        },
      },
    })
  )

  local opened = vim.wait(3000, function()
    return accept_req.headers_received and diff._get_active_diffs()["Test Accept Diff"] ~= nil
  end, 15)
  assert_true(opened, "openDiff SSE headers sent and diff active")
  assert_eq(accept_req.status, 200, "SSE 200 OK")
  assert_true((accept_req.headers["content-type"] or ""):find("text/event-stream", 1, true) ~= nil, "SSE content-type")

  diff.accept_current_diff()
  local finished = vim.wait(3000, function()
    return accept_req.done
  end, 15)
  assert_true(finished, "accept SSE stream completed")
  assert_true(accept_req.body:find("FILE_SAVED", 1, true) ~= nil, "SSE body contains FILE_SAVED: " .. accept_req.body)

  -- Close saved diff and write accepted buffer cleanly before next test
  diff.close_saved_diffs("test cleanup")
  vim.cmd("silent! wall")

  -- 2) Deny path
  local deny_req = start_http_request(
    port,
    "POST",
    "/mcp",
    sess_hdr,
    vim.json.encode({
      jsonrpc = "2.0",
      id = 102,
      method = "tools/call",
      params = {
        name = "openDiff",
        arguments = {
          old_file_path = diff_file,
          new_file_path = diff_file,
          new_file_contents = "return 'denied'\n",
          tab_name = "Test Deny Diff",
        },
      },
    })
  )

  local opened_deny = vim.wait(3000, function()
    return deny_req.headers_received and diff._get_active_diffs()["Test Deny Diff"] ~= nil
  end, 15)
  assert_true(opened_deny, "second openDiff active")

  diff.deny_current_diff()
  local finished_deny = vim.wait(3000, function()
    return deny_req.done
  end, 15)
  assert_true(finished_deny, "deny SSE stream completed")
  assert_true(deny_req.body:find("DIFF_REJECTED", 1, true) ~= nil, "SSE body contains DIFF_REJECTED: " .. deny_req.body)

  -- 3) DELETE /mcp cancels pending diff
  local cancel_req = start_http_request(
    port,
    "POST",
    "/mcp",
    sess_hdr,
    vim.json.encode({
      jsonrpc = "2.0",
      id = 103,
      method = "tools/call",
      params = {
        name = "openDiff",
        arguments = {
          old_file_path = diff_file,
          new_file_path = diff_file,
          new_file_contents = "return 'canceled'\n",
          tab_name = "Test Delete Cancel Diff",
        },
      },
    })
  )

  local opened_cancel = vim.wait(3000, function()
    return cancel_req.headers_received and diff._get_active_diffs()["Test Delete Cancel Diff"] ~= nil
  end, 15)
  assert_true(opened_cancel, "third openDiff active")

  local r_del = http_request(port, "DELETE", "/mcp", sess_hdr, "")
  assert_eq(r_del.status, 200, "DELETE /mcp ok")
  local cleaned = vim.wait(3000, function()
    return diff._get_active_diffs()["Test Delete Cancel Diff"] == nil
  end, 15)
  assert_true(cleaned, "DELETE /mcp closed pending diff owned by session")
end)

-- ============================================================================
-- 5. Real scripts/mcp_stdio_bridge.lua subprocess test (connected + offline)
-- ============================================================================
run_test("5. scripts/mcp_stdio_bridge.lua end-to-end connected + offline fallback", function()
  local ag = require("antigravity")
  local bridge_script = plugin_root .. "scripts/mcp_stdio_bridge.lua"

  -- Connected mode using ANTIGRAVITY_NVIM_LOCKFILE
  local stdout_chunks = {}
  local exited = false
  local exit_code = nil
  local job = vim.fn.jobstart({ "nvim", "--clean", "-l", bridge_script }, {
    env = {
      ANTIGRAVITY_NVIM_LOCKFILE = ag.state.lock_path,
    },
    on_stdout = function(_, data)
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          table.insert(stdout_chunks, line)
        end
      end
    end,
    on_exit = function(_, code)
      exit_code = code
      exited = true
    end,
  })
  assert_true(job > 0, "bridge jobstart succeeded")

  local msgs = {
    vim.json.encode({ jsonrpc = "2.0", id = 1, method = "initialize", params = { protocolVersion = "2025-03-26" } }),
    vim.json.encode({ jsonrpc = "2.0", method = "notifications/initialized" }),
    vim.json.encode({ jsonrpc = "2.0", id = 2, method = "tools/list" }),
    vim.json.encode({
      jsonrpc = "2.0",
      id = 3,
      method = "tools/call",
      params = { name = "getWorkspaceFolders", arguments = vim.empty_dict() },
    }),
  }
  vim.fn.chansend(job, table.concat(msgs, "\n") .. "\n")
  vim.fn.chanclose(job, "stdin")

  local done = vim.wait(5000, function()
    return exited
  end, 20)
  assert_true(done, "bridge process exited cleanly")
  assert_eq(exit_code, 0, "bridge exit code 0")

  local by_id = {}
  for _, line in ipairs(stdout_chunks) do
    local ok, dec = pcall(vim.json.decode, line)
    if ok and type(dec) == "table" and dec.id ~= nil then
      by_id[dec.id] = dec
    end
  end
  assert_true(by_id[1] ~= nil and by_id[1].result.serverInfo.name == "antigravity-neovim", "bridge initialize reply")
  assert_true(by_id[2] ~= nil and #by_id[2].result.tools == 10, "bridge tools/list returned 10 tools")
  assert_true(by_id[3] ~= nil and by_id[3].result.content[1].text:find("rootPath", 1, true) ~= nil, "bridge getWorkspaceFolders reply")

  -- Offline fallback mode (pointing at empty lock dir, no running server)
  local empty_dir = tmp_root .. "/empty_offline"
  vim.fn.mkdir(empty_dir, "p")
  local off_chunks = {}
  local off_exited = false
  local off_code = nil
  local off_job = vim.fn.jobstart({ "nvim", "--clean", "-l", bridge_script }, {
    env = {
      ANTIGRAVITY_NVIM_LOCKFILE = "",
      ANTIGRAVITY_NVIM_PORT = "",
      ANTIGRAVITY_NVIM_DIR = empty_dir,
    },
    on_stdout = function(_, data)
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          table.insert(off_chunks, line)
        end
      end
    end,
    on_exit = function(_, code)
      off_code = code
      off_exited = true
    end,
  })
  vim.fn.chansend(
    off_job,
    vim.json.encode({ jsonrpc = "2.0", id = 10, method = "initialize", params = {} })
      .. "\n"
      .. vim.json.encode({ jsonrpc = "2.0", id = 11, method = "tools/list" })
      .. "\n"
  )
  vim.fn.chanclose(off_job, "stdin")
  assert_true(vim.wait(5000, function()
    return off_exited
  end, 20), "offline bridge exited")
  assert_eq(off_code, 0, "offline bridge exit 0")
  local off_by_id = {}
  for _, line in ipairs(off_chunks) do
    local ok, dec = pcall(vim.json.decode, line)
    if ok and dec and dec.id then
      off_by_id[dec.id] = dec
    end
  end
  assert_true(off_by_id[10] ~= nil and off_by_id[10].result ~= nil, "offline initialize succeeded")
  assert_true(off_by_id[11] ~= nil and #off_by_id[11].result.tools == 0, "offline tools/list empty")
end)

-- ============================================================================
-- 6. Real scripts/agy_title.lua subprocess test
-- ============================================================================
run_test("6. scripts/agy_title.lua extracts conversation_title cleanly", function()
  local title_script = plugin_root .. "scripts/agy_title.lua"
  local out1 = vim.fn.system(
    { "nvim", "--clean", "-l", title_script },
    vim.json.encode({ conversation_title = "Refactor auth", agent_state = "working" })
  )
  assert_eq(vim.v.shell_error, 0, "agy_title exit 0")
  assert_eq(out1, "Refactor auth", "extracted conversation_title")

  local out2 = vim.fn.system({ "nvim", "--clean", "-l", title_script }, vim.json.encode({ agent_state = "idle" }))
  assert_eq(vim.v.shell_error, 0, "agy_title empty exit 0")
  assert_eq(out2, "", "empty stdout when no conversation_title")
end)

-- ============================================================================
-- 7. tabs.lua + native multi-session terminal lifecycle
-- ============================================================================
run_test("7. tabs.lua helpers, winbar rendering, and native multi-session lifecycle", function()
  local tabs = require("antigravity.terminal.tabs")
  local terminal = require("antigravity.terminal")

  assert_eq(tabs.default_session_name("--resume"), "resume", "--resume")
  assert_eq(tabs.default_session_name("--conversation abc"), "resume", "--conversation")
  assert_eq(tabs.default_session_name("-c"), "continue", "-c")
  assert_eq(tabs.default_session_name("--model gemini-4-neon-high"), "gemini-4-neon-high", "--model")
  assert_eq(tabs.default_session_name("--agent research"), "research", "--agent")
  assert_eq(tabs.default_session_name(nil), "Antigravity", "default name")

  assert_eq(tabs.parse_term_title("term:///tmp//123:agy"), nil, "ignore term://")
  assert_eq(tabs.parse_term_title("Antigravity"), nil, "ignore generic Antigravity")
  assert_eq(tabs.parse_term_title("agy"), nil, "ignore generic agy")
  assert_eq(tabs.parse_term_title("⠋ Refactor auth"), "Refactor auth", "strip Braille spinner")
  assert_eq(tabs.parse_term_title("✳ MySession"), "MySession", "strip symbol glyph")

  assert_true(type(_G.AntigravityTabs) == "table", "global click handlers registered")
  assert_true(type(_G.AntigravityTabs.click) == "function", "click handler")

  -- Configure native provider with lightweight long-lived process for testing multi-session tabs
  local ag = require("antigravity")
  ag.state.config.terminal_cmd = "sh -c 'cat'"
  terminal.setup({
    provider = "native",
    show_native_term_exit_tip = false,
    auto_insert = false,
    tabs = {
      enabled = true,
      show_winbar = true,
      show_when_single = true,
      keymaps = true,
      unlist_buffers = true,
    },
  }, "sh -c 'cat'", {})

  terminal.open()
  local s1 = terminal.list_sessions()
  assert_eq(#s1, 1, "1 session after open")
  assert_true(terminal.is_active_terminal_alive(), "session 1 alive")

  -- Check buffer-local keymaps H/L/[b/]b on session 1 buffer
  local map_H = vim.api.nvim_buf_call(s1[1].bufnr, function()
    return vim.fn.maparg("H", "n", false, true)
  end)
  assert_eq(map_H.buffer, 1, "buffer-local H keymap set")

  -- Open second session tab
  terminal.new_session({ name = "SecondTab" })
  local s2 = terminal.list_sessions()
  assert_eq(#s2, 2, "2 sessions after new_session")
  assert_eq(terminal.get_active_session().name, "SecondTab", "active session is SecondTab")

  -- Winbar renders both tabs + click handlers + new button
  local wb = tabs.render_winbar()
  assert_true(wb:find("AntigravityTabs.click", 1, true) ~= nil, "winbar contains click handler")
  assert_true(wb:find("SecondTab", 1, true) ~= nil, "winbar contains SecondTab")
  assert_true(wb:find("AntigravityTabs.new", 1, true) ~= nil, "winbar contains new button")

  -- Navigate tabs
  assert_true(terminal.prev_session({ preserve_mode = true }), "prev_session ok")
  assert_eq(terminal.get_active_session().index, 1, "switched to session 1")
  assert_true(terminal.next_session({ preserve_mode = true }), "next_session ok")
  assert_eq(terminal.get_active_session().index, 2, "switched to session 2")
  assert_true(terminal.select_session(1), "select_session(1) ok")
  assert_eq(terminal.get_active_session().index, 1, "selected session 1")

  -- Rename session and reset
  assert_true(terminal.rename_session("CustomTitle"), "rename_session ok")
  assert_eq(terminal.get_active_session().name, "CustomTitle", "custom name applied")
  assert_true(terminal.rename_session(""), "reset rename ok")
  assert_eq(terminal.get_active_session().name, "Antigravity", "reset back to default name")

  -- Send text single-line, multi-line, and bracketed paste
  assert_true(terminal.send_to_terminal("hello world"), "send_to_terminal single line")
  assert_true(terminal.send_to_terminal("line1\nline2", { submit = false }), "send_to_terminal multiline")
  assert_true(terminal.send_to_terminal("@foo.lua ", { submit = false, bracketed_paste = true }), "send_to_terminal bracketed")

  -- Close one session, then close all
  assert_true(terminal.close_session(2), "close_session(2) ok")
  assert_eq(#terminal.list_sessions(), 1, "1 session left")
  terminal.close_all()
  assert_eq(#terminal.list_sessions(), 0, "0 sessions after close_all")
end)

-- ============================================================================
-- 8. @ Mention formatting, PTY delivery, queuing, AntigravitySendComplete, :AntigravityAdd
-- ============================================================================
run_test("8. @ mention formatting, PTY delivery, queuing, SendComplete, and :AntigravityAdd", function()
  local ag = require("antigravity")
  local terminal = require("antigravity.terminal")

  -- Formatting tests
  assert_eq(
    ag._format_cli_mention("/work/proj/lua/foo.lua", nil, nil, "/work/proj"),
    "@lua/foo.lua ",
    "relative file mention"
  )
  assert_eq(
    ag._format_cli_mention("/work/proj/lua/foo.lua", 9, 9, "/work/proj"),
    "@lua/foo.lua#L10 ",
    "single line mention (0-indexed -> 1-indexed)"
  )
  assert_eq(
    ag._format_cli_mention("/work/proj/lua/foo.lua", 9, 19, "/work/proj"),
    "@lua/foo.lua#L10-20 ",
    "line range mention"
  )
  assert_eq(
    ag._format_cli_mention("/work/proj2/lua/foo.lua", nil, nil, "/work/proj"),
    "@/work/proj2/lua/foo.lua ",
    "strict boundary: /work/proj2 must not strip /work/proj"
  )
  assert_eq(
    ag._format_cli_mention("/work/proj/my notes.md", 0, 2, "/work/proj"),
    '@"my notes.md"#L1-3 ',
    "spaces quoted"
  )

  -- Capture AntigravitySendComplete event
  local events = {}
  local aug = vim.api.nvim_create_augroup("TestSendComplete", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "AntigravitySendComplete",
    callback = function(ev)
      table.insert(events, ev.data)
    end,
  })

  -- Real file with literal `$` in filename (must not be mangled by vim.fn.expand)
  local dollar_file = tmp_root .. "/$param_route.lua"
  local df = assert(io.open(dollar_file, "wb"))
  df:write("line1\nline2\nline3\n")
  df:close()

  -- Fast readiness for test
  ag.state.config.connection_wait_delay = 50
  ag.state.config.disable_broadcast_debouncing = false
  terminal.setup({
    provider = "native",
    show_native_term_exit_tip = false,
    auto_insert = false,
  }, "sh -c 'cat'", {})

  -- Send while terminal is NOT open yet -> queues, opens terminal, flushes after wait
  local ok_send, send_err = ag.send_at_mention(dollar_file, 0, 2, "TestQueue")
  assert_true(ok_send, "queued send ok: " .. tostring(send_err))
  assert_true(terminal.is_active_terminal_alive(), "terminal auto-launched")

  local flushed = vim.wait(2000, function()
    return #events >= 1
  end, 20)
  assert_true(flushed, "queued @ mention flushed and fired AntigravitySendComplete")
  assert_eq(events[1].file_path, dollar_file, "event file_path")
  assert_eq(events[1].start_line, 0, "event start_line")
  assert_eq(events[1].end_line, 2, "event end_line")
  assert_true(events[1].mention_text:find("#L1-3 ", 1, true) ~= nil, "event mention_text has #L1-3")

  -- :AntigravityAdd with literal `$` path while terminal is already ready
  vim.cmd("AntigravityAdd " .. dollar_file .. " 1 2")
  assert_true(vim.wait(1000, function()
    return #events >= 2
  end, 20), ":AntigravityAdd delivered immediately")
  assert_eq(events[2].file_path, dollar_file, ":AntigravityAdd preserved literal $ path")

  terminal.close_all()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- ============================================================================
-- 9. selection.lua terminal detection + integrations + visual_commands
-- ============================================================================
run_test("9. selection.is_antigravity_terminal_buffer accuracy & integrations/visual_commands", function()
  local selection = require("antigravity.selection")
  local integrations = require("antigravity.integrations")
  local visual_commands = require("antigravity.visual_commands")

  -- Positive case: filetype = "antigravity"
  local b_ft = vim.api.nvim_create_buf(false, true)
  vim.bo[b_ft].filetype = "antigravity"
  assert_true(selection.is_antigravity_terminal_buffer(b_ft), "filetype=antigravity recognized")
  vim.api.nvim_buf_delete(b_ft, { force = true })

  -- Positive case: term://...//123:agy --model foo
  local b_agy = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(b_agy, "term:///tmp//1234:/home/user/.local/bin/agy --model gemini-4-neon-high")
  assert_true(selection.is_antigravity_terminal_buffer(b_agy), "term://...agy recognized")
  vim.api.nvim_buf_delete(b_agy, { force = true })

  -- Negative case: unrelated path/command containing substring "agy" (e.g. strategy)
  local b_false = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(b_false, "term:///home/user/strategy//5678:bash")
  assert_false(selection.is_antigravity_terminal_buffer(b_false), "strategy/bash must NOT match agy")
  vim.api.nvim_buf_delete(b_false, { force = true })

  -- integrations unsupported filetype returns clean error
  local b_plain = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(b_plain)
  vim.bo[b_plain].filetype = "lua"
  local files, ierr = integrations.get_selected_files_from_tree()
  assert_eq(files, nil, "non-tree returns nil files")
  assert_true(type(ierr) == "string" and ierr:find("Not in a supported tree buffer", 1, true) ~= nil, "clean tree error")

  -- visual_commands wrapper routes normal mode to normal_handler
  local called = nil
  local wrapped = visual_commands.create_visual_command_wrapper(function()
    called = "normal"
  end, function()
    called = "visual"
  end)
  wrapped()
  assert_eq(called, "normal", "visual wrapper calls normal handler in normal mode")
end)

-- ============================================================================
-- 10. mcp_config.lua install / status / uninstall preserving unrelated servers
-- ============================================================================
run_test("10. mcp_config.lua install, status, uninstall preserving existing servers", function()
  local mcp_config = require("antigravity.mcp_config")
  local tmp_cfg = tmp_root .. "/mcp_config.json"

  -- Seed existing unrelated MCP server
  local f = assert(io.open(tmp_cfg, "wb"))
  f:write(vim.json.encode({
    mcpServers = {
      other_server = { command = "echo", args = { "hi" } },
    },
  }))
  f:close()

  local st0 = mcp_config.status({ config_path = tmp_cfg })
  assert_false(st0.registered, "not registered initially")

  local ok_in, msg_in = mcp_config.install({ config_path = tmp_cfg })
  assert_true(ok_in, "install ok: " .. tostring(msg_in))

  local st1 = mcp_config.status({ config_path = tmp_cfg })
  assert_true(st1.registered, "registered after install")
  assert_true(st1.matches_current, "bridge path matches current plugin")
  assert_eq(st1.entry.timeoutSeconds, -1, "timeoutSeconds = -1")
  assert_true(st1.entry.tools.openDiff.eager == true, "openDiff eager")

  -- Verify unrelated server preserved
  local rf = assert(io.open(tmp_cfg, "r"))
  local raw = vim.json.decode(rf:read("*a"))
  rf:close()
  assert_true(raw.mcpServers.other_server ~= nil, "other_server preserved after install")
  assert_true(raw.mcpServers.neovim ~= nil, "neovim added")

  local ok_un, msg_un = mcp_config.uninstall({ config_path = tmp_cfg })
  assert_true(ok_un, "uninstall ok: " .. tostring(msg_un))

  local st2 = mcp_config.status({ config_path = tmp_cfg })
  assert_false(st2.registered, "not registered after uninstall")

  local rf2 = assert(io.open(tmp_cfg, "r"))
  local raw2 = vim.json.decode(rf2:read("*a"))
  rf2:close()
  assert_true(raw2.mcpServers.other_server ~= nil, "other_server preserved after uninstall")
  assert_true(raw2.mcpServers.neovim == nil, "neovim removed")
end)

-- ============================================================================
-- 11. Shift+Enter (<S-CR>) terminal propagation without <C-j> (nav_j) collision
-- ============================================================================
run_test("11. Shift+Enter (<S-CR>) maps on sessions and propagates cleanly past <C-j> nav_j", function()
  local terminal = require("antigravity.terminal")
  local utils = require("antigravity.utils")

  -- 11a. Native provider installs buffer-local <S-CR> on every session tab
  terminal.setup({
    provider = "native",
    show_native_term_exit_tip = false,
    auto_insert = false,
  }, "sh -c 'cat'", {})

  terminal.open()
  terminal.new_session({ name = "Tab2" })
  local sessions = terminal.list_sessions()
  assert_eq(#sessions, 2, "2 sessions open for <S-CR> check")
  for _, s in ipairs(sessions) do
    local map_scr = vim.api.nvim_buf_call(s.bufnr, function()
      return vim.fn.maparg("<S-CR>", "t", false, true)
    end)
    assert_eq(map_scr.buffer, 1, "buffer-local <S-CR> terminal map set on session " .. s.index)
  end
  terminal.close_all()

  -- 11b. map_terminal_newline respects an existing buffer-local <S-CR> mapping
  local custom_buf = vim.api.nvim_create_buf(false, true)
  vim.keymap.set("t", "<S-CR>", "custom", { buffer = custom_buf, desc = "User custom" })
  utils.map_terminal_newline(custom_buf)
  local kept = vim.api.nvim_buf_call(custom_buf, function()
    return vim.fn.maparg("<S-CR>", "t", false, true)
  end)
  assert_eq(kept.desc, "User custom", "existing buffer-local <S-CR> preserved")
  vim.api.nvim_buf_delete(custom_buf, { force = true })

  -- 11c. End-to-end PTY test in a child Neovim event loop verifying both Kitty CSI u
  --      propagation and legacy/Windows LF fallback with Snacks-style <C-j> mapped.
  if vim.fn.executable("python3") == 1 then
    local result_file = tmp_root .. "/scr_pty_result.txt"
    local child_lua = tmp_root .. "/scr_pty_child.lua"
    local cf = assert(io.open(child_lua, "wb"))
    cf:write(string.format(
      [[
vim.opt.runtimepath:prepend(%q)
package.path = %q .. "lua/?.lua;" .. %q .. "lua/?/init.lua;" .. package.path
local utils = require("antigravity.utils")

local py = [=[
import sys, tty, termios, os, select
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
tty.setraw(fd)
sys.stdout.write("\x1b[>4;2m\x1b[>5u\x1b[?u")
sys.stdout.flush()
r, _, _ = select.select([fd], [], [], 0.2)
if r:
    os.read(fd, 1024)
sys.stdout.write("READY\n")
sys.stdout.flush()
while True:
    r, _, _ = select.select([fd], [], [], 3.0)
    if not r:
        break
    data = os.read(fd, 1024)
    if not data or b"Q" in data:
        break
    sys.stdout.write("GOT:" + data.hex() + "\n")
    sys.stdout.flush()
sys.stdout.write("\x1b[<u")
termios.tcsetattr(fd, termios.TCSADRAIN, old)
]=]

local ready = false
local got = ""
local nav_j_hits = 0
local global_scr_hits = 0
local buf = vim.api.nvim_get_current_buf()
local job = vim.fn.termopen({ "python3", "-c", py }, {
  on_stdout = function(_, data)
    for _, line in ipairs(data or {}) do
      if line:find("READY", 1, true) then
        ready = true
      end
      local hex = line:match("GOT:([0-9a-f]+)")
      if hex then
        got = got .. hex
      end
    end
  end,
})
vim.wait(2000, function()
  return ready
end, 10)

vim.keymap.set("t", "<S-CR>", function()
  global_scr_hits = global_scr_hits + 1
end)
vim.keymap.set("t", "<C-j>", function()
  nav_j_hits = nav_j_hits + 1
  return ""
end, { buffer = buf, expr = true })

-- Verify snacks provider's actual `antigravity_new_line` key callback end-to-end
local captured_snacks_opts = nil
package.loaded["snacks"] = {
  terminal = {
    open = function(_, opts)
      captured_snacks_opts = opts
      return nil
    end,
  },
}
local snacks_provider = require("antigravity.terminal.snacks")
snacks_provider.open("agy", {}, { split_side = "right", split_width_percentage = 0.3 })
local snacks_nl = captured_snacks_opts
  and captured_snacks_opts.win
  and captured_snacks_opts.win.keys
  and captured_snacks_opts.win.keys.antigravity_new_line
assert(snacks_nl and snacks_nl[1] == "<S-CR>" and type(snacks_nl[2]) == "function", "snacks antigravity_new_line missing")
vim.keymap.set(snacks_nl.mode or "t", snacks_nl[1], function()
  snacks_nl[2]({ buf = buf })
end, { buffer = buf })

local function to_hex(s)
  return (s:gsub(".", function(c)
    return string.format("%%02x", c:byte())
  end))
end

vim.schedule(function()
  vim.cmd("startinsert")
  vim.defer_fn(function()
    -- Kitty path (Unix Neovim >= 0.11)
    vim.api.nvim_input("ab<S-CR>cd")
    vim.defer_fn(function()
      local kitty_got = got
      local kitty_nav_j = nav_j_hits
      local kitty_global = global_scr_hits

      -- Fallback path (simulating Neovim < 0.11 / Windows ConPTY)
      got = ""
      nav_j_hits = 0
      global_scr_hits = 0
      utils._terminal_supports_kitty_keyboard = function()
        return false
      end
      vim.api.nvim_input("ef<S-CR>gh")
      vim.defer_fn(function()
        local out = vim.json.encode({
          kitty_supported = vim.fn.has("nvim-0.11") == 1 and vim.fn.has("win32") == 0,
          kitty_got = kitty_got,
          kitty_expected = to_hex("ab\27[13;2ucd"),
          kitty_nav_j = kitty_nav_j,
          kitty_global = kitty_global,
          fallback_got = got,
          fallback_expected = to_hex("ef\ngh"),
          fallback_nav_j = nav_j_hits,
          fallback_global = global_scr_hits,
        })
        local rf = assert(io.open(%q, "wb"))
        rf:write(out)
        rf:close()
        pcall(vim.fn.chansend, job, "Q")
        vim.defer_fn(function()
          vim.cmd("qa!")
        end, 80)
      end, 200)
    end, 200)
  end, 50)
end)
]],
      plugin_root,
      plugin_root,
      plugin_root,
      result_file
    ))
    cf:close()

    local done = false
    local code = nil
    local child = vim.fn.jobstart(
      { "nvim", "--clean", "--headless", "-u", "NONE", "-c", "luafile " .. child_lua },
      {
        on_exit = function(_, c)
          code = c
          done = true
        end,
      }
    )
    assert_true(child > 0, "spawned child nvim for <S-CR> PTY test")
    assert_true(
      vim.wait(6000, function()
        return done
      end, 20),
      "child nvim finished <S-CR> PTY test"
    )
    assert_eq(code, 0, "child nvim exited 0")

    local rf = assert(io.open(result_file, "r"))
    local res = vim.json.decode(rf:read("*a"))
    rf:close()

    if res.kitty_supported then
      assert_eq(res.kitty_got, res.kitty_expected, "Kitty mode forwards true Shift+Enter CSI 13;2 u in order")
    end
    assert_eq(res.kitty_nav_j, 0, "Kitty mode never triggers <C-j> nav_j")
    assert_eq(res.kitty_global, 0, "buffer-local <S-CR> overrides global <S-CR>")
    assert_eq(res.fallback_got, res.fallback_expected, "fallback mode sends LF (Ctrl+J) in order")
    assert_eq(res.fallback_nav_j, 0, "fallback mode never triggers <C-j> nav_j")
    assert_eq(res.fallback_global, 0, "fallback mode overrides global <S-CR>")
  end
end)

-- Cleanup server and temp dir
pcall(function()
  require("antigravity").stop()
end)
pcall(vim.fn.delete, tmp_root, "rf")

io.stdout:write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
io.stdout:flush()

if failed > 0 then
  os.exit(1)
end
os.exit(0)
