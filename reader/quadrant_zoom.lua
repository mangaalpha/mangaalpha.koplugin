-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Zero-copy Blitbuffer:viewport quadrant zoom (12% overlap band, RTL/LTR order)
-- and /raw HD local region upgrade controller (UD-03, UD-06).
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Quadrant zoom & Blitbuffer viewport patterns adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, commit 20be364, AGPL-3.0)
--   * KOReader (Copyright (C) KOReader Contributors, AGPL-3.0)
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

-- INVARIANT(§1.1)

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local dot_name = mod_name:gsub("/", ".")
        local ok_dot, mod_dot = pcall(require, dot_name)
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local ok_i18n, I18nMod = pcall(require, "ui.i18n")
local function _(s)
    local mod = package.loaded["ui.i18n"] or (ok_i18n and I18nMod) or nil
    if type(mod) == "table" and type(mod.t) == "function" then
        return mod.t(s)
    end
    return s
end

local ImagePipeline = safeRequire("reader/image_pipeline")

local QuadrantZoom = {}
QuadrantZoom.__index = QuadrantZoom

-- Locked by docs/DECISIONS.md (AT-09): quadrant overlap band.
QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO = 0.12

-- Release only owned viewport/HD handles; never free borrowed parent_bb.
local function safeFree(bb)
    if bb ~= nil and (type(bb) == "table" or type(bb) == "cdata") then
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

local function clamp01(v)
    if type(v) ~= "number" or v ~= v or v <= 0 then
        return 0.0
    end
    if v >= 1.0 then
        return 1.0
    end
    return v
end

local function normalizeRect01(rect, ref_w, ref_h)
    if type(rect) ~= "table" then
        return nil
    end
    local rx = tonumber(rect.x) or 0
    local ry = tonumber(rect.y) or 0
    local rw = tonumber(rect.w)
    local rh = tonumber(rect.h)
    if not rw or not rh or rw <= 0 or rh <= 0 then
        return nil
    end
    local is_norm = (rect.normalized == true)
        or (ref_w > 2 and ref_h > 2 and rx >= 0 and ry >= 0 and rx <= 1.0 and ry <= 1.0 and rw <= 1.0 and rh <= 1.0)
    if is_norm then
        local x0 = clamp01(rx)
        local y0 = clamp01(ry)
        local w0 = clamp01(math.min(rw, 1.0 - x0))
        local h0 = clamp01(math.min(rh, 1.0 - y0))
        if w0 <= 0 or h0 <= 0 then
            return nil
        end
        return { x = x0, y = y0, w = w0, h = h0 }
    end
    local sw = tonumber(rect.space_w) or ref_w
    local sh = tonumber(rect.space_h) or ref_h
    if not sw or not sh or sw <= 0 or sh <= 0 then
        return nil
    end
    local x0 = clamp01(rx / sw)
    local y0 = clamp01(ry / sh)
    local w0 = clamp01(math.min(rw / sw, 1.0 - x0))
    local h0 = clamp01(math.min(rh / sh, 1.0 - y0))
    if w0 <= 0 or h0 <= 0 then
        return nil
    end
    return { x = x0, y = y0, w = w0, h = h0 }
end

local function intersectNormRect(a, b)
    if not b then
        return a
    end
    local x0 = math.max(a.x, b.x)
    local y0 = math.max(a.y, b.y)
    local x1 = math.min(a.x + a.w, b.x + b.w)
    local y1 = math.min(a.y + a.h, b.y + b.h)
    if x1 <= x0 or y1 <= y0 then
        return a
    end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

local function composeNormRect(outer, inner)
    local fx = clamp01(outer.x + inner.x * outer.w)
    local fy = clamp01(outer.y + inner.y * outer.h)
    local fw = clamp01(math.min(inner.w * outer.w, 1.0 - fx))
    local fh = clamp01(math.min(inner.h * outer.h, 1.0 - fy))
    return { x = fx, y = fy, w = fw, h = fh }
end

--- Map a viewport rectangle in parent_bb coordinates back to full /raw original image coordinates,
--- inverting rotate_deg (0/90/180/270 matching KOReader Blitbuffer:rotatedCopy) and composing
--- half_rect, crop_rect, and auto_crop_rect recorded from decodeAndTransform.
function QuadrantZoom.mapViewportToRawRegion(current_rect, parent_w, parent_h, orig_w, orig_h, opts)
    local pw = math.max(1, math.floor(tonumber(parent_w) or 1))
    local ph = math.max(1, math.floor(tonumber(parent_h) or 1))
    local rw_orig = math.max(1, math.floor(tonumber(orig_w) or pw))
    local rh_orig = math.max(1, math.floor(tonumber(orig_h) or ph))

    local u = clamp01((tonumber(current_rect.x) or 0) / pw)
    local v = clamp01((tonumber(current_rect.y) or 0) / ph)
    local uw = clamp01((tonumber(current_rect.w) or pw) / pw)
    local vh = clamp01((tonumber(current_rect.h) or ph) / ph)

    local o = type(opts) == "table" and opts or {}
    local sm = type(o.source_meta) == "table" and o.source_meta or o
    local rot = math.floor(tonumber(sm.rotate_deg or o.rotate_deg) or 0) % 360
    if rot < 0 then
        rot = rot + 360
    end

    -- Step 1: Invert parent rotation back to pre-rotation cropped space [0, 1]^2.
    local pu, pv, puw, pvh
    if rot == 90 then
        pu = clamp01(1.0 - (v + vh))
        pv = u
        puw = vh
        pvh = uw
    elseif rot == 180 then
        pu = clamp01(1.0 - (u + uw))
        pv = clamp01(1.0 - (v + vh))
        puw = uw
        pvh = vh
    elseif rot == 270 then
        pu = v
        pv = clamp01(1.0 - (u + uw))
        puw = vh
        pvh = uw
    else
        pu, pv, puw, pvh = u, v, uw, vh
    end

    -- Step 2: Compose parent's source sub-rect in full /raw normalized [0, 1]^2 space.
    local ref_w = (tonumber(sm.orig_w) and tonumber(sm.orig_w) > 0) and tonumber(sm.orig_w) or rw_orig
    local ref_h = (tonumber(sm.orig_h) and tonumber(sm.orig_h) > 0) and tonumber(sm.orig_h) or rh_orig
    local src_box = { x = 0.0, y = 0.0, w = 1.0, h = 1.0 }

    local orig_crop_rect = sm.orig_crop_rect or o.orig_crop_rect
    if type(orig_crop_rect) == "table" then
        -- ImagePipeline.decodeAndTransform already maps fused half_rect + crop_rect + auto_crop
        -- into exact orig_w x orig_h coordinates (even when used_lowmem == true).
        src_box = intersectNormRect(src_box, normalizeRect01(orig_crop_rect, ref_w, ref_h))
    else
        local half_rect = sm.half_rect or o.half_rect
        if type(half_rect) == "table" then
            src_box = intersectNormRect(src_box, normalizeRect01(half_rect, ref_w, ref_h))
        end

        local strip_rect = sm.strip_crop_rect
        if type(strip_rect) == "table" then
            src_box = intersectNormRect(src_box, normalizeRect01(strip_rect, ref_w, ref_h))
        end

        local crop_rect = sm.crop_rect or o.crop_rect
        if type(crop_rect) == "table" then
            local crop_is_explicit_space = (crop_rect.normalized == true)
                or (tonumber(crop_rect.space_w) ~= nil and tonumber(crop_rect.space_h) ~= nil)
            if crop_is_explicit_space or sm.used_lowmem ~= true then
                src_box = intersectNormRect(src_box, normalizeRect01(crop_rect, ref_w, ref_h))
            end
        end

        local auto_crop_rect = sm.auto_crop_rect or o.auto_crop_rect
        if type(auto_crop_rect) == "table" then
            local norm_ac = normalizeRect01(auto_crop_rect, ref_w, ref_h)
            if norm_ac then
                if auto_crop_rect.relative == true then
                    src_box = composeNormRect(src_box, norm_ac)
                else
                    src_box = intersectNormRect(src_box, norm_ac)
                end
            end
        end
    end

    local final_norm = composeNormRect(src_box, { x = pu, y = pv, w = puw, h = pvh })

    local raw_x = clampInt(math.floor(final_norm.x * rw_orig + 0.5), 0, math.max(0, rw_orig - 1))
    local raw_y = clampInt(math.floor(final_norm.y * rh_orig + 0.5), 0, math.max(0, rh_orig - 1))
    local raw_w = clampInt(math.max(1, math.floor(final_norm.w * rw_orig + 0.5)), 1, math.max(1, rw_orig - raw_x))
    local raw_h = clampInt(math.max(1, math.floor(final_norm.h * rh_orig + 0.5)), 1, math.max(1, rh_orig - raw_y))

    return { x = raw_x, y = raw_y, w = raw_w, h = raw_h }
end

local function copyRect(r)
    if type(r) ~= "table" then
        return nil
    end
    return {
        x = r.x,
        y = r.y,
        w = r.w,
        h = r.h,
    }
end

-- ============================================================================
-- Pure Quadrant Geometry Calculator (RTL / LTR, >= 12% Overlap Band)
-- ============================================================================

--- Compute 4 ordered quadrant rectangles covering [0, img_w] x [0, img_h] with a shared
--- center overlap band >= overlap_ratio (default AT-09 = 0.12) to avoid splitting bubbles.
-- @tparam int img_w
-- @tparam int img_h
-- @tparam boolean rtl true: TR(1)->TL(2)->BR(3)->BL(4); false: TL(1)->TR(2)->BL(3)->BR(4)
-- @tparam number|nil overlap_ratio defaults to QUAD_ZOOM_OVERLAP_RATIO (0.12)
-- @treturn table array of 4 rects { x, y, w, h, index, label, corner }
function QuadrantZoom.computeQuadrantRects(img_w, img_h, rtl, overlap_ratio)
    local iw = math.floor(tonumber(img_w) or 0)
    local ih = math.floor(tonumber(img_h) or 0)
    if iw <= 0 or ih <= 0 then
        return {}
    end

    local ov = tonumber(overlap_ratio)
    if ov == nil then
        ov = QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO
    end
    if ov < 0 then
        ov = 0
    elseif ov > 0.9 then
        ov = 0.9
    end

    local qw = math.min(iw, math.max(1, math.ceil(iw * (0.5 + ov * 0.5) - 1e-9)))
    local qh = math.min(ih, math.max(1, math.ceil(ih * (0.5 + ov * 0.5) - 1e-9)))

    local right_x = math.max(0, iw - qw)
    local bottom_y = math.max(0, ih - qh)

    local top_left = {
        x = 0,
        y = 0,
        w = qw,
        h = qh,
        corner = "top_left",
        label = _("左上"),
    }
    local top_right = {
        x = right_x,
        y = 0,
        w = qw,
        h = qh,
        corner = "top_right",
        label = _("右上"),
    }
    local bottom_left = {
        x = 0,
        y = bottom_y,
        w = qw,
        h = qh,
        corner = "bottom_left",
        label = _("左下"),
    }
    local bottom_right = {
        x = right_x,
        y = bottom_y,
        w = qw,
        h = qh,
        corner = "bottom_right",
        label = _("右下"),
    }

    local ordered
    if rtl == true then
        ordered = { top_right, top_left, bottom_right, bottom_left }
    else
        ordered = { top_left, top_right, bottom_left, bottom_right }
    end

    for idx = 1, 4 do
        ordered[idx].index = idx
    end
    return ordered
end

-- ============================================================================
-- Stateful Quadrant & /raw HD Zoom Controller
-- ============================================================================

--- Create a stateful QuadrantZoom controller (usable standalone on top of stream_reader).
-- @tparam table|nil opts { rtl, overlap_ratio, image_pipeline }
-- @treturn QuadrantZoom
function QuadrantZoom.new(opts)
    local o = type(opts) == "table" and opts or {}
    local rtl_flag = (o.rtl == true) or (o.rtl == nil and o.is_rtl == true)
    local self = setmetatable({
        rtl = rtl_flag,
        overlap_ratio = tonumber(o.overlap_ratio) or QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO,
        image_pipeline = o.image_pipeline or ImagePipeline,
        parent_bb = nil, -- Borrowed reference ONLY; never freed by QuadrantZoom (INVARIANT §1.1).
        parent_w = 0,
        parent_h = 0,
        quadrants = nil,
        mode = "quadrant", -- "quadrant" | "panel"
        panel_mode = nil,
        auto_rotate_90 = false,
        current_index = nil,
        current_rect = nil,
        viewport_bb = nil, -- Owned zero-copy viewport handle (allocated == 0).
        hd_bb = nil, -- Owned /raw HD cropped Blitbuffer (must be explicitly freed).
        hd_region = nil,
        hd_meta = nil,
        is_hd = false,
        zoom_factor = 1.0,
        active = false,
    }, QuadrantZoom)
    return self
end

function QuadrantZoom:_releaseOwnedBuffers()
    -- Explicitly free owned HD buffer and viewport handle; NEVER touch parent_bb.
    if self.hd_bb ~= nil then
        safeFree(self.hd_bb)
        self.hd_bb = nil
    end
    if self.viewport_bb ~= nil then
        safeFree(self.viewport_bb)
        self.viewport_bb = nil
    end
    self.hd_region = nil
    self.hd_meta = nil
    self.is_hd = false
end

function QuadrantZoom:_bindViewport(rect)
    if self.parent_bb == nil or type(self.parent_bb.viewport) ~= "function" then
        return nil, "parent Blitbuffer missing viewport()"
    end
    self:_releaseOwnedBuffers()

    local rx = clampInt(rect.x, 0, math.max(0, self.parent_w - 1))
    local ry = clampInt(rect.y, 0, math.max(0, self.parent_h - 1))
    local rw = clampInt(rect.w, 1, math.max(1, self.parent_w - rx))
    local rh = clampInt(rect.h, 1, math.max(1, self.parent_h - ry))

    self.current_rect = { x = rx, y = ry, w = rw, h = rh }
    self.zoom_factor = self.parent_w / math.max(1, rw)
    self.viewport_bb = self.parent_bb:viewport(rx, ry, rw, rh)
    return self.viewport_bb, copyRect(self.current_rect)
end

--- Open quadrant zoom on a borrowed parent Blitbuffer using zero-copy viewport().
-- @tparam BlitBuffer parent_bb borrowed parent buffer (must outlive open viewport; INVARIANT §1.1)
-- @tparam int|nil start_index 1..4 (defaults to 1)
-- @tparam table|nil opts { rtl, overlap_ratio }
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|nil rect
function QuadrantZoom:openQuadrant(parent_bb, start_index, opts)
    if parent_bb == nil then
        return nil, "parent Blitbuffer required"
    end
    if type(parent_bb.getWidth) ~= "function" or type(parent_bb.getHeight) ~= "function"
        or type(parent_bb.viewport) ~= "function" then
        return nil, "parent Blitbuffer missing required geometry/viewport methods"
    end

    local pw = math.floor(tonumber(parent_bb:getWidth()) or 0)
    local ph = math.floor(tonumber(parent_bb:getHeight()) or 0)
    if pw <= 0 or ph <= 0 then
        return nil, "invalid parent Blitbuffer dimensions"
    end

    -- Release any previously owned viewport/HD buffers before switching borrowed parent.
    self:_releaseOwnedBuffers()

    local o = type(opts) == "table" and opts or {}
    if o.rtl ~= nil then
        self.rtl = (o.rtl == true)
    elseif o.is_rtl ~= nil then
        self.rtl = (o.is_rtl == true)
    end
    if o.overlap_ratio ~= nil then
        self.overlap_ratio = tonumber(o.overlap_ratio) or QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO
    end

    self.parent_bb = parent_bb
    self.parent_w = pw
    self.parent_h = ph
    self.quadrants = QuadrantZoom.computeQuadrantRects(pw, ph, self.rtl, self.overlap_ratio)
    self.mode = "quadrant"
    self.panel_mode = nil
    self.auto_rotate_90 = false
    self.active = true

    return self:selectQuadrant(start_index or 1)
end

--- Open an arbitrary panel region on a borrowed parent Blitbuffer using zero-copy viewport().
--- Pre-computes traditional quadrants so nextQuadrant/prevQuadrant or switch-to-quadrant
--- transitions smoothly to 1->2->3->4 without reopening parent_bb (UD-06, INVARIANT §1.1).
-- @tparam BlitBuffer parent_bb borrowed parent buffer (must outlive open viewport)
-- @tparam table rect { x, y, w, h } in parent_bb coordinates
-- @tparam table|nil opts { rtl, is_rtl, overlap_ratio, panel_mode, rotate_90 }
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|nil rect
function QuadrantZoom:openRegion(parent_bb, rect, opts)
    if parent_bb == nil then
        return nil, "parent Blitbuffer required"
    end
    if type(rect) ~= "table" then
        return nil, "region rect required"
    end
    if type(parent_bb.getWidth) ~= "function" or type(parent_bb.getHeight) ~= "function"
        or type(parent_bb.viewport) ~= "function" then
        return nil, "parent Blitbuffer missing required geometry/viewport methods"
    end

    local pw = math.floor(tonumber(parent_bb:getWidth()) or 0)
    local ph = math.floor(tonumber(parent_bb:getHeight()) or 0)
    if pw <= 0 or ph <= 0 then
        return nil, "invalid parent Blitbuffer dimensions"
    end

    -- Release any previously owned viewport/HD buffers before switching borrowed parent.
    self:_releaseOwnedBuffers()

    local o = type(opts) == "table" and opts or {}
    if o.rtl ~= nil then
        self.rtl = (o.rtl == true)
    elseif o.is_rtl ~= nil then
        self.rtl = (o.is_rtl == true)
    end
    if o.overlap_ratio ~= nil then
        self.overlap_ratio = tonumber(o.overlap_ratio) or QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO
    end

    self.parent_bb = parent_bb
    self.parent_w = pw
    self.parent_h = ph
    self.quadrants = QuadrantZoom.computeQuadrantRects(pw, ph, self.rtl, self.overlap_ratio)
    self.mode = "panel"
    self.panel_mode = o.panel_mode or "panel"
    self.auto_rotate_90 = (o.rotate_90 == true)
    self.current_index = nil
    self.active = true

    return self:_bindViewport(rect)
end

--- Switch directly to quadrant 1..4, releasing previous viewport/HD buffers first.
-- @tparam int idx 1..4
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|nil rect
function QuadrantZoom:selectQuadrant(idx)
    if not self.active or self.parent_bb == nil or type(self.quadrants) ~= "table" or #self.quadrants ~= 4 then
        return nil, "quadrant zoom not open"
    end
    local q_idx = clampInt(idx or 1, 1, 4)
    local q = self.quadrants[q_idx]
    self.mode = "quadrant"
    self.panel_mode = nil
    self.auto_rotate_90 = false
    self.current_index = q_idx
    return self:_bindViewport(q)
end

--- Step forward through quadrants 1 -> 2 -> 3 -> 4 (bound to page-forward keys).
--- When in panel zoom mode (current_index == nil), smoothly transitions into quadrant 1.
-- @tparam table|nil opts { wrap = boolean }
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|string rect or "boundary_end" when already at quadrant 4 without wrap
-- @treturn int|nil new_index
function QuadrantZoom:nextQuadrant(opts)
    if not self.active then
        return nil, "quadrant zoom not open"
    end
    if self.mode == "panel" or not self.current_index then
        local vp, rect = self:selectQuadrant(1)
        return vp, rect, self.current_index
    end
    local wrap = type(opts) == "table" and (opts.wrap == true)
    if self.current_index >= 4 then
        if wrap then
            local vp, rect = self:selectQuadrant(1)
            return vp, rect, self.current_index
        end
        return nil, "boundary_end"
    end
    local vp, rect = self:selectQuadrant(self.current_index + 1)
    return vp, rect, self.current_index
end

--- Step backward through quadrants 4 -> 3 -> 2 -> 1 (bound to page-back keys).
--- When in panel zoom mode (current_index == nil), smoothly transitions into quadrant 4.
-- @tparam table|nil opts { wrap = boolean }
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|string rect or "boundary_start" when already at quadrant 1 without wrap
-- @treturn int|nil new_index
function QuadrantZoom:prevQuadrant(opts)
    if not self.active then
        return nil, "quadrant zoom not open"
    end
    if self.mode == "panel" or not self.current_index then
        local vp, rect = self:selectQuadrant(4)
        return vp, rect, self.current_index
    end
    local wrap = type(opts) == "table" and (opts.wrap == true)
    if self.current_index <= 1 then
        if wrap then
            local vp, rect = self:selectQuadrant(4)
            return vp, rect, self.current_index
        end
        return nil, "boundary_start"
    end
    local vp, rect = self:selectQuadrant(self.current_index - 1)
    return vp, rect, self.current_index
end

--- Pan current viewport rectangle by (dx, dy), strictly clamped inside [0, parent_w] x [0, parent_h].
-- @tparam number dx
-- @tparam number dy
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|nil rect
function QuadrantZoom:panBy(dx, dy)
    if not self.active or self.parent_bb == nil or type(self.current_rect) ~= "table" then
        return nil, "quadrant zoom not open"
    end
    local r = self.current_rect
    local step_x = math.floor((tonumber(dx) or 0) + 0.5)
    local step_y = math.floor((tonumber(dy) or 0) + 0.5)

    local max_x = math.max(0, self.parent_w - r.w)
    local max_y = math.max(0, self.parent_h - r.h)
    local nx = clampInt(r.x + step_x, 0, max_x)
    local ny = clampInt(r.y + step_y, 0, max_y)

    return self:_bindViewport({ x = nx, y = ny, w = r.w, h = r.h })
end

--- Zoom current viewport rectangle around its center by factor (> 1 zooms in, < 1 zooms out).
-- @tparam number factor positive zoom multiplier
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|nil rect
function QuadrantZoom:zoomBy(factor)
    if not self.active or self.parent_bb == nil or type(self.current_rect) ~= "table" then
        return nil, "quadrant zoom not open"
    end
    local f = tonumber(factor)
    if not f or f <= 0 then
        return nil, "zoom factor must be positive"
    end

    local r = self.current_rect
    local cx = r.x + r.w * 0.5
    local cy = r.y + r.h * 0.5

    local min_w = math.min(self.parent_w, math.max(1, math.min(32, math.floor(self.parent_w / 8))))
    local min_h = math.min(self.parent_h, math.max(1, math.min(32, math.floor(self.parent_h / 8))))

    local target_w = clampInt(math.floor(r.w / f + 0.5), min_w, self.parent_w)
    local target_h = clampInt(math.floor(r.h / f + 0.5), min_h, self.parent_h)

    local nx = clampInt(math.floor(cx - target_w * 0.5 + 0.5), 0, math.max(0, self.parent_w - target_w))
    local ny = clampInt(math.floor(cy - target_h * 0.5 + 0.5), 0, math.max(0, self.parent_h - target_h))

    return self:_bindViewport({ x = nx, y = ny, w = target_w, h = target_h })
end

--- Upgrade current normalized viewport to 1:1 /raw HD partial decode via ImagePipeline.decodeRegionCrop.
--- Explicitly frees any previously held hd_bb before replacing (INVARIANT §1.1).
-- @tparam string raw_bytes raw original page bytes from /raw endpoint
-- @tparam int|nil orig_w original raw image width (auto-probed if omitted)
-- @tparam int|nil orig_h original raw image height (auto-probed if omitted)
-- @tparam table|nil opts forwarded to ImagePipeline.decodeRegionCrop
-- @treturn BlitBuffer|nil hd_bb
-- @treturn table|nil meta
-- @treturn string|nil err
function QuadrantZoom:upgradeToRaw(raw_bytes, orig_w, orig_h, opts)
    if not self.active or self.parent_bb == nil or type(self.current_rect) ~= "table" then
        return nil, nil, "quadrant zoom not open"
    end
    if type(raw_bytes) ~= "string" or #raw_bytes == 0 then
        return nil, nil, "empty raw bytes"
    end
    local pipeline = self.image_pipeline
    if type(pipeline) ~= "table" or type(pipeline.decodeRegionCrop) ~= "function" then
        return nil, nil, "ImagePipeline.decodeRegionCrop unavailable"
    end

    local rw_orig = math.floor(tonumber(orig_w) or 0)
    local rh_orig = math.floor(tonumber(orig_h) or 0)
    if (rw_orig <= 0 or rh_orig <= 0) and type(pipeline.probeDimensions) == "function" then
        local pw, ph = pipeline.probeDimensions(raw_bytes)
        if rw_orig <= 0 then rw_orig = pw or 0 end
        if rh_orig <= 0 then rh_orig = ph or 0 end
    end
    if rw_orig <= 0 then rw_orig = self.parent_w end
    if rh_orig <= 0 then rh_orig = self.parent_h end

    local raw_region = QuadrantZoom.mapViewportToRawRegion(
        self.current_rect,
        self.parent_w,
        self.parent_h,
        rw_orig,
        rh_orig,
        opts
    )
    local crop_opts = nil
    if type(opts) == "table" then
        crop_opts = {}
        for k, v in pairs(opts) do
            if k ~= "source_meta" and k ~= "auto_crop_rect" and k ~= "strip_crop_rect" then
                crop_opts[k] = v
            end
        end
    end
    local hd_bb, meta, err = pipeline.decodeRegionCrop(raw_bytes, raw_region, crop_opts)
    if not hd_bb then
        return nil, nil, err or "HD region decode failed"
    end

    -- Explicitly free previous hd_bb before replacing.
    if self.hd_bb ~= nil and self.hd_bb ~= hd_bb then
        safeFree(self.hd_bb)
    end
    self.hd_bb = hd_bb
    self.hd_region = raw_region
    self.hd_meta = meta
    self.is_hd = true
    self.zoom_factor = rw_orig / math.max(1, raw_region.w)

    return hd_bb, meta, nil
end

--- Return currently displayed Blitbuffer (HD crop if upgraded, otherwise zero-copy viewport).
function QuadrantZoom:getCurrentBlitbuffer()
    if not self.active then
        return nil
    end
    if self.is_hd and self.hd_bb ~= nil then
        return self.hd_bb
    end
    return self.viewport_bb
end

--- Return a copy of the active viewport rectangle in parent_bb coordinates.
function QuadrantZoom:getCurrentRect()
    if not self.active or type(self.current_rect) ~= "table" then
        return nil
    end
    return copyRect(self.current_rect)
end

--- Return concise status badge text (e.g. "象限 1/4", "HD 原图 2.0x", "分镜放大", "分镜 HD 原图 2.0x").
function QuadrantZoom:getStatusText()
    if not self.active then
        return ""
    end
    if self.mode == "panel" then
        if self.is_hd then
            return string.format(_("分镜 HD 原图 %.1fx"), self.zoom_factor or 1.0)
        end
        return _("分镜放大")
    end
    if self.is_hd then
        return string.format(_("HD 原图 %.1fx"), self.zoom_factor or 1.0)
    end
    if self.current_index then
        return string.format(_("象限 %d/4"), self.current_index)
    end
    return string.format("%.1fx", self.zoom_factor or 1.0)
end

--- Close zoom session and explicitly free owned viewport_bb and hd_bb (NEVER freeing borrowed parent_bb).
function QuadrantZoom:close()
    self:_releaseOwnedBuffers()
    -- Clear borrowed reference only; caller retains ownership of parent_bb.
    self.parent_bb = nil
    self.parent_w = 0
    self.parent_h = 0
    self.quadrants = nil
    self.mode = "quadrant"
    self.panel_mode = nil
    self.auto_rotate_90 = false
    self.current_index = nil
    self.current_rect = nil
    self.zoom_factor = 1.0
    self.active = false
end

return QuadrantZoom
