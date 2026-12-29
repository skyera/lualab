// Tests for feeds/public: node --test feeds/test_public.mjs
import assert from "node:assert/strict";
import test from "node:test";

import { describeEmptyList, describeFeed, formatAge }
  from "./public/format.js";
import { classifyTag, toSafeUrl } from "./public/sanitize.js";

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
