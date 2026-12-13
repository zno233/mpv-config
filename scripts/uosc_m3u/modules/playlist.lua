--[[
M3U / M3U8 channel-list parser.

This is intentionally a *channel list* parser, not an HLS manifest parser. It
understands the tags M3U providers actually emit:

  #EXTM3U, #EXTINF, #EXTGRP, #PLAYLIST, #EXTVLCOPT, #KODIPROP

and falls back to plain URL lists (including `Name,URL` lines). Every channel
keeps both its base URL and a play URL with mpv per-URL options appended, so
providers that require a custom User-Agent / Referer work without a temporary
playlist file.
]]

local util = require "modules.util"

local M = {}

local UNGROUPED = "Ungrouped"

local HLS_MANIFEST_TAGS = {
	"#EXT-X-TARGETDURATION",
	"#EXT-X-STREAM-INF",
	"#EXT-X-MEDIA-SEQUENCE",
	"#EXT-X-ENDLIST",
	"#EXT-X-PLAYLIST-TYPE",
	"#EXT-X-MAP",
}

local function normalize_group(value)
	value = util.trim(value)
	if value == "" or value:lower() == "undefined" then return UNGROUPED end
	return util.sanitize_line(value)
end

local function looks_like_path(value)
	if type(value) ~= "string" or value == "" then return false end
	return value:match("^%a[%w+.-]*://") ~= nil
		or value:match("^//") ~= nil
		or value:match("^[/\\]") ~= nil
		or value:match("^%.[/\\]") ~= nil
		or value:match("^%a:\\") ~= nil
		or value:match("^~[/\\]") ~= nil
		or value:match("%.[%w]+%s*$") ~= nil
end

-- Split `-1 tvg-id="x" group-title="A,B",Channel name` at the first comma
-- that is outside a quoted attribute value.
local function split_extinf(payload)
	local in_quotes = false
	for i = 1, #payload do
		local char = payload:sub(i, i)
		if char == '"' then
			in_quotes = not in_quotes
		elseif char == "," and not in_quotes then
			return payload:sub(1, i - 1), payload:sub(i + 1)
		end
	end
	return payload, nil
end

local function parse_attributes(text)
	local attrs = {}
	local masked = text:gsub('([%w%._%-]+)%s*=%s*"([^"]*)"', function(key, value)
		attrs[key:lower()] = value
		return key .. '=""'
	end)
	for key, value in masked:gmatch('([%w%._%-]+)%s*=%s*([^%s]+)') do
		key = key:lower()
		if attrs[key] == nil then attrs[key] = value end
	end
	return attrs
end

local function unquote(value)
	value = util.trim(value)
	if #value >= 2 then
		local first, last = value:sub(1, 1), value:sub(-1)
		if (first == '"' and last == '"') or (first == "'" and last == "'") then
			return value:sub(2, -2)
		end
	end
	return value
end

local function header_value(value)
	return util.sanitize_line(value):gsub("|", "%%7C")
end

local function new_options()
	return { user_agent = nil, referrer = nil, headers = {}, extra = {} }
end

local function apply_option(options, raw_key, raw_value)
	raw_key = unquote(raw_key or "")
	raw_value = header_value(unquote(raw_value or ""))
	raw_key = raw_key:gsub("^%-%-", ""):gsub("^:", ""):lower()
	if raw_key == "" or raw_value == "" then return end

	if raw_key == "http-user-agent" or raw_key == "user-agent" then
		options.user_agent = raw_value
	elseif raw_key == "http-referrer" or raw_key == "http-referer" or raw_key == "referrer" then
		options.referrer = raw_value
	elseif raw_key == "http-origin" then
		options.headers[#options.headers + 1] = "Origin: " .. raw_value
	elseif raw_key == "http-cookie" then
		options.headers[#options.headers + 1] = "Cookie: " .. raw_value
	elseif raw_key == "http-header-fields" then
		options.headers[#options.headers + 1] = raw_value
	else
		options.extra[#options.extra + 1] = raw_key .. "=" .. raw_value
	end
end

local function apply_stream_headers(options, value)
	for pair in value:gmatch("[^&]+") do
		local key, header = pair:match("^%s*([^=]+)%s*=%s*(.*)$")
		if key and header then
			key, header = unquote(key), header_value(unquote(header))
			local lower = key:lower()
			if lower == "user-agent" then
				options.user_agent = header
			elseif lower == "referer" or lower == "referrer" then
				options.referrer = header
			else
				options.headers[#options.headers + 1] = key .. ": " .. header
			end
		end
	end
end

local function apply_kodiprop(options, payload)
	local key, value = payload:match("^%s*([^=]+)%s*=%s*(.*)$")
	if not key then return end
	key = key:gsub("^%-%-", ""):lower()
	value = util.trim(value)
	if value == "" then return end

	if key == "inputstream.adaptive.stream_headers"
		or key == "inputstream.adaptive.manifest_headers" then
		apply_stream_headers(options, value)
	elseif key == "http-user-agent" or key == "http-referrer" or key == "http-referer"
		or key == "http-origin" or key == "http-cookie" or key == "http-header-fields"
		or key == "user-agent" or key == "referrer" then
		apply_option(options, key, value)
	end
	-- Other inputstream.adaptive.* keys are Kodi-specific and are ignored.
end

local function build_play_url(url, options)
	local base, existing = util.split_options(url)
	base = base or url

	local list, seen = {}, {}
	for _, option in ipairs(existing or {}) do
		local key = option:match("^([^=]+)") or option
		seen[key:lower()] = true
		list[#list + 1] = option
	end

	local function add(key, value)
		if not value or value == "" then return end
		if seen[key:lower()] then return end
		seen[key:lower()] = true
		list[#list + 1] = key .. "=" .. value
	end

	add("user-agent", options.user_agent)
	add("referrer", options.referrer)
	if #options.headers > 0 then
		add("http-header-fields", table.concat(options.headers, ","))
	end
	for _, option in ipairs(options.extra) do
		local key = option:match("^([^=]+)") or option
		add(key, option:sub(#key + 2))
	end

	if #list == 0 then return base end
	return base .. "|" .. table.concat(list, "|")
end

local function split_name_url(line)
	local comma = line:find(",", 1, true)
	if not comma then return nil end
	local name = util.trim(line:sub(1, comma - 1))
	local url = util.trim(line:sub(comma + 1))
	if name == "" or url == "" or #name > 200 then return nil end
	if name:find("://", 1, true) then return nil end
	if not looks_like_path(url) then return nil end
	return name, url
end

local function after_tag(line, length)
	local rest = line:sub(length + 1)
	return rest:gsub("^%s*:%s*", "")
end

function M.parse(text, opts)
	opts = opts or {}
	local dedupe = opts.dedupe ~= false

	if type(text) ~= "string" or text == "" then
		return nil, "The playlist is empty."
	end

	-- UTF-8 BOM and CRLF from provider exports.
	text = text:gsub("^\239\187\191", "")
	text = text:gsub("\r\n", "\n"):gsub("\r", "\n")

	local channels = {}
	local seen = {}
	local duplicates = 0
	local warnings = 0
	local has_hls_tag = false
	local has_hls_manifest = false
	local playlist_name = ""

	local current_group = nil
	local options = new_options()
	local pending = nil

	local function add_channel(url, meta)
		url = util.trim(url)
		if url == "" then
			warnings = warnings + 1
			return
		end

		local attrs = meta and meta.attrs or {}
		local title = meta and meta.title or ""
		local group = normalize_group((attrs["group-title"]) or (meta and meta.group) or current_group)
		local tvg_id = util.trim(attrs["tvg-id"] or "")
		local tvg_name = util.trim(attrs["tvg-name"] or "")
		local logo = util.trim(attrs["tvg-logo"] or attrs["logo"] or "")

		local base = util.base_url(url)
		if base == "" then
			warnings = warnings + 1
			return
		end

		local name = util.sanitize_line(title)
		if name == "" then name = util.sanitize_line(tvg_name) end
		if name == "" then name = util.basename(base) end
		if name == "" then name = util.url_host(base) or "" end
		if name == "" then name = "Channel " .. tostring(#channels + 1) end

		local name_lower = util.lower_utf8(name)
		local canonical = util.canonical_url(base)
		local key
		if tvg_id ~= "" then
			key = "id:" .. tvg_id
		else
			key = "url:" .. canonical .. "\n" .. name_lower
		end

		if dedupe and seen[key] then
			duplicates = duplicates + 1
			local existing = seen[key]
			-- Prefer a real group over the Ungrouped fallback.
			if existing.group == UNGROUPED and group ~= UNGROUPED then
				existing.group = group
				existing.group_lower = util.lower_utf8(group)
				existing.search_text = util.lower_utf8(
					existing.name .. " " .. group .. " " .. (existing.tvg_name or "") .. " " .. (existing.tvg_id or "")
				)
			end
			return
		end

		if not dedupe and seen[key] then
			key = key .. "#" .. tostring(#channels + 1)
		end

		local channel = {
			key = key,
			index = #channels + 1,
			name = name,
			name_lower = name_lower,
			group = group,
			group_lower = util.lower_utf8(group),
			tvg_id = tvg_id,
			tvg_name = tvg_name,
			logo = logo,
			url = base,
			url_canonical = canonical,
			play_url = build_play_url(url, options),
			search_text = util.lower_utf8(
				name .. " " .. group .. " " .. tvg_name .. " " .. tvg_id
			),
		}

		seen[key] = channel
		channels[#channels + 1] = channel
	end

	local function consume(url, meta)
		add_channel(url, meta)
		options = new_options()
		pending = nil
	end

	for _, raw_line in ipairs((function()
		local lines = {}
		for line in (text .. "\n"):gmatch("(.-)\n") do
			lines[#lines + 1] = line
		end
		return lines
	end)()) do
		local line = util.trim(raw_line)

		if line == "" then
			-- Empty lines are common between entries; keep pending state.
		elseif line:sub(1, 1) == "#" then
			local upper = line:upper()
			if upper:sub(1, 7) == "#EXTINF" then
				-- A new EXTINF before a URL means the previous entry was
				-- malformed; count it and move on.
				if pending then warnings = warnings + 1 end
				local payload = after_tag(line, 7)
				local meta, title = split_extinf(payload)
				pending = {
					attrs = parse_attributes(meta),
					title = util.trim(title or ""),
					group = current_group,
				}
			elseif upper:sub(1, 7) == "#EXTGRP" then
				current_group = normalize_group(after_tag(line, 7))
				if pending then pending.group = current_group end
			elseif upper:sub(1, 9) == "#PLAYLIST" then
				local name = util.trim(after_tag(line, 9))
				if name ~= "" and playlist_name == "" then playlist_name = name end
			elseif upper:sub(1, 10) == "#EXTVLCOPT" then
				local payload = after_tag(line, 10)
				local key, value = payload:match("^%s*([^=]+)%s*=%s*(.*)$")
				if key then apply_option(options, key, value) end
			elseif upper:sub(1, 9) == "#KODIPROP" then
				apply_kodiprop(options, after_tag(line, 9))
			elseif upper:sub(1, 7) == "#EXT-X-" then
				has_hls_tag = true
				for _, marker in ipairs(HLS_MANIFEST_TAGS) do
					if upper:sub(1, #marker) == marker then
						has_hls_manifest = true
						break
					end
				end
			end
			-- #EXTM3U and unknown comments are intentionally ignored.
		else
			local name, url = split_name_url(line)
			if pending then
				consume(url or line, pending)
			elseif name and url then
				consume(url, { attrs = {}, title = name, group = current_group })
			elseif looks_like_path(line) then
				consume(line, nil)
			else
				warnings = warnings + 1
			end
		end
	end

	if pending then warnings = warnings + 1 end

	if has_hls_manifest then
		return nil, "This looks like an HLS media playlist, not an M3U channel list."
	end

	if #channels == 0 then
		if has_hls_tag then
			return nil, "This looks like an HLS media playlist, not an M3U channel list."
		end
		return nil, "No playable channels were found in the playlist."
	end

	-- Rebuild group counts from the final channel list (dedupe may have moved
	-- a channel from Ungrouped into a real group).
	local group_map, groups = {}, {}
	for _, channel in ipairs(channels) do
		local group = group_map[channel.group]
		if not group then
			group = { name = channel.group, name_lower = channel.group_lower, count = 0 }
			group_map[channel.group] = group
			groups[#groups + 1] = group
		end
		group.count = group.count + 1
	end
	table.sort(groups, function(a, b)
		if a.name == UNGROUPED then return false end
		if b.name == UNGROUPED then return true end
		if a.name_lower == b.name_lower then return a.name < b.name end
		return a.name_lower < b.name_lower
	end)

	return {
		name = playlist_name,
		channels = channels,
		groups = groups,
		duplicates = duplicates,
		warnings = warnings,
		has_hls_tag = has_hls_tag,
	}
end

return M
