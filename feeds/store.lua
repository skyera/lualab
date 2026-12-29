-- =============================================================================
-- feeds - Article Store
--
-- Keeps subscriptions and articles in SQLite. Database failures are raised
-- as errors; callers catch them for each request or refresh.
-- =============================================================================

local PAGE_SIZE = 50
local MAX_SEARCH_TERMS = 8
local SNIPPET_CHARACTERS = 200

local SCHEMA = [[
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS feeds (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    url TEXT NOT NULL UNIQUE,
    title TEXT NOT NULL,
    site TEXT,
    etag TEXT,
    last_modified TEXT,
    checked_at INTEGER,
    error TEXT
);
CREATE TABLE IF NOT EXISTS articles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    feed_id INTEGER NOT NULL,
    guid TEXT NOT NULL,
    title TEXT NOT NULL,
    link TEXT,
    author TEXT,
    html TEXT NOT NULL,
    text TEXT NOT NULL,
    published INTEGER NOT NULL,
    is_read INTEGER NOT NULL DEFAULT 0,
    is_starred INTEGER NOT NULL DEFAULT 0,
    UNIQUE (feed_id, guid)
);
CREATE INDEX IF NOT EXISTS articles_by_date ON articles (published, id);
]]

-- An article keeps its read and starred marks when the feed changes it.
local SAVE_ARTICLE = [[
INSERT INTO articles
    (feed_id, guid, title, link, author, html, text, published)
VALUES (?, ?, ?, ?, ?, ?, ?, COALESCE(?, ?))
ON CONFLICT (feed_id, guid) DO UPDATE SET
    title = excluded.title,
    link = excluded.link,
    author = excluded.author,
    html = excluded.html,
    text = excluded.text,
    published = COALESCE(?, articles.published)
]]

local VIEW_CONDITIONS = {
    all = "1 = 1",
    unread = "a.is_read = 0",
    starred = "a.is_starred = 1",
}

local Store = {}
Store.__index = Store

local M = {}

--- Open or create the database at `path`. `DB` is dictionary_web/db.lua.
function M.open(DB, path)
    return setmetatable({ db = DB.open(path, SCHEMA) }, Store)
end

function Store:close()
    self.db:close()
end

--- Run `work` so that all of its changes are saved, or none.
function Store:in_transaction(work)
    self.db:query("BEGIN IMMEDIATE")
    local ok, err = pcall(work)
    self.db:query(ok and "COMMIT" or "ROLLBACK")
    if not ok then
        error(err, 0)
    end
end

-- =============================================================================
-- Subscriptions
-- =============================================================================

--- Return the subscriptions by name, each with its number of unread articles.
function Store:list_feeds()
    return self.db:query([[
        SELECT f.id, f.url, f.title, f.site, f.checked_at, f.error,
            (SELECT COUNT(*) FROM articles a
                WHERE a.feed_id = f.id AND a.is_read = 0) AS unread
        FROM feeds f ORDER BY f.title COLLATE NOCASE, f.id
    ]])
end

function Store:find_feed(id)
    return self.db:query("SELECT * FROM feeds WHERE id = ?", { id })[1]
end

function Store:find_feed_by_url(url)
    return self.db:query("SELECT * FROM feeds WHERE url = ?", { url })[1]
end

--- Return the ids of feeds last checked at or before `time`, or never.
function Store:find_feeds_checked_before(time)
    local rows = self.db:query(
        "SELECT id FROM feeds WHERE checked_at IS NULL OR checked_at <= ? "
            .. "ORDER BY checked_at",
        { time }
    )
    local ids = {}
    for index, row in ipairs(rows) do
        ids[index] = row.id
    end
    return ids
end

function Store:save_article(feed_id, item, now)
    local published = item.published and math.min(item.published, now)
        or false
    self.db:query(SAVE_ARTICLE, {
        feed_id,
        item.guid,
        item.title,
        item.link or false,
        item.author or false,
        item.html,
        item.text,
        published,
        now,
        published,
    })
end

--- Save a downloaded feed. `download` has etag and last_modified. A feed
--- that was removed in the meantime is ignored.
function Store:save_feed(id, feed, download, now)
    self:in_transaction(function()
        if not self:find_feed(id) then
            return
        end
        self.db:query(
            "UPDATE feeds SET title = COALESCE(?, title), site = ?, etag = ?, "
                .. "last_modified = ?, checked_at = ?, error = NULL "
                .. "WHERE id = ?",
            {
                feed.title and feed.title ~= "" and feed.title or false,
                feed.site or false,
                download.etag or false,
                download.last_modified or false,
                now,
                id,
            }
        )
        for _, item in ipairs(feed.items) do
            self:save_article(id, item, now)
        end
    end)
end

--- Subscribe to `url` and save its first articles. Returns the new id.
function Store:add_feed(url, feed, download, now)
    local id
    self:in_transaction(function()
        self.db:query(
            "INSERT INTO feeds (url, title) VALUES (?, ?)",
            { url, url:match("^%a+://([^/]+)") or url }
        )
        id = self:find_feed_by_url(url).id
    end)
    self:save_feed(id, feed, download, now)
    return id
end

--- Note that a feed was checked and had no changes, or failed with `err`.
function Store:mark_checked(id, now, err)
    self.db:query(
        "UPDATE feeds SET checked_at = ?, error = ? WHERE id = ?",
        { now, err or false, id }
    )
end

function Store:delete_feed(id)
    self:in_transaction(function()
        self.db:query("DELETE FROM articles WHERE feed_id = ?", { id })
        self.db:query("DELETE FROM feeds WHERE id = ?", { id })
    end)
end

-- =============================================================================
-- Articles
-- =============================================================================

--- Return the numbers of unread and starred articles, and the latest id.
function Store:count_articles()
    return self.db:query([[
        SELECT COUNT(CASE WHEN is_read = 0 THEN 1 END) AS unread,
            COUNT(CASE WHEN is_starred = 1 THEN 1 END) AS starred,
            COALESCE(MAX(id), 0) AS latest_id
        FROM articles
    ]])[1]
end

local function add_search_terms(search, conditions, values)
    local count = 0
    for term in search:gmatch("%S+") do
        count = count + 1
        if count > MAX_SEARCH_TERMS then
            return
        end
        local pattern = "%" .. term:gsub("[\\%%_]", "\\%0") .. "%"
        conditions[#conditions + 1] =
            "(a.title LIKE ? ESCAPE '\\' OR a.text LIKE ? ESCAPE '\\')"
        values[#values + 1] = pattern
        values[#values + 1] = pattern
    end
end

--- Return up to 50 articles, newest first, without their content, and whether
--- there are more. `filter` has view (a key of VIEW_CONDITIONS) and
--- optionally feed_id, search, and before = { published, id } to continue.
function Store:list_articles(filter)
    local conditions = { VIEW_CONDITIONS[filter.view] }
    local values = {}
    if filter.feed_id then
        conditions[#conditions + 1] = "a.feed_id = ?"
        values[#values + 1] = filter.feed_id
    end
    if filter.before then
        conditions[#conditions + 1] =
            "(a.published < ? OR (a.published = ? AND a.id < ?))"
        values[#values + 1] = filter.before.published
        values[#values + 1] = filter.before.published
        values[#values + 1] = filter.before.id
    end
    add_search_terms(filter.search or "", conditions, values)

    local rows = self.db:query(string.format([[
        SELECT a.id, a.title, a.published, a.is_read, a.is_starred,
            f.title AS feed_title, substr(a.text, 1, %d) AS snippet
        FROM articles a JOIN feeds f ON f.id = a.feed_id
        WHERE %s ORDER BY a.published DESC, a.id DESC LIMIT %d
    ]], SNIPPET_CHARACTERS, table.concat(conditions, " AND "),
        PAGE_SIZE + 1), values)
    local has_more = #rows > PAGE_SIZE
    rows[PAGE_SIZE + 1] = nil
    return rows, has_more
end

function Store:find_article(id)
    return self.db:query([[
        SELECT a.id, a.title, a.link, a.author, a.html, a.published,
            a.is_read, a.is_starred, f.title AS feed_title, f.url AS feed_url
        FROM articles a JOIN feeds f ON f.id = a.feed_id WHERE a.id = ?
    ]], { id })[1]
end

--- Set the marks that are not nil.
function Store:mark_article(id, is_read, is_starred)
    if is_read ~= nil then
        self.db:query("UPDATE articles SET is_read = ? WHERE id = ?",
            { is_read and 1 or 0, id })
    end
    if is_starred ~= nil then
        self.db:query("UPDATE articles SET is_starred = ? WHERE id = ?",
            { is_starred and 1 or 0, id })
    end
end

--- Mark articles read, of one feed or (feed_id nil) all. Articles newer than
--- `last_id` stay unread, because the reader has not been shown them.
function Store:mark_all_read(feed_id, last_id)
    local sql = "UPDATE articles SET is_read = 1 WHERE is_read = 0 AND id <= ?"
    if feed_id then
        sql = sql .. " AND feed_id = ?"
    end
    self.db:query(sql, { last_id, feed_id })
end

return M
