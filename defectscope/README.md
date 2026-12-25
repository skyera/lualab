# Defectscope (Luvit)

A small web app, powered by **Luvit (LuaJIT 2.1 + FFI)**, that demonstrates
semiconductor wafer die-to-die (D2D) defect inspection by image differencing.
It generates a clean "golden" die and a die under test with injected fab
defects, differences them, and detects and classifies the flaws. Drag a line
across the images to plot the intensity profile of both dies and see exactly
where they diverge.

## What it does

1. **Generates two synthetic dies** — a fixed golden die (SRAM cache arrays, a
   central logic core, metal bus interconnect, and I/O bond pads) and a die
   under test that is the golden die with three seeded fab defects injected: a
   missing pattern (a cleared SRAM array), a scratch (slip-line), and a
   particle.
2. **Applies a diff filter** — the per-pixel maximum channel difference,
   rendered as a black → red → yellow → white heatmap, with a mask of every
   pixel above the threshold.
3. **Detects defects** — connected-component labeling on the mask, with a
   minimum-area filter to reject noise, then classifies each blob by shape
   (scratch, missing pattern, or particle) and draws its bounding box.
4. **Plots a cutline** — drag a line on the golden die or the die under test to
   overlay both luma profiles plus the absolute difference, with the defect
   spans the line crosses shaded.

## Project structure

- `inspect.lua` — pure logic (FFI only): generation, diff, connected-component
  detection and classification, and the bilinear cutline sampler. No Luvit
  dependency, so it runs under plain `luajit` and is unit-tested directly.
- `server.lua` — Luvit HTTP server: request parsing, validation, responses.
- `public/index.html` — UI layout and CSS.
- `public/app.js` — board rendering, the shared draggable cutline, and the
  API client.
- `public/plot.js` — the intensity-profile chart.

## Quick start

Install **Luvit** from https://luvit.io/, then from the repository root:

```sh
luvit defectscope/server.lua
```

Open http://127.0.0.1:8118/. Use `--public` to let other computers connect
(there is no authentication), `--host ADDR` to bind one address, and
`--port N` to change the port.

Change the **seed** to generate different defect placements, drag the
**threshold** slider to tune noise rejection, and toggle **|Δ|** to show or
hide the difference curve on the plot.

## HTTP API

| Route | Returns |
|---|---|
| `GET /api/inspect?seed=&threshold=` | JSON: image size and the detected defect list |
| `GET /api/image?which=reference\|test\|diff&seed=&threshold=` | raw RGBA bytes, with `X-Image-Width` / `X-Image-Height` headers |
| `GET /api/profile?x1=&y1=&x2=&y2=&seed=&samples=` | JSON: the luma profile of both boards along the line |

Images are 256×256. Raw RGBA is sent as-is (no PNG encoding); the browser
paints it with `putImageData`.

## Tests

```sh
luajit defectscope/test_inspect.lua   # pure logic
python3 defectscope/test_server.py    # live HTTP (skipped without luvit)
```

Both are registered in the repository's `make check`.
