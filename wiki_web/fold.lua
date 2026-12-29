--------------------------------------------------------------------------------
-- fold.lua
-- Lowercase text for case-insensitive search: ASCII, Latin, Greek and
-- Cyrillic. Every mapping keeps its byte length, so positions found in folded
-- text are valid in the original.
--------------------------------------------------------------------------------

local ffi = require("ffi")

local M = {}

-- First bytes of the two-byte characters U+00C0 to U+053F, which hold every
-- capital below.
local FIRST_LEAD, LAST_LEAD = 195, 212

-- The small letter of each capital in the two-byte range (U+0080 to U+07FF);
-- zero for other characters.
local LOWER = ffi.new("uint16_t[2048]")

local function add_range(first, last, offset)
    for code = first, last do
        LOWER[code] = code + offset
    end
end

-- Blocks where each capital is directly followed by its small letter.
local function add_pairs(first, last)
    for code = first, last, 2 do
        LOWER[code] = code + 1
    end
end

add_range(0x00C0, 0x00D6, 32)
add_range(0x00D8, 0x00DE, 32)
add_pairs(0x0100, 0x012E)
add_pairs(0x0132, 0x0136)
add_pairs(0x0139, 0x0147)
add_pairs(0x014A, 0x0176)
LOWER[0x0178] = 0x00FF
add_pairs(0x0179, 0x017D)
add_pairs(0x01A0, 0x01A4)
LOWER[0x01AF] = 0x01B0
add_pairs(0x01CD, 0x01DB)
add_pairs(0x01DE, 0x01EE)
add_pairs(0x01F8, 0x021E)
LOWER[0x0386] = 0x03AC
add_range(0x0388, 0x038A, 37)
LOWER[0x038C] = 0x03CC
add_range(0x038E, 0x038F, 63)
add_range(0x0391, 0x03A1, 32)
add_range(0x03A3, 0x03AB, 32)
add_range(0x0400, 0x040F, 80)
add_range(0x0410, 0x042F, 32)
add_pairs(0x0460, 0x0480)
add_pairs(0x048A, 0x04BE)
add_pairs(0x04D0, 0x052E)

--- Return `text` in lowercase, with the same byte length. Works on bytes
--- through FFI because search folds whole pages.
function M.lower(text)
    local length = #text
    local bytes = ffi.new("uint8_t[?]", length + 1)
    ffi.copy(bytes, text:lower(), length)
    for index = 0, length - 2 do
        local lead = bytes[index]
        if lead >= FIRST_LEAD and lead <= LAST_LEAD then
            local next_byte = bytes[index + 1]
            if next_byte >= 128 and next_byte < 192 then
                local lower = LOWER[(lead - 192) * 64 + next_byte - 128]
                if lower ~= 0 then
                    bytes[index] = 192 + math.floor(lower / 64)
                    bytes[index + 1] = 128 + lower % 64
                end
            end
        end
    end
    return ffi.string(bytes, length)
end

return M
