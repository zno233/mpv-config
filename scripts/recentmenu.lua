local utils = require("mp.utils")
local options = require("mp.options")
local input_available, input = pcall(require, "mp.input")

local o = {
    enabled = true,
    path = "~~/recent.json",
    title = 'Recently played',
    length = 10,
    width = 88,
    ignore_same_series = true,
    reduce_io = false,
    check_deleted = false, -- 默认关闭：禁止在每次加载时同步检测失效文件，彻底根治卡顿/假死
}
options.read_options(o, _, function() end)

local path = mp.command_native({ "expand-path", o.path })

local uosc_available = false
local command_palette_available = false

local is_windows = package.config:sub(1, 1) == "\\"

local menu = {
    type = 'recent_menu',
    title = o.title,
    items = {},
    item_actions = {
        {
            name = 'remove',
            icon = "delete",
            label = "Remove (del)",
        }
    },
    item_actions_place = "outside",
    callback = { mp.get_script_name(), "uosc-callback" }
}

local dyn_menu = {
    ready = false,
    script_name = 'dyn_menu',
    type = 'submenu',
    submenu = {}
}

local current_item = { nil, nil, nil }

function utf8_char_bytes(str, i)
    local char_byte = str:byte(i)
    if char_byte < 0xC0 then
        return 1
    elseif char_byte < 0xE0 then
        return 2
    elseif char_byte < 0xF0 then
        return 3
    elseif char_byte < 0xF8 then
        return 4
    else
        return 1
    end
end

function utf8_iter(str)
    local byte_start = 1
    return function()
        local start = byte_start
        if #str < start then return nil end
        local byte_count = utf8_char_bytes(str, start)
        byte_start = start + byte_count
        return start, str:sub(start, start + byte_count - 1)
    end
end

function utf8_to_table(str)
    local t = {}
    for _, ch in utf8_iter(str) do
        t[#t + 1] = ch
    end
    return t
end

function utf8_substring(str, indexStart, indexEnd)
    if indexStart > indexEnd then
        return str
    end

    local index = 1
    local substr = ""
    for _, char in utf8_iter(str) do
        if index > indexEnd then
            break
        end
        if index >= indexStart then
            substr = substr .. char
        end
        index = index + (#char > 2 and 2 or 1)
    end
    return substr, index
end

function jaro(s1, s2)
    local match_window = math.floor(math.max(#s1, #s2) / 2.0) - 1
    local matches1 = {}
    local matches2 = {}

    local m = 0;
    local t = 0;

    -- s1/s2 come from utf8_to_table(), which is 1-indexed.  The algorithm
    -- must not touch index 0 (nil), otherwise it invents a match and skews
    -- the similarity for every pair of filenames.
    for i = 1, #s1 do
        local start = math.max(1, i - match_window)
        local final = math.min(i + match_window, #s2)

        for k = start, final do
            if not matches2[k] and s1[i] == s2[k] then
                matches1[i] = true
                matches2[k] = true
                m = m + 1
                break
            end
        end
    end

    if m == 0 then
        return 0.0
    end

    local k = 1
    for i = 1, #s1 do
        if matches1[i] then
            while not matches2[k] do
                k = k + 1
            end

            if s1[i] ~= s2[k] then
                t = t + 1
            end

            k = k + 1
        end
    end

    t = t / 2.0

    return (m / #s1 + m / #s2 + (m - t) / m) / 3.0
end

function jaro_winkler_distance(s1, s2)
    if #s1 + #s2 == 0 then
        return 0.0
    end

    if s1 == s2 then
        return 1.0
    end

    s1 = utf8_to_table(s1)
    s2 = utf8_to_table(s2)

    local d = jaro(s1, s2)
    local p = 0.1
    local l = 0
    while l < 4 and s1[l + 1] and s1[l + 1] == s2[l + 1] do
        l = l + 1
    end

    return d + l * p * (1 - d)
end

function split_path(path)
    return path:match("(.-)([^\\/]-)%.?([^%.\\/]*)$")
end

function is_protocol(path)
    return type(path) == 'string' and (path:find('^%a[%w.+-]-://') ~= nil or path:find('^%a[%w.+-]-:%?') ~= nil)
end

local normalize_path = nil
function normalize(path)
    if normalize_path ~= nil then
        if normalize_path then
            path = mp.command_native({ "normalize-path", path })
        else
            local directory = mp.get_property("working-directory", "")
            path = utils.join_path(directory, path:gsub('^%.[\\/]', ''))
            if is_windows then path = path:gsub("\\", "/") end
        end
        return path
    end

    normalize_path = false

    local commands = mp.get_property_native("command-list", {})
    for _, command in ipairs(commands) do
        if command.name == "normalize-path" then
            normalize_path = true
            break
        end
    end
    return normalize(path)
end

function is_same_series(path1, path2)
    if not o.ignore_same_series then
        return false
    end

    local dir1, filename1, _ = split_path(path1)
    local dir2, filename2, _ = split_path(path2)

    if dir1 ~= dir2 then
        return false
    end

    if filename1 == filename2 then
        return false
    end

    local episode1 = filename1:gsub("^[%[%(]+.-[%]%)]+[%s%[]*", ""):match("(.-%D+)0*%d+")
    local episode2 = filename2:gsub("^[%[%(]+.-[%]%)]+[%s%[]*", ""):match("(.-%D+)0*%d+")
    if episode1 and episode2 and episode1 == episode2 then
        return true
    end

    -- Keep this strict: Jaro-Winkler gives a high score to unrelated names
    -- that share a prefix (e.g. movie sequels).
    local threshold = 0.9
    local similarity = jaro_winkler_distance(filename1, filename2)
    if similarity > threshold then
        return true
    end

    return false
end

function remove_deleted()
    if not o.check_deleted then return end
    local new_items = {}
    for _, item in ipairs(menu.items) do
        local item_path = item.value[2]
        local deleted = false

        if not is_protocol(item_path) then
            local meta = utils.file_info(item_path)
            if not (meta and meta.is_file) then
                deleted = true
            end
        end

        if not deleted then
            new_items[#new_items + 1] = item
        end
    end

    if #menu.items ~= #new_items then
        menu.items = new_items
        write_json()
    end
end

local function sanitize_items(items)
    if type(items) ~= "table" then
        return {}
    end
    local result = {}
    for _, item in ipairs(items) do
        if type(item) == "table"
            and type(item.title) == "string"
            and type(item.value) == "table"
            and type(item.value[1]) == "string"
            and type(item.value[2]) == "string" then
            result[#result + 1] = {
                title = item.title,
                hint = type(item.hint) == "string" and item.hint or "",
                value = item.value,
            }
        end
    end
    return result
end

function read_json(force)
    if o.reduce_io and not force then
        return
    end
    local meta = utils.file_info(path)
    if not meta or not meta.is_file then
        menu.items = {}
        return
    end

    local json_file = io.open(path, "r")
    if not json_file then
        menu.items = {}
        return
    end

    local json = json_file:read("*all")
    json_file:close()

    menu.items = sanitize_items(utils.parse_json(json))
    remove_deleted()
end

function write_json(force)
    if o.reduce_io and not force then
        return
    end
    local json = utils.format_json(menu.items)

    -- Write through a temporary file so an interrupted write cannot leave a
    -- truncated recent.json behind. Fall back to a direct write on platforms
    -- where rename cannot replace an existing file (e.g. Windows).
    local tmp = path .. ".tmp." .. tostring(utils.getpid())
    local json_file = io.open(tmp, "w")
    if json_file then
        json_file:write(json)
        json_file:close()
        if os.rename(tmp, path) then
            if dyn_menu.ready then
                update_dyn_menu_items()
            end
            return
        end
        os.remove(tmp)
    end

    json_file = io.open(path, "w")
    if not json_file then
        mp.msg.warn("recentmenu: cannot write " .. path)
        return
    end
    json_file:write(json)
    json_file:close()

    if dyn_menu.ready then
        update_dyn_menu_items()
    end
end

-- 修复：改为深拷贝构造，防止重复裁剪导致标题永久变短
function clip_uosc_menu_item(m)
    local menu_items = {}
    for _, item in ipairs(m.items) do
        table.insert(menu_items, {
            title = utf8_substring(item.title, 1, o.width),
            hint = item.hint,
            value = item.value
        })
    end
    return {
        type = m.type,
        title = m.title,
        items = menu_items,
        item_actions = m.item_actions,
        item_actions_place = m.item_actions_place,
        callback = m.callback
    }
end

function append_item(fpath, title, hint)
    local new_items = { { title = title, hint = hint, value = { "loadfile", fpath } } }
    read_json()
    for _, value in ipairs(menu.items) do
        local opath = value.value[2]
        if #new_items < o.length and
            fpath ~= opath and
            not is_same_series(fpath, opath)
        then
            new_items[#new_items + 1] = value
        end
    end
    menu.items = new_items
    write_json()
end

function remove_item(index)
    index = tonumber(index)
    if not index or index < 1 or index > #menu.items then
        return
    end
    table.remove(menu.items, index)
    local json = utils.format_json(clip_uosc_menu_item(menu))
    mp.commandv('script-message-to', 'uosc', 'update-menu', json)
    write_json()
end

function open_menu_uosc()
    local json = utils.format_json(clip_uosc_menu_item(menu))
    mp.commandv('script-message-to', 'uosc', 'open-menu', json)
end

function open_menu_command_palette()
    local json = utils.format_json(menu)
    mp.commandv('script-message-to',
        'command_palette',
        'show-command-palette-json', json)
end

function open_menu_select()
    local item_titles, item_values = {}, {}
    for i, v in ipairs(menu.items) do
        item_titles[i] = v.title
        item_values[i] = v.value
    end
    mp.commandv('script-message-to', 'console', 'disable')
    input.select({
        prompt = menu.title .. ':',
        items = item_titles,
        submit = function(id)
            local value = item_values[tonumber(id)]
            if value then
                mp.commandv(unpack(value))
            end
        end,
    })
end

function open_menu()
    read_json()
    if uosc_available then
        open_menu_uosc()
    elseif input_available and input.select then
        open_menu_select()
    elseif command_palette_available then
        open_menu_command_palette()
    else
        mp.msg.warn("No menu providers available")
    end
end

local function quote_command_arg(value)
    return '"' .. tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", " ") .. '"'
end

function update_dyn_menu_items()
    if #menu.items == 0 then
        read_json()
    end
    local submenu = {}
    local menu_items = menu.items
    for _, item in ipairs(menu_items) do
        submenu[#submenu + 1] = {
            title = string.format("%s\t%s", utf8_substring(item.title, 1, o.width), item.hint),
            cmd = string.format("%s %s", item.value[1], quote_command_arg(item.value[2])),
        }
    end
    dyn_menu.submenu = submenu
    mp.commandv('script-message-to', dyn_menu.script_name, 'update', 'recent', utils.format_json(dyn_menu))
end

function play_last()
    read_json()
    if menu.items[1] then
        mp.command_native(menu.items[1].value)
    end
end

function on_load()
    current_item = { nil, nil, nil }
    if not o.enabled then return end
    local fpath = mp.get_property("path")
    if not fpath then return end
    if not is_protocol(fpath) then fpath = normalize(fpath) end
    local _, filename, extension = split_path(fpath)
    filename = filename or fpath
    extension = extension or ""
    local title = mp.get_property("media-title")
    if title then
        title = title:gsub('%.([^%./]+)$', '')
    else
        title = filename
    end
    local hint = os.date("%m/%d %H:%M")
    if is_protocol(fpath) then
        local scheme = fpath:match("^(%a[%w.+-]-)://")
        if scheme == "bd" or
            scheme == "dvd" or
            scheme == "dvb" or
            scheme == "cdda"
        then
            return
        end
        if scheme then
            hint = scheme .. " | " .. hint
        end
    else
        if not title or #utf8_to_table(title) < #utf8_to_table(filename) then
            title = filename
        end
        hint = extension .. " | " .. hint
    end
    hint = hint:upper()
    current_item = { fpath, title, hint }
    append_item(unpack(current_item))
end

function on_end(e)
    if not (e and e.reason and e.reason == "quit") then
        return
    end
    if not current_item[1] then
        return
    end
    append_item(unpack(current_item))
end

mp.add_key_binding(nil, "open", open_menu)
mp.add_key_binding(nil, "last", play_last)
mp.register_event("file-loaded", on_load)
mp.register_event("end-file", on_end)

mp.register_script_message('open-recent-menu', function(provider)
    if provider == nil then
        open_menu()
    elseif provider == "uosc" then
        open_menu_uosc()
    elseif provider == "command-palette" then
        open_menu_command_palette()
    elseif provider == "select" then
        open_menu_select()
    else
        mp.msg.warn(provider .. " not available")
    end
end)

mp.register_script_message('uosc-version', function()
    uosc_available = true
end)
mp.register_script_message('uosc-callback', function(json)
    local event = utils.parse_json(json)
    if type(event) ~= "table" then
        return
    end

    if event.type == "activate" and not event.action then
        if type(event.value) == "table" then
            mp.command_native(event.value)
        end
        mp.commandv('script-message-to', 'uosc', 'close-menu', menu.type)
        return
    end

    if event.type == "activate" and event.action == "remove" then
        remove_item(event.index)
        return
    end

    if event.type == "key" and event.id == "del" then
        local selected = event.selected_item
        if type(selected) == "table" then
            remove_item(selected.index)
        end
        return
    end
end)

mp.register_script_message('command-palette-version', function()
    command_palette_available = true
end)

mp.register_script_message('menu-ready', function(script_name)
    dyn_menu.ready = true
    dyn_menu.script_name = script_name
    update_dyn_menu_items()
end)

if o.reduce_io then
    read_json(true)
    mp.register_event("shutdown", function()
        write_json(true)
    end)
end
