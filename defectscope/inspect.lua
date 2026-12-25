-- =============================================================================
-- Defectscope - synthetic image generation, differencing, and detection
--
-- Pure logic with no Luvit dependencies (FFI only), so it runs under both
-- luvit and plain luajit and can be unit-tested directly. The server layer
-- (server.lua) only parses requests and calls into this module.
--
-- Pipeline:
--   1. generate_reference()      -> a clean "golden" board (RGBA buffer)
--   2. make_test(seed)           -> the board with seeded defects injected
--   3. diff(ref, test, thresh)   -> a heatmap buffer and a defect mask
--   4. detect(mask)              -> bounding boxes classified by shape
--   5. profile(ref, test, seg)   -> intensity along a cutline on both images
-- =============================================================================

local ffi = require("ffi")

local M = {}

-- -----------------------------------------------------------------------------
-- Constants
-- -----------------------------------------------------------------------------

local WIDTH = 256
local HEIGHT = 256
local CHANNELS = 4
local CHANNEL_MAX = 255

M.WIDTH = WIDTH
M.HEIGHT = HEIGHT

-- Luma weights (Rec. 601), matching the cutline analyzer.
local LUMA_R = 0.299
local LUMA_G = 0.587
local LUMA_B = 0.114

-- Detection tuning.
local MIN_DEFECT_AREA = 12 -- smaller blobs are rejected as noise
local SCRATCH_ASPECT = 3.0 -- length/thickness at or above this is a scratch
local MISSING_MIN_AREA = 300 -- a cleared component leaves a large blob

-- Cutline sampling bounds, matching the cutline analyzer.
local MIN_SAMPLES = 2
local MAX_SAMPLES = 4096

-- -----------------------------------------------------------------------------
-- Small helpers
-- -----------------------------------------------------------------------------

local function clamp(value, low, high)
    if value < low then
        return low
    end
    if value > high then
        return high
    end
    return value
end

local function round_two(value)
    return math.floor(value * 100 + 0.5) / 100
end

-- A tiny deterministic generator (a linear congruential sequence) so the
-- same seed always injects the same defects. Lua's math.random is global
-- state we must not depend on here.
local function make_rng(seed)
    local state = seed % 2147483647
    if state <= 0 then
        state = state + 2147483646
    end
    return function()
        state = (state * 16807) % 2147483647
        return state / 2147483647
    end
end

-- Returns the byte offset of pixel (x, y) in an RGBA buffer.
local function pixel_offset(x, y)
    return (y * WIDTH + x) * CHANNELS
end

local function new_image()
    return ffi.new("uint8_t[?]", WIDTH * HEIGHT * CHANNELS)
end

-- Writes one opaque RGB pixel, ignoring out-of-bounds coordinates so callers
-- can draw shapes without clipping each point themselves.
local function set_pixel(image, x, y, r, g, b)
    if x < 0 or x >= WIDTH or y < 0 or y >= HEIGHT then
        return
    end
    local offset = pixel_offset(x, y)
    image[offset] = clamp(r, 0, CHANNEL_MAX)
    image[offset + 1] = clamp(g, 0, CHANNEL_MAX)
    image[offset + 2] = clamp(b, 0, CHANNEL_MAX)
    image[offset + 3] = CHANNEL_MAX
end

local function fill_rect(image, x0, y0, w, h, r, g, b)
    for y = y0, y0 + h - 1 do
        for x = x0, x0 + w - 1 do
            set_pixel(image, x, y, r, g, b)
        end
    end
end

-- -----------------------------------------------------------------------------
-- Reference ("golden") board
-- -----------------------------------------------------------------------------

-- The reference is fixed (seed-independent) so it is a stable baseline; only
-- the injected defects vary. Its layout is recorded in COMPONENTS so a
-- "missing component" defect can clear a real feature back to the background.

local BG_R, BG_G, BG_B = 20, 46, 32 -- dark solder-mask green
local TRACE_R, TRACE_G, TRACE_B = 196, 160, 64 -- gold traces
local CHIP_R, CHIP_G, CHIP_B = 120, 124, 132 -- gray chip body

local COMPONENTS = {
    { x = 40, y = 48, w = 60, h = 40 },
    { x = 150, y = 60, w = 56, h = 34 },
    { x = 64, y = 150, w = 48, h = 48 },
    { x = 160, y = 150, w = 64, h = 36 },
}

-- Fills the board background with a faint vertical gradient so a cutline has
-- a non-flat baseline to read against.
local function paint_background(image)
    for y = 0, HEIGHT - 1 do
        local shade = math.floor(y * 12 / HEIGHT)
        for x = 0, WIDTH - 1 do
            set_pixel(image, x, y, BG_R + shade, BG_G + shade, BG_B + shade)
        end
    end
end

-- Draws the copper traces that connect the components.
local function paint_traces(image)
    for x = 20, WIDTH - 20 do
        set_pixel(image, x, 110, TRACE_R, TRACE_G, TRACE_B)
        set_pixel(image, x, 112, TRACE_R, TRACE_G, TRACE_B)
    end
    for y = 20, HEIGHT - 20 do
        set_pixel(image, 128, y, TRACE_R, TRACE_G, TRACE_B)
        set_pixel(image, 130, y, TRACE_R, TRACE_G, TRACE_B)
    end
end

local function paint_components(image)
    for _, c in ipairs(COMPONENTS) do
        fill_rect(image, c.x, c.y, c.w, c.h, CHIP_R, CHIP_G, CHIP_B)
        -- A brighter lead strip along the top edge of each chip.
        fill_rect(image, c.x, c.y, c.w, 4, 210, 214, 220)
    end
end

-- Builds the clean reference board. Returns an RGBA FFI buffer.
function M.generate_reference()
    local image = new_image()
    paint_background(image)
    paint_traces(image)
    paint_components(image)
    return image
end

-- -----------------------------------------------------------------------------
-- Test board (reference + injected defects)
-- -----------------------------------------------------------------------------

local function clone_image(source)
    local copy = new_image()
    ffi.copy(copy, source, WIDTH * HEIGHT * CHANNELS)
    return copy
end

-- Restores a rectangle to the plain background, simulating a missing part.
local function clear_to_background(image, rect)
    for y = rect.y, rect.y + rect.h - 1 do
        local shade = math.floor(y * 12 / HEIGHT)
        for x = rect.x, rect.x + rect.w - 1 do
            set_pixel(image, x, y, BG_R + shade, BG_G + shade, BG_B + shade)
        end
    end
end

-- Draws a filled bright disc, simulating a dust particle or contaminant.
local function inject_particle(image, cx, cy, radius)
    for y = cy - radius, cy + radius do
        for x = cx - radius, cx + radius do
            local dx = x - cx
            local dy = y - cy
            if dx * dx + dy * dy <= radius * radius then
                set_pixel(image, x, y, 236, 230, 210)
            end
        end
    end
end

-- Draws a thin bright line, simulating a surface scratch.
local function inject_scratch(image, x0, y0, x1, y1)
    local steps = math.max(math.abs(x1 - x0), math.abs(y1 - y0))
    for i = 0, steps do
        local ratio = i / steps
        local x = math.floor(x0 + (x1 - x0) * ratio + 0.5)
        local y = math.floor(y0 + (y1 - y0) * ratio + 0.5)
        set_pixel(image, x, y, 240, 240, 240)
        set_pixel(image, x + 1, y, 240, 240, 240)
    end
end

-- Builds the test board: a copy of the reference with three seeded defects
-- (a missing component, a scratch, and a particle). The same seed always
-- produces the same board. Returns the RGBA buffer.
function M.make_test(seed)
    local image = clone_image(M.generate_reference())
    local random = make_rng(seed or 1)

    local victim = COMPONENTS[1 + math.floor(random() * #COMPONENTS)]
    clear_to_background(image, victim)

    -- The scratch goes in the clear band between the two component rows
    -- (y 48-88 and y 150-198) so it never merges with the missing-component
    -- blob or another defect.
    local sx = 24 + math.floor(random() * 72)
    local sy = 118 + math.floor(random() * 16)
    inject_scratch(image, sx, sy, sx + 34, sy + 10)

    -- The particle sits in the lower-right background, clear of the scratch.
    local px = 150 + math.floor(random() * 70)
    local py = 206 + math.floor(random() * 36)
    inject_particle(image, px, py, 4)

    return image
end

-- -----------------------------------------------------------------------------
-- Differencing
-- -----------------------------------------------------------------------------

-- Maps a difference magnitude (0..255) to a heatmap color:
-- black -> red -> yellow -> white. Returns r, g, b.
local function heat_color(magnitude)
    if magnitude < 85 then
        return math.floor(magnitude * 3), 0, 0
    end
    if magnitude < 170 then
        return 255, math.floor((magnitude - 85) * 3), 0
    end
    local tail = math.floor((magnitude - 170) * 3)
    return 255, 255, tail
end

-- Computes the per-pixel difference between two boards. Returns a heatmap
-- RGBA buffer and a flat uint8 mask (1 where the max channel difference
-- exceeds `threshold`, else 0).
function M.diff(reference, test, threshold)
    local heatmap = new_image()
    local mask = ffi.new("uint8_t[?]", WIDTH * HEIGHT)
    for p = 0, WIDTH * HEIGHT - 1 do
        local offset = p * CHANNELS
        local dr = math.abs(reference[offset] - test[offset])
        local dg = math.abs(reference[offset + 1] - test[offset + 1])
        local db = math.abs(reference[offset + 2] - test[offset + 2])
        local magnitude = math.max(dr, dg, db)

        local r, g, b = heat_color(magnitude)
        heatmap[offset] = r
        heatmap[offset + 1] = g
        heatmap[offset + 2] = b
        heatmap[offset + 3] = CHANNEL_MAX

        if magnitude > threshold then
            mask[p] = 1
        end
    end
    return heatmap, mask
end

-- -----------------------------------------------------------------------------
-- Connected-component labeling and classification
-- -----------------------------------------------------------------------------

-- Flood-fills the blob containing (start_x, start_y) in `mask`, marking each
-- visited pixel in `seen`. Returns the blob's bounding box and pixel area.
local function grow_blob(mask, seen, start_x, start_y)
    local stack = { { start_x, start_y } }
    local min_x, min_y = start_x, start_y
    local max_x, max_y = start_x, start_y
    local area = 0

    while #stack > 0 do
        local point = table.remove(stack)
        local x, y = point[1], point[2]
        local index = y * WIDTH + x
        if x >= 0 and x < WIDTH and y >= 0 and y < HEIGHT
            and mask[index] == 1 and seen[index] ~= true then
            seen[index] = true
            area = area + 1
            min_x = math.min(min_x, x)
            min_y = math.min(min_y, y)
            max_x = math.max(max_x, x)
            max_y = math.max(max_y, y)
            stack[#stack + 1] = { x + 1, y }
            stack[#stack + 1] = { x - 1, y }
            stack[#stack + 1] = { x, y + 1 }
            stack[#stack + 1] = { x, y - 1 }
        end
    end

    return {
        x = min_x,
        y = min_y,
        w = max_x - min_x + 1,
        h = max_y - min_y + 1,
        area = area,
    }
end

-- Classifies a blob by its shape. A long, thin blob is a scratch; a large,
-- solid, roughly square blob is a missing component; anything else is a
-- particle.
local function classify_blob(blob)
    local long_side = math.max(blob.w, blob.h)
    local short_side = math.max(1, math.min(blob.w, blob.h))
    local aspect = long_side / short_side
    local fill = blob.area / (blob.w * blob.h)

    if aspect >= SCRATCH_ASPECT then
        return "Scratch"
    end
    if blob.area >= MISSING_MIN_AREA and fill > 0.6 then
        return "Missing component"
    end
    return "Particle"
end

-- Finds defects in a mask via connected-component labeling. Blobs smaller
-- than MIN_DEFECT_AREA are rejected as noise. Returns a list of
-- { id, x, y, w, h, area, kind }, ordered by descending area.
function M.detect(mask)
    local seen = {}
    local defects = {}

    for y = 0, HEIGHT - 1 do
        for x = 0, WIDTH - 1 do
            local index = y * WIDTH + x
            if mask[index] == 1 and seen[index] ~= true then
                local blob = grow_blob(mask, seen, x, y)
                if blob.area >= MIN_DEFECT_AREA then
                    blob.kind = classify_blob(blob)
                    defects[#defects + 1] = blob
                end
            end
        end
    end

    table.sort(defects, function(a, b)
        return a.area > b.area
    end)
    for i, defect in ipairs(defects) do
        defect.id = i
    end
    return defects
end

-- -----------------------------------------------------------------------------
-- Cutline profile (bilinear sampling along a segment)
-- -----------------------------------------------------------------------------

-- Samples RGBA from `buffer` at a fractional (x, y) by bilinear interpolation.
-- Returns the luma (0..255). Matches the cutline analyzer's sampler.
local function sample_luma(buffer, x, y)
    local cx = clamp(x, 0, WIDTH - 1)
    local cy = clamp(y, 0, HEIGHT - 1)
    local x0 = math.floor(cx)
    local y0 = math.floor(cy)
    local x1 = math.min(x0 + 1, WIDTH - 1)
    local y1 = math.min(y0 + 1, HEIGHT - 1)
    local fx = cx - x0
    local fy = cy - y0

    local function luma_at(px, py)
        local offset = pixel_offset(px, py)
        return LUMA_R * buffer[offset]
            + LUMA_G * buffer[offset + 1]
            + LUMA_B * buffer[offset + 2]
    end

    local top = luma_at(x0, y0) * (1 - fx) + luma_at(x1, y0) * fx
    local bottom = luma_at(x0, y1) * (1 - fx) + luma_at(x1, y1) * fx
    return top * (1 - fy) + bottom * fy
end

-- Clamps the requested sample count to a sane range, defaulting to one
-- sample per pixel of length.
local function resolve_sample_count(length, requested)
    local default_count = math.max(MIN_SAMPLES, math.floor(length) + 1)
    local count = requested or default_count
    return clamp(math.floor(count), MIN_SAMPLES, MAX_SAMPLES)
end

-- Builds the luma profile of both boards along segment `seg`
-- (x1, y1, x2, y2, optional samples). Returns a table with distance[],
-- ref_luma[], test_luma[], delta[], length, samples, and stats
-- { max_delta, at } describing the largest divergence.
function M.profile(reference, test, seg)
    local dx = seg.x2 - seg.x1
    local dy = seg.y2 - seg.y1
    local length = math.sqrt(dx * dx + dy * dy)
    local count = resolve_sample_count(length, seg.samples)

    local result = {
        distance = {},
        ref_luma = {},
        test_luma = {},
        delta = {},
        length = round_two(length),
        samples = count,
    }

    local max_delta = 0
    local max_at = 0
    for i = 0, count - 1 do
        local ratio = i / (count - 1)
        local x = seg.x1 + dx * ratio
        local y = seg.y1 + dy * ratio
        local ref_value = sample_luma(reference, x, y)
        local test_value = sample_luma(test, x, y)
        local delta = math.abs(ref_value - test_value)

        local index = i + 1
        result.distance[index] = round_two(length * ratio)
        result.ref_luma[index] = round_two(ref_value)
        result.test_luma[index] = round_two(test_value)
        result.delta[index] = round_two(delta)

        if delta > max_delta then
            max_delta = delta
            max_at = length * ratio
        end
    end

    result.stats = { max_delta = round_two(max_delta), at = round_two(max_at) }
    return result
end

-- Returns the raw RGBA bytes of an image buffer as a Lua string, ready to
-- send over HTTP.
function M.image_bytes(buffer)
    return ffi.string(buffer, WIDTH * HEIGHT * CHANNELS)
end

return M
