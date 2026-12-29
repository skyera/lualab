-- =============================================================================
-- feeds - OPML Lists
--
-- Writes and reads lists of feeds in OPML, the format that feed readers use
-- to exchange subscriptions.
-- =============================================================================

local text_util = require("./text")
local xml = require("./xml")

local M = {}

-- =============================================================================
-- Writing
-- =============================================================================

local function write_attribute(name, value)
    return string.format(' %s="%s"', name, text_util.escape_html(value))
end

local function write_feed(feed, indent)
    return indent .. '<outline type="rss"'
        .. write_attribute("text", feed.title)
        .. write_attribute("title", feed.title)
        .. write_attribute("xmlUrl", feed.url)
        .. (feed.site and write_attribute("htmlUrl", feed.site) or "")
        .. "/>"
end

--- Return the folder names in the order of their first feed, and a table
--- from each name to its feeds.
local function group_by_folder(feeds)
    local names, groups = {}, {}
    for _, feed in ipairs(feeds) do
        if feed.folder then
            if not groups[feed.folder] then
                groups[feed.folder] = {}
                names[#names + 1] = feed.folder
            end
            table.insert(groups[feed.folder], feed)
        end
    end
    return names, groups
end

--- Return an OPML document with `feeds`, which have url, title and
--- optionally site and folder.
function M.write(feeds)
    local lines = {
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<opml version="2.0">',
        "  <head><title>Feeds</title></head>",
        "  <body>",
    }
    local names, groups = group_by_folder(feeds)
    for _, name in ipairs(names) do
        lines[#lines + 1] = "    <outline" .. write_attribute("text", name)
            .. write_attribute("title", name) .. ">"
        for _, feed in ipairs(groups[name]) do
            lines[#lines + 1] = write_feed(feed, "      ")
        end
        lines[#lines + 1] = "    </outline>"
    end
    for _, feed in ipairs(feeds) do
        if not feed.folder then
            lines[#lines + 1] = write_feed(feed, "    ")
        end
    end
    lines[#lines + 1] = "  </body>"
    lines[#lines + 1] = "</opml>\n"
    return table.concat(lines, "\n")
end

-- =============================================================================
-- Reading
-- =============================================================================

--- Return the first of the named attributes that is not blank. Programs
--- disagree about the case of the names, so it is ignored.
local function find_attribute(node, ...)
    local values = {}
    for name, value in pairs(node.attributes) do
        values[name:lower()] = text_util.collapse_spaces(value)
    end
    for _, name in ipairs({ ... }) do
        if values[name] and values[name] ~= "" then
            return values[name]
        end
    end
end

--- Add the feeds below `node` to `list`. An outline without a feed address
--- is a folder; of nested folders, only the innermost is kept.
local function collect_feeds(node, folder, list)
    for _, child in ipairs(node.children) do
        local url = find_attribute(child, "xmlurl")
        local name = find_attribute(child, "title", "text")
        if url then
            list[#list + 1] = { url = url, title = name, folder = folder }
        end
        collect_feeds(child, not url and name or folder, list)
    end
end

--- Read the feeds of an OPML document in UTF-8. Returns a list of tables with
--- url and optionally title and folder, or nil, err. Addresses are not
--- checked.
function M.read(text)
    local root = xml.parse(text, text_util.decode_entities)
    if not root then
        return nil, "This file is not XML"
    end
    if root.name:lower() ~= "opml" then
        return nil, "This file is not an OPML list of feeds"
    end
    local list = {}
    for _, child in ipairs(root.children) do
        if child.name:lower() == "body" then
            collect_feeds(child, nil, list)
        end
    end
    if #list == 0 then
        return nil, "There are no feeds in this file"
    end
    return list
end

return M
