--[[
Automatic same-directory subtitle loading for uosc_webdav_loader.

WebDAV playback bypasses mpv's local `sub-auto` directory scan. This module
reuses the folder listing (which caches subtitle files separately from media
files) and adds matching subtitles for the currently loaded WebDAV file,
including files reached through the browser's playlist.

Matching helpers are pure Lua functions kept separate from the event and
request plumbing below.
]]

local mp = require "mp"
local msg = require "mp.msg"

local url = require "modules.url"
local http = require "modules.http"
local scan = require "modules.scan"
local cache = require "modules.cache"
local config = require "modules.config"

local M = {}

local o = config.o

----------------------------------------------------------------------
-- Pure subtitle matching and ranking
----------------------------------------------------------------------

local QUALIFIER_TOKENS = {}
for _, token in ipairs({
    "default", "forced", "sdh", "cc", "hi", "signs", "songs",
    "commentary", "comment", "comments", "full", "dub", "sub", "subs",
    "foreign", "only", "normal", "alt", "alternate", "track", "audio",
    "simplified", "traditional", "mandarin", "cantonese",
    "english", "chinese", "japanese", "korean", "french", "german",
    "spanish", "portuguese", "russian", "italian", "arabic",
    -- Common Chinese language labels found in subtitle filenames.
    "中文", "中字", "简体", "简中", "繁体", "繁中",
    "英文", "英语", "日文", "日语", "日本語", "韩文", "韩语",
}) do
    QUALIFIER_TOKENS[token] = true
end

-- ISO 639-1/2 language codes commonly used in subtitle filenames, plus
-- common Chinese/pinyin abbreviations.
local LANGUAGE_TOKENS = {}
for _, token in ipairs({
    "af", "afr", "am", "amh", "ar", "ara", "az", "aze",
    "be", "bel", "bg", "bul", "bn", "ben", "bs", "bos",
    "ca", "cat", "cs", "ces", "cze", "cy", "cym", "wel",
    "da", "dan", "de", "deu", "ger", "el", "ell", "gre",
    "en", "eng", "eo", "epo", "es", "spa", "et", "est",
    "eu", "eus", "baq", "fa", "fas", "per", "fi", "fin",
    "fr", "fra", "fre", "ga", "gle", "gl", "glg", "gu", "guj",
    "he", "heb", "hi", "hin", "hr", "hrv", "hu", "hun",
    "hy", "hye", "arm", "id", "ind", "is", "isl", "ice",
    "it", "ita", "ja", "jpn", "ka", "kat", "geo", "kk", "kaz",
    "km", "khm", "kn", "kan", "ko", "kor", "lb", "ltz",
    "lo", "lao", "lt", "lit", "lv", "lav", "mk", "mkd", "mac",
    "ml", "mal", "mn", "mon", "mr", "mar", "ms", "msa", "may",
    "my", "mya", "bur", "nb", "nob", "ne", "nep", "nl", "nld", "dut",
    "nn", "nno", "no", "nor", "pa", "pan", "pl", "pol",
    "pt", "por", "ro", "ron", "rum", "ru", "rus", "sk", "slk", "slo",
    "sl", "slv", "sq", "sqi", "alb", "sr", "srp", "sv", "swe",
    "sw", "swa", "ta", "tam", "te", "tel", "th", "tha",
    "tr", "tur", "uk", "ukr", "ur", "urd", "uz", "uzb",
    "vi", "vie", "yi", "yid", "zu", "zul",
    "chi", "zho", "zh", "chs", "cht", "sc", "tc", "cn", "tw", "hk",
}) do
    LANGUAGE_TOKENS[token] = true
end

local SCRIPT_TOKENS = {}
for _, token in ipairs({
    "arab", "cyrl", "deva", "grek", "hang", "hans", "hant",
    "hebr", "hira", "kana", "latn", "thai",
}) do
    SCRIPT_TOKENS[token] = true
end

local REGION_TOKENS = {}
for _, token in ipairs({
    "au", "at", "be", "br", "ca", "ch", "cz", "de", "dk",
    "es", "fi", "fr", "gb", "gr", "hk", "hu", "id", "ie",
    "il", "in", "ir", "it", "jp", "kr", "mo", "mx", "my",
    "nl", "no", "nz", "ph", "pk", "pl", "pt", "ro", "ru",
    "sa", "se", "sg", "sk", "th", "tr", "tw", "uk", "us",
    "vn", "za", "cn",
}) do
    REGION_TOKENS[token] = true
end

-- Aliases let a preferred --slang entry match equivalent tags, e.g. slang
-- "chs" matches "zh-Hans", "zh_CN", "sc" or "简中".
local ZH_HANS_ALIASES = {
    "zh-hans", "zh-cn", "zh-sg", "chs", "sc", "cn",
    "simplified", "简体", "简中",
}
local ZH_HANT_ALIASES = {
    "zh-hant", "zh-tw", "zh-hk", "zh-mo", "cht", "tc",
    "traditional", "繁體", "繁体", "繁中",
}
local ZH_GENERIC_ALIASES = {
    "zh", "chi", "zho", "chinese", "中文", "mandarin", "cantonese",
}

local ALIAS_TERMS_BY_SLANG = {}


local function add_alias_group(slang_terms, compatible_terms)
    local terms = {}
    local seen = {}

    local function append(list)
        for _, term in ipairs(list or {}) do
            if not seen[term] then
                seen[term] = true
                terms[#terms + 1] = term
            end
        end
    end

    append(slang_terms)
    append(compatible_terms)

    for _, term in ipairs(slang_terms) do
        ALIAS_TERMS_BY_SLANG[term] = terms
    end
end


local function concat_lists(...)
    local result = {}

    for _, list in ipairs({...}) do
        for _, item in ipairs(list) do
            result[#result + 1] = item
        end
    end

    return result
end


-- Chinese generic and simplified/traditional tags match each other in both
-- directions, while simplified and traditional stay distinct from each other.
add_alias_group(ZH_HANS_ALIASES, ZH_GENERIC_ALIASES)
add_alias_group(ZH_HANT_ALIASES, ZH_GENERIC_ALIASES)
add_alias_group(ZH_GENERIC_ALIASES, concat_lists(ZH_HANS_ALIASES, ZH_HANT_ALIASES))

for _, group in ipairs({
    {"en", "eng", "english", "英文", "英语"},
    {"ja", "jpn", "japanese", "日文", "日语", "日本語"},
    {"ko", "kor", "korean", "韩文", "韩语"},
    {"fr", "fra", "fre", "french"},
    {"de", "deu", "ger", "german"},
    {"es", "spa", "spanish"},
    {"pt", "por", "portuguese"},
    {"ru", "rus", "russian"},
    {"it", "ita", "italian"},
}) do
    add_alias_group(group)
end


local function trim(text)
    return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end


local function is_utf8_continuation(byte)
    return type(byte) == "number"
        and byte >= 0x80
        and byte <= 0xBF
end


local function continuation_byte_at(text, index)
    local byte = text:byte(index)

    if is_utf8_continuation(byte) then
        return byte
    end

    return nil
end


local function decode_utf8_at(text, index)
    local first = text:byte(index)

    if not first then
        return nil
    end

    if first < 0x80 then
        return first
    end

    if first >= 0xC2 and first <= 0xDF then
        local second = continuation_byte_at(text, index + 1)

        if second then
            return (first - 0xC0) * 64 + (second - 0x80)
        end
    elseif first >= 0xE0 and first <= 0xEF then
        local second = continuation_byte_at(text, index + 1)
        local third = continuation_byte_at(text, index + 2)

        if second and third
            and not (first == 0xE0 and second < 0xA0)
            and not (first == 0xED and second >= 0xA0)
        then
            return (first - 0xE0) * 4096
                + (second - 0x80) * 64
                + (third - 0x80)
        end
    elseif first >= 0xF0 and first <= 0xF4 then
        local second = continuation_byte_at(text, index + 1)
        local third = continuation_byte_at(text, index + 2)
        local fourth = continuation_byte_at(text, index + 3)

        if second and third and fourth
            and not (first == 0xF0 and second < 0x90)
            and not (first == 0xF4 and second >= 0x90)
        then
            return (first - 0xF0) * 262144
                + (second - 0x80) * 4096
                + (third - 0x80) * 64
                + (fourth - 0x80)
        end
    end

    return nil
end


local function is_punctuation_codepoint(codepoint)
    return (codepoint >= 0x00A0 and codepoint <= 0x00BF)
        or (codepoint >= 0x2000 and codepoint <= 0x206F)
        or (codepoint >= 0x3000 and codepoint <= 0x303F)
        or (codepoint >= 0xFE10 and codepoint <= 0xFE1F)
        or (codepoint >= 0xFE30 and codepoint <= 0xFE4F)
        or (codepoint >= 0xFF01 and codepoint <= 0xFF0F)
        or (codepoint >= 0xFF1A and codepoint <= 0xFF20)
        or (codepoint >= 0xFF3B and codepoint <= 0xFF40)
        or (codepoint >= 0xFF5B and codepoint <= 0xFF65)
end


local function is_word_codepoint(codepoint)
    if not codepoint then
        return false
    end

    if codepoint < 0x80 then
        return (codepoint >= 0x30 and codepoint <= 0x39)
            or (codepoint >= 0x41 and codepoint <= 0x5A)
            or (codepoint >= 0x61 and codepoint <= 0x7A)
    end

    return not is_punctuation_codepoint(codepoint)
end


-- Treat non-ASCII letters/ideographs as word characters too, so a media name
-- such as "电影" does not fuzzy-match the longer title "电影名".
local function has_word_character_at(text, index)
    if index < 1 or index > #text then
        return false
    end

    if is_utf8_continuation(text:byte(index)) then
        return true
    end

    return is_word_codepoint(decode_utf8_at(text, index))
end


local function previous_character_start(text, position)
    local index = position - 1

    if index < 1 then
        return nil
    end

    while index > 1 and is_utf8_continuation(text:byte(index)) do
        index = index - 1
    end

    return index
end


local function has_boundary_after(text, last)
    if last >= #text then
        return true
    end

    return not has_word_character_at(text, last + 1)
end


local function has_token(text, token)
    local start = 1

    while start <= #text do
        local first, last = text:find(token, start, true)

        if not first then
            return false
        end

        local previous = previous_character_start(text, first)
        local before_ok = previous == nil
            or not has_word_character_at(text, previous)
        local after_ok = has_boundary_after(text, last)

        if before_ok and after_ok then
            return true
        end

        start = last + 1
    end

    return false
end


local function normalize_separators(text)
    return (tostring(text or ""):lower():gsub("[%s%._]+", "-"))
end


local function normalize_code(text)
    return (trim(text):lower():gsub("[%s_]+", "-"))
end


local function filename_stem(name)
    return ((tostring(name or "")):gsub("%.[^%.]+$", ""))
end


local CJK_PUNCTUATION = {
    "。", "、", "，", "；", "：", "！", "？", "【", "】",
    "「", "」", "『", "』", "《", "》", "〈", "〉", "（", "）",
    "～", "　",
}


-- Normalize the --slang list once per match run instead of once per
-- candidate subtitle and per code lookup.
local function normalize_slang(slang)
    local normalized = {}

    for index, raw_code in ipairs(slang or {}) do
        local code = normalize_code(raw_code)

        if code ~= "" and code ~= "*" then
            normalized[#normalized + 1] = {
                index = index,
                code = code,
            }
        end
    end

    return normalized
end


-- `remainder_text` and every entry in `slang_codes` are already lowercase
-- and normalized by the caller.
local function suffix_is_qualifier(remainder_text, slang_codes)
    if remainder_text == "" then
        return false
    end

    -- All CJK punctuation entries are multi-byte; skip 20+ gsub passes for
    -- the common ASCII-only suffix (".chs", ".en", ...).
    if remainder_text:find("[\128-\255]") then
        for _, punctuation in ipairs(CJK_PUNCTUATION) do
            remainder_text = remainder_text:gsub(punctuation, ".")
        end
    end

    local normalized_remainder = normalize_separators(remainder_text)

    for _, entry in ipairs(slang_codes) do
        if has_token(normalized_remainder, entry.code) then
            return true
        end
    end

    local found = false

    for token in remainder_text:gmatch("[^%s%._%-%[%]%(%)&+,;]+") do
        found = true

        if QUALIFIER_TOKENS[token]
            or LANGUAGE_TOKENS[token]
            or SCRIPT_TOKENS[token]
            or REGION_TOKENS[token]
            or ALIAS_TERMS_BY_SLANG[token]
        then
            -- Recognized language/qualifier token.
        else
            return false
        end
    end

    return found
end


--- Mirror mpv's practical --sub-auto=exact semantics.
--- The subtitle stem must either equal the media stem or extend it with a
--- separator followed by recognized language/qualifier tokens. This rejects
--- unrelated release tags such as ".1080p" or ".WEB-DL".
--- Both stems are already lowercased by `match`.
local function exact_match(sub_stem, media_stem, slang_codes)
    if media_stem == "" then
        return false
    end

    if sub_stem == media_stem then
        return true
    end

    if sub_stem:sub(1, #media_stem) ~= media_stem then
        return false
    end

    local next_index = #media_stem + 1

    if next_index > #sub_stem
        or has_word_character_at(sub_stem, next_index)
    then
        return false
    end

    return suffix_is_qualifier(
        sub_stem:sub(#media_stem + 1),
        slang_codes
    )
end


--- Boundary-aware fuzzy matching. Avoids false positives such as matching
--- "show.s01e1" against "show.s01e10" or "movie" against "movie2".
--- Both stems are already lowercased by `match`.
local function fuzzy_match(sub_stem, media_stem)
    if media_stem == "" then
        return false
    end

    local start = 1

    while start <= #sub_stem do
        local first, last = sub_stem:find(media_stem, start, true)

        if not first then
            return false
        end

        local previous = previous_character_start(sub_stem, first)
        local before_ok = previous == nil
            or not has_word_character_at(sub_stem, previous)
        local after_ok = has_boundary_after(sub_stem, last)

        if before_ok and after_ok then
            return true
        end

        start = first + 1
    end

    return false
end


local function find_alias_in_text(normalized_text, slang_code)
    local aliases = ALIAS_TERMS_BY_SLANG[slang_code]

    if not aliases then
        return false
    end

    for _, alias in ipairs(aliases) do
        if has_token(normalized_text, alias) then
            return true
        end
    end

    return false
end


-- Return the part of the subtitle stem after a boundary-respecting occurrence
-- of the media stem, or nil when the media stem is not present.
-- Both stems are already lowercased by the caller.
local function suffix_after_media(sub_stem, media_stem)
    if media_stem == "" then
        return nil
    end

    local start = 1

    while start <= #sub_stem do
        local first, last = sub_stem:find(media_stem, start, true)

        if not first then
            return nil
        end

        local previous = previous_character_start(sub_stem, first)
        local before_ok = previous == nil
            or not has_word_character_at(sub_stem, previous)
        local after_ok = has_boundary_after(sub_stem, last)

        if before_ok and after_ok then
            return sub_stem:sub(last + 1)
        end

        start = first + 1
    end

    return nil
end


--- Return (slang_index, matched_code) for the best preferred language found
--- in the subtitle stem, or (math.huge, nil) when none matches. When
--- `media_stem` is provided, only the subtitle suffix after the media name is
--- inspected so language-like words inside the movie title cannot match.
--- `sub_stem` is already lowercased and `slang_codes` normalized by `match`.
local function language_rank(sub_stem, slang_codes, media_stem)
    local normalized_stem

    if media_stem ~= nil then
        local suffix = suffix_after_media(sub_stem, media_stem)

        if suffix ~= nil then
            normalized_stem = normalize_separators(suffix)
        end
    end

    if normalized_stem == nil then
        normalized_stem = normalize_separators(sub_stem)
    end

    for _, entry in ipairs(slang_codes) do
        if has_token(normalized_stem, entry.code)
            or find_alias_in_text(normalized_stem, entry.code)
        then
            return entry.index, entry.code
        end
    end

    return math.huge, nil
end


--- Match and rank subtitle items.
--- Each item must have a `name` (or `url` with a filename) field. The returned
--- records are `{ item, name, kind_rank, relevance, language, language_rank }`
--- in playback-preference order (best first).
local function match(media_name, items, opts)
    opts = opts or {}

    local mode = opts.mode or "fuzzy"

    if mode == "no"
        or (mode ~= "exact" and mode ~= "fuzzy" and mode ~= "all")
    then
        return {}
    end

    local media_stem = filename_stem(media_name):lower()

    if media_stem == "" then
        return {}
    end

    local slang_codes = normalize_slang(opts.slang)
    local candidates = {}

    for _, item in ipairs(items or {}) do
        local name = item.name
            or tostring(item.url or ""):match("([^/\\]+)$")
            or ""
        local sub_stem = filename_stem(name):lower()
        local relevance = 0
        local kind_rank = nil

        if exact_match(sub_stem, media_stem, slang_codes) then
            kind_rank = sub_stem == media_stem and 0 or 1
        elseif fuzzy_match(sub_stem, media_stem) then
            kind_rank = 2
        elseif mode == "all" then
            kind_rank = 3
            relevance = 1
        end

        if mode == "exact" and kind_rank and kind_rank > 1 then
            kind_rank = nil
        end

        if kind_rank then
            local rank, language = language_rank(
                sub_stem,
                slang_codes,
                media_stem
            )

            candidates[#candidates + 1] = {
                item = item,
                name = name,
                kind_rank = kind_rank,
                relevance = relevance,
                language = language,
                language_rank = rank,
            }
        end
    end

    table.sort(candidates, function(left, right)
        if left.relevance ~= right.relevance then
            return left.relevance < right.relevance
        end

        if left.language_rank ~= right.language_rank then
            return left.language_rank < right.language_rank
        end

        if left.kind_rank ~= right.kind_rank then
            return left.kind_rank < right.kind_rank
        end

        if #left.name ~= #right.name then
            return #left.name < #right.name
        end

        return left.name < right.name
    end)

    return candidates
end


----------------------------------------------------------------------
-- mpv runtime integration
----------------------------------------------------------------------

local request_token = 0
local pending_handle = nil


local function read_string_option(name, fallback)
    local ok, value = pcall(mp.get_property, "options/" .. name)

    if not ok or type(value) ~= "string" then
        ok, value = pcall(mp.get_property, name)
    end

    if ok and type(value) == "string" then
        return value
    end

    return fallback
end


local function read_list_option(name)
    local ok, value = pcall(
        mp.get_property_native,
        "options/" .. name
    )

    if not ok or value == nil then
        ok, value = pcall(mp.get_property, name)
    end

    local result = {}

    if ok and type(value) == "table" then
        for _, item in ipairs(value) do
            result[#result + 1] = tostring(item)
        end
    elseif ok and type(value) == "string" then
        for item in value:gmatch("[^,]+") do
            result[#result + 1] = url.trim(item)
        end
    end

    return result
end


local function existing_subtitle_urls()
    local existing = {}
    local ok, tracks = pcall(mp.get_property_native, "track-list")

    if not ok or type(tracks) ~= "table" then
        return existing
    end

    for _, track in ipairs(tracks) do
        if type(track) == "table" and track.type == "sub" and track.external then
            local filename = track["external-filename"]
                or track.filename
                or track.url

            if type(filename) == "string" and filename ~= "" then
                local cleaned = url.strip_userinfo(filename)
                local key = url.canonical_url(cleaned) or cleaned
                existing[key] = true
            end
        end
    end

    return existing
end


local function add_matching_subtitles(media_url, subtitle_nodes)
    local mode = read_string_option("sub-auto", "fuzzy")

    if mode == "no" or mode ~= "exact"
        and mode ~= "fuzzy"
        and mode ~= "all"
    then
        return
    end

    local media_name = url.filename_from_url(media_url)
    local eligible = {}

    for _, node in ipairs(subtitle_nodes or {}) do
        if type(node) == "table"
            and not node.is_dir
            and type(node.url) == "string"
            and url.is_within_root(node.url, o.url)
            and config.is_subtitle_extension(url.get_extension(node.url))
        then
            eligible[#eligible + 1] = {
                node = node,
                name = node.name or url.filename_from_url(node.url),
            }
        end
    end

    local candidates = match(media_name, eligible, {
        mode = mode,
        slang = read_list_option("slang"),
    })

    local existing = existing_subtitle_urls()
    local added = {}
    local added_count = 0

    for _, candidate in ipairs(candidates) do
        local node_url = candidate.item.node.url
        local key = url.canonical_url(node_url) or node_url

        if not existing[key] and not added[key] then
            added[key] = true
            added_count = added_count + 1

            local flags = added_count == 1 and "cached" or "auto"
            local sub_url = http.with_auth(node_url)

            if candidate.language then
                mp.commandv(
                    "sub-add",
                    sub_url,
                    flags,
                    candidate.name,
                    candidate.language
                )
            else
                mp.commandv("sub-add", sub_url, flags, candidate.name)
            end
        end
    end
end


local function new_request()
    request_token = request_token + 1

    if pending_handle then
        pcall(mp.abort_async_command, pending_handle)
        pending_handle = nil
    end

    return request_token
end


local function webdav_media_url(value)
    local cleaned = url.strip_userinfo(value)

    if cleaned:match("^https?://")
        and url.is_within_root(cleaned, o.url)
        and not config.is_subtitle_extension(url.get_extension(cleaned))
    then
        return cleaned
    end

    return nil
end


local function on_file_loaded()
    local token = new_request()

    config.refresh_subtitle_extensions()

    -- `.strm` entries are expanded by mpv as playlists, so `path` is the
    -- resolved stream URL (often on another host) while `playlist-path` keeps
    -- the original WebDAV `.strm` URL. Prefer `path` for normal files and fall
    -- back to `playlist-path` for playlist expansion.
    local path_value = mp.get_property("path")
    local playlist_value = mp.get_property("playlist-path")
    local path_url = webdav_media_url(path_value)
    local playlist_url = webdav_media_url(playlist_value)
    local media_url = path_url or playlist_url

    if not path_url
        and path_value
        and playlist_url
        and url.get_extension(playlist_url) == "strm"
    then
        -- Remember where the resolved target came from. History menus and
        -- other scripts reopen the resolved URL directly, with no
        -- `playlist-path` to recover the WebDAV folder from.
        cache.remember_source(path_value, playlist_url)
    end

    if not media_url and path_value then
        media_url = webdav_media_url(cache.get_source(path_value))
    end

    if not media_url then
        return
    end

    local folder_url = url.parent_folder_url(media_url)

    if not folder_url then
        return
    end

    scan.list_folder(folder_url, {
        force = false,
        -- Persist this single-folder listing like browser navigation does so
        -- direct/history playback avoids another PROPFIND after a restart
        -- within the cache TTL.
        persist_cache = true,
        -- Already refreshed at the top of on_file_loaded.
        refresh_subtitles = false,
        is_cancelled = function()
            return token ~= request_token
        end,
        on_handle = function(handle, remove)
            if token ~= request_token then
                return
            end

            if remove then
                if pending_handle == handle then
                    pending_handle = nil
                end
            else
                pending_handle = handle
            end
        end,
    }, function(ok, files, folders, subtitles, err)
        if token ~= request_token then
            return
        end

        pending_handle = nil

        if not ok then
            msg.verbose(
                string.format(
                    "WebDAV subtitle listing failed for %s: %s",
                    folder_url,
                    tostring(err or "request failed")
                )
            )
            return
        end

        add_matching_subtitles(media_url, subtitles)
    end)
end


local function init()
    mp.register_event("file-loaded", on_file_loaded)
end


M.init = init

return M
