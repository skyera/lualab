// Tests for sysmon_live/public/theme.js.
// Run: node --test sysmon_live/test_theme.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { nextTheme, resolveTheme } from "./public/theme.js";

test("resolveTheme defaults to light", () => {
  assert.equal(resolveTheme(null), "light");
  assert.equal(resolveTheme(undefined), "light");
  assert.equal(resolveTheme("light"), "light");
  assert.equal(resolveTheme("purple"), "light");
});

test("resolveTheme keeps a saved dark choice", () => {
  assert.equal(resolveTheme("dark"), "dark");
});

test("nextTheme flips between light and dark", () => {
  assert.equal(nextTheme("light"), "dark");
  assert.equal(nextTheme("dark"), "light");
  assert.equal(nextTheme(undefined), "dark");
});
