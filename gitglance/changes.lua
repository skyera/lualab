-- =============================================================================
-- gitglance - Changes
--
-- Runs `git diff`, `git log` and `git show` and turns their text into tables
-- for the changes page. The repo's own configuration may not change the
-- format or start a program.
-- =============================================================================

local MAX_DIFF_BYTES = 1024 * 1024
local MAX_NEW_FILES = 500
local MAX_COMMITS = 200
local HTTP_BAD_REQUEST = 400
local HTTP_NOT_FOUND = 404
local HTTP_SERVER_ERROR = 500
local SHA1_LENGTH = 40
local SHA256_LENGTH = 64

--- Override every setting that alters the patch format.
local DIFF_FORMAT_ARGS = {
    "--patch",
    "--find-renames",
    "--no-color",
    "--no-ext-diff",
    "--no-textconv",
    "--no-relative",
    "--submodule=short",
    "--src-prefix=a/",
    "--dst-prefix=b/",
}

local NEW_FILES_ARGS = {
    "ls-files",
    "--others",
    "--exclude-standard",
    "--directory",
    "--no-empty-directory",
    "-z",
}

-- Id, time, author, subject and body, each ended by a NUL. A commit message
-- cannot contain one.
local COMMIT_FORMAT = "--format=%H%x00%ct%x00%an%x00%s%x00%b%x00"
local COMMIT_PATTERN = "(%x+)%z(%d+)%z(%Z*)%z(%Z*)%z(%Z*)%z"

--- Git messages meaning that a commit id does not name a commit.
local MISSING_COMMIT_MESSAGES = {
    "bad object",
    "bad revision",
    "unknown revision",
    "expected commit type",
}

local ESCAPED_CHARACTERS = {
    a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v",
}

local M = {}

-- =============================================================================
-- File Headers
-- =============================================================================

--- Undo git's C-style quoting of unusual file names.
local function unquote_name(name)
    local quoted = name:match('^"(.*)"$')
    if not quoted then
        return name
    end
    return (quoted:gsub("\\(.)(%d?%d?)", function(first, digits)
        if first:match("%d") then
            return string.char(tonumber(first .. digits, 8))
        end
        return (ESCAPED_CHARACTERS[first] or first) .. digits
    end))
end

--- Read the path from the rest of a "diff --git" line. Both names are the
--- same there, except for renames, which have their own header lines.
local function parse_header_path(text)
    local first_name = text:sub(1, (#text - 1) / 2)
    return (unquote_name(first_name):gsub("^a/", ""))
end

--- Header line patterns and what each one says about the file.
local HEADER_READERS = {
    { "^new file mode", function(file)
        file.state = "added"
    end },
    { "^deleted file mode", function(file)
        file.state = "deleted"
    end },
    { "^rename from (.*)$", function(file, name)
        file.state = "renamed"
        file.old_path = unquote_name(name)
    end },
    { "^rename to (.*)$", function(file, name)
        file.path = unquote_name(name)
    end },
    { "^old mode (%d+)", function(file, mode)
        file.old_mode = mode
    end },
    { "^new mode (%d+)", function(file, mode)
        file.notice = string.format(
            "Mode changed from %s to %s", file.old_mode, mode)
    end },
    { "^Binary files ", function(file)
        file.notice = "Binary file"
    end },
}

local function read_header_line(file, line)
    for _, reader in ipairs(HEADER_READERS) do
        local start, _, value = line:find(reader[1])
        if start then
            reader[2](file, value)
            return
        end
    end
end

-- =============================================================================
-- Hunks
-- =============================================================================

--- Start a hunk from its "@@ -30,3 +30,4 @@ context" line, or return nil.
--- `old_left` and `new_left` count the lines still expected on each side.
local function parse_hunk_header(line)
    local old_start, old_count, new_start, new_count, context =
        line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@ ?(.*)$")
    if not old_start then
        return nil
    end
    return {
        context = context,
        lines = {},
    }, {
        old_number = tonumber(old_start),
        new_number = tonumber(new_start),
        old_left = tonumber(old_count) or 1,
        new_left = tonumber(new_count) or 1,
    }
end

local function advance(position, side)
    local number = position[side .. "_number"]
    position[side .. "_number"] = number + 1
    position[side .. "_left"] = position[side .. "_left"] - 1
    return number
end

local function read_hunk_line(file, hunk, position, line)
    local marker, text = line:sub(1, 1), line:sub(2)
    local entry = { text = text }
    if marker == "-" then
        entry.kind = "removed"
        entry.number = advance(position, "old")
        file.removed = file.removed + 1
    elseif marker == "+" then
        entry.kind = "added"
        entry.number = advance(position, "new")
        file.added = file.added + 1
    else
        entry.kind = "same"
        advance(position, "old")
        entry.number = advance(position, "new")
    end
    hunk.lines[#hunk.lines + 1] = entry
end

local function is_inside_hunk(position)
    return position ~= nil
        and (position.old_left > 0 or position.new_left > 0)
end

-- =============================================================================
-- Public API
-- =============================================================================

--- Parse `git diff` text into files with path, state, added, removed and
--- hunks. Text that was cut off gives the files and lines read so far.
function M.parse_diff(text)
    local files = {}
    local file, hunk, position
    for line in text:gmatch("([^\n]*)\n") do
        if is_inside_hunk(position) and line:sub(1, 1) ~= "\\" then
            -- Checked first: changed text may look like a header.
            read_hunk_line(file, hunk, position, line)
        elseif line:match("^diff %-%-git ") then
            file = {
                path = parse_header_path(line:sub(#"diff --git " + 1)),
                state = "modified",
                added = 0,
                removed = 0,
                hunks = {},
            }
            hunk, position = nil, nil
            files[#files + 1] = file
        elseif line:sub(1, 1) == "\\" and hunk then
            hunk.lines[#hunk.lines + 1] = {
                kind = "note",
                text = line:sub(3),
            }
        elseif line:match("^@@ ") and file then
            hunk, position = parse_hunk_header(line)
            file.hunks[#file.hunks + 1] = hunk
        elseif file then
            read_header_line(file, line)
        end
    end
    return files
end

--- Report whether `id` is a full commit id, never an option or a name.
function M.is_commit_id(id)
    return type(id) == "string"
        and id:match("^%x+$") ~= nil
        and (#id == SHA1_LENGTH or #id == SHA256_LENGTH)
end

--- Parse COMMIT_FORMAT records, each ended by a NUL, into commits.
function M.parse_commits(text)
    local commits = {}
    for id, time, author, subject, body in text:gmatch(COMMIT_PATTERN) do
        commits[#commits + 1] = {
            id = id,
            time = tonumber(time),
            author = author,
            subject = subject,
            body = body:gsub("%s+$", ""),
        }
    end
    return commits
end

--- Split NUL-separated names, keeping at most MAX_NEW_FILES of them.
local function parse_new_files(output)
    local names = {}
    for name in output:gmatch("%Z+") do
        if #names == MAX_NEW_FILES then
            return names, true
        end
        names[#names + 1] = name
    end
    return names, false
end

--- Join `leading`, the diff format options and `trailing` into one list.
local function build_diff_args(leading, trailing)
    local git_args = {}
    for _, group in ipairs({ leading, DIFF_FORMAT_ARGS, trailing }) do
        for _, argument in ipairs(group) do
            git_args[#git_args + 1] = argument
        end
    end
    return git_args
end

local function classify_commit_error(err)
    for _, message in ipairs(MISSING_COMMIT_MESSAGES) do
        if err:find(message, 1, true) then
            return "no such commit", HTTP_NOT_FOUND
        end
    end
    return err, HTTP_SERVER_ERROR
end

--- Turn `git show` output into the commit and its changed files.
local function parse_shown_commit(output, is_cut_off)
    local header_end = select(2, output:find(COMMIT_PATTERN))
    if not header_end then
        return nil, "parse git show: unexpected output", HTTP_SERVER_ERROR
    end
    return {
        detail = M.parse_commits(output:sub(1, header_end))[1],
        files = M.parse_diff(output:sub(header_end + 1)),
        is_cut_off = is_cut_off == true,
    }
end

local function add_new_files(git, repo, view, callback)
    git(repo, NEW_FILES_ARGS, function(output, err)
        if not output then
            callback(nil, err, HTTP_SERVER_ERROR)
            return
        end
        view.new_files, view.has_more_new_files = parse_new_files(output)
        callback(view)
    end)
end

--- Load staged and unstaged changes together, compared with `commit`.
--- Files git does not track yet are only named.
local function load_uncommitted(git, repo, commit, callback)
    local git_args = build_diff_args({ "diff" }, { commit, "--" })
    git(repo, git_args, function(output, err, is_cut_off)
        if not output then
            callback(nil, err, HTTP_SERVER_ERROR)
            return
        end
        add_new_files(git, repo, {
            files = M.parse_diff(output),
            is_cut_off = is_cut_off == true,
        }, callback)
    end)
end

--- Load the newest commits of `commit` missing from the upstream branch
--- in `status`. Without an upstream the list is empty.
local function load_unpushed(git, repo, status, callback)
    if not status.upstream or status.upstream_gone then
        callback({ commits = {} })
        return
    end
    local git_args = {
        "log",
        "--no-show-signature",
        "--max-count=" .. MAX_COMMITS,
        COMMIT_FORMAT,
        "@{upstream}.." .. status.oid,
        "--",
    }
    git(repo, git_args, function(output, err)
        if not output then
            callback(nil, err, HTTP_SERVER_ERROR)
            return
        end
        callback({
            commits = M.parse_commits(output),
            upstream = status.upstream,
        })
    end)
end

--- Load one commit and its diff. A merge is compared with the branch it
--- was merged into.
local function load_commit(git, repo, id, callback)
    if not M.is_commit_id(id) then
        callback(nil, "invalid commit id", HTTP_BAD_REQUEST)
        return
    end
    local git_args = build_diff_args({
        "show",
        "--no-show-signature",
        "--no-notes",
        "--diff-merges=first-parent",
        COMMIT_FORMAT,
    }, { id .. "^{commit}", "--" })
    git(repo, git_args, function(output, err, is_cut_off)
        if not output then
            callback(nil, classify_commit_error(err))
            return
        end
        callback(parse_shown_commit(output, is_cut_off))
    end)
end

--- Create the changes reader on top of `run_git` (see scanner.run_git).
--- Its functions call `callback(view)` or `callback(nil, err, http_status)`.
function M.new(run_git, timeout_seconds)
    local limits = { timeout = timeout_seconds, max_bytes = MAX_DIFF_BYTES }
    local function git(repo, git_args, callback)
        run_git(repo, git_args, limits, callback)
    end

    return {
        uncommitted = function(...)
            load_uncommitted(git, ...)
        end,
        unpushed = function(...)
            load_unpushed(git, ...)
        end,
        commit = function(...)
            load_commit(git, ...)
        end,
    }
end

return M
