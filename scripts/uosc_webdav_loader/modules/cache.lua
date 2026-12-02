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
local DISK_CACHE_VERSION = 1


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

    for _, node in ipairs(nodes) do
        if type(node) == "table"
            and type(node.url) == "string"
            and node.url ~= ""
        then
            local name = type(node.name) == "string"
                and node.name
                or url.filename_from_url(node.url)

            result[#result + 1] = {
                url = node.url,
                key = url.canonical_url(node.url),
                name = name,
                sort_key = url.natural_sort_key(name),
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


----------------------------------------------------------------------
-- Memory + disk cache API
----------------------------------------------------------------------

local function cache_get(url_value)
    if o.cache_ttl <= 0 then
        return nil
    end

    local key = url.canonical_url(url_value)
    local entry = folder_cache[key]

    if entry and os.time() - entry.time <= o.cache_ttl then
        -- Return a shallow copy so callers cannot mutate the cached entry's
        -- top-level fields. The nested files/folders tables are shared
        -- read-only; callers must not append to or reassign them.
        return {
            time = entry.time,
            files = entry.files,
            folders = entry.folders,
        }
    end

    if entry then
        folder_cache[key] = nil
    end

    entry = read_disk_cache(key)

    if entry then
        local copy = {
            time = entry.time,
            files = entry.files,
            folders = entry.folders,
        }
        folder_cache[key] = copy
        msg.verbose("WebDAV disk cache hit: " .. key)
        return copy
    end

    return nil
end


local function cache_set(url_value, files, folders, persist)
    if o.cache_ttl <= 0 then
        return
    end

    local key = url.canonical_url(url_value)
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


M.expand_path = expand_path
M.is_absolute_path = is_absolute_path
M.read_text_file = read_text_file
M.write_text_file = write_text_file
M.ensure_directory = ensure_directory
M.get_cache_paths = get_cache_paths
M.cache_hash = cache_hash
M.cache_file_path = cache_file_path
M.sanitize_cached_nodes = sanitize_cached_nodes
M.prune_cache = prune_cache
M.read_disk_cache = read_disk_cache
M.write_disk_cache = write_disk_cache
M.cache_get = cache_get
M.cache_set = cache_set
M.write_last_directory = write_last_directory
M.remember_directory = remember_directory
M.load_last_directory = load_last_directory

return M
