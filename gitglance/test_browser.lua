-- =============================================================================
-- Tests for gitglance/browser.lua (run from the repository root)
-- =============================================================================

local lua_highlight = dofile("lua_highlight.lua")
package.preload["../lua_highlight"] = function()
    return lua_highlight
end
package.preload["./highlight"] = function()
    return dofile("gitglance/highlight.lua")
end
local browser = dofile("gitglance/browser.lua")

local COMMIT = string.rep("c", 40)
local BLOB = string.rep("b", 40)

local function tree_record(mode, kind, size, name)
    return string.format("%s %s %s %7s\t%s\0", mode, kind, BLOB, size, name)
end

--- Create a git runner that answers from `replies`, keyed by the last
--- argument, and fails like git does for anything else.
local function create_fake_git(replies)
    return function(_, git_args, _, callback)
        local reply = replies[git_args[#git_args]]
        if reply then
            callback(reply)
        else
            callback(nil, "git ls-tree failed: fatal: Not a valid object name")
        end
    end
end

local function read_file(replies, path)
    local result
    local read = browser.new(create_fake_git(replies), 1)
    read.file("/repo", COMMIT, path, function(value, err, http_status)
        result = { value = value, err = err, http_status = http_status }
    end)
    return result
end

local function test_accepts_ordinary_paths()
    for _, path in ipairs({ "", "a", "a/b.lua", "..a/b..", "a b/<c>", "-x" }) do
        assert(browser.is_safe_path(path), path)
    end
end

local function test_rejects_unsafe_paths()
    local paths = {
        "..", "../a", "a/../b", "a/..", ".", "./a", "/etc", "a//b", "a/",
        "a\0b",
    }
    for _, path in ipairs(paths) do
        assert(not browser.is_safe_path(path), path)
    end
end

local function test_parse_tree_kinds_and_order()
    local entries = browser.parse_tree(table.concat({
        tree_record("100644", "blob", "12", "Zed.txt"),
        tree_record("100755", "blob", "3", "a\tb\nc"),
        tree_record("120000", "blob", "5", "link"),
        tree_record("160000", "commit", "-", "module"),
        tree_record("040000", "tree", "-", "zoo"),
    }))
    local summary = {}
    for _, entry in ipairs(entries) do
        summary[#summary + 1] = entry.kind .. ":" .. entry.name
    end
    assert(table.concat(summary, "|") ==
        "folder:zoo|file:a\tb\nc|link:link|submodule:module|file:Zed.txt")
    assert(entries[1].size == nil)
    assert(entries[5].size == 12)
end

local function test_parse_tree_rejects_garbage()
    local entries, err = browser.parse_tree("garbage\0")
    assert(entries == nil and err:find("garbage", 1, true))
    assert(#browser.parse_tree("") == 0)
end

local function test_split_lines()
    local function join(text)
        return table.concat(browser.split_lines(text), "|")
    end
    assert(#browser.split_lines("") == 0)
    assert(join("a\nb") == "a|b")
    assert(join("a\r\n\r\nb\r\n") == "a||b")
    assert(#browser.split_lines("\n") == 1)
end

local function test_reads_and_highlights_lua()
    local result = read_file({
        [COMMIT .. ":src"] = tree_record("100644", "blob", "8", "a.lua"),
        [BLOB] = "local a\n",
    }, "src/a.lua").value
    assert(result.size == 8 and #result.lines == 1)
    assert(result.lines[1][1][1] == "keyword")
    assert(result.lines[1][1][2] == "local")
end

local function test_other_languages_are_plain_lines()
    local result = read_file({
        [COMMIT .. ":"] = tree_record("100644", "blob", "8", "a.txt"),
        [BLOB] = "local a\n",
    }, "a.txt").value
    assert(result.lines[1] == "local a")
end

local function test_special_files_give_a_notice()
    local cases = {
        { tree_record("100644", "blob", "3", "f"), "a\0b", "Binary" },
        { tree_record("100644", "blob", "9999999", "f"), "", "too large" },
        { tree_record("120000", "blob", "3", "f"), "../x", "../x" },
        { tree_record("160000", "commit", "-", "f"), "", "submodule" },
    }
    for _, case in ipairs(cases) do
        local value = read_file({
            [COMMIT .. ":"] = case[1],
            [BLOB] = case[2],
        }, "f").value
        assert(value.lines == nil)
        assert(value.notice:find(case[3], 1, true), value.notice)
    end
end

local function test_download_limit()
    local http_status
    local huge = tree_record("100644", "blob", "60000000", "huge.iso")
    local reader = browser.new(create_fake_git({ [COMMIT .. ":"] = huge }), 1)
    reader.raw("/repo", COMMIT, "huge.iso", function(_, _, code)
        http_status = code
    end)
    assert(http_status == 413)
    local view = read_file({ [COMMIT .. ":"] = huge }, "huge.iso").value
    assert(view.can_download == false)
end

local function test_missing_and_unsafe_files()
    local listing = {
        [COMMIT .. ":"] = tree_record("040000", "tree", "-", "folder"),
    }
    assert(read_file(listing, "nope").http_status == 404)
    assert(read_file(listing, "nope/deeper").http_status == 404)
    assert(read_file(listing, "folder").http_status == 404)
    assert(read_file(listing, "../x").http_status == 400)
    assert(read_file(listing, "").http_status == 400)
end

local TESTS = {
    test_accepts_ordinary_paths,
    test_rejects_unsafe_paths,
    test_parse_tree_kinds_and_order,
    test_parse_tree_rejects_garbage,
    test_split_lines,
    test_reads_and_highlights_lua,
    test_other_languages_are_plain_lines,
    test_special_files_give_a_notice,
    test_download_limit,
    test_missing_and_unsafe_files,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All gitglance browser tests passed (%d)", #TESTS))
