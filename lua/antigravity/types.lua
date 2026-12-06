---@meta
---@brief [[
--- Centralized type definitions for antigravity.nvim public API.
--- This module contains all user-facing types and configuration structures.
---@brief ]]
---@module 'antigravity.types'

-- Version information type
---@class AntigravityVersion
---@field major integer
---@field minor integer
---@field patch integer
---@field prerelease? string
---@field string fun(self: AntigravityVersion): string

-- Diff behavior configuration
---@class AntigravityDiffOptions
---@field layout AntigravityDiffLayout
---@field open_in_new_tab boolean Open diff in a new tab (false = use current tab)
---@field keep_terminal_focus boolean Keep focus in terminal after opening diff
---@field hide_terminal_in_new_tab boolean Hide Antigravity terminal in newly created diff tab
---@field on_new_file_reject AntigravityNewFileRejectBehavior Behavior when rejecting a new-file diff
---@field auto_resize_terminal boolean Let the plugin resize the Antigravity terminal across the diff lifecycle (default true); set false to own width via the AntigravityDiffOpened/Closed User autocmds

-- Model selection option
---@class AntigravityModelOption
---@field name string
---@field value string

-- Log level type alias
---@alias AntigravityLogLevel "trace"|"debug"|"info"|"warn"|"error"

-- Diff layout type alias
---@alias AntigravityDiffLayout "vertical"|"horizontal"|"unified"

-- Behavior when rejecting new-file diffs
---@alias AntigravityNewFileRejectBehavior "keep_empty"|"close_window"

-- Terminal split side positioning
---@alias AntigravitySplitSide "left"|"right"

-- In-tree terminal provider names
---@alias AntigravityTerminalProviderName "auto"|"snacks"|"native"|"external"|"none"

-- Terminal provider-specific options
---@class AntigravityTerminalProviderOptions
---@field external_terminal_cmd string|(fun(cmd: string, env: table): string)|table|nil Command for external terminal (string template with %s or function)

-- Working directory resolution context and provider
---@class AntigravityCwdContext
---@field file string|nil   -- absolute path of current buffer file (if any)
---@field file_dir string|nil -- directory of current buffer file (if any)
---@field cwd string        -- current Neovim working directory

---@alias AntigravityCwdProvider fun(ctx: AntigravityCwdContext): string|nil

-- @ mention queued for Antigravity CLI
---@class AntigravityMention
---@field file_path string The absolute file path to mention
---@field start_line number? Optional start line (0-indexed)
---@field end_line number? Optional end line (0-indexed)
---@field mention_text string Formatted CLI @ mention string
---@field context string? Logging/event context tag
---@field deadline number When the queue clears the mention with an error (vim.loop.now() time)

-- Payload delivered as `data` to a `User AntigravitySendComplete` autocmd.
---@class AntigravitySendCompleteData
---@field file_path string Absolute path Antigravity received (a directory ends in /)
---@field start_line number? Start line, 0-indexed, or nil
---@field end_line number? End line, 0-indexed, or nil
---@field mention_text string Formatted CLI mention string (e.g. "@lua/foo.lua#L10-20 ")
---@field context string? Internal logging tag (e.g. "AntigravitySend"); best-effort, may change

-- Terminal session tab bar configuration
---@class AntigravityTerminalTabsConfig
---@field enabled boolean Enable multi-session tabs
---@field show_winbar boolean Render session tab bar in the Antigravity window winbar
---@field show_when_single boolean Show the winbar even when only one session is open
---@field show_close_button boolean Show clickable close button on each tab
---@field show_new_button boolean Show clickable '+' new-session button
---@field show_index boolean Prefix tabs with 1-based index matching <leader>a1..9
---@field max_name_length number Maximum display width of a session tab name
---@field keymaps boolean Register Normal-mode buffer-local H/L and [b/]b tab navigation keys
---@field unlist_buffers boolean Create Antigravity session buffers with buflisted=false
---@field use_term_title boolean Sync tab name with Antigravity CLI terminal title (e.g. /rename)
---@field sync_cli_title boolean|"auto" Inject session-only --settings title hook for /rename & conversation_title sync ("auto" respects user settings.json title)
---@field route_mentions_to_active boolean Route @mentions to the active session tab

-- Snapshot describing one open Antigravity terminal session tab
---@class AntigravitySessionInfo
---@field index integer 1-based tab position
---@field id integer Stable monotonic session ID
---@field bufnr integer Neovim terminal buffer number
---@field name string Display name (custom or derived)
---@field active boolean Whether this session is currently active
---@field alive boolean Whether the underlying terminal job is still running
---@field created_at integer Unix timestamp when the session started
---@field cmd_args string|nil Original CLI arguments passed to Antigravity

-- Terminal provider interface
---@class AntigravityTerminalProvider
---@field setup fun(config: AntigravityTerminalConfig)
---@field open fun(cmd_string: string, env_table: table, config: AntigravityTerminalConfig, focus: boolean?)
---@field close fun()
---@field toggle fun(cmd_string: string, env_table: table, effective_config: AntigravityTerminalConfig)
---@field simple_toggle fun(cmd_string: string, env_table: table, effective_config: AntigravityTerminalConfig)
---@field focus_toggle fun(cmd_string: string, env_table: table, effective_config: AntigravityTerminalConfig)
---@field get_active_bufnr fun(): number?
---@field is_available fun(): boolean
---@field ensure_visible? function
---@field hide_float? fun(tab: number?): boolean
---@field new_session? fun(cmd_string: string, env_table: table, effective_config: AntigravityTerminalConfig, opts: table?): AntigravitySessionInfo?
---@field list_sessions? fun(): AntigravitySessionInfo[]
---@field get_all_bufnrs? fun(): number[]
---@field get_active_session? fun(): AntigravitySessionInfo?
---@field switch_session? fun(index: integer, effective_config: AntigravityTerminalConfig, opts: table?): boolean
---@field switch_session_by_id? fun(id: integer, effective_config: AntigravityTerminalConfig, opts: table?): boolean
---@field next_session? fun(effective_config: AntigravityTerminalConfig, opts: table?): boolean
---@field prev_session? fun(effective_config: AntigravityTerminalConfig, opts: table?): boolean
---@field close_session? fun(index: integer?): boolean
---@field close_session_by_id? fun(id: integer): boolean
---@field close_all? fun()
---@field rename_session? fun(index: integer?, new_name: string?): boolean
---@field get_active_started_at_ms? fun(): number?
---@field _get_terminal_for_test fun(): table?

-- Terminal configuration
---@class AntigravityTerminalConfig
---@field split_side AntigravitySplitSide
---@field split_width_percentage number
---@field diff_split_width_percentage number?
---@field provider AntigravityTerminalProviderName|AntigravityTerminalProvider
---@field show_native_term_exit_tip boolean
---@field terminal_cmd string?
---@field provider_opts AntigravityTerminalProviderOptions?
---@field auto_close boolean
---@field auto_insert boolean
---@field env table<string, string>
---@field snacks_win_opts table
---@field cwd string|nil
---@field git_repo_cwd boolean|nil
---@field cwd_provider? AntigravityCwdProvider
---@field fix_streamed_paste boolean|"auto"|nil
---@field tabs? AntigravityTerminalTabsConfig

-- Port range configuration
---@class AntigravityPortRange
---@field min integer
---@field max integer

-- Server status information
---@class AntigravityServerStatus
---@field running boolean
---@field port integer?
---@field client_count integer
---@field clients? table[]

-- Main configuration structure
---@class AntigravityConfig
---@field port_range AntigravityPortRange
---@field auto_start boolean
---@field terminal_cmd string|nil
---@field env table<string, string>
---@field log_level AntigravityLogLevel
---@field track_selection boolean
---@field focus_after_send boolean
---@field visual_demotion_delay_ms number
---@field connection_wait_delay number
---@field connection_timeout number
---@field queue_timeout number
---@field diff_opts AntigravityDiffOptions
---@field models AntigravityModelOption[]
---@field disable_broadcast_debouncing? boolean
---@field enable_broadcast_debouncing_in_tests? boolean
---@field terminal AntigravityTerminalConfig?

---@class (partial) PartialAntigravityConfig: AntigravityConfig

-- Server interface for main module
---@class AntigravityServerFacade
---@field start fun(config: AntigravityConfig, auth_token: string|nil): (success: boolean, port_or_error: number|string)
---@field stop fun(): (success: boolean, error_message: string?)
---@field broadcast fun(method: string, params: table?, on_written?: fun(written: integer)): boolean
---@field send_to_client_id fun(client_id: string, method: string, params: table?, on_written?: fun(written: integer)): boolean
---@field get_status fun(): AntigravityServerStatus

-- Main module state
---@class AntigravityState
---@field config AntigravityConfig
---@field server AntigravityServerFacade|nil
---@field port integer|nil
---@field auth_token string|nil
---@field lock_path string|nil
---@field initialized boolean
---@field mention_queue AntigravityMention[]
---@field recent_mentions table[]
---@field mention_timer uv.uv_timer_t?
---@field connection_timer uv.uv_timer_t?

return {}
