--[[
Cache layer for uosc_webdav_loader.

In-session memory cache (folder_cache) plus disk JSON cache with TTL, atomic
temp+rename writes, Windows rename fallback, and pruning by mtime. Also owns
last-directory persistence.
]]

local mp = require "mp"
local utils = require "mp.utils"
local msg = require "mp.msg"

local url = require "modules.url"
local config = require "modules.config"

local M = {}

local o = config.o

local is_windows = package.config:sub(1, 1) == "\\"

local folder_cache = {}
-- Insertion order of memory-cache keys (FIFO eviction, not LRU). Recursive
-- scans cache every visited folder; without a bound that can grow to
-- hundreds of MB on large libraries.
local folder_cache_order = {}
local MEMORY_CACHE_MAX = 1024
local DISK_CACHE_VERSION = 3


-- Insert `key` into the memory cache, evicting the oldest entries above
-- MEMORY_CACHE_MAX. Re-inserting an existing key keeps its original
-- position (still FIFO, documented as such — not LRU).
local function remember_in_memory(key, entry)
    if not folder_cache[key] then
        folder_cache_order[#folder_cache_order + 1] = key
    end

    folder_cache[key] = entry

    while #folder_cache_order > MEMORY_CACHE_MAX do
        local oldest = table.remove(folder_cache_order, 1)

        if oldest then
            folder_cache[oldest] = nil
        end
    end
end


-- Drop a key from both the cache and its order slot so the order array
-- never holds stale keys (which would otherwise accumulate unboundedly
-- as entries expire).
local function forget_in_memory(key)
    if not folder_cache[key] then
        return
    end

    folder_cache[key] = nil

    for index, ordered_key in ipairs(folder_cache_order) do
        if ordered_key == key then
            table.remove(folder_cache_order, index)
            break
        end
    end
end


----------------------------------------------------------------------
-- Path helpers
----------------------------------------------------------------------

local function expand_path(path)
    path = url.trim(path)

    if path == "" then
        return nil
    end

    local ok, expanded = pcall(mp.command_native, { "expand-path", path })

    if ok and type(expanded) == "string" and url.trim(expanded) ~= "" then
        return url.trim(expanded)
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

    cache_paths_ready = true

    return cache_paths
end


----------------------------------------------------------------------
-- Disk cache
----------------------------------------------------------------------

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
    local configured_root = url.trim(o.url)

    for _, node in ipairs(nodes) do
        if type(node) == "table"
            and type(node.url) == "string"
            and node.url ~= ""
            and (
                configured_root == ""
                or url.is_within_root(node.url, configured_root)
            )
        then
            local name = type(node.name) == "string"
                and node.name
                or url.filename_from_url(node.url)

            result[#result + 1] = {
                url = node.url,
                key = url.canonical_url(node.url),
                name = name,
                -- Disk cache already stores sort_key; recompute only when
                -- missing/old format entries lack it.
                sort_key = type(node.sort_key) == "string"
                    and node.sort_key
                    or url.natural_sort_key(name),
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
    local subtitles = sanitize_cached_nodes(entry.subtitles, false)

    if not files or not folders then
        return nil
    end

    return {
        time = time,
        files = files,
        folders = folders,
        subtitles = subtitles or {},
    }
end


local cache_write_warned = false
local cache_temp_counter = 0
local process_id = tostring(utils.getpid and utils.getpid() or "0")


local function warn_cache_write(path)
    if not cache_write_warned then
        cache_write_warned = true
        msg.warn("Could not write WebDAV cache file: " .. path)
    end
end


local function write_disk_cache(key, files, folders, subtitles, time)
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
        subtitles = subtitles or {},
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
        warn_cache_write(temp)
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
            warn_cache_write(target)
            return
        end
    end

    prune_cache()
end


----------------------------------------------------------------------
-- Memory + disk cache API
----------------------------------------------------------------------

-- files/folders arrays are copied both into and out of the cache, so every
-- caller (the populating listing and each later reader) owns its own array
-- and can sort, append to, or reassign it freely. The node tables inside
-- are still shared read-only: never mutate node fields.
local function copy_list(list)
    local out = {}

    for index = 1, #list do
        out[index] = list[index]
    end

    return out
end


local function cache_get(url_value)
    if o.cache_ttl <= 0 then
        return nil
    end

    local key = url.canonical_url(url_value)
    local entry = folder_cache[key]

    if entry and os.time() - entry.time <= o.cache_ttl then
        return {
            time = entry.time,
            files = copy_list(entry.files),
            folders = copy_list(entry.folders),
            subtitles = copy_list(entry.subtitles or {}),
        }
    end

    if entry then
        forget_in_memory(key)
    end

    entry = read_disk_cache(key)

    if entry then
        -- read_disk_cache returns freshly parsed arrays, safe to store as-is;
        -- this reader still gets its own copies below.
        remember_in_memory(key, entry)
        msg.verbose("WebDAV disk cache hit: " .. key)
        return {
            time = entry.time,
            files = copy_list(entry.files),
            folders = copy_list(entry.folders),
            subtitles = copy_list(entry.subtitles or {}),
        }
    end

    return nil
end


local function cache_set(url_value, files, folders, subtitles, persist)
    if o.cache_ttl <= 0 then
        return
    end

    local key = url.canonical_url(url_value)
    local time = os.time()
    subtitles = subtitles or {}

    -- Store copies: the caller keeps its own arrays (it hands them straight
    -- to the menu/state), and later readers get further copies from
    -- cache_get — no array is shared with the cache at any point.
    local entry = {
        time = time,
        files = copy_list(files),
        folders = copy_list(folders),
        subtitles = copy_list(subtitles),
    }

    remember_in_memory(key, entry)

    if persist ~= false then
        -- Defer JSON serialisation and the disk write by one tick so a large
        -- folder listing can be shown immediately instead of blocking the
        -- menu callback. `entry` owns copied arrays that are never mutated.
        mp.add_timeout(0, function()
            write_disk_cache(
                key,
                entry.files,
                entry.folders,
                entry.subtitles,
                time
            )
        end)
    end
end


----------------------------------------------------------------------
-- Last-directory persistence
----------------------------------------------------------------------

local last_dir_timer = nil


local function write_last_directory(url_value)
    if not o.remember_last_dir or not url_value then
        return
    end

    local paths = get_cache_paths()

    if not paths then
        return
    end

    local root = url.normalize_folder_url(o.url)

    if not root then
        return
    end

    local ok, data = pcall(utils.format_json, {
        version = 1,
        root = root,
        url = url.normalize_folder_url(url_value) or url_value,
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


local function remember_directory(url_value)
    if not o.remember_last_dir or not url_value then
        return
    end

    if last_dir_timer then
        last_dir_timer:kill()
    end

    last_dir_timer = mp.add_timeout(0.3, function()
        last_dir_timer = nil
        write_last_directory(url_value)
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
        or data.version ~= 1
        or type(data.root) ~= "string"
        or type(data.url) ~= "string"
    then
        return nil
    end

    local root = url.normalize_folder_url(o.url)

    if not root or not url.same_url(data.root, root) then
        return nil
    end

    local saved = url.normalize_folder_url(data.url)

    if not saved or not url.is_within_root(saved, root) then
        return nil
    end

    return saved
end


local function close_cleanup(current_url)
    if last_dir_timer then
        last_dir_timer:kill()
        last_dir_timer = nil
    end

    if current_url then
        -- On close, write synchronously so the last directory is persisted
        -- even if mpv exits immediately after the menu closes.
        write_last_directory(current_url)
    end
end


----------------------------------------------------------------------
-- Playback source memory
----------------------------------------------------------------------

-- `.strm` expansion replaces `path` with the resolved stream URL and keeps
-- the original WebDAV URL in `playlist-path` only during that playback.
-- Opening the resolved URL later (e.g. from a history menu) loses the WebDAV
-- context. Persist a small target -> source map so subtitle matching can
-- recover the directory. Sources are stored without credentials; auth is
-- re-applied to the subtitle URL by http.with_auth.
local SOURCE_MAP_VERSION = 1
local SOURCE_MAP_MAX = 256
local source_map = nil
local source_order = {}
local source_write_warned = false


local function source_map_path()
    local paths = get_cache_paths()

    return paths and utils.join_path(paths.cache_dir, "sources.json") or nil
end


local function load_source_map()
    if source_map then
        return source_map
    end

    source_map = {}

    local path = source_map_path()
    local content = path and read_text_file(path)

    if not content then
        return source_map
    end

    local ok, data = pcall(utils.parse_json, content)

    if not ok
        or type(data) ~= "table"
        or data.version ~= SOURCE_MAP_VERSION
        or type(data.entries) ~= "table"
    then
        return source_map
    end

    for _, entry in ipairs(data.entries) do
        if type(entry) == "table"
            and type(entry.target) == "string"
            and type(entry.source) == "string"
        then
            local target = url.canonical_url(entry.target)

            if target ~= "" and source_map[target] == nil then
                source_map[target] = entry.source
                source_order[#source_order + 1] = target
            end
        end
    end

    return source_map
end


local function write_source_map()
    local path = source_map_path()

    if not path then
        return
    end

    local entries = {}

    for _, target in ipairs(source_order) do
        local entry = source_map[target]

        if entry then
            entries[#entries + 1] = {
                target = target,
                source = entry,
            }
        end
    end

    local ok, data = pcall(utils.format_json, {
        version = SOURCE_MAP_VERSION,
        entries = entries,
    })

    if not ok or type(data) ~= "string" then
        return
    end

    local wrote, result = pcall(write_text_file, path, data)

    if (not wrote or result ~= true) and not source_write_warned then
        source_write_warned = true
        msg.warn("Could not write WebDAV source map: " .. path)
    end
end


-- Remember the WebDAV file a resolved playback URL came from. Keys strip
-- credentials and query strings (signed URLs change between sessions), so
-- history entries keep matching even when the target URL is refreshed.
local function remember_source(target_url, source_url)
    local target = url.canonical_url(target_url)
    local source = url.strip_userinfo(source_url or "")

    if target == "" or not source:match("^https?://") then
        return
    end

    local map = load_source_map()
    local existing = map[target]

    if existing == source then
        return
    end

    if not existing then
        source_order[#source_order + 1] = target
    end

    map[target] = source

    while #source_order > SOURCE_MAP_MAX do
        local oldest = table.remove(source_order, 1)

        if oldest then
            map[oldest] = nil
        end
    end

    write_source_map()
end


local function get_source(target_url)
    local target = url.canonical_url(target_url)

    if target == "" then
        return nil
    end

    local map = load_source_map()

    return map[target]
end


-- Public surface: only the entry points other modules call. Everything else
-- (path helpers, disk IO, pruning) stays module-private.
M.cache_get = cache_get
M.cache_set = cache_set
M.remember_directory = remember_directory
M.load_last_directory = load_last_directory
M.close_cleanup = close_cleanup
M.remember_source = remember_source
M.get_source = get_source

return M
