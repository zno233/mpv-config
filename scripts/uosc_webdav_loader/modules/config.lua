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
    max_concurrent = 8,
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
-- max_concurrent=0 stalls recursive scan batches (menu stuck on "loading"),
-- max_folders=0 fails every scan instantly, and a negative timeout is
-- rejected by curl. Warn when a configured value had to be corrected.
local function clamp_number(name, minimum, fallback, maximum)
    local value = tonumber(o[name])

    if value == nil or value ~= value then
        msg.warn(string.format("Invalid '%s'; using %s", name, tostring(fallback)))
        o[name] = fallback
        return
    end

    local clamped = url.clamp(value, minimum, maximum or math.huge, fallback)

    if clamped ~= value then
        msg.warn(string.format(
            "'%s'=%s out of range; using %s",
            name,
            tostring(value),
            tostring(clamped)
        ))
        o[name] = clamped
    end
end

clamp_number("connect_timeout", 1, 10, 3600)
clamp_number("max_time", 1, 30, 3600)
clamp_number("max_concurrent", 1, 8, 64)
clamp_number("cache_ttl", 0, 300, 31536000)
clamp_number("cache_max_files", 0, 1000, 1000000)
clamp_number("max_depth", 0, 6, 64)
clamp_number("max_folders", 1, 5000, 1000000)
clamp_number("max_items", 0, 5000, 1000000)

if o.append_mode ~= "append" and o.append_mode ~= "append-play" then
    msg.warn(string.format(
        "Invalid 'append_mode'=%s; using 'append'",
        tostring(o.append_mode)
    ))
    o.append_mode = "append"
end


-- Subtitle extensions to recognize in folder listings. Follow mpv's own
-- `sub-auto-exts` option so customized subtitle formats work automatically.
local DEFAULT_SUBTITLE_EXTENSIONS = {
    "ass", "idx", "lrc", "mks", "pgs", "rt", "sbv", "scc", "smi", "srt",
    "srv3", "ssa", "sub", "sup", "utf", "utf-8", "utf8", "vtt", "ytt",
}

-- Read mpv runtime options so customized subtitle formats/slang work without
-- duplicating the options/ fallback parsing in each module.
local function read_string_option(name, fallback)
    local ok, value = pcall(mp.get_property, "options/" .. name)

    if not ok or type(value) ~= "string" then
        ok, value = pcall(mp.get_property, name)
    end

    if ok and type(value) == "string" then
        return value
    end

    return fallback
end


local function read_list_option(name)
    local ok, value = pcall(
        mp.get_property_native,
        "options/" .. name
    )

    if not ok or value == nil then
        ok, value = pcall(mp.get_property, name)
    end

    local result = {}

    if ok and type(value) == "table" then
        for _, item in ipairs(value) do
            result[#result + 1] = url.trim(tostring(item))
        end
    elseif ok and type(value) == "string" then
        for item in value:gmatch("[^,]+") do
            result[#result + 1] = url.trim(item)
        end
    end

    return result
end


local function read_subtitle_extensions()
    local extensions = read_list_option("sub-auto-exts")

    if #extensions == 0 then
        for _, extension in ipairs(DEFAULT_SUBTITLE_EXTENSIONS) do
            extensions[#extensions + 1] = extension
        end
    end

    return extensions
end


local subtitle_extension_set = {}


local function refresh_subtitle_extensions()
    local refreshed = {}

    for _, extension in ipairs(read_subtitle_extensions()) do
        extension = url.trim(extension):lower()

        if extension ~= "" then
            refreshed[extension] = true
        end
    end

    subtitle_extension_set = refreshed
end


refresh_subtitle_extensions()


local function is_subtitle_extension(extension)
    return subtitle_extension_set[
        tostring(extension or ""):lower()
    ] == true
end


local function configuration_error()
    local url_value = url.trim(o.url)

    if url_value == "" then
        return "Set 'url' in script-opts/uosc_webdav_loader.conf"
    end

    if not url_value:lower():match("^https?://")
        or not url.normalize_folder_url(url_value)
    then
        return "Invalid 'url': it must be an http(s) URL with a host"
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
M.is_subtitle_extension = is_subtitle_extension
M.refresh_subtitle_extensions = refresh_subtitle_extensions
M.read_string_option = read_string_option
M.read_list_option = read_list_option

return M
