#!/usr/bin/env python3
"""Request text must reach yt-dlp, curl, and mpv as data, never as shell code.

Stand-ins for those programs record their arguments, so nothing is downloaded
or played. A payload that runs creates a marker file in a temporary directory.
"""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
from urllib.parse import quote
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
SERVERS = {
    "luajit": {
        "yt": ["luajit", str(ROOT / "yt-web.lua")],
        "pix": ["luajit", str(ROOT / "pix-web.lua"), "--host", "127.0.0.1"],
    },
    "luvit": {
        "yt": ["luvit", str(ROOT / "luvit_web.lua"), "yt"],
        "pix": ["luvit", str(ROOT / "luvit_web.lua"), "pix",
                "--host", "127.0.0.1"],
    },
}
PAYLOADS = [
    "a$(touch marker)b",
    "a`touch marker`b",
    'a"; touch marker; "b',
    "a'; touch marker; 'b",
    "a\\\"; touch marker; \\\"b",
    "a\ntouch marker\nb",
]
RECORDER = """#!{python}
import json, sys
with open({log!r}, "a", encoding="utf-8") as log:
    log.write(json.dumps(sys.argv) + "\\n")
"""


class App:
    def __init__(self, command, programs):
        self.temporary = tempfile.TemporaryDirectory(prefix="shell safety ")
        self.directory = Path(self.temporary.name)
        self.calls = self.directory / "calls.jsonl"
        self.marker = self.directory / "marker"
        self.programs = self.directory / "programs"
        self.programs.mkdir()
        for name in programs:
            program = self.programs / name
            program.write_text(
                RECORDER.format(python=sys.executable, log=str(self.calls))
            )
            program.chmod(0o755)

        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            self.port = reservation.getsockname()[1]
        path = f"{self.programs}{os.pathsep}{os.environ['PATH']}"
        self.process = subprocess.Popen(
            [*command, "--port", str(self.port), "--dir", str(self.directory)],
            cwd=self.directory, env={**os.environ, "PATH": path},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

    def __enter__(self):
        for _ in range(200):
            try:
                self.request("GET", "/api/status")
                return self
            except urllib.error.URLError:
                time.sleep(0.03)
        self.__exit__()
        raise AssertionError("Server did not start")

    def __exit__(self, *_):
        self.process.kill()
        self.process.wait()
        self.temporary.cleanup()

    def request(self, method, path):
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{path}", method=method
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            return response.read()

    def recorded_arguments(self):
        """Arguments of every stand-in call; downloads run in background."""
        for _ in range(100):
            if self.calls.exists() and self.calls.read_text().endswith("\n"):
                break
            time.sleep(0.02)
        else:
            return []
        lines = self.calls.read_text(encoding="utf-8").splitlines()
        self.calls.unlink()
        return [text for line in lines for text in json.loads(line)[1:]]


class ShellSafetyTests(unittest.TestCase):
    def check_route(self, app_name, programs, method, route, expected):
        for runtime, commands in SERVERS.items():
            with App(commands[app_name], programs) as app:
                for payload in PAYLOADS:
                    with self.subTest(runtime=runtime, payload=payload):
                        app.request(method, route + quote(payload, safe=""))
                        arguments = app.recorded_arguments()
                        was_run = app.marker.exists()
                        app.marker.unlink(missing_ok=True)
                        self.assertFalse(was_run, "payload was executed")
                        self.assertIn(expected(app, payload), arguments)

    def test_yt_download(self):
        self.check_route(
            "yt", ["yt-dlp"], "GET", "/api/download?id=",
            lambda _, text: "https://www.youtube.com/watch?v=" + text,
        )

    def test_yt_stream(self):
        self.check_route(
            "yt", ["yt-dlp"], "GET", "/api/stream?id=",
            lambda _, text: "https://www.youtube.com/watch?v=" + text,
        )

    def test_yt_search(self):
        self.check_route(
            "yt", ["yt-dlp", "curl"], "GET", "/api/search?q=",
            lambda _, text: "ytsearch24:" + text,
        )

    def test_yt_search_other_site(self):
        self.check_route(
            "yt", ["yt-dlp"], "GET", "/api/search?site=soundcloud&q=",
            lambda _, text: "scsearch24:" + text,
        )

    def test_yt_search_url(self):
        self.check_route(
            "yt", ["yt-dlp"], "GET", "/api/search?q=https%3A%2F%2Fx.test%2F",
            lambda _, text: "https://x.test/" + text,
        )

    def test_yt_sorted_search(self):
        self.check_route(
            "yt", ["yt-dlp", "curl"], "GET", "/api/search?sort=date&q=",
            lambda _, text: (
                "https://www.youtube.com/results?search_query="
                + quote(text, safe="") + "&sp=CAI%253D"
            ),
        )

    def test_pix_play_external(self):
        self.check_route(
            "pix", ["mpv", "xdg-open"], "POST", "/api/play-external?path=",
            # pix-web treats a backslash in a path as a separator.
            lambda app, text: (
                f"{app.directory}/" + text.replace("\\", "/").strip("/")
            ),
        )


if __name__ == "__main__":
    unittest.main()
