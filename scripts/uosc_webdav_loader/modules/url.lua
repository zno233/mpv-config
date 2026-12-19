--[[
URL / string helpers for uosc_webdav_loader.

Pure Lua helpers with no mpv dependency. All functions are side-effect free
except `canonical_url`, which memoizes results in a bounded cache.
]]

local M = {}


----------------------------------------------------------------------
-- Small string helpers
----------------------------------------------------------------------

local function trim(value)
    return ((value or ""):match("^%s*(.-)%s*$"))
end


local function clamp(value, minimum, maximum, fallback)
    value = tonumber(value)

    if value == nil or value ~= value then
        return fallback
    end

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


local function percent_decode(value)
    value = value or ""

    if not value:find("%", 1, true) then
        return value
    end

    return (value:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end


-- Resolve "." and ".." segments in a URL path. Servers occasionally return
-- hrefs containing dot segments (or percent-encoded dots); normalizing them
-- here keeps cache keys canonical and prevents a root-prefix check from being
-- bypassed with paths like "/dav/../private".
local function normalize_path_segments(path)
    path = path or ""

    if path == "" then
        return ""
    end

    -- Fast path for the overwhelmingly common already-normal path. Any
    -- percent escape, empty segment, trailing slash, backslash, or dot
    -- segment needs the full segment-by-segment pass below.
    if not path:find("%", 1, true)
        and not path:find("\\", 1, true)
        and not path:find("//", 1, true)
        and path:sub(-1) ~= "/"
        and not path:match("(^|/)%.%.?(/|$)")
    then
        return path
    end

    local absolute = path:sub(1, 1) == "/"
    local segments = {}

    local function append_segment(segment)
        local decoded = percent_decode(segment)

        -- Some servers treat encoded slashes/backslashes as path separators.
        -- Resolve those too, otherwise "/dav/%2e%2e%2fprivate" could pass a
        -- root-prefix check even though the server resolves it to /private.
        if decoded:find("[/\\]") then
            for part in decoded:gmatch("[^/\\]+") do
                append_segment(part)
            end
            return
        end

        if decoded == "." then
            -- Skip the current-directory marker.
        elseif decoded == ".." then
            if #segments > 0 then
                table.remove(segments)
            end
        else
            segments[#segments + 1] = segment
        end
    end

    for segment in path:gmatch("[^/]+") do
        append_segment(segment)
    end

    local normalized = table.concat(segments, "/")

    if absolute then
        normalized = "/" .. normalized
    end

    return normalized
end


local function url_encode_component(value)
    return ((value or ""):gsub("[^%w%-%._%~]", function(character)
        return string.format("%%%02X", string.byte(character))
    end))
end


local function strip_query(value)
    value = value or ""

    if not value:find("[?#]") then
        return value
    end

    return (value:gsub("[?#].*$", ""))
end


local function url_path(url)
    url = url or ""

    local scheme = url:match("^(%a[%w+.-]*://)")
    local path = nil

    if scheme then
        local lower = scheme:lower()

        if lower == "http://" or lower == "https://" then
            local rest = url:sub(#scheme + 1)
            path = rest:match("^[^/]*(/.*)$")
        end
    end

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
    url = url or ""

    if not url:find("@", 1, true) then
        return url
    end

    return (url:gsub("^(%a[%w+.-]*://)[^/]*@", "%1"))
end


----------------------------------------------------------------------
-- canonical_url + memoization
----------------------------------------------------------------------

-- Canonical keys are computed repeatedly (cache keys, node.key, is_within_root,
-- added/selected/folder_set lookups). The result is a pure function of the
-- input, so memoize it. Bounded to avoid unbounded growth in huge scans.
local canonical_cache = {}
local canonical_cache_count = 0
local CANONICAL_CACHE_MAX = 8192


local function canonical_url(url)
    local original = url or ""
    local cached = canonical_cache[original]

    if cached ~= nil then
        return cached
    end

    local value = trim(original)
    value = strip_query(value)
    value = strip_userinfo(value)

    local scheme = value:match("^(%a[%w+.-]*://)")

    if scheme then
        -- Scheme + authority (host[:port]) are case-insensitive; path is not.
        -- Resolve dot segments before lowercasing the authority so that
        -- canonical keys and is_within_root cannot be fooled by "/../".
        local rest = value:sub(#scheme + 1)
        local authority, path = rest:match("^([^/]*)(.*)$")
        value = scheme:lower()
            .. authority:lower()
            .. normalize_path_segments(path)
    end

    value = value:gsub("/+$", "")

    -- Normalize percent-escape hex case for stable cache/comparison keys.
    value = value:gsub("%%(%x%x)", function(hex)
        return "%" .. hex:upper()
    end)

    if canonical_cache_count >= CANONICAL_CACHE_MAX then
        canonical_cache = {}
        canonical_cache_count = 0
    end

    canonical_cache[original] = value
    canonical_cache_count = canonical_cache_count + 1

    return value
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
    url = strip_query(url)

    local scheme = url:match("^(%a[%w+.-]*://)")

    if not scheme then
        return nil
    end

    local lower_scheme = scheme:lower()

    if lower_scheme ~= "http://" and lower_scheme ~= "https://" then
        return nil
    end

    url = lower_scheme .. url:sub(#scheme + 1)

    local rest = url:sub(#lower_scheme + 1)
    local authority, path = rest:match("^([^/]*)(.*)$")

    if not authority or authority == "" or authority:find("%s") then
        return nil
    end

    url = lower_scheme
        .. authority
        .. normalize_path_segments(path)
    url = url:gsub("/+$", "")

    return url .. "/"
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


-- Root URLs rarely change (normally always o.url / state.root_url), so cache
-- their canonical form to avoid recomputing it on every is_within_root call.
local root_canonical_cache = {}
local function is_within_root(url, root)
    if url == nil or root == nil then
        return false
    end

    local target_value = canonical_url(url)
    local root_value = canonical_url(root)

    if target_value == "" or root_value == "" then
        return false
    end

    local base = root_canonical_cache[root]

    if not base then
        base = root_value .. "/"
        root_canonical_cache[root] = base
    end

    -- Avoid allocating `target_value .. "/"` on every node/URL check.
    return target_value == root_value
        or target_value:sub(1, #base) == base
end


-- Normalize the path component of an absolute URL while preserving its query
-- and fragment. Used by url_join so relative hrefs such as "../x?y" cannot
-- introduce dot segments into cache keys or root checks.
local function normalize_url_path(value)
    local scheme, rest = value:match("^(%a[%w+.-]*://)(.*)$")

    if not scheme then
        return value
    end

    local authority, path_and_suffix = rest:match("^([^/?#]*)(.*)$")
    local path, suffix = path_and_suffix:match("^(.-)([?#].*)$")

    if not path then
        path = path_and_suffix
        suffix = ""
    end

    return scheme:lower()
        .. authority
        .. normalize_path_segments(path)
        .. (suffix or "")
end


local function url_join(base, href)
    href = trim(href)

    if href == "" then
        return base
    end

    if href:match("^[%a][%w+.-]*://") then
        -- Scheme is case-insensitive; normalize it for stable downstream keys.
        return normalize_url_path(href)
    end

    local scheme, authority, base_path =
        base:match("^(%a[%w+.-]*://)([^/]+)(/.*)$")

    if not scheme then
        -- A URL without a path ("https://host") still has an implicit root.
        scheme, authority = base:match("^(%a[%w+.-]*://)([^/]+)$")
        base_path = "/"
    end

    if not scheme then
        return href
    end

    scheme = scheme:lower()

    if href:sub(1, 2) == "//" then
        return normalize_url_path(scheme:sub(1, -3) .. href)
    end

    if href:sub(1, 1) == "/" then
        return normalize_url_path(scheme .. authority .. href)
    end

    local directory = base_path:match("^(.*/)") or "/"

    return normalize_url_path(scheme .. authority .. directory .. href)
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


local function extension_from_name(name)
    local extension = tostring(name or ""):match("%.([%w_%-]+)$")

    return extension and extension:lower() or ""
end


local function get_extension(url)
    return extension_from_name(filename_from_url(url))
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


local SIZE_UNITS = { "B", "KB", "MB", "GB", "TB" }


local function format_size(size)
    size = tonumber(size)

    if not size or size < 0 then
        return nil
    end

    local unit = 1
    local value = size

    while value >= 1024 and unit < #SIZE_UNITS do
        value = value / 1024
        unit = unit + 1
    end

    if unit == 1 then
        -- Bytes are integers; avoid "%d" on a non-integral double.
        return string.format("%d B", math.floor(value))
    end

    return string.format("%.1f %s", value, SIZE_UNITS[unit])
end


local function format_date(value)
    local date = (value or ""):match("^(%d%d%d%d%-%d%d%-%d%d)")

    return date
end


----------------------------------------------------------------------
-- Exports
----------------------------------------------------------------------

M.trim = trim
M.clamp = clamp
M.utf8_char = utf8_char
M.url_encode_component = url_encode_component
M.strip_userinfo = strip_userinfo
M.canonical_url = canonical_url
M.same_url = same_url
M.normalize_folder_url = normalize_folder_url
M.parent_folder_url = parent_folder_url
M.is_within_root = is_within_root
M.url_join = url_join
M.filename_from_url = filename_from_url
M.natural_sort_key = natural_sort_key
M.extension_from_name = extension_from_name
M.get_extension = get_extension
M.truncated_utf8 = truncated_utf8
M.display_path = display_path
M.format_size = format_size
M.format_date = format_date

return M
