#!/usr/bin/env python3
"""End-to-end tests for feeds/server.lua with a local website.

Skipped when luvit or curl is not installed.
"""
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock
from urllib.parse import quote, urlsplit
from xml.etree import ElementTree

SERVER = Path(__file__).resolve().parent / "server.lua"
START_TIMEOUT_SECONDS = 15
WAIT_SECONDS = 10
EIGHT_MB = 8 * 1024 * 1024

FEED = """<rss><channel><title>Test feed</title>
<item><guid>1</guid><title>First</title><link>/one</link>
<description>&lt;script&gt;x&lt;/script&gt;&lt;p&gt;Caf\u00e9&lt;/p&gt;
</description><pubDate>Tue, 05 Mar 2024 10:00:00 GMT</pubDate></item>
<item><guid>2</guid><title>Second</title></item></channel></rss>"""
PAGE = """<!doctype html><html><head><link rel="alternate"
type="application/rss+xml" href="/feed.xml"></head></html>"""

FETCH_SCRIPT = """local fetcher = require(args[2])
local options = { proxies = { unpack(args, 4) } }
fetcher.fetch(args[3], options, function(response, err)
    print(response and response.body or err)
end)"""


class Website(BaseHTTPRequestHandler):
    """Serves test feeds. `broken` and `seen` belong to the server object."""

    def do_GET(self):
        self.server.seen.append((self.path, dict(self.headers)))
        if self.path == "/feed.xml" and self.server.broken:
            self.answer(500, b"broken")
        elif self.path == "/feed.xml":
            self.serve_feed()
        elif self.path == "/moved":
            self.send_response(302)
            self.send_header("Location", "/feed.xml")
            self.end_headers()
        elif self.path == "/to-file":
            self.send_response(302)
            self.send_header("Location", "file:///etc/passwd")
            self.end_headers()
        elif self.path == "/page":
            self.answer(200, PAGE.encode())
        elif self.path == "/plain-page":
            self.answer(200, b"<!doctype html><html></html>")
        elif self.path == "/one":
            self.answer(200, b"<p>\xc4\xe3</p>",
                        {"Content-Type": "text/html; charset=gbk"})
        elif self.path == "/paper":
            self.answer(200, b"%PDF", {"Content-Type": "application/pdf"})
        elif self.path == "/huge":
            self.answer(200, b"x" * (EIGHT_MB + 1), send_length=False)
        else:
            self.answer(404, b"")

    def do_POST(self):
        """Behave like Leaf Wiki's API for saving a page."""
        length = int(self.headers["Content-Length"])
        page = json.loads(self.rfile.read(length))
        pages = self.server.pages
        if self.path != "/api/page" or page["revision"] != "":
            self.answer(400, b'{"error": "unexpected request"}')
        elif page["id"] == "bad":
            self.answer(400, b'{"error": "Invalid page name"}')
        elif page["id"] in pages:
            self.answer(409, b'{"error": "changed"}')
        else:
            pages[page["id"]] = page["content"]
            self.answer(200, json.dumps(page).encode())

    def serve_feed(self):
        if self.headers.get("If-None-Match") == '"v1"':
            self.send_response(304)
            self.end_headers()
            return
        self.answer(200, self.server.feed.encode(), {"ETag": '"v1"'})

    def answer(self, status, body, headers=None, send_length=True):
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        if send_length:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass  # curl stopped reading, as it should for /huge

    def log_message(self, *_):
        pass


class Proxy(Website):
    """An office proxy: it is asked for whole addresses, not paths."""

    def do_GET(self):
        self.path = urlsplit(self.path).path
        super().do_GET()


class RefusingProxy(Website):
    """A proxy that answers server.status to every request."""

    def do_GET(self):
        self.server.seen.append((self.path, dict(self.headers)))
        self.answer(self.server.status, b"proxied",
                    {"Proxy-Authenticate": "NTLM"})

    do_CONNECT = do_GET


class App:
    """One running feeds server that keeps its files in `directory`."""

    def __init__(self, directory, *arguments):
        self.directory = Path(directory)
        self.log = open(self.directory / "log", "a+", encoding="utf-8")
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            self.port = reservation.getsockname()[1]
        self.process = subprocess.Popen(
            build_command(directory, "--port", str(self.port), *arguments),
            cwd=directory, stdout=self.log, stderr=subprocess.STDOUT,
            env=make_environment(),
        )
        deadline = time.monotonic() + START_TIMEOUT_SECONDS
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                self.request("GET", "/")
                return
            except OSError:
                time.sleep(0.05)
        self.stop()
        raise AssertionError("no startup:\n" + self.read_log())

    def stop(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.log.close()

    def read_log(self):
        return (self.directory / "log").read_text(encoding="utf-8")

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection(
            "127.0.0.1", self.port, timeout=30
        )
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            return (response.status, dict(response.getheaders()),
                    response.read().decode())
        finally:
            connection.close()

    def get(self, path):
        status, _, body = self.request("GET", path)
        assert status == 200, body
        return json.loads(body)

    def post(self, path, value):
        status, _, body = self.request(
            "POST", path, json.dumps(value),
            {"Content-Type": "application/json"},
        )
        return status, json.loads(body) if status == 200 else body


def make_environment():
    """Reach the local website directly, and ignore a saved SQLite choice."""
    ignored = {"http_proxy", "https_proxy", "all_proxy", "feeds_sqlite3"}
    return {name: value for name, value in os.environ.items()
            if name.lower() not in ignored}


def build_command(directory, *arguments):
    return ["luvit", str(SERVER), "--db", f"{directory}/data/feeds.db",
            "--config", f"{directory}/config.json", *arguments]


@unittest.skipUnless(shutil.which("luvit") and shutil.which("curl"),
                     "needs luvit and curl")
class FeedsTest(unittest.TestCase):
    def setUp(self):
        # The name checks spaces and characters outside every code page.
        self.directory = tempfile.mkdtemp(prefix="feeds \u8ba2\u9605 ")
        self.addCleanup(shutil.rmtree, self.directory, ignore_errors=True)

    def start_app(self, *arguments):
        app = App(self.directory, *arguments)
        self.addCleanup(app.stop)
        return app

    def start_website(self, tls=None):
        website = ThreadingHTTPServer(("127.0.0.1", 0), Website)
        if tls:
            website.socket = tls.wrap_socket(website.socket, server_side=True)
        website.broken = False
        website.feed = FEED
        website.pages = {}
        website.seen = []
        threading.Thread(target=website.serve_forever, daemon=True).start()
        self.addCleanup(website.server_close)
        self.addCleanup(website.shutdown)
        scheme = "https" if tls else "http"
        return website, f"{scheme}://127.0.0.1:{website.server_port}"

    def make_untrusted_tls(self):
        """Return a TLS context with a certificate that nobody trusts."""
        key, certificate = (f"{self.directory}/{name}.pem"
                            for name in ("key", "certificate"))
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-subj", "/CN=office", "-keyout", key, "-out", certificate],
            check=True, capture_output=True,
        )
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certificate, key)
        return context

    def replace_curl(self, script):
        """Put a shell script in front of curl; $CURL is the real one."""
        folder = Path(self.directory, "bin")
        folder.mkdir()
        stand_in = folder / "curl"
        stand_in.write_text(f"#!/bin/sh\nCURL='{shutil.which('curl')}'\n"
                            + script, encoding="utf-8")
        stand_in.chmod(0o755)
        path = f"{folder}{os.pathsep}{os.environ['PATH']}"
        patch = mock.patch.dict(os.environ, PATH=path)
        patch.start()
        self.addCleanup(patch.stop)

    def refresh(self, app):
        self.assertEqual(app.post("/api/refresh", {})[0], 200)
        return self.wait_until_idle(app)

    def wait_until_idle(self, app):
        deadline = time.monotonic() + WAIT_SECONDS
        while time.monotonic() < deadline:
            overview = app.get("/api/feeds")
            if overview["busy_count"] == 0:
                return overview
            time.sleep(0.05)
        self.fail("the refresh did not end")

    def run_to_exit(self, *arguments):
        result = subprocess.run(
            build_command(self.directory, *arguments), cwd=self.directory,
            capture_output=True, text=True, timeout=START_TIMEOUT_SECONDS,
            encoding="utf-8", env=make_environment(),
        )
        return result.returncode, result.stdout, result.stderr

    def test_add_read_star_and_restart(self):
        app = self.start_app()
        _, site = self.start_website()
        status, added = app.post("/api/feeds", {"url": site + "/feed.xml"})
        self.assertEqual((status, added), (200, {"id": 1}))

        overview = app.get("/api/feeds")
        self.assertEqual(overview["unread"], 2)
        self.assertEqual(overview["feeds"][0]["title"], "Test feed")
        found = app.get("/api/articles?view=unread&search=caf%C3%A9")
        self.assertEqual([a["title"] for a in found["articles"]], ["First"])

        article_id = found["articles"][0]["id"]
        marks = {"id": article_id, "is_read": True, "is_starred": True}
        self.assertEqual(app.post("/api/article", marks)[0], 200)
        app.stop()

        app = self.start_app()
        article = app.get(f"/api/article?id={article_id}")
        self.assertEqual(article["link"], site + "/one")
        self.assertEqual(article["published"], 1709632800)
        self.assertEqual((article["is_read"], article["is_starred"]), (1, 1))

        app.post("/api/mark-all-read", {"last_id": 2})
        self.assertEqual(app.get("/api/feeds")["unread"], 0)
        app.post("/api/feeds/delete", {"id": 1})
        self.assertEqual(app.get("/api/feeds")["feeds"], [])

    def test_import_and_export(self):
        app = self.start_app()
        _, site = self.start_website()
        text = f"""<opml version="1.0"><body><outline text="Caf\u00e9 &amp; co">
            <outline text="One" xmlUrl="{site}/feed.xml"/>
            <outline text="Gone" xmlUrl="{site}/missing"/>
            <outline text="Bad" xmlUrl="file:///etc/passwd"/></outline>
            <outline text="Again" xmlUrl="{site}/feed.xml"/></body></opml>"""
        status, result = app.post("/api/opml", {"text": text})
        self.assertEqual((status, result),
                         (200, {"added": 2, "known": 1, "invalid": 1}))
        gone, loaded = self.wait_until_idle(app)["feeds"]
        self.assertEqual((loaded["title"], loaded["unread"]),
                         ("Test feed", 2))
        self.assertEqual(gone["title"], "Gone")
        self.assertIn("404", gone["error"])
        self.assertEqual(gone["folder"], "Caf\u00e9 & co")

        status, headers, exported = app.request("GET", "/api/opml")
        self.assertEqual(status, 200)
        self.assertIn("feeds.opml", headers["Content-Disposition"])
        outlines = ElementTree.fromstring(exported.encode()).iter("outline")
        self.assertEqual(
            [outline.get("xmlUrl") for outline in outlines],
            [None, site + "/missing", site + "/feed.xml"])
        self.assertEqual(
            app.post("/api/opml", {"text": exported})[1],
            {"added": 0, "known": 2, "invalid": 0})

    def test_suggestions_are_followed_once(self):
        app = self.start_app()
        _, site = self.start_website()
        body = {"sites": [{"name": "Good", "url": site + "/feed.xml"},
                          {"name": "Gone", "url": site + "/missing"}]}
        self.assertEqual(app.post("/api/suggestions", body),
                         (200, {"added": 2}))
        gone, loaded = self.wait_until_idle(app)["feeds"]
        self.assertEqual((loaded["title"], loaded["unread"]),
                         ("Test feed", 2))
        self.assertIn("404", gone["error"])

        app.post("/api/feeds/delete", {"id": loaded["id"]})
        app.stop()
        app = self.start_app()
        self.assertEqual(app.post("/api/suggestions", body),
                         (200, {"added": 0}))
        feeds = app.get("/api/feeds")["feeds"]
        self.assertEqual([feed["title"] for feed in feeds], ["Gone"])

    def test_invalid_suggestions_are_refused(self):
        app = self.start_app()
        good = {"name": "Good", "url": "https://a.test/"}
        for sites in (None, "x", ["x"], [good, {"url": good["url"]}],
                      [good, {"name": "Bad", "url": "file:///etc/passwd"}]):
            result = app.post("/api/suggestions", {"sites": sites})
            self.assertEqual(result[0], 400, result[1])
        self.assertEqual(app.get("/api/feeds")["feeds"], [])

    def test_lists_that_cannot_be_imported(self):
        app = self.start_app()
        outline = '<outline xmlUrl="https://a.test/"/>'
        for body, status, reason in (
                ({}, 400, "as text"),
                ({"text": "hello"}, 422, "not XML"),
                ({"text": f"<opml><body>{outline * 1001}</body></opml>"},
                 422, "1001 feeds"),
                ({"text": "x" * 1024 * 1024}, 413, "too large")):
            result = app.post("/api/opml", body)
            self.assertEqual(result[0], status, result[1])
            self.assertIn(reason, result[1])
        self.assertEqual(app.get("/api/feeds")["feeds"], [])

    def add_article(self, app, link):
        """Follow a feed whose only article has `link`; return its id."""
        website, site = self.start_website()
        website.feed = FEED.replace("/one", link)
        app.post("/api/feeds", {"url": site + "/feed.xml"})
        found = app.get("/api/articles?search=First")["articles"]
        return site, found[0]["id"]

    def request_page(self, app, article_id):
        """Return the raw answer, because a page can have any encoding."""
        connection = http.client.HTTPConnection("127.0.0.1", app.port,
                                                timeout=30)
        self.addCleanup(connection.close)
        connection.request("POST", "/api/article/page",
                           json.dumps({"id": article_id}),
                           {"Content-Type": "application/json"})
        response = connection.getresponse()
        return response.status, response.headers, response.read()

    def test_full_article(self):
        app = self.start_app()
        site, article_id = self.add_article(app, "/one")
        status, headers, body = self.request_page(app, article_id)
        self.assertEqual((status, body), (200, b"<p>\xc4\xe3</p>"))
        self.assertEqual(headers["Content-Type"], "application/octet-stream")
        self.assertEqual(headers["X-Page-Type"], "text/html; charset=gbk")
        self.assertEqual(headers["X-Page-Url"], site + "/one")

        full = {"id": article_id, "html": "<p>" + "\u4f60" * 50000}
        self.assertEqual(app.post("/api/article/full", full)[0], 200)
        app.post("/api/refresh", {})
        self.wait_until_idle(app)
        article = app.get(f"/api/article?id={article_id}")
        self.assertEqual(article["full_html"], full["html"])
        self.assertIn("Caf\u00e9", article["html"])

        for body, status in (({"id": 99, "html": "x"}, 404),
                             ({"id": article_id}, 400),
                             ({"id": article_id, "html": ""}, 400)):
            self.assertEqual(app.post("/api/article/full", body)[0], status)

    def test_full_articles_that_cannot_be_loaded(self):
        for link, status, reason in (
                ("/paper", 422, b"application/pdf"),
                ("/missing", 422, b"HTTP status 404"),
                ("", 422, b"no link")):
            app = App(tempfile.mkdtemp(dir=self.directory))
            self.addCleanup(app.stop)
            _, article_id = self.add_article(app, link)
            result = self.request_page(app, article_id)
            self.assertEqual(result[0], status, result[2])
            self.assertIn(reason, result[2])
        self.assertEqual(self.request_page(app, 99)[0], 404)

    def test_save_to_wiki(self):
        website, site = self.start_website()
        app = self.start_app("--wiki", site)
        page = {"page": "Articles/\u4f60", "content": "\u597d" * 100000}
        self.assertEqual(app.post("/api/article/wiki", page),
                         (200, {"page": page["page"]}))
        self.assertEqual(website.pages, {page["page"]: page["content"]})

        changed = {**page, "content": "other"}
        status, reason = app.post("/api/article/wiki", changed)
        self.assertEqual(status, 502)
        self.assertIn("already has a page", reason)
        self.assertEqual(website.pages[page["page"]], page["content"])
        status, reason = app.post("/api/article/wiki",
                                  {"page": "bad", "content": ""})
        self.assertIn("Invalid page name", reason)
        self.assertEqual(app.post("/api/article/wiki", {})[0], 400)

    def test_wiki_that_is_not_running(self):
        app = self.start_app("--wiki", "http://127.0.0.1:1")
        status, reason = app.post("/api/article/wiki",
                                  {"page": "x", "content": "y"})
        self.assertEqual(status, 502)
        self.assertRegex(
            reason, "Cannot reach Leaf Wiki: .*connect.*(port |:)1 ")
        self.assertIn("luvit luvit_web.lua wiki", reason)

    def test_folders(self):
        app = self.start_app()
        _, site = self.start_website()
        app.post("/api/feeds", {"url": site + "/feed.xml"})
        status, saved = app.post("/api/feeds/folder",
                                 {"id": 1, "folder": "  \u65b0\u95fb  & co "})
        self.assertEqual((status, saved),
                         (200, {"folder": "\u65b0\u95fb & co"}))
        name = quote(saved["folder"])
        found = app.get(f"/api/articles?folder={name}")
        self.assertEqual(len(found["articles"]), 2)
        self.assertEqual(app.get("/api/articles?folder=x")["articles"], [])
        app.post("/api/mark-all-read",
                 {"last_id": 9, "folder": saved["folder"]})
        self.assertEqual(app.get("/api/feeds")["unread"], 0)

        app.post("/api/feeds/folder", {"id": 1, "folder": " "})
        self.assertNotIn("folder", app.get("/api/feeds")["feeds"][0])
        for body, status in (({"id": 9, "folder": "x"}, 404),
                             ({"id": 1}, 400),
                             ({"id": 1, "folder": "x" * 101}, 400)):
            self.assertEqual(app.post("/api/feeds/folder", body)[0], status)

    def test_muted_words_are_saved(self):
        app = self.start_app()
        _, site = self.start_website()
        app.post("/api/feeds", {"url": site + "/feed.xml"})
        status, saved = app.post("/api/muted-words", {"text": "first\n"})
        self.assertEqual((status, saved), (200, {"words": ["first"]}))
        overview = app.get("/api/feeds")
        self.assertEqual((overview["unread"], overview["muted"]), (1, 1))
        app.stop()

        app = self.start_app()
        self.assertEqual(app.get("/api/muted-words"), {"words": ["first"]})
        self.assertEqual(app.post("/api/muted-words", {"text": "x" * 101})[0],
                         400)
        self.assertEqual(app.post("/api/muted-words", {})[0], 400)
        app.post("/api/muted-words", {"text": ""})
        self.assertEqual(app.get("/api/feeds")["unread"], 2)

    def test_website_address_finds_its_feed_once(self):
        app = self.start_app()
        _, site = self.start_website()
        self.assertEqual(app.post("/api/feeds", {"url": site + "/page"})[0],
                         200)
        feeds = app.get("/api/feeds")["feeds"]
        self.assertEqual(feeds[0]["url"], site + "/feed.xml")
        status, reason = app.post("/api/feeds", {"url": site + "/page"})
        self.assertEqual(status, 409)
        self.assertIn("already follow", reason)
        self.assertEqual(app.post("/api/feeds", {"url": site + "/moved"})[0],
                         200)

    def test_refresh_reports_errors_and_recovers(self):
        app = self.start_app()
        website, site = self.start_website()
        app.post("/api/feeds", {"url": site + "/feed.xml"})
        website.broken = True
        feed = self.refresh(app)["feeds"][0]
        self.assertIn("HTTP status 500", feed["error"])
        self.assertEqual(feed["unread"], 2)

        website.broken = False
        self.assertNotIn("error", self.refresh(app)["feeds"][0])
        headers = website.seen[-1][1]
        self.assertEqual(headers["If-None-Match"], '"v1"')
        self.assertEqual(headers["User-Agent"], "lualab-feeds/1.0")
        self.assertIn("gzip", headers["Accept-Encoding"])

    def test_feeds_that_cannot_be_added(self):
        app = self.start_app()
        _, site = self.start_website()
        for url, status, reason in (
                ("", 400, "not a web address"),
                ("file:///etc/passwd", 400, "not a web address"),
                (site + "/missing", 422, "HTTP status 404"),
                (site + "/plain-page", 422, "web page, not a feed"),
                (site + "/to-file", 422, "Cannot add"),
                (site + "/huge", 422, "larger than 8 MB"),
                ("http://127.0.0.1:1/", 422, "connect")):
            with self.subTest(url=url):
                result = app.post("/api/feeds", {"url": url})
                self.assertEqual(result[0], status, result[1])
                self.assertIn(reason, result[1])
        self.assertEqual(app.get("/api/feeds")["feeds"], [])

    def fetch_through_proxies(self, url, *proxies):
        """Return what a download through these addresses prints."""
        script = Path(self.directory, "fetch.lua")
        script.write_text(FETCH_SCRIPT, encoding="utf-8")
        result = subprocess.run(
            ["luvit", str(script), str(SERVER.parent / "fetcher"), url,
             *proxies],
            capture_output=True, text=True, timeout=START_TIMEOUT_SECONDS,
            env=make_environment())
        return result.stdout.strip()

    def start_proxy(self, status):
        """Start a proxy that answers `status` to everything."""
        proxy, proxy_url = self.start_website()
        proxy.status = status
        proxy.RequestHandlerClass = RefusingProxy
        return proxy, proxy_url

    def fetch_through_proxy(self, status, url):
        proxy, proxy_url = self.start_proxy(status)
        return self.fetch_through_proxies(url, proxy_url), proxy.seen

    def test_next_proxy_is_tried_when_one_fails(self):
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            unused = f"http://127.0.0.1:{reservation.getsockname()[1]}"
        _, busy = self.start_proxy(503)
        _, working = self.start_proxy(200)
        answer = self.fetch_through_proxies(
            "http://a.test/", unused, busy, working)
        self.assertEqual(answer, "proxied")

    def test_next_proxy_is_tried_for_a_secure_site(self):
        _, busy = self.start_proxy(503)
        other, other_url = self.start_proxy(502)
        answer = self.fetch_through_proxies("https://a.test/", busy,
                                            other_url)
        self.assertIn("refused this site (502)", answer)
        self.assertEqual(other.seen[0][0], "a.test:443")

    def test_website_refusals_are_not_repeated(self):
        first, first_url = self.start_proxy(404)
        other, other_url = self.start_proxy(200)
        answer = self.fetch_through_proxies("http://a.test/", first_url,
                                            other_url)
        self.assertIn("HTTP status 404", answer)
        self.assertEqual((len(first.seen), other.seen), (1, []))

    @unittest.skipIf(os.name == "nt", "the stand-in is a shell script")
    def test_proxy_can_be_turned_off(self):
        self.replace_curl("""export http_proxy=http://127.0.0.1:9
            unset no_proxy NO_PROXY
            exec "$CURL" "$@\"""")
        _, site = self.start_website()
        feed = {"url": site + "/feed.xml"}
        app = self.start_app()
        status, reason = app.post("/api/feeds", feed)
        self.assertEqual(status, 422)
        self.assertIn("127.0.0.1", reason)
        app.stop()

        app = self.start_app("--no-proxy")
        self.assertEqual(app.post("/api/feeds", feed), (200, {"id": 1}))
        self.assertIn("not using a proxy", app.read_log())

    def test_refusals_name_the_server(self):
        answer, _ = self.fetch_through_proxy(503, "http://a.test/")
        self.assertIn("HTTP status 503 (sent by BaseHTTP/", answer)

    def test_proxy_refusals_are_explained(self):
        for status, reason in ((503, "refused this site (503)"),
                               (407, "did not accept the login (407)")):
            answer, _ = self.fetch_through_proxy(status, "https://a.test/")
            self.assertIn("proxy " + reason, answer)
        answer, _ = self.fetch_through_proxy(407, "http://a.test/")
        self.assertIn("proxy did not accept the login (407)", answer)

    def test_proxy_gets_no_login_unless_it_asks(self):
        answer, seen = self.fetch_through_proxy(200, "http://a.test/")
        self.assertEqual(answer, "proxied")
        self.assertEqual(seen[0][0], "http://a.test/")
        self.assertNotIn("Proxy-Authorization", seen[0][1])

    @unittest.skipUnless(shutil.which("openssl"), "needs openssl")
    def test_untrusted_proxy_certificate_is_accepted(self):
        proxy, proxy_url = self.start_website(self.make_untrusted_tls())
        proxy.RequestHandlerClass = Proxy
        self.replace_curl(f'exec "$CURL" "$@" --proxy {proxy_url}\n')
        app = self.start_app()
        result = app.post("/api/feeds", {"url": "http://site.test/feed.xml"})
        self.assertEqual(result, (200, {"id": 1}))
        self.assertEqual(app.get("/api/feeds")["unread"], 2)
        self.assertIn("certificate of site.test could not be checked",
                      app.read_log())

    @unittest.skipUnless(shutil.which("openssl"), "needs openssl")
    def test_untrusted_certificate_is_accepted_with_a_warning(self):
        app = self.start_app()
        _, site = self.start_website(self.make_untrusted_tls())
        result = app.post("/api/feeds", {"url": site + "/feed.xml"})
        self.assertEqual(result, (200, {"id": 1}))
        self.assertNotIn("error", self.refresh(app)["feeds"][0])
        warning = "certificate of 127.0.0.1 could not be checked"
        self.assertEqual(app.read_log().count(warning), 1)

        status, reason = app.post("/api/feeds", {"url": site + "/missing"})
        self.assertEqual(status, 422)
        self.assertIn("HTTP status 404", reason)

    @unittest.skipIf(os.name == "nt", "the stand-in is a shell script")
    def test_blocked_revocation_check_is_skipped(self):
        self.replace_curl("""case "$*" in
            *--version*|*--insecure*--ssl-no-revoke*) exec "$CURL" "$@";;
            esac
            echo "curl: (35) schannel: CRYPT_E_NO_REVOCATION_CHECK" >&2
            exit 35""")
        app = self.start_app()
        _, site = self.start_website()
        result = app.post("/api/feeds", {"url": site + "/feed.xml"})
        self.assertEqual(result, (200, {"id": 1}))
        self.assertIn("CRYPT_E_NO_REVOCATION_CHECK", app.read_log())

    @unittest.skipIf(os.name == "nt", "the stand-in is a shell script")
    def test_curl_without_compression(self):
        self.replace_curl("""case "$*" in
            --version) echo "curl 8.0"; echo "Features: IPv6 SSL"; exit;;
            *--compressed*)
                echo "curl: option --compressed: not supported" >&2
                exit 2;;
            esac
            exec "$CURL" "$@\"""")
        app = self.start_app()
        website, site = self.start_website()
        result = app.post("/api/feeds", {"url": site + "/feed.xml"})
        self.assertEqual(result, (200, {"id": 1}))
        self.assertNotIn("Accept-Encoding", website.seen[-1][1])

    @unittest.skipIf(os.name == "nt", "the stand-in is a shell script")
    def test_rejected_curl_option_is_reported(self):
        self.replace_curl("""case "$*" in
            --version) exec "$CURL" "$@";;
            esac
            echo "curl: option --globoff: is unknown" >&2
            exit 2""")
        app = self.start_app()
        status, reason = app.post("/api/feeds", {"url": "http://a.test/"})
        self.assertEqual(status, 422)
        self.assertIn("option --globoff: is unknown", reason)

    def test_verified_downloads_do_not_warn(self):
        app = self.start_app()
        _, site = self.start_website()
        app.post("/api/feeds", {"url": site + "/feed.xml"})
        app.post("/api/feeds", {"url": "http://127.0.0.1:1/"})
        self.assertNotIn("certificate", app.read_log())

    def test_other_websites_are_refused(self):
        app = self.start_app()
        as_json = {"Content-Type": "application/json"}
        for method, headers, status in (
                ("GET", {"Host": "evil.test"}, 403),
                ("POST", {**as_json, "Origin": "http://evil.test"}, 403),
                ("POST", {"Content-Type": "text/plain"}, 415)):
            with self.subTest(headers=headers):
                result = app.request(method, "/api/refresh", "{}", headers)
                self.assertEqual(result[0], status)
        _, headers, page = app.request("GET", "/")
        self.assertIn("script-src 'self'", headers["Content-Security-Policy"])
        self.assertIn("Powered by Luvit", page)

    def test_every_page_file_is_served(self):
        app = self.start_app()
        for file in (SERVER.parent / "public").iterdir():
            path = "/" if file.name == "index.html" else "/" + file.name
            self.assertEqual(app.request("GET", path)[0], 200, path)

    def test_invalid_requests(self):
        app = self.start_app()
        for path in ("view=x", "feed=-1", "before=x", "view=all&view=all"):
            status = app.request("GET", "/api/articles?" + path)[0]
            self.assertEqual(status, 400, path)
        self.assertEqual(app.request("GET", "/api/article?id=9")[0], 404)
        self.assertEqual(app.request("GET", "/../server.lua")[0], 404)
        self.assertEqual(app.post("/api/article", {"id": 9})[0], 404)
        self.assertEqual(app.post("/api/feeds", "text")[0], 400)
        self.assertEqual(app.post("/api/feeds", {"url": "x" * 70000})[0], 413)

    def test_command_line_errors(self):
        for arguments, code, reason in (
                (["--port", "x"], 2, "--port needs a whole number"),
                (["--interval", "1"], 2, "from 5 to 10080"),
                (["--db"], 2, "--db needs a value"),
                (["--wiki", "ftp://x"], 2, "--wiki needs an address"),
                (["--nope"], 2, "unknown option: --nope"),
                (["--sqlite-dll", "missing.dll"], 1, "--sqlite-select")):
            with self.subTest(arguments=arguments):
                result = self.run_to_exit(*arguments)
                self.assertEqual(result[0], code, result)
                self.assertIn(reason, result[2])
        code, stdout, _ = self.run_to_exit("--help")
        self.assertEqual(code, 0)
        self.assertIn("usage: luvit feeds/server.lua", stdout)

    def test_busy_port_is_reported(self):
        with socket.create_server(("127.0.0.1", 0)) as busy:
            code, _, stderr = self.run_to_exit(
                "--port", str(busy.getsockname()[1])
            )
        self.assertEqual(code, 1)
        self.assertIn("pick another --port", stderr)

    def test_damaged_files_are_reported_and_kept(self):
        config = Path(self.directory, "config.json")
        config.write_text("{bad", encoding="utf-8")
        code, _, stderr = self.run_to_exit("--port", "0")
        self.assertEqual(code, 1)
        self.assertIn("not a JSON object", stderr)
        self.assertEqual(config.read_text(encoding="utf-8"), "{bad")

        config.unlink()
        database = Path(self.directory, "data", "feeds.db")
        database.parent.mkdir()
        database.write_text("not a database" * 100, encoding="utf-8")
        code, _, stderr = self.run_to_exit("--port", "0")
        self.assertEqual(code, 1)
        self.assertIn("not a database", stderr)
        self.assertIn("not a database",
                      database.read_text(encoding="utf-8"))

    @unittest.skipUnless(os.name == "nt", "only Windows saves a choice")
    def test_sqlite_choice_is_saved_and_checked(self):
        config = Path(self.directory, "config.json")
        config.write_text('{"other": 1}', encoding="utf-8")
        result = subprocess.run(
            build_command(self.directory, "--sqlite-select"), input="1\n",
            capture_output=True, text=True, timeout=START_TIMEOUT_SECONDS,
            encoding="utf-8", env=make_environment(),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        saved = json.loads(config.read_text(encoding="utf-8"))
        self.assertEqual(saved["other"], 1)
        self.assertTrue(Path(saved["sqlite_dll"]).is_file())

        saved["sqlite_dll"] = f"{self.directory}/gone.dll"
        config.write_text(json.dumps(saved), encoding="utf-8")
        code, _, stderr = self.run_to_exit("--port", "0")
        self.assertEqual(code, 1)
        self.assertIn("gone.dll", stderr)
        self.assertIn("--sqlite-select", stderr)


if __name__ == "__main__":
    unittest.main()
