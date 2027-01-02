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

-- INVARIANT(§1.1, §1.6)

-- Check type == "table" on each alias because Lua/LuaJIT require() stores a truthy
-- userdata sentinel in package.loaded[modname] while the chunk is executing.
local existing_theme = (type(package.loaded["ui.theme"]) == "table" and package.loaded["ui.theme"])
    or (type(package.loaded["ui/theme"]) == "table" and package.loaded["ui/theme"])
    or nil
if type(existing_theme) == "table" then
    package.loaded["ui.theme"] = existing_theme
    package.loaded["ui/theme"] = existing_theme
    return existing_theme
end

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

local I18n = safeRequire("ui.i18n") or safeRequire("ui/i18n")
local _ = (type(I18n) == "table" and type(I18n.t) == "function") and I18n.t or function(s)
    return s
end
Theme.tr = _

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
Theme.THEME_MODES = { "follow_host", "light", "dark" }
Theme.DEFAULT_THEME_MODE = "follow_host"
Theme.LOCAL_STATES = {
    NONE = "none",
    QUEUED = "queued",
    DOWNLOADING = "downloading",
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

-- explicit safe release for Blitbuffer and transient text widgets.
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
                -- explicitly free transient TextWidget buffers on all paths.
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
                -- explicitly free transient TextBoxWidget buffer.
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
            -- explicitly free transient TextWidget buffer.
            Theme.safeFree(tw)
        end
    end
end

-- KOReader InputContainer:onGesture dispatches Event:new(eventname, gsseq.args, ev),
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
    if raw == Theme.LOCAL_STATES.READY or raw == Theme.LOCAL_STATES.DOWNLOADING
        or raw == Theme.LOCAL_STATES.QUEUED or raw == Theme.LOCAL_STATES.NONE then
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
        local is_virtual = (item.virtualChapter == true)
            or (item.virtual_chapter == true)
            or (type(item.raw) == "table" and (item.raw.virtualChapter == true or item.raw.virtual_chapter == true))
        if is_virtual then
            local pack_tag = _("[合集]")
            base = (base ~= "") and (pack_tag .. " " .. base) or pack_tag
        end
    end
    if local_state == Theme.LOCAL_STATES.READY then
        if base ~= "" then
            return base .. " · " .. _("离线"), local_state
        end
        return _("离线"), local_state
    elseif local_state == Theme.LOCAL_STATES.DOWNLOADING then
        if base ~= "" then
            return base .. " · " .. _("下载中"), local_state
        end
        return _("下载中"), local_state
    end
    return base, local_state
end

-- ============================================================================
-- Polarity Palette & Zero-Copy Media Invert Compensation (Night Mode)
-- ============================================================================

local current_theme_mode = Theme.DEFAULT_THEME_MODE

function Theme.normalizeThemeMode(mode)
    if mode == "follow_host" or mode == "light" or mode == "dark" then
        return mode
    end
    return Theme.DEFAULT_THEME_MODE
end

function Theme.getThemeModeLabel(mode)
    local norm = Theme.normalizeThemeMode(mode)
    if norm == "light" then return _("白天") end
    if norm == "dark" then return _("黑夜") end
    return _("跟随宿主")
end

-- Reads host Screen.night_mode safely in live KOReader and offline tests.
function Theme.isHostNightMode(screen)
    if type(screen) ~= "nil" then
        local t = type(screen)
        if t == "table" or t == "userdata" or t == "cdata" then
            local ok_nm, nm = pcall(indexField, screen, "night_mode")
            return ok_nm and nm == true or false
        end
        return false
    end
    local Device = safeRequire("device")
    if type(Device) == "table" and type(Device.screen) ~= "nil" and Device.screen ~= false then
        local ok_nm, nm = pcall(indexField, Device.screen, "night_mode")
        if ok_nm and type(nm) == "boolean" then
            return nm
        end
    end
    if type(G_reader_settings) ~= "nil" then
        local fn = Theme.getMethod(G_reader_settings, "isTrue") or Theme.getMethod(G_reader_settings, "readSetting")
        if fn then
            local ok_s, val = pcall(fn, G_reader_settings, "night_mode")
            if ok_s then return val == true end
        end
    end
    return false
end

-- XOR anti-double-invert polarity resolver: host Screen.night_mode inverts the
-- framebuffer on blit, so logical software polarity flips only when desired UI
-- polarity differs from host framebuffer inversion.
function Theme.resolvePolarity(theme_mode, screen)
    local mode = Theme.normalizeThemeMode(theme_mode)
    local host_night = Theme.isHostNightMode(screen)
    local want_dark_ui = (mode == "dark") or (mode == "follow_host" and host_night)
    return {
        theme_mode = mode,
        host_night_mode = host_night,
        want_dark_ui = want_dark_ui,
        sw_dark_ui = (want_dark_ui ~= host_night),
        compensate_media_invert = host_night,
    }
end

function Theme.setThemeMode(theme_mode, screen)
    current_theme_mode = Theme.normalizeThemeMode(theme_mode)
    return Theme.resolvePolarity(current_theme_mode, screen)
end

function Theme.getThemeMode()
    return current_theme_mode
end

function Theme.getPolarity(screen)
    return Theme.resolvePolarity(current_theme_mode, screen)
end

local function pickPolarityColor(use_dark, dark_color, light_color)
    if use_dark then return dark_color end
    return light_color
end

function Theme.surface(screen)
    return pickPolarityColor(Theme.getPolarity(screen).sw_dark_ui, Theme.BLACK, Theme.WHITE)
end

Theme.getSurface = Theme.surface

function Theme.ink(screen)
    return pickPolarityColor(Theme.getPolarity(screen).sw_dark_ui, Theme.WHITE, Theme.BLACK)
end

function Theme.accentBg(screen)
    return pickPolarityColor(Theme.getPolarity(screen).sw_dark_ui, Theme.WHITE, Theme.BLACK)
end

function Theme.accentInk(screen)
    return pickPolarityColor(Theme.getPolarity(screen).sw_dark_ui, Theme.BLACK, Theme.WHITE)
end

-- Keeps reader margins physically black under dark UI or inverted manga without double-invert.
function Theme.readerCanvasBg(screen, user_invert_colors)
    local pol = Theme.getPolarity(screen)
    local want_dark_canvas = pol.want_dark_ui or (user_invert_colors == true)
    return pickPolarityColor(want_dark_canvas ~= pol.host_night_mode, Theme.BLACK, Theme.WHITE)
end

-- Zero-copy in-place framebuffer compensation for media rects when host night mode
-- will invert the final output. Never allocates via copy():invert() (512MB RAM cap).
function Theme.applyMediaInvertCompensation(bb, rect, screen)
    if Theme.getPolarity(screen).compensate_media_invert ~= true then
        return false
    end
    if type(bb) == "nil" or bb == false or type(rect) ~= "table" then
        return false
    end
    local invert_fn = Theme.getMethod(bb, "invertRect")
    if not invert_fn then
        return false
    end
    local bb_w = readScreenDimension(bb, "getWidth", "w", "width")
    local bb_h = readScreenDimension(bb, "getHeight", "h", "height")
    if not bb_w or not bb_h then
        return false
    end
    local rx, ry = tonumber(rect.x), tonumber(rect.y)
    local rw, rh = tonumber(rect.w), tonumber(rect.h)
    if not rx or not ry or not rw or not rh
        or rx ~= rx or ry ~= ry or rw ~= rw or rh ~= rh then
        return false
    end
    rw, rh = math.floor(rw), math.floor(rh)
    if rw <= 0 or rh <= 0 then
        return false
    end
    local x1, y1 = math.floor(rx), math.floor(ry)
    local x2 = math.min(math.floor(bb_w), x1 + rw)
    local y2 = math.min(math.floor(bb_h), y1 + rh)
    x1, y1 = math.max(0, x1), math.max(0, y1)
    local cw, ch = x2 - x1, y2 - y1
    if cw <= 0 or ch <= 0 then
        return false
    end
    local ok_inv = pcall(invert_fn, bb, x1, y1, cw, ch)
    return ok_inv == true
end

-- ============================================================================
-- 16-Level E-Ink Semantic Tokens & Drawing Primitives (ui/theme_tokens.lua)
-- ============================================================================

local ThemeTokens = require("ui.theme_tokens")
ThemeTokens.attach(Theme, Blitbuffer)

-- ============================================================================
-- 1-Bit & 16-Level Visual Primitives (factory-attached from ui/mono_controls.lua)
-- ============================================================================

local MonoControls = require("ui.mono_controls")
MonoControls.attach(Theme, _)

package.loaded["ui.theme"] = Theme
package.loaded["ui/theme"] = Theme

return Theme
