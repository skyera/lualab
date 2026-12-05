#!/usr/bin/env luajit
-- =============================================================================
-- Tests for sysmon_live/probe.lua: /proc parsers, rate math, disk selection,
-- the sampler, and the platform reader selection.
--
-- Run: luajit sysmon_live/test_probe.lua   (from any directory)
-- =============================================================================

local SCRIPT_DIR = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
package.path = SCRIPT_DIR .. "/?.lua;" .. package.path

local probe = require("probe")

local PROC_STAT = table.concat({
    "cpu  100 0 50 800 50 0 0 0 0 0",
    "cpu0 50 0 25 400 25 0 0 0 0 0",
    "cpu1 50 0 25 400 25 0 0 0 0 0",
    "intr 1 2 3",
    "btime 1795533042",
}, "\n")

local PROC_MEMINFO = table.concat({
    "MemTotal:       16000000 kB",
    "MemFree:          900000 kB",
    "MemAvailable:   12000000 kB",
    "Buffers:         1782156 kB",
    "SwapTotal:       4000000 kB",
    "SwapFree:        3000000 kB",
}, "\n")

local PROC_NET_DEV = table.concat({
    "Inter-|   Receive                |  Transmit",
    " face |bytes    packets errs drop|bytes    packets errs drop",
    "    lo: 9999 1 0 0 0 0 0 0 9999 1 0 0 0 0 0 0",
    "  eno1: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0",
    "wlp1s0:500 5 0 0 0 0 0 0 700 7 0 0 0 0 0 0",
}, "\n")

local KIB = 1024

local function approx(a, b)
    return math.abs(a - b) < 1e-6
end

local function make_fake_files(files)
    return function(file_path)
        local text = files[file_path]
        if not text then
            return nil, "open " .. file_path .. ": No such file or directory"
        end
        return text
    end
end

local function linux_files()
    return {
        ["/proc/stat"] = PROC_STAT,
        ["/proc/meminfo"] = PROC_MEMINFO,
        ["/proc/net/dev"] = PROC_NET_DEV,
        ["/proc/loadavg"] = "0.20 0.27 0.23 8/890 1147736\n",
        ["/proc/uptime"] = "918052.24 3425830.58\n",
        ["/proc/sys/kernel/hostname"] = "centre\n",
    }
end

-- =============================================================================
-- Parsers
-- =============================================================================

local function test_parse_cpu_times_sums_busy_and_total()
    local times = assert(probe.parse_cpu_times(PROC_STAT))
    -- idle = idle 800 + iowait 50; total = all ten fields
    assert(times.total == 1000, "total " .. times.total)
    assert(times.busy == 150, "busy " .. times.busy)
end

local function test_parse_cpu_times_rejects_missing_line()
    local times, err = probe.parse_cpu_times("intr 1 2 3\n")
    assert(times == nil)
    assert(err:find("cpu line"), err)
end

local function test_count_cpus_counts_numbered_lines()
    assert(probe.count_cpus(PROC_STAT) == 2)
end

local function test_parse_meminfo_converts_kib_to_bytes()
    local mem = assert(probe.parse_meminfo(PROC_MEMINFO))
    assert(mem.total == 16000000 * KIB)
    assert(mem.used == (16000000 - 12000000) * KIB)
end

local function test_parse_meminfo_reads_swap()
    local mem = assert(probe.parse_meminfo(PROC_MEMINFO))
    assert(mem.swap_total == 4000000 * KIB)
    assert(mem.swap_used == 1000000 * KIB)
end

local function test_parse_meminfo_swap_optional()
    local mem = assert(probe.parse_meminfo(
        "MemTotal: 10 kB\nMemAvailable: 5 kB\n"))
    assert(mem.swap_total == nil and mem.swap_used == nil)
end

local function test_parse_meminfo_rejects_missing_fields()
    local mem, err = probe.parse_meminfo("MemTotal: 1 kB\n")
    assert(mem == nil)
    assert(err:find("MemAvailable"), err)
end

local function test_parse_net_dev_sums_non_loopback()
    local net = assert(probe.parse_net_dev(PROC_NET_DEV))
    assert(net.rx == 1500, "rx " .. net.rx)
    assert(net.tx == 2700, "tx " .. net.tx)
end

local function test_parse_net_dev_handles_crlf()
    local net = assert(probe.parse_net_dev(PROC_NET_DEV:gsub("\n", "\r\n")))
    assert(net.rx == 1500)
end

local function test_parse_loadavg_reads_three_values()
    local load = assert(probe.parse_loadavg("0.20 0.27 0.23 8/890 1\n"))
    assert(approx(load[1], 0.20))
    assert(approx(load[2], 0.27))
    assert(approx(load[3], 0.23))
    assert(probe.parse_loadavg("garbage") == nil)
end

local function test_parse_uptime_reads_seconds()
    assert(approx(probe.parse_uptime("918052.24 3425830.58\n"), 918052.24))
    assert(probe.parse_uptime("") == nil)
end

-- =============================================================================
-- Rate Math
-- =============================================================================

local function test_cpu_percent_from_delta()
    local prev = { busy = 100, total = 1000 }
    local cur = { busy = 150, total = 1200 }
    assert(approx(probe.cpu_percent(prev, cur), 25))
end

local function test_cpu_percent_nil_without_delta()
    local same = { busy = 1, total = 10 }
    assert(probe.cpu_percent(nil, same) == nil)
    assert(probe.cpu_percent(same, same) == nil)
end

local function test_byte_rate_per_second()
    assert(approx(probe.byte_rate(1000, 3000, 2), 1000))
end

local function test_byte_rate_nil_on_counter_reset_or_zero_time()
    assert(probe.byte_rate(5000, 10, 1) == nil)
    assert(probe.byte_rate(10, 20, 0) == nil)
    assert(probe.byte_rate(nil, 20, 1) == nil)
end

local function test_filetime_to_number_combines_halves()
    local filetime = { dwLowDateTime = 5, dwHighDateTime = 1 }
    assert(probe.filetime_to_number(filetime) == 2 ^ 32 + 5)
end

-- =============================================================================
-- Disk Selection
-- =============================================================================

local function test_select_disks_keeps_local_and_dedupes_devices()
    local mounts = {
        { mountpoint = "/home", device = "/dev/sda2", fstype = "ext4",
          total = 200, used = 50 },
        { mountpoint = "/", device = "/dev/sda1", fstype = "ext4",
          total = 100, used = 70 },
        { mountpoint = "/snap/x", device = "/dev/loop0",
          fstype = "squashfs", total = 10, used = 10 },
        { mountpoint = "/var/bind", device = "/dev/sda1", fstype = "ext4",
          total = 100, used = 70 },
        { mountpoint = "/empty", device = "/dev/sdb", fstype = "ext4",
          total = 0, used = 0 },
    }
    local disks = probe.select_disks(mounts, { ext4 = 1 })
    assert(#disks == 2, "count " .. #disks)
    assert(disks[1].mount == "/" and disks[1].used == 70)
    assert(disks[2].mount == "/home" and disks[2].total == 200)
end

-- =============================================================================
-- Sampler
-- =============================================================================

local function make_clock(times)
    local index = 0
    return function()
        index = index + 1
        return times[index]
    end
end

local function test_sampler_first_sample_has_no_rates()
    local sampler = probe.new_sampler({
        read_counters = probe.linux_reader(make_fake_files(linux_files())),
        list_mounts = function()
            return {}
        end,
        clock = make_clock({ 10 }),
    })
    local snapshot = assert(sampler:sample())
    assert(snapshot.host == "centre")
    assert(snapshot.cores == 2)
    assert(snapshot.cpu == nil)
    assert(snapshot.net.rx_rate == nil)
    assert(approx(snapshot.load[1], 0.20))
    assert(snapshot.mem.total == 16000000 * KIB)
end

local function test_sampler_second_sample_computes_rates()
    local files = linux_files()
    local sampler = probe.new_sampler({
        read_counters = probe.linux_reader(make_fake_files(files)),
        list_mounts = function()
            return {}
        end,
        clock = make_clock({ 10, 12 }),
    })
    assert(sampler:sample())
    files["/proc/stat"] = "cpu  150 0 100 900 50 0 0 0 0 0\n"
    files["/proc/net/dev"] = "eno1: 3000 1 0 0 0 0 0 0 4000 1 0 0\n"
    local snapshot = assert(sampler:sample())
    -- busy 150 -> 250, total 1000 -> 1200
    assert(approx(snapshot.cpu, 50), "cpu " .. tostring(snapshot.cpu))
    assert(approx(snapshot.net.rx_rate, 750), tostring(snapshot.net.rx_rate))
    assert(approx(snapshot.net.tx_rate, 650), tostring(snapshot.net.tx_rate))
end

local function test_sampler_reports_missing_proc_file()
    local files = linux_files()
    files["/proc/stat"] = nil
    local sampler = probe.new_sampler({
        read_counters = probe.linux_reader(make_fake_files(files)),
        list_mounts = function()
            return {}
        end,
        clock = make_clock({ 1 }),
    })
    local snapshot, err = sampler:sample()
    assert(snapshot == nil)
    assert(err:find("/proc/stat"), err)
end

local function test_sampler_keeps_optional_metrics_optional()
    local files = linux_files()
    files["/proc/net/dev"] = nil
    files["/proc/loadavg"] = nil
    local sampler = probe.new_sampler({
        read_counters = probe.linux_reader(make_fake_files(files)),
        list_mounts = function()
            return {}
        end,
        clock = make_clock({ 1 }),
    })
    local snapshot = assert(sampler:sample())
    assert(snapshot.net == nil)
    assert(snapshot.load == nil)
end

local function test_sampler_reports_disk_listing_failure()
    local sampler = probe.new_sampler({
        read_counters = probe.linux_reader(make_fake_files(linux_files())),
        list_mounts = function()
            error("cannot open /proc/mounts")
        end,
        clock = make_clock({ 1 }),
    })
    local snapshot, err = sampler:sample()
    assert(snapshot == nil)
    assert(err:find("list disks"), err)
end

local function test_new_sampler_requires_clock()
    local ok, err = pcall(probe.new_sampler, {
        read_counters = function() end,
        list_mounts = function() end,
    })
    assert(not ok)
    assert(tostring(err):find("clock"), tostring(err))
end

-- =============================================================================
-- Platform Selection
-- =============================================================================

local function test_platform_reader_rejects_unsupported_os()
    local reader, err = probe.platform_reader("OSX")
    assert(reader == nil)
    assert(err:find("unsupported OS: OSX"), err)
end

local function test_windows_api_declarations_parse()
    -- Only the C declarations are checked here; calling them needs Windows.
    assert(probe.define_windows_api())
    assert(probe.define_windows_api(), "second call must be a no-op")
end

local function test_platform_reader_linux_reads_real_proc()
    if jit.os ~= "Linux" then
        print("  skip: real /proc only on Linux")
        return
    end
    local reader = assert(probe.platform_reader("Linux"))
    local counters = assert(reader())
    assert(counters.cpu.total > 0)
    assert(counters.mem.total > 0)
    assert(counters.cores >= 1)
end

-- =============================================================================
-- Runner
-- =============================================================================

local TESTS = {
    { "parse_cpu_times sums busy and total",
        test_parse_cpu_times_sums_busy_and_total },
    { "parse_cpu_times rejects missing line",
        test_parse_cpu_times_rejects_missing_line },
    { "count_cpus counts numbered lines",
        test_count_cpus_counts_numbered_lines },
    { "parse_meminfo converts KiB to bytes",
        test_parse_meminfo_converts_kib_to_bytes },
    { "parse_meminfo reads swap", test_parse_meminfo_reads_swap },
    { "parse_meminfo swap optional", test_parse_meminfo_swap_optional },
    { "parse_meminfo rejects missing fields",
        test_parse_meminfo_rejects_missing_fields },
    { "parse_net_dev sums non-loopback", test_parse_net_dev_sums_non_loopback },
    { "parse_net_dev handles CRLF", test_parse_net_dev_handles_crlf },
    { "parse_loadavg reads three values",
        test_parse_loadavg_reads_three_values },
    { "parse_uptime reads seconds", test_parse_uptime_reads_seconds },
    { "cpu_percent from delta", test_cpu_percent_from_delta },
    { "cpu_percent nil without delta", test_cpu_percent_nil_without_delta },
    { "byte_rate per second", test_byte_rate_per_second },
    { "byte_rate nil on reset or zero time",
        test_byte_rate_nil_on_counter_reset_or_zero_time },
    { "filetime_to_number combines halves",
        test_filetime_to_number_combines_halves },
    { "select_disks keeps local and dedupes",
        test_select_disks_keeps_local_and_dedupes_devices },
    { "sampler first sample has no rates",
        test_sampler_first_sample_has_no_rates },
    { "sampler second sample computes rates",
        test_sampler_second_sample_computes_rates },
    { "sampler reports missing proc file",
        test_sampler_reports_missing_proc_file },
    { "sampler keeps optional metrics optional",
        test_sampler_keeps_optional_metrics_optional },
    { "sampler reports disk listing failure",
        test_sampler_reports_disk_listing_failure },
    { "new_sampler requires clock", test_new_sampler_requires_clock },
    { "platform_reader rejects unsupported OS",
        test_platform_reader_rejects_unsupported_os },
    { "windows API declarations parse",
        test_windows_api_declarations_parse },
    { "platform_reader linux reads real /proc",
        test_platform_reader_linux_reads_real_proc },
}

local failures = 0
for _, entry in ipairs(TESTS) do
    local ok, err = pcall(entry[2])
    if ok then
        print("PASS " .. entry[1])
    else
        failures = failures + 1
        print("FAIL " .. entry[1] .. ": " .. tostring(err))
    end
end
print(string.format("%d/%d passed", #TESTS - failures, #TESTS))
if failures > 0 then
    os.exit(1)
end
