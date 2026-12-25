-- =============================================================================
-- gitglance - Git Output Parser
--
-- Pure functions that turn `git status --porcelain=v2 --branch --show-stash`
-- and `git log` output into tables. No I/O, so plain LuaJIT can test it.
-- =============================================================================

local M = {}

-- =============================================================================
-- Header Lines
-- =============================================================================

--- Header name to a function that stores its value in `result`.
local HEADER_READERS = {
    ["branch.oid"] = function(result, value)
        result.unborn = value == "(initial)"
        if not result.unborn then
            result.oid = value
        end
    end,
    ["branch.head"] = function(result, value)
        result.detached = value == "(detached)"
        if not result.detached then
            result.branch = value
        end
    end,
    ["branch.upstream"] = function(result, value)
        result.upstream = value
    end,
    ["branch.ab"] = function(result, value)
        local ahead, behind = value:match("^%+(%d+) %-(%d+)$")
        result.ahead = tonumber(ahead)
        result.behind = tonumber(behind)
    end,
    ["stash"] = function(result, value)
        result.stashes = tonumber(value) or 0
    end,
}

local function read_header(result, line)
    local name, value = line:match("^# (%S+) (.*)$")
    local read_value = HEADER_READERS[name]
    if read_value then
        read_value(result, value)
    end
end

-- =============================================================================
-- Entry Lines
-- =============================================================================

--- Count a "1" (changed) or "2" (renamed) entry. Its XY field holds the
--- index state, then the work tree state; "." means unchanged.
local function count_tracked_change(result, line)
    local index_state, tree_state = line:match("^[12] (.)(.)")
    if index_state ~= "." then
        result.staged = result.staged + 1
    end
    if tree_state ~= "." then
        result.modified = result.modified + 1
    end
end

local LINE_READERS = {
    ["#"] = read_header,
    ["1"] = count_tracked_change,
    ["2"] = count_tracked_change,
    ["u"] = function(result)
        result.conflicts = result.conflicts + 1
    end,
    ["?"] = function(result)
        result.untracked = result.untracked + 1
    end,
}

-- =============================================================================
-- Public API
-- =============================================================================

--- Parse porcelain v2 status text into a status table.
--- `ahead` and `behind` are nil when there is no upstream to compare with.
--- Returns nil, err when the text has no branch header.
function M.parse(text)
    local result = {
        detached = false,
        unborn = false,
        staged = 0,
        modified = 0,
        untracked = 0,
        conflicts = 0,
        stashes = 0,
    }
    for line in text:gmatch("[^\r\n]+") do
        local read_line = LINE_READERS[line:sub(1, 1)]
        if read_line then
            read_line(result, line)
        end
    end
    if not result.branch and not result.detached then
        return nil, "parse git status: no branch header in output"
    end
    -- Git omits branch.ab when the upstream ref no longer exists, but also
    -- when there is no local commit to compare.
    result.upstream_gone = result.upstream ~= nil
        and result.ahead == nil
        and not result.unborn
    return result
end

--- Parse "<unix time> <subject>" into { time, subject }, or nil, err.
function M.parse_commit(text)
    local time, subject = text:match("^(%d+) ([^\r\n]*)")
    if not time then
        return nil, "parse git log: unexpected output: " .. text
    end
    return { time = tonumber(time), subject = subject }
end

--- Report whether the work tree or index has any change.
function M.is_dirty(status)
    return status.staged > 0
        or status.modified > 0
        or status.untracked > 0
        or status.conflicts > 0
end

--- Report whether a repo is dirty or out of step with its upstream.
function M.needs_attention(status)
    return M.is_dirty(status)
        or (status.ahead or 0) > 0
        or (status.behind or 0) > 0
end

return M
