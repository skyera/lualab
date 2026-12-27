--[[
    lumina.lua
    A fast, modern, Miller-columns terminal file manager written in pure LuaJIT
    with FFI.
    Inspired by ranger & yazi.

    Architecture & Features:
    - POSIX FFI Native APIs:
      * ioctl(TIOCGWINSZ) for real-time terminal dimensions.
      * termios raw mode + poll() for non-blocking sub-millisecond keyboard
        input.
      * opendir / readdir / closedir / stat for zero-fork native directory
        reading.
    - 3-Column Miller Columns Layout:
      * Column 1 (Left, 20% width) : Parent directory list.
      * Column 2 (Middle, 30% width): Current directory list (active cursor).
      * Column 3 (Right, 50% width) : Instant live preview pane:
        - Image files (.png, .jpg, .ppm, etc.): Truecolor half-block graphics
          preview.
        - Text & source files (.lua, .c, .h, .py, .md, .txt, .json):
          Syntax-highlighted text preview.
        - Subdirectories: Contents peek with file count and sizes.
        - Binary files: Hex dump preview.
    - Keybindings:
      * h / ← / Backspace: Go to parent directory
      * l / →            : Open directory
      * Enter            : Open directory, edit text, or view images
      * j / ↓            : Move cursor down
      * k / ↑            : Move cursor up
      * Ctrl+O / [       : Jump backward in directory history
      * Ctrl+I / Tab / ] : Jump forward in directory history
      * H / gh           : Jump to start directory (where Lumina was launched)
      * ~                : Jump to user's home directory ($HOME)
      * /                : Instant fuzzy in-directory filter
      * f / Ctrl+P       : Global recursive fuzzy file finder
      * t / T            : Cycle color theme forward / backward
      * Space / v        : Toggle selection tag on current entry and step down
      * V                : Invert selection tags in current directory
      * y                : Yank (copy) current item or tagged items
      * d / x            : Cut current item or tagged items
      * p                : Paste clipboard items into current directory
      * a                : Create new file or folder (add trailing / for folder)
      * R                : Rename selected item
      * D                : Delete selected or tagged items (with confirmation)
      * s                : Sort mode menu (Name, Size, Time, Ext)
      * z                : Toggle full-width preview zoom (100% width)
      * / (in zoom)      : Search text and highlight matches inside zoomed
                           preview
      * n / N            : Jump to next / previous search match in zoomed
                           preview
      * U                : Toggle visual disk usage mode (hierarchical space
                           usage bars)
      * .                : Toggle hidden files (dotfiles)
      * r                : Refresh current directory
      * q / ESC          : Quit (or clear selection/filter)
]]

local ffi = require("ffi")

-- =============================================================================
-- =============================================================================
-- 1. FFI Definitions: Terminal, Polling, Dirent, and Stat
-- =============================================================================
local is_windows = (ffi.os == "Windows")
local posix_stat
local devnull = is_windows and "nul" or "/dev/null"
local popen_rb = is_windows and "rb" or "r"

local enable_raw_mode, disable_raw_mode, suspend_raw_mode, resume_raw_mode,
    get_terminal_size, read_key, is_stdin_tty
local read_dir_entries, resolve_canonical_path, get_parent_dir
local in_raw_mode = false
local kernel32

local NAMED_KEYS = {
    ["\27"] = "ESC",
    ["\n"] = "ENTER",
    ["\r"] = "ENTER",
    ["\t"] = "TAB",
    ["\127"] = "BACKSPACE",
    ["\8"] = "BACKSPACE",
    [" "] = "SPACE",
}
local ESCAPE_KEYS = {
    ["\27[A"] = "UP",
    ["\27[B"] = "DOWN",
    ["\27[C"] = "RIGHT",
    ["\27[D"] = "LEFT",
    ["\27[H"] = "HOME",
    ["\27[F"] = "END",
    ["\27[1~"] = "HOME",
    ["\27[4~"] = "END",
    ["\27[5~"] = "PAGE_UP",
    ["\27[6~"] = "PAGE_DOWN",
}
local ESCAPE_SEQUENCE_PATTERN = "^\27%[[0-9;]*[@-~]"

--- Read the first key in non-empty terminal input `bytes`.
--- Returns its name or character and the number of bytes it takes. The name
--- is nil for an escape sequence without a meaning here.
local function decode_posix_key(bytes)
    local sequence = bytes:match(ESCAPE_SEQUENCE_PATTERN)
    if sequence then
        return ESCAPE_KEYS[sequence], #sequence
    end
    local character = bytes:match("^[\194-\244][\128-\191]+")
        or bytes:sub(1, 1)
    return NAMED_KEYS[character] or character, #character
end

--- Read a key from input that is not a terminal.
--- At the end of the input this is always "ESC", which leaves every dialog
--- and mode and then the program.
local function read_piped_key()
    local character = io.read(1)
    if not character then
        return "ESC"
    end
    return NAMED_KEYS[character] or character
end

if is_windows then
    kernel32 = ffi.load("kernel32")
    local msvcrt = ffi.load("msvcrt")
    ffi.cdef[[
        typedef void *HANDLE;
        typedef struct _COORD { short X; short Y; } COORD;
        typedef struct _SMALL_RECT {
            short Left;
            short Top;
            short Right;
            short Bottom;
        } SMALL_RECT;
        typedef struct _CONSOLE_SCREEN_BUFFER_INFO {
            COORD      dwSize;
            COORD      dwCursorPosition;
            uint16_t   wAttributes;
            SMALL_RECT srWindow;
            COORD      dwMaximumWindowSize;
        } CONSOLE_SCREEN_BUFFER_INFO;
        HANDLE GetStdHandle(uint32_t nStdHandle);
        int GetConsoleScreenBufferInfo(
            HANDLE hConsoleOutput,
            CONSOLE_SCREEN_BUFFER_INFO *lpConsoleScreenBufferInfo);
        int GetConsoleMode(HANDLE hConsoleHandle, uint32_t *lpMode);
        int SetConsoleMode(HANDLE hConsoleHandle, uint32_t dwMode);
        int SetConsoleOutputCP(uint32_t wCodePageID);
        uint32_t GetConsoleOutputCP(void);
        void Sleep(uint32_t dwMilliseconds);
        int _kbhit(void);
        int _getch(void);

        typedef struct _FILETIME {
            uint32_t dwLowDateTime;
            uint32_t dwHighDateTime;
        } FILETIME;
        typedef struct _WIN32_FIND_DATAA {
            uint32_t dwFileAttributes;
            FILETIME ftCreationTime;
            FILETIME ftLastAccessTime;
            FILETIME ftLastWriteTime;
            uint32_t nFileSizeHigh;
            uint32_t nFileSizeLow;
            uint32_t dwReserved0;
            uint32_t dwReserved1;
            char     cFileName[260];
            char     cAlternateFileName[14];
        } WIN32_FIND_DATAA;
        void* FindFirstFileA(
            const char* lpFileName, WIN32_FIND_DATAA* lpFindFileData);
        int   FindNextFileA(void* hFindFile, WIN32_FIND_DATAA* lpFindFileData);
        int   FindClose(void* hFindFile);
        int   DeleteFileA(const char* lpFileName);
        int   RemoveDirectoryA(const char* lpPathName);
        uint32_t GetFileAttributesA(const char* lpFileName);
        int   SetFileAttributesA(
            const char* lpFileName, uint32_t dwFileAttributes);
        int FlushConsoleInputBuffer(HANDLE hConsoleInput);
        char* _fullpath(char *absPath, const char *relPath, size_t maxLength);
    ]]

    local STD_INPUT_HANDLE  = 0xFFFFFFF6
    local STD_OUTPUT_HANDLE = 0xFFFFFFF5
    local orig_in_mode = ffi.new("uint32_t[1]")
    local orig_out_mode = ffi.new("uint32_t[1]")
    local orig_output_codepage

    enable_raw_mode = function()
        local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
        local hOut = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
        if kernel32.GetConsoleMode(hIn, orig_in_mode) == 0 then return false end
        kernel32.GetConsoleMode(hOut, orig_out_mode)

        orig_output_codepage = kernel32.GetConsoleOutputCP()
        kernel32.SetConsoleOutputCP(65001)
        local ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004
        kernel32.SetConsoleMode(
            hOut, bit.bor(orig_out_mode[0], ENABLE_VIRTUAL_TERMINAL_PROCESSING)
        )

        local raw_mode = bit.band(
            orig_in_mode[0], bit.bnot(0x0001 + 0x0002 + 0x0004)
        )
        kernel32.SetConsoleMode(hIn, raw_mode)

        in_raw_mode = true
        io.write("\27[?1049h\27[?25l\27[?7l")
        io.flush()
        return true
    end

    disable_raw_mode = function()
        if in_raw_mode then
            io.write("\27[?7h\27[?1049l\27[?25h\27[0m")
            io.flush()
            local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
            local hOut = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
            kernel32.SetConsoleMode(hIn, orig_in_mode[0])
            kernel32.SetConsoleMode(hOut, orig_out_mode[0])
            kernel32.SetConsoleOutputCP(orig_output_codepage)
            in_raw_mode = false
        end
    end

    is_stdin_tty = function()
        local ok, res = pcall(function()
            local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
            if hIn == ffi.cast("void*", -1) or hIn == nil then return false end
            local mode = ffi.new("uint32_t[1]")
            return kernel32.GetConsoleMode(hIn, mode) ~= 0
        end)
        return ok and (res == true)
    end

    suspend_raw_mode = function()
        if in_raw_mode then
            local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
            local hOut = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
            kernel32.SetConsoleMode(hIn, orig_in_mode[0])
            kernel32.SetConsoleMode(hOut, orig_out_mode[0])
            pcall(function() kernel32.FlushConsoleInputBuffer(hIn) end)
            io.write("\27[?25h\27[?7h")
            io.flush()
        end
    end

    resume_raw_mode = function()
        if in_raw_mode then
            local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
            local raw_mode = bit.band(
                orig_in_mode[0], bit.bnot(0x0001 + 0x0002 + 0x0004)
            )
            kernel32.SetConsoleMode(hIn, raw_mode)
            io.write("\27[?25l\27[?7l")
            io.flush()
        end
    end

    get_terminal_size = function()
        local hOut = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
        local csbi = ffi.new("CONSOLE_SCREEN_BUFFER_INFO")
        if kernel32.GetConsoleScreenBufferInfo(hOut, csbi) ~= 0 then
            local w = csbi.srWindow.Right - csbi.srWindow.Left + 1
            local h = csbi.srWindow.Bottom - csbi.srWindow.Top + 1
            if w > 0 and h > 0 then return tonumber(w), tonumber(h) end
        end
        return 100, 30
    end

    read_key = function(timeout_ms)
        local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
        local mode = ffi.new("uint32_t[1]")
        if kernel32.GetConsoleMode(hIn, mode) == 0 then
            return read_piped_key()
        end

        timeout_ms = timeout_ms or 50
        local elapsed = 0
        while elapsed < timeout_ms do
            if msvcrt._kbhit() ~= 0 then
                local c0 = msvcrt._getch()
                if c0 == 0 or c0 == 224 then
                    local c1 = msvcrt._getch()
                    if c1 == 72 then return "UP"
                    elseif c1 == 80 then return "DOWN"
                    elseif c1 == 75 then return "LEFT"
                    elseif c1 == 77 then return "RIGHT"
                    elseif c1 == 73 then return "PAGE_UP"
                    elseif c1 == 81 then return "PAGE_DOWN"
                    elseif c1 == 71 then return "HOME"
                    elseif c1 == 79 then return "END"
                    end
                elseif c0 == 27 then
                    return "ESC"
                elseif c0 == 9 then
                    return "TAB"
                elseif c0 == 13 or c0 == 10 then
                    return "ENTER"
                elseif c0 == 32 then
                    return "SPACE"
                elseif c0 == 8 or c0 == 127 then
                    return "BACKSPACE"
                else
                    return string.char(c0)
                end
            end
            kernel32.Sleep(10)
            elapsed = elapsed + 10
        end
        return nil
    end
else
    -- macOS/BSD declare tcflag_t/speed_t as 64-bit and set NCCS to 20, while
    -- Linux
-- uses 32-bit and NCCS=32.  Picking the wrong layout shifts every field offset
-- and makes tcgetattr overrun the LuaJIT buffer, so select it at cdef time.
-- On Linux the definition below passes through byte-for-byte unchanged.
local function posix_termios_cdef(def)
    if ffi.os == "OSX" or ffi.os == "BSD" then
        def = def:gsub("unsigned%s+int(%s+[%w_]*tcflag_t)", "unsigned long%1")
        def = def:gsub("unsigned%s+int(%s+[%w_]*speed_t)", "unsigned long%1")
        def = def:gsub("c_cc%[32%]", "c_cc[20]")
    end
    return def
end

ffi.cdef(posix_termios_cdef[[
        struct winsize {
            unsigned short ws_row;
            unsigned short ws_col;
            unsigned short ws_xpixel;
            unsigned short ws_ypixel;
        };
        int ioctl(int fd, unsigned long request, void *argp);
        int isatty(int fd);

        typedef unsigned char cc_t;
        typedef unsigned int  speed_t;
        typedef unsigned int  tcflag_t;

        struct termios {
            tcflag_t c_iflag;
            tcflag_t c_oflag;
            tcflag_t c_cflag;
            tcflag_t c_lflag;
            cc_t     c_line;
            cc_t     c_cc[32];
            speed_t  c_ispeed;
            speed_t  c_ospeed;
        };

        int tcgetattr(int fd, struct termios *termios_p);
        int tcsetattr(int fd, int optional_actions, const struct termios *termios_p);
        int tcflush(int fd, int queue_selector);

        struct pollfd {
            int   fd;
            short events;
            short revents;
        };
        int poll(struct pollfd *fds, unsigned long nfds, int timeout);
        long read(int fd, void *buf, size_t count);

        typedef struct DIR DIR;
        struct dirent {
            unsigned long  d_ino;
            long           d_off;
            unsigned short d_reclen;
            unsigned char  d_type;
            char           d_name[256];
        };
        DIR *opendir(const char *name);
        struct dirent *readdir(DIR *dirp);
        int closedir(DIR *dirp);

        typedef long time_t;

        int sigemptyset(void *set);
        int sigaddset(void *set, int signum);
        int sigismember(const void *set, int signum);
        int sigpending(void *set);
        int sigprocmask(int how, const void *set, void *oldset);
]])

    if ffi.arch == "arm64" then
        ffi.cdef[[
            struct stat {
                unsigned long  st_dev;
                unsigned long  st_ino;
                unsigned int   st_mode;
                unsigned int   st_nlink;
                unsigned int   st_uid;
                unsigned int   st_gid;
                unsigned long  st_rdev;
                unsigned long  __pad1;
                long           st_size;
                int            st_blksize;
                int            __pad2;
                long           st_blocks;
                long           st_atime;
                unsigned long  st_atime_nsec;
                long           st_mtime;
                unsigned long  st_mtime_nsec;
                long           st_ctime;
                unsigned long  st_ctime_nsec;
                unsigned int   __unused[2];
            };
        ]]
    else
        ffi.cdef[[
            struct stat {
                unsigned long  st_dev;
                unsigned long  st_ino;
                unsigned long  st_nlink;
                unsigned int   st_mode;
                unsigned int   st_uid;
                unsigned int   st_gid;
                unsigned int   __pad0;
                unsigned long  st_rdev;
                long           st_size;
                long           st_blksize;
                long           st_blocks;
                long           st_atime;
                unsigned long  st_atime_nsec;
                long           st_mtime;
                unsigned long  st_mtime_nsec;
                long           st_ctime;
                unsigned long  st_ctime_nsec;
                long           __unused[3];
            };
        ]]
    end
    ffi.cdef[[
        int stat(const char *pathname, struct stat *statbuf);
        int __xstat(int ver, const char *pathname, struct stat *statbuf);

        char *realpath(const char *path, char *resolved_path);
    ]]

    if pcall(function() return ffi.C.stat end) then
        posix_stat = function(path, st) return ffi.C.stat(path, st) end
    elseif pcall(function() return ffi.C.__xstat end) then
        posix_stat = function(path, st)
            local res = ffi.C.__xstat(3, path, st)
            if res ~= 0 then res = ffi.C.__xstat(1, path, st) end
            return res
        end
    else
        posix_stat = function(path, st) return -1 end
    end

    local TIOCGWINSZ   = (ffi.os == "OSX" or ffi.os == "BSD") and 0x40087468
        or 0x5413
    local STDIN_FILENO = 0
    local TCSANOW      = 0
    local ISIG         = 1
    local ICANON       = 2
    local ECHO         = 8
    local IEXTEN       = (ffi.os == "OSX" or ffi.os == "BSD") and 0x0400
        or 0x8000
    local POLLIN       = 1

    local KEY_BUFFER_SIZE = 256
    local ESCAPE_TIMEOUT_MS = 15
    -- Bytes that were read but not yet returned as keys.
    local pending_input = ""

    local orig_termios = ffi.new("struct termios")
    local raw_termios  = ffi.new("struct termios")

    -- LuaJIT cannot run Lua code in a signal handler. Instead, these signals
    -- wait while the screen is in use, and read_key looks for them. Letting
    -- them through after the terminal is restored ends the program.
    local TERMINATION_SIGNALS = { 1, 2, 15 } -- SIGHUP, SIGINT, SIGTERM
    local SIGSET_SIZE = 128 -- sigset_t of Linux; other systems need less
    local IS_LINUX = ffi.os == "Linux"
    local SIG_BLOCK = IS_LINUX and 0 or 1
    local SIG_UNBLOCK = IS_LINUX and 1 or 2
    local termination_set = ffi.new("uint8_t[?]", SIGSET_SIZE)
    local pending_set = ffi.new("uint8_t[?]", SIGSET_SIZE)
    ffi.C.sigemptyset(termination_set)
    for _, signal in ipairs(TERMINATION_SIGNALS) do
        ffi.C.sigaddset(termination_set, signal)
    end

    local function hold_termination_signals()
        ffi.C.sigprocmask(SIG_BLOCK, termination_set, nil)
    end

    local function release_termination_signals()
        ffi.C.sigprocmask(SIG_UNBLOCK, termination_set, nil)
    end

    local function is_termination_pending()
        ffi.C.sigpending(pending_set)
        for _, signal in ipairs(TERMINATION_SIGNALS) do
            if ffi.C.sigismember(pending_set, signal) == 1 then
                return true
            end
        end
        return false
    end

    is_stdin_tty = function()
        local ok, res = pcall(function()
            return ffi.C.isatty(STDIN_FILENO) == 1
        end)
        return ok and (res == true)
    end

    enable_raw_mode = function()
        if not is_stdin_tty() then return false end
        ffi.C.tcgetattr(STDIN_FILENO, orig_termios)
        ffi.C.tcgetattr(STDIN_FILENO, raw_termios)
        raw_termios.c_lflag = bit.band(
            raw_termios.c_lflag, bit.bnot(bit.bor(ICANON, ECHO, ISIG, IEXTEN))
        )
        hold_termination_signals()
        ffi.C.tcsetattr(STDIN_FILENO, TCSANOW, raw_termios)
        in_raw_mode = true

        -- Switch to alternate screen buffer, hide cursor, disable auto-wrap
        io.write("\27[?1049h\27[?25l\27[?7l")
        io.flush()
        return true
    end

    disable_raw_mode = function()
        if in_raw_mode then
            io.write("\27[?7h\27[?1049l\27[?25h\27[0m")
            io.flush()
            ffi.C.tcsetattr(STDIN_FILENO, TCSANOW, orig_termios)
            in_raw_mode = false
            pending_input = ""
            release_termination_signals()
        end
    end

    suspend_raw_mode = function()
        if in_raw_mode then
            ffi.C.tcsetattr(STDIN_FILENO, TCSANOW, orig_termios)
            pcall(function() ffi.C.tcflush(STDIN_FILENO, 0) end)
            pending_input = ""
            io.write("\27[?25h\27[?7h")
            io.flush()
            release_termination_signals()
        end
    end

    resume_raw_mode = function()
        if in_raw_mode then
            hold_termination_signals()
            ffi.C.tcsetattr(STDIN_FILENO, TCSANOW, raw_termios)
            io.write("\27[?25l\27[?7l")
            io.flush()
        end
    end

    get_terminal_size = function()
        local ws = ffi.new("struct winsize")
        if ffi.C.ioctl(1, TIOCGWINSZ, ws) == 0
            and ws.ws_col > 0
            and ws.ws_row > 0 then
            return tonumber(ws.ws_col), tonumber(ws.ws_row)
        end
        return 100, 30
    end

    local pfd = ffi.new(
        "struct pollfd", { fd = STDIN_FILENO, events = POLLIN, revents = 0 }
    )
    local key_buf = ffi.new("uint8_t[?]", KEY_BUFFER_SIZE)

    --- Wait up to `wait_ms` for input. Returns the bytes, or "" for none.
    local function read_available(wait_ms)
        local ready = ffi.C.poll(pfd, 1, wait_ms)
        if ready <= 0 or bit.band(pfd.revents, POLLIN) == 0 then
            return ""
        end
        local count = tonumber(
            ffi.C.read(STDIN_FILENO, key_buf, KEY_BUFFER_SIZE)
        )
        return count > 0 and ffi.string(key_buf, count) or ""
    end

    read_key = function(timeout_ms)
        if not is_stdin_tty() then
            return read_piped_key()
        end

        if #pending_input == 0 then
            pending_input = read_available(timeout_ms or 50)
        end
        if in_raw_mode and is_termination_pending() then
            disable_raw_mode()
        end
        if #pending_input == 0 then
            return nil
        end
        -- The rest of an escape sequence can arrive a moment later.
        while pending_input:match("^\27%[?[0-9;]*$") do
            local more = read_available(ESCAPE_TIMEOUT_MS)
            if #more == 0 then
                break
            end
            pending_input = pending_input .. more
        end
        local key, length = decode_posix_key(pending_input)
        pending_input = pending_input:sub(length + 1)
        return key
    end
end

-- =============================================================================
-- 2. Styling Palettes, Theme Engine & String Measurement
-- =============================================================================
local THEMES = {
    tokyo_night = {
        name          = "Tokyo Night",
        border_col    = "\27[38;2;65;72;104m",       -- Slate navy
        border_focus  = "\27[1;38;2;125;207;255m",   -- Bright cyan bold
        header_accent = "\27[1;38;2;125;207;255m",   -- Cyan
        header_path   = "\27[1;38;2;192;202;245m",   -- Soft white
        dir_col       = "\27[1;38;2;122;162;247m",   -- Tokyo blue bold
        exec_col      = "\27[1;38;2;158;206;106m",   -- Emerald green
        image_col     = "\27[1;38;2;247;118;142m",   -- Coral red
        archive_col   = "\27[1;38;2;224;175;104m",   -- Warm amber
        code_col      = "\27[38;2;125;207;255m",     -- Sky cyan
        file_col      = "\27[38;2;192;202;245m",     -- Soft white
        symlink_col   = "\27[38;2;115;218;202m",     -- Teal
        -- Night selection
        cursor_bg     = "\27[48;2;41;46;66m\27[1;38;2;255;255;255m",
        -- Navy muted
        parent_bg     = "\27[48;2;31;35;53m\27[38;2;169;177;214m",
        syn_keyword   = "\27[1;38;2;187;154;247m",   -- Lavender
        syn_string    = "\27[38;2;158;206;106m",     -- Green
        syn_comment   = "\27[38;2;86;95;137m\27[3m", -- Italic slate
        syn_number    = "\27[38;2;255;158;100m",     -- Orange
        syn_header    = "\27[1;38;2;125;207;255m",   -- Cyan
        status_accent = "\27[1;38;2;224;175;104m",   -- Amber
    },
    dracula = {
        name          = "Dracula",
        border_col    = "\27[38;2;98;114;164m",      -- Comment purple
        border_focus  = "\27[1;38;2;189;147;249m",   -- Purple bold
        header_accent = "\27[1;38;2;255;121;198m",   -- Dracula pink
        header_path   = "\27[1;38;2;248;248;242m",   -- Foreground white
        dir_col       = "\27[1;38;2;189;147;249m",   -- Dracula purple bold
        exec_col      = "\27[1;38;2;80;250;123m",    -- Dracula green
        image_col     = "\27[1;38;2;255;121;198m",   -- Dracula pink
        archive_col   = "\27[1;38;2;255;184;108m",   -- Dracula orange
        code_col      = "\27[38;2;139;233;253m",     -- Dracula cyan
        file_col      = "\27[38;2;248;248;242m",     -- Foreground white
        symlink_col   = "\27[38;2;139;233;253m",     -- Cyan
        -- Selection
        cursor_bg     = "\27[48;2;68;71;90m\27[1;38;2;255;255;255m",
        -- Dark surface purple
        parent_bg     = "\27[48;2;40;42;54m\27[38;2;189;147;249m",
        syn_keyword   = "\27[1;38;2;255;121;198m",   -- Pink
        syn_string    = "\27[38;2;241;250;140m",     -- Yellow
        syn_comment   = "\27[38;2;98;114;164m\27[3m", -- Italic comment purple
        syn_number    = "\27[38;2;189;147;249m",     -- Purple
        syn_header    = "\27[1;38;2;139;233;253m",   -- Cyan
        status_accent = "\27[1;38;2;241;250;140m",   -- Yellow
    },
    nord = {
        name          = "Nord",
        border_col    = "\27[38;2;76;86;106m",       -- Polar Night 3
        border_focus  = "\27[1;38;2;136;192;208m",   -- Frost Cyan bold
        header_accent = "\27[1;38;2;136;192;208m",   -- Frost Cyan
        header_path   = "\27[1;38;2;236;239;244m",   -- Snow Storm white
        dir_col       = "\27[1;38;2;129;161;193m",   -- Frost Blue bold
        exec_col      = "\27[1;38;2;163;190;140m",   -- Aurora Green
        image_col     = "\27[1;38;2;180;142;173m",   -- Aurora Purple
        archive_col   = "\27[1;38;2;235;203;139m",   -- Aurora Yellow
        code_col      = "\27[38;2;143;188;187m",     -- Frost Teal
        file_col      = "\27[38;2;229;233;240m",     -- Snow Storm
        symlink_col   = "\27[38;2;136;192;208m",     -- Frost Cyan
        -- Polar selection
        cursor_bg     = "\27[48;2;67;76;94m\27[1;38;2;255;255;255m",
        -- Polar surface
        parent_bg     = "\27[48;2;46;52;64m\27[38;2;216;222;233m",
        syn_keyword   = "\27[1;38;2;129;161;193m",   -- Frost Blue
        syn_string    = "\27[38;2;163;190;140m",     -- Aurora Green
        syn_comment   = "\27[38;2;94;105;127m\27[3m", -- Dim slate blue
        syn_number    = "\27[38;2;208;135;112m",     -- Aurora Orange
        syn_header    = "\27[1;38;2;136;192;208m",   -- Frost Cyan
        status_accent = "\27[1;38;2;235;203;139m",   -- Aurora Yellow
    },
    monokai = {
        name          = "Monokai",
        border_col    = "\27[38;2;117;113;94m",      -- Warm grey
        border_focus  = "\27[1;38;2;230;219;116m",   -- Yellow bold
        header_accent = "\27[1;38;2;249;38;114m",    -- Magenta
        header_path   = "\27[1;38;2;248;248;242m",   -- Cream white
        dir_col       = "\27[1;38;2;102;217;239m",   -- Cyan bold
        exec_col      = "\27[1;38;2;166;226;46m",    -- Lime green
        image_col     = "\27[1;38;2;249;38;114m",    -- Magenta
        archive_col   = "\27[1;38;2;253;151;31m",    -- Orange
        code_col      = "\27[38;2;102;217;239m",     -- Cyan
        file_col      = "\27[38;2;248;248;242m",     -- Cream white
        symlink_col   = "\27[38;2;166;226;46m",     -- Lime green
        -- Charcoal selection
        cursor_bg     = "\27[48;2;62;61;50m\27[1;38;2;255;255;255m",
        -- Olive surface
        parent_bg     = "\27[48;2;39;40;34m\27[38;2;230;219;116m",
        syn_keyword   = "\27[1;38;2;249;38;114m",    -- Magenta
        syn_string    = "\27[38;2;230;219;116m",     -- Yellow
        syn_comment   = "\27[38;2;117;113;94m\27[3m", -- Warm grey
        syn_number    = "\27[38;2;174;129;255m",     -- Purple
        syn_header    = "\27[1;38;2;102;217;239m",   -- Cyan
        status_accent = "\27[1;38;2;253;151;31m",    -- Orange
    },
    cyberpunk = {
        name          = "Cyberpunk",
        border_col    = "\27[38;2;0;100;140m",       -- Dark neon teal
        border_focus  = "\27[1;38;2;0;240;255m",     -- Laser cyan bold
        header_accent = "\27[1;38;2;254;231;21m",    -- Electric yellow
        header_path   = "\27[1;38;2;255;255;255m",   -- Pure white
        dir_col       = "\27[1;38;2;0;240;255m",     -- Laser cyan bold
        exec_col      = "\27[1;38;2;254;231;21m",    -- Electric yellow
        image_col     = "\27[1;38;2;255;0;85m",      -- Neon pink
        archive_col   = "\27[1;38;2;255;110;0m",     -- Neon orange
        code_col      = "\27[38;2;0;240;255m",       -- Laser cyan
        file_col      = "\27[38;2;230;230;230m",     -- Bright grey
        symlink_col   = "\27[38;2;255;0;85m",        -- Neon pink
        -- Dark teal cyan
        cursor_bg     = "\27[48;2;0;60;80m\27[1;38;2;0;240;255m",
        -- Dark surface yellow
        parent_bg     = "\27[48;2;20;25;35m\27[38;2;254;231;21m",
        syn_keyword   = "\27[1;38;2;255;0;85m",      -- Neon pink
        syn_string    = "\27[38;2;254;231;21m",      -- Electric yellow
        syn_comment   = "\27[38;2;0;140;180m\27[3m", -- Italic neon teal
        syn_number    = "\27[38;2;0;240;255m",       -- Laser cyan
        syn_header    = "\27[1;38;2;254;231;21m",    -- Electric yellow
        status_accent = "\27[1;38;2;255;0;85m",      -- Neon pink
    },
    gruvbox = {
        name          = "Gruvbox",
        border_col    = "\27[38;2;102;92;84m",       -- Gruvbox brown
        border_focus  = "\27[1;38;2;250;189;47m",    -- Yellow/Gold bold
        header_accent = "\27[1;38;2;254;128;25m",    -- Orange
        header_path   = "\27[1;38;2;235;219;178m",   -- Beige
        dir_col       = "\27[1;38;2;131;165;152m",   -- Aqua bold
        exec_col      = "\27[1;38;2;184;187;38m",    -- Green
        image_col     = "\27[1;38;2;211;134;155m",   -- Purple
        archive_col   = "\27[1;38;2;254;128;25m",    -- Orange
        code_col      = "\27[38;2;142;192;124m",     -- Aqua
        file_col      = "\27[38;2;235;219;178m",     -- Beige
        symlink_col   = "\27[38;2;142;192;124m",     -- Aqua
        -- Medium brown
        cursor_bg     = "\27[48;2;60;56;54m\27[1;38;2;253;244;193m",
        -- Surface beige
        parent_bg     = "\27[48;2;40;40;40m\27[38;2;213;196;161m",
        syn_keyword   = "\27[1;38;2;251;73;52m",     -- Red
        syn_string    = "\27[38;2;184;187;38m",      -- Green
        syn_comment   = "\27[38;2;146;131;116m\27[3m", -- Italic warm grey
        syn_number    = "\27[38;2;211;134;155m",     -- Purple
        syn_header    = "\27[1;38;2;250;189;47m",    -- Yellow/Gold
        status_accent = "\27[1;38;2;254;128;25m",    -- Orange
    },
}

local THEME_ORDER = {
    "tokyo_night", "dracula", "nord", "monokai", "cyberpunk", "gruvbox"
}
local current_theme_key = "tokyo_night"

local C = {}
local function set_theme(theme_key)
    if not theme_key or not THEMES[theme_key] then
        return false
    end
    current_theme_key = theme_key
    local t = THEMES[theme_key]
    for k, v in pairs(t) do
        C[k] = v
    end
    C.reset  = "\27[0m"
    C.bold   = "\27[1m"
    C.dim    = "\27[2m"
    C.italic = "\27[3m"
    return true
end

local function cycle_theme(step)
    step = step or 1
    local cur_idx = 1
    for idx, key in ipairs(THEME_ORDER) do
        if key == current_theme_key then
            cur_idx = idx
            break
        end
    end
    local new_idx = (cur_idx - 1 + step) % #THEME_ORDER + 1
    local next_key = THEME_ORDER[new_idx]
    set_theme(next_key)
    return next_key
end

-- Initialize default theme
set_theme("tokyo_night")

--- Remove everything from `text` that could control the terminal, such as
--- cursor movement or a new window title in a file. Keeps color codes.
local function remove_control_codes(text)
    local printable = tostring(text)
        :gsub("[%z\1-\26\28-\31\127]", "")
        :gsub("\194[\128-\159]", "")
    local cleaned = printable:gsub("\27(%[?)([%d;]*)(m?)", function(
        bracket, numbers, final
    )
        if bracket == "[" and final == "m" then
            return nil
        end
        return bracket .. numbers .. final
    end)
    return cleaned
end

-- First and last code point of the characters that do not take one column,
-- in ascending order, and the columns they take.
local WIDTH_RANGES = {
    { 0x0300, 0x036F, 0 }, -- combining accents
    { 0x1100, 0x115F, 2 }, -- Hangul letters
    { 0x200B, 0x200D, 0 }, -- zero width space and joiners
    { 0x231A, 0x231B, 2 }, { 0x23E9, 0x23EC, 2 }, { 0x23F0, 0x23F0, 2 },
    { 0x23F3, 0x23F3, 2 }, { 0x25FD, 0x25FE, 2 }, { 0x2614, 0x2615, 2 },
    { 0x2648, 0x2653, 2 }, { 0x267F, 0x267F, 2 }, { 0x2693, 0x2693, 2 },
    { 0x26A1, 0x26A1, 2 }, { 0x26AA, 0x26AB, 2 }, { 0x26BD, 0x26BE, 2 },
    { 0x26C4, 0x26C5, 2 }, { 0x26CE, 0x26CE, 2 }, { 0x26D4, 0x26D4, 2 },
    { 0x26EA, 0x26EA, 2 }, { 0x26F2, 0x26F3, 2 }, { 0x26F5, 0x26F5, 2 },
    { 0x26FA, 0x26FA, 2 }, { 0x26FD, 0x26FD, 2 }, { 0x2705, 0x2705, 2 },
    { 0x270A, 0x270B, 2 }, { 0x2728, 0x2728, 2 }, { 0x274C, 0x274C, 2 },
    { 0x274E, 0x274E, 2 }, { 0x2753, 0x2755, 2 }, { 0x2757, 0x2757, 2 },
    { 0x2795, 0x2797, 2 }, { 0x27B0, 0x27B0, 2 }, { 0x27BF, 0x27BF, 2 },
    { 0x2B1B, 0x2B1C, 2 }, { 0x2B50, 0x2B50, 2 }, { 0x2B55, 0x2B55, 2 },
    { 0x2E80, 0x303E, 2 }, -- CJK radicals and punctuation
    { 0x3041, 0x4DBF, 2 }, -- kana, CJK compatibility, extension A
    { 0x4E00, 0xA4CF, 2 }, -- CJK ideographs, Yi
    { 0xAC00, 0xD7A3, 2 }, -- Hangul syllables
    { 0xF900, 0xFAFF, 2 }, -- CJK compatibility ideographs
    { 0xFE30, 0xFE6F, 2 }, -- CJK compatibility and small forms
    { 0xFF01, 0xFF60, 2 }, -- fullwidth forms
    { 0xFFE0, 0xFFE6, 2 }, -- fullwidth signs
    { 0x10000, 0x10FFFF, 2 }, -- emoji, CJK extensions
}
-- A character, or a single byte that is not valid UTF-8.
local UTF8_PATTERN = "[^\128-\191][\128-\191]*"
-- The first byte of a character of 2, 3 or 4 bytes has this added to its bits.
local UTF8_LEAD_BASE = { nil, 0xC0, 0xE0, 0xF0 }

local function decode_utf8(character)
    local code_point = character:byte(1) - (UTF8_LEAD_BASE[#character] or 0)
    for index = 2, #character do
        code_point = code_point * 64 + character:byte(index) - 0x80
    end
    return code_point
end

--- Return how many columns a terminal uses for one UTF-8 `character`.
local function get_character_width(character)
    if #character == 1 then
        return 1
    end
    local code_point = decode_utf8(character)
    for _, range in ipairs(WIDTH_RANGES) do
        if code_point < range[1] then
            return 1
        elseif code_point <= range[2] then
            return range[3]
        end
    end
    return 1
end

local function visual_len(str)
    local clean = tostring(str):gsub("\27%[[%d;]*[a-zA-Z]", "")
        :gsub("[\r\n]", "")
    if not clean:find("[\128-\255]") then
        return #clean
    end
    local count = 0
    for character in clean:gmatch(UTF8_PATTERN) do
        count = count + get_character_width(character)
    end
    return count
end

local function truncate(str, max_w)
    str = remove_control_codes(str)
    local vlen = visual_len(str)
    if vlen <= max_w then return str end
    if max_w <= 3 then return string.rep(".", max_w) end

    local esc_pattern = "^\27%[[%d;]*[a-zA-Z]"
    local utf8_pattern = "^" .. UTF8_PATTERN

    local out = {}
    local curr_w = 0
    local i = 1
    local len = #str

    while i <= len do
        local sub = str:sub(i)
        local esc = sub:match(esc_pattern)
        if esc then
            table.insert(out, esc)
            i = i + #esc
        else
            local char = sub:match(utf8_pattern) or sub:sub(1, 1)
            local w = get_character_width(char)
            if curr_w + w > max_w - 3 then
                table.insert(out, "\27[0m...")
                return table.concat(out)
            end
            table.insert(out, char)
            curr_w = curr_w + w
            i = i + #char
        end
    end
    return table.concat(out)
end

local function format_bytes(bytes)
    if bytes < 1024 then
        return string.format("%d B", bytes)
    elseif bytes < 1024 * 1024 then
        return string.format("%.1f K", bytes / 1024)
    elseif bytes < 1024 * 1024 * 1024 then
        return string.format("%.1f M", bytes / (1024 * 1024))
    else
        return string.format("%.1f G", bytes / (1024 * 1024 * 1024))
    end
end

local function strip_ansi(str)
    return tostring(str):gsub("\27%[[%d;]*[a-zA-Z]", ""):gsub("[\r\n]", "")
end

local function highlight_search(line, query, is_active)
    if not query or #query == 0 then return line end
    local clean = strip_ansi(line)
    local q_lower = query:lower()
    local c_lower = clean:lower()
    local s_idx = c_lower:find(q_lower, 1, true)
    if not s_idx then return line end

    -- Tokenize line into ANSI escapes vs text characters
    local tokens = {}
    local char_to_token = {}
    local p = 1
    local len = #line
    while p <= len do
        local esc = line:sub(p):match("^\27%[[%d;]*[a-zA-Z]")
        if esc then
            table.insert(tokens, { is_esc = true, text = esc })
            p = p + #esc
        else
            local ch = line:sub(p, p)
            table.insert(tokens, { is_esc = false, text = ch })
            table.insert(char_to_token, #tokens)
            p = p + 1
        end
    end

    -- Find all occurrences in clean text
    local matches = {}
    local curr = 1
    while curr <= #clean do
        local ms, me = c_lower:find(q_lower, curr, true)
        if not ms then break end
        table.insert(matches, { ms = ms, me = me })
        curr = me + 1
    end

    local hl_on = is_active and "\27[1;30;48;2;251;191;36m"
        or "\27[1;37;48;2;202;138;4m"
    local hl_off = "\27[49m\27[0m"

    local is_hl = {}
    for _, m in ipairs(matches) do
        for ci = m.ms, m.me do
            local ti = char_to_token[ci]
            if ti then is_hl[ti] = true end
        end
    end

    local out = {}
    local currently_highlighting = false
    for idx, tok in ipairs(tokens) do
        if tok.is_esc then
            table.insert(out, tok.text)
        else
            if is_hl[idx] and not currently_highlighting then
                table.insert(out, hl_on)
                currently_highlighting = true
            elseif not is_hl[idx] and currently_highlighting then
                table.insert(out, hl_off)
                currently_highlighting = false
            end
            table.insert(out, tok.text)
        end
    end
    if currently_highlighting then
        table.insert(out, hl_off)
    end
    return table.concat(out)
end

local function update_preview_matches(preview_lines, query)
    local matches = {}
    if not query or #query == 0 or not preview_lines then return matches end
    local q_lower = query:lower()
    for idx, line in ipairs(preview_lines) do
        local clean = strip_ansi(line):lower()
        if clean:find(q_lower, 1, true) then
            table.insert(matches, idx)
        end
    end
    return matches
end


-- =============================================================================
-- Fuzzy Search Algorithm
-- Computes case-insensitive fuzzy matching with word-boundary, acronym, and
-- consecutive-character bonus scoring.
-- =============================================================================
local function fuzzy_score(pattern, str)
    if not pattern or #pattern == 0 then return true, 0 end
    if not str or #str == 0 then return false, 0 end

    local pat_l = pattern:lower()
    local str_l = str:lower()
    local pat_len = #pat_l
    local str_len = #str_l

    if pat_len > str_len then return false, 0 end

    -- Quick exact substring check
    local sub_pos = str_l:find(pat_l, 1, true)
    local is_exact_prefix = (sub_pos == 1)

    local score = 0
    local p_idx = 1
    local prev_match_idx = -1
    local consecutive = 0

    for s_idx = 1, str_len do
        local p_char = pat_l:byte(p_idx)
        local s_char = str_l:byte(s_idx)

        if p_char == s_char then
            local char_score = 10

            -- Consecutive match bonus
            if prev_match_idx == s_idx - 1 then
                consecutive = consecutive + 1
                char_score = char_score + (consecutive * 12)
            else
                consecutive = 0
            end

            -- Word boundary bonuses (start of string or preceded by _, -, ., /,
            -- or space)
            if s_idx == 1 then
                char_score = char_score + 35
            else
                local prev_byte = str_l:byte(s_idx - 1)
                if prev_byte == 95
                    or prev_byte == 45
                    or prev_byte == 46
                    or prev_byte == 47
                    or prev_byte == 32 then
                    char_score = char_score + 30
                end
            end

            -- Exact case match bonus
            if pattern:byte(p_idx) == str:byte(s_idx) then
                char_score = char_score + 3
            end

            score = score + char_score
            prev_match_idx = s_idx
            p_idx = p_idx + 1

            if p_idx > pat_len then
                -- Match completed!
                if is_exact_prefix then
                    score = score + 50
                elseif sub_pos then
                    score = score + 25
                end
                -- Penalty for extra length (shorter matching names score
                -- higher)
                score = score - math.floor((str_len - pat_len) * 0.5)
                return true, score
            end
        end
    end

    return false, 0
end

-- =============================================================================
-- 3. File System & Directory Inspection via FFI
-- =============================================================================
local IMAGE_EXTS = {
    png = true,
    jpg = true,
    jpeg = true,
    gif = true,
    webp = true,
    bmp = true,
    ppm = true
}
local ARCHIVE_EXTS = {
    zip = true, tar = true, gz = true, bz2 = true, xz = true, ["7z"] = true,
    rar = true,
    tgz = true, tbz2 = true, txz = true, zst = true, jar = true, apk = true,
    war = true,
}
local CODE_EXTS = {
    lua = true, c = true, h = true, cpp = true, py = true, js = true, ts = true,
    rs = true, go = true, sh = true, json = true, yaml = true, yml = true,
    toml = true,
    md = true, html = true, css = true, sql = true
}

local TEXT_EXTS = {
    txt = true, log = true, conf = true, cfg = true, ini = true, env = true,
    csv = true, tsv = true, xml = true, diff = true, patch = true,
    vim = true, zsh = true, bash = true, fish = true, make = true, cmake = true
}

local function shell_quote(path)
    if is_windows then
        -- Double the backslashes at the end, as in "D:\": programs read a
        -- backslash before the closing quote as part of the text.
        local escaped = path:gsub('"', '\\"'):gsub("\\+$", "%0%0")
        return '"' .. escaped .. '"'
    end
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

--- Check that Windows can use `path` as the name of one file.
--- The ANSI functions show characters outside the codepage as "?", which
--- shell commands take as a wildcard for other files.
--- Returns true, or nil and an error.
local function check_nameable_path(path)
    if is_windows and path:find("[?*]") then
        return nil, "Windows cannot name this file in the current codepage: "
            .. path
    end
    return true
end

local INVALID_FILE_ATTRIBUTES = 0xFFFFFFFF

local function path_exists(path)
    if is_windows then
        return kernel32.GetFileAttributesA(path) ~= INVALID_FILE_ATTRIBUTES
    end
    return posix_stat(path, ffi.new("struct stat")) == 0
end

--- Tell whether both paths name one file on Windows and differ in case, as
--- when "readme" is renamed to "README".
local function is_case_change(src, dst)
    if not is_windows or src == dst then
        return false
    end
    local function normalize(path)
        return path:gsub("/", "\\"):lower()
    end
    local same_spelling = src:gsub("/", "\\") == dst:gsub("/", "\\")
    return normalize(src) == normalize(dst) and not same_spelling
end

--- Check that `src` can be copied or moved to `dst` without replacing
--- anything. Returns true, or nil and an error.
local function check_transfer(src, dst)
    local nameable, name_err = check_nameable_path(src)
    if not nameable then
        return nil, name_err
    end
    if path_exists(dst) and not is_case_change(src, dst) then
        return nil, "already exists: " .. dst
    end
    return true
end

--- Run a shell command that changes files.
--- Returns true, or false and `failure` when the command fails.
local function run_file_command(command, failure)
    if os.execute(command) == 0 then
        return true
    end
    return false, failure
end

--- Copy a file or directory tree. Never replaces an existing `dst`.
--- Returns true, or false and an error.
local function copy_file_or_dir(src, dst)
    local allowed, check_err = check_transfer(src, dst)
    if not allowed then
        return false, check_err
    end
    if is_windows then
        local win_src = src:gsub("/", "\\")
        local win_dst = dst:gsub("/", "\\")
        local cmd = string.format(
            'xcopy /E /I /Y %s %s >nul 2>&1 || copy /Y %s %s >nul 2>&1',
            shell_quote(win_src), shell_quote(win_dst), shell_quote(win_src),
            shell_quote(win_dst))
        return run_file_command(cmd, "could not copy " .. src)
    else
        local cmd = string.format(
            'cp -r %s %s 2>/dev/null', shell_quote(src), shell_quote(dst)
        )
        return run_file_command(cmd, "could not copy " .. src)
    end
end

--- Move or rename a file or directory. Never replaces an existing `dst`.
--- Returns true, or false and an error.
local function move_file_or_dir(src, dst)
    local allowed, check_err = check_transfer(src, dst)
    if not allowed then
        return false, check_err
    end
    if is_windows then
        local win_src = src:gsub("/", "\\")
        local win_dst = dst:gsub("/", "\\")
        local cmd = string.format(
            'move /Y %s %s >nul 2>&1', shell_quote(win_src),
            shell_quote(win_dst)
        )
        return run_file_command(cmd, "could not move " .. src)
    else
        local cmd = string.format(
            'mv %s %s 2>/dev/null', shell_quote(src), shell_quote(dst)
        )
        return run_file_command(cmd, "could not move " .. src)
    end
end

local function join_path(dir, name)
    if dir:match("[/\\]$") then
        return dir .. name
    end
    return dir .. "/" .. name
end

--- Copy or move clipboard `items` into `target_dir`.
--- `mode` is "cut" to move them; any other value copies.
--- Returns the list of items that failed and the first error.
local function paste_items(items, mode, target_dir)
    local transfer = mode == "cut" and move_file_or_dir or copy_file_or_dir
    local failed_items = {}
    local first_err
    for _, item in ipairs(items) do
        local name = item.name or item.path:match("([^/\\]+)$")
        local done, err = transfer(item.path, join_path(target_dir, name))
        if not done then
            table.insert(failed_items, item)
            first_err = first_err or err
        end
    end
    return failed_items, first_err
end

--- Create an empty file, or a directory and its missing parents.
--- Returns true, or false and an error.
local function create_file_or_dir(path, is_dir)
    if path_exists(path) then
        return false, "already exists: " .. path
    end
    if is_dir then
        local command = is_windows
            and "mkdir " .. shell_quote(path:gsub("/", "\\")) .. " >nul 2>&1"
            or "mkdir -p " .. shell_quote(path) .. " 2>/dev/null"
        return run_file_command(command, "could not create " .. path)
    end
    local file, err = io.open(path, "a")
    if not file then
        return false, err
    end
    file:close()
    return true
end

local FILE_ATTRIBUTE_NORMAL = 0x80

--- Delete a file on Windows even when it is read-only.
local function force_delete_windows_file(path)
    kernel32.SetFileAttributesA(path, FILE_ATTRIBUTE_NORMAL)
    return kernel32.DeleteFileA(path) ~= 0
end

local function delete_directory_tree(path)
    local command = is_windows
        and "rmdir /S /Q " .. shell_quote(path:gsub("/", "\\"))
            .. " >nul 2>&1"
        or "rm -rf " .. shell_quote(path) .. " 2>/dev/null"
    os.execute(command)
    -- rmdir returns 0 even when it could not delete everything.
    if path_exists(path) then
        return false, "could not delete all of " .. path
    end
    return true
end

--- Delete a file, or a directory with everything in it.
--- Returns true, or false and an error.
local function delete_file_or_dir(target_path, is_dir)
    local nameable, name_err = check_nameable_path(target_path)
    if not nameable then
        return false, name_err
    end
    -- Also removes a symbolic link to a directory, not what it points to.
    local removed, remove_err = os.remove(target_path)
    if removed then
        return true
    end
    if is_windows then
        -- Removes an empty directory or a junction, not its target.
        if is_dir and kernel32.RemoveDirectoryA(target_path) ~= 0 then
            return true
        end
        if not is_dir and force_delete_windows_file(target_path) then
            return true
        end
    end
    if is_dir then
        return delete_directory_tree(target_path)
    end
    return false, "could not delete " .. remove_err
end

local function is_command_available(cmd)
    local test_cmd = is_windows
        and ('where ' .. shell_quote(cmd) .. ' >nul 2>&1')
        or ('command -v ' .. shell_quote(cmd) .. ' >/dev/null 2>&1')
    return os.execute(test_cmd) == 0
end

local function resolve_text_editor()
    if is_command_available("nvim") then
        return "nvim"
    end
    local env_editor = os.getenv("EDITOR") or os.getenv("VISUAL")
    if env_editor and #env_editor > 0 then
        return env_editor
    end
    return is_windows and "notepad"
        or (is_command_available("vim") and "vim" or "vi")
end

local function is_archive_file(entry)
    if not entry or entry.is_dir then return false end
    local name = (entry.name or ""):lower()
    local ext = (entry.ext or ""):lower()
    if ARCHIVE_EXTS[ext] then return true end
    if name:match("%.tar%.[a-z0-9]+$") then return true end
    return false
end

local function is_text_file(entry)
    if not entry or entry.is_dir then return false end
    if IMAGE_EXTS[entry.ext] or is_archive_file(entry) then return false end
    if CODE_EXTS[entry.ext] or TEXT_EXTS[entry.ext] then return true end
    if entry.size == 0 then return true end
    if entry.size > 0 and entry.size < 1024 * 1024 * 10 then
        local f = io.open(entry.path, "rb")
        if f then
            local bytes = f:read(512) or ""
            f:close()
            for i = 1, #bytes do
                local b = bytes:byte(i)
                if b < 9 or (b > 13 and b < 32) then return false end
            end
            return true
        end
    end
    return false
end

local function edit_text_file(path)
    local editor = resolve_text_editor()
    disable_raw_mode()
    local ok = os.execute(editor .. " " .. shell_quote(path))
    enable_raw_mode()
    io.write("\27[H\27[2J")
    io.flush()
    return ok
end

local function spawn_subshell(target_dir)
    local shell = os.getenv("SHELL")
        or (is_windows and (os.getenv("COMSPEC") or "cmd.exe") or "sh")
    disable_raw_mode()
    io.write("\27[H\27[2J")
    io.flush()
    print(
        string.format(
            "\27[1;36m[Lumina] Spawning subshell in %s (type 'exit' to return)...\27[0m\n",
            target_dir
        )
    )
    local cmd
    if is_windows then
        cmd = string.format('cd /d %s && %s', shell_quote(target_dir), shell)
    else
        cmd = string.format('cd %s && %s', shell_quote(target_dir), shell)
    end
    local ok = os.execute(cmd)
    enable_raw_mode()
    io.write("\27[H\27[2J")
    io.flush()
    return ok
end

local function expand_command_macros(
    cmd, current_file, tagged_files, current_dir
)
    if not cmd then return "" end
    local q_file = (current_file and current_file ~= "")
        and shell_quote(current_file)
        or ""
    local q_dir = (current_dir and current_dir ~= "")
        and shell_quote(current_dir)
        or ""

    local s_parts = {}
    if tagged_files and #tagged_files > 0 then
        for _, p in ipairs(tagged_files) do
            local path_str = type(p) == "table" and (p.path or p.name)
                or tostring(p)
            if path_str and path_str ~= "" then
                table.insert(s_parts, shell_quote(path_str))
            end
        end
    end
    local q_selection = #s_parts > 0 and table.concat(s_parts, " ") or q_file

    local res = {}
    local i = 1
    local len = #cmd
    while i <= len do
        local c = cmd:sub(i, i)
        if c == "%" and i < len then
            local nxt = cmd:sub(i + 1, i + 1)
            if nxt == "f" then
                table.insert(res, q_file)
                i = i + 2
            elseif nxt == "s" then
                table.insert(res, q_selection)
                i = i + 2
            elseif nxt == "d" then
                table.insert(res, q_dir)
                i = i + 2
            elseif nxt == "%" then
                table.insert(res, "%")
                i = i + 2
            else
                table.insert(res, c)
                i = i + 1
            end
        else
            table.insert(res, c)
            i = i + 1
        end
    end
    return table.concat(res)
end

local function execute_shell_command(expanded_cmd, target_dir, non_interactive)
    suspend_raw_mode()
    io.write("\27[H\27[2J")
    io.flush()
    print(
        string.format(
            "\27[1;36m[Lumina]\27[0m Executing shell command in \27[1m%s\27[0m:",
            remove_control_codes(target_dir)
        )
    )
    print(string.format(
        "\27[1;32m$\27[0m %s\n", remove_control_codes(expanded_cmd)
    ))

    local full_cmd
    if is_windows then
        full_cmd = string.format(
            'cd /d %s && %s', shell_quote(target_dir), expanded_cmd
        )
    else
        full_cmd = string.format(
            'cd %s && %s', shell_quote(target_dir), expanded_cmd
        )
    end

    local ok, exit_type, exit_code = os.execute(full_cmd)

    if not non_interactive and is_stdin_tty() then
        print(
            "\n\27[90m--------------------------------------------------\27[0m"
        )
        io.write("\27[1;33m[Lumina] Press Enter to return...\27[0m ")
        io.flush()
        io.read()
    end

    resume_raw_mode()
    io.write("\27[H\27[2J")
    io.flush()

    local code = 0
    if type(ok) == "number" then
        code = (ok == 0) and 0
            or (bit.rshift(ok, 8) ~= 0 and bit.rshift(ok, 8) or ok)
    elseif ok == true then
        code = exit_code or 0
    else
        code = exit_code or 1
    end

    return ok, code
end

local function get_file_type_info(entry)
    if entry.is_dir then
        return "📁", C.dir_col
    elseif entry.is_symlink then
        return "🔗", C.symlink_col
    elseif IMAGE_EXTS[entry.ext] then
        return "🖼 ", C.image_col
    elseif is_archive_file(entry) then
        return "📦", C.archive_col
    elseif CODE_EXTS[entry.ext] then
        return "📜", C.code_col
    elseif entry.is_exec then
        return "⚡", C.exec_col
    else
        return "📄", C.file_col
    end
end

if is_windows then
    read_dir_entries = function(dir_path, show_hidden)
        dir_path = dir_path or "."
        local pattern = dir_path
        if not pattern:match("[/\\]$") then
            pattern = pattern .. "\\*"
        else
            pattern = pattern .. "*"
        end

        local fd = ffi.new("WIN32_FIND_DATAA")
        local hFind = kernel32.FindFirstFileA(pattern, fd)
        if hFind == ffi.cast("void*", -1) or hFind == nil then return {} end

        local entries = {}
        repeat
            local name = ffi.string(fd.cFileName)
            if name ~= "."
                and name ~= ".."
                and (show_hidden or name:sub(1, 1) ~= ".") then
                local full_path
                if dir_path:match("[/\\]$") then
                    full_path = dir_path .. name
                else
                    full_path = dir_path .. "\\" .. name
                end

                local is_dir = (bit.band(fd.dwFileAttributes, 0x10) ~= 0)
                local is_symlink = (bit.band(fd.dwFileAttributes, 0x400) ~= 0)
                local size = tonumber(
                    fd.nFileSizeHigh
                ) * 4294967296 + tonumber(fd.nFileSizeLow)
                local mtime = tonumber(
                    fd.ftLastWriteTime.dwHighDateTime
                ) * 4294967296 + tonumber(fd.ftLastWriteTime.dwLowDateTime)

                local ext = name:match("%.([^.]+)$")
                ext = ext and ext:lower() or ""
                local is_exec = (
                    ext == "exe" or ext == "bat" or ext == "cmd" or ext == "ps1"
                )

                table.insert(entries, {
                    name = name,
                    path = full_path,
                    ext = ext,
                    size = size,
                    mtime = mtime,
                    size_str = format_bytes(size),
                    is_dir = is_dir,
                    is_exec = is_exec,
                    is_symlink = is_symlink,
                })
            end
        until kernel32.FindNextFileA(hFind, fd) == 0
        kernel32.FindClose(hFind)

        table.sort(entries, function(a, b)
            if a.is_dir ~= b.is_dir then
                return a.is_dir
            end
            return a.name:lower() < b.name:lower()
        end)

        return entries
    end

    resolve_canonical_path = function(path)
        local buf = ffi.new("char[4096]")
        if ffi.C._fullpath(buf, path, 4096) ~= nil then
            return ffi.string(buf)
        end
        return path
    end

    get_parent_dir = function(path)
        path = resolve_canonical_path(path)
        if path:match("^[a-zA-Z]:[/\\]?$") or path == "/" or path == "\\" then
            return path
        end
        local parent = path:match("^(.*)[/\\][^/\\]+$")
        if not parent or parent == "" then
            if path:match("^[a-zA-Z]:") then
                return path:sub(1, 2) .. "\\"
            end
            return "\\"
        end
        if parent:match("^[a-zA-Z]:$") then
            return parent .. "\\"
        end
        return parent
    end
else
    read_dir_entries = function(dir_path, show_hidden)
        dir_path = dir_path or "."
        local d = ffi.C.opendir(dir_path)
        if d == nil then return {} end

        local entries = {}
        local st = ffi.new("struct stat")

        while true do
            local ent = ffi.C.readdir(d)
            if ent == nil then break end
            local name = ffi.string(ent.d_name)

            if name ~= "."
                and name ~= ".."
                and (show_hidden or name:sub(1, 1) ~= ".") then
                local full_path = (
                    dir_path == "/" and ("/" .. name)
                        or (dir_path .. "/" .. name)
                )
                local size = 0
                local mtime = 0
                local is_dir = (ent.d_type == 4) -- DT_DIR
                local is_exec = false
                local is_symlink = (ent.d_type == 10) -- DT_LNK

                if posix_stat(full_path, st) == 0 then
                    local mode = tonumber(st.st_mode)
                    if ent.d_type == 4 then
                        is_dir = true
                    else
                        is_dir = (bit.band(mode, 0xF000) == 0x4000) -- S_ISDIR
                    end
                    -- S_IXUSR / S_IXGRP / S_IXOTH
                    is_exec = (bit.band(mode, 0x49) ~= 0)
                    size = tonumber(st.st_size)
                    mtime = tonumber(st.st_mtime)
                end

                local ext = name:match("%.([^.]+)$")
                ext = ext and ext:lower() or ""

                table.insert(entries, {
                    name = name,
                    path = full_path,
                    ext = ext,
                    size = size,
                    mtime = mtime,
                    size_str = format_bytes(size),
                    is_dir = is_dir,
                    is_exec = is_exec,
                    is_symlink = is_symlink,
                })
            end
        end
        ffi.C.closedir(d)

        table.sort(entries, function(a, b)
            if a.is_dir ~= b.is_dir then
                return a.is_dir
            end
            return a.name:lower() < b.name:lower()
        end)

        return entries
    end

    resolve_canonical_path = function(path)
        local buf = ffi.new("char[4096]")
        if ffi.C.realpath(path, buf) ~= nil then
            return ffi.string(buf)
        end
        return path
    end

    get_parent_dir = function(path)
        path = resolve_canonical_path(path)
        if path == "/" then return "/" end
        local parent = path:match("^(.*)/[^/]+$")
        if not parent or parent == "" then return "/" end
        return parent
    end
end

--- Return the bytes of all files below `path`, hidden ones included.
--- Links to directories are not followed: they can point outside `path` or
--- back to one of its parents.
local function calculate_dir_size(path)
    local total = 0
    local pending_dirs = { path }
    while #pending_dirs > 0 do
        local dir = table.remove(pending_dirs)
        for _, entry in ipairs(read_dir_entries(dir, true)) do
            if not entry.is_dir then
                total = total + (entry.size or 0)
            elseif not entry.is_symlink then
                table.insert(pending_dirs, entry.path)
            end
        end
    end
    return total
end

local function make_usage_bar(pct, bar_w)
    bar_w = bar_w or 10
    pct = math.max(0, math.min(100, pct or 0))
    local filled = math.floor((pct / 100) * bar_w + 0.5)
    local empty = math.max(0, bar_w - filled)
    local color = "\27[38;2;34;197;94m" -- green
    if pct >= 80 then
        color = "\27[38;2;239;68;68m" -- red
    elseif pct >= 50 then
        color = "\27[38;2;245;158;11m" -- amber/yellow
    end
    return string.format("%s[%s%s]%s %3d%%",
        color,
        string.rep("■", filled),
        string.rep("□", empty),
        "\27[0m",
        pct
    )
end

local function sort_entries(entries, mode)
    mode = mode or "name_asc"
    table.sort(entries, function(a, b)
        if a.is_dir ~= b.is_dir then
            return a.is_dir
        end
        if mode == "name_desc" then
            return a.name:lower() > b.name:lower()
        elseif mode == "size_asc" then
            if a.size ~= b.size then
                return a.size < b.size
            end
            return a.name:lower() < b.name:lower()
        elseif mode == "size" or mode == "size_desc" then
            if a.size ~= b.size then
                return a.size > b.size
            end
            return a.name:lower() < b.name:lower()
        elseif mode == "mtime_asc" then
            if (a.mtime or 0) ~= (b.mtime or 0) then
                return (a.mtime or 0) < (b.mtime or 0)
            end
            return a.name:lower() < b.name:lower()
        elseif mode == "mtime" or mode == "mtime_desc" then
            if (a.mtime or 0) ~= (b.mtime or 0) then
                return (a.mtime or 0) > (b.mtime or 0)
            end
            return a.name:lower() < b.name:lower()
        elseif mode == "ext_desc" then
            local a_ext = (a.ext or ""):lower()
            local b_ext = (b.ext or ""):lower()
            if a_ext ~= b_ext then
                return a_ext > b_ext
            end
            return a.name:lower() < b.name:lower()
        elseif mode == "ext" or mode == "ext_asc" then
            local a_ext = (a.ext or ""):lower()
            local b_ext = (b.ext or ""):lower()
            if a_ext ~= b_ext then
                return a_ext < b_ext
            end
            return a.name:lower() < b.name:lower()
        else -- default name_asc
            return a.name:lower() < b.name:lower()
        end
    end)
    return entries
end

local function is_root_dir(p)
    if not p then return true end
    if p == "/" or p == "\\" then return true end
    if is_windows and p:match("^[a-zA-Z]:[/\\]?$") then return true end
    return false
end

-- =============================================================================
-- Recursive Directory Scanner for Global Fuzzy Search
-- Uses native 'fd' or 'find' when available, ignoring .git, node_modules, etc.,
-- with no artificial max_files limits.
-- =============================================================================
local function create_file_entry_from_path(full_path, root_dir)
    local name = full_path:match("([^/\\]+)[/\\]?$") or full_path
    local ext = name:match("%.([^.]+)$")
    ext = ext and ext:lower() or ""

    local rel_path = full_path
    if rel_path:sub(1, #root_dir) == root_dir then
        rel_path = rel_path:sub(#root_dir + 1):gsub("^[/\\]+", "")
    end
    rel_path = (#rel_path > 0) and rel_path or name

    local size = 0
    local mtime = 0
    local is_dir = false
    local is_exec = false
    local is_symlink = false

    if is_windows then
        local fd = ffi.new("WIN32_FIND_DATAA")
        local hFind = kernel32.FindFirstFileA(full_path, fd)
        if hFind ~= ffi.cast("void*", -1) and hFind ~= nil then
            is_dir = (bit.band(fd.dwFileAttributes, 0x10) ~= 0)
            is_symlink = (bit.band(fd.dwFileAttributes, 0x400) ~= 0)
            size = tonumber(
                fd.nFileSizeHigh
            ) * 4294967296 + tonumber(fd.nFileSizeLow)
            mtime = tonumber(
                fd.ftLastWriteTime.dwHighDateTime
            ) * 4294967296 + tonumber(fd.ftLastWriteTime.dwLowDateTime)
            kernel32.FindClose(hFind)
        end
        is_exec = (ext == "exe" or ext == "bat" or ext == "cmd" or ext == "ps1")
    else
        local st = ffi.new("struct stat")
        if posix_stat(full_path, st) == 0 then
            local mode = tonumber(st.st_mode)
            is_dir = (bit.band(mode, 0xF000) == 0x4000)
            is_exec = (bit.band(mode, 0x49) ~= 0)
            size = tonumber(st.st_size)
            mtime = tonumber(st.st_mtime)
        end
    end

    return {
        name = name,
        path = full_path,
        rel_path = rel_path,
        ext = ext,
        size = size,
        mtime = mtime,
        size_str = format_bytes(size),
        is_dir = is_dir,
        is_exec = is_exec,
        is_symlink = is_symlink,
    }
end

local function scan_files_recursive(root_dir, show_hidden, preferred_engine)
    preferred_engine = preferred_engine or "fd"
    local results = {}
    local seen = {}

    -- 1. Try 'fd' or 'fdfind' if requested or fallback
    local fd_cmd_name = nil
    if is_command_available("fd") then
        fd_cmd_name = "fd"
    elseif is_command_available("fdfind") then
        fd_cmd_name = "fdfind"
    end

    if (preferred_engine == "fd" or preferred_engine == "auto")
        and fd_cmd_name then
        local hidden_flag = show_hidden and "-H " or ""
        local cmd = string.format(
            "%s -t f %s-E .git -E node_modules -E .hg -E .svn -E .cache . %s 2>%s",
            fd_cmd_name, hidden_flag, shell_quote(root_dir), devnull)
        local pipe = io.popen(cmd, "r")
        if pipe then
            for line in pipe:lines() do
                line = line:gsub("[\r\n]", "")
                if #line > 0 then
                    -- If fd returns relative path, resolve against root_dir
                    local full_path
                    if line:sub(1, 1) == "/" or line:match("^[a-zA-Z]:") then
                        full_path = line
                    else
                        full_path = (
                            root_dir == "/" and ("/" .. line)
                                or (root_dir .. "/" .. line)
                        )
                    end
                    if not seen[full_path] then
                        seen[full_path] = true
                        table.insert(
                            results,
                            create_file_entry_from_path(full_path, root_dir)
                        )
                    end
                end
            end
            pipe:close()
            return results, "fd"
        end
    end

    -- 2. Try POSIX 'find' if on Linux/macOS and (preferred is 'find' or
    -- fallback)
    if (
        preferred_engine == "find"
            or preferred_engine == "fd"
            or preferred_engine == "auto"
    )
        and not is_windows
        and is_command_available("find") then
        local prune_hidden = show_hidden and "" or "-o -name '.*'"
        local cmd = string.format(
            "find %s -type d \\( -name .git -o -name node_modules -o -name .hg -o -name .svn -o -name .cache %s \\) -prune -o -type f -print 2>%s",
            shell_quote(root_dir), prune_hidden, devnull)
        local pipe = io.popen(cmd, "r")
        if pipe then
            for line in pipe:lines() do
                line = line:gsub("[\r\n]", "")
                if #line > 0 and not seen[line] then
                    seen[line] = true
                    table.insert(
                        results, create_file_entry_from_path(line, root_dir)
                    )
                end
            end
            pipe:close()
            return results, "find"
        end
    end

    -- 3. Fallback / Built-in Lua recursive walker without artificial max_files
    -- cap
    local function walk(dir, depth)
        if depth > 24 then return end
        local entries = read_dir_entries(dir, show_hidden)
        for _, e in ipairs(entries) do
            local rel_path = e.path
            if rel_path:sub(1, #root_dir) == root_dir then
                rel_path = rel_path:sub(#root_dir + 1):gsub("^[/\\]+", "")
            end
            e.rel_path = (#rel_path > 0) and rel_path or e.name
            table.insert(results, e)

            if e.is_dir and not e.is_symlink then
                if e.name ~= ".git"
                    and e.name ~= "node_modules"
                    and e.name ~= ".hg"
                    and e.name ~= ".svn"
                    and e.name ~= ".cache" then
                    walk(e.path, depth + 1)
                end
            end
        end
    end

    walk(root_dir, 1)
    return results, "lua"
end

local function get_dir_display_name(p)
    if not p or is_root_dir(p) then return p or "/" end
    local name = p:match("([^/\\]+)[/\\]?$")
    return (name and #name > 0) and name or p
end

-- =============================================================================
-- 4. Content Preview Generators (Text, Code, Hex, and Image)
-- =============================================================================
local function highlight_code_line(line, ext)
    if ext == "lua" or ext == "py" or ext == "sh" then
        if line:find("^%s*%-%-") or line:find("^%s*#") then
            return C.syn_comment .. line .. C.reset
        end
    elseif ext == "c"
        or ext == "h"
        or ext == "cpp"
        or ext == "js"
        or ext == "rs"
        or ext == "go" then
        if line:find("^%s*//") or line:find("^%s*/%*") then
            return C.syn_comment .. line .. C.reset
        end
    end

    -- Highlight strings
    local hl = line:gsub("(\"[^\"]*\")", C.syn_string .. "%1" .. C.reset)
    hl = hl:gsub("('[^']*')", C.syn_string .. "%1" .. C.reset)

    -- Highlight common keywords
    local keywords = {
        "local", "function", "return", "if", "then", "else", "elseif", "end",
                       "for", "while", "do", "break", "import", "def", "class",
                       "struct" }
    for _, kw in ipairs(keywords) do
        hl = hl:gsub("%f[%a]" .. kw .. "%f[%A]", C.syn_keyword .. kw .. C.reset)
    end

    return hl
end

local function generate_text_preview(filepath, ext, max_lines, max_cols)
    local f = io.open(filepath, "r")
    if not f then return { C.dim .. "(Cannot read file)" .. C.reset } end

    local lines = {}
    local count = 0
    local pad_width = (max_lines >= 10000) and 5
        or ((max_lines >= 1000) and 4 or 3)
    local num_fmt = string.format("%%s%%%dd%%s │ ", pad_width)

    while count < max_lines do
        local line = f:read("*l")
        if not line then break end
        line = line:gsub("\r$", "")
        count = count + 1
        -- Replace tabs with 4 spaces
        line = line:gsub("\t", "    ")
        local num_str = string.format(num_fmt, C.dim, count, C.reset)
        local code_str = highlight_code_line(line, ext)
        table.insert(lines, num_str .. code_str)
    end

    local next_line = f:read("*l")
    if next_line then
        local cur_pos = f:seek()
        local total_lines = count + 1
        local file_size = f:seek("end") or 0
        if file_size < 5 * 1024 * 1024 and cur_pos then
            f:seek("set", cur_pos)
            while true do
                local chunk = f:read(65536)
                if not chunk or #chunk == 0 then break end
                local _, nls = chunk:gsub("\n", "\n")
                total_lines = total_lines + nls
            end
            table.insert(
                lines,
                string.format(
                    "%s─── [Preview truncated at line %d of %d · Press 'e' or Enter to open] ───%s",
                C.dim, count, total_lines, C.reset))
        else
            table.insert(
                lines,
                string.format(
                    "%s─── [Preview truncated at line %d · Press 'e' or Enter to open] ───%s",
                C.dim, count, C.reset))
        end
    end
    f:close()

    if #lines == 0 then
        return { C.dim .. "(Empty file)" .. C.reset }
    end
    return lines
end

local function generate_dir_preview(dirpath, max_lines, show_hidden)
    local entries = read_dir_entries(dirpath, show_hidden)
    local lines = {}

    table.insert(
        lines,
        string.format(
            "%s📂 Directory: %s (%d items)%s",
            C.syn_header,
            get_dir_display_name(dirpath),
            #entries, C.reset
        )
    )
    table.insert(lines, C.dim .. string.rep("─", 36) .. C.reset)

    for i = 1, math.min(#entries, max_lines - 2) do
        local e = entries[i]
        local icon, col = get_file_type_info(e)
        table.insert(lines, string.format(" %s %s%-24s%s %s%6s%s",
            icon, col, truncate(e.name, 24), C.reset, C.dim, e.size_str,
            C.reset))
    end

    if #entries > max_lines - 2 then
        table.insert(
            lines,
            string.format(
                " %s... and %d more items%s",
                C.dim,
                #entries - (max_lines - 2),
                C.reset
            )
        )
    end
    return lines
end

local function generate_hex_preview(filepath, max_lines)
    local f = io.open(filepath, "rb")
    if not f then return { C.dim .. "(Cannot read binary file)" .. C.reset } end

    local lines = {}
    table.insert(lines, C.syn_header .. "BINARY HEX DUMP" .. C.reset)
    local offset = 0

    while #lines < max_lines do
        local chunk = f:read(16)
        if not chunk or #chunk == 0 then break end

        local hex = {}
        local ascii = {}
        for i = 1, #chunk do
            local b = chunk:byte(i)
            table.insert(hex, string.format("%02X", b))
            if b >= 32 and b <= 126 then
                table.insert(ascii, string.char(b))
            else
                table.insert(ascii, ".")
            end
        end

        local hex_str = table.concat(hex, " ")
        local pad = string.rep("   ", 16 - #chunk)
        table.insert(lines, string.format("%s%06X%s │ %s%s │ %s%s%s",
            C.dim, offset, C.reset, hex_str, pad, C.syn_string,
            table.concat(ascii), C.reset))
        offset = offset + #chunk
    end
    f:close()
    return lines
end

local function parse_zip_central_directory(filepath)
    local f = io.open(filepath, "rb")
    if not f then return nil end
    local size = f:seek("end")
    if not size or size < 22 then
        f:close()
        return nil
    end

    local read_len = math.min(size, 65536)
    f:seek("set", size - read_len)
    local tail = f:read(read_len)
    if not tail then
        f:close()
        return nil
    end

    -- Search backwards for End of Central Directory signature: PK\5\6
    local eocd_sig = "\80\75\5\6"
    local pos = 1
    local eocd_pos = nil
    while true do
        local p = tail:find(eocd_sig, pos, true)
        if not p then break end
        eocd_pos = p
        pos = p + 1
    end

    if not eocd_pos or eocd_pos + 21 > #tail then
        f:close()
        return nil
    end

    local count = tail:byte(eocd_pos + 10) + tail:byte(eocd_pos + 11) * 256
    local cd_offset = tail:byte(eocd_pos + 16) + tail
        :byte(eocd_pos + 17) * 256 +
                      tail:byte(eocd_pos + 18) * 65536 + tail
                          :byte(eocd_pos + 19) * 16777216

    if cd_offset >= size then
        f:close()
        return nil
    end

    f:seek("set", cd_offset)
    local entries = {}
    local total_uncompressed = 0

    for i = 1, count do
        local hdr = f:read(46)
        if not hdr or #hdr < 46 or hdr:sub(1, 4) ~= "\80\75\1\2" then break end
        local comp_sz = hdr:byte(21) + hdr:byte(22) * 256 + hdr
            :byte(23) * 65536 + hdr:byte(24) * 16777216
        local uncomp_sz = hdr:byte(25) + hdr:byte(26) * 256 + hdr
            :byte(27) * 65536 + hdr:byte(28) * 16777216
        local fn_len = hdr:byte(29) + hdr:byte(30) * 256
        local extra_len = hdr:byte(31) + hdr:byte(32) * 256
        local comm_len = hdr:byte(33) + hdr:byte(34) * 256

        local fn = f:read(fn_len) or ""
        f:seek("cur", extra_len + comm_len)

        local is_dir = fn:sub(-1) == "/"
        total_uncompressed = total_uncompressed + uncomp_sz
        table.insert(entries, {
            name = fn,
            size = uncomp_sz,
            comp_size = comp_sz,
            is_dir = is_dir,
        })
    end
    f:close()

    return {
        entries = entries,
        total_uncompressed = total_uncompressed,
        count = #entries,
    }
end

-- What "tar -tvf" prints after the mode. bsdtar (Windows, macOS) has a link
-- count and puts the month or the day first; GNU tar has neither.
local TAR_LINE_PATTERNS = {
    "^(%S+)%s+%d+%s+.-%s+(%d+)%s+%a%S*%s+%d+%s+[%d:]+%s(.+)$",
    "^(%S+)%s+%d+%s+.-%s+(%d+)%s+%d+%s+%a%S*%s+[%d:]+%s(.+)$",
    "^(%S+)%s+%S+%s+(%d+)%s+%d+%-%d+%-%d+%s+[%d:]+%s(.+)$",
}

--- Read one line of "tar -tvf". A line in an unknown format becomes an entry
--- with the whole line as its name and the size 0.
local function parse_tar_line(line)
    for _, pattern in ipairs(TAR_LINE_PATTERNS) do
        local mode, size, name = line:match(pattern)
        if mode then
            return {
                name = name,
                size = tonumber(size),
                mode = mode,
                is_dir = mode:sub(1, 1) == "d" or name:sub(-1) == "/",
            }
        end
    end
    return { name = line, size = 0, is_dir = line:sub(-1) == "/" }
end

--- Return the tar command to use. GNU tar, which Git adds to the PATH, takes
--- the "C:" of a Windows path for a remote host.
local function get_tar_command()
    if not is_windows then
        return "tar"
    end
    local system_tar = (os.getenv("SystemRoot") or "C:\\Windows")
        .. "\\System32\\tar.exe"
    return path_exists(system_tar) and system_tar or "tar --force-local"
end

local function parse_tar_directory(filepath)
    local cmd = string.format(
        "%s -tvf %s 2>%s", get_tar_command(), shell_quote(filepath), devnull
    )
    local pipe = io.popen(cmd, "r")
    if not pipe then return nil end

    local entries = {}
    local total_uncompressed = 0

    for line in pipe:lines() do
        line = line:gsub("\r$", "")
        if #line > 0 then
            local entry = parse_tar_line(line)
            total_uncompressed = total_uncompressed + entry.size
            table.insert(entries, entry)
        end
    end
    pipe:close()

    if #entries == 0 then return nil end
    return {
        entries = entries,
        total_uncompressed = total_uncompressed,
        count = #entries,
    }
end

local function parse_7z_directory(filepath)
    if not is_command_available("7z") then return nil end
    local cmd = string.format(
        "7z l -ba %s 2>%s", shell_quote(filepath), devnull
    )
    local pipe = io.popen(cmd, "r")
    if not pipe then return nil end

    local entries = {}
    local total_uncompressed = 0
    for line in pipe:lines() do
        line = line:gsub("\r$", "")
        local d, t, attr, sz, comp_sz, path = line:match(
            "^(%S+)%s+(%S+)%s+(%S+)%s+(%d+)%s*(%d*)%s+(.+)$"
        )
        if path then
            local sz_num = tonumber(sz) or 0
            local is_dir = (attr:find("D") ~= nil) or (path:sub(-1) == "/")
            total_uncompressed = total_uncompressed + sz_num
            table.insert(entries, {
                name = path,
                size = sz_num,
                is_dir = is_dir,
            })
        end
    end
    pipe:close()
    if #entries == 0 then return nil end
    return {
        entries = entries,
        total_uncompressed = total_uncompressed,
        count = #entries,
    }
end

local function parse_gzip_info(filepath)
    if not is_command_available("gzip") then return nil end
    local cmd = string.format("gzip -l %s 2>%s", shell_quote(filepath), devnull)
    local pipe = io.popen(cmd, "r")
    if not pipe then return nil end
    local header = pipe:read("*l")
    local data = pipe:read("*l")
    pipe:close()
    if not data then return nil end
    local comp_sz, uncomp_sz, ratio, uncomp_name = data:match(
        "^%s*(%d+)%s+(%d+)%s+(%S+)%s+(.+)$"
    )
    if uncomp_name then
        local uncomp_num = tonumber(uncomp_sz) or 0
        local comp_num = tonumber(comp_sz) or 0
        return {
            entries = {
                {
                    name = uncomp_name,
                    size = uncomp_num,
                    comp_size = comp_num,
                    is_dir = false,
                }
            },
            total_uncompressed = uncomp_num,
            count = 1,
            ratio = ratio,
        }
    end
    return nil
end

local function generate_archive_preview(filepath, ext, max_lines, max_cols)
    local filename = filepath:match("([^/\\]+)$") or filepath
    local lower_name = filename:lower()
    local lower_ext = (ext or ""):lower()

    local archive_info = nil

    if lower_ext == "zip"
        or lower_ext == "jar"
        or lower_ext == "apk"
        or lower_ext == "war" then
        archive_info = parse_zip_central_directory(filepath)
        if not archive_info and is_command_available("unzip") then
            local pipe = io.popen(
                string.format(
                    "unzip -l -q %s 2>%s", shell_quote(filepath), devnull
                ),
                "r"
            )
            if pipe then
                local entries = {}
                local total_sz = 0
                for line in pipe:lines() do
                    local sz, d, t, path = line:match(
                        "^%s*(%d+)%s+(%S+)%s+(%S+)%s+(.+)$"
                    )
                    if path and not path:match("^%-%-%-%-") then
                        local sz_num = tonumber(sz) or 0
                        local is_dir = path:sub(-1) == "/"
                        total_sz = total_sz + sz_num
                        table.insert(
                            entries,
                            { name = path, size = sz_num, is_dir = is_dir }
                        )
                    end
                end
                pipe:close()
                if #entries > 0 then
                    archive_info = {
                        entries = entries,
                        total_uncompressed = total_sz,
                        count = #entries
                    }
                end
            end
        end
    end

    if not archive_info
        and (lower_ext == "tar" or lower_name:match("%.tar%.[a-z0-9]+$") or
       lower_ext == "tgz"
           or lower_ext == "tbz2"
           or lower_ext == "txz"
           or lower_ext == "tar.gz") then
        archive_info = parse_tar_directory(filepath)
    end

    if not archive_info and (lower_ext == "7z" or lower_ext == "rar") then
        archive_info = parse_7z_directory(filepath)
    end

    if not archive_info
        and (
            lower_ext == "gz"
                or lower_ext == "bz2"
                or lower_ext == "xz"
                or lower_ext == "zst"
        ) then
        archive_info = parse_tar_directory(filepath)
        if not archive_info and lower_ext == "gz" then
            archive_info = parse_gzip_info(filepath)
        end
    end

    -- Universal fallback
    if not archive_info then
        archive_info = parse_tar_directory(filepath)
    end

    local lines = {}
    if not archive_info or #archive_info.entries == 0 then
        table.insert(
            lines,
            string.format("%s📦 Archive: %s%s", C.syn_header, filename, C.reset)
        )
        table.insert(lines, C.dim .. string.rep("─", 36) .. C.reset)
        table.insert(
            lines,
            C.dim .. "(Cannot inspect archive contents or archive is empty)"
                .. C.reset
        )
        return lines
    end

    local count_str = string.format(
        "%d %s", archive_info.count,
        archive_info.count == 1 and "item" or "items"
    )
    local size_str = archive_info.total_uncompressed > 0
        and (", " .. format_bytes(archive_info.total_uncompressed))
        or ""
    table.insert(
        lines,
        string.format(
            "%s📦 Archive: %s (%s%s)%s",
            C.syn_header, filename, count_str, size_str, C.reset
        )
    )
    table.insert(
        lines, C.dim .. string.rep("─", math.min(max_cols or 36, 44)) .. C.reset
    )

    local entries = archive_info.entries
    local max_visible = math.max(1, max_lines - 2)
    local avail_cols = math.max(20, (max_cols or 40) - 14)

    for i = 1, math.min(#entries, max_visible) do
        local e = entries[i]
        local icon, col
        if e.is_dir then
            icon, col = "📁", C.dir_col
        else
            local item_ext = e.name:match("%.([^.]+)$")
            item_ext = item_ext and item_ext:lower() or ""
            icon, col = get_file_type_info(
                { is_dir = false, ext = item_ext, name = e.name }
            )
        end
        local sz_display = e.size > 0 and format_bytes(e.size)
            or (e.is_dir and "--" or "0 B")
        table.insert(lines, string.format(" %s %s%-24s%s %s%7s%s",
            icon, col, truncate(e.name, avail_cols), C.reset, C.dim, sz_display,
            C.reset))
    end

    if #entries > max_visible then
        table.insert(
            lines,
            string.format(
                " %s... and %d more items%s",
                C.dim, #entries - max_visible, C.reset
            )
        )
    end

    return lines
end

local function generate_image_preview(filepath, max_w, max_h)
    -- shell_quote, not %q: inside double quotes sh still runs $(...).
    local quoted_path = shell_quote(filepath)
    local resize_args = string.format(
        "%s -resize %dx%d ppm:- 2>%s", quoted_path, max_w, max_h * 2, devnull
    )
    local cmd = "magick " .. resize_args
    if not is_windows then
        cmd = cmd .. " || convert " .. resize_args
    end
    local pipe = io.popen(cmd, popen_rb)
    local img_data = nil
    if pipe then
        img_data = pipe:read("*a")
        pipe:close()
    end

    if not img_data or #img_data == 0 then
        local ffmpeg_cmd = string.format(
            "ffmpeg -v error -i %s"
                .. " -vf scale=%d:%d:force_original_aspect_ratio=decrease"
                .. " -f image2pipe -vcodec ppm - 2>%s",
            quoted_path, max_w, max_h * 2, devnull)
        local fpipe = io.popen(ffmpeg_cmd, popen_rb)
        if fpipe then
            img_data = fpipe:read("*a")
            fpipe:close()
        end
    end

    if not img_data or #img_data == 0 then
        return {
            C.dim .. "Image file: "
                .. (filepath:match("([^/\\]+)$") or filepath) .. C.reset,
            C.dim .. "(Install ffmpeg or ImageMagick for graphics preview)"
                .. C.reset
        }
    end

    local pos = 1
    local function next_token()
        while pos <= #img_data do
            local ch = img_data:sub(pos, pos)
            pos = pos + 1
            if ch == '#' then
                while pos <= #img_data and img_data:sub(pos, pos) ~= '\n' do
                    pos = pos + 1
                end
                pos = pos + 1
            elseif not ch:match("%s") then
                local s = pos - 1
                while pos <= #img_data
                    and not img_data:sub(pos, pos):match("%s") do
                    pos = pos + 1
                end
                local tok = img_data:sub(s, pos - 1)
                if pos <= #img_data and img_data:sub(pos, pos):match("%s") then
                    pos = pos + 1
                end
                return tok
            end
        end
        return nil
    end

    local magic = next_token()
    if magic ~= "P6" then
        return {
            C.dim .. "Image file: "
                .. (filepath:match("([^/\\]+)$") or filepath) .. C.reset
        }
    end
    local w = tonumber(next_token())
    local h = tonumber(next_token())
    local maxval = tonumber(next_token())
    if not w or not h or w <= 0 or h <= 0 then return {} end

    local raw = img_data:sub(pos, pos + w * h * 3 - 1)
    if #raw < w * h * 3 then return {} end

    local lines = {}
    for y = 0, h - 1, 2 do
        local line = {}
        for x = 0, w - 1 do
            local top_idx = (y * w + x) * 3 + 1
            local tr, tg, tb = raw:byte(top_idx, top_idx + 2)
            local br, bg, bb = tr, tg, tb
            if y + 1 < h then
                local bot_idx = ((y + 1) * w + x) * 3 + 1
                br, bg, bb = raw:byte(bot_idx, bot_idx + 2)
            end
            table.insert(
                line, string.format("\27[48;2;%d;%d;%dm\27[38;2;%d;%d;%dm▄",
                tr or 0, tg or 0, tb or 0, br or 0, bg or 0, bb or 0))
        end
        table.insert(line, C.reset)
        table.insert(lines, table.concat(line))
    end
    return lines
end

--- Build the frame of the fullscreen image view for a terminal of `term_h`
--- rows. It writes every row, so nothing of the previous view stays.
local function render_image_frame(header, image_lines, footer, term_h)
    local out = { "\27[?2026h\27[?25l" }
    for row = 1, term_h do
        local content = image_lines[row - 1] or ""
        if row == 1 then
            content = header
        elseif row == term_h then
            content = footer
        end
        table.insert(
            out, string.format("\27[%d;1H%s\27[0m\27[K", row, content)
        )
    end
    table.insert(out, "\27[?2026l")
    return table.concat(out)
end

local function show_image_fullscreen(images, selected_idx)
    local image_indices = {}
    for idx, entry in ipairs(images) do
        if IMAGE_EXTS[entry.ext] then
            table.insert(image_indices, idx)
        end
    end

    local image_pos = 1
    for pos, idx in ipairs(image_indices) do
        if idx == selected_idx then
            image_pos = pos
            break
        end
    end

    local function render()
        local entry = images[image_indices[image_pos]]
        local term_w, term_h = get_terminal_size()
        local header = string.format("  %s%s%s  %s[%d/%d]%s",
            C.bold, remove_control_codes(entry.name), C.reset,
            C.dim, image_pos, #image_indices, C.reset)
        local footer = "  " .. C.dim
            .. "[←/→] Previous/Next  [q/Esc/Enter] Return to Lumina" .. C.reset
        local image_lines = generate_image_preview(
            entry.path, math.max(1, term_w - 2), math.max(1, term_h - 4)
        )

        io.write(render_image_frame(header, image_lines, footer, term_h))
        io.flush()
    end

    render()
    while true do
        local k = read_key()
        if k == "q" or k == "Q" or k == "ESC" or k == "ENTER" or k == "\3" then
            return image_indices[image_pos]
        elseif k == "LEFT" and #image_indices > 1 then
            image_pos = (image_pos - 2 + #image_indices) % #image_indices + 1
            render()
        elseif k == "RIGHT" and #image_indices > 1 then
            image_pos = image_pos % #image_indices + 1
            render()
        end
    end
end

-- =============================================================================
-- Modal Interactive Fuzzy File Finder
-- Recursive fuzzy file search across project tree with live ranking and instant
-- preview
-- =============================================================================
local function show_fuzzy_finder(root_dir, show_hidden)
    local ENGINES = { "fd", "find", "lua" }
    local engine_idx = 1
    local current_engine = ENGINES[engine_idx]

    local all_files, active_engine = scan_files_recursive(
        root_dir, show_hidden, current_engine
    )
    local query = ""
    local sel_idx = 1
    local scroll_offset = 0

    local function get_matches()
        if #query == 0 then
            return all_files
        end
        local scored = {}
        for _, file in ipairs(all_files) do
            local matched, score = fuzzy_score(
                query, file.rel_path or file.name
            )
            if matched then
                table.insert(scored, { file = file, score = score })
            end
        end
        table.sort(scored, function(a, b)
            if a.score ~= b.score then return a.score > b.score end
            return (a.file.rel_path or a.file.name):lower()
                < (b.file.rel_path or b.file.name):lower()
        end)
        local res = {}
        for _, item in ipairs(scored) do
            table.insert(res, item.file)
        end
        return res
    end

    local visible_rows = 10

    local function render_modal(matches)
        local term_w, term_h = get_terminal_size()
        local box_w = math.max(40, math.min(term_w - 6, 88))
        local box_h = math.max(12, math.min(term_h - 4, 22))
        local start_x = math.floor((term_w - box_w) / 2)
        local start_y = math.floor((term_h - box_h) / 2)

        visible_rows = box_h - 5 -- border, prompt, divider, list rows, footer
        if sel_idx <= scroll_offset then
            scroll_offset = sel_idx - 1
        elseif sel_idx > scroll_offset + visible_rows then
            scroll_offset = sel_idx - visible_rows
        end

        local out = { "\27[?2026h" }
        local bcol = C.border_focus

        -- Header with live engine badge
        local engine_badge = string.format(
            "[%s]", active_engine or current_engine
        )
        local title_str = string.format(
            " FUZZY FILE SEARCH (%d/%d) %s ", #matches, #all_files, engine_badge
        )
        local top_fill = string.rep(
            "─", math.max(0, box_w - 2 - visual_len(title_str))
        )
        table.insert(out, string.format("\27[%d;%dH%s╭%s%s%s%s╮%s",
            start_y, start_x, bcol, C.bold .. C.header_path, title_str, bcol,
            top_fill, C.reset))

        -- Prompt Input Line
        local prompt_prefix = "  > "
        local cur_cursor = "\27[7m \27[0m"
        local input_display = C.bold
            .. (C.status_accent or "\27[1;38;2;251;191;36m") .. query
            .. cur_cursor .. C.reset
        local prompt_w = visual_len(prompt_prefix) + visual_len(query) + 1
        local prompt_pad = string.rep(" ", math.max(0, box_w - 2 - prompt_w))
        table.insert(out, string.format("\27[%d;%dH%s│%s%s%s%s│%s",
            start_y + 1, start_x, bcol, C.reset, prompt_prefix .. input_display,
            prompt_pad, bcol, C.reset))

        -- Divider
        local div_fill = string.rep("─", math.max(0, box_w - 2))
        table.insert(
            out,
            string.format(
                "\27[%d;%dH%s├%s┤%s", start_y + 2, start_x, bcol, div_fill,
                C.reset
            )
        )

        -- File List Rows
        local end_idx = math.min(#matches, scroll_offset + visible_rows)
        for r = 1, visible_rows do
            local item_idx = scroll_offset + r
            local file = matches[item_idx]
            local row_y = start_y + 2 + r
            if file then
                local is_sel = (item_idx == sel_idx)
                local icon, col = get_file_type_info(file)
                local prefix = is_sel and " ▶ " or "   "
                local name_display = remove_control_codes(
                    file.rel_path or file.name
                )
                local avail_w = box_w - 2 - visual_len(prefix) - 4 - visual_len(
                    file.size_str
                ) - 2
                if visual_len(name_display) > avail_w then
                    name_display = "..."
                        .. name_display:sub(-math.max(10, avail_w - 4))
                end

                local text_part = prefix .. icon .. " " .. name_display
                local pad = math.max(
                    1,
                    box_w - 2 - visual_len(text_part) - visual_len(
                        file.size_str
                    )
                )
                local row_content
                if is_sel then
                    row_content = C.cursor_bg .. text_part
                        .. string.rep(" ", pad) .. file.size_str .. C.reset
                else
                    row_content = col .. text_part .. string.rep(" ", pad)
                        .. C.dim .. file.size_str .. C.reset
                end
                table.insert(
                    out,
                    string.format(
                        "\27[%d;%dH%s│%s%s│%s", row_y, start_x, bcol,
                        row_content, bcol, C.reset
                    )
                )
            else
                local blank_pad = string.rep(" ", box_w - 2)
                table.insert(
                    out,
                    string.format(
                        "\27[%d;%dH%s│%s%s│%s", row_y, start_x, bcol, blank_pad,
                        bcol, C.reset
                    )
                )
            end
        end

        -- Footer / Key Hints
        local hint_text =
            " [Enter] Open  [Tab] Engine  [↑/↓/PgUp/PgDn] Select  [Esc] Cancel "
        local hint_pad = string.rep(
            "─", math.max(0, box_w - 2 - visual_len(hint_text))
        )
        table.insert(out, string.format("\27[%d;%dH%s╰%s%s%s%s╯%s",
            start_y + box_h - 1, start_x, bcol, C.dim, hint_text, bcol,
            hint_pad, C.reset))

        table.insert(out, "\27[?2026l")
        io.write(table.concat(out))
        io.flush()
    end

    local matches = get_matches()
    render_modal(matches)

    while true do
        local k = read_key()
        if k then
            if k == "SPACE" then k = " " end
            if k == "ESC" or k == "\3" then
                return nil
            elseif k == "ENTER" then
                return matches[sel_idx]
            elseif k == "TAB" then
                -- Cycle find engine: fd -> find -> lua
                engine_idx = (engine_idx % #ENGINES) + 1
                current_engine = ENGINES[engine_idx]
                all_files, active_engine = scan_files_recursive(
                    root_dir, show_hidden, current_engine
                )
                matches = get_matches()
                sel_idx = 1
                scroll_offset = 0
                render_modal(matches)
            elseif k == "UP" then
                if sel_idx > 1 then
                    sel_idx = sel_idx - 1
                    render_modal(matches)
                end
            elseif k == "DOWN" then
                if sel_idx < #matches then
                    sel_idx = sel_idx + 1
                    render_modal(matches)
                end
            elseif k == "PAGE_UP" or k == "\21" or k == "CTRL_U" then
                if sel_idx > 1 then
                    sel_idx = math.max(1, sel_idx - visible_rows)
                    render_modal(matches)
                end
            elseif k == "PAGE_DOWN" or k == "\4" or k == "CTRL_D" then
                if sel_idx < #matches then
                    sel_idx = math.min(#matches, sel_idx + visible_rows)
                    render_modal(matches)
                end
            elseif k == "HOME" then
                if sel_idx > 1 then
                    sel_idx = 1
                    render_modal(matches)
                end
            elseif k == "END" then
                if sel_idx < #matches then
                    sel_idx = #matches
                    render_modal(matches)
                end
            elseif k == "BACKSPACE" then
                if #query > 0 then
                    query = query:sub(1, -2)
                    matches = get_matches()
                    sel_idx = 1
                    scroll_offset = 0
                    render_modal(matches)
                end
            elseif #k == 1 and k:byte(1) >= 32 and k:byte(1) <= 126 then
                query = query .. k
                matches = get_matches()
                sel_idx = 1
                scroll_offset = 0
                render_modal(matches)
            end
        end
    end
end

-- =============================================================================
-- Generic Modal Dialogs (Text Input & Confirmation)
-- =============================================================================
local function show_input_modal(title, prompt_label, default_text)
    local text = default_text or ""
    local term_w, term_h = get_terminal_size()
    local box_w = math.max(40, math.min(term_w - 8, 64))
    local box_h = 7
    local start_x = math.floor((term_w - box_w) / 2)
    local start_y = math.floor((term_h - box_h) / 2)
    local bcol = C.border_focus

    local function render()
        local out = { "\27[?2026h" }
        local title_str = string.format(" %s ", title)
        local top_fill = string.rep(
            "─", math.max(0, box_w - 2 - visual_len(title_str))
        )
        table.insert(out, string.format("\27[%d;%dH%s╭%s%s%s%s╮%s",
            start_y, start_x, bcol, C.bold .. C.header_path, title_str, bcol,
            top_fill, C.reset))

        local p_str = " " .. prompt_label .. " "
        local cur = "\27[7m \27[0m"
        local shown_text = remove_control_codes(text)
        local input_str = C.bold
            .. (C.status_accent or "\27[1;38;2;251;191;36m") .. shown_text
            .. cur .. C.reset
        local content_w = visual_len(p_str) + visual_len(shown_text) + 1
        local pad = string.rep(" ", math.max(0, box_w - 2 - content_w))
        table.insert(out, string.format("\27[%d;%dH%s│%s%s%s%s│%s",
            start_y + 1, start_x, bcol, C.reset, p_str .. input_str, pad, bcol,
            C.reset))

        for r = 2, box_h - 2 do
            local blank_pad = string.rep(" ", box_w - 2)
            table.insert(
                out,
                string.format(
                    "\27[%d;%dH%s│%s%s│%s", start_y + r, start_x, bcol,
                    blank_pad, bcol, C.reset
                )
            )
        end

        local hint = " [Enter] Confirm  [Esc] Cancel "
        local bot_fill = string.rep(
            "─", math.max(0, box_w - 2 - visual_len(hint))
        )
        table.insert(out, string.format("\27[%d;%dH%s╰%s%s%s%s╯%s",
            start_y + box_h - 1, start_x, bcol, C.dim, hint, bcol, bot_fill,
            C.reset))

        table.insert(out, "\27[?2026l")
        io.write(table.concat(out))
        io.flush()
    end

    render()
    while true do
        local k = read_key()
        if k then
            if k == "SPACE" then k = " " end
            if k == "ESC" or k == "\3" then
                return nil
            elseif k == "ENTER" then
                return text
            elseif k == "BACKSPACE" then
                if #text > 0 then
                    text = text:sub(1, -2)
                    render()
                end
            elseif #k == 1 and k:byte(1) >= 32 and k:byte(1) <= 126 then
                text = text .. k
                render()
            end
        end
    end
end

local function show_confirm_modal(title, message)
    local term_w, term_h = get_terminal_size()
    local box_w = math.max(40, math.min(term_w - 8, 64))
    local box_h = 5
    local start_x = math.floor((term_w - box_w) / 2)
    local start_y = math.floor((term_h - box_h) / 2)
    local bcol = "\27[1;38;2;239;68;68m" -- red accent

    local out = { "\27[?2026h" }
    local title_str = string.format(" %s ", title)
    local top_fill = string.rep(
        "─", math.max(0, box_w - 2 - visual_len(title_str))
    )
    table.insert(out, string.format("\27[%d;%dH%s╭%s%s%s%s╮%s",
        start_y, start_x, bcol, C.bold .. "\27[1;31m", title_str, bcol,
        top_fill, C.reset))

    local msg_line = " " .. truncate(message, box_w - 4)
    local pad = string.rep(" ", math.max(0, box_w - 2 - visual_len(msg_line)))
    table.insert(out, string.format("\27[%d;%dH%s│%s%s%s│%s",
        start_y + 1, start_x, bcol, C.reset .. msg_line, pad, bcol, C.reset))

    for r = 2, box_h - 2 do
        local blank_pad = string.rep(" ", box_w - 2)
        table.insert(
            out,
            string.format(
                "\27[%d;%dH%s│%s%s│%s", start_y + r, start_x, bcol, blank_pad,
                bcol, C.reset
            )
        )
    end

    local hint = " [y] Yes  [n/Esc] No "
    local bot_fill = string.rep("─", math.max(0, box_w - 2 - visual_len(hint)))
    table.insert(out, string.format("\27[%d;%dH%s╰%s%s%s%s╯%s",
        start_y + box_h - 1, start_x, bcol, C.dim, hint, bcol, bot_fill,
        C.reset))

    table.insert(out, "\27[?2026l")
    io.write(table.concat(out))
    io.flush()

    while true do
        local k = read_key()
        if k then
            if k == "y" or k == "Y" then
                return true
            else
                return false
            end
        end
    end
end

local function render_command_modal_frame(
    text, current_file, tagged_files, current_dir, term_w, term_h
)
    term_w = term_w or 100
    term_h = term_h or 30
    local box_w = math.max(50, math.min(term_w - 6, 76))
    local box_h = 7
    local start_x = math.floor((term_w - box_w) / 2)
    local start_y = math.floor((term_h - box_h) / 2)
    local bcol = C.border_focus

    local out = { "\27[?2026h" }
    local title_str = " RUN SHELL COMMAND "
    local top_fill = string.rep(
        "─", math.max(0, box_w - 2 - visual_len(title_str))
    )
    table.insert(out, string.format("\27[%d;%dH%s╭%s%s%s%s╮%s",
        start_y, start_x, bcol, C.bold .. C.header_path, title_str, bcol,
        top_fill, C.reset))

    -- Row 1: Command prompt & input
    local p_str = " Command: "
    local cur = "\27[7m \27[0m"
    local input_display = truncate(text, box_w - 2 - visual_len(p_str) - 2)
    local input_str = C.bold .. (C.status_accent or "\27[1;38;2;251;191;36m")
        .. input_display .. cur .. C.reset
    local content_w = visual_len(p_str) + visual_len(input_display) + 1
    local pad1 = string.rep(" ", math.max(0, box_w - 2 - content_w))
    table.insert(out, string.format("\27[%d;%dH%s│%s%s%s%s│%s",
        start_y + 1, start_x, bcol, C.reset, p_str .. input_str, pad1, bcol,
        C.reset))

    -- Row 2: Live Macro Expansion Preview
    local expanded = expand_command_macros(
        text, current_file, tagged_files, current_dir
    )
    local prev_label = " Preview: "
    local prev_text = (#text > 0) and expanded
        or "(type command with %f, %s, %d, %%)"
    local prev_col = (#text > 0) and (C.symlink_col or "\27[38;2;6;182;212m")
        or C.dim
    local prev_display = truncate(prev_text, box_w - 2 - visual_len(prev_label))
    local pad2 = string.rep(
        " ",
        math.max(
            0, box_w - 2 - visual_len(prev_label) - visual_len(prev_display)
        )
    )
    table.insert(out, string.format("\27[%d;%dH%s│%s%s%s│%s",
        start_y + 2, start_x, bcol,
        C.dim .. prev_label .. prev_col .. prev_display, pad2, bcol, C.reset))

    -- Row 3: Macro tokens reference hint
    local hint_tokens = " Tokens: %f: file  %s: selection  %d: dir  %%: %"
    local hint_pad = string.rep(
        " ", math.max(0, box_w - 2 - visual_len(hint_tokens))
    )
    table.insert(out, string.format("\27[%d;%dH%s│%s%s%s│%s",
        start_y + 3, start_x, bcol, C.dim .. hint_tokens, hint_pad, bcol,
        C.reset))

    -- Row 4: Target context info
    local tagged_cnt = tagged_files and #tagged_files or 0
    local ctx_info
    if tagged_cnt > 0 then
        ctx_info = string.format(" Target: %d tagged item(s)", tagged_cnt)
    elseif current_file and current_file ~= "" then
        local fname = current_file:match("([^/\\]+)$") or current_file
        ctx_info = string.format(" Target: %s", truncate(fname, box_w - 14))
    else
        ctx_info = " Target: (none)"
    end
    local ctx_pad = string.rep(
        " ", math.max(0, box_w - 2 - visual_len(ctx_info))
    )
    table.insert(out, string.format("\27[%d;%dH%s│%s%s%s│%s",
        start_y + 4, start_x, bcol, C.dim .. ctx_info, ctx_pad, bcol, C.reset))

    -- Row 5: Blank padding
    local blank_pad = string.rep(" ", box_w - 2)
    table.insert(out, string.format("\27[%d;%dH%s│%s%s│%s",
        start_y + 5, start_x, bcol, blank_pad, bcol, C.reset))

    -- Bottom border: Action shortcuts
    local bot_hint = " [Enter] Execute  [Esc] Cancel "
    local bot_fill = string.rep(
        "─", math.max(0, box_w - 2 - visual_len(bot_hint))
    )
    table.insert(out, string.format("\27[%d;%dH%s╰%s%s%s%s╯%s",
        start_y + box_h - 1, start_x, bcol, C.dim, bot_hint, bcol, bot_fill,
        C.reset))

    table.insert(out, "\27[?2026l")
    return table.concat(out)
end

local function show_command_modal(current_file, tagged_files, current_dir)
    local text = ""
    local term_w, term_h = get_terminal_size()

    local function render()
        local frame = render_command_modal_frame(
            text, current_file, tagged_files, current_dir, term_w, term_h
        )
        io.write(frame)
        io.flush()
    end

    render()
    while true do
        local k = read_key()
        if k then
            if k == "SPACE" then k = " " end
            if k == "ESC" or k == "\3" then
                return nil
            elseif k == "ENTER" then
                local trimmed = text:match("^%s*(.-)%s*$")
                if trimmed and #trimmed > 0 then
                    return trimmed
                else
                    return nil
                end
            elseif k == "BACKSPACE" then
                if #text > 0 then
                    text = text:sub(1, -2)
                    render()
                end
            elseif k == "\21" then
                if #text > 0 then
                    text = ""
                    render()
                end
            elseif k == "\23" then
                if #text > 0 then
                    text = text:gsub("%s*[^%s]+%s*$", "")
                    render()
                end
            elseif #k == 1 and k:byte(1) >= 32 and k:byte(1) <= 126 then
                text = text .. k
                render()
            end
        end
    end
end

local function show_help_modal()
    local term_w, term_h = get_terminal_size()
    local box_w = math.max(50, math.min(term_w - 6, 74))
    local cheatsheet = {
        { section = "NAVIGATION" },
        { key = "h, l, Enter", desc = "Enter / Leave directory or open file" },
        { key = "j, k, ↑, ↓",  desc = "Move cursor down / up" },
        { key = "Ctrl+O, [",   desc = "Jump backward in directory history" },
        { key = "Ctrl+I, ]",   desc = "Jump forward in directory history" },
        { key = "gg, G",       desc = "Jump to top / bottom of list" },
        { key = "H, gh",       desc = "Return to startup directory" },
        { key = "~",           desc = "Jump to user home directory" },
        { section = "SELECTION & CLIPBOARD" },
        { key = "Space, v",    desc = "Tag / Untag item (multi-selection)" },
        { key = "V",           desc = "Invert all item tags" },
        { key = "y, d, x",     desc = "Copy / Cut tagged or current items" },
        { key = "p",           desc = "Paste clipboard items here" },
        { key = "a",           desc = "Create new file (append / for dir)" },
        { key = "R",           desc = "Rename item" },
        { key = "D",           desc = "Delete tagged or current item" },
        { section = "PREVIEW & TOOLS" },
        { key = "z",           desc = "Toggle full-width preview zoom" },
        { key = "/ (in zoom)", desc = "Search text in zoomed preview" },
        { key = "n, N",        desc = "Next / Prev search match in zoom" },
        { key = "U",           desc = "Toggle visual disk usage mode (bars)" },
        { key = "J, K",        desc = "Scroll preview pane down / up" },
        { key = "m<key>, '<key>", desc = "Set / Jump to directory bookmark" },
        {
            key = "S",
            desc = "Spawn interactive shell in current dir"
        },
        { key = ":, !",        desc = "Execute shell command (%f, %s, %d)" },
        { key = "f, Ctrl+P",   desc = "Recursive fuzzy file search" },
        { key = "/",           desc = "Filter entries in current directory" },
        { key = "s",           desc = "Sort menu (Name, Size, Time, Ext)" },
        { key = "t, T",        desc = "Cycle themes forward / backward" },
        { key = ".",           desc = "Toggle hidden dotfiles" },
        { key = "?",           desc = "Show this cheatsheet overlay" },
        { key = "q, Esc",      desc = "Quit Lumina or close modal" },
    }

    local box_h = math.min(term_h - 4, #cheatsheet + 4)
    local start_x = math.floor((term_w - box_w) / 2)
    local start_y = math.floor((term_h - box_h) / 2)
    local bcol = C.border_focus

    local out = { "\27[?2026h" }
    local title_str = " LUMINA CHEATSHEET "
    local top_fill = string.rep(
        "─", math.max(0, box_w - 2 - visual_len(title_str))
    )
    table.insert(out, string.format("\27[%d;%dH%s╭%s%s%s%s╮%s",
        start_y, start_x, bcol, C.bold .. C.header_path, title_str, bcol,
        top_fill, C.reset))

    local content_lines = box_h - 2
    for r = 1, content_lines do
        local item = cheatsheet[r]
        local row_y = start_y + r
        if item then
            if item.section then
                local s_str = " " .. C.bold
                    .. (C.status_accent or "\27[1;38;2;251;191;36m")
                    .. item.section .. C.reset .. " "
                local pad = string.rep(
                    "─", math.max(0, box_w - 2 - visual_len(item.section) - 2)
                )
                local full = s_str .. C.dim .. pad .. C.reset
                table.insert(
                    out,
                    string.format(
                        "\27[%d;%dH%s│%s%s│%s", row_y, start_x, bcol, full,
                        bcol, C.reset
                    )
                )
            else
                local k_str = "   " .. C.bold
                    .. string.format("%-14s", item.key) .. C.reset
                local d_str = " " .. item.desc
                local total_vlen = visual_len(
                    string.format("   %-14s %s", item.key, item.desc)
                )
                local pad = string.rep(" ", math.max(0, box_w - 2 - total_vlen))
                table.insert(out, string.format("\27[%d;%dH%s│%s%s%s%s│%s",
                    row_y, start_x, bcol, k_str, d_str, pad, bcol, C.reset))
            end
        else
            local blank_pad = string.rep(" ", box_w - 2)
            table.insert(
                out,
                string.format(
                    "\27[%d;%dH%s│%s%s│%s", row_y, start_x, bcol, blank_pad,
                    bcol, C.reset
                )
            )
        end
    end

    local hint = " Press any key or Esc to close "
    local bot_fill = string.rep("─", math.max(0, box_w - 2 - visual_len(hint)))
    table.insert(out, string.format("\27[%d;%dH%s╰%s%s%s%s╯%s",
        start_y + box_h - 1, start_x, bcol, C.dim, hint, bcol, bot_fill,
        C.reset))

    table.insert(out, "\27[?2026l")
    io.write(table.concat(out))
    io.flush()

    while true do
        local k = read_key()
        if k then
            break
        end
    end
end

local PREVIEW_CACHE_LIMIT = 64
local preview_cache = {}
local preview_cache_order = {}

local function clear_preview_cache()
    preview_cache = {}
    preview_cache_order = {}
end

local function preview_cache_get(key)
    return preview_cache[key]
end

local function preview_cache_put(key, lines)
    if preview_cache[key] then return end
    preview_cache[key] = lines
    table.insert(preview_cache_order, key)
    if #preview_cache_order > PREVIEW_CACHE_LIMIT then
        local evicted = table.remove(preview_cache_order, 1)
        preview_cache[evicted] = nil
    end
end

local DEFAULT_PREVIEW_LINES = 2000
local DEFAULT_ZOOM_PREVIEW_LINES = 10000
local env_preview_limit = tonumber(os.getenv("LUMINA_MAX_PREVIEW_LINES"))
if env_preview_limit and env_preview_limit > 0 then
    DEFAULT_PREVIEW_LINES = env_preview_limit
    DEFAULT_ZOOM_PREVIEW_LINES = math.max(env_preview_limit * 2, 10000)
end

local function get_preview_cache_key(
    entry, max_lines, max_cols, show_hidden, is_zoomed
)
    local target_limit = is_zoomed and DEFAULT_ZOOM_PREVIEW_LINES
        or DEFAULT_PREVIEW_LINES
    local buffer_lines = math.max(max_lines * 10, target_limit)
    return table.concat({
        entry.path,
        entry.ext,
        tostring(entry.size),
        tostring(buffer_lines),
        tostring(max_cols),
        show_hidden and "hidden" or "visible",
        is_zoomed and "zoomed" or "normal",
    }, "\31")
end

local function should_render_preview_instantly(
    entry, max_lines, max_cols, show_hidden, is_zoomed
)
    if not entry then return true end
    local key = get_preview_cache_key(
        entry, max_lines, max_cols, show_hidden, is_zoomed
    )
    if preview_cache_get(key) ~= nil then return true end
    if entry.is_dir then return true end
    if is_text_file(entry) and entry.size and entry.size < 65536 then
        return true
    end
    if is_archive_file(entry) and entry.size and entry.size < 1048576 then
        return true
    end
    return false
end

local function generate_preview(
    entry, max_lines, max_cols, show_hidden, is_zoomed
)
    local key = get_preview_cache_key(
        entry, max_lines, max_cols, show_hidden, is_zoomed
    )
    local cached = preview_cache_get(key)
    if cached then return cached end

    local target_limit = is_zoomed and DEFAULT_ZOOM_PREVIEW_LINES
        or DEFAULT_PREVIEW_LINES
    local buffer_lines = math.max(max_lines * 10, target_limit)

    local lines
    if entry.is_dir then
        lines = generate_dir_preview(entry.path, buffer_lines, show_hidden)
    elseif IMAGE_EXTS[entry.ext] then
        lines = generate_image_preview(entry.path, max_cols, max_lines)
    elseif is_archive_file(entry) then
        lines = generate_archive_preview(
            entry.path, entry.ext, buffer_lines, max_cols
        )
    elseif CODE_EXTS[entry.ext] or entry.ext == "txt" then
        lines = generate_text_preview(
            entry.path, entry.ext, buffer_lines, max_cols
        )
    elseif entry.size > 0 and entry.size < 1024 * 1024 * 5 then
        local test_f = io.open(entry.path, "rb")
        local first_bytes = test_f and test_f:read(512) or ""
        if test_f then test_f:close() end

        local is_binary = false
        for i = 1, #first_bytes do
            local byte_val = first_bytes:byte(i)
            if byte_val < 9 or (byte_val > 13 and byte_val < 32) then
                is_binary = true
                break
            end
        end
        if is_binary then
            lines = generate_hex_preview(entry.path, buffer_lines)
        else
            lines = generate_text_preview(
                entry.path, entry.ext, buffer_lines, max_cols
            )
        end
    else
        lines = {
            C.dim .. "Large / Binary File (" .. entry.size_str .. ")" .. C.reset
        }
    end

    preview_cache_put(key, lines)
    return lines
end

-- =============================================================================
-- 5. Screen Layout & Rendering Engine (Miller Columns)
-- =============================================================================
local function draw_pane(out, x, y, w, h, title, is_focused)
    title = title and remove_control_codes(title)
    local bcol = is_focused and C.border_focus or C.border_col
    local title_str = title
        and string.format(
            " %s%s%s ",
            C.bold .. (C.header_path or "\27[38;2;241;245;249m"),
            title, bcol
        )
        or ""
    local t_len = title and (visual_len(title) + 2) or 0
    local top_fill = string.rep("─", math.max(0, w - 2 - t_len))

    table.insert(
        out,
        string.format(
            "\27[%d;%dH%s╭%s%s╮%s", y, x, bcol, title_str, top_fill, C.reset
        )
    )
    for i = 1, h - 2 do
        table.insert(
            out,
            string.format(
                "\27[%d;%dH%s│\27[%d;%dH│%s",
                y + i, x, bcol, y + i, x + w - 1, C.reset
            )
        )
    end
    local bot_fill = string.rep("─", math.max(0, w - 2))
    table.insert(
        out,
        string.format(
            "\27[%d;%dH%s╰%s╯%s", y + h - 1, x, bcol, bot_fill, C.reset
        )
    )
end

local function draw_row(x, y, w, content)
    local sanitized = tostring(content):gsub("[\r\n]", "")
    local clr = truncate(sanitized, w - 2)
    local vlen = visual_len(clr)
    local pad = string.rep(" ", math.max(0, w - 2 - vlen))
    return string.format("\27[%d;%dH%s%s%s", y, x + 1, clr, pad, C.reset)
end

--- Return how many of `entries` to skip so that the one with `path` is among
--- the `visible_rows` shown, near the middle of a long list.
local function get_offset_showing_path(entries, path, visible_rows)
    for index, entry in ipairs(entries) do
        if entry.path == path then
            local offset = index - math.ceil(visible_rows / 2)
            local max_offset = math.max(0, #entries - visible_rows)
            return math.max(0, math.min(offset, max_offset))
        end
    end
    return 0
end

local function calculate_miller_geometry(term_w, is_zoomed)
    if is_zoomed then
        return 0, 0, term_w, 1, 1, 1
    else
        local col1_w = math.max(16, math.floor(term_w * 0.22))
        local col2_w = math.max(22, math.floor(term_w * 0.32))
        local col3_w = math.max(24, term_w - col1_w - col2_w)
        local col1_x = 1
        local col2_x = col1_x + col1_w
        local col3_x = col2_x + col2_w
        return col1_w, col2_w, col3_w, col1_x, col2_x, col3_x
    end
end

local function create_history_tracker(initial_dir, max_size)
    max_size = max_size or 64
    local stack = { initial_dir or "." }
    local idx = 1
    return {
        get_stack = function() return stack end,
        get_index = function() return idx end,
        current = function() return stack[idx] end,
        can_go_back = function() return idx > 1 end,
        can_go_forward = function() return idx < #stack end,
        push = function(dir)
            if not dir or #dir == 0 then return end
            dir = resolve_canonical_path(dir)
            if #stack > 0 and stack[idx] == dir then return end
            if idx < #stack then
                for i = #stack, idx + 1, -1 do
                    table.remove(stack, i)
                end
            end
            table.insert(stack, dir)
            if #stack > max_size then
                table.remove(stack, 1)
            end
            idx = #stack
        end,
        back = function()
            if idx > 1 then
                idx = idx - 1
                return stack[idx]
            end
            return nil
        end,
        forward = function()
            if idx < #stack then
                idx = idx + 1
                return stack[idx]
            end
            return nil
        end,
    }
end

-- =============================================================================
-- 6. Main Interactive Application Loop
-- =============================================================================
local USAGE = [[
Usage: lumina [options] [directory or file]

  --theme NAME             start with this color theme
  --max-preview-lines N    read at most N lines of a file for its preview
  -h, --help               show this text]]

local VALUE_OPTIONS = {
    ["--theme"] = "theme",
    ["--max-preview-lines"] = "preview_lines",
}

--- Check the values in `options` and convert the numbers.
--- Returns `options`, or nil and an error.
local function check_options(options)
    if options.theme and not THEMES[options.theme] then
        return nil, string.format(
            "unknown theme: %s (known: %s)",
            options.theme, table.concat(THEME_ORDER, ", ")
        )
    end
    if options.preview_lines then
        local line_count = tonumber(options.preview_lines)
        if not line_count or line_count < 1 then
            return nil, "--max-preview-lines: not a positive number: "
                .. options.preview_lines
        end
        options.preview_lines = math.floor(line_count)
    end
    if not options.help and not path_exists(options.path) then
        return nil, "path not found: " .. options.path
    end
    return options
end

--- Read the command line.
--- Returns a table with `path` and the given options, or nil and an error.
local function parse_arguments(args)
    local options = { path = "." }
    local position = 1
    while position <= #args do
        local argument = args[position]
        local name, value = argument:match("^(%-%-[^=]+)=(.*)$")
        name = name or argument
        if argument == "-h" or argument == "--help" then
            options.help = true
        elseif VALUE_OPTIONS[name] then
            if not value then
                position = position + 1
                value = args[position]
            end
            if not value then
                return nil, name .. " needs a value"
            end
            options[VALUE_OPTIONS[name]] = value
        elseif argument:sub(1, 1) == "-" then
            return nil, "unknown option: " .. argument
        else
            options.path = argument
        end
        position = position + 1
    end
    return check_options(options)
end

--- Run the program until the user quits.
--- Returns true, or false and an error when `args` are wrong.
local function main(args)
    local options, options_err = parse_arguments(args or arg or {})
    if not options then
        return false, options_err
    end
    if options.help then
        print(USAGE)
        return true
    end
    DEFAULT_PREVIEW_LINES = options.preview_lines or DEFAULT_PREVIEW_LINES
    set_theme(options.theme)
    local requested_path = options.path

    local current_dir = resolve_canonical_path(requested_path)
    local initial_selection_name

    local is_directory = false
    if is_windows then
        local fd = ffi.new("WIN32_FIND_DATAA")
        local hFind = kernel32.FindFirstFileA(requested_path, fd)
        if hFind ~= ffi.cast("void*", -1) and hFind ~= nil then
            is_directory = (bit.band(fd.dwFileAttributes, 0x10) ~= 0)
            kernel32.FindClose(hFind)
        end
    else
        local d = ffi.C.opendir(requested_path)
        if d ~= nil then
            is_directory = true
            ffi.C.closedir(d)
        end
    end

    if not is_directory then
        local requested_file = io.open(requested_path, "rb")
        if requested_file then
            requested_file:close()
            initial_selection_name = requested_path:match("([^/\\]+)$")
            current_dir = get_parent_dir(requested_path)
        end
    end
    local show_hidden = false
    local filter_query = ""
    local sort_mode = "name_asc"
    local sort_labels = {
        name_asc   = "Name ↑",
        name_desc  = "Name ↓",
        size       = "Size ↓",
        size_desc  = "Size ↓",
        size_asc   = "Size ↑",
        mtime      = "Time ↓",
        mtime_desc = "Time ↓",
        mtime_asc  = "Time ↑",
        ext        = "Ext ↑",
        ext_asc    = "Ext ↑",
        ext_desc   = "Ext ↓",
    }
    local start_dir = current_dir
    local dir_history = create_history_tracker(current_dir, 64)
    local selected_paths = {}
    local preview_scroll_offset = 0
    local bookmarks = {}
    local mark_mode = false
    local jump_mode = false
    local status_message = nil
    local function set_status_message(msg)
        status_message = msg
    end
    local function count_selected()
        local c = 0
        for _ in pairs(selected_paths) do c = c + 1 end
        return c
    end

    local sel_index = 1
    local current_entries = sort_entries(
        read_dir_entries(current_dir, show_hidden), sort_mode
    )
    if initial_selection_name then
        for idx, entry in ipairs(current_entries) do
            if entry.name == initial_selection_name then
                sel_index = idx
                break
            end
        end
    end
    local parent_dir = get_parent_dir(current_dir)
    local parent_entries = read_dir_entries(parent_dir, show_hidden)

    local clipboard = { mode = nil, items = {} }
    local function count_clipboard()
        return clipboard.items and #clipboard.items or 0
    end

    local function get_targets_for_op()
        local targets = {}
        if count_selected() > 0 then
            for _, item in pairs(selected_paths) do
                table.insert(targets, item)
            end
        else
            local cur = current_entries[sel_index]
            if cur then
                table.insert(targets, cur)
            end
        end
        return targets
    end


    enable_raw_mode()

    local needs_redraw = true
    local is_searching = false
    local search_query = ""
    local is_sorting = false
    local g_prefix = false
    local preview_pending = true
    local is_preview_zoomed = false
    local is_disk_usage_mode = false
    local dir_size_cache = {}
    local total_disk_usage = 0
    local preview_search_mode = false
    local preview_search_query = ""
    local preview_matches = {}
    local preview_match_cursor = 1
    local current_preview_lines = {}
    local last_w, last_h = get_terminal_size()

    -- Initial screen clear
    io.write("\27[H\27[2J")
    io.flush()

    --- Show in the footer which directory is being measured. This can take
    --- long for a large tree.
    local function draw_measuring_progress(name, position, count)
        local _, term_h = get_terminal_size()
        io.write(string.format(
            "\27[%d;1H\27[2K  Measuring %s (%d/%d)...",
            term_h - 1, remove_control_codes(name), position, count
        ))
        io.flush()
    end

    local function populate_disk_usage(entries)
        local total = 0
        for position, e in ipairs(entries) do
            if e.is_dir then
                if not dir_size_cache[e.path] then
                    draw_measuring_progress(e.name, position, #entries)
                    dir_size_cache[e.path] = calculate_dir_size(e.path)
                end
                e.disk_size = dir_size_cache[e.path]
            else
                e.disk_size = e.size or 0
            end
            total = total + (e.disk_size or 0)
        end
        total_disk_usage = total
        table.sort(entries, function(a, b)
            if (a.disk_size or 0) ~= (b.disk_size or 0) then
                return (a.disk_size or 0) > (b.disk_size or 0)
            end
            return a.name:lower() < b.name:lower()
        end)
        return total
    end

    local function reload_current()
        current_entries = read_dir_entries(current_dir, show_hidden)
        -- Filter if query exists using fuzzy scoring
        if #filter_query > 0 then
            local scored = {}
            for _, e in ipairs(current_entries) do
                local matched, score = fuzzy_score(filter_query, e.name)
                if matched then
                    table.insert(scored, { entry = e, score = score })
                end
            end
            table.sort(scored, function(a, b)
                if a.score ~= b.score then
                    return a.score > b.score
                end
                return a.entry.name:lower() < b.entry.name:lower()
            end)
            local filtered = {}
            for _, item in ipairs(scored) do
                table.insert(filtered, item.entry)
            end
            current_entries = filtered
        else
            current_entries = sort_entries(current_entries, sort_mode)
        end
        if is_disk_usage_mode then
            populate_disk_usage(current_entries)
        end
        parent_dir = get_parent_dir(current_dir)
        parent_entries = is_root_dir(current_dir) and {}
            or read_dir_entries(parent_dir, show_hidden)
        sel_index = math.max(
            1, math.min(sel_index, math.max(1, #current_entries))
        )
        needs_redraw = true
    end

    --- Reload after files may have changed: forget previews and sizes too.
    local function reload_changed_files()
        clear_preview_cache()
        dir_size_cache = {}
        preview_pending = true
        reload_current()
    end

    local render_full_screen, render_selection_differential
    local prev_page_offset = 1

    render_full_screen = function()
        local raw_cols, raw_rows = get_terminal_size()
        local term_w, term_h = math.max(40, raw_cols - 1), raw_rows
        local out = { "\27[?2026h\27[H" }

        -- 1. Top Header Bar
        local left_info
        if is_preview_zoomed then
            local sel_entry = current_entries[sel_index]
            local zoom_name = sel_entry and sel_entry.name or "Preview"
            left_info = string.format(
                "  %s⚡ LUMINA%s %s│%s %s🔍 [ZOOM]%s %s%s%s %s(%d/%d items)%s",
                C.bold .. (C.header_accent or C.border_focus), C.reset, C.dim,
                C.reset,
                "\27[1;93m", C.reset,
                C.bold .. (C.header_path or "\27[38;2;241;245;249m"), zoom_name,
                C.reset,
                C.dim, sel_index, #current_entries, C.reset)
        elseif is_disk_usage_mode then
            left_info = string.format(
                "  %s⚡ LUMINA%s %s│%s %s📊 [DISK USAGE: %s]%s %s%s%s %s(%d items)%s",
                C.bold .. (C.header_accent or C.border_focus), C.reset, C.dim,
                C.reset,
                "\27[1;36m", format_bytes(total_disk_usage), C.reset,
                C.bold .. (C.header_path or "\27[38;2;241;245;249m"),
                current_dir, C.reset,
                C.dim, #current_entries, C.reset)
        else
            left_info = string.format(
                "  %s⚡ LUMINA%s %s│%s %s%s%s %s(%d items)%s",
                C.bold .. (C.header_accent or C.border_focus), C.reset, C.dim,
                C.reset,
                C.bold .. (C.header_path or "\27[38;2;241;245;249m"),
                current_dir, C.reset,
                C.dim, #current_entries, C.reset)
        end
        left_info = remove_control_codes(left_info)
        local badge_text = string.format("🎨 %s ", C.name or "Theme")
        local left_len = visual_len(left_info)
        local badge_len = visual_len(badge_text)

        local header_str
        if term_w > left_len + badge_len + 4 then
            local gap = term_w - left_len - badge_len
            local theme_badge = string.format(
                "%s%s%s", C.syn_header or C.border_focus, badge_text, C.reset
            )
            header_str = left_info .. string.rep(" ", gap) .. theme_badge
                .. "\27[K"
        else
            header_str = truncate(left_info, term_w) .. "\27[K"
        end
        table.insert(out, header_str .. "\n")

        -- 2. Miller Columns Geometry
        local usable_h = math.max(10, term_h - 3)
        local visible_rows = usable_h - 2
        local start_y = 2
        local col1_w, col2_w, col3_w, col1_x, col2_x,
            col3_x = calculate_miller_geometry(
            term_w, is_preview_zoomed
        )

        if not is_preview_zoomed then
            -- Column 1: Parent Directory
            local parent_title = is_root_dir(current_dir) and ""
                or get_dir_display_name(parent_dir)
            draw_pane(
                out, col1_x, start_y, col1_w, usable_h, parent_title, false
            )
            local parent_offset = get_offset_showing_path(
                parent_entries, current_dir, visible_rows
            )
            for i = 1, visible_rows do
                local pe = parent_entries[parent_offset + i]
                if pe then
                    local is_cur_folder = (pe.path == current_dir)
                    local icon, col = get_file_type_info(pe)
                    local line_content = string.format(" %s %s", icon, pe.name)
                    if is_cur_folder then
                        table.insert(
                            out,
                            draw_row(
                                col1_x, start_y + i, col1_w,
                                C.parent_bg .. line_content .. C.reset
                            )
                        )
                    else
                        table.insert(
                            out,
                            draw_row(
                                col1_x, start_y + i, col1_w,
                                col .. line_content .. C.reset
                            )
                        )
                    end
                else
                    table.insert(out, draw_row(col1_x, start_y + i, col1_w, ""))
                end
            end

            -- Column 2: Current Directory (Active Cursor)
            local cur_title
            if is_disk_usage_mode then
                cur_title = string.format(
                    "%s [📊 USAGE: %s]",
                    get_dir_display_name(current_dir),
                    format_bytes(total_disk_usage)
                )
            else
                cur_title = string.format(
                    "%s [%s]",
                    get_dir_display_name(current_dir),
                    sort_labels[sort_mode] or sort_mode
                )
            end
            draw_pane(out, col2_x, start_y, col2_w, usable_h, cur_title, true)

            -- Scroll offset for current directory
            local page_offset = 1
            if sel_index > visible_rows then
                page_offset = sel_index - visible_rows + 1
            end
            prev_page_offset = page_offset

            for i = 1, visible_rows do
                local idx = page_offset + i - 1
                local e = current_entries[idx]
                if e then
                    local is_sel = (idx == sel_index)
                    local is_tagged = selected_paths[e.path]
                    local icon, col = get_file_type_info(e)
                    local tag_badge = is_tagged and "\27[1;32m[✓]\27[0m " or ""
                    local line_content
                    if is_disk_usage_mode then
                        local max_sz = math.max(
                            1,
                            current_entries[1]
                                and (
                                    current_entries[1].disk_size
                                        or current_entries[1].size
                                        or 0
                                )
                                or 1
                        )
                        local item_sz = e.disk_size or e.size or 0
                        local pct = math.min(
                            100, math.floor((item_sz / max_sz) * 100)
                        )
                        local bar_w = math.max(
                            6, math.min(10, math.floor((col2_w - 20) * 0.4))
                        )
                        local bar = make_usage_bar(pct, bar_w)
                        local sz_str = format_bytes(item_sz)
                        local name_w = math.max(
                            6, col2_w - visual_len(bar) - #sz_str - 8
                        )
                        local trunc_name = truncate(e.name, name_w)
                        line_content = string.format(
                            " %s%s %s %6s %s", tag_badge, icon, bar, sz_str,
                            trunc_name
                        )
                    else
                        line_content = string.format(
                            " %s%s %-18s %s", tag_badge, icon, e.name,
                            e.size_str
                        )
                    end
                    if is_sel then
                        table.insert(
                            out,
                            draw_row(
                                col2_x, start_y + i, col2_w,
                                C.cursor_bg .. "▶" .. line_content .. C.reset
                            )
                        )
                    else
                        table.insert(
                            out,
                            draw_row(
                                col2_x, start_y + i, col2_w,
                                col .. " " .. line_content .. C.reset
                            )
                        )
                    end
                else
                    table.insert(out, draw_row(col2_x, start_y + i, col2_w, ""))
                end
            end
        end

        -- Column 3: Live Preview Pane
        local sel_entry = current_entries[sel_index]
        local preview_lines
        local can_instant = sel_entry
            and should_render_preview_instantly(
                sel_entry, visible_rows, col3_w - 4, show_hidden,
                is_preview_zoomed
            )
        if preview_pending and not can_instant then
            preview_lines = {
                C.dim .. "Loading preview..." .. C.reset,
                C.dim .. "Pause briefly to render the selected item."
                    .. C.reset,
            }
        elseif sel_entry then
            preview_pending = false
            preview_lines = generate_preview(
                sel_entry, visible_rows, col3_w - 4, show_hidden,
                is_preview_zoomed
            )
        else
            preview_pending = false
            preview_lines = { C.dim .. "(Empty Directory)" .. C.reset }
        end
        current_preview_lines = preview_lines

        if #preview_search_query > 0 then
            preview_matches = update_preview_matches(
                preview_lines, preview_search_query
            )
        else
            preview_matches = {}
        end

        local max_scroll = math.max(0, #preview_lines - visible_rows)
        preview_scroll_offset = math.max(
            0, math.min(preview_scroll_offset, max_scroll)
        )

        local preview_title = sel_entry and sel_entry.name or "Preview"
        if is_preview_zoomed then
            local icon = sel_entry and get_file_type_info(sel_entry) or ""
            local scroll_info = ""
            if #preview_lines > visible_rows then
                local pct = math.floor(
                    (preview_scroll_offset / math.max(1, max_scroll)) * 100
                )
                scroll_info = string.format(
                    " (Line %d/%d · %d%%)", preview_scroll_offset + 1,
                    #preview_lines, pct
                )
            else
                scroll_info = string.format(" (%d lines)", #preview_lines)
            end
            if #preview_search_query > 0 then
                local match_badge = string.format(
                    " [%d/%d matches: '%s']",
                    #preview_matches > 0 and preview_match_cursor or 0,
                    #preview_matches, preview_search_query
                )
                preview_title = string.format(
                    "🔍 ZOOM%s: %s %s%s", match_badge, icon,
                    sel_entry and sel_entry.name or "Preview",
                    scroll_info
                )
            else
                preview_title = string.format(
                    "🔍 ZOOM: %s %s%s", icon,
                    sel_entry and sel_entry.name or "Preview",
                    scroll_info
                )
            end
        elseif #preview_lines > visible_rows then
            local pct = math.floor(
                (preview_scroll_offset / math.max(1, max_scroll)) * 100
            )
            preview_title = string.format("%s (%d%%)", preview_title, pct)
        end
        draw_pane(
            out, col3_x, start_y, col3_w, usable_h, preview_title,
            is_preview_zoomed
        )

        for i = 1, visible_rows do
            local actual_line_idx = preview_scroll_offset + i
            local pline = preview_lines[actual_line_idx] or ""
            if is_preview_zoomed
                and #preview_search_query > 0
                and #pline > 0 then
                local is_curr_match = (
                    preview_matches[preview_match_cursor] == actual_line_idx
                )
                pline = highlight_search(
                    pline, preview_search_query, is_curr_match
                )
            end
            table.insert(out, draw_row(col3_x, start_y + i, col3_w, pline))
        end

        -- 3. Bottom Status & Keybinding Bar
        local footer_y = term_h - 1
        local status_text = ""
        local help_hint = ""
        local sel_cnt = count_selected()
        local sel_badge = (sel_cnt > 0)
            and string.format("\27[1;32m(%d tagged)\27[0m ", sel_cnt)
            or ""
        local clip_cnt = count_clipboard()
        local clip_badge = (clip_cnt > 0)
            and string.format("\27[1;33m[%s %d]\27[0m ",
            clipboard.mode == "cut" and "CUT" or "YANK", clip_cnt) or ""
        if is_searching then
            status_text = string.format(
                "%s/%s\27[7m \27[0m",
                C.status_accent or "\27[1;38;2;251;191;36m",
                search_query
            )
            help_hint =
                "\27[90m[Enter] Confirm  [Esc] Cancel  [↑/↓] Select\27[0m"
        elseif preview_search_mode then
            status_text = string.format(
                "%s🔍 Search in preview: /%s\27[7m \27[0m",
                "\27[1;33m", preview_search_query
            )
            help_hint =
                "\27[90m[Enter] Jump  [Esc] Cancel  [Backspace] Delete\27[0m"
        elseif is_sorting then
            status_text = string.format(
                "%sSORT BY:%s [n] Name  [s] Size  [m] Time  [e] Ext  [r] Reverse",
                C.bold .. (C.status_accent or "\27[1;38;2;251;191;36m"),
                C.reset)
            help_hint = "\27[90m[Esc] Cancel\27[0m"
        elseif mark_mode then
            status_text = string.format(
                "%sSET BOOKMARK:%s Press any letter (a-z) to mark current folder",
                C.bold .. (C.status_accent or "\27[1;38;2;251;191;36m"),
                C.reset)
            help_hint = "\27[90m[Esc] Cancel\27[0m"
        elseif jump_mode then
            status_text = string.format(
                "%sJUMP TO BOOKMARK:%s Press bookmark letter (a-z)",
                C.bold .. (C.status_accent or "\27[1;38;2;251;191;36m"),
                C.reset)
            help_hint = "\27[90m[Esc] Cancel\27[0m"
        elseif #filter_query > 0 then
            status_text = string.format(
                "%sFilter: /%s\27[0m",
                C.status_accent or "\27[1;38;2;251;191;36m",
                filter_query
            )
            help_hint =
                "[h/l] Nav  [Space/v] Tag  [s] Sort  [j/k] Move  [/] Filter  [f] Find  [Esc] Clear"
        elseif is_preview_zoomed and #preview_search_query > 0 then
            status_text = string.format(
                "🔍 Match %d of %d for '%s'",
                #preview_matches > 0 and preview_match_cursor or 0,
                #preview_matches, preview_search_query
            )
            help_hint =
                "[n] Next  [N] Prev  [/] New Search  [Esc] Clear Search  [z] Unzoom"
        elseif is_preview_zoomed then
            status_text = string.format(
                "%s🔍 ZOOM PREVIEW: %s%s", "\27[1;93m",
                sel_entry and sel_entry.name or "",
                C.reset
            )
            help_hint =
                "[j/k/PgDn/PgUp] Scroll  [/] Search  [n/p] Next/Prev  [z/q/Esc] Unzoom"
        elseif is_disk_usage_mode then
            status_text = string.format(
                "📊 DISK USAGE: %s total (%d items)",
                format_bytes(total_disk_usage),
                #current_entries
            )
            help_hint = "[U] Exit Usage Mode  [h/l] Nav  [Enter] Open  [s] Sort"
        elseif status_message then
            status_text = status_message
            local op_hint = (clip_cnt > 0) and "  [p] Paste" or ""
            help_hint = string.format(
                "[?] Help  [h/l] Nav  [z] Zoom  [U] Usage  [Space] Tag  [y/d] Copy/Cut%s  [a] New  [D] Del  [q] Quit",
                op_hint
            )
        else
            status_text = string.format(
                "%s%s%s%s%s", clip_badge, sel_badge, C.dim,
                sel_entry and sel_entry.path or current_dir,
                C.reset
            )
            local op_hint = (clip_cnt > 0) and "  [p] Paste" or ""
            help_hint = string.format(
                "[?] Help  [h/l] Nav  [z] Zoom  [U] Usage  [Space] Tag  [y/d] Copy/Cut%s  [a] New  [D] Del  [q] Quit",
                op_hint
            )
        end
        local footer_line = string.format(
            "\27[%d;1H\27[2K  %s \27[90m│\27[0m \27[90m%s\27[0m",
            footer_y, remove_control_codes(status_text), help_hint)
        table.insert(out, footer_line)
        table.insert(out, "\27[?2026l")

        io.write(table.concat(out))
        io.flush()
    end

    render_selection_differential = function(old_sel, new_sel)
        local raw_cols, raw_rows = get_terminal_size()
        local term_w, term_h = math.max(40, raw_cols - 1), raw_rows
        local usable_h = math.max(10, term_h - 3)
        local visible_rows = usable_h - 2

        local page_offset = 1
        if sel_index > visible_rows then
            page_offset = sel_index - visible_rows + 1
        end

        if is_disk_usage_mode
            or is_preview_zoomed
            or page_offset ~= prev_page_offset
            or raw_cols ~= last_w
            or raw_rows ~= last_h then
            render_full_screen()
            return
        end

        local col1_w = math.max(16, math.floor(term_w * 0.22))
        local col2_w = math.max(22, math.floor(term_w * 0.32))
        local col3_w = math.max(24, term_w - col1_w - col2_w)
        local col1_x = 1
        local col2_x = col1_x + col1_w
        local col3_x = col2_x + col2_w
        local start_y = 2

        local out = { "\27[?2026h" }

        -- 1. Unhighlight old item in Col 2
        if old_sel
            and old_sel >= page_offset
            and old_sel < page_offset + visible_rows then
            local old_r = old_sel - page_offset + 1
            local old_e = current_entries[old_sel]
            if old_e then
                local is_tagged = selected_paths[old_e.path]
                local icon, col = get_file_type_info(old_e)
                local tag_badge = is_tagged and "\27[1;32m[✓]\27[0m " or ""
                local line_content = string.format(
                    " %s%s %-18s %s", tag_badge, icon, old_e.name,
                    old_e.size_str
                )
                table.insert(
                    out,
                    draw_row(
                        col2_x, start_y + old_r, col2_w,
                        col .. " " .. line_content .. C.reset
                    )
                )
            else
                table.insert(out, draw_row(col2_x, start_y + old_r, col2_w, ""))
            end
        end

        -- 2. Highlight new item in Col 2
        if new_sel
            and new_sel >= page_offset
            and new_sel < page_offset + visible_rows then
            local new_r = new_sel - page_offset + 1
            local new_e = current_entries[new_sel]
            if new_e then
                local is_tagged = selected_paths[new_e.path]
                local icon, col = get_file_type_info(new_e)
                local tag_badge = is_tagged and "\27[1;32m[✓]\27[0m " or ""
                local line_content = string.format(
                    " %s%s %-18s %s", tag_badge, icon, new_e.name,
                    new_e.size_str
                )
                table.insert(
                    out,
                    draw_row(
                        col2_x, start_y + new_r, col2_w,
                        C.cursor_bg .. "▶" .. line_content .. C.reset
                    )
                )
            else
                table.insert(out, draw_row(col2_x, start_y + new_r, col2_w, ""))
            end
        end

        -- 3. Overwrite Col 3 (Preview)
        local sel_entry = current_entries[sel_index]
        local preview_lines
        local can_instant = sel_entry
            and should_render_preview_instantly(
                sel_entry, visible_rows, col3_w - 4, show_hidden, false
            )
        if preview_pending and not can_instant then
            preview_lines = {
                C.dim .. "Loading preview..." .. C.reset,
                C.dim .. "Pause briefly to render the selected item."
                    .. C.reset,
            }
        elseif sel_entry then
            preview_pending = false
            preview_lines = generate_preview(
                sel_entry, visible_rows, col3_w - 4, show_hidden, false
            )
        else
            preview_pending = false
            preview_lines = { C.dim .. "(Empty Directory)" .. C.reset }
        end

        local max_scroll = math.max(0, #preview_lines - visible_rows)
        preview_scroll_offset = math.max(
            0, math.min(preview_scroll_offset, max_scroll)
        )

        local preview_title = sel_entry and sel_entry.name or "Preview"
        if #preview_lines > visible_rows then
            local pct = math.floor(
                (preview_scroll_offset / math.max(1, max_scroll)) * 100
            )
            preview_title = string.format("%s (%d%%)", preview_title, pct)
        end
        draw_pane(out, col3_x, start_y, col3_w, usable_h, preview_title, false)

        for i = 1, visible_rows do
            local pline = preview_lines[preview_scroll_offset + i] or ""
            table.insert(out, draw_row(col3_x, start_y + i, col3_w, pline))
        end

        -- 4. Overwrite Bottom Status Bar
        local footer_y = term_h - 1
        local sel_cnt = count_selected()
        local sel_badge = (sel_cnt > 0)
            and string.format("\27[1;32m(%d tagged)\27[0m ", sel_cnt)
            or ""
        local clip_cnt = count_clipboard()
        local clip_badge = (clip_cnt > 0)
            and string.format("\27[1;33m[%s %d]\27[0m ",
            clipboard.mode == "cut" and "CUT" or "YANK", clip_cnt) or ""
        local status_text
        if status_message then
            status_text = status_message
        else
            status_text = string.format(
                "%s%s%s%s%s", clip_badge, sel_badge, C.dim,
                sel_entry and sel_entry.path or current_dir,
                C.reset
            )
        end
        local op_hint = (clip_cnt > 0) and "  [p] Paste" or ""
        local help_hint = string.format(
            "[?] Help  [h/l] Nav  [Space] Tag  [y/d] Copy/Cut%s  [a] New  [D] Del  [q] Quit",
            op_hint
        )
        local footer_line = string.format(
            "\27[%d;1H\27[2K  %s \27[90m│\27[0m \27[90m%s\27[0m",
            footer_y, remove_control_codes(status_text), help_hint)
        table.insert(out, footer_line)

        table.insert(out, "\27[?2026l")
        io.write(table.concat(out))
        io.flush()
    end

    while true do
        local raw_cols, raw_rows = get_terminal_size()
        local term_w, term_h = math.max(40, raw_cols - 1), raw_rows
        if raw_cols ~= last_w or raw_rows ~= last_h then
            last_w, last_h = raw_cols, raw_rows
            needs_redraw = true
            io.write("\27[H\27[2J")
        end

        if needs_redraw then
            render_full_screen()
            needs_redraw = false
        end

        -- 4. Key Event Handling (Event-driven without busy spinning)
        local k = read_key(150)
        if k then
            local previous_dir = current_dir
            local previous_selection = sel_index
            -- "g" only counts for the key right after it.
            local follows_g = g_prefix
            g_prefix = false
            status_message = nil
            needs_redraw = true
            if is_searching then
                if k == "SPACE" then k = " " end
                if k == "ENTER" then
                    is_searching = false
                elseif k == "ESC" or k == "\3" then
                    is_searching = false
                    search_query = ""
                    filter_query = ""
                    reload_current()
                elseif k == "BACKSPACE" then
                    if #search_query > 0 then
                        search_query = search_query:sub(1, -2)
                        filter_query = search_query
                        sel_index = 1
                        reload_current()
                    else
                        is_searching = false
                        filter_query = ""
                        reload_current()
                    end
                elseif k == "UP" then
                    if sel_index > 1 then
                        sel_index = sel_index - 1
                    end
                elseif k == "DOWN" then
                    if sel_index < #current_entries then
                        sel_index = sel_index + 1
                    end
                elseif #k == 1 and k:byte(1) >= 32 and k:byte(1) <= 126 then
                    search_query = search_query .. k
                    filter_query = search_query
                    sel_index = 1
                    reload_current()
                end
            elseif preview_search_mode then
                if k == "SPACE" then k = " " end
                local _, term_h = get_terminal_size()
                local usable_h = math.max(10, term_h - 3)
                local visible_rows = usable_h - 2
                if k == "ENTER" then
                    preview_search_mode = false
                    if #preview_matches > 0 then
                        preview_match_cursor = 1
                        local target_line = preview_matches[1]
                        preview_scroll_offset = math.max(
                            0,
                            target_line - math.max(
                                2, math.floor(visible_rows / 4)
                            )
                        )
                        set_status_message(
                            string.format(
                                "🔍 Match 1 of %d for '%s' ([n] next, [N] prev)",
                                #preview_matches, preview_search_query
                            )
                        )
                    else
                        set_status_message(
                            string.format(
                                "🔍 No matches for '%s'", preview_search_query
                            )
                        )
                    end
                elseif k == "ESC" or k == "\3" then
                    preview_search_mode = false
                    preview_search_query = ""
                    preview_matches = {}
                    set_status_message("🔍 Preview search cancelled")
                elseif k == "BACKSPACE" then
                    if #preview_search_query > 0 then
                        preview_search_query = preview_search_query:sub(1, -2)
                        preview_matches = update_preview_matches(
                            current_preview_lines, preview_search_query
                        )
                        preview_match_cursor = 1
                        if #preview_matches > 0 then
                            local target_line = preview_matches[1]
                            preview_scroll_offset = math.max(
                                0,
                                target_line - math.max(
                                    2, math.floor(visible_rows / 4)
                                )
                            )
                        end
                    else
                        preview_search_mode = false
                    end
                elseif #k == 1 and k:byte(1) >= 32 and k:byte(1) <= 126 then
                    preview_search_query = preview_search_query .. k
                    preview_matches = update_preview_matches(
                        current_preview_lines, preview_search_query
                    )
                    preview_match_cursor = 1
                    if #preview_matches > 0 then
                        local target_line = preview_matches[1]
                        preview_scroll_offset = math.max(
                            0,
                            target_line - math.max(
                                2, math.floor(visible_rows / 4)
                            )
                        )
                    end
                end
            elseif is_sorting then
                is_sorting = false
                local sk = type(k) == "string" and k:lower() or ""
                if sk == "n" then
                    sort_mode = (sort_mode == "name_asc") and "name_desc"
                        or "name_asc"
                    reload_current()
                    set_status_message(
                        string.format(
                            "Sort: %s", sort_labels[sort_mode] or sort_mode
                        )
                    )
                elseif sk == "s" then
                    sort_mode = (
                        sort_mode == "size_desc" or sort_mode == "size"
                    )
                        and "size_asc"
                        or "size_desc"
                    reload_current()
                    set_status_message(
                        string.format(
                            "Sort: %s", sort_labels[sort_mode] or sort_mode
                        )
                    )
                elseif sk == "m" or sk == "t" then
                    sort_mode = (
                        sort_mode == "mtime_desc" or sort_mode == "mtime"
                    )
                        and "mtime_asc"
                        or "mtime_desc"
                    reload_current()
                    set_status_message(
                        string.format(
                            "Sort: %s", sort_labels[sort_mode] or sort_mode
                        )
                    )
                elseif sk == "e" then
                    sort_mode = (sort_mode == "ext_asc" or sort_mode == "ext")
                        and "ext_desc"
                        or "ext_asc"
                    reload_current()
                    set_status_message(
                        string.format(
                            "Sort: %s", sort_labels[sort_mode] or sort_mode
                        )
                    )
                elseif sk == "r" then
                    if sort_mode == "name_asc" then sort_mode = "name_desc"
                    elseif sort_mode == "name_desc" then sort_mode = "name_asc"
                    elseif sort_mode == "mtime_desc"
                        or sort_mode == "mtime" then
                        sort_mode = "mtime_asc"
                    elseif sort_mode == "mtime_asc" then
                        sort_mode = "mtime_desc"
                    elseif sort_mode == "size_desc" or sort_mode == "size" then
                        sort_mode = "size_asc"
                    elseif sort_mode == "size_asc" then sort_mode = "size_desc"
                    elseif sort_mode == "ext_asc" or sort_mode == "ext" then
                        sort_mode = "ext_desc"
                    elseif sort_mode == "ext_desc" then sort_mode = "ext_asc"
                    else sort_mode = "name_desc"
                    end
                    reload_current()
                    set_status_message(
                        string.format(
                            "Sort: %s (Reversed)",
                            sort_labels[sort_mode] or sort_mode
                        )
                    )
                end
            elseif mark_mode then
                mark_mode = false
                if k and #k == 1 and k:match("^[a-zA-Z0-9]$") then
                    local mark_key = k:lower()
                    bookmarks[mark_key] = current_dir
                    set_status_message(
                        string.format(
                            "\27[1;36m★ Bookmark '%s' set to %s\27[0m",
                            mark_key,
                            get_dir_display_name(current_dir)
                        )
                    )
                end
            elseif jump_mode then
                jump_mode = false
                if k and #k == 1 and k:match("^[a-zA-Z0-9]$") then
                    local mark_key = k:lower()
                    local target = bookmarks[mark_key]
                    if target then
                        current_dir = target
                        filter_query = ""
                        sel_index = 1
                        clear_preview_cache()
                        preview_scroll_offset = 0
                        preview_pending = true
                        dir_history.push(current_dir)
                        reload_current()
                        set_status_message(
                            string.format(
                                "\27[1;36m★ Jumped to bookmark '%s'\27[0m",
                                mark_key
                            )
                        )
                    else
                        set_status_message(
                            string.format(
                                "\27[1;31m✗ Bookmark '%s' is not set\27[0m",
                                mark_key
                            )
                        )
                    end
                end
            elseif k == "m" then
                mark_mode = true
            elseif k == "'" or k == "`" then
                jump_mode = true
            elseif k == "s" and not follows_g then
                is_sorting = true
            elseif k == "SPACE" or k == " " or k == "v" then
                -- Space / v: Toggle tagging for current entry and advance
                -- cursor
                local cur_entry = current_entries[sel_index]
                if cur_entry then
                    if selected_paths[cur_entry.path] then
                        selected_paths[cur_entry.path] = nil
                    else
                        selected_paths[cur_entry.path] = cur_entry
                    end
                    if sel_index < #current_entries then
                        sel_index = sel_index + 1
                    end
                end
            elseif k == "V" then
                -- V: Invert selection in current directory
                for _, e in ipairs(current_entries) do
                    if selected_paths[e.path] then
                        selected_paths[e.path] = nil
                    else
                        selected_paths[e.path] = e
                    end
                end
            elseif k == "z" then
                local sel = current_entries[sel_index]
                if sel then
                    is_preview_zoomed = not is_preview_zoomed
                    if is_preview_zoomed then
                        preview_scroll_offset = 0
                        preview_pending = true
                    else
                        preview_search_mode = false
                        preview_search_query = ""
                        preview_matches = {}
                    end
                    set_status_message(
                        is_preview_zoomed and "🔍 Preview Zoom: ON (100% Width)"
                            or "🔍 Preview Zoom: OFF (Miller Columns)"
                    )
                    needs_redraw = true
                else
                    set_status_message("No item to preview")
                end
            elseif is_preview_zoomed and k == "/" then
                preview_search_mode = true
                preview_search_query = ""
                preview_matches = {}
                preview_match_cursor = 1
                needs_redraw = true
            elseif is_preview_zoomed
                and #preview_search_query > 0
                and (k == "n" or k == "N") then
                if #preview_matches > 0 then
                    local _, term_h = get_terminal_size()
                    local usable_h = math.max(10, term_h - 3)
                    local visible_rows = usable_h - 2
                    if k == "n" then
                        preview_match_cursor = (
                            preview_match_cursor % #preview_matches
                        ) + 1
                    else
                        preview_match_cursor = (
                            preview_match_cursor - 2 + #preview_matches
                        ) % #preview_matches + 1
                    end
                    local target_line = preview_matches[preview_match_cursor]
                    preview_scroll_offset = math.max(
                        0,
                        target_line - math.max(2, math.floor(visible_rows / 4))
                    )
                    set_status_message(
                        string.format(
                            "🔍 Match %d of %d for '%s'",
                            preview_match_cursor, #preview_matches,
                            preview_search_query
                        )
                    )
                    needs_redraw = true
                else
                    set_status_message(
                        string.format(
                            "🔍 No matches for '%s'", preview_search_query
                        )
                    )
                end
            elseif k == "q" or k == "ESC" or k == "\3" then
                if is_preview_zoomed
                    and #preview_search_query > 0
                    and k == "ESC" then
                    preview_search_query = ""
                    preview_matches = {}
                    set_status_message("🔍 Search cleared")
                    needs_redraw = true
                elseif is_preview_zoomed and k ~= "\3" then
                    is_preview_zoomed = false
                    preview_search_query = ""
                    preview_matches = {}
                    needs_redraw = true
                elseif #filter_query > 0 then
                    filter_query = ""
                    reload_current()
                elseif count_selected() > 0 and k == "ESC" then
                    selected_paths = {}
                else
                    break
                end
            elseif is_preview_zoomed
                and (k == "n" or k == "]" or k == "TAB") then
                if sel_index < #current_entries then
                    sel_index = sel_index + 1
                    preview_scroll_offset = 0
                    preview_pending = true
                    needs_redraw = true
                end
            elseif is_preview_zoomed
                and (k == "p" or k == "[" or k == "SHIFT_TAB") then
                if sel_index > 1 then
                    sel_index = sel_index - 1
                    preview_scroll_offset = 0
                    preview_pending = true
                    needs_redraw = true
                end
            elseif k == "DOWN" or k == "j" then
                if is_preview_zoomed then
                    preview_scroll_offset = preview_scroll_offset + 1
                    needs_redraw = true
                elseif sel_index < #current_entries then
                    sel_index = sel_index + 1
                end
            elseif k == "UP" or k == "k" then
                if is_preview_zoomed then
                    preview_scroll_offset = math.max(
                        0, preview_scroll_offset - 1
                    )
                    needs_redraw = true
                elseif sel_index > 1 then
                    sel_index = sel_index - 1
                end
            elseif k == "J" then
                -- J: Scroll preview pane down
                preview_scroll_offset = preview_scroll_offset + 3
                needs_redraw = true
            elseif k == "K" then
                -- K: Scroll preview pane up
                preview_scroll_offset = math.max(0, preview_scroll_offset - 3)
                needs_redraw = true
            elseif k == "PAGE_DOWN" then
                local _, term_h = get_terminal_size()
                if is_preview_zoomed then
                    preview_scroll_offset = preview_scroll_offset + math.max(
                        4, term_h - 6
                    )
                    needs_redraw = true
                else
                    sel_index = math.min(
                        #current_entries, sel_index + math.max(4, term_h - 6)
                    )
                end
            elseif k == "PAGE_UP" then
                local _, term_h = get_terminal_size()
                if is_preview_zoomed then
                    preview_scroll_offset = math.max(
                        0, preview_scroll_offset - math.max(4, term_h - 6)
                    )
                    needs_redraw = true
                else
                    sel_index = math.max(1, sel_index - math.max(4, term_h - 6))
                end
            elseif k == "\4" or k == "CTRL_D" then
                local _, term_h = get_terminal_size()
                if is_preview_zoomed then
                    preview_scroll_offset = preview_scroll_offset + math.max(
                        4, math.floor((term_h - 6) / 2)
                    )
                    needs_redraw = true
                else
                    sel_index = math.min(
                        #current_entries,
                        sel_index + math.max(4, math.floor((term_h - 6) / 2))
                    )
                end
            elseif k == "\21" or k == "CTRL_U" then
                local _, term_h = get_terminal_size()
                if is_preview_zoomed then
                    preview_scroll_offset = math.max(
                        0,
                        preview_scroll_offset - math.max(
                            4, math.floor((term_h - 6) / 2)
                        )
                    )
                    needs_redraw = true
                else
                    sel_index = math.max(
                        1, sel_index - math.max(4, math.floor((term_h - 6) / 2))
                    )
                end
            elseif k == "\6" or k == "CTRL_F" then
                local _, term_h = get_terminal_size()
                if is_preview_zoomed then
                    preview_scroll_offset = preview_scroll_offset + math.max(
                        4, term_h - 6
                    )
                    needs_redraw = true
                else
                    sel_index = math.min(
                        #current_entries, sel_index + math.max(4, term_h - 6)
                    )
                end
            elseif k == "\2" or k == "CTRL_B" then
                local _, term_h = get_terminal_size()
                if is_preview_zoomed then
                    preview_scroll_offset = math.max(
                        0, preview_scroll_offset - math.max(4, term_h - 6)
                    )
                    needs_redraw = true
                else
                    sel_index = math.max(1, sel_index - math.max(4, term_h - 6))
                end
            elseif k == "HOME" then
                if is_preview_zoomed then
                    preview_scroll_offset = 0
                    needs_redraw = true
                else
                    sel_index = 1
                end
            elseif k == "END" or k == "G" then
                if is_preview_zoomed then
                    preview_scroll_offset = 999999
                    needs_redraw = true
                else
                    sel_index = math.max(1, #current_entries)
                end
            elseif k == "g" then
                if is_preview_zoomed then
                    preview_scroll_offset = 0
                    needs_redraw = true
                elseif follows_g then
                    -- 'gg': jump to top
                    sel_index = 1
                else
                    g_prefix = true
                end
            elseif follows_g and (k == "h" or k == "s") then
                -- 'gh' or 'gs': Jump straight to Start Directory
                current_dir = start_dir
                filter_query = ""
                sel_index = 1
                clear_preview_cache()
                preview_pending = true
                dir_history.push(current_dir)
                reload_current()
            elseif k == "H" then
                -- 'H': Jump straight to Start Directory
                current_dir = start_dir
                filter_query = ""
                sel_index = 1
                clear_preview_cache()
                preview_pending = true
                dir_history.push(current_dir)
                reload_current()
            elseif k == "~" then
                -- '~': Jump straight to User's Home Directory
                local home_dir = os.getenv("HOME")
                    or os.getenv("USERPROFILE")
                    or "/"
                current_dir = resolve_canonical_path(home_dir)
                filter_query = ""
                sel_index = 1
                clear_preview_cache()
                preview_pending = true
                dir_history.push(current_dir)
                reload_current()
            elseif k == "LEFT" or k == "h" or k == "BACKSPACE" then
                if is_preview_zoomed then
                    is_preview_zoomed = false
                    needs_redraw = true
                else
                    -- Move to parent directory
                    if not is_root_dir(current_dir) then
                        local prev_dir = current_dir
                        current_dir = get_parent_dir(current_dir)
                        filter_query = ""
                        clear_preview_cache()
                        preview_pending = true
                        dir_history.push(current_dir)
                        reload_current()

                        -- Retain cursor on the directory we just left
                        sel_index = 1
                        for idx, e in ipairs(current_entries) do
                            if e.path == prev_dir then
                                sel_index = idx
                                break
                            end
                        end
                    end
                end
            elseif k == "RIGHT" or k == "l" or k == "ENTER" then
                -- Open selected directory; Enter also edits supported text
                -- files.
                local sel = current_entries[sel_index]
                if sel and sel.is_dir then
                    current_dir = sel.path
                    filter_query = ""
                    sel_index = 1
                    clear_preview_cache()
                    preview_pending = true
                    dir_history.push(current_dir)
                    reload_current()
                elseif k == "ENTER" and IMAGE_EXTS[sel and sel.ext] then
                    sel_index = show_image_fullscreen(
                        current_entries, sel_index
                    )
                        or sel_index
                    needs_redraw = true
                elseif k == "ENTER" and is_text_file(sel) then
                    edit_text_file(sel.path)
                    reload_changed_files()
                    needs_redraw = true
                end
            elseif k == "\15"
                or k == "CTRL_O"
                or (not is_preview_zoomed and k == "[") then
                -- Jump backward in directory history
                local target = dir_history.back()
                if target then
                    local prev = current_dir
                    current_dir = target
                    filter_query = ""
                    clear_preview_cache()
                    preview_scroll_offset = 0
                    preview_pending = true
                    reload_current()
                    sel_index = 1
                    local prev_name = prev:match("([^/\\]+)$") or prev
                    for idx, e in ipairs(current_entries) do
                        if e.path == prev or e.name == prev_name then
                            sel_index = idx
                            break
                        end
                    end
                    set_status_message(
                        string.format(
                            "\27[1;36m⟲ Back: %s [%d/%d]\27[0m",
                            get_dir_display_name(target),
                            dir_history.get_index(), #dir_history.get_stack()
                        )
                    )
                    needs_redraw = true
                else
                    set_status_message("\27[1;33m⚠️ Already at oldest directory in history\27[0m")
                    needs_redraw = true
                end
            elseif k == "\9"
                or k == "TAB"
                or k == "CTRL_I"
                or (not is_preview_zoomed and k == "]") then
                -- Jump forward in directory history
                local target = dir_history.forward()
                if target then
                    current_dir = target
                    filter_query = ""
                    clear_preview_cache()
                    preview_scroll_offset = 0
                    preview_pending = true
                    reload_current()
                    sel_index = 1
                    set_status_message(
                        string.format(
                            "\27[1;36m⟳ Forward: %s [%d/%d]\27[0m",
                            get_dir_display_name(target),
                            dir_history.get_index(), #dir_history.get_stack()
                        )
                    )
                    needs_redraw = true
                else
                    set_status_message("\27[1;33m⚠️ Already at newest directory in history\27[0m")
                    needs_redraw = true
                end
            elseif k == "t" then
                cycle_theme(1)
                set_status_message(
                    string.format(
                        "\27[1;35m🎨 Theme: %s\27[0m", C.name or "Theme"
                    )
                )
                clear_preview_cache()
                preview_pending = true
                needs_redraw = true
            elseif k == "T" then
                cycle_theme(-1)
                set_status_message(
                    string.format(
                        "\27[1;35m🎨 Theme: %s\27[0m", C.name or "Theme"
                    )
                )
                clear_preview_cache()
                preview_pending = true
                needs_redraw = true
            elseif k == "." then
                -- Toggle hidden files
                show_hidden = not show_hidden
                reload_current()
            elseif k == "r" then
                -- Refresh
                reload_changed_files()
            elseif k == "U" then
                is_disk_usage_mode = not is_disk_usage_mode
                if is_disk_usage_mode then
                    populate_disk_usage(current_entries)
                    set_status_message(
                        "📊 Disk Usage Mode: ON (sorted by largest disk usage)"
                    )
                else
                    reload_current()
                    set_status_message("📊 Disk Usage Mode: OFF")
                end
                sel_index = 1
                needs_redraw = true
            elseif k == "/" then
                -- In-TUI Vim-style fuzzy search filter
                is_searching = true
                search_query = ""
                filter_query = ""
                sel_index = 1
                reload_current()
            elseif k == "f" or k == "\16" then
                -- Global recursive fuzzy file finder (f / Ctrl+P)
                local found = show_fuzzy_finder(current_dir, show_hidden)
                if found then
                    if found.is_dir then
                        current_dir = found.path
                        filter_query = ""
                        sel_index = 1
                    else
                        current_dir = get_parent_dir(found.path)
                        filter_query = ""
                        reload_current()
                        sel_index = 1
                        for idx, e in ipairs(current_entries) do
                            if e.path == found.path or e.name == found.name then
                                sel_index = idx
                                break
                            end
                        end
                    end
                    clear_preview_cache()
                    preview_pending = true
                    dir_history.push(current_dir)
                    reload_current()
                    needs_redraw = true
                else
                    needs_redraw = true
                end
            elseif k == "S" then
                -- S: Spawn interactive subshell in current directory
                spawn_subshell(current_dir)
                reload_changed_files()
                needs_redraw = true
            elseif k == ":" or k == "!" then
                -- : or !: Quick Shell Command Runner with macro expansion
                local cur_entry = current_entries[sel_index]
                local cur_file = cur_entry and cur_entry.path or ""
                local tagged_list = {}
                if count_selected() > 0 then
                    for p, _ in pairs(selected_paths) do
                        table.insert(tagged_list, p)
                    end
                    table.sort(tagged_list)
                end

                local cmd_input = show_command_modal(
                    cur_file, tagged_list, current_dir
                )
                if cmd_input and #cmd_input > 0 then
                    local expanded = expand_command_macros(
                        cmd_input, cur_file, tagged_list, current_dir
                    )
                    local ok, code = execute_shell_command(
                        expanded, current_dir
                    )
                    reload_changed_files()
                    if code == 0 then
                        set_status_message(
                            string.format(
                                "\27[1;32m⚡ Done (exit 0): %s\27[0m",
                                truncate(cmd_input, 36)
                            )
                        )
                    else
                        set_status_message(
                            string.format(
                                "\27[1;31m⚡ Exit code %d: %s\27[0m",
                                code, truncate(cmd_input, 36)
                            )
                        )
                    end
                end
                needs_redraw = true
            elseif k == "y" then
                -- y: Yank (Copy) tagged items or current item
                local targets = get_targets_for_op()
                if #targets > 0 then
                    clipboard = { mode = "copy", items = targets }
                    selected_paths = {}
                    set_status_message(
                        string.format(
                            "\27[1;32m✓ Copied %d item(s) to clipboard\27[0m",
                            #targets
                        )
                    )
                    needs_redraw = true
                end
            elseif k == "d" or k == "x" then
                -- d / x: Cut tagged items or current item
                local targets = get_targets_for_op()
                if #targets > 0 then
                    clipboard = { mode = "cut", items = targets }
                    selected_paths = {}
                    set_status_message(
                        string.format(
                            "\27[1;33m✓ Cut %d item(s) to clipboard\27[0m",
                            #targets
                        )
                    )
                    needs_redraw = true
                end
            elseif k == "p" then
                -- p: Paste clipboard items into current_dir
                if clipboard.items and #clipboard.items > 0 then
                    local failed_items, err = paste_items(
                        clipboard.items, clipboard.mode, current_dir
                    )
                    local pasted_count = #clipboard.items - #failed_items
                    if clipboard.mode == "cut" then
                        clipboard = { mode = "cut", items = failed_items }
                    end
                    if #failed_items == 0 then
                        set_status_message(
                            string.format(
                                "\27[1;32m✓ Pasted %d item(s) into %s\27[0m",
                                pasted_count,
                                get_dir_display_name(current_dir)
                            )
                        )
                    else
                        set_status_message(
                            string.format(
                                "\27[1;31m✗ Pasted %d, %d failed: %s\27[0m",
                                pasted_count, #failed_items, err
                            )
                        )
                    end
                    reload_changed_files()
                end
            elseif k == "a" then
                -- a: Create new file or folder (ending with '/' creates folder)
                local name = show_input_modal(
                    "CREATE NEW FILE / DIRECTORY", "Name (add / for dir):", ""
                )
                if name and #name > 0 then
                    name = name:gsub("^%s+", ""):gsub("%s+$", "")
                    if #name > 0 then
                        local is_new_dir = (
                            name:sub(-1) == "/" or name:sub(-1) == "\\"
                        )
                        local clean_name = name:gsub("[/\\]+$", "")
                        local created, err = create_file_or_dir(
                            join_path(current_dir, clean_name), is_new_dir
                        )
                        if created then
                            set_status_message(
                                string.format(
                                    "\27[1;32m✓ Created %s '%s'\27[0m",
                                    is_new_dir and "folder" or "file",
                                    clean_name
                                )
                            )
                        else
                            set_status_message(
                                "\27[1;31m✗ Create failed: " .. err .. "\27[0m"
                            )
                        end
                        reload_changed_files()
                        for idx, e in ipairs(current_entries) do
                            if e.name == clean_name then
                                sel_index = idx
                                break
                            end
                        end
                    end
                end
                needs_redraw = true
            elseif k == "R" then
                -- R: Rename selected item
                local cur = current_entries[sel_index]
                if cur then
                    local new_name = show_input_modal(
                        "RENAME ITEM", "New name:", cur.name
                    )
                    if new_name and #new_name > 0 and new_name ~= cur.name then
                        new_name = new_name:gsub("^%s+", ""):gsub("%s+$", "")
                        local renamed, err = move_file_or_dir(
                            cur.path, join_path(current_dir, new_name)
                        )
                        if renamed then
                            set_status_message(
                                string.format(
                                    "\27[1;32m✓ Renamed to '%s'\27[0m",
                                    new_name
                                )
                            )
                        else
                            set_status_message(
                                "\27[1;31m✗ Rename failed: " .. err .. "\27[0m"
                            )
                        end
                        reload_changed_files()
                        for idx, e in ipairs(current_entries) do
                            if e.name == new_name then
                                sel_index = idx
                                break
                            end
                        end
                    end
                end
                needs_redraw = true
            elseif k == "D" then
                -- D: Delete tagged items or current item with confirmation
                local targets = get_targets_for_op()
                if #targets > 0 then
                    local prompt_msg = (#targets == 1)
                        and string.format("Delete '%s'?", targets[1].name)
                                                      or string.format(
                                                          "Delete %d selected items?",
                                                          #targets
                                                      )
                    if show_confirm_modal("CONFIRM DELETION", prompt_msg) then
                        local count = #targets
                        local deleted_count = 0
                        local failed_count = 0
                        local first_err
                        for _, item in ipairs(targets) do
                            local ok, err = delete_file_or_dir(
                                item.path, item.is_dir
                            )
                            if ok then
                                deleted_count = deleted_count + 1
                                selected_paths[item.path] = nil
                            else
                                failed_count = failed_count + 1
                                first_err = first_err or err
                            end
                        end
                        if failed_count == 0 then
                            set_status_message(
                                string.format(
                                    "\27[1;32m✓ Deleted %d item(s)\27[0m",
                                    deleted_count
                                )
                            )
                        elseif deleted_count > 0 then
                            set_status_message(
                                string.format(
                                    "\27[1;33m"
                                        .. "⚠ Deleted %d item(s), %d failed"
                                        .. ": %s\27[0m",
                                    deleted_count, failed_count, first_err
                                )
                            )
                        else
                            set_status_message(
                                string.format(
                                    "\27[1;31m✗ Failed to delete "
                                        .. "%d item(s): %s\27[0m",
                                    failed_count, first_err
                                )
                            )
                        end
                        reload_changed_files()
                    end
                end
                needs_redraw = true
            elseif k == "?" then
                show_help_modal()
                needs_redraw = true
            end
            if current_dir ~= previous_dir then
                clear_preview_cache()
                preview_scroll_offset = 0
                preview_pending = true
                needs_redraw = true
            elseif sel_index ~= previous_selection then
                preview_scroll_offset = 0
                preview_pending = true
                if not is_preview_zoomed
                    and (
                        k == "DOWN"
                            or k == "j"
                            or k == "UP"
                            or k == "k"
                            or k == "SPACE"
                            or k == " "
                            or k == "v"
                    )
                    and not is_searching
                        and not preview_search_mode
                        and not is_disk_usage_mode
                        and not is_sorting
                        and not mark_mode
                        and not jump_mode
                        and #filter_query == 0 then
                    render_selection_differential(previous_selection, sel_index)
                    needs_redraw = false
                else
                    needs_redraw = true
                end
            end
        elseif preview_pending then
            -- Wait for one quiet input interval before doing potentially
            -- expensive preview work.
            preview_pending = false
            needs_redraw = true
        end
    end

    disable_raw_mode()
    print("\n\27[1;36mExited Lumina. Goodbye!\27[0m")
    return true
end

local M = {
    THEMES              = THEMES,
    THEME_ORDER         = THEME_ORDER,
    set_theme           = set_theme,
    cycle_theme         = cycle_theme,
    get_current_theme   = function() return current_theme_key end,
    get_theme_name      = function() return C.name end,
    C                   = C,
    visual_len          = visual_len,
    truncate            = truncate,
    remove_control_codes = remove_control_codes,
    format_bytes        = format_bytes,
    is_text_file        = is_text_file,
    resolve_text_editor = resolve_text_editor,
    read_dir_entries    = read_dir_entries,
    sort_entries        = sort_entries,
    resolve_canonical_path = resolve_canonical_path,
    get_parent_dir      = get_parent_dir,
    enable_raw_mode                 = enable_raw_mode,
    disable_raw_mode                = disable_raw_mode,
    clear_preview_cache             = clear_preview_cache,
    preview_cache_get               = preview_cache_get,
    should_render_preview_instantly = should_render_preview_instantly,
    calculate_miller_geometry       = calculate_miller_geometry,
    calculate_dir_size              = calculate_dir_size,
    make_usage_bar                  = make_usage_bar,
    strip_ansi                      = strip_ansi,
    highlight_search                = highlight_search,
    update_preview_matches          = update_preview_matches,
    is_archive_file                 = is_archive_file,
    parse_zip_central_directory     = parse_zip_central_directory,
    parse_tar_line                  = parse_tar_line,
    parse_tar_directory             = parse_tar_directory,
    generate_archive_preview        = generate_archive_preview,
    create_history_tracker          = create_history_tracker,
    expand_command_macros           = expand_command_macros,
    execute_shell_command           = execute_shell_command,
    suspend_raw_mode                = suspend_raw_mode,
    resume_raw_mode                 = resume_raw_mode,
    is_stdin_tty                    = is_stdin_tty,
    decode_posix_key                = decode_posix_key,
    show_command_modal              = show_command_modal,
    render_image_frame              = render_image_frame,
    render_command_modal_frame      = render_command_modal_frame,
    delete_file_or_dir              = delete_file_or_dir,
    copy_file_or_dir                = copy_file_or_dir,
    move_file_or_dir                = move_file_or_dir,
    generate_text_preview           = generate_text_preview,
    generate_preview                = generate_preview,
    get_max_preview_lines           = function()
        return DEFAULT_PREVIEW_LINES
    end,
    set_max_preview_lines           = function(n)
        if n and n > 0 then DEFAULT_PREVIEW_LINES = n end
    end,
    main                            = main,
}

local is_entry_point = false
if arg and arg[0] then
    local script_name = arg[0]:match("([^/\\]+)$")
    if script_name
        and (script_name == "lumina.lua" or script_name == "lumina") then
        is_entry_point = true
    end
end

if is_entry_point then
    local ok, started, start_err = xpcall(function()
        return main(arg)
    end, debug.traceback)
    if not ok then
        disable_raw_mode()
        io.stderr:write(
            "\27[1;31mLumina error:\27[0m " .. tostring(started) .. "\n"
        )
        os.exit(1)
    end
    if not started then
        io.stderr:write("error: ", start_err, "\n\n", USAGE, "\n")
        os.exit(1)
    end
end

return M
