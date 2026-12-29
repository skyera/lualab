--------------------------------------------------------------------------------
-- statistics.lua
-- Learning metrics using timestamped reviews and legacy review count totals.
-- Days follow the local calendar of the computer running the server.
--------------------------------------------------------------------------------

local M = {}

local HISTORY_DAYS = 30
local FORECAST_DAYS = 7
local MAX_DIFFICULT = 10
local DATE_FORMAT = '%Y-%m-%d'

--------------------------------------------------------------------------------
-- Local Calendar
--------------------------------------------------------------------------------

-- Return the time at `hour` on the day `offset` days from `stamp`. os.time
-- normalizes the day, which stays correct when a clock change makes a day
-- longer or shorter than 24 hours.
local function local_time(stamp, offset, hour)
    local today = os.date('*t', stamp)
    return os.time({
        year = today.year,
        month = today.month,
        day = today.day + offset,
        hour = hour,
    })
end

local function local_date(stamp, offset)
    return os.date(DATE_FORMAT, local_time(stamp, offset, 12))
end

--------------------------------------------------------------------------------
-- Review History
--------------------------------------------------------------------------------

local function add_activity(activity, db, table_name, stamp)
    local rows, err = db:query([[SELECT
        date(rated_at,'unixepoch','localtime') AS day, count(*) AS total,
        sum(CASE WHEN grade>0 THEN 1 ELSE 0 END) AS recalled
        FROM ]] .. table_name .. ' WHERE rated_at<=? GROUP BY day', { stamp })
    assert(rows, err)
    for _, row in ipairs(rows) do
        if row.day then
            local bucket = activity[row.day] or { total = 0, recalled = 0 }
            bucket.total = bucket.total + row.total
            bucket.recalled = bucket.recalled + row.recalled
            activity[row.day] = bucket
        end
    end
end

local function add_difficult(difficult, db, table_name, stamp)
    local rows, err = db:query([[SELECT lower(w.word) AS word,
        count(*) AS total, sum(CASE WHEN r.grade=0 THEN 1 ELSE 0 END) AS again
        FROM ]] .. table_name .. [[ r JOIN words w ON w.id=r.word_id
        WHERE r.rated_at>=? AND r.rated_at<=? GROUP BY lower(w.word)]],
        { local_time(stamp, 1 - HISTORY_DAYS, 0), stamp })
    assert(rows, err)
    for _, row in ipairs(rows) do
        local item = difficult[row.word]
            or { word = row.word, total = 0, again = 0 }
        item.total = item.total + row.total
        item.again = item.again + row.again
        difficult[row.word] = item
    end
end

local function daily_history(activity, stamp)
    local days, total, recalled = {}, 0, 0
    for offset = 1 - HISTORY_DAYS, 0 do
        local date = local_date(stamp, offset)
        local bucket = activity[date] or { total = 0, recalled = 0 }
        days[#days + 1] = {
            date = date,
            total = bucket.total,
            recalled = bucket.recalled,
        }
        total = total + bucket.total
        recalled = recalled + bucket.recalled
    end
    return days, total, recalled
end

-- Count consecutive review days up to today, or yesterday before the first
-- review of today.
local function review_streak(activity, stamp)
    local offset = activity[local_date(stamp, 0)] and 0 or -1
    local streak = 0
    while activity[local_date(stamp, offset)] do
        streak = streak + 1
        offset = offset - 1
    end
    return streak
end

local function hardest_words(difficult)
    local hardest = {}
    for _, row in pairs(difficult) do
        if row.again > 0 then
            hardest[#hardest + 1] = row
        end
    end
    table.sort(hardest, function(a, b)
        if a.again ~= b.again then
            return a.again > b.again
        end
        return a.word < b.word
    end)
    while #hardest > MAX_DIFFICULT do
        table.remove(hardest)
    end
    return hardest
end

local function lifetime_reviews(store)
    local total = store.web:query(
        'SELECT COALESCE(sum(review_count),0) AS total FROM words'
    )[1].total
    if store.shared then
        local rows, err = store.shared:query(
            'SELECT count(*) AS total FROM reviews'
        )
        assert(rows, err)
        total = total + rows[1].total
    end
    return total
end

--------------------------------------------------------------------------------
-- Current Words
--------------------------------------------------------------------------------

local function mastery_level(row)
    local reviews = row.review_count or 0
    local is_tui = row.collection == 'tui'
    local span = is_tui and (row.interval_days or 0) or (row.streak or 0)
    if reviews == 0 then
        return 'new'
    elseif (is_tui and span >= 14)
        or (not is_tui and (span >= 4 or reviews >= 5)) then
        return 'mastered'
    elseif (is_tui and span >= 3)
        or (not is_tui and (span >= 2 or reviews >= 2)) then
        return 'reviewing'
    end
    return 'learning'
end

local function count_mastery(words)
    local mastery = { new = 0, learning = 0, reviewing = 0, mastered = 0 }
    for _, row in ipairs(words) do
        local level = mastery_level(row)
        mastery[level] = mastery[level] + 1
    end
    return mastery
end

local function count_due(words, stamp)
    local due = 0
    for _, row in ipairs(words) do
        if row.due_at <= stamp then
            due = due + 1
        end
    end
    return due
end

-- Count cards by due day; overdue cards count as due today.
local function forecast_reviews(words, stamp)
    local forecast, by_date = {}, {}
    for offset = 0, FORECAST_DAYS - 1 do
        local item = { date = local_date(stamp, offset), due = 0 }
        forecast[#forecast + 1] = item
        by_date[item.date] = item
    end
    for _, row in ipairs(words) do
        local date = os.date(DATE_FORMAT, math.max(row.due_at, stamp))
        local item = by_date[date]
        if item then
            item.due = item.due + 1
        end
    end
    return forecast
end

--- Return review history, mastery and the due forecast as of `stamp`.
function M.get(store, stamp)
    stamp = stamp or os.time()
    local activity, difficult = {}, {}
    add_activity(activity, store.web, 'review_log', stamp)
    add_difficult(difficult, store.web, 'review_log', stamp)
    if store.shared then
        add_activity(activity, store.shared, 'reviews', stamp)
        add_difficult(difficult, store.shared, 'reviews', stamp)
    end
    local days, total, recalled = daily_history(activity, stamp)
    local words = store:words()
    return {
        date = local_date(stamp, 0),
        saved_words = #words,
        due_cards = count_due(words, stamp),
        today_reviews = days[#days].total,
        streak = review_streak(activity, stamp),
        lifetime_reviews = lifetime_reviews(store),
        period_reviews = total,
        recalled = recalled,
        recall_rate = total > 0 and recalled / total * 100 or nil,
        mastery = count_mastery(words),
        forecast = forecast_reviews(words, stamp),
        days = days,
        difficult = hardest_words(difficult),
    }
end

return M
