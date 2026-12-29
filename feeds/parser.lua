-- =============================================================================
-- feeds - Feed Parser
--
-- Turns an RSS 0.9x/1.0/2.0 or Atom document into one plain table. Article
-- HTML is passed on as it came: public/sanitize.js makes it safe to show.
-- =============================================================================

local dates = require("./dates")
local text_util = require("./text")
local xml = require("./xml")

local MAX_ITEMS = 200
local MAX_HTML_BYTES = 512 * 1024
local MAX_TITLE_BYTES = 500
local MADE_UP_TITLE_BYTES = 80
local HTML_CHECK_BYTES = 1024
local HTML_HEAD_BYTES = 256 * 1024

local FEED_MIME_TYPES = {
    ["application/rss+xml"] = true,
    ["application/atom+xml"] = true,
}

local M = {}

-- =============================================================================
-- Tree Helpers
-- =============================================================================

local function find_child(node, name)
    for _, child in ipairs(node.children) do
        if child.name == name then
            return child
        end
    end
end

local function find_children(node, name)
    local found = {}
    for _, child in ipairs(node.children) do
        if child.name == name then
            found[#found + 1] = child
        end
    end
    return found
end

--- Return the text of the first of the named children that has any.
local function find_text(node, ...)
    for _, name in ipairs({ ... }) do
        local child = find_child(node, name)
        local text = child and text_util.collapse_spaces(child.text)
        if text and text ~= "" then
            return text
        end
    end
end

--- Return the HTML in a node. Some feeds forget to escape it, which makes
--- its tags part of the document.
local function read_html(node, source)
    if #node.children > 0 then
        return source:sub(node.first, node.last)
    end
    return node.text
end

local function text_to_html(text)
    return (text_util.escape_html(text):gsub("\r?\n", "<br>"))
end

-- =============================================================================
-- RSS
-- =============================================================================

local function find_rss_html(item, source)
    for _, name in ipairs({ "content:encoded", "description" }) do
        local node = find_child(item, name)
        local html = node and read_html(node, source)
        if html and html:find("%S") then
            return html
        end
    end
    return ""
end

local function find_rss_link(item)
    local link = find_text(item, "link")
    if link then
        return link
    end
    local guid = find_child(item, "guid")
    if guid and guid.attributes.isPermaLink ~= "false"
        and text_util.is_web_url(guid.text) then
        return guid.text
    end
end

local function read_rss_item(item, source)
    local title = find_child(item, "title")
    return {
        guid = find_text(item, "guid"),
        title = title and text_util.to_plain_text(read_html(title, source)),
        link = find_rss_link(item),
        author = find_text(item, "dc:creator", "author"),
        date = find_text(item, "pubDate", "dc:date"),
        html = find_rss_html(item, source),
    }
end

local function read_rss(root)
    local channel = find_child(root, "channel")
    if not channel then
        return nil, "the RSS feed has no channel"
    end
    -- RSS 1.0 puts the items next to the channel, not inside it.
    local nodes = find_children(channel, "item")
    if #nodes == 0 then
        nodes = find_children(root, "item")
    end
    return {
        title = find_text(channel, "title"),
        site = find_text(channel, "link"),
        nodes = nodes,
        read_item = read_rss_item,
    }
end

-- =============================================================================
-- Atom
-- =============================================================================

local function find_atom_link(node)
    for _, link in ipairs(find_children(node, "link")) do
        local relation = link.attributes.rel or "alternate"
        if relation == "alternate" and link.attributes.href then
            return link.attributes.href
        end
    end
end

--- Return an Atom text element as HTML; its type says how it is written.
local function read_atom_html(node, source)
    local kind = node.attributes.type or "text"
    if kind == "text" or kind == "text/plain" then
        return text_to_html(node.text)
    end
    return read_html(node, source)
end

local function find_atom_html(entry, source)
    for _, name in ipairs({ "content", "summary" }) do
        local node = find_child(entry, name)
        local html = node and read_atom_html(node, source)
        if html and html:find("%S") then
            return html
        end
    end
    -- YouTube describes a video only here.
    local group = find_child(entry, "media:group")
    local description = group and find_child(group, "media:description")
    return description and text_to_html(description.text) or ""
end

local function read_atom_entry(entry, source)
    local title = find_child(entry, "title")
    local author = find_child(entry, "author")
    return {
        guid = find_text(entry, "id"),
        title = title
            and text_util.to_plain_text(read_atom_html(title, source)),
        link = find_atom_link(entry),
        author = author and find_text(author, "name"),
        date = find_text(entry, "published", "updated"),
        html = find_atom_html(entry, source),
    }
end

local function read_atom(root)
    return {
        title = find_text(root, "title"),
        site = find_atom_link(root),
        nodes = find_children(root, "entry"),
        read_item = read_atom_entry,
    }
end

-- =============================================================================
-- Documents
-- =============================================================================

local ROOT_READERS = {
    rss = read_rss,
    ["rdf:RDF"] = read_rss,
    feed = read_atom,
}

--- Fill in what an article lacks. Returns nil when nothing identifies it.
local function complete_item(item, base_url)
    local html = text_util.truncate(item.html, MAX_HTML_BYTES)
    local plain_text = text_util.to_plain_text(html)
    local title = item.title or ""
    if title == "" then
        title = text_util.truncate(plain_text, MADE_UP_TITLE_BYTES)
    end
    local guid = item.guid or item.link or title
    if guid == "" then
        return nil
    end
    return {
        guid = guid,
        title = title ~= "" and text_util.truncate(title, MAX_TITLE_BYTES)
            or "(untitled)",
        link = item.link and text_util.resolve_url(base_url, item.link),
        author = item.author,
        published = item.date and dates.parse(item.date),
        html = html,
        text = plain_text,
    }
end

local function is_html_page(text)
    local start = text:sub(1, HTML_CHECK_BYTES):lower()
    return start:find("<!doctype html", 1, true) ~= nil
        or start:find("<html[%s>]") ~= nil
end

--- Parse the bytes of a feed that came from `base_url`. Returns a table with
--- title, site and items (at most 200), or nil, err. Fields that the feed
--- leaves out are nil, except an item's guid, title, html and text.
function M.parse(bytes, base_url)
    local source, err = text_util.to_utf8(bytes)
    if not source then
        return nil, err
    end
    if is_html_page(source) then
        return nil, "this is a web page, not a feed"
    end
    local root
    root, err = xml.parse(source, text_util.decode_entities)
    if not root then
        return nil, err
    end
    local read_root = ROOT_READERS[root.name]
    if not read_root then
        return nil, "this is not an RSS or Atom feed"
    end
    local feed
    feed, err = read_root(root)
    if not feed then
        return nil, err
    end

    local items = {}
    for index = 1, math.min(#feed.nodes, MAX_ITEMS) do
        local item = feed.read_item(feed.nodes[index], source)
        items[#items + 1] = complete_item(item, base_url)
    end
    return {
        title = feed.title and text_util.to_plain_text(feed.title),
        site = feed.site and text_util.resolve_url(base_url, feed.site),
        items = items,
    }
end

--- Return the address of the first feed that a web page names, or nil.
function M.find_feed_link(bytes, base_url)
    local page = text_util.to_utf8(bytes:sub(1, HTML_HEAD_BYTES))
    if not page or not is_html_page(page) then
        return nil
    end
    for tag in page:gmatch("<[lL][iI][nN][kK]%s([^>]*)>") do
        local attributes = xml.parse_attributes(
            tag, text_util.decode_entities
        )
        local mime_type = (attributes.type or ""):lower()
        if FEED_MIME_TYPES[mime_type] and attributes.href then
            return text_util.resolve_url(base_url, attributes.href)
        end
    end
end

return M
