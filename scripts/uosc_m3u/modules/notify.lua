--[[
One place for user-visible messages, so modules never talk to mp.osd_message
directly and notification policy can change in one file.
]]

local mp, msg = mp, mp.msg

local M = {}

function M.message(text, duration)
	duration = duration or 3
	mp.osd_message("M3U: " .. tostring(text), duration)
	msg.info(text)
end

function M.error(text, duration)
	duration = duration or 6
	mp.osd_message("M3U: " .. tostring(text), duration)
	msg.error(text)
end

return M
