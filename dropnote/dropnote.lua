local http = require("http")
local fs = require("fs")

local PORT = 8500
local HOST = "127.0.0.1"
local DATA_DIR = "notes"

for _, arg in ipairs(args) do
    if arg == "--public" then
        HOST = "0.0.0.0"
    end
end

local notes = {}
local next_id = 1

local function load_notes()
    if not fs.existsSync(DATA_DIR) then
        local ok, err = fs.mkdirSync(DATA_DIR)
        if not ok then
            error("failed to create " .. DATA_DIR .. ": " .. tostring(err))
        end
        return
    end

    local files = fs.readdirSync(DATA_DIR) or {}
    for _, name in ipairs(files) do
        local id = name:match("^(%d+)%.txt$")
        if id then
            local path = DATA_DIR .. "/" .. name
            local content = fs.readFileSync(path)
            if content then
                notes[id] = content
                local num = tonumber(id)
                if num >= next_id then
                    next_id = num + 1
                end
            end
        end
    end
end

local function save_note(id, text)
    local path = DATA_DIR .. "/" .. id .. ".txt"
    local ok, err = fs.writeFileSync(path, text)
    if not ok then
        return false, "failed to write " .. path .. ": " .. tostring(err)
    end
    return true
end

local FORM_HTML = [[
<!doctype html>
<html>
    <body>
        <h3>dropnote</h3>
        <form method="POST" action="/drop">
            <textarea name="text" rows="8" cols="50"></textarea><br>
            <button type="submit">Drop Note</button>
        </form>
        <p><a href="/list">All notes</a></p>
    </body>
</html>
]]

local function send(res, status, content_type, body)
    res:writeHead(status, { ["Content-Type"] = content_type })
    res:finish(body)
end

local function url_decode(str)
    str = str:gsub("+", " ")
    return str:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)
end

local function escape_html(str)
    str = str:gsub("&", "&amp;")
    str = str:gsub("<", "&lt;")
    str = str:gsub(">", "&gt;")
    return str
end

local function handle_create(req, res)
    local chunks = {}

    req:on("data", function(chunk)
        table.insert(chunks, chunk)
    end)

    req:on("end", function()
        local raw = table.concat(chunks)
        local text = raw:match("^text=(.*)$")
        if text then
            text = url_decode(text)
        else
            text = raw
        end

        local id = tostring(next_id)
        local ok, err = save_note(id, text)
        if not ok then
            send(res, 500, "text/plain", err .. "\n")
            return
        end

        next_id = next_id + 1
        notes[id] = text

        local location = "/n/" .. id
        res:writeHead(303, { ["Location"] = location })
        res:finish("Saved at " .. location .. "\n")
    end)
end

local function handle_list(res)
    local ids = {}
    for id in pairs(notes) do
        table.insert(ids, tonumber(id))
    end
    table.sort(ids)

    local lines = {
        "<!doctype html>",
        "<html><body>",
        "<h3>dropnote list</h3>",
        "<p><a href=\"/\">New note</a></p>",
        "<ul>",
    }

    for _, num in ipairs(ids) do
        local id = tostring(num)
        local preview = notes[id]:gsub("%s+", " "):sub(1, 50)
        local item = string.format(
            "<li><a href=\"/n/%s\">#%s</a>: %s</li>",
            id,
            id,
            escape_html(preview)
        )
        table.insert(lines, item)
    end

    if #ids == 0 then
        table.insert(lines, "<li>No notes yet.</li>")
    end

    table.insert(lines, "</ul></body></html>")
    send(res, 200, "text/html; charset=utf-8", table.concat(lines, "\n"))
end

local function handle(req, res)
    if req.method == "GET" and req.url == "/" then
        send(res, 200, "text/html; charset=utf-8", FORM_HTML)
        return
    end
    if req.method == "POST" and req.url == "/drop" then
        handle_create(req, res)
        return
    end

    local id = req.url:match("^/n/(%d+)$")
    if req.method == "GET" and id then
        local content = notes[id]
        if not content then
            send(res, 404, "text/plain", "Note not found\n")
            return
        end
        send(res, 200, "text/plain; charset=utf-8", content)
        return
    end

    if req.method == "GET" and req.url == "/list" then
        handle_list(res)
        return
    end

    send(res, 404, "text/plain", "Not found\n")
end

load_notes()
local server = http.createServer(handle)
server:listen(PORT, HOST)
print(string.format("Listening on http://%s:%d", HOST, PORT))
