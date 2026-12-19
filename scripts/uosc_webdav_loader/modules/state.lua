--[[
Browser state for uosc_webdav_loader.

Centralized state table and session-management helpers. Other modules should
access state through the exported accessor methods below rather than reading or
writing the raw table directly, so that every state change goes through a
single, inspectable API.
]]

local mp = require "mp"

local url = require "modules.url"
local config = require "modules.config"

local M = {}

local MENU_TYPE = "uosc_webdav_loader"
local COMMAND_PREFIX = "@webdav:"

local state = {
    open = false,
    menu_opened = false,
    loading = false,
    cache_stale = false, -- listing currently painted from an expired cache
    refreshing = false, -- background refresh of a cached folder in flight
    refresh_error = nil, -- last background refresh failure while stale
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

-- ----------------------------------------------------------------------
-- Read accessors
-- ----------------------------------------------------------------------

local function is_open()
    return state.open
end

local function is_menu_opened()
    return state.menu_opened
end

local function is_loading()
    return state.loading
end

local function is_cache_stale()
    return state.cache_stale
end

local function is_refreshing()
    return state.refreshing
end

local function get_refresh_error()
    return state.refresh_error
end

local function get_view()
    return state.view
end

local function get_root_url()
    return state.root_url
end

local function get_current_url()
    return state.current_url
end

local function get_history()
    return state.history
end

local function get_search_query()
    return state.search_query
end

local function get_search_origin()
    return state.search_origin
end

local function get_files()
    return state.files
end

local function get_folders()
    return state.folders
end

local function get_folder_set()
    return state.folder_set
end

local function get_selected()
    return state.selected
end

local function is_selected_key(key)
    return state.selected[key] == true
end


local function is_added_key(key)
    return state.added[key] == true
end


local function is_added(url_value)
    return is_added_key(url.canonical_url(url_value))
end

local function get_errors()
    return state.errors
end

local function get_error()
    return state.error
end

local function get_progress()
    return state.progress
end

local function is_stale(generation)
    return generation ~= state.generation
end

local function is_suppress_playlist_sync()
    return state.suppress_playlist_sync
end

local function get_playlist_reorder_token()
    return state.playlist_reorder_token
end

local function get_pending_playlist_reorder()
    return state.pending_playlist_reorder
end

-- ----------------------------------------------------------------------
-- Write / mutation accessors
-- ----------------------------------------------------------------------

local function set_open(value)
    state.open = value
end

local function set_menu_opened(value)
    state.menu_opened = value
end

local function set_loading(value)
    state.loading = value
end

local function set_cache_stale(value)
    state.cache_stale = value
end

local function set_refreshing(value)
    state.refreshing = value
end

local function set_refresh_error(value)
    state.refresh_error = value
end

local function set_view(value)
    state.view = value
end

local function set_root_url(value)
    state.root_url = value
end

local function set_current_url(value)
    state.current_url = value
end

local function push_history(value)
    state.history[#state.history + 1] = value
end

local function pop_history()
    return table.remove(state.history)
end

local function clear_history()
    state.history = {}
end

local function set_search_query(value)
    state.search_query = value
end

local function set_search_origin(value)
    state.search_origin = value
end

local function set_files(value)
    state.files = value
end

local function set_folders(value)
    state.folders = value
end

local function set_folder_set(value)
    state.folder_set = value
end

local function toggle_selected(url_value)
    local key = url.canonical_url(url_value)

    if state.selected[key] then
        state.selected[key] = nil
    else
        state.selected[key] = true
    end
end

local function clear_selected()
    state.selected = {}
end

local function mark_added(url_value)
    state.added[url.canonical_url(url_value)] = true
end

local function set_added(map)
    state.added = map
end

local function set_error(err)
    state.error = err
end

local function clear_error()
    state.error = nil
end

local function clear_errors()
    state.errors = {}
end

-- Replace the whole error list (used by scan completion to publish its
-- collected per-folder errors in one shot).
local function set_errors(list)
    state.errors = list or {}
end

local function set_progress(progress)
    state.progress = progress
end

local function set_crawl(context)
    state.crawl = context
end

local function clear_crawl()
    state.crawl = nil
end

local function set_suppress_playlist_sync(value)
    state.suppress_playlist_sync = value
end

local function set_playlist_reorder_token(token)
    state.playlist_reorder_token = token
end

local function set_pending_playlist_reorder(pending)
    state.pending_playlist_reorder = pending
end

local function dec_pending_closes()
    if state.pending_closes > 0 then
        state.pending_closes = state.pending_closes - 1
    end
end

local function inc_pending_closes()
    state.pending_closes = state.pending_closes + 1
end

local function get_pending_closes()
    return state.pending_closes
end

-- ----------------------------------------------------------------------
-- Bulk session lifecycle
-- ----------------------------------------------------------------------

local function reset_browser_state()
    state.open = false
    state.menu_opened = false
    state.loading = false
    state.cache_stale = false
    state.refreshing = false
    state.refresh_error = nil
    state.view = "browse"
    state.root_url = nil
    state.current_url = nil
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
    state.crawl = nil

    -- These are transient coordination flags for a playlist batch. If the
    -- browser closes before the self script-message barrier arrives, leaving
    -- them set would permanently suppress the playlist observer.
    state.suppress_playlist_sync = false
    state.pending_playlist_reorder = nil
end

-- ----------------------------------------------------------------------
-- Handle tracking (async command lifecycle)
-- ----------------------------------------------------------------------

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

-- Register/unregister an in-flight async handle in state.handles.
local function track_handle(handle, remove)
    if not handle then
        return
    end

    state.handles[handle] = remove and nil or true
end

local function cancel_work()
    state.generation = state.generation + 1

    if state.crawl then
        if state.crawl.cancel then
            state.crawl.cancel()
        else
            state.crawl.cancelled = true
        end

        state.crawl = nil
    end

    clear_handles()
end

local function close_session(before_reset)
    local current_url = state.current_url

    cancel_work()

    if before_reset then
        before_reset()
    end

    reset_browser_state()
    return current_url
end


local function selection_count()
    local count = 0

    for _ in pairs(state.selected) do
        count = count + 1
    end

    return count
end

local function request_generation()
    return state.generation
end

-- ----------------------------------------------------------------------
-- Module API surface
-- ----------------------------------------------------------------------

M.MENU_TYPE = MENU_TYPE
M.COMMAND_PREFIX = COMMAND_PREFIX

-- Read accessors
M.is_open = is_open
M.is_menu_opened = is_menu_opened
M.is_loading = is_loading
M.is_cache_stale = is_cache_stale
M.is_refreshing = is_refreshing
M.get_refresh_error = get_refresh_error
M.get_view = get_view
M.get_root_url = get_root_url
M.get_current_url = get_current_url
M.get_history = get_history
M.get_search_query = get_search_query
M.get_search_origin = get_search_origin
M.get_files = get_files
M.get_folders = get_folders
M.get_folder_set = get_folder_set
M.get_selected = get_selected
M.is_selected_key = is_selected_key
M.is_added = is_added
M.is_added_key = is_added_key
M.get_errors = get_errors
M.get_error = get_error
M.get_progress = get_progress
M.is_stale = is_stale
M.is_suppress_playlist_sync = is_suppress_playlist_sync
M.get_playlist_reorder_token = get_playlist_reorder_token
M.get_pending_playlist_reorder = get_pending_playlist_reorder

-- Write accessors
M.set_open = set_open
M.set_menu_opened = set_menu_opened
M.set_loading = set_loading
M.set_cache_stale = set_cache_stale
M.set_refreshing = set_refreshing
M.set_refresh_error = set_refresh_error
M.set_view = set_view
M.set_root_url = set_root_url
M.set_current_url = set_current_url
M.push_history = push_history
M.pop_history = pop_history
M.clear_history = clear_history
M.set_search_query = set_search_query
M.set_search_origin = set_search_origin
M.set_files = set_files
M.set_folders = set_folders
M.set_folder_set = set_folder_set
M.toggle_selected = toggle_selected
M.clear_selected = clear_selected
M.mark_added = mark_added
M.set_added = set_added
M.set_error = set_error
M.clear_error = clear_error
M.clear_errors = clear_errors
M.set_errors = set_errors
M.set_progress = set_progress
M.set_crawl = set_crawl
M.clear_crawl = clear_crawl
M.set_suppress_playlist_sync = set_suppress_playlist_sync
M.set_playlist_reorder_token = set_playlist_reorder_token
M.set_pending_playlist_reorder = set_pending_playlist_reorder
M.get_pending_closes = get_pending_closes
M.inc_pending_closes = inc_pending_closes
M.dec_pending_closes = dec_pending_closes

-- Lifecycle / helpers
M.close_session = close_session
M.track_handle = track_handle
M.cancel_work = cancel_work
M.selection_count = selection_count
M.request_generation = request_generation

return M
