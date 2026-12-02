--[[
Shared notification helper for uosc_webdav_loader.

Shows an OSD message and mirrors it to the console so user-visible events
stay observable in the log. Previously duplicated verbatim in menu.lua and
scan.lua.
]]

local mp = require "mp"
local msg = require "mp.msg"

local M = {}

function M.notify(text, duration)
    mp.osd_message(text, duration or 3)
    msg.info(text)
end

return M
