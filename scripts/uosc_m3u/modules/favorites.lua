--[[
Favorites are stored by channel key (tvg-id when available, otherwise the
canonical URL + name), so they survive playlist refreshes and channel-number
changes. Each favorite also keeps a small channel snapshot, which lets the
Favorites view list and play channels from other sources.

The v1 format (`keys` only) is still read. Metadata is added when a channel is
favorited again; old key-only entries remain visible only in a source that
still contains that key. Writes are debounced, atomic and keep a `.bak` copy.
]]

local msg = mp.msg
local utils = require "mp.utils"

local storage = require "modules.storage"
local util = require "modules.util"

local M = {}

local set = {}
local entries = {}
local loaded = false
local dirty = false
local save_timer = nil

local function normalize_entry(key, value)
	if type(value) ~= "table" then return nil end
	local entry = { key = key }
	for _, field in ipairs({ "name", "group", "url", "play_url", "source_name" }) do
		local text = value[field]
		if type(text) == "string" and text ~= "" then entry[field] = text end
	end
	entry.name_lower = util.lower_utf8(entry.name or "")
	entry.search_text = util.lower_utf8(
		(entry.name or "") .. " " .. (entry.group or "") .. " " .. (entry.source_name or "")
	)
	return entry
end

local function serialize()
	local keys = {}
	for key in pairs(set) do keys[#keys + 1] = key end
	table.sort(keys)

	local items = {}
	for key, entry in pairs(entries) do
		if set[key] then
			items[key] = {
				name = entry.name,
				group = entry.group,
				url = entry.url,
				play_url = entry.play_url,
				source_name = entry.source_name,
			}
		end
	end

	local ok, json = pcall(utils.format_json, { version = 2, keys = keys, items = items })
	if not ok or type(json) ~= "string" then
		msg.warn("uosc_m3u: could not serialize favorites")
		return nil
	end
	return json
end

local function save()
	if not dirty then return end

	local json = serialize()
	if not json then return end

	local path = storage.favorites_path()
	local previous = storage.read_text(path)
	if previous and previous ~= "" then
		local backed_up, backup_err = storage.write_atomic(path .. ".bak", previous)
		if not backed_up then
			msg.warn("uosc_m3u: could not back up favorites: " .. tostring(backup_err))
		end
	end

	local written, err = storage.write_atomic(path, json)
	if not written then
		msg.warn("uosc_m3u: could not save favorites: " .. tostring(err))
		return
	end
	dirty = false
end

local function schedule_save()
	if save_timer then save_timer:kill() end
	save_timer = mp.add_timeout(0.4, function()
		save_timer = nil
		save()
	end)
end

function M.load()
	if loaded then return end
	loaded = true

	local text = storage.read_text(storage.favorites_path())
	if not text or text == "" then return end

	local ok, data = pcall(utils.parse_json, text)
	if not ok or type(data) ~= "table" then
		msg.warn("uosc_m3u: favorites file is not valid JSON, ignoring it")
		return
	end

	if type(data.items) == "table" then
		for key, value in pairs(data.items) do
			if type(key) == "string" then
				local entry = normalize_entry(key, value)
				if entry then entries[key] = entry end
			end
		end
	end

	local saved = data.keys or data
	if type(saved) ~= "table" then return end
	for key, value in pairs(saved) do
		if type(key) == "string" and value == true then
			set[key] = true
		elseif type(value) == "string" then
			set[value] = true
		end
	end
end

function M.get_set()
	M.load()
	return set
end

function M.get_entry(key)
	M.load()
	return key and entries[key] or nil
end

function M.get_entries()
	M.load()
	local list = {}
	for key in pairs(set) do
		local entry = entries[key]
		if entry then list[#list + 1] = entry end
	end
	table.sort(list, function(a, b)
		local left, right = a.name_lower or "", b.name_lower or ""
		if left == right then return a.key < b.key end
		return left < right
	end)
	return list
end

function M.is_favorite(key)
	M.load()
	return key ~= nil and set[key] == true
end

function M.toggle(key, channel, source_name)
	if type(key) ~= "string" or key == "" then return false end
	M.load()
	local added = not set[key]
	if added then
		set[key] = true
		if channel then
			entries[key] = normalize_entry(key, {
				name = channel.name,
				group = channel.group,
				url = channel.url,
				play_url = channel.play_url,
				source_name = source_name,
			})
		end
	else
		set[key] = nil
		entries[key] = nil
	end
	dirty = true
	schedule_save()
	return added
end

function M.count()
	M.load()
	local total = 0
	for _ in pairs(set) do total = total + 1 end
	return total
end

function M.find_by_url(url)
	M.load()
	local canonical = util.canonical_url(url)
	if canonical == "" then return nil end
	for key, entry in pairs(entries) do
		if set[key] and util.canonical_url(entry.url or entry.play_url) == canonical then
			return entry
		end
	end
	return nil
end

function M.find_by_name(name)
	M.load()
	local lowered = util.lower_utf8(util.trim(name))
	if lowered == "" then return nil end
	local prefix = nil
	for key, entry in pairs(entries) do
		if set[key] and entry.name_lower ~= "" then
			if entry.name_lower == lowered then return entry end
			if not prefix and entry.name_lower:sub(1, #lowered) == lowered then
				prefix = entry
			end
		end
	end
	return prefix
end

-- Write a user-visible backup of the current favorites next to the live file.
function M.backup()
	M.load()
	local json = serialize()
	if not json then return false, nil, "could not serialize favorites" end
	local target = storage.favorites_path() .. ".bak"
	local ok, err = storage.write_atomic(target, json)
	if not ok then return false, target, err end
	return true, target
end

function M.reload()
	loaded = false
	dirty = false
	set = {}
	entries = {}
	M.load()
end

function M.flush()
	if save_timer then
		save_timer:kill()
		save_timer = nil
	end
	M.load()
	save()
end

return M
