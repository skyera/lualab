-- Markdown task extraction with source positions, code exclusion and due dates.
local lines = require('lines')

local M = {}

--------------------------------------------------------------------------------
-- Dates and task lines
--------------------------------------------------------------------------------

local function valid_date(value)
    local year, month, day = value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)$')
    year, month, day = tonumber(year), tonumber(month), tonumber(day)
    if not year or year < 1 or month < 1 or month > 12 then return false end
    local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0) then
        days[2] = 29
    end
    return day >= 1 and day <= days[month]
end

-- Return the first valid `due:YYYY-MM-DD` date in a task label, or "".
local function find_due_date(label)
    for value in (' ' .. label .. ' '):gmatch('%sdue:([^%s]+)') do
        if valid_date(value) then
            return value
        end
    end
    return ''
end

-- Split a task line into the text before its checkbox mark, the mark and the
-- label; returns nil for ordinary list items.
local function split_task(line)
    local prefix, mark, label = line:match(
        '^(%s*[-*+]%s+%[)([ xX])%]%s+(.*)$'
    )
    if prefix then
        return prefix, mark, label
    end
    return line:match('^(%s*%d+[.)]%s+%[)([ xX])%]%s+(.*)$')
end

--- List the tasks in `text`. `position` is the byte offset of the mark.
function M.parse(text)
    local result, offset, number = {}, 1, 0
    for raw, kind in lines.each(text) do
        number = number + 1
        local prefix, mark, label
        if kind == 'item' then
            prefix, mark, label = split_task((raw:gsub('\r$', '')))
        end
        if prefix then
            result[#result + 1] = {
                line = number,
                text = label,
                done = mark ~= ' ',
                due = find_due_date(label),
                position = offset + #prefix,
            }
        end
        offset = offset + #raw + 1
    end
    return result
end

return M
