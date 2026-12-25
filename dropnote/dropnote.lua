local http = require("http")
local fs = require("fs")
local runtime_label = require("../runtime_label")

local DEFAULT_PORT = 8104
local DEFAULT_HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local DATA_DIR = "notes"
local MAX_BODY_BYTES = 64 * 1024
local PREVIEW_LIMIT = 60

local STYLES = [[
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body {
    font-family: system-ui, -apple-system, sans-serif;
    max-width: 720px;
    margin: 2rem auto;
    padding: 0 1rem;
    line-height: 1.5;
  }
  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 1rem;
    margin-bottom: 1.25rem;
    border-bottom: 1px solid #8884;
    padding-bottom: 0.5rem;
  }
  header h1 { font-size: 1.25rem; margin: 0; }
  header a { text-decoration: none; color: inherit; }
  nav { display: flex; gap: 0.75rem; font-size: 0.95rem; }
  textarea, pre {
    width: 100%;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 0.95rem;
    padding: 0.75rem;
    border: 1px solid #8886;
    border-radius: 6px;
    background: transparent;
    color: inherit;
  }
  textarea { min-height: 14rem; resize: vertical; }
  pre { white-space: pre-wrap; word-break: break-word; margin: 0; }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 0.5rem;
    align-items: center;
    margin-top: 0.75rem;
  }
  button, .btn {
    font: inherit;
    font-size: 0.9rem;
    padding: 0.45rem 0.9rem;
    border-radius: 6px;
    border: 1px solid #8886;
    background: transparent;
    color: inherit;
    cursor: pointer;
    text-decoration: none;
    display: inline-block;
  }
  button.primary {
    background: #2563eb;
    border-color: #2563eb;
    color: #fff;
  }
  button.danger { color: #dc2626; border-color: #dc262688; }
  ul.notes { list-style: none; padding: 0; margin: 0; }
  ul.notes li {
    display: flex;
    gap: 0.75rem;
    align-items: baseline;
    padding: 0.55rem 0;
    border-bottom: 1px solid #8883;
  }
  .meta { color: #888; font-size: 0.85rem; white-space: nowrap; }
  .preview {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    flex: 1;
  }
  .empty { color: #888; padding: 1rem 0; }
  .runtime-label { text-align: center; font-size: 0.8rem; color: #888; }
</style>
]]

local function parse_cli(cli_args)
    local host = DEFAULT_HOST
    local port = DEFAULT_PORT
    local i = 1

    while i <= #cli_args do
        local item = cli_args[i]
        if item == "--public" then
            host = PUBLIC_HOST
        elseif item == "--port" then
            local raw = cli_args[i + 1]
            local parsed = tonumber(raw)
            if not parsed or parsed % 1 ~= 0
                or parsed < 1 or parsed > 65535 then
                return nil, "error: invalid --port value: "
                    .. tostring(raw)
            end
            port = parsed
            i = i + 1
        end
        i = i + 1
    end

    return { host = host, port = port }
end

local function escape_html(str)
    str = str:gsub("&", "&amp;")
    str = str:gsub("<", "&lt;")
    str = str:gsub(">", "&gt;")
    str = str:gsub("\"", "&quot;")
    return str
end

local function url_decode(str)
    str = str:gsub("+", " ")
    return str:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)
end

local function page_html(title, body)
    return table.concat({
        "<!doctype html>",
        "<html>",
        "<head>",
        "<meta charset=\"utf-8\">",
        "<meta name=\"viewport\" content=\"width=device-width, "
            .. "initial-scale=1\">",
        "<title>" .. escape_html(title) .. "</title>",
        STYLES,
        "</head>",
        "<body>",
        "<header>",
        "<h1><a href=\"/\">dropnote</a></h1>",
        "<nav><a href=\"/\">New</a><a href=\"/list\">All notes</a></nav>",
        "</header>",
        body,
        "<p class=\"runtime-label\">" .. runtime_label.text .. "</p>",
        "</body>",
        "</html>",
    }, "\n")
end

local function format_size(bytes)
    if bytes < 1024 then
        return string.format("%d B", bytes)
    end
    return string.format("%.1f KB", bytes / 1024)
end

local function send(res, status, content_type, body)
    res:writeHead(status, { ["Content-Type"] = content_type })
    res:finish(body)
end

local function redirect(res, location, body)
    res:writeHead(303, {
        ["Location"] = location,
        ["Content-Type"] = "text/plain; charset=utf-8",
    })
    res:finish(body)
end

local notes = {}
local next_id = 1

local function note_path(id)
    return DATA_DIR .. "/" .. id .. ".txt"
end

local function load_notes()
    if not fs.existsSync(DATA_DIR) then
        local ok, err = fs.mkdirSync(DATA_DIR)
        if not ok then
            error("failed to create " .. DATA_DIR .. ": " .. tostring(err))
        end
        print("Created notes directory: " .. DATA_DIR)
        return
    end

    local files = fs.readdirSync(DATA_DIR) or {}
    local count = 0

    for _, name in ipairs(files) do
        local id = name:match("^(%d+)%.txt$")
        if id then
            local content = fs.readFileSync(DATA_DIR .. "/" .. name)
            if content then
                notes[id] = content
                count = count + 1
                local num = tonumber(id)
                if num >= next_id then
                    next_id = num + 1
                end
            end
        end
    end

    print(string.format("Loaded %d note(s) from %s/", count, DATA_DIR))
end

local function save_note(id, text)
    local path = note_path(id)
    local tmp_path = path .. ".tmp"
    local ok, err = fs.writeFileSync(tmp_path, text)
    if not ok then
        return false, "failed to write " .. tmp_path .. ": " .. tostring(err)
    end

    local renamed, rename_err = fs.renameSync(tmp_path, path)
    if not renamed then
        fs.unlinkSync(tmp_path)
        return false, "failed to save " .. path .. ": " .. tostring(rename_err)
    end

    return true
end

local function delete_note(id)
    local path = note_path(id)
    local ok, err = fs.unlinkSync(path)
    if not ok then
        return false, "failed to delete " .. path .. ": " .. tostring(err)
    end
    notes[id] = nil
    return true
end

local function handle_home(res)
    local body = table.concat({
        "<form method=\"POST\" action=\"/drop\">",
        "<textarea name=\"text\" placeholder=\"Drop a note here...\" "
            .. "autofocus required></textarea>",
        "<div class=\"actions\">",
        "<button class=\"primary\" type=\"submit\">Drop Note</button>",
        "<span class=\"meta\">Max 64 KB</span>",
        "</div>",
        "</form>",
    }, "\n")
    send(res, 200, "text/html; charset=utf-8", page_html("dropnote", body))
end

local function handle_create(req, res)
    local chunks = {}
    local total = 0
    local too_large = false

    req:on("data", function(chunk)
        if too_large then
            return
        end
        total = total + #chunk
        if total > MAX_BODY_BYTES then
            too_large = true
            send(res, 413, "text/plain; charset=utf-8",
                "Note too large (max 64 KB)\n")
            return
        end
        table.insert(chunks, chunk)
    end)

    req:on("end", function()
        if too_large then
            return
        end

        local raw = table.concat(chunks)
        local text = raw:match("^text=(.*)$")
        if text then
            text = url_decode(text)
        else
            text = raw
        end

        if text:match("^%s*$") then
            send(res, 400, "text/plain; charset=utf-8",
                "Note cannot be empty\n")
            return
        end

        local id = tostring(next_id)
        local ok, err = save_note(id, text)
        if not ok then
            send(res, 500, "text/plain; charset=utf-8", err .. "\n")
            return
        end

        next_id = next_id + 1
        notes[id] = text

        local location = "/n/" .. id
        redirect(res, location, "Saved at " .. location .. "\n")
    end)
end

local function render_note_item(id, content)
    local flat = content:gsub("%s+", " ")
    local preview = flat:sub(1, PREVIEW_LIMIT)
    if #flat > PREVIEW_LIMIT then
        preview = preview .. "..."
    end
    return string.format(
        "<li><a href=\"/n/%s\">#%s</a>"
            .. "<span class=\"preview\">%s</span>"
            .. "<span class=\"meta\">%s</span></li>",
        id,
        id,
        escape_html(preview),
        format_size(#content)
    )
end

local function handle_list(res)
    local ids = {}
    for id in pairs(notes) do
        table.insert(ids, tonumber(id))
    end
    table.sort(ids, function(a, b)
        return a > b
    end)

    local lines = {
        string.format("<p class=\"meta\">%d note(s)</p>", #ids),
        "<ul class=\"notes\">",
    }

    for _, num in ipairs(ids) do
        local id = tostring(num)
        table.insert(lines, render_note_item(id, notes[id]))
    end

    if #ids == 0 then
        table.insert(lines, "<li class=\"empty\">No notes yet.</li>")
    end

    table.insert(lines, "</ul>")
    local html = page_html("dropnote - list", table.concat(lines, "\n"))
    send(res, 200, "text/html; charset=utf-8", html)
end

local function handle_view(res, id, is_raw)
    local content = notes[id]
    if not content then
        send(res, 404, "text/plain; charset=utf-8", "Note not found\n")
        return
    end

    if is_raw then
        send(res, 200, "text/plain; charset=utf-8", content)
        return
    end

    local body = table.concat({
        string.format("<p class=\"meta\">Note #%s &middot; %s</p>",
            id, format_size(#content)),
        "<pre id=\"note\">" .. escape_html(content) .. "</pre>",
        "<div class=\"actions\">",
        "<a class=\"btn\" href=\"/n/" .. id .. "/raw\">Raw</a>",
        "<button type=\"button\" onclick=\"copyNote(this)\">Copy</button>",
        "<form method=\"POST\" action=\"/n/" .. id .. "/delete\">",
        "<button class=\"danger\" type=\"submit\">Delete</button>",
        "</form>",
        "</div>",
        "<script>",
        "function copyNote(btn) {",
        "  var el = document.getElementById('note');",
        "  if (!navigator.clipboard) { return; }",
        "  navigator.clipboard.writeText(el.textContent).then(function() {",
        "    btn.textContent = 'Copied';",
        "    setTimeout(function() { btn.textContent = 'Copy'; }, 1200);",
        "  });",
        "}",
        "</script>",
    }, "\n")
    send(res, 200, "text/html; charset=utf-8",
        page_html("dropnote #" .. id, body))
end

local function handle_delete(res, id)
    if not notes[id] then
        send(res, 404, "text/plain; charset=utf-8", "Note not found\n")
        return
    end

    local ok, err = delete_note(id)
    if not ok then
        send(res, 500, "text/plain; charset=utf-8", err .. "\n")
        return
    end

    redirect(res, "/list", "Deleted #" .. id .. "\n")
end

local function route(req, res)
    local path = (req.url or "/"):match("^([^?]+)") or "/"
    local method = req.method

    if method == "GET" and path == "/" then
        handle_home(res)
        return
    end

    if method == "POST" and path == "/drop" then
        handle_create(req, res)
        return
    end

    if method == "GET" and path == "/list" then
        handle_list(res)
        return
    end

    local raw_id = path:match("^/n/(%d+)/raw$")
    if method == "GET" and raw_id then
        handle_view(res, raw_id, true)
        return
    end

    local delete_id = path:match("^/n/(%d+)/delete$")
    if method == "POST" and delete_id then
        handle_delete(res, delete_id)
        return
    end

    local view_id = path:match("^/n/(%d+)$")
    if method == "GET" and view_id then
        handle_view(res, view_id, false)
        return
    end

    send(res, 404, "text/plain; charset=utf-8", "Not found\n")
end

local config, cli_err = parse_cli(args or {})
if not config then
    io.stderr:write(cli_err .. "\n")
    os.exit(1)
end

load_notes()
local server = http.createServer(route)
server:listen(config.port, config.host)
print(string.format("Listening on http://%s:%d", config.host, config.port))
