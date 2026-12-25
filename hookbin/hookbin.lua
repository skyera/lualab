local http = require("http")
local json = require("json")
local runtime_label = require("../runtime_label")

local DEFAULT_PORT = 8105
local DEFAULT_HOST = "127.0.0.1"
local PUBLIC_HOST = "0.0.0.0"
local DEFAULT_MAX_REQUESTS = 100
local MAX_BODY_BYTES = 64 * 1024
local PREVIEW_LIMIT = 80

local STYLES = [[
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body {
    font-family: system-ui, -apple-system, sans-serif;
    max-width: 900px;
    margin: 2rem auto;
    padding: 0 1rem;
    line-height: 1.5;
  }
  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    flex-wrap: wrap;
    gap: 0.75rem;
    margin-bottom: 1.25rem;
    border-bottom: 1px solid #8884;
    padding-bottom: 0.5rem;
  }
  header h1 { font-size: 1.25rem; margin: 0; }
  header a { text-decoration: none; color: inherit; }
  nav { display: flex; gap: 0.75rem; align-items: center; }
  .hint {
    background: #8881;
    border: 1px solid #8883;
    border-radius: 6px;
    padding: 0.65rem 0.9rem;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 0.85rem;
    margin-bottom: 1rem;
    overflow-x: auto;
  }
  button, .btn {
    font: inherit;
    font-size: 0.85rem;
    padding: 0.35rem 0.75rem;
    border-radius: 6px;
    border: 1px solid #8886;
    background: transparent;
    color: inherit;
    cursor: pointer;
    text-decoration: none;
    display: inline-block;
  }
  button.danger { color: #dc2626; border-color: #dc262688; }
  .badge {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 0.75rem;
    font-weight: 700;
    padding: 0.15rem 0.45rem;
    border-radius: 4px;
    color: #fff;
    background: #64748b;
  }
  .badge-GET { background: #16a34a; }
  .badge-POST { background: #2563eb; }
  .badge-PUT { background: #d97706; }
  .badge-PATCH { background: #7c3aed; }
  .badge-DELETE { background: #dc2626; }
  ul.reqs { list-style: none; padding: 0; margin: 0; }
  ul.reqs li {
    display: flex;
    gap: 0.75rem;
    align-items: baseline;
    padding: 0.6rem 0;
    border-bottom: 1px solid #8883;
  }
  .path { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  .preview {
    color: #888;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 0.85rem;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    flex: 1;
  }
  .meta { color: #888; font-size: 0.82rem; white-space: nowrap; }
  pre {
    width: 100%;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 0.88rem;
    padding: 0.75rem;
    border: 1px solid #8886;
    border-radius: 6px;
    white-space: pre-wrap;
    word-break: break-word;
    margin: 0.5rem 0 1rem;
  }
  table {
    width: 100%;
    border-collapse: collapse;
    font-size: 0.88rem;
    margin: 0.5rem 0 1rem;
  }
  th, td {
    text-align: left;
    padding: 0.35rem 0.5rem;
    border-bottom: 1px solid #8883;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    vertical-align: top;
    word-break: break-word;
  }
  th { width: 28%; color: #888; }
  .empty { color: #888; padding: 1.5rem 0; }
  h2 { font-size: 1rem; margin: 1.25rem 0 0.25rem; }
  .runtime-label { text-align: center; font-size: 0.8rem; color: #888; }
</style>
]]

local function parse_positive_int(raw, flag, max_val)
    local parsed = tonumber(raw)
    if not parsed or parsed % 1 ~= 0
        or parsed < 1 or parsed > max_val then
        return nil, string.format(
            "error: invalid %s value: %s (expected 1-%d)",
            flag,
            tostring(raw),
            max_val
        )
    end
    return parsed
end

local function parse_cli(cli_args)
    local host = DEFAULT_HOST
    local port = DEFAULT_PORT
    local max_requests = DEFAULT_MAX_REQUESTS
    local i = 1

    while i <= #cli_args do
        local item = cli_args[i]
        if item == "--public" then
            host = PUBLIC_HOST
        elseif item == "--port" then
            local val, err = parse_positive_int(cli_args[i + 1], "--port",
                65535)
            if not val then
                return nil, err
            end
            port = val
            i = i + 1
        elseif item == "--max" then
            local val, err = parse_positive_int(cli_args[i + 1], "--max",
                1000)
            if not val then
                return nil, err
            end
            max_requests = val
            i = i + 1
        end
        i = i + 1
    end

    return { host = host, port = port, max_requests = max_requests }
end

local function escape_html(str)
    str = tostring(str or "")
    str = str:gsub("&", "&amp;")
    str = str:gsub("<", "&lt;")
    str = str:gsub(">", "&gt;")
    str = str:gsub("\"", "&quot;")
    return str
end

local function format_size(bytes)
    if bytes < 1024 then
        return string.format("%d B", bytes)
    end
    return string.format("%.1f KB", bytes / 1024)
end

local function split_url(url)
    local raw = url or "/"
    local path, query = raw:match("^([^?]*)%?(.*)$")
    if path then
        if path == "" then
            path = "/"
        end
        return path, query
    end
    return raw, ""
end

local function get_remote_ip(req)
    local sock = req.socket
    if sock and sock.address then
        local ok, addr = pcall(function()
            return sock:address()
        end)
        if ok and addr and addr.ip then
            return addr.ip
        end
    end
    return "unknown"
end

local function copy_headers(headers)
    local out = {}
    if not headers then
        return out
    end
    for k, v in pairs(headers) do
        if type(k) == "table" then
            out[tostring(k[1])] = tostring(k[2])
        else
            out[tostring(k)] = tostring(v)
        end
    end
    return out
end

local function page_html(title, body, nav_extra)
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
        "<h1><a href=\"/\">hookbin</a></h1>",
        "<nav>" .. (nav_extra or "") .. "</nav>",
        "</header>",
        body,
        "<p class=\"runtime-label\">" .. runtime_label.text .. "</p>",
        "</body>",
        "</html>",
    }, "\n")
end

local function send(res, status, content_type, body)
    res:writeHead(status, { ["Content-Type"] = content_type })
    res:finish(body)
end

local function send_json(res, status, payload)
    send(res, status, "application/json; charset=utf-8",
        json.stringify(payload) .. "\n")
end

local config, cli_err = parse_cli(args or {})
if not config then
    io.stderr:write(cli_err .. "\n")
    os.exit(1)
end

local records = {}
local by_id = {}
local next_id = 1

local function store_record(rec)
    table.insert(records, 1, rec)
    by_id[rec.id] = rec

    while #records > config.max_requests do
        local evicted = table.remove(records)
        if evicted then
            by_id[evicted.id] = nil
        end
    end
end

local function clear_records()
    records = {}
    by_id = {}
end

local function is_hook_path(path)
    return path == "/hook" or path:sub(1, 6) == "/hook/"
end

local function handle_capture(req, res, path, query)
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
            send_json(res, 413, {
                ok = false,
                error = "request body exceeds 64 KB limit",
            })
            return
        end
        table.insert(chunks, chunk)
    end)

    req:on("end", function()
        if too_large then
            return
        end

        local body = table.concat(chunks)
        local id = next_id
        next_id = next_id + 1

        local record = {
            id = id,
            method = req.method or "GET",
            path = path,
            query = query,
            headers = copy_headers(req.headers),
            body = body,
            size = #body,
            timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
            remote_ip = get_remote_ip(req),
        }

        store_record(record)
        send_json(res, 200, { ok = true, id = id, bin = path })
    end)
end

local function render_row(rec)
    local flat = (rec.body or ""):gsub("%s+", " ")
    local preview = flat:sub(1, PREVIEW_LIMIT)
    if #flat > PREVIEW_LIMIT then
        preview = preview .. "..."
    end
    local method = escape_html(rec.method)
    local full_path = rec.path
    if rec.query ~= "" then
        full_path = full_path .. "?" .. rec.query
    end
    return string.format(
        "<li>"
            .. "<span class=\"badge badge-%s\">%s</span>"
            .. "<a class=\"path\" href=\"/r/%d\">%s</a>"
            .. "<span class=\"preview\">%s</span>"
            .. "<span class=\"meta\">%s &middot; %s</span>"
            .. "</li>",
        method,
        method,
        rec.id,
        escape_html(full_path),
        escape_html(preview),
        format_size(rec.size),
        escape_html(rec.timestamp)
    )
end

local function handle_dashboard(res)
    local sample_cmd = string.format(
        "curl -X POST http://%s:%d/hook/test "
            .. "-H 'Content-Type: application/json'"
            .. " -d '{\"event\":\"ping\"}'",
        config.host,
        config.port
    )

    local rows = {}
    for _, rec in ipairs(records) do
        table.insert(rows, render_row(rec))
    end
    if #rows == 0 then
        table.insert(rows,
            "<li class=\"empty\">Waiting for requests on /hook...</li>")
    end

    local body = table.concat({
        "<div class=\"hint\">" .. escape_html(sample_cmd) .. "</div>",
        string.format(
            "<p class=\"meta\">Showing %d captured request(s) (max %d)</p>",
            #records,
            config.max_requests
        ),
        "<ul class=\"reqs\" id=\"reqs\">",
        table.concat(rows, "\n"),
        "</ul>",
        "<script>",
        "var timer = null;",
        "function togglePoll(cb) {",
        "  if (cb.checked) {",
        "    timer = setInterval(function() {",
        "      location.reload();",
        "    }, 2000);",
        "  } else if (timer) {",
        "    clearInterval(timer); timer = null;",
        "  }",
        "}",
        "</script>",
    }, "\n")

    local nav = table.concat({
        "<label class=\"meta\"><input type=\"checkbox\" "
            .. "onchange=\"togglePoll(this)\"> Auto-refresh</label>",
        "<a class=\"btn\" href=\"/api/requests\">JSON</a>",
        "<form method=\"POST\" action=\"/clear\">",
        "<button class=\"danger\" type=\"submit\">Clear</button>",
        "</form>",
    }, "\n")

    send(res, 200, "text/html; charset=utf-8",
        page_html("hookbin", body, nav))
end

local function render_headers_table(headers)
    local keys = {}
    for k in pairs(headers) do
        table.insert(keys, k)
    end
    table.sort(keys)

    if #keys == 0 then
        return "<p class=\"meta\">No headers</p>"
    end

    local rows = { "<table>" }
    for _, k in ipairs(keys) do
        table.insert(rows, string.format(
            "<tr><th>%s</th><td>%s</td></tr>",
            escape_html(k),
            escape_html(headers[k])
        ))
    end
    table.insert(rows, "</table>")
    return table.concat(rows, "\n")
end

local function handle_detail(res, id)
    local rec = by_id[id]
    if not rec then
        send(res, 404, "text/plain; charset=utf-8", "Request not found\n")
        return
    end

    local full_path = rec.path
    if rec.query ~= "" then
        full_path = full_path .. "?" .. rec.query
    end
    local method = escape_html(rec.method)
    local body_text = rec.body ~= "" and escape_html(rec.body)
        or "<span class=\"meta\">(empty body)</span>"

    local body = table.concat({
        string.format(
            "<p><span class=\"badge badge-%s\">%s</span> "
                .. "<span class=\"path\">%s</span></p>",
            method,
            method,
            escape_html(full_path)
        ),
        string.format(
            "<p class=\"meta\">#%d &middot; %s &middot; %s &middot; %s</p>",
            rec.id,
            escape_html(rec.timestamp),
            escape_html(rec.remote_ip),
            format_size(rec.size)
        ),
        "<h2>Headers</h2>",
        render_headers_table(rec.headers),
        "<h2>Body</h2>",
        "<pre>" .. body_text .. "</pre>",
    }, "\n")

    local nav = table.concat({
        "<a class=\"btn\" href=\"/\">Back</a>",
        string.format("<a class=\"btn\" href=\"/api/requests/%d\">JSON</a>",
            rec.id),
    }, "\n")

    send(res, 200, "text/html; charset=utf-8",
        page_html("hookbin #" .. rec.id, body, nav))
end

local function handle_clear(req, res)
    clear_records()
    local accept = ""
    if req.headers and req.headers["accept"] then
        accept = tostring(req.headers["accept"])
    end
    if accept:find("application/json", 1, true) then
        send_json(res, 200, { ok = true, cleared = true })
        return
    end
    res:writeHead(303, {
        ["Location"] = "/",
        ["Content-Type"] = "text/plain; charset=utf-8",
    })
    res:finish("Cleared\n")
end

local function route(req, res)
    local path, query = split_url(req.url)
    local method = req.method or "GET"

    if is_hook_path(path) then
        handle_capture(req, res, path, query)
        return
    end

    if method == "GET" and path == "/" then
        handle_dashboard(res)
        return
    end

    if method == "GET" and path == "/api/requests" then
        send_json(res, 200, records)
        return
    end

    local api_id = path:match("^/api/requests/(%d+)$")
    if method == "GET" and api_id then
        local rec = by_id[tonumber(api_id)]
        if not rec then
            send_json(res, 404, { ok = false, error = "not found" })
            return
        end
        send_json(res, 200, rec)
        return
    end

    local view_id = path:match("^/r/(%d+)$")
    if method == "GET" and view_id then
        handle_detail(res, tonumber(view_id))
        return
    end

    if method == "POST" and path == "/clear" then
        handle_clear(req, res)
        return
    end

    send(res, 404, "text/plain; charset=utf-8", "Not found\n")
end

local server = http.createServer(route)
server:listen(config.port, config.host)
print(string.format(
    "hookbin listening on http://%s:%d (capture: /hook, max: %d)",
    config.host,
    config.port,
    config.max_requests
))
