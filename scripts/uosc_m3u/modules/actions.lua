--[[
User actions: loading/refreshing the playlist, navigating views, favorites,
search and playback.

Playback uses `loadfile replace` + `loadfile append` with a self-addressed
`playlist-ready` barrier. That avoids the asynchronous `loadlist` command and
lets us restore playlist order and titles reliably.
]]

local mp = mp

local bus = require "modules.bus"
local config = require "modules.config"
local favorites = require "modules.favorites"
local filter = require "modules.filter"
local notify = require "modules.notify"
local source_mod = require "modules.source"
local state = require "modules.state"
local storage = require "modules.storage"
local util = require "modules.util"

local o = config.o
local M = {}

local close_menu = nil
local next_token = 0

math.randomseed(os.time())

function M.set_close_menu_callback(callback)
	close_menu = callback
end

local function apply_default_view()
	local view = o.default_view
	if view == "auto" then
		local groups = state.get_groups()
		local total = #state.get_channels()
		if state.has_groups() and total > o.groups_threshold then
			view = "groups"
		else
			view = "all"
		end
	end
	if view == "groups" and not state.has_groups() then view = "all" end

	state.set_view(view)
	state.set_group(nil)
	state.set_query("")
	state.set_return_view(view)
end

function M.sync_now_playing()
	local path = mp.get_property("path")
	if not path or path == "" then
		state.set_now_playing(nil)
		return
	end
	local title = mp.get_property("media-title")
	local channel = state.find_by_url(path)
	if not channel then channel = state.find_by_name(title) end
	if not channel then
		-- A favorite from another source may still be playing. Its saved
		-- snapshot is enough to keep the active row and "Now:" label right.
		local entry = favorites.find_by_url(path)
		if not entry then entry = favorites.find_by_name(title) end
		state.set_now_playing(entry and entry.key or nil)
		return
	end
	state.set_now_playing(channel.key)
end

local function keep_valid_view()
	if state.get_view() == "channels" and not state.has_group(state.get_group()) then
		state.set_view(state.has_groups() and "groups" or "all")
		state.set_group(nil)
		state.set_query("")
	end
	if state.get_view() == "groups" and not state.has_groups() then
		state.set_view("all")
	end
	if state.get_view() == "sources" and #state.get_sources() <= 1 then
		state.set_view("all")
	end
end

-- Start (or restart) a load. `source` is a resolved source table from
-- modules/source.lua. The caller owns opening/closing the menu and the fader.
function M.start(source, opts)
	opts = opts or {}

	if not source then
		state.set_loading(false)
		state.set_error("No M3U playlist is configured.")
		notify.error("Set sources= in script-opts/uosc_m3u.conf or open an .m3u file.")
		if state.is_open() then bus.send_menu(true) end
		return false
	end

	local previous = state.get_source()
	local changed = previous == nil
		or previous.kind ~= source.kind
		or previous.location ~= source.location
	if opts.reset_view then changed = true end

	state.cancel_work()
	state.set_source(source)
	state.set_source_name(source_mod.display_name(source))
	local source_index = opts.source_index
	if source_index == nil then
		source_index = source_mod.index_of(state.get_sources(), source)
	end
	state.set_source_index(source_index)
	state.set_loading(true)
	state.set_error(nil)
	if changed then state.reset_view() end

	local generation = state.get_generation()
	local initial = opts.initial == true

	bus.send_menu(initial or not state.is_menu_opened())

	source_mod.load(source, {
		force = opts.force == true,
		generation = generation,
		on_handle = state.track_handle,
		is_cancelled = function()
			return not state.is_open() or state.is_stale(generation)
		end,
	}, function(ok, parsed, err, meta)
		if state.is_stale(generation) or not state.is_open() then return end

		state.set_loading(false)
		state.track_handle(nil)

		if not ok then
			state.set_error(err or "Unknown error")
			-- Keep an existing channel list usable if a refresh fails.
			bus.send_menu(false)
			if #state.get_channels() == 0 and not state.is_menu_opened() then
				notify.error(err or "Could not load the playlist.")
			end
			return
		end

		state.set_channels(parsed, source_mod.display_name(source))
		state.set_error(nil)

		if initial or changed then
			apply_default_view()
		else
			keep_valid_view()
		end

		M.sync_now_playing()
		bus.send_menu(initial or changed)

		if meta and meta.stale then
			notify.message("Network fetch failed; using the cached playlist.", 4)
		end
	end)

	return true
end

function M.refresh(force, override)
	local source
	local source_index
	if override and util.trim(override) ~= "" then
		source = source_mod.resolve(override)
		source_index = source_mod.index_of(state.get_sources(), source)
	else
		source = state.get_source() or source_mod.resolve()
		source_index = state.get_source_index()
	end
	return M.start(source, {
		force = force ~= false,
		refresh = true,
		source_index = source_index,
	})
end

-- Called when reopening a preserved session. HTTP sources are refreshed only
-- when their cache expired; local files and the mpv fallback are cheap to
-- re-read and may have changed while the menu was closed.
function M.refresh_stale()
	local source = state.get_source()
	if not source then return false end
	if source.kind == "http" and storage.is_cache_fresh(source.location) then
		return false
	end
	return M.start(source, {
		force = false,
		refresh = true,
		source_index = state.get_source_index(),
	})
end

function M.switch_view(name)
	if name == "sources" then
		if #state.get_sources() <= 1 then return end
		if state.get_view() ~= "sources" then
			state.set_return_view(state.get_view())
		end
		state.set_view("sources")
		state.set_query("")
		bus.send_menu(true)
		return
	end

	if name ~= "all" and name ~= "groups" and name ~= "favorites" then return end
	if name == "groups" and not state.has_groups() then name = "all" end

	if name == "favorites" then
		state.set_return_view(state.get_view())
		state.set_view(name)
		state.set_query("")
	else
		state.set_view(name)
		state.set_group(nil)
		state.set_query("")
		state.set_return_view(name)
	end
	bus.send_menu(true)
end

function M.open_group(name)
	if not state.has_group(name) then return end
	state.set_view("channels")
	state.set_group(name)
	state.set_query("")
	state.set_return_view("groups")
	bus.send_menu(true)
end

local function close_sources_view()
	local target = state.get_return_view()
	if target == "channels" and not state.has_group(state.get_group()) then
		target = state.has_groups() and "groups" or "all"
	elseif target == "sources" or (target == "groups" and not state.has_groups()) then
		target = state.has_groups() and "groups" or "all"
	end
	state.set_view(target)
	state.set_query("")
	bus.send_menu(true)
end

function M.select_source(index)
	index = tonumber(index)
	local sources = state.get_sources()
	local source = sources and sources[index]
	if not source then return end

	if index == state.get_source_index() and #state.get_channels() > 0 then
		close_sources_view()
		return
	end

	-- Do not leave channels from the previous source playable under the new
	-- source's name if the new load fails.
	state.clear_channels()
	state.set_view("all")
	state.set_query("")
	M.start(source, { initial = true, reset_view = true, source_index = index })
end

function M.go_back()
	local view = state.get_view()

	if view == "sources" then
		close_sources_view()
		return
	end

	if view == "channels" then
		state.set_view(state.has_groups() and "groups" or "all")
		state.set_group(nil)
		state.set_query("")
		bus.send_menu(true)
		return
	end

	if view == "favorites" then
		local target = state.get_return_view()
		if target == "channels" and not state.has_group(state.get_group()) then
			target = state.has_groups() and "groups" or "all"
		elseif target == "groups" and not state.has_groups() then
			target = "all"
		end
		state.set_view(target)
		state.set_query("")
		bus.send_menu(true)
		return
	end

	if close_menu then close_menu() end
end

function M.apply_search(query)
	if state.get_view() == "sources" then return end
	state.set_query(query or "")
	bus.send_menu(false)
end

function M.toggle_favorite(key)
	local channel = state.get_channel(key)
	if channel then
		local source = state.get_source()
		local source_name = source and source_mod.display_name(source) or ""
		favorites.toggle(key, channel, source_name)
	elseif favorites.is_favorite(key) then
		-- A favorite from another source: only its saved snapshot exists here.
		-- Removing it is still allowed so the list can be cleaned up.
		favorites.toggle(key)
	else
		return
	end
	bus.send_menu(false)
end

function M.backup_favorites()
	local ok, path, err = favorites.backup()
	if ok then
		notify.message("Favorites backup: " .. util.truncate_utf8(path, 60), 4)
	else
		notify.error("Could not back up favorites: " .. tostring(err or path))
	end
end

local function playback_scope(channel)
	if not o.play_view then return { channel }, 1 end

	local view = state.get_view()
	if view == "groups" or view == "sources" then view = "all" end
	local scope = filter.channels(state.get_channels(), view, state.get_group(), state.get_query())

	local index
	for i, candidate in ipairs(scope) do
		if candidate.key == channel.key then
			index = i
			break
		end
	end
	if not index then return { channel }, 1 end

	local limit = o.max_items
	if limit > 0 and #scope > limit then
		local capped = {}
		for i = 1, limit do capped[i] = scope[i] end
		if index > limit then
			capped[limit] = channel
			index = limit
		end
		return capped, index
	end

	return scope, index
end

local function play_scope(channel, scope, selected_index)
	if not o.keep_open and close_menu then
		-- Preserve channels/now-playing for the path observer and the barrier.
		close_menu(true)
	end

	next_token = next_token + 1
	state.set_pending_playlist({
		token = next_token,
		scope = scope,
		selected_index = selected_index,
	})
	state.set_now_playing(channel.key)

	local started = mp.commandv("loadfile", channel.play_url, "replace")
	for i, candidate in ipairs(scope) do
		if i ~= selected_index then
			mp.commandv("loadfile", candidate.play_url, "append")
		end
	end

	mp.commandv(
		"script-message-to",
		mp.get_script_name(),
		"playlist-ready",
		tostring(next_token)
	)

	if started == false then
		state.set_pending_playlist(nil)
		notify.error("Could not start playback.")
	end
end

function M.play_key(key)
	local channel = state.get_channel(key)
	if not channel then
		notify.error("That channel is no longer in the playlist.")
		return
	end

	local scope, selected_index = playback_scope(channel)
	play_scope(channel, scope, selected_index)
end

-- Play a favorite that may belong to a source which is no longer loaded. The
-- saved snapshot has the stream URL, so the menu can stay on its current page.
function M.play_favorite(key)
	local channel = state.get_channel(key)
	if channel then
		M.play_key(key)
		return
	end

	local entry = favorites.get_entry(key)
	if not entry or not entry.play_url then
		notify.error("This favorite has no saved stream URL. Open its source and favorite it again.")
		return
	end

	local snapshot = {
		key = entry.key,
		name = entry.name or entry.key,
		group = entry.group or "Favorites",
		url = entry.url or entry.play_url,
		play_url = entry.play_url,
	}
	play_scope(snapshot, { snapshot }, 1)
end

function M.play_random()
	local view = state.get_view()
	if view == "groups" or view == "sources" then view = "all" end
	local scope = filter.channels(state.get_channels(), view, state.get_group(), state.get_query())
	if #scope == 0 then
		notify.message("No channels available in this view.", 3)
		return
	end
	local channel = scope[math.random(1, #scope)]
	M.play_key(channel.key)
end

function M.handle_playlist_ready(token)
	local pending = state.get_pending_playlist()
	if not pending or tostring(pending.token) ~= tostring(token) then return end
	state.set_pending_playlist(nil)

	if pending.selected_index > 1 then
		pcall(mp.commandv, "playlist-move", "0", tostring(pending.selected_index))
	end

	-- After the move the playlist is exactly `scope`; titles follow that order.
	for i, channel in ipairs(pending.scope) do
		pcall(mp.set_property, string.format("playlist/%d/title", i - 1), channel.name)
	end

	local selected = pending.scope[pending.selected_index]
	if selected then state.set_now_playing(selected.key) end

	if state.is_open() and o.keep_open then bus.send_menu(false) end
end

return M
