-- =============================================================================
-- feeds - Date Parser
--
-- Reads the date formats found in feeds: RFC 822 ("Tue, 05 Mar 2024 10:00:00
-- +0100") and ISO 8601 ("2024-03-05T10:00:00+01:00").
-- =============================================================================

local SECONDS_PER_DAY = 86400
local DAYS_TO_UNIX_EPOCH = 719468 -- from 0000-03-01
local TWO_DIGIT_YEAR_PIVOT = 70 -- "69" is 2069 and "70" is 1970

local MONTHS = {
    jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
    jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12,
}

-- Hours east of UTC for the zone names that RFC 822 defines.
local ZONE_HOURS = {
    est = -5, edt = -4, cst = -6, cdt = -5,
    mst = -7, mdt = -6, pst = -8, pdt = -7,
}

local M = {}

local function count_days(year, month, day)
    -- Years start in March here, so that a leap day comes last.
    if month <= 2 then
        year = year - 1
    end
    local shifted_month = (month + 9) % 12
    local day_of_year = math.floor((153 * shifted_month + 2) / 5) + day - 1
    return year * 365 + math.floor(year / 4) - math.floor(year / 100)
        + math.floor(year / 400) + day_of_year - DAYS_TO_UNIX_EPOCH
end

--- Return the offset of `zone` in seconds; an unknown name counts as UTC.
local function parse_zone(zone)
    local sign, hours, minutes = zone:match("^([+-])(%d%d):?(%d%d)")
    if not sign then
        return (ZONE_HOURS[zone:lower()] or 0) * 3600
    end
    local offset = tonumber(hours) * 3600 + tonumber(minutes) * 60
    return sign == "-" and -offset or offset
end

local function is_valid(date)
    return date.month and date.month >= 1 and date.month <= 12
        and date.day >= 1 and date.day <= 31
        and date.hour <= 23 and date.minute <= 59 and date.second <= 60
end

local function to_unix_time(date)
    if not is_valid(date) then
        return nil
    end
    return count_days(date.year, date.month, date.day) * SECONDS_PER_DAY
        + date.hour * 3600 + date.minute * 60 + date.second
        - parse_zone(date.zone)
end

local function parse_iso(text)
    local year, month, day, rest =
        text:match("^%s*(%d%d%d%d)-(%d%d)-(%d%d)(.*)$")
    if not year then
        return nil
    end
    local hour, minute, second, zone =
        rest:match("^[Tt ]%s*(%d%d):(%d%d):?(%d*)[.,]?%d*%s*(%S*)")
    return to_unix_time({
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = tonumber(hour) or 0,
        minute = tonumber(minute) or 0,
        second = tonumber(second) or 0,
        zone = zone or "",
    })
end

local function expand_year(text)
    local year = tonumber(text)
    if #text > 2 then
        return year
    end
    return year + (year < TWO_DIGIT_YEAR_PIVOT and 2000 or 1900)
end

local function parse_rfc822(text)
    local day, month, year, rest =
        text:match("(%d%d?)[%s-]+(%a%a%a)%a*[%s-]+(%d%d%d?%d?)(.*)$")
    if not day then
        return nil
    end
    local hour, minute, second, zone =
        rest:match("^%s+(%d%d?):(%d%d):?(%d*)%s*(%S*)")
    return to_unix_time({
        year = expand_year(year),
        month = MONTHS[month:lower()],
        day = tonumber(day),
        hour = tonumber(hour) or 0,
        minute = tonumber(minute) or 0,
        second = tonumber(second) or 0,
        zone = zone or "",
    })
end

--- Return `text` as a Unix time, or nil when it is not a known date format.
function M.parse(text)
    return parse_iso(text) or parse_rfc822(text)
end

return M
