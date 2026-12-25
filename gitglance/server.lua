-- =============================================================================
-- gitglance - Luvit HTTP Server
--
-- Read-only pages showing which git repositories need attention, and their
-- committed files. Each GET /api/repos scans the roots again; see
-- scanner.lua and browser.lua.
-- =============================================================================

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local querystring = require("querystring")
local url = require("url")
local uv = require("uv")

local logger_mod = require("../pixel_live/logger")
local browser_mod = require("./browser")
local scanner = require("./scanner")
local status_mod = require("./status")

local DEFAULT_HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local DEFAULT_PORT = 8117
local MAX_PORT = 65535
local DEFAULT_DEPTH = 4
local MAX_DEPTH = 20
local DEFAULT_TIMEOUT_SECONDS = 10
local MAX_TIMEOUT_SECONDS = 600
local EXIT_FAILED = 1
local EXIT_USAGE = 2

local USAGE = [[
usage: luvit gitglance/server.lua [options] [folder ...]

Shows the state of every git repository below the given folders
(default: the current folder). It never fetches or changes a repository.

  --port N       TCP port (default 8117)
  --host ADDR    address to listen on (default 127.0.0.1)
  --public       same as --host 0.0.0.0
  --browse       allow reading committed source files; always on when only
                 this computer can connect
  --depth N      folder levels to search (default 4)
  --timeout N    seconds allowed per git command (default 10)
  -v, --verbose  log requests and scans to stderr
  -h, --help     show this help]]

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
local RAW_ARGS = args or {}
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")

local SCRIPT_MIME = "application/javascript; charset=utf-8"
local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = "text/html; charset=utf-8" },
    ["/browse"] = { file = "browse.html", mime = "text/html; charset=utf-8" },
    ["/app.js"] = { file = "app.js", mime = SCRIPT_MIME },
    ["/browse.js"] = { file = "browse.js", mime = SCRIPT_MIME },
    ["/dom.js"] = { file = "dom.js", mime = SCRIPT_MIME },
    ["/style.css"] = { file = "style.css", mime = "text/css; charset=utf-8" },
}

-- =============================================================================
-- CLI Options
-- =============================================================================

--- Flags taking a whole number: the option they set and its range.
local NUMBER_FLAGS = {
    ["--port"] = { key = "port", min = 0, max = MAX_PORT },
    ["--depth"] = { key = "depth", min = 0, max = MAX_DEPTH },
    ["--timeout"] = { key = "timeout", min = 1, max = MAX_TIMEOUT_SECONDS },
}

local SWITCHES = {
    ["--public"] = { key = "host", value = PUBLIC_HOST },
    ["--browse"] = { key = "browse", value = true },
    ["-v"] = { key = "verbose", value = true },
    ["--verbose"] = { key = "verbose", value = true },
    ["-h"] = { key = "show_help", value = true },
    ["--help"] = { key = "show_help", value = true },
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
        host = DEFAULT_HOST,
        port = DEFAULT_PORT,
        depth = DEFAULT_DEPTH,
        timeout = DEFAULT_TIMEOUT_SECONDS,
        browse = false,
        verbose = false,
        show_help = false,
        roots = {},
    }
    local i = 1
    while i <= #argv do
        local argument = argv[i]
        local switch = SWITCHES[argument]
        if switch then
            options[switch.key] = switch.value
        elseif NUMBER_FLAGS[argument] then
            i = i + 1
            local number, err = parse_number(argument, argv[i])
            if not number then
                return nil, err
            end
            options[NUMBER_FLAGS[argument].key] = number
        elseif argument == "--host" then
            i = i + 1
            if not argv[i] or argv[i] == "" then
                return nil, "--host needs an address"
            end
            options.host = argv[i]
        elseif argument:sub(1, 1) == "-" then
            return nil, "unknown option: " .. argument
        else
            options.roots[#options.roots + 1] = argument
        end
        i = i + 1
    end
    if #options.roots == 0 then
        options.roots[1] = "."
    end
    return options
end

--- Turn root arguments into absolute paths without links or repeats.
--- Returns nil, err when one is missing or is not a folder.
local function resolve_roots(roots)
    local resolved, seen = {}, {}
    for _, root in ipairs(roots) do
        local real_path, err = uv.fs_realpath(root)
        if not real_path then
            return nil, "open folder " .. root .. ": " .. tostring(err)
        end
        if uv.fs_stat(real_path).type ~= "directory" then
            return nil, "not a folder: " .. root
        end
        if not seen[real_path] then
            seen[real_path] = true
            resolved[#resolved + 1] = real_path
        end
    end
    return resolved
end

-- =============================================================================
-- HTTP Server
-- =============================================================================

local function send_response(res, status, content_type, body)
    res.statusCode = status
    res:setHeader("Content-Type", content_type)
    res:setHeader("Content-Length", #body)
    res:setHeader("Cache-Control", "no-store")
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
        send_response(res, 200, route.mime, data)
    end)
end

local function serve_repos(res, context)
    local log = context.log
    context.scan(function(result)
        context.remember_repos(result.repos)
        result.can_browse = context.options.browse
        for _, warning in ipairs(result.warnings) do
            log:debug("event=scan_warning " .. warning)
        end
        log:debug(string.format(
            "event=scan repos=%d duration_ms=%d",
            #result.repos,
            result.duration_ms
        ))
        send_response(res, 200, "application/json", json.stringify(result))
    end)
end

--- Send one folder or file view, with the commit it belongs to.
local function serve_view(res, view, repo, status)
    view.name = scanner.base_name(repo)
    view.commit = status.oid
    view.branch = status.branch
    view.dirty = status_mod.is_dirty(status)
    send_response(res, 200, "application/json", json.stringify(view))
end

--- Load "folder" or "file" `kind` at the repo's current commit.
local function serve_source(res, context, kind, query)
    local repo, source_path = query.repo, query.path or ""
    if not context.options.browse then
        send_text(res, 403, "source browsing is off; restart with --browse")
        return
    end
    -- A repeated query parameter arrives as a table.
    if type(repo) ~= "string" or not context.known_repos[repo] then
        send_text(res, 404, "unknown repository; open it from the main page")
        return
    end
    if type(source_path) ~= "string" then
        send_text(res, 400, "invalid path")
        return
    end

    local function send_result(status, result, err, http_status)
        if not result then
            context.log:debug("event=browse_failed " .. err)
            send_text(res, http_status, err)
            return
        end
        local view = kind == "folder" and { entries = result } or result
        serve_view(res, view, repo, status)
    end

    scanner.read_status(repo, context.options.timeout, function(status, err)
        if not status then
            send_text(res, 500, err)
        elseif status.unborn then
            send_text(res, 404, "this repository has no commits yet")
        else
            context.browser[kind](repo, status.oid, source_path,
                function(...)
                    send_result(status, ...)
                end)
        end
    end)
end

local API_ROUTES = {
    ["/api/repos"] = serve_repos,
    ["/api/tree"] = function(res, context, query)
        serve_source(res, context, "folder", query)
    end,
    ["/api/file"] = function(res, context, query)
        serve_source(res, context, "file", query)
    end,
}

local function is_loopback_host(host)
    return host == "localhost"
        or host == "::1"
        or host:match("^127%.%d+%.%d+%.%d+$") ~= nil
end

--- Report whether the Host header names this computer. A web page can point
--- its own domain at 127.0.0.1 to read local servers; this stops it.
local function has_loopback_host_header(req)
    local header = req.headers["host"] or ""
    local host = header:match("^%[(.+)%]") or header:match("^[^:]*")
    return is_loopback_host(host:lower())
end

local function find_rejection(req, options)
    if req.method ~= "GET" then
        return 405, "Method not allowed"
    end
    if is_loopback_host(options.host) and not has_loopback_host_header(req) then
        return 403, "Open this server as localhost or 127.0.0.1"
    end
end

--- Create the state shared by requests. Only repos in `known_repos` (found
--- by the latest scan) can be browsed.
local function create_context(options, paths, log)
    local context = {
        options = options,
        log = log,
        scan = scanner.new(options),
        browser = browser_mod.new(scanner.run_git, options.timeout),
        known_repos = {},
    }
    for _, repo_path in ipairs(paths) do
        context.known_repos[repo_path] = true
    end
    function context.remember_repos(repos)
        context.known_repos = {}
        for _, repo in ipairs(repos) do
            context.known_repos[repo.path] = true
        end
    end
    return context
end

local function create_server(context)
    local log = context.log
    return http.createServer(function(req, res)
        local parsed = url.parse(req.url)
        local pathname = parsed.pathname or "/"
        log:debug("event=http method=" .. req.method .. " path=" .. pathname)
        local status, reason = find_rejection(req, context.options)
        if status then
            send_text(res, status, reason)
            return
        end
        local serve_api = API_ROUTES[pathname]
        if serve_api then
            serve_api(res, context, querystring.parse(parsed.query or ""))
            return
        end
        if STATIC_ROUTES[pathname] then
            serve_static(res, STATIC_ROUTES[pathname], log)
            return
        end
        send_text(res, 404, "Not found")
    end)
end

-- =============================================================================
-- Entry Point
-- =============================================================================

local function announce(message)
    io.stdout:write("gitglance: " .. message .. "\n")
    io.stdout:flush()
end

local function fail(message, exit_code)
    io.stderr:write("error: " .. message .. "\n")
    io.stderr:flush()
    os.exit(exit_code)
end

local function count_label(count, noun)
    return string.format("%d %s%s", count, noun, count == 1 and "" or "s")
end

local function warn_about_exposure(options, log)
    if is_loopback_host(options.host) then
        return
    end
    log:warn("other devices may see repo paths and commit subjects")
    if options.browse then
        log:warn("--browse lets them read all committed source code too")
    end
end

local function start_listening(options, paths, log)
    local server = create_server(create_context(options, paths, log))
    server:listen(options.port, options.host, function()
        -- Luvit calls this even when bind fails; address() then has the
        -- error.
        local address, err = server:address()
        if not address then
            fail(string.format(
                "listen on %s:%d: %s; pick another --port",
                options.host,
                options.port,
                tostring(err)
            ), EXIT_FAILED)
        end
        warn_about_exposure(options, log)
        announce(string.format(
            "listening on http://%s:%d",
            options.host,
            address.port
        ))
    end)
end

local function report_found_repos(paths, warnings, log)
    for _, warning in ipairs(warnings) do
        log:warn(warning)
    end
    announce("found " .. count_label(#paths, "repo"))
    if #paths == 0 then
        announce("try other folders or a larger --depth")
    end
end

local function main()
    local options, err = parse_options({ unpack(RAW_ARGS, 2) })
    if not options then
        fail(err .. "\n" .. USAGE, EXIT_USAGE)
    end
    if options.show_help then
        io.stdout:write(USAGE .. "\n")
        return
    end
    options.roots, err = resolve_roots(options.roots)
    if not options.roots then
        fail(err, EXIT_FAILED)
    end

    options.browse = options.browse or is_loopback_host(options.host)

    local log = logger_mod.new({ verbose = options.verbose })
    local version_args = { "--version" }
    scanner.run_git(options.roots[1], version_args, options.timeout,
        function(version, git_err)
            if not version then
                fail(git_err .. "; is git installed and on PATH?",
                    EXIT_FAILED)
            end
            announce(string.format(
                "scanning %s (max depth %d)...",
                count_label(#options.roots, "root"),
                options.depth
            ))
            scanner.find_repos(options.roots, options.depth,
                function(paths, warnings)
                    report_found_repos(paths, warnings, log)
                    start_listening(options, paths, log)
                end)
        end)
end

main()
