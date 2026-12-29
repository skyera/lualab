-- =============================================================================
-- feeds - Configuration File
--
-- Reads and writes the JSON settings. Uses uv for files because, unlike io,
-- it accepts UTF-8 paths on Windows.
-- =============================================================================

local json = require("json")
local uv = require("uv")

local PRIVATE_FILE = 384 -- 0600
local PRIVATE_FOLDER = 448 -- 0700

local M = {}

--- Create `folder` and its parents. Returns true, or nil, err.
function M.create_folder(folder)
    local stat = uv.fs_stat(folder)
    if stat then
        if stat.type == "directory" then
            return true
        end
        return nil, "create folder " .. folder .. ": a file is in the way"
    end
    local parent = folder:match("^(.+)/[^/]+$")
    if parent and not parent:match("^%a:$") then
        local created, err = M.create_folder(parent)
        if not created then
            return nil, err
        end
    end
    local created, err = uv.fs_mkdir(folder, PRIVATE_FOLDER)
    if not created and not uv.fs_stat(folder) then
        return nil, "create folder " .. folder .. ": " .. tostring(err)
    end
    return true
end

local function read_file(path)
    local file, err = uv.fs_open(path, "r", 0)
    if not file then
        return nil, err
    end
    local stat, content
    stat, err = uv.fs_fstat(file)
    if stat then
        content, err = uv.fs_read(file, stat.size, 0)
    end
    uv.fs_close(file)
    return content, err
end

--- Return the settings in `path`, or {} and false when there is no such
--- file. Returns nil, err when it cannot be read.
function M.read(path)
    if not uv.fs_stat(path) then
        return {}, false
    end
    local content, err = read_file(path)
    if not content then
        return nil, "read " .. path .. ": " .. tostring(err)
    end
    local config = json.parse(content)
    if type(config) ~= "table" then
        return nil, "read " .. path .. ": not a JSON object; "
            .. "repair it or move it away"
    end
    return config, true
end

local function write_file(path, content)
    local file, err = uv.fs_open(path, "w", PRIVATE_FILE)
    if not file then
        return nil, err
    end
    local written
    written, err = uv.fs_write(file, content, 0)
    if written then
        written, err = uv.fs_fsync(file)
    end
    uv.fs_close(file)
    return written, err
end

--- Replace the file at `path` and check it. Returns true, or nil, err.
function M.write(path, config)
    local created, folder_err = M.create_folder(path:match("^(.*)/"))
    if not created then
        return nil, folder_err
    end
    local content = json.stringify(config, { indent = true })
    local temporary_path = path .. ".tmp"
    local saved, err = write_file(temporary_path, content)
    if saved then
        saved, err = uv.fs_rename(temporary_path, path)
    end
    if saved and read_file(path) ~= content then
        saved, err = nil, "the saved file differs"
    end
    if not saved then
        uv.fs_unlink(temporary_path)
        return nil, "write " .. path .. ": " .. tostring(err)
    end
    return true
end

return M
