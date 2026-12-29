--------------------------------------------------------------------------------
-- links.lua
-- Wiki link parsing: absolute namespaces and explicit ./ or ../ relative links.
--------------------------------------------------------------------------------

local ffi = require('ffi')
local lines = require('lines')

local M = {}
local IS_WINDOWS = package.config:sub(1, 1) == '\\'

--------------------------------------------------------------------------------
-- UTF-8 & Page ID Validation
--------------------------------------------------------------------------------
-- Return the sequence length for a lead byte and the range allowed for the
-- second byte, or nil when the byte cannot start a character. The narrower
-- ranges exclude overlong forms, surrogates and values above U+10FFFF.
local function describe_lead_byte(lead)
    if lead >= 0xC2 and lead <= 0xDF then
        return 2, 0x80, 0xBF
    elseif lead == 0xE0 then
        return 3, 0xA0, 0xBF
    elseif lead == 0xED then
        return 3, 0x80, 0x9F
    elseif lead >= 0xE1 and lead <= 0xEF then
        return 3, 0x80, 0xBF
    elseif lead == 0xF0 then
        return 4, 0x90, 0xBF
    elseif lead >= 0xF1 and lead <= 0xF3 then
        return 4, 0x80, 0xBF
    elseif lead == 0xF4 then
        return 4, 0x80, 0x8F
    end
    return nil
end

--- Return whether `text` is a string of well-formed UTF-8. Reads bytes
--- through FFI because every page load and save validates the whole text.
function M.valid_utf8(text)
    if type(text) ~= 'string' then
        return false
    end
    local bytes, size, index = ffi.cast('const uint8_t *', text), #text, 0
    while index < size do
        local lead = bytes[index]
        if lead < 0x80 then
            index = index + 1
        else
            local length, low, high = describe_lead_byte(lead)
            if not length or index + length > size
                or bytes[index + 1] < low or bytes[index + 1] > high then
                return false
            end
            for offset = 2, length - 1 do
                if bytes[index + offset] < 0x80
                    or bytes[index + offset] > 0xBF then
                    return false
                end
            end
            index = index + length
        end
    end
    return true
end

--- Return whether every part of `path` is a valid file name on Windows.
function M.is_portable(path)
    if path:find('[<>:"|?*\\]') then
        return false
    end
    for part in path:gmatch('[^/]+') do
        local stem = part:match('^([^.]*)'):upper()
        if part:match('[ .]$')
            or stem == 'CON' or stem == 'PRN' or stem == 'AUX' or stem == 'NUL'
            or stem:match('^COM[1-9]$') or stem:match('^LPT[1-9]$') then
            return false
        end
    end
    return true
end

function M.page_id(value)
    if not M.valid_utf8(value)
        or #value > 240
        or value == ''
        or value:find('[%z\1-\31\127\\:#%[%]|]')
        or value:sub(1, 1) == '/'
            or value:sub(-1) == '/'
            or value:find('//', 1, true) then
        return nil
    end
    local count = 0
    for part in value:gmatch('[^/]+') do
        count = count + 1
        if part:sub(1, 1) == '.' or part:match('^%s') or part:match('%s$')
            or part:match('%.attachments$') then
            return nil
        end
    end
    if IS_WINDOWS and not M.is_portable(value) then
        return nil
    end
    return count <= 16 and value or nil
end

--------------------------------------------------------------------------------
-- Path & Namespace Resolution
--------------------------------------------------------------------------------
function M.resolve(source, target)
    local name, anchor = target:match('^([^#]*)#?(.*)$')
    name = name:gsub(':', '/'):gsub('^/', '')
    if name == '' and anchor ~= '' then return source, anchor end
    if name:sub(1, 2) == './' or name:sub(1, 3) == '../' then
        name = (source:match('^(.*)/') or '') .. '/' .. name
        local parts = {}
        for part in name:gmatch('[^/]+') do
            if part == '..' then
                if #parts == 0 then return nil end
                table.remove(parts)
            elseif part ~= '.' then
                parts[#parts + 1] = part
            end
        end
        name = table.concat(parts, '/')
    end
    return M.page_id(name), anchor
end

--------------------------------------------------------------------------------
-- Prose Transformation (Code Fences & Inline Backticks Protection)
--------------------------------------------------------------------------------
-- Apply `transform` to the parts of a line outside inline code spans.
local function transform_line(line, transform)
    local pieces, start = {}, 1
    while true do
        local first, last, ticks = line:find('(`+)', start)
        if not first then
            pieces[#pieces + 1] = transform(line:sub(start))
            break
        end
        pieces[#pieces + 1] = transform(line:sub(start, first - 1))
        local ending = line:find(ticks, last + 1, true)
        if not ending then
            pieces[#pieces + 1] = transform(line:sub(first))
            break
        end
        pieces[#pieces + 1] = line:sub(first, ending + #ticks - 1)
        start = ending + #ticks
    end
    return table.concat(pieces)
end

--- Return `text` with `transform` applied to everything outside code.
function M.prose(text, transform)
    local result = {}
    for line, kind in lines.each(text) do
        if kind == 'code' then
            result[#result + 1] = line
        else
            result[#result + 1] = transform_line(line, transform)
        end
    end
    return table.concat(result, '\n')
end

--------------------------------------------------------------------------------
-- Target Discovery & Link Rewriting
--------------------------------------------------------------------------------
-- Replace each wiki link's inner text with `transform(inner)`, which returns
-- nil to keep it. A link escaped as \[[...]] is plain text.
local function map_wiki_links(piece, transform)
    return (piece:gsub('(\\?)%[%[([^%[%]]+)%]%]', function(escape, inner)
        local result = escape == '' and transform(inner)
        return result and '[[' .. result .. ']]' or nil
    end))
end

-- Replace the address of each Markdown link to a page file, such as
-- [text](../Notes.md#part), with `transform(address)`; nil keeps it.
local function map_file_links(piece, transform)
    return (piece:gsub('(%[[^%[%]]*%]%()([^%s()]+)(%))',
        function(first, address, last)
            local file = address:match('^[^#]*')
            local is_page = file:match('%.md$') and not file:find(':', 1, true)
            local result = is_page and transform(address)
            return result and first .. result .. last or nil
        end))
end

-- Resolve a page file address, returning the page id and "#anchor" or "".
local function resolve_file(source, address)
    local file, anchor = address:match('^([^#]*)%.md(.*)$')
    file = file:gsub('%%(%x%x)', function(hex)
        return string.char(tonumber(hex, 16))
    end)
    if file:sub(1, 1) ~= '/' then
        file = './' .. file
    end
    if file:find(':', 1, true) then
        return nil
    end
    return M.resolve(source, file), anchor
end

local function split_path(path)
    local parts = {}
    for part in path:gmatch('[^/]+') do
        parts[#parts + 1] = part
    end
    return parts
end

-- Return the relative file address of page `target` from page `source`.
local function build_file_address(source, target)
    local from, to = split_path(source), split_path(target)
    local common = 0
    while common < #from - 1 and common < #to - 1
        and from[common + 1] == to[common + 1] do
        common = common + 1
    end
    local parts = {}
    for _ = common + 1, #from - 1 do
        parts[#parts + 1] = '..'
    end
    for index = common + 1, #to do
        parts[#parts + 1] = to[index]:gsub('[ %%()?]', function(char)
            return string.format('%%%02X', char:byte())
        end)
    end
    return table.concat(parts, '/') .. '.md'
end

--- Return the set of page ids that `text` on page `source` links to.
function M.targets(source, text)
    local found = {}
    M.prose(text, function(piece)
        map_wiki_links(piece, function(inner)
            local target = M.resolve(source, inner:match('^([^|]+)') or inner)
            if target then
                found[target] = true
            end
        end)
        map_file_links(piece, function(address)
            local target = resolve_file(source, address)
            if target then
                found[target] = true
            end
        end)
        return piece
    end)
    return found
end

-- Return a wiki link's new inner text, or nil when it stays the same.
local function relocate_wiki_link(inner, source, mapping)
    local address, label = inner:match('^([^|]+)(|.*)$')
    address = address or inner
    local target, anchor = M.resolve(source, address)
    if not target or (not mapping[source] and not mapping[target]) then
        return nil
    end
    target = mapping[target] or target
    return target:gsub('/', ':') .. (anchor ~= '' and '#' .. anchor or '')
        .. (label or '')
end

-- Return a page file link's new address, or nil when it stays the same.
local function relocate_file_link(address, source, mapping)
    local target, anchor = resolve_file(source, address)
    if not target or (not mapping[source] and not mapping[target]) then
        return nil
    end
    return build_file_address(
        mapping[source] or source, mapping[target] or target
    ) .. anchor
end

--- Rewrite the links in `text` for pages that move. `mapping` gives each old
--- page id its new id. Links resolve against the original `source`, and every
--- destination is applied in one pass.
function M.relocate(text, source, mapping)
    return M.prose(text, function(piece)
        piece = map_wiki_links(piece, function(inner)
            return relocate_wiki_link(inner, source, mapping)
        end)
        return map_file_links(piece, function(address)
            return relocate_file_link(address, source, mapping)
        end)
    end)
end

--- Rewrite the links in `text` after page `old` is renamed to `new`.
function M.rename(text, source, old, new)
    return M.relocate(text, source, { [old] = new })
end

return M
