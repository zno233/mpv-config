--[[
Small, dependency-free helpers shared by the M3U modules.

Keeping these in one place makes the parser and the menu code easier to test
without dragging the whole script (or mpv's API) into every module.
]]

local M = {}

function M.trim(value)
	if type(value) ~= "string" then return "" end
	return value:match("^%s*(.-)%s*$") or ""
end

function M.is_empty(value)
	return M.trim(value) == ""
end

function M.sanitize_line(value)
	if type(value) ~= "string" then return "" end
	return (value:gsub("[\r\n]+", " "):match("^%s*(.-)%s*$")) or ""
end

function M.clamp(value, minimum, maximum)
	if value < minimum then return minimum end
	if value > maximum then return maximum end
	return value
end

-- UTF-8 ---------------------------------------------------------------------

local function encode_utf8(code)
	if code < 0x80 then
		return string.char(code)
	elseif code < 0x800 then
		return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
	elseif code < 0x10000 then
		return string.char(
			0xE0 + math.floor(code / 0x1000),
			0x80 + math.floor(code / 0x40) % 0x40,
			0x80 + code % 0x40
		)
	end
	return string.char(
		0xF0 + math.floor(code / 0x40000),
		0x80 + math.floor(code / 0x1000) % 0x40,
		0x80 + math.floor(code / 0x40) % 0x40,
		0x80 + code % 0x40
	)
end

local lower_map = {}

local function add_lower_range(first, last, offset, skip)
	for code = first, last do
		if code ~= skip then
			lower_map[encode_utf8(code)] = encode_utf8(code + offset)
		end
	end
end

-- ASCII
add_lower_range(0x41, 0x5A, 0x20)
-- Latin-1 (the 0xD7 multiplication sign has no lowercase form)
add_lower_range(0xC0, 0xDE, 0x20, 0xD7)
-- Greek
add_lower_range(0x391, 0x3A9, 0x20, 0x3A2)
-- Cyrillic
add_lower_range(0x410, 0x42F, 0x20)
add_lower_range(0x400, 0x40F, 0x50)
lower_map[encode_utf8(0x490)] = encode_utf8(0x491) -- Ґ
lower_map[encode_utf8(0x48A)] = encode_utf8(0x48B) -- Һ

local UTF8_CHAR = "[\1-\127\192-\247][\128-\191]*"

-- Lowercase a UTF-8 string without external libraries. Unknown characters are
-- passed through unchanged, which is fine for substring search.
function M.lower_utf8(value)
	if type(value) ~= "string" or value == "" then return value or "" end
	return (value:gsub(UTF8_CHAR, function(char)
		return lower_map[char] or char
	end))
end

-- Cut a string after `max_chars` UTF-8 codepoints and append an ellipsis.
function M.truncate_utf8(value, max_chars)
	if type(value) ~= "string" or max_chars <= 0 then return "" end
	local count, finish = 0, 0
	for char in value:gmatch(UTF8_CHAR) do
		count = count + 1
		if count > max_chars then
			return value:sub(1, finish) .. "…"
		end
		finish = finish + #char
	end
	return value
end

-- URLs / paths --------------------------------------------------------------

function M.is_http_url(value)
	return type(value) == "string" and value:match("^[Hh][Tt][Tt][Pp][Ss]?://") ~= nil
end

-- True for .m3u / .m3u8 paths, including URLs with a query string.
function M.is_m3u_path(value)
	if type(value) ~= "string" then return false end
	local path = value:gsub("[?#].*$", "")
	return path:lower():match("%.m3u8?$") ~= nil
end

function M.url_host(value)
	return type(value) == "string" and value:match("^%a[%w+.-]*://([^/]+)") or nil
end

-- Safe label for menus and logs. Never show userinfo, query strings or
-- fragments: M3U source URLs commonly carry tokens or account credentials
-- there. Local paths are reduced to their file name for the same reason.
function M.display_url(value)
	if type(value) ~= "string" or value == "" then return "" end
	local scheme, rest = value:match("^(%a[%w+.-]*)://(.+)$")
	if not scheme then
		local name = M.basename(value)
		return name ~= "" and name or value
	end
	local authority = rest:match("^([^/]+)") or rest
	authority = authority:gsub("^[^@]*@", "")
	return scheme .. "://" .. authority
end

function M.basename(value)
	if type(value) ~= "string" then return "" end
	local name = value:match("([^/\\]+)$") or value
	name = name:gsub("[?#].*$", "")
	name = name:gsub("%.[%w]+$", "")
	return M.trim(name)
end

-- Strip mpv's per-URL options (`|user-agent=...`). Everything after the
-- first pipe is an option list, never part of the URL itself.
function M.base_url(value)
	if type(value) ~= "string" then return "" end
	return M.trim((value:match("^(.-)|") or value))
end

function M.canonical_url(value)
	local base = M.base_url(value)
	if base == "" then return "" end
	local scheme, rest = base:match("^(%a[%w+.-]*)://(.*)$")
	if not scheme then return M.lower_utf8(base) end
	local host, path = rest:match("^([^/]+)(.*)$")
	if not host then return M.lower_utf8(base) end
	host = M.lower_utf8(host)
	path = path or ""
	if path == "/" then path = "" end
	return M.lower_utf8(scheme) .. "://" .. host .. path
end

function M.split_options(value)
	if type(value) ~= "string" then return "", nil end
	local base, options = value:match("^(.-)|(.*)$")
	if not base then return value, nil end
	local list = {}
	for option in options:gmatch("[^|]+") do
		list[#list + 1] = option
	end
	return base, list
end

-- Format an integer with thousands separators (for menu footnotes).
function M.format_count(value)
	local text = tostring(math.floor(tonumber(value) or 0))
	text = text:reverse():gsub("(%d%d%d)", "%1,"):reverse()
	text = text:gsub("^,", "")
	return text
end

-- Stable, non-cryptographic hash. Used for cache file names only.
function M.hash(value)
	local hash = 5381
	for i = 1, #value do
		hash = (hash * 33 + value:byte(i)) % 4294967296
	end
	local first = string.format("%08x", hash)
	hash = 52711
	for i = #value, 1, -1 do
		hash = (hash * 33 + value:byte(i)) % 4294967296
	end
	return first .. string.format("%08x", hash)
end

return M
