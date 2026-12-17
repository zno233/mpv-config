--[[
Recursive scan layer for uosc_webdav_loader.

Concurrency-limited, cancellable folder crawls (manual only), per-folder
PROPFIND listing with cache, and progressive progress updates during search.
]]

local mp = require "mp"
local msg = require "mp.msg"

local url = require "modules.url"
local http = require "modules.http"
local cache = require "modules.cache"
local state = require "modules.state"
local xml = require "modules.xml"
local config = require "modules.config"
local bus = require "modules.bus"

local notify = require("modules.notify").notify

local M = {}

local o = config.o

local ext_set = {}
local ext_set_empty = true

for extension in (o.extensions or ""):gmatch("[^,]+") do
    extension = url.trim(extension):lower()

    if extension ~= "" then
        ext_set[extension] = true
        ext_set_empty = false
    end
end


----------------------------------------------------------------------
-- Node building
----------------------------------------------------------------------

local function node_less(left, right)
    if left.sort_key == right.sort_key then
        return left.url < right.url
    end

    return left.sort_key < right.sort_key
end


local function build_node(node_url, name, is_dir, size, modified, key)
    name = name or url.filename_from_url(node_url)

    return {
        url = node_url,
        key = key or url.canonical_url(node_url),
        name = name,
        sort_key = url.natural_sort_key(name),
        is_dir = is_dir == true,
        size = size,
        modified = modified,
    }
end


local function make_nodes(folder_url, entries)
    local files = {}
    local folders = {}
    local subtitles = {}
    local base_key = url.canonical_url(folder_url)

    for _, entry in ipairs(entries) do
        local full = url.url_join(folder_url, entry.href)

        if full and full ~= "" then
            local key = url.canonical_url(full)

            -- Directory listings are server-controlled. Ignore any entry that
            -- resolves outside the configured WebDAV root: this prevents a
            -- malicious/odd server from making the recursive scan crawl
            -- arbitrary external URLs and keeps cached nodes trustworthy.
            if key ~= base_key
                and key ~= ""
                and url.is_within_root(full, o.url)
            then
                if entry.is_dir then
                    full = url.normalize_folder_url(full) or full
                    local name = url.filename_from_url(full)

                    -- normalize_folder_url only strips query/fragment and
                    -- ensures a trailing slash, so canonical(normalize(x)) ==
                    -- canonical(x): the key computed above is still valid.
                    folders[#folders + 1] = build_node(
                        full,
                        name,
                        true,
                        nil,
                        entry.modified,
                        key
                    )
                else
                    local name = url.filename_from_url(full)
                    local extension = url.extension_from_name(name)

                    if config.is_subtitle_extension(extension) then
                        -- Keep subtitles out of the media menu, but cache them
                        -- alongside the folder so playback can find sibling
                        -- subtitle files without another PROPFIND.
                        subtitles[#subtitles + 1] = build_node(
                            full,
                            name,
                            false,
                            entry.size,
                            entry.modified,
                            key
                        )
                    elseif ext_set_empty or ext_set[extension] then
                        -- `full` is not rewritten for files, so the `key`
                        -- computed above can be reused instead of re-canonicalizing.
                        files[#files + 1] = build_node(
                            full,
                            name,
                            false,
                            entry.size,
                            entry.modified,
                            key
                        )
                    end
                end
            end
        end
    end

    table.sort(files, node_less)
    table.sort(folders, node_less)
    -- Subtitles are only consumed by the matcher, which ranks candidates
    -- itself; keeping them unsorted avoids a pointless sort on sub-heavy folders.

    return files, folders, subtitles
end


----------------------------------------------------------------------
-- Single-folder listing (with cache)
----------------------------------------------------------------------

local function list_folder(folder_url, opts, callback)
    opts = opts or {}

    local cached = not opts.force and cache.cache_get(folder_url)

    if cached then
        mp.add_timeout(0, function()
            if opts.is_cancelled and opts.is_cancelled() then
                return
            end

            callback(
                true,
                cached.files,
                cached.folders,
                cached.subtitles or {},
                nil
            )
        end)

        return nil
    end

    -- Pick up runtime changes to mpv's `sub-auto-exts` once per folder
    -- request instead of once per entry/folder, unless the caller already
    -- refreshed it for a batch (recursive scan, subtitle auto-load).
    if opts.refresh_subtitles ~= false then
        config.refresh_subtitle_extensions()
    end

    local handle, start_error

    handle, start_error = http.propfind(folder_url, function(ok, body, status, err)
        if opts.on_handle then
            opts.on_handle(handle, true)
        end

        if opts.is_cancelled and opts.is_cancelled() then
            return
        end

        if not ok then
            callback(false, nil, nil, nil, err or "request failed")
            return
        end

        if not body or url.trim(body) == "" then
            callback(false, nil, nil, nil, "Empty PROPFIND response")
            return
        end

        local entries, parse_error = xml.parse_multistatus(body)

        if not entries then
            callback(false, nil, nil, nil, parse_error)
            return
        end

        local files, folders, subtitles = make_nodes(folder_url, entries)

        cache.cache_set(
            folder_url,
            files,
            folders,
            subtitles,
            opts.persist_cache ~= false
        )
        callback(true, files, folders, subtitles, nil)
    end)

    if not handle then
        callback(false, nil, nil, nil, start_error or "Failed to start curl")
        return nil
    end

    if opts.on_handle then
        opts.on_handle(handle, false)
    end

    return handle
end


----------------------------------------------------------------------
-- Scheduler
----------------------------------------------------------------------

local function new_scheduler(limit)
    return {
        limit = limit,
        active = 0,
        queue = {},
        head = 1,
        tail = 0,
        running = false,
    }
end


local function scheduler_run(scheduler)
    if scheduler.running then
        return
    end

    scheduler.running = true

    while scheduler.active < scheduler.limit
        and scheduler.head <= scheduler.tail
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

            -- Avoid recursive scheduler_run calls when a task completes
            -- synchronously (e.g. a request fails before returning). The
            -- outer loop will pick up the next queued task.
            if not scheduler.running then
                scheduler_run(scheduler)
            end
        end

        local ok, err = pcall(task, release)

        if not ok then
            release()
            msg.error("WebDAV scan task error: " .. tostring(err))
        end
    end

    if scheduler.head > scheduler.tail then
        scheduler.queue = {}
        scheduler.head = 1
        scheduler.tail = 0
    end

    scheduler.running = false
end


local function scheduler_push(scheduler, task)
    scheduler.tail = scheduler.tail + 1
    scheduler.queue[scheduler.tail] = task
    scheduler_run(scheduler)
end


local function add_scan_error(context, folder_url, err)
    if #context.errors >= 20 then
        return
    end

    local text = tostring(folder_url) .. " -> " .. tostring(err)
    context.errors[#context.errors + 1] = text
    msg.warn("WebDAV scan error: " .. text)
end


----------------------------------------------------------------------
-- Recursive scan
----------------------------------------------------------------------

local function start_recursive_scan(force, opts)
    opts = opts or {}

    local search_text = url.trim(opts.search or "")
    local search_query = search_text:lower()
    local is_search = search_query ~= ""
    local reset = opts.reset ~= false

    local root = url.normalize_folder_url(opts.start_url or o.url)
    local configured_root = url.normalize_folder_url(o.url)

    if not root or not configured_root then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    -- Defense in depth: a stale caller or a server-provided start URL must
    -- never make the recursive scan leave the configured WebDAV root.
    if not url.is_within_root(root, configured_root) then
        notify("WebDAV: scan root is outside the configured root.", 5)
        return
    end

    state.cancel_work()

    -- Refresh once for the whole crawl rather than once per folder listing.
    config.refresh_subtitle_extensions()

    local generation = state.request_generation()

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
        -- Set whenever a matched file/folder is appended, so the 1 Hz
        -- progress tick can skip the O(n log n) re-sort when nothing new
        -- arrived (progress counters still change as folders are scanned).
        results_dirty = false,
    }

    state.set_crawl(context)
    state.set_view(is_search and "search" or "all")
    state.set_loading(true)
    state.clear_error()
    state.clear_errors()
    state.set_files({})
    state.set_folders({})
    state.set_folder_set({})
    state.set_progress({ folders = 0, files = 0 })
    state.set_current_url(root)
    state.set_root_url(configured_root)

    if is_search then
        state.set_search_query(search_text)
        state.set_search_origin(root)
    else
        state.set_search_query("")
        state.set_search_origin(nil)
        state.clear_history()
    end

    local function is_cancelled()
        return context.cancelled or state.is_stale(generation)
    end

    local function sort_results()
        table.sort(context.files, node_less)
        table.sort(context.folders, node_less)
    end

    local function finish()
        if context.finished then
            return
        end

        context.finished = true

        if is_cancelled() then
            return
        end

        state.clear_crawl()
        state.set_loading(false)
        state.set_errors(context.errors)
        state.set_progress({
            folders = context.folders_scanned,
            files = #context.files,
        })

        sort_results()
        state.set_files(context.files)

        if is_search then
            state.set_folders(context.folders)
            state.set_folder_set(context.folder_set)
            state.clear_error()
        else
            state.set_folders({})
            state.set_folder_set({})

            if #context.files == 0 then
                state.set_error(context.errors[1] or "No media files found")
            else
                state.clear_error()
            end
        end

        bus.send_menu(false)

        if is_search then
            notify(
                string.format(
                    "WebDAV: %d match(es) in %d folder(s)",
                    #context.files + #context.folders,
                    context.folders_scanned
                ),
                3
            )
        elseif state.get_error() then
            notify("WebDAV: " .. state.get_error(), 6)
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

    -- Add a node to a result list without inserting duplicates. Keeping the
    -- key check here (rather than in every caller) makes the crawl idempotent
    -- even when a server returns overlapping aliases for the same path.
    local function add_unique(set_table, target_list, key, node)
        if key and not set_table[key] then
            set_table[key] = true
            context.results_dirty = true
            target_list[#target_list + 1] = node
        end
    end

    local function task_done()
        if context.cancelled or state.is_stale(generation) then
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

        if now - context.last_progress < 1.0 then
            return
        end

        context.last_progress = now

        if is_search and context.results_dirty then
            -- Show matches as they arrive instead of waiting for the whole
            -- tree crawl to finish. Large WebDAV libraries can take minutes.
            -- Only pay the sort when new matches actually arrived since the
            -- last tick; scanning folders without matches must stay cheap.
            context.results_dirty = false
            sort_results()

            state.set_files(context.files)
            state.set_folders(context.folders)
            state.set_folder_set(context.folder_set)
        end

        state.set_progress({
            folders = context.folders_scanned,
            files = is_search
                and (#context.files + #context.folders)
                or #context.files,
        })

        bus.send_menu(false)
    end

    local crawl_folder

    crawl_folder = function(folder_url, depth, relative)
        if is_cancelled() then
            return
        end

        if not url.is_within_root(folder_url, configured_root) then
            return
        end

        local key = url.canonical_url(folder_url)

        if key == "" or context.visited[key] then
            return
        end

        context.visited[key] = true

        if context.folders_scanned + context.pending >= o.max_folders then
            if not context.limit_reached then
                context.limit_reached = true
                add_scan_error(
                    context,
                    folder_url,
                    string.format(
                        "folder limit (%d) reached",
                        o.max_folders
                    )
                )
            end

            return
        end

        push(function(done)
            list_folder(folder_url, {
                force = force,
                -- A recursive scan can visit thousands of folders. Keep those
                -- listings in memory for this session, but only persist the
                -- folders the user actually browses to disk.
                persist_cache = false,
                refresh_subtitles = false,
                is_cancelled = is_cancelled,
                on_handle = state.track_handle,
            }, function(ok, files, folders, _subtitles, err)
                if is_cancelled() then
                    done()
                    return
                end

                context.folders_scanned = context.folders_scanned + 1

                if not ok then
                    add_scan_error(context, folder_url, err or "request failed")
                else
                    for _, node in ipairs(files or {}) do
                        if not is_search
                            or node.name:lower():find(search_query, 1, true)
                        then
                            add_unique(context.file_set, context.files,
                                node.key, {
                                    url = node.url,
                                    key = node.key,
                                    name = node.name,
                                    sort_key = relative ~= ""
                                        and url.natural_sort_key(
                                            relative .. "/" .. node.name
                                        )
                                        or node.sort_key,
                                    relative = relative,
                                    size = node.size,
                                    modified = node.modified,
                                })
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
                                add_unique(context.folder_set,
                                    context.folders, folder.key, {
                                        url = folder.url,
                                        key = folder.key,
                                        name = folder.name,
                                        sort_key = url.natural_sort_key(
                                            child_relative
                                        ),
                                        relative = relative,
                                        is_dir = true,
                                        modified = folder.modified,
                                    })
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

    bus.activate_loading_view(reset)
    crawl_folder(root, 0, "")
end

M.list_folder = list_folder
M.start_recursive_scan = start_recursive_scan

return M
