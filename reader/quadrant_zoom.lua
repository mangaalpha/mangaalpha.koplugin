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

local gettext_mod = safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local ImagePipeline = safeRequire("reader/image_pipeline")

local QuadrantZoom = {}
QuadrantZoom.__index = QuadrantZoom

-- Locked by docs/DECISIONS.md (AT-09): quadrant overlap band.
QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO = 0.12

-- INVARIANT(§1.1): Release only owned viewport/HD handles; never free borrowed parent_bb.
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
    -- INVARIANT(§1.1): Explicitly free owned HD buffer and viewport handle; NEVER touch parent_bb.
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
    self.active = true

    return self:selectQuadrant(start_index or 1)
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
    self.current_index = q_idx
    return self:_bindViewport(q)
end

--- Step forward through quadrants 1 -> 2 -> 3 -> 4 (bound to page-forward keys).
-- @tparam table|nil opts { wrap = boolean }
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|string rect or "boundary_end" when already at quadrant 4 without wrap
-- @treturn int|nil new_index
function QuadrantZoom:nextQuadrant(opts)
    if not self.active or not self.current_index then
        return nil, "quadrant zoom not open"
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
-- @tparam table|nil opts { wrap = boolean }
-- @treturn BlitBuffer|nil viewport_bb
-- @treturn table|string rect or "boundary_start" when already at quadrant 1 without wrap
-- @treturn int|nil new_index
function QuadrantZoom:prevQuadrant(opts)
    if not self.active or not self.current_index then
        return nil, "quadrant zoom not open"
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

    local r = self.current_rect
    local norm_x = r.x / math.max(1, self.parent_w)
    local norm_y = r.y / math.max(1, self.parent_h)
    local norm_w = r.w / math.max(1, self.parent_w)
    local norm_h = r.h / math.max(1, self.parent_h)

    local raw_x = clampInt(math.floor(norm_x * rw_orig + 0.5), 0, math.max(0, rw_orig - 1))
    local raw_y = clampInt(math.floor(norm_y * rh_orig + 0.5), 0, math.max(0, rh_orig - 1))
    local raw_w = clampInt(math.max(1, math.floor(norm_w * rw_orig + 0.5)), 1, math.max(1, rw_orig - raw_x))
    local raw_h = clampInt(math.max(1, math.floor(norm_h * rh_orig + 0.5)), 1, math.max(1, rh_orig - raw_y))

    local raw_region = { x = raw_x, y = raw_y, w = raw_w, h = raw_h }
    local hd_bb, meta, err = pipeline.decodeRegionCrop(raw_bytes, raw_region, opts)
    if not hd_bb then
        return nil, nil, err or "HD region decode failed"
    end

    -- INVARIANT(§1.1): Explicitly free previous hd_bb before replacing.
    if self.hd_bb ~= nil and self.hd_bb ~= hd_bb then
        safeFree(self.hd_bb)
    end
    self.hd_bb = hd_bb
    self.hd_region = raw_region
    self.hd_meta = meta
    self.is_hd = true
    self.zoom_factor = rw_orig / math.max(1, raw_w)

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

--- Return concise status badge text (e.g. "象限 1/4" or "HD 原图 2.0x").
function QuadrantZoom:getStatusText()
    if not self.active then
        return ""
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
    -- INVARIANT(§1.1): Clear borrowed reference only; caller retains ownership of parent_bb.
    self.parent_bb = nil
    self.parent_w = 0
    self.parent_h = 0
    self.quadrants = nil
    self.current_index = nil
    self.current_rect = nil
    self.zoom_factor = 1.0
    self.active = false
end

return QuadrantZoom
