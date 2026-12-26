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
local openssl = require("openssl")
local path = require("path")
local querystring = require("querystring")
local url = require("url")
local uv = require("uv")

local runtime_label = require("../runtime_label")
local logger_mod = require("../pixel_live/logger")
local auth_mod = require("./auth")
local browser_mod = require("./browser")
local changes_mod = require("./changes")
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
local PASSWORD_VARIABLE = "GITGLANCE_PASSWORD"
local MIN_PASSWORD_LENGTH = 8
local MAX_LOGIN_BYTES = 4096
local LOGIN_PAGE = "login.html"
local EXIT_FAILED = 1
local EXIT_USAGE = 2

local USAGE = [[
usage: luvit gitglance/server.lua [options] [folder ...]

Shows the state of every git repository below the given folders
(default: the current folder). It never fetches or changes a repository.

  --port N       TCP port (default 8117)
  --host ADDR    address to listen on (default 127.0.0.1)
  --public       same as --host 0.0.0.0
  --no-login     let other devices in without a password; this also turns
                 off reading source files
  --browse       allow reading source files even with --no-login
  --depth N      folder levels to search (default 4)
  --timeout N    seconds allowed per git command (default 10)
  -v, --verbose  log requests and scans to stderr
  -h, --help     show this help

Other devices need a password. A new one is printed at each start; set
GITGLANCE_PASSWORD to choose your own (at least 8 characters).]]

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
local RAW_ARGS = args or {}
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")

local SCRIPT_MIME = "application/javascript; charset=utf-8"
local STATIC_ROUTES = {
    ["/"] = { file = "index.html", mime = "text/html; charset=utf-8" },
    ["/browse"] = { file = "browse.html", mime = "text/html; charset=utf-8" },
    ["/changes"] = {
        file = "changes.html",
        mime = "text/html; charset=utf-8",
    },
    ["/changes.js"] = { file = "changes.js", mime = SCRIPT_MIME },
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
    ["--no-login"] = { key = "login", value = false },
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
        login = true,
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

--- Send bytes as a file to save. They come from a repo, so the browser must
--- never treat them as a page of this site.
local function send_download(res, name, content)
    local encoded_name = name:gsub("[^%w%-_.]", function(character)
        return string.format("%%%02X", character:byte())
    end)
    res:setHeader("Content-Disposition",
        "attachment; filename*=UTF-8''" .. encoded_name)
    res:setHeader("X-Content-Type-Options", "nosniff")
    send_response(res, 200, "application/octet-stream", content)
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

local function serve_repos(res, context)
    local log = context.log
    context.scan(function(result)
        context.remember_repos(result.repos)
        result.can_browse = context.options.browse
        result.can_log_out = context.auth ~= nil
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

--- Send one view of a repo, with the commit it belongs to.
local function serve_view(res, view, repo, status)
    view.name = scanner.base_name(repo)
    view.commit = status.oid
    view.branch = status.branch
    view.dirty = status_mod.is_dirty(status)
    view.ahead = status.ahead
    send_response(res, 200, "application/json", json.stringify(view))
end

--- Loaders for the pages about one repo. Each calls `callback(view)` or
--- `callback(nil, err, http_status)`. All text in `query` is a string.
local REPO_VIEWS = {
    ["/api/tree"] = function(context, repo, status, query, callback)
        context.browser.folder(repo, status.oid, query.path or "",
            function(entries, err, http_status)
                local view = entries and { entries = entries }
                callback(view, err, http_status)
            end)
    end,
    ["/api/file"] = function(context, repo, status, query, callback)
        context.browser.file(repo, status.oid, query.path or "", callback)
    end,
    ["/api/raw"] = function(context, repo, status, query, callback)
        context.browser.raw(repo, status.oid, query.path or "",
            function(file, err, http_status)
                local view = file and { download = file }
                callback(view, err, http_status)
            end)
    end,
    ["/api/changes"] = function(context, repo, status, _, callback)
        context.changes.uncommitted(repo, status.oid, callback)
    end,
    ["/api/unpushed"] = function(context, repo, status, _, callback)
        context.changes.unpushed(repo, status, callback)
    end,
    ["/api/commit"] = function(context, repo, _, query, callback)
        context.changes.commit(repo, query.id, callback)
    end,
}

--- Check whether this repo may be shown. Returns nil, or an HTTP status and
--- the reason it may not.
local function find_view_rejection(context, query)
    if not context.options.browse then
        return 403, "source browsing is off; restart with --browse"
    end
    -- A repeated query parameter arrives as a table.
    for _, value in pairs(query) do
        if type(value) ~= "string" then
            return 400, "repeated query parameter"
        end
    end
    if not query.repo or not context.known_repos[query.repo] then
        return 404, "unknown repository; open it from the main page"
    end
end

--- Answer a REPO_VIEWS request for the repo's current commit.
local function serve_repo_view(res, context, load_view, query)
    local rejection, reason = find_view_rejection(context, query)
    if rejection then
        send_text(res, rejection, reason)
        return
    end

    local repo = query.repo
    local function load_at_commit(status, status_err)
        if not status then
            send_text(res, 500, status_err)
            return
        end
        if status.unborn then
            send_text(res, 404, "this repository has no commits yet")
            return
        end
        load_view(context, repo, status, query, function(view, err, code)
            if not view then
                context.log:debug("event=view_failed " .. err)
                send_text(res, code, err)
                return
            end
            if view.download then
                send_download(res, view.download.name, view.download.content)
                return
            end
            serve_view(res, view, repo, status)
        end)
    end
    scanner.read_status(repo, context.options.timeout, load_at_commit)
end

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

-- =============================================================================
-- Login
-- =============================================================================

local function redirect(res, location, cookie)
    if cookie then
        res:setHeader("Set-Cookie", cookie)
    end
    res:setHeader("Location", location)
    send_text(res, 303, "See " .. location)
end

--- Send the login page with a fixed, trusted `message` in it.
local function serve_login_page(res, status, message, log)
    local file_path = path.join(PUBLIC_DIR, LOGIN_PAGE)
    fs.readFile(file_path, function(err, page)
        if err then
            log:error("read " .. file_path .. ": " .. tostring(err))
            send_text(res, 500, "Cannot read " .. LOGIN_PAGE)
            return
        end
        local body = runtime_label.fill(page):gsub("{{message}}", message)
        send_response(res, status, "text/html; charset=utf-8", body)
    end)
end

--- Collect a small request body and call `callback(body)`, or answer 413.
local function read_login_body(req, res, callback)
    local chunks, size = {}, 0
    req:on("data", function(chunk)
        local was_too_large = size > MAX_LOGIN_BYTES
        size = size + #chunk
        if size <= MAX_LOGIN_BYTES then
            chunks[#chunks + 1] = chunk
        elseif not was_too_large then
            send_text(res, 413, "Login request is too large")
        end
    end)
    req:on("end", function()
        if size <= MAX_LOGIN_BYTES then
            callback(table.concat(chunks))
        end
    end)
end

local function get_client_address(req)
    local address = req.socket:address()
    return address and address.ip or "unknown"
end

local function log_in(req, res, context)
    read_login_body(req, res, function(body)
        local address = get_client_address(req)
        local password = querystring.parse(body).password
        local token, wait_seconds = context.auth:log_in(address, password)
        if token then
            context.log:info("event=login address=" .. address)
            redirect(res, "/", context.auth:build_cookie(token))
            return
        end
        context.log:warn("event=login_refused address=" .. address)
        if wait_seconds == 0 then
            serve_login_page(res, 401, "Wrong password. Try again.",
                context.log)
            return
        end
        res:setHeader("Retry-After", wait_seconds)
        serve_login_page(res, 429, string.format(
            "Too many wrong tries. Wait %d seconds.", wait_seconds
        ), context.log)
    end)
end

local LOGIN_ROUTES = {
    ["GET /login"] = function(_, res, context)
        serve_login_page(res, 200, "", context.log)
    end,
    ["POST /login"] = log_in,
    ["POST /logout"] = function(req, res, context)
        context.auth:log_out(req.headers["cookie"])
        redirect(res, "/login", context.auth:build_cookie(nil))
    end,
    -- The login page needs its stylesheet.
    ["GET /style.css"] = function(_, res, context)
        serve_static(res, STATIC_ROUTES["/style.css"], context.log)
    end,
}

--- Answer login requests and refuse visitors who are not logged in.
--- Returns true when the request has been answered.
local function guard_with_login(req, res, context, pathname)
    if not context.auth then
        return false
    end
    local serve_login_route = LOGIN_ROUTES[req.method .. " " .. pathname]
    if serve_login_route then
        serve_login_route(req, res, context)
        return true
    end
    if context.auth:is_logged_in(req.headers["cookie"]) then
        return false
    end
    if pathname:match("^/api/") then
        send_text(res, 401, "Log in first")
    else
        redirect(res, "/login")
    end
    return true
end

-- =============================================================================
-- Request Handling
-- =============================================================================

local function find_rejection(req, options)
    if req.method ~= "GET" then
        return 405, "Method not allowed"
    end
    if is_loopback_host(options.host) and not has_loopback_host_header(req) then
        return 403, "Open this server as localhost or 127.0.0.1"
    end
end

local function create_auth(password)
    return auth_mod.new({
        cookie_name = "gitglance_session",
        password = password,
        now = os.time,
        random = openssl.random,
        hmac = function(key, message)
            return openssl.hmac.digest("sha256", message, key, true)
        end,
    })
end

--- Create the state shared by requests. Only repos in `known_repos` (found
--- by the latest scan) can be browsed.
local function create_context(options, paths, log)
    local context = {
        options = options,
        log = log,
        scan = scanner.new(options),
        browser = browser_mod.new(scanner.run_git, options.timeout),
        changes = changes_mod.new(scanner.run_git, options.timeout),
        known_repos = {},
        auth = options.login and create_auth(options.password) or nil,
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
        if guard_with_login(req, res, context, pathname) then
            return
        end
        local status, reason = find_rejection(req, context.options)
        if status then
            send_text(res, status, reason)
            return
        end
        if pathname == "/api/repos" then
            serve_repos(res, context)
            return
        end
        if REPO_VIEWS[pathname] then
            local query = querystring.parse(parsed.query or "")
            serve_repo_view(res, context, REPO_VIEWS[pathname], query)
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
    if options.login then
        log:warn("plain HTTP: use only on networks you trust")
        return
    end
    log:warn("no login: other devices may see repo paths and commit subjects")
    if options.browse then
        log:warn("--browse lets them read all committed source code too")
    end
end

local function announce_password(options)
    if not options.login then
        return
    end
    if options.password_is_generated then
        announce("login password: " .. options.password
            .. "  (new each start)")
    else
        announce("login password is the one in " .. PASSWORD_VARIABLE)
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
        announce_password(options)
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

--- Decide who may connect and what they may read. Only other devices need
--- a login. Returns true, or nil, err for an unusable password.
local function apply_access_rules(options)
    local is_local = is_loopback_host(options.host)
    options.login = options.login and not is_local
    options.browse = options.browse or is_local or options.login

    local chosen = os.getenv(PASSWORD_VARIABLE)
    if not options.login then
        if chosen then
            announce(PASSWORD_VARIABLE .. " is not used without a login")
        end
        return true
    end
    if chosen and #chosen < MIN_PASSWORD_LENGTH then
        return nil, string.format(
            "%s needs at least %d characters",
            PASSWORD_VARIABLE,
            MIN_PASSWORD_LENGTH
        )
    end
    -- Git and the programs it starts must not inherit the password.
    uv.os_unsetenv(PASSWORD_VARIABLE)
    options.password = chosen
        or auth_mod.generate_password(openssl.random)
    options.password_is_generated = chosen == nil
    return true
end

--- Read the command line, or exit with a message.
local function load_options()
    local options, err = parse_options({ unpack(RAW_ARGS, 2) })
    if not options then
        fail(err .. "\n" .. USAGE, EXIT_USAGE)
    end
    if options.show_help then
        io.stdout:write(USAGE .. "\n")
        os.exit(0)
    end
    options.roots, err = resolve_roots(options.roots)
    if not options.roots then
        fail(err, EXIT_FAILED)
    end

    local is_valid
    is_valid, err = apply_access_rules(options)
    if not is_valid then
        fail(err, EXIT_USAGE)
    end
    return options
end

local function main()
    local options = load_options()
    local log = logger_mod.new({ verbose = options.verbose })
    local version_args = { "--version" }
    scanner.run_git(options.roots[1], version_args, options,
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
