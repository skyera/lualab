-- Search query parser, tag/path filtering and contextual snippet extraction.
local fold = require('fold')
local M = {}

--------------------------------------------------------------------------------
-- Query parsing and normalization
--------------------------------------------------------------------------------

local function clean_path(p)
    return (p:gsub(':', '/'):gsub('^/+', ''):gsub('/+$', ''))
end

-- Add one `prefix:value` filter. Returns false when the prefix is unknown.
local function add_filter(query, prefix, value)
    prefix = prefix:lower()
    if prefix == 'tag' then
        query.tags[#query.tags + 1] = (fold.lower(value):gsub('^#', ''))
    elseif prefix == 'path' then
        query.paths[#query.paths + 1] = clean_path(value)
    else
        return false
    end
    return true
end

-- Read a quoted value whose opening quote is at `start`. Returns the value
-- and the position after it; an unclosed quote runs to the end.
local function read_quoted(text, start)
    local ending = text:find(text:sub(start, start), start + 1, true)
    if ending then
        return text:sub(start + 1, ending - 1), ending + 1
    end
    return text:sub(start + 1), #text + 1
end

local function add_term(query, term)
    if term ~= '' then
        query.terms[#query.terms + 1] = term
    end
end

-- Parse the word or quoted phrase at `start`; returns the next position.
local function parse_part(query, text, start)
    local prefix = text:match('^(%w+):["\']', start)
    if prefix then
        local value, next_start = read_quoted(text, start + #prefix + 1)
        if not add_filter(query, prefix, value) then
            add_term(query, text:sub(start, next_start - 1))
        end
        return next_start
    end
    if text:find('^["\']', start) then
        local value, next_start = read_quoted(text, start)
        add_term(query, value)
        return next_start
    end
    local word = text:match('^%S+', start)
    local tag = word:match('^#([%w_\128-\255][%w_%-\128-\255]*)$')
    local name, value = word:match('^(%w+):(.+)$')
    if tag then
        add_filter(query, 'tag', tag)
    elseif not name or not add_filter(query, name, value) then
        add_term(query, word)
    end
    return start + #word
end

--- Split a query into `terms`, `tags` and `paths`. Unknown prefixes, such as
--- `error:"text"`, stay part of the term.
function M.parse(text)
    local query = { tags = {}, paths = {}, terms = {} }
    text = text or ''
    local start = text:find('%S')
    while start do
        start = text:find('%S', parse_part(query, text, start))
    end
    return query
end

--------------------------------------------------------------------------------
-- Tag and path matching
--------------------------------------------------------------------------------

function M.matches_tags(page_tags, query_tags)
    if not query_tags or #query_tags == 0 then return true end
    if not page_tags or #page_tags == 0 then return false end
    local set = {}
    for _, t in ipairs(page_tags) do
        set[fold.lower(t)] = true
    end
    for _, q in ipairs(query_tags) do
        if not set[fold.lower(q)] then
            return false
        end
    end
    return true
end

-- Return whether a page is at or below the folder `path`.
local function is_in_path(id, path)
    return id == path or id:sub(1, #path + 1) == path .. '/'
end

--- Return whether a page row contains every term and is in every path.
--- SQLite's LIKE only ignores ASCII case, so this repeats the full check.
function M.matches_text(row, query)
    local id, content = fold.lower(row.id), fold.lower(row.content)
    for _, path in ipairs(query.paths) do
        if not is_in_path(id, fold.lower(path)) then
            return false
        end
    end
    for _, term in ipairs(query.terms) do
        local lower = fold.lower(term)
        if not id:find(lower, 1, true)
            and not content:find(lower, 1, true) then
            return false
        end
    end
    return true
end

--------------------------------------------------------------------------------
-- Contextual snippet extraction
--------------------------------------------------------------------------------

function M.snippet(content, terms)
    if not content or content == '' then return '' end
    local lower_content = fold.lower(content)
    local best_pos, best_len
    if terms and #terms > 0 then
        for _, term in ipairs(terms) do
            if #term > 0 then
                local pos = lower_content:find(fold.lower(term), 1, true)
                if pos and (not best_pos or pos < best_pos) then
                    best_pos = pos
                    best_len = #term
                end
            end
        end
    end
    if best_pos then
        local s = math.max(1, best_pos - 45)
        local e = math.min(#content, best_pos + best_len + 65)
        if s > 1 then
            local space = content:find('%s', s)
            if space and space < best_pos then s = space + 1 end
        end
        if e < #content then
            local rev_space = content:sub(1, e):match('.*()%s')
            if rev_space and rev_space > best_pos + best_len then
                e = rev_space - 1
            end
        end
        while s > 1 and content:byte(s) >= 128 and content:byte(s) < 192 do
            s = s - 1
        end
        while e < #content
            and content:byte(e + 1) >= 128
            and content:byte(e + 1) < 192 do
            e = e + 1
        end
        local piece = content:sub(s, e):gsub('[\r\n]+', ' '):gsub('%s+', ' ')
            :gsub('^%s+', ''):gsub('%s+$', '')
        if s > 1 then piece = '… ' .. piece end
        if e < #content then piece = piece .. ' …' end
        return piece
    else
        local e = math.min(#content, 140)
        while e < #content
            and content:byte(e + 1) >= 128
            and content:byte(e + 1) < 192 do
            e = e + 1
        end
        local piece = content:sub(1, e):gsub('[\r\n]+', ' '):gsub('%s+', ' ')
            :gsub('^%s+', ''):gsub('%s+$', '')
        if #content > e then piece = piece .. ' …' end
        return piece
    end
end

return M
