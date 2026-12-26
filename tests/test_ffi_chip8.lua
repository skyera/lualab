#!/usr/bin/env luajit
--[[
    tests/test_ffi_chip8.lua
    Unit, integration, and FFI regression test suite for ffi_chip8.lua (Chip-8
    CPU Emulator).
--]]

local ffi = require("ffi")
local bit = require("bit")
local chip8 = require("ffi_chip8")

print("=== Running Unit Tests for ffi_chip8.lua (Chip-8 CPU Emulator) ===")

local tests = {
    {
        name = "Help flag (--help)",
        cmd = "luajit ffi_chip8.lua --help",
        expect = "CHIP-8 RETRO CPU EMULATOR & VIRTUAL MACHINE"
    },
    {
        name = "CLI self-tests flag (--test)",
        cmd = "luajit ffi_chip8.lua --test",
        expect = "All Chip-8 self-tests completed successfully!"
    },
    {
        name = "Snapshot non-interactive render (--snapshot)",
        cmd = "luajit ffi_chip8.lua --snapshot",
        expect = "CHIP-8 RETRO CPU EMULATOR - LUAJIT FFI ENGINE"
    },
    {
        name = "ASCII snapshot render (--snapshot --ascii)",
        cmd = "luajit ffi_chip8.lua --snapshot --ascii",
        expect = "+-- DISPLAY [64x32] - IBM Logo"
    },
    {
        name = "Built-in Pong snapshot (--snapshot --rom pong)",
        cmd = "luajit ffi_chip8.lua --snapshot --rom pong",
        expect = "DISPLAY [64x32] - Pong"
    },
    {
        name = "Built-in Brix snapshot (--snapshot --rom brix)",
        cmd = "luajit ffi_chip8.lua --snapshot --rom brix",
        expect = "DISPLAY [64x32] - Brix"
    },
    {
        name = "Built-in 10PRINT Maze snapshot (--snapshot --rom maze)",
        cmd = "luajit ffi_chip8.lua --snapshot --rom maze",
        expect = "DISPLAY [64x32] - 10PRINT Maze"
    }
}

local passed = 0
local total_cli = #tests

for i, t in ipairs(tests) do
    local p = io.popen(t.cmd .. " 2>&1")
    local out = p:read("*a")
    p:close()

    if out:find(t.expect, 1, true) then
        print(
            string.format(
                "  \27[32m✔ PASS [%d/%d]\27[0m: %s", i, total_cli, t.name
            )
        )
        passed = passed + 1
    else
        print(
            string.format(
                "  \27[31m✘ FAIL [%d/%d]\27[0m: %s", i, total_cli, t.name
            )
        )
        print("    Expected substring: " .. t.expect)
        print("    Output preview: " .. out:sub(1, 200))
    end
end

-- =============================================================================
-- In-Depth Engine, VM & FFI API Tests
-- =============================================================================
print("\n--- In-Depth Chip-8 Engine, Opcode Rules & FFI API Unit Tests ---")

local function assert_test(condition, msg)
    if condition then
        print("  \27[32m✔ PASS\27[0m: " .. msg)
        passed = passed + 1
    else
        print("  \27[31m✘ FAIL\27[0m: " .. msg)
        error("Assertion failed: " .. msg)
    end
end

-- 1. FFI Struct verification
assert_test(
    ffi.sizeof("Chip8VM") == 4096 + 16 + 2 + 2 + 1 + 1 + 32 + 2 + 2048 + 16 + 4,
    "Chip8VM sizeof == 6220"
)
assert_test(
    ffi.offsetof("Chip8VM", "memory") == 0, "Chip8VM offsetof(memory) == 0"
)
assert_test(ffi.offsetof("Chip8VM", "V") == 4096, "Chip8VM offsetof(V) == 4096")
assert_test(ffi.offsetof("Chip8VM", "I") == 4112, "Chip8VM offsetof(I) == 4112")
assert_test(
    ffi.offsetof("Chip8VM", "pc") == 4114, "Chip8VM offsetof(pc) == 4114"
)
assert_test(
    ffi.offsetof("Chip8VM", "gfx") == 4152, "Chip8VM offsetof(gfx) == 4152"
)
assert_test(
    ffi.offsetof("Chip8VM", "keys") == 6200, "Chip8VM offsetof(keys) == 6200"
)

-- 2. VM Initialization
local chip = chip8.Chip8.new()
assert_test(chip.vm.pc == 0x200, "Initial program counter is 0x200")
assert_test(chip.vm.sp == 0, "Initial stack pointer is 0")
assert_test(chip.vm.memory[0x050] == 0xF0, "COSMAC VIP fontset loaded at 0x050")
assert_test(
    chip.vm.memory[0x050 + 15 * 5] == 0xF0,
    "Font character 'F' loaded at 0x050 + 75"
)

-- 3. Jumps & Subroutines
chip:reset()
chip.vm.memory[0x200] = 0x13
chip.vm.memory[0x201] = 0x45 -- JP 0x345
chip:step()
assert_test(chip.vm.pc == 0x345, "JP 0x345 sets PC to 0x345")

chip.vm.memory[0x345] = 0x24
chip.vm.memory[0x346] = 0x00 -- CALL 0x400
chip:step()
assert_test(
    chip.vm.pc == 0x400 and chip.vm.sp == 1 and chip.vm.stack[0] == 0x347,
    "CALL pushes return address and sets PC"
)

chip.vm.memory[0x400] = 0x00
chip.vm.memory[0x401] = 0xEE -- RET
chip:step()
assert_test(
    chip.vm.pc == 0x347 and chip.vm.sp == 0, "RET restores PC from stack"
)

-- 4. Jump with offset V0 (Bnnn)
chip:reset()
chip.vm.V[0] = 0x15
chip.vm.memory[0x200] = 0xB3
chip.vm.memory[0x201] = 0x00 -- JP V0, 0x300
chip:step()
assert_test(chip.vm.pc == 0x315, "JP V0, 0x300 jumps to 0x300 + V0")

-- 5. Conditional Skips (SE, SNE)
chip:reset()
chip.vm.V[1] = 0x42
chip.vm.V[2] = 0x42
chip.vm.V[3] = 0x99

-- SE V1, 0x42 (match: skip +2 -> 0x204)
chip.vm.memory[0x200] = 0x31
chip.vm.memory[0x201] = 0x42
chip:step()
assert_test(chip.vm.pc == 0x204, "SE Vx, byte skips instruction on match")

-- SE V1, 0x99 (no match: no skip -> 0x206)
chip.vm.memory[0x204] = 0x31
chip.vm.memory[0x205] = 0x99
chip:step()
assert_test(chip.vm.pc == 0x206, "SE Vx, byte does not skip on mismatch")

-- SNE V1, 0x99 (mismatch: skip -> 0x20A)
chip.vm.memory[0x206] = 0x41
chip.vm.memory[0x207] = 0x99
chip:step()
assert_test(chip.vm.pc == 0x20A, "SNE Vx, byte skips instruction on mismatch")

-- SE V1, V2 (equal: skip -> 0x20E)
chip.vm.memory[0x20A] = 0x51
chip.vm.memory[0x20B] = 0x20
chip:step()
assert_test(chip.vm.pc == 0x20E, "SE Vx, Vy skips when registers equal")

-- SNE V1, V3 (not equal: skip -> 0x212)
chip.vm.memory[0x20E] = 0x91
chip.vm.memory[0x20F] = 0x30
chip:step()
assert_test(chip.vm.pc == 0x212, "SNE Vx, Vy skips when registers unequal")

-- 6. Arithmetic & Bitwise Logic
chip:reset()
chip.vm.V[4] = 100
chip.vm.memory[0x200] = 0x74
chip.vm.memory[0x201] = 50 -- ADD V4, 50
chip:step()
assert_test(
    chip.vm.V[4] == 150 and chip.vm.V[0xF] == 0,
    "ADD Vx, byte adds without modifying VF"
)

chip.vm.V[4] = 200
chip.vm.memory[0x202] = 0x74
chip.vm.memory[0x203] = 100 -- ADD V4, 100 -> wraps to 44
chip:step()
assert_test(
    chip.vm.V[4] == 44 and chip.vm.V[0xF] == 0,
    "ADD Vx, byte wraps 8-bit and leaves VF unchanged"
)

-- Bitwise AND, OR, XOR
chip.vm.V[1] = 0x0F
chip.vm.V[2] = 0xF0
chip.vm.memory[0x204] = 0x81
chip.vm.memory[0x205] = 0x21 -- OR V1, V2
chip:step()
assert_test(chip.vm.V[1] == 0xFF, "OR Vx, Vy performs bitwise OR")

chip.vm.memory[0x206] = 0x81
chip.vm.memory[0x207] = 0x22 -- AND V1, V2
chip:step()
assert_test(chip.vm.V[1] == 0xF0, "AND Vx, Vy performs bitwise AND")

chip.vm.memory[0x208] = 0x81
chip.vm.memory[0x209] = 0x23 -- XOR V1, V2
chip:step()
assert_test(chip.vm.V[1] == 0x00, "XOR Vx, Vy performs bitwise XOR")

-- Shift SHR / SHL
chip.vm.V[5] = 0x81 -- 1000 0001
chip.vm.memory[0x20A] = 0x85
chip.vm.memory[0x20B] = 0x56 -- SHR V5, V5
chip:step()
assert_test(
    chip.vm.V[5] == 0x40 and chip.vm.V[0xF] == 1,
    "SHR shifts right and puts LSB into VF"
)

chip.vm.V[5] = 0x81 -- 1000 0001
chip.vm.memory[0x20C] = 0x85
chip.vm.memory[0x20D] = 0x5E -- SHL V5, V5
chip:step()
assert_test(
    chip.vm.V[5] == 0x02 and chip.vm.V[0xF] == 1,
    "SHL shifts left and puts MSB into VF"
)

-- 7. Timers & 60 Hz Tick
chip:reset()
chip.vm.V[0] = 30
chip.vm.memory[0x200] = 0xF0
chip.vm.memory[0x201] = 0x15 -- LD DT, V0
chip:step()
assert_test(chip.vm.delay_timer == 30, "LD DT, Vx sets delay timer")

chip.vm.memory[0x202] = 0xF0
chip.vm.memory[0x203] = 0x18 -- LD ST, V0
chip:step()
assert_test(chip.vm.sound_timer == 30, "LD ST, Vx sets sound timer")

local beep = chip:tick_60hz()
assert_test(
    beep == true and chip.vm.delay_timer == 29 and chip.vm.sound_timer == 29,
    "60 Hz tick decrements DT/ST and triggers beep"
)

-- 8. Memory LD [I], Vx and LD Vx, [I]
chip:reset()
chip.vm.I = 0x500
chip.vm.V[0] = 11
chip.vm.V[1] = 22
chip.vm.V[2] = 33
chip.vm.memory[0x200] = 0xF2
chip.vm.memory[0x201] = 0x55 -- LD [I], V2
chip:step()
assert_test(
    chip.vm.memory[0x500] == 11
        and chip.vm.memory[0x501] == 22
        and chip.vm.memory[0x502] == 33,
    "LD [I], Vx writes V0..Vx to memory"
)

chip.vm.V[0] = 0
chip.vm.V[1] = 0
chip.vm.V[2] = 0
chip.vm.I = 0x500
chip.vm.memory[0x202] = 0xF2
chip.vm.memory[0x203] = 0x65 -- LD V2, [I]
chip:step()
assert_test(
    chip.vm.V[0] == 11 and chip.vm.V[1] == 22 and chip.vm.V[2] == 33,
    "LD Vx, [I] reads memory into V0..Vx"
)

-- 9. Graphics Drawing (Dxyn) & CLS (00E0)
chip:reset()
chip.vm.I = 0x300
chip.vm.memory[0x300] = 0xAA -- 10101010
chip.vm.V[0] = 4
chip.vm.V[1] = 2
chip.vm.memory[0x200] = 0xD0
chip.vm.memory[0x201] = 0x11 -- DRW V0, V1, 1
chip:step()
assert_test(chip.vm.V[0xF] == 0, "Fresh sprite draw sets VF = 0")
assert_test(
    chip.vm.gfx[2 * 64 + 4] == 1 and chip.vm.gfx[2 * 64 + 5] == 0,
    "Pattern 10101010 drawn accurately"
)

-- Overwriting same sprite toggles pixels off and sets collision VF = 1
chip.vm.memory[0x202] = 0xD0
chip.vm.memory[0x203] = 0x11
chip:step()
assert_test(
    chip.vm.V[0xF] == 1, "Collision correctly detected on overwrite (VF = 1)"
)
assert_test(chip.vm.gfx[2 * 64 + 4] == 0, "Pixels toggled off by XOR")

-- CLS instruction
chip.vm.memory[0x204] = 0xD0
chip.vm.memory[0x205] = 0x11 -- Draw again
chip:step()
chip.vm.memory[0x206] = 0x00
chip.vm.memory[0x207] = 0xE0 -- CLS
chip:step()
local set_pixels = 0
for i = 0, 64 * 32 - 1 do
    if chip.vm.gfx[i] == 1 then set_pixels = set_pixels + 1 end
end
assert_test(set_pixels == 0, "CLS clears all 2048 display pixels")

-- 10. Keypad Input & Skip Instructions (Ex9E, ExA1)
chip:reset()
chip.vm.V[0] = 0x5 -- Key 5
chip.vm.memory[0x200] = 0xE0
chip.vm.memory[0x201] = 0x9E -- SKP V0 (skip if pressed)
chip:step()
assert_test(chip.vm.pc == 0x202, "SKP does not skip when key is not pressed")

chip:press_key(0x5)
chip.vm.memory[0x202] = 0xE0
chip.vm.memory[0x203] = 0x9E -- SKP V0 (pressed)
chip:step()
assert_test(chip.vm.pc == 0x206, "SKP skips instruction when key is pressed")

chip.vm.memory[0x206] = 0xE0
chip.vm.memory[0x207] = 0xA1 -- SKNP V0 (skip if not pressed)
chip:step()
assert_test(chip.vm.pc == 0x208, "SKNP does not skip when key is pressed")

-- 11. Builtin ROMs Loading
for _, key in ipairs(
    { "ibm", "pong", "brix", "tetris", "ufo", "corax", "maze" }
) do
    local ok = chip:load_builtin(key)
    assert_test(
        ok == true and chip.current_rom_key == key,
        "Builtin ROM '" .. key .. "' loaded successfully"
    )
end

-- 12. Corax+ Diagnostic Opcode Suite (50,000 steps)
local corax_passed, corax_failed = chip8.run_corax_diagnostic(chip)
assert_test(
    corax_passed == 22 and corax_failed == 0,
    string.format(
        "Corax+ passes all 22 opcode checks (%d passed, %d failed)",
        corax_passed, corax_failed
    )
)

-- 13. Terminal Frame Column Width Checks
local function check_frame_width(frame_text, mode_name)
    local l_idx = 0
    for line in frame_text:gmatch("[^\r\n]+") do
        l_idx = l_idx + 1
        local plain = line:gsub("\27%[[%d;]*m", "")
        local w = 0
        local i = 1
        while i <= #plain do
            local b = plain:byte(i)
            if b < 128 then w = w + 1; i = i + 1
            elseif b >= 192 and b < 224 then w = w + 1; i = i + 2
            elseif b >= 224 and b < 240 then w = w + 1; i = i + 3
            elseif b >= 240 then w = w + 2; i = i + 4
            else i = i + 1 end
        end
        assert(
            w == 80,
            string.format(
                "[%s] Line %d width is %d != 80: '%s'",
                mode_name, l_idx, w, plain
            )
        )
    end
    return l_idx
end

chip.use_ascii = false
local lines_u = check_frame_width(chip:render_frame(), "Unicode")
assert_test(
    lines_u == 24, "Unicode frame renders exactly 24 lines of 80-column text"
)

chip.use_ascii = true
local lines_a = check_frame_width(chip:render_frame(), "ASCII")
assert_test(
    lines_a == 24,
    "ASCII fallback frame renders exactly 24 lines of 80-column text"
)

-- 14. Hotkeys must not shadow the hex keypad
for key in pairs(chip8.KEY_MAP) do
    assert_test(
        chip8.HOTKEYS[key] == nil,
        "Keypad key '" .. key .. "' is not taken by a hotkey"
    )
end

-- 15. Built-in ROM data must be complete
for key, rom in pairs(chip8.BUILTIN_ROMS) do
    assert_test(
        #rom.data / 2 == rom.size,
        "ROM '" .. key .. "' data matches its declared size"
    )
end

-- 16. Tetris must keep running and draw its playfield
chip:load_builtin("tetris")
local tetris_running = true
for cycle = 1, 20000 do
    if cycle % 12 == 0 then
        chip:tick_60hz()
    end
    tetris_running = tetris_running and chip:step()
end
assert_test(tetris_running, "Tetris runs without leaving memory")
assert_test(
    chip.vm.gfx[26] == 1 and chip.vm.gfx[37] == 1,
    "Tetris draws both playfield walls"
)

-- 17. A failure in the main loop must still restore the terminal
--- Run the interactive loop without a terminal. `overrides` replaces Terminal
--- methods for the duration. Returns what run_interactive returned.
local function run_headless(overrides)
    local terminal = chip8.Terminal
    local stubs = {
        enable_raw_mode = function() end,
        disable_raw_mode = function() end,
        sleep_ms = function() end,
    }
    for name, stub in pairs(overrides) do
        stubs[name] = stub
    end

    local saved = {}
    for name, stub in pairs(stubs) do
        saved[name] = terminal[name]
        terminal[name] = stub
    end
    local saved_write = io.write
    -- Keep screen escapes out of the test output.
    io.write = function() end -- luacheck: ignore 122
    local call_ok, ok, err = pcall(chip.run_interactive, chip)
    io.write = saved_write -- luacheck: ignore 122
    for name, method in pairs(saved) do
        terminal[name] = method
    end

    if not call_ok then
        error(ok)
    end
    return ok, err
end

local was_restored = false
local loop_ok, loop_error = run_headless({
    disable_raw_mode = function()
        was_restored = true
    end,
    read_key = function()
        error("simulated input failure")
    end,
})
assert_test(was_restored, "Terminal is restored when the main loop fails")
assert_test(
    loop_ok == nil and loop_error:find("simulated input failure", 1, true),
    "Main loop failure is returned to the caller"
)

-- 18. Non-ASCII input must be ignored, not crash the emulator
if ffi.os ~= "Windows" then
    local pipe = io.popen(
        "(printf '\\303'; sleep 0.3; printf '\\033')"
        .. " | timeout 5 luajit ffi_chip8.lua 2>&1"
    )
    local output = pipe:read("*a")
    pipe:close()
    assert_test(
        output:find("terminated gracefully", 1, true),
        "Non-ASCII key byte is ignored"
    )
end

-- 19. Memory access through I must wrap at 4 KB, not leave the array
local LAST_ADDRESS = 0xFFF

--- Run one instruction with I at the last byte of memory.
local function step_at_memory_end(opcode_high, opcode_low)
    chip.vm.pc = 0x200
    chip.vm.memory[0x200] = opcode_high
    chip.vm.memory[0x201] = opcode_low
    chip.vm.I = LAST_ADDRESS
    chip:step()
end

chip:reset()
chip.vm.V[0] = 0xAA
chip.vm.V[1] = 0xBB
step_at_memory_end(0xF1, 0x55)
assert_test(
    chip.vm.memory[LAST_ADDRESS] == 0xAA and chip.vm.memory[0] == 0xBB,
    "LD [I], Vx wraps to address 0"
)
assert_test(chip.vm.V[0] == 0xAA, "LD [I], Vx does not overwrite registers")

chip:reset()
chip.vm.memory[LAST_ADDRESS] = 0x11
chip.vm.memory[0] = 0x22
step_at_memory_end(0xF1, 0x65)
assert_test(
    chip.vm.V[0] == 0x11 and chip.vm.V[1] == 0x22,
    "LD Vx, [I] wraps to address 0"
)

chip:reset()
chip.vm.V[2] = 237
step_at_memory_end(0xF2, 0x33)
assert_test(
    chip.vm.memory[LAST_ADDRESS] == 2
        and chip.vm.memory[0] == 3
        and chip.vm.memory[1] == 7,
    "LD B, Vx wraps to address 0"
)

chip:reset()
chip.vm.memory[0] = 0x80
step_at_memory_end(0xD0, 0x02)
assert_test(chip.vm.gfx[64] == 1, "DRW reads sprite rows wrapped to address 0")

-- 20. The CPU and the timers must run at their nominal speed
--- Run for `seconds` of simulated time. Returns CPU steps and timer ticks.
local function count_steps_and_ticks(cpu_hz, seconds)
    local loop_seconds = 0.0023
    local now = 0
    local steps, ticks = 0, 0

    chip:load_builtin("ibm")
    chip.cpu_hz = cpu_hz
    chip.step = function()
        steps = steps + 1
        return true
    end
    chip.tick_60hz = function()
        ticks = ticks + 1
        return false
    end
    run_headless({
        get_time_sec = function()
            now = now + loop_seconds
            return now
        end,
        read_key = function()
            if now > seconds then
                return "\27"
            end
            return nil
        end,
    })
    chip.step = nil
    chip.tick_60hz = nil
    return steps, ticks
end

for _, cpu_hz in ipairs({ 300, 700, 3000 }) do
    local steps, ticks = count_steps_and_ticks(cpu_hz, 10)
    assert_test(
        math.abs(steps / 10 - cpu_hz) < cpu_hz * 0.01,
        string.format("CPU runs at %d Hz (measured %d)", cpu_hz, steps / 10)
    )
    assert_test(
        math.abs(ticks / 10 - 60) < 0.6,
        string.format("Timers run at 60 Hz (measured %.1f)", ticks / 10)
    )
end

-- 21. Reset must restore a ROM that was loaded from a file
--- Return a read_key stub that types `keys` one by one, then quits.
local function type_keys(keys)
    local position = 0
    return function()
        position = position + 1
        if position > #keys then
            return "\27"
        end
        return keys:sub(position, position)
    end
end

local rom_path = os.tmpname()
local rom_file = assert(io.open(rom_path, "wb"))
rom_file:write("\96\1\18\0") -- LD V0, 1; JP 0x200
rom_file:close()
assert(chip:load_rom_file(rom_path))
os.remove(rom_path)
chip.vm.memory[0x200] = 0
run_headless({ read_key = type_keys("\127") })
assert_test(
    chip.vm.memory[0x200] == 0x60 and chip.current_rom_key == "file",
    "Reset reloads a ROM that came from a file"
)

-- 22. Bad command lines must fail with a clear message
--- Run the emulator with `arguments`. Returns whether it exited with status
--- 0 and everything it printed.
local function run_emulator(arguments)
    local output_path = os.tmpname()
    local status = os.execute(
        "luajit ffi_chip8.lua " .. arguments .. " > " .. output_path .. " 2>&1"
    )
    local output_file = assert(io.open(output_path, "rb"))
    local output = output_file:read("*a")
    output_file:close()
    os.remove(output_path)
    return status == 0 or status == true, output
end

--- Write `size` zero bytes to a temporary ROM file and return its path.
local function write_blank_rom(size)
    local path = os.tmpname()
    local file = assert(io.open(path, "wb"))
    file:write(("\0"):rep(size))
    file:close()
    return path
end

local oversized_rom = write_blank_rom(3585)
local empty_rom = write_blank_rom(0)
local largest_rom = write_blank_rom(3584)
local bad_command_lines = {
    { "--rom nope", "unknown ROM 'nope'" },
    { "--rom", "--rom needs a value" },
    { "--rom --snapshot", "--rom needs a value" },
    { "--theme 9", "--theme must be a whole number from 1 to 5" },
    { "--theme 0", "--theme must be" },
    { "--theme 1.5", "--theme must be" },
    { "--speed abc", "--speed must be a whole number from 100 to 3000" },
    { "--speed 0", "--speed must be" },
    { "--bogus", "unknown option '--bogus'" },
    { "one.ch8 two.ch8", "only one ROM file" },
    { "missing.ch8", "missing.ch8" },
    { ".", "read ROM file" },
    { oversized_rom, "3585 bytes" },
    { empty_rom, "is empty" },
}
for _, case in ipairs(bad_command_lines) do
    local arguments, message = case[1], case[2]
    local succeeded, output = run_emulator("--snapshot " .. arguments)
    assert_test(
        not succeeded and output:find(message, 1, true),
        "Rejects '" .. arguments .. "'"
    )
end
assert_test(
    (run_emulator("--snapshot " .. largest_rom)),
    "Accepts a ROM that exactly fills the memory"
)
os.remove(oversized_rom)
os.remove(empty_rom)
os.remove(largest_rom)
assert_test(
    (run_emulator("--snapshot --rom PONG --theme 5 --speed 3000")),
    "Accepts valid options"
)

-- 23. Every typed key must arrive, and escape sequences must be ignored
--- Split `input` the way read_key does. Returns the keys joined by spaces.
local function split_keys(input)
    local keys = {}
    local key
    while input ~= "" do
        key, input = chip8.Terminal.take_key(input)
        keys[#keys + 1] = key == "\27" and "ESC" or key
    end
    return table.concat(keys, " ")
end

assert_test(split_keys("qwe") == "q w e", "Keys typed together all arrive")
assert_test(split_keys("\27") == "ESC", "A lone Esc is a key")
assert_test(split_keys("\27[Aq") == "q", "Arrow keys are ignored")
assert_test(split_keys("\27OPq") == "q", "Function keys are ignored")
assert_test(split_keys("\27[1;5Cq") == "q", "Ctrl-arrow keys are ignored")
assert_test(split_keys("\27[3~q") == "q", "The Delete key is ignored")

if ffi.os ~= "Windows" then
    local pipe = io.popen(
        "(printf 'mm\\033[A'; sleep 0.3)"
        .. " | timeout 5 luajit ffi_chip8.lua 2>&1"
    )
    local output = pipe:read("*a")
    pipe:close()
    assert_test(
        output:find("- Brix ", 1, true),
        "Two keys read at once are both handled"
    )
    assert_test(
        output:find("terminated gracefully", 1, true),
        "The emulator quits when its input is closed"
    )
end

-- 24. struct termios must match the layout of each system
--- Declare the termios struct of `os_name` under its own name and return
--- that name.
local function declare_termios(os_name)
    local struct_name = "struct termios_" .. os_name:lower()
    local definition = chip8.build_termios_cdef(os_name)
    ffi.cdef((definition:gsub("struct termios", struct_name)))
    return struct_name
end

if ffi.os ~= "Windows" and ffi.abi("64bit") then
    -- Offsets come from the C headers of each system.
    local layouts = {
        { os = "Linux", size = 60, cc = 17, ispeed = 52 },
        { os = "OSX", size = 72, cc = 32, ispeed = 56 },
        { os = "BSD", size = 44, cc = 16, ispeed = 36 },
    }
    for _, layout in ipairs(layouts) do
        local struct_name = declare_termios(layout.os)
        assert_test(
            ffi.sizeof(struct_name) == layout.size
                and ffi.offsetof(struct_name, "c_cc") == layout.cc
                and ffi.offsetof(struct_name, "c_ispeed") == layout.ispeed,
            "termios layout for " .. layout.os
        )
    end
end

-- 25. A termination signal must not leave the terminal in raw mode
if ffi.os ~= "Windows" then
    local pipe = io.popen(
        "sleep 1 | timeout 0.5 luajit ffi_chip8.lua 2>&1"
    )
    local output = pipe:read("*a")
    pipe:close()
    assert_test(
        output:find("\27[?25h", 1, true),
        "The terminal is restored after SIGTERM"
    )
end

-- 26. The Corax+ check must notice a broken CPU
local real_step = chip.step
chip.step = function(self)
    local result = real_step(self)
    if bit.rshift(self.last_opcode, 12) == 8 then
        self.vm.V[0] = 0
        self.vm.V[5] = 0
        self.vm.V[6] = 0
        self.vm.V[7] = 0
    end
    return result
end
local _, broken_failures = chip8.run_corax_diagnostic(chip)
chip.step = nil
assert_test(broken_failures > 0, "Corax+ reports failures on a broken CPU")

-- 27. VF after the 8xy_ instructions, which Corax+ hardly checks
--- Run 8xyn with x = 1 and y = 2, starting with VF = 7.
--- Returns Vx and VF.
local function run_arithmetic(operation, vx, vy)
    chip:reset()
    chip.vm.V[1] = vx
    chip.vm.V[2] = vy
    chip.vm.V[0xF] = 7
    chip.vm.memory[0x200] = 0x81
    chip.vm.memory[0x201] = 0x20 + operation
    chip:step()
    return chip.vm.V[1], chip.vm.V[0xF]
end

local arithmetic_cases = {
    -- name, operation, vx, vy, expected Vx, expected VF
    { "LD keeps VF", 0x0, 1, 9, 9, 7 },
    { "OR clears VF", 0x1, 0x0F, 0xF0, 0xFF, 0 },
    { "AND clears VF", 0x2, 0x3C, 0x0F, 0x0C, 0 },
    { "XOR clears VF", 0x3, 0xFF, 0x0F, 0xF0, 0 },
    { "ADD without carry", 0x4, 200, 55, 255, 0 },
    { "ADD with carry", 0x4, 200, 56, 0, 1 },
    { "SUB of equal values", 0x5, 5, 5, 0, 1 },
    { "SUB with borrow", 0x5, 5, 6, 255, 0 },
    { "SUBN of equal values", 0x7, 5, 5, 0, 1 },
    { "SUBN with borrow", 0x7, 6, 5, 255, 0 },
}
for _, case in ipairs(arithmetic_cases) do
    local vx, vf = run_arithmetic(case[2], case[3], case[4])
    assert_test(vx == case[5] and vf == case[6], case[1])
end

-- 28. Random numbers must differ between runs
local _, first_maze = run_emulator("--snapshot --ascii --rom maze")
local _, second_maze = run_emulator("--snapshot --ascii --rom maze")
assert_test(first_maze ~= second_maze, "Maze differs on every run")

-- 29. Quirks must follow one machine consistently
local shift_right, shift_right_vf = run_arithmetic(0x6, 0x10, 0x05)
assert_test(
    shift_right == 0x02 and shift_right_vf == 1,
    "COSMAC VIP: SHR shifts Vy into Vx"
)

chip.quirks = chip8.QUIRK_PRESETS.schip
shift_right, shift_right_vf = run_arithmetic(0x6, 0x10, 0x05)
assert_test(
    shift_right == 0x08 and shift_right_vf == 0,
    "SUPER-CHIP: SHR shifts Vx in place"
)
local _, or_vf = run_arithmetic(0x1, 1, 2)
assert_test(or_vf == 7, "SUPER-CHIP: OR keeps VF")
step_at_memory_end(0xF1, 0x65)
assert_test(chip.vm.I == LAST_ADDRESS, "SUPER-CHIP: LD Vx, [I] keeps I")
chip.quirks = chip8.QUIRK_PRESETS.vip

assert_test(
    (run_emulator("--snapshot --quirks schip")), "Accepts --quirks schip"
)
local quirks_ok, quirks_output = run_emulator("--snapshot --quirks nope")
assert_test(
    not quirks_ok and quirks_output:find("vip or schip", 1, true),
    "Rejects unknown quirks"
)

-- 30. A sound must ring the bell once, not on every tick
chip:reset()
chip.vm.sound_timer = 3
local bell_count = 0
for _ = 1, 5 do
    if chip:tick_60hz() then
        bell_count = bell_count + 1
    end
end
assert_test(bell_count == 1, "One sound rings the bell once")
chip.vm.sound_timer = 1
assert_test(chip:tick_60hz(), "The next sound rings the bell again")

-- 31. Drawing a frame must not scroll an 80x24 terminal
if ffi.os ~= "Windows" then
    local pipe = io.popen("sleep 0.4 | timeout 5 luajit ffi_chip8.lua 2>&1")
    local output = pipe:read("*a")
    pipe:close()
    local frame = output:match("\27%[H([^\27].-)\27%[%?2026l")
    local _, line_breaks = (frame or ""):gsub("\n", "")
    assert_test(line_breaks == 23, "A frame uses 24 rows and does not scroll")
end

-- 32. The status line must show the CPU state
chip:reset()
chip.use_ascii = true
chip.vm.memory[0x200] = 0x61
chip.vm.memory[0x201] = 0x2A -- LD V1, 0x2A
chip:step()
local running_frame = chip:render_frame()
assert_test(
    running_frame:find("RUNNING  LD   V1, 0x2A", 1, true),
    "Status line shows the state and the last instruction"
)
assert_test(not running_frame:find("BEEP", 1, true), "No sound, no BEEP")
chip.paused = true
chip.vm.sound_timer = 5
local paused_frame = chip:render_frame()
assert_test(paused_frame:find("PAUSED", 1, true), "Status line shows PAUSED")
assert_test(paused_frame:find("BEEP", 1, true), "Status line shows BEEP")
check_frame_width(paused_frame, "Status line")
chip.use_ascii = false
check_frame_width(chip:render_frame(), "Unicode status line")
chip.paused = false

-- 33. A renamed copy of the script must still run
local copy_path = os.tmpname()
local source_file = assert(io.open("ffi_chip8.lua", "rb"))
local copy_file = assert(io.open(copy_path, "wb"))
copy_file:write(source_file:read("*a"))
copy_file:close()
source_file:close()
local copy_pipe = io.popen("luajit " .. copy_path .. " --help")
local copy_output = copy_pipe:read("*a")
copy_pipe:close()
os.remove(copy_path)
assert_test(
    copy_output:find("Usage:", 1, true), "A renamed copy of the script runs"
)

print(string.format("\nTest Summary: %d / %d tests passed.", passed, passed))
print("\27[1;32mALL CHIP-8 TESTS PASSED SUCCESSFULLY!\27[0m\n")
os.exit(0)
