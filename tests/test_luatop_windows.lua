#!/usr/bin/env luajit
--- Tests the Windows process reader of luatop on Linux.
--
-- Loads luatop as if it ran on Windows, with stand-ins for the system
-- functions. This checks the logic, but not the real Windows functions.
-- Run from the repository root: luajit tests/test_luatop_windows.lua

local real_ffi = require("ffi")

if real_ffi.os == "Windows" then
    print("skipped: on Windows, tests/test_luatop.lua uses the real functions")
    os.exit(0)
end

-- =============================================================================
-- Simulated Windows
-- =============================================================================

local FILETIME_UNITS_PER_SEC = 1e7
local HANDLE_OFFSET = 1000 -- between a PID and the handle of its process
local START_TIME = 1e17
local USER_NAME = "test_user"

-- `processes` lists { pid, exe, threads, created, cpu_time, memory_kb, session,
-- command, is_protected, read_bytes, written_bytes }. `disks` holds
-- { read, written } or { error_code } by disk number.
local system = {
    processes = {}, disks = {}, time = START_TIME, open_handles = 0,
}
local DISK_HANDLE_OFFSET = 5000
local PAGE_BYTES = 4096
-- Classes of NtQuerySystemInformation
local PAGE_FILE_CLASS = 18
local CORE_TIMES_CLASS = 8

local function set_filetime(filetime, value)
    filetime.dwLowDateTime = value % 2 ^ 32
    filetime.dwHighDateTime = math.floor(value / 2 ^ 32)
end

local function find_process(pid)
    for _, process in ipairs(system.processes) do
        if process.pid == pid then
            return process
        end
    end
    error("no process " .. tostring(pid))
end

local function find_opened_process(handle)
    local number = tonumber(real_ffi.cast("intptr_t", handle))
    return find_process(number - HANDLE_OFFSET)
end

local function open_handle(number)
    system.open_handles = system.open_handles + 1
    return real_ffi.cast("void *", number)
end

local next_index

local function read_next_entry(_, entry)
    local process = system.processes[next_index]
    next_index = next_index + 1
    if not process then
        return 0
    end
    entry.th32ProcessID = process.pid
    entry.th32ParentProcessID = 4
    entry.cntThreads = process.threads or 1
    real_ffi.copy(entry.szExeFile, process.exe)
    return 1
end

local kernel32 = {
    Process32First = read_next_entry,
    Process32Next = read_next_entry,
}

function kernel32.GetSystemInfo(info)
    info.dwNumberOfProcessors = 4
    info.dwPageSize = PAGE_BYTES
end

--- All cores together, as the sum of system.cores.
function kernel32.GetSystemTimes(idle, kernel, user)
    for index, filetime in ipairs({ idle, kernel, user }) do
        local sum = 0
        for _, core in ipairs(system.cores) do
            sum = sum + core[index]
        end
        set_filetime(filetime, sum)
    end
    return 1
end

--- Half of 1000 KB of memory is in use, and all that programs may reserve.
function kernel32.GlobalMemoryStatusEx(status)
    status.ullTotalPhys = 1000 * 1024
    status.ullAvailPhys = 500 * 1024
    status.ullTotalPageFile = 3000 * 1024
    status.ullAvailPageFile = 0
    return 1
end

--- Windows caches 300 KB, or fails with system.last_error.
function kernel32.K32GetPerformanceInfo(info)
    if system.is_cache_unknown then
        return 0
    end
    info.SystemCache = 300 * 1024 / PAGE_BYTES
    info.PageSize = PAGE_BYTES
    return 1
end

function kernel32.CreateToolhelp32Snapshot()
    next_index = 1
    return open_handle(1)
end

function kernel32.CloseHandle()
    system.open_handles = system.open_handles - 1
    return 1
end

function kernel32.GetSystemTimeAsFileTime(filetime)
    set_filetime(filetime, system.time)
end

function kernel32.OpenProcess(_, _, pid)
    if find_process(pid).is_protected then
        return nil
    end
    return open_handle(pid + HANDLE_OFFSET)
end

function kernel32.ProcessIdToSessionId(pid, session)
    session[0] = find_process(pid).session or 0
    return 1
end

function kernel32.CreateFileA(path)
    local index = tonumber(path:match("^\\\\%.\\PhysicalDrive(%d+)$"))
    if not system.disks[index] then
        return real_ffi.cast("void *", -1)
    end
    return open_handle(index + DISK_HANDLE_OFFSET)
end

function kernel32.DeviceIoControl(handle, _, _, _, buffer)
    local number = tonumber(real_ffi.cast("intptr_t", handle))
    local disk = system.disks[number - DISK_HANDLE_OFFSET]
    if disk.error_code then
        system.last_error = disk.error_code
        return 0
    end
    local counters = real_ffi.cast("DISK_PERFORMANCE *", buffer)
    counters.BytesRead, counters.BytesWritten = unpack(disk)
    return 1
end

function kernel32.GetLastError()
    return system.last_error
end

function kernel32.GetLogicalDriveStringsA()
    return 0
end

function kernel32.GetDiskFreeSpaceExA()
    return 0
end

function kernel32.WideCharToMultiByte(_, _, source, length, target, size)
    if target ~= nil and size > 0 then
        for index = 0, length - 1 do
            target[index] = source[index]
        end
    end
    return length
end

local ntdll = {}

--- Writes system.page_files, a list of { total_kb, used_kb }.
local function query_page_files(buffer, length)
    if system.page_files_status then
        return system.page_files_status
    end
    local record_size = real_ffi.sizeof("SYSTEM_PAGEFILE_INFORMATION")
    for index, file in ipairs(system.page_files) do
        local record = real_ffi.cast("SYSTEM_PAGEFILE_INFORMATION *",
            buffer + (index - 1) * record_size)
        local is_last = index == #system.page_files
        record.NextEntryOffset = is_last and 0 or record_size
        record.TotalSize = file[1] * 1024 / PAGE_BYTES
        record.TotalInUse = file[2] * 1024 / PAGE_BYTES
    end
    length[0] = #system.page_files * record_size
    return 0
end

--- Writes system.cores, a list of { idle, kernel, user } times.
local function query_core_times(buffer, length)
    if system.cores_status then
        return system.cores_status
    end
    local records = real_ffi.cast(
        "SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION *", buffer
    )
    for index, core in ipairs(system.cores) do
        local record = records[index - 1]
        record.IdleTime, record.KernelTime, record.UserTime = unpack(core)
    end
    length[0] = #system.cores * real_ffi.sizeof(records[0])
    return 0
end

function ntdll.NtQuerySystemInformation(class, buffer, _, length)
    if class == CORE_TIMES_CLASS then
        return query_core_times(buffer, length)
    end
    if class == PAGE_FILE_CLASS then
        return query_page_files(buffer, length)
    end
    local record_size = real_ffi.sizeof("SYSTEM_PROCESS_INFORMATION")
    for index, process in ipairs(system.processes) do
        local record = real_ffi.cast("SYSTEM_PROCESS_INFORMATION *",
            buffer + (index - 1) * record_size)
        local is_last = index == #system.processes
        record.NextEntryOffset = is_last and 0 or record_size
        record.UniqueProcessId = process.pid
        set_filetime(record.CreateTime, process.created)
        set_filetime(record.KernelTime, process.cpu_time / 2)
        set_filetime(record.UserTime, process.cpu_time / 2)
        record.WorkingSetSize = (process.memory_kb or 0) * 1024
        record.ReadTransferCount = process.read_bytes or 0
        record.WriteTransferCount = process.written_bytes or 0
    end
    return 0
end

function ntdll.NtQueryInformationProcess(handle, _, buffer)
    local command = find_opened_process(handle).command
    if not command then
        return -1
    end
    local text = real_ffi.cast("UNICODE_STRING *", buffer)
    text.Buffer = real_ffi.cast("uint16_t *",
        buffer + real_ffi.sizeof("UNICODE_STRING"))
    text.Length = #command * 2
    for index = 1, #command do
        text.Buffer[index - 1] = command:byte(index)
    end
    return 0
end

local LIBRARIES = {
    kernel32 = kernel32, ntdll = ntdll, iphlpapi = {},
}

--- Loads luatop with the simulated system functions.
local function load_luatop()
    local windows_ffi = {
        os = "Windows",
        load = function(name)
            return LIBRARIES[name] or error("no library " .. name)
        end,
    }
    local real_getenv, real_clock = os.getenv, os.clock
    package.loaded.ffi = setmetatable(windows_ffi, { __index = real_ffi })
    -- luatop looks up the user name. It also keeps os.clock, which measures
    -- the time of day on Windows.
    -- luacheck: push ignore 122
    os.clock = function()
        return system.clock or 0
    end
    os.getenv = function(name)
        return name == "USERNAME" and USER_NAME or real_getenv(name)
    end
    package.path = "./?.lua;" .. package.path
    local module = require("luatop")
    os.clock = real_clock
    -- luacheck: pop
    return module
end

-- =============================================================================
-- Tests
-- =============================================================================

local luatop = load_luatop()
local TOTAL_MEMORY_KB = 1000

local function add_process(fields)
    fields.exe = fields.exe or "app.exe"
    fields.created = fields.created or START_TIME
    fields.cpu_time = fields.cpu_time or 0
    table.insert(system.processes, fields)
    return fields
end

--- Returns the processes by PID as luatop reads them at `clock`.
local function read_processes(clock)
    local by_pid = {}
    for _, process in ipairs(
        luatop.read_process_table(TOTAL_MEMORY_KB, clock)
    ) do
        by_pid[process.pid] = process
    end
    assert(system.open_handles == 0, "all handles must be closed")
    return by_pid
end

local function assert_equal(actual, expected, what)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", what,
            tostring(expected), tostring(actual)), 2)
    end
end

local function test_process_details()
    add_process({
        pid = 100, threads = 3, memory_kb = 250, session = 1,
        command = "app.exe --port 80", cpu_time = 2 * FILETIME_UNITS_PER_SEC,
    })
    system.time = START_TIME + 60 * FILETIME_UNITS_PER_SEC
    local process = read_processes(1)[100]
    assert_equal(process.cmdline, "app.exe --port 80", "command")
    assert_equal(process.arguments, "--port 80", "arguments")
    assert_equal(process.res_kb, 250, "memory")
    assert_equal(process.mem_pct, 25, "memory percentage")
    assert_equal(process.threads, 3, "threads")
    assert_equal(process.elapsed_sec, 60, "age")
    assert_equal(process.cpu_time_sec, 2, "CPU time")
    assert_equal(process.start_time, START_TIME, "start time")
    assert_equal(process.username, USER_NAME, "owner")
end

local function test_program_name_comes_first()
    add_process({
        pid = 100, exe = "app.exe",
        command = [["C:\Program Files\App\app.exe" --port 80]],
    })
    add_process({ pid = 101, exe = "b.exe", command = [["C:\b b\b.exe"]] })
    add_process({ pid = 102, exe = "secret.exe", is_protected = true })
    local processes = read_processes(1)
    assert_equal(processes[100].short_command, "app.exe --port 80", "arguments")
    assert_equal(processes[101].short_command, "b.exe", "no arguments")
    assert_equal(processes[102].short_command, "secret.exe", "protected")
end

local function test_protected_process()
    local secret = add_process({
        pid = 100, exe = "secret.exe", is_protected = true, memory_kb = 250,
    })
    read_processes(1)
    secret.cpu_time = 4 * FILETIME_UNITS_PER_SEC
    system.time = START_TIME + 60 * FILETIME_UNITS_PER_SEC
    local process = read_processes(3)[100]
    assert_equal(process.cmdline, "secret.exe", "name instead of command")
    assert_equal(process.res_kb, 250, "memory")
    assert_equal(process.mem_pct, 25, "memory percentage")
    assert_equal(process.cpu_pct, 50, "CPU use")
    assert_equal(process.cpu_time_sec, 4, "CPU time")
    assert_equal(process.elapsed_sec, 60, "age")
    assert_equal(process.username, "SYSTEM", "owner")
    assert_equal(process.start_time, START_TIME, "start time")
end

local function test_process_without_threads_is_no_zombie()
    add_process({ pid = 236, exe = "Secure System", threads = 0 })
    assert_equal(read_processes(1)[236].state, "S", "state")
end

local function test_idle_time_is_not_cpu_use()
    local idle = add_process({ pid = 0, exe = "[System Process]" })
    read_processes(1)
    idle.cpu_time = 8 * FILETIME_UNITS_PER_SEC
    local process = read_processes(3)[0]
    assert_equal(process.cpu_pct, 0, "CPU use")
    assert_equal(process.cpu_time_sec, 0, "CPU time")
end

local function test_cpu_percent_of_all_cores()
    local process = add_process({ pid = 100 })
    assert_equal(read_processes(10)[100].cpu_pct, 0, "first refresh")
    -- 4 seconds of CPU time in 2 seconds are 2 of 4 cores.
    process.cpu_time = 4 * FILETIME_UNITS_PER_SEC
    local result = read_processes(12)[100]
    assert_equal(result.cpu_pct, 50, "two of four cores")
    assert_equal(result.state, "R", "state")
    assert_equal(read_processes(14)[100].state, "S", "state without CPU use")
end

local function test_reused_pid()
    add_process({ pid = 100, session = 1 })
    read_processes(20)
    system.processes = {}
    add_process({
        pid = 100, session = 0,
        created = START_TIME + FILETIME_UNITS_PER_SEC,
        cpu_time = 5 * FILETIME_UNITS_PER_SEC,
    })
    local process = read_processes(21)[100]
    assert_equal(process.username, "SYSTEM", "owner of the new process")
    assert_equal(process.cpu_pct, 0, "CPU use since it started is unknown")
end

local function test_swap_is_the_use_of_the_page_files()
    system.page_files = { { 800, 80 }, { 200, 20 } }
    local memory, err = luatop.read_memory_stats()
    assert_equal(err, nil, "error")
    assert_equal(memory.used_pct, 50, "memory")
    assert_equal(memory.swap_total_kb, 1000, "size of both files")
    assert_equal(memory.swap_used_kb, 100, "use of both files")
    assert_equal(memory.swap_pct, 10, "percentage")
end

local function test_no_page_file()
    system.page_files = {}
    local memory, err = luatop.read_memory_stats()
    assert_equal(err, nil, "error")
    assert_equal(memory.swap_total_kb, 0, "size")
    assert_equal(memory.swap_pct, 0, "percentage")
end

local function test_unreadable_page_files()
    system.page_files_status = -1
    local memory, err = luatop.read_memory_stats()
    system.page_files_status = nil
    assert_equal(err, "read page files: NTSTATUS 0xffffffff", "error")
    assert_equal(memory.used_kb, 500, "memory is still known")
end

local function test_each_core_has_its_own_load()
    system.cores = { { 100, 200, 300 }, { 100, 200, 300 }, { 0, 0, 0 } }
    luatop.read_cpu_stats()
    -- Kernel time includes idle time. The cores were busy for 0, 75 and 100 of
    -- 100 units.
    system.cores = { { 200, 300, 300 }, { 125, 250, 350 }, { 0, 40, 60 } }
    local cores, overall, err = luatop.read_cpu_stats()
    assert_equal(err, nil, "error")
    assert_equal(#cores, 3, "cores")
    assert_equal(cores[1].name, "cpu0", "name")
    assert_equal(cores[1].pct, 0, "idle core")
    assert_equal(cores[2].pct, 75, "second core")
    assert_equal(cores[3].pct, 100, "busy core")
    assert_equal(string.format("%.2f", overall), "58.33", "all cores")
    assert_equal(luatop.read_cpu_stats()[3].pct, 0, "no time has passed")
end

local function test_unreadable_core_times()
    system.cores = { { 0, 0, 0 } }
    luatop.read_cpu_stats()
    system.cores, system.cores_status = { { 50, 50, 50 } }, -1
    local cores, overall, err = luatop.read_cpu_stats()
    system.cores_status = nil
    assert_equal(#cores, 0, "cores")
    assert_equal(overall, 50, "all cores together are still known")
    assert_equal(err, "read CPU cores: NTSTATUS 0xffffffff", "error")
end

--- Returns the disk speeds and the error at `clock`.
local function read_disk_speeds(clock)
    system.clock = clock
    local storage, err = luatop.read_storage_stats()
    assert_equal(system.open_handles, 0, "open handles")
    return storage.read_speed, storage.write_speed, err
end

local function test_disk_speed_of_all_disks()
    -- Disk 1 has been removed: the numbers have gaps.
    system.disks = { [0] = { 1000, 5000 }, [2] = { 0, 0 } }
    read_disk_speeds(10)
    system.disks = { [0] = { 3000, 5000 }, [2] = { 4000, 800 } }
    local read_speed, write_speed, err = read_disk_speeds(12)
    assert_equal(err, nil, "error")
    assert_equal(read_speed, 3000, "read")
    assert_equal(write_speed, 400, "written")
end

local function test_new_disk_is_no_disk_activity()
    system.disks = { [0] = { 1000, 1000 } }
    read_disk_speeds(20)
    system.disks[1] = { 1e12, 1e12 }
    local read_speed, write_speed = read_disk_speeds(21)
    assert_equal(read_speed, 0, "read")
    assert_equal(write_speed, 0, "written")
end

local function test_unreadable_disk()
    system.disks = { [0] = { error_code = 1 }, [1] = { 0, 0 } }
    read_disk_speeds(30)
    system.disks[1] = { 500, 0 }
    local read_speed, _, err = read_disk_speeds(31)
    assert_equal(read_speed, 500, "the other disk is still known")
    assert_equal(err, nil, "one disk without counters is no error")
    system.disks[1] = nil
    _, _, err = read_disk_speeds(32)
    assert_equal(err, "read disk 0: Windows error 1", "error")
    system.disks = {}
    _, _, err = read_disk_speeds(33)
    assert_equal(err, "read disk speeds: no disk found", "no disk")
end

local function test_io_of_a_process()
    local process = add_process({
        pid = 100, is_protected = true, read_bytes = 1000, written_bytes = 0,
    })
    assert_equal(read_processes(40)[100].io_total_rate, 0, "first refresh")
    process.read_bytes, process.written_bytes = 5000, 200
    local result = read_processes(42)[100]
    assert_equal(result.io_read_bytes, 5000, "bytes read")
    assert_equal(result.io_write_bytes, 200, "bytes written")
    assert_equal(result.io_read_rate, 2000, "read rate")
    assert_equal(result.io_write_rate, 100, "write rate")
    assert_equal(result.io_total_rate, 2100, "total rate")
    process.created = START_TIME + FILETIME_UNITS_PER_SEC
    process.read_bytes = 9000
    assert_equal(read_processes(43)[100].io_read_rate, 0, "reused PID")
end

local INTEL_LUID = "luid_0x00000000_0x0000d3b1"
local AMD_LUID = "luid_0x00000001_0x0000d3b1"

local function test_use_of_the_right_gpu()
    local cards = {
        { name = "Intel", luid = INTEL_LUID, mem_total_kb = 1000 },
        { name = "AMD", luid = AMD_LUID, mem_total_kb = 4000 },
    }
    local amd_name = "luid_0x00000001_0x0000D3B1_phys_0"
    local gpus = luatop.windows.add_gpu_use(cards, {
        [INTEL_LUID .. "_phys_0"] = 100 * 1024,
        [amd_name] = 1000 * 1024,
    }, {
        ["pid_4_" .. amd_name .. "_eng_0_engtype_3D"] = 30,
        ["pid_8_" .. amd_name .. "_eng_0_engtype_3D"] = 12.6,
        ["pid_8_" .. amd_name .. "_eng_1_engtype_Copy"] = 20,
        ["pid_8_" .. INTEL_LUID .. "_phys_0_eng_0_engtype_3D"] = 0,
    })
    assert_equal(gpus[1].mem_used_kb, 100, "memory of the first card")
    assert_equal(gpus[1].util_pct, 0, "idle card")
    assert_equal(gpus[2].name, "AMD", "name")
    assert_equal(gpus[2].mem_used_kb, 1000, "memory of the second card")
    assert_equal(gpus[2].mem_used_pct, 25, "percentage")
    assert_equal(gpus[2].util_pct, 43, "busiest engine, of all processes")
    assert_equal(cards[2].mem_used_kb, nil, "the known card is unchanged")
end

local function test_unknown_gpu_use()
    local cards = { { name = "AMD", luid = AMD_LUID, mem_total_kb = 4000 } }
    local gpu = luatop.windows.add_gpu_use(cards, nil, nil)[1]
    assert_equal(gpu.mem_total_kb, 4000, "size")
    assert_equal(gpu.mem_used_kb, nil, "no counters: memory")
    assert_equal(gpu.util_pct, nil, "no counters: load")
    gpu = luatop.windows.add_gpu_use(cards, {
        [INTEL_LUID .. "_phys_0"] = 100,
    }, {
        ["pid_8_" .. INTEL_LUID .. "_phys_0_eng_0_engtype_3D"] = 50,
    })[1]
    assert_equal(gpu.mem_used_kb, nil, "counters of another card: memory")
    assert_equal(gpu.util_pct, nil, "counters of another card: load")
end

--- Returns a library like pdh, where the counters with `missing` in their
--- path do not exist. Its closed_count counts the closed queries.
local function simulate_pdh(missing)
    local pdh = { closed_count = 0 }
    function pdh.PdhOpenQueryA()
        return 0
    end
    function pdh.PdhAddEnglishCounterA(_, path, _, counter)
        if path:find(missing) then
            return -1
        end
        counter[0] = real_ffi.cast("void *", 1)
        return 0
    end
    function pdh.PdhCollectQueryData()
        return 0
    end
    function pdh.PdhCloseQuery()
        pdh.closed_count = pdh.closed_count + 1
        return 0
    end
    return pdh
end

local function open_simulated_counters(pdh)
    return luatop.windows.open_gpu_counters(function()
        return pdh
    end)
end

local function test_missing_gpu_counters()
    assert_equal(luatop.windows.open_gpu_counters(error), nil, "no library")
    local pdh = simulate_pdh("GPU")
    assert_equal(open_simulated_counters(pdh), nil, "no counters")
    assert_equal(pdh.closed_count, 1, "closed queries")
    local counters = open_simulated_counters(simulate_pdh("Engine"))
    assert_equal(counters.engines, nil, "no load")
    assert_equal(counters.memory ~= nil, true, "memory is still known")
end

local function test_cached_memory()
    system.page_files = {}
    local memory, err = luatop.read_memory_stats()
    assert_equal(err, nil, "error")
    assert_equal(memory.cached_kb, 300, "cached")
    assert_equal(memory.buffers_kb, nil, "Windows has no buffers")
    system.is_cache_unknown, system.last_error = true, 8
    memory, err = luatop.read_memory_stats()
    system.is_cache_unknown = nil
    assert_equal(err, "read cache size: Windows error 8", "error")
    assert_equal(memory.cached_kb, 0, "unknown cache")
    assert_equal(memory.used_kb, 500, "memory is still known")
end

local function test_no_buffers_in_the_memory_pane()
    system.page_files = {}
    local memory = luatop.read_memory_stats()
    local details = luatop.build_zoomed_memory_rows(memory, 100)[2]
    assert_equal(details:find("Buffers"), nil, "buffers")
    assert_equal(details:find("Cached") ~= nil, true, "cached")
    memory.buffers_kb = 10
    details = luatop.build_zoomed_memory_rows(memory, 100)[2]
    assert_equal(details:find("Buffers") ~= nil, true, "buffers of Linux")
end

local TESTS = {
    { "cached memory", test_cached_memory },
    { "no buffers in the memory pane", test_no_buffers_in_the_memory_pane },
    { "use of the right GPU", test_use_of_the_right_gpu },
    { "unknown GPU use", test_unknown_gpu_use },
    { "missing GPU counters", test_missing_gpu_counters },
    { "disk speed of all disks", test_disk_speed_of_all_disks },
    { "new disk is no disk activity", test_new_disk_is_no_disk_activity },
    { "unreadable disk", test_unreadable_disk },
    { "I/O of a process", test_io_of_a_process },
    { "each core has its own load", test_each_core_has_its_own_load },
    { "unreadable core times", test_unreadable_core_times },
    { "swap is the use of the page files",
        test_swap_is_the_use_of_the_page_files },
    { "no page file", test_no_page_file },
    { "unreadable page files", test_unreadable_page_files },
    { "process details", test_process_details },
    { "program name comes first", test_program_name_comes_first },
    { "protected process", test_protected_process },
    { "process without threads is no zombie",
        test_process_without_threads_is_no_zombie },
    { "idle time is not CPU use", test_idle_time_is_not_cpu_use },
    { "CPU percentage of all cores", test_cpu_percent_of_all_cores },
    { "reused PID", test_reused_pid },
}

local failure_count = 0
for _, entry in ipairs(TESTS) do
    local name, run = entry[1], entry[2]
    system.processes, system.time = {}, START_TIME
    read_processes(0) -- makes luatop forget the processes of the last test
    local ok, err = pcall(run)
    print((ok and "ok    " or "FAILED ") .. name .. (ok and "" or ": " .. err))
    failure_count = failure_count + (ok and 0 or 1)
end
print(string.format("%d of %d tests passed", #TESTS - failure_count, #TESTS))
os.exit(failure_count == 0 and 0 or 1)
