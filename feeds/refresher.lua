-- =============================================================================
-- feeds - Refresh Queue
--
-- Downloads feeds a few at a time and stores what they contain. A slow or
-- broken site delays only its own feed.
-- =============================================================================

local MAX_DOWNLOADS = 8

local Refresher = {}
Refresher.__index = Refresher

local M = {}

--- Create a queue. `parts` has store, parser, log, now() and
--- fetch(url, validators, callback).
function M.new(parts)
    return setmetatable({
        store = parts.store,
        parser = parts.parser,
        log = parts.log,
        now = parts.now,
        fetch = parts.fetch,
        queue = {},
        busy_ids = {}, -- feeds that are queued or downloading
        busy_count = 0,
        download_count = 0,
    }, Refresher)
end

function Refresher:is_busy(id)
    return self.busy_ids[id] == true
end

--- Store the outcome of one download. Returns nil, or what went wrong.
function Refresher:save(id, response, fetch_err)
    if not response then
        self.store:mark_checked(id, self.now(), fetch_err)
        return fetch_err
    end
    if response.is_not_modified then
        self.store:mark_checked(id, self.now())
        return nil
    end
    local feed, parse_err = self.parser.parse(response.body, response.url)
    if not feed then
        self.store:mark_checked(id, self.now(), parse_err)
        return parse_err
    end
    self.store:save_feed(id, feed, response, self.now())
end

function Refresher:finish(id, url, response, fetch_err)
    -- One failing feed must not stop the server or the rest of the queue.
    local ok, problem = pcall(self.save, self, id, response, fetch_err)
    if not ok then
        self.log:error("save feed " .. url .. ": " .. tostring(problem))
    elseif problem then
        self.log:warn("refresh " .. url .. ": " .. problem)
    else
        self.log:debug("event=refreshed url=" .. url)
    end
    self.download_count = self.download_count - 1
    self:release(id)
    self:start_downloads()
end

function Refresher:release(id)
    self.busy_ids[id] = nil
    self.busy_count = self.busy_count - 1
end

function Refresher:start_downloads()
    while self.download_count < MAX_DOWNLOADS and #self.queue > 0 do
        local id = table.remove(self.queue, 1)
        local feed = self.store:find_feed(id)
        if feed then
            self.download_count = self.download_count + 1
            self.fetch(feed.url, feed, function(response, err)
                self:finish(id, feed.url, response, err)
            end)
        else
            self:release(id)
        end
    end
end

--- Refresh the feeds with these ids, except those already on their way.
function Refresher:request(ids)
    for _, id in ipairs(ids) do
        if not self.busy_ids[id] then
            self.busy_ids[id] = true
            self.busy_count = self.busy_count + 1
            self.queue[#self.queue + 1] = id
        end
    end
    self:start_downloads()
end

return M
