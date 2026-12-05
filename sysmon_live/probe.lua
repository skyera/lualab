-- =============================================================================
-- Sysmon Live - System Metrics Probe
--
-- Reads CPU, memory, network, load, and uptime counters (Linux /proc text
-- files, or Windows kernel32 through LuaJIT FFI) and turns two consecutive
-- readings into one snapshot with CPU percent and network byte rates.
--
-- Plain LuaJIT module with no Luvit dependency, so the parsers and sampler
-- are unit-tested with `luajit sysmon_live/test_probe.lua`.
-- =============================================================================

local ffi = require("ffi")

local M = {}

-- =============================================================================
-- Constants
-- =============================================================================

local KIB = 1024
local PERCENT = 100

-- /proc/stat "cpu" fields, 1-based: user nice system idle iowait irq
-- softirq steal guest guest_nice. Guest time is already counted in user.
local CPU_IDLE_FIELD = 4
local CPU_IOWAIT_FIELD = 5
local CPU_COUNTED_FIELDS = 8

-- /proc/net/dev columns after "iface:": rx bytes is 1st, tx bytes is 9th.
local NET_RX_COLUMN = 1
local NET_TX_COLUMN = 9

local HIGH_WORD = 2 ^ 32
-- FILETIME and GetTickCount64 units.
local FILETIME_TICKS_PER_SECOND = 1e7
local MILLISECONDS_PER_SECOND = 1000

local LINUX_FILES = {
    stat = "/proc/stat",
    meminfo = "/proc/meminfo",
    net_dev = "/proc/net/dev",
    loadavg = "/proc/loadavg",
    uptime = "/proc/uptime",
    hostname = "/proc/sys/kernel/hostname",
}

-- =============================================================================
-- Text Helpers
-- =============================================================================

local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function split_numbers(text)
    local numbers = {}
    for token in text:gmatch("%S+") do
        numbers[#numbers + 1] = tonumber(token)
    end
    return numbers
end

--- Read a whole file. Returns its text, or nil, "open <path>: <reason>".
local function read_text_file(file_path)
    local file, err = io.open(file_path, "rb")
    if not file then
        return nil, "open " .. tostring(err)
    end
    local text = file:read("*a")
    file:close()
    if not text then
        return nil, "read " .. file_path .. ": empty read"
    end
    return text
end

-- =============================================================================
-- Linux /proc Parsers
-- =============================================================================

--- Parse the aggregate "cpu" line of /proc/stat.
--- Returns { busy, total } in clock ticks, or nil, err.
function M.parse_cpu_times(text)
    local fields_text = text:match("^cpu%s+([^\r\n]+)")
        or text:match("[\r\n]cpu%s+([^\r\n]+)")
    if not fields_text then
        return nil, "parse /proc/stat: no aggregate cpu line"
    end
    local fields = split_numbers(fields_text)
    local total = 0
    for i = 1, math.min(#fields, CPU_COUNTED_FIELDS) do
        total = total + fields[i]
    end
    local idle = (fields[CPU_IDLE_FIELD] or 0)
        + (fields[CPU_IOWAIT_FIELD] or 0)
    return { busy = total - idle, total = total }
end

--- Count the per-core "cpuN" lines of /proc/stat.
function M.count_cpus(text)
    local count = 0
    for _ in text:gmatch("cpu%d+%s") do
        count = count + 1
    end
    return count
end

local function meminfo_kib(text, key)
    return tonumber(text:match(key .. ":%s*(%d+)"))
end

--- Parse /proc/meminfo. Returns { used, total, swap_used, swap_total } in
--- bytes, where used is total minus MemAvailable; the swap fields are nil
--- when the kernel reports no SwapTotal/SwapFree. Returns nil, err when
--- MemTotal or MemAvailable is missing.
function M.parse_meminfo(text)
    local total_kib = meminfo_kib(text, "MemTotal")
    local available_kib = meminfo_kib(text, "MemAvailable")
    if not total_kib or not available_kib then
        return nil, "parse /proc/meminfo: missing MemTotal or MemAvailable"
    end
    local mem = {
        used = (total_kib - available_kib) * KIB,
        total = total_kib * KIB,
    }
    local swap_total_kib = meminfo_kib(text, "SwapTotal")
    local swap_free_kib = meminfo_kib(text, "SwapFree")
    if swap_total_kib and swap_free_kib then
        mem.swap_total = swap_total_kib * KIB
        mem.swap_used = (swap_total_kib - swap_free_kib) * KIB
    end
    return mem
end

--- Sum received and transmitted bytes of every interface except loopback.
--- Returns { rx, tx }, or nil, err when no interface line is found.
function M.parse_net_dev(text)
    local rx, tx, interfaces = 0, 0, 0
    for line in text:gmatch("[^\r\n]+") do
        local name, counters = line:match("^%s*([^%s:]+):%s*(.*)$")
        if name and name ~= "lo" then
            local columns = split_numbers(counters)
            rx = rx + (columns[NET_RX_COLUMN] or 0)
            tx = tx + (columns[NET_TX_COLUMN] or 0)
            interfaces = interfaces + 1
        end
    end
    if interfaces == 0 then
        return nil, "parse /proc/net/dev: no network interfaces"
    end
    return { rx = rx, tx = tx }
end

--- Parse /proc/loadavg. Returns { 1min, 5min, 15min } or nil.
function M.parse_loadavg(text)
    local one, five, fifteen = text:match("^(%S+)%s+(%S+)%s+(%S+)")
    local load = { tonumber(one), tonumber(five), tonumber(fifteen) }
    if #load ~= 3 then
        return nil
    end
    return load
end

--- Parse /proc/uptime. Returns seconds since boot or nil.
function M.parse_uptime(text)
    return tonumber(text:match("^(%S+)"))
end

-- =============================================================================
-- Rate Math
-- =============================================================================

--- Percent of CPU time spent busy between two parse_cpu_times readings.
--- Returns nil when there is no previous reading or no time passed.
function M.cpu_percent(previous, current)
    if not previous then
        return nil
    end
    local total_delta = current.total - previous.total
    if total_delta <= 0 then
        return nil
    end
    return (current.busy - previous.busy) / total_delta * PERCENT
end

--- Bytes per second between two counter values `seconds` apart.
--- Returns nil when there is no previous value, no time passed, or the
--- counter went backwards (interface reset or wrap).
function M.byte_rate(previous, current, seconds)
    if not previous or seconds <= 0 or current < previous then
        return nil
    end
    return (current - previous) / seconds
end

--- Combine the two 32-bit halves of a Win32 FILETIME into one number.
function M.filetime_to_number(filetime)
    return tonumber(filetime.dwHighDateTime) * HIGH_WORD
        + tonumber(filetime.dwLowDateTime)
end

-- =============================================================================
-- Disk Selection
-- =============================================================================

--- Keep mounts whose fstype is in `local_fs`, one per device, sorted by
--- mount point. `mounts` uses the ffi_duf get_mounts() entry shape.
--- Returns an array of { mount, used, total } in bytes.
function M.select_disks(mounts, local_fs)
    local sorted = {}
    for _, mount in ipairs(mounts) do
        if local_fs[mount.fstype] and mount.total > 0 then
            sorted[#sorted + 1] = mount
        end
    end
    table.sort(sorted, function(a, b)
        return a.mountpoint < b.mountpoint
    end)
    local disks, seen_devices = {}, {}
    for _, mount in ipairs(sorted) do
        if not seen_devices[mount.device] then
            seen_devices[mount.device] = true
            disks[#disks + 1] = {
                mount = mount.mountpoint,
                used = mount.used,
                total = mount.total,
            }
        end
    end
    return disks
end

-- =============================================================================
-- Linux Reader
-- =============================================================================

local function read_required(read_file, key, parse)
    local text, err = read_file(LINUX_FILES[key])
    if not text then
        return nil, err
    end
    return parse(text)
end

local function read_optional(read_file, key, parse)
    local text = read_file(LINUX_FILES[key])
    if not text then
        return nil
    end
    return (parse(text))
end

--- Build a counter reader over /proc. `read_file(path)` returns the text or
--- nil, err (defaults to reading the real file). The reader returns raw
--- counters, or nil, err when /proc/stat or /proc/meminfo is unusable.
--- Network, load, uptime, and hostname are optional and may be nil.
function M.linux_reader(read_file)
    read_file = read_file or read_text_file
    return function()
        local stat_text, stat_err = read_file(LINUX_FILES.stat)
        if not stat_text then
            return nil, stat_err
        end
        local cpu, cpu_err = M.parse_cpu_times(stat_text)
        if not cpu then
            return nil, cpu_err
        end
        local mem, mem_err = read_required(read_file, "meminfo",
            M.parse_meminfo)
        if not mem then
            return nil, mem_err
        end
        local hostname = read_optional(read_file, "hostname", trim)
        return {
            cpu = cpu,
            cores = M.count_cpus(stat_text),
            mem = mem,
            net = read_optional(read_file, "net_dev", M.parse_net_dev),
            load = read_optional(read_file, "loadavg", M.parse_loadavg),
            uptime = read_optional(read_file, "uptime", M.parse_uptime),
            hostname = hostname,
        }
    end
end

-- =============================================================================
-- Windows Reader
-- =============================================================================

local windows_api_defined = false

--- Declare the kernel32 functions the Windows reader uses. Safe to call
--- more than once. Struct names carry a sysmon_ prefix so they cannot clash
--- with typedefs that other repo modules (ffi_duf_windows) declare.
function M.define_windows_api()
    if windows_api_defined then
        return true
    end
    ffi.cdef([[
        typedef struct {
            uint32_t dwLowDateTime;
            uint32_t dwHighDateTime;
        } sysmon_filetime;
        typedef struct {
            uint32_t dwLength;
            uint32_t dwMemoryLoad;
            uint64_t ullTotalPhys;
            uint64_t ullAvailPhys;
            uint64_t ullTotalPageFile;
            uint64_t ullAvailPageFile;
            uint64_t ullTotalVirtual;
            uint64_t ullAvailVirtual;
            uint64_t ullAvailExtendedVirtual;
        } sysmon_memory_status;
        int GetSystemTimes(sysmon_filetime *idle, sysmon_filetime *kernel,
                           sysmon_filetime *user);
        int GlobalMemoryStatusEx(sysmon_memory_status *status);
        uint64_t GetTickCount64(void);
    ]])
    windows_api_defined = true
    return true
end

local function read_windows_cpu(kernel32)
    local times = ffi.new("sysmon_filetime[3]")
    if kernel32.GetSystemTimes(times, times + 1, times + 2) == 0 then
        return nil, "GetSystemTimes failed"
    end
    -- Kernel time includes idle time.
    local idle = M.filetime_to_number(times[0])
    local total = M.filetime_to_number(times[1])
        + M.filetime_to_number(times[2])
    return {
        busy = (total - idle) / FILETIME_TICKS_PER_SECOND,
        total = total / FILETIME_TICKS_PER_SECOND,
    }
end

local function read_windows_memory(kernel32)
    local status = ffi.new("sysmon_memory_status")
    status.dwLength = ffi.sizeof(status)
    if kernel32.GlobalMemoryStatusEx(status) == 0 then
        return nil, "GlobalMemoryStatusEx failed"
    end
    local total = tonumber(status.ullTotalPhys)
    return { used = total - tonumber(status.ullAvailPhys), total = total }
end

--- Build a counter reader over kernel32. Network and load average are not
--- collected on Windows; the server reports them as unavailable.
function M.windows_reader()
    M.define_windows_api()
    local kernel32 = ffi.load("kernel32")
    return function()
        local cpu, cpu_err = read_windows_cpu(kernel32)
        if not cpu then
            return nil, cpu_err
        end
        local mem, mem_err = read_windows_memory(kernel32)
        if not mem then
            return nil, mem_err
        end
        local uptime_ms = tonumber(kernel32.GetTickCount64())
        return {
            cpu = cpu,
            cores = tonumber(os.getenv("NUMBER_OF_PROCESSORS")) or 1,
            mem = mem,
            uptime = uptime_ms / MILLISECONDS_PER_SECOND,
            hostname = os.getenv("COMPUTERNAME"),
        }
    end
end

local PLATFORM_READERS = {
    Linux = M.linux_reader,
    Windows = M.windows_reader,
}

--- Return the counter reader for `os_name` (an ffi.os value), or nil, err
--- when the platform is not supported.
function M.platform_reader(os_name)
    local build_reader = PLATFORM_READERS[os_name]
    if not build_reader then
        return nil, "unsupported OS: " .. tostring(os_name)
            .. " (sysmon_live supports Linux and Windows)"
    end
    return build_reader()
end

-- =============================================================================
-- Sampler
-- =============================================================================

local Sampler = {}
Sampler.__index = Sampler

--- Create a sampler. `options.read_counters()` returns raw counters or
--- nil, err; `options.list_mounts()` returns ffi_duf mount entries (may
--- raise); `options.clock()` returns monotonic seconds; `options.local_fs`
--- is the set of fstype names to show (defaults to all).
function M.new_sampler(options)
    assert(type(options) == "table", "new_sampler: options table required")
    for _, name in ipairs({ "read_counters", "list_mounts", "clock" }) do
        if type(options[name]) ~= "function" then
            error("new_sampler: options." .. name .. " must be a function", 2)
        end
    end
    local sampler = {
        read_counters = options.read_counters,
        list_mounts = options.list_mounts,
        clock = options.clock,
        local_fs = options.local_fs,
        previous = nil,
    }
    return setmetatable(sampler, Sampler)
end

function Sampler:read_disks()
    local ok, mounts = pcall(self.list_mounts)
    if not ok then
        return nil, "list disks: " .. tostring(mounts)
    end
    local local_fs = self.local_fs
    if not local_fs then
        local_fs = setmetatable({}, { __index = function()
            return true
        end })
    end
    return M.select_disks(mounts, local_fs)
end

local function build_net_rates(previous, net, seconds)
    if not net then
        return nil
    end
    local previous_net = previous and previous.net or {}
    return {
        rx_rate = M.byte_rate(previous_net.rx, net.rx, seconds),
        tx_rate = M.byte_rate(previous_net.tx, net.tx, seconds),
    }
end

--- Take one reading. Returns a snapshot table, or nil, err when a required
--- counter or the disk listing failed. CPU percent and network rates are nil
--- on the first successful sample.
function Sampler:sample()
    local now = self.clock()
    local counters, err = self.read_counters()
    if not counters then
        return nil, err
    end
    local disks, disk_err = self:read_disks()
    if not disks then
        return nil, disk_err
    end
    local previous = self.previous
    local seconds = previous and (now - previous.time) or 0
    self.previous = { time = now, cpu = counters.cpu, net = counters.net }
    return {
        time = os.time(),
        host = counters.hostname or "unknown",
        uptime = counters.uptime,
        cores = counters.cores,
        cpu = M.cpu_percent(previous and previous.cpu, counters.cpu),
        load = counters.load,
        mem = counters.mem,
        net = build_net_rates(previous, counters.net, seconds),
        disks = disks,
    }
end

return M
