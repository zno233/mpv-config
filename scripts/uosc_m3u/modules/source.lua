--[[
Playlist sources and fetching.

Three source kinds:
  http  - fetched with curl (async), cached on disk with TTL + stale fallback
  file  - read directly with io
  mpv   - build a pseudo playlist from whatever mpv already loaded

Configured sources use `名称=地址` entries separated by `|`; local files and
HTTP URLs share the same syntax. The module never opens the menu; it only
resolves a source and delivers parsed channel data (or a human-readable error)
through a callback.
]]

local mp, msg = mp, mp.msg
local utils = require "mp.utils"

local config = require "modules.config"
local playlist = require "modules.playlist"
local storage = require "modules.storage"
local util = require "modules.util"

local o = config.o
local M = {}

local curl_binary = nil

local function find_curl()
	if curl_binary then return curl_binary end
	if o.curl ~= "" then
		curl_binary = o.curl
		return curl_binary
	end
	for _, name in ipairs({ "curl", "curl.exe" }) do
		local ok, path = pcall(utils.find_executable, name)
		if ok and type(path) == "string" and path ~= "" then
			curl_binary = path
			return curl_binary
		end
	end
	curl_binary = "curl"
	return curl_binary
end

local function parse_text(text)
	local ok, parsed, err = pcall(playlist.parse, text, { dedupe = o.dedupe })
	if not ok then
		return nil, "Could not parse the playlist: " .. tostring(parsed)
	end
	return parsed, err
end

local function auto_name(kind, location)
	if kind == "mpv" then return "mpv playlist" end
	if kind == "http" then
		return util.url_host(location) or util.basename(location) or "M3U"
	end
	local name = util.basename(location)
	if name ~= "" then return util.truncate_utf8(name, 60) end
	return "local playlist"
end

local function make_source(value, label)
	value = util.trim(value)
	label = util.trim(label or "")
	if value == "" then return nil end

	local kind, location
	local lower = value:lower()
	if lower == "mpv" then
		kind, location = "mpv", ""
	elseif util.is_http_url(value) then
		kind, location = "http", value
	else
		kind = "file"
		location = storage.resolve_local_path(value) or value
	end

	local source = {
		kind = kind,
		location = location,
		label = label ~= "" and label or nil,
	}
	source.name = source.label or auto_name(kind, location)
	if kind == "mpv" then
		source.hint = "mpv playlist"
	elseif kind == "http" then
		source.hint = util.display_url(location)
	else
		local name = util.basename(location)
		source.hint = "local · " .. (name ~= "" and name or "playlist")
	end
	return source
end

local configured_cache = nil

-- A label is only valid when the right-hand side looks like a real source.
-- This keeps `https://host/path?query=value` from being mistaken for `label=url`.
local function looks_like_source(value)
	value = util.trim(value)
	return value ~= ""
		and (value:lower() == "mpv"
			or util.is_http_url(value)
			or value:lower():match("^file://") ~= nil
			or value:sub(1, 1) == "/"
			or value:sub(1, 2) == "~/"
			or value:sub(1, 2) == "./"
			or value:sub(1, 3) == "../"
			or value:match("^%a:[/\\]") ~= nil
			or util.is_m3u_path(value))
end

local function parse_entry(entry)
	entry = util.trim(entry)
	if entry == "" then return nil end

	local label, target = entry:match("^(.-)=(.+)$")
	if label then
		label, target = util.trim(label), util.trim(target)
		if label ~= ""
			and not label:find("[/\\]")
			and not label:find("://", 1, true)
			and looks_like_source(target)
		then
			return make_source(target, label)
		end
	end
	return make_source(entry)
end

-- Configured sources, in menu order. `sources` is a `|`-separated list of
-- URLs or local paths; an entry may be `名称=URL` to give it a short label.
-- Local files and HTTP URLs use the same syntax.
function M.configured_sources()
	if configured_cache then return configured_cache end

	local sources = {}
	local raw = util.trim(o.sources)
	if raw ~= "" then
		for entry in raw:gmatch("[^|]+") do
			local source = parse_entry(entry)
			if source then sources[#sources + 1] = source end
		end
	end

	configured_cache = sources
	return configured_cache
end

function M.index_of(sources, source)
	if not sources or not source then return nil end
	for i, candidate in ipairs(sources) do
		if candidate.kind == source.kind and candidate.location == source.location then
			return i
		end
	end
	return nil
end

local function from_mpv_playlist()
	local items = mp.get_property_native("playlist") or {}
	local lines = { "#EXTM3U" }
	for _, item in ipairs(items) do
		local filename = item.filename
		if type(filename) == "string" and filename ~= "" and filename:sub(1, 1) ~= "#" then
			local title = util.sanitize_line(item.title or "")
			if title ~= "" then
				lines[#lines + 1] = "#EXTINF:-1," .. title
			end
			lines[#lines + 1] = filename
		end
	end
	if #lines == 1 then
		return nil, "No playlist is loaded in mpv."
	end
	return table.concat(lines, "\n")
end

local function fetch_http(location, opts, callback)
	local generation = opts.generation

	local function cancelled()
		return opts.is_cancelled and opts.is_cancelled()
	end

	local function deliver(text, meta)
		if cancelled() then return end
		local parsed, err = parse_text(text)
		if not parsed then
			callback(false, nil, err, meta)
			return
		end
		if meta and meta.from_network then
			storage.write_cache(location, text)
		end
		callback(true, parsed, nil, meta)
	end

	local function stale_fallback(reason)
		local text = storage.read_stale_cache(location)
		if not text then return false end
		msg.warn("uosc_m3u: network fetch failed (" .. tostring(reason) .. "); using cached playlist")
		deliver(text, { stale = true, reason = reason })
		return true
	end

	if not opts.force then
		local cached = storage.read_fresh_cache(location)
		if cached then
			local parsed, err = parse_text(cached)
			if parsed then
				callback(true, parsed, nil, { cached = true })
				return
			end
			msg.warn("uosc_m3u: cached playlist is unreadable, refetching: " .. tostring(err))
		end
	end

	local args = {
		find_curl(),
		"--silent",
		"--show-error",
		"--location",
		"--max-redirs", "10",
		"--compressed",
		"--connect-timeout", tostring(o.connect_timeout),
		"--max-time", tostring(o.max_time),
		"--max-filesize", tostring(o.max_bytes),
		"--output", "-",
		"--write-out", "\n__M3U_STATUS__:%{http_code}",
	}
	if o.user_agent ~= "" then
		args[#args + 1] = "--user-agent"
		args[#args + 1] = o.user_agent
	end
	args[#args + 1] = "--url"
	args[#args + 1] = location

	if cancelled() then return end

	local callback_fn = function(success, result, error)
		if cancelled() then return end

		if not success or type(result) ~= "table" then
			local reason = tostring(error or (result and result.error) or "curl failed")
			if not stale_fallback(reason) then
				callback(false, nil, "Could not fetch the playlist from " .. (util.url_host(location) or "the server") .. ": " .. reason)
			end
			return
		end

		local output = result.stdout or ""
		local stderr = util.trim(result.stderr or "")
		local body, status = output:match("^(.-)\n__M3U_STATUS__:(%d+)%s*$")
		if not body then
			body = output
			status = nil
		end
		local code = tonumber(status)

		if (result.status or 0) ~= 0 and body == "" then
			local reason = stderr ~= "" and stderr or ("curl exited with " .. tostring(result.status))
			if not stale_fallback(reason) then
				callback(false, nil, reason)
			end
			return
		end

		if code and code >= 400 then
			local reason = "HTTP " .. tostring(code)
			if not stale_fallback(reason) then
				callback(false, nil, "The server returned " .. reason .. " for the playlist.")
			end
			return
		end

		if body == "" then
			if not stale_fallback("empty response") then
				callback(false, nil, "The server returned an empty playlist.")
			end
			return
		end

		if #body > o.max_bytes then
			local reason = "playlist larger than " .. tostring(o.max_bytes) .. " bytes"
			if not stale_fallback(reason) then
				callback(false, nil, "The playlist is too large (limit: " .. tostring(o.max_bytes) .. " bytes).")
			end
			return
		end

		local parsed, err = parse_text(body)
		if not parsed then
			if not stale_fallback(err) then
				callback(false, nil, err)
			end
			return
		end

		storage.write_cache(location, body)
		callback(true, parsed, nil, { from_network = true })
	end

	local ok, handle = pcall(mp.command_native_async, {
		name = "subprocess",
		args = args,
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
	}, callback_fn)

	if not ok then
		local reason = tostring(handle)
		if not stale_fallback(reason) then
			callback(false, nil, "Could not run curl: " .. reason)
		end
		return
	end
	if handle and opts.on_handle then opts.on_handle(handle) end
end

-- Resolve a source without touching the network. An explicit override (the
-- `open` message) wins, then an externally loaded .m3u/.m3u8, then the first
-- configured source, then the expanded mpv playlist as a last resort.
function M.resolve(override)
	local value = util.trim(override)
	if value ~= "" then return parse_entry(value) end

	-- mpv expands a loaded .m3u into playlist entries and drops group/logo
	-- metadata. `playlist-path` still points at the original file, which is
	-- a much richer source when the browser is opened manually.
	local playlist_path = mp.get_property("playlist-path")
	if util.is_m3u_path(playlist_path) then
		return make_source(playlist_path)
	end

	local configured = M.configured_sources()
	if #configured > 0 then return configured[1] end

	local items = mp.get_property_native("playlist") or {}
	if #items > 0 then
		return make_source("mpv")
	end

	return nil
end

function M.display_name(source)
	if not source then return "" end
	return source.name or auto_name(source.kind, source.location)
end

function M.load(source, opts, callback)
	opts = opts or {}

	if source.kind == "http" then
		fetch_http(source.location, opts, callback)
		return
	end

	if opts.is_cancelled and opts.is_cancelled() then return end

	local text, err
	if source.kind == "mpv" then
		text, err = from_mpv_playlist()
		if not text then
			callback(false, nil, err)
			return
		end
	else
		text = storage.read_text(source.location)
		if not text or text == "" then
			callback(false, nil, "Could not read the playlist file: " .. tostring(source.location))
			return
		end
	end

	local parsed, parse_error = parse_text(text)
	if not parsed then
		callback(false, nil, parse_error)
		return
	end
	callback(true, parsed, nil, {})
end

return M
