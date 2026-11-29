-- =============================================================================
-- SSH Term - Pseudo-Terminal Sessions (Linux, LuaJIT FFI + libuv)
--
-- Opens a PTY pair with openpty(3), starts a command on the slave side as a
-- new session leader with that PTY as its controlling terminal
-- (`setsid --ctty`), and exposes the master side as a libuv pipe so output
-- streams into the event loop. ssh needs a controlling terminal to prompt
-- for passwords and host-key confirmations, which plain pipes cannot give.
-- =============================================================================

local ffi = require("ffi")
local uv = require("uv")

local TIOCSWINSZ_LINUX = 0x5414
local MIN_DIMENSION = 1
local MAX_DIMENSION = 1000
local DEFAULT_COLS = 80
local DEFAULT_ROWS = 24
-- After the child exits, wait this long for the last buffered output before
-- reporting the exit (a background grandchild may keep the PTY open).
local EXIT_DRAIN_MS = 200
local TERM_VALUE = "xterm-256color"

ffi.cdef([[
struct ssh_term_winsize {
    unsigned short ws_row;
    unsigned short ws_col;
    unsigned short ws_xpixel;
    unsigned short ws_ypixel;
};
int openpty(int *amaster, int *aslave, char *name, const void *termp,
            const struct ssh_term_winsize *winp);
int ioctl(int fd, unsigned long request, ...);
int close(int fd);
char *strerror(int errnum);
]])

local M = {}

-- =============================================================================
-- Native Helpers
-- =============================================================================

local function last_error_text()
    return ffi.string(ffi.C.strerror(ffi.errno()))
end

--- Resolve openpty: glibc >= 2.34 has it in libc, older systems in libutil.
local function find_openpty()
    local ok, fn = pcall(function()
        return ffi.C.openpty
    end)
    if ok then
        return fn
    end
    local loaded, libutil = pcall(ffi.load, "util")
    if loaded then
        return libutil.openpty
    end
    return nil, "openpty not found in libc or libutil"
end

local function clamp_dimension(value, fallback)
    local number = tonumber(value)
    if not number then
        return fallback
    end
    number = math.floor(number)
    return math.max(MIN_DIMENSION, math.min(MAX_DIMENSION, number))
end

-- A one-element array decays to a pointer, which is what ioctl's varargs
-- need (a struct value would be passed by value).
local function make_winsize(cols, rows)
    local size = ffi.new("struct ssh_term_winsize[1]")
    size[0].ws_col = clamp_dimension(cols, DEFAULT_COLS)
    size[0].ws_row = clamp_dimension(rows, DEFAULT_ROWS)
    return size
end

local function open_pty_pair(cols, rows)
    local openpty, err = find_openpty()
    if not openpty then
        return nil, nil, err
    end
    local master = ffi.new("int[1]")
    local slave = ffi.new("int[1]")
    local size = make_winsize(cols, rows)
    if openpty(master, slave, nil, nil, size) ~= 0 then
        return nil, nil, "openpty: " .. last_error_text()
    end
    return master[0], slave[0]
end

--- Return the full path of executable `name` found in `path_env`
--- (defaults to $PATH), or nil when it is not found.
function M.find_in_path(name, path_env)
    local search = path_env or os.getenv("PATH") or ""
    for dir in search:gmatch("[^:]+") do
        local candidate = dir .. "/" .. name
        if uv.fs_access(candidate, "X") then
            return candidate
        end
    end
    return nil
end

--- Check that this platform can run PTY sessions.
--- Returns true, or nil, err with a recovery hint.
function M.check_support()
    if ffi.os ~= "Linux" then
        return nil, "ssh_term needs Linux (setsid --ctty, TIOCSWINSZ); "
            .. "this is " .. ffi.os
    end
    local _, err = find_openpty()
    if err then
        return nil, err
    end
    for _, tool in ipairs({ "setsid", "ssh" }) do
        if not M.find_in_path(tool) then
            return nil, tool .. " not found in PATH; install it "
                .. "(setsid: util-linux, ssh: openssh-client)"
        end
    end
    return true
end

-- =============================================================================
-- Session
-- =============================================================================

local Session = {}
Session.__index = Session

--- Send `data` (keyboard input) to the program in the terminal.
function Session:write(data)
    if self.closed or data == "" then
        return
    end
    self.pipe:write(data)
end

--- Set the terminal size to `cols` x `rows`; the kernel sends SIGWINCH.
--- Returns true, or nil, err.
function Session:resize(cols, rows)
    if self.closed then
        return nil, "session closed"
    end
    local size = make_winsize(cols, rows)
    if ffi.C.ioctl(self.master_fd, TIOCSWINSZ_LINUX, size) ~= 0 then
        return nil, "ioctl TIOCSWINSZ: " .. last_error_text()
    end
    return true
end

--- Hang up the terminal (SIGHUP), as closing a terminal window would.
function Session:kill()
    if self.exited or not self.process then
        return
    end
    self.process:kill("sighup")
end

function Session:finish()
    if self.closed then
        return
    end
    self.closed = true
    if self.drain_timer then
        self.drain_timer:close()
    end
    self.pipe:read_stop()
    self.pipe:close()
    self.process:close()
    self.callbacks.on_exit(self.exit_code, self.exit_signal)
end

function Session:on_child_exit(code, signal)
    self.exited = true
    self.exit_code = code
    self.exit_signal = signal
    if self.output_ended then
        self:finish()
        return
    end
    self.drain_timer = uv.new_timer()
    self.drain_timer:start(EXIT_DRAIN_MS, 0, function()
        self:finish()
    end)
end

-- Reading the master returns EIO once every slave fd is closed; that is the
-- PTY's end-of-file, not a failure.
function Session:on_read(err, data)
    if data then
        self.callbacks.on_output(data)
        return
    end
    if err and not tostring(err):find("EIO", 1, true) then
        self.callbacks.on_output("\r\n[pty read error: " .. err .. "]\r\n")
    end
    self.output_ended = true
    self.pipe:read_stop()
    if self.exited then
        self:finish()
    end
end

local function start_child(session, command, args, slave_fd)
    local argv = { "--ctty", "env", "TERM=" .. TERM_VALUE, command }
    for _, value in ipairs(args) do
        argv[#argv + 1] = value
    end
    local handle, pid_or_err = uv.spawn("setsid", {
        args = argv,
        stdio = { slave_fd, slave_fd, slave_fd },
    }, function(code, signal)
        session:on_child_exit(code, signal)
    end)
    if not handle then
        return nil, "spawn setsid " .. command .. ": " .. tostring(pid_or_err)
    end
    session.process = handle
    session.pid = pid_or_err
    return true
end

--- Start `command` with `args` in a new PTY of `size` (`{ cols, rows }`).
--- `callbacks.on_output(data)` receives raw terminal bytes and
--- `callbacks.on_exit(code, signal)` fires once after the child exits and
--- its output has drained. Returns a Session, or nil, err.
function M.spawn(command, args, size, callbacks)
    local master_fd, slave_fd, err = open_pty_pair(size.cols, size.rows)
    if not master_fd then
        return nil, err
    end
    local pipe = uv.new_pipe(false)
    local opened, open_err = pipe:open(master_fd)
    if not opened then
        ffi.C.close(master_fd)
        ffi.C.close(slave_fd)
        return nil, "open pty master: " .. tostring(open_err)
    end
    local session = setmetatable({
        pipe = pipe,
        master_fd = master_fd,
        callbacks = callbacks,
    }, Session)
    local started, spawn_err = start_child(session, command, args, slave_fd)
    -- The child holds its own copy; the parent must drop the slave so that
    -- the master reads EOF (EIO) when the child exits.
    ffi.C.close(slave_fd)
    if not started then
        pipe:close()
        return nil, spawn_err
    end
    pipe:read_start(function(read_err, data)
        session:on_read(read_err, data)
    end)
    return session
end

return M
