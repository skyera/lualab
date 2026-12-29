-- =============================================================================
-- Tests for feeds/opml.lua (run from the repository root)
-- =============================================================================

package.path = "./feeds/?.lua;" .. package.path
local opml = require("./opml")

local function test_written_list_can_be_read_back()
    local feeds = {
        { url = "https://a.test/?x=1&y=2", title = 'A "<b>" & co',
            site = "https://a.test/", folder = "News & more" },
        { url = "https://b.test/", title = "B", folder = "News & more" },
        { url = "https://c.test/", title = "\228\184\173\230\150\135" },
    }
    local text = opml.write(feeds)
    assert(text:find('^<%?xml version="1.0" encoding="UTF%-8"%?>'))
    assert(select(2, text:gsub('text="News &amp; more"', "")) == 1)

    local list = assert(opml.read(text))
    assert(#list == 3)
    for index, feed in ipairs(feeds) do
        assert(list[index].url == feed.url)
        assert(list[index].title == feed.title)
        assert(list[index].folder == feed.folder)
    end
end

local function test_lists_of_other_readers()
    local list = assert(opml.read([[
<?xml version='1.0'?><!-- made by hand -->
<opml version="1.0"><head><title>x</title></head><body>
<outline text="Outer"><outline text="Inner">
<outline type="rss" text="Deep" xmlUrl="https://deep.test/"/>
</outline><outline title="Second" xmlurl=" https://second.test/ "/></outline>
<outline text="Empty folder"></outline>
<outline text="A note" type="link" url="https://note.test/"/>
<outline xmlUrl="https://bare.test/"></outline>
</body></opml>]]))
    assert(#list == 3)
    assert(list[1].title == "Deep" and list[1].folder == "Inner")
    assert(list[2].url == "https://second.test/")
    assert(list[2].title == "Second" and list[2].folder == "Outer")
    assert(list[3].title == nil and list[3].folder == nil)
end

local function test_other_files_are_refused()
    for text, reason in pairs({
        ["hello"] = "not XML",
        ["<rss><channel/></rss>"] = "not an OPML",
        ["<opml version='2.0'></opml>"] = "no feeds",
        ["<opml><body><outline text='x'/></body></opml>"] = "no feeds",
    }) do
        local list, err = opml.read(text)
        assert(list == nil and err:find(reason, 1, true), text)
    end
end

local TESTS = {
    test_written_list_can_be_read_back,
    test_lists_of_other_readers,
    test_other_files_are_refused,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All feeds OPML tests passed (%d)", #TESTS))
