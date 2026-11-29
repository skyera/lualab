-- =============================================================================
-- SSH Term - Saved Server List
--
-- Validates server entries (name, user, host, port), builds the ssh argument
-- vector for one entry, and loads/saves the list as JSON with a read-back
-- check after every write. Passwords are never stored: ssh asks for them in
-- the terminal itself.
-- =============================================================================

local fs = require("fs")
local json = require("json")

local DEFAULT_SSH_PORT = 22
local MIN_PORT = 1
local MAX_PORT = 65535
local MAX_NAME_LEN = 40
local MAX_USER_LEN = 32
local MAX_HOST_LEN = 253

-- Host and user must start with an alphanumeric character so that a value
-- such as "-oProxyCommand=..." can never be parsed by ssh as an option.
local HOST_PATTERN = "^[%w][%w%.%-_:]*$"
local USER_PATTERN = "^[%w_][%w%.%-_]*$"

local M = {}

-- =============================================================================
-- Validation
-- =============================================================================

local function trim(text)
    return (tostring(text or ""):match("^%s*(.-)%s*$"))
end

local function validate_name(raw_name, host)
    local name = trim(raw_name)
    if name == "" then
        name = host
    end
    if #name > MAX_NAME_LEN then
        return nil, "name is longer than " .. MAX_NAME_LEN .. " characters"
    end
    if name:find("%c") then
        return nil, "name contains control characters"
    end
    return name
end

local function validate_host(raw_host)
    local host = trim(raw_host)
    if host == "" then
        return nil, "host is required"
    end
    if #host > MAX_HOST_LEN or not host:match(HOST_PATTERN) then
        return nil, "invalid host: " .. host
    end
    return host
end

local function validate_user(raw_user)
    local user = trim(raw_user)
    if user == "" then
        return ""
    end
    if #user > MAX_USER_LEN or not user:match(USER_PATTERN) then
        return nil, "invalid user: " .. user
    end
    return user
end

local function validate_port(raw_port)
    if raw_port == nil or raw_port == "" then
        return DEFAULT_SSH_PORT
    end
    local port = tonumber(raw_port)
    local valid = port
        and port == math.floor(port)
        and port >= MIN_PORT
        and port <= MAX_PORT
    if not valid then
        return nil, "invalid port: " .. tostring(raw_port)
    end
    return port
end

--- Validate a server entry from user input.
--- Returns a clean `{ name, user, host, port }` table (without `id`), or
--- nil, err naming the first invalid field.
function M.validate(input)
    if type(input) ~= "table" then
        return nil, "server entry must be an object"
    end
    local host, host_err = validate_host(input.host)
    if not host then
        return nil, host_err
    end
    local user, user_err = validate_user(input.user)
    if not user then
        return nil, user_err
    end
    local port, port_err = validate_port(input.port)
    if not port then
        return nil, port_err
    end
    local name, name_err = validate_name(input.name, host)
    if not name then
        return nil, name_err
    end
    return { name = name, user = user, host = host, port = port }
end

--- Build the ssh argv (without the program name) for a validated `server`.
--- `--` ends option parsing so the destination is never read as a flag.
function M.build_ssh_args(server)
    local destination = server.host
    if server.user ~= "" then
        destination = server.user .. "@" .. server.host
    end
    return { "-p", tostring(server.port), "--", destination }
end

-- =============================================================================
-- Persistence
-- =============================================================================

local function is_missing_file_error(err)
    return tostring(err):find("ENOENT", 1, true) ~= nil
end

local function validate_loaded_list(list, file_path)
    if type(list) ~= "table" then
        return nil, "parse " .. file_path .. ": expected a JSON array"
    end
    for index, entry in ipairs(list) do
        local _, err = M.validate(entry)
        if not err and type(entry.id) ~= "string" then
            err = "missing id"
        end
        if err then
            return nil, string.format(
                "parse %s: entry %d: %s",
                file_path,
                index,
                err
            )
        end
    end
    return list
end

--- Load the server list from `file_path`.
--- Returns list, created_flag: `created_flag` is true when the file does not
--- exist yet (first run, empty list). Returns nil, err when the file is
--- unreadable or corrupt; the file is left untouched in that case.
function M.load(file_path)
    local raw, read_err = fs.readFileSync(file_path)
    if not raw then
        if is_missing_file_error(read_err) then
            return {}, true
        end
        return nil, "read " .. file_path .. ": " .. tostring(read_err)
    end
    local ok, parsed = pcall(json.parse, raw)
    if not ok or parsed == nil then
        return nil, "parse " .. file_path .. ": invalid JSON"
    end
    local list, err = validate_loaded_list(parsed, file_path)
    if not list then
        return nil, err
    end
    return list, false
end

--- Write `list` to `file_path` atomically (temp file + rename) and read it
--- back to confirm the contents. Returns true, or nil, err.
function M.save(file_path, list)
    local body = json.stringify(list)
    local temp_path = file_path .. ".tmp"
    local ok, write_err = fs.writeFileSync(temp_path, body)
    if not ok then
        return nil, "write " .. temp_path .. ": " .. tostring(write_err)
    end
    local renamed, rename_err = fs.renameSync(temp_path, file_path)
    if not renamed then
        return nil, "rename " .. temp_path .. ": " .. tostring(rename_err)
    end
    local written = fs.readFileSync(file_path)
    if written ~= body then
        return nil, "verify " .. file_path .. ": contents differ after write"
    end
    return true
end

--- Return the next unused id (`"s1"`, `"s2"`, ...) for `list`.
function M.next_id(list)
    local highest = 0
    for _, entry in ipairs(list) do
        local number = tonumber(tostring(entry.id):match("^s(%d+)$"))
        if number and number > highest then
            highest = number
        end
    end
    return "s" .. tostring(highest + 1)
end

return M
