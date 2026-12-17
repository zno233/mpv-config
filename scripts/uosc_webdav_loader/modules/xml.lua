--[[
XML helpers for uosc_webdav_loader.

decode_xml: entity decoding that respects CDATA sections (per the XML spec,
character data inside CDATA is literal and must NOT have its entities resolved).
parse_multistatus: minimal Lua-pattern parsing of a WebDAV PROPFIND response.
]]

local url = require "modules.url"

local M = {}

local XML_ENTITIES = {
    amp = "&",
    lt = "<",
    gt = ">",
    quot = '"',
    apos = "'",
}


-- Decode entities only in normal markup text. Per the XML spec, character data
-- inside CDATA sections is literal and must NOT have its entities resolved.
local function decode_xml(value)
    value = value or ""

    -- Most field text contains neither XML entities nor CDATA; avoid
    -- allocating piece/result tables just to return the input unchanged.
    if not value:find("&", 1, true)
        and not value:find("<![CDATA[", 1, true)
    then
        return value
    end

    local CDATA_OPEN = "<![CDATA["
    local CDATA_CLOSE = "]]>"
    local pieces = {}
    local index = 1
    local length = #value

    while index <= length do
        local cdata_start = value:find(CDATA_OPEN, index, true)

        if not cdata_start then
            pieces[#pieces + 1] = { text = value:sub(index), cdata = false }
            break
        end

        if cdata_start > index then
            pieces[#pieces + 1] = {
                text = value:sub(index, cdata_start - 1),
                cdata = false,
            }
        end

        local content_start = cdata_start + #CDATA_OPEN
        local cdata_end = value:find(CDATA_CLOSE, content_start, true)

        if not cdata_end then
            pieces[#pieces + 1] = { text = value:sub(content_start), cdata = true }
            break
        end

        pieces[#pieces + 1] = {
            text = value:sub(content_start, cdata_end - 1),
            cdata = true,
        }
        index = cdata_end + #CDATA_CLOSE
    end

    local result = {}

    for _, piece in ipairs(pieces) do
        local text = piece.text

        if not piece.cdata and text:find("&", 1, true) then
            text = text:gsub("&(#?[%w]+);", function(entity)
                if entity:sub(1, 1) == "#" then
                    local number = entity:sub(2)
                    local code

                    if number:sub(1, 1):lower() == "x" then
                        code = tonumber(number:sub(2), 16)
                    else
                        code = tonumber(number, 10)
                    end

                    if code and code > 0 and code <= 0x10FFFF then
                        return url.utf8_char(code)
                    end
                else
                    local decoded = XML_ENTITIES[entity]

                    if decoded then
                        return decoded
                    end
                end

                return "&" .. entity .. ";"
            end)
        end

        result[#result + 1] = text
    end

    return table.concat(result)
end


local function parse_multistatus(xml)
    local entries = {}
    local found = false

    for block in xml:gmatch(
        "<[%w_%-:]*response[^>]*>(.-)</[%w_%-:]*response%s*>"
    ) do
        found = true

        local href = block:match(
            "<[%w_%-:]*href[^>]*>(.-)</[%w_%-:]*href%s*>"
        )

        local href_value = href and url.trim(href) or ""

        if href_value ~= "" then
            local is_dir = block:find("<[%w_%-:]*collection[%s/>]") ~= nil
                or href_value:sub(-1) == "/"
            local size = block:match(
                "<[%w_%-:]*getcontentlength[^>]*>(.-)</[%w_%-:]*getcontentlength%s*>"
            )
            local modified = block:match(
                "<[%w_%-:]*getlastmodified[^>]*>(.-)</[%w_%-:]*getlastmodified%s*>"
            )

            entries[#entries + 1] = {
                href = decode_xml(href_value),
                is_dir = is_dir,
                size = size and tonumber(url.trim(decode_xml(size))) or nil,
                modified = modified and decode_xml(url.trim(modified)) or nil,
            }
        end
    end

    if not found then
        return nil, "Invalid PROPFIND response (no <response> entries)"
    end

    return entries
end


M.decode_xml = decode_xml
M.parse_multistatus = parse_multistatus

return M
