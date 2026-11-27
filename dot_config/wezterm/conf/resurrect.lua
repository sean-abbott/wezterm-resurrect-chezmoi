-- Terminal session persistence across a reboot: periodic checkpoints plus
-- restore-on-cold-start, built on the plain capture/save/restore library at
-- https://github.com/TheCookieLab/resurrect.wezterm (not the convenience
-- `setup()` wrappers some forks ship -- those pull in undisclosed extra
-- dependencies and probe hooks we don't want). Call this from your own
-- wezterm.lua:
--
--   package.path = package.path .. ";" .. wezterm.config_dir .. "/?.lua"
--   require("conf.resurrect")(config)
--
-- before `return config`.

local wezterm = require("wezterm")
local resurrect = wezterm.plugin.require("https://github.com/TheCookieLab/resurrect.wezterm")

local state_dir = wezterm.home_dir .. "/.local/state/wezterm-resurrect"
local history_sweep_script = wezterm.home_dir .. "/.local/bin/wezterm-resurrect-history-sweep"
local keep_snapshot_script = wezterm.home_dir .. "/.local/bin/wezterm-resurrect-keep-snapshot"
local SAVE_INTERVAL_SECONDS = 120
local CWD_SAVE_USER_VAR = "WEZTERM_RESURRECT_SAVE"
local HISTORY_ID_USER_VAR = "WEZTERM_RESURRECT_HISTORY_ID"
local CWD_USER_VAR = "WEZTERM_RESURRECT_CWD"
local TITLE_USER_VAR = "WEZTERM_RESURRECT_TITLE"
-- Any user var with this prefix is carried through capture/restore as an
-- environment variable of the respawned shell, for integrations that want to
-- hand a small value (an id, a label) to the next session. Control characters
-- are stripped and the length capped; consumers must still validate the value.
local EXTRA_VAR_PREFIX = "WEZTERM_RESURRECT_X_"
local EXTRA_VAR_MAX_LEN = 512
-- A program in the pane, including a shell reached over ssh, sets the tab's
-- explicit title by emitting this user var (base64 value, empty clears it).
-- An explicit tab title is not replaced by title sequences from the shell.
local TAB_TITLE_USER_VAR = "WEZTERM_TAB_TITLE"
local TAB_TITLE_MAX_LEN = 200
-- The foreground ssh command of a pane is captured so the restored shell can
-- offer it. Only arguments made of plain characters are kept, so the saved
-- line can be typed at either fish or bash prompts without any quoting. The
-- variable has no WEZTERM_RESURRECT_X_ prefix, so a program in the pane
-- cannot set it by emitting a user var.
local SSH_CMD_VAR = "WEZTERM_RESURRECT_SSH_CMD"
local SSH_ARG_PATTERN = "^[%w@%._:/=,+%%-]+$"
-- One-line text shown in a restored pane in place of the library's generic
-- "a full-screen program was running here" message, for panes that were in
-- alt-screen mode (the library saves no scrollback for those).
local NOTICE_VAR = EXTRA_VAR_PREFIX .. "NOTICE"

-- A spawn with no explicit args runs the default shell, and wezterm ignores
-- set_environment_variables on that path, so restored panes would never get
-- their history id, title or extra vars. Spawning the login shell by name
-- keeps the variables; `-l` gives the same login shell the default spawn does.
local login_shell_args
local function default_login_shell_args()
	if login_shell_args then
		return login_shell_args
	end
	local shell
	local ok, success, stdout = pcall(wezterm.run_child_process, { "sh", "-c", 'getent passwd "$(id -u)" | cut -d: -f7' })
	if ok and success and stdout then
		shell = stdout:gsub("%s+$", "")
	end
	if not shell or shell == "" then
		shell = os.getenv("SHELL") or "/bin/sh"
	end
	login_shell_args = { shell, "-l" }
	return login_shell_args
end

local function is_local_dir(path)
	local f = path and io.open(path .. "/.", "r")
	if f then
		f:close()
		return true
	end
	return false
end

local function foreground_ssh_command(pane)
	local ok, info = pcall(function()
		return pane:get_foreground_process_info()
	end)
	if not ok or type(info) ~= "table" or type(info.argv) ~= "table" then
		return nil
	end
	local exe = info.argv[1]
	if type(exe) ~= "string" or exe:match("([^/]+)$") ~= "ssh" then
		return nil
	end
	local parts = { "ssh" }
	for i = 2, #info.argv do
		local arg = info.argv[i]
		if type(arg) ~= "string" or not arg:match(SSH_ARG_PATTERN) then
			return nil
		end
		parts[#parts + 1] = arg
	end
	if #parts < 2 then
		return nil
	end
	return table.concat(parts, " ")
end

-- Carries each pane's isolated-history id (stamped by
-- conf.d/wezterm-resurrect-history.fish as a wezterm user var) through the
-- capture/restore round trip, so a restored pane's shell inherits the same
-- id and reconnects to the same history file instead of starting a new one.
-- The same round trip carries the shell-reported cwd and the pane title:
-- the library's own cwd comes back empty for alt-screen foreground apps,
-- and an app-set title (OSC 0/2) is only visible through pane:get_title().
local function on_pane_capture(pane, leaf)
	local user_vars = pane:get_user_vars()
	if user_vars and user_vars[HISTORY_ID_USER_VAR] then
		leaf.history_id = user_vars[HISTORY_ID_USER_VAR]
	end
	if user_vars and user_vars[CWD_USER_VAR] and user_vars[CWD_USER_VAR] ~= "" then
		leaf.saved_cwd = user_vars[CWD_USER_VAR]
	end
	local title = user_vars and user_vars[TITLE_USER_VAR]
	if not title or title == "" then
		title = pane:get_title()
	end
	if title and title ~= "" then
		leaf.saved_title = title
	end
	leaf.saved_ssh = foreground_ssh_command(pane)
	for name, value in pairs(user_vars or {}) do
		if name:sub(1, #EXTRA_VAR_PREFIX) == EXTRA_VAR_PREFIX and type(value) == "string" then
			local clean = (value:gsub("%c", "")):sub(1, EXTRA_VAR_MAX_LEN)
			if clean ~= "" then
				leaf.saved_extra = leaf.saved_extra or {}
				leaf.saved_extra[name] = clean
			end
		end
	end
end

local function on_pane_restore(leaf)
	local notice = leaf.saved_extra and leaf.saved_extra[NOTICE_VAR]
	if notice and leaf.pane and not leaf.restore_notice then
		leaf.pane:inject_output("[" .. resurrect.tab_state.sanitize_notice(notice) .. "]\r\n")
		return
	end
	return resurrect.tab_state.default_on_pane_restore(leaf)
end

local function spawn_pane(leaf, opts)
	local cmd, notice = resurrect.pane_tree.default_spawn_pane(leaf, opts)
	if leaf.history_id then
		cmd.set_environment_variables = cmd.set_environment_variables or {}
		cmd.set_environment_variables[HISTORY_ID_USER_VAR] = leaf.history_id
	end
	if leaf.saved_title then
		cmd.set_environment_variables = cmd.set_environment_variables or {}
		cmd.set_environment_variables[TITLE_USER_VAR] = leaf.saved_title
	end
	if type(leaf.saved_ssh) == "string" and leaf.saved_ssh ~= "" then
		cmd.set_environment_variables = cmd.set_environment_variables or {}
		cmd.set_environment_variables[SSH_CMD_VAR] = leaf.saved_ssh
	end
	for name, value in pairs(leaf.saved_extra or {}) do
		cmd.set_environment_variables = cmd.set_environment_variables or {}
		cmd.set_environment_variables[name] = value
	end
	if cmd.set_environment_variables and not cmd.args and not cmd.domain then
		cmd.args = { table.unpack(default_login_shell_args()) }
	end
	if leaf.saved_cwd and is_local_dir(leaf.saved_cwd) then
		cmd.cwd = leaf.saved_cwd
	end
	return cmd, notice
end

return function(config)
	local manager = resurrect.state_manager

	os.execute('mkdir -p -m 700 "' .. state_dir .. '"')
	local ok, change_dir_err = manager.change_state_save_dir(state_dir)
	if not ok then
		wezterm.log_error("resurrect: could not set state dir: " .. tostring(change_dir_err))
	end
	manager.set_max_nlines(3500)

	local function sweep_history(keep_ids)
		local cmd = { history_sweep_script }
		if keep_ids and #keep_ids > 0 then
			table.insert(cmd, "--keep")
			table.insert(cmd, table.concat(keep_ids, ","))
		end
		wezterm.background_child_process(cmd)
	end

	local function collect_history_ids(node, out)
		if type(node) ~= "table" then
			return out
		end
		if type(node.history_id) == "string" and node.history_id:match("^%w+$") then
			out[#out + 1] = node.history_id
		end
		for _, child in pairs(node) do
			if type(child) == "table" then
				collect_history_ids(child, out)
			end
		end
		return out
	end

	local function checkpoint()
		local snapshot, capture_err = resurrect.session_state.capture({ on_pane_capture = on_pane_capture })
		if not snapshot then
			wezterm.log_error("resurrect: capture failed: " .. tostring(capture_err))
			return
		end
		local path, warn_or_err = manager.save_session(snapshot)
		if not path then
			wezterm.log_error("resurrect: save failed: " .. tostring(warn_or_err))
		elseif warn_or_err then
			wezterm.log_warn("resurrect: save warning: " .. tostring(warn_or_err))
		end
	end

	-- conf.d/wezterm-resurrect.fish emits this user var on every `cd`, for
	-- finer-grained saves than the periodic timer alone. Harmless if that
	-- hook isn't installed, or you're not on fish -- this just never fires.
	wezterm.on("user-var-changed", function(_window, pane, name, value)
		if name == CWD_SAVE_USER_VAR then
			checkpoint()
		elseif name == TAB_TITLE_USER_VAR and type(value) == "string" then
			local tab = pane:tab()
			if tab then
				tab:set_title((value:gsub("%c", "")):sub(1, TAB_TITLE_MAX_LEN))
			end
		end
	end)

	wezterm.on("gui-startup", function(_cmd)
		-- Copy the snapshot we are about to restore from before anything can
		-- write a newer one; the library keeps only its latest three.
		wezterm.run_child_process({ keep_snapshot_script })

		local state, warn_or_err = manager.load_session()
		local restoring_ids = state and collect_history_ids(state, {}) or {}
		if state then
			local _, restore_err = resurrect.session_state.restore(state, { spawn_pane = spawn_pane, on_pane_restore = on_pane_restore })
			if restore_err then
				wezterm.log_warn("resurrect: restore warning: " .. tostring(restore_err))
			end
		elseif warn_or_err then
			wezterm.log_warn("resurrect: load warning: " .. tostring(warn_or_err))
		end

		-- Every per-pane history lock from before this boot is necessarily
		-- orphaned (its pid can't still be running) -- sweep once up front
		-- rather than waiting for the first periodic tick. Panes being
		-- restored right now are kept: their shells have not claimed their
		-- ids yet, and the sweep would otherwise merge away their history.
		sweep_history(restoring_ids)

		-- The library has no shutdown/SIGTERM hook, so a hard reboot never
		-- catches a clean final save -- this bounds how stale the restored
		-- layout can be afterward. Started once here, not at top level,
		-- because gui-startup only fires on a true cold start, never on a
		-- config reload (which would otherwise stack duplicate timers).
		local function tick()
			checkpoint()
			sweep_history()
			wezterm.time.call_after(SAVE_INTERVAL_SECONDS, tick)
		end
		wezterm.time.call_after(SAVE_INTERVAL_SECONDS, tick)
	end)

	config.keys = config.keys or {}
	table.insert(config.keys, {
		key = "S",
		mods = "ALT|SHIFT",
		action = wezterm.action_callback(function(window, _pane)
			checkpoint()
			window:toast_notification("wezterm-resurrect", "session saved", nil, 1500)
		end),
	})

	return resurrect
end
