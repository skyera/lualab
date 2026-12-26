--------------------------------------------------------------------------------
-- Tests what the App Hub's gateway passes on, with a small stand-in for an app.
-- test_public.py tests who gets in.
--
-- Run from the repository root: luvit apphub/test_gateway.lua
--------------------------------------------------------------------------------

local uv = require("uv")
local Gateway = require("./gateway")

local APP_ADDRESS = "127.0.0.1"
local VISITOR_ADDRESS = "127.0.0.2" -- stands for a network address
local DOWNLOAD = ("0123456789abcdef"):rep(512 * 1024) -- 8 MiB
local TIMEOUT_MS = 20000

-- Everyone is logged in, with the cookie "login".
local auth = {
    find_session = function()
        return "token"
    end,
    remove_cookie = function(_, header)
        return (header:gsub("login=%w+;? ?", ""))
    end,
}

--- Runs `step`, which gets a callback, and returns what the callback gets.
local function await(step)
    local thread = coroutine.running()
    step(function(...)
        assert(coroutine.resume(thread, ...))
    end)
    return coroutine.yield()
end

--- Starts an app that answers every request with `answer`. Returns the server,
--- its port and a table with the `request` that it got.
local function start_app(answer)
    local server, seen = uv.new_tcp(), {}
    server:bind(APP_ADDRESS, 0)
    server:listen(8, function()
        local client = uv.new_tcp()
        server:accept(client)
        seen.request = ""
        client:read_start(function(_, chunk)
            if not chunk then
                return
            end
            seen.request = seen.request .. chunk
            if seen.request:find("\r\n\r\n", 1, true) then
                client:read_stop()
                client:write(answer)
                client:shutdown(function()
                    client:close()
                end)
            end
        end)
    end)
    return server, server:getsockname().port, seen
end

--- Sends `request` to the gateway and returns the whole answer. `pause_ms` is
--- how long the visitor waits before reading.
local function visit(port, request, pause_ms)
    return await(function(callback)
        local client, timer = uv.new_tcp(), uv.new_timer()
        local chunks = {}
        client:connect(VISITOR_ADDRESS, port, function(err)
            assert(not err, err)
            client:write(request)
            timer:start(pause_ms or 0, 0, function()
                timer:close()
                client:read_start(function(_, chunk)
                    if chunk then
                        table.insert(chunks, chunk)
                        return
                    end
                    client:close()
                    callback(table.concat(chunks))
                end)
            end)
        end)
    end)
end

local function open_gateway(port)
    local gateway = Gateway.new({
        addresses = { VISITOR_ADDRESS }, auth = auth, hub_port = 1,
    })
    assert(gateway:open(port))
    return gateway
end

local function test_app_sees_a_local_visitor()
    local server, port, seen = start_app("HTTP/1.1 200 OK\r\n\r\n")
    local gateway = open_gateway(port)
    local host = VISITOR_ADDRESS .. ":" .. port
    visit(port, table.concat({
        "GET /page?a=1 HTTP/1.1",
        "Host: " .. host,
        "Origin: http://" .. host,
        "Connection: keep-alive",
        "Cookie: login=secret; theme=dark",
        "Range: bytes=0-9",
    }, "\r\n") .. "\r\n\r\n")
    local address = APP_ADDRESS .. ":" .. port
    local expected = table.concat({
        "GET /page?a=1 HTTP/1.1",
        "Host: " .. address,
        "Origin: http://" .. address,
        "Cookie: theme=dark",
        "Range: bytes=0-9",
        "Connection: close",
    }, "\r\n") .. "\r\n\r\n"
    assert(seen.request == expected, seen.request)
    gateway:close(port)
    server:close()
end

local function test_large_answer_for_a_slow_visitor()
    local server, port = start_app("HTTP/1.1 200 OK\r\n\r\n" .. DOWNLOAD)
    local gateway = open_gateway(port)
    local answer = visit(port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", 500)
    assert(answer:sub(-#DOWNLOAD) == DOWNLOAD, "answer is incomplete")
    assert(next(gateway.connections) == nil, "connection must be forgotten")
    gateway:close(port)
    server:close()
end

local function test_app_that_does_not_answer()
    local server, port = start_app("")
    local gateway = open_gateway(port)
    await(function(callback)
        server:close(callback)
    end)
    local answer = visit(port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    assert(answer:match("^HTTP/1%.1 502 "), answer)
    gateway:close(port)
end

local function test_port_in_use()
    local other = uv.new_tcp()
    other:bind(VISITOR_ADDRESS, 0)
    other:listen(8, function() end)
    local port = other:getsockname().port
    local gateway = Gateway.new({
        addresses = { VISITOR_ADDRESS }, auth = auth, hub_port = 1,
    })
    local ok, err = gateway:open(port)
    assert(ok == nil and err:find("EADDRINUSE", 1, true), err)
    other:close()
end

local TESTS = {
    { "app sees a local visitor", test_app_sees_a_local_visitor },
    { "large answer, slow visitor", test_large_answer_for_a_slow_visitor },
    { "app that does not answer", test_app_that_does_not_answer },
    { "port in use", test_port_in_use },
}

uv.new_timer():start(TIMEOUT_MS, 0, function()
    print("FAIL a test takes too long")
    os.exit(1)
end)

coroutine.wrap(function()
    local failure_count = 0
    for _, entry in ipairs(TESTS) do
        local ok, err = pcall(entry[2])
        print((ok and "PASS " or "FAIL ") .. entry[1]
            .. (ok and "" or ": " .. tostring(err)))
        failure_count = failure_count + (ok and 0 or 1)
    end
    os.exit(failure_count == 0 and 0 or 1)
end)()
