#!/usr/bin/env python3
"""End-to-end tests for the App Hub with --public: the login and the gateway.

Visits the real hub and two apps through a network address of this computer.
Skipped when luvit is not installed, or without a network.
"""
import base64
import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import sys
from urllib.parse import urlencode

from test_server import (
    OWN_HEADER, SERVER, RunningHub, check, failures, is_open, wait_until,
)

PASSWORD = "correct horse"
CATCHER, CATCHER_PORT = "hookbin", 8105
CANVAS, CANVAS_PORT = "pixel", 8110
TIMEOUT_SECONDS = 5
EXIT_USAGE = 2


def visit(address, port, method, path, headers=None, body=None):
    connection = http.client.HTTPConnection(
        address, port, timeout=TIMEOUT_SECONDS)
    connection.request(method, path, body, headers or {})
    response = connection.getresponse()
    text = response.read().decode(errors="replace")
    connection.close()
    return response, text


def log_in(address, port, password):
    return visit(address, port, "POST", "/login",
                 {"Content-Type": "application/x-www-form-urlencoded"},
                 urlencode({"password": password}))


def send_raw(address, port, data):
    """Send bytes and return everything that comes back."""
    with socket.create_connection((address, port), TIMEOUT_SECONDS) as client:
        client.sendall(data)
        received = b""
        try:
            while chunk := client.recv(65536):
                received += chunk
        except ConnectionResetError:
            pass
        return received.decode(errors="replace")


def open_websocket(address, port, headers):
    """Return the socket and the status line of the answer."""
    client = socket.create_connection((address, port), TIMEOUT_SECONDS)
    lines = [
        "GET /ws HTTP/1.1", f"Host: {address}:{port}",
        "Upgrade: websocket", "Connection: Upgrade",
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)).decode(),
        *headers,
    ]
    client.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
    return client, client.recv(65536).split(b"\r\n")[0].decode()


def test_login(address, hub):
    response, _ = visit(address, hub.port, "GET", "/")
    check(response.status == 303 and response.headers["Location"] == "/login",
          "visitors get to the login page")
    for method, path in [("GET", "/api/apps"),
                         ("GET", f"/api/log?id={CATCHER}"),
                         ("POST", f"/api/start?id={CATCHER}")]:
        response, _ = visit(address, hub.port, method, path, OWN_HEADER)
        check(response.status == 401, f"{method} {path} needs a login")
    check(log_in(address, hub.port, "wrong")[0].status == 401,
          "wrong password")
    response, _ = log_in(address, hub.port, PASSWORD)
    cookie = response.headers["Set-Cookie"]
    check(response.status == 303 and "HttpOnly" in cookie
          and "SameSite=Lax" in cookie, "right password")
    session = {"Cookie": cookie.split(";")[0]}
    response, text = visit(address, hub.port, "GET", "/api/apps", session)
    check(response.status == 200 and json.loads(text)["can_log_out"],
          "logged in")
    check(visit(address, hub.port, "POST", f"/api/start?id={CATCHER}",
                session)[0].status == 403,
          "other websites cannot use the login")
    return session


def test_apps_need_login(address, hub):
    page = {"Accept": "text/html"}
    response, _ = visit(address, CATCHER_PORT, "GET", "/", page)
    check(response.status == 303 and response.headers["Location"]
          == f"http://{address}:{hub.port}/login",
          "an app leads to the login page")
    for headers in ({}, {"Cookie": "apphub_session=" + "0" * 64}):
        response, _ = visit(address, CATCHER_PORT, "POST", "/hook", headers)
        check(response.status == 401, f"app refuses {headers}")
    client, status = open_websocket(address, CANVAS_PORT, [])
    client.close()
    check(" 401 " in status, "app refuses a WebSocket")


def test_app_gets_the_request(address, session):
    body = "x" * 50000
    response, _ = visit(address, CATCHER_PORT, "POST", "/hook/a", {
        **session, "Origin": f"http://{address}:{CATCHER_PORT}",
    }, body)
    check(response.status == 200, "app answers")
    _, text = visit(address, CATCHER_PORT, "GET", "/api/requests", session)
    check(json.loads(text)[0]["body"] == body, "app gets the whole body")


def test_tricky_requests(address, session):
    host = f"Host: {address}:{CATCHER_PORT}"
    cookie = "Cookie: " + session["Cookie"]
    second = "GET /second HTTP/1.1\r\nHost: x\r\n\r\n"

    def status_of(*lines, rest=""):
        head = "\r\n".join(lines) + "\r\n\r\n"
        answer = send_raw(address, CATCHER_PORT, (head + rest).encode())
        return answer.split(" ")[1] if answer else "", answer

    start = "GET / HTTP/1.1"
    for expected, label, lines in [
        ("403", "another origin", [host, cookie, "Origin: http://evil"]),
        ("403", "another port", [host, cookie, f"Origin: http://{address}"]),
        ("400", "two lengths", [host, cookie, "Content-Length: 1",
                                "Content-Length: 2"]),
        ("411", "chunked body", [host, cookie, "Transfer-Encoding: chunked"]),
        ("411", "bad length", [host, cookie, "Content-Length: -1"]),
        ("400", "no header name", [host, cookie, "nonsense"]),
    ]:
        check(status_of(start, *lines)[0] == expected, "refuses " + label)
    status, _ = status_of(start, host, cookie, rest=second)
    check(status == "400", "refuses a second request at once")
    status, _ = status_of(start, host, "X: " + "y" * 70000)
    check(status == "431", "refuses huge headers")
    status, answer = status_of(start, host, cookie)
    check(status == "200" and answer.count("HTTP/1.1") == 1,
          "connection ends after one answer")


def test_log_out(address, hub, session):
    client, status = open_websocket(
        address, CANVAS_PORT, ["Cookie: " + session["Cookie"]])
    check(" 101 " in status, "WebSocket opens after the login")
    response, _ = visit(address, hub.port, "POST", "/logout", session)
    check(response.status == 303, "log out")
    try:
        while client.recv(65536):
            pass
        is_closed = True
    except ConnectionResetError:
        is_closed = True
    except TimeoutError:
        is_closed = False
    client.close()
    check(is_closed, "log out closes the WebSocket")
    check(visit(address, CATCHER_PORT, "GET", "/", session)[0].status == 401,
          "app refuses the old login")
    check(visit(address, hub.port, "GET", "/api/apps",
                session)[0].status == 401, "hub refuses the old login")


def test_guessing_is_slowed_down(address, hub):
    statuses = [log_in(address, hub.port, "guess")[0].status
                for _ in range(6)]
    check(statuses == [401] * 5 + [429], f"wrong tries: {statuses}")
    check(log_in(address, hub.port, PASSWORD)[0].status == 429,
          "even the right password has to wait")


def test_ports_close(address, hub):
    hub.post(f"/api/stop?id={CATCHER}")
    check(wait_until(lambda: hub.get_app(CATCHER)["state"] == "stopped"),
          "app stops")
    with socket.socket() as probe:
        check(probe.connect_ex((address, CATCHER_PORT)) != 0,
              "its network port closes with it")


def test_passwords():
    env = {**os.environ, "APPHUB_PASSWORD": "short"}
    result = subprocess.run(
        ["luvit", str(SERVER), "--public", "--port", "0"], env=env,
        capture_output=True, text=True, timeout=TIMEOUT_SECONDS)
    check(result.returncode == EXIT_USAGE
          and "at least 8 characters" in result.stderr, "short password")
    env = {name: value for name, value in os.environ.items()
           if name != "APPHUB_PASSWORD"}
    os.environ.pop("APPHUB_PASSWORD", None)
    with RunningHub("--public") as hub:
        found = re.search(r"password: (\w{4}-\w{4}-\w{4}) ",
                          "".join(hub.output))
        check(found is not None, "makes up a password")


def main():
    if not shutil.which("luvit"):
        print("SKIP apphub/test_public.py: luvit not installed")
        return 0
    if is_open(CATCHER_PORT) or is_open(CANVAS_PORT):
        print("SKIP apphub/test_public.py: a port of its apps is in use")
        return 0
    test_passwords()
    with RunningHub("--public", env={"APPHUB_PASSWORD": PASSWORD}) as hub:
        check(PASSWORD not in "".join(hub.output), "own password is not shown")
        line = hub.read_line("other computers:")
        address = re.search(r"http://([\d.]+):", line).group(1)
        for app_id, port in [(CATCHER, CATCHER_PORT), (CANVAS, CANVAS_PORT)]:
            check(hub.post(f"/api/start?id={app_id}")[0] == 200,
                  "start without a login on this computer")
            wait_until(lambda: is_open(port))
        session = test_login(address, hub)
        test_apps_need_login(address, hub)
        test_app_gets_the_request(address, session)
        test_tricky_requests(address, session)
        test_log_out(address, hub, session)
        test_guessing_is_slowed_down(address, hub)
        test_ports_close(address, hub)
    print(f"{len(failures)} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
