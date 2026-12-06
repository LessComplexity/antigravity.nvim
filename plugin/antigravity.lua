if vim.fn.has("nvim-0.8.0") ~= 1 then
  vim.api.nvim_err_writeln("Antigravity requires Neovim >= 0.8.0")
  return
end

if vim.g.loaded_antigravity then
  return
end
vim.g.loaded_antigravity = 1

--- Example: In your `init.lua`, you can set `vim.g.antigravity_auto_setup = { auto_start = true }`
--- to automatically start Antigravity when Neovim loads.
if vim.g.antigravity_auto_setup then
  vim.defer_fn(function()
    require("antigravity").setup(vim.g.antigravity_auto_setup)
  end, 0)
end

-- Commands are registered in lua/antigravity/init.lua's _create_commands function
-- when require("antigravity").setup() is called.
local main_module_ok, _ = pcall(require, "antigravity")
if not main_module_ok then
  vim.notify("Antigravity: Failed to load main module. Plugin may not function correctly.", vim.log.levels.ERROR)
end
