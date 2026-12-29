// Tests for feeds/public: node --test feeds/test_public.mjs
import assert from "node:assert/strict";
import test from "node:test";

import {
  describeEmptyList, describeFeed, describeImport, describeMuted, formatAge,
  groupByFolder,
} from "./public/format.js";
import { extractContent, findCharset } from "./public/extract.js";
import { findKeyAction } from "./public/keys.js";
import { buildWikiPage, chooseWikiPageName, toMarkdown }
  from "./public/markdown.js";
import { classifyTag, toSafeUrl } from "./public/sanitize.js";
import { groupSuggestions, SUGGESTIONS } from "./public/suggestions.js";

const BASE = "https://example.com/blog/post";

/** Build a stand-in for an HTML element; strings become text. */
function el(tag, attributes = {}, ...children) {
  const node = {
    nodeType: 1,
    localName: tag,
    attributes,
    getAttribute: (name) => attributes[name] ?? null,
    setAttribute: (name, value) => { attributes[name] = value; },
    remove: () => {
      node.parent.childNodes = node.parent.childNodes.filter(
        (child) => child !== node);
    },
  };
  node.childNodes = children.map((child) =>
    typeof child === "string" ? { nodeType: 3, data: child } : child);
  for (const child of node.childNodes) {
    child.parent = node;
  }
  return node;
}

function readText(node) {
  return node.data ?? node.childNodes.map(readText).join("");
}

const LONG = "All of this belongs to the story. ".repeat(20);

test("ages use the largest unit that fits", () => {
  assert.equal(formatAge(1000, 1059), "now");
  assert.equal(formatAge(1000, 1060), "1m");
  assert.equal(formatAge(0, 3 * 86400 + 5), "3d");
  assert.equal(formatAge(2000, 1000), "now");
});

test("a feed shows its most important state", () => {
  const feed = { checked_at: 1000, error: "timed out", is_busy: true };
  assert.equal(describeFeed(feed, 5000), "Refreshing...");
  feed.is_busy = false;
  assert.equal(describeFeed(feed, 5000), "Last refresh failed: timed out");
  delete feed.error;
  assert.equal(describeFeed(feed, 5000), "Refreshed 1h ago");
  assert.equal(describeFeed({}, 5000), "Not refreshed yet");
});

test("an empty list says why", () => {
  const state = { search: "", view: "unread" };
  assert.match(describeEmptyList(state, 0), /Add the address/);
  assert.match(describeEmptyList(state, 1), /read everything/);
  assert.match(describeEmptyList({ ...state, search: "x" }, 1), /"x"/);
});

test("the number of hidden articles is told", () => {
  assert.match(describeMuted(0), /^No articles are/);
  assert.match(describeMuted(1), /^1 article is/);
  assert.match(describeMuted(2), /^2 articles are/);
});

test("folders come before loose feeds and count their articles", () => {
  const feeds = [
    { id: 1, unread: 1, folder: "zoo" }, { id: 2, unread: 5 },
    { id: 3, unread: 2, folder: "Art" }, { id: 4, unread: 3, folder: "zoo" },
  ];
  const { folders, loose } = groupByFolder(feeds);
  assert.deepEqual(folders.map((folder) => folder.name), ["Art", "zoo"]);
  assert.deepEqual(folders.map((folder) => folder.unread), [2, 4]);
  assert.deepEqual(folders[1].feeds.map((feed) => feed.id), [1, 4]);
  assert.deepEqual(loose.map((feed) => feed.id), [2]);
});

test("an import tells what happened to every feed", () => {
  assert.equal(describeImport({ added: 1, known: 0, invalid: 0 }),
    "Added 1 feed.");
  assert.equal(describeImport({ added: 0, known: 2, invalid: 1 }),
    "Added 0 feeds. You already follow 2 feeds. "
      + "Skipped 1 feed without a web address.");
});

test("keys act only when they are not typed text or shortcuts", () => {
  assert.equal(findKeyAction({ key: "o" }), "openOriginal");
  assert.equal(findKeyAction({ key: "/" }), "focusSearch");
  assert.equal(findKeyAction({ key: "r" }), "refresh");
  assert.equal(findKeyAction({ key: "r", ctrlKey: true }), null);
  assert.equal(findKeyAction({ key: "x" }), null);
  assert.equal(findKeyAction({ key: "toString" }), null);
  assert.equal(findKeyAction({ key: "o" }, true), null);
});

test("the article is found among the rest of a page", () => {
  const story = el("div", { class: "post-body" },
    el("h1", {}, "Title"), el("p", {}, LONG), el("p", {}, `${LONG}End.`),
    el("div", { class: "social-share" }, "Tell your friends"),
    el("pre", {}, el("div", { class: "comment" }, "-- code")));
  const body = el("body", { class: "has-sidebar" },
    el("nav", {}, "Home About"),
    el("div", { id: "page", class: "with sidebar" },
      el("ul", {}, el("li", {}, el("a", {}, LONG + LONG + LONG))),
      story, el("div", { id: "comments" }, "First! ", LONG)),
    el("footer", {}, "Copyright"));
  assert.equal(extractContent(body), story);
  assert.equal(readText(story), `${LONG}${LONG}End.-- code`);
});

test("an article in several parts is kept whole", () => {
  const article = el("article", {},
    el("section", {}, el("p", {}, LONG)),
    el("section", {}, el("p", {}, LONG)));
  const body = el("body", {}, el("div", {}, article), el("p", {}, "Bye"));
  assert.equal(extractContent(body), article);
});

test("long discussions are not taken for the article", () => {
  const story = el("div", { class: "ArticleText" }, el("p", {}, LONG));
  const comments = [1, 2, 3, 4].map(() =>
    el("details", { class: "CommentBox" }, el("p", {}, LONG + LONG)));
  const body = el("body", {}, el("main", {}, story, ...comments));
  assert.equal(extractContent(body), story);
});

test("a wrapper around the whole page is not removed", () => {
  for (const tag of ["form", "noscript"]) {
    const story = el("div", {}, el("p", {}, LONG));
    const body = el("body", {}, el("script", {}, LONG.repeat(9)),
      el(tag, {}, story, el("form", {}, "Log in")));
    assert.equal(extractContent(body), story, tag);
  }
});

test("lazy images get their address", () => {
  const image = el("img", { src: "blank.gif", "data-src": "real.png" });
  extractContent(el("body", {}, el("p", {}, LONG), image));
  assert.equal(image.getAttribute("src"), "real.png");
});

test("a page without an article gives nothing", () => {
  assert.equal(extractContent(el("body", {})), null);
  assert.equal(
    extractContent(el("body", {}, el("p", {}, "Enable JavaScript"))), null);
  assert.equal(extractContent(el("body", {}, el("a", {}, LONG))), null);
});

test("the encoding of a page comes from its bytes, server or text", () => {
  const encode = (text) => new TextEncoder().encode(text);
  assert.equal(findCharset("text/html; charset=GBK", encode("")), "GBK");
  assert.equal(findCharset('text/html;charset="utf-8"', encode("")), "utf-8");
  assert.equal(
    findCharset("text/html", encode('<meta charset="shift_jis">')),
    "shift_jis");
  assert.equal(findCharset("", encode(
    '<META http-equiv=x content="text/html; charset=big5">')), "big5");
  assert.equal(findCharset("text/html", encode("<p>charset=x")), "utf-8");
  assert.equal(findCharset("text/html; charset=GBK",
    new Uint8Array([0xef, 0xbb, 0xbf])), "utf-8");
});

const link = (href, ...children) => el("a", { href }, ...children);

test("inline HTML becomes Markdown", () => {
  const cases = [
    [["Hello\n  ", el("strong", {}, " big "), "world"], "Hello **big** world"],
    [[el("em", {}, "a"), el("code", {}, "x`y")], "*a*``x`y``"],
    [[el("b", {}, " "), "x", el("br"), "y"], "x\ny"],
    [[link("https://a.test/b_(c)", "see [1]")],
      "[see (1)](https://a.test/b_%28c%29)"],
    [[link("https://a.test/", el("img", { src: "https://a.test/i.png" }))],
      "[Image](https://a.test/)"],
    [[el("img", { src: "https://a.test/i.png", alt: "A [cat]" })],
      "[Image: A (cat)](https://a.test/i.png)"],
    [[el("a", {}, "no address")], "no address"],
  ];
  for (const [children, expected] of cases) {
    assert.equal(toMarkdown(el("div", {}, ...children)), expected);
  }
});

test("text that looks like Markdown stays text", () => {
  const cases = [
    ["2 * 3 [[Page]] `x`", "2 \\* 3 \\[\\[Page\\]\\] \\`x\\`"],
    ["#tag and C# #2", "\\#tag and C# \\#2"],
    ["snake_case _x_ ~~y~~", "snake_case \\_x\\_ \\~\\~y\\~\\~"],
    ["- item", "\\- item"],
    ["1. item", "1\\. item"],
    ["> quote", "\\> quote"],
    ["---", "\\---"],
    ["a \\ b", "a \\\\ b"],
  ];
  for (const [text, expected] of cases) {
    assert.equal(toMarkdown(el("p", {}, text)), expected);
  }
});

test("blocks are separated and nested", () => {
  const content = el("div", {},
    el("h2", {}, "Part"), "Loose ", el("i", {}, "text"),
    el("div", {}, el("p", {}, "One"), el("p", {}, " ")),
    el("ul", {}, " ", el("li", {}, "a", el("ol", {}, el("li", {}, "b"))),
      el("li", {}, el("p", {}, "c"), el("p", {}, "d"))),
    el("blockquote", {}, el("p", {}, "q"), el("p", {}, "r")),
    el("pre", {}, el("code", {}, "if x:\n\n  ```\n")), el("hr"));
  assert.equal(toMarkdown(content), [
    "## Part", "Loose *text*", "One", "- a\n  1. b\n- c\n\n  d",
    "> q\n>\n> r", "````\nif x:\n\n  ```\n````", "---",
  ].join("\n\n"));
});

test("tables with data stay tables, others become paragraphs", () => {
  const row = (tag, ...cells) =>
    el("tr", {}, ...cells.map((cell) => el(tag, {}, cell)));
  assert.equal(toMarkdown(el("div", {}, el("table", {},
    el("thead", {}, row("th", "A", "B")), el("tbody", {}, row("td", "1|2"))))),
  "| A | B |\n| --- | --- |\n| 1\\|2 |  |");
  assert.equal(toMarkdown(el("div", {}, el("table", {},
    row("td", el("p", {}, "x"), el("p", {}, "y"))))), "x\n\ny");
});

test("page names are valid in Leaf Wiki on every system", () => {
  const names = {
    "A: B/C? [x] #1": "A B C x 1",
    "...hidden. ": "hidden",
    "CON": "CON article",
    "nul.txt": "nul.txt article",
    "a.attachments": "a.attachments article",
    "???": "Untitled",
  };
  for (const [title, name] of Object.entries(names)) {
    assert.equal(chooseWikiPageName(title), `Articles/${name}`, title);
  }
  const long = chooseWikiPageName("\u4f60".repeat(300));
  assert.ok(new TextEncoder().encode(long).length <= 200);
  assert.ok(!long.includes("\ufffd"));
});

test("a wiki page names its source", () => {
  const page = buildWikiPage({
    title: "A *b*", link: "https://a.test/x", feed_title: "Feed [1]",
    author: "Ann", published: 1709632800,
  }, el("div", {}, el("p", {}, "Text")));
  assert.equal(page.id, "Articles/A b");
  assert.match(page.content, /^# A \\\*b\\\*\n\n\[Original article\]/);
  assert.ok(page.content.includes(
    "(https://a.test/x)\n\nFeed \\[1\\] · Ann · "));
  assert.match(page.content, /\n\nText\n$/);
});

test("only web addresses are kept", () => {
  assert.equal(toSafeUrl("../a.png", BASE), "https://example.com/a.png");
  assert.equal(toSafeUrl("//cdn.test/a", BASE), "https://cdn.test/a");
  for (const url of ["javascript:alert(1)", " java\nscript:alert(1)",
    "data:text/html,x", "file:///etc/passwd", "http://"]) {
    assert.equal(toSafeUrl(url, BASE), null, url);
  }
});

test("active content is dropped and unknown tags are unwrapped", () => {
  for (const tag of ["script", "style", "iframe", "svg", "math", "form"]) {
    assert.equal(classifyTag(tag), "drop", tag);
  }
  assert.equal(classifyTag("p"), "keep");
  assert.equal(classifyTag("custom-tag"), "unwrap");
  // Lazy-loading blogs keep the real image in here.
  assert.equal(classifyTag("noscript"), "unwrap");
});

test("suggestions are complete, secure and not repeated", () => {
  for (const site of SUGGESTIONS) {
    for (const key of ["topic", "name", "url", "description"]) {
      assert.ok(site[key], `${site.name} has no ${key}`);
    }
    assert.equal(new URL(site.url).protocol, "https:", site.name);
  }
  const urls = new Set(SUGGESTIONS.map((site) => site.url));
  assert.equal(urls.size, SUGGESTIONS.length);
});

test("suggestions are grouped and show which sites are followed", () => {
  const [first] = SUGGESTIONS;
  const sameFeed = first.url.replace("https://", "http://www.") + "/";
  const groups = groupSuggestions([{ url: sameFeed }]);
  const topics = groups.map((group) => group.topic);
  assert.equal(new Set(topics).size, topics.length);

  const sites = groups.flatMap((group) => group.sites);
  assert.equal(sites.length, SUGGESTIONS.length);
  const followed = sites.filter((site) => site.isFollowed);
  assert.deepEqual(followed.map((site) => site.url), [first.url]);
});
