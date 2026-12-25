-- =============================================================================
-- Tests for gitglance/changes.lua (run from the repository root)
-- =============================================================================

local changes = dofile("gitglance/changes.lua")

local function join_lines(...)
    return table.concat({ ... }, "\n") .. "\n"
end

local function parse_one(...)
    local files = changes.parse_diff(join_lines(...))
    assert(#files == 1, #files)
    return files[1]
end

local function describe_lines(hunk)
    local parts = {}
    for _, line in ipairs(hunk.lines) do
        parts[#parts + 1] = line.kind .. ":" .. tostring(line.number)
            .. ":" .. line.text
    end
    return table.concat(parts, "|")
end

local function test_edited_file()
    local file = parse_one(
        "diff --git a/a b.lua b/a b.lua",
        "index 111..222 100644",
        "--- a/a b.lua\t",
        "+++ b/a b.lua\t",
        "@@ -30,3 +30,3 @@ local function f()",
        " same",
        "-old",
        "+new",
        " end"
    )
    assert(file.path == "a b.lua" and file.state == "modified")
    assert(file.added == 1 and file.removed == 1)
    assert(file.hunks[1].context == "local function f()")
    assert(describe_lines(file.hunks[1]) ==
        "same:30:same|removed:31:old|added:31:new|same:32:end")
end

local function test_content_that_looks_like_headers()
    local file = parse_one(
        "diff --git a/x.sql b/x.sql",
        "--- a/x.sql",
        "+++ b/x.sql",
        "@@ -1,2 +1,2 @@",
        "--- a comment",
        "-diff --git a/y b/y",
        "+++ plus",
        "+@@ -1 +1 @@"
    )
    assert(file.added == 2 and file.removed == 2)
    assert(file.hunks[1].lines[1].text == "-- a comment")
end

local function test_new_deleted_and_renamed_files()
    local files = changes.parse_diff(join_lines(
        "diff --git a/new b/new",
        "new file mode 100644",
        "--- /dev/null",
        "+++ b/new",
        "@@ -0,0 +1 @@",
        "+x",
        "\\ No newline at end of file",
        "diff --git a/gone b/gone",
        "deleted file mode 100644",
        "--- a/gone",
        "+++ /dev/null",
        "@@ -1 +0,0 @@",
        "-x",
        "diff --git a/from b/to dir/x",
        "similarity index 100%",
        "rename from from",
        "rename to to dir/x"
    ))
    assert(#files == 3)
    assert(files[1].state == "added" and files[1].path == "new")
    assert(files[1].hunks[1].lines[2].kind == "note")
    assert(files[2].state == "deleted" and files[2].path == "gone")
    assert(files[3].state == "renamed" and files[3].path == "to dir/x")
    assert(files[3].old_path == "from" and #files[3].hunks == 0)
end

local function test_binary_and_mode_changes()
    local files = changes.parse_diff(join_lines(
        "diff --git a/p b/c.png b/p b/c.png",
        "index 111..222 100644",
        "Binary files a/p b/c.png and b/p b/c.png differ",
        "diff --git a/run b/run",
        "old mode 100644",
        "new mode 100755"
    ))
    assert(files[1].path == "p b/c.png" and files[1].notice == "Binary file")
    assert(files[2].notice == "Mode changed from 100644 to 100755")
end

local function test_quoted_names()
    local file = parse_one(
        'diff --git "a/t\\tb\\"\\303\\251" "b/t\\tb\\"\\303\\251"',
        "old mode 100644",
        "new mode 100755"
    )
    assert(file.path == 't\tb"\195\169', file.path)
end

local function test_cut_off_diff_is_still_readable()
    local file = parse_one(
        "diff --git a/x b/x",
        "--- a/x",
        "+++ b/x",
        "@@ -1,50 +1,50 @@",
        "-one"
    )
    assert(#file.hunks[1].lines == 1)
    assert(#changes.parse_diff("") == 0)
end

local function test_parse_commits()
    local first, second = string.rep("a", 40), string.rep("b", 40)
    local commits = changes.parse_commits(table.concat({
        first, "1700000000", "Ann O'Dell", "Fix <b>", "", "",
    }, "\0") .. "\n" .. table.concat({
        second, "1700000001", "", "", "Line one\n\nLine two\n", "",
    }, "\0") .. "\n")
    assert(#commits == 2)
    assert(commits[1].id == first and commits[1].time == 1700000000)
    assert(commits[1].author == "Ann O'Dell")
    assert(commits[1].subject == "Fix <b>" and commits[1].body == "")
    assert(commits[2].subject == "")
    assert(commits[2].body == "Line one\n\nLine two")
    assert(#changes.parse_commits("") == 0)
end

local function test_commit_ids()
    assert(changes.is_commit_id(string.rep("a1", 20)))
    assert(changes.is_commit_id(string.rep("a1", 32)))
    for _, id in ipairs({ "", "HEAD", "abc123", "--all", ("g"):rep(40) }) do
        assert(not changes.is_commit_id(id), id)
    end
    assert(not changes.is_commit_id(nil))
end

local TESTS = {
    test_parse_commits,
    test_commit_ids,
    test_edited_file,
    test_content_that_looks_like_headers,
    test_new_deleted_and_renamed_files,
    test_binary_and_mode_changes,
    test_quoted_names,
    test_cut_off_diff_is_still_readable,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All gitglance changes tests passed (%d)", #TESTS))
