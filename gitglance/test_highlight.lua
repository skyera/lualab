-- =============================================================================
-- Tests for gitglance/highlight.lua (run from the repository root)
-- =============================================================================

local lua_highlight = dofile("lua_highlight.lua")
package.preload["../lua_highlight"] = function()
    return lua_highlight
end
local highlight = dofile("gitglance/highlight.lua")

local RANDOM_SEED = 7
local RANDOM_ROUNDS = 300

--- Return "kind:text" for every span that is not plain, joined by "|".
local function describe(name, ...)
    local parts = {}
    for _, spans in ipairs(highlight.highlight(name, { ... })) do
        for _, span in ipairs(spans) do
            if span[1] ~= "plain" then
                parts[#parts + 1] = span[1] .. ":" .. span[2]
            end
        end
    end
    return table.concat(parts, "|")
end

local function check(name, lines, expected)
    local actual = describe(name, unpack(lines))
    assert(actual == expected, name .. ": " .. actual)
end

local function test_lua_still_works()
    check("a.lua", { "local x = 1 -- c" },
        "keyword:local|number:1|comment:-- c")
end

local function test_python()
    check("a.py", { "def f(x): return None # why" },
        "keyword:def|keyword:return|constant:None|comment:# why")
    check("a.py", { [[print("a\"#b", 'c')]] },
        [[builtin:print|string:"a\"#b"|string:'c']])
    check("a.py", { 'x = """one', "# two", 'three""" + 0x1F' },
        'string:"""one|string:# two|string:three"""|number:0x1F')
end

local function test_javascript_and_typescript()
    check("a.mjs", { "const a = `x", "//y ${b}`; // z" },
        "keyword:const|string:`x|string://y ${b}`|comment:// z")
    check("a.ts", { "interface A { b: null } /* c", "d */ 1.5e3" },
        "keyword:interface|constant:null|comment:/* c|comment:d */"
            .. "|number:1.5e3")
    check("a.js", { "x.classList; $if; iffy" }, "")
end

local function test_c()
    check("a.cpp", { "#include <x>", "char c = '\"'; // n" },
        "keyword:#include|keyword:char|string:'\"'|comment:// n")
end

local function test_shell()
    check("a.sh", { "if [ $# -gt 1 ]; then echo \"${a#b}\" # c" },
        "keyword:if|number:1|keyword:then|builtin:echo|string:\"${a#b}\""
            .. "|comment:# c")
    -- Single quotes have no escapes, and an apostrophe in a here-document
    -- must not colour the rest of the file.
    check("a.sh", { [[echo 'a\' b]], "don't", "fi" },
        [[builtin:echo|string:'a\'|string:'t|keyword:fi]])
end

local function test_unknown_languages_are_left_alone()
    assert(highlight.highlight("a.txt", { "if" }) == nil)
    assert(highlight.highlight("Makefile", { "if" }) == nil)
    assert(highlight.highlight("A.PY", { "if" }) ~= nil)
end

local function make_random_line(pieces)
    local parts = {}
    for index = 1, math.random(0, 12) do
        parts[index] = pieces[math.random(#pieces)]
    end
    return table.concat(parts)
end

--- Highlighting must never add, drop or change a character.
local function test_text_is_never_altered()
    local pieces = {
        '"', "'", "`", '"""', "'''", "\\", "/*", "*/", "//", "#", "$", "{",
        " ", "\t", "if", "x1", "0x", "1.2e", "é", "\255", "\0", "--[[", "]]",
    }
    math.randomseed(RANDOM_SEED)
    for _ = 1, RANDOM_ROUNDS do
        local lines = {}
        for index = 1, 4 do
            lines[index] = make_random_line(pieces)
        end
        for _, extension in ipairs({ "lua", "py", "js", "c", "sh" }) do
            local result = highlight.highlight("a." .. extension, lines)
            for index, line in ipairs(lines) do
                local texts = {}
                for position, span in ipairs(result[index]) do
                    texts[position] = span[2]
                end
                assert(table.concat(texts) == line, extension .. ": " .. line)
            end
        end
    end
end

local TESTS = {
    test_lua_still_works,
    test_python,
    test_javascript_and_typescript,
    test_c,
    test_shell,
    test_unknown_languages_are_left_alone,
    test_text_is_never_altered,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All gitglance highlight tests passed (%d)", #TESTS))
