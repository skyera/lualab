-- =============================================================================
-- gitglance - Repository Scanner
--
-- Finds git work trees below a set of roots and inspects each one with a
-- bounded number of git processes. Read-only: it never fetches, and git is
-- told not to refresh the index.
-- =============================================================================

local uv = require("uv")

local status_mod = require("./status")

local MAX_PARALLEL_REPOS = 8
local MS_PER_SECOND = 1000
local NS_PER_MS = 1e6

--- Folders that are large and never hold the user's own repositories.
local SKIPPED_FOLDERS = {
    [".cache"] = true,
    [".git"] = true,
    [".venv"] = true,
    ["__pycache__"] = true,
    ["node_modules"] = true,
}

--- Set by git while it runs hooks; they would redirect every command.
local REDIRECTING_VARIABLES = {
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_PREFIX",
}

local STATUS_ARGS = {
    "status",
    "--porcelain=v2",
    "--branch",
    "--show-stash",
}

-- log.showSignature in a repo's config would start its gpg.program.
local LOG_ARGS = { "log", "-1", "--no-show-signature", "--format=%ct %s" }

local M = {}

-- =============================================================================
-- Running Git
-- =============================================================================

local function parent_folder(folder)
    return folder:match("^(.*)[/\\][^/\\]+$") or folder
end

--- Return the last part of a folder path.
function M.base_name(folder)
    return folder:match("([^/\\]+)[/\\]*$") or folder
end

--- Build the child environment for `folder` as a list of "NAME=value".
local function build_environment(folder)
    local variables = uv.os_environ()
    for _, name in ipairs(REDIRECTING_VARIABLES) do
        variables[name] = nil
    end
    variables.GIT_OPTIONAL_LOCKS = "0"
    variables.GIT_TERMINAL_PROMPT = "0"
    -- Partial clones would otherwise download missing files on demand.
    variables.GIT_NO_LAZY_FETCH = "1"
    variables.LC_ALL = "C"
    -- Without a ceiling, a broken .git makes git report the parent repo.
    variables.GIT_CEILING_DIRECTORIES = parent_folder(folder)

    local list = {}
    for name, value in pairs(variables) do
        list[#list + 1] = name .. "=" .. value
    end
    return list
end

local function build_arguments(folder, git_args)
    -- core.fsmonitor may name a program; a scanned repo must not run it.
    local arguments = { "-C", folder, "-c", "core.fsmonitor=false" }
    for _, argument in ipairs(git_args) do
        arguments[#arguments + 1] = argument
    end
    return arguments
end

local function close_handle(handle)
    if handle and not handle:is_closing() then
        handle:close()
    end
end

--- Collect what `pipe` sends into `buffer.chunks`, then call `on_end`.
--- `buffer.on_full` runs once more than `buffer.max_bytes` have arrived.
local function collect_output(pipe, buffer, on_end)
    pipe:read_start(function(err, chunk)
        if chunk then
            buffer.chunks[#buffer.chunks + 1] = chunk
            buffer.size = buffer.size + #chunk
            if buffer.max_bytes and buffer.size > buffer.max_bytes then
                buffer.on_full()
            end
            return
        end
        if err then
            buffer.chunks[#buffer.chunks + 1] = "read error: " .. tostring(err)
        end
        close_handle(pipe)
        on_end()
    end)
end

local function describe_failure(command, exit_code, stderr_text)
    local detail = stderr_text:match("[^\r\n]+")
        or "exit code " .. tostring(exit_code)
    return string.format("git %s failed: %s", command, detail)
end

--- Return a function that closes `handles` and passes its arguments to
--- `callback`, but only the first time it is called.
local function create_finisher(handles, callback)
    local finished = false
    return function(...)
        if finished then
            return
        end
        finished = true
        for _, handle in ipairs(handles) do
            close_handle(handle)
        end
        callback(...)
    end
end

--- Start git with its output on the given pipes. `on_exit(code)` runs after
--- the process handle is closed. Returns the process, or nil, err.
local function spawn_git(folder, git_args, stdout, stderr, on_exit)
    local process, err
    process, err = uv.spawn("git", {
        args = build_arguments(folder, git_args),
        env = build_environment(folder),
        stdio = { nil, stdout, stderr },
        hide = true,
    }, function(code)
        close_handle(process)
        on_exit(code)
    end)
    return process, err
end

--- Run git in `folder` and call `callback(output)` or `callback(nil, err)`
--- exactly once. Git is killed after `limits.timeout` seconds, or after
--- `limits.max_bytes` (optional) of output; the latter calls
--- `callback(partial_output, nil, true)`.
function M.run_git(folder, git_args, limits, callback)
    local stdout, stderr = uv.new_pipe(false), uv.new_pipe(false)
    local timer = uv.new_timer()
    local finish = create_finisher({ stdout, stderr, timer }, callback)
    local output = { chunks = {}, size = 0, max_bytes = limits.max_bytes }
    local errors = { chunks = {}, size = 0 }
    local pending, exit_code = 3, nil

    -- Runs for the exit and for the end of each pipe, in any order.
    local function complete_one()
        pending = pending - 1
        if pending > 0 then
            return
        end
        if exit_code == 0 then
            finish(table.concat(output.chunks))
            return
        end
        local err_text = table.concat(errors.chunks)
        finish(nil, describe_failure(git_args[1], exit_code, err_text))
    end

    local process, spawn_err = spawn_git(folder, git_args, stdout, stderr,
        function(code)
            exit_code = code
            complete_one()
        end)
    if not process then
        finish(nil, "start git: " .. tostring(spawn_err))
        return
    end

    -- Finish at once: a grandchild may keep the pipes open after the kill.
    local function stop_git(...)
        process:kill("sigkill")
        finish(...)
    end
    function output.on_full()
        local text = table.concat(output.chunks)
        stop_git(text:sub(1, limits.max_bytes), nil, true)
    end
    collect_output(stdout, output, complete_one)
    collect_output(stderr, errors, complete_one)
    timer:start(limits.timeout * MS_PER_SECOND, 0, function()
        stop_git(nil, string.format(
            "git %s timed out after %d s", git_args[1], limits.timeout))
    end)
end

-- =============================================================================
-- Finding Repositories
-- =============================================================================

--- Report whether `folder/.git` is a submodule link. The parent repo's own
--- status already covers submodules.
local function is_submodule(folder)
    local file = io.open(folder .. "/.git", "rb")
    -- Opening a folder succeeds on Linux, but reading it returns nil.
    local content = file and file:read("*l")
    if file then
        file:close()
    end
    return content ~= nil and content:find("[/\\]modules[/\\]") ~= nil
end

local function join_path(folder, name)
    if folder:match("[/\\]$") then
        return folder .. name
    end
    return folder .. "/" .. name
end

--- Some filesystems do not report entry types; ask for those.
local function resolve_type(path, kind)
    if kind and kind ~= "unknown" then
        return kind
    end
    local info = uv.fs_lstat(path)
    return info and info.type
end

--- List `request` (a finished fs_scandir) as has_git, subfolder paths.
--- Links are not followed, so link cycles cannot trap the search.
local function read_entries(folder, request)
    local has_git, subfolders = false, {}
    while true do
        local name, kind = uv.fs_scandir_next(request)
        if not name then
            return has_git, subfolders
        end
        local path = join_path(folder, name)
        if name == ".git" then
            has_git = true
        elseif not SKIPPED_FOLDERS[name]
            and resolve_type(path, kind) == "directory" then
            subfolders[#subfolders + 1] = path
        end
    end
end

--- Find work trees at most `max_depth` levels below each root and call
--- `callback(sorted_paths, warnings)`. A found repo is not searched further
--- unless it is itself a root.
function M.find_repos(roots, max_depth, callback)
    local seen, repos, warnings = {}, {}, {}
    local pending = #roots
    local visit

    local function finish_one()
        pending = pending - 1
        if pending == 0 then
            table.sort(repos)
            callback(repos, warnings)
        end
    end

    local function handle_listing(folder, depth, request)
        local has_git, subfolders = read_entries(folder, request)
        if has_git and not seen[folder] and not is_submodule(folder) then
            seen[folder] = true
            repos[#repos + 1] = folder
        end
        if depth >= max_depth or (has_git and depth > 0) then
            return
        end
        for _, subfolder in ipairs(subfolders) do
            pending = pending + 1
            visit(subfolder, depth + 1)
        end
    end

    visit = function(folder, depth)
        uv.fs_scandir(folder, function(err, request)
            if err then
                warnings[#warnings + 1] =
                    "cannot read " .. folder .. ": " .. tostring(err)
            else
                handle_listing(folder, depth, request)
            end
            finish_one()
        end)
    end

    for _, root in ipairs(roots) do
        visit(root, 0)
    end
end

-- =============================================================================
-- Inspecting Repositories
-- =============================================================================

local function mark_failed(repo, err)
    repo.error = err
    repo.attention = true
end

local function load_last_commit(repo, timeout_seconds, callback)
    local limits = { timeout = timeout_seconds }
    M.run_git(repo.path, LOG_ARGS, limits, function(output, err)
        local commit
        if output then
            commit, err = status_mod.parse_commit(output)
        end
        if commit then
            repo.commit = commit
        else
            mark_failed(repo, err)
        end
        callback(repo)
    end)
end

--- Read the status of one work tree and call `callback(status)` or
--- `callback(nil, err)`.
function M.read_status(path, timeout_seconds, callback)
    local limits = { timeout = timeout_seconds }
    M.run_git(path, STATUS_ARGS, limits, function(output, err)
        if not output then
            callback(nil, err)
            return
        end
        callback(status_mod.parse(output))
    end)
end

--- Read the state of one work tree and call `callback(repo)`. A failure is
--- stored in `repo.error`, so one broken repo never hides the others.
function M.inspect_repo(path, timeout_seconds, callback)
    local repo = { name = M.base_name(path), path = path, attention = false }
    M.read_status(path, timeout_seconds, function(status, err)
        if not status then
            mark_failed(repo, err)
            callback(repo)
            return
        end
        repo.status = status
        repo.dirty = status_mod.is_dirty(status)
        repo.attention = status_mod.needs_attention(status)
        if status.unborn then
            callback(repo)
            return
        end
        load_last_commit(repo, timeout_seconds, callback)
    end)
end

local function comes_before(left, right)
    if left.attention ~= right.attention then
        return left.attention
    end
    local left_name, right_name = left.name:lower(), right.name:lower()
    if left_name ~= right_name then
        return left_name < right_name
    end
    return left.path < right.path
end

--- Inspect every path, MAX_PARALLEL_REPOS at a time, then call
--- `callback(repos)` with the ones needing attention first.
local function inspect_all(paths, timeout_seconds, callback)
    local repos, next_index = {}, 1

    local function start_next()
        local path = paths[next_index]
        if not path then
            return
        end
        next_index = next_index + 1
        M.inspect_repo(path, timeout_seconds, function(repo)
            repos[#repos + 1] = repo
            if #repos == #paths then
                table.sort(repos, comes_before)
                callback(repos)
                return
            end
            start_next()
        end)
    end

    if #paths == 0 then
        callback(repos)
        return
    end
    for _ = 1, math.min(MAX_PARALLEL_REPOS, #paths) do
        start_next()
    end
end

--- Create a function `scan(callback)` over `options` (roots, depth,
--- timeout). Calls made while a scan runs share its result.
function M.new(options)
    local waiting = nil

    local function deliver(result)
        local callbacks = waiting
        waiting = nil
        for _, callback in ipairs(callbacks) do
            callback(result)
        end
    end

    return function(callback)
        if waiting then
            waiting[#waiting + 1] = callback
            return
        end
        waiting = { callback }
        local started = uv.hrtime()
        M.find_repos(options.roots, options.depth, function(paths, warnings)
            inspect_all(paths, options.timeout, function(repos)
                deliver({
                    scanned_at = os.time(),
                    duration_ms = math.floor(
                        (uv.hrtime() - started) / NS_PER_MS
                    ),
                    roots = options.roots,
                    repos = repos,
                    warnings = warnings,
                })
            end)
        end)
    end
end

return M
