-- persist-properties.lua
-- Persist selected mpv properties across sessions.
--
-- Design goals:
--   * atomic saves (write a temp file, then rename it into place)
--   * never replace a good save with startup defaults after a failed read
--   * keep a .bak fallback and recover from it automatically
--   * merge with the latest file on save so multiple instances lose less data
--   * stay self-contained: no globals, no key bindings, no script messages
--   * work on all platforms without calling platform-specific shell commands

local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'

local o = {
    -- Where the JSON state is stored. Supports mpv path expansion:
    --   ~~/      -> mpv config directory
    --   ~~home/  -> user home directory
    -- The default lives in the files/ subdirectory of the mpv config dir.
    config_path = '~~/files/persist-properties.json',
    -- Comma separated list of mpv property names.
    properties = 'volume,sub-scale,sid,contrast,border',
    -- Seconds to wait after a change before writing. 0 = write immediately.
    save_delay = 5,
    -- Keep the previous state as <config_path>.bak.
    backup = true,
}

options.read_options(o, 'persist_properties')

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function trim(s)
    return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

local function split_list(value)
    local list, seen = {}, {}
    for item in value:gmatch('[^,]+') do
        item = trim(item)
        if item ~= '' and not seen[item] then
            seen[item] = true
            list[#list + 1] = item
        end
    end
    return list
end

local function resolve_path(path)
    -- Let mpv expand ~~/, ~~home/, etc. Accept ~/ and ~\ as a convenience.
    local prefix = path:sub(1, 2)
    if prefix == '~/' or prefix == '~\\' then
        path = '~~home/' .. path:sub(3)
    end
    local expanded = mp.command_native({ 'expand-path', path })
    if type(expanded) == 'string' and expanded ~= '' then
        return expanded
    end
    return path
end

local function read_file(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local data = file:read('*a')
    file:close()
    return data
end

local function parse_state(data)
    if not data or not data:find('%S') then return nil end
    local parsed, err = utils.parse_json(data)
    -- An empty object is not a usable state; let read_state try the backup.
    if type(parsed) == 'table' and next(parsed) ~= nil then
        return parsed
    end
    return nil, err
end

local function read_state(path)
    for _, candidate in ipairs({ path, path .. '.bak' }) do
        local parsed, err = parse_state(read_file(candidate))
        if parsed then
            return parsed, candidate
        elseif err then
            msg.warn(string.format('cannot parse %s: %s', candidate, tostring(err)))
        end
    end
    return nil
end

local function ensure_dir(path)
    local dir = utils.split_path(path)
    if dir == '' then return true end
    local info = utils.file_info(dir)
    if info and info.is_dir then return true end
    -- mpv's Lua API has no directory-creation function. Do not call external
    -- shell commands just for this; report the problem instead.
    msg.error(string.format(
        'directory does not exist: %s (create it manually or change config_path)', dir))
    return false
end

local temp_counter = 0
local function temp_name(path)
    temp_counter = temp_counter + 1
    return string.format('%s.tmp.%d.%d', path, utils.getpid(), temp_counter)
end

-- Write `data` to `path` without ever exposing a partially written file.
-- If this platform's rename cannot replace an existing target, fall back to
-- remove-and-rename and restore the old contents if the replacement fails.
local function write_atomic(path, data)
    if type(data) ~= 'string' then
        msg.error('refusing to write non-string state')
        return false
    end
    if not ensure_dir(path) then return false end

    local tmp = temp_name(path)
    local file, err = io.open(tmp, 'wb')
    if not file then
        msg.error(string.format('cannot open %s: %s', tmp, tostring(err)))
        return false
    end

    local ok, write_err = file:write(data)
    if ok then
        ok, write_err = file:close()
    else
        file:close()
    end
    if not ok then
        os.remove(tmp)
        msg.error(string.format('cannot write %s: %s', tmp, tostring(write_err)))
        return false
    end

    local renamed, rename_err = os.rename(tmp, path)
    if not renamed then
        -- If rename cannot replace an existing target, keep the old contents
        -- in memory so a failed replacement cannot destroy the previous file.
        -- Refuse to remove a file we could not read back.
        local exists = utils.file_info(path) ~= nil
        local old_data = read_file(path)
        if exists and not old_data then
            os.remove(tmp)
            msg.error(string.format('cannot safely replace unreadable file: %s', path))
            return false
        end
        os.remove(path)
        renamed, rename_err = os.rename(tmp, path)
        if not renamed and old_data then
            local old = io.open(path, 'wb')
            if old then
                old:write(old_data)
                old:close()
            end
        end
    end
    if not renamed then
        os.remove(tmp)
        msg.error(string.format('cannot replace %s: %s', path, tostring(rename_err)))
        return false
    end
    return true
end

local function write_state(path, data)
    -- Validate the old main file before rotating it into .bak. A corrupt file
    -- must never replace a healthy backup.
    local old_data
    if o.backup then
        old_data = read_file(path)
        if old_data and not parse_state(old_data) then
            old_data = nil
        end
    end

    if not write_atomic(path, data) then
        return false
    end

    if o.backup and old_data then
        -- A failed backup write must not invalidate the main save.
        if not write_atomic(path .. '.bak', old_data) then
            msg.warn('could not update backup file')
        end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------

local config_path = type(o.config_path) == 'string' and trim(o.config_path) or ''
local properties = type(o.properties) == 'string' and split_list(o.properties) or {}
local save_delay = tonumber(o.save_delay) or 5
if save_delay < 0 then save_delay = 0 end

if config_path ~= '' then
    config_path = resolve_path(config_path)
else
    msg.error('config_path is empty; persistence is disabled')
    properties = {}
end

local saved_state, state_source
if config_path ~= '' then
    saved_state, state_source = read_state(config_path)
end
local loaded = saved_state ~= nil
saved_state = saved_state or {}
-- The main file was unusable and we recovered from .bak. Rewrite the main
-- file once so a future run does not have to fall back again.
local recovered = loaded and state_source ~= config_path

local pending = {}   -- property name -> value observed at change time
local save_timer = nil
local ready = false
local baseline = {}

-- Build the state that will be written. Only configured properties are kept,
-- so unrelated keys used by older versions or other tools are not copied.
local function collect_state(base)
    local state = {}
    for _, name in ipairs(properties) do
        local value
        if pending[name] ~= nil then
            value = pending[name]
        elseif base then
            value = base[name]
        end
        if value ~= nil then
            state[name] = value
        end
    end
    return state
end

local function save_now(force)
    if config_path == '' then return false end
    if save_timer then
        save_timer:kill()
        save_timer = nil
    end
    if not force and next(pending) == nil then return false end

    -- Re-read first: another instance may have saved something since our last
    -- write. Unchanged properties keep the value from disk.
    local on_disk = read_state(config_path)
    local base = on_disk or ((loaded or force) and saved_state) or nil
    local state = collect_state(base)

    if next(state) == nil then
        pending = {}
        return false
    end

    local json = utils.format_json(state)
    if type(json) ~= 'string' then
        msg.error('cannot encode state as JSON')
        return false
    end

    if write_state(config_path, json) then
        saved_state = state
        loaded = true
        pending = {}
        return true
    end
    return false
end

local function schedule_save()
    if save_delay <= 0 then
        save_now()
        return
    end
    if save_timer then save_timer:kill() end
    save_timer = mp.add_timeout(save_delay, function()
        save_timer = nil
        save_now()
    end)
end

-- ---------------------------------------------------------------------------
-- Startup
-- ---------------------------------------------------------------------------

for _, name in ipairs(properties) do
    local value = saved_state[name]
    if value ~= nil then
        local ok, err = mp.set_property_native(name, value)
        if not ok then
            msg.warn(string.format('cannot restore %s: %s', name, tostring(err)))
        end
    end
end

for _, name in ipairs(properties) do
    local _, err = mp.get_property(name)
    if err then
        msg.warn(string.format('unknown property: %s', name))
    end
end

for _, name in ipairs(properties) do
    mp.observe_property(name, 'native', function(_, value)
        if not ready or value == nil then return end
        if pending[name] == nil and value == baseline[name] then return end
        pending[name] = value
        schedule_save()
    end)
end

-- Ignore property changes caused by startup / loading a file (for example
-- `sid` switching from nil to "auto", or a profile setting a value). Only
-- after playback has settled do we treat changes as user actions worth saving.
local idle_timer = nil
local function mark_ready()
    if ready then return end
    if idle_timer then
        idle_timer:kill()
        idle_timer = nil
    end
    -- Startup / file loading has settled. Take the current values as the new
    -- baseline; changes before this point are startup noise, not user input.
    for _, name in ipairs(properties) do
        baseline[name] = mp.get_property_native(name)
    end
    ready = true
end

idle_timer = mp.add_timeout(1, mark_ready)
mp.register_event('start-file', function()
    if idle_timer then
        idle_timer:kill()
        idle_timer = nil
    end
    -- Re-baseline for each new file so profile/script changes made while the
    -- file starts are not persisted as if the user had chosen them. The timer
    -- is a fallback for files that never reach playback-restart.
    ready = false
    idle_timer = mp.add_timeout(2, mark_ready)
end)
mp.register_event('playback-restart', mark_ready)
mp.register_event('end-file', mark_ready)
-- `idle` is deprecated; `idle-active` is the supported replacement.
-- observe_property invokes the callback immediately with the current value;
-- only react to an actual transition into idle, otherwise startup would be
-- marked "ready" before the settle window and startup noise would be saved.
local idle_was_active = true
mp.observe_property('idle-active', 'bool', function(_, idle)
    if idle and not idle_was_active then mark_ready() end
    idle_was_active = idle
end)

if recovered then
    save_now(true)
end

mp.register_event('shutdown', function()
    if next(pending) ~= nil then
        save_now()
    end
end)
