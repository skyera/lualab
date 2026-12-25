-- =============================================================================
-- Tests for gitglance/status.lua (run from the repository root)
-- =============================================================================

local status = dofile("gitglance/status.lua")

local OID = string.rep("a", 40)

local function join_lines(...)
    return table.concat({ ... }, "\n") .. "\n"
end

local function test_clean_branch_in_sync()
    local parsed = status.parse(join_lines(
        "# branch.oid " .. OID,
        "# branch.head main",
        "# branch.upstream origin/main",
        "# branch.ab +0 -0"
    ))
    assert(parsed.branch == "main")
    assert(parsed.oid == OID)
    assert(parsed.upstream == "origin/main")
    assert(parsed.ahead == 0 and parsed.behind == 0)
    assert(not parsed.upstream_gone)
    assert(not status.is_dirty(parsed))
    assert(not status.needs_attention(parsed))
end

local function test_ahead_and_behind_need_attention()
    local parsed = status.parse(join_lines(
        "# branch.oid " .. OID,
        "# branch.head main",
        "# branch.upstream origin/main",
        "# branch.ab +2 -14"
    ))
    assert(parsed.ahead == 2 and parsed.behind == 14)
    assert(not status.is_dirty(parsed))
    assert(status.needs_attention(parsed))
end

local function test_counts_each_kind_of_change()
    local parsed = status.parse(join_lines(
        "# branch.head main",
        "1 M. N... 100644 100644 100644 a b staged.txt",
        "1 .M N... 100644 100644 100644 a b modified.txt",
        "1 MM N... 100644 100644 100644 a b both.txt",
        "2 R. N... 100644 100644 100644 a b R100 new.txt\told.txt",
        "u UU N... 100644 100644 100644 100644 a b c conflict.txt",
        "? new file.txt",
        "! ignored.txt"
    ))
    assert(parsed.staged == 3)
    assert(parsed.modified == 2)
    assert(parsed.conflicts == 1)
    assert(parsed.untracked == 1)
    assert(status.is_dirty(parsed))
    assert(status.needs_attention(parsed))
end

local function test_detached_head()
    local parsed = status.parse(join_lines(
        "# branch.oid " .. OID,
        "# branch.head (detached)"
    ))
    assert(parsed.detached)
    assert(parsed.branch == nil)
end

local function test_no_upstream()
    local parsed = status.parse(join_lines(
        "# branch.oid " .. OID,
        "# branch.head topic"
    ))
    assert(parsed.upstream == nil)
    assert(not parsed.upstream_gone)
end

local function test_deleted_upstream()
    local parsed = status.parse(join_lines(
        "# branch.oid " .. OID,
        "# branch.head topic",
        "# branch.upstream origin/topic"
    ))
    assert(parsed.upstream_gone)
end

local function test_repo_without_commits()
    local parsed = status.parse(join_lines(
        "# branch.oid (initial)",
        "# branch.head main",
        "# branch.upstream origin/main"
    ))
    assert(parsed.unborn)
    assert(parsed.oid == nil)
    assert(not parsed.upstream_gone)
end

local function test_stashes_do_not_need_attention()
    local parsed = status.parse("# branch.head main\n# stash 3\n")
    assert(parsed.stashes == 3)
    assert(not status.needs_attention(parsed))
end

local function test_crlf_output()
    local parsed = status.parse("# branch.head main\r\n? a\r\n")
    assert(parsed.branch == "main")
    assert(parsed.untracked == 1)
end

local function test_output_without_branch_is_an_error()
    local parsed, err = status.parse("")
    assert(parsed == nil)
    assert(err:find("branch", 1, true))
end

local function test_parse_commit()
    local commit = status.parse_commit("1700000000 Fix: a b\n")
    assert(commit.time == 1700000000)
    assert(commit.subject == "Fix: a b")
    assert(status.parse_commit("1700000000 \n").subject == "")
    local missing, err = status.parse_commit("nonsense")
    assert(missing == nil and err:find("nonsense", 1, true))
end

local TESTS = {
    test_clean_branch_in_sync,
    test_ahead_and_behind_need_attention,
    test_counts_each_kind_of_change,
    test_detached_head,
    test_no_upstream,
    test_deleted_upstream,
    test_repo_without_commits,
    test_stashes_do_not_need_attention,
    test_crlf_output,
    test_output_without_branch_is_an_error,
    test_parse_commit,
}

for _, run_test in ipairs(TESTS) do
    run_test()
end
print(string.format("All gitglance status tests passed (%d)", #TESTS))
