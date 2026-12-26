--------------------------------------------------------------------------------
-- gateway.lua
-- Lets logged-in visitors from other computers use apps that only listen on
-- this computer.
--
-- An app listens on 127.0.0.1. The gateway listens on the same port of the
-- network addresses, and only passes on requests with a valid login cookie.
-- Browsers send the cookie of the hub to every port of the same address.
--
-- Each connection carries one request, so that none gets past the check. A
-- WebSocket stays open until one side ends it or the visitor logs out.
--------------------------------------------------------------------------------

local uv = require("uv")

local LOCALHOST = "127.0.0.1"
local LISTEN_BACKLOG = 128
local MAX_HEAD_BYTES = 64 * 1024
-- For the headers to arrive, and for a refused visitor to read the answer.
local HEAD_TIMEOUT_MS = 10000
-- Stop reading from the faster side while this much waits for the slower one.
local MAX_WAITING_BYTES = 1024 * 1024

local STATUS_TEXTS = {
    [303] = "See Other",
    [400] = "Bad Request",
    [401] = "Unauthorized",
    [403] = "Forbidden",
    [411] = "Length Required",
    [431] = "Request Header Fields Too Large",
    [502] = "Bad Gateway",
}

-- Headers about the connection to the visitor, not to the app.
local CONNECTION_HEADERS = {
    ["connection"] = true,
    ["keep-alive"] = true,
    ["proxy-connection"] = true,
}
-- Two of these could make the app read another request than was checked.
local SINGLE_HEADERS = {
    ["host"] = true,
    ["content-length"] = true,
    ["origin"] = true,
}

local Gateway = {}
Gateway.__index = Gateway

-- =============================================================================
-- Requests
-- =============================================================================

--- Parses the head of a request, without the empty line at its end. Returns
--- { line, method, headers, values }, where `headers` lists { name, value }
--- and `values` has them by lowercase name; or nil if it is malformed.
local function parse_head(head)
    local request = { headers = {}, values = {} }
    for line in (head .. "\r\n"):gmatch("(.-)\r\n") do
        if line:find("[%z\r\n]") then
            return nil
        elseif not request.line then
            request.line = line
            request.method = line:match("^(%u+) [^ ]+ HTTP/1%.[01]$")
            if not request.method then
                return nil
            end
        else
            local name, value = line:match(
                "^([%w!#$%%&'*+.^_`|~-]+):%s*(.-)%s*$"
            )
            local key = name and name:lower()
            if not name or SINGLE_HEADERS[key] and request.values[key] then
                return nil
            end
            table.insert(request.headers, { name = name, value = value })
            request.values[key] = request.values[key]
                and request.values[key] .. "; " .. value or value
        end
    end
    return request
end

local function is_websocket(request)
    return (request.values["upgrade"] or ""):lower() == "websocket"
end

--- Returns the head as the app gets it: it sees a local visitor, and closes
--- the connection after its answer. The login cookie stays here.
local function build_app_head(request, port, auth)
    local address = LOCALHOST .. ":" .. port
    local replaced = {
        ["host"] = address,
        ["origin"] = "http://" .. address,
    }
    local lines = { request.line }
    for _, header in ipairs(request.headers) do
        local key = header.name:lower()
        local value = replaced[key] or header.value
        if key == "cookie" then
            value = auth:remove_cookie(value)
        end
        if value ~= "" and not CONNECTION_HEADERS[key] then
            table.insert(lines, header.name .. ": " .. value)
        end
    end
    table.insert(lines, "Connection: "
        .. (is_websocket(request) and "Upgrade" or "close"))
    return table.concat(lines, "\r\n") .. "\r\n\r\n"
end

--- Returns the size of the request body, or nil if it is not given clearly.
local function get_body_size(request)
    if request.values["transfer-encoding"] then
        return nil -- browsers do not send this
    end
    local text = request.values["content-length"] or "0"
    return text:match("^%d+$") and tonumber(text)
end

-- =============================================================================
-- Connections
-- =============================================================================

local function close_handle(handle)
    if handle and not handle:is_closing() then
        handle:close()
    end
end

function Gateway:close_connection(connection)
    self.connections[connection] = nil
    close_handle(connection.timer)
    close_handle(connection.client)
    close_handle(connection.app)
end

--- Sends what is still waiting to the visitor, then closes the connection.
function Gateway:finish_connection(connection)
    close_handle(connection.app)
    if connection.client:is_closing() then
        return
    end
    connection.client:shutdown(function()
        self:close_connection(connection)
    end)
end

--- Answers instead of the app. `location` is where to go for status 303.
function Gateway:refuse(connection, status, message, location)
    local lines = {
        string.format("HTTP/1.1 %d %s", status, STATUS_TEXTS[status]),
        "Content-Type: text/plain; charset=utf-8",
        "Content-Length: " .. #message,
        "Cache-Control: no-store",
        "Connection: close",
        location and "Location: " .. location,
    }
    local client = connection.client
    client:write(table.concat(lines, "\r\n") .. "\r\n\r\n" .. message)
    client:shutdown()
    -- Closing before the visitor has sent everything could lose the answer.
    client:read_start(function(err, chunk)
        if err or not chunk then
            self:close_connection(connection)
        end
    end)
end

--- Passes on everything that `source` sends to `target`. `accept` may refuse
--- a chunk. Calls `finish` once when there is no more.
local function pump(source, target, accept, finish)
    local is_paused = false
    local on_read
    local function on_written(err)
        if err then
            finish()
        elseif is_paused and not source:is_closing()
            and target:get_write_queue_size() < MAX_WAITING_BYTES then
            is_paused = false
            source:read_start(on_read)
        end
    end
    function on_read(err, chunk)
        if err or not chunk or not accept(chunk) then
            finish()
            return
        end
        if target:is_closing() then
            return
        end
        target:write(chunk, on_written)
        if target:get_write_queue_size() >= MAX_WAITING_BYTES then
            is_paused = true
            source:read_stop()
        end
    end
    source:read_start(on_read)
end

--- Connects the visitor with the app. `rest` is what has already arrived of
--- the request body.
function Gateway:connect_to_app(connection, request, rest)
    local body_left = get_body_size(request) - #rest
    local is_unlimited = is_websocket(request)
    local app = uv.new_tcp()
    connection.app = app

    local function accept_from_client(chunk)
        body_left = body_left - #chunk
        return is_unlimited or body_left >= 0
    end
    app:connect(LOCALHOST, connection.port, function(err)
        if connection.client:is_closing() then
            return
        end
        if err then
            self:refuse(connection, 502, "The app does not answer: " .. err)
            return
        end
        close_handle(connection.timer)
        app:write(build_app_head(request, connection.port, self.auth) .. rest)
        pump(connection.client, app, accept_from_client, function()
            self:close_connection(connection)
        end)
        pump(app, connection.client, function()
            return true
        end, function()
            self:finish_connection(connection)
        end)
    end)
end

-- =============================================================================
-- Access
-- =============================================================================

--- Sends a visitor who is not logged in to the login page of the hub.
function Gateway:ask_for_login(connection, request)
    local host = (request.values["host"] or ""):match("^([%w.-]+)")
    local accepts_page = (request.values["accept"] or "")
        :find("text/html", 1, true)
    if request.method ~= "GET" or not accepts_page or not host then
        self:refuse(connection, 401, "Log in to the App Hub first")
        return
    end
    self:refuse(connection, 303, "Log in to the App Hub first",
        string.format("http://%s:%d/login", host, self.hub_port))
end

function Gateway:handle_head(connection, head, rest)
    local request = parse_head(head)
    if not request then
        self:refuse(connection, 400, "Malformed request")
        return
    end
    connection.token = self.auth:find_session(request.values["cookie"])
    if not connection.token then
        self:ask_for_login(connection, request)
        return
    end
    -- Pages of other websites and of other ports must not control an app.
    local origin = request.values["origin"]
    if origin and origin ~= "http://" .. (request.values["host"] or "") then
        self:refuse(connection, 403, "Request from another website")
        return
    end
    local body_size = get_body_size(request)
    if not body_size then
        self:refuse(connection, 411, "Content-Length is missing or wrong")
        return
    end
    if not is_websocket(request) and #rest > body_size then
        self:refuse(connection, 400, "More than one request at a time")
        return
    end
    self:connect_to_app(connection, request, rest)
end

--- Reads the head of the request from a new visitor.
function Gateway:accept_visitor(server, port)
    local client, timer = uv.new_tcp(), uv.new_timer()
    server:accept(client)
    client:nodelay(true)
    local connection = { client = client, timer = timer, port = port }
    self.connections[connection] = true
    timer:start(HEAD_TIMEOUT_MS, 0, function()
        self:close_connection(connection)
    end)

    local data = ""
    client:read_start(function(err, chunk)
        if err or not chunk then
            self:close_connection(connection)
            return
        end
        data = data .. chunk
        local first, last = data:find("\r\n\r\n", 1, true)
        if (first or #data) > MAX_HEAD_BYTES then
            client:read_stop()
            self:refuse(connection, 431, "The request headers are too large")
        elseif first then
            client:read_stop()
            self:handle_head(connection, data:sub(1, first - 1),
                data:sub(last + 1))
        end
    end)
end

-- =============================================================================
-- Public API
-- =============================================================================

--- Creates a gateway. `options` has the `addresses` to listen on, the login
--- state `auth` and the `hub_port`, where visitors log in.
function Gateway.new(options)
    return setmetatable({
        addresses = options.addresses,
        auth = options.auth,
        hub_port = options.hub_port,
        servers = {},
        connections = {},
    }, Gateway)
end

--- Lets visitors in to the app on `port`. Returns true, or nil and an error;
--- then no address is open.
function Gateway:open(port)
    self.servers[port] = {}
    for _, address in ipairs(self.addresses) do
        local server = uv.new_tcp()
        table.insert(self.servers[port], server)
        local ok, err = server:bind(address, port)
        if ok then
            ok, err = server:listen(LISTEN_BACKLOG, function(accept_err)
                if not accept_err then
                    self:accept_visitor(server, port)
                end
            end)
        end
        if not ok then
            self:close(port)
            return nil, string.format("listen on %s:%d: %s", address, port,
                tostring(err))
        end
    end
    return true
end

--- Lets no new visitors in to the app on `port`.
function Gateway:close(port)
    for _, server in ipairs(self.servers[port] or {}) do
        close_handle(server)
    end
    self.servers[port] = nil
end

--- Ends every connection of a visitor who logs out.
function Gateway:close_session(token)
    for connection in pairs(self.connections) do
        if connection.token == token then
            self:close_connection(connection)
        end
    end
end

return Gateway
