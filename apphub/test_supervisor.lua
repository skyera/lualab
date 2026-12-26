--------------------------------------------------------------------------------
-- Tests the App Hub's app list and its supervisor, with small real programs
-- on free ports.
--
-- Run from the repository root: luvit apphub/test_supervisor.lua
--------------------------------------------------------------------------------

local uv = require("uv")
local APPS = require("./apps")
local Supervisor = require("./supervisor")

local WAIT_TIMEOUT_MS = 8000
local POLL_MS = 20

-- Programs for `luvit <file> <port>`.
local LISTEN = [[
    local port = tonumber(args[2])
    require("net").createServer(function() end):listen(port, "127.0.0.1")
    print("\27[32mlistening\27[0m on " .. port)
]]
local FAIL = [[
    io.stderr:write("cannot find the thing\n")
    os.exit(3)
]]
local IGNORE_SIGTERM = LISTEN .. [[
    require("uv").new_signal():start("sigterm", function() end)
]]

local created_files = {}

-- =============================================================================
-- Helpers
-- =============================================================================

--- Runs `step`, which gets a callback, and returns what the callback gets.
local function await(step)
    local thread = coroutine.running()
    local results
    step(function(...)
        results = { ... }
        if coroutine.status(thread) == "suspended" then
            assert(coroutine.resume(thread))
        end
    end)
    if not results then
        coroutine.yield()
    end
    return unpack(results)
end

local function sleep(milliseconds)
    await(function(callback)
        local timer = uv.new_timer()
        timer:start(milliseconds, 0, function()
            timer:close()
            callback()
        end)
    end)
end

local function find_free_port()
    local socket = uv.new_tcp()
    socket:bind("127.0.0.1", 0)
    local port = socket:getsockname().port
    socket:close()
    return port
end

local function write_program(source)
    local base_name = os.tmpname()
    local file_name = base_name .. ".lua" -- luvit runs no other files
    local file = assert(io.open(file_name, "w"))
    file:write(source)
    file:close()
    table.insert(created_files, base_name)
    table.insert(created_files, file_name)
    return file_name
end

--- Returns a supervisor with one program "app", and the program's port.
local function create_supervisor(source)
    local port = find_free_port()
    local supervisor = Supervisor.new({
        command = uv.exepath(), folder = uv.cwd(),
    })
    supervisor:add("app", port, { write_program(source), tostring(port) })
    return supervisor, port
end

local function start(supervisor)
    return await(function(callback)
        supervisor:start("app", callback)
    end)
end

local function read_state(supervisor)
    await(function(callback)
        supervisor:refresh(callback)
    end)
    return supervisor:get("app").state
end

local function wait_for_state(supervisor, wanted)
    local deadline = uv.now() + WAIT_TIMEOUT_MS
    local state = read_state(supervisor)
    while state ~= wanted do
        if uv.now() > deadline then
            error("state is " .. state .. ", not " .. wanted, 2)
        end
        sleep(POLL_MS)
        state = read_state(supervisor)
    end
end

local function assert_equal(actual, expected, what)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", what,
            tostring(expected), tostring(actual)), 2)
    end
end

-- =============================================================================
-- Tests
-- =============================================================================

local function test_app_list()
    local seen = {}
    local readme = assert(io.open("README.md", "r"))
    local readme_text = readme:read("*a")
    readme:close()
    for _, app in ipairs(APPS) do
        assert(not seen[app.id] and not seen[app.port], "twice: " .. app.id)
        seen[app.id], seen[app.port] = true, true
        assert(uv.fs_stat(app.arguments[1]), "no script for " .. app.id)
        assert(readme_text:find("| " .. app.port .. " |", 1, true),
            "README.md has another port for " .. app.id)
    end
end

local function test_start_and_stop()
    local supervisor = create_supervisor(LISTEN)
    assert_equal(read_state(supervisor), "stopped", "at first")
    assert_equal(start(supervisor), true, "start")
    wait_for_state(supervisor, "running")
    local lines = supervisor:get("app").lines
    assert(lines[1]:match("^listening on %d+$"), "output without colors")

    local ok, err = start(supervisor)
    assert_equal(ok, nil, "second start")
    assert_equal(err, "it is already running", "error")

    assert_equal(supervisor:stop("app"), true, "stop")
    wait_for_state(supervisor, "stopped")
    assert_equal(supervisor:get("app").pid, nil, "PID")
end

local function test_double_start()
    local supervisor = create_supervisor(LISTEN)
    local second_error
    assert(await(function(callback)
        supervisor:start("app", callback)
        supervisor:start("app", function(_, err)
            second_error = err
        end)
    end))
    assert_equal(second_error, "it is already starting", "second click")
    supervisor:stop("app")
    wait_for_state(supervisor, "stopped")
end

local function test_failing_program()
    local supervisor = create_supervisor(FAIL)
    assert(start(supervisor))
    wait_for_state(supervisor, "failed")
    sleep(100) -- the last output may arrive after the exit
    local text = table.concat(supervisor:get("app").lines, "\n")
    assert(text:find("cannot find the thing", 1, true), "its message: " .. text)
    assert_equal(supervisor:get("app").failure, "ended with status 3", "why")
end

local function test_missing_command()
    local supervisor = create_supervisor(LISTEN)
    supervisor.command = "/no/such/program"
    local ok, err = start(supervisor)
    assert_equal(ok, nil, "start")
    assert(err:find("/no/such/program", 1, true), err)
    assert_equal(read_state(supervisor), "failed", "state")
    assert_equal(supervisor:get("app").failure, err, "failure")
end

local function test_port_used_elsewhere()
    local supervisor, port = create_supervisor(LISTEN)
    local other = uv.new_tcp()
    other:bind("127.0.0.1", port)
    other:listen(8, function() end)
    assert_equal(read_state(supervisor), "elsewhere", "state")
    local ok, err = start(supervisor)
    assert_equal(ok, nil, "start")
    assert(err:find("already in use", 1, true), err)
    ok, err = supervisor:stop("app")
    assert_equal(ok, nil, "stop")
    assert_equal(err, "it was not started here", "error")
    other:close()
    wait_for_state(supervisor, "stopped")
end

local function test_close_ends_stubborn_program()
    local supervisor = create_supervisor(IGNORE_SIGTERM)
    assert(start(supervisor))
    wait_for_state(supervisor, "running")
    sleep(200) -- until it ignores the signal
    local pid = supervisor:get("app").pid
    await(function(callback)
        supervisor:close(callback)
    end)
    assert(not uv.kill(pid, 0), "the program must be gone")
end

local TESTS = {
    { "app list", test_app_list },
    { "start and stop", test_start_and_stop },
    { "double start", test_double_start },
    { "failing program", test_failing_program },
    { "missing command", test_missing_command },
    { "port used elsewhere", test_port_used_elsewhere },
    { "stubborn program", test_close_ends_stubborn_program },
}

coroutine.wrap(function()
    local failure_count = 0
    for _, entry in ipairs(TESTS) do
        local ok, err = pcall(entry[2])
        print((ok and "PASS " or "FAIL ") .. entry[1]
            .. (ok and "" or ": " .. tostring(err)))
        failure_count = failure_count + (ok and 0 or 1)
    end
    for _, file_name in ipairs(created_files) do
        os.remove(file_name)
    end
    os.exit(failure_count == 0 and 0 or 1)
end)()
