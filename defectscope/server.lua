-- =============================================================================
-- Defectscope - Luvit HTTP server
--
-- Serves the web UI and an inspection API: it generates a synthetic reference
-- board and a test board with injected defects, differences them, detects and
-- classifies the defects, and samples an intensity cutline across both boards.
-- All image and detection work lives in inspect.lua; this layer parses
-- requests, validates parameters, and sends responses.
-- =============================================================================

local http = require("http")
local fs = require("fs")
local path = require("path")
local json = require("json")
local url = require("url")
local uv = require("uv")

local inspect = require("./inspect")
local runtime_label = require("../runtime_label")

-- =============================================================================
-- Constants
-- =============================================================================

local DEFAULT_HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local DEFAULT_PORT = 8118
local MIN_PORT = 1
local MAX_PORT = 65535
local PRIVILEGED_PORT_LIMIT = 1024
local LISTEN_BACKLOG = 128
local EXIT_LISTEN_FAILED = 1
local EXIT_USAGE = 2

local MAX_THRESHOLD = 255
local DEFAULT_THRESHOLD = 40
local MAX_COORDINATE = 100000

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")

local MIME_HTML = "text/html; charset=utf-8"
local MIME_JS = "application/javascript; charset=utf-8"
local MIME_JSON = "application/json; charset=utf-8"
local MIME_BYTES = "application/octet-stream"

local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = MIME_HTML },
    ["/index.html"] = { file = "index.html", mime = MIME_HTML },
    ["/app.js"] = { file = "app.js", mime = MIME_JS },
    ["/plot.js"] = { file = "plot.js", mime = MIME_JS },
}

local USAGE =
    "usage: luvit server.lua [--public | --host ADDR] [--port N] [--help]"

local HELP_TEXT = USAGE .. [[


  --public     listen on all interfaces (0.0.0.0) so other computers
               can connect; there is no authentication
  --host ADDR  listen on one IP address of this computer
               (default 127.0.0.1, local only)
  --port N     TCP port from 1 to 65535 (default 8118)
  --help       show this help

The PORT environment variable sets the default port; --port wins.]]

-- =============================================================================
-- HTTP helpers
-- =============================================================================

local function send_response(res, status, content_type, body)
    res.statusCode = status
    res:setHeader("Content-Type", content_type)
    res:setHeader("Content-Length", #body)
    res:finish(body)
end

local function send_json(res, status, payload)
    send_response(res, status, MIME_JSON, json.stringify(payload))
end

local function send_error(res, status, message)
    send_json(res, status, { error = message })
end

local function serve_static(res, route)
    local file_path = path.join(PUBLIC_DIR, route.file)
    fs.readFile(file_path, function(err, data)
        if err then
            send_error(res, 500, "cannot read " .. route.file .. ": "
                .. tostring(err))
            return
        end
        if route.file:match("%.html$") then
            data = runtime_label.fill(data)
        end
        send_response(res, 200, route.mime, data)
    end)
end

-- =============================================================================
-- Parameter parsing
-- =============================================================================

-- Parses an integer query value within [low, high]. Returns the number, or
-- `fallback` when it is absent, or nil and an error naming the field.
local function parse_int(params, name, fallback, low, high)
    local raw = params[name]
    if raw == nil or raw == "" then
        return fallback
    end
    local value = tonumber(raw)
    if not value or value ~= math.floor(value) then
        return nil, name .. " must be a whole number"
    end
    if value < low or value > high then
        return nil, string.format(
            "%s must be between %d and %d", name, low, high)
    end
    return value
end

-- Parses a finite numeric coordinate. Returns the number, or nil and an
-- error naming the field.
local function parse_coordinate(params, name)
    local raw = params[name]
    local value = tonumber(raw)
    if not value or value ~= value or math.abs(value) > MAX_COORDINATE then
        return nil, name .. " must be a finite number"
    end
    return value
end

-- =============================================================================
-- API handlers
-- =============================================================================

-- Serializes a detected defect list for JSON, keeping only the reported
-- fields in a stable order.
local function format_defects(defects)
    local rows = {}
    for i, defect in ipairs(defects) do
        rows[i] = {
            id = defect.id,
            kind = defect.kind,
            x = defect.x,
            y = defect.y,
            w = defect.w,
            h = defect.h,
            area = defect.area,
        }
    end
    return rows
end

-- GET /api/inspect?seed=&threshold= : run the full pipeline and return the
-- defect list plus image dimensions.
local function handle_inspect(res, params)
    local seed, seed_err = parse_int(params, "seed", 42, 0, MAX_COORDINATE)
    if not seed then
        return send_error(res, 400, seed_err)
    end
    local threshold, thr_err = parse_int(
        params, "threshold", DEFAULT_THRESHOLD, 0, MAX_THRESHOLD)
    if not threshold then
        return send_error(res, 400, thr_err)
    end

    local reference = inspect.generate_reference()
    local test = inspect.make_test(seed)
    local _, mask = inspect.diff(reference, test, threshold)
    local defects = inspect.detect(mask)

    send_json(res, 200, {
        width = inspect.WIDTH,
        height = inspect.HEIGHT,
        seed = seed,
        threshold = threshold,
        count = #defects,
        defects = format_defects(defects),
    })
end

-- GET /api/image?which=reference|test|diff&seed=&threshold= : return the raw
-- RGBA bytes of one board, with its dimensions in headers.
local function handle_image(res, params)
    local which = params.which
    if which ~= "reference" and which ~= "test" and which ~= "diff" then
        return send_error(res, 400,
            "which must be reference, test or diff")
    end
    local seed, seed_err = parse_int(params, "seed", 42, 0, MAX_COORDINATE)
    if not seed then
        return send_error(res, 400, seed_err)
    end
    local threshold, thr_err = parse_int(
        params, "threshold", DEFAULT_THRESHOLD, 0, MAX_THRESHOLD)
    if not threshold then
        return send_error(res, 400, thr_err)
    end

    local buffer
    if which == "reference" then
        buffer = inspect.generate_reference()
    elseif which == "test" then
        buffer = inspect.make_test(seed)
    else
        local reference = inspect.generate_reference()
        local test = inspect.make_test(seed)
        buffer = inspect.diff(reference, test, threshold)
    end

    res:setHeader("X-Image-Width", tostring(inspect.WIDTH))
    res:setHeader("X-Image-Height", tostring(inspect.HEIGHT))
    send_response(res, 200, MIME_BYTES, inspect.image_bytes(buffer))
end

-- GET /api/profile?x1=&y1=&x2=&y2=&seed=&threshold=&samples= : sample the
-- intensity cutline across both boards and report the divergence.
local function handle_profile(res, params)
    local coords = {}
    for _, name in ipairs({ "x1", "y1", "x2", "y2" }) do
        local value, err = parse_coordinate(params, name)
        if not value then
            return send_error(res, 400, err)
        end
        coords[name] = value
    end
    local seed, seed_err = parse_int(params, "seed", 42, 0, MAX_COORDINATE)
    if not seed then
        return send_error(res, 400, seed_err)
    end
    local samples, samples_err = parse_int(
        params, "samples", nil, 2, 4096)
    if samples_err then
        return send_error(res, 400, samples_err)
    end

    local reference = inspect.generate_reference()
    local test = inspect.make_test(seed)
    local profile = inspect.profile(reference, test, {
        x1 = coords.x1,
        y1 = coords.y1,
        x2 = coords.x2,
        y2 = coords.y2,
        samples = samples,
    })
    send_json(res, 200, profile)
end

local API_ROUTES = {
    ["/api/inspect"] = handle_inspect,
    ["/api/image"] = handle_image,
    ["/api/profile"] = handle_profile,
}

-- =============================================================================
-- Request dispatch
-- =============================================================================

local function dispatch_request(req, res)
    local parsed = url.parse(req.url, true)
    local pathname = parsed.pathname or "/"

    if req.method == "GET" then
        local static_route = STATIC_ROUTES[pathname]
        if static_route then
            return serve_static(res, static_route)
        end
        local api = API_ROUTES[pathname]
        if api then
            return api(res, parsed.query or {})
        end
    end

    send_error(res, 404, "not found: " .. req.method .. " " .. pathname)
end

local function safe_dispatch(req, res)
    local ok, err = pcall(dispatch_request, req, res)
    if not ok then
        io.stderr:write("request error: " .. tostring(err) .. "\n")
        send_error(res, 500, "internal server error")
    end
end

-- =============================================================================
-- Command-line options
-- =============================================================================

-- Accepts 0 (an ephemeral port chosen by the OS, used by the tests) as well
-- as a real port, even though the help text advertises the 1..65535 range.
local function parse_port(text)
    local port = tonumber(text)
    local valid = port ~= nil
        and port == math.floor(port)
        and port >= 0
        and port <= MAX_PORT
    if not valid then
        return nil, string.format(
            'invalid port "%s" (expected an integer from %d to %d)',
            tostring(text), MIN_PORT, MAX_PORT)
    end
    return port
end

local function parse_options(argv, port_env)
    local options = { host = DEFAULT_HOST, port = DEFAULT_PORT }
    if port_env and port_env ~= "" then
        local port, err = parse_port(port_env)
        if not port then
            return nil, "PORT environment variable: " .. err
        end
        options.port = port
    end

    local index = 1
    while index <= #argv do
        local flag = argv[index]
        if flag == "--public" then
            options.host = PUBLIC_HOST
        elseif flag == "--host" then
            index = index + 1
            local value = argv[index]
            if not value or value:sub(1, 1) == "-" then
                return nil, "--host requires an address"
            end
            options.host = value
        elseif flag == "--port" then
            index = index + 1
            local port, err = parse_port(argv[index])
            if not port then
                return nil, err
            end
            options.port = port
        elseif flag == "--help" or flag == "-h" then
            options.show_help = true
        else
            return nil, string.format('unknown option "%s"', flag)
        end
        index = index + 1
    end
    return options
end

local function get_script_arguments()
    local luvit_args = args -- luacheck: ignore 113 (luvit global)
    local script_args = {}
    for i = 2, #luvit_args do
        script_args[#script_args + 1] = luvit_args[i]
    end
    return script_args
end

-- =============================================================================
-- Listening
-- =============================================================================

local function bind_and_listen(probe, host, port)
    local ok, bind_result, bind_err = pcall(uv.tcp_bind, probe, host, port)
    if not ok then
        return nil, tostring(bind_result):gsub("^.-:%d+: ", "")
    end
    if not bind_result then
        return nil, bind_err
    end
    local listened, listen_err = uv.listen(probe, LISTEN_BACKLOG, function()
    end)
    if not listened then
        return nil, listen_err
    end
    return true
end

-- Checks that host:port can be listened on before the real server binds it,
-- because luvit's Server:listen swallows bind errors. Calls on_ready() once
-- the probe has closed, or on_error(message).
local function probe_listen_address(host, port, on_ready, on_error)
    local probe = uv.new_tcp()
    local ok, err = bind_and_listen(probe, host, port)
    uv.close(probe, function()
        if ok then
            on_ready()
        else
            on_error(err)
        end
    end)
end

local function get_listen_failure_hint(message, options)
    if message:find("EADDRINUSE", 1, true) then
        local next_port = options.port + 1
        if next_port > MAX_PORT then
            next_port = DEFAULT_PORT
        end
        return string.format(
            "Stop the other process or choose another port: --port %d",
            next_port)
    end
    if message:find("EACCES", 1, true)
        and options.port < PRIVILEGED_PORT_LIMIT then
        return string.format(
            "Ports below %d need root; choose another: --port %d",
            PRIVILEGED_PORT_LIMIT, DEFAULT_PORT)
    end
    if message:find("EADDRNOTAVAIL", 1, true) then
        return "The address is not one of this computer's; "
            .. "use --public or one of its IP addresses"
    end
    return "Check --host and --port, then try again"
end

local function report_listen_failure(options, message)
    io.stderr:write(string.format(
        "error: listen on %s:%d: %s\n%s\n",
        options.host, options.port, message,
        get_listen_failure_hint(message, options)))
end

-- Prints where the server listens. `port` is the real bound port, which
-- differs from options.port when options.port is 0 (an ephemeral port).
local function print_startup_banner(options, port)
    print(string.format(
        "Defectscope running at http://%s:%d/ (%s)",
        options.host, port, runtime_label.text))
    if options.host == DEFAULT_HOST then
        print("Local only. Use --public to allow other computers.")
    elseif options.host == PUBLIC_HOST then
        print("Warning: no authentication; anyone who can reach "
            .. "this port can use it.")
    end
end

local function start_server(options)
    local server = http.createServer(safe_dispatch)
    server:listen(options.port, options.host, function()
        local address = server:address()
        local port = (address and address.port) or options.port
        print_startup_banner(options, port)
    end)
end

-- =============================================================================
-- Entry point
-- =============================================================================

local function main()
    local options, err = parse_options(
        get_script_arguments(), os.getenv("PORT"))
    if not options then
        io.stderr:write("error: ", err, "\n", USAGE, "\n")
        os.exit(EXIT_USAGE)
    end
    if options.show_help then
        print(HELP_TEXT)
        return
    end

    probe_listen_address(options.host, options.port, function()
        start_server(options)
    end, function(message)
        report_listen_failure(options, message)
        os.exit(EXIT_LISTEN_FAILED)
    end)
end

main()
