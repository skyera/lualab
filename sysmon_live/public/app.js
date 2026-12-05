// Sysmon Live dashboard: subscribes to /events (SSE), keeps short metric
// series, and draws them as canvas sparklines.
import {
  appendSample,
  formatBytes,
  formatPercent,
  formatRate,
  formatUptime,
  formatUsage,
  usageLevel,
} from "./format.js";
import { renderDetails, renderSummary } from "./facts_view.js";
import { THEME_STORAGE_KEY, nextTheme, resolveTheme } from "./theme.js";

const HISTORY_LIMIT = 60;
const PERCENT = 100;
const LINE_WIDTH = 2;
const MILLISECONDS_PER_SECOND = 1000;

const series = { cpu: [], mem: [], rx: [], tx: [] };
const view = { snapshot: null, factRows: [], factsRequest: null };

function byId(id) {
  return document.getElementById(id);
}

function setText(id, text) {
  byId(id).textContent = text;
}

function cssColor(name) {
  return getComputedStyle(document.documentElement)
    .getPropertyValue(name).trim();
}

// ---------------------------------------------------------------------------
// Charts
// ---------------------------------------------------------------------------

function prepareCanvas(canvas) {
  const ratio = window.devicePixelRatio || 1;
  const width = canvas.clientWidth;
  const height = canvas.clientHeight;
  canvas.width = Math.round(width * ratio);
  canvas.height = Math.round(height * ratio);
  const context = canvas.getContext("2d");
  context.setTransform(ratio, 0, 0, ratio, 0, 0);
  context.clearRect(0, 0, width, height);
  return { context, width, height };
}

function drawLine(chart, values, maxValue, color) {
  const { context, width, height } = chart;
  const step = width / (HISTORY_LIMIT - 1);
  const offset = HISTORY_LIMIT - values.length;
  context.strokeStyle = color;
  context.lineWidth = LINE_WIDTH;
  context.beginPath();
  let penDown = false;
  values.forEach((value, index) => {
    if (value === null) {
      penDown = false;
      return;
    }
    const x = (offset + index) * step;
    const y = height - (value / maxValue) * (height - LINE_WIDTH) - 1;
    if (penDown) {
      context.lineTo(x, y);
    } else {
      context.moveTo(x, y);
    }
    penDown = true;
  });
  context.stroke();
}

function peakOf(...lists) {
  const values = lists.flat().filter((value) => value !== null);
  return Math.max(1, ...values);
}

function drawCharts() {
  const cpuChart = prepareCanvas(byId("cpu-chart"));
  drawLine(cpuChart, series.cpu, PERCENT, cssColor("--cpu"));
  const memChart = prepareCanvas(byId("mem-chart"));
  drawLine(memChart, series.mem, PERCENT, cssColor("--mem"));
  const netChart = prepareCanvas(byId("net-chart"));
  const netPeak = peakOf(series.rx, series.tx);
  drawLine(netChart, series.rx, netPeak, cssColor("--rx"));
  drawLine(netChart, series.tx, netPeak, cssColor("--tx"));
}

// ---------------------------------------------------------------------------
// Snapshot rendering
// ---------------------------------------------------------------------------

function memoryPercent(mem) {
  return mem && mem.total > 0 ? (mem.used / mem.total) * PERCENT : null;
}

function recordSnapshot(snapshot) {
  const net = snapshot.net || {};
  appendSample(series.cpu, snapshot.cpu, HISTORY_LIMIT);
  appendSample(series.mem, memoryPercent(snapshot.mem), HISTORY_LIMIT);
  appendSample(series.rx, net.rx_rate, HISTORY_LIMIT);
  appendSample(series.tx, net.tx_rate, HISTORY_LIMIT);
}

function formatLoad(load) {
  if (!load) {
    return "load n/a";
  }
  return "load " + load.map((value) => value.toFixed(2)).join(" ");
}

function renderHeaderAndCards(snapshot) {
  const mem = snapshot.mem || {};
  const net = snapshot.net || {};
  setText("host", "host: " + snapshot.host);
  setText("uptime", "uptime: " + formatUptime(snapshot.uptime));
  setText("cpu-value", formatPercent(snapshot.cpu));
  setText("cpu-detail",
    formatLoad(snapshot.load) + " · " + snapshot.cores + " cores");
  setText("mem-value", formatPercent(memoryPercent(snapshot.mem)));
  setText("mem-detail",
    formatBytes(mem.used) + " of " + formatBytes(mem.total));
  setText("swap-detail", "swap " + formatUsage(mem.swap_used, mem.swap_total));
  setText("rx-value", "↓ " + formatRate(net.rx_rate));
  setText("tx-value", "↑ " + formatRate(net.tx_rate));
}

function buildDiskRow(disk) {
  const percent = disk.total > 0 ? (disk.used / disk.total) * PERCENT : 0;
  const row = document.createElement("div");
  row.className = "disk";
  const label = document.createElement("div");
  label.className = "disk-label";
  const mount = document.createElement("span");
  mount.textContent = disk.mount;
  const usage = document.createElement("span");
  usage.className = "sub";
  usage.textContent = formatPercent(percent) + " · "
    + formatBytes(disk.used) + " / " + formatBytes(disk.total);
  label.append(mount, usage);
  const bar = document.createElement("div");
  bar.className = "bar";
  const fill = document.createElement("div");
  fill.className = usageLevel(percent);
  fill.style.width = percent.toFixed(1) + "%";
  bar.append(fill);
  row.append(label, bar);
  return row;
}

function renderDisks(disks) {
  const container = byId("disks");
  if (!disks || disks.length === 0) {
    container.innerHTML = '<div class="sub">no local disks found</div>';
    return;
  }
  container.replaceChildren(...disks.map(buildDiskRow));
}

function renderSnapshot(snapshot) {
  view.snapshot = snapshot;
  renderHeaderAndCards(snapshot);
  renderDisks(snapshot.disks);
  renderSummary(view.factRows, snapshot);
}

// ---------------------------------------------------------------------------
// Connection status
// ---------------------------------------------------------------------------

function setStatus(state, text) {
  byId("dot").className = "dot " + state;
  setText("status", text);
}

function showBanner(message) {
  const banner = byId("banner");
  banner.textContent = message;
  banner.classList.toggle("show", message !== "");
}

// ---------------------------------------------------------------------------
// Theme
// ---------------------------------------------------------------------------

function readSavedTheme() {
  try {
    return localStorage.getItem(THEME_STORAGE_KEY);
  } catch (err) {
    console.warn("Cannot read saved theme:", err);
    return null;
  }
}

function saveTheme(theme) {
  try {
    localStorage.setItem(THEME_STORAGE_KEY, theme);
  } catch (err) {
    console.warn("Cannot save theme:", err);
  }
}

function applyTheme(theme) {
  document.documentElement.dataset.theme = theme;
  const label = theme === "dark" ? "\u2600 Light" : "\u{1F319} Dark";
  setText("theme-toggle", label);
  drawCharts();
}

function toggleTheme() {
  const theme = nextTheme(document.documentElement.dataset.theme);
  saveTheme(theme);
  applyTheme(theme);
}

// ---------------------------------------------------------------------------
// System facts
// ---------------------------------------------------------------------------

async function fetchFacts(refresh, signal) {
  const url = refresh ? "/api/facts?refresh=1" : "/api/facts";
  const res = await fetch(url, { signal });
  if (!res.ok) {
    const detail = await res.text();
    throw new Error("HTTP " + res.status + " " + detail);
  }
  return res.json();
}

function applyFacts(facts) {
  view.factRows = facts.summary || [];
  renderSummary(view.factRows, view.snapshot);
  renderDetails(facts.tabs || [], facts.details_error);
  const collected = new Date(facts.collected_at * MILLISECONDS_PER_SECOND);
  setText("facts-time", "collected " + collected.toLocaleTimeString());
  setText("facts-error", "");
}

async function loadFacts(refresh) {
  if (view.factsRequest) {
    view.factsRequest.abort();
  }
  const request = new AbortController();
  view.factsRequest = request;
  try {
    applyFacts(await fetchFacts(refresh, request.signal));
  } catch (err) {
    if (err.name !== "AbortError") {
      setText("facts-error", "System facts unavailable: " + err.message);
    }
  }
}

// ---------------------------------------------------------------------------
// Event stream
// ---------------------------------------------------------------------------

function applySnapshot(snapshot) {
  recordSnapshot(snapshot);
  renderSnapshot(snapshot);
  drawCharts();
  showBanner("");
  setStatus("live", "live");
}

function onHistory(event) {
  const history = JSON.parse(event.data);
  Object.values(series).forEach((values) => values.splice(0));
  history.forEach(recordSnapshot);
  if (history.length > 0) {
    renderSnapshot(history[history.length - 1]);
  }
  drawCharts();
  setStatus("live", "live");
}

function onSampleError(event) {
  const { message } = JSON.parse(event.data);
  showBanner("Sampling failed on the server: " + message);
}

function connectEvents() {
  const stream = new EventSource("/events");
  stream.addEventListener("history", onHistory);
  stream.addEventListener("sample-error", onSampleError);
  stream.onmessage = (event) => applySnapshot(JSON.parse(event.data));
  stream.onerror = () => {
    setStatus("down", "disconnected - retrying...");
  };
}

applyTheme(resolveTheme(readSavedTheme()));
window.addEventListener("resize", drawCharts);
byId("theme-toggle").addEventListener("click", toggleTheme);
byId("facts-refresh").addEventListener("click", () => loadFacts(true));
loadFacts(false);
connectEvents();
