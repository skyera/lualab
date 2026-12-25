"""Exercise the real HTTP loop with a deliberately slow, controllable worker."""
import json
import os
import pathlib
import socket
import subprocess
import tempfile
import time
import urllib.request
import urllib.error


def main():
    if os.name == "nt":
        print("Live HTTP harness requires POSIX; use the native worker lifecycle tests on Windows")
        return
    repo = pathlib.Path(__file__).resolve().parents[1]
    lua_path = (
        'package.path = ' + json.dumps(str(repo / "?.lua") + ";")
        + ' .. package.path\n'
    )
    with tempfile.TemporaryDirectory(prefix="lan scan test ") as directory:
        root = pathlib.Path(directory)
        inventory = root / "inventory.json"
        control = root / "control.txt"
        clock = root / "clock.txt"
        clock.write_text("1000")
        def set_clock(timestamp):
            temporary = clock.with_suffix(".tmp")
            temporary.write_text(str(timestamp))
            temporary.replace(clock)
        control.write_text("complete")
        inventory.write_text(json.dumps({"version": 1, "devices": [{
            "ip": "127.0.0.1", "mac": "aa:bb:cc:dd:ee:01",
            "hostname": "Saved NAS",
            "vendor": "Test", "category": "linux", "type_name": "Linux",
            "ports": [],
            "status": "online", "is_custom": True, "first_seen": 100,
            "last_seen": 200,
        }]}))
        original = inventory.read_text()
        worker = root / "slow worker.lua"
        worker.write_text(lua_path + '''
local jobs = require("lan_scan_job")
local ffi = require("ffi")
ffi.cdef[[int usleep(unsigned int);]]
local path = (...)
local input = assert(jobs.read_update(path))
local control = assert(io.open(CONTROL, "r"))
local mode = control:read("*a"); control:close()
for i = 1, 12 do
    assert(jobs.write_update(path .. ".progress", {phase = "discovery", completed = i * 20, total = 254}))
    ffi.C.usleep(100000)
end
if mode == "fail" then
    io.stderr:write("Expected slow worker error visible in server output\\n")
    assert(jobs.write_update(path .. ".result", {error = "Deliberate worker failure"}))
    os.exit(1)
end
assert(jobs.write_update(path .. ".progress", {phase = "devices", completed = 1, total = 1}))
assert(jobs.write_update(path .. ".result", {devices = {{ip = "127.0.0.1", mac = "aa:bb:cc:dd:ee:01",
    hostname = "Worker stale name", is_custom = true, vendor = "Test", category = "linux",
    type_name = "Linux", status = "online", ports = {}, hardware = {}, latency_ms = 1}},
    subnet = "127.0.0.0/24", finished_at = os.time()}))
'''.replace("CONTROL", json.dumps(str(control))))
        with socket.socket() as port_socket:
            port_socket.bind(("127.0.0.1", 0))
            port = port_socket.getsockname()[1]
        driver = root / "server.lua"
        port_worker = root / "port worker.lua"
        port_worker.write_text(lua_path + '''
local ffi = require("ffi")
ffi.cdef[[int usleep(unsigned int);]]
ffi.C.usleep(300000) -- Keep the native worker pending long enough to test cancellation.
assert(loadfile(SCRIPT))("--scan-worker", ...)
'''.replace("SCRIPT", json.dumps(str(repo / "lan_dashboard.lua"))))
        driver.write_text(lua_path + '''
local real_time = os.time
os.time = function(value)
    if value then return real_time(value) end
    local file = assert(io.open(CLOCK, "r"))
    local timestamp = tonumber(file:read("*a")); file:close()
    return timestamp
end
'''.replace("CLOCK", json.dumps(str(clock))) + 'local lan = require("lan_dashboard")\nlan.run_web_server(PORT, '
                          '{worker_command = {"luajit", WORKER}, probe_worker_command = {"luajit", PROBE_WORKER}})\n'
                          .replace("PORT", str(port)).replace(
                              "PROBE_WORKER", json.dumps(str(port_worker))
                          ).replace("WORKER", json.dumps(str(worker))))
        env = dict(os.environ, LAN_INVENTORY_FILE=str(inventory))
        output = root / "server.log"
        with output.open("w") as log:
            server = subprocess.Popen(
                ["luajit", str(driver)], cwd=root, env=env, stdout=log,
                stderr=log
            )
            base = f"http://127.0.0.1:{port}"

            def request(path, method="GET", data=None):
                started = time.monotonic()
                req = urllib.request.Request(base + path, method=method,
                    data=json.dumps(data).encode() if data is not None
                    else None)
                with urllib.request.urlopen(req, timeout=2) as response:
                    body = response.read().decode()
                    status = response.status
                elapsed = time.monotonic() - started
                assert elapsed < 0.5, f"HTTP blocked for {elapsed:.3f}s: {path}"
                return (
                    status,
                    json.loads(body) if path.startswith("/api/") else body
                )

            def wait_state(states):
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    status = request("/api/scan")[1]["scan"]
                    if status["state"] in states:
                        return status
                    time.sleep(0.03)
                raise AssertionError(f"Scan did not reach {states}: {status}")

            try:
                for _ in range(50):
                    try:
                        request("/")
                        break
                    except OSError:
                        if server.poll() is not None:
                            raise AssertionError(output.read_text())
                        time.sleep(0.02)
                else:
                    raise AssertionError("Server did not start")
                initial = request("/api/devices")[1]
                assert initial["scan"]["state"] == "running"
                assert initial["devices"][0]["last_seen"] == 200
                code, duplicate = request("/api/scan", "POST")
                assert (
                    code == 202
                    and duplicate["scan"]["id"] == initial["scan"]["id"]
                )
                time.sleep(0.15)
                progress = request("/api/scan")[1]["scan"]
                assert progress["total"] == 254 and progress["completed"] > 0
                request("/api/stats")
                request("/api/ping?ip=127.0.0.1")
                cancel_started = time.monotonic()
                request("/api/scan/cancel", "POST")
                cancelled = wait_state({"cancelled"})
                assert time.monotonic() - cancel_started < 0.8
                assert inventory.read_text() == original
                assert request("/api/events")[1]["events"] == []
                assert (
                    request("/api/devices")[1]["devices"][0]["last_seen"] == 200
                )
                assert (
                    request("/api/scan/cancel", "POST")[1]["scan"]["state"]
                    == "cancelled"
                )

                code, restart = request("/api/scan", "POST")
                assert code == 202 and restart["scan"]["id"] > cancelled["id"]
                assert (
                    wait_state({"completed", "failed"})["state"] == "completed"
                )
                completed = request("/api/devices")[1]
                assert completed["devices"][0]["first_seen"] == 100
                assert completed["devices"][0]["last_seen"] > 200
                assert (
                    json.loads(inventory.read_text())["devices"]
                    == completed["devices"]
                )
                device_id = completed["devices"][0]["id"]
                assert (
                    not completed["devices"][0]["trusted"]
                    and completed["devices"][0]["tags"] == []
                )

                def invalid_metadata(payload, expected):
                    before = inventory.read_text()
                    try:
                        request("/api/device/meta", "POST", payload)
                    except urllib.error.HTTPError as error:
                        assert error.code == expected
                        assert json.loads(error.read())["status"] == "error"
                    else:
                        raise AssertionError("Invalid metadata was accepted")
                    assert inventory.read_text() == before

                invalid_metadata(
                    {"id": device_id, "trusted": "true", "tags": []}, 400
                )
                invalid_metadata(
                    {"id": device_id, "trusted": True, "tags": ["bad\nlabel"]},
                    400
                )
                invalid_metadata(
                    {
                        "id": "mac:00:11:22:33:44:55", "trusted": True,
                        "tags": []
                    },
                    404
                )

                def wait_probe(states):
                    deadline = time.monotonic() + 8
                    while time.monotonic() < deadline:
                        status = request("/api/probe/status")[1]["probe"]
                        if status["state"] in states:
                            return status
                        time.sleep(0.02)
                    raise AssertionError(
                        f"Port probe did not reach {states}: {status}"
                    )

                scope = "5000-6000%2C8000-9000"
                before_probe = inventory.read_text()
                code, accepted = request(
                    f"/api/probe?ip=127.0.0.1&ports={scope}"
                )
                assert code == 202 and accepted["probe"]["total"] == 2002
                request("/api/devices"); request("/api/stats")
                request("/api/probe/cancel", "POST")
                assert wait_probe({"cancelled"})["state"] == "cancelled"
                assert inventory.read_text() == before_probe

                listeners = []
                try:
                    for candidate in [5000, 6000, 8000, 8500, 9000]:
                        listener = socket.socket()
                        try:
                            listener.bind(("127.0.0.1", candidate))
                            listener.listen(4)
                            listeners.append(listener)
                        except OSError:
                            # Existing services are left alone.
                            listener.close()
                    expected_ports = {
                        listener.getsockname()[1] for listener in listeners
                    }
                    assert expected_ports.intersection({6000, 8500, 9000}), (
                        "No test service available beyond the old range cap"
                    )
                    request("/api/scan", "POST")
                    code, accepted = request(
                        f"/api/probe?ip=127.0.0.1&ports={scope}"
                    )
                    assert code == 202
                    try:
                        request(f"/api/probe?ip=127.0.0.1&ports={scope}")
                    except urllib.error.HTTPError as error:
                        assert error.code == 409
                        error.read()
                    else:
                        raise AssertionError(
                            "Concurrent range probe was accepted"
                        )
                    request("/api/stats")
                    done = wait_probe({"completed", "failed"})
                    assert done["state"] == "completed", done
                    assert done["completed"] == done["total"] == 2002
                    assert expected_ports.issubset(
                        {p["port"] for p in done["ports"]}
                    )
                    assert (
                        wait_state({"completed", "failed"})["state"]
                        == "completed"
                    )
                    current_ports = request(
                        "/api/devices"
                    )[1]["devices"][0]["ports"]
                    assert expected_ports.issubset(
                        {p["port"] for p in current_ports}
                    )
                finally:
                    for listener in listeners:
                        listener.close()

                for invalid in ["65536", "9000-8000", "1-65535", "80foo"]:
                    before_invalid = inventory.read_text()
                    try:
                        request(f"/api/probe?ip=127.0.0.1&ports={invalid}")
                    except urllib.error.HTTPError as error:
                        assert error.code == 400
                        assert json.loads(error.read())["status"] == "error"
                    else:
                        raise AssertionError("Invalid ports were accepted")
                    assert inventory.read_text() == before_invalid

                # Rename and probe remain usable, and their updates survive
                # publication.
                request("/api/scan", "POST")
                request(
                    "/api/rename", "POST",
                    {"ip": "127.0.0.1", "name": "Renamed during scan"}
                )
                metadata = request(
                    "/api/device/meta", "POST",
                    {"id": device_id, "trusted": True,
                    "tags": [" Office ", "Storage", "office", "日本 <camera>"]})[1]["device"]
                assert (
                    metadata["trusted"]
                    and metadata["tags"] == ["Office", "Storage", "日本 <camera>"]
                )
                with socket.socket() as service:
                    service.bind(("127.0.0.1", 0))
                    service.listen(2)
                    service_port = service.getsockname()[1]
                    probed = request(
                        f"/api/probe?ip=127.0.0.1&ports={service_port}"
                    )[1]
                    assert any(
                        p["port"] == service_port for p in probed["ports"]
                    )
                assert (
                    wait_state({"completed", "failed"})["state"] == "completed"
                )
                edited = request("/api/devices")[1]["devices"][0]
                assert edited["hostname"] == "Renamed during scan"
                assert any(p["port"] == service_port for p in edited["ports"])
                assert edited["trusted"] and edited["tags"] == metadata["tags"]
                assert any(
                    e["type"] == "port_detected" and e["port"] == service_port
                    for e in request("/api/events")[1]["events"]
                )
                request(f"/api/probe?ip=127.0.0.1&ports={service_port}")
                events = request("/api/events")[1]["events"]
                assert (
                    events[-1]["type"] == "port_closed"
                    and events[-1]["port"] == service_port
                )
                assert json.loads(inventory.read_text())["events"] == events

                # A fragmented JSON body is collected before parsing; escaped
                # tags survive.
                payload = json.dumps(
                    {
                        "id": device_id, "trusted": True,
                        "tags": ['Office "quoted"', "日本"]
                    }
                ).encode()
                with socket.create_connection(
                    ("127.0.0.1", port), timeout=2
                ) as client:
                    client.sendall(
                        b"POST /api/device/meta HTTP/1.1\r\n"
                        b"Host: localhost\r\nContent-Length: "
                        +
                        str(len(payload)).encode() + b"\r\n\r\n" + payload[:10])
                    time.sleep(0.03)
                    client.sendall(payload[10:])
                    chunks = []
                    while chunk := client.recv(4096):
                        chunks.append(chunk)
                raw = b"".join(chunks)
                assert raw.startswith(b"HTTP/1.1 200 OK")
                assert (
                    json.loads(raw.split(b"\r\n\r\n", 1)[1])["device"]["tags"]
                    == ['Office "quoted"', "日本"]
                )

                control.write_text("fail")
                before_failure = inventory.read_text()
                request("/api/scan", "POST")
                failed = wait_state({"failed"})
                assert failed["error"] == "Deliberate worker failure"
                assert inventory.read_text() == before_failure
                request("/")
                assert "Expected slow worker error" in output.read_text()
                control.write_text("complete")
                request("/api/scan", "POST")
                request("/api/scan/cancel", "POST")
                wait_state({"cancelled"})

                # Advance the server clock to exercise automatic scans without a
                # minute-long sleep.
                previous_id = request("/api/scan")[1]["scan"]["id"]
                set_clock(1061)
                automatic = wait_state({"running"})
                assert automatic["id"] > previous_id
                request("/api/stats")
                request("/api/scan/cancel", "POST")
                auto_cancelled = wait_state({"cancelled"})
                set_clock(1062)
                time.sleep(0.1)
                latest = request("/api/scan")[1]["scan"]
                assert (
                    latest["id"] == auto_cancelled["id"]
                    and latest["state"] == "cancelled"
                )
                # Reload from disk through a new server, while its startup scan
                # is still pending.
                server.terminate(); server.wait(timeout=3)
                server = subprocess.Popen(
                    ["luajit", str(driver)], cwd=root, env=env, stdout=log,
                    stderr=log
                )
                for _ in range(50):
                    try:
                        reloaded = request("/api/devices")[1]
                        break
                    except OSError:
                        time.sleep(0.02)
                assert reloaded["devices"][0]["trusted"]
                assert (
                    reloaded["devices"][0]["tags"] == ['Office "quoted"', "日本"]
                )
                assert request("/api/events")[1]["events"] == events
                request("/api/scan/cancel", "POST"); wait_state({"cancelled"})
            finally:
                server.terminate()
                try:
                    server.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()
        print("Live HTTP: full port ranges/cancellation, scan lifecycle, timeline, tags, validation, and persistence PASS")


if __name__ == "__main__":
    main()
