-- =============================================================================
-- gitglance - Source Browser
--
-- Lists folders and reads files of one commit through git. Nothing is read
-- from the work tree, so ignored files, local edits and anything outside
-- the repository stay out of reach.
-- =============================================================================

local lua_highlight = require("../lua_highlight")

local MAX_FILE_BYTES = 1024 * 1024
-- Highlighting blocks the event loop, so long files stay plain.
local MAX_HIGHLIGHT_BYTES = 256 * 1024
-- Git also looks for a NUL in the first 8000 bytes to detect binary files.
local BINARY_CHECK_BYTES = 8000

local HTTP_BAD_REQUEST = 400
local HTTP_NOT_FOUND = 404
local HTTP_SERVER_ERROR = 500

local SYMLINK_MODE = "120000"
local KIND_BY_TYPE = {
    blob = "file",
    commit = "submodule",
    tree = "folder",
}

--- Git messages meaning that a path is not a folder in the commit.
local MISSING_FOLDER_MESSAGES = {
    "Not a valid object name",
    "not a tree object",
}

local M = {}

-- =============================================================================
-- Paths & Parsing
-- =============================================================================

--- Report whether `path` is a plain relative path. The empty string means
--- the top folder.
function M.is_safe_path(path)
    if path == "" then
        return true
    end
    if path:find("%z") then
        return false
    end
    for segment in (path .. "/"):gmatch("([^/]*)/") do
        if segment == "" or segment == "." or segment == ".." then
            return false
        end
    end
    return true
end

local function split_path(path)
    local folder, name = path:match("^(.*)/([^/]+)$")
    if folder then
        return folder, name
    end
    return "", path
end

local function comes_before(left, right)
    local left_is_folder = left.kind == "folder"
    if left_is_folder ~= (right.kind == "folder") then
        return left_is_folder
    end
    local left_name, right_name = left.name:lower(), right.name:lower()
    if left_name ~= right_name then
        return left_name < right_name
    end
    return left.name < right.name
end

--- Parse `git ls-tree -l -z` output into { name, kind, oid, size } entries,
--- folders first. Returns nil, err on an unexpected record.
function M.parse_tree(text)
    local entries = {}
    for record in text:gmatch("%Z+") do
        local mode, object_type, oid, size, name =
            record:match("^(%d+) (%a+) (%x+) +(%S+)\t(.+)$")
        if not mode then
            return nil, "parse git ls-tree: unexpected record: " .. record
        end
        local kind = KIND_BY_TYPE[object_type]
        if mode == SYMLINK_MODE then
            kind = "link"
        end
        entries[#entries + 1] = {
            name = name,
            kind = kind,
            oid = oid,
            size = tonumber(size),
        }
    end
    table.sort(entries, comes_before)
    return entries
end

--- Split text into lines without their LF or CRLF endings.
function M.split_lines(text)
    if text ~= "" and text:sub(-1) ~= "\n" then
        text = text .. "\n"
    end
    local lines = {}
    for line in text:gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line:gsub("\r$", "")
    end
    return lines
end

-- =============================================================================
-- File Contents
-- =============================================================================

--- Turn highlighter spans into compact { kind, text } pairs per line.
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

local function describe_file(entry, content)
    local file = { size = entry.size }
    if entry.kind == "link" then
        file.notice = "Symbolic link to " .. content
    elseif content:sub(1, BINARY_CHECK_BYTES):find("%z") then
        file.notice = "Binary file, not shown."
    else
        file.lines = M.split_lines(content)
        if entry.name:match("%.lua$") and #content <= MAX_HIGHLIGHT_BYTES then
            file.lines = highlight_lua(file.lines)
        end
    end
    return file
end

--- Explain why an entry is not read at all, or return nil.
local function find_skip_notice(entry)
    if entry.kind == "submodule" then
        return "This is a submodule, a link to another repository."
    end
    if entry.size > MAX_FILE_BYTES then
        return "File is too large to show (limit 1 MB)."
    end
end

local function find_entry(entries, name)
    for _, entry in ipairs(entries) do
        if entry.name == name and entry.kind ~= "folder" then
            return entry
        end
    end
end

-- =============================================================================
-- Public API
-- =============================================================================

local function classify_folder_error(err)
    for _, message in ipairs(MISSING_FOLDER_MESSAGES) do
        if err:find(message, 1, true) then
            return "no such folder in this commit", HTTP_NOT_FOUND
        end
    end
    return err, HTTP_SERVER_ERROR
end

--- List `path` at `commit`; `git(repo, git_args, callback)` runs git.
local function list_folder(git, repo, commit, path, callback)
    if not M.is_safe_path(path) then
        callback(nil, "invalid path", HTTP_BAD_REQUEST)
        return
    end
    local git_args = { "ls-tree", "-l", "-z", commit .. ":" .. path }
    git(repo, git_args, function(output, git_err)
        if not output then
            callback(nil, classify_folder_error(git_err))
            return
        end
        local entries, err = M.parse_tree(output)
        callback(entries, err, HTTP_SERVER_ERROR)
    end)
end

local function read_entry(git, repo, entry, callback)
    local notice = find_skip_notice(entry)
    if notice then
        callback({ size = entry.size, notice = notice })
        return
    end
    git(repo, { "cat-file", "blob", entry.oid }, function(content, err)
        if not content then
            callback(nil, err, HTTP_SERVER_ERROR)
            return
        end
        callback(describe_file(entry, content))
    end)
end

--- Read the file at `path`, looking it up in its folder's listing first to
--- learn its type and size.
local function read_file(git, repo, commit, path, callback)
    if path == "" or not M.is_safe_path(path) then
        callback(nil, "invalid path", HTTP_BAD_REQUEST)
        return
    end
    local folder, name = split_path(path)
    list_folder(git, repo, commit, folder, function(entries, err, code)
        if not entries then
            callback(nil, err, code)
            return
        end
        local entry = find_entry(entries, name)
        if not entry then
            callback(nil, "no such file in this commit", HTTP_NOT_FOUND)
            return
        end
        read_entry(git, repo, entry, callback)
    end)
end

--- Create a browser on top of `run_git` (see scanner.run_git).
--- Its `folder` and `file` functions take the repo folder, a commit id and
--- a path, then call `callback(result)` or `callback(nil, err, http_status)`.
function M.new(run_git, timeout_seconds)
    local function git(repo, git_args, callback)
        run_git(repo, git_args, { timeout = timeout_seconds }, callback)
    end

    return {
        folder = function(...)
            list_folder(git, ...)
        end,
        file = function(...)
            read_file(git, ...)
        end,
    }
end

return M
