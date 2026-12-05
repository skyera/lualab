-- =============================================================================
-- Tests for sysmon_live/server.lua: CLI options, SSE framing, history
-- buffer, sampling errors, and the HTTP routes on an ephemeral port.
--
-- Run: luvit sysmon_live/test_server.lua
-- =============================================================================

local json = require("json")
local net = require("net")
local uv = require("uv")

local logger_mod = require("../pixel_live/logger")
local server_mod = require("./server")

local TEST_TIMEOUT_MS = 5000
local LOOPBACK = "127.0.0.1"

-- =============================================================================
-- Helpers
-- =============================================================================

local function quiet_logger()
    local lines = {}
    local log = logger_mod.new({
        writer = function(line)
            lines[#lines + 1] = line
        end,
    })
    return log, lines
end

--- Fake sampler that returns the queued results in order, then repeats the
--- last one. Each result is { snapshot } or { nil, err }.
local function fake_sampler(results)
    local index = 0
    return {
        sample = function()
            index = math.min(index + 1, #results)
            return results[index][1], results[index][2]
        end,
    }
end

local function snapshot(cpu)
    return { host = "test-host", cpu = cpu, cores = 2, disks = {} }
end

local function new_state(results, history_size)
    local log, lines = quiet_logger()
    local server, state = server_mod.create_server({
        sampler = fake_sampler(results),
        logger = log,
        history_size = history_size,
    })
    return server, state, lines
end

local function contains(text, needle)
    return text:find(needle, 1, true) ~= nil
end

-- =============================================================================
-- Sync Tests
-- =============================================================================

local function test_parse_options_defaults()
    local options = assert(server_mod.parse_options({}, nil))
    assert(options.host == "127.0.0.1")
    assert(options.port == 8400)
    assert(options.interval_ms == 1000)
    assert(options.verbose == false)
end

local function test_parse_options_flags()
    local options = assert(server_mod.parse_options({
        "--public", "--port", "0", "--interval", "500", "-v",
    }, nil))
    assert(options.host == "0.0.0.0")
    assert(options.port == 0)
    assert(options.interval_ms == 500)
    assert(options.verbose == true)
end

local function test_parse_options_env_port()
    local options = assert(server_mod.parse_options({}, "9123"))
    assert(options.port == 9123)
end

local function test_parse_options_rejects_bad_values()
    local cases = {
        { { "--port", "70000" }, "invalid port" },
        { { "--interval", "10" }, "invalid interval" },
        { { "--interval", "abc" }, "invalid interval" },
        { { "--host" }, "--host requires" },
        { { "--bogus" }, "unknown option" },
    }
    for _, case in ipairs(cases) do
        local options, err = server_mod.parse_options(case[1], nil)
        assert(options == nil, case[2])
        assert(contains(err, case[2]), err)
    end
    local _, env_err = server_mod.parse_options({}, "nope")
    assert(contains(env_err, "PORT env"), env_err)
end

local function test_format_sse_event_named_and_default()
    assert(server_mod.format_sse_event(nil, { a = 1 }) == 'data: {"a":1}\n\n')
    local named = server_mod.format_sse_event("history", {})
    assert(named == "event: history\ndata: []\n\n", named)
end

local function test_sample_once_bounds_history()
    local _, state = new_state({
        { snapshot(1) }, { snapshot(2) }, { snapshot(3) },
    }, 2)
    for _ = 1, 3 do
        assert(server_mod.sample_once(state))
    end
    assert(#state.history == 2)
    assert(state.history[1].cpu == 2)
    assert(state.history[2].cpu == 3)
    assert(state.latest.cpu == 3)
end

local function test_sample_once_logs_repeated_error_once()
    local _, state, lines = new_state({ { nil, "open /proc/stat: denied" } })
    assert(server_mod.sample_once(state) == nil)
    assert(server_mod.sample_once(state) == nil)
    assert(state.metrics.sample_errors == 2)
    assert(state.last_error == "open /proc/stat: denied")
    local warnings = 0
    for _, line in ipairs(lines) do
        if contains(line, "open /proc/stat: denied") then
            warnings = warnings + 1
        end
    end
    assert(warnings == 1, "warnings " .. warnings)
end

local function test_sample_once_clears_error_after_recovery()
    local _, state = new_state({ { nil, "boom" }, { snapshot(5) } })
    server_mod.sample_once(state)
    assert(server_mod.sample_once(state))
    assert(state.last_error == nil)
end

-- =============================================================================
-- Async Tests (real server on an ephemeral port)
-- =============================================================================

--- Run `fn` and report a raised error to `done`, because errors raised in
--- libuv callbacks would otherwise escape the test runner.
local function guard(done, fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then
            done(false, err)
        end
    end
end

local function with_server(results, done, on_ready)
    local server, state = new_state(results)
    server:listen(0, LOOPBACK, guard(done, function()
        local port = assert(server:address()).port
        on_ready(port, state, function(ok, err)
            server:close()
            done(ok, err)
        end)
    end))
end

--- Send one raw HTTP request; call `on_data(all_text_so_far, socket)` for
--- every chunk until it returns true or the peer closes.
local function raw_request(port, request, done, on_data)
    local received = {}
    local socket
    socket = net.createConnection(port, LOOPBACK, function()
        socket:write(request)
    end)
    socket:on("data", guard(done, function(chunk)
        received[#received + 1] = chunk
        if on_data(table.concat(received), socket) then
            socket:destroy()
        end
    end))
    socket:on("error", function(err)
        done(false, "socket: " .. tostring(err))
    end)
end

local function get_request(request_path)
    return "GET " .. request_path .. " HTTP/1.1\r\nHost: test\r\n"
        .. "Connection: close\r\n\r\n"
end

local function body_of(response)
    return response:match("\r\n\r\n(.*)$")
end

local function test_snapshot_503_before_first_sample(done)
    with_server({ { snapshot(1) } }, done, function(port, _, finish)
        raw_request(port, get_request("/api/snapshot"), finish,
            function(text)
                if not body_of(text) or body_of(text) == "" then
                    return false
                end
                assert(contains(text, "503"), text)
                assert(contains(text, "no sample yet"), text)
                finish(true)
                return true
            end)
    end)
end

local function test_snapshot_returns_latest(done)
    with_server({ { snapshot(42) } }, done, function(port, state, finish)
        server_mod.sample_once(state)
        raw_request(port, get_request("/api/snapshot"), finish,
            function(text)
                local body = body_of(text)
                if not body or body == "" then
                    return false
                end
                assert(contains(text, "200 OK"), text)
                assert(json.parse(body).cpu == 42, body)
                finish(true)
                return true
            end)
    end)
end

local function test_index_and_unknown_routes(done)
    with_server({ { snapshot(1) } }, done, function(port, _, finish)
        raw_request(port, get_request("/"), finish, function(text)
            if not contains(text, "</html>") then
                return false
            end
            assert(contains(text, "text/html"), text)
            raw_request(port, get_request("/nope"), finish, function(text2)
                if not contains(text2, "Not Found") then
                    return false
                end
                assert(contains(text2, "404"), text2)
                finish(true)
                return true
            end)
            return true
        end)
    end)
end

local function test_events_stream_history_then_live(done)
    local results = { { snapshot(10) }, { snapshot(20) } }
    with_server(results, done, function(port, state, finish)
        server_mod.sample_once(state)
        local sent_live = false
        raw_request(port, get_request("/events"), finish, function(text)
            if not sent_live and contains(text, "event: history") then
                assert(contains(text, "text/event-stream"), text)
                assert(contains(text, '"cpu":10'), text)
                sent_live = true
                server_mod.sample_once(state)
                return false
            end
            if not contains(text, '"cpu":20') then
                return false
            end
            assert(state.metrics.clients == 1)
            finish(true)
            return true
        end)
    end)
end

local function test_events_stream_reports_sample_error(done)
    local results = { { snapshot(1) }, { nil, "list disks: denied" } }
    with_server(results, done, function(port, state, finish)
        server_mod.sample_once(state)
        local subscribed = false
        raw_request(port, get_request("/events"), finish, function(text)
            if not subscribed and contains(text, "event: history") then
                subscribed = true
                server_mod.sample_once(state)
                return false
            end
            if not contains(text, "event: sample-error") then
                return false
            end
            assert(contains(text, "list disks: denied"), text)
            finish(true)
            return true
        end)
    end)
end

local function test_health_reports_counts(done)
    with_server({ { snapshot(1) } }, done, function(port, state, finish)
        server_mod.sample_once(state)
        raw_request(port, get_request("/api/health"), finish,
            function(text)
                local body = body_of(text)
                if not body or body == "" then
                    return false
                end
                local health = json.parse(body)
                assert(health.samples == 1, body)
                assert(health.clients == 0, body)
                assert(health.sample_errors == 0, body)
                finish(true)
                return true
            end)
    end)
end

-- =============================================================================
-- Runner
-- =============================================================================

local SYNC_TESTS = {
    { "parse_options defaults", test_parse_options_defaults },
    { "parse_options flags", test_parse_options_flags },
    { "parse_options env port", test_parse_options_env_port },
    { "parse_options rejects bad values",
        test_parse_options_rejects_bad_values },
    { "format_sse_event named and default",
        test_format_sse_event_named_and_default },
    { "sample_once bounds history", test_sample_once_bounds_history },
    { "sample_once logs repeated error once",
        test_sample_once_logs_repeated_error_once },
    { "sample_once clears error after recovery",
        test_sample_once_clears_error_after_recovery },
}

local ASYNC_TESTS = {
    { "snapshot 503 before first sample",
        test_snapshot_503_before_first_sample },
    { "snapshot returns latest", test_snapshot_returns_latest },
    { "index and unknown routes", test_index_and_unknown_routes },
    { "events stream history then live",
        test_events_stream_history_then_live },
    { "events stream reports sample error",
        test_events_stream_reports_sample_error },
    { "health reports counts", test_health_reports_counts },
}

local failures = 0

local function report_result(name, ok, err)
    print((ok and "PASS " or "FAIL ") .. name)
    if not ok then
        failures = failures + 1
        print("  " .. tostring(err))
    end
end

local function run_sync_tests()
    for _, test in ipairs(SYNC_TESTS) do
        local ok, err = pcall(test[2])
        report_result(test[1], ok, err)
    end
end

local function run_async_test(index)
    local test = ASYNC_TESTS[index]
    if not test then
        print(string.format("%d failed", failures))
        os.exit(failures == 0 and 0 or 1)
    end
    local timer = uv.new_timer()
    local finished = false
    local function report(ok, err)
        if finished then
            return
        end
        finished = true
        timer:close()
        report_result(test[1], ok, err)
        run_async_test(index + 1)
    end
    timer:start(TEST_TIMEOUT_MS, 0, function()
        report(false, "timed out")
    end)
    local ok, err = pcall(test[2], report)
    if not ok then
        report(false, err)
    end
end

run_sync_tests()
run_async_test(1)
