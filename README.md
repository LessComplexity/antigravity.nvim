# antigravity.nvim

**Full-featured Neovim IDE integration for [Google Antigravity CLI (`agy`)](https://antigravity.google/product/antigravity-cli)** — pure Lua, multi-session tabs, live `@` context mentions, Streamable HTTP MCP server with a zero-dependency stdio bridge, real-time selection tracking, and native Neovim diff review.

## Features

- **Multi-Session Tabs** — Run multiple `agy` CLI sessions inside one shared split or floating window with a clickable LazyVim/bufferline-style `winbar` (`1: Antigravity × │ 2: MySession ×   +`), Normal-mode `H`/`L`/`[b`/`]b` navigation, and automatic `/rename` & conversation title sync.
- **Flexible Terminal Providers** — Works with `snacks.nvim` (including cursor-safe floating windows), Neovim's built-in `:terminal`, external terminal emulators (`tmux`, `kitty`, `alacritty`, etc.), `none`, or a custom provider table. Survives plugin reloads via buffer adoption.
- **Context `@` Mentions & Explorer Integrations** — Send visual selections, line ranges, buffers, or file explorer selections (`nvim-tree`, `neo-tree`, `oil.nvim`, `mini.files`, `netrw`, `snacks.picker` / Snacks Explorer) cleanly to the active `agy` session via bracketed paste.
- **Real-Time IDE Tools via MCP** — Embedded pure-Lua **Streamable HTTP MCP** server (`127.0.0.1:<port>/mcp`) with 128-bit bearer authentication, mode-`0600` lockfiles, and a bundled zero-dependency stdio bridge (`nvim --clean -l`) exposing:
  - `openFile` — open files in Neovim with optional line/pattern selection
  - `openDiff` — native vertical, horizontal, or unified inline diffs that block until you accept (`:w` / `:AntigravityDiffAccept`) or deny (`:q` / `:AntigravityDiffDeny`)
  - `getCurrentSelection` & `getLatestSelection` — live cursor and visual selection tracking
  - `getOpenEditors`, `getDiagnostics`, `getWorkspaceFolders`, `checkDocumentDirty`, `saveDocument`, `closeAllDiffTabs`
- **Model Picker** — `:AntigravitySelectModel` picks from `agy` models and launches a new session tab with `--model <value>`.
- **Zero External Dependencies** — Built entirely with Neovim built-ins and `vim.uv`/`vim.loop` (optional `folke/snacks.nvim` for enhanced split/float terminals).

## Requirements

- Neovim >= 0.8.0 (0.10+ recommended for floating window `hide` and `TermRequest` live tab title redraws)
- [Antigravity CLI (`agy`)](https://antigravity.google/docs/install) installed and authenticated
- Optional: [folke/snacks.nvim](https://github.com/folke/snacks.nvim) for enhanced terminal windows

## Installation (`lazy.nvim`)

```lua
{
  "LessComplexity/antigravity.nvim",
  dependencies = { "folke/snacks.nvim" },
  opts = {
    terminal = {
      tabs = {
        enabled = true,
        show_winbar = true,
        show_when_single = true,
        show_close_button = true,
        show_new_button = true,
        show_index = true,
        max_name_length = 18,
        keymaps = true,
        unlist_buffers = true,
        use_term_title = true,
        sync_cli_title = "auto",
        route_mentions_to_active = true,
      },
    },
  },
  cmd = {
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
  },
  keys = {
    { "<leader>a", nil, desc = "AI/Antigravity" },
    { "<leader>ac", "<cmd>Antigravity<cr>", desc = "Toggle Antigravity" },
    { "<leader>af", "<cmd>AntigravityFocus<cr>", desc = "Focus Antigravity" },
    { "<leader>ar", "<cmd>Antigravity --resume<cr>", desc = "Resume Antigravity" },
    { "<leader>aC", "<cmd>Antigravity --continue<cr>", desc = "Continue Antigravity" },
    { "<leader>am", "<cmd>AntigravitySelectModel<cr>", desc = "Select Antigravity model" },
    { "<leader>ab", "<cmd>AntigravityAdd %<cr>", desc = "Add current buffer" },
    { "<leader>as", "<cmd>AntigravityNewSession<cr>", mode = "n", desc = "New Antigravity session" },
    { "<leader>as", "<cmd>AntigravitySend<cr>", mode = "v", desc = "Send to Antigravity" },
    {
      "<leader>as",
      "<cmd>AntigravityTreeAdd<cr>",
      desc = "Add file from explorer",
      ft = { "NvimTree", "neo-tree", "oil", "minifiles", "netrw", "snacks_picker_list" },
    },
    { "<leader>an", "<cmd>AntigravityNextSession<cr>", desc = "Next Antigravity session" },
    { "<leader>ap", "<cmd>AntigravityPrevSession<cr>", desc = "Prev Antigravity session" },
    { "<leader>al", "<cmd>AntigravityListSessions<cr>", desc = "List/pick Antigravity session" },
    { "<leader>aR", "<cmd>AntigravityRenameSession<cr>", desc = "Rename Antigravity session" },
    { "<leader>ax", "<cmd>AntigravityCloseSession<cr>", desc = "Close Antigravity session" },
    { "<leader>aX", "<cmd>AntigravityCloseAll<cr>", desc = "Close all Antigravity sessions" },
    { "<leader>a1", "<cmd>AntigravitySelectSession 1<cr>", desc = "Antigravity session 1" },
    { "<leader>a2", "<cmd>AntigravitySelectSession 2<cr>", desc = "Antigravity session 2" },
    { "<leader>a3", "<cmd>AntigravitySelectSession 3<cr>", desc = "Antigravity session 3" },
    { "<leader>a4", "<cmd>AntigravitySelectSession 4<cr>", desc = "Antigravity session 4" },
    { "<leader>a5", "<cmd>AntigravitySelectSession 5<cr>", desc = "Antigravity session 5" },
    { "<leader>a6", "<cmd>AntigravitySelectSession 6<cr>", desc = "Antigravity session 6" },
    { "<leader>a7", "<cmd>AntigravitySelectSession 7<cr>", desc = "Antigravity session 7" },
    { "<leader>a8", "<cmd>AntigravitySelectSession 8<cr>", desc = "Antigravity session 8" },
    { "<leader>a9", "<cmd>AntigravitySelectSession 9<cr>", desc = "Antigravity session 9" },
    -- Diff management
    { "<leader>aa", "<cmd>AntigravityDiffAccept<cr>", desc = "Accept diff" },
    { "<leader>ad", "<cmd>AntigravityDiffDeny<cr>", desc = "Deny diff" },
  },
}
```

## Enabling MCP IDE Tools in Antigravity CLI

To let `agy` inspect your live Neovim selections, open editors, LSP diagnostics, open files, and open native Neovim diffs (`openDiff`), run once inside Neovim:

```vim
:AntigravityMcpInstall
```

This registers the bundled zero-dependency stdio bridge (`scripts/mcp_stdio_bridge.lua`, executed via `nvim --clean -l`) as `"neovim"` in `~/.gemini/config/mcp_config.json` without creating any files in your project workspaces.

- When `agy` is launched inside Neovim, `antigravity.nvim` sets `ANTIGRAVITY_NVIM_PORT` and `ANTIGRAVITY_NVIM_LOCKFILE` in the terminal environment so each `agy` session connects to its exact parent Neovim instance — even with multiple Neovim instances open concurrently.
- When `agy` is launched from an external terminal, the bridge discovers the matching Neovim lockfile in `~/.gemini/antigravity-nvim/*.lock` by workspace folder and live PID.
- Run `:AntigravityMcpUninstall` to remove the entry, or `:checkhealth antigravity` to verify the full setup.

## Commands

| Command | Description |
| --- | --- |
| `:Antigravity [args]` | Toggle the Antigravity terminal window (passes optional CLI args to `agy`) |
| `:AntigravityFocus [args]` | Smart focus/toggle: focuses if unfocused, hides if focused |
| `:AntigravityOpen [args]` | Open the Antigravity terminal window |
| `:AntigravityClose` | Close the active Antigravity terminal |
| `:AntigravityCloseAll` | Stop all Antigravity sessions and close the window |
| `:AntigravityNewSession [args]` | Start a new `agy` session in a new tab inside the shared window |
| `:AntigravityNextSession` / `:AntigravityPrevSession` | Cycle session tabs |
| `:AntigravitySelectSession <n>` | Switch to 1-based session tab `n` |
| `:AntigravityListSessions` | Interactive `vim.ui.select` session picker |
| `:AntigravityRenameSession [name]` | Rename the active session tab (empty resets to automatic naming) |
| `:AntigravityCloseSession [n]` | Close a session tab (defaults to active session) |
| `:AntigravitySelectModel [args]` | Pick a model and launch `agy --model <value> [args]` |
| `:AntigravitySend` | Send current visual selection (or tree selection) as an `@` mention |
| `:AntigravitySendText[!] {text}` | Type text into the active Antigravity terminal and submit (`!` inserts without submitting) |
| `:AntigravityAdd <path> [start] [end]` | Add a file or directory (with optional 1-based line range) to Antigravity context |
| `:AntigravityTreeAdd` | Add selected file(s) from `nvim-tree`, `neo-tree`, `oil`, `mini.files`, `netrw`, or `snacks.picker` |
| `:AntigravityDiffAccept` | Accept the current proposed diff |
| `:AntigravityDiffDeny` | Reject the current proposed diff |
| `:AntigravityCloseAllDiffs` | Close pending, rejected, and flushed accepted diffs |
| `:AntigravityStart` / `:AntigravityStop` | Start or stop the Streamable HTTP MCP server |
| `:AntigravityStatus` | Show MCP server port, connected clients, and open sessions |
| `:AntigravityMcpInstall` / `:AntigravityMcpUninstall` | Register/unregister the Neovim MCP stdio bridge in `~/.gemini/config/mcp_config.json` |

## Multi-Session Tabs & Title Sync

- **Clickable tab bar**: Left-click a tab to switch, left-click `×` or middle-click a tab to close, click `+` to spawn a new session, click `‹` / `›` on overflow.
- **`/rename` & conversation title sync**: When `terminal.tabs.use_term_title = true` and `sync_cli_title = "auto"` (default), `antigravity.nvim` passes a session-only `--settings` file pointing to `scripts/agy_title.lua` (never modifying `~/.gemini/antigravity-cli/settings.json` and respecting any custom `title` you already configured). Running `/rename MySession` inside `agy` updates the tab label live.
- **Highlight groups**: `AntigravityTabActive`, `AntigravityTabInactive`, `AntigravityTabFill`, `AntigravityTabSeparator`, `AntigravityTabButton`, `AntigravityTabCloseActive`, `AntigravityTabCloseInactive`, `AntigravityTabExited`.

## Events

- `User AntigravitySendComplete` — fired after an `@` mention is dispatched (`args.data = { file_path, start_line, end_line, mention_text, context }`). Useful with `provider = "external"` or `"none"` to forward `args.data.mention_text` to an external multiplexer pane.
- `User AntigravityDiffOpened` / `User AntigravityDiffClosed` — fired when an MCP diff opens or closes (pair with `diff_opts.auto_resize_terminal = false` to own terminal sizing).

## Configuration Defaults

```lua
require("antigravity").setup({
  port_range = { min = 10000, max = 65535 },
  auto_start = true,
  terminal_cmd = nil, -- defaults to "agy"
  env = {},
  log_level = "info", -- "trace"|"debug"|"info"|"warn"|"error"
  track_selection = true,
  focus_after_send = false,
  visual_demotion_delay_ms = 50,
  connection_wait_delay = 1200,
  connection_timeout = 10000,
  diff_opts = {
    layout = "vertical", -- "vertical"|"horizontal"|"unified"
    open_in_new_tab = false,
    keep_terminal_focus = false,
    hide_terminal_in_new_tab = false,
    on_new_file_reject = "keep_empty", -- "keep_empty"|"close_window"
    auto_resize_terminal = true,
  },
  terminal = {
    split_side = "right", -- "left"|"right"
    split_width_percentage = 0.30,
    diff_split_width_percentage = nil,
    provider = "auto", -- "auto"|"snacks"|"native"|"external"|"none"|table
    auto_close = true,
    auto_insert = true,
    cwd = nil,
    git_repo_cwd = false,
    cwd_provider = nil,
    snacks_win_opts = {},
    fix_streamed_paste = "auto",
    tabs = {
      enabled = true,
      show_winbar = true,
      show_when_single = false,
      show_close_button = true,
      show_new_button = true,
      show_index = true,
      max_name_length = 18,
      keymaps = false,
      unlist_buffers = false,
      use_term_title = true,
      sync_cli_title = "auto", -- "auto"|true|false
      route_mentions_to_active = true,
    },
  },
})
```

## Running Tests

```bash
nvim --clean --headless -u NONE -l tests/run_tests.lua
```

## Acknowledgments

Inspired by and adapted from the MIT-licensed [claudecode.nvim](https://github.com/coder/claudecode.nvim) architecture and multi-session tabs design, re-engineered for Google Antigravity CLI (`agy`) and Streamable HTTP MCP.

## License

MIT — see [LICENSE](./LICENSE).
