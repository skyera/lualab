-- =============================================================================
-- SSH Term - Luvit Web SSH Terminal
--
-- Serves a browser UI with a saved-server sidebar. Clicking a server opens a
-- tab with an xterm.js terminal; the tab's WebSocket (/ws?id=...) is bridged
-- to an `ssh` process running in a real PTY (see pty.lua). The server list
-- is kept in servers.json via the REST API under /api/servers.
--
-- Wire protocol on /ws:
--   server -> browser  binary frame  raw terminal output
--   server -> browser  text frame    {"t":"exit","code":N} | {"t":"error",...}
--   browser -> server  text frame    {"t":"in","d":"..."}
--                                    {"t":"resize","cols":N,"rows":N}
--
-- Binds 127.0.0.1 by default: anyone who can reach this port gets a shell
-- prompt of this machine's ssh client.
-- =============================================================================

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local url = require("url")

local runtime_label = require("../runtime_label")
local logger_mod = require("../pixel_live/logger")
local ws = require("../pixel_live/ws")
local pty = require("./pty")
local servers_mod = require("./servers")

local DEFAULT_HOST = "127.0.0.1"
local LOOPBACK_HOSTS = { ["127.0.0.1"] = true, ["::1"] = true }
local DEFAULT_PORT = 8113
local MIN_PORT = 0
local MAX_PORT = 65535
local MAX_BODY_BYTES = 16 * 1024
local MAX_RX_BUFFER = 256 * 1024
-- Output frames are split well below the codec's 65535-byte frame limit.
local OUTPUT_CHUNK_BYTES = 16 * 1024
local EXIT_STARTUP_FAILED = 1
local EXIT_USAGE = 2

local USAGE = table.concat({
    "usage: luvit ssh_term/server.lua",
    "[--host ADDR] [--port N] [--data FILE] [-v | --verbose] [--help]",
}, " ")

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")
local DEFAULT_DATA_FILE = path.join(BASE_DIR, "servers.json")

local MIME_HTML = "text/html; charset=utf-8"
local MIME_JS = "application/javascript; charset=utf-8"
local MIME_CSS = "text/css; charset=utf-8"
local MIME_TEXT = "text/plain; charset=utf-8"

local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = MIME_HTML },
    ["/app.js"] = { file = "app.js", mime = MIME_JS },
    ["/vendor/xterm.js"] = { file = "vendor/xterm.js", mime = MIME_JS },
    ["/vendor/xterm.css"] = { file = "vendor/xterm.css", mime = MIME_CSS },
}

local M = {}

-- =============================================================================
-- CLI Options
-- =============================================================================

local function parse_port(raw_value)
    local number = tonumber(raw_value)
    local valid = number
        and number == math.floor(number)
        and number >= MIN_PORT
        and number <= MAX_PORT
    if not valid then
        return nil, "invalid port: " .. tostring(raw_value)
    end
    return number
end

local function read_option_value(argv, index, flag)
    local value = argv[index]
    if not value or value == "" then
        return nil, flag .. " requires a value"
    end
    return value
end

local OPTION_SETTERS = {
    ["--host"] = function(options, value)
        options.host = value
        return true
    end,
    ["--port"] = function(options, value)
        local port, err = parse_port(value)
        options.port = port
        return port ~= nil, err
    end,
    ["--data"] = function(options, value)
        options.data_file = value
        return true
    end,
}

--- Parse CLI `argv` (array of strings) into an option table.
--- Returns options, or nil, err on an unknown flag or invalid value.
function M.parse_options(argv)
    local options = {
        host = DEFAULT_HOST,
        port = DEFAULT_PORT,
        data_file = DEFAULT_DATA_FILE,
        verbose = false,
        show_help = false,
    }
    local i = 1
    while i <= #argv do
        local flag = argv[i]
        local setter = OPTION_SETTERS[flag]
        if setter then
            i = i + 1
            local value, err = read_option_value(argv, i, flag)
            if not value then
                return nil, err
            end
            local ok, set_err = setter(options, value)
            if not ok then
                return nil, set_err
            end
        elseif flag == "-v" or flag == "--verbose" then
            options.verbose = true
        elseif flag == "-h" or flag == "--help" then
            options.show_help = true
        else
            return nil, "unknown option: " .. tostring(flag)
        end
        i = i + 1
    end
    return options
end

-- =============================================================================
-- HTTP Helpers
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
            send_response(res, 500, MIME_TEXT, "Read error: " .. route.file)
            return
        end
        if route.file:match("%.html$") then
            data = runtime_label.fill(data)
        end
        send_response(res, 200, route.mime, data)
    end)
end

--- Collect the request body (max MAX_BODY_BYTES) and call
--- `on_done(body)` or `on_done(nil, err)` exactly once.
local function read_body(req, on_done)
    local chunks = {}
    local total = 0
    local failed = false
    req:on("data", function(chunk)
        if failed then
            return
        end
        total = total + #chunk
        if total > MAX_BODY_BYTES then
            failed = true
            on_done(nil, "request body too large")
            return
        end
        chunks[#chunks + 1] = chunk
    end)
    req:on("end", function()
        if not failed then
            on_done(table.concat(chunks))
        end
    end)
end

-- =============================================================================
-- Server List API
-- =============================================================================

local function find_server(state, server_id)
    for index, entry in ipairs(state.servers) do
        if entry.id == server_id then
            return entry, index
        end
    end
    return nil
end

local function save_servers(state)
    local ok, err = servers_mod.save(state.data_file, state.servers)
    if not ok then
        state.log:error("save servers: " .. err)
        return nil, err
    end
    state.log:debug("event=saved path=" .. state.data_file)
    return true
end

local function parse_server_body(raw)
    local ok, payload = pcall(json.parse, raw)
    if not ok or type(payload) ~= "table" then
        return nil, "invalid JSON body"
    end
    return servers_mod.validate(payload)
end

local function handle_add_server(state, req, res)
    read_body(req, function(raw, read_err)
        if not raw then
            send_json(res, 413, { error = read_err })
            return
        end
        local entry, err = parse_server_body(raw)
        if not entry then
            send_json(res, 400, { error = err })
            return
        end
        entry.id = servers_mod.next_id(state.servers)
        state.servers[#state.servers + 1] = entry
        local saved, save_err = save_servers(state)
        if not saved then
            table.remove(state.servers)
            send_json(res, 500, { error = save_err })
            return
        end
        state.log:info("event=server_added id=" .. entry.id
            .. " host=" .. entry.host)
        send_json(res, 201, entry)
    end)
end

local function handle_delete_server(state, res, server_id)
    local entry, index = find_server(state, server_id)
    if not entry then
        send_json(res, 404, { error = "server not found: " .. server_id })
        return
    end
    table.remove(state.servers, index)
    local saved, save_err = save_servers(state)
    if not saved then
        table.insert(state.servers, index, entry)
        send_json(res, 500, { error = save_err })
        return
    end
    send_json(res, 200, { ok = true })
end

-- =============================================================================
-- Terminal WebSocket Bridge
-- =============================================================================

--- Split `data` into pieces of at most `size` bytes (array of strings).
function M.split_chunks(data, size)
    local pieces = {}
    for start = 1, #data, size do
        pieces[#pieces + 1] = data:sub(start, start + size - 1)
    end
    return pieces
end

local function send_control(link, payload)
    local frame = ws.encode_frame(json.stringify(payload), ws.OP_TEXT)
    link.socket:write(frame)
end

local function send_output(link, data)
    for _, piece in ipairs(M.split_chunks(data, OUTPUT_CHUNK_BYTES)) do
        link.socket:write(ws.encode_frame(piece, ws.OP_BINARY))
    end
end

--- Send a close frame, then destroy the socket once it has been written.
local function close_link(link)
    if link.closing then
        return
    end
    link.closing = true
    link.socket:write(ws.encode_frame("", ws.OP_CLOSE), function()
        link.socket:destroy()
    end)
end

local CLIENT_MESSAGE_HANDLERS = {
    ["in"] = function(link, message)
        if type(message.d) == "string" then
            link.session:write(message.d)
        end
    end,
    resize = function(link, message)
        local ok, err = link.session:resize(message.cols, message.rows)
        if not ok then
            link.log:debug("event=resize_failed session=" .. link.id
                .. " err=" .. tostring(err))
        end
    end,
}

local function dispatch_client_message(link, payload)
    local ok, message = pcall(json.parse, payload)
    local handler = ok
        and type(message) == "table"
        and CLIENT_MESSAGE_HANDLERS[message.t]
    if not handler or not link.session then
        link.log:debug("event=ws_bad_message session=" .. link.id)
        return
    end
    handler(link, message)
end

local function handle_client_frame(link, frame)
    if frame.opcode == ws.OP_TEXT then
        dispatch_client_message(link, frame.payload)
    elseif frame.opcode == ws.OP_PING then
        link.socket:write(ws.encode_frame(frame.payload, ws.OP_PONG))
    elseif frame.opcode == ws.OP_CLOSE then
        close_link(link)
    end
end

local function drain_client_buffer(link)
    while #link.buffer > 0 and not link.closing do
        local frame, consumed = ws.decode_frame(link.buffer)
        if not frame then
            if consumed then
                link.log:warn("event=ws_frame_error session=" .. link.id
                    .. " err=" .. tostring(consumed))
                link.socket:destroy()
            end
            return
        end
        link.buffer = link.buffer:sub(consumed + 1)
        handle_client_frame(link, frame)
    end
end

local function on_link_closed(state, link)
    if not state.links[link.id] then
        return
    end
    state.links[link.id] = nil
    if link.session then
        link.session:kill()
    end
    state.log:info("event=ws_closed session=" .. link.id)
end

local function attach_link_socket(state, link)
    link.socket:on("data", function(chunk)
        link.buffer = link.buffer .. chunk
        if #link.buffer > MAX_RX_BUFFER then
            link.log:warn("event=ws_buffer_overflow session=" .. link.id)
            link.socket:destroy()
            return
        end
        drain_client_buffer(link)
    end)
    link.socket:on("close", function()
        on_link_closed(state, link)
    end)
    link.socket:on("error", function(err)
        link.log:debug("event=ws_socket_error session=" .. link.id
            .. " err=" .. tostring(err))
        on_link_closed(state, link)
    end)
end

local function on_session_exit(link, code, signal)
    link.session = nil
    link.log:info(string.format(
        "event=session_exit session=%s code=%s signal=%s",
        link.id,
        tostring(code),
        tostring(signal)
    ))
    if link.closing then
        return
    end
    send_control(link, { t = "exit", code = code, signal = signal })
    close_link(link)
end

local function start_ssh_session(link, entry, query)
    local args = servers_mod.build_ssh_args(entry)
    local size = { cols = query.cols, rows = query.rows }
    local session, err = pty.spawn("ssh", args, size, {
        on_output = function(data)
            if not link.closing then
                send_output(link, data)
            end
        end,
        on_exit = function(code, signal)
            on_session_exit(link, code, signal)
        end,
    })
    if not session then
        link.log:error("start ssh session=" .. link.id .. ": " .. err)
        send_control(link, { t = "error", message = err })
        close_link(link)
        return
    end
    link.session = session
    link.log:info(string.format(
        "event=session_open session=%s target=%s port=%d pid=%d",
        link.id,
        args[#args],
        entry.port,
        session.pid
    ))
end

local function accept_websocket(req, res)
    local upgrade = (req.headers["upgrade"] or ""):lower()
    local key = req.headers["sec-websocket-key"]
    if upgrade ~= "websocket" or not key then
        send_response(res, 400, MIME_TEXT, "Bad WebSocket upgrade request")
        return nil
    end
    local handshake, err = ws.build_handshake_response(key)
    if not handshake then
        send_response(res, 400, MIME_TEXT, "Invalid WebSocket key")
        return nil, err
    end
    req.socket:removeAllListeners("data")
    req.socket:write(handshake)
    return req.socket
end

local function handle_terminal_upgrade(state, req, res, query)
    local entry = find_server(state, tostring(query.id or ""))
    if not entry then
        send_response(res, 404, MIME_TEXT, "Unknown server id")
        return
    end
    local socket, err = accept_websocket(req, res)
    if not socket then
        state.log:warn("event=ws_rejected reason=" .. tostring(err))
        return
    end
    state.next_link_id = state.next_link_id + 1
    local link = {
        id = tostring(state.next_link_id),
        socket = socket,
        buffer = "",
        log = state.log,
    }
    state.links[link.id] = link
    attach_link_socket(state, link)
    start_ssh_session(link, entry, query)
end

-- =============================================================================
-- Server Construction
-- =============================================================================

local function count_links(links)
    local total = 0
    for _ in pairs(links) do
        total = total + 1
    end
    return total
end

local function route_api(state, req, res, pathname)
    if pathname == "/api/servers" then
        if req.method == "GET" then
            send_json(res, 200, state.servers)
        elseif req.method == "POST" then
            handle_add_server(state, req, res)
        else
            send_json(res, 405, { error = "method not allowed" })
        end
        return true
    end
    local server_id = pathname:match("^/api/servers/([%w]+)$")
    if server_id and req.method == "DELETE" then
        handle_delete_server(state, res, server_id)
        return true
    end
    if pathname == "/api/health" and req.method == "GET" then
        local sessions = count_links(state.links)
        send_json(res, 200, { ok = true, sessions = sessions })
        return true
    end
    return false
end

local function route_request(state, req, res)
    local parsed = url.parse(req.url, true)
    local pathname = parsed.pathname or "/"
    state.log:debug("event=http method=" .. req.method .. " path=" .. pathname)
    if req.method == "GET" and pathname == "/ws" then
        handle_terminal_upgrade(state, req, res, parsed.query or {})
        return
    end
    if route_api(state, req, res, pathname) then
        return
    end
    local route = req.method == "GET" and STATIC_ROUTES[pathname]
    if route then
        serve_static(res, route, state.log)
        return
    end
    send_response(res, 404, MIME_TEXT, "Not Found")
end

local function load_server_list(data_file, log)
    log:info("phase=load_servers path=" .. data_file)
    local list, created_or_err = servers_mod.load(data_file)
    if not list then
        return nil, created_or_err
    end
    if created_or_err then
        log:info("no server list yet; it will be created on first add: "
            .. data_file)
    else
        log:info(string.format("loaded %d servers", #list))
    end
    return list
end

--- Create the SSH Term HTTP server. `options` accepts `data_file` and
--- `logger`. Returns server, state, or nil, err when the saved server
--- list cannot be loaded (the file is never replaced in that case).
function M.create_server(options)
    local opts = options or {}
    local log = opts.logger or logger_mod.new({ verbose = false })
    local data_file = opts.data_file or DEFAULT_DATA_FILE
    local list, err = load_server_list(data_file, log)
    if not list then
        return nil, err
    end
    local state = {
        servers = list,
        data_file = data_file,
        links = {},
        next_link_id = 0,
        log = log,
    }
    local server = http.createServer(function(req, res)
        route_request(state, req, res)
    end)
    return server, state
end

-- =============================================================================
-- Entry Point
-- =============================================================================

local function get_cli_args()
    local result = {}
    local raw = args or {} -- luacheck: ignore 113 (luvit global)
    for i = 2, #raw do
        result[#result + 1] = raw[i]
    end
    return result
end

local function is_main_script()
    local script = args and args[1] -- luacheck: ignore 113 (luvit)
    return type(script) == "string"
        and script:match("ssh_term[/\\]server%.lua$") ~= nil
end

local function fail_startup(log, message)
    log:error(message)
    os.exit(EXIT_STARTUP_FAILED)
end

local function start_listening(server, options, log)
    server:on("error", function(listen_err)
        fail_startup(log, string.format(
            "listen on %s:%d failed: %s",
            options.host,
            options.port,
            tostring(listen_err)
        ))
    end)
    if not LOOPBACK_HOSTS[options.host] then
        log:warn("binding " .. options.host .. ": anyone who can reach "
            .. "this port can open ssh sessions from this machine")
    end
    log:info(string.format("phase=listen host=%s port=%d",
        options.host, options.port))
    -- Luvit runs this callback even when bind fails (e.g. EADDRINUSE) and
    -- emits no "error" event; address() then returns nil, err.
    server:listen(options.port, options.host, function()
        local address, bind_err = server:address()
        if not address then
            fail_startup(log, string.format(
                "listen on %s:%d failed: %s; pick another --port",
                options.host,
                options.port,
                tostring(bind_err)
            ))
        end
        log:info(string.format("ready=http://%s:%d/",
            options.host, address.port))
    end)
end

local function main()
    local options, err = M.parse_options(get_cli_args())
    if not options then
        io.stderr:write("error: " .. err .. "\n" .. USAGE .. "\n")
        os.exit(EXIT_USAGE)
    end
    if options.show_help then
        print(USAGE)
        return
    end
    local log = logger_mod.new({ verbose = options.verbose })
    log:info("phase=check_pty_support")
    local supported, support_err = pty.check_support()
    if not supported then
        fail_startup(log, support_err)
    end
    local server, create_err = M.create_server({
        data_file = options.data_file,
        logger = log,
    })
    if not server then
        fail_startup(log, create_err
            .. "\nfix or move the file, or start with --data OTHER_FILE")
    end
    start_listening(server, options, log)
end

if is_main_script() then
    main()
end

return M
