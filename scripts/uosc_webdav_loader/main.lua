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
--   * quick jump to the configured top folder, with smart cursor placement
--   * cross-platform curl detection
--
-- Install:
--   scripts/uosc_webdav_loader/main.lua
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
local utils = require "mp.utils"

-- Make sibling modules in scripts/uosc_webdav_loader/modules/ require-able.
local source = debug.getinfo(1, "S").source
local script_dir = source:match("@(.*[/\\])") or ""
if script_dir ~= "" then
    package.path = script_dir .. "?.lua;" .. script_dir .. "modules/?.lua;" .. package.path
end

local script_name = mp.get_script_name()

local notify = require("modules.notify").notify

local state = require "modules.state"
local menu = require "modules.menu"
local actions = require "modules.actions"
local bus = require "modules.bus"
local url = require "modules.url"
local http = require "modules.http"
local cache = require "modules.cache"
local config = require "modules.config"
local subtitles = require "modules.subtitles"

local o = config.o

local MENU_TYPE = state.MENU_TYPE
local COMMAND_PREFIX = state.COMMAND_PREFIX

-- Wire actions→menu coordination: actions.play_file signals menu close via
-- callback instead of requiring menu directly. This keeps actions.lua free of
-- any dependency on menu.lua.
actions.set_close_menu_callback(menu.close_menu)

-- Wire menu→bus coordination: bus.builds and sends the menu via an injected
-- builder so bus.lua never needs to require menu.lua (avoiding an import
-- cycle: bus -> menu -> bus).
bus.set_menu_builder(function()
    return menu.build_menu_data()
end)

-- Automatically attach same-directory WebDAV subtitles on every file load
-- (including files played from the directory playlist).
subtitles.init()


----------------------------------------------------------------------
-- Event handlers
----------------------------------------------------------------------

local function handle_command(command)
    if command == "mode" then
        menu.switch_mode()
    elseif command == "search" then
        menu.open_search_view()
    elseif command == "refresh" then
        menu.refresh_current()
    elseif command == "add-selected" then
        actions.add_selected()
    elseif command == "up" then
        menu.go_back()
    elseif command == "root" then
        menu.go_root()
    elseif command == "close" then
        menu.close_menu()
    else
        msg.warn("Unknown WebDAV command: " .. tostring(command))
    end
end


local function handle_activate(event)
    local value = event.value

    if type(value) ~= "string" then
        return
    end

    -- Non-selectable placeholders ("ignore") must never trigger actions.
    if value == "" or value == "ignore" then
        return
    end

    if value:sub(1, #COMMAND_PREFIX) == COMMAND_PREFIX then
        handle_command(value:sub(#COMMAND_PREFIX + 1))
        return
    end

    -- Canonicalize once so selected/added/queue/play all key off the same
    -- URL form as folder_set and playlist lookups. Menu display keeps the
    -- original `value`, but actions use the canonical key.
    local canonical = url.canonical_url(value)
    local is_folder = state.get_folder_set()[canonical] == true

    if is_folder then
        menu.navigate_to(canonical, { push_history = true })
        return
    end

    if event.action == "select" then
        actions.toggle_selected(value)
        bus.send_menu(false)
        return
    end

    if event.action == "queue" then
        actions.queue_file(value)
        bus.send_menu(false)
        return
    end

    if event.action == "play" then
        actions.play_file(value)
        return
    end

    if event.shift then
        actions.queue_file(value)
        bus.send_menu(false)
        return
    end

    actions.play_file(value)
end


-- Run a menu event handler without letting a single bad event take the
-- script down. Every branch (search/activate/back/close) goes through here
-- so errors are reported uniformly instead of only on some paths.
local function guarded(label, fn, ...)
    local ok, err = pcall(fn, ...)

    if not ok then
        msg.error(string.format("WebDAV %s error: %s", label, tostring(err)))
        notify(string.format("WebDAV error: %s", tostring(err)), 5)
    end
end


local function handle_event(json)
    local ok, event = pcall(utils.parse_json, json)

    if not ok or type(event) ~= "table" then
        msg.error("WebDAV menu callback: invalid event JSON")
        return
    end

    -- uosc may still deliver queued activate/back/search events after the
    -- browser was closed. Ignore them so they cannot start hidden work.
    if event.type ~= "close" and not state.is_open() then
        return
    end

    if event.type == "search" then
        guarded("search", menu.handle_search, event.query)
    elseif event.type == "activate" then
        guarded("activate", handle_activate, event)
    elseif event.type == "back" then
        guarded("back", menu.go_back)
    elseif event.type == "close" then
        if state.get_pending_closes() > 0 then
            state.dec_pending_closes()
            return
        end

        -- Capture the directory before teardown so the last-dir persistence
        -- still has a URL to write after reset_browser_state clears it.
        local was_stale = state.is_cache_stale()
        local closed_url = state.close_session()

        if was_stale then
            cache.close_cleanup(nil)
        else
            cache.close_cleanup(closed_url)
        end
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
    if state.is_open() then
        return
    end

    local config_error = config.configuration_error()

    if config_error then
        notify("WebDAV: " .. config_error, 7)
        return
    end

    if not uosc_available() then
        notify("WebDAV: uosc is required for the browser UI.", 7)
        return
    end

    state.close_session()

    state.set_open(true)
    state.set_menu_opened(false)
    state.set_root_url(url.normalize_folder_url(o.url))

    actions.sync_added_from_playlist()

    -- Always start with one lazy directory request. The recursive scan is an
    -- explicit action from the menu and must never run merely because the
    -- browser was opened.
    local remembered = cache.load_last_directory()
    local start_url = remembered or state.get_root_url()

    menu.navigate_to(start_url, {
        push_history = false,
        force = false,
        fallback = remembered and state.get_root_url() or nil,
    })
end


local function toggle_browser()
    if state.is_open() then
        menu.close_menu()
    else
        open_browser()
    end
end


mp.register_script_message("webdav-event", handle_event)
mp.register_script_message("playlist-ready", actions.handle_playlist_ready)
mp.register_script_message("open", open_browser)
mp.register_script_message("toggle", toggle_browser)
mp.register_script_message("refresh", function()
    if state.is_open() then
        menu.refresh_current()
    else
        open_browser()
    end
end)
mp.register_script_message("clear-cache", function()
    local cleared = cache.clear_all()

    if cleared then
        notify("WebDAV: cache cleared.", 3)
    else
        notify("WebDAV: cache cleared (cache directory unavailable).", 3)
    end

    if state.is_open()
        and state.get_view() == "browse"
        and state.get_current_url()
    then
        menu.refresh_current()
    end
end)


-- Flush deferred cache writes and last-directory state even when mpv exits
-- without going through the menu close callback.
mp.register_event("shutdown", function()
    if state.is_cache_stale() then
        cache.close_cleanup(nil)
    else
        cache.close_cleanup(state.get_current_url())
    end
end)


if url.trim(o.key) ~= "" then
    mp.add_key_binding(o.key, "webdav-open", toggle_browser)
end


local playlist_update_timer = nil

mp.observe_property("playlist", "native", function()
    if not state.is_open() or state.is_suppress_playlist_sync() then
        return
    end

    actions.sync_added_from_playlist()

    if not state.is_open() or not state.is_menu_opened() or playlist_update_timer then
        return
    end

    -- Adding N selected files fires the observer N times. Debounce the menu
    -- rebuild so a large selection does not serialize the menu N times.
    playlist_update_timer = mp.add_timeout(0.1, function()
        playlist_update_timer = nil

        if state.is_open() and state.is_menu_opened() then
            bus.send_menu(false)
        end
    end)
end)


msg.info(
    string.format(
        "uosc_webdav_loader loaded. Key: %s; curl: %s",
        url.trim(o.key) ~= "" and o.key or "(none)",
        http.curl_binary
    )
)
