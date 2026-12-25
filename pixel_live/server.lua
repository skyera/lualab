-- =============================================================================
-- Pixel Live - Luvit HTTP + WebSocket Server
--
-- Serves the interactive multiplayer pixel canvas UI, exposes /api/health
-- observability metrics, and upgrades /ws connections onto raw TCP sockets.
-- =============================================================================

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local url = require("url")

local runtime_label = require("../runtime_label")
local board_mod = require("./board")
local logger_mod = require("./logger")
local ws = require("./ws")

local DEFAULT_HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local DEFAULT_PORT = 8110
local MIN_PORT = 0
local MAX_PORT = 65535

local BOARD_WIDTH = 64
local BOARD_HEIGHT = 64
local MAX_RX_BUFFER = 65536
local EXIT_LISTEN_FAILED = 1
local EXIT_USAGE = 2

local USAGE = table.concat({
    "usage: luvit pixel_live/server.lua",
    "[--public | --host ADDR] [--port N] [-v | --verbose] [--help]",
}, " ")

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")

local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = "text/html; charset=utf-8" },
    ["/index.html"] = {
        file = "index.html",
        mime = "text/html; charset=utf-8",
    },
    ["/app.js"] = {
        file = "app.js",
        mime = "application/javascript; charset=utf-8",
    },
}

local M = {}

-- =============================================================================
-- CLI Options
-- =============================================================================

local function parse_port(raw_value)
    local num = tonumber(raw_value)
    local valid = num
        and num == math.floor(num)
        and num >= MIN_PORT
        and num <= MAX_PORT
    if not valid then
        return nil, "invalid port: " .. tostring(raw_value)
    end
    return num
end

--- Parse CLI argv (array of strings) and optional env_port string.
--- Returns an option table, or nil, err on invalid flags.
function M.parse_options(argv, env_port)
    local default_port = DEFAULT_PORT
    if env_port and env_port ~= "" then
        local parsed, err = parse_port(env_port)
        if not parsed then
            return nil, "PORT env " .. err
        end
        default_port = parsed
    end

    local options = {
        host = DEFAULT_HOST,
        port = default_port,
        verbose = false,
        show_help = false,
    }

    local i = 1
    while i <= #argv do
        local arg_val = argv[i]
        if arg_val == "--public" then
            options.host = PUBLIC_HOST
        elseif arg_val == "--host" then
            i = i + 1
            if not argv[i] or argv[i] == "" then
                return nil, "--host requires an address"
            end
            options.host = argv[i]
        elseif arg_val == "--port" then
            i = i + 1
            local port, err = parse_port(argv[i])
            if not port then
                return nil, err
            end
            options.port = port
        elseif arg_val == "-v" or arg_val == "--verbose" then
            options.verbose = true
        elseif arg_val == "-h" or arg_val == "--help" then
            options.show_help = true
        else
            return nil, "unknown option: " .. tostring(arg_val)
        end
        i = i + 1
    end

    return options
end

-- =============================================================================
-- HTTP Helpers & Server
-- =============================================================================

local function send_response(res, status, content_type, body)
    res.statusCode = status
    res:setHeader("Content-Type", content_type)
    res:setHeader("Content-Length", #body)
    res:finish(body)
end

local function send_json(res, status, payload)
    send_response(res, status, "application/json", json.stringify(payload))
end

local function serve_static(res, route, log)
    local file_path = path.join(PUBLIC_DIR, route.file)
    fs.readFile(file_path, function(err, data)
        if err then
            log:error("read static " .. file_path .. ": " .. tostring(err))
            send_response(res, 500, "text/plain; charset=utf-8", "Read error")
            return
        end
        if route.file:match("%.html$") then
            data = runtime_label.fill(data)
        end
        send_response(res, 200, route.mime, data)
    end)
end

local function count_clients(clients)
    local total = 0
    for _ in pairs(clients) do
        total = total + 1
    end
    return total
end

-- =============================================================================
-- WebSocket Hub
-- =============================================================================

local function send_ws_json(client, payload)
    local frame = ws.encode_frame(json.stringify(payload), ws.OP_TEXT)
    client.socket:write(frame)
end

local function broadcast_json(state, payload, exclude_id)
    local frame = ws.encode_frame(json.stringify(payload), ws.OP_TEXT)
    for id, client in pairs(state.clients) do
        if id ~= exclude_id then
            client.socket:write(frame)
        end
    end
end

local function handle_paint(state, client, msg)
    local ok, err = state.board:set(msg.x, msg.y, msg.color)
    if not ok then
        state.metrics.bad_messages = state.metrics.bad_messages + 1
        state.log:warn("event=bad_paint client=" .. client.id .. " err=" .. err)
        return
    end
    state.metrics.paint_events = state.metrics.paint_events + 1
    state.log:debug(string.format(
        "event=paint client=%s x=%d y=%d color=%d",
        client.id,
        msg.x,
        msg.y,
        msg.color
    ))
    broadcast_json(state, {
        type = "paint",
        x = msg.x,
        y = msg.y,
        color = msg.color,
        by = client.id,
    })
end

local function handle_cursor(state, client, msg)
    if type(msg.x) ~= "number" or type(msg.y) ~= "number" then
        return
    end
    -- Hot-loop boundary rule: count cursor ticks in metrics, do not log.
    state.metrics.cursor_events = state.metrics.cursor_events + 1
    broadcast_json(state, {
        type = "cursor",
        id = client.id,
        x = msg.x,
        y = msg.y,
    }, client.id)
end

local function handle_clear(state, client)
    state.board:clear()
    state.metrics.clear_events = state.metrics.clear_events + 1
    state.log:info("event=clear client=" .. client.id)
    broadcast_json(state, { type = "clear", by = client.id })
end

local function dispatch_ws_message(state, client, text)
    local ok, msg = pcall(json.parse, text)
    if not ok or type(msg) ~= "table" then
        state.metrics.bad_messages = state.metrics.bad_messages + 1
        state.log:warn("event=ws_bad_json client=" .. client.id)
        return
    end

    if msg.type == "paint" then
        handle_paint(state, client, msg)
    elseif msg.type == "cursor" then
        handle_cursor(state, client, msg)
    elseif msg.type == "clear" then
        handle_clear(state, client)
    else
        state.metrics.bad_messages = state.metrics.bad_messages + 1
        state.log:warn(
            "event=ws_unknown_type client=" .. client.id
                .. " type=" .. tostring(msg.type)
        )
    end
end

local function remove_client(state, client)
    if not state.clients[client.id] then
        return
    end
    state.clients[client.id] = nil
    local online = count_clients(state.clients)
    state.log:info(string.format(
        "event=ws_disconnect client=%s online=%d",
        client.id,
        online
    ))
    broadcast_json(state, {
        type = "leave",
        id = client.id,
        online = online,
    })
end

local function drain_client_buffer(state, client)
    while #client.buffer > 0 do
        local frame, consumed = ws.decode_frame(client.buffer)
        if not frame then
            if consumed then
                state.metrics.bad_messages = state.metrics.bad_messages + 1
                state.log:warn(
                    "event=ws_frame_error client=" .. client.id
                        .. " err=" .. tostring(consumed)
                )
                client.socket:destroy()
            end
            return
        end
        client.buffer = client.buffer:sub(consumed + 1)
        if frame.opcode == ws.OP_TEXT then
            dispatch_ws_message(state, client, frame.payload)
        elseif frame.opcode == ws.OP_PING then
            client.socket:write(ws.encode_frame(frame.payload, ws.OP_PONG))
        elseif frame.opcode == ws.OP_CLOSE then
            client.socket:write(ws.encode_frame("", ws.OP_CLOSE))
            client.socket:destroy()
            return
        end
    end
end

local function attach_client_socket(state, client)
    local socket = client.socket
    socket:on("data", function(chunk)
        client.buffer = client.buffer .. chunk
        if #client.buffer > MAX_RX_BUFFER then
            state.log:warn("event=ws_buffer_overflow client=" .. client.id)
            socket:destroy()
            return
        end
        drain_client_buffer(state, client)
    end)

    socket:on("close", function()
        remove_client(state, client)
    end)

    socket:on("error", function(sock_err)
        state.log:debug(
            "event=ws_socket_error client=" .. client.id
                .. " err=" .. tostring(sock_err)
        )
        remove_client(state, client)
    end)
end

local function handle_ws_upgrade(state, req, res)
    local upgrade = (req.headers["upgrade"] or ""):lower()
    local key = req.headers["sec-websocket-key"]
    if upgrade ~= "websocket" or not key then
        state.log:warn("event=ws_rejected reason=missing_upgrade_headers")
        send_response(
            res,
            400,
            "text/plain; charset=utf-8",
            "Bad WebSocket upgrade request"
        )
        return
    end

    local handshake, err = ws.build_handshake_response(key)
    if not handshake then
        state.log:warn("event=ws_rejected reason=" .. tostring(err))
        send_response(res, 400, "text/plain; charset=utf-8", "Invalid WS key")
        return
    end

    req.socket:removeAllListeners("data")
    req.socket:write(handshake)

    state.next_id = state.next_id + 1
    local client = {
        id = "guest-" .. tostring(state.next_id),
        socket = req.socket,
        buffer = "",
    }
    state.clients[client.id] = client
    state.metrics.connections_total = state.metrics.connections_total + 1

    local online = count_clients(state.clients)
    state.log:info(string.format(
        "event=ws_connect client=%s online=%d",
        client.id,
        online
    ))

    send_ws_json(client, {
        type = "init",
        id = client.id,
        width = state.board.width,
        height = state.board.height,
        pixels = state.board:to_hex(),
        online = online,
    })
    broadcast_json(state, { type = "presence", online = online }, client.id)
    attach_client_socket(state, client)
end

local function build_health_payload(state)
    return {
        ok = true,
        width = state.board.width,
        height = state.board.height,
        uptime_sec = os.time() - state.started_at,
        clients_online = count_clients(state.clients),
        connections_total = state.metrics.connections_total,
        paint_events = state.metrics.paint_events,
        cursor_events = state.metrics.cursor_events,
        clear_events = state.metrics.clear_events,
        bad_messages = state.metrics.bad_messages,
    }
end

--- Create a Pixel Live HTTP server instance.
--- options accepts width, height, and logger. Returns server, state
function M.create_server(options)
    local opts = options or {}
    local width = opts.width or BOARD_WIDTH
    local height = opts.height or BOARD_HEIGHT
    local log = opts.logger or logger_mod.new({ verbose = false })

    log:info(string.format(
        "phase=init_board width=%d height=%d bytes=%d",
        width,
        height,
        width * height
    ))
    local board = assert(board_mod.new(width, height))

    local state = {
        board = board,
        clients = {},
        next_id = 0,
        started_at = os.time(),
        log = log,
        metrics = {
            connections_total = 0,
            paint_events = 0,
            cursor_events = 0,
            clear_events = 0,
            bad_messages = 0,
        },
    }

    local server = http.createServer(function(req, res)
        local parsed = url.parse(req.url)
        local pathname = parsed.pathname or "/"
        log:debug(string.format(
            "event=http method=%s path=%s",
            req.method,
            pathname
        ))

        if req.method == "GET" and pathname == "/ws" then
            handle_ws_upgrade(state, req, res)
            return
        end
        if req.method == "GET" and pathname == "/api/health" then
            send_json(res, 200, build_health_payload(state))
            return
        end
        local static_route = req.method == "GET" and STATIC_ROUTES[pathname]
        if static_route then
            serve_static(res, static_route, log)
            return
        end
        send_response(res, 404, "text/plain; charset=utf-8", "Not Found")
    end)

    return server, state
end

-- =============================================================================
-- Entry Point
-- =============================================================================

local function get_cli_args()
    local result = {}
    -- luacheck: ignore 113 (luvit global)
    local raw = args or {}
    for i = 2, #raw do
        result[#result + 1] = raw[i]
    end
    return result
end

local function is_main_script()
    local script = args and args[1] -- luacheck: ignore 113 (luvit)
    return type(script) == "string" and script:match("server%.lua$") ~= nil
end

--- Log the ready URL, or log the bind error and exit with
--- EXIT_LISTEN_FAILED. Luvit runs the listen callback even when bind fails
--- (e.g. EADDRINUSE) and emits no "error" event; address() then returns
--- nil, err.
local function report_listen_result(server, options, log)
    local addr, bind_err = server:address()
    if not addr then
        log:error(string.format(
            "listen on %s:%d failed: %s; pick another --port",
            options.host,
            options.port,
            tostring(bind_err)
        ))
        os.exit(EXIT_LISTEN_FAILED)
    end
    log:info(string.format("ready=http://%s:%d/", options.host, addr.port))
end

local function main()
    local options, err = M.parse_options(get_cli_args(), os.getenv("PORT"))
    if not options then
        io.stderr:write("error: " .. err .. "\n" .. USAGE .. "\n")
        os.exit(EXIT_USAGE)
    end
    if options.show_help then
        print(USAGE)
        return
    end

    local log = logger_mod.new({ verbose = options.verbose })
    local server = M.create_server({ logger = log })

    server:on("error", function(listen_err)
        log:error(string.format(
            "listen on %s:%d failed: %s",
            options.host,
            options.port,
            tostring(listen_err)
        ))
        os.exit(EXIT_LISTEN_FAILED)
    end)

    log:info(string.format(
        "phase=listen host=%s port=%d verbose=%s",
        options.host,
        options.port,
        tostring(options.verbose)
    ))
    server:listen(options.port, options.host, function()
        report_listen_result(server, options, log)
    end)
end

if is_main_script() then
    main()
end

return M
