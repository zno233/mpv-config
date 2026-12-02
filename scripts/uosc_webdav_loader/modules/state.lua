--[[
Browser state for uosc_webdav_loader.

Centralized state table and session-management helpers. Other modules should
access state through the exported accessor methods below rather than reading or
writing `state.state` fields directly, so that every state change goes through a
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

-- Internal access to the raw table (kept for the `handles` set and for
-- modules that genuinely need direct table access). Prefer the accessor
-- methods below.
local function raw()
    return state
end

M.raw = raw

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

local function is_selected(url_value)
    return state.selected[url_value] == true
end

local function is_added(url_value)
    return state.added[url.canonical_url(url_value)] == true
end

local function get_added()
    return state.added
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

local function is_pending_select()
    return state.pending_select
end

local function get_generation()
    return state.generation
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
    if state.selected[url_value] then
        state.selected[url_value] = nil
    else
        state.selected[url_value] = true
    end
end

local function clear_selected()
    state.selected = {}
end

local function mark_added(url_value)
    state.added[url.canonical_url(url_value)] = true
end

local function clear_added()
    state.added = {}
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

local function add_error(text)
    if #state.errors >= 20 then
        return
    end
    state.errors[#state.errors + 1] = tostring(text)
end

local function clear_errors()
    state.errors = {}
end

local function set_progress(progress)
    state.progress = progress
end

local function set_pending_select(value)
    state.pending_select = value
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
    state.pending_closes = state.pending_closes - 1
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

local function request_generation()
    return state.generation
end

-- ----------------------------------------------------------------------
-- Module API surface
-- ----------------------------------------------------------------------

M.state = state
M.MENU_TYPE = MENU_TYPE
M.COMMAND_PREFIX = COMMAND_PREFIX

-- Read accessors
M.is_open = is_open
M.is_menu_opened = is_menu_opened
M.is_loading = is_loading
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
M.is_selected = is_selected
M.is_added = is_added
M.get_added = get_added
M.get_errors = get_errors
M.get_error = get_error
M.get_progress = get_progress
M.is_pending_select = is_pending_select
M.get_generation = get_generation
M.is_stale = is_stale
M.is_suppress_playlist_sync = is_suppress_playlist_sync
M.get_playlist_reorder_token = get_playlist_reorder_token
M.get_pending_playlist_reorder = get_pending_playlist_reorder

-- Write accessors
M.set_open = set_open
M.set_menu_opened = set_menu_opened
M.set_loading = set_loading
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
M.clear_added = clear_added
M.set_added = set_added
M.set_error = set_error
M.clear_error = clear_error
M.add_error = add_error
M.clear_errors = clear_errors
M.set_progress = set_progress
M.set_pending_select = set_pending_select
M.set_crawl = set_crawl
M.clear_crawl = clear_crawl
M.set_suppress_playlist_sync = set_suppress_playlist_sync
M.set_playlist_reorder_token = set_playlist_reorder_token
M.set_pending_playlist_reorder = set_pending_playlist_reorder
M.get_pending_closes = get_pending_closes
M.inc_pending_closes = inc_pending_closes
M.dec_pending_closes = dec_pending_closes

-- Lifecycle / helpers
M.reset_browser_state = reset_browser_state
M.clear_handles = clear_handles
M.track_handle = track_handle
M.cancel_work = cancel_work
M.selection_count = selection_count
M.request_generation = request_generation

return M
