-- =============================================================================
-- feeds - Shared Modules for Plain LuaJIT
--
-- Finds and checks the SQLite library with the code that Leaf Wiki uses, and
-- the Windows proxy with that of the dictionary. This code is written for
-- plain LuaJIT, so server.lua loads this file with loadfile, after adding the
-- folders of the modules below to package.path.
-- =============================================================================

local ffi = require("ffi")
local DB = require("db")
local Fs = require("fs")
local loader = require("sqlite")
local windows_args = require("windows_args")

local LIBRARY_VARIABLE = "FEEDS_SQLITE3"

local M = {
    DB = DB,
    getenv = windows_args.getenv,
    is_windows = ffi.os == "Windows",
    resolve_path = Fs.resolve,
}

--- Load the code that reads the proxy settings. Works only on Windows and
--- raises an error when WinHTTP is missing.
function M.load_proxy_resolver()
    return require("windows_proxy")
end

--- Return the command line arguments as UTF-8. Luvit's own copy has "?" in
--- place of characters outside the Windows code page.
function M.recover_arguments(arguments, script_name)
    _G.arg = { [0] = script_name, unpack(arguments) }
    windows_args.normalize()
    return { unpack(_G.arg) }
end

--- Describe every library that could be used, without loading any.
function M.describe_candidates(root)
    local lines = {}
    for index, candidate in ipairs(loader.discover(root, root)) do
        local problem = candidate.reason and " - " .. candidate.reason or ""
        lines[index] = string.format(
            "%d. %s [%s]%s",
            index,
            candidate.path,
            candidate.source,
            problem
        )
    end
    return lines
end

--- Load a library for DB to use. `options` may have sqlite_dll and
--- sqlite_select. Returns its version, path and pin (the path to save, nil
--- where the system loader finds it). Raises an error when none works.
function M.load_library(root, options, config, report, warn)
    local loader_options = {
        script_dir = root,
        sqlite_env = LIBRARY_VARIABLE,
        sqlite_dll = options.sqlite_dll,
        sqlite_select = options.sqlite_select,
    }
    local info = loader.load(root, loader_options, config, report, warn)
    local override = options.sqlite_dll or M.getenv(LIBRARY_VARIABLE)
    info.is_override = override ~= nil and override ~= ""
    return info
end

return M
