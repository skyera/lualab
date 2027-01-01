-- =============================================================================
-- feeds - Article Store
--
-- Keeps subscriptions and articles in SQLite. Database failures are raised
-- as errors; callers catch them for each request or refresh.
-- =============================================================================

local mute = require("./mute")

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
CREATE TABLE IF NOT EXISTS muted_words (word TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS followed_suggestions (url TEXT PRIMARY KEY);
CREATE INDEX IF NOT EXISTS articles_by_date ON articles (published, id);
]]

-- Columns that databases made by earlier versions do not have.
local ADDED_COLUMNS = {
    { "articles", "is_muted", "INTEGER NOT NULL DEFAULT 0" },
    { "articles", "full_html", "TEXT" },
    { "feeds", "folder", "TEXT" },
}

-- An article keeps its read and starred marks when the feed changes it.
local SAVE_ARTICLE = [[
INSERT INTO articles
    (feed_id, guid, title, link, author, html, text, is_muted, published)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, COALESCE(?, ?))
ON CONFLICT (feed_id, guid) DO UPDATE SET
    title = excluded.title,
    link = excluded.link,
    author = excluded.author,
    html = excluded.html,
    text = excluded.text,
    is_muted = excluded.is_muted,
    published = COALESCE(?, articles.published)
]]

-- A starred article is one the reader wants, even with a muted word.
local VIEW_CONDITIONS = {
    all = "a.is_muted = 0",
    unread = "a.is_read = 0 AND a.is_muted = 0",
    starred = "a.is_starred = 1",
}

local Store = {}
Store.__index = Store

local M = {}

--- Open or create the database at `path`. `DB` is dictionary_web/db.lua.
function M.open(DB, path)
    local store = setmetatable({ db = DB.open(path, SCHEMA) }, Store)
    for _, column in ipairs(ADDED_COLUMNS) do
        store:add_missing_column(unpack(column))
    end
    store.muted_words = store:list_muted_words()
    return store
end

function Store:add_missing_column(table_name, name, definition)
    local columns = self.db:query("PRAGMA table_info(" .. table_name .. ")")
    for _, column in ipairs(columns) do
        if column.name == name then
            return
        end
    end
    self.db:query(string.format(
        "ALTER TABLE %s ADD COLUMN %s %s", table_name, name, definition
    ))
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
        SELECT f.id, f.url, f.title, f.site, f.checked_at, f.error, f.folder,
            (SELECT COUNT(*) FROM articles a
                WHERE a.feed_id = f.id AND a.is_read = 0
                AND a.is_muted = 0) AS unread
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
        mute.matches(item.title, self.muted_words) and 1 or 0,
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

--- Subscribe to `url` without its articles. Returns the new id, or nil when
--- it was already there. The title is replaced at the first refresh.
function Store:add_empty_feed(url, title, folder)
    if self:find_feed_by_url(url) then
        return nil
    end
    self.db:query(
        "INSERT INTO feeds (url, title) VALUES (?, ?)",
        { url, title or url:match("^%a+://([^/]+)") or url }
    )
    local id = self:find_feed_by_url(url).id
    self:set_folder(id, folder)
    return id
end

--- Subscribe to `url` and save its first articles. Returns the new id.
function Store:add_feed(url, feed, download, now)
    local id
    self:in_transaction(function()
        id = assert(self:add_empty_feed(url), "this feed exists already")
    end)
    self:save_feed(id, feed, download, now)
    return id
end

--- Return whether the suggestion `url` is new, and remember it.
function Store:remember_suggestion(url)
    local is_known = self.db:query(
        "SELECT 1 FROM followed_suggestions WHERE url = ?", { url }
    )[1] ~= nil
    if not is_known then
        self.db:query("INSERT INTO followed_suggestions VALUES (?)", { url })
    end
    return not is_known
end

--- Subscribe to those of `sites`, each with url and title, that were never
--- suggested before, so that a removed one stays away. Returns the new ids.
function Store:follow_suggestions(sites)
    local ids = {}
    self:in_transaction(function()
        for _, site in ipairs(sites) do
            if self:remember_suggestion(site.url) then
                ids[#ids + 1] = self:add_empty_feed(site.url, site.title)
            end
        end
    end)
    return ids
end

--- Note that a feed was checked and had no changes, or failed with `err`.
function Store:mark_checked(id, now, err)
    self.db:query(
        "UPDATE feeds SET checked_at = ?, error = ? WHERE id = ?",
        { now, err or false, id }
    )
end

--- Move a feed to the folder `name`, or out of its folder when it is nil.
--- A folder exists as long as it has feeds. Names that differ only in case
--- are the same folder.
function Store:set_folder(id, name)
    local existing = name and self.db:query(
        "SELECT folder FROM feeds WHERE folder = ? COLLATE NOCASE "
            .. "AND id <> ? LIMIT 1",
        { name, id }
    )[1]
    self.db:query("UPDATE feeds SET folder = ? WHERE id = ?",
        { existing and existing.folder or name or false, id })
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

--- Return the numbers of unread, starred and muted articles, and the latest
--- id of those that are not muted.
function Store:count_articles()
    return self.db:query([[
        SELECT COUNT(CASE WHEN is_read = 0 AND is_muted = 0 THEN 1 END)
                AS unread,
            COUNT(CASE WHEN is_starred = 1 THEN 1 END) AS starred,
            COUNT(CASE WHEN is_muted = 1 THEN 1 END) AS muted,
            COALESCE(MAX(CASE WHEN is_muted = 0 THEN id END), 0) AS latest_id
        FROM articles
    ]])[1]
end

--- Limit a query to filter.feed_id or filter.folder, if there is one.
local function add_source(filter, conditions, values)
    if filter.feed_id then
        conditions[#conditions + 1] = "feed_id = ?"
        values[#values + 1] = filter.feed_id
    elseif filter.folder then
        conditions[#conditions + 1] =
            "feed_id IN (SELECT id FROM feeds WHERE folder = ?)"
        values[#values + 1] = filter.folder
    end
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
--- optionally feed_id or folder, search, and before = { published, id } to
--- continue.
function Store:list_articles(filter)
    local conditions = { VIEW_CONDITIONS[filter.view] }
    local values = {}
    add_source(filter, conditions, values)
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
        SELECT a.id, a.title, a.link, a.author, a.html, a.full_html,
            a.published,
            a.is_read, a.is_starred, f.title AS feed_title, f.url AS feed_url
        FROM articles a JOIN feeds f ON f.id = a.feed_id WHERE a.id = ?
    ]], { id })[1]
end

--- Keep the full article that was taken from its web page.
function Store:save_full_html(id, html)
    self.db:query("UPDATE articles SET full_html = ? WHERE id = ?",
        { html, id })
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

--- Mark articles read: those of source.feed_id or source.folder, or else all.
--- Articles newer than `last_id` and muted ones stay unread, because they
--- have not been shown.
function Store:mark_all_read(source, last_id)
    local conditions = { "is_read = 0", "is_muted = 0", "id <= ?" }
    local values = { last_id }
    add_source(source, conditions, values)
    self.db:query("UPDATE articles SET is_read = 1 WHERE "
        .. table.concat(conditions, " AND "), values)
end

-- =============================================================================
-- Muted Words
-- =============================================================================

function Store:list_muted_words()
    local words = {}
    for index, row in ipairs(self.db:query(
        "SELECT word FROM muted_words ORDER BY rowid"
    )) do
        words[index] = row.word
    end
    return words
end

--- Replace the muted words, and hide or show the saved articles to match.
function Store:set_muted_words(words)
    self:in_transaction(function()
        self.db:query("DELETE FROM muted_words")
        for _, word in ipairs(words) do
            self.db:query("INSERT INTO muted_words VALUES (?)", { word })
        end
        for _, article in ipairs(self.db:query(
            "SELECT id, title, is_muted FROM articles"
        )) do
            local is_muted = mute.matches(article.title, words) and 1 or 0
            if is_muted ~= article.is_muted then
                self.db:query("UPDATE articles SET is_muted = ? WHERE id = ?",
                    { is_muted, article.id })
            end
        end
    end)
    self.muted_words = words
end

return M
