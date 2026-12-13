--[[
Central mutable state for the M3U browser.

Only this module is allowed to own the long-lived tables. Other modules read or
mutate through the accessors below, which keeps the data flow predictable and
makes the event handlers easy to reason about.
]]

local util = require "modules.util"

local M = {}

M.MENU_TYPE = "uosc_m3u"
M.COMMAND_PREFIX = "@m3u:"

M.open = false
M.menu_opened = false

M.view = "all"          -- all | groups | channels | favorites | sources
M.group = nil
M.query = ""
M.return_view = "all"

M.source = nil
M.source_name = ""
M.sources = {}
M.source_index = nil
M.playlist_name = ""

M.channels = {}
M.groups = {}
M.by_key = {}
M.by_name = {}
M.group_set = {}
M.duplicates = 0

M.loading = false
M.error = nil
M.now_playing = nil
M.pending_playlist = nil

M.generation = 0
M.handle = nil
M.pending_closes = 0

function M.is_open() return M.open end
function M.set_open(value) M.open = value == true end

-- True while a parsed source is kept in memory. Closing the menu (by
-- selecting a channel or pressing Esc) leaves the source, channels and view
-- intact, so reopening can restore the exact page instantly.
function M.can_resume()
	return M.source ~= nil and #M.channels > 0
end

function M.is_menu_opened() return M.menu_opened end
function M.set_menu_opened(value) M.menu_opened = value == true end

function M.get_view() return M.view end
function M.set_view(value) M.view = value end

function M.get_group() return M.group end
function M.set_group(value) M.group = value end

function M.get_query() return M.query end
function M.set_query(value) M.query = value or "" end

function M.get_return_view() return M.return_view end
function M.set_return_view(value) M.return_view = value or "all" end

function M.get_source() return M.source end
function M.set_source(value) M.source = value end

function M.get_sources() return M.sources end
function M.set_sources(value) M.sources = value or {} end
function M.get_source_index() return M.source_index end
function M.set_source_index(value) M.source_index = value end

function M.get_source_name() return M.source_name end
function M.set_source_name(value) M.source_name = value or "" end

function M.get_playlist_name() return M.playlist_name end

function M.get_channels() return M.channels end
function M.get_groups() return M.groups end
function M.get_channel(key) return M.by_key[key] end
function M.get_duplicates() return M.duplicates end

function M.has_group(name)
	return name ~= nil and M.group_set[name] == true
end

function M.has_groups()
	for _, group in ipairs(M.groups) do
		if group.name ~= "Ungrouped" then return true end
	end
	return false
end

function M.get_now_playing() return M.now_playing end
function M.set_now_playing(key) M.now_playing = key end
function M.get_now_playing_channel()
	return M.now_playing and M.by_key[M.now_playing] or nil
end

function M.is_loading() return M.loading end
function M.set_loading(value) M.loading = value == true end

function M.get_error() return M.error end
function M.set_error(value) M.error = value end

function M.get_pending_playlist() return M.pending_playlist end
function M.set_pending_playlist(value) M.pending_playlist = value end

function M.get_generation() return M.generation end

function M.next_generation()
	M.generation = M.generation + 1
	return M.generation
end

function M.is_stale(generation)
	return generation ~= nil and generation ~= M.generation
end

function M.track_handle(handle)
	M.handle = handle
end

function M.cancel_work()
	if M.handle then
		pcall(function()
			if type(M.handle) == "table" and M.handle.kill then
				M.handle:kill()
			elseif type(M.handle) == "function" then
				M.handle()
			end
		end)
		M.handle = nil
	end
	M.next_generation()
end

function M.begin_close()
	M.pending_closes = M.pending_closes + 1
end

-- Returns true when the close callback is the result of a menu we replaced
-- ourselves and therefore must not tear the new menu down.
function M.consume_pending_close()
	if M.pending_closes > 0 then
		M.pending_closes = M.pending_closes - 1
		return true
	end
	return false
end

function M.reset_view()
	M.view = "all"
	M.group = nil
	M.query = ""
	M.return_view = "all"
end

function M.clear_channels()
	M.channels = {}
	M.groups = {}
	M.by_key = {}
	M.by_name = {}
	M.group_set = {}
	M.duplicates = 0
	M.playlist_name = ""
	M.now_playing = nil
end

function M.set_channels(parsed, source_name)
	M.channels = parsed.channels or {}
	M.groups = parsed.groups or {}
	M.by_key = {}
	M.by_name = {}
	M.group_set = {}
	M.duplicates = parsed.duplicates or 0
	M.playlist_name = parsed.name or ""

	for _, channel in ipairs(M.channels) do
		M.by_key[channel.key] = channel
		if channel.name_lower and M.by_name[channel.name_lower] == nil then
			M.by_name[channel.name_lower] = channel
		end
	end

	for _, group in ipairs(M.groups) do
		M.group_set[group.name] = true
	end

	if source_name and source_name ~= "" then
		M.source_name = source_name
	end
end

function M.find_by_url(url)
	local canonical = util.canonical_url(url)
	if canonical == "" then return nil end
	for _, channel in ipairs(M.channels) do
		if channel.url_canonical == canonical then return channel end
	end
	return nil
end

function M.find_by_name(name)
	local lower = util.lower_utf8(util.trim(name))
	if lower == "" then return nil end
	local channel = M.by_name[lower]
	if channel then return channel end
	-- Streams sometimes get a suffix from the provider; accept a prefix match.
	for _, candidate in ipairs(M.channels) do
		if candidate.name_lower and candidate.name_lower:sub(1, #lower) == lower then
			return candidate
		end
	end
	return nil
end

function M.reset_session()
	M.cancel_work()
	M.open = false
	M.menu_opened = false
	M.reset_view()
	M.source = nil
	M.source_name = ""
	M.source_index = nil
	M.loading = false
	M.error = nil
	M.pending_playlist = nil
	M.clear_channels()
end

return M
