---Shared utility functions for antigravity.nvim
---@module 'antigravity.utils'

local M = {}

---Normalizes focus parameter to default to true
---@param focus boolean?
---@return boolean
function M.normalize_focus(focus)
  if focus == nil then
    return true
  else
    return focus
  end
end

---Maps Ctrl-Z in terminal mode on a buffer to `:suspend`.
---@param bufnr number
function M.map_terminal_suspend(bufnr)
  local existing = vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg("<C-z>", "t", false, true)
  end)
  if existing.buffer == 1 then
    return
  end
  vim.keymap.set("t", "<C-z>", "<Cmd>suspend<CR>", { buffer = bufnr, desc = "Suspend Neovim" })
end

---Returns whether this Neovim build's built-in `:terminal` natively negotiates the
---Kitty keyboard protocol (CSI u) with child PTYs.
---@return boolean
function M._terminal_supports_kitty_keyboard()
  return vim.fn ~= nil and vim.fn.has ~= nil and vim.fn.has("nvim-0.11") == 1 and vim.fn.has("win32") == 0
end

---Propagates Shift+Enter (`<S-CR>`) to an Antigravity CLI terminal buffer without
---letting terminal-mode mappings (such as Snacks/LazyVim's `<C-j>` window-navigation
---`nav_j`) intercept it.
---
---On Unix Neovim >= 0.11, `:terminal` natively negotiates the Kitty keyboard protocol
---(`CSI > 5 u` -> `CSI ? 5 u`) with `agy`, so inserting `<S-CR>` non-remappably at
---the front of the typeahead queue forwards true Shift+Enter (`CSI 13;2 u`) in exact
---keystroke order while remaining safe inside non-Kitty subprocesses (e.g. `$EDITOR`).
---On Neovim < 0.11 or Windows (ConPTY), where `:terminal` strips Shift into `\r`,
---writes `\n` (`Ctrl+J`, also bound to `prompt.insert_newline` in `agy`) directly to
---the PTY channel so `<C-j>` mappings cannot swallow it.
---@param bufnr number?
function M.send_terminal_newline(bufnr)
  if M._terminal_supports_kitty_keyboard() and vim.api and vim.api.nvim_replace_termcodes and vim.api.nvim_feedkeys then
    local shift_cr = vim.api.nvim_replace_termcodes("<S-CR>", true, false, true)
    vim.api.nvim_feedkeys(shift_cr, "int", false)
    return
  end

  bufnr = bufnr or (vim.api and vim.api.nvim_get_current_buf and vim.api.nvim_get_current_buf())
  local chan = nil
  if bufnr then
    chan = (vim.b and vim.b[bufnr] and vim.b[bufnr].terminal_job_id) or (vim.bo and vim.bo[bufnr] and vim.bo[bufnr].channel)
  end
  if chan and chan > 0 and vim.fn and vim.fn.chansend then
    pcall(vim.fn.chansend, chan, "\n")
  elseif vim.api and vim.api.nvim_feedkeys then
    vim.api.nvim_feedkeys("\n", "int", false)
  end
end

---Maps Shift+Enter (`<S-CR>`) in terminal mode on a buffer to propagate a newline
---to Antigravity CLI without colliding with `<C-j>` window-navigation keymaps.
---@param bufnr number
function M.map_terminal_newline(bufnr)
  if not (bufnr and vim.api and vim.api.nvim_buf_is_valid and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  local existing = vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg("<S-CR>", "t", false, true)
  end)
  if existing and existing.buffer == 1 then
    return
  end
  vim.keymap.set("t", "<S-CR>", function()
    M.send_terminal_newline(bufnr)
  end, { buffer = bufnr, desc = "New line" })
end

---@param fn fun()
local function ignoring_bufenter(fn)
  local saved = vim.o.eventignore
  local ignored = {}
  for entry in saved:gmatch("[^,]+") do
    if entry:lower() ~= "-bufenter" then
      table.insert(ignored, entry)
    end
  end
  table.insert(ignored, "BufEnter")
  vim.o.eventignore = table.concat(ignored, ",")
  local ok, err = pcall(fn)
  vim.o.eventignore = saved
  if not ok then
    error(err, 0)
  end
end

---@param buf number
---@return boolean
local function buf_hides(buf)
  local bufhidden = vim.bo[buf].bufhidden
  if bufhidden == "unload" or bufhidden == "wipe" or bufhidden == "delete" then
    return false
  end
  return bufhidden == "hide" or vim.o.hidden
end

---@return boolean
local function inside_autocmd()
  local errmsg = vim.v.errmsg
  local ok, abuf = pcall(vim.fn.expand, "<abuf>")
  vim.v.errmsg = errmsg
  return ok and abuf ~= ""
end

---@param events string[]
---@return string
local function eventignore_with(events)
  local dropped = {}
  for _, event in ipairs(events) do
    dropped["-" .. event:lower()] = true
  end
  local kept = {}
  for entry in vim.o.eventignore:gmatch("[^,]+") do
    if not dropped[entry:lower()] then
      table.insert(kept, entry)
    end
  end
  for _, event in ipairs(events) do
    table.insert(kept, event)
  end
  return table.concat(kept, ",")
end

---@param buf number
---@return boolean
local function can_abandon(buf)
  return vim.bo[buf].modified == false or buf_hides(buf) or #vim.fn.win_findbuf(buf) > 1
end

---@param win number
---@param buf number
---@return boolean
local function can_leave_first(win, buf)
  if vim.api.nvim_get_current_win() ~= win or inside_autocmd() or vim.fn.getcmdwintype() ~= "" then
    return false
  end
  local old = vim.api.nvim_win_get_buf(win)
  if old == buf then
    return false
  end
  local known, fixed = pcall(vim.api.nvim_get_option_value, "winfixbuf", { win = win })
  if known and fixed then
    return false
  end
  return can_abandon(old)
end

---@param win number
---@param buf number
---@param opts? { ignore_bufenter: boolean? }
---@return boolean placed
function M.win_set_buf_in_split(win, buf, opts)
  local ignore_bufenter = opts ~= nil and opts.ignore_bufenter == true
  if not can_leave_first(win, buf) then
    if ignore_bufenter then
      ignoring_bufenter(function()
        vim.api.nvim_win_set_buf(win, buf)
      end)
    else
      vim.api.nvim_win_set_buf(win, buf)
    end
    return true
  end

  local old = vim.api.nvim_win_get_buf(win)
  vim.cmd("doautocmd <nomodeline> BufLeave")
  if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local shown = vim.api.nvim_win_get_buf(win)
  local lost_by_swap = not buf_hides(shown)
    and #vim.fn.win_findbuf(shown) == 1
    and (shown ~= old or vim.bo[shown].modified)
  local bufhidden = lost_by_swap and vim.bo[shown].bufhidden or nil
  if vim.api.nvim_get_current_win() ~= win then
    vim.cmd(string.format("noautocmd call nvim_set_current_win(%d)", win))
  end
  local ignored = { "BufLeave", "OptionSet" }
  if ignore_bufenter then
    table.insert(ignored, "BufEnter")
  end
  if bufhidden ~= nil then
    vim.cmd(string.format("noautocmd call setbufvar(%d, '&bufhidden', 'hide')", shown))
  end
  local swapped, swap_error = pcall(
    vim.cmd,
    string.format("noautocmd lua vim.o.eventignore = %q; vim.cmd(%q)", eventignore_with(ignored), "buffer! " .. buf)
  )
  if bufhidden ~= nil and vim.api.nvim_buf_is_valid(shown) then
    vim.cmd(string.format("noautocmd call setbufvar(%d, '&bufhidden', %q)", shown, bufhidden))
  end
  if not swapped then
    error(swap_error, 0)
  end
  return true
end

local blocked_fn

function M._run_blocked_fn()
  blocked_fn()
end

---@param fn fun()
function M.without_autocmds(fn)
  local saved = blocked_fn
  blocked_fn = fn
  local ok, err = pcall(vim.cmd, 'noautocmd lua require("antigravity.utils")._run_blocked_fn()')
  blocked_fn = saved
  if not ok then
    error(err, 0)
  end
end

---@param tab number
function M.close_tabpage_without_entering(tab)
  pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(tab))
end

local held_for_windows = {}

local function windows_allowed()
  return pcall(vim.api.nvim_set_current_win, vim.api.nvim_get_current_win())
end

local function retry_held_for_windows()
  if not windows_allowed() then
    vim.defer_fn(retry_held_for_windows, 50)
    return
  end
  local due = held_for_windows
  held_for_windows = {}
  for _, fn in ipairs(due) do
    vim.schedule(function()
      M.when_windows_allowed(fn)
    end)
  end
end

---@param fn fun()
function M.when_windows_allowed(fn)
  assert(type(fn) == "function", "when_windows_allowed expects a function")
  if windows_allowed() then
    fn()
    return
  end
  table.insert(held_for_windows, fn)
  if #held_for_windows == 1 then
    vim.defer_fn(retry_held_for_windows, 50)
  end
end

---Split a command string into an argument vector using POSIX shell word rules.
---@param cmd string
---@return string[] argv
function M.shell_split(cmd)
  local argv = {}
  local current = nil
  local i = 1
  local n = #cmd
  while i <= n do
    local c = cmd:sub(i, i)
    if c == " " or c == "\t" then
      if current ~= nil then
        argv[#argv + 1] = current
        current = nil
      end
    elseif c == "'" then
      current = current or ""
      local close = cmd:find("'", i + 1, true)
      if close then
        current = current .. cmd:sub(i + 1, close - 1)
        i = close
      else
        current = current .. cmd:sub(i + 1)
        i = n
      end
    elseif c == '"' then
      current = current or ""
      i = i + 1
      while i <= n do
        local d = cmd:sub(i, i)
        if d == '"' then
          break
        elseif d == "\\" and i < n then
          local nextc = cmd:sub(i + 1, i + 1)
          if nextc == '"' or nextc == "\\" or nextc == "$" or nextc == "`" then
            current = current .. nextc
            i = i + 1
          else
            current = current .. d
          end
        else
          current = current .. d
        end
        i = i + 1
      end
    elseif c == "\\" and i < n then
      current = (current or "") .. cmd:sub(i + 1, i + 1)
      i = i + 1
    else
      current = (current or "") .. c
    end
    i = i + 1
  end
  if current ~= nil then
    argv[#argv + 1] = current
  end
  return argv
end

---Expand a leading `~` or `~/` in a single argument to the user's home directory.
---@param arg string
---@return string
function M.expand_tilde(arg)
  if arg:sub(1, 1) ~= "~" then
    return arg
  end
  local home = os.getenv("HOME")
  if not home or home == "" then
    return arg
  end
  if arg == "~" then
    return home
  elseif arg:sub(1, 2) == "~/" then
    return home .. arg:sub(2)
  end
  return arg
end

---Parse a command string into an argv list with leading tilde expansion.
---@param cmd string
---@return string[] argv
function M.parse_command(cmd)
  local argv = M.shell_split(cmd)
  for i = 1, #argv do
    argv[i] = M.expand_tilde(argv[i])
  end
  return argv
end

local SELECTION_TYPE = {
  v = "v",
  V = "V",
  ["\22"] = "\22",
  s = "v",
  S = "V",
  ["\19"] = "\22",
  vs = "v",
  Vs = "V",
  ["\22s"] = "\22",
}

---@param mode string|nil
---@return string|nil
function M.selection_type(mode)
  return SELECTION_TYPE[mode]
end

---@param text string
---@param i integer
---@return integer|nil length, integer? invalid_length
function M.utf8_sequence_length(text, i)
  local lead = text:byte(i)
  local length, low, high
  if lead < 0x80 then
    return 1
  elseif lead >= 0xC2 and lead <= 0xDF then
    length, low, high = 2, 0x80, 0xBF
  elseif lead == 0xE0 then
    length, low, high = 3, 0xA0, 0xBF
  elseif lead == 0xED then
    length, low, high = 3, 0x80, 0x9F
  elseif lead >= 0xE1 and lead <= 0xEF then
    length, low, high = 3, 0x80, 0xBF
  elseif lead == 0xF0 then
    length, low, high = 4, 0x90, 0xBF
  elseif lead >= 0xF1 and lead <= 0xF3 then
    length, low, high = 4, 0x80, 0xBF
  elseif lead == 0xF4 then
    length, low, high = 4, 0x80, 0x8F
  else
    return nil, 1
  end
  for offset = 1, length - 1 do
    local byte = text:byte(i + offset)
    if not byte or byte < low or byte > high then
      return nil, offset
    end
    low, high = 0x80, 0xBF
  end
  return length
end

---@param text string
---@return string
function M.valid_utf8(text)
  local parts = {}
  local valid_from, i = 1, 1
  while i <= #text do
    local length, invalid_length = M.utf8_sequence_length(text, i)
    if length then
      i = i + length
    else
      table.insert(parts, text:sub(valid_from, i - 1))
      table.insert(parts, "\239\191\189")
      i = i + invalid_length
      valid_from = i
    end
  end
  table.insert(parts, text:sub(valid_from))
  return table.concat(parts)
end

local jit_affected = jit ~= nil and (tonumber(tostring(jit.version):match("^LuaJIT 2%.1%.(%d+)$")) or 0) < 1695261248

local function restore_jit(was_on, ...)
  if was_on then
    jit.on()
  end
  return ...
end

---@param co thread
---@param ... any
---@return boolean success
---@return any ...
function M.resume_tool_coroutine(co, ...)
  local was_on = jit_affected and jit.status()
  if jit_affected then
    jit.off()
    jit.flush()
  end
  return restore_jit(was_on, coroutine.resume(co, ...))
end

---Resolve the root directory of the antigravity.nvim repository.
---@return string|nil root Path ending with a slash, or nil if unavailable
function M.plugin_root()
  local source = debug.getinfo(1, "S").source
  local root = source and source:match("^@(.-)lua[/\\]antigravity[/\\]utils%.lua$")
  if root and root ~= "" then
    return root
  end
  return nil
end

return M
