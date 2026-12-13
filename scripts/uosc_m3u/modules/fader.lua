--[[
Optional "dim the video while browsing" behavior, ported from the original
script. The brightness is only touched when something is actually playing and
is restored even if the menu is replaced or the script unloads.
]]

local mp = mp
local config = require "modules.config"

local o = config.o
local M = {}

local saved = nil

local function video_is_active()
	if mp.get_property_native("idle-active") then return false end
	local path = mp.get_property("path")
	if not path or path == "" then return false end
	local video = mp.get_property_native("video")
	return video ~= false
end

function M.is_on()
	return saved ~= nil
end

function M.on()
	if o.fade ~= true or saved ~= nil then return end
	if not video_is_active() then return end
	local brightness = mp.get_property_number("brightness")
	if brightness == nil then return end
	saved = brightness
	pcall(mp.set_property_number, "brightness", o.fade_brightness)
end

function M.off()
	if saved == nil then return end
	pcall(mp.set_property_number, "brightness", saved)
	saved = nil
end

return M
