#!/usr/bin/env python3
"""PTY smoke tests for luatop.lua after moving to the shared termkit module:
startup, mouse reporting, key dispatch, resize, clean quit and signal
cleanup."""

import fcntl
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "luatop.lua")
FAILURES = []


def check(name, cond, detail=""):
    if cond:
        print("  \033[32m✔\033[0m " + name)
    else:
        print(
            "  \033[31m✘\033[0m " + name + (" :: " + detail if detail else "")
        )
        FAILURES.append(name)


class Session:
    def __init__(self, rows=30, cols=110, argv=None):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.environ["TERM"] = "xterm"
            os.chdir(ROOT)
            os.execvp("luajit", argv or ["luajit", SCRIPT])
        self.resize(rows, cols, notify=False)

    def resize(self, rows, cols, notify=True):
        fcntl.ioctl(
            self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0)
        )
        if notify:
            os.kill(self.pid, signal.SIGWINCH)

    def read(self, seconds):
        out = b""
        end = time.time() + seconds
        while time.time() < end:
            ready, _, _ = select.select([self.fd], [], [], 0.1)
            if ready:
                try:
                    chunk = os.read(self.fd, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                out += chunk
        return out.decode("utf-8", errors="replace")

    def send(self, data):
        os.write(self.fd, data.encode())

    def finish(self, timeout=4.0):
        end = time.time() + timeout
        while time.time() < end:
            done, status = os.waitpid(self.pid, os.WNOHANG)
            if done:
                return os.waitstatus_to_exitcode(status)
            self.read(0.1)
        os.kill(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)
        return None


def test_startup_and_quit():
    print("\n▶ luatop startup, input and quit")
    s = Session()
    out = s.read(2.5)
    check("enters the alternate screen with wrap off and cursor hidden",
          "\x1b[?1049h" in out and "\x1b[?7l" in out and "\x1b[?25l" in out)
    check(
        "mouse reporting is enabled",
        "\x1b[?1000h" in out and "\x1b[?1006h" in out
    )
    check("draws the dashboard", "luatop" in out.lower() or "CPU" in out)
    s.send("\x1b[B\x1b[B\x1b[A")
    out = s.read(0.8)
    check(
        "arrow-key burst is processed without crashing",
        "error" not in out.lower()
    )
    s.send("\x1b[<64;20;10M")
    out = s.read(0.6)
    check("mouse wheel event is accepted", "error" not in out.lower())
    s.send("q")
    out = s.read(1.0)
    check("quit restores screen, cursor, wrap and mouse",
          "\x1b[?1049l" in out and "\x1b[?25h" in out and "\x1b[?7h" in out
          and "\x1b[?1000l" in out)
    check("exit status 0", s.finish() == 0)


def test_resize_and_signals():
    print("\n▶ luatop resize and signals")
    s = Session()
    s.read(2.0)
    s.resize(40, 130)
    out = s.read(1.5)
    check(
        "resize does not crash",
        "error" not in out.lower() and "\x1b[?1049l" not in out
    )
    os.kill(s.pid, signal.SIGTERM)
    out = s.read(1.0)
    check("SIGTERM restores the terminal",
          "\x1b[?1049l" in out and "\x1b[?25h" in out and "\x1b[?1000l" in out)
    check("SIGTERM exits with 143", s.finish() == 143)


def run_with_piped_input(keys, timeout=10):
    """Runs luatop with `keys` on a pipe that then closes; None means it
    hung."""
    try:
        result = subprocess.run(["luajit", SCRIPT], input=keys, cwd=ROOT,
                                capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None
    return result.returncode


def test_end_of_input_quits_from_every_mode():
    print("\n▶ luatop end of piped input")
    cases = [
        ("normal mode", b""),
        ("search mode", b"/"),
        ("search mode with a query", b"/abc"),
        ("diagnostic command editing", b": x"),
        ("help dialog", b"?"),
        # The process list is still empty when the first key arrives.
        ("signal dialog", b"jK"),
    ]
    for name, keys in cases:
        code = run_with_piped_input(keys)
        check("EOF in %s exits with status 0" % name, code == 0,
              "hung" if code is None else "status %s" % code)


# Lua run with `luajit -e`: replaces the telemetry gatherer, then starts luatop.
# The gatherer is a local variable of luatop.lua, so look for a function that
# uses it, starting at main() and following its functions and tables. %s is the
# replacement, given the original function as `original`; %s is the entry point
# to run.
DRIVER_TEMPLATE = """
local luatop = require("luatop")
local visited = {}
local function find_gatherer(value)
    local kind = type(value)
    if visited[value] or (kind ~= "function" and kind ~= "table") then
        return nil
    end
    visited[value] = true
    if kind == "table" then
        for _, item in pairs(value) do
            local owner, index = find_gatherer(item)
            if owner then
                return owner, index
            end
        end
        return nil
    end
    for index = 1, 255 do
        local name, item = debug.getupvalue(value, index)
        if name == "gather_snapshot" then
            return value, index
        elseif not name then
            return nil
        elseif item ~= nil then
            local owner, item_index = find_gatherer(item)
            if owner then
                return owner, item_index
            end
        end
    end
end
local owner, index = find_gatherer(luatop.main)
assert(owner, "main() does not reach gather_snapshot")
local _, original = debug.getupvalue(owner, index)
debug.setupvalue(owner, index, %s)
%s
"""

# Makes the first telemetry read inside the main loop raise.
CRASH_DRIVER = DRIVER_TEMPLATE % (
    'function() error("injected telemetry failure") end',
    "os.exit(luatop.run_protected({}))",
)

# Counts telemetry reads and writes the total to $LUATOP_GATHER_COUNT on exit.
COUNT_DRIVER = DRIVER_TEMPLATE % (
    """(function()
        gather_calls = 0
        return function(...)
            gather_calls = gather_calls + 1
            return original(...)
        end
    end)()""",
    """local code = luatop.main({})
local out = assert(io.open(os.getenv("LUATOP_GATHER_COUNT"), "w"))
out:write(tostring(gather_calls))
out:close()
os.exit(code)""",
)


def test_runtime_error_restores_terminal():
    print("\n▶ luatop runtime error inside the main loop")
    s = Session(argv=["luajit", "-e", CRASH_DRIVER])
    out = s.read(2.5)
    check(
        "the dashboard had entered the alternate screen", "\x1b[?1049h" in out
    )
    check("error restores screen, cursor, wrap and mouse",
          "\x1b[?1049l" in out and "\x1b[?25h" in out and "\x1b[?7h" in out
          and "\x1b[?1000l" in out)
    restored_at = out.rfind("\x1b[?1049l")
    reported_at = out.find("luatop: fatal error:")
    check("the error is reported after the screen is restored",
          0 <= restored_at < reported_at, out[-300:])
    check("the report names the cause and includes a traceback",
          "injected telemetry failure" in out and "stack traceback" in out)
    check("exit status 1", s.finish() == 1)


def test_modals_on_short_terminals():
    print("\n▶ luatop modals on short terminals")
    cases = [
        ("help", "?", 18, 80, "Close Help Dialog"),
        ("help", "?", 10, 80, "Close Help Dialog"),
        ("inspector", "i", 12, 80, "Close Inspector"),
        # From the main view "k" moves the selection up, so go via the
        # inspector.
        ("signal picker", "ik", 9, 80, "[Esc] Cancel"),
        ("renice", "R", 8, 60, "[Esc] Cancel"),
        ("diagnostic runner", ":", 9, 80, "Diagnostic Runner"),
    ]
    for name, key, rows, cols, expected in cases:
        s = Session(rows=rows, cols=cols)
        s.read(1.5)
        s.send(key)
        out = s.read(1.0)
        label = "%s at %dx%d" % (name, rows, cols)
        check(label + " draws without invalid cursor escapes",
              "\x1b[-" not in out and expected in out, repr(out[-200:]))
        s.send("\x1b")
        s.read(0.3)
        s.send("q")
        s.read(0.5)
        check(label + " closes and quits with status 0", s.finish() == 0)


def count_gathers(keys_before, burst, settle=0.5, wait_after=0.3):
    """Runs luatop, sends keys_before, then `burst` one key at a time, waits
    `wait_after` seconds and quits. Returns (telemetry reads, burst output,
    exit status, seconds running)."""
    with tempfile.TemporaryDirectory(prefix="luatop_pty_") as folder:
        count_path = os.path.join(folder, "count")
        os.environ["LUATOP_GATHER_COUNT"] = count_path
        started = time.time()
        # Wide enough that the header is not cut off before its [PAUSED] marker.
        s = Session(cols=220, argv=["luajit", "-e", COUNT_DRIVER])
        s.read(settle)
        if keys_before:
            s.send(keys_before)
            s.read(0.15)
        out = ""
        for key in burst:
            s.send(key)
            out += s.read(0.03)
        out += s.read(wait_after)
        s.send("\x1b")
        s.read(0.2)
        s.send("q")
        s.read(0.5)
        status = s.finish()
        elapsed = time.time() - started
        with open(count_path) as handle:
            return int(handle.read()), out, status, elapsed


def test_keypress_redraws_without_new_telemetry():
    print("\n▶ luatop keypresses redraw from the last snapshot")
    burst = "j" * 30

    gathers, out, status, _ = count_gathers(" ", burst)
    check("paused: 30 keypresses read telemetry once in total",
          gathers == 1, "gathered %d times" % gathers)
    check("paused: the header says so", "[PAUSED]" in out)
    check("paused: each keypress still redraws", out.count("\x1b[?2026h") >= 25,
          "%d frames" % out.count("\x1b[?2026h"))
    check("paused run exits with status 0", status == 0)

    # Only the 1 s refresh timer may read telemetry: one read for the first
    # frame, one per elapsed second, and one of slack for timing.
    gathers, out, status, elapsed = count_gathers("", burst)
    allowed = int(elapsed) + 2
    check("running: 30 keypresses do not add telemetry reads",
          1 <= gathers <= allowed and gathers < len(burst),
          "gathered %d times in %.1f s (allowed %d)"
          % (gathers, elapsed, allowed))
    check("running run exits with status 0", status == 0)

    gathers, out, status, _ = count_gathers(" ", "/zzqqxxnomatch")
    check("paused: typing a filter still narrows the list immediately",
          "No processes matching filter" in out and gathers == 1,
          "gathered %d times" % gathers)

    # The next read is due 1 s after the first one, so stay well beyond that.
    gathers, out, status, _ = count_gathers(" ", " ", settle=0.3,
                                            wait_after=1.5)
    check("unpausing reads telemetry again", gathers >= 2,
          "gathered %d times" % gathers)


def start_busy_process(tag):
    """Starts a process that uses one CPU and has `tag` in its arguments."""
    return subprocess.Popen(
        [sys.executable, "-c", "while True: pass", tag]
    )


def inspected_pids(output):
    """Returns the PIDs in the inspector titles of `output`, in order."""
    return [int(pid) for pid in
            re.findall(r"Process Inspector: PID (\d+)", output)]


def test_dialog_stays_on_its_process():
    print("\n▶ luatop dialogs keep their process")
    tag = "luatop-pin-%d" % os.getpid()
    first, second = start_busy_process(tag), start_busy_process(tag)
    s = Session()
    try:
        second.send_signal(signal.SIGSTOP)
        s.read(1.0)
        s.send("/" + tag + "\r")
        s.read(2.5)
        s.send("i")
        check("the inspector opens on the busiest process",
              set(inspected_pids(s.read(0.5))) == {first.pid})

        # Now the other process moves to the top of the list.
        first.send_signal(signal.SIGSTOP)
        second.send_signal(signal.SIGCONT)
        shown = inspected_pids(s.read(3.0))
        check("the inspector stays on its process when the order changes",
              set(shown) == {first.pid},
              "opened on %d, showed %s" % (first.pid, sorted(set(shown))))

        s.send("k")
        first.kill()
        first.wait()
        s.read(1.5)
        s.send("\r")
        out = s.read(0.8)
        check("a signal is not sent after the process has exited",
              "has exited" in out and "Sent SIGTERM" not in out)
        check("the other process is left alone", second.poll() is None)
        s.send("q")  # The first q clears the filter, the second one quits.
        s.read(0.5)
        s.send("q")
        check("exit status 0 afterwards", s.finish() == 0)
    finally:
        for process in (first, second):
            process.kill()
            process.wait()


def test_full_command_line():
    print("\n▶ luatop full command lines")
    tag = "luatop-args-%d" % os.getpid()
    filler = ["--option-%02d=value" % index for index in range(60)]
    process = subprocess.Popen(
        [sys.executable, "-c", "import time; time.sleep(30)"]
        + filler + [tag]
    )
    s = Session(rows=40, cols=130)
    try:
        s.read(1.0)
        s.send("/" + tag + "\r")
        out = s.read(1.5)
        check("search finds text after the first 512 bytes",
              "\u25b6 %d " % process.pid in out)
        s.send("i")
        out = s.read(0.8)
        # Not the tag: the filter label shows that one as well.
        check("the inspector shows the last arguments", filler[-1] in out)
        s.send("\x1b")
        s.read(0.5)
        s.send("t")
        check("tree mode shows arguments",
              "import time; time.sleep(30)" in s.read(0.8))
        s.send("q")
        s.read(0.5)
        s.send("q")
        check("exit status 0 afterwards", s.finish() == 0)
    finally:
        process.kill()
        process.wait()


# Hashing a large buffer releases Python's global lock, so the threads really
# run at the same time.
BUSY_THREADS = """
import hashlib, threading
data = bytes(1 << 24)
def work():
    while True:
        hashlib.sha256(data).digest()
for _ in range(3):
    threading.Thread(target=work).start()
"""

# Prints the CPU percentage of the process whose PID replaces %d.
MEASURE_CPU = """
local luatop = require("luatop")
local function read_cpu()
    local now = luatop.monotonic_now()
    for _, process in ipairs(luatop.read_process_table(1, now)) do
        if process.pid == %d then
            return process.cpu_pct
        end
    end
end
read_cpu()
os.execute("sleep 1")
print(read_cpu())
"""


# Like MEASURE_CPU, but the caller's time is 0.2 s old at the second reading,
# as if luatop had been held up before it got to the process.
MEASURE_CPU_LATE = """
local luatop = require("luatop")
local function read_cpu(now)
    for _, process in ipairs(luatop.read_process_table(1, now)) do
        if process.pid == %d then
            return process.cpu_pct
        end
    end
end
read_cpu(luatop.monotonic_now())
os.execute("sleep 0.5")
print(read_cpu(luatop.monotonic_now() - 0.2))
"""


def test_cpu_when_reading_late():
    print("\n▶ luatop CPU use when the process is read late")
    process = start_busy_process("luatop-late")
    try:
        time.sleep(0.3)
        result = subprocess.run(
            ["luajit", "-e", MEASURE_CPU_LATE % process.pid],
            cwd=ROOT, capture_output=True, text=True, timeout=10
        )
        check("one busy thread stays near 100%",
              0 < float(result.stdout or 0) < 115,
              "got %r %r" % (result.stdout, result.stderr))
    finally:
        process.kill()
        process.wait()


def test_cpu_of_several_threads():
    print("\n▶ luatop CPU use of a process with several busy threads")
    if (os.cpu_count() or 1) < 2:
        print("  skipped: needs at least two cores")
        return
    process = subprocess.Popen([sys.executable, "-c", BUSY_THREADS])
    try:
        time.sleep(0.5)
        result = subprocess.run(
            ["luajit", "-e", MEASURE_CPU % process.pid],
            cwd=ROOT, capture_output=True, text=True, timeout=10
        )
        check("three busy threads use more than one core",
              float(result.stdout or 0) > 120,
              "got %r %r" % (result.stdout, result.stderr))
    finally:
        process.kill()
        process.wait()


# Prints how many of 100 disk tests could not read their file back.
COUNT_FAILED_DISK_TESTS = """
local luatop = require("luatop")
local failed = 0
for _ = 1, 100 do
    if luatop.test_disk_performance(".", 1).read_mbs <= 0 then
        failed = failed + 1
    end
end
print(failed)
"""


def test_simultaneous_disk_tests():
    print("\n▶ luatop disk tests in several copies at once")
    environment = dict(os.environ, LUA_PATH=ROOT + "/?.lua;;")
    with tempfile.TemporaryDirectory() as directory:
        copies = [
            subprocess.Popen(
                ["luajit", "-e", COUNT_FAILED_DISK_TESTS], cwd=directory,
                env=environment, stdout=subprocess.PIPE, text=True
            )
            for _ in range(4)
        ]
        failed = [copy.communicate(timeout=30)[0].strip() for copy in copies]
        check("each copy reads its own file back", failed == ["0"] * 4,
              "failed tests per copy: %s" % failed)
        check("no temporary files are left", os.listdir(directory) == [])


def main():
    test_startup_and_quit()
    test_simultaneous_disk_tests()
    test_cpu_of_several_threads()
    test_cpu_when_reading_late()
    test_full_command_line()
    test_dialog_stays_on_its_process()
    test_keypress_redraws_without_new_telemetry()
    test_modals_on_short_terminals()
    test_runtime_error_restores_terminal()
    test_resize_and_signals()
    test_end_of_input_quits_from_every_mode()
    print("\n=== %d failed ===" % len(FAILURES))
    sys.exit(1 if FAILURES else 0)


if __name__ == "__main__":
    main()
