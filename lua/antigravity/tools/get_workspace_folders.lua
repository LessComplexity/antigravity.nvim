--- Tool implementation for getting workspace folders.

local schema = {
  description = "Get all workspace folders currently open in the IDE",
  inputSchema = {
    type = "object",
    additionalProperties = false,
    ["$schema"] = "http://json-schema.org/draft-07/schema#",
  },
}

---Handles the getWorkspaceFolders tool invocation.
---Retrieves workspace folders from CWD and active LSP clients.
---@return table response MCP-compliant response with workspace folders data
local function handler(_params)
  local cwd = vim.fn.getcwd()
  local lockfile_ok, lockfile = pcall(require, "antigravity.lockfile")
  local folder_paths = (lockfile_ok and lockfile and type(lockfile.get_workspace_folders) == "function")
      and lockfile.get_workspace_folders()
    or { cwd }

  local folders = {}
  for _, folder_path in ipairs(folder_paths) do
    table.insert(folders, {
      name = vim.fn.fnamemodify(folder_path, ":t"),
      uri = "file://" .. folder_path,
      path = folder_path,
    })
  end

  return {
    content = {
      {
        type = "text",
        text = vim.json.encode({
          success = true,
          folders = folders,
          rootPath = cwd,
        }),
      },
    },
  }
end

return {
  name = "getWorkspaceFolders",
  schema = schema,
  handler = handler,
}
