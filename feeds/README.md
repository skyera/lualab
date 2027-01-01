# Feed reader

Follows blogs, news sites, YouTube channels and anything else with an RSS or
Atom feed. Articles are stored on your computer, so you can read and search
them offline.

## Run

You need [Luvit](https://luvit.io), SQLite and `curl` (included in Windows 10
and later). From the repository root:

```sh
luvit feeds/server.lua          # then open http://127.0.0.1:8120
```

Type the address of a feed or a website and press **Add**. For a website, the
reader looks for the feed that its page names.

The reader follows a list of tech sites by itself when you open it. Each is
added only once, so one that you unsubscribe from stays away; **Suggested**
shows them all, to follow one again. To change the list, edit
`feeds/public/suggestions.js`.

| Key | Action |
|---|---|
| `j` / `k` | Next / previous article |
| `s` | Star or unstar the article |
| `f` | Load the full article, or switch back to the feed's version |
| `o` | Open the original page |
| `/` | Search |
| `r` | Refresh all feeds |
| `Esc` | Close the article |

## Good to know

- Each feed is checked every 30 minutes; change this with `--interval N`.
- A feed that fails is marked with ⚠ and keeps its articles. Open it to see
  the reason.
- **Mark all read** covers the open feed or folder, or all feeds, but not articles that
  arrived after you loaded the list.
- **Save to wiki** creates the page `Articles/<title>` in
  [Leaf Wiki](../wiki_web/README.md) from the version that you see, with a link
  to the original. Leaf Wiki must be running; use `--wiki ADDRESS` if it is not
  at `http://127.0.0.1:8115`. An existing page is never changed. Images become
  links.
- To put a feed in a folder, open the feed and press **Folder**. Open a folder
  to see the articles of all its feeds. A folder without feeds disappears.
- **Import** and **Export** read and write your list of feeds as an OPML file,
  which other readers use too. Articles and stars are not included. Of nested
  folders, only the innermost is kept.
- **Muted words** hides articles by their title. It matches whole words, so
  "ai" does not hide "maintain". The articles come back when you remove the
  word.
- Unsubscribing deletes the articles of that feed, including starred ones.
  Nothing else is deleted automatically.
- Many feeds contain only a summary. **Full article** loads the page and shows
  its text here. It is kept for reading offline, but search covers only the
  feed's text. The reader guesses which part of the page is the article, so
  some pages come out badly; pages that need JavaScript or a subscription do
  not work. **Open original** always shows the real page.
- Scripts, frames, forms and videos are removed from articles. Images load
  from the site that hosts them, so that site can see your IP address.
- Encodings other than UTF-8, UTF-16 and Western European (ISO-8859-1,
  Windows-1252) are reported as unsupported.
- Office networks often replace the certificates of websites, or have a proxy
  with a certificate of their own, which `curl` refuses. The reader then
  downloads without checking the certificate, as `yt` does, and prints a
  warning once for each website. On such a connection, others on the network
  could read or change what you download.
- On Windows, the reader uses the proxy in the Windows settings, as browsers
  do, and your Windows login if that proxy asks for one. If there are several,
  it tries them in order. To use another proxy, or on Linux, set the variables
  that curl reads, such as `HTTPS_PROXY`. They replace the Windows settings.
  Start the reader with `--no-proxy` to connect directly instead.
- If the proxy refuses a site that your browser cannot open either, your
  office blocks it, and the reader cannot load it.

The reader accepts connections from this computer only. To use it from another
device, open it through the [App Hub](../README.md#app-hub) with `--public`,
which asks for a password.

## Files

| | Windows | Linux |
|---|---|---|
| Articles | `%LOCALAPPDATA%\lualab-feeds\feeds.db` | `~/.local/share/lualab-feeds/feeds.db` |
| Settings | `%APPDATA%\lualab-feeds\config.json` | `~/.config/lualab-feeds/config.json` |

Use `--db FILE` and `--config FILE` for other places. Linux also honors
`XDG_DATA_HOME` and `XDG_CONFIG_HOME`.

## SQLite library

On Windows the first start checks the `sqlite3.dll` files it finds, asks if
there are several, and saves the choice. If the saved file disappears, the
reader stops with an error instead of switching to another one.

```sh
luvit feeds/server.lua --sqlite-list      # show the candidates
luvit feeds/server.lua --sqlite-select    # choose again and save
```

`--sqlite-dll FILE` comes first, then the `FEEDS_SQLITE3` variable, then the
saved choice.

## Tests

```sh
luajit feeds/test_text.lua
luajit feeds/test_parser.lua
luajit feeds/test_opml.lua
luajit feeds/test_store.lua
luajit feeds/test_proxy.lua
node --test feeds/test_public.mjs
python3 feeds/test_server.py
```
