--------------------------------------------------------------------------------
-- fold.lua
-- Lowercase text for case-insensitive search: ASCII, Latin, Greek and
-- Cyrillic. Every mapping keeps its byte length, so positions found in folded
-- text are valid in the original.
--------------------------------------------------------------------------------

local M = {}

-- Encode a code point in the two-byte UTF-8 range (U+0080 to U+07FF).
local function encode(code)
    return string.char(192 + math.floor(code / 64), 128 + code % 64)
end

local LOWER = {}

local function add_range(first, last, offset)
    for code = first, last do
        LOWER[encode(code)] = encode(code + offset)
    end
end

-- Blocks where each capital is directly followed by its small letter.
local function add_pairs(first, last)
    for code = first, last, 2 do
        LOWER[encode(code)] = encode(code + 1)
    end
end

add_range(0x00C0, 0x00D6, 32)
add_range(0x00D8, 0x00DE, 32)
add_pairs(0x0100, 0x012E)
add_pairs(0x0132, 0x0136)
add_pairs(0x0139, 0x0147)
add_pairs(0x014A, 0x0176)
LOWER[encode(0x0178)] = encode(0x00FF)
add_pairs(0x0179, 0x017D)
add_pairs(0x01A0, 0x01A4)
LOWER[encode(0x01AF)] = encode(0x01B0)
add_pairs(0x01CD, 0x01DB)
add_pairs(0x01DE, 0x01EE)
add_pairs(0x01F8, 0x021E)
LOWER[encode(0x0386)] = encode(0x03AC)
add_range(0x0388, 0x038A, 37)
LOWER[encode(0x038C)] = encode(0x03CC)
add_range(0x038E, 0x038F, 63)
add_range(0x0391, 0x03A1, 32)
add_range(0x03A3, 0x03AB, 32)
add_range(0x0400, 0x040F, 80)
add_range(0x0410, 0x042F, 32)
add_pairs(0x0460, 0x0480)
add_pairs(0x048A, 0x04BE)
add_pairs(0x04D0, 0x052E)

--- Return `text` in lowercase, with the same byte length.
function M.lower(text)
    return (text:lower():gsub("[\195-\212][\128-\191]", LOWER))
end

return M
