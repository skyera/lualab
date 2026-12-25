#!/usr/bin/env python3
"""End-to-end tests for gitglance, using real temporary git repositories.

Skipped when luvit is not installed.
"""
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlencode

SERVER = Path(__file__).resolve().parent / "server.lua"
STARTUP_TIMEOUT_SECONDS = 10
EXIT_FAILED = 1
EXIT_USAGE = 2
MARKUP_NAME = "<script>alert(1)<"

failures = []


def check(condition, label):
    print(("PASS " if condition else "FAIL ") + label)
    if not condition:
        failures.append(label)


def make_environment(home):
    """Isolate git from the user's configuration and exported GIT_*."""
    env = {
        name: value for name, value in os.environ.items()
        if name not in ("PORT", "GITGLANCE_PASSWORD")
        and not name.startswith("GIT_")
    }
    env.update({
        "HOME": str(home),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.invalid",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.invalid",
    })
    return env


def git(env, folder, *args):
    subprocess.run(
        ["git", "-C", str(folder), *args],
        env=env, check=True, capture_output=True,
    )


def commit_file(env, folder, name, message):
    (folder / name).write_text(message + "\n")
    git(env, folder, "add", "--", name)
    git(env, folder, "commit", "-m", message)


def make_repo(env, folder):
    folder.mkdir(parents=True)
    git(env, folder, "init", "-b", "main")
    commit_file(env, folder, "first.txt", "First commit")
    return folder


def make_clone(env, base, folder):
    subprocess.run(
        ["git", "clone", str(base), str(folder)],
        env=env, check=True, capture_output=True,
    )
    return folder


def make_out_of_sync_clone(env, scratch, root):
    """Create a clone that is one commit ahead and two behind."""
    origin = make_repo(env, scratch / "origin")
    clone = make_clone(env, origin, root / "diverged")
    commit_file(env, origin, "a.txt", "Upstream one")
    commit_file(env, origin, "b.txt", "Upstream two")
    commit_file(env, clone, "c.txt", "Local work")
    git(env, clone, "fetch")


def make_conflict(env, folder):
    make_repo(env, folder)
    git(env, folder, "checkout", "-b", "other")
    commit_file(env, folder, "first.txt", "Other side")
    git(env, folder, "checkout", "main")
    commit_file(env, folder, "first.txt", "Main side")
    subprocess.run(
        ["git", "-C", str(folder), "merge", "other"],
        env=env, capture_output=True, check=False,
    )


def make_fixture_repos(env, scratch):
    root = scratch / "root"
    make_repo(env, root / "clean")
    make_out_of_sync_clone(env, scratch, root)
    make_conflict(env, root / "conflict")

    dirty = make_repo(env, root / "group" / "with space")
    (dirty / "first.txt").write_text("changed\n")
    (dirty / "new.txt").write_text("new\n")

    detached = make_repo(env, root / "detached")
    git(env, detached, "checkout", "--detach")

    unborn = root / "unborn"
    unborn.mkdir()
    git(env, unborn, "init", "-b", "main")

    make_repo(env, root / MARKUP_NAME)
    corrupt = make_repo(env, root / "corrupt")
    (corrupt / ".git" / "refs" / "heads" / "main").write_text("f" * 40)

    make_repo(env, root / "node_modules" / "ignored")
    make_repo(env, root / "d1" / "d2" / "d3" / "d4" / "too_deep")
    (root / "loop").symlink_to(root, target_is_directory=True)
    return root


def start_server(env, *args):
    return subprocess.Popen(
        ["luvit", str(SERVER), *map(str, args)], env=env,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )


def run_to_exit(env, *args):
    process = start_server(env, *args)
    try:
        stdout, stderr = process.communicate(timeout=STARTUP_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        process.kill()
        stdout, stderr = process.communicate()
        return None, stdout, stderr
    return process.returncode, stdout, stderr


class RunningServer:
    """Run gitglance on an ephemeral port for the length of a with block."""

    def __init__(self, env, *args):
        self.process = start_server(env, "--port", "0", *args)
        self.startup = []
        self.port = None

    def __enter__(self):
        killer = threading.Timer(STARTUP_TIMEOUT_SECONDS, self.process.kill)
        killer.start()
        for line in self.process.stdout:
            self.startup.append(line)
            if "listening on" in line:
                self.port = int(line.rsplit(":", 1)[1])
                break
        killer.cancel()
        if self.port is None:
            raise RuntimeError("no startup: " + self.process.stderr.read())
        return self

    def __exit__(self, *_):
        self.process.terminate()
        self.process.communicate(timeout=STARTUP_TIMEOUT_SECONDS)

    def send(self, path, method="GET", headers=None, body=None):
        """Return status, headers and body without following redirects."""
        connection = http.client.HTTPConnection(
            "127.0.0.1", self.port, timeout=15)
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            return response.status, response.headers, response.read().decode()
        finally:
            connection.close()

    def log_in(self, password):
        """Return the status and headers of a login attempt."""
        status, headers, _ = self.send(
            "/login", "POST", body=urlencode({"password": password}))
        return status, headers

    def request(self, path, method="GET", headers=None):
        status, _, body = self.send(path, method, headers)
        return status, body

    def browse(self, kind, repo, path="", **extra):
        """Return the status and body of a repo view such as /api/tree."""
        query = urlencode({"repo": repo, "path": path, **extra})
        status, body = self.request(f"/api/{kind}?{query}")
        return status, json.loads(body) if status == 200 else body

    def scan(self):
        status, body = self.request("/api/repos")
        assert status == 200, body
        return json.loads(body)


def test_repo_states(env, root):
    with RunningServer(env, root) as server:
        payload = server.scan()
    repos = {repo["name"]: repo for repo in payload["repos"]}
    check(set(repos) == {
        "clean", "diverged", "conflict", "with space", "detached",
        "unborn", MARKUP_NAME, "corrupt",
    }, "finds repos; skips node_modules, symlinks and deep folders")
    check(not repos["clean"]["attention"], "clean repo needs nothing")
    check(repos["clean"]["commit"]["subject"] == "First commit",
          "last commit subject")
    diverged = repos["diverged"]["status"]
    check((diverged["ahead"], diverged["behind"]) == (1, 2),
          "ahead and behind counts")
    check(repos["conflict"]["status"]["conflicts"] == 1, "conflict count")
    dirty = repos["with space"]["status"]
    check((dirty["modified"], dirty["untracked"]) == (1, 1),
          "dirty counts in a path with a space")
    check(repos["detached"]["status"]["detached"], "detached HEAD")
    check(repos["unborn"]["status"]["unborn"]
          and "error" not in repos["unborn"], "repo without commits")
    check("git" in repos["corrupt"].get("error", ""),
          "corrupt repo reports its error")
    order = [repo["attention"] for repo in payload["repos"]]
    check(order == sorted(order, reverse=True), "attention sorts first")


def test_broken_git_folder_is_not_its_parent(env, scratch):
    outer = make_repo(env, scratch / "outer")
    (outer / "inner" / ".git").mkdir(parents=True)
    with RunningServer(env, outer) as server:
        repos = {repo["name"]: repo for repo in server.scan()["repos"]}
    check("error" in repos["inner"],
          "empty .git folder is an error, not the parent's status")


def test_scan_does_not_touch_the_index(env, scratch):
    repo = make_repo(env, scratch / "untouched")
    os.utime(repo / "first.txt", (1, 1))
    before = (repo / ".git" / "index").read_bytes()
    with RunningServer(env, repo) as server:
        server.scan()
    check((repo / ".git" / "index").read_bytes() == before,
          "scan leaves the index unchanged")


def test_repo_config_cannot_run_fsmonitor(env, scratch):
    repo = make_repo(env, scratch / "hostile")
    marker = scratch / "fsmonitor-ran"
    hook = scratch / "monitor.sh"
    hook.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
    hook.chmod(0o755)
    git(env, repo, "config", "core.fsmonitor", str(hook))
    with RunningServer(env, repo) as server:
        server.scan()
    check(not marker.exists(), "repo fsmonitor program does not run")


def test_new_repo_and_parallel_requests(env, scratch):
    root = scratch / "growing"
    make_repo(env, root / "one")
    with RunningServer(env, root) as server:
        check(len(server.scan()["repos"]) == 1, "one repo at first")
        make_repo(env, root / "two")
        counts = []
        threads = [
            threading.Thread(
                target=lambda: counts.append(len(server.scan()["repos"])))
            for _ in range(6)
        ]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        check(counts == [2] * 6, "parallel requests all see the new repo")
        shutil.rmtree(root)
        payload = server.scan()
        check(payload["repos"] == [] and str(root) in payload["warnings"][0],
              "removed root becomes a visible warning")


def test_slow_git_times_out(env, scratch):
    root = scratch / "timing"
    make_repo(env, root / "slow")
    make_repo(env, root / "fast")
    tools = scratch / "tools"
    tools.mkdir()
    fake_git = tools / "git"
    fake_git.write_text(
        "#!/bin/sh\n"
        'case "$*" in */slow*) sleep 5;; esac\n'
        f'exec {shutil.which("git")} "$@"\n')
    fake_git.chmod(0o755)
    slow_env = dict(env, PATH=f"{tools}:{env['PATH']}")
    with RunningServer(slow_env, "--timeout", "1", root) as server:
        started = time.monotonic()
        repos = {repo["name"]: repo for repo in server.scan()["repos"]}
        elapsed = time.monotonic() - started
    check("timed out after 1 s" in repos["slow"].get("error", ""),
          "slow git reports a timeout")
    check("error" not in repos["fast"], "other repos still load")
    check(elapsed < 4, f"timeout does not wait for git ({elapsed:.1f} s)")


def test_routes(env, root):
    with RunningServer(env, root) as server:
        for path in ("/", "/app.js", "/style.css", "/browse?repo=x",
                     "/browse.js", "/dom.js", "/changes", "/changes.js"):
            check(server.request(path)[0] == 200, f"GET {path}")
        check(server.request("/nope")[0] == 404, "unknown path is 404")
        check(server.request("/../server.lua")[0] == 404, "no traversal")
        check(server.request("/api/repos", "POST")[0] == 405, "POST is 405")


def make_browse_repo(env, folder):
    repo = make_repo(env, folder)
    (repo / "src" / "deep dir").mkdir(parents=True)
    (repo / "src" / "deep dir" / MARKUP_NAME).write_text(
        "<b>&\n")
    (repo / "src" / "main.lua").write_text('local name = "x"\n')
    (repo / "empty.txt").write_text("")
    (repo / "data.bin").write_bytes(b"a\0b")
    (repo / "big.txt").write_text("x" * (1024 * 1024 + 1))
    (repo / "link").symlink_to("/etc/passwd")
    (repo / ".gitignore").write_text("secret.txt\n")
    git(env, repo, "add", ".")
    git(env, repo, "commit", "-m", "Add files")
    (repo / "secret.txt").write_text("password\n")
    (repo / "first.txt").write_text("uncommitted\n")
    return repo


def test_browse_folders(env, repo):
    with RunningServer(env, repo) as server:
        check(server.scan()["can_browse"], "browsing is on for this computer")
        status, tree = server.browse("tree", repo)
        kinds = {entry["name"]: entry["kind"] for entry in tree["entries"]}
        check(status == 200 and kinds["src"] == "folder"
              and kinds["link"] == "link", "root folder listing")
        check("secret.txt" not in kinds, "ignored file is not listed")
        check(tree["branch"] == "main" and tree["dirty"]
              and len(tree["commit"]) == 40, "branch, commit and dirty flag")
        nested = server.browse("tree", repo, "src/deep dir")[1]
        check(nested["entries"][0]["name"] == MARKUP_NAME,
              "nested folder with a space")


def test_browse_files(env, repo):
    with RunningServer(env, repo) as server:
        def read(path):
            return server.browse("file", repo, path)[1]
        check(read("src/main.lua")["lines"][0][0] == ["keyword", "local"],
              "Lua file is highlighted")
        check(read("src/deep dir/" + MARKUP_NAME)["lines"] == ["<b>&"],
              "file with markup in its name and content")
        check(read("first.txt")["lines"] == ["First commit"],
              "shows the committed text, not local edits")
        check(read("empty.txt")["lines"] == [], "empty file")
        check("Binary" in read("data.bin")["notice"], "binary file")
        check("too large" in read("big.txt")["notice"], "oversized file")
        check("/etc/passwd" in read("link")["notice"],
              "symlink shows its target only")


def test_download(env, repo):
    def download(path):
        query = urlencode({"repo": repo, "path": path})
        connection = http.client.HTTPConnection("127.0.0.1", server.port)
        try:
            connection.request("GET", f"/api/raw?{query}")
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    with RunningServer(env, repo) as server:
        status, headers, body = download("data.bin")
        check(status == 200 and body == b"a\0b", "binary download")
        check(headers["Content-Type"] == "application/octet-stream"
              and headers["X-Content-Type-Options"] == "nosniff",
              "download is never shown as a page")
        check(len(download("big.txt")[2]) == 1024 * 1024 + 1,
              "download over the display limit")
        check(download("empty.txt")[2] == b"", "empty download")
        disposition = download(
            "src/deep dir/" + MARKUP_NAME)[1]["Content-Disposition"]
        check(disposition == "attachment; filename*=UTF-8''"
              "%3Cscript%3Ealert%281%29%3C", "file name is encoded")
        for path in ("link", "src", "secret.txt"):
            check(download(path)[0] == 404, f"no download of {path}")
        check(download("../x")[0] == 400, "no download outside the repo")
        check(server.browse("file", repo, "data.bin")[1]["can_download"]
              and not server.browse("file", repo, "link")[1]["can_download"],
              "page knows what can be downloaded")


def test_browse_rejections(env, repo, scratch):
    other = make_repo(env, scratch / "not-listed")
    with RunningServer(env, repo) as server:
        for path, expected in (
                ("secret.txt", 404), ("nope", 404), ("src", 404),
                ("../not-listed/first.txt", 400), ("/etc/passwd", 400),
                (".git/config", 404)):
            check(server.browse("file", repo, path)[0] == expected,
                  f"file {path} is {expected}")
        check(server.browse("tree", other)[0] == 404, "repo outside the scan")
        check(server.request("/api/tree")[0] == 404, "missing repo parameter")
        check(server.request("/api/repos", headers={"Host": "evil.test"})[0]
              == 403, "foreign Host header is refused")
        check(server.request("/api/repos", headers={"Host": "localhost:1"})[0]
              == 200, "localhost Host header is accepted")


def test_browse_repo_without_commits(env, scratch):
    repo = scratch / "no-commits"
    repo.mkdir()
    git(env, repo, "init", "-b", "main")
    with RunningServer(env, repo) as server:
        status, body = server.browse("tree", repo)
    check(status == 404 and "no commits" in body, "browse without commits")


def make_changed_repo(env, scratch):
    repo = make_repo(env, scratch / "changed")
    for name in ("staged.txt", "gone.txt", "old name.txt"):
        (repo / name).write_text(f"line in {name}\n" * 5)
    git(env, repo, "add", ".")
    git(env, repo, "commit", "-m", "Base")
    (repo / "first.txt").write_text("<b>edited</b>\n")
    (repo / "staged.txt").write_text("staged\n")
    git(env, repo, "add", "staged.txt")
    (repo / "gone.txt").unlink()
    git(env, repo, "mv", "old name.txt", MARKUP_NAME)
    (repo / "secret idea.txt").write_text("do not show me\n")
    (repo / "folder").mkdir()
    (repo / "folder" / "a").write_text("a\n")
    return repo


def test_changes(env, scratch):
    repo = make_changed_repo(env, scratch)
    # Settings that would change the output or start a program.
    marker = scratch / "external-diff-ran"
    git(env, repo, "config", "diff.external", f"touch '{marker}'; true")
    git(env, repo, "config", "diff.noprefix", "true")
    git(env, repo, "config", "color.ui", "always")
    with RunningServer(env, repo) as server:
        status, view = server.browse("changes", repo)
        raw = json.dumps(view)
    files = {file["path"]: file for file in view["files"]}
    check(status == 200 and set(files) == {
        "first.txt", "staged.txt", "gone.txt", MARKUP_NAME,
    }, "changed files are listed")
    lines = files["first.txt"]["hunks"][0]["lines"]
    check([line["text"] for line in lines]
          == ["First commit", "<b>edited</b>"], "diff lines")
    check(files["gone.txt"]["state"] == "deleted", "deleted file")
    check(files[MARKUP_NAME].get("old_path") == "old name.txt",
          "renamed file")
    check(view["new_files"] == ["folder/", "secret idea.txt"],
          "new files are named")
    check("do not show me" not in raw, "new file content stays private")
    check(not marker.exists(), "repo external diff program does not run")


def test_changes_edge_cases(env, scratch, root):
    with RunningServer(env, root) as server:
        view = server.browse("changes", root / "conflict")[1]
        check([file["path"] for file in view["files"]] == ["first.txt"],
              "conflicted file has a diff")
        view = server.browse("changes", root / "clean")[1]
        check(view["files"] == [] and view["new_files"] == [], "clean repo")
        check(server.browse("changes", root / "unborn")[0] == 404,
              "changes without commits")
        check(server.browse("changes", scratch / "x")[0] == 404,
              "changes of an unknown repo")
    huge = make_repo(env, scratch / "huge")
    (huge / "first.txt").write_text("a line of text\n" * 400000)
    with RunningServer(env, huge) as server:
        status, body = server.request(
            "/api/changes?" + urlencode({"repo": huge}))
        check(status == 200 and json.loads(body)["is_cut_off"]
              and len(body) < 8_000_000, "huge diff is cut off")


def test_unpushed_commits(env, root):
    with RunningServer(env, root) as server:
        view = server.browse("unpushed", root / "diverged")[1]
        check([commit["subject"] for commit in view["commits"]]
              == ["Local work"] and view["upstream"] == "origin/main",
              "only local commits are unpushed")
        commit_id = view["commits"][0]["id"]
        status, view = server.browse(
            "commit", root / "diverged", id=commit_id)
        check(status == 200 and view["detail"]["subject"] == "Local work"
              and view["files"][0]["path"] == "c.txt", "commit diff")
        view = server.browse("unpushed", root / "clean")[1]
        check(view["commits"] == [] and "upstream" not in view,
              "no upstream gives no list")
        for bad_id, expected in (
                ("0" * 40, 404), ("HEAD", 400), ("--all", 400), ("", 400)):
            check(server.browse(
                "commit", root / "diverged", id=bad_id)[0] == expected,
                f"commit id {bad_id[:8]!r} is {expected}")


def test_unusual_commits(env, scratch):
    base = make_repo(env, scratch / "commits-origin")
    repo = make_clone(env, base, scratch / "commits")
    git(env, repo, "checkout", "-b", "side")
    commit_file(env, repo, "side.txt", "Side work")
    git(env, repo, "checkout", "main")
    commit_file(env, repo, "main.txt", MARKUP_NAME + "\n\nBody\ntext")
    git(env, repo, "merge", "--no-ff", "-m", "Merge side", "side")
    # Would run a program for each shown commit.
    marker = scratch / "gpg-ran"
    program = scratch / "fake-gpg.sh"
    program.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
    program.chmod(0o755)
    git(env, repo, "config", "log.showSignature", "true")
    git(env, repo, "config", "gpg.program", str(program))
    with RunningServer(env, repo) as server:
        commits = server.browse("unpushed", repo)[1]["commits"]
        by_subject = {commit["subject"]: commit for commit in commits}
        check(set(by_subject) == {"Merge side", "Side work", MARKUP_NAME},
              "merged commits are listed")
        merge = server.browse(
            "commit", repo, id=by_subject["Merge side"]["id"])[1]
        check([file["path"] for file in merge["files"]] == ["side.txt"],
              "merge shows what it brought in")
        detail = server.browse(
            "commit", repo, id=by_subject[MARKUP_NAME]["id"])[1]["detail"]
        check(detail["body"] == "Body\ntext", "commit message body")
        root_id = subprocess.run(
            ["git", "-C", str(repo), "rev-list", "--max-parents=0", "HEAD"],
            env=env, check=True, capture_output=True, text=True,
        ).stdout.strip()
        first = server.browse("commit", repo, id=root_id)[1]
        check(first["files"][0]["state"] == "added", "first commit has a diff")
    check(not marker.exists(), "repo signature program does not run")


def test_browse_without_login_is_opt_in(env, repo):
    with RunningServer(env, "--public", "--no-login", repo) as server:
        status, body = server.browse("file", repo, "first.txt")
        check(status == 403 and "--browse" in body,
              "--no-login turns browsing off")
        check(server.browse("changes", repo)[0] == 403,
              "--no-login turns changes off")
        check(not server.scan()["can_browse"], "page is told browsing is off")
        check(not server.scan()["can_log_out"], "no log out without login")
        check(server.log_in("x")[0] == 405, "no login route without login")
    with RunningServer(
            env, "--public", "--no-login", "--browse", repo) as server:
        check(server.browse("file", repo, "first.txt")[0] == 200,
              "--no-login --browse turns it on")


def test_login_protects_everything(env, repo):
    with RunningServer(env, "--public", repo) as server:
        for path in ("/", "/browse", "/app.js", "/dom.js", "/nope"):
            status, headers, _ = server.send(path)
            check(status == 303 and headers["Location"] == "/login",
                  f"{path} redirects to the login page")
        for path in ("/api/repos", "/api/tree", "/api/file",
                     "/api/changes", "/api/unpushed", "/api/commit",
                     "/api/raw"):
            status, body = server.request(path)
            check(status == 401 and "repo" not in body, f"{path} is 401")
        forged = {"Cookie": "gitglance_session=" + "0" * 64}
        check(server.request("/api/repos", headers=forged)[0] == 401,
              "forged cookie is refused")
        check(server.request("/style.css")[0] == 200, "stylesheet is open")
        check('type="password"' in server.request("/login")[1],
              "login page has a password field")
        check("Powered by Luvit" in server.request("/login")[1],
              "login page names the runtime")


def test_log_in_browse_and_log_out(env, repo):
    with RunningServer(env, "--public", repo) as server:
        line = next(x for x in server.startup if "login password: " in x)
        password = line.split("login password: ")[1].split()[0]
        status, headers = server.log_in(password)
        cookie = headers["Set-Cookie"]
        check(status == 303 and headers["Location"] == "/", "login succeeds")
        check("HttpOnly" in cookie and "SameSite=Lax" in cookie,
              "session cookie is protected")
        session = {"Cookie": cookie.split(";")[0]}
        body = json.loads(server.request("/api/repos", headers=session)[1])
        check(body["can_browse"] and body["can_log_out"],
              "browsing is on after login")
        query = urlencode({"repo": repo, "path": "first.txt"})
        check(server.request(f"/api/file?{query}", headers=session)[0] == 200,
              "source opens after login")
        server.request("/logout", headers=session)
        check(server.request("/api/repos", headers=session)[0] == 200,
              "a plain link cannot log out")
        status, headers, _ = server.send("/logout", "POST", session)
        check(status == 303 and "Max-Age=0" in headers["Set-Cookie"],
              "log out clears the cookie")
        check(server.request("/api/repos", headers=session)[0] == 401,
              "old cookie stops working")


def test_chosen_password(env, repo):
    password = "p&ss wörd+%41=1"
    chosen_env = dict(env, GITGLANCE_PASSWORD=password)
    with RunningServer(chosen_env, "--public", "-v", repo) as server:
        check(server.log_in(password + "x")[0] == 401, "wrong password")
        check(server.log_in(password)[0] == 303, "own password works")
        server.process.terminate()
        output = "".join(server.startup) + "".join(
            server.process.communicate(timeout=STARTUP_TIMEOUT_SECONDS))
    check(password not in output and "p%26ss" not in output,
          "own password is never printed")

    for short in ("", "1234567"):
        code, _, stderr = run_to_exit(
            dict(env, GITGLANCE_PASSWORD=short), "--public", repo)
        check(code == EXIT_USAGE and "GITGLANCE_PASSWORD" in stderr,
              f"password of {len(short)} characters is refused")


def test_login_abuse(env, repo):
    with RunningServer(env, "--public", repo) as server:
        big = "password=" + "x" * 10000
        check(server.send("/login", "POST", body=big)[0] == 413,
              "oversized login request")
        check(server.send("/login", "POST", body="password=a&password=b")[0]
              == 401, "repeated password field")
        check(server.send("/login", "POST")[0] == 401, "empty login request")
        for _ in range(3):
            status, _ = server.log_in("wrong")
        check(status == 401, "fifth wrong try is still answered")
        status, headers = server.log_in("wrong")
        check(status == 429 and 0 < int(headers["Retry-After"]) <= 30,
              "sixth try is blocked")


def test_local_server_has_no_login(env, repo):
    local_env = dict(env, GITGLANCE_PASSWORD="long enough")
    with RunningServer(local_env, repo) as server:
        check(server.request("/api/repos")[0] == 200, "no login locally")
        check("GITGLANCE_PASSWORD is not used" in "".join(server.startup),
              "unused password is mentioned")


def test_startup_messages(env, scratch):
    empty = scratch / "empty"
    empty.mkdir()
    with RunningServer(env, empty) as server:
        text = "".join(server.startup)
        check("scanning 1 root" in text and "found 0 repos" in text,
              "startup phases are printed")
        check(server.scan()["repos"] == [], "no repos gives an empty list")


def test_startup_failures(env, scratch):
    missing = scratch / "missing"
    code, _, stderr = run_to_exit(env, missing)
    check(code == EXIT_FAILED and str(missing) in stderr, "missing root")

    for args in (["--port", "70000"], ["--depth", "x"], ["--bogus"],
                 ["--host"], ["--timeout", "0"]):
        code, _, stderr = run_to_exit(env, *args)
        check(code == EXIT_USAGE and "usage:" in stderr,
              "bad option " + " ".join(args))

    with socket.socket() as busy:
        busy.bind(("127.0.0.1", 0))
        busy.listen()
        port = str(busy.getsockname()[1])
        code, _, stderr = run_to_exit(env, "--port", port, scratch)
    check(code == EXIT_FAILED and port in stderr, "busy port")

    tools = scratch / "only-luvit"
    tools.mkdir()
    (tools / "luvit").symlink_to(shutil.which("luvit"))
    code, _, stderr = run_to_exit(dict(env, PATH=str(tools)), scratch)
    check(code == EXIT_FAILED and "git" in stderr, "git not installed")

    code, stdout, _ = run_to_exit(env, "--help")
    check(code == 0 and "usage:" in stdout, "--help")


def main():
    if not shutil.which("luvit"):
        print("SKIP gitglance server tests: luvit not found")
        return 0
    with tempfile.TemporaryDirectory(prefix="gitglance-") as folder:
        scratch = Path(folder).resolve()
        env = make_environment(scratch)
        root = make_fixture_repos(env, scratch)
        test_repo_states(env, root)
        test_broken_git_folder_is_not_its_parent(env, scratch)
        test_scan_does_not_touch_the_index(env, scratch)
        test_repo_config_cannot_run_fsmonitor(env, scratch)
        test_new_repo_and_parallel_requests(env, scratch)
        test_slow_git_times_out(env, scratch)
        test_routes(env, root)
        repo = make_browse_repo(env, scratch / "browse")
        test_browse_folders(env, repo)
        test_browse_files(env, repo)
        test_download(env, repo)
        test_browse_rejections(env, repo, scratch)
        test_browse_repo_without_commits(env, scratch)
        test_changes(env, scratch)
        test_changes_edge_cases(env, scratch, root)
        test_unpushed_commits(env, root)
        test_unusual_commits(env, scratch)
        test_browse_without_login_is_opt_in(env, repo)
        test_login_protects_everything(env, repo)
        test_log_in_browse_and_log_out(env, repo)
        test_chosen_password(env, repo)
        test_login_abuse(env, repo)
        test_local_server_has_no_login(env, repo)
        test_startup_messages(env, scratch)
        test_startup_failures(env, scratch)
    if failures:
        print(f"{len(failures)} gitglance server checks FAILED")
        return 1
    print("All gitglance server tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
