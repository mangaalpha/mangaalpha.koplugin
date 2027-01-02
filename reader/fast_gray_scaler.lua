-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Fixed-point anti-moire 8-bit grayscale downscaler for TYPE_BB8 BlitBuffers
-- and raw grayscale horizontal band buffers:
--   * Streaming k x k box pre-averaging (k=1 for >=0.5x, k=2 for 0.25..0.5x,
--     k=4 for 0.125..0.25x) into a single-row scratch buffer (~2..4 KiB total,
--     zero full-frame intermediate buffers)
--   * Two-pass 7-bit fixed-point (128-scale) bilinear resampling with 4-pixel
--     aligned uint32_t row stores on little-endian hosts
--   * Interruptible step(max_rows) / finish() / free() lifecycle with explicit
--     release on all error & early-return paths (UD-01, UD-03)
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Streaming k x k box + fixed-point bilinear grayscale downscaling adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, AGPL-3.0)
--   * KOReader (Copyright (C) KOReader Contributors, AGPL-3.0)
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

-- INVARIANT(§1.1, §1.6)

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    ffi = nil
end

local ok_bit, bit = pcall(require, "bit")
if not ok_bit then
    bit = nil
end

local FastGrayScaler = {}

FastGrayScaler.FAST_SCALE_MIN_FACTOR = 0.125

local IS_LE = (ffi ~= nil) and ffi.abi("le") or false
local rshift = bit and bit.rshift or function(v, n) return math.floor(v / (2 ^ n)) end
local lshift = bit and bit.lshift or function(v, n) return v * (2 ^ n) end
local bor = bit and bit.bor or nil

local function safeFree(bb)
    if type(bb) == "table" or type(bb) == "cdata" then
        local ok_fn, free_fn = pcall(function()
            return bb.free
        end)
        if ok_fn and type(free_fn) == "function" then
            pcall(free_fn, bb)
        end
    end
end

local function resolveBlitbufferMod(opts)
    if type(opts) == "table" and opts.bb_mod ~= nil then
        return opts.bb_mod
    end
    local loaded = package.loaded["ffi/blitbuffer"]
    if type(loaded) == "table" then
        return loaded
    end
    local ok, mod = pcall(require, "ffi/blitbuffer")
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

local function isEligibleGray8(src, bb_mod)
    if not ffi or type(src) == "nil" or type(src.data) ~= "cdata" then
        return false
    end
    if type(src.isRGB) == "function" then
        local ok_rgb, is_rgb = pcall(src.isRGB, src)
        if not ok_rgb or is_rgb == true then
            return false
        end
    elseif src.is_color == true then
        return false
    end
    if type(src.getRotation) == "function" then
        local ok_rot, rot = pcall(src.getRotation, src)
        if not ok_rot or (tonumber(rot) or 0) ~= 0 then
            return false
        end
    end
    if bb_mod and bb_mod.TYPE_BB8 ~= nil and type(src.getType) == "function" then
        local ok_t, t = pcall(src.getType, src)
        if ok_t and t ~= bb_mod.TYPE_BB8 and t ~= "BB8" then
            return false
        end
    end
    if type(src.getBpp) == "function" then
        local ok_bpp, bits = pcall(src.getBpp, src)
        if ok_bpp and bits ~= 8 then
            return false
        end
    elseif type(src.getBytesPerPixel) == "function" then
        local ok_bp, bpp = pcall(src.getBytesPerPixel, src)
        if ok_bp and bpp ~= 1 then
            return false
        end
    elseif src.bpp ~= nil and src.bpp ~= 1 then
        return false
    end
    return true
end

local function allocGray8Target(src, tw, th, bb_mod)
    if type(src) == "cdata" and bb_mod and type(bb_mod.new) == "function" and bb_mod.TYPE_BB8 ~= nil then
        return bb_mod.new(tw, th, bb_mod.TYPE_BB8)
    end
    if type(src) == "table" and type(src.newLike) == "function" then
        local out = src:newLike(tw, th, 1, false)
        if type(out) ~= "nil" and type(out.data) == "cdata" then
            return out
        end
        safeFree(out)
        return nil
    end
    if bb_mod and type(bb_mod.new) == "function" and bb_mod.TYPE_BB8 ~= nil then
        return bb_mod.new(tw, th, bb_mod.TYPE_BB8)
    end
    return nil
end

local function chooseBoxFactor(sw, sh, tw, th)
    local min_f = math.min(tw / sw, th / sh)
    if min_f < 0.25 and sw >= 8 and sh >= 8 then
        return 4
    elseif min_f < 0.50 and sw >= 4 and sh >= 4 then
        return 2
    end
    return 1
end

local function buildHorizMaps(ew, tw)
    local x0_arr = ffi.new("int32_t[?]", tw)
    local wx_arr = ffi.new("uint8_t[?]", tw)
    if ew <= 1 then
        return x0_arr, wx_arr
    end
    local max_x0 = ew - 2
    local max_fx = ew - 1
    local scale_x = ew / tw
    for dx = 0, tw - 1 do
        local fx = (dx + 0.5) * scale_x - 0.5
        if fx <= 0 then
            x0_arr[dx] = 0
            wx_arr[dx] = 0
        elseif fx >= max_fx then
            x0_arr[dx] = max_x0
            wx_arr[dx] = 128
        else
            local x0 = math.floor(fx)
            if x0 > max_x0 then
                x0_arr[dx] = max_x0
                wx_arr[dx] = 128
            else
                x0_arr[dx] = x0
                wx_arr[dx] = math.floor((fx - x0) * 128 + 0.5)
            end
        end
    end
    return x0_arr, wx_arr
end

local function computeEffectiveRow(src_base, src_stride, ey, ew, k, box_row)
    if k == 1 then
        return src_base + ey * src_stride
    elseif k == 2 then
        local r0 = src_base + (ey * 2) * src_stride
        local r1 = r0 + src_stride
        for ex = 0, ew - 1 do
            local sx = ex * 2
            box_row[ex] = rshift(r0[sx] + r0[sx + 1] + r1[sx] + r1[sx + 1] + 2, 2)
        end
        return box_row
    else -- k == 4
        local r0 = src_base + (ey * 4) * src_stride
        local r1 = r0 + src_stride
        local r2 = r1 + src_stride
        local r3 = r2 + src_stride
        for ex = 0, ew - 1 do
            local sx = ex * 4
            local s = r0[sx] + r0[sx + 1] + r0[sx + 2] + r0[sx + 3]
                + r1[sx] + r1[sx + 1] + r1[sx + 2] + r1[sx + 3]
                + r2[sx] + r2[sx + 1] + r2[sx + 2] + r2[sx + 3]
                + r3[sx] + r3[sx + 1] + r3[sx + 2] + r3[sx + 3]
            box_row[ex] = rshift(s + 8, 4)
        end
        return box_row
    end
end

local function resampleRowHoriz(src_row, ew, tw, x0_arr, wx_arr, out_row)
    if ew <= 1 then
        local v = src_row[0]
        for dx = 0, tw - 1 do
            out_row[dx] = v
        end
        return
    end
    for dx = 0, tw - 1 do
        local x0 = x0_arr[dx]
        local wx = wx_arr[dx]
        out_row[dx] = rshift(src_row[x0] * (128 - wx) + src_row[x0 + 1] * wx + 64, 7)
    end
end

local function blendVertRow(h0, h1, tw, wy, drow)
    if wy == 0 then
        ffi.copy(drow, h0, tw)
        return
    elseif wy == 128 then
        ffi.copy(drow, h1, tw)
        return
    end
    local wy0 = 128 - wy
    local dx = 0
    if IS_LE and bor ~= nil and tw >= 4 and tonumber(ffi.cast("unsigned long", drow) % 4) == 0 then
        local drow32 = ffi.cast("uint32_t *", drow)
        local n4 = rshift(tw, 2)
        for i = 0, n4 - 1 do
            local x = lshift(i, 2)
            local p0 = rshift(h0[x] * wy0 + h1[x] * wy + 64, 7)
            local p1 = rshift(h0[x + 1] * wy0 + h1[x + 1] * wy + 64, 7)
            local p2 = rshift(h0[x + 2] * wy0 + h1[x + 2] * wy + 64, 7)
            local p3 = rshift(h0[x + 3] * wy0 + h1[x + 3] * wy + 64, 7)
            drow32[i] = bor(p0, lshift(p1, 8), lshift(p2, 16), lshift(p3, 24))
        end
        dx = lshift(n4, 2)
    end
    while dx < tw do
        drow[dx] = rshift(h0[dx] * wy0 + h1[dx] * wy + 64, 7)
        dx = dx + 1
    end
end

local function computeRowPair(dy, eh, th)
    if eh <= 1 then
        return 0, 0, 0
    end
    local fy = (dy + 0.5) * eh / th - 0.5
    if fy <= 0 then
        return 0, 1, 0
    elseif fy >= eh - 1 then
        return eh - 2, eh - 1, 128
    end
    local y0 = math.floor(fy)
    if y0 >= eh - 1 then
        return eh - 2, eh - 1, 128
    end
    return y0, y0 + 1, math.floor((fy - y0) * 128 + 0.5)
end

-- ============================================================================
-- Stateful Interruptible Scaler Object (`create` / `step` / `finish` / `free`)
-- ============================================================================

local Scaler = {}
Scaler.__index = Scaler

function Scaler:_ensureHorizRow(ey, dst_buf)
    local eff_row = computeEffectiveRow(
        self._src_base, self._src_stride, ey, self._ew, self.k, self._box_row
    )
    resampleRowHoriz(eff_row, self._ew, self._tw, self._x0_arr, self._wx_arr, dst_buf)
end

function Scaler:step(max_rows)
    if self._freed or self._done or type(self._dst) == "nil" then
        return true
    end
    local th = self._th
    local limit = tonumber(max_rows)
    if not limit or limit < 1 then
        limit = th - self._next_dy
    else
        limit = math.floor(limit)
    end
    local end_dy = math.min(th, self._next_dy + limit)
    local eh = self._eh
    local tw = self._tw
    local dst_base = self._dst_base
    local dst_stride = self._dst_stride

    for dy = self._next_dy, end_dy - 1 do
        local y0, y1, wy = computeRowPair(dy, eh, th)
        if wy == 0 then
            if y0 == self._cached_y1 then
                self._h0, self._h1 = self._h1, self._h0
                self._cached_y0, self._cached_y1 = self._cached_y1, self._cached_y0
            elseif y0 ~= self._cached_y0 then
                self:_ensureHorizRow(y0, self._h0)
                self._cached_y0 = y0
            end
        elseif wy == 128 then
            if y1 == self._cached_y0 then
                self._h0, self._h1 = self._h1, self._h0
                self._cached_y0, self._cached_y1 = self._cached_y1, self._cached_y0
            elseif y1 ~= self._cached_y1 then
                self:_ensureHorizRow(y1, self._h1)
                self._cached_y1 = y1
            end
        else
            if y0 == self._cached_y1 and y1 ~= self._cached_y0 then
                self._h0, self._h1 = self._h1, self._h0
                self._cached_y0 = y0
                self:_ensureHorizRow(y1, self._h1)
                self._cached_y1 = y1
            else
                if y0 ~= self._cached_y0 then
                    self:_ensureHorizRow(y0, self._h0)
                    self._cached_y0 = y0
                end
                if y1 ~= self._cached_y1 then
                    self:_ensureHorizRow(y1, self._h1)
                    self._cached_y1 = y1
                end
            end
        end
        blendVertRow(self._h0, self._h1, tw, wy, dst_base + dy * dst_stride)
    end

    self._next_dy = end_dy
    if self._next_dy >= th then
        self._done = true
    end
    return self._done
end

function Scaler:finish()
    if self._freed or type(self._dst) == "nil" then
        return nil
    end
    if not self._done then
        self:step(self._th - self._next_dy)
    end
    local out = self._dst
    self._dst = nil
    self._src = nil
    self._done = true
    return out
end

function Scaler:free()
    if type(self._dst) ~= "nil" then
        safeFree(self._dst)
        self._dst = nil
    end
    self._src = nil
    self._box_row = nil
    self._h0 = nil
    self._h1 = nil
    self._x0_arr = nil
    self._wx_arr = nil
    self._freed = true
    self._done = true
end

--- Create a stateful fixed-point grayscale downscaler for a TYPE_BB8 BlitBuffer.
-- Caller retains ownership of `source`; Scaler owns `dst` until `:finish()` or `:free()`.
function FastGrayScaler.create(source, tw, th, opts)
    local bb_mod = resolveBlitbufferMod(opts)
    if not isEligibleGray8(source, bb_mod) then
        return nil
    end
    local sw = (type(source.getWidth) == "function") and source:getWidth() or tonumber(source.w) or 0
    local sh = (type(source.getHeight) == "function") and source:getHeight() or tonumber(source.h) or 0
    tw = math.floor(tonumber(tw) or 0)
    th = math.floor(tonumber(th) or 0)
    if sw <= 0 or sh <= 0 or tw <= 0 or th <= 0 then
        return nil
    end
    if tw > sw or th > sh or (tw == sw and th == sh) then
        return nil
    end
    local min_f = math.min(tw / sw, th / sh)
    if min_f < FastGrayScaler.FAST_SCALE_MIN_FACTOR then
        return nil
    end

    local k = chooseBoxFactor(sw, sh, tw, th)
    local ew = math.floor(sw / k)
    local eh = math.floor(sh / k)
    if ew < 1 or eh < 1 then
        k = 1
        ew = sw
        eh = sh
    end

    local ok_alloc, dst = pcall(allocGray8Target, source, tw, th, bb_mod)
    if not ok_alloc or type(dst) == "nil" or type(dst.data) ~= "cdata" then
        safeFree(ok_alloc and dst or nil)
        return nil
    end

    local x0_arr, wx_arr = buildHorizMaps(ew, tw)
    local box_row = (k > 1) and ffi.new("uint8_t[?]", ew) or nil
    local h0 = ffi.new("uint8_t[?]", tw)
    local h1 = ffi.new("uint8_t[?]", tw)

    return setmetatable({
        k = k,
        _src = source,
        _dst = dst,
        _src_base = ffi.cast("const uint8_t *", source.data),
        _src_stride = tonumber(source.stride) or sw,
        _dst_base = ffi.cast("uint8_t *", dst.data),
        _dst_stride = tonumber(dst.stride) or tw,
        _sw = sw,
        _sh = sh,
        _ew = ew,
        _eh = eh,
        _tw = tw,
        _th = th,
        _x0_arr = x0_arr,
        _wx_arr = wx_arr,
        _box_row = box_row,
        _h0 = h0,
        _h1 = h1,
        _cached_y0 = -1,
        _cached_y1 = -1,
        _next_dy = 0,
        _done = false,
        _freed = false,
    }, Scaler)
end

--- One-shot non-destructive TYPE_BB8 grayscale downscaler (never frees `source`).
function FastGrayScaler.scaleDown(source, tw, th, opts)
    local sc = FastGrayScaler.create(source, tw, th, opts)
    if not sc then
        return nil
    end
    local ok, out = pcall(sc.finish, sc)
    if not ok then
        sc:free()
        return nil
    end
    return out
end

--- Direct raw grayscale buffer scaler (writes into `dst_ptr`, zero BlitBuffer allocation).
-- Used by reader/png_band_decoder.lua to scale <= 4 MiB horizontal PNG bands directly into
-- destination TYPE_BB8 BlitBuffers across all scale ratios (including <0.125x and 1:1 copies).
function FastGrayScaler.downscaleGrayBufferInto(src_ptr, src_stride, sw, sh, dst_ptr, dst_stride, tw, th)
    if not ffi or src_ptr == nil or dst_ptr == nil then
        return false
    end
    sw = math.floor(tonumber(sw) or 0)
    sh = math.floor(tonumber(sh) or 0)
    tw = math.floor(tonumber(tw) or 0)
    th = math.floor(tonumber(th) or 0)
    src_stride = math.floor(tonumber(src_stride) or sw)
    dst_stride = math.floor(tonumber(dst_stride) or tw)
    if sw <= 0 or sh <= 0 or tw <= 0 or th <= 0 or src_stride < sw or dst_stride < tw then
        return false
    end

    local src_base = ffi.cast("const uint8_t *", src_ptr)
    local dst_base = ffi.cast("uint8_t *", dst_ptr)

    -- 1:1 exact row copy fast path (e.g., /raw unscaled region crop bands).
    if tw == sw and th == sh then
        for dy = 0, th - 1 do
            ffi.copy(dst_base + dy * dst_stride, src_base + dy * src_stride, tw)
        end
        return true
    end

    -- Extreme downscale (< 0.125x): exact area/box averaging avoids skipping screentones.
    if tw <= sw and th <= sh and math.min(tw / sw, th / sh) < FastGrayScaler.FAST_SCALE_MIN_FACTOR then
        for dy = 0, th - 1 do
            local sy0 = math.floor(dy * sh / th)
            local sy1 = math.max(sy0 + 1, math.min(sh, math.floor((dy + 1) * sh / th)))
            local drow = dst_base + dy * dst_stride
            for dx = 0, tw - 1 do
                local sx0 = math.floor(dx * sw / tw)
                local sx1 = math.max(sx0 + 1, math.min(sw, math.floor((dx + 1) * sw / tw)))
                local count = (sy1 - sy0) * (sx1 - sx0)
                local acc = 0
                for sy = sy0, sy1 - 1 do
                    local srow = src_base + sy * src_stride
                    for sx = sx0, sx1 - 1 do
                        acc = acc + srow[sx]
                    end
                end
                drow[dx] = math.floor((acc + count * 0.5) / count)
            end
        end
        return true
    end

    -- Standard fixed-point k x k box pre-average (k in {1,2,4}) + two-pass bilinear.
    local k = (tw <= sw and th <= sh) and chooseBoxFactor(sw, sh, tw, th) or 1
    local ew = math.floor(sw / k)
    local eh = math.floor(sh / k)
    if ew < 1 or eh < 1 then
        k = 1
        ew = sw
        eh = sh
    end

    local x0_arr, wx_arr = buildHorizMaps(ew, tw)
    local box_row = (k > 1) and ffi.new("uint8_t[?]", ew) or nil
    local h0 = ffi.new("uint8_t[?]", tw)
    local h1 = ffi.new("uint8_t[?]", tw)
    local cached_y0 = -1
    local cached_y1 = -1

    local function fillHoriz(ey, dst_buf)
        local eff_row = computeEffectiveRow(src_base, src_stride, ey, ew, k, box_row)
        resampleRowHoriz(eff_row, ew, tw, x0_arr, wx_arr, dst_buf)
    end

    for dy = 0, th - 1 do
        local y0, y1, wy = computeRowPair(dy, eh, th)
        if wy == 0 then
            if y0 == cached_y1 then
                h0, h1 = h1, h0
                cached_y0, cached_y1 = cached_y1, cached_y0
            elseif y0 ~= cached_y0 then
                fillHoriz(y0, h0)
                cached_y0 = y0
            end
        elseif wy == 128 then
            if y1 == cached_y0 then
                h0, h1 = h1, h0
                cached_y0, cached_y1 = cached_y1, cached_y0
            elseif y1 ~= cached_y1 then
                fillHoriz(y1, h1)
                cached_y1 = y1
            end
        else
            if y0 == cached_y1 and y1 ~= cached_y0 then
                h0, h1 = h1, h0
                cached_y0 = y0
                fillHoriz(y1, h1)
                cached_y1 = y1
            else
                if y0 ~= cached_y0 then
                    fillHoriz(y0, h0)
                    cached_y0 = y0
                end
                if y1 ~= cached_y1 then
                    fillHoriz(y1, h1)
                    cached_y1 = y1
                end
            end
        end
        blendVertRow(h0, h1, tw, wy, dst_base + dy * dst_stride)
    end

    return true
end

return FastGrayScaler
