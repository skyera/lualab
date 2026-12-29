-- =============================================================================
-- Tests for feeds/parser.lua and feeds/xml.lua (run from the repository root)
-- =============================================================================

for _, name in ipairs({ "dates", "text", "xml" }) do
    package.preload["./" .. name] = function()
        return dofile("feeds/" .. name .. ".lua")
    end
end
local parser = dofile("feeds/parser.lua")

local BASE = "https://example.com/feed.xml"
local MARCH_5_2024 = 1709632800
local LINEAR_TIME_LIMIT_SECONDS = 2

local function parse_item(item_xml)
    local feed = assert(parser.parse(
        "<rss><channel><item>" .. item_xml .. "</item></channel></rss>", BASE
    ))
    return feed.items[1]
end

local function parse_entry(entry_xml)
    local feed = assert(parser.parse(
        "<feed><entry>" .. entry_xml .. "</entry></feed>", BASE
    ))
    return feed.items[1]
end

local function assert_error(document, expected)
    local feed, err = parser.parse(document, BASE)
    assert(feed == nil, "expected an error")
    assert(err:find(expected, 1, true), err)
end

local function test_rss()
    local feed = assert(parser.parse([=[<?xml version="1.0"?>
        <!DOCTYPE rss [<!ENTITY x "expanded">]>
        <rss version="2.0"><channel>
          <title>Lua &amp;amp; friends</title><link>/home</link>
          <item><title><![CDATA[Fish & chips]]></title><link>/one</link>
            <guid isPermaLink="false">id-1</guid>
            <dc:creator>Ann</dc:creator>
            <pubDate>Tue, 05 Mar 2024 10:00:00 GMT</pubDate>
            <description>short</description>
            <content:encoded><![CDATA[<p>Full &x; text</p>]]></content:encoded>
          </item>
          <item><title>Two</title><guid>https://example.com/two</guid></item>
        </channel></rss>]=], BASE))
    assert(feed.title == "Lua & friends")
    assert(feed.site == "https://example.com/home")
    assert(#feed.items == 2)

    local first, second = feed.items[1], feed.items[2]
    assert(first.guid == "id-1" and first.title == "Fish & chips")
    assert(first.link == "https://example.com/one" and first.author == "Ann")
    assert(first.published == MARCH_5_2024)
    assert(first.html == "<p>Full &x; text</p>")
    assert(first.text == "Full &x; text")
    assert(second.link == "https://example.com/two")
    assert(second.published == nil and second.html == "")
end

local function test_rss_1_items_are_outside_the_channel()
    local feed = assert(parser.parse(
        "<rdf:RDF><channel><title>Old</title></channel>"
            .. "<item><title>A</title><dc:date>2024-03-05T10:00:00Z</dc:date>"
            .. "</item></rdf:RDF>", BASE
    ))
    assert(feed.title == "Old")
    assert(feed.items[1].published == MARCH_5_2024)
end

local function test_atom()
    local feed = assert(parser.parse([[<feed>
        <title type="text">Atom</title>
        <link rel="self" href="/feed.xml"/><link href="https://a.test/"/>
        <entry><id>tag:1</id><title type="html">A &amp;lt;b&amp;gt;</title>
          <link rel="alternate" href="post"/><author><name>Bo</name></author>
          <updated>2024-03-05T10:00:00Z</updated>
          <content type="html">&lt;p&gt;Hi&lt;/p&gt;</content></entry>
        </feed>]], BASE))
    local entry = feed.items[1]
    assert(feed.site == "https://a.test/")
    assert(entry.title == "A <b>" and entry.author == "Bo")
    assert(entry.link == "https://example.com/post")
    assert(entry.html == "<p>Hi</p>" and entry.text == "Hi")
    assert(entry.published == MARCH_5_2024)
end

local function test_atom_text_types()
    local xhtml = parse_entry('<id>1</id><content type="xhtml"><div>'
        .. "<b>Bold</b> &amp; x</div></content>")
    assert(xhtml.html == "<div><b>Bold</b> &amp; x</div>")

    local plain = parse_entry("<id>1</id><title>1 &lt; 2</title>"
        .. "<summary>a &lt;b&gt;\nc</summary>")
    assert(plain.title == "1 < 2")
    assert(plain.html == "a &lt;b&gt;<br>c")
end

local function test_youtube_description()
    local entry = parse_entry("<id>1</id><media:group><media:description>"
        .. "One\nTwo</media:description></media:group>")
    assert(entry.html == "One<br>Two" and entry.text == "One Two")
end

local function test_unescaped_html_is_kept()
    local item = parse_item("<guid>1</guid>"
        .. "<description><p>Hi <b>you</b></p></description>")
    assert(item.html == "<p>Hi <b>you</b></p>")
end

local function test_missing_fields()
    local item = parse_item("<description>Only text</description>")
    assert(item.title == "Only text" and item.guid == "Only text")
    assert(parse_item("<guid>1</guid>").title == "(untitled)")
    assert(parse_item("<author>nobody</author>") == nil)
    assert(parse_item("<guid>1</guid><link>javascript:x</link>").link == nil)
end

local function test_broken_xml_keeps_what_it_can()
    local feed = assert(parser.parse(
        "<rss><channel><title>T</title></wrong>"
            .. "<item><title>A < B</title></item>"
            .. "<item><title>Cut", BASE
    ))
    assert(#feed.items == 2)
    assert(feed.items[1].title == "A < B" and feed.items[2].title == "Cut")
end

local function test_errors()
    assert_error("", "not XML")
    assert_error("plain text", "not XML")
    assert_error("<!DOCTYPE html><html></html>", "web page")
    assert_error("<svg></svg>", "not an RSS or Atom feed")
    assert_error("<rss></rss>", "no channel")
    assert_error(("<a>"):rep(1000), "too deeply")
end

local function test_item_limit()
    local items = {}
    for index = 1, 250 do
        items[index] = "<item><guid>" .. index .. "</guid></item>"
    end
    local feed = assert(parser.parse("<rss><channel>"
        .. table.concat(items) .. "</channel></rss>", BASE))
    assert(#feed.items == 200)
end

local function test_hostile_markup_takes_linear_time()
    local started = os.clock()
    for _, piece in ipairs({ "<!x>", "<a b='", "</a>", "<!--", "&lt" }) do
        parser.parse("<rss>" .. piece:rep(100000), BASE)
    end
    assert(os.clock() - started < LINEAR_TIME_LIMIT_SECONDS)
end

local function test_find_feed_link()
    local page = '<!doctype html><html><head><link rel="stylesheet" href="/a">'
        .. '<LINK rel="alternate" type="application/rss+xml" '
        .. 'href="/rss?a=1&amp;b=2"></head></html>'
    assert(parser.find_feed_link(page, BASE)
        == "https://example.com/rss?a=1&b=2")
    assert(parser.find_feed_link("<!doctype html><p>none", BASE) == nil)
    assert(parser.find_feed_link("<rss/>", BASE) == nil)
end

local TESTS = {
    test_rss,
    test_rss_1_items_are_outside_the_channel,
    test_atom,
    test_atom_text_types,
    test_youtube_description,
    test_unescaped_html_is_kept,
    test_missing_fields,
    test_broken_xml_keeps_what_it_can,
    test_errors,
    test_item_limit,
    test_hostile_markup_takes_linear_time,
    test_find_feed_link,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All feeds parser tests passed (%d)", #TESTS))
