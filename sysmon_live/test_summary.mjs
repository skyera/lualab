// Tests for sysmon_live/public/summary.js.
// Run: node --test sysmon_live/test_summary.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { mergeSummaryRows } from "./public/summary.js";

const GIB = 1024 ** 3;

const STATIC_ROWS = [
  { label: "OS", value: "Ubuntu 24.04.5 LTS x86_64" },
  { label: "Kernel", value: "Linux 7.0.0-43-generic" },
  { label: "CPU", value: "Intel Core i5-6500T (4) @ 3.10 GHz" },
  { label: "Locale", value: "en_US.UTF-8" },
];

const SNAPSHOT = {
  uptime: 90061,
  mem: { used: GIB, total: 4 * GIB, swap_used: 0, swap_total: 0 },
  disks: [
    { mount: "/home", used: GIB, total: 2 * GIB },
    { mount: "/", used: GIB, total: 4 * GIB },
  ],
};

function labels(rows) {
  return rows.map((row) => row.label);
}

test("mergeSummaryRows interleaves live rows in fastfetch order", () => {
  const rows = mergeSummaryRows(STATIC_ROWS, SNAPSHOT);
  assert.deepEqual(labels(rows), [
    "OS", "Kernel", "Uptime", "CPU", "Memory", "Swap", "Disk (/)", "Locale",
  ]);
  const byLabel = Object.fromEntries(rows.map((row) => [row.label, row]));
  assert.equal(byLabel.Uptime.value, "1d 1h 1m");
  assert.equal(byLabel.Uptime.live, true);
  assert.equal(byLabel.Memory.value, "1.0 GB / 4.0 GB (25%)");
  assert.equal(byLabel.Swap.value, "disabled");
  assert.equal(byLabel["Disk (/)"].value, "1.0 GB / 4.0 GB (25%)");
  assert.equal(byLabel.OS.live, false);
});

test("mergeSummaryRows without a snapshot shows only static rows", () => {
  assert.deepEqual(labels(mergeSummaryRows(STATIC_ROWS, null)),
    ["OS", "Kernel", "CPU", "Locale"]);
});

test("mergeSummaryRows falls back to the first disk and keeps extras", () => {
  const rows = mergeSummaryRows(
    [{ label: "Custom", value: "x" }],
    { disks: [{ mount: "C:\\", used: 1, total: 2 }] },
  );
  assert.deepEqual(labels(rows), ["Disk (C:\\)", "Custom"]);
});
