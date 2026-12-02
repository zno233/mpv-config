--[[
Configuration for uosc_webdav_loader.

Reads script-opts/uosc_webdav_loader.conf and validates the WebDAV URL.
]]

local mp = require "mp"
local msg = require "mp.msg"
local options = require "mp.options"

local url = require "modules.url"

local M = {}

local o = {
    url = "",
    user = "",
    pass = "",
    key = "ctrl+w",
    max_depth = 6,
    extensions = "mkv,mp4,avi,mov,webm,ts,m2ts,flv,wmv,mp3,flac,aac,ogg,m4a,wav,m3u8",
    curl = "", -- empty = auto-detect curl / curl.exe
    connect_timeout = 10,
    max_time = 30,
    max_concurrent = 4,
    cache_ttl = 300, -- seconds; 0 disables memory and disk cache
    cache_dir = "~~/_cache/uosc_webdav_loader",
    temp_dir = "", -- empty = <cache_dir>/tmp
    cache_max_files = 1000, -- oldest cache entries pruned above this; 0 = no limit
    remember_last_dir = true,
    max_folders = 5000,
    max_items = 5000, -- 0 = unlimited; keeps huge libraries responsive
    append_mode = "append", -- append | append-play
    play_directory = true, -- replace playlist with the current file list
}

options.read_options(o, "uosc_webdav_loader")


-- Clamp numeric options to sane ranges. Bad values here are dangerous:
-- max_concurrent=0 deadlocks the scan scheduler (menu stuck on "loading"),
-- max_folders=0 fails every scan instantly, and a negative timeout is
-- rejected by curl. Warn when a configured value had to be corrected.
local function clamp_number(name, minimum, fallback)
    local value = tonumber(o[name])

    if value == nil then
        msg.warn(string.format("Invalid '%s'; using %d", name, fallback))
        o[name] = fallback
        return
    end

    local clamped = url.clamp(value, minimum, math.huge, fallback)

    if clamped ~= value then
        msg.warn(string.format(
            "'%s'=%s out of range; using %d",
            name,
            tostring(value),
            clamped
        ))
        o[name] = clamped
    end
end

clamp_number("connect_timeout", 1, 10)
clamp_number("max_time", 1, 30)
clamp_number("max_concurrent", 1, 4)
clamp_number("cache_ttl", 0, 300)
clamp_number("cache_max_files", 0, 1000)
clamp_number("max_depth", 0, 6)
clamp_number("max_folders", 1, 5000)
clamp_number("max_items", 0, 5000)

if o.append_mode ~= "append" and o.append_mode ~= "append-play" then
    msg.warn(string.format(
        "Invalid 'append_mode'=%s; using 'append'",
        tostring(o.append_mode)
    ))
    o.append_mode = "append"
end


local function configuration_error()
    local url_value = url.trim(o.url)

    if url_value == "" then
        return "Set 'url' in script-opts/uosc_webdav_loader.conf"
    end

    if not url_value:lower():match("^https?://") then
        return "Invalid 'url': it must start with http:// or https://"
    end

    if o.pass ~= "" and o.user == "" then
        return "Set 'user' when 'pass' is configured"
    end

    if o.user == "your-email@example.com" or o.pass == "your-password-or-token" then
        return "Replace the example credentials in uosc_webdav_loader.conf"
    end

    return nil
end


M.o = o
M.configuration_error = configuration_error

return M
