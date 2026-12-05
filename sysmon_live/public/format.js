// Pure formatting helpers for the Sysmon Live dashboard (no DOM access),
// unit-tested by sysmon_live/test_format.mjs.

const BYTE_UNITS = ["B", "KB", "MB", "GB", "TB", "PB"];
const BYTES_PER_UNIT = 1024;
const SECONDS_PER_MINUTE = 60;
const SECONDS_PER_HOUR = 3600;
const SECONDS_PER_DAY = 86400;
const WARN_PERCENT = 70;
const CRIT_PERCENT = 90;
const PERCENT = 100;

function isMissing(value) {
  return value === undefined || value === null;
}

/** Format a byte count with a binary unit, e.g. 1536 -> "1.5 KB". */
export function formatBytes(bytes) {
  if (isMissing(bytes)) {
    return "n/a";
  }
  let value = bytes;
  let unitIndex = 0;
  while (value >= BYTES_PER_UNIT && unitIndex < BYTE_UNITS.length - 1) {
    value /= BYTES_PER_UNIT;
    unitIndex += 1;
  }
  if (unitIndex === 0) {
    return value + " B";
  }
  return value.toFixed(1) + " " + BYTE_UNITS[unitIndex];
}

/** Format a bytes-per-second rate, e.g. 2048 -> "2.0 KB/s". */
export function formatRate(bytesPerSecond) {
  if (isMissing(bytesPerSecond)) {
    return "n/a";
  }
  return formatBytes(bytesPerSecond) + "/s";
}

/** Format a percentage rounded to an integer; "--" while unknown. */
export function formatPercent(percent) {
  if (isMissing(percent)) {
    return "--";
  }
  return Math.round(percent) + "%";
}

/** Format seconds since boot as "3d 4h 5m", dropping leading zero units. */
export function formatUptime(seconds) {
  if (isMissing(seconds)) {
    return "n/a";
  }
  const days = Math.floor(seconds / SECONDS_PER_DAY);
  const hours = Math.floor((seconds % SECONDS_PER_DAY) / SECONDS_PER_HOUR);
  const minutes = Math.floor((seconds % SECONDS_PER_HOUR) / SECONDS_PER_MINUTE);
  if (days > 0) {
    return days + "d " + hours + "h " + minutes + "m";
  }
  if (hours > 0) {
    return hours + "h " + minutes + "m";
  }
  return minutes + "m";
}

/** Map a usage percent to a CSS severity class: ok, warn, or crit. */
export function usageLevel(percent) {
  if (percent >= CRIT_PERCENT) {
    return "crit";
  }
  if (percent >= WARN_PERCENT) {
    return "warn";
  }
  return "ok";
}

/**
 * Append `value` (null when missing) to `series` in place, dropping the
 * oldest entries beyond `limit`.
 */
export function appendSample(series, value, limit) {
  series.push(isMissing(value) ? null : value);
  while (series.length > limit) {
    series.shift();
  }
}

/**
 * Format usage as "1.0 GB / 4.0 GB (25%)"; "disabled" when the total is 0
 * (e.g. no swap) and "n/a" when unknown.
 */
export function formatUsage(used, total) {
  if (isMissing(used) || isMissing(total)) {
    return "n/a";
  }
  if (total === 0) {
    return "disabled";
  }
  const percent = formatPercent((used / total) * PERCENT);
  return formatBytes(used) + " / " + formatBytes(total) + " (" + percent + ")";
}
