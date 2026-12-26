--------------------------------------------------------------------------------
-- App Hub
-- One page to start, stop and open the web apps of this repository.
--
-- The hub starts programs, one of which is an SSH terminal. It therefore only
-- listens on this computer, and refuses requests that other websites make the
-- browser send. Apps that the hub has started stop with it.
--
-- Run: luvit apphub/server.lua [--port N] [--projects DIR] [--pictures DIR]
--------------------------------------------------------------------------------

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local querystring = require("querystring")
local url = require("url")
local uv = require("uv")

local APPS = require("./apps")
local Supervisor = require("./supervisor")
local runtime_label = require("../runtime_label")

-- =============================================================================
-- Constants
-- =============================================================================

local HOST = "127.0.0.1"
local DEFAULT_PORT = 8119
local MAX_PORT = 65535
local EXIT_FAILED = 1
local EXIT_USAGE = 2

-- Browsers do not let other websites send this header.
local REQUIRED_HEADER = "x-app-hub"

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = path.resolve(module.dir or process.cwd())
local ARGUMENTS = { unpack(args, 2) } -- args[1] is this script
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")
local REPOSITORY_DIR = path.dirname(BASE_DIR)

local STATIC_FILES = {
    ["/"] = { name = "index.html", mime = "text/html; charset=utf-8" },
    ["/app.js"] = {
        name = "app.js",
        mime = "application/javascript; charset=utf-8",
    },
    ["/style.css"] = { name = "style.css", mime = "text/css; charset=utf-8" },
}

local USAGE = [[
usage: luvit apphub/server.lua [options]

Opens a page to start, stop and open the web apps of this repository.
Apps started there stop together with the hub.

  --port N        TCP port of the hub (default 8119)
  --projects DIR  folder for the Git overview (default: the folder that
                  contains this repository)
  --pictures DIR  folder for the media gallery (default: ~/Pictures if it
                  exists, else your home folder)
  -h, --help      show this help]]

-- =============================================================================
-- Responses
-- =============================================================================

local function send(res, status, mime, body)
    res.statusCode = status
    res:setHeader("Content-Type", mime)
    res:setHeader("Content-Length", #body)
    res:setHeader("Cache-Control", "no-store")
    res:setHeader("X-Content-Type-Options", "nosniff")
    -- No other website may show this page and trick you into clicking it.
    res:setHeader("X-Frame-Options", "DENY")
    res:finish(body)
end

local function send_json(res, status, value)
    send(res, status, "application/json; charset=utf-8", json.stringify(value))
end

local function send_error(res, status, message)
    send_json(res, status, { error = message })
end

local function serve_static(res, file)
    fs.readFile(path.join(PUBLIC_DIR, file.name), function(err, data)
        if err then
            send_error(res, 500, "read " .. file.name .. ": " .. tostring(err))
            return
        end
        if file.name == "index.html" then
            data = runtime_label.fill(data)
        end
        send(res, 200, file.mime, data)
    end)
end

-- =============================================================================
-- API
-- =============================================================================

--- Sends what the page shows of every app. `latest` is the app's last line of
--- output, which explains a slow start or a failure.
local function serve_apps(res, supervisor)
    supervisor:refresh(function()
        local views = {}
        for index, app in ipairs(APPS) do
            local program = supervisor:get(app.id)
            views[index] = {
                id = app.id,
                name = app.name,
                icon = app.icon,
                description = app.description,
                port = app.port,
                is_open = app.is_open or false,
                state = program.state,
                failure = program.failure,
                latest = program.lines[#program.lines] or "",
            }
        end
        send_json(res, 200, { apps = views })
    end)
end

local function serve_log(res, supervisor, id)
    local text = table.concat(supervisor:get(id).lines, "\n")
    send_json(res, 200, { text = text })
end

local function start_app(res, supervisor, id)
    supervisor:start(id, function(ok, err)
        if not ok then
            send_error(res, 409, "Cannot start: " .. err)
            return
        end
        send_json(res, 200, { ok = true })
    end)
end

local function stop_app(res, supervisor, id)
    local ok, err = supervisor:stop(id)
    if not ok then
        send_error(res, 409, "Cannot stop: " .. err)
        return
    end
    send_json(res, 200, { ok = true })
end

-- These take the app as ?id=.
local APP_ROUTES = {
    ["GET /api/log"] = serve_log,
    ["POST /api/start"] = start_app,
    ["POST /api/stop"] = stop_app,
}

-- =============================================================================
-- Requests
-- =============================================================================

--- Returns why a request may not be answered, or nil if it may.
local function find_rejection(req)
    -- A website whose name leads to this computer still sends its own name.
    local host = (req.headers["host"] or ""):lower():gsub(":%d+$", "")
    if host ~= HOST and host ~= "localhost" then
        return "Open the hub as http://" .. HOST
    end
    if req.method ~= "GET" and not req.headers[REQUIRED_HEADER] then
        return "Missing header: " .. REQUIRED_HEADER
    end
    return nil
end

local function handle_request(req, res, supervisor)
    local rejection = find_rejection(req)
    if rejection then
        send_error(res, 403, rejection)
        return
    end

    local parsed = url.parse(req.url)
    local pathname = parsed.pathname or "/"
    if req.method == "GET" and STATIC_FILES[pathname] then
        serve_static(res, STATIC_FILES[pathname])
        return
    end
    if req.method == "GET" and pathname == "/api/apps" then
        serve_apps(res, supervisor)
        return
    end

    local serve_app_route = APP_ROUTES[req.method .. " " .. pathname]
    if not serve_app_route then
        send_error(res, 404, "Not found: " .. req.method .. " " .. pathname)
        return
    end
    local id = querystring.parse(parsed.query or "").id
    if not id or not supervisor:get(id) then
        send_error(res, 404, "Unknown app: " .. tostring(id))
        return
    end
    serve_app_route(res, supervisor, id)
end

-- =============================================================================
-- Command line
-- =============================================================================

local function fail(message, exit_code)
    io.stderr:write("error: " .. message .. "\n")
    io.stderr:flush()
    os.exit(exit_code)
end

local function is_folder(folder)
    local stat = uv.fs_stat(folder)
    return stat ~= nil and stat.type == "directory"
end

local function parse_port(text)
    local port = tonumber(text and text:match("^%d+$"))
    if not port or port > MAX_PORT then
        return nil, "--port needs a number from 0 to " .. MAX_PORT
    end
    return port
end

--- Returns the full path of a folder, or nil and an error.
local function parse_folder(flag, text)
    if not text or text == "" then
        return nil, flag .. " needs a folder"
    end
    local folder = path.resolve(text)
    if not is_folder(folder) then
        return nil, flag .. ": not a folder: " .. folder
    end
    return folder
end

local function get_default_options()
    local home = uv.os_homedir()
    local pictures = path.join(home, "Pictures")
    return {
        port = DEFAULT_PORT,
        projects = path.dirname(REPOSITORY_DIR),
        pictures = is_folder(pictures) and pictures or home,
    }
end

--- Returns the options, or nil and an error.
local function parse_options(argv)
    local options = get_default_options()
    local index = 1
    while index <= #argv do
        local flag, value = argv[index], argv[index + 1]
        local err
        if flag == "-h" or flag == "--help" then
            options.show_help = true
            return options
        elseif flag == "--port" then
            options.port, err = parse_port(value)
        elseif flag == "--projects" or flag == "--pictures" then
            options[flag:sub(3)], err = parse_folder(flag, value)
        else
            err = "unknown option: " .. flag
        end
        if err then
            return nil, err
        end
        index = index + 2
    end
    return options
end

-- =============================================================================
-- Entry point
-- =============================================================================

local function announce(message)
    io.stdout:write("App Hub: " .. message .. "\n")
    io.stdout:flush()
end

local function create_supervisor(options)
    -- Some apps would listen on this port instead of their own.
    uv.os_unsetenv("PORT")
    local supervisor = Supervisor.new({
        command = uv.exepath(), -- the luvit that runs the hub
        folder = REPOSITORY_DIR,
    })
    for _, app in ipairs(APPS) do
        local arguments = { unpack(app.arguments) }
        table.insert(arguments, app.folder and options[app.folder])
        supervisor:add(app.id, app.port, arguments)
    end
    return supervisor
end

--- Stops the apps before the hub ends. A second signal ends it at once.
local function stop_on_signals(supervisor)
    local is_stopping = false
    for _, name in ipairs({ "sigint", "sigterm", "sighup" }) do
        uv.new_signal():start(name, function()
            if is_stopping then
                os.exit(EXIT_FAILED)
            end
            is_stopping = true
            announce("stopping the apps...")
            supervisor:close(function()
                os.exit(0)
            end)
        end)
    end
end

local function start_listening(options, supervisor)
    local server = http.createServer(function(req, res)
        handle_request(req, res, supervisor)
    end)
    server:listen(options.port, HOST, function()
        -- Luvit calls this even if it cannot listen; then address() fails.
        local address, err = server:address()
        if not address then
            fail(string.format(
                "listen on %s:%d: %s; pick another --port",
                HOST, options.port, tostring(err)
            ), EXIT_FAILED)
        end
        announce(string.format(
            "listening on http://%s:%d", HOST, address.port
        ))
        announce("press Ctrl-C to stop it and the apps it started")
    end)
end

local function main()
    local options, err = parse_options(ARGUMENTS)
    if not options then
        fail(err .. "\n\n" .. USAGE, EXIT_USAGE)
    end
    if options.show_help then
        print(USAGE)
        return
    end
    local supervisor = create_supervisor(options)
    stop_on_signals(supervisor)
    start_listening(options, supervisor)
end

main()
