--------------------------------------------------------------------------------
-- lines.lua
-- Markdown line scanner: tells prose and list items from code. Keep it in step
-- with `scan` in static/markdown.js; tests/line_cases.json covers both.
--------------------------------------------------------------------------------

local M = {}

local TAB_WIDTH = 4
local CODE_INDENT = 4

-- Return the column width of a line's leading whitespace and the rest.
local function split_indent(line)
    local space, rest = line:match("^([ \t]*)(.*)$")
    local width = 0
    for char in space:gmatch(".") do
        if char == "\t" then
            width = width + TAB_WIDTH - width % TAB_WIDTH
        else
            width = width + 1
        end
    end
    return width, rest
end

-- Return the width of a list marker and the spaces after it, or nil.
local function measure_list_marker(rest)
    local marker, spaces = rest:match("^([-*+])(%s+)%S")
    if not marker then
        marker, spaces = rest:match("^(%d+[.)])(%s+)%S")
    end
    if not marker then
        return nil
    end
    -- Extra spaces belong to the item's text, not to its indentation.
    return #marker + (#spaces <= CODE_INDENT and #spaces or 1)
end

local function closes_fence(rest, fence)
    local marker = rest:match("^([`~]+)%s*$")
    return marker ~= nil
        and marker == fence:sub(1, 1):rep(#marker)
        and #marker >= #fence
end

-- Close items the line is no longer inside. Two columns past the marker is
-- enough, so "1. a" followed by "  - b" still nests.
local function close_items(items, indent)
    while #items > 0 do
        local item = items[#items]
        if indent >= math.min(item.content, item.marker + 2) then
            return
        end
        table.remove(items)
    end
end

--- Iterate over the lines of `text`, yielding the raw line (without its
--- newline) and its kind: "blank", "code", "item" or "text". Fence markers
--- count as code.
function M.each(text)
    local next_line = (text .. "\n"):gmatch("(.-)\n")
    local items, fence, fence_base = {}, nil, 0
    return function()
        local raw = next_line()
        if not raw then
            return nil
        end
        local indent, rest = split_indent((raw:gsub("\r$", "")))
        if fence then
            if indent - fence_base < CODE_INDENT
                and closes_fence(rest, fence) then
                fence = nil
            end
            return raw, "code"
        end
        if rest == "" then
            return raw, "blank"
        end
        close_items(items, indent)
        local base = #items > 0 and items[#items].content or 0
        if indent - base >= CODE_INDENT then
            return raw, "code"
        end
        fence = rest:match("^```+") or rest:match("^~~~+")
        if fence then
            fence_base = base
            return raw, "code"
        end
        local width = measure_list_marker(rest)
        if width then
            items[#items + 1] = { marker = indent, content = indent + width }
            return raw, "item"
        end
        return raw, "text"
    end
end

return M
