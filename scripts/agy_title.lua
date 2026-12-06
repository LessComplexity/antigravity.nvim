#!/usr/bin/env -S nvim --clean -l
---Zero-dependency title hook script for Antigravity CLI (`agy`).
---Reads the Antigravity CLI JSON state payload from stdin and writes
---`conversation_title` to stdout so Neovim's `b:term_title` tracks `/rename`
---and automatic conversation titles.

local raw = io.read("*a")
if type(raw) ~= "string" or raw == "" then
  return
end

local ok, data = pcall(vim.json.decode, raw)
if not ok or type(data) ~= "table" then
  return
end

local title = data.conversation_title
if type(title) == "string" then
  title = title:gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if title ~= "" then
    io.write(title)
  end
end
