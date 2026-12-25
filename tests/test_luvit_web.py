#!/usr/bin/env python3
"""Live checks that luvit_web.lua serves every app like its LuaJIT script."""
import http.client
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
LAUNCHER = ROOT / "luvit_web.lua"
START_TIMEOUT_SECONDS = 15
VIDEO = bytes(range(256)) * 32768

SCRIPTS = {
    "codefind": "codefind_web.lua",
    "dictionary": "dictionary_web/app.lua",
    "lan": "lan_dashboard.lua",
    "landrop": "landrop_web.lua",
    "pix": "pix-web.lua",
    "wiki": "wiki_web.lua",
    "yt": "yt-web.lua",
}

# Requests whose status, type, and body must match on both servers.
SAME_BODY = {
    "codefind": ["/", "/api/search?q=needle", "/api/file?path=../x", "/none"],
    "dictionary": ["/", "/app.js", "/api/words", "/none"],
    "lan": ["/", "/api/events", "/api/probe?ip=999.1.1.1", "/none"],
    "landrop": ["/api/files", "/download/none", "/api/clipboard", "/none"],
    "pix": ["/api/media", "/media/video.mp4", "/media/none", "/none"],
    "wiki": ["/", "/app.js", "/api/tasks", "/api/page?id=none", "/none"],
    "yt": ["/api/stream?id=", "/none"],
}


def free_port():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        return reservation.getsockname()[1]


def app_options(app, directory):
    """Keep every file an app writes inside `directory`."""
    return {
        "codefind": ["--db", f"{directory}/code.db", "--dir", directory],
        "dictionary": ["--db", f"{directory}/words.db", "--dict-db", "none"],
        "lan": [],
        "landrop": ["--host", "127.0.0.1", "--dir", f"{directory}/files"],
        "pix": ["--host", "127.0.0.1", "--dir", f"{directory}/files"],
        "wiki": ["--config", f"{directory}/wiki.json",
                 "--data-dir", f"{directory}/wiki",
                 "--cache-dir", f"{directory}/cache", "--dict-db", "none"],
        "yt": ["--dir", f"{directory}/downloads"],
    }[app]


class Server:
    """One running app, started from a directory other than the repository."""

    def __init__(self, app, runtime="luvit", options=()):
        self.directory = tempfile.mkdtemp(prefix="luvit web ")
        files = Path(self.directory, "files")
        files.mkdir()
        (files / "video.mp4").write_bytes(VIDEO)
        # Both servers list this time, so it must not depend on the clock.
        os.utime(files / "video.mp4", (1700000000, 1700000000))
        self.port = free_port()

        command = ["luvit", str(LAUNCHER), app]
        if runtime == "luajit":
            command = ["luajit", str(ROOT / SCRIPTS[app])]
        environment = {**os.environ, "LUA_PATH": f"{ROOT}/?.lua;;"}
        if runtime == "luvit":
            del environment["LUA_PATH"]
        self.log = open(Path(self.directory, "log"), "w+", encoding="utf-8")
        self.process = subprocess.Popen(
            command + app_options(app, self.directory)
            + ["--port", str(self.port), *options],
            cwd=self.directory, env=environment, stdout=self.log,
            stderr=subprocess.STDOUT,
        )

    def __enter__(self):
        deadline = time.monotonic() + START_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                break
            try:
                self.request("GET", "/none")
                return self
            except OSError:
                time.sleep(0.05)
        self.__exit__()
        raise AssertionError("Server did not start:\n" + self.output)

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.output = self.read_log()
        self.log.close()
        shutil.rmtree(self.directory)

    def read_log(self):
        return Path(self.log.name).read_text(encoding="utf-8")

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection(
            "127.0.0.1", self.port, timeout=10
        )
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            return response.status, dict(response.getheaders()), response.read()
        finally:
            connection.close()

    def post_json(self, path, value):
        status, _, body = self.request(
            "POST", path, json.dumps(value),
            {"Content-Type": "application/json"},
        )
        return status, json.loads(body)

    def connect(self):
        return socket.create_connection(("127.0.0.1", self.port), timeout=5)


def comparable(response, port):
    status, headers, body = response
    headers.pop("Date", None)

    # Pages name the runtime that serves them, which also changes their length.
    luvit_length = len(body)
    body = body.replace(b"Powered by Luvit", b"Powered by LuaJIT")
    if headers.get("Content-Length") == str(luvit_length):
        headers["Content-Length"] = str(len(body))
    return status, headers, body.replace(str(port).encode(), b"PORT")


class ParityTests(unittest.TestCase):
    """Every app gives the same answers on both servers."""

    maxDiff = 2000

    def compare_servers(self, app):
        with Server(app, "luajit") as ffi, Server(app) as luvit:
            for path in SAME_BODY[app]:
                with self.subTest(path=path):
                    expected = comparable(ffi.request("GET", path), ffi.port)
                    actual = comparable(luvit.request("GET", path), luvit.port)
                    self.assertEqual(actual[0], expected[0])
                    self.assertEqual(actual[1], expected[1])
                    self.assertTrue(
                        self.same_body(app, path, actual[2], expected[2])
                    )

    @staticmethod
    def same_body(app, path, actual, expected):
        if path == "/" and app == "codefind":
            return len(actual) == len(expected)  # names its own database
        if expected[:1] in (b"{", b"["):
            return json.loads(actual) == json.loads(expected)
        return actual == expected


def add_parity_test(app):
    setattr(
        ParityTests, f"test_{app}", lambda self: self.compare_servers(app)
    )


for app_name in SCRIPTS:
    add_parity_test(app_name)


class ServerTests(unittest.TestCase):
    def test_range_request_returns_exact_bytes(self):
        with Server("pix") as server:
            status, headers, body = server.request(
                "GET", "/media/video.mp4", headers={"Range": "bytes=1000-99999"}
            )
            self.assertEqual(status, 206)
            self.assertEqual(
                headers["Content-Range"], f"bytes 1000-99999/{len(VIDEO)}"
            )
            self.assertEqual(body, VIDEO[1000:100000])

    def test_stalled_download_does_not_block_or_truncate(self):
        with Server("pix") as server, server.connect() as reader:
            reader.sendall(b"GET /media/video.mp4 HTTP/1.1\r\nHost: x\r\n\r\n")
            time.sleep(0.2)
            self.assertEqual(server.request("GET", "/api/status")[0], 200)
            response = http.client.HTTPResponse(reader)
            response.begin()
            self.assertEqual(response.read(), VIDEO)

    def test_large_upload_is_stored_exactly(self):
        for app in ("pix", "landrop"):
            with self.subTest(app=app), Server(app) as server:
                status, _, _ = server.request(
                    "POST", "/api/upload?name=big.bin", VIDEO
                )
                self.assertEqual(status, 200)
                stored = Path(server.directory, "files", "big.bin")
                self.assertEqual(stored.read_bytes(), VIDEO)

    def test_head_has_length_but_no_body(self):
        with Server("wiki") as server:
            _, _, page = server.request("GET", "/")
            status, headers, body = server.request("HEAD", "/")
            self.assertEqual((status, body), (200, b""))
            self.assertEqual(int(headers["Content-Length"]), len(page))

    def test_wiki_saves_large_page_and_enforces_limits(self):
        content = "# Title\n" + "text " * 100000
        with Server("wiki") as server:
            page = {"id": "note", "content": content, "revision": ""}
            status, saved = server.post_json("/api/page", page)
            self.assertEqual(status, 200, saved)
            _, _, body = server.request("GET", "/api/page?id=note")
            self.assertEqual(json.loads(body)["content"], content)

            status, _, _ = server.request(
                "POST", "/api/trash", b"x" * 9000,
                {"Content-Type": "application/json"},
            )
            self.assertEqual(status, 413)
            status, _, _ = server.request(
                "GET", "/", headers={"Origin": "http://evil.example"}
            )
            self.assertEqual(status, 403)

    def test_slow_dictionary_lookup_does_not_block(self):
        with socket.create_server(("127.0.0.1", 0)) as proxy:
            address = f"http://127.0.0.1:{proxy.getsockname()[1]}"
            with Server("dictionary", options=["--proxy", address]) as server:
                results = []
                lookup = threading.Thread(target=lambda: results.append(
                    server.post_json("/api/search", {"word": "needle"})
                ))
                lookup.start()
                proxy.settimeout(10)
                upstream, _ = proxy.accept()

                started = time.monotonic()
                self.assertEqual(server.request("GET", "/api/words")[0], 200)
                self.assertLess(time.monotonic() - started, 1)
                self.assertEqual(results, [])

                proxy.close()
                upstream.close()
                lookup.join(20)
                self.assertFalse(lookup.is_alive())
                self.assertEqual(len(results), 1)
                self.assertNotIn("Request failed", server.read_log())

    def test_yt_finds_the_same_tools(self):
        with Server("yt", "luajit") as ffi, Server("yt") as luvit:
            expected = json.loads(ffi.request("GET", "/api/status")[2])
            actual = json.loads(luvit.request("GET", "/api/status")[2])
            for tool in ("has_ytdlp", "has_ffmpeg"):
                self.assertEqual(actual[tool], expected[tool], tool)

    def test_dictionary_import_commands_report_status(self):
        script = (
            'package.path = ARG .. "/?.lua;" .. package.path\n'
            'local run = _G.require("download_dict").run\n'
            'run({ "true" })\n'
            'print(pcall(run, { "sh", "-c", "exit 3" }))\n'
        ).replace("ARG", json.dumps(str(ROOT)))
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "run.lua")
            path.write_text(script)
            result = subprocess.run(
                ["luvit", str(path)], capture_output=True, text=True, timeout=10
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("sh failed (status 3)", result.stdout)

    def test_lan_scan_worker_starts_outside_the_repository(self):
        with Server("lan") as server:
            _, _, body = server.request("GET", "/api/scan")
            scan = json.loads(body)["scan"]
            self.assertIn(scan["state"], ("running", "completed"), scan)
            server.request("POST", "/api/scan/cancel")


class LifecycleTests(unittest.TestCase):
    def run_launcher(self, *arguments):
        with tempfile.TemporaryDirectory() as directory:
            return subprocess.run(
                ["luvit", str(LAUNCHER), *arguments], cwd=directory,
                capture_output=True, text=True, timeout=15,
            )

    def test_signals_stop_cleanly_and_release_the_notebook(self):
        for number in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(number=number), Server("wiki") as server:
                server.process.send_signal(number)
                self.assertEqual(server.process.wait(timeout=5), 0)
                self.assertNotIn("traceback", server.read_log())

    def test_busy_port_is_reported(self):
        with socket.create_server(("127.0.0.1", 0)) as busy:
            port = str(busy.getsockname()[1])
            for app in ("yt", "lan"):
                with self.subTest(app=app):
                    result = self.run_launcher(
                        app, "--host", "127.0.0.1", "--port", port
                    )
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("EADDRINUSE", result.stderr)
                    self.assertIn("--port", result.stderr)

    def test_usage_and_unknown_app(self):
        usage = self.run_launcher("--help")
        self.assertEqual(usage.returncode, 0)
        for app in SCRIPTS:
            self.assertIn(app, usage.stdout)

        unknown = self.run_launcher("nope")
        self.assertEqual(unknown.returncode, 2)
        self.assertIn("unknown app: nope", unknown.stderr)

    def test_invalid_lan_options(self):
        for arguments in (["--port", "x"], ["--json"]):
            with self.subTest(arguments=arguments):
                result = self.run_launcher("lan", *arguments)
                self.assertEqual(result.returncode, 1)
                self.assertIn(arguments[0], result.stderr)


if __name__ == "__main__":
    unittest.main()
