-- SOURCE: https://github.com/kelciour/mpv-scripts/blob/master/sub-export.lua
-- COMMIT: 29 Aug 2018 5039d8b
--
-- Usage:
-- add bindings to input.conf:
-- key   script-message-to sub_export export-selected-subtitles
--
--  Note:
--     Requires FFmpeg in PATH environment variable or edit ffmpeg_path in the script options,
--     for example, by replacing "ffmpeg" with "C:\Programs\ffmpeg\bin\ffmpeg.exe"
--  Note:
--     The script support subtitles in srt, ass, and sup formats.
--  Note:
--     A small circle at the top-right corner is a sign that export is happenning now.
--  Note:
--     The exported subtitles will be automatically selected with visibility set to true.
--  Note:
--     It could take ~1-5 minutes to export subtitles.

local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require "mp.options"

---- Script Options ----
local o = {
    ffmpeg_path = "ffmpeg",
    -- eng=English, chs=Chinese
    language = "eng",
}

options.read_options(o)
------------------------

-- TMPDIR is the convention on macOS/Linux, TEMP/TMP on Windows.
local function temp_dir()
    return os.getenv("TMPDIR")
        or os.getenv("TEMP")
        or os.getenv("TMP")
        or "/tmp"
end

-- Check writability without truncating an existing subtitle file.
local function is_writable(path)
    local existed = utils.file_info(path) ~= nil
    local file = io.open(path, "a")
    if not file then return false end
    file:close()
    if not existed then os.remove(path) end
    return true
end

-- Keep track metadata from producing an invalid filename on any platform.
local function sanitize_component(value)
    value = tostring(value):gsub("[/\\:*?\"<>|%c]", "_")
    value = value:gsub("^%s+", ""):gsub("[%s%.]+$", "")
    if value == "" then
        return nil
    end
    return value
end

local function process(args, subtitles_file)
    local screenx, screeny, aspect = mp.get_osd_size()

    mp.set_osd_ass(screenx, screeny, "{\\an9}● ")
    local res = mp.command_native({
        name = "subprocess",
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
        args = args,
    })
    mp.set_osd_ass(screenx, screeny, "")
    if res and res.status == 0 then
        if o.language == 'chs' then
            msg.info("当前字幕已导出")
            mp.osd_message("当前字幕已导出")
        else
            msg.info("Finished exporting subtitles")
            mp.osd_message("Finished exporting subtitles")
        end
        mp.commandv("sub-add", subtitles_file)
        mp.set_property("sub-visibility", "yes")
    else
        local stderr = res and res.stderr
        if stderr and stderr ~= "" then
            msg.error(stderr)
        end
        if o.language == 'chs' then
            msg.info("当前字幕导出失败")
            mp.osd_message("当前字幕导出失败, 查看控制台获取更多信息.")
        else
            msg.info("Failed to export subtitles")
            mp.osd_message("Failed to export subtitles, check console for more info.")
        end
    end
end

local function export_selected_subtitles()
    local path = mp.get_property("path")
    if not path then return end
    local dir, filename = utils.split_path(path)
    if not dir or not filename then return end
    local fname = mp.get_property("filename/no-ext") or filename

    local i = 0
    local tracks_count = mp.get_property_number("track-list/count") or 0
    while i < tracks_count do
        local track_type = mp.get_property(string.format("track-list/%d/type", i))
        local track_index = mp.get_property_number(string.format("track-list/%d/ff-index", i))
        local track_selected = mp.get_property(string.format("track-list/%d/selected", i))
        local track_title = mp.get_property(string.format("track-list/%d/title", i))
        local track_lang = mp.get_property(string.format("track-list/%d/lang", i))
        local track_external = mp.get_property(string.format("track-list/%d/external", i))
        local track_codec = mp.get_property(string.format("track-list/%d/codec", i)) or ""

        if track_type == "sub" and track_selected == "yes" then
            if track_external == "yes" then
                if o.language == 'chs' then
                    msg.info("错误:已选择外部字幕")
                    mp.osd_message("错误:已选择外部字幕", 2)
                else
                    msg.info("Error: external subtitles have been selected")
                    mp.osd_message("Error: external subtitles have been selected", 2)
                end
                return
            end

            if track_index == nil then
                msg.error("selected subtitle track has no ff-index")
                return
            end
            local index = string.format("0:%d", track_index)
            local video_file = utils.join_path(dir, filename)

            local subtitles_ext = ".srt"
            if string.find(track_codec, "ass") ~= nil then
                subtitles_ext = ".ass"
            elseif string.find(track_codec, "pgs") ~= nil then
                subtitles_ext = ".sup"
            end

            local track_lang_safe = track_lang and sanitize_component(track_lang)
            local track_title_safe = track_title and sanitize_component(track_title)
            if track_lang_safe then
                if track_title_safe then
                    subtitles_ext = "." .. track_title_safe .. "." .. track_lang_safe .. subtitles_ext
                else
                    subtitles_ext = "." .. track_lang_safe .. subtitles_ext
                end
            end

            local subtitles_file = utils.join_path(dir, fname .. subtitles_ext)

            if not is_writable(subtitles_file) then
                subtitles_file = utils.join_path(temp_dir(), fname .. subtitles_ext)
            end

            if o.language == 'chs' then
                msg.info("正在导出当前字幕")
                mp.osd_message("正在导出当前字幕")
            else
                msg.info("Exporting selected subtitles")
                mp.osd_message("Exporting selected subtitles")
            end

            -- Pass an argument vector instead of a shell command so paths with
            -- spaces or quotes work, and no platform shell is required.
            local args = {
                o.ffmpeg_path,
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", video_file,
                "-map", index,
                "-vn", "-an", "-c:s", "copy",
                subtitles_file,
            }

            local delay = (mp.get_property_number("osd-duration", 1000) or 1000) * 0.001
            mp.add_timeout(delay, function() process(args, subtitles_file) end)

            break
        end

        i = i + 1
    end
end

mp.register_script_message("export-selected-subtitles", export_selected_subtitles)
