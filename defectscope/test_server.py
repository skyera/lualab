#!/usr/bin/env python3
"""End-to-end tests for the Defectscope HTTP server.

Starts the real luvit server on an ephemeral port and exercises the API.
Skipped when luvit is not installed.
"""
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading

SERVER = Path(__file__).resolve().parent / "server.lua"
STARTUP_TIMEOUT_SECONDS = 10
EXPECTED_WIDTH = 256
EXPECTED_HEIGHT = 256
EXPECTED_IMAGE_BYTES = EXPECTED_WIDTH * EXPECTED_HEIGHT * 4

failures = []


def check(condition, label):
    print(("PASS " if condition else "FAIL ") + label)
    if not condition:
        failures.append(label)


class RunningServer:
    """Run defectscope on an ephemeral port for the length of a with block."""

    def __init__(self, *args):
        env = {k: v for k, v in os.environ.items() if k != "PORT"}
        self.process = subprocess.Popen(
            ["luvit", str(SERVER), "--port", "0", *map(str, args)],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True,
        )
        self.port = None

    def __enter__(self):
        killer = threading.Timer(STARTUP_TIMEOUT_SECONDS, self.process.kill)
        killer.start()
        for line in self.process.stdout:
            if "running at" in line:
                self.port = int(line.split(":")[2].split("/")[0])
                break
        killer.cancel()
        if self.port is None:
            raise RuntimeError("no startup: " + self.process.stderr.read())
        return self

    def __exit__(self, *_):
        self.process.terminate()
        self.process.wait()

    def get(self, path):
        connection = http.client.HTTPConnection("127.0.0.1", self.port)
        connection.request("GET", path)
        response = connection.getresponse()
        body = response.read()
        connection.close()
        return response, body


def test_inspect_lists_defects(server):
    response, body = server.get("/api/inspect?seed=42&threshold=40")
    check(response.status == 200, "inspect returns 200")
    report = json.loads(body)
    check(report["width"] == EXPECTED_WIDTH, "inspect reports width")
    check(report["count"] == len(report["defects"]),
          "inspect count matches defect list")
    check(report["count"] >= 1, "inspect finds at least one defect")


def test_image_returns_raw_rgba(server):
    response, body = server.get("/api/image?which=diff&seed=42&threshold=40")
    check(response.status == 200, "image returns 200")
    check(len(body) == EXPECTED_IMAGE_BYTES, "diff image is W*H*4 bytes")
    check(response.getheader("X-Image-Width") == str(EXPECTED_WIDTH),
          "image reports width header")


def test_profile_arrays_align(server):
    response, body = server.get(
        "/api/profile?x1=10&y1=20&x2=200&y2=180&seed=42")
    check(response.status == 200, "profile returns 200")
    profile = json.loads(body)
    length = profile["samples"]
    aligned = (len(profile["distance"]) == length
               and len(profile["ref_luma"]) == length
               and len(profile["test_luma"]) == length
               and len(profile["delta"]) == length)
    check(aligned, "profile arrays share one length")


def test_bad_parameters_are_rejected(server):
    cases = [
        ("/api/image?which=bogus", "unknown which -> 400"),
        ("/api/inspect?threshold=999", "out-of-range threshold -> 400"),
        ("/api/inspect?seed=1.5", "non-integer seed -> 400"),
        ("/api/profile?x1=0&y1=0&x2=10", "missing coordinate -> 400"),
        ("/api/profile?x1=x&y1=0&x2=1&y2=1", "non-numeric coord -> 400"),
    ]
    for path, label in cases:
        response, _ = server.get(path)
        check(response.status == 400, label)


def test_home_page_shows_runtime(server):
    response, body = server.get("/")
    text = body.decode("utf-8")
    check(response.status == 200, "home page returns 200")
    check("Powered by Luvit" in text, "home page names the runtime")


def main():
    if shutil.which("luvit") is None:
        print("SKIP defectscope/test_server.py: luvit not installed")
        return 0
    with RunningServer() as server:
        test_inspect_lists_defects(server)
        test_image_returns_raw_rgba(server)
        test_profile_arrays_align(server)
        test_bad_parameters_are_rejected(server)
        test_home_page_shows_runtime(server)
    if failures:
        print(f"\n{len(failures)} failed")
        return 1
    print("\nall passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
