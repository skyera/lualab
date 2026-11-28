-- =============================================================================
-- Pixel Live - Structured Boundary Logger
--
-- Emits timestamped INFO/WARN/ERROR diagnostics to stderr (flushed) and
-- opt-in DEBUG traces when verbose mode (-v / --verbose) is enabled.
-- =============================================================================

local M = {}
local Logger = {}
Logger.__index = Logger

--- Write one formatted log line with UTC timestamp and level
function Logger:emit(level, message)
    local timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local line = string.format("%s [%-5s] %s\n", timestamp, level, message)
    if type(self.writer) == "function" then
        self.writer(line)
        return
    end
    self.writer:write(line)
    if self.writer.flush then
        self.writer:flush()
    end
end

--- Create a new logger. options accept verbose (bool) and writer
--- (file handle or function; defaults to io.stderr)
function M.new(options)
    local opts = options or {}
    local instance = {
        verbose = opts.verbose == true,
        writer = opts.writer or io.stderr,
    }
    return setmetatable(instance, Logger)
end

--- Emit an INFO-level diagnostic line.
function Logger:info(message)
    self:emit("INFO", message)
end

--- Emit a WARN-level diagnostic line.
function Logger:warn(message)
    self:emit("WARN", message)
end

--- Emit an ERROR-level diagnostic line.
function Logger:error(message)
    self:emit("ERROR", message)
end

--- Emit a DEBUG-level diagnostic line only when verbose mode is active.
function Logger:debug(message)
    if not self.verbose then
        return
    end
    self:emit("DEBUG", message)
end

return M
