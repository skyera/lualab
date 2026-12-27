#!/usr/bin/env luajit
-- =============================================================================
-- tests/test_lumina_regressions.lua
-- Regression tests for lumina.lua. They call the real module, or run the real
-- program with piped keys, and work on files in a temporary directory.
-- Run from the repository root. "1/2" and "2/2" as the argument each run half
-- of the tests, so that two processes can share the work.
-- =============================================================================

package.path = "./?.lua;" .. package.path

local ffi = require("ffi")
local lumina = require("lumina")

local IS_WINDOWS = ffi.os == "Windows"
local GENERIC_WRITE = 0x40000000
local CREATE_NEW = 1

if IS_WINDOWS then
    ffi.cdef[[
        void *CreateFileW(
            const uint16_t *name, uint32_t access, uint32_t share,
            void *security, uint32_t disposition, uint32_t flags,
            void *template_file);
        int CloseHandle(void *handle);
    ]]
end

-- =============================================================================
-- Helpers
-- =============================================================================

local function make_temp_dir()
    local path = os.tmpname()
    os.remove(path)
    if IS_WINDOWS and not path:match("^%a:") then
        path = os.getenv("TEMP") .. path
    end
    path = path:gsub("\\", "/"):gsub("%.$", "") .. "_lumina"
    assert(os.execute('mkdir "' .. path .. '"') == 0, "mkdir " .. path)
    return path
end

local function remove_temp_dir(path)
    assert(path:match("_lumina$"), "not a test directory: " .. path)
    if IS_WINDOWS then
        os.execute('rmdir /S /Q "' .. path:gsub("/", "\\") .. '"')
    else
        os.execute('rm -rf "' .. path .. '"')
    end
end

local function write_file(path, content)
    local file = assert(io.open(path, "wb"))
    file:write(content)
    file:close()
end

local function read_file(path)
    local file = io.open(path, "rb")
    if not file then
        return nil
    end
    local content = file:read("*a")
    file:close()
    return content
end

local function assert_equal(actual, expected, label)
    if actual ~= expected then
        error(string.format(
            "%s: expected %q, got %q",
            label, tostring(expected), tostring(actual)
        ), 2)
    end
end

--- Run lumina on `path` with `keys` as its piped input.
--- Returns everything it wrote.
local function run_app(path, keys)
    local key_path = os.tmpname()
    write_file(key_path, keys)
    local command = string.format(
        'luajit lumina.lua "%s" < "%s" 2>&1', path, key_path
    )
    local pipe = assert(io.popen(command, IS_WINDOWS and "rb" or "r"))
    local output = pipe:read("*a")
    pipe:close()
    os.remove(key_path)
    return output
end

local WAIT_SECONDS = 3

--- Start lumina on `path` so that a test can act while it runs.
--- `type_keys(keys)` types, `wait_for(text)` waits until it was drawn, and
--- `close()` ends the program.
local function start_app(path)
    local output_path = os.tmpname()
    local pipe = assert(io.popen(string.format(
        'luajit lumina.lua "%s" > "%s" 2>&1', path, output_path
    ), "w"))
    local app = {}
    function app.type_keys(keys)
        pipe:write(keys)
        pipe:flush()
    end
    function app.wait_for(text)
        local deadline = os.time() + WAIT_SECONDS
        repeat
            local output = read_file(output_path) or ""
            if output:find(text, 1, true) then
                return
            end
        until os.time() > deadline
        error("never drawn: " .. text, 2)
    end
    function app.close()
        pipe:close()
        os.remove(output_path)
    end
    return app
end

-- Types each argument after the directory as one burst, with a pause between
-- them, and prints what the program wrote. "<TERM>" sends that signal.
local PTY_SCRIPT = [=[
import os, pty, select, struct, fcntl, sys, termios, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("luajit", ["luajit", "lumina.lua", sys.argv[1]])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
output = b""
def collect(seconds):
    global output
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try:
                output += os.read(fd, 65536)
            except OSError:
                return
collect(0.4)
for burst in sys.argv[2:]:
    try:
        if burst == "<TERM>":
            os.kill(pid, 15)
        else:
            os.write(fd, burst.encode())
    except OSError:
        break
    collect(0.3)
try:
    os.kill(pid, 9)
except OSError:
    pass
sys.stdout.buffer.write(output)
]=]

--- Run lumina in a pseudo-terminal and type `bursts` (POSIX only).
--- Returns everything it wrote.
local function run_in_terminal(path, bursts)
    local script_path = os.tmpname()
    write_file(script_path, PTY_SCRIPT)
    local command = { "python3", script_path, "'" .. path .. "'" }
    for _, burst in ipairs(bursts) do
        table.insert(command, "'" .. burst .. "'")
    end
    local pipe = assert(io.popen(table.concat(command, " ") .. " 2>&1"))
    local output = pipe:read("*a")
    pipe:close()
    os.remove(script_path)
    return output
end

local function make_dir(path)
    if IS_WINDOWS then
        path = path:gsub("/", "\\")
    end
    assert(os.execute('mkdir "' .. path .. '"') == 0, "mkdir " .. path)
end

local SHOWN_OUTPUT_LENGTH = 300

local function assert_contains(text, expected)
    if not text:find(expected, 1, true) then
        error(string.format(
            "missing in the output: %s\n%d bytes of output, ending in: %q",
            expected, #text, text:sub(-SHOWN_OUTPUT_LENGTH)
        ), 2)
    end
end

local function assert_lacks(text, unexpected)
    if text:find(unexpected, 1, true) then
        error("unexpected in the output: " .. unexpected, 2)
    end
end

--- Create `dir`/<name> on Windows, with the name given as UTF-16 codes.
--- Nobody else can open or delete the file until the returned handle is
--- closed.
local function create_locked_file(dir, name_codes)
    local prefix = dir .. "/"
    local wide = ffi.new("uint16_t[?]", #prefix + #name_codes + 1)
    for index = 1, #prefix do
        wide[index - 1] = prefix:byte(index)
    end
    for index, code in ipairs(name_codes) do
        wide[#prefix + index - 1] = code
    end
    local handle = ffi.C.CreateFileW(
        wide, GENERIC_WRITE, 0, nil, CREATE_NEW, 0, nil
    )
    assert(handle ~= ffi.cast("void *", -1), "CreateFileW failed")
    return handle
end

--- Create a file whose name has no form in the ANSI codepage.
local function write_cjk_named_file(dir)
    local name_codes = { 0x4E2D, 0x6587, 0x2E, 0x74, 0x78, 0x74 }
    ffi.C.CloseHandle(create_locked_file(dir, name_codes))
end

-- =============================================================================
-- Tests
-- =============================================================================

local tests = {}

local function test(name, body)
    table.insert(tests, { name = name, body = body })
end

local function find_unnameable_entry(dir)
    for _, entry in ipairs(lumina.read_dir_entries(dir, true)) do
        if entry.name:find("?", 1, true) then
            return entry
        end
    end
    return nil
end

if IS_WINDOWS then
    test("file operations never use ? as a wildcard", function(dir)
        write_cjk_named_file(dir)
        write_file(dir .. "/ab.txt", "ab")
        local entry = find_unnameable_entry(dir)
        if not entry then
            print("       skipped: this codepage can show the name")
            return
        end
        local target = dir .. "/target"
        assert(not lumina.copy_file_or_dir(entry.path, target), "copy")
        assert(not lumina.move_file_or_dir(entry.path, target), "move")
        local deleted, err = lumina.delete_file_or_dir(entry.path, false)
        assert_equal(read_file(dir .. "/ab.txt"), "ab", "other file")
        assert_equal(read_file(target), nil, "copy or move target")
        assert(not deleted, "delete must report a failure")
        assert(err and err:find("cannot name"), "the reason is given")
    end)
end

if not IS_WINDOWS then
    test("an image preview does not run commands in the name", function(dir)
        local marker = "lumina_injected"
        write_file(dir .. "/a$(touch " .. marker .. ").png", "x")
        local entry = lumina.read_dir_entries(dir, true)[1]
        lumina.generate_preview(entry, 10, 40, false, false)
        local injected = read_file(marker) ~= nil
        os.remove(marker)
        assert(not injected, "the command in the file name ran")
    end)
end

test("an image with spaces and an apostrophe has a preview", function(dir)
    local path = dir .. "/it's a $HOME.ppm"
    write_file(path, "P6\n2 2\n255\n" .. ("\255\0\0"):rep(4))
    local entry = lumina.read_dir_entries(dir, true)[1]
    local lines = lumina.generate_preview(entry, 10, 40, false, false)
    assert(lines[1]:find("▄", 1, true), "no image drawn: " .. lines[1])
end)

test("move and copy refuse to replace a file", function(dir)
    write_file(dir .. "/new", "new")
    write_file(dir .. "/old", "old")
    for _, name in ipairs({ "move_file_or_dir", "copy_file_or_dir" }) do
        local done, err = lumina[name](dir .. "/new", dir .. "/old")
        assert(not done, name .. " must fail")
        assert(err and err:find("already exists"), name .. " gives a reason")
        assert_equal(read_file(dir .. "/old"), "old", "target of " .. name)
        assert_equal(read_file(dir .. "/new"), "new", "source of " .. name)
    end
end)

test("move and copy still work for a free name", function(dir)
    write_file(dir .. "/a", "text")
    make_dir(dir .. "/tree")
    write_file(dir .. "/tree/leaf", "leaf")
    assert(lumina.copy_file_or_dir(dir .. "/a", dir .. "/b"))
    assert(lumina.move_file_or_dir(dir .. "/a", dir .. "/c"))
    assert(lumina.copy_file_or_dir(dir .. "/tree", dir .. "/copy"))
    assert_equal(read_file(dir .. "/a"), nil, "moved source")
    assert_equal(read_file(dir .. "/b"), "text", "copy")
    assert_equal(read_file(dir .. "/c"), "text", "moved file")
    assert_equal(read_file(dir .. "/copy/leaf"), "leaf", "copied tree")
end)

test("a rename can change only the case", function(dir)
    write_file(dir .. "/readme", "text")
    assert(lumina.move_file_or_dir(dir .. "/readme", dir .. "/README"))
    assert_equal(lumina.read_dir_entries(dir, true)[1].name, "README", "name")
end)

test("rename in the app keeps an existing file", function(dir)
    write_file(dir .. "/a", "first")
    write_file(dir .. "/ab", "second")
    run_app(dir .. "/a", "Rb\nq")
    assert_equal(read_file(dir .. "/ab"), "second", "existing file")
    assert_equal(read_file(dir .. "/a"), "first", "renamed file")
end)

test("a failed rename says so", function(dir)
    write_file(dir .. "/a", "first")
    write_file(dir .. "/ab", "second")
    local output = run_app(dir .. "/a", "Rb\nq")
    assert_contains(output, "Rename failed: already exists")
    assert_lacks(output, "Renamed to")
end)

test("a successful rename says so", function(dir)
    write_file(dir .. "/a", "text")
    assert_contains(run_app(dir .. "/a", "Rb\nq"), "Renamed to 'ab'")
    assert_equal(read_file(dir .. "/ab"), "text", "renamed file")
end)

test("a failed create says so", function(dir)
    write_file(dir .. "/a", "text")
    local output = run_app(dir, "amissing/x\nq")
    assert_contains(output, "Create failed: ")
    assert_lacks(output, "Created")
    assert_contains(run_app(dir, "aa\nq"), "Create failed: already exists")
    assert_contains(run_app(dir, "aa/\nq"), "Create failed: already exists")
    assert_equal(read_file(dir .. "/a"), "text", "existing file")
end)

test("create makes files and folders", function(dir)
    local output = run_app(dir, "afile\nanew dir/\nq")
    assert_contains(output, "Created file 'file'")
    assert_contains(output, "Created folder 'new dir'")
    assert_equal(read_file(dir .. "/file"), "", "new file")
    write_file(dir .. "/new dir/x", "")
end)

test("a failed cut and paste keeps the item on the clipboard", function(dir)
    make_dir(dir .. "/sub")
    write_file(dir .. "/a", "mine")
    write_file(dir .. "/sub/a", "theirs")
    local output = run_app(dir .. "/a", "dklpjq")
    assert_contains(output, "Pasted 0, 1 failed: already exists")
    local after_failure = output:match("1 failed.*$")
    assert_contains(after_failure, "[CUT 1]")
    assert_equal(read_file(dir .. "/a"), "mine", "cut file")
    assert_equal(read_file(dir .. "/sub/a"), "theirs", "existing file")
end)

test("cut and paste moves a file and empties the clipboard", function(dir)
    make_dir(dir .. "/sub")
    write_file(dir .. "/a", "mine")
    local output = run_app(dir .. "/a", "dklpjq")
    assert_contains(output, "Pasted 1 item(s)")
    assert_lacks(output:match("Pasted 1.*$"), "[CUT")
    assert_equal(read_file(dir .. "/sub/a"), "mine", "moved file")
    assert_equal(read_file(dir .. "/a"), nil, "old place")
end)

if IS_WINDOWS then
    test("deleting a locked file is a failure", function(dir)
        local handle = create_locked_file(dir, { ("x"):byte() })
        local deleted, err = lumina.delete_file_or_dir(dir .. "/x", false)
        local output = run_app(dir, "Dyq")
        ffi.C.CloseHandle(handle)
        assert_equal(deleted, false, "result")
        assert(err and err:find("could not delete"), "no reason given")
        assert_contains(output, "Failed to delete 1 item(s): could not delete")
        assert_equal(read_file(dir .. "/x"), "", "the file")
    end)

    test("a read-only file can be deleted", function(dir)
        write_file(dir .. "/x", "text")
        os.execute('attrib +R "' .. dir:gsub("/", "\\") .. '\\x"')
        assert(lumina.delete_file_or_dir(dir .. "/x", false))
        assert_equal(read_file(dir .. "/x"), nil, "the file")
    end)
elseif os.getenv("USER") ~= "root" then
    test("deleting a protected file is a failure", function(dir)
        local locked_dir = dir .. "/locked"
        make_dir(locked_dir)
        write_file(locked_dir .. "/x", "text")
        os.execute(string.format(
            "chmod 000 '%s/x'; chmod 555 '%s'", locked_dir, locked_dir
        ))
        local deleted, err = lumina.delete_file_or_dir(
            locked_dir .. "/x", false
        )
        os.execute("chmod 755 '" .. locked_dir .. "'")
        assert_equal(deleted, false, "result")
        assert(err and err:find("Permission denied"), "no reason given")
    end)
end

test("files and full directories can be deleted", function(dir)
    write_file(dir .. "/x", "text")
    make_dir(dir .. "/tree")
    write_file(dir .. "/tree/leaf", "leaf")
    assert(lumina.delete_file_or_dir(dir .. "/x", false))
    assert(lumina.delete_file_or_dir(dir .. "/tree", true))
    assert_equal(#lumina.read_dir_entries(dir, true), 0, "entries left")
    assert(not lumina.delete_file_or_dir(dir .. "/x", false), "missing file")
end)

if not IS_WINDOWS then
    test("typing a non-ASCII letter does not crash", function(dir)
        local output = run_in_terminal(dir, { "é", "q" })
        assert_lacks(output, "Lumina error")
        assert_contains(output, "Exited Lumina")
    end)
end

test("terminal bytes are split into keys", function()
    local function decode_all(bytes)
        local keys = {}
        while #bytes > 0 do
            local key, length = lumina.decode_posix_key(bytes)
            table.insert(keys, key or "(none)")
            bytes = bytes:sub(length + 1)
        end
        return table.concat(keys, " ")
    end
    assert_equal(decode_all("jk G"), "j k SPACE G", "plain keys")
    assert_equal(decode_all("\27[A\27[B\27[5~x"), "UP DOWN PAGE_UP x", "arrows")
    assert_equal(decode_all("\27[1~\27[4~"), "HOME END", "numbered keys")
    assert_equal(decode_all("\27[3~q"), "(none) q", "unknown key")
    assert_equal(decode_all("\27"), "ESC", "Escape alone")
    assert_equal(decode_all("\27q"), "ESC q", "Escape and a key")
    assert_equal(decode_all("é\r\127\t"), "é ENTER BACKSPACE TAB", "others")
    assert_equal(decode_all("\195"), "\195", "cut off letter")
end)

if not IS_WINDOWS then
    test("a fast burst of keys is typed completely", function(dir)
        local name = "long name with 40 or so characters.txt"
        run_in_terminal(dir, { "a", name .. "\r" })
        assert_equal(read_file(dir .. "/" .. name), "", "created file")
    end)

    test("the Delete key does not quit", function(dir)
        local output = run_in_terminal(dir, { "\27[3~" })
        assert_lacks(output, "Exited Lumina")
    end)
end

local UNSAFE_TEXT = "x\27]0;TITLE\7y\27[2Jz\27[5;5Hw\8\194\155v"

test("text on screen keeps colors but no other control codes", function()
    assert_equal(
        lumina.remove_control_codes("\27[1;31mred\27[0m" .. UNSAFE_TEXT),
        "\27[1;31mred\27[0mx]0;TITLEy[2Jz[5;5Hwv", "cleaned text"
    )
    assert_equal(lumina.remove_control_codes("é 中 ⚡"), "é 中 ⚡", "UTF-8")
end)

test("a text preview cannot control the terminal", function(dir)
    write_file(dir .. "/x.md", UNSAFE_TEXT)
    local output = run_app(dir, "zq")
    assert_contains(output, "TITLEy[2Jz")
    assert_lacks(output, "\27]0;")
    assert_lacks(output, "z\27[5;5H")
end)

if not IS_WINDOWS then
    test("a file name cannot control the terminal", function(dir)
        write_file(dir .. "/a\27]0;TITLE\7", "text")
        local output = run_app(dir, "z/x\nzyDnq")
        assert_contains(output, "TITLE")
        assert_lacks(output, "\27]0;")
    end)
end

-- Each of these leaves a dialog or mode open when the input ends.
local UNFINISHED_KEYS = { ":", "axyz", "R", "D", "/a", "z/a", "s", "m", "?" }

test("the program ends when piped input ends", function(dir)
    write_file(dir .. "/a", "text")
    for _, keys in ipairs(UNFINISHED_KEYS) do
        assert_contains(run_app(dir, keys), "Exited Lumina")
    end
    assert_equal(read_file(dir .. "/a"), "text", "the file")
end)

test("piped Escape, Backspace and Tab have their meaning", function(dir)
    write_file(dir .. "/a", "text")
    local output = run_app(dir, "Rxy\127\8b\nabad\27\tq")
    assert_contains(output, "Renamed to 'ab'")
    assert_lacks(output, "Created")
    assert_contains(output, "Already at newest directory")
    assert_equal(read_file(dir .. "/ab"), "text", "renamed file")
end)

--- Find in the last frame of `output` which of two names comes first.
local function is_listed_before(output, first, second)
    local last_frame = output:match(".*\27%[%?2026h(.*)$")
    return assert(last_frame:find(first, 1, true), "missing " .. first)
        < assert(last_frame:find(second, 1, true), "missing " .. second)
end

test("the parent directory keeps the sort order", function(dir)
    make_dir(dir .. "/sub")
    write_file(dir .. "/a_small", "x")
    write_file(dir .. "/z_big", ("x"):rep(5000))
    local output = run_app(dir .. "/sub", "ssh")
    assert_contains(output, "Size ↓")
    assert(is_listed_before(output, "z_big", "a_small"), "not by size")
end)

--- Return the directory shown in the header of the last frame.
local function get_last_directory(output)
    local last_frame = output:match(".*\27%[%?2026h(.*)$")
    local header = last_frame:match("^[^\n]*"):gsub("\27%[[%d;]*%a", "")
    return assert(header:match("│ (.-) %(%d+ items%)"), header)
end

test("g only acts together with the next key", function(dir)
    local start_dir = dir .. "/start"
    make_dir(start_dir)
    make_dir(start_dir .. "/a")
    make_dir(start_dir .. "/b")
    local function get_end_name(keys)
        return get_last_directory(run_app(start_dir, keys)):match("[^/\\]+$")
    end
    local dir_name = dir:match("[^/]+$")
    assert_equal(get_end_name("gh"), "start", "gh in the start directory")
    assert_equal(get_end_name("lgh"), "start", "gh below it")
    assert_equal(get_end_name("gjh"), dir_name, "g, j, h")
    assert_equal(get_end_name("ggh"), dir_name, "gg, h")
    assert_contains(run_app(start_dir, "gjs"), "SORT BY:")
end)

test("refresh reads a changed file of the same size again", function(dir)
    write_file(dir .. "/x.txt", "old_text")
    local app = start_app(dir)
    app.wait_for("old_text")
    write_file(dir .. "/x.txt", "new_text")
    app.type_keys("r")
    local drawn, err = pcall(app.wait_for, "new_text")
    app.close()
    assert(drawn, err)
end)

test("refresh measures directories again", function(dir)
    make_dir(dir .. "/sub")
    write_file(dir .. "/sub/x", ("x"):rep(100))
    local app = start_app(dir)
    app.type_keys("U")
    app.wait_for("DISK USAGE: 100 B")
    write_file(dir .. "/sub/x", ("x"):rep(300))
    app.type_keys("r")
    local drawn, err = pcall(app.wait_for, "DISK USAGE: 300 B")
    app.close()
    assert(drawn, err)
end)

test("a directory size includes every level", function(dir)
    local deep_dir = dir .. "/tree" .. ("/n"):rep(20)
    if IS_WINDOWS then
        make_dir(deep_dir)
    else
        assert(os.execute("mkdir -p '" .. deep_dir .. "'") == 0)
    end
    write_file(deep_dir .. "/x", ("x"):rep(5000))
    write_file(dir .. "/tree/y", ("y"):rep(10))
    assert_equal(lumina.calculate_dir_size(dir .. "/tree"), 5010, "size")
end)

test("a directory size does not follow links", function(dir)
    make_dir(dir .. "/tree")
    write_file(dir .. "/tree/x", ("x"):rep(10))
    local command = "ln -s .. '" .. dir .. "/tree/up'"
    if IS_WINDOWS then
        local tree = dir:gsub("/", "\\") .. "\\tree"
        command = string.format('mklink /J "%s\\up" "%s" >nul', tree, tree)
    end
    assert(os.execute(command) == 0, "create link")
    write_file(dir .. "/outside", ("x"):rep(700))
    assert_equal(lumina.calculate_dir_size(dir .. "/tree"), 10, "size")
end)

test("the disk usage mode shows what it is measuring", function(dir)
    make_dir(dir .. "/sub")
    assert_contains(run_app(dir, "Uq"), "Measuring sub (1/1)")
end)

test("tar lists are read in every known format", function()
    local lines = {
        "-rw-r--r-- me/us     5 2026-12-26 17:25 h t.txt",
        "-rw-r--r--  0 me     us          5 Dec 26 17:25 h t.txt",
        "-rw-r--r--  0 1000   1000        5 Dec 26 17:25 h t.txt",
        "-rw-r--r--  0 1000   1000        5 26 Dec  2025 h t.txt",
        "-rw-rw-rw-  0 0      0           5 Dec  6  2025 h t.txt",
    }
    for _, line in ipairs(lines) do
        local entry = lumina.parse_tar_line(line)
        assert_equal(entry.name, "h t.txt", line)
        assert_equal(entry.size, 5, line)
        assert_equal(entry.is_dir, false, line)
    end
    local folder = lumina.parse_tar_line(
        "drwxr-xr-x  0 me us 0 Dec 26 17:25 sub/"
    )
    assert_equal(folder.name, "sub/", "folder name")
    assert_equal(folder.is_dir, true, "folder")
end)

test("a tar archive lists its files with sizes", function(dir)
    write_file(dir .. "/h.txt", "hello")
    local tar = IS_WINDOWS and "%SystemRoot%\\System32\\tar.exe" or "tar"
    for option, name in pairs({ ["-cf"] = "x.tar", ["-czf"] = "x.tgz" }) do
        local archive = dir .. "/" .. name
        assert(os.execute(string.format(
            '%s %s "%s" -C "%s" h.txt', tar, option, archive, dir
        )) == 0, "create archive")
        local info = assert(lumina.parse_tar_directory(archive), name)
        assert_equal(info.count, 1, name .. " entries")
        assert_equal(info.entries[1].name, "h.txt", name .. " entry")
        assert_equal(info.total_uncompressed, 5, name .. " size")
    end
end)

if IS_WINDOWS then
    test("a quoted drive root stays one argument", function(dir)
        write_file(dir .. "/args.lua", 'print(arg[1] .. "|" .. arg[2])')
        local command = lumina.expand_command_macros(
            'luajit "' .. dir .. '/args.lua" %d next', nil, nil, "D:\\"
        )
        local pipe = assert(io.popen(command))
        local output = pipe:read("*l")
        pipe:close()
        assert_equal(output, "D:\\|next", "arguments")
    end)
end

--- Run lumina with the text `arguments`, which it should not accept.
--- Returns its exit code and its error output.
local function run_with_arguments(arguments)
    local error_path = os.tmpname()
    local status = os.execute(string.format(
        'luajit lumina.lua %s < "%s" > "%s" 2> "%s"', arguments,
        IS_WINDOWS and "nul" or "/dev/null",
        IS_WINDOWS and "nul" or "/dev/null", error_path
    ))
    local errors = read_file(error_path)
    os.remove(error_path)
    if not IS_WINDOWS then
        status = status / 256
    end
    return status, errors
end

test("wrong arguments are reported", function(dir)
    local expected_errors = {
        ['"' .. dir .. '/missing"'] = "path not found: " .. dir .. "/missing",
        ["--theme nope"] = "unknown theme: nope",
        ["--theme"] = "--theme needs a value",
        ["--bogus"] = "unknown option: --bogus",
        ["--max-preview-lines=many"] = "not a positive number: many",
        ["--max-preview-lines 0"] = "not a positive number: 0",
    }
    for arguments, expected in pairs(expected_errors) do
        local status, errors = run_with_arguments(arguments)
        assert_equal(status, 1, "exit code of " .. arguments)
        assert_contains(errors, expected)
        assert_lacks(errors, "traceback")
    end
    assert_contains(select(2, run_with_arguments("--theme x")), "gruvbox")
end)

test("correct arguments are accepted", function(dir)
    for _, arguments in ipairs({
        "--theme nord", "--theme=nord --max-preview-lines=50",
        "--max-preview-lines 50 --theme nord",
    }) do
        local status, errors = run_with_arguments(
            arguments .. ' "' .. dir .. '"'
        )
        assert_equal(status, 0, "exit code of " .. arguments)
        assert_equal(errors, "", "errors of " .. arguments)
    end
    assert_equal(run_with_arguments("--help"), 0, "exit code of --help")
end)

if IS_WINDOWS then
    test("the console gets its codepage back", function(dir)
        local script_path = dir .. "/codepage.lua"
        write_file(script_path, string.format([[
            package.path = "./?.lua;" .. package.path
            local ffi = require("ffi")
            local lumina = require("lumina")
            ffi.C.SetConsoleOutputCP(437)
            local is_raw = lumina.enable_raw_mode()
            local inside = ffi.C.GetConsoleOutputCP()
            lumina.disable_raw_mode()
            local file = io.open(%q, "w")
            file:write(tostring(is_raw), " ", tonumber(inside), " ",
                tonumber(ffi.C.GetConsoleOutputCP()))
            file:close()
        ]], dir .. "/result"))
        -- Piped tests have no console, so give this one its own.
        assert(os.execute(string.format(
            "powershell -NoProfile -Command \"Start-Process luajit '%s'"
                .. " -WindowStyle Hidden -Wait\"", script_path
        )) == 0, "start a console")
        assert_equal(read_file(dir .. "/result"), "true 65001 437", "codepages")
    end)
else
    test("a termination signal restores the terminal", function(dir)
        for _, keys in ipairs({ "j", ":", "f" }) do
            local output = run_in_terminal(dir, { keys, "<TERM>", "j" })
            assert_contains(output, "\27[?1049l\27[?25h")
            assert_lacks(output:match("%?1049l(.*)"), "\27[?2026h")
        end
    end)

    test("signals still reach the commands it runs", function(dir)
        local command = ':kill -TERM $$; echo SUR""VIVED\r'
        local output = run_in_terminal(dir, { command, "\r", "q" })
        assert_lacks(output, "SURVIVED")
        assert_contains(output, "Exited Lumina")
    end)
end

test("the fullscreen image view replaces every row", function()
    for _, term_h in ipairs({ 1, 2, 5, 30 }) do
        local frame = lumina.render_image_frame(
            "head", { "one", "two" }, "foot", term_h
        )
        local _, cleared_rows = frame:gsub("\27%[K", "")
        assert_equal(cleared_rows, term_h, "cleared rows")
        assert_lacks(frame, "\27[2J")
        assert_lacks(frame, "\n")
    end
    local frame = lumina.render_image_frame("head", { "one" }, "foot", 4)
    assert_contains(frame, "\27[1;1Hhead")
    assert_contains(frame, "\27[2;1Hone")
    assert_contains(frame, "\27[3;1H\27[0m\27[K")
    assert_contains(frame, "\27[4;1Hfoot")
end)

test("the app opens an image over the whole screen", function(dir)
    write_file(
        dir .. "/red.ppm", "P6\n2 2\n255\n" .. ("\255\0\0"):rep(4)
    )
    local output = run_app(dir, "\nqq")
    local view = assert(output:match("\27%[1;1H  .-\27%[%?2026l"), "no view")
    assert_contains(view, "red.ppm")
    assert_contains(view, "▄")
    assert_contains(view, "\27[29;1H\27[0m\27[K")
end)

test("the parent pane shows the current directory", function(dir)
    local names = {}
    for index = 10, 60 do
        table.insert(names, "d" .. index)
    end
    -- One command for all: each os.execute starts a shell. Without /d, cd
    -- stays on the current drive.
    local change_dir = IS_WINDOWS and "cd /d" or "cd"
    assert(os.execute(string.format(
        '%s "%s" && mkdir %s', change_dir, dir, table.concat(names, " ")
    )) == 0, "create directories")
    for _, name in ipairs({ "d10", "d35", "d60" }) do
        local output = run_app(dir .. "/" .. name, "q")
        assert_contains(output, lumina.C.parent_bg .. " 📁 " .. name)
    end
    assert_contains(run_app(dir .. "/d60", "q"), "📁 d59")
    assert_contains(run_app(dir .. "/d10", "q"), "📁 d11")
end)

test("text width matches the columns of a terminal", function()
    local expected_widths = {
        ["abc"] = 3, ["é"] = 1, ["e\204\129"] = 1, ["│"] = 1, ["✓"] = 1,
        ["▶"] = 1, ["…"] = 1, ["中文"] = 4, ["あ"] = 2, ["한"] = 2,
        ["Ａ"] = 2, ["、"] = 2, ["⚡"] = 2, ["📁"] = 2, ["𠀀"] = 2,
        ["\27[1;31m한\27[0m\r\n"] = 2, ["\233t"] = 2, [""] = 0,
    }
    for text, width in pairs(expected_widths) do
        assert_equal(lumina.visual_len(text), width, "width of " .. text)
    end
end)

test("cut text never exceeds its width", function()
    for _, text in ipairs({ "あいうえおかき", "한글한글한글", "a⚡b⚡c⚡d⚡" }) do
        for width = 1, 14 do
            local cut_width = lumina.visual_len(lumina.truncate(text, width))
            assert(cut_width <= width, text .. " cut to " .. width)
        end
        assert_equal(lumina.truncate(text, 14), text, "text that fits")
    end
end)

-- =============================================================================
-- Runner
-- =============================================================================

local part, part_count = (arg[1] or "1/1"):match("^(%d+)/(%d+)$")
part, part_count = tonumber(part), tonumber(part_count)
assert(part and part >= 1 and part <= part_count, "usage: [PART/COUNT]")

local selected_tests = {}
for index, case in ipairs(tests) do
    if index % part_count == part - 1 then
        table.insert(selected_tests, case)
    end
end

local failed = 0
for _, case in ipairs(selected_tests) do
    local dir = make_temp_dir()
    local passed, err = xpcall(function()
        case.body(dir)
    end, debug.traceback)
    remove_temp_dir(dir)
    if passed then
        print("  ok   " .. case.name)
    else
        failed = failed + 1
        print("  FAIL " .. case.name .. "\n" .. err)
    end
end

print(string.format(
    "Results: %d passed, %d failed.", #selected_tests - failed, failed
))
os.exit(failed == 0 and 0 or 1)
