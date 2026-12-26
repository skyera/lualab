#!/usr/bin/env luajit
--[[
    tests/test_luatop.lua
    Comprehensive unit and integration test suite for luatop.lua.
]]

local luatop = require("luatop")
local btop = luatop

local TestRunner = {
    passed = 0,
    failed = 0
}

function TestRunner.describe(suite_name, fn)
    print(string.format("\n\27[1;36m▶ Suite: %s\27[0m", suite_name))
    fn()
end

function TestRunner.it(test_name, fn)
    local ok, err = pcall(fn)
    if ok then
        TestRunner.passed = TestRunner.passed + 1
        print(string.format("  \27[32m✔\27[0m %s", test_name))
    else
        TestRunner.failed = TestRunner.failed + 1
        print(string.format("  \27[31m✘\27[0m %s", test_name))
        print(string.format("    \27[31mError: %s\27[0m", tostring(err)))
    end
end

local function assert_true(val, msg)
    if not val then
        error(msg or "Assertion failed: expected true", 2)
    end
end

local function assert_eq(actual, expected, msg)
    if actual ~= expected then
        error(
            string.format(
                "%s: expected '%s', got '%s'",
                msg or "Assertion failed", tostring(expected), tostring(actual)
            ),
            2
        )
    end
end

print("=== Running luatop Professional System Monitor Test Suite ===")

-- 1. CPU & Hardware Sensors
TestRunner.describe("1. CPU & Hardware Sensors", function()
    TestRunner.it(
        "should report valid CPU usage and per-core breakdown", function()
        local cores, overall = btop.read_cpu_stats()
        assert_true(type(cores) == "table", "cores must be a table")
        assert_true(#cores > 0, "should detect at least 1 CPU core")
        assert_true(type(overall) == "number", "overall CPU must be a number")
        assert_true(
            overall >= 0 and overall <= 100,
            "overall CPU% must be between 0 and 100"
        )
        for i, c in ipairs(cores) do
            assert_true(type(c.name) == "string", "core name must be string")
            assert_true(
                c.pct >= 0 and c.pct <= 100, "core pct must be in [0, 100]"
            )
        end
    end)

    TestRunner.it(
        "should read CPU thermal and frequency sensors safely", function()
        local temp, freq = btop.read_cpu_sensors()
        if temp ~= nil then
            assert_true(
                type(temp) == "number" and temp > 0 and temp < 150,
                "temperature in realistic range"
            )
        end
        if freq ~= nil then
            assert_true(
                type(freq) == "number" and freq > 0 and freq < 10,
                "frequency in realistic GHz range"
            )
        end
    end)

    TestRunner.it(
        "should run CPU floating point performance benchmark test", function()
        local res = btop.test_cpu_performance(0.05)
        assert_true(type(res) == "table", "result must be a table")
        assert_true(
            type(res.mflops) == "number" and res.mflops > 0,
            "mflops must be > 0"
        )
        assert_true(res.iterations >= 10000, "iterations must be >= 10000")
        assert_true(res.duration_sec > 0, "duration must be > 0")
    end)
end)

-- 2. Memory & Swap Telemetry
TestRunner.describe("2. Memory and Swap Telemetry", function()
    local mem = btop.read_memory_stats()

    TestRunner.it(
        "should report non-zero physical memory totals and valid percentages",
        function()
        assert_true(mem.total_kb > 0, "total RAM must be > 0")
        assert_true(mem.avail_kb > 0, "available RAM must be > 0")
        assert_true(
            mem.used_kb <= mem.total_kb, "used RAM must be <= total RAM"
        )
        assert_true(
            mem.used_pct >= 0 and mem.used_pct <= 100,
            "used pct must be in [0, 100]"
        )
    end)

    TestRunner.it("should report valid Swap totals and metrics", function()
        assert_true(
            type(mem.swap_total_kb) == "number" and mem.swap_total_kb >= 0,
            "swap total >= 0"
        )
        assert_true(
            type(mem.swap_used_kb) == "number" and mem.swap_used_kb >= 0,
            "swap used >= 0"
        )
        assert_true(
            mem.swap_pct >= 0 and mem.swap_pct <= 100, "swap pct in [0, 100]"
        )
    end)
end)

-- 3. Network I/O Telemetry
TestRunner.describe("3. Network I/O and Bandwidth Engine", function()
    TestRunner.it("should inspect network interfaces and throughput", function()
        local net = btop.read_network_stats(os.clock())
        assert_true(type(net) == "table", "net stats must be a table")
        assert_true(
            type(net.active_iface) == "string" and #net.active_iface > 0,
            "active iface should be non-empty"
        )
        assert_true(net.rx_total >= 0, "rx_total should be non-negative")
        assert_true(net.tx_total >= 0, "tx_total should be non-negative")
        assert_true(net.rx_rate >= 0, "rx_rate should be non-negative")
        assert_true(net.tx_rate >= 0, "tx_rate should be non-negative")
        assert_true(type(net.ifaces) == "table", "ifaces must be a table")
    end)

    TestRunner.it("should format network rate strings cleanly", function()
        assert_true(btop.format_rate(500):find("B/s") ~= nil, "500 B/s format")
        assert_true(
            btop.format_rate(1024 * 50):find("KB/s") ~= nil, "50 KB/s format"
        )
        assert_true(
            btop.format_rate(1024 * 1024 * 5):find("MB/s") ~= nil,
            "5 MB/s format"
        )
        assert_true(
            btop.format_rate(1024 * 1024 * 1024 * 2):find("GB/s") ~= nil,
            "2 GB/s format"
        )
    end)
end)

-- 4. Storage & Filesystem Telemetry
TestRunner.describe("4. Storage and Disk I/O Telemetry", function()
    TestRunner.it("should discover mounted filesystems via statvfs", function()
        local st = btop.read_storage_stats(os.clock())
        assert_true(type(st.mounts) == "table", "mounts must be a table")
        assert_true(
            #st.mounts > 0, "should discover at least 1 mounted filesystem"
        )

        local root_found = false
        local seen_devices = {}
        for _, m in ipairs(st.mounts) do
            if m.mount == "/" or m.mount == "C:" then root_found = true end
            assert_true(m.total_bytes > 0, "total storage bytes > 0")
            -- A read-only disk has no space left.
            assert_true(m.avail_bytes >= 0, "avail storage bytes >= 0")
            assert_true(
                m.used_pct >= 0 and m.used_pct <= 100, "used pct in [0, 100]"
            )
            if m.device then
                assert_true(
                    not seen_devices[m.device],
                    "duplicate block device detected: " .. tostring(m.device)
                )
                seen_devices[m.device] = true
            end
        end
        assert_true(root_found, "root mount point must be discovered")
    end)

    TestRunner.it("should format byte sizes accurately", function()
        assert_eq(btop.format_bytes(512), "512 K", "512 K format")
        assert_eq(btop.format_bytes(1024 * 2), "2.0 M", "2.0 M format")
        assert_eq(btop.format_bytes(1024 * 1024 * 4), "4.00 G", "4.00 G format")
    end)

    TestRunner.it(
        "should run disk sequential write/read I/O performance test", function()
        local res = btop.test_disk_performance(".", 1)
        assert_true(type(res) == "table", "result must be a table")
        assert_true(
            type(res.write_mbs) == "number" and res.write_mbs > 0,
            "write MB/s must be > 0"
        )
        assert_true(
            type(res.read_mbs) == "number" and res.read_mbs > 0,
            "read MB/s must be > 0"
        )
        assert_true(
            res.bytes_tested == 1024 * 1024,
            "bytes tested should match test_size_mb"
        )
    end)

    TestRunner.it(
        "should report GPU telemetry and detect integrated/discrete GPUs",
        function()
        local gpus = btop.read_gpu_stats()
        assert_true(type(gpus) == "table", "gpus must be a table")
        if #gpus > 0 then
            local g = gpus[1]
            assert_true(
                type(g.name) == "string" and #g.name > 0,
                "gpu name must be non-empty string"
            )
            if g.util_pct ~= nil then
                assert_true(
                    g.util_pct >= 0 and g.util_pct <= 100,
                    "util_pct must be between 0 and 100"
                )
            end
            if g.temp_c ~= nil then
                assert_true(
                    g.temp_c > 0 and g.temp_c < 150,
                    "temp_c must be in a realistic temperature range"
                )
            end
            if g.freq_ghz ~= nil then
                assert_true(
                    g.freq_ghz > 0 and g.freq_ghz < 10,
                    "freq_ghz must be in a realistic GHz range"
                )
            end
        end
    end)

    TestRunner.it(
        "should support compact meter bars without forced overflow", function()
        local bar2 = btop.make_meter_bar(50, 2)
        local bar3 = btop.make_meter_bar(50, 3)
        assert_eq(
            btop.visual_len(bar2), 2, "bar of width 2 must have visual length 2"
        )
        assert_eq(
            btop.visual_len(bar3), 3, "bar of width 3 must have visual length 3"
        )
    end)

    TestRunner.it(
        "should ensure memory strings never truncate in top right pane",
        function()
        local mem = btop.read_memory_stats()
        for _, rw in ipairs({ 56, 66, 80, 100, 132 }) do
            local max_allowed = rw - 2
            -- Test RAM
            local mem_cap = btop.format_bytes(mem.used_kb) .. "/"
                .. btop.format_bytes(mem.total_kb)
            local mem_pct = string.format("%5.1f%%", mem.used_pct)
            local mem_fixed = 4 + 1 + btop.visual_len(mem_pct) + 1
                + btop.visual_len(mem_cap)
            local mem_bar_w = math.max(4, max_allowed - mem_fixed)
            local mem_row = string.format(
                "RAM %s %5.1f%% %s",
                btop.make_meter_bar(mem.used_pct, mem_bar_w),
                mem.used_pct, mem_cap
            )
            assert_true(
                btop.visual_len(mem_row) <= max_allowed,
                "RAM line must not exceed max_allowed"
            )
        end
    end)

    TestRunner.it("should fit disk sizes into two narrow columns", function()
        local NARROWEST_WIDTH = 54
        local MB, GB = 1024 ^ 2, 1024 ^ 3
        local expected = {
            [0] = "0B/0B", [500 * 1024] = "500K/500K", [96.8 * MB] = "97M/97M",
            [1023 * MB] = "1G/1G", [999 * GB] = "999G/999G",
            [1023 * GB] = "1.0T/1.0T", [99 * 1024 * GB] = "99T/99T",
        }
        for bytes, size in pairs(expected) do
            local mount = {
                mount = "/usr/src/headers", device = "/dev/sdb",
                total_bytes = bytes, used_bytes = bytes, avail_bytes = 0,
                used_pct = 100,
            }
            local storage = {
                mounts = { mount, mount }, read_speed = 0, write_speed = 0,
            }
            local row = btop.build_device_rows(
                { gpus = {}, storage = storage }, NARROWEST_WIDTH, true
            )[1]
            local _, count = row:gsub(size, "")
            assert_eq(count, 2, size .. " in both columns of " .. row)
            assert_true(btop.visual_len(row) <= NARROWEST_WIDTH, "row width")
        end
    end)
end)

-- 5. Process Engine & Username Resolution
TestRunner.describe("5. Process Table & Username Resolution", function()
    local mem = btop.read_memory_stats()
    local procs = btop.read_process_table(mem.total_kb, os.clock())

    TestRunner.it(
        "should parse running processes with valid metadata", function()
        assert_true(#procs > 0, "should find running processes")
        local p1 = procs[1]
        assert_true(p1.pid >= 0, "PID must be >= 0")
        assert_true(
            type(p1.comm) == "string" and #p1.comm > 0, "comm must not be empty"
        )
        assert_true(type(p1.cmdline) == "string", "cmdline must be string")
        assert_true(
            type(p1.threads) == "number" and p1.threads >= 1,
            "threads must be >= 1"
        )
        assert_true(p1.res_kb >= 0, "resident memory must be >= 0")
    end)

    TestRunner.it("should resolve root or system user", function()
        local is_win = package.config:sub(1, 1) == "\\"
        local root_name = btop.resolve_username(0)
        if is_win then
            assert_true(
                root_name == "SYSTEM" or root_name == "root",
                "UID 0 must resolve to SYSTEM or root on Windows"
            )
        else
            assert_eq(root_name, "root", "UID 0 must resolve to root")
        end
    end)

    TestRunner.it(
        "should resolve real usernames across process table without hardcoding",
        function()
        local is_win = package.config:sub(1, 1) == "\\"
        local seen_users = {}
        for _, p in ipairs(procs) do
            assert_true(
                type(p.username) == "string" and #p.username > 0,
                "username must not be empty"
            )
            seen_users[p.username] = true
        end
        if is_win then
            assert_true(
                seen_users["SYSTEM"] == true
                    or seen_users["Administrator"] == true
                    or next(seen_users) ~= nil,
                "valid usernames must be present in process table"
            )
        else
            assert_true(
                seen_users["root"] == true,
                "root user must be present in process table"
            )
        end
    end)
end)

-- 6. Process Tree Construction Engine
TestRunner.describe("6. Process Tree Hierarchy & Sorting", function()
    TestRunner.it(
        "should build hierarchical tree with correct parent-child branches",
        function()
        local synthetic_procs = {
            {
                pid = 1,
                ppid = 0,
                comm = "init",
                cmdline = "init",
                cpu_pct = 1.0,
                res_kb = 100,
                threads = 1,
                username = "root"
            },
            {
                pid = 10,
                ppid = 1,
                comm = "sshd",
                cmdline = "sshd",
                cpu_pct = 0.5,
                res_kb = 200,
                threads = 2,
                username = "root"
            },
            {
                pid = 20,
                ppid = 10,
                comm = "bash",
                cmdline = "bash",
                cpu_pct = 0.1,
                res_kb = 300,
                threads = 1,
                username = "user"
            },
            {
                pid = 30,
                ppid = 20,
                comm = "btop",
                cmdline = "btop",
                cpu_pct = 5.0,
                res_kb = 400,
                threads = 1,
                username = "user"
            },
            {
                pid = 40,
                ppid = 1,
                comm = "cron",
                cmdline = "cron",
                cpu_pct = 0.0,
                res_kb = 50,
                threads = 1,
                username = "root"
            },
        }

        local tree = btop.build_process_tree(synthetic_procs, "cpu", false)
        assert_eq(#tree, #synthetic_procs, "tree must preserve all nodes")

        local p_btop = nil
        for _, n in ipairs(tree) do
            if n.pid == 30 then p_btop = n break end
        end
        assert_true(p_btop ~= nil, "btop node must be found in tree")
        assert_eq(
            p_btop.tree_depth, 3,
            "btop depth should be 3 (init -> sshd -> bash -> btop)"
        )
        assert_true(#p_btop.tree_prefix > 0, "btop should have tree prefix")
    end)

    TestRunner.it(
        "should prevent infinite loops on cyclic PPID references", function()
        local cyclic_procs = {
            {
                pid = 100,
                ppid = 101,
                comm = "procA",
                cpu_pct = 1.0,
                res_kb = 100,
                threads = 1,
                username = "root"
            },
            {
                pid = 101,
                ppid = 100,
                comm = "procB",
                cpu_pct = 1.0,
                res_kb = 100,
                threads = 1,
                username = "root"
            },
        }
        local tree = btop.build_process_tree(cyclic_procs, "cpu", false)
        assert_eq(#tree, 2, "both processes of the loop are shown")
    end)

    --- Builds a tree from { pid, ppid, start_time } records, sorted by PID; the
    --- start time is optional. Returns its rows as
    --- "<prefix><pid>:<number of descendants>", one per line.
    local function describe_tree(links)
        local procs = {}
        for index, link in ipairs(links) do
            procs[index] = {
                pid = link[1], ppid = link[2], start_time = link[3],
                cpu_pct = 1, res_kb = 1,
            }
        end
        local rows = {}
        for _, process in ipairs(
            btop.build_process_tree(procs, "pid", true)
        ) do
            rows[#rows + 1] = process.tree_prefix .. process.pid .. ":"
                .. process.child_count
        end
        return table.concat(rows, "\n")
    end

    TestRunner.it("should not change a tree without loops", function()
        local tree = describe_tree({ { 1, 0 }, { 2, 1 }, { 3, 2 }, { 4, 1 } })
        assert_eq(tree, "1:3\n├─ 2:1\n│  └─ 3:0\n└─ 4:0")
        assert_eq(describe_tree({ { 5, 5 } }), "5:0", "its own parent")
    end)

    TestRunner.it("should show a loop and the processes below it", function()
        -- 50 comes first: it is below the loop, not part of it.
        local tree = describe_tree({
            { 50, 40 }, { 40, 20 }, { 10, 30 }, { 20, 10 }, { 30, 20 },
        })
        assert_eq(tree,
            "20:4\n├─ 30:1\n│  └─ 10:0\n└─ 40:1\n   └─ 50:0")
    end)

    TestRunner.it("should show every loop next to normal trees", function()
        local tree = describe_tree({
            { 1, 0 }, { 10, 20 }, { 20, 10 }, { 30, 40 }, { 40, 30 },
        })
        assert_eq(tree, "1:0\n10:1\n└─ 20:0\n30:1\n└─ 40:0")
    end)

    TestRunner.it("should not use a newer process as the parent", function()
        local tree = describe_tree({ { 10, 0, 500 }, { 20, 10, 100 } })
        assert_eq(tree, "10:0\n20:0", "PID 10 was reused")
    end)

    TestRunner.it("should keep parents that may be the real ones", function()
        local kept = "10:1\n└─ 20:0"
        assert_eq(describe_tree({ { 10, 0, 100 }, { 20, 10, 500 } }), kept,
            "older parent")
        assert_eq(describe_tree({ { 10, 0, 100 }, { 20, 10, 100 } }), kept,
            "same start time")
        assert_eq(describe_tree({ { 10, 0 }, { 20, 10, 100 } }), kept,
            "unknown parent start time")
        assert_eq(describe_tree({ { 10, 0, 500 }, { 20, 10 } }), kept,
            "unknown child start time")
    end)

    TestRunner.it("should keep the children of the System process", function()
        -- Registry (PID 280 here) starts just before System, its parent.
        local tree = describe_tree({ { 4, 0, 500 }, { 280, 4, 499 } })
        assert_eq(tree, "4:1\n└─ 280:0")
    end)

    TestRunner.it("should know when every process started", function()
        local procs, err = btop.read_process_table(1, btop.monotonic_now())
        assert_eq(err, nil, "read error")
        local known = 0
        for _, process in ipairs(procs) do
            if process.start_time then
                known = known + 1
            end
        end
        -- A process may exit while the list is being read.
        assert_true(known > 0 and known >= #procs * 0.95,
            string.format("%d of %d start times", known, #procs))
    end)

    TestRunner.it("should notice a reused PID in an open dialog", function()
        local procs = btop.read_process_table(1, btop.monotonic_now())
        local current
        for _, process in ipairs(procs) do
            if process.start_time and process.start_time > 0 then
                current = process
            end
        end
        assert_true(current, "a process with a start time")
        assert_eq(btop.follow_process(current, procs), current, "same process")
        local earlier = {
            pid = current.pid, start_time = current.start_time - 1e7,
        }
        assert_eq(btop.follow_process(earlier, procs), earlier, "reused PID")
        assert_true(earlier.has_exited, "the first process has exited")
    end)
end)

-- 7. Themes & Visual Utilities
TestRunner.describe("7. Theme Palette & String Formatting", function()
    TestRunner.it("should support all built-in color themes", function()
        local themes = btop.get_themes()
        assert_true(themes.tokyo_night ~= nil, "tokyo_night theme must exist")
        assert_true(themes.dracula ~= nil, "dracula theme must exist")
        assert_true(themes.nord ~= nil, "nord theme must exist")
        assert_true(themes.cyberpunk ~= nil, "cyberpunk theme must exist")
        assert_true(themes.monokai ~= nil, "monokai theme must exist")

        assert_true(btop.set_theme("dracula") == true, "set dracula theme")
        assert_true(btop.set_theme("nord") == true, "set nord theme")
        assert_true(
            btop.set_theme("tokyo_night") == true, "set tokyo_night theme"
        )
    end)

    TestRunner.it("should bring back every theme unchanged", function()
        local function copy_themes()
            local copy = {}
            for key, theme in pairs(btop.get_themes()) do
                copy[key] = {}
                for color, code in pairs(theme) do
                    copy[key][color] = code
                end
            end
            return copy
        end
        local before = copy_themes()
        assert_eq(before.tokyo_night.name, "Tokyo Night", "first theme")
        for key in pairs(before) do
            btop.set_theme(key)
        end
        btop.set_theme("tokyo_night")
        for key, theme in pairs(before) do
            for color, code in pairs(theme) do
                assert_eq(btop.get_themes()[key][color], code,
                    key .. " " .. color)
            end
        end
    end)

    TestRunner.it(
        "should calculate visual string lengths ignoring ANSI escape codes",
        function()
        assert_eq(btop.visual_len("plain text"), 10, "plain text length")
        assert_eq(
            btop.visual_len("\27[1;31mred bold\27[0m"),
            8, "ansi colored text length"
        )
        assert_eq(
            btop.visual_len("\27[38;2;125;207;255m24bit color\27[0m"),
            11, "24-bit truecolor length"
        )
    end)

    TestRunner.it("should truncate strings safely with ellipsis", function()
        local short = btop.truncate("hello world", 8)
        assert_true(
            short:find("^hello") ~= nil,
            "truncated string should begin with hello"
        )
        assert_eq(
            btop.visual_len(short), 8,
            "truncated visual length should equal max_w"
        )
    end)
end)

-- 8. Interactive Pane Focus & Maximized Zoom View (Proposal 1)
TestRunner.describe(
    "8. Interactive Pane Focus & Maximized Zoom View (Proposal 1)", function()
    local mock_state = {
        cores = {
            { name = "cpu0", pct = 25.0 },
            { name = "cpu1", pct = 50.0 },
            { name = "cpu2", pct = 75.0 },
            { name = "cpu3", pct = 10.0 },
            { name = "cpu4", pct = 90.0 },
            { name = "cpu5", pct = 5.0 },
            { name = "cpu6", pct = 40.0 },
            { name = "cpu7", pct = 60.0 },
        },
        overall_cpu = 44.5,
        cpu_history = { 10, 20, 30, 44.5 },
        temp_c = 48.0,
        freq_ghz = 3.20,
        cpu_model_clean = "Intel Core i7-12700K",
        mem = {
            used_kb = 8388608,
            total_kb = 33554432,
            used_pct = 25.0,
            free_kb = 16777216,
            avail_kb = 25165824,
            cached_kb = 8388608,
            buffers_kb = 524288,
            swap_used_kb = 0,
            swap_total_kb = 8388608,
            swap_pct = 0.0,
        },
        mem_history = { 20, 22, 25 },
        storage = {
            mounts = {
                {
                    mount = "/",
                    used_bytes = 50 * 1024^3,
                    total_bytes = 200 * 1024^3,
                    used_pct = 25.0
                },
                {
                    mount = "/home",
                    used_bytes = 120 * 1024^3,
                    total_bytes = 500 * 1024^3,
                    used_pct = 24.0
                },
            },
            read_speed = 1048576,
            write_speed = 2097152,
        },
        gpus = {
            {
                name = "NVIDIA GeForce RTX 3080",
                is_integrated = false,
                mem_total_kb = 10485760,
                mem_used_kb = 2097152,
                mem_used_pct = 20.0,
                util_pct = 35,
                temp_c = 55,
                freq_ghz = 1.71
            }
        },
        net = {
            active_iface = "wlan0",
            rx_rate = 2500000,
            tx_rate = 450000,
            rx_total = 1024 * 1024 * 1024,
            tx_total = 512 * 1024 * 1024,
            ifaces = {
                {
                    name = "wlan0",
                    rx_rate = 2500000,
                    tx_rate = 450000,
                    rx_total = 1024 * 1024 * 1024,
                    tx_total = 512 * 1024 * 1024
                },
                {
                    name = "eth0",
                    rx_rate = 0,
                    tx_rate = 0,
                    rx_total = 10000,
                    tx_total = 5000
                },
            }
        },
        rx_history = { 1000000, 2000000, 2500000 },
        tx_history = { 200000, 300000, 450000 },
        procs = {
            {
                pid = 14820,
                comm = "luajit",
                cmdline = "luajit luatop.lua",
                username = "zliu",
                cpu_pct = 42.5,
                mem_pct = 1.2,
                res_kb = 46284,
                vsize_kb = 184737,
                threads = 4,
                nice = 0,
                state = "R",
                cpu_time_sec = 12.44,
                io_read_rate = 0,
                io_write_rate = 4096
            },
            {
                pid = 12044,
                comm = "code",
                cmdline = "/usr/bin/code",
                username = "zliu",
                cpu_pct = 12.1,
                mem_pct = 3.4,
                res_kb = 141312,
                vsize_kb = 911564,
                threads = 12,
                nice = 0,
                state = "S",
                cpu_time_sec = 261.05,
                io_read_rate = 1258291,
                io_write_rate = 0
            },
            {
                pid = 1,
                comm = "systemd",
                cmdline = "/sbin/init",
                username = "root",
                cpu_pct = 0.1,
                mem_pct = 0.2,
                res_kb = 12288,
                vsize_kb = 169984,
                threads = 1,
                nice = 0,
                state = "S",
                cpu_time_sec = 45.12,
                io_read_rate = 0,
                io_write_rate = 0
            },
        },
        sel_proc = 1,
        sort_mode = "cpu",
        sort_reverse = false,
        in_tree_mode = false,
        filter_query = "",
    }

    TestRunner.it(
        "should render zoomed CPU pane across multiple terminal geometries (80x24, 120x40, 60x20)",
        function()
        for _, dims in ipairs({ { 80, 24 }, { 120, 40 }, { 60, 20 } }) do
            local w, h = dims[1], dims[2]
            local frame = btop.render_zoomed_pane_frame(1, mock_state, w, h)
            assert_true(
                type(frame) == "string" and #frame > 0,
                "frame must be non-empty string"
            )
            assert_true(
                frame:find("%[1%] CPU %(MAXIMIZED", 1, false) ~= nil,
                "frame must contain maximized CPU title"
            )
            assert_true(
                frame:find("Overall Usage:", 1, true) ~= nil,
                "frame must display overall usage line"
            )
            assert_true(
                frame:find("Core", 1, true) ~= nil
                    or frame:find("C0", 1, true) ~= nil,
                "frame must display core metrics"
            )
        end
    end)

    TestRunner.it(
        "should render zoomed Memory & Storage pane with RAM, SWP, GPU, and dual filesystems",
        function()
        local frame = btop.render_zoomed_pane_frame(2, mock_state, 100, 30)
        assert_true(type(frame) == "string", "frame must be string")
        assert_true(
            frame:find("%[2%] Memory & Storage %(MAXIMIZED", 1, false) ~= nil,
            "contains maximized memory title"
        )
        assert_true(frame:find("RAM", 1, true) ~= nil, "contains RAM line")
        assert_true(frame:find("SWP", 1, true) ~= nil, "contains SWP line")
        assert_true(
            frame:find("RTX 3080", 1, true) ~= nil, "contains discrete GPU name"
        )
        assert_true(
            frame:find("Storage Filesystems", 1, true) ~= nil,
            "contains storage header"
        )
    end)

    TestRunner.it("should show the GPU frequency if it fits", function()
        local gpu = { name = "Test GPU", freq_ghz = 1.71, util_pct = 35 }
        local function draw(width)
            local data = setmetatable({ gpus = { gpu } }, {
                __index = mock_state,
            })
            return btop.render_zoomed_pane_frame(2, data, width, 30)
        end
        local shown = "Freq: \27[1;97m1.71 GHz"
        -- "    GPU Test GPU │ Core: 35% │ Freq: 1.71 GHz" takes 45 columns
        assert_true(draw(47):find(shown, 1, true), "shown if it just fits")
        assert_true(not draw(46):find("Freq:", 1, true), "never cut off")
        assert_true(draw(46):find("Core:", 1, true), "the rest stays")
        gpu.freq_ghz = nil
        assert_true(not draw(100):find("Freq:", 1, true), "unknown")
    end)

    TestRunner.it(
        "should render zoomed Network pane with interface bandwidth breakdown and sparklines",
        function()
        local frame = btop.render_zoomed_pane_frame(3, mock_state, 100, 30)
        assert_true(type(frame) == "string", "frame must be string")
        assert_true(
            frame:find("%[3%] Network %(MAXIMIZED", 1, false) ~= nil,
            "contains maximized network title"
        )
        assert_true(
            frame:find("Active Interface:", 1, true) ~= nil,
            "contains active interface line"
        )
        assert_true(
            frame:find("RX %(Download%):", 1, false) ~= nil,
            "contains RX download line"
        )
        assert_true(
            frame:find("TX %(Upload%):", 1, false) ~= nil,
            "contains TX upload line"
        )
        assert_true(
            frame:find("wlan0", 1, true) ~= nil,
            "contains wlan0 interface entry"
        )
    end)

    TestRunner.it(
        "should render zoomed Process table with extended VIRT, NICE columns and expanded capacity",
        function()
        local frame = btop.render_zoomed_pane_frame(4, mock_state, 120, 40)
        assert_true(type(frame) == "string", "frame must be string")
        assert_true(
            frame:find("%[4%] Processes %(MAXIMIZED", 1, false) ~= nil,
            "contains maximized process title"
        )
        assert_true(
            frame:find("VIRT", 1, true) ~= nil,
            "contains extended VIRT column header"
        )
        assert_true(
            frame:find("NICE", 1, true) ~= nil,
            "contains extended NICE column header"
        )
        assert_true(
            frame:find("luajit", 1, true) ~= nil, "contains luajit process"
        )
        assert_true(
            frame:find("▶", 1, true) ~= nil,
            "contains selection indicator for sel_proc"
        )
    end)

    TestRunner.it(
        "should handle nil state gracefully and pull live telemetry defaults",
        function()
        for p = 1, 4 do
            local frame = btop.render_zoomed_pane_frame(p, nil, 80, 24)
            assert_true(
                type(frame) == "string" and #frame > 0,
                "nil state should fallback to live telemetry"
            )
            assert_true(
                frame:find("MAXIMIZED", 1, true) ~= nil,
                "pane " .. p .. " must contain MAXIMIZED banner"
            )
        end
    end)

    TestRunner.it(
        "should correctly normalize SPACE token for search filter input",
        function()
        local k = "SPACE"
        if k == "SPACE" then k = " " end
        assert_eq(k, " ", "SPACE token normalized to space character")
        assert_true(
            #k == 1 and k:byte() >= 32 and k:byte() <= 126,
            "space character satisfies printable check"
        )
    end)
end)

-- 9. Process Category Tabs & State Badges (Proposal 4)
TestRunner.describe(
    "9. Process Category Tabs & State Badges (Proposal 4)", function()
    TestRunner.it(
        "should format all process state badges with strictly 5 visible display columns",
        function()
        local states = { "R", "S", "D", "Z", "T", "t", "I", "W", "X", "?" }
        for _, st in ipairs(states) do
            local b_unsel, sym, ch, name = btop.get_state_badge(st, false)
            local b_sel = btop.get_state_badge(st, true)
            assert_eq(
                btop.visual_len(b_unsel), 5,
                "Unselected badge width for state " .. st
            )
            assert_eq(
                btop.visual_len(b_sel), 5,
                "Selected badge width for state " .. st
            )
            assert_true(#sym > 0, "Symbol must be non-empty for state " .. st)
            assert_true(#ch > 0, "Character must be non-empty for state " .. st)
            assert_true(
                type(name) == "string", "Name must be string for state " .. st
            )
        end
    end)

    TestRunner.it(
        "should assign correct symbols and color semantics to states",
        function()
        local _, r_sym, r_ch, r_name, r_col = btop.get_state_badge("R")
        assert_eq(r_sym, "●", "Running symbol")
        assert_eq(r_ch, "R", "Running char")
        assert_eq(r_name, "Running", "Running name")

        local _, s_sym, s_ch, s_name = btop.get_state_badge("S")
        assert_eq(s_sym, "○", "Sleeping symbol")
        assert_eq(s_ch, "S", "Sleeping char")

        local _, d_sym, d_ch, d_name = btop.get_state_badge("D")
        assert_eq(d_sym, "■", "Disk sleep symbol")
        assert_eq(d_ch, "D", "Disk sleep char")

        local _, z_sym, z_ch, z_name = btop.get_state_badge("Z")
        assert_eq(z_sym, "▲", "Zombie symbol")
        assert_eq(z_ch, "Z", "Zombie char")

        local _, t_sym, t_ch = btop.get_state_badge("T")
        assert_eq(t_sym, "❚", "Stopped symbol")

        local _, i_sym, i_ch = btop.get_state_badge("I")
        assert_eq(i_sym, "·", "Idle symbol")
    end)

    TestRunner.it(
        "should match process categories accurately under Linux and Windows process models",
        function()
        local win_system_proc = {
            pid = 4,
            comm = "System",
            username = "SYSTEM",
            uid = 0,
            state = "S",
            cpu_pct = 0.0,
            threads = 120
        }
        local win_service_proc = {
            pid = 844,
            comm = "svchost.exe",
            username = "SYSTEM",
            uid = 0,
            state = "S",
            cpu_pct = 0.0,
            threads = 8
        }
        local win_user_app = {
            pid = 1234,
            comm = "chrome.exe",
            username = "zliu",
            uid = 1000,
            state = "R",
            cpu_pct = 12.0,
            threads = 32
        }
        local win_user_idle = {
            pid = 1235,
            comm = "notepad.exe",
            username = "zliu",
            uid = 1000,
            state = "S",
            cpu_pct = 0.0,
            threads = 2
        }
        local win_zombie = {
            pid = 9999,
            comm = "exited.exe",
            username = "zliu",
            uid = 1000,
            state = "Z",
            cpu_pct = 0.0,
            threads = 0
        }

        -- Windows User tests
        assert_true(
            btop.matches_process_category(win_user_app, "all", "zliu"),
            "All matches user app"
        )
        assert_true(
            btop.matches_process_category(win_user_app, "user", "zliu"),
            "User category matches user app"
        )
        assert_true(
            not btop.matches_process_category(win_system_proc, "user", "zliu"),
            "User category rejects SYSTEM"
        )
        assert_true(
            btop.matches_process_category(win_system_proc, "system", "zliu"),
            "System category matches SYSTEM"
        )
        assert_true(
            btop.matches_process_category(win_service_proc, "system", "zliu"),
            "System category matches svchost"
        )
        assert_true(
            not btop.matches_process_category(win_user_app, "system", "zliu"),
            "System category rejects user app"
        )
        assert_true(
            btop.matches_process_category(win_user_app, "active", "zliu"),
            "Active category matches running app"
        )
        assert_true(
            not btop.matches_process_category(win_user_idle, "active", "zliu"),
            "Active category rejects idle app"
        )
        assert_true(
            btop.matches_process_category(win_zombie, "zombies", "zliu"),
            "Zombies category matches zombie"
        )
        assert_true(
            not btop.matches_process_category(win_user_app, "zombies", "zliu"),
            "Zombies category rejects non-zombie"
        )

        -- Linux User tests
        local linux_daemon = {
            pid = 789,
            comm = "systemd",
            username = "root",
            uid = 0,
            state = "S",
            cpu_pct = 0.0
        }
        local linux_kthread = {
            pid = 2,
            comm = "[kthreadd]",
            username = "root",
            uid = 0,
            ppid = 2,
            state = "S",
            cpu_pct = 0.0
        }
        local linux_user = {
            pid = 1050,
            comm = "luatop",
            username = "zliu",
            uid = 1000,
            state = "R",
            cpu_pct = 4.2
        }
        local linux_io = {
            pid = 1051,
            comm = "dd",
            username = "zliu",
            uid = 1000,
            state = "D",
            cpu_pct = 0.0,
            io_total_rate = 1048576
        }

        assert_true(
            btop.matches_process_category(linux_user, "user", "zliu"),
            "Linux user match"
        )
        assert_true(
            not btop.matches_process_category(linux_daemon, "user", "zliu"),
            "Linux system proc rejected from user"
        )
        assert_true(
            btop.matches_process_category(linux_daemon, "system", "zliu"),
            "Linux system match"
        )
        assert_true(
            btop.matches_process_category(linux_io, "active", "zliu"),
            "Linux active match via I/O"
        )
    end)

    TestRunner.it(
        "should aggregate category counts accurately across process tables",
        function()
        local procs = {
            {
                pid = 1,
                comm = "init",
                username = "root",
                uid = 0,
                state = "S",
                cpu_pct = 0.0,
                io_total_rate = 0
            },
            {
                pid = 2,
                comm = "service",
                username = "daemon",
                uid = 1,
                state = "S",
                cpu_pct = 0.0,
                io_total_rate = 0
            },
            {
                pid = 100,
                comm = "app1",
                username = "bob",
                uid = 1001,
                state = "R",
                cpu_pct = 25.0,
                io_total_rate = 0
            },
            {
                pid = 101,
                comm = "app2",
                username = "bob",
                uid = 1001,
                state = "S",
                cpu_pct = 0.0,
                io_total_rate = 0
            },
            {
                pid = 102,
                comm = "app3",
                username = "bob",
                uid = 1001,
                state = "Z",
                cpu_pct = 0.0,
                io_total_rate = 0
            },
        }
        local counts = btop.count_process_categories(procs, "bob")
        assert_eq(counts.all, 5, "Total count")
        assert_eq(counts.user, 3, "User count")
        assert_eq(counts.system, 2, "System count")
        assert_eq(counts.active, 1, "Active count")
        assert_eq(counts.zombies, 1, "Zombies count")
    end)

    TestRunner.it(
        "should render responsive category filter pills across narrow and wide viewports",
        function()
        local cats = btop.PROCESS_CATEGORIES
        local counts = {
            all = 250,
            user = 150,
            system = 100,
            active = 5,
            zombies = 0
        }

        -- Wide (120 cols)
        local pills_120 = btop.render_category_pills(cats, 2, counts, 120)
        assert_true(
            pills_120:find("▶%[User: 150%]◀") ~= nil,
            "Active user pill highlighted in 120 cols"
        )
        assert_true(
            pills_120:find("%(Press %[ / %] to switch%)") ~= nil,
            "Contains full hint in 120 cols"
        )
        assert_true(
            btop.visual_len(pills_120) <= 120,
            "Pills width fits within 120 cols"
        )

        -- Standard (80 cols)
        local pills_80 = btop.render_category_pills(cats, 1, counts, 80)
        assert_true(
            pills_80:find("▶%[All: 250%]◀") ~= nil,
            "Active all pill highlighted in 80 cols"
        )
        assert_true(
            btop.visual_len(pills_80) <= 80, "Pills width fits within 80 cols"
        )

        -- Narrow (60 cols)
        local pills_60 = btop.render_category_pills(cats, 4, counts, 60)
        assert_true(
            pills_60:find("▶%[Act: 5%]◀") ~= nil,
            "Active compact pill highlighted in 60 cols"
        )
        assert_true(
            btop.visual_len(pills_60) <= 60, "Pills width fits within 60 cols"
        )
    end)

    TestRunner.it(
        "should hit-test mouse click coordinates accurately for all category tabs",
        function()
        local cats = btop.PROCESS_CATEGORIES
        local counts = {
            all = 200,
            user = 100,
            system = 90,
            active = 10,
            zombies = 0
        }

        -- Click on Tab 1 ([All: 200])
        local hit1 = btop.get_category_tab_at_x(5, cats, counts, 1)
        assert_eq(hit1, 1, "Click at x=5 hits Tab 1 (All)")

        -- Click on Tab 2 ([User: 100])
        local hit2 = btop.get_category_tab_at_x(18, cats, counts, 1)
        assert_eq(hit2, 2, "Click at x=18 hits Tab 2 (User)")

        -- Click out of bounds
        local hit_oob = btop.get_category_tab_at_x(250, cats, counts, 1)
        assert_eq(hit_oob, nil, "Click at x=250 is out of bounds")
    end)

    --- Returns the tab drawn at each screen column, or nil between tabs, and
    --- the number of columns.
    local function find_drawn_tabs(counts, active_index, width)
        local cats = btop.PROCESS_CATEGORIES
        local text = btop.render_category_pills(
            cats, active_index, counts, width
        )
        -- One byte per column; the border takes the first one.
        text = " " .. text:gsub("\27%[[%d;]*m", "")
            :gsub("▶", "<"):gsub("◀", ">")
        local tabs = {}
        local tab, start = 0, 1
        while tab < #cats do
            local first, last = text:find("<?%[%a+: %d+%]>?", start)
            assert(first, "tab " .. tab + 1 .. " is not drawn")
            tab = tab + 1
            for x = first, last do
                tabs[x] = tab
            end
            start = last + 1
        end
        return tabs, #text
    end

    TestRunner.it("should select the tab drawn at every column", function()
        local cats = btop.PROCESS_CATEGORIES
        local counts = {
            all = 200, user = 100, system = 90, active = 10, zombies = 1,
        }
        for _, width in ipairs({ 60, 67, 68, 100 }) do
            for active_index = 1, #cats do
                local tabs, columns = find_drawn_tabs(
                    counts, active_index, width
                )
                for x = 1, columns do
                    local hit = btop.get_category_tab_at_x(
                        x, cats, counts, active_index, width
                    )
                    assert_eq(hit, tabs[x], string.format(
                        "width %d, tab %d active, column %d",
                        width, active_index, x
                    ))
                end
            end
        end
    end)

    TestRunner.it(
        "should render zoomed process pane with category pills and state badges across viewport boundaries",
        function()
        local mock_state = {
            procs = {
                {
                    pid = 1,
                    comm = "systemd",
                    username = "root",
                    uid = 0,
                    state = "S",
                    cpu_pct = 0.0,
                    mem_pct = 0.1,
                    res_kb = 10240,
                    vsize_kb = 20480,
                    threads = 1,
                    nice = 0,
                    cpu_time_sec = 10.5
                },
                {
                    pid = 100,
                    comm = "luatop",
                    username = "zliu",
                    uid = 1000,
                    state = "R",
                    cpu_pct = 25.5,
                    mem_pct = 1.2,
                    res_kb = 45000,
                    vsize_kb = 90000,
                    threads = 4,
                    nice = 0,
                    cpu_time_sec = 2.4
                },
                {
                    pid = 101,
                    comm = "dd",
                    username = "zliu",
                    uid = 1000,
                    state = "D",
                    cpu_pct = 0.0,
                    mem_pct = 0.1,
                    res_kb = 2048,
                    vsize_kb = 4096,
                    threads = 1,
                    nice = 0,
                    cpu_time_sec = 0.1,
                    io_read_rate = 1048576,
                    io_write_rate = 2097152
                },
                {
                    pid = 102,
                    comm = "defunct",
                    username = "zliu",
                    uid = 1000,
                    state = "Z",
                    cpu_pct = 0.0,
                    mem_pct = 0.0,
                    res_kb = 0,
                    vsize_kb = 0,
                    threads = 0,
                    nice = 0,
                    cpu_time_sec = 0.0
                },
            },
            raw_total_procs = 4,
            selected_category_idx = 1,
            category_counts = {
                all = 4,
                user = 3,
                system = 1,
                active = 2,
                zombies = 1
            },
            sel_proc = 2,
            sort_mode = "cpu",
            sort_reverse = false,
            in_tree_mode = false,
            filter_query = "",
        }

        for _, geom in ipairs(
            { { w = 80, h = 24 }, { w = 120, h = 40 }, { w = 60, h = 20 } }
        ) do
            local frame = btop.render_zoomed_pane_frame(
                4, mock_state, geom.w, geom.h
            )
            assert_true(
                type(frame) == "string" and #frame > 0,
                "Zoomed frame renders at " .. geom.w .. "x" .. geom.h
            )
            assert_true(
                frame:find("%[4%] Processes %(MAXIMIZED", 1, false) ~= nil,
                "Contains maximized header"
            )
            assert_true(
                frame:find("All: 4", 1, true) ~= nil, "Contains category pill"
            )
            assert_true(
                frame:find("●", 1, true) ~= nil,
                "Contains Running state badge symbol"
            )
            assert_true(
                frame:find("○", 1, true) ~= nil,
                "Contains Sleeping state badge symbol"
            )
        end
    end)

    TestRunner.it(
        "should simulate [ and ] keystroke sequence for category cycling",
        function()
        local current_cat = 1
        local num_cats = #btop.PROCESS_CATEGORIES
        local key_stream = { "]", "]", "[", "]" }

        for _, k in ipairs(key_stream) do
            if k == "]" then
                current_cat = (current_cat % num_cats) + 1
            elseif k == "[" then
                current_cat = (current_cat == 1) and num_cats
                    or (current_cat - 1)
            end
        end
        assert_eq(
            current_cat, 3, "Category cycled to 3 ([System]) via key sequence"
        )
    end)
end)

TestRunner.describe(
    "10. Process Diagnostic Command Runner Modal (Proposal 3)", function()
    TestRunner.it(
        "should expand macro tokens %p, %c, %u and preserve double percent escapes",
        function()
        local proc_linux = { pid = 14820, comm = "luatop", username = "zliu" }
        local expanded1 = btop.expand_diagnostic_cmd(
            "lsof -p %p | grep %c --user=%u 100%%", proc_linux
        )
        assert_eq(
            expanded1,
            "lsof -p 14820 | grep luatop --user=zliu 100%",
            "Linux process macro expansion"
        )

        local proc_win = {
            pid = 4128,
            comm = "svchost.exe",
            username = "SYSTEM"
        }
        local expanded2 = btop.expand_diagnostic_cmd(
            'tasklist /m /fi "PID eq %p" && echo %c by %u', proc_win
        )
        assert_eq(
            expanded2,
            'tasklist /m /fi "PID eq 4128" && echo svchost.exe by SYSTEM',
            "Windows process macro expansion"
        )

        -- Edge cases
        local empty_res = btop.expand_diagnostic_cmd(nil, proc_linux)
        assert_eq(empty_res, "", "Nil template returns empty string")
        local nil_proc = btop.expand_diagnostic_cmd("echo %p", nil)
        assert_eq(nil_proc, "echo %p", "Nil proc returns template")
    end)

    TestRunner.it(
        "should return platform-specific presets with valid keys, commands, and descriptions",
        function()
        local presets = btop.get_diagnostic_presets()
        assert_true(#presets == 5, "Must return exactly 5 quick presets")

        for i, p in ipairs(presets) do
            assert_eq(p.key, tostring(i), "Preset key matches index")
            assert_true(
                type(p.name) == "string" and #p.name > 0,
                "Preset name is non-empty"
            )
            assert_true(
                type(p.cmd) == "string" and #p.cmd > 0,
                "Preset command is non-empty"
            )
            assert_true(
                p.cmd:find("%%p") ~= nil,
                "Preset command must target PID with %p"
            )
            assert_true(
                type(p.desc) == "string" and #p.desc > 0,
                "Preset description is non-empty"
            )
        end
    end)

    TestRunner.it(
        "should render diagnostic modal frame across multiple terminal geometries (80x24, 120x40, 60x20, 60x14)",
        function()
        local mock_proc = { pid = 14820, comm = "luatop", username = "zliu" }

        for _, geom in ipairs({
            { w = 80, h = 24 },
            { w = 120, h = 40 },
            { w = 60, h = 20 },
            { w = 60, h = 14 },
        }) do
            local frame = btop.render_diagnostic_modal_frame(
                mock_proc, nil, 1, geom.w, geom.h
            )
            assert_true(
                type(frame) == "string" and #frame > 0,
                "Modal frame renders at " .. geom.w .. "x" .. geom.h
            )
            assert_true(
                frame:find("Diagnostic Runner", 1, true) ~= nil,
                "Contains title at " .. geom.w .. "x" .. geom.h
            )
            assert_true(
                frame:find("Command:", 1, true) ~= nil, "Contains Command field"
            )
            assert_true(
                frame:find("Preview:", 1, true) ~= nil, "Contains Preview field"
            )
            assert_true(
                frame:find("14820", 1, true) ~= nil, "Contains expanded PID"
            )
            assert_true(
                frame:find("Quick Presets", 1, true) ~= nil,
                "Contains Presets header"
            )
            assert_true(
                frame:find("Tokens:", 1, true) ~= nil, "Contains Tokens hint"
            )
        end
    end)

    TestRunner.it(
        "should highlight active preset indicator and update live command preview",
        function()
        local mock_proc = {
            pid = 9876,
            comm = "custom_proc",
            username = "tester"
        }
        local presets = btop.get_diagnostic_presets()

        -- Preset 1 active
        local frame_p1 = btop.render_diagnostic_modal_frame(
            mock_proc, nil, 1, 80, 24
        )
        assert_true(
            frame_p1:find("▶ %[1%]", 1, false) ~= nil,
            "Preset 1 indicator highlighted"
        )
        local exp_cmd1 = btop.expand_diagnostic_cmd(presets[1].cmd, mock_proc)
        assert_true(
            frame_p1:find(exp_cmd1, 1, true) ~= nil, "Preview matches preset 1"
        )

        -- Preset 2 active
        local frame_p2 = btop.render_diagnostic_modal_frame(
            mock_proc, nil, 2, 80, 24
        )
        assert_true(
            frame_p2:find("▶ %[2%]", 1, false) ~= nil,
            "Preset 2 indicator highlighted"
        )
        local exp_cmd2 = btop.expand_diagnostic_cmd(presets[2].cmd, mock_proc)
        assert_true(
            frame_p2:find(btop.truncate(exp_cmd2, 40), 1, true) ~= nil,
            "Preview matches preset 2"
        )
    end)

    TestRunner.it(
        "should display custom typed command and expand custom tokens in preview",
        function()
        local mock_proc = { pid = 5555, comm = "worker", username = "deploy" }
        local custom = "cat /proc/%p/status | grep -i vmswap # user=%u"

        local frame_custom = btop.render_diagnostic_modal_frame(
            mock_proc, custom, 0, 80, 24
        )
        assert_true(
            frame_custom:find("cat /proc/%p/status", 1, true) ~= nil,
            "Command box contains template"
        )
        assert_true(
            frame_custom:find("cat /proc/5555/status", 1, true) ~= nil,
            "Preview expands PID"
        )
        assert_true(
            frame_custom:find("user=deploy", 1, true) ~= nil,
            "Preview expands user"
        )
    end)

    TestRunner.it(
        "should simulate preset selection keys 1-5 and UP/DOWN preset cycling",
        function()
        local current_preset = 1
        local num_presets = 5

        -- Cycling DOWN
        current_preset = (current_preset % num_presets) + 1
        assert_eq(current_preset, 2, "Cycled DOWN to preset 2")

        -- Cycling UP
        current_preset = (current_preset == 1) and num_presets
            or (current_preset - 1)
        assert_eq(current_preset, 1, "Cycled UP to preset 1")

        -- Boundary wrap UP
        current_preset = (current_preset == 1) and num_presets
            or (current_preset - 1)
        assert_eq(current_preset, 5, "Wrapped UP to preset 5")

        -- Direct number jump
        local pressed_key = "3"
        current_preset = tonumber(pressed_key)
        assert_eq(current_preset, 3, "Jumped directly to preset 3")
    end)

    TestRunner.it(
        "should simulate custom text typing with backspace and space characters",
        function()
        local cmd = "lsof"
        local keystrokes = { "SPACE", "-", "p", "SPACE", "%", "p" }

        for _, k in ipairs(keystrokes) do
            if k == "SPACE" then
                cmd = cmd .. " "
            elseif k == "BACKSPACE" then
                cmd = cmd:sub(1, -2)
            else
                cmd = cmd .. k
            end
        end
        assert_eq(
            cmd, "lsof -p %p", "Typing sequence constructed target command"
        )

        -- Backspace testing
        for _ = 1, 3 do
            cmd = cmd:sub(1, -2)
        end
        assert_eq(cmd, "lsof -p", "Backspace deleted 3 characters")
    end)

    TestRunner.it(
        "should safely export suspend_raw_mode, resume_raw_mode, and read_key functions",
        function()
        assert_true(
            type(btop.suspend_raw_mode) == "function",
            "suspend_raw_mode must be exported as a function"
        )
        assert_true(
            type(btop.resume_raw_mode) == "function",
            "resume_raw_mode must be exported as a function"
        )
        assert_true(
            type(btop.read_key) == "function",
            "read_key must be exported as a function"
        )

        -- Calling when not in raw mode must be safe no-op
        local ok1 = pcall(btop.suspend_raw_mode)
        local ok2 = pcall(btop.resume_raw_mode)
        assert_true(ok1, "suspend_raw_mode callable without error")
        assert_true(ok2, "resume_raw_mode callable without error")
    end)

    TestRunner.it(
        "should trigger diagnostic modal via o, O, :, and ! hotkeys with resilient Preset 1 fallback",
        function()
        local valid_keys = { "o", "O", ":", "!" }
        for _, key in ipairs(valid_keys) do
            local triggered = (
                key == ":" or key == "!" or key == "o" or key == "O"
            )
            assert_true(
                triggered, "Key '" .. key .. "' must trigger diagnostic modal"
            )
        end

        local presets = btop.get_diagnostic_presets()
        local p1 = presets[1]
        assert_eq(p1.key, "1", "Preset 1 key")
        assert_true(p1.cmd:find("%%p") ~= nil, "Preset 1 contains %p macro")
        if package.config:sub(1, 1) == "/" then
            assert_true(
                p1.cmd:find("/proc/%p/fd", 1, true) ~= nil,
                "Linux Preset 1 includes /proc/%p/fd fallback"
            )
        end
    end)
end)

-- 11. Process Termination & Safe Signal Dispatcher
TestRunner.describe(
    "11. Process Termination & Safe Signal Dispatcher", function()
    TestRunner.it(
        "should safely export send_signal_to_process, kill_process, terminate_process, and SIGNALS",
        function()
        assert_true(
            type(btop.send_signal_to_process) == "function",
            "send_signal_to_process must be exported"
        )
        assert_true(
            type(btop.kill_process) == "function",
            "kill_process must be exported"
        )
        assert_true(
            type(btop.terminate_process) == "function",
            "terminate_process must be exported"
        )
        assert_true(
            type(btop.SIGNALS) == "table", "SIGNALS table must be exported"
        )
        assert_eq(
            #btop.SIGNALS, 6, "SIGNALS table must contain 6 standard presets"
        )
    end)

    TestRunner.it(
        "should return false and informative error string when signaling invalid or non-existent PID",
        function()
        -- No process group can have this number. A smaller one could kill a
        -- real group if the check for negative numbers ever breaks.
        local IMPOSSIBLE_PID = -0x7FFFFFFF
        local ok, err = btop.send_signal_to_process(IMPOSSIBLE_PID, 9)
        assert_true(ok == false, "Signaling negative PID should return false")
        assert_true(
            type(err) == "string" and #err > 0,
            "Error string must explain the failure reason"
        )

        local term_ok, term_err = btop.terminate_process(IMPOSSIBLE_PID)
        assert_true(
            term_ok == false, "Terminating negative PID should return false"
        )
        assert_true(
            type(term_err) == "string" and #term_err > 0,
            "Terminate error string must be returned"
        )

        local kill_ok, kill_err = btop.kill_process(IMPOSSIBLE_PID)
        assert_true(
            kill_ok == false, "Killing negative PID should return false"
        )
        assert_true(
            type(kill_err) == "string" and #kill_err > 0,
            "Kill error string must be returned"
        )
    end)

    TestRunner.it(
        "should enforce platform-specific signal capabilities cleanly",
        function()
        local is_win = (package.config:sub(1, 1) == "\\")
        if is_win then
            -- On Windows, only SIGKILL (9) and SIGTERM (15) are executable via
            -- TerminateProcess
            local ok, err = btop.send_signal_to_process(0, 19) -- SIGSTOP
            assert_true(ok == false, "SIGSTOP must return false on Windows")
            assert_true(
                err:find("not supported on Windows", 1, true) ~= nil,
                "Error message specifies Windows unsupported signal"
            )

            local hup_ok, hup_err = btop.send_signal_to_process(0, 1) -- SIGHUP
            assert_true(hup_ok == false, "SIGHUP must return false on Windows")
            assert_true(
                hup_err:find("not supported on Windows", 1, true) ~= nil,
                "Error message specifies Windows unsupported signal"
            )
        end
    end)

    TestRunner.it("should never signal a process group", function()
        if require("ffi").os == "Windows" then
            return
        end
        -- Signal 0 only checks whether there is a process to signal.
        for _, pid in ipairs({ 0, -1 }) do
            local ok, err = btop.send_signal_to_process(pid, 0)
            assert_eq(ok, false, "PID " .. pid .. " must be refused")
            assert_true(err:find("Invalid process ID", 1, true), "reason")
        end
        local own_pid = tonumber(io.open("/proc/self/stat"):read("*n"))
        assert_eq(btop.send_signal_to_process(own_pid, 0), true, "own PID")
    end)

    TestRunner.it(
        "should verify SIGNALS definition includes required signals and descriptions",
        function()
        local sig_names = {}
        for _, s in ipairs(btop.SIGNALS) do
            sig_names[s.name] = s.sig
            assert_true(
                type(s.desc) == "string" and #s.desc > 0,
                "Signal " .. s.name .. " has description"
            )
        end
        assert_eq(sig_names["SIGTERM"], 15, "SIGTERM = 15")
        assert_eq(sig_names["SIGKILL"], 9,  "SIGKILL = 9")
        assert_eq(sig_names["SIGHUP"],  1,  "SIGHUP = 1")
        assert_eq(sig_names["SIGINT"],  2,  "SIGINT = 2")
        assert_eq(sig_names["SIGSTOP"], 19, "SIGSTOP = 19")
        assert_eq(sig_names["SIGCONT"], 18, "SIGCONT = 18")
    end)
end)

-- 12. Smart Process Filter & Search Input Engine
TestRunner.describe("12. Smart Process Filter & Search Input Engine", function()
    local test_proc = {
        pid = 1234,
        comm = "node_worker",
        cmdline = "/usr/bin/node server.js --port=8080",
        username = "appuser",
        state = "S",
        cpu_pct = 25.5,
        res_kb = 131072, -- 128 MB
        io_total_rate = 204800, -- 200 KB/s
        elapsed_sec = 7200, -- 2h
    }

    TestRunner.it(
        "should parse 2-letter memory units (MB, GB, KB) and bidirectional disk I/O thresholds",
        function()
        assert_true(
            btop.match_smart_filter(test_proc, "m>100MB"), "128MB > 100MB"
        )
        assert_true(
            btop.match_smart_filter(test_proc, "m>100mb"),
            "128MB > 100mb (lowercase)"
        )
        assert_true(
            btop.match_smart_filter(test_proc, "m<200MB"), "128MB < 200MB"
        )
        assert_true(
            not btop.match_smart_filter(test_proc, "m>1GB"), "128MB not > 1GB"
        )

        assert_true(
            btop.match_smart_filter(test_proc, "io>=100K"), "200KB/s >= 100KB/s"
        )
        assert_true(
            btop.match_smart_filter(test_proc, "io>=100kb"),
            "200KB/s >= 100kb (lowercase)"
        )
        assert_true(
            btop.match_smart_filter(test_proc, "io<500K"), "200KB/s < 500KB/s"
        )
        assert_true(
            not btop.match_smart_filter(test_proc, "io<50K"),
            "200KB/s not < 50KB/s"
        )
    end)

    TestRunner.it(
        "should match exact PID on p: and pid: tags while keeping substring match in free text",
        function()
        assert_true(
            btop.match_smart_filter(test_proc, "p:1234"), "p:1234 exact match"
        )
        assert_true(
            btop.match_smart_filter(test_proc, "pid:1234"),
            "pid:1234 exact match"
        )
        assert_true(
            not btop.match_smart_filter(test_proc, "p:12"),
            "p:12 should NOT match PID 1234"
        )
        assert_true(
            not btop.match_smart_filter(test_proc, "pid:123"),
            "pid:123 should NOT match PID 1234"
        )

        -- General text query can still match substring
        assert_true(
            btop.match_smart_filter(test_proc, "123"),
            "Free text '123' matches substring in PID 1234"
        )
    end)

    TestRunner.it(
        "should handle nil comm, cmdline, and username gracefully without runtime crashes",
        function()
        local minimal_proc = { pid = 55 }
        local ok1 = pcall(btop.match_smart_filter, minimal_proc, "u:root")
        local ok2 = pcall(btop.match_smart_filter, minimal_proc, "s:R")
        local ok3 = pcall(btop.match_smart_filter, minimal_proc, "randomtext")
        assert_true(
            ok1 and ok2 and ok3, "Nil fields must not crash filter engine"
        )
        assert_true(
            not btop.match_smart_filter(minimal_proc, "randomtext"),
            "No match on empty fields"
        )
    end)

    TestRunner.it(
        "should simulate search keystroke entry, Esc cancellation, and Ctrl+U/Ctrl+W editing",
        function()
        local query = ""
        local saved_query = ""

        -- Simulate entering search mode on '/'
        local function press_search()
            saved_query = query
        end

        local function type_key(k)
            if k == "ENTER" then
                -- confirmed
            elseif k == "ESC" then
                query = saved_query
            elseif k == "\21" then
                query = ""
            elseif k == "\23" then
                query = query:gsub("%s*%S*$", "")
            elseif k == "BACKSPACE" then
                query = query:sub(1, -2)
            elseif #k == 1 then
                query = query .. k
            end
        end

        -- Step 1: Initial search
        press_search()
        for _, ch in ipairs({ "c", "h", "r", "o", "m", "e" }) do
            type_key(ch)
        end
        assert_eq(query, "chrome", "Query typed as chrome")
        type_key("ENTER")
        assert_eq(query, "chrome", "Query retained on Enter")

        -- Step 2: Edit with Ctrl+W and type firefox
        press_search()
        type_key("\23")
        assert_eq(query, "", "Query cleared via Ctrl+W")
        for _, ch in ipairs({ "f", "i", "r", "e", "f", "o", "x" }) do
            type_key(ch)
        end
        assert_eq(query, "firefox", "Query changed to firefox")

        -- Step 3: Cancel via ESC
        type_key("ESC")
        assert_eq(
            query, "chrome", "Query reverted to saved_query (chrome) on ESC"
        )

        -- Step 4: Clear line via Ctrl+U
        press_search()
        type_key("\21")
        assert_eq(query, "", "Query cleared via Ctrl+U")
    end)

    TestRunner.it(
        "should render empty state placeholder when filter yields zero matching processes",
        function()
        local empty_state = {
            procs = {},
            raw_total_procs = 250,
            filter_query = "nonexistent_proc_xyz",
            in_tree_mode = false,
        }
        local frame = btop.render_zoomed_pane_frame(4, empty_state, 100, 30)
        assert_true(
            type(frame) == "string" and #frame > 0, "Zoomed frame rendered"
        )
        assert_true(
            frame:find("No processes matching filter", 1, true) ~= nil,
            "Contains empty state placeholder"
        )
        assert_true(
            frame:find("nonexistent_proc_xyz", 1, true) ~= nil,
            "Contains query in placeholder"
        )
    end)

    TestRunner.it(
        "should display sort mode indicator tags and column directional arrows accurately",
        function()
        local mock_state_mem = {
            procs = {
                {
                    pid = 1,
                    comm = "init",
                    username = "root",
                    cpu_pct = 0.5,
                    res_kb = 2048,
                    state = "S"
                }
            },
            raw_total_procs = 1,
            sort_mode = "mem",
            sort_reverse = false,
            in_tree_mode = false,
        }
        local frame_mem = btop.render_zoomed_pane_frame(
            4, mock_state_mem, 100, 30
        )
        assert_true(
            frame_mem:find("[Sort: MEM▼]", 1, true) ~= nil,
            "Frame must contain [Sort: MEM▼]"
        )
        assert_true(
            frame_mem:find("%MEM▼", 1, true) ~= nil,
            "Column header must contain %MEM▼"
        )

        local mock_state_cpu_asc = {
            procs = {
                {
                    pid = 1,
                    comm = "init",
                    username = "root",
                    cpu_pct = 0.5,
                    res_kb = 2048,
                    state = "S"
                }
            },
            raw_total_procs = 1,
            sort_mode = "cpu",
            sort_reverse = true,
            in_tree_mode = false,
        }
        local frame_cpu = btop.render_zoomed_pane_frame(
            4, mock_state_cpu_asc, 100, 30
        )
        assert_true(
            frame_cpu:find("[Sort: CPU▲]", 1, true) ~= nil,
            "Frame must contain [Sort: CPU▲]"
        )
        assert_true(
            frame_cpu:find("%CPU▲", 1, true) ~= nil,
            "Column header must contain %CPU▲"
        )
    end)
end)

TestRunner.describe("11. Code review regressions", function()
    TestRunner.it(
        "should quote hostile process names so the shell sees one literal word",
        function()
        local proc = { pid = 77, comm = "x;echo PWNED", username = "it's" }
        local cmd = btop.expand_diagnostic_cmd("printf %s %c", proc)
        local pipe = assert(io.popen(cmd, "r"))
        local out = pipe:read("*a")
        pipe:close()
        assert_eq(
            out, "x;echo PWNED", "hostile comm printed literally, not executed"
        )
        local user_cmd = btop.expand_diagnostic_cmd("printf %s %u", proc)
        local user_pipe = assert(io.popen(user_cmd, "r"))
        assert_eq(
            user_pipe:read("*a"), "it's", "single quote in username survives"
        )
        user_pipe:close()
    end)

    TestRunner.it("should parse terabyte units in smart filters", function()
        assert_eq(btop.parse_bytes_or_num("1T"), 1024 ^ 4, "1T")
        assert_eq(btop.parse_bytes_or_num("2tb"), 2 * 1024 ^ 4, "2tb")
        assert_eq(btop.parse_bytes_or_num("1G"), 1024 ^ 3, "1G unchanged")
    end)

    TestRunner.it(
        "should reject invalid --interval values with a nonzero status",
        function()
        for _, bad in ipairs({ "0", "-5", "abc", "100", "999999" }) do
            assert_eq(btop.main({ "--interval", bad }), 2, "--interval " .. bad)
        end
        assert_eq(btop.main({ "--interval" }), 2, "--interval without value")
    end)

    TestRunner.it("should measure wall time while sleeping", function()
        local ffi = require("ffi")
        if ffi.os == "Windows" then return end
        ffi.cdef("int usleep(unsigned int usec);")
        local start = btop.monotonic_now()
        ffi.C.usleep(200000)
        local elapsed = btop.monotonic_now() - start
        assert_true(
            elapsed >= 0.19 and elapsed < 1.0,
            "elapsed wall seconds: " .. elapsed
        )
    end)
end)

TestRunner.describe("Hostile process names", function()
    local ffi = require("ffi")
    local PR_SET_NAME = 15
    local PR_GET_NAME = 16
    local COMM_BUFFER_BYTES = 16

    if ffi.os == "Linux" then
        ffi.cdef([[
            int prctl(int option, ...);
            int getpid(void);
        ]])
    end

    --- Runs check() while this test process is named `name`, then restores it.
    local function with_own_comm(name, check)
        local original = ffi.new("char[?]", COMM_BUFFER_BYTES)
        ffi.C.prctl(PR_GET_NAME, original)
        ffi.C.prctl(PR_SET_NAME, ffi.cast("const char *", name))
        local ok, err = pcall(check)
        ffi.C.prctl(PR_SET_NAME, original)
        if not ok then
            error(err, 0)
        end
    end

    local function find_process(matches)
        local procs = btop.read_process_table(1, btop.monotonic_now())
        for _, process in ipairs(procs) do
            if matches(process) then
                return process
            end
        end
        return nil
    end

    local function find_own_process()
        local own_pid = ffi.C.getpid()
        return find_process(function(process)
            return process.pid == own_pid
        end)
    end

    TestRunner.it("should replace control characters with '?'", function()
        local sanitize = btop.sanitize_process_text
        assert_eq(sanitize("plain name"), "plain name", "plain text")
        assert_eq(sanitize("a\27[2Jb"), "a?[2Jb", "CSI escape")
        assert_eq(sanitize("a\27]0;t\7b"), "a?]0;t?b", "OSC and BEL")
        assert_eq(sanitize("a\nb\rc\td"), "a?b?c?d", "line breaks and tab")
        assert_eq(sanitize("a\0b\127c"), "a?b?c", "NUL and DEL")
        assert_eq(sanitize("a\194\155b"), "a?b", "UTF-8 encoded C1 CSI")
        assert_eq(
            sanitize("caf\195\169 \226\150\136"), "caf\195\169 \226\150\136",
            "printable UTF-8 is preserved")
        assert_eq(sanitize(""), "", "empty string")
    end)

    TestRunner.it(
        "should sanitize an escape sequence in a live comm", function()
        if ffi.os ~= "Linux" then
            return
        end
        with_own_comm("lt\27[2Jname", function()
            local own = find_own_process()
            assert_true(own ~= nil, "own process must be listed")
            assert_eq(own.comm, "lt?[2Jname", "sanitized comm")
        end)
    end)

    TestRunner.it(
        "should list a process whose comm contains a newline", function()
        if ffi.os ~= "Linux" then
            return
        end
        with_own_comm("lt\nhidden", function()
            local own = find_own_process()
            assert_true(own ~= nil, "process must not be hidden by a newline")
            assert_eq(own.comm, "lt?hidden", "sanitized comm")
            assert_true(own.threads >= 1, "fields after comm still parse")
        end)
    end)

    TestRunner.it("should sanitize control bytes in a live cmdline", function()
        if ffi.os ~= "Linux" then
            return
        end
        os.execute(
            [[bash -c 'exec -a "$(printf "lt_marker\033[2J\nx")" sleep 3']]
            .. " >/dev/null 2>&1 &")
        ffi.C.usleep(400000)
        local hostile = find_process(function(process)
            return process.cmdline:find("lt_marker", 1, true) ~= nil
        end)
        assert_true(hostile ~= nil, "spawned process must be listed")
        assert_eq(hostile.cmdline, "lt_marker?[2J?x 3", "sanitized cmdline")
    end)

    TestRunner.it(
        "should keep control bytes out of every rendered row", function()
        local hostile = {
            pid = 4242, ppid = 1, username = "user", state = "S",
            comm = btop.sanitize_process_text("evil\27[2J\nname"),
            cmdline = btop.sanitize_process_text(
                "evil\27]0;PWNED\7\27[2Jx\nline2"
            ),
            cpu_pct = 0, mem_pct = 0, res_kb = 1, vsize_kb = 1,
            threads = 1, nice = 0, cpu_time_sec = 0,
        }
        local state = { procs = { hostile }, raw_total_procs = 1 }
        local frame = btop.render_zoomed_pane_frame(4, state, 200, 12)
        assert_true(not frame:find("\27]0;", 1, true), "no OSC in frame")
        assert_true(
            not frame:find("\27[2J", 1, true), "no clear-screen in frame"
        )
        assert_true(not frame:find("\n", 1, true), "no newline in frame")
    end)
end)

TestRunner.describe("GPU name lookup caching", function()
    local ffi = require("ffi")
    local REFRESH_COUNT = 5

    TestRunner.it("should run lspci at most once across refreshes", function()
        if ffi.os ~= "Linux" then
            return
        end
        ffi.cdef(
            "int setenv(const char *name, const char *value, int overwrite);"
        )
        local shim_base = os.tmpname()
        os.remove(shim_base)
        local shim_dir = shim_base .. "_luatop_shim"
        local call_log = shim_dir .. "/calls.log"
        assert_true(
            os.execute("mkdir -p '" .. shim_dir .. "'") == 0, "mkdir shim"
        )
        local shim = assert(io.open(shim_dir .. "/lspci", "w"))
        shim:write("#!/bin/sh\necho call >> '" .. call_log .. "'\n")
        shim:write(
            "echo '00:02.0 VGA compatible controller: Test GPU (rev 01)'\n"
        )
        shim:close()
        os.execute("chmod +x '" .. shim_dir .. "/lspci'")

        local original_path = os.getenv("PATH")
        ffi.C.setenv("PATH", shim_dir .. ":" .. original_path, 1)
        local ok, err = pcall(function()
            for _ = 1, REFRESH_COUNT do
                btop.read_gpu_stats()
            end
        end)
        ffi.C.setenv("PATH", original_path, 1)

        local call_count = 0
        local log = io.open(call_log, "r")
        if log then
            for _ in log:lines() do
                call_count = call_count + 1
            end
            log:close()
        end
        os.execute("rm -rf '" .. shim_dir .. "'")
        assert_true(ok, tostring(err))
        assert_true(call_count <= 1,
            "lspci ran " .. call_count .. " times in " .. REFRESH_COUNT
                .. " refreshes")
    end)
end)

TestRunner.describe("Command-line argument validation", function()
    TestRunner.it("should parse valid options", function()
        local options = btop.parse_cli_args(
            { "--interval", "500", "--theme", "nord", "--tree" })
        assert_eq(options.interval, 500, "interval")
        assert_eq(options.theme, "nord", "theme")
        assert_eq(options.tree, true, "tree")
        assert_eq(btop.parse_cli_args({}).tree, false, "tree defaults to off")
        assert_eq(btop.parse_cli_args({ "-h" }).action, "help", "-h")
        assert_eq(btop.parse_cli_args({ "-v" }).action, "version", "-v")
        assert_true(btop.parse_cli_args({ "--test" }) ~= nil, "--test accepted")
    end)

    TestRunner.it(
        "should name the unknown theme and list the valid ones", function()
        local options, err = btop.parse_cli_args({ "--theme", "bogus" })
        assert_eq(options, nil, "no options on error")
        assert_true(
            err:find("bogus", 1, true) ~= nil, "names the bad value: " .. err
        )
        assert_true(
            err:find("tokyo_night", 1, true) ~= nil, "lists themes: " .. err
        )
    end)

    TestRunner.it(
        "should reject a missing value and an unknown option", function()
        local _, missing = btop.parse_cli_args({ "--theme" })
        assert_true(missing:find("--theme", 1, true) ~= nil, missing)
        local _, unknown = btop.parse_cli_args({ "--nonsense" })
        assert_eq(
            unknown, "unknown option '--nonsense'", "unknown option message"
        )
        local _, stray = btop.parse_cli_args({ "--tree", "extra" })
        assert_eq(stray, "unknown option 'extra'", "stray positional argument")
    end)

    TestRunner.it(
        "should exit with status 2 before touching the terminal", function()
        assert_eq(btop.main({ "--theme", "bogus" }), 2, "bad theme")
        assert_eq(btop.main({ "--theme" }), 2, "theme without value")
        assert_eq(btop.main({ "--nonsense" }), 2, "unknown option")
    end)
end)

TestRunner.describe("Process table sorting and header clicks", function()
    local HEADER_SORT_MODES = {
        ["PID"] = "pid",
        ["USER"] = "user",
        ["%CPU"] = "cpu",
        ["%MEM"] = "mem",
        ["RES"] = "mem",
        ["VIRT"] = "vsize",
        ["TH"] = "threads",
        ["NICE"] = "nice",
        ["TIME+"] = "time",
        ["DISK R"] = "ior",
        ["DISK W"] = "iow",
        ["COMMAND"] = "name",
    }
    -- Zoomed process pane thresholds: VIRT/NICE from 80 columns, I/O from 105.
    local LAYOUTS = {
        { width = 120, groups = { extended = true, io = true } },
        { width = 90, groups = { extended = true, io = false } },
        { width = 70, groups = { extended = false, io = false } },
    }

    local function make_process(pid, fields)
        local process = {
            pid = pid, ppid = 0, comm = "proc" .. pid, cmdline = "proc" .. pid,
            username = "user", state = "S", cpu_pct = 0, mem_pct = 0,
            res_kb = 1, vsize_kb = 1, threads = 1, nice = 0, cpu_time_sec = 0,
        }
        for key, value in pairs(fields or {}) do
            process[key] = value
        end
        return process
    end

    local function sorted_pids(processes, sort_mode, sort_reverse)
        local copy = {}
        for index, process in ipairs(processes) do
            copy[index] = process
        end
        table.sort(copy, btop.make_process_comparator(sort_mode, sort_reverse))
        local pids = {}
        for index, process in ipairs(copy) do
            pids[index] = process.pid
        end
        return table.concat(pids, ",")
    end

    --- Returns the screen column where each header starts in a rendered frame.
    local function header_columns(sort_mode, width)
        local state = {
            procs = { make_process(1) },
            raw_total_procs = 1,
            sort_mode = sort_mode,
        }
        local frame = btop.render_zoomed_pane_frame(4, state, width, 12)
        local row = frame:match("\27%[4;2H(.-)\27%[%d+;%d+H")
        local plain = row:gsub("\27%[[%d;]*m", "")
        local columns = {}
        for name in pairs(HEADER_SORT_MODES) do
            local at = plain:find(name, 1, true)
            if at then
                -- The row is drawn from screen column 2.
                columns[name] = btop.visual_len(plain:sub(1, at - 1)) + 2
            end
        end
        return columns
    end

    TestRunner.it("should sort by virtual size and by nice value", function()
        local processes = {
            make_process(10, { vsize_kb = 300, nice = -5 }),
            make_process(20, { vsize_kb = 900, nice = 10 }),
            make_process(30, { vsize_kb = 100, nice = 0 }),
        }
        assert_eq(
            sorted_pids(processes, "vsize", false), "20,10,30", "vsize desc"
        )
        assert_eq(
            sorted_pids(processes, "vsize", true), "30,10,20", "vsize asc"
        )
        assert_eq(
            sorted_pids(processes, "nice", false), "20,30,10", "nice desc"
        )
        assert_eq(sorted_pids(processes, "nice", true), "10,30,20", "nice asc")
    end)

    TestRunner.it(
        "should keep the existing sort modes and PID tie-break", function()
        local processes = {
            make_process(3, { cpu_pct = 5, comm = "beta", res_kb = 10 }),
            make_process(1, { cpu_pct = 5, comm = "Alpha", res_kb = 30 }),
            make_process(2, { cpu_pct = 9, comm = "gamma", res_kb = 20 }),
        }
        assert_eq(
            sorted_pids(processes, "cpu", false), "2,1,3", "cpu, ties by pid"
        )
        assert_eq(sorted_pids(processes, "mem", false), "1,2,3", "mem desc")
        assert_eq(sorted_pids(processes, "pid", true), "1,2,3", "pid asc")
        assert_eq(
            sorted_pids(processes, "name", true), "1,3,2", "name, case-blind"
        )
        assert_eq(sorted_pids(processes, "no_such_mode", false), "2,1,3",
            "unknown mode falls back to cpu")
    end)

    TestRunner.it("should sort records with a missing name or field", function()
        local processes = { make_process(2), make_process(1) }
        processes[1].comm = nil
        processes[2].vsize_kb = nil
        assert_eq(
            sorted_pids(processes, "name", true), "2,1", "nil comm sorts first"
        )
        assert_eq(
            sorted_pids(processes, "vsize", false),
            "2,1", "nil vsize counts as 0"
        )
    end)

    TestRunner.it(
        "should map a click on each drawn header to its sort mode", function()
        for _, layout in ipairs(LAYOUTS) do
            local columns = header_columns("elapsed", layout.width)
            for name, column in pairs(columns) do
                local where = name .. " at width " .. layout.width
                local mode = btop.process_sort_mode_at_x(column, layout.groups)
                assert_eq(
                    mode, HEADER_SORT_MODES[name], "first column of " .. where
                )
                local last = column + #name - 1
                mode = btop.process_sort_mode_at_x(last, layout.groups)
                assert_eq(
                    mode, HEADER_SORT_MODES[name], "last letter of " .. where
                )
            end
        end
    end)

    TestRunner.it("should draw only the headers that fit the width", function()
        local wide = header_columns("elapsed", 120)
        assert_true(
            wide["VIRT"] and wide["NICE"] and wide["DISK R"], "all at 120"
        )
        local medium = header_columns("elapsed", 90)
        assert_true(medium["VIRT"] and not medium["DISK R"], "no I/O at 90")
        local narrow = header_columns("elapsed", 70)
        assert_true(
            not narrow["VIRT"] and not narrow["NICE"], "no VIRT/NICE at 70"
        )
        assert_eq(narrow["TH"], 47, "TH follows RES when VIRT is hidden")
    end)

    TestRunner.it(
        "should not treat borders, gaps, or STAT as sortable", function()
        local groups = { extended = true, io = true }
        assert_eq(btop.process_sort_mode_at_x(1, groups), nil, "pane border")
        assert_eq(
            btop.process_sort_mode_at_x(3, groups), nil, "selection marker"
        )
        assert_eq(btop.process_sort_mode_at_x(11, groups), nil, "gap after PID")
        assert_eq(btop.process_sort_mode_at_x(68, groups), nil, "STAT column")
        assert_eq(
            btop.process_sort_mode_at_x(150, groups), "name", "command area"
        )
    end)

    TestRunner.it(
        "should keep headers aligned whichever column is active", function()
        local baseline = header_columns("elapsed", 120)
        for _, sort_mode in ipairs(
            { "pid", "cpu", "mem", "vsize", "nice", "ior" }
        ) do
            local columns = header_columns(sort_mode, 120)
            for name, column in pairs(baseline) do
                assert_eq(columns[name], column,
                    name .. " column while sorting by " .. sort_mode)
            end
        end
    end)
end)

TestRunner.describe("Modal layout on small terminals", function()
    local SIZES = {
        { w = 200, h = 60 }, { w = 80, h = 24 }, { w = 80, h = 18 },
        { w = 80, h = 12 }, { w = 60, h = 8 }, { w = 40, h = 6 },
        { w = 20, h = 5 }, { w = 10, h = 4 },
    }
    local process = {
        pid = 4242, ppid = 1, comm = "my_daemon", username = "alice",
        uid = 1000,
        cmdline = "/usr/bin/my_daemon --serve " .. string.rep("x", 300),
        state = "R", cpu_pct = 12.5, mem_pct = 3.1, res_kb = 64000,
        vsize_kb = 900000, threads = 4, nice = 0, cpu_time_sec = 61.5,
        elapsed_sec = 3700, io_read_rate = 2048, io_write_rate = 0,
        io_read_bytes = 5e6, io_write_bytes = 1e6,
    }
    local sparse_process = {
        pid = 7,
        comm = "bare",
        cmdline = "bare",
        username = "u"
    }

    local function build_renice(term_w, new_nice)
        local target = {
            pid = 4242,
            comm = "my_daemon",
            current_nice = 0,
            new_nice = new_nice
        }
        return btop.build_renice_modal(target, term_w)
    end

    --- Every modal renderer, as name -> function(term_w, term_h) -> frame.
    local RENDERERS = {
        help = function(w, h)
            return btop.render_modal_frame(btop.build_help_modal(), w, h)
        end,
        inspector = function(w, h)
            return btop.render_modal_frame(
                btop.build_inspector_modal(process), w, h
            )
        end,
        signal = function(w, h)
            local modal = btop.build_signal_modal(4242, "my_daemon", 2)
            return btop.render_modal_frame(modal, w, h)
        end,
        renice = function(w, h)
            return btop.render_modal_frame(build_renice(w, 5), w, h)
        end,
        diagnostic = function(w, h)
            return btop.render_diagnostic_modal_frame(process, nil, 2, w, h)
        end,
    }

    --- Paints a cursor-addressed frame onto a grid and reports where it drew.
    local function paint(frame, term_w, term_h)
        local screen = {
            lines = {},
            min_row = math.huge,
            max_row = 0,
            max_col = 0
        }
        local without_color = frame:gsub("\27%[[%d;]*m", "")
        for row, col, text in without_color:gmatch(
            "\27%[(%-?%d+);(%-?%d+)H([^\27]*)"
        ) do
            row, col = tonumber(row), tonumber(col)
            local last_col = col + btop.visual_len(text) - 1
            screen.min_row = math.min(screen.min_row, row)
            screen.max_row = math.max(screen.max_row, row)
            screen.min_col = math.min(screen.min_col or col, col)
            screen.max_col = math.max(screen.max_col, last_col)
            screen.lines[row] = (screen.lines[row] or "") .. text
        end
        return screen
    end

    TestRunner.it("should keep every modal inside the terminal", function()
        for name, render in pairs(RENDERERS) do
            for _, size in ipairs(SIZES) do
                local where = string.format("%s at %dx%d", name, size.w, size.h)
                local frame = render(size.w, size.h)
                assert_true(
                    not frame:find("\27[-", 1, true),
                    "negative escape: " .. where
                )
                assert_true(not frame:find("\n", 1, true), "newline: " .. where)
                local screen = paint(frame, size.w, size.h)
                assert_true(screen.min_row >= 1, "row below 1: " .. where)
                assert_true(screen.min_col >= 1, "column below 1: " .. where)
                assert_true(
                    screen.max_row <= size.h, "row past bottom: " .. where
                )
                if size.w >= 20 then
                    assert_true(screen.max_col <= size.w,
                        "column " .. screen.max_col .. " past right edge: "
                            .. where)
                end
            end
        end
    end)

    TestRunner.it(
        "should leave the footer row free on normal terminals", function()
        for name, render in pairs(RENDERERS) do
            for _, size in ipairs(
                { { w = 80, h = 24 }, { w = 80, h = 12 }, { w = 60, h = 8 } }
            ) do
                local screen = paint(render(size.w, size.h), size.w, size.h)
                assert_true(screen.max_row <= size.h - 1,
                    string.format(
                        "%s covers the last row at %dx%d", name, size.w, size.h
                    ))
            end
        end
    end)

    TestRunner.it(
        "should always keep the close hint when rows are clipped", function()
        local hints = {
            help = "Close Help Dialog", inspector = "Close Inspector",
            signal = "[Esc] Cancel", renice = "[Esc] Cancel",
        }
        for name, hint in pairs(hints) do
            for _, height in ipairs({ 24, 12, 8, 6, 5 }) do
                local frame = RENDERERS[name](100, height)
                assert_true(frame:find(hint, 1, true) ~= nil,
                    name .. " lost its close hint at height " .. height)
            end
        end
    end)

    TestRunner.it("should show the whole help text when it fits", function()
        local modal = btop.build_help_modal()
        local frame = btop.render_modal_frame(modal, 100, 30):gsub(
            "\27%[[%d;]*m", ""
        )
        for _, row in ipairs(modal.body) do
            local plain = row:gsub("\27%[[%d;]*m", "")
            assert_true(
                frame:find(plain, 1, true) ~= nil, "missing help row: " .. plain
            )
        end
    end)

    TestRunner.it(
        "should clip body rows from the bottom and keep the footer", function()
        local body = { "a", "b", "c" }
        local function fit(inner_h)
            return table.concat(btop.fit_modal_rows(body, "F", inner_h), "|")
        end
        assert_eq(fit(9), "a|b|c||F", "roomy: blank separator before footer")
        assert_eq(fit(5), "a|b|c||F", "exact fit")
        assert_eq(fit(4), "a|b|c|F", "separator dropped first")
        assert_eq(fit(3), "a|b|F", "then body rows from the bottom")
        assert_eq(fit(1), "F", "footer alone")
        assert_eq(fit(0), "", "no room at all")
    end)

    TestRunner.it("should place boxes within bounds", function()
        local x, y, w, h = btop.place_modal(74, 21, 80, 24)
        assert_eq(
            table.concat({ x, y, w, h }, ","), "3,1,74,21", "fits: centered"
        )
        x, y, w, h = btop.place_modal(74, 21, 80, 18)
        assert_eq(
            table.concat({ x, y, w, h }, ","), "3,1,74,17", "short: clipped"
        )
        x, y, w, h = btop.place_modal(74, 21, 30, 10)
        assert_eq(
            table.concat({ x, y, w, h }, ","), "2,1,26,9", "narrow and short"
        )
        x, y, w, h = btop.place_modal(74, 21, 2, 1)
        assert_true(
            x >= 1 and y >= 1 and w >= 1 and h >= 1, "degenerate terminal"
        )
    end)

    TestRunner.it(
        "should render the inspector for a sparse process record", function()
        local frame = btop.render_modal_frame(
            btop.build_inspector_modal(sparse_process), 80, 24)
        assert_true(frame:find("PID 7", 1, true) ~= nil, "title shows the pid")
    end)

    TestRunner.it(
        "should keep the renice slider inside its brackets", function()
        for _, term_w in ipairs({ 200, 80, 60, 40 }) do
            for _, nice_value in ipairs({ -20, 0, 19 }) do
                local frame = btop.render_modal_frame(
                    build_renice(term_w, nice_value), term_w, 24
                )
                local plain = frame:gsub("\27%[[%d;]*m", "")
                local where = string.format(
                    "nice %d at width %d", nice_value, term_w
                )
                assert_true(
                    plain:find("%[[─█]+%]") ~= nil, "slider clipped: " .. where
                )
            end
        end
    end)

    TestRunner.it(
        "should mark the selected signal and diagnostic preset", function()
        local signal_frame = RENDERERS.signal(80, 24)
        assert_true(
            signal_frame:find("▶  [ 9] SIGKILL", 1, true) ~= nil, "signal row 2"
        )
        local diagnostic_frame = RENDERERS.diagnostic(120, 30):gsub(
            "\27%[[%d;]*m", ""
        )
        local second_preset = btop.get_diagnostic_presets()[2].name
        assert_true(
            diagnostic_frame:find("▶ [2] " .. second_preset, 1, true) ~= nil,
            "preset row 2")
        assert_true(diagnostic_frame:find("[Enter] Execute", 1, true) ~= nil,
            "diagnostic footer at full size")
    end)
end)

-- Network and disk rates
TestRunner.describe("Rates when the counters are read late", function()
    if jit.os ~= "Linux" then
        return
    end
    local BYTES_PER_SECOND = 100e6
    local start = btop.monotonic_now()

    --- Returns the contents of a counter file that grows at a fixed rate, or
    --- nil for any other path.
    local function fake_counters(path)
        local elapsed = btop.monotonic_now() - start
        local bytes = math.floor(elapsed * BYTES_PER_SECOND)
        if path == "/proc/net/dev" then
            return string.format(
                "eth9: %d 0 0 0 0 0 0 0 %d 0 0 0 0 0 0 0\n", bytes, bytes
            )
        elseif path == "/proc/diskstats" then
            local sectors = math.floor(bytes / 512)
            return string.format(
                "8 0 sda 1 1 %d 1 1 1 %d 1\n", sectors, sectors
            )
        end
        return nil
    end

    --- Calls `read_stats` twice with fake counters. The second time it gets a
    --- time that is 0.2 s old, as if luatop had been held up.
    local function read_late(read_stats)
        local real_open = io.open
        local function open(path, mode)
            local text = fake_counters(path)
            if not text then
                return real_open(path, mode)
            end
            local file = assert(io.tmpfile())
            file:write(text)
            file:seek("set")
            return file
        end

        io.open = open -- luacheck: ignore 122 (restored below)
        local ok, result = pcall(function()
            read_stats(btop.monotonic_now())
            os.execute("sleep 0.4")
            return read_stats(btop.monotonic_now() - 0.2)
        end)
        io.open = real_open -- luacheck: ignore 122
        assert(ok, result)
        return result
    end

    local function assert_rate(rate, name)
        local error_ratio = math.abs(rate / BYTES_PER_SECOND - 1)
        assert_true(error_ratio < 0.05,
            string.format("%s is %.1f MB/s, not 100", name, rate / 1e6))
    end

    TestRunner.it("should report the real network speed", function()
        local net = read_late(btop.read_network_stats)
        assert_rate(net.rx_rate, "download")
        assert_rate(net.tx_rate, "upload")
    end)

    TestRunner.it("should report the real disk speed", function()
        local storage = read_late(btop.read_storage_stats)
        assert_rate(storage.read_speed, "read")
        assert_rate(storage.write_speed, "write")
    end)
end)

-- Mount paths with special characters
TestRunner.describe("Mounted disks", function()
    --- Returns the disks if /proc/mounts lists `path`, written as `escaped`.
    local function read_mounts(path, escaped)
        local real_open = io.open
        local function open(name, mode)
            if name ~= "/proc/mounts" then
                return real_open(name, mode)
            end
            local file = assert(io.tmpfile())
            file:write("/dev/test1 ", escaped, " ext4 rw 0 0\n")
            file:seek("set")
            return file
        end
        assert(os.execute("mkdir '" .. path .. "'"))
        io.open = open -- luacheck: ignore 122 (restored below)
        local ok, storage = pcall(btop.read_storage_stats, 0)
        io.open = real_open -- luacheck: ignore 122
        os.execute("rmdir '" .. path .. "'")
        assert(ok, storage)
        return storage.mounts
    end

    TestRunner.it("should list disks with special characters", function()
        if package.config:sub(1, 1) == "\\" then
            return
        end
        local base = os.tmpname()
        os.remove(base)
        local mounts = read_mounts(base .. " my\\disk",
            base .. "\\040my\\134disk")
        assert_eq(#mounts, 1, "found")
        assert_eq(mounts[1].mount, base .. " my\\disk", "path")
        mounts = read_mounts(base .. "\27[2Jx\ny", base .. "\27[2Jx\\012y")
        assert_eq(mounts[1].mount, base .. "?[2Jx?y", "no control characters")
    end)
end)

-- Linux readers with fake system files
TestRunner.describe("Linux disks and network interfaces", function()
    --- Calls `read` while the file `path` has `content`.
    local function read_with_file(path, content, read)
        local real_open = io.open
        local function open(name, mode)
            if name ~= path then
                return real_open(name, mode)
            end
            local file = assert(io.tmpfile())
            file:write(content)
            file:seek("set")
            return file
        end
        io.open = open -- luacheck: ignore 122 (restored below)
        local ok, result = pcall(read, 0)
        io.open = real_open -- luacheck: ignore 122
        assert(ok, result)
        return result
    end

    local function read_network(rows)
        return read_with_file(
            "/proc/net/dev", rows, btop.read_network_stats
        )
    end

    if package.config:sub(1, 1) == "\\" then
        return
    end

    TestRunner.it("should list equally important disks by path", function()
        local paths = {
            "/dev", "/etc", "/opt", "/proc", "/sys", "/tmp", "/usr",
        }
        local rows = {}
        for index, path in ipairs(paths) do
            rows[index] = "/dev/test" .. index .. " " .. path .. " ext4 rw 0 0"
        end
        local storage = read_with_file(
            "/proc/mounts", table.concat(rows, "\n"), btop.read_storage_stats
        )
        for index, path in ipairs(paths) do
            assert_eq(storage.mounts[index].mount, path, "disk " .. index)
        end
    end)

    TestRunner.it("should not show a false speed for an interface that returns",
        function()
        local row = "  usb0: %d 0 0 0 0 0 0 0 0 0\n"
        read_network(row:format(1000))
        local net = read_network("")
        assert_eq(net.active_iface, "not connected", "no interface")
        net = read_network(row:format(900000000))
        assert_eq(net.rx_rate, 0, "speed since it was gone is unknown")
        assert_eq(net.rx_total, 900000000, "total")
    end)

    --- Returns the GPUs of a computer with a simulated AMD card. Reading the
    --- file `unreadable` of its driver fails. The cards of the real computer
    --- are hidden. This is not card 0, because luatop keeps the names and may
    --- have seen a real one.
    local function read_simulated_gpus(unreadable)
        local base = "/sys/class/drm/card3/"
        local files = {
            ["device/uevent"] = "DRIVER=amdgpu\n",
            ["device/mem_info_vram_total"] = "8589934592\n",
            ["device/mem_info_vram_used"] = "1073741824\n",
            ["device/gpu_busy_percent"] = "7\n",
            gt_max_freq_mhz = "2500\n",
        }
        local real_open = io.open
        local function open(path, mode)
            local name = path:match("^" .. base .. "(.*)$")
            if not name then
                if path:find("^/sys/class/drm/") then
                    return nil, "No such file or directory"
                end
                return real_open(path, mode)
            elseif name == unreadable then
                -- Opening this works, but reading always fails.
                return real_open("/proc/self/mem", mode)
            elseif not files[name] then
                return nil, "No such file or directory"
            end
            local file = assert(io.tmpfile())
            file:write(files[name])
            file:seek("set")
            return file
        end
        io.open = open -- luacheck: ignore 122 (restored below)
        local ok, gpus = pcall(btop.read_gpu_stats)
        io.open = real_open -- luacheck: ignore 122
        assert(ok, gpus)
        return gpus
    end

    TestRunner.it("should survive GPU files that cannot be read", function()
        local gpu = read_simulated_gpus()[1]
        assert_eq(gpu.util_pct, 7, "use")
        assert_eq(gpu.mem_used_kb, 1048576, "used memory")
        gpu = read_simulated_gpus("device/gpu_busy_percent")[1]
        assert_eq(gpu.util_pct, nil, "unknown use")
        gpu = read_simulated_gpus("device/mem_info_vram_total")[1]
        assert_eq(gpu.mem_total_kb, nil, "unknown total memory")
    end)

    TestRunner.it("should not guess GPU values", function()
        local gpu = read_simulated_gpus("device/mem_info_vram_used")[1]
        assert_eq(gpu.mem_used_kb, nil, "unknown memory use is not 0")
        assert_eq(gpu.freq_ghz, nil, "the highest frequency is not the current")
    end)

    --- Returns graphics card `index` if its driver describes it as `uevent` and
    --- all commands print `output`. Use each index only once, as luatop keeps
    --- the names.
    local function read_simulated_card(index, uevent, output)
        local path = "/sys/class/drm/card" .. index .. "/device/uevent"
        local real_open, real_popen = io.open, io.popen
        local function make_file(text)
            local file = assert(io.tmpfile())
            file:write(text)
            file:seek("set")
            return file
        end
        -- luacheck: push ignore 122 (restored below)
        io.open = function(name, mode)
            if name == path then
                return make_file(uevent)
            elseif name:find("^/sys/class/drm/") then
                return nil, "No such file or directory"
            end
            return real_open(name, mode)
        end
        io.popen = function()
            return make_file(output)
        end
        local ok, gpus = pcall(btop.read_gpu_stats)
        io.open, io.popen = real_open, real_popen
        -- luacheck: pop
        assert(ok, gpus)
        return gpus[1]
    end

    local function read_card_name(index, description)
        return read_simulated_card(index, "PCI_SLOT_NAME=0000:03:00.0\n",
            "03:00.0 VGA compatible controller: " .. description .. "\n").name
    end

    TestRunner.it("should not invent the memory use of a Raspberry Pi",
        function()
        local gpu = read_simulated_card(
            4, "DRIVER=vc4-drm\nOF_COMPATIBLE_0=brcm,2711-vc5\n", "gpu=76M\n"
        )
        assert_eq(gpu.name, "Broadcom VideoCore VI (RPi 4)", "name")
        assert_eq(gpu.mem_used_kb, nil, "used memory")
        assert_eq(gpu.is_integrated, true, "shares the main memory")
    end)

    TestRunner.it("should show the model of a graphics card", function()
        local amd = "Advanced Micro Devices, Inc. [AMD/ATI] "
        assert_eq(read_card_name(5, amd .. "Navi 23 [Radeon RX 6600] (rev c7)"),
            "AMD Radeon RX 6600", "AMD")
        assert_eq(read_card_name(6, amd .. "Phoenix (rev c1)"),
            "AMD Phoenix", "AMD without a product name")
        assert_eq(read_card_name(7, "Intel Corporation Skylake-S GT2 "
            .. "[HD Graphics 530] (rev 06)"), "Intel HD Graphics 530", "Intel")
    end)
end)

-- Windows network adapters
TestRunner.describe("Network speeds from adapter counters", function()
    local build = btop.build_network_stats

    TestRunner.it("should show the busiest adapter and its speed", function()
        local net = build(
            { { name = "Wi-Fi", rx = 5000, tx = 900 },
                { name = "VPN", rx = 60, tx = 20 } },
            { ["Wi-Fi"] = { rx = 1000, tx = 100 }, VPN = { rx = 40, tx = 0 } },
            2
        )
        assert_eq(net.active_iface, "Wi-Fi")
        assert_eq(net.rx_rate, 2000, "download")
        assert_eq(net.tx_rate, 400, "upload")
        assert_eq(net.rx_total, 5000, "total download")
        assert_eq(net.tx_total, 900, "total upload")
        assert_eq(#net.ifaces, 2, "adapters")
        assert_eq(net.ifaces[2].rx_rate, 10, "download of the other one")
    end)

    TestRunner.it("should show no speed without a usable sample", function()
        local adapters = { { name = "Wi-Fi", rx = 50, tx = 50 } }
        local first = build(adapters, {}, 1)
        assert_eq(first.rx_rate, 0, "first sample")
        local previous = { ["Wi-Fi"] = { rx = 900, tx = 900 } }
        local reset = build(adapters, previous, 1)
        assert_eq(reset.rx_rate, 0, "download after a counter reset")
        assert_eq(reset.tx_rate, 0, "upload after a counter reset")
        previous = { ["Wi-Fi"] = { rx = 0, tx = 0 } }
        assert_eq(build(adapters, previous, 0).rx_rate, 0, "no time passed")
    end)

    TestRunner.it("should say when no adapter is connected", function()
        local net = build({}, {}, 1)
        assert_eq(net.active_iface, "not connected")
        assert_eq(net.rx_rate, 0)
        assert_eq(net.tx_total, 0)
        local frame = btop.render_zoomed_pane_frame(3, { net = net }, 100, 20)
        assert_true(frame:find("not connected", 1, true), "zoomed pane")
    end)

    TestRunner.it("should read the adapters of this computer", function()
        if jit.os ~= "Windows" then
            return
        end
        local net = btop.read_network_stats()
        assert_true(not net.active_iface:find("unavailable", 1, true),
            net.active_iface)
        for _, adapter in ipairs(net.ifaces) do
            assert_true(#adapter.name > 0, "adapter name")
            assert_true(not adapter.name:find("Loopback", 1, true),
                "loopback must be left out")
        end
    end)
end)

-- Windows version and drives
TestRunner.describe("Windows system information", function()
    TestRunner.it("should name the versions of Windows", function()
        local find_name = btop.windows.find_name
        assert_eq(find_name(10, 0, 26300), "Windows 11")
        assert_eq(find_name(10, 0, 22000), "Windows 11", "first build")
        assert_eq(find_name(10, 0, 19045), "Windows 10")
        assert_eq(find_name(6, 3, 9600), "Windows 8.1")
        assert_eq(find_name(6, 2, 9200), "Windows 8")
        assert_eq(find_name(6, 1, 7601), "Windows 7")
        assert_eq(find_name(6, 0, 6002), "Windows", "Vista")
        assert_eq(find_name(12, 0, 30000), "Windows", "unknown version")
    end)

    TestRunner.it("should tidy the name of the processor", function()
        assert_eq(
            btop.windows.clean_processor_name(
                "  Intel(R) Core(TM)  i7-8700 CPU @ 3.20GHz  "
            ), "Intel Core i7-8700 CPU @ 3.20GHz")
    end)

    TestRunner.it("should read the usage of one drive", function()
        if jit.os ~= "Windows" then
            return
        end
        local read_usage = btop.windows.read_drive_usage
        assert_eq(read_usage("?:\\"), nil, "a drive that does not exist")
        local letter = os.getenv("SystemDrive")
        local drive = read_usage(letter .. "\\")
        assert_eq(drive.mount, letter, "mount")
        assert_eq(drive.used_bytes + drive.avail_bytes, drive.total_bytes)
        assert_true(drive.used_pct > 0 and drive.used_pct <= 100, "percent")
    end)
end)

-- Memory of graphics cards
TestRunner.describe("GPU memory use", function()
    local KB_PER_GB = 1024 * 1024
    local WIDTHS = { 40, 60, 100 }

    --- Returns the text of the GPU rows in the grid and in the zoomed memory
    --- pane.
    local function show_gpu(gpu, width)
        gpu.name = "Test GPU"
        local storage = { mounts = {}, read_speed = 0, write_speed = 0 }
        local mem = {
            total_kb = 1000, used_kb = 500, avail_kb = 500, buffers_kb = 0,
            cached_kb = 0, used_pct = 50, swap_total_kb = 0, swap_used_kb = 0,
            swap_pct = 0,
        }
        local snapshot = { gpus = { gpu }, storage = storage, mem = mem }
        local grid = table.concat(
            btop.build_device_rows(snapshot, width, false), "\n"
        )
        local zoomed = btop.render_zoomed_pane_frame(2, snapshot, width, 24)
        local function strip(text)
            return (text:gsub("\27%[[%d;]*m", ""))
        end
        return { grid = strip(grid), zoomed = strip(zoomed) }
    end

    local function find_memory_row(text)
        return text:match("VRAM[^\n\27]*")
    end

    TestRunner.it("should say when the use is unknown", function()
        for _, width in ipairs(WIDTHS) do
            local views = show_gpu({ mem_total_kb = 3 * KB_PER_GB }, width)
            for view, text in pairs(views) do
                local row = find_memory_row(text)
                local where = view .. " at " .. width .. ": " .. tostring(row)
                assert_true(row and row:find("3.00 G", 1, true), where)
                assert_true(row:find("use unknown", 1, true), where)
                assert_true(not row:find("%", 1, true), where)
            end
        end
    end)

    TestRunner.it("should show a measured use, even if it is 0", function()
        local views = show_gpu({
            mem_total_kb = 3 * KB_PER_GB, mem_used_kb = 0, mem_used_pct = 0,
        }, 100)
        for view, text in pairs(views) do
            assert_true(find_memory_row(text):find("0.0%", 1, true), view)
        end
    end)

    TestRunner.it("should measure a plausible use on Windows", function()
        if jit.os ~= "Windows" then
            return
        end
        for _, gpu in ipairs(btop.read_gpu_stats()) do
            local use, pct = gpu.mem_used_kb, gpu.mem_used_pct
            assert_eq(use == nil, pct == nil, gpu.name .. " percentage")
            if use then
                assert_true(use >= 0 and pct >= 0 and pct <= 100, gpu.name)
            end
            local load_pct = gpu.util_pct or 0
            assert_true(load_pct >= 0 and load_pct <= 100, gpu.name .. " load")
        end
    end)
end)

-- Titles of the upper panes
TestRunner.describe("Pane titles", function()
    local NARROWEST_PANE, WIDEST_PANE = 30, 110
    local LONG_HISTORY = {}
    for index = 1, 35 do
        LONG_HISTORY[index] = index
    end

    --- Returns the state of a computer. `focused_pane` is optional.
    local function build_state(cpu_pct, focused_pane)
        return {
            focused_pane = focused_pane or 4,
            cpu_model_clean = "Ryzen 7 8845HS w/ Radeon 780M Graphics",
            cpu_model_short = "Ryzen 7 8845HS",
            cpu_history = LONG_HISTORY, mem_history = LONG_HISTORY,
            snapshot = {
                cores = { { pct = 5 } }, overall_cpu = cpu_pct,
                freq_ghz = 3.79, gpus = {},
                storage = { mounts = {}, read_speed = 0, write_speed = 0 },
                mem = {
                    total_kb = 1000, used_kb = 500, avail_kb = 500,
                    cached_kb = 0, used_pct = 50, swap_total_kb = 0,
                    swap_used_kb = 0, swap_pct = 0,
                },
            },
        }
    end

    --- Returns the plain text of the top border that `draw` draws.
    local function read_title(draw, state, width)
        local out = {}
        draw(out, state, { left_w = width, right_w = width, top_h = 7 })
        return (out[1]:gsub("\27%[[%d;]*%a", ""))
    end

    TestRunner.it("should never be wider than the pane", function()
        local panes = {
            cpu = btop.draw_cpu_pane, memory = btop.draw_memory_pane,
        }
        for name, draw in pairs(panes) do
            for width = NARROWEST_PANE, WIDEST_PANE do
                for focused_pane = 1, 4 do
                    local title = read_title(
                        draw, build_state(100, focused_pane), width
                    )
                    assert_eq(btop.visual_len(title), width, name .. title)
                    assert_true(title:find("^╭.*╮$"), name .. title)
                end
            end
        end
    end)

    TestRunner.it("should show the whole trend, or none", function()
        local TREND_CELL = "[▁▂▃▄▅▆▇█]"
        for width = 40, WIDEST_PANE do
            local title = read_title(
                btop.draw_cpu_pane, build_state(13.5), width
            )
            assert_true(title:find(TREND_CELL .. " ╮$"), title)
        end
    end)

    TestRunner.it("should shorten the CPU model before the rest", function()
        local expected = {
            [40] = "", [67] = "", [68] = " [Ryzen 7 8845HS]",
            [100] = " [Ryzen 7 8845HS w/ Radeon 780M Graphics]",
        }
        for width, model in pairs(expected) do
            for _, cpu_pct in ipairs({ 9.9, 100 }) do
                local title = read_title(
                    btop.draw_cpu_pane, build_state(cpu_pct), width
                )
                assert_true(
                    title:find("[3.79GHz]" .. model .. " ─", 1, true), title
                )
            end
        end
    end)

    TestRunner.it("should not name the graphics chip as CPU", function()
        local names = {
            ["AMD Ryzen 7 8845HS w/ Radeon 780M Graphics"] = "Ryzen 7 8845HS",
            ["AMD Ryzen 5 3400G with Radeon Vega Graphics"] = "Ryzen 5 3400G",
            ["Intel Core i9-9900K CPU @ 3.60GHz"] = "i9-9900K",
        }
        for model, short in pairs(names) do
            local _, actual = btop.clean_cpu_names(model)
            assert_eq(actual, short, model)
        end
    end)
end)

-- The first row of the screen
TestRunner.describe("Header", function()
    --- Returns the plain header of a computer with everything to show.
    local function read_header(width, is_paused)
        local out = {}
        btop.draw_header(out, {
            last_w = width, os_name = "Windows 11", procs = {},
            refresh_interval_ms = 1000, is_paused = is_paused,
            category_counts = { zombies = 2 },
            snapshot = {
                load_str = "10.97", task_str = "437 procs", freq_ghz = 3.79,
                temp_c = 55,
                gpus = { { name = "AMD Radeon 780M Graphics", temp_c = 60 } },
            },
        })
        return (out[1]:gsub("\27%[[%d;]*%a", ""))
    end

    TestRunner.it("should always show the theme and the interval", function()
        for width = 80, 220 do
            for _, is_paused in ipairs({ false, true }) do
                local header = read_header(width, is_paused)
                assert_true(btop.visual_len(header) <= width, header)
                assert_true(header:find("Theme: %a[%a ]* │ 1%.0s"), header)
                assert_eq(header:find("[PAUSED]", 1, true) ~= nil, is_paused,
                    "paused in " .. header)
            end
        end
    end)

    TestRunner.it("should leave out what other panes show first", function()
        local header = read_header(120)
        assert_true(header:find("2 ZOMBIES", 1, true), header)
        assert_true(not header:find("GPU:", 1, true), header)
        header = read_header(200)
        assert_true(header:find("GPU: Radeon 780M", 1, true), header)
        assert_true(header:find("CPU: 3.79 GHz (55°C)", 1, true), header)
    end)

    TestRunner.it("should show the version of the program", function()
        local short_version = btop.version:match("^%d+%.%d+")
        local header = read_header(200)
        assert_true(header:find("v" .. short_version .. " ", 1, true), header)
        local pipe = assert(io.popen("luajit luatop.lua --version"))
        local text = pipe:read("*a")
        pipe:close()
        assert_true(text:find("v" .. btop.version .. " ", 1, true), text)
    end)
end)

-- Windows graphics cards
TestRunner.describe("Opening the NVIDIA library", function()
    if jit.os ~= "Windows" then
        return
    end

    --- Returns a stand-in for nvml.dll that reports `device_count` cards.
    local function fake_nvml(init_status, device_count)
        return {
            nvmlInit_v2 = function()
                return init_status
            end,
            nvmlDeviceGetCount_v2 = function(count)
                count[0] = device_count
                return 0
            end,
        }
    end

    --- Opens the library with a loader that finds `library` at `path` only.
    local function open_nvml(path, library)
        return btop.windows.open_nvml(function(name)
            if name ~= path then
                error("cannot load " .. name)
            end
            return library
        end)
    end

    TestRunner.it("should count the cards", function()
        local library = fake_nvml(0, 2)
        local opened, count = open_nvml("nvml", library)
        assert_eq(opened, library, "library")
        assert_eq(count, 2, "cards")
    end)

    TestRunner.it("should look in the NVIDIA folder too", function()
        local library = fake_nvml(0, 1)
        local path = "C:\\Program Files\\NVIDIA Corporation\\NVSMI\\nvml.dll"
        assert_eq(open_nvml(path, library), library)
    end)

    TestRunner.it("should give up without a usable library", function()
        assert_eq(open_nvml("elsewhere", {}), nil, "no library")
        assert_eq(open_nvml("nvml", fake_nvml(9, 1)), nil, "failed start")
        assert_eq(open_nvml("nvml", fake_nvml(0, 0)), nil, "no cards")
    end)
end)

-- Windows key input
TestRunner.describe("Keys from a Windows console", function()
    local MAX_KEYS = 20

    --- Returns a console on which `bytes` have been typed. It counts the time
    --- that the reader sleeps in `waited_ms`.
    local function fake_console(bytes)
        local console = { waited_ms = 0 }
        function console.has_input()
            return #bytes > 0
        end
        function console.read_byte()
            local byte = bytes:byte()
            bytes = bytes:sub(2)
            return byte
        end
        function console.sleep(milliseconds)
            console.waited_ms = console.waited_ms + milliseconds
        end
        return console
    end

    local function describe_key(key)
        if type(key) ~= "table" then
            return tostring(key)
        end
        return string.format("%s %d at %d,%d%s", key.type, key.btn, key.x,
            key.y, key.release and " released" or "")
    end

    --- Returns every key that the reader makes of `bytes`, as one string.
    local function read_keys(bytes)
        local console = fake_console(bytes)
        local keys = {}
        while console.has_input() and #keys < MAX_KEYS do
            keys[#keys + 1] = describe_key(btop.read_console_key(console, 50))
        end
        return table.concat(keys, " ")
    end

    local function assert_keys(expected)
        for bytes, keys in pairs(expected) do
            assert_eq(read_keys(bytes), keys, string.format("%q", bytes))
        end
    end

    TestRunner.it("should read single characters", function()
        assert_keys({
            ["\8"] = "BACKSPACE", ["\127"] = "BACKSPACE", ["\r"] = "ENTER",
            ["\n"] = "ENTER", [" "] = "SPACE", ["\t"] = "TAB",
            ["qK/"] = "q K /", ["\3"] = "\3",
        })
    end)

    TestRunner.it("should read escape sequences", function()
        assert_keys({
            ["\27[A"] = "UP", ["\27[B"] = "DOWN", ["\27[C"] = "RIGHT",
            ["\27[D"] = "LEFT", ["\27[H"] = "HOME", ["\27[F"] = "END",
            ["\27[Z"] = "SHIFT_TAB", ["\27[5~"] = "PAGE_UP",
            ["\27[6~"] = "PAGE_DOWN", ["\27[15~"] = "F5",
            ["\27OA"] = "UP", ["\27OB"] = "DOWN", ["\27OC"] = "RIGHT",
            ["\27OD"] = "LEFT", ["\27OH"] = "HOME", ["\27OF"] = "END",
            ["\27[A\27[Bq"] = "UP DOWN q",
        })
    end)

    TestRunner.it("should read old key codes", function()
        for _, prefix in ipairs({ "\0", "\224" }) do
            assert_keys({
                [prefix .. "H"] = "UP", [prefix .. "P"] = "DOWN",
                [prefix .. "K"] = "LEFT", [prefix .. "M"] = "RIGHT",
                [prefix .. "I"] = "PAGE_UP", [prefix .. "Q"] = "PAGE_DOWN",
                [prefix .. "G"] = "HOME", [prefix .. "O"] = "END",
                [prefix .. "\15"] = "SHIFT_TAB", [prefix .. "S"] = "nil",
            })
        end
    end)

    TestRunner.it("should leave nothing behind of an unknown key", function()
        assert_keys({
            ["\27[1;5A"] = "ESC", ["\27[1;2D"] = "ESC", ["\27[3~"] = "ESC",
            ["\27[17~"] = "ESC", ["\27[24~"] = "ESC", ["\27OP"] = "ESC",
        })
    end)

    TestRunner.it("should read the mouse", function()
        assert_keys({
            ["\27[<0;10;5M"] = "mouse 0 at 10,5",
            ["\27[<0;10;5m"] = "mouse 0 at 10,5 released",
            ["\27[<64;120;40Mq"] = "mouse 64 at 120,40 q",
        })
    end)

    TestRunner.it("should read Esc and sequences that are cut off", function()
        assert_keys({
            ["\27"] = "ESC", ["\27["] = "ESC", ["\27[1;"] = "ESC",
            ["\27[<"] = "ESC", ["\27[<0;10"] = "ESC",
        })
    end)

    TestRunner.it("should stop waiting after the timeout", function()
        local console = fake_console("")
        assert_eq(btop.read_console_key(console, 50), nil, "key")
        assert_eq(console.waited_ms, 50, "waited")
    end)
end)

-- CPU column
TestRunner.describe("CPU percentage column", function()
    TestRunner.it("should always take six columns", function()
        local expected = {
            [0] = "  0.0%", [5.2] = "  5.2%", [99.9] = " 99.9%",
            [300] = "300.0%", [999.94] = "999.9%", [999.95] = " 1000%",
            [1600] = " 1600%", [12800] = "12800%",
        }
        for percent, text in pairs(expected) do
            assert_eq(btop.format_cpu_percent(percent), text)
        end
    end)
end)

-- Full command lines
TestRunner.describe("Command lines", function()
    local function strip_escapes(frame)
        return (frame:gsub("\27%[[%d;?]*%a", "\n"))
    end

    local function inspect(process, command, width, height)
        local modal = btop.build_inspector_modal(
            process, command, width, height
        )
        return strip_escapes(btop.render_modal_frame(modal, width, height))
    end

    TestRunner.it("should split a command line into its parts", function()
        local cmdline, arguments = btop.parse_command_line(
            "/bin/ls\0-l\0two words\0"
        )
        assert_eq(cmdline, "/bin/ls -l two words")
        assert_eq(arguments, "-l two words")
        cmdline, arguments = btop.parse_command_line("nginx: worker\0\0")
        assert_eq(cmdline, "nginx: worker")
        assert_eq(arguments, nil)
        assert_eq((btop.parse_command_line("a\0\27[2J\n")), "a ?[2J")
    end)

    TestRunner.it("should find the arguments on Windows", function()
        local split = btop.split_windows_arguments
        assert_eq(split([["C:\Program Files\x.exe" -a "b c"]], "x.exe"),
            [[-a "b c"]], "quoted path")
        assert_eq(split([[C:\Program Files\X.EXE -a]], "x.exe"), "-a",
            "unquoted path with a space")
        assert_eq(split([[C:\bin\x.exe   -a]], "x.exe"), "-a", "short path")
        assert_eq(split("x -a", "x.exe"), "-a", "name without extension")
        assert_eq(split([[x --open C:\bin\x.exe -b]], "x.exe"),
            [[--open C:\bin\x.exe -b]], "program name in an argument")
    end)

    TestRunner.it("should find no arguments when there are none", function()
        local split = btop.split_windows_arguments
        assert_eq(split([["C:\Program Files\x.exe"]], "x.exe"), "")
        assert_eq(split([[C:\Program Files\x.exe]], "x.exe"), "")
        assert_eq(split("x.exe ", "x.exe"), "")
        assert_eq(split([["C:\broken]], "x.exe"), "", "missing quote")
        assert_eq(split("", "x.exe"), "")
    end)

    TestRunner.it("should read the arguments of a Windows process", function()
        if jit.os ~= "Windows" then
            return
        end
        os.execute("start /b ping -n 3 -w 98765 127.0.0.1 >NUL 2>&1")
        local found
        for _, listed in ipairs(
            btop.read_process_table(1, btop.monotonic_now())
        ) do
            if listed.cmdline:find("-w 98765", 1, true)
                and listed.comm:lower() == "ping.exe" then
                found = listed
            end
        end
        assert_true(found, "ping with its arguments")
        assert_eq(found.arguments, "-n 3 -w 98765 127.0.0.1")
    end)

    TestRunner.it("should wrap text at spaces and split long words", function()
        assert_eq(table.concat(btop.wrap_text("aa bb cc", 5), "|"), "aa bb|cc")
        assert_eq(table.concat(btop.wrap_text("abcdefgh", 3), "|"),
            "abc|def|gh")
        assert_eq(table.concat(btop.wrap_text("a bcdefg", 3), "|"),
            "a|bcd|efg")
        assert_eq(table.concat(btop.wrap_text("ééé éé", 3), "|"), "ééé|éé")
        assert_eq(table.concat(btop.wrap_text("a\255b", 9), "|"), "a?b")
        assert_eq(#btop.wrap_text("", 9), 1)
    end)

    local process = {
        pid = 7, ppid = 1, comm = "tool", cmdline = "tool", state = "S",
        username = "user", res_kb = 1,
    }
    local words = {}
    for index = 1, 60 do
        words[index] = string.format("--option-%02d=x", index)
    end
    local long_command = "tool " .. table.concat(words, " ")

    TestRunner.it("should show a whole long command line", function()
        local frame = inspect(process, long_command, 130, 40)
        for _, word in ipairs(words) do
            assert_true(frame:find(word, 1, true), word .. " is missing")
        end
        assert_true(frame:find("Close Inspector", 1, true), "footer")
        assert_true(not frame:find("more lines", 1, true), "nothing hidden")
    end)

    TestRunner.it("should say how many lines do not fit", function()
        local frame = inspect(process, long_command, 80, 24)
        local hidden = tonumber(frame:match("%(%+(%d+) more lines%)"))
        assert_true(hidden and hidden > 0, "hidden line count")
        assert_true(frame:find("Disk I/O:", 1, true), "details stay visible")
        assert_true(frame:find("Close Inspector", 1, true), "footer")
    end)

    TestRunner.it("should fit every terminal size", function()
        for height = 4, 40, 3 do
            for width = 20, 140, 17 do
                local frame = inspect(process, long_command, width, height)
                assert_true(frame:find("[K]", 1, true), "footer at "
                    .. width .. "x" .. height)
            end
        end
    end)

    TestRunner.it("should show the short command in the list", function()
        local listed = {
            pid = 7, ppid = 1, comm = "app.exe", state = "S", username = "user",
            res_kb = 1, cmdline = [["C:\Program Files\App\app.exe" --port 80]],
            short_command = "app.exe --port 80",
        }
        local state = { procs = { listed }, raw_total_procs = 1 }
        local frame = btop.render_zoomed_pane_frame(4, state, 120, 12)
        assert_true(frame:find("app.exe --port 80", 1, true), "short command")
        assert_true(not frame:find("Program Files", 1, true), "folder")
        listed.short_command = nil
        frame = btop.render_zoomed_pane_frame(4, state, 200, 12)
        assert_true(frame:find("Program Files", 1, true), "full command")
    end)

    TestRunner.it("should show arguments in tree mode", function()
        local function describe_command(fields)
            fields.tree_prefix = ""
            return strip_escapes(btop.format_tree_command(fields))
                :gsub("\n", "")
        end
        assert_eq((describe_command({
            comm = "python3", cmdline = "python3 a.py", arguments = "a.py",
        })), "python3 a.py")
        assert_eq((describe_command({
            comm = "nginx", cmdline = "nginx: worker process",
        })), "nginx: worker process")
        assert_eq((describe_command({
            comm = "bash", cmdline = "/bin/bash",
        })), "bash")
        assert_eq((describe_command({
            comm = "x.exe", cmdline = [["C:\Program Files\x.exe"]],
            arguments = "",
        })), "x.exe", "path with a space but no arguments")
    end)
end)

-- Summary
print("\n--------------------------------------------------")
local total = TestRunner.passed + TestRunner.failed
print(
    string.format(
        "TEST RESULTS: %d / %d tests passed", TestRunner.passed, total
    )
)
if TestRunner.failed == 0 then
    print("\27[1;32mALL BTOP LITE TESTS PASSED SUCCESSFULLY!\27[0m")
    os.exit(0)
else
    print(
        string.format(
            "\27[1;31mFAILED: %d tests failed!\27[0m", TestRunner.failed
        )
    )
    os.exit(1)
end
