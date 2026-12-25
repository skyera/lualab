-- =============================================================================
-- Sysmon Live - Luvit HTTP + Server-Sent Events System Monitor
--
-- Samples CPU, memory, network, load, and disk usage once per interval with
-- sysmon_live/probe.lua (LuaJIT FFI + /proc), keeps a short history, and
-- streams every snapshot to browsers over /events (SSE). New subscribers get
-- the history first so their sparklines fill immediately.
--
-- Run: luvit sysmon_live/server.lua [--public] [--port N] [--interval MS] [-v]
-- =============================================================================

local ffi = require("ffi")
local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local timer = require("timer")
local url = require("url")
local uv = require("uv")

local runtime_label = require("../runtime_label")
local logger_mod = require("../pixel_live/logger")
local facts = require("./facts")
local probe = require("./probe")

-- =============================================================================
-- Constants
-- =============================================================================

local DEFAULT_HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local DEFAULT_PORT = 8114
local MIN_PORT = 0
local MAX_PORT = 65535

local DEFAULT_INTERVAL_MS = 1000
local MIN_INTERVAL_MS = 250
local MAX_INTERVAL_MS = 60000
local DEFAULT_HISTORY_SIZE = 60
local NANOSECONDS_PER_SECOND = 1e9
local NANOSECONDS_PER_MILLISECOND = 1e6

local EXIT_STARTUP_FAILED = 1
local EXIT_USAGE = 2

local USAGE = table.concat({
    "usage: luvit sysmon_live/server.lua",
    "[--public | --host ADDR] [--port N] [--interval MS]",
    "[-v | --verbose] [--help]",
}, " ")

-- Disk listing reuses the ffi_duf backends, required only on their own OS
-- because each one declares and loads platform-specific C functions.
local DISK_BACKENDS = {
    Linux = "../ffi_duf_linux",
    Windows = "../ffi_duf_windows",
}

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")

local HTML_MIME = "text/html; charset=utf-8"
local JS_MIME = "application/javascript; charset=utf-8"
local TEXT_MIME = "text/plain; charset=utf-8"

local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = HTML_MIME },
    ["/index.html"] = { file = "index.html", mime = HTML_MIME },
    ["/app.js"] = { file = "app.js", mime = JS_MIME },
    ["/format.js"] = { file = "format.js", mime = JS_MIME },
    ["/summary.js"] = { file = "summary.js", mime = JS_MIME },
    ["/facts_view.js"] = { file = "facts_view.js", mime = JS_MIME },
    ["/theme.js"] = { file = "theme.js", mime = JS_MIME },
}

local M = {}

-- =============================================================================
-- CLI Options
-- =============================================================================

local function parse_integer(raw_value, min_value, max_value)
    local number = tonumber(raw_value)
    local valid = number
        and number == math.floor(number)
        and number >= min_value
        and number <= max_value
    if not valid then
        return nil
    end
    return number
end

local function parse_port(raw_value)
    local port = parse_integer(raw_value, MIN_PORT, MAX_PORT)
    if not port then
        return nil, "invalid port: " .. tostring(raw_value)
    end
    return port
end

local function parse_interval(raw_value)
    local interval = parse_integer(raw_value, MIN_INTERVAL_MS, MAX_INTERVAL_MS)
    if not interval then
        return nil, string.format(
            "invalid interval: %s (expected %d-%d ms)",
            tostring(raw_value),
            MIN_INTERVAL_MS,
            MAX_INTERVAL_MS
        )
    end
    return interval
end

local function set_host(options, value)
    if not value or value == "" then
        return nil, "--host requires an address"
    end
    options.host = value
    return true
end

local function set_port(options, value)
    local port, err = parse_port(value)
    options.port = port
    return port, err
end

local function set_interval(options, value)
    local interval, err = parse_interval(value)
    options.interval_ms = interval
    return interval, err
end

-- Flags that take a value, mapped to the setter that validates it.
local VALUE_FLAGS = {
    ["--host"] = set_host,
    ["--port"] = set_port,
    ["--interval"] = set_interval,
}

local SWITCH_FLAGS = {
    ["--public"] = function(options)
        options.host = PUBLIC_HOST
    end,
    ["-v"] = function(options)
        options.verbose = true
    end,
    ["--verbose"] = function(options)
        options.verbose = true
    end,
    ["-h"] = function(options)
        options.show_help = true
    end,
    ["--help"] = function(options)
        options.show_help = true
    end,
}

local function default_options(env_port)
    local options = {
        host = DEFAULT_HOST,
        port = DEFAULT_PORT,
        interval_ms = DEFAULT_INTERVAL_MS,
        verbose = false,
        show_help = false,
    }
    if env_port and env_port ~= "" then
        local port, err = parse_port(env_port)
        if not port then
            return nil, "PORT env " .. err
        end
        options.port = port
    end
    return options
end

--- Parse CLI argv (array of strings) and an optional PORT env string.
--- Returns an options table, or nil, err for an invalid flag or value.
function M.parse_options(argv, env_port)
    local options, err = default_options(env_port)
    if not options then
        return nil, err
    end
    local i = 1
    while i <= #argv do
        local flag = argv[i]
        if VALUE_FLAGS[flag] then
            i = i + 1
            local ok, value_err = VALUE_FLAGS[flag](options, argv[i])
            if not ok then
                return nil, value_err
            end
        elseif SWITCH_FLAGS[flag] then
            SWITCH_FLAGS[flag](options)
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
    res:setHeader("Cache-Control", "no-store")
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
            send_response(res, 500, TEXT_MIME, "Read error")
            return
        end
        if route.file:match("%.html$") then
            data = runtime_label.fill(data)
        end
        send_response(res, 200, route.mime, data)
    end)
end

-- =============================================================================
-- Server-Sent Events
-- =============================================================================

--- Format one SSE message. `event_name` nil sends the default "message"
--- event; `payload` is JSON-encoded on a single data line.
function M.format_sse_event(event_name, payload)
    local data = "data: " .. json.stringify(payload) .. "\n\n"
    if not event_name then
        return data
    end
    return "event: " .. event_name .. "\n" .. data
end

local function broadcast(state, chunk)
    for res in pairs(state.clients) do
        res:write(chunk)
    end
end

local function remove_client(state, res)
    if not state.clients[res] then
        return
    end
    state.clients[res] = nil
    state.metrics.clients = state.metrics.clients - 1
    state.log:debug("event=sse_close clients=" .. state.metrics.clients)
end

local function handle_events(state, req, res)
    res.statusCode = 200
    res:setHeader("Content-Type", "text/event-stream")
    res:setHeader("Cache-Control", "no-cache")
    res:setHeader("Connection", "keep-alive")
    state.clients[res] = true
    state.metrics.clients = state.metrics.clients + 1
    state.log:debug("event=sse_open clients=" .. state.metrics.clients)
    res:write(M.format_sse_event("history", state.history))
    if state.last_error then
        res:write(M.format_sse_event("sample-error", {
            message = state.last_error,
        }))
    end
    local function cleanup()
        remove_client(state, res)
    end
    req:on("close", cleanup)
    res:on("close", cleanup)
end

-- =============================================================================
-- Sampling
-- =============================================================================

local function record_sample_error(state, err)
    state.metrics.sample_errors = state.metrics.sample_errors + 1
    -- Log each distinct failure once instead of once per interval.
    if state.last_error ~= err then
        state.log:warn("sample failed: " .. err)
    end
    state.last_error = err
    broadcast(state, M.format_sse_event("sample-error", { message = err }))
end

local function record_snapshot(state, snapshot)
    if state.last_error then
        state.log:info("sampling recovered")
        state.last_error = nil
    end
    state.metrics.samples = state.metrics.samples + 1
    state.latest = snapshot
    state.history[#state.history + 1] = snapshot
    if #state.history > state.history_size then
        table.remove(state.history, 1)
    end
    broadcast(state, M.format_sse_event(nil, snapshot))
end

--- Take one sample, store it in the history, and push it to subscribers.
--- Returns the snapshot, or nil, err after broadcasting a sample-error event.
function M.sample_once(state)
    local snapshot, err = state.sampler:sample()
    if not snapshot then
        record_sample_error(state, tostring(err))
        return nil, err
    end
    record_snapshot(state, snapshot)
    return snapshot
end

-- =============================================================================
-- Server
-- =============================================================================

local function build_health(state)
    return {
        samples = state.metrics.samples,
        sample_errors = state.metrics.sample_errors,
        facts_errors = state.metrics.facts_errors,
        clients = state.metrics.clients,
        last_error = state.last_error,
        uptime_s = os.time() - state.started_at,
    }
end

--- Run the facts collector, which may return nil, err or raise.
--- Returns the facts table, or nil, err.
local function run_facts_collector(state)
    local ok, result, err = pcall(state.collect_facts)
    if not ok then
        return nil, tostring(result)
    end
    if not result then
        return nil, tostring(err or "facts collector returned nothing")
    end
    return result
end

--- Return cached facts, collecting them first when none are cached or
--- `refresh` is set. Failures are logged and counted; returns nil, err.
function M.load_facts(state, refresh)
    if state.facts and not refresh then
        return state.facts
    end
    local result, err = run_facts_collector(state)
    if not result then
        state.metrics.facts_errors = state.metrics.facts_errors + 1
        state.log:error("collect facts: " .. err)
        return nil, err
    end
    state.facts = result
    return result
end

local function send_facts(state, res, query)
    local refresh = (query or ""):find("refresh=1") ~= nil
    local result, err = M.load_facts(state, refresh)
    if not result then
        send_json(res, 500, { error = "collect facts: " .. err })
        return
    end
    send_json(res, 200, result)
end

local function send_snapshot(state, res)
    if not state.latest then
        send_json(res, 503, { error = "no sample yet" })
        return
    end
    send_json(res, 200, state.latest)
end

-- GET handlers by path: handler(state, req, res, query_string).
local API_ROUTES = {
    ["/events"] = function(state, req, res)
        handle_events(state, req, res)
    end,
    ["/api/snapshot"] = function(state, _, res)
        send_snapshot(state, res)
    end,
    ["/api/health"] = function(state, _, res)
        send_json(res, 200, build_health(state))
    end,
    ["/api/facts"] = function(state, _, res, query)
        send_facts(state, res, query)
    end,
}

local function route_request(state, req, res)
    local parsed = url.parse(req.url)
    local pathname = parsed.pathname or "/"
    state.log:debug("event=http method=" .. req.method .. " path=" .. pathname)
    if req.method ~= "GET" then
        send_response(res, 405, TEXT_MIME, "Method Not Allowed")
        return
    end
    if API_ROUTES[pathname] then
        API_ROUTES[pathname](state, req, res, parsed.query)
    elseif STATIC_ROUTES[pathname] then
        serve_static(res, STATIC_ROUTES[pathname], state.log)
    else
        send_response(res, 404, TEXT_MIME, "Not Found")
    end
end

local function missing_facts_collector()
    return nil, "no facts collector configured"
end

--- Create the HTTP server without listening or sampling.
--- `options.sampler` needs a sample() method (probe.new_sampler);
--- `options.collect_facts()` returns the /api/facts table or nil, err;
--- `options.logger` and `options.history_size` are optional.
--- Returns the server and its state table.
function M.create_server(options)
    assert(type(options) == "table" and options.sampler,
        "create_server: options.sampler required")
    local state = {
        sampler = options.sampler,
        collect_facts = options.collect_facts or missing_facts_collector,
        facts = nil,
        log = options.logger or logger_mod.new({ verbose = false }),
        history_size = options.history_size or DEFAULT_HISTORY_SIZE,
        history = {},
        clients = {},
        latest = nil,
        last_error = nil,
        started_at = os.time(),
        metrics = {
            samples = 0,
            sample_errors = 0,
            facts_errors = 0,
            clients = 0,
        },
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
    -- luacheck: ignore 113 (luvit global)
    local raw = args or {}
    for i = 2, #raw do
        result[#result + 1] = raw[i]
    end
    return result
end

local function is_main_script()
    local script = args and args[1] -- luacheck: ignore 113 (luvit)
    if type(script) ~= "string" then
        return false
    end
    -- Anchor on a path separator so test_server.lua does not match.
    return script == "server.lua"
        or script:match("[/\\]server%.lua$") ~= nil
end

local function fail_startup(log, message)
    log:error(message)
    os.exit(EXIT_STARTUP_FAILED)
end

local function monotonic_seconds()
    return uv.hrtime() / NANOSECONDS_PER_SECOND
end

--- Build the platform sampler. Returns it, or nil, err on an unsupported OS
--- or when the platform counters or disk backend cannot be loaded.
local function build_platform_sampler()
    local backend_name = DISK_BACKENDS[ffi.os]
    local read_counters, err = probe.platform_reader(ffi.os)
    if not read_counters or not backend_name then
        return nil, err or ("no disk backend for " .. ffi.os)
    end
    local ok, backend = pcall(require, backend_name)
    if not ok then
        return nil, "load disk backend " .. backend_name .. ": "
            .. tostring(backend)
    end
    return probe.new_sampler({
        read_counters = read_counters,
        list_mounts = backend.get_mounts,
        clock = monotonic_seconds,
        local_fs = require("../ffi_duf_shared").LOCAL_FS,
    })
end

--- Return true when `host` only accepts connections from this machine.
function M.is_loopback_host(host)
    return host == "localhost" or host == "::1"
        or host:match("^127%.") ~= nil
end

--- Load hwinfo_tui (Linux only). Returns the module, or nil, err.
local function load_hwinfo()
    if ffi.os ~= "Linux" then
        return nil, "hwinfo_tui supports Linux only"
    end
    -- hwinfo_tui finds termkit via arg[0], which under Luvit is this
    -- server script, so put the repo folder on the module search path.
    package.path = path.join(BASE_DIR, "..") .. "/?.lua;" .. package.path
    local ok, module_or_err = pcall(require, "../hwinfo_tui")
    if not ok then
        return nil, "load hwinfo_tui: " .. tostring(module_or_err)
    end
    return module_or_err
end

-- fs.readFileSync returns nil, err for a missing file; keep only the data.
local function read_file_or_nil(file_path)
    return (fs.readFileSync(file_path))
end

-- fs.readdirSync raises on a missing directory instead of returning nil.
local function list_dir_or_nil(dir_path)
    local ok, entries = pcall(fs.readdirSync, dir_path)
    if ok and type(entries) == "table" then
        return entries
    end
    return nil
end

--- Build the /api/facts collector. MAC addresses are masked unless the
--- server listens on loopback only.
local function build_facts_collector(options, log)
    local hwinfo, hwinfo_err = load_hwinfo()
    if not hwinfo then
        log:warn("hardware details unavailable (summary still served): "
            .. hwinfo_err)
    end
    local redact = not M.is_loopback_host(options.host)
    if redact then
        log:info("non-loopback host: masking MAC addresses in /api/facts")
    end
    return function()
        return facts.collect({
            os_name = ffi.os,
            hwinfo = hwinfo,
            hwinfo_error = hwinfo_err,
            getenv = os.getenv,
            read_file = read_file_or_nil,
            list_dir = list_dir_or_nil,
            interfaces = uv.interface_addresses(),
            redact = redact,
        })
    end
end

local function collect_startup_facts(state)
    state.log:info("phase=collect_facts")
    local started = uv.hrtime()
    if M.load_facts(state, true) then
        local elapsed_ms = (uv.hrtime() - started)
            / NANOSECONDS_PER_MILLISECOND
        state.log:info(string.format("facts ready in %.0f ms", elapsed_ms))
    end
end

--- Log the ready URL, or log the bind error and exit. Luvit runs the
--- listen callback even when bind fails (e.g. EADDRINUSE) and emits no
--- "error" event; address() then returns nil, err.
local function report_listen_result(server, options, log)
    local addr, bind_err = server:address()
    if not addr then
        fail_startup(log, string.format(
            "listen on %s:%d failed: %s; pick another --port",
            options.host,
            options.port,
            tostring(bind_err)
        ))
    end
    log:info(string.format("ready=http://%s:%d/", options.host, addr.port))
end

local function start_sampling(state, options)
    state.log:info("phase=first_sample")
    local snapshot, err = M.sample_once(state)
    if not snapshot then
        state.log:warn("first sample failed; will retry: " .. tostring(err))
    end
    if snapshot and not snapshot.net then
        state.log:info("network rates unavailable on " .. ffi.os)
    end
    timer.setInterval(options.interval_ms, function()
        M.sample_once(state)
    end)
end

local function read_cli_options()
    local options, err = M.parse_options(get_cli_args(), os.getenv("PORT"))
    if not options then
        io.stderr:write("error: " .. err .. "\n" .. USAGE .. "\n")
        os.exit(EXIT_USAGE)
    end
    return options
end

local function main()
    local options = read_cli_options()
    if options.show_help then
        print(USAGE)
        return
    end
    local log = logger_mod.new({ verbose = options.verbose })
    log:info("phase=init_probe os=" .. ffi.os)
    local sampler, sampler_err = build_platform_sampler()
    if not sampler then
        fail_startup(log, "start sampler: " .. sampler_err)
    end
    local server, state = M.create_server({
        sampler = sampler,
        logger = log,
        collect_facts = build_facts_collector(options, log),
    })
    collect_startup_facts(state)
    start_sampling(state, options)
    log:info(string.format(
        "phase=listen host=%s port=%d interval_ms=%d verbose=%s",
        options.host,
        options.port,
        options.interval_ms,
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
