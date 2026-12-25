-- =============================================================================
-- gitglance - Changes
--
-- Runs `git diff` and turns its text into tables for the changes page. The
-- repo's own configuration may not change the format or start a diff
-- program.
-- =============================================================================

local MAX_DIFF_BYTES = 1024 * 1024
local MAX_NEW_FILES = 500
local HTTP_SERVER_ERROR = 500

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

local function build_arguments(command, format_args, last)
    local git_args = { command }
    for _, argument in ipairs(format_args) do
        git_args[#git_args + 1] = argument
    end
    git_args[#git_args + 1] = last
    return git_args
end

--- Create the changes reader on top of `run_git` (see scanner.run_git).
--- Its functions call `callback(view)` or `callback(nil, err, http_status)`.
function M.new(run_git, timeout_seconds)
    local limits = { timeout = timeout_seconds, max_bytes = MAX_DIFF_BYTES }
    local reader = {}

    local function add_new_files(repo, view, callback)
        run_git(repo, NEW_FILES_ARGS, limits, function(output, err)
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
    function reader.uncommitted(repo, commit, callback)
        local git_args = build_arguments("diff", DIFF_FORMAT_ARGS, commit)
        git_args[#git_args + 1] = "--"
        run_git(repo, git_args, limits, function(output, err, is_cut_off)
            if not output then
                callback(nil, err, HTTP_SERVER_ERROR)
                return
            end
            add_new_files(repo, {
                files = M.parse_diff(output),
                is_cut_off = is_cut_off == true,
            }, callback)
        end)
    end

    return reader
end

return M
