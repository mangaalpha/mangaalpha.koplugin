-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Unit & integration tests for low-memory Panel Zoom connected-component detection,
-- QuadrantZoom:openRegion + /raw HD upgrade + 1->2->3->4 stepping, non-destructive
-- Blitbuffer rotation, MangaReader long-press / auto-rotate painting (zero leaks),
-- and ReaderChrome zoom action & menu compatibility (UD-06, AT-18, INVARIANT §1.1).

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    ffi = nil
end

local PanelZoom = require("reader.panel_zoom")
local QuadrantZoom = require("reader.quadrant_zoom")
local ImagePipeline = require("reader.image_pipeline")
local StreamReader = require("reader.stream_reader")
local I18n = require("ui.i18n")
local Mocks = require("spec.helpers.reader_stream_mocks")

local makeFakeUIManager = Mocks.makeFakeUIManager
local makeMockDevice = Mocks.makeMockDevice
local makeMockReaderSettings = Mocks.makeMockReaderSettings
local makeMockPageSource = Mocks.makeMockPageSource
local makeMockBlitbuffer = Mocks.makeMockBlitbuffer

-- ============================================================================
-- Test Pixel Buffer Helpers (Supports Table Bytes, Viewport & Explicit Free)
-- ============================================================================

local function makePixelBuffer(w, h, bpp, fill_val, tracker)
    bpp = bpp or 1
    fill_val = fill_val or 255
    local stride = w * bpp
    local data = {}
    for i = 1, stride * h do
        data[i] = fill_val
    end

    local bb = {
        w = w,
        h = h,
        bpp = bpp,
        stride = stride,
        is_color = (bpp >= 3),
        bbtype = (bpp == 1) and "BB8" or ((bpp == 2) and "BB8A" or ((bpp == 4) and "BBRGB32" or "BBRGB24")),
        data = data,
        free_count = 0,
        freed = false,
        allocated = 1,
    }

    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:getBytesPerPixel() return self.bpp end
    function bb:getBpp() return self.bpp * 8 end
    function bb:isRGB() return self.is_color end
    function bb:getType() return self.bbtype end
    function bb:getAllocated() return self.allocated end
    function bb:free()
        self.free_count = self.free_count + 1
        self.freed = true
    end

    function bb:fillRect(rx, ry, rw, rh, val)
        local x0 = math.max(0, rx)
        local y0 = math.max(0, ry)
        local x1 = math.min(self.w - 1, rx + rw - 1)
        local y1 = math.min(self.h - 1, ry + rh - 1)
        for y = y0, y1 do
            local row_base = y * self.stride
            for x = x0, x1 do
                local off = row_base + x * self.bpp + 1
                if type(val) == "table" then
                    for ch = 1, self.bpp do
                        self.data[off + ch - 1] = val[ch] or 255
                    end
                else
                    for ch = 0, self.bpp - 1 do
                        self.data[off + ch] = val
                    end
                end
            end
        end
    end

    function bb:drawFrame(rx, ry, rw, rh, border, val)
        local t = border or 4
        self:fillRect(rx, ry, rw, t, val)
        self:fillRect(rx, ry + rh - t, rw, t, val)
        self:fillRect(rx, ry, t, rh, val)
        self:fillRect(rx + rw - t, ry, t, rh, val)
    end

    function bb:viewport(vx, vy, vw, vh)
        local vp = {
            w = vw,
            h = vh,
            bpp = self.bpp,
            stride = vw * self.bpp,
            is_color = self.is_color,
            bbtype = self.bbtype,
            parent = self,
            vx = vx,
            vy = vy,
            allocated = 0,
            free_count = 0,
            freed = false,
            data = {},
        }
        -- Copy region bytes so scale/rotate mocks can inspect viewport pixels without mutating parent.
        for y = 0, vh - 1 do
            local sbase = (vy + y) * self.stride + vx * self.bpp
            local dbase = y * vp.stride
            for idx = 1, vw * self.bpp do
                vp.data[dbase + idx] = self.data[sbase + idx] or 0
            end
        end
        function vp.getWidth(s) return s.w end
        function vp.getHeight(s) return s.h end
        function vp.getBytesPerPixel(s) return s.bpp end
        function vp.getBpp(s) return s.bpp * 8 end
        function vp.isRGB(s) return s.is_color end
        function vp.getType(s) return s.bbtype end
        function vp.getAllocated(s) return s.allocated end
        function vp.free(s)
            s.free_count = s.free_count + 1
            s.freed = true
        end
        if type(tracker) == "table" then
            tracker.viewports[#tracker.viewports + 1] = vp
        end
        return vp
    end

    if type(tracker) == "table" then
        tracker.buffers[#tracker.buffers + 1] = bb
    end
    return bb
end

local function makeJpegHeader(w, h)
    local hi_h = math.floor(h / 256)
    local lo_h = h % 256
    local hi_w = math.floor(w / 256)
    local lo_w = w % 256
    return "\255\216\255\192\000\011\008"
        .. string.char(hi_h, lo_h, hi_w, lo_w)
        .. "\001\001\017\000\255\217"
end

-- ============================================================================
-- 1. Pure Algorithm Tests (Histogram, Dual-Pass Detection, Fallback, Rotation)
-- ============================================================================

describe("PanelZoom detector & pure geometry helpers", function()
    before_each(function()
        I18n.setLanguageMode("zh_CN")
    end)

    it("exports locked AT-18 constant and computes accurate histogramStats", function()
        assert.are.equal(768, PanelZoom.PANEL_DETECT_MAX_SIDE)
        assert.are.equal(35, PanelZoom.BRIGHT_GAP)
        assert.are.equal(35, PanelZoom.DARK_GAP)
        assert.are.equal(40, PanelZoom.MIN_CONTRAST)
        assert.are.equal(120, PanelZoom.BRIGHT_PASS_MIN_P95)
        assert.are.equal(55, PanelZoom.DARK_PASS_MAX_P05)
        assert.are.equal(80, PanelZoom.DARK_PASS_MIN_CONTRAST)
        assert.are.equal(0.25, PanelZoom.DARK_PASS_MIN_RATIO)
        assert.are.equal(0.015, PanelZoom.PAD_FRACTION)
        assert.are.equal(0.52, PanelZoom.FALLBACK_FRACTION)
        assert.are.equal(1.15, PanelZoom.ROTATE_GAIN_MIN)

        local hist = {}
        hist[10] = 300 -- 30% dark
        hist[120] = 200
        hist[245] = 500 -- 50% bright
        local p05, p95, dark_ratio = PanelZoom.histogramStats(hist, 1000)
        assert.are.equal(10, p05)
        assert.are.equal(245, p95)
        assert.is_true(math.abs(dark_ratio - 0.30) < 1e-6)

        -- Auto-sums total when omitted
        local p05b, p95b, drb = PanelZoom.histogramStats(hist)
        assert.are.equal(10, p05b)
        assert.are.equal(245, p95b)
        assert.is_true(math.abs(drb - 0.30) < 1e-6)
    end)

    it("detects bright-background panels, selects enclosing panel on bubble tap, and filters noise/outer frame", function()
        local page = makePixelBuffer(600, 800, 1, 250)
        -- Panel 1 (top-right, wide horizontal): x=180..560 (w=380), y=40..280 (h=240)
        page:drawFrame(180, 40, 380, 240, 5, 10)
        -- Floating speech bubble inside Panel 1 (not touching frame): x=260..360, y=100..200
        page:drawFrame(260, 100, 100, 100, 3, 20)
        -- Panel 2 (bottom-left): x=40..290 (w=250), y=340..720 (h=380)
        page:drawFrame(40, 340, 250, 380, 5, 10)
        -- Panel 3 (bottom-right): x=320..560 (w=240), y=340..720 (h=380)
        page:drawFrame(320, 340, 240, 380, 5, 10)
        -- Small noise speck in gutter (should be ignored)
        page:fillRect(60, 100, 12, 12, 0)

        -- Tap inside the floating speech bubble (300, 150) -> MUST select enclosing Panel 1 (not just the bubble!)
        local r1, mode1, info1 = PanelZoom.detectPanel(page, 300, 150, { force_lua_backend = true })
        assert.are.equal("panel_bright", mode1)
        assert.are.equal("lua", info1.backend)
        assert.is_false(info1.cache_hit)
        assert.is_true(r1.x <= 180 and (r1.x + r1.w) >= 560)
        assert.is_true(r1.y <= 40 and (r1.y + r1.h) >= 280)
        -- Padding expands ~1.5% on each side (~6px) without grabbing bottom panels
        assert.is_true(r1.w >= 380 and r1.w <= 400)
        assert.is_true(r1.h >= 240 and r1.h <= 255)

        -- Tap inside Panel 2 -> selects Panel 2
        local r2, mode2 = PanelZoom.detectPanel(page, 150, 500, { force_lua_backend = true })
        assert.are.equal("panel_bright", mode2)
        assert.is_true(r2.x <= 40 and (r2.x + r2.w) >= 290)
        assert.is_true(r2.y <= 340 and (r2.y + r2.h) >= 720)

        -- Tap on the tiny gutter noise speck -> rejected as noise, gracefully falls back to 52% centered box
        local rf, modef = PanelZoom.detectPanel(page, 65, 105, { force_lua_backend = true })
        assert.are.equal("fallback", modef)
        assert.are.equal(math.floor(600 * 0.52 + 0.5), rf.w)
        assert.are.equal(math.floor(800 * 0.52 + 0.5), rf.h)

        -- Full-page outer frame (>= 90% x 90% and >= 78% area) is explicitly filtered out by selectBox
        local boxes = {
            { x = 5, y = 5, w = 590, h = 790 }, -- full-page outer frame (rejected)
            { x = 200, y = 200, w = 15, h = 15 }, -- tiny noise (rejected)
            { x = 100, y = 100, w = 260, h = 300 }, -- valid panel (selected)
            { x = 150, y = 150, w = 100, h = 120 }, -- smaller bubble inside panel
        }
        local sel = PanelZoom.selectBox(boxes, 600, 800, 200, 200)
        assert.is_not_nil(sel)
        assert.is_true(sel.x <= 100 and (sel.x + sel.w) >= 360)
        assert.is_true(sel.y <= 100 and (sel.y + sel.h) >= 400)

        -- Clamping check when panel touches image borders (0, 0)
        local edge_sel = PanelZoom.selectBox({ { x = 0, y = 0, w = 260, h = 300 } }, 600, 800, 50, 50)
        assert.are.equal(0, edge_sel.x)
        assert.are.equal(0, edge_sel.y)
        assert.is_true(edge_sel.x + edge_sel.w <= 600)
        assert.is_true(edge_sel.y + edge_sel.h <= 800)
    end)

    it("detects dark-background (black gutter) panels in Pass 2 including dark art inside bright panel", function()
        local dark_page = makePixelBuffer(600, 800, 1, 15) -- dark black gutters
        -- Bright Panel A (top): x=40..560 (w=520), y=40..320 (h=280)
        dark_page:fillRect(40, 40, 520, 280, 235)
        -- Dark character figure floating inside bright Panel A (must NOT shrink selection!)
        dark_page:fillRect(220, 110, 120, 130, 20)
        -- Bright Panel B (bottom): x=40..560 (w=520), y=420..740 (h=320)
        dark_page:fillRect(40, 420, 520, 320, 230)

        -- Tap directly on the dark figure inside Panel A -> MUST still select full Panel A!
        local ra, mode_a = PanelZoom.detectPanel(dark_page, 260, 170, { force_lua_backend = true })
        assert.are.equal("panel_dark", mode_a)
        assert.is_true(ra.x <= 40 and (ra.x + ra.w) >= 560)
        assert.is_true(ra.y <= 40 and (ra.y + ra.h) >= 320)

        -- Tap inside bright Panel B
        local rb, mode_b = PanelZoom.detectPanel(dark_page, 300, 560, { force_lua_backend = true })
        assert.are.equal("panel_dark", mode_b)
        assert.is_true(rb.x <= 40 and (rb.x + rb.w) >= 560)
        assert.is_true(rb.y <= 420 and (rb.y + rb.h) >= 740)
    end)

    it("handles oversized (> 768px) images, RGBA alpha-over-white, and borderless bleed 52% fallback", function()
        -- 1. Oversized 1600x2000 RGB32 page with alpha channel & crisp panel border
        local big = makePixelBuffer(1600, 2000, 4, 255)
        -- Panel at x=120..1480 (w=1360), y=160..840 (h=680), opaque black frame
        big:drawFrame(120, 160, 1360, 680, 12, { 10, 10, 10, 255 })
        -- Fully transparent region in gutter -> composites to white (255), must not create false black box
        big:fillRect(200, 1100, 400, 400, { 0, 0, 0, 0 })

        local r_big, mode_big = PanelZoom.detectPanel(big, 800, 500, { force_lua_backend = true })
        assert.are.equal("panel_bright", mode_big)
        assert.is_true(r_big.x <= 135 and (r_big.x + r_big.w) >= 1465)
        assert.is_true(r_big.y <= 175 and (r_big.y + r_big.h) >= 825)

        -- Clicking the transparent gutter region must NOT match a black box -> fallback
        local r_tr, mode_tr = PanelZoom.detectPanel(big, 400, 1300, { force_lua_backend = true })
        assert.are.equal("fallback", mode_tr)
        assert.are.equal(math.floor(1600 * 0.52 + 0.5), r_tr.w)
        assert.are.equal(math.floor(2000 * 0.52 + 0.5), r_tr.h)

        -- 2. Uniform bleed page (low contrast) -> fallback centered and clamped near corner
        local bleed = makePixelBuffer(800, 1000, 1, 180)
        local r_corner, mode_corner = PanelZoom.detectPanel(bleed, 10, 10, { force_lua_backend = true })
        assert.are.equal("fallback", mode_corner)
        assert.are.equal(0, r_corner.x)
        assert.are.equal(0, r_corner.y)
        assert.are.equal(416, r_corner.w)
        assert.are.equal(520, r_corner.h)

        local r_br = PanelZoom.fallbackBox(800, 1000, 795, 995)
        assert.are.equal(800 - 416, r_br.x)
        assert.are.equal(1000 - 520, r_br.y)
    end)

    it("verifies shouldRotate >= 1.15x gain, toggles, and screenToBufferPos coordinate mapping", function()
        -- Wide horizontal panel on portrait screen -> clear gain (~1.4x >= 1.15x) -> rotate!
        assert.is_true(PanelZoom.shouldRotate(900, 400, 1000, 1400, false, true))
        -- Nearly square panel -> gain ~1.04x < 1.15x -> do NOT rotate
        assert.is_false(PanelZoom.shouldRotate(500, 480, 1000, 1400, false, true))
        -- Tall vertical panel on portrait screen -> rotating hurts -> false
        assert.is_false(PanelZoom.shouldRotate(400, 800, 1000, 1400, false, true))
        -- Disabled by auto_rotate == false or viewer_rotated == true -> false
        assert.is_false(PanelZoom.shouldRotate(900, 400, 1000, 1400, false, false))
        assert.is_false(PanelZoom.shouldRotate(900, 400, 1000, 1400, true, true))

        -- screenToBufferPos mapping & letterbox miss detection
        local layout = { x = 100, y = 50, w = 500, h = 700 }
        local bx, by = PanelZoom.screenToBufferPos(layout, 350, 400, 1000, 1400)
        assert.are.equal(500, bx)
        assert.are.equal(700, by)

        -- Outside margins (left, top, right, bottom) -> nil
        assert.is_nil((PanelZoom.screenToBufferPos(layout, 99, 400, 1000, 1400)))
        assert.is_nil((PanelZoom.screenToBufferPos(layout, 350, 49, 1000, 1400)))
        assert.is_nil((PanelZoom.screenToBufferPos(layout, 600, 400, 1000, 1400)))
        assert.is_nil((PanelZoom.screenToBufferPos(layout, 350, 750, 1000, 1400)))
        assert.is_nil((PanelZoom.screenToBufferPos(nil, 350, 400, 1000, 1400)))

        -- Cropped source offset (sx, sy) support (both positive offsets AND sx=0, sy=0 1:1 oversized bitmaps!)
        local panned = { x = 0, y = 0, w = 600, h = 800, sx = 200, sy = 100 }
        local pbx, pby = PanelZoom.screenToBufferPos(panned, 50, 60, 1200, 1600)
        assert.are.equal(250, pbx)
        assert.are.equal(160, pby)

        local top_left_oversized = { x = 0, y = 0, w = 1200, h = 1600, sx = 0, sy = 0 }
        local obx, oby = PanelZoom.screenToBufferPos(top_left_oversized, 300, 800, 1200, 2400)
        assert.are.equal(300, obx)
        assert.are.equal(800, oby)

        local offset_oversized = { x = 100, y = 50, w = 600, h = 800, sx = 0, sy = 0 }
        local obx2, oby2 = PanelZoom.screenToBufferPos(offset_oversized, 250, 350, 1200, 1600)
        assert.are.equal(150, obx2)
        assert.are.equal(300, oby2)
    end)

    it("verifies pure LuaJIT 8-connected Union-Find (U-shape & diagonals) and cache_host reuse", function()
        -- 1. U-shape & diagonal 8-connectivity in extractBoxesLua
        local w, h = 20, 20
        local grid = {}
        for i = 1, w * h do grid[i] = 255 end
        local function setPx(x, y, v) grid[y * w + x + 1] = v end
        -- U-shape spanning x=2..8, y=2..7
        for y = 2, 7 do setPx(2, y, 0); setPx(8, y, 0) end
        for x = 2, 8 do setPx(x, 7, 0) end
        -- Diagonal chain (8-connected): (12, 12), (13, 13), (14, 14)
        setPx(12, 12, 0); setPx(13, 13, 0); setPx(14, 14, 0)

        local boxes = PanelZoom.extractBoxesLua(grid, w, h, 128, false)
        assert.are.equal(2, #boxes)
        table.sort(boxes, function(a, b) return a.x < b.x end)
        assert.are.same({ x = 2, y = 2, w = 7, h = 6 }, boxes[1])
        assert.are.same({ x = 12, y = 12, w = 3, h = 3 }, boxes[2])

        -- 2. cache_host reuse: 2nd tap on another panel hits cache without re-reading pixels
        local page = makePixelBuffer(400, 600, 1, 250)
        page:drawFrame(20, 20, 360, 240, 4, 10)  -- Top panel
        page:drawFrame(20, 310, 360, 260, 4, 10) -- Bottom panel
        local entry = { bb = page }

        local r1, m1, i1 = PanelZoom.detectPanel(page, 200, 120, { cache_host = entry, force_lua_backend = true })
        assert.are.equal("panel_bright", m1)
        assert.is_false(i1.cache_hit)
        assert.is_table(entry._panel_zoom_cache)

        -- Wipe page pixels to white; cached candidate boxes MUST still resolve Bottom panel!
        page:fillRect(0, 0, 400, 600, 255)
        local r2, m2, i2 = PanelZoom.detectPanel(page, 200, 420, { cache_host = entry, force_lua_backend = true })
        assert.are.equal("panel_bright", m2)
        assert.is_true(i2.cache_hit)
        assert.is_true(r2.y <= 310 and (r2.y + r2.h) >= 570)
        assert.is_true(r2.y > r1.y)

        -- Changing buffer dimensions invalidates cache
        local resized = makePixelBuffer(500, 600, 1, 255)
        local r3, m3, i3 = PanelZoom.detectPanel(resized, 250, 300, { cache_host = entry, force_lua_backend = true })
        assert.is_table(r3)
        assert.is_false(i3.cache_hit)
        assert.are.equal("fallback", m3)
    end)

    it("supports non-destructive ImagePipeline.rotateBlitbufferCopy without freeing source", function()
        -- Table-backed 4x2 grayscale buffer with distinct corner pixels
        local src = makePixelBuffer(4, 2, 1, 0)
        -- Row 0: [10, 20, 30, 40], Row 1: [50, 60, 70, 80]
        src.data = { 10, 20, 30, 40, 50, 60, 70, 80 }

        local rot90 = ImagePipeline.rotateBlitbufferCopy(src, 90)
        assert.is_not_nil(rot90)
        assert.are.equal(0, src.free_count) -- source MUST NOT be freed!
        assert.are.equal(2, rot90:getWidth())
        assert.are.equal(4, rot90:getHeight())
        -- 90° CW: (sx=0, sy=0 -> dx=1, dy=0) = 10; (sx=0, sy=1 -> dx=0, dy=0) = 50
        assert.are.equal(50, rot90.data[1])
        assert.are.equal(10, rot90.data[2])
        assert.are.equal(80, rot90.data[7])
        assert.are.equal(40, rot90.data[8])
        rot90:free()
        assert.are.equal(0, src.free_count)

        -- Also verify cdata-backed buffer if FFI is present
        if ffi then
            local cdata_src = {
                w = 4, h = 2, bpp = 1, stride = 4, is_color = false, bbtype = "BB8",
                data = ffi.new("uint8_t[8]", 10, 20, 30, 40, 50, 60, 70, 80),
                free_count = 0,
            }
            function cdata_src:getWidth() return self.w end
            function cdata_src:getHeight() return self.h end
            function cdata_src:getBytesPerPixel() return self.bpp end
            function cdata_src:isRGB() return false end
            function cdata_src:getType() return self.bbtype end
            function cdata_src:free() self.free_count = self.free_count + 1 end
            function cdata_src:newLike(nw, nh)
                local out = {
                    w = nw, h = nh, bpp = 1, stride = nw, is_color = false, bbtype = "BB8",
                    data = ffi.new("uint8_t[?]", nw * nh), free_count = 0,
                }
                function out.getWidth(s) return s.w end
                function out.getHeight(s) return s.h end
                function out.free(s) s.free_count = s.free_count + 1 end
                return out
            end
            local crot = ImagePipeline.rotateBlitbufferCopy(cdata_src, 90)
            assert.are.equal(2, crot:getWidth())
            assert.are.equal(4, crot:getHeight())
            assert.are.equal(50, crot.data[0])
            assert.are.equal(10, crot.data[1])
            assert.are.equal(0, cdata_src.free_count)
            crot:free()
        end
    end)
end)

-- ============================================================================
-- 2. QuadrantZoom:openRegion + /raw HD Upgrade + Stepping & Ownership Tests
-- ============================================================================

describe("QuadrantZoom panel region mode, /raw HD upgrade & 1->2->3->4 transition", function()
    before_each(function()
        I18n.setLanguageMode("zh_CN")
    end)

    it("opens panel viewport, upgrades to /raw HD crop, steps smoothly into quadrants 1->2->3->4, and never frees parent_bb", function()
        local tracker = { buffers = {}, viewports = {} }
        local parent_bb = makePixelBuffer(1000, 1500, 1, 220, tracker)
        local raw_jpeg = makeJpegHeader(2000, 3000)
        local captured_regions = {}
        local hd_allocs = {}

        local qz = QuadrantZoom.new({ rtl = true })
        local vp_panel, rect_panel = qz:openRegion(parent_bb, { x = 100, y = 150, w = 800, h = 400 }, {
            rtl = true,
            panel_mode = "panel_bright",
            rotate_90 = true,
        })
        assert.is_not_nil(vp_panel)
        assert.are.equal(0, vp_panel:getAllocated())
        assert.are.same({ x = 100, y = 150, w = 800, h = 400 }, rect_panel)
        assert.are.equal("panel", qz.mode)
        assert.are.equal("panel_bright", qz.panel_mode)
        assert.is_true(qz.auto_rotate_90)
        assert.is_nil(qz.current_index)
        assert.are.equal("分镜放大", qz:getStatusText())
        I18n.setLanguageMode("en")
        assert.are.equal("Panel Zoom", qz:getStatusText())
        I18n.setLanguageMode("zh_CN")

        -- /raw HD upgrade maps panel rect (100,150,800,400) -> (200,300,1600,800) on 2000x3000 raw
        local dec_opts = {
            want_color = false,
            _decoders = {
                jpeg = function(_bytes, d_opts)
                    captured_regions[#captured_regions + 1] = d_opts.region
                    local hd = makePixelBuffer(d_opts.region.w, d_opts.region.h, 1, 100)
                    hd_allocs[#hd_allocs + 1] = hd
                    return hd, { orig_w = 2000, orig_h = 3000, used_lowmem = true }
                end,
            },
        }
        local hd_bb, meta, err = qz:upgradeToRaw(raw_jpeg, 2000, 3000, dec_opts)
        assert.is_nil(err)
        assert.is_not_nil(meta)
        assert.are.equal(hd_bb, qz:getCurrentBlitbuffer())
        assert.are.same({ x = 200, y = 300, w = 1600, h = 800 }, captured_regions[1])
        assert.is_true(qz.auto_rotate_90) -- preserved through HD upgrade!
        assert.are.equal(1.25, qz.zoom_factor)
        assert.are.equal(string.format("分镜 HD 原图 %.1fx", 1.25), qz:getStatusText())
        I18n.setLanguageMode("en")
        assert.are.equal(string.format("Panel HD %.1fx", 1.25), qz:getStatusText())
        I18n.setLanguageMode("zh_CN")

        -- nextQuadrant() from panel mode transitions cleanly into Quadrant 1, frees vp_panel & hd_bb, clears auto_rotate_90
        local vp_q1, r_q1, idx1 = qz:nextQuadrant()
        assert.are.equal(1, idx1)
        assert.is_not_nil(vp_q1)
        assert.is_not_nil(r_q1)
        assert.are.equal("quadrant", qz.mode)
        assert.is_false(qz.auto_rotate_90)
        assert.is_false(qz.is_hd)
        assert.are.equal(1, vp_panel.free_count)
        assert.are.equal(1, hd_bb.free_count)
        assert.are.equal("象限 1/4", qz:getStatusText())

        -- Step 1 -> 2 -> 3 -> 4
        local vp_q2, r2, idx2 = qz:nextQuadrant()
        assert.is_not_nil(r2)
        assert.are.equal(2, idx2)
        assert.are.equal(1, vp_q1.free_count)
        local vp_q3, r3, idx3 = qz:nextQuadrant()
        assert.is_not_nil(r3)
        assert.are.equal(3, idx3)
        assert.are.equal(1, vp_q2.free_count)
        local vp_q4, r4, idx4 = qz:nextQuadrant()
        assert.is_not_nil(r4)
        assert.are.equal(4, idx4)
        assert.are.equal(1, vp_q3.free_count)

        -- Also verify prevQuadrant() directly from panel mode enters Quadrant 4
        local vp_panel2 = qz:openRegion(parent_bb, { x = 50, y = 50, w = 400, h = 400 }, { rotate_90 = true })
        assert.are.equal(1, vp_q4.free_count)
        local vp_q4b, r4b, idx4b = qz:prevQuadrant()
        assert.is_not_nil(r4b)
        assert.are.equal(4, idx4b)
        assert.are.equal(1, vp_panel2.free_count)
        assert.are.equal("quadrant", qz.mode)
        assert.is_false(qz.auto_rotate_90)

        -- close() frees active viewport and NEVER frees borrowed parent_bb
        qz:close()
        assert.are.equal(1, vp_q4b.free_count)
        assert.are.equal(0, parent_bb.free_count)
        assert.are.equal("", qz:getStatusText())
        parent_bb:free()
    end)
end)

-- ============================================================================
-- 3. MangaReader & ReaderChrome Full Integration (Hold, Auto-Rotate, Zero Leak)
-- ============================================================================

describe("MangaReader & ReaderChrome Panel Zoom integration", function()
    before_each(function()
        I18n.setLanguageMode("zh_CN")
    end)

    local function buildPanelReaderFixture(settings_overrides)
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings(settings_overrides or { keep_wifi_alive = false })
        local tracker = { buffers = {}, viewports = {}, rotated = {}, scaled = {}, hd = {} }

        -- Build a 1000x1400 manga page with a wide horizontal panel at top (x=60..940, y=80..440 -> 880x360)
        -- and a portrait panel at bottom-left (x=60..460, y=540..1300 -> 400x760).
        local function makeComicPage()
            local bb = makePixelBuffer(1000, 1400, 1, 250, tracker)
            bb:drawFrame(60, 80, 880, 360, 8, 10)   -- wide top panel (rot90 gain on portrait screen >= 1.15x!)
            bb:drawFrame(60, 540, 400, 760, 8, 10)  -- tall bottom-left panel (no rotate)
            return bb
        end

        local pipe = {
            decode_calls = {},
            crop_calls = {},
        }
        function pipe.probeDimensions()
            return 2000, 2800, "jpeg"
        end
        function pipe.decodeAndTransform(bytes, dec_opts)
            pipe.decode_calls[#pipe.decode_calls + 1] = { bytes = bytes, opts = dec_opts }
            local bb = makeComicPage()
            return bb, { orig_w = 2000, orig_h = 2800, width = 1000, height = 1400, bytes = 1400000 }, nil
        end
        function pipe.decodeRegionCrop(_bytes, region, _opts)
            pipe.crop_calls[#pipe.crop_calls + 1] = region
            local hd = makePixelBuffer(math.min(900, region.w), math.min(900, region.h), 1, 120)
            tracker.hd[#tracker.hd + 1] = hd
            return hd, { orig_w = 2000, orig_h = 2800, region = region }, nil
        end
        function pipe.rotateBlitbufferCopy(bb, deg)
            local rot = ImagePipeline.rotateBlitbufferCopy(bb, deg)
            tracker.rotated[#tracker.rotated + 1] = rot
            return rot
        end
        function pipe.scaleBlitbufferCopy(bb, tw, th)
            local sc = ImagePipeline.scaleBlitbufferCopy(bb, tw, th)
            tracker.scaled[#tracker.scaled + 1] = sc
            return sc
        end

        local src = makeMockPageSource({
            b_pz = {
                book_id = "b_pz",
                total_pages = 2,
                pages = {
                    { number = 1, width = 2000, height = 2800 },
                    { number = 2, width = 2000, height = 2800 },
                },
            },
        })
        local qz = QuadrantZoom.new({ image_pipeline = pipe })
        local reader = StreamReader.new({
            book = { id = "b_pz", title = "Panel Vol 1" },
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = qz,
            reader_settings = rs,
            ui_manager = ui,
            -- Screen wider than 1000 so there are real left/right margins at x < 100 and x >= 1100
            screen = { w = 1200, h = 1600, dpi = 300 },
            device = makeMockDevice(false),
        })
        reader:open()
        -- Paint once so _last_paint_layout.rect is populated ({ x=100, y=100, w=1000, h=1400 })
        reader:paintTo(makeMockBlitbuffer(1200, 1600, "init_paint"), 0, 0)
        return reader, qz, rs, ui, src, pipe, tracker
    end

    it("enters panel zoom on long-press, auto-upgrades /raw, auto-rotates 90° leak-free, and falls back on margin/disabled", function()
        local reader, qz, rs, ui, src, pipe, tracker = buildPanelReaderFixture()
        assert.is_table(ui)
        assert.is_table(src)
        assert.are.same({ x = 100, y = 100, w = 1000, h = 1400 }, {
            x = reader._last_paint_layout.rect.x,
            y = reader._last_paint_layout.rect.y,
            w = reader._last_paint_layout.rect.w,
            h = reader._last_paint_layout.rect.h,
        })

        -- 1. Long-press on white margin outside image (x=20, y=500) -> falls back to showPageLongPressMenu!
        assert.is_true(reader:onHoldReader({ pos = { x = 20, y = 500 } }))
        assert.is_false(reader:isQuadrantZoomActive())
        assert.is_not_nil(reader.chrome.active_long_press_menu)
        assert.are.equal(4, #reader.chrome.active_long_press_menu.menu_items)
        reader.chrome.active_long_press_menu:close()

        -- 2. Long-press inside wide top panel (screen x=600, y=300 -> buf x=500, y=200) -> enters Panel Zoom + auto /raw HD!
        assert.is_true(reader:onHoldReader({ pos = { x = 600, y = 300 } }))
        assert.is_true(reader:isQuadrantZoomActive())
        assert.are.equal("panel", qz.mode)
        assert.are.equal("panel_bright", qz.panel_mode)
        assert.is_true(qz.auto_rotate_90)
        assert.is_true(qz.is_hd)
        assert.are.equal(1, #pipe.crop_calls)

        -- 3. Paint zoomed rotated panel: intermediate rotated buffer MUST be freed immediately once scaled!
        local screen_bb = makeMockBlitbuffer(1200, 1600, "zoom_paint_1")
        reader:paintTo(screen_bb, 0, 0)
        assert.are.equal(1, #tracker.rotated)
        assert.are.equal(1, #tracker.scaled)
        assert.are.equal(1, tracker.rotated[1].free_count) -- temp rotated buffer immediately freed!
        assert.are.equal(0, tracker.scaled[1].free_count)  -- cached final scaled buffer alive
        assert.is_true(reader._last_paint_layout.auto_rotate_90)
        assert.are.equal("panel", reader._last_paint_layout.zoom_mode)

        -- Second repaint reuses cached _zoom_scaled_bb (zero redundant rotate/scale!)
        reader:paintTo(makeMockBlitbuffer(1200, 1600, "zoom_paint_2"), 0, 0)
        assert.are.equal(1, #tracker.rotated)
        assert.are.equal(1, #tracker.scaled)

        -- 4. Chrome bottom action bar button #4 shows "四象限"/"Quad" when Panel HD is active,
        --    and tapping _handleZoomHdAction smoothly transitions to Quadrant 1!
        reader.chrome:syncFromReader()
        local act = reader.chrome:getActionBarButtons()
        assert.are.equal("四象限", act[4].label)
        I18n.setLanguageMode("en")
        reader.chrome:syncFromReader()
        assert.are.equal("Quad", reader.chrome:getActionBarButtons()[4].label)
        I18n.setLanguageMode("zh_CN")

        -- Long-press menu while in panel zoom includes switch_quadrant & exit_zoom
        local zoom_menu_items = reader.chrome:buildLongPressMenuItems({ is_admin = false })
        local found_sw, found_ex = false, false
        for i = 1, #zoom_menu_items do
            if zoom_menu_items[i].id == "switch_quadrant" then found_sw = true end
            if zoom_menu_items[i].id == "exit_zoom" then found_ex = true end
        end
        assert.is_true(found_sw)
        assert.is_true(found_ex)

        -- Tap _handleZoomHdAction while Panel HD is active -> switches to Quadrant 1 and frees scaled buffer!
        assert.is_true(reader.chrome:_handleZoomHdAction())
        assert.are.equal("quadrant", qz.mode)
        assert.are.equal(1, qz.current_index)
        assert.is_false(qz.auto_rotate_90)
        assert.are.equal(1, tracker.scaled[1].free_count)

        -- Exit zoom and disable panel_zoom_enabled -> long-press inside image falls back to menu!
        reader:exitQuadrantZoom()
        assert.is_false(reader:isQuadrantZoomActive())
        reader:paintTo(makeMockBlitbuffer(1200, 1600, "post_exit"), 0, 0)
        rs:setSetting("global", nil, "panel_zoom_enabled", false)

        assert.is_true(reader:onHoldReader({ pos = { x = 600, y = 300 } }))
        assert.is_false(reader:isQuadrantZoomActive())
        assert.is_not_nil(reader.chrome.active_long_press_menu)
        reader.chrome.active_long_press_menu:close()

        -- Teardown frees 100% of allocated rotated, scaled, viewport & HD buffers
        reader:onCloseWidget()
        for i = 1, #tracker.rotated do assert.are.equal(1, tracker.rotated[i].free_count) end
        for i = 1, #tracker.scaled do assert.are.equal(1, tracker.scaled[i].free_count) end
        for i = 1, #tracker.hd do assert.are.equal(1, tracker.hd[i].free_count) end
    end)

    it("routes Chrome:_handleZoomHdAction to panel zoom first, upgrades raw before HD, and falls back to enterQuadrantZoom", function()
        local reader, qz, rs, ui = buildPanelReaderFixture()

        -- 1. Tapping bottom-bar Zoom button (when panel_zoom_enabled == true) enters panel zoom & hides bars
        reader.chrome:showBars()
        assert.is_true(reader.chrome:_handleZoomHdAction())
        assert.is_true(reader:isQuadrantZoomActive())
        assert.are.equal("panel", qz.mode)
        assert.is_false(reader.chrome:isBarsVisible())

        -- 2. Exit and enter panel zoom WITHOUT auto_upgrade_raw -> next _handleZoomHdAction triggers upgradeZoomToRaw
        reader:exitQuadrantZoom()
        assert.is_true(reader:enterPanelZoom(nil, { auto_upgrade_raw = false }))
        assert.is_false(qz.is_hd)
        assert.is_true(reader.chrome:_handleZoomHdAction())
        assert.is_true(qz.is_hd)

        -- 3. Disable panel_zoom_enabled -> _handleZoomHdAction falls back to enterQuadrantZoom(1)
        reader:exitQuadrantZoom()
        rs:setSetting("global", nil, "panel_zoom_enabled", false)
        reader:onSettingsChanged({ key = "panel_zoom_enabled", rebuild_slots = false })
        reader.chrome:showBars()
        assert.is_true(reader.chrome:_handleZoomHdAction())
        assert.are.equal("quadrant", qz.mode)
        assert.are.equal(1, qz.current_index)

        -- 4. When both enterPanelZoom & enterQuadrantZoom return false -> keeps bars visible & marks ui dirty
        reader:exitQuadrantZoom()
        reader.chrome:showBars()
        reader.enterPanelZoom = function() return false end
        reader.enterQuadrantZoom = function() return false end
        local dirty_before = #ui.dirty
        assert.is_false(reader.chrome:_handleZoomHdAction())
        assert.is_true(reader.chrome:isBarsVisible())
        assert.is_true(#ui.dirty > dirty_before)
        assert.are.equal("ui", ui.dirty[#ui.dirty].mode)

        reader:onCloseWidget()
    end)

    it("swaps max_w/max_h on auto_rotate_90 /raw upgrade and respects viewer_rotated (meta.rotate_deg=90/270)", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ keep_wifi_alive = false })
        local captured_crop_opts = {}
        local meta_rotate_deg = 0

        local pipe = {}
        function pipe.probeDimensions() return 2000, 2800, "jpeg" end
        function pipe.decodeAndTransform()
            local bb = makePixelBuffer(1000, 1400, 1, 250)
            bb:drawFrame(60, 80, 880, 360, 8, 10)  -- wide top panel (rot90 candidate)
            bb:drawFrame(60, 540, 400, 760, 8, 10) -- tall bottom-left panel (no rotate)
            return bb, {
                orig_w = 2000, orig_h = 2800, width = 1000, height = 1400,
                bytes = 1400000, rotate_deg = meta_rotate_deg,
            }, nil
        end
        function pipe.decodeRegionCrop(_bytes, region, opts)
            captured_crop_opts[#captured_crop_opts + 1] = opts
            return makePixelBuffer(math.min(900, region.w), math.min(900, region.h), 1, 120),
                { orig_w = 2000, orig_h = 2800, region = region }, nil
        end

        local src = makeMockPageSource({
            b_rot = {
                book_id = "b_rot",
                total_pages = 2,
                pages = {
                    { number = 1, width = 2000, height = 2800 },
                    { number = 2, width = 2000, height = 2800 },
                },
            },
        })
        local qz = QuadrantZoom.new({ image_pipeline = pipe })
        local reader = StreamReader.new({
            book = { id = "b_rot", title = "Rot Vol 1" },
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = qz,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1200, h = 1600, dpi = 300 },
            device = makeMockDevice(false),
        })
        reader:open()
        reader:paintTo(makeMockBlitbuffer(1200, 1600, "p1"), 0, 0)

        -- 1. Wide panel with meta.rotate_deg == 0 -> auto_rotate_90 == true -> /raw swaps max_w=1600, max_h=1200!
        assert.is_true(reader:enterPanelZoom({ x = 600, y = 300 }, { require_hit = true }))
        assert.is_true(qz.auto_rotate_90)
        assert.are.equal(1, #captured_crop_opts)
        assert.are.equal(1600, captured_crop_opts[1].max_w)
        assert.are.equal(1200, captured_crop_opts[1].max_h)

        -- 2. Tall panel -> auto_rotate_90 == false -> /raw keeps max_w=1200, max_h=1600.
        reader:exitQuadrantZoom()
        reader:paintTo(makeMockBlitbuffer(1200, 1600, "p1b"), 0, 0)
        assert.is_true(reader:enterPanelZoom({ x = 350, y = 900 }, { require_hit = true }))
        assert.is_false(qz.auto_rotate_90)
        assert.are.equal(2, #captured_crop_opts)
        assert.are.equal(1200, captured_crop_opts[2].max_w)
        assert.are.equal(1600, captured_crop_opts[2].max_h)

        -- 3. Pre-rotated page (meta.rotate_deg == 90 or 270) -> viewer_rotated == true prevents 180° double-flip!
        reader:exitQuadrantZoom()
        meta_rotate_deg = 90
        reader:goToSlot(2)
        reader:paintTo(makeMockBlitbuffer(1200, 1600, "p2"), 0, 0)
        assert.is_true(reader:enterPanelZoom({ x = 600, y = 300 }, { require_hit = true }))
        assert.is_false(qz.auto_rotate_90)
        assert.are.equal(3, #captured_crop_opts)
        assert.are.equal(1200, captured_crop_opts[3].max_w)
        assert.are.equal(1600, captured_crop_opts[3].max_h)

        reader:onCloseWidget()
    end)

    it("handles dual-page long-press positioning and /raw exact page fetch in both RTL and LTR", function()
        local function runDualModeCase(reading_mode)
            local ui = makeFakeUIManager()
            local rs = makeMockReaderSettings({
                keep_wifi_alive = false,
                dual_page_mode = "always",
                cover_first = false,
                reading_mode = reading_mode,
            })
            local raw_pages_fetched = {}
            local crop_tags = {}

            local pipe = {}
            function pipe.probeDimensions() return 1400, 2000, "jpeg" end
            function pipe.decodeAndTransform(bytes)
                local page_tag = tostring(bytes)
                local bb = makePixelBuffer(700, 1000, 1, 250)
                bb.page_tag = page_tag
                bb:drawFrame(60, 100, 580, 400, 8, 10)
                return bb, { orig_w = 1400, orig_h = 2000, width = 700, height = 1000, bytes = 700000 }, nil
            end
            function pipe.decodeRegionCrop(bytes, region)
                crop_tags[#crop_tags + 1] = tostring(bytes)
                return makePixelBuffer(math.min(600, region.w), math.min(600, region.h), 1, 100),
                    { orig_w = 1400, orig_h = 2000, region = region }, nil
            end

            local base_src = makeMockPageSource({
                b_dual = {
                    book_id = "b_dual",
                    total_pages = 2,
                    pages = {
                        { number = 1, width = 1400, height = 2000 },
                        { number = 2, width = 1400, height = 2000 },
                    },
                },
            })
            local orig_fetch = base_src.fetchSlotBytes
            function base_src:fetchSlotBytes(bid, item, prof, cb)
                if type(item) == "table" and item.raw == true then
                    raw_pages_fetched[#raw_pages_fetched + 1] = item.page
                end
                return orig_fetch(self, bid, item, prof, cb)
            end

            local qz = QuadrantZoom.new({ image_pipeline = pipe })
            local reader = StreamReader.new({
                book = { id = "b_dual", title = "Dual Vol" },
                page_source = base_src,
                image_pipeline = pipe,
                quadrant_zoom = qz,
                reader_settings = rs,
                ui_manager = ui,
                screen = { w = 1600, h = 1200, dpi = 300 },
                device = makeMockDevice(false),
            })
            reader:open()
            reader:paintTo(makeMockBlitbuffer(1600, 1200, "dual_paint"), 0, 0)

            local layout = reader._last_paint_layout
            assert.are.equal("dual", layout.kind)
            assert.is_table(layout.left)
            assert.is_table(layout.right)
            local expected_left_page = (reading_mode == "rtl") and 2 or 1
            local expected_right_page = (reading_mode == "rtl") and 1 or 2

            -- 1. Long-press on LEFT page half -> exact left page zoomed & /raw fetched!
            local lx = layout.left.x + math.floor(layout.left.w * 0.5)
            local ly = layout.left.y + 250
            assert.is_true(reader:onHoldReader({ pos = { x = lx, y = ly } }))
            assert.is_true(reader:isQuadrantZoomActive())
            assert.are.equal(expected_left_page, reader._zoom_item.page)
            assert.is_truthy(reader._zoom_parent_bb.page_tag:find("_P" .. tostring(expected_left_page), 1, true))
            assert.are.equal(expected_left_page, raw_pages_fetched[1])
            assert.is_truthy(crop_tags[1]:find("_P" .. tostring(expected_left_page), 1, true))

            -- 2. Exit zoom clears _zoom_item; repaint & long-press on RIGHT page half -> exact right page!
            reader:exitQuadrantZoom()
            assert.is_nil(reader._zoom_item)
            reader:paintTo(makeMockBlitbuffer(1600, 1200, "dual_paint_2"), 0, 0)

            local rx = layout.right.x + math.floor(layout.right.w * 0.5)
            local ry = layout.right.y + 250
            assert.is_true(reader:onHoldReader({ pos = { x = rx, y = ry } }))
            assert.is_true(reader:isQuadrantZoomActive())
            assert.are.equal(expected_right_page, reader._zoom_item.page)
            assert.is_truthy(reader._zoom_parent_bb.page_tag:find("_P" .. tostring(expected_right_page), 1, true))
            assert.are.equal(expected_right_page, raw_pages_fetched[2])
            assert.is_truthy(crop_tags[2]:find("_P" .. tostring(expected_right_page), 1, true))

            -- 3. enterQuadrantZoom(1) + upgradeZoomToRaw() uses items[1] (page 1), NOT slot.progress_page (page 2)!
            reader:exitQuadrantZoom()
            assert.is_true(reader:enterQuadrantZoom(1))
            assert.are.equal(1, reader._zoom_item.page)
            assert.is_true(reader:upgradeZoomToRaw())
            assert.are.equal(1, raw_pages_fetched[3])
            assert.is_truthy(crop_tags[3]:find("_P1", 1, true))

            -- 4. Long-press outside both halves (top margin y=10) -> falls back to long-press menu!
            reader:exitQuadrantZoom()
            reader:paintTo(makeMockBlitbuffer(1600, 1200, "dual_paint_3"), 0, 0)
            assert.is_true(reader:onHoldReader({ pos = { x = 800, y = 10 } }))
            assert.is_false(reader:isQuadrantZoomActive())
            assert.is_not_nil(reader.chrome.active_long_press_menu)
            reader.chrome.active_long_press_menu:close()

            reader:onCloseWidget()
        end

        runDualModeCase("rtl")
        runDualModeCase("ltr")
    end)
end)
