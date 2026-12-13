--[[
uosc_m3u - an M3U playlist browser for mpv, built on uosc's menu API.

Modular layout:
  main.lua        wiring, script messages, key binding, autostart
  modules/config  script-opts loading + validation
  modules/state   owned, mutable session state
  modules/source  http/file/mpv playlists, async curl + cache
  modules/playlist M3U parser
  modules/filter  search + view filtering
  modules/favorites persisted favorites
  modules/menu    uosc MenuData builder
  modules/bus     open-menu / update-menu / close-menu
  modules/actions navigation and playback
  modules/storage cache/favorites files, atomic writes
  modules/fader   optional brightness dimming
  modules/notify  OSD + log messages
  modules/util    UTF-8, URL and string helpers
]]

local mp, msg = mp, mp.msg
local utils = require "mp.utils"

local source_dir = debug.getinfo(1, "S").source:match("@(.*[/\\])")
if source_dir then
	package.path = source_dir .. "?.lua;" .. source_dir .. "?/init.lua;" .. package.path
end

local actions = require "modules.actions"
local bus = require "modules.bus"
local config = require "modules.config"
local fader = require "modules.fader"
local favorites = require "modules.favorites"
local menu = require "modules.menu"
local notify = require "modules.notify"
local source_mod = require "modules.source"
local state = require "modules.state"
local util = require "modules.util"

local o = config.o

state.set_sources(source_mod.configured_sources())

actions.set_close_menu_callback(menu.close_menu)
bus.set_menu_builder(menu.build_menu_data)

local uosc_available = false

local function guarded(label, fn)
	local ok, err = xpcall(fn, debug.traceback)
	if not ok then
		msg.error(string.format("uosc_m3u: %s failed: %s", label, tostring(err)))
	end
end

-- uosc presence -------------------------------------------------------------

mp.register_script_message("uosc-version", function()
	uosc_available = true
end)

local ok, uosc_path = pcall(mp.find_config_file, "scripts/uosc/main.lua")
if ok and uosc_path then uosc_available = true end

-- Open / close ---------------------------------------------------------------

local function open_browser(options)
	options = options or {}

	if not uosc_available then
		notify.error("uosc is required. Install uosc and restart mpv.")
		return
	end

	if state.is_open() then
		if options.source and util.trim(options.source) ~= "" then
			actions.refresh(true, options.source)
		end
		return
	end

	local override = util.trim(options.source)

	-- Closing the menu keeps the parsed source, channels and browsing view.
	-- Reopen that page instead of reloading the default source; an explicit
	-- source override still switches.
	if override == "" and state.can_resume() then
		state.set_open(true)
		state.set_menu_opened(false)
		state.set_loading(false)
		state.set_error(nil)
		fader.on()
		actions.sync_now_playing()
		bus.send_menu(true)
		if options.force then
			actions.refresh(true)
		else
			-- Re-read local files and expired HTTP caches, but do not turn a
			-- simple reopen into a forced network fetch.
			actions.refresh_stale()
		end
		return
	end

	local source = source_mod.resolve(override ~= "" and override or nil)
	if not source then
		notify.error("No playlist configured. Set sources= in script-opts/uosc_m3u.conf, open an .m3u/.m3u8 file, or enable autostart.", 8)
		return
	end

	state.reset_session()
	state.set_open(true)
	state.set_menu_opened(false)
	state.set_source(source)
	state.set_source_name(source_mod.display_name(source))
	fader.on()

	actions.start(source, {
		initial = true,
		force = options.force == true,
		source_index = source_mod.index_of(state.get_sources(), source),
	})
end

local function toggle()
	if state.is_open() then
		menu.close_menu()
	else
		open_browser()
	end
end

local function refresh()
	if state.is_open() then
		actions.refresh(true)
	else
		open_browser({ force = true })
	end
end

-- uosc menu events -----------------------------------------------------------

local function handle_activate(event)
	local value = event.value
	if type(value) ~= "string" then return end
	local prefix = state.COMMAND_PREFIX
	if value:sub(1, #prefix) ~= prefix then return end

	local rest = value:sub(#prefix + 1)
	local command, argument = rest:match("^([^:]+):(.*)$")
	command = command or rest

	if event.action then
		-- Item actions share the channel item's value (`play:<key>` or
		-- `fav:<key>`), so dispatch on the action name rather than on the
		-- command.
		if (command == "play" or command == "fav") and argument then
			if event.action == "play" then
				if command == "fav" then
					actions.play_favorite(argument)
				else
					actions.play_key(argument)
				end
			elseif event.action == "favorite" then
				actions.toggle_favorite(argument)
			end
		end
		return
	end

	if command == "play" and argument then
		actions.play_key(argument)
	elseif command == "fav" and argument then
		actions.play_favorite(argument)
	elseif command == "backup" then
		actions.backup_favorites()
	elseif command == "group" and argument then
		actions.open_group(argument)
	elseif command == "source" and argument then
		actions.select_source(tonumber(argument))
	elseif command == "view" and argument then
		actions.switch_view(argument)
	elseif command == "random" then
		actions.play_random()
	elseif command == "refresh" or command == "retry" then
		actions.refresh(true)
	elseif command == "back" then
		actions.go_back()
	elseif command == "ignore" then
		-- Status row: intentionally inert.
	end
end

local function handle_menu_event(raw)
	if type(raw) ~= "string" or raw == "" then return end
	local ok, event = pcall(utils.parse_json, raw)
	if not ok or type(event) ~= "table" then
		msg.warn("uosc_m3u: invalid menu event payload")
		return
	end

	if event.type == "close" then
		if state.consume_pending_close() then return end
		if state.is_open() then
			-- Keep a loaded channel list across menu closes so reopening returns
			-- to the same source/group/search page. An unfinished load or an
			-- empty failed session is discarded instead.
			local preserve = #state.get_channels() > 0 or state.get_pending_playlist() ~= nil
			menu.finalize(preserve)
		end
		return
	end

	if event.type == "search" then
		actions.apply_search(event.query or "")
		return
	end

	if event.type == "back" then
		actions.go_back()
		return
	end

	if event.type == "activate" then
		handle_activate(event)
	end
end

mp.register_script_message("m3u-event", function(raw)
	guarded("menu event", function() handle_menu_event(raw) end)
end)

mp.register_script_message("playlist-ready", function(token)
	guarded("playlist barrier", function() actions.handle_playlist_ready(token) end)
end)

-- Public script messages -----------------------------------------------------

mp.register_script_message("open", function(value)
	guarded("open", function() open_browser({ source = util.trim(value) }) end)
end)

mp.register_script_message("toggle", function()
	guarded("toggle", toggle)
end)

mp.register_script_message("refresh", function()
	guarded("refresh", refresh)
end)

-- Key binding ----------------------------------------------------------------

if o.key ~= "" then
	mp.add_key_binding(o.key, "m3u-open", function()
		guarded("key binding", toggle)
	end)
end

-- Now playing tracking -------------------------------------------------------

local sync_timer = nil

local function schedule_sync()
	if #state.get_channels() == 0 then return end
	if sync_timer then sync_timer:kill() end
	sync_timer = mp.add_timeout(0.2, function()
		sync_timer = nil
		guarded("now playing sync", function()
			local previous = state.get_now_playing()
			actions.sync_now_playing()
			if state.is_open() and state.get_now_playing() ~= previous then
				bus.send_menu(false)
			end
		end)
	end)
end

mp.observe_property("path", "string", schedule_sync)
mp.observe_property("media-title", "string", schedule_sync)

-- Autostart ------------------------------------------------------------------

local function autostart()
	if o.autostart ~= true then return end

	pcall(mp.set_property_bool, "idle", true)
	pcall(mp.set_property_bool, "force-window", true)

	if #state.get_sources() > 0 then
		mp.add_timeout(0.2, function()
			guarded("autostart", function() open_browser({ force = false }) end)
		end)
		return
	end

	local done = false
	local observer = nil
	local timer = nil

	local function stop_observer()
		if observer then
			pcall(mp.unobserve_property, observer)
			observer = nil
		end
	end

	local function finish(source_override)
		if done then return end
		done = true
		if timer then timer:kill() end
		stop_observer()
		-- `stop` clears mpv's playlist, which is exactly the fallback source
		-- we are about to browse. `playlist-play-index -1` stops playback
		-- while leaving the entries (and their EXTINF titles) intact.
		mp.commandv("playlist-play-index", "-1")
		mp.add_timeout(0.15, function()
			if state.is_open() then return end
			guarded("autostart", function()
				state.reset_session()
				open_browser({ source = source_override })
			end)
		end)
	end

	local function try_finish()
		timer = nil
		if done then return end
		if state.is_open() then
			done = true
			stop_observer()
			return
		end
		local playlist = mp.get_property_native("playlist") or {}
		if #playlist == 0 then return end

		-- mpv expands a loaded .m3u into playlist entries, which keeps
		-- titles but drops group/logo/HTTP options. playlist-path still
		-- points at the original file, so parse that for the full data.
		local source_override = mp.get_property("playlist-path")
		if not util.is_m3u_path(source_override) then
			source_override = nil
		end
		finish(source_override)
	end

	local function on_playlist_change()
		if done then return end
		if timer then timer:kill() end
		timer = mp.add_timeout(0.35, try_finish)
	end

	observer = mp.observe_property("playlist", "native", on_playlist_change)
	if #(mp.get_property_native("playlist") or {}) > 0 then on_playlist_change() end

	mp.add_timeout(15, function()
		if done then return end
		msg.info("uosc_m3u: autostart is waiting; open a playlist and press the M3U key")
	end)
end

-- Cleanup --------------------------------------------------------------------

mp.register_event("shutdown", function()
	guarded("shutdown", function()
		state.cancel_work()
		favorites.flush()
		fader.off()
	end)
end)

msg.info("uosc_m3u loaded" .. (o.key ~= "" and (" (key: " .. o.key .. ")") or ""))

guarded("autostart", autostart)
