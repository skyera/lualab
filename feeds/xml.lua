-- =============================================================================
-- feeds - Forgiving XML Parser
--
-- Builds a tree from feed documents, including slightly broken ones: wrong
-- closing tags are skipped and a cut-off document keeps what came before.
-- Entities declared by the document are never expanded.
--
-- A node has: name, attributes, children, text (its own text, decoded), and
-- first/last, the range of its content in the source.
-- =============================================================================

local MAX_DEPTH = 200
local NAME = "[%w_][%w_:.-]*"

local M = {}

local function create_node(name, attributes, first)
    return {
        name = name,
        attributes = attributes,
        children = {},
        pieces = {},
        first = first,
    }
end

local function finish_node(node, last)
    node.text = table.concat(node.pieces)
    node.pieces = nil
    node.last = last
end

--- Find the ">" that ends a tag, skipping any inside quotes.
local function find_tag_end(source, position)
    while true do
        local found = source:find("[\"'>]", position)
        if not found then
            return nil
        end
        local character = source:sub(found, found)
        if character == ">" then
            return found
        end
        found = source:find(character, found + 1, true)
        if not found then
            return nil
        end
        position = found + 1
    end
end

--- Return the attributes in the text of a tag as a table.
function M.parse_attributes(tag, decode_entities)
    local attributes = {}
    for name, _, value in tag:gmatch(
        "(" .. NAME .. ")%s*=%s*([\"'])(.-)%2"
    ) do
        attributes[name] = decode_entities(value)
    end
    return attributes
end

-- Each reader handles one kind of markup at `start`. It returns the position
-- after it, or nil when the document ends inside it.

local function skip_past(ending)
    return function(state, start)
        local _, last = state.source:find(ending, start, true)
        return last and last + 1
    end
end

local function read_cdata(state, start)
    local content_start = start + #"<![CDATA["
    local ending, last = state.source:find("]]>", content_start, true)
    if not ending then
        return nil
    end
    local node = state.stack[#state.stack]
    node.pieces[#node.pieces + 1] =
        state.source:sub(content_start, ending - 1)
    return last + 1
end

local function skip_declaration(state, start)
    local last = find_tag_end(state.source, start)
    local subset = last
        and state.source:sub(start, last):find("[", 1, true)
    if subset then
        local _, subset_end = state.source:find("]%s*>", start + subset)
        last = subset_end
    end
    return last and last + 1
end

local function read_closing_tag(state, start)
    local name = state.source:match("^</(" .. NAME .. ")", start)
    local last = state.source:find(">", start, true)
    if not last then
        return nil
    end
    local stack = state.stack
    for depth = #stack, 2, -1 do
        if stack[depth].name == name then
            for index = #stack, depth, -1 do
                finish_node(stack[index], start - 1)
                stack[index] = nil
            end
            break
        end
    end
    return last + 1
end

local function read_opening_tag(state, start)
    local source = state.source
    local last = find_tag_end(source, start)
    if not last then
        return nil
    end
    local name = source:match("^<(" .. NAME .. ")", start)
    local tag = source:sub(start + 1 + #name, last - 1)
    local attributes = M.parse_attributes(tag, state.decode_entities)
    local node = create_node(name, attributes, last + 1)
    local parent = state.stack[#state.stack]
    parent.children[#parent.children + 1] = node
    if tag:sub(-1) == "/" then
        finish_node(node, last)
    else
        state.stack[#state.stack + 1] = node
    end
    return last + 1
end

local READERS = {
    { prefix = "^<!%-%-", read = skip_past("-->") },
    { prefix = "^<!%[CDATA%[", read = read_cdata },
    { prefix = "^<!", read = skip_declaration },
    { prefix = "^<%?", read = skip_past("?>") },
    { prefix = "^</", read = read_closing_tag },
    { prefix = "^<" .. NAME, read = read_opening_tag },
}

local function find_reader(source, start)
    for _, reader in ipairs(READERS) do
        if source:find(reader.prefix, start) then
            return reader.read
        end
    end
end

local function add_text(state, first, last)
    if last >= first then
        local node = state.stack[#state.stack]
        node.pieces[#node.pieces + 1] =
            state.decode_entities(state.source:sub(first, last))
    end
end

--- Parse `source` (UTF-8) and return its first element, or nil, err.
--- `decode_entities(text)` turns "&amp;" and similar into characters.
function M.parse(source, decode_entities)
    local document = create_node("", {}, 1)
    local state = {
        source = source,
        stack = { document },
        decode_entities = decode_entities,
    }
    local position = 1
    while position do
        local start = source:find("<", position, true)
        add_text(state, position, (start or #source + 1) - 1)
        if not start then
            break
        end
        local read = find_reader(source, start)
        if read then
            position = read(state, start)
        else
            add_text(state, start, start)
            position = start + 1
        end
        if #state.stack > MAX_DEPTH then
            return nil, "the document is nested too deeply"
        end
    end
    for index = #state.stack, 1, -1 do
        finish_node(state.stack[index], #source)
    end
    if not document.children[1] then
        return nil, "the document is not XML"
    end
    return document.children[1]
end

return M
