#!/usr/bin/env luajit
--[[
    ffi_chip8.lua
    Retro Chip-8 CPU Emulator & Virtual Machine in pure LuaJIT FFI.

    Features:
      - Complete 35-opcode Chip-8 CPU emulator with a choice of COSMAC VIP or
        SUPER-CHIP behavior.
      - 64x32 monochrome display rendered with Unicode half-blocks (▀/▄/█) or ASCII.
      - Standard COSMAC VIP font set and 16-key hexadecimal keypad mapping.
      - 60 Hz hardware delay and sound timers.
      - 7 Built-in classic ROMs (IBM Logo, Corax+ Diagnostic, Pong, Brix, UFO,
        Tetris, Maze).
      - External .ch8 ROM file loading support.
      - Built-in CPU disassembler, register inspector, and color theme switcher.
      - Zero external C library dependencies: pure LuaJIT FFI with POSIX / Win32
        console I/O.
      - Pixel-perfect 80x24 terminal layout.
--]]

local ffi = require("ffi")
local bit = require("bit")

-- =============================================================================
-- 1. FFI C DEFINITIONS & CONSTANTS
-- =============================================================================
local is_windows = (ffi.os == "Windows")

-- Values from the system headers; they differ between systems.
local POSIX_CONSTANTS = {
    Linux = {
        ISIG = 0x0001,
        ICANON = 0x0002,
        ECHO = 0x0008,
        VTIME = 5,
        VMIN = 6,
        CLOCK = 1, -- CLOCK_MONOTONIC
        SIG_BLOCK = 0,
        SIG_SETMASK = 2,
    },
    OSX = {
        ISIG = 0x0080,
        ICANON = 0x0100,
        ECHO = 0x0008,
        VMIN = 16,
        VTIME = 17,
        CLOCK = 6, -- CLOCK_MONOTONIC
        SIG_BLOCK = 1,
        SIG_SETMASK = 3,
    },
    BSD = {
        ISIG = 0x0080,
        ICANON = 0x0100,
        ECHO = 0x0008,
        VMIN = 16,
        VTIME = 17,
        -- CLOCK_REALTIME: the monotonic clock's number differs between BSDs
        CLOCK = 0,
        SIG_BLOCK = 1,
        SIG_SETMASK = 3,
    },
}
local POSIX = POSIX_CONSTANTS[ffi.os] or POSIX_CONSTANTS.Linux
-- SIGHUP, SIGINT, SIGQUIT and SIGTERM have these numbers on every system.
local EXIT_SIGNALS = { 1, 2, 3, 15 }
-- Room for the largest sigset_t (128 bytes on Linux), aligned for any of them.
local SIGNAL_SET_TYPE = "uint64_t[16]"

--- Return the C definition of struct termios for `os_name` (an ffi.os value).
--- A wrong layout shifts every field and lets tcgetattr overrun the buffer.
local function build_termios_cdef(os_name)
    local flag_type = "unsigned int"
    local line_field = "unsigned char c_line;"
    local control_char_count = 32
    if os_name == "OSX" or os_name == "BSD" then
        line_field = ""
        control_char_count = 20
    end
    if os_name == "OSX" then
        flag_type = "unsigned long"
    end

    local definition = [[
        struct termios {
            FLAG_TYPE c_iflag;
            FLAG_TYPE c_oflag;
            FLAG_TYPE c_cflag;
            FLAG_TYPE c_lflag;
            LINE_FIELD
            unsigned char c_cc[CC_COUNT];
            FLAG_TYPE c_ispeed;
            FLAG_TYPE c_ospeed;
        };
    ]]
    return (definition:gsub("[A-Z]+_[A-Z]+", {
        FLAG_TYPE = flag_type,
        LINE_FIELD = line_field,
        CC_COUNT = tostring(control_char_count),
    }))
end

ffi.cdef[[
    typedef struct {
        uint8_t  memory[4096];
        uint8_t  V[16];
        uint16_t I;
        uint16_t pc;
        uint8_t  delay_timer;
        uint8_t  sound_timer;
        uint16_t stack[16];
        uint16_t sp;
        uint8_t  gfx[64 * 32];
        uint8_t  keys[16];
        uint32_t cycle_count;
    } Chip8VM;
]]

if is_windows then
    ffi.cdef[[
        typedef void* HANDLE;
        typedef unsigned long DWORD;
        typedef int BOOL;

        typedef struct _COORD {
            short X;
            short Y;
        } COORD;

        typedef struct _KEY_EVENT_RECORD {
            BOOL bKeyDown;
            unsigned short wRepeatCount;
            unsigned short wVirtualKeyCode;
            unsigned short wVirtualScanCode;
            union {
                unsigned short UnicodeChar;
                char           AsciiChar;
            } uChar;
            DWORD dwControlKeyState;
        } KEY_EVENT_RECORD;

        typedef struct _INPUT_RECORD {
            unsigned short EventType;
            union {
                KEY_EVENT_RECORD KeyEvent;
            } Event;
        } INPUT_RECORD;

        HANDLE GetStdHandle(DWORD nStdHandle);
        BOOL GetConsoleMode(HANDLE hConsoleHandle, DWORD *lpMode);
        BOOL SetConsoleMode(HANDLE hConsoleHandle, DWORD dwMode);
        BOOL GetNumberOfConsoleInputEvents(
            HANDLE hConsoleInput, DWORD *lpcNumberOfEvents);
        BOOL ReadConsoleInputA(
            HANDLE hConsoleInput, INPUT_RECORD *lpBuffer, DWORD nLength,
            DWORD *lpNumberOfEventsRead);
        void Sleep(DWORD dwMilliseconds);
        BOOL Beep(DWORD dwFreq, DWORD dwDuration);
    ]]
else
    ffi.cdef(build_termios_cdef(ffi.os))
    ffi.cdef[[
        struct pollfd {
            int   fd;
            short events;
            short revents;
        };

        struct timespec {
            long tv_sec;
            long tv_nsec;
        };

        int tcgetattr(int fd, struct termios *termios_p);
        int tcsetattr(int fd, int optional_actions,
            const struct termios *termios_p);
        int poll(struct pollfd *fds, unsigned long nfds, int timeout);
        long read(int fd, void *buf, unsigned long count);
        int nanosleep(const struct timespec *req, struct timespec *rem);
        int clock_gettime(int clk_id, struct timespec *tp);

        int sigemptyset(void *set);
        int sigaddset(void *set, int signal_number);
        int sigismember(const void *set, int signal_number);
        int sigpending(void *set);
        int sigprocmask(int how, const void *set, void *old_set);
    ]]
end

local CHIP8_WIDTH  = 64
local CHIP8_HEIGHT = 32
local FONTSET_ADDR = 0x050
local PROGRAM_ADDR = 0x200
local MEMORY_SIZE = 4096
local ADDRESS_MASK = 0x0FFF
local MAX_ROM_SIZE = MEMORY_SIZE - PROGRAM_ADDR
local TIMER_HZ = 60
local DEFAULT_SPEED_HZ = 700
local MIN_SPEED_HZ = 100
local MAX_SPEED_HZ = 3000
local SPEED_STEP_HZ = 100
-- After a stall, catch up on at most this much emulated time.
local MAX_CATCH_UP_SEC = 0.1

local INPUT_BUFFER_SIZE = 64
-- How long to wait for the rest of an escape sequence after its first bytes.
local ESCAPE_TIMEOUT_MS = 25
local END_OF_INPUT = "\4"

local FONTSET = {
    0xF0, 0x90, 0x90, 0x90, 0xF0, -- 0
    0x20, 0x60, 0x20, 0x20, 0x70, -- 1
    0xF0, 0x10, 0xF0, 0x80, 0xF0, -- 2
    0xF0, 0x10, 0xF0, 0x10, 0xF0, -- 3
    0x90, 0x90, 0xF0, 0x10, 0x10, -- 4
    0xF0, 0x80, 0xF0, 0x10, 0xF0, -- 5
    0xF0, 0x80, 0xF0, 0x90, 0xF0, -- 6
    0xF0, 0x10, 0x20, 0x40, 0x40, -- 7
    0xF0, 0x90, 0xF0, 0x90, 0xF0, -- 8
    0xF0, 0x90, 0xF0, 0x10, 0xF0, -- 9
    0xF0, 0x90, 0xF0, 0x90, 0x90, -- A
    0xE0, 0x90, 0xE0, 0x90, 0xE0, -- B
    0xF0, 0x80, 0x80, 0x80, 0xF0, -- C
    0xE0, 0x90, 0x90, 0x90, 0xE0, -- D
    0xF0, 0x80, 0xF0, 0x80, 0xF0, -- E
    0xF0, 0x80, 0xF0, 0x80, 0x80  -- F
}

-- Standard Keypad Mapping (QWERTY -> Chip-8 Hex)
-- 1 2 3 4  -> 1 2 3 C
-- Q W E R  -> 4 5 6 D
-- A S D F  -> 7 8 9 E
-- Z X C V  -> A 0 B F
local KEY_MAP = {
    ['1'] = 0x1, ['2'] = 0x2, ['3'] = 0x3, ['4'] = 0xC,
    ['q'] = 0x4, ['w'] = 0x5, ['e'] = 0x6, ['r'] = 0xD,
    ['a'] = 0x7, ['s'] = 0x8, ['d'] = 0x9, ['f'] = 0xE,
    ['z'] = 0xA, ['x'] = 0x0, ['c'] = 0xB, ['v'] = 0xF,
    ['Q'] = 0x4, ['W'] = 0x5, ['E'] = 0x6, ['R'] = 0xD,
    ['A'] = 0x7, ['S'] = 0x8, ['D'] = 0x9, ['F'] = 0xE,
    ['Z'] = 0xA, ['X'] = 0x0, ['C'] = 0xB, ['V'] = 0xF,
}

-- Emulator hotkeys. None may also appear in KEY_MAP: hotkeys are checked
-- first, so a shared key would never reach the running game.
local HOTKEYS = {
    ["\27"] = "quit",
    ["\3"] = "quit", -- Ctrl-C arrives as a byte because ISIG is off
    ["\4"] = "quit", -- Ctrl-D; read_key also returns it at end of input
    [" "] = "pause",
    ["n"] = "step",
    ["N"] = "step",
    ["."] = "step",
    ["\8"] = "reset", -- Backspace is 0x08 or 0x7F, depending on terminal
    ["\127"] = "reset",
    ["m"] = "next_rom",
    ["M"] = "next_rom",
    ["\t"] = "theme",
    ["+"] = "faster",
    ["="] = "faster",
    ["-"] = "slower",
    ["_"] = "slower",
}

-- Instructions that behave differently on the two original machines.
local QUIRK_PRESETS = {
    vip = {
        shift_vy = true,         -- 8xy6 and 8xyE shift Vy into Vx
        load_store_inc_i = true, -- Fx55 and Fx65 advance I
        logic_resets_vf = true,  -- 8xy1, 8xy2 and 8xy3 set VF to 0
    },
    schip = {
        shift_vy = false,
        load_store_inc_i = false,
        logic_resets_vf = false,
    },
}

-- Color themes for phosphor display
local COLOR_THEMES = {
    {
        name = "Green Phosphor",
        fg = "\27[38;2;50;255;50m",
        bg = "\27[48;2;10;30;10m"
    },
    {
        name = "Amber Gold",
        fg = "\27[38;2;255;180;0m",
        bg = "\27[48;2;30;20;5m"
    },
    {
        name = "Cyber Cyan",
        fg = "\27[38;2;0;230;255m",
        bg = "\27[48;2;5;25;35m"
    },
    {
        name = "Monochrome",
        fg = "\27[38;2;240;240;240m",
        bg = "\27[48;2;20;20;20m"
    },
    {
        name = "Matrix Neon",
        fg = "\27[38;2;0;255;120m",
        bg = "\27[48;2;0;20;10m"
    },
}

-- =============================================================================
-- 2. EMBEDDED BUILT-IN ROMS
-- =============================================================================
local BUILTIN_ROMS = {
    ["ibm"] = {
        title = "IBM Logo",
        desc  = "Iconic IBM graphic display test",
        size  = 132,
        data  =
            "00e0a22a600c6108d01f7009a239d01fa2487008d01f7004a257d01f7008a266d01f7008a275d01f1228ff00ff003c003c003c003c00ff00ffff00ff0038003f003f003800ff00ff8000e000e00080008000e000e00080f800fc003e003f003b003900f800f8030007000f00bf00fb00f300e30043e505e2008507810180028007e106e7"
    },
    ["corax"] = {
        title = "Corax+ Diagnostic",
        desc  = "Full Chip-8 opcode validation test",
        size  = 761,
        data  =
            "120a600100ee600212a600e068326b1aa4f1d8b4683aa4f5d8b4680269066a0b6b01652a662ba4b5d8b4a4edd9b4a4a5362ba4a1dab46b06a4b9d8b4a4edd9b4a4a1452aa4a5dab46b0ba4bdd8b4a4edd9b4a4a15560a4a5dab46b10a4c5d8b4a4edd9b4a4a176ff462aa4a5dab47b05a4cdd8b4a4edd9b4a4a19560a4a5dab47b05a4add8b4a4edd9b4a4a51290a4a1dab4681269166a1b6b01a4b1d8b4a4edd9b460002202a4a54000a4a1dab47b05a4a9d8b4a4e1d9b4a4a54002a4a13000dab47b05a4c9d8b4a4a9d9b4a4a1652a67008750472aa4a5dab47b05a4c9d8b4a4add9b4a4a1660b672a8761472ba4a5dab47b05a4c9d8b4a4b1d9b4a4a16678671f87624718a4a5dab47b05a4c9d8b4a4b5d9b4a4a16678671f87634767a4a5dab4682269266a2b6b01a4c9d8b4a4b9d9b4a4a1668c678c87644718a4a5dab47b05a4c9d8b4a4bdd9b4a4a1668c6778876547eca4a5dab47b05a4c9d8b4a4c5d9b4a4a16678678c876747eca4a5dab47b05a4c9d8b4a4c1d9b4a4a1660f86664607a4a5dab47b05a4c9d8b4a4e1d9b4a4a166e0866e46c0a4a5dab47b05a4e5d8b4a4c1d9b4a49ef165a4a530aaa4a13155a4a1dab4683269366a3b6b01a4e5d8b4a4bdd9b4a49e60006130f155a49ef0658100a49ff065a4a53030a4a13100a4a1dab47b05a4e5d8b4a4b5d9b4a49e6689f633f265a4a1300114323103143232071432a49e6641f633f265a4a1300014323106143232051432a49e6604f633f265a4a1300014323100143232041432a4a5dab47b05a4e5d8b4a4e1d9b4a4a16604f61edab47b05a4e9d8b4a4edd9b4a4a566ff760a3609a4a186663604a4a166ff600a86043609a4a186663604a4a166ff866e8666367fa4a18666866e367ea4a1660576f636fba4a16605860536fba4a16605806730fba4a1dab4149caa550000a040a000a0c080e0a0a0e0c04040e0e020c0e0e06020e0a0e02020e0c020c06080e0e0e0204040e0e0a0e0e0e020c040a0e0a0c0e0a0e0e08080e0c0a0a0c0e0c080e0e080c08000a0a040a040a0a00aaea242380830b8"
    },
    ["pong"] = {
        title = "Pong",
        desc  = "Classic 2-player paddle game",
        size  = 246,
        data  =
            "6a026b0c6c3f6d0ca2eadab6dcd66e0022d4660368026060f015f0073000121ac717770869ffa2f0d671a2eadab6dcd66001e0a17bfe6004e0a17b02601f8b02dab6600ce0a17dfe600de0a17d02601f8d02dcd6a2f0d67186848794603f8602611f871246021278463f1282471f69ff47006901d671122a68026301807080b5128a68fe630a807080d53f0112a2610280153f0112ba80153f0112c880153f0112c26020f01822d48e3422d4663e3301660368fe33016802121679ff49fe69ff12c87901490269016004f0187601464076fe126ca2f2fe33f265f12964146500d4557415f229d45500ee808080808080800000000000"
    },
    ["brix"] = {
        title = "Brix",
        desc  = "Breakout brick-breaking arcade game",
        size  = 280,
        data  =
            "6e0565006b066a00a30cdab17a043a4012087b023b1212066c206d1fa310dcd122f660006100a312d0117008a30ed0116040f015f00730001234c60f671e680169ffa30ed671a310dcd16004e0a17cfe6006e0a17c02603f8c02dcd1a30ed67186848794603f8602611f8712471f12ac46006801463f68ff47006901d6713f0112aa471f12aa600580753f0012aa6001f018806061fc8012a30cd07160fe890322f6750122f6456012de124669ff806080c53f0112ca610280153f0112e080153f0112ee80153f0112e86020f018a30e7eff80e080046100d0113e00123012de78ff48fe68ff12ee7801480268016004f01869ff1270a314f533f265f12963376400d3457305f229d34500eee0008000fc00aa0000000000"
    },
    ["ufo"] = {
        title = "UFO",
        desc  = "Space invader target shooting game",
        size  = 224,
        data  =
            "a2cd69386a08d9a3a2d06b006c03dbc3a2d6641d651fd4516700680f22a222ac48001222641e651ca2d3d4536e0066806d04eda166ff6d05eda166006d06eda16601368022d8a2d0dbc3cd018bd4dbc33f001292a2cdd9a3cd013d006dff79fed9a33f00128c4e00122ea2d3d4534500128675ff8464d4533f0112466d088d524d08128c129222ac78ff121e22a27705129622a2770f22a26d03fd18a2d3d4531286a2f8f733630022b600eea2f8f833633222b600ee6d1bf265f029d3d57305f129d3d57305f229d3d500ee017cfe7c60f06040e0a0f8d46e016d10fd1800ee"
    },
    ["tetris"] = {
        title = "Tetris",
        desc  = "Classic falling tetrominoes",
        size  = 494,
        data  =
            "a2b423e622b67001d0113025120671ffd011601ad01160253100120ec4704470121cc303601e6103225cf515d0143f01123cd01471ffd0142340121ce7a12272e8a12284e9a12296e29e12506600f615f6073600123cd0147101122aa2c4f41e660043016604430266084303660cf61e00eed01470ff23343f0100eed0147001233400eed014700123343f0100eed01470ff233400eed014730143046300225c23343f0100eed01473ff43ff6303225c233400ee8000670568066904611f6510620700ee40e0000040c0400000e04000406040004040600020e00000c040400000e080004040c00000e020006040400080e0000040c08000c060000040c08000c060000080c040000060c00080c040000060c000c0c00000c0c00000c0c00000c0c000004040404000f000004040404000f00000d014663576ff3600133800eea2b48c103c1e7c013c1e7c013c1e7c01235e4b0a237291c000ee71011350601b6b00d0113f007b01d01170013025136200ee601bd0117001302513748e108de07eff601b6b00d0e13f001390d0e11394d0d17b017001302513864b0013a67dff7eff3d01138223c03f0123c07a0123c080a06d0780d2400475fe4502650400eea700f255a804fa33f265f0296d326e00dde57d05f129dde57d05f229dde5a700f265a2b400ee6a00601900ee3723"
    },
    ["maze"] = {
        title = "10PRINT Maze",
        desc  = "Procedural diagonal maze generator",
        size  = 34,
        data  =
            "60006100a220c2013201a222d0127004304012046000710431201204120080402010"
    }
}

local ROM_ORDER = { "ibm", "pong", "brix", "tetris", "ufo", "corax", "maze" }

-- =============================================================================
-- 3. TERMINAL RAW MODE & CROSS-PLATFORM INPUT
-- =============================================================================
local Terminal = {}
Terminal.__index = Terminal

function Terminal.new()
    local self = setmetatable({}, Terminal)
    self.is_windows = is_windows
    self.orig_mode = nil
    self.orig_termios = nil
    self.raw_enabled = false

    if self.is_windows then
        self.STD_INPUT_HANDLE = ffi.cast("DWORD", -10)
        self.STD_OUTPUT_HANDLE = ffi.cast("DWORD", -11)
        self.hIn = ffi.C.GetStdHandle(self.STD_INPUT_HANDLE)
        self.hOut = ffi.C.GetStdHandle(self.STD_OUTPUT_HANDLE)
    else
        self.orig_termios = ffi.new("struct termios")
        self.raw_termios  = ffi.new("struct termios")
        self.pollfd       = ffi.new("struct pollfd[1]")
        self.pollfd[0].fd = 0
        self.pollfd[0].events = 1 -- POLLIN
        self.buf          = ffi.new("uint8_t[?]", INPUT_BUFFER_SIZE)
        self.pending_input = ""
        self.saved_signal_mask = ffi.new(SIGNAL_SET_TYPE)
    end

    return self
end

--- Hold back termination signals until restore_signals, so that the terminal
--- can be restored first. The main loop checks has_exit_signal meanwhile.
--- LuaJIT cannot run Lua code safely in a signal handler, hence no handler.
function Terminal:block_exit_signals()
    local exit_set = ffi.new(SIGNAL_SET_TYPE)
    ffi.C.sigemptyset(exit_set)
    for _, signal_number in ipairs(EXIT_SIGNALS) do
        ffi.C.sigaddset(exit_set, signal_number)
    end
    ffi.C.sigprocmask(POSIX.SIG_BLOCK, exit_set, self.saved_signal_mask)
end

--- Undo block_exit_signals. A signal held back meanwhile now takes effect
--- and normally ends the process before this returns.
function Terminal:restore_signals()
    ffi.C.sigprocmask(POSIX.SIG_SETMASK, self.saved_signal_mask, nil)
end

--- Return whether a held back termination signal has arrived.
function Terminal:has_exit_signal()
    if self.is_windows then
        return false
    end
    local pending_set = ffi.new(SIGNAL_SET_TYPE)
    ffi.C.sigpending(pending_set)
    for _, signal_number in ipairs(EXIT_SIGNALS) do
        if ffi.C.sigismember(pending_set, signal_number) == 1 then
            return true
        end
    end
    return false
end

function Terminal:enable_raw_mode()
    if self.raw_enabled then
        return
    end
    if self.is_windows then
        local mode = ffi.new("DWORD[1]")
        if ffi.C.GetConsoleMode(self.hIn, mode) ~= 0 then
            self.orig_mode = mode[0]
            -- Disable LINE_INPUT (0x2) and ECHO_INPUT (0x4), enable
            -- WINDOW_INPUT (0x8)
            local new_mode = bit.band(
                self.orig_mode, bit.bnot(bit.bor(0x0002, 0x0004))
            )
            ffi.C.SetConsoleMode(self.hIn, new_mode)
        end
    else
        self:block_exit_signals()
        if ffi.C.tcgetattr(0, self.orig_termios) == 0 then
            ffi.copy(
                self.raw_termios, self.orig_termios,
                ffi.sizeof("struct termios")
            )
            -- Disable ICANON (canonical mode), ECHO, and signals
            self.raw_termios.c_lflag = bit.band(
                self.raw_termios.c_lflag,
                bit.bnot(bit.bor(POSIX.ICANON, POSIX.ECHO, POSIX.ISIG))
            )
            -- Make read return at once, even without input
            self.raw_termios.c_cc[POSIX.VMIN] = 0
            self.raw_termios.c_cc[POSIX.VTIME] = 0
            ffi.C.tcsetattr(0, 0, self.raw_termios)
        end
    end
    self.raw_enabled = true
    io.write("\27[?25l\27[?7l") -- Hide cursor, do not wrap long lines
    io.flush()
end

function Terminal:disable_raw_mode()
    if not self.raw_enabled then
        return
    end
    -- Wrap lines again, show cursor & reset styles
    io.write("\27[?7h\27[?25h\27[0m")
    io.flush()
    if self.is_windows then
        if self.orig_mode then
            ffi.C.SetConsoleMode(self.hIn, self.orig_mode)
        end
    else
        if self.orig_termios then
            ffi.C.tcsetattr(0, 0, self.orig_termios)
        end
        self:restore_signals()
    end
    self.raw_enabled = false
end

--- Read key presses until one has a character. Returns nil when none is left.
function Terminal:read_console_key()
    local num_events = ffi.new("DWORD[1]")
    local record = ffi.new("INPUT_RECORD[1]")
    local read_count = ffi.new("DWORD[1]")
    while ffi.C.GetNumberOfConsoleInputEvents(self.hIn, num_events) ~= 0
        and num_events[0] > 0
        and ffi.C.ReadConsoleInputA(self.hIn, record, 1, read_count) ~= 0
        and read_count[0] > 0 do
        local key_event = record[0].Event.KeyEvent
        if record[0].EventType == 0x0001 and key_event.bKeyDown ~= 0 then
            -- AsciiChar is signed: map -128..-1 to 128..255
            local code = bit.band(key_event.uChar.AsciiChar, 0xFF)
            if code ~= 0 then
                return string.char(code)
            end
        end
    end
    return nil
end

--- Take the first key off `input`, which must not be empty.
--- Returns the key and the remaining input. The key is nil when `input`
--- starts with an escape sequence, such as an arrow key, which is dropped.
function Terminal.take_key(input)
    local _, sequence_end = input:find("^\27%[[0-?]*[ -/]*[@-~]")
    if not sequence_end then
        _, sequence_end = input:find("^\27O.")
    end
    if sequence_end then
        return nil, input:sub(sequence_end + 1)
    end
    return input:sub(1, 1), input:sub(2)
end

--- Append available input to pending_input, waiting up to `timeout_ms`.
--- Returns false when the input was closed.
function Terminal:fill_pending_input(timeout_ms)
    local ready = ffi.C.poll(self.pollfd, 1, timeout_ms)
    if ready <= 0 then
        return true
    end
    local count = tonumber(ffi.C.read(0, self.buf, INPUT_BUFFER_SIZE))
    if count <= 0 then
        return false
    end
    self.pending_input = self.pending_input .. ffi.string(self.buf, count)
    return true
end

--- Return the next typed key, or nil when there is none.
--- Returns END_OF_INPUT once the input is closed and used up.
function Terminal:read_key()
    if self.is_windows then
        return self:read_console_key()
    end

    local is_open = self:fill_pending_input(0)
    if self.pending_input:find("^\27[%[O]?[0-?]*$") then
        self:fill_pending_input(ESCAPE_TIMEOUT_MS)
    end
    while self.pending_input ~= "" do
        local key
        key, self.pending_input = Terminal.take_key(self.pending_input)
        if key then
            return key
        end
    end
    if not is_open then
        return END_OF_INPUT
    end
    return nil
end

--- Draw `frame` over the previous one, starting at the top left corner.
--- The last row gets no line break, which would scroll the screen.
function Terminal:draw_frame(frame)
    io.write(
        "\27[?2026h\27[H", -- Show the update all at once
        (frame:gsub("\n", "\27[K\n")),
        "\27[K\27[?2026l"
    )
    io.flush()
end

function Terminal:beep()
    if self.is_windows then
        ffi.C.Beep(750, 15)
    else
        io.write("\a")
        io.flush()
    end
end

function Terminal:get_time_sec()
    if self.is_windows then
        return os.clock()
    else
        local ts = ffi.new("struct timespec")
        ffi.C.clock_gettime(POSIX.CLOCK, ts)
        return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) * 1e-9
    end
end

function Terminal:sleep_ms(ms)
    if self.is_windows then
        ffi.C.Sleep(ms)
    else
        local req = ffi.new("struct timespec")
        req.tv_sec = math.floor(ms / 1000)
        req.tv_nsec = (ms % 1000) * 1000000
        ffi.C.nanosleep(req, nil)
    end
end

-- =============================================================================
-- 4. CHIP-8 CPU EMULATOR CORE
-- =============================================================================
local Chip8 = {}
Chip8.__index = Chip8

function Chip8.new()
    local self = setmetatable({}, Chip8)
    self.vm = ffi.new("Chip8VM")
    self.quirks = QUIRK_PRESETS.vip
    self.key_decay = {}
    for i = 0, 15 do
        self.key_decay[i] = 0
    end

    self.last_opcode = 0
    self.cpu_hz = DEFAULT_SPEED_HZ
    self.paused = false
    self.theme_idx = 1
    self.use_ascii = false
    self:load_builtin("ibm")
    return self
end

function Chip8:reset()
    ffi.fill(self.vm, ffi.sizeof("Chip8VM"))
    self.vm.pc = PROGRAM_ADDR

    -- Load built-in 4x5 fontset into memory starting at 0x050
    for i = 1, #FONTSET do
        self.vm.memory[FONTSET_ADDR + i - 1] = FONTSET[i]
    end

    for i = 0, 15 do
        self.key_decay[i] = 0
    end
    self.was_sounding = false
    self.last_opcode = 0
end

--- Reset the VM and copy the binary string `data` to the program area.
--- The ROM is kept so that reload_rom can restart it.
function Chip8:load_rom_bytes(data, title, key)
    self:reset()
    self.rom_data = data
    self.current_rom_title = title
    self.current_rom_key = key

    for i = 1, math.min(#data, MAX_ROM_SIZE) do
        self.vm.memory[PROGRAM_ADDR + i - 1] = data:byte(i)
    end
end

--- Restart the current ROM from its original contents.
function Chip8:reload_rom()
    self:load_rom_bytes(
        self.rom_data, self.current_rom_title, self.current_rom_key
    )
end

function Chip8:load_rom_hex(hex_str, title, key)
    local data = hex_str:gsub("%s+", ""):gsub("%x%x", function(byte_str)
        return string.char(tonumber(byte_str, 16))
    end)
    self:load_rom_bytes(data, title or "Custom ROM", key or "custom")
end

--- Read a ROM file and check that it fits in memory.
--- Returns its contents, or nil and an error message.
local function read_rom_file(path)
    local file, open_error = io.open(path, "rb")
    if not file then
        return nil, "open ROM file: " .. open_error
    end
    local data, read_error = file:read("*a")
    file:close()

    if not data then
        return nil, "read ROM file: " .. path .. ": " .. read_error
    end
    if #data == 0 then
        return nil, "ROM file is empty: " .. path
    end
    if #data > MAX_ROM_SIZE then
        return nil, string.format(
            "ROM file is too large: %s: %d bytes, the limit is %d",
            path, #data, MAX_ROM_SIZE
        )
    end
    return data
end

--- Load a ROM file. Returns true, or false and an error message; on failure
--- the current ROM is left as it was.
function Chip8:load_rom_file(path)
    local data, err = read_rom_file(path)
    if not data then
        return false, err
    end

    local name = path:match("([^/\\]+)%.ch8$")
        or path:match("([^/\\]+)$")
        or "Custom ROM"
    self:load_rom_bytes(data, name, "file")
    return true
end

function Chip8:load_builtin(key)
    local rom = BUILTIN_ROMS[key]
    if not rom then
        return false, "Unknown builtin ROM: " .. tostring(key)
    end
    self:load_rom_hex(rom.data, rom.title, key)
    return true
end

-- Disassembly templates. {x}, {y}, {n}, {kk} and {nnn} are operand fields.
local EXACT_TEMPLATES = {
    [0x0000] = "-",
    [0x00E0] = "CLS",
    [0x00EE] = "RET",
}

-- By the first hex digit of the opcode.
local GROUP_TEMPLATES = {
    [0x0] = "SYS  0x{nnn}",
    [0x1] = "JP   0x{nnn}",
    [0x2] = "CALL 0x{nnn}",
    [0x3] = "SE   V{x}, 0x{kk}",
    [0x4] = "SNE  V{x}, 0x{kk}",
    [0x5] = "SE   V{x}, V{y}",
    [0x6] = "LD   V{x}, 0x{kk}",
    [0x7] = "ADD  V{x}, 0x{kk}",
    [0x9] = "SNE  V{x}, V{y}",
    [0xA] = "LD   I, 0x{nnn}",
    [0xB] = "JP   V0, 0x{nnn}",
    [0xC] = "RND  V{x}, 0x{kk}",
    [0xD] = "DRW  V{x}, V{y}, {n}",
}

-- 8xyn, by n.
local ARITHMETIC_TEMPLATES = {
    [0x0] = "LD   V{x}, V{y}",
    [0x1] = "OR   V{x}, V{y}",
    [0x2] = "AND  V{x}, V{y}",
    [0x3] = "XOR  V{x}, V{y}",
    [0x4] = "ADD  V{x}, V{y}",
    [0x5] = "SUB  V{x}, V{y}",
    [0x6] = "SHR  V{x}, V{y}",
    [0x7] = "SUBN V{x}, V{y}",
    [0xE] = "SHL  V{x}, V{y}",
}

-- Exkk, by kk.
local KEY_TEMPLATES = {
    [0x9E] = "SKP  V{x}",
    [0xA1] = "SKNP V{x}",
}

-- Fxkk, by kk.
local MISC_TEMPLATES = {
    [0x07] = "LD   V{x}, DT",
    [0x0A] = "LD   V{x}, K",
    [0x15] = "LD   DT, V{x}",
    [0x18] = "LD   ST, V{x}",
    [0x1E] = "ADD  I, V{x}",
    [0x29] = "LD   F, V{x}",
    [0x33] = "LD   B, V{x}",
    [0x55] = "LD   [I], V{x}",
    [0x65] = "LD   V{x}, [I]",
}

local function get_group(op)
    return bit.rshift(op, 12)
end

local function get_x(op)
    return bit.band(bit.rshift(op, 8), 0x0F)
end

local function get_y(op)
    return bit.band(bit.rshift(op, 4), 0x0F)
end

local function get_n(op)
    return bit.band(op, 0x0F)
end

local function get_kk(op)
    return bit.band(op, 0xFF)
end

local function get_nnn(op)
    return bit.band(op, 0x0FFF)
end

--- Return the disassembly template for `op`, or nil for an unknown opcode.
local function find_template(op)
    local group = get_group(op)
    if EXACT_TEMPLATES[op] then
        return EXACT_TEMPLATES[op]
    elseif group == 0x8 then
        return ARITHMETIC_TEMPLATES[get_n(op)]
    elseif group == 0xE then
        return KEY_TEMPLATES[get_kk(op)]
    elseif group == 0xF then
        return MISC_TEMPLATES[get_kk(op)]
    elseif (group == 0x5 or group == 0x9) and get_n(op) ~= 0 then
        return nil
    end
    return GROUP_TEMPLATES[group]
end

--- Return the assembly text of the 16-bit opcode `op`.
function Chip8:disassemble(op)
    local template = find_template(op)
    if not template then
        return string.format("UNK  0x%04X", op)
    end
    return (template:gsub("{(%l+)}", {
        x = string.format("%X", get_x(op)),
        y = string.format("%X", get_y(op)),
        n = string.format("%d", get_n(op)),
        kk = string.format("%02X", get_kk(op)),
        nnn = string.format("%03X", get_nnn(op)),
    }))
end

--- Map any address to the 4 KB memory. FFI arrays are not bounds-checked, and
--- I can hold values up to 0xFFFF, so every access through I must use this.
local function wrap_address(address)
    return bit.band(address, ADDRESS_MASK)
end

local function skip_next_if(vm, condition)
    if condition then
        vm.pc = vm.pc + 2
    end
end

--------------------------------------------------------------------------------
-- Arithmetic instructions 8xyn, by n. VF is always written last, because x may
-- be F and the flag must win.
--------------------------------------------------------------------------------
local ARITHMETIC = {}

local function store_logic_result(vm, x, value, quirks)
    vm.V[x] = value
    if quirks.logic_resets_vf then
        vm.V[0xF] = 0
    end
end

--- Store minuend - subtrahend in Vx, and in VF whether there was no borrow.
local function store_difference(vm, x, minuend, subtrahend)
    vm.V[x] = bit.band(minuend - subtrahend, 0xFF)
    vm.V[0xF] = minuend >= subtrahend and 1 or 0
end

ARITHMETIC[0x0] = function(vm, x, y)
    vm.V[x] = vm.V[y]
end

ARITHMETIC[0x1] = function(vm, x, y, quirks)
    store_logic_result(vm, x, bit.bor(vm.V[x], vm.V[y]), quirks)
end

ARITHMETIC[0x2] = function(vm, x, y, quirks)
    store_logic_result(vm, x, bit.band(vm.V[x], vm.V[y]), quirks)
end

ARITHMETIC[0x3] = function(vm, x, y, quirks)
    store_logic_result(vm, x, bit.bxor(vm.V[x], vm.V[y]), quirks)
end

ARITHMETIC[0x4] = function(vm, x, y)
    local sum = vm.V[x] + vm.V[y]
    vm.V[x] = bit.band(sum, 0xFF)
    vm.V[0xF] = sum > 0xFF and 1 or 0
end

ARITHMETIC[0x5] = function(vm, x, y)
    store_difference(vm, x, vm.V[x], vm.V[y])
end

ARITHMETIC[0x6] = function(vm, x, y, quirks)
    local value = quirks.shift_vy and vm.V[y] or vm.V[x]
    vm.V[x] = bit.rshift(value, 1)
    vm.V[0xF] = bit.band(value, 1)
end

ARITHMETIC[0x7] = function(vm, x, y)
    store_difference(vm, x, vm.V[y], vm.V[x])
end

ARITHMETIC[0xE] = function(vm, x, y, quirks)
    local value = quirks.shift_vy and vm.V[y] or vm.V[x]
    vm.V[x] = bit.band(bit.lshift(value, 1), 0xFF)
    vm.V[0xF] = bit.rshift(value, 7)
end

--------------------------------------------------------------------------------
-- Timer, input and memory instructions Fxkk, by kk
--------------------------------------------------------------------------------
local MISC = {}

--- Return the lowest pressed key, or nil when no key is pressed.
local function find_pressed_key(vm)
    for key = 0, 15 do
        if vm.keys[key] == 1 then
            return key
        end
    end
    return nil
end

local function advance_i(vm, x, quirks)
    if quirks.load_store_inc_i then
        vm.I = vm.I + x + 1
    end
end

MISC[0x07] = function(vm, x)
    vm.V[x] = vm.delay_timer
end

MISC[0x0A] = function(vm, x)
    local key = find_pressed_key(vm)
    if key then
        vm.V[x] = key
    else
        vm.pc = vm.pc - 2 -- Repeat this instruction until a key is pressed
    end
end

MISC[0x15] = function(vm, x)
    vm.delay_timer = vm.V[x]
end

MISC[0x18] = function(vm, x)
    vm.sound_timer = vm.V[x]
end

MISC[0x1E] = function(vm, x)
    vm.I = bit.band(vm.I + vm.V[x], 0xFFFF)
end

MISC[0x29] = function(vm, x)
    vm.I = FONTSET_ADDR + bit.band(vm.V[x], 0x0F) * 5
end

MISC[0x33] = function(vm, x)
    local value = vm.V[x]
    vm.memory[wrap_address(vm.I)] = math.floor(value / 100)
    vm.memory[wrap_address(vm.I + 1)] = math.floor((value % 100) / 10)
    vm.memory[wrap_address(vm.I + 2)] = value % 10
end

MISC[0x55] = function(vm, x, quirks)
    for i = 0, x do
        vm.memory[wrap_address(vm.I + i)] = vm.V[i]
    end
    advance_i(vm, x, quirks)
end

MISC[0x65] = function(vm, x, quirks)
    for i = 0, x do
        vm.V[i] = vm.memory[wrap_address(vm.I + i)]
    end
    advance_i(vm, x, quirks)
end

--------------------------------------------------------------------------------
-- All instructions, by the first hex digit of the opcode
--------------------------------------------------------------------------------
local INSTRUCTIONS = {}

INSTRUCTIONS[0x0] = function(vm, op)
    if op == 0x00E0 then
        ffi.fill(vm.gfx, CHIP8_WIDTH * CHIP8_HEIGHT, 0)
    elseif op == 0x00EE and vm.sp > 0 then
        vm.sp = vm.sp - 1
        vm.pc = vm.stack[vm.sp]
    end
end

INSTRUCTIONS[0x1] = function(vm, op)
    vm.pc = get_nnn(op)
end

INSTRUCTIONS[0x2] = function(vm, op)
    if vm.sp < 16 then
        vm.stack[vm.sp] = vm.pc
        vm.sp = vm.sp + 1
        vm.pc = get_nnn(op)
    end
end

INSTRUCTIONS[0x3] = function(vm, op)
    skip_next_if(vm, vm.V[get_x(op)] == get_kk(op))
end

INSTRUCTIONS[0x4] = function(vm, op)
    skip_next_if(vm, vm.V[get_x(op)] ~= get_kk(op))
end

INSTRUCTIONS[0x5] = function(vm, op)
    local is_equal = vm.V[get_x(op)] == vm.V[get_y(op)]
    skip_next_if(vm, get_n(op) == 0 and is_equal)
end

INSTRUCTIONS[0x6] = function(vm, op)
    vm.V[get_x(op)] = get_kk(op)
end

INSTRUCTIONS[0x7] = function(vm, op)
    local x = get_x(op)
    vm.V[x] = bit.band(vm.V[x] + get_kk(op), 0xFF)
end

INSTRUCTIONS[0x8] = function(vm, op, quirks)
    local execute = ARITHMETIC[get_n(op)]
    if execute then
        execute(vm, get_x(op), get_y(op), quirks)
    end
end

INSTRUCTIONS[0x9] = function(vm, op)
    local is_equal = vm.V[get_x(op)] == vm.V[get_y(op)]
    skip_next_if(vm, get_n(op) == 0 and not is_equal)
end

INSTRUCTIONS[0xA] = function(vm, op)
    vm.I = get_nnn(op)
end

INSTRUCTIONS[0xB] = function(vm, op)
    vm.pc = wrap_address(get_nnn(op) + vm.V[0])
end

INSTRUCTIONS[0xC] = function(vm, op)
    vm.V[get_x(op)] = bit.band(math.random(0, 255), get_kk(op))
end

--- XOR one sprite row onto the screen at `x`, `y`, clipped at the right edge.
--- Sets VF when it turns a pixel off.
local function draw_sprite_row(vm, x, y, sprite_byte)
    for column = 0, math.min(8, CHIP8_WIDTH - x) - 1 do
        if bit.band(bit.rshift(sprite_byte, 7 - column), 1) == 1 then
            local index = y * CHIP8_WIDTH + x + column
            if vm.gfx[index] == 1 then
                vm.V[0xF] = 1
            end
            vm.gfx[index] = bit.bxor(vm.gfx[index], 1)
        end
    end
end

INSTRUCTIONS[0xD] = function(vm, op)
    local x = vm.V[get_x(op)] % CHIP8_WIDTH
    local y = vm.V[get_y(op)] % CHIP8_HEIGHT
    local row_count = math.min(get_n(op), CHIP8_HEIGHT - y)
    vm.V[0xF] = 0
    for row = 0, row_count - 1 do
        local sprite_byte = vm.memory[wrap_address(vm.I + row)]
        draw_sprite_row(vm, x, y + row, sprite_byte)
    end
end

INSTRUCTIONS[0xE] = function(vm, op)
    local key = bit.band(vm.V[get_x(op)], 0x0F)
    if get_kk(op) == 0x9E then
        skip_next_if(vm, vm.keys[key] == 1)
    elseif get_kk(op) == 0xA1 then
        skip_next_if(vm, vm.keys[key] == 0)
    end
end

INSTRUCTIONS[0xF] = function(vm, op, quirks)
    local execute = MISC[get_kk(op)]
    if execute then
        execute(vm, get_x(op), quirks)
    end
end

--- Execute one instruction. Unknown opcodes do nothing.
--- Returns false when the program has run off the end of memory.
function Chip8:step()
    local vm = self.vm
    local pc = vm.pc
    if pc >= 4094 then
        return false
    end

    local op = bit.bor(bit.lshift(vm.memory[pc], 8), vm.memory[pc + 1])
    vm.pc = pc + 2
    vm.cycle_count = vm.cycle_count + 1
    self.last_opcode = op
    INSTRUCTIONS[get_group(op)](vm, op, self.quirks)
    return true
end

--- Decrement the 60 Hz timers and release keys whose hold time is over.
--- Returns true when a sound starts.
function Chip8:tick_60hz()
    local vm = self.vm
    if vm.delay_timer > 0 then
        vm.delay_timer = vm.delay_timer - 1
    end
    local is_sounding = vm.sound_timer > 0
    local beep = is_sounding and not self.was_sounding
    self.was_sounding = is_sounding
    if is_sounding then
        vm.sound_timer = vm.sound_timer - 1
    end

    -- Decay key states so released keys don't stay held forever
    for k = 0, 15 do
        if self.key_decay[k] > 0 then
            self.key_decay[k] = self.key_decay[k] - 1
            if self.key_decay[k] == 0 then
                vm.keys[k] = 0
            end
        end
    end

    return beep
end

function Chip8:press_key(key_val)
    if key_val >= 0 and key_val <= 15 then
        self.vm.keys[key_val] = 1
        self.key_decay[key_val] = 5 -- Hold active for ~5 frames (~83ms)
    end
end

-- =============================================================================
-- 5. PIXEL-PERFECT 80-COLUMN TERMINAL TUI RENDERER
-- =============================================================================
local ASCII_STYLE = {
    title = string.rep(" ", 14)
        .. "CHIP-8 RETRO CPU EMULATOR & VM - LUAJIT FFI ENGINE"
        .. string.rep(" ", 16),
    horizontal = "-",
    vertical = "|",
    top_left = "+",
    top_right = "+",
    bottom_left = "+",
    bottom_right = "+",
    top_divider = "+",
    -- By top pixel + 2 * bottom pixel
    pixels = { [0] = " ", "^", ".", "#" },
    has_color = false,
}

local UNICODE_STYLE = {
    -- Each emoji is two columns wide
    title = string.rep(" ", 13)
        .. "\27[1;36m"
        .. "👾  CHIP-8 RETRO CPU EMULATOR - LUAJIT FFI ENGINE  👾"
        .. "\27[0m"
        .. string.rep(" ", 14),
    horizontal = "─",
    vertical = "│",
    top_left = "┌",
    top_right = "┐",
    bottom_left = "└",
    bottom_right = "┘",
    top_divider = "┬",
    pixels = { [0] = " ", "▀", "▄", "█" },
    has_color = true,
}

-- The display box is 66 columns wide, centered in 80.
local DISPLAY_MARGIN = string.rep(" ", 7)
local DISPLAY_LABEL_WIDTH = 62
local MAX_TITLE_WIDTH = 46
local CONTROLS_TEXT = "1234/QWER/ASDF/ZXCV | Spc:Pause N:Step BkSp:Reset "
    .. "M:ROM Tab:Theme Esc:Quit"

--- Build the upper border of the display, with the ROM title in it.
local function build_display_top(style, rom_title)
    local label = string.format(" DISPLAY [64x32] - %s ", rom_title)
    label = label:sub(1, MAX_TITLE_WIDTH)
    local fill = style.horizontal:rep(DISPLAY_LABEL_WIDTH - #label)
    if style.has_color then
        label = "\27[1;33m" .. label .. "\27[0m"
    end
    return DISPLAY_MARGIN .. style.top_left .. style.horizontal:rep(2)
        .. label .. fill .. style.top_right .. DISPLAY_MARGIN
end

--- Build one text row of the display from pixel rows `y` and `y` + 1.
local function build_pixel_row(style, vm, y)
    local cells = {}
    for x = 0, CHIP8_WIDTH - 1 do
        local top = vm.gfx[y * CHIP8_WIDTH + x]
        local bottom = vm.gfx[(y + 1) * CHIP8_WIDTH + x]
        cells[x + 1] = style.pixels[top + 2 * bottom]
    end
    return table.concat(cells)
end

--- Append the display rows, colored by `theme` if `style` has color.
local function append_display_rows(lines, style, vm, theme)
    local left = DISPLAY_MARGIN .. style.vertical
    local right = style.vertical .. DISPLAY_MARGIN
    if style.has_color then
        left = DISPLAY_MARGIN .. "\27[0m" .. style.vertical
            .. theme.bg .. theme.fg
        right = "\27[0m" .. right
    end
    for y = 0, CHIP8_HEIGHT - 1, 2 do
        lines[#lines + 1] = left .. build_pixel_row(style, vm, y) .. right
    end
end

--- Build the lower border of the display, with the CPU state in it.
function Chip8:build_display_bottom(style)
    local label = string.format(
        " %-7s  %-14s  %-4s ",
        self.paused and "PAUSED" or "RUNNING",
        self:disassemble(self.last_opcode),
        self.vm.sound_timer > 0 and "BEEP" or ""
    )
    return DISPLAY_MARGIN .. style.bottom_left .. style.horizontal:rep(2)
        .. label .. style.horizontal:rep(DISPLAY_LABEL_WIDTH - #label)
        .. style.bottom_right .. DISPLAY_MARGIN
end

--- Return the text of the eight registers from V`first` on.
local function format_registers(vm, first)
    local cells = {}
    for i = first, first + 7 do
        cells[#cells + 1] = string.format("V%X:%02X", i, vm.V[i])
    end
    return table.concat(cells, " ")
end

--- Append the panel with the registers, the timers and the key help.
function Chip8:append_register_panel(lines, style)
    local vm = self.vm
    local horizontal = style.horizontal
    local vertical = style.vertical
    local program_state = string.format(
        "PC:%04X  SP:%02X  DT:%02X", vm.pc, vm.sp, vm.delay_timer
    )
    local memory_state = string.format(
        "I :%04X  OP:%04X  ST:%02X", vm.I, self.last_opcode, vm.sound_timer
    )
    local function append_row(registers, state)
        lines[#lines + 1] = string.format(
            " %s %s %s %-24s %s ",
            vertical, registers, vertical, state, vertical
        )
    end

    lines[#lines + 1] = " " .. style.top_left .. horizontal:rep(2)
        .. " CPU REGISTERS " .. horizontal:rep(32)
        .. style.top_divider .. horizontal:rep(2)
        .. " STATE & TIMERS " .. horizontal:rep(8) .. style.top_right .. " "
    append_row(format_registers(vm, 0), program_state)
    append_row(format_registers(vm, 8), memory_state)
    lines[#lines + 1] = string.format(
        " %s %s %s ", vertical, CONTROLS_TEXT, vertical
    )
    lines[#lines + 1] = " " .. style.bottom_left .. horizontal:rep(76)
        .. style.bottom_right .. " "
end

--- Return the whole screen as 24 lines of 80 columns, joined by "\n".
function Chip8:render_frame()
    local style = self.use_ascii and ASCII_STYLE or UNICODE_STYLE
    local theme = COLOR_THEMES[self.theme_idx]
    local lines = {
        style.title,
        build_display_top(style, self.current_rom_title),
    }
    append_display_rows(lines, style, self.vm, theme)
    lines[#lines + 1] = self:build_display_bottom(style)
    self:append_register_panel(lines, style)
    return table.concat(lines, "\n")
end

-- =============================================================================
-- 6. INTERACTIVE APPLICATION LOOP
-- =============================================================================

--- Count the whole ticks due at `rate` Hz since `last_time`, in seconds.
--- Returns the count and the time to measure from next, which keeps the
--- unused fraction of a tick so that the average rate is exact.
local function take_due_ticks(last_time, now, rate)
    if now - last_time > MAX_CATCH_UP_SEC then
        last_time = now - MAX_CATCH_UP_SEC
    end
    local due = math.floor((now - last_time) * rate)
    return due, last_time + due / rate
end

--- Load the built-in ROM that follows the current one in ROM_ORDER.
function Chip8:load_next_rom()
    local current_index = 1
    for index, key in ipairs(ROM_ORDER) do
        if key == self.current_rom_key then
            current_index = index
        end
    end
    self:load_builtin(ROM_ORDER[current_index % #ROM_ORDER + 1])
end

--- Change the CPU speed by `change` Hz, within the allowed range.
function Chip8:change_speed(change)
    local cpu_hz = self.cpu_hz + change
    self.cpu_hz = math.max(MIN_SPEED_HZ, math.min(MAX_SPEED_HZ, cpu_hz))
end

-- What each hotkey action does, except "quit", which ends the main loop.
local ACTIONS = {
    pause = function(chip)
        chip.paused = not chip.paused
    end,
    step = function(chip)
        if chip.paused then
            chip:step()
        end
    end,
    reset = function(chip)
        chip:reload_rom()
    end,
    next_rom = function(chip)
        chip:load_next_rom()
    end,
    theme = function(chip)
        chip.theme_idx = chip.theme_idx % #COLOR_THEMES + 1
    end,
    faster = function(chip)
        chip:change_speed(SPEED_STEP_HZ)
    end,
    slower = function(chip)
        chip:change_speed(-SPEED_STEP_HZ)
    end,
}

--- Apply every key typed since the last call.
--- Returns false when the user asked to quit.
function Chip8:handle_input(term)
    local key = term:read_key()
    while key do
        local action = HOTKEYS[key]
        if action == "quit" then
            return false
        elseif action then
            ACTIONS[action](self)
        elseif KEY_MAP[key] then
            self:press_key(KEY_MAP[key])
        end
        key = term:read_key()
    end
    return true
end

--- Run the CPU cycles due at time `now` and update `clock`.
function Chip8:run_due_cycles(clock, now)
    if self.paused then
        clock.last_cycle_sec = now
        return
    end
    local cycles
    cycles, clock.last_cycle_sec = take_due_ticks(
        clock.last_cycle_sec, now, self.cpu_hz
    )
    for _ = 1, cycles do
        self:step()
    end
end

--- Run the timer ticks due at time `now`, update `clock` and ring the bell.
--- Returns whether there were any.
function Chip8:run_due_timer_ticks(clock, now, term)
    local ticks
    ticks, clock.last_timer_sec = take_due_ticks(
        clock.last_timer_sec, now, TIMER_HZ
    )
    for _ = 1, ticks do
        if self:tick_60hz() then
            term:beep()
        end
    end
    return ticks > 0
end

--- Run the input, CPU and render loop until the user quits or a termination
--- signal arrives. Expects `term` to be in raw mode; the caller restores it.
function Chip8:run_main_loop(term, initial_rom_key)
    if initial_rom_key then
        self:load_builtin(initial_rom_key)
    end
    local start = term:get_time_sec()
    local clock = { last_cycle_sec = start, last_timer_sec = start }

    io.write("\27[2J\27[H") -- Clear screen & home cursor
    io.flush()

    while not term:has_exit_signal() do
        local now = term:get_time_sec()
        if not self:handle_input(term) then
            return
        end
        self:run_due_cycles(clock, now)
        if self:run_due_timer_ticks(clock, now, term) then
            term:draw_frame(self:render_frame())
        end
        term:sleep_ms(2)
    end
end

--- Run the emulator in the terminal, restoring the terminal on any exit.
--- Returns true after a normal quit, or nil and a traceback on failure.
function Chip8:run_interactive(initial_rom_key)
    local term = Terminal.new()
    term:enable_raw_mode()
    local ok, err = xpcall(function()
        self:run_main_loop(term, initial_rom_key)
    end, debug.traceback)
    term:disable_raw_mode()

    if not ok then
        return nil, err
    end
    print("\n[CHIP-8 Emulator terminated gracefully.]\n")
    return true
end

-- =============================================================================
-- 7. CLI DISPATCHER & SELF-TESTS
-- =============================================================================
local function print_help()
    print([[
🎮 CHIP-8 RETRO CPU EMULATOR & VIRTUAL MACHINE (LuaJIT FFI) 🎮

Usage:
  luajit ffi_chip8.lua [options] [rom_file.ch8]

Options:
  --help               Show this help message and exit
  --test               Execute internal regression and self-test suite
  --snapshot           Render a single non-interactive frame and exit
  --ascii              Use pure ASCII characters for display & borders
  --rom <name>         Launch with built-in ROM (ibm, pong, brix, tetris, ufo, corax, maze)
  --speed <hz>         Set CPU speed in Hz, 100-3000 (default: 700)
  --quirks <name>      Behave like: vip (COSMAC VIP, default) or schip
                       (SUPER-CHIP); try schip if a newer ROM misbehaves
  --theme <1-5>        Color theme (1:Green, 2:Amber, 3:Cyan, 4:Mono, 5:Neon)

Keypad Controls (QWERTY -> Chip-8 16-key Hex):
  1 2 3 4   ->  1 2 3 C
  Q W E R   ->  4 5 6 D
  A S D F   ->  7 8 9 E
  Z X C V   ->  A 0 B F

Emulator Hotkeys:
  Space       Pause / Resume execution
  N or .      Single-step instruction (when paused)
  Backspace   Reset current ROM
  M           Cycle next built-in ROM
  Tab         Cycle phosphor color theme
  + / -       Increase / Decrease CPU clock speed
  Esc/Ctrl-C  Quit emulator
]])
end

-- Corax+ draws one of these two sprites after each of its checks, always with
-- the instruction DRW VA, VB, 4.
local CORAX_CHECK_COUNT = 22
local CORAX_DRAW_RESULT = 0xDAB4
local CORAX_PASS_SPRITE = 0x4A5
local CORAX_FAIL_SPRITE = 0x4A1

--- Run the Corax+ ROM on `chip` and count the results it draws.
--- Returns the number of passed and of failed checks.
local function run_corax_diagnostic(chip)
    local passed, failed = 0, 0
    chip:load_builtin("corax")
    for _ = 1, 5000 do
        chip:step()
        if chip.last_opcode == CORAX_DRAW_RESULT then
            if chip.vm.I == CORAX_PASS_SPRITE then
                passed = passed + 1
            elseif chip.vm.I == CORAX_FAIL_SPRITE then
                failed = failed + 1
            end
        end
    end
    return passed, failed
end

--- Write the 16-bit opcode `op` at `address` and execute it.
local function execute_opcode(chip, address, op)
    chip.vm.memory[address] = bit.rshift(op, 8)
    chip.vm.memory[address + 1] = bit.band(op, 0xFF)
    chip.vm.pc = address
    chip:step()
end

--- Assert that ADD or SUB (`op`, on V0 and V1) gives `result` and `flag`.
local function check_arithmetic(chip, op, operands, result, flag)
    chip.vm.V[0] = operands[1]
    chip.vm.V[1] = operands[2]
    execute_opcode(chip, 0x200, op)
    assert(
        chip.vm.V[0] == result and chip.vm.V[0xF] == flag,
        chip:disassemble(op) .. " failed"
    )
end

--- Return the number of terminal columns `text` takes, ignoring colors.
local function measure_width(text)
    local plain = text:gsub("\27%[[%d;]*m", "")
    -- Every byte except UTF-8 continuation bytes starts a character.
    local _, character_count = plain:gsub("[^\128-\191]", "")
    -- Characters of four bytes are emoji, which take two columns.
    local _, emoji_count = plain:gsub("[\240-\247]", "")
    return character_count + emoji_count
end

local function test_struct_layout()
    assert(
        ffi.sizeof("Chip8VM")
            == 4096 + 16 + 2 + 2 + 1 + 1 + 32 + 2 + 2048 + 16 + 4,
        "Chip8VM size mismatch"
    )
end

local function test_fontset(chip)
    assert(chip.vm.memory[0x050] == 0xF0, "Fontset 0 byte 0 mismatch")
    assert(chip.vm.memory[0x050 + 5] == 0x20, "Fontset 1 byte 0 mismatch")
end

local function test_jumps(chip)
    local vm = chip.vm
    execute_opcode(chip, 0x200, 0x1250)
    assert(vm.pc == 0x250, "JP 0x250 failed")
    execute_opcode(chip, 0x250, 0x2300)
    assert(
        vm.pc == 0x300 and vm.sp == 1 and vm.stack[0] == 0x252,
        "CALL 0x300 failed"
    )
    execute_opcode(chip, 0x300, 0x00EE)
    assert(vm.pc == 0x252 and vm.sp == 0, "RET failed")
end

local function test_arithmetic(chip)
    check_arithmetic(chip, 0x8014, { 10, 20 }, 30, 0)
    check_arithmetic(chip, 0x8014, { 250, 10 }, 4, 1)
    check_arithmetic(chip, 0x8015, { 20, 5 }, 15, 1)
    check_arithmetic(chip, 0x8015, { 5, 10 }, 251, 0)
end

local function test_bcd(chip)
    local memory = chip.vm.memory
    chip.vm.V[2] = 237
    chip.vm.I = 0x400
    execute_opcode(chip, 0x200, 0xF233)
    assert(
        memory[0x400] == 2 and memory[0x401] == 3 and memory[0x402] == 7,
        "BCD failed"
    )
end

local function test_drawing(chip)
    chip.vm.memory[0x300] = 0xFF
    chip.vm.I = 0x300
    chip.vm.V[0] = 10
    chip.vm.V[1] = 5
    -- The second draw turns the same pixels off and reports a collision.
    for collision = 0, 1 do
        execute_opcode(chip, 0x200, 0xD011)
        assert(chip.vm.V[0xF] == collision, "DRW set the wrong VF")
        for column = 0, 7 do
            local pixel = chip.vm.gfx[5 * CHIP8_WIDTH + 10 + column]
            assert(pixel == 1 - collision, "DRW set the wrong pixel")
        end
    end
end

local function test_builtin_roms(chip)
    for key, rom in pairs(BUILTIN_ROMS) do
        chip:load_builtin(key)
        assert(
            chip.current_rom_key == key and rom.size == #rom.data / 2,
            "ROM " .. key .. " failed to load"
        )
        chip:step()
    end
end

local function test_corax(chip)
    local passed, failed = run_corax_diagnostic(chip)
    assert(
        passed == CORAX_CHECK_COUNT and failed == 0,
        string.format("Corax+: %d passed, %d failed", passed, failed)
    )
end

local function test_frame_width(chip)
    for line in chip:render_frame():gmatch("[^\n]+") do
        local width = measure_width(line)
        assert(
            width == 80, string.format("Width is %d, not 80: %s", width, line)
        )
    end
end

local SELF_TESTS = {
    { "Chip8VM struct size and layout", test_struct_layout },
    { "COSMAC VIP Fontset loaded at 0x050", test_fontset },
    { "JP, CALL, RET instructions", test_jumps },
    {
        "Arithmetic instructions (ADD, SUB with carry/borrow)",
        test_arithmetic,
    },
    { "BCD binary-coded decimal conversion", test_bcd },
    {
        "DRW sprite drawing, XOR toggling, and collision detection",
        test_drawing,
    },
    { "All 7 built-in ROMs load and step properly", test_builtin_roms },
    { "Corax+ Diagnostic Opcode Suite executed successfully", test_corax },
    { "Uniform 80-column terminal frame geometry", test_frame_width },
}

--- Run the built-in tests, each on a new emulator. Raises on a failure.
local function run_self_tests()
    print("=== Running Internal Self-Tests for ffi_chip8.lua ===")
    for _, test in ipairs(SELF_TESTS) do
        local name, run_test = test[1], test[2]
        run_test(Chip8.new())
        print("  ✔ PASS: " .. name)
    end
    print("\nAll Chip-8 self-tests completed successfully!\n")
end

-- =============================================================================
-- 8. MAIN ENTRYPOINT
-- =============================================================================
--- Convert `text` to a whole number in the range `min` to `max`.
--- Returns the number, or nil and an error message naming `option`.
local function parse_whole_number(option, text, min, max)
    local number = tonumber(text)
    local is_valid = number
        and number >= min
        and number <= max
        and number == math.floor(number)
    if not is_valid then
        return nil, string.format(
            "%s must be a whole number from %d to %d, got '%s'",
            option, min, max, text
        )
    end
    return number
end

local FLAG_OPTIONS = {
    ["--help"] = "help",
    ["-h"] = "help",
    ["--test"] = "test",
    ["--snapshot"] = "snapshot",
    ["--ascii"] = "ascii",
}

-- Each parser returns the option's value, or nil and an error message.
local VALUE_OPTIONS = {
    ["--rom"] = function(text)
        local key = text:lower()
        if not BUILTIN_ROMS[key] then
            return nil, string.format(
                "unknown ROM '%s', choose one of: %s",
                text, table.concat(ROM_ORDER, ", ")
            )
        end
        return key
    end,
    ["--quirks"] = function(text)
        local quirks = QUIRK_PRESETS[text:lower()]
        if not quirks then
            return nil, "--quirks must be vip or schip, got '" .. text .. "'"
        end
        return quirks
    end,
    ["--theme"] = function(text)
        return parse_whole_number("--theme", text, 1, #COLOR_THEMES)
    end,
    ["--speed"] = function(text)
        return parse_whole_number(
            "--speed", text, MIN_SPEED_HZ, MAX_SPEED_HZ
        )
    end,
}

--- Parse the value of `option` into `options`.
--- Returns true, or nil and an error message.
local function parse_option_value(options, option, text)
    if not text or text:match("^%-%-") then
        return nil, option .. " needs a value"
    end
    local value, err = VALUE_OPTIONS[option](text)
    if not value then
        return nil, err
    end
    options[option:sub(3)] = value
    return true
end

--- Parse command-line arguments.
--- Returns an options table, or nil and an error message.
local function parse_arguments(args)
    local options = {
        rom = "ibm",
        theme = 1,
        speed = DEFAULT_SPEED_HZ,
        quirks = QUIRK_PRESETS.vip,
    }
    local i = 1
    while i <= #args do
        local argument = args[i]
        if FLAG_OPTIONS[argument] then
            options[FLAG_OPTIONS[argument]] = true
        elseif VALUE_OPTIONS[argument] then
            i = i + 1
            local ok, err = parse_option_value(options, argument, args[i])
            if not ok then
                return nil, err
            end
        elseif argument:match("^%-") then
            return nil, "unknown option '" .. argument .. "'"
        elseif options.rom_file then
            return nil, "only one ROM file can be loaded"
        else
            options.rom_file = argument
        end
        i = i + 1
    end
    return options
end

--- Create an emulator set up as `options` asks.
--- Returns it, or nil and an error message.
local function create_emulator(options)
    local chip = Chip8.new()
    chip.use_ascii = options.ascii or false
    chip.theme_idx = options.theme
    chip.cpu_hz = options.speed
    chip.quirks = options.quirks

    if options.rom_file then
        local ok, err = chip:load_rom_file(options.rom_file)
        if not ok then
            return nil, err
        end
    else
        chip:load_builtin(options.rom)
    end
    return chip
end

local function main(args)
    local options, usage_error = parse_arguments(args)
    if not options then
        io.stderr:write(
            "Error: ", usage_error, "\nRun with --help to see the options.\n"
        )
        return 1
    end
    if options.help then
        print_help()
        return 0
    end
    if options.test then
        run_self_tests()
        return 0
    end

    -- os.time alone would repeat for runs within the same second.
    math.randomseed(os.time() + Terminal.new():get_time_sec() * 1e6)
    local chip, load_error = create_emulator(options)
    if not chip then
        io.stderr:write("Error: ", load_error, "\n")
        return 1
    end

    if options.snapshot then
        -- Run a few cycles to allow initial frame draw
        for _ = 1, 200 do
            chip:step()
        end
        local frame = chip:render_frame()
        print(frame)
        return 0
    end

    local ok, err = chip:run_interactive()
    if not ok then
        io.stderr:write("\nError: emulator stopped: " .. err .. "\n")
        return 1
    end
    return 0
end

--- Return whether this file is the script being run, not a required module.
local function is_main_script()
    local source = debug.getinfo(1, "S").source
    return arg ~= nil and arg[0] ~= nil and source == "@" .. arg[0]
end

if is_main_script() then
    os.exit(main(arg))
end

return {
    Chip8 = Chip8,
    Terminal = Terminal,
    BUILTIN_ROMS = BUILTIN_ROMS,
    FONTSET = FONTSET,
    KEY_MAP = KEY_MAP,
    HOTKEYS = HOTKEYS,
    QUIRK_PRESETS = QUIRK_PRESETS,
    build_termios_cdef = build_termios_cdef,
    run_corax_diagnostic = run_corax_diagnostic
}
