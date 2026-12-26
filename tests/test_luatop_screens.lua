#!/usr/bin/env luajit
-- =============================================================================
-- Screen recordings for luatop
--
-- Runs luatop's main() with fixed data, a fake clock and scripted keys, and
-- compares everything it writes, byte for byte, with a saved recording. It
-- guards refactoring: any unintended change of the screen shows up here.
--
--   luajit tests/test_luatop_screens.lua            compare
--   luajit tests/test_luatop_screens.lua --update   save a new recording
--
-- After an intended change of the screen, update the recording and review its
-- diff. The recording holds, for each key, the parts of the screen that differ
-- from the screen before it.
-- =============================================================================

package.path = "./?.lua;" .. package.path

-- Compiled code may keep the value of a replaced local, see replace_locals.
jit.off()

local luatop = require("luatop")

-- =============================================================================
-- Constants
-- =============================================================================

local RECORDING_PATH = "tests/data/luatop_screens.txt"
local KEY_MS = 100
local LEFT_BUTTON = 0
local WHEEL_UP = 64
local WHEEL_DOWN = 65
local SHOWN_BEFORE = 60
local SHOWN_AFTER = 120

-- Keys are separated by spaces. Words with a colon are not keys:
--   wait:MS       let time pass without a key
--   size:WxH      resize the terminal
--   exit:PID      this process is gone at the next refresh
--   click:X,Y     left mouse button (release:X,Y for letting go)
--   wheel:up      mouse wheel (or wheel:down)
-- Each scenario starts with the first screen already shown.
local SCENARIOS = {
    {
        name = "navigation and refresh", size = "120x40",
        keys = "wait:1000 DOWN j j UP PAGE_DOWN PAGE_UP END wait:900 HOME G g "
            .. "SPACE wait:3000 DOWN SPACE wait:1000 + = - - size:100x30 "
            .. "wait:100 G wait:1000 size:70x24 wait:100 size:60x20 wait:100 G "
            .. "C C q",
    },
    {
        name = "sorting", size = "100x30",
        keys = "m r r p n u s d e e r c r T T wait:2500 k",
    },
    {
        name = "categories and tree", size = "120x40",
        keys = "] ] ] ] ] [ [ ] ] t wait:3000 SPACE wait:100 SPACE DOWN DOWN "
            .. "SPACE END SPACE SPACE r wait:3000 F5 ] size:80x16 wait:100",
    },
    {
        name = "search", size = "100x30",
        keys = "/ s s h ENTER wait:2500 / BACKSPACE x ESC / \21 c p u > 5 "
            .. "SPACE x \23 DOWN UP ENTER ESC / PAGE_DOWN DOWN PAGE_UP UP "
            .. "ENTER / z z z ENTER i wait:2500 R o q q",
    },
    {
        name = "panes and zoom", size = "100x30",
        keys = "TAB TAB SHIFT_TAB SHIFT_TAB SHIFT_TAB 1 C C C 2 3 4 z 1 "
            .. "wait:1000 2 3 4 G TAB SHIFT_TAB ESC 2 f f size:80x24 wait:100 "
            .. "z 1 3 4 C z",
    },
    {
        name = "zoomed panes in a wide terminal", size = "160x45",
        keys = "1 z 2 3 4 t SPACE",
    },
    {
        name = "help and inspector", size = "120x40",
        keys = "? x ESC h q DOWN i wait:1000 i ENTER k ESC i R q i o ESC i "
            .. "exit:1200 wait:1000 q size:60x20 wait:100 ? ? i ESC",
    },
    {
        name = "signals", size = "100x30",
        keys = "DOWN i k DOWN j UP k DOWN ENTER wait:3500 i k exit:1200 "
            .. "wait:1000 ENTER wait:3500 p r g i k ENTER "
            .. "wait:3500 G K q K ENTER wait:3500 i K ENTER",
    },
    {
        name = "renice", size = "100x30",
        keys = "R + UP l k RIGHT = - LEFT h j DOWN ENTER F7 ESC p r g F8 ENTER "
            .. "wait:3500 R q",
    },
    {
        name = "diagnostics", size = "100x30",
        keys = "o DOWN j UP k UP ENTER : 2 ! BACKSPACE SPACE - q ENTER o DOWN "
            .. "1 O q",
    },
    {
        name = "mouse on the main screen", size = "120x40",
        keys = "wheel:down wheel:up click:10,5 click:100,5 click:10,15 "
            .. "click:20,17 click:4,17 click:4,18 click:4,18 click:5,22 "
            .. "release:5,22 click:5,22 click:5,22 t click:5,19 click:5,19 "
            .. "click:5,21 click:5,21 G click:5,30 click:5,40",
    },
    {
        name = "mouse on a zoomed pane", size = "100x30",
        keys = "z click:20,3 click:4,3 click:4,4 click:4,4 click:5,8 click:5,8 "
            .. "ESC t click:5,5 click:5,5 click:5,6 G click:5,20 "
            .. "click:5,2",
    },
    {
        name = "mouse on short category tabs", size = "60x30",
        keys = "click:45,17 z click:35,3",
    },
    {
        name = "mouse in the diagnostics dialog", size = "120x40",
        keys = "DOWN o click:60,14 x click:60,19 click:60,25 o click:60,16 "
            .. "click:1,1 o click:60,30",
    },
    {
        name = "no GPU and few sensors", size = "120x40", is_bare = true,
        keys = "wait:1000 2 z 1 z size:80x24 wait:100",
    },
    {
        name = "many cores and disks", size = "200x45",
        core_count = 128, mount_count = 5,
        keys = "C C C 2 z 1",
    },
    {
        name = "process list unavailable", size = "100x30", has_error = true,
        keys = "DOWN i R o wait:4000 t",
    },
}
local DEFAULT_CORE_COUNT = 16
local DEFAULT_MOUNT_COUNT = 2

-- =============================================================================
-- Fixed data
-- =============================================================================

-- pid, ppid, user, command, CPU %, memory in KB
-- No memory size here may give exactly half of a last digit, such as 26.25%:
-- versions of LuaJIT round that differently.
local PROCESS_ROWS = {
    { 1, 0, "root", "systemd", 0.1, 14000 },
    { 2, 0, "root", "[kthreadd]", 0.0, 0 },
    { 15, 2, "root", "[ksoftirqd/0]", 0.2, 0 },
    { 400, 1, "root", "sshd", 0.3, 9000 },
    { 900, 400, "root", "sshd-session", 0.4, 11000 },
    { 1000, 900, "tester", "bash", 0.5, 6000 },
    { 1200, 1000, "tester", "luajit", 97.5, 250000 },
    { 1201, 1000, "tester", "firefox", 212.0, 4201000 },
    { 1202, 1201, "tester", "Web Content", 45.0, 900000 },
    { 1203, 1201, "tester", "日本語-editor", 7.0, 120000 },
    { 1300, 1, "tester", "defunct-child", 0.0, 0 },
}
local SMALL_PROCESS_COUNT = 40

local function build_process(row)
    local pid, cpu, memory_kb = row[1], row[5], row[6]
    local arguments = pid % 3 == 0 and "" or "--id=" .. pid
        .. (pid == 1200 and " --path=" .. ("/long/path"):rep(20) or "")
    return {
        pid = pid, ppid = row[2], username = row[3], comm = row[4],
        uid = row[3] == "root" and 0 or 1000,
        cmdline = "/usr/bin/" .. row[4] .. " " .. arguments,
        arguments = arguments,
        state = (pid == 1300 and "Z") or (cpu > 50 and "R") or "S",
        nice = pid % 5 - 2, threads = pid % 7 + 1,
        cpu_pct = cpu, mem_pct = memory_kb / 160000,
        res_kb = memory_kb, vsize_kb = memory_kb * 3,
        start_time = pid * 10, elapsed_sec = 100000 - pid,
        cpu_time_sec = cpu * 61.5,
        io_read_bytes = pid * 1000, io_write_bytes = pid * 3000,
        io_read_rate = cpu * 1000, io_write_rate = cpu * 20000,
        io_total_rate = cpu * 21000,
    }
end

--- Builds the process list of refresh number `count`, without the PIDs that
--- are keys of `exited`.
local function build_processes(count, exited)
    local processes = {}
    local function add(row)
        if not exited[row[1]] then
            processes[#processes + 1] = build_process(row)
        end
    end
    for _, row in ipairs(PROCESS_ROWS) do
        add(row)
    end
    for i = 1, SMALL_PROCESS_COUNT do
        local cpu = (i * 7 + count * 3) % 41 / 10 + i / 1000
        add({ 2000 + i, 1, "daemon", "worker-" .. i, cpu, 1000 + i * 37 })
    end
    return processes
end

local function build_gpus(count)
    return {
        {
            name = "NVIDIA GeForce RTX 4090", util_pct = 30 + count,
            temp_c = 61, freq_ghz = 2.5, mem_total_kb = 25165824,
            mem_used_kb = 6291456, mem_used_pct = 25 + count,
        },
        {
            name = "Intel UHD Graphics 770", is_integrated = true,
            util_pct = 3, freq_ghz = 1.2,
        },
    }
end

local function build_storage(count, mount_count)
    local gigabyte = 1024 ^ 3
    local function mount(path, total_gb, used_gb)
        return {
            mount = path, device = "/dev/sda1", fstype = "ext4",
            total_bytes = total_gb * gigabyte, used_bytes = used_gb * gigabyte,
            avail_bytes = (total_gb - used_gb) * gigabyte,
            used_pct = used_gb / total_gb * 100,
        }
    end
    local mounts = {
        mount("/", 500, 480),
        mount("/home/tester/data", 2000, 1200),
    }
    for i = #mounts + 1, mount_count do
        -- Not exactly half, which versions of LuaJIT round differently
        mounts[i] = mount("/mnt/disk" .. i, i, i / 2 + 0.001)
    end
    return {
        mounts = mounts,
        read_speed = 1500000 * count, write_speed = 42000 * count,
    }
end

local function build_network(count)
    local function interface(name, scale)
        return {
            name = name, rx_rate = scale * count, tx_rate = scale * count / 9,
            rx_total = scale * 5000, tx_total = scale * 700,
        }
    end
    local first = interface("eth0", 250000)
    return {
        active_iface = "eth0", rx_rate = first.rx_rate, tx_rate = first.tx_rate,
        rx_total = first.rx_total, tx_total = first.tx_total,
        ifaces = { first, interface("wlan0", 900) },
    }
end

local function build_snapshot(world)
    local count = world.refresh_count
    local cores = {}
    for i = 1, world.core_count do
        cores[i] = { pct = (i * 13 + count * 5) % 101 }
    end
    local processes = world.has_error and {}
        or build_processes(count, world.exited)
    return {
        cores = cores, overall_cpu = 20 + count * 3,
        temp_c = not world.is_bare and 55 or nil,
        freq_ghz = not world.is_bare and 4.2 or nil,
        mem = {
            total_kb = 16000000, used_kb = 7000000 + count * 1000,
            free_kb = 2000000, avail_kb = 9000000 - count * 1000,
            buffers_kb = 100000, cached_kb = 5000000,
            used_pct = 43.75 + count, swap_total_kb = 8000000,
            swap_used_kb = 80000, swap_pct = 1,
        },
        net = build_network(count),
        storage = build_storage(count, world.mount_count),
        gpus = world.is_bare and {} or build_gpus(count),
        procs = processes,
        read_error = world.has_error and "read /proc: Permission denied"
            or nil,
        load_str = "1.25 0.75 0.50", task_str = "3/812",
        category_counts = luatop.count_process_categories(processes),
    }
end

-- =============================================================================
-- Running main() in a fixed world
-- =============================================================================

--- Sets the fields of `world` that a "word:value" step changes, and returns
--- the key it stands for, if any.
local function apply_step(world, word, value)
    local x, y = value:match("^(%d+)[x,](%d+)$")
    x, y = tonumber(x), tonumber(y)
    if word == "wait" then
        world.clock_ms = world.clock_ms + tonumber(value)
    elseif word == "size" then
        world.width, world.height = x, y
    elseif word == "exit" then
        world.exited[tonumber(value)] = true
    elseif word == "wheel" then
        local button = value == "up" and WHEEL_UP or WHEEL_DOWN
        return { type = "mouse", btn = button, x = 5, y = 20 }
    elseif word == "click" or word == "release" then
        return {
            type = "mouse", btn = LEFT_BUTTON, x = x, y = y,
            release = word == "release",
        }
    else
        error("unknown step: " .. word .. ":" .. value)
    end
    return nil
end

local function read_next_key(world)
    world.step = world.step + 1
    world.outputs[world.step] = {}
    local step = world.keys[world.step]
    if not step then
        return "EOF"
    end
    local word, value = step:match("^(%a+):(.+)$")
    if word then
        return apply_step(world, word, value)
    end
    world.clock_ms = world.clock_ms + KEY_MS
    return step
end

local function create_world(scenario)
    local world = {
        clock_ms = 1000000, refresh_count = 0, exited = {},
        keys = { "wait:" .. KEY_MS },
        step = 0, outputs = { [0] = {} },
        is_bare = scenario.is_bare, has_error = scenario.has_error,
        core_count = scenario.core_count or DEFAULT_CORE_COUNT,
        mount_count = scenario.mount_count or DEFAULT_MOUNT_COUNT,
    }
    apply_step(world, "size", scenario.size)
    for key in scenario.keys:gmatch("[^ ]+") do
        world.keys[#world.keys + 1] = key
    end
    return world
end

--- Returns the functions and values that stand in for luatop's own, by the
--- name of the local variable in luatop.lua.
local function build_replacements(world)
    local function write(...)
        local output = world.outputs[world.step]
        output[#output + 1] = table.concat({ ... })
    end
    local function log(...)
        write("<" .. string.format(...) .. ">")
    end
    return write, {
        is_windows = false,
        monotonic_now = function() return world.clock_ms / 1000 end,
        read_key = function() return read_next_key(world) end,
        get_terminal_size = function() return world.width, world.height end,
        enable_raw_mode = function() log("raw mode on") end,
        disable_raw_mode = function() log("raw mode off") end,
        read_os_info = function() return "TestOS 1.0" end,
        read_cpu_model = function()
            return "Intel Core i9-9900K CPU @ 3.60GHz"
        end,
        read_cpu_stats = function() end,
        get_current_system_user = function() return "tester" end,
        gather_snapshot = function()
            world.refresh_count = world.refresh_count + 1
            return build_snapshot(world)
        end,
        read_full_command = function(pid)
            return "/usr/bin/full-command --pid " .. pid
        end,
        send_signal_to_process = function(pid, signal)
            log("signal %d to %d", signal, pid)
            return pid ~= 1, "Operation not permitted"
        end,
        renice_process = function(pid, nice)
            log("renice %d to %d", pid, nice)
            return pid ~= 1
        end,
        execute_diagnostic_command = function(command, process)
            log("run '%s' on %d", command, process.pid)
        end,
    }
end

--- Replaces local variables of luatop.lua that main() can reach, directly or
--- through other functions and tables. Reports names that it did not find, as
--- after a rename, because the real function would run instead.
local function replace_locals(replacements)
    local missing = {}
    for name in pairs(replacements) do
        missing[name] = true
    end
    local visited = {}
    local function visit(value)
        local kind = type(value)
        if visited[value] or (kind ~= "function" and kind ~= "table") then
            return
        end
        visited[value] = true
        if kind == "table" then
            for _, item in pairs(value) do
                visit(item)
            end
            return
        end
        local index = 1
        local name, current = debug.getupvalue(value, index)
        while name do
            if replacements[name] ~= nil then
                debug.setupvalue(value, index, replacements[name])
                missing[name] = nil
            elseif current ~= nil then
                visit(current)
            end
            index = index + 1
            name, current = debug.getupvalue(value, index)
        end
    end
    visit(luatop.main)
    local name = next(missing)
    assert(not name, "main() does not use a local named " .. tostring(name))
end

--- Runs `scenario`. Returns its steps and what was written after each of them.
local function run_scenario(scenario)
    local world = create_world(scenario)
    local write, replacements = build_replacements(world)
    replace_locals(replacements)
    luatop.set_theme("tokyo_night")

    local real_write, real_flush, real_print = io.write, io.flush, print
    -- luacheck: push ignore 121 122 (restored below)
    io.write = write
    io.flush = function() end
    print = function(text) write(text, "\n") end
    local ok, result = xpcall(luatop.main, debug.traceback, {})
    io.write, io.flush, print = real_write, real_flush, real_print
    -- luacheck: pop

    if not ok then
        error(string.format("%s, step %d (%s): %s", scenario.name, world.step,
            tostring(world.keys[world.step]), result), 0)
    end
    assert(result == 0, scenario.name .. ": main() did not return 0")
    return world
end

-- =============================================================================
-- Recording format
-- =============================================================================

--- Splits terminal output before each cursor movement.
local function split_output(text)
    local parts = {}
    local start = 1
    while start <= #text do
        local next_start = text:find("\27%[%d+;%d+H", start + 1) or #text + 1
        parts[#parts + 1] = text:sub(start, next_start - 1)
        start = next_start
    end
    return parts
end

--- Makes control characters visible, one line of text per part.
local function escape(text)
    return (text:gsub("[%c\\]", function(character)
        return string.format("\\%03d", character:byte())
    end))
end

--- Appends `parts` to `lines`. "=N" stands for N parts that equal those at the
--- same place of `previous`, so nothing is lost. The "|" at the end of a
--- part keeps its trailing spaces visible and safe from editors.
local function append_changes(lines, parts, previous)
    local equal_count = 0
    local function flush_equal()
        if equal_count > 0 then
            lines[#lines + 1] = "=" .. equal_count
            equal_count = 0
        end
    end
    for index, part in ipairs(parts) do
        if part == previous[index] then
            equal_count = equal_count + 1
        else
            flush_equal()
            lines[#lines + 1] = "+" .. escape(part) .. "|"
        end
    end
    flush_equal()
end

local function record_scenario(scenario, lines)
    local world = run_scenario(scenario)
    local previous = {}
    lines[#lines + 1] = "# " .. scenario.name .. ", " .. scenario.size
    for step = 0, world.step do
        local key = step == 0 and "start" or world.keys[step] or "EOF"
        lines[#lines + 1] = "> " .. step .. " " .. escape(key)
        local parts = split_output(table.concat(world.outputs[step]))
        append_changes(lines, parts, previous)
        if #parts > 0 then
            previous = parts
        end
    end
end

-- =============================================================================
-- Comparing and saving
-- =============================================================================

local function read_recording()
    local file, err = io.open(RECORDING_PATH, "rb")
    if not file then
        return nil, "open recording: " .. err
    end
    local text = file:read("*a")
    file:close()
    -- Git may check text files out with CRLF on Windows.
    return (text:gsub("\r\n", "\n"))
end

local function save_recording(text)
    local file = assert(io.open(RECORDING_PATH, "wb"))
    assert(file:write(text))
    assert(file:close())
    assert(read_recording() == text, "recording was not saved correctly")
    print("saved " .. RECORDING_PATH .. ", " .. #text .. " bytes")
end

local function split_lines(text)
    local lines = {}
    for line in text:gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line
    end
    return lines
end

--- Returns the part of `line` around byte `position`, in whole characters.
local function cut_around(line, position)
    local first = math.max(1, position - SHOWN_BEFORE)
    local part = line:sub(first, position + SHOWN_AFTER)
    -- Drop the rest of a UTF-8 character at the start, and one without its
    -- end at the end.
    part = part:gsub("^[\128-\191]+", ""):gsub("[\192-\255][\128-\191]*$", "")
    return (first > 1 and "..." or "") .. part
end

local function find_first_different_byte(old, new)
    local position = 1
    while old:byte(position) == new:byte(position) do
        position = position + 1
    end
    return position
end

--- Returns a description of the first line that differs, or nil.
local function find_difference(expected, actual)
    local scenario, step = "", ""
    for index = 1, math.max(#expected, #actual) do
        local old = expected[index] or "(end of recording)"
        local new = actual[index] or "(end of output)"
        if old ~= new then
            local position = find_first_different_byte(old, new)
            return string.format(
                "%s, key %s (%s:%d)\n  expected: %s\n  got:      %s",
                scenario, step, RECORDING_PATH, index,
                cut_around(old, position), cut_around(new, position)
            )
        end
        scenario = old:match("^# (.*)") or scenario
        step = old:match("^> (.*)") or step
    end
    return nil
end

local function main(option)
    local lines = {}
    for _, scenario in ipairs(SCENARIOS) do
        record_scenario(scenario, lines)
    end
    if option == "--update" then
        save_recording(table.concat(lines, "\n") .. "\n")
        return 0
    end
    local recording, err = read_recording()
    if not recording then
        io.stderr:write("error: " .. err
            .. "\nCreate it with --update, using a version you trust.\n")
        return 1
    end
    local difference = find_difference(split_lines(recording), lines)
    if difference then
        io.stderr:write("✘ the screen changed: " .. difference
            .. "\nIf this is intended, run again with --update.\n")
        return 1
    end
    print("✔ all screens match: " .. #SCENARIOS .. " scenarios")
    return 0
end

os.exit(main(arg[1]))
