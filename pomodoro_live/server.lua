-- =============================================================================
-- Pomodoro Live - Luvit SSE FOcus Timer Server
-- =============================================================================

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local timer = require("timer")
local url = require("url")

local runtime_label = require("../runtime_label")

local HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local PORT = 8111
local FOCUS_SECONDS = 25 * 60

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")

local STATIC_FILES = {
    ["/"] = { file = "index.html", mime = "text/html; charset=utf-8" },
    ["/app.js"]  = {
        file = "app.js",
        mime = "application/javascript; charset=utf-8",
    }
}

local state = {
    total = FOCUS_SECONDS,
    remaining = FOCUS_SECONDS,
    running = false,
}

local clients = {}

local function count_clients()
    local total = 0
    for _ in pairs(clients) do
        total = total + 1
    end
    return total
end

local function build_payload()
    return json.stringify({
        total = state.total,
        remaining = state.remaining,
        running = state.running,
        tabs = count_clients(),
    })
end

local function broadcast_state()
    local chunk = "data: " .. build_payload() .. "\n\n"
    for res in pairs(clients) do
        res:write(chunk)
    end
end

local function handle_sse(req, res)
    res.statusCode = 200
    res:setHeader("Content-Type", "text/event-stream")
    res:setHeader("Cache-Control", "no-cache")
    res:setHeader("Connection", "keep-alive")

    clients[res] = true
    broadcast_state()

    local function cleanup()
        if clients[res] then
            clients[res] = nil
            broadcast_state()
        end
    end
    req:on("close", cleanup)
    res:on("close", cleanup)
end

timer.setInterval(1000, function()
    if not state.running then
        return
    end
    if state.remaining > 0 then
        state.remaining = state.remaining - 1
    end
    if state.remaining == 0 then
        state.running = false
    end
    broadcast_state()
end)

local function send_response(res, status, mime, body)
    res.statusCode = status
    res:setHeader("Content-Type", mime)
    res:setHeader("Content-Length", #body)
    res:finish(body)
end

local function serve_static(res, route)
    local file_path = path.join(PUBLIC_DIR, route.file)
    fs.readFile(file_path, function(err, data)
        if err then
            send_response(res, 404, "text/plain; charset=utf-8", "Not Found")
            return
        end
        if route.file:match("%.html$") then
            data = runtime_label.fill(data)
        end
        send_response(res, 200, route.mime, data)
    end)
end

local server = http.createServer(function(req, res)
    local pathname = url.parse(req.url).pathname or "/"
    if req.method == "GET" and pathname == "/events" then
        handle_sse(req, res)
        return
    end
    if req.method == "POST" and pathname == "/api/start" then
        state.running = true
        broadcast_state()
        send_response(res, 200, "application/json", build_payload())
        return
    end
    if req.method == "POST" and pathname == "/api/pause" then
        state.running = false
        broadcast_state()
        send_response(res, 200, "application/json", build_payload())
        return
    end
    if req.method == "POST" and pathname == "/api/reset" then
        state.running = false
        state.remaining = state.total
        broadcast_state()
        send_response(res, 200, "application/json", build_payload())
        return
    end
    if req.method == "GET" and pathname == "/api/state" then
        send_response(res, 200, "application/json", json.stringify(state))
        return
    end
    local route = req.method == "GET" and STATIC_FILES[pathname]
    if route then
        serve_static(res, route)
        return
    end
    send_response(res, 404, "text/plain; charset=utf-8", "Not Found")
end)

local function get_host()
    -- luacheck: push ignore 113 (luvit global args)
    local raw = args or {}
    -- luacheck: pop
    for i = 2, #raw do
        if raw[i] == "--public" then
            return PUBLIC_HOST
        end
    end
    return HOST
end

local listen_host = get_host()
server:listen(PORT, listen_host, function()
    print(string.format(
        "Pomodoro Live running at http://%s:%d/",
        listen_host,
        PORT
    ))
end)
