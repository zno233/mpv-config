--[[
uosc bus layer for uosc_webdav_loader.

Thin wrapper around `script-message-to uosc ...` for menu open/update.
No scan/menu logic lives here, so other modules can depend on bus without
creating import cycles.
]]

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"

local state = require "modules.state"

local M = {}

local MENU_TYPE = state.MENU_TYPE

-- Menu builder callback, injected by the coordinator (main.lua) so bus.lua
-- never needs to require menu.lua (which would create an import cycle:
-- bus -> menu -> bus).
local menu_builder = nil

function M.set_menu_builder(builder)
    menu_builder = builder
end

-- Move the cursor to a 1-based item index. Deferred by one tick so the
-- open-menu/update-menu command sent just before has been applied. uosc's
-- `select-menu-item` handler requires the menu type as its first argument;
-- without it the message is silently ignored. `generation` guards against a
-- newer navigation replacing the menu before this fires.
local function select_item(index, generation)
    if not index then
        return
    end

    mp.add_timeout(0, function()
        if not state.is_open() or state.is_stale(generation) then
            return
        end

        mp.commandv(
            "script-message-to", "uosc", "select-menu-item",
            MENU_TYPE, tostring(index)
        )
    end)
end

-- Send the current menu to uosc. `reset` selects open-menu vs update-menu.
-- Menu data is built by the injected builder and serialised to JSON because
-- `script-message-to` takes positional string arguments, not named arguments.
-- When opening a new menu while one is already open, uosc closes the old one
-- first and emits a `close` event; track that so handle_event does not tear
-- down the next menu prematurely.
local function send_menu(reset)
    if not state.is_open() then
        return
    end

    -- A deferred cursor move must not land on a menu opened by a newer
    -- navigation.
    local generation = state.request_generation()

    -- Building/serialising menu data must never take the whole script down:
    -- a bad node here would otherwise break play/queue/close as well, since
    -- they all rebuild the menu on their way out.
    local ok, data, first_content, selection_index =
        pcall(menu_builder or function() end)

    if not ok or type(data) ~= "table" then
        msg.error("WebDAV menu build failed: " .. tostring(data))
        return
    end

    local json_ok, json = pcall(utils.format_json, data)

    if not json_ok or type(json) ~= "string" then
        msg.error("WebDAV menu JSON serialisation failed: " .. tostring(json))
        return
    end

    -- uosc ignores update-menu when no menu of this type is open, so which
    -- of the two commands goes out decides whether the browser appears at all.
    msg.debug(
        "WebDAV menu: " .. (reset and "open-menu" or "update-menu")
    )

    if reset then
        if state.is_menu_opened() then
            state.inc_pending_closes()
        end

        mp.commandv("script-message-to", "uosc", "open-menu", json)
        state.set_menu_opened(true)

        -- Select the first content row (or the explicit target) so Enter and
        -- Backspace work immediately after the menu opens.
        select_item(selection_index or first_content, generation)
    else
        mp.commandv("script-message-to", "uosc", "update-menu", json)

        -- uosc retains the previous cursor on update-menu. Only move it when
        -- the build explicitly asked for it (fresh directory load), so
        -- background rebuilds never steal the user's selection.
        select_item(selection_index, generation)
    end
end


local function activate_loading_view(reset)
    if reset then
        state.set_files({})
        state.set_folders({})
        state.set_folder_set({})
    end

    send_menu(reset)
end


M.send_menu = send_menu
M.activate_loading_view = activate_loading_view

return M
