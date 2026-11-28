-- =============================================================================
-- Unit & Integration Tests for Pixel live
-- =============================================================================

local http = require("http")
local bit = require("bit")
local net = require("net")
local json = require("json")
local board_mod = require("./board")
local ws = require("./ws")
local logger_mod = require("./logger")
local server_mod = require("./server")

-- =============================================================================
-- Board Tests
-- =============================================================================

local function test_board_creation_and_validation()
    local board = assert(board_mod.new(4, 4))
    assert(board.width == 4)
    assert(board.height == 4)
    assert(board:get(0, 0) == 0)
    assert(board:get(3, 3) == 0)

    local bad, err = board_mod.new(0, 4)
    assert(bad == nil)
    assert(type(err) == "string")

    local bad_frac, err_frac = board_mod.new(4, 2.5)
    assert(bad_frac == nil)
    assert(type(err_frac) == "string")
end

local function test_board_set_get_and_bounds()
    local board = assert(board_mod.new(4, 4))
    assert(board:set(1, 2, 7))
    assert(board:get(1, 2) == 7)

    local ok, err = board:set(-1, 0, 1)
    assert(ok == nil)
    assert(type(err) == "string")

    local out, out_err = board:get(4, 0)
    assert(out == nil)
    assert(type(out_err) == "string")

    local bad_color, color_err = board:set(0, 0, 16)
    assert(bad_color == nil)
    assert(type(color_err) == "string")
end

local function test_board_clear_and_to_hex()
    local board = assert(board_mod.new(2, 2))
    assert(board:set(0, 0, 1))
    assert(board:set(1, 0, 10))
    assert(board:set(1, 1, 15))
    assert(board:to_hex() == "1a0f")

    board:clear()
    assert(board:to_hex() == "0000")
end

-- =============================================================================
-- WebSocket Codec Tests
-- =============================================================================

local function test_ws_accept_key_rfc_vector()
    local accept = assert(ws.compute_accept_key("dGhlIHNhbXBsZSBub25jZQ=="))
    assert(accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

    local bad, err = ws.compute_accept_key("")
    assert(bad == nil)
    assert(type(err) == "string")
end

local function test_ws_decode_masked_rfc_example()
    -- Official RFC 6455 Section 5.7 masked "Hello" frame
    local raw = string.char(
        0x81, 0x85,
        0x37, 0xfa, 0x21, 0x3d,
        0x7f, 0x9f, 0x4d, 0x51, 0x58
    )

    -- Partial TCP chunk must return nil, nil (wait for more bytes)
    local partial, partial_err = ws.decode_frame(raw:sub(1, 5))
    assert(partial == nil)
    assert(partial_err == nil)

    local frame, consumed = ws.decode_frame(raw)
    assert(frame ~= nil)
    assert(frame.fin == true)
    assert(frame.masked == true)
    assert(frame.opcode == ws.OP_TEXT)
    assert(frame.payload == "Hello")
    assert(consumed == #raw)
end

local function test_ws_encode_and_coalesced_frames()
    local first = ws.encode_frame("ping", ws.OP_PING)
    local medium_text = string.rep("a", 500)
    local second = ws.encode_frame(medium_text, ws.OP_TEXT)
    local stream = first .. second

    local frame1, used1 = ws.decode_frame(stream)
    assert(frame1.opcode == ws.OP_PING)
    assert(frame1.payload == "ping")
    assert(frame1.masked == false)

    local frame2, used2 = ws.decode_frame(stream:sub(used1 + 1))
    assert(frame2.opcode == ws.OP_TEXT)
    assert(frame2.payload == medium_text)
    assert(used1 + used2 == #stream)
end

-- =============================================================================
-- Logger Tests
-- =============================================================================

local function test_logger_level()
    local quiet_lines = {}
    local quiet = logger_mod.new({
        verbose = false,
        writer = function(line)
            quiet_lines[#quiet_lines + 1] = line
        end,
    })
    quiet:info("hello")
    quiet:debug("hidden")
    quiet:warn("careful")
    assert(#quiet_lines == 2)
    assert(quiet_lines[1]:find("%[INFO %] hello", 1))
    assert(quiet_lines[2]:find("%[WARN %] careful", 1))

    local verbose_lines = {}
    local verbose = logger_mod.new({
        verbose = true,
        writer = function(line)
            verbose_lines[#verbose_lines + 1] = line
        end,
    })
    verbose:debug("trace")
    assert(#verbose_lines == 1)
    assert(verbose_lines[1]:find("%[DEBUG%] trace", 1))
end

-- =============================================================================
-- CLI Option Tests
-- =============================================================================
local function test_parse_options()
    local defaults = assert(server_mod.parse_options({}, nil))
    assert(defaults.host == "127.0.0.1")
    assert(defaults.port == 8200)
    assert(defaults.verbose == false)

    local custom = assert(server_mod.parse_options(
        { "--public", "--port", "9001", "-v" },
        nil
    ))
    assert(custom.host == "0.0.0.0")
    assert(custom.port == 9001)
    assert(custom.verbose == true)

    local bad_port, port_err = server_mod.parse_options({ "--port", "99999" })
    assert(bad_port == nil)
    assert(type(port_err) == "string")

    local bad_flag, flag_err = server_mod.parse_options({ "--nope" })
    assert(bad_flag == nil)
    assert(type(flag_err) == "string")
end

-- =============================================================================
-- Live HTTP Server Tests
-- =============================================================================

local function http_get(port, pathname, on_done)
    local req = http.request({
        host = "127.0.0.1",
        port = port,
        path = pathname,
        method = "GET",
    }, function(res)
        local chunks = {}
        res:on("data", function(chunk)
            chunks[#chunks + 1] = chunk
        end)
        res:on("end", function()
            on_done(res.statusCode, table.concat(chunks))
        end)
    end)
    req:done()
end

local function encode_masked_client_frame(payload)
    local mask = { 0x12, 0x34, 0x56, 0x78 }
    local len = #payload
    local header = string.char(0x81, bit.bor(0x80, len))
    local masked = {}
    for i = 1, len do
        local m = mask[((i - 1) % 4) + 1]
        masked[i] = string.char(bit.bxor(payload:byte(i), m))
    end
    return header .. string.char(mask[1], mask[2], mask[3], mask[4])
        .. table.concat(masked)
end

local function connect_ws_client(port, on_message)
    local sock
    local upgraded = false
    local buffer = ""

    local function drain()
        while #buffer > 0 do
            local frame, used = ws.decode_frame(buffer)
            if not frame then
                return
            end
            buffer = buffer:sub(used + 1)
            if frame.opcode == ws.OP_TEXT then
                on_message(json.parse(frame.payload))
            end
        end
    end

    sock = net.createConnection(port, "127.0.0.1", function()
        sock:write(table.concat({
            "GET /ws HTTP/1.1",
            "Host: 127.0.0.1:" .. tostring(port),
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
            "Sec-WebSocket-Version: 13",
            "",
            "",
        }, "\r\n"))
    end)

    sock:on("data", function(chunk)
        buffer = buffer .. chunk
        if not upgraded then
            local header_end = buffer:find("\r\n\r\n", 1, true)
            if not header_end then
                return
            end
            local header = buffer:sub(1, header_end)
            assert(header:find("101 Switching Protocols", 1, true))
            assert(header:find("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", 1, true))
            buffer = buffer:sub(header_end + 4)
            upgraded = true
        end
        drain()
    end)

    return {
        send = function(payload)
            sock:write(encode_masked_client_frame(json.stringify(payload)))
        end,
        close = function()
            sock:destroy()
        end,
    }
end

local function verify_ws_broadcast(port, srv, on_complete)
    local c1, c2
    local saw_paint = false

    local function verify_final_metrics()
        http_get(port, "/api/health", function(status, body)
            assert(status == 200)
            local health = json.parse(body)
            assert(health.paint_events == 1)
            assert(health.clear_events == 1)
            assert(health.connections_total == 2)
            c1.close()
            c2.close()
            srv:close()
            on_complete()
        end)
    end

    local function on_c2_message(msg)
        if msg.type == "init" then
            assert(msg.online == 2)
            c1.send({ type = "paint", x = 3, y = 4, color = 9 })
        elseif msg.type == "paint" then
            assert(msg.x == 3 and msg.y == 4 and msg.color == 9)
            saw_paint = true
            c1.send({ type = "clear" })
        elseif msg.type == "clear" then
            assert(saw_paint)
            verify_final_metrics()
        end
    end

    c1 = connect_ws_client(port, function(msg)
        if msg.type == "init" then
            assert(msg.width == 8)
            assert(#msg.pixels == 64)
            c2 = connect_ws_client(port, on_c2_message)
        end
    end)
end

local function run_http_tests(on_complete)
    local silent_log = logger_mod.new({
        verbose = false,
        writer = function() end,
    })
    local srv = server_mod.create_server({
        width = 8,
        height = 8,
        logger = silent_log,
    })

    local function check_bad_ws(port)
        http_get(port, "/ws", function(status)
            assert(status == 400)
            verify_ws_broadcast(port, srv, on_complete)
        end)
    end

    local function check_static_js(port)
        http_get(port, "/app.js", function(status, js_body)
            assert(status == 200)
            assert(js_body:find("new WebSocket", 1, true))
            check_bad_ws(port)
        end)
    end

    local function check_static_html(port)
        http_get(port, "/", function(status, html)
            assert(status == 200)
            assert(html:find("PIXEL LIVE", 1, true))
            check_static_js(port)
        end)
    end

    local function check_not_found(port)
        http_get(port, "/missing", function(status)
            assert(status == 404)
            check_static_html(port)
        end)
    end

    srv:listen(0, "127.0.0.1", function()
        local port = srv:address().port
        http_get(port, "/api/health", function(status, body)
            assert(status == 200)
            local data = json.parse(body)
            assert(data.ok == true)
            assert(data.width == 8)
            assert(data.clients_online == 0)
            check_not_found(port)
        end)
    end)
end

-- =============================================================================
-- Runner
-- =============================================================================

local function run_all()
    test_board_creation_and_validation()
    test_board_set_get_and_bounds()
    test_board_clear_and_to_hex()
    test_ws_accept_key_rfc_vector()
    test_ws_decode_masked_rfc_example()
    test_ws_encode_and_coalesced_frames()
    test_logger_level()
    test_parse_options()
    run_http_tests(function()
        print("All pixel_live tests passed.")
    end)
end

run_all()
