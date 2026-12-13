--[[
Builds uosc MenuData. This module is pure with respect to user actions: it
reads state and returns a table. bus.lua serializes it, actions.lua handles
activation. Keeping the two separate makes the menu easy to inspect and test.
]]

local mp = mp
local config = require "modules.config"
local favorites = require "modules.favorites"
local filter = require "modules.filter"
local fader = require "modules.fader"
local state = require "modules.state"
local util = require "modules.util"

local o = config.o
local M = {}

local PREFIX = state.COMMAND_PREFIX

local function nav_item(title, icon, value, hint, extra)
	local item = {
		title = title,
		icon = icon,
		value = PREFIX .. value,
		keep_open = true,
		hint = hint,
	}
	if extra then
		for key, value_ in pairs(extra) do item[key] = value_ end
	end
	return item
end

local function separator()
	return { title = "", separator = true, selectable = false, muted = true }
end

local function source_title()
	local name = state.get_source_name()
	if name == nil or name == "" then return "M3U" end
	return "M3U · " .. util.truncate_utf8(name, 40)
end

local function current_title(view)
	if view == "sources" then return "M3U · Sources" end
	if view == "groups" then return "M3U · Groups" end
	if view == "favorites" then return "M3U · Favorites" end
	if view == "channels" then
		local group = state.get_group() or ""
		return "M3U · " .. util.truncate_utf8(group, 40)
	end
	return source_title()
end

function M.build_menu_data()
	local view = state.get_view()
	local group = state.get_group()
	local query = state.get_query() or ""
	local channels = state.get_channels()
	local groups = state.get_groups()
	local sources = state.get_sources()
	local loading = state.is_loading()
	local error = state.get_error()
	local has_groups = state.has_groups()
	local favorite_count = favorites.count()
	local favorite_set = favorites.get_set()
	local tokens = filter.tokens(query)

	local sources_view = view == "sources"
	local group_view = view == "groups" and query == ""
	local items = {}
	local first_content = nil
	local now_index = nil
	local visible = nil
	local total_matches = nil
	local hidden = 0

	local function add(item)
		items[#items + 1] = item
		return items[#items]
	end

	local function add_content(item)
		add(item)
		if first_content == nil then first_content = #items end
	end

	-- Header -----------------------------------------------------------------

	if sources_view then
		add(nav_item("Back", "arrow_back", "back"))
	elseif group_view then
		add(nav_item("All channels", "tv", "view:all", util.format_count(#channels) .. " channels"))
		if #sources > 1 then
			add(nav_item("Sources", "dns", "view:sources", util.truncate_utf8(state.get_source_name(), 30)))
		end
		if favorite_count > 0 then
			add(nav_item("Favorites", "favorite", "view:favorites", util.format_count(favorite_count)))
		end
		if loading then
			add(nav_item("Loading…", "hourglass_top", "ignore", nil, { muted = true }))
		else
			add(nav_item(error and "Retry" or "Refresh", "refresh", "refresh"))
		end
	else
		if view == "channels" then
			add(nav_item("All groups", "arrow_back", "view:groups", util.format_count(#groups) .. " groups"))
		elseif view == "favorites" then
			add(nav_item("Back", "arrow_back", "back"))
			if favorite_count > 0 then
				add(nav_item("Backup favorites", "save", "backup", "write favorites .bak"))
			end
		elseif view == "all" and has_groups then
			add(nav_item("Browse groups", "category", "view:groups", util.format_count(#groups) .. " groups"))
		end

		if #sources > 1 then
			add(nav_item("Sources", "dns", "view:sources", util.truncate_utf8(state.get_source_name(), 30)))
		end
		if favorite_count > 0 and view ~= "favorites" then
			add(nav_item("Favorites", "favorite", "view:favorites", util.format_count(favorite_count)))
		end
		if view ~= "all" then
			add(nav_item("All channels", "tv", "view:all", util.format_count(#channels) .. " channels"))
		end
		if #channels > 0 then
			add(nav_item("Random channel", "shuffle", "random"))
		end
		if loading then
			add(nav_item("Refreshing…", "hourglass_top", "ignore", nil, { muted = true }))
		else
			add(nav_item(error and "Retry" or "Refresh", "refresh", "refresh"))
		end
	end

	add(separator())

	-- Content ----------------------------------------------------------------

	if sources_view then
		if #sources == 0 then
			add({
				title = "No sources configured",
				icon = "inbox",
				value = PREFIX .. "ignore",
				muted = true,
				selectable = false,
			})
		else
			local current_index = state.get_source_index()
			for index, source_info in ipairs(sources) do
				local active = current_index == index
				add_content(nav_item(
					source_info.name,
					active and "check_circle" or "dns",
					"source:" .. tostring(index),
					util.truncate_utf8(source_info.hint or "", 60),
					{ active = active }
				))
				if active then now_index = #items end
			end
		end
	elseif loading and #channels == 0 then
		add({
			title = "Loading playlist…",
			icon = "hourglass_top",
			value = PREFIX .. "ignore",
			muted = true,
			selectable = false,
		})
	elseif error and #channels == 0 then
		add_content({
			title = "Could not load the playlist",
			icon = "error",
			hint = util.truncate_utf8(error, 100),
			value = PREFIX .. "refresh",
			keep_open = true,
		})
	elseif group_view then
		if #groups == 0 then
			add({
				title = "No groups in this playlist",
				icon = "inbox",
				value = PREFIX .. "ignore",
				muted = true,
				selectable = false,
			})
		else
			for _, group_info in ipairs(groups) do
				add_content(nav_item(
					group_info.name,
					"category",
					"group:" .. group_info.name,
					util.format_count(group_info.count) .. " channels"
				))
			end
		end
	else
		visible = filter.channels(channels, view, group, query)

		-- Favorites are global. Include saved channels from other sources that
		-- are not part of the current result, so the view is truly shared.
		local visible_keys = {}
		for _, channel in ipairs(visible) do visible_keys[channel.key] = true end
		local extra_favorites = {}
		if view == "favorites" then
			for _, entry in ipairs(favorites.get_entries()) do
				if not visible_keys[entry.key] and filter.text_matches(entry.search_text, tokens) then
					extra_favorites[#extra_favorites + 1] = entry
				end
			end
		end
		total_matches = #visible + #extra_favorites

		if total_matches == 0 and not loading then
			local empty_title
			if query ~= "" then
				empty_title = "No channels match the search"
			elseif view == "favorites" then
				empty_title = favorite_count == 0 and "No favorites yet" or "No favorites in this source"
			else
				empty_title = "No channels in this view"
			end
			add({
				title = empty_title,
				icon = query ~= "" and "search_off" or "inbox",
				value = PREFIX .. "ignore",
				muted = true,
				selectable = false,
			})
		else
			local limit = o.max_items
			local added = 0
			for _, channel in ipairs(visible) do
				if limit > 0 and added >= limit then
					hidden = hidden + 1
				else
					added = added + 1
					local favorite = favorite_set[channel.key] == true
					local active = state.get_now_playing() == channel.key
					local hint
					if view == "channels" then
						hint = "#" .. tostring(channel.index)
					else
						hint = util.truncate_utf8(channel.group, 30) .. " · #" .. tostring(channel.index)
					end

					local item = {
						title = channel.name,
						hint = hint,
						icon = favorite and "favorite" or "tv",
						value = PREFIX .. "play:" .. channel.key,
						active = active,
						actions = {
							{ name = "play", label = "Play", icon = "play_arrow" },
							{
								name = "favorite",
								label = favorite and "Remove favorite" or "Add favorite",
								icon = favorite and "favorite" or "favorite_border",
							},
						},
					}
					add_content(item)
					if active and now_index == nil then now_index = #items end
				end
			end

			for _, entry in ipairs(extra_favorites) do
				if limit > 0 and added >= limit then
					hidden = hidden + 1
				else
					added = added + 1
					local active = state.get_now_playing() == entry.key
					local hint_parts = {}
					if entry.group and entry.group ~= "" then hint_parts[#hint_parts + 1] = entry.group end
					if entry.source_name and entry.source_name ~= "" then
						hint_parts[#hint_parts + 1] = entry.source_name
					end
					if #hint_parts == 0 then hint_parts[1] = "saved favorite" end
					add_content({
						title = entry.name or entry.key,
						hint = util.truncate_utf8(table.concat(hint_parts, " · "), 60),
						icon = "favorite",
						value = PREFIX .. "fav:" .. entry.key,
						active = active,
						actions = {
							{ name = "play", label = "Play", icon = "play_arrow" },
							{
								name = "favorite",
								label = "Remove favorite",
								icon = "favorite",
							},
						},
					})
					if active and now_index == nil then now_index = #items end
				end
			end

			if hidden > 0 then
				add({
					title = string.format("… %s more channels", util.format_count(hidden)),
					hint = "type to search instead",
					value = PREFIX .. "ignore",
					muted = true,
					selectable = false,
				})
			end
		end
	end

	-- Footnote ---------------------------------------------------------------

	local parts = {}
	if loading then
		parts[#parts + 1] = #channels == 0 and "Loading…" or "Refreshing…"
	end

	if sources_view then
		parts[#parts + 1] = util.format_count(#sources) .. " sources"
		if state.get_source_name() ~= "" then
			parts[#parts + 1] = "Current: " .. util.truncate_utf8(state.get_source_name(), 30)
		end
	elseif group_view then
		parts[#parts + 1] = util.format_count(#groups) .. " groups"
		parts[#parts + 1] = util.format_count(#channels) .. " channels"
	elseif visible then
		if query ~= "" then
			parts[#parts + 1] = string.format("%s matches", util.format_count(total_matches or #visible))
		elseif view == "favorites" then
			parts[#parts + 1] = string.format("%s favorites", util.format_count(total_matches or #visible))
		else
			parts[#parts + 1] = util.format_count(#channels) .. " channels"
		end
	end

	if favorite_count > 0 and view ~= "favorites" and not group_view then
		parts[#parts + 1] = util.format_count(favorite_count) .. " favorites"
	end
	if hidden > 0 then
		parts[#parts + 1] = util.format_count(hidden) .. " hidden by limit"
	end
	if state.get_duplicates() > 0 then
		parts[#parts + 1] = util.format_count(state.get_duplicates()) .. " duplicates skipped"
	end
	if error and #channels > 0 then
		parts[#parts + 1] = util.truncate_utf8(error, 60)
	end
	if not sources_view and query == "" and #channels > 0 then
		parts[#parts + 1] = "type to search"
	end
	local now = state.get_now_playing_channel()
	if not now and state.get_now_playing() then
		now = favorites.get_entry(state.get_now_playing())
	end
	if now then
		parts[#parts + 1] = "Now: " .. util.truncate_utf8(now.name, 30)
	end

	local footnote = util.truncate_utf8(table.concat(parts, " · "), 160)
	local search_suggestion = nil
	if not sources_view and query ~= "" then
		search_suggestion = query
	end

	return {
		type = state.MENU_TYPE,
		title = current_title(view),
		footnote = footnote,
		search_style = sources_view and "disabled" or "on_demand",
		on_search = sources_view and nil or "callback",
		search_debounce = sources_view and nil or 200,
		search_suggestion = search_suggestion,
		keep_open = o.keep_open,
		item_actions_place = "outside",
		callback = { mp.get_script_name(), "m3u-event" },
		selected_index = now_index or first_content,
		items = items,
	}
end

function M.finalize(preserve)
	state.cancel_work()
	if preserve then
		-- Keep the channel list and pending playback barrier for the path
		-- observer and the playlist-ready handler.
		state.set_open(false)
		state.set_menu_opened(false)
		state.set_loading(false)
		state.set_error(nil)
	else
		state.reset_session()
	end
	fader.off()
end

function M.close_menu(preserve)
	if not state.is_open() then return end

	-- By default keep a loaded channel list so the next open resumes the same
	-- page; an empty/failed session is discarded instead.
	if preserve == nil then preserve = #state.get_channels() > 0 end

	local was_open = state.is_menu_opened()
	if was_open then state.begin_close() end
	M.finalize(preserve)

	if was_open then
		mp.commandv("script-message-to", "uosc", "close-menu", state.MENU_TYPE)
	end
end

return M
