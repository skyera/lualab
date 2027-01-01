-- =============================================================================
-- feeds - JSON API
--
-- Each route is a function (context, input, reply). `input` is the query of a
-- GET or the JSON body of a POST; `reply(status, value)` sends a table as
-- JSON or a string as an error message, exactly once. A table with content,
-- mime and headers is sent as a file. `context` has store, parser,
-- refresher, log, now(), fetch() and create_wiki_page().
-- =============================================================================

local mute = require("./mute")
local opml = require("./opml")
local text_util = require("./text")

local MAX_URL_BYTES = 2048
local MAX_FOLDER_BYTES = 100
local MAX_TITLE_BYTES = 500
local MAX_IMPORTED_FEEDS = 1000
local MAX_IMPORT_BYTES = 1024 * 1024
local MAX_FULL_ARTICLE_BYTES = 2 * 1024 * 1024
local MAX_WIKI_PAGE_BYTES = 2 * 1024 * 1024
local MAX_MIME_BYTES = 200
local ACCEPT_PAGE = "text/html, application/xhtml+xml, */*;q=0.1"
local PAGE_MIME_TYPES = {
    ["text/html"] = true,
    ["application/xhtml+xml"] = true,
}
local VIEWS = { all = true, unread = true, starred = true }

local M = {}

-- =============================================================================
-- Input Checks
-- =============================================================================

--- Return `value` as a positive whole number, or nil.
local function to_id(value)
    local number = tonumber(value)
    if number and number >= 1 and number % 1 == 0 and number < 2 ^ 53 then
        return number
    end
end

--- Read a list position such as "1709632800:42". Returns nil when invalid.
local function parse_position(text)
    local published, id = tostring(text):match("^(%-?%d+):(%d+)$")
    if published then
        return { published = tonumber(published), id = tonumber(id) }
    end
end

--- Return the address a person typed as a full URL, or nil, err.
local function normalize_url(value)
    if type(value) ~= "string" then
        return nil, "Enter the address of a feed or website"
    end
    local url = value:match("^%s*(.-)%s*$")
    if url ~= "" and not url:match("^%a[%w+.-]*://") then
        url = "https://" .. url
    end
    if #url > MAX_URL_BYTES or not text_util.is_web_url(url) then
        return nil, "This is not a web address: " .. value:sub(1, 100)
    end
    return url
end

-- =============================================================================
-- Reading
-- =============================================================================

local function list_feeds(context, _, reply)
    local feeds = context.store:list_feeds()
    for _, feed in ipairs(feeds) do
        feed.is_busy = context.refresher:is_busy(feed.id)
    end
    local counts = context.store:count_articles()
    reply(200, {
        feeds = feeds,
        unread = counts.unread,
        starred = counts.starred,
        muted = counts.muted,
        latest_id = counts.latest_id,
        busy_count = context.refresher.busy_count,
    })
end

local function list_articles(context, query, reply)
    local filter = {
        view = query.view or "all",
        search = query.search,
        folder = query.folder,
    }
    if not VIEWS[filter.view] then
        reply(400, "Unknown view")
        return
    end
    if query.feed then
        filter.feed_id = to_id(query.feed)
        if not filter.feed_id then
            reply(400, "Invalid feed")
            return
        end
    end
    if query.before then
        filter.before = parse_position(query.before)
        if not filter.before then
            reply(400, "Invalid position")
            return
        end
    end
    local articles, has_more = context.store:list_articles(filter)
    reply(200, { articles = articles, has_more = has_more })
end

local function show_article(context, query, reply)
    local id = to_id(query.id)
    local article = id and context.store:find_article(id)
    if not article then
        reply(404, "This article no longer exists")
        return
    end
    reply(200, article)
end

local function show_muted_words(context, _, reply)
    reply(200, { words = context.store:list_muted_words() })
end

local function export_feeds(context, _, reply)
    reply(200, {
        content = opml.write(context.store:list_feeds()),
        mime = "text/x-opml; charset=utf-8",
        headers = {
            ["Content-Disposition"] = 'attachment; filename="feeds.opml"',
        },
    })
end

-- =============================================================================
-- Changing
-- =============================================================================

local function mark_article(context, body, reply)
    local id = to_id(body.id)
    for _, mark in ipairs({ "is_read", "is_starred" }) do
        if body[mark] ~= nil and type(body[mark]) ~= "boolean" then
            reply(400, mark .. " must be true or false")
            return
        end
    end
    if not id or not context.store:find_article(id) then
        reply(404, "This article no longer exists")
        return
    end
    context.store:mark_article(id, body.is_read, body.is_starred)
    reply(200, { saved = true })
end

local function mark_all_read(context, body, reply)
    local last_id = to_id(body.last_id)
    local feed_id = to_id(body.feed_id)
    if not last_id or (body.feed_id ~= nil and not feed_id)
        or (body.folder ~= nil and type(body.folder) ~= "string") then
        reply(400, "Invalid feed, folder or article")
        return
    end
    context.store:mark_all_read(
        { feed_id = feed_id, folder = body.folder }, last_id
    )
    reply(200, { saved = true })
end

local function save_muted_words(context, body, reply)
    if type(body.text) ~= "string" then
        reply(400, "Send the muted words as text")
        return
    end
    local words, err = mute.parse_words(body.text)
    if not words then
        reply(400, err)
        return
    end
    context.store:set_muted_words(words)
    reply(200, { words = words })
end

local function refresh_feeds(context, _, reply)
    context.refresher:request(
        context.store:find_feeds_checked_before(context.now())
    )
    reply(200, { busy_count = context.refresher.busy_count })
end

local function move_feed(context, body, reply)
    local id = to_id(body.id)
    if type(body.folder) ~= "string" or #body.folder > MAX_FOLDER_BYTES then
        reply(400, "A folder name can have at most " .. MAX_FOLDER_BYTES
            .. " bytes")
        return
    end
    if not id or not context.store:find_feed(id) then
        reply(404, "This subscription no longer exists")
        return
    end
    local name = text_util.collapse_spaces(body.folder)
    context.store:set_folder(id, name ~= "" and name or nil)
    reply(200, { folder = context.store:find_feed(id).folder })
end

local function delete_feed(context, body, reply)
    local id = to_id(body.id)
    if not id or not context.store:find_feed(id) then
        reply(404, "This subscription no longer exists")
        return
    end
    context.store:delete_feed(id)
    reply(200, { deleted = true })
end

--- Download `url` and call `callback(feed, response, url)`, or
--- `callback(nil, err)`. For a web page, use the feed that it names.
local function find_feed(context, url, callback)
    local function try(address, may_search)
        context.fetch(address, {}, function(response, fetch_err)
            if not response then
                callback(nil, fetch_err)
                return
            end
            local parser = context.parser
            local feed, parse_err = parser.parse(response.body, response.url)
            if feed then
                callback(feed, response, address)
                return
            end
            local link = may_search
                and parser.find_feed_link(response.body, response.url)
            if link then
                try(link, false)
            else
                callback(nil, parse_err)
            end
        end)
    end
    try(url, true)
end

local function add_feed(context, body, reply)
    local typed_url, url_err = normalize_url(body.url)
    if not typed_url then
        reply(400, url_err)
        return
    end
    local function save(feed, response, url)
        if not feed then
            reply(422, "Cannot add " .. typed_url .. ": " .. response)
            return
        end
        if context.store:find_feed_by_url(url) then
            reply(409, "You already follow " .. url)
            return
        end
        local id = context.store:add_feed(url, feed, response, context.now())
        reply(200, { id = id })
    end
    find_feed(context, typed_url, function(feed, response, url)
        -- This runs outside the request handler, so it catches its own errors.
        local ok, err = pcall(save, feed, response, url)
        if not ok then
            context.log:error("add " .. typed_url .. ": " .. tostring(err))
            reply(500, "Cannot save the feed; see the server's log")
        end
    end)
end

-- =============================================================================
-- Full Articles
-- =============================================================================

--- Make text from another server fit for a header of our own.
local function clean_header(value)
    return (value:gsub("[^\32-\126]", function(character)
        return string.format("%%%02X", character:byte())
    end))
end

--- Answer with the bytes of a page. The browser reads it, because it knows
--- HTML and every text encoding, but never shows it as it is.
local function send_page(response, reply)
    local content_type = response.content_type or "text/html"
    local mime = content_type:match("^[^;%s]*"):lower()
    if not PAGE_MIME_TYPES[mime] then
        reply(422, "The original is not a web page but "
            .. clean_header(mime:sub(1, MAX_MIME_BYTES)))
        return
    end
    reply(200, {
        content = response.body,
        mime = "application/octet-stream",
        headers = {
            ["X-Page-Url"] = clean_header(response.url),
            ["X-Page-Type"] =
                clean_header(content_type:sub(1, MAX_MIME_BYTES)),
        },
    })
end

--- Download the page that an article links to.
local function load_page(context, body, reply)
    local id = to_id(body.id)
    local article = id and context.store:find_article(id)
    if not article then
        reply(404, "This article no longer exists")
        return
    end
    if not article.link then
        reply(422, "This article has no link to a web page")
        return
    end
    local options = { accept = ACCEPT_PAGE }
    context.fetch(article.link, options, function(response, err)
        if response then
            send_page(response, reply)
        else
            reply(422, "Cannot load " .. article.link .. ": " .. err)
        end
    end)
end

local function save_full_article(context, body, reply)
    local id = to_id(body.id)
    if type(body.html) ~= "string" or body.html == "" then
        reply(400, "Send the article as HTML")
        return
    end
    if not id or not context.store:find_article(id) then
        reply(404, "This article no longer exists")
        return
    end
    context.store:save_full_html(id, body.html)
    reply(200, { saved = true })
end

--- Create a page in Leaf Wiki. The browser wrote it, because it has the HTML
--- of the article as a tree.
local function save_to_wiki(context, body, reply)
    if type(body.page) ~= "string" or type(body.content) ~= "string" then
        reply(400, "Send a page name and its content")
        return
    end
    context.create_wiki_page(body.page, body.content, function(saved, err)
        if saved then
            reply(200, { page = body.page })
        else
            reply(502, err)
        end
    end)
end

-- =============================================================================
-- Lists of Feeds
-- =============================================================================

--- Subscribe to one feed of an imported list. Returns "added", "known" or
--- "invalid", and the id if it was added.
local function import_feed(store, feed)
    local url = normalize_url(feed.url)
    if not url then
        return "invalid"
    end
    local title = feed.title
        and text_util.truncate(feed.title, MAX_TITLE_BYTES)
    local folder = feed.folder
        and text_util.truncate(feed.folder, MAX_FOLDER_BYTES)
    local id = store:add_empty_feed(url, title, folder)
    return id and "added" or "known", id
end

--- Subscribe to the feeds in `list`. Returns how many were added, known
--- already, and invalid, and the ids of those that were added.
local function save_import(store, list)
    local result, ids = { added = 0, known = 0, invalid = 0 }, {}
    store:in_transaction(function()
        for _, feed in ipairs(list) do
            local outcome, id = import_feed(store, feed)
            result[outcome] = result[outcome] + 1
            ids[#ids + 1] = id
        end
    end)
    return result, ids
end

local function import_feeds(context, body, reply)
    if type(body.text) ~= "string" then
        reply(400, "Send the file as text")
        return
    end
    local list, err = opml.read(body.text)
    if not list then
        reply(422, err)
        return
    end
    if #list > MAX_IMPORTED_FEEDS then
        reply(422, "This file has " .. #list .. " feeds; at most "
            .. MAX_IMPORTED_FEEDS .. " can be imported at once")
        return
    end
    local result, ids = save_import(context.store, list)
    context.refresher:request(ids)
    reply(200, result)
end

--- Return the suggested sites of a request with url and title, or nil, err.
local function read_suggestions(list)
    if type(list) ~= "table" or #list > MAX_IMPORTED_FEEDS then
        return nil, "Send a list of at most " .. MAX_IMPORTED_FEEDS
            .. " sites"
    end
    local sites = {}
    for index, site in ipairs(list) do
        if type(site) ~= "table" or type(site.name) ~= "string" then
            return nil, "Suggested site " .. index .. " has no name"
        end
        local url, err = normalize_url(site.url)
        if not url then
            return nil, site.name .. ": " .. err
        end
        sites[index] = { url = url, title = site.name }
    end
    return sites
end

local function follow_suggestions(context, body, reply)
    local sites, err = read_suggestions(body.sites)
    if not sites then
        reply(400, err)
        return
    end
    local ids = context.store:follow_suggestions(sites)
    context.refresher:request(ids)
    reply(200, { added = #ids })
end

-- How large a request may be, for routes that need more than the default.
M.BODY_LIMITS = {
    ["/api/opml"] = MAX_IMPORT_BYTES,
    ["/api/article/full"] = MAX_FULL_ARTICLE_BYTES,
    ["/api/article/wiki"] = MAX_WIKI_PAGE_BYTES,
}

M.ROUTES = {
    ["GET /api/opml"] = export_feeds,
    ["POST /api/opml"] = import_feeds,
    ["GET /api/feeds"] = list_feeds,
    ["GET /api/articles"] = list_articles,
    ["GET /api/article"] = show_article,
    ["GET /api/muted-words"] = show_muted_words,
    ["POST /api/muted-words"] = save_muted_words,
    ["POST /api/article"] = mark_article,
    ["POST /api/article/page"] = load_page,
    ["POST /api/article/full"] = save_full_article,
    ["POST /api/article/wiki"] = save_to_wiki,
    ["POST /api/mark-all-read"] = mark_all_read,
    ["POST /api/refresh"] = refresh_feeds,
    ["POST /api/feeds"] = add_feed,
    ["POST /api/feeds/folder"] = move_feed,
    ["POST /api/suggestions"] = follow_suggestions,
    ["POST /api/feeds/delete"] = delete_feed,
}

return M
