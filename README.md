# 🧪 lualab

```
| |_   _  __ _  | | __ _| |__  
| | | | |/ _` | | |/ _` | '_ \ 
| | |_| | (_| | | | (_| | |_) |
|_|\__,_|\__,_| |_|\__,_|_.__/ 
```

A LuaJIT playground for terminal tools, local web apps, games, graphics, and
systems programming through FFI, alongside C++ embedding examples using LuaBridge.

## 🍃 Leaf Wiki

A local Markdown notebook with browser editing, wiki links, search, backlinks,
autosave, and pasted images. Choose a notebook folder, including a locally
available Google Drive folder:

```sh
luajit wiki_web.lua --data-dir "/path/to/Leaf Wiki" --save-config
```

Open **http://127.0.0.1:8115**. The server accepts connections from this computer
only; add `--host 0.0.0.0` and allow TCP port `8115` through the firewall for LAN
access. Leaf Wiki has no login, so only enable LAN access on a trusted network.
See [Web apps](#-web-apps-ports-and-how-to-run-them) for the other apps and
[the Leaf Wiki guide](wiki_web/README.md) for details.

## 🧰 Prerequisites

Ensure you have the following installed on your system:

- `g++` (C++11 or later)
- `make`
- `libreadline-dev`

## 🚀 Getting Started

### 1. 📥 Clone the repository

This project uses submodules for LuaJIT and LuaBridge. Clone with the `--recurse-submodules` flag:
```bash
git clone --recurse-submodules https://github.com/skyera/lualab.git
cd lualab
```
If you have already cloned the repository, initialize submodules with:
```bash
git submodule update --init --recursive
```

### 2. 🔨 Build

Run `make` to build all binaries. This will automatically build the LuaJIT submodule if it hasn't been built yet.
```bash
make
```

### 3. ▶️ Run

- **Interactive Shell (with C++ bindings):**
  ```bash
  ./demo_luabridge
  ```
- **Execute a script:**
  ```bash
  ./demo_luabridge scratch_lua_features.lua
  ```
- **Run other examples:**
  ```bash
  ./demo_custom_userdata   # Creating custom C types for Lua
  ./demo_stack_api        # Low-level Lua stack manipulation
  ./demo_repl             # Simple interactive REPL
  ```

- **Run FFI Examples (requires LuaJIT):**
  ```bash
  luajit ffi_duplicates.lua ~/Downloads ~/Pictures  # Find exact duplicate files (Windows / Linux)
  ./LuaJIT/src/luajit ffi_system_info.lua   # Rich POSIX system diagnostics, hardware specs & memory benchmark (--compact, --json, --bench)
  ./LuaJIT/src/luajit ffi_advanced_demo.lua
  ./LuaJIT/src/luajit ffi_sqlite_demo.lua   # In-memory SQLite3 FFI engine & benchmark
  luajit ffi_log_explorer.lua             # Browse current directory; Enter opens logs, Backspace goes up
  luajit ffi_log_explorer.lua app.log worker.log # Windows/Linux: follow, filter, severity, bookmarks
  luajit ffi_asteroids.lua                 # Linux terminal Asteroids (A/D rotate, W thrust, Space fire; --snapshot, --test)
  ./LuaJIT/src/luajit ffi_game_snake.lua    # Real-time terminal Snake game via POSIX FFI
  ./LuaJIT/src/luajit ffi_image_terminal_demo.lua  # Fast C image generation & terminal truecolor viewer
  luajit ffi_thumbnailer.lua [dir] [--max WxH] [--cols N]    # Interactive TUI thumbnail browser (PgUp/PgDn, lazy-load, cache)
  ./LuaJIT/src/luajit view_image_terminal.lua <image.png|jpg|ppm>  # Terminal image viewer with auto-scaling
  ./LuaJIT/src/luajit pix.lua [dir]                                # Interactive terminal image gallery & viewer (defaults to '.')
  ./LuaJIT/src/luajit gallery_portrait.lua  # Dynamic procedural portrait gallery with interactive selection
  ./LuaJIT/src/luajit ffi_3d_viewer.lua     # Real-time interactive 3D polygonal mesh engine with Z-buffer shading
  ./LuaJIT/src/luajit ffi_fractal_explorer.lua # Real-time truecolor mathematical fractal explorer (Mandelbrot, Julia, etc.)
  ./LuaJIT/src/luajit ffi_image_filter_studio.lua # Interactive Photoshop/Lightroom-style image processing & filter studio
  ./LuaJIT/src/luajit todo_tui.lua         # Interactive keyboard-driven Todo TUI with modal dialogs & categories
  luajit dictionary_web/app.lua         # Wordbook web app: local dictionary, dict.cn, Youdao, SQLite journal & review
  luajit download_dict.lua              # Download and import the offline Wordset dictionary if needed
  ./LuaJIT/src/luajit ffi_tetris.lua        # Classic Tetris terminal game in pure LuaJIT FFI (or: ./tetris.lua)
  ./LuaJIT/src/luajit ffi_chinese_chess.lua # Chinese Chess (Xiangqi) engine with Alpha-Beta AI & ANSI/ASCII TUI
  ./LuaJIT/src/luajit ffi_chip8.lua        # Retro Chip-8 CPU emulator & VM with 7 built-in classic games
  ./LuaJIT/src/luajit ffi_falling_sand.lua # Interactive Falling Sand & Cellular Physics Sandbox (Truecolor & Mouse)
  ./LuaJIT/src/luajit ffi_verlet_cloth.lua # Interactive Verlet cloth & rope simulator (drag, cut, pause)
  ./LuaJIT/src/luajit ffi_demoscene_studio.lua # Classic 1990s Demoscene Effects Studio (DOOM Fire, Plasma, Comanche Voxel, Starfield, Matrix)
  ./LuaJIT/src/luajit ffi_wolf3d_raycaster.lua # Wolfenstein-style 3D Raycasting Engine (DDA, Textures, Doors, Sprites & Weapons)
  ./LuaJIT/src/luajit ffi_game_2048.lua    # 2048 sliding-tile puzzle game & automated Expectimax AI solver
  ./LuaJIT/src/luajit ffi_image_defect_detector.lua --demo # Optical defect inspector & dynamic PCB image diff engine
  ./LuaJIT/src/luajit ffi_wafer_d2d_inspector.lua # Semiconductor 300mm wafer Die-to-Die (D2D) inspection & KLARF exporter
  ./LuaJIT/src/luajit ffi_midi_keyboard.lua       # Real-time interactive synthesizer, visual piano keyboard & oscilloscope
  ./LuaJIT/src/luajit ffi_elf_inspector.lua <bin> # Interactive ELF binary analyzer, symbol inspector & disassembler
  ./LuaJIT/src/luajit ffi_binscope.lua <file>     # Unknown-binary structure explorer: layout map with header, record tables & fields found automatically
  ./LuaJIT/src/luajit codefind.lua index .        # High-performance local code & document search engine (SQLite FTS5)
  ./LuaJIT/src/luajit luatop.lua                  # Professional terminal system & process monitor (CPU, GPU, Net, Tree)
  ./LuaJIT/src/luajit enigma.lua                  # WWII Enigma cipher machine simulator & glowing lampboard TUI
  ./LuaJIT/src/luajit lan_dashboard.lua           # Real-time LAN device radar & glassmorphic web dashboard (--port 8888, --scan-only)
  ```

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

  Inventory checks: `luajit test_lan_inventory.lua`,
  `luajit test_lan_dashboard.lua`, and `node test_lan_dashboard_ui.js`.

  Web scans run in a separate LuaJIT worker, including startup and automatic
  scans. The dashboard polls progress every 500 ms and offers **Cancel scan**;
  the current inventory stays visible until a completed scan replaces it.
  Cancellation or worker failure preserves the current inventory. Renames and
  port probes made during a scan survive completion. CLI `--scan-only` and
  `--json` scans remain synchronous.

  `POST /api/scan` now returns **202 Accepted** with a `scan` job object instead
  of waiting for device results. Duplicate starts return the current job.
  Poll `GET /api/scan` for `state`, `phase`, `completed`, and `total`, then fetch
  `/api/devices` after `state` becomes `completed`. Use
  `POST /api/scan/cancel` to stop a running job. `/api/devices` also includes
  the job status. Job states are `idle`, `running`, `cancelling`, `cancelled`,
  `completed`, and `failed`. The discovery count covers addresses sent an ARP
  priming packet; the device phase checks entries discovered in the neighbor cache.

  Worker checks: `luajit test_lan_scan_job.lua` and
  `python3 test_lan_dashboard_scan.py` (POSIX live HTTP harness).

  **Changes** shows the latest 1,000 discoveries, IP changes, and port
  observations, saved with the inventory. First-time reachable ports appear as
  **Port detected**; subsequent probes can report **Port opened** or
  **Port no longer reachable**. Only ports actually checked by a probe can change
  their recorded state. Scans that skip probing and cancelled scans do not create
  port events. Standard probes preserve services outside their scan scope.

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
  Feature checks: `luajit test_lan_inventory_features.lua`.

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
  return 409. Parser checks: `luajit test_lan_ports.lua`.

- **🧪 Run Unit Tests:**
  ```bash
  make test
  # or directly:
  ./LuaJIT/src/luajit test_ffi_suite.lua
  ```

## 🐞 Debugging

`luadbg.lua` runs any LuaJIT script under the vendored
[debugger.lua](https://github.com/slembcke/debugger.lua) (MIT), with no
changes to the script:

```bash
luajit luadbg.lua script.lua [args...]             # stop at the first line
luajit luadbg.lua --on-error script.lua [args...]  # stop where an error is raised
luajit luadbg.lua --where 5 script.lua             # 5 lines of context per stop
```

Every stop prints the location and the source around it, with `=>` on
the line about to run (2 lines of context by default; `--where 0` turns
it off, and `w N` shows N lines on demand).

The wrapper turns the JIT off (stepping needs it), sets `arg[0]` to the
script, and puts the script's directory on `package.path`, so it works from
any working directory. To stop at a specific line instead, add
`require("debugger")()` there (remove it before committing).

**Install as a command** (Linux/macOS `~/bin`, Windows `C:\app\bin`):

```bash
luajit deploy.lua --app luadbg     # copies debugger.lua, luadbg_tui.lua, termkit.lua
luadbg script.lua [args...]        # then from any directory
```

On Windows the plain and `--on-error` modes are pure Lua and need no
extra setup; `--tui` is refused there (it needs a POSIX terminal), script
paths must use characters from the system code page (LuaJIT opens files
through the ANSI API), and colors appear only when `TERM` is set (e.g.
Git Bash). `LUADBG_LUAJIT` selects the luajit the launcher runs.

| Command | Action |
|---|---|
| `n` / `s` / `f` | next line (step over) / step into / finish function |
| `c` | continue to the next breakpoint |
| `p expr` / `e stmt` | print an expression / run a statement |
| `l` / `w` / `t` | locals / source around the line / backtrace |
| `d` / `u` | inspect the caller's frame / go back toward the current one |
| `h` / `q` | help / quit |

Set `DBG_NOCOLOR=1` for plain output. With `--on-error` or `--tui` the
script runs inside `xpcall`, so scripts that detect "am I main?" by stack
depth (`pcall(debug.getlocal, 4, 1)`, e.g. `codefind.lua`) see themselves
as required and skip their main block; use the default mode for those.

### Two-pane TUI (`--tui`)

```bash
luajit luadbg.lua --tui script.lua [args...]
```

```
 oop_todo.lua:103  in method 'done'                     [stopped]
 101    function Todo:done(index)
 102        local position, err = find_task_position(self, index)
 103 ▶      if not position then
─ output ─────────────────────────────────────────────────────────
 dbg> p position
 position => 9
──────────────────────────────────────────────────────────────────
 dbg> █
 Enter run (empty = repeat)  Up/Down history  PgUp/PgDn scroll source
```

The top pane follows the current line (and `d`/`u`, but not `t`); the
log below holds debugger output and the program's `print`/`io.write`
output; commands are typed on the input line, with Up/Down history. When
the program calls `io.read()`, the prompt changes to `input>` and the line
goes to the program. After the program ends, press a key to leave; its
output is printed again on the normal screen. `q` or Ctrl-C quits.

The source pane is syntax highlighted by `lua_highlight.lua` (keywords,
strings, numbers, comments, `nil`/`true`/`false`/`self`, standard
globals; long strings and `--[[ ]]` comments across lines) in the
terminal's own 16-color palette, with a grey background on the current
line. Three themes are built in:

| Theme | For | Colors |
|---|---|---|
| `dark` (default) | dark backgrounds | bright variants: keywords magenta, builtins cyan, strings green, numbers yellow, constants red |
| `light` | light backgrounds | standard colors (numbers cyan instead of yellow), light grey current line |
| `plain` | no color | current line in reverse video |

Choose one with `--theme NAME`, or set a default with `LUADBG_THEME`.
Precedence: `--theme`, then `NO_COLOR` / `DBG_NOCOLOR` (plain), then
`LUADBG_THEME`, then `dark`. An unknown `LUADBG_THEME` is reported and
`dark` is used. Press Ctrl-T in the TUI to cycle the themes; the header
shows the active one (`[stopped · dark]`).

Limits: POSIX terminals only (uses `termkit.lua`; refused on Windows and
when stdin/stdout is not a TTY). Only `print`, `io.write` and line reads
with `io.read()` are routed through the TUI; direct `io.stdout:write` /
`io.stdin:read` bypass it, and scripts that are TUIs themselves cannot run
inside it.

## 🧹 Maintenance

- **Remove binaries:** `make clean`
- **Remove binaries and clean submodules:** `make clean-all`

## 📚 Reference

* [LuaBridge](https://github.com/vinniefalco/LuaBridge)
* [LuaJIT](https://github.com/LuaJIT/LuaJIT)
* [Lua Quick Start Guide](https://github.com/PacktPublishing/Lua-Quick-Start-Guide)
* [Awesome Lua](https://github.com/LewisJEllis/awesome-lua)
* [lua-users.org](http://lua-users.org/)

### 📜 Deploy the log explorer

```bash
luajit deploy.lua --app logexplorer
logexplorer                 # Browse the current directory
logexplorer app.log         # Follow a log file
```

The default install location is `~/bin` on Linux and `C:\app\bin` on Windows.

### 📖 Deploy the Markdown viewer

With LuaJIT on PATH, run from this repository on Linux or native Windows:

```text
luajit deploy.lua --app mdview
mdview
mdview docs/
mdview README.md
mdview --no-pager README.md
mdview --gui docs/          # native Windows GUI with the Markdown tree
```

The installer creates `mdview.lua` and an executable `mdview` launcher in
`~/bin` on Linux. On Windows it creates `mdview.lua`, `mdview.cmd` for Command
Prompt/PowerShell, and a shell launcher for Git Bash/MSYS in `C:\app\bin`.
Add that directory to PATH, or invoke the launcher by its full path. In
PowerShell, use `& "C:\app\bin\mdview.cmd" README.md`.

Use `--dir "path with spaces"` to choose another installation directory, or
`--check` to preview without writing. `--app all` also includes `mdview`.
The launcher uses LuaJIT from PATH; set `MDVIEW_LUAJIT` to choose another
runtime. Install on each target OS so the fallback runtime path is local.
`--os windows --dir staging` can generate Windows launchers on Linux for inspection.

The Windows pager requires a Windows 10+ console with VT support, such as
Windows Terminal. ImageMagick or ffmpeg is optional for PNG/JPEG/GIF/WebP
images; `--no-images` disables image decoding.

With no argument, `mdview` opens a file tree in the current directory. A directory
argument opens that folder's tree; a file argument opens the document directly
with the tree hidden. Folders use 📁/📂 icons and Markdown files use 📄. The tree
lists directories and `.md`/`.markdown` files, loads folders when expanded, and
omits hidden entries and directory links. Press `f` to toggle the tree and `Tab`
to switch panes. Narrow terminals show one pane at a time.

| Tree key | Action |
| --- | --- |
| `j` / `k`, ↓ / ↑ | Move down / up |
| `h` / ← | Collapse a folder or select its parent |
| `l` / →, Enter | Expand a folder, enter an expanded folder, or open a file |
| `gg` / `G` | Select the first / last visible entry |
| `Ctrl-d` / `Ctrl-u` | Move half a page down / up |
| `r` | Refresh the selected folder (or the selected file's parent) |
| `?` | Open help |
| Esc | Return focus to the document |

Opening another file preserves each unchanged document's reading position and
search state for the current session. An unreadable file or directory displays
an error without replacing the current document. In the document pane, press
`t` for the heading outline, `/` to search, `h` for help, and `q` to quit.
Use `mdview --snapshot 100x24 docs/` to inspect the tree without an interactive terminal.

On Windows, `mdview --gui [FILE|DIR]` opens a native window built directly on the
Windows SDK through LuaJIT FFI (`user32`/`gdi32`/`comctl32`/`shell32`), with no
extra libraries or DLLs to ship. The window follows the current Windows theme
(light system colors, not the terminal palette); `--theme` applies to the pager
only and is rejected with `--gui`.

The file list is the real Windows tree control (`SysTreeView32`), with the
standard Explorer folder and file icons taken from the shell system image list.
Click to select, double-click a folder to expand it, double-click a Markdown
file or press Enter to open it. Folders load lazily the first time they are
expanded, Tab switches between the tree and the document, and the mouse wheel,
arrow/Page/Home/End keys or the scrollbar move the document. The right pane
renders Markdown with GDI at the current width, so the window is resizable and
re-wraps the document to the new width. Images referenced by the document
(`![alt](file.png)`) are decoded with GDI+ (PNG, JPEG, GIF and BMP, no extra
DLLs) and painted into the page at the column width with their aspect ratio
kept; `--no-images` draws text placeholders instead, and unreadable files fall
back to the same placeholder with the reason. Clicking a web link
(`http`, `https` or `mailto`) in the document opens it in the default browser
through the shell; other link targets are ignored.

Deployment checks: `python3 test_deploy_mdview.py` (or `python` on Windows).
Browser checks: `luajit test_mdview.lua`, `luajit test_mdview_gui.lua`,
`python3 test_mdview_browser.py`, and `python3 test_mdview_pty.py`
(Linux terminal integration).

### 👀 gitglance: all your git repos on one page

A read-only [Luvit](https://luvit.io) web server that shows branch, changes, sync
state and last commit for every repo below the given folders. It never fetches or
changes a repo.

```bash
luvit gitglance/server.lua ~/projects           # http://127.0.0.1:8117, this computer only
luvit gitglance/server.lua --public ~/projects  # other devices too, with a password
luajit deploy.lua --app gitglance               # install the `gitglance` command
```

Click a repo to browse the last commit's files, copy or download them, see your
uncommitted changes, and list unpushed commits. Files git does not track yet are
only named. Run with `--help` for all options.

`--public` prints a new password at each start; set `GITGLANCE_PASSWORD` (at least
8 characters) to choose your own. The connection is plain HTTP, so use it only on
networks you trust. `--no-login` removes the password and turns off reading source
files unless you add `--browse`. Avoid scanning repos you do not trust: git can run
content filters named in a repo's own configuration.

Checks: `python3 gitglance/test_server.py`, `luajit gitglance/test_changes.lua` and
the other `gitglance/test_*.lua` files.

### 🌐 Web apps: ports and how to run them

Run these from the repository root, then open `http://127.0.0.1:<port>`. Ctrl-C
stops the server. `luvit luvit_web.lua` lists the first seven apps and their
ports.

These run on LuaJIT alone or on [Luvit](https://luvit.io):

| Port | App | With LuaJIT | With Luvit |
|---|---|---|---|
| 8101 | Code search ¹ | `luajit codefind_web.lua` | `luvit luvit_web.lua codefind` |
| 8103 | Wordbook and dictionary | `luajit dictionary_web/app.lua` | `luvit luvit_web.lua dictionary` |
| 8106 | LAN device dashboard ¹ | `luajit lan_dashboard.lua` | `luvit luvit_web.lua lan` |
| 8107 | LAN file drop and clipboard ¹ | `luajit landrop_web.lua` | `luvit luvit_web.lua landrop` |
| 8109 | Media gallery ¹ | `luajit pix-web.lua ~/Pictures` | `luvit luvit_web.lua pix ~/Pictures` |
| 8115 | Leaf Wiki notebook | `luajit wiki_web.lua` | `luvit luvit_web.lua wiki` |
| 8116 | YouTube player | `luajit yt-web.lua` | `luvit luvit_web.lua yt` |

To run the Luvit versions from any directory, install the `luaweb` command. It
needs `luvit` on `PATH`; the LAN dashboard's scans also need `luajit`.

```bash
luajit deploy.lua --app luaweb   # installs to ~/bin; choose another with --dir
luaweb                           # list the apps and their ports
luaweb wiki                      # same as: luvit luvit_web.lua wiki
luaweb pix --port 9000 ~/Pictures
```

The installed dictionary keeps its own word list in
`~/bin/luaweb_app/dictionary_web/wordbook.db`; use `--db PATH` to share an
existing one. Deploying again updates the apps and keeps that file.

These need Luvit:

| Port | App | Command |
|---|---|---|
| 8100 | Chat (also raw TCP on 4000) | `luvit chat.lua` |
| 8102 | Image cutline analyzer | `luvit cutline/server.lua` |
| 8104 | Dropnote | `luvit dropnote/dropnote.lua` |
| 8105 | HTTP request catcher | `luvit hookbin/hookbin.lua` |
| 8108 | My Notes ¹ | `luvit notes_app/server.lua` |
| 8110 | Shared pixel canvas | `luvit pixel_live/server.lua` |
| 8111 | Pomodoro timer | `luvit pomodoro_live/server.lua` |
| 8112 | Quick notes | `luvit quick_notes/server.lua` |
| 8113 | SSH terminal | `luvit ssh_term/server.lua` |
| 8114 | System monitor | `luvit sysmon_live/server.lua` |
| 8117 | Git repo status | `luvit gitglance/server.lua ~/projects` |

¹ Other devices on your network can reach this app by default. The rest accept
connections from this computer only.

**Port**: add `--port N`, for example `luajit wiki_web.lua --port 9000`. Chat, My
Notes, the Pomodoro timer and Quick notes have fixed ports.

**Network access**: `--host 127.0.0.1` keeps landrop, pix and every
`luvit_web.lua` app on this computer. The LuaJIT versions of code search and the
LAN dashboard always listen on all interfaces. To open an app to other devices,
use `--host 0.0.0.0` for the dictionary, wiki and SSH terminal, `--lan` for the
YouTube player, and `--public` for the other Luvit apps except Chat. Do this only
on networks you trust.

**See what is running** (Linux):

```bash
ss -ltnp | grep -E ':(4000|81[01][0-9])\b'
```

**LuaJIT or Luvit?** Both run the same app code with the same default port, so
give one another `--port` to run both. Under Luvit, uploads, downloads and
dictionary lookups do not block other clients; searches, port probes and YouTube
lookups still do. Under Luvit the LAN dashboard takes only `--port` and `--host`;
the other apps take the same options as their LuaJIT script.

Checks: `python3 test_luvit_web.py`, `python3 test_landrop_web_http.py` and
`python3 test_web_shell_safety.py`.

### 🔎 Duplicate-file finder

`ffi_duplicates.lua` is a standalone script that recursively scans files or
directories using Linux libc FFI (`statx`, `opendir`, `read`) or native Windows
APIs. Both backends and JSON output are included in the same script, with no
additional Lua modules or external commands required. It groups candidates by size, computes a streaming
hash, and confirms every match byte-for-byte. It never deletes or modifies files.

```bash
luajit ffi_duplicates.lua ./photos ./backup
luajit ffi_duplicates.lua --tui ./photos ./backup
luajit ffi_duplicates.lua --min-size=1048576 .
luajit ffi_duplicates.lua --json . > duplicates.json
luajit ffi_duplicates.lua -- ./-unusual-directory
luajit test_ffi_duplicates.lua
```

On Windows, use native Windows LuaJIT (no WSL needed):

```powershell
luajit ffi_duplicates.lua "C:\Users\Alice\Downloads" "D:\Backup"
luajit ffi_duplicates.lua --json "C:\Users\Alice\Pictures"
```

Windows paths and command-line arguments use Unicode Win32 APIs, including
extended-length drive and UNC paths. Symlinks, junctions, and other reparse
points are skipped, including cloud placeholders with reparse attributes.

With no paths, it scans the current directory. Hidden files and empty files are
included; `--min-size=1` excludes empty files. Symlinks and special files are
skipped, and repeated roots and hard links are counted once by device/inode.
Output is sorted by descending file size and then path. Text output quotes paths
so control characters cannot affect the terminal. JSON contains `groups`
(`size`, `paths`), `files`, `redundant_bytes`, `skipped_links`, and `errors`.

For Linux filenames containing invalid UTF-8, JSON display paths substitute
U+FFFD for invalid bytes. The affected group also includes `paths_hex`, a parallel
array encoding the original bytes of every path. Error records similarly add
`path_hex` or `message_hex` when needed. Decode hex to recover the exact bytes;
valid Unicode paths keep their existing representation.

Use `--tui` in an interactive Linux terminal or Windows console to browse
duplicate groups sorted by redundant bytes. Wide terminals show groups and files
side by side; narrow terminals show the active pane. Arrow keys or `j`/`k` move,
Tab switches panes, Page Up/Down and Home/End navigate, `/` filters paths, Space
marks groups, Enter opens scrollable full-path details, and `!` opens scan errors.
Escape returns from a view or cancels a prompt; `q` exits. During scanning,
`q`/Escape cancel and Ctrl-C exits with status 130.
Bordered panes align file counts and redundant sizes. A blue selection bar shows
the active item, and the status line counts marked groups. Long paths display
their trailing filename; Enter shows full paths. Help, errors, and scan progress
use the same layout, with a compact fallback for small terminals. Set `NO_COLOR`
to disable colors (also disabled when `TERM=dumb`); borders and selection markers
remain visible.
Press `?` for scrollable help with all keys, filtering instructions, and export
behavior; Enter/Escape returns to the previous view. `--help` (or `-h`) shows
options, Linux/Windows examples, scan behavior, exit codes, and TUI keys.

Press `e` to export marked groups, or the current group when none are marked.
Enter a new JSON filename; existing files are preserved. Scanned files are never
modified. A failed write may leave a partial export file. `--tui` and `--json`
cannot be combined, and redirected terminal input/output is rejected cleanly.

TUI verification commands:

```bash
luajit test_ffi_duplicates_tui.lua
python3 test_ffi_duplicates_tui_pty.py  # Linux: real terminal resize/input/signal checks
```

Requires Windows 8+ with file-ID support, or 64-bit Linux with libc/kernel
support for `statx`. Exit status is 0 for
complete scans (including no duplicates), 1 for filesystem/read errors, and 2
for invalid arguments. Errors appear on stderr and in JSON. Read buffers are
bounded; file metadata and paths are held in memory. Detected changes during
hashing/comparison produce errors, but a scan is not a filesystem snapshot:
rescan quiescent files before taking action. Redundant bytes describe logical
content, not guaranteed disk savings from sparse, compressed, or reflink files.
