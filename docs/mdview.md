# mdview: Markdown viewer

## Install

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

## File tree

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

## Windows GUI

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

## Tests

Deployment checks: `python3 tests/test_deploy_mdview.py` (`python` on Windows).
Browser checks: `luajit tests/test_mdview.lua`, `luajit tests/test_mdview_gui.lua`,
`python3 tests/test_mdview_browser.py`, and `python3 tests/test_mdview_pty.py`
(Linux terminal integration).
