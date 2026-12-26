#!/usr/bin/env python3
"""End-to-end tests for the App Hub.

Starts the real hub on a free port, and the request catcher through it.
Skipped when luvit is not installed.
"""
import http.client
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time

FOLDER = Path(__file__).resolve().parent
SERVER = FOLDER / "server.lua"
STARTUP_TIMEOUT_SECONDS = 10
EXIT_FAILED = 1
EXIT_USAGE = 2
APP = "hookbin"
APP_PORT = 8105
OWN_HEADER = {"X-App-Hub": "1"}

failures = []


def check(condition, label):
    print(("PASS " if condition else "FAIL ") + label)
    if not condition:
        failures.append(label)


def is_open(port):
    with socket.socket() as probe:
        return probe.connect_ex(("127.0.0.1", port)) == 0


def wait_until(condition):
    deadline = time.monotonic() + STARTUP_TIMEOUT_SECONDS
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.05)
    return False


class RunningHub:
    """Run the hub on a free port for the length of a with block."""

    def __init__(self, *arguments, env=None):
        self.arguments = arguments
        self.env = env or {}
        self.output = []

    def __enter__(self):
        # The apps must not take the port from this variable.
        env = {**os.environ, "PORT": "1", **self.env}
        self.process = subprocess.Popen(
            ["luvit", str(SERVER), "--port", "0", *self.arguments],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True,
        )
        killer = threading.Timer(STARTUP_TIMEOUT_SECONDS, self.process.kill)
        killer.start()
        self.port = int(self.read_line("listening on").rsplit(":", 1)[1])
        killer.cancel()
        return self

    def read_line(self, text):
        """Read the output up to the line with this text, and return it."""
        for line in self.process.stdout:
            self.output.append(line)
            if text in line:
                return line
        raise RuntimeError("no startup: " + "".join(self.output))

    def __exit__(self, *_):
        self.stop()

    def stop(self):
        self.process.send_signal(signal.SIGTERM)
        try:
            self.process.wait(STARTUP_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            self.process.kill()
            raise

    def request(self, method, path, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port)
        connection.request(method, path, headers=headers or {})
        response = connection.getresponse()
        body = response.read().decode()
        connection.close()
        return response, body

    def post(self, path, headers=OWN_HEADER):
        response, body = self.request("POST", path, headers)
        return response.status, json.loads(body)

    def get_app(self, app_id):
        _, body = self.request("GET", "/api/apps")
        apps = json.loads(body)["apps"]
        return next(app for app in apps if app["id"] == app_id)


def test_pages(hub):
    response, page = hub.request("GET", "/")
    check(response.status == 200 and "App Hub" in page, "page")
    check("Powered by Luvit" in page, "page names the runtime")
    check(response.headers["X-Frame-Options"] == "DENY", "no framing")
    for path in ("/app.js", "/style.css"):
        check(hub.request("GET", path)[0].status == 200, path)
    for path in ("/server.lua", "/../server.lua", "/%2e%2e/server.lua"):
        check(hub.request("GET", path)[0].status == 404, "404 " + path)


def test_other_websites_are_refused(hub):
    response, _ = hub.request("GET", "/api/apps", {"Host": "evil.example"})
    check(response.status == 403, "refuses another host name")
    status, _ = hub.post(f"/api/start?id={APP}", {})
    check(status == 403, "refuses a start without the header")
    response, _ = hub.request("GET", f"/api/start?id={APP}", OWN_HEADER)
    check(response.status == 404, "refuses a start with GET")


def test_unknown_app(hub):
    for path in ("/api/start?id=nope", "/api/stop?id=nope", "/api/start"):
        status, body = hub.post(path)
        check(status == 404 and "Unknown app" in body["error"], path)


def test_app_life(hub):
    status, body = hub.post(f"/api/stop?id={APP}")
    check(status == 409 and "not started here" in body["error"],
          "cannot stop what does not run")
    check(hub.post(f"/api/start?id={APP}")[0] == 200, "start")
    check(wait_until(lambda: hub.get_app(APP)["state"] == "running"),
          "becomes running")
    check(is_open(APP_PORT), "app listens on its own port")
    check(hub.post(f"/api/start?id={APP}")[0] == 409, "no second start")
    log = json.loads(hub.request("GET", f"/api/log?id={APP}")[1])["text"]
    check("listening" in log, "output is kept")
    check(hub.post(f"/api/stop?id={APP}")[0] == 200, "stop")
    check(wait_until(lambda: hub.get_app(APP)["state"] == "stopped"),
          "becomes stopped")
    check(not is_open(APP_PORT), "port is closed again")


def test_hub_stops_its_apps(hub):
    hub.post(f"/api/start?id={APP}")
    check(wait_until(lambda: is_open(APP_PORT)), "start again")
    hub.stop()
    check(hub.process.returncode == 0, "hub ends normally")
    check(not is_open(APP_PORT), "app ends with the hub")


def run_hub(*arguments):
    return subprocess.run(
        ["luvit", str(SERVER), *arguments],
        capture_output=True, text=True, timeout=STARTUP_TIMEOUT_SECONDS,
    )


def test_not_on_the_network(hub):
    addresses = socket.gethostbyname_ex(socket.gethostname())[2]
    for address in {*addresses, "127.0.0.2"} - {"127.0.0.1"}:
        with socket.socket() as probe:
            check(probe.connect_ex((address, hub.port)) != 0,
                  "without --public, closed on " + address)


def test_command_line():
    check("usage:" in run_hub("--help").stdout, "--help")
    for arguments, message in [
        (["--port", "x"], "--port needs a number"),
        (["--port"], "--port needs a number"),
        (["--projects", "/no/such"], "not a folder: /no/such"),
        (["--publik"], "unknown option: --publik"),
    ]:
        result = run_hub(*arguments)
        check(result.returncode == EXIT_USAGE and message in result.stderr,
              "refuses " + " ".join(arguments))
    with socket.create_server(("127.0.0.1", 0)) as other:
        port = other.getsockname()[1]
        result = run_hub("--port", str(port))
        check(result.returncode == EXIT_FAILED
              and "pick another --port" in result.stderr, "port in use")


def main():
    if not shutil.which("luvit"):
        print("SKIP apphub/test_server.py: luvit not installed")
        return 0
    test_command_line()
    with RunningHub() as hub:
        test_pages(hub)
        test_not_on_the_network(hub)
        test_other_websites_are_refused(hub)
        test_unknown_app(hub)
        if is_open(APP_PORT):
            print(f"SKIP starting an app: port {APP_PORT} is in use")
        else:
            test_app_life(hub)
            test_hub_stops_its_apps(hub)
    print(f"{len(failures)} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
