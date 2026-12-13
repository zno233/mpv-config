--[[
The only module that talks to uosc. The menu builder is injected by main.lua so
bus <-> menu does not become a require cycle.
]]

local mp, msg = mp, mp.msg
local utils = require "mp.utils"

local state = require "modules.state"

local M = {}

local build_menu_data = nil

function M.set_menu_builder(builder)
	build_menu_data = builder
end

local function send(action, json)
	mp.commandv("script-message-to", "uosc", action, json)
end

-- reset = replace the whole MenuData (new view, new search). update = patch the
-- item list while keeping the current search box and selection.
function M.send_menu(reset)
	if not state.is_open() or type(build_menu_data) ~= "function" then return end

	local ok, data = pcall(build_menu_data)
	if not ok then
		msg.error("uosc_m3u: menu builder failed: " .. tostring(data))
		return
	end
	if type(data) ~= "table" then return end

	local encoded, json = pcall(utils.format_json, data)
	if not encoded or type(json) ~= "string" then
		msg.error("uosc_m3u: could not serialize menu: " .. tostring(json))
		return
	end

	local opened = state.is_menu_opened()
	if reset or not opened then
		if reset and opened then state.begin_close() end
		send("open-menu", json)
		state.set_menu_opened(true)
		return
	end

	send("update-menu", json)
end

return M
