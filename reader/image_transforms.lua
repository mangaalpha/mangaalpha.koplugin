-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Low-memory Blitbuffer transformation & budget planning helpers for
-- reader/image_pipeline.lua: AT-03 byte-budget planner (decode scale <= 1.0),
-- Step 6 display viewport planner (allows scale > 1.0 within actual 4bpp/1bpp
-- AT-03 byte budgets), 256-byte LUT levels/invert with hue-preserving color
-- e-ink luminance scaling, 96x96 coarse+fine conservative border auto-crop,
-- and explicit-free Blitbuffer grayscale/crop/scale/rotate transforms
-- (UD-01, UD-03, UD-06).
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Low-memory byte-budget planning and coarse-grid auto-crop architecture
-- adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, commit 20be364, AGPL-3.0)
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

local FastGrayScaler = require("reader.fast_gray_scaler")

local ImageTransforms = {}

-- ============================================================================
-- Pure Scalar & Explicit Blitbuffer Release Helpers
-- ============================================================================

-- Explicit Blitbuffer release helper for all normal & error paths.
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

local function clampInt(v, lo, hi)
    local n = math.floor(tonumber(v) or lo)
    if n < lo then
        return lo
    end
    if n > hi then
        return hi
    end
    return n
end

local function clampByte(v)
    if v <= 0 then
        return 0
    end
    if v >= 255 then
        return 255
    end
    return math.floor(v + 0.5)
end

local function normalizeRotation(deg)
    local n = math.floor(tonumber(deg) or 0) % 360
    if n < 0 then
        n = n + 360
    end
    if n == 90 or n == 180 or n == 270 then
        return n
    end
    return 0
end

local function rgbToLuma(r, g, b)
    return math.floor((77 * r + 150 * g + 29 * b) / 256)
end

-- ============================================================================
-- Byte-Budget & Display Viewport Scaling Planners (AT-03)
-- ============================================================================

--- Compute budgeted target dimensions respecting 512MB/1GB output byte budgets,
--- 64 MiB workspace cap, optional max_w/max_h bounds, and narrow-strip >= 1px floor.
-- @treturn int dst_w
-- @treturn int dst_h
-- @treturn boolean needs_lowmem
-- @treturn number est_bytes
local function computeBudgetedTarget(deps, src_w, src_h, target_bpp, is_high_ram, max_w, max_h, budget_opts)
    local sw = math.floor(tonumber(src_w) or 0)
    local sh = math.floor(tonumber(src_h) or 0)
    if sw <= 0 or sh <= 0 then
        return 0, 0, false, 0
    end

    local bpp = tonumber(target_bpp) or 1
    if bpp < 1 then
        bpp = 1
    end

    local budgets = deps.pipeline
    local est_bytes = sw * sh * bpp
    local output_budget, work_budget = budgets.resolveMemoryBudgets(
        type(budget_opts) == "table" and budget_opts or is_high_ram
    )
    local work_bpp = math.max(bpp, 4)
    local est_work_bytes = sw * sh * work_bpp
    local needs_lowmem = (est_bytes > output_budget) or (est_work_bytes > work_budget)

    local max_pixels_out = math.max(1, math.floor(output_budget / bpp))
    local max_pixels_work = math.max(1, math.floor(work_budget / work_bpp))
    local max_pixels = math.min(max_pixels_out, max_pixels_work)

    local scale = 1.0
    local mw = tonumber(max_w)
    if mw and mw > 0 and sw > mw then
        scale = math.min(scale, mw / sw)
    end
    local mh = tonumber(max_h)
    if mh and mh > 0 and sh > mh then
        scale = math.min(scale, mh / sh)
    end

    local scaled_pixels = (sw * scale) * (sh * scale)
    if scaled_pixels > max_pixels then
        local budget_scale = math.sqrt(max_pixels / (sw * sh))
        scale = math.min(scale, budget_scale)
    end

    -- Narrow-strip single-axis floor protection: never collapse thin strips to 0px.
    local dst_w = math.max(1, math.min(sw, math.floor(sw * scale)))
    local dst_h = math.max(1, math.min(sh, math.floor(sh * scale)))

    if mw and mw > 0 and dst_w > math.floor(mw) then
        dst_w = math.max(1, math.floor(mw))
    end
    if mh and mh > 0 and dst_h > math.floor(mh) then
        dst_h = math.max(1, math.floor(mh))
    end

    -- Re-enforce pixel budget if narrow-side clamping to 1px pushed area over budget.
    if (dst_w * dst_h) > max_pixels then
        if dst_w >= dst_h then
            dst_w = math.max(1, math.floor(max_pixels / dst_h))
        else
            dst_h = math.max(1, math.floor(max_pixels / dst_w))
        end
    end

    return dst_w, dst_h, needs_lowmem, est_bytes
end

--- Compute display target dimensions for Step 6 viewport scaling (allows scale > 1.0 upscaling
--- so small or auto-cropped pages fill screen edges cleanly while strictly obeying AT-03 byte budgets).
-- @tparam int cur_bw
-- @tparam int cur_bh
-- @tparam int target_bpp
-- @tparam boolean is_high_ram
-- @tparam number|nil fit_max_w
-- @tparam number|nil fit_max_h
-- @tparam string|nil scale_type "fit_screen"|"smart_fit"|"fit_width"|"fit_height"|"original"
-- @treturn int out_w
-- @treturn int out_h
-- @treturn number scale
local function computeDisplayTarget(
    deps, cur_bw, cur_bh, target_bpp, is_high_ram, fit_max_w, fit_max_h, scale_type, budget_opts
)
    local sw = math.floor(tonumber(cur_bw) or 0)
    local sh = math.floor(tonumber(cur_bh) or 0)
    if sw <= 0 or sh <= 0 then
        return 0, 0, 1.0
    end

    local bpp = tonumber(target_bpp) or 1
    if bpp < 1 then
        bpp = 1
    end

    local fw = tonumber(fit_max_w)
    local fh = tonumber(fit_max_h)
    local mode = scale_type or "fit_screen"

    local scale = 1.0
    if mode == "original" then
        scale = 1.0
    elseif mode == "fit_width" then
        if fw and fw > 0 then
            scale = fw / sw
        end
    elseif mode == "fit_height" then
        if fh and fh > 0 then
            scale = fh / sh
        end
    else
        -- fit_screen / smart_fit / default: aspect-preserving fit to viewport (allows scale > 1.0).
        if fw and fw > 0 and fh and fh > 0 then
            scale = math.min(fw / sw, fh / sh)
        elseif fw and fw > 0 then
            scale = fw / sw
        elseif fh and fh > 0 then
            scale = fh / sh
        end
    end

    local out_w = math.max(1, math.floor(sw * scale + 0.5))
    local out_h = math.max(1, math.floor(sh * scale + 0.5))

    if mode ~= "original" and mode ~= "fit_width" and mode ~= "fit_height" then
        if fw and fw >= 1 and out_w > math.floor(fw) then
            out_w = math.max(1, math.floor(fw))
        end
        if fh and fh >= 1 and out_h > math.floor(fh) then
            out_h = math.max(1, math.floor(fh))
        end
    elseif mode == "fit_width" and fw and fw >= 1 then
        out_w = math.max(1, math.floor(fw))
    elseif mode == "fit_height" and fh and fh >= 1 then
        out_h = math.max(1, math.floor(fh))
    end

    -- Hard AT-03 byte-budget cap across both output bytes and 4bpp working memory.
    local budgets = deps.pipeline
    local output_budget, work_budget = budgets.resolveMemoryBudgets(
        type(budget_opts) == "table" and budget_opts or is_high_ram
    )
    local work_bpp = math.max(bpp, 4)
    local max_pixels_out = math.max(1, math.floor(output_budget / bpp))
    local max_pixels_work = math.max(1, math.floor(work_budget / work_bpp))
    local max_pixels = math.min(max_pixels_out, max_pixels_work)
    local budget_bytes = max_pixels * bpp

    local est_out_bytes = out_w * out_h * bpp
    if est_out_bytes > budget_bytes then
        local clamp_ratio = math.sqrt(budget_bytes / est_out_bytes)
        scale = scale * clamp_ratio
        out_w = math.max(1, math.floor(out_w * clamp_ratio))
        out_h = math.max(1, math.floor(out_h * clamp_ratio))
        if (out_w * out_h) > max_pixels then
            if out_w >= out_h then
                out_w = math.max(1, math.floor(max_pixels / out_h))
            else
                out_h = math.max(1, math.floor(max_pixels / out_w))
            end
        end
    end

    return out_w, out_h, scale
end

-- ============================================================================
-- 256-Byte LUT Levels & Invert + Color E-Ink Hue-Preserving Scaling (UD-06)
-- ============================================================================

--- Build a 256-entry lookup table indexed 0..255 with integer values 0..255.
-- @tparam table|string|nil opts preset name or { level_enabled, level_black, level_white, level_center, invert }
-- @treturn table lut (0..255 -> 0..255, with metadata _invert/_enabled)
local function buildLevelsLut(deps, opts)
    local presets = deps.pipeline.PRESETS
    local cfg = opts
    if type(cfg) == "string" then
        cfg = presets[cfg] or presets.original
    elseif type(cfg) ~= "table" then
        cfg = presets.original
    end

    local enabled = (cfg.level_enabled == true)
    local invert = (cfg.invert == true)

    local black = tonumber(cfg.level_black) or 0
    if black < 0 then
        black = 0
    elseif black > 95 then
        black = 95
    end

    local white = tonumber(cfg.level_white) or 100
    if white < 5 then
        white = 5
    elseif white > 100 then
        white = 100
    end
    if white <= black then
        if black < 95 then
            white = black + 1
        else
            black = white - 1
        end
    end

    local center = tonumber(cfg.level_center) or 50
    if center < 5 then
        center = 5
    elseif center > 95 then
        center = 95
    end

    local b_norm = black / 100.0
    local span = (white - black) / 100.0
    local gamma = 1.0
    if center ~= 50 then
        gamma = math.log(center / 100.0) / math.log(0.5)
    end

    local lut = {
        _enabled = enabled,
        _invert = invert,
    }
    for idx = 0, 255 do
        local out_v
        if not enabled then
            out_v = idx
        else
            local x = ((idx / 255.0) - b_norm) / span
            if x <= 0 then
                out_v = 0
            elseif x >= 1 then
                out_v = 255
            else
                local mapped = (gamma == 1.0) and x or (x ^ gamma)
                out_v = clampByte(mapped * 255.0)
            end
        end
        if invert then
            out_v = 255 - out_v
        end
        lut[idx] = out_v
    end

    return lut
end

-- Inspect Blitbuffer geometry, pixel layout, and backing storage (supports both live KOReader cdata & offline mock tables).
local function inspectBlitbuffer(deps, bb)
    if type(bb) == "nil" then
        return nil
    end
    local w = (type(bb.getWidth) == "function") and bb:getWidth() or bb.w or 0
    local h = (type(bb.getHeight) == "function") and bb:getHeight() or bb.h or 0
    if w <= 0 or h <= 0 then
        return nil
    end

    local BB = deps.getBlitbuffer()
    local bb_type = (type(bb.getType) == "function") and bb:getType() or bb.bbtype
    local bpp = (type(bb.getBytesPerPixel) == "function") and bb:getBytesPerPixel() or bb.bpp
    local is_rgb = false

    if type(bb.isRGB) == "function" then
        is_rgb = bb:isRGB() == true
    elseif BB and bb_type ~= nil then
        is_rgb = (bb_type == BB.TYPE_BBRGB24 or bb_type == BB.TYPE_BBRGB32 or bb_type == BB.TYPE_BBRGB16)
    elseif bb.is_color ~= nil then
        is_rgb = (bb.is_color == true)
    elseif bpp and bpp >= 3 then
        is_rgb = true
    end

    if not bpp then
        if BB and bb_type ~= nil and BB.TYPE_TO_BPP and BB.TYPE_TO_BPP[bb_type] then
            bpp = BB.TYPE_TO_BPP[bb_type] / 8
        else
            bpp = is_rgb and 3 or 1
        end
    end

    local is_cdata = (type(bb) == "cdata") or (ffi ~= nil and type(bb.data) == "cdata")
    local raw_w = (type(bb) == "cdata") and tonumber(bb.w) or w
    local raw_h = (type(bb) == "cdata") and tonumber(bb.h) or h
    local stride = tonumber(bb.stride) or math.floor(raw_w * bpp)

    return {
        w = w,
        h = h,
        raw_w = raw_w,
        raw_h = raw_h,
        bb_type = bb_type,
        bpp = bpp,
        is_rgb = is_rgb,
        is_cdata = is_cdata,
        is_table_bytes = (not is_cdata) and (type(bb.data) == "table"),
        stride = stride,
        has_alpha = (bpp == 2 and not is_rgb) or (bpp == 4 and is_rgb),
    }
end

--- Apply a 256-entry LUT in-place on a Blitbuffer with zero heap allocation.
--- Grayscale: direct single-byte LUT lookup.
--- Color RGB24/RGB32: hue-preserving luminance ratio scaling (never independent per-channel curves).
-- @tparam BlitBuffer bb
-- @tparam table lut (0..255 -> 0..255)
-- @tparam table|nil opts { want_color, has_bgr, invert }
local function applyLutInPlace(deps, bb, lut, opts)
    if type(bb) == "nil" or lut == nil then
        return bb
    end
    local info = inspectBlitbuffer(deps, bb)
    if not info then
        return bb
    end
    local o = type(opts) == "table" and opts or {}
    local want_color = (o.want_color == true) and info.is_rgb and (info.bpp == 3 or info.bpp == 4)
    local has_bgr = (o.has_bgr == true)
    local lut_has_invert = (type(lut) == "table" and lut._invert == true)
    local post_invert = (o.invert == true) or lut_has_invert

    if info.is_cdata and ffi then
        local base = ffi.cast("uint8_t *", bb.data)
        local stride = info.stride
        local bw = info.raw_w
        local bh = info.raw_h

        if not want_color and info.bpp == 1 then
            for y = 0, bh - 1 do
                local row = base + y * stride
                for x = 0, bw - 1 do
                    row[x] = lut[row[x]]
                end
            end
            return bb
        elseif not want_color and info.bpp == 2 and info.has_alpha then
            for y = 0, bh - 1 do
                local row = base + y * stride
                for x = 0, bw - 1 do
                    local off = x * 2
                    row[off] = lut[row[off]]
                end
            end
            return bb
        elseif info.bpp == 3 or info.bpp == 4 then
            local bpp = info.bpp
            local r_off = has_bgr and 2 or 0
            local b_off = has_bgr and 0 or 2
            for y = 0, bh - 1 do
                local row = base + y * stride
                for x = 0, bw - 1 do
                    local off = x * bpp
                    local r = row[off + r_off]
                    local g = row[off + 1]
                    local b = row[off + b_off]
                    if not want_color then
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_out = lut[y_in]
                        row[off + r_off] = y_out
                        row[off + 1] = y_out
                        row[off + b_off] = y_out
                    else
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_mapped = lut[y_in]
                        if lut_has_invert then
                            -- Recover pre-invert luminance curve so hue is preserved before inverting.
                            y_mapped = 255 - y_mapped
                        end
                        local nr, ng, nb
                        if y_in == 0 then
                            if y_mapped > 0 then
                                nr, ng, nb = y_mapped, y_mapped, y_mapped
                            else
                                nr, ng, nb = 0, 0, 0
                            end
                        else
                            local scale = y_mapped / y_in
                            nr = clampByte(r * scale)
                            ng = clampByte(g * scale)
                            nb = clampByte(b * scale)
                        end
                        if post_invert then
                            nr = 255 - nr
                            ng = 255 - ng
                            nb = 255 - nb
                        end
                        row[off + r_off] = nr
                        row[off + 1] = ng
                        row[off + b_off] = nb
                    end
                end
            end
            return bb
        end
    elseif info.is_table_bytes then
        local data = bb.data
        local stride = info.stride
        local bw = info.w
        local bh = info.h
        local bpp = info.bpp

        if not want_color and bpp == 1 then
            for y = 0, bh - 1 do
                local row_base = y * stride
                for x = 0, bw - 1 do
                    local idx = row_base + x + 1
                    data[idx] = lut[data[idx] or 0]
                end
            end
            return bb
        elseif bpp == 3 or bpp == 4 then
            local r_off = has_bgr and 2 or 0
            local b_off = has_bgr and 0 or 2
            for y = 0, bh - 1 do
                local row_base = y * stride
                for x = 0, bw - 1 do
                    local off = row_base + x * bpp + 1
                    local r = data[off + r_off] or 0
                    local g = data[off + 1] or 0
                    local b = data[off + b_off] or 0
                    if not want_color then
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_out = lut[y_in]
                        data[off + r_off] = y_out
                        data[off + 1] = y_out
                        data[off + b_off] = y_out
                    else
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_mapped = lut[y_in]
                        if lut_has_invert then
                            y_mapped = 255 - y_mapped
                        end
                        local nr, ng, nb
                        if y_in == 0 then
                            if y_mapped > 0 then
                                nr, ng, nb = y_mapped, y_mapped, y_mapped
                            else
                                nr, ng, nb = 0, 0, 0
                            end
                        else
                            local scale = y_mapped / y_in
                            nr = clampByte(r * scale)
                            ng = clampByte(g * scale)
                            nb = clampByte(b * scale)
                        end
                        if post_invert then
                            nr = 255 - nr
                            ng = 255 - ng
                            nb = 255 - nb
                        end
                        data[off + r_off] = nr
                        data[off + 1] = ng
                        data[off + b_off] = nb
                    end
                end
            end
            return bb
        end
    end

    return bb
end

-- ============================================================================
-- 96x96 Coarse-Grid Auto-Crop White Margins
-- ============================================================================

local function samplePixelLuma(bb, info, base_ptr, x, y, has_bgr)
    if info.is_cdata and base_ptr ~= nil then
        if info.bpp == 1 then
            return base_ptr[y * info.stride + x]
        elseif info.bpp == 2 and info.has_alpha then
            return base_ptr[y * info.stride + x * 2]
        elseif info.bpp == 3 or info.bpp == 4 then
            local off = y * info.stride + x * info.bpp
            local r = base_ptr[off + (has_bgr and 2 or 0)]
            local g = base_ptr[off + 1]
            local b = base_ptr[off + (has_bgr and 0 or 2)]
            return math.floor((77 * r + 150 * g + 29 * b) / 256)
        end
    elseif info.is_table_bytes then
        local data = bb.data
        if info.bpp == 1 then
            return data[y * info.stride + x + 1] or 255
        elseif info.bpp == 3 or info.bpp == 4 then
            local off = y * info.stride + x * info.bpp + 1
            local r = data[off + (has_bgr and 2 or 0)] or 255
            local g = data[off + 1] or 255
            local b = data[off + (has_bgr and 0 or 2)] or 255
            return math.floor((77 * r + 150 * g + 29 * b) / 256)
        end
    elseif type(bb.getPixel) == "function" then
        local px = bb:getPixel(x, y)
        if type(px) == "number" then
            return px
        elseif type(px) == "table" or type(px) == "cdata" then
            if type(px.getColor8) == "function" then
                return px:getColor8().a
            elseif type(px.a) ~= "nil" then
                return px.a
            elseif type(px.r) ~= "nil" then
                return math.floor((77 * px.r + 150 * px.g + 29 * px.b) / 256)
            end
        end
    end
    return 255
end

--- Detect non-white content bounding box by sampling a <= 96x96 coarse grid.
-- @tparam BlitBuffer bb
-- @tparam table|nil opts { white_threshold, grid_size, margin_ratio, min_area_ratio, has_bgr, region }
-- @treturn table { x, y, w, h }
local function detectAutoCropRect(deps, bb, opts)
    local info = inspectBlitbuffer(deps, bb)
    if not info then
        return { x = 0, y = 0, w = 0, h = 0 }
    end
    local bw, bh = info.w, info.h
    local o = type(opts) == "table" and opts or {}

    local rx, ry, rw, rh = 0, 0, bw, bh
    if type(o.region) == "table" then
        rx = clampInt(o.region.x or 0, 0, bw - 1)
        ry = clampInt(o.region.y or 0, 0, bh - 1)
        rw = clampInt(o.region.w or (bw - rx), 1, bw - rx)
        rh = clampInt(o.region.h or (bh - ry), 1, bh - ry)
    end
    local fallback_rect = { x = rx, y = ry, w = rw, h = rh }
    if rw <= 2 or rh <= 2 then
        return fallback_rect
    end

    local white_threshold = clampInt(o.white_threshold or 242, 1, 255)
    local grid_max = clampInt(o.grid_size or 96, 4, 96)
    local explicit_margin = (o.margin_ratio ~= nil)
    local margin_ratio = explicit_margin and tonumber(o.margin_ratio) or 0.002
    if not margin_ratio or margin_ratio < 0 then
        margin_ratio = 0
    elseif margin_ratio > 0.15 then
        margin_ratio = 0.15
    end
    local min_area_ratio = tonumber(o.min_area_ratio) or 0.05
    local has_bgr = (o.has_bgr == true)

    local cols = math.min(grid_max, rw)
    local rows = math.min(grid_max, rh)
    local base_ptr = (info.is_cdata and ffi) and ffi.cast("uint8_t *", bb.data) or nil

    local min_x, max_x = rw, -1
    local min_y, max_y = rh, -1
    local dark_samples = 0

    for gy = 0, rows - 1 do
        local py = ry + math.min(rh - 1, math.floor((gy + 0.5) * rh / rows))
        for gx = 0, cols - 1 do
            local px = rx + math.min(rw - 1, math.floor((gx + 0.5) * rw / cols))
            local luma = samplePixelLuma(bb, info, base_ptr, px, py, has_bgr)
            if luma < white_threshold then
                dark_samples = dark_samples + 1
                local lx = px - rx
                local ly = py - ry
                if lx < min_x then min_x = lx end
                if lx > max_x then max_x = lx end
                if ly < min_y then min_y = ly end
                if ly > max_y then max_y = ly end
            end
        end
    end

    -- Pure white page or isolated single-pixel dust speck -> fall back to full bounds.
    if dark_samples < 2 or max_x < min_x or max_y < min_y then
        return fallback_rect
    end

    -- Conservative edge-hugging fine scan (Decision 1B):
    -- Preserve 100% of ink (including small printed page numbers outside the main panel)
    -- while tightening all 4 edges to exact ink boundaries before applying a narrow safety margin.
    local step_x = math.max(1, math.ceil(rw / cols))
    local step_y = math.max(1, math.ceil(rh / rows))
    local outer_step = ((rw * rh) > 4000000) and 2 or 1

    local function rowHasInk(ly, x_step)
        local py = ry + ly
        for lx = 0, rw - 1, x_step do
            if samplePixelLuma(bb, info, base_ptr, rx + lx, py, has_bgr) < white_threshold then
                return true
            end
        end
        return false
    end

    local function colHasInk(lx, y_start, y_end, y_step)
        local px = rx + lx
        for ly = y_start, y_end, y_step do
            if samplePixelLuma(bb, info, base_ptr, px, ry + ly, has_bgr) < white_threshold then
                return true
            end
        end
        return false
    end

    local fine_x0, fine_x1 = min_x, max_x
    local fine_y0, fine_y1 = min_y, max_y

    -- Refine top edge: outer margin scan (catches tiny headers/page numbers) + 1px narrow band.
    if min_y > 0 then
        local band_top = math.max(0, min_y - step_y)
        local hit_outer = nil
        if band_top > 0 then
            for ly = 0, band_top - 1, outer_step do
                if rowHasInk(ly, outer_step) then
                    hit_outer = ly
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_y0 = hit_outer
            local ref_start = math.max(0, hit_outer - outer_step + 1)
            for ly = ref_start, hit_outer do
                if rowHasInk(ly, 1) then
                    fine_y0 = ly
                    break
                end
            end
        else
            for ly = band_top, min_y - 1 do
                if rowHasInk(ly, 1) then
                    fine_y0 = ly
                    break
                end
            end
        end
    end

    -- Refine bottom edge: outer margin scan (catches tiny printed page numbers) + 1px narrow band.
    if max_y < rh - 1 then
        local band_bot = math.min(rh - 1, max_y + step_y)
        local hit_outer = nil
        if band_bot < rh - 1 then
            for ly = rh - 1, band_bot + 1, -outer_step do
                if rowHasInk(ly, outer_step) then
                    hit_outer = ly
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_y1 = hit_outer
            local ref_end = math.min(rh - 1, hit_outer + outer_step - 1)
            for ly = ref_end, hit_outer, -1 do
                if rowHasInk(ly, 1) then
                    fine_y1 = ly
                    break
                end
            end
        else
            for ly = band_bot, max_y + 1, -1 do
                if rowHasInk(ly, 1) then
                    fine_y1 = ly
                    break
                end
            end
        end
    end

    -- Refine left edge over [fine_y0, fine_y1].
    if min_x > 0 then
        local band_left = math.max(0, min_x - step_x)
        local hit_outer = nil
        if band_left > 0 then
            for lx = 0, band_left - 1, outer_step do
                if colHasInk(lx, fine_y0, fine_y1, outer_step) then
                    hit_outer = lx
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_x0 = hit_outer
            local ref_start = math.max(0, hit_outer - outer_step + 1)
            for lx = ref_start, hit_outer do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x0 = lx
                    break
                end
            end
        else
            for lx = band_left, min_x - 1 do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x0 = lx
                    break
                end
            end
        end
    end

    -- Refine right edge over [fine_y0, fine_y1].
    if max_x < rw - 1 then
        local band_right = math.min(rw - 1, max_x + step_x)
        local hit_outer = nil
        if band_right < rw - 1 then
            for lx = rw - 1, band_right + 1, -outer_step do
                if colHasInk(lx, fine_y0, fine_y1, outer_step) then
                    hit_outer = lx
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_x1 = hit_outer
            local ref_end = math.min(rw - 1, hit_outer + outer_step - 1)
            for lx = ref_end, hit_outer, -1 do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x1 = lx
                    break
                end
            end
        else
            for lx = band_right, max_x + 1, -1 do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x1 = lx
                    break
                end
            end
        end
    end

    local pad_x = (margin_ratio == 0) and 0 or math.max(1, math.floor(rw * margin_ratio + 0.5))
    local pad_y = (margin_ratio == 0) and 0 or math.max(1, math.floor(rh * margin_ratio + 0.5))
    if not explicit_margin then
        pad_x = math.min(4, pad_x)
        pad_y = math.min(4, pad_y)
    end

    local x0 = math.max(0, fine_x0 - pad_x)
    local y0 = math.max(0, fine_y0 - pad_y)
    local x1 = math.min(rw, fine_x1 + 1 + pad_x)
    local y1 = math.min(rh, fine_y1 + 1 + pad_y)
    local cw = x1 - x0
    local ch = y1 - y0

    if cw <= 0 or ch <= 0 or ((cw * ch) / (rw * rh)) < min_area_ratio then
        return fallback_rect
    end

    return {
        x = rx + x0,
        y = ry + y0,
        w = cw,
        h = ch,
    }
end

-- ============================================================================
-- Blitbuffer Transforms (Grayscale, Crop, Scale, Rotate) with Explicit Free
-- ============================================================================

local function allocLikeBlitbuffer(deps, src_bb, w, h, want_type, want_bpp, want_color)
    local BB = deps.getBlitbuffer()
    if (type(src_bb) == "cdata" or (ffi and type(src_bb) == "table" and type(src_bb.data) == "cdata"))
        and BB and type(BB.new) == "function" then
        local t = want_type or src_bb:getType()
        return BB.new(w, h, t)
    end
    if type(src_bb) == "table" and type(src_bb.newLike) == "function" then
        return src_bb:newLike(w, h, want_bpp, want_color)
    end
    local bpp = want_bpp or (want_color and 3 or 1)
    local stride = w * bpp
    local data = {}
    for idx = 1, stride * h do
        data[idx] = 0
    end
    local out = {
        w = w,
        h = h,
        bpp = bpp,
        stride = stride,
        is_color = (want_color == true) or (bpp >= 3),
        bbtype = want_type or ((bpp == 1) and "BB8" or ((bpp == 4) and "BBRGB32" or "BBRGB24")),
        data = data,
        free_count = 0,
        freed = false,
    }
    function out:getWidth() return self.w end
    function out:getHeight() return self.h end
    function out:getBytesPerPixel() return self.bpp end
    function out:isRGB() return self.is_color end
    function out:getType() return self.bbtype end
    function out:free()
        self.free_count = self.free_count + 1
        self.freed = true
    end
    return out
end

local function convertToGrayscale(deps, bb, has_bgr)
    local info = inspectBlitbuffer(deps, bb)
    if not info or (not info.is_rgb and info.bpp == 1) then
        return bb, false
    end

    local BB = deps.getBlitbuffer()
    local gray_type = (type(bb) == "cdata" and BB) and BB.TYPE_BB8 or "BB8"
    local out = allocLikeBlitbuffer(deps, bb, info.w, info.h, gray_type, 1, false)

    if info.is_cdata and ffi then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local src_stride = info.stride
        local dst_stride = out.stride
        local bpp = info.bpp
        local r_off = has_bgr and 2 or 0
        local b_off = has_bgr and 0 or 2

        if bpp == 3 or bpp == 4 then
            for y = 0, info.raw_h - 1 do
                local srow = src_base + y * src_stride
                local drow = dst_base + y * dst_stride
                for x = 0, info.raw_w - 1 do
                    local off = x * bpp
                    drow[x] = math.floor((77 * srow[off + r_off] + 150 * srow[off + 1] + 29 * srow[off + b_off]) / 256)
                end
            end
        elseif type(out.blitFrom) == "function" then
            out:blitFrom(bb, 0, 0, 0, 0, info.w, info.h)
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local sstride = info.stride
        local dstride = out.stride
        local bpp = info.bpp
        local r_off = has_bgr and 2 or 0
        local b_off = has_bgr and 0 or 2
        for y = 0, info.h - 1 do
            local sbase = y * sstride
            local dbase = y * dstride
            for x = 0, info.w - 1 do
                if bpp >= 3 then
                    local off = sbase + x * bpp + 1
                    local r = sdata[off + r_off] or 0
                    local g = sdata[off + 1] or 0
                    local b = sdata[off + b_off] or 0
                    ddata[dbase + x + 1] = math.floor((77 * r + 150 * g + 29 * b) / 256)
                else
                    ddata[dbase + x + 1] = sdata[sbase + x * bpp + 1] or 0
                end
            end
        end
    end

    -- Explicitly free superseded Blitbuffer immediately.
    safeFree(bb)
    return out, true
end

local function cropBlitbuffer(deps, bb, rect)
    local info = inspectBlitbuffer(deps, bb)
    if not info or type(rect) ~= "table" then
        return bb, false
    end
    local rx = clampInt(rect.x or 0, 0, info.w - 1)
    local ry = clampInt(rect.y or 0, 0, info.h - 1)
    local rw = clampInt(rect.w or (info.w - rx), 1, info.w - rx)
    local rh = clampInt(rect.h or (info.h - ry), 1, info.h - ry)
    if rx == 0 and ry == 0 and rw == info.w and rh == info.h then
        return bb, false
    end

    if type(bb) == "table" and type(bb.crop) == "function" then
        local cropped = bb:crop(rx, ry, rw, rh)
        if type(cropped) ~= "nil" and cropped ~= bb then
            safeFree(bb)
            return cropped, true
        end
    end

    -- Tight row-by-row copy (avoids Blitbuffer viewport:copy() stride over-read past parent end).
    local out = allocLikeBlitbuffer(deps, bb, rw, rh, info.bb_type, info.bpp, info.is_rgb)
    if info.is_cdata and ffi then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local row_bytes = rw * info.bpp
        local x_byte = rx * info.bpp
        for y = 0, rh - 1 do
            ffi.copy(dst_base + y * out.stride, src_base + (ry + y) * info.stride + x_byte, row_bytes)
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local bpp = info.bpp
        local row_bytes = rw * bpp
        local x_byte = rx * bpp
        for y = 0, rh - 1 do
            local sbase = (ry + y) * info.stride + x_byte
            local dbase = y * out.stride
            for idx = 1, row_bytes do
                ddata[dbase + idx] = sdata[sbase + idx]
            end
        end
    end

    -- Explicitly free superseded Blitbuffer immediately.
    safeFree(bb)
    return out, true
end

--- Non-destructive Blitbuffer scaler (returns a newly allocated Blitbuffer, NEVER frees `bb`).
--- Uses box/area-averaging when downscaling and smooth bilinear interpolation when upscaling
--- (e.g. quadrant zoom fill-screen upscaling), safely respecting viewport stride & bounds.
-- @tparam BlitBuffer bb source Blitbuffer (remains owned by caller)
-- @tparam int dst_w
-- @tparam int dst_h
-- @treturn BlitBuffer|nil scaled_bb
local function scaleBlitbufferCopy(deps, bb, dst_w, dst_h)
    local info = inspectBlitbuffer(deps, bb)
    if not info then
        return nil
    end
    local tw = math.max(1, math.floor(tonumber(dst_w) or info.w))
    local th = math.max(1, math.floor(tonumber(dst_h) or info.h))

    -- Allow mock/test Blitbuffers to intercept scale via :scale(tw, th).
    if type(bb) == "table" and type(bb.scale) == "function" then
        return bb:scale(tw, th)
    end

    -- For rotated KOReader cdata BlitBuffers or exotic bpp (e.g. BB4/RGB565), delegate to native :scale().
    local sw, sh = info.w, info.h
    local bpp = info.bpp
    local rot = 0
    if info.is_cdata then
        local ok_rot, r = pcall(function()
            return type(bb.getRotation) == "function" and bb:getRotation() or 0
        end)
        if ok_rot and type(r) == "number" then
            rot = r
        end
    end
    if info.is_cdata and (rot ~= 0 or (bpp ~= 1 and bpp ~= 3 and bpp ~= 4)) then
        local ok_sc, scaled = pcall(function()
            return bb:scale(tw, th)
        end)
        if ok_sc and type(scaled) ~= "nil" then
            return scaled
        end
    end

    if info.is_cdata and ffi and bpp == 1 and rot == 0
        and tw <= sw and th <= sh and (tw < sw or th < sh) then
        local fast_out = FastGrayScaler.scaleDown(bb, tw, th, {
            bb_mod = deps.getBlitbuffer(),
        })
        if type(fast_out) ~= "nil" then
            return fast_out
        end
    end

    local out = allocLikeBlitbuffer(deps, bb, tw, th, info.bb_type, bpp, info.is_rgb)

    if info.is_cdata and ffi and (bpp == 1 or bpp == 3 or bpp == 4) then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local sstride = info.stride
        local dstride = out.stride

        if tw <= sw and th <= sh then
            -- Fast box/area-averaged downsampling for crisp manga lines & screentones.
            for dy = 0, th - 1 do
                local sy0 = math.floor(dy * sh / th)
                local sy1 = math.max(sy0 + 1, math.min(sh, math.floor((dy + 1) * sh / th)))
                local drow = dst_base + dy * dstride
                for dx = 0, tw - 1 do
                    local sx0 = math.floor(dx * sw / tw)
                    local sx1 = math.max(sx0 + 1, math.min(sw, math.floor((dx + 1) * sw / tw)))
                    local count = (sy1 - sy0) * (sx1 - sx0)
                    if bpp == 1 then
                        local acc = 0
                        for sy = sy0, sy1 - 1 do
                            local srow = src_base + sy * sstride
                            for sx = sx0, sx1 - 1 do
                                acc = acc + srow[sx]
                            end
                        end
                        drow[dx] = math.floor((acc + count * 0.5) / count)
                    else
                        local c0, c1, c2, c3 = 0, 0, 0, 0
                        for sy = sy0, sy1 - 1 do
                            local srow = src_base + sy * sstride
                            for sx = sx0, sx1 - 1 do
                                local off = sx * bpp
                                c0 = c0 + srow[off]
                                c1 = c1 + srow[off + 1]
                                c2 = c2 + srow[off + 2]
                                if bpp == 4 then
                                    c3 = c3 + srow[off + 3]
                                end
                            end
                        end
                        local doff = dx * bpp
                        drow[doff] = math.floor((c0 + count * 0.5) / count)
                        drow[doff + 1] = math.floor((c1 + count * 0.5) / count)
                        drow[doff + 2] = math.floor((c2 + count * 0.5) / count)
                        if bpp == 4 then
                            drow[doff + 3] = math.floor((c3 + count * 0.5) / count)
                        end
                    end
                end
            end
        else
            -- Smooth bilinear interpolation when upscaling (e.g. quadrant zoom on screen).
            -- Strictly clamps coordinates inside [0, sw-1] x [0, sh-1] for viewport safety.
            local max_sx = sw - 1
            local max_sy = sh - 1
            for dy = 0, th - 1 do
                local fy = (dy + 0.5) * sh / th - 0.5
                if fy < 0 then
                    fy = 0
                elseif fy > max_sy then
                    fy = max_sy
                end
                local y0 = math.floor(fy)
                local y1 = (y0 < max_sy) and (y0 + 1) or max_sy
                local wy = fy - y0
                local wy0 = 1.0 - wy
                local srow0 = src_base + y0 * sstride
                local srow1 = src_base + y1 * sstride
                local drow = dst_base + dy * dstride
                for dx = 0, tw - 1 do
                    local fx = (dx + 0.5) * sw / tw - 0.5
                    if fx < 0 then
                        fx = 0
                    elseif fx > max_sx then
                        fx = max_sx
                    end
                    local x0 = math.floor(fx)
                    local x1 = (x0 < max_sx) and (x0 + 1) or max_sx
                    local wx = fx - x0
                    local wx0 = 1.0 - wx
                    if bpp == 1 then
                        local top = srow0[x0] * wx0 + srow0[x1] * wx
                        local bot = srow1[x0] * wx0 + srow1[x1] * wx
                        drow[dx] = math.floor(top * wy0 + bot * wy + 0.5)
                    else
                        local o0 = x0 * bpp
                        local o1 = x1 * bpp
                        local doff = dx * bpp
                        for ch = 0, bpp - 1 do
                            local top = srow0[o0 + ch] * wx0 + srow0[o1 + ch] * wx
                            local bot = srow1[o0 + ch] * wx0 + srow1[o1 + ch] * wx
                            drow[doff + ch] = math.floor(top * wy0 + bot * wy + 0.5)
                        end
                    end
                end
            end
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local sstride = info.stride
        local dstride = out.stride
        for dy = 0, th - 1 do
            local sy = math.min(sh - 1, math.floor(dy * sh / th))
            local sbase = sy * sstride
            local dbase = dy * dstride
            for dx = 0, tw - 1 do
                local sx = math.min(sw - 1, math.floor(dx * sw / tw))
                local soff = sbase + sx * bpp + 1
                local doff = dbase + dx * bpp + 1
                for ch = 0, bpp - 1 do
                    ddata[doff + ch] = sdata[soff + ch] or 0
                end
            end
        end
    else
        local ok_sc, scaled = pcall(function()
            return type(bb.scale) == "function" and bb:scale(tw, th) or nil
        end)
        if not (ok_sc and type(scaled) ~= "nil") then
            local RenderImage = deps.safeRequire("ui/renderimage")
            if type(RenderImage) == "table" and type(RenderImage.scaleBlitBuffer) == "function" then
                ok_sc, scaled = pcall(RenderImage.scaleBlitBuffer, RenderImage, bb, tw, th, false)
            end
        end
        if ok_sc and type(scaled) ~= "nil" then
            safeFree(out)
            out = scaled
        end
    end

    return out
end

local function scaleBlitbuffer(deps, bb, dst_w, dst_h)
    local info = inspectBlitbuffer(deps, bb)
    if not info then
        return bb, false
    end
    local tw = math.max(1, math.floor(tonumber(dst_w) or info.w))
    local th = math.max(1, math.floor(tonumber(dst_h) or info.h))
    if tw == info.w and th == info.h then
        return bb, false
    end

    local out = scaleBlitbufferCopy(deps, bb, tw, th)
    if type(out) == "nil" or out == bb then
        return bb, false
    end

    -- Explicitly free superseded Blitbuffer immediately.
    safeFree(bb)
    return out, true
end

--- Non-destructive Blitbuffer rotation (returns newly allocated rotated Blitbuffer, NEVER frees `bb`).
local function rotateBlitbufferCopy(deps, bb, deg)
    local rot = normalizeRotation(deg)
    if rot == 0 or type(bb) == "nil" then
        return bb
    end

    if type(bb.rotatedCopy) == "function" then
        local ok_rot, rotated = pcall(bb.rotatedCopy, bb, rot)
        if ok_rot and type(rotated) ~= "nil" and rotated ~= bb then
            return rotated
        end
    end

    local info = inspectBlitbuffer(deps, bb)
    if not info then
        return nil
    end
    local sw, sh = info.w, info.h
    local dw = (rot == 90 or rot == 270) and sh or sw
    local dh = (rot == 90 or rot == 270) and sw or sh
    local out = allocLikeBlitbuffer(deps, bb, dw, dh, info.bb_type, info.bpp, info.is_rgb)

    if info.is_cdata and ffi and type(out.data) == "cdata" then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local bpp = info.bpp
        local sstride = info.stride
        local dstride = out.stride
        for sy = 0, sh - 1 do
            local srow = src_base + sy * sstride
            for sx = 0, sw - 1 do
                local dx, dy
                if rot == 90 then
                    dx = sh - 1 - sy
                    dy = sx
                elseif rot == 180 then
                    dx = sw - 1 - sx
                    dy = sh - 1 - sy
                else -- 270
                    dx = sy
                    dy = sw - 1 - sx
                end
                local soff = sx * bpp
                local doff = dy * dstride + dx * bpp
                for ch = 0, bpp - 1 do
                    dst_base[doff + ch] = srow[soff + ch]
                end
            end
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local bpp = info.bpp
        for sy = 0, sh - 1 do
            for sx = 0, sw - 1 do
                local dx, dy
                if rot == 90 then
                    dx = sh - 1 - sy
                    dy = sx
                elseif rot == 180 then
                    dx = sw - 1 - sx
                    dy = sh - 1 - sy
                else -- 270
                    dx = sy
                    dy = sw - 1 - sx
                end
                local soff = sy * info.stride + sx * bpp + 1
                local doff = dy * out.stride + dx * bpp + 1
                for ch = 0, bpp - 1 do
                    ddata[doff + ch] = sdata[soff + ch] or 0
                end
            end
        end
    end

    return out
end

local function rotateBlitbuffer(deps, bb, deg)
    local rot = normalizeRotation(deg)
    if rot == 0 or type(bb) == "nil" then
        return bb, false
    end

    local out = rotateBlitbufferCopy(deps, bb, rot)
    if type(out) == "nil" or out == bb then
        return bb, false
    end

    -- Explicitly free superseded Blitbuffer immediately.
    safeFree(bb)
    return out, true
end

-- ============================================================================
-- Public Pure Exports & Context-Bound Factory
-- ============================================================================

ImageTransforms.safeFree = safeFree
ImageTransforms.clampInt = clampInt
ImageTransforms.clampByte = clampByte
ImageTransforms.normalizeRotation = normalizeRotation
ImageTransforms.rgbToLuma = rgbToLuma

function ImageTransforms.create(deps)
    return {
        safeFree = safeFree,
        clampInt = clampInt,
        clampByte = clampByte,
        normalizeRotation = normalizeRotation,
        rgbToLuma = rgbToLuma,
        inspectBlitbuffer = function(bb)
            return inspectBlitbuffer(deps, bb)
        end,
        computeBudgetedTarget = function(src_w, src_h, target_bpp, is_high_ram, max_w, max_h, budget_opts)
            return computeBudgetedTarget(deps, src_w, src_h, target_bpp, is_high_ram, max_w, max_h, budget_opts)
        end,
        computeDisplayTarget = function(cur_bw, cur_bh, target_bpp, is_high_ram, fit_max_w, fit_max_h, scale_type, budget_opts)
            return computeDisplayTarget(
                deps, cur_bw, cur_bh, target_bpp, is_high_ram, fit_max_w, fit_max_h, scale_type, budget_opts
            )
        end,
        buildLevelsLut = function(opts)
            return buildLevelsLut(deps, opts)
        end,
        applyLutInPlace = function(bb, lut, opts)
            return applyLutInPlace(deps, bb, lut, opts)
        end,
        detectAutoCropRect = function(bb, opts)
            return detectAutoCropRect(deps, bb, opts)
        end,
        convertToGrayscale = function(bb, has_bgr)
            return convertToGrayscale(deps, bb, has_bgr)
        end,
        cropBlitbuffer = function(bb, rect)
            return cropBlitbuffer(deps, bb, rect)
        end,
        scaleBlitbufferCopy = function(bb, dst_w, dst_h)
            return scaleBlitbufferCopy(deps, bb, dst_w, dst_h)
        end,
        scaleBlitbuffer = function(bb, dst_w, dst_h)
            return scaleBlitbuffer(deps, bb, dst_w, dst_h)
        end,
        rotateBlitbufferCopy = function(bb, deg)
            return rotateBlitbufferCopy(deps, bb, deg)
        end,
        rotateBlitbuffer = function(bb, deg)
            return rotateBlitbuffer(deps, bb, deg)
        end,
    }
end

return ImageTransforms
