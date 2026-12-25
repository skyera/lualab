#!/usr/bin/env python3
"""Verify that deploy.lua installs shared dependencies (termkit.lua, json.lua),
that the installed apps start from any working directory, and that failures are
loud."""

import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
LUAJIT = shutil.which(os.environ.get("LUALAB_LUAJIT", "luajit"))


def ansi_safe(path):
    """Return a path luajit.exe can open: it uses the ANSI API, so on Windows
    a path with characters outside the code page (e.g. CJK) must be given in its
    8.3 short form."""
    if os.name != "nt":
        return str(path)
    import ctypes
    buf = ctypes.create_unicode_buffer(32768)
    if ctypes.windll.kernel32.GetShortPathNameW(str(path), buf, len(buf)) == 0:
        return str(path)
    return buf.value


def run(args, cwd, stdin_text=None, env=None, timeout=60):
    return subprocess.run(
        args, cwd=cwd, input=stdin_text, capture_output=True, text=True,
        encoding="utf-8", timeout=timeout, env=env,
    )


@unittest.skipUnless(LUAJIT, "LuaJIT is required")
class DeployDependencies(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="deploy-deps-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.target = self.root / "install dir 中文"
        self.elsewhere = self.root / "elsewhere"
        self.elsewhere.mkdir()

    def deploy(self, *args, script=None):
        return run(
            [LUAJIT, str(script or ROOT / "deploy.lua"), *args], cwd=self.root
        )

    def test_luatop_gets_termkit_and_starts_from_any_directory(self):
        result = self.deploy("--app", "luatop", "--dir", str(self.target))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(
            (self.target / "termkit.lua").is_file(), "termkit.lua not installed"
        )
        self.assertIn("termkit.lua", result.stdout)
        started = run(
            [LUAJIT, ansi_safe(self.target / "luatop.lua")], cwd=self.elsewhere,
                      stdin_text="q")
        self.assertEqual(started.returncode, 0, started.stderr)
        self.assertNotIn("not found", started.stderr)

    def test_hwtui_is_deployable_and_runs_from_any_directory(self):
        result = self.deploy("--app", "hwtui", "--dir", str(self.target))
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in ("hwinfo_tui.lua", "termkit.lua", "hwtui"):
            self.assertTrue((self.target / name).is_file(), name + " missing")
        self.assertTrue(
            os.access(self.target / "hwtui", os.X_OK), "launcher not executable"
        )
        if os.name == "nt":
            self.skipTest(
                "deploy verified; hwinfo_tui itself supports only Linux"
            )
        report = run(
            [LUAJIT, ansi_safe(self.target / "hwinfo_tui.lua"), "--text"],
            cwd=self.elsewhere
        )
        self.assertEqual(report.returncode, 0, report.stderr)
        self.assertIn("== CPU ==", report.stdout)
        launched = run(
            [str(self.target / "hwtui"), "--json"], cwd=self.elsewhere
        )
        self.assertEqual(launched.returncode, 0, launched.stderr)
        self.assertIn('"tabs"', launched.stdout)

    def test_aliases_still_resolve(self):
        result = self.deploy("--app", "ltop", "--dir", str(self.target))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.target / "luatop.lua").is_file())

    def test_unknown_app_lists_valid_choices(self):
        result = self.deploy("--app", "bogus", "--dir", str(self.target))
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown --app 'bogus'", result.stderr)
        self.assertIn("hwtui", result.stderr)
        self.assertFalse(
            self.target.exists(), "nothing may be written for a bad app name"
        )

    def test_check_reports_dependencies_and_writes_nothing(self):
        result = self.deploy(
            "--app", "hwtui", "--check", "--dir", str(self.target)
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("would copy", result.stdout)
        self.assertIn("termkit.lua", result.stdout)
        self.assertFalse(
            self.target.exists(), "--check must not create the target directory"
        )

    def test_missing_dependency_is_a_visible_failure(self):
        isolated = self.root / "isolated source"
        isolated.mkdir()
        shutil.copy(ROOT / "deploy.lua", isolated / "deploy.lua")
        shutil.copy(ROOT / "luatop.lua", isolated / "luatop.lua")
        result = self.deploy("--app", "luatop", "--dir", str(self.target),
                             script=isolated / "deploy.lua")
        self.assertEqual(result.returncode, 1)
        self.assertIn("termkit (required by luatop.lua)", result.stderr)
        self.assertIn("next to deploy.lua", result.stderr)
        self.assertFalse(
            self.target.exists(),
            "nothing may be written for a broken source tree"
        )

    def test_redeploy_refreshes_a_stale_dependency(self):
        self.assertEqual(
            self.deploy(
                "--app", "luatop", "--dir", str(self.target)
            ).returncode,
            0
        )
        installed = self.target / "termkit.lua"
        installed.write_text("-- stale copy\n")
        self.assertEqual(
            self.deploy(
                "--app", "luatop", "--dir", str(self.target)
            ).returncode,
            0
        )
        self.assertEqual(
            installed.read_bytes(), (ROOT / "termkit.lua").read_bytes()
        )

    def test_all_copies_each_shared_dependency_once(self):
        result = self.deploy("--dir", str(self.target))
        self.assertEqual(result.returncode, 0, result.stderr)
        copied = [
            line for line in result.stdout.splitlines() if "termkit.lua" in line
        ]
        self.assertEqual(len(copied), 1, copied)
        for name in (
            "termkit.lua", "json.lua", "codefind.lua", "hwinfo_tui.lua",
            "luatop.lua"
        ):
            self.assertTrue(
                (self.target / name).is_file(),
                name + " missing after --app all"
            )

    def test_json_dependency_still_installed_for_landrop(self):
        result = self.deploy("--app", "landrop", "--dir", str(self.target))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.target / "json.lua").is_file())

    def test_luadbg_luvit_runtime_modules_are_not_missing(self):
        result = self.deploy("--app", "luadbg", "--dir", str(self.target))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.target / "debugger.lua").is_file())
        self.assertTrue((self.target / "luadbg_tui.lua").is_file())

    def test_windows_layout_includes_the_dependency_and_launcher(self):
        result = self.deploy(
            "--app", "hwtui", "--os", "windows", "--dir", str(self.target)
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.target / "termkit.lua").is_file())
        launcher = (self.target / "hwtui.cmd").read_text()
        self.assertIn("hwinfo_tui.lua", launcher)
        self.assertIn("HWTUI_LUAJIT", launcher)


@unittest.skipUnless(LUAJIT, "LuaJIT is required")
class DeployDiscovery(unittest.TestCase):
    """Dependencies are found by scanning the app source, so new requires
    need no registry edit."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="deploy-discovery-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / "source"
        self.source.mkdir()
        self.target = self.root / "target"
        for name in ("deploy.lua", "hwinfo_tui.lua", "termkit.lua"):
            shutil.copy(ROOT / name, self.source / name)

    def append_to_app(self, text):
        with open(
            self.source / "hwinfo_tui.lua", "a", encoding="utf-8"
        ) as handle:
            handle.write("\n" + text + "\n")

    def module(self, name, body="return {}"):
        (
            self.source / (name + ".lua")
        ).write_text(body + "\n", encoding="utf-8")

    def deploy(self):
        return run(
            [LUAJIT, str(self.source / "deploy.lua"), "--app", "hwtui", "--dir",
                    str(self.target)], cwd=self.root)

    def installed(self):
        return sorted(
            path.name for path in self.target.iterdir() if path.suffix == ".lua"
        )

    def test_new_require_is_installed_without_touching_the_registry(self):
        self.module("extra_mod", 'require("deep_mod")')
        self.module("deep_mod", 'require("extra_mod")')  # circular on purpose
        self.append_to_app('local extra = require("extra_mod")')
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.installed(),
                         [
                             "deep_mod.lua", "extra_mod.lua", "hwinfo_tui.lua",
                             "termkit.lua"
                         ])
        copied = [
            line for line in result.stdout.splitlines()
            if "extra_mod.lua" in line
        ]
        self.assertEqual(len(copied), 1, "copied once: %s" % copied)

    def test_optional_pcall_require_is_installed_when_present(self):
        self.module("optional_mod")
        self.append_to_app('local ok, mod = pcall(require, "optional_mod")')
        self.assertEqual(self.deploy().returncode, 0)
        self.assertIn("optional_mod.lua", self.installed())

    def test_missing_optional_module_is_not_an_error(self):
        self.append_to_app(
            'local ok, mod = pcall(require, "not_installed_anywhere")'
        )
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_comments_strings_and_test_modules_are_not_dependencies(self):
        for name in (
            "ghost_line", "ghost_block", "ghost_string", "test_helper"
        ):
            self.module(name)
        self.append_to_app('-- require("ghost_line")')
        self.append_to_app('--[[ require("ghost_block") ]]')
        self.append_to_app(
            'local helper = [[ local m = require("ghost_string") ]]'
        )
        self.append_to_app('local ok = pcall(require, "test_helper")')
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.installed(), ["hwinfo_tui.lua", "termkit.lua"])

    def test_unresolvable_required_module_fails_before_writing(self):
        self.append_to_app('local lost = require("no_such_module")')
        result = self.deploy()
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "no_such_module (required by hwinfo_tui.lua)", result.stderr
        )
        self.assertFalse(self.target.exists(), "nothing may be written")

    def test_missing_module_inside_a_dependency_names_the_dependency(self):
        self.module("extra_mod", 'require("lost_in_extra")')
        self.append_to_app('local extra = require("extra_mod")')
        result = self.deploy()
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "lost_in_extra (required by extra_mod.lua)", result.stderr
        )

    def test_builtin_modules_need_no_file(self):
        self.append_to_app(
            'local a, b, c = require("ffi"), require("bit"), require("jit")'
        )
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)


@unittest.skipUnless(LUAJIT, "LuaJIT is required")
class DeployLuvitApp(unittest.TestCase):
    """gitglance runs under Luvit and keeps its folders when installed."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="deploy-luvit-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.target = self.root / "install dir 中文"
        self.app_dir = self.target / "gitglance_app"
        self.elsewhere = self.root / "elsewhere"
        self.elsewhere.mkdir()

    def deploy(self, *args, source=ROOT):
        return run([LUAJIT, str(source / "deploy.lua"), "--app", "gitglance",
                    "--dir", str(self.target), *args], cwd=self.root)

    def copy_source(self):
        source = self.root / "source"
        for name in ("deploy.lua", "lua_highlight.lua", "runtime_label.lua",
                     "pixel_live/logger.lua"):
            (source / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / name, source / name)
        shutil.copytree(ROOT / "gitglance", source / "gitglance")
        return source

    def test_installs_modules_and_every_page_file(self):
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        public = ROOT / "gitglance" / "public"
        expected = {"lua_highlight.lua", "runtime_label.lua",
                    "pixel_live/logger.lua"}
        expected |= {f"gitglance/public/{path.name}"
                     for path in public.iterdir()}
        expected |= {f"gitglance/{path.name}"
                     for path in (ROOT / "gitglance").glob("*.lua")
                     if not path.name.startswith("test_")}
        installed = {path.relative_to(self.app_dir).as_posix()
                     for path in self.app_dir.rglob("*") if path.is_file()}
        self.assertEqual(installed, expected)
        for name in expected:
            self.assertEqual((self.app_dir / name).read_bytes(),
                             (ROOT / name).read_bytes(), name)

    @unittest.skipUnless(shutil.which("luvit") and os.name != "nt",
                         "luvit on a POSIX system is required")
    def test_installed_command_serves_pages_from_any_directory(self):
        self.assertEqual(self.deploy().returncode, 0)
        server = subprocess.Popen(
            [str(self.target / "gitglance"), "--port", "0"],
            cwd=self.elsewhere, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, encoding="utf-8",
        )
        try:
            output = ""
            for line in server.stdout:
                output += line
                if "listening on" in line:
                    break
            self.assertIn("listening on", output)
            url = output.rsplit("listening on ", 1)[1].strip()
            for page in ("/", "/browse", "/changes", "/dom.js", "/api/repos"):
                with urllib.request.urlopen(url + page, timeout=10) as reply:
                    self.assertEqual(reply.status, 200, page)
        finally:
            server.terminate()
            server.communicate(timeout=10)

    @unittest.skipIf(os.name == "nt", "POSIX launcher")
    def test_launcher_explains_a_missing_luvit(self):
        self.assertEqual(self.deploy().returncode, 0)
        env = dict(os.environ, GITGLANCE_LUVIT="/nonexistent/luvit")
        result = run([str(self.target / "gitglance")], cwd=self.elsewhere,
                     env=env)
        self.assertEqual(result.returncode, 127)
        self.assertIn("luvit not found", result.stderr)
        self.assertIn("GITGLANCE_LUVIT", result.stderr)

    def test_missing_files_fail_before_writing(self):
        for lost in ("pixel_live/logger.lua", "gitglance/public/dom.js"):
            source = self.copy_source()
            (source / lost).unlink()
            result = self.deploy(source=source)
            self.assertEqual(result.returncode, 1, lost)
            self.assertIn(lost, result.stderr)
            self.assertFalse(self.target.exists(), "nothing may be written")
            shutil.rmtree(source)

    def test_check_writes_nothing(self):
        result = self.deploy("--check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("gitglance_app", result.stdout)
        self.assertFalse(self.target.exists())

    def test_windows_launcher_uses_luvit(self):
        result = self.deploy("--os", "windows")
        self.assertEqual(result.returncode, 0, result.stderr)
        launcher = (self.target / "gitglance.cmd").read_text()
        self.assertIn(r"gitglance_app\gitglance\server.lua", launcher)
        self.assertIn("GITGLANCE_LUVIT", launcher)
        self.assertNotIn("luajit", launcher.lower())


def free_port():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        return reservation.getsockname()[1]


@unittest.skipUnless(LUAJIT, "LuaJIT is required")
class DeployLuaweb(unittest.TestCase):
    """luaweb runs plain LuaJIT apps under Luvit from one installed folder."""

    APP_OPTIONS = {
        "codefind": ["--host", "127.0.0.1", "--db", "code.db"],
        "dictionary": ["--dict-db", "none", "--db", "words.db"],
        "lan": ["--host", "127.0.0.1"],
        "landrop": ["--host", "127.0.0.1"],
        "pix": ["--host", "127.0.0.1"],
        "wiki": ["--config", "wiki.json", "--data-dir", "notes",
                 "--cache-dir", "cache", "--dict-db", "none"],
        "yt": [],
    }

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="deploy-luaweb-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.target = self.root / "install dir 中文"
        self.app_dir = self.target / "luaweb_app"
        self.elsewhere = self.root / "elsewhere"
        self.elsewhere.mkdir()

    def deploy(self, *args, source=ROOT):
        return run([LUAJIT, str(source / "deploy.lua"), "--app", "luaweb",
                    "--dir", str(self.target), *args], cwd=self.root)

    def test_installs_every_module_and_page_file(self):
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        installed = {path.relative_to(self.app_dir).as_posix()
                     for path in self.app_dir.rglob("*") if path.is_file()}
        expected = {"luvit_web.lua", "luvit_serve.lua", "json.lua",
                    "runtime_label.lua",
                    "codefind.lua", "lan_scan_job.lua", "download_dict.lua",
                    "dictionary_web/schema.sql"}
        for folder in ("dictionary_web", "wiki_web"):
            expected |= {f"{folder}/{path.name}"
                         for path in (ROOT / folder).glob("*.lua")}
            expected |= {f"{folder}/static/{path.name}"
                         for path in (ROOT / folder / "static").iterdir()}
        self.assertEqual(expected - installed, set())
        for name in installed:
            self.assertFalse(Path(name).name.startswith("test_"), name)
            self.assertEqual((self.app_dir / name).read_bytes(),
                             (ROOT / name).read_bytes(), name)

    def fetch(self, port, path, server):
        for _ in range(200):
            self.assertIsNone(server.poll(), "the server exited")
            try:
                url = f"http://127.0.0.1:{port}{path}"
                with urllib.request.urlopen(url, timeout=10) as reply:
                    return reply.status
            except urllib.error.HTTPError as error:
                return error.code
            except urllib.error.URLError:
                time.sleep(0.05)
        self.fail("the server did not start")

    @unittest.skipUnless(shutil.which("luvit") and os.name != "nt",
                         "luvit on a POSIX system is required")
    def test_every_app_serves_pages_from_any_directory(self):
        self.assertEqual(self.deploy().returncode, 0)
        for app, options in self.APP_OPTIONS.items():
            with self.subTest(app=app):
                port = free_port()
                server = subprocess.Popen(
                    [str(self.target / "luaweb"), app, *options,
                     "--port", str(port)],
                    cwd=self.elsewhere, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                try:
                    self.assertEqual(self.fetch(port, "/", server), 200)
                    if app in ("dictionary", "wiki"):
                        script = self.fetch(port, "/app.js", server)
                        self.assertEqual(script, 200)
                finally:
                    server.terminate()
                    server.wait(timeout=10)

    def test_redeploy_keeps_user_databases(self):
        self.assertEqual(self.deploy().returncode, 0)
        databases = [self.app_dir / "dictionary_web/wordbook.db",
                     self.app_dir / ".dict.db"]
        for database in databases:
            database.write_bytes(b"user data")
        self.assertEqual(self.deploy().returncode, 0)
        for database in databases:
            self.assertEqual(database.read_bytes(), b"user data")

    def test_missing_files_fail_before_writing(self):
        for lost in ("wiki_web/notebook.lua", "lan_ports.lua",
                     "dictionary_web/static/app.js", "pix-web.lua"):
            source = self.root / "source"
            source.mkdir()
            for path in [*ROOT.glob("*.lua"), ROOT / "dictionary_web",
                         ROOT / "wiki_web"]:
                copy = shutil.copytree if path.is_dir() else shutil.copy
                copy(path, source / path.name)
            (source / lost).unlink()
            result = self.deploy(source=source)
            self.assertEqual(result.returncode, 1, lost)
            self.assertIn(Path(lost).stem, result.stderr)
            self.assertFalse(self.target.exists(), "nothing may be written")
            shutil.rmtree(source)

    @unittest.skipIf(os.name == "nt", "POSIX launcher")
    def test_launcher_explains_a_missing_luvit(self):
        self.assertEqual(self.deploy().returncode, 0)
        env = dict(os.environ, LUAWEB_LUVIT="/nonexistent/luvit")
        result = run([str(self.target / "luaweb")], cwd=self.elsewhere, env=env)
        self.assertEqual(result.returncode, 127)
        self.assertIn("luvit not found", result.stderr)

    def test_windows_launcher_uses_luvit(self):
        result = self.deploy("--os", "windows")
        self.assertEqual(result.returncode, 0, result.stderr)
        launcher = (self.target / "luaweb.cmd").read_text()
        self.assertIn(r"luaweb_app\luvit_web.lua", launcher)
        self.assertIn("LUAWEB_LUVIT", launcher)


if __name__ == "__main__":
    unittest.main(verbosity=2)
