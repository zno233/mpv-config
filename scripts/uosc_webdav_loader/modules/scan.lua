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


local function make_nodes(
    folder_url,
    entries,
    previous_files,
    previous_folders,
    previous_subtitles
)
    local files = {}
    local folders = {}
    local subtitles = {}
    local base_key = url.canonical_url(folder_url)

    -- Reuse unchanged node tables while building, before natural_sort_key()
    -- and hint/icon display caches are recomputed. The menu display cache is
    -- keyed by node table, so this keeps both sorting and rendering cheap
    -- when a refreshed folder only has a few changed entries.
    local previous_by_key = {}

    local function remember_previous(previous_nodes)
        for _, node in ipairs(previous_nodes or {}) do
            local key = node.key or node.url

            if key then
                previous_by_key[key] = node
            end
        end
    end

    if previous_files or previous_folders or previous_subtitles then
        remember_previous(previous_files)
        remember_previous(previous_folders)
        remember_previous(previous_subtitles)
    end

    local function reused_node(
        previous,
        node_url,
        name,
        is_dir,
        size,
        modified,
        key
    )
        if previous
            and previous.url == node_url
            and previous.name == name
            and previous.is_dir == is_dir
            and previous.size == size
            and previous.modified == modified
        then
            return previous
        end

        return build_node(node_url, name, is_dir, size, modified, key)
    end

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
                local previous = previous_by_key[key]

                if entry.is_dir then
                    full = url.normalize_folder_url(full) or full
                    local name = url.filename_from_url(full)

                    -- normalize_folder_url only strips query/fragment and
                    -- ensures a trailing slash, so canonical(normalize(x)) ==
                    -- canonical(x): the key computed above is still valid.
                    folders[#folders + 1] = reused_node(
                        previous,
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
                        subtitles[#subtitles + 1] = reused_node(
                            previous,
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
                        files[#files + 1] = reused_node(
                            previous,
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


local function parse_folder_response(folder_url, body, previous)
    if not body or url.trim(body) == "" then
        return nil, nil, nil, "Empty PROPFIND response"
    end

    local entries, parse_error = xml.parse_multistatus(body)

    if not entries then
        return nil, nil, nil, parse_error
    end

    local files, folders, subtitles = make_nodes(
        folder_url,
        entries,
        previous and previous.files,
        previous and previous.folders,
        previous and previous.subtitles
    )

    return files, folders, subtitles, nil
end


----------------------------------------------------------------------
-- Single-folder listing (with cache)
----------------------------------------------------------------------

local function list_folder(folder_url, opts, callback)
    opts = opts or {}

    local cached, cached_is_stale = nil, false

    if opts.stale_while_revalidate then
        -- Read fresh or stale up front; stale listings are painted at once
        -- and refreshed below.
        cached, cached_is_stale = cache.cache_get(folder_url, true)
    elseif not opts.force then
        cached = cache.cache_get(folder_url)
    end

    local function deliver_cached(meta)
        if opts.sync_cache then
            if opts.is_cancelled and opts.is_cancelled() then
                return
            end

            callback(
                true,
                cached.files,
                cached.folders,
                cached.subtitles or {},
                nil,
                meta
            )
            return
        end

        mp.add_timeout(0, function()
            if opts.is_cancelled and opts.is_cancelled() then
                return
            end

            callback(
                true,
                cached.files,
                cached.folders,
                cached.subtitles or {},
                nil,
                meta
            )
        end)
    end

    if cached and not opts.force and not cached_is_stale then
        deliver_cached({ stale = false })
        return nil
    end

    local served_stale = false

    if opts.stale_while_revalidate
        and cached
        and (opts.force or cached_is_stale)
    then
        served_stale = true
        deliver_cached({ stale = true })
    end

    local function deliver_error(err, status)
        callback(
            false,
            nil,
            nil,
            nil,
            err or "request failed",
            { stale_served = served_stale, status = tonumber(status) }
        )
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
            deliver_error(err, status)
            return
        end

        local files, folders, subtitles, parse_error = parse_folder_response(
            folder_url,
            body,
            cached
        )

        if parse_error then
            deliver_error(parse_error, status)
            return
        end

        cache.cache_set(
            folder_url,
            files,
            folders,
            subtitles,
            opts.persist_cache ~= false
        )
        callback(
            true,
            files,
            folders,
            subtitles,
            nil,
            { stale = false, background = served_stale }
        )
    end)

    if not handle then
        deliver_error(start_error or "Failed to start curl")
        return nil
    end

    if opts.on_handle then
        opts.on_handle(handle, false)
    end

    return handle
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
        started = 0,
        files = {},
        file_set = {},
        folders = {},
        folder_set = {},
        visited = {},
        errors = {},
        root = root,
        limit_reached = false,
        queue = {},
        queue_head = 1,
        queue_tail = 0,
        batch_active = false,
        -- libcurl reuses connections for URLs queued inside one `curl
        -- --parallel` invocation. Allow several concurrency waves per batch so
        -- wide levels actually benefit from connection reuse, while keeping
        -- each batch bounded for responsive progress updates.
        batch_limit = math.max(1, math.min(64, o.max_concurrent * 4)),
        last_progress = 0,
        -- Set whenever a matched file/folder is appended, so the 1 Hz
        -- progress tick can skip the O(n log n) re-sort when nothing new
        -- arrived (progress counters still change as folders are scanned).
        results_dirty = false,
    }

    -- state.cancel_work only invokes this callback and then aborts tracked
    -- handles (including an in-flight batch curl process).
    function context.cancel()
        context.cancelled = true
        context.queue = {}
        context.queue_head = 1
        context.queue_tail = 0
        context.pending = 0
        context.batch_active = false
    end

    state.set_crawl(context)
    state.set_view(is_search and "search" or "all")
    state.set_loading(true)
    state.set_cache_stale(false)
    state.set_refreshing(false)
    state.set_refresh_error(nil)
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

    local function enqueue_folder(folder_url, depth, relative)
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

        if context.started >= o.max_folders then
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

        context.started = context.started + 1
        context.pending = context.pending + 1
        context.queue_tail = context.queue_tail + 1
        context.queue[context.queue_tail] = {
            url = folder_url,
            depth = depth,
            relative = relative,
        }
    end

    local function complete_job(job, ok, files, folders, err)
        if is_cancelled() then
            return
        end

        context.folders_scanned = context.folders_scanned + 1

        if not ok then
            add_scan_error(context, job.url, err or "request failed")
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
                            sort_key = job.relative ~= ""
                                and url.natural_sort_key(
                                    job.relative .. "/" .. node.name
                                )
                                or node.sort_key,
                            relative = job.relative,
                            size = node.size,
                            modified = node.modified,
                        })
                end
            end

            if job.depth < o.max_depth then
                for _, folder in ipairs(folders or {}) do
                    local child_relative

                    if job.relative == "" then
                        child_relative = folder.name
                    else
                        child_relative = job.relative .. "/" .. folder.name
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
                                relative = job.relative,
                                is_dir = true,
                                modified = folder.modified,
                            })
                    end

                    enqueue_folder(
                        folder.url,
                        job.depth + 1,
                        child_relative
                    )
                end
            end
        end

        maybe_update_progress()
        context.pending = math.max(0, context.pending - 1)

        if context.pending == 0 then
            finish()
        end
    end

    local pump

    pump = function()
        if context.batch_active or context.finished or is_cancelled() then
            return
        end

        local network_jobs = {}
        local network_urls = {}
        local dequeued = 0

        while context.queue_head <= context.queue_tail
            and dequeued < context.batch_limit
        do
            local job = context.queue[context.queue_head]
            context.queue[context.queue_head] = nil
            context.queue_head = context.queue_head + 1
            dequeued = dequeued + 1

            -- Recursive scans can visit thousands of folders. Keep those
            -- listings in memory for this session, but only persist folders
            -- the user actually browses to disk.
            local cached = not force and cache.cache_get(job.url)

            if cached then
                mp.add_timeout(0, function()
                    if is_cancelled() then
                        return
                    end

                    complete_job(
                        job,
                        true,
                        cached.files,
                        cached.folders,
                        nil
                    )
                    pump()
                end)
            else
                network_jobs[#network_jobs + 1] = job
                network_urls[#network_urls + 1] = job.url
            end
        end

        if #network_jobs == 0 then
            return
        end

        context.batch_active = true

        local handle
        local start_error
        local callback_finished = false

        handle, start_error = http.propfind_batch(
            network_urls,
            function(results)
                callback_finished = true
                context.batch_active = false

                if handle then
                    state.track_handle(handle, true)
                end

                if is_cancelled() then
                    return
                end

                for index, job in ipairs(network_jobs) do
                    local result = results[index] or {
                        ok = false,
                        err = "missing batch response",
                    }

                    if result.ok then
                        local files, folders, subtitles, parse_error =
                            parse_folder_response(job.url, result.body)

                        if parse_error then
                            complete_job(
                                job,
                                false,
                                nil,
                                nil,
                                parse_error
                            )
                        else
                            cache.cache_set(
                                job.url,
                                files,
                                folders,
                                subtitles,
                                false
                            )
                            complete_job(job, true, files, folders, nil)
                        end
                    else
                        complete_job(
                            job,
                            false,
                            nil,
                            nil,
                            result.err
                        )
                    end
                end

                pump()
            end
        )

        if callback_finished then
            -- Synchronous completion: never track an already-finished handle.
            return
        end

        if not handle then
            context.batch_active = false
            local message = start_error or "Failed to start curl"

            for _, job in ipairs(network_jobs) do
                complete_job(job, false, nil, nil, message)
            end

            pump()
            return
        end

        state.track_handle(handle)
    end

    bus.activate_loading_view(reset)
    enqueue_folder(root, 0, "")
    pump()
end

M.list_folder = list_folder
M.start_recursive_scan = start_recursive_scan

return M
