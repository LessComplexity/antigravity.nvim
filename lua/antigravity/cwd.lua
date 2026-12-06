--- Working directory resolution helpers for antigravity.nvim
---@module 'antigravity.cwd'

local M = {}

---@param path string
---@return boolean
local function is_directory(path)
  return vim.fn.isdirectory(path) == 1
end

---@param path string
---@return string
function M.expand_leading(path)
  local name, rest = path:match("^%$([%w_]+)(.*)$")
  if not name then
    name, rest = path:match("^%${([%w_]+)}(.*)$")
  end
  if not name and (path == "~" or path:sub(1, 2) == "~/") then
    name, rest = "HOME", path:sub(2)
  end
  if not name then
    return path
  end
  local value = (vim.env and vim.env[name]) or os.getenv(name)
  if (value == nil or value == "") and name == "HOME" and vim.loop and vim.loop.os_homedir then
    value = vim.loop.os_homedir()
  end
  if type(value) == "string" and value ~= "" then
    return value .. rest
  end
  return path
end

---@param dir string|nil
---@return string|nil
local function normalize_dir(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  dir = M.expand_leading(dir)
  if is_directory(dir) then
    return dir
  end
  return nil
end

---@param start_dir string|nil
---@return string|nil
function M.git_root(start_dir)
  start_dir = normalize_dir(start_dir)
  if not start_dir then
    return nil
  end

  local result
  if vim.fn.systemlist then
    local ok, output = pcall(vim.fn.systemlist, { "git", "-C", start_dir, "rev-parse", "--show-toplevel" })
    if ok then
      result = output
    else
      local cmd = "git -C " .. vim.fn.shellescape(start_dir) .. " rev-parse --show-toplevel"
      result = vim.fn.systemlist(cmd)
    end
  end

  if vim.v.shell_error == 0 and result and #result > 0 then
    local root = normalize_dir(result[1])
    if root then
      return root
    end
  end

  local dir = vim.fn.fnamemodify(vim.fn.simplify(vim.fn.fnamemodify(start_dir, ":p")), ":h")
  while true do
    if vim.fn.isdirectory(dir .. "/.git") == 1 then
      return dir
    end
    local parent = vim.fn.fnamemodify(dir, ":h")
    if parent == dir then
      return nil
    end
    dir = parent
  end
end

---@param term_cfg AntigravityTerminalConfig
---@param ctx AntigravityCwdContext
---@return string|nil
function M.resolve(term_cfg, ctx)
  if type(term_cfg) ~= "table" then
    return nil
  end

  local provider = term_cfg.cwd_provider
  local provider_type = type(provider)
  if provider_type == "function" then
    local ok, res = pcall(provider, ctx)
    if ok then
      local p = normalize_dir(res)
      if p then
        return p
      end
    end
  end

  local static_cwd = normalize_dir(term_cfg.cwd)
  if static_cwd then
    return static_cwd
  end

  if term_cfg.git_repo_cwd then
    local start_dir = ctx and (ctx.file_dir or ctx.cwd) or vim.fn.getcwd()
    local root = M.git_root(start_dir)
    if root then
      return root
    end
  end

  return nil
end

return M
