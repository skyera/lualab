// Tests for feeds/public: node --test feeds/test_public.mjs
import assert from "node:assert/strict";
import test from "node:test";

import {
  describeEmptyList, describeFeed, describeImport, describeMuted, formatAge,
  groupByFolder,
} from "./public/format.js";
import { findKeyAction } from "./public/keys.js";
import { classifyTag, toSafeUrl } from "./public/sanitize.js";
import { groupSuggestions, SUGGESTIONS } from "./public/suggestions.js";

const BASE = "https://example.com/blog/post";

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
