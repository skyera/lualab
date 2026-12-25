-- =============================================================================
-- Quick Notes - Luvit REST CRUD + JSON Persistence Server
-- =============================================================================

local fs = require("fs")
local http = require("http")
local json = require("json")
local path = require("path")
local url = require("url")

local runtime_label = require("../runtime_label")

local HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local PORT = 8112

-- luacheck: push ignore 113 143 (luvit globals)
local BASE_DIR = (module and module.dir) or process.cwd()
-- luacheck: pop
local PUBLIC_DIR = path.join(BASE_DIR, "public")
local DATA_FILE = path.join(BASE_DIR, "notes.json")
local MAX_BODY_BYTES = 16 * 1024

local VALID_COLORS = {
    yellow = true,
    mint = true,
    sky = true,
    coral = true,
}

local STATIC_FILES = {
    ["/"] = { file = "index.html", mime = "text/html; charset=utf-8" },
    ["/app.js"] = {
        file = "app.js",
        mime = "application/javascript; charset=utf-8",
    },
}

local function load_notes()
    local raw = fs.readFileSync(DATA_FILE)
    if not raw then
        io.stderr:write("info: starting fresh (no " .. DATA_FILE .. ")\n")
        return {}
    end
    local ok, parsed = pcall(json.parse, raw)
    if not ok or type(parsed) ~= "table" then
        io.stderr:write("warn: invalid JSON in " .. DATA_FILE .. "\n")
        return {}
    end
    return parsed
end

local notes = load_notes()

local function send_response(res, status, mime, body)
    res.statusCode = status
    res:setHeader("Content-Type", mime)
    res:setHeader("Content-Length", #body)
    res:finish(body)
end

local function send_json(res, status, payload)
    send_response(res, status, "application/json", json.stringify(payload))
end

local function save_notes()
    local ok, err = fs.writeFileSync(DATA_FILE, json.stringify(notes))
    if not ok then
        io.stderr:write(
            "error: save " .. DATA_FILE .. ": " .. tostring(err) .. "\n"
        )
        return nil, err
    end
    return true
end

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

local function handle_add_note(req, res)
    read_body(req, function(raw, read_err)
        if not raw then
            send_json(res, 413, { error = read_err })
            return
        end
        local ok, payload = pcall(json.parse, raw)
        if not ok or type(payload) ~= "table" then
            send_json(res, 400, { error = "invalid JSON body" })
            return
        end
        local text = tostring(payload.text or ""):match("^%s*(.-)%s*$")
        if text == "" then
            send_json(res, 400, { error = "note text cannot be empty" })
            return
        end
        local color = VALID_COLORS[payload.color] and payload.color or "yellow"
        local note = {
            id = tostring(os.time()) .. "-" .. tostring(#notes + 1),
            text = text,
            color = color,
            created = os.date("%H:%M"),
        }
        table.insert(notes, 1, note)
        if not save_notes() then
            send_json(res, 500, { error = "failed to save notes" })
            return
        end
        send_json(res, 201, note)
    end)
end

local function handle_delete_note(res, note_id)
    for i, note in ipairs(notes) do
        if note.id == note_id then
            table.remove(notes, i)
            if not save_notes() then
                send_json(res, 500, { error = "failed to save notes" })
                return
            end
            send_json(res, 200, { ok = true })
            return
        end
    end
    send_json(res, 404, { error = "note not found" })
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

local server = http.createServer(function(req, res)
    local pathname = url.parse(req.url).pathname or "/"
    if req.method == "GET" and pathname == "/api/notes" then
        send_json(res, 200, notes)
        return
    end
    if req.method == "POST" and pathname == "/api/notes" then
        handle_add_note(req, res)
        return
    end
    if req.method == "DELETE" then
        local del_id = pathname:match("^/api/notes/(.+)$")
        if del_id then
            handle_delete_note(res, del_id)
            return
        end
    end
    local route = req.method == "GET" and STATIC_FILES[pathname]
    if route then
        serve_static(res, route)
        return
    end
    send_response(res, 404, "text/plain; charset=utf-8", "Not Found")
end)

local listen_host = get_host()
server:listen(PORT, listen_host, function()
    print(string.format(
        "Quick Notes running at http://%s:%d/",
        listen_host,
        PORT
    ))
end)
