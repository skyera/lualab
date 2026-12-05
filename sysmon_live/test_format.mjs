// Tests for sysmon_live/public/format.js.
// Run: node --test sysmon_live/test_format.mjs
import test from "node:test";
import assert from "node:assert/strict";
import {
  appendSample,
  formatBytes,
  formatPercent,
  formatRate,
  formatUptime,
  formatUsage,
  usageLevel,
} from "./public/format.js";

test("formatBytes picks a binary unit", () => {
  assert.equal(formatBytes(0), "0 B");
  assert.equal(formatBytes(1023), "1023 B");
  assert.equal(formatBytes(1536), "1.5 KB");
  assert.equal(formatBytes(16 * 1024 ** 3), "16.0 GB");
});

test("formatBytes shows n/a for missing values", () => {
  assert.equal(formatBytes(undefined), "n/a");
  assert.equal(formatBytes(null), "n/a");
});

test("formatRate appends per second", () => {
  assert.equal(formatRate(2048), "2.0 KB/s");
  assert.equal(formatRate(undefined), "n/a");
});

test("formatPercent rounds and handles missing", () => {
  assert.equal(formatPercent(37.26), "37%");
  assert.equal(formatPercent(undefined), "--");
});

test("formatUptime shows days, hours, minutes", () => {
  assert.equal(formatUptime(59), "0m");
  assert.equal(formatUptime(3 * 86400 + 4 * 3600 + 5 * 60), "3d 4h 5m");
  assert.equal(formatUptime(2 * 3600), "2h 0m");
  assert.equal(formatUptime(undefined), "n/a");
});

test("usageLevel maps percent to a severity class", () => {
  assert.equal(usageLevel(10), "ok");
  assert.equal(usageLevel(75), "warn");
  assert.equal(usageLevel(95), "crit");
});

test("appendSample keeps the newest values within the limit", () => {
  const series = [1, 2];
  appendSample(series, 3, 2);
  assert.deepEqual(series, [2, 3]);
  appendSample(series, undefined, 2);
  assert.deepEqual(series, [3, null]);
});

test("formatUsage shows used, total, and percent", () => {
  assert.equal(formatUsage(1024 ** 3, 4 * 1024 ** 3), "1.0 GB / 4.0 GB (25%)");
});

test("formatUsage handles zero and missing totals", () => {
  assert.equal(formatUsage(0, 0), "disabled");
  assert.equal(formatUsage(undefined, undefined), "n/a");
});
