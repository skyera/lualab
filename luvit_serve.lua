--------------------------------------------------------------------------------
-- luvit_serve.lua
-- Luvit HTTP server with the same serve() contract as dictionary_web/http.lua,
-- so an app's route handler runs unchanged on either server.
--
-- serve(port, handler, ready, host, workers, options) must run in a coroutine.
-- It returns after SIGINT/SIGTERM and raises an error if it cannot listen.
--
-- handler(request, port) runs in its own coroutine and returns:
--   body           string, or { length, read(max_bytes), close() }
--   status         number (default 200)
--   content_type   string
--   headers        optional { [name] = value }
--
-- request: method, target, headers (lowercase names), length, and either body
-- or, when options.is_streamed(request) is true, read() -> chunk or nil.
--
-- options (all optional):
--   max_body, body_limit(path)   largest buffered body in bytes
--   max_stream                   largest streamed body in bytes
--   is_streamed(request)         stream this request's body
--   response_headers             headers added to every response
--   on_response(ip, request, status, bytes)
--   on_close(request)            always called once a request is over
--   on_tick()                    called every TICK_MS
--   idle_timeout, max_clients, dual_stack
--------------------------------------------------------------------------------

local http = require("http")
local net = require("net")
local timer = require("timer")
local uv = require("uv")

local DEFAULT_MAX_BODY = 1024 * 1024
local MAX_HEADER_BYTES = 16384 -- same as the FFI servers
local DEFAULT_IDLE_TIMEOUT_MS = 30000
local DEFAULT_MAX_CLIENTS = 64
local LISTEN_BACKLOG = 128
local WRITE_CHUNK_BYTES = 65536
local TICK_MS = 50
-- Longest time a request may wait for a background worker.
local JOB_TIMEOUT_MS = 120000
-- After an early error reply, keep reading this long: closing a socket with
-- unread input resets it and the client may never see the reply.
local LINGER_MS = 1000

local M = {}

-- Descriptors of the listener and clients, for forked dictionary workers.
local open_handles = {}

--------------------------------------------------------------------------------
-- Coroutine Helpers
--------------------------------------------------------------------------------

local function report_failure(message)
    io.stderr:write("Request failed: " .. tostring(message) .. "\n")
    io.stderr:flush()
end

-- Suspends the exchange's coroutine until wake() is called.
local function wait(exchange)
    exchange.is_waiting = true
    coroutine.yield()
end

local function resume_exchange(exchange)
    exchange.job = nil
    local ok, result = coroutine.resume(exchange.thread)
    if not ok then
        report_failure(debug.traceback(exchange.thread, tostring(result)))
        exchange.socket:destroy()
        return
    end
    -- The worker pool yields its job; update_worker_jobs resumes us once the
    -- job is done. Socket events must not, so is_waiting stays false.
    exchange.job = result
end

-- Continues an exchange suspended in wait(); does nothing otherwise.
local function wake(exchange)
    if exchange.is_waiting then
        exchange.is_waiting = false
        resume_exchange(exchange)
    end
end

--------------------------------------------------------------------------------
-- Request Validation & Body Intake
--------------------------------------------------------------------------------

-- Copies Luvit's header list into a lowercase map, or returns nil, message.
-- Repeated headers are refused because ambiguous lengths or hosts allow
-- request smuggling.
local function read_headers(incoming)
    local headers = {}
    local total_bytes = #incoming.url
    for index = 1, #incoming.headers do
        local name = incoming.headers[index][1]:lower()
        if headers[name] then
            return nil, "Duplicate request header."
        end
        headers[name] = incoming.headers[index][2]
        total_bytes = total_bytes + #name + #headers[name]
    end
    if total_bytes > MAX_HEADER_BYTES then
        return nil, "Request headers are too large."
    end
    return headers
end

local function find_body_limit(request, options)
    if options.is_streamed and options.is_streamed(request) then
        request.is_streamed = true
        return options.max_stream or math.huge
    end
    if options.body_limit then
        return options.body_limit(request.target:match("^[^?]*"))
    end
    return options.max_body or DEFAULT_MAX_BODY
end

-- Returns a request, or nil, message, status.
local function create_request(incoming, options)
    local headers, header_error = read_headers(incoming)
    if not headers then
        return nil, header_error, 400
    end
    if incoming.url:sub(1, 1) ~= "/" then
        return nil, "Invalid request target.", 400
    end
    if headers["transfer-encoding"] then
        return nil, "Chunked request bodies are not supported.", 400
    end

    local length_text = headers["content-length"] or "0"
    if not length_text:match("^%d+$") then
        return nil, "Invalid content length.", 400
    end

    local request = {
        method = incoming.method,
        target = incoming.url,
        version = "HTTP/" .. incoming.httpVersion,
        headers = headers,
        length = tonumber(length_text),
    }
    if request.length > find_body_limit(request, options) then
        return nil, "Request body is too large.", 413
    end
    if request.is_streamed and not headers["content-length"] then
        return nil, "Content-Length is required.", 400
    end
    -- Luvit stops parsing the connection after an Upgrade header.
    if incoming.is_upgraded and request.length > 0 then
        return nil, "Protocol upgrades are not supported.", 400
    end
    return request
end

-- Queues body chunks as they arrive and wakes a waiting read().
local function collect_body(exchange, incoming)
    exchange.chunks = {}
    exchange.received = 0

    incoming:on("data", function(chunk)
        exchange.received = exchange.received + #chunk
        if not exchange.is_discarding then
            table.insert(exchange.chunks, chunk)
            wake(exchange)
        end
    end)
    incoming:on("end", function()
        exchange.is_body_ended = true
        wake(exchange)
    end)
end

-- Returns the next body chunk, or nil at the end or when the client is gone.
local function read_chunk(exchange)
    while #exchange.chunks == 0 do
        local is_complete = exchange.received >= exchange.request.length
        if is_complete or exchange.is_body_ended or exchange.is_closed then
            return nil
        end
        wait(exchange)
    end
    return table.remove(exchange.chunks, 1)
end

-- Returns the whole body, or nil if the client stopped sending early.
local function read_body(exchange)
    local chunks = {}
    for chunk in read_chunk, exchange do
        table.insert(chunks, chunk)
    end

    local body = table.concat(chunks)
    if #body < exchange.request.length then
        return nil
    end
    return body
end

--------------------------------------------------------------------------------
-- Response Output
--------------------------------------------------------------------------------

-- Writes and waits until the data is flushed, which gives backpressure.
-- Returns false once the client is gone.
local function write_chunk(exchange, chunk)
    if exchange.is_closed then
        return false
    end

    local is_flushed = false
    exchange.response:write(chunk, function()
        is_flushed = true
        wake(exchange)
    end)
    while not is_flushed and not exchange.is_closed do
        wait(exchange)
    end

    -- Luvit only counts reads as activity, which would cut off any download
    -- that takes longer than the idle timeout.
    if not exchange.is_closed then
        timer.active(exchange.socket)
    end
    return not exchange.is_closed
end

local function write_string(exchange, body)
    for offset = 1, #body, WRITE_CHUNK_BYTES do
        local chunk = body:sub(offset, offset + WRITE_CHUNK_BYTES - 1)
        if not write_chunk(exchange, chunk) then
            return
        end
    end
end

local function write_source(exchange, source)
    local remaining = source.length
    while remaining > 0 do
        local chunk = source.read(math.min(remaining, WRITE_CHUNK_BYTES))
        if not chunk or #chunk == 0 or not write_chunk(exchange, chunk) then
            return
        end
        remaining = remaining - #chunk
    end
end

local function set_headers(response, options, content_type, length, headers)
    local merged = {}
    local sources = { options.response_headers or {}, headers or {} }
    for _, source in ipairs(sources) do
        for name, value in pairs(source) do
            assert(
                name:match("^[%w%-]+$") and not value:find("[\r\n]"),
                "Invalid response header: " .. name
            )
            merged[name] = value
        end
    end

    merged["Content-Type"] = content_type or "application/json; charset=utf-8"
    merged["Content-Length"] = tostring(length)
    merged["Connection"] = "close"
    for name, value in pairs(merged) do
        response:setHeader(name, value)
    end
end

local function send_response(exchange, options, body, status, mime, headers)
    if exchange.is_closed then
        return
    end

    local response = exchange.response
    local length = type(body) == "table" and body.length or #body
    set_headers(response, options, mime, length, headers)
    response.statusCode = status
    response:flushHeaders()

    if exchange.method == "HEAD" then
        return length
    end
    if type(body) == "table" then
        write_source(exchange, body)
    else
        write_string(exchange, body)
    end
    return length
end

local function send_error(exchange, options, status, message)
    exchange.is_discarding = true
    local body = string.format('{"ok":false,"error":"%s"}', message)
    return send_response(exchange, options, body, status)
end

--------------------------------------------------------------------------------
-- Exchange Lifecycle
--------------------------------------------------------------------------------

local function linger_then_close(socket)
    socket:shutdown(function()
        timer.setTimeout(LINGER_MS, function()
            socket:destroy()
        end)
    end)
end

local function close_exchange(exchange)
    if exchange.is_closed then
        return
    end

    local request, socket = exchange.request, exchange.socket
    if not request or exchange.received < request.length then
        linger_then_close(socket)
        return
    end
    socket:shutdown(function()
        socket:destroy()
    end)
end

local function run_handler(server, exchange)
    local options, request = server.options, exchange.request
    if request.is_streamed then
        request.read = function()
            return read_chunk(exchange)
        end
    else
        request.body = read_body(exchange)
        if not request.body then
            send_error(exchange, options, 400, "Incomplete body")
            return
        end
    end

    local workers = server.workers
    request.background = workers and function(run, timeout)
        if exchange.is_closed or exchange.is_cancelled then
            return nil, "Request cancelled."
        end
        exchange.job_started = uv.now()
        return workers:run(exchange, run, timeout)
    end

    local body, status, mime, headers = server.handler(request, server.port)
    -- Input the handler left unread must not pile up in memory.
    exchange.is_discarding = true
    if not body then
        send_error(exchange, options, 404, "Not Found")
        return
    end

    status = status or 200
    local sent, length = pcall(
        send_response, exchange, options, body, status, mime, headers
    )
    if type(body) == "table" then
        body.close()
    end
    assert(sent, length)
    if options.on_response and length then
        options.on_response(exchange.remote_ip, request, status, length)
    end
end

local function serve_exchange(server, exchange, incoming)
    local options = server.options
    local request, message, status = create_request(incoming, options)
    if not request then
        send_error(exchange, options, status, message)
        close_exchange(exchange)
        return
    end

    exchange.request = request
    if (request.headers.expect or ""):lower() == "100-continue" then
        exchange.socket:write("HTTP/1.1 100 Continue\r\n\r\n")
    end

    local ok, failure = xpcall(function()
        run_handler(server, exchange)
    end, debug.traceback)
    if options.on_close then
        options.on_close(request)
    end
    if not ok then
        report_failure(failure)
        if not exchange.response.headersSent then
            send_error(exchange, options, 500, "Internal server error.")
        end
    end
    close_exchange(exchange)
end

local function start_exchange(server, incoming, response)
    local socket = incoming.socket
    -- Every response closes its connection, so ignore pipelined requests.
    if socket.has_exchange then
        return
    end
    socket.has_exchange = true

    local address = socket:address()
    local exchange = {
        socket = socket,
        response = response,
        method = incoming.method,
        remote_ip = address and address.ip:gsub("^::ffff:", "") or "-",
    }
    server.exchanges[exchange] = true
    local function abandon_exchange()
        if exchange.is_closed then
            return
        end
        exchange.is_closed = true
        server.exchanges[exchange] = nil
        if server.workers then
            server.workers:cancel(exchange)
        end
        if exchange.job then
            resume_exchange(exchange)
        else
            wake(exchange)
        end
    end
    socket.abandon_exchange = abandon_exchange
    socket:on("close", abandon_exchange)

    collect_body(exchange, incoming)
    exchange.thread = coroutine.create(function()
        serve_exchange(server, exchange, incoming)
    end)
    resume_exchange(exchange)
end

--------------------------------------------------------------------------------
-- Listening & Shutdown
--------------------------------------------------------------------------------

-- Luvit's own server:listen() ignores bind errors, so bind with libuv and hand
-- the accepted sockets to the Luvit HTTP server.
local function open_listener(host, port, is_dual_stack)
    local address = host == "localhost" and "127.0.0.1" or host
    if is_dual_stack and host == "0.0.0.0" then
        address = "::"
    end

    local listener = uv.new_tcp()
    local bound, bind_error = uv.tcp_bind(listener, address, port)
    if not bound then
        uv.close(listener)
        error(string.format("Cannot bind %s:%d: %s", host, port, bind_error), 0)
    end
    return listener
end

-- Luvit reports both network and HTTP syntax errors as socket errors. Network
-- errors have already destroyed the socket, and "close" does the cleanup.
local function reject_malformed(socket)
    -- Junk after a complete request does not affect its response.
    if socket.destroyed or socket.has_exchange then
        return
    end

    socket.has_exchange = true
    socket:write(
        "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n"
            .. "Connection: close\r\n\r\n",
        function()
            linger_then_close(socket)
        end
    )
end

local function accept_client(server, listener, http_server)
    local handle = uv.new_tcp()
    uv.accept(listener, handle)
    if server.client_count >= server.max_clients then
        uv.close(handle)
        return
    end

    local socket = net.Socket:new({ handle = handle })
    server.client_count = server.client_count + 1
    server.sockets[socket] = true
    open_handles[handle] = true

    socket:on("close", function()
        server.client_count = server.client_count - 1
        server.sockets[socket] = nil
        open_handles[handle] = nil
    end)
    socket:on("error", function()
        reject_malformed(socket)
    end)
    socket:once("timeout", function()
        -- Clean up first, so that a client that sees the connection close
        -- never finds its partial upload still on disk.
        if socket.abandon_exchange then
            socket.abandon_exchange()
        end
        socket:destroy()
    end)

    http_server:emit("connection", socket)
    -- By default Luvit closes a socket when the client finishes sending, but
    -- a client may half-close and still expect its response.
    socket:removeAllListeners("_socketEnd")
    socket:on("_socketEnd", function()
        if not socket.has_exchange then
            socket:destroy()
        end
    end)
    socket:setTimeout(server.idle_timeout)
end

local function start_listening(server, listener, http_server)
    local listening, listen_error = uv.listen(
        listener,
        LISTEN_BACKLOG,
        function(accept_error)
            if accept_error then
                report_failure("accept: " .. accept_error)
                return
            end
            accept_client(server, listener, http_server)
        end
    )
    if not listening then
        uv.close(listener)
        error(
            string.format(
                "Cannot listen on %s:%d: %s. Stop the other server or choose "
                    .. "another --port.",
                server.host, server.port, listen_error
            ),
            0
        )
    end
end

local function update_worker_jobs(server)
    if not server.workers then
        return
    end

    server.workers:tick()
    local finished = {}
    for exchange in pairs(server.exchanges) do
        local job = exchange.job
        if job then
            local elapsed = uv.now() - exchange.job_started
            if not job.done and elapsed > JOB_TIMEOUT_MS then
                exchange.is_cancelled = true
                server.workers:cancel(exchange)
            end
            timer.active(exchange.socket)
            if job.done then
                table.insert(finished, exchange)
            end
        end
    end
    for _, exchange in ipairs(finished) do
        resume_exchange(exchange)
    end
end

-- Suspends the caller until SIGINT or SIGTERM; `on_tick` runs meanwhile.
local function wait_for_shutdown(on_tick)
    local thread = coroutine.running()
    local is_stopping = false
    local handles = {}

    local function stop()
        if is_stopping then
            return
        end
        is_stopping = true
        for _, handle in ipairs(handles) do
            uv.close(handle)
        end
        assert(coroutine.resume(thread))
    end

    for _, name in ipairs({ "sigint", "sigterm" }) do
        local signal = uv.new_signal()
        uv.signal_start(signal, name, stop)
        table.insert(handles, signal)
    end
    if on_tick then
        local ticker = uv.new_timer()
        uv.timer_start(ticker, TICK_MS, TICK_MS, on_tick)
        table.insert(handles, ticker)
    end
    coroutine.yield()
end

function M.serve(port, handler, ready, host, workers, options)
    options = options or {}
    local server = {
        port = port,
        host = host or "127.0.0.1",
        handler = handler,
        workers = workers,
        options = options,
        exchanges = {},
        sockets = {},
        client_count = 0,
        max_clients = options.max_clients or DEFAULT_MAX_CLIENTS,
        idle_timeout = options.idle_timeout or DEFAULT_IDLE_TIMEOUT_MS,
    }
    local listener = open_listener(server.host, port, options.dual_stack)
    local http_server = http.createServer(function(incoming, response)
        start_exchange(server, incoming, response)
    end)
    start_listening(server, listener, http_server)
    open_handles[listener] = true
    server.port = uv.tcp_getsockname(listener).port
    ready(server.port)

    local has_tick = workers or options.on_tick
    wait_for_shutdown(has_tick and function()
        update_worker_jobs(server)
        if options.on_tick then
            options.on_tick()
        end
    end)

    uv.close(listener)
    for socket in pairs(server.sockets) do
        socket:destroy()
    end
    if workers then
        workers:close()
    end
end

-- Returns the descriptors a forked worker must close.
function M.get_open_descriptors()
    local descriptors = {}
    for handle in pairs(open_handles) do
        table.insert(descriptors, uv.fileno(handle))
    end
    return descriptors
end

return M
