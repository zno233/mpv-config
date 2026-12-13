--[[
Configuration loading and validation for uosc_m3u.

Values are read from script-opts/uosc_m3u.conf (or --script-opts). Everything
that can be clamped is clamped here so the rest of the script can trust
config.o.
]]

local mp, msg = mp, mp.msg
local options = require "mp.options"

local M = {}

M.o = {
	sources = "",
	autostart = false,
	key = "ctrl+t",

	curl = "",
	user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
	connect_timeout = 10,
	max_time = 30,
	max_bytes = 16777216,

	cache = true,
	cache_ttl = 21600,
	cache_dir = "~~/_cache/uosc_m3u",
	favorites_file = "~~/files/m3u-favorites.json",

	default_view = "auto",
	groups_threshold = 40,
	max_items = 2000,
	dedupe = true,

	keep_open = false,
	play_view = true,
	fade = false,
	fade_brightness = -70,
}

options.read_options(M.o, "uosc_m3u")

local o = M.o

local function warn(message)
	msg.warn(message)
end

local function trim(value)
	return (value or ""):match("^%s*(.-)%s*$") or ""
end

o.sources = trim(o.sources)
o.curl = trim(o.curl)
o.user_agent = trim(o.user_agent)
o.key = trim(o.key)
o.cache_dir = trim(o.cache_dir)
o.favorites_file = trim(o.favorites_file)

local function number(value, default)
	value = tonumber(value)
	if value == nil then return default end
	return value
end

o.connect_timeout = math.max(1, math.min(120, number(o.connect_timeout, 10)))
o.max_time = math.max(1, math.min(600, number(o.max_time, 30)))
o.max_bytes = math.max(1024, math.min(268435456, number(o.max_bytes, 16777216)))
o.cache_ttl = math.max(0, number(o.cache_ttl, 21600))
o.groups_threshold = math.max(0, math.min(100000, number(o.groups_threshold, 40)))
o.max_items = math.max(0, math.min(100000, number(o.max_items, 2000)))
o.fade_brightness = math.max(-100, math.min(0, number(o.fade_brightness, -70)))

if not o.cache_dir or o.cache_dir == "" then
	o.cache_dir = "~~/_cache/uosc_m3u"
	warn("uosc_m3u: cache_dir is empty, using " .. o.cache_dir)
end

if not o.favorites_file or o.favorites_file == "" then
	o.favorites_file = "~~/files/m3u-favorites.json"
end

o.default_view = (o.default_view or "auto"):lower()
if o.default_view ~= "auto" and o.default_view ~= "all" and o.default_view ~= "groups" then
	warn("uosc_m3u: invalid default_view '" .. tostring(o.default_view) .. "', using auto")
	o.default_view = "auto"
end

-- The parser / menu layer deliberately receives booleans, not strings.
o.autostart = o.autostart == true
o.cache = o.cache == true
o.dedupe = o.dedupe == true
o.keep_open = o.keep_open == true
o.play_view = o.play_view == true
o.fade = o.fade == true

return M
