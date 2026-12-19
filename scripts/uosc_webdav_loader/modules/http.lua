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


local function append_propfind_args(args, url_value)
    args[#args + 1] = "--silent"
    args[#args + 1] = "--show-error"
    args[#args + 1] = "--location"
    args[#args + 1] = "--max-redirs"
    args[#args + 1] = "5"
    args[#args + 1] = "--compressed"
    args[#args + 1] = "--connect-timeout"
    args[#args + 1] = tostring(o.connect_timeout)
    args[#args + 1] = "--max-time"
    args[#args + 1] = tostring(o.max_time)
    args[#args + 1] = "--request"
    args[#args + 1] = "PROPFIND"
    args[#args + 1] = "--header"
    args[#args + 1] = "Depth: 1"
    args[#args + 1] = "--header"
    args[#args + 1] = "Content-Type: application/xml; charset=utf-8"
    args[#args + 1] = "--header"
    args[#args + 1] = "Accept: application/xml"
    args[#args + 1] = "--data-binary"
    args[#args + 1] = PROPFIND_BODY

    if o.user ~= "" and url.is_within_root(url_value, o.url) then
        args[#args + 1] = "--basic"
        args[#args + 1] = "--user"
        args[#args + 1] = o.user .. ":" .. o.pass
    end
end


local function propfind(url_value, callback)
    local args = { curl_binary }

    append_propfind_args(args, url_value)
    args[#args + 1] = "--write-out"
    args[#args + 1] = "\n__WEBDAV_STATUS__:%{http_code}"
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


-- Batched sibling-folder PROPFINDs in one curl multi process. Running many
-- URLs through `--parallel` lets libcurl reuse already-open HTTP/TLS
-- connections between them instead of paying a fresh handshake for every
-- folder. Response bodies go to per-request temp files while write-out
-- markers on stdout identify each HTTP status.
local BATCH_MARKER = "__WEBDAV_BATCH__:"


local function remove_temp_files(paths)
    for _, path in ipairs(paths) do
        pcall(os.remove, path)
    end
end


local function propfind_batch(url_values, callback)
    local count = #url_values

    if count == 0 then
        mp.add_timeout(0, function()
            callback({})
        end)
        return nil
    end

    local temp_paths = {}

    for index = 1, count do
        local ok, path = pcall(os.tmpname)

        if not ok or type(path) ~= "string" or path == "" then
            remove_temp_files(temp_paths)
            return nil, "Failed to create temporary file for batch request"
        end

        temp_paths[index] = path
    end

    local args = {
        curl_binary,
        "--parallel",
        "--parallel-max",
        tostring(math.max(1, math.min(count, o.max_concurrent))),
    }

    for index, url_value in ipairs(url_values) do
        if index > 1 then
            args[#args + 1] = "--next"
        end

        append_propfind_args(args, url_value)
        args[#args + 1] = "--output"
        args[#args + 1] = temp_paths[index]
        args[#args + 1] = "--write-out"
        args[#args + 1] = "\n" .. BATCH_MARKER
            .. tostring(index) .. ":%{http_code}\n"
        args[#args + 1] = "--url"
        args[#args + 1] = url_value
    end

    local finished = false

    local function finish(success, result)
        if finished then
            return
        end

        finished = true

        local statuses = {}
        local stdout = success and result and result.stdout or ""

        for index, status in stdout:gmatch(
            BATCH_MARKER .. "(%d+):(%d+)"
        ) do
            statuses[tonumber(index)] = tonumber(status)
        end

        local stderr = success and result and url.trim(result.stderr or "")
            or ""
        local exit_code = success and result and tonumber(result.status) or nil
        local fallback_error

        if not success or not result then
            fallback_error = "curl failed to start"
        else
            local detail = stderr ~= ""
                and url.truncated_utf8(stderr, 180)
                or "no error output"

            if exit_code and exit_code ~= 0 then
                fallback_error = string.format(
                    "curl exit code %s: %s",
                    tostring(exit_code),
                    detail
                )
            else
                fallback_error = "curl request failed: " .. detail
            end
        end

        local results = {}

        for index = 1, count do
            local body = nil
            local file = io.open(temp_paths[index], "rb")

            if file then
                body = file:read("*a")
                file:close()
            end

            local status = statuses[index]

            if status and status >= 100 then
                local error_message = http_error(status)

                if error_message then
                    results[index] = {
                        ok = false,
                        body = body,
                        status = status,
                        err = error_message,
                    }
                else
                    results[index] = {
                        ok = true,
                        body = body or "",
                        status = status,
                        err = nil,
                    }
                end
            else
                results[index] = {
                    ok = false,
                    body = body,
                    status = status,
                    err = fallback_error,
                }
            end
        end

        remove_temp_files(temp_paths)
        callback(results)
    end

    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
    }, finish)

    if not ok then
        remove_temp_files(temp_paths)
        return nil, tostring(handle)
    end

    if not handle then
        remove_temp_files(temp_paths)
        return nil, "Failed to start curl"
    end

    return handle
end


M.curl_binary = curl_binary
M.with_auth = with_auth
M.propfind = propfind
M.propfind_batch = propfind_batch

return M
