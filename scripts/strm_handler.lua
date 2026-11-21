-- strm_handler.lua
-- 让 mpv 把 .strm 当作播放列表解析。
--
-- .strm 本质是文本文件，内容是一行（或多行）真实播放地址；
-- 这正好符合 mpv 的纯文本播放列表格式：没有识别到具体格式时，
-- 按行把每一行当作一个文件/URL。
--
-- 因此这里只强制使用 playlist demuxer，让 mpv 自己下载/读取文本，
-- 不需要 curl、wget 等外部程序。

local mp = require("mp")

local function is_strm(path)
    local target = path

    -- 只有 URL 才去掉 query/fragment；本地文件名里的 ? 是合法字符。
    if path:match("^%a[%w+.-]*://") then
        target = path:gsub("[?#].*$", "")
    end

    return target:sub(-5):lower() == ".strm"
end

mp.add_hook("on_load", 50, function()
    local path = mp.get_property("path")
    if not path or not is_strm(path) then
        return
    end

    mp.set_property("file-local-options/demuxer", "playlist")
    mp.msg.info("STRM: 按播放列表解析 " .. path)
end)
