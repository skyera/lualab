// Defectscope front-end. Fetches the reference, test, and diff boards as raw
// RGBA, paints them, overlays a shared cutline and the detected defect boxes,
// and plots the intensity profile of both boards along the line.

import { renderPlot } from "/plot.js";

const DIM = 256;
// Defect boxes are yellow so they stay distinct from the red cutline arrow.
const BOX_COLOR = "#facc15";
const LINE_COLOR = "#ef4444";
const ARROW_HEAD = 9;

const dom = {
  reference: document.getElementById("referenceCanvas"),
  test: document.getElementById("testCanvas"),
  diff: document.getElementById("diffCanvas"),
  plot: document.getElementById("plot"),
  seed: document.getElementById("seed"),
  threshold: document.getElementById("threshold"),
  thresholdValue: document.getElementById("thresholdValue"),
  showDelta: document.getElementById("showDelta"),
  regenerate: document.getElementById("regenerate"),
  defectRows: document.getElementById("defectRows"),
  readout: document.getElementById("readout"),
  status: document.getElementById("status"),
};

const state = {
  images: { reference: null, test: null, diff: null },
  defects: [],
  profile: null,
  segment: null,
  dragging: false,
};

// --- Data loading ----------------------------------------------------------

function params() {
  const seed = Number(dom.seed.value) || 0;
  const threshold = Number(dom.threshold.value);
  return { seed, threshold };
}

async function fetchImage(which) {
  const { seed, threshold } = params();
  const query = `which=${which}&seed=${seed}&threshold=${threshold}`;
  const res = await fetch(`/api/image?${query}`);
  if (!res.ok) {
    throw new Error(`image ${which}: HTTP ${res.status}`);
  }
  const buffer = await res.arrayBuffer();
  const pixels = new Uint8ClampedArray(buffer);
  return new ImageData(pixels, DIM, DIM);
}

async function fetchDefects() {
  const { seed, threshold } = params();
  const res = await fetch(`/api/inspect?seed=${seed}&threshold=${threshold}`);
  if (!res.ok) {
    throw new Error(`inspect: HTTP ${res.status}`);
  }
  return res.json();
}

async function refresh() {
  dom.status.textContent = "Generating…";
  try {
    const [reference, test, diff, report] = await Promise.all([
      fetchImage("reference"),
      fetchImage("test"),
      fetchImage("diff"),
      fetchDefects(),
    ]);
    state.images = { reference, test, diff };
    state.defects = report.defects;
    renderDefectTable(report);
    redrawBoards();
    await updateProfile();
    dom.status.textContent = "";
  } catch (err) {
    dom.status.textContent = `Error: ${err.message}`;
  }
}

// --- Board rendering --------------------------------------------------------

function drawBoxes(ctx) {
  ctx.strokeStyle = BOX_COLOR;
  ctx.lineWidth = 1;
  ctx.font = "9px sans-serif";
  ctx.fillStyle = BOX_COLOR;
  for (const d of state.defects) {
    ctx.strokeRect(d.x + 0.5, d.y + 0.5, d.w, d.h);
    ctx.fillText(String(d.id), d.x, Math.max(8, d.y - 2));
  }
}

// Draws the cutline as a red arrow from A (dot) to B (arrowhead).
function drawArrow(ctx) {
  const seg = state.segment;
  if (!seg) {
    return;
  }
  ctx.strokeStyle = LINE_COLOR;
  ctx.fillStyle = LINE_COLOR;
  ctx.lineWidth = 1.5;

  ctx.beginPath();
  ctx.moveTo(seg.x1, seg.y1);
  ctx.lineTo(seg.x2, seg.y2);
  ctx.stroke();

  // Start marker at A.
  ctx.beginPath();
  ctx.arc(seg.x1, seg.y1, 2.5, 0, Math.PI * 2);
  ctx.fill();

  // Arrowhead at B, two wings swept back from the line's direction.
  const angle = Math.atan2(seg.y2 - seg.y1, seg.x2 - seg.x1);
  const wing = Math.PI / 7;
  ctx.beginPath();
  ctx.moveTo(seg.x2, seg.y2);
  ctx.lineTo(seg.x2 - ARROW_HEAD * Math.cos(angle - wing),
    seg.y2 - ARROW_HEAD * Math.sin(angle - wing));
  ctx.lineTo(seg.x2 - ARROW_HEAD * Math.cos(angle + wing),
    seg.y2 - ARROW_HEAD * Math.sin(angle + wing));
  ctx.closePath();
  ctx.fill();
}

function drawBoard(canvas, image, opts) {
  const ctx = canvas.getContext("2d");
  ctx.clearRect(0, 0, DIM, DIM);
  if (image) {
    ctx.putImageData(image, 0, 0);
  }
  if (opts.boxes) {
    drawBoxes(ctx);
  }
  if (opts.arrow) {
    drawArrow(ctx);
  }
}

function redrawBoards() {
  drawBoard(dom.reference, state.images.reference, { arrow: true });
  drawBoard(dom.test, state.images.test, { arrow: true, boxes: true });
  drawBoard(dom.diff, state.images.diff, { boxes: true });
}

function renderDefectTable(report) {
  dom.defectRows.innerHTML = "";
  for (const d of report.defects) {
    const row = document.createElement("tr");
    row.innerHTML =
      `<td>${d.id}</td><td>${d.kind}</td>` +
      `<td>${d.x}, ${d.y}</td><td>${d.w}×${d.h}</td>` +
      `<td>${d.area}</td>`;
    dom.defectRows.appendChild(row);
  }
  dom.status.textContent = `${report.count} defect(s) found.`;
}

// --- Cutline profile --------------------------------------------------------

// Returns the distance ranges along the current segment where the line passes
// through a detected defect box, so the plot can shade them.
function computeDefectSpans(profile) {
  const seg = state.segment;
  const spans = [];
  let open = null;
  for (let i = 0; i < profile.distance.length; i++) {
    const ratio = profile.distance[i] / (profile.length || 1);
    const x = seg.x1 + (seg.x2 - seg.x1) * ratio;
    const y = seg.y1 + (seg.y2 - seg.y1) * ratio;
    const inside = state.defects.some((d) =>
      x >= d.x && x <= d.x + d.w && y >= d.y && y <= d.y + d.h);
    if (inside && open === null) {
      open = profile.distance[i];
    } else if (!inside && open !== null) {
      spans.push({ from: open, to: profile.distance[i] });
      open = null;
    }
  }
  if (open !== null) {
    const last = profile.distance[profile.distance.length - 1];
    spans.push({ from: open, to: last });
  }
  return spans;
}

async function updateProfile() {
  if (!state.segment) {
    renderPlot(dom.plot, null, { spans: [], showDelta: true });
    return;
  }
  const { seed } = params();
  const s = state.segment;
  const query =
    `x1=${s.x1}&y1=${s.y1}&x2=${s.x2}&y2=${s.y2}&seed=${seed}`;
  const res = await fetch(`/api/profile?${query}`);
  if (!res.ok) {
    dom.readout.textContent = `Profile error: HTTP ${res.status}`;
    return;
  }
  state.profile = await res.json();
  const spans = computeDefectSpans(state.profile);
  renderPlot(dom.plot, state.profile, {
    spans,
    showDelta: dom.showDelta.checked,
  });
  const stats = state.profile.stats;
  dom.readout.textContent =
    `Max difference ${stats.max_delta} at ${stats.at} px ` +
    `over ${state.profile.length} px (${state.profile.samples} samples).`;
}

// --- Pointer interaction ----------------------------------------------------

function toImageCoords(canvas, event) {
  const rect = canvas.getBoundingClientRect();
  const scaleX = DIM / rect.width;
  const scaleY = DIM / rect.height;
  const x = Math.round((event.clientX - rect.left) * scaleX);
  const y = Math.round((event.clientY - rect.top) * scaleY);
  return {
    x: Math.min(DIM - 1, Math.max(0, x)),
    y: Math.min(DIM - 1, Math.max(0, y)),
  };
}

function attachDragging(canvas) {
  canvas.addEventListener("pointerdown", (event) => {
    const p = toImageCoords(canvas, event);
    state.segment = { x1: p.x, y1: p.y, x2: p.x, y2: p.y };
    state.dragging = true;
    canvas.setPointerCapture(event.pointerId);
    redrawBoards();
  });
  canvas.addEventListener("pointermove", (event) => {
    if (!state.dragging) {
      return;
    }
    const p = toImageCoords(canvas, event);
    state.segment.x2 = p.x;
    state.segment.y2 = p.y;
    redrawBoards();
  });
  canvas.addEventListener("pointerup", (event) => {
    if (!state.dragging) {
      return;
    }
    state.dragging = false;
    canvas.releasePointerCapture(event.pointerId);
    updateProfile();
  });
}

// --- Wiring -----------------------------------------------------------------

// Regenerate draws a fresh random seed so a new board is produced; reusing the
// current seed would reproduce the same board and look like nothing happened.
function regenerate() {
  dom.seed.value = String(Math.floor(Math.random() * 100000));
  refresh();
}

function wireControls() {
  dom.regenerate.addEventListener("click", regenerate);
  dom.seed.addEventListener("change", refresh);
  dom.threshold.addEventListener("input", () => {
    dom.thresholdValue.textContent = dom.threshold.value;
  });
  dom.threshold.addEventListener("change", refresh);
  dom.showDelta.addEventListener("change", () => {
    if (state.profile) {
      updateProfile();
    }
  });
  window.addEventListener("resize", () => {
    if (state.profile || state.segment) {
      updateProfile();
    }
  });
}

attachDragging(dom.reference);
attachDragging(dom.test);
wireControls();
refresh();
