---@brief [[
--- Lock file management for Antigravity Neovim integration.
--- Handles creation and removal of mode-0600 lock files allowing
--- Antigravity CLI and the stdio MCP bridge to discover this Neovim instance.
---@brief ]]
---@module 'antigravity.lockfile'
local M = {}

local uv = vim.uv or vim.loop

---Path to the lock file directory
---@return string lock_dir
function M.get_lock_dir()
  local custom_dir = os.getenv("ANTIGRAVITY_NVIM_DIR")
  if custom_dir and custom_dir ~= "" then
    return vim.fn.expand(custom_dir .. "/ide")
  end
  return vim.fn.expand("~/.gemini/antigravity-nvim")
end

M.lock_dir = M.get_lock_dir()

---Read n random bytes from a cryptographically secure source.
---@param n number
---@return string
local function get_random_bytes(n)
  if uv and uv.random then
    local ok, bytes = pcall(uv.random, n)
    if ok and type(bytes) == "string" and #bytes == n then
      return bytes
    end
  end

  local file = io.open("/dev/urandom", "rb")
  if file then
    local bytes = file:read(n)
    file:close()
    if type(bytes) == "string" and #bytes == n then
      return bytes
    end
  end

  error("Failed to obtain " .. n .. " bytes of secure random data (no vim.loop.random or readable /dev/urandom)")
end

---Generate a cryptographically secure 32-char lowercase hex token (128 bits of entropy).
---@return string
local function generate_auth_token()
  local bytes = get_random_bytes(16)
  local token = bytes:gsub(".", function(c)
    return string.format("%02x", string.byte(c))
  end)

  if not token:match("^[0-9a-f]+$") then
    error("Generated invalid auth token format")
  end

  if #token < 16 then
    error("Generated auth token too short: " .. #token .. " (expected at least 16)")
  end

  return token
end

---Generate a new authentication token
---@return string
function M.generate_auth_token()
  return generate_auth_token()
end

---Create the lock file for a specified server port
---@param port number
---@param auth_token? string
---@return boolean success
---@return string result_or_error
---@return string? auth_token
function M.create(port, auth_token)
  if not port or type(port) ~= "number" then
    return false, "Invalid port number"
  end

  if port < 1 or port > 65535 then
    return false, "Port number out of valid range (1-65535): " .. tostring(port)
  end

  local ok, err = pcall(function()
    return vim.fn.mkdir(M.lock_dir, "p", tonumber("700", 8))
  end)

  if not ok then
    return false, "Failed to create lock directory: " .. (err or "unknown error")
  end

  pcall(uv.fs_chmod, M.lock_dir, tonumber("700", 8))

  local lock_path = M.lock_dir .. "/" .. port .. ".lock"
  local workspace_folders = M.get_workspace_folders()

  if not auth_token then
    local auth_success, auth_result = pcall(generate_auth_token)
    if not auth_success then
      return false, "Failed to generate authentication token: " .. (auth_result or "unknown error")
    end
    auth_token = auth_result
  else
    if type(auth_token) ~= "string" then
      return false, "Authentication token must be a string, got " .. type(auth_token)
    end
    if #auth_token < 10 then
      return false, "Authentication token too short (minimum 10 characters)"
    end
    if #auth_token > 500 then
      return false, "Authentication token too long (maximum 500 characters)"
    end
  end

  local lock_content = {
    pid = vim.fn.getpid(),
    port = port,
    workspaceFolders = workspace_folders,
    ideName = "Neovim",
    transport = "http",
    url = "http://127.0.0.1:" .. tostring(port) .. "/mcp",
    authToken = auth_token,
  }

  local json
  local ok_json, json_err = pcall(function()
    json = vim.json.encode(lock_content)
    return json
  end)

  if not ok_json or not json then
    return false, "Failed to encode lock file content: " .. (json_err or "unknown error")
  end

  local tmp_path = lock_path .. ".tmp." .. vim.fn.getpid() .. "." .. string.format("%d", uv.hrtime())

  local write_ok, write_err = pcall(function()
    local fd = uv.fs_open(tmp_path, "wx", tonumber("600", 8))
    if not fd then
      error("could not open temp file: " .. tmp_path)
    end

    local close_and_raise = function(message)
      pcall(uv.fs_close, fd)
      error(message)
    end

    local pos = 0
    while pos < #json do
      local ok_write, written = pcall(uv.fs_write, fd, json:sub(pos + 1), pos)
      if not ok_write then
        close_and_raise("could not write temp file: " .. tostring(written))
      end
      if type(written) ~= "number" or written <= 0 then
        close_and_raise("could not write temp file: short write at offset " .. pos .. "/" .. #json)
      end
      pos = pos + written
    end

    local ok_close, close_result = pcall(uv.fs_close, fd)
    if not ok_close or not close_result then
      error("could not close temp file: " .. tmp_path)
    end
  end)

  if not write_ok then
    pcall(uv.fs_unlink, tmp_path)
    return false, "Failed to write lock file: " .. (write_err or "unknown error")
  end

  local rename_ok, rename_err = os.rename(tmp_path, lock_path)
  if not rename_ok then
    pcall(uv.fs_unlink, tmp_path)
    return false, "Failed to write lock file: " .. (rename_err or "rename failed")
  end

  return true, lock_path, auth_token
end

---Remove the lock file for the given port
---@param port number
---@return boolean success
---@return string? error
function M.remove(port)
  if not port or type(port) ~= "number" then
    return false, "Invalid port number"
  end

  local lock_path = M.lock_dir .. "/" .. port .. ".lock"
  local stat = uv.fs_lstat(lock_path)
  if not stat or stat.type == "directory" then
    return false, "Lock file does not exist: " .. lock_path
  end

  local ok, removed, err = pcall(uv.fs_unlink, lock_path)
  if not ok then
    return false, "Failed to remove lock file: " .. tostring(removed or "unknown error")
  end
  if not removed then
    return false, "Failed to remove lock file: " .. tostring(err or "unknown error")
  end

  return true
end

---Read the authentication token from a lock file.
---@param port number
---@return boolean success
---@return string? auth_token
---@return string? error
function M.get_auth_token(port)
  if not port or type(port) ~= "number" then
    return false, nil, "Invalid port number"
  end

  local lock_path = M.lock_dir .. "/" .. port .. ".lock"
  local stat = uv.fs_stat(lock_path)
  if not stat or stat.type == "directory" then
    return false, nil, "Lock file does not exist: " .. lock_path
  end

  local file, open_error = io.open(lock_path, "r")
  if not file then
    return false, nil, "Lock file exists but cannot be read: " .. (open_error or lock_path)
  end

  local content = file:read("*all")
  file:close()

  if not content or content == "" then
    return false, nil, "Lock file is empty: " .. lock_path
  end

  local ok, lock_data = pcall(vim.json.decode, content)
  if not ok or type(lock_data) ~= "table" then
    return false, nil, "Failed to parse lock file JSON: " .. lock_path
  end

  local auth_token = lock_data.authToken
  if not auth_token or type(auth_token) ~= "string" then
    return false, nil, "No valid auth token found in lock file"
  end

  return true, auth_token, nil
end

local function get_lsp_clients()
  if vim.lsp then
    if vim.lsp.get_clients then
      return vim.lsp.get_clients()
    elseif vim.lsp.get_active_clients then
      return vim.lsp.get_active_clients()
    end
  end
  return {}
end

---Get workspace folders for the lock file and MCP tools
---@return string[] folders
function M.get_workspace_folders()
  local folders = {}
  table.insert(folders, vim.fn.getcwd())

  local clients = get_lsp_clients()
  for _, client in pairs(clients) do
    if client.config and client.config.workspace_folders then
      for _, ws in ipairs(client.config.workspace_folders) do
        local path = ws.uri
        if path and path:sub(1, 7) == "file://" then
          path = path:sub(8)
        end
        if path and path ~= "" then
          local exists = false
          for _, folder in ipairs(folders) do
            if folder == path then
              exists = true
              break
            end
          end
          if not exists then
            table.insert(folders, path)
          end
        end
      end
    end
  end

  return folders
end

return M
