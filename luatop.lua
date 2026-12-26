--[[
    luatop.lua
    A fast, beautiful, and real-time Linux & Windows System, Hardware, & Process
    Monitor written in LuaJIT with FFI.
    Inspired by btop, htop, and bottom.

    Features:
    - Zero-Fork Telemetry Engine via direct POSIX C I/O and LuaJIT FFI:
      * CPU: Per-core & overall usage, frequency scaling (GHz), thermal sensors
        (°C).
      * Memory & Swap: RAM used/free/cached/available breakdown + Swap meter +
        rolling sparklines.
      * Storage & Disk I/O: Filesystem capacity (statvfs) + real-time Read/Write
        disk throughput.
      * Network I/O: Real-time Download/Upload bandwidth + cumulative counters +
        sparklines.
      * Process Table: Zero-fork /proc parser with greedy comm matching,
        threads, and UID caching.
      * Disk I/O per process: Real-time delta rates via /proc/[pid]/io.
    - Professional TUI Architecture:
      * Responsive 4-Pane Grid Layout: CPU | Memory & Storage | Network I/O |
        Processes.
      * Process Tree Mode (t / F5): Subtree folding/unfolding [Space/Tab] &
        aggregate metric rollups.
      * Smart Search & Filter (/): Multi-tag filtering (u:<user>, s:<state>,
        cpu>X, m>XM, text).
      * Process Inspector Modal (Enter / i): Deep inspection of memory, cmdline,
        state, I/O rates.
      * Safe Signal Dispatcher Modal (k): Interactive signal picker (SIGTERM,
        SIGKILL, SIGHUP, etc.).
      * Process Renice Modal (R): Interactive priority adjustment (-20 to 19)
        via POSIX setpriority.
      * Full SGR Mouse Support: Header click-to-sort, row click-to-select, wheel
        scroll.
      * Multiple Color Themes (T): Tokyo Night, Dracula, Nord, Monokai,
        Cyberpunk.
    - Dual-Mode Executable & Library:
      * Run directly as CLI tool: luajit luatop.lua [--test] [--theme <name>]
        [--interval <ms>] [--tree]
      * Reusable module: local luatop = require("luatop")
]]

local ffi = require("ffi")
local bit = require("bit")

local is_windows = (ffi.os == "Windows")

-- =============================================================================
-- Wall clock
-- =============================================================================
-- os.clock() is CPU time on POSIX, which barely advances while the monitor
-- sleeps, so refresh timing and every rate (CPU%, disk, network, I/O) would be
-- wrong. Windows os.clock() is wall time.
local CLOCK_MONOTONIC_IDS = { Linux = 1, OSX = 6, BSD = 4 }
local monotonic_now = os.clock

if not is_windows and CLOCK_MONOTONIC_IDS[ffi.os] then
    ffi.cdef[[
        struct luatop_timespec { long tv_sec; long tv_nsec; };
        int clock_gettime(int clock_id, struct luatop_timespec *ts);
    ]]
    local clock_id = CLOCK_MONOTONIC_IDS[ffi.os]
    local ts = ffi.new("struct luatop_timespec")

    --- Returns monotonic wall-clock seconds as a float.
    monotonic_now = function()
        if ffi.C.clock_gettime(clock_id, ts) ~= 0 then
            error("luatop: clock_gettime failed")
        end
        return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) / 1e9
    end
end

-- Shared terminal toolkit. Windows uses only its key parser, and the Win32 code
-- below for the rest.
do
    local script_dir = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$")
    if script_dir then
        package.path = script_dir .. "/?.lua;" .. package.path
    end
end
local termkit = require("termkit")

local enable_raw_mode, disable_raw_mode, suspend_raw_mode, resume_raw_mode,
    get_terminal_size, read_key
local in_raw_mode = false
local kernel32

-- =============================================================================
-- 1. FFI & OS Terminal Management (POSIX / Win32)
-- =============================================================================
-- Defined in the block below, which keeps its helpers out of the 200 locals
-- that Lua allows at the top level.
local read_console_key

do
    local KEY_POLL_MS = 10
    -- The bytes of one escape sequence arrive together, but not at once.
    local SEQUENCE_WAIT_MS = 25
    local SEQUENCE_POLL_MS = 5

    -- Without VT input, a Windows console sends one of two prefixes and a scan
    -- code for these keys.
    local SCAN_CODE_PREFIXES = { [0] = true, [224] = true }
    local SCAN_CODE_SEQUENCES = {
        [15] = "\27[Z", -- Shift+Tab
        [71] = "\27[H", -- Home
        [72] = "\27[A", -- Up
        [73] = "\27[5~", -- Page Up
        [75] = "\27[D", -- Left
        [77] = "\27[C", -- Right
        [79] = "\27[F", -- End
        [80] = "\27[B", -- Down
        [81] = "\27[6~", -- Page Down
    }

    --- Waits up to `timeout_ms` for input and returns whether there is any.
    local function wait_for_console_input(console, timeout_ms, poll_ms)
        local waited_ms = 0
        while not console.has_input() do
            if waited_ms >= timeout_ms then
                return false
            end
            console.sleep(poll_ms)
            waited_ms = waited_ms + poll_ms
        end
        return true
    end

    --- Returns whether `bytes` are the start of an escape sequence.
    local function is_partial_sequence(bytes)
        return bytes:find("^\27[%[O]?$") ~= nil
            or bytes:find("^\27%[<?[%d;]*$") ~= nil
    end

    --- Reads one key or mouse event from a Windows console, like
    --- termkit.read_key. Returns nil after `timeout_ms` and for unknown scan
    --- codes.
    -- `console` has the functions has_input(), read_byte() and sleep(ms).
    read_console_key = function(console, timeout_ms)
        if not wait_for_console_input(console, timeout_ms, KEY_POLL_MS) then
            return nil
        end
        local first = console.read_byte()
        if SCAN_CODE_PREFIXES[first] then
            local sequence = SCAN_CODE_SEQUENCES[console.read_byte()]
            return sequence and (termkit.next_token(sequence))
        end
        local bytes = string.char(first)
        while is_partial_sequence(bytes) do
            if not wait_for_console_input(
                console, SEQUENCE_WAIT_MS, SEQUENCE_POLL_MS
            ) then
                return "ESC"
            end
            bytes = bytes .. string.char(console.read_byte())
        end
        -- Some terminals send ESC O A in place of ESC [ A.
        return (termkit.next_token((bytes:gsub("^\27O", "\27["))))
    end
end

if is_windows then
    kernel32 = ffi.load("kernel32")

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
        int FlushConsoleInputBuffer(HANDLE hConsoleInput);
        void Sleep(uint32_t dwMilliseconds);
        int _kbhit(void);
        int _getch(void);

        typedef struct _FILETIME {
            uint32_t dwLowDateTime;
            uint32_t dwHighDateTime;
        } FILETIME;
        int GetSystemTimes(
            FILETIME *lpIdleTime, FILETIME *lpKernelTime, FILETIME *lpUserTime);
        void GetSystemTimeAsFileTime(FILETIME *lpSystemTimeAsFileTime);

        typedef struct _SYSTEM_INFO {
            union {
                uint32_t dwOemId;
                struct { uint16_t wProcessorArchitecture; uint16_t wReserved; };
            };
            uint32_t dwPageSize;
            void *lpMinimumApplicationAddress;
            void *lpMaximumApplicationAddress;
            uintptr_t dwActiveProcessorMask;
            uint32_t dwNumberOfProcessors;
            uint32_t dwProcessorType;
            uint32_t dwAllocationGranularity;
            uint16_t wProcessorLevel;
            uint16_t wProcessorRevision;
        } SYSTEM_INFO;
        void GetSystemInfo(SYSTEM_INFO *lpSystemInfo);

        typedef struct _MEMORYSTATUSEX {
            uint32_t dwLength;
            uint32_t dwMemoryLoad;
            uint64_t ullTotalPhys;
            uint64_t ullAvailPhys;
            uint64_t ullTotalPageFile;
            uint64_t ullAvailPageFile;
            uint64_t ullTotalVirtual;
            uint64_t ullAvailVirtual;
            uint64_t ullAvailExtendedVirtual;
        } MEMORYSTATUSEX;
        int GlobalMemoryStatusEx(MEMORYSTATUSEX *lpBuffer);

        typedef struct _PERFORMANCE_INFORMATION {
            uint32_t cb;
            size_t CommitTotal;
            size_t CommitLimit;
            size_t CommitPeak;
            size_t PhysicalTotal;
            size_t PhysicalAvailable;
            size_t SystemCache;
            size_t KernelTotal;
            size_t KernelPaged;
            size_t KernelNonpaged;
            size_t PageSize;
            uint32_t HandleCount;
            uint32_t ProcessCount;
            uint32_t ThreadCount;
        } PERFORMANCE_INFORMATION;
        int K32GetPerformanceInfo(
            PERFORMANCE_INFORMATION *pPerformanceInformation, uint32_t cb);

        typedef struct tagPROCESSENTRY32 {
            uint32_t dwSize;
            uint32_t cntUsage;
            uint32_t th32ProcessID;
            uintptr_t th32DefaultHeapID;
            uint32_t th32ModuleID;
            uint32_t cntThreads;
            uint32_t th32ParentProcessID;
            long pcPriClassBase;
            uint32_t dwFlags;
            char szExeFile[260];
        } PROCESSENTRY32;
        HANDLE CreateToolhelp32Snapshot(
            uint32_t dwFlags, uint32_t th32ProcessID);
        int Process32First(HANDLE hSnapshot, PROCESSENTRY32 *lppe);
        int Process32Next(HANDLE hSnapshot, PROCESSENTRY32 *lppe);
        int CloseHandle(HANDLE hObject);

        HANDLE OpenProcess(
            uint32_t dwDesiredAccess, int bInheritHandle, uint32_t dwProcessId);
        int TerminateProcess(HANDLE hProcess, uint32_t uExitCode);
        int ProcessIdToSessionId(uint32_t dwProcessId, uint32_t *pSessionId);

        typedef struct _UNICODE_STRING {
            uint16_t Length;
            uint16_t MaximumLength;
            uint16_t *Buffer;
        } UNICODE_STRING;
        typedef struct _SYSTEM_PROCESS_INFORMATION {
            uint32_t NextEntryOffset;
            uint32_t NumberOfThreads;
            uint64_t Reserved[3];
            FILETIME CreateTime;
            FILETIME UserTime;
            FILETIME KernelTime;
            UNICODE_STRING ImageName;
            int32_t BasePriority;
            uintptr_t UniqueProcessId;
            uintptr_t ParentProcessId;
            uint32_t HandleCount;
            uint32_t SessionId;
            uintptr_t UniqueProcessKey;
            size_t PeakVirtualSize;
            size_t VirtualSize;
            uint32_t PageFaultCount;
            size_t PeakWorkingSetSize;
            size_t WorkingSetSize;
            size_t QuotaPeakPagedPoolUsage;
            size_t QuotaPagedPoolUsage;
            size_t QuotaPeakNonPagedPoolUsage;
            size_t QuotaNonPagedPoolUsage;
            size_t PagefileUsage;
            size_t PeakPagefileUsage;
            size_t PrivatePageCount;
            int64_t ReadOperationCount;
            int64_t WriteOperationCount;
            int64_t OtherOperationCount;
            int64_t ReadTransferCount;
            int64_t WriteTransferCount;
            int64_t OtherTransferCount;
        } SYSTEM_PROCESS_INFORMATION;
        typedef struct _SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION {
            int64_t IdleTime;
            int64_t KernelTime;
            int64_t UserTime;
            int64_t Reserved1[2];
            uint32_t Reserved2;
        } SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION;
        typedef struct _SYSTEM_PAGEFILE_INFORMATION {
            uint32_t NextEntryOffset;
            uint32_t TotalSize;
            uint32_t TotalInUse;
            uint32_t PeakUsage;
            UNICODE_STRING PageFileName;
        } SYSTEM_PAGEFILE_INFORMATION;
        int32_t NtQuerySystemInformation(
            int SystemInformationClass, void *SystemInformation,
            uint32_t SystemInformationLength, uint32_t *ReturnLength);
        int32_t NtQueryInformationProcess(
            HANDLE ProcessHandle, int ProcessInformationClass,
            void *ProcessInformation, uint32_t ProcessInformationLength,
            uint32_t *ReturnLength);

        typedef struct _MIB_IF_ROW2 {
            uint64_t InterfaceLuid;
            uint32_t InterfaceIndex;
            uint8_t InterfaceGuid[16];
            uint16_t Alias[257];
            uint16_t Description[257];
            uint32_t PhysicalAddressLength;
            uint8_t PhysicalAddress[32];
            uint8_t PermanentPhysicalAddress[32];
            uint32_t Mtu;
            uint32_t Type;
            uint32_t TunnelType;
            uint32_t MediaType;
            uint32_t PhysicalMediumType;
            uint32_t AccessType;
            uint32_t DirectionType;
            uint8_t InterfaceAndOperStatusFlags;
            uint32_t OperStatus;
            uint32_t AdminStatus;
            uint32_t MediaConnectState;
            uint8_t NetworkGuid[16];
            uint32_t ConnectionType;
            uint64_t TransmitLinkSpeed;
            uint64_t ReceiveLinkSpeed;
            uint64_t InOctets;
            uint64_t InPacketCounters[8];
            uint64_t OutOctets;
            uint64_t OutPacketCounters[8];
        } MIB_IF_ROW2;
        typedef struct _MIB_IF_TABLE2 {
            uint32_t NumEntries;
            MIB_IF_ROW2 Table[1];
        } MIB_IF_TABLE2;
        uint32_t GetIfTable2(MIB_IF_TABLE2 **Table);
        void FreeMibTable(void *Memory);
        int WideCharToMultiByte(
            uint32_t CodePage, uint32_t dwFlags,
            const uint16_t *lpWideCharStr, int cchWideChar,
            char *lpMultiByteStr, int cbMultiByte,
            const char *lpDefaultChar, int *lpUsedDefaultChar);

        int GetDiskFreeSpaceExA(
            const char *lpDirectoryName, uint64_t *lpFreeBytesAvailableToCaller,
            uint64_t *lpTotalNumberOfBytes, uint64_t *lpTotalNumberOfFreeBytes);
        uint32_t GetLogicalDriveStringsA(
            uint32_t nBufferLength, char *lpBuffer);
        uint32_t GetDriveTypeA(const char *lpRootPathName);

        typedef struct _DISK_PERFORMANCE {
            int64_t BytesRead;
            int64_t BytesWritten;
            int64_t ReadTime;
            int64_t WriteTime;
            int64_t IdleTime;
            uint32_t ReadCount;
            uint32_t WriteCount;
            uint32_t QueueDepth;
            uint32_t SplitCount;
            int64_t QueryTime;
            uint32_t StorageDeviceNumber;
            uint16_t StorageManagerName[8];
        } DISK_PERFORMANCE;
        HANDLE CreateFileA(
            const char *lpFileName, uint32_t dwDesiredAccess,
            uint32_t dwShareMode, void *lpSecurityAttributes,
            uint32_t dwCreationDisposition, uint32_t dwFlagsAndAttributes,
            HANDLE hTemplateFile);
        int DeviceIoControl(
            HANDLE hDevice, uint32_t dwIoControlCode, void *lpInBuffer,
            uint32_t nInBufferSize, void *lpOutBuffer, uint32_t nOutBufferSize,
            uint32_t *lpBytesReturned, void *lpOverlapped);
        uint32_t GetLastError(void);

        typedef struct _PDH_FMT_COUNTERVALUE_ITEM_A {
            char *szName;
            struct {
                uint32_t CStatus;
                double doubleValue;
            } FmtValue;
        } PDH_FMT_COUNTERVALUE_ITEM_A;
        int32_t PdhOpenQueryA(
            const char *szDataSource, uintptr_t dwUserData, void **phQuery);
        int32_t PdhAddEnglishCounterA(
            void *hQuery, const char *szFullCounterPath, uintptr_t dwUserData,
            void **phCounter);
        int32_t PdhCollectQueryData(void *hQuery);
        int32_t PdhGetFormattedCounterArrayA(
            void *hCounter, uint32_t dwFormat, uint32_t *lpdwBufferSize,
            uint32_t *lpdwItemCount, PDH_FMT_COUNTERVALUE_ITEM_A *ItemBuffer);
        int32_t PdhCloseQuery(void *hQuery);

        typedef struct _OSVERSIONINFOW {
            uint32_t dwOSVersionInfoSize;
            uint32_t dwMajorVersion;
            uint32_t dwMinorVersion;
            uint32_t dwBuildNumber;
            uint32_t dwPlatformId;
            uint16_t szCSDVersion[128];
        } OSVERSIONINFOW;
        void RtlGetVersion(OSVERSIONINFOW *lpVersionInformation);

        typedef void *HKEY;
        typedef unsigned long DWORD;
        typedef unsigned char BYTE;
        long RegOpenKeyExA(
            HKEY hKey, const char *lpSubKey, DWORD ulOptions, DWORD samDesired,
            HKEY *phkResult);
        long RegQueryValueExA(
            HKEY hKey, const char *lpValueName, DWORD *lpReserved,
            DWORD *lpType, BYTE *lpData, DWORD *lpcbData);
        long RegCloseKey(HKEY hKey);
    ]]

    local orig_in_mode = ffi.new("uint32_t[1]")
    local orig_out_mode = ffi.new("uint32_t[1]")

    enable_raw_mode = function()
        local hIn = kernel32.GetStdHandle(0xFFFFFFF6)
        local hOut = kernel32.GetStdHandle(0xFFFFFFF5)
        if kernel32.GetConsoleMode(hIn, orig_in_mode) == 0 then
            io.write("\27[?1049h\27[?25l")
            io.flush()
            in_raw_mode = true
            return false
        end
        kernel32.GetConsoleMode(hOut, orig_out_mode)
        kernel32.SetConsoleOutputCP(65001)
        -- ENABLE_VIRTUAL_TERMINAL_PROCESSING
        local raw_out = bit.bor(orig_out_mode[0], 0x0004)
        -- DISABLE_NEWLINE_AUTO_RETURN
        raw_out = bit.bor(raw_out, 0x0008)
        -- Clear ENABLE_WRAP_AT_EOL_OUTPUT
        raw_out = bit.band(raw_out, bit.bnot(0x0002))
        kernel32.SetConsoleMode(hOut, raw_out)
        local raw_mode = bit.band(
            orig_in_mode[0], bit.bnot(0x0001 + 0x0002 + 0x0004)
        )
        raw_mode = bit.bor(raw_mode, 0x0200)
        kernel32.SetConsoleMode(hIn, raw_mode)
        in_raw_mode = true
        io.write("\27[?1049h\27[?25l\27[?7l\27[?1000h\27[?1006h")
        io.flush()
        return true
    end

    disable_raw_mode = function()
        if in_raw_mode then
            io.write("\27[?1006l\27[?1000l\27[?7h\27[?1049l\27[?25h\27[0m")
            io.flush()
            local hIn = kernel32.GetStdHandle(0xFFFFFFF6)
            local hOut = kernel32.GetStdHandle(0xFFFFFFF5)
            if orig_in_mode[0] ~= 0 then
                kernel32.SetConsoleMode(hIn, orig_in_mode[0])
            end
            if orig_out_mode[0] ~= 0 then
                kernel32.SetConsoleMode(hOut, orig_out_mode[0])
            end
            in_raw_mode = false
        end
    end

    suspend_raw_mode = function()
        if in_raw_mode then
            local hIn = kernel32.GetStdHandle(0xFFFFFFF6)
            local hOut = kernel32.GetStdHandle(0xFFFFFFF5)
            if orig_in_mode[0] ~= 0 then
                kernel32.SetConsoleMode(hIn, orig_in_mode[0])
            end
            if orig_out_mode[0] ~= 0 then
                kernel32.SetConsoleMode(hOut, orig_out_mode[0])
            end
            pcall(function() kernel32.FlushConsoleInputBuffer(hIn) end)
            io.write("\27[?25h\27[?7h")
            io.flush()
        end
    end

    resume_raw_mode = function()
        if in_raw_mode then
            local hIn = kernel32.GetStdHandle(0xFFFFFFF6)
            local hOut = kernel32.GetStdHandle(0xFFFFFFF5)
            -- ENABLE_VIRTUAL_TERMINAL_PROCESSING
            local raw_out = bit.bor(orig_out_mode[0], 0x0004)
            -- DISABLE_NEWLINE_AUTO_RETURN
            raw_out = bit.bor(raw_out, 0x0008)
            -- Clear ENABLE_WRAP_AT_EOL_OUTPUT
            raw_out = bit.band(raw_out, bit.bnot(0x0002))
            kernel32.SetConsoleMode(hOut, raw_out)
            local raw_mode = bit.band(
                orig_in_mode[0], bit.bnot(0x0001 + 0x0002 + 0x0004)
            )
            raw_mode = bit.bor(raw_mode, 0x0200)
            kernel32.SetConsoleMode(hIn, raw_mode)
            pcall(function() kernel32.FlushConsoleInputBuffer(hIn) end)
            io.write("\27[?25l\27[?7l")
            io.flush()
        end
    end

    get_terminal_size = function()
        local csbi = ffi.new("CONSOLE_SCREEN_BUFFER_INFO")
        local hOut = kernel32.GetStdHandle(0xFFFFFFF5)
        if kernel32.GetConsoleScreenBufferInfo(hOut, csbi) ~= 0 then
            local w = csbi.srWindow.Right - csbi.srWindow.Left + 1
            local h = csbi.srWindow.Bottom - csbi.srWindow.Top + 1
            if w > 0 and h > 0 then return tonumber(w), tonumber(h) end
        end
        return 100, 30
    end

    local console = {
        has_input = function()
            return ffi.C._kbhit() ~= 0
        end,
        read_byte = function()
            return ffi.C._getch()
        end,
        sleep = function(milliseconds)
            kernel32.Sleep(milliseconds)
        end,
    }

    --- Reads one key from a pipe or file. Returns "EOF" at its end.
    local function read_piped_key()
        local character = io.read(1)
        if not character then
            return "EOF"
        end
        return (termkit.next_token(character))
    end

    read_key = function(timeout_ms)
        local input = kernel32.GetStdHandle(0xFFFFFFF6)
        local mode = ffi.new("uint32_t[1]")
        if kernel32.GetConsoleMode(input, mode) == 0 then
            return read_piped_key()
        end
        return read_console_key(console, timeout_ms or 50)
    end
else
    ffi.cdef[[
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

        int kill(int pid, int sig);
        long sysconf(int name);
        unsigned int getuid(void);

        typedef unsigned int uid_t;
        typedef unsigned int gid_t;
        struct passwd {
            char   *pw_name;
            char   *pw_passwd;
            uid_t   pw_uid;
            gid_t   pw_gid;
            char   *pw_gecos;
            char   *pw_dir;
            char   *pw_shell;
        };
        struct passwd *getpwuid(uid_t uid);

        struct timespec { long tv_sec; long tv_nsec; };
    ]]


    if ffi.arch == "arm" then
        ffi.cdef[[
            struct statvfs {
                unsigned long f_bsize;
                unsigned long f_frsize;
                unsigned long f_blocks;
                unsigned long f_bfree;
                unsigned long f_bavail;
                unsigned long f_files;
                unsigned long f_ffree;
                unsigned long f_favail;
                unsigned long f_fsid;
                int           __f_unused;
                unsigned long f_flag;
                unsigned long f_namemax;
                int           __f_spare[6];
            };

            struct stat {
                uint64_t st_dev;
                uint16_t __pad1;
                uint32_t st_ino;
                uint32_t st_mode;
                uint32_t st_nlink;
                uint32_t st_uid;
                uint32_t st_gid;
                uint64_t st_rdev;
                uint16_t __pad2;
                int32_t  st_size;
                int32_t  st_blksize;
                int32_t  st_blocks;
                struct timespec st_atim;
                struct timespec st_mtim;
                struct timespec st_ctim;
                uint32_t __glibc_reserved4;
                uint32_t __glibc_reserved5;
            };
        ]]
    else
        ffi.cdef[[
            typedef unsigned long fsblkcnt_t;
            typedef unsigned long fsfilcnt_t;
            struct statvfs {
                unsigned long f_bsize;
                unsigned long f_frsize;
                fsblkcnt_t    f_blocks;
                fsblkcnt_t    f_bfree;
                fsblkcnt_t    f_bavail;
                fsfilcnt_t    f_files;
                fsfilcnt_t    f_ffree;
                fsfilcnt_t    f_favail;
                unsigned long f_fsid;
                unsigned long f_flag;
                unsigned long f_namemax;
                int __f_spare[6];
            };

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
                struct timespec st_atim;
                struct timespec st_mtim;
                struct timespec st_ctim;
                long           __glibc_reserved[3];
            };
        ]]
    end

    ffi.cdef[[
        int statvfs(const char *path, struct statvfs *buf);
        int stat(const char *pathname, struct stat *statbuf);
        int __xstat(int ver, const char *pathname, struct stat *statbuf);

        int getpriority(int which, int who);
        int setpriority(int which, int who, int prio);
        int usleep(unsigned int usec);
    ]]

    -- Raw mode, size and key input come from the shared termkit module.
    enable_raw_mode = function()
        return termkit.enter({ mouse = true })
    end

    disable_raw_mode = termkit.leave

    suspend_raw_mode = termkit.suspend
    resume_raw_mode = termkit.resume
    get_terminal_size = termkit.size

    -- Returns "EOF" at the end of piped input; the main loop quits on it.
    read_key = function(timeout_ms)
        return termkit.read_key(timeout_ms or 50)
    end
end

-- =============================================================================
-- 2. Theme Engine & Color Palettes
-- =============================================================================
local THEMES = {
    tokyo_night = {
        name         = "Tokyo Night",
        border_col   = "\27[38;2;65;72;104m",       -- Slate Navy
        border_focus = "\27[1;38;2;125;207;255m",   -- Cyan
        title_col    = "\27[1;38;2;192;202;245m",   -- Soft White
        cpu_low      = "\27[38;2;158;206;106m",     -- Emerald Green
        cpu_mid      = "\27[38;2;224;175;104m",     -- Amber
        cpu_high     = "\27[1;38;2;247;118;142m",   -- Coral Red
        mem_used     = "\27[38;2;187;154;247m",     -- Lavender Purple
        mem_swap     = "\27[38;2;255;158;100m",     -- Orange
        net_rx       = "\27[38;2;125;207;255m",     -- Bright Cyan
        net_tx       = "\27[38;2;187;154;247m",     -- Purple
        disk_read    = "\27[38;2;158;206;106m",     -- Green
        disk_write   = "\27[38;2;224;175;104m",     -- Amber
        sel_bg       = "\27[48;2;41;46;66m\27[1;38;2;255;255;255m",
        table_hdr    = "\27[1;38;2;122;162;247m",   -- Blue
        col_pid      = "\27[38;2;125;207;255m",
        col_user     = "\27[38;2;169;177;214m",
        col_pri      = "\27[38;2;224;175;104m",
        tree_branch  = "\27[38;2;86;95;137m",
        modal_bg     = "\27[48;2;26;27;38m",
    },
    dracula = {
        name         = "Dracula",
        border_col   = "\27[38;2;98;114;164m",      -- Comment Purple
        border_focus = "\27[1;38;2;139;233;253m",   -- Cyan
        title_col    = "\27[1;38;2;248;248;242m",   -- Foreground
        cpu_low      = "\27[38;2;80;250;123m",      -- Green
        cpu_mid      = "\27[38;2;241;250;140m",     -- Yellow
        cpu_high     = "\27[1;38;2;255;85;85m",     -- Red
        mem_used     = "\27[38;2;189;147;249m",     -- Purple
        mem_swap     = "\27[38;2;255;121;198m",     -- Pink
        net_rx       = "\27[38;2;139;233;253m",     -- Cyan
        net_tx       = "\27[38;2;255;121;198m",     -- Pink
        disk_read    = "\27[38;2;80;250;123m",
        disk_write   = "\27[38;2;255;184;108m",     -- Orange
        sel_bg       = "\27[48;2;68;71;90m\27[1;38;2;255;255;255m",
        table_hdr    = "\27[1;38;2;189;147;249m",
        col_pid      = "\27[38;2;139;233;253m",
        col_user     = "\27[38;2;248;248;242m",
        col_pri      = "\27[38;2;241;250;140m",
        tree_branch  = "\27[38;2;98;114;164m",
        modal_bg     = "\27[48;2;40;42;54m",
    },
    nord = {
        name         = "Nord",
        border_col   = "\27[38;2;76;86;106m",       -- Polar Night 3
        border_focus = "\27[1;38;2;136;192;208m",   -- Frost Cyan
        title_col    = "\27[1;38;2;236;239;244m",   -- Snow Storm
        cpu_low      = "\27[38;2;163;190;140m",     -- Aurora Green
        cpu_mid      = "\27[38;2;235;203;139m",     -- Aurora Yellow
        cpu_high     = "\27[1;38;2;191;97;106m",    -- Aurora Red
        mem_used     = "\27[38;2;180;142;173m",     -- Aurora Purple
        mem_swap     = "\27[38;2;208;135;112m",     -- Aurora Orange
        net_rx       = "\27[38;2;143;188;187m",     -- Frost Teal
        net_tx       = "\27[38;2;129;161;193m",     -- Frost Blue
        disk_read    = "\27[38;2;163;190;140m",
        disk_write   = "\27[38;2;235;203;139m",
        sel_bg       = "\27[48;2;67;76;94m\27[1;38;2;255;255;255m",
        table_hdr    = "\27[1;38;2;136;192;208m",
        col_pid      = "\27[38;2;129;161;193m",
        col_user     = "\27[38;2;229;233;240m",
        col_pri      = "\27[38;2;235;203;139m",
        tree_branch  = "\27[38;2;76;86;106m",
        modal_bg     = "\27[48;2;46;52;64m",
    },
    cyberpunk = {
        name         = "Cyberpunk",
        border_col   = "\27[38;2;0;100;140m",
        border_focus = "\27[1;38;2;0;240;255m",     -- Neon Cyan
        title_col    = "\27[1;38;2;254;231;21m",    -- Neon Yellow
        cpu_low      = "\27[38;2;0;240;255m",       -- Cyan
        cpu_mid      = "\27[38;2;254;231;21m",      -- Yellow
        cpu_high     = "\27[1;38;2;255;0;85m",      -- Neon Pink
        mem_used     = "\27[38;2;255;0;85m",
        mem_swap     = "\27[38;2;254;231;21m",
        net_rx       = "\27[38;2;0;240;255m",
        net_tx       = "\27[38;2;255;0;85m",
        disk_read    = "\27[38;2;0;240;255m",
        disk_write   = "\27[38;2;254;231;21m",
        sel_bg       = "\27[48;2;0;60;80m\27[1;38;2;0;240;255m",
        table_hdr    = "\27[1;38;2;254;231;21m",
        col_pid      = "\27[38;2;0;240;255m",
        col_user     = "\27[38;2;230;230;230m",
        col_pri      = "\27[38;2;254;231;21m",
        tree_branch  = "\27[38;2;0;140;180m",
        modal_bg     = "\27[48;2;10;15;25m",
    },
    monokai = {
        name         = "Monokai",
        border_col   = "\27[38;2;117;113;94m",
        border_focus = "\27[1;38;2;230;219;116m",   -- Yellow
        title_col    = "\27[1;38;2;248;248;242m",
        cpu_low      = "\27[38;2;166;226;46m",      -- Green
        cpu_mid      = "\27[38;2;253;151;31m",      -- Orange
        cpu_high     = "\27[1;38;2;249;38;114m",    -- Magenta
        mem_used     = "\27[38;2;174;129;255m",     -- Purple
        mem_swap     = "\27[38;2;249;38;114m",
        net_rx       = "\27[38;2;102;217;239m",     -- Cyan
        net_tx       = "\27[38;2;166;226;46m",
        disk_read    = "\27[38;2;102;217;239m",
        disk_write   = "\27[38;2;253;151;31m",
        sel_bg       = "\27[48;2;62;61;50m\27[1;38;2;255;255;255m",
        table_hdr    = "\27[1;38;2;230;219;116m",
        col_pid      = "\27[38;2;102;217;239m",
        col_user     = "\27[38;2;248;248;242m",
        col_pri      = "\27[38;2;253;151;31m",
        tree_branch  = "\27[38;2;117;113;94m",
        modal_bg     = "\27[48;2;39;40;34m",
    }
}

local current_theme_key
-- The colors in use: a copy, because set_theme() overwrites them.
local C = {}

--- Uses the colors of a theme from now on. Returns false if there is no such
--- theme.
local function set_theme(theme_name)
    if THEMES[theme_name] then
        current_theme_key = theme_name
        local t = THEMES[theme_name]
        for k, v in pairs(t) do C[k] = v end
        C.reset = "\27[0m"
        C.bold  = "\27[1m"
        C.dim   = "\27[2m"
        return true
    end
    return false
end
set_theme("tokyo_night")

local theme_order = { "tokyo_night", "dracula", "nord", "cyberpunk", "monokai" }
local function cycle_theme()
    local idx = 1
    for i, k in ipairs(theme_order) do
        if k == current_theme_key then idx = i break end
    end
    local next_idx = (idx % #theme_order) + 1
    set_theme(theme_order[next_idx])
    return theme_order[next_idx]
end

-- =============================================================================
-- 3. Visual Meters, Sparklines, & String Measurement
-- =============================================================================
local SPARK_CHARS = { " ", "▂", "▃", "▄", "▅", "▆", "▇", "█" }

local function visual_len(str)
    local clean = tostring(str):gsub("\27%[[%d;]*[mK]", "")
    local _, count = clean:gsub("[%z\1-\127\194-\244][\128-\191]*", "")
    return count
end

local function truncate(str, max_w)
    local len = visual_len(str)
    if len <= max_w then return str end
    if max_w <= 3 then return string.rep(".", math.max(0, max_w)) end

    local out = {}
    local curr = 0
    -- Preserve ANSI formatting while truncating visible characters
    local pos = 1
    local raw = tostring(str)
    while pos <= #raw and curr < max_w - 3 do
        local ansi = raw:match("^\27%[[%d;]*[mK]", pos)
        if ansi then
            table.insert(out, ansi)
            pos = pos + #ansi
        else
            local c = raw:match("^[%z\1-\127\194-\244][\128-\191]*", pos)
            if c then
                table.insert(out, c)
                curr = curr + 1
                pos = pos + #c
            else
                break
            end
        end
    end
    local has_ansi = (raw:find("\27[", 1, true) ~= nil)
    return table.concat(out) .. "..." .. (has_ansi and C.reset or "")
end

local function format_bytes(kb)
    if not kb or kb <= 0 then return "0 B" end
    if kb < 1024 then
        return string.format("%d K", kb)
    elseif kb < 1024 * 1024 then
        local mb = kb / 1024
        return mb >= 100 and string.format("%.0f M", mb)
            or string.format("%.1f M", mb)
    elseif kb < 1024 * 1024 * 1024 then
        return string.format("%.2f G", kb / (1024 * 1024))
    else
        return string.format("%.2f T", kb / (1024 * 1024 * 1024))
    end
end

local function format_rate(bytes_sec)
    if not bytes_sec or bytes_sec < 0 then bytes_sec = 0 end
    if bytes_sec < 1024 then
        return string.format("%4.0f B/s", bytes_sec)
    elseif bytes_sec < 1024 * 1024 then
        return string.format("%5.1f KB/s", bytes_sec / 1024)
    elseif bytes_sec < 1024 * 1024 * 1024 then
        return string.format("%5.2f MB/s", bytes_sec / (1024 * 1024))
    else
        return string.format("%5.2f GB/s", bytes_sec / (1024 * 1024 * 1024))
    end
end

--- Formats a CPU percentage in 6 columns. Ten busy cores or more lose the
--- decimal, which would push the rest of the row to the right.
local function format_cpu_percent(percent)
    if percent >= 999.95 then
        return string.format("%5.0f%%", percent)
    end
    return string.format("%5.1f%%", percent)
end

local function format_elapsed(sec)
    if not sec or sec <= 0 then return "00:00:00" end
    sec = math.floor(sec)
    local s = sec % 60
    local m = math.floor(sec / 60) % 60
    local h = math.floor(sec / 3600) % 24
    local d = math.floor(sec / 86400)
    if d > 0 then
        if d >= 100 then
            return string.format("%dd %02dh", d, h)
        else
            return string.format("%2dd %02d:%02d", d, h, m)
        end
    else
        return string.format("%02d:%02d:%02d", h, m, s)
    end
end

local function format_cpu_time(sec)
    if not sec or sec <= 0 then return "00:00.00" end
    local total_cs = math.floor(sec * 100 + 0.5)
    local cs = total_cs % 100
    local total_s = math.floor(total_cs / 100)
    local s = total_s % 60
    local m = math.floor(total_s / 60) % 60
    local h = math.floor(total_s / 3600)
    if h > 0 then
        return string.format("%02d:%02d:%02d", h, m, s)
    else
        return string.format("%02d:%02d.%02d", m, s, cs)
    end
end

local function format_time_plus(sec)
    if not sec or sec <= 0 then return "  0:00.00" end
    local total_cs = math.floor(sec * 100 + 0.5)
    local cs = total_cs % 100
    local total_s = math.floor(total_cs / 100)
    local s = total_s % 60
    local total_m = math.floor(total_s / 60)
    local m = total_m % 60
    local h = math.floor(total_m / 60)
    if h > 0 then
        return string.format("%3d:%02d:%02d", h, m, s)
    else
        return string.format("%3d:%02d.%02d", m, s, cs)
    end
end

local function make_meter_bar(pct, width, col_override)
    width = math.max(2, width or 10)
    pct = math.max(0.0, math.min(100.0, pct or 0.0))
    local filled = math.floor((pct / 100.0) * width)
    filled = math.max(0, math.min(width, filled))
    local empty = width - filled

    local col = col_override
    if not col then
        if pct > 80 then col = C.cpu_high
        elseif pct > 50 then col = C.cpu_mid
        else col = C.cpu_low end
    end

    return string.format(
        "%s%s\27[90m%s%s", col, string.rep("■", filled), string.rep("·", empty),
        C.reset
    )
end

local function make_sparkline(history_tbl, max_chars, color_code)
    if not history_tbl or #history_tbl == 0 then return "" end
    max_chars = max_chars or 20
    color_code = color_code or C.cpu_low

    local start_idx = math.max(1, #history_tbl - max_chars + 1)
    local chars = {}

    -- Find maximum in window for relative scaling if all values are small
    local max_val = 1.0
    for i = start_idx, #history_tbl do
        if history_tbl[i] > max_val then max_val = history_tbl[i] end
    end

    for i = start_idx, #history_tbl do
        local val = history_tbl[i] or 0
        local ratio = math.max(0.0, math.min(1.0, val / max_val))
        local idx = math.max(1, math.min(8, math.floor(ratio * 7) + 1))
        table.insert(chars, SPARK_CHARS[idx])
    end
    return string.format("%s%s%s", color_code, table.concat(chars), C.reset)
end

-- Process State Badges (● R, ○ S, ■ D, ▲ Z, ❚ T, · I)
local STATE_BADGES = {
    R = { sym = "●", char = "R", name = "Running" },
    S = { sym = "○", char = "S", name = "Sleeping" },
    D = { sym = "■", char = "D", name = "Disk Sleep" },
    Z = { sym = "▲", char = "Z", name = "Zombie" },
    T = { sym = "❚", char = "T", name = "Stopped" },
    t = { sym = "❚", char = "t", name = "Tracing Stop" },
    I = { sym = "·", char = "I", name = "Idle" },
}

local function get_state_badge(state_char, is_sel, theme)
    local t = theme or C
    local st = tostring(state_char or "S"):sub(1, 1)
    local def = STATE_BADGES[st] or { sym = "?", char = st, name = "Unknown" }

    local col = t.dim
    if st == "R" then
        col = t.cpu_low or "\27[38;2;158;206;106m"
    elseif st == "D" then
        col = t.cpu_mid or "\27[38;2;224;175;104m"
    elseif st == "Z" then
        col = t.cpu_high or "\27[1;38;2;247;118;142m"
    elseif st == "T" or st == "t" then
        col = t.net_rx or "\27[38;2;125;207;255m"
    elseif st == "S" or st == "I" then
        col = t.dim or "\27[2m"
    end

    local reset_code = is_sel and (t.sel_bg or "") or (t.reset or "\27[0m")
    -- Format: symbol (1 col) + space (1 col) + char (1 col) + 2 spaces =
    -- exactly 5 columns
    local badge_str = string.format(
        "%s%s%s %s  ", col, def.sym, reset_code, def.char
    )
    return badge_str, def.sym, def.char, def.name, col
end

-- Process Category Tabs / Filter Pills
local PROCESS_CATEGORIES = {
    { id = "all",     label = "All" },
    { id = "user",    label = "User" },
    { id = "system",  label = "System" },
    { id = "active",  label = "Active" },
    { id = "zombies", label = "Zombies" },
}

local function get_current_system_user()
    if is_windows then
        return (os.getenv("USERNAME") or "User"):lower()
    else
        return (os.getenv("USER") or os.getenv("LOGNAME") or "root"):lower()
    end
end

local function matches_process_category(pr, cat_id, current_user)
    if not pr then return false end
    if not cat_id or cat_id == "all" then return true end

    local my_user = (current_user or get_current_system_user()):lower()
    local pr_user = (pr.username or ""):lower()

    if cat_id == "user" then
        if my_user ~= "root" then
            return (pr_user == my_user)
        else
            -- If running as root, user processes are non-kernel threads
            return (pr.uid == 0 or pr_user == "root")
                and (not pr.ppid or pr.ppid ~= 2)
                and ((pr.vsize_kb or 0) > 0)
                and (not pr.comm or pr.comm:sub(1, 1) ~= "[")
        end
    elseif cat_id == "system" then
        if my_user ~= "root" then
            return (pr_user ~= my_user)
                or (pr.uid and pr.uid < 1000)
                or (pr_user == "system")
        else
            -- If running as root, system processes are kernel threads or init
            return (pr.ppid and pr.ppid == 2)
                or ((pr.vsize_kb or 0) == 0)
                or (pr.comm and pr.comm:sub(1, 1) == "[")
                or (pr.pid and pr.pid == 1)
        end
    elseif cat_id == "active" then
        local is_running = (pr.state == "R")
        local has_cpu = (pr.cpu_pct and pr.cpu_pct > 0.05)
        local has_io = ((pr.io_total_rate or 0) > 0)
            or ((pr.io_read_rate or 0) > 0)
            or ((pr.io_write_rate or 0) > 0)
        return is_running or has_cpu or has_io
    elseif cat_id == "zombies" then
        return (pr.state == "Z" or pr.state == "z")
    end

    return true
end

local function count_process_categories(procs, current_user)
    local my_user = current_user or get_current_system_user()
    local counts = {
        all = #procs,
        user = 0,
        system = 0,
        active = 0,
        zombies = 0,
    }

    for _, pr in ipairs(procs) do
        if matches_process_category(pr, "user", my_user) then
            counts.user = counts.user + 1
        end
        if matches_process_category(pr, "system", my_user) then
            counts.system = counts.system + 1
        end
        if matches_process_category(pr, "active", my_user) then
            counts.active = counts.active + 1
        end
        if matches_process_category(pr, "zombies", my_user) then
            counts.zombies = counts.zombies + 1
        end
    end

    return counts
end

-- Below this width the category tabs have short labels.
local COMPACT_TABS_BELOW_WIDTH = 68
local COMPACT_TAB_LABELS = {
    user = "Usr", system = "Sys", active = "Act", zombies = "Zom",
}
-- How to switch tabs, and the columns that must be free next to the tabs.
local TAB_HINTS = {
    { text = "(Press [ / ] to switch)", min_w = 27 },
    { text = "([ / ])", min_w = 12 },
}
-- Screen column of the first tab: after the border and two spaces.
local FIRST_TAB_X = 4

--- Returns the text of a category tab without its brackets.
local function format_category_tab(category, count, max_w)
    local is_compact = max_w and max_w < COMPACT_TABS_BELOW_WIDTH
    local label = is_compact and COMPACT_TAB_LABELS[category.id]
        or category.label
    return string.format("%s: %d", label, count)
end

--- Returns padding and text of the longest key hint that fits next to the tabs,
--- or nil.
local function format_tab_hint(tabs_w, max_w)
    for _, hint in ipairs(TAB_HINTS) do
        if tabs_w + hint.min_w <= max_w then
            local padding_w = max_w - tabs_w - #hint.text - 2
            return string.rep(" ", padding_w), hint.text
        end
    end
end

local function render_category_pills(
    categories, active_cat_idx, counts, max_w, theme
)
    local t = theme or C
    local tabs = {}
    for index, category in ipairs(categories) do
        local count = counts[category.id] or 0
        local text = "[" .. format_category_tab(category, count, max_w) .. "]"
        local color = t.dim
        if index == active_cat_idx then
            text = "▶" .. text .. "◀"
            color = t.border_focus
        elseif category.id == "zombies" and count > 0 then
            color = t.cpu_high
        end
        tabs[index] = " " .. color .. text .. t.reset
    end
    local row = " " .. table.concat(tabs)
    local padding, hint
    if max_w then
        padding, hint = format_tab_hint(visual_len(row), max_w)
    end
    if hint then
        row = row .. padding .. t.dim .. hint .. t.reset
    end
    return row
end

local function get_category_tab_at_x(
    click_x, categories, counts, active_idx, max_w
)
    local start_x = FIRST_TAB_X
    for idx, cat in ipairs(categories) do
        local text = format_category_tab(cat, counts[cat.id] or 0, max_w)
        local tab_w = visual_len(text) + 2 -- the brackets
        if idx == active_idx then
            tab_w = tab_w + 2 -- the arrows ▶ and ◀
        end
        if click_x >= start_x and click_x < start_x + tab_w then
            return idx
        end
        start_x = start_x + tab_w + 1 -- a space between tabs
    end
    return nil
end

-- =============================================================================
-- 4. Cross-Platform Telemetry Engine (Hardware, /proc, FFI)
-- =============================================================================
local read_cpu_stats, read_cpu_sensors, read_memory_stats
local read_network_stats, read_storage_stats, read_loadavg, read_gpu_stats
local read_os_info, read_cpu_model
local read_process_table, terminate_process, kill_process,
    send_signal_to_process, renice_process

local uid_cache = {}
local function resolve_username(uid)
    if not uid then return "unknown" end
    if uid_cache[uid] then return uid_cache[uid] end

    if is_windows then
        uid_cache[uid] = (uid == 0) and "SYSTEM"
            or (os.getenv("USERNAME") or "User")
        return uid_cache[uid]
    else
        local pw = ffi.C.getpwuid(uid)
        local name = (pw ~= nil and pw.pw_name ~= nil)
            and ffi.string(pw.pw_name)
            or tostring(uid)
        uid_cache[uid] = name
        return name
    end
end

-- Bytes a terminal acts on instead of printing: C0 controls and DEL, plus the
-- UTF-8 encoded C1 controls (U+0080-U+009F), which include CSI and OSC.
local C0_CONTROL_PATTERN = "[%z\1-\31\127]"
local C1_CONTROL_PATTERN = "\194[\128-\159]"

--- Makes process-controlled text (comm, cmdline) safe to draw.
-- Any process can put escape sequences or newlines in its own name, so each
-- control character is replaced with "?" before the text reaches the terminal.
local function sanitize_process_text(text)
    local without_c1 = text:gsub(C1_CONTROL_PATTERN, "?")
    local printable = without_c1:gsub(C0_CONTROL_PATTERN, "?")
    return printable
end

-- Bytes of each command line read for the process list and its search.
local LIST_COMMAND_BYTES = 4096
-- Bytes read for the inspector.
local FULL_COMMAND_BYTES = 128 * 1024

--- Converts the contents of /proc/<pid>/cmdline, where NUL ends each argument.
-- Returns the command line, and the part after the program name. The latter is
-- nil without arguments or when the program replaced its command line with a
-- title, as nginx does.
local function parse_command_line(raw)
    local trimmed = raw:gsub("[%z%s]+$", "")
    local arguments = trimmed:match("^[^%z]*%z(.*)$")
    local cmdline = sanitize_process_text((trimmed:gsub("%z", " ")))
    if arguments then
        arguments = sanitize_process_text((arguments:gsub("%z", " ")))
    end
    return cmdline, arguments
end

--- Returns the part of a Windows command line after the program, or "".
-- Windows keeps one string, in which even a path with spaces may be unquoted.
-- `exe` is the file name of the program and helps to find where it ends.
local function split_windows_arguments(command_line, exe)
    if command_line:sub(1, 1) == '"' then
        return command_line:match('^"[^"]*"%s*(.*)$') or ""
    end
    local name_start, name_end = command_line:lower():find(
        exe:lower(), 1, true
    )
    if name_start then
        local folder = command_line:sub(1, name_start - 1)
        -- Otherwise the name was found in an argument.
        local is_program = folder:find("^%a:[\\/]") or not folder:find("%s")
        if is_program then
            return command_line:match("^%S*%s*(.*)$", name_end + 1)
        end
    end
    return command_line:match("^%S*%s*(.*)$")
end

--- Reads the command line of `pid`, much further than the process list does.
-- Returns nil when it is empty or unavailable, and on Windows, where the
-- process list already has all of it.
local function read_full_command(pid)
    if is_windows then
        return nil
    end
    local file = io.open("/proc/" .. pid .. "/cmdline", "r")
    if not file then
        return nil
    end
    local raw = file:read(FULL_COMMAND_BYTES) or ""
    file:close()
    local cmdline = parse_command_line(raw)
    return cmdline ~= "" and cmdline or nil
end

--- Returns the network record that the panes show when there is no adapter to
--- report on; `label` says why.
local function empty_network_stats(label)
    return {
        active_iface = label,
        rx_rate = 0,
        tx_rate = 0,
        rx_total = 0,
        tx_total = 0,
        ifaces = {}
    }
end

--- Returns bytes per second, or 0 after a counter reset or without a previous
--- count.
local function compute_byte_rate(bytes, previous_bytes, elapsed_sec)
    if not previous_bytes or bytes < previous_bytes or elapsed_sec <= 0 then
        return 0
    end
    return (bytes - previous_bytes) / elapsed_sec
end

--- Builds the network record from the byte counters of all adapters.
-- `adapters` lists { name, rx, tx }, and `previous` holds the same counters
-- by name from `elapsed_sec` earlier. The adapter with the most traffic is
-- the active one.
local function build_network_stats(adapters, previous, elapsed_sec)
    local stats = empty_network_stats("not connected")
    local most_traffic = -1
    for index, adapter in ipairs(adapters) do
        local before = previous[adapter.name] or {}
        local interface = {
            name = adapter.name,
            rx_rate = compute_byte_rate(adapter.rx, before.rx, elapsed_sec),
            tx_rate = compute_byte_rate(adapter.tx, before.tx, elapsed_sec),
            rx_total = adapter.rx,
            tx_total = adapter.tx,
        }
        stats.ifaces[index] = interface
        if adapter.rx + adapter.tx > most_traffic then
            most_traffic = adapter.rx + adapter.tx
            stats.active_iface = interface.name
            stats.rx_rate, stats.tx_rate = interface.rx_rate, interface.tx_rate
            stats.rx_total, stats.tx_total = adapter.rx, adapter.tx
        end
    end
    return stats
end

-- The System process on Windows. Its PID is never reused, but its first
-- children (Registry, Secure System) have slightly earlier start times.
local WINDOWS_SYSTEM_PID = 4

-- Functions for Windows that the tests call directly. They share one table,
-- because Lua allows only 200 locals at the top level.
local windows = {}

local FIRST_WINDOWS_11_BUILD = 22000
-- By the minor version of Windows 6
local WINDOWS_6_NAMES = {
    [1] = "Windows 7", [2] = "Windows 8", [3] = "Windows 8.1",
}

--- Returns the product name of a Windows version, "Windows" if it has none
--- here.
function windows.find_name(major, minor, build)
    if major == 10 then
        return build >= FIRST_WINDOWS_11_BUILD and "Windows 11" or "Windows 10"
    elseif major == 6 then
        return WINDOWS_6_NAMES[minor] or "Windows"
    end
    return "Windows"
end

--- Removes trademarks and extra spaces from the name of a processor.
function windows.clean_processor_name(name)
    local spaced = name:gsub("%(R%)", ""):gsub("%(TM%)", ""):gsub("%s+", " ")
    return spaced:match("^%s*(.-)%s*$")
end

if is_windows then
    kernel32 = kernel32 or ffi.load("kernel32")
    local ntdll = ffi.load("ntdll")

    --- Fills `buffer` with system information of `class`. Returns the number
    --- of bytes, or nil and an error that starts with `purpose`.
    local function query_system_information(class, buffer, purpose)
        local length = ffi.new("uint32_t[1]")
        local status = ntdll.NtQuerySystemInformation(
            class, buffer, ffi.sizeof(buffer), length
        )
        if status < 0 then
            return nil, purpose .. ": NTSTATUS 0x" .. bit.tohex(status)
        end
        return tonumber(length[0])
    end

    local function filetime_to_num(ft)
        return tonumber(
            ft.dwHighDateTime
        ) * 4294967296 + tonumber(ft.dwLowDateTime)
    end

    local sys_info = ffi.new("SYSTEM_INFO")
    kernel32.GetSystemInfo(sys_info)
    local num_cores = math.max(1, tonumber(sys_info.dwNumberOfProcessors))

    local CORE_TIMES_CLASS = 8
    local MAX_CORES = 256
    local core_times_buffer = ffi.new(
        "SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION[?]", MAX_CORES
    )
    local CORE_TIMES_BYTES = ffi.sizeof(core_times_buffer[0])

    -- Times of the last refresh: { idle, kernel, user }, where kernel includes
    -- idle.
    local previous_total_times = nil
    local previous_core_times = {}

    --- Returns how busy a core was between two times, in percent, or 0 without
    --- `previous`.
    local function compute_busy_percent(previous, current)
        if not previous then
            return 0
        end
        local idle = current.idle - previous.idle
        local total = current.kernel - previous.kernel
            + current.user - previous.user
        if total <= 0 then
            return 0
        end
        return math.min(100, math.max(0, (total - idle) / total * 100))
    end

    --- Returns the times of all cores together, or nil.
    local function read_total_times()
        local idle, kernel, user = ffi.new("FILETIME"), ffi.new("FILETIME"),
            ffi.new("FILETIME")
        if kernel32.GetSystemTimes(idle, kernel, user) == 0 then
            return nil
        end
        return {
            idle = filetime_to_num(idle),
            kernel = filetime_to_num(kernel),
            user = filetime_to_num(user),
        }
    end

    --- Returns the times of each core, or an empty list and an error.
    local function read_core_times()
        local length, err = query_system_information(
            CORE_TIMES_CLASS, core_times_buffer, "read CPU cores"
        )
        if not length then
            return {}, err
        end
        local times = {}
        for index = 0, length / CORE_TIMES_BYTES - 1 do
            local core = core_times_buffer[index]
            times[index + 1] = {
                idle = tonumber(core.IdleTime),
                kernel = tonumber(core.KernelTime),
                user = tonumber(core.UserTime),
            }
        end
        return times
    end

    -- Returns the load of each core and of all together, and an error when that
    -- of the cores is unknown.
    read_cpu_stats = function()
        local total_times = read_total_times()
        local overall_pct = total_times
            and compute_busy_percent(previous_total_times, total_times) or 0
        previous_total_times = total_times

        local core_times, err = read_core_times()
        local cores = {}
        for index, times in ipairs(core_times) do
            cores[index] = {
                name = "cpu" .. (index - 1),
                pct = compute_busy_percent(previous_core_times[index], times),
            }
        end
        previous_core_times = core_times
        return cores, overall_pct, err
    end

    local cached_cpu_model = nil
    local cached_cpu_mhz = 0
    local cached_os_info = nil

    local function read_windows_name()
        local version = ffi.new("OSVERSIONINFOW")
        version.dwOSVersionInfoSize = ffi.sizeof(version)
        ffi.load("ntdll").RtlGetVersion(version)
        return windows.find_name(tonumber(version.dwMajorVersion),
            tonumber(version.dwMinorVersion), tonumber(version.dwBuildNumber))
    end

    local HKEY_LOCAL_MACHINE = ffi.cast("HKEY", 0x80000002)
    local KEY_READ = 0x20019
    local PROCESSOR_KEY =
        "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0"
    local REGISTRY_TEXT_BYTES = 256

    --- Reads the registry value `name` into `buffer`. Returns whether it
    --- could.
    local function read_registry_value(advapi32, key, name, buffer)
        local size = ffi.new("DWORD[1]", ffi.sizeof(buffer))
        return advapi32.RegQueryValueExA(
            key, name, nil, nil, ffi.cast("BYTE *", buffer), size
        ) == 0
    end

    --- Returns the name of the processor and its base frequency in MHz. Each
    --- is nil when the registry does not have it.
    local function read_processor_registry()
        local advapi32 = ffi.load("advapi32")
        local key = ffi.new("HKEY[1]")
        if advapi32.RegOpenKeyExA(
            HKEY_LOCAL_MACHINE, PROCESSOR_KEY, 0, KEY_READ, key
        ) ~= 0 then
            return nil, nil
        end
        local text = ffi.new("char[?]", REGISTRY_TEXT_BYTES)
        local mhz = ffi.new("DWORD[1]")
        local has_name = read_registry_value(
            advapi32, key[0], "ProcessorNameString", text
        )
        local has_mhz = read_registry_value(advapi32, key[0], "~MHz", mhz)
        advapi32.RegCloseKey(key[0])
        return has_name and windows.clean_processor_name(ffi.string(text))
            or nil, has_mhz and tonumber(mhz[0]) or nil
    end

    --- Reads what does not change while luatop runs, once.
    local function probe_win_sysinfo()
        if cached_os_info then
            return
        end
        cached_os_info = read_windows_name()
        local name, mhz = read_processor_registry()
        if not name or name == "" then
            name = os.getenv("PROCESSOR_IDENTIFIER") or "Windows Processor"
        end
        cached_cpu_model = name
        cached_cpu_mhz = mhz or 0
    end

    read_os_info = function()
        probe_win_sysinfo()
        return cached_os_info
    end

    read_cpu_model = function()
        probe_win_sysinfo()
        return cached_cpu_model
    end

    read_cpu_sensors = function()
        probe_win_sysinfo()
        local freq_ghz = (cached_cpu_mhz > 0) and (cached_cpu_mhz / 1000.0)
            or nil
        return nil, freq_ghz
    end

    local PAGE_FILE_INFORMATION_CLASS = 18
    -- More than Windows needs for the 16 page files that it allows.
    local page_file_buffer = ffi.new("uint8_t[?]", 64 * 1024)

    --- Returns the size of all page files and how much of it is in use, in KB,
    --- or nil and an error.
    local function read_page_file_use()
        local length, err = query_system_information(
            PAGE_FILE_INFORMATION_CLASS, page_file_buffer, "read page files"
        )
        if not length then
            return nil, err
        end
        local total_pages, used_pages, offset = 0, 0, 0
        while offset < length do
            local file = ffi.cast(
                "SYSTEM_PAGEFILE_INFORMATION *", page_file_buffer + offset
            )
            total_pages = total_pages + file.TotalSize
            used_pages = used_pages + file.TotalInUse
            local is_last = file.NextEntryOffset == 0
            offset = is_last and length or offset + file.NextEntryOffset
        end
        local page_kb = sys_info.dwPageSize / 1024
        return total_pages * page_kb, used_pages * page_kb
    end

    --- Returns the size of the file cache in KB, or nil and an error.
    local function read_cache_size()
        local info = ffi.new("PERFORMANCE_INFORMATION")
        info.cb = ffi.sizeof(info)
        if kernel32.K32GetPerformanceInfo(info, info.cb) == 0 then
            return nil, "read cache size: Windows error "
                .. kernel32.GetLastError()
        end
        return tonumber(info.SystemCache) * tonumber(info.PageSize) / 1024
    end

    -- Returns the memory use, and an error when that of the page files or of
    -- the cache is unknown. Windows has no buffers_kb.
    read_memory_stats = function()
        local mem_status = ffi.new("MEMORYSTATUSEX")
        mem_status.dwLength = ffi.sizeof(mem_status)
        if kernel32.GlobalMemoryStatusEx(mem_status) == 0 then
            return {
                total_kb = 1, used_kb = 0, avail_kb = 1, cached_kb = 0,
                used_pct = 0, swap_total_kb = 0, swap_used_kb = 0, swap_pct = 0
            }
        end
        local total_kb = tonumber(mem_status.ullTotalPhys / 1024)
        local avail_kb = tonumber(mem_status.ullAvailPhys / 1024)
        local used_kb  = math.max(0, total_kb - avail_kb)
        local used_pct = (total_kb > 0) and ((used_kb / total_kb) * 100.0) or 0

        -- Not from ullTotalPageFile: that is what programs may reserve, used
        -- or not.
        local swap_total_kb, swap_used_kb = read_page_file_use()
        local swap_err
        if not swap_total_kb then
            swap_err = swap_used_kb
            swap_total_kb, swap_used_kb = 0, 0
        end
        local cached_kb, cache_err = read_cache_size()

        return {
            total_kb = total_kb,
            used_kb = used_kb,
            avail_kb = avail_kb,
            cached_kb = cached_kb or 0,
            used_pct = used_pct,
            swap_total_kb = swap_total_kb,
            swap_used_kb = swap_used_kb,
            swap_pct = swap_total_kb > 0
                and swap_used_kb / swap_total_kb * 100 or 0,
        }, swap_err or cache_err
    end

    local CP_UTF8 = 65001
    local MAX_UTF8_BYTES_PER_UNIT = 3

    --- Converts `length` UTF-16 units to UTF-8. Returns "" when there is
    --- nothing to convert.
    local function utf16_to_utf8(text, length)
        if length == 0 then
            return ""
        end
        local size = length * MAX_UTF8_BYTES_PER_UNIT
        local buffer = ffi.new("char[?]", size)
        local written = kernel32.WideCharToMultiByte(
            CP_UTF8, 0, text, length, buffer, size, nil, nil
        )
        return ffi.string(buffer, written)
    end

    local iphlpapi = ffi.load("iphlpapi")
    local ADAPTER_NAME_UNITS = 257
    local ADAPTER_TYPE_LOOPBACK = 24
    local ADAPTER_STATUS_UP = 1
    -- Packet filters appear as extra adapters that repeat the counters of the
    -- real one below them.
    local ADAPTER_FLAG_FILTER = 0x02

    local function is_connected_adapter(row)
        return row.OperStatus == ADAPTER_STATUS_UP
            and row.Type ~= ADAPTER_TYPE_LOOPBACK
            and bit.band(
                row.InterfaceAndOperStatusFlags, ADAPTER_FLAG_FILTER
            ) == 0
    end

    --- Converts UTF-16 text of at most `max_units`, which ends at the first
    --- zero, to UTF-8 that is safe to draw.
    local function read_wide_string(text, max_units)
        local length = 0
        while length < max_units and text[length] ~= 0 do
            length = length + 1
        end
        return sanitize_process_text(utf16_to_utf8(text, length))
    end

    --- Returns { name, rx, tx } for each connected adapter, or nil and an
    --- error.
    local function read_adapter_counters()
        local table_pointer = ffi.new("MIB_IF_TABLE2 *[1]")
        local status = iphlpapi.GetIfTable2(table_pointer)
        if status ~= 0 then
            return nil, "GetIfTable2 error " .. tonumber(status)
        end
        local adapters = {}
        local interface_table = table_pointer[0]
        for index = 0, tonumber(interface_table.NumEntries) - 1 do
            local row = interface_table.Table[index]
            if is_connected_adapter(row) then
                adapters[#adapters + 1] = {
                    name = read_wide_string(row.Alias, ADAPTER_NAME_UNITS),
                    rx = tonumber(row.InOctets),
                    tx = tonumber(row.OutOctets),
                }
            end
        end
        iphlpapi.FreeMibTable(interface_table)
        return adapters
    end

    local previous_adapters = {}
    local previous_network_clock = 0

    -- Times its own read and ignores the time of the refresh.
    read_network_stats = function()
        local adapters, err = read_adapter_counters()
        if not adapters then
            return empty_network_stats("unavailable: " .. err)
        end
        local read_clock = monotonic_now()
        local stats = build_network_stats(
            adapters, previous_adapters, read_clock - previous_network_clock
        )
        previous_adapters = {}
        for _, adapter in ipairs(adapters) do
            previous_adapters[adapter.name] = adapter
        end
        previous_network_clock = read_clock
        return stats
    end

    local DRIVE_LIST_BYTES = 512
    -- Other types, such as empty removable drives, can block when asked for
    -- their size.
    local DRIVE_FIXED = 3
    local DRIVE_REMOTE = 4

    --- Returns the usage of a drive such as "C:\\", or nil when Windows cannot
    --- read it.
    function windows.read_drive_usage(root)
        local available = ffi.new("uint64_t[1]")
        local total = ffi.new("uint64_t[1]")
        local free = ffi.new("uint64_t[1]")
        if kernel32.GetDiskFreeSpaceExA(root, available, total, free) == 0 then
            return nil
        end
        local total_bytes = tonumber(total[0])
        local free_bytes = tonumber(free[0])
        local used_bytes = math.max(0, total_bytes - free_bytes)
        local name = root:gsub("\\+$", "")
        return {
            mount = name,
            device = name,
            total_bytes = total_bytes,
            used_bytes = used_bytes,
            avail_bytes = free_bytes,
            used_pct = total_bytes > 0 and used_bytes / total_bytes * 100 or 0,
        }
    end

    --- Returns the roots of the drives that are safe to ask for their size.
    local function list_drive_roots()
        local buffer = ffi.new("char[?]", DRIVE_LIST_BYTES)
        local length = kernel32.GetLogicalDriveStringsA(
            DRIVE_LIST_BYTES, buffer
        )
        local roots = {}
        for root in ffi.string(buffer, length):gmatch("%Z+") do
            local drive_type = kernel32.GetDriveTypeA(root)
            if drive_type == DRIVE_FIXED or drive_type == DRIVE_REMOTE then
                roots[#roots + 1] = root
            end
        end
        return roots
    end

    do
        local MAX_DISKS = 32
        local INVALID_HANDLE = ffi.cast("void *", -1)
        local SHARE_READ_AND_WRITE = 3
        local OPEN_EXISTING = 3
        local IOCTL_DISK_PERFORMANCE = 0x70020

        --- Returns the bytes read from and written to a disk. Without such a
        --- disk, returns nil. If it does not tell, returns nil and an error.
        local function read_disk_counters(index)
            -- Asking for no access works without administrator rights.
            local disk = kernel32.CreateFileA(
                "\\\\.\\PhysicalDrive" .. index, 0, SHARE_READ_AND_WRITE, nil,
                OPEN_EXISTING, 0, nil
            )
            if disk == INVALID_HANDLE then
                return nil
            end
            local counters = ffi.new("DISK_PERFORMANCE")
            local length = ffi.new("uint32_t[1]")
            local ok = kernel32.DeviceIoControl(
                disk, IOCTL_DISK_PERFORMANCE, nil, 0, counters,
                ffi.sizeof(counters), length, nil
            )
            local error_code = ok == 0 and kernel32.GetLastError()
            kernel32.CloseHandle(disk)
            if error_code then
                return nil, string.format(
                    "read disk %d: Windows error %d", index, error_code
                )
            end
            return {
                read = tonumber(counters.BytesRead),
                written = tonumber(counters.BytesWritten),
            }
        end

        --- Returns the counters by disk number, and an error if no disk tells
        --- them.
        local function read_all_disk_counters()
            local disks = {}
            local first_err
            -- The numbers can have gaps, where a disk has been removed.
            for index = 0, MAX_DISKS - 1 do
                local err
                disks[index], err = read_disk_counters(index)
                first_err = first_err or err
            end
            if next(disks) then
                return disks
            end
            return disks, first_err or "read disk speeds: no disk found"
        end

        local previous_disks, previous_clock = {}, 0

        --- Returns the bytes per second read from and written to all disks
        --- since the last call, and an error if they are unknown.
        function windows.read_disk_speeds()
            local disks, err = read_all_disk_counters()
            local clock = monotonic_now()
            local elapsed_sec = clock - previous_clock
            local read_speed, write_speed = 0, 0
            for index, disk in pairs(disks) do
                local previous = previous_disks[index] or {}
                read_speed = read_speed + compute_byte_rate(
                    disk.read, previous.read, elapsed_sec
                )
                write_speed = write_speed + compute_byte_rate(
                    disk.written, previous.written, elapsed_sec
                )
            end
            previous_disks, previous_clock = disks, clock
            return read_speed, write_speed, err
        end
    end

    -- Returns the drives and disk speeds, and an error when the speeds are
    -- unknown.
    read_storage_stats = function()
        local mounts = {}
        for _, root in ipairs(list_drive_roots()) do
            mounts[#mounts + 1] = windows.read_drive_usage(root)
        end
        if #mounts == 0 then
            mounts[1] = windows.read_drive_usage("C:\\")
        end
        local read_speed, write_speed, err = windows.read_disk_speeds()
        return {
            mounts = mounts,
            read_speed = read_speed,
            write_speed = write_speed,
        }, err
    end

    read_loadavg = function(overall_cpu, num_procs)
        local approx_load = (overall_cpu or 0) / 100 * num_cores
        return string.format("%.2f", approx_load),
            string.format("%d procs", num_procs or 0)
    end

    -- GPU Telemetry Engine (NVML + DXGI)
    local gpu_initialized = false
    local nvml_handle = nil
    local nvml_device_count = 0
    local dxgi_cached_gpus = nil

    local NVML_DECLARATIONS = [[
        typedef void* nvmlDevice_t;
        typedef struct {
            unsigned long long total;
            unsigned long long free;
            unsigned long long used;
        } nvmlMemory_t;
        typedef struct {
            unsigned int gpu;
            unsigned int memory;
        } nvmlUtilization_t;
        int nvmlInit_v2(void);
        int nvmlShutdown(void);
        int nvmlDeviceGetCount_v2(unsigned int *deviceCount);
        int nvmlDeviceGetHandleByIndex_v2(
            unsigned int index, nvmlDevice_t *device);
        int nvmlDeviceGetName(
            nvmlDevice_t device, char *name, unsigned int length);
        int nvmlDeviceGetMemoryInfo(
            nvmlDevice_t device, nvmlMemory_t *memory);
        int nvmlDeviceGetUtilizationRates(
            nvmlDevice_t device, nvmlUtilization_t *utilization);
        int nvmlDeviceGetTemperature(
            nvmlDevice_t device, int sensorType,
            unsigned int *temp);
    ]]
    local NVML_PATHS = {
        "nvml",
        "C:\\Program Files\\NVIDIA Corporation\\NVSMI\\nvml.dll",
    }

    --- Opens the NVIDIA library with `load`, which works like ffi.load.
    --- Returns the library and the number of cards, or nil when there is no
    --- library or no card.
    function windows.open_nvml(load)
        local ok, library
        for _, path in ipairs(NVML_PATHS) do
            ok, library = pcall(load, path)
            if ok then
                break
            end
        end
        if not ok then
            return nil
        end
        -- Fails harmlessly when something else has declared the same names.
        pcall(ffi.cdef, NVML_DECLARATIONS)
        -- An old library may lack these functions, which raises an error.
        local has_started, status = pcall(function()
            return library.nvmlInit_v2()
        end)
        if not has_started or status ~= 0 then
            return nil
        end
        local count = ffi.new("unsigned int[1]")
        if library.nvmlDeviceGetCount_v2(count) ~= 0 or count[0] == 0 then
            return nil
        end
        return library, count[0]
    end

    -- DXGI lists the cards of every maker, but not their load or memory use.
    local DXGI_DECLARATIONS = [[
        typedef struct {
            uint16_t Description[128];
            uint32_t VendorId;
            uint32_t DeviceId;
            uint32_t SubSysId;
            uint32_t Revision;
            size_t DedicatedVideoMemory;
            size_t DedicatedSystemMemory;
            size_t SharedSystemMemory;
            struct {
                uint32_t LowPart;
                int32_t HighPart;
            } AdapterLuid;
        } DXGI_ADAPTER_DESC;

        typedef struct IDXGIAdapterVtbl {
            void* QueryInterface;
            void* AddRef;
            uint32_t (*Release)(void* this);
            void* SetPrivateData;
            void* SetPrivateDataInterface;
            void* GetPrivateData;
            void* GetParent;
            void* EnumOutputs;
            int (*GetDesc)(void* this, DXGI_ADAPTER_DESC* pDesc);
        } IDXGIAdapterVtbl;

        typedef struct IDXGIAdapter {
            IDXGIAdapterVtbl* lpVtbl;
        } IDXGIAdapter;

        typedef struct IDXGIFactoryVtbl {
            void* QueryInterface;
            void* AddRef;
            uint32_t (*Release)(void* this);
            void* SetPrivateData;
            void* SetPrivateDataInterface;
            void* GetPrivateData;
            void* GetParent;
            int (*EnumAdapters)(
                void* this, uint32_t Adapter,
                IDXGIAdapter** ppAdapter);
        } IDXGIFactoryVtbl;

        typedef struct IDXGIFactory {
            IDXGIFactoryVtbl* lpVtbl;
        } IDXGIFactory;

        typedef struct {
            uint32_t Data1;
            uint16_t Data2;
            uint16_t Data3;
            uint8_t Data4[8];
        } GUID;
        int CreateDXGIFactory(const GUID* riid, void** ppFactory);
    ]]
    local ADAPTER_DESCRIPTION_UNITS = 128

    --- Returns the DXGI factory, which lists the graphics cards, or nil.
    local function create_dxgi_factory()
        local has_library, dxgi = pcall(ffi.load, "dxgi")
        if not has_library then
            return nil
        end
        pcall(ffi.cdef, DXGI_DECLARATIONS)
        local factory_id = ffi.new("GUID", {
            0x7b7166ec, 0x21c7, 0x44ae,
            { 0xb2, 0x1a, 0xc9, 0xae, 0x32, 0x1a, 0xe3, 0x69 },
        })
        local factory = ffi.new("void *[1]")
        local ok = pcall(function()
            return dxgi.CreateDXGIFactory(factory_id, factory)
        end)
        if not ok or factory[0] == nil then
            return nil
        end
        return ffi.cast("IDXGIFactory *", factory[0])
    end

    --- Returns the record of one card, or nil for one without its own memory
    --- and for the software renderer of Windows.
    local function read_dxgi_adapter(adapter)
        local description = ffi.new("DXGI_ADAPTER_DESC")
        if adapter.lpVtbl.GetDesc(adapter, description) ~= 0 then
            return nil
        end
        local memory_bytes = tonumber(description.DedicatedVideoMemory)
        local name = read_wide_string(
            description.Description, ADAPTER_DESCRIPTION_UNITS
        )
        if memory_bytes == 0 or name:find("Basic Render Driver") then
            return nil
        end
        local luid = description.AdapterLuid
        return {
            name = name,
            mem_total_kb = math.floor(memory_bytes / 1024),
            -- How the performance counters name this card
            luid = "luid_0x" .. bit.tohex(luid.HighPart) .. "_0x"
                .. bit.tohex(luid.LowPart),
        }
    end

    --- Returns the records of all cards, or nil when DXGI is unavailable.
    local function list_dxgi_gpus()
        local factory = create_dxgi_factory()
        if not factory then
            return nil
        end
        local gpus = {}
        local adapter = ffi.new("IDXGIAdapter *[1]")
        local index = 0
        while factory.lpVtbl.EnumAdapters(factory, index, adapter) == 0 do
            gpus[#gpus + 1] = read_dxgi_adapter(adapter[0])
            adapter[0].lpVtbl.Release(adapter[0])
            index = index + 1
        end
        factory.lpVtbl.Release(factory)
        return gpus
    end

    do
        local PDH_FORMAT_DOUBLE = 0x200
        local PDH_MORE_DATA = bit.tobit(0x800007D2)
        local PDH_LAST_VALID_STATUS = 1
        local MEMORY_PATH = "\\GPU Adapter Memory(*)\\Dedicated Usage"
        local ENGINE_PATH = "\\GPU Engine(*)\\Utilization Percentage"
        local buffer_size = 64 * 1024
        local buffer = ffi.new("uint8_t[?]", buffer_size)

        --- Opens the performance counters of all graphics cards. Returns pdh
        --- (the library), query, memory and engines, or nil without counters.
        --- `memory` or `engines` is nil if only the other one exists.
        function windows.open_gpu_counters(load)
            local has_library, pdh = pcall(load, "pdh")
            local query = ffi.new("void *[1]")
            if not has_library or pdh.PdhOpenQueryA(nil, 0, query) ~= 0 then
                return nil
            end
            local function add_counter(path)
                local counter = ffi.new("void *[1]")
                local status = pdh.PdhAddEnglishCounterA(
                    query[0], path, 0, counter
                )
                return status == 0 and counter[0] or nil
            end
            local counters = {
                pdh = pdh, query = query[0],
                memory = add_counter(MEMORY_PATH),
                engines = add_counter(ENGINE_PATH),
            }
            if not counters.memory and not counters.engines then
                pdh.PdhCloseQuery(query[0])
                return nil
            end
            -- The load is measured from one collection to the next.
            pdh.PdhCollectQueryData(query[0])
            return counters
        end

        --- Returns the values of a counter by name, or nil if it has none.
        local function read_counter(pdh, counter)
            local size = ffi.new("uint32_t[1]")
            local count = ffi.new("uint32_t[1]")
            local items, status
            repeat
                size[0] = buffer_size
                items = ffi.cast("PDH_FMT_COUNTERVALUE_ITEM_A *", buffer)
                status = pdh.PdhGetFormattedCounterArrayA(
                    counter, PDH_FORMAT_DOUBLE, size, count, items
                )
                local is_too_small = status == PDH_MORE_DATA
                if is_too_small then
                    buffer_size = math.max(buffer_size * 2, size[0])
                    buffer = ffi.new("uint8_t[?]", buffer_size)
                end
            until not is_too_small
            if status ~= 0 then
                return nil
            end
            local values = {}
            for index = 0, count[0] - 1 do
                local item = items[index]
                if item.FmtValue.CStatus <= PDH_LAST_VALID_STATUS then
                    values[ffi.string(item.szName)] = item.FmtValue.doubleValue
                end
            end
            return values
        end

        --- Returns the used bytes of a card, or nil if they are unknown.
        local function sum_gpu_memory(luid, memory)
            local used_bytes
            for name, bytes in pairs(memory or {}) do
                if name:lower():find(luid, 1, true) then
                    used_bytes = (used_bytes or 0) + bytes
                end
            end
            return used_bytes
        end

        --- Returns the load of the busiest engine of a card in percent, like
        --- the Task Manager, or nil if it is unknown.
        local function find_gpu_load(luid, engines)
            local loads = {}
            local highest
            for name, load_pct in pairs(engines or {}) do
                -- Each process has its own value for the same engine.
                local engine = name:lower():match("luid_.*")
                if engine and engine:find(luid, 1, true) then
                    loads[engine] = (loads[engine] or 0) + load_pct
                    highest = math.max(highest or 0, loads[engine])
                end
            end
            return highest and math.min(100, math.floor(highest + 0.5))
        end

        --- Returns copies of the cards with their use. `memory` has the used
        --- bytes and `engines` the load in percent, both by counter name, or
        --- nil.
        function windows.add_gpu_use(cards, memory, engines)
            local gpus = {}
            for index, card in ipairs(cards) do
                local used_bytes = sum_gpu_memory(card.luid, memory)
                local used_kb = used_bytes and math.floor(used_bytes / 1024)
                gpus[index] = {
                    name = card.name,
                    util_pct = find_gpu_load(card.luid, engines),
                    mem_total_kb = card.mem_total_kb,
                    mem_used_kb = used_kb,
                    mem_used_pct = used_kb
                        and math.min(100, used_kb / card.mem_total_kb * 100),
                }
            end
            return gpus
        end

        --- Returns copies of the cards with what the counters tell now.
        function windows.measure_gpus(cards, counters)
            local memory, engines
            if counters
                and counters.pdh.PdhCollectQueryData(counters.query) == 0
            then
                memory = counters.memory
                    and read_counter(counters.pdh, counters.memory)
                engines = counters.engines
                    and read_counter(counters.pdh, counters.engines)
            end
            return windows.add_gpu_use(cards, memory, engines)
        end
    end

    local gpu_counters

    --- Looks for graphics cards, once: with NVML, which also reports their
    --- load, or else with DXGI and the performance counters.
    local function init_gpu_probes()
        if gpu_initialized then
            return
        end
        gpu_initialized = true
        local library, count = windows.open_nvml(ffi.load)
        if library then
            nvml_handle = library
            nvml_device_count = count
        else
            dxgi_cached_gpus = list_dxgi_gpus()
            if dxgi_cached_gpus and #dxgi_cached_gpus > 0 then
                gpu_counters = windows.open_gpu_counters(ffi.load)
            end
        end
    end

    read_gpu_stats = function()
        init_gpu_probes()
        local gpus = {}
        if nvml_handle and nvml_device_count > 0 then
            for i = 0, nvml_device_count - 1 do
                local dev = ffi.new("nvmlDevice_t[1]")
                if nvml_handle.nvmlDeviceGetHandleByIndex_v2(i, dev) == 0 then
                    local name_buf = ffi.new("char[64]")
                    nvml_handle.nvmlDeviceGetName(dev[0], name_buf, 64)
                    local mem = ffi.new("nvmlMemory_t")
                    nvml_handle.nvmlDeviceGetMemoryInfo(dev[0], mem)
                    local util = ffi.new("nvmlUtilization_t")
                    nvml_handle.nvmlDeviceGetUtilizationRates(dev[0], util)
                    local temp = ffi.new("unsigned int[1]")
                    local has_temp = (
                        nvml_handle.nvmlDeviceGetTemperature(dev[0], 0, temp)
                            == 0
                    )

                    local tot_kb = math.floor(tonumber(mem.total) / 1024)
                    local usd_kb = math.floor(tonumber(mem.used) / 1024)
                    local pct = tot_kb > 0 and (usd_kb / tot_kb * 100.0) or 0
                    table.insert(gpus, {
                        name = ffi.string(name_buf),
                        temp_c = has_temp and tonumber(temp[0]) or nil,
                        util_pct = tonumber(util.gpu),
                        mem_util_pct = tonumber(util.memory),
                        mem_total_kb = tot_kb,
                        mem_used_kb = usd_kb,
                        mem_used_pct = pct,
                    })
                end
            end
        elseif dxgi_cached_gpus and #dxgi_cached_gpus > 0 then
            return windows.measure_gpus(dxgi_cached_gpus, gpu_counters)
        end
        return gpus
    end

    local SYSTEM_PROCESS_INFORMATION_CLASS = 5
    local STATUS_INFO_LENGTH_MISMATCH = bit.tobit(0xC0000004)
    -- Room for processes that start between two calls.
    local PROCESS_BUFFER_SPARE_BYTES = 64 * 1024
    local process_buffer_size = 1024 * 1024
    local process_buffer = ffi.new("uint8_t[?]", process_buffer_size)

    local IDLE_PID = 0
    local PROCESS_COMMAND_LINE_CLASS = 60
    -- A UNICODE_STRING and the longest text that it can describe.
    local COMMAND_LINE_BUFFER_BYTES = ffi.sizeof("UNICODE_STRING") + 65536
    local command_line_buffer = ffi.new(
        "uint8_t[?]", COMMAND_LINE_BUFFER_BYTES
    )

    --- Returns the command line of an open process, or nil when it has none
    --- or Windows does not give it to us.
    local function read_command_line(process_handle)
        local status = ntdll.NtQueryInformationProcess(
            process_handle, PROCESS_COMMAND_LINE_CLASS, command_line_buffer,
            COMMAND_LINE_BUFFER_BYTES, nil
        )
        if status < 0 then
            return nil
        end
        local text = ffi.cast("UNICODE_STRING *", command_line_buffer)
        local raw = utf16_to_utf8(text.Buffer, text.Length / 2)
        local command_line = sanitize_process_text(
            raw:match("^%s*(.-)[%z%s]*$")
        )
        return command_line ~= "" and command_line or nil
    end

    --- Fills process_buffer with one record per process, enlarging it first
    --- when it is too small. Returns true, or nil and an error.
    local function query_process_records()
        local needed = ffi.new("uint32_t[1]")
        local status
        repeat
            status = ntdll.NtQuerySystemInformation(
                SYSTEM_PROCESS_INFORMATION_CLASS, process_buffer,
                process_buffer_size, needed
            )
            local is_too_small = status == STATUS_INFO_LENGTH_MISMATCH
            if is_too_small then
                process_buffer_size = PROCESS_BUFFER_SPARE_BYTES
                    + math.max(process_buffer_size, tonumber(needed[0]))
                process_buffer = ffi.new("uint8_t[?]", process_buffer_size)
            end
        until not is_too_small
        if status < 0 then
            return nil, "read process values: NTSTATUS 0x"
                .. bit.tohex(status)
        end
        return true
    end

    --- Returns what Windows tells about every process, by PID: start_time and
    --- cpu_time in 100 ns units, res_kb, read_bytes and written_bytes.
    -- The bytes are those of all files, pipes and devices: Windows tells the
    -- share of the disks only to administrators.
    -- This includes the processes that we may not open. On failure the table
    -- is empty, and an error follows.
    local function read_process_values()
        local ok, err = query_process_records()
        if not ok then
            return {}, err
        end
        local values = {}
        local offset = 0
        repeat
            local record = ffi.cast(
                "SYSTEM_PROCESS_INFORMATION *", process_buffer + offset
            )
            values[tonumber(record.UniqueProcessId)] = {
                start_time = filetime_to_num(record.CreateTime),
                cpu_time = filetime_to_num(record.KernelTime)
                    + filetime_to_num(record.UserTime),
                res_kb = tonumber(record.WorkingSetSize) / 1024,
                read_bytes = tonumber(record.ReadTransferCount),
                written_bytes = tonumber(record.WriteTransferCount),
            }
            local next_offset = tonumber(record.NextEntryOffset)
            offset = offset + next_offset
        until next_offset == 0
        if values[IDLE_PID] then
            values[IDLE_PID].cpu_time = nil -- The time that nothing ran
        end
        return values
    end

    local SNAPSHOT_PROCESSES = 0x02
    local QUERY_LIMITED_INFORMATION = 0x1000
    local INVALID_HANDLE = ffi.cast("void *", -1)
    local FILETIME_UNITS_PER_SEC = 1e7
    -- Below this, a process counts as sleeping.
    local MIN_RUNNING_CPU_PERCENT = 0.05

    --- Returns a handle of the current list of processes, or nil.
    local function take_process_snapshot()
        local snapshot = kernel32.CreateToolhelp32Snapshot(
            SNAPSHOT_PROCESSES, 0
        )
        if snapshot == INVALID_HANDLE or snapshot == nil then
            return nil
        end
        return snapshot
    end

    --- Iterates over the PROCESSENTRY32 of every process in `snapshot`. All of
    --- them share the same memory.
    local function each_process(snapshot)
        local entry = ffi.new("PROCESSENTRY32")
        entry.dwSize = ffi.sizeof(entry)
        local read_next = kernel32.Process32First
        return function()
            local ok = read_next(snapshot, entry)
            read_next = kernel32.Process32Next
            return ok ~= 0 and entry or nil
        end
    end

    --- Returns the command line of a process, or nil if it has none or Windows
    --- does not let us open it.
    local function read_command_line_of_pid(pid)
        local handle = pid ~= IDLE_PID
            and kernel32.OpenProcess(QUERY_LIMITED_INFORMATION, 0, pid)
        if not handle or handle == nil then
            return nil
        end
        local command_line = read_command_line(handle)
        kernel32.CloseHandle(handle)
        return command_line
    end

    --- Returns the CPU use between two CPU times, or 0 if one is unknown.
    --- 100% means all cores.
    local function compute_cpu_percent(cpu_time, previous_time, elapsed_sec)
        if not cpu_time or not previous_time or elapsed_sec <= 0 then
            return 0
        end
        local used_sec = (cpu_time - previous_time) / FILETIME_UNITS_PER_SEC
        return math.min(
            100, math.max(0, used_sec) / elapsed_sec * 100 / num_cores
        )
    end

    --- Returns the name and the ID of the owner. This is a guess: processes of
    --- a user session count as those of the current user.
    local function guess_process_owner(pid)
        local session = ffi.new("uint32_t[1]")
        if pid ~= IDLE_PID and pid ~= WINDOWS_SYSTEM_PID
            and kernel32.ProcessIdToSessionId(pid, session) ~= 0
            and session[0] > 0 then
            return os.getenv("USERNAME") or "User", 1000
        end
        return "SYSTEM", 0
    end

    -- Windows has no zombies: it does not list processes that have exited.
    -- Secure System has no threads, but it is running.
    local function pick_process_state(cpu_pct)
        return cpu_pct > MIN_RUNNING_CPU_PERCENT and "R" or "S"
    end

    -- The values of each process at the last refresh, by PID, with clock.
    local previous_processes = {}

    --- Returns the use of a process since the last refresh as cpu_pct,
    --- read_rate and write_rate, and remembers its values for the next one.
    local function update_process_use(pid, values, clock)
        local previous = previous_processes[pid]
        -- Another process with the same PID has other times.
        if not previous or previous.start_time ~= values.start_time then
            previous = { clock = clock }
        end
        values.clock = clock
        previous_processes[pid] = values
        local elapsed_sec = clock - previous.clock
        return {
            cpu_pct = compute_cpu_percent(
                values.cpu_time, previous.cpu_time, elapsed_sec
            ),
            read_rate = compute_byte_rate(
                values.read_bytes, previous.read_bytes, elapsed_sec
            ),
            write_rate = compute_byte_rate(
                values.written_bytes, previous.written_bytes, elapsed_sec
            ),
        }
    end

    --- Returns the seconds since a process has started, or 0 if unknown.
    local function compute_process_age(created, now)
        if not created or created <= 0 or now < created then
            return 0
        end
        return (now - created) / FILETIME_UNITS_PER_SEC
    end

    --- Returns the record of a process. `refresh` holds clock, now (as a
    --- FILETIME number), memory_kb and values.
    local function read_process(entry, refresh)
        local pid = entry.th32ProcessID
        local threads = tonumber(entry.cntThreads)
        local name = sanitize_process_text(ffi.string(entry.szExeFile))
        -- A process that has just exited has no values any more.
        local values = refresh.values[pid]
            or { res_kb = 0, read_bytes = 0, written_bytes = 0 }
        local command_line = read_command_line_of_pid(pid) or name
        local arguments = split_windows_arguments(command_line, name)
        local use = update_process_use(pid, values, refresh.clock)
        local username, uid = guess_process_owner(pid)
        return {
            pid = pid,
            ppid = entry.th32ParentProcessID,
            start_time = values.start_time,
            elapsed_sec = compute_process_age(values.start_time, refresh.now),
            cpu_time_sec = (values.cpu_time or 0) / FILETIME_UNITS_PER_SEC,
            comm = name,
            cmdline = command_line,
            arguments = arguments,
            short_command = arguments ~= "" and name .. " " .. arguments
                or name,
            state = pick_process_state(use.cpu_pct),
            nice = 0,
            cpu_pct = use.cpu_pct,
            mem_pct = refresh.memory_kb > 0
                and values.res_kb / refresh.memory_kb * 100 or 0,
            res_kb = values.res_kb,
            vsize_kb = values.res_kb,
            threads = threads,
            uid = uid,
            username = username,
            io_read_bytes = values.read_bytes,
            io_write_bytes = values.written_bytes,
            io_read_rate = use.read_rate,
            io_write_rate = use.write_rate,
            io_total_rate = use.read_rate + use.write_rate,
        }
    end

    -- Returns the processes, and an error when their values are unknown.
    read_process_table = function(mem_total_kb, now_clock)
        local snapshot = take_process_snapshot()
        if not snapshot then
            return {}
        end
        -- After the snapshot, so that no process in it is missing here.
        local values, values_err = read_process_values()
        local now = ffi.new("FILETIME")
        kernel32.GetSystemTimeAsFileTime(now)
        local refresh = {
            clock = now_clock,
            now = filetime_to_num(now),
            memory_kb = mem_total_kb,
            values = values,
        }
        local processes, is_listed = {}, {}
        for entry in each_process(snapshot) do
            local process = read_process(entry, refresh)
            table.insert(processes, process)
            is_listed[process.pid] = true
        end
        kernel32.CloseHandle(snapshot)
        for pid in pairs(previous_processes) do
            if not is_listed[pid] then
                previous_processes[pid] = nil
            end
        end
        return processes, values_err
    end

    terminate_process = function(pid)
        local h = kernel32.OpenProcess(0x0001, 0, pid)
        if h ~= nil then
            local ok = kernel32.TerminateProcess(h, 1)
            kernel32.CloseHandle(h)
            return (ok ~= 0), (ok == 0 and "TerminateProcess failed" or nil)
        end
        return false, "Access denied / process not found"
    end

    kill_process = function(pid)
        local h = kernel32.OpenProcess(0x0001, 0, pid)
        if h ~= nil then
            local ok = kernel32.TerminateProcess(h, 9)
            kernel32.CloseHandle(h)
            return (ok ~= 0), (ok == 0 and "TerminateProcess failed" or nil)
        end
        return false, "Access denied / process not found"
    end

    send_signal_to_process = function(pid, sig)
        if sig == 9 or sig == 15 then
            return kill_process(pid)
        end
        return false, "Signal not supported on Windows"
    end

    renice_process = function()
        return false
    end
else
    -- POSIX / Linux Telemetry Implementation
    local posix_stat
    if pcall(function() return ffi.C.__xstat end) then
        local stat_ver = (ffi.arch == "arm") and 3 or 1
        posix_stat = function(path, st)
            return ffi.C.__xstat(stat_ver, path, st)
        end
    else
        posix_stat = function(path, st) return ffi.C.stat(path, st) end
    end

    local SC_CLK_TCK = 2
    local clk_tck = 100
    pcall(function()
        local t = ffi.C.sysconf(SC_CLK_TCK)
        if t > 0 then clk_tck = tonumber(t) end
    end)

    -- /proc reports RSS in pages; 4 KiB is not universal (16K/64K on some ARM
    -- kernels).
    local SC_PAGESIZE = 30
    local PAGE_SIZE_KB = 4
    pcall(function()
        local size = ffi.C.sysconf(SC_PAGESIZE)
        if size > 0 then PAGE_SIZE_KB = tonumber(size) / 1024 end
    end)

    local prev_cpu_totals = {}

    --- Returns the contents of a file, or nil if it cannot be read. `format` is
    --- as in file:read() and means the whole file if omitted.
    local function read_file(path, format)
        local file = io.open(path, "r")
        if not file then
            return nil
        end
        local content = file:read(format or "*a")
        file:close()
        return content
    end

    read_cpu_stats = function()
        local f = io.open("/proc/stat", "r")
        if not f then return {}, 0 end

        local cores = {}
        local overall_pct = 0

        while true do
            local line = f:read("*l")
            if not line or not line:find("^cpu") then break end

            local name, user, nice, sys, idle, iowait, irq, softirq =
                line:match("^(cpu%w*)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")

            if name then
                user = tonumber(user) or 0
                nice = tonumber(nice) or 0
                sys  = tonumber(sys) or 0
                idle = tonumber(idle) or 0
                iowait = tonumber(iowait) or 0
                irq = tonumber(irq) or 0
                softirq = tonumber(softirq) or 0

                local busy = user + nice + sys + irq + softirq
                local total = busy + idle + iowait

                local prev = prev_cpu_totals[name]
                local pct = 0
                if prev then
                    local d_total = total - prev.total
                    local d_busy  = busy - prev.busy
                    if d_total > 0 then
                        pct = math.min(
                            100.0, math.max(0.0, (d_busy / d_total) * 100.0)
                        )
                    end
                end
                prev_cpu_totals[name] = { total = total, busy = busy }

                if name == "cpu" then
                    overall_pct = pct
                else
                    table.insert(cores, { name = name, pct = pct })
                end
            end
        end
        f:close()
        return cores, overall_pct
    end

    --- Returns the first whole number in a file, or nil without one. Files of a
    --- driver can exist and still give an error when read, for example while
    --- the GPU is asleep.
    local function read_first_integer(path)
        return tonumber((read_file(path) or ""):match("%d+"))
    end

    --- Returns the temperature in a system file in °C, or nil. The files have
    --- either degrees or thousandths.
    local function read_temperature(path)
        local value = tonumber(read_file(path, "*l"))
        if not value or value <= 0 then
            return nil
        end
        return value > 1000 and value / 1000 or value
    end

    --- Returns the first temperature of a hardware monitor, or nil if it is not
    --- one of the CPU.
    local function read_cpu_monitor(directory)
        local driver = (read_file(directory .. "/name", "*l") or ""):lower()
        for _, name in ipairs({ "coretemp", "k10temp", "zenpower", "cpu" }) do
            if driver:find(name, 1, true) then
                for input = 1, 5 do
                    local temp_c = read_temperature(
                        string.format("%s/temp%d_input", directory, input)
                    )
                    if temp_c then
                        return temp_c
                    end
                end
            end
        end
        return nil
    end

    local function read_cpu_temperature()
        for index = 0, 8 do
            local temp_c = read_cpu_monitor("/sys/class/hwmon/hwmon" .. index)
            if temp_c then
                return temp_c
            end
        end
        -- Not always the CPU, but better than nothing.
        for zone = 0, 5 do
            local temp_c = read_temperature(
                "/sys/class/thermal/thermal_zone" .. zone .. "/temp"
            )
            if temp_c then
                return temp_c
            end
        end
        return nil
    end

    read_cpu_sensors = function()
        local freq_khz = tonumber(read_file(
            "/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "*l"
        ))
        local freq_ghz = freq_khz and freq_khz > 0 and freq_khz / 1e6 or nil
        return read_cpu_temperature(), freq_ghz
    end

    read_memory_stats = function()
        local f = io.open("/proc/meminfo", "r")
        if not f then return {} end

        local mem = {}
        while true do
            local line = f:read("*l")
            if not line then break end
            local k, v = line:match("([^:]+):%s+(%d+)")
            if k and v then
                mem[k] = tonumber(v)
            end
        end
        f:close()

        local total = mem["MemTotal"] or 1
        local free = mem["MemFree"] or 0
        local avail = mem["MemAvailable"] or free
        local buffers = mem["Buffers"] or 0
        local cached = mem["Cached"] or 0
        local used = total - avail

        local swap_total = mem["SwapTotal"] or 0
        local swap_free = mem["SwapFree"] or 0
        local swap_used = swap_total - swap_free

        return {
            total_kb = total,
            used_kb = used,
            avail_kb = avail,
            buffers_kb = buffers,
            cached_kb = cached,
            used_pct = (used / total) * 100.0,
            swap_total_kb = swap_total,
            swap_used_kb = swap_used,
            swap_pct = (swap_total > 0) and ((swap_used / swap_total) * 100.0)
                or 0,
        }
    end

    --- Returns the byte counters of all network interfaces but loopback, for
    --- build_network_stats().
    local function read_interface_counters()
        local interfaces = {}
        local content = read_file("/proc/net/dev") or ""
        for line in content:gmatch("[^\n]+") do
            local name, counters = line:match("^%s*([^:]+):%s*(.*)$")
            if name and name ~= "lo" then
                local values = {}
                for value in counters:gmatch("%S+") do
                    table.insert(values, tonumber(value) or 0)
                end
                table.insert(interfaces, {
                    name = name, rx = values[1] or 0, tx = values[9] or 0,
                })
            end
        end
        return interfaces
    end

    local previous_interfaces = {}
    local previous_network_clock = 0

    -- Like read_process_table, the next two functions time their own reads and
    -- ignore the time of the refresh that callers pass.
    read_network_stats = function()
        local read_clock = monotonic_now()
        local interfaces = read_interface_counters()
        local stats = build_network_stats(
            interfaces, previous_interfaces, read_clock - previous_network_clock
        )
        previous_interfaces = {}
        for _, interface in ipairs(interfaces) do
            previous_interfaces[interface.name] = interface
        end
        previous_network_clock = read_clock
        return stats
    end


    --- Returns a path from /proc/mounts as it really is. There, the kernel
    --- writes spaces, tabs, line breaks and backslashes as "\040" and so on.
    local function decode_mount_path(path)
        return (path:gsub("\\([0-3][0-7][0-7])", function(octal)
            return string.char(tonumber(octal, 8))
        end))
    end

    -- The most important mount points come first. All others come last.
    local MOUNT_PRIORITIES = {
        { "^/$", 1 }, { "^/home$", 2 }, { "^/boot$", 3 }, { "^/boot/", 3 },
        { "^/var", 50 }, { "^/srv", 60 }, { "^/root", 70 },
    }

    local function get_mount_priority(path)
        for _, entry in ipairs(MOUNT_PRIORITIES) do
            if path:find(entry[1]) then
                return entry[2]
            end
        end
        return 100
    end

    --- Returns the mounted disks by priority. Lists each device once, with its
    --- most important mount point: Btrfs mounts the same one many times.
    local function list_mounted_disks()
        local by_device = {}
        for line in (read_file("/proc/mounts") or ""):gmatch("[^\n]+") do
            local device, path, fstype =
                line:match("^(/dev/%S+)%s+(%S+)%s+(%S+)")
            if device and not device:find("^/dev/loop") then
                path = decode_mount_path(path)
                local priority = get_mount_priority(path)
                local known = by_device[device]
                if not known or priority < known.priority then
                    by_device[device] = {
                        device = device, path = path, fstype = fstype,
                        priority = priority,
                    }
                end
            end
        end
        local disks = {}
        for _, disk in pairs(by_device) do
            table.insert(disks, disk)
        end
        table.sort(disks, function(a, b)
            if a.priority == b.priority then
                return a.path < b.path
            end
            return a.priority < b.priority
        end)
        return disks
    end

    --- Returns the size and use of a disk, or nil if they cannot be read.
    local function measure_disk(disk)
        local info = ffi.new("struct statvfs")
        if ffi.C.statvfs(disk.path, info) ~= 0 then
            return nil
        end
        local block_size = tonumber(info.f_frsize)
        if block_size <= 0 then
            block_size = tonumber(info.f_bsize)
        end
        local total = tonumber(info.f_blocks) * block_size
        local free = tonumber(info.f_bfree) * block_size
        local available = tonumber(info.f_bavail) * block_size
        local used = math.max(0, total - free)
        -- df convention: reserved blocks count as unavailable, not as free
        -- space.
        local usable = used + available
        return {
            mount = sanitize_process_text(disk.path),
            device = disk.device,
            fstype = disk.fstype,
            total_bytes = total,
            used_bytes = used,
            avail_bytes = available,
            used_pct = usable > 0 and used / usable * 100 or 0,
        }
    end

    -- Whole disks, without partitions, which would count twice.
    local DISK_NAMES = {
        "^sd[a-z]$", "^nvme%d+n%d+$", "^vd[a-z]$", "^mmcblk%d+$", "^hd[a-z]$",
        "^xvd[a-z]$",
    }
    local SECTOR_BYTES = 512

    local function is_whole_disk(name)
        for _, pattern in ipairs(DISK_NAMES) do
            if name:find(pattern) then
                return true
            end
        end
        return false
    end

    --- Returns the bytes read from and written to all disks since the start of
    --- the system, or nil if they cannot be read.
    local function read_disk_counters()
        local content = read_file("/proc/diskstats")
        if not content then
            return nil
        end
        local read_bytes, written_bytes = 0, 0
        for line in content:gmatch("[^\n]+") do
            -- Fields 3, 6 and 10: name, sectors read, sectors written
            local name, read_sectors, written_sectors = line:match(
                "%d+%s+%d+%s+(%S+)%s+%d+%s+%d+%s+(%d+)"
                    .. "%s+%d+%s+%d+%s+%d+%s+(%d+)"
            )
            if name and is_whole_disk(name) then
                read_bytes = read_bytes + tonumber(read_sectors) * SECTOR_BYTES
                written_bytes = written_bytes
                    + tonumber(written_sectors) * SECTOR_BYTES
            end
        end
        return read_bytes, written_bytes
    end

    local previous_disk = { clock = 0 }

    read_storage_stats = function()
        local mounts = {}
        for _, disk in ipairs(list_mounted_disks()) do
            table.insert(mounts, measure_disk(disk))
        end
        local stats = { mounts = mounts, read_speed = 0, write_speed = 0 }
        local clock = monotonic_now()
        local read, written = read_disk_counters()
        if read then
            local elapsed_sec = clock - previous_disk.clock
            stats.read_speed = compute_byte_rate(
                read, previous_disk.read, elapsed_sec
            )
            stats.write_speed = compute_byte_rate(
                written, previous_disk.written, elapsed_sec
            )
            previous_disk = { read = read, written = written, clock = clock }
        end
        return stats
    end

    read_loadavg = function()
        local f = io.open("/proc/loadavg", "r")
        if not f then return "0.00 0.00 0.00", "0/0" end
        local content = f:read("*l") or ""
        f:close()
        local l1, l5, l15, tasks = content:match(
            "^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)"
        )
        return string.format(
            "%s %s %s", l1 or "0.00", l5 or "0.00", l15 or "0.00"
        ), tasks
            or ""
    end

    local cached_linux_os = nil
    local cached_linux_cpu = nil

    read_os_info = function()
        if cached_linux_os then return cached_linux_os end
        local f = io.open("/etc/os-release", "r")
        if f then
            for line in f:lines() do
                local p = line:match('^PRETTY_NAME="?([^"\r\n]+)"?')
                if p then cached_linux_os = p; break end
                if not cached_linux_os then
                    local n = line:match('^NAME="?([^"\r\n]+)"?')
                    if n then cached_linux_os = n end
                end
            end
            f:close()
        end
        if not cached_linux_os then
            pcall(function()
                local u = ffi.new("struct utsname")
                if ffi.C.uname(u) == 0 then
                    cached_linux_os = ffi.string(u.sysname) .. " "
                        .. (ffi.string(u.release):match("^%d+%.%d+") or "")
                end
            end)
        end
        cached_linux_os = cached_linux_os or "Linux"
        return cached_linux_os
    end

    read_cpu_model = function()
        if cached_linux_cpu then return cached_linux_cpu end
        local f = io.open("/proc/cpuinfo", "r")
        if f then
            for line in f:lines() do
                local m = line:match("^model name%s*:%s*(.+)")
                    or line:match("^Model%s*:%s*(.+)")
                    or line:match("^Hardware%s*:%s*(.+)")
                    or line:match("^Processor%s*:%s*(.+)")
                if m then
                    cached_linux_cpu = m:gsub("%(R%)", ""):gsub("%(TM%)", "")
                        :gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
                    if #cached_linux_cpu > 0 then break end
                end
            end
            f:close()
        end
        if not cached_linux_cpu
            or #cached_linux_cpu == 0
            or cached_linux_cpu == "BCM2835" then
            local f_dt = io.open("/sys/firmware/devicetree/base/model", "r")
                or io.open("/proc/device-tree/model", "r")
            if f_dt then
                local m = f_dt:read("*a")
                f_dt:close()
                if m and #m > 0 then
                    local clean_m = m:gsub("%z", ""):gsub("%s+", " ")
                        :gsub("^%s+", ""):gsub("%s+$", "")
                    if #clean_m > 0 then cached_linux_cpu = clean_m end
                end
            end
        end
        if not cached_linux_cpu or #cached_linux_cpu == 0 then
            local f_dmi = io.open("/sys/class/dmi/id/product_name", "r")
            if f_dmi then
                local m = f_dmi:read("*l")
                f_dmi:close()
                if m and #m > 0 then
                    local clean_m = m:gsub("%s+", " "):gsub("^%s+", "")
                        :gsub("%s+$", "")
                    if #clean_m > 0 then cached_linux_cpu = clean_m end
                end
            end
        end
        cached_linux_cpu = cached_linux_cpu or "Linux CPU"
        return cached_linux_cpu
    end

    -- NVIDIA graphics cards, through the library of their driver

    local NVML_DECLARATIONS = [[
        typedef void* nvmlDevice_t;
        typedef struct {
            unsigned long long total;
            unsigned long long free;
            unsigned long long used;
        } nvmlMemory_t;
        typedef struct {
            unsigned int gpu;
            unsigned int memory;
        } nvmlUtilization_t;
        int nvmlInit_v2(void);
        int nvmlShutdown(void);
        int nvmlDeviceGetCount_v2(unsigned int *deviceCount);
        int nvmlDeviceGetHandleByIndex_v2(
            unsigned int index, nvmlDevice_t *device);
        int nvmlDeviceGetName(
            nvmlDevice_t device, char *name, unsigned int length);
        int nvmlDeviceGetMemoryInfo(
            nvmlDevice_t device, nvmlMemory_t *memory);
        int nvmlDeviceGetUtilizationRates(
            nvmlDevice_t device, nvmlUtilization_t *utilization);
        int nvmlDeviceGetTemperature(
            nvmlDevice_t device, int sensorType,
            unsigned int *temp);
    ]]

    -- `library` stays nil without an NVIDIA card or its driver.
    local nvml = { is_started = false, library = nil, gpu_count = 0 }

    local function load_nvml()
        for _, name in ipairs({ "libnvidia-ml.so.1", "libnvidia-ml.so" }) do
            local ok, library = pcall(ffi.load, name)
            if ok then
                return library
            end
        end
        return nil
    end

    --- Starts the library and returns the number of its GPUs.
    local function count_nvidia_gpus(library)
        if library.nvmlInit_v2() ~= 0 then
            return 0
        end
        local count = ffi.new("unsigned int[1]")
        if library.nvmlDeviceGetCount_v2(count) ~= 0 then
            return 0
        end
        return count[0]
    end

    local function start_nvml()
        nvml.is_started = true
        local library = load_nvml()
        if not library then
            return
        end
        -- Fails if the types are declared already, which does no harm.
        pcall(ffi.cdef, NVML_DECLARATIONS)
        local ok, count = pcall(count_nvidia_gpus, library)
        if ok and count > 0 then
            nvml.library, nvml.gpu_count = library, count
        end
    end

    --- Returns the record of an NVIDIA GPU, or nil if it cannot be read.
    local function read_nvidia_gpu(index)
        local device = ffi.new("nvmlDevice_t[1]")
        if nvml.library.nvmlDeviceGetHandleByIndex_v2(index, device) ~= 0 then
            return nil
        end
        local name = ffi.new("char[64]")
        nvml.library.nvmlDeviceGetName(device[0], name, 64)
        local memory = ffi.new("nvmlMemory_t")
        nvml.library.nvmlDeviceGetMemoryInfo(device[0], memory)
        local use = ffi.new("nvmlUtilization_t")
        nvml.library.nvmlDeviceGetUtilizationRates(device[0], use)
        local temp_c = ffi.new("unsigned int[1]")
        local has_temp = nvml.library.nvmlDeviceGetTemperature(
            device[0], 0, temp_c
        ) == 0
        local total_kb = math.floor(tonumber(memory.total) / 1024)
        local used_kb = math.floor(tonumber(memory.used) / 1024)
        return {
            name = ffi.string(name),
            temp_c = has_temp and tonumber(temp_c[0]) or nil,
            util_pct = tonumber(use.gpu),
            mem_util_pct = tonumber(use.memory),
            mem_total_kb = total_kb,
            mem_used_kb = used_kb,
            mem_used_pct = total_kb > 0 and used_kb / total_kb * 100 or 0,
        }
    end

    -- Other graphics cards, through the files of their driver

    local GPU_NAMES_BY_DRIVER = {
        i915 = "Intel HD/UHD Graphics",
        xe = "Intel HD/UHD Graphics",
        amdgpu = "AMD Radeon Graphics",
        radeon = "AMD Radeon Graphics",
        nouveau = "NVIDIA Graphics (nouveau)",
        v3d = "Broadcom VideoCore 3D Graphics",
        vc4 = "Broadcom VideoCore 3D Graphics",
        ["vc4-drm"] = "Broadcom VideoCore 3D Graphics",
        panfrost = "ARM Mali Graphics",
        mali = "ARM Mali Graphics",
        msm = "Qualcomm Adreno Graphics",
        freedreno = "Qualcomm Adreno Graphics",
    }
    local RASPBERRY_PI_DRIVERS = { v3d = true, vc4 = true, ["vc4-drm"] = true }
    local MAX_GRAPHICS_CARDS = 8

    -- Names by card number, so that lspci runs only once for each. false means
    -- that the card has no known name.
    local card_names = {}

    --- Returns the output of a shell command, or "".
    local function read_command_output(command)
        local pipe = io.popen(command .. " 2>/dev/null")
        if not pipe then
            return ""
        end
        local output = pipe:read("*a") or ""
        pipe:close()
        return output
    end

    --- Returns the name from a line of lspci, such as "Intel HD Graphics 530"
    --- for "... Intel Corporation HD Graphics 530 [HD Graphics 530] (rev 06)".
    local function parse_pci_name(line)
        local description = line:match(":%s+(.-)%s*%(rev")
            or line:match(":%s+(.*)")
        if not description then
            return nil
        end
        -- "Advanced Micro Devices, Inc. [AMD/ATI] Navi 23 [Radeon RX 6600]"
        local amd_device = description:match(
            "^Advanced Micro.-%[AMD.-%]%s+(.+)"
        )
        if amd_device then
            return "AMD " .. (amd_device:match("%[(.-)%]") or amd_device)
        end
        local product = description:match("%[(.-)%]")
        if not product or product:find("^%x%x%x%x") then
            return (description:gsub("^Corporation%s+", ""))
        end
        local brand = description:match("^Intel") or description:match("^AMD")
        return brand and brand .. " " .. product or product
    end

    --- Returns slot, driver and type of a graphics card, or nil without one.
    local function read_card_identity(directory)
        local content = read_file(directory .. "/device/uevent")
        if not content then
            return nil
        end
        local function get_value(key)
            return ("\n" .. content):match("\n" .. key .. "=(%S+)")
        end
        return {
            slot = get_value("PCI_SLOT_NAME"),
            driver = get_value("DRIVER"),
            compatible = get_value("OF_COMPATIBLE_0") or "",
        }
    end

    --- Returns the name of a graphics card, or nil if it is not a known one.
    local function find_card_name(card)
        if card.slot and card.slot:find("^%x+:%x+:%x+%.%x$") then
            local line = read_command_output("lspci -s " .. card.slot)
                :match("^[^\n]+")
            local name = line and parse_pci_name(line)
            if name then
                return name
            end
        end
        if RASPBERRY_PI_DRIVERS[card.driver] then
            if card.compatible:find("2712") then
                return "Broadcom VideoCore VII (RPi 5)"
            elseif card.compatible:find("2711") then
                return "Broadcom VideoCore VI (RPi 4)"
            end
        end
        return GPU_NAMES_BY_DRIVER[card.driver]
    end

    --- Returns the current frequency of an Intel GPU in GHz, or nil.
    local function read_card_frequency(directory, index)
        for _, path in ipairs({
            directory .. "/gt_act_freq_mhz",
            directory .. "/device/drm/card" .. index .. "/gt_act_freq_mhz",
            directory .. "/gt_cur_freq_mhz",
        }) do
            -- The actual frequency is 0 while the GPU is idle.
            local freq_mhz = read_first_integer(path)
            if freq_mhz and freq_mhz > 0 then
                return freq_mhz / 1000
            end
        end
        return nil
    end

    --- Returns the temperature of a thermal zone in °C, or nil.
    local function read_zone_temperature(zone)
        local value = read_first_integer(
            "/sys/class/thermal/thermal_zone" .. zone .. "/temp"
        )
        return value and math.floor(value / 1000 + 0.5)
    end

    local function read_raspberry_pi_frequency()
        local freq_hz = tonumber(
            read_command_output("vcgencmd measure_clock core"):match("=(%d+)")
        )
        return freq_hz and freq_hz > 0 and freq_hz / 1e9 or nil
    end

    --- Returns the total and the used memory of a graphics card in bytes, or
    --- nil if it has none of its own or one of them cannot be read.
    local function read_card_memory(directory)
        local total = read_first_integer(
            directory .. "/device/mem_info_vram_total"
        )
        local used = read_first_integer(
            directory .. "/device/mem_info_vram_used"
        )
        if not total or total == 0 or not used then
            return nil
        end
        return total, used
    end

    --- Returns the record of a graphics card, or nil if there is none or it is
    --- not a known one.
    local function read_graphics_card(index)
        local directory = "/sys/class/drm/card" .. index
        local card = read_card_identity(directory)
        if not card then
            return nil
        end
        if card_names[index] == nil then
            card_names[index] = find_card_name(card) or false
        end
        if not card_names[index] then
            return nil
        end
        local total, used = read_card_memory(directory)
        local gpu = {
            name = card_names[index],
            util_pct = read_first_integer(
                directory .. "/device/gpu_busy_percent"
            ),
            freq_ghz = read_card_frequency(directory, index),
        }
        if RASPBERRY_PI_DRIVERS[card.driver] then
            gpu.temp_c = read_zone_temperature(0)
            gpu.freq_ghz = gpu.freq_ghz or read_raspberry_pi_frequency()
        end
        gpu.is_integrated = not total or total < 1024
        if not gpu.is_integrated then
            gpu.mem_total_kb = math.floor(total / 1024)
            gpu.mem_used_kb = math.floor(used / 1024)
            gpu.mem_used_pct = gpu.mem_used_kb / gpu.mem_total_kb * 100
        end
        return gpu
    end

    -- NVIDIA Jetson boards: Nano, TX1, TX2, Xavier and Orin

    local TEGRA_DIRECTORIES = {
        "/sys/devices/gpu.0",
        "/sys/devices/57000000.gpu",
        "/sys/devices/17000000.gp10b",
        "/sys/devices/17000000.gv11b",
        "/sys/devices/platform/17000000.ga10b",
    }
    local TEGRA_FREQUENCY_NAMES = { "%.gpu$", "gv11b", "ga10b", "gp10b" }
    local TEGRA_NAMES = {
        { "gm20b", "NVIDIA Tegra Maxwell GPU" },
        { "gp10b", "NVIDIA Tegra Pascal GPU" },
        { "gv11b", "NVIDIA Tegra Volta GPU" },
        { "ga10b", "NVIDIA Tegra Ampere GPU" },
    }

    local function find_tegra_directory()
        for _, directory in ipairs(TEGRA_DIRECTORIES) do
            local file = io.open(directory .. "/load", "r")
            if file then
                file:close()
                return directory
            end
        end
        return nil
    end

    --- Returns the names in a directory, or nil if it cannot be read.
    local function list_directory(path)
        local directory = ffi.C.opendir(path)
        if directory == nil then
            return nil
        end
        local names = {}
        local entry = ffi.C.readdir(directory)
        while entry ~= nil do
            table.insert(names, ffi.string(entry.d_name))
            entry = ffi.C.readdir(directory)
        end
        ffi.C.closedir(directory)
        return names
    end

    --- Returns the files that can have the frequency of a Tegra GPU.
    local function list_tegra_frequency_files(directory)
        local paths = {
            directory .. "/devfreq/57000000.gpu/cur_freq",
            "/sys/class/devfreq/57000000.gpu/cur_freq",
            directory .. "/devfreq/cur_freq",
        }
        for _, name in ipairs(list_directory("/sys/class/devfreq") or {}) do
            for _, pattern in ipairs(TEGRA_FREQUENCY_NAMES) do
                if name:find(pattern) then
                    table.insert(
                        paths, "/sys/class/devfreq/" .. name .. "/cur_freq"
                    )
                    break
                end
            end
        end
        return paths
    end

    local function read_tegra_frequency(directory)
        for _, path in ipairs(list_tegra_frequency_files(directory)) do
            local freq_hz = read_first_integer(path)
            if freq_hz and freq_hz > 0 then
                return freq_hz / 1e9
            end
        end
        return nil
    end

    local function read_tegra_temperature()
        for zone = 0, 9 do
            local kind = read_file(
                "/sys/class/thermal/thermal_zone" .. zone .. "/type", "*l"
            )
            if kind and kind:upper():find("GPU", 1, true) then
                local temp_c = read_zone_temperature(zone)
                if temp_c then
                    return temp_c
                end
            end
        end
        return nil
    end

    local function read_tegra_name()
        local compatible = read_file("/proc/device-tree/gpu/compatible") or ""
        for _, entry in ipairs(TEGRA_NAMES) do
            if compatible:find(entry[1], 1, true) then
                return entry[2]
            end
        end
        return "NVIDIA Tegra GPU"
    end

    --- Returns the record of a Tegra GPU, or nil without one.
    local function read_tegra_gpu()
        local directory = find_tegra_directory()
        if not directory then
            return nil
        end
        -- In tenths of a percent
        local load = read_first_integer(directory .. "/load")
        return {
            name = read_tegra_name(),
            temp_c = read_tegra_temperature(),
            util_pct = load and math.min(100, math.floor(load / 10 + 0.5)),
            freq_ghz = read_tegra_frequency(directory),
            is_integrated = true,
        }
    end

    --- Returns all NVIDIA GPUs or, without any, the first other one.
    read_gpu_stats = function()
        if not nvml.is_started then
            start_nvml()
        end
        local gpus = {}
        if nvml.library then
            for index = 0, nvml.gpu_count - 1 do
                table.insert(gpus, read_nvidia_gpu(index))
            end
            return gpus
        end
        for index = 0, MAX_GRAPHICS_CARDS - 1 do
            local gpu = read_graphics_card(index)
            if gpu then
                return { gpu }
            end
        end
        return { read_tegra_gpu() }
    end

    --- Returns the fields of /proc/<pid>/stat that luatop uses, or nil. The
    --- name can contain spaces, parentheses and line breaks, so it ends at the
    --- last parenthesis.
    local function parse_process_stat(content)
        local name, rest = content:match("%((.*)%)%s+(.*)$")
        if not name then
            return nil
        end
        local fields = {}
        for field in rest:gmatch("%S+") do
            table.insert(fields, field)
        end
        return {
            comm = sanitize_process_text(name),
            state = fields[1] or "R",
            ppid = tonumber(fields[2]) or 0,
            -- Time in user mode and in the kernel
            cpu_ticks = (tonumber(fields[12]) or 0)
                + (tonumber(fields[13]) or 0),
            nice = tonumber(fields[17]) or 0,
            threads = tonumber(fields[18]) or 1,
            start_time = tonumber(fields[20]) or 0,
            vsize_bytes = tonumber(fields[21]) or 0,
            res_pages = tonumber(fields[22]) or 0,
        }
    end

    --- Returns the CPU use since `previous`, or 0 without it. 100% is one core,
    --- so threads can add up to more.
    local function compute_cpu_percent(cpu_ticks, previous, clock)
        local elapsed_sec = previous and clock - previous.clock or 0
        local ticks = previous and cpu_ticks - previous.cpu_ticks or 0
        if elapsed_sec <= 0 or ticks < 0 then
            return 0
        end
        return ticks / clk_tck / elapsed_sec * 100
    end

    --- Returns the seconds since a process has started, or 0 if unknown.
    local function compute_process_age(stat, uptime_sec)
        if uptime_sec <= 0 or stat.start_time <= 0 then
            return 0
        end
        return math.max(0, uptime_sec - stat.start_time / clk_tck)
    end

    --- Returns the bytes a process has read from and written to disks, or nil
    --- if this user may not see them.
    local function read_process_io(directory)
        local content = read_file(directory .. "/io")
        if not content or content == "" then
            return nil
        end
        return {
            read = tonumber(content:match("%f[%w_]read_bytes:%s*(%d+)")) or 0,
            written = tonumber(content:match("%f[%w_]write_bytes:%s*(%d+)"))
                or 0,
        }
    end

    --- Adds the disk use to `process`. `io_counters` and `previous` are from
    --- read_process_io(), with the time in clock, and can be nil.
    local function add_process_io(process, io_counters, previous)
        local current = io_counters or { read = 0, written = 0, clock = 0 }
        previous = io_counters and previous or { clock = 0 }
        local elapsed_sec = current.clock - previous.clock
        process.io_read_bytes = current.read
        process.io_write_bytes = current.written
        process.io_read_rate = compute_byte_rate(
            current.read, previous.read, elapsed_sec
        )
        process.io_write_rate = compute_byte_rate(
            current.written, previous.written, elapsed_sec
        )
        process.io_total_rate = process.io_read_rate + process.io_write_rate
    end

    local stat_buffer = ffi.new("struct stat")

    local function read_process_owner(directory)
        if posix_stat(directory, stat_buffer) ~= 0 then
            return 0
        end
        return tonumber(stat_buffer.st_uid)
    end

    -- What the last refresh read about each process, by PID.
    local previous_processes = {}

    --- Returns the values of the last refresh, or {} if the PID is new or now
    --- belongs to another process.
    local function get_previous_process(pid, start_time)
        local previous = previous_processes[pid]
        if previous and previous.start_time == start_time then
            return previous
        end
        return {}
    end

    --- Returns the record of a process, or nil if it has ended. `totals` holds
    --- uptime_sec and memory_kb of the system.
    local function read_process(pid, totals)
        local directory = "/proc/" .. pid
        local uid = read_process_owner(directory)
        -- Not the time of the refresh: this read can be delayed, which would
        -- make the interval too short.
        local clock = monotonic_now()
        local stat = parse_process_stat(read_file(directory .. "/stat") or "")
        if not stat then
            return nil
        end
        local previous = get_previous_process(pid, stat.start_time)
        local res_kb = stat.res_pages * PAGE_SIZE_KB
        local process = {
            pid = pid,
            ppid = stat.ppid,
            elapsed_sec = compute_process_age(stat, totals.uptime_sec),
            cpu_time_sec = stat.cpu_ticks / clk_tck,
            comm = stat.comm,
            cmdline = stat.comm,
            state = stat.state,
            nice = stat.nice,
            threads = stat.threads,
            cpu_pct = compute_cpu_percent(stat.cpu_ticks, previous.cpu, clock),
            mem_pct = totals.memory_kb > 0
                and res_kb / totals.memory_kb * 100 or 0,
            res_kb = res_kb,
            vsize_kb = math.floor(stat.vsize_bytes / 1024),
            uid = uid,
            username = resolve_username(uid),
            start_time = stat.start_time,
        }
        local command = read_file(directory .. "/cmdline", LIST_COMMAND_BYTES)
        if command then
            process.cmdline, process.arguments = parse_command_line(command)
        end
        local io_counters = read_process_io(directory)
        if io_counters then
            io_counters.clock = clock
        end
        add_process_io(process, io_counters, previous.io)
        previous_processes[pid] = {
            start_time = stat.start_time,
            cpu = { cpu_ticks = stat.cpu_ticks, clock = clock },
            io = io_counters or previous.io,
        }
        return process
    end

    --- Returns the PIDs of all processes, or nil if they cannot be read.
    local function list_pids()
        local names = list_directory("/proc")
        if not names then
            return nil
        end
        local pids = {}
        for _, name in ipairs(names) do
            table.insert(pids, tonumber(name:match("^%d+$")))
        end
        return pids
    end

    -- Callers also pass the time of the refresh, which only the Windows version
    -- uses.
    read_process_table = function(mem_total_kb)
        local pids = list_pids()
        if not pids then
            return {}
        end
        local uptime = read_file("/proc/uptime") or ""
        local totals = {
            uptime_sec = tonumber(uptime:match("^%d+%.?%d*")) or 0,
            memory_kb = mem_total_kb,
        }
        local processes, is_listed = {}, {}
        for _, pid in ipairs(pids) do
            is_listed[pid] = true
            table.insert(processes, read_process(pid, totals))
        end
        for pid in pairs(previous_processes) do
            if not is_listed[pid] then
                previous_processes[pid] = nil
            end
        end
        return processes
    end

    --- Sends signal `sig` to one process. Returns true, or false and an error.
    send_signal_to_process = function(pid, sig)
        -- kill() would signal a whole process group for 0 or a negative
        -- number, and every process of the user for -1.
        if pid <= 0 then
            return false, "Invalid process ID " .. pid
        end
        if ffi.C.kill(pid, sig) ~= 0 then
            return false, "Access denied or process exited"
        end
        return true
    end

    terminate_process = function(pid)
        return send_signal_to_process(pid, 15)
    end

    kill_process = function(pid)
        return send_signal_to_process(pid, 9)
    end

    renice_process = function(pid, new_nice)
        local ret = ffi.C.setpriority(0, pid, new_nice)
        return (ret == 0)
    end
end

-- =============================================================================
-- 5. Smart Process Filter Engine
-- =============================================================================
local smart_filter = {
    BYTE_UNITS = { k = 1024, m = 1024 ^ 2, g = 1024 ^ 3, t = 1024 ^ 4 },
    SECOND_UNITS = { m = 60, h = 3600, d = 86400 },
}

--- Returns the number in `text` times its unit, such as 2048 for "2k" or "2KB".
--- Returns 0 if it is not a number.
function smart_filter.parse_bytes(text)
    local number, unit = text:lower():match("^(%d+%.?%d*)([kmgt]?)b?$")
    if not number then
        return tonumber(text) or 0
    end
    return tonumber(number) * (smart_filter.BYTE_UNITS[unit] or 1)
end

--- Like parse_bytes(), but numbers without a unit count `default_unit` bytes.
function smart_filter.parse_size(text, default_unit)
    local bytes = smart_filter.parse_bytes(text)
    if text:find("[kmgtb]$") then
        return bytes
    end
    return bytes * default_unit
end

function smart_filter.parse_seconds(text)
    local number, unit = text:match("^(%d+%.?%d*)([smhd]?)$")
    if not number then
        return tonumber(text) or 0
    end
    return tonumber(number) * (smart_filter.SECOND_UNITS[unit] or 1)
end

-- What can be compared with < and >: a pattern for the name and its short
-- forms, how to read the limit, and how to get the value of a process. A limit
-- of nil means that this is not a comparison but text.
smart_filter.COMPARISONS = {
    {
        name = "^cpu$",
        parse_limit = function(text)
            return tonumber(text:match("^%d+%.?%d*$"))
        end,
        get_value = function(process)
            return process.cpu_pct or 0
        end,
    },
    {
        name = "^me?m?$",
        parse_limit = function(text)
            return smart_filter.parse_size(text, smart_filter.BYTE_UNITS.m)
        end,
        get_value = function(process)
            return (process.res_kb or 0) * 1024
        end,
    },
    {
        name = "^io$",
        parse_limit = function(text)
            return smart_filter.parse_size(text, smart_filter.BYTE_UNITS.k)
        end,
        get_value = function(process)
            return process.io_total_rate or 0
        end,
    },
    {
        name = "^ti?m?e?$",
        parse_limit = smart_filter.parse_seconds,
        get_value = function(process)
            return process.elapsed_sec or 0
        end,
    },
    {
        name = "^el?a?p?s?e?d?$",
        parse_limit = smart_filter.parse_seconds,
        get_value = function(process)
            return process.elapsed_sec or 0
        end,
    },
}

--- Returns whether `process` fulfills a comparison such as "cpu>10", or nil if
--- `term` is not one. Both > and < include the limit itself.
function smart_filter.match_comparison(process, term)
    local name, operator, limit_text = term:match("^(%a+)([<>])=?([%w%.]+)$")
    for _, comparison in ipairs(name and smart_filter.COMPARISONS or {}) do
        if name:find(comparison.name) then
            local limit = comparison.parse_limit(limit_text)
            local value = comparison.get_value(process)
            if not limit then
                return nil
            elseif operator == ">" then
                return value >= limit
            end
            return value <= limit
        end
    end
    return nil
end

--- Returns whether `process` has the user, state or PID that `term` asks for,
--- such as "user:root", or nil if `term` does not ask for one.
function smart_filter.match_property(process, term)
    local user = term:match("^us?e?r?:(.*)$")
    if user then
        return smart_filter.contains(process.username, user)
    end
    local state = term:match("^st?a?t?e?:(.*)$")
    if state then
        return smart_filter.contains(process.state, state)
    end
    local pid = term:match("^pi?d?:(%d+)$")
    if pid then
        return process.pid == tonumber(pid)
    end
    return nil
end

--- Returns whether `text` (may be nil) contains `part`, which is in lower case.
function smart_filter.contains(text, part)
    return (text or ""):lower():find(part, 1, true) ~= nil
end

function smart_filter.match_text(process, term)
    return smart_filter.contains(process.comm, term)
        or smart_filter.contains(process.cmdline, term)
        or smart_filter.contains(process.username, term)
        or smart_filter.contains(tostring(process.pid), term)
end

--- Returns whether `process` matches all terms of `query`.
function smart_filter.match(process, query)
    for term in (query or ""):lower():gmatch("%S+") do
        local is_match = smart_filter.match_property(process, term)
        if is_match == nil then
            is_match = smart_filter.match_comparison(process, term)
        end
        if is_match == nil then
            is_match = smart_filter.match_text(process, term)
        end
        if not is_match then
            return false
        end
    end
    return true
end

-- =============================================================================
-- 5.5 Process Sorting & Table Columns
-- =============================================================================
-- Numeric process field read by each sort mode.
local NUMERIC_SORT_FIELDS = {
    cpu = "cpu_pct",
    mem = "res_kb",
    pid = "pid",
    threads = "threads",
    io = "io_total_rate",
    disk = "io_total_rate",
    ior = "io_read_rate",
    iow = "io_write_rate",
    time = "cpu_time_sec",
    elapsed = "elapsed_sec",
    vsize = "vsize_kb",
    virt = "vsize_kb",
    nice = "nice",
}

-- Text process field read by each sort mode; compared without regard to case.
local TEXT_SORT_FIELDS = {
    name = "comm",
    user = "username",
}

local function sort_key(process, sort_mode)
    local text_field = TEXT_SORT_FIELDS[sort_mode]
    if text_field then
        return (process[text_field] or ""):lower()
    end
    local numeric_field = NUMERIC_SORT_FIELDS[sort_mode] or "cpu_pct"
    return process[numeric_field] or 0
end

--- Returns a table.sort comparator for the given sort mode.
-- Largest first unless sort_reverse is set; equal keys fall back to
-- ascending PID so the order is stable between refreshes.
local function make_process_comparator(sort_mode, sort_reverse)
    return function(a, b)
        local key_a = sort_key(a, sort_mode)
        local key_b = sort_key(b, sort_mode)
        if key_a == key_b then
            return a.pid < b.pid
        end
        if sort_reverse then
            return key_a < key_b
        end
        return key_a > key_b
    end
end

-- Screen column of the first process-table cell: the pane border is column
-- 1 and each row starts with a two-character selection marker.
local PROCESS_TABLE_FIRST_COLUMN = 4

-- Process table columns in display order, separated by one space. Columns
-- with a group are only drawn when the pane is wide enough for that group.
-- A column without a sort_mode (STAT) is not sortable.
local PROCESS_COLUMNS = {
    { width = 7, sort_mode = "pid" },
    { width = 8, sort_mode = "user" },
    { width = 7, sort_mode = "cpu" },
    { width = 7, sort_mode = "mem" },
    { width = 9, sort_mode = "mem" },
    { width = 9, sort_mode = "vsize", group = "extended" },
    { width = 4, sort_mode = "threads" },
    { width = 5, sort_mode = "nice", group = "extended" },
    { width = 5 },
    { width = 9, sort_mode = "time" },
    { width = 9, sort_mode = "ior", group = "io" },
    { width = 9, sort_mode = "iow", group = "io" },
}

--- Returns the sort mode of the table header at screen column x, or nil.
-- shown_groups says which optional column groups are drawn, for example
-- { extended = true, io = false }. Past the last column is the command.
local function process_sort_mode_at_x(x, shown_groups)
    local column_start = PROCESS_TABLE_FIRST_COLUMN
    for _, column in ipairs(PROCESS_COLUMNS) do
        if not column.group or shown_groups[column.group] then
            local column_end = column_start + column.width - 1
            if x >= column_start and x <= column_end then
                return column.sort_mode
            end
            column_start = column_end + 2
        end
    end
    if x >= column_start then
        return "name"
    end
    return nil
end

--- Formats one table header cell, padded to `width` screen columns.
-- The active sort column gets a direction arrow and the focus colour.
-- Padding uses the visible width: the arrow is three bytes but one column,
-- and byte-based "%-7s" padding pulled every later header two columns left.
local function format_sort_header(
    name, mode_key, width, sort_mode, sort_reverse
)
    if sort_mode ~= mode_key then
        return name .. string.rep(" ", math.max(0, width - visual_len(name)))
    end
    local text = name .. (sort_reverse and "▲" or "▼")
    local padding = string.rep(" ", math.max(0, width - visual_len(text)))
    return C.border_focus .. text .. padding .. C.table_hdr
end

-- =============================================================================
-- 6. Process Tree Construction Engine
-- =============================================================================

local process_tree = {}

--- Returns whether the parent of `process` is in `by_pid`.
-- One that started after `process` is not its parent: it got the PID after
-- the real parent had exited.
function process_tree.has_listed_parent(process, by_pid)
    local parent = by_pid[process.ppid]
    if not parent or parent == process then
        return false
    end
    if parent.pid == WINDOWS_SYSTEM_PID
        or not parent.start_time or not process.start_time then
        return true
    end
    return parent.start_time <= process.start_time
end

--- Marks `process` and everything below it in `reached`, by PID.
function process_tree.mark_subtree(process, children, reached)
    if reached[process.pid] then
        return
    end
    reached[process.pid] = true
    for _, child in ipairs(children[process.pid]) do
        process_tree.mark_subtree(child, children, reached)
    end
end

--- Walks up from `process`, whose ancestors form a loop, and returns the first
--- one that repeats. That one is part of the loop, not just below it.
function process_tree.find_loop_member(process, by_pid)
    local seen = {}
    while not seen[process.pid] do
        seen[process.pid] = true
        process = by_pid[process.ppid]
    end
    return process
end

function process_tree.detach_from_parent(process, by_pid, children)
    local siblings = children[process.ppid]
    for index, sibling in ipairs(siblings) do
        if sibling == process then
            table.remove(siblings, index)
            break
        end
    end
    by_pid[process.ppid].has_children = #siblings > 0
end

--- Turns one process of each parent loop into a root, so that the tree shows
--- them all.
-- Windows keeps the parent PID of a process after the parent has exited. A
-- descendant can later get that PID, which closes a loop.
function process_tree.break_parent_loops(procs, by_pid, children, roots)
    local reached = {}
    for _, root in ipairs(roots) do
        process_tree.mark_subtree(root, children, reached)
    end
    for _, process in ipairs(procs) do
        if not reached[process.pid] then
            local member = process_tree.find_loop_member(process, by_pid)
            process_tree.detach_from_parent(member, by_pid, children)
            table.insert(roots, member)
            process_tree.mark_subtree(member, children, reached)
        end
    end
end

--- Resets what the tree view knows about `processes` and connects them. Returns
--- the top ones and a table of the children by PID.
function process_tree.connect(processes)
    local by_pid, children, roots = {}, {}, {}
    for _, process in ipairs(processes) do
        by_pid[process.pid] = process
        children[process.pid] = {}
        process.tree_prefix = ""
        process.tree_depth = 0
        process.has_children = false
        process.is_collapsed = false
    end
    for _, process in ipairs(processes) do
        if process_tree.has_listed_parent(process, by_pid) then
            table.insert(children[process.ppid], process)
            by_pid[process.ppid].has_children = true
        else
            table.insert(roots, process)
        end
    end
    process_tree.break_parent_loops(processes, by_pid, children, roots)
    return roots, children
end

--- Sets the totals of `process` and of all processes below it.
function process_tree.add_up(process, children)
    process.child_count = 0
    process.total_sub_cpu = process.cpu_pct or 0
    process.total_sub_res = process.res_kb or 0
    for _, child in ipairs(children[process.pid]) do
        process_tree.add_up(child, children)
        process.child_count = process.child_count + 1 + child.child_count
        process.total_sub_cpu = process.total_sub_cpu + child.total_sub_cpu
        process.total_sub_res = process.total_sub_res + child.total_sub_res
    end
end

--- Returns the processes in the order of the tree, without those below a
--- collapsed one, and sets how each is shown. Sorts by `sort_mode` within the
--- same parent.
function process_tree.build(
    procs, sort_mode, sort_reverse, collapsed_pids
)
    local roots, children = process_tree.connect(procs)
    local comparator = make_process_comparator(sort_mode, sort_reverse)
    local ordered = {}

    local function append_sorted(siblings, depth, indent)
        table.sort(siblings, comparator)
        for index, process in ipairs(siblings) do
            local is_last = index == #siblings
            local branch = is_last and "└─ " or "├─ "
            process.tree_depth = depth
            process.tree_prefix = depth > 0 and indent .. branch or ""
            process.is_collapsed = collapsed_pids ~= nil
                and collapsed_pids[process.pid] == true
            table.insert(ordered, process)
            if not process.is_collapsed then
                local below = depth > 0 and (is_last and "   " or "│  ") or ""
                append_sorted(children[process.pid], depth + 1, indent .. below)
            end
        end
    end

    for _, root in ipairs(roots) do
        process_tree.add_up(root, children)
    end
    append_sorted(roots, 0, "")
    return ordered
end

-- =============================================================================
-- 6. TUI Layout & Drawing Engine
-- =============================================================================
local UTF8_CHARACTER = "^[%z\1-\127\194-\244][\128-\191]*"

--- Splits `text` into characters; invalid UTF-8 bytes become "?".
local function split_characters(text)
    local characters = {}
    local position = 1
    while position <= #text do
        local character = text:match(UTF8_CHARACTER, position)
        characters[#characters + 1] = character or "?"
        position = position + (character and #character or 1)
    end
    return characters
end

--- Returns the last index of the line that starts at `first`, breaking at a
--- space if there is one, and the first index of the next line.
local function find_line_break(characters, first, width)
    local last = first + width - 1
    if last >= #characters then
        return #characters, #characters + 1
    end
    for index = last + 1, first + 1, -1 do
        if characters[index] == " " then
            return index - 1, index + 1
        end
    end
    return last, last + 1
end

--- Wraps `text` to lines of at most `width` columns. Always returns a line.
local function wrap_text(text, width)
    local characters = split_characters(text)
    local lines = {}
    local first = 1
    while first <= #characters do
        local last, next_first = find_line_break(characters, first, width)
        lines[#lines + 1] = table.concat(characters, "", first, last)
        first = next_first
    end
    if #lines == 0 then
        lines[1] = ""
    end
    return lines
end

--- Formats the command cell of a tree row: branches, fold badge, program name
--- and arguments.
local function format_tree_command(process)
    local fold_badge = ""
    if process.has_children and process.is_collapsed then
        fold_badge = string.format(
            "\27[1;33m[+%d]\27[0m ", process.child_count or 0
        )
    elseif process.has_children then
        fold_badge = "\27[36m[-]\27[0m "
    end

    local command = process.comm or ""
    local cmdline = process.cmdline or ""
    if process.arguments then
        if process.arguments ~= "" then
            command = command .. " " .. process.arguments
        end
    elseif cmdline:find(" ", 1, true) then
        command = cmdline -- A title that the program set for itself
    end
    return C.tree_branch .. (process.tree_prefix or "") .. C.reset
        .. fold_badge .. command
end

local function draw_box_row(x, y, w, text)
    local clr = truncate(text, w - 2)
    local vlen = visual_len(clr)
    local pad = string.rep(" ", math.max(0, w - 2 - vlen))
    return string.format("\27[%d;%dH%s%s", y, x + 1, clr, pad)
end

local function draw_pane(out, x, y, w, h, title, is_focused, header_right)
    local bcol = is_focused and C.border_focus or C.border_col
    -- Two corners, and a space on both sides of the title
    title = title and truncate(title, math.max(0, w - 4))
    if title and header_right
        and visual_len(title) + visual_len(header_right) > w - 6
    then
        header_right = nil
    end
    local title_str = title
        and string.format(" %s%s%s ", C.title_col, title, bcol)
        or ""
    local r_str = header_right
        and string.format(" %s%s%s ", C.dim, header_right, bcol)
        or ""

    local t_len = title and (visual_len(title) + 2) or 0
    local r_len = header_right and (visual_len(header_right) + 2) or 0
    local top_fill = string.rep("─", math.max(0, w - 2 - t_len - r_len))

    table.insert(
        out,
        string.format(
            "\27[%d;%dH%s╭%s%s%s%s╮%s", y, x, bcol, title_str, top_fill, r_str,
            bcol, C.reset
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

local function draw_modal_box(out, x, y, w, h, title)
    title = truncate(title, math.max(0, w - 4))
    local bcol = C.border_focus
    local bg = C.modal_bg or "\27[48;2;26;27;38m"
    local title_str = string.format(" %s%s%s ", C.title_col, title, bcol)
    local t_len = visual_len(title) + 2
    local top_fill = string.rep("─", math.max(0, w - 2 - t_len))

    table.insert(
        out,
        string.format(
            "\27[%d;%dH%s%s╭%s%s╮%s", y, x, bg, bcol, title_str, top_fill,
            C.reset
        )
    )
    for i = 1, h - 2 do
        local pad = string.rep(" ", w - 2)
        table.insert(
            out,
            string.format(
                "\27[%d;%dH%s%s│%s│%s", y + i, x, bg, bcol, pad, C.reset
            )
        )
    end
    local bot_fill = string.rep("─", math.max(0, w - 2))
    table.insert(
        out,
        string.format(
            "\27[%d;%dH%s%s╰%s╯%s", y + h - 1, x, bg, bcol, bot_fill, C.reset
        )
    )
end

-- Columns kept clear on either side of a modal, and the smallest box that
-- still has a border and one content row.
local MODAL_SIDE_MARGIN = 4
local MODAL_MIN_W = 4
local MODAL_MIN_H = 3

local function modal_width(wanted_w, term_w)
    return math.max(MODAL_MIN_W, math.min(wanted_w, term_w - MODAL_SIDE_MARGIN))
end

--- Fits a centered box of the wanted size inside the terminal.
-- The box never starts above row 1 or left of column 1, and it leaves the
-- last terminal row free because the footer line is redrawn there.
-- Returns x, y, w, h.
local function place_modal(wanted_w, wanted_h, term_w, term_h)
    local w = modal_width(wanted_w, term_w)
    local h = math.max(MODAL_MIN_H, math.min(wanted_h, term_h - 1))
    local x = math.max(1, math.floor((term_w - w) / 2))
    local y = math.max(1, math.floor((term_h - h) / 2))
    return x, y, w, h
end

--- Chooses the rows of a modal that fit in inner_h content rows.
-- The footer says how to close the modal, so it is always kept: when space
-- runs out the blank separator goes first, then body rows from the bottom.
local function fit_modal_rows(body, footer, inner_h)
    local rows = {}
    if inner_h < 1 then
        return rows
    end
    local body_shown = math.min(#body, inner_h - 1)
    for index = 1, body_shown do
        rows[index] = body[index]
    end
    if inner_h >= #body + 2 then
        rows[#rows + 1] = ""
    end
    rows[#rows + 1] = footer
    return rows
end

--- Draws a modal described as { title, width, body = { rows }, footer }.
local function draw_modal(out, modal, term_w, term_h)
    local wanted_h = #modal.body + 4
    local x, y, w, h = place_modal(modal.width, wanted_h, term_w, term_h)
    draw_modal_box(out, x, y, w, h, modal.title)
    local rows = fit_modal_rows(modal.body, modal.footer, h - 2)
    for index, row in ipairs(rows) do
        table.insert(out, draw_box_row(x, y + index, w, row))
    end
end

--- Renders a modal on its own, for headless tests.
local function render_modal_frame(modal, term_w, term_h)
    local out = {}
    draw_modal(out, modal, term_w, term_h)
    return table.concat(out)
end

-- =============================================================================
-- 7. Signals & Modal Subsystems
-- =============================================================================
local SIGNALS = {
    {
        sig = 15,
        name = "SIGTERM",
        desc = "Graceful termination request (Recommended)"
    },
    {
        sig = 9,
        name = "SIGKILL",
        desc = "Immediate forced kill (Uncatchable)"
    },
    { sig = 1,  name = "SIGHUP",  desc = "Hangup / reload configuration" },
    {
        sig = 2,
        name = "SIGINT",
        desc = "Terminal interrupt (Equivalent to Ctrl+C)"
    },
    { sig = 19, name = "SIGSTOP", desc = "Pause / freeze process execution" },
    { sig = 18, name = "SIGCONT", desc = "Resume paused process execution" },
}

local INSPECTOR_MODAL_W = 74
-- Long command lines widen the inspector up to this many columns.
local INSPECTOR_MAX_W = 120
local INSPECTOR_COMMAND_LABEL = " Command:   "
-- Rows of the inspector besides the command: both borders, the eight detail
-- rows, a blank row, the footer, and the terminal row a modal leaves free.
local INSPECTOR_OTHER_ROWS = 13
local SIGNAL_MODAL_W = 68
local RENICE_MODAL_W = 64
local HELP_MODAL_W = 74

-- Columns of the renice modal not available to the slider: both borders,
-- the "  Nice: nnn  [" label, the closing bracket, and one spare column.
local RENICE_SLIDER_MARGIN = 18
-- Visible width of the State value in the inspector, before "Threads:".
local INSPECTOR_STATE_W = 24
local NICE_MIN = -20
local NICE_MAX = 19

local function bold_label(label)
    return C.bold .. label .. C.reset
end

--- Pads text to `width` screen columns. "%-24s" cannot do this for
-- coloured text because it counts the escape sequences as characters.
local function pad_visible(text, width)
    return text .. string.rep(" ", math.max(0, width - visual_len(text)))
end

--- Returns the index of the process with `pid` in `procs`, or nil.
local function find_process_index(procs, pid)
    for index, process in ipairs(procs) do
        if process.pid == pid then
            return index
        end
    end
    return nil
end

--- Returns the current record of `process` from the unfiltered list `procs`.
-- When it is gone, or its PID now belongs to a process with another start
-- time, returns the old record with has_exited set.
local function follow_process(process, procs)
    local index = find_process_index(procs, process.pid)
    local current = index and procs[index]
    if current and current.start_time == process.start_time then
        return current
    end
    process.has_exited = true
    return process
end

--- Builds the command rows of an inspector `modal_w` columns wide.
-- Uses at most `max_rows` rows; the last one then counts the hidden lines.
local function build_command_rows(command, modal_w, max_rows)
    local label_w = #INSPECTOR_COMMAND_LABEL
    local label = bold_label(INSPECTOR_COMMAND_LABEL)
    if max_rows <= 1 then
        return { label .. command }
    end

    -- One column stays free on the right, besides both borders.
    local lines = wrap_text(command, math.max(1, modal_w - 3 - label_w))
    local shown = #lines
    if shown > max_rows then
        shown = max_rows - 1
    end
    local rows = { label .. lines[1] }
    for index = 2, shown do
        rows[index] = string.rep(" ", label_w) .. lines[index]
    end
    if shown < #lines then
        rows[shown + 1] = string.format("%s%s... (+%d more lines)%s",
            string.rep(" ", label_w), C.dim, #lines - shown, C.reset)
    end
    return rows
end

local function build_inspector_details(process)
    local _, badge_symbol, badge_char, badge_name, badge_color =
        get_state_badge(process.state, false, C)
    local state_text = string.format("%s%s %s (%s)%s",
        badge_color, badge_symbol, badge_char, badge_name, C.reset)
    local read_total = math.floor((process.io_read_bytes or 0) / 1024)
    local write_total = math.floor((process.io_write_bytes or 0) / 1024)
    return {
        string.format(" %s    %s", bold_label("Binary:"), process.comm),
        string.format(" %s      %-8s (UID: %d)",
            bold_label("User:"), process.username, process.uid or 0),
        string.format(" %s     %s %s  %d",
            bold_label("State:"), pad_visible(state_text, INSPECTOR_STATE_W),
            bold_label("Threads:"), process.threads or 1),
        string.format(" %s      %-7d   %s     %d",
            bold_label("PPID:"), process.ppid or 0,
            bold_label("Nice:"), process.nice or 0),
        string.format(" %s %-10s %s   %s",
            bold_label("TIME+ (CPU):"),
            format_time_plus(process.cpu_time_sec or 0),
            bold_label("Elapsed:"), format_elapsed(process.elapsed_sec or 0)),
        string.format(" %s     %-9s %s %.1f%%",
            bold_label("CPU%:"), string.format("%.1f%%", process.cpu_pct or 0),
            bold_label("Memory%:"), process.mem_pct or 0),
        string.format(" %s    RES: %s │ VIRT: %s",
            bold_label("Memory:"),
            format_bytes(process.res_kb), format_bytes(process.vsize_kb or 0)),
        string.format(" %s  Read: %s (Tot: %s) │ Write: %s (Tot: %s)",
            bold_label("Disk I/O:"),
            format_rate(process.io_read_rate or 0), format_bytes(read_total),
            format_rate(process.io_write_rate or 0), format_bytes(write_total)),
    }
end

--- Builds the process inspector modal for one process record.
-- `command` is the full command line; without it the shorter one from the
-- process list is shown. The box grows with it as far as the terminal allows.
local function build_inspector_modal(process, command, term_w, term_h)
    command = command or process.cmdline or process.comm or ""
    term_w = term_w or 80
    term_h = term_h or 24
    local wanted_w = visual_len(command) + #INSPECTOR_COMMAND_LABEL + 3
    local width = math.max(
        INSPECTOR_MODAL_W, math.min(INSPECTOR_MAX_W, wanted_w)
    )
    local body = build_command_rows(
        command, modal_width(width, term_w), term_h - INSPECTOR_OTHER_ROWS
    )
    for _, row in ipairs(build_inspector_details(process)) do
        body[#body + 1] = row
    end
    return {
        title = string.format("Process Inspector: PID %d%s", process.pid,
            process.has_exited and " (exited)" or ""),
        width = width,
        body = body,
        footer = string.format(
            "  %s[K] Kill   [R] Renice   [o/:] Diag   "
                .. "[Enter / Esc] Close Inspector%s",
            C.title_col, C.reset),
    }
end

local function signal_modal_row(signal, is_selected)
    local windows_only_kill = is_windows
        and signal.sig ~= 9
        and signal.sig ~= 15
    local note = windows_only_kill and " (POSIX only)" or ""
    local line = string.format("   [%2d] %-8s - %s%s",
        signal.sig, signal.name, signal.desc, note)
    if is_selected then
        return C.sel_bg .. "▶" .. line:sub(2) .. C.reset
    end
    return line
end

--- Builds the signal picker modal for the pinned target process.
local function build_signal_modal(pid, comm, selected_index)
    local prompt = " Select a POSIX signal to send:"
    if is_windows then
        prompt = " Select a signal to dispatch (Win32):"
    end
    local body = { prompt, "" }
    for index, signal in ipairs(SIGNALS) do
        body[#body + 1] = signal_modal_row(signal, index == selected_index)
    end
    return {
        title = string.format("Dispatch Signal to PID %d (%s)", pid, comm),
        width = SIGNAL_MODAL_W,
        body = body,
        footer = string.format(
            "  %s[↑/↓] Select   [Enter] Send   [Esc] Cancel%s",
            C.dim, C.reset),
    }
end

local function renice_level_label(nice_value)
    if nice_value < -5 then
        return "High Priority (Aggressive)"
    elseif nice_value < 0 then
        return "Above Normal Priority"
    elseif nice_value == 0 then
        return "Normal Priority (Default)"
    elseif nice_value < 10 then
        return "Below Normal Priority"
    end
    return "Idle / Background Priority"
end

local function renice_color(nice_value)
    if nice_value < 0 then
        return C.cpu_high
    elseif nice_value == 0 then
        return C.reset
    end
    return C.cpu_low
end

local function renice_slider(nice_value, slider_w)
    local last_cell = math.max(0, slider_w - 1)
    local ratio = (nice_value - NICE_MIN) / (NICE_MAX - NICE_MIN)
    local position = math.max(
        0, math.min(last_cell, math.floor(ratio * last_cell))
    )
    return string.rep("─", position) .. "█"
        .. string.rep("─", last_cell - position)
end

--- Builds the renice modal.
-- target is { pid, comm, current_nice, new_nice }; term_w sizes the slider.
local function build_renice_modal(target, term_w)
    local slider_w = modal_width(RENICE_MODAL_W, term_w) - RENICE_SLIDER_MARGIN
    local body = {
        string.format(" Current Priority: %sNice %d%s",
            C.bold, target.current_nice, C.reset),
        " Adjust priority (-20 = Highest/Realtime, 19 = Lowest/Idle):",
        "",
        string.format("  Nice: %s%3d%s  [%s%s%s]",
            renice_color(target.new_nice), target.new_nice, C.reset,
            C.title_col, renice_slider(target.new_nice, slider_w), C.reset),
        string.format("  Level: %s%s%s",
            C.bold, renice_level_label(target.new_nice), C.reset),
    }
    return {
        title = string.format(
            "Renice Process: PID %d (%s)", target.pid, target.comm
        ),
        width = RENICE_MODAL_W,
        body = body,
        footer = string.format(
            "  %s[←/→, +/-] Adjust   [Enter] Apply   [Esc] Cancel%s",
            C.dim, C.reset),
    }
end

local function help_heading(text)
    return string.format(" %s%s%s", C.title_col, text, C.reset)
end

--- Builds the help and keybindings modal.
local function build_help_modal()
    local body = {
        help_heading("Pane & Layout Controls:"),
        "   Tab, Shift+Tab Cycle active pane focus ([1]-[4])",
        "   1, 2, 3, 4     Jump directly to CPU, Mem, Net, Procs",
        "   z, f           Toggle zoom / maximize focused pane",
        help_heading("Navigation & Selection:"),
        "   ↑/↓, k/j       Select process / scroll rows",
        "   PgUp/PgDn      Jump 15 rows   Home/End Jump to ends",
        help_heading("Process Controls:"),
        "   /              Filter: text, u:<user>, s:<state>, cpu>X, m>XM",
        "   [, ]           Cycle category tabs ([All], [User], [System], ...)",
        "   t, F5          Toggle Process Tree view   Space Fold/Pause",
        "   Enter, i       Inspect process details modal",
        "   K, R           Open signal dispatcher, Renice modal",
        "   o, :, !        Open process diagnostic runner (lsof, strace, etc.)",
        help_heading("Display & Sorting:"),
        "   c, m, p, n     Sort by CPU, Memory, PID, or Name",
        "   u, s, d, e, r  Sort by User, Threads, I/O, TIME+, Reverse",
        "   C, T           CPU view mode, Cycle color themes",
    }
    return {
        title = "Help & Keybindings",
        width = HELP_MODAL_W,
        body = body,
        footer = string.format("  %s[Esc / Enter / ?] Close Help Dialog%s",
            C.dim, C.reset),
    }
end

-- =============================================================================
-- 7.2 Process Diagnostic Command Runner Engine (Proposal 3)
-- =============================================================================
local LINUX_DIAGNOSTIC_PRESETS = {
    {
        key = "1",
        name = "Open Files & Sockets",
        cmd = "lsof -p %p 2>/dev/null || ls -la /proc/%p/fd",
        desc = "Inspect open file descriptors, pipes, and network sockets"
    },
    {
        key = "2",
        name = "Live Syscall Trace",
        cmd = "strace -f -p %p",
        desc = "Attach strace to follow all threads and syscalls"
    },
    {
        key = "3",
        name = "Thread Stack Trace",
        cmd =
            "pstack %p 2>/dev/null || gdb -batch -ex \"thread apply all bt\" -p %p",
        desc = "Dump multi-threaded C/native stack backtraces"
    },
    {
        key = "4",
        name = "Memory Map (pmap)",
        cmd = "pmap -x %p",
        desc = "Detailed virtual memory mappings and RSS allocation"
    },
    {
        key = "5",
        name = "Systemd Service Journal",
        cmd = "journalctl _PID=%p -n 50 --no-pager",
        desc = "Inspect recent systemd service logs associated with PID"
    },
}

local WINDOWS_DIAGNOSTIC_PRESETS = {
    {
        key = "1",
        name = "Loaded DLLs & Modules",
        cmd = "tasklist /m /fi \"PID eq %p\"",
        desc = "List all DLL dynamic libraries mapped in process memory"
    },
    {
        key = "2",
        name = "Active Network Sockets",
        cmd = "netstat -ano | findstr \"%p\"",
        desc = "Inspect listening and established TCP/UDP network connections"
    },
    {
        key = "3",
        name = "Thread Breakdown & State",
        cmd =
            "powershell -Command \"(Get-Process -Id %p).Threads | Format-Table Id,ThreadState,WaitReason,Priority -AutoSize\"",
        desc = "Inspect thread count, thread states, and scheduling priorities"
    },
    {
        key = "4",
        name = "Full CLI Command & Paths",
        cmd =
            "powershell -Command \"Get-CimInstance Win32_Process -Filter \\\"ProcessId=%p\\\" | Format-List ProcessName,CommandLine,ExecutablePath,ParentProcessId,WorkingSetSize\"",
        desc =
            "Query complete command-line invocation, parent PID, and paths via WMI/CIM"
    },
    {
        key = "5",
        name = "Windows Service Hosting",
        cmd = "tasklist /svc /fi \"PID eq %p\"",
        desc = "Identify which Windows service is hosted inside process"
    },
}

local function get_diagnostic_presets()
    return is_windows and WINDOWS_DIAGNOSTIC_PRESETS or LINUX_DIAGNOSTIC_PRESETS
end

--- Quotes a process-controlled value (name, user) so the shell treats it as one
--- literal word.
-- Plain identifiers stay unquoted to keep previews readable.
local function quote_shell_arg(value)
    if value:match("^[%w_.@%-]*$") then
        return value
    end
    if is_windows then
        return '"' .. value:gsub('[%%"]', "") .. '"'
    end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function expand_diagnostic_cmd(template, proc)
    if not template or not proc then return template or "" end
    local pid_str = tostring(tonumber(proc.pid) or "")
    local comm_str = quote_shell_arg(tostring(proc.comm or ""))
    local user_str = quote_shell_arg(tostring(proc.username or ""))

    local res = template:gsub("%%%%", "\1")
    res = res:gsub("%%p", function() return pid_str end)
    res = res:gsub("%%c", function() return comm_str end)
    res = res:gsub("%%u", function() return user_str end)
    res = res:gsub("\1", "%%")
    return res
end

local DIAGNOSTIC_MODAL_W = 84
local DIAGNOSTIC_MODAL_H = 14
local DIAGNOSTIC_COMPACT_H = 12
-- Below this terminal height the blank spacer rows are dropped.
local DIAGNOSTIC_COMPACT_BELOW_ROWS = 17
-- Columns of the Command/Preview rows taken by their labels and borders.
local DIAGNOSTIC_LABEL_MARGIN = 14

--- Returns x, y, w, h, compact for the diagnostic modal.
-- Drawing and mouse hit-testing both use this, so they cannot disagree.
local function diagnostic_modal_geometry(term_w, term_h)
    local compact = (term_h < DIAGNOSTIC_COMPACT_BELOW_ROWS)
    local wanted_h = compact and DIAGNOSTIC_COMPACT_H or DIAGNOSTIC_MODAL_H
    local x, y, w, h = place_modal(DIAGNOSTIC_MODAL_W, wanted_h, term_w, term_h)
    return x, y, w, h, compact
end

local function diagnostic_preset_row(preset, is_selected, modal_w, theme)
    local marker = is_selected and " ▶ " or "   "
    local line = string.format("%s[%s] %-24s (%s)",
        marker, preset.key, preset.name, preset.cmd)
    local clipped = truncate(line, modal_w - 4)
    if is_selected then
        return theme.sel_bg .. clipped .. theme.reset
    end
    return clipped
end

--- Builds the content rows of the diagnostic modal, top to bottom.
-- view is { template, preview, selected_index, modal_w, compact, theme }.
local function diagnostic_modal_rows(view)
    local tc = view.theme
    local field_w = view.modal_w - DIAGNOSTIC_LABEL_MARGIN
    local command = truncate(view.template, field_w)
    local command_padding = string.rep(
        " ", math.max(0, field_w - visual_len(command))
    )
    local rows = {
        string.format(" %sCommand:%s [%s%s%s%s]",
            tc.bold, tc.reset, tc.title_col, command, tc.reset,
            command_padding),
        string.format(" %sPreview:%s %s$ %s%s",
            tc.dim, tc.reset, tc.cpu_low, truncate(view.preview, field_w),
            tc.reset),
    }
    if not view.compact then
        rows[#rows + 1] = ""
    end
    rows[#rows + 1] = string.format(" %sQuick Presets (%s):%s",
        tc.title_col, is_windows and "Windows" or "Linux", tc.reset)
    for index, preset in ipairs(get_diagnostic_presets()) do
        local is_selected = (index == view.selected_index)
        rows[#rows + 1] = diagnostic_preset_row(
            preset, is_selected, view.modal_w, tc
        )
    end
    if not view.compact then
        rows[#rows + 1] = ""
    end
    rows[#rows + 1] = string.format(
        " %sTokens: %%p (PID), %%c (Binary), %%u (User)%s", tc.dim, tc.reset)
    rows[#rows + 1] = string.format(
        "  %s[Enter] Execute   [1-5] Run Preset   [↑/↓] Select   [Esc] Cancel%s",
        tc.bold, tc.reset)
    return rows
end

local function draw_diagnostic_modal(
    out, pr, custom_cmd, sel_preset_idx, term_w, term_h, theme
)
    local presets = get_diagnostic_presets()
    local selected_index = math.max(1, math.min(#presets, sel_preset_idx or 1))
    local template = presets[selected_index].cmd
    if custom_cmd and #custom_cmd > 0 then
        template = custom_cmd
    end
    local x, y, w, h, compact = diagnostic_modal_geometry(term_w, term_h)
    local rows = diagnostic_modal_rows({
        template = template,
        preview = expand_diagnostic_cmd(template, pr),
        selected_index = selected_index,
        modal_w = w,
        compact = compact,
        theme = theme or C,
    })

    local title = string.format("Process Diagnostic Runner [PID %d: %s]",
        pr.pid or 0, pr.comm or "process")
    draw_modal_box(out, x, y, w, h, title)
    for index = 1, math.min(#rows, h - 2) do
        table.insert(out, draw_box_row(x, y + index, w, rows[index]))
    end
end

local function render_diagnostic_modal_frame(
    proc, custom_cmd, sel_preset_idx, term_w, term_h, theme
)
    proc = proc or { pid = 14820, comm = "luatop", username = "zliu" }
    term_w = term_w or 80
    term_h = term_h or 24
    local out = {}
    draw_diagnostic_modal(
        out, proc, custom_cmd, sel_preset_idx, term_w, term_h, theme or C
    )
    return table.concat(out)
end

local diagnostics = {
    RULE_W = 56, -- of the line below the output
}

function diagnostics.print_header(process, command)
    io.write("\27[2J\27[1;1H")
    io.write("\27[1;36m=== luatop Process Diagnostic Runner ===\27[0m\n")
    io.write(string.format(
        "\27[90mTarget:   PID %d (%s) | User: %s\27[0m\n",
        process.pid or 0, process.comm or "process",
        process.username or "unknown"
    ))
    io.write(string.format("\27[1;32mCommand:  %s\27[0m\n\n", command))
    io.flush()
end

--- Runs `command` in a shell, showing its output, and prints how it ended.
function diagnostics.run(command)
    if is_windows then
        command = 'cmd.exe /c "' .. command .. '"'
    end
    local ok, how, code = os.execute(command)
    local result = "\27[1;33m[Diagnostic completed."
    if ok ~= true and ok ~= 0 then
        result = string.format("\27[1;31m[Diagnostic failed (%s %s).",
            tostring(how or "exit"), tostring(code or ok))
    end
    io.write("\n\27[1;33m", string.rep("─", diagnostics.RULE_W), "\27[0m\n")
    io.write(result, " Press Enter to return to luatop]\27[0m\n")
    io.flush()
end

--- Waits for Enter, ignoring keys that were pressed before.
function diagnostics.wait_for_enter()
    if is_windows then
        pcall(function()
            local input_handle = kernel32.GetStdHandle(0xFFFFFFF6)
            kernel32.FlushConsoleInputBuffer(input_handle)
        end)
    else
        termkit.flush_input()
    end
    pcall(function()
        io.read("*line")
    end)
end

--- Runs a command for `proc` on an empty screen and waits for Enter.
local function execute_diagnostic_command(cmd_template, proc)
    if not cmd_template or not proc then
        return
    end
    local command = expand_diagnostic_cmd(cmd_template, proc)
    if command:match("^%s*$") then
        return
    end
    suspend_raw_mode()
    diagnostics.print_header(proc, command)
    diagnostics.run(command)
    diagnostics.wait_for_enter()
    resume_raw_mode()
end

-- =============================================================================
-- 7.5 Maximized Zoom View Engine (Proposal 1)
-- =============================================================================
-- =============================================================================
-- 8. Main Interactive Application Loop
-- =============================================================================
local MIN_INTERVAL_MS = 250
local MAX_INTERVAL_MS = 5000

--- Reads every telemetry source once and returns the results as a snapshot.
-- This is the expensive step (it scans all of /proc), so the main loop runs
-- it on the refresh timer only and redraws from the snapshot in between.
local function gather_snapshot(now_clock)
    local cores, overall_cpu, cpu_error = read_cpu_stats()
    local temp_c, freq_ghz = read_cpu_sensors()
    local mem, memory_error = read_memory_stats()
    local procs, process_error = read_process_table(
        mem.total_kb or 1, now_clock
    )
    local load_str, task_str = read_loadavg(overall_cpu, #procs)
    local storage, storage_error = read_storage_stats(now_clock)
    return {
        cores = cores,
        overall_cpu = overall_cpu,
        temp_c = temp_c,
        freq_ghz = freq_ghz,
        mem = mem,
        net = read_network_stats(now_clock),
        storage = storage,
        gpus = read_gpu_stats(),
        procs = procs,
        read_error = process_error or memory_error or cpu_error
            or storage_error,
        load_str = load_str,
        task_str = task_str,
        category_counts = count_process_categories(procs),
    }
end

--- Appends a sample to a sparkline history, dropping the oldest when full.
local function push_history(history, value, max_length)
    table.insert(history, value)
    if #history > max_length then
        table.remove(history, 1)
    end
end

local HELP_TEXT = [[
luatop.lua - High-Performance Linux & Windows System Monitor
Usage:
  luajit luatop.lua [options]

Options:
  -h, --help            Show this help dialog and exit
  -v, --version         Print version information and exit
  --test                Run headless self-test suite and exit
  --interval <ms>       Update interval in milliseconds (default: 1000)
  --theme <name>        Select color theme: tokyo_night, dracula, nord, monokai, cyberpunk
  --tree                Start in Process Tree mode by default

Keybindings:
  ↑/↓, k/j              Navigate selected process or modal list
  PgUp/PgDn, Home/End   Quick scroll process list
  /                     Instant in-place search / filter
  t, F5                 Toggle Process Tree mode vs Flat list
  Enter, i              Inspect selected process details
  k                     Open safe signal dispatcher modal
  R                     Open process renice modal
  :, !                  Open process diagnostic command runner
  c, m, p, n, u, s, d, e   Sort by CPU, Mem, PID, Name, User, Threads, Disk I/O, TIME+
  r                     Toggle sort order (Ascending / Descending)
  T                     Cycle color themes on the fly
  Space                 Pause / resume live monitoring (or fold/unfold tree)
  +, -                  Adjust update interval
  ?, h                  Display interactive help dialog
  q, Esc                Quit / Close modal
]]

local VERSION = "2.3.0"

local function parse_interval_option(value)
    local interval = tonumber(value)
    if interval
        and interval >= MIN_INTERVAL_MS
        and interval <= MAX_INTERVAL_MS then
        return interval
    end
    return nil, string.format(
        "--interval expects milliseconds between %d and %d (got %s)",
        MIN_INTERVAL_MS, MAX_INTERVAL_MS, tostring(value))
end

local function parse_theme_option(value)
    if value and THEMES[value] then
        return value
    end
    return nil, string.format(
        "--theme expects one of %s (got %s)",
        table.concat(theme_order, ", "), tostring(value))
end

-- Options that take a value: the field they set and how the value is checked.
local VALUE_OPTIONS = {
    ["--interval"] = { field = "interval", parse = parse_interval_option },
    ["--theme"] = { field = "theme", parse = parse_theme_option },
}

-- Options that take no value. --test is handled by the entry point before
-- main() runs, so it is accepted here and has no further effect.
local FLAG_OPTIONS = {
    ["--help"] = { field = "action", value = "help" },
    ["-h"] = { field = "action", value = "help" },
    ["--version"] = { field = "action", value = "version" },
    ["-v"] = { field = "action", value = "version" },
    ["--tree"] = { field = "tree", value = true },
    ["--test"] = { field = "test", value = true },
}

--- Parses command-line arguments into an options table.
-- Returns nil and a message for an unknown option or an invalid value.
-- Parsing stops at the first --help or --version, as before.
local function parse_cli_args(args)
    local options = { tree = false }
    local index = 1
    while index <= #args do
        local name = args[index]
        local flag = FLAG_OPTIONS[name]
        local value_option = VALUE_OPTIONS[name]
        if flag then
            options[flag.field] = flag.value
            if options.action then
                return options
            end
        elseif value_option then
            local value, err = value_option.parse(args[index + 1])
            if value == nil then
                return nil, err
            end
            options[value_option.field] = value
            index = index + 1
        else
            return nil, string.format("unknown option '%s'", tostring(name))
        end
        index = index + 1
    end
    return options
end

--- Number of refreshes that the trend lines show.
local MAX_HISTORY = 35

-- What luatop remembers while it runs, and how it changes with time. The
-- functions are fields because LuaJIT allows only 200 local variables at the
-- top level of a file, and luatop is close to that.
local session = {}

--- Returns a CPU model without vendor noise, and a shorter form of it.
function session.clean_cpu_names(raw_model)
    local clean = raw_model:gsub("^Intel%s+", "")
        :gsub("^AMD%s+", ""):gsub("%s*Processor", ""):gsub("%s*CPU", "")
        :gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    -- AMD adds the graphics chip: "w/ Radeon 780M Graphics"
    local short = clean:gsub("%s*@.*", ""):gsub("^Core%s+", "")
        :gsub("%s+w/.*", ""):gsub("%s+with%s.*", "")
    return clean, short
end

--- Returns whether the terminal can show a whole frame at once. All POSIX
--- terminals either can or ignore the request; older Windows consoles may not.
function session.supports_sync_updates()
    return not is_windows or os.getenv("WT_SESSION") ~= nil
        or os.getenv("TERM_PROGRAM") == "vscode"
        or os.getenv("TERM_PROGRAM") == "WezTerm"
        or os.getenv("WEZTERM_PANE") ~= nil
end

--- Sets where the panes are, for mouse clicks. These are estimates until the
--- first frame is drawn.
function session.estimate_layout(state)
    local width, height = get_terminal_size()
    local top_h = math.min(12, math.max(8, math.floor(height * 0.32)))
    state.last_w, state.last_h = width, height
    state.last_top_h = top_h
    state.last_visible_rows = math.max(1, height - top_h - 3 - 5)
    state.last_left_w = math.floor(width * 0.50)
    state.last_proc_y = top_h + 5
    state.last_has_pills = false
end

--- Returns the fields of the state that belong to dialogs.
function session.create_dialog_state()
    return {
        show_help = false,
        show_inspector = false,
        show_signal_modal = false,
        show_renice_modal = false,
        show_diagnostic_modal = false,
        is_process_dialog_open = false,
        -- The process the open dialog is about. The list is sorted again on
        -- every refresh, so its row number would soon mean another process.
        dialog_process = nil,
        dialog_command = nil,
        sel_signal_idx = 1,
        is_signal_requested = false,
        renice_val = 0,
        sel_diagnostic_preset = 1,
        diagnostic_custom_cmd = "",
        diagnostic_is_editing = false,
    }
end

--- Returns everything that main() remembers between two keys. `options` are
--- the parsed command-line options.
function session.create_state(options)
    local state = session.create_dialog_state()
    state.os_name = read_os_info and read_os_info() or "System"
    state.cpu_model_clean, state.cpu_model_short =
        session.clean_cpu_names(read_cpu_model and read_cpu_model() or "CPU")
    state.sync_updates = session.supports_sync_updates()

    state.sort_mode = "cpu" -- a key of the process comparator
    state.sort_reverse = false
    state.in_tree_mode = options.tree
    state.collapsed_pids = {}
    state.filter_query = ""
    state.saved_filter_query = ""
    state.in_search_mode = false
    state.selected_category_idx = 1
    state.sel_proc = 1

    state.cpu_view_mode = "auto" -- "auto", "summary", "detail"
    -- 1: CPU, 2: Memory & Storage, 3: Network, 4: Processes
    state.focused_pane = 4
    state.zoomed_pane = nil -- nil: 4-pane grid; 1..4: zoomed pane
    state.status_flash_msg = ""
    state.status_flash_expiry = 0
    session.estimate_layout(state)

    state.is_paused = false
    state.refresh_interval_ms = options.interval or 1000
    state.next_refresh_time = 0 -- 0: refresh right now
    state.snapshot = nil
    state.procs = {}
    state.raw_total_procs = nil -- before filtering, set by a refresh
    state.category_counts = {
        all = 0, user = 0, system = 0, active = 0, zombies = 0,
    }
    state.cpu_history, state.mem_history, state.gpu_history = {}, {}, {}
    state.rx_history, state.tx_history = {}, {}
    return state
end

-- =============================================================================
-- Keyboard input
-- =============================================================================

-- The functions of this section. They are fields, not local variables, because
-- LuaJIT allows only 200 of those at the top level of a file.
local input = {}

local PAGE_ROWS = 15
-- Moves past the end of any list; the next refresh limits it to the last row.
local LAST_ROW = 999999
local INTERVAL_STEP_MS = 250
local PANE_NAMES = { "CPU", "Memory & Storage", "Network", "Processes" }
local SORT_LABELS = {
    cpu = "CPU", mem = "MEM", pid = "PID", name = "NAME", user = "USER",
    threads = "THREADS", io = "DISK I/O", time = "TIME+",
}
local NEXT_CPU_VIEW = { auto = "summary", summary = "detail", detail = "auto" }

--- Shows a message in the footer for `seconds`. The other arguments are those
--- of string.format.
function input.flash_status(state, seconds, ...)
    state.status_flash_msg = string.format(...)
    state.status_flash_expiry = monotonic_now() + seconds
end

--- Returns whether the process of the open dialog still runs; tells the user
--- if not.
function input.check_dialog_process(state)
    local process = state.dialog_process
    if not process.has_exited then
        return true
    end
    input.flash_status(state, 3.0, "PID %d (%s) has exited", process.pid,
        process.comm or "process")
    return false
end

--- Closes the diagnostic dialog and runs `command` on its process.
function input.run_diagnostic(state, command)
    state.show_diagnostic_modal = false
    if input.check_dialog_process(state) then
        execute_diagnostic_command(command, state.dialog_process)
        io.write("\27[H\27[2J")
        state.next_refresh_time = 0
    end
end

function input.select_diagnostic_preset(state, index)
    state.sel_diagnostic_preset = index
    state.diagnostic_custom_cmd = get_diagnostic_presets()[index].cmd
    state.diagnostic_is_editing = false
end

function input.open_signal_dialog(state)
    state.show_signal_modal = true
    state.sel_signal_idx = 1
end

function input.open_renice_dialog(state, process)
    state.show_renice_modal = true
    state.renice_val = process.nice or 0
end

function input.open_diagnostic_dialog(state)
    state.show_diagnostic_modal = true
    input.select_diagnostic_preset(state, 1)
end

function input.move_selection(state, rows)
    state.sel_proc = math.max(1, state.sel_proc + rows)
end

function input.is_printable(key)
    return #key == 1 and key:byte() >= 32 and key:byte() <= 126
end

--------------------------------------------------------------------------------
-- Dialogs
--------------------------------------------------------------------------------

local HELP_CLOSE_KEYS = {
    ESC = true, ENTER = true, q = true, h = true, ["?"] = true,
}

function input.handle_help_key(state, key)
    if HELP_CLOSE_KEYS[key] then
        state.show_help = false
    end
end

--- What the keys of the inspector do. Each of them closes it.
local INSPECTOR_KEYS = {
    ESC = function() end,
    K = input.open_signal_dialog,
    R = function(state)
        input.open_renice_dialog(state, state.dialog_process)
    end,
    o = input.open_diagnostic_dialog,
}
INSPECTOR_KEYS.ENTER = INSPECTOR_KEYS.ESC
INSPECTOR_KEYS.q = INSPECTOR_KEYS.ESC
INSPECTOR_KEYS.i = INSPECTOR_KEYS.ESC
INSPECTOR_KEYS.k = INSPECTOR_KEYS.K
INSPECTOR_KEYS.r = INSPECTOR_KEYS.R
INSPECTOR_KEYS.O = INSPECTOR_KEYS.o
INSPECTOR_KEYS[":"] = INSPECTOR_KEYS.o
INSPECTOR_KEYS["!"] = INSPECTOR_KEYS.o

function input.handle_inspector_key(state, key)
    local action = INSPECTOR_KEYS[key]
    if action then
        state.show_inspector = false
        action(state)
    end
end

function input.handle_signal_key(state, key)
    if key == "ESC" or key == "q" then
        state.show_signal_modal = false
    elseif key == "UP" or key == "k" then
        state.sel_signal_idx = math.max(1, state.sel_signal_idx - 1)
    elseif key == "DOWN" or key == "j" then
        state.sel_signal_idx = math.min(#SIGNALS, state.sel_signal_idx + 1)
    elseif key == "ENTER" then
        state.show_signal_modal = false
        local signal = SIGNALS[state.sel_signal_idx]
        input.flash_status(
            state, 3.0, "Dispatching %s (%d)...", signal.name, signal.sig
        )
        -- Sent while drawing the next frame, once it is known whether the
        -- process still runs.
        state.is_signal_requested = true
    end
end

function input.apply_renice(state)
    state.show_renice_modal = false
    if not input.check_dialog_process(state) then
        return
    end
    local process = state.dialog_process
    if renice_process(process.pid, state.renice_val) then
        input.flash_status(state, 3.0, "Reniced PID %d (%s) to %d", process.pid,
            process.comm or "process", state.renice_val)
        state.next_refresh_time = 0
    else
        input.flash_status(state, 3.0,
            "Failed to renice PID %d (Permission denied? Root required)",
            process.pid)
    end
end

local RENICE_STEPS = {
    LEFT = -1, DOWN = -1, h = -1, j = -1, ["-"] = -1,
    RIGHT = 1, UP = 1, l = 1, k = 1, ["+"] = 1, ["="] = 1,
}

function input.handle_renice_key(state, key)
    if key == "ESC" or key == "q" then
        state.show_renice_modal = false
    elseif key == "ENTER" then
        input.apply_renice(state)
    elseif RENICE_STEPS[key] then
        local nice = state.renice_val + RENICE_STEPS[key]
        state.renice_val = math.max(-20, math.min(19, nice))
    end
end

--- Returns the edited command, or the selected preset if it is empty.
function input.get_diagnostic_command(state)
    if #state.diagnostic_custom_cmd > 0 then
        return state.diagnostic_custom_cmd
    end
    return get_diagnostic_presets()[state.sel_diagnostic_preset].cmd
end

--- Handles the keys that edit the command. All printable keys do, once
--- editing has begun.
function input.edit_diagnostic_command(state, key)
    local command = state.diagnostic_custom_cmd
    if key == "BACKSPACE" then
        command = command:sub(1, -2)
    elseif key == "SPACE" then
        command = command .. " "
    elseif input.is_printable(key) then
        command = command .. key
    else
        return
    end
    state.diagnostic_is_editing = true
    state.diagnostic_custom_cmd = command
end

--- What single letters and digits do until editing has begun.
local DIAGNOSTIC_SHORTCUTS = { q = "ESC", k = "UP", j = "DOWN" }

function input.handle_diagnostic_key(state, key)
    local presets = get_diagnostic_presets()
    local index = state.sel_diagnostic_preset
    if not state.diagnostic_is_editing then
        key = DIAGNOSTIC_SHORTCUTS[key] or key
        local number = key:match("^[1-5]$")
        if number then
            if presets[tonumber(number)] then
                input.select_diagnostic_preset(state, tonumber(number))
                input.run_diagnostic(state, state.diagnostic_custom_cmd)
            end
            return
        end
    end
    if key == "ESC" then
        state.show_diagnostic_modal = false
        state.diagnostic_custom_cmd = ""
        state.diagnostic_is_editing = false
    elseif key == "ENTER" then
        input.run_diagnostic(state, input.get_diagnostic_command(state))
    elseif key == "UP" then
        input.select_diagnostic_preset(
            state, index == 1 and #presets or index - 1
        )
    elseif key == "DOWN" then
        input.select_diagnostic_preset(state, index % #presets + 1)
    else
        input.edit_diagnostic_command(state, key)
    end
end

--------------------------------------------------------------------------------
-- Search
--------------------------------------------------------------------------------

--- Rows that a key moves the selection by while typing a search.
local SEARCH_MOVES = {
    UP = -1, DOWN = 1, PAGE_UP = -PAGE_ROWS, PAGE_DOWN = PAGE_ROWS,
}

function input.set_filter(state, query)
    state.filter_query = query
    state.sel_proc = 1
end

function input.handle_search_key(state, key)
    local query = state.filter_query
    if key == "ENTER" then
        state.in_search_mode = false
    elseif key == "ESC" then
        state.in_search_mode = false
        input.set_filter(state, state.saved_filter_query)
    elseif key == "\21" then -- Ctrl+U: clear the query
        input.set_filter(state, "")
    elseif key == "\23" then -- Ctrl+W: delete the last word
        input.set_filter(state, (query:gsub("%s*%S*$", "")))
    elseif key == "BACKSPACE" then
        input.set_filter(state, query:sub(1, -2))
    elseif key == "SPACE" then
        input.set_filter(state, query .. " ")
    elseif input.is_printable(key) then
        input.set_filter(state, query .. key)
    elseif SEARCH_MOVES[key] then
        input.move_selection(state, SEARCH_MOVES[key])
    end
end

--------------------------------------------------------------------------------
-- Normal mode
--------------------------------------------------------------------------------

--- Clears the filter, or asks main() to quit if there is none.
function input.clear_filter_or_quit(state)
    if state.filter_query == "" then
        return "quit"
    end
    state.filter_query = ""
    return nil
end

function input.restore_grid_or_clear_filter(state)
    if state.zoomed_pane then
        state.zoomed_pane = nil
        input.flash_status(state, 1.5, "Restored 4-Pane Grid")
    else
        state.filter_query = ""
    end
end

function input.focus_pane(state, pane)
    state.focused_pane = pane
    if state.zoomed_pane then
        state.zoomed_pane = pane
    end
    input.flash_status(state, 1.5, "Focused [%d] %s", pane, PANE_NAMES[pane])
end

function input.toggle_zoom(state)
    if state.zoomed_pane then
        state.zoomed_pane = nil
        input.flash_status(state, 2.0, "Restored 4-Pane Grid")
        return
    end
    state.zoomed_pane = state.focused_pane
    input.flash_status(
        state, 2.0, "Maximized [%d] %s (Press [z] or [Esc] to Restore)",
        state.zoomed_pane, PANE_NAMES[state.zoomed_pane])
end

function input.select_category(state, index)
    state.selected_category_idx = index
    state.sel_proc = 1
    local category = PROCESS_CATEGORIES[index]
    input.flash_status(
        state, 1.5, "Category: [%s] (%d processes)", category.label,
        state.category_counts[category.id] or 0)
end

function input.toggle_fold(state, process)
    local is_folded = state.collapsed_pids[process.pid]
    if is_folded then
        state.collapsed_pids[process.pid] = nil
        input.flash_status(state, 2.0, "Expanded %s (PID %d)", process.comm,
            process.pid)
    else
        state.collapsed_pids[process.pid] = true
        input.flash_status(
            state, 2.0, "Folded %s (%d sub-processes)", process.comm,
            process.child_count or 0)
    end
end

function input.toggle_fold_or_pause(state)
    local process = state.procs[state.sel_proc]
    if state.in_tree_mode and process and process.has_children then
        input.toggle_fold(state, process)
    else
        state.is_paused = not state.is_paused
    end
end

function input.show_sort_mode(state)
    input.flash_status(
        state, 2.0, "Sort: %s (%s)", SORT_LABELS[state.sort_mode],
        state.sort_reverse and "ASC" or "DESC")
end

function input.toggle_time_sort(state)
    if state.sort_mode == "time" then
        state.sort_reverse = not state.sort_reverse
    else
        state.sort_mode = "time"
        state.sort_reverse = false
    end
    input.show_sort_mode(state)
end

function input.change_interval(state, change_ms)
    local interval_ms = state.refresh_interval_ms + change_ms
    state.refresh_interval_ms = math.max(
        MIN_INTERVAL_MS, math.min(MAX_INTERVAL_MS, interval_ms)
    )
end

--- What the keys do in normal mode. Each function gets the state and may
--- return "quit".
local NORMAL_KEYS = {
    q = input.clear_filter_or_quit,
    ESC = input.restore_grid_or_clear_filter,
    TAB = function(state)
        input.focus_pane(state, state.focused_pane % #PANE_NAMES + 1)
    end,
    SHIFT_TAB = function(state)
        input.focus_pane(state, (state.focused_pane - 2) % #PANE_NAMES + 1)
    end,
    z = input.toggle_zoom,
    ["["] = function(state)
        local previous = state.selected_category_idx - 1
        input.select_category(
            state, previous > 0 and previous or #PROCESS_CATEGORIES
        )
    end,
    ["]"] = function(state)
        input.select_category(
            state, state.selected_category_idx % #PROCESS_CATEGORIES + 1
        )
    end,
    g = function(state)
        state.sel_proc = 1
    end,
    G = function(state)
        state.sel_proc = LAST_ROW
    end,
    SPACE = input.toggle_fold_or_pause,
    ["/"] = function(state)
        state.saved_filter_query = state.filter_query
        state.in_search_mode = true
    end,
    t = function(state)
        state.in_tree_mode = not state.in_tree_mode
        state.sel_proc = 1
    end,
    C = function(state)
        state.cpu_view_mode = NEXT_CPU_VIEW[state.cpu_view_mode]
        input.flash_status(
            state, 2.0, "CPU view: %s", state.cpu_view_mode:upper()
        )
    end,
    e = input.toggle_time_sort,
    r = function(state)
        state.sort_reverse = not state.sort_reverse
        input.show_sort_mode(state)
    end,
    T = function()
        cycle_theme()
    end,
    h = function(state)
        state.show_help = true
    end,
    i = function(state)
        state.show_inspector = true
    end,
    K = function(state)
        if state.procs[state.sel_proc] then
            input.open_signal_dialog(state)
        end
    end,
    R = function(state)
        local process = state.procs[state.sel_proc]
        if process then
            input.open_renice_dialog(state, process)
        end
    end,
    o = input.open_diagnostic_dialog,
    ["+"] = function(state)
        input.change_interval(state, -INTERVAL_STEP_MS)
    end,
    ["-"] = function(state)
        input.change_interval(state, INTERVAL_STEP_MS)
    end,
}

--- Other keys that do the same as a key of NORMAL_KEYS.
local NORMAL_KEY_ALIASES = {
    ["\t"] = "TAB", f = "z", HOME = "g", END = "G", F5 = "t", ["?"] = "h",
    ENTER = "i", F7 = "R", F8 = "R", [":"] = "o", ["!"] = "o", O = "o",
    ["="] = "+",
}
for alias, key in pairs(NORMAL_KEY_ALIASES) do
    NORMAL_KEYS[alias] = NORMAL_KEYS[key]
end

for pane in ipairs(PANE_NAMES) do
    NORMAL_KEYS[tostring(pane)] = function(state)
        input.focus_pane(state, pane)
    end
end

local MOVE_KEYS = {
    UP = -1, k = -1, DOWN = 1, j = 1,
    PAGE_UP = -PAGE_ROWS, PAGE_DOWN = PAGE_ROWS,
}
for key, rows in pairs(MOVE_KEYS) do
    NORMAL_KEYS[key] = function(state)
        input.move_selection(state, rows)
    end
end

local SORT_KEYS = {
    c = "cpu", m = "mem", p = "pid", n = "name", u = "user", s = "threads",
    d = "io",
}
for key, sort_mode in pairs(SORT_KEYS) do
    NORMAL_KEYS[key] = function(state)
        state.sort_mode = sort_mode
        input.show_sort_mode(state)
    end
end

--- Passes `key` to the open dialog, the search or normal mode. Returns "quit"
--- if luatop should exit.
function input.handle_key(state, key)
    if state.show_help then
        input.handle_help_key(state, key)
    elseif state.show_inspector then
        input.handle_inspector_key(state, key)
    elseif state.show_signal_modal then
        input.handle_signal_key(state, key)
    elseif state.show_renice_modal then
        input.handle_renice_key(state, key)
    elseif state.show_diagnostic_modal then
        input.handle_diagnostic_key(state, key)
    elseif state.in_search_mode then
        input.handle_search_key(state, key)
    elseif NORMAL_KEYS[key] then
        return NORMAL_KEYS[key](state)
    end
    return nil
end

--------------------------------------------------------------------------------
-- Mouse
--------------------------------------------------------------------------------

local MOUSE = { LEFT = 0, WHEEL_UP = 64, WHEEL_DOWN = 65 }
local WHEEL_ROWS = 3
local NETWORK_PANE_H = 3

--- Handles a click while the diagnostic dialog is open: on a preset, on the
--- command, on the line that runs it, or outside, which closes the dialog.
function input.click_diagnostic_dialog(state, x, y)
    local left, top, width, height, is_compact =
        diagnostic_modal_geometry(state.last_w, state.last_h)
    local right, bottom = left + width, top + height
    if x < left or x > right or y < top or y > bottom then
        state.show_diagnostic_modal = false
        return
    end
    local preset = y - top - (is_compact and 3 or 4)
    if preset >= 1 and preset <= #get_diagnostic_presets() then
        input.select_diagnostic_preset(state, preset)
    elseif y == top + 1 then
        state.diagnostic_is_editing = true
    elseif y == bottom - 2 then
        input.run_diagnostic(state, input.get_diagnostic_command(state))
    end
end

--- Sorts by the clicked column, or reverses the order if it already does.
function input.click_column(state, sort_mode)
    if state.sort_mode == sort_mode then
        state.sort_reverse = not state.sort_reverse
    else
        state.sort_mode = sort_mode
        state.sort_reverse = false
    end
    input.flash_status(state, 2.0, "Sort: %s (%s)", sort_mode:upper(),
        state.sort_reverse and "ASC" or "DESC")
end

--- Selects the process in the `row`th visible row. A click on the selected one
--- folds it if it has children in the tree, or else opens the inspector.
function input.click_process(state, row)
    local first = math.max(1, state.sel_proc - state.last_visible_rows + 1)
    local index = first + row - 1
    local process = state.procs[index]
    if not process then
        return
    end
    if index ~= state.sel_proc then
        state.sel_proc = index
    elseif state.in_tree_mode and process.has_children then
        input.toggle_fold(state, process)
    else
        state.show_inspector = true
    end
end

--- Handles a click on the category tabs, the column titles or a process.
function input.click_process_table(state, x, y)
    local tabs_y = state.last_has_pills and state.last_proc_y + 1
    local row = y - (tabs_y or state.last_proc_y) - 1
    if y == tabs_y then
        local category = get_category_tab_at_x(x, PROCESS_CATEGORIES,
            state.category_counts, state.selected_category_idx, state.last_w)
        if category then
            input.select_category(state, category)
        end
    elseif row == 0 then
        local sort_mode = process_sort_mode_at_x(
            x, session.get_process_columns(state)
        )
        if sort_mode then
            input.click_column(state, sort_mode)
        end
    elseif row >= 1 and row <= state.last_visible_rows then
        input.click_process(state, row)
    end
end

function input.click_zoomed_pane(state, x, y)
    if y == state.last_proc_y then
        -- The title bar
        state.zoomed_pane = nil
        input.flash_status(state, 1.5, "Restored 4-Pane Grid")
    elseif state.zoomed_pane == 4 then
        input.click_process_table(state, x, y)
    end
end

--- Returns the number of the pane at a position of the grid, or nil.
function input.find_pane_at(state, x, y)
    local top_end = state.last_top_h + 1
    if y >= 2 and y <= top_end then
        return x <= state.last_left_w and 1 or 2
    elseif y > top_end and y <= top_end + NETWORK_PANE_H then
        return 3
    elseif y >= state.last_proc_y and y < state.last_h then
        return 4
    end
    return nil
end

function input.click_grid(state, x, y)
    state.focused_pane = input.find_pane_at(state, x, y) or state.focused_pane
    input.click_process_table(state, x, y)
end

function input.handle_click(state, x, y)
    if state.show_diagnostic_modal then
        input.click_diagnostic_dialog(state, x, y)
    elseif state.show_help or state.show_inspector or state.show_signal_modal
        or state.show_renice_modal then
        state.show_help = false
        state.show_inspector = false
        state.show_signal_modal = false
        state.show_renice_modal = false
    elseif state.zoomed_pane then
        input.click_zoomed_pane(state, x, y)
    else
        input.click_grid(state, x, y)
    end
end

function input.handle_mouse(state, event)
    if event.btn == MOUSE.WHEEL_UP then
        input.move_selection(state, -WHEEL_ROWS)
    elseif event.btn == MOUSE.WHEEL_DOWN then
        input.move_selection(state, WHEEL_ROWS)
    elseif event.btn == MOUSE.LEFT and not event.release then
        input.handle_click(state, event.x, event.y)
    end
end

--- Handles what read_key() returned: a key or a mouse event. Returns "quit" if
--- luatop should exit.
function input.handle_input(state, event)
    if type(event) == "table" then
        return input.handle_mouse(state, event)
    end
    return input.handle_key(state, event)
end

-- =============================================================================
-- Refreshing the data on screen (more fields of `session`, see above)
-- =============================================================================

--- Reads the CPU counters twice within a short time, so that the first frame
--- already shows realistic percentages. The second read is the first session.
function session.warm_up()
    pcall(function()
        read_cpu_stats()
        if is_windows then
            kernel32.Sleep(40)
        else
            ffi.C.usleep(40000)
        end
    end)
end

--- Remembers which process a dialog is about when it opens. This must use the
--- list on screen, so call it before a refresh can reorder that list.
function session.pin_dialog_process(state)
    local is_open = state.show_inspector or state.show_signal_modal
        or state.show_renice_modal or state.show_diagnostic_modal
    if is_open and not state.is_process_dialog_open then
        state.dialog_process = state.procs[state.sel_proc]
        state.dialog_command = nil
        if not state.dialog_process then
            is_open = false
            state.show_inspector = false
            state.show_diagnostic_modal = false
            input.flash_status(state, 2.0, "No process selected")
        end
    end
    state.is_process_dialog_open = is_open
end

--- Returns whether to read new data. A next_refresh_time of 0 asks for it right
--- now (after a signal, renice or diagnostic run), even when paused.
function session.is_refresh_due(state, now_clock)
    if not state.snapshot or state.next_refresh_time == 0 then
        return true
    end
    return not state.is_paused and now_clock >= state.next_refresh_time
end

--- Reads new data and adds it to the trend lines. Only do this on the timer:
--- once per key, it made pausing useless, delayed typing in the search, and
--- gave noisy rates from tiny intervals.
function session.read_snapshot(state, now_clock)
    state.next_refresh_time = now_clock + state.refresh_interval_ms / 1000.0
    local snapshot = gather_snapshot(now_clock)
    state.snapshot = snapshot
    if snapshot.read_error then
        state.status_flash_msg = snapshot.read_error
        state.status_flash_expiry = now_clock + 3.0
    end
    push_history(state.cpu_history, snapshot.overall_cpu, MAX_HISTORY)
    push_history(state.mem_history, snapshot.mem.used_pct, MAX_HISTORY)
    push_history(state.rx_history, snapshot.net.rx_rate, MAX_HISTORY)
    push_history(state.tx_history, snapshot.net.tx_rate, MAX_HISTORY)
    local first_gpu = snapshot.gpus[1]
    if first_gpu and first_gpu.mem_used_pct then
        push_history(state.gpu_history, first_gpu.mem_used_pct, MAX_HISTORY)
    end
end

--- Returns the processes that belong to the selected category and match the
--- filter.
function session.select_shown_processes(state, processes)
    local category = PROCESS_CATEGORIES[state.selected_category_idx]
    local shown = {}
    for _, process in ipairs(processes) do
        if matches_process_category(process, category.id)
            and smart_filter.match(process, state.filter_query) then
            table.insert(shown, process)
        end
    end
    return shown
end

--- Builds the process list on screen from the last snapshot, and keeps the
--- selection on the process of an open dialog.
function session.update_process_list(state)
    local processes = state.snapshot.procs
    if state.dialog_process then
        state.dialog_process = follow_process(state.dialog_process, processes)
    end
    state.raw_total_procs = #processes
    state.category_counts = state.snapshot.category_counts

    local shown = session.select_shown_processes(state, processes)
    if state.in_tree_mode then
        shown = process_tree.build(
            shown, state.sort_mode, state.sort_reverse, state.collapsed_pids
        )
    else
        table.sort(
            shown, make_process_comparator(state.sort_mode, state.sort_reverse)
        )
    end
    state.procs = shown

    local selected = state.is_process_dialog_open
        and find_process_index(shown, state.dialog_process.pid)
        or state.sel_proc
    state.sel_proc = math.max(1, math.min(selected, #shown))
end

--- Returns which optional columns the process table shows: `extended` for
--- virtual memory and nice level, `io` for the disk rates.
function session.get_process_columns(state)
    if state.zoomed_pane then
        return { extended = state.last_w >= 80, io = state.last_w >= 105 }
    end
    return { io = state.last_w >= 115 }
end

--- Sends the signal that was chosen in the signal dialog, if any. Call it after
--- update_process_list(), which finds out whether the process still runs.
function session.send_requested_signal(state)
    local is_requested = state.is_signal_requested
    state.is_signal_requested = false
    if not is_requested or not input.check_dialog_process(state) then
        return
    end
    local process = state.dialog_process
    local signal = SIGNALS[state.sel_signal_idx]
    local ok, err = send_signal_to_process(process.pid, signal.sig)
    if ok then
        input.flash_status(state, 3.0, "Sent %s (%d) to PID %d (%s)",
            signal.name, signal.sig, process.pid, process.comm or "process")
        state.next_refresh_time = 0
    else
        input.flash_status(state, 3.0, "Failed to send %s to PID %d: %s",
            signal.name, process.pid, err or "Access denied")
    end
end

--- Reads the full command line for the inspector. After the process has exited,
--- the last one stays on screen.
function session.read_dialog_command(state)
    local process = state.dialog_process
    if state.show_inspector and not process.has_exited then
        state.dialog_command = read_full_command(process.pid)
            or state.dialog_command
    end
end

-- =============================================================================
-- Drawing
-- =============================================================================

-- Functions that append parts of the screen to `out`, a list of strings. They
-- are fields for the same reason as those of `session`.
local render = {}

-- Terminal widths from which the header and the footer show more.
local SHOW_MORE_FROM_WIDTH = {
    MEDIUM_FOOTER = 85, MEDIUM_HEADER = 90, WIDE_FOOTER = 115,
    WIDE_HEADER = 120,
}

--------------------------------------------------------------------------------
-- Header
--------------------------------------------------------------------------------

function render.format_temperature(temp_c)
    if not temp_c then
        return ""
    end
    return string.format(" (\27[1;38;2;251;191;36m%.0f°C\27[0m)", temp_c)
end

--- Returns the name and temperature of the first GPU for the header.
function render.format_header_gpu(gpu)
    if not gpu then
        return ""
    end
    local name = gpu.name:gsub("^NVIDIA%s+", ""):gsub("^AMD%s+", "")
    return string.format(" │ GPU: \27[1;97m%s\27[0m%s", truncate(name, 16),
        render.format_temperature(gpu.temp_c))
end

function render.format_zombies(count)
    if count == 0 then
        return ""
    end
    return string.format(" │ \27[1;38;2;247;118;142m⚠ %d ZOMBIE%s\27[0m",
        count, count > 1 and "S" or "")
end

--- Returns the theme, the refresh interval and whether luatop is paused.
function render.format_settings(state)
    return string.format(
        " │ Theme: \27[38;2;125;207;255m%s\27[0m │ \27[1;93m%.1fs\27[0m%s",
        C.name, state.refresh_interval_ms / 1000.0,
        state.is_paused and "\27[1;38;2;239;68;68m [PAUSED]\27[0m" or ""
    )
end

--- Returns the start of the header, which all but narrow terminals show.
function render.format_header_start(state, tasks)
    return string.format(
        "  \27[1;38;2;56;189;248m⚡ LUATOP v%s\27[0m"
            .. " │ \27[1;38;2;167;139;250m%s\27[0m"
            .. " │ Load: \27[1;97m%s\27[0m │ Tasks: \27[1;97m%s\27[0m",
        VERSION:match("^%d+%.%d+"), state.os_name, state.snapshot.load_str,
        tasks
    )
end

--- Returns the CPU frequency and temperature for the header.
function render.format_header_cpu(snapshot)
    local frequency = snapshot.freq_ghz
        and string.format(" │ CPU: \27[1;97m%.2f GHz\27[0m", snapshot.freq_ghz)
        or ""
    return frequency .. render.format_temperature(snapshot.temp_c)
end

--- Returns the headers for wide terminals, from the longest to the shortest.
--- They leave out what the panes show too.
function render.list_wide_headers(state)
    local snapshot = state.snapshot
    local start = render.format_header_start(state, snapshot.task_str)
        .. render.format_zombies(state.category_counts.zombies)
    local cpu = render.format_header_cpu(snapshot)
    local gpu = render.format_header_gpu(snapshot.gpus[1])
    local settings = render.format_settings(state)
    return {
        start .. cpu .. gpu .. settings,
        start .. cpu .. settings,
        start .. settings,
    }
end

function render.format_medium_header(state)
    local task_str = state.snapshot.task_str
    local tasks = task_str:match("^[^,]+") or task_str
    return render.format_header_start(state, tasks)
        .. render.format_settings(state)
end

function render.format_narrow_header(state)
    local load_str = state.snapshot.load_str
    local process_count = state.snapshot.task_str:match("^(%d+) procs")
        or #state.procs
    return string.format(
        "  \27[1;38;2;56;189;248m⚡ LUATOP\27[0m"
            .. " │ Load: \27[1;97m%s\27[0m │ %sp%s",
        load_str:match("^[^,]+") or load_str, process_count,
        render.format_settings(state)
    )
end

--- Returns the longest header that fits into the terminal, or the shortest one
--- if none does.
function render.pick_header(state)
    local width = state.last_w
    local headers = {}
    if width >= SHOW_MORE_FROM_WIDTH.WIDE_HEADER then
        headers = render.list_wide_headers(state)
    end
    if width >= SHOW_MORE_FROM_WIDTH.MEDIUM_HEADER then
        table.insert(headers, render.format_medium_header(state))
    end
    for _, header in ipairs(headers) do
        if visual_len(header) <= width then
            return header
        end
    end
    return render.format_narrow_header(state)
end

function render.draw_header(out, state)
    local text = truncate(render.pick_header(state), state.last_w)
    table.insert(out, string.format("\27[1;1H%s\27[K", text))
end

--------------------------------------------------------------------------------
-- Layout of the four panes
--------------------------------------------------------------------------------

local LAYOUT = {
    CPU_SUMMARY_ROWS = 4,
    -- RAM, free memory, swap and disk I/O
    FIXED_MEMORY_ROWS = 4,
    MIN_TOP_H = 6,
    MIN_PROCESS_H = 8,
    -- From this height, the process pane has room for the category tabs.
    PROCESS_H_WITH_TABS = 7,
}

--- Returns whether to show a second row for the memory of `gpu`.
function render.has_own_memory(gpu)
    return not gpu.is_integrated and (gpu.mem_total_kb or 0) > 0
end

--- Returns how many columns of cores to show in a pane of `width`, so that
--- they fit into `rows` if possible.
function render.count_core_columns(width, core_count, rows)
    if width < 36 then
        return 1
    elseif width >= 90 and core_count > 3 * rows then
        return 4
    elseif width >= 60 and core_count > 2 * rows then
        return 3
    end
    return 2
end

--- Returns the number of rows for GPUs and disks in the memory pane.
function render.count_device_rows(snapshot, is_dual_storage)
    local mount_count = #snapshot.storage.mounts
    local rows = is_dual_storage and math.ceil(mount_count / 2) or mount_count
    for _, gpu in ipairs(snapshot.gpus) do
        rows = rows + (render.has_own_memory(gpu) and 2 or 1)
    end
    return rows
end

--- Decides how large the panes are, and stores in `state` where they are, for
--- mouse clicks. Returns what only the drawing needs.
function render.update_layout(state)
    local snapshot, core_count = state.snapshot, #state.snapshot.cores
    local left_w = math.floor(state.last_w * 0.50)
    local right_w = state.last_w - left_w
    local is_dual_storage = #snapshot.storage.mounts >= 4 and right_w >= 56

    local memory_rows = LAYOUT.FIXED_MEMORY_ROWS
        + render.count_device_rows(snapshot, is_dual_storage)
    local core_rows = math.ceil(core_count
        / render.count_core_columns(left_w, core_count, memory_rows))
    local max_top_h = math.max(
        LAYOUT.MIN_TOP_H,
        state.last_h - 2 - NETWORK_PANE_H - LAYOUT.MIN_PROCESS_H
    )
    local is_cpu_summary = state.cpu_view_mode == "summary"
        or state.cpu_view_mode == "auto" and 2 + core_rows > max_top_h
    local cpu_rows = is_cpu_summary and LAYOUT.CPU_SUMMARY_ROWS or core_rows
    local top_h = math.min(
        max_top_h, math.max(LAYOUT.MIN_TOP_H, 2 + memory_rows, 2 + cpu_rows)
    )

    local process_y = 2 + top_h + NETWORK_PANE_H
    local process_h = state.last_h - process_y
    state.last_left_w = left_w
    state.last_top_h = top_h
    state.last_proc_y = process_y
    state.last_has_pills = process_h >= LAYOUT.PROCESS_H_WITH_TABS
    state.last_visible_rows = math.max(
        1, process_h - (state.last_has_pills and 4 or 3)
    )
    return {
        left_w = left_w,
        right_w = right_w,
        top_h = top_h,
        is_cpu_summary = is_cpu_summary,
        is_dual_storage = is_dual_storage,
    }
end

--- Returns what the title says about the pane being zoomed or in focus.
function render.format_focus(state, pane)
    if state.zoomed_pane == pane then
        return " (MAXIMIZED - Press [z] or [Esc] to Restore)"
    end
    return state.focused_pane == pane and " (Active)" or ""
end

--- Draws `rows` below each other, inside a pane at `x`, `y`.
function render.draw_rows(out, x, y, width, rows)
    for index, row in ipairs(rows) do
        table.insert(out, draw_box_row(x, y + index, width, row))
    end
end

--------------------------------------------------------------------------------
-- CPU pane
--------------------------------------------------------------------------------

--- Returns temperature and frequency in brackets, as far as they are known.
function render.format_sensors(snapshot)
    local parts = {}
    if snapshot.temp_c then
        table.insert(parts, string.format("%.0f°C", snapshot.temp_c))
    end
    if snapshot.freq_ghz then
        table.insert(parts, string.format("%.2fGHz", snapshot.freq_ghz))
    end
    return #parts > 0 and " [" .. table.concat(parts, " ") .. "]" or ""
end

--- Returns the longest form of the CPU model in brackets that fits into
--- `space`, or an empty string.
function render.fit_cpu_model(state, space)
    for _, model in ipairs({ state.cpu_model_clean, state.cpu_model_short }) do
        local text = " [" .. model .. "]"
        if #model > 0 and visual_len(text) <= space then
            return text
        end
    end
    return ""
end

--- Returns the space that a pane title of `title_w` leaves on its line. One
--- cell of it separates the title from what follows.
function render.measure_title_space(width, title_w)
    local CORNERS_AND_SPACES = 4
    return width - CORNERS_AND_SPACES - title_w - 1
end

--- Returns the trend line of a pane title and the width to reserve for it, or
--- nil and 0 if it does not fit into `space`. `trend` has history, color, label
--- and width. The label is left out if only the line fits.
function render.fit_trend(trend, space)
    local SPACES = 2
    for _, label in ipairs({ trend.label, "" }) do
        local reserved_w = #label + trend.width + SPACES
        if reserved_w <= space then
            return label .. make_sparkline(
                trend.history, trend.width, trend.color
            ), reserved_w
        end
    end
    return nil, 0
end

--- Returns the lowest, highest and average use of `cores`, and how many are in
--- use.
function render.measure_cores(cores)
    local use = { min_pct = 100, max_pct = 0, busy_count = 0 }
    local total_pct = 0
    for _, core in ipairs(cores) do
        use.min_pct = math.min(use.min_pct, core.pct)
        use.max_pct = math.max(use.max_pct, core.pct)
        use.busy_count = use.busy_count + (core.pct >= 1 and 1 or 0)
        total_pct = total_pct + core.pct
    end
    use.average_pct = #cores > 0 and total_pct / #cores or 0
    return use
end

function render.build_cpu_summary_rows(state)
    local cores = state.snapshot.cores
    local use = render.measure_cores(cores)
    return {
        string.format("  Overall: %5.1f%%   Avg/core: %5.1f%%",
            state.snapshot.overall_cpu, use.average_pct),
        string.format("  Min/core: %5.1f%%   Max/core: %5.1f%%",
            use.min_pct, use.max_pct),
        string.format("  Busy cores: %d/%d   View: %s",
            use.busy_count, #cores, state.cpu_view_mode:upper()),
        string.format("  Per-core details hidden (%d cores); "
            .. "press C to cycle view", #cores),
    }
end

--- Returns the number, bar and percentage of a core. `index` counts from 0.
function render.format_core(core, index, width)
    local label = string.format(width >= 14 and "C%-2d" or "%2d", index)
    local bar_w = math.max(3, width - visual_len(label) - 6)
    return string.format("%s%s%s %s%4.0f%%%s", C.dim, label, C.reset,
        make_meter_bar(core.pct, bar_w), core.pct, C.reset)
end

function render.build_core_rows(cores, width, row_count, columns)
    local column_w = math.floor((width - 4 - columns) / columns)
    local rows = {}
    for row = 1, row_count do
        local cells = {}
        for column = 1, columns do
            local index = (row - 1) * columns + column
            if cores[index] then
                table.insert(
                    cells, render.format_core(cores[index], index - 1, column_w)
                )
            end
        end
        rows[row] = table.concat(cells, " ")
    end
    return rows
end

function render.draw_cpu_pane(out, state, layout)
    local width = layout.left_w
    local name, rows
    if layout.is_cpu_summary then
        name = "CPU Summary"
        rows = render.build_cpu_summary_rows(state)
    else
        name = "CPU"
        local cores, row_count = state.snapshot.cores, layout.top_h - 2
        rows = render.build_core_rows(cores, width, row_count,
            render.count_core_columns(width, #cores, row_count))
    end
    local function format_title(cpu_pct)
        return string.format("[1] %s%s: %.1f%%%s", name,
            render.format_focus(state, 1), cpu_pct,
            render.format_sensors(state.snapshot))
    end
    -- As if the CPU was busy, so that nothing jumps when the load changes.
    local space = render.measure_title_space(
        width, visual_len(format_title(100))
    )
    local trend, trend_w = render.fit_trend({
        history = state.cpu_history, color = C.cpu_low, label = "Usage: ",
        width = math.min(14, math.max(6, math.floor(width * 0.18))),
    }, space)
    local model = layout.is_cpu_summary and ""
        or render.fit_cpu_model(state, space - trend_w)
    draw_pane(out, 1, 2, width, layout.top_h,
        format_title(state.snapshot.overall_cpu) .. model,
        state.focused_pane == 1, trend)
    render.draw_rows(out, 1, 2, width, rows)
end

--------------------------------------------------------------------------------
-- Memory, GPU and storage pane
--------------------------------------------------------------------------------

--- Returns the used and the total amount, with `separator` between them.
function render.format_memory_use(used_kb, total_kb, separator)
    return format_bytes(used_kb) .. separator .. format_bytes(total_kb)
end

--- Returns the rows for RAM and swap: label, bar, percentage and amount.
--- `style` holds separator (in the amount), gap (before it) and min_bar_w.
function render.format_ram_and_swap(mem, width, style)
    local function format_row(label, color, pct, used_kb, total_kb)
        local pct_text = string.format("%5.1f%%", pct)
        local use = render.format_memory_use(used_kb, total_kb, style.separator)
        local bar_w = math.max(style.min_bar_w,
            width - #pct_text - #use - #style.gap - 5)
        return string.format("%s%s %s%s %s%s%s%s%s%s%s", C.bold, label, C.reset,
            make_meter_bar(pct, bar_w, color), C.reset, pct_text, C.reset,
            style.gap, C.dim, use, C.reset)
    end
    return format_row(
        "RAM", C.mem_used, mem.used_pct, mem.used_kb, mem.total_kb
    ), format_row(
        "SWP", C.mem_swap, mem.swap_pct, mem.swap_used_kb, mem.swap_total_kb
    )
end

function render.build_memory_rows(mem, width)
    local free = string.format(
        "  %sFree: %s%s │ %sCached: %s%s │ %sAvail: %s%s",
        C.dim, format_bytes(mem.total_kb - mem.used_kb), C.reset,
        C.dim, format_bytes(mem.cached_kb), C.reset,
        C.dim, format_bytes(mem.avail_kb), C.reset
    )
    local ram, swap = render.format_ram_and_swap(
        mem, width, { separator = "/", gap = " ", min_bar_w = 4 }
    )
    return { ram, free, swap }
end

--- Returns name, temperature, use and, if it fits into `width`, frequency.
--- `max_name_w` is optional.
function render.format_gpu(gpu, width, max_name_w)
    local name = gpu.name:gsub("^NVIDIA%s+", ""):gsub("^AMD%s+", "")
    if max_name_w then
        name = truncate(name, max_name_w)
    end
    local details = ""
    if gpu.temp_c then
        details = string.format(
            "  \27[1;38;2;251;191;36m%d°C\27[0m", gpu.temp_c
        )
    end
    if gpu.util_pct then
        details = details .. string.format(
            " │ Core: \27[1;97m%d%%\27[0m", gpu.util_pct
        )
    end
    local text = string.format("%sGPU %s%s%s%s%s", C.bold, C.reset,
        C.title_col, name, C.reset, details)
    if gpu.freq_ghz then
        local with_frequency = text .. string.format(
            " │ Freq: \27[1;97m%.2f GHz\27[0m", gpu.freq_ghz
        )
        if visual_len(with_frequency) <= width then
            return with_frequency
        end
    end
    return text
end

--- Returns the memory row of a GPU that does not report how much is in use.
function render.format_gpu_memory_size(gpu)
    return string.format("%sVRAM%s %s total %s(use unknown)%s", C.bold,
        C.reset, format_bytes(gpu.mem_total_kb), C.dim, C.reset)
end

function render.format_gpu_memory(gpu, width)
    if not gpu.mem_used_kb then
        return render.format_gpu_memory_size(gpu)
    end
    local pct_text = string.format("%5.1f%%", gpu.mem_used_pct or 0)
    local use = render.format_memory_use(
        gpu.mem_used_kb, gpu.mem_total_kb, "/"
    )
    local bar_w = math.max(4, width - #pct_text - #use - 7)
    return string.format("%sVRAM%s %s %s%s %s%s%s", C.bold, C.reset,
        make_meter_bar(gpu.mem_used_pct, bar_w, C.mem_used), pct_text, C.reset,
        C.dim, use, C.reset)
end

--- Returns a disk size in at most four characters.
function render.format_disk_size(bytes)
    if bytes <= 0 then
        return "0B"
    end
    local size = bytes / 1024
    for _, unit in ipairs({ "K", "M", "G" }) do
        -- From here on, rounding could give four digits.
        if size < 999.5 then
            return string.format("%.0f%s", size, unit)
        end
        size = size / 1024
    end
    return string.format(size < 9.95 and "%.1fT" or "%.0fT", size)
end

--- Returns the length of the longest mount point, between 2 and `max_length`.
function render.measure_mounts(mounts, max_length)
    local length = 2
    for _, mount in ipairs(mounts) do
        length = math.max(length, visual_len(mount.mount))
    end
    return math.min(max_length, length)
end

--- Returns used and total size of a disk in short form.
function render.format_short_disk_use(mount)
    return render.format_disk_size(mount.used_bytes) .. "/"
        .. render.format_disk_size(mount.total_bytes)
end

--- Returns name, bar, percentage and size of a disk. `style` holds name_w,
--- pct_format, min_bar_w, gap (before the size) and the functions format_size
--- and pick_color (optional).
function render.format_mount(mount, width, style)
    local name = truncate(mount.mount, style.name_w)
    local padding = string.rep(" ", style.name_w - visual_len(name))
    local pct_text = string.format(style.pct_format, mount.used_pct or 0)
    local size = style.format_size(mount)
    local bar_w = math.max(style.min_bar_w, width - style.name_w - #pct_text
        - #size - #style.gap - 2)
    local color = style.pick_color and style.pick_color(mount.used_pct)
    return string.format("%s%s%s%s %s %s%s%s%s%s%s%s", C.bold, name, padding,
        C.reset, make_meter_bar(mount.used_pct, bar_w, color), C.title_col,
        pct_text, C.reset, style.gap, C.dim, size, C.reset)
end

--- Disks are often fuller than memory, so their bars change color later.
function render.pick_disk_color(used_pct)
    if used_pct > 90 then
        return C.cpu_high
    elseif used_pct > 80 then
        return C.cpu_mid
    end
    return C.cpu_low
end

function render.build_storage_rows(mounts, width, style)
    local rows = {}
    for index, mount in ipairs(mounts) do
        rows[index] = render.format_mount(mount, width, style)
    end
    return rows
end

--- Like build_storage_rows(), with two disks in each row.
function render.build_dual_storage_rows(mounts, width, style)
    local column_w = math.floor((width - 3) / 2)
    local function format_cell(mount)
        local text = mount and render.format_mount(mount, column_w, style) or ""
        local missing = column_w - visual_len(text)
        if missing < 0 then
            return truncate(text, column_w)
        end
        return text .. string.rep(" ", missing)
    end
    local rows = {}
    for index = 1, #mounts, 2 do
        table.insert(rows, format_cell(mounts[index]) .. " " .. C.dim .. "│"
            .. C.reset .. " " .. format_cell(mounts[index + 1]))
    end
    return rows
end

--- Returns the rows for GPUs and disks.
function render.build_device_rows(snapshot, width, is_dual_storage)
    local rows = {}
    for _, gpu in ipairs(snapshot.gpus) do
        local max_name_w = math.max(10, width - 22)
        table.insert(rows, render.format_gpu(gpu, width, max_name_w))
        if render.has_own_memory(gpu) then
            table.insert(rows, render.format_gpu_memory(gpu, width))
        end
    end
    local mounts = snapshot.storage.mounts
    local mount_rows
    if is_dual_storage then
        mount_rows = render.build_dual_storage_rows(mounts, width, {
            name_w = render.measure_mounts(mounts, 6),
            pct_format = "%3.0f%%",
            min_bar_w = 2,
            gap = " ",
            format_size = render.format_short_disk_use,
        })
    else
        mount_rows = render.build_storage_rows(mounts, width, {
            name_w = render.measure_mounts(mounts, 10),
            pct_format = "%5.1f%%",
            min_bar_w = 3,
            gap = " ",
            format_size = render.format_short_disk_use,
            pick_color = render.pick_disk_color,
        })
    end
    for _, row in ipairs(mount_rows) do
        table.insert(rows, row)
    end
    return rows
end

function render.format_disk_io(label, storage)
    return string.format("  %s%s: %sRead %s%s │ %sWrite %s%s",
        C.dim, label, C.disk_read, format_rate(storage.read_speed), C.reset,
        C.disk_write, format_rate(storage.write_speed), C.reset)
end

function render.format_memory_title(state, width)
    local name = "Memory & Storage"
    if #state.snapshot.gpus > 0 then
        name = width < 50 and "Memory & GPU" or "Memory, GPU & Storage"
    end
    return name .. render.format_focus(state, 2)
end

function render.draw_memory_pane(out, state, layout)
    local snapshot = state.snapshot
    local x, width = layout.left_w + 1, layout.right_w
    local title = "[2] " .. render.format_memory_title(state, width)
    local title_w = visual_len(title)
    local trend = render.fit_trend({
        history = state.mem_history, color = C.mem_used, label = "Trend: ",
        width = math.max(4, width - title_w - 14),
    }, render.measure_title_space(width, title_w))
    draw_pane(out, x, 2, width, layout.top_h, title,
        state.focused_pane == 2, trend)

    local rows = render.build_memory_rows(snapshot.mem, width - 2)
    -- Show as many GPUs and disks as fit, and keep the last row for disk I/O.
    local last_device_row = layout.top_h - 3
    local device_rows = render.build_device_rows(
        snapshot, width - 2, layout.is_dual_storage
    )
    for _, row in ipairs(device_rows) do
        if #rows < last_device_row then
            table.insert(rows, row)
        end
    end
    table.insert(rows, render.format_disk_io("Disk I/O", snapshot.storage))
    render.draw_rows(out, x, 2, width, rows)
end

--------------------------------------------------------------------------------
-- Network pane
--------------------------------------------------------------------------------

--- Returns the rate, trend and total of one direction.
function render.format_traffic(label, rate, history, color, total_bytes)
    return string.format("%s%s:%s %s %s %sTotal: %s%s", C.bold, label, C.reset,
        format_rate(rate), make_sparkline(history, 15, color), C.dim,
        format_bytes(math.floor(total_bytes / 1024)), C.reset)
end

function render.draw_network_pane(out, state, layout)
    local net = state.snapshot.net
    local y, width = 2 + layout.top_h, state.last_w
    local title = string.format("[3] Network%s (%s)",
        render.format_focus(state, 3), net.active_iface)
    draw_pane(out, 1, y, width, NETWORK_PANE_H, title, state.focused_pane == 3)
    local received = render.format_traffic(
        "RX", net.rx_rate, state.rx_history, C.net_rx, net.rx_total
    )
    local sent = render.format_traffic(
        "TX", net.tx_rate, state.tx_history, C.net_tx, net.tx_total
    )
    render.draw_rows(
        out, 1, y, width, { "  " .. received .. "   │   " .. sent }
    )
end

--------------------------------------------------------------------------------
-- Process pane
--------------------------------------------------------------------------------

--- Returns the title with the number of processes, sorting, tree and filter.
function render.format_process_title(state)
    local category = PROCESS_CATEGORIES[state.selected_category_idx]
    local is_filtered = #state.filter_query > 0
    local count = tostring(state.raw_total_procs)
    if category.id ~= "all" or is_filtered then
        count = #state.procs .. "/" .. count
    end
    if category.id ~= "all" and not state.last_has_pills then
        count = string.format("%s [Cat: %s]", count, category.label)
    end
    return string.format("[4] Processes%s: %s [Sort: %s%s] [Tree: %s] %s",
        render.format_focus(state, 4), count, state.sort_mode:upper(),
        state.sort_reverse and "▲" or "▼", state.in_tree_mode and "ON" or "OFF",
        is_filtered and "[Filter: /" .. state.filter_query .. "]" or "")
end

--- Returns the column titles. `columns` tells which optional columns to show,
--- see session.get_process_columns().
function render.format_process_header(state, columns)
    local function format_title(name, sort_mode, width)
        return format_sort_header(
            name, sort_mode, width, state.sort_mode, state.sort_reverse
        )
    end
    local virtual, nice, disk = "", "", ""
    if columns.extended then
        virtual = " " .. format_title("VIRT", "vsize", 9)
        nice = " " .. format_title("NICE", "nice", 5)
    end
    if columns.io then
        disk = " " .. format_title("DISK R", "ior", 9)
            .. " " .. format_title("DISK W", "iow", 9)
    end
    local command = state.in_tree_mode
        and C.title_col .. "PROCESS TREE [Space: Fold]" .. C.table_hdr
        or format_title("COMMAND", "name", 15)
    return "  " .. C.table_hdr .. table.concat({
        format_title("PID", "pid", 7),
        format_title("USER", "user", 8),
        format_title("%CPU", "cpu", 7),
        format_title("%MEM", "mem", 7),
        -- Like %MEM, so sorting by memory marks both columns.
        format_title("RES", "mem", 9) .. virtual,
        format_title("TH", "threads", 4) .. nice,
        string.format("%-5s", "STAT"),
        format_title("TIME+", "time", 9) .. disk,
        command,
    }, " ") .. C.reset
end

--- Returns the CPU use and the memory of a process. A folded process includes
--- those below it.
function render.get_shown_use(process, in_tree_mode)
    local cpu_pct, memory_kb = process.cpu_pct or 0, process.res_kb or 0
    if in_tree_mode and process.is_collapsed then
        cpu_pct = math.max(cpu_pct, process.total_sub_cpu or 0)
        memory_kb = math.max(memory_kb, process.total_sub_res or 0)
    end
    return cpu_pct, memory_kb
end

function render.pick_process_cpu_color(cpu_pct)
    if cpu_pct > 50 then
        return C.cpu_high
    elseif cpu_pct > 15 then
        return C.cpu_mid
    end
    return C.reset
end

--- Returns the row of a process. `columns` is as in format_process_header().
function render.format_process(process, is_selected, in_tree_mode, columns)
    local cpu_pct, memory_kb = render.get_shown_use(process, in_tree_mode)
    local virtual, nice, disk = "", "", ""
    if columns.extended then
        virtual = string.format(" %-9s", format_bytes(process.vsize_kb or 0))
        nice = string.format(" %-5d", process.nice or 0)
    end
    if columns.io then
        disk = string.format(" %-9s %-9s",
            format_rate(process.io_read_rate or 0),
            format_rate(process.io_write_rate or 0))
    end
    local row = string.format(
        "%-7d %-8s %s%s%s %5.1f%% %-9s%s %-4d%s %s %s%s %s",
        process.pid or 0, truncate(process.username or "user", 8),
        render.pick_process_cpu_color(cpu_pct), format_cpu_percent(cpu_pct),
        is_selected and C.sel_bg or C.reset, process.mem_pct or 0,
        format_bytes(memory_kb), virtual, process.threads or 1, nice,
        get_state_badge(process.state, is_selected, C),
        format_time_plus(process.cpu_time_sec or 0), disk,
        in_tree_mode and format_tree_command(process)
            or render.pick_list_command(process)
    )
    if is_selected then
        return C.sel_bg .. "▶ " .. row .. C.reset
    end
    return "  " .. row
end

--- Returns the command to show in the flat list.
-- On Windows the program comes without its folder, which is often so long that
-- it would hide the name.
function render.pick_list_command(process)
    return process.short_command or process.cmdline or process.comm or ""
end

function render.format_no_match(filter_query, max_w)
    return string.format(
        "  %sNo processes matching filter '/%s'%s  %s[Esc: Clear]%s", C.dim,
        truncate(filter_query, max_w), C.reset, C.title_col, C.reset
    )
end

--- Returns the visible rows of the process list, scrolled so that the selected
--- process is among them. Fills up with empty rows.
function render.build_process_rows(state, columns)
    local first = math.max(1, state.sel_proc - state.last_visible_rows + 1)
    local rows = {}
    for row = 1, state.last_visible_rows do
        local index = first + row - 1
        local process = state.procs[index]
        rows[row] = process and render.format_process(
            process, index == state.sel_proc, state.in_tree_mode, columns
        ) or ""
    end
    if #state.procs == 0 and #state.filter_query > 0 and #rows >= 2 then
        rows[2] = render.format_no_match(
            state.filter_query, state.zoomed_pane and 30 or 24
        )
    end
    return rows
end

function render.draw_process_pane(out, state)
    local y, width = state.last_proc_y, state.last_w
    draw_pane(out, 1, y, width, state.last_h - y,
        render.format_process_title(state), state.focused_pane == 4)
    local columns = session.get_process_columns(state)
    local rows = render.build_process_rows(state, columns)
    table.insert(rows, 1, render.format_process_header(state, columns))
    if state.last_has_pills then
        table.insert(rows, 1, render_category_pills(
            PROCESS_CATEGORIES, state.selected_category_idx,
            state.category_counts, width, C
        ))
    end
    render.draw_rows(out, 1, y, width, rows)
end

--------------------------------------------------------------------------------
-- Zoomed panes
--------------------------------------------------------------------------------

--- Appends those of `more` to `rows` that fit into `max_count` rows.
function render.append_fitting(rows, more, max_count)
    for _, row in ipairs(more) do
        if #rows < max_count then
            table.insert(rows, row)
        end
    end
end

--- Returns the number of columns for the cores of a zoomed CPU pane.
function render.count_zoomed_core_columns(width, core_count, row_count)
    local columns = 1
    if width >= 150 and core_count >= 24 then
        columns = 6
    elseif width >= 120 and core_count >= 16 then
        columns = 4
    elseif width >= 80 and core_count >= 6 then
        columns = 3
    elseif width >= 50 and core_count >= 2 then
        columns = 2
    end
    while columns < 6 and math.ceil(core_count / columns) > row_count do
        columns = columns + 1
    end
    return columns
end

function render.format_core_statistics(cores)
    local use = render.measure_cores(cores)
    local function format_value(label, format, ...)
        return string.format("%s%s:%s " .. format, C.dim, label, C.reset, ...)
    end
    return "  " .. table.concat({
        format_value("Cores", "%d", #cores),
        format_value("Busy", "%d/%d", use.busy_count, #cores),
        format_value("Avg/core", "%5.1f%%", use.average_pct),
        format_value("Min", "%5.1f%%", use.min_pct),
        format_value("Max", "%5.1f%%", use.max_pct),
    }, "   ")
end

--- Returns the title, the trend and the rows of the zoomed CPU pane.
function render.build_zoomed_cpu(state)
    local snapshot, width = state.snapshot, state.last_w
    local overall_pct, cores = snapshot.overall_cpu, snapshot.cores
    local bar_w = math.max(8, math.min(30, math.floor(width * 0.25)))
    local rows = {
        string.format("  %sOverall Usage:%s %s %5.1f%%%s │ %sModel:%s %s%s%s",
            C.bold, C.reset, make_meter_bar(overall_pct, bar_w), overall_pct,
            C.reset, C.bold, C.reset, C.title_col,
            truncate(state.cpu_model_clean, math.max(12, width - 60)), C.reset),
        render.format_core_statistics(cores),
        C.dim .. string.rep("─", math.max(0, width - 4)) .. C.reset,
    }
    local core_row_count = math.max(1, state.last_h - 7)
    local columns = render.count_zoomed_core_columns(
        width, #cores, core_row_count
    )
    for _, row in ipairs(
        render.build_core_rows(cores, width, core_row_count, columns)
    ) do
        table.insert(rows, row)
    end
    local title = string.format("[1] CPU%s: %.1f%%%s",
        render.format_focus(state, 1), overall_pct,
        render.format_sensors(snapshot))
    return title, "Usage: "
        .. render.make_zoomed_trend(state.cpu_history, width, C.cpu_low), rows
end

function render.make_zoomed_trend(history, width, color)
    local trend_w = math.min(30, math.max(8, math.floor(width * 0.22)))
    return make_sparkline(history, trend_w, color)
end

function render.build_zoomed_memory_rows(mem, width)
    local style = { separator = " / ", gap = "  ", min_bar_w = 6 }
    -- Not all platforms report free and buffer memory.
    local free_kb = mem.free_kb or math.max(0, mem.total_kb - mem.used_kb)
    local buffers = mem.buffers_kb and string.format(
        "  │  %sBuffers:%s %s", C.dim, C.reset, format_bytes(mem.buffers_kb)
    ) or ""
    local details = string.format(
        "    %sFree:%s %s  │  %sAvailable:%s %s  │  %sCached:%s %s"
            .. "%s",
        C.dim, C.reset, format_bytes(free_kb),
        C.dim, C.reset, format_bytes(mem.avail_kb),
        C.dim, C.reset, format_bytes(mem.cached_kb),
        buffers
    )
    local ram, swap = render.format_ram_and_swap(mem, width - 4, style)
    return { "  " .. ram, details, "  " .. swap }
end

function render.format_zoomed_gpu_memory(gpu, width)
    if not gpu.mem_used_kb then
        return "      " .. render.format_gpu_memory_size(gpu)
    end
    local pct = gpu.mem_used_pct or 0
    local use = render.format_memory_use(
        gpu.mem_used_kb, gpu.mem_total_kb, " / "
    )
    local bar_w = math.max(6, width - 22 - #use)
    return string.format("      %sVRAM%s %s %5.1f%%  %s%s%s", C.bold, C.reset,
        make_meter_bar(pct, bar_w, C.mem_used), pct, C.dim, use, C.reset)
end

function render.build_zoomed_gpu_rows(gpus, width)
    local rows = {}
    for _, gpu in ipairs(gpus) do
        table.insert(rows, "    " .. render.format_gpu(gpu, width - 6))
        if render.has_own_memory(gpu) then
            table.insert(rows, render.format_zoomed_gpu_memory(gpu, width))
        end
    end
    return rows
end

function render.build_zoomed_storage_rows(mounts, width)
    local is_dual = #mounts >= 2 and width >= 70
    local separator = is_dual and "/" or " / "
    local style = {
        name_w = is_dual and 10 or 12,
        pct_format = is_dual and "%3.0f%%" or "%5.1f%%",
        min_bar_w = is_dual and 2 or 4,
        gap = is_dual and " " or "  ",
        format_size = function(mount)
            return render.format_memory_use(
                math.floor(mount.used_bytes / 1024),
                math.floor(mount.total_bytes / 1024), separator
            )
        end,
    }
    local rows, indent
    if is_dual then
        rows = render.build_dual_storage_rows(mounts, width - 4, style)
        indent = "  "
    else
        rows = render.build_storage_rows(mounts, width - 6, style)
        indent = "    "
    end
    for index, row in ipairs(rows) do
        rows[index] = indent .. row
    end
    return rows
end

--- Returns the title, the trend and the rows of the zoomed memory pane.
function render.build_zoomed_memory(state)
    local snapshot, width = state.snapshot, state.last_w
    local max_rows = state.last_h - 5
    local rows = render.build_zoomed_memory_rows(snapshot.mem, width)
    if #snapshot.gpus > 0 then
        table.insert(
            rows, "  " .. C.title_col .. "GPU Accelerators:" .. C.reset
        )
        render.append_fitting(
            rows, render.build_zoomed_gpu_rows(snapshot.gpus, width), max_rows
        )
    end
    local storage = snapshot.storage
    render.append_fitting(rows, {
        "  " .. C.title_col .. "Storage Filesystems & Disks:" .. C.reset,
    }, max_rows)
    render.append_fitting(
        rows, render.build_zoomed_storage_rows(storage.mounts, width), max_rows
    )
    render.append_fitting(
        rows, { render.format_disk_io("Disk Throughput", storage) }, max_rows
    )
    local title = "[2] Memory & Storage" .. render.format_focus(state, 2)
    return title, "Trend: "
        .. render.make_zoomed_trend(state.mem_history, width, C.mem_used), rows
end

function render.format_interface(interface, is_active)
    return string.format("  %s%s%-12s%s %-15s %-15s %-15s %-15s",
        is_active and " ▶" or "  ", is_active and C.title_col or C.reset,
        interface.name, C.reset, format_rate(interface.rx_rate),
        format_bytes(math.floor(interface.rx_total / 1024)),
        format_rate(interface.tx_rate),
        format_bytes(math.floor(interface.tx_total / 1024)))
end

--- Returns the title, no trend and the rows of the zoomed network pane.
function render.build_zoomed_network(state)
    local net = state.snapshot.net
    local received = format_bytes(math.floor(net.rx_total / 1024))
    local sent = format_bytes(math.floor(net.tx_total / 1024))
    local trend_w = math.max(15, state.last_w - 45)
    local function format_direction(label, rate, history, color, total)
        return string.format("  %s%s%s %-12s %s  %sTotal:%s %s", C.bold, label,
            C.reset, format_rate(rate), make_sparkline(history, trend_w, color),
            C.dim, C.reset, total)
    end
    local rows = {
        string.format("  %sActive Interface:%s %s%s%s"
            .. "   │  %sTotal Download:%s %s   │  %sTotal Upload:%s %s",
            C.bold, C.reset, C.title_col, net.active_iface, C.reset,
            C.bold, C.reset, received, C.bold, C.reset, sent),
        format_direction("RX (Download):", net.rx_rate, state.rx_history,
            C.net_rx, received),
        format_direction("TX (Upload):  ", net.tx_rate, state.tx_history,
            C.net_tx, sent),
        "  " .. C.title_col .. "All Detected Network Interfaces:" .. C.reset,
        string.format("    %s%-12s %-15s %-15s %-15s %-15s%s", C.table_hdr,
            "INTERFACE", "RX RATE", "RX TOTAL", "TX RATE", "TX TOTAL",
            C.reset),
    }
    local interface_rows = {}
    for index, interface in ipairs(net.ifaces) do
        interface_rows[index] = render.format_interface(
            interface, interface.name == net.active_iface
        )
    end
    render.append_fitting(rows, interface_rows, state.last_h - 5)
    local title = string.format("[3] Network%s [Active: %s]",
        render.format_focus(state, 3), net.active_iface)
    return title, nil, rows
end

render.ZOOMED_PANE_BUILDERS = {
    render.build_zoomed_cpu,
    render.build_zoomed_memory,
    render.build_zoomed_network,
}

--- Draws the zoomed pane between header and footer.
function render.draw_zoomed_pane(out, state)
    local width, height = state.last_w, state.last_h - 2
    state.last_top_h = 0
    state.last_left_w = width
    state.last_proc_y = 2
    state.last_has_pills = true
    state.last_visible_rows = math.max(1, height - 4)
    local build_pane = render.ZOOMED_PANE_BUILDERS[state.zoomed_pane]
    if not build_pane then
        render.draw_process_pane(out, state)
        return
    end
    local title, trend, rows = build_pane(state)
    draw_pane(out, 1, 2, width, height, title, true, trend)
    while #rows < height - 3 do
        table.insert(rows, "")
    end
    render.draw_rows(out, 1, 2, width, rows)
end

--- Returns the zoomed pane number `pane` as text, for tests. `data` holds
--- fields of the state and of the snapshot; without it, reads live data.
function render.format_zoomed_pane(pane, data, width, height)
    local state = session.create_state({ tree = false })
    state.snapshot = data or gather_snapshot(monotonic_now())
    for name, value in pairs(state.snapshot) do
        state[name] = value
    end
    if not state.snapshot.category_counts then
        state.category_counts = count_process_categories(state.procs)
    end
    state.raw_total_procs = state.raw_total_procs or #state.procs
    state.focused_pane, state.zoomed_pane = pane, pane
    state.last_w, state.last_h = width, height
    local out = {}
    render.draw_zoomed_pane(out, state)
    return table.concat(out)
end

--------------------------------------------------------------------------------
-- Dialogs
--------------------------------------------------------------------------------

--- Returns the open dialog for draw_modal(), or nil. The diagnostic dialog is
--- not included, because it has a drawing function of its own.
function render.build_open_modal(state)
    local process = state.dialog_process
    if state.show_inspector then
        return build_inspector_modal(
            process, state.dialog_command, state.last_w, state.last_h
        )
    elseif state.show_signal_modal then
        return build_signal_modal(
            process.pid, process.comm or "unknown", state.sel_signal_idx
        )
    elseif state.show_renice_modal then
        return build_renice_modal({
            pid = process.pid,
            comm = process.comm or "unknown",
            current_nice = process.nice or 0,
            new_nice = state.renice_val,
        }, state.last_w)
    elseif state.show_help then
        return build_help_modal()
    end
    return nil
end

function render.draw_open_dialog(out, state)
    local width, height = state.last_w, state.last_h
    local modal = render.build_open_modal(state)
    if modal then
        draw_modal(out, modal, width, height)
    elseif state.show_diagnostic_modal then
        draw_diagnostic_modal(out, state.dialog_process,
            state.diagnostic_custom_cmd, state.sel_diagnostic_preset,
            width, height, C)
    end
end

--------------------------------------------------------------------------------
-- Footer
--------------------------------------------------------------------------------

--- Returns the most important keys, as many as fit the width.
function render.format_key_hints(state)
    local pane_hints = state.zoomed_pane
        and "[Tab] Cycle Pane  [z/Esc] Restore Grid"
        or string.format("[Tab] Pane %d  [z] Zoom", state.focused_pane)
    if state.last_w >= SHOW_MORE_FROM_WIDTH.WIDE_FOOTER then
        return pane_hints .. "  [/] Filter  [[]/[]] Category  "
            .. (state.in_tree_mode and "[Space] Fold" or "[t] Tree")
            .. "  [Enter] Inspect  [K] Kill  [R] Renice  [o/:] Diag  "
            .. "[c/m/p/n/u/s/d] Sort  [C] CPU  [T] Theme  [?] Help  [q] Quit"
    elseif state.last_w >= SHOW_MORE_FROM_WIDTH.MEDIUM_FOOTER then
        return pane_hints .. "  [/] Filter  [[]/[]] Category  [t] Tree  "
            .. "[Enter] Inspect  [o/:] Diag  [c/m/p] Sort  [C] CPU  "
            .. "[T] Theme  [?] Help  [q] Quit"
    end
    return pane_hints .. "  [/] Filter  [?] Help  [q] Quit"
end

--- Returns the search line, a message, or the keys and the active filter.
function render.format_footer(state)
    if state.in_search_mode then
        return string.format(
            "\27[1;38;2;254;231;21mSearch: \27[0m\27[4m%s\27[0m\27[5m_\27[0m"
                .. "  \27[90m(Enter confirm, Esc cancel)\27[0m",
            state.filter_query
        )
    elseif #state.status_flash_msg > 0
        and monotonic_now() < state.status_flash_expiry then
        return string.format(
            "\27[1;38;2;34;197;94m✔ %s\27[0m", state.status_flash_msg
        )
    end
    local filter = ""
    if #state.filter_query > 0 then
        filter = string.format(
            "\27[1;38;2;251;191;36mFilter: /%s\27[0m  ", state.filter_query
        )
    end
    return filter .. C.dim .. render.format_key_hints(state)
end

function render.draw_footer(out, state)
    table.insert(out, string.format(
        "\27[%d;1H\27[2K%s", state.last_h,
        truncate("  " .. render.format_footer(state), state.last_w - 1)
    ))
end

--- Writes a frame in one piece, so that the terminal does not flicker.
function render.write_frame(out, state)
    local frame = table.concat(out)
    if state.sync_updates then
        frame = "\27[?2026h" .. frame .. "\27[?2026l"
    end
    io.write(frame)
    io.flush()
end

--------------------------------------------------------------------------------
-- The whole screen
--------------------------------------------------------------------------------

function render.draw_grid(out, state)
    local layout = render.update_layout(state)
    render.draw_cpu_pane(out, state, layout)
    render.draw_memory_pane(out, state, layout)
    render.draw_network_pane(out, state, layout)
    render.draw_process_pane(out, state)
end

--- Draws everything. This only overwrites rows and does not clear the screen,
--- which would flicker.
function render.draw_screen(state)
    local out = {}
    render.draw_header(out, state)
    if state.zoomed_pane then
        render.draw_zoomed_pane(out, state)
    else
        render.draw_grid(out, state)
    end
    render.draw_open_dialog(out, state)
    render.draw_footer(out, state)
    render.write_frame(out, state)
end

-- =============================================================================
-- Main loop
-- =============================================================================

-- How long to wait for a key before checking the terminal size and the timer.
session.KEY_TIMEOUT_MS = 60

--- Clears the screen and returns true if the terminal size has changed.
function session.update_terminal_size(state)
    local width, height = get_terminal_size()
    if width == state.last_w and height == state.last_h then
        return false
    end
    state.last_w, state.last_h = width, height
    io.write("\27[H\27[2J")
    return true
end

--- Reads new data if it is time to. Returns whether it did.
function session.refresh_if_due(state)
    local now_clock = monotonic_now()
    if not session.is_refresh_due(state, now_clock) then
        return false
    end
    session.read_snapshot(state, now_clock)
    return true
end

--- Shows the screen and handles input until the user quits.
function session.run(state)
    while true do
        local needs_redraw = session.update_terminal_size(state)
        local event = read_key(session.KEY_TIMEOUT_MS)
        -- End of input must quit from every mode. Treating it as a "q" key
        -- hung search and command editing, which append "q" as text.
        if event == "EOF" then
            return
        end
        if event then
            needs_redraw = true
            if input.handle_input(state, event) == "quit" then
                return
            end
        end
        session.pin_dialog_process(state)
        if session.refresh_if_due(state) or needs_redraw then
            session.update_process_list(state)
            session.send_requested_signal(state)
            session.read_dialog_command(state)
            render.draw_screen(state)
        end
    end
end

local function main(args)
    local options, usage_error = parse_cli_args(args or {})
    if not options then
        io.stderr:write("luatop: " .. usage_error .. "\n")
        io.stderr:write("luatop: run 'luajit luatop.lua --help' for usage\n")
        return 2
    end
    if options.action == "help" then
        print(HELP_TEXT)
        return 0
    end
    if options.action == "version" then
        print("luatop.lua v" .. VERSION
            .. " - High-Performance LuaJIT FFI System Monitor")
        return 0
    end

    if options.theme then
        set_theme(options.theme)
    end

    enable_raw_mode()

    local state = session.create_state(options)

    io.write("\27[H\27[2J")
    io.flush()

    session.warm_up()

    session.run(state)

    disable_raw_mode()
    print("\n\27[1;36mExited luatop cleanly. Goodbye!\27[0m")
    return 0
end

--- Runs main() and restores the terminal if it raises.
-- An uncaught error would otherwise leave the shell in raw mode on the
-- alternate screen with the cursor hidden. Returns the process exit code.
local function run_protected(args)
    local ok, result = xpcall(main, debug.traceback, args)
    if ok then
        return result or 0
    end
    pcall(disable_raw_mode)
    io.stderr:write("luatop: fatal error: " .. tostring(result) .. "\n")
    io.stderr:write("luatop: the terminal was restored; if it still looks "
        .. "wrong, run 'reset'.\n")
    return 1
end

-- =============================================================================
-- 8.5 CPU & Disk Diagnostic Test Engines
-- =============================================================================
local function test_cpu_performance(duration_sec)
    duration_sec = duration_sec or 0.05
    local start_t = monotonic_now()
    local end_target = start_t + duration_sec
    local iterations = 0
    local a, b, c = 1.0001, 1.0002, 0.5
    while monotonic_now() < end_target do
        for _ = 1, 10000 do
            a = a * b + c
            b = b * c + a
            c = c * a + b
        end
        iterations = iterations + 10000
    end
    local elapsed = math.max(0.000001, monotonic_now() - start_t)
    local flops = iterations * 6
    local mflops = (flops / elapsed) / 1e6
    return {
        duration_sec = elapsed,
        iterations   = iterations,
        mflops       = mflops
    }
end

ffi.cdef(is_windows and "unsigned long GetCurrentProcessId(void);"
    or "int getpid(void);")

local disk_test = {
    BLOCK_SIZE = 64 * 1024,
    BYTES_PER_MB = 1024 * 1024,
    MIN_SEC = 0.000001, -- to never divide by zero
    count = 0,
}

--- Returns a new file name in `directory` for a disk test. The process ID keeps
--- copies of luatop that run at the same time from sharing a file.
function disk_test.build_path(directory)
    local pid = is_windows and kernel32.GetCurrentProcessId()
        or ffi.C.getpid()
    disk_test.count = disk_test.count + 1
    return string.format("%s/_luatop_disk_test_%d_%d.tmp",
        directory, tonumber(pid), disk_test.count)
end

--- Writes `block` to a new file `block_count` times. Returns the seconds taken,
--- or nil if the file cannot be created.
function disk_test.time_write(path, block, block_count)
    local start = monotonic_now()
    local file = io.open(path, "wb")
    if not file then
        return nil
    end
    for _ = 1, block_count do
        file:write(block)
    end
    file:flush()
    file:close()
    return math.max(disk_test.MIN_SEC, monotonic_now() - start)
end

--- Reads a file in blocks. Returns the number of bytes and the seconds taken.
function disk_test.time_read(path, block_size)
    local start = monotonic_now()
    local file = io.open(path, "rb")
    local byte_count = 0
    if file then
        for block in function() return file:read(block_size) end do
            byte_count = byte_count + #block
        end
        file:close()
    end
    return byte_count, math.max(disk_test.MIN_SEC, monotonic_now() - start)
end

--- Measures how fast a file in `target_dir` can be written and read.
function disk_test.measure(target_dir, test_size_mb)
    test_size_mb = test_size_mb or 1
    local path = disk_test.build_path(target_dir or ".")
    local block = string.rep("X", disk_test.BLOCK_SIZE)
    local block_count = math.max(
        1, math.floor(test_size_mb * disk_test.BYTES_PER_MB / #block)
    )
    local write_sec = disk_test.time_write(path, block, block_count)
    if not write_sec then
        return {
            error = "Failed to open temporary file for disk test",
            write_mbs = 0,
            read_mbs = 0,
        }
    end
    local read_bytes, read_sec = disk_test.time_read(path, #block)
    os.remove(path)
    local written_bytes = block_count * #block
    return {
        write_mbs = written_bytes / disk_test.BYTES_PER_MB / write_sec,
        read_mbs = read_bytes / disk_test.BYTES_PER_MB / read_sec,
        bytes_tested = written_bytes,
        test_size_mb = test_size_mb,
    }
end

-- =============================================================================
-- 9. Self-Test Mode (Headless CI / Automated Verification)
-- =============================================================================
local self_test = {}

--- Prints the result of a check that has passed.
function self_test.report(format, ...)
    print("  ✔ " .. string.format(format, ...))
end

--------------------------------------------------------------------------------
-- Data of this machine
--------------------------------------------------------------------------------

function self_test.check_system()
    local os_name = read_os_info() or "Unknown OS"
    local cpu_model = read_cpu_model() or "Unknown CPU"
    assert(
        type(os_name) == "string" and #os_name > 0,
        "OS name must be a non-empty string"
    )
    assert(
        type(cpu_model) == "string" and #cpu_model > 0,
        "CPU model must be a non-empty string"
    )
    self_test.report(
        "System Telemetry: OS='%s', CPU='%s'", os_name, cpu_model
    )
end

function self_test.check_cpu()
    local cores, cpu_pct = read_cpu_stats()
    assert(type(cores) == "table", "CPU cores should be a table")
    assert(cpu_pct >= 0 and cpu_pct <= 100, "CPU percent must be in [0, 100]")
    self_test.report(
        "CPU Telemetry: %d cores detected, usage: %.1f%%", #cores, cpu_pct
    )
end

function self_test.check_cpu_benchmark()
    local result = test_cpu_performance(0.05)
    assert(
        type(result) == "table" and result.mflops > 0,
        "CPU diagnostic test should return positive MFLOPS"
    )
    self_test.report("CPU Diagnostic Test: %.2f MFLOPS (tested over %.3fs)",
        result.mflops, result.duration_sec)
end

function self_test.check_memory()
    local mem = read_memory_stats()
    assert(mem.total_kb > 0, "Memory total should be > 0")
    assert(
        mem.used_pct >= 0 and mem.used_pct <= 100, "Memory percent in [0, 100]"
    )
    self_test.report("Memory Telemetry: Total=%s, Used=%s (%.1f%%)",
        format_bytes(mem.total_kb), format_bytes(mem.used_kb), mem.used_pct)
end

function self_test.check_network()
    local net = read_network_stats(monotonic_now())
    assert(type(net) == "table", "Network stats should be a table")
    assert(
        type(net.active_iface) == "string",
        "Active interface should be a string"
    )
    self_test.report("Network Telemetry: Active=%s, RX Total=%s",
        net.active_iface, format_bytes(math.floor(net.rx_total / 1024)))
end

function self_test.check_storage()
    local mounts = read_storage_stats(monotonic_now()).mounts
    assert(type(mounts) == "table", "Mounts should be a table")
    assert(#mounts > 0, "At least 1 filesystem mount must be discovered")
    self_test.report(
        "Storage Telemetry: %d mounted filesystems inspected", #mounts
    )
end

--- Writes and reads a file of 1 MB in the current directory.
function self_test.check_disk_benchmark()
    local result = disk_test.measure(".", 1)
    assert(
        type(result) == "table"
            and result.write_mbs > 0
            and result.read_mbs > 0,
        "Disk diagnostic test should measure read/write throughput"
    )
    self_test.report("Disk Diagnostic Test: Write=%.1f MB/s, Read=%.1f MB/s",
        result.write_mbs, result.read_mbs)
end

function self_test.check_gpu()
    local gpus = read_gpu_stats()
    assert(type(gpus) == "table", "GPUs should be a table")
    local gpu = gpus[1]
    if not gpu then
        self_test.report("GPU Telemetry: Headless/Integrated system "
            .. "(Zero-fork fallback active)")
        return
    end
    local memory = "Integrated (UMA)"
    if gpu.mem_used_kb then
        memory = render.format_memory_use(
            gpu.mem_used_kb, gpu.mem_total_kb, "/"
        )
    elseif not gpu.is_integrated then
        memory = format_bytes(gpu.mem_total_kb) .. " total, use unknown"
    end
    self_test.report(
        "GPU Telemetry: %d GPU(s) detected: %s (VRAM: %s, Core: %s%%%s)",
        #gpus, gpu.name, memory, tostring(gpu.util_pct or "N/A"),
        gpu.temp_c and string.format(", Temp: %d°C", gpu.temp_c) or ""
    )
end

function self_test.check_sensors()
    local temp_c, freq_ghz = read_cpu_sensors()
    if temp_c then
        self_test.report(
            "CPU Sensors: Package temp detected: %.1f°C", temp_c
        )
    end
    if freq_ghz then
        self_test.report(
            "CPU Scaling: Current frequency detected: %.2f GHz", freq_ghz
        )
    end
end

--------------------------------------------------------------------------------
-- Processes
--------------------------------------------------------------------------------

function self_test.assert_complete_process(process)
    assert(process.pid >= 0, "Process PID must be >= 0")
    assert(#process.comm > 0, "Process comm must not be empty")
    assert(
        type(process.username) == "string" and #process.username > 0,
        "Username must be resolved"
    )
    assert(
        type(process.io_read_bytes) == "number",
        "Process IO read bytes should be a number"
    )
    assert(
        type(process.io_write_bytes) == "number",
        "Process IO write bytes should be a number"
    )
    assert(
        type(process.elapsed_sec) == "number" and process.elapsed_sec >= 0,
        "Process elapsed_sec must be non-negative number"
    )
    assert(
        type(process.cpu_time_sec) == "number" and process.cpu_time_sec >= 0,
        "Process cpu_time_sec must be non-negative number"
    )
end

--- Returns the processes of this machine for the checks that need some.
function self_test.check_processes()
    local processes = read_process_table(
        read_memory_stats().total_kb, monotonic_now()
    )
    assert(
        #processes > 0, "Process table must contain at least 1 process"
    )
    local sample = processes[1]
    self_test.assert_complete_process(sample)
    self_test.report("Process Engine: %d processes parsed. Sample: "
        .. "PID %d (%s), User: %s, Elapsed: %s, Disk I/O: R=%s W=%s",
        #processes, sample.pid, sample.comm, sample.username,
        format_elapsed(sample.elapsed_sec),
        format_bytes(math.floor(sample.io_read_bytes / 1024)),
        format_bytes(math.floor(sample.io_write_bytes / 1024)))
    return processes
end

function self_test.check_folding(processes, tree)
    local parent
    for _, process in ipairs(tree) do
        if process.has_children and process.child_count > 0 then
            parent = process
            break
        end
    end
    if not parent then
        return
    end
    local folded_tree = process_tree.build(
        processes, "cpu", false, { [parent.pid] = true }
    )
    assert(
        #folded_tree < #tree,
        "Folded tree must have fewer visible nodes than expanded tree"
    )
    local folded
    for _, process in ipairs(folded_tree) do
        if process.pid == parent.pid then
            folded = process
            break
        end
    end
    assert(folded, "Folded parent node must be present in folded tree")
    assert(
        folded.is_collapsed == true, "Parent node must be marked is_collapsed"
    )
    assert(
        folded.total_sub_res >= folded.res_kb,
        "Subtree memory rollup must be >= own memory"
    )
    self_test.report("Tree Folding & Rollups: Folded PID %d (%s) "
        .. "reduced tree from %d to %d nodes",
        parent.pid, parent.comm, #tree, #folded_tree)
end

function self_test.check_tree(processes)
    local tree = process_tree.build(processes, "cpu", false)
    assert(#tree == #processes, "Tree must contain all processes")
    self_test.report("Process Tree Engine: Hierarchical tree built "
        .. "successfully with %d nodes", #tree)
    self_test.check_folding(processes, tree)
end

function self_test.check_smart_filter()
    local process = {
        pid = 9999, comm = "testworker", cmdline = "/usr/bin/testworker -d",
        username = "daemon", state = "S", cpu_pct = 12.5, res_kb = 64000,
        io_total_rate = 1024, elapsed_sec = 3600,
    }
    local cases = {
        { "u:daemon", true, "user match" },
        { "u:root", false, "user mismatch" },
        { "s:S", true, "state match" },
        { "cpu>10", true, "cpu> match" },
        { "cpu>20", false, "cpu> mismatch" },
        { "m>50M", true, "mem> match" },
        { "m>50MB", true, "mem> 2-letter unit match" },
        { "m<100mb", true, "mem< 2-letter unit match" },
        { "io>=1k", true, "io>= match" },
        { "io<0.5k", false, "io< mismatch" },
        { "io<2k", true, "io< match" },
        { "pid:9999", true, "exact pid match" },
        { "pid:999", false, "non-exact pid mismatch" },
        { "time>10m", true, "time> match" },
        { "time>2h", false, "time> mismatch" },
        { "elapsed<2h", true, "elapsed< match" },
        { "testworker", true, "text match" },
    }
    for _, case in ipairs(cases) do
        local query, expected, description = unpack(case)
        assert(
            smart_filter.match(process, query) == expected,
            "Smart filter " .. description
        )
    end
    assert(
        smart_filter.match({ pid = 1 }, "test") == false,
        "Smart filter safe on nil comm/cmdline"
    )
    self_test.report("Smart Filter Engine: Verified u:<user>, s:<state>, "
        .. "pid:<pid>, cpu>X, m>XM, io<>X, time>X, nil-safety, text queries")
end

function self_test.check_renice()
    assert(
        type(renice_process) == "function", "renice_process must be a function"
    )
    if is_windows then
        return
    end
    local nice = ffi.C.getpriority(0, 0)
    assert(type(nice) == "number", "getpriority must return a number")
    self_test.report("Process Renice Engine: Priority subsystem verified "
        .. "(Current PID nice: %d)", nice)
end

function self_test.check_signals(processes)
    assert(
        type(send_signal_to_process) == "function",
        "send_signal_to_process must be a function"
    )
    assert(type(kill_process) == "function", "kill_process must be a function")
    assert(
        type(terminate_process) == "function",
        "terminate_process must be a function"
    )
    assert(#SIGNALS == 6, "Must define 6 signals in SIGNALS table")
    -- No process group can have this number, in case the check for negative
    -- numbers ever breaks.
    local ok, err = send_signal_to_process(-0x7FFFFFFF, 9)
    assert(ok == false, "Sending signal to invalid PID must fail safely")
    assert(
        type(err) == "string" and #err > 0,
        "Error description must be returned on failure"
    )
    if is_windows then
        ok, err = send_signal_to_process(processes[1].pid, 19)
        assert(ok == false, "SIGSTOP must return false on Windows")
        assert(
            err:find("not supported", 1, true) ~= nil,
            "Unsupported signal must be reported on Windows"
        )
    end
    self_test.report("Signal Dispatcher Engine: Verified safe termination "
        .. "dispatch, error returns, and signal constraints")
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

function self_test.check_themes()
    for _, name in ipairs(theme_order) do
        assert(
            set_theme(name) == true,
            "Setting theme " .. name .. " should succeed"
        )
    end
    self_test.report(
        "Theme Engine: Verified all %d theme presets", #theme_order
    )
end

function self_test.check_formatters()
    assert(
        visual_len("\27[31mhello\27[0m") == 5, "visual_len should strip ANSI"
    )
    assert(
        truncate("hello world", 8) == "hello...",
        "truncate should truncate to max_w"
    )
    local cases = {
        { "format_elapsed", format_elapsed, 0, "00:00:00" },
        { "format_elapsed", format_elapsed, 125, "00:02:05" },
        { "format_elapsed", format_elapsed, 3665, "01:01:05" },
        { "format_elapsed", format_elapsed, 90060, " 1d 01:01" },
        { "format_cpu_time", format_cpu_time, 0, "00:00.00" },
        { "format_cpu_time", format_cpu_time, 12.34, "00:12.34" },
        { "format_time_plus", format_time_plus, 0, "  0:00.00" },
        { "format_time_plus", format_time_plus, 8.83, "  0:08.83" },
        { "format_time_plus", format_time_plus, 544.66, "  9:04.66" },
        { "format_time_plus", format_time_plus, 3665, "  1:01:05" },
    }
    for _, case in ipairs(cases) do
        local name, format_time, seconds, expected = unpack(case)
        assert(
            format_time(seconds) == expected,
            string.format("%s(%s)", name, seconds)
        )
    end
    self_test.report("Visual Utilities: visual_len, truncate, "
        .. "format_time_plus (TIME+), format_elapsed, and format_cpu_time "
        .. "verified")
end

function self_test.check_zoomed_panes()
    for pane = 1, 4 do
        local frame = render.format_zoomed_pane(pane, nil, 80, 24)
        assert(
            type(frame) == "string" and #frame > 0,
            "Zoomed frame must render for pane " .. pane
        )
        assert(
            frame:find("MAXIMIZED", 1, true) ~= nil,
            "Zoomed frame must include MAXIMIZED banner for pane " .. pane
        )
    end
    self_test.report("Proposal 1: Verified maximized zoomed pane frame "
        .. "generation for Panes 1-4")
end

function self_test.check_state_badges()
    for _, state in ipairs({ "R", "S", "D", "Z", "T", "t", "I", "?" }) do
        local badge, symbol, character = get_state_badge(state, false)
        local selected_badge = get_state_badge(state, true)
        assert(
            visual_len(badge) == 5,
            "Unselected state badge must be 5 visual columns for " .. state
        )
        assert(
            visual_len(selected_badge) == 5,
            "Selected state badge must be 5 visual columns for " .. state
        )
        assert(
            #symbol > 0 and #character > 0,
            "State badge must have symbol and character for " .. state
        )
    end
end

function self_test.build_category_processes()
    local function build(pid, comm, username, state, cpu_pct, io_total_rate)
        return {
            pid = pid, comm = comm, username = username,
            uid = username == "root" and 0 or 1000, state = state,
            cpu_pct = cpu_pct, io_total_rate = io_total_rate,
        }
    end
    local kernel_thread = build(2, "kthreadd", "root", "S", 0, 0)
    kernel_thread.ppid = 2
    return {
        build(1, "systemd", "root", "S", 0, 0),
        kernel_thread,
        build(500, "my_app", "alice", "R", 15, 0),
        build(501, "my_io", "alice", "S", 0, 5000),
        build(999, "defunct", "alice", "Z", 0, 0),
    }
end

function self_test.check_categories()
    local counts = count_process_categories(
        self_test.build_category_processes(), "alice"
    )
    assert(counts.all == 5, "Category all count")
    assert(counts.user == 3, "Category user count (alice procs)")
    assert(counts.system == 2, "Category system count (root procs)")
    assert(
        counts.active == 2, "Category active count (my_app running + my_io I/O)"
    )
    assert(counts.zombies == 1, "Category zombies count")

    local tabs = render_category_pills(PROCESS_CATEGORIES, 2, counts, 80)
    assert(
        tabs:find("▶%[User: 3%]◀") ~= nil, "Active user pill highlighted"
    )
    assert(tabs:find("%[Zombies: 1%]") ~= nil, "Zombies count present")
    assert(
        get_category_tab_at_x(5, PROCESS_CATEGORIES, counts, 1) == 1,
        "Hit test category 1 (All)"
    )
    self_test.report("Proposal 4: Verified state badges, category filters, "
        .. "counts, and pill hit-testing")
end

--- Draws the diagnostic dialog at several sizes.
function self_test.check_diagnostic_dialog(process)
    local sizes = {
        { w = 80, h = 24 }, { w = 120, h = 40 }, { w = 60, h = 14 }
    }
    for _, size in ipairs(sizes) do
        local frame = render_diagnostic_modal_frame(
            process, nil, 1, size.w, size.h
        )
        assert(
            type(frame) == "string" and #frame > 0,
            "Diagnostic modal frame must render for " .. size.w .. "x" .. size.h
        )
        assert(
            frame:find("Diagnostic Runner", 1, true) ~= nil,
            "Modal must contain title banner"
        )
        assert(
            frame:find("Command:", 1, true) ~= nil,
            "Modal must contain Command field"
        )
        assert(
            frame:find("Preview:", 1, true) ~= nil,
            "Modal must contain Preview field"
        )
    end
end

function self_test.check_diagnostics()
    local process = { pid = 12345, comm = "my_daemon", username = "alice" }
    local command = expand_diagnostic_cmd(
        "lsof -p %p | grep %c --user=%u 100%%", process
    )
    assert(
        command == "lsof -p 12345 | grep my_daemon --user=alice 100%",
        "Macro replacement failed: " .. tostring(command)
    )
    local presets = get_diagnostic_presets()
    assert(#presets == 5, "Must have exactly 5 diagnostic presets")
    for _, preset in ipairs(presets) do
        assert(
            preset.key and preset.name and preset.cmd and preset.desc,
            "Preset metadata missing"
        )
    end
    self_test.check_diagnostic_dialog(process)
    self_test.report("Proposal 3: Verified diagnostic macro expansion, "
        .. "presets, and decoupled modal rendering")
end

--------------------------------------------------------------------------------
-- All checks
--------------------------------------------------------------------------------

--- Runs all checks. Returns true, or raises the first failure.
function self_test.run()
    print("=== Running luatop.lua Headless Self-Test ===")
    self_test.check_system()
    self_test.check_cpu()
    self_test.check_cpu_benchmark()
    self_test.check_memory()
    self_test.check_network()
    self_test.check_storage()
    self_test.check_disk_benchmark()
    self_test.check_gpu()
    local processes = self_test.check_processes()
    self_test.check_tree(processes)
    self_test.check_sensors()
    self_test.check_themes()
    self_test.check_formatters()
    self_test.check_smart_filter()
    self_test.check_renice()
    self_test.check_signals(processes)
    self_test.check_zoomed_panes()
    self_test.check_state_badges()
    self_test.check_categories()
    self_test.check_diagnostics()
    print("\n\27[1;32mALL SELF-TEST CHECKS PASSED SUCCESSFULLY!\27[0m")
    return true
end

-- =============================================================================
-- 10. Module Export & CLI Entry Point
-- =============================================================================
local M = {
    version                       = VERSION,
    read_os_info                  = read_os_info,
    read_cpu_model                = read_cpu_model,
    read_cpu_stats                = read_cpu_stats,
    read_cpu_sensors              = read_cpu_sensors,
    test_cpu_performance          = test_cpu_performance,
    test_disk_performance         = disk_test.measure,
    build_disk_test_path          = disk_test.build_path,
    read_memory_stats             = read_memory_stats,
    read_network_stats            = read_network_stats,
    build_network_stats           = build_network_stats,
    build_zoomed_memory_rows      = render.build_zoomed_memory_rows,
    build_device_rows             = render.build_device_rows,
    clean_cpu_names               = session.clean_cpu_names,
    draw_header                   = render.draw_header,
    draw_cpu_pane                 = render.draw_cpu_pane,
    draw_memory_pane              = render.draw_memory_pane,
    windows                       = windows,
    read_storage_stats            = read_storage_stats,
    read_gpu_stats                = read_gpu_stats,
    read_process_table            = read_process_table,
    build_process_tree            = process_tree.build,
    match_smart_filter            = smart_filter.match,
    make_process_comparator       = make_process_comparator,
    process_sort_mode_at_x        = process_sort_mode_at_x,
    renice_process                = renice_process,
    send_signal_to_process        = send_signal_to_process,
    kill_process                  = kill_process,
    terminate_process             = terminate_process,
    SIGNALS                       = SIGNALS,
    resolve_username              = resolve_username,
    sanitize_process_text         = sanitize_process_text,
    set_theme                     = set_theme,
    cycle_theme                   = cycle_theme,
    get_themes                    = function() return THEMES end,
    format_bytes                  = format_bytes,
    format_rate                   = format_rate,
    format_cpu_percent            = format_cpu_percent,
    format_elapsed                = format_elapsed,
    format_cpu_time               = format_cpu_time,
    format_time_plus              = format_time_plus,
    visual_len                    = visual_len,
    truncate                      = truncate,
    make_meter_bar                = make_meter_bar,
    render_zoomed_pane_frame      = render.format_zoomed_pane,
    get_state_badge               = get_state_badge,
    PROCESS_CATEGORIES            = PROCESS_CATEGORIES,
    matches_process_category      = matches_process_category,
    count_process_categories      = count_process_categories,
    render_category_pills         = render_category_pills,
    get_category_tab_at_x         = get_category_tab_at_x,
    expand_diagnostic_cmd         = expand_diagnostic_cmd,
    parse_bytes_or_num            = smart_filter.parse_bytes,
    parse_cli_args                = parse_cli_args,
    monotonic_now                 = monotonic_now,
    get_diagnostic_presets        = get_diagnostic_presets,
    render_diagnostic_modal_frame = render_diagnostic_modal_frame,
    place_modal                   = place_modal,
    fit_modal_rows                = fit_modal_rows,
    render_modal_frame            = render_modal_frame,
    build_inspector_modal         = build_inspector_modal,
    follow_process                = follow_process,
    parse_command_line            = parse_command_line,
    split_windows_arguments       = split_windows_arguments,
    wrap_text                     = wrap_text,
    format_tree_command           = format_tree_command,
    build_signal_modal            = build_signal_modal,
    build_renice_modal            = build_renice_modal,
    build_help_modal              = build_help_modal,
    suspend_raw_mode              = suspend_raw_mode,
    resume_raw_mode               = resume_raw_mode,
    read_key                      = read_key,
    read_console_key              = read_console_key,
    main                          = main,
    run_protected                 = run_protected,
    gather_snapshot               = gather_snapshot,
    run_self_test                 = self_test.run,
}

local is_entry_point = false
if arg and arg[0] then
    local script_name = arg[0]:match("([^/\\]+)$")
    if script_name
        and (
            script_name == "luatop.lua"
                or script_name == "luatop"
                or script_name == "btop_lite.lua"
                or script_name == "btop_lite"
        ) then
        is_entry_point = true
    end
end

if is_entry_point then
    for _, a in ipairs(arg or {}) do
        if a == "--test" then
            local ok = self_test.run()
            os.exit(ok and 0 or 1)
        end
    end
    os.exit(run_protected(arg))
end

return M
