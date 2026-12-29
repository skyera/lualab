-- =============================================================================
-- Tests for feeds/dates.lua and feeds/text.lua (run from the repository root)
-- =============================================================================

local dates = dofile("feeds/dates.lua")
local text_util = dofile("feeds/text.lua")

local MARCH_5_2024 = 1709632800 -- 2024-03-05 10:00:00 UTC
local LINEAR_TIME_LIMIT_SECONDS = 2

local function assert_equal(actual, expected)
    if actual ~= expected then
        error(string.format(
            "expected %s, got %s", tostring(expected), tostring(actual)
        ), 2)
    end
end

local function test_rfc822_dates()
    assert_equal(dates.parse("Tue, 05 Mar 2024 10:00:00 GMT"), MARCH_5_2024)
    assert_equal(dates.parse("Tue, 5 Mar 2024 11:00 +0100"), MARCH_5_2024)
    assert_equal(dates.parse("05 March 24 05:00:00 EST"), MARCH_5_2024)
    assert_equal(dates.parse("Thu, 01 Jan 1970 00:00:00 Z"), 0)
end

local function test_iso_dates()
    assert_equal(dates.parse("2024-03-05T10:00:00Z"), MARCH_5_2024)
    assert_equal(dates.parse("2024-03-05T15:30:00.123+05:30"), MARCH_5_2024)
    assert_equal(dates.parse("2024-03-05"), MARCH_5_2024 - 10 * 3600)
    assert_equal(dates.parse("2024-02-29T00:00:00Z"), 1709164800)
end

local function test_bad_dates_are_nil()
    for _, text in ipairs({ "", "yesterday", "2024-13-01", "5 Foo 2024" }) do
        assert_equal(dates.parse(text), nil)
    end
end

local function test_encodings()
    local cafe = "caf\195\169"
    local latin1 = '<?xml version="1.0" encoding="ISO-8859-1"?>caf\233'
    assert(text_util.to_utf8(latin1):find(cafe, 1, true))
    assert_equal(text_util.to_utf8("caf\233"), cafe)
    assert_equal(text_util.to_utf8("\239\187\191" .. cafe), cafe)
    assert_equal(text_util.to_utf8("\255\254a\0\61\216\0\222"),
        "a\240\159\152\128")
    assert_equal(text_util.to_utf8("\254\255\0a"), "a")
    assert_equal(text_util.to_utf8("a\0\1b"), "ab")
end

local function test_invalid_utf8_is_replaced()
    local xml = '<?xml version="1.0" encoding="utf-8"?>'
    local bad = { "\255", "\192\128", "\237\160\128", "\226\130" }
    for _, bytes in ipairs(bad) do
        local text = text_util.to_utf8(xml .. bytes .. "\228\184\173")
        assert(text:find("\239\191\189", 1, true))
        assert(text:sub(-3) == "\228\184\173")
    end
end

local function test_unsupported_encoding_is_named()
    local text, err = text_util.to_utf8('<?xml encoding="GBK"?><rss/>')
    assert(text == nil and err:find("gbk", 1, true))
end

local function test_entities()
    assert_equal(text_util.decode_entities("&lt;&#65;&#x42;&gt;"), "<AB>")
    assert_equal(text_util.decode_entities("&#146;"), "\226\128\153")
    assert_equal(text_util.decode_entities("&bogus; & &amp;lt;"),
        "&bogus; & &lt;")
    assert_equal(text_util.decode_entities("&#0;&#99999999;&#xD800;"),
        ("\239\191\189"):rep(3))
end

local function test_plain_text()
    assert_equal(
        text_util.to_plain_text(
            "<p>One<br>two</p><script>x('<p>')</script>"
                .. "<!-- <b>no</b> --><b>th</b>ree &amp; 1 < 2"
        ),
        "One two three & 1 < 2"
    )
    assert_equal(text_util.to_plain_text("a<script>never closed"), "a")
    assert_equal(text_util.to_plain_text(""), "")
end

local function test_plain_text_takes_linear_time()
    local started = os.clock()
    for _, piece in ipairs({ "<script>", "<!--", "<a ", "&#1", "< " }) do
        text_util.to_plain_text(piece:rep(100000))
    end
    assert(os.clock() - started < LINEAR_TIME_LIMIT_SECONDS)
end

local function test_truncate_keeps_characters_whole()
    assert_equal(text_util.truncate("a\228\184\173b", 3), "a")
    assert_equal(text_util.truncate("a\228\184\173b", 4), "a\228\184\173")
    assert_equal(text_util.truncate("abc", 3), "abc")
end

local function test_resolve_url()
    local base = "https://example.com/blog/feed.xml?x=1"
    local expected = {
        ["https://other.test/a"] = "https://other.test/a",
        ["//cdn.test/a"] = "https://cdn.test/a",
        ["/a/b"] = "https://example.com/a/b",
        ["post/1?p=2#c"] = "https://example.com/blog/post/1?p=2#c",
        ["../up/"] = "https://example.com/up/",
        ["../../../top"] = "https://example.com/top",
        ["?page=2"] = "https://example.com/blog/feed.xml?page=2",
        ["  a b "] = "https://example.com/blog/a%20b",
    }
    for reference, url in pairs(expected) do
        assert_equal(text_util.resolve_url(base, reference), url)
    end
end

local function test_unsafe_urls_are_refused()
    for _, url in ipairs({ "", "javascript:alert(1)", "data:text/html,x",
        "file:///etc/passwd", "http://", "https://a\nb" }) do
        assert_equal(text_util.resolve_url("https://example.com/", url), nil)
    end
end

local TESTS = {
    test_rfc822_dates,
    test_iso_dates,
    test_bad_dates_are_nil,
    test_encodings,
    test_invalid_utf8_is_replaced,
    test_unsupported_encoding_is_named,
    test_entities,
    test_plain_text,
    test_plain_text_takes_linear_time,
    test_truncate_keeps_characters_whole,
    test_resolve_url,
    test_unsafe_urls_are_refused,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All feeds text tests passed (%d)", #TESTS))
