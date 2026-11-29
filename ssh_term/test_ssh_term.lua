-- =============================================================================
-- Tests for SSH Term: server list validation and persistence, PTY sessions,
-- REST API, and the terminal WebSocket bridge.
--
-- Run: luvit ssh_term/test_ssh_term.lua
-- =============================================================================

local bit = require("bit")
local fs = require("fs")
local http = require("http")
local json = require("json")
local net = require("net")
local uv = require("uv")

local logger_mod = require("../pixel_live/logger")
local ws = require("../pixel_live/ws")
local pty = require("./pty")
local servers = require("./servers")
local server_mod = require("./server")

local TEST_TIMEOUT_MS = 15000
local WS_TEST_KEY = "dGhlIHNhbXBsZSBub25jZQ=="
local SIGHUP_NUMBER = 1

local TEMP_DIR = assert(uv.fs_mkdtemp(
    (os.getenv("TMPDIR") or "/tmp") .. "/ssh_term_test_XXXXXX"
))

local function temp_file(name)
    return TEMP_DIR .. "/" .. name
end

local function quiet_logger()
    local lines = {}
    local log = logger_mod.new({
        writer = function(line)
            lines[#lines + 1] = line
        end,
    })
    return log, lines
end

-- =============================================================================
-- Validation Tests
-- =============================================================================

local function test_validate_accepts_full_entry()
    local entry = assert(servers.validate({
        name = " web ", user = "zliu", host = "web01.lan", port = "2222",
    }))
    assert(entry.name == "web")
    assert(entry.user == "zliu")
    assert(entry.host == "web01.lan")
    assert(entry.port == 2222)
end

local function test_validate_applies_defaults()
    local entry = assert(servers.validate({ host = "10.0.0.5" }))
    assert(entry.name == "10.0.0.5")
    assert(entry.user == "")
    assert(entry.port == 22)
end

local function test_validate_rejects_option_injection()
    local bad_host, host_err = servers.validate({
        host = "-oProxyCommand=touch /tmp/pwned",
    })
    assert(bad_host == nil)
    assert(host_err:find("invalid host"), host_err)
    local bad_user, user_err = servers.validate({
        host = "ok", user = "-oX",
    })
    assert(bad_user == nil)
    assert(user_err:find("invalid user"), user_err)
end

local function test_validate_rejects_bad_fields()
    local cases = {
        { input = { host = "" }, message = "host is required" },
        { input = { host = "a b" }, message = "invalid host" },
        { input = { host = "a", port = 0 }, message = "invalid port" },
        { input = { host = "a", port = 70000 }, message = "invalid port" },
        { input = { host = "a", port = 22.5 }, message = "invalid port" },
        { input = { host = "a", name = "x\1" }, message = "control" },
        { input = "nope", message = "must be an object" },
    }
    for _, case in ipairs(cases) do
        local entry, err = servers.validate(case.input)
        assert(entry == nil)
        assert(err:find(case.message, 1, true), err)
    end
end

local function test_build_ssh_args_ends_options()
    local with_user = servers.build_ssh_args({
        user = "zliu", host = "web01", port = 2222,
    })
    assert(table.concat(with_user, " ") == "-p 2222 -- zliu@web01")
    local no_user = servers.build_ssh_args({
        user = "", host = "web01", port = 22,
    })
    assert(table.concat(no_user, " ") == "-p 22 -- web01")
end

local function test_next_id_skips_existing()
    assert(servers.next_id({}) == "s1")
    assert(servers.next_id({ { id = "s3" }, { id = "s1" } }) == "s4")
end

-- =============================================================================
-- Persistence Tests
-- =============================================================================

local function test_load_missing_file_reports_creation()
    local list, created = servers.load(temp_file("missing.json"))
    assert(type(list) == "table" and #list == 0)
    assert(created == true)
end

local function test_save_and_load_round_trip()
    local file_path = temp_file("round.json")
    local entry = assert(servers.validate({ host = "pi", user = "pi" }))
    entry.id = "s1"
    assert(servers.save(file_path, { entry }))
    local list, created = assert(servers.load(file_path))
    assert(created == false)
    assert(#list == 1 and list[1].host == "pi" and list[1].id == "s1")
end

local function test_load_corrupt_file_is_error_and_untouched()
    local file_path = temp_file("corrupt.json")
    assert(fs.writeFileSync(file_path, "{not json"))
    local list, err = servers.load(file_path)
    assert(list == nil)
    assert(err:find("invalid JSON", 1, true), err)
    assert(fs.readFileSync(file_path) == "{not json")
end

local function test_load_invalid_entry_is_error()
    local file_path = temp_file("bad_entry.json")
    assert(fs.writeFileSync(file_path, '[{"id":"s1","host":"-x"}]'))
    local list, err = servers.load(file_path)
    assert(list == nil)
    assert(err:find("entry 1: invalid host", 1, true), err)
end

local function test_save_to_missing_directory_fails()
    local ok, err = servers.save(TEMP_DIR .. "/no/such/dir.json", {})
    assert(ok == nil)
    assert(err:find("write", 1, true), err)
end

local function test_create_server_refuses_corrupt_list()
    local file_path = temp_file("corrupt.json")
    local log = quiet_logger()
    local server, err = server_mod.create_server({
        data_file = file_path, logger = log,
    })
    assert(server == nil)
    assert(err:find("invalid JSON", 1, true), err)
end

-- =============================================================================
-- CLI & Helper Tests
-- =============================================================================

local function test_parse_options()
    local options = assert(server_mod.parse_options({
        "--host", "0.0.0.0", "--port", "0", "-v", "--data", "x.json",
    }))
    assert(options.host == "0.0.0.0" and options.port == 0)
    assert(options.verbose and options.data_file == "x.json")
    local _, port_err = server_mod.parse_options({ "--port", "99999" })
    assert(port_err:find("invalid port"), port_err)
    local _, flag_err = server_mod.parse_options({ "--bogus" })
    assert(flag_err:find("unknown option"), flag_err)
    local _, value_err = server_mod.parse_options({ "--host" })
    assert(value_err:find("requires a value"), value_err)
end

local function test_split_chunks()
    local pieces = server_mod.split_chunks(string.rep("x", 40000), 16384)
    assert(#pieces == 3)
    assert(#pieces[1] == 16384 and #pieces[3] == 40000 - 2 * 16384)
    assert(#server_mod.split_chunks("", 16384) == 0)
end

local function test_find_in_path()
    assert(pty.find_in_path("sh"))
    assert(pty.find_in_path("ssh_term_no_such_tool") == nil)
    assert(pty.find_in_path("sh", "/nonexistent") == nil)
    assert(pty.check_support())
end

-- =============================================================================
-- Async Test Helpers
-- =============================================================================

--- Run `command args` in a PTY and call `on_done(output, code)`.
local function run_in_pty(command, args, size, on_done, on_started)
    local chunks = {}
    local session = assert(pty.spawn(command, args, size, {
        on_output = function(data)
            chunks[#chunks + 1] = data
        end,
        on_exit = function(code, signal)
            on_done(table.concat(chunks), code, signal)
        end,
    }))
    if on_started then
        on_started(session)
    end
end

local function http_request(port, method, request_path, body, on_done)
    local req = http.request({
        host = "127.0.0.1",
        port = port,
        method = method,
        path = request_path,
        headers = { { "Content-Length", tostring(#(body or "")) } },
    }, function(res)
        local chunks = {}
        res:on("data", function(chunk)
            chunks[#chunks + 1] = chunk
        end)
        res:on("end", function()
            on_done(res.statusCode, table.concat(chunks))
        end)
    end)
    req:done(body or "")
end

local function encode_masked_text(payload)
    local mask = { 0x11, 0x22, 0x33, 0x44 }
    local masked = {}
    for i = 1, #payload do
        local mask_byte = mask[((i - 1) % 4) + 1]
        masked[i] = string.char(bit.bxor(payload:byte(i), mask_byte))
    end
    assert(#payload <= 125, "test frames stay short")
    return string.char(0x81, 0x80 + #payload)
        .. string.char(mask[1], mask[2], mask[3], mask[4])
        .. table.concat(masked)
end

--- Open a raw WebSocket to /ws?`query` and feed decoded frames to
--- `on_frame(frame, socket)`; `on_close()` fires when the server hangs up.
local function open_ws(port, query, on_frame, on_close)
    local buffer = ""
    local handshake_done = false
    local socket
    socket = net.createConnection(port, "127.0.0.1", function()
        socket:write("GET /ws?" .. query .. " HTTP/1.1\r\n"
            .. "Host: 127.0.0.1\r\nUpgrade: websocket\r\n"
            .. "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
            .. "Sec-WebSocket-Key: " .. WS_TEST_KEY .. "\r\n\r\n")
    end)
    socket:on("data", function(chunk)
        buffer = buffer .. chunk
        if not handshake_done then
            local header_end = buffer:find("\r\n\r\n", 1, true)
            if not header_end then
                return
            end
            assert(buffer:find("101", 1, true), buffer)
            handshake_done = true
            buffer = buffer:sub(header_end + 4)
        end
        while true do
            local frame, consumed = ws.decode_frame(buffer)
            if not frame then
                break
            end
            buffer = buffer:sub(consumed + 1)
            on_frame(frame, socket)
        end
    end)
    socket:on("end", on_close)
    socket:on("error", function() end)
    return socket
end

-- =============================================================================
-- Async Tests (each calls `done()` when finished)
-- =============================================================================

local function test_pty_reports_initial_size(done)
    run_in_pty("sh", { "-c", "stty size" }, { cols = 100, rows = 30 },
        function(output, code)
            assert(code == 0, "exit " .. tostring(code))
            assert(output:find("30 100", 1, true), output)
            done()
        end)
end

local function test_pty_resize_and_input(done)
    local script = "read line; stty size; echo got=$line"
    run_in_pty("sh", { "-c", script }, { cols = 80, rows = 24 },
        function(output)
            assert(output:find("40 120", 1, true), output)
            assert(output:find("got=hello", 1, true), output)
            done()
        end,
        function(session)
            assert(session:resize(120, 40))
            session:write("hello\n")
        end)
end

local function test_pty_is_controlling_terminal(done)
    run_in_pty("sh", { "-c", "tty && echo $TERM > /dev/tty" },
        { cols = 80, rows = 24 },
        function(output)
            assert(output:find("/dev/pts/", 1, true), output)
            assert(output:find("xterm-256color", 1, true), output)
            done()
        end)
end

local function test_pty_kill_hangs_up(done)
    run_in_pty("sh", { "-c", "sleep 30" }, { cols = 80, rows = 24 },
        function(_, _, signal)
            assert(signal == SIGHUP_NUMBER, "signal " .. tostring(signal))
            done()
        end,
        function(session)
            session:kill()
        end)
end

local function start_test_server(on_ready)
    local log, lines = quiet_logger()
    local server, state = assert(server_mod.create_server({
        data_file = temp_file("api.json"), logger = log,
    }))
    server:listen(0, "127.0.0.1", function()
        on_ready(server, server:address().port, state, lines)
    end)
end

local function check_api_add_list_delete(port, server, done)
    local body = json.stringify({ name = "local", host = "127.0.0.1",
        port = 1 })
    http_request(port, "POST", "/api/servers", body, function(status, raw)
        assert(status == 201, raw)
        local entry = json.parse(raw)
        assert(entry.id == "s1" and entry.port == 1)
        local saved = assert(servers.load(temp_file("api.json")))
        assert(#saved == 1 and saved[1].id == "s1")
        http_request(port, "GET", "/api/servers", nil, function(_, list)
            assert(#json.parse(list) == 1)
            http_request(port, "DELETE", "/api/servers/s1", nil,
                function(del_status)
                    assert(del_status == 200)
                    server:close()
                    done()
                end)
        end)
    end)
end

local function test_api_add_list_delete(done)
    start_test_server(function(server, port)
        http_request(port, "POST", "/api/servers", '{"host":"-oX"}',
            function(status, raw)
                assert(status == 400, raw)
                assert(raw:find("invalid host", 1, true), raw)
                check_api_add_list_delete(port, server, done)
            end)
    end)
end

local function test_api_unknown_ids(done)
    start_test_server(function(server, port)
        http_request(port, "DELETE", "/api/servers/s99", nil,
            function(status)
                assert(status == 404)
                http_request(port, "GET", "/ws?id=s99", nil,
                    function(ws_status)
                        assert(ws_status == 404)
                        server:close()
                        done()
                    end)
            end)
    end)
end

local function collect_ws_session(port, server_id, on_done)
    local output = {}
    local exit_message
    local sent_resize = false
    open_ws(port, "id=" .. server_id .. "&cols=90&rows=20",
        function(frame, socket)
            if not sent_resize then
                sent_resize = true
                socket:write(encode_masked_text(
                    '{"t":"resize","cols":100,"rows":30}'))
            end
            if frame.opcode == ws.OP_BINARY then
                output[#output + 1] = frame.payload
            elseif frame.opcode == ws.OP_TEXT then
                exit_message = json.parse(frame.payload)
            end
        end,
        function()
            on_done(table.concat(output), exit_message)
        end)
end

local function test_ws_bridges_ssh_session(done)
    start_test_server(function(server, port, state, log_lines)
        state.servers[1] = {
            id = "s1", name = "closed", user = "", host = "127.0.0.1",
            port = 1,
        }
        collect_ws_session(port, "s1", function(output, exit_message)
            assert(output:lower():find("refused", 1, true), output)
            assert(exit_message and exit_message.t == "exit")
            assert(exit_message.code == 255, json.stringify(exit_message))
            local log_text = table.concat(log_lines)
            assert(log_text:find("event=session_open", 1, true), log_text)
            assert(log_text:find("event=session_exit", 1, true), log_text)
            server:close()
            done()
        end)
    end)
end

-- =============================================================================
-- Runner
-- =============================================================================

local SYNC_TESTS = {
    { "validate accepts full entry", test_validate_accepts_full_entry },
    { "validate applies defaults", test_validate_applies_defaults },
    { "validate rejects option injection",
        test_validate_rejects_option_injection },
    { "validate rejects bad fields", test_validate_rejects_bad_fields },
    { "ssh args end option parsing", test_build_ssh_args_ends_options },
    { "next id skips existing", test_next_id_skips_existing },
    { "load missing file", test_load_missing_file_reports_creation },
    { "save/load round trip", test_save_and_load_round_trip },
    { "load corrupt file", test_load_corrupt_file_is_error_and_untouched },
    { "load invalid entry", test_load_invalid_entry_is_error },
    { "save to missing dir fails", test_save_to_missing_directory_fails },
    { "create_server refuses corrupt list",
        test_create_server_refuses_corrupt_list },
    { "parse options", test_parse_options },
    { "split chunks", test_split_chunks },
    { "find in path / support", test_find_in_path },
}

local ASYNC_TESTS = {
    { "pty initial size", test_pty_reports_initial_size },
    { "pty resize and input", test_pty_resize_and_input },
    { "pty controlling terminal", test_pty_is_controlling_terminal },
    { "pty kill hangs up", test_pty_kill_hangs_up },
    { "api add/list/delete", test_api_add_list_delete },
    { "api unknown ids", test_api_unknown_ids },
    { "ws bridges ssh session", test_ws_bridges_ssh_session },
}

local failures = 0

local function run_sync_tests()
    for _, test in ipairs(SYNC_TESTS) do
        local ok, err = pcall(test[2])
        print((ok and "PASS " or "FAIL ") .. test[1])
        if not ok then
            failures = failures + 1
            print("  " .. tostring(err))
        end
    end
end

local function finish_run()
    os.execute("rm -rf '" .. TEMP_DIR .. "'")
    print(string.format("%d failed", failures))
    os.exit(failures == 0 and 0 or 1)
end

local function run_async_test(index)
    local test = ASYNC_TESTS[index]
    if not test then
        finish_run()
        return
    end
    local timer = uv.new_timer()
    local finished = false
    local function report(ok, err)
        if finished then
            return
        end
        finished = true
        timer:close()
        print((ok and "PASS " or "FAIL ") .. test[1])
        if not ok then
            failures = failures + 1
            print("  " .. tostring(err))
        end
        run_async_test(index + 1)
    end
    timer:start(TEST_TIMEOUT_MS, 0, function()
        report(false, "timed out")
    end)
    local ok, err = pcall(test[2], function()
        report(true)
    end)
    if not ok then
        report(false, err)
    end
end

run_sync_tests()
run_async_test(1)
