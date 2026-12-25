# luadbg: step debugger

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

## Two-pane TUI (`--tui`)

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
