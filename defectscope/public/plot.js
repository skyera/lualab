// Cutline intensity plot for Defectscope. Draws the reference and test luma
// profiles plus the absolute difference along one line, over a shaded span
// wherever the line crosses a detected defect. Adapted from the cutline
// analyzer's plot.js, reduced to these three series.

const PAD = { top: 16, right: 16, bottom: 30, left: 44 };
const AXIS_MAX = 255;

// Series drawn on the plot, in draw order (last on top). Colors are chosen to
// stay distinct for colorblind readers; the delta series is also dashed so it
// is identifiable without color. The reference curve is drawn last so it stays
// visible where the test curve coincides with it (most of a clean line).
export const SERIES = [
  { key: "test_luma", label: "test", color: "#f59e0b", width: 2 },
  { key: "delta", label: "|difference|", color: "#ef4444", width: 1.5,
    dashed: true },
  { key: "ref_luma", label: "reference", color: "#3b82f6", width: 2 },
];

function clearCanvas(ctx, width, height) {
  ctx.fillStyle = "#ffffff";
  ctx.fillRect(0, 0, width, height);
}

function drawGrid(ctx, width, height) {
  const plotHeight = height - PAD.top - PAD.bottom;
  ctx.strokeStyle = "#e3e6eb";
  ctx.fillStyle = "#5c6370";
  ctx.lineWidth = 1;
  ctx.font = "10px sans-serif";
  ctx.textAlign = "right";
  for (let i = 0; i <= 4; i++) {
    const y = PAD.top + (plotHeight * i) / 4;
    ctx.beginPath();
    ctx.moveTo(PAD.left, y);
    ctx.lineTo(width - PAD.right, y);
    ctx.stroke();
    const value = AXIS_MAX - (AXIS_MAX * i) / 4;
    ctx.fillText(value.toFixed(0), PAD.left - 6, y + 3);
  }
}

function drawXLabels(ctx, width, height, maxDistance) {
  const plotWidth = width - PAD.left - PAD.right;
  ctx.fillStyle = "#5c6370";
  ctx.textAlign = "center";
  ctx.font = "10px sans-serif";
  for (let i = 0; i <= 4; i++) {
    const x = PAD.left + (plotWidth * i) / 4;
    const distance = (maxDistance * i) / 4;
    ctx.fillText(`${distance.toFixed(0)} px`, x, height - 9);
  }
}

// Shades the x-ranges where the cutline passes through a detected defect, so
// the plot and the bounding boxes agree. `spans` is a list of { from, to } in
// distance units.
function drawDefectSpans(ctx, bounds, spans) {
  ctx.fillStyle = "rgba(239, 68, 68, 0.14)";
  for (const span of spans) {
    const x0 = PAD.left + (span.from / bounds.maxDistance) * bounds.plotWidth;
    const x1 = PAD.left + (span.to / bounds.maxDistance) * bounds.plotWidth;
    ctx.fillRect(x0, PAD.top, Math.max(1, x1 - x0), bounds.plotHeight);
  }
}

function drawCurve(ctx, profile, series, bounds) {
  const values = profile[series.key];
  ctx.strokeStyle = series.color;
  ctx.lineWidth = series.width;
  ctx.setLineDash(series.dashed ? [5, 3] : []);
  ctx.beginPath();
  for (let i = 0; i < values.length; i++) {
    const fracX = profile.distance[i] / bounds.maxDistance;
    const x = PAD.left + fracX * bounds.plotWidth;
    const fracY = values[i] / AXIS_MAX;
    const y = PAD.top + bounds.plotHeight - fracY * bounds.plotHeight;
    if (i === 0) {
      ctx.moveTo(x, y);
    } else {
      ctx.lineTo(x, y);
    }
  }
  ctx.stroke();
  ctx.setLineDash([]);
}

// Renders the profile into `canvas`. `options` carries { spans, showDelta }.
export function renderPlot(canvas, profile, options) {
  const rect = canvas.parentElement.getBoundingClientRect();
  canvas.width = Math.max(1, Math.floor(rect.width));
  canvas.height = Math.max(1, Math.floor(rect.height));
  const ctx = canvas.getContext("2d");
  clearCanvas(ctx, canvas.width, canvas.height);
  drawGrid(ctx, canvas.width, canvas.height);

  if (!profile || profile.distance.length < 2) {
    ctx.fillStyle = "#5c6370";
    ctx.textAlign = "center";
    ctx.font = "12px sans-serif";
    ctx.fillText("Drag a line on an image to plot its profile.",
      canvas.width / 2, canvas.height / 2);
    return;
  }

  const lastIndex = profile.distance.length - 1;
  const bounds = {
    plotWidth: canvas.width - PAD.left - PAD.right,
    plotHeight: canvas.height - PAD.top - PAD.bottom,
    maxDistance: profile.distance[lastIndex] || 1,
  };

  drawDefectSpans(ctx, bounds, options.spans || []);
  drawXLabels(ctx, canvas.width, canvas.height, bounds.maxDistance);
  for (const series of SERIES) {
    if (series.key === "delta" && !options.showDelta) {
      continue;
    }
    drawCurve(ctx, profile, series, bounds);
  }
}
