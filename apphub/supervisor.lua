--------------------------------------------------------------------------------
-- supervisor.lua
-- Starts and stops programs that listen on a port, and keeps what they print.
--
-- States of a program:
--   stopped    nothing listens on its port
--   starting   started here, but its port is not open yet
--   running    started here, and its port has been open
--   stopping   asked to stop, but still there
--   failed     started here, and ended without being asked to
--   elsewhere  something that was not started here listens on its port
--------------------------------------------------------------------------------

local uv = require("uv")

local LOCALHOST = "127.0.0.1"
-- Windows takes seconds to report a closed port, so do not wait for that.
local PROBE_TIMEOUT_MS = 300
local STOP_TIMEOUT_MS = 3000
local MAX_LINES = 200
local MAX_LINE_BYTES = 500

local Supervisor = {}
Supervisor.__index = Supervisor

-- =============================================================================
-- Ports
-- =============================================================================

--- Calls `callback` with whether something listens on `port`.
local function probe_port(port, callback)
    local socket, timer = uv.new_tcp(), uv.new_timer()
    local is_done = false
    local function finish(is_open)
        if is_done then
            return
        end
        is_done = true
        timer:close()
        socket:close()
        callback(is_open)
    end
    timer:start(PROBE_TIMEOUT_MS, 0, function()
        finish(false)
    end)
    socket:connect(LOCALHOST, port, function(err)
        finish(not err)
    end)
end

-- =============================================================================
-- Program output
-- =============================================================================

--- Removes terminal colors and control characters.
local function clean_line(line)
    line = line:gsub("\27%[[%d;?]*%a", ""):gsub("[%z\1-\8\11-\31\127]", "")
    return line:sub(1, MAX_LINE_BYTES)
end

local function add_line(program, line)
    line = clean_line(line)
    if line:match("%S") then
        table.insert(program.lines, line)
    end
    if #program.lines > MAX_LINES then
        table.remove(program.lines, 1)
    end
end

--- Adds the lines that arrive in `pipe` to the output of `program`.
local function read_output(program, pipe)
    local rest = ""
    pipe:read_start(function(err, chunk)
        if err or not chunk then
            add_line(program, rest)
            pipe:close()
            return
        end
        rest = rest .. chunk
        for line in rest:gmatch("([^\r\n]*)[\r\n]+") do
            add_line(program, line)
        end
        rest = rest:match("[^\r\n]*$"):sub(1, MAX_LINE_BYTES)
    end)
end

-- =============================================================================
-- Starting and stopping
-- =============================================================================

local function do_nothing()
end

--- Creates a supervisor. `options` has the `command` that runs every program,
--- the `folder` to run it in and, if needed, functions that are called with
--- the ID of a program: `on_start` after it was started here and `on_end`
--- after it has ended. If on_start returns nil and an error, that is added to
--- the program's output.
function Supervisor.new(options)
    return setmetatable({
        command = options.command,
        folder = options.folder,
        on_start = options.on_start or do_nothing,
        on_end = options.on_end or do_nothing,
        programs = {},
    }, Supervisor)
end

--- Adds a program with a unique `id`, a `port` and the command's `arguments`.
function Supervisor:add(id, port, arguments)
    self.programs[id] = {
        port = port,
        arguments = arguments,
        state = "stopped",
        lines = {},
    }
end

local function describe_exit(code, signal)
    if signal ~= 0 then
        return "ended by signal " .. signal
    end
    return "ended with status " .. code
end

local function handle_exit(program, code, signal)
    program.handle:close()
    program.handle, program.pid = nil, nil
    if program.state == "stopping" then
        program.state = "stopped"
    else
        program.state = "failed"
        program.failure = describe_exit(code, signal)
    end
end

--- Runs a program. Returns true, or nil and an error.
function Supervisor:spawn(id)
    local program = self.programs[id]
    local output, errors = uv.new_pipe(false), uv.new_pipe(false)
    local handle, pid = uv.spawn(self.command, {
        args = program.arguments,
        cwd = self.folder,
        stdio = { nil, output, errors },
        hide = true,
    }, function(code, signal)
        handle_exit(program, code, signal)
        self.on_end(id)
    end)
    if not handle then
        output:close()
        errors:close()
        return nil, string.format("run %s: %s", self.command, tostring(pid))
    end
    program.handle, program.pid = handle, pid
    read_output(program, output)
    read_output(program, errors)
    local _, err = self.on_start(id)
    if err then
        add_line(program, "App Hub: " .. err)
    end
    return true
end

--- Starts a program and calls `callback` with true, or nil and an error.
function Supervisor:start(id, callback)
    local program = self.programs[id]
    if program.handle or program.state == "starting" then
        callback(nil, "it is already " .. program.state)
        return
    end
    -- Set before the probe, so that a second click cannot start it twice.
    program.state, program.lines = "starting", {}
    probe_port(program.port, function(is_open)
        if self.is_closing then
            program.state = "stopped"
            callback(nil, "the hub is stopping")
            return
        end
        if is_open then
            program.state = "elsewhere"
            callback(nil, string.format(
                "port %d is already in use", program.port
            ))
            return
        end
        local ok, err = self:spawn(id)
        if not ok then
            program.state, program.failure = "failed", err
        end
        callback(ok, err)
    end)
end

--- Asks a program to stop, and ends it if it does not. Returns true, or nil
--- and an error if it was not started here.
function Supervisor:stop(id)
    local program = self.programs[id]
    local handle = program.handle
    if not handle then
        return nil, "it was not started here"
    end
    if program.state == "stopping" then
        return true
    end
    program.state = "stopping"
    handle:kill("sigterm")
    local timer = uv.new_timer()
    timer:start(STOP_TIMEOUT_MS, 0, function()
        timer:close()
        if program.handle == handle then
            handle:kill("sigkill")
        end
    end)
    return true
end

--- Stops everything that was started here, then calls `callback`.
function Supervisor:close(callback)
    self.is_closing = true
    for id, program in pairs(self.programs) do
        if program.handle then
            self:stop(id)
        end
    end
    local timer = uv.new_timer()
    timer:start(0, 50, function()
        for _, program in pairs(self.programs) do
            if program.handle then
                return
            end
        end
        timer:close()
        callback()
    end)
end

-- =============================================================================
-- States
-- =============================================================================

--- Updates the state of `program` after its port has been probed.
local function apply_probe(program, is_open)
    if program.handle then
        if program.state == "starting" and is_open then
            program.state = "running"
        end
    elseif program.state == "starting" then
        return -- start() is still probing the port itself
    elseif is_open then
        program.state = "elsewhere"
    elseif program.state == "elsewhere" then
        program.state = "stopped"
    end
end

--- Updates the states of all programs, then calls `callback`.
function Supervisor:refresh(callback)
    local pending = 1
    local function finish_one()
        pending = pending - 1
        if pending == 0 then
            callback()
        end
    end
    for _, program in pairs(self.programs) do
        -- The port of a running program was open; do not disturb it again.
        if program.state ~= "running" then
            pending = pending + 1
            probe_port(program.port, function(is_open)
                apply_probe(program, is_open)
                finish_one()
            end)
        end
    end
    finish_one()
end

--- Returns the state, the PID (nil if not started here), the output lines and
--- the failure (nil unless failed) of a program, or nil if `id` is unknown.
function Supervisor:get(id)
    local program = self.programs[id]
    if not program then
        return nil
    end
    return {
        state = program.state,
        pid = program.pid,
        lines = program.lines,
        failure = program.state == "failed" and program.failure or nil,
    }
end

return Supervisor
