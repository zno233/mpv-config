-- uosc_webdav_loader.lua
-- Interactive WebDAV browser for mpv, rendered with uosc menus.
--
-- A rewrite of https://github.com/Lunedor/mpv-webdav-loader with:
--   * uosc Menu API integration (no hand-rolled OSD UI / key stealing)
--   * lazy per-directory loading; recursive scans are always manual
--   * recursive filename search with a uosc palette search field
--   * minimal PROPFIND properties instead of fetching every dead property
--   * asynchronous, concurrency-limited, cancellable folder scans
--   * folder listing cache with in-session reuse
--   * safer WebDAV XML / URL parsing (namespaces, entities, relative href)
--   * playlist-aware "[added]" state (survives external playlist changes)
--   * per-item action buttons: play, queue, select
--   * cross-platform curl detection
--
-- Install:
--   scripts/uosc_webdav_loader.lua
--
-- Configure:
--   script-opts/uosc_webdav_loader.conf
--
-- Default key: ctrl+w. The uosc main menu entry can be added in input.conf:
--   #  script-message-to uosc_webdav_loader open  #! Load > WebDAV browser
--
-- Requires uosc (https://github.com/tomasklaen/uosc) and curl on PATH.

local mp = require "mp"
local msg = require "mp.msg"
local options = require "mp.options"
local utils = require "mp.utils"

local script_name = mp.get_script_name()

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

----------------------------------------------------------------------
-- Small helpers
----------------------------------------------------------------------

local function trim(value)
    return ((value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end


local function clamp(value, minimum, maximum, fallback)
    value = tonumber(value) or fallback
    if value < minimum then return minimum end
    if value > maximum then return maximum end
    return value
end


local function utf8_char(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(
            0xC0 + math.floor(code / 0x40),
            0x80 + (code % 0x40)
        )
    elseif code < 0x10000 then
        return string.char(
            0xE0 + math.floor(code / 0x1000),
            0x80 + (math.floor(code / 0x40) % 0x40),
            0x80 + (code % 0x40)
        )
    elseif code <= 0x10FFFF then
        return string.char(
            0xF0 + math.floor(code / 0x40000),
            0x80 + (math.floor(code / 0x1000) % 0x40),
            0x80 + (math.floor(code / 0x40) % 0x40),
            0x80 + (code % 0x40)
        )
    end

    return "?"
end


local XML_ENTITIES = {
    amp = "&",
    lt = "<",
    gt = ">",
    quot = '"',
    apos = "'",
}


local function decode_xml(value)
    value = value or ""
    value = value:gsub("<!%[CDATA%[(.-)%]%]>", "%1")
    value = value:gsub("&(#?[%w]+);", function(entity)
        if entity:sub(1, 1) == "#" then
            local number = entity:sub(2)
            local code

            if number:sub(1, 1):lower() == "x" then
                code = tonumber(number:sub(2), 16)
            else
                code = tonumber(number, 10)
            end

            if code and code > 0 and code <= 0x10FFFF then
                return utf8_char(code)
            end
        else
            local decoded = XML_ENTITIES[entity]

            if decoded then
                return decoded
            end
        end

        return "&" .. entity .. ";"
    end)

    return value
end


local function percent_decode(value)
    return ((value or ""):gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end


local function url_encode_component(value)
    return ((value or ""):gsub("[^%w%-%._%~]", function(character)
        return string.format("%%%02X", string.byte(character))
    end))
end


local function strip_query(value)
    return ((value or ""):gsub("[?#].*$", ""))
end


local function url_path(url)
    url = url or ""
    local path = url:match("^https?://[^/]*(/.*)$")

    if not path then
        if url:sub(1, 1) == "/" then
            path = url
        else
            return ""
        end
    end

    return strip_query(path)
end


local function strip_userinfo(url)
    return ((url or ""):gsub("^(https?://)[^/]*@", "%1"))
end


local function canonical_url(url)
    url = strip_userinfo(trim(url))
    url = strip_query(url)
    url = url:gsub("/+$", "")

    local scheme, rest = url:match("^(https?://)(.+)$")

    if scheme then
        local authority, path = rest:match("^([^/]+)(/.*)$")

        if authority then
            url = scheme:lower() .. authority:lower() .. path
        end
    end

    -- Normalize percent-escape hex case for stable cache/comparison keys.
    return (url:gsub("%%(%x%x)", function(hex)
        return "%" .. hex:upper()
    end))
end


local function same_url(left, right)
    return canonical_url(left) == canonical_url(right)
end


local function normalize_folder_url(url)
    url = trim(url)

    if url == "" then
        return nil
    end

    url = url:gsub("#.*$", "")

    if not url:match("^https?://") then
        return nil
    end

    return (url:gsub("/+$", "")) .. "/"
end


local function parent_folder_url(url)
    local canonical = canonical_url(url)
    local scheme, authority, path = canonical:match("^(https?://)([^/]+)(/.*)$")

    if not scheme then
        return nil
    end

    path = path:gsub("/+$", "")

    local parent = path:match("^(.*)/[^/]*$")

    if not parent or parent == "" then
        parent = "/"
    end

    return scheme .. authority .. parent .. "/"
end


local function is_within_root(url, root)
    local target = canonical_url(url) .. "/"
    local base = canonical_url(root) .. "/"

    return target:sub(1, #base) == base
end


local function url_join(base, href)
    href = trim(href)

    if href == "" then
        return base
    end

    if href:match("^[%a][%w+.-]*://") then
        return href
    end

    local scheme, authority, base_path = base:match("^(https?://)([^/]+)(/.*)$")

    if not scheme then
        return href
    end

    if href:sub(1, 2) == "//" then
        return scheme:sub(1, -3) .. href
    end

    if href:sub(1, 1) == "/" then
        return scheme .. authority .. href
    end

    local directory = base_path:match("^(.*/)") or "/"

    return scheme .. authority .. directory .. href
end


local function filename_from_url(url)
    local path = url_path(url)
    local name = path:match("([^/]+)/*$")

    if not name or name == "" then
        name = path
    end

    return percent_decode(name)
end


-- Zero-pad digit runs so "Episode 2" sorts before "Episode 10" without
-- reparsing names on every comparison. Non-ASCII text still follows byte order;
-- locale-aware pinyin sorting would be too costly for large directories.
local function natural_sort_key(value)
    local text = (value or ""):lower()
    local result = {}
    local index = 1

    while index <= #text do
        local start, finish = text:find("%d+", index)

        if not start then
            result[#result + 1] = text:sub(index)
            break
        end

        if start > index then
            result[#result + 1] = text:sub(index, start - 1)
        end

        local digits = text:sub(start, finish):gsub("^0+", "")

        if digits == "" then
            digits = "0"
        end

        if #digits < 18 then
            digits = string.rep("0", 18 - #digits) .. digits
        end

        result[#result + 1] = digits
        index = finish + 1
    end

    return table.concat(result)
end


local function get_extension(url)
    local name = filename_from_url(url)
    local extension = name:match("%.([%w_%-]+)$")

    return extension and extension:lower() or ""
end


local function with_auth(url)
    if o.user == "" or not url then
        return url
    end

    local scheme, rest = url:match("^(https?://)(.+)$")

    if not scheme then
        return url
    end

    local authority = rest:match("^[^/]+") or ""

    if authority:find("@", 1, true) then
        return url
    end

    -- Never forward credentials to a URL outside the configured WebDAV root.
    if not is_within_root(url, o.url) then
        return url
    end

    return scheme
        .. url_encode_component(o.user)
        .. ":"
        .. url_encode_component(o.pass)
        .. "@"
        .. rest
end


local function truncated_utf8(value, max_characters)
    value = value or ""

    if max_characters <= 0 or #value == 0 then
        return value
    end

    local characters = 0
    local index = 1
    local length = #value

    while index <= length do
        local byte = value:byte(index)

        if byte < 0x80 then
            index = index + 1
        elseif byte < 0xE0 then
            index = index + 2
        elseif byte < 0xF0 then
            index = index + 3
        else
            index = index + 4
        end

        characters = characters + 1

        if characters >= max_characters then
            if index <= length then
                return value:sub(1, index - 1) .. "…"
            end

            return value:sub(1, index - 1)
        end
    end

    return value
end


local function display_path(url)
    local path = percent_decode(url_path(url))
    local segments = {}

    for segment in path:gmatch("[^/]+") do
        segments[#segments + 1] = segment
    end

    if #segments == 0 then
        return "/"
    end

    if #segments <= 2 then
        return "/" .. table.concat(segments, "/")
    end

    return "…/" .. segments[#segments - 1] .. "/" .. segments[#segments]
end


local function format_size(size)
    size = tonumber(size)

    if not size or size < 0 then
        return nil
    end

    local units = { "B", "KB", "MB", "GB", "TB" }
    local unit = 1
    local value = size

    while value >= 1024 and unit < #units do
        value = value / 1024
        unit = unit + 1
    end

    if unit == 1 then
        return string.format("%d B", value)
    end

    return string.format("%.1f %s", value, units[unit])
end


local function format_date(value)
    local date = (value or ""):match("^(%d%d%d%d%-%d%d%-%d%d)")

    return date
end


local function osd(text, duration)
    mp.osd_message(text, duration or 4)
end


local function notify(text, duration)
    osd(text, duration or 3)
    msg.info(text)
end

----------------------------------------------------------------------
-- Configuration / extension set
----------------------------------------------------------------------

local ext_set = {}
local ext_set_empty = true

for extension in (o.extensions or ""):gmatch("[^,]+") do
    extension = trim(extension):lower()

    if extension ~= "" then
        ext_set[extension] = true
        ext_set_empty = false
    end
end


o.max_depth = clamp(o.max_depth, 0, 64, 6)
o.connect_timeout = clamp(o.connect_timeout, 1, 120, 10)
o.max_time = clamp(o.max_time, 1, 600, 30)
o.max_concurrent = math.floor(clamp(o.max_concurrent, 1, 32, 4))
o.cache_ttl = clamp(o.cache_ttl, 0, 86400, 300)
o.cache_max_files = math.floor(clamp(o.cache_max_files, 0, 1000000, 1000))
o.max_folders = math.floor(clamp(o.max_folders, 1, 1000000, 5000))
o.max_items = math.floor(clamp(o.max_items, 0, 1000000, 5000))

if o.append_mode ~= "append-play" then
    o.append_mode = "append"
end


local is_windows = package.config:sub(1, 1) == "\\"
local curl_binary = trim(o.curl)

if curl_binary == "" then
    curl_binary = is_windows and "curl.exe" or "curl"
end


local function configuration_error()
    if trim(o.url) == "" then
        return "Set 'url' in script-opts/uosc_webdav_loader.conf"
    end

    if not o.url:match("^https?://") then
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

----------------------------------------------------------------------
-- Cache / state paths
----------------------------------------------------------------------

local function expand_path(path)
    path = trim(path)

    if path == "" then
        return nil
    end

    local ok, expanded = pcall(mp.command_native, { "expand-path", path })

    if ok and type(expanded) == "string" and trim(expanded) ~= "" then
        return trim(expanded)
    end

    if path:sub(1, 2) == "~~" then
        msg.warn("Could not expand cache path: " .. path)
        return nil
    end

    return path
end


local function is_absolute_path(path)
    return path:sub(1, 1) == "/"
        or path:match("^%a:[/\\]") ~= nil
        or path:sub(1, 2) == "\\\\"
end


local function read_text_file(path)
    local file = io.open(path, "rb")

    if not file then
        return nil
    end

    local content = file:read("*a")
    file:close()
    return content
end


local function write_text_file(path, content)
    local file, open_error = io.open(path, "wb")

    if not file then
        return nil, open_error
    end

    local ok, write_error = file:write(content)
    local closed, close_error = file:close()

    if not ok then
        return nil, write_error
    end

    if not closed then
        return nil, close_error
    end

    return true
end


local function ensure_directory(path)
    local ok, info = pcall(utils.file_info, path)

    if ok and info and info.is_dir then
        return true
    end

    local args

    if is_windows then
        args = { "cmd", "/c", "mkdir", path }
    else
        args = { "mkdir", "-p", path }
    end

    local started, result = pcall(mp.command_native, {
        name = "subprocess",
        args = args,
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
    })

    if not started or type(result) ~= "table" or result.status ~= 0 then
        msg.warn("Could not create cache directory: " .. tostring(path))
        return false
    end

    return true
end


local cache_paths = nil
local cache_paths_ready = false


local function get_cache_paths()
    if cache_paths_ready then
        return cache_paths
    end

    cache_paths_ready = true

    if trim(o.cache_dir) == "" then
        return nil
    end

    local cache_dir = expand_path(o.cache_dir)

    if not cache_dir then
        return nil
    end

    if not is_absolute_path(cache_dir) then
        msg.warn(
            "cache_dir must be absolute (or use ~~/...): " .. cache_dir
        )
        return nil
    end

    local temp_dir = expand_path(o.temp_dir)

    if not temp_dir or not is_absolute_path(temp_dir) then
        temp_dir = utils.join_path(cache_dir, "tmp")
    end

    cache_paths = {
        cache_dir = cache_dir,
        temp_dir = temp_dir,
        folders_dir = utils.join_path(cache_dir, "folders"),
        last_dir_file = utils.join_path(cache_dir, "last_directory.json"),
    }

    ensure_directory(cache_dir)
    ensure_directory(temp_dir)
    ensure_directory(cache_paths.folders_dir)

    return cache_paths
end

----------------------------------------------------------------------
-- HTTP / WebDAV
----------------------------------------------------------------------

local http_status_messages = {
    [400] = "Bad request",
    [401] = "Authentication failed",
    [403] = "Access denied",
    [404] = "Not found",
    [405] = "PROPFIND is not allowed by this server",
    [408] = "Request timeout",
    [429] = "Too many requests",
    [500] = "Server error",
    [502] = "Bad gateway",
    [503] = "Service unavailable",
    [504] = "Gateway timeout",
}


local function http_error(status)
    status = tonumber(status)

    if not status then
        return nil
    end

    local text = http_status_messages[status]

    if text then
        return string.format("%s (HTTP %d)", text, status)
    end

    if status >= 400 then
        return string.format("HTTP %d", status)
    end

    return nil
end


local function parse_multistatus(xml)
    local entries = {}
    local found = false

    for block in xml:gmatch(
        "<[%w_%-:]*response[^>]*>(.-)</[%w_%-:]*response%s*>"
    ) do
        found = true

        local href = block:match(
            "<[%w_%-:]*href[^>]*>(.-)</[%w_%-:]*href%s*>"
        )

        if href and trim(href) ~= "" then
            local href_value = trim(href)
            local is_dir = block:find("<[%w_%-:]*collection[%s/>]") ~= nil
                or href_value:sub(-1) == "/"
            local size = block:match(
                "<[%w_%-:]*getcontentlength[^>]*>(.-)</[%w_%-:]*getcontentlength%s*>"
            )
            local modified = block:match(
                "<[%w_%-:]*getlastmodified[^>]*>(.-)</[%w_%-:]*getlastmodified%s*>"
            )

            entries[#entries + 1] = {
                href = decode_xml(href_value),
                is_dir = is_dir,
                size = size and tonumber(trim(decode_xml(size))) or nil,
                modified = modified and decode_xml(trim(modified)) or nil,
            }
        end
    end

    if not found then
        return nil, "Invalid PROPFIND response (no <response> entries)"
    end

    return entries
end


-- Ask only for the properties used by the browser. Without a body, many
-- WebDAV servers answer with every dead property and expensive metadata
-- (checksums, previews, ...), which makes folder listings unnecessarily slow.
local PROPFIND_BODY = table.concat({
    '<?xml version="1.0" encoding="utf-8"?>',
    '<d:propfind xmlns:d="DAV:">',
    "<d:prop>",
    "<d:resourcetype/>",
    "<d:getcontentlength/>",
    "<d:getlastmodified/>",
    "</d:prop>",
    "</d:propfind>",
})


local function propfind(url, callback)
    local args = {
        curl_binary,
        "--silent",
        "--show-error",
        "--location",
        "--max-redirs", "5",
        "--compressed",
        "--connect-timeout", tostring(o.connect_timeout),
        "--max-time", tostring(o.max_time),
        "--request", "PROPFIND",
        "--header", "Depth: 1",
        "--header", "Content-Type: application/xml; charset=utf-8",
        "--header", "Accept: application/xml",
        "--data-binary", PROPFIND_BODY,
        "--write-out", "\n__WEBDAV_STATUS__:%{http_code}",
    }

    if o.user ~= "" and is_within_root(url, o.url) then
        args[#args + 1] = "--basic"
        args[#args + 1] = "--user"
        args[#args + 1] = o.user .. ":" .. o.pass
    end

    args[#args + 1] = "--url"
    args[#args + 1] = url

    local finished = false

    local function finish(ok, body, status, err)
        if finished then
            return
        end

        finished = true
        callback(ok, body, status, err)
    end

    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
    }, function(success, result)
        if not success or not result then
            finish(false, nil, nil, "curl failed to start")
            return
        end

        if result.status ~= 0 then
            local stderr = trim(result.stderr)

            if stderr == "" then
                stderr = "no error output"
            end

            finish(
                false,
                nil,
                nil,
                string.format(
                    "curl exit code %s: %s",
                    tostring(result.status),
                    truncated_utf8(stderr, 180)
                )
            )
            return
        end

        local output = result.stdout or ""
        local body, status = output:match(
            "^(.-)\n__WEBDAV_STATUS__:(%d+)%s*$"
        )

        if not body then
            body = output
        end

        local error_message = http_error(status)

        if error_message then
            finish(false, body, status, error_message)
            return
        end

        finish(true, body, status, nil)
    end)

    if not ok then
        return nil, tostring(handle)
    end

    if not handle then
        return nil, "Failed to start curl"
    end

    return handle
end

----------------------------------------------------------------------
-- Folder listing + cache
----------------------------------------------------------------------

local folder_cache = {}
local DISK_CACHE_VERSION = 1


local function cache_hash(value)
    local first = 5381
    local second = 52711

    for index = 1, #value do
        local byte = value:byte(index)
        first = (first * 33 + byte) % 4294967296
        second = (second * 65599 + byte) % 4294967296
    end

    return string.format(
        "%08x%08x",
        math.floor(first),
        math.floor(second)
    )
end


local function cache_file_path(key)
    local paths = get_cache_paths()

    if not paths then
        return nil
    end

    return utils.join_path(
        paths.folders_dir,
        cache_hash(key) .. ".json"
    )
end


local function sanitize_cached_nodes(nodes, is_dir)
    if type(nodes) ~= "table" then
        return nil
    end

    local result = {}

    for _, node in ipairs(nodes) do
        if type(node) == "table"
            and type(node.url) == "string"
            and node.url ~= ""
        then
            local name = type(node.name) == "string"
                and node.name
                or filename_from_url(node.url)

            result[#result + 1] = {
                url = node.url,
                key = canonical_url(node.url),
                name = name,
                sort_key = natural_sort_key(name),
                is_dir = is_dir,
                size = tonumber(node.size),
                modified = type(node.modified) == "string"
                    and node.modified
                    or nil,
            }
        end
    end

    return result
end


local prune_scheduled = false


local function prune_cache()
    if prune_scheduled or o.cache_max_files <= 0 then
        return
    end

    prune_scheduled = true

    -- Do not delay the first menu for cache housekeeping.
    mp.add_timeout(3, function()
        local paths = get_cache_paths()

        if not paths then
            prune_scheduled = false
            return
        end

        local entries = utils.readdir(paths.folders_dir)

        if not entries then
            prune_scheduled = false
            return
        end

        local files = {}

        for _, name in ipairs(entries) do
            if name:sub(-5) == ".json" then
                local path = utils.join_path(paths.folders_dir, name)
                local info = utils.file_info(path)

                if info then
                    files[#files + 1] = {
                        path = path,
                        mtime = tonumber(info.mtime) or 0,
                    }
                end
            end
        end

        if #files <= o.cache_max_files then
            prune_scheduled = false
            return
        end

        table.sort(files, function(left, right)
            return left.mtime < right.mtime
        end)

        for index = 1, #files - o.cache_max_files do
            pcall(os.remove, files[index].path)
        end

        prune_scheduled = false
    end)
end


local function read_disk_cache(key)
    local path = cache_file_path(key)

    if not path then
        return nil
    end

    local content = read_text_file(path)

    if not content then
        return nil
    end

    local ok, entry = pcall(utils.parse_json, content)

    if not ok
        or type(entry) ~= "table"
        or entry.version ~= DISK_CACHE_VERSION
        or entry.url ~= key
    then
        return nil
    end

    local time = tonumber(entry.time) or 0

    if os.time() - time > o.cache_ttl then
        pcall(os.remove, path)
        return nil
    end

    local files = sanitize_cached_nodes(entry.files, false)
    local folders = sanitize_cached_nodes(entry.folders, true)

    if not files or not folders then
        return nil
    end

    return {
        time = time,
        files = files,
        folders = folders,
    }
end


local cache_write_warned = false
local cache_temp_counter = 0
local process_id = tostring(utils.getpid and utils.getpid() or "0")


local function write_disk_cache(key, files, folders, time)
    local paths = get_cache_paths()

    if not paths then
        return
    end

    local ok, data = pcall(utils.format_json, {
        version = DISK_CACHE_VERSION,
        url = key,
        time = time,
        files = files,
        folders = folders,
    })

    if not ok or type(data) ~= "string" then
        return
    end

    local target = cache_file_path(key)

    if not target then
        return
    end

    cache_temp_counter = cache_temp_counter + 1

    local temp = utils.join_path(
        paths.temp_dir,
        string.format(
            "cache-%s-%s-%d-%d.tmp",
            cache_hash(key),
            process_id,
            os.time(),
            cache_temp_counter
        )
    )

    local wrote, write_result = pcall(write_text_file, temp, data)

    if not wrote or write_result ~= true then
        if not cache_write_warned then
            cache_write_warned = true
            msg.warn("Could not write WebDAV cache file: " .. temp)
        end
        return
    end

    local moved = os.rename(temp, target)

    if not moved and is_windows then
        -- Windows rename does not replace an existing file.
        pcall(os.remove, target)
        moved = os.rename(temp, target)
    end

    if not moved then
        local direct, direct_result = pcall(write_text_file, target, data)
        pcall(os.remove, temp)

        if not direct or direct_result ~= true then
            if not cache_write_warned then
                cache_write_warned = true
                msg.warn("Could not write WebDAV cache file: " .. target)
            end
            return
        end
    end

    prune_cache()
end


local function cache_get(url)
    if o.cache_ttl <= 0 then
        return nil
    end

    local key = canonical_url(url)
    local entry = folder_cache[key]

    if entry and os.time() - entry.time <= o.cache_ttl then
        return entry
    end

    if entry then
        folder_cache[key] = nil
    end

    entry = read_disk_cache(key)

    if entry then
        folder_cache[key] = entry
        msg.verbose("WebDAV disk cache hit: " .. key)
        return entry
    end

    return nil
end


local function cache_set(url, files, folders, persist)
    if o.cache_ttl <= 0 then
        return
    end

    local key = canonical_url(url)
    local time = os.time()

    folder_cache[key] = {
        time = time,
        files = files,
        folders = folders,
    }

    if persist ~= false then
        write_disk_cache(key, files, folders, time)
    end
end


local last_dir_timer = nil


local function write_last_directory(url)
    if not o.remember_last_dir or not url then
        return
    end

    local paths = get_cache_paths()

    if not paths then
        return
    end

    local root = normalize_folder_url(o.url)

    if not root then
        return
    end

    local ok, data = pcall(utils.format_json, {
        version = 1,
        root = root,
        url = normalize_folder_url(url) or url,
        time = os.time(),
    })

    if not ok or type(data) ~= "string" then
        return
    end

    local wrote, write_result = pcall(
        write_text_file,
        paths.last_dir_file,
        data
    )

    if not wrote or write_result ~= true then
        msg.warn("Could not write WebDAV last-directory state.")
    end
end


local function remember_directory(url)
    if not o.remember_last_dir or not url then
        return
    end

    if last_dir_timer then
        last_dir_timer:kill()
    end

    last_dir_timer = mp.add_timeout(0.3, function()
        last_dir_timer = nil
        write_last_directory(url)
    end)
end


local function load_last_directory()
    if not o.remember_last_dir then
        return nil
    end

    local paths = get_cache_paths()

    if not paths then
        return nil
    end

    local content = read_text_file(paths.last_dir_file)

    if not content then
        return nil
    end

    local ok, data = pcall(utils.parse_json, content)

    if not ok
        or type(data) ~= "table"
        or type(data.root) ~= "string"
        or type(data.url) ~= "string"
    then
        return nil
    end

    local root = normalize_folder_url(o.url)

    if not root or not same_url(data.root, root) then
        return nil
    end

    local saved = normalize_folder_url(data.url)

    if not saved or not is_within_root(saved, root) then
        return nil
    end

    return saved
end


local function node_less(left, right)
    if left.sort_key == right.sort_key then
        return left.url < right.url
    end

    return left.sort_key < right.sort_key
end


local function build_node(url, name, is_dir, size, modified)
    name = name or filename_from_url(url)

    return {
        url = url,
        key = canonical_url(url),
        name = name,
        sort_key = natural_sort_key(name),
        is_dir = is_dir == true,
        size = size,
        modified = modified,
    }
end


local function make_nodes(url, entries)
    local files = {}
    local folders = {}
    local base_key = canonical_url(url)

    for _, entry in ipairs(entries) do
        local full = url_join(url, entry.href)

        if full and full ~= "" then
            local key = canonical_url(full)

            if key ~= base_key and key ~= "" then
                if entry.is_dir then
                    full = normalize_folder_url(full) or full
                    local name = filename_from_url(full)

                    folders[#folders + 1] = build_node(
                        full,
                        name,
                        true,
                        nil,
                        entry.modified
                    )
                else
                    local extension = get_extension(full)

                    if ext_set_empty or ext_set[extension] then
                        files[#files + 1] = build_node(
                            full,
                            filename_from_url(full),
                            false,
                            entry.size,
                            entry.modified
                        )
                    end
                end
            end
        end
    end

    table.sort(files, node_less)
    table.sort(folders, node_less)

    return files, folders
end


-- Starts a PROPFIND for one folder. Uses the cache unless `opts.force` is set.
-- A forced request (the menu's Refresh action) bypasses the cache read and
-- overwrites the entry only after a successful response, so a failed refresh
-- does not destroy a usable cached listing.
-- `opts.on_handle(handle)` lets the caller track/cancel the subprocess.
-- `opts.is_cancelled()` prevents callbacks from running after cancellation.
local function list_folder(url, opts, callback)
    opts = opts or {}

    local cached = not opts.force and cache_get(url)

    if cached then
        mp.add_timeout(0, function()
            if opts.is_cancelled and opts.is_cancelled() then
                return
            end

            callback(true, cached.files, cached.folders, nil)
        end)

        return nil
    end

    local handle, start_error

    handle, start_error = propfind(url, function(ok, xml, status, err)
        if opts.on_handle then
            opts.on_handle(handle, true)
        end

        if opts.is_cancelled and opts.is_cancelled() then
            return
        end

        if not ok then
            callback(false, nil, nil, err or "request failed")
            return
        end

        if not xml or trim(xml) == "" then
            callback(false, nil, nil, "Empty PROPFIND response")
            return
        end

        local entries, parse_error = parse_multistatus(xml)

        if not entries then
            callback(false, nil, nil, parse_error)
            return
        end

        local files, folders = make_nodes(url, entries)

        cache_set(
            url,
            files,
            folders,
            opts.persist_cache ~= false
        )
        callback(true, files, folders, nil)
    end)

    if not handle then
        callback(false, nil, nil, start_error or "Failed to start curl")
        return nil
    end

    if opts.on_handle then
        opts.on_handle(handle, false)
    end

    return handle
end

----------------------------------------------------------------------
-- Browser state
----------------------------------------------------------------------

local MENU_TYPE = "uosc_webdav_loader"
local COMMAND_PREFIX = "@webdav:"

local state = {
    open = false,
    menu_opened = false,
    loading = false,
    view = "browse", -- browse | all | search

    root_url = nil,
    current_url = nil,
    history = {},

    search_query = "",
    search_origin = nil,

    files = {},
    folders = {},

    folder_set = {},
    selected = {},
    added = {},

    errors = {},
    error = nil,
    progress = nil,
    pending_select = false,

    generation = 0,
    handles = {},
    crawl = nil,

    -- uosc emits one `close` callback for every menu it closes. Track how many
    -- of those we caused ourselves (open-menu replacement or close-menu), so a
    -- late close event cannot tear down the next menu.
    pending_closes = 0,

    -- Bulk playlist changes fire the observer once per file. Suppress the
    -- expensive full-playlist scan until the batch is complete.
    suppress_playlist_sync = false,

    -- `loadfile` commands are queued. Reorder/title the playlist only after a
    -- self script-message barrier confirms every append has been applied.
    playlist_reorder_token = 0,
    pending_playlist_reorder = nil,
}


local function request_generation()
    return state.generation
end


local function is_stale(generation)
    return generation ~= state.generation
end


local function clear_handles()
    local handles = {}

    for handle in pairs(state.handles) do
        handles[#handles + 1] = handle
    end

    state.handles = {}

    for _, handle in ipairs(handles) do
        pcall(mp.abort_async_command, handle)
    end
end


local function cancel_work()
    state.generation = state.generation + 1

    if state.crawl then
        state.crawl.cancelled = true

        local scheduler = state.crawl.scheduler

        if scheduler then
            local queued = #scheduler.queue - scheduler.head + 1

            if queued > 0 then
                state.crawl.pending = math.max(
                    0,
                    state.crawl.pending - queued
                )
            end

            scheduler.queue = {}
            scheduler.head = 1
        end

        state.crawl = nil
    end

    clear_handles()
end


local function selection_count()
    local count = 0

    for _ in pairs(state.selected) do
        count = count + 1
    end

    return count
end


local function is_selected(url)
    return state.selected[url] == true
end


local function is_added(url)
    return state.added[canonical_url(url)] == true
end


local function sync_added_from_playlist()
    local playlist = mp.get_property_native("playlist") or {}
    local added = {}

    for _, item in ipairs(playlist) do
        local filename = item.filename

        if filename and filename ~= "" then
            added[canonical_url(filename)] = true
        end
    end

    state.added = added
end


local AUDIO_EXTENSIONS = {
    mp3 = true, flac = true, aac = true, ogg = true, m4a = true,
    wav = true, opus = true, wma = true, ape = true, alac = true,
    dts = true, ac3 = true, mka = true,
}

local IMAGE_EXTENSIONS = {
    jpg = true, jpeg = true, png = true, webp = true, gif = true,
    bmp = true, avif = true,
}


local function media_icon(url)
    local extension = get_extension(url)

    if AUDIO_EXTENSIONS[extension] then
        return "music_note"
    end

    if IMAGE_EXTENSIONS[extension] then
        return "image"
    end

    return "movie"
end


local function item_hint(node, include_relative)
    local parts = {}

    if include_relative and node.relative and node.relative ~= "" then
        parts[#parts + 1] = truncated_utf8(node.relative, 48)
    end

    local size = format_size(node.size)

    if size then
        parts[#parts + 1] = size
    end

    local date = format_date(node.modified)

    if date and not include_relative then
        parts[#parts + 1] = date
    end

    if #parts == 0 then
        return nil
    end

    return table.concat(parts, " · ")
end


local function file_actions(node)
    local added = state.added[node.key or canonical_url(node.url)] == true
    local selected = is_selected(node.url)

    return {
        {
            name = "play",
            icon = "play_arrow",
            label = "Play",
        },
        {
            name = "queue",
            icon = added and "playlist_add_check" or "playlist_add",
            label = added and "Already in playlist" or "Add to playlist",
        },
        {
            name = "select",
            icon = selected
                and "check_box"
                or "check_box_outline_blank",
            label = selected and "Deselect" or "Select",
        },
    }
end


local function file_item(node, include_relative)
    return {
        title = node.name,
        icon = media_icon(node.url),
        hint = item_hint(node, include_relative),
        value = node.url,
        actions = file_actions(node),
        keep_open = true,
    }
end

----------------------------------------------------------------------
-- Menu rendering
----------------------------------------------------------------------

local build_menu_data

local function send_menu(reset)
    if not state.open then
        return
    end

    local data, first_content = build_menu_data()
    local json = utils.format_json(data)
    local send_open = reset or not state.menu_opened
    local message = send_open and "open-menu" or "update-menu"

    if send_open and state.menu_opened then
        state.pending_closes = state.pending_closes + 1
    end

    mp.commandv("script-message-to", "uosc", message, json)

    local was_open = state.menu_opened
    state.menu_opened = true

    if first_content and (send_open or (not was_open) or state.pending_select) then
        state.pending_select = false

        mp.commandv(
            "script-message-to",
            "uosc",
            "select-menu-item",
            MENU_TYPE,
            tostring(first_content)
        )
    end
end


local function close_menu()
    if not state.open then
        return
    end

    if state.view == "browse" and state.current_url then
        if last_dir_timer then
            last_dir_timer:kill()
            last_dir_timer = nil
        end

        write_last_directory(state.current_url)
    end

    cancel_work()

    if state.menu_opened then
        state.pending_closes = state.pending_closes + 1
    end

    state.open = false
    state.menu_opened = false
    state.loading = false
    state.files = {}
    state.folders = {}
    state.folder_set = {}
    state.selected = {}
    state.errors = {}
    state.error = nil
    state.progress = nil
    state.history = {}
    state.search_query = ""
    state.search_origin = nil

    mp.commandv("script-message-to", "uosc", "close-menu", MENU_TYPE)
end


build_menu_data = function()
    local items = {}
    local first_content = nil
    local truncated_count = 0
    local total_content = 0
    local mode_is_all = state.view == "all"
    local mode_is_search = state.view == "search"

    -- Utility items -------------------------------------------------
    if mode_is_search then
        items[#items + 1] = {
            title = "Back to folder",
            icon = "arrow_back",
            value = COMMAND_PREFIX .. "up",
            keep_open = true,
        }
    else
        items[#items + 1] = {
            title = mode_is_all
                and "Browse folders"
                or "Scan all files (recursive)",
            icon = mode_is_all and "folder_open" or "manage_search",
            value = COMMAND_PREFIX .. "mode",
            keep_open = true,
        }

        -- Keep the search entry where the old button was. Typing anywhere
        -- starts the search; activating the entry focuses it for mouse users.
        items[#items + 1] = {
            title = "Search all files…",
            icon = "search",
            value = COMMAND_PREFIX .. "search",
            keep_open = true,
        }
    end

    if selection_count() > 0 then
        items[#items + 1] = {
            title = string.format(
                "Add %d selected file(s)",
                selection_count()
            ),
            icon = "playlist_add_check",
            value = COMMAND_PREFIX .. "add-selected",
            keep_open = true,
        }
    end

    items[#items + 1] = {
        title = state.loading
            and (state.view == "browse" and "Refreshing…" or "Scanning…")
            or "Refresh",
        icon = state.loading and "spinner" or "refresh",
        value = COMMAND_PREFIX .. "refresh",
        keep_open = true,
    }

    items[#items + 1] = {
        title = "",
        separator = true,
        selectable = false,
        muted = true,
    }

    local header_count = #items

    -- Content -------------------------------------------------------
    if mode_is_all then
        total_content = #state.files
        local limit = o.max_items

        for index, node in ipairs(state.files) do
            if limit > 0 and index > limit then
                truncated_count = #state.files - limit
                break
            end

            local item = file_item(node, true)
            items[#items + 1] = item

            if not first_content then
                first_content = #items
            end
        end
    elseif mode_is_search then
        total_content = #state.folders + #state.files

        local limit = o.max_items
        local added = 0

        for _, node in ipairs(state.folders) do
            if limit > 0 and added >= limit then
                truncated_count = total_content - added
                break
            end

            items[#items + 1] = {
                title = node.name,
                icon = "folder",
                hint = node.relative and node.relative ~= ""
                    and truncated_utf8(node.relative, 48)
                    or "Folder",
                value = node.url,
                keep_open = true,
            }

            added = added + 1

            if not first_content then
                first_content = #items
            end
        end

        if truncated_count == 0
            and limit > 0
            and added >= limit
            and total_content > added
        then
            truncated_count = total_content - added
        end

        if not (limit > 0 and added >= limit) then
            for _, node in ipairs(state.files) do
                if limit > 0 and added >= limit then
                    truncated_count = total_content - added
                    break
                end

                items[#items + 1] = file_item(node, true)
                added = added + 1

                if not first_content then
                    first_content = #items
                end
            end
        end
    else
        local parent = parent_folder_url(state.current_url)

        if parent
            and is_within_root(parent, state.root_url)
            and not same_url(parent, state.current_url)
        then
            items[#items + 1] = {
                title = "..",
                icon = "arrow_upward",
                hint = "Backspace",
                value = COMMAND_PREFIX .. "up",
                keep_open = true,
            }
        end

        total_content = #state.folders + #state.files

        local limit = o.max_items
        local added = 0

        for _, node in ipairs(state.folders) do
            if limit > 0 and added >= limit then
                truncated_count = total_content - added
                break
            end

            items[#items + 1] = {
                title = node.name,
                icon = "folder",
                hint = "Folder",
                value = node.url,
                keep_open = true,
            }

            added = added + 1

            if not first_content then
                first_content = #items
            end
        end

        if truncated_count == 0
            and limit > 0
            and added >= limit
            and total_content > added
        then
            truncated_count = total_content - added
        end

        if not (limit > 0 and added >= limit) then
            for _, node in ipairs(state.files) do
                if limit > 0 and added >= limit then
                    truncated_count = total_content - added
                    break
                end

                items[#items + 1] = file_item(node, false)
                added = added + 1

                if not first_content then
                    first_content = #items
                end
            end
        end

        if not first_content then
            -- If the folder is empty, select ".." so Enter/Backspace is useful.
            for index, item in ipairs(items) do
                if item.value == COMMAND_PREFIX .. "up" then
                    first_content = index
                    break
                end
            end
        end
    end

    -- Status / empty states ----------------------------------------
    if state.loading and #items == header_count then
        items[#items + 1] = {
            title = mode_is_search
                and "Searching WebDAV…"
                or "Scanning WebDAV…",
            icon = "spinner",
            value = "ignore",
            muted = true,
            selectable = false,
        }
    elseif not state.loading and total_content == 0 then
        if state.error then
            items[#items + 1] = {
                title = "Scan failed",
                icon = "error",
                hint = truncated_utf8(state.error, 72),
                value = COMMAND_PREFIX .. "refresh",
                active = true,
            }

            first_content = #items
        elseif mode_is_search then
            if state.search_query == "" then
                items[#items + 1] = {
                    title = "Type to search WebDAV…",
                    icon = "search",
                    muted = true,
                    selectable = false,
                    value = "ignore",
                }
            else
                items[#items + 1] = {
                    title = string.format(
                        "No matches for \"%s\"",
                        truncated_utf8(state.search_query, 48)
                    ),
                    icon = "search_off",
                    muted = true,
                    selectable = false,
                    value = "ignore",
                }
            end
        else
            items[#items + 1] = {
                title = mode_is_all
                    and "No media files found"
                    or "This folder is empty",
                icon = "inbox",
                muted = true,
                selectable = false,
                value = "ignore",
            }
        end
    end

    if #state.errors > 0 then
        items[#items + 1] = {
            title = string.format(
                "%d folder(s) failed to scan (see console)",
                #state.errors
            ),
            icon = "warning",
            muted = true,
            selectable = false,
            value = "ignore",
        }
    end

    -- Footnote ------------------------------------------------------
    local footnote = {}

    if state.loading then
        local progress = state.progress

        if progress then
            footnote[#footnote + 1] = string.format(
                mode_is_search
                    and "Searching… %d folder(s), %d match(es)"
                    or "Scanning… %d folder(s), %d file(s)",
                progress.folders or 0,
                progress.files or 0
            )
        else
            footnote[#footnote + 1] = mode_is_search
                and "Searching…"
                or "Scanning…"
        end
    elseif mode_is_search then
        if state.search_query == "" then
            footnote[#footnote + 1] = "Search the current folder and subfolders"
        else
            local scanned = state.progress and state.progress.folders or 0

            footnote[#footnote + 1] = string.format(
                "%d folder(s) scanned · %d result(s)",
                scanned,
                #state.folders + #state.files
            )
        end
    elseif mode_is_all then
        local scanned = state.progress and state.progress.folders or 0

        footnote[#footnote + 1] = string.format(
            "%d folder(s) scanned · %d file(s)",
            scanned,
            #state.files
        )
    else
        footnote[#footnote + 1] = string.format(
            "%d folder(s) · %d file(s)",
            #state.folders,
            #state.files
        )
    end

    local selected = selection_count()

    if selected > 0 then
        footnote[#footnote + 1] = string.format("%d selected", selected)
    end

    if truncated_count > 0 then
        footnote[#footnote + 1] = string.format(
            "showing %d item(s); %d hidden",
            o.max_items,
            truncated_count
        )
    end

    if state.error and not state.loading then
        footnote[#footnote + 1] = truncated_utf8(state.error, 64)
    end

    local menu_title

    if mode_is_all then
        menu_title = "WebDAV · all files"
    elseif mode_is_search then
        -- uosc uses a palette menu's title as the empty search placeholder.
        menu_title = display_path(
            state.search_origin or state.current_url or ""
        )
    else
        menu_title = "WebDAV · " .. display_path(state.current_url or "")
    end

    return {
        type = MENU_TYPE,
        title = menu_title,
        footnote = table.concat(footnote, " · "),
        -- An empty search view uses the palette so its placeholder can show
        -- the current path. An active search switches back to on_demand.
        search_style = mode_is_search
            and state.search_query == ""
            and "palette"
            or "on_demand",
        on_search = "callback",
        search_debounce = 300,
        keep_open = true,
        item_actions_place = "outside",
        callback = { script_name, "webdav-event" },
        items = items,
    }, first_content
end

----------------------------------------------------------------------
-- Scans
----------------------------------------------------------------------

local function activate_loading_view(reset)
    if reset then
        state.files = {}
        state.folders = {}
        state.folder_set = {}
    end

    send_menu(reset)
end


local function navigate_to(folder_url, opts)
    opts = opts or {}

    folder_url = normalize_folder_url(folder_url)

    if not folder_url then
        notify("Invalid folder URL.", 5)
        return
    end

    local push_history = opts.push_history ~= false
    local force = opts.force == true
    local is_refresh = state.view == "browse"
        and state.current_url
        and same_url(state.current_url, folder_url)

    if push_history
        and state.current_url
        and not same_url(state.current_url, folder_url)
    then
        state.history[#state.history + 1] = state.current_url
    end

    cancel_work()

    local generation = request_generation()

    state.view = "browse"
    state.loading = true
    state.error = nil
    state.errors = {}
    state.progress = nil
    state.search_query = ""
    state.search_origin = nil

    if not is_refresh then
        state.pending_select = true
    end

    state.current_url = folder_url
    state.root_url = normalize_folder_url(o.url) or folder_url

    activate_loading_view(not is_refresh)

    list_folder(folder_url, {
        force = force,
        is_cancelled = function()
            return is_stale(generation)
        end,
        on_handle = function(handle, remove)
            if not handle then
                return
            end

            if remove then
                state.handles[handle] = nil
            else
                state.handles[handle] = true
            end
        end,
    }, function(ok, files, folders, err)
        if is_stale(generation) then
            return
        end

        state.loading = false

        if not ok then
            if opts.fallback and not same_url(folder_url, opts.fallback) then
                msg.warn(
                    string.format(
                        "Saved WebDAV folder is unavailable (%s): %s",
                        folder_url,
                        tostring(err or "request failed")
                    )
                )
                notify("WebDAV: saved folder unavailable; opened root.", 4)
                navigate_to(opts.fallback, {
                    push_history = false,
                    force = false,
                })
                return
            end

            state.error = tostring(err or "Folder scan failed")
            state.files = {}
            state.folders = {}
            state.folder_set = {}

            msg.error(
                string.format(
                    "WebDAV folder scan failed for %s: %s",
                    folder_url,
                    state.error
                )
            )

            send_menu(false)
            notify("WebDAV: " .. state.error, 6)
            return
        end

        state.files = files or {}
        state.folders = folders or {}
        state.folder_set = {}

        for _, node in ipairs(state.folders) do
            state.folder_set[canonical_url(node.url)] = true
        end

        state.progress = nil

        send_menu(false)
        remember_directory(folder_url)

        msg.info(
            string.format(
                "WebDAV folder loaded: %s (%d folders, %d files)",
                folder_url,
                #state.folders,
                #state.files
            )
        )
    end)
end


local function new_scheduler(limit)
    return {
        limit = limit,
        active = 0,
        queue = {},
        head = 1,
    }
end


local function scheduler_run(scheduler)
    while scheduler.active < scheduler.limit
        and scheduler.head <= #scheduler.queue
    do
        local task = scheduler.queue[scheduler.head]
        scheduler.queue[scheduler.head] = nil
        scheduler.head = scheduler.head + 1
        scheduler.active = scheduler.active + 1

        local released = false

        local function release()
            if released then
                return
            end

            released = true
            scheduler.active = scheduler.active - 1
            scheduler_run(scheduler)
        end

        local ok, err = pcall(task, release)

        if not ok then
            release()
            msg.error("WebDAV scan task error: " .. tostring(err))
        end
    end

    if scheduler.head > #scheduler.queue then
        scheduler.queue = {}
        scheduler.head = 1
    end
end


local function scheduler_push(scheduler, task)
    scheduler.queue[#scheduler.queue + 1] = task
    scheduler_run(scheduler)
end


local function add_scan_error(context, url, err)
    if #context.errors >= 20 then
        return
    end

    local text = tostring(url) .. " -> " .. tostring(err)
    context.errors[#context.errors + 1] = text
    msg.warn("WebDAV scan error: " .. text)
end


local function start_recursive_scan(force, opts)
    opts = opts or {}

    local search_text = trim(opts.search or "")
    local search_query = search_text:lower()
    local is_search = search_query ~= ""
    local reset = opts.reset ~= false

    cancel_work()

    local generation = request_generation()
    local root = normalize_folder_url(opts.start_url or o.url)
    local configured_root = normalize_folder_url(o.url)

    if not root or not configured_root then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    local context = {
        generation = generation,
        cancelled = false,
        finished = false,
        pending = 0,
        folders_scanned = 0,
        files = {},
        file_set = {},
        folders = {},
        folder_set = {},
        visited = {},
        errors = {},
        root = root,
        limit_reached = false,
        scheduler = new_scheduler(o.max_concurrent),
        last_progress = 0,
    }

    state.crawl = context
    state.view = is_search and "search" or "all"
    state.loading = true
    state.error = nil
    state.errors = {}
    state.files = {}
    state.folders = {}
    state.folder_set = {}
    state.progress = { folders = 0, files = 0 }
    state.current_url = root
    state.root_url = configured_root
    state.pending_select = not is_search

    if is_search then
        state.search_query = search_text
        state.search_origin = root
    else
        state.search_query = ""
        state.search_origin = nil
        state.history = {}
    end

    local function is_cancelled()
        return context.cancelled or is_stale(generation)
    end

    local function finish()
        if context.finished then
            return
        end

        context.finished = true

        if is_cancelled() then
            return
        end

        state.crawl = nil
        state.loading = false
        state.errors = context.errors
        state.progress = {
            folders = context.folders_scanned,
            files = #context.files,
        }

        table.sort(context.files, node_less)
        table.sort(context.folders, node_less)

        state.files = context.files

        if is_search then
            state.folders = context.folders
            state.folder_set = context.folder_set
            state.error = nil
        else
            state.folders = {}
            state.folder_set = {}

            if #context.files == 0 then
                state.error = context.errors[1] or "No media files found"
            else
                state.error = nil
            end
        end

        send_menu(false)

        if is_search then
            notify(
                string.format(
                    "WebDAV: %d match(es) in %d folder(s)",
                    #context.files + #context.folders,
                    context.folders_scanned
                ),
                3
            )
        elseif state.error then
            notify("WebDAV: " .. state.error, 6)
        else
            notify(
                string.format(
                    "WebDAV: %d file(s) in %d folder(s)",
                    #context.files,
                    context.folders_scanned
                ),
                3
            )
        end

        msg.info(
            string.format(
                "WebDAV %s scan done: %d file(s), %d folder(s), %d result(s), %d error(s)",
                is_search and "search" or "recursive",
                #context.files,
                context.folders_scanned,
                #context.files + #context.folders,
                #context.errors
            )
        )
    end

    local function task_done()
        if context.cancelled then
            return
        end

        context.pending = context.pending - 1

        if context.pending <= 0 then
            finish()
        end
    end

    local function push(task)
        context.pending = context.pending + 1

        scheduler_push(context.scheduler, function(release)
            local finished = false

            local function done()
                if finished then
                    return
                end

                finished = true
                release()
                task_done()
            end

            if is_cancelled() then
                done()
                return
            end

            local ok, err = pcall(task, done)

            if not ok then
                msg.error("WebDAV scan task error: " .. tostring(err))
                done()
            end
        end)
    end

    local function maybe_update_progress()
        local now = mp.get_time()

        if now - context.last_progress < 0.5 then
            return
        end

        context.last_progress = now

        if is_search then
            -- Show matches as they arrive instead of waiting for the whole
            -- tree crawl to finish. Large WebDAV libraries can take minutes.
            table.sort(context.files, node_less)
            table.sort(context.folders, node_less)

            state.files = context.files
            state.folders = context.folders
            state.folder_set = context.folder_set
        end

        state.progress = {
            folders = context.folders_scanned,
            files = is_search
                and (#context.files + #context.folders)
                or #context.files,
        }

        send_menu(false)
    end

    local crawl_folder

    crawl_folder = function(url, depth, relative)
        if is_cancelled() then
            return
        end

        local key = canonical_url(url)

        if context.visited[key] then
            return
        end

        context.visited[key] = true

        if context.folders_scanned + context.pending >= o.max_folders then
            if not context.limit_reached then
                context.limit_reached = true
                add_scan_error(
                    context,
                    url,
                    string.format(
                        "folder limit (%d) reached",
                        o.max_folders
                    )
                )
            end

            return
        end

        push(function(done)
            list_folder(url, {
                force = force,
                -- A recursive scan can visit thousands of folders. Keep those
                -- listings in memory for this session, but only persist the
                -- folders the user actually browses to disk.
                persist_cache = false,
                is_cancelled = is_cancelled,
                on_handle = function(handle, remove)
                    if not handle then
                        return
                    end

                    if remove then
                        state.handles[handle] = nil
                    else
                        state.handles[handle] = true
                    end
                end,
            }, function(ok, files, folders, err)
                if is_cancelled() then
                    done()
                    return
                end

                context.folders_scanned = context.folders_scanned + 1

                if not ok then
                    add_scan_error(context, url, err or "request failed")
                else
                    for _, node in ipairs(files or {}) do
                        if not is_search
                            or node.name:lower():find(search_query, 1, true)
                        then
                            local file_key = canonical_url(node.url)

                            if not context.file_set[file_key] then
                                context.file_set[file_key] = true

                                context.files[#context.files + 1] = {
                                    url = node.url,
                                    key = file_key,
                                    name = node.name,
                                    sort_key = relative ~= ""
                                        and natural_sort_key(
                                            relative .. "/" .. node.name
                                        )
                                        or node.sort_key,
                                    relative = relative,
                                    size = node.size,
                                    modified = node.modified,
                                }
                            end
                        end
                    end

                    if depth < o.max_depth then
                        for _, folder in ipairs(folders or {}) do
                            local child_relative

                            if relative == "" then
                                child_relative = folder.name
                            else
                                child_relative = relative .. "/" .. folder.name
                            end

                            if is_search
                                and folder.name:lower():find(
                                    search_query,
                                    1,
                                    true
                                )
                            then
                                local folder_key = canonical_url(folder.url)

                                if not context.folder_set[folder_key] then
                                    context.folder_set[folder_key] = true
                                    context.folders[#context.folders + 1] = {
                                        url = folder.url,
                                        key = folder_key,
                                        name = folder.name,
                                        sort_key = natural_sort_key(
                                            child_relative
                                        ),
                                        relative = relative,
                                        is_dir = true,
                                        modified = folder.modified,
                                    }
                                end
                            end

                            crawl_folder(
                                folder.url,
                                depth + 1,
                                child_relative
                            )
                        end
                    end
                end

                maybe_update_progress()
                done()
            end)
        end)
    end

    activate_loading_view(reset)
    crawl_folder(root, 0, "")
end


local function open_search_view()
    local origin = state.current_url
        or state.root_url
        or normalize_folder_url(o.url)

    if not origin then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    cancel_work()

    state.view = "search"
    state.search_query = ""
    state.search_origin = origin
    state.current_url = origin
    state.root_url = normalize_folder_url(o.url) or origin
    state.loading = false
    state.files = {}
    state.folders = {}
    state.folder_set = {}
    state.errors = {}
    state.error = nil
    state.progress = nil
    state.pending_select = false

    send_menu(true)
end


local function handle_search(query)
    if not state.open then
        return
    end

    query = trim(query or "")

    -- update-menu preserves the palette query. Do not restart the same search
    -- when uosc re-emits it after a menu refresh.
    if state.view == "search" and query == state.search_query then
        return
    end

    local origin = (state.view == "search" and state.search_origin)
        or state.current_url
        or state.root_url
        or normalize_folder_url(o.url)

    if not origin then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    state.search_query = query

    if query == "" then
        if state.view == "search" then
            navigate_to(origin, { push_history = false })
        else
            send_menu(false)
        end

        return
    end

    start_recursive_scan(false, {
        search = query,
        start_url = origin,
        reset = false,
    })
end

----------------------------------------------------------------------
-- Actions
----------------------------------------------------------------------

local function set_playlist_titles(nodes)
    -- mpv otherwise shows the full URL in uosc's playlist. The per-entry title
    -- is writable and survives playlist-move, so apply it after reordering.
    for index, node in ipairs(nodes) do
        pcall(
            mp.set_property,
            string.format("playlist/%d/title", index - 1),
            node.name
        )
    end
end


local function handle_playlist_ready(token)
    local pending = state.pending_playlist_reorder
    token = tonumber(token)

    if not pending or not token or pending.token ~= token then
        return
    end

    state.pending_playlist_reorder = nil

    if pending.selected_index > 1 then
        -- `to` is the final list position before removal, not the post-removal
        -- index. Moving 0 to selected_index yields the intended sorted order.
        mp.commandv(
            "playlist-move",
            "0",
            tostring(pending.selected_index)
        )
    end

    set_playlist_titles(pending.playlist)
    state.suppress_playlist_sync = false
    sync_added_from_playlist()
end


local function play_file(url)
    if not url then
        return
    end

    local playlist = {}
    local selected_index = nil

    -- Search and recursive scan results stream in while the crawl is still
    -- running. Do not build a directory playlist from that partial listing.
    if o.play_directory and not state.loading then
        local selected_key = canonical_url(url)
        local limit = o.max_items

        for index, node in ipairs(state.files) do
            if limit > 0 and index > limit then
                break
            end

            playlist[#playlist + 1] = node

            if node.key == selected_key
                or canonical_url(node.url) == selected_key
            then
                selected_index = #playlist
            end
        end
    end

    close_menu()

    if not selected_index then
        mp.commandv("loadfile", with_auth(url), "replace")
        pcall(
            mp.set_property,
            "playlist/0/title",
            filename_from_url(url)
        )
        return
    end

    -- Load the selected file first so playback starts immediately, then append
    -- the rest of the directory. loadfile is queued, so reordering and titles
    -- must wait for the `playlist-ready` barrier below; doing them immediately
    -- would act on an incomplete playlist.
    local token = state.playlist_reorder_token + 1

    state.playlist_reorder_token = token
    state.pending_playlist_reorder = {
        token = token,
        playlist = playlist,
        selected_index = selected_index,
    }
    state.suppress_playlist_sync = true

    mp.commandv("loadfile", with_auth(url), "replace")

    for index, node in ipairs(playlist) do
        if index ~= selected_index then
            mp.commandv("loadfile", with_auth(node.url), "append")
        end
    end

    mp.commandv(
        "script-message-to",
        script_name,
        "playlist-ready",
        tostring(token)
    )
end


local function queue_file(url)
    if not url then
        return false
    end

    if is_added(url) then
        notify("Already in playlist: " .. filename_from_url(url), 2)
        return false
    end

    local before = mp.get_property_number("playlist-count") or 0
    mp.commandv("loadfile", with_auth(url), o.append_mode)

    local after = mp.get_property_number("playlist-count") or 0

    if after > before then
        pcall(
            mp.set_property,
            string.format("playlist/%d/title", after - 1),
            filename_from_url(url)
        )
    end

    state.added[canonical_url(url)] = true

    return true
end


local function toggle_selected(url)
    if not url then
        return
    end

    if state.selected[url] then
        state.selected[url] = nil
    else
        state.selected[url] = true
    end
end


local function add_selected()
    local urls = {}

    for url in pairs(state.selected) do
        urls[#urls + 1] = url
    end

    table.sort(urls)

    local added = 0

    state.suppress_playlist_sync = true

    for _, url in ipairs(urls) do
        if queue_file(url) then
            added = added + 1
        end
    end

    state.suppress_playlist_sync = false
    sync_added_from_playlist()
    state.selected = {}

    if added > 0 then
        notify(string.format("Added %d file(s) to playlist.", added), 3)
    else
        notify("No new selected files to add.", 2)
    end

    send_menu(false)
end


local function go_back()
    if state.view == "search" then
        local origin = state.search_origin
            or state.root_url
            or normalize_folder_url(o.url)

        if origin then
            navigate_to(origin, { push_history = false })
        else
            close_menu()
        end

        return
    end

    if state.loading and state.view == "all" then
        -- A recursive scan is running; abort it and return to folder mode.
        navigate_to(state.root_url, { push_history = false })
        return
    end

    if state.view == "all" then
        navigate_to(state.root_url, { push_history = false })
        return
    end

    if #state.history > 0 then
        local previous = table.remove(state.history)

        navigate_to(previous, { push_history = false })
        return
    end

    local parent = parent_folder_url(state.current_url)

    if parent
        and not same_url(parent, state.current_url)
        and is_within_root(parent, state.root_url)
    then
        navigate_to(parent, { push_history = false })
        return
    end

    close_menu()
end


local function refresh_current()
    if state.view == "search" then
        if state.search_query ~= "" then
            start_recursive_scan(true, {
                search = state.search_query,
                start_url = state.search_origin,
                reset = false,
            })
        else
            send_menu(false)
        end
    elseif state.view == "all" then
        start_recursive_scan(true)
    else
        navigate_to(state.current_url, {
            push_history = false,
            force = true,
        })
    end
end


local function switch_mode()
    if state.view == "all" or state.view == "search" then
        navigate_to(
            state.root_url or normalize_folder_url(o.url),
            { push_history = false }
        )
    else
        start_recursive_scan(false)
    end
end


local function handle_command(command)
    if command == "mode" then
        switch_mode()
    elseif command == "search" then
        open_search_view()
    elseif command == "refresh" then
        refresh_current()
    elseif command == "add-selected" then
        add_selected()
    elseif command == "up" then
        go_back()
    elseif command == "close" then
        close_menu()
    else
        msg.warn("Unknown WebDAV command: " .. tostring(command))
    end
end


local function handle_activate(event)
    local value = event.value

    if type(value) ~= "string" then
        return
    end

    if value:sub(1, #COMMAND_PREFIX) == COMMAND_PREFIX then
        handle_command(value:sub(#COMMAND_PREFIX + 1))
        return
    end

    local url = value
    local is_folder = state.folder_set[canonical_url(url)] == true

    if is_folder then
        navigate_to(url, { push_history = true })
        return
    end

    if event.action == "select" then
        toggle_selected(url)
        send_menu(false)
        return
    end

    if event.action == "queue" then
        queue_file(url)
        send_menu(false)
        return
    end

    if event.action == "play" then
        play_file(url)
        return
    end

    if event.shift then
        queue_file(url)
        send_menu(false)
        return
    end

    play_file(url)
end


local function handle_event(json)
    local ok, event = pcall(utils.parse_json, json)

    if not ok or type(event) ~= "table" then
        msg.error("WebDAV menu callback: invalid event JSON")
        return
    end

    -- uosc may still deliver queued activate/back/search events after the
    -- browser was closed. Ignore them so they cannot start hidden work.
    if event.type ~= "close" and not state.open then
        return
    end

    if event.type == "search" then
        local ok_search, err = pcall(handle_search, event.query)

        if not ok_search then
            msg.error("WebDAV search error: " .. tostring(err))
            notify("WebDAV search error: " .. tostring(err), 5)
        end
    elseif event.type == "activate" then
        local ok_event, err = pcall(handle_activate, event)

        if not ok_event then
            msg.error("WebDAV activate error: " .. tostring(err))
            notify("WebDAV error: " .. tostring(err), 5)
        end
    elseif event.type == "back" then
        go_back()
    elseif event.type == "close" then
        if state.pending_closes > 0 then
            state.pending_closes = state.pending_closes - 1
            return
        end

        state.open = false
        state.menu_opened = false
        state.loading = false
        state.files = {}
        state.folders = {}
        state.folder_set = {}
        state.selected = {}
        state.errors = {}
        state.error = nil
        state.progress = nil
        state.history = {}
        state.search_query = ""
        state.search_origin = nil
        cancel_work()
    end
end

----------------------------------------------------------------------
-- Entry points
----------------------------------------------------------------------

local uosc_version = nil

mp.register_script_message("uosc-version", function(version)
    uosc_version = version
end)


local function uosc_available()
    if uosc_version then
        return true
    end

    return mp.find_config_file("scripts/uosc/main.lua") ~= nil
end


local function open_browser()
    if state.open then
        return
    end

    local config_error = configuration_error()

    if config_error then
        notify("WebDAV: " .. config_error, 7)
        return
    end

    if not uosc_available() then
        notify("WebDAV: uosc is required for the browser UI.", 7)
        return
    end

    state.open = true
    state.menu_opened = false
    state.selected = {}
    state.history = {}
    state.search_query = ""
    state.search_origin = nil
    state.errors = {}
    state.error = nil
    state.files = {}
    state.folders = {}
    state.folder_set = {}
    state.root_url = normalize_folder_url(o.url)
    state.current_url = state.root_url
    state.pending_select = true

    sync_added_from_playlist()

    -- Always start with one lazy directory request. The recursive scan is an
    -- explicit action from the menu and must never run merely because the
    -- browser was opened.
    local remembered = load_last_directory()
    local start_url = remembered or state.root_url

    navigate_to(start_url, {
        push_history = false,
        force = false,
        fallback = remembered and state.root_url or nil,
    })
end


local function toggle_browser()
    if state.open then
        close_menu()
    else
        open_browser()
    end
end


mp.register_script_message("webdav-event", handle_event)
mp.register_script_message("playlist-ready", handle_playlist_ready)
mp.register_script_message("open", open_browser)
mp.register_script_message("toggle", toggle_browser)
mp.register_script_message("refresh", function()
    if state.open then
        refresh_current()
    else
        open_browser()
    end
end)


if trim(o.key) ~= "" then
    mp.add_key_binding(o.key, "webdav-open", toggle_browser)
end


local playlist_update_timer = nil

mp.observe_property("playlist", "native", function()
    if state.suppress_playlist_sync then
        return
    end

    sync_added_from_playlist()

    if not state.open or not state.menu_opened or playlist_update_timer then
        return
    end

    -- Adding N selected files fires the observer N times. Debounce the menu
    -- rebuild so a large selection does not serialize the menu N times.
    playlist_update_timer = mp.add_timeout(0.1, function()
        playlist_update_timer = nil

        if state.open and state.menu_opened then
            send_menu(false)
        end
    end)
end)


msg.info(
    string.format(
        "uosc_webdav_loader loaded. Key: %s; curl: %s",
        trim(o.key) ~= "" and o.key or "(none)",
        curl_binary
    )
)
