--[[
Playback / playlist actions for uosc_webdav_loader.

Per-item play, queue, select; bulk add-selected; playlist-title reordering
after async `loadfile`; [added] sync from the mpv playlist.
]]

local mp = require "mp"

local url = require "modules.url"
local state = require "modules.state"
local http = require "modules.http"
local config = require "modules.config"
local bus = require "modules.bus"

local M = {}

local o = config.o
local script_name = mp.get_script_name()

-- Callback injected by the coordinator (main.lua) so actions.lua never needs
-- to require menu.lua directly. menu.close_menu is wired at startup.
local on_close_menu = nil

function M.set_close_menu_callback(cb)
    on_close_menu = cb
end


local function sync_added_from_playlist()
    local playlist = mp.get_property_native("playlist") or {}
    local added = {}

    for _, item in ipairs(playlist) do
        local filename = item.filename

        if filename and filename ~= "" then
            added[url.canonical_url(filename)] = true
        end
    end

    state.set_added(added)
end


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
    local pending = state.get_pending_playlist_reorder()
    token = tonumber(token)

    if not pending or not token or pending.token ~= token then
        return
    end

    state.set_pending_playlist_reorder(nil)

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
    state.set_suppress_playlist_sync(false)
    sync_added_from_playlist()
end


local function play_file(url_value)
    if not url_value then
        return
    end

    local playlist = {}
    local selected_index = nil

    -- Search and recursive scan results stream in while the crawl is still
    -- running. Do not build a directory playlist from that partial listing.
    if o.play_directory and not state.is_loading() then
        local selected_key = url.canonical_url(url_value)
        local limit = o.max_items

        for index, node in ipairs(state.get_files()) do
            if limit > 0 and index > limit then
                break
            end

            playlist[#playlist + 1] = node

            -- `build_node` always sets `node.key`; no need to re-canonicalize.
            if node.key == selected_key then
                selected_index = #playlist
            end
        end
    end

    if on_close_menu then
        on_close_menu()
    end

    if not selected_index then
        mp.commandv("loadfile", http.with_auth(url_value), "replace")
        pcall(
            mp.set_property,
            "playlist/0/title",
            url.filename_from_url(url_value)
        )
        return
    end

    -- Load the selected file first so playback starts immediately, then append
    -- the rest of the directory. loadfile is queued, so reordering and titles
    -- must wait for the `playlist-ready` barrier below; doing them immediately
    -- would act on an incomplete playlist.
    local token = state.get_playlist_reorder_token() + 1

    state.set_playlist_reorder_token(token)
    state.set_pending_playlist_reorder({
        token = token,
        playlist = playlist,
        selected_index = selected_index,
    })
    state.set_suppress_playlist_sync(true)

    mp.commandv("loadfile", http.with_auth(url_value), "replace")

    for index, node in ipairs(playlist) do
        if index ~= selected_index then
            mp.commandv("loadfile", http.with_auth(node.url), "append")
        end
    end

    mp.commandv(
        "script-message-to",
        script_name,
        "playlist-ready",
        tostring(token)
    )
end


local function queue_file(url_value)
    if not url_value then
        return false
    end

    if state.is_added(url_value) then
        mp.osd_message(
            "Already in playlist: " .. url.filename_from_url(url_value),
            2
        )
        return false
    end

    local before = mp.get_property_number("playlist-count") or 0
    mp.commandv("loadfile", http.with_auth(url_value), o.append_mode)

    local after = mp.get_property_number("playlist-count") or 0

    if after > before then
        pcall(
            mp.set_property,
            string.format("playlist/%d/title", after - 1),
            url.filename_from_url(url_value)
        )
    end

    state.mark_added(url_value)

    return true
end


local function toggle_selected(url_value)
    if not url_value then
        return
    end

    state.toggle_selected(url_value)
end


local function add_selected()
    local urls = {}

    for url_value in pairs(state.get_selected()) do
        urls[#urls + 1] = url_value
    end

    table.sort(urls)

    local added = 0

    state.set_suppress_playlist_sync(true)

    for _, url_value in ipairs(urls) do
        if queue_file(url_value) then
            added = added + 1
        end
    end

    state.set_suppress_playlist_sync(false)
    sync_added_from_playlist()
    state.clear_selected()

    if added > 0 then
        mp.osd_message(
            string.format("Added %d file(s) to playlist.", added),
            3
        )
    else
        mp.osd_message("No new selected files to add.", 2)
    end

    bus.send_menu(false)
end


M.sync_added_from_playlist = sync_added_from_playlist
M.set_playlist_titles = set_playlist_titles
M.handle_playlist_ready = handle_playlist_ready
M.play_file = play_file
M.queue_file = queue_file
M.toggle_selected = toggle_selected
M.add_selected = add_selected

return M
