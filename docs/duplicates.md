# Duplicate-file finder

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
luajit tests/test_ffi_duplicates.lua
```

On Windows, use native Windows LuaJIT (no WSL needed):

```powershell
luajit ffi_duplicates.lua "C:\Users\Alice\Downloads" "D:\Backup"
luajit ffi_duplicates.lua --json "C:\Users\Alice\Pictures"
```

## Scan behavior

Windows paths and command-line arguments use Unicode Win32 APIs, including
extended-length drive and UNC paths. Symlinks, junctions, and other reparse
points are skipped, including cloud placeholders with reparse attributes.

With no paths, it scans the current directory. Hidden files and empty files are
included; `--min-size=1` excludes empty files. Symlinks and special files are
skipped, and repeated roots and hard links are counted once by device/inode.
Output is sorted by descending file size and then path. Text output quotes paths
so control characters cannot affect the terminal. JSON contains `groups`
(`size`, `paths`), `files`, `redundant_bytes`, `skipped_links`, and `errors`.

## File names in JSON

For Linux filenames containing invalid UTF-8, JSON display paths substitute
U+FFFD for invalid bytes. The affected group also includes `paths_hex`, a parallel
array encoding the original bytes of every path. Error records similarly add
`path_hex` or `message_hex` when needed. Decode hex to recover the exact bytes;
valid Unicode paths keep their existing representation.

## Interactive mode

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

## Export

Press `e` to export marked groups, or the current group when none are marked.
Enter a new JSON filename; existing files are preserved. Scanned files are never
modified. A failed write may leave a partial export file. `--tui` and `--json`
cannot be combined, and redirected terminal input/output is rejected cleanly.

## Tests

TUI verification commands:

```bash
luajit tests/test_ffi_duplicates_tui.lua
python3 tests/test_ffi_duplicates_tui_pty.py  # Linux: real terminal resize/input/signal checks
```

## Requirements and exit status

Requires Windows 8+ with file-ID support, or 64-bit Linux with libc/kernel
support for `statx`. Exit status is 0 for
complete scans (including no duplicates), 1 for filesystem/read errors, and 2
for invalid arguments. Errors appear on stderr and in JSON. Read buffers are
bounded; file metadata and paths are held in memory. Detected changes during
hashing/comparison produce errors, but a scan is not a filesystem snapshot:
rescan quiescent files before taking action. Redundant bytes describe logical
content, not guaranteed disk savings from sparse, compressed, or reflink files.
