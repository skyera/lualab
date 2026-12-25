-- Unit tests for the Defectscope inspection module. Run with:
--   luajit defectscope/test_inspect.lua
-- These cover the pure logic only (generation, diff, detection,
-- classification, and the cutline profile); the HTTP layer is tested by
-- test_server.py.

local ffi = require("ffi")

local SCRIPT_DIR = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
package.path = SCRIPT_DIR .. "/?.lua;" .. package.path

local inspect = require("inspect")

local passed = 0
local failed = 0

local function check(name, condition)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        io.write("FAIL: ", name, "\n")
    end
end

local W = inspect.WIDTH
local H = inspect.HEIGHT

-- Builds a mask of the module's dimensions with `rect` set to 1.
local function mask_with_rect(x0, y0, w, h)
    local mask = ffi.new("uint8_t[?]", W * H)
    for y = y0, y0 + h - 1 do
        for x = x0, x0 + w - 1 do
            mask[y * W + x] = 1
        end
    end
    return mask
end

local function count_bytes_equal(a, b, n)
    return ffi.string(a, n) == ffi.string(b, n)
end

-- --- Identical images produce no defects ------------------------------------

do
    local reference = inspect.generate_reference()
    local _, mask = inspect.diff(reference, reference, 40)
    local defects = inspect.detect(mask)
    check("identical images -> 0 defects", #defects == 0)
end

-- --- Generation is deterministic for a given seed ---------------------------

do
    local a = inspect.make_test(42)
    local b = inspect.make_test(42)
    local bytes = W * H * 4
    check("same seed -> identical test image",
        count_bytes_equal(a, b, bytes))

    local c = inspect.make_test(7)
    check("different seed -> different test image",
        not count_bytes_equal(a, c, bytes))
end

-- --- Injected defects are detected and classified ---------------------------

do
    local reference = inspect.generate_reference()
    local test = inspect.make_test(42)
    local _, mask = inspect.diff(reference, test, 40)
    local defects = inspect.detect(mask)
    check("injected defects are found", #defects >= 1)

    local has_missing = false
    for _, d in ipairs(defects) do
        if d.kind == "Missing component" then
            has_missing = true
        end
    end
    check("a missing component is classified", has_missing)
end

-- --- A high threshold suppresses all differences ----------------------------

do
    local reference = inspect.generate_reference()
    local test = inspect.make_test(42)
    local _, mask = inspect.diff(reference, test, 255)
    local defects = inspect.detect(mask)
    check("threshold 255 -> 0 defects", #defects == 0)
end

-- --- The minimum-area filter rejects tiny blobs -----------------------------

do
    local tiny = mask_with_rect(100, 100, 2, 2)
    check("2x2 blob rejected as noise", #inspect.detect(tiny) == 0)

    local blob = mask_with_rect(100, 100, 6, 6)
    local found = inspect.detect(blob)
    check("6x6 blob is one defect", #found == 1)
    if #found == 1 then
        check("blob bounding box is correct",
            found[1].x == 100 and found[1].y == 100
            and found[1].w == 6 and found[1].h == 6)
    end
end

-- --- Cutline profile: clean line vs. line through a defect -------------------

do
    local reference = inspect.generate_reference()
    local test = inspect.make_test(42)

    -- A line along the top edge crosses only untouched background, so the
    -- two boards agree there.
    local clean = inspect.profile(reference, test,
        { x1 = 0, y1 = 2, x2 = 40, y2 = 2 })
    check("clean cutline has no divergence", clean.stats.max_delta == 0)

    -- A horizontal line through a detected defect's center must diverge.
    local _, mask = inspect.diff(reference, test, 40)
    local defects = inspect.detect(mask)
    local target = defects[1]
    local cy = target.y + math.floor(target.h / 2)
    local across = inspect.profile(reference, test,
        { x1 = target.x, y1 = cy, x2 = target.x + target.w, y2 = cy })
    check("cutline through a defect diverges",
        across.stats.max_delta > 10)
    check("profile arrays share one length",
        #across.distance == across.samples
        and #across.ref_luma == across.samples
        and #across.test_luma == across.samples
        and #across.delta == across.samples)
end

-- --- Profile sampling is deterministic --------------------------------------

do
    local reference = inspect.generate_reference()
    local test = inspect.make_test(42)
    local seg = { x1 = 10, y1 = 20, x2 = 200, y2 = 180 }
    local first = inspect.profile(reference, test, seg)
    local second = inspect.profile(reference, test, seg)
    check("same segment -> same max delta",
        first.stats.max_delta == second.stats.max_delta)
end

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
if failed > 0 then
    os.exit(1)
end
