-- =============================================================================
-- Tests for feeds/store.lua and feeds/refresher.lua (run from the repository
-- root). Needs a SQLite library that the system can find.
-- =============================================================================

package.path = "./dictionary_web/?.lua;./?.lua;" .. package.path
local DB = require("db")
local store_mod = dofile("feeds/store.lua")
local refresher_mod = dofile("feeds/refresher.lua")

local NOW = 1700000000
local URL = "https://example.com/feed"

local function make_item(guid, published, text)
    return {
        guid = guid,
        title = "Title " .. guid,
        html = "<p>" .. (text or "") .. "</p>",
        text = text or "",
        published = published,
    }
end

local function make_feed(...)
    return { title = "Example", items = { ... } }
end

local function open_store()
    return store_mod.open(DB, ":memory:")
end

local function list_guids(store, filter)
    local titles = {}
    for index, article in ipairs((store:list_articles(filter))) do
        titles[index] = article.title:match("^Title (.+)$")
    end
    return table.concat(titles, " ")
end

local function test_articles_are_newest_first()
    local store = open_store()
    store:add_feed(URL, make_feed(
        make_item("old", NOW - 100), make_item("undated"),
        make_item("future", NOW + 1000), make_item("new", NOW - 1)
    ), {}, NOW)
    assert(list_guids(store, { view = "all" }) == "future undated new old")
    assert(store:list_articles({ view = "all" })[1].published == NOW)
    store:close()
end

local function test_update_keeps_marks_and_date()
    local store = open_store()
    local id = store:add_feed(URL, make_feed(make_item("a")), {}, NOW)
    store:mark_article(1, true, true)
    local changed = make_item("a", nil, "changed")
    store:save_feed(id, make_feed(changed), {}, NOW + 500)

    local article = store:find_article(1)
    assert(article.html == "<p>changed</p>" and article.published == NOW)
    assert(article.is_read == 1 and article.is_starred == 1)
    assert(#store:list_articles({ view = "all" }) == 1)
    store:close()
end

local function test_views_and_counts()
    local store = open_store()
    store:add_feed(URL, make_feed(
        make_item("a", 1), make_item("b", 2), make_item("c", 3)
    ), {}, NOW)
    store:mark_article(1, true, nil)
    store:mark_article(2, nil, true)
    assert(list_guids(store, { view = "unread" }) == "c b")
    assert(list_guids(store, { view = "starred" }) == "b")
    local counts = store:count_articles()
    assert(counts.unread == 2 and counts.starred == 1)
    assert(counts.latest_id == 3)
    assert(store:list_feeds()[1].unread == 2)
    store:close()
end

local function test_search_needs_every_word_and_no_wildcards()
    local store = open_store()
    store:add_feed(URL, make_feed(
        make_item("a", 1, "Fast parser"), make_item("b", 2, "fast 100% x_y"),
        make_item("c", 3, "it's \"quoted\"")
    ), {}, NOW)
    local function search(text)
        return list_guids(store, { view = "all", search = text })
    end
    assert(search("FAST") == "b a" and search("parser fast") == "a")
    assert(search("100%") == "b" and search("x_y") == "b")
    assert(search("%") == "b" and search("xzy") == "")
    assert(search("it's \"") == "c" and search("  ") == "c b a")
    store:close()
end

local function test_pages_do_not_overlap()
    local store = open_store()
    local items = {}
    for index = 1, 120 do
        items[index] = make_item("n" .. index, 1000) -- all at the same time
    end
    store:add_feed(URL, make_feed(unpack(items)), {}, NOW)
    local seen, page_count, before, has_more = {}, 0, nil, true
    while has_more do
        local page
        page, has_more = store:list_articles({ view = "all", before = before })
        for _, article in ipairs(page) do
            assert(not seen[article.id])
            seen[article.id] = true
            before = { published = article.published, id = article.id }
        end
        page_count = page_count + 1
    end
    assert(page_count == 3)
    for id = 1, 120 do
        assert(seen[id])
    end
    store:close()
end

local function test_mark_all_read_leaves_newer_articles()
    local store = open_store()
    local first = store:add_feed(URL, make_feed(make_item("a", 1)), {}, NOW)
    store:add_feed(URL .. "2", make_feed(make_item("b", 2)), {}, NOW)
    store:save_feed(first, make_feed(make_item("c", 3)), {}, NOW)
    store:mark_all_read(first, 2)
    assert(list_guids(store, { view = "unread" }) == "c b")
    store:mark_all_read(nil, 3)
    assert(store:count_articles().unread == 0)
    store:close()
end

local function test_delete_removes_articles()
    local store = open_store()
    local id = store:add_feed(URL, make_feed(make_item("a")), {}, NOW)
    store:delete_feed(id)
    assert(#store:list_feeds() == 0 and store:count_articles().latest_id == 0)
    -- A download that ends after the removal must not bring it back.
    store:save_feed(id, make_feed(make_item("b")), {}, NOW)
    assert(#store:list_articles({ view = "all" }) == 0)
    assert(store:count_articles().latest_id == 0)
    store:close()
end

local function test_failed_save_changes_nothing()
    local store = open_store()
    local id = store:add_feed(URL, make_feed(make_item("a")), {}, NOW)
    local broken = make_item("b")
    broken.title = false -- NULL is refused
    local ok = pcall(
        store.save_feed, store, id, make_feed(make_item("c"), broken), {}, NOW
    )
    assert(not ok and list_guids(store, { view = "all" }) == "a")
    store:mark_checked(id, NOW + 1)
    assert(store:find_feed(id).checked_at == NOW + 1)
    store:close()
end

-- =============================================================================
-- Refresh Queue
-- =============================================================================

--- Create a queue whose downloads end only when the test says so.
local function create_refresher(store, feed_count)
    local downloads, logged = {}, {}
    local log = {}
    for _, level in ipairs({ "debug", "warn", "error" }) do
        log[level] = function(_, message)
            logged[#logged + 1] = level .. ": " .. message
        end
    end
    local ids = {}
    for index = 1, feed_count do
        ids[index] = store:add_feed(URL .. index, make_feed(), {
            etag = '"e' .. index .. '"',
        }, NOW)
    end
    local refresher = refresher_mod.new({
        store = store,
        log = log,
        now = function()
            return NOW + 60
        end,
        parser = {
            parse = function(body)
                if body == "bad" then
                    return nil, "not a feed"
                end
                return make_feed(make_item(body))
            end,
        },
        fetch = function(url, validators, callback)
            downloads[#downloads + 1] = {
                url = url,
                etag = validators.etag,
                finish = callback,
            }
        end,
    })
    return refresher, downloads, ids, logged
end

local function test_downloads_are_limited_and_not_repeated()
    local store = open_store()
    local refresher, downloads, ids = create_refresher(store, 10)
    refresher:request(ids)
    refresher:request(ids)
    assert(#downloads == 8 and refresher.busy_count == 10)
    assert(refresher:is_busy(ids[10]) and downloads[1].etag == '"e1"')

    store:delete_feed(ids[9])
    local index = 1
    while downloads[index] do
        downloads[index].finish({ body = "x", url = URL })
        index = index + 1
    end
    assert(#downloads == 9 and refresher.busy_count == 0)
    assert(store:count_articles().unread == 9)
    store:close()
end

local function test_failures_are_kept_until_success()
    local store = open_store()
    local refresher, downloads, ids = create_refresher(store, 1)
    local function refresh_with(response, err)
        refresher:request(ids)
        downloads[#downloads].finish(response, err)
        return store:find_feed(ids[1])
    end
    assert(refresh_with(nil, "timed out").error == "timed out")
    assert(refresh_with({ body = "bad" }).error == "not a feed")
    local feed = refresh_with({ is_not_modified = true })
    assert(feed.error == nil and feed.checked_at == NOW + 60)
    assert(feed.etag == '"e1"')
    store:close()
end

local function test_store_failure_does_not_stop_the_queue()
    local store = open_store()
    local refresher, downloads, ids, logged = create_refresher(store, 1)
    store.save_feed = function()
        error("disk full")
    end
    refresher:request(ids)
    downloads[1].finish({ body = "x" })
    assert(refresher.busy_count == 0)
    assert(logged[1]:find("^error: .*disk full"))
    store:close()
end

local TESTS = {
    test_articles_are_newest_first,
    test_update_keeps_marks_and_date,
    test_views_and_counts,
    test_search_needs_every_word_and_no_wildcards,
    test_pages_do_not_overlap,
    test_mark_all_read_leaves_newer_articles,
    test_delete_removes_articles,
    test_failed_save_changes_nothing,
    test_downloads_are_limited_and_not_repeated,
    test_failures_are_kept_until_success,
    test_store_failure_does_not_stop_the_queue,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All feeds store tests passed (%d)", #TESTS))
