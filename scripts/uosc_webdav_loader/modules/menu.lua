--[[
Menu rendering, navigation, and search for uosc_webdav_loader.

Builds uosc Menu API items for browse / all / search views, handles folder
navigation (navigate_to / go_back / refresh / switch_mode), owns `close_menu`,
and provides the recursive-search entry point.
]]

local mp = require "mp"
local msg = require "mp.msg"

local url = require "modules.url"
local state = require "modules.state"
local cache = require "modules.cache"
local scan = require "modules.scan"
local bus = require "modules.bus"
local config = require "modules.config"

local M = {}

local o = config.o

local MENU_TYPE = state.MENU_TYPE
local COMMAND_PREFIX = state.COMMAND_PREFIX

-- One-shot cursor target for the next menu build. Set right before a freshly
-- loaded directory is published; build_menu_data consumes it and reports the
-- resulting item index back to bus, which moves the cursor there. Rebuilds
-- caused by playlist sync or live scan updates leave this empty so they don't
-- steal the selection.
local pending_focus_url = nil
local pending_select_content = false

local notify = require("modules.notify").notify

local AUDIO_EXTENSIONS = {
    mp3 = true, flac = true, aac = true, ogg = true, m4a = true,
    wav = true, opus = true, wma = true, ape = true, alac = true,
    dts = true, ac3 = true, mka = true,
}

local IMAGE_EXTENSIONS = {
    jpg = true, jpeg = true, png = true, webp = true, gif = true,
    bmp = true, avif = true,
}


----------------------------------------------------------------------
-- Item helpers
----------------------------------------------------------------------

local function media_icon(node_url)
    local extension = url.get_extension(node_url)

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
        parts[#parts + 1] = url.truncated_utf8(node.relative, 48)
    end

    local size = url.format_size(node.size)

    if size then
        parts[#parts + 1] = size
    end

    local date = url.format_date(node.modified)

    if date and not include_relative then
        parts[#parts + 1] = date
    end

    if #parts == 0 then
        return nil
    end

    return table.concat(parts, " · ")
end


-- Per-node display memo. The menu is rebuilt up to 1 Hz during scans with as
-- many as `max_items` rows, and media_icon/item_hint depend only on
-- immutable node fields — so compute them once per node. Weak keys let the
-- entries vanish together with the node tables they describe (each rebuild
-- of a listing replaces them wholesale).
local display_cache = setmetatable({}, { __mode = "k" })

local function cached_display(node, field, compute)
    local entry = display_cache[node]

    if not entry then
        entry = {}
        display_cache[node] = entry
    end

    local value = entry[field]

    if value == nil then
        value = compute()
        -- `false` is the sentinel for "computed to nil" so a nil hint is not
        -- recomputed on every rebuild.
        entry[field] = value == nil and false or value
    end

    return value == false and nil or value
end


local function node_icon(node)
    return cached_display(node, "icon", function()
        return media_icon(node.url)
    end)
end


local function node_hint(node, include_relative)
    return cached_display(
        node,
        include_relative and "hint_rel" or "hint",
        function()
            return item_hint(node, include_relative)
        end
    )
end


-- Four immutable action templates keyed by [added][selected]. Menu rows only
-- serialize these tables to JSON; reusing them avoids allocating three action
-- tables for every file row on every 1 Hz scan rebuild.
local FILE_ACTIONS = {}

for _, added in ipairs({ false, true }) do
    local added_index = added and 1 or 0
    FILE_ACTIONS[added_index] = {}

    for _, selected in ipairs({ false, true }) do
        local selected_index = selected and 1 or 0
        FILE_ACTIONS[added_index][selected_index] = {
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
end


local function file_actions(node)
    local key = node.key or url.canonical_url(node.url)
    local added = state.is_added_key(key)
    local selected = state.is_selected_key(key)

    return FILE_ACTIONS[added and 1 or 0][selected and 1 or 0]
end


local function file_item(node, include_relative)
    return {
        title = node.name,
        icon = node_icon(node),
        hint = node_hint(node, include_relative),
        value = node.url,
        actions = file_actions(node),
        keep_open = true,
    }
end


local function folder_item(node, include_relative)
    local hint = "Folder"

    if include_relative and node.relative and node.relative ~= "" then
        hint = url.truncated_utf8(node.relative, 48)
    end

    return {
        title = node.name,
        icon = "folder",
        hint = hint,
        value = node.url,
        keep_open = true,
    }
end


----------------------------------------------------------------------
-- Menu close
----------------------------------------------------------------------

-- uosc emits one `close` callback for every menu it closes. Track how many
-- of those we caused ourselves (open-menu replacement or close-menu), so a
-- late close event cannot tear down the next menu.
local function close_menu()
    if not state.is_open() then
        return
    end

    -- Capture the current directory before teardown: reset_browser_state
    -- clears current_url, so cleanup must run against the saved value.
    if state.is_menu_opened() then
        state.inc_pending_closes()
    end

    local was_stale = state.is_cache_stale()
    local closed_url = state.close_session(function()
        mp.commandv("script-message-to", "uosc", "close-menu", MENU_TYPE)
    end)

    -- An unconfirmed stale listing must not become last_directory.
    if was_stale then
        cache.close_cleanup(nil)
    else
        cache.close_cleanup(closed_url)
    end
end


----------------------------------------------------------------------
-- Navigation
----------------------------------------------------------------------

-- A background refresh reuses unchanged node tables during make_nodes, so
-- identity comparison detects an unchanged listing without scanning every
-- metadata field again.
local function same_node_lists(current, incoming)
    if #current ~= #incoming then
        return false
    end

    for index = 1, #current do
        if current[index] ~= incoming[index] then
            return false
        end
    end

    return true
end


local function publish_listing(files, folders)
    state.set_loading(false)
    state.set_files(files or {})
    state.set_folders(folders or {})
    state.set_folder_set({})

    local new_folder_set = {}

    for _, node in ipairs(state.get_folders()) do
        new_folder_set[node.key] = true
    end

    state.set_folder_set(new_folder_set)
    state.set_progress(nil)
end


local function send_navigation_menu(nav)
    local reset = not nav.initial_menu_sent and not nav.is_refresh
    nav.initial_menu_sent = true
    bus.send_menu(reset)
end


local navigate_to


local function is_definitive_failure(status)
    status = tonumber(status)

    return status == 401
        or status == 403
        or status == 404
        or status == 405
        or status == 410
end


local function handle_navigation_error(nav, err)
    local folder_url = nav.folder_url
    local opts = nav.opts
    local meta = nav.meta or {}
    local status = tonumber(meta.status)
    local definitive = status ~= nil and is_definitive_failure(status)
    local stale_was_served = nav.served_stale or meta.stale_served == true

    if definitive then
        -- The folder no longer exists or is no longer accessible; do not let
        -- a cached listing or remembered last directory resurrect it.
        cache.invalidate_directory(folder_url)
    end

    -- A transient background refresh failure keeps the usable cached
    -- listing, but surfaces the failure in the menu and allows a retry.
    if stale_was_served and not definitive then
        local message = tostring(err or "request failed")

        state.set_refreshing(false)
        state.set_cache_stale(true)
        state.set_refresh_error(message)
        msg.warn(
            string.format(
                "WebDAV refresh failed for %s (showing cached listing): %s",
                folder_url,
                message
            )
        )
        send_navigation_menu(nav)
        return
    end

    state.set_loading(false)
    state.set_cache_stale(false)
    state.set_refreshing(false)
    state.set_refresh_error(nil)

    if opts.fallback and not url.same_url(folder_url, opts.fallback) then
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

    state.set_error(tostring(err or "Folder scan failed"))
    state.set_files({})
    state.set_folders({})
    state.set_folder_set({})

    msg.error(
        string.format(
            "WebDAV folder scan failed for %s: %s",
            folder_url,
            state.get_error()
        )
    )

    send_navigation_menu(nav)
    notify("WebDAV: " .. state.get_error(), 6)
end


local function handle_navigation_result(nav, ok, files, folders, err, meta)
    if state.is_stale(nav.generation) then
        return
    end

    local folder_url = nav.folder_url
    local opts = nav.opts
    nav.meta = meta

    -- Stale-while-revalidate: show the cached listing immediately, then
    -- publish the refreshed result in a second callback when it arrives.
    if ok and meta and meta.stale then
        nav.served_stale = true
        state.set_cache_stale(true)
        state.set_refreshing(true)
        state.set_refresh_error(nil)
        publish_listing(files, folders)

        if not nav.is_refresh or opts.focus_url then
            pending_focus_url = opts.focus_url
            pending_select_content = true
        end

        send_navigation_menu(nav)

        -- Do not persist the directory until the refresh confirms it still
        -- exists; a deleted folder must not survive in last_directory.
        msg.info(
            string.format(
                "WebDAV cached listing: %s (%d folders, %d files)",
                folder_url,
                #state.get_folders(),
                #state.get_files()
            )
        )
        return
    end

    if not ok then
        handle_navigation_error(nav, err)
        return
    end

    state.set_cache_stale(false)
    state.set_refreshing(false)
    state.set_refresh_error(nil)

    if nav.served_stale
        and not opts.focus_url
        and same_node_lists(state.get_files(), files or {})
        and same_node_lists(state.get_folders(), folders or {})
    then
        msg.verbose(
            "WebDAV folder listing unchanged: " .. folder_url
        )
        -- Rebuild once so the "refreshing/cached" indicator disappears even
        -- when the listing itself did not change.
        send_navigation_menu(nav)
        cache.remember_directory(folder_url)
        return
    end

    publish_listing(files, folders)

    -- Select the folder we navigated up from (if any), otherwise the first
    -- content row, so Enter does something useful right away. A plain refresh
    -- (or background update after a stale paint) keeps the cursor where the
    -- user left it.
    if not nav.served_stale and (not nav.is_refresh or opts.focus_url) then
        pending_focus_url = opts.focus_url
        pending_select_content = true
    end

    send_navigation_menu(nav)
    cache.remember_directory(folder_url)

    msg.info(
        string.format(
            "WebDAV folder loaded: %s (%d folders, %d files)",
            folder_url,
            #state.get_folders(),
            #state.get_files()
        )
    )
end


navigate_to = function(folder_url, opts)
    opts = opts or {}

    folder_url = url.normalize_folder_url(folder_url)

    if not folder_url then
        notify("Invalid folder URL.", 5)
        return
    end

    -- Defense in depth: never follow a folder outside the configured root.
    -- Directory hrefs come from the server; with_auth already refuses to
    -- attach credentials to out-of-root URLs, and this stops the browser
    -- from navigating there at all. The guard runs before any state
    -- mutation, so a rejected call leaves the browser untouched.
    local root = state.get_root_url() or url.normalize_folder_url(o.url)

    if root and not url.is_within_root(folder_url, root) then
        notify("WebDAV: folder is outside the configured root.", 5)
        return
    end

    local push_history = opts.push_history ~= false
    local force = opts.force == true
    -- Only a menu that is already on screen can be *refreshed*. open_browser
    -- sets current_url first and then navigates to the same URL (root, or a
    -- remembered directory equal to it); without the menu-open gate that
    -- sent update-menu to uosc, which ignores it when no menu is open, so the
    -- browser never appeared.
    local is_refresh = state.is_menu_opened()
        and state.get_view() == "browse"
        and state.get_current_url()
        and url.same_url(state.get_current_url(), folder_url)

    if push_history
        and state.get_current_url()
        and not url.same_url(state.get_current_url(), folder_url)
    then
        state.push_history(state.get_current_url())
    end

    state.cancel_work()

    local generation = state.request_generation()

    state.set_view("browse")
    state.set_loading(true)
    state.set_cache_stale(false)
    state.set_refreshing(false)
    state.set_refresh_error(nil)
    state.clear_error()
    state.clear_errors()
    state.set_progress(nil)
    state.set_search_query("")
    state.set_search_origin(nil)

    state.set_current_url(folder_url)
    state.set_root_url(url.normalize_folder_url(o.url) or folder_url)

    local nav = {
        folder_url = folder_url,
        opts = opts,
        generation = generation,
        is_refresh = is_refresh,
        served_stale = false,
        initial_menu_sent = false,
    }

    scan.list_folder(folder_url, {
        force = force,
        stale_while_revalidate = true,
        -- Paint a cached listing in the same tick as open-menu/update-menu
        -- instead of first flashing a loading menu and replacing it next tick.
        sync_cache = true,
        is_cancelled = function()
            return state.is_stale(generation)
        end,
        on_handle = state.track_handle,
    }, function(ok, files, folders, _subtitles, err, meta)
        handle_navigation_result(nav, ok, files, folders, err, meta)
    end)

    -- No synchronous cache callback: open/update the loading view now. If a
    -- fallback navigation replaced this request, the generation guard skips.
    if not nav.initial_menu_sent and not state.is_stale(generation) then
        nav.initial_menu_sent = true
        bus.activate_loading_view(not is_refresh)
    end
end


local function go_root()
    local root = state.get_root_url() or url.normalize_folder_url(o.url)

    if not root then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    if state.get_view() == "browse"
        and state.get_current_url()
        and url.same_url(state.get_current_url(), root)
    then
        return
    end

    -- Ordinary navigation, so Backspace can undo an accidental jump.
    navigate_to(root, { push_history = true })
end


local function go_back()
    if state.get_view() == "search" then
        local origin = state.get_search_origin()
            or state.get_root_url()
            or url.normalize_folder_url(o.url)

        if origin then
            navigate_to(origin, { push_history = false })
        else
            close_menu()
        end

        return
    end

    if state.get_view() == "all" then
        -- Leave (or abort) the recursive scan and return to folder mode.
        navigate_to(state.get_root_url(), { push_history = false })
        return
    end

    local leaving = state.get_current_url()

    if #state.get_history() > 0 then
        local previous = state.pop_history()

        navigate_to(previous, { push_history = false, focus_url = leaving })
        return
    end

    local parent = url.parent_folder_url(leaving)

    if parent
        and not url.same_url(parent, leaving)
        and url.is_within_root(parent, state.get_root_url())
    then
        navigate_to(parent, { push_history = false, focus_url = leaving })
        return
    end

    close_menu()
end


local function refresh_current()
    if state.get_view() == "search" then
        if state.get_search_query() ~= "" then
            scan.start_recursive_scan(true, {
                search = state.get_search_query(),
                start_url = state.get_search_origin(),
                reset = false,
            })
        else
            bus.send_menu(false)
        end
    elseif state.get_view() == "all" then
        scan.start_recursive_scan(true)
    else
        navigate_to(state.get_current_url(), {
            push_history = false,
            force = true,
        })
    end
end


local function switch_mode()
    if state.get_view() == "all" or state.get_view() == "search" then
        navigate_to(
            state.get_root_url() or url.normalize_folder_url(o.url),
            { push_history = false }
        )
    else
        scan.start_recursive_scan(false)
    end
end


----------------------------------------------------------------------
-- Search
----------------------------------------------------------------------

local function open_search_view()
    local origin = state.get_current_url()
        or state.get_root_url()
        or url.normalize_folder_url(o.url)

    if not origin then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    state.cancel_work()

    state.set_view("search")
    state.set_search_query("")
    state.set_search_origin(origin)
    state.set_current_url(origin)
    state.set_root_url(url.normalize_folder_url(o.url) or origin)
    state.set_loading(false)
    state.set_cache_stale(false)
    state.set_refreshing(false)
    state.set_refresh_error(nil)
    state.set_files({})
    state.set_folders({})
    state.set_folder_set({})
    state.clear_errors()
    state.clear_error()
    state.set_progress(nil)

    bus.send_menu(true)
end


local function handle_search(query)
    if not state.is_open() then
        return
    end

    query = url.trim(query or "")

    -- update-menu preserves the palette query. Do not restart the same search
    -- when uosc re-emits it after a menu refresh.
    if state.get_view() == "search" and query == state.get_search_query() then
        return
    end

    local origin = (state.get_view() == "search" and state.get_search_origin())
        or state.get_current_url()
        or state.get_root_url()
        or url.normalize_folder_url(o.url)

    if not origin then
        notify("Invalid WebDAV URL.", 5)
        return
    end

    state.set_search_query(query)

    if query == "" then
        if state.get_view() == "search" then
            navigate_to(origin, { push_history = false })
        else
            bus.send_menu(false)
        end

        return
    end

    scan.start_recursive_scan(false, {
        search = query,
        start_url = origin,
        reset = false,
    })
end


----------------------------------------------------------------------
-- Menu data (build_menu_data)
----------------------------------------------------------------------

-- These locals are reset on every call to build_menu_data so the menu is
-- rebuilt from scratch each time uosc requests an update.
local function build_menu_data()
    local items = {}
    local first_content = nil
    local truncated_count = 0
    local total_content = 0
    -- Assigned after build_header_items(); read by build_status_items() to
    -- detect "headers only" (i.e. no content rows yet) while loading.
    local header_count = 0
    -- Resolve the optional one-shot focus target while content is built,
    -- instead of indexing every item on every 1 Hz scan-progress rebuild.
    local focus_key = pending_focus_url
        and url.canonical_url(pending_focus_url)
        or nil
    local focus_index = nil

    -- Header/status rows are chrome, not listing content. They must not count
    -- as `first_content`, otherwise the cursor would land on "Scan all files"
    -- instead of the first folder/file.
    local function append_item(item)
        items[#items + 1] = item
    end

    local function push_item(item)
        append_item(item)

        if focus_key
            and type(item.value) == "string"
            and url.canonical_url(item.value) == focus_key
        then
            focus_index = #items
        end

        if not first_content then
            first_content = #items
        end
    end

    -- One limit-aware content builder shared by all three views. `groups`
    -- is an ordered list of { nodes = ..., item = node -> menu item }; rows
    -- are pushed until o.max_items (0 = unlimited) is reached, and anything
    -- beyond the limit is counted into truncated_count for the footnote.
    local function build_content(groups)
        local limit = o.max_items
        local added = 0
        local total = 0

        for _, group in ipairs(groups) do
            total = total + #group.nodes
        end

        total_content = total

        for _, group in ipairs(groups) do
            for _, node in ipairs(group.nodes) do
                if limit > 0 and added >= limit then
                    break
                end

                push_item(group.item(node))
                added = added + 1
            end

            if limit > 0 and added >= limit then
                break
            end
        end

        if total > added then
            truncated_count = total - added
        end
    end

    local function build_all_content()
        build_content({
            {
                nodes = state.get_files(),
                item = function(node)
                    return file_item(node, true)
                end,
            },
        })
    end

    local function build_search_content()
        build_content({
            {
                nodes = state.get_folders(),
                item = function(node)
                    return folder_item(node, true)
                end,
            },
            {
                nodes = state.get_files(),
                item = function(node)
                    return file_item(node, true)
                end,
            },
        })
    end

    local function build_browse_content()
        local parent = url.parent_folder_url(state.get_current_url())

        if parent
            and url.is_within_root(parent, state.get_root_url())
            and not url.same_url(parent, state.get_current_url())
        then
            -- The ".." row is navigation chrome, not the first content row.
            -- Keep it out of first_content so opening a folder lands the
            -- cursor on the first real folder/file.
            append_item({
                title = "..",
                icon = "arrow_upward",
                hint = "Backspace",
                value = COMMAND_PREFIX .. "up",
                keep_open = true,
            })
        end

        build_content({
            {
                nodes = state.get_folders(),
                item = function(node)
                    return folder_item(node, false)
                end,
            },
            {
                nodes = state.get_files(),
                item = function(node)
                    return file_item(node, false)
                end,
            },
        })
    end

    local mode_is_all = state.get_view() == "all"
    local mode_is_search = state.get_view() == "search"
    -- Compute once; reused for the header button and the footnote.
    local selected_count = state.selection_count()

    local root_url = state.get_root_url()
    local at_root = root_url ~= nil
        and state.get_current_url() ~= nil
        and url.same_url(root_url, state.get_current_url())

    -- Quick jump back to the configured top folder. Only shown when it would
    -- actually go somewhere.
    local function push_root_item()
        if at_root or not root_url then
            return
        end

        append_item({
            title = "Top folder",
            icon = "home",
            hint = url.display_path(root_url),
            value = COMMAND_PREFIX .. "root",
            keep_open = true,
        })
    end

    -- Build utility/header items (mode-dependent) -------------------
    local function build_header_items()
        if mode_is_search then
            append_item({
                title = "Back to folder",
                icon = "arrow_back",
                value = COMMAND_PREFIX .. "up",
                keep_open = true,
            })

            push_root_item()
        else
            append_item({
                title = mode_is_all
                    and "Browse folders"
                    or "Scan all files (recursive)",
                icon = mode_is_all and "folder_open" or "manage_search",
                value = COMMAND_PREFIX .. "mode",
                keep_open = true,
            })

            push_root_item()

            -- Keep the search entry where the old button was. Typing
            -- anywhere starts the search; activating the entry focuses it
            -- for mouse users.
            append_item({
                title = "Search all files…",
                icon = "search",
                value = COMMAND_PREFIX .. "search",
                keep_open = true,
            })
        end

        if selected_count > 0 then
            append_item({
                title = string.format(
                    "Add %d selected file(s)",
                    selected_count
                ),
                icon = "playlist_add_check",
                value = COMMAND_PREFIX .. "add-selected",
                keep_open = true,
            })
        end

        local refreshing = state.is_refreshing()
        local busy = state.is_loading() or refreshing

        append_item({
            title = state.is_loading()
                and (state.get_view() == "browse" and "Refreshing…" or "Scanning…")
                or refreshing and "Refreshing…"
                or "Refresh",
            icon = busy and "spinner" or "refresh",
            value = COMMAND_PREFIX .. "refresh",
            keep_open = true,
        })

        append_item({
            title = "",
            separator = true,
            selectable = false,
            muted = true,
        })
    end

    -- Build status / empty-state items ------------------------------
    local function build_status_items()
        if state.is_loading() and #items == header_count then
            append_item({
                title = mode_is_search
                    and "Searching WebDAV…"
                    or "Scanning WebDAV…",
                icon = "spinner",
                value = "ignore",
                muted = true,
                selectable = false,
            })
        elseif not state.is_loading() and total_content == 0 then
            if state.get_error() then
                append_item({
                    title = "Scan failed",
                    icon = "error",
                    hint = url.truncated_utf8(state.get_error(), 72),
                    value = COMMAND_PREFIX .. "refresh",
                    active = true,
                })
            elseif mode_is_search then
                if state.get_search_query() == "" then
                    append_item({
                        title = "Type to search WebDAV…",
                        icon = "search",
                        muted = true,
                        selectable = false,
                        value = "ignore",
                    })
                else
                    append_item({
                        title = string.format(
                            "No matches for \"%s\"",
                            url.truncated_utf8(state.get_search_query(), 48)
                        ),
                        icon = "search_off",
                        muted = true,
                        selectable = false,
                        value = "ignore",
                    })
                end
            else
                append_item({
                    title = mode_is_all
                        and "No media files found"
                        or "This folder is empty",
                    icon = "inbox",
                    muted = true,
                    selectable = false,
                    value = "ignore",
                })
            end
        end

        if state.get_refresh_error() and not state.is_loading() then
            append_item({
                title = "Refresh failed (showing cached listing)",
                icon = "warning",
                hint = url.truncated_utf8(state.get_refresh_error(), 72),
                muted = true,
                selectable = false,
                value = "ignore",
            })
        end

        if #state.get_errors() > 0 then
            append_item({
                title = string.format(
                    "%d folder(s) failed to scan (see console)",
                    #state.get_errors()
                ),
                icon = "warning",
                muted = true,
                selectable = false,
                value = "ignore",
            })
        end
    end

    -- Build footnote text lines -------------------------------------
    local function build_footnote()
        local footnote = {}

        if state.is_loading() then
            local progress = state.get_progress()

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
            if state.get_search_query() == "" then
                footnote[#footnote + 1] = "Search the current folder and subfolders"
            else
                local progress = state.get_progress()
                local scanned = progress and progress.folders or 0

                footnote[#footnote + 1] = string.format(
                    "%d folder(s) scanned · %d result(s)",
                    scanned,
                    #state.get_folders() + #state.get_files()
                )
            end
        elseif mode_is_all then
            local progress = state.get_progress()
            local scanned = progress and progress.folders or 0

            footnote[#footnote + 1] = string.format(
                "%d folder(s) scanned · %d file(s)",
                scanned,
                #state.get_files()
            )
        else
            footnote[#footnote + 1] = string.format(
                "%d folder(s) · %d file(s)",
                #state.get_folders(),
                #state.get_files()
            )
        end

        if state.is_cache_stale() then
            footnote[#footnote + 1] = state.is_refreshing()
                and "cached listing · refreshing"
                or "cached listing"
        end

        if state.get_refresh_error() and not state.is_loading() then
            footnote[#footnote + 1] = "refresh failed"
        end

        if selected_count > 0 then
            footnote[#footnote + 1] = string.format("%d selected", selected_count)
        end

        if truncated_count > 0 then
            footnote[#footnote + 1] = string.format(
                "showing %d item(s); %d hidden",
                o.max_items,
                truncated_count
            )
        end

        if state.get_error() and not state.is_loading() then
            footnote[#footnote + 1] = url.truncated_utf8(state.get_error(), 64)
        end

        return footnote
    end

    build_header_items()

    header_count = #items

    -- Content -------------------------------------------------------
    if mode_is_all then
        build_all_content()
    elseif mode_is_search then
        build_search_content()
    else
        build_browse_content()
    end

    -- Status / empty states ----------------------------------------
    build_status_items()

    -- Footnote ------------------------------------------------------
    local footnote = build_footnote()

    local menu_title

    if mode_is_all then
        menu_title = "WebDAV · all files"
    elseif mode_is_search then
        -- uosc uses a palette menu's title as the empty search placeholder.
        menu_title = url.display_path(
            state.get_search_origin() or state.get_current_url() or ""
        )
    else
        menu_title = "WebDAV · " .. url.display_path(state.get_current_url() or "")
    end

    -- Resolve the one-shot cursor target requested by navigate_to().
    local selection_index = focus_index

    if not selection_index and pending_select_content then
        selection_index = first_content
    end

    pending_focus_url = nil
    pending_select_content = false

    return {
        type = MENU_TYPE,
        title = menu_title,
        footnote = table.concat(footnote, " · "),
        -- An empty search view uses the palette so its placeholder can show
        -- the current path. An active search switches back to on_demand.
        search_style = mode_is_search
            and state.get_search_query() == ""
            and "palette"
            or "on_demand",
        on_search = "callback",
        search_debounce = 300,
        keep_open = true,
        item_actions_place = "outside",
        callback = { mp.get_script_name(), "webdav-event" },
        selected_index = selection_index,
        items = items,
    }, first_content, selection_index
end


M.close_menu = close_menu
M.navigate_to = navigate_to
M.go_back = go_back
M.go_root = go_root
M.refresh_current = refresh_current
M.switch_mode = switch_mode
M.open_search_view = open_search_view
M.handle_search = handle_search
M.build_menu_data = build_menu_data

return M
