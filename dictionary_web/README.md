# Wordbook

A local vocabulary web app built with **LuaJIT and FFI**: Linux sockets or Windows Winsock serve
the browser UI, SQLite stores your word journal, and HTTPS uses libcurl on Linux
or the built-in WinHTTP client on Windows.
No Python backend or npm installation is needed.

## Run

Install LuaJIT, SQLite, libcurl, and OpenSSL shared libraries. On Debian/Ubuntu:

```sh
sudo apt install luajit libsqlite3-0 libcurl4 libssl3
luajit dictionary_web/app.lua
```

Open **http://127.0.0.1:8030**. From any directory, use an absolute script path.
The server supports Linux and Windows and defaults to loopback for personal use.

Set up the offline dictionary with one command from the repository root:

```sh
luajit download_dict.lua
```

The script needs Git, LuaJIT, and SQLite. It downloads Wordset into the ignored
`downloads/wordset-dictionary/` directory, validates all 27 JSON files, imports
definitions into `.dict.db` in one transaction, and rebuilds the full-text
index. Saved vocabulary, notes, study plans, and reviews are preserved. If the
dictionary is already populated, it skips downloading/importing. Use `--force`
to refresh, or `--db PATH --cache-dir PATH` for custom locations. On Windows,
download directories are created through native APIs and Git runs directly with
Unicode arguments; Unix `mkdir` or a Unix shell is not required. Git output and
failures remain visible.

Both applications automatically run setup when their selected dictionary is
missing or empty. Normal launches are sufficient:

```sh
luajit dictionary_web/app.lua --host 0.0.0.0
```

The TUI/CLI checks before running its normal commands:

```sh
luajit ffi_dict.lua review
luajit ffi_dict.lua lookup hello
```

To refresh manually, even when dictionary data is already present:

```sh
luajit ffi_dict.lua --import-dict
luajit dictionary_web/app.lua --host 0.0.0.0 --import-dict
```

The TUI option can be combined with a command; without one it refreshes and
exits. The web option refreshes, then starts serving. `--no-auto-import`
disables automatic setup. `--auto-import` is still accepted for compatibility.

This uses the database selected by `--dict-db` (default: the repo's `.dict.db`).
It downloads only if that dictionary is empty or missing; startup reports and
stops on download/import failure. `--dict-db none` skips setup and disables
local integration, and cannot be combined with `--import-dict`. Help, built-in
TUI tests and explicit file-import commands do not trigger automatic setup.

```sh
luajit dictionary_web/app.lua --port 8080 --db /path/to/words.db
luajit dictionary_web/app.lua --help
```

To allow other computers to access the app, listen on all IPv4 and IPv6 interfaces:

```sh
luajit dictionary_web/app.lua --host 0.0.0.0 --port 8030
```

Open `http://<server-IP>:8030` or `http://<server-name>:8030` from another computer.
LAN mode requires operating system IPv6 support; startup reports a visible error
if a dual-stack listener cannot be created. Allow TCP port 8030 in
the server firewall. All visitors share the same journal and can edit notes
and review progress; the app has no login. Internet access also depends on
your router's port forwarding and network configuration. This option does
not enable IPv6 listening.

To stop other websites from reaching your journal, requests are accepted only for
known host names. The default mode accepts `127.0.0.1` and `localhost`. LAN mode
also accepts IPv4 addresses, single-word names, and `.local` names. Allow any
other name, such as one used by a reverse proxy, with `--allow-host NAME`; repeat
it for each name:

```sh
luajit dictionary_web/app.lua --host 0.0.0.0 --allow-host words.example.com
```

Windows uses its built-in WinHTTP HTTPS client by default. No curl DLL selection
is needed for normal lookups. It uses automatic Windows system/user proxy and
authentication handling, browser-like headers, HTTPS-only redirects, and the normal
Windows certificate and hostname checks. Responses are limited to 2 MB and requests
have an 18-second total deadline. Linux continues to use libcurl.

Old saved curl paths do not affect the default Windows client. To reset a saved
client override, run:

```powershell
luajit dictionary_web/app.lua --http-client native --proxy auto --save-config
```

`--http-client curl` retains the optional libcurl transport and its existing TLS,
proxy, and DLL settings. Explicit `--curl-select`/`--curl-dll` chooses curl; saving
that selection also saves `http_client: "curl"`. Native proxy overrides support
`auto`, `none`, or an HTTP proxy URL; use the curl client for SOCKS/HTTPS proxy URLs.
The curl-specific revocation option does not alter native Windows TLS defaults.

SQLite DLL selection on Windows:

```powershell
luajit dictionary_web/app.lua --sqlite-list
luajit dictionary_web/app.lua --sqlite-select
luajit dictionary_web/app.lua --sqlite-dll C:/SQLite/sqlite3.dll --save-config
```

`--sqlite-select` validates the chosen library, saves its path, verifies the file,
and exits without opening application databases or starting the server. Both the
web journal and shared vocabulary binding use the same library. Validation checks
LuaJIT architecture, required APIs, UPSERT, and FTS5 search support.

Configuration defaults to `%APPDATA%/wordbook/config.json` on Windows and
`$XDG_CONFIG_HOME/wordbook/config.json` (or `~/.config/wordbook/config.json`) on Linux.
Use `--config FILE` to choose another file. Existing settings are preserved and
missing configuration directories are created when saving. Selection precedence is
`--sqlite-dll`, `WORDBOOK_SQLITE3`, then saved `sqlite_dll`. Invalid explicit or saved
pins produce an error; `--sqlite-select` ignores old environment and saved pins so
you can repair them. `--sqlite-list` lists paths and sources without loading DLLs.
These settings configure the web app; standalone `ffi_dict.lua` keeps its own loader.

Optional curl client DLL selection on Windows:

```powershell
luajit dictionary_web/app.lua --curl-list
luajit dictionary_web/app.lua --curl-select
luajit dictionary_web/app.lua --curl-dll C:/Curl/libcurl.dll --save-config
```

Listing shows concrete paths and sources without loading DLLs. Selection checks
architecture, required curl APIs, initialization, and advertised HTTPS support,
then saves and verifies `curl_dll` in the same configuration file as `sqlite_dll`.
Other settings are preserved. `--curl-select` exits without opening databases or
starting the server; it ignores old saved/environment curl pins so you can repair them.
Override precedence is `--curl-dll`, `WORDBOOK_CURL_DLL`, then saved `curl_dll`.
Invalid pins fail clearly. Automatic discovery skips incompatible candidates and
reports them; without a usable DLL, online lookups report the missing dependency
and local features remain available. Startup prints the chosen path, version, and
TLS backend. Request failures include curl's detailed error, selected DLL, and URL.
HTTPS capability validation does not guarantee office proxy or firewall access.

For office networks where Schannel reports `CRYPT_E_NO_REVOCATION_CHECK` or
unavailable revocation information, enable and save best-effort revocation:

```powershell
luajit dictionary_web/app.lua --tls-revoke-best-effort --save-config
```

The setting is saved as `tls_revoke_best_effort: true`. Strict backend defaults
apply until explicitly enabled. With Schannel curl 7.70 or newer, best effort
tolerates missing/offline revocation information; certificate trust and hostname
verification stay enabled. Startup prints the active mode. Other TLS backends
retain their defaults and report that this setting is inactive. This configures
web lookups, including Dict.cn and Iciba; it does not change Git's TLS settings.
Restore the default and save it with `--tls-revoke-strict --save-config`.

With the optional curl client on Windows, HTTP requests use the current user's Windows proxy settings by default,
including static proxies, bypass lists, and per-URL PAC resolution. Explicit curl
proxy environment variables take precedence. PAC errors are reported with recovery
instructions; a configured static proxy is used as a visible fallback when available.
Public dictionary pages use browser-like headers, HTTP/1.1, and automatic response
decompression while retaining HTTPS and certificate verification.

Override and save the proxy route when needed:

```powershell
luajit dictionary_web/app.lua --proxy http://proxy.example:8080 --save-config
luajit dictionary_web/app.lua --proxy none --save-config
luajit dictionary_web/app.lua --proxy auto --save-config
```

`auto` is the default; Linux retains curl's environment-based routing. `none`
forces a direct connection. Saved `proxy` settings are overridden by `--proxy`.
These settings affect dictionary web requests, not Git downloads. Request failures
include the route source to help diagnose office proxy differences.

The default database is `dictionary_web/wordbook.db`, ignored by Git. Back up
that file with the app stopped. Ctrl-C and SIGTERM close the server and database.
HTTP connections are handled concurrently. On Linux, up to four background workers fetch
online dictionaries and proverbs while notes, reviews, statistics, and local
lookups remain available. The queue holds up to 20 jobs; excess requests show
a retry message. Each HTTPS call has a 12-second timeout, with overall worker
limits of 30 seconds for a dictionary, 15 seconds for the daily feed, and 75
seconds for a multi-provider proverb. Shutdown terminates and reaps workers.

On Windows, provider requests run inline because the Linux worker pool requires
`fork` and `pipe`. Startup prints this mode explicitly. Online lookups can delay
other requests until they complete or time out; local lookup and saved dictionary data
remain available. Windows uses the Winsock HTTP server. Forcefully terminating
the process does not run graceful cleanup.
Fortune is Linux-only: Windows excludes it from All proverb sources. Selecting
Fortune explicitly shows a message to choose another source and runs no command.

## Color themes

Use the header's **Theme** selector for Paper (the default), Midnight, Sepia,
Ocean, or System. The choice is saved in this browser and applied before the page
renders. System follows your device's light/dark preference, including changes
while the app is open. Theme selection still works for the current session when
browser storage is unavailable.

## Dictionary sources

**All dictionaries** is the default search option. It displays results in this order: Iciba, Local dictionary, dict.cn, and Youdao,
with separately labeled cards updated as each source finishes.
Unknown words and connection failures appear
on the affected source's card; successful results remain available. You can
still select a single source. The API also accepts `source: "all"` and returns
a `results` array. A word saved from several dictionaries is one card in My words and
Review: it shows every source's definitions and keeps the schedule of the most-reviewed
entry. Deleting it removes all of them. CSV export still lists each source. Local requests are issued first, and online sources run in background workers.
The browser keeps Iciba first regardless of completion order.

- **Local dictionary** reads imported definitions and
  saved vocabulary from the repository's `.dict.db`, used by `ffi_dict.lua`.
  It works offline. Looking up an imported word adds it to the shared TUI deck.
  Missing local entries can still be looked up with an online source.
- **dict.cn / 海词** works without API credentials by reading its public word
  page. Definitions, pronunciation text, and bilingual examples are extracted.
  Page layout changes or provider blocking may prevent extraction; the app
  shows the failure and provides a link to the original entry.
- **Youdao / 有道** works without API credentials by reading its public result
  page. The parser extracts visible definitions, pronunciation text, and
  bilingual examples for English, Chinese, and phrase queries. It does not
  execute page JavaScript or bypass challenges; blocked or changed pages show
  a clear failure with an original-source link.
  With credentials configured, it first uses the official dictionary API with
  v3 SHA256 signing and falls back to the public page if the API fails.
  Set `YOUDAO_APP_KEY` and `YOUDAO_APP_SECRET` in the server environment.
  Dictionary-service access must also be enabled for your Youdao application;
  ordinary translation credentials alone may not be enough. See
  <https://ai.youdao.com/DOCSIRMA/html/dictionary/api/ydcd/index.html>.

Youdao API keys stay in the server environment. Without them, Youdao uses its
public page. Only lookups with a usable definition are saved. Merriam-Webster
is no longer a supported search source; any older saved entries are retained
as archived entries, and their lookup buttons search the remaining sources.
Requests do not execute a shell or put credentials in command arguments.

## Learning features

- The web app automatically opens `.dict.db` beside `ffi_dict.lua` when it
  exists. Use `--dict-db /path/to/dictionary.db` for another TUI database, or
  `--dict-db none` to disable integration. Missing files are not created by the
  web app; use the existing TUI import commands to create/populate one.
- Existing TUI vocabulary appears in My words and Review with a **Shared with
  TUI** label. Imported dictionary entries are searchable through Local
  dictionary; the entire dictionary is not added to your review queue.
- Notes on shared words update the TUI's mnemonic field. Review cards
  offer **Again / Hard / Good / Easy**, using the existing SM-2 scheduler. Shared
  words write the same `srs` and `reviews` tables. Changes made in either interface
  appear when you reopen the relevant view or look up the word again.
- Online history remains in `wordbook.db`. If an online query matches a shared
  deck word, its note and review controls use that shared word; My words avoids
  duplicate entries. Online-only words use the same scheduler, stored in
  `wordbook.db`. Words reviewed before this keep their earlier interval.

- Failed, missing, or empty-definition results do not create history or
  increment lookup counts. In All dictionaries, only successful sources are
  saved. A failed refresh leaves any existing word, notes, and history unchanged.
  Existing history from earlier app versions is retained.
- Queries are trimmed and ASCII-case normalized, with one SQLite row per
  word/source. Repeated lookups update the count and last-seen timestamp.
- dict.cn definitions are saved and reused for 24 hours.
  After expiry, a lookup refreshes the definition. If refresh fails, an older
  saved definition is explicitly labeled.
- **Youdao forbids caching returned dictionary data**, so only the queried
  word, history, review state, and your own study notes are persisted for that
  source. Its definitions appear only during the current lookup.
- My words filters your journal. Add your own study notes from a lookup result.
- My words also has a **Delete** button with confirmation. For online-only
  entries it removes the word from every source, with its notes/review state. For
  shared TUI vocabulary it removes the deck word, mnemonic, scheduling, review
  history, study-plan membership, and matching web history together. Imported
  dictionary entries remain searchable, and another lookup can save the word
  again. Cancelling the confirmation makes no changes.
- Review reveals saved definitions and notes. **Again** schedules a review in
  10 minutes and restarts the interval. **Good** schedules 1, then 3 days, then
  grows with how easy the word has been; **Hard** and **Easy** shorten or
  lengthen it.
- With local integration, the daily word matches the TUI's daily selection:
  saved vocabulary first, imported dictionary otherwise. A curated selection
  is the fallback when no local words are available. Proverbs rotate from a
  collection of traditional sayings. Selections change at **UTC midnight**
  and are independent of provider “word of the day” feeds.
- Pronunciation playback uses browser speech synthesis when available; voice
  availability depends on the browser and operating system.

Collected proverbs show one card per matching text and translation, ignoring extra
whitespace and retaining the newest matching entry. Repeated random fetches reuse
the saved entry. Different translations remain separate. Daily records and JSON
backups preserve all stored history, including older duplicate records. New quotes are
fetched only when you choose **Discover another** or a source. **Delete** on the Proverbs
page removes a proverb and its older duplicates; today's may return, as it is the daily one.

## Your meanings and learning statistics

Use **Your meaning** on a saved lookup or **Edit meaning** in My words to write
an explanation in your own words. Review shows it before provider definitions
and notes. It follows the word across sources and shared TUI entries, without
changing the provider definition, mnemonic, or review schedule. Meanings are
stored in Wordbook and included in JSON backups and CSV exports. An empty value
clears it. The limit is 4,000 UTF-8 bytes; longer text produces a validation error.

Use **Your example sentence** on a saved lookup or **Edit example** in My words
to write one sentence using the word. Review keeps it hidden until you reveal
the answer. The sentence follows the word across sources and shared TUI entries;
it does not replace provider examples or the TUI's existing example. An empty
value clears it. The limit is 4,000 UTF-8 bytes. JSON backups since version 3 and CSV
exports include personal examples; restoring version 1 or 2 leaves them empty.

**Statistics** shows saved words, due cards, today's reviews, a review streak,
vocabulary mastery (**New**, **Learning**, **Reviewing**, **Mastered**), a
**7-day review forecast**, a 30-day activity grid, and words with the most
**Again** grades. Days follow the clock of the computer running Wordbook.
Recall rate is the share of recorded grades above Again, based on your own
ratings. A streak continues through yesterday until today's first review.
Web and shared TUI review events are combined. Existing web review counts still
contribute to the lifetime total; their missing historical dates are not
invented. Version 1 backups retain those totals but contain no new web activity
history or personal meanings. Deleting a word removes its associated history.

API: `GET /api/stats`, and `POST /api/meaning` with
`{id, collection: "web"|"tui", meaning}`. Save an example with
`POST /api/example` and `{id, collection: "web"|"tui", example}`.

## Collections, tags, and review sessions

In **My words**, use **Organize** to assign a collection and up to eight tags.
Names allow up to 64 characters; tags are entered with commas between them.
Filter saved entries by **Collection**, **Tag**, **Status** (`Due now`,
`New (unreviewed)`, `Mastered`, or `Needs personal meaning`), or full-text search
across words, definitions, personal meanings, example sentences, and study notes,
and sort by **Recently seen**, **Alphabetical (A–Z)**, **Most looked up**,
**Due soonest**, or **Least reviewed**.
Collection and tag filters also appear in Review. Organization follows a word
across its online sources and shared TUI entry. It is stored in Wordbook; the
TUI's existing notes and review schedule remain shared as before.

Review starts with up to 20 due cards. Choose a collection, tag, card mode,
practice mode (**Flashcard**, **Reverse**, **Cloze sentence**, or **Dictation**),
and a limit of 1–200 cards, then select **Start session**. **Due** includes new and
previously reviewed words whose scheduled time has arrived. **New only** means
never reviewed; **Overdue** means previously reviewed and due; **All saved words**
also permits practice before the scheduled date. Cards use the existing web or
shared SM-2 scheduler and appear oldest-due first. Empty filters show all words.

## Backup and export

**Download backup** saves a version 4 JSON file with the web journal, notes,
review state, dated review history, your meanings and examples, saved proverbs, collections,
and tags. When local integration is
enabled, it also includes the saved TUI deck, SM-2 states, review history, and
study plan. Bulk imported dictionary definitions, API credentials, and browser
preferences are excluded. Youdao provider definitions are not exported.

**Restore backup…** accepts version 1, 2 and 3 files, validates the selected JSON file and asks for confirmation.
It replaces the web journal and organization; a backup containing shared data
also replaces the saved TUI deck and study plan. Imported dictionary definitions
remain. Download the current backup first if you want to retain the old journal.
Shared backups require local dictionary integration on the destination. Files
are limited to 16 MB; larger journals can use the stopped-database backup method
above. Validation and SQL failures leave existing saved data unchanged. Reload
other open browser tabs after restoring.

**Export CSV** downloads a readable word list with definitions, your meanings and examples, notes, tags,
collections, and review dates. Cells are quoted; formula-like text is prefixed
with an apostrophe for spreadsheet safety. CSV is not a restorable backup.

API: `GET /api/export?format=json|csv`, `POST /api/restore` with the JSON backup,
`POST /api/organize` with `{id, collection, folder, tags}`, and
`GET /api/session?folder=Books&tag=travel&mode=due&limit=20`. The `collection`
mutation field still identifies `web` or `tui`; `folder` is the user collection.
Ordinary requests retain the 8 KB limit; only restore accepts up to 16 MB.

## Verify

Run from the repository root. Node.js is needed only for the HTTP/scoping tests:

```sh
luajit dictionary_web/tests/test_app.lua
luajit dictionary_web/tests/test_shared.lua
luajit dictionary_web/tests/test_learning.lua
luajit dictionary_web/tests/test_insights.lua
luajit dictionary_web/tests/test_workers.lua
luajit tests/test_ffi_dict.lua
luajit tests/test_download_dict.lua
node --test dictionary_web/tests/test_http.js dictionary_web/tests/test_ui.js dictionary_web/tests/test_theme.js
node --check dictionary_web/static/app.js
node --check dictionary_web/static/theme.js
```

The Lua suite checks SQLite persistence, duplicate handling, cache expiry,
UTF-8 queries, parsing, signing, failure paths, study notes, scheduling, and
daily rotation. The Node suite launches the actual LuaJIT server with temporary
SQLite storage, exercises HTTP requests, restarts it to check persistence,
checks clean signal exits, and analyzes LuaJIT bytecode for undeclared globals.
Provider tests use controlled responses and do not require API keys. Browser-state
tests feed actual keyboard events and reverse asynchronous responses to check review
loading and autocomplete cancellation. Audio playback permits only HTTPS media on
`audio.dict.cn`, `dict.youdao.com`, and Iciba domains, with browser speech as fallback. Shared-data
tests use temporary TUI databases to verify two-way notes/reviews, all four
SM-2 grades, duplicate handling, overlapping IDs, and persistence. HTTP tests
disable the real `.dict.db` unless a temporary fixture is explicitly supplied.

For a real dict.cn smoke test while the app is running:

```sh
curl -sS http://127.0.0.1:8030/api/search \
  -H 'Content-Type: application/json' \
  -d '{"word":"serendipity","source":"dict.cn"}'
```

Manually verify Discover → My words → Review → Discover, saving a note,
revealing/grading a card, empty/filter states, and narrow/mobile layouts.
Youdao public-page verification does not require credentials. Live official
Youdao API verification requires valid credentials and
enabled provider accounts.
