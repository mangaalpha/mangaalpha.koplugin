--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Comprehensive unit & FFI integration tests for Wave K-3 Track 1:
- reader/image_pipeline.lua (magic-byte sniffing, header-only dimension probing,
  AT-03 byte-budget planner, 256-byte LUT levels/invert with hue-preserving
  color e-ink scaling, 96x96 coarse-grid auto-crop, applied_ops short-circuiting,
  strict pipeline order, Blitbuffer zero-leak cleanup, /raw decodeRegionCrop,
  and real KOReader FFI libturbojpeg/libpng16/libleptonica/libwebp/MuPDF decode)
- reader/quadrant_zoom.lua (AT-09 12% overlap band, RTL/LTR quadrant order,
  zero-copy Blitbuffer:viewport lifecycle without freeing parent_bb, pan/zoom
  bounds clamping, /raw HD region upgrade, and zero-leak close)
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local ImagePipeline = require("reader.image_pipeline")
local QuadrantZoom = require("reader.quadrant_zoom")

-- ============================================================================
-- Binary Header Fixture Builders (Zero External Dependencies)
-- ============================================================================

local function u16be(n)
    return string.char(math.floor(n / 256) % 256, n % 256)
end

local function u32be(n)
    return string.char(
        math.floor(n / 16777216) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256,
        n % 256
    )
end

local function u16le(n)
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function u24le(n)
    return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256)
end

local function u32le(n)
    return string.char(
        n % 256,
        math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 16777216) % 256
    )
end

local function makeJpegHeader(w, h, sof_marker)
    local app0 = "\255\224" .. u16be(16) .. "JFIF\0\1\1\0\0\1\0\1\0\0"
    local dqt_pad = "\255\255\255\219" .. u16be(6) .. "\0\1\2\3"
    local sof = "\255" .. string.char(sof_marker or 0xC0) .. u16be(11)
        .. "\8" .. u16be(h) .. u16be(w) .. "\1\1\17\0"
    return "\255\216" .. app0 .. dqt_pad .. sof .. "\255\217"
end

local function makePngHeader(w, h)
    local ihdr_data = u32be(w) .. u32be(h) .. "\8\2\0\0\0"
    return "\137PNG\r\n\026\n" .. u32be(13) .. "IHDR" .. ihdr_data .. "\0\0\0\0"
        .. u32be(0) .. "IEND\0\0\0\0"
end

local function makeWebpVP8Header(w, h)
    local payload = "\0\0\0" .. "\157\1\42" .. u16le(w) .. u16le(h)
    return "RIFF" .. u32le(12 + #payload) .. "WEBP" .. "VP8 " .. u32le(#payload) .. payload
end

local function makeWebpVP8LHeader(w, h)
    local wm1 = (w - 1) % 16384
    local hm1 = (h - 1) % 16384
    local bits = wm1 + hm1 * 16384
    local payload = "\47" .. u32le(bits)
    return "RIFF" .. u32le(12 + #payload) .. "WEBP" .. "VP8L" .. u32le(#payload) .. payload
end

local function makeWebpVP8XHeader(w, h)
    local payload = "\16\0\0\0" .. u24le(w - 1) .. u24le(h - 1)
    return "RIFF" .. u32le(12 + #payload) .. "WEBP" .. "VP8X" .. u32le(#payload) .. payload
end

local function makeGifHeader(w, h, ver)
    return (ver or "GIF89a") .. u16le(w) .. u16le(h) .. "\0\0\0\0"
end

local function i32le(n)
    local u = n < 0 and (n + 4294967296) or n
    return u32le(u)
end

local function makeBmpHeader(w, h, dib_size)
    local dsz = dib_size or 40
    if dsz == 12 then
        return "BM" .. u32le(26) .. u32le(0) .. u32le(26) .. u32le(12) .. u16le(w) .. u16le(h) .. u16le(1) .. u16le(24)
    end
    return "BM" .. u32le(54) .. u32le(0) .. u32le(54) .. u32le(dsz)
        .. i32le(w) .. i32le(h) .. u16le(1) .. u16le(24) .. string.rep("\0", 24)
end

local function makeTiffHeader(w, h, big_endian)
    local r16 = big_endian and u16be or u16le
    local r32 = big_endian and u32be or u32le
    local sig = big_endian and "MM\000\042" or "II\042\000"
    local e_w = r16(256) .. r16(4) .. r32(1) .. r32(w)
    local e_h = r16(257) .. r16(4) .. r32(1) .. r32(h)
    return sig .. r32(8) .. r16(2) .. e_w .. e_h .. r32(0)
end

-- ============================================================================
-- Synthetic Byte-Backed Mock Blitbuffer with Full Allocation/Leak Tracking
-- ============================================================================

local function makeBufferTracker()
    local tracker = {
        all = {},
        events = {},
    }

    function tracker.newBuffer(w, h, bpp, fill_val, opts)
        local o = type(opts) == "table" and opts or {}
        bpp = bpp or 1
        local stride = w * bpp
        local data = {}
        local total = stride * h
        local fill = fill_val or 0
        for idx = 1, total do
            data[idx] = fill
        end

        local bb = {
            w = w,
            h = h,
            bpp = bpp,
            stride = stride,
            is_color = (o.is_color ~= nil) and o.is_color or (bpp >= 3),
            bbtype = (bpp == 1) and "BB8" or ((bpp == 4) and "BBRGB32" or "BBRGB24"),
            allocated = (o.allocated ~= nil) and o.allocated or 1,
            data = data,
            free_count = 0,
            freed = false,
            scale_calls = 0,
            rotate_calls = 0,
            crop_calls = 0,
            viewport_calls = {},
        }

        function bb:getWidth() return self.w end
        function bb:getHeight() return self.h end
        function bb:getBytesPerPixel() return self.bpp end
        function bb:isRGB() return self.is_color end
        function bb:getType() return self.bbtype end
        function bb:getAllocated() return self.allocated end

        function bb:setGray(x, y, v)
            self.data[y * self.stride + x + 1] = v
        end
        function bb:getGray(x, y)
            return self.data[y * self.stride + x + 1]
        end
        function bb:setRGB(x, y, c0, c1, c2, c3)
            local off = y * self.stride + x * self.bpp + 1
            self.data[off] = c0
            self.data[off + 1] = c1
            self.data[off + 2] = c2
            if self.bpp == 4 and c3 ~= nil then
                self.data[off + 3] = c3
            end
        end
        function bb:getRGB(x, y)
            local off = y * self.stride + x * self.bpp + 1
            if self.bpp == 4 then
                return self.data[off], self.data[off + 1], self.data[off + 2], self.data[off + 3]
            end
            return self.data[off], self.data[off + 1], self.data[off + 2]
        end
        function bb:fillRect(rx, ry, rw, rh, v0, v1, v2)
            for y = ry, math.min(self.h - 1, ry + rh - 1) do
                for x = rx, math.min(self.w - 1, rx + rw - 1) do
                    if self.bpp == 1 then
                        self:setGray(x, y, v0)
                    else
                        self:setRGB(x, y, v0, v1 or v0, v2 or v0, 255)
                    end
                end
            end
        end

        function bb:newLike(nw, nh, nbpp, ncolor)
            return tracker.newBuffer(nw, nh, nbpp or self.bpp, 0, { is_color = ncolor })
        end

        function bb:viewport(x, y, vw, vh)
            self.viewport_calls[#self.viewport_calls + 1] = { x = x, y = y, w = vw, h = vh }
            local vp = {
                w = vw,
                h = vh,
                bpp = self.bpp,
                stride = self.stride,
                is_color = self.is_color,
                bbtype = self.bbtype,
                allocated = 0, -- Zero-copy viewport never owns backing allocation.
                parent = self,
                x = x,
                y = y,
                free_count = 0,
                freed = false,
            }
            function vp.getWidth(s) return s.w end
            function vp.getHeight(s) return s.h end
            function vp.getBytesPerPixel(s) return s.bpp end
            function vp.isRGB(s) return s.is_color end
            function vp.getType(s) return s.bbtype end
            function vp.getAllocated(s) return s.allocated end
            function vp.free(s)
                s.free_count = s.free_count + 1
                s.freed = true
            end
            tracker.all[#tracker.all + 1] = vp
            return vp
        end

        if o.spy_transforms then
            function bb:scale(nw, nh)
                self.scale_calls = self.scale_calls + 1
                tracker.events[#tracker.events + 1] = string.format("scale:%dx%d->%dx%d", self.w, self.h, nw, nh)
                return tracker.newBuffer(nw, nh, self.bpp, self.data[1] or 0, {
                    is_color = self.is_color,
                    spy_transforms = true,
                })
            end
            function bb:rotatedCopy(deg)
                self.rotate_calls = self.rotate_calls + 1
                tracker.events[#tracker.events + 1] = string.format("rotate:%d:%dx%d", deg, self.w, self.h)
                local rw = (deg == 90 or deg == 270) and self.h or self.w
                local rh = (deg == 90 or deg == 270) and self.w or self.h
                return tracker.newBuffer(rw, rh, self.bpp, self.data[1] or 0, {
                    is_color = self.is_color,
                    spy_transforms = true,
                })
            end
        end

        function bb:free()
            self.free_count = self.free_count + 1
            self.freed = true
        end

        tracker.all[#tracker.all + 1] = bb
        return bb
    end

    return tracker
end

-- ============================================================================
-- Test Suite: ImagePipeline
-- ============================================================================

describe("reader/image_pipeline.lua", function()
    describe("AT-03 constants & magic-byte header sniffing / probing", function()
        it("preserves locked AT-03 byte-budget constants", function()
            assert.are.equal(8388608, ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM)
            assert.are.equal(16777216, ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM)
            assert.are.equal(67108864, ImagePipeline.LOWMEM_WORK_MAX_BYTES)
        end)

        it("sniffs JPEG, PNG, WebP, GIF, and unknown strictly from leading magic bytes", function()
            assert.are.equal("jpeg", ImagePipeline.sniffFormat(makeJpegHeader(800, 1200)))
            assert.are.equal("png", ImagePipeline.sniffFormat(makePngHeader(800, 1200)))
            assert.are.equal("webp", ImagePipeline.sniffFormat(makeWebpVP8Header(800, 1200)))
            assert.are.equal("webp", ImagePipeline.sniffFormat(makeWebpVP8LHeader(800, 1200)))
            assert.are.equal("webp", ImagePipeline.sniffFormat(makeWebpVP8XHeader(800, 1200)))
            assert.are.equal("gif", ImagePipeline.sniffFormat(makeGifHeader(320, 240, "GIF87a")))
            assert.are.equal("gif", ImagePipeline.sniffFormat(makeGifHeader(320, 240, "GIF89a")))
            assert.are.equal("unknown", ImagePipeline.sniffFormat("not an image"))
            assert.are.equal("unknown", ImagePipeline.sniffFormat(""))
            assert.are.equal("unknown", ImagePipeline.sniffFormat(nil))
        end)

        it("probes dimensions without decoding pixels for JPEG SOF0/SOF2, PNG, WebP VP8/VP8L/VP8X, GIF", function()
            local w, h, fmt = ImagePipeline.probeDimensions(makeJpegHeader(1404, 1872, 0xC0))
            assert.are.equal(1404, w)
            assert.are.equal(1872, h)
            assert.are.equal("jpeg", fmt)

            w, h, fmt = ImagePipeline.probeDimensions(makeJpegHeader(2480, 1860, 0xC2))
            assert.are.equal(2480, w)
            assert.are.equal(1860, h)
            assert.are.equal("jpeg", fmt)

            w, h, fmt = ImagePipeline.probeDimensions(makePngHeader(1264, 1680))
            assert.are.equal(1264, w)
            assert.are.equal(1680, h)
            assert.are.equal("png", fmt)

            w, h, fmt = ImagePipeline.probeDimensions(makeWebpVP8Header(1600, 2400))
            assert.are.equal(1600, w)
            assert.are.equal(2400, h)
            assert.are.equal("webp", fmt)

            w, h, fmt = ImagePipeline.probeDimensions(makeWebpVP8LHeader(1201, 1799))
            assert.are.equal(1201, w)
            assert.are.equal(1799, h)
            assert.are.equal("webp", fmt)

            w, h, fmt = ImagePipeline.probeDimensions(makeWebpVP8XHeader(3000, 4500))
            assert.are.equal(3000, w)
            assert.are.equal(4500, h)
            assert.are.equal("webp", fmt)

            w, h, fmt = ImagePipeline.probeDimensions(makeGifHeader(640, 480, "GIF87a"))
            assert.are.equal(640, w)
            assert.are.equal(480, h)
            assert.are.equal("gif", fmt)
        end)

        it("routes decode by magic bytes even when request URL/hint pretends .jpg for WebP/PNG bytes", function()
            local tracker = makeBufferTracker()
            local routed = {}
            local webp_bytes = makeWebpVP8LHeader(600, 800)
            local png_bytes = makePngHeader(500, 700)

            local decoders = {
                jpeg = function() error("must NEVER route WebP/PNG bytes to jpeg decoder") end,
                webp = function(unused_b, unused_o, fmt)
                    routed[#routed + 1] = fmt
                    return tracker.newBuffer(600, 800, 1, 200), { orig_w = 600, orig_h = 800, decoder = "mock-webp" }
                end,
                png = function(unused_b, unused_o, fmt)
                    routed[#routed + 1] = fmt
                    return tracker.newBuffer(500, 700, 1, 200), { orig_w = 500, orig_h = 700, decoder = "mock-png" }
                end,
            }

            local bb1, meta1 = ImagePipeline.decodeAndTransform(webp_bytes, {
                url_hint = "/opds/v1.2/books/1/pages/1?convert=jpeg",
                want_color = false,
                _decoders = decoders,
            })
            assert.is_not_nil(bb1)
            assert.are.equal("webp", meta1.format)
            bb1:free()

            local bb2, meta2 = ImagePipeline.decodeAndTransform(png_bytes, {
                url_hint = "/opds/v1.2/books/1/pages/2?convert=jpeg",
                want_color = false,
                _decoders = decoders,
            })
            assert.is_not_nil(bb2)
            assert.are.equal("png", meta2.format)
            bb2:free()

            assert.are.same({ "webp", "png" }, routed)
        end)
    end)

    describe("computeBudgetedTarget (512MB vs 1GB+ mono/color + narrow strip floor)", function()
        it("enforces 8 MiB low-RAM and 16 MiB high-RAM budgets for mono and color e-ink screens", function()
            -- 3000x4000 mono = 12M bytes -> exceeds 8 MiB low-RAM, fits 16 MiB high-RAM
            local dw_lo, dh_lo, low_lo, est_lo = ImagePipeline.computeBudgetedTarget(3000, 4000, 1, false)
            assert.are.equal(12000000, est_lo)
            assert.is_true(low_lo)
            assert.is_true(dw_lo * dh_lo * 1 <= ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM)

            local dw_hi, dh_hi, low_hi = ImagePipeline.computeBudgetedTarget(3000, 4000, 1, true)
            assert.is_false(low_hi)
            assert.are.equal(3000, dw_hi)
            assert.are.equal(4000, dh_hi)

            -- Color e-ink (bpp = 3): 2400x2400x3 = 17.28M > 16 MiB -> MUST shrink even on high-RAM!
            local cdw, cdh, clow, cest = ImagePipeline.computeBudgetedTarget(2400, 2400, 3, true)
            assert.are.equal(17280000, cest)
            assert.is_true(clow)
            assert.is_true(cdw * cdh * 3 <= ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM)
            assert.is_true(cdw < 2400 and cdh < 2400)

            -- Color e-ink (bpp = 4) on 512MB low-RAM: 2000x2000x4 = 16M > 8 MiB
            local c4w, c4h, c4low = ImagePipeline.computeBudgetedTarget(2000, 2000, 4, false)
            assert.is_true(c4low)
            assert.is_true(c4w * c4h * 4 <= ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM)

            -- 64 MiB workspace cap: 4500x4500 mono (20.25M) has 4bpp work = 81M > 64 MiB
            local ww, wh, wlow = ImagePipeline.computeBudgetedTarget(4500, 4500, 1, true)
            assert.is_true(wlow)
            assert.is_true(ww * wh * 4 <= ImagePipeline.LOWMEM_WORK_MAX_BYTES)
        end)

        it("respects max_w/max_h bounds and protects extreme narrow tall strips from collapsing to 0px", function()
            local dw, dh = ImagePipeline.computeBudgetedTarget(2000, 3000, 1, true, 600, 800)
            assert.is_true(dw <= 600 and dh <= 800)
            assert.are.equal(533, dw)
            assert.are.equal(800, dh)

            -- Extreme tall strip: 10 x 1,000,000 (10M > 8MiB) fitted into 800x800 would scale width < 1 -> floor >= 1px
            local sw, sh, slow = ImagePipeline.computeBudgetedTarget(10, 1000000, 1, false, 800, 800)
            assert.is_true(sw >= 1 and sh >= 1)
            assert.is_true(sw <= 800 and sh <= 800)
            assert.is_true(slow)

            -- Extreme tall strip without max_w/max_h exceeding pixel budget: 2 x 50,000,000
            local tw, th, tlow = ImagePipeline.computeBudgetedTarget(2, 50000000, 1, false)
            assert.is_true(tlow)
            assert.is_true(tw >= 1 and th >= 1)
            assert.is_true(tw * th <= ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM)
        end)
    end)

    describe("256-byte LUT levels/invert & color e-ink hue preservation", function()
        it("builds identity, clean_contrast (12/88/46), and inverted LUTs monotonically", function()
            local orig = ImagePipeline.buildLevelsLut(ImagePipeline.PRESETS.original)
            for idx = 0, 255 do
                assert.are.equal(idx, orig[idx])
            end

            local clean = ImagePipeline.buildLevelsLut(ImagePipeline.PRESETS.clean_contrast)
            assert.are.equal(0, clean[0])
            assert.are.equal(0, clean[30]) -- 30/255 = 11.76% <= 12%
            assert.are.equal(255, clean[225]) -- 225/255 = 88.24% >= 88%
            assert.are.equal(255, clean[255])
            assert.is_true(clean[128] < 128 and clean[128] > 100) -- center=46 crisps midtone ink
            for idx = 1, 255 do
                assert.is_true(clean[idx] >= clean[idx - 1])
            end

            local inv = ImagePipeline.buildLevelsLut({
                level_enabled = true,
                level_black = 12,
                level_white = 88,
                level_center = 46,
                invert = true,
            })
            assert.are.equal(255, inv[0])
            assert.are.equal(0, inv[255])
            assert.are.equal(255 - clean[128], inv[128])
        end)

        it("applies LUT in-place on grayscale BB8 buffers", function()
            local tracker = makeBufferTracker()
            local bb = tracker.newBuffer(4, 1, 1, 0)
            bb:setGray(0, 0, 20)
            bb:setGray(1, 0, 128)
            bb:setGray(2, 0, 230)
            bb:setGray(3, 0, 255)

            local lut = ImagePipeline.buildLevelsLut(ImagePipeline.PRESETS.clean_contrast)
            ImagePipeline.applyLutInPlace(bb, lut, { want_color = false })

            assert.are.equal(0, bb:getGray(0, 0))
            assert.are.equal(lut[128], bb:getGray(1, 0))
            assert.are.equal(255, bb:getGray(2, 0))
            assert.are.equal(255, bb:getGray(3, 0))
            assert.are.equal(1, #tracker.all) -- zero heap Blitbuffer allocations
        end)

        it("preserves exact RGB/BGR hue ratios via luminance scaling on color e-ink (no color shift)", function()
            local tracker = makeBufferTracker()
            local lut = ImagePipeline.buildLevelsLut(ImagePipeline.PRESETS.clean_contrast)

            -- Test warm orange (180, 90, 45) ratio 4:2:1, sky blue (60, 150, 210), and near-white paper (235, 232, 228)
            local bb_rgb = tracker.newBuffer(4, 1, 3, 0, { is_color = true })
            bb_rgb:setRGB(0, 0, 180, 90, 45)
            bb_rgb:setRGB(1, 0, 60, 150, 210)
            bb_rgb:setRGB(2, 0, 235, 232, 228)
            bb_rgb:setRGB(3, 0, 0, 0, 0)

            -- Same pixels stored in BGR order
            local bb_bgr = tracker.newBuffer(4, 1, 3, 0, { is_color = true })
            bb_bgr:setRGB(0, 0, 45, 90, 180)
            bb_bgr:setRGB(1, 0, 210, 150, 60)
            bb_bgr:setRGB(2, 0, 228, 232, 235)
            bb_bgr:setRGB(3, 0, 0, 0, 0)

            ImagePipeline.applyLutInPlace(bb_rgb, lut, { want_color = true, has_bgr = false })
            ImagePipeline.applyLutInPlace(bb_bgr, lut, { want_color = true, has_bgr = true })

            -- Pixel 0: (180, 90, 45), Y = floor((77*180+150*90+29*45)/256) = 111
            local r0, g0, b0 = bb_rgb:getRGB(0, 0)
            assert.is_true(r0 > 0 and g0 > 0 and b0 > 0)
            local ratio_rg = r0 / g0
            local ratio_gb = g0 / b0
            assert.is_true(math.abs(ratio_rg - 2.0) < 0.05) -- preserved 180:90 = 2.0 (naive per-channel would distort!)
            assert.is_true(math.abs(ratio_gb - 2.0) < 0.05) -- preserved 90:45 = 2.0

            -- BGR output MUST match RGB channel values in reversed byte order!
            local b0_bgr, g0_bgr, r0_bgr = bb_bgr:getRGB(0, 0)
            assert.are.equal(r0, r0_bgr)
            assert.are.equal(g0, g0_bgr)
            assert.are.equal(b0, b0_bgr)

            -- Pixel 1: sky blue (60, 150, 210) maintains G/R = 2.5 and B/R = 3.5
            local r1, g1, b1 = bb_rgb:getRGB(1, 0)
            assert.is_true(math.abs((g1 / r1) - 2.5) < 0.08)
            assert.is_true(math.abs((b1 / r1) - 3.5) < 0.08)
            local b1_bgr, g1_bgr, r1_bgr = bb_bgr:getRGB(1, 0)
            assert.are.equal(r1, r1_bgr)
            assert.are.equal(g1, g1_bgr)
            assert.are.equal(b1, b1_bgr)

            -- Pixel 2: off-white paper (235, 232, 228) has Y=232 >= 225 -> brightens cleanly toward white
            local r2, g2, b2 = bb_rgb:getRGB(2, 0)
            assert.is_true(r2 >= 250 and g2 >= 250 and b2 >= 245)

            -- Test Y == 0 with lut[0] > 0 maps to neutral gray (Y', Y', Y')
            local lift_lut = {}
            for idx = 0, 255 do
                lift_lut[idx] = math.min(255, idx + 40)
            end
            local bb_zero = tracker.newBuffer(1, 1, 4, 0, { is_color = true })
            bb_zero:setRGB(0, 0, 0, 0, 0, 200)
            ImagePipeline.applyLutInPlace(bb_zero, lift_lut, { want_color = true })
            local zr, zg, zb, za = bb_zero:getRGB(0, 0)
            assert.are.equal(40, zr)
            assert.are.equal(40, zg)
            assert.are.equal(40, zb)
            assert.are.equal(200, za) -- RGB32 alpha preserved

            -- Test fused invert = true on color e-ink: pure black -> white, pure white -> black
            local inv_lut = ImagePipeline.buildLevelsLut({
                level_enabled = true,
                level_black = 12,
                level_white = 88,
                level_center = 46,
                invert = true,
            })
            local bb_inv = tracker.newBuffer(2, 1, 3, 0, { is_color = true })
            bb_inv:setRGB(0, 0, 0, 0, 0)
            bb_inv:setRGB(1, 0, 255, 255, 255)
            ImagePipeline.applyLutInPlace(bb_inv, inv_lut, { want_color = true })
            local ir0, ig0, ib0 = bb_inv:getRGB(0, 0)
            local ir1, ig1, ib1 = bb_inv:getRGB(1, 0)
            assert.are.equal(255, ir0)
            assert.are.equal(255, ig0)
            assert.are.equal(255, ib0)
            assert.are.equal(0, ir1)
            assert.are.equal(0, ig1)
            assert.are.equal(0, ib1)
        end)
    end)

    describe("96x96 coarse-grid detectAutoCropRect", function()
        it("trims white margins while retaining safety margin around content", function()
            local tracker = makeBufferTracker()
            local bb = tracker.newBuffer(400, 600, 1, 252) -- off-white paper >= 242
            bb:fillRect(60, 90, 280, 420, 20) -- centered dark manga panel

            local rect = ImagePipeline.detectAutoCropRect(bb)
            assert.is_true(rect.x > 30 and rect.x <= 60)
            assert.is_true(rect.y > 50 and rect.y <= 90)
            assert.is_true(rect.x + rect.w >= 340 and rect.x + rect.w < 370)
            assert.is_true(rect.y + rect.h >= 510 and rect.y + rect.h < 550)
        end)

        it("falls back to full page on pure white or tiny stray-speck pages", function()
            local tracker = makeBufferTracker()
            local blank = tracker.newBuffer(300, 400, 1, 255)
            assert.are.same({ x = 0, y = 0, w = 300, h = 400 }, ImagePipeline.detectAutoCropRect(blank))

            local speck = tracker.newBuffer(300, 400, 1, 255)
            speck:setGray(150, 200, 0)
            assert.are.same({ x = 0, y = 0, w = 300, h = 400 }, ImagePipeline.detectAutoCropRect(speck))
        end)
    end)

    describe("decodeAndTransform: applied_ops short-circuiting, strict step order & zero leaks", function()
        it("strictly skips all scaling (1:1 preservation) when applied_ops.fitted or applied_ops.dithered is true", function()
            for idx, ops in ipairs({ { fitted = true }, { dithered = true } }) do
                local tracker = makeBufferTracker()
                local captured_dec_opts = nil
                local src_bb = nil
                local jpeg_bytes = makeJpegHeader(800, 1000)

                local bb, meta, err = ImagePipeline.decodeAndTransform(jpeg_bytes, {
                    max_w = 400,
                    max_h = 500,
                    want_color = false,
                    applied_ops = ops,
                    _decoders = {
                        jpeg = function(unused_b, d_opts)
                            captured_dec_opts = d_opts
                            src_bb = tracker.newBuffer(800, 1000, 1, 180, { spy_transforms = true })
                            return src_bb, { orig_w = 800, orig_h = 1000, decoder = "mock-jpeg" }
                        end,
                    },
                })
                assert.is_nil(err, "case " .. tostring(idx))
                assert.is_not_nil(bb)
                assert.is_true(meta.skipped_ops.fit)
                assert.is_true(captured_dec_opts.skip_scale)
                assert.is_nil(captured_dec_opts.max_w)
                assert.is_nil(captured_dec_opts.max_h)
                assert.are.equal(800, bb:getWidth())
                assert.are.equal(1000, bb:getHeight())
                assert.are.equal(0, src_bb.scale_calls)
                bb:free()
            end
        end)

        it("skips auto_crop when applied_ops.cropped or rotate_deg ~= 0, and skips LUT when applied_ops.filtered", function()
            local tracker = makeBufferTracker()
            local jpeg_bytes = makeJpegHeader(200, 300)

            -- 1) applied_ops.cropped + applied_ops.filtered
            local bb1, meta1 = ImagePipeline.decodeAndTransform(jpeg_bytes, {
                want_color = false,
                auto_crop = true,
                levels = "clean_contrast",
                applied_ops = { cropped = true, filtered = true },
                _decoders = {
                    jpeg = function()
                        local b = tracker.newBuffer(200, 300, 1, 250)
                        b:fillRect(50, 60, 100, 180, 128)
                        return b, { orig_w = 200, orig_h = 300 }
                    end,
                },
            })
            assert.is_true(meta1.skipped_ops.crop)
            assert.is_true(meta1.skipped_ops.filter)
            assert.are.equal(200, bb1:getWidth())
            assert.are.equal(300, bb1:getHeight())
            assert.are.equal(128, bb1:getGray(100, 120)) -- LUT skipped; mid-gray untouched
            bb1:free()

            -- 2) rotate_deg = 90 skips auto_crop
            local bb2, meta2 = ImagePipeline.decodeAndTransform(jpeg_bytes, {
                want_color = false,
                auto_crop = true,
                rotate_deg = 90,
                _decoders = {
                    jpeg = function()
                        local b = tracker.newBuffer(200, 300, 1, 255)
                        b:fillRect(50, 60, 100, 180, 30)
                        return b, { orig_w = 200, orig_h = 300 }
                    end,
                },
            })
            assert.is_true(meta2.skipped_ops.crop)
            assert.are.equal(300, bb2:getWidth()) -- rotated 90 without cropping
            assert.are.equal(200, bb2:getHeight())
            bb2:free()
        end)

        it("runs auto_crop BEFORE LUT/invert, preserves orig_aspect, scales BEFORE rotate, and frees all intermediates", function()
            local tracker = makeBufferTracker()
            local jpeg_bytes = makeJpegHeader(400, 200)

            -- White-bordered 400x200 spread; half_rect right half [200..400) has centered dark panel + invert=true
            local bb_inv, meta_inv = ImagePipeline.decodeAndTransform(jpeg_bytes, {
                want_color = false,
                half_rect = { x = 200, y = 0, w = 200, h = 200 },
                auto_crop = true,
                levels = { level_enabled = true, level_black = 12, level_white = 88, level_center = 50, invert = true },
                _decoders = {
                    jpeg = function()
                        -- Deliver RGB24 so step 2 grayscale conversion ALSO runs and frees the RGB buffer!
                        local b = tracker.newBuffer(400, 200, 3, 255, { is_color = true })
                        b:fillRect(240, 40, 120, 120, 10, 10, 10)
                        return b, { orig_w = 400, orig_h = 200 }
                    end,
                },
            })

            -- orig_aspect MUST reflect uncropped 400/200 = 2.0 (spread detection)
            assert.are.equal(400, meta_inv.orig_w)
            assert.are.equal(200, meta_inv.orig_h)
            assert.are.equal(2.0, meta_inv.orig_aspect)
            -- Auto-crop MUST have run BEFORE invert (otherwise inverted white border -> black would not crop!)
            assert.is_true(bb_inv:getWidth() < 170 and bb_inv:getHeight() < 170)
            -- Center pixel was dark ink (10) -> levels clips to 0 -> invert flips to 255 (white on black)
            local cx = math.floor(bb_inv:getWidth() / 2)
            local cy = math.floor(bb_inv:getHeight() / 2)
            assert.are.equal(255, bb_inv:getGray(cx, cy))

            -- Zero-leak check: every intermediate buffer except final bb_inv MUST have free_count == 1!
            for idx = 1, #tracker.all do
                local item = tracker.all[idx]
                if item == bb_inv then
                    assert.are.equal(0, item.free_count)
                else
                    assert.are.equal(1, item.free_count)
                end
            end
            bb_inv:free()

            -- Verify Scale strictly BEFORE Rotate ordering + pre-rotation box swap
            local tracker2 = makeBufferTracker()
            local bb_rot, meta_rot = ImagePipeline.decodeAndTransform(makeJpegHeader(1600, 1200), {
                want_color = false,
                max_w = 600,
                max_h = 800,
                rotate_deg = 90,
                _decoders = {
                    jpeg = function()
                        return tracker2.newBuffer(1600, 1200, 1, 100, { spy_transforms = true }), {
                            orig_w = 1600,
                            orig_h = 1200,
                        }
                    end,
                },
            })
            assert.are.same({ "scale:1600x1200->800x600", "rotate:90:800x600" }, tracker2.events)
            assert.are.equal(600, bb_rot:getWidth())
            assert.are.equal(800, bb_rot:getHeight())
            assert.are.equal(90, meta_rot.rotate_deg)
            for idx = 1, #tracker2.all do
                local item = tracker2.all[idx]
                if item == bb_rot then
                    assert.are.equal(0, item.free_count)
                else
                    assert.are.equal(1, item.free_count)
                end
            end
            bb_rot:free()
        end)

        it("invokes Device:hasColorScreen() / Device:hasBGRFrameBuffer() with self and honors explicit false overrides", function()
            local tracker = makeBufferTracker()
            local color_self_ok = false
            local bgr_self_ok = false
            local fake_device = {}
            function fake_device:hasColorScreen()
                color_self_ok = (self == fake_device)
                return true
            end
            function fake_device:hasBGRFrameBuffer()
                bgr_self_ok = (self == fake_device)
                return true
            end

            local captured = nil
            local bb1 = ImagePipeline.decodeAndTransform(makePngHeader(100, 100), {
                _device = fake_device,
                _decoders = {
                    png = function(unused_b, d_opts)
                        captured = d_opts
                        return tracker.newBuffer(100, 100, 3, 120, { is_color = true }), { orig_w = 100, orig_h = 100 }
                    end,
                },
            })
            assert.is_true(color_self_ok)
            assert.is_true(bgr_self_ok)
            assert.is_true(captured.want_color)
            assert.is_true(captured.has_bgr)
            bb1:free()

            -- Explicit false MUST override device=true (guards against Lua `and/or` false ternary trap)
            local bb2, meta2 = ImagePipeline.decodeAndTransform(makePngHeader(100, 100), {
                _device = fake_device,
                want_color = false,
                has_bgr = false,
                _decoders = {
                    png = function(unused_b, d_opts)
                        captured = d_opts
                        return tracker.newBuffer(100, 100, 1, 120), { orig_w = 100, orig_h = 100 }
                    end,
                },
            })
            assert.is_false(captured.want_color)
            assert.is_false(captured.has_bgr)
            assert.is_false(meta2.want_color)
            assert.is_false(meta2.has_bgr)
            bb2:free()
        end)

        it("forwards clamped region straight to decoder in decodeRegionCrop without full-image decode", function()
            local tracker = makeBufferTracker()
            local got_region = nil
            local bb, meta, err = ImagePipeline.decodeRegionCrop(makeJpegHeader(2000, 3000), {
                x = 1200,
                y = 2200,
                w = 1000, -- extends past 2000 -> must clamp to 800
                h = 900, -- extends past 3000 -> must clamp to 800
            }, {
                want_color = false,
                _decoders = {
                    jpeg = function(unused_b, d_opts)
                        got_region = d_opts.region
                        return tracker.newBuffer(d_opts.region.w, d_opts.region.h, 1, 140), {
                            orig_w = 2000,
                            orig_h = 3000,
                            used_lowmem = true,
                        }
                    end,
                },
            })
            assert.is_nil(err)
            assert.are.same({ x = 1200, y = 2200, w = 800, h = 800 }, got_region)
            assert.are.same({ x = 1200, y = 2200, w = 800, h = 800 }, meta.region)
            assert.are.equal(800, bb:getWidth())
            assert.are.equal(800, bb:getHeight())
            bb:free()
        end)

        it("frees decoded Blitbuffer on transform error paths (zero leak; INVARIANT §1.1)", function()
            local tracker = makeBufferTracker()
            local leaked_candidate = nil
            local bb, meta, err = ImagePipeline.decodeAndTransform(makeJpegHeader(600, 800), {
                want_color = false,
                max_w = 300,
                max_h = 400,
                _decoders = {
                    jpeg = function()
                        local b = tracker.newBuffer(600, 800, 1, 100)
                        function b.scale()
                            error("simulated scale failure")
                        end
                        leaked_candidate = b
                        return b, { orig_w = 600, orig_h = 800 }
                    end,
                },
            })
            assert.is_nil(bb)
            assert.is_nil(meta)
            assert.is_truthy(tostring(err):find("simulated scale failure", 1, true))
            assert.are.equal(1, leaked_candidate.free_count)
        end)

        it("safely rejects truncated and corrupted-CRC/IDAT PNGs with nil, nil, err without SIGABRT", function()
            local ok_bit, bit = pcall(require, "bit")
            local crc_table = {}
            for i = 0, 255 do
                local c = i
                for _b = 1, 8 do
                    if c % 2 == 1 then
                        c = ok_bit and bit.bxor(bit.rshift(c, 1), 0xEDB88320) or math.floor(c / 2)
                        if c < 0 then c = c + 4294967296 end
                    else
                        c = math.floor(c / 2)
                    end
                end
                crc_table[i] = c
            end
            local function makePngChunk(ctype, data)
                local payload = ctype .. data
                local crc = 0xFFFFFFFF
                if ok_bit then
                    for i = 1, #payload do
                        crc = bit.bxor(bit.rshift(crc, 8), crc_table[bit.band(bit.bxor(crc, payload:byte(i)), 0xFF)])
                    end
                    crc = bit.bxor(crc, 0xFFFFFFFF)
                    if crc < 0 then crc = crc + 4294967296 end
                end
                return u32be(#data) .. payload .. u32be(crc)
            end

            local ihdr_data = u32be(16) .. u32be(16) .. "\8\2\0\0\0"
            local valid_ihdr = makePngChunk("IHDR", ihdr_data)
            local bad_zlib_idat = makePngChunk("IDAT", "\120\156\255\255\255\255\255\255\255\255")
            local valid_iend = makePngChunk("IEND", "")
            local bad_zlib_png = "\137PNG\r\n\026\n" .. valid_ihdr .. bad_zlib_idat .. valid_iend

            -- 1) Truncated PNG (cut off mid-IDAT before IEND)
            local trunc_png = bad_zlib_png:sub(1, 42)
            local bb1, m1, e1 = ImagePipeline.decodeAndTransform(trunc_png, { want_color = false })
            assert.is_nil(bb1)
            assert.is_nil(m1)
            assert.is_string(e1)
            assert.is_true(#e1 > 0)

            -- 2) Corrupted IHDR CRC PNG
            local bad_ihdr_crc = "\137PNG\r\n\026\n" .. u32be(13) .. "IHDR" .. ihdr_data .. "\0\0\0\0"
                .. bad_zlib_idat .. valid_iend
            local bb2, m2, e2 = ImagePipeline.decodeAndTransform(bad_ihdr_crc, { want_color = false })
            assert.is_nil(bb2)
            assert.is_nil(m2)
            assert.is_string(e2)
            assert.is_truthy(e2:find("CRC", 1, true))

            -- 3) Corrupted IDAT payload / CRC mismatch PNG
            local corrupted_idat_chunk = bad_zlib_idat:sub(1, 10) .. "\0\0\0\0" .. bad_zlib_idat:sub(15)
            local bad_idat_crc = "\137PNG\r\n\026\n" .. valid_ihdr .. corrupted_idat_chunk .. valid_iend
            local bb3, m3, e3 = ImagePipeline.decodeAndTransform(bad_idat_crc, { want_color = false })
            assert.is_nil(bb3)
            assert.is_nil(m3)
            assert.is_string(e3)
            assert.is_truthy(e3:find("CRC", 1, true))

            -- 4) Valid CRC over corrupted zlib stream inside IDAT (must never SIGABRT!)
            local bb4, m4, e4 = ImagePipeline.decodeAndTransform(bad_zlib_png, { want_color = false })
            assert.is_nil(bb4)
            assert.is_nil(m4)
            assert.is_string(e4)
            assert.is_true(#e4 > 0)

            -- 5) Missing IDAT chunk (IHDR + IEND only)
            local no_idat_png = "\137PNG\r\n\026\n" .. valid_ihdr .. valid_iend
            local ok_v, verr = ImagePipeline.validatePngIntegrity(no_idat_png)
            assert.is_false(ok_v)
            assert.is_truthy(tostring(verr):find("IDAT", 1, true))
        end)

        it("supports non-destructive scaleBlitbufferCopy without freeing source buffer", function()
            local tracker = makeBufferTracker()
            local src = tracker.newBuffer(100, 150, 1, 128)
            local scaled = ImagePipeline.scaleBlitbufferCopy(src, 200, 300)
            assert.is_not_nil(scaled)
            assert.are.equal(200, scaled:getWidth())
            assert.are.equal(300, scaled:getHeight())
            assert.are.equal(0, src.free_count)
            scaled:free()
            assert.are.equal(1, scaled.free_count)
            src:free()
        end)
    end)

    describe("Step 6 computeDisplayTarget upscaling & Decision 1B conservative auto-crop", function()
        it("allows scale > 1.0 in computeDisplayTarget across scale_types while enforcing AT-03 byte budgets", function()
            -- Step 1 computeBudgetedTarget MUST remain scale <= 1.0 (never upscales small inputs).
            local b_w, b_h = ImagePipeline.computeBudgetedTarget(600, 800, 1, false, 1404, 1872)
            assert.are.equal(600, b_w)
            assert.are.equal(800, b_h)

            -- fit_screen / smart_fit / default: upscales small 600x800 page proportionally to fill 1404x1872.
            local dw, dh, sc = ImagePipeline.computeDisplayTarget(600, 800, 1, false, 1404, 1872, "fit_screen")
            assert.are.equal(1404, dw)
            assert.are.equal(1872, dh)
            assert.is_true(sc > 2.3 and sc < 2.35)

            local sw, sh, ssc = ImagePipeline.computeDisplayTarget(600, 800, 1, false, 1404, 1872, "smart_fit")
            assert.are.equal(1404, sw)
            assert.are.equal(1872, sh)
            assert.is_true(ssc > 2.3)

            -- fit_width: matches viewport width even when height exceeds viewport height.
            local fw, fh, fsc = ImagePipeline.computeDisplayTarget(600, 1200, 1, false, 1404, 1872, "fit_width")
            assert.are.equal(1404, fw)
            assert.are.equal(2808, fh)
            assert.is_true(fsc > 2.3)

            -- fit_height: matches viewport height even when width exceeds viewport width.
            local hw, hh, hsc = ImagePipeline.computeDisplayTarget(1000, 500, 1, false, 1404, 1872, "fit_height")
            assert.are.equal(3744, hw)
            assert.are.equal(1872, hh)
            assert.is_true(hsc > 3.7)

            -- original: keeps 1:1 dimensions when within budget.
            local ow, oh, osc = ImagePipeline.computeDisplayTarget(600, 800, 1, false, 1404, 1872, "original")
            assert.are.equal(600, ow)
            assert.are.equal(800, oh)
            assert.are.equal(1.0, osc)

            -- Low-RAM color (bpp=3) hard cap: 3744x1872x3 = 21M > 8 MiB -> proportionally clamped!
            local cw_lo, ch_lo = ImagePipeline.computeDisplayTarget(1000, 500, 3, false, 1404, 1872, "fit_height")
            assert.is_true(cw_lo * ch_lo * 3 <= ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM)
            assert.is_true(cw_lo * ch_lo * 4 <= ImagePipeline.LOWMEM_WORK_MAX_BYTES)
            assert.is_true(cw_lo < 3744 and ch_lo < 1872)

            -- High-RAM color (bpp=3) hard cap: 3000x3000x3 = 27M > 16 MiB -> clamped to <= 16 MiB!
            local cw_hi, ch_hi = ImagePipeline.computeDisplayTarget(1000, 1000, 3, true, 3000, 3000, "fit_screen")
            assert.is_true(cw_hi * ch_hi * 3 <= ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM)
            assert.is_true(cw_hi * ch_hi * 4 <= ImagePipeline.LOWMEM_WORK_MAX_BYTES)
            assert.is_true((cw_hi * ch_hi) > (cw_lo * ch_lo))
        end)

        it("upscales auto-cropped pages in Step 6 to fill viewport, records meta, and frees old bb", function()
            local tracker = makeBufferTracker()
            local jpeg_bytes = makeJpegHeader(600, 800)

            -- Page with wide white margins -> Step 4 crops to ~400x600 -> Step 6 upscales to fill 1200x1800!
            local bb, meta, err = ImagePipeline.decodeAndTransform(jpeg_bytes, {
                fit_max_w = 1200,
                fit_max_h = 1800,
                scale_type = "fit_screen",
                auto_crop = true,
                want_color = false,
                _decoders = {
                    jpeg = function()
                        local b = tracker.newBuffer(600, 800, 1, 255)
                        b:fillRect(100, 100, 400, 600, 20)
                        return b, { orig_w = 600, orig_h = 800, decoder = "mock-jpeg" }
                    end,
                },
            })
            assert.is_nil(err)
            assert.is_not_nil(bb)
            assert.is_true(meta.display_scaled)
            assert.are.equal(bb:getWidth(), meta.width)
            assert.are.equal(bb:getHeight(), meta.height)
            assert.are.equal(bb:getWidth(), meta.out_w)
            assert.are.equal(bb:getHeight(), meta.out_h)
            -- Cropped ~402x602 upscales to fill 1200x1800 viewport edge!
            assert.is_true(bb:getWidth() >= 1190 and bb:getWidth() <= 1200)
            assert.is_true(bb:getHeight() >= 1790 and bb:getHeight() <= 1800)

            -- Zero-leak check: every intermediate buffer was freed exactly once.
            for idx = 1, #tracker.all do
                local item = tracker.all[idx]
                if item == bb then
                    assert.are.equal(0, item.free_count)
                else
                    assert.are.equal(1, item.free_count)
                end
            end
            bb:free()

            -- scale_type="original" skips upscaling.
            local tracker_orig = makeBufferTracker()
            local bb_orig, meta_orig = ImagePipeline.decodeAndTransform(jpeg_bytes, {
                fit_max_w = 1200,
                fit_max_h = 1800,
                scale_type = "original",
                auto_crop = false,
                want_color = false,
                _decoders = {
                    jpeg = function()
                        return tracker_orig.newBuffer(600, 800, 1, 100), { orig_w = 600, orig_h = 800 }
                    end,
                },
            })
            assert.is_false(meta_orig.display_scaled)
            assert.are.equal(600, bb_orig:getWidth())
            assert.are.equal(800, bb_orig:getHeight())
            bb_orig:free()
        end)

        it("preserves 100% of small printed page numbers outside panels while hugging all 4 edges <= 4px", function()
            local tracker = makeBufferTracker()
            -- Simulate a 1200x1600 manga page with large white margins, a main panel,
            -- AND a small 8x12 printed page number well below the main panel!
            local bb = tracker.newBuffer(1200, 1600, 1, 255)
            -- Main panel: x in [120, 1079], y in [140, 1399]
            bb:fillRect(120, 140, 960, 1260, 30)
            -- Small printed page number outside panel: x in [596, 603], y in [1470, 1481]
            bb:fillRect(596, 1470, 8, 12, 15)

            local rect = ImagePipeline.detectAutoCropRect(bb)

            -- 1. Small printed page number MUST be 100% retained inside crop rect!
            assert.is_true(rect.x <= 596)
            assert.is_true(rect.x + rect.w >= 604)
            assert.is_true(rect.y <= 1470)
            assert.is_true(rect.y + rect.h >= 1482)

            -- 2. Main panel MUST be 100% retained inside crop rect!
            assert.is_true(rect.x <= 120)
            assert.is_true(rect.y <= 140)
            assert.is_true(rect.x + rect.w >= 1080)

            -- 3. All 4 borders MUST hug actual ink tightly to <= 4px (default margin_ratio=0.002)!
            local left_pad = 120 - rect.x
            local top_pad = 140 - rect.y
            local right_pad = (rect.x + rect.w) - 1080
            local bottom_pad = (rect.y + rect.h) - 1482
            assert.is_true(left_pad >= 0 and left_pad <= 4, "left_pad=" .. tostring(left_pad))
            assert.is_true(top_pad >= 0 and top_pad <= 4, "top_pad=" .. tostring(top_pad))
            assert.is_true(right_pad >= 0 and right_pad <= 4, "right_pad=" .. tostring(right_pad))
            assert.is_true(bottom_pad >= 0 and bottom_pad <= 4, "bottom_pad=" .. tostring(bottom_pad))

            -- 4. Explicit caller opts.margin_ratio is strictly respected (e.g. margin_ratio = 0 -> exact 0px).
            local zero_rect = ImagePipeline.detectAutoCropRect(bb, { margin_ratio = 0 })
            assert.are.equal(120, zero_rect.x)
            assert.are.equal(140, zero_rect.y)
            assert.are.equal(1080, zero_rect.x + zero_rect.w)
            assert.are.equal(1482, zero_rect.y + zero_rect.h)
            bb:free()
        end)
    end)

    describe("AT-03 64 MiB workspace cap & BMP/TIFF probing (zero fallback OOM)", function()
        it("probes BMP (32-bit positive, top-down negative, 12-byte core) and TIFF headers without allocation", function()
            local cases = {
                { makeBmpHeader(1200, 1800, 40), 1200, 1800, "bmp" },
                { makeBmpHeader(1600, -2400, 40), 1600, 2400, "bmp" },
                { makeBmpHeader(640, 480, 12), 640, 480, "bmp" },
                { makeBmpHeader(-100, 200, 40), nil, nil, "bmp" },
                { makeBmpHeader(100, -2147483648, 40), nil, nil, "bmp" },
                { makeTiffHeader(10000, 10000, false), 10000, 10000, "tiff" },
                { makeTiffHeader(4500, 5000, true), 4500, 5000, "tiff" },
            }
            for i = 1, #cases do
                local w, h, fmt = ImagePipeline.probeDimensions(cases[i][1])
                assert.are.equal(cases[i][2], w)
                assert.are.equal(cases[i][3], h)
                assert.are.equal(cases[i][4], fmt)
            end
        end)

        it("blocks oversized PNG, BMP, GIF, TIFF, WebP & JPEG before any ffi/jpeg, ffi/mupdf or ffi/webp fallback", function()
            local saved_mods = {}
            local keys = { "ffi/jpeg", "ffi/mupdf", "ffi/webp", "reader.image_pipeline", "reader/image_pipeline" }
            for i = 1, #keys do saved_mods[keys[i]] = package.loaded[keys[i]] end
            local jpeg_calls, mupdf_calls, webp_calls = 0, 0, 0
            package.loaded["ffi/jpeg"] = { openDocumentFromMem = function() jpeg_calls = jpeg_calls + 1; error("no fallback") end }
            package.loaded["ffi/mupdf"] = { renderImage = function() mupdf_calls = mupdf_calls + 1; error("no fallback") end }
            package.loaded["ffi/webp"] = { fromData = function() webp_calls = webp_calls + 1; error("no fallback") end }
            package.loaded["reader.image_pipeline"] = nil
            package.loaded["reader/image_pipeline"] = nil

            local ok_test, err_test = pcall(function()
                local FreshPipeline = require("reader.image_pipeline")
                local cases = {
                    { "10k PNG", makePngHeader(10000, 10000), {} },
                    { "10k BMP", makeBmpHeader(10000, 10000, 40), {} },
                    { "top-down 5k BMP", makeBmpHeader(5000, -5000, 40), {} },
                    { "5k GIF", makeGifHeader(5000, 5000, "GIF89a"), {} },
                    { "10k TIFF", makeTiffHeader(10000, 10000, false), {} },
                    { "10k WebP fitted", makeWebpVP8XHeader(10000, 10000), { applied_ops = { fitted = true } } },
                    { "40k JPEG", makeJpegHeader(40000, 40000), {} },
                    { "5k JPEG fitted", makeJpegHeader(5000, 5000), { applied_ops = { fitted = true } } },
                }
                for i = 1, #cases do
                    local bb, meta, err = FreshPipeline.decodeAndTransform(cases[i][2], cases[i][3])
                    assert.is_nil(bb, cases[i][1])
                    assert.is_nil(meta, cases[i][1])
                    assert.are.equal("image_exceeds_work_memory_cap", err, cases[i][1])
                end
                assert.are.equal(0, jpeg_calls)
                assert.are.equal(0, mupdf_calls)
                assert.are.equal(0, webp_calls)
            end)
            for i = 1, #keys do package.loaded[keys[i]] = saved_mods[keys[i]] end
            assert.is_true(ok_test, tostring(err_test))
        end)

        it("stops decodeJpegTurbo cap-overflow fallback, gates CMYK fallback by 64 MiB, and frees buffers on error", function()
            local ok_ffi, ffi_mod = pcall(require, "ffi")
            if not ok_ffi or not ffi_mod then return end
            local ImageDecoders = require("reader.image_decoders")
            local tracker = makeBufferTracker()
            local destroyed, decomp_rc = 0, 0
            local mock_w, mock_h, mock_cs = 5000, 5000, 0

            local fake_tj = {
                tj3Set = function() return 0 end,
                tj3DecompressHeader = function() return 0 end,
                tj3Get = function(_h, p) return (p == 5 and mock_w) or (p == 6 and mock_h) or (p == 8 and mock_cs) or 2 end,
                tj3Decompress8 = function() return decomp_rc end,
                tj3Destroy = function() destroyed = destroyed + 1 end,
            }
            local fake_bb_mod = {
                TYPE_BB8 = "BB8",
                TYPE_BBRGB24 = "BBRGB24",
                new = function(w, h, t)
                    local bpp = (t == "BBRGB24") and 3 or 1
                    local b = tracker.newBuffer(w, h, bpp, 0)
                    b._cdata_owner = ffi_mod.new("uint8_t[?]", math.max(1, w * h * bpp))
                    b.data = b._cdata_owner
                    return b
                end,
            }
            local host = {
                tj_checked = true, tj_lib = fake_tj, tj_init_fn = function() return {} end,
                tj_has_scale = false, tj_has_crop = false,
                ko_webp_checked = true, ko_webp_mod = { fromData = function() error("ffi/webp must NOT run") end },
                ffi_jpeg_checked = true,
                ffi_jpeg_mod = { openDocumentFromMem = function() return tracker.newBuffer(64, 64, 1, 100), 64, 64 end },
            }
            local dec = ImageDecoders.create({
                pipeline = ImagePipeline, host = host,
                safeRequire = function() return nil end, loadSharedLib = function() return nil end,
                getBlitbuffer = function() return fake_bb_mod end,
                safeFree = function(b) if b and b.free then b:free() end end,
                clampInt = function(v, lo, hi) return math.max(lo, math.min(hi, math.floor(v))) end,
                inspectBlitbuffer = function() return nil end,
                cropBlitbuffer = function() error("simulated crop boom") end,
                checkWorkMemoryCap = function(bytes, opts)
                    local pw, ph = (opts and opts.probed_w), (opts and opts.probed_h)
                    if not pw or not ph then pw, ph = ImagePipeline.probeDimensions(bytes) end
                    if pw and ph and (pw * ph * 4) > ImagePipeline.LOWMEM_WORK_MAX_BYTES then
                        return false, "image_exceeds_work_memory_cap"
                    end
                    return true, nil
                end,
            })

            -- 1) Non-CMYK 5000x5000 without DCT scaling -> attempted=true (blocks fallback)
            local b1, m1, e1, att1 = dec.decodeJpegTurbo(makeJpegHeader(5000, 5000), { want_color = false })
            assert.is_nil(b1); assert.is_nil(m1); assert.are.equal("image_exceeds_work_memory_cap", e1); assert.is_true(att1)

            -- 2) Oversized CMYK 5000x5000 (small region 64x64) tj3Decompress8 failure -> attempted=true & freed
            mock_w, mock_h, mock_cs, decomp_rc = 5000, 5000, 4, -1
            host.tj_has_crop = true
            fake_tj.tj3SetCroppingRegion = function() return 0 end
            local before_cnt = #tracker.all
            local b2, m2, e2, att2 = dec.decodeJpegTurbo(makeJpegHeader(5000, 5000), {
                want_color = false, region = { x = 0, y = 0, w = 64, h = 64 },
            })
            assert.is_nil(b2); assert.is_nil(m2); assert.are.equal("image_exceeds_work_memory_cap", e2); assert.is_true(att2)
            assert.are.equal(1, tracker.all[before_cnt + 1].free_count)

            -- 3) Small CMYK 64x64 tj3Decompress8 failure -> safe MuPDF fallback allowed (attempted=false) & freed
            mock_w, mock_h, mock_cs, decomp_rc = 64, 64, 4, -1
            before_cnt = #tracker.all
            local b3, m3, e3, att3 = dec.decodeJpegTurbo(makeJpegHeader(64, 64), { want_color = false })
            assert.is_nil(b3); assert.is_nil(m3); assert.are.equal("tj3Decompress8 (YCCK) failed", e3); assert.is_false(att3)
            assert.are.equal(1, tracker.all[before_cnt + 1].free_count)

            -- 4) Non-CMYK 64x64 tj3Decompress8 failure -> frees out_bb & attempted=true
            mock_w, mock_h, mock_cs, decomp_rc = 64, 64, 0, -1
            before_cnt = #tracker.all
            local b4, m4, e4, att4 = dec.decodeJpegTurbo(makeJpegHeader(64, 64), { want_color = false })
            assert.is_nil(b4); assert.is_nil(m4); assert.are.equal("tj3Decompress8 failed", e4); assert.is_true(att4)
            assert.are.equal(1, tracker.all[before_cnt + 1].free_count); assert.is_true(destroyed >= 3)

            -- 5) All non-hardware-scaled decoder entrypoints block >64 MiB upfront before native calls
            local bw, mw, ew, attw = dec.decodeWebpKoDemux(makeWebpVP8XHeader(10000, 10000), {})
            assert.is_nil(bw); assert.is_nil(mw); assert.are.equal("image_exceeds_work_memory_cap", ew); assert.is_true(attw)
            local bp, mp, ep, attp = dec.decodeViaKoMupdf(makePngHeader(10000, 10000), {})
            assert.is_nil(bp); assert.is_nil(mp); assert.are.equal("image_exceeds_work_memory_cap", ep); assert.is_true(attp)
            local bi, mi, ei = dec.decodeMupdfIsolated(makeBmpHeader(10000, 10000, 40), {})
            assert.is_nil(bi); assert.is_nil(mi); assert.are.equal("image_exceeds_work_memory_cap", ei)
            local bjk, mjk, ejk, attjk = dec.decodeJpegKoFallback(makeJpegHeader(5000, 5000), {})
            assert.is_nil(bjk); assert.is_nil(mjk); assert.are.equal("image_exceeds_work_memory_cap", ejk); assert.is_true(attjk)

            -- 6) decodeJpegKoFallback frees bb when post-open crop throws (zero leak)
            before_cnt = #tracker.all
            local bk, mk, ek, attk = dec.decodeJpegKoFallback(makeJpegHeader(64, 64), {
                want_color = false, region = { x = 0, y = 0, w = 32, h = 32 },
            })
            assert.is_nil(bk); assert.is_nil(mk)
            assert.is_truthy(tostring(ek):find("simulated crop boom", 1, true)); assert.is_true(attk)
            assert.are.equal(1, tracker.all[before_cnt + 1].free_count)
        end)
    end)

    describe("85% tall vertical strip crop_rect sharpness & subregion alignment", function()
        it("promotes crop_rect to dec_opts.region on 800x8000 strips to preserve horizontal sharpness", function()
            local tracker = makeBufferTracker()
            local captured = nil
            local bb, meta, err = ImagePipeline.decodeAndTransform(makeJpegHeader(800, 8000), {
                max_w = 1404, max_h = 1872, fit_max_w = 1404, fit_max_h = 1872,
                scale_type = "fit_screen", want_color = false,
                crop_rect = { x = 0, y = 0.2, w = 1, h = 0.25, normalized = true },
                _decoders = {
                    jpeg = function(_b, d_opts)
                        captured = d_opts
                        local r = d_opts.region
                        local out = tracker.newBuffer(r.w, r.h, 1, 210)
                        out:fillRect(100, 100, 200, 200, 30)
                        return out, {
                            orig_w = 800, orig_h = 8000, decoder = "mock-hw-region",
                            region_applied = true, applied_region = { x = r.x, y = r.y, w = r.w, h = r.h },
                        }
                    end,
                },
            })
            assert.is_nil(err); assert.is_not_nil(bb)
            assert.are.same({ x = 0, y = 1600, w = 800, h = 2000 }, captured.region)
            assert.is_true(meta.hardware_crop_applied)
            assert.are.same({ x = 0, y = 1600, w = 800, h = 2000 }, meta.orig_crop_rect)
            assert.are.same({ x = 0, y = 1600, w = 800, h = 2000 }, meta.crop_rect)
            assert.is_true(bb:getWidth() >= 740 and bb:getWidth() <= 760)
            assert.are.equal(1872, bb:getHeight())
            assert.are.equal(30, bb:getGray(150, 150))
            for i = 1, #tracker.all do assert.are.equal(tracker.all[i] == bb and 0 or 1, tracker.all[i].free_count) end
            bb:free()
        end)

        it("intersects half_rect + crop_rect, trims MCU-aligned residual offset only, and maps orig_crop_rect", function()
            local tracker = makeBufferTracker()
            local captured = nil
            local bb, meta, err = ImagePipeline.decodeAndTransform(makeJpegHeader(800, 8000), {
                scale_type = "original", want_color = false,
                half_rect = { x = 0.5, y = 0, w = 0.5, h = 1, normalized = true },
                crop_rect = { x = 0.05, y = 0.2, w = 0.9, h = 0.25, normalized = true },
                _decoders = {
                    jpeg = function(_b, d_opts)
                        captured = d_opts
                        local out = tracker.newBuffer(376, 2000, 1, 240)
                        out:fillRect(16, 0, 360, 2000, 42)
                        return out, {
                            orig_w = 800, orig_h = 8000, decoder = "mock-mcu-aligned",
                            region_applied = true, applied_region = { x = 384, y = 1600, w = 376, h = 2000 },
                        }
                    end,
                },
            })
            assert.is_nil(err)
            assert.are.same({ x = 400, y = 1600, w = 360, h = 2000 }, captured.region)
            assert.are.equal(360, bb:getWidth()); assert.are.equal(2000, bb:getHeight())
            assert.are.equal(42, bb:getGray(0, 0))
            assert.are.same({ x = 400, y = 1600, w = 360, h = 2000 }, meta.orig_crop_rect)
            for i = 1, #tracker.all do assert.are.equal(tracker.all[i] == bb and 0 or 1, tracker.all[i].free_count) end
            bb:free()
        end)

        it("relaxes dec_max_h on fallback paths (rotate_deg ~= 0 or supports_region=false) within AT-03 budget", function()
            for _idx, cfg in ipairs({ { rotate_deg = 180, supports_region = true }, { rotate_deg = 0, supports_region = false } }) do
                local tracker = makeBufferTracker()
                local captured, decoded_w = nil, 0
                local bb, meta, err = ImagePipeline.decodeAndTransform(makeJpegHeader(800, 8000), {
                    max_w = 1404, max_h = 1872, fit_max_w = 1404, fit_max_h = 1872,
                    scale_type = "fit_screen", rotate_deg = cfg.rotate_deg, want_color = false,
                    crop_rect = { x = 0, y = 0.2, w = 1, h = 0.25, normalized = true },
                    _decoders = {
                        supports_region = cfg.supports_region,
                        jpeg = function(_b, d_opts)
                            captured = d_opts
                            local dw, dh = ImagePipeline.computeBudgetedTarget(800, 8000, 1, false, d_opts.max_w, d_opts.max_h)
                            decoded_w = dw
                            local full = tracker.newBuffer(dw, dh, 1, 220)
                            full:fillRect(0, math.floor(dh * 0.2 + 0.5), dw, math.floor(dh * 0.25 + 0.5), 55)
                            return full, { orig_w = 800, orig_h = 8000, decoder = "mock-fallback" }
                        end,
                    },
                })
                assert.is_nil(err); assert.is_nil(captured.region)
                assert.are.equal(math.ceil(1872 / 0.25), captured.max_h)
                assert.is_true(decoded_w >= 740, "expected >=740px width, got " .. tostring(decoded_w))
                assert.is_true(bb:getWidth() >= 740 and bb:getWidth() <= 760); assert.are.equal(1872, bb:getHeight())
                assert.are.equal(55, bb:getGray(math.floor(bb:getWidth() / 2), math.floor(bb:getHeight() / 2)))
                assert.are.same({ x = 0, y = 1600, w = 800, h = 2000 }, meta.orig_crop_rect)
                bb:free()
            end
        end)
    end)
end)

-- ============================================================================
-- Test Suite: QuadrantZoom
-- ============================================================================

describe("reader/quadrant_zoom.lua", function()
    it("preserves locked AT-09 overlap ratio and computes exact RTL vs LTR quadrant order with >= 12% overlap", function()
        assert.are.equal(0.12, QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO)

        -- Even dimensions: 1000 x 1500
        local rtl = QuadrantZoom.computeQuadrantRects(1000, 1500, true)
        assert.are.equal(4, #rtl)
        -- RTL: TR(1) -> TL(2) -> BR(3) -> BL(4)
        assert.are.equal("top_right", rtl[1].corner)
        assert.are.equal("top_left", rtl[2].corner)
        assert.are.equal("bottom_right", rtl[3].corner)
        assert.are.equal("bottom_left", rtl[4].corner)
        assert.are.equal(440, rtl[1].x)
        assert.are.equal(0, rtl[1].y)
        assert.are.equal(560, rtl[1].w)
        assert.are.equal(840, rtl[1].h)

        -- Horizontal overlap between TL [0, 560) and TR [440, 1000) is 120px = exactly 12.0%
        local ov_x = (rtl[2].x + rtl[2].w) - rtl[1].x
        assert.are.equal(120, ov_x)
        assert.is_true(ov_x / 1000 >= 0.12)

        -- Vertical overlap between TR [0, 840) and BR [660, 1500) is 180px = exactly 12.0%
        local ov_y = (rtl[1].y + rtl[1].h) - rtl[3].y
        assert.are.equal(180, ov_y)
        assert.is_true(ov_y / 1500 >= 0.12)

        -- LTR: TL(1) -> TR(2) -> BL(3) -> BR(4) on odd dimensions 1001 x 1403
        local ltr = QuadrantZoom.computeQuadrantRects(1001, 1403, false)
        assert.are.equal("top_left", ltr[1].corner)
        assert.are.equal("top_right", ltr[2].corner)
        assert.are.equal("bottom_left", ltr[3].corner)
        assert.are.equal("bottom_right", ltr[4].corner)
        for idx = 1, 4 do
            local q = ltr[idx]
            assert.are.equal(idx, q.index)
            assert.is_true(q.x >= 0 and q.y >= 0)
            assert.is_true(q.x + q.w <= 1001 and q.y + q.h <= 1403)
        end
        assert.is_true(((ltr[1].x + ltr[1].w) - ltr[2].x) / 1001 >= 0.12)
        assert.is_true(((ltr[1].y + ltr[1].h) - ltr[3].y) / 1403 >= 0.12)
    end)

    it("manages zero-copy viewport lifecycle, 1->2->3->4 stepping, pan/zoom clamping, and NEVER frees parent_bb", function()
        local tracker = makeBufferTracker()
        local parent_bb = tracker.newBuffer(1000, 1500, 1, 200)
        local qz = QuadrantZoom.new({ rtl = true })

        local vp1, r1 = qz:openQuadrant(parent_bb, 1)
        assert.is_not_nil(vp1)
        assert.are.equal(0, vp1:getAllocated())
        assert.are.equal(vp1, qz:getCurrentBlitbuffer())
        assert.are.equal("象限 1/4", qz:getStatusText())
        assert.are.same({ x = 440, y = 0, w = 560, h = 840 }, r1)
        assert.are.equal(0, parent_bb.free_count)

        local vp2, r2, idx2 = qz:nextQuadrant()
        assert.are.equal(2, idx2)
        assert.are.equal(1, vp1.free_count) -- previous viewport explicitly freed
        assert.are.equal(0, vp2.free_count)
        assert.are.same({ x = 0, y = 0, w = 560, h = 840 }, r2)
        assert.are.equal("象限 2/4", qz:getStatusText())

        local vp3, r3, idx3 = qz:nextQuadrant()
        assert.is_not_nil(r3)
        assert.are.equal(3, idx3)
        assert.are.equal(1, vp2.free_count)
        local vp4, r4, idx4 = qz:nextQuadrant()
        assert.is_not_nil(r4)
        assert.are.equal(4, idx4)
        assert.are.equal(1, vp3.free_count)

        -- At boundary 4 without wrap -> signals boundary_end without freeing vp4
        local none_vp, reason = qz:nextQuadrant()
        assert.is_nil(none_vp)
        assert.are.equal("boundary_end", reason)
        assert.are.equal(0, vp4.free_count)

        -- Step back 4 -> 3
        local vp3b, r3b, idx3b = qz:prevQuadrant()
        assert.is_not_nil(r3b)
        assert.are.equal(3, idx3b)
        assert.are.equal(1, vp4.free_count)
        assert.is_not_nil(vp3b)

        -- Pan clamped inside bounds
        local vp_pan, r_pan = qz:panBy(5000, -5000)
        assert.are.equal(1, vp3b.free_count)
        assert.are.equal(440, r_pan.x) -- clamped to 1000 - 560
        assert.are.equal(0, r_pan.y) -- clamped to 0

        -- Zoom in 2x around center
        local vp_zoom, r_zoom = qz:zoomBy(2.0)
        assert.are.equal(1, vp_pan.free_count)
        assert.are.equal(280, r_zoom.w)
        assert.are.equal(420, r_zoom.h)
        assert.is_true(r_zoom.x >= 0 and r_zoom.x + r_zoom.w <= 1000)
        assert.is_true(r_zoom.y >= 0 and r_zoom.y + r_zoom.h <= 1500)
        assert.is_not_nil(vp_zoom)

        -- Close frees active viewport and NEVER frees borrowed parent_bb
        qz:close()
        assert.are.equal(1, vp_zoom.free_count)
        assert.are.equal(0, parent_bb.free_count)
        assert.is_nil(qz:getCurrentBlitbuffer())
        assert.are.equal("", qz:getStatusText())
        -- Idempotent second close
        qz:close()
        assert.are.equal(0, parent_bb.free_count)
        parent_bb:free()
    end)

    it("upgrades active viewport to /raw HD partial crop via ImagePipeline.decodeRegionCrop with zero leaks", function()
        local tracker = makeBufferTracker()
        local parent_bb = tracker.newBuffer(1000, 1500, 1, 200)
        local raw_jpeg = makeJpegHeader(2000, 3000)
        local captured_regions = {}
        local hd_buffers = {}

        local qz = QuadrantZoom.new({ rtl = false })
        local vp1 = qz:openQuadrant(parent_bb, 1) -- TL: { x=0, y=0, w=560, h=840 }
        -- Zoom slightly so width becomes 500 (exact 2.0x of 1000)
        local vp_z = qz:zoomBy(560 / 500)
        assert.are.equal(1, vp1.free_count)

        local dec_opts = {
            want_color = false,
            _decoders = {
                jpeg = function(unused_b, d_opts)
                    captured_regions[#captured_regions + 1] = d_opts.region
                    local hd = tracker.newBuffer(d_opts.region.w, d_opts.region.h, 1, 90)
                    hd_buffers[#hd_buffers + 1] = hd
                    return hd, { orig_w = 2000, orig_h = 3000, used_lowmem = true }
                end,
            },
        }

        local hd1, meta1, err1 = qz:upgradeToRaw(raw_jpeg, 2000, 3000, dec_opts)
        assert.is_nil(err1)
        assert.are.equal(hd1, qz:getCurrentBlitbuffer())
        assert.are.equal(1000, captured_regions[1].w) -- 500/1000 * 2000
        assert.are.equal("HD 原图 2.0x", qz:getStatusText())
        assert.is_not_nil(meta1.region)

        -- Second upgradeToRaw MUST explicitly free previous hd1 before storing hd2!
        local hd2, meta2, err2 = qz:upgradeToRaw(raw_jpeg, 2000, 3000, dec_opts)
        assert.is_not_nil(meta2)
        assert.is_nil(err2)
        assert.are.equal(1, hd1.free_count)
        assert.are.equal(0, hd2.free_count)
        assert.are.equal(hd2, qz:getCurrentBlitbuffer())

        -- Close explicitly frees hd2 and vp_z, NEVER freeing parent_bb
        qz:close()
        assert.are.equal(1, hd2.free_count)
        assert.are.equal(1, vp_z.free_count)
        assert.are.equal(0, parent_bb.free_count)
        parent_bb:free()
    end)
end)

-- ============================================================================
-- Real KOReader FFI Live Decode Integration Tests (Runs When Host FFI Libs Present)
-- ============================================================================

local ok_live_ffi, live_ffi = pcall(require, "ffi")

local function discoverKoRoot()
    local env_root = os.getenv("KOREADER_ROOT")
    if env_root and env_root ~= "" then
        return env_root
    end
    for entry in (package.cpath or ""):gmatch("[^;]+") do
        local root = entry:match("^(.+)/libs/%?%.so$")
        if root and root ~= "" then
            return root
        end
    end
    return nil
end

local function makeCdataBlitbufferShim(ffi_mod)
    local Shim = {
        TYPE_BB4 = 0,
        TYPE_BB8 = 1,
        TYPE_BB8A = 2,
        TYPE_BBRGB16 = 3,
        TYPE_BBRGB24 = 4,
        TYPE_BBRGB32 = 5,
        TYPE_TO_BPP = {
            [0] = 4,
            [1] = 8,
            [2] = 16,
            [3] = 16,
            [4] = 24,
            [5] = 32,
        },
    }

    function Shim.new(w, h, bbtype, dataptr, stride)
        local t = bbtype or Shim.TYPE_BB8
        local bpp = (Shim.TYPE_TO_BPP[t] or 8) / 8
        local st = stride or math.floor(w * bpp)
        local buf_owner = nil
        local ptr = dataptr
        local allocated = 0
        if ptr == nil then
            buf_owner = ffi_mod.new("uint8_t[?]", st * h)
            ptr = buf_owner
            allocated = 1
        end
        local bb = {
            w = w,
            h = h,
            stride = st,
            bbtype = t,
            bpp = bpp,
            data = ptr,
            _owner = buf_owner,
            allocated = allocated,
            free_count = 0,
        }
        function bb.getWidth(s) return s.w end
        function bb.getHeight(s) return s.h end
        function bb.getType(s) return s.bbtype end
        function bb.getBytesPerPixel(s) return s.bpp end
        function bb.isRGB(s) return s.bbtype == Shim.TYPE_BBRGB24 or s.bbtype == Shim.TYPE_BBRGB32 end
        function bb.getAllocated(s) return s.allocated end
        function bb.viewport(s, x, y, vw, vh)
            local base = ffi_mod.cast("uint8_t *", s.data)
            return Shim.new(vw, vh, s.bbtype, base + y * s.stride + x * s.bpp, s.stride)
        end
        function bb.free(s)
            s.free_count = s.free_count + 1
            if s.allocated == 1 then
                s.allocated = 0
                s._owner = nil
            end
        end
        return bb
    end

    return Shim
end

local live_ko_root = discoverKoRoot()
local ok_live_bb, LiveBB = pcall(require, "ffi/blitbuffer")
local has_live_libs = false
if ok_live_ffi and live_ffi and live_ko_root then
    local ok_tj = pcall(live_ffi.load, live_ko_root .. "/libs/libturbojpeg.so.0.5.0")
    local ok_wp = pcall(live_ffi.load, live_ko_root .. "/libs/libwebp.so.7")
    has_live_libs = ok_tj and ok_wp
end

if ok_live_ffi and live_ffi and (ok_live_bb or has_live_libs) then
    describe("live KOReader FFI decode & viewport integration", function()
        local active_bb_mod = nil
        local prev_loaded_bb = nil

        setup(function()
            if ok_live_bb and LiveBB then
                active_bb_mod = LiveBB
            else
                prev_loaded_bb = package.loaded["ffi/blitbuffer"]
                active_bb_mod = makeCdataBlitbufferShim(live_ffi)
                package.loaded["ffi/blitbuffer"] = active_bb_mod
            end
        end)

        teardown(function()
            if not (ok_live_bb and LiveBB) then
                package.loaded["ffi/blitbuffer"] = prev_loaded_bb
            end
        end)

        local function loadTestLib(ko_args, fallback_so)
            if type(live_ffi.loadlib) == "function" then
                local ok_ko, lib_ko = pcall(live_ffi.loadlib, unpack(ko_args))
                if ok_ko and lib_ko then
                    return lib_ko
                end
            end
            if live_ko_root and live_ko_root ~= "" then
                local ok_p, lib_p = pcall(live_ffi.load, live_ko_root .. "/libs/" .. fallback_so)
                if ok_p and lib_p then
                    return lib_p
                end
            end
            return live_ffi.load(fallback_so)
        end

        local function encodeTestJpeg(w, h)
            pcall(require, "ffi/turbojpeg_h")
            local tj = loadTestLib(
                { "turbojpeg", "0" .. ".5.0", "turbojpeg", "0" .. ".4.0", "turbojpeg", "0" .. ".3.0", "turbojpeg" },
                "libturbojpeg.so.0.5.0"
            )
            pcall(live_ffi.cdef, [[
                int tj3Compress8(tjhandle, const unsigned char *, int, int, int, int, unsigned char **, size_t *);
                void tj3Free(void *);
            ]])
            local rgb = live_ffi.new("unsigned char[?]", w * h * 3)
            for y = 0, h - 1 do
                for x = 0, w - 1 do
                    local off = (y * w + x) * 3
                    local left = x < (w / 2)
                    rgb[off] = left and 220 or 30
                    rgb[off + 1] = left and 50 or 70
                    rgb[off + 2] = left and 40 or 230
                end
            end
            local enc = tj.tj3Init(0)
            tj.tj3Set(enc, 4, 2) -- TJSAMP_420
            tj.tj3Set(enc, 3, 92) -- quality
            local out = live_ffi.new("unsigned char *[1]")
            local sz = live_ffi.new("size_t[1]")
            assert.are.equal(0, tj.tj3Compress8(enc, rgb, w, w * 3, h, 0, out, sz))
            local jpg = live_ffi.string(out[0], sz[0])
            tj.tj3Free(out[0])
            tj.tj3Destroy(enc)
            return jpg
        end

        local function encodeTestWebp(w, h, with_alpha)
            local webp = loadTestLib({ "webp", "7", "webp" }, "libwebp.so.7")
            pcall(live_ffi.cdef, [[
                size_t WebPEncodeLosslessRGB(const uint8_t *rgb, int width, int height, int stride, uint8_t **output);
                size_t WebPEncodeLosslessRGBA(const uint8_t *rgba, int width, int height, int stride, uint8_t **output);
                void WebPFree(void *ptr);
            ]])
            local out = live_ffi.new("uint8_t *[1]")
            local sz
            if with_alpha then
                local rgba = live_ffi.new("uint8_t[?]", w * h * 4)
                for y = 0, h - 1 do
                    for x = 0, w - 1 do
                        local off = (y * w + x) * 4
                        if x < (w / 2) then
                            rgba[off], rgba[off + 1], rgba[off + 2], rgba[off + 3] = 0, 0, 0, 0 -- transparent -> white
                        else
                            rgba[off], rgba[off + 1], rgba[off + 2], rgba[off + 3] = 40, 120, 200, 255
                        end
                    end
                end
                sz = webp.WebPEncodeLosslessRGBA(rgba, w, h, w * 4, out)
            else
                local rgb = live_ffi.new("uint8_t[?]", w * h * 3)
                for y = 0, h - 1 do
                    for x = 0, w - 1 do
                        local off = (y * w + x) * 3
                        if x < (w / 2) then
                            rgb[off], rgb[off + 1], rgb[off + 2] = 0, 0, 0
                        else
                            rgb[off], rgb[off + 1], rgb[off + 2] = 255, 255, 255
                        end
                    end
                end
                sz = webp.WebPEncodeLosslessRGB(rgb, w, h, w * 3, out)
            end
            local bytes = live_ffi.string(out[0], sz)
            webp.WebPFree(out[0])
            return bytes
        end

        it("decodes real JPEG via libturbojpeg with DCT scaling, MCU-unaligned region crop, and QuadrantZoom HD upgrade", function()
            local jpg = encodeTestJpeg(128, 96)
            local bb, meta, err = ImagePipeline.decodeAndTransform(jpg, {
                max_w = 64,
                max_h = 48,
                want_color = false,
            })
            assert.is_nil(err)
            assert.are.equal("jpeg", meta.format)
            assert.are.equal("libturbojpeg", meta.decoder)
            assert.are.equal(64, bb:getWidth())
            assert.are.equal(48, bb:getHeight())
            assert.are.equal(active_bb_mod.TYPE_BB8, bb:getType())

            -- Real zero-copy Blitbuffer:viewport + /raw HD crop
            local qz = QuadrantZoom.new({ rtl = true })
            local vp = qz:openQuadrant(bb, 1)
            assert.are.equal(0, vp:getAllocated())
            local hd, hd_meta, hd_err = qz:upgradeToRaw(jpg, 128, 96, { want_color = true })
            assert.is_nil(hd_err)
            assert.are.equal(active_bb_mod.TYPE_BBRGB24, hd:getType())
            assert.are.equal("libturbojpeg", hd_meta.decoder)
            qz:close()
            bb:free()

            -- Explicit MCU-unaligned x=67 region crop directly into right (blue) half
            local crop_bb, crop_meta, crop_err = ImagePipeline.decodeRegionCrop(jpg, {
                x = 67,
                y = 8,
                w = 40,
                h = 32,
            }, { want_color = true })
            assert.is_nil(crop_err)
            assert.are.equal("libturbojpeg", crop_meta.decoder)
            assert.are.equal(40, crop_bb:getWidth())
            assert.are.equal(32, crop_bb:getHeight())
            local px = live_ffi.cast("uint8_t *", crop_bb.data)
            assert.is_true(px[2] > 200 and px[0] < 60) -- blue dominant
            crop_bb:free()
        end)

        it("decodes real WebP directly via libwebp.so.7 (YUV full-range expansion, white alpha composite, region crop)", function()
            local webp_bw = encodeTestWebp(64, 48, false)
            local bb, meta, err = ImagePipeline.decodeAndTransform(webp_bw, {
                want_color = false,
            })
            assert.is_nil(err)
            assert.are.equal("webp", meta.format)
            assert.are.equal("libwebp", meta.decoder)
            assert.are.equal(active_bb_mod.TYPE_BB8, bb:getType())
            local p = live_ffi.cast("uint8_t *", bb.data)
            assert.are.equal(0, p[0]) -- pure black expanded from studio Y=16 -> 0
            assert.are.equal(255, p[40]) -- pure white expanded from studio Y=235 -> 255
            bb:free()

            -- Transparent left half must composite over pure white (255,255,255), NOT black!
            local webp_alpha = encodeTestWebp(64, 48, true)
            local ab, ameta, aerr = ImagePipeline.decodeAndTransform(webp_alpha, {
                want_color = true,
            })
            assert.is_nil(aerr)
            assert.are.equal("libwebp", ameta.decoder)
            local ap = live_ffi.cast("uint8_t *", ab.data)
            assert.are.equal(255, ap[0])
            assert.are.equal(255, ap[1])
            assert.are.equal(255, ap[2])
            ab:free()

            -- Direct libwebp use_cropping on right half
            local rc, rc_meta, rc_err = ImagePipeline.decodeRegionCrop(webp_alpha, {
                x = 32,
                y = 0,
                w = 32,
                h = 24,
            }, { want_color = true })
            assert.is_nil(rc_err)
            assert.are.equal("libwebp", rc_meta.decoder)
            assert.are.equal(32, rc:getWidth())
            assert.are.equal(24, rc:getHeight())
            local rcp = live_ffi.cast("uint8_t *", rc.data)
            assert.are.equal(40, rcp[0])
            assert.are.equal(120, rcp[1])
            assert.are.equal(200, rcp[2])
            rc:free()
        end)

        it("decodes real PNG safely via integrity check + MuPDF with white alpha compositing, region crop & corrupt rejection", function()
            if not live_ko_root or live_ko_root == "" then
                return
            end
            local fh = io.open(live_ko_root .. "/resources/koreader.png", "rb")
            if not fh then
                return
            end
            local png_bytes = fh:read("*a")
            fh:close()

            local bb, meta, err = ImagePipeline.decodeAndTransform(png_bytes, {
                max_w = 150,
                max_h = 150,
                want_color = false,
            })
            assert.is_nil(err)
            assert.are.equal("png", meta.format)
            assert.is_true(meta.decoder == "mupdf-safe" or meta.decoder == "mupdf-32m-isolated")
            assert.are.equal(150, bb:getWidth())
            assert.are.equal(150, bb:getHeight())
            -- Transparent corner of koreader.png must composite to white (255), never black!
            local p = live_ffi.cast("uint8_t *", bb.data)
            assert.are.equal(255, p[0])
            bb:free()

            -- Safe MuPDF PNG region crop
            local crop_bb, crop_meta, crop_err = ImagePipeline.decodeRegionCrop(png_bytes, {
                x = 100,
                y = 100,
                w = 120,
                h = 120,
            }, { want_color = true })
            assert.is_nil(crop_err)
            assert.is_true(crop_meta.decoder == "mupdf-safe" or crop_meta.decoder == "mupdf-32m-isolated")
            assert.are.equal(120, crop_bb:getWidth())
            assert.are.equal(120, crop_bb:getHeight())
            crop_bb:free()

            -- Truncated and corrupted-CRC real PNG bytes must cleanly return nil, nil, err without SIGABRT
            local tbb, tmeta, terr = ImagePipeline.decodeAndTransform(png_bytes:sub(1, 64), { want_color = false })
            assert.is_nil(tbb)
            assert.is_nil(tmeta)
            assert.is_string(terr)

            local bad_crc_bytes = png_bytes:sub(1, 30) .. "\0\0\0\0" .. png_bytes:sub(35)
            local cbb, cmeta, cerr = ImagePipeline.decodeAndTransform(bad_crc_bytes, { want_color = false })
            assert.is_nil(cbb)
            assert.is_nil(cmeta)
            assert.is_string(cerr)
        end)

        it("falls back to isolated temporary 32 MiB MuPDF fz_context and drops pixmap/context cleanly", function()
            local bmp = "BM"
                .. string.char(
                    70, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0,
                    2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 24, 0, 0, 0, 0, 0,
                    16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                    0, 0, 0, 0
                )
                .. string.char(0, 0, 255, 0, 255, 0, 0, 0, 255, 0, 0, 255, 255, 255, 0, 0)
            local bb, meta, err = ImagePipeline.decodeAndTransform(bmp, { want_color = true })
            assert.is_nil(err)
            assert.are.equal("mupdf-32m-isolated", meta.decoder)
            assert.are.equal(2, bb:getWidth())
            assert.are.equal(2, bb:getHeight())
            bb:free()
        end)

        it("decodes real 600x4800 JPEG & WebP tall strip crop_rect at full horizontal sharpness via hardware region", function()
            local tj = loadTestLib(
                { "turbojpeg", "0" .. ".5.0", "turbojpeg", "0" .. ".4.0", "turbojpeg", "0" .. ".3.0", "turbojpeg" },
                "libturbojpeg.so.0.5.0"
            )
            local webp = loadTestLib({ "webp", "7", "webp" }, "libwebp.so.7")
            local sw, sh = 600, 4800
            local rgb = live_ffi.new("unsigned char[?]", sw * sh * 3)
            for y = 0, sh - 1 do
                local in_band = (y >= 960 and y < 2160)
                for x = 0, sw - 1 do
                    local off = (y * sw + x) * 3
                    local v = 128
                    if in_band then
                        v = (math.floor(x / 4) % 2 == 0) and 10 or 245
                    end
                    rgb[off], rgb[off + 1], rgb[off + 2] = v, v, v
                end
            end

            local enc = tj.tj3Init(0)
            tj.tj3Set(enc, 4, 2)
            tj.tj3Set(enc, 3, 95)
            local jout = live_ffi.new("unsigned char *[1]")
            local jsz = live_ffi.new("size_t[1]")
            assert.are.equal(0, tj.tj3Compress8(enc, rgb, sw, sw * 3, sh, 0, jout, jsz))
            local strip_jpg = live_ffi.string(jout[0], jsz[0])
            tj.tj3Free(jout[0])
            tj.tj3Destroy(enc)

            local wout = live_ffi.new("uint8_t *[1]")
            local wsz = webp.WebPEncodeLosslessRGB(rgb, sw, sh, sw * 3, wout)
            local strip_webp = live_ffi.string(wout[0], wsz)
            webp.WebPFree(wout[0])

            for _i, item in ipairs({
                { bytes = strip_jpg, decoder = "libturbojpeg" },
                { bytes = strip_webp, decoder = "libwebp" },
            }) do
                local bb, meta, err = ImagePipeline.decodeAndTransform(item.bytes, {
                    max_w = 600,
                    max_h = 1200,
                    fit_max_w = 600,
                    fit_max_h = 1200,
                    scale_type = "fit_screen",
                    want_color = false,
                    crop_rect = { x = 0, y = 0.2, w = 1, h = 0.25, normalized = true },
                })
                assert.is_nil(err)
                assert.are.equal(item.decoder, meta.decoder)
                assert.is_true(meta.hardware_crop_applied)
                assert.are.same({ x = 0, y = 960, w = 600, h = 1200 }, meta.orig_crop_rect)
                assert.are.equal(600, bb:getWidth())
                assert.are.equal(1200, bb:getHeight())
                -- 4px alternating dark/bright columns survive sharply (blurred out if downscaled to 150px first!).
                local px = live_ffi.cast("uint8_t *", bb.data)
                local row_off = 600 * bb.stride
                assert.is_true(px[row_off + 1] < 45, "expected crisp dark stripe, got " .. tostring(px[row_off + 1]))
                assert.is_true(px[row_off + 5] > 210, "expected crisp bright stripe, got " .. tostring(px[row_off + 5]))
                bb:free()
            end
        end)

        it("enforces AT-03 64 MiB workspace cap on live FFI decoders without crashing or allocating", function()
            local cases = {
                { bytes = makeJpegHeader(40000, 40000), opts = {} },
                { bytes = makeJpegHeader(5000, 5000), opts = { applied_ops = { fitted = true } } },
                { bytes = makePngHeader(10000, 10000), opts = {} },
                { bytes = makeBmpHeader(10000, 10000, 40), opts = {} },
                { bytes = makeWebpVP8XHeader(10000, 10000), opts = { applied_ops = { fitted = true } } },
            }
            for i = 1, #cases do
                local bb, meta, err = ImagePipeline.decodeAndTransform(cases[i].bytes, cases[i].opts)
                assert.is_nil(bb)
                assert.is_nil(meta)
                assert.are.equal("image_exceeds_work_memory_cap", err)
            end
        end)
    end)
end
