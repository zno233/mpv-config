--[[
Filesystem access: playlist cache, favorites file, atomic writes and the small
amount of cross-platform path handling mpv does not give us for free.
]]

local mp, msg = mp, mp.msg
local utils = require "mp.utils"

local config = require "modules.config"
local util = require "modules.util"

local o = config.o
local M = {}

local is_windows = package.config:sub(1, 1) == "\\"
local paths = nil

function M.expand_path(path)
	if type(path) ~= "string" or path == "" then return nil end
	local ok, result = pcall(mp.command_native, { "expand-path", path })
	if ok and type(result) == "string" and result ~= "" then return result end
	return path
end

function M.resolve_local_path(value)
	value = util.trim(value)
	if value == "" then return nil end
	value = value:gsub("^file://", "")
	if is_windows then value = value:gsub("^/(%a:)", "%1") end
	return M.expand_path(value)
end

local function dirname(path)
	return path:match("^(.*)[/\\][^/\\]*$") or "."
end

local function ensure_directory(path)
	if type(path) ~= "string" or path == "" then return end
	if is_windows then
		mp.command_native({
			name = "subprocess",
			args = { "cmd", "/d", "/c", 'if not exist "' .. path .. '" mkdir "' .. path .. '"' },
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
		})
	else
		mp.command_native({
			name = "subprocess",
			args = { "mkdir", "-p", path },
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
		})
	end
end

function M.get_paths()
	if paths then return paths end

	local cache_dir = M.expand_path(o.cache_dir)
	if not cache_dir or cache_dir == "" then
		cache_dir = M.expand_path("~~/_cache/uosc_m3u")
	end

	local favorites_file = M.expand_path(o.favorites_file)
	if not favorites_file or favorites_file == "" then
		favorites_file = M.expand_path("~~/files/m3u-favorites.json")
	end

	paths = {
		cache_dir = cache_dir,
		playlists_dir = cache_dir .. "/playlists",
		favorites_file = favorites_file,
	}

	ensure_directory(paths.cache_dir)
	ensure_directory(paths.playlists_dir)
	ensure_directory(dirname(paths.favorites_file))
	return paths
end

function M.favorites_path()
	return M.get_paths().favorites_file
end

function M.read_text(path)
	if type(path) ~= "string" or path == "" then return nil end
	local file = io.open(path, "rb")
	if not file then return nil end
	local content = file:read("*a")
	file:close()
	return content
end

function M.write_text(path, content)
	if type(path) ~= "string" or path == "" then return false end
	ensure_directory(dirname(path))
	local file = io.open(path, "wb")
	if not file then return false end
	local ok = file:write(content)
	file:close()
	return ok ~= nil
end

function M.write_atomic(path, content)
	local temp = string.format("%s.tmp.%d.%d", path, os.time(), math.random(1, 999999))
	if not M.write_text(temp, content) then return false, "cannot write temporary file" end

	local renamed, err = os.rename(temp, path)
	if not renamed and is_windows then
		os.remove(path)
		renamed, err = os.rename(temp, path)
	end
	if not renamed then
		os.remove(temp)
		return false, err
	end
	return true
end

function M.file_info(path)
	local ok, info = pcall(utils.file_info, path)
	if ok and type(info) == "table" then return info end
	return nil
end

-- Cache ---------------------------------------------------------------------

local function cache_path(location)
	return M.get_paths().playlists_dir .. "/" .. util.hash(location) .. ".m3u"
end

function M.cache_enabled()
	return o.cache == true and o.cache_ttl > 0
end

function M.cache_age(location)
	if not M.cache_enabled() then return nil end
	local info = M.file_info(cache_path(location))
	if not info or not info.is_file then return nil end
	local age = os.time() - (info.mtime or 0)
	if age < 0 then age = 0 end
	return age
end

function M.is_cache_fresh(location)
	local age = M.cache_age(location)
	return age ~= nil and age <= o.cache_ttl
end

function M.read_fresh_cache(location)
	if not M.cache_enabled() then return nil, nil end
	local path = cache_path(location)
	local info = M.file_info(path)
	if not info or not info.is_file then return nil, nil end

	local age = os.time() - (info.mtime or 0)
	if age < 0 then age = 0 end
	if age > o.cache_ttl then return nil, age end

	local text = M.read_text(path)
	if not text or text == "" then return nil, age end
	return text, age
end

function M.read_stale_cache(location)
	if o.cache ~= true then return nil end
	local path = cache_path(location)
	local text = M.read_text(path)
	if not text or text == "" then return nil end
	return text
end

function M.write_cache(location, text)
	if not M.cache_enabled() then return false end
	local ok, err = M.write_atomic(cache_path(location), text)
	if not ok then msg.warn("uosc_m3u: could not write playlist cache: " .. tostring(err)) end
	return ok
end

return M
