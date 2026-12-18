---@meta

---@class NvibeConfig
---@field width_percent number Percentage of screen width for terminal panel (default: 20)
---@field cursor_agent_cmd string Command to run cursor-agent (default: "cursor-agent")
---@field coderabbit_cmd string Command to run coderabbit (default: "coderabbit")

---@class NvibeModule
---@field create_terminal_split fun(): nil Creates the terminal split layout
---@field rebalance_panels fun(): nil Restores left terminal panel widths
---@field setup fun(opts?: NvibeConfig): nil Initializes the plugin with optional configuration

-- Nvibe Plugin for Neovim
-- Opens a terminal pane on the left with cursor-agent and coderabbit
--
-- This plugin automatically creates a split terminal layout on Neovim startup,
-- with cursor-agent running in the top terminal and coderabbit in the bottom terminal.

local M = {}

---Immutable default configuration for the Nvibe plugin
---@type NvibeConfig
local DEFAULT_CONFIG = {
	width_percent = 20,
	cursor_agent_cmd = "cursor-agent",
	coderabbit_cmd = "coderabbit",
}

---Active runtime configuration
---@type NvibeConfig
local config = {
	width_percent = DEFAULT_CONFIG.width_percent,
	cursor_agent_cmd = DEFAULT_CONFIG.cursor_agent_cmd,
	coderabbit_cmd = DEFAULT_CONFIG.coderabbit_cmd,
}

---Cached NvChad term module
---@type table|nil
local nvchad_term = nil

---Main editor window ID (tracked after layout creation)
---@type number|nil
local main_editor_win = nil

---Cached editor-row height (used to constrain NvimTree, issues #4 #5)
---@type number|nil
local editor_height_cache = nil

local function is_finite_positive_number(v)
	return type(v) == "number" and v == v and v > 0 and v < math.huge
end

local function is_valid_width_percent(v)
	return is_finite_positive_number(v) and v < 100
end

local function is_valid_cmd(v)
	return type(v) == "string" and not v:match("^%s*$") and not v:match("%c")
end

local function is_command_executable(cmd)
	if not is_valid_cmd(cmd) then
		return false
	end
	if vim.fn.executable(cmd) == 1 then
		return true
	end
	local bin = cmd:match("^%s*(%S+)")
	return bin ~= nil and vim.fn.executable(bin) == 1
end

local function safe_close_window(win_id)
	if not win_id or not vim.api.nvim_win_is_valid(win_id) then
		return
	end
	if #vim.api.nvim_list_wins() <= 1 then
		return
	end
	pcall(vim.api.nvim_win_close, win_id, true)
end

local function is_floating_window(win_id)
	local ok, win_cfg = pcall(vim.api.nvim_win_get_config, win_id)
	return ok and type(win_cfg) == "table" and win_cfg.relative ~= nil and win_cfg.relative ~= ""
end

---Calculates the terminal panel width based on environment or current window
---@return number The calculated width in columns (always >= 1)
local function get_terminal_width()
	local cols_raw = os.getenv("COLS")
	local cols_num = tonumber(cols_raw)
	if is_finite_positive_number(cols_num) then
		return math.max(1, math.floor(cols_num * (config.width_percent / 100)))
	end

	local fallback = tonumber(vim.o.columns)
	if not is_finite_positive_number(fallback) then
		fallback = 80
	end
	return math.max(1, math.floor(fallback * (config.width_percent / 100)))
end

local function get_bottom_height()
	local lines = tonumber(vim.o.lines)
	if not is_finite_positive_number(lines) then
		lines = 24
	end
	return math.max(1, math.floor(lines * 0.2))
end

local function get_bottom_right_width()
	local cols = tonumber(vim.o.columns)
	if not is_finite_positive_number(cols) then
		cols = 80
	end
	return math.max(1, math.floor(cols * 0.33))
end

---Creates the terminal split layout with cursor-agent and coderabbit
---
---This function:
---1. Creates a vertical split to the left of the current window
---2. Resizes the left panel to the calculated width
---3. Creates cursor-agent terminal in the top half
---4. Creates coderabbit terminal in the bottom half
---5. Creates bottom panel terminals (lazygit + shells)
---6. Closes temporary placeholder buffers safely without touching the main editor
---7. Returns focus to the main editor window
---
---@return nil
function M.create_terminal_split()
	-- Check if NvChad term module is available
	if not nvchad_term then
		vim.notify(
			"Nvibe Error: nvchad.term module not available!\n\n"
				.. "Nvibe requires NvChad to function properly.\n"
				.. "Please install NvChad: https://github.com/NvChad/NvChad",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Missing Dependency" }
		)
		return
	end

	-- Validate that required commands are executable
	if not is_command_executable(config.cursor_agent_cmd) then
		vim.notify(
			"Nvibe Error: cursor-agent command not found!\n\n"
				.. "Command: "
				.. tostring(config.cursor_agent_cmd)
				.. "\n"
				.. "Please install cursor-agent or update the cursor_agent_cmd configuration.",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Command Not Found" }
		)
		return
	end

	if not is_command_executable(config.coderabbit_cmd) then
		vim.notify(
			"Nvibe Error: coderabbit command not found!\n\n"
				.. "Command: "
				.. tostring(config.coderabbit_cmd)
				.. "\n"
				.. "Please install coderabbit or update the coderabbit_cmd configuration.",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Command Not Found" }
		)
		return
	end

	local editor_win = vim.api.nvim_get_current_win()
	main_editor_win = editor_win

	local width = get_terminal_width()
	local bottom_height = get_bottom_height()
	local bottom_right_width = get_bottom_right_width()

	-- Create vertical split to the left and track its placeholder window ID
	vim.cmd("leftabove vnew")
	local left_placeholder_win = vim.api.nvim_get_current_win()

	-- Set the width
	vim.cmd("vertical resize " .. width)

	-- Create cursor-agent terminal in top-left using NvChad method
	local success, err = pcall(function()
		nvchad_term.new({
			pos = "sp",
			cmd = config.cursor_agent_cmd,
			size = 0.5, -- 50% of the left panel
		})
	end)

	if not success then
		vim.notify(
			"Nvibe Error: Failed to create cursor-agent terminal\n\n"
				.. "Command: "
				.. config.cursor_agent_cmd
				.. "\n"
				.. "Error: "
				.. tostring(err),
			vim.log.levels.ERROR,
			{ title = "Nvibe - Terminal Creation Failed" }
		)
	end

	-- Create coderabbit terminal in bottom-left using NvChad method
	local success2, err2 = pcall(function()
		nvchad_term.new({
			pos = "sp",
			cmd = config.coderabbit_cmd,
			size = 0.5, -- 50% of the left panel
		})
	end)

	if not success2 then
		vim.notify(
			"Nvibe Error: Failed to create coderabbit terminal\n\n"
				.. "Command: "
				.. config.coderabbit_cmd
				.. "\n"
				.. "Error: "
				.. tostring(err2),
			vim.log.levels.ERROR,
			{ title = "Nvibe - Terminal Creation Failed" }
		)
	end

	-- Safely close only the left placeholder window (never closing editor/unrelated splits)
	if left_placeholder_win ~= editor_win then
		safe_close_window(left_placeholder_win)
	end

	-- Switch back to main editor window
	if vim.api.nvim_win_is_valid(editor_win) then
		pcall(vim.api.nvim_set_current_win, editor_win)
	else
		vim.cmd("wincmd l")
	end

	-- Create bottom-left placeholder split
	vim.cmd("belowright split")
	local bottom_left_placeholder = vim.api.nvim_get_current_win()
	vim.cmd("resize " .. bottom_height)

	-- Create bottom-right placeholder split (lazygit)
	vim.cmd("belowright vnew")
	local bottom_right_placeholder = vim.api.nvim_get_current_win()
	vim.cmd("vertical resize " .. bottom_right_width)

	local success3, err3 = pcall(function()
		nvchad_term.new({
			pos = "sp",
			cmd = "lazygit",
			size = 0.2,
		})
	end)

	if not success3 then
		vim.notify(
			"Nvibe Error: Failed to create lazygit terminal\n\n" .. "Command: lazygit\n" .. "Error: " .. tostring(err3),
			vim.log.levels.ERROR,
			{ title = "Nvibe - Terminal Creation Failed" }
		)
	end

	if bottom_right_placeholder ~= editor_win then
		safe_close_window(bottom_right_placeholder)
	end

	if vim.api.nvim_win_is_valid(bottom_left_placeholder) then
		pcall(vim.api.nvim_set_current_win, bottom_left_placeholder)
	end
	vim.cmd("resize " .. bottom_height)

	-- Create bottom-middle placeholder split (shell #1)
	vim.cmd("belowright vnew")
	local bottom_mid_placeholder = vim.api.nvim_get_current_win()

	local success4, err4 = pcall(function()
		nvchad_term.new({
			pos = "sp",
			cmd = vim.o.shell,
			size = 0.2,
		})
	end)

	if not success4 then
		vim.notify(
			"Nvibe Error: Failed to create shell terminal\n\n"
				.. "Shell: "
				.. tostring(vim.o.shell)
				.. "\n"
				.. "Error: "
				.. tostring(err4),
			vim.log.levels.ERROR,
			{ title = "Nvibe - Terminal Creation Failed" }
		)
	end

	if bottom_mid_placeholder ~= editor_win then
		safe_close_window(bottom_mid_placeholder)
	end

	if vim.api.nvim_win_is_valid(bottom_left_placeholder) then
		pcall(vim.api.nvim_set_current_win, bottom_left_placeholder)
	end
	vim.cmd("resize " .. bottom_height)

	-- Create bottom-left shell terminal (shell #2)
	local success5, err5 = pcall(function()
		nvchad_term.new({
			pos = "sp",
			cmd = vim.o.shell,
			size = 0.2,
		})
	end)

	if not success5 then
		vim.notify(
			"Nvibe Error: Failed to create shell terminal\n\n"
				.. "Shell: "
				.. tostring(vim.o.shell)
				.. "\n"
				.. "Error: "
				.. tostring(err5),
			vim.log.levels.ERROR,
			{ title = "Nvibe - Terminal Creation Failed" }
		)
	end

	if bottom_left_placeholder ~= editor_win then
		safe_close_window(bottom_left_placeholder)
	end

	vim.cmd("resize " .. bottom_height)

	-- Return focus to main editor window
	if vim.api.nvim_win_is_valid(editor_win) then
		pcall(vim.api.nvim_set_current_win, editor_win)
	else
		vim.cmd("wincmd k")
	end

	vim.cmd("stopinsert")
end

---Restores nvibe terminal panel widths after external plugins (e.g. NvimTree) disrupt layout
---@return nil
function M.rebalance_panels()
	local width = get_terminal_width()
	-- Resize the left terminal panel (cursor-agent / coderabbit windows)
	-- We do this by finding non-floating windows whose buftype is "terminal" on the left column
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_is_valid(win) and not is_floating_window(win) then
			local pos = vim.api.nvim_win_get_position(win)
			local buf = vim.api.nvim_win_get_buf(win)
			local bt = vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype or ""
			-- Left-column terminal windows (col 0) belong to nvibe's side panel
			if pos[2] == 0 and bt == "terminal" then
				pcall(vim.api.nvim_win_set_width, win, width)
			end
		end
	end
end

---Initializes the Nvibe plugin with optional configuration
---
---This function sets up the plugin by:
---1. Validating user-provided options against immutable defaults
---2. Checking for required dependencies (NvChad)
---3. Creating idempotent augroup autocmds for VimEnter and NvimTree
---
---@param opts NvibeConfig|nil Optional configuration table
---@return nil
function M.setup(opts)
	if opts ~= nil and type(opts) ~= "table" then
		vim.notify(
			"Nvibe Setup Error: setup() expects an options table or nil",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Invalid Configuration" }
		)
		return
	end

	local merged = vim.tbl_deep_extend("force", {}, DEFAULT_CONFIG, opts or {})

	if not is_valid_width_percent(merged.width_percent) then
		vim.notify(
			"Nvibe Setup Error: width_percent must be a finite number strictly between 0 and 100",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Invalid Configuration" }
		)
		return
	end

	if not is_valid_cmd(merged.cursor_agent_cmd) then
		vim.notify(
			"Nvibe Setup Error: cursor_agent_cmd must be a non-empty string without control characters",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Invalid Configuration" }
		)
		return
	end

	if not is_valid_cmd(merged.coderabbit_cmd) then
		vim.notify(
			"Nvibe Setup Error: coderabbit_cmd must be a non-empty string without control characters",
			vim.log.levels.ERROR,
			{ title = "Nvibe - Invalid Configuration" }
		)
		return
	end

	-- Check for NvChad dependency and store the module
	local success, term_module = pcall(require, "nvchad.term")
	if not success then
		vim.notify(
			"Nvibe Setup Error: nvchad.term module not found!\n\n"
				.. "Nvibe requires NvChad to function properly.\n"
				.. "Please install NvChad: https://github.com/NvChad/NvChad\n\n"
				.. "Error: "
				.. tostring(term_module),
			vim.log.levels.ERROR,
			{ title = "Nvibe - Missing Dependency" }
		)
		return
	end

	-- Store validated runtime state
	nvchad_term = term_module
	config = merged

	-- Idempotent startup augroup
	local startup_group = vim.api.nvim_create_augroup("NvibeStartup", { clear = true })
	vim.api.nvim_create_autocmd("VimEnter", {
		pattern = "*",
		group = startup_group,
		callback = function()
			-- Only run if we're not in a terminal buffer already
			if vim.bo.buftype ~= "terminal" then
				M.create_terminal_split()
				-- Capture editor window + height after layout is built (for NvimTree fix)
				vim.defer_fn(function()
					local cur = vim.api.nvim_get_current_win()
					if vim.api.nvim_win_is_valid(cur) then
						main_editor_win = cur
						local ok_h, h = pcall(vim.api.nvim_win_get_height, cur)
						if ok_h and is_finite_positive_number(h) then
							editor_height_cache = h
						end
					end
				end, 300)
			end
		end,
	})

	-- NvimTree integration: prevent full-height takeover and layout breakage
	-- Fixes issues #4 (window rebalancing breaks layout) and #5 (full height)
	local nvimtree_group = vim.api.nvim_create_augroup("NvibeNvimTree", { clear = true })

	-- When NvimTree opens: constrain its height to the editor row only
	vim.api.nvim_create_autocmd("FileType", {
		pattern = "NvimTree",
		group = nvimtree_group,
		callback = function()
			local tree_win = vim.api.nvim_get_current_win()
			vim.defer_fn(function()
				if editor_height_cache and vim.api.nvim_win_is_valid(tree_win) then
					pcall(vim.api.nvim_win_set_height, tree_win, editor_height_cache)
				end
				M.rebalance_panels()
			end, 50)
		end,
	})

	-- When NvimTree closes: restore nvibe panel widths
	vim.api.nvim_create_autocmd({ "BufWinLeave", "BufUnload" }, {
		group = nvimtree_group,
		callback = function(ev)
			local buf = (type(ev) == "table" and ev.buf) or vim.api.nvim_get_current_buf()
			if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "NvimTree" then
				vim.defer_fn(M.rebalance_panels, 50)
			end
		end,
	})
end

return M
