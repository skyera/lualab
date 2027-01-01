-- =============================================================================
-- feeds - Luvit HTTP Server
--
-- An RSS and Atom reader. Downloads run in the background and articles are
-- kept in SQLite, so reading and searching work offline. It listens only on
-- this computer: anyone who can reach it could make it open any address.
-- =============================================================================

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local querystring = require("querystring")
local timer = require("timer")
local url = require("url")
local uv = require("uv")

local runtime_label = require("../runtime_label")
local logger_mod = require("../pixel_live/logger")
local api = require("./api")
local config_mod = require("./config")
local fetcher = require("./fetcher")
local parser = require("./parser")
local proxy_mod = require("./proxy")
local refresher_mod = require("./refresher")
local store_mod = require("./store")
local wiki = require("./wiki")

local HOST = "127.0.0.1"
local DEFAULT_PORT = 8120
local DEFAULT_INTERVAL_MINUTES = 30
local DEFAULT_WIKI = "http://127.0.0.1:8115"
local CHECK_INTERVAL_MS = 60 * 1000
local MAX_BODY_BYTES = 64 * 1024
local EXIT_FAILED = 1
local EXIT_USAGE = 2

local USAGE = [[
usage: luvit feeds/server.lua [options]

Reads RSS and Atom feeds in the browser. Needs curl and SQLite.

  --port N           TCP port (default 8120)
  --interval N       minutes between checks of each feed (default 30)
  --db FILE          database with your feeds and articles
  --config FILE      settings file
  --wiki ADDRESS     your Leaf Wiki (default http://127.0.0.1:8115)
  --no-proxy         connect directly, whatever the proxy settings say
  --sqlite-list      list the SQLite libraries found, then exit
  --sqlite-select    choose a SQLite library, save it, then exit
  --sqlite-dll FILE  use this SQLite library for this run
  -v, --verbose      log requests and refreshes to stderr
  -h, --help         show this help

A SQLite library is taken from --sqlite-dll, then FEEDS_SQLITE3, then the
settings file.]]

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
local RAW_ARGS = args or {}
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")
local ROOT = path.resolve(BASE_DIR, ".."):gsub("\\", "/")

local SCRIPT_MIME = "application/javascript; charset=utf-8"
local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = "text/html; charset=utf-8" },
    ["/app.js"] = { file = "app.js", mime = SCRIPT_MIME },
    ["/format.js"] = { file = "format.js", mime = SCRIPT_MIME },
    ["/extract.js"] = { file = "extract.js", mime = SCRIPT_MIME },
    ["/fulltext.js"] = { file = "fulltext.js", mime = SCRIPT_MIME },
    ["/keys.js"] = { file = "keys.js", mime = SCRIPT_MIME },
    ["/markdown.js"] = { file = "markdown.js", mime = SCRIPT_MIME },
    ["/render.js"] = { file = "render.js", mime = SCRIPT_MIME },
    ["/requests.js"] = { file = "requests.js", mime = SCRIPT_MIME },
    ["/sanitize.js"] = { file = "sanitize.js", mime = SCRIPT_MIME },
    ["/suggestions.js"] = { file = "suggestions.js", mime = SCRIPT_MIME },
    ["/tools.js"] = { file = "tools.js", mime = SCRIPT_MIME },
    ["/style.css"] = { file = "style.css", mime = "text/css; charset=utf-8" },
}

-- Articles come from strangers. sanitize.js cleans them; this makes the
-- browser refuse any script that it might miss.
local CONTENT_POLICY = "default-src 'none'; script-src 'self'; "
    .. "style-src 'self'; connect-src 'self'; img-src http: https: data:; "
    .. "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

-- =============================================================================
-- Messages
-- =============================================================================

local function announce(message)
    io.stdout:write("feeds: " .. message .. "\n")
    io.stdout:flush()
end

local function fail(message, exit_code)
    io.stderr:write("error: " .. message .. "\n")
    io.stderr:flush()
    os.exit(exit_code)
end

--- Replaces Luvit's print for the shared SQLite code: that one fails when
--- output goes to a file on Windows, and can lose text at exit.
local function print_to_stdout(...)
    local fields = {}
    for index = 1, select("#", ...) do
        fields[index] = tostring((select(index, ...)))
    end
    io.stdout:write(table.concat(fields, "\t"), "\n")
    io.stdout:flush()
end

-- =============================================================================
-- CLI Options
-- =============================================================================

local NUMBER_FLAGS = {
    ["--port"] = { key = "port", min = 0, max = 65535 },
    ["--interval"] = { key = "interval", min = 5, max = 10080 },
}

local TEXT_FLAGS = {
    ["--db"] = "db",
    ["--config"] = "config",
    ["--sqlite-dll"] = "sqlite_dll",
    ["--wiki"] = "wiki",
}

local SWITCHES = {
    ["--no-proxy"] = "no_proxy",
    ["--sqlite-list"] = "sqlite_list",
    ["--sqlite-select"] = "sqlite_select",
    ["-v"] = "verbose",
    ["--verbose"] = "verbose",
    ["-h"] = "show_help",
    ["--help"] = "show_help",
}

local function parse_number(flag, raw_value)
    local rule = NUMBER_FLAGS[flag]
    local number = tostring(raw_value):match("^%d+$") and tonumber(raw_value)
    if not number or number < rule.min or number > rule.max then
        return nil, string.format(
            "%s needs a whole number from %d to %d, got: %s",
            flag,
            rule.min,
            rule.max,
            tostring(raw_value)
        )
    end
    return number
end

--- Parse `argv` into an option table, or return nil, err.
local function parse_options(argv)
    local options = {
        port = DEFAULT_PORT,
        interval = DEFAULT_INTERVAL_MINUTES,
        wiki = DEFAULT_WIKI,
    }
    local i = 1
    while i <= #argv do
        local argument = argv[i]
        if SWITCHES[argument] then
            options[SWITCHES[argument]] = true
        elseif NUMBER_FLAGS[argument] then
            i = i + 1
            local number, err = parse_number(argument, argv[i])
            if not number then
                return nil, err
            end
            options[NUMBER_FLAGS[argument].key] = number
        elseif TEXT_FLAGS[argument] then
            i = i + 1
            if not argv[i] or argv[i] == "" or argv[i]:sub(1, 2) == "--" then
                return nil, argument .. " needs a value"
            end
            options[TEXT_FLAGS[argument]] = argv[i]
        else
            return nil, "unknown option: " .. argument
        end
        i = i + 1
    end
    if not wiki.is_valid_address(options.wiki) then
        return nil, "--wiki needs an address such as " .. DEFAULT_WIKI
            .. ", got: " .. options.wiki
    end
    return options
end

-- =============================================================================
-- HTTP Responses
-- =============================================================================

--- Send `body`. `headers` can add to the usual headers.
local function send_response(res, status, content_type, body, headers)
    res.statusCode = status
    for name, value in pairs(headers or {}) do
        res:setHeader(name, value)
    end
    res:setHeader("Content-Type", content_type)
    res:setHeader("Content-Length", #body)
    res:setHeader("Cache-Control", "no-store")
    res:setHeader("Content-Security-Policy", CONTENT_POLICY)
    res:setHeader("X-Content-Type-Options", "nosniff")
    res:setHeader("Referrer-Policy", "no-referrer")
    res:finish(body)
end

local function send_text(res, status, text)
    send_response(res, status, "text/plain; charset=utf-8", text .. "\n")
end

local function serve_static(res, route, log)
    local file_path = path.join(PUBLIC_DIR, route.file)
    fs.readFile(file_path, function(err, data)
        if err then
            log:error("read " .. file_path .. ": " .. tostring(err))
            send_text(res, 500, "Cannot read " .. route.file)
            return
        end
        if route.file:match("%.html$") then
            data = runtime_label.fill(data)
        end
        send_response(res, 200, route.mime, data)
    end)
end

-- =============================================================================
-- HTTP Requests
-- =============================================================================

--- Return an HTTP status and reason when another website may have caused
--- the request, or nil. A web page can point its own domain at 127.0.0.1;
--- checking the Host header stops it from reading local servers.
local function find_rejection(req)
    local host = req.headers["host"] or ""
    local name = host:match("^[^:]*"):lower()
    if name ~= "localhost" and name ~= HOST then
        return 403, "Open this server as localhost or 127.0.0.1"
    end
    if req.method == "GET" then
        return nil
    end
    local origin = req.headers["origin"]
    if origin and origin ~= "http://" .. host then
        return 403, "This request came from another website"
    end
    -- Other websites cannot send JSON here without asking first.
    local content_type = req.headers["content-type"] or ""
    if not content_type:match("^application/json") then
        return 415, "Send JSON"
    end
end

--- Collect a request body and call `callback(body)`, or answer 413 when it
--- has more than `max_bytes`.
local function read_body(req, res, max_bytes, callback)
    local chunks, size = {}, 0
    req:on("data", function(chunk)
        local was_too_large = size > max_bytes
        size = size + #chunk
        if size <= max_bytes then
            chunks[#chunks + 1] = chunk
        elseif not was_too_large then
            send_text(res, 413, "The request is too large")
        end
    end)
    req:on("end", function()
        if size <= max_bytes then
            callback(table.concat(chunks))
        end
    end)
end

local function run_api_route(res, context, route, input)
    local function reply(status, value)
        if type(value) == "string" then
            send_text(res, status, value)
        elseif value.content then
            send_response(res, status, value.mime, value.content,
                value.headers)
        else
            send_response(res, status, "application/json",
                json.stringify(value))
        end
    end
    local ok, err = pcall(route, context, input, reply)
    if not ok then
        context.log:error("answer request: " .. tostring(err))
        send_text(res, 500, "The server failed; see its log")
    end
end

local function serve_api(req, res, context, pathname, query_text)
    local route = api.ROUTES[req.method .. " " .. pathname]
    if req.method == "GET" then
        local query = querystring.parse(query_text or "")
        for _, value in pairs(query) do
            -- A repeated query parameter arrives as a table.
            if type(value) ~= "string" then
                send_text(res, 400, "Repeated query parameter")
                return
            end
        end
        run_api_route(res, context, route, query)
        return
    end
    local max_bytes = api.BODY_LIMITS[pathname] or MAX_BODY_BYTES
    read_body(req, res, max_bytes, function(body)
        local input = json.parse(body)
        if type(input) ~= "table" then
            send_text(res, 400, "Invalid JSON")
            return
        end
        run_api_route(res, context, route, input)
    end)
end

local function create_server(context)
    local log = context.log
    return http.createServer(function(req, res)
        local parsed = url.parse(req.url)
        local pathname = parsed.pathname or "/"
        log:debug("event=http method=" .. req.method .. " path=" .. pathname)
        local status, reason = find_rejection(req)
        if status then
            send_text(res, status, reason)
            return
        end
        if api.ROUTES[req.method .. " " .. pathname] then
            serve_api(req, res, context, pathname, parsed.query)
        elseif req.method == "GET" and STATIC_ROUTES[pathname] then
            serve_static(res, STATIC_ROUTES[pathname], log)
        else
            send_text(res, 404, "Not found")
        end
    end)
end

-- =============================================================================
-- Files and SQLite
-- =============================================================================

--- Load sqlite_setup.lua with plain Lua's require, which searches
--- package.path; Luvit gives each of its own modules another one.
local function load_sqlite_setup()
    for _, folder in ipairs({ "/", "/dictionary_web/", "/wiki_web/" }) do
        package.path = ROOT .. folder .. "?.lua;" .. package.path
    end
    _G.print = print_to_stdout -- luacheck: ignore 122 (see above)
    return assert(loadfile(ROOT .. "/feeds/sqlite_setup.lua"))()
end

--- Return the default folder for one kind of file.
local function find_user_folder(setup, windows_name, posix_name, fallback)
    if setup.is_windows then
        return assert(setup.getenv(windows_name),
            windows_name .. " is not set") .. "/lualab-feeds"
    end
    local home = setup.getenv("HOME") or "."
    return (setup.getenv(posix_name) or home .. fallback) .. "/lualab-feeds"
end

local function find_paths(setup, options)
    local config_path = options.config or find_user_folder(
        setup, "APPDATA", "XDG_CONFIG_HOME", "/.config"
    ) .. "/config.json"
    local database_path = options.db or find_user_folder(
        setup, "LOCALAPPDATA", "XDG_DATA_HOME", "/.local/share"
    ) .. "/feeds.db"
    return setup.resolve_path(config_path), setup.resolve_path(database_path)
end

local function save_library_choice(config_path, config, library_path)
    config.sqlite_dll = library_path
    local saved, err = config_mod.write(config_path, config)
    if not saved then
        fail(err, EXIT_FAILED)
    end
    announce("saved the SQLite choice in " .. config_path)
end

--- Load SQLite and remember which library was used, so that a later change
--- of PATH cannot switch it unnoticed.
local function prepare_sqlite(setup, options, config_path, log)
    local config, config_err = config_mod.read(config_path)
    if not config then
        fail(config_err, EXIT_FAILED)
    end
    local ok, info = pcall(
        setup.load_library, ROOT, options, config, announce,
        function(message)
            log:warn(message)
        end
    )
    if not ok then
        fail("load SQLite: " .. tostring(info)
            .. "\nRun with --sqlite-select to choose a library.", EXIT_FAILED)
    end
    announce("SQLite " .. info.version .. ": " .. info.path)
    local is_new = config.sqlite_dll == nil and not info.is_override
    if info.pin and (options.sqlite_select or is_new) then
        save_library_choice(config_path, config, info.pin)
    end
end

local function open_store(setup, database_path)
    if not uv.fs_stat(database_path) then
        announce("creating a new database: " .. database_path)
    end
    local created, err = config_mod.create_folder(
        database_path:match("^(.*)/")
    )
    if not created then
        fail(err, EXIT_FAILED)
    end
    local ok, store = pcall(store_mod.open, setup.DB, database_path)
    if not ok then
        fail("open database " .. database_path .. ": " .. tostring(store),
            EXIT_FAILED)
    end
    announce("database: " .. database_path)
    return store
end

-- =============================================================================
-- Entry Point
-- =============================================================================

--- Refresh each feed when its last check is `interval` minutes ago.
local function schedule_refreshes(context, interval)
    local function refresh_due_feeds()
        local ok, err = pcall(function()
            local latest_check = context.now() - interval * 60
            context.refresher:request(
                context.store:find_feeds_checked_before(latest_check)
            )
        end)
        if not ok then
            context.log:error("schedule refreshes: " .. tostring(err))
        end
    end
    refresh_due_feeds()
    timer.setInterval(CHECK_INTERVAL_MS, refresh_due_feeds)
end

local function stop_on_signals(store)
    for _, name in ipairs({ "sigint", "sigterm" }) do
        local signal = uv.new_signal()
        signal:start(name, function()
            store:close()
            announce("stopped")
            os.exit(0)
        end)
    end
end

local function start_listening(context, options)
    local server = create_server(context)
    server:listen(options.port, HOST, function()
        -- Luvit calls this even when bind fails; address() then has the
        -- error.
        local address, err = server:address()
        if not address then
            fail(string.format(
                "listen on %s:%d: %s; pick another --port",
                HOST,
                options.port,
                tostring(err)
            ), EXIT_FAILED)
        end
        stop_on_signals(context.store)
        announce("listening on http://" .. HOST .. ":" .. address.port)
        fetcher.check_curl(function(found, curl_err)
            if not found then
                context.log:error(curl_err .. " Feeds cannot be refreshed.")
                return
            end
            schedule_refreshes(context, options.interval)
        end)
    end)
end

--- Return a function that finds the proxies for an address, or nil to let curl
--- decide, which it does on systems other than Windows.
local function create_proxies_finder(setup, options, log)
    local function find_none()
        return nil
    end
    if options.no_proxy then
        announce("not using a proxy, because of --no-proxy")
        return find_none
    end
    if not setup.is_windows then
        return find_none
    end
    local ok, resolver = pcall(setup.load_proxy_resolver)
    if not ok then
        log:warn("load WinHTTP: " .. tostring(resolver)
            .. "; set HTTPS_PROXY if this network needs a proxy")
        return find_none
    end
    return proxy_mod.new(resolver, {
        getenv = setup.getenv,
        now = os.time,
        report = announce,
        warn = function(message)
            log:warn(message)
        end,
    })
end

--- Return a fetch function that uses the proxy of Windows and warns, once for
--- each website, when the certificate could not be checked.
local function create_fetch(setup, server_options, log)
    local warned_hosts = {}
    local find_proxies = create_proxies_finder(setup, server_options, log)
    return function(address, options, callback)
        local download_options = {
            accept = options.accept,
            etag = options.etag,
            last_modified = options.last_modified,
            proxies = find_proxies(address),
            is_direct = server_options.no_proxy,
        }
        fetcher.fetch(address, download_options, function(response, err)
            local host = url.parse(address).hostname or "a website"
            local problem = response and response.certificate_error
            if problem and not warned_hosts[host] then
                warned_hosts[host] = true
                log:warn("the certificate of " .. host
                    .. " could not be checked (" .. problem
                    .. "); downloading anyway, so others on the network "
                    .. "could read or change it")
            end
            callback(response, err)
        end)
    end
end

local function create_context(setup, store, log, options)
    local context = {
        store = store,
        parser = parser,
        fetch = create_fetch(setup, options, log),
        now = os.time,
        log = log,
        create_wiki_page = function(page, content, callback)
            wiki.create_page(
                fetcher.post_json, options.wiki, page, content, callback
            )
        end,
    }
    context.refresher = refresher_mod.new(context)
    return context
end

local function list_libraries(setup)
    local lines = setup.describe_candidates(ROOT)
    print_to_stdout("SQLite libraries (not loaded):")
    print_to_stdout(#lines > 0 and table.concat(lines, "\n")
        or "None found. Use --sqlite-dll FILE.")
end

local function main()
    local setup = load_sqlite_setup()
    local arguments = setup.recover_arguments(
        { unpack(RAW_ARGS, 2) }, "server.lua"
    )
    local options, err = parse_options(arguments)
    if not options then
        fail(err .. "\n" .. USAGE, EXIT_USAGE)
    end
    if options.show_help then
        print_to_stdout(USAGE)
        os.exit(0)
    end
    if options.sqlite_list then
        list_libraries(setup)
        os.exit(0)
    end

    local log = logger_mod.new({ verbose = options.verbose })
    local config_path, database_path = find_paths(setup, options)
    prepare_sqlite(setup, options, config_path, log)
    if options.sqlite_select then
        os.exit(0)
    end
    local store = open_store(setup, database_path)
    start_listening(create_context(setup, store, log, options), options)
end

main()
