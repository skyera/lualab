# LAN dashboard

```bash
luajit lan_dashboard.lua               # http://127.0.0.1:8106
luajit lan_dashboard.lua --port 9000   # another port
luajit lan_dashboard.lua --scan-only   # print one scan and exit
```

## Device inventory

LAN Dashboard saves its device inventory in `lan_inventory.json` in the working
directory. MAC identities preserve first-seen timestamps and custom names across
IP changes; missing devices remain visible as **Not observed**, with their last
scan observation time. This time means the device appeared in the scan, even if
it did not respond to ping. Saved devices start as **Not yet checked** after a
restart. Scans without port probing preserve previously detected services.
`lan_names.json` remains compatible. Set `LAN_INVENTORY_FILE` to use another
inventory path. Invalid inventories are reported and preserved; repair or move
the file and restart to resume saving. Changed inventories are replaced via a
temporary file, so failed writes leave the previous inventory intact.

Inventory checks: `luajit tests/test_lan_inventory.lua`,
`luajit tests/test_lan_dashboard.lua`, and `node tests/test_lan_dashboard_ui.js`.

## Background scans

Web scans run in a separate LuaJIT worker, including startup and automatic
scans. The dashboard polls progress every 500 ms and offers **Cancel scan**;
the current inventory stays visible until a completed scan replaces it.
Cancellation or worker failure preserves the current inventory. Renames and
port probes made during a scan survive completion. CLI `--scan-only` and
`--json` scans remain synchronous.

`POST /api/scan` returns **202 Accepted** with a `scan` job object instead
of waiting for device results. Duplicate starts return the current job.
Poll `GET /api/scan` for `state`, `phase`, `completed`, and `total`, then fetch
`/api/devices` after `state` becomes `completed`. Use
`POST /api/scan/cancel` to stop a running job. `/api/devices` also includes
the job status. Job states are `idle`, `running`, `cancelling`, `cancelled`,
`completed`, and `failed`. The discovery count covers addresses sent an ARP
priming packet; the device phase checks entries discovered in the neighbor cache.

Worker checks: `luajit tests/test_lan_scan_job.lua` and
`python3 tests/test_lan_dashboard_scan.py` (POSIX live HTTP harness).

## Changes timeline

**Changes** shows the latest 1,000 discoveries, IP changes, and port
observations, saved with the inventory. First-time reachable ports appear as
**Port detected**; subsequent probes can report **Port opened** or
**Port no longer reachable**. Only ports actually checked by a probe can change
their recorded state. Scans that skip probing and cancelled scans do not create
port events. Standard probes preserve services outside their scan scope.

## Trust and tags

Use **Organize** on a device card or table row to mark it trusted and assign
up to eight tags, with 1–64 characters per tag. Trust and tags stay with the
device's MAC identity across IP changes and restarts, including edits made
during a background scan. Devices without a valid MAC use their IP identity.
The **Unrecognized** filter shows devices not marked trusted; tags and search
work in both Devices and Changes. Existing inventories start with empty tags,
no trusted devices, and no retrospective timeline.

`GET /api/events` returns the retained events in recording order.
`POST /api/device/meta` accepts JSON such as
`{"id":"mac:aa:bb:cc:dd:ee:01","trusted":true,"tags":["Office","Storage"]}`.
Device IDs are included in `/api/devices`. Invalid input returns 400, unknown
IDs return 404, and persistence failures return 500 without changing metadata.
Feature checks: `luajit tests/test_lan_inventory_features.lua`.

## Port probes

Device details include optional **5000–6000**, **8000–9000**, and **Both ranges**
TCP probe presets. Endpoints are inclusive: both ranges check 2,002 ports.
Custom probes accept up to 4,096 distinct ports, remove duplicates, and reject
invalid or oversized ranges instead of silently truncating them. Standard
probes keep their existing service list.

Scopes above 64 ports run in an independent background worker. Its progress and
**Cancel port probe** control remain visible when device details are closed;
cancellation preserves existing observations. One large port probe can run
alongside a LAN scan. `GET /api/probe?ip=...&ports=...` returns **202 Accepted**
for large scopes; poll `GET /api/probe/status` and cancel with
`POST /api/probe/cancel`. Completed jobs include reachable `ports`, and known
device results are saved to inventory and timeline. Conflicting large probes
return 409. Parser checks: `luajit tests/test_lan_ports.lua`.
