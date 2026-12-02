--[[
HTTP / WebDAV layer for uosc_webdav_loader.

Cross-platform curl detection, async PROPFIND requests, HTTP-status error
mapping, and credential scoping (with_auth).
]]

local mp = require "mp"
local utils = require "mp.utils"

local url = require "modules.url"
local config = require "modules.config"

local M = {}

local o = config.o

local is_windows = package.config:sub(1, 1) == "\\"
local curl_binary = url.trim(o.curl)

if curl_binary == "" then
    curl_binary = is_windows and "curl.exe" or "curl"
end


local http_status_messages = {
    [400] = "Bad request",
    [401] = "Authentication failed",
    [403] = "Access denied",
    [404] = "Not found",
    [405] = "PROPFIND is not allowed by this server",
    [408] = "Request timeout",
    [429] = "Too many requests",
    [500] = "Server error",
    [502] = "Bad gateway",
    [503] = "Service unavailable",
    [504] = "Gateway timeout",
}


local function http_error(status)
    status = tonumber(status)

    if not status then
        return nil
    end

    local text = http_status_messages[status]

    if text then
        return string.format("%s (HTTP %d)", text, status)
    end

    if status >= 400 then
        return string.format("HTTP %d", status)
    end

    return nil
end


-- Ask only for the properties used by the browser. Without a body, many
-- WebDAV servers answer with every dead property and expensive metadata
-- (checksums, previews, ...), which makes folder listings unnecessarily slow.
local PROPFIND_BODY = table.concat({
    '<?xml version="1.0" encoding="utf-8"?>',
    '<d:propfind xmlns:d="DAV:">',
    "<d:prop>",
    "<d:resourcetype/>",
    "<d:getcontentlength/>",
    "<d:getlastmodified/>",
    "</d:prop>",
    "</d:propfind>",
})


-- Inject basic-auth userinfo into a WebDAV URL, scoped strictly to o.url.
--
-- SECURITY NOTE: credentials are passed to curl via --user, which makes them
-- visible in the curl child process command line (/proc/*/cmdline) while the
-- request is in flight. o.user/o.pass are read from script-opts (plaintext on
-- disk). Treat this script's config file as secret: restrict filesystem
-- permissions (e.g. chmod 600) and, on shared hosts, prefer netrc or an
-- ephemeral token instead of a long-lived password.
local function with_auth(url_value)
    if o.user == "" or not url_value then
        return url_value
    end

    local scheme = url_value:match("^(%a[%w+.-]*://)")

    if not scheme then
        return url_value
    end

    local lower_scheme = scheme:lower()

    if lower_scheme ~= "http://" and lower_scheme ~= "https://" then
        return url_value
    end

    local rest = url_value:sub(#scheme + 1)
    local authority = rest:match("^[^/]+") or ""

    if authority:find("@", 1, true) then
        return url_value
    end

    -- Never forward credentials to a URL outside the configured WebDAV root.
    if not url.is_within_root(url_value, o.url) then
        return url_value
    end

    return lower_scheme
        .. url.url_encode_component(o.user)
        .. ":"
        .. url.url_encode_component(o.pass)
        .. "@"
        .. rest
end


local function propfind(url_value, callback)
    local args = {
        curl_binary,
        "--silent",
        "--show-error",
        "--location",
        "--max-redirs", "5",
        "--compressed",
        "--connect-timeout", tostring(o.connect_timeout),
        "--max-time", tostring(o.max_time),
        "--request", "PROPFIND",
        "--header", "Depth: 1",
        "--header", "Content-Type: application/xml; charset=utf-8",
        "--header", "Accept: application/xml",
        "--data-binary", PROPFIND_BODY,
        "--write-out", "\n__WEBDAV_STATUS__:%{http_code}",
    }

    if o.user ~= "" and url.is_within_root(url_value, o.url) then
        args[#args + 1] = "--basic"
        args[#args + 1] = "--user"
        args[#args + 1] = o.user .. ":" .. o.pass
    end

    args[#args + 1] = "--url"
    args[#args + 1] = url_value

    local finished = false

    local function finish(ok, body, status, err)
        if finished then
            return
        end

        finished = true
        callback(ok, body, status, err)
    end

    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
    }, function(success, result)
        if not success or not result then
            finish(false, nil, nil, "curl failed to start")
            return
        end

        if result.status ~= 0 then
            local stderr = url.trim(result.stderr)

            if stderr == "" then
                stderr = "no error output"
            end

            finish(
                false,
                nil,
                nil,
                string.format(
                    "curl exit code %s: %s",
                    tostring(result.status),
                    url.truncated_utf8(stderr, 180)
                )
            )
            return
        end

        local output = result.stdout or ""
        local body, status = output:match(
            "^(.-)\n__WEBDAV_STATUS__:(%d+)%s*$"
        )

        if not body then
            body = output
        end

        local error_message = http_error(status)

        if error_message then
            finish(false, body, status, error_message)
            return
        end

        finish(true, body, status, nil)
    end)

    if not ok then
        return nil, tostring(handle)
    end

    if not handle then
        return nil, "Failed to start curl"
    end

    return handle
end


M.curl_binary = curl_binary
M.http_error = http_error
M.with_auth = with_auth
M.propfind = propfind
M.PROPFIND_BODY = PROPFIND_BODY

return M
