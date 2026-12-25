local function create_mock_fs()
    local state = {
        dirs = {},
        files = {},
        fail_write = false,
        fail_unlink = false,
    }

    local mock = {}

    function mock.existsSync(path)
        return state.dirs[path] == true or state.files[path] ~= nil
    end

    function mock.mkdirSync(path)
        state.dirs[path] = true
        return true
    end

    function mock.readdirSync(path)
        local names = {}
        local prefix = path .. "/"
        for full_path in pairs(state.files) do
            if full_path:sub(1, #prefix) == prefix then
                table.insert(names, full_path:sub(#prefix + 1))
            end
        end
        return names
    end

    function mock.readFileSync(path)
        return state.files[path]
    end

    function mock.writeFileSync(path, data)
        if state.fail_write then
            return nil, "disk full"
        end
        state.files[path] = data
        return true
    end

    function mock.renameSync(src, dst)
        if not state.files[src] then
            return nil, "missing temp file"
        end
        state.files[dst] = state.files[src]
        state.files[src] = nil
        return true
    end

    function mock.unlinkSync(path)
        if state.fail_unlink then
            return nil, "permission denied"
        end
        if not state.files[path] then
            return nil, "not found"
        end
        state.files[path] = nil
        return true
    end

    return mock, state
end

local function load_app(cli_args, pre_files)
    local mock_fs, fs_state = create_mock_fs()
    if pre_files then
        fs_state.dirs["notes"] = true
        for name, content in pairs(pre_files) do
            fs_state.files["notes/" .. name] = content
        end
    end

    local captured = {}
    package.loaded["fs"] = nil
    package.loaded["http"] = nil
    package.preload["fs"] = function()
        return mock_fs
    end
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

    local prev_args = rawget(_G, "args")
    local prev_print = print
    rawset(_G, "args", cli_args or {})
    rawset(_G, "print", function() end)

    local chunk, err = loadfile("dropnote/dropnote.lua")
    assert(chunk, err)
    chunk()

    rawset(_G, "args", prev_args)
    rawset(_G, "print", prev_print)
    package.loaded["fs"] = nil
    package.loaded["http"] = nil
    package.preload["fs"] = nil
    package.preload["http"] = nil

    return captured, fs_state
end

local function request(handler, method, url, chunks)
    local listeners = {}
    local res = { status = nil, headers = nil, body = nil }

    function res:writeHead(status, headers)
        self.status = status
        self.headers = headers or {}
    end

    function res:finish(body)
        self.body = body or ""
    end

    local req = { method = method, url = url }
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
    assert(default_app.port == 8104)

    local public_app = load_app({ "--public", "--port", "9001" })
    assert(public_app.host == "0.0.0.0")
    assert(public_app.port == 9001)
end

local function test_home_and_404()
    local app = load_app({})
    local home = request(app.handler, "GET", "/")
    assert(home.status == 200)
    assert(home.body:find("action=\"/drop\"", 1, true))
    assert(home.body:find("href=\"/list\"", 1, true))

    local miss = request(app.handler, "GET", "/nope")
    assert(miss.status == 404)
end

local function test_create_view_raw_list()
    local app, fs_state = load_app({})

    local res = request(app.handler, "POST", "/drop",
        { "text=hello+%3Cworld%3E+%22hi%22" })
    assert(res.status == 303)
    assert(res.headers["Location"] == "/n/1")
    assert(fs_state.files["notes/1.txt"] == "hello <world> \"hi\"")

    local view = request(app.handler, "GET", "/n/1")
    assert(view.status == 200)
    assert(view.body:find("hello &lt;world&gt; &quot;hi&quot;", 1, true))
    assert(view.body:find("href=\"/n/1/raw\"", 1, true))
    assert(view.body:find("action=\"/n/1/delete\"", 1, true))

    local raw = request(app.handler, "GET", "/n/1/raw")
    assert(raw.status == 200)
    assert(raw.body == "hello <world> \"hi\"")

    local list = request(app.handler, "GET", "/list?check=1")
    assert(list.status == 200)
    assert(list.body:find("1 note(s)", 1, true))
    assert(list.body:find("&lt;world&gt;", 1, true))
end

local function test_empty_and_too_large()
    local app = load_app({})

    local empty = request(app.handler, "POST", "/drop", { "text=+++%0A" })
    assert(empty.status == 400)

    local big = string.rep("a", 65 * 1024)
    local too_big = request(app.handler, "POST", "/drop", { big, "extra" })
    assert(too_big.status == 413)
end

local function test_load_newest_first_and_delete()
    local app, fs_state = load_app({}, {
        ["1.txt"] = "first note",
        ["2.txt"] = string.rep("b", 80),
    })

    local list = request(app.handler, "GET", "/list")
    local pos2 = list.body:find("#2", 1, true)
    local pos1 = list.body:find("#1", 1, true)
    assert(pos2 and pos1 and pos2 < pos1)
    assert(list.body:find("...", 1, true))

    local created = request(app.handler, "POST", "/drop", { "third note" })
    assert(created.headers["Location"] == "/n/3")

    local del = request(app.handler, "POST", "/n/1/delete")
    assert(del.status == 303)
    assert(del.headers["Location"] == "/list")
    assert(fs_state.files["notes/1.txt"] == nil)

    local gone = request(app.handler, "GET", "/n/1")
    assert(gone.status == 404)

    local del_miss = request(app.handler, "POST", "/n/1/delete")
    assert(del_miss.status == 404)
end

local function test_disk_failures()
    local app, fs_state = load_app({}, { ["1.txt"] = "keep me" })

    fs_state.fail_write = true
    local fail_create = request(app.handler, "POST", "/drop", { "boom" })
    assert(fail_create.status == 500)
    assert(fs_state.files["notes/2.txt"] == nil)

    fs_state.fail_unlink = true
    local fail_del = request(app.handler, "POST", "/n/1/delete")
    assert(fail_del.status == 500)
    assert(fs_state.files["notes/1.txt"] == "keep me")
end

test_cli_flags()
test_home_and_404()
test_create_view_raw_list()
test_empty_and_too_large()
test_load_newest_first_and_delete()
test_disk_failures()

print("All dropnote tests passed (6/6)")
