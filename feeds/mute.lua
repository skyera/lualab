-- =============================================================================
-- feeds - Muted Words
--
-- Decides which articles to hide by the words in their titles.
-- =============================================================================

local MAX_WORDS = 200
local MAX_WORD_BYTES = 100

local M = {}

--- Read one word or phrase per line, without empty and repeated ones.
--- Returns a list, or nil, err.
function M.parse_words(text)
    local words, seen = {}, {}
    for line in text:gmatch("[^\r\n]+") do
        local word = line:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
        if #word > MAX_WORD_BYTES then
            return nil, "Muted words can have at most " .. MAX_WORD_BYTES
                .. " bytes: " .. word:sub(1, 40)
        end
        if word ~= "" and not seen[word:lower()] then
            seen[word:lower()] = true
            words[#words + 1] = word
        end
    end
    if #words > MAX_WORDS then
        return nil, "At most " .. MAX_WORDS .. " words can be muted"
    end
    return words
end

--- Report whether a word would continue between these two characters. Other
--- scripts, such as Chinese, do not separate words, so only ASCII counts.
local function is_inside_word(left, right)
    return left:find("^%w") ~= nil and right:find("^%w") ~= nil
end

local function contains_word(title, word)
    local first, last = title:find(word, 1, true)
    while first do
        if not is_inside_word(title:sub(first - 1, first - 1), word)
            and not is_inside_word(word:sub(-1),
                title:sub(last + 1, last + 1)) then
            return true
        end
        first, last = title:find(word, first + 1, true)
    end
    return false
end

--- Report whether `title` contains one of `words`, ignoring ASCII case.
function M.matches(title, words)
    title = title:lower()
    for _, word in ipairs(words) do
        if contains_word(title, word:lower()) then
            return true
        end
    end
    return false
end

return M
