--------------------------------------------------------------------------------
-- cards.lua
-- Combines a word's rows from several dictionaries into one study card.
--------------------------------------------------------------------------------

local M = {}

-- The most-practised row leads, so combining rows never loses progress.
local function leads(a, b)
    if a.review_count ~= b.review_count then
        return a.review_count > b.review_count
    end
    if a.streak ~= b.streak then
        return a.streak > b.streak
    end
    return a.id < b.id
end

local function group_by_word(rows)
    local groups, by_word = {}, {}
    for _, row in ipairs(rows) do
        local key = row.word:lower()
        if not by_word[key] then
            by_word[key] = {}
            groups[#groups + 1] = by_word[key]
        end
        table.insert(by_word[key], row)
    end
    return groups
end

local function join_notes(rows)
    local notes, seen = {}, {}
    for _, row in ipairs(rows) do
        local note = row.note or ""
        if note ~= "" and not seen[note] then
            seen[note] = true
            notes[#notes + 1] = note
        end
    end
    return table.concat(notes, "\n")
end

local function combine(rows)
    table.sort(rows, leads)
    local card = {}
    for key, value in pairs(rows[1]) do
        card[key] = value
    end
    card.entry = nil
    card.note = join_notes(rows)
    card.lookup_count = 0
    card.sources, card.other_entries = {}, {}
    for _, row in ipairs(rows) do
        card.sources[#card.sources + 1] = row.source
        card.lookup_count = card.lookup_count + row.lookup_count
        card.first_seen = math.min(card.first_seen, row.first_seen)
        card.last_seen = math.max(card.last_seen, row.last_seen)
        if row.entry and not card.entry then
            card.entry, card.entry_source = row.entry, row.source
        elseif row.entry then
            table.insert(card.other_entries, {
                source = row.source,
                entry = row.entry,
            })
        end
    end
    return card
end

--- Return one card per word from journal `rows`. The ID, schedule and review
--- count come from the most-reviewed row; lookups, notes and definitions from
--- all of them.
function M.combine_sources(rows)
    local cards = {}
    for _, group in ipairs(group_by_word(rows)) do
        cards[#cards + 1] = combine(group)
    end
    return cards
end

return M
