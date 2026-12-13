--[[
Channel filtering for the menu and for playback scope.

Search is literal, case-insensitive and token based: every whitespace-separated
token must appear somewhere in the channel's precomputed search text. Favorites
are returned first without disturbing the relative order of either partition.
]]

local favorites = require "modules.favorites"
local util = require "modules.util"

local M = {}

function M.tokens(query)
	local tokens = {}
	local lowered = util.lower_utf8(util.trim(query))
	for token in lowered:gmatch("%S+") do tokens[#tokens + 1] = token end
	return tokens
end

function M.text_matches(text, tokens)
	text = util.lower_utf8(text or "")
	for i = 1, #tokens do
		if not text:find(tokens[i], 1, true) then return false end
	end
	return true
end

function M.matches(channel, view, group, tokens, favorite_set)
	if view == "channels" and group ~= nil and channel.group ~= group then
		return false
	end
	if view == "favorites" and not favorite_set[channel.key] then
		return false
	end
	return M.text_matches(channel.search_text, tokens)
end

-- Returns the filtered channel list. `view == "groups"` is treated as "all"
-- because groups are only a navigation state; search still works there.
function M.channels(channels, view, group, query)
	local tokens = M.tokens(query)
	local favorite_set = favorites.get_set()
	local favorite, rest = {}, {}

	for _, channel in ipairs(channels) do
		if M.matches(channel, view, group, tokens, favorite_set) then
			if favorite_set[channel.key] then
				favorite[#favorite + 1] = channel
			else
				rest[#rest + 1] = channel
			end
		end
	end

	for _, channel in ipairs(rest) do favorite[#favorite + 1] = channel end
	return favorite
end

return M
