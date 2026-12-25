-- =============================================================================
-- gitglance - Syntax Highlighter
--
-- Splits source lines into { kind, text } pairs whose texts join back into
-- exactly the same line. Lua uses the repo's lua_highlight.lua; the other
-- languages share one small table-driven scanner. It knows comments,
-- strings, numbers and words, not grammar: for example, quotes inside a
-- JavaScript regular expression are taken for a string.
-- =============================================================================

local lua_highlight = require("../lua_highlight")

local M = {}

-- =============================================================================
-- Languages
-- =============================================================================

local function make_set(words)
    local set = {}
    for word in words:gmatch("%S+") do
        set[word] = true
    end
    return set
end

--- Join word lists; a language may extend another one.
local function combine(...)
    return make_set(table.concat({ ... }, " "))
end

-- `close` ends the token and `is_multiline` lets it continue on the next
-- line. Longer openers must come before their own prefixes.
local BLOCK_COMMENT = {
    kind = "comment", open = "/*", close = "*/", is_multiline = true,
}
local DOUBLE_QUOTED = {
    kind = "string", open = '"', close = '"', has_escapes = true,
}
local SINGLE_QUOTED = {
    kind = "string", open = "'", close = "'", has_escapes = true,
}

local PYTHON = {
    line_comment = "#",
    tokens = {
        {
            kind = "string", open = '"""', close = '"""',
            has_escapes = true, is_multiline = true,
        },
        {
            kind = "string", open = "'''", close = "'''",
            has_escapes = true, is_multiline = true,
        },
        DOUBLE_QUOTED,
        SINGLE_QUOTED,
    },
    keyword = make_set([[and as assert async await break class continue def
        del elif else except finally for from global if import in is lambda
        nonlocal not or pass raise return try while with yield]]),
    constant = make_set("None True False self cls"),
    builtin = make_set([[bool bytes dict enumerate float int isinstance len
        list map max min object open print range repr set sorted str sum
        super tuple type zip]]),
}

local SCRIPT_KEYWORDS = [[as async await break case catch class const
    continue debugger default delete do else export extends finally for from
    function if import in instanceof let new of return static switch throw
    try typeof var void while with yield]]

local SCRIPT_BUILTINS = [[Array Boolean Date Error JSON Map Math Number
    Object Promise RegExp Set String Symbol console document window]]

local JAVASCRIPT = {
    line_comment = "//",
    tokens = {
        BLOCK_COMMENT,
        {
            kind = "string", open = "`", close = "`",
            has_escapes = true, is_multiline = true,
        },
        DOUBLE_QUOTED,
        SINGLE_QUOTED,
    },
    keyword = make_set(SCRIPT_KEYWORDS),
    constant = make_set("true false null undefined NaN Infinity this super"),
    builtin = make_set(SCRIPT_BUILTINS),
}

local TYPESCRIPT = {
    line_comment = JAVASCRIPT.line_comment,
    tokens = JAVASCRIPT.tokens,
    keyword = combine(SCRIPT_KEYWORDS, [[abstract declare enum implements
        interface keyof namespace private protected public readonly type]]),
    constant = JAVASCRIPT.constant,
    builtin = combine(SCRIPT_BUILTINS,
        "any boolean never number string unknown"),
}

local C = {
    line_comment = "//",
    has_preprocessor = true,
    tokens = { BLOCK_COMMENT, DOUBLE_QUOTED, SINGLE_QUOTED },
    keyword = make_set([[auto bool break case catch char class const
        constexpr continue default delete do double else enum explicit extern
        float for friend goto if inline int long namespace new noexcept
        operator override private protected public register return short
        signed sizeof static struct switch template throw try typedef
        typename union unsigned using virtual void volatile while]]),
    constant = make_set("true false NULL nullptr this"),
    builtin = make_set([[int8_t int16_t int32_t int64_t uint8_t uint16_t
        uint32_t uint64_t size_t ssize_t std]]),
}

-- Shell strings may span lines, but following them would let one apostrophe
-- in a here-document colour the rest of the file.
local SHELL = {
    line_comment = "#",
    comment_needs_space = true,
    tokens = {
        DOUBLE_QUOTED,
        { kind = "string", open = "'", close = "'" },
    },
    keyword = make_set([[case do done elif else esac fi for function if in
        local return select then until while]]),
    constant = make_set("true false"),
    builtin = make_set([[cd echo eval exec exit export printf pwd read
        readonly set shift source test trap unset]]),
}

local LANGUAGE_BY_EXTENSION = {
    py = PYTHON,
    js = JAVASCRIPT, mjs = JAVASCRIPT, cjs = JAVASCRIPT, jsx = JAVASCRIPT,
    ts = TYPESCRIPT, tsx = TYPESCRIPT,
    c = C, h = C, cc = C, cpp = C, cxx = C, hpp = C,
    sh = SHELL, bash = SHELL, zsh = SHELL,
}

-- =============================================================================
-- Scanner
-- =============================================================================

local function add_span(spans, kind, text)
    local last = spans[#spans]
    if last and last[1] == kind and kind == "plain" then
        last[2][#last[2] + 1] = text
    elseif kind == "plain" then
        spans[#spans + 1] = { kind, { text } }
    elseif text ~= "" then
        spans[#spans + 1] = { kind, text }
    end
end

--- Join the pieces that add_span collected for plain text.
local function finish_spans(spans)
    for _, span in ipairs(spans) do
        if type(span[2]) == "table" then
            span[2] = table.concat(span[2])
        end
    end
    return spans
end

--- Return the last position of `token` when its content starts at `start`,
--- or nil when it does not end on this line.
local function find_token_end(line, start, token)
    local position = start
    local close_offset = #token.close - 1
    while position <= #line do
        if token.has_escapes and line:sub(position, position) == "\\" then
            position = position + 2
        elseif line:sub(position, position + close_offset) == token.close then
            return position + close_offset
        else
            position = position + 1
        end
    end
end

--- Read a token from `start`. Returns its last position and, when it goes on
--- in the next line, true.
local function read_token(line, start, content_start, token)
    local last = find_token_end(line, content_start, token)
    if last then
        return last, false
    end
    return math.max(#line, start - 1), token.is_multiline == true
end

local function find_opening_token(line, position, language)
    for _, token in ipairs(language.tokens) do
        local last = position + #token.open - 1
        if line:sub(position, last) == token.open then
            return token
        end
    end
end

local function starts_line_comment(line, position, language)
    local marker = language.line_comment
    if line:sub(position, position + #marker - 1) ~= marker then
        return false
    end
    return not language.comment_needs_space
        or position == 1
        or line:sub(position - 1, position - 1):match("%s") ~= nil
end

local function classify_word(word, language)
    for _, kind in ipairs({ "keyword", "constant", "builtin" }) do
        if language[kind][word] then
            return kind
        end
    end
    return "plain"
end

--- Read a word, a number or a run of other characters.
local function read_simple(line, position, language)
    local word = line:match("^[%a_$][%w_$]*", position)
    if word then
        return classify_word(word, language), word
    end
    local number = line:match("^0[xX]%x+", position)
        or line:match("^%d[%d_]*%.?%d*[eE][+-]?%d+", position)
        or line:match("^%d[%d_]*%.?%d*", position)
    if number then
        return "number", number
    end
    return "plain", line:match("^%s+", position)
        or line:sub(position, position)
end

--- Highlight one line. `open_token` is a token left open by the line before;
--- the second result is the one this line leaves open.
local function highlight_line(line, language, open_token)
    local spans, position = {}, 1
    if open_token then
        local last, is_open = read_token(line, 1, 1, open_token)
        add_span(spans, open_token.kind, line:sub(1, last))
        if is_open then
            return finish_spans(spans), open_token
        end
        position = last + 1
    elseif language.has_preprocessor then
        local directive = line:match("^%s*#%s*%a+") or ""
        add_span(spans, "keyword", directive)
        position = #directive + 1
    end

    while position <= #line do
        if starts_line_comment(line, position, language) then
            add_span(spans, "comment", line:sub(position))
            break
        end
        local token = find_opening_token(line, position, language)
        if token then
            local last, is_open = read_token(
                line, position, position + #token.open, token)
            add_span(spans, token.kind, line:sub(position, last))
            if is_open then
                return finish_spans(spans), token
            end
            position = last + 1
        else
            local kind, text = read_simple(line, position, language)
            add_span(spans, kind, text)
            position = position + #text
        end
    end
    return finish_spans(spans), nil
end

local function highlight_lua(lines)
    local result = {}
    for index, spans in ipairs(lua_highlight.highlight_lines(lines)) do
        local pairs_in_line = {}
        for span_index, span in ipairs(spans) do
            pairs_in_line[span_index] = { span.kind, span.text }
        end
        result[index] = pairs_in_line
    end
    return result
end

-- =============================================================================
-- Public API
-- =============================================================================

--- Highlight all `lines` of the file called `name`, choosing the language by
--- its extension. Returns one list of { kind, text } pairs per line, or nil
--- when the language is not known.
function M.highlight(name, lines)
    local extension = (name:match("%.(%w+)$") or ""):lower()
    if extension == "lua" then
        return highlight_lua(lines)
    end
    local language = LANGUAGE_BY_EXTENSION[extension]
    if not language then
        return nil
    end
    local result, open_token = {}, nil
    for index, line in ipairs(lines) do
        result[index], open_token = highlight_line(line, language, open_token)
    end
    return result
end

return M
