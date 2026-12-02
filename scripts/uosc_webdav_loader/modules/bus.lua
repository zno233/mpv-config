--[[
uosc bus layer for uosc_webdav_loader.

Thin wrapper around `script-message-to uosc ...` for menu open/update.
No scan/menu logic lives here, so other modules can depend on bus without
creating import cycles.
]]

local mp = require "mp"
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

    local data, first_content = menu_builder and menu_builder() or nil
    local json = data and utils.format_json(data) or nil

    if reset then
        if state.is_menu_opened() then
            state.inc_pending_closes()
        end

        mp.commandv("script-message-to", "uosc", "open-menu", json)
        state.set_menu_opened(true)

        -- Auto-select the first content item so Enter/Backspace works
        -- immediately after the menu opens.
        if first_content then
            mp.add_timeout(0, function()
                mp.commandv("script-message-to", "uosc", "select-menu-item", tostring(first_content - 1))
            end)
        end
    else
        mp.commandv("script-message-to", "uosc", "update-menu", json)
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
