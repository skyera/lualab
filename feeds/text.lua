-- =============================================================================
-- feeds - Text and URL Helpers
--
-- Turns the bytes of a feed into clean UTF-8, HTML into plain text, and
-- relative links into full ones. Feeds are untrusted, so every loop here
-- takes time proportional to its input.
-- =============================================================================

local bit = require("bit")

local REPLACEMENT = "\239\191\189" -- U+FFFD
local REPLACEMENT_CODEPOINT = 0xFFFD
local MAX_CODEPOINT = 0x10FFFF

-- What bytes 128 to 159 mean in Windows-1252; 0 marks an unused byte.
local CP1252 = {
    0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
    0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
}

local SINGLE_BYTE_ENCODINGS = {
    ["iso-8859-1"] = true,
    ["latin1"] = true,
    ["windows-1252"] = true,
    ["cp1252"] = true,
}

local UTF8_ENCODINGS = {
    ["utf-8"] = true,
    ["utf8"] = true,
    ["us-ascii"] = true,
    ["ascii"] = true,
}

local NAMED_ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
    nbsp = "\194\160", copy = "\194\169", reg = "\194\174",
    laquo = "\194\171", raquo = "\194\187", middot = "\194\183",
    ndash = "\226\128\147", mdash = "\226\128\148",
    lsquo = "\226\128\152", rsquo = "\226\128\153",
    ldquo = "\226\128\156", rdquo = "\226\128\157",
    bull = "\226\128\162", hellip = "\226\128\166",
    trade = "\226\132\162", euro = "\226\130\172",
}

-- Tags that separate words. Others, such as <b>, can be inside a word.
local BLOCK_TAGS = {
    p = true, br = true, div = true, li = true, tr = true, td = true,
    th = true, h1 = true, h2 = true, h3 = true, h4 = true, h5 = true,
    h6 = true, hr = true, pre = true, blockquote = true, img = true,
}

-- Tags whose content is not text for the reader.
local HIDDEN_TAGS = {
    script = "</[sS][cC][rR][iI][pP][tT]",
    style = "</[sS][tT][yY][lL][eE]",
}

local M = {}

-- =============================================================================
-- Text Encoding
-- =============================================================================

local function encode_utf8(codepoint)
    if codepoint < 0x80 then
        return string.char(codepoint)
    end
    local last = 0x80 + codepoint % 64
    local rest = math.floor(codepoint / 64)
    if codepoint < 0x800 then
        return string.char(0xC0 + rest, last)
    end
    local middle = 0x80 + rest % 64
    rest = math.floor(rest / 64)
    if codepoint < 0x10000 then
        return string.char(0xE0 + rest, middle, last)
    end
    return string.char(
        0xF0 + math.floor(rest / 64), 0x80 + rest % 64, middle, last
    )
end

--- Map a Windows-1252 number to Unicode; other numbers stay as they are.
local function map_cp1252(number)
    local mapped = CP1252[number - 127]
    if mapped == 0 then
        return REPLACEMENT_CODEPOINT
    end
    return mapped or number
end

local function decode_cp1252(bytes)
    return (bytes:gsub("[\128-\255]", function(character)
        return encode_utf8(map_cp1252(character:byte()))
    end))
end

--- Decode UTF-16; `high` and `low` are the offsets of the bytes in a unit.
local function decode_utf16(bytes, high, low)
    local characters = {}
    local lead
    for index = 1, #bytes - 1, 2 do
        local unit = bytes:byte(index + high) * 256 + bytes:byte(index + low)
        if unit >= 0xD800 and unit < 0xDC00 then
            lead = unit
        else
            if lead and unit >= 0xDC00 and unit < 0xE000 then
                unit = 0x10000 + (lead - 0xD800) * 1024 + unit - 0xDC00
            elseif unit >= 0xDC00 and unit < 0xE000 then
                unit = REPLACEMENT_CODEPOINT
            end
            characters[#characters + 1] = encode_utf8(unit)
            lead = nil
        end
    end
    return table.concat(characters)
end

local function is_continuation(byte)
    return byte ~= nil and bit.band(byte, 0xC0) == 0x80
end

--- Return the length of the valid UTF-8 sequence at `index`, or nil.
local function get_sequence_length(bytes, index)
    local first, second, third, fourth = bytes:byte(index, index + 3)
    if first < 0xC2 or first > 0xF4 or not is_continuation(second) then
        return nil
    end
    if first < 0xE0 then
        return 2
    end
    if not is_continuation(third)
        or (first == 0xE0 and second < 0xA0)
        or (first == 0xED and second > 0x9F) then
        return nil
    end
    if first < 0xF0 then
        return 3
    end
    if not is_continuation(fourth)
        or (first == 0xF0 and second < 0x90)
        or (first == 0xF4 and second > 0x8F) then
        return nil
    end
    return 4
end

--- Replace every invalid byte. Returns the text and how many there were.
local function repair_utf8(bytes)
    local pieces, bad_count = {}, 0
    local start = 1
    local index = bytes:find("[\128-\255]")
    while index do
        local length = get_sequence_length(bytes, index)
        if not length then
            pieces[#pieces + 1] = bytes:sub(start, index - 1)
            pieces[#pieces + 1] = REPLACEMENT
            bad_count = bad_count + 1
            start = index + 1
        end
        index = bytes:find("[\128-\255]", index + (length or 1))
    end
    if bad_count == 0 then
        return bytes, 0
    end
    pieces[#pieces + 1] = bytes:sub(start)
    return table.concat(pieces), bad_count
end

local function decode_bytes(bytes)
    if bytes:sub(1, 3) == "\239\187\191" then
        return (repair_utf8(bytes:sub(4)))
    end
    if bytes:sub(1, 2) == "\255\254" then
        return decode_utf16(bytes:sub(3), 1, 0)
    end
    if bytes:sub(1, 2) == "\254\255" then
        return decode_utf16(bytes:sub(3), 0, 1)
    end

    local encoding = bytes:sub(1, 200):match(
        "^%s*<%?xml[^>]-encoding%s*=%s*[\"']([^\"']+)"
    )
    encoding = encoding and encoding:lower()
    if encoding and SINGLE_BYTE_ENCODINGS[encoding] then
        return decode_cp1252(bytes)
    end
    if encoding and not UTF8_ENCODINGS[encoding] then
        return nil, "unsupported text encoding: " .. encoding
    end
    local repaired, bad_count = repair_utf8(bytes)
    if bad_count > 0 and not encoding then
        return decode_cp1252(bytes)
    end
    return repaired
end

--- Convert a downloaded document to UTF-8 without control characters.
--- Returns nil, err when its encoding is not supported.
function M.to_utf8(bytes)
    local text, err = decode_bytes(bytes)
    if not text then
        return nil, err
    end
    return (text:gsub("[%z\1-\8\11\12\14-\31]", ""))
end

-- =============================================================================
-- Entities and HTML
-- =============================================================================

local function decode_entity(name)
    local digits = name:match("^#(%d+)$")
    local hex_digits = name:match("^#[xX](%x+)$")
    if not digits and not hex_digits then
        return NAMED_ENTITIES[name]
    end
    local codepoint = digits and tonumber(digits) or tonumber(hex_digits, 16)
    codepoint = map_cp1252(codepoint)
    local is_control = codepoint < 32
        and codepoint ~= 9 and codepoint ~= 10 and codepoint ~= 13
    if is_control or codepoint > MAX_CODEPOINT
        or (codepoint >= 0xD800 and codepoint < 0xE000) then
        return REPLACEMENT
    end
    return encode_utf8(codepoint)
end

--- Decode numeric and common named entities; unknown ones stay as text.
function M.decode_entities(text)
    return (text:gsub("&(#?%w+);", decode_entity))
end

function M.escape_html(text)
    return (text:gsub("[&<>\"]", {
        ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;",
    }))
end

function M.collapse_spaces(text)
    text = text:gsub("\194\160", " "):gsub("%s+", " ")
    return (text:gsub("^ ", ""):gsub(" $", ""))
end

--- Return where the markup starting at `start` ends, and its tag name.
--- Returns nil when it never ends.
local function find_markup_end(html, start)
    if html:sub(start, start + 3) == "<!--" then
        local _, last = html:find("-->", start + 4, true)
        return last
    end
    local name = html:match("^</?(%w+)", start)
    name = name and name:lower()
    local from = start
    local closing_tag = HIDDEN_TAGS[name]
    if closing_tag and html:sub(start + 1, start + 1) ~= "/" then
        from = html:find(closing_tag, start)
    end
    return from and html:find(">", from, true), name
end

--- Return the text of `html` on one line, without markup.
function M.to_plain_text(html)
    local pieces = {}
    local position = 1
    while true do
        local start = html:find("<[/!%a]", position)
        pieces[#pieces + 1] = html:sub(position, (start or 0) - 1)
        if not start then
            break
        end
        local last, name = find_markup_end(html, start)
        if not last then
            break
        end
        if BLOCK_TAGS[name] then
            pieces[#pieces + 1] = " "
        end
        position = last + 1
    end
    return M.collapse_spaces(M.decode_entities(table.concat(pieces)))
end

--- Cut `text` to at most `max_bytes` without splitting a character.
function M.truncate(text, max_bytes)
    if #text <= max_bytes then
        return text
    end
    local last = max_bytes
    while last > 0 and is_continuation(text:byte(last + 1)) do
        last = last - 1
    end
    return text:sub(1, last)
end

-- =============================================================================
-- URLs
-- =============================================================================

--- Report whether `url` is a complete http or https address.
function M.is_web_url(url)
    return url:match("^[hH][tT][tT][pP][sS]?://[^/?#%s][^%s%c]*$") ~= nil
end

local function remove_dot_segments(path)
    local segments = {}
    for segment in path:gmatch("[^/]+") do
        if segment == ".." then
            table.remove(segments)
        elseif segment ~= "." then
            segments[#segments + 1] = segment
        end
    end
    local is_folder = path:match("/%.?%.?$") and #segments > 0
    return "/" .. table.concat(segments, "/") .. (is_folder and "/" or "")
end

--- Return `reference` as a full web address, or nil when it is not one.
--- `base` is the address of the document that contains it.
function M.resolve_url(base, reference)
    reference = reference:match("^%s*(.-)%s*$"):gsub(" ", "%%20")
    if reference == "" then
        return nil
    end
    if reference:match("^%a[%w+.-]*:") then
        return M.is_web_url(reference) and reference or nil
    end
    local scheme, host, path = base:match("^(%a+:)//([^/?#]+)([^?#]*)")
    if not scheme then
        return nil
    end
    if reference:sub(1, 2) == "//" then
        return scheme .. reference
    end
    local origin = scheme .. "//" .. host
    if reference:match("^[?#]") then
        return origin .. path .. reference
    end
    local reference_path, suffix = reference:match("^([^?#]*)(.*)$")
    if reference_path:sub(1, 1) ~= "/" then
        reference_path = (path:match("^.*/") or "/") .. reference_path
    end
    return origin .. remove_dot_segments(reference_path) .. suffix
end

return M
