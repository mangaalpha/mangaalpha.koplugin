--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1-bit pure black-and-white 0dp zero-animation visual primitives for e-ink
devices (UD-01, UD-05, UD-06). Safe to require and test in both live
KOReader (including koreader-headless) and offline LuaJIT/busted environments.
--]]--

local Theme = {}

-- ============================================================================
-- Safe Dual-Environment Host Loader (KOReader live + offline busted fallback)
-- ============================================================================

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
Theme.safeRequire = safeRequire

local gettext_mod = safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local Blitbuffer = safeRequire("ffi/blitbuffer")
local KoGeom = safeRequire("ui/geometry")
local KoInputContainer = safeRequire("ui/widget/container/inputcontainer")
local KoFocusManager = safeRequire("ui/widget/focusmanager")

-- ============================================================================
-- Global 1-Bit 0dp Theme Constants
-- ============================================================================

Theme.RADIUS = 0
Theme.BORDER_THIN = 1
Theme.BORDER_THICK = 2
Theme.DIALOG_OUTER_BORDER = 2
Theme.DIALOG_GAP = 4
Theme.DIALOG_INNER_BORDER = 1

Theme.TEXT_SCALES = { 1.0, 1.15, 1.30 }
Theme.GRID_DENSITIES = { "large", "standard", "compact" }
Theme.LOCAL_STATES = {
    NONE = "none",
    QUEUED = "queued",
    READY = "ready",
}

if type(Blitbuffer) == "table" and Blitbuffer.COLOR_BLACK and Blitbuffer.COLOR_WHITE then
    Theme.BLACK = Blitbuffer.COLOR_BLACK
    Theme.WHITE = Blitbuffer.COLOR_WHITE
else
    Theme.BLACK = "#000000"
    Theme.WHITE = "#FFFFFF"
end

-- ============================================================================
-- Offline-Safe Geometry, Widget Base & FocusManager Base
-- ============================================================================

local FallbackGeom = {}
FallbackGeom.__index = FallbackGeom

function FallbackGeom:new(o)
    local g = {
        x = (type(o) == "table" and o.x) or 0,
        y = (type(o) == "table" and o.y) or 0,
        w = (type(o) == "table" and o.w) or 0,
        h = (type(o) == "table" and o.h) or 0,
    }
    return setmetatable(g, self)
end

function FallbackGeom:copy()
    return FallbackGeom:new(self)
end

function FallbackGeom:contains(point)
    if type(point) ~= "table" then
        return false
    end
    local px = point.x or 0
    local py = point.y or 0
    return px >= self.x and px < (self.x + self.w) and py >= self.y and py < (self.y + self.h)
end

function Theme.newGeom(x, y, w, h)
    local spec = {
        x = x or 0,
        y = y or 0,
        w = w or 0,
        h = h or 0,
    }
    if type(KoGeom) == "table" and type(KoGeom.new) == "function" then
        return KoGeom:new(spec)
    end
    return FallbackGeom:new(spec)
end

-- Works uniformly on KOReader Geom and plain {x, y} point tables (avoids Geom:contains nil w/h crash).
function Theme.rectContainsPoint(rect, point)
    if type(rect) ~= "table" or type(point) ~= "table" then
        return false
    end
    local px = point.x
    local py = point.y
    if type(px) ~= "number" or type(py) ~= "number" then
        return false
    end
    local rx = rect.x or 0
    local ry = rect.y or 0
    local rw = rect.w or 0
    local rh = rect.h or 0
    return px >= rx and px < (rx + rw) and py >= ry and py < (ry + rh)
end

local FallbackWidget = {}
FallbackWidget.__index = FallbackWidget

function FallbackWidget:extend(proto)
    local cls = proto or {}
    setmetatable(cls, self)
    cls.__index = cls
    return cls
end

function FallbackWidget:new(o)
    local inst = self:extend(o)
    if type(inst._init) == "function" then
        inst:_init()
    end
    if type(inst.init) == "function" then
        inst:init()
    end
    return inst
end

function FallbackWidget:_init()
    if not self.key_events then
        self.key_events = {}
    end
    if not self.ges_events then
        self.ges_events = {}
    end
    if not self._zones then
        self._zones = {}
    end
    if not self._ordered_touch_zones then
        self._ordered_touch_zones = {}
    end
end

function FallbackWidget:getSize()
    return self.dimen or Theme.newGeom(0, 0, 0, 0)
end

function FallbackWidget:paintTo(_bb, _x, _y)
end

function FallbackWidget:handleEvent(ev)
    if type(ev) ~= "table" then
        return false
    end
    local handler_name = type(ev.handler) == "string" and ev.handler
        or (type(ev.name) == "string" and ("on" .. ev.name) or nil)
    if not handler_name then
        return false
    end
    local handler = self[handler_name]
    if type(handler) == "function" then
        local args = ev.args
        if type(args) == "table" then
            return handler(self, unpack(args, 1, args.n or #args))
        end
        return handler(self)
    end
    return false
end

function FallbackWidget:free()
end

function FallbackWidget:onCloseWidget()
    if type(self.free) == "function" then
        self:free()
    end
end

local FallbackFocusManager = FallbackWidget:extend{
    selected = nil,
    layout = nil,
    key_events_enabled = true,
}

function FallbackFocusManager:_init()
    FallbackWidget._init(self)
    if not self.selected then
        self.selected = { x = 1, y = 1 }
    else
        self.selected = { x = self.selected.x or 1, y = self.selected.y or 1 }
    end
end

function FallbackFocusManager:getFocusItem()
    if type(self.layout) ~= "table" then
        return nil
    end
    local row = self.layout[self.selected.y]
    if type(row) == "table" then
        return row[self.selected.x]
    end
    return nil
end

function FallbackFocusManager:moveFocusTo(x, y)
    if type(self.layout) ~= "table" or #self.layout == 0 then
        return false
    end
    local old = self:getFocusItem()
    if old and type(old.onUnfocus) == "function" then
        old:onUnfocus()
    end
    local ny = math.max(1, math.min(#self.layout, y or 1))
    local row = self.layout[ny]
    if type(row) ~= "table" or #row == 0 then
        return false
    end
    local nx = math.max(1, math.min(#row, x or 1))
    self.selected = { x = nx, y = ny }
    local target = row[nx]
    if target and type(target.onFocus) == "function" then
        target:onFocus()
    end
    return true
end

function FallbackFocusManager:onFocusMove(dx, dy)
    if type(self.layout) ~= "table" or #self.layout == 0 then
        return false
    end
    local ny = (self.selected.y or 1) + (dy or 0)
    if ny < 1 then
        ny = #self.layout
    elseif ny > #self.layout then
        ny = 1
    end
    local row = self.layout[ny]
    if type(row) ~= "table" or #row == 0 then
        return false
    end
    local nx = (self.selected.x or 1) + (dx or 0)
    if nx < 1 then
        nx = #row
    elseif nx > #row then
        nx = 1
    end
    return self:moveFocusTo(nx, ny)
end

function FallbackFocusManager:onPress()
    local item = self:getFocusItem()
    if item and type(item.onTap) == "function" then
        return item:onTap()
    end
    return false
end

function FallbackFocusManager:onHold()
    local item = self:getFocusItem()
    if item and type(item.onHold) == "function" then
        return item:onHold()
    end
    return false
end

Theme.BaseWidget = (type(KoInputContainer) == "table" and type(KoInputContainer.extend) == "function")
    and KoInputContainer or FallbackWidget
Theme.FocusBase = (type(KoFocusManager) == "table" and type(KoFocusManager.extend) == "function")
    and KoFocusManager or FallbackFocusManager

-- ============================================================================
-- Low-Level 1-Bit Drawing, Measurement & Resource Safety Helpers
-- ============================================================================

local function indexField(obj, key)
    return obj[key]
end

-- Safe method lookup for Lua tables AND LuaJIT FFI cdata (missing struct members throw on cdata).
function Theme.getMethod(obj, key)
    if not obj then
        return nil
    end
    local t = type(obj)
    if t == "table" then
        local fn = obj[key]
        return type(fn) == "function" and fn or nil
    end
    if t == "cdata" or t == "userdata" then
        local ok, fn = pcall(indexField, obj, key)
        if ok and type(fn) == "function" then
            return fn
        end
    end
    return nil
end

-- INVARIANT(§1.1): explicit safe release for Blitbuffer and transient text widgets.
-- Note: avoid `obj ~= nil` so LuaJIT cdata with custom __eq (e.g. Blitbuffer colors) never throws.
function Theme.safeFree(obj)
    local free_fn = Theme.getMethod(obj, "free")
    if free_fn then
        pcall(free_fn, obj)
    end
end

function Theme.paintRect(bb, x, y, w, h, color)
    local paint_fn = Theme.getMethod(bb, "paintRect")
    if not paint_fn then
        return
    end
    local rw = math.floor(w or 0)
    local rh = math.floor(h or 0)
    if rw <= 0 or rh <= 0 then
        return
    end
    paint_fn(bb, math.floor(x or 0), math.floor(y or 0), rw, rh, color)
end

-- Draw strictly 0dp crisp rectangular border via 4 straight segments (zero rounding / zero AA).
function Theme.paintBorder(bb, x, y, w, h, bw, color)
    local thickness = math.floor(bw or 0)
    local rw = math.floor(w or 0)
    local rh = math.floor(h or 0)
    if not bb or thickness <= 0 or rw <= 0 or rh <= 0 then
        return
    end
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local eff_t = math.min(thickness, math.floor(math.min(rw, rh) / 2))
    if eff_t <= 0 then
        eff_t = 1
    end
    -- Top, bottom, left, right straight edges
    Theme.paintRect(bb, rx, ry, rw, eff_t, color)
    Theme.paintRect(bb, rx, ry + rh - eff_t, rw, eff_t, color)
    Theme.paintRect(bb, rx, ry + eff_t, eff_t, math.max(0, rh - 2 * eff_t), color)
    Theme.paintRect(bb, rx + rw - eff_t, ry + eff_t, eff_t, math.max(0, rh - 2 * eff_t), color)
end

local function estimateUtf8Width(str, pt)
    if type(str) ~= "string" or #str == 0 then
        return 0
    end
    local units = 0
    local i = 1
    local len = #str
    while i <= len do
        local b = string.byte(str, i)
        if b < 0x80 then
            units = units + 0.58
            i = i + 1
        elseif b < 0xE0 then
            units = units + 0.85
            i = i + 2
        elseif b < 0xF0 then
            units = units + 1.0
            i = i + 3
        else
            units = units + 1.0
            i = i + 4
        end
    end
    return math.ceil(units * pt)
end

function Theme.measureText(text, pt, bold, max_width)
    local s = tostring(text or "")
    local font_pt = math.max(10, math.floor(tonumber(pt) or 16))
    local KoFont = safeRequire("ui/font")
    local KoTextWidget = safeRequire("ui/widget/textwidget")
    if type(KoFont) == "table" and type(KoFont.getFace) == "function"
        and type(KoTextWidget) == "table" and type(KoTextWidget.new) == "function" then
        local ok_face, face = pcall(KoFont.getFace, KoFont, "cfont", font_pt)
        if ok_face and face then
            local ok_tw, tw = pcall(KoTextWidget.new, KoTextWidget, {
                text = s,
                face = face,
                bold = bold and true or false,
                max_width = max_width,
            })
            if ok_tw and tw then
                local ok_sz, sz = pcall(tw.getSize, tw)
                -- INVARIANT(§1.1): explicitly free transient TextWidget buffers on all paths.
                Theme.safeFree(tw)
                if ok_sz and type(sz) == "table" then
                    return sz.w or 0, sz.h or math.ceil(font_pt * 1.4)
                end
            end
        end
    end
    local est_w = estimateUtf8Width(s, font_pt)
    if type(max_width) == "number" and max_width > 0 then
        est_w = math.min(est_w, max_width)
    end
    local est_h = math.ceil(font_pt * 1.4)
    return est_w, est_h
end

local LINE_HEIGHT_CACHE = {}

function Theme.lineHeight(pt, bold)
    local font_pt = math.max(10, math.floor(tonumber(pt) or 16))
    local dpi = 0
    local KoFont = safeRequire("ui/font")
    if type(KoFont) == "table" then
        local m = Theme.getScreenMetrics()
        dpi = math.floor(tonumber(m and m.dpi) or 0)
    end
    local cache_key = tostring(dpi) .. ":" .. tostring(font_pt) .. ":" .. (bold and "b" or "n")
    local cached = LINE_HEIGHT_CACHE[cache_key]
    if cached then
        return cached
    end
    local _, h = Theme.measureText("汉Ag", font_pt, bold)
    local resolved = math.max(math.ceil(font_pt * 1.35), math.floor(tonumber(h) or 0))
    LINE_HEIGHT_CACHE[cache_key] = resolved
    return resolved
end

function Theme.paintText(bb, x, y, w, h, text, pt, opts)
    local s = tostring(text or "")
    if not bb or s == "" or (w or 0) <= 0 or (h or 0) <= 0 then
        return
    end
    local options = type(opts) == "table" and opts or {}
    local fg = options.fg or Theme.BLACK
    local bg = options.bg or Theme.WHITE
    local bold = options.bold and true or false
    local align = options.align or "center"
    local multiline = options.multiline and true or false
    local font_pt = math.max(10, math.floor(tonumber(pt) or 16))

    -- Allow mock Blitbuffer tables in offline tests to inspect painted text directly.
    -- Never index `.paintText` on LuaJIT FFI BlitBuffer cdata (missing struct member throws).
    if type(bb) == "table" and type(bb.paintText) == "function" then
        bb:paintText(math.floor(x), math.floor(y), math.floor(w), math.floor(h), s, font_pt, {
            fg = fg,
            bg = bg,
            bold = bold,
            align = align,
            multiline = multiline,
        })
        return
    end

    local KoFont = safeRequire("ui/font")
    if type(KoFont) ~= "table" or type(KoFont.getFace) ~= "function" then
        return
    end
    local ok_face, face = pcall(KoFont.getFace, KoFont, "cfont", font_pt)
    if not ok_face or not face then
        return
    end

    if multiline then
        local KoTextBox = safeRequire("ui/widget/textboxwidget")
        if type(KoTextBox) == "table" and type(KoTextBox.new) == "function" then
            local ok_tb, tb = pcall(KoTextBox.new, KoTextBox, {
                text = s,
                face = face,
                bold = bold,
                fgcolor = fg,
                bgcolor = bg,
                alignment = align,
                width = math.floor(w),
                height = math.floor(h),
                height_overflow_show_ellipsis = true,
            })
            if ok_tb and tb then
                pcall(tb.paintTo, tb, bb, math.floor(x), math.floor(y))
                -- INVARIANT(§1.1): explicitly free transient TextBoxWidget buffer.
                Theme.safeFree(tb)
            end
            return
        end
    end

    local KoTextWidget = safeRequire("ui/widget/textwidget")
    if type(KoTextWidget) == "table" and type(KoTextWidget.new) == "function" then
        local ok_tw, tw = pcall(KoTextWidget.new, KoTextWidget, {
            text = s,
            face = face,
            bold = bold,
            fgcolor = fg,
            max_width = math.floor(w),
            truncate_with_ellipsis = true,
        })
        if ok_tw and tw then
            local ok_sz, sz = pcall(tw.getSize, tw)
            if ok_sz and type(sz) == "table" then
                local tx = math.floor(x)
                if align == "center" then
                    tx = math.floor(x + math.max(0, (w - (sz.w or 0)) / 2))
                elseif align == "right" then
                    tx = math.floor(x + math.max(0, w - (sz.w or 0)))
                end
                local ty = math.floor(y + math.max(0, (h - (sz.h or 0)) / 2))
                pcall(tw.paintTo, tw, bb, tx, ty)
            end
            -- INVARIANT(§1.1): explicitly free transient TextWidget buffer.
            Theme.safeFree(tw)
        end
    end
end

-- INVARIANT(§1.6): KOReader InputContainer:onGesture dispatches Event:new(eventname, gsseq.args, ev),
-- passing (gsseq.args, ev) with gsseq.args == nil to onTapSelect/onHoldSelect handlers.
function Theme.extractGesture(arg_or_ges, maybe_ges)
    if type(maybe_ges) == "table" then
        return maybe_ges
    end
    if type(arg_or_ges) == "table" then
        return arg_or_ges
    end
    return nil
end

function Theme.bindTapHoldGestures(widget)
    local KoGestureRange = safeRequire("ui/gesturerange")
    if type(KoGestureRange) ~= "table" or type(KoGestureRange.new) ~= "function" then
        return
    end
    if type(widget.ges_events) ~= "table" then
        widget.ges_events = {}
    end
    local range_fn = function()
        return widget.dimen
    end
    widget.ges_events.TapSelect = {
        KoGestureRange:new{
            ges = "tap",
            range = range_fn,
        },
    }
    widget.ges_events.HoldSelect = {
        KoGestureRange:new{
            ges = "hold",
            range = range_fn,
        },
    }
end

-- ============================================================================
-- Pure Functions: Text Scale, Screen Metrics & Item Badge Formatting
-- ============================================================================

function Theme.clampTextScale(scale)
    if type(scale) ~= "number" or scale ~= scale then
        return Theme.TEXT_SCALES[1]
    end
    local best = Theme.TEXT_SCALES[1]
    local best_diff = math.abs(scale - best)
    for i = 2, #Theme.TEXT_SCALES do
        local candidate = Theme.TEXT_SCALES[i]
        local diff = math.abs(scale - candidate)
        if diff < best_diff then
            best = candidate
            best_diff = diff
        end
    end
    return best
end

function Theme.scaleFont(base_pt, text_scale)
    local scale = Theme.clampTextScale(text_scale)
    local pt = tonumber(base_pt) or 16
    return math.max(10, math.floor(pt * scale + 0.5))
end

local function readScreenDimension(src, method_name, field_a, field_b)
    if not src then
        return nil
    end
    local fn = Theme.getMethod(src, method_name)
    if fn then
        local ok, val = pcall(fn, src)
        if ok and type(val) == "number" and val > 0 then
            return val
        end
    end
    if type(src) == "table" then
        local val = src[field_a]
        if type(val) == "number" and val > 0 then
            return val
        end
        if field_b then
            val = src[field_b]
            if type(val) == "number" and val > 0 then
                return val
            end
        end
    end
    return nil
end

function Theme.getScreenMetrics(screen)
    local src = screen
    if src == nil then
        local Device = safeRequire("device")
        if type(Device) == "table" and Device.screen ~= nil then
            src = Device.screen
        end
    end
    local w = readScreenDimension(src, "getWidth", "w", "width") or 1404
    local h = readScreenDimension(src, "getHeight", "h", "height") or 1872
    local dpi = readScreenDimension(src, "getDPI", "dpi") or 300
    w = math.max(1, math.floor(w))
    h = math.max(1, math.floor(h))
    dpi = math.max(72, math.floor(dpi))
    return {
        w = w,
        h = h,
        dpi = dpi,
        is_landscape = w > h,
        width_in = w / dpi,
        height_in = h / dpi,
    }
end

local function normalizeLocalState(raw)
    if raw == Theme.LOCAL_STATES.READY or raw == Theme.LOCAL_STATES.QUEUED or raw == Theme.LOCAL_STATES.NONE then
        return raw
    end
    return Theme.LOCAL_STATES.NONE
end

local function isSeriesItem(item)
    if item.kind == "series" or item.type == "series" or item.is_series == true then
        return true
    end
    if item.kind == "book" or item.type == "book" or item.is_book == true then
        return false
    end
    if item.books_count ~= nil or item.booksCount ~= nil or item.total_books ~= nil
        or item.books_unread_count ~= nil or item.booksUnreadCount ~= nil or item.unread_count ~= nil
        or item.books_read_count ~= nil or item.booksReadCount ~= nil or item.read_count ~= nil then
        return true
    end
    return false
end

local function formatSeriesBadge(item)
    local total = item.books_count or item.booksCount or item.total_books or item.volume_count
    local unread = item.books_unread_count
    if unread == nil then
        unread = item.booksUnreadCount
    end
    if unread == nil then
        unread = item.unread_count
    end
    local read_cnt = item.books_read_count
    if read_cnt == nil then
        read_cnt = item.booksReadCount
    end
    if read_cnt == nil then
        read_cnt = item.read_count
    end
    local in_progress = item.books_in_progress_count
    if in_progress == nil then
        in_progress = item.booksInProgressCount
    end
    if in_progress == nil then
        in_progress = item.in_progress_count
    end

    if type(total) ~= "number" or total < 0 then
        if item.completed == true or item.read_status == "READ" then
            return _("已读")
        end
        return ""
    end
    total = math.floor(total)
    if total == 0 then
        return "0" .. _("卷")
    end

    local all_read = item.completed == true
        or item.read_status == "READ"
        or (type(read_cnt) == "number" and read_cnt >= total)
        or (type(unread) == "number" and unread <= 0 and (type(in_progress) ~= "number" or in_progress <= 0))
    if all_read then
        return _("已读")
    end

    local remaining = nil
    if type(unread) == "number" then
        remaining = math.max(0, math.min(total, math.floor(unread)))
    elseif type(read_cnt) == "number" and read_cnt > 0 then
        remaining = math.max(0, total - math.floor(read_cnt))
    end

    if remaining ~= nil and remaining > 0 and remaining < total then
        return string.format("%d/%d", remaining, total)
    end
    if remaining == 0 and type(in_progress) == "number" and in_progress > 0 then
        return string.format("%d/%d", math.min(total, math.floor(in_progress)), total)
    end
    return string.format("%d%s", total, _("卷"))
end

local function formatBookBadge(item)
    local rp = type(item.readProgress) == "table" and item.readProgress
        or (type(item.read_progress) == "table" and item.read_progress or nil)
    local completed = item.completed == true
        or (rp ~= nil and rp.completed == true)
        or item.read_status == "READ"
    local page = item.current_page
    if page == nil then
        page = item.page
    end
    if page == nil and rp ~= nil then
        page = rp.page
    end
    local total_pages = item.total_pages or item.pages_count or item.pagesCount
        or (type(item.media) == "table" and item.media.pagesCount) or 0

    local p = type(page) == "number" and math.floor(page) or 0
    local tp = type(total_pages) == "number" and math.floor(total_pages) or 0

    if completed or (tp > 0 and p >= tp) then
        return _("已读")
    end
    if p > 0 and tp > 0 then
        return string.format("%d/%d", p, tp)
    end
    if p > 0 then
        return string.format("P%d", p)
    end
    return _("未读")
end

function Theme.formatItemBadge(item)
    if type(item) ~= "table" then
        return "", Theme.LOCAL_STATES.NONE
    end
    local local_state = normalizeLocalState(item.local_state)
    local base
    if isSeriesItem(item) then
        base = formatSeriesBadge(item)
    else
        base = formatBookBadge(item)
    end
    if local_state == Theme.LOCAL_STATES.READY then
        if base ~= "" then
            return base .. " · " .. _("离线"), local_state
        end
        return _("离线"), local_state
    end
    return base, local_state
end

-- ============================================================================
-- 1-Bit Visual Primitives
-- ============================================================================

-- 1. MonoButton
local MonoButton = Theme.BaseWidget:extend{
    text = "",
    selected = false,
    enabled = true,
    width = nil,
    height = nil,
    text_scale = 1.0,
    bold = false,
    font_size = 16,
    padding_h = nil,
    padding_v = nil,
    callback = nil,
    hold_callback = nil,
    radius = Theme.RADIUS,
    is_focusable = true,
    focusable = true,
    focused = false,
}

function MonoButton:init()
    self._explicit_bold = self.bold == true
    if self.enabled == nil then
        self.enabled = true
    end
    self.selected = (self.selected == true) or (self.inverted == true)
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.radius = Theme.RADIUS
    self.padding_h = self.padding_h or math.floor(14 * self.text_scale + 0.5)
    self.padding_v = self.padding_v or math.floor(8 * self.text_scale + 0.5)
    self:_applyStyle()
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function MonoButton:_applyStyle()
    self.radius = Theme.RADIUS
    if self.enabled == false then
        -- Disabled degrades cleanly to 1-bit white/black thin box (no gray text) and drops focusability.
        self.bg = Theme.WHITE
        self.fg = Theme.BLACK
        self.border = Theme.BORDER_THIN
        self.bold = false
        self.is_focusable = false
        self.focusable = false
        self.focused = false
    elseif self.selected == true then
        self.bg = Theme.BLACK
        self.fg = Theme.WHITE
        self.border = (self.bordersize ~= nil) and math.max(0, math.floor(tonumber(self.bordersize) or 0))
            or Theme.BORDER_THICK
        self.bold = true
        self.is_focusable = true
        self.focusable = true
    else
        self.bg = Theme.WHITE
        self.fg = Theme.BLACK
        self.border = (self.bordersize ~= nil) and math.max(0, math.floor(tonumber(self.bordersize) or 0))
            or Theme.BORDER_THIN
        self.bold = self._explicit_bold
        self.is_focusable = true
        self.focusable = true
    end
end

function MonoButton:_recomputeSize()
    local pt = Theme.scaleFont(self.font_size or 16, self.text_scale)
    local tw, th = Theme.measureText(self.text, pt, self.bold)
    local lines = 1
    if self.multiline == true then
        local max_lines = math.max(1, math.floor(tonumber(self.max_lines) or 2))
        local raw_text = tostring(self.text or "")
        local explicit_lines = 1
        for _nl in raw_text:gmatch("\n") do
            explicit_lines = explicit_lines + 1
        end
        local wrap_lines = 1
        if type(self.width) == "number" and self.width > 0 then
            local pad_x = (self.border > 0) and (self.border + 2) or 0
            local inner_w = math.max(1, self.width - 2 * pad_x)
            if tw > inner_w then
                wrap_lines = math.ceil(tw / inner_w)
            end
        elseif raw_text == "" then
            wrap_lines = 1
        else
            wrap_lines = max_lines
        end
        lines = math.min(max_lines, math.max(1, explicit_lines, wrap_lines))
    end
    local content_h = (lines > 1) and math.ceil(th * lines * 1.18) or th
    local w = self.width or (tw + 2 * self.padding_h + 2 * self.border)
    local h = self.height or (content_h + 2 * self.padding_v + 2 * self.border)
    self._size = Theme.newGeom(0, 0, math.max(24, math.floor(w)), math.max(24, math.floor(h)))
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function MonoButton:getSize()
    if not self._size then
        self:_recomputeSize()
    end
    return self._size:copy()
end

function MonoButton:setSelected(flag)
    self.selected = flag == true
    self:_applyStyle()
    self:_recomputeSize()
end

function MonoButton:setEnabled(flag)
    self.enabled = flag ~= false
    self:_applyStyle()
    self:_recomputeSize()
end

function MonoButton:setText(text)
    self.text = tostring(text or "")
    self:_recomputeSize()
end

function MonoButton:onFocus()
    if not self.is_focusable or self.enabled == false then
        return false
    end
    self.focused = true
    return true
end

function MonoButton:onUnfocus()
    self.focused = false
    return true
end

function MonoButton:onTap(_ges)
    if self.enabled == false then
        return false
    end
    if type(self.callback) == "function" then
        self.callback(self)
    end
    return true
end

-- INVARIANT(§1.6): KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function MonoButton:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function MonoButton:onHold(_ges)
    if self.enabled == false then
        return false
    end
    if type(self.hold_callback) == "function" then
        self.hold_callback(self)
        return true
    end
    return false
end

function MonoButton:onHoldSelect(arg, ges)
    return self:onHold(Theme.extractGesture(arg, ges))
end

function MonoButton:paintTo(bb, x, y)
    local sz = self:getSize()
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, self.bg)
    local bw = self.focused and Theme.BORDER_THICK or self.border
    Theme.paintBorder(bb, rx, ry, sz.w, sz.h, bw, Theme.BLACK)
    if self.focused and self.selected and sz.w > 8 and sz.h > 8 then
        Theme.paintBorder(bb, rx + 2, ry + 2, sz.w - 4, sz.h - 4, Theme.BORDER_THIN, Theme.WHITE)
    end

    local pt = Theme.scaleFont(self.font_size or 16, self.text_scale)
    local pad_x = (bw > 0) and (bw + 2) or 0
    local inner_w = math.max(1, sz.w - 2 * pad_x)
    local inner_h = math.max(1, sz.h - 2 * bw)
    Theme.paintText(bb, rx + pad_x, ry + bw, inner_w, inner_h, self.text, pt, {
        fg = self.fg,
        bg = self.bg,
        bold = self.bold,
        align = self.align or "center",
        multiline = self.multiline == true,
    })
end

Theme.MonoButton = MonoButton

-- 2. MonoChip (compact 0dp tag button)
local MonoChip = MonoButton:extend{
    font_size = 14,
}

function MonoChip:init()
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.padding_h = self.padding_h or math.floor(10 * self.text_scale + 0.5)
    self.padding_v = self.padding_v or math.floor(4 * self.text_scale + 0.5)
    MonoButton.init(self)
end

Theme.MonoChip = MonoChip

-- 3. MonoToggleRow (right-side 1-bit [开]/[关] box)
local MonoToggleRow = Theme.BaseWidget:extend{
    title = "",
    subtitle = nil,
    value = false,
    enabled = true,
    width = 480,
    height = nil,
    text_scale = 1.0,
    callback = nil,
    radius = Theme.RADIUS,
    is_focusable = true,
    focusable = true,
    focused = false,
}

function MonoToggleRow:init()
    if self.enabled == nil then
        self.enabled = true
    end
    if type(self.title) ~= "string" or self.title == "" then
        if type(self.label) == "string" and self.label ~= "" then
            self.title = self.label
        elseif type(self.text) == "string" and self.text ~= "" then
            self.title = self.text
        else
            self.title = ""
        end
    end
    if rawget(self, "value") == nil and self.checked ~= nil then
        self.value = self.checked == true
    else
        self.value = self.value == true
    end
    self.checked = self.value
    if type(self.callback) ~= "function" and type(self.on_toggle) == "function" then
        self.callback = self.on_toggle
    end
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.radius = Theme.RADIUS
    self.is_focusable = self.enabled
    self.focusable = self.enabled
    self.bg = Theme.WHITE
    self.fg = Theme.BLACK
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function MonoToggleRow:_recomputeSize()
    local title_pt = Theme.scaleFont(16, self.text_scale)
    local sub_pt = Theme.scaleFont(13, self.text_scale)
    local badge_pt = Theme.scaleFont(14, self.text_scale)
    local pad_v = math.floor(10 * self.text_scale + 0.5)
    local h = self.height
    if not h then
        local title_h = Theme.lineHeight(title_pt, true)
        local text_h = title_h + 2 * pad_v + 2
        if type(self.subtitle) == "string" and self.subtitle ~= "" then
            text_h = text_h + Theme.lineHeight(sub_pt, false) + 6
        end
        local badge_h = Theme.lineHeight(badge_pt, true) + 12
        h = math.max(text_h, badge_h + 2 * pad_v)
    end
    local w = math.max(120, math.floor(self.width or 480))
    self._size = Theme.newGeom(0, 0, w, math.max(36, math.floor(h)))
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function MonoToggleRow:getSize()
    if not self._size then
        self:_recomputeSize()
    end
    return self._size:copy()
end

function MonoToggleRow:getIndicatorText()
    return self.value and _("开") or _("关")
end

function MonoToggleRow:getBadgeLabel()
    return "[" .. self:getIndicatorText() .. "]"
end

function MonoToggleRow:setValue(val, silent)
    self.value = val == true
    self.checked = self.value
    if not silent and type(self.callback) == "function" then
        self.callback(self.value, self)
    end
end

function MonoToggleRow:setEnabled(flag)
    self.enabled = flag ~= false
    self.is_focusable = self.enabled
    self.focusable = self.enabled
    if not self.enabled then
        self.focused = false
    end
end

function MonoToggleRow:onFocus()
    if not self.is_focusable or self.enabled == false then
        return false
    end
    self.focused = true
    return true
end

function MonoToggleRow:onUnfocus()
    self.focused = false
    return true
end

function MonoToggleRow:onTap(_ges)
    if self.enabled == false then
        return false
    end
    self.value = not self.value
    self.checked = self.value
    if type(self.callback) == "function" then
        self.callback(self.value, self)
    end
    return true
end

function MonoToggleRow:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function MonoToggleRow:paintTo(bb, x, y)
    local sz = self:getSize()
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, Theme.WHITE)
    if self.focused then
        Theme.paintBorder(bb, rx, ry, sz.w, sz.h, Theme.BORDER_THICK, Theme.BLACK)
    else
        Theme.paintRect(bb, rx, ry + sz.h - 1, sz.w, Theme.BORDER_THIN, Theme.BLACK)
    end

    local pad_x = math.floor(12 * self.text_scale + 0.5)
    local badge_pt = Theme.scaleFont(14, self.text_scale)
    local badge_txt = self:getIndicatorText()
    local badge_tw, badge_th = Theme.measureText(badge_txt, badge_pt, true)
    local badge_w = math.max(44, math.floor(52 * self.text_scale + 0.5), math.floor((badge_tw or 0) + 20))
    local badge_h = math.min(sz.h - 8, math.max(26, math.floor((badge_th or 0) + 10)))
    local badge_x = rx + sz.w - pad_x - badge_w
    local badge_y = ry + math.floor((sz.h - badge_h) / 2)

    local box_bg = (self.value and self.enabled) and Theme.BLACK or Theme.WHITE
    local box_fg = (self.value and self.enabled) and Theme.WHITE or Theme.BLACK
    local box_bw = (self.value and self.enabled) and Theme.BORDER_THICK or Theme.BORDER_THIN
    Theme.paintRect(bb, badge_x, badge_y, badge_w, badge_h, box_bg)
    Theme.paintBorder(bb, badge_x, badge_y, badge_w, badge_h, box_bw, Theme.BLACK)
    Theme.paintText(bb, badge_x, badge_y, badge_w, badge_h, badge_txt, badge_pt, {
        fg = box_fg,
        bg = box_bg,
        bold = self.value and self.enabled,
        align = "center",
    })

    local text_w = math.max(1, badge_x - (rx + pad_x) - 8)
    local title_pt = Theme.scaleFont(16, self.text_scale)
    if type(self.subtitle) == "string" and self.subtitle ~= "" then
        local title_h = Theme.lineHeight(title_pt, true)
        local sub_pt = Theme.scaleFont(13, self.text_scale)
        local sub_h = Theme.lineHeight(sub_pt, false)
        local gap_y = 4
        local top_y = ry + math.max(4, math.floor((sz.h - (title_h + sub_h + gap_y)) / 2))
        Theme.paintText(bb, rx + pad_x, top_y, text_w, title_h, self.title, title_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "left",
        })
        Theme.paintText(bb, rx + pad_x, top_y + title_h + gap_y, text_w, sub_h, self.subtitle, sub_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = false,
            align = "left",
        })
    else
        Theme.paintText(bb, rx + pad_x, ry, text_w, sz.h, self.title, title_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "left",
        })
    end
end

Theme.MonoToggleRow = MonoToggleRow

-- 4. MonoStepper ([-] [val] [+])
local MonoStepper = Theme.BaseWidget:extend{
    title = "",
    value = 0,
    min = 0,
    max = 100,
    step = 1,
    unit = "",
    width = 480,
    height = nil,
    text_scale = 1.0,
    enabled = true,
    on_change = nil,
    callback = nil,
    radius = Theme.RADIUS,
    is_focusable = true,
    focusable = true,
    focused = false,
}

function MonoStepper:init()
    if self.enabled == nil then
        self.enabled = true
    end
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.radius = Theme.RADIUS
    self.min = tonumber(self.min) or 0
    self.max = tonumber(self.max) or 100
    if self.max < self.min then
        self.max = self.min
    end
    self.step = tonumber(self.step) or 1
    if self.step <= 0 then
        self.step = 1
    end
    self.unit = tostring(self.unit or "")
    self.value = self:_clamp(tonumber(self.value) or self.min)

    local btn_h = math.max(32, math.floor(34 * self.text_scale + 0.5), Theme.lineHeight(Theme.scaleFont(16, self.text_scale), true) + 12)
    local btn_w = math.max(36, math.floor(40 * self.text_scale + 0.5), btn_h)
    local this = self
    self.dec_button = MonoButton:new{
        text = "-",
        width = btn_w,
        height = btn_h,
        text_scale = self.text_scale,
        enabled = self.enabled and (self.value > self.min),
        callback = function()
            this:decrement()
        end,
    }
    self.inc_button = MonoButton:new{
        text = "+",
        width = btn_w,
        height = btn_h,
        text_scale = self.text_scale,
        enabled = self.enabled and (self.value < self.max),
        callback = function()
            this:increment()
        end,
    }
    self.is_focusable = self.enabled
    self.focusable = self.enabled
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function MonoStepper:_clamp(v)
    if v < self.min then
        return self.min
    end
    if v > self.max then
        return self.max
    end
    return v
end

function MonoStepper:_syncButtons()
    self.dec_button:setEnabled(self.enabled and (self.value > self.min))
    self.inc_button:setEnabled(self.enabled and (self.value < self.max))
end

function MonoStepper:_recomputeSize()
    local btn_sz = self.dec_button:getSize()
    local pad_v = math.floor(8 * self.text_scale + 0.5)
    local h = self.height or (btn_sz.h + 2 * pad_v)
    local w = math.max(180, math.floor(self.width or 480))
    self._size = Theme.newGeom(0, 0, w, math.max(40, math.floor(h)))
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function MonoStepper:getSize()
    if not self._size then
        self:_recomputeSize()
    end
    return self._size:copy()
end

function MonoStepper:getValueText()
    return tostring(self.value) .. self.unit
end

function MonoStepper:setValue(new_val, silent)
    local clamped = self:_clamp(tonumber(new_val) or self.value)
    local changed = clamped ~= self.value
    self.value = clamped
    self:_syncButtons()
    if changed and not silent then
        local cb = self.on_change or self.callback
        if type(cb) == "function" then
            cb(self.value, self)
        end
    end
    return self.value
end

function MonoStepper:decrement()
    if self.enabled == false then
        return self.value
    end
    return self:setValue(self.value - self.step)
end

function MonoStepper:increment()
    if self.enabled == false then
        return self.value
    end
    return self:setValue(self.value + self.step)
end

function MonoStepper:getFocusRow()
    local row = {}
    if self.dec_button and self.dec_button.is_focusable then
        row[#row + 1] = self.dec_button
    end
    if self.inc_button and self.inc_button.is_focusable then
        row[#row + 1] = self.inc_button
    end
    return row
end

function MonoStepper:onFocus()
    if not self.is_focusable or self.enabled == false then
        return false
    end
    self.focused = true
    return true
end

function MonoStepper:onUnfocus()
    self.focused = false
    return true
end

function MonoStepper:onTap(ges, maybe_ges)
    if self.enabled == false then
        return false
    end
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) == "table" and type(ev.pos) == "table" then
        if Theme.rectContainsPoint(self.dec_button.dimen, ev.pos) then
            return self.dec_button:onTap(ev)
        end
        if Theme.rectContainsPoint(self.inc_button.dimen, ev.pos) then
            return self.inc_button:onTap(ev)
        end
    end
    return false
end

function MonoStepper:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function MonoStepper:paintTo(bb, x, y)
    local sz = self:getSize()
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, Theme.WHITE)
    if self.focused then
        Theme.paintBorder(bb, rx, ry, sz.w, sz.h, Theme.BORDER_THICK, Theme.BLACK)
    else
        Theme.paintRect(bb, rx, ry + sz.h - 1, sz.w, Theme.BORDER_THIN, Theme.BLACK)
    end

    local pad_x = math.floor(12 * self.text_scale + 0.5)
    local gap = 6
    local inc_sz = self.inc_button:getSize()
    local dec_sz = self.dec_button:getSize()
    local val_pt = Theme.scaleFont(15, self.text_scale)
    local val_txt = self:getValueText()
    local val_tw = Theme.measureText(val_txt, val_pt, true)
    local val_w = math.max(56, math.floor(72 * self.text_scale + 0.5), math.floor((val_tw or 0) + 20))
    local ctrl_y = ry + math.floor((sz.h - inc_sz.h) / 2)

    local inc_x = rx + sz.w - pad_x - inc_sz.w
    local val_x = inc_x - gap - val_w
    local dec_x = val_x - gap - dec_sz.w

    self.dec_button:paintTo(bb, dec_x, ctrl_y)
    Theme.paintRect(bb, val_x, ctrl_y, val_w, inc_sz.h, Theme.WHITE)
    Theme.paintBorder(bb, val_x, ctrl_y, val_w, inc_sz.h, Theme.BORDER_THIN, Theme.BLACK)
    Theme.paintText(bb, val_x, ctrl_y, val_w, inc_sz.h, self:getValueText(), val_pt, {
        fg = Theme.BLACK,
        bg = Theme.WHITE,
        bold = true,
        align = "center",
    })
    self.inc_button:paintTo(bb, inc_x, ctrl_y)

    local title_w = math.max(1, dec_x - (rx + pad_x) - 8)
    local title_pt = Theme.scaleFont(16, self.text_scale)
    Theme.paintText(bb, rx + pad_x, ry, title_w, sz.h, self.title, title_pt, {
        fg = Theme.BLACK,
        bg = Theme.WHITE,
        bold = true,
        align = "left",
    })
end

Theme.MonoStepper = MonoStepper

-- 5. MonoHeader (pure white background + 1px solid black bottom line)
local function normalizeHeaderWidgets(primary_list, alt_list, single_widget, alias_field)
    local out = {}
    local src = nil
    if type(primary_list) == "table" and #primary_list > 0 then
        src = primary_list
    elseif type(alt_list) == "table" and #alt_list > 0 then
        src = alt_list
    elseif type(single_widget) == "table" and type(single_widget.paintTo) == "function" then
        out[1] = single_widget
        return out
    elseif type(alias_field) == "table" then
        if type(alias_field.paintTo) == "function" then
            out[1] = alias_field
            return out
        end
        src = alias_field
    end
    if type(src) == "table" then
        for i = 1, #src do
            if type(src[i]) == "table" then
                out[#out + 1] = src[i]
            end
        end
    end
    return out
end

local MonoHeader = Theme.BaseWidget:extend{
    title = "",
    subtitle = nil,
    left_button = nil,
    left_widgets = nil,
    left_buttons = nil,
    right_buttons = nil,
    right_widgets = nil,
    width = 600,
    height = nil,
    text_scale = 1.0,
    radius = Theme.RADIUS,
    is_focusable = false,
    focusable = false,
}

function MonoHeader:init()
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.radius = Theme.RADIUS
    self.bg = Theme.WHITE
    self.border_bottom = Theme.BORDER_THIN
    self.left_widgets = normalizeHeaderWidgets(self.left_widgets, self.left_buttons, self.left_button, self.left)
    self.left_button = self.left_widgets[1]
    self.right_widgets = normalizeHeaderWidgets(self.right_widgets, self.right_buttons, self.right_button, self.right)
    self.right_buttons = self.right_widgets
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function MonoHeader:_recomputeSize()
    local title_pt = Theme.scaleFont(18, self.text_scale)
    local sub_pt = Theme.scaleFont(13, self.text_scale)
    local min_h = Theme.lineHeight(title_pt, true) + math.floor(16 * self.text_scale + 0.5)
    if type(self.subtitle) == "string" and self.subtitle ~= "" then
        min_h = min_h + Theme.lineHeight(sub_pt, false) + 4
    end
    for i = 1, #self.left_widgets do
        local btn = self.left_widgets[i]
        if btn and type(btn.getSize) == "function" then
            min_h = math.max(min_h, btn:getSize().h + 12)
        end
    end
    for i = 1, #self.right_widgets do
        local btn = self.right_widgets[i]
        if btn and type(btn.getSize) == "function" then
            min_h = math.max(min_h, btn:getSize().h + 12)
        end
    end
    local w = math.max(120, math.floor(self.width or 600))
    local h = math.floor(self.height or min_h)
    self._size = Theme.newGeom(0, 0, w, math.max(36, h))
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function MonoHeader:getSize()
    if not self._size then
        self:_recomputeSize()
    end
    return self._size:copy()
end

function MonoHeader:getFocusRow()
    local row = {}
    for i = 1, #self.left_widgets do
        local btn = self.left_widgets[i]
        if btn and btn.is_focusable and btn.enabled ~= false then
            row[#row + 1] = btn
        end
    end
    for i = 1, #self.right_widgets do
        local btn = self.right_widgets[i]
        if btn and btn.is_focusable and btn.enabled ~= false then
            row[#row + 1] = btn
        end
    end
    return row
end

function MonoHeader:getFocusLayout()
    local row = self:getFocusRow()
    if #row > 0 then
        return { row }
    end
    return {}
end

function MonoHeader:onTap(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    for i = 1, #self.left_widgets do
        local btn = self.left_widgets[i]
        if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
            if type(btn.onTap) == "function" then
                return btn:onTap(ev)
            end
        end
    end
    for i = 1, #self.right_widgets do
        local btn = self.right_widgets[i]
        if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
            if type(btn.onTap) == "function" then
                return btn:onTap(ev)
            end
        end
    end
    return false
end

function MonoHeader:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function MonoHeader:onHold(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    for i = 1, #self.left_widgets do
        local btn = self.left_widgets[i]
        if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
            if type(btn.onHold) == "function" then
                return btn:onHold(ev)
            end
        end
    end
    for i = 1, #self.right_widgets do
        local btn = self.right_widgets[i]
        if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
            if type(btn.onHold) == "function" then
                return btn:onHold(ev)
            end
        end
    end
    return false
end

function MonoHeader:onHoldSelect(arg, ges)
    return self:onHold(Theme.extractGesture(arg, ges))
end

local function computeHeaderWidgetWidths(left_list, right_list, avail_w, gap)
    local left_w = {}
    local right_w = {}
    local total_w = 0
    local count = 0

    for i = 1, #left_list do
        local btn = left_list[i]
        local nw = btn._header_natural_w
        if not nw and type(btn.getSize) == "function" then
            nw = btn:getSize().w
            btn._header_natural_w = nw
        end
        nw = math.max(24, math.floor(nw or 40))
        left_w[i] = nw
        total_w = total_w + nw
        count = count + 1
    end
    for i = 1, #right_list do
        local btn = right_list[i]
        local nw = btn._header_natural_w
        if not nw and type(btn.getSize) == "function" then
            nw = btn:getSize().w
            btn._header_natural_w = nw
        end
        nw = math.max(24, math.floor(nw or 40))
        right_w[i] = nw
        total_w = total_w + nw
        count = count + 1
    end

    local sep_gaps = math.max(0, #left_list - 1) + math.max(0, #right_list - 1)
    if #left_list > 0 and #right_list > 0 then
        sep_gaps = sep_gaps + 1
    end
    local eff_gap = gap
    if (total_w + sep_gaps * eff_gap) > avail_w and count > 0 then
        eff_gap = math.min(eff_gap, 4)
        local budget = math.max(count * 24, avail_w - sep_gaps * eff_gap)
        if total_w > budget then
            local scale = budget / total_w
            local used = 0
            for i = 1, #left_w do
                left_w[i] = math.max(24, math.floor(left_w[i] * scale))
                used = used + left_w[i]
            end
            for i = 1, #right_w do
                right_w[i] = math.max(24, math.floor(right_w[i] * scale))
                used = used + right_w[i]
            end
            -- Trim any rounding excess from the widest button so left and right never overlap.
            while used > budget do
                local max_side, max_idx, max_val = nil, nil, 24
                for i = 1, #left_w do
                    if left_w[i] > max_val then
                        max_side, max_idx, max_val = "left", i, left_w[i]
                    end
                end
                for i = 1, #right_w do
                    if right_w[i] > max_val then
                        max_side, max_idx, max_val = "right", i, right_w[i]
                    end
                end
                if not max_side then
                    break
                end
                if max_side == "left" then
                    left_w[max_idx] = left_w[max_idx] - 1
                else
                    right_w[max_idx] = right_w[max_idx] - 1
                end
                used = used - 1
            end
        end
    end
    return left_w, right_w, eff_gap
end

function MonoHeader:paintTo(bb, x, y)
    local sz = self:getSize()
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, Theme.WHITE)
    Theme.paintRect(bb, rx, ry + sz.h - Theme.BORDER_THIN, sz.w, Theme.BORDER_THIN, Theme.BLACK)

    local pad_x = math.floor(12 * self.text_scale + 0.5)
    local avail_w = math.max(24, sz.w - 2 * pad_x)
    local left_widths, right_widths, gap = computeHeaderWidgetWidths(
        self.left_widgets,
        self.right_widgets,
        avail_w,
        8
    )

    local left_edge = rx + pad_x
    for i = 1, #self.left_widgets do
        local btn = self.left_widgets[i]
        if btn and type(btn.paintTo) == "function" then
            local target_w = left_widths[i]
            local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = target_w, h = sz.h - 12 }
            if bsz.w ~= target_w and type(btn._recomputeSize) == "function" then
                btn.width = target_w
                btn:_recomputeSize()
                bsz = btn:getSize()
            end
            local ly = ry + math.floor((sz.h - 1 - bsz.h) / 2)
            btn:paintTo(bb, left_edge, ly)
            if not btn.dimen or btn.dimen.x ~= left_edge or btn.dimen.y ~= ly then
                btn.dimen = Theme.newGeom(left_edge, ly, bsz.w, bsz.h)
            end
            left_edge = left_edge + bsz.w + gap
        end
    end

    local right_edge = rx + sz.w - pad_x
    for i = #self.right_widgets, 1, -1 do
        local btn = self.right_widgets[i]
        if btn and type(btn.paintTo) == "function" then
            local target_w = right_widths[i]
            local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = target_w, h = sz.h - 12 }
            if bsz.w ~= target_w and type(btn._recomputeSize) == "function" then
                btn.width = target_w
                btn:_recomputeSize()
                bsz = btn:getSize()
            end
            right_edge = right_edge - bsz.w
            local by = ry + math.floor((sz.h - 1 - bsz.h) / 2)
            btn:paintTo(bb, right_edge, by)
            if not btn.dimen or btn.dimen.x ~= right_edge or btn.dimen.y ~= by then
                btn.dimen = Theme.newGeom(right_edge, by, bsz.w, bsz.h)
            end
            right_edge = right_edge - gap
        end
    end

    local title_w = right_edge - left_edge
    if title_w > 4 and type(self.title) == "string" and self.title ~= "" then
        local title_pt = Theme.scaleFont(18, self.text_scale)
        if type(self.subtitle) == "string" and self.subtitle ~= "" then
            local title_h = Theme.lineHeight(title_pt, true)
            local sub_pt = Theme.scaleFont(13, self.text_scale)
            local sub_h = Theme.lineHeight(sub_pt, false)
            local top_y = ry + math.max(2, math.floor((sz.h - 1 - (title_h + sub_h + 2)) / 2))
            Theme.paintText(bb, left_edge, top_y, title_w, title_h, self.title, title_pt, {
                fg = Theme.BLACK,
                bg = Theme.WHITE,
                bold = true,
                align = "left",
            })
            Theme.paintText(bb, left_edge, top_y + title_h + 2, title_w, sub_h, self.subtitle, sub_pt, {
                fg = Theme.BLACK,
                bg = Theme.WHITE,
                bold = false,
                align = "left",
            })
        else
            Theme.paintText(bb, left_edge, ry, title_w, sz.h - 1, self.title, title_pt, {
                fg = Theme.BLACK,
                bg = Theme.WHITE,
                bold = true,
                align = "left",
            })
        end
    end
end

Theme.MonoHeader = MonoHeader

-- 6. MonoDivider (crisp horizontal 1-bit rule)
local MonoDivider = Theme.BaseWidget:extend{
    width = 100,
    thickness = Theme.BORDER_THIN,
    radius = Theme.RADIUS,
    is_focusable = false,
    focusable = false,
}

function MonoDivider:init()
    self.radius = Theme.RADIUS
    self.thickness = math.max(1, math.floor(tonumber(self.thickness) or Theme.BORDER_THIN))
    self.width = math.max(1, math.floor(tonumber(self.width) or 100))
    self._size = Theme.newGeom(0, 0, self.width, self.thickness)
    self.dimen = self._size:copy()
end

function MonoDivider:getSize()
    return self._size:copy()
end

function MonoDivider:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    self.dimen = Theme.newGeom(rx, ry, self.width, self.thickness)
    Theme.paintRect(bb, rx, ry, self.width, self.thickness, Theme.BLACK)
end

Theme.MonoDivider = MonoDivider

return Theme
