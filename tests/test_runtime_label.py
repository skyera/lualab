#!/usr/bin/env python3
"""Check that every web app's pages name the runtime that serves them."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request

from test_luvit_web import SCRIPTS, Server, free_port

ROOT = Path(__file__).resolve().parents[1]
START_TIMEOUT_SECONDS = 15

# Apps that run only on Luvit, with the pages to check.
LUVIT_APPS = {
    "chat.lua": ["/"],
    "cutline/server.lua": ["/"],
    "dropnote/dropnote.lua": ["/", "/list"],
    "gitglance/server.lua": ["/", "/browse", "/changes"],
    "hookbin/hookbin.lua": ["/"],
    "notes_app/server.lua": ["/"],
    "pixel_live/server.lua": ["/"],
    "pomodoro_live/server.lua": ["/"],
    "quick_notes/server.lua": ["/"],
    "ssh_term/server.lua": ["/"],
    "sysmon_live/server.lua": ["/"],
}
FIXED_PORT_APPS = ("chat.lua", "notes_app", "pomodoro_live", "quick_notes")
SHARED_MODULES = ["runtime_label.lua", "lua_highlight.lua",
                  *(path.name for path in ROOT.glob("ffi_duf*.lua"))]
USER_DATA = shutil.ignore_patterns(
    "notes.json", "notes", "uploads", "servers.json*"
)


def runtime_names(page):
    return set(re.findall(r"Powered by (\w+)", page))


def fetch(port, path, data=None):
    url = f"http://127.0.0.1:{port}{path}"
    with urllib.request.urlopen(url, data, timeout=10) as reply:
        return reply.read().decode()


class LuvitApp:
    """A copy of one Luvit app without its saved data, on a free port."""

    def __init__(self, script):
        self.temp = tempfile.TemporaryDirectory(prefix="runtime label ")
        directory = Path(self.temp.name)
        for name in {script.split("/")[0], "pixel_live", *SHARED_MODULES}:
            if (ROOT / name).is_dir():
                shutil.copytree(ROOT / name, directory / name,
                                ignore=USER_DATA)
            else:
                shutil.copy(ROOT / name, directory / name)

        self.port = free_port()
        command = ["luvit", str(directory / script)]
        if script.startswith(FIXED_PORT_APPS):
            self.replace_fixed_ports(directory / script)
        else:
            command += ["--port", str(self.port)]
        if script.startswith("gitglance"):
            command.append(str(directory))
        self.process = subprocess.Popen(
            command, cwd=directory,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

    def replace_fixed_ports(self, script):
        """Use free ports, and never listen on the network."""
        source = script.read_text(encoding="utf-8")
        source = re.sub(r"(?m)^local (HTTP_)?PORT = \d+",
                        rf"local \g<1>PORT = {self.port}", source)
        source = re.sub(r"(?m)^local TCP_PORT = \d+",
                        f"local TCP_PORT = {free_port()}", source)
        source = source.replace('"0.0.0.0"', '"127.0.0.1"')
        script.write_text(source, encoding="utf-8")

    def __enter__(self):
        deadline = time.monotonic() + START_TIMEOUT_SECONDS
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                fetch(self.port, "/")
                return self
            except urllib.error.HTTPError:
                return self
            except OSError:
                time.sleep(0.05)
        self.__exit__()
        raise AssertionError("the server did not start")

    def __exit__(self, *_):
        self.process.kill()
        self.process.wait()
        self.temp.cleanup()


@unittest.skipUnless(shutil.which("luvit") and os.name != "nt",
                     "luvit on a POSIX system is required")
class RuntimeLabel(unittest.TestCase):
    def check_page(self, page, runtime):
        self.assertEqual(runtime_names(page), {runtime})
        self.assertNotIn("{{runtime}}", page)

    def test_shared_apps_name_the_runtime_in_use(self):
        for app in SCRIPTS:
            for option, name in (("luvit", "Luvit"), ("luajit", "LuaJIT")):
                with self.subTest(app=app, runtime=name):
                    with Server(app, option) as server:
                        page = server.request("GET", "/")[2].decode()
                    self.check_page(page, name)

    def test_luvit_apps_name_luvit(self):
        for script, paths in LUVIT_APPS.items():
            with self.subTest(script=script), LuvitApp(script) as server:
                for path in paths:
                    self.check_page(fetch(server.port, path), "Luvit")

    def test_user_text_is_not_changed(self):
        with LuvitApp("dropnote/dropnote.lua") as server:
            form = urllib.parse.urlencode({"text": "keep {{runtime}}"})
            page = fetch(server.port, "/drop", form.encode())
        self.assertIn("keep {{runtime}}", page)


if __name__ == "__main__":
    unittest.main()
