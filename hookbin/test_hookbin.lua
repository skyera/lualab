local function encode_json(val)
    local kind = type(val)
    if kind == "string" then
        local escaped = val:gsub("\\", "\\\\")
            :gsub("\"", "\\\"")
            :gsub("\n", "\\n")
            :gsub("\r", "\\r")
        return "\"" .. escaped .. "\""
    end
    if kind == "number" or kind == "boolean" then
        return tostring(val)
    end
    if kind == "table" then
        local is_array = (#val > 0) or next(val) == nil
        if is_array then
            local items = {}
            for _, item in ipairs(val) do
                table.insert(items, encode_json(item))
            end
            return "[" .. table.concat(items, ",") .. "]"
        end
        local pairs_out = {}
        local keys = {}
        for k in pairs(val) do
            table.insert(keys, tostring(k))
        end
        table.sort(keys)
        for _, k in ipairs(keys) do
            local entry = encode_json(k) .. ":" .. encode_json(val[k])
            table.insert(pairs_out, entry)
        end
        return "{" .. table.concat(pairs_out, ",") .. "}"
    end
    return "null"
end

local function load_app(cli_args)
    local captured = {}
    package.loaded["http"] = nil
    package.loaded["json"] = nil

    package.preload["http"] = function()
        return {
            createServer = function(handler)
                captured.handler = handler
                return {
                    listen = function(_, port, host)
                        captured.port = port
                        captured.host = host
                    end,
                }
            end,
        }
    end

    package.preload["json"] = function()
        return { stringify = encode_json }
    end

    local prev_args = rawget(_G, "args")
    local prev_print = print
    rawset(_G, "args", cli_args or {})
    rawset(_G, "print", function() end)

    local chunk, err = loadfile("hookbin/hookbin.lua")
    assert(chunk, err)
    chunk()

    rawset(_G, "args", prev_args)
    rawset(_G, "print", prev_print)
    package.loaded["http"] = nil
    package.loaded["json"] = nil
    package.preload["http"] = nil
    package.preload["json"] = nil

    return captured
end

local function request(handler, method, url, headers, chunks)
    local listeners = {}
    local res = { status = nil, headers = nil, body = nil }

    function res:writeHead(status, res_headers)
        self.status = status
        self.headers = res_headers or {}
    end

    function res:finish(body)
        self.body = body or ""
    end

    local req = {
        method = method,
        url = url,
        headers = headers or {},
    }
    function req:on(event, cb)
        listeners[event] = cb
    end

    handler(req, res)

    if chunks and listeners["data"] then
        for _, chunk in ipairs(chunks) do
            listeners["data"](chunk)
        end
    end
    if listeners["end"] then
        listeners["end"]()
    end

    return res
end

local function test_cli_flags()
    local default_app = load_app({})
    assert(default_app.host == "127.0.0.1")
    assert(default_app.port == 8105)

    local custom_app = load_app({ "--public", "--port", "9100", "--max", "5" })
    assert(custom_app.host == "0.0.0.0")
    assert(custom_app.port == 9100)
end

local function test_capture_and_inspect()
    local app = load_app({})

    local empty_dash = request(app.handler, "GET", "/")
    assert(empty_dash.status == 200)
    assert(empty_dash.body:find("Waiting for requests on /hook...", 1, true))

    local cap = request(
        app.handler,
        "POST",
        "/hook/stripe?env=test",
        { ["content-type"] = "application/json", ["x-sig"] = "<b>bad</b>" },
        { "{\"event\":\"paid\"}" }
    )
    assert(cap.status == 200)
    assert(cap.body:find("\"ok\":true", 1, true))
    assert(cap.body:find("\"id\":1", 1, true))

    local dash = request(app.handler, "GET", "/")
    assert(dash.status == 200)
    assert(dash.body:find("/hook/stripe?env=test", 1, true))
    assert(dash.body:find("1 captured request(s)", 1, true))

    local detail = request(app.handler, "GET", "/r/1")
    assert(detail.status == 200)
    assert(detail.body:find("&lt;b&gt;bad&lt;/b&gt;", 1, true))
    assert(detail.body:find("event", 1, true))

    local api_list = request(app.handler, "GET", "/api/requests")
    assert(api_list.status == 200)
    assert(api_list.body:find("/hook/stripe", 1, true))

    local api_one = request(app.handler, "GET", "/api/requests/1")
    assert(api_one.status == 200)
    assert(api_one.body:find("\"method\":\"POST\"", 1, true))

    local api_miss = request(app.handler, "GET", "/api/requests/999")
    assert(api_miss.status == 404)
end

local function test_ring_buffer_and_clear()
    local app = load_app({ "--max", "2" })

    request(app.handler, "GET", "/hook/1")
    request(app.handler, "PUT", "/hook/2", {}, { "two" })
    request(app.handler, "DELETE", "/hook/3")

    local evicted = request(app.handler, "GET", "/r/1")
    assert(evicted.status == 404)

    local newest = request(app.handler, "GET", "/r/3")
    assert(newest.status == 200)

    local list = request(app.handler, "GET", "/api/requests")
    local pos3 = list.body:find("/hook/3", 1, true)
    local pos2 = list.body:find("/hook/2", 1, true)
    assert(pos3 and pos2 and pos3 < pos2)

    local cleared = request(app.handler, "POST", "/clear")
    assert(cleared.status == 303)
    assert(cleared.headers["Location"] == "/")

    local after = request(app.handler, "GET", "/api/requests")
    assert(after.body == "[]\n")
end

local function test_too_large_and_404()
    local app = load_app({})

    local big = string.rep("x", 65 * 1024)
    local res = request(app.handler, "POST", "/hook", {}, { big, "more" })
    assert(res.status == 413)

    local api_after = request(app.handler, "GET", "/api/requests")
    assert(api_after.body == "[]\n")

    local miss = request(app.handler, "GET", "/unknown")
    assert(miss.status == 404)
end

test_cli_flags()
test_capture_and_inspect()
test_ring_buffer_and_clear()
test_too_large_and_404()

print("All hookbin tests passed (4/4)")
