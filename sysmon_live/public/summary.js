// Pure merge of the static /api/facts summary with live SSE snapshot values
// into one fastfetch-ordered row list. Tested by sysmon_live/test_summary.mjs.
import { formatUptime, formatUsage } from "./format.js";

// fastfetch row order; "Disk" is a live row labelled with its mount point.
const SUMMARY_ORDER = [
  "OS", "Host", "Kernel", "Uptime", "Packages", "Shell", "CPU", "GPU",
  "Memory", "Swap", "Disk", "Local IP", "Board", "Locale",
];

const ROOT_MOUNTS = ["/", "C:\\", "C:/"];

function findRootDisk(disks) {
  if (!disks || disks.length === 0) {
    return null;
  }
  const root = disks.find((disk) => ROOT_MOUNTS.includes(disk.mount));
  return root || disks[0];
}

function liveRows(snapshot) {
  const rows = new Map();
  if (!snapshot) {
    return rows;
  }
  if (snapshot.uptime !== undefined) {
    rows.set("Uptime", ["Uptime", formatUptime(snapshot.uptime)]);
  }
  const mem = snapshot.mem;
  if (mem) {
    rows.set("Memory", ["Memory", formatUsage(mem.used, mem.total)]);
  }
  if (mem && mem.swap_total !== undefined) {
    rows.set("Swap", ["Swap", formatUsage(mem.swap_used, mem.swap_total)]);
  }
  const disk = findRootDisk(snapshot.disks);
  if (disk) {
    const label = "Disk (" + disk.mount + ")";
    rows.set("Disk", [label, formatUsage(disk.used, disk.total)]);
  }
  return rows;
}

/**
 * Merge static summary rows ({label, value}) with live values from
 * `snapshot` (may be null). Returns [{label, value, live}] in fastfetch
 * order; static labels not in that order are appended at the end.
 */
export function mergeSummaryRows(staticRows, snapshot) {
  const staticValues = new Map(staticRows.map((row) => [row.label, row]));
  const live = liveRows(snapshot);
  const rows = [];
  SUMMARY_ORDER.forEach((key) => {
    if (live.has(key)) {
      const [label, value] = live.get(key);
      rows.push({ label, value, live: true });
    } else if (staticValues.has(key)) {
      const { value } = staticValues.get(key);
      rows.push({ label: key, value, live: false });
    }
  });
  staticRows
    .filter((row) => !SUMMARY_ORDER.includes(row.label))
    .forEach((row) => rows.push({ ...row, live: false }));
  return rows;
}
