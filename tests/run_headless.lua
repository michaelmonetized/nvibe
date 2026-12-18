-- Offline, hermetic headless Neovim test suite for Nvibe.
-- Run with: nvim --headless -u NONE -n --clean -i NONE -l tests/run_headless.lua

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
	if actual ~= expected then
		error(
			string.format(
				"%s (expected %s, got %s)",
				msg or "assertion failed",
				tostring(expected),
				tostring(actual)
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

local function assert_contains(haystack, needle, msg)
	if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
		error(
			string.format(
				"%s (expected %q to contain %q)",
				msg or "substring assertion failed",
				tostring(haystack),
				tostring(needle)
			),
			2
		)
	end
end

local function run_test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed = passed + 1
		print("PASS: " .. name)
	else
		failed = failed + 1
		io.stderr:write("FAIL: " .. name .. "\n  " .. tostring(err) .. "\n")
	end
end

-- Build a clean, hermetic mock Neovim environment per test.
local function with_mock_env(opts, fn)
	opts = opts or {}
	local orig_vim = _G.vim
	local orig_getenv = os.getenv
	local orig_term = package.loaded["nvchad.term"]
	local orig_nvibe = package.loaded["nvibe"]

	local state = {
		notifications = {},
		cmds = {},
		term_calls = {},
		autocmds = {},
		augroups = {},
		deferred = {},
		current_win = 1000,
		next_win = 1001,
		wins = {
			[1000] = { valid = true, pos = { 0, 20 }, buf = 1, width = 100, height = 30, floating = false },
		},
		bufs = {
			[1] = { valid = true, buftype = opts.buftype or "", filetype = opts.filetype or "lua" },
		},
		closed_wins = {},
		set_widths = {},
		set_heights = {},
		env_cols = opts.cols,
		executables = opts.executables or {
			["cursor-agent"] = 1,
			["coderabbit"] = 1,
		},
	}

	local mock_bo = setmetatable({}, {
		__index = function(_, key)
			if type(key) == "number" then
				return state.bufs[key] or { buftype = "", filetype = "" }
			end
			local cur_buf = state.wins[state.current_win] and state.wins[state.current_win].buf or 1
			return (state.bufs[cur_buf] or {})[key]
		end,
	})

	local mock_vim = setmetatable({
		o = {
			columns = opts.columns or 120,
			lines = opts.lines or 40,
			shell = opts.shell or "/bin/bash",
		},
		bo = mock_bo,
		log = { levels = { ERROR = 4, WARN = 3, INFO = 2 } },
		tbl_deep_extend = orig_vim.tbl_deep_extend,
		notify = function(msg, level, nopts)
			table.insert(state.notifications, { msg = msg, level = level, opts = nopts })
		end,
		fn = {
			executable = function(cmd)
				return state.executables[cmd] or 0
			end,
		},
		cmd = function(c)
			table.insert(state.cmds, c)
			if c == "leftabove vnew" or c == "belowright split" or c == "belowright vnew" then
				local w = state.next_win
				state.next_win = state.next_win + 1
				state.wins[w] = { valid = true, pos = { 0, 0 }, buf = 1, width = 40, height = 10, floating = false }
				state.current_win = w
			end
		end,
		defer_fn = function(cb, delay)
			table.insert(state.deferred, { cb = cb, delay = delay })
		end,
		api = setmetatable({
			nvim_create_augroup = function(name, gopts)
				state.augroups[name] = (state.augroups[name] or 0) + 1
				return { name = name, opts = gopts }
			end,
			nvim_create_autocmd = function(events, aopts)
				table.insert(state.autocmds, { events = events, opts = aopts })
			end,
			nvim_get_current_win = function()
				return state.current_win
			end,
			nvim_set_current_win = function(w)
				if not (state.wins[w] and state.wins[w].valid) then
					error("invalid window: " .. tostring(w))
				end
				state.current_win = w
			end,
			nvim_get_current_buf = function()
				return state.wins[state.current_win].buf
			end,
			nvim_list_wins = function()
				local out = {}
				for id, w in pairs(state.wins) do
					if w.valid then
						table.insert(out, id)
					end
				end
				table.sort(out)
				return out
			end,
			nvim_win_is_valid = function(w)
				return state.wins[w] ~= nil and state.wins[w].valid
			end,
			nvim_win_close = function(w, _force)
				if state.wins[w] then
					state.wins[w].valid = false
					table.insert(state.closed_wins, w)
				end
			end,
			nvim_win_get_position = function(w)
				return state.wins[w].pos
			end,
			nvim_win_get_buf = function(w)
				return state.wins[w].buf
			end,
			nvim_win_get_height = function(w)
				return state.wins[w].height
			end,
			nvim_win_set_width = function(w, width)
				state.wins[w].width = width
				state.set_widths[w] = width
			end,
			nvim_win_set_height = function(w, height)
				state.wins[w].height = height
				state.set_heights[w] = height
			end,
			nvim_win_get_config = function(w)
				return { relative = state.wins[w].floating and "editor" or "" }
			end,
			nvim_buf_is_valid = function(b)
				return state.bufs[b] ~= nil and state.bufs[b].valid
			end,
		}, { __index = orig_vim.api }),
	}, { __index = orig_vim })

	local mock_term = {
		new = function(t_opts)
			table.insert(state.term_calls, t_opts)
			if opts.term_fail_on and opts.term_fail_on(#state.term_calls, t_opts) then
				error("simulated terminal error #" .. tostring(#state.term_calls))
			end
		end,
	}

	_G.vim = mock_vim
	os.getenv = function(name)
		if name == "COLS" then
			return state.env_cols
		end
		return orig_getenv(name)
	end

	package.loaded["nvibe"] = nil
	if opts.missing_nvchad then
		package.loaded["nvchad.term"] = nil
		package.preload["nvchad.term"] = function()
			error("module 'nvchad.term' not found")
		end
	else
		package.preload["nvchad.term"] = nil
		package.loaded["nvchad.term"] = mock_term
	end

	local ok, err = pcall(function()
		local nvibe = require("nvibe")
		fn(nvibe, state)
	end)

	-- Always restore globals
	_G.vim = orig_vim
	os.getenv = orig_getenv
	package.preload["nvchad.term"] = nil
	package.loaded["nvchad.term"] = orig_term
	package.loaded["nvibe"] = orig_nvibe

	if not ok then
		error(err, 0)
	end
end

run_test("setup fails cleanly when nvchad.term is missing", function()
	with_mock_env({ missing_nvchad = true }, function(nvibe, state)
		nvibe.setup()
		assert_eq(#state.notifications, 1, "expected one error notification")
		assert_contains(state.notifications[1].msg, "nvchad.term module not found")
		assert_eq(#state.autocmds, 0, "no autocmds should be registered when nvchad is missing")
	end)
end)

run_test("setup validates options strictly and preserves immutable defaults", function()
	with_mock_env({}, function(nvibe, state)
		local bad_opts = {
			"not-a-table",
			{ width_percent = 0 },
			{ width_percent = -10 },
			{ width_percent = 100 },
			{ width_percent = 0 / 0 },
			{ width_percent = math.huge },
			{ width_percent = "20" },
			{ cursor_agent_cmd = "" },
			{ cursor_agent_cmd = "   " },
			{ cursor_agent_cmd = "bad\ncmd" },
			{ coderabbit_cmd = "\t" },
		}
		for _, bad in ipairs(bad_opts) do
			nvibe.setup(bad)
		end
		assert_eq(#state.notifications, #bad_opts, "each invalid config must notify error")
		assert_eq(#state.autocmds, 0, "invalid setup must not register autocmds")

		-- Valid custom setup followed by default setup must reset to default width_percent=20
		nvibe.setup({ width_percent = 40 })
		nvibe.create_terminal_split()
		-- columns=120 * 0.40 = 48
		assert_eq(state.cmds[2], "vertical resize 48", "custom width_percent=40 expected")

		state.cmds = {}
		nvibe.setup()
		nvibe.create_terminal_split()
		-- columns=120 * 0.20 = 24 (proves DEFAULT_CONFIG was not mutated!)
		assert_eq(state.cmds[2], "vertical resize 24", "default width_percent=20 must be restored")
		assert_eq(state.augroups["NvibeStartup"], 2, "startup augroup recreated idempotently")
		assert_eq(state.augroups["NvibeNvimTree"], 2, "nvimtree augroup recreated idempotently")
	end)
end)

run_test("COLS env var edge cases never crash and clamp >= 1", function()
	for _, bad_cols in ipairs({ "", "not-a-number", "0", "-50", "inf", "nan" }) do
		with_mock_env({ cols = bad_cols, columns = 100 }, function(nvibe, state)
			nvibe.setup()
			nvibe.create_terminal_split()
			-- Falls back to vim.o.columns (100 * 0.20 = 20)
			assert_eq(state.cmds[2], "vertical resize 20", "bad COLS=" .. tostring(bad_cols) .. " should fallback")
		end)
	end

	with_mock_env({ cols = "160", columns = 120 }, function(nvibe, state)
		nvibe.setup()
		nvibe.create_terminal_split()
		assert_eq(state.cmds[2], "vertical resize 32", "COLS=160 * 0.20 = 32")
	end)

	with_mock_env({ cols = "2", columns = 2, lines = 2 }, function(nvibe, state)
		nvibe.setup()
		nvibe.create_terminal_split()
		assert_eq(state.cmds[2], "vertical resize 1", "tiny terminal clamps width to >= 1")
	end)
end)

run_test("create_terminal_split checks nvchad_term and command executability", function()
	with_mock_env({}, function(nvibe, state)
		-- Before setup(), nvchad_term is nil
		nvibe.create_terminal_split()
		assert_eq(#state.notifications, 1)
		assert_contains(state.notifications[1].msg, "nvchad.term module not available")
	end)

	with_mock_env({ executables = { ["coderabbit"] = 1 } }, function(nvibe, state)
		nvibe.setup()
		nvibe.create_terminal_split()
		assert_eq(#state.notifications, 1)
		assert_contains(state.notifications[1].msg, "cursor-agent command not found")
	end)

	with_mock_env({ executables = { ["cursor-agent"] = 1 } }, function(nvibe, state)
		nvibe.setup()
		nvibe.create_terminal_split()
		assert_eq(#state.notifications, 1)
		assert_contains(state.notifications[1].msg, "coderabbit command not found")
	end)

	-- Command string with flags resolves executable by first token
	with_mock_env({ executables = { ["cursor-agent"] = 1, ["coderabbit"] = 1 } }, function(nvibe, state)
		nvibe.setup({ cursor_agent_cmd = "cursor-agent --workspace ." })
		nvibe.create_terminal_split()
		assert_eq(#state.notifications, 0)
		assert_eq(state.term_calls[1].cmd, "cursor-agent --workspace .")
	end)
end)

run_test("create_terminal_split happy path opens 5 terminals and keeps main editor valid", function()
	with_mock_env({ columns = 120, lines = 40 }, function(nvibe, state)
		nvibe.setup()
		nvibe.create_terminal_split()
		assert_eq(#state.notifications, 0, "no errors on happy path")
		assert_eq(#state.term_calls, 5, "expected 5 nvchad_term.new calls")
		assert_eq(state.term_calls[1].cmd, "cursor-agent")
		assert_eq(state.term_calls[2].cmd, "coderabbit")
		assert_eq(state.term_calls[3].cmd, "lazygit")
		assert_eq(state.term_calls[4].cmd, "/bin/bash")
		assert_eq(state.term_calls[5].cmd, "/bin/bash")
		assert_true(state.wins[1000].valid, "main editor window must stay open")
		assert_eq(state.current_win, 1000, "focus must return to main editor window")
		assert_eq(state.cmds[#state.cmds], "stopinsert", "must finish with stopinsert")
	end)
end)

run_test("create_terminal_split error path never closes main editor window", function()
	with_mock_env({
		term_fail_on = function()
			return true
		end,
	}, function(nvibe, state)
		nvibe.setup()
		nvibe.create_terminal_split()
		assert_eq(#state.notifications, 5, "all 5 failed terminal spawns should notify")
		assert_true(state.wins[1000].valid, "main editor window must NEVER be closed on terminal error")
		assert_eq(state.current_win, 1000, "focus stays on main editor window")
	end)
end)

run_test("rebalance_panels resizes only non-floating left-column terminals", function()
	with_mock_env({ cols = "200" }, function(nvibe, state)
		nvibe.setup({ width_percent = 25 })
		-- buf 2 is terminal, buf 3 is normal
		state.bufs[2] = { valid = true, buftype = "terminal", filetype = "" }
		state.bufs[3] = { valid = true, buftype = "", filetype = "lua" }

		state.wins[2001] = { valid = true, pos = { 0, 0 }, buf = 2, width = 10, height = 20, floating = false }
		state.wins[2002] = { valid = true, pos = { 0, 0 }, buf = 2, width = 10, height = 20, floating = true }
		state.wins[2003] = { valid = true, pos = { 0, 30 }, buf = 2, width = 10, height = 20, floating = false }
		state.wins[2004] = { valid = true, pos = { 0, 0 }, buf = 3, width = 10, height = 20, floating = false }

		nvibe.rebalance_panels()
		assert_eq(state.set_widths[2001], 50, "left-col non-floating terminal resized to 25% of 200")
		assert_eq(state.set_widths[2002], nil, "floating terminal window must not be resized")
		assert_eq(state.set_widths[2003], nil, "non-left-column terminal must not be resized")
		assert_eq(state.set_widths[2004], nil, "non-terminal window must not be resized")
	end)
end)

run_test("VimEnter and NvimTree autocmd callbacks execute deferred logic safely", function()
	with_mock_env({ cols = "100" }, function(nvibe, state)
		nvibe.setup()
		assert_eq(#state.autocmds, 3, "expected VimEnter, FileType NvimTree, and BufWinLeave/BufUnload")

		-- Terminal buffer skips VimEnter layout
		state.bufs[1].buftype = "terminal"
		state.autocmds[1].opts.callback()
		assert_eq(#state.term_calls, 0, "VimEnter must skip when already in terminal buffer")

		-- Normal buffer runs layout + schedules height cache defer_fn
		state.bufs[1].buftype = ""
		state.wins[1000].height = 28
		state.autocmds[1].opts.callback()
		assert_eq(#state.term_calls, 5, "VimEnter builds layout for normal buffer")
		assert_eq(#state.deferred, 1, "VimEnter schedules editor height capture")
		state.deferred[1].cb()

		-- FileType NvimTree captures tree_win BEFORE defer_fn and constrains its height
		state.bufs[2] = { valid = true, buftype = "terminal", filetype = "" }
		state.bufs[4] = { valid = true, buftype = "nofile", filetype = "NvimTree" }
		state.wins[3001] = { valid = true, pos = { 0, 0 }, buf = 2, width = 12, height = 20, floating = false }
		state.wins[3002] = { valid = true, pos = { 0, 20 }, buf = 4, width = 30, height = 40, floating = false }
		state.current_win = 3002
		state.autocmds[2].opts.callback()
		-- Switch focus away BEFORE deferred callback fires to verify tree_win was captured eagerly!
		state.current_win = 1000
		state.deferred[#state.deferred].cb()
		assert_eq(state.set_heights[3002], 28, "NvimTree window height constrained to cached editor height")
		assert_eq(state.set_widths[3001], 20, "left terminal rebalanced after NvimTree open")

		-- BufUnload inspects ev.buf even when current buffer is not NvimTree
		state.set_widths = {}
		state.current_win = 1000
		state.autocmds[3].opts.callback({ buf = 4 })
		state.deferred[#state.deferred].cb()
		assert_eq(state.set_widths[3001], 20, "left terminal rebalanced after NvimTree close via ev.buf")
	end)
end)

run_test("tests/test_nvibe.lua compiles cleanly under Neovim LuaJIT", function()
	local chunk, err = loadfile("tests/test_nvibe.lua")
	assert_true(chunk ~= nil, "loadfile(tests/test_nvibe.lua) failed: " .. tostring(err))
end)

print(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
	os.exit(1)
end
