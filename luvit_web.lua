--------------------------------------------------------------------------------
-- luvit_web.lua
-- Runs the LuaJIT web apps on Luvit's event-driven HTTP server. The apps, their
-- options, and their default ports are the same as with `luajit <app>.lua`.
--
-- Run: luvit luvit_web.lua <app> [app options]
--      luaweb <app> [app options]     after `luajit deploy.lua --app luaweb`
--------------------------------------------------------------------------------

local path = require("path")
local uv = require("uv")
local luvit_serve = require("./luvit_serve")

-- luacheck: push ignore 113 143 (luvit globals)
local ROOT = path.resolve(module.dir or process.cwd())
local ARGUMENTS = { unpack(args, 2) } -- args[1] is this script
-- luacheck: pop

-- Luvit gives each file its own `require`; the apps need plain Lua's, which
-- searches package.path.
local lua_require = _G.require

--------------------------------------------------------------------------------
-- App Launchers
--------------------------------------------------------------------------------

-- Apps that export main(args, serve).
local function module_app(module_name)
    return function(app_arguments)
        return lua_require(module_name).main(app_arguments, luvit_serve.serve)
    end
end

local function close_inherited_descriptors()
    local ffi = lua_require("ffi")
    for _, descriptor in ipairs(luvit_serve.get_open_descriptors()) do
        ffi.C.close(descriptor)
    end
end

-- The dictionary and wiki scripts call serve() from the module "http" on their
-- own package.path, so replace it there and run the script as usual.
local function script_app(script)
    return function()
        package.path = ROOT .. "/dictionary_web/?.lua;" .. package.path
        local ffi_http = lua_require("http")
        ffi_http.close_inherited = close_inherited_descriptors

        function ffi_http.serve(port, handler, ready, host, workers, options)
            local limits = options and options.body_limits
            return luvit_serve.serve(port, handler, ready, host, workers, {
                dual_stack = options and options.dual_stack,
                response_headers = ffi_http.SECURITY_HEADERS,
                body_limit = function(request_path)
                    return ffi_http.body_limit(request_path, limits)
                end,
            })
        end

        return assert(loadfile(ROOT .. "/" .. script))()
    end
end

local function parse_port(text)
    local port = tonumber(text)
    if not port or port < 0 or port > 65535 or port % 1 ~= 0 then
        error("invalid --port (0-65535): " .. tostring(text), 0)
    end
    return port
end

-- lan_dashboard's other modes (--scan-only, --json, --test) start no server.
local function run_lan_dashboard(app_arguments)
    -- Scan workers are separate luajit processes that need the same modules.
    uv.os_setenv("LUA_PATH", package.path .. ";;")

    local port = 8106
    local host
    local index = 1
    while index <= #app_arguments do
        local flag = app_arguments[index]
        if flag == "--port" or flag == "-p" then
            port = parse_port(app_arguments[index + 1])
        elseif flag == "--host" and app_arguments[index + 1] then
            host = app_arguments[index + 1]
        elseif flag == "--help" or flag == "-h" then
            print("Usage: luaweb lan [--port 8106] [--host 0.0.0.0]")
            return
        else
            error(
                "unsupported option: " .. flag
                    .. " (use luajit lan_dashboard.lua for other modes)",
                0
            )
        end
        index = index + 2
    end

    return lua_require("lan_dashboard").run_web_server(
        port, { host = host, serve = luvit_serve.serve }
    )
end

local APPS = {
    {
        name = "codefind",
        script = "codefind_web.lua",
        port = 8101,
        description = "Code search",
        run = module_app("codefind_web"),
    },
    {
        name = "dictionary",
        script = "dictionary_web/app.lua",
        port = 8103,
        description = "Wordbook and dictionary",
        run = script_app("dictionary_web/app.lua"),
    },
    {
        name = "lan",
        script = "lan_dashboard.lua",
        port = 8106,
        description = "LAN device dashboard",
        run = run_lan_dashboard,
    },
    {
        name = "landrop",
        script = "landrop_web.lua",
        port = 8107,
        description = "LAN file drop and clipboard",
        run = module_app("landrop_web"),
    },
    {
        name = "pix",
        script = "pix-web.lua",
        port = 8109,
        description = "Media gallery",
        run = module_app("pix-web"),
    },
    {
        name = "wiki",
        script = "wiki_web.lua",
        port = 8115,
        description = "Leaf Wiki notebook",
        run = script_app("wiki_web.lua"),
    },
    {
        name = "yt",
        script = "yt-web.lua",
        port = 8116,
        description = "YouTube player",
        run = module_app("yt-web"),
    },
}

--------------------------------------------------------------------------------
-- Command Line
--------------------------------------------------------------------------------

local function print_usage(output)
    output:write("Usage: luaweb <app> [app options]\n"
        .. "   or: luvit luvit_web.lua <app> [app options]\n\nApps:\n")
    for _, app in ipairs(APPS) do
        output:write(
            string.format(
                "  %-12s %d  %-28s luajit %s\n",
                app.name, app.port, app.description, app.script
            )
        )
    end
    output:write("\nEach app takes the same options as its LuaJIT script; "
        .. "try <app> --help.\n")
end

local function find_app(name)
    for _, app in ipairs(APPS) do
        if app.name == name then
            return app
        end
    end
end

-- Gives the app the `arg` table it would see under luajit. arg[-1] is the
-- interpreter that lan_dashboard starts its scan workers with.
local function set_script_arguments(app, app_arguments)
    local script_arguments = {
        [-1] = os.getenv("LUAJIT") or "luajit",
        [0] = ROOT .. "/" .. app.script,
    }
    for index, value in ipairs(app_arguments) do
        script_arguments[index] = value
    end
    _G.arg = script_arguments -- luacheck: ignore 122 (read by the apps)
    package.path = ROOT .. "/?.lua;" .. package.path
end

local function main()
    local name = ARGUMENTS[1]
    if not name or name == "--help" or name == "-h" then
        print_usage(name and io.stdout or io.stderr)
        return name and 0 or 2
    end

    local app = find_app(name)
    if not app then
        io.stderr:write("Error: unknown app: " .. name .. "\n\n")
        print_usage(io.stderr)
        return 2
    end

    local app_arguments = { unpack(ARGUMENTS, 2) }
    set_script_arguments(app, app_arguments)
    local result = app.run(app_arguments)
    -- The apps report a failed start as false or as a nonzero exit status.
    if result == false then
        return 1
    end
    return type(result) == "number" and result or 0
end

coroutine.wrap(function()
    local ok, result = xpcall(main, function(message)
        return type(message) == "string" and message
            or debug.traceback(tostring(message))
    end)
    if not ok then
        io.stderr:write("Error: " .. result .. "\n")
    end
    io.stdout:flush()
    os.exit(ok and result or 1)
end)()
