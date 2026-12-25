#!/usr/bin/env luajit
--------------------------------------------------------------------------------
-- tests/test_windows_luvit_symbols.lua
-- On Windows, ffi.C in luvit.exe has no C runtime functions (_mkdir, remove):
-- they must come from ffi.load("msvcrt") or Lua's own library. This runs the
-- Windows branches on any system with an ffi module that has the same limit.
--------------------------------------------------------------------------------

local real_ffi = require("ffi")

-- Kernel functions that the apps call through ffi.C; Windows always finds them.
local KERNEL_SYMBOLS = { Sleep = true, GetLastError = true }

local created_directories = {}

local function return_zero()
    return 0
end

local strict_c = setmetatable({}, {
    __index = function(_, name)
        if KERNEL_SYMBOLS[name] then
            return return_zero
        end
        error("cannot resolve symbol '" .. name .. "'", 2)
    end,
})

-- Stands in for ws2_32, kernel32 and msvcrt: every function returns 0.
local function load_fake_library(library_name)
    return setmetatable({}, {
        __index = function(_, name)
            if library_name == "msvcrt" and name == "_mkdir" then
                return function(path)
                    created_directories[#created_directories + 1] = path
                    return 0
                end
            end
            if name == "inet_ntoa" then
                return function()
                    return "127.0.0.1"
                end
            end
            return return_zero
        end,
    })
end

local function install_windows_ffi()
    package.loaded.ffi = setmetatable({
        os = "Windows",
        C = strict_c,
        load = load_fake_library,
    }, { __index = real_ffi })

    -- The apps now build cmd.exe commands; a POSIX shell would take "2>nul" as
    -- a file name. Report every external program as missing instead.
    rawset(os, "execute", function()
        return 1
    end)
end

-- Accepts the arguments of dictionary_web/http.lua's serve() and reports a
-- started server without opening a port.
local function fake_serve(port, _, ready)
    ready(port)
    return true
end

local function check_yt_creates_download_folder()
    local yt = dofile("yt-web.lua")
    local status = yt.main({ "--dir", "fake_downloads" }, fake_serve)
    assert(status == 0, "yt exit status " .. tostring(status))
    assert(created_directories[1] == "fake_downloads", "folder not created")
end

local function check_landrop_creates_shared_folder()
    local landrop = require("landrop_web")
    landrop.main({ "--dir", "fake_shared" }, fake_serve)
    assert(created_directories[1] == "fake_shared", "folder not created")
end

local function check_landrop_deletes_files()
    local landrop = require("landrop_web")
    local path = os.tmpname()
    local folder, name = path:match("^(.*)[/\\]([^/\\]+)$")
    local storage = landrop.Storage.new(folder)
    assert(storage:delete_file(name), "delete_file failed")
    assert(not io.open(path, "rb"), "the file still exists")
end

local CHECKS = {
    yt_folder = check_yt_creates_download_folder,
    landrop_folder = check_landrop_creates_shared_folder,
    landrop_delete = check_landrop_deletes_files,
}

if CHECKS[arg[1]] then
    install_windows_ffi()
    CHECKS[arg[1]]()
    os.exit(0)
end

-- The apps declare the same C types, so each check needs its own process.
local failures = 0
for _, name in ipairs({ "yt_folder", "landrop_folder", "landrop_delete" }) do
    local command = string.format('"%s" "%s" %s', arg[-1], arg[0], name)
    local status = os.execute(command)
    if status == 0 or status == true then
        print("ok - " .. name)
    else
        print("FAILED - " .. name)
        failures = failures + 1
    end
end
print(string.format("%d failed", failures))
os.exit(failures == 0 and 0 or 1)
