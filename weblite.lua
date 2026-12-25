--[[
    weblite.lua
    A fast, beautiful, Vim-driven terminal web browser written in pure LuaJIT
    with FFI.
    Inspired by Lynx, w3m, qutebrowser, and Vimium.

    Key Features:
    1. Full Vim Keybindings & Modal Navigation:
       - Normal Mode:
         * j / k / ↓ / ↑       : Scroll down / up 1 line (supports counts, e.g.
                                 5j)
         * d / u               : Half-page scroll down / up (Ctrl-d / Ctrl-u)
         * Ctrl-f / Space / PgDn: Full-page scroll down
         * Ctrl-b / PgUp       : Full-page scroll up
         * gg / G              : Jump to top / bottom of document
         * H / L               : Navigate back / forward in browsing history
         * r / R               : Reload current page
         * yy                  : Yank (copy) current page URL to clipboard
         * yl / yf             : Yank focused link URL or interactive hint link
         * } / {               : Jump directly to next / previous section
                                 heading
         * Tab / Shift-Tab     : Cycle focus to next / previous link on page
         * Enter               : Follow currently focused link
         * o                   : Open URL / Search prompt (:open )
         * O                   : Open URL prompt prefilled with current URL
         * s                   : Search Panel (is-fast style): type query,
                                 browse results + live preview
         * /                   : In-page text search
         * n / N               : Jump to next / previous search match
         * :                   : Ex-command mode (:open, :q, :help, :reload,
                                 :reader, :toc)
         * q                   : Quit browser
       - Vimium Hint Mode (f / yf):
         * Press 'f' to overlay letter badges ([A], [B], [C]...) on all visible
           links to open.
         * Press 'yf' to overlay letter badges to copy target URL to clipboard.
         * Press Esc to cancel hint mode.
       - Smart Omnibox URL Input:
         * Type direct domain (e.g., "news.ycombinator.com" -> auto-adds
           https://)
         * Type search query (e.g., "luajit ffi tutorial" -> routes to
           DuckDuckGo Lite)
         * History navigation with Up / Down arrow keys
         * Editing with Backspace, Left/Right, Ctrl-U (clear), Ctrl-W (delete
           word)
    2. HTML5 Reader & Layout Reflow Engine:
       - Fast streaming tokenizer & entity decoder (&amp;, &lt;, &gt;, &quot;,
         &mdash;, &#...;).
       - Semantics: Headings (h1-h6) with styling, blockquotes (│ ), code fences, lists (•, 1.).
       - Distraction-free Reader Mode (gr / :reader) stripping sidebars,
         navbars, and footers.
       - Interactive Table of Contents (:toc).
       - Preserves images with [IMG: alt] badges, openable in system viewer via
         'gx'.
       - Unicode box-drawing Table Formatter (┌─┬─┐, │ │ │, ├─┼─┤, └─┴─┘).
    3. Cross-Platform FFI Architecture:
       - Windows: Win32 Console API (kernel32.dll) for VT100, raw mode, and
         terminal sizing.
       - Linux / macOS: POSIX termios, poll, ioctl(TIOCGWINSZ).
       - Network: HTTPS fetching via curl.exe / curl / local file:// support.
    4. Headless Dump Mode:
       - Run 'luajit weblite.lua --dump <url>' for instant terminal plain-text
         rendering (like lynx -dump).
]]

local ffi = require("ffi")
local bit = require("bit")

local is_windows = (ffi.os == "Windows")
local M = {}
package.loaded["weblite"] = M

-- =============================================================================
-- 1. Platform FFI Declarations (Windows & POSIX)
-- =============================================================================
local enable_raw_mode, disable_raw_mode, get_terminal_size, read_key
local in_raw_mode = false
local kernel32

if is_windows then
    kernel32 = ffi.load("kernel32")
    local user32
    pcall(function()
        user32 = ffi.load("user32")
        ffi.cdef[[
            short GetAsyncKeyState(int vKey);
        ]]
    end)
    pcall(function()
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
            int SetConsoleCP(uint32_t wCodePageID);
            int SetConsoleOutputCP(uint32_t wCodePageID);
            void Sleep(uint32_t dwMilliseconds);
            int _kbhit(void);
            int _getch(void);
        ]]
    end)

    local STD_INPUT_HANDLE  = 0xFFFFFFF6
    local STD_OUTPUT_HANDLE = 0xFFFFFFF5
    local orig_in_mode = ffi.new("uint32_t[1]")
    local orig_out_mode = ffi.new("uint32_t[1]")

    enable_raw_mode = function()
        local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
        local hOut = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
        if kernel32.GetConsoleMode(hIn, orig_in_mode) == 0 then return false end
        kernel32.GetConsoleMode(hOut, orig_out_mode)

        kernel32.SetConsoleCP(65001)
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
        io.write("\27[?1049h\27[?25l") -- alternate screen buffer, hide cursor
        io.flush()
        return true
    end

    disable_raw_mode = function()
        if in_raw_mode then
            -- restore main buffer, show cursor, reset color
            io.write("\27[?1049l\27[?25h\27[0m")
            io.flush()
            local hIn = kernel32.GetStdHandle(STD_INPUT_HANDLE)
            local hOut = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
            kernel32.SetConsoleMode(hIn, orig_in_mode[0])
            kernel32.SetConsoleMode(hOut, orig_out_mode[0])
            in_raw_mode = false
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
        timeout_ms = timeout_ms or 50
        local elapsed = 0
        while elapsed < timeout_ms do
            if ffi.C._kbhit() ~= 0 then
                local c0 = ffi.C._getch()
                if c0 == 0 or c0 == 224 then
                    local c1 = ffi.C._getch()
                    if c1 == 72 then return "UP"
                    elseif c1 == 80 then return "DOWN"
                    elseif c1 == 75 then return "LEFT"
                    elseif c1 == 77 then return "RIGHT"
                    elseif c1 == 73 then return "PAGE_UP"
                    elseif c1 == 81 then return "PAGE_DOWN"
                    elseif c1 == 71 then return "HOME"
                    elseif c1 == 79 then return "END"
                    elseif c1 == 15 then return "SHIFT_TAB"
                    end
                elseif c0 == 27 then
                    local seq = ""
                    local t_wait = 0
                    while t_wait < 25 and ffi.C._kbhit() == 0 do
                        kernel32.Sleep(2)
                        t_wait = t_wait + 2
                    end
                    while ffi.C._kbhit() ~= 0 do
                        local c_next = ffi.C._getch()
                        seq = seq .. string.char(c_next)
                    end
                    if #seq > 0 then
                        if seq == "[Z" or seq:find("%[.*Z$") then
                            return "SHIFT_TAB"
                        elseif seq == "[A" then return "UP"
                        elseif seq == "[B" then return "DOWN"
                        elseif seq == "[C" then return "RIGHT"
                        elseif seq == "[D" then return "LEFT"
                        elseif seq == "[5~" then return "PAGE_UP"
                        elseif seq == "[6~" then return "PAGE_DOWN"
                        elseif seq == "[H" or seq == "[1~" then return "HOME"
                        elseif seq == "[F" or seq == "[4~" then return "END"
                        end
                    end
                    return "ESC"
                elseif c0 == 9 then
                    if user32 and user32.GetAsyncKeyState(0x10) < 0 then
                        return "SHIFT_TAB"
                    end
                    return "TAB"
                elseif c0 == 13 or c0 == 10 then
                    return "ENTER"
                elseif c0 == 32 then
                    return "SPACE"
                elseif c0 == 8 or c0 == 127 then
                    return "BACKSPACE"
                elseif c0 == 4 then -- Ctrl-D
                    return "CTRL_D"
                elseif c0 == 21 then -- Ctrl-U
                    return "CTRL_U"
                elseif c0 == 6 then -- Ctrl-F
                    return "CTRL_F"
                elseif c0 == 2 then -- Ctrl-B
                    return "CTRL_B"
                elseif c0 == 23 then -- Ctrl-W
                    return "CTRL_W"
                elseif c0 >= 32 and c0 <= 126 then
                    return string.char(c0)
                elseif c0 >= 192 and c0 < 224 then
                    local c1 = ffi.C._getch()
                    return string.char(c0, c1)
                elseif c0 >= 224 and c0 < 240 then
                    local c1 = ffi.C._getch()
                    local c2 = ffi.C._getch()
                    return string.char(c0, c1, c2)
                elseif c0 >= 240 and c0 <= 247 then
                    local c1 = ffi.C._getch()
                    local c2 = ffi.C._getch()
                    local c3 = ffi.C._getch()
                    return string.char(c0, c1, c2, c3)
                end
            end
            kernel32.Sleep(10)
            elapsed = elapsed + 10
        end
        return nil
    end
else
    pcall(function()
        -- macOS/BSD declare tcflag_t/speed_t as 64-bit and set NCCS to 20,
        -- while Linux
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

            struct pollfd {
                int   fd;
                short events;
                short revents;
            };
            int poll(struct pollfd *fds, unsigned long nfds, int timeout);
            long read(int fd, void *buf, size_t count);
            void usleep(unsigned int usec);
]])

    end)

    local TIOCGWINSZ = (ffi.os == "OSX") and 0x40087468 or 0x5413
    local orig_termios = ffi.new("struct termios")

    enable_raw_mode = function()
        if ffi.C.tcgetattr(0, orig_termios) ~= 0 then return false end
        local raw = ffi.new("struct termios")
        ffi.copy(raw, orig_termios, ffi.sizeof("struct termios"))

        raw.c_lflag = bit.band(
            raw.c_lflag, bit.bnot(bit.bor(0x0008, 0x0002, 0x0001, 0x0010))
        )
        raw.c_iflag = bit.band(
            raw.c_iflag,
            bit.bnot(bit.bor(0x0001, 0x0002, 0x0004, 0x0010, 0x0400))
        )
        raw.c_cc[5] = 0 -- VMIN
        raw.c_cc[6] = 0 -- VTIME

        if ffi.C.tcsetattr(0, 0, raw) ~= 0 then return false end
        in_raw_mode = true
        io.write("\27[?1049h\27[?25l")
        io.flush()
        return true
    end

    disable_raw_mode = function()
        if in_raw_mode then
            io.write("\27[?1049l\27[?25h\27[0m")
            io.flush()
            ffi.C.tcsetattr(0, 0, orig_termios)
            in_raw_mode = false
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

    read_key = function(timeout_ms)
        timeout_ms = timeout_ms or 50
        local pfd = ffi.new("struct pollfd[1]")
        pfd[0].fd = 0
        pfd[0].events = 1 -- POLLIN
        local ret = ffi.C.poll(pfd, 1, timeout_ms)
        if ret <= 0 then return nil end

        local buf = ffi.new("char[16]")
        local n = ffi.C.read(0, buf, 16)
        if n <= 0 then return nil end

        local b0 = string.byte(ffi.string(buf, 1))
        if b0 == 27 then
            if n == 1 then return "ESC" end
            local seq = ffi.string(buf + 1, n - 1)
            if seq == "[A" then return "UP"
            elseif seq == "[B" then return "DOWN"
            elseif seq == "[C" then return "RIGHT"
            elseif seq == "[D" then return "LEFT"
            elseif seq == "[5~" then return "PAGE_UP"
            elseif seq == "[6~" then return "PAGE_DOWN"
            elseif seq == "[H" or seq == "[1~" then return "HOME"
            elseif seq == "[F" or seq == "[4~" then return "END"
            elseif seq == "[Z" then return "SHIFT_TAB"
            end
            return "ESC"
        elseif b0 == 9 then
            return "TAB"
        elseif b0 == 10 or b0 == 13 then
            return "ENTER"
        elseif b0 == 32 then
            return "SPACE"
        elseif b0 == 127 or b0 == 8 then
            return "BACKSPACE"
        elseif b0 == 4 then
            return "CTRL_D"
        elseif b0 == 21 then
            return "CTRL_U"
        elseif b0 == 6 then
            return "CTRL_F"
        elseif b0 == 2 then
            return "CTRL_B"
        elseif b0 == 23 then
            return "CTRL_W"
        else
            return ffi.string(buf, n)
        end
    end
end

-- Export low-level terminal functions to M
M.enable_raw_mode   = enable_raw_mode
M.disable_raw_mode  = disable_raw_mode
M.get_terminal_size = get_terminal_size
M.read_key          = read_key

-- =============================================================================
-- 2. String & Visual Formatting Utilities
-- =============================================================================
local function strip_ansi(str)
    return (str:gsub("\27%[[0-9;]*[a-zA-Z]", ""))
end

local function visual_len(str)
    local clean = strip_ansi(str)
    local len = 0
    local i = 1
    local n = #clean
    while i <= n do
        local b = string.byte(clean, i)
        if b < 128 then
            len = len + 1
            i = i + 1
        elseif b >= 192 and b < 224 then
            len = len + 1
            i = i + 2
        elseif b >= 224 and b < 240 then
            len = len + 2
            i = i + 3
        elseif b >= 240 then
            len = len + 2
            i = i + 4
        else
            i = i + 1
        end
    end
    return len
end

local function truncate(str, max_len)
    if not str then return "" end
    if visual_len(str) <= max_len then return str end
    local cur_len = 0
    local res = {}
    local i = 1
    local n = #str
    while i <= n and cur_len < max_len - 1 do
        local b = string.byte(str, i)
        local w = 1
        local step = 1
        if b < 128 then
            step = 1
            w = 1
        elseif b >= 192 and b < 224 then
            step = 2
            w = 1
        elseif b >= 224 and b < 240 then
            step = 3
            w = 2
        elseif b >= 240 then
            step = 4
            w = 2
        end
        if cur_len + w > max_len - 1 then break end
        table.insert(res, str:sub(i, i + step - 1))
        cur_len = cur_len + w
        i = i + step
    end
    return table.concat(res) .. "…"
end

local function pad_right(str, width)
    local vlen = visual_len(str)
    if vlen >= width then return str end
    return str .. string.rep(" ", width - vlen)
end

local function utf8_pop_char(str)
    if not str or #str == 0 then return "" end
    local i = #str
    while i > 1 and string.byte(str, i) >= 128 and string.byte(str, i) < 192 do
        i = i - 1
    end
    return str:sub(1, i - 1)
end

local function url_encode(str)
    if not str then return "" end
    return (str:gsub("([^%w%-%_%.%~ ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "+"))
end

local function shell_quote(value)
    if not value then return "''" end
    if is_windows then
        return '"' .. value:gsub('"', '""') .. '"'
    end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

M.strip_ansi     = strip_ansi
M.visual_len     = visual_len
M.truncate       = truncate
M.pad_right      = pad_right
M.utf8_pop_char  = utf8_pop_char
M.url_encode     = url_encode
M.shell_quote    = shell_quote

-- =============================================================================
-- 3. HTML Entity Decoder & Tag Cleaner
-- =============================================================================
local ENTITIES = {
    ["&nbsp;"]  = " ",
    ["&amp;"]   = "&",
    ["&lt;"]    = "<",
    ["&gt;"]    = ">",
    ["&quot;"]  = "\"",
    ["&apos;"]  = "'",
    ["&#39;"]   = "'",
    ["&#039;"]  = "'",
    ["&mdash;"] = "—",
    ["&ndash;"] = "–",
    ["&bull;"]  = "•",
    ["&hellip;"]= "…",
    ["&copy;"]  = "©",
    ["&reg;"]   = "®",
    ["&trade;"] = "™",
    ["&ldquo;"] = "“",
    ["&rdquo;"] = "”",
    ["&lsquo;"] = "‘",
    ["&rsquo;"] = "’",
    ["&deg;"]   = "°",
    ["&plusmn;"]= "±",
    ["&times;"] = "×",
    ["&divide;"]= "÷",
    ["&cent;"]  = "¢",
    ["&pound;"] = "£",
    ["&euro;"]  = "€",
    ["&yen;"]   = "¥",
    ["&middot;"]= "·",
    ["&darr;"]  = "↓",
    ["&uarr;"]  = "↑",
    ["&rarr;"]  = "→",
    ["&larr;"]  = "←",
}

local function decode_entities(text)
    if not text then return "" end
    text = text:gsub("(&%a+;)", function(ent)
        return ENTITIES[ent] or ent
    end)
    text = text:gsub("&#([0-9]+);", function(num_str)
        local code = tonumber(num_str)
        if code and code > 0 and code < 65536 then
            if code < 128 then return string.char(code)
            elseif code < 2048 then
                return string.char(
                    bit.bor(0xC0, bit.rshift(code, 6)),
                    bit.bor(0x80, bit.band(code, 0x3F))
                )
            else
                return string.char(
                    bit.bor(0xE0, bit.rshift(code, 12)),
                    bit.bor(0x80, bit.band(bit.rshift(code, 6), 0x3F)),
                    bit.bor(0x80, bit.band(code, 0x3F))
                )
            end
        end
        return ""
    end)
    text = text:gsub("&#x([0-9a-fA-F]+);", function(hex_str)
        local code = tonumber(hex_str, 16)
        if code and code > 0 and code < 65536 then
            if code < 128 then return string.char(code)
            elseif code < 2048 then
                return string.char(
                    bit.bor(0xC0, bit.rshift(code, 6)),
                    bit.bor(0x80, bit.band(code, 0x3F))
                )
            else
                return string.char(
                    bit.bor(0xE0, bit.rshift(code, 12)),
                    bit.bor(0x80, bit.band(bit.rshift(code, 6), 0x3F)),
                    bit.bor(0x80, bit.band(code, 0x3F))
                )
            end
        end
        return ""
    end)
    return text
end

local function strip_scripts_and_styles(html)
    if not html then return "" end
    html = html:gsub("<!%-%-.-%-%->", "")
    html = html:gsub(
        "<[sS][cC][rR][iI][pP][tT][^>]*>.-</[sS][cC][rR][iI][pP][tT]>", ""
    )
    html = html:gsub("<[sS][tT][yY][lL][eE][^>]*>.-</[sS][tT][yY][lL][eE]>", "")
    html = html:gsub(
        "<[nN][oO][sS][cC][rR][iI][pP][tT][^>]*>.-</[nN][oO][sS][cC][rR][iI][pP][tT]>",
        ""
    )
    html = html:gsub("<[sS][vV][gG][^>]*>.-</[sS][vV][gG]>", "")
    html = html:gsub('class="[^"]*"', ''):gsub("class='[^']*'", '')
    html = html:gsub('style="[^"]*"', ''):gsub("style='[^']*'", '')
    return html
end

M.decode_entities             = decode_entities
M.strip_scripts_and_styles    = strip_scripts_and_styles

-- =============================================================================
-- 4. URL Resolver & Search Engine Integration
-- =============================================================================
local function resolve_relative_url(base_url, href)
    if not href or href == "" then return base_url or "" end
    if href:match("^https?://") or href:match("^file://") then
        return href
    end
    if not base_url or base_url == "" or base_url:match("^about:") then
        return href
    end

    if base_url:match("^file://") then
        if href:sub(1, 1) == "#" then
            local no_hash = base_url:match("^([^#]+)")
            return (no_hash or base_url) .. href
        end
        local file_prefix, file_path = base_url:match("^(file:///?)(.*)$")
        if href:sub(1, 1) == "/"
            or (is_windows and href:match("^[A-Za-z]:")) then
            return "file:///" .. href:gsub("^[/\\]+", "")
        end
        local dir = file_path:match("^(.-[/\\])[^/\\]*$") or ""
        return file_prefix .. dir .. href
    end

    if base_url:match("^[A-Za-z]:[\\/]") or base_url:match("^/[^/]") then
        if href:sub(1, 1) == "#" then
            local no_hash = base_url:match("^([^#]+)")
            return (no_hash or base_url) .. href
        end
        local sep = base_url:find("\\") and "\\" or "/"
        if href:sub(1, 1) == "/"
            or href:sub(1, 1) == "\\"
            or (is_windows and href:match("^[A-Za-z]:")) then
            return href
        end
        local dir = base_url:match("^(.-[/\\])[^/\\]*$") or ("." .. sep)
        return dir .. href
    end

    local scheme, host, path = base_url:match("^(https?://)([^/]+)(.*)$")
    if not scheme then return href end

    if href:sub(1, 2) == "//" then
        return scheme:sub(1, -2) .. ":" .. href
    end

    if href:sub(1, 1) == "/" then
        return scheme .. host .. href
    end

    if href:sub(1, 1) == "#" then
        local no_hash = base_url:match("^([^#]+)")
        return (no_hash or base_url) .. href
    end

    local dir = path:match("^(.-/)[^/]*$") or "/"
    return scheme .. host .. dir .. href
end

local function smart_resolve_input(input)
    if not input or input == "" then
        return "about:home", "home"
    end

    input = input:match("^%s*(.-)%s*$")
    input = input:gsub("^(https):/+://", "%1://")
    input = input:gsub("^(http):/+://", "%1://")
    if input == "about:home"
        or input == "about:blank"
        or input == "about:help"
        or input == "about:bookmarks"
        or input == "about:history"
        or input == "about:links"
        or input == "home"
        or input == "help"
        or input == "bookmarks"
        or input == "b"
        or input == "history"
        or input == "hist"
        or input == "links" then
        if input == "home" then return "about:home", "about" end
        if input == "help" then return "about:help", "about" end
        if input == "bookmarks" or input == "b" then
            return "about:bookmarks", "about"
        end
        if input == "history" or input == "hist" then
            return "about:history", "about"
        end
        if input == "links" then return "about:links", "about" end
        return input, "about"
    end

    if input:match("^file://")
        or input:match("^[A-Za-z]:[\\/]")
        or input:match("^/[^/]")
        or input:match("^%.[\\/]") or input:match("^%.%.[\\/]") then
        return input, "file"
    end

    local local_check = io.open(input, "rb")
    if local_check then
        local_check:close()
        return input, "file"
    end

    if input:match("^https?://") then
        return input, "url"
    end

    if input:match("^r/[%w_%-]+") then
        return "https://www.reddit.com/" .. input, "url"
    end

    if input:match("^[%w%-]+%.[%w%.%-%/]+$")
        or (input:match("%.") and not input:match("%s")) then
        return "https://" .. input, "url"
    end

    local query = url_encode(input)
    return "https://lite.duckduckgo.com/lite/?q=" .. query, "search"
end

M.resolve_relative_url = resolve_relative_url
M.smart_resolve_input  = smart_resolve_input

-- Parse DuckDuckGo Lite search results HTML into {title, url, snippet} list
local function parse_ddg_lite_results(html)
    local results = {}
    if not html then return results end
    -- Remove script/style/comment blocks only — preserve class= attributes
    local src = html
        :gsub("<!%-%-.-%-%->" , "")
        :gsub(
            "<[sS][cC][rR][iI][pP][tT][^>]*>.-</[sS][cC][rR][iI][pP][tT]>", ""
        )
        :gsub("<[sS][tT][yY][lL][eE][^>]*>.-</[sS][tT][yY][lL][eE]>", "")
    local max_results = 15
    local pos = 1
    while #results < max_results do
        -- Find an <a tag opening
        local a_open_s = src:find('<a ', pos, true)
            or src:find('<a\t', pos, true)
            or src:find('<a\n', pos, true)
        if not a_open_s then break end
        -- Find where this <a tag ends (its closing >)
        local a_open_e = src:find('>', a_open_s)
        if not a_open_e then pos = a_open_s + 1; goto continue end
        local tag_str = src:sub(a_open_s, a_open_e)
        -- Only process if this <a> has class="result-link"
        if tag_str:find('class="result%-link"')
            or tag_str:find("class='result%-link'") then
            local href = tag_str:match('href="([^"]+)"')
                or tag_str:match("href='([^']+)'")
            -- Grab the link text: between end of <a...> and </a>
            local title_e = src:find('</a>', a_open_e, true)
            local title = ""
            if title_e then
                title = src:sub(a_open_e + 1, title_e - 1):gsub('<[^>]+>', ' ')
                title = decode_entities(title):match("^%s*(.-)%s*$") or ""
            end
            -- Find snippet in class="result-snippet" before next result-link
            -- <a>
            local next_a_result = src:find(
                'class="result-link"', a_open_e, true
            )
            local snip_start    = src:find(
                'class="result-snippet"', a_open_e, true
            )
            local snippet = ""
            if snip_start
                and (not next_a_result or snip_start < next_a_result) then
                local snip_open  = src:find('>', snip_start, true)
                local snip_close = snip_open
                    and src:find('</td>', snip_open, true)
                if snip_open and snip_close then
                    snippet = src:sub(snip_open + 1, snip_close - 1)
                        :gsub('<[^>]+>', ' ')
                    snippet = decode_entities(snippet):match("^%s*(.-)%s*$")
                        or ""
                end
            end
            -- Decode DDG redirect (uddg= param) to real URL
            local real_url = href
            if href then
                local uddg = href:match('[?&]uddg=([^&]+)')
                if uddg then
                    real_url = uddg:gsub('%%(%x%x)', function(h)
                        return string.char(tonumber(h, 16))
                    end)
                elseif href:match('^/l/') and not href:find('uddg=') then
                    real_url = nil  -- DDG internal nav with no target
                end
            end
            if real_url and real_url:match('^https?://') and #title > 0 then
                local seen = false
                for _, r in ipairs(results) do
                    if r.url == real_url then seen = true; break end
                end
                if not seen then
                    table.insert(
                        results,
                        { title = title, url = real_url, snippet = snippet }
                    )
                end
            end
            pos = (title_e and title_e + 4) or (a_open_e + 1)
        else
            pos = a_open_e + 1
        end
        ::continue::
    end
    return results
end
M.parse_ddg_lite_results = parse_ddg_lite_results

-- =============================================================================
-- 5. Network & HTTP/HTTPS Fetcher
-- =============================================================================
local function is_cloudflare_challenge(headers, body)
    headers = headers or ""
    body = body or ""
    return headers:lower():find("cf%-mitigated:%s*challenge", 1, false) ~= nil
        or body:lower():find("<title>%s*just a moment%.%.%.", 1, false) ~= nil
        or body:lower():find("challenges%.cloudflare%.com", 1, false) ~= nil
end

local function is_reddit_block(headers, body, url)
    headers = headers or ""
    body = body or ""
    return url and url:match("^https?://[^/]*reddit%.com")
        and (
            headers:match("^HTTP/%d+%.?%d*%s+403")
                or headers:match("[\r\n]HTTP/%d+%.?%d*%s+403")
            or body:lower():find("<title>%s*blocked%s*</title>", 1, false)
            or body:lower()
                :find("you[%s%-]+have[%s%-]+been[%s%-]+blocked", 1, false))
end

local function get_http_status(headers)
    local status
    for code in headers:gmatch("[\r\n]HTTP/%d+%.?%d*%s+(%d%d%d)") do
        status = tonumber(code)
    end
    return status
        or tonumber(headers:match("^HTTP/%d+%.?%d*%s+(%d%d%d)") or "")
        or 200
end

local function parse_json_value_after(json, key, start_pos)
    if not json then return nil end
    local pat = "\"" .. key .. "\"%s*:%s*\""
    local _, s_val_start = json:find(pat, start_pos or 1)
    if not s_val_start then return nil end
    local i = s_val_start + 1
    local len = #json
    local buf = {}
    while i <= len do
        local b = string.byte(json, i)
        if b == 92 then -- backslash escape
            local next_c = json:sub(i + 1, i + 1)
            if next_c == "\"" then table.insert(buf, "\"")
            elseif next_c == "n" then table.insert(buf, "\n")
            elseif next_c == "r" then table.insert(buf, "\r")
            elseif next_c == "t" then table.insert(buf, "\t")
            elseif next_c == "/" then table.insert(buf, "/")
            elseif next_c == "\\" then table.insert(buf, "\\")
            elseif next_c == "u" then
                local hex = json:sub(i + 2, i + 5)
                local code = tonumber(hex, 16)
                if code then
                    if code < 128 then table.insert(buf, string.char(code))
                    elseif code < 2048 then
                        table.insert(
                            buf,
                            string.char(
                                bit.bor(0xC0, bit.rshift(code, 6)),
                                bit.bor(0x80, bit.band(code, 0x3F))
                            )
                        )
                    else
                        table.insert(
                            buf,
                            string.char(
                                bit.bor(0xE0, bit.rshift(code, 12)),
                                bit.bor(
                                    0x80, bit.band(bit.rshift(code, 6), 0x3F)
                                ),
                                bit.bor(0x80, bit.band(code, 0x3F))
                            )
                        )
                    end
                end
                i = i + 4
            else
                table.insert(buf, next_c)
            end
            i = i + 2
        elseif b == 34 then -- quote closes string
            break
        else
            table.insert(buf, string.char(b))
            i = i + 1
        end
    end
    return table.concat(buf), i
end

local function fetch_stackexchange_question(url)
    if not url then return nil end
    local site = "stackoverflow"
    local q_id = url:match("stackoverflow%.com/questions/(%d+)")
    if not q_id then
        site = "askubuntu"
        q_id = url:match("askubuntu%.com/questions/(%d+)")
    end
    if not q_id then
        site = "superuser"
        q_id = url:match("superuser%.com/questions/(%d+)")
    end
    if not q_id then
        site = "serverfault"
        q_id = url:match("serverfault%.com/questions/(%d+)")
    end
    if not q_id then
        local sub, id = url:match(
            "([%w%-]+)%.stackexchange%.com/questions/(%d+)"
        )
        if sub and id then site = sub; q_id = id end
    end
    if not q_id then return nil end

    local curl_cmd = is_windows and "curl.exe" or "curl"
    local q_api = string.format(
        "https://api.stackexchange.com/2.3/questions/%s?order=desc&sort=votes&site=%s&filter=withbody",
        q_id, site
    )
    local a_api = string.format(
        "https://api.stackexchange.com/2.3/questions/%s/answers?order=desc&sort=votes&site=%s&filter=withbody&pagesize=10",
        q_id, site
    )

    local pq = io.popen(
        string.format(
            "%s -sSL --compressed --max-time 10 %s",
            curl_cmd, shell_quote(q_api)
        ),
        "r"
    )
    if not pq then return nil end
    local jq = pq:read("*a")
    pq:close()
    if not jq or #jq == 0 then return nil end

    local q_title = parse_json_value_after(jq, "title")
    local q_body = parse_json_value_after(jq, "body")
    if not q_title or not q_body then return nil end
    local q_score = jq:match("\"score\":%s*(%-?%d+)") or "0"
    local q_author = parse_json_value_after(jq, "display_name") or "Anonymous"

    local pa = io.popen(
        string.format(
            "%s -sSL --compressed --max-time 10 %s",
            curl_cmd, shell_quote(a_api)
        ),
        "r"
    )
    local ja = pa and pa:read("*a") or ""
    if pa then pa:close() end

    local buf = {}
    table.insert(
        buf,
        "<!DOCTYPE html><html><head><title>"
            .. q_title:gsub("<", "&lt;"):gsub(">", "&gt;")
            .. " - Stack Overflow</title></head><body>"
    )
    table.insert(
        buf, "<h1>" .. q_title:gsub("<", "&lt;"):gsub(">", "&gt;") .. "</h1>"
    )
    table.insert(
        buf,
        string.format(
            "<p><b>Asked by %s</b> | <b>Score: +%s</b> | <i>(Retrieved via Stack Exchange API)</i></p><hr>",
            q_author:gsub("<", "&lt;"):gsub(">", "&gt;"),
            q_score
        )
    )
    table.insert(buf, q_body)
    table.insert(buf, "<hr><h2>Answers</h2>")

    if ja and #ja > 0 then
        local pos = 1
        local ans_count = 0
        while pos <= #ja do
            local a_body, next_pos = parse_json_value_after(ja, "body", pos)
            if not a_body then break end
            local a_chunk = ja:sub(pos, next_pos or #ja)
            local a_score = a_chunk:match("\"score\":%s*(%-?%d+)") or "0"
            local is_accepted = a_chunk:find("\"is_accepted\":%s*true") ~= nil
            local a_author = parse_json_value_after(a_chunk, "display_name")
                or "User"
            ans_count = ans_count + 1
            local accepted_badge = is_accepted and " <b>[✔ ACCEPTED]</b>" or ""
            table.insert(
                buf,
                string.format(
                    "<hr><h3>Answer %d (Score: +%s by %s)%s</h3>",
                    ans_count, a_score,
                    a_author:gsub("<", "&lt;"):gsub(">", "&gt;"),
                    accepted_badge
                )
            )
            table.insert(buf, a_body)
            pos = next_pos + 1
        end
        if ans_count == 0 then
            table.insert(buf, "<p><i>No answers recorded.</i></p>")
        end
    end
    table.insert(
        buf,
        "<hr><p><a href=\"about:home\">Home</a> | <a href=\"" .. url
            .. "\">Open Original URL (gx)</a></p></body></html>"
    )
    return table.concat(buf, "\n")
end

M.is_cloudflare_challenge = is_cloudflare_challenge
M.is_reddit_block = is_reddit_block
M.parse_json_value_after = parse_json_value_after
M.fetch_stackexchange_question = fetch_stackexchange_question

local function fetch_url(url, insecure)
    if url == "about:home" or url == "about:blank" then
        return M.get_home_page_html(), 200, "text/html"
    elseif url == "about:help" then
        return M.get_help_page_html(), 200, "text/html"
    elseif url == "about:bookmarks" then
        return M.get_bookmarks_page_html(), 200, "text/html"
    elseif url == "about:history" then
        return M.get_history_page_html(), 200, "text/html"
    elseif url == "about:links" then
        return M.get_home_page_html(), 200, "text/html"
    end

    if url:match("^file://")
        or url:match("^[A-Za-z]:[\\/]")
        or (is_windows and url:match("^[A-Za-z]:"))
        or url:match("^/[^/]")
            or url:match("^%.[\\/]")
            or url:match("^%.%.[\\/]") then
        local filepath = url:gsub("^file:///?", "")
        if is_windows and filepath:match("^/[A-Za-z]:") then
            filepath = filepath:sub(2)
        end
        local f = io.open(filepath, "rb")
        if not f then
            return string.format(
                "<html><body><h1>404 Not Found</h1><p>Cannot open local file: %s</p></body></html>",
                filepath
            ), 404, "text/html"
        end
        local content = f:read("*a")
        f:close()
        return content, 200, "text/html"
    end

    local local_file_test = io.open(url, "rb")
    if local_file_test then
        local content = local_file_test:read("*a")
        local_file_test:close()
        return content, 200, "text/html"
    end

    local curl_cmd = is_windows and "curl.exe" or "curl"
    local user_agent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
    local tmp_dir = os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
    local cookie_file = tmp_dir:gsub("\\", "/") .. "/weblite_cookies.txt"
    local error_file = tmp_dir:gsub("\\", "/") .. "/weblite_curl_error.txt"
    local header_file = tmp_dir:gsub("\\", "/") .. "/weblite_curl_headers.txt"
    local insecure_opt = insecure and " -k" or ""
    local cmd = string.format(
        "%s -sSL%s --compressed --connect-timeout 10 --max-time 15 -D %s -b %s -c %s -H %s -H %s -H %s -H %s -H %s -H %s -H %s -A %s %s 2>%s",
        curl_cmd, insecure_opt, shell_quote(header_file),
        shell_quote(cookie_file), shell_quote(cookie_file),
        shell_quote("Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8"),
        shell_quote("Accept-Language: en-US,en;q=0.9,zh-CN;q=0.8,zh;q=0.7"),
        shell_quote("Sec-Fetch-Dest: document"),
        shell_quote("Sec-Fetch-Mode: navigate"),
        shell_quote("Sec-Fetch-Site: none"),
        shell_quote("Sec-Fetch-User: ?1"),
        shell_quote("Upgrade-Insecure-Requests: 1"),
        shell_quote(user_agent), shell_quote(url), shell_quote(error_file))

    local pipe = io.popen(cmd, is_windows and "rb" or "r")
    if not pipe then
        return "<html><body><h1>Network Error</h1><p>Failed to execute network request.</p></body></html>",
            500, "text/html"
    end

    local body = pipe:read("*a")
    local close_ok, close_reason, close_code = pipe:close()
    local request_failed = close_ok ~= true
        or (close_reason == "exit" and close_code ~= 0)
    local error_handle = io.open(error_file, "rb")
    local error_text = error_handle and error_handle:read("*a") or ""
    if error_handle then error_handle:close() end
    local header_handle = io.open(header_file, "rb")
    local headers = header_handle and header_handle:read("*a") or ""
    if header_handle then header_handle:close() end
    os.remove(error_file)
    os.remove(header_file)
    local content_type = headers:match("[Cc]ontent%-[Tt]ype:%s*([^;\r\n]+)")
        or "text/html"
    local final_url = headers:match("[Ll]ocation:%s*([^\r\n]+)") or url
    local http_status = get_http_status(headers)
    if M.debug then
        io.stderr:write(
            string.format(
                "[weblite] %s -> %s (%d, %s)%s\n",
                url, final_url, http_status, content_type,
                insecure and " [insecure]" or ""
            )
        )
        if error_text ~= "" then
            io.stderr:write("[weblite] curl: " .. error_text)
        end
    end

    if is_cloudflare_challenge(headers, body) then
        local so_html = fetch_stackexchange_question(url)
        if so_html then
            return so_html, 200, "text/html", false, final_url
        end
        local challenge_html = string.format([[
<!DOCTYPE html><html><head><title>Cloudflare verification required</title></head><body>
<h1>Cloudflare verification required</h1>
<p>Stack Overflow or this website returned a browser-verification challenge (HTTP %d).</p>
<p>weblite uses curl and cannot execute the JavaScript challenge.</p>
<p><b>--insecure will not bypass this protection.</b></p>
<p>Press <b>gx</b> or use the URL below in a normal browser to complete verification:</p>
<p><a href="%s">%s</a></p>
<p>For Stack Overflow questions, try the Stack Exchange API or open the page in a normal browser.</p>
</body></html>]], http_status, url, url)
        return challenge_html, http_status, "text/html", false, final_url
    end

    if is_reddit_block(headers, body, url) and not insecure then
        local retry_body, retry_code, retry_type, _,
            retry_url = fetch_url(url, true)
        if not is_reddit_block("", retry_body, retry_url or url)
            and retry_code ~= 502 then
            return retry_body, retry_code, retry_type, true, retry_url or url
        end
    end

    -- Auto-solve Reddit client challenge if encountered
    if body and body:find('name="jsc_token"') then
        local token = body:match('name="jsc_token"%s+value="([^"]+)"')
        local seed = body:match('%("([0-9a-fA-F]+)"%)')
        if token and seed then
            local delim = url:find("%?") and "&" or "?"
            local solve_url = string.format(
                "%s%ssolution=%s&js_challenge=1&jsc_token=%s",
                url, delim, seed .. seed, token
            )
            local solve_cmd = string.format(
                "%s -sSL --max-time 15 -b %s -c %s -A %s %s",
                curl_cmd, shell_quote(cookie_file), shell_quote(cookie_file),
                shell_quote(user_agent), shell_quote(solve_url)
            )
            local p2 = io.popen(solve_cmd, is_windows and "rb" or "r")
            if p2 then
                local solved_body = p2:read("*a")
                p2:close()
                if solved_body and #solved_body > 0 then
                    body = solved_body
                end
            end
        end
    end

    if (request_failed or not body or #body == 0)
        and url:match("^https://")
        and not insecure then
        local fallback_body, fallback_code, fallback_type = fetch_url(url, true)
        if fallback_code ~= 502 then
            return fallback_body, fallback_code, fallback_type, true
        end
    end

    if request_failed or not body or #body == 0 then
        local detail = error_text ~= ""
            and string.format(
                "<p>%s</p>", error_text:gsub("<", "&lt;"):gsub(">", "&gt;")
            )
            or ""
        return string.format(
            "<html><body><h1>Connection Failed</h1><p>Could not connect to: %s</p>%s<p>Please check your internet connection or URL.</p></body></html>",
            url, detail
        ), 502, "text/html"
    end

    if is_reddit_block(headers, body, url) then
        local blocked_html = string.format([[
<!DOCTYPE html><html><head><title>Reddit blocked this request</title></head><body>
<h1>Reddit blocked this request</h1>
<p>Reddit returned HTTP %d for:</p>
<p><a href="%s">%s</a></p>
<p>The site may be blocking this office, proxy, or IP address. <b>--insecure only changes certificate verification and cannot bypass Reddit blocking.</b></p>
<p>Try opening the link with <b>gx</b>, using a different network, or visiting a specific subreddit URL.</p>
</body></html>]], http_status, url, url)
        return blocked_html, http_status, "text/html", false, final_url
    end

    return body, http_status, content_type, false, final_url
end

M.fetch_url = fetch_url
M.get_content_type = function(content_type)
    local value = (content_type or ""):lower():match("^%s*([^;]+)") or ""
    return value:match("^%s*(.-)%s*$") or ""
end

-- =============================================================================
-- 6. Built-in Pages & Bookmarks Management
-- =============================================================================
local function open_in_external_browser(url)
    if not url or url == "" then return false end
    if is_windows then
        os.execute(string.format('start "" %s', shell_quote(url)))
        return true
    else
        local quoted = shell_quote(url)
        os.execute(
            string.format(
                'xdg-open %s 2>/dev/null || open %s 2>/dev/null &',
                quoted, quoted
            )
        )
        return true
    end
end

local function image_cache_dir()
    local dir = (
        os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
    ):gsub("\\", "/")
        .. "/weblite_images"
    if is_windows then
        os.execute(
            string.format('if not exist "%s" mkdir "%s" >NUL 2>NUL', dir, dir)
        )
    else
        os.execute(string.format('mkdir -p "%s" 2>/dev/null', dir))
    end
    return dir
end

local function image_cache_key(url)
    local hash = 5381
    for i = 1, #url do
        hash = (hash * 33 + string.byte(url, i)) % 2147483647
    end
    return string.format("%08x", hash)
end

local function is_image_url(url)
    if not url or url == "" then return false end
    local path = url:lower():match("^[^?#]+") or ""
    return path:match("%.avif$") or path:match("%.bmp$") or path:match("%.gif$")
        or path:match("%.jpe?g$")
            or path:match("%.png$")
            or path:match("%.svg$")
        or path:match("%.webp$") or path:match("%.ppm$") or path:match("%.ico$")
        or path:match("%.tiff?$") ~= nil
end

local function reddit_original_image_url(url)
    if not url then return nil end
    local path = url:match("^https://preview%.redd%.it/([^?]+)")
    if not path then return nil end
    -- If path has slug like "post-title-v0-x8ftn8rtp7qh1.jpeg", strip slug to
    -- "x8ftn8rtp7qh1.jpeg"
    local slug_id, slug_ext = path:match("%-v0%-([%w]+)%.([%w]+)$")
    if slug_id and slug_ext then
        return "https://i.redd.it/" .. slug_id .. "." .. slug_ext
    end
    return "https://i.redd.it/" .. path
end

local function find_image_renderer()
    local candidates = is_windows and {
        { name = "chafa", command = "where chafa >NUL 2>NUL" },
        { name = "viu", command = "where viu >NUL 2>NUL" },
    } or {
        { name = "chafa", command = "command -v chafa >/dev/null 2>&1" },
        { name = "viu", command = "command -v viu >/dev/null 2>&1" },
    }
    for _, candidate in ipairs(candidates) do
        local p = io.popen(candidate.command, "r")
        if p then
            local ok = p:close()
            if ok then return candidate.name end
        end
    end
    return nil
end

local function detect_graphics_format()
    local term = (os.getenv("TERM") or ""):lower()
    local prog = (os.getenv("TERM_PROGRAM") or ""):lower()
    if os.getenv("KITTY_WINDOW_ID")
        or term:find("kitty")
        or prog:find("ghostty") then
        return "kitty"
    elseif prog:find("wezterm") or term:find("foot") or term:find("mlterm") then
        return "sixels"
    elseif prog:find("iterm") then
        return "iterm"
    end
    return "symbols"
end

M.detect_graphics_format = detect_graphics_format

local function image_download_message(status, url)
    if status == 403 then
        return string.format(
            "Image server returned HTTP 403 Forbidden for %s. It may require a page referrer, block this network, or deny hotlinking; try gx or open the image URL directly.",
            url
        )
    end
    return string.format(
        "Could not download image (HTTP %s): %s",
        status and tostring(status) or "request failed",
        url
    )
end

local function image_error_html(url, message)
    return string.format([[
<!DOCTYPE html><html><head><title>Image unavailable</title></head><body>
<h1>Image unavailable</h1>
<p>%s</p>
<p><a href="%s">%s</a></p>
<p>Try <b>gx</b> to open the image in an external browser or image viewer.</p>
</body></html>]], message, url, url)
end

local function build_image_overlay(output, url, max_width, max_height)
    local box_width = math.min(math.max(30, max_width - 4), 100)
    local inner_width = box_width - 4
    local image_lines = {}
    for line in (output .. "\n"):gmatch("(.-)\n") do
        table.insert(image_lines, truncate(line, inner_width))
    end
    local max_image_lines = math.max(1, max_height - 6)
    while #image_lines > max_image_lines do
        table.remove(image_lines)
    end
    local rows = {
        "Image Preview",
        truncate(url, inner_width),
        ""
    }
    for _, line in ipairs(image_lines) do table.insert(rows, line) end
    table.insert(rows, "")
    table.insert(rows, "Press any key to close")
    local box_height = math.min(max_height - 2, #rows + 2)
    local top = math.max(1, math.floor((max_height - box_height) / 2) + 1)
    local left = math.max(1, math.floor((max_width - box_width) / 2) + 1)
    return rows, top, left, box_width, box_height
end

local function wait_for_key()
    local key
    repeat
        key = read_key(1000)
    until key
    return key
end

local function download_image(url, path, referer, insecure)
    local tmp_dir = os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
    local suffix = image_cache_key(url)
    local error_file = tmp_dir:gsub("\\", "/") .. "/weblite_image_error_"
        .. suffix .. ".txt"
    local curl_cmd = is_windows and "curl.exe" or "curl"
    local user_agent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
    local insecure_opt = insecure and " -k" or ""
    local ref = referer
    if (not ref or ref == "") and url:find("redd%.it") then
        ref = "https://www.reddit.com/"
    end
    local referer_opt = ref
        and ref ~= ""
        and string.format(" -e %s", shell_quote(ref))
        or ""
    local command = string.format(
        "%s -sSL%s --connect-timeout 10 --max-time 20 -A %s -H %s%s -o %s -w %%{http_code} %s 2>%s",
        curl_cmd, insecure_opt, shell_quote(user_agent),
        shell_quote("Accept: image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8"),
        referer_opt, shell_quote(path), shell_quote(url),
        shell_quote(error_file))
    local pipe = io.popen(command, "r")
    if not pipe then
        return false, nil
    end
    local status_text = pipe:read("*a") or ""
    local close_ok, close_reason, close_code = pipe:close()
    local status = tonumber(status_text:match("(%d%d%d)"))
    local failed = close_ok ~= true
        or (close_reason == "exit" and close_code ~= 0)
    if failed or not status or status >= 400 then
        os.remove(path)
        os.remove(error_file)
        return false, status
    end
    local downloaded = io.open(path, "rb")
    local has_content = false
    if downloaded then
        has_content = downloaded:seek("end") > 0
        downloaded:close()
    end
    if not has_content then
        os.remove(path)
        os.remove(error_file)
        return false, status
    end
    os.remove(error_file)
    return true, status
end

local function show_image_preview(url, max_width, max_height, referer, insecure)
    if not url or url == "" or url:match("^data:") then
        return false, "Image has no previewable URL."
    end
    local renderer = find_image_renderer()
    if not renderer then
        return false,
            "Install chafa or viu to preview images; use gx to open externally."
    end

    local path = nil
    local local_file = nil
    if url:match("^file://") then
        local_file = url:gsub("^file:///?", "")
        if is_windows and local_file:match("^/[A-Za-z]:") then
            local_file = local_file:sub(2)
        end
        local_file = local_file:gsub("/", is_windows and "\\" or "/")
    elseif not url:match("^https?://") then
        local_file = url
    end

    if local_file then
        local f = io.open(local_file, "rb")
        if f then
            f:close()
            path = local_file
        else
            return false, "Local image file not found: " .. local_file
        end
    end

    if not path then
        local image_urls = { url }
        local original_url = reddit_original_image_url(url)
        if original_url then
            image_urls = { original_url, url }
        end
        local ext = url:match("%.([%w]+)%?") or url:match("%.([%w]+)$") or "img"
        path = image_cache_dir() .. (is_windows and "\\" or "/")
            .. image_cache_key(url) .. "." .. ext:lower()
        local file = io.open(path, "rb")
        if file then
            file:close()
        else
            local partial_path = path .. ".part"
            os.remove(partial_path)
            local ok, status
            for _, image_url in ipairs(image_urls) do
                ok, status = download_image(
                    image_url, partial_path, referer, insecure
                )
                if not ok and not insecure and image_url:match("^https://") then
                    ok, status = download_image(
                        image_url, partial_path, referer, true
                    )
                end
                if ok then
                    os.remove(path)
                    local moved = os.rename(partial_path, path)
                    if moved then break end
                    ok = false
                    status = nil
                end
            end
            os.remove(partial_path)
            if not ok then
                return false, image_download_message(status, url)
            end
        end
    end
    local size = string.format(
        "%dx%d", math.max(20, max_width - 4), math.max(8, max_height - 8)
    )
    local gfx_fmt = detect_graphics_format()
    local render_cmd
    if renderer == "chafa" then
        if gfx_fmt == "symbols" then
            render_cmd = string.format(
                "chafa --format symbols --colors 256 --size %s %s",
                size, shell_quote(path)
            )
        else
            render_cmd = string.format(
                "chafa --format %s --size %s %s",
                gfx_fmt, size, shell_quote(path)
            )
        end
    else
        render_cmd = string.format(
            "viu -w %d %s", math.max(20, max_width - 4), shell_quote(path)
        )
    end
    local pipe = io.popen(render_cmd, "r")
    if not pipe then return false, "Failed to start image renderer." end
    local output = pipe:read("*a")
    local ok = pipe:close()
    if not ok or not output or #output == 0 then
        return false, "Image renderer returned no output."
    end
    if renderer == "chafa" and gfx_fmt ~= "symbols" then
        io.write("\27[2J\27[H\27[?25l")
        io.write(
            "\27[1;36m[Image Preview (" .. gfx_fmt:upper()
                .. " High-Res)]\27[0m " .. truncate(url, max_width - 35)
                .. "\n\n"
        )
        io.write(output)
        io.write("\n\n\27[1;33mPress any key to close...\27[0m")
        io.flush()
        wait_for_key()
        io.write("\27[2J\27[H\27[?25h")
        io.flush()
        return true
    end
    local rows, top, left, box_width, box_height = build_image_overlay(
        output, url, max_width, max_height
    )
    local border = "+" .. string.rep("-", box_width - 2) .. "+"
    io.write("\27[?25l")
    for row = 0, box_height - 1 do
        local content = rows[row] or ""
        content = truncate(content, box_width - 4)
        local padding = string.rep(
            " ", math.max(0, box_width - 4 - visual_len(content))
        )
        local line = row == 0 and border or (row == box_height - 1 and border
            or "| " .. content .. padding .. " |")
        io.write(string.format("\27[%d;%dH", top + row, left) .. line)
    end
    io.flush()
    wait_for_key()
    for row = 0, box_height - 1 do
        io.write(string.format("\27[%d;%dH\27[2K", top + row, left))
    end
    io.write("\27[?25h")
    io.flush()
    return true
end

M.find_image_renderer = find_image_renderer
M.show_image_preview = show_image_preview
M.image_download_message = image_download_message
M.is_image_url = is_image_url
M.image_error_html = image_error_html
M.reddit_original_image_url = reddit_original_image_url
M.build_image_overlay = build_image_overlay

local function get_bookmarks_file_path()
    local home = os.getenv("USERPROFILE")
        or os.getenv("HOME")
        or os.getenv("TEMP")
        or "."
    return home:gsub("\\", "/") .. "/.weblite_bookmarks.txt"
end

local function load_bookmarks()
    local path = get_bookmarks_file_path()
    local f = io.open(path, "r")
    local bookmarks = {}
    if not f then return bookmarks end
    for line in f:lines() do
        line = line:match("^%s*(.-)%s*$")
        if #line > 0 and not line:match("^#") then
            local u, t = line:match("^(%S+)\t+(.*)$")
            if not u then
                u, t = line:match("^(%S+)%s+(.*)$")
            end
            if u then
                table.insert(
                    bookmarks, { url = u, title = (t and #t > 0) and t or u }
                )
            else
                table.insert(bookmarks, { url = line, title = line })
            end
        end
    end
    f:close()
    return bookmarks
end

local function save_bookmarks(bookmarks)
    local path = get_bookmarks_file_path()
    local f, err = io.open(path, "w")
    if not f then return false, err end
    for _, b in ipairs(bookmarks) do
        f:write(string.format("%s\t%s\n", b.url, b.title or b.url))
    end
    f:close()
    return true
end

local function add_bookmark(url, title)
    if not url or url == "" then return false end
    url = url:gsub("[\t\r\n]", "")
    title = (title or url):gsub("[\t\r\n]", " ")
    local bms = load_bookmarks()
    for _, b in ipairs(bms) do
        if b.url == url then
            b.title = title
            save_bookmarks(bms)
            return true, "updated"
        end
    end
    table.insert(bms, { url = url, title = title })
    save_bookmarks(bms)
    return true, "added"
end

local function remove_bookmark(url)
    if not url or url == "" then return false end
    local bms = load_bookmarks()
    local new_bms = {}
    local removed = false
    for _, b in ipairs(bms) do
        if b.url == url then
            removed = true
        else
            table.insert(new_bms, b)
        end
    end
    if removed then
        save_bookmarks(new_bms)
    end
    return removed
end

local function get_bookmarks_page_html()
    local bms = load_bookmarks()
    local buf = {}
    table.insert(
        buf,
        "<!DOCTYPE html><html><head><title>weblite: Bookmarks</title></head><body>"
    )
    table.insert(buf, "<h1>Bookmarks / 我的书签</h1>")
    table.insert(
        buf,
        "<p>Saved pages from your browsing sessions. Press <b>m</b> on any page to bookmark it!</p><hr>"
    )
    if #bms == 0 then
        table.insert(
            buf,
            "<p><i>No bookmarks saved yet. Press <b>m</b> while viewing any page to bookmark it, or type <b>:mark</b>!</i></p>"
        )
    else
        table.insert(buf, "<table>")
        table.insert(buf, "<tr><th>#</th><th>Title</th><th>URL</th></tr>")
        for i, b in ipairs(bms) do
            local safe_title = b.title:gsub("<", "&lt;"):gsub(">", "&gt;")
            local safe_url = b.url:gsub("<", "&lt;"):gsub(">", "&gt;")
            table.insert(
                buf,
                string.format(
                    "<tr><td>%d</td><td><a href=\"%s\"><b>%s</b></a></td><td>%s</td></tr>",
                    i, b.url, safe_title, safe_url
                )
            )
        end
        table.insert(buf, "</table>")
    end
    table.insert(
        buf,
        "<hr><p><a href=\"about:home\">Back to Home</a> | <a href=\"about:help\">Help & Keybindings</a></p>"
    )
    table.insert(buf, "</body></html>")
    return table.concat(buf, "\n")
end

local function get_history_file_path()
    local home = os.getenv("USERPROFILE")
        or os.getenv("HOME")
        or os.getenv("TEMP")
        or "."
    return home:gsub("\\", "/") .. "/.weblite_history.txt"
end

local function load_history(limit, custom_path)
    limit = limit or 100
    local path = custom_path or get_history_file_path()
    local f = io.open(path, "r")
    local history = {}
    if not f then return history end
    local all = {}
    for line in f:lines() do
        line = line:match("^%s*(.-)%s*$")
        if #line > 0 and not line:match("^#") then
            local u, t, ts = line:match("^(%S+)\t+([^\t]+)\t*(.*)$")
            if not u then
                u, t = line:match("^(%S+)\t+(.*)$")
            end
            if u then
                table.insert(
                    all,
                    {
                        url = u,
                        title = (t and #t > 0) and t or u,
                        time = ts or ""
                    }
                )
            end
        end
    end
    f:close()
    for i = #all, math.max(1, #all - limit + 1), -1 do
        table.insert(history, all[i])
    end
    return history
end

local function add_history_entry(url, title, custom_path)
    if not url or url == "" or url:match("^about:") then return false end
    title = title or url
    local path = custom_path or get_history_file_path()
    local existing = load_history(1, path)
    if existing[1] and existing[1].url == url then
        return true, "duplicate"
    end
    local f, err = io.open(path, "a")
    if not f then return false, err end
    local ts = os.date("%Y-%m-%d %H:%M")
    f:write(string.format("%s\t%s\t%s\n", url, title:gsub("[\t\r\n]", " "), ts))
    f:close()
    return true
end

local function get_history_page_html(custom_path)
    local hist = load_history(50, custom_path)
    local buf = {}
    table.insert(
        buf,
        "<!DOCTYPE html><html><head><title>weblite: Browsing History</title></head><body>"
    )
    table.insert(buf, "<h1>Browsing History / 浏览历史</h1>")
    table.insert(
        buf,
        "<p>Recent sites and pages visited in weblite. Press link numbers or <b>f</b> to open any past page!</p><hr>"
    )
    if #hist == 0 then
        table.insert(
            buf,
            "<p><i>No browsing history recorded yet. As you visit websites, they will appear here!</i></p>"
        )
    else
        table.insert(buf, "<table>")
        table.insert(
            buf, "<tr><th>#</th><th>Visited</th><th>Title</th><th>URL</th></tr>"
        )
        for i, h in ipairs(hist) do
            local safe_title = h.title:gsub("<", "&lt;"):gsub(">", "&gt;")
            local safe_url = h.url:gsub("<", "&lt;"):gsub(">", "&gt;")
            local safe_time = (h.time and #h.time > 0) and h.time or "recently"
            table.insert(
                buf,
                string.format(
                    "<tr><td>%d</td><td>%s</td><td><a href=\"%s\"><b>%s</b></a></td><td>%s</td></tr>",
                    i, safe_time, h.url, safe_title, safe_url
                )
            )
        end
        table.insert(buf, "</table>")
    end
    table.insert(
        buf,
        "<hr><p><a href=\"about:home\">Back to Home</a> | <a href=\"about:bookmarks\">Bookmarks</a> | <a href=\"about:help\">Help</a></p>"
    )
    table.insert(buf, "</body></html>")
    return table.concat(buf, "\n")
end

M.open_in_external_browser = open_in_external_browser
M.get_bookmarks_file_path  = get_bookmarks_file_path
M.load_bookmarks           = load_bookmarks
M.save_bookmarks           = save_bookmarks
M.add_bookmark             = add_bookmark
M.remove_bookmark          = remove_bookmark
M.get_bookmarks_page_html  = get_bookmarks_page_html
M.get_history_file_path    = get_history_file_path
M.load_history             = load_history
M.add_history_entry        = add_history_entry
M.get_history_page_html    = get_history_page_html

function M.get_home_page_html()
    return [=[
<!DOCTYPE html>
<html>
<head><title>weblite: Modern Terminal Browser</title></head>
<body>
<h1>weblite</h1>
<h3>A Fast, Vim-Driven Terminal Web Browser for LuaJIT FFI</h3>
<p>Welcome to <b>weblite</b>! Browse the web with pure Vim efficiency, zero bloat, and lightning speed.</p>
<hr>
<h2>Quick Bookmarks / 热门书签</h2>
<ul>
  <li><a href="about:bookmarks">My Bookmarks / 我的书签</a> - Your saved bookmarks list</li>
  <li><a href="about:history">Browsing History / 浏览历史</a> - Recent visited sites trail</li>
  <li><a href="https://news.ycombinator.com">Hacker News</a> - Tech, startups, and programming discussions</li>
  <li><a href="https://lobste.rs">Lobsters</a> - Computing-focused community and discussions</li>
  <li><a href="https://arstechnica.com">Ars Technica</a> - Technology news and analysis</li>
  <li><a href="https://www.theverge.com">The Verge</a> - Technology and culture news</li>
  <li><a href="https://www.xda-developers.com">XDA Developers</a> - Android, Linux, and device guides</li>
  <li><a href="https://www.androidauthority.com">Android Authority</a> - Android news, reviews, and how-tos</li>
  <li><a href="https://www.phoronix.com">Phoronix</a> - Linux and open-source technology news</li>
  <li><a href="https://lwn.net">Linux Weekly News</a> - Linux kernel and free software news</li>
  <li><a href="https://slashdot.org">Slashdot</a> - Technology news and community discussion</li>
  <li><a href="https://distrowatch.com">DistroWatch</a> - Linux distribution news and rankings</li>
  <li><a href="https://en.wikipedia.org">Wikipedia</a> - Free encyclopedia and reference articles</li>
  <li><a href="https://www.gutenberg.org">Project Gutenberg</a> - Free public-domain ebooks</li>
  <li><a href="https://stackoverflow.com">Stack Overflow</a> - Programming questions and answers</li>
  <li><a href="https://stackexchange.com">Stack Exchange</a> - Community question-and-answer sites</li>
  <li><a href="https://developer.mozilla.org">MDN Web Docs</a> - Web platform documentation</li>
  <li><a href="https://docs.python.org">Python Documentation</a> - Official Python language documentation</li>
  <li><a href="https://github.com/trending">GitHub Trending</a> - Today's trending open-source repositories</li>
  <li><a href="https://huaren.us">Huaren.us</a> - Chinese-language community forums</li>
  <li><a href="https://www.wenxuecity.com">Wenxuecity</a> - Chinese-language news and community forums</li>
  <li><a href="https://bbsland.com">BBSland</a> - Chinese-language discussion forums</li>
  <li><a href="https://www.reddit.com/r/programming">Reddit Programming</a> - News, articles, and discussions for software developers</li>
  <li><a href="https://luajit.org">LuaJIT Official Site</a> - Just-In-Time Compiler for Lua</li>
  <li><a href="https://luajit.org/ext_ffi.html">LuaJIT FFI Library</a> - Direct C calls and performance bindings</li>
  <li><a href="https://zh.wikipedia.org">中文维基百科</a> - 自由的百科全书</li>
  <li><a href="https://v2ex.com">V2EX</a> - 创意工作者社区</li>
  <li><a href="https://lite.duckduckgo.com/lite">DuckDuckGo Lite</a> - Clean, distraction-free search engine</li>
  <li><a href="about:help">Browser Help &amp; Vim Keybindings</a> - Complete command guide</li>
</ul>
<hr>
<h2>Essential Vim Navigation Keys</h2>
<table>
  <tr><th>Key</th><th>Action</th><th>Description</th></tr>
  <tr><td><b>j / k</b></td><td>Scroll 1 line</td><td>Move viewport down / up (supports counts, e.g. 5j)</td></tr>
  <tr><td><b>d / u</b></td><td>Half-page scroll</td><td>Standard Vim Ctrl-d / Ctrl-u</td></tr>
  <tr><td><b>} / {</b></td><td>Next / Prev Heading</td><td>Jump directly to next / previous section heading (also ]] / [[)</td></tr>
  <tr><td><b>gg / G</b></td><td>Top / Bottom</td><td>Jump directly to beginning or end of page</td></tr>
  <tr><td><b>zz</b></td><td>Center View</td><td>Center focused link or reading position vertically</td></tr>
  <tr><td><b>f</b></td><td><b>Follow Link Hint</b></td><td>Overlays letters [A], [B] on links; press key to open!</td></tr>
  <tr><td><b>Tab / Enter</b></td><td>Link Focus</td><td>Cycle between links and press Enter to follow</td></tr>
  <tr><td><b>&lt;N&gt; Enter / :&lt;N&gt;</b></td><td>Link Jump</td><td>Directly follow link by number ID (e.g. 5 Enter or :5)</td></tr>
  <tr><td><b>yl / yf</b></td><td>Yank Link</td><td>Copy focused link URL (yl) or hint link (yf) to clipboard</td></tr>
  <tr><td><b>yy</b></td><td>Yank Page URL</td><td>Copy current website address to system clipboard</td></tr>
  <tr><td><b>gx</b></td><td>GUI Browser</td><td>Open current page, focused link, or image in system browser</td></tr>
  <tr><td><b>gi / :images</b></td><td>Image Preview</td><td>Render the focused image with chafa or viu</td></tr>
  <tr><td><b>gr / :reader</b></td><td>Reader Mode</td><td>Toggle distraction-free article reader view</td></tr>
  <tr><td><b>m / :mark</b></td><td>Bookmark Page</td><td>Save current page to ~/.weblite_bookmarks.txt</td></tr>
  <tr><td><b>gb / :b</b></td><td>Bookmarks Page</td><td>Open your saved bookmarks list (about:bookmarks)</td></tr>
  <tr><td><b>gH / :history</b></td><td>History Page</td><td>Open your session browsing history (about:history)</td></tr>
  <tr><td><b>gl / :links</b></td><td>Links Page</td><td>Show every link extracted from the current page</td></tr>
  <tr><td><b>:toc</b></td><td>Table of Contents</td><td>View outline of all document headings</td></tr>
  <tr><td><b>o / O</b></td><td><b>Open URL / Search</b></td><td>Open the Omnibox prompt to enter website or search query</td></tr>
  <tr><td><b>H / L</b></td><td>History Back / Fwd</td><td>Navigate back and forward in browsing history (instant cache)</td></tr>
  <tr><td><b>s</b></td><td><b>Search Panel</b></td><td>Open is-fast-style split panel: type query → results list + live preview → Enter to open</td></tr>
  <tr><td><b>/</b></td><td>Search in Page</td><td>Search text (press 'n' for next, 'N' for previous)</td></tr>
  <tr><td><b>:w &lt;file&gt;</b></td><td>Export Page</td><td>Save rendered text (or raw HTML if .html) to local file</td></tr>
  <tr><td><b>:</b></td><td>Command Mode</td><td>Type :open, :back, :forward, :links, :reload, :reader, :toc, :help, or :q</td></tr>
  <tr><td><b>q</b></td><td>Quit</td><td>Exit weblite</td></tr>
</table>
<hr>
<p><i>Tip: Press 'o' right now to enter any URL or search terms!</i></p>
</body>
</html>
]=]
end

function M.get_help_page_html()
    return [=[
<!DOCTYPE html>
<html>
<head><title>weblite: Help & Keybindings</title></head>
<body>
<h1>weblite Help Manual</h1>
<p><b>weblite</b> is a minimalist, keyboard-centric web browser designed for terminal lovers.</p>
<hr>
<h2>1. Navigation & Scrolling (Vim Mode)</h2>
<ul>
  <li><b>j</b> or <b>↓</b>: Scroll down 1 line (can prefix with number, e.g. 5j)</li>
  <li><b>k</b> or <b>↑</b>: Scroll up 1 line</li>
  <li><b>d</b>: Scroll down half a page</li>
  <li><b>u</b>: Scroll up half a page</li>
  <li><b>Ctrl-f</b> or <b>Space</b> or <b>PageDown</b>: Scroll down full page</li>
  <li><b>Ctrl-b</b> or <b>PageUp</b>: Scroll up full page</li>
  <li><b>}</b> or <b>]]</b>: Jump directly to the next section heading (&lt;h1&gt; - &lt;h6&gt;)</li>
  <li><b>{</b> or <b>[[</b>: Jump directly to the previous section heading</li>
  <li><b>gg</b>: Jump to the very top of document</li>
  <li><b>G</b>: Jump to the very bottom of document</li>
  <li><b>zz</b>: Center viewport vertically around current focused link or reading line</li>
  <li><b>gh</b>: <b>Go Home</b> (jump directly to about:home)</li>
</ul>
<h2>2. Links, Hints & Media Inspection</h2>
<ul>
  <li><b>f</b>: Activate <b>Vimium Hint Mode</b>. Visible links are assigned badges [A], [B], [C]... Type the letter to navigate!</li>
  <li><b>Tab</b> or <b>]</b>: Highlight and scroll to next hyperlink or image on page</li>
  <li><b>Shift-Tab</b> or <b>[</b>: Highlight and scroll to previous hyperlink or image on page</li>
  <li><b>Enter</b>: Open the currently highlighted link</li>
  <li><b>&lt;number&gt; Enter</b> or <b>:&lt;number&gt;</b>: Jump directly to hyperlink by ID number</li>
  <li><b>yl</b>: Copy (yank) the currently focused hyperlink URL to system clipboard</li>
  <li><b>yf</b>: Yank Hint mode: overlay badges on links, press letter to copy that link URL to clipboard</li>
  <li><b>gx</b>: Open the focused hyperlink (or image) in your system GUI browser / image viewer</li>
  <li><b>gi</b> or <b>:images</b>: Preview the focused image with chafa or viu; images remain available via gx</li>
  <li><b>[IMG: alt]</b>: Images on page are preserved as interactive links with [IMG: alt] badges</li>
</ul>
<h2>3. Reader Mode & Document Outline</h2>
<ul>
  <li><b>gr</b> or <b>:reader</b>: Toggle distraction-free <b>Reader Mode</b> (strips sidebars, navbars, headers)</li>
  <li><b>:toc</b>: Display document Table of Contents with all section headings</li>
</ul>
<h2>4. URL Input & Omnibox</h2>
<ul>
  <li><b>o</b>: Open URL input bar. Type domain (e.g. news.ycombinator.com) or search query</li>
  <li><b>O</b>: Open URL input bar pre-filled with current address</li>
  <li><b>↑ / ↓</b>: Cycle through previously visited URL history</li>
  <li><b>Ctrl-U</b>: Clear the input line</li>
  <li><b>Ctrl-W</b>: Delete the previous word</li>
  <li><b>Esc</b>: Cancel input and return to Normal mode</li>
</ul>
<h2>5. Page Search</h2>
<ul>
  <li><b>/</b>: Prompt for search string. Matches are highlighted in yellow and centered</li>
  <li><b>n</b>: Jump to next occurrence (vertically centered with context)</li>
  <li><b>N</b>: Jump to previous occurrence (vertically centered with context)</li>
  <li><b>Esc</b>: Clear search highlights</li>
</ul>
<h2>6. Bookmarks, History & Local Export</h2>
<ul>
  <li><b>m</b> or <b>:mark [title]</b>: Bookmark current page to ~/.weblite_bookmarks.txt</li>
  <li><b>gb</b> or <b>:b</b> or <b>:bookmarks</b>: Open your Bookmarks page (about:bookmarks)</li>
  <li><b>gH</b> or <b>:history</b>: Open your full Browsing History page (about:history)</li>
  <li><b>gl</b> or <b>:links</b>: List all links extracted from the current page</li>
  <li><b>:w &lt;filename&gt;</b>: Export rendered document lines (or raw HTML if .html) to local file</li>
</ul>
<h2>7. Browser Commands & History</h2>
<ul>
  <li><b>H</b>: Go Back in history (instant 0ms page cache with scroll memory)</li>
  <li><b>L</b>: Go Forward in history (instant 0ms page cache with scroll memory)</li>
  <li><b>r</b> or <b>R</b>: Reload current page (refetches fresh from network)</li>
  <li><b>yy</b>: Copy (yank) current page address to clipboard</li>
  <li><b>:open &lt;url&gt;</b>: Navigate to URL</li>
  <li><b>:back</b> / <b>:forward</b>: Navigate browser history</li>
  <li><b>:help</b>: Display this help page</li>
  <li><b>:q</b>: Quit weblite</li>
</ul>
<p><a href="about:home">Back to Home Page</a> | <a href="about:bookmarks">Bookmarks</a> | <a href="about:history">History</a></p>
</body>
</html>
]=]
end

-- =============================================================================
-- 7. HTML Reflow & Layout Engine
-- =============================================================================
local function is_cjk_closing_punct(s)
    return s == "，"
        or s == "。"
        or s == "！"
        or s == "？"
        or s == "；"
        or s == "："
        or s == "、"
        or s == "）"
        or s == "》"
        or s == "”"
        or s == "’"
        or s == "】"
        or s == "』"
        or s == "・"
end

local function word_wrap(text, max_width, first_prefix, rest_prefix)
    first_prefix = first_prefix or ""
    rest_prefix = rest_prefix or first_prefix

    -- Tokenize into words (English sequences) and individual CJK characters
    local tokens = {}
    local i = 1
    local n = #text
    local had_space = false

    while i <= n do
        local b = string.byte(text, i)
        if b <= 32 then
            had_space = true
            i = i + 1
        elseif b < 128 then
            local j = i
            while j <= n
                and string.byte(text, j) > 32
                and string.byte(text, j) < 128 do
                j = j + 1
            end
            local tok_text = text:sub(i, j - 1)
            table.insert(
                tokens,
                {
                    text = tok_text,
                    width = j - i,
                    is_cjk = false,
                    pre_space = had_space
                }
            )
            had_space = false
            i = j
        else
            local step = (b >= 240) and 4 or ((b >= 224) and 3 or 2)
            local ch = text:sub(i, i + step - 1)
            local w = (step >= 3) and 2 or 1
            if is_cjk_closing_punct(ch) and #tokens > 0 then
                tokens[#tokens].text = tokens[#tokens].text .. ch
                tokens[#tokens].width = tokens[#tokens].width + w
            else
                table.insert(
                    tokens,
                    {
                        text = ch,
                        width = w,
                        is_cjk = true,
                        pre_space = had_space
                    }
                )
            end
            had_space = false
            i = i + step
        end
    end

    if #tokens == 0 then return { first_prefix } end

    local lines = {}
    local cur_line = first_prefix .. tokens[1].text
    local cur_vlen = visual_len(first_prefix) + tokens[1].width
    local rest_vlen = visual_len(rest_prefix)
    local prev_is_cjk = tokens[1].is_cjk

    for idx = 2, #tokens do
        local tok = tokens[idx]
        local need_space = tok.pre_space
            or ((not prev_is_cjk) and (not tok.is_cjk))
        local sep = need_space and " " or ""
        local sep_w = need_space and 1 or 0

        if cur_vlen + sep_w + tok.width <= max_width then
            cur_line = cur_line .. sep .. tok.text
            cur_vlen = cur_vlen + sep_w + tok.width
        else
            table.insert(lines, cur_line)
            cur_line = rest_prefix .. tok.text
            cur_vlen = rest_vlen + tok.width
        end
        prev_is_cjk = tok.is_cjk
    end
    table.insert(lines, cur_line)
    return lines
end

local function format_html_table(table_html, max_width, links, base_url)
    local rows = {}
    for tr in table_html:gmatch("<[tT][rR][^>]*>(.-)</[tT][rR]>") do
        local row = {}
        for cell in tr:gmatch("<[tT][hHdD][^>]*>(.-)</[tT][hHdD]>") do
            if links then
                cell = cell:gsub(
                    "<[aA][^>]*href=[\"'](.-)[\"'][^>]*>(.-)</[aA]>",
                    function(href, txt)
                    local clean_txt = decode_entities(
                        txt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                            :match("^%s*(.-)%s*$")
                            or ""
                    )
                    if #clean_txt == 0 then clean_txt = "link" end
                    local l_id = #links + 1
                    local full_href = base_url
                        and resolve_relative_url(base_url, href)
                        or href
                    table.insert(
                        links,
                        {
                            id = l_id,
                            href = full_href,
                            text = clean_txt,
                            line_idx = 0
                        }
                    )
                    return string.format("%s [%d]", clean_txt, l_id)
                end)
            end
            local clean_cell = decode_entities(
                cell:gsub("<[^>]+>", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
                    or ""
            )
            table.insert(row, clean_cell)
        end
        if #row > 0 then
            table.insert(rows, row)
        end
    end

    if #rows == 0 then return {} end

    local num_cols = 0
    for _, r in ipairs(rows) do
        if #r > num_cols then num_cols = #r end
    end
    if num_cols == 0 then return {} end

    local col_widths = {}
    for c = 1, num_cols do col_widths[c] = 4 end

    for _, r in ipairs(rows) do
        for c = 1, num_cols do
            local val = r[c] or ""
            local vl = visual_len(val)
            if vl > col_widths[c] then
                col_widths[c] = vl
            end
        end
    end

    local total_w = 1
    for c = 1, num_cols do
        total_w = total_w + col_widths[c] + 3
    end

    if total_w > max_width then
        local scale = (
            max_width - 1 - (num_cols * 3)
        ) / (total_w - 1 - (num_cols * 3))
        if scale < 0.3 then scale = 0.3 end
        for c = 1, num_cols do
            col_widths[c] = math.max(6, math.floor(col_widths[c] * scale))
        end
    end

    local out_lines = {}

    local top_parts = {}
    for c = 1, num_cols do
        table.insert(top_parts, string.rep("─", col_widths[c] + 2))
    end
    table.insert(out_lines, "┌" .. table.concat(top_parts, "┬") .. "┐")

    for r_idx, r in ipairs(rows) do
        local cell_parts = {}
        for c = 1, num_cols do
            local val = r[c] or ""
            local truncated_val = truncate(val, col_widths[c])
            local padded = pad_right(truncated_val, col_widths[c])
            table.insert(cell_parts, " " .. padded .. " ")
        end
        table.insert(out_lines, "│" .. table.concat(cell_parts, "│") .. "│")

        if r_idx == 1 and #rows > 1 then
            local sep_parts = {}
            for c = 1, num_cols do
                table.insert(sep_parts, string.rep("─", col_widths[c] + 2))
            end
            table.insert(out_lines, "├" .. table.concat(sep_parts, "┼") .. "┤")
        end
    end

    local bot_parts = {}
    for c = 1, num_cols do
        table.insert(bot_parts, string.rep("─", col_widths[c] + 2))
    end
    table.insert(out_lines, "└" .. table.concat(bot_parts, "┴") .. "┘")

    return out_lines
end

M.word_wrap         = word_wrap
M.format_html_table = format_html_table

local function extract_spa_hydration_content(raw_html, max_width)
    if not raw_html or #raw_html == 0 then return nil end
    local title, desc, body_text

    for ld_json in raw_html:gmatch("<[sS][cC][rR][iI][pP][tT][^>]*type=['\"]application/ld%+json['\"][^>]*>(.-)</[sS][cC][rR][iI][pP][tT]>") do
        title = title
            or parse_json_value_after(ld_json, "headline")
            or parse_json_value_after(ld_json, "name")
        desc = desc or parse_json_value_after(ld_json, "description")
        body_text = body_text
            or parse_json_value_after(ld_json, "articleBody")
            or parse_json_value_after(ld_json, "text")
        if body_text and #body_text > 50 then break end
    end

    if not body_text then
        local next_data =
            raw_html:match("<[sS][cC][rR][iI][pP][tT][^>]*id=['\"]__NEXT_DATA__['\"][^>]*>(.-)</[sS][cC][rR][iI][pP][tT]>")
        if next_data then
            title = title
                or parse_json_value_after(next_data, "title")
                or parse_json_value_after(next_data, "headline")
            desc = desc or parse_json_value_after(next_data, "description")
            body_text = parse_json_value_after(next_data, "articleBody")
                or parse_json_value_after(next_data, "content")
                or parse_json_value_after(next_data, "body")
                or parse_json_value_after(next_data, "text")
        end
    end

    if not body_text or #body_text < 30 then
        local og_desc =
            raw_html:match("<meta[^>]*property=['\"]og:description['\"][^>]*content=['\"](.-)['\"]")
            or raw_html:match("<meta[^>]*content=['\"](.-)['\"][^>]*property=['\"]og:description['\"]")
            or raw_html:match("<meta[^>]*name=['\"]description['\"][^>]*content=['\"](.-)['\"]")
        if og_desc and #og_desc > 30 then
            desc = desc or decode_entities(og_desc)
        end
    end

    if not body_text and not desc then return nil end

    local lines = {}
    if title and #title > 0 then
        table.insert(lines, title)
        table.insert(
            lines, string.rep("═", math.min(visual_len(title), max_width))
        )
        table.insert(lines, "")
    end
    if desc and #desc > 0 then
        for _, wl in ipairs(word_wrap(desc, max_width, "  │ ", "  │ ")) do
            table.insert(lines, wl)
        end
        table.insert(lines, "")
    end
    if body_text and #body_text > 0 then
        for para in (body_text .. "\n"):gmatch("(.-)\r?\n") do
            para = para:match("^%s*(.-)%s*$")
            if #para > 0 then
                for _, wl in ipairs(word_wrap(para, max_width)) do
                    table.insert(lines, wl)
                end
                table.insert(lines, "")
            end
        end
    end
    return lines
end

M.extract_spa_hydration_content = extract_spa_hydration_content

local function detect_article_candidate(url, html)
    if not url or url:match("^about:") then return false end
    local path = url:lower():match("^https?://[^/]+(/.*)$") or ""
    local is_article_url = path:match("/article/")
        or path:match("/post/")
        or path:match("/p/")
        or path:match("/blog/")
            or path:match("/wiki/")
            or path:match("/%d%d%d%d/%d%d/")
        or path:match("%.html?$")
    if not html then return is_article_url ~= nil end
    local has_article_markup = html:find("<[aA][rR][tT][iI][cC][lL][eE]") ~= nil
        or html:find("<[mM][aA][iI][nN]") ~= nil
        or html:find("post%-content") ~= nil
        or html:find("entry%-content") ~= nil
        or html:find("article%-body") ~= nil
        or html:find("mw%-parser%-output") ~= nil
    return (is_article_url or has_article_markup)
end

M.detect_article_candidate = detect_article_candidate

function M.render_html_to_document(html_text, base_url, max_width, reader_mode)
    max_width = max_width or 80
    if max_width < 40 then max_width = 40 end

    local clean_html = strip_scripts_and_styles(html_text)

    if reader_mode then
        local article_content =
            clean_html:match("<[aA][rR][tT][iI][cC][lL][eE][^>]*>(.-)</[aA][rR][tT][iI][cC][lL][eE]>")
            or clean_html:match(
                "<[mM][aA][iI][nN][^>]*>(.-)</[mM][aA][iI][nN]>"
            )
            or clean_html:match("<div[^>]*class=[\"'][^\"']*(?:post%-content|entry%-content|article%-body|article%-content|mw%-parser%-output)[^\"']*[\"'][^>]*>(.-)</div>")
            or clean_html:match("<div[^>]*id=[\"'](?:content|main%-content|article)[^\"']*[\"'][^>]*>(.-)</div>")
        if article_content and #article_content > 200 then
            clean_html = article_content
        else
            clean_html = clean_html:gsub(
                "<[nN][aA][vV][^>]*>.-</[nN][aA][vV]>", ""
            )
            clean_html = clean_html:gsub(
                "<[fF][oO][oO][tT][eE][rR][^>]*>.-</[fF][oO][oO][tT][eE][rR]>",
                ""
            )
            clean_html = clean_html:gsub(
                "<[aA][sS][iI][dD][eE][^>]*>.-</[aA][sS][iI][dD][eE]>", ""
            )
            clean_html = clean_html:gsub(
                "<[hH][eE][aA][dD][eE][rR][^>]*>.-</[hH][eE][aA][dD][eE][rR]>",
                ""
            )
            clean_html = clean_html:gsub(
                "<[fF][oO][rR][mM][^>]*>.-</[fF][oO][rR][mM]>", ""
            )
        end
    end

    local doc = {
        title = "Untitled",
        lines = {},
        links = {},
        headings = {},
        url = base_url
    }

    local title_match = clean_html:match(
        "<[tT][iI][tT][lL][eE][^>]*>(.-)</[tT][iI][tT][lL][eE]>"
    )
    if title_match then
        doc.title = decode_entities(
            title_match:gsub("%s+", " "):match("^%s*(.-)%s*$") or "Untitled"
        )
    end

    local body = clean_html:match(
        "<[bB][oO][dD][yY][^>]*>(.-)</[bB][oO][dD][yY]>"
    )
        or clean_html

    local current_lines = {}
    local links = {}
    local headings = {}
    local link_counter = 0

    local function add_line(str)
        table.insert(current_lines, str)
    end

    local function add_blank_line()
        if #current_lines > 0 and current_lines[#current_lines] ~= "" then
            table.insert(current_lines, "")
        end
    end

    local inline_buf = {}
    local cur_first_prefix = ""
    local cur_rest_prefix = ""

    local function flush_inline()
        if #inline_buf > 0 then
            local text = table.concat(inline_buf, " "):gsub("%s+", " ")
                :match("^%s*(.-)%s*$")
                or ""
            if #text > 0 then
                for _, wl in ipairs(
                    word_wrap(
                        text, max_width, cur_first_prefix, cur_rest_prefix
                    )
                ) do
                    add_line(wl)
                end
            end
            inline_buf = {}
            cur_first_prefix = ""
            cur_rest_prefix = ""
        end
    end

    local table_blocks = {}
    local table_idx = 0
    -- Only treat standalone tables with <th> headers as boxed data tables
    body = body:gsub(
        "(<[tT][aA][bB][lL][eE][^>]*>(.-)</[tT][aA][bB][lL][eE]>)",
        function(full_tbl, tbl_inner)
        local lower_inner = tbl_inner:lower()
        if lower_inner:find("<th") and not lower_inner:find("<table") then
            table_idx = table_idx + 1
            table_blocks[table_idx] = full_tbl
            return string.format("___TABLE_BLOCK_%d___", table_idx)
        end
        return full_tbl
    end)

    local pre_blocks = {}
    local pre_idx = 0
    body = body:gsub(
        "(<[pP][rR][eE][^>]*>.-</[pP][rR][eE]>)", function(pre_content)
        pre_idx = pre_idx + 1
        pre_blocks[pre_idx] = pre_content
        return string.format("___PRE_BLOCK_%d___", pre_idx)
    end)

    local pos = 1
    local len = #body

    while pos <= len do
        local tag_start, tag_end, slash, tag_name = body:find(
            "<%s*(/?)([%w:]+)[^>]*>", pos
        )
        if not tag_start then
            local chunk = body:sub(pos)
            local clean_text = decode_entities(
                chunk:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #clean_text > 0 then
                table.insert(inline_buf, clean_text)
            end
            break
        end

        if tag_start > pos then
            local text_chunk = body:sub(pos, tag_start - 1)
            local tbl_id = text_chunk:match("___TABLE_BLOCK_(%d+)___")
            if tbl_id then
                flush_inline()
                local tbl_content = table_blocks[tonumber(tbl_id)]
                if tbl_content then
                    add_blank_line()
                    local t_lines = format_html_table(
                        tbl_content, max_width, links, base_url
                    )
                    link_counter = #links
                    for _, tl in ipairs(t_lines) do add_line(tl) end
                    add_blank_line()
                end
            end
            local p_id = text_chunk:match("___PRE_BLOCK_(%d+)___")
            if p_id then
                flush_inline()
                local p_content = pre_blocks[tonumber(p_id)]
                if p_content then
                    local raw_code = p_content:match(
                        "<[pP][rR][eE][^>]*>(.-)</[pP][rR][eE]>"
                    )
                        or ""
                    raw_code = decode_entities(raw_code:gsub("<[^>]+>", ""))
                    add_blank_line()
                    add_line(
                        "┌─ Code ───────────────────────────────────────────"
                    )
                    for cl in raw_code:gmatch("([^\r\n]+)") do
                        add_line("│ " .. truncate(cl, max_width - 4))
                    end
                    add_line(
                        "└──────────────────────────────────────────────────"
                    )
                    add_blank_line()
                end
            end

            local clean_chunk = decode_entities(
                text_chunk:gsub("___[A-Z0-9_]+___", ""):gsub("<[^>]+>", " ")
                    :gsub("%s+", " "):match("^%s*(.-)%s*$")
                    or ""
            )
            if #clean_chunk > 0 then
                table.insert(inline_buf, clean_chunk)
            end
        end

        local lower_tag = tag_name:lower()
        local full_tag = body:sub(tag_start, tag_end)
        local is_closing = (slash == "/")

        if is_closing then
            if lower_tag == "p"
                or lower_tag == "div"
                or lower_tag == "li"
                or lower_tag == "ul"
                or lower_tag == "ol"
                or lower_tag == "table"
                or lower_tag == "blockquote"
                or lower_tag:match("^h[1-6]$")
                or lower_tag == "pre"
                or lower_tag == "section"
                or lower_tag == "article"
                or lower_tag == "tr"
                or lower_tag == "main"
                or lower_tag == "details"
                or lower_tag == "dl"
                or lower_tag == "dt"
                or lower_tag == "dd"
                or lower_tag == "figure"
                or lower_tag == "figcaption"
                or lower_tag == "header"
                or lower_tag == "footer"
                or lower_tag == "aside" then
                flush_inline()
                if lower_tag == "p"
                    or lower_tag == "div"
                    or lower_tag == "ul"
                    or lower_tag == "ol"
                    or lower_tag == "table"
                    or lower_tag == "blockquote"
                    or lower_tag == "main"
                    or lower_tag == "details"
                    or lower_tag == "dl"
                    or lower_tag == "figure" then
                    add_blank_line()
                end
            elseif lower_tag == "td" or lower_tag == "th" then
                table.insert(inline_buf, " ")
            end
            pos = tag_end + 1
        elseif lower_tag:match("^h[1-6]$") then
            flush_inline()
            local h_num = lower_tag:sub(2, 2)
            local close_pat = "</%s*[hH]" .. h_num .. "%s*>"
            local close_start, close_end = body:find(close_pat, tag_end + 1)
            local heading_text = ""
            if close_start then
                heading_text = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            heading_text = heading_text:gsub(
                "<[aA][^>]*href=[\"'](.-)[\"'][^>]*>(.-)</[aA]>",
                function(a_href, a_txt)
                link_counter = link_counter + 1
                local full_href = resolve_relative_url(base_url, a_href)
                local clean_txt = decode_entities(
                    a_txt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                        :match("^%s*(.-)%s*$")
                        or ""
                )
                if #clean_txt == 0 then clean_txt = full_href end
                table.insert(links, {
                    id = link_counter,
                    href = full_href,
                    text = clean_txt,
                    line_idx = 0
                })
                return string.format("%s [%d]", clean_txt, link_counter)
            end)
            heading_text = decode_entities(
                heading_text:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #heading_text > 0 then
                add_blank_line()
                local h_level = tonumber(lower_tag:sub(2, 2)) or 1
                table.insert(
                    headings,
                    {
                        level = h_level,
                        text = heading_text,
                        line_idx = #current_lines + 1
                    }
                )
                add_line(heading_text)
                if lower_tag == "h1" then
                    add_line(
                        string.rep(
                            "═", math.min(visual_len(heading_text), max_width)
                        )
                    )
                elseif lower_tag == "h2" then
                    add_line(
                        string.rep(
                            "─", math.min(visual_len(heading_text), max_width)
                        )
                    )
                end
                add_blank_line()
            end
        elseif lower_tag == "hr" then
            flush_inline()
            add_blank_line()
            add_line(string.rep("─", max_width))
            add_blank_line()
            pos = tag_end + 1
        elseif lower_tag == "tr" then
            flush_inline()
            pos = tag_end + 1
        elseif lower_tag == "td" or lower_tag == "th" then
            table.insert(inline_buf, " ")
            pos = tag_end + 1
        elseif lower_tag == "a" then
            local href = full_tag:match("[hH][rR][eE][fF]=[\"'](.-)[\"']")
                or full_tag:match("[hH][rR][eE][fF]=([^%s>]+)")
            local close_start, close_end = body:find(
                "</%s*[aA]%s*>", tag_end + 1
            )
            local a_inner = ""
            if close_start then
                a_inner = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            local is_img_link = false
            local link_text = decode_entities(
                a_inner:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if a_inner:find("<[iI][mM][gG]") then
                local img_alt = a_inner:match("[aA][lL][tT]=[\"'](.-)[\"']")
                    or a_inner:match("[tT][iI][tT][lL][eE]=[\"'](.-)[\"']")
                local clean_alt = img_alt
                    and decode_entities(
                        img_alt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                            :match("^%s*(.-)%s*$")
                            or ""
                    )
                    or ""
                link_text = (#clean_alt > 0) and ("[IMG: " .. clean_alt .. "]")
                    or "[IMG: Image]"
                is_img_link = true
            elseif #link_text == 0 then
                if full_tag:find("vote")
                    or a_inner:find("vote")
                    or a_inner:find("votearrow") then
                    link_text = "▲"
                else
                    link_text = href or "link"
                end
            end

            if href and not href:match("^javascript:") then
                link_counter = link_counter + 1
                local full_href = resolve_relative_url(base_url, href)
                local display_link = string.format(
                    "%s [%d]", link_text, link_counter
                )
                table.insert(inline_buf, display_link)
                table.insert(links, {
                    id = link_counter,
                    href = full_href,
                    text = link_text,
                    line_idx = 0,
                    is_image = is_img_link
                })
            end
        elseif lower_tag == "li" then
            flush_inline()
            local close_start, close_end = body:find(
                "</%s*[lL][iI]%s*>", tag_end + 1
            )
            local li_text = ""
            if close_start then
                li_text = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            li_text = li_text:gsub(
                "<[aA][^>]*href=[\"'](.-)[\"'][^>]*>(.-)</[aA]>",
                function(a_href, a_txt)
                link_counter = link_counter + 1
                local full_href = resolve_relative_url(base_url, a_href)
                local clean_txt = decode_entities(
                    a_txt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                        :match("^%s*(.-)%s*$")
                        or ""
                )
                local is_img = false
                if a_txt:find("<[iI][mM][gG]") then
                    local img_alt = a_txt:match("[aA][lL][tT]=[\"'](.-)[\"']")
                        or a_txt:match("[tT][iI][tT][lL][eE]=[\"'](.-)[\"']")
                    local clean_alt = img_alt
                        and decode_entities(
                            img_alt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                                :match("^%s*(.-)%s*$")
                                or ""
                        )
                        or ""
                    clean_txt = (#clean_alt > 0)
                        and ("[IMG: " .. clean_alt .. "]")
                        or "[IMG: Image]"
                    is_img = true
                end
                table.insert(links, {
                    id = link_counter,
                    href = full_href,
                    text = clean_txt,
                    line_idx = 0,
                    is_image = is_img
                })
                return string.format("%s [%d]", clean_txt, link_counter)
            end)
            li_text = li_text:gsub("<[iI][mM][gG][^>]*>", function(img_tag)
                local src = img_tag:match("[sS][rR][cC]=[\"'](.-)[\"']")
                    or img_tag:match("[sS][rR][cC]=([^%s>]+)")
                local alt = img_tag:match("[aA][lL][tT]=[\"'](.-)[\"']")
                    or img_tag:match("[tT][iI][tT][lL][eE]=[\"'](.-)[\"']")
                if src and not src:match("^data:") then
                    link_counter = link_counter + 1
                    local full_src = resolve_relative_url(base_url, src)
                    local clean_alt = alt
                        and decode_entities(
                            alt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                                :match("^%s*(.-)%s*$")
                                or ""
                        )
                        or ""
                    local img_label = (#clean_alt > 0)
                        and ("[IMG: " .. clean_alt .. "]")
                        or string.format("[IMG: Image %d]", link_counter)
                    table.insert(links, {
                        id = link_counter,
                        href = full_src,
                        text = img_label,
                        line_idx = 0,
                        is_image = true
                    })
                    return string.format(" %s [%d]", img_label, link_counter)
                end
                return ""
            end)
            li_text = decode_entities(
                li_text:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #li_text > 0 then
                local wrapped = word_wrap(li_text, max_width, "  • ", "    ")
                for _, wl in ipairs(wrapped) do
                    add_line(wl)
                end
            end
        elseif lower_tag == "blockquote" then
            flush_inline()
            local close_start, close_end = body:find(
                "</%s*[bB][lL][oO][cC][kK][qQ][uU][oO][tT][eE]%s*>", tag_end + 1
            )
            local bq_text = ""
            if close_start then
                bq_text = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            bq_text = decode_entities(
                bq_text:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #bq_text > 0 then
                add_blank_line()
                for _, wl in ipairs(
                    word_wrap(bq_text, max_width, "  │ ", "  │ ")
                ) do
                    add_line(wl)
                end
                add_blank_line()
            end
        elseif lower_tag == "img" then
            local src = full_tag:match("[sS][rR][cC]=[\"'](.-)[\"']")
                or full_tag:match("[sS][rR][cC]=([^%s>]+)")
            local alt = full_tag:match("[aA][lL][tT]=[\"'](.-)[\"']")
                or full_tag:match("[tT][iI][tT][lL][eE]=[\"'](.-)[\"']")
            if src and not src:match("^data:") then
                link_counter = link_counter + 1
                local full_src = resolve_relative_url(base_url, src)
                local clean_alt = alt
                    and decode_entities(
                        alt:gsub("<[^>]+>", " "):gsub("%s+", " ")
                            :match("^%s*(.-)%s*$")
                            or ""
                    )
                    or ""
                local img_label = (#clean_alt > 0)
                    and ("[IMG: " .. clean_alt .. "]")
                    or string.format("[IMG: Image %d]", link_counter)
                local display_link = string.format(
                    "%s [%d]", img_label, link_counter
                )
                table.insert(inline_buf, display_link)
                table.insert(links, {
                    id = link_counter,
                    href = full_src,
                    text = img_label,
                    line_idx = 0,
                    is_image = true
                })
            end
            pos = tag_end + 1
        elseif lower_tag == "summary" then
            flush_inline()
            local close_start, close_end = body:find(
                "</%s*[sS][uU][mM][mM][aA][rR][yY]%s*>", tag_end + 1
            )
            local s_text = ""
            if close_start then
                s_text = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            s_text = decode_entities(
                s_text:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #s_text > 0 then
                add_blank_line()
                add_line("▶ " .. s_text)
                add_blank_line()
            end
        elseif lower_tag == "dt" then
            flush_inline()
            local close_start, close_end = body:find(
                "</%s*[dD][tT]%s*>", tag_end + 1
            )
            local dt_text = ""
            if close_start then
                dt_text = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            dt_text = decode_entities(
                dt_text:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #dt_text > 0 then
                add_line("• " .. dt_text .. ":")
            end
        elseif lower_tag == "dd" then
            flush_inline()
            local close_start, close_end = body:find(
                "</%s*[dD][dD]%s*>", tag_end + 1
            )
            local dd_text = ""
            if close_start then
                dd_text = body:sub(tag_end + 1, close_start - 1)
                pos = close_end + 1
            else
                pos = tag_end + 1
            end
            dd_text = decode_entities(
                dd_text:gsub("<[^>]+>", " "):gsub("%s+", " ")
                    :match("^%s*(.-)%s*$")
                    or ""
            )
            if #dd_text > 0 then
                for _, wl in ipairs(
                    word_wrap(dd_text, max_width, "    ", "    ")
                ) do
                    add_line(wl)
                end
            end
        elseif lower_tag == "p"
            or lower_tag == "div"
            or lower_tag == "br"
            or lower_tag == "main"
            or lower_tag == "section"
            or lower_tag == "article"
            or lower_tag == "figure"
            or lower_tag == "details" then
            flush_inline()
            if lower_tag ~= "br" then add_blank_line() end
            pos = tag_end + 1
        else
            pos = tag_end + 1
        end
    end

    flush_inline()

    while #current_lines > 0 and current_lines[#current_lines] == "" do
        table.remove(current_lines)
    end

    local is_empty_or_js_warning = (#current_lines == 0)
    if #current_lines == 1 then
        local single = current_lines[1]:lower()
        if single:find("enable javascript")
            or single:find("requires javascript") then
            is_empty_or_js_warning = true
        end
    end
    if is_empty_or_js_warning then
        local spa_lines = extract_spa_hydration_content(html_text, max_width)
        if spa_lines and #spa_lines > 0 then
            current_lines = spa_lines
        elseif #current_lines == 0 then
            table.insert(current_lines, "(Empty page or non-HTML content)")
        end
    end

    -- Accurately associate line_idx for all links by scanning rendered lines
    for l_idx, line in ipairs(current_lines) do
        for link_id in line:gmatch("%[(%d+)%]") do
            local lid = tonumber(link_id)
            if lid and links[lid] then
                links[lid].line_idx = l_idx
            end
        end
    end

    -- Accurately associate line_idx for all headings by scanning rendered lines
    for _, h in ipairs(headings) do
        for l_idx, line in ipairs(current_lines) do
            if line == h.text then
                h.line_idx = l_idx
                break
            end
        end
    end

    doc.lines = current_lines
    doc.links = links
    doc.headings = headings
    return doc
end

-- =============================================================================
-- 8. Terminal Browser UI & State Machine
-- =============================================================================
local Browser = {}
Browser.__index = Browser

function Browser.new(initial_url, insecure)
    local self = setmetatable({}, Browser)
    self.url = initial_url or "about:home"
    self.insecure = insecure or false
    self.history = { self.url }
    self.history_idx = 1
    self.page_cache = {}
    self.raw_html = ""
    self.last_term_w = 0
    self.reader_mode = false
    self.auto_reader = false
    self.doc = nil
    self.scroll_y = 1
    self.selected_link_idx = 1
    self.mode = "NORMAL"
    self.input_buf = ""
    self.input_cursor = 1
    self.input_prompt = ":open "
    self.search_query = ""
    self.search_matches = {}
    self.search_match_idx = 1
    self.search_pre_scroll = 1
    self.pending_key = nil
    self.count_prefix = 0
    self.hint_map = {}
    self.hint_action = nil
    -- Search Panel (is-fast style) state
    self.sp_query = ""
    self.sp_results = {}
    self.sp_idx = 1
    self.sp_preview_doc = nil
    self.sp_loading = false
    self.sp_preview_scroll = 1
    self.sp_results_scroll = 1
    self.mode_sub = nil
    self.status_msg = "Ready. Press '?' or 'h' for help."
    self.needs_render = true
    self.sync_updates = not is_windows
        or os.getenv("WT_SESSION") ~= nil
        or os.getenv("TERM_PROGRAM") == "vscode"
    self.running = true
    return self
end

function Browser:reflow(new_w)
    if not self.raw_html or #self.raw_html == 0 then return end
    local total_lines = (self.doc and #self.doc.lines) or 1
    local scroll_pct = math.min(
        1.0, math.max(0.0, (self.scroll_y - 1) / math.max(1, total_lines - 1))
    )

    self.doc = M.render_html_to_document(
        self.raw_html, self.url, new_w - 4, self.reader_mode
    )
    local new_total = #self.doc.lines
    self.scroll_y = math.max(
        1, math.min(new_total, math.floor(scroll_pct * (new_total - 1)) + 1)
    )
    self.last_term_w = new_w
    self.status_msg = string.format(
        "Reflowed (%d cols, %d lines)", new_w, new_total
    )
    self.needs_render = true
end

function Browser:preview_image(url, term_w, term_h)
    local state = {
        url = self.url,
        raw_html = self.raw_html,
        doc = self.doc,
        scroll_y = self.scroll_y,
        selected_link_idx = self.selected_link_idx,
        search_matches = self.search_matches,
        reader_mode = self.reader_mode,
        last_term_w = self.last_term_w
    }
    local ok, err = show_image_preview(
        url, term_w, term_h, self.url, self.insecure
    )
    if ok then
        self.url = state.url
        self.raw_html = state.raw_html
        self.doc = state.doc
        self.scroll_y = state.scroll_y
        self.selected_link_idx = state.selected_link_idx
        self.search_matches = state.search_matches
        self.reader_mode = state.reader_mode
        self.last_term_w = state.last_term_w
    end
    return ok, err
end

function Browser:load_url(target_url, from_history)
    -- Cache outgoing page state if doc exists
    if self.url and self.doc then
        self.page_cache[self.url] = {
            doc = self.doc,
            raw_html = self.raw_html,
            scroll_y = self.scroll_y,
            selected_link_idx = self.selected_link_idx,
            last_term_w = self.last_term_w,
            reader_mode = self.reader_mode
        }
    end

    local term_w, _ = get_terminal_size()
    self.last_term_w = term_w

    -- If navigating via history back/forward and cached, restore instantly
    -- without network hit!
    if from_history and self.page_cache[target_url] then
        local cached = self.page_cache[target_url]
        self.url = target_url
        self.raw_html = cached.raw_html or ""
        self.reader_mode = cached.reader_mode or false
        if cached.last_term_w
            and cached.last_term_w ~= term_w
            and #self.raw_html > 0 then
            self.doc = M.render_html_to_document(
                self.raw_html, target_url, term_w - 4, self.reader_mode
            )
        else
            self.doc = cached.doc
        end
        self.scroll_y = cached.scroll_y or 1
        self.selected_link_idx = cached.selected_link_idx or 1
        self.search_matches = {}
        self.status_msg = string.format(
            "Restored from cache (%d lines, %d links)",
            #self.doc.lines, #self.doc.links
        )
        self.needs_render = true
        return
    end

    if is_image_url(target_url) then
        local term_h = select(2, get_terminal_size())
        local image_name = target_url:match("([^/\\]+)$") or target_url
        self.raw_html = string.format([[
<!DOCTYPE html><html><head><title>%s</title></head><body>
<h1>Image Viewer: %s</h1>
<p><img src="%s" alt="%s"></p><hr>
<p><i>Commands: Press <b>Enter</b>, <b>gi</b>, or <b>i</b> to inspect image in high-resolution viewer. Press <b>gx</b> to open externally. Press <b>H</b> to go back.</i></p>
</body></html>]], image_name, image_name, target_url, image_name)
        self.doc = M.render_html_to_document(
            self.raw_html, target_url, term_w - 4, false
        )
        self.url = target_url
        self.scroll_y = 1
        self.selected_link_idx = 1
        local ok, err = self:preview_image(target_url, term_w, term_h)
        self.status_msg = ok
            and "Image preview closed. Press Enter or 'i' to re-inspect."
            or (err or "Image preview failed.")
        self.needs_render = true
        M.add_history_entry(target_url, image_name)
        return
    end

    self.status_msg = "Fetching " .. target_url .. "..."
    local html, status_code, content_type, used_fallback, final_url = fetch_url(
        target_url, self.insecure
    )

    self.raw_html = html
    local use_reader = self.reader_mode
    if self.auto_reader
        and not use_reader
        and detect_article_candidate(target_url, html) then
        use_reader = true
        self.reader_mode = true
    end
    self.doc = M.render_html_to_document(
        html, final_url or target_url, term_w - 4, use_reader
    )
    self.url = final_url or target_url
    self.scroll_y = 1
    self.selected_link_idx = 1
    self.search_matches = {}
    local security_status = (self.insecure or used_fallback)
        and " [INSECURE TLS]"
        or ""
    local type_label = M.get_content_type(content_type)
    local type_suffix = type_label ~= "text/html" and " [" .. type_label .. "]"
        or ""
    local status_suffix = status_code
        and status_code >= 400
        and string.format(" [HTTP %d]", status_code)
        or ""
    self.status_msg = string.format("Loaded (%d lines, %d links)%s%s%s",
        #self.doc.lines, #self.doc.links, type_suffix, security_status,
        status_suffix)
    self.needs_render = true

    M.add_history_entry(target_url, self.doc and self.doc.title or target_url)
end

function Browser:navigate_to(new_url)
    local resolved, mode = smart_resolve_input(new_url)
    if not is_image_url(resolved)
        and self.history[self.history_idx] ~= resolved then
        while #self.history > self.history_idx do
            table.remove(self.history)
        end
        table.insert(self.history, resolved)
        self.history_idx = #self.history
    end
    self:load_url(resolved)
end

function Browser:history_back()
    if self.history_idx > 1 then
        self.history_idx = self.history_idx - 1
        self:load_url(self.history[self.history_idx], true)
    else
        self.status_msg = "Already at oldest history entry."
    end
end

function Browser:history_forward()
    if self.history_idx < #self.history then
        self.history_idx = self.history_idx + 1
        self:load_url(self.history[self.history_idx], true)
    else
        self.status_msg = "Already at newest history entry."
    end
end

function Browser:reload()
    self.page_cache[self.url] = nil
    self:load_url(self.url, false)
    self.status_msg = "Page reloaded."
end

function Browser:yank_url()
    local text = self.url
    if is_windows then
        local p = io.popen("clip", "w")
        if p then
            p:write(text)
            p:close()
        end
    else
        local p = io.popen(
            "xclip -selection clipboard 2>/dev/null || pbcopy 2>/dev/null", "w"
        )
        if p then
            p:write(text)
            p:close()
        end
    end
    self.status_msg = "Yanked URL to clipboard: " .. truncate(text, 40)
end

function Browser:yank_link(target_url)
    local text = target_url
    if not text then
        local l = (
            self.doc
                and self.doc.links
                and self.doc.links[self.selected_link_idx]
        )
        text = (l and l.href) and l.href or self.url
    end
    if is_windows then
        local p = io.popen("clip", "w")
        if p then
            p:write(text)
            p:close()
        end
    else
        local p = io.popen(
            "xclip -selection clipboard 2>/dev/null || pbcopy 2>/dev/null", "w"
        )
        if p then
            p:write(text)
            p:close()
        end
    end
    self.status_msg = "Yanked link to clipboard: " .. truncate(text, 40)
end

function Browser:jump_heading_next()
    if not self.doc or not self.doc.headings or #self.doc.headings == 0 then
        self.status_msg = "No headings on this page."
        return
    end
    local term_w, term_h = get_terminal_size()
    local view_h = math.max(5, term_h - 4)
    local max_scroll = math.max(1, #self.doc.lines - view_h + 1)

    for _, h in ipairs(self.doc.headings) do
        if h.line_idx > self.scroll_y then
            self.scroll_y = math.min(max_scroll, h.line_idx)
            self.status_msg = string.format(
                "Heading [H%d]: %s", h.level, truncate(h.text, 40)
            )
            return
        end
    end
    self.status_msg = "Already at the last heading."
end

function Browser:jump_heading_prev()
    if not self.doc or not self.doc.headings or #self.doc.headings == 0 then
        self.status_msg = "No headings on this page."
        return
    end
    local term_w, term_h = get_terminal_size()
    local view_h = math.max(5, term_h - 4)
    local max_scroll = math.max(1, #self.doc.lines - view_h + 1)

    for i = #self.doc.headings, 1, -1 do
        local h = self.doc.headings[i]
        if h.line_idx < self.scroll_y then
            self.scroll_y = math.max(1, math.min(max_scroll, h.line_idx))
            self.status_msg = string.format(
                "Heading [H%d]: %s", h.level, truncate(h.text, 40)
            )
            return
        end
    end
    self.status_msg = "Already at the first heading."
end

function Browser:show_toc()
    if not self.doc or not self.doc.headings or #self.doc.headings == 0 then
        self.status_msg = "No headings on current page for TOC."
        return
    end

    local prev_url = self.url
    local buf = {}
    table.insert(
        buf,
        "<!DOCTYPE html><html><head><title>Table of Contents</title></head><body>"
    )
    table.insert(buf, "<h1>Table of Contents</h1>")
    table.insert(
        buf,
        "<p>Headings in: <b>" .. (self.doc.title or self.url) .. "</b></p><hr>"
    )
    table.insert(buf, "<ul>")
    for _, h in ipairs(self.doc.headings) do
        local indent = string.rep("&nbsp;&nbsp;", (h.level - 1) * 2)
        table.insert(
            buf,
            string.format(
                "<li>%s<b>[H%d]</b> %s (Line %d)</li>",
                indent, h.level,
                h.text:gsub("<", "&lt;"):gsub(">", "&gt;"),
                h.line_idx
            )
        )
    end
    table.insert(buf, "</ul><hr>")
    table.insert(
        buf,
        string.format(
            "<p><a href=\"%s\">Back to Document</a> | <a href=\"about:home\">Home</a></p>",
            prev_url
        )
    )
    table.insert(buf, "</body></html>")

    -- Cache current page state
    if self.url and self.doc then
        self.page_cache[self.url] = {
            doc = self.doc,
            raw_html = self.raw_html,
            scroll_y = self.scroll_y,
            selected_link_idx = self.selected_link_idx,
            last_term_w = self.last_term_w,
            reader_mode = self.reader_mode
        }
    end
    table.insert(self.history, self.url)
    self.history_idx = #self.history

    local term_w, _ = get_terminal_size()
    self.url = "about:toc"
    self.raw_html = table.concat(buf, "\n")
    self.doc = M.render_html_to_document(self.raw_html, "about:toc", term_w - 4)
    self.scroll_y = 1
    self.selected_link_idx = 1
    self.status_msg = string.format(
        "Table of Contents (%d headings). Press 'H' to return.",
        #self.doc.headings
    )
end

function Browser:show_links()
    if not self.doc or not self.doc.links or #self.doc.links == 0 then
        self.status_msg = "No links on current page."
        return
    end
    local buf = {
        "<!DOCTYPE html><html><head><title>Links</title></head><body>",
        "<h1>Links</h1>",
        string.format(
            "<p>Links from: <b>%s</b></p><hr><ol>",
            (self.doc.title or self.url):gsub("<", "&lt;"):gsub(">", "&gt;")
        )
    }
    for _, link in ipairs(self.doc.links) do
        local text = (link.text or link.href):gsub("<", "&lt;")
            :gsub(">", "&gt;")
        local href = (link.href or ""):gsub("&", "&amp;"):gsub('"', "&quot;")
        table.insert(
            buf,
            string.format(
                "<li><a href=\"%s\"><b>[%d]</b> %s</a><br><code>%s</code></li>",
            href, link.id, text, href))
    end
    table.insert(
        buf,
        "</ol><hr><p><a href=\"about:home\">Home</a> | <a href=\"about:help\">Help</a></p></body></html>"
    )

    self.page_cache[self.url] = {
        doc = self.doc, raw_html = self.raw_html, scroll_y = self.scroll_y,
        selected_link_idx = self.selected_link_idx,
        last_term_w = self.last_term_w,
        reader_mode = self.reader_mode
    }
    table.insert(self.history, self.url)
    self.history_idx = #self.history
    local term_w = get_terminal_size()
    self.url = "about:links"
    self.raw_html = table.concat(buf, "\n")
    self.doc = M.render_html_to_document(self.raw_html, self.url, term_w - 4)
    self.scroll_y = 1
    self.selected_link_idx = 1
    self.status_msg = string.format(
        "Links (%d). Press 'H' to return.", #self.doc.links
    )
end

function Browser:toggle_reader_mode()
    self.reader_mode = not self.reader_mode
    local term_w, _ = get_terminal_size()
    self.doc = M.render_html_to_document(
        self.raw_html, self.url, term_w - 4, self.reader_mode
    )
    self.scroll_y = 1
    self.selected_link_idx = 1
    self.status_msg = string.format(
        "Reader mode: %s (%d lines)",
        self.reader_mode and "ON" or "OFF",
        #self.doc.lines
    )
end

function Browser:update_search_matches(query)
    self.search_matches = {}
    self.search_match_idx = 1
    if not query or query == "" or not self.doc or not self.doc.lines then
        return
    end
    local pat = query:lower()
    for l_idx, line in ipairs(self.doc.lines) do
        if line:lower():find(pat, 1, true) then
            table.insert(self.search_matches, l_idx)
        end
    end
end

function Browser:build_hints(view_height)
    self.hint_map = {}
    if not self.doc or #self.doc.links == 0 then return end

    local visible_links = {}
    for idx, l in ipairs(self.doc.links) do
        if l.line_idx >= self.scroll_y
            and l.line_idx < self.scroll_y + view_height then
            table.insert(visible_links, { idx = idx, link = l })
        end
    end

    if #visible_links == 0 then
        for idx = 1, math.min(#self.doc.links, 25) do
            table.insert(
                visible_links, { idx = idx, link = self.doc.links[idx] }
            )
        end
    end

    local letters = "ASDFJKLGHWERUIOMNCVXZ"
    for i, vl in ipairs(visible_links) do
        local key
        if i <= #letters then
            key = letters:sub(i, i)
        else
            local i1 = math.floor((i - 1) / #letters)
            local i2 = ((i - 1) % #letters) + 1
            key = letters:sub(i1, i1) .. letters:sub(i2, i2)
        end
        self.hint_map[key] = vl.idx
        self.hint_map[key:lower()] = vl.idx
    end
end

-- =============================================================================
-- Search Panel (is-fast style): methods
-- =============================================================================
function Browser:open_search_panel()
    self.mode = "SEARCH_PANEL"
    self.mode_sub = "TYPING"
    self.sp_query = ""
    self.sp_results = {}
    self.sp_idx = 1
    self.sp_preview_doc = nil
    self.sp_loading = false
    self.sp_preview_scroll = 1
    self.sp_results_scroll = 1
    self.input_buf = ""
    self.needs_render = true
end

function Browser:fetch_search_results(query)
    if not query or query == "" then return end
    self.sp_loading = true
    self.sp_results = {}
    self.sp_preview_doc = nil
    self.sp_idx = 1
    self.sp_results_scroll = 1
    self.needs_render = true
    self:render_search_panel(get_terminal_size())

    local encoded = url_encode(query)
    local search_url = "https://lite.duckduckgo.com/lite/?q=" .. encoded
    local html, status = fetch_url(search_url)
    self.sp_loading = false
    if html and status == 200 then
        self.sp_results = parse_ddg_lite_results(html)
    end
    if #self.sp_results > 0 then
        self.sp_idx = 1
        self.mode_sub = "RESULTS"
        self:fetch_search_preview(self.sp_results[1].url)
    else
        self.mode_sub = "RESULTS"
    end
    self.needs_render = true
end

function Browser:fetch_search_preview(url)
    if not url or url == "" then return end
    self.sp_loading = true
    self.sp_preview_doc = nil
    self.sp_preview_scroll = 1
    self.needs_render = true
    local tw, th = get_terminal_size()
    self:render_search_panel(tw, th)

    local left_w  = math.max(28, math.floor(tw * 0.38))
    local right_w = math.max(10, tw - left_w - 3)
    local html, status = fetch_url(url)
    self.sp_loading = false
    if html and status == 200 then
        -- Use reader mode for clean distraction-free preview
        self.sp_preview_doc = M.render_html_to_document(
            html, url, right_w - 4, true
        )
    else
        self.sp_preview_doc = nil
    end
    self.sp_preview_scroll = 1
    self.needs_render = true
end

function Browser:handle_search_panel_key(k)
    local term_w, term_h = get_terminal_size()
    local view_h = term_h - 4
    if view_h < 3 then view_h = 3 end

    if self.mode_sub == "TYPING" then
        if k == "ESC" then
            self.mode = "NORMAL"
            self.mode_sub = nil
            self.needs_render = true
            self.status_msg = "Search panel closed."
        elseif k == "ENTER" then
            self.sp_query = self.input_buf
            if self.sp_query ~= "" then
                self:fetch_search_results(self.sp_query)
            end
        elseif k == "BACKSPACE" then
            self.input_buf = utf8_pop_char(self.input_buf)
            self.sp_query = self.input_buf
        elseif k == "CTRL_U" then
            self.input_buf = ""
            self.sp_query = ""
        elseif k == "CTRL_W" then
            self.input_buf = self.input_buf:gsub("%s*%S+$", "")
            self.sp_query = self.input_buf
        elseif k == "SPACE" then
            self.input_buf = self.input_buf .. " "
            self.sp_query = self.input_buf
        elseif #k >= 1
            and not k:match("^CTRL_")
            and not (k:match("^[A-Z_]+$") and #k > 1) then
            self.input_buf = self.input_buf .. k
            self.sp_query = self.input_buf
        end
        self.needs_render = true
        return
    end

    -- RESULTS sub-mode
    if k == "ESC" or k == "q" then
        self.mode = "NORMAL"
        self.mode_sub = nil
        self.needs_render = true
        self.status_msg = "Search panel closed."
    elseif k == "ENTER" or k == "o" then
        local r = self.sp_results[self.sp_idx]
        if r then
            self.mode = "NORMAL"
            self.mode_sub = nil
            self:navigate_to(r.url)
        end
    elseif k == "j" or k == "DOWN" then
        if self.sp_idx < #self.sp_results then
            self.sp_idx = self.sp_idx + 1
            self:fetch_search_preview(self.sp_results[self.sp_idx].url)
        end
    elseif k == "k" or k == "UP" then
        if self.sp_idx > 1 then
            self.sp_idx = self.sp_idx - 1
            self:fetch_search_preview(self.sp_results[self.sp_idx].url)
        end
    elseif k == "d" then
        -- Scroll preview pane down
        if self.sp_preview_doc then
            local max_scroll = math.max(
                1, #self.sp_preview_doc.lines - view_h + 1
            )
            self.sp_preview_scroll = math.min(
                max_scroll, self.sp_preview_scroll + math.floor(view_h / 2)
            )
        end
    elseif k == "u" then
        -- Scroll preview pane up
        self.sp_preview_scroll = math.max(
            1, self.sp_preview_scroll - math.floor(view_h / 2)
        )
    elseif k == "D" then
        -- Scroll preview pane down full page
        if self.sp_preview_doc then
            local max_scroll = math.max(
                1, #self.sp_preview_doc.lines - view_h + 1
            )
            self.sp_preview_scroll = math.min(
                max_scroll, self.sp_preview_scroll + view_h
            )
        end
    elseif k == "U" then
        -- Scroll preview pane up full page
        self.sp_preview_scroll = math.max(1, self.sp_preview_scroll - view_h)
    elseif k == "s" or k == "/" then
        -- Re-enter typing mode for a new search
        self.mode_sub = "TYPING"
        self.input_buf = self.sp_query
    elseif k == "g" then
        self.sp_preview_scroll = 1
    elseif k == "G" then
        if self.sp_preview_doc then
            local max_scroll = math.max(
                1, #self.sp_preview_doc.lines - view_h + 1
            )
            self.sp_preview_scroll = max_scroll
        end
    end
    self.needs_render = true
end



function Browser:render_search_panel(term_w, term_h)
    local buf = {}
    local function emit(s) table.insert(buf, s) end
    local view_h = term_h - 4
    if view_h < 3 then view_h = 3 end

    -- Layout: each content row is "  " + left_cell + " │ " + right_cell
    -- So usable width for cells = term_w - 2 (indent) - 3 (" │ ") = term_w - 5
    local usable = math.max(15, term_w - 5)
    local left_w  = math.max(22, math.floor(usable * 0.40))
    local right_w = usable - left_w

    emit("\27[H")

    -- ── Header bar ────────────────────────────────────────────────────────────
    local mode_tag = (self.mode_sub == "TYPING")
        and "\27[1;30;43m SEARCH \27[0m"
        or  "\27[1;30;46m RESULTS \27[0m"
    local query_disp
    if self.mode_sub == "TYPING" then
        -- Show cursor after the typed text
        query_disp = "🔍 " .. self.sp_query .. "\27[7m \27[0m"
    else
        query_disp = "🔍 "
            .. (self.sp_query ~= "" and self.sp_query or "(no query)")
    end
    local header_text = mode_tag .. "  \27[1;37m"
        .. truncate(query_disp, term_w - 14) .. "\27[0m"
    local result_badge = #self.sp_results > 0
        and string.format("\27[90m%d results\27[0m", #self.sp_results)
        or ""
    local hpad = math.max(
        0, term_w - visual_len(header_text) - visual_len(result_badge) - 1
    )
    emit(header_text .. string.rep(" ", hpad) .. result_badge .. "\n")
    -- Divider aligned with content rows: 2-char indent + left_w + "─┬─" + right_w
    emit(
        "  \27[90m" .. string.rep("─", left_w) .. "─┬─"
            .. string.rep("─", right_w) .. "\27[0m\n"
    )

    -- ── Content rows ──────────────────────────────────────────────────────────
    local preview_lines = self.sp_preview_doc and self.sp_preview_doc.lines
        or {}
    local preview_total = #preview_lines
    -- Keep focused result visible (scroll results list)
    if self.sp_idx < self.sp_results_scroll then
        self.sp_results_scroll = self.sp_idx
    elseif self.sp_idx >= self.sp_results_scroll + view_h then
        self.sp_results_scroll = self.sp_idx - view_h + 1
    end

    local mid_row = math.floor(view_h / 2)
    for row = 1, view_h do
        -- LEFT: results list
        local result_idx = self.sp_results_scroll + row - 1
        local r = self.sp_results[result_idx]
        local left_cell = ""
        if r then
            local is_focused = (result_idx == self.sp_idx)
            local num_str   = string.format("%2d. ", result_idx)
            -- 2 for "▶ " or " " prefix
            local title_max = left_w - #num_str - 2
            if is_focused then
                left_cell = "\27[1;33m▶ " .. num_str
                    .. truncate(r.title, title_max) .. "\27[0m"
            else
                left_cell = "  \27[90m" .. num_str .. "\27[0m"
                    .. truncate(r.title, title_max)
            end
        elseif self.sp_loading and #self.sp_results == 0 and row == mid_row then
            left_cell = "⏳ Searching…"
        elseif #self.sp_results == 0 and row == mid_row then
            -- Only show "No results" in RESULTS mode (after a search was
            -- submitted)
            -- In TYPING mode, show a helpful prompt instead
            if self.mode_sub == "RESULTS" and self.sp_query ~= "" then
                left_cell = "\27[90mNo results for: "
                    .. truncate(self.sp_query, left_w - 17) .. "\27[0m"
            elseif self.mode_sub == "TYPING" or self.sp_query == "" then
                left_cell = "\27[90mType query below & press Enter\27[0m"
            end
        end

        -- RIGHT: preview pane
        local right_cell = ""
        local pl_idx = self.sp_preview_scroll + row - 1
        local pl = preview_lines[pl_idx]
        if pl then
            right_cell = truncate(pl, right_w)
        elseif self.sp_loading and row == mid_row then
            right_cell = "\27[90m⏳ Loading preview…\27[0m"
        elseif preview_total == 0
            and #self.sp_results > 0
            and row == mid_row then
            right_cell = "\27[90m(no preview available)\27[0m"
        end

        -- Pad & emit row (2-char indent + left_w + " │ " + right_w)
        local lv   = visual_len(left_cell)
        local lpad = string.rep(" ", math.max(0, left_w - lv))
        local rv   = visual_len(right_cell)
        local rpad = string.rep(" ", math.max(0, right_w - rv))
        emit(
            "  " .. left_cell .. lpad .. " \27[90m│\27[0m " .. right_cell
                .. rpad .. "\n"
        )
    end

    -- ── Status / input bar ────────────────────────────────────────────────────
    emit(
        "  \27[90m" .. string.rep("─", left_w) .. "─┴─"
            .. string.rep("─", right_w) .. "\27[0m\n"
    )
    local status_line
    if self.mode_sub == "TYPING" then
        -- Show an explicit input prompt at the bottom (like the omnibox)
        local prompt_str = "🔍 " .. self.sp_query .. "\27[7m \27[0m"
        local tip =
            "  \27[90m[Enter] search  [Ctrl-U] clear  [Esc] cancel\27[0m"
        local prompt_vlen = visual_len(prompt_str)
        local tip_vlen    = visual_len(tip)
        local gap = math.max(1, term_w - prompt_vlen - tip_vlen - 1)
        status_line = "\27[1;37m" .. prompt_str .. "\27[0m"
            .. string.rep(" ", gap) .. tip
    else
        local scroll_info = preview_total > 0
            and string.format(
                "  \27[90mpreview %d/%d\27[0m",
                self.sp_preview_scroll, math.max(1, preview_total)
            )
            or ""
        local hint =
            "\27[90m[j/k] select  [Enter] open  [d/u] scroll  [s] new  [Esc] close\27[0m"
            .. scroll_info
        local hpad2 = math.max(0, term_w - visual_len(hint) - 1)
        status_line = hint .. string.rep(" ", hpad2)
    end
    emit(status_line)

    local frame = table.concat(buf)
    if self.sync_updates then
        io.write("\27[?2026h" .. frame .. "\27[?2026l")
    else
        io.write(frame)
    end
    io.flush()
end


function Browser:render()
    self.needs_render = false
    local term_w, term_h = get_terminal_size()
    if self.mode == "SEARCH_PANEL" then
        self:render_search_panel(term_w, term_h)
        return
    end
    if self.last_term_w
        and self.last_term_w > 0
        and term_w ~= self.last_term_w
        and self.raw_html
        and #self.raw_html > 0 then
        self:reflow(term_w)
    end
    local view_h = term_h - 4
    if view_h < 5 then view_h = 5 end

    local buf = {}
    local function emit(str) table.insert(buf, str) end

    emit("\27[H")

    local is_https = self.url:match("^https://")
    local security_badge = is_https and "\27[32m[🔒 HTTPS]\27[0m"
        or "\27[33m[🌐 HTTP]\27[0m"
    if self.url:match("^about:") then
        security_badge = "\27[36m[⚙ LOCAL]\27[0m"
    end

    local nav_icons = string.format(
        "\27[1;36m[◄ %d/%d ►]\27[0m \27[1;32m[⟳]\27[0m",
        self.history_idx, #self.history
    )
    local title_disp = truncate(self.doc and self.doc.title or "weblite", 25)
    local url_disp = truncate(self.url, term_w - 45)

    local header_text = string.format(
        " %s  \27[1;37m%s\27[0m \27[90m─\27[0m \27[34;4m%s\27[0m",
        nav_icons, title_disp, url_disp
    )
    local header_vlen = visual_len(header_text)
    local padding = math.max(
        0, term_w - header_vlen - visual_len(security_badge) - 1
    )
    emit(header_text .. string.rep(" ", padding) .. security_badge .. "\n")
    emit("\27[90m" .. string.rep("─", term_w) .. "\27[0m\n")

    local total_lines = (self.doc and #self.doc.lines) or 0
    if self.mode == "HINT" then
        self:build_hints(view_h)
    end

    for row = 1, view_h do
        local line_idx = self.scroll_y + row - 1
        if line_idx <= total_lines then
            local raw_line = self.doc.lines[line_idx] or ""
            local display_line = raw_line

            local active_query = (self.mode == "SEARCH") and self.input_buf
                or self.search_query
            if #active_query > 0 then
                local is_active_line = (
                    #self.search_matches > 0
                        and self.search_matches[self.search_match_idx]
                            == line_idx
                )
                local esc_pat = active_query:gsub(
                    "[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%1"
                )
                local hl_color = is_active_line and "\27[7;1;32m%1\27[0m"
                    or "\27[7;33m%1\27[0m"
                display_line = display_line:gsub(
                    "(" .. esc_pat .. ")", hl_color
                )
            end

            if self.mode == "HINT" then
                for hint_key, link_idx in pairs(self.hint_map) do
                    if #hint_key == 1 then
                        local l = self.doc.links[link_idx]
                        if l and l.line_idx == line_idx then
                            display_line = display_line:gsub(
                                "%[" .. l.id .. "%]",
                                string.format(
                                    "\27[1;30;43m[%s]\27[0m", hint_key
                                )
                            )
                        end
                    end
                end
            else
                display_line = display_line:gsub("%[(%d+)%]", function(id_str)
                    local id = tonumber(id_str)
                    if id and id == self.selected_link_idx then
                        return string.format("\27[7;1;33m[▶ %d ◀]\27[0m", id)
                    else
                        return string.format("\27[1;36m[%d]\27[0m", id)
                    end
                end)
            end

            local clean_len = visual_len(display_line)
            if clean_len < term_w then
                emit(
                    "  " .. display_line
                        .. string.rep(" ", term_w - clean_len - 2) .. "\n"
                )
            else
                emit("  " .. truncate(display_line, term_w - 2) .. "\n")
            end
        else
            emit("\27[90m~" .. string.rep(" ", term_w - 1) .. "\27[0m\n")
        end
    end

    emit("\27[90m" .. string.rep("─", term_w) .. "\27[0m\n")

    local pct = total_lines > 0
        and math.floor(
            (self.scroll_y / math.max(1, total_lines - view_h + 1)) * 100
        )
        or 0
    if pct > 100 then pct = 100 end
    local pos_info = string.format(
        "Line %d/%d (%d%%)", self.scroll_y, total_lines, pct
    )

    if self.mode == "COMMAND" or self.mode == "INPUT" then
        local prompt_disp = self.input_prompt .. self.input_buf
        local badge = ""
        if self.input_buf:match("^https?://")
            or self.input_buf:match("%.[%w]+") then
            badge = " \27[32m[🌐 Direct URL]\27[0m"
        elseif #self.input_buf > 0 then
            badge = " \27[33m[🔍 DuckDuckGo]\27[0m"
        end

        local prompt_vlen = visual_len(prompt_disp) + visual_len(badge)
        local pad = math.max(0, term_w - prompt_vlen - 1)
        emit(
            "\27[1;37m" .. prompt_disp .. "\27[7m \27[0m" .. badge
                .. string.rep(" ", pad)
        )
    elseif self.mode == "SEARCH" then
        local prompt_disp = "/" .. self.input_buf
        local badge = ""
        if #self.input_buf > 0 then
            if #self.search_matches > 0 then
                badge = string.format(
                    " \27[1;32m[%d/%d matches]\27[0m",
                    self.search_match_idx, #self.search_matches
                )
            else
                badge = " \27[1;31m[Pattern not found]\27[0m"
            end
        end
        local prompt_vlen = visual_len(prompt_disp) + visual_len(badge)
        local pad = math.max(0, term_w - prompt_vlen - 1)
        emit(
            "\27[1;33m" .. prompt_disp .. "\27[7m \27[0m" .. badge
                .. string.rep(" ", pad)
        )
    elseif self.mode == "HINT" then
        local hint_prompt = (self.hint_action == "YANK")
            and "-- YANK HINT MODE -- Type letter [A-Z] to copy link URL to clipboard, or <Esc> to cancel."
            or "-- HINT MODE -- Type letter [A-Z] to follow link, or <Esc> to cancel."
        local pad = math.max(0, term_w - visual_len(hint_prompt) - 1)
        emit(
            "\27[1;30;43m " .. hint_prompt .. " \27[0m" .. string.rep(" ", pad)
        )
    else
        local mode_tag = "\27[1;30;46m NORMAL \27[0m"
        local shortcuts =
            "\27[90m[j/k] Move [Tab] Link [f] Hint [m] Mark [yl] Yank [gx] GUI [/] Find [:] Cmd\27[0m"
        local status_left = string.format(
            "%s  \27[1;37m%s\27[0m", mode_tag, truncate(self.status_msg, 40)
        )
        local right_info = string.format("%s  %s", shortcuts, pos_info)
        local pad = math.max(
            1, term_w - visual_len(status_left) - visual_len(right_info) - 1
        )
        emit(status_left .. string.rep(" ", pad) .. right_info)
    end

    local frame = table.concat(buf)
    if self.sync_updates then
        io.write("\27[?2026h" .. frame .. "\27[?2026l")
    else
        io.write(frame)
    end
    io.flush()
end

-- =============================================================================
-- 10. Key Handling & Vim Controller
-- =============================================================================
function Browser:handle_key(k)
    if not k then return end
    self.needs_render = true

    -- Search Panel mode: delegate all keys to its own handler
    if self.mode == "SEARCH_PANEL" then
        self:handle_search_panel_key(k)
        return
    end

    local term_w, term_h = get_terminal_size()
    local view_h = term_h - 4
    if view_h < 5 then view_h = 5 end
    local total_lines = (self.doc and #self.doc.lines) or 0
    local max_scroll = math.max(1, total_lines - view_h + 1)

    -- A. COMMAND / INPUT / OMNIBOX MODE

    if self.mode == "COMMAND" or self.mode == "INPUT" then
        if k == "ESC" then
            self.mode = "NORMAL"
            self.status_msg = "Cancelled."
        elseif k == "ENTER" then
            local cmd = self.input_buf:match("^%s*(.-)%s*$")
            self.mode = "NORMAL"
            if cmd == "q" or cmd == "quit" then
                self.running = false
            elseif cmd == "home" then
                self:navigate_to("about:home")
            elseif cmd == "help" or cmd == "h" then
                self:navigate_to("about:help")
            elseif cmd == "b" or cmd == "bookmarks" then
                self:navigate_to("about:bookmarks")
            elseif cmd == "history" or cmd == "hist" then
                self:navigate_to("about:history")
            elseif cmd == "links" then
                self:show_links()
            elseif cmd == "back" then
                self:history_back()
            elseif cmd == "forward" then
                self:history_forward()
            elseif cmd == "stop" then
                self.status_msg = "No active request."
            elseif cmd == "images" or cmd == "image" then
                local target = self.doc
                    and self.doc.links
                    and self.doc.links[self.selected_link_idx]
                if target and target.is_image then
                    local term_w, term_h = get_terminal_size()
                    local ok, err = self:preview_image(
                        target.href, term_w, term_h
                    )
                    self.status_msg = ok and "Image preview closed." or err
                else
                    self.status_msg = "Focus an image link first."
                end
            elseif cmd == "toc" then
                self:show_toc()
            elseif cmd == "reader auto"
                or cmd == "autoreader"
                or cmd == "set autoreader" then
                self.auto_reader = not self.auto_reader
                self.status_msg = string.format(
                    "Auto-reader mode: %s", self.auto_reader and "ON" or "OFF"
                )
            elseif cmd == "reader" or cmd == "rdr" then
                self:toggle_reader_mode()
            elseif cmd == "yl" or cmd == "yanklink" then
                self:yank_link()
            elseif cmd == "mark"
                or cmd:match("^mark%s*(.*)")
                or cmd == "bookmark"
                or cmd:match("^bookmark%s*(.*)") then
                local custom_title = cmd:match("^mark%s+(.+)")
                    or cmd:match("^bookmark%s+(.+)")
                local title = custom_title
                    or (
                        self.doc
                            and self.doc.title
                            and self.doc.title ~= ""
                            and self.doc.title
                            or self.url
                    )
                M.add_bookmark(self.url, title)
                self.status_msg = "Bookmarked: " .. truncate(title, 40)
            elseif cmd == "gx"
                or cmd == "gui"
                or cmd == "browse"
                or cmd:match("^gx%s+(.+)") then
                local url_override = cmd:match("^gx%s+(.+)")
                local target_link = (
                    self.doc
                        and self.doc.links
                        and self.doc.links[self.selected_link_idx]
                )
                local target_url = url_override
                    or (
                        (target_link and target_link.href) and target_link.href
                            or self.url
                    )
                M.open_in_external_browser(target_url)
                self.status_msg = "Opened in external browser: "
                    .. truncate(target_url, 40)
            elseif cmd:match("^w%s+(.+)") or cmd:match("^write%s+(.+)") then
                local filepath = cmd:match("^w%s+(.+)")
                    or cmd:match("^write%s+(.+)")
                filepath = filepath:match("^%s*(.-)%s*$")
                local f, err = io.open(filepath, "w")
                if not f then
                    self.status_msg = string.format(
                        "Error saving file: %s", tostring(err)
                    )
                else
                    if filepath:match("%.html?$")
                        and self.raw_html
                        and #self.raw_html > 0 then
                        f:write(self.raw_html)
                    elseif self.doc and self.doc.lines then
                        for _, line in ipairs(self.doc.lines) do
                            f:write(line .. "\n")
                        end
                    end
                    f:close()
                    self.status_msg = string.format(
                        "Saved document to: %s", filepath
                    )
                end
            elseif cmd:match("^%d+$") then
                local lid = tonumber(cmd)
                local target_link = nil
                if self.doc and #self.doc.links > 0 then
                    for idx, l in ipairs(self.doc.links) do
                        if l.id == lid then
                            target_link = l
                            self.selected_link_idx = idx
                            break
                        end
                    end
                end
                if target_link and target_link.href then
                    self:navigate_to(target_link.href)
                else
                    self.status_msg = string.format("Link [%d] not found.", lid)
                end
            elseif cmd == "r" or cmd == "reload" then
                self:reload()
            elseif cmd:match("^open%s+(.+)") or cmd:match("^o%s+(.+)") then
                local url_target = cmd:match("^open%s+(.+)")
                    or cmd:match("^o%s+(.+)")
                self:navigate_to(url_target)
            elseif #cmd > 0 then
                self:navigate_to(cmd)
            end
        elseif k == "BACKSPACE" then
            self.input_buf = utf8_pop_char(self.input_buf)
        elseif k == "CTRL_U" then
            self.input_buf = ""
        elseif k == "CTRL_W" then
            self.input_buf = self.input_buf:gsub("%s*%S+$", "")
        elseif k == "SPACE" or k == " " then
            self.input_buf = self.input_buf .. " "
        elseif #k >= 1
            and not k:match("^CTRL_")
            and not (k:match("^[A-Z_]+$") and #k > 1) then
            self.input_buf = self.input_buf .. k
        end
        return
    end

    -- B. SEARCH MODE (/)
    if self.mode == "SEARCH" then
        if k == "ESC" then
            self.mode = "NORMAL"
            self.scroll_y = self.search_pre_scroll or self.scroll_y
            self:update_search_matches(self.search_query)
            self.status_msg = "Search cancelled."
        elseif k == "ENTER" then
            self.mode = "NORMAL"
            self.search_query = self.input_buf
            self:update_search_matches(self.search_query)
            if #self.search_matches > 0 then
                self.search_match_idx = 1
                local target_line = self.search_matches[1]
                self.scroll_y = math.max(
                    1,
                    math.min(max_scroll, target_line - math.floor(view_h / 3))
                )
                self.status_msg = string.format(
                    "Match 1/%d for '%s'", #self.search_matches,
                    self.search_query
                )
            else
                self.status_msg = string.format(
                    "Pattern not found: '%s'", self.search_query
                )
            end
        else
            if k == "BACKSPACE" then
                self.input_buf = utf8_pop_char(self.input_buf)
            elseif k == "SPACE" or k == " " then
                self.input_buf = self.input_buf .. " "
            elseif #k >= 1
                and not k:match("^CTRL_")
                and not (k:match("^[A-Z_]+$") and #k > 1) then
                self.input_buf = self.input_buf .. k
            end
            -- Live incsearch match updating
            self:update_search_matches(self.input_buf)
            if #self.search_matches > 0 then
                local target_line = self.search_matches[1]
                self.scroll_y = math.max(
                    1,
                    math.min(max_scroll, target_line - math.floor(view_h / 3))
                )
            else
                self.scroll_y = self.search_pre_scroll or self.scroll_y
            end
        end
        return
    end

    -- C. VIMIUM HINT MODE (f / yf)
    if self.mode == "HINT" then
        if k == "ESC" then
            self.mode = "NORMAL"
            self.hint_action = nil
            self.status_msg = "Hint mode cancelled."
            return
        end

        local upper_k = k:upper()
        local matched_link_idx = self.hint_map[upper_k] or self.hint_map[k]
        if matched_link_idx
            and self.doc
            and self.doc.links[matched_link_idx] then
            local target = self.doc.links[matched_link_idx].href
            self.mode = "NORMAL"
            if self.hint_action == "YANK" then
                self.hint_action = nil
                self:yank_link(target)
            else
                self.hint_action = nil
                self:navigate_to(target)
            end
        else
            self.mode = "NORMAL"
            self.hint_action = nil
            self.status_msg = "Invalid hint key."
        end
        return
    end

    -- D. NORMAL MODE (Vim Navigation)
    if k:match("^[1-9]$") and not self.pending_key then
        self.count_prefix = self.count_prefix * 10 + tonumber(k)
        return
    elseif k == "0" and self.count_prefix > 0 and not self.pending_key then
        self.count_prefix = self.count_prefix * 10
        return
    end

    local has_count = (self.count_prefix > 0)
    local count = has_count and self.count_prefix or 1
    self.count_prefix = 0

    if self.pending_key == "g" then
        self.pending_key = nil
        if k == "g" then
            self.scroll_y = 1
            self.status_msg = "Jumped to top."
            return
        elseif k == "h" then
            self:navigate_to("about:home")
            self.status_msg = "Navigated to Home."
            return
        elseif k == "H" then
            self:navigate_to("about:history")
            self.status_msg = "Navigated to History."
            return
        elseif k == "b" then
            self:navigate_to("about:bookmarks")
            self.status_msg = "Navigated to Bookmarks."
            return
        elseif k == "r" or k == "R" then
            self:toggle_reader_mode()
            return
        elseif k == "t" or k == "T" then
            self:show_toc()
            return
        elseif k == "l" or k == "L" then
            self:show_links()
            return
        elseif k == "i" or k == "I" then
            local target = self.doc
                and self.doc.links
                and self.doc.links[self.selected_link_idx]
            if target and (target.is_image or is_image_url(target.href)) then
                local term_w, term_h = get_terminal_size()
                local ok, err = self:preview_image(target.href, term_w, term_h)
                self.status_msg = ok and "Image preview closed." or err
            else
                self.status_msg = "Focus an image link first."
            end
            return
        elseif k == "]" then
            self:jump_heading_next()
            return
        elseif k == "[" then
            self:jump_heading_prev()
            return
        elseif k == "x" then
            local target_link = (
                self.doc
                    and self.doc.links
                    and self.doc.links[self.selected_link_idx]
            )
            local target_url = (target_link and target_link.href)
                and target_link.href
                or self.url
            M.open_in_external_browser(target_url)
            self.status_msg = "Opened in external browser: "
                .. truncate(target_url, 40)
            return
        end
    end

    if self.pending_key == "y" then
        self.pending_key = nil
        if k == "y" then
            self:yank_url()
            return
        elseif k == "l" then
            self:yank_link()
            return
        elseif k == "f" then
            if self.doc and #self.doc.links > 0 then
                self.mode = "HINT"
                self.hint_action = "YANK"
                self.status_msg =
                    "Yank Hint mode: Press letter to copy link URL."
            else
                self.status_msg = "No links on current page."
            end
            return
        else
            self.status_msg = "Unknown yank command: y" .. tostring(k)
            return
        end
    end

    if self.pending_key == "z" then
        self.pending_key = nil
        if k == "z" then
            local target_line = self.scroll_y
            local l = self.doc
                and self.doc.links
                and self.doc.links[self.selected_link_idx]
            if l and l.line_idx and l.line_idx > 0 then
                target_line = l.line_idx
            end
            self.scroll_y = math.max(
                1, math.min(max_scroll, target_line - math.floor(view_h / 2))
            )
            self.status_msg = string.format(
                "Centered at line %d.", self.scroll_y
            )
            return
        end
    end

    if k == "j" or k == "DOWN" then
        self.scroll_y = math.min(max_scroll, self.scroll_y + count)
    elseif k == "k" or k == "UP" then
        self.scroll_y = math.max(1, self.scroll_y - count)
    elseif k == "d" or k == "CTRL_D" then
        self.scroll_y = math.min(
            max_scroll, self.scroll_y + math.floor(view_h / 2)
        )
    elseif k == "u" or k == "CTRL_U" then
        self.scroll_y = math.max(1, self.scroll_y - math.floor(view_h / 2))
    elseif k == "CTRL_F" or k == "PAGE_DOWN" or k == "SPACE" then
        self.scroll_y = math.min(max_scroll, self.scroll_y + view_h - 1)
    elseif k == "CTRL_B" or k == "PAGE_UP" then
        self.scroll_y = math.max(1, self.scroll_y - view_h + 1)
    elseif k == "g" then
        self.pending_key = "g"
    elseif k == "z" then
        self.pending_key = "z"
    elseif k == "G" then
        self.scroll_y = max_scroll
        self.status_msg = "Jumped to bottom."
    elseif k == "H" then
        self:history_back()
    elseif k == "L" then
        self:history_forward()
    elseif k == "r" or k == "R" then
        self:reload()
    elseif k == "m" then
        local title = (self.doc and self.doc.title and self.doc.title ~= "")
            and self.doc.title
            or self.url
        M.add_bookmark(self.url, title)
        self.status_msg = "Bookmarked: " .. truncate(title, 40)
    elseif k == "x" then
        local target_link = (
            self.doc
                and self.doc.links
                and self.doc.links[self.selected_link_idx]
        )
        local target_url = (target_link and target_link.href)
            and target_link.href
            or self.url
        M.open_in_external_browser(target_url)
        self.status_msg = "Opened in external browser: "
            .. truncate(target_url, 40)
    elseif k == "y" then
        self.pending_key = "y"
    elseif k == "}" or k == "]]" then
        self:jump_heading_next()
    elseif k == "{" or k == "[[" then
        self:jump_heading_prev()
    elseif k == "f" then
        if self.doc and #self.doc.links > 0 then
            self.mode = "HINT"
            self.status_msg = "Hint mode: Press letter to open link."
        else
            self.status_msg = "No links on current page."
        end
    elseif k == "TAB" or k == "]" then
        if self.doc and #self.doc.links > 0 then
            local cur = self.doc.links[self.selected_link_idx]
            if not cur
                or cur.line_idx < self.scroll_y
                or cur.line_idx >= self.scroll_y + view_h then
                local found = false
                for idx, l in ipairs(self.doc.links) do
                    if l.line_idx >= self.scroll_y
                        and l.line_idx < self.scroll_y + view_h then
                        self.selected_link_idx = idx
                        found = true
                        break
                    end
                end
                if not found then
                    self.selected_link_idx = (
                        self.selected_link_idx % #self.doc.links
                    ) + 1
                end
            else
                self.selected_link_idx = (
                    self.selected_link_idx % #self.doc.links
                ) + 1
            end

            local l = self.doc.links[self.selected_link_idx]
            if l and l.line_idx > 0 then
                if l.line_idx < self.scroll_y
                    or l.line_idx >= self.scroll_y + view_h then
                    self.scroll_y = math.max(
                        1, l.line_idx - math.floor(view_h / 3)
                    )
                end
            end
            self.status_msg = string.format(
                "Focused link [%d]: %s", l.id, truncate(l.href, 50)
            )
        end
    elseif k == "SHIFT_TAB" or k == "[" then
        if self.doc and #self.doc.links > 0 then
            local cur = self.doc.links[self.selected_link_idx]
            if not cur
                or cur.line_idx < self.scroll_y
                or cur.line_idx >= self.scroll_y + view_h then
                local found = false
                for idx = #self.doc.links, 1, -1 do
                    local l = self.doc.links[idx]
                    if l.line_idx >= self.scroll_y
                        and l.line_idx < self.scroll_y + view_h then
                        self.selected_link_idx = idx
                        found = true
                        break
                    end
                end
                if not found then
                    self.selected_link_idx = self.selected_link_idx - 1
                    if self.selected_link_idx < 1 then
                        self.selected_link_idx = #self.doc.links
                    end
                end
            else
                self.selected_link_idx = self.selected_link_idx - 1
                if self.selected_link_idx < 1 then
                    self.selected_link_idx = #self.doc.links
                end
            end

            local l = self.doc.links[self.selected_link_idx]
            if l and l.line_idx > 0 then
                if l.line_idx < self.scroll_y
                    or l.line_idx >= self.scroll_y + view_h then
                    self.scroll_y = math.max(
                        1, l.line_idx - math.floor(view_h / 3)
                    )
                end
            end
            self.status_msg = string.format(
                "Focused link [%d]: %s", l.id, truncate(l.href, 50)
            )
        end
    elseif k == "ENTER" then
        if has_count and self.doc and #self.doc.links > 0 then
            local target_link = nil
            for idx, l in ipairs(self.doc.links) do
                if l.id == count then
                    target_link = l
                    self.selected_link_idx = idx
                    break
                end
            end
            if target_link and target_link.href then
                if target_link.is_image or is_image_url(target_link.href) then
                    local term_w, term_h = get_terminal_size()
                    local ok, err = self:preview_image(
                        target_link.href, term_w, term_h
                    )
                    self.status_msg = ok and "Image preview closed." or err
                else
                    self:navigate_to(target_link.href)
                end
            else
                self.status_msg = string.format("Link [%d] not found.", count)
            end
        elseif self.doc and #self.doc.links >= self.selected_link_idx then
            local l = self.doc.links[self.selected_link_idx]
            if l and l.href then
                if l.is_image or is_image_url(l.href) then
                    local term_w, term_h = get_terminal_size()
                    local ok, err = self:preview_image(l.href, term_w, term_h)
                    self.status_msg = ok and "Image preview closed." or err
                else
                    self:navigate_to(l.href)
                end
            end
        end
    elseif k == "i" or k == "I" then
        local target = self.doc
            and self.doc.links
            and self.doc.links[self.selected_link_idx]
        if target and (target.is_image or is_image_url(target.href)) then
            local term_w, term_h = get_terminal_size()
            local ok, err = self:preview_image(target.href, term_w, term_h)
            self.status_msg = ok and "Image preview closed." or err
        else
            self.status_msg = "Focus an image link first."
        end
    elseif k == "o" then
        self.mode = "INPUT"
        self.input_prompt = ":open "
        self.input_buf = ""
    elseif k == "O" then
        self.mode = "INPUT"
        self.input_prompt = ":open "
        self.input_buf = self.url
    elseif k == ":" then
        self.mode = "COMMAND"
        self.input_prompt = ":"
        self.input_buf = ""
    elseif k == "/" then
        self.mode = "SEARCH"
        self.input_buf = ""
        self.search_pre_scroll = self.scroll_y
    elseif k == "s" then
        self:open_search_panel()
    elseif k == "n" then
        if #self.search_matches > 0 then
            self.search_match_idx = (
                self.search_match_idx % #self.search_matches
            ) + 1
            local target_line = self.search_matches[self.search_match_idx]
            self.scroll_y = math.max(
                1, math.min(max_scroll, target_line - math.floor(view_h / 3))
            )
            self.status_msg = string.format(
                "Match %d/%d for '%s'", self.search_match_idx,
                #self.search_matches, self.search_query
            )
        end
    elseif k == "N" then
        if #self.search_matches > 0 then
            self.search_match_idx = self.search_match_idx - 1
            if self.search_match_idx < 1 then
                self.search_match_idx = #self.search_matches
            end
            local target_line = self.search_matches[self.search_match_idx]
            self.scroll_y = math.max(
                1, math.min(max_scroll, target_line - math.floor(view_h / 3))
            )
            self.status_msg = string.format(
                "Match %d/%d for '%s'", self.search_match_idx,
                #self.search_matches, self.search_query
            )
        end
    elseif k == "ESC" then
        self.search_query = ""
        self.search_matches = {}
        self.pending_key = nil
        self.count_prefix = 0
        self.status_msg = "Cleared search."
    elseif k == "q" then
        self.running = false
    elseif k == "?" or k == "h" then
        self:navigate_to("about:help")
    end
end

function Browser:run()
    if not enable_raw_mode() then
        io.stderr:write("Error: Failed to enable terminal raw mode.\n")
        return 1
    end

    local ok, err = pcall(function()
        self:load_url(self.url)

        while self.running do
            if self.needs_render then
                self:render()
            end
            local k = read_key(50)
            if k then
                self:handle_key(k)
            end
        end
    end)
    disable_raw_mode()
    if not ok then
        io.stderr:write("weblite error: " .. tostring(err) .. "\n")
        return 1
    end
    return 0
end

M.Browser = Browser

-- =============================================================================
-- 11. Headless Dump Mode & CLI Entry Point
-- =============================================================================
local function dump_page(url, max_width, insecure)
    max_width = max_width or 80
    local resolved, _ = smart_resolve_input(url)
    if is_image_url(resolved) then
        local renderer = find_image_renderer()
        if not renderer then
            print("Install chafa or viu to display images in terminal.")
            return
        end
        local path = resolved
        if resolved:match("^file://") then
            path = resolved:gsub("^file:///?", "")
            if is_windows and path:match("^/[A-Za-z]:") then
                path = path:sub(2)
            end
            path = path:gsub("/", is_windows and "\\" or "/")
        elseif resolved:match("^https?://") then
            local ext = resolved:match("%.([%w]+)%?")
                or resolved:match("%.([%w]+)$")
                or "img"
            path = image_cache_dir() .. (is_windows and "\\" or "/")
                .. image_cache_key(resolved) .. "." .. ext:lower()
            local f = io.open(path, "rb")
            if f then
                f:close()
            else
                local ok, status = download_image(resolved, path, nil, insecure)
                if not ok then
                    print("Failed to download image: " .. tostring(status))
                    return
                end
            end
        end
        local render_cmd = (renderer == "chafa")
            and string.format(
                "chafa --format symbols --colors 256 --size %dx24 %s",
                math.max(20, max_width - 4),
                shell_quote(path)
            )
            or string.format(
                "viu -w %d %s", math.max(20, max_width - 4), shell_quote(path)
            )
        local pipe = io.popen(render_cmd, "r")
        if pipe then
            local out = pipe:read("*a")
            pipe:close()
            if out and #out > 0 then io.write(out) end
        end
        return
    end

    local html, code = fetch_url(resolved, insecure)
    local doc = M.render_html_to_document(html, resolved, max_width)

    print(string.format("=== %s (%s) ===\n", doc.title, resolved))
    for _, l in ipairs(doc.lines) do
        print(l)
    end
    if #doc.links > 0 then
        print("\n=== Hyperlinks ===")
        for _, l in ipairs(doc.links) do
            print(string.format("  [%d] %s", l.id, l.href))
        end
    end
end

M.dump_page = dump_page

local function main(args)
    args = args or {}
    local dump_target = nil
    local target_url = "about:home"
    local insecure = false
    M.debug = false

    local i = 1
    while i <= #args do
        local a = args[i]
        if a == "--dump" or a == "-d" then
            i = i + 1
            dump_target = args[i] or "about:home"
        elseif a == "--insecure" or a == "--no-check-certificates" then
            insecure = true
        elseif a == "--debug" then
            M.debug = true
        elseif a == "--help" or a == "-h" then
            print(
                "weblite: Modern Vim-Driven Terminal Web Browser for LuaJIT FFI"
            )
            print("Usage:")
            print("  weblite [URL or Search Query]")
            print("  weblite --dump <URL>    (print rendered text to stdout)")
            print("  weblite --insecure      (skip HTTPS certificate verification)")
            print("  weblite --debug         (log network requests and curl errors)")
            print("  weblite --test          (run unit test suite)")
            return 0
        elseif a == "--test" or a == "-t" then
            dofile("tests/test_weblite.lua")
            return 0
        elseif not a:match("^%-") then
            target_url = a
        end
        i = i + 1
    end

    if dump_target then
        local cols, _ = get_terminal_size()
        dump_page(dump_target, cols or 80, insecure)
        return 0
    end

    local browser = Browser.new(target_url, insecure)
    return browser:run()
end

M.main = main

local is_entry_point = false
if arg and arg[0] then
    local script_name = arg[0]:match("([^/\\]+)$")
    if script_name
        and (
            script_name == "weblite.lua"
                or script_name == "weblite"
                or script_name == "wl"
        ) then
        is_entry_point = true
    end
end

if is_entry_point then
    local code = main(arg)
    os.exit(code or 0)
end

return M
