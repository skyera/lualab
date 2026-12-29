# lualab

A LuaJIT playground: terminal tools, local web apps, games, graphics and systems
programming through FFI, plus C++ embedding examples using LuaBridge.

- [Getting started](#getting-started)
- [Web apps](#web-apps)
- [Terminal tools](#terminal-tools)
- [Games and demos](#games-and-demos)
- [C++ embedding examples](#c-embedding-examples)
- [Tests and cleanup](#tests-and-cleanup)
- [References](#references)

## Getting started

Most scripts need only `luajit`; run them from the repository root:

```bash
git clone --recurse-submodules https://github.com/skyera/lualab.git
cd lualab
luajit luatop.lua
```

If `luajit` is not installed, build the bundled copy with `make` and use
`./LuaJIT/src/luajit` instead. `make` also builds the C++ examples. It needs
`g++` (C++11 or later), `make` and `libreadline-dev`.

If you cloned without submodules, run `git submodule update --init --recursive`.

## Web apps

Start an app, then open `http://127.0.0.1:<port>`. Ctrl-C stops it.

### App Hub

The hub is one page to start, stop and open all the apps below. It needs Luvit:

```bash
luvit apphub/server.lua          # then open http://127.0.0.1:8119
```

- Apps started in the hub stop when the hub stops.
- It shows apps you started in a terminal as running, but cannot stop them.
- The Git overview searches the folder that contains this repository, and the
  media gallery shows `~/Pictures`. Use `--projects DIR` and `--pictures DIR`
  to change them.
- Only this computer can open the hub, because it starts programs. The file drop
  and My Notes are open to your network, as their cards say. Code search, the
  LAN dashboard and the media gallery are not when you start them in the hub.

To use the hub from other computers and phones, start it with `--public`:

```bash
luvit apphub/server.lua --public    # prints the address and a password
```

- One login covers the hub and all apps started in it, even those that cannot
  be opened to the network themselves. The file drop and My Notes still need no
  password.
- The password is new at each start. Set `APPHUB_PASSWORD` to choose your own.
- Nothing is encrypted, including what you type in the SSH terminal, so use it
  only on networks you trust.
- With a firewall, [open](#network-access) port 8119 and those of the apps, for
  example `sudo ufw allow 8100:8120/tcp`.
- If the address of the computer changes, restart the hub.

### All apps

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
| 8118 | Wafer/die defect inspector | `luvit defectscope/server.lua` |
| 8120 | RSS and Atom feed reader | `luvit feeds/server.lua` |

¹ Other devices on your network can reach this app by default. The rest accept
connections from this computer only.

Guides: [Leaf Wiki](wiki_web/README.md), [dictionary](dictionary_web/README.md),
[LAN dashboard](docs/lan-dashboard.md), [cutline analyzer](cutline/README.md),
[gitglance](gitglance/README.md), [defectscope](defectscope/README.md),
[feed reader](feeds/README.md).

### Ports

Add `--port N` to change the port, for example `luajit wiki_web.lua --port 9000`.
Chat, My Notes, the Pomodoro timer and Quick notes have fixed ports. To run the
LuaJIT and Luvit versions of an app together, give one another port.

To see what is running on Linux:

```bash
ss -ltnp | grep -E ':(4000|81[01][0-9]|8120)\b'
```

### Network access

Only open an app to other devices on networks you trust; most have no login.

| To | Use |
|---|---|
| Keep landrop, pix or any `luvit_web.lua` app on this computer | `--host 127.0.0.1` |
| Open the dictionary, wiki or SSH terminal | `--host 0.0.0.0` |
| Open the YouTube player | `--lan` |
| Open another Luvit app (except Chat and the feed reader) | `--public` |
| Open the App Hub and its apps, with a login | `--public` |

The LuaJIT versions of code search and the LAN dashboard always listen on all
interfaces.

If a Linux firewall is on, also open the app's port. For example, for the wiki on
8115:

```bash
# ufw (Ubuntu, CachyOS)
sudo ufw allow 8115/tcp                 # open
sudo ufw status                         # list open ports
sudo ufw delete allow 8115/tcp          # close

# firewalld (Fedora, RHEL)
sudo firewall-cmd --add-port=8115/tcp      # open until the next reboot
sudo firewall-cmd --list-ports             # list open ports
sudo firewall-cmd --remove-port=8115/tcp   # close
```

With ufw, you can allow only your own network; change the address to match yours:

```bash
sudo ufw allow from 192.168.1.0/24 to any port 8115 proto tcp
```

### Install the Luvit versions

The `luaweb` command runs the first seven apps on Luvit from any directory. It
needs `luvit` on `PATH`; the LAN dashboard's scans also need `luajit`.

```bash
luajit deploy.lua --app luaweb
luaweb                           # list the apps and their ports
luaweb wiki
luaweb pix --port 9000 ~/Pictures
```

The installed dictionary keeps its own word list in
`~/bin/luaweb_app/dictionary_web/wordbook.db`, which later deploys do not touch.
Use `--db PATH` to share an existing one.

## Terminal tools

Run a tool with `luajit <script>`, or install it as a command:

```bash
luajit deploy.lua --app mdview   # one tool
luajit deploy.lua                # everything
luajit deploy.lua --check        # show what would be installed
```

Commands go to `~/bin` on Linux and `C:\app\bin` on Windows; use `--dir` to choose
another directory.

| Command | Script | Purpose |
|---|---|---|
| `binscope` | `ffi_binscope.lua <file>` | Find the structure of an unknown binary file |
| `codefind` | `codefind.lua index .` | Full-text search of code and documents |
| `hwtui` | `hwinfo_tui.lua` | Hardware information |
| `logexplorer` | `ffi_log_explorer.lua [files]` | Follow, filter and bookmark log files |
| `luadbg` | `luadbg.lua script.lua` | [Step debugger](docs/luadbg.md) for LuaJIT scripts |
| `luatop` | `luatop.lua` | System and process monitor |
| `lumina` | `lumina.lua` | Miller-columns file manager |
| `mdview` | `mdview.lua [file\|dir]` | [Markdown viewer](docs/mdview.md) with a file tree |
| `pix` | `pix.lua [dir]` | Image gallery and viewer |
| `weblite` | `weblite.lua` | Vim-style web browser |
| `yt` | `yt.lua` | YouTube and YouTube Music player |

These run from the repository only:

| Script | Purpose |
|---|---|
| `download_dict.lua` | Download and import the offline Wordset dictionary |
| `ffi_duplicates.lua [dirs]` | [Find exact duplicate files](docs/duplicates.md); never deletes any |
| `ffi_elf_inspector.lua <bin>` | ELF analyzer, symbol inspector and disassembler |
| `ffi_system_info.lua` | System diagnostics and memory benchmark |
| `ffi_thumbnailer.lua [dir]` | Thumbnail browser |
| `todo_tui.lua` | Todo list |
| `view_image_terminal.lua <image>` | Show one image |

## Games and demos

Run any of these with `luajit <script>`.

| Script | What it is |
|---|---|
| `ffi_asteroids.lua` | Asteroids (Linux) |
| `ffi_chinese_chess.lua` | Chinese chess with an alpha-beta AI |
| `ffi_chip8.lua` | CHIP-8 emulator with 7 built-in games |
| `ffi_game_2048.lua` | 2048 with an automatic solver |
| `ffi_game_snake.lua` | Snake |
| `ffi_tetris.lua` | Tetris |
| `ffi_wolf3d_raycaster.lua` | Wolfenstein-style 3D raycaster |
| `ffi_3d_viewer.lua` | 3D mesh viewer with Z-buffer shading |
| `ffi_demoscene_studio.lua` | Fire, plasma, voxel, starfield and Matrix effects |
| `ffi_falling_sand.lua` | Falling-sand physics sandbox |
| `ffi_fractal_explorer.lua` | Mandelbrot and Julia explorer |
| `ffi_verlet_cloth.lua` | Cloth and rope simulator |
| `gallery_portrait.lua` | Procedural portrait gallery |
| `ffi_image_filter_studio.lua` | Image filter studio |
| `ffi_image_terminal_demo.lua` | Image generation and truecolor display |
| `ffi_image_defect_detector.lua --demo` | PCB image comparison and defect finder |
| `ffi_wafer_d2d_inspector.lua` | Wafer die-to-die inspection with KLARF export |
| `ffi_midi_keyboard.lua` | Synthesizer, piano keyboard and oscilloscope |
| `enigma.lua` | Enigma machine simulator |
| `ffi_advanced_demo.lua` | FFI techniques |
| `ffi_sqlite_demo.lua` | In-memory SQLite through FFI, with a benchmark |

## C++ embedding examples

Build these with `make`:

| Command | Shows |
|---|---|
| `./demo_luabridge [script.lua]` | LuaBridge bindings; opens a shell without a script |
| `./demo_custom_userdata` | Custom C types for Lua |
| `./demo_stack_api` | The Lua stack API |
| `./demo_repl` | A minimal interactive shell |

## Tests and cleanup

| Command | Action |
|---|---|
| `make test` | Run a core set of Lua tests |
| `make check` | Run every suite; also needs Python, `luvit` and `node` |
| `make lint` | Check changed Lua files with `luacheck` |
| `make clean` | Remove built binaries |
| `make clean-all` | Also clean the LuaJIT build |

## References

- [LuaJIT](https://github.com/LuaJIT/LuaJIT)
- [LuaBridge](https://github.com/vinniefalco/LuaBridge)
- [Lua Quick Start Guide](https://github.com/PacktPublishing/Lua-Quick-Start-Guide)
- [Awesome Lua](https://github.com/LewisJEllis/awesome-lua)
- [lua-users.org](http://lua-users.org/)
