# gitglance: all your git repos on one page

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
