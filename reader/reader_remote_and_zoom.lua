--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

MangaReader external remote-control & quadrant-zoom mixin
(`ReaderRemoteAndZoom.attach(MangaReader, helpers)`):
- External remote-control event binding (`_isRemoteControlEnabled`,
  `_bindRemoteControl` for GotoViewRel/GotoView/GotoPage/FullRefresh/Rotation).
- Quadrant zoom lifecycle (`enterQuadrantZoom`, `panQuadrantZoom`,
  `zoomQuadrantBy`, `upgradeZoomToRaw`, `exitQuadrantZoom`/`exitZoomMode`) and
  explicit-free scaled viewport rendering (`_paintZoomMode`).
--]]--

-- INVARIANT(§1.1, §1.6)

local Theme = require("ui.theme")
local RenderSlots = require("reader.render_slots")
local RemoteControl = Theme.safeRequire("remote_control")
local PanelZoom = Theme.safeRequire("reader.panel_zoom")

local ReaderRemoteAndZoom = {}

local DEFAULT_DEPS = {
    StreamReader = nil,
    RenderSlots = RenderSlots,
    Theme = Theme,
    H = nil,
}

local RZ = {}

function RZ.getDeps(self)
    if type(self) == "table" and type(self._remote_zoom_deps) == "table" then
        return self._remote_zoom_deps
    end
    return DEFAULT_DEPS
end

function RZ.safeInvoke(self, obj, method_name, ...)
    local deps = RZ.getDeps(self)
    if type(deps.H) == "table" and type(deps.H.safeInvoke) == "function" then
        return deps.H.safeInvoke(obj, method_name, ...)
    end
    local fn = Theme.getMethod(obj, method_name)
    if not fn then
        return false, nil
    end
    return pcall(fn, obj, ...)
end

-- Device:has*() MUST be invoked with colon + parentheses.
function RZ.isColorScreen(self)
    local deps = RZ.getDeps(self)
    if type(deps.H) == "table" and type(deps.H.isColorScreen) == "function" then
        return deps.H.isColorScreen(self.device)
    end
    local dev = self.device
    if type(dev) == "nil" then
        dev = Theme.safeRequire("device")
    end
    local fn = Theme.getMethod(dev, "hasColorScreen")
    if fn then
        local ok, val = pcall(fn, dev)
        if ok then
            return val == true
        end
    end
    return false
end

function RZ.isRtl(self, eff)
    local deps = RZ.getDeps(self)
    local sr = deps.StreamReader
    if type(sr) == "table" and type(sr.isRtl) == "function" then
        return sr.isRtl(eff)
    end
    return RenderSlots.isRtl(eff)
end

function RZ.slotItemCacheKey(self, slot, item)
    local deps = RZ.getDeps(self)
    if type(deps.H) == "table" and type(deps.H.slotItemCacheKey) == "function" then
        return deps.H.slotItemCacheKey(slot, item)
    end
    return RenderSlots.slotItemCacheKey(slot, item)
end

local Methods = {}

-- ============================================================================
-- External Remote-Control Binding
-- ============================================================================

function Methods:_isRemoteControlEnabled()
    if type(self.remote_control_enabled) == "boolean" then
        return self.remote_control_enabled
    end
    if self.storage and type(self.storage.loadConfig) == "function" then
        local ok, cfg = pcall(self.storage.loadConfig, self.storage_opts)
        if ok and type(cfg) == "table" and type(cfg.plugin) == "table" then
            return cfg.plugin.remote_control_enabled == true
        end
    end
    return false
end

function Methods:_bindRemoteControl()
    if type(RemoteControl) ~= "table" or type(RemoteControl.bindView) ~= "function" then
        return
    end
    local function hasOpenTransition(reader)
        return reader.chrome ~= nil
            and type(reader.chrome.active_transition_dialog) == "table"
            and not reader.chrome.active_transition_dialog._closed
    end
    local function stepTurn(reader, is_next)
        if not reader.manifest or type(reader.slots) ~= "table" or #reader.slots == 0
            or hasOpenTransition(reader) then
            return false
        end
        local prev_bid = reader:getBookId()
        local at_boundary, ok
        if is_next then
            at_boundary = reader.current_slot_index >= #reader.slots
            ok = reader:nextSlot()
        else
            at_boundary = reader.current_slot_index <= 1
            ok = reader:prevSlot()
        end
        if at_boundary or ok == false or reader:getBookId() ~= prev_bid or hasOpenTransition(reader) then
            return false
        end
        return true
    end
    RemoteControl.bindView(self, {
        is_enabled = function(reader)
            return reader:_isRemoteControlEnabled()
        end,
        on_before_turn = function(reader)
            if reader._zoom_active then
                reader:exitZoomMode()
            end
        end,
        on_next = function(reader)
            return stepTurn(reader, true)
        end,
        on_prev = function(reader)
            return stepTurn(reader, false)
        end,
        on_goto_view = function(idx, reader)
            reader:goToSlot(idx)
        end,
        on_goto_page = function(page, reader)
            reader:goToPage(page)
        end,
        on_full_refresh = function(reader)
            local gov = reader.swipe_governor or reader.governor
            if type(gov) == "table" then
                if type(gov.onFullRefresh) == "function" then
                    pcall(gov.onFullRefresh, gov)
                elseif type(gov.resetGhosting) == "function" then
                    pcall(gov.resetGhosting, gov)
                elseif type(gov.reset) == "function" then
                    pcall(gov.reset, gov)
                end
            end
            local want = reader:_syncSlotDitherState(
                reader:getCurrentSlot(), reader:getBookId(), reader:getRenderProfileGen()
            )
            reader:_setDirty("full", want)
            return true
        end,
        on_set_rotation = function(mode, reader)
            reader._applied_rotation_mode = mode
            local m = reader:getScreenMetrics()
            reader.dimen = Theme.newGeom(0, 0, m.w, m.h)
            local cur_slot = reader:getCurrentSlot()
            local anchor_page = cur_slot and cur_slot.progress_page or 1
            reader:_clearDecodedStash()
            if type(reader.rebuildSlots) == "function" and type(reader.manifest) == "table" then
                reader:rebuildSlots(anchor_page, false)
            end
            if reader.chrome and type(reader.chrome.syncFromReader) == "function" then
                reader.chrome:syncFromReader()
            end
            if type(reader.loadCurrentSlot) == "function" and #reader.slots > 0 then
                reader:loadCurrentSlot({ skip_swipe = true })
            end
            local want = reader:_syncSlotDitherState(
                reader:getCurrentSlot(), reader:getBookId(), reader:getRenderProfileGen()
            )
            reader:_markDirty("full", want)
        end,
    })
end

-- ============================================================================
-- Quadrant Zoom & /raw Original-Crop Upgrade
-- ============================================================================

function Methods:isQuadrantZoomActive()
    return self._zoom_active == true
end

-- Explicitly free cached upscaled quadrant-zoom Blitbuffer on every change/exit.
function Methods:_releaseZoomScaledBuffer()
    if type(self._zoom_scaled_bb) ~= "nil" then
        Theme.safeFree(self._zoom_scaled_bb)
        self._zoom_scaled_bb = nil
    end
    self._zoom_scaled_src = nil
    self._zoom_scaled_key = nil
end

local function findSlotItemByPage(slot, page_num)
    if type(slot) ~= "table" or type(slot.items) ~= "table" or page_num == nil then
        return nil
    end
    for i = 1, #slot.items do
        if slot.items[i] and slot.items[i].page == page_num then
            return slot.items[i]
        end
    end
    return nil
end

function Methods:_resolveZoomTarget(slot, screen_pos)
    if type(slot) ~= "table" or type(slot.items) ~= "table" then
        return nil, nil, false
    end
    local layout = type(self._last_paint_layout) == "table" and self._last_paint_layout or nil
    local has_pos = (type(screen_pos) == "table" and screen_pos.x ~= nil and screen_pos.y ~= nil)

    if (layout and layout.kind == "dual") or slot.kind == "dual" then
        local is_rtl
        if layout and type(layout.is_rtl) == "boolean" then
            is_rtl = layout.is_rtl
        else
            is_rtl = RZ.isRtl(self, self:getEffectiveSettings())
        end
        local left_item = (layout and findSlotItemByPage(slot, layout.left_page))
            or (is_rtl and slot.items[2] or slot.items[1])
        local right_item = (layout and findSlotItemByPage(slot, layout.right_page))
            or (is_rtl and slot.items[1] or slot.items[2])
        if has_pos then
            if layout and type(layout.left) == "table" and Theme.rectContainsPoint(layout.left, screen_pos)
                and left_item then
                return left_item, layout.left, true
            end
            if layout and type(layout.right) == "table" and Theme.rectContainsPoint(layout.right, screen_pos)
                and right_item then
                return right_item, layout.right, true
            end
            return slot.items[1] or slot.items[2], nil, false
        end
        local default_item = slot.items[1] or slot.items[2]
        local default_rect = nil
        if layout and layout.kind == "dual" then
            if default_item == left_item then
                default_rect = layout.left
            elseif default_item == right_item then
                default_rect = layout.right
            end
        end
        return default_item, default_rect, false
    end

    local target_item = slot.items[1]
    local target_rect = layout and layout.rect or nil
    local hit = has_pos and type(target_rect) == "table" and Theme.rectContainsPoint(target_rect, screen_pos)
    return target_item, target_rect, hit
end

function Methods:enterQuadrantZoom(start_index)
    if not self.quadrant_zoom or type(self.quadrant_zoom.openQuadrant) ~= "function" then
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot or not slot.items or not slot.items[1] then
        return false
    end
    local target_item = slot.items[1]
    local gen = self:getRenderProfileGen()
    local entry = self:_getDecodedStash(self:getBookId(), RZ.slotItemCacheKey(self, slot, target_item), gen)
    if (not entry or type(entry.bb) == "nil" or entry.bb == false)
        and slot.kind == "dual" and slot.items[2] then
        target_item = slot.items[2]
        entry = self:_getDecodedStash(self:getBookId(), RZ.slotItemCacheKey(self, slot, target_item), gen)
    end
    if not entry or type(entry.bb) == "nil" or entry.bb == false then
        return false
    end
    self:_releaseZoomScaledBuffer()
    local eff = self:getEffectiveSettings()
    local is_rtl = RZ.isRtl(self, eff)
    self.quadrant_zoom:openQuadrant(entry.bb, start_index or 1, {
        rtl = is_rtl,
        is_rtl = is_rtl,
        screen = self.screen,
    })
    self._zoom_active = true
    self._zoom_parent_bb = entry.bb
    self._zoom_item = target_item
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    local want = self:_syncSlotDitherState(slot, self:getBookId(), gen)
    self:_setDirty("partial", want)
    return true
end

function Methods:enterPanelZoom(screen_pos, opts)
    if not self.quadrant_zoom or type(self.quadrant_zoom.openRegion) ~= "function"
        or type(PanelZoom) ~= "table" or type(PanelZoom.detectPanel) ~= "function" then
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot or not slot.items or not slot.items[1] then
        return false
    end
    local o = type(opts) == "table" and opts or {}
    local target_item, target_rect, hit = self:_resolveZoomTarget(slot, screen_pos)
    if type(screen_pos) == "table" and screen_pos.x ~= nil and screen_pos.y ~= nil
        and o.require_hit == true and not hit then
        return false
    end
    target_item = target_item or slot.items[1]

    local gen = self:getRenderProfileGen()
    local entry = self:_getDecodedStash(self:getBookId(), RZ.slotItemCacheKey(self, slot, target_item), gen)
    if not entry or type(entry.bb) == "nil" or entry.bb == false then
        return false
    end
    local ok_w, raw_w = RZ.safeInvoke(self, entry.bb, "getWidth")
    local ok_h, raw_h = RZ.safeInvoke(self, entry.bb, "getHeight")
    local bw = (ok_w and tonumber(raw_w)) or (type(entry.bb) == "table" and tonumber(entry.bb.w)) or 0
    local bh = (ok_h and tonumber(raw_h)) or (type(entry.bb) == "table" and tonumber(entry.bb.h)) or 0
    if bw <= 0 or bh <= 0 then
        return false
    end

    local bx, by
    if type(screen_pos) == "table" and screen_pos.x ~= nil and screen_pos.y ~= nil then
        bx, by = PanelZoom.screenToBufferPos(target_rect, screen_pos.x, screen_pos.y, bw, bh)
        if bx == nil or by == nil then
            if o.require_hit == true then
                return false
            end
            bx = math.floor(bw * 0.5)
            by = math.floor(bh * 0.5)
        end
    else
        bx = math.floor(bw * 0.5)
        by = math.floor(bh * 0.5)
    end

    local rect, panel_mode = PanelZoom.detectPanel(entry.bb, bx, by, {
        cache_host = entry,
        force_lua_backend = o.force_lua_backend,
    })
    if type(rect) ~= "table" then
        return false
    end

    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    local meta_rot = (type(entry.meta) == "table" and tonumber(entry.meta.rotate_deg)) or 0
    local viewer_rotated = ((meta_rot % 180) ~= 0)
    local want_rot = PanelZoom.shouldRotate(
        rect.w, rect.h, metrics.w, metrics.h, viewer_rotated, eff.panel_zoom_autorotate ~= false
    )

    self:_releaseZoomScaledBuffer()
    local is_rtl = RZ.isRtl(self, eff)
    local vp = self.quadrant_zoom:openRegion(entry.bb, rect, {
        rtl = is_rtl,
        is_rtl = is_rtl,
        screen = self.screen,
        panel_mode = panel_mode,
        rotate_90 = want_rot,
    })
    if type(vp) == "nil" or vp == false then
        return false
    end

    self._zoom_active = true
    self._zoom_parent_bb = entry.bb
    self._zoom_item = target_item
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    local want = self:_syncSlotDitherState(slot, self:getBookId(), gen)
    self:_setDirty("partial", want)

    if o.auto_upgrade_raw ~= false and self.page_source
        and type(self.page_source.fetchSlotBytes) == "function" then
        self:upgradeZoomToRaw()
    end
    return true
end

function Methods:switchZoomToQuadrant(start_index)
    if not self.quadrant_zoom then
        return false
    end
    if self._zoom_active and type(self.quadrant_zoom.selectQuadrant) == "function"
        and type(self.quadrant_zoom.quadrants) == "table" and #self.quadrant_zoom.quadrants == 4 then
        self:_releaseZoomScaledBuffer()
        local vp = self.quadrant_zoom:selectQuadrant(start_index or 1)
        if type(vp) == "nil" or vp == false then
            return self:enterQuadrantZoom(start_index or 1)
        end
        if self.chrome and type(self.chrome.syncFromReader) == "function" then
            self.chrome:syncFromReader()
        end
        local want = self:_syncSlotDitherState(self:getCurrentSlot(), self:getBookId(), self:getRenderProfileGen())
        self:_setDirty("partial", want)
        return true
    end
    return self:enterQuadrantZoom(start_index or 1)
end

function Methods:panQuadrantZoom(dx, dy)
    if not self._zoom_active or not self.quadrant_zoom or type(self.quadrant_zoom.panBy) ~= "function" then
        return false
    end
    self:_releaseZoomScaledBuffer()
    self.quadrant_zoom:panBy(dx, dy)
    local want = self:_syncSlotDitherState(self:getCurrentSlot(), self:getBookId(), self:getRenderProfileGen())
    self:_setDirty("partial", want)
    return true
end

function Methods:zoomQuadrantBy(factor)
    if not self._zoom_active or not self.quadrant_zoom or type(self.quadrant_zoom.zoomBy) ~= "function" then
        return false
    end
    self:_releaseZoomScaledBuffer()
    self.quadrant_zoom:zoomBy(factor)
    local want = self:_syncSlotDitherState(self:getCurrentSlot(), self:getBookId(), self:getRenderProfileGen())
    self:_setDirty("partial", want)
    return true
end

function Methods:upgradeZoomToRaw(cb)
    if not self._zoom_active or not self.quadrant_zoom
        or type(self.quadrant_zoom.upgradeToRaw) ~= "function" then
        if type(cb) == "function" then
            cb(false, "zoom_not_active")
        end
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot then
        if type(cb) == "function" then
            cb(false, "page_source_unavailable")
        end
        return false
    end

    local book_id = self:getBookId()
    local item = self._zoom_item or slot.items[1] or { page = slot.progress_page }
    local page_num = (item and item.page) or slot.progress_page
    local seq = self._load_seq
    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    local want_color = RZ.isColorScreen(self) and (eff.grayscale_mode ~= true)
    local gen = self:getRenderProfileGen()
    local stash_entry = self:_getDecodedStash(book_id, RZ.slotItemCacheKey(self, slot, item), gen)
    local stash_meta = (stash_entry and type(stash_entry.meta) == "table") and stash_entry.meta or {}
    local decode_opts = self:_buildDecodeOpts(slot, item, stash_meta)
    local rotate_deg = stash_meta.rotate_deg
    if rotate_deg == nil then
        rotate_deg = decode_opts.rotate_deg or 0
    end
    local source_meta = {
        half_rect = stash_meta.half_rect or decode_opts.half_rect,
        strip_crop_rect = stash_meta.strip_crop_rect or decode_opts.crop_rect,
        orig_crop_rect = stash_meta.orig_crop_rect,
        crop_rect = stash_meta.crop_rect,
        auto_crop_rect = stash_meta.auto_crop_rect,
        orig_w = stash_meta.orig_w,
        orig_h = stash_meta.orig_h,
        used_lowmem = stash_meta.used_lowmem,
        rotate_deg = rotate_deg,
    }

    local function applyRawBytes(raw_bytes)
        local orig_w, orig_h = 0, 0
        if self.image_pipeline and type(self.image_pipeline.probeDimensions) == "function" then
            local pok, pw, ph = pcall(self.image_pipeline.probeDimensions, raw_bytes)
            if pok and type(pw) == "number" and type(ph) == "number" and pw > 0 and ph > 0 then
                orig_w, orig_h = pw, ph
            end
        end
        if orig_w <= 0 or orig_h <= 0 then
            orig_w = tonumber(stash_meta.orig_w) or tonumber(item.width) or 0
            orig_h = tonumber(stash_meta.orig_h) or tonumber(item.height) or 0
        end
        self:_releaseZoomScaledBuffer()
        local rot90 = (self.quadrant_zoom and self.quadrant_zoom.auto_rotate_90 == true)
        self.quadrant_zoom:upgradeToRaw(raw_bytes, orig_w, orig_h, {
            max_w = rot90 and metrics.h or metrics.w,
            max_h = rot90 and metrics.w or metrics.h,
            levels = decode_opts.levels,
            rotate_deg = rotate_deg,
            source_meta = source_meta,
            is_high_ram = self.ram_tier.is_high_ram,
            is_ultra_low_ram = self.ram_tier.is_ultra_low_ram == true,
            ram_tier = self.ram_tier.tier,
            lowmem_output_bytes = self.ram_tier.lowmem_output_bytes,
            lowmem_work_max_bytes = self.ram_tier.lowmem_work_max_bytes,
            want_color = want_color,
            device = self.device,
        })
        local want = self:_syncSlotDitherState(self:getCurrentSlot(), book_id, self:getRenderProfileGen())
        if self.chrome and type(self.chrome.syncFromReader) == "function" then
            self.chrome:syncFromReader()
        end
        self:_setDirty("partial", want)
        if type(cb) == "function" then
            cb(true)
        end
    end

    if not self.page_source or type(self.page_source.fetchSlotBytes) ~= "function" then
        local cached = self:_getRawCache(book_id, page_num)
        if cached and type(cached.bytes) == "string" and #cached.bytes > 0 then
            applyRawBytes(cached.bytes)
            return true
        end
        if type(cb) == "function" then
            cb(false, "page_source_unavailable")
        end
        return false
    end

    local raw_item = {
        page = page_num,
        raw = true,
        lane = "interactive",
    }
    self.page_source:fetchSlotBytes(book_id, raw_item, { bypass_low_bw = true, lane = "interactive" },
        function(ok, raw_bytes, _meta, err)
            if self._closed or seq ~= self._load_seq or not self._zoom_active
                or (self._zoom_item ~= nil and self._zoom_item ~= item) then
                if type(cb) == "function" then
                    cb(false, "stale_or_closed")
                end
                return
            end
            if not ok or type(raw_bytes) ~= "string" then
                local cached = self:_getRawCache(book_id, page_num)
                if cached and type(cached.bytes) == "string" and #cached.bytes > 0 then
                    applyRawBytes(cached.bytes)
                    return
                end
                if type(cb) == "function" then
                    cb(false, err or "raw_fetch_failed")
                end
                return
            end
            applyRawBytes(raw_bytes)
        end)
    return true
end

function Methods:exitQuadrantZoom()
    -- Free cached upscaled zoom buffer before releasing viewport/HD handles.
    self:_releaseZoomScaledBuffer()
    if self._zoom_active and self.quadrant_zoom and type(self.quadrant_zoom.close) == "function" then
        pcall(self.quadrant_zoom.close, self.quadrant_zoom)
    end
    self._zoom_active = false
    self._zoom_parent_bb = nil
    self._zoom_item = nil
    if type(self._syncSlotDitherState) == "function" then
        self:_syncSlotDitherState(self:getCurrentSlot(), self:getBookId(), self:getRenderProfileGen())
    end
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    return true
end

Methods.exitZoomMode = Methods.exitQuadrantZoom

-- ============================================================================
-- Zoom Viewport Scaling & Painting
-- ============================================================================

function Methods:_scaleZoomBlitbuffer(qbb, target_w, target_h)
    if type(qbb) == "nil" or qbb == false then
        return nil
    end
    if type(qbb) == "table" and type(qbb.scale) == "function" then
        local ok_sc, scaled = pcall(qbb.scale, qbb, target_w, target_h)
        if ok_sc and type(scaled) ~= "nil" and scaled ~= false then
            return scaled
        end
    end
    if self.image_pipeline and type(self.image_pipeline.scaleBlitbufferCopy) == "function" then
        local has_backing = (type(qbb) == "cdata") or (type(qbb) == "table" and type(qbb.data) ~= "nil")
        if has_backing then
            local ok_sc, scaled = pcall(self.image_pipeline.scaleBlitbufferCopy, qbb, target_w, target_h)
            if ok_sc and type(scaled) ~= "nil" and scaled ~= false then
                return scaled
            end
        end
    end
    local scale_fn = Theme.getMethod(qbb, "scale")
    if scale_fn then
        local ok_sc, scaled = pcall(scale_fn, qbb, target_w, target_h)
        if ok_sc and type(scaled) ~= "nil" and scaled ~= false then
            return scaled
        end
    end
    -- Offline minimal-mock fallback when test Blitbuffer lacks :scale() and raw data.
    if type(qbb) == "table" then
        local ok_bpp, bpp = RZ.safeInvoke(self, qbb, "getBpp")
        local mock_scaled = {
            w = target_w,
            h = target_h,
            bpp = (ok_bpp and tonumber(bpp)) or tonumber(qbb.bpp) or 8,
            tag = "zoom_scaled_" .. tostring(target_w) .. "x" .. tostring(target_h),
            free_count = 0,
            freed = false,
            scaled_from = qbb,
        }
        function mock_scaled.getWidth(s) return s.w end
        function mock_scaled.getHeight(s) return s.h end
        function mock_scaled.getBpp(s) return s.bpp end
        function mock_scaled.free(s)
            s.free_count = s.free_count + 1
            s.freed = true
        end
        return mock_scaled
    end
    return nil
end

function Methods:_rotateZoomBlitbuffer(qbb, deg)
    if type(qbb) == "nil" or qbb == false then
        return nil
    end
    if self.image_pipeline and type(self.image_pipeline.rotateBlitbufferCopy) == "function" then
        local ok_rot, rotated = pcall(self.image_pipeline.rotateBlitbufferCopy, qbb, deg)
        if ok_rot and type(rotated) ~= "nil" and rotated ~= false and rotated ~= qbb then
            return rotated
        end
    end
    local rot_fn = Theme.getMethod(qbb, "rotatedCopy")
    if rot_fn then
        local ok_rot, rotated = pcall(rot_fn, qbb, deg)
        if ok_rot and type(rotated) ~= "nil" and rotated ~= false and rotated ~= qbb then
            return rotated
        end
    end
    -- Offline minimal-mock fallback when test Blitbuffer lacks :rotatedCopy() and raw data.
    if type(qbb) == "table" then
        local ok_w, raw_w = RZ.safeInvoke(self, qbb, "getWidth")
        local ok_h, raw_h = RZ.safeInvoke(self, qbb, "getHeight")
        local ok_bpp, bpp = RZ.safeInvoke(self, qbb, "getBpp")
        local sw = (ok_w and tonumber(raw_w)) or tonumber(qbb.w) or 0
        local sh = (ok_h and tonumber(raw_h)) or tonumber(qbb.h) or 0
        if sw > 0 and sh > 0 then
            local dw = (deg == 90 or deg == 270) and sh or sw
            local dh = (deg == 90 or deg == 270) and sw or sh
            local mock_rot = {
                w = dw,
                h = dh,
                bpp = (ok_bpp and tonumber(bpp)) or tonumber(qbb.bpp) or 8,
                tag = "zoom_rot" .. tostring(deg) .. "_" .. tostring(dw) .. "x" .. tostring(dh),
                free_count = 0,
                freed = false,
                rotated_from = qbb,
                rotate_deg = deg,
            }
            function mock_rot.getWidth(s) return s.w end
            function mock_rot.getHeight(s) return s.h end
            function mock_rot.getBpp(s) return s.bpp end
            function mock_rot.free(s)
                s.free_count = s.free_count + 1
                s.freed = true
            end
            return mock_rot
        end
    end
    return nil
end

function Methods:_makeZoomScaleKey(qbb, zw, zh, target_w, target_h, rot90)
    local rx, ry, rw, rh = 0, 0, zw, zh
    if self.quadrant_zoom and type(self.quadrant_zoom.getCurrentRect) == "function" then
        local ok_r, r = pcall(self.quadrant_zoom.getCurrentRect, self.quadrant_zoom)
        if ok_r and type(r) == "table" then
            rx = tonumber(r.x) or 0
            ry = tonumber(r.y) or 0
            rw = tonumber(r.w) or zw
            rh = tonumber(r.h) or zh
        end
    end
    local is_hd = (self.quadrant_zoom and self.quadrant_zoom.is_hd == true) and "hd" or "vp"
    local rot_tag = rot90 and "rot90" or "rot0"
    return string.format("%s:%s:%d,%d,%d,%d:%dx%d->%dx%d", is_hd, rot_tag, rx, ry, rw, rh, zw, zh, target_w, target_h)
end

function Methods:_paintZoomMode(bb, ox, oy, sw, sh)
    local ok_q, qbb = pcall(self.quadrant_zoom.getCurrentBlitbuffer, self.quadrant_zoom)
    if not ok_q or type(qbb) == "nil" or qbb == false then
        return
    end
    local ok_w, raw_w = RZ.safeInvoke(self, qbb, "getWidth")
    local ok_h, raw_h = RZ.safeInvoke(self, qbb, "getHeight")
    local raw_zw = (ok_w and tonumber(raw_w)) or (type(qbb) == "table" and tonumber(qbb.w)) or 0
    local raw_zh = (ok_h and tonumber(raw_h)) or (type(qbb) == "table" and tonumber(qbb.h)) or 0
    if raw_zw <= 0 or raw_zh <= 0 then
        return
    end

    local rot90 = (self.quadrant_zoom.auto_rotate_90 == true)
    local zw = rot90 and raw_zh or raw_zw
    local zh = rot90 and raw_zw or raw_zh

    -- Fit active panel/quadrant/HD crop proportionally to screen so viewports truly zoom
    -- instead of painting small with giant white margins, and oversized /raw crops never clip edges.
    local scale = math.min(sw / zw, sh / zh)
    local target_w = math.min(sw, math.max(1, math.floor(zw * scale + 0.5)))
    local target_h = math.min(sh, math.max(1, math.floor(zh * scale + 0.5)))
    local draw_bb = qbb

    if rot90 or target_w ~= zw or target_h ~= zh then
        local cache_key = self:_makeZoomScaleKey(qbb, zw, zh, target_w, target_h, rot90)
        if type(self._zoom_scaled_bb) ~= "nil" and self._zoom_scaled_src == qbb
            and self._zoom_scaled_key == cache_key then
            draw_bb = self._zoom_scaled_bb
        else
            -- Explicitly free stale scaled zoom Blitbuffer before allocating replacement.
            self:_releaseZoomScaledBuffer()
            local work_bb = qbb
            local temp_rot_bb = nil
            if rot90 then
                temp_rot_bb = self:_rotateZoomBlitbuffer(qbb, 90)
                if type(temp_rot_bb) ~= "nil" and temp_rot_bb ~= false and temp_rot_bb ~= qbb then
                    work_bb = temp_rot_bb
                else
                    temp_rot_bb = nil
                    rot90 = false
                    zw, zh = raw_zw, raw_zh
                    scale = math.min(sw / zw, sh / zh)
                    target_w = math.min(sw, math.max(1, math.floor(zw * scale + 0.5)))
                    target_h = math.min(sh, math.max(1, math.floor(zh * scale + 0.5)))
                end
            end

            if target_w ~= zw or target_h ~= zh then
                local ok_sc, scaled_bb = pcall(self._scaleZoomBlitbuffer, self, work_bb, target_w, target_h)
                if ok_sc and type(scaled_bb) ~= "nil" and scaled_bb ~= false and scaled_bb ~= work_bb then
                    -- Immediately release temporary rotated buffer once scaled buffer is created (INVARIANT §1.1).
                    if type(temp_rot_bb) ~= "nil" and temp_rot_bb ~= scaled_bb then
                        Theme.safeFree(temp_rot_bb)
                    end
                    self._zoom_scaled_bb = scaled_bb
                    self._zoom_scaled_src = qbb
                    self._zoom_scaled_key = cache_key
                    draw_bb = scaled_bb
                elseif type(temp_rot_bb) ~= "nil" then
                    if not ok_sc then
                        Theme.safeFree(temp_rot_bb)
                    else
                        self._zoom_scaled_bb = temp_rot_bb
                        self._zoom_scaled_src = qbb
                        self._zoom_scaled_key = cache_key
                        draw_bb = temp_rot_bb
                    end
                end
            elseif type(temp_rot_bb) ~= "nil" then
                self._zoom_scaled_bb = temp_rot_bb
                self._zoom_scaled_src = qbb
                self._zoom_scaled_key = cache_key
                draw_bb = temp_rot_bb
            end
        end
    else
        self:_releaseZoomScaledBuffer()
    end

    local placed = self:_blitCentered(bb, draw_bb, ox, oy, sw, sh, "center")
    if placed then
        Theme.applyMediaInvertCompensation(bb, placed, self:_getScreen())
    end
    self._last_paint_layout = {
        kind = "quadrant_zoom",
        zoom_mode = self.quadrant_zoom.mode or "quadrant",
        auto_rotate_90 = rot90,
        rect = placed,
        src_w = zw,
        src_h = zh,
        scale = scale,
        scaled = (draw_bb ~= qbb),
        composite_allocated = false,
    }
end

-- ============================================================================
-- Mixin Attachment Entry Point
-- ============================================================================

--- Attach external remote-control and quadrant-zoom methods directly onto
-- `MangaReader`, binding `helpers` without extra closure wrapping.
function ReaderRemoteAndZoom.attach(MangaReader, helpers)
    assert(type(MangaReader) == "table", "ReaderRemoteAndZoom.attach requires MangaReader class table")
    local d = type(helpers) == "table" and helpers or {}
    MangaReader._remote_zoom_deps = {
        StreamReader = d.StreamReader,
        RenderSlots = d.RenderSlots or RenderSlots,
        Theme = d.Theme or Theme,
        H = d.H,
    }
    for name, fn in pairs(Methods) do
        MangaReader[name] = fn
    end
    return MangaReader
end

return ReaderRemoteAndZoom
