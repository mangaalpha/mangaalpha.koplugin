--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1:1 Android E-Ink 4-stage 5-Tab online-only bookshelf shell:
- 0ms offline-first open (NEVER gates construction on NetworkMgr:runWhenConnected/runWhenOnline);
- 100% online bookshelf (NEVER scans local device books, UD-05), with clean
  `offline_shelf_provider` seam for future offline downloads;
- 5 Tabs: Home (recent/continue), Library (library/4-sort/merge_bangumi/search),
  Collections (L1/L2), ReadLists (L1/L2), History;
- Hidden disk cover cache under `Storage.getCoverCachePath` (`cache/covers/`, NEVER `/tmp`),
  prefetch lane scheduling, immediate cancellation + generation guard on navigation,
  bounded retry on HTTP 503 / empty body, explicit Blitbuffer `:free()` (§1.1, §1.3, §1.4);
- Periodic full refresh (`shelf_full_refresh_every`), PgFwd/PgBack hardware keys,
  zero-empty-row FocusManager layout, and NickelMenu/KUAL exit routing.
--]]--

local H = {}

function H.safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, mod_name:gsub("/", "."))
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local _ = H.safeRequire("gettext")
if type(_) ~= "function" then
    _ = function(s)
        return s
    end
end

local lfs = H.safeRequire("libs/libkoreader-lfs") or H.safeRequire("lfs")

local function resolveBaseClass()
    local fm = H.safeRequire("ui/widget/focusmanager")
    if type(fm) == "table" and type(fm.extend) == "function" then
        return fm
    end
    local ic = H.safeRequire("ui/widget/container/inputcontainer")
    if type(ic) == "table" and type(ic.extend) == "function" then
        return ic
    end
    local wc = H.safeRequire("ui/widget/container/widgetcontainer")
    if type(wc) == "table" and type(wc.extend) == "function" then
        return wc
    end
    local Base = {}
    Base.__index = Base
    function Base:extend(tbl)
        tbl = tbl or {}
        tbl.__index = tbl
        return setmetatable(tbl, { __index = self })
    end
    function Base:_init()
        self._ordered_touch_zones = self._ordered_touch_zones or {}
        self._zones = self._zones or {}
        self.ges_events = self.ges_events or {}
        self.key_events = self.key_events or {}
    end
    function Base:new(o)
        o = o or {}
        setmetatable(o, self)
        self.__index = self
        if type(o._init) == "function" then
            o:_init()
        end
        if type(o.init) == "function" then
            o:init()
        end
        return o
    end
    return Base
end

local BaseWidget = resolveBaseClass()

-- Bounded retry policy for deferred cover generation (HTTP 503 or empty body).
local COVER_RETRY_MAX_DEFAULT = 2
local COVER_RETRY_DELAYS_DEFAULT = { 0.5, 1.5 }

-- ============================================================================
-- Internal Utility Helpers
-- ============================================================================

function H.trim(str)
    if type(str) ~= "string" then
        return ""
    end
    return str:match("^%s*(.-)%s*$") or ""
end

function H.safeFreeBlitbuffer(bb)
    -- INVARIANT(§1.1): Explicit Blitbuffer release on every normal and error path.
    if type(bb) == "table" or type(bb) == "userdata" then
        local ok_fn, free_fn = pcall(function()
            return bb.free
        end)
        if ok_fn and type(free_fn) == "function" then
            pcall(free_fn, bb)
        end
    end
end

function H.fileSize(path)
    if type(path) ~= "string" or path == "" then
        return 0
    end
    if lfs and type(lfs.attributes) == "function" then
        local attr = lfs.attributes(path)
        if attr and attr.mode == "file" then
            return tonumber(attr.size) or 0
        end
        return 0
    end
    local fh = io.open(path, "rb")
    if not fh then
        return 0
    end
    local sz = fh:seek("end") or 0
    fh:close()
    return sz
end

function H.appendRow(layout, row)
    if type(row) ~= "table" then
        return
    end
    local clean = {}
    for i = 1, #row do
        if row[i] ~= nil then
            clean[#clean + 1] = row[i]
        end
    end
    if #clean > 0 then
        layout[#layout + 1] = clean
    end
end

function H.appendRows(dst, src)
    if type(src) ~= "table" then
        return
    end
    for i = 1, #src do
        H.appendRow(dst, src[i])
    end
end

function H.resolveProxy(injected, mod_name, fallback)
    local primary = injected or H.safeRequire(mod_name)
    if type(primary) ~= "table" then
        return fallback
    end
    return setmetatable({}, {
        __index = function(_tbl, key)
            local val = primary[key]
            -- Use type(val) ~= "nil" rather than val ~= nil so LuaJIT FFI cdata (e.g. Color8)
            -- never triggers Blitbuffer Color:__eq(cdata, nil) metamethod crash.
            if type(val) ~= "nil" then
                return val
            end
            return fallback[key]
        end,
    })
end

function H.defaultClock()
    local ffi_util = H.safeRequire("ffi/util")
    if ffi_util and type(ffi_util.getMonotonicTime) == "function" then
        return function()
            local sec, usec = ffi_util.getMonotonicTime()
            return (sec or 0) + ((usec or 0) * 1e-6)
        end
    end
    return os.clock
end

function H.isContiguousArray(tbl)
    if type(tbl) ~= "table" then
        return false, 0
    end
    local count = 0
    local max_idx = 0
    for k in pairs(tbl) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
            return false, 0
        end
        count = count + 1
        if k > max_idx then
            max_idx = k
        end
    end
    if count == 0 then
        return true, 0
    end
    return count == max_idx, max_idx
end

function H.unionRect(a, b)
    if not a then
        return b
    end
    if not b then
        return a
    end
    local x1 = math.min(a.x or 0, b.x or 0)
    local y1 = math.min(a.y or 0, b.y or 0)
    local x2 = math.max((a.x or 0) + (a.w or 0), (b.x or 0) + (b.w or 0))
    local y2 = math.max((a.y or 0) + (a.h or 0), (b.y or 0) + (b.h or 0))
    return { x = x1, y = y1, w = math.max(0, x2 - x1), h = math.max(0, y2 - y1) }
end

-- ============================================================================
-- Lightweight Fallback Shims for Wave K-2 Track 1 Modules
-- (ui/theme, ui/widgets, ui/modal_sheet)
-- ============================================================================

local FallbackTheme = {
    RADIUS = 0,
    BORDER_THIN = 1,
    BORDER_THICK = 2,
}

function FallbackTheme.clampTextScale(s)
    local n = tonumber(s) or 1.0
    if n < 0.85 then
        return 0.85
    end
    if n > 1.35 then
        return 1.35
    end
    return n
end

function FallbackTheme.scaleFont(pt, s)
    local scale = FallbackTheme.clampTextScale(s)
    return math.max(10, math.floor((tonumber(pt) or 16) * scale + 0.5))
end

function FallbackTheme.getScreenMetrics(screen)
    local w = 1072
    local h = 1448
    local dpi = 300
    if type(screen) == "table" then
        if type(screen.getWidth) == "function" then
            local ok_w, sw = pcall(screen.getWidth, screen)
            if ok_w and type(sw) == "number" and sw > 0 then
                w = sw
            end
        end
        if type(screen.getHeight) == "function" then
            local ok_h, sh = pcall(screen.getHeight, screen)
            if ok_h and type(sh) == "number" and sh > 0 then
                h = sh
            end
        end
        if type(screen.getDPI) == "function" then
            local ok_d, sd = pcall(screen.getDPI, screen)
            if ok_d and type(sd) == "number" and sd > 0 then
                dpi = sd
            end
        end
    end
    local diag_in = math.sqrt(w * w + h * h) / dpi
    return {
        w = w,
        h = h,
        width = w,
        height = h,
        dpi = dpi,
        diag_in = diag_in,
        is_landscape = w > h,
    }
end

function FallbackTheme.formatItemBadge(item)
    if type(item) ~= "table" then
        return ""
    end
    local rp = item.readProgress or item.read_progress
    if type(rp) == "table" then
        if rp.completed == true then
            return _("已读")
        end
        local page = tonumber(rp.page)
        local media = type(item.media) == "table" and item.media or nil
        local total = (media and tonumber(media.pagesCount)) or tonumber(item.pagesCount) or tonumber(item.page_count)
        if page and page > 0 then
            if total and total > 0 then
                return string.format("%d/%d", page, total)
            end
            return string.format("P.%d", page)
        end
    end
    local books_count = tonumber(item.booksCount or item.books_count)
    if books_count and books_count > 0 then
        return string.format("%d卷", books_count)
    end
    if type(item.seriesIds) == "table" then
        return string.format("%d部", #item.seriesIds)
    end
    if type(item.bookIds) == "table" then
        return string.format("%d卷", #item.bookIds)
    end
    return ""
end

local function makeSimpleWidgetClass(kind)
    local Cls = {}
    Cls.__index = Cls
    function Cls:new(opts)
        local obj = {}
        if type(opts) == "table" then
            for k, v in pairs(opts) do
                obj[k] = v
            end
        end
        obj._widget_kind = kind
        return setmetatable(obj, self)
    end
    function Cls:getSize()
        return { w = self.width or 100, h = self.height or 44 }
    end
    function Cls:paintTo()
        -- No-op fallback outside KOReader paint pipeline.
    end
    function Cls:onFocus()
        self.focused = true
    end
    function Cls:onUnfocus()
        self.focused = false
    end
    function Cls:onPress()
        if type(self.on_toggle) == "function" then
            self.checked = self.checked ~= true
            self.on_toggle(self.checked)
            return true
        end
        if type(self.callback) == "function" then
            self.callback()
            return true
        end
        return false
    end
    return Cls
end

FallbackTheme.MonoButton = makeSimpleWidgetClass("MonoButton")
FallbackTheme.MonoChip = makeSimpleWidgetClass("MonoChip")
FallbackTheme.MonoToggleRow = makeSimpleWidgetClass("MonoToggleRow")
FallbackTheme.MonoHeader = makeSimpleWidgetClass("MonoHeader")

local FallbackWidgets = {
    COVER_REFRESH_COALESCE_SEC = 0.20,
    COVER_REFRESH_MAX_WAIT_SEC = 0.45,
}

function FallbackWidgets.computeGridLayout(metrics, grid_density, opts)
    metrics = type(metrics) == "table" and metrics or FallbackTheme.getScreenMetrics(nil)
    opts = type(opts) == "table" and opts or {}
    local w = metrics.width or metrics.w or 1072
    local h = metrics.height or metrics.h or 1448
    local dpi = metrics.dpi or 300
    local diag_in = metrics.diag_in or (math.sqrt(w * w + h * h) / dpi)
    local is_landscape = (metrics.is_landscape ~= nil) and metrics.is_landscape or (w > h)

    local density = tostring(grid_density or "standard")
    local cols, rows
    if is_landscape then
        if density == "compact" then
            cols = diag_in >= 8.5 and 6 or 5
            rows = 3
        elseif density == "comfortable" or density == "large" then
            cols = diag_in >= 8.5 and 4 or 3
            rows = 2
        else
            cols = diag_in >= 8.5 and 5 or 4
            rows = 2
        end
    else
        if density == "compact" then
            cols = diag_in >= 8.5 and 5 or 4
            rows = diag_in >= 8.5 and 4 or 3
        elseif density == "comfortable" or density == "large" then
            cols = diag_in >= 8.5 and 3 or 2
            rows = 3
        else
            cols = diag_in >= 8.5 and 4 or 3
            rows = 3
        end
    end

    local pad_x = math.max(8, math.floor(w * 0.015))
    local pad_y = math.max(6, math.floor(h * 0.008))
    local gap_x = math.max(8, math.floor(w * 0.014))
    local gap_y = math.max(8, math.floor(h * 0.010))
    local chrome_h = (opts.header_h or 56) + (opts.pager_h or 48) + (opts.tab_h or 52) + (opts.banner_h or 0)
    local avail_w = math.max(cols * 60, w - pad_x * 2)
    local avail_h = math.max(rows * 90, (opts.available_h or (h - chrome_h)) - pad_y * 2)

    local card_w = math.max(48, math.floor((avail_w - gap_x * (cols - 1)) / cols))
    local card_h = math.max(72, math.floor((avail_h - gap_y * (rows - 1)) / rows))
    local title_h = math.max(24, math.floor(card_h * 0.18))
    local cover_w = card_w
    local cover_h = math.max(40, card_h - title_h)

    return {
        cols = cols,
        rows = rows,
        page_size = cols * rows,
        card_w = card_w,
        card_h = card_h,
        cover_w = cover_w,
        cover_h = cover_h,
        title_h = title_h,
        gap_x = gap_x,
        gap_y = gap_y,
        pad_x = pad_x,
        pad_y = pad_y,
    }
end

FallbackWidgets.DashedPlaceholderBox = makeSimpleWidgetClass("DashedPlaceholderBox")

-- Fallback coalescer using UIManager:scheduleIn / unschedule (NEVER UIManager:debounce, §1.6).
local FallbackCoalescer = {}
FallbackCoalescer.__index = FallbackCoalescer

function FallbackCoalescer.new(opts)
    opts = type(opts) == "table" and opts or {}
    local self = setmetatable({
        _coalesce_sec = tonumber(opts.coalesce_sec) or FallbackWidgets.COVER_REFRESH_COALESCE_SEC,
        _max_wait_sec = tonumber(opts.max_wait_sec) or FallbackWidgets.COVER_REFRESH_MAX_WAIT_SEC,
        _on_flush = opts.on_flush,
        _ui_manager = opts.ui_manager,
        _clock = opts.clock or H.defaultClock(),
        _dirty_rect = nil,
        _first_mark_t = nil,
        _scheduled = false,
    }, FallbackCoalescer)
    self._flush_cb = function()
        self:flush()
    end
    return self
end

function FallbackCoalescer:markDirty(rect)
    local now = self._clock()
    self._dirty_rect = H.unionRect(self._dirty_rect, rect or { x = 0, y = 0, w = 1, h = 1 })
    if not self._first_mark_t then
        self._first_mark_t = now
    end
    local elapsed = now - self._first_mark_t
    local remaining_max = self._max_wait_sec - elapsed
    if remaining_max <= 0 then
        self:flush()
        return
    end
    local delay = math.min(self._coalesce_sec, remaining_max)
    local ui_mgr = self._ui_manager or H.safeRequire("ui/uimanager")
    if ui_mgr and type(ui_mgr.scheduleIn) == "function" then
        if self._scheduled and type(ui_mgr.unschedule) == "function" then
            ui_mgr:unschedule(self._flush_cb)
        end
        self._scheduled = true
        ui_mgr:scheduleIn(delay, self._flush_cb)
    else
        self:flush()
    end
end

function FallbackCoalescer:flush()
    local ui_mgr = self._ui_manager or H.safeRequire("ui/uimanager")
    if self._scheduled and ui_mgr and type(ui_mgr.unschedule) == "function" then
        ui_mgr:unschedule(self._flush_cb)
    end
    self._scheduled = false
    local rect = self._dirty_rect
    self._dirty_rect = nil
    self._first_mark_t = nil
    if rect and type(self._on_flush) == "function" then
        self._on_flush(rect)
    end
end

function FallbackCoalescer:cancel()
    local ui_mgr = self._ui_manager or H.safeRequire("ui/uimanager")
    if self._scheduled and ui_mgr and type(ui_mgr.unschedule) == "function" then
        ui_mgr:unschedule(self._flush_cb)
    end
    self._scheduled = false
    self._dirty_rect = nil
    self._first_mark_t = nil
end

FallbackWidgets.CoverRefreshCoalescer = FallbackCoalescer

local FallbackStaticGrid = {}
FallbackStaticGrid.__index = FallbackStaticGrid

function FallbackStaticGrid:new(opts)
    opts = type(opts) == "table" and opts or {}
    local grid = setmetatable({
        items = {},
        layout = opts.layout or FallbackWidgets.computeGridLayout(nil, "standard"),
        text_scale = opts.text_scale or 1.0,
        on_select = opts.on_select,
        on_hold = opts.on_hold,
        on_flush_dirty = opts.on_flush_dirty,
        _cards = {},
        _coalescer = FallbackCoalescer.new({
            coalesce_sec = opts.coalesce_sec or FallbackWidgets.COVER_REFRESH_COALESCE_SEC,
            max_wait_sec = opts.max_wait_sec or FallbackWidgets.COVER_REFRESH_MAX_WAIT_SEC,
            ui_manager = opts.ui_manager,
            on_flush = opts.on_flush_dirty,
        }),
    }, self)
    grid:setItems(opts.items or {}, grid.layout)
    return grid
end

function FallbackStaticGrid:setItems(items, layout)
    self:freeCovers()
    self.items = type(items) == "table" and items or {}
    if type(layout) == "table" then
        self.layout = layout
    end
    self._cards = {}
    local cols = math.max(1, (self.layout and self.layout.cols) or 3)
    local card_w = (self.layout and self.layout.card_w) or 200
    local card_h = (self.layout and self.layout.card_h) or 300
    local gap_x = (self.layout and self.layout.gap_x) or 8
    local gap_y = (self.layout and self.layout.gap_y) or 8
    local pad_x = (self.layout and self.layout.pad_x) or 12
    local pad_y = (self.layout and self.layout.pad_y) or 8

    for idx = 1, #self.items do
        local item = self.items[idx]
        local r = math.floor((idx - 1) / cols)
        local c = (idx - 1) % cols
        local card = {
            _widget_kind = "GridCard",
            index = idx,
            item = item,
            id = item.id,
            cover_key = item.cover_key or item.id,
            key = item.key or item.id,
            thumbnail_kind = item.thumbnail_kind,
            thumbnail_id = item.thumbnail_id,
            placeholder = FallbackWidgets.DashedPlaceholderBox:new{
                width = (self.layout and self.layout.cover_w) or card_w,
                height = (self.layout and self.layout.cover_h) or card_h,
            },
            cover_bb = nil,
            rect = {
                x = pad_x + c * (card_w + gap_x),
                y = pad_y + r * (card_h + gap_y),
                w = card_w,
                h = card_h,
            },
            callback = function()
                if type(self.on_select) == "function" then
                    self.on_select(item)
                end
            end,
            hold_callback = function()
                if type(self.on_hold) == "function" then
                    self.on_hold(item)
                end
            end,
        }
        self._cards[idx] = card
    end
end

function FallbackStaticGrid:setCoverBlitbuffer(key, bb)
    local key_str = tostring(key)
    for i = 1, #self._cards do
        local card = self._cards[i]
        local thumb_key = (card.thumbnail_kind and card.thumbnail_id)
            and (tostring(card.thumbnail_kind) .. ":" .. tostring(card.thumbnail_id))
            or nil
        if card.cover_key == key
            or card.key == key
            or card.id == key
            or card.id == key_str
            or (thumb_key and thumb_key == key_str)
            or card.index == key
        then
            if card.cover_bb and card.cover_bb ~= bb then
                H.safeFreeBlitbuffer(card.cover_bb)
            end
            card.cover_bb = bb
            if self._coalescer then
                self._coalescer:markDirty(card.rect)
            elseif type(self.on_flush_dirty) == "function" then
                self.on_flush_dirty(card.rect)
            end
            return true
        end
    end
    return false
end

function FallbackStaticGrid:freeCovers()
    if self._coalescer then
        self._coalescer:cancel()
    end
    for i = 1, #self._cards do
        local card = self._cards[i]
        if card.cover_bb then
            H.safeFreeBlitbuffer(card.cover_bb)
            card.cover_bb = nil
        end
    end
end

function FallbackStaticGrid:getFocusLayout()
    local rows = {}
    local cols = math.max(1, (self.layout and self.layout.cols) or 3)
    local cur_row = {}
    for i = 1, #self._cards do
        cur_row[#cur_row + 1] = self._cards[i]
        if #cur_row == cols then
            H.appendRow(rows, cur_row)
            cur_row = {}
        end
    end
    H.appendRow(rows, cur_row)
    return rows
end

function FallbackStaticGrid:getSize()
    local l = self.layout or {}
    local cols = l.cols or 3
    local rows = l.rows or 3
    return {
        w = (l.pad_x or 12) * 2 + cols * (l.card_w or 200) + math.max(0, cols - 1) * (l.gap_x or 8),
        h = (l.pad_y or 8) * 2 + rows * (l.card_h or 300) + math.max(0, rows - 1) * (l.gap_y or 8),
    }
end

function FallbackStaticGrid:paintTo()
    -- No-op fallback outside KOReader paint pipeline.
end

FallbackWidgets.StaticGrid = FallbackStaticGrid

local FallbackPagerBar = {}
FallbackPagerBar.__index = FallbackPagerBar

function FallbackPagerBar:new(opts)
    opts = type(opts) == "table" and opts or {}
    local bar = setmetatable({
        _widget_kind = "EinkPagerBar",
        page = tonumber(opts.page) or 1,
        total_pages = math.max(1, tonumber(opts.total_pages) or 1),
        width = opts.width or 1072,
        text_scale = opts.text_scale or 1.0,
        on_prev = opts.on_prev,
        on_next = opts.on_next,
        on_jump = opts.on_jump,
    }, self)
    bar:_rebuildButtons()
    return bar
end

function FallbackPagerBar:_rebuildButtons()
    self._prev_btn = FallbackTheme.MonoButton:new{
        text = _("上一页"),
        enabled = self.page > 1,
        callback = function()
            if type(self.on_prev) == "function" then
                self.on_prev()
            end
        end,
    }
    self._jump_btn = FallbackTheme.MonoButton:new{
        text = string.format(_("第 %d/%d 页"), self.page, self.total_pages),
        callback = function()
            if type(self.on_jump) == "function" then
                self.on_jump()
            end
        end,
    }
    self._next_btn = FallbackTheme.MonoButton:new{
        text = _("下一页"),
        enabled = self.page < self.total_pages,
        callback = function()
            if type(self.on_next) == "function" then
                self.on_next()
            end
        end,
    }
end

function FallbackPagerBar:setPage(page, total_pages)
    self.page = math.max(1, tonumber(page) or 1)
    self.total_pages = math.max(1, tonumber(total_pages) or 1)
    self:_rebuildButtons()
end

function FallbackPagerBar:getFocusLayout()
    return { { self._prev_btn, self._jump_btn, self._next_btn } }
end

function FallbackPagerBar:getSize()
    return { w = self.width, h = 48 }
end

function FallbackPagerBar:paintTo()
    -- No-op fallback outside KOReader paint pipeline.
end

FallbackWidgets.EinkPagerBar = FallbackPagerBar

local FallbackModalSheet = {}

function FallbackModalSheet.showChoiceDialog(opts)
    return opts
end

function FallbackModalSheet.showJumpPageDialog(opts)
    return opts
end

function FallbackModalSheet.showTextInputDialog(opts)
    return opts
end

function FallbackModalSheet.showConfirm(opts)
    return opts
end

function H.buildTextLine(text, font_size, max_width)
    local TextWidget = H.safeRequire("ui/widget/textwidget")
    local Font = H.safeRequire("ui/font")
    if TextWidget and type(TextWidget.new) == "function" and Font and type(Font.getFace) == "function" then
        return TextWidget:new{
            text = tostring(text or ""),
            face = Font:getFace("cfont", font_size or 16),
            max_width = max_width,
        }
    end
    return { _widget_kind = "TextLine", text = tostring(text or "") }
end

function H.buildVerticalGroup(items)
    local VerticalGroup = H.safeRequire("ui/widget/verticalgroup")
    if VerticalGroup and type(VerticalGroup.new) == "function" then
        local cfg = { align = "left" }
        for i = 1, #items do
            cfg[i] = items[i]
        end
        return VerticalGroup:new(cfg)
    end
    return { _widget_kind = "VerticalGroup", children = items }
end

function H.buildHorizontalGroup(items)
    local HorizontalGroup = H.safeRequire("ui/widget/horizontalgroup")
    if HorizontalGroup and type(HorizontalGroup.new) == "function" then
        local cfg = { align = "center" }
        for i = 1, #items do
            cfg[i] = items[i]
        end
        return HorizontalGroup:new(cfg)
    end
    return { _widget_kind = "HorizontalGroup", children = items }
end

function H.wrapFullScreen(inner, width, height)
    local FrameContainer = H.safeRequire("ui/widget/container/framecontainer")
    local Blitbuffer = H.safeRequire("ffi/blitbuffer")
    if FrameContainer and type(FrameContainer.new) == "function" then
        return FrameContainer:new{
            width = width,
            height = height,
            padding = 0,
            margin = 0,
            bordersize = 0,
            radius = 0,
            background = Blitbuffer and Blitbuffer.COLOR_WHITE or nil,
            inner,
        }
    end
    return { _widget_kind = "RootFrame", width = width, height = height, child = inner }
end

function H.rectContainsPoint(rect, point)
    if type(rect) ~= "table" or type(point) ~= "table" then
        return false
    end
    local px, py = point.x, point.y
    if type(px) ~= "number" or type(py) ~= "number" then
        return false
    end
    local rx = rect.x or 0
    local ry = rect.y or 0
    local rw = rect.w or 0
    local rh = rect.h or 0
    return px >= rx and px < (rx + rw) and py >= ry and py < (ry + rh)
end

function H.extractGesture(arg_or_ges, maybe_ges)
    if type(maybe_ges) == "table" then
        return maybe_ges
    end
    if type(arg_or_ges) == "table" then
        return arg_or_ges
    end
    return nil
end

function H.measureWidgetH(w)
    if type(w) ~= "table" then
        return 0
    end
    if type(w.getSize) == "function" then
        local ok_s, sz = pcall(w.getSize, w)
        if ok_s and type(sz) == "table" and type(sz.h) == "number" then
            return math.max(0, math.floor(sz.h))
        end
    end
    if w._widget_kind == "HorizontalGroup" and type(w.children) == "table" then
        local max_h = 0
        for i = 1, #w.children do
            max_h = math.max(max_h, H.measureWidgetH(w.children[i]))
        end
        return max_h
    end
    return 0
end

-- ============================================================================
-- EinkShell Class & Locked Constants
-- ============================================================================

local EinkShell = BaseWidget:extend{
    name = "mangaalpha_eink_shell",
    covers_fullscreen = true,
}

EinkShell.TABS = { "home", "library", "collections", "readlists", "history", "settings" }
EinkShell.TAB_LABELS = {
    home = "首页",
    library = "书库",
    collections = "收藏",
    readlists = "列表",
    history = "历史",
    settings = "设置",
}
EinkShell.HOME_MODES = { "recent", "continue" }
EinkShell.SORT_OPTIONS = {
    { key = "lastModifiedDate,desc", label = "最近更新" },
    { key = "createdDate,desc", label = "最新入库" },
    { key = "metadata.titleSort,asc", label = "标题" },
    { key = "bgmRank,asc", label = "Bangumi 排名" },
}

local function isValidSortKey(key)
    if type(key) ~= "string" then
        return false
    end
    for i = 1, #EinkShell.SORT_OPTIONS do
        if EinkShell.SORT_OPTIONS[i].key == key then
            return true
        end
    end
    return false
end

local StatusBarWidget = BaseWidget:extend{
    width = 1072,
    height = 42,
    text_scale = 1.0,
    left_text = "",
    right_text = "",
    get_texts = nil,
    theme = nil,
    is_focusable = false,
    focusable = false,
}

function StatusBarWidget:init()
    self.width = math.max(120, math.floor(tonumber(self.width) or 1072))
    self.height = math.max(36, math.floor(tonumber(self.height) or 42))
    local theme = self.theme
    if theme and type(theme.newGeom) == "function" then
        self._size = theme.newGeom(0, 0, self.width, self.height)
    else
        self._size = { x = 0, y = 0, w = self.width, h = self.height }
    end
    self.dimen = { x = 0, y = 0, w = self.width, h = self.height }
    if theme and type(theme.newGeom) == "function" then
        self.dimen = theme.newGeom(0, 0, self.width, self.height)
    end
    self:refreshTexts()
end

function StatusBarWidget:refreshTexts()
    if type(self.get_texts) == "function" then
        local left_s, right_s = self.get_texts()
        self.left_text = tostring(left_s or "")
        self.right_text = tostring(right_s or "")
    end
end

function StatusBarWidget:getSize()
    if self._size and type(self._size.copy) == "function" then
        return self._size:copy()
    end
    return { x = 0, y = 0, w = self.width, h = self.height }
end

function StatusBarWidget:paintTo(bb, x, y)
    self:refreshTexts()
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local w = self.width
    local h = self.height
    local theme = self.theme
    if theme and type(theme.newGeom) == "function" then
        self.dimen = theme.newGeom(rx, ry, w, h)
    else
        self.dimen = { x = rx, y = ry, w = w, h = h }
    end
    if not bb or not theme then
        return
    end
    local white = theme.WHITE or "#FFFFFF"
    local black = theme.BLACK or "#000000"
    local border_thin = theme.BORDER_THIN or 1
    if type(theme.paintRect) == "function" then
        theme.paintRect(bb, rx, ry, w, h, white)
        theme.paintRect(bb, rx, ry + h - border_thin, w, border_thin, black)
    end
    if type(theme.paintText) == "function" then
        local pad_x = math.floor(14 * (self.text_scale or 1.0) + 0.5)
        local inner_w = math.max(20, w - 2 * pad_x)
        local pt = type(theme.scaleFont) == "function" and theme.scaleFont(14, self.text_scale) or 14
        local left_w = math.floor(inner_w * 0.45)
        local right_w = inner_w - left_w
        theme.paintText(bb, rx + pad_x, ry, left_w, h - border_thin, self.left_text, pt, {
            fg = black,
            bg = white,
            bold = true,
            align = "left",
        })
        theme.paintText(bb, rx + pad_x + left_w, ry, right_w, h - border_thin, self.right_text, pt, {
            fg = black,
            bg = white,
            bold = false,
            align = "right",
        })
    end
end

-- INVARIANT(§1.6): Custom :new MUST invoke InputContainer/FocusManager:_init()
-- so _ordered_touch_zones and ges_events are initialized before any blank-area tap.
function EinkShell:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    if type(o._init) == "function" then
        o:_init()
    end
    o._ordered_touch_zones = o._ordered_touch_zones or {}
    o._zones = o._zones or {}
    o.ges_events = o.ges_events or {}
    o.key_events = o.key_events or {}
    if not o._initialized then
        o:init()
    end
    return o
end

function EinkShell.open(opts)
    local shell = EinkShell:new(opts)
    local ui_mgr = shell:_getUIManager()
    if ui_mgr and type(ui_mgr.show) == "function" then
        ui_mgr:show(shell)
    end
    return shell
end

-- ============================================================================
-- Dependency Resolvers & Configuration Loading
-- ============================================================================

function EinkShell:_getUIManager()
    if self.ui_manager ~= nil then
        return self.ui_manager or nil
    end
    return H.safeRequire("ui/uimanager")
end

function EinkShell:_getDevice()
    if self.device ~= nil then
        return self.device or nil
    end
    return H.safeRequire("device")
end

function EinkShell:_getScreen()
    if self.screen ~= nil then
        return self.screen or nil
    end
    local dev = self:_getDevice()
    if type(dev) == "table" and type(dev.screen) == "table" then
        return dev.screen
    end
    return nil
end

function EinkShell:_getNetworkMgr()
    if self.network_mgr ~= nil then
        return self.network_mgr or nil
    end
    return H.safeRequire("ui/network/manager")
end

function EinkShell:_resolveDeviceId()
    if type(self.device_id) == "string" and self.device_id ~= "" then
        return self.device_id
    end
    if self.api_client and type(self.api_client.device_id) == "string" and self.api_client.device_id ~= "" then
        return self.api_client.device_id
    end
    if type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, sid = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(sid) == "string" and sid ~= "" then
            return sid
        end
    end
    if type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        return DEVICE_ID
    end
    return "default"
end

local function isLoopbackServerUrl(url)
    if type(url) ~= "string" or url == "" then
        return false
    end
    local authority = url:match("^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]+)")
    if not authority then
        return false
    end
    local hostport = authority:match("@(.+)$") or authority
    local host = hostport:match("^%[([^%]]+)%]") or hostport:match("^([^:]+)") or ""
    host = string.lower(host)
    return host == "127.0.0.1" or host == "localhost" or host == "::1"
end

function EinkShell:_isNetworkConnected()
    -- Loopback servers (127.0.0.1 / localhost / ::1 — e.g. Android adb reverse, Termux,
    -- USB-tethered Kobo tunnels) are kernel-local and reachable regardless of Wi-Fi state.
    if isLoopbackServerUrl(self.auth and self.auth.server_url) then
        return true
    end
    -- INVARIANT(§1.3): Passive connectivity check ONLY on shell open; NEVER trigger runWhenOnline.
    local net_mgr = self:_getNetworkMgr()
    if type(net_mgr) == "table" and type(net_mgr.isConnected) == "function" then
        local ok, connected = pcall(net_mgr.isConnected, net_mgr)
        if ok then
            return connected == true
        end
    end
    return false
end

function EinkShell:_loadConfigAndPrefs(restore_shelf_state)
    local cfg = {
        auth = { server_url = "", api_key = "", insecure_tls = false },
        global = {},
        devices = {},
        series = {},
    }
    if self._storage and type(self._storage.loadConfig) == "function" then
        local ok, loaded = pcall(self._storage.loadConfig, self.storage_opts)
        if ok and type(loaded) == "table" then
            cfg = loaded
        end
    end

    local auth = type(self._explicit_auth) == "table" and self._explicit_auth or (type(cfg.auth) == "table" and cfg.auth or {})
    self.auth = {
        server_url = type(auth.server_url) == "string" and auth.server_url or "",
        api_key = type(auth.api_key) == "string" and auth.api_key or "",
        insecure_tls = auth.insecure_tls == true,
    }

    local dev_node = type(cfg.devices) == "table" and cfg.devices[self.device_id] or nil
    local prefs = (type(dev_node) == "table" and type(dev_node.device_prefs) == "table") and dev_node.device_prefs or {}

    self.grid_density = (type(prefs.grid_density) == "string" and prefs.grid_density ~= "") and prefs.grid_density or "standard"
    self.text_scale = self._theme.clampTextScale(prefs.text_scale ~= nil and prefs.text_scale or 1.0)
    local raw_refresh = prefs.shelf_full_refresh_every
    if raw_refresh == nil then
        raw_refresh = prefs.auto_full_refresh_pages
    end
    local refresh_n = tonumber(raw_refresh)
    if refresh_n == nil then
        refresh_n = 5
    else
        refresh_n = math.max(0, math.floor(refresh_n))
    end
    self.shelf_full_refresh_every = refresh_n
    self.lockscreen_manga_cover = (prefs.lockscreen_manga_cover ~= false)
    self.keep_wifi_alive = (prefs.keep_wifi_alive ~= false)

    if restore_shelf_state then
        if self.initial_home_mode == nil and (prefs.home_mode == "recent" or prefs.home_mode == "continue") then
            self.home_mode = prefs.home_mode
        end
        if self.initial_sort_key == nil and isValidSortKey(prefs.sort_key) then
            self.sort_key = prefs.sort_key
        end
        if type(prefs.selected_library_id) == "string"
            and prefs.selected_library_id ~= ""
            and prefs.selected_library_id ~= "all" then
            self.selected_library_id = prefs.selected_library_id
        else
            self.selected_library_id = nil
        end
        if type(prefs.merge_bangumi) == "boolean" then
            self.merge_bangumi = prefs.merge_bangumi
        end
    end
    return cfg
end

function EinkShell:_persistShelfState()
    if not self._storage
        or type(self._storage.loadConfig) ~= "function"
        or type(self._storage.ensureDeviceNode) ~= "function"
        or type(self._storage.saveConfig) ~= "function" then
        return false
    end
    local ok = pcall(function()
        local cfg = self._storage.loadConfig(self.storage_opts)
        local node = self._storage.ensureDeviceNode(cfg, self.device_id)
        node.device_prefs.merge_bangumi = (self.merge_bangumi == true)
        node.device_prefs.selected_library_id = self.selected_library_id or ""
        node.device_prefs.sort_key = self.sort_key
        node.device_prefs.home_mode = self.home_mode
        self._storage.saveConfig(cfg, self.storage_opts)
    end)
    return ok == true
end

function EinkShell:_hasValidAuth()
    return type(self.auth) == "table"
        and H.trim(self.auth.server_url) ~= ""
        and H.trim(self.auth.api_key) ~= ""
end

-- ============================================================================
-- Lifecycle Initialization
-- ============================================================================

function EinkShell:init()
    if self._initialized then
        return
    end
    self._initialized = true

    self._raw_theme = self.theme
    self._raw_widgets = self.widgets
    self._raw_modal_sheet = self.modal_sheet
    self._theme = H.resolveProxy(self.theme, "ui/theme", FallbackTheme)
    self._widgets = H.resolveProxy(self.widgets, "ui/widgets", FallbackWidgets)
    self._modal = H.resolveProxy(self.modal_sheet, "ui/modal_sheet", FallbackModalSheet)
    self._storage = self.storage or H.safeRequire("storage")
    self._usb_auth = self.usb_auth or H.safeRequire("usb_auth")
    self._launcher = self.launcher or H.safeRequire("launcher")
    self._http_worker = self.http_worker or H.safeRequire("http_worker")
    self._diag = self.diag
    if self.storage_opts == nil and type(self.plugin) == "table" and self.plugin.storage_opts ~= nil then
        self.storage_opts = self.plugin.storage_opts
    end
    self._explicit_auth = self.auth

    self.device_id = self:_resolveDeviceId()
    self._closed = false
    self._exited = false
    self._suspended = false
    self._closing_for_reader = false
    self._shell_closed_notified = false
    self._status_clock_scheduled = false
    self._status_clock_cb = nil
    self._wifi_keepalive = nil
    self._embedded_settings = nil
    self._cloud_settings_pulled = false
    self._request_gen = 0
    self._active_list_task_id = nil
    self._inflight_cover_tasks = {}
    self._pending_retry_timers = {}
    self._pending_refresh_mode = nil
    self._cover_retry_max = tonumber(self.cover_retry_max) or COVER_RETRY_MAX_DEFAULT
    self._cover_retry_delays = type(self.cover_retry_delays) == "table" and self.cover_retry_delays or COVER_RETRY_DELAYS_DEFAULT

    -- Shelf navigation state
    self.mode = "shelf"
    self.active_tab = self.initial_tab or "home"
    self.home_mode = self.initial_home_mode or "recent"
    self.sort_key = self.initial_sort_key or EinkShell.SORT_OPTIONS[1].key
    self.selected_library_id = nil
    self.merge_bangumi = false
    self.search_query = ""
    self.libraries = {}
    self.active_collection = nil
    self.active_readlist = nil
    self._collections_l1_page = 1
    self._readlists_l1_page = 1

    self.ui_page = 1
    self.total_pages = 1
    self.total_elements = 0
    self.page_turn_count = 0
    self.last_refresh_mode = nil
    self.is_offline = false
    self.offline_banner = nil
    self.status_message = nil
    self.items = {}

    self:_loadConfigAndPrefs(true)

    if type(BaseWidget.init) == "function" and BaseWidget.init ~= EinkShell.init then
        self.layout = self.layout or {}
        pcall(BaseWidget.init, self)
    end
    self:_bindKeyEvents()

    -- 0ms offline-first opening: NEVER block on NetworkMgr:runWhenConnected / runWhenOnline.
    if not self:_hasValidAuth() then
        self:_enterSetupMode()
    else
        if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
            self.api_client:applyAuthConfig(self.auth)
        end
        self:_enterShelfMode()
    end
end

function EinkShell:_bindKeyEvents()
    local Input = H.safeRequire("device/input")
    local pg_fwd = (Input and Input.group and Input.group.PgFwd) or { "RPgFwd", "LPgFwd", "PgFwd" }
    local pg_back = (Input and Input.group and Input.group.PgBack) or { "RPgBack", "LPgBack", "PgBack" }
    local back_key = (Input and Input.group and Input.group.Back) or { "Back" }

    -- INVARIANT(§1.6): Device:hasKeys() MUST be called with colon + parentheses.
    local dev = self:_getDevice()
    local has_keys = type(dev) == "table" and type(dev.hasKeys) == "function" and dev:hasKeys() == true
    if has_keys or self.force_key_events ~= false then
        self.key_events = self.key_events or {}
        self.key_events.NextPage = { { pg_fwd } }
        self.key_events.PrevPage = { { pg_back } }
        self.key_events.Back = { { back_key } }
    end
end

function EinkShell:onNextPage()
    if self.mode == "shelf" then
        if self.active_tab == "settings" and self._embedded_settings then
            if type(self._embedded_settings.onNextPage) == "function" then
                return self._embedded_settings:onNextPage()
            elseif type(self._embedded_settings.onNextSubPage) == "function" then
                return self._embedded_settings:onNextSubPage()
            end
            return true
        end
        self:nextPage()
    end
    return true
end

function EinkShell:onPrevPage()
    if self.mode == "shelf" then
        if self.active_tab == "settings" and self._embedded_settings then
            if type(self._embedded_settings.onPrevPage) == "function" then
                return self._embedded_settings:onPrevPage()
            elseif type(self._embedded_settings.onPrevSubPage) == "function" then
                return self._embedded_settings:onPrevSubPage()
            end
            return true
        end
        self:prevPage()
    end
    return true
end

function EinkShell:onBack()
    if self.mode == "setup" then
        self:exitBookshelf()
        return true
    end
    if self.active_tab == "collections" and self.active_collection ~= nil then
        self:leaveCollection()
        return true
    end
    if self.active_tab == "readlists" and self.active_readlist ~= nil then
        self:leaveReadList()
        return true
    end
    self:exitBookshelf()
    return true
end

-- ============================================================================
-- Top System Status Bar (Time, Wi-Fi, Battery) & Foreground Wi-Fi Keepalive
-- ============================================================================

function EinkShell:_formatStatusTime()
    local date_fn = type(self.clock_date_fn) == "function" and self.clock_date_fn or os.date
    local hour, min = 0, 0
    local ok_t, t = pcall(date_fn, "*t")
    if ok_t and type(t) == "table" and tonumber(t.hour) ~= nil and tonumber(t.min) ~= nil then
        hour = tonumber(t.hour) or 0
        min = tonumber(t.min) or 0
    else
        local ok_s, s = pcall(date_fn, "%H:%M")
        if ok_s and type(s) == "string" then
            local h_s, m_s = s:match("^(%d+):(%d+)")
            hour = tonumber(h_s) or 0
            min = tonumber(m_s) or 0
        end
    end

    local is_12h = false
    if type(G_reader_settings) == "table" and type(G_reader_settings.isTrue) == "function" then
        local ok_12, val_12 = pcall(G_reader_settings.isTrue, G_reader_settings, "twelve_hour_clock")
        is_12h = ok_12 and (val_12 == true) or false
    end

    if is_12h then
        local suffix = (hour >= 12) and "PM" or "AM"
        local h12 = hour % 12
        if h12 == 0 then
            h12 = 12
        end
        return string.format("%02d:%02d %s", h12, min, suffix)
    end
    return string.format("%02d:%02d", hour, min)
end

function EinkShell:_secondsUntilNextMinute()
    local date_fn = type(self.clock_date_fn) == "function" and self.clock_date_fn or os.date
    local sec = nil
    local ok_s, raw_s = pcall(date_fn, "%S")
    if ok_s then
        sec = tonumber(raw_s)
    end
    if sec == nil then
        local ok_t, t = pcall(date_fn, "*t")
        if ok_t and type(t) == "table" then
            sec = tonumber(t.sec)
        end
    end
    return math.max(1, 60 - (sec or 0))
end

function EinkShell:_formatStatusRight()
    local wifi_part = self:_isNetworkConnected() and "Wi-Fi" or _("未联网")
    local dev = self:_getDevice()
    -- INVARIANT(§1.6): Device:hasBattery() MUST be called with colon/self + parentheses.
    local has_battery = false
    if type(dev) == "table" and type(dev.hasBattery) == "function" then
        local ok_hb, hb = pcall(dev.hasBattery, dev)
        has_battery = ok_hb and (hb == true) or false
    end

    local bat_part = nil
    if has_battery and type(dev.getPowerDevice) == "function" then
        local ok_pd, powerd = pcall(dev.getPowerDevice, dev)
        if ok_pd and type(powerd) == "table" then
            local cap = nil
            if type(powerd.getCapacity) == "function" then
                local ok_c, c = pcall(powerd.getCapacity, powerd)
                if ok_c and type(c) == "number" then
                    cap = math.max(0, math.min(100, math.floor(c + 0.5)))
                end
            end
            local charging = false
            if type(powerd.isCharging) == "function" then
                local ok_ch, ch = pcall(powerd.isCharging, powerd)
                charging = ok_ch and (ch == true) or false
            end
            if cap ~= nil and (cap > 0 or charging) then
                bat_part = (charging and "⚡" or "") .. string.format("%d%%", cap)
            end
        end
    end

    if bat_part then
        return wifi_part .. " · " .. bat_part
    end
    return wifi_part
end

function EinkShell:_unscheduleStatusBarClock()
    if self._status_clock_scheduled and self._status_clock_cb then
        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.unschedule) == "function" then
            pcall(ui_mgr.unschedule, ui_mgr, self._status_clock_cb)
        end
    end
    self._status_clock_scheduled = false
end

-- INVARIANT(§1.6): Use UIManager:scheduleIn/unschedule aligned to next minute (NEVER UIManager:debounce).
function EinkShell:_scheduleStatusBarClock()
    self:_unscheduleStatusBarClock()
    if self._closed or self._exited or self._suspended or self.mode ~= "shelf" then
        return false
    end
    local ui_mgr = self:_getUIManager()
    if not (ui_mgr and type(ui_mgr.scheduleIn) == "function") then
        return false
    end
    if not self._status_clock_cb then
        self._status_clock_cb = function()
            self._status_clock_scheduled = false
            if self._closed or self._exited or self._suspended or self.mode ~= "shelf" then
                return
            end
            if self._status_bar and type(self._status_bar.refreshTexts) == "function" then
                self._status_bar:refreshTexts()
            end
            local region = self._status_bar and self._status_bar.dimen or nil
            self:_setDirty("ui", region)
            self:_scheduleStatusBarClock()
        end
    end
    local delay = self:_secondsUntilNextMinute()
    self._status_clock_scheduled = true
    self._status_clock_last_delay = delay
    ui_mgr:scheduleIn(delay, self._status_clock_cb)
    return true
end

function EinkShell:_ensureWifiKeepalive()
    if self._wifi_keepalive then
        return self._wifi_keepalive
    end
    local hw = self._http_worker
    if type(hw) == "table" and type(hw.createWifiKeepaliveController) == "function" then
        local ok, ctrl = pcall(hw.createWifiKeepaliveController, {
            api_client = self.api_client,
            pool = self.api_client and self.api_client.pool or nil,
            ui_manager = self:_getUIManager(),
            scheduler = self:_getUIManager(),
            network_mgr = self:_getNetworkMgr(),
            device = self:_getDevice(),
            storage = self._storage,
            storage_opts = self.storage_opts,
            device_id = self.device_id,
            enabled = self.keep_wifi_alive ~= false,
        })
        if ok and type(ctrl) == "table" then
            self._wifi_keepalive = ctrl
            return ctrl
        end
    end
    return nil
end

function EinkShell:_startWifiKeepalive()
    if self._closed or self._exited or self._suspended or self.mode ~= "shelf" then
        return false
    end
    if self.keep_wifi_alive == false then
        return false
    end
    local ctrl = self:_ensureWifiKeepalive()
    if not ctrl then
        return false
    end
    if type(ctrl.setEnabled) == "function" then
        pcall(ctrl.setEnabled, ctrl, true)
    end
    if type(ctrl.start) == "function" then
        pcall(ctrl.start, ctrl)
        return true
    elseif type(ctrl.resume) == "function" then
        pcall(ctrl.resume, ctrl)
        return true
    end
    return false
end

function EinkShell:_stopWifiKeepalive()
    local ctrl = self._wifi_keepalive
    if not ctrl then
        return
    end
    if type(ctrl.stop) == "function" then
        pcall(ctrl.stop, ctrl)
    elseif type(ctrl.pause) == "function" then
        pcall(ctrl.pause, ctrl)
    elseif type(ctrl.close) == "function" then
        pcall(ctrl.close, ctrl)
    end
end

function EinkShell:_notifyPluginShellClosed()
    if self._shell_closed_notified then
        return
    end
    self._shell_closed_notified = true
    if type(self.plugin) == "table" and type(self.plugin.onShellClosed) == "function" then
        pcall(self.plugin.onShellClosed, self.plugin, self)
    end
end

function EinkShell:onSuspend()
    self._suspended = true
    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    return nil
end

function EinkShell:onResume()
    self._suspended = false
    if not self._closed and not self._exited and self.mode == "shelf" then
        if self._status_bar and type(self._status_bar.refreshTexts) == "function" then
            self._status_bar:refreshTexts()
        end
        self:_scheduleStatusBarClock()
        self:_startWifiKeepalive()
        if self._status_bar then
            self:_setDirty("ui", self._status_bar.dimen)
        end
    end
    return nil
end

-- ============================================================================
-- Setup Mode vs Shelf Mode Switching
-- ============================================================================

function EinkShell:_enterSetupMode(extra_opts)
    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    self:cancelInFlightRequests()
    self:_freeAllCovers()
    if self._embedded_settings and type(self._embedded_settings.onCloseWidget) == "function" then
        pcall(self._embedded_settings.onCloseWidget, self._embedded_settings)
    end
    self._embedded_settings = nil
    self.mode = "setup"
    self.is_offline = false
    self.offline_banner = nil

    local SetupLoginView = self.setup_login_view_class or H.safeRequire("ui/setup_login_view")
    local init_url = (type(extra_opts) == "table" and extra_opts.initial_server_url) or self.auth.server_url or ""
    if type(SetupLoginView) == "table" and type(SetupLoginView.new) == "function" then
        self.setup_view = SetupLoginView:new{
            plugin_dir = self.plugin_dir,
            api_client = self.api_client,
            storage = self._storage,
            storage_opts = self.storage_opts,
            usb_auth = self._usb_auth,
            launcher = self._launcher,
            http_worker = self._http_worker,
            diag = self._diag,
            theme = self._raw_theme,
            modal_sheet = self._raw_modal_sheet,
            ui_manager = self.ui_manager,
            network_mgr = self.network_mgr,
            device = self.device,
            screen = self.screen,
            direct_launch = self.direct_launch,
            text_scale = self.text_scale,
            initial_server_url = init_url,
            insecure_tls = self.auth and self.auth.insecure_tls == true,
            on_authenticated = function(new_auth)
                self:_onAuthenticated(new_auth)
            end,
            on_exit = function(exit_opts)
                return self:exitBookshelf(exit_opts)
            end,
        }
        self[1] = self.setup_view
        self.layout = self.setup_view:getFocusLayout()
    else
        self.setup_view = nil
        self[1] = H.buildTextLine(_("登录视图不可用"), 18, 600)
        self.layout = {}
    end
    self:_setDirty("ui")
end

function EinkShell:showSetupView(extra_opts)
    self:_enterSetupMode(extra_opts)
end

function EinkShell:_onAuthenticated(new_auth)
    if self._closed then
        return
    end
    if type(new_auth) == "table" then
        self.auth = {
            server_url = new_auth.server_url or "",
            api_key = new_auth.api_key or "",
            insecure_tls = new_auth.insecure_tls == true,
        }
        self._explicit_auth = nil
    else
        self:_loadConfigAndPrefs()
    end
    if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
        self.api_client:applyAuthConfig(self.auth)
    end
    if self.setup_view and type(self.setup_view.onCloseWidget) == "function" then
        pcall(self.setup_view.onCloseWidget, self.setup_view)
    end
    self.setup_view = nil
    self.active_tab = "home"
    self.home_mode = "recent"
    self.active_collection = nil
    self.active_readlist = nil
    self.ui_page = 1
    self:_enterShelfMode()
end

function EinkShell:_maybePullCloudSettings(is_initial_enter)
    if self._cloud_settings_pulled or self._closed or self.is_offline then
        return false
    end
    if not self:_hasValidAuth() or not self.api_client then
        return false
    end
    local ReaderSettings = self.reader_settings_class or H.safeRequire("reader/reader_settings")
    if type(ReaderSettings) ~= "table" or type(ReaderSettings.new) ~= "function" then
        return false
    end
    self._cloud_settings_pulled = true
    local sync_in_progress = true
    local ok = pcall(function()
        local rs = ReaderSettings.new({
            api_client = self.api_client,
            storage = self._storage,
            storage_opts = self.storage_opts,
            device_id = self.device_id,
            device = self:_getDevice(),
            screen = self:_getScreen(),
            ui_manager = self:_getUIManager(),
        })
        if type(rs) == "table" and type(rs.pullFromCloud) == "function" then
            rs:pullFromCloud(function(pull_ok)
                if not pull_ok or self._closed then
                    return
                end
                local prev_density = self.grid_density
                local prev_scale = self.text_scale
                local prev_refresh = self.shelf_full_refresh_every
                local prev_page_size = self.grid_layout and self.grid_layout.page_size or nil
                self:_loadConfigAndPrefs()
                if self.mode == "shelf" and (
                    self.grid_density ~= prev_density
                    or self.text_scale ~= prev_scale
                    or self.shelf_full_refresh_every ~= prev_refresh
                ) then
                    self:_computeGridLayout()
                    self:_freeAllCovers()
                    self.grid = nil
                    self.pager_bar = nil
                    self:_rebuildShelfUI()
                    if not (is_initial_enter and sync_in_progress)
                        and prev_page_size ~= (self.grid_layout and self.grid_layout.page_size) then
                        self.ui_page = 1
                        self:loadCurrentTab()
                    else
                        self:_setDirty("ui")
                    end
                end
            end)
        end
    end)
    sync_in_progress = false
    return ok
end

function EinkShell:_enterShelfMode()
    self.mode = "shelf"
    self.setup_view = nil
    self.is_offline = not self:_isNetworkConnected()
    self:_computeGridLayout()
    self:_rebuildShelfUI()
    self:_scheduleStatusBarClock()
    self:_startWifiKeepalive()

    if self.active_tab == "settings" then
        self:_setDirty("ui")
        return
    end

    if self.is_offline then
        self:_loadOfflineShelf()
    else
        self:loadLibraries()
        self:_maybePullCloudSettings(true)
        self:loadCurrentTab()
    end
end

-- ============================================================================
-- Refresh, Layout, and UI Tree Construction
-- ============================================================================

function EinkShell:_setDirty(mode, region)
    local effective_mode = mode or "ui"
    self.last_refresh_mode = effective_mode
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.setDirty) == "function" then
        if region ~= nil then
            local dirty_region = region
            if type(dirty_region) == "table" and type(dirty_region.openIntersectWith) ~= "function"
                and self._theme and type(self._theme.newGeom) == "function" then
                dirty_region = self._theme.newGeom(
                    dirty_region.x or 0,
                    dirty_region.y or 0,
                    dirty_region.w or 0,
                    dirty_region.h or 0
                )
            end
            ui_mgr:setDirty(self, effective_mode, dirty_region)
        else
            ui_mgr:setDirty(self, effective_mode)
        end
    end
end

function EinkShell:_recordPageTurn()
    self.page_turn_count = self.page_turn_count + 1
    if self.shelf_full_refresh_every > 0
        and (self.page_turn_count % self.shelf_full_refresh_every) == 0
    then
        self._pending_refresh_mode = "full"
    else
        self._pending_refresh_mode = "ui"
    end
    return self._pending_refresh_mode
end

function EinkShell:_consumeRefreshMode(default_mode)
    local mode = self._pending_refresh_mode or default_mode or "ui"
    self._pending_refresh_mode = nil
    return mode
end

function EinkShell:_computeGridLayout(explicit_chrome_h)
    local metrics = self._theme.getScreenMetrics(self:_getScreen())
    self.screen_metrics = metrics
    local ts = self.text_scale
    local dpi_scale = math.max(1.0, (tonumber(metrics.dpi) or 160) / 160)
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448
    local header_h = math.ceil(58 * dpi_scale * ts)
    local pager_h = math.ceil(58 * dpi_scale * ts)
    local tab_h = math.ceil(48 * dpi_scale * ts)
    local banner_h = self.is_offline and math.ceil(48 * dpi_scale * ts) or 0
    local chrome_h = tonumber(explicit_chrome_h) or (header_h + pager_h + tab_h + banner_h)
    local content_h = math.max(160, screen_h - chrome_h)
    local layout = self._widgets.computeGridLayout(metrics, self.grid_density, {
        content_w = screen_w,
        content_h = content_h,
        available_h = content_h,
        header_h = header_h,
        pager_h = pager_h,
        tab_h = tab_h,
        banner_h = banner_h,
        prefer_min_rows = (not metrics.is_landscape) and 2 or nil,
        text_scale = ts,
    })
    -- Ensure page_size is strictly cols * rows >= 1.
    local cols = math.max(1, tonumber(layout.cols) or 3)
    local rows = math.max(1, tonumber(layout.rows) or 3)
    layout.cols = cols
    layout.rows = rows
    layout.page_size = cols * rows
    self.grid_layout = layout
    return layout
end

function EinkShell:_getSelectedLibraryLabel()
    if not self.selected_library_id or self.selected_library_id == "" then
        return _("全部书库")
    end
    for i = 1, #self.libraries do
        local lib = self.libraries[i]
        if tostring(lib.id) == tostring(self.selected_library_id) then
            return lib.name or lib.title or tostring(lib.id)
        end
    end
    return tostring(self.selected_library_id)
end

function EinkShell:_getSelectedSortLabel()
    for i = 1, #EinkShell.SORT_OPTIONS do
        if EinkShell.SORT_OPTIONS[i].key == self.sort_key then
            return EinkShell.SORT_OPTIONS[i].label
        end
    end
    return EinkShell.SORT_OPTIONS[1].label
end

function EinkShell:_buildStatusBar(screen_w)
    local ts = self.text_scale
    local pt = self._theme.scaleFont(14, ts)
    local lh = type(self._theme.lineHeight) == "function"
        and self._theme.lineHeight(pt, true)
        or math.ceil(pt * 1.4)
    local h = math.max(40, math.floor(42 * ts + 0.5), lh + 12)
    local bar = StatusBarWidget:new{
        width = screen_w,
        height = h,
        text_scale = ts,
        theme = self._theme,
        get_texts = function()
            return self:_formatStatusTime(), self:_formatStatusRight()
        end,
    }
    self._status_bar = bar
    return bar
end

function EinkShell:_buildSubFilterBar(screen_w)
    local ts = self.text_scale
    local left_widgets = {}
    local right_widgets = {}
    local title_text = ""

    if self.active_tab == "home" then
        left_widgets[#left_widgets + 1] = self._theme.MonoChip:new{
            text = _("最近添加"),
            selected = self.home_mode == "recent",
            active = self.home_mode == "recent",
            text_scale = ts,
            callback = function()
                self:setHomeMode("recent")
            end,
        }
        left_widgets[#left_widgets + 1] = self._theme.MonoChip:new{
            text = _("继续阅读"),
            selected = self.home_mode == "continue",
            active = self.home_mode == "continue",
            text_scale = ts,
            callback = function()
                self:setHomeMode("continue")
            end,
        }
    elseif self.active_tab == "library" then
        left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
            text = self:_getSelectedLibraryLabel() .. " ▾",
            text_scale = ts,
            callback = function()
                self:openLibraryPicker()
            end,
        }
        left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
            text = self:_getSelectedSortLabel() .. " ▾",
            text_scale = ts,
            callback = function()
                self:openSortPicker()
            end,
        }
        left_widgets[#left_widgets + 1] = self._theme.MonoChip:new{
            text = _("合并同名"),
            selected = self.merge_bangumi == true,
            active = self.merge_bangumi == true,
            text_scale = ts,
            callback = function()
                self:toggleMergeBangumi()
            end,
        }
        if self.search_query ~= "" then
            right_widgets[#right_widgets + 1] = self._theme.MonoChip:new{
                text = _("清除搜索:") .. " " .. self.search_query .. " ×",
                selected = true,
                active = true,
                text_scale = ts,
                callback = function()
                    self:clearSearch()
                end,
            }
        end
    elseif self.active_tab == "collections" then
        if self.active_collection == nil then
            return nil, {}
        end
        left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
            text = _("← 返回收藏"),
            text_scale = ts,
            callback = function()
                self:leaveCollection()
            end,
        }
        title_text = self.active_collection.name or ""
    elseif self.active_tab == "readlists" then
        if self.active_readlist == nil then
            return nil, {}
        end
        left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
            text = _("← 返回列表"),
            text_scale = ts,
            callback = function()
                self:leaveReadList()
            end,
        }
        title_text = self.active_readlist.name or ""
    else
        -- history & settings have NO sub-filter bar.
        return nil, {}
    end

    local sub_bar = self._theme.MonoHeader:new{
        title = title_text,
        left_widgets = left_widgets,
        left = left_widgets,
        right_widgets = right_widgets,
        right_buttons = right_widgets,
        right = right_widgets,
        width = screen_w,
        text_scale = ts,
    }

    local focus_row = {}
    for i = 1, #left_widgets do
        focus_row[#focus_row + 1] = left_widgets[i]
    end
    for i = 1, #right_widgets do
        focus_row[#focus_row + 1] = right_widgets[i]
    end
    return sub_bar, focus_row
end

function EinkShell:_buildOfflineBanner(screen_w)
    if not self.is_offline then
        self.offline_banner = nil
        return nil
    end
    local banner = self._theme.MonoButton:new{
        text = _("当前未连接网络 · 点此连接 Wi-Fi 刷新在线书库"),
        width = screen_w,
        border = self._theme.BORDER_THIN,
        text_scale = self.text_scale,
        callback = function()
            self:reconnectAndRefresh()
        end,
    }
    self.offline_banner = banner
    return banner
end

function EinkShell:_ensureGrid()
    if not self.grid then
        self.grid = self._widgets.StaticGrid:new{
            items = self.items,
            layout = self.grid_layout,
            text_scale = self.text_scale,
            ui_manager = self.ui_manager,
            on_select = function(item)
                self:_onGridItemSelect(item)
            end,
            on_hold = function(item)
                self:_onGridItemHold(item)
            end,
            on_flush_dirty = function(rect)
                self:_onCoverDirtyFlush(rect)
            end,
        }
    end
    return self.grid
end

function EinkShell:_buildPagerBar(screen_w)
    if self.pager_bar and type(self.pager_bar.setPage) == "function" then
        self.pager_bar:setPage(self.ui_page, self.total_pages)
        return self.pager_bar
    end
    self.pager_bar = self._widgets.EinkPagerBar:new{
        page = self.ui_page,
        total_pages = self.total_pages,
        width = screen_w,
        text_scale = self.text_scale,
        on_prev = function()
            self:prevPage()
        end,
        on_next = function()
            self:nextPage()
        end,
        on_jump = function()
            self:openJumpPageDialog()
        end,
    }
    return self.pager_bar
end

function EinkShell:_buildTabBar(screen_w)
    local ts = self.text_scale
    local n_tabs = #EinkShell.TABS
    local base_w = math.max(48, math.floor(screen_w / n_tabs))
    local rem = math.max(0, screen_w - base_w * n_tabs)
    local tab_buttons = {}
    for i = 1, n_tabs do
        local tab_id = EinkShell.TABS[i]
        local is_active = (self.active_tab == tab_id)
        tab_buttons[i] = self._theme.MonoButton:new{
            text = _(EinkShell.TAB_LABELS[tab_id] or tab_id),
            selected = is_active,
            active = is_active,
            width = base_w + (i <= rem and 1 or 0),
            padding_h = 2,
            border = is_active and self._theme.BORDER_THICK or self._theme.BORDER_THIN,
            text_scale = ts,
            callback = function()
                self:switchTab(tab_id)
            end,
        }
    end
    self._tab_buttons = tab_buttons
    return H.buildHorizontalGroup(tab_buttons), tab_buttons
end

function EinkShell:_ensureEmbeddedSettings(screen_w, viewport_h)
    if self._embedded_settings then
        if type(self._embedded_settings.setViewport) == "function" then
            self._embedded_settings:setViewport(screen_w, viewport_h)
        end
        return self._embedded_settings
    end
    local SettingsView = self.settings_view or H.safeRequire("ui/settings_view")
    if type(SettingsView) ~= "table" or type(SettingsView.new) ~= "function" then
        return nil
    end
    local view = SettingsView:new{
        embedded = true,
        show_top_actions = true,
        viewport_w = screen_w,
        viewport_h = viewport_h,
        plugin = self.plugin,
        plugin_dir = self.plugin_dir,
        api_client = self.api_client,
        storage = self._storage,
        storage_opts = self.storage_opts,
        usb_auth = self._usb_auth,
        launcher = self._launcher,
        diag = self._diag,
        device_id = self.device_id,
        device = self.device,
        screen = self.screen,
        direct_launch = self.direct_launch,
        text_scale = self.text_scale,
        theme = self._raw_theme,
        widgets = self._raw_widgets,
        modal_sheet = self._raw_modal_sheet,
        ui_manager = self.ui_manager,
        on_open_search = function()
            self:openSearchDialog()
        end,
        on_exit_app = function()
            self:exitBookshelf()
        end,
        on_lockscreen_cover_toggled = function(enabled)
            self:_handleLockscreenCoverToggled(enabled)
        end,
        on_keep_wifi_alive_toggled = function(enabled)
            self:_handleKeepWifiAliveToggled(enabled)
        end,
        on_auth_changed = function(reason_or_auth, maybe_auth)
            local auth_tbl = type(maybe_auth) == "table" and maybe_auth or reason_or_auth
            self:_handleSettingsAuthChanged(auth_tbl)
        end,
        on_display_changed = function(prefs)
            self:_handleSettingsDisplayChanged(prefs)
        end,
        on_prefs_changed = function(key, _val, prefs)
            if key == "grid_density"
                or key == "text_scale"
                or key == "auto_full_refresh_pages"
                or key == "shelf_full_refresh_every"
            then
                self:_handleSettingsDisplayChanged(prefs)
            end
        end,
        on_cache_cleared = function()
            self:_handleSettingsCacheCleared()
        end,
        on_switch_server = function()
            self:showSetupView({ initial_server_url = self.auth and self.auth.server_url or "" })
        end,
        on_exit_to_koreader = function()
            self:exitBookshelf({ switch_to_koreader = true })
        end,
        on_dirty = function(mode)
            if mode == "full" then
                local ui_mgr = self:_getUIManager()
                self.last_refresh_mode = "full"
                if ui_mgr and type(ui_mgr.setDirty) == "function" then
                    ui_mgr:setDirty("all", "full")
                end
            else
                self:_setDirty(mode or "ui")
            end
        end,
        on_rebuild = function()
            if self.mode == "shelf" and self.active_tab == "settings" then
                self.layout = self:getFocusLayout()
            end
        end,
        on_back = function()
            self:_setDirty("ui")
        end,
    }
    self._embedded_settings = view
    return view
end

function EinkShell:_rebuildShelfUI()
    local metrics = self.screen_metrics or self._theme.getScreenMetrics(self:_getScreen())
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448

    local Geom = H.safeRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ w = screen_w, h = screen_h }
    else
        self.dimen = { x = 0, y = 0, w = screen_w, h = screen_h }
    end

    local status_bar = self:_buildStatusBar(screen_w)
    local tab_bar, tab_focus = self:_buildTabBar(screen_w)
    self._tab_bar_widget = tab_bar
    self._tab_focus_row = tab_focus

    if self.active_tab == "settings" then
        self._sub_bar_widget = nil
        self._header_widget = nil
        self._top_focus_row = {}
        self.offline_banner = nil

        local status_h = H.measureWidgetH(status_bar)
        local tab_h = H.measureWidgetH(tab_bar)
        if tab_h <= 0 then
            tab_h = math.floor(48 * self.text_scale)
        end
        local settings_h = math.max(180, screen_h - status_h - tab_h)
        local sv = self:_ensureEmbeddedSettings(screen_w, settings_h)

        local stages = { status_bar }
        if sv then
            stages[#stages + 1] = sv
        else
            stages[#stages + 1] = H.buildTextLine(_("设置页面模块暂不可用。"), 18, screen_w - 24)
        end
        stages[#stages + 1] = tab_bar

        self._current_stages = stages
        self[1] = H.wrapFullScreen(H.buildVerticalGroup(stages), screen_w, screen_h)
        self.layout = self:getFocusLayout()
        return
    end

    local sub_bar, top_focus = self:_buildSubFilterBar(screen_w)
    local offline_banner = self:_buildOfflineBanner(screen_w)
    local status_widget = nil
    if type(self.status_message) == "string" and self.status_message ~= "" then
        status_widget = H.buildTextLine(self.status_message, self._theme.scaleFont(15, self.text_scale), screen_w - 24)
    end
    local pager = self:_buildPagerBar(screen_w)

    local actual_chrome_h = H.measureWidgetH(status_bar)
        + H.measureWidgetH(sub_bar)
        + H.measureWidgetH(offline_banner)
        + H.measureWidgetH(status_widget)
        + H.measureWidgetH(pager)
        + H.measureWidgetH(tab_bar)
    local target_grid_h = math.max(120, screen_h - actual_chrome_h)
    if actual_chrome_h > 0 and self.grid_layout and type(self.grid_layout.content_h) == "number"
        and self.grid_layout.content_h ~= target_grid_h then
        self:_computeGridLayout(actual_chrome_h)
        if self.grid and type(self.grid.setItems) == "function" then
            self.grid:setItems(self.items, self.grid_layout)
        end
    end

    local grid = self:_ensureGrid()

    self._sub_bar_widget = sub_bar
    self._header_widget = sub_bar
    self._top_focus_row = top_focus

    local stages = { status_bar }
    if sub_bar then
        stages[#stages + 1] = sub_bar
    end
    if offline_banner then
        stages[#stages + 1] = offline_banner
    end
    if status_widget then
        stages[#stages + 1] = status_widget
    end
    stages[#stages + 1] = grid
    stages[#stages + 1] = pager
    stages[#stages + 1] = tab_bar

    self._current_stages = stages
    self[1] = H.wrapFullScreen(H.buildVerticalGroup(stages), screen_w, screen_h)
    self.layout = self:getFocusLayout()
end

function EinkShell:getFocusLayout()
    if self.mode == "setup" and self.setup_view and type(self.setup_view.getFocusLayout) == "function" then
        return self.setup_view:getFocusLayout()
    end

    if self.active_tab == "settings" then
        local rows = {}
        if self._embedded_settings and type(self._embedded_settings.getFocusLayout) == "function" then
            H.appendRows(rows, self._embedded_settings:getFocusLayout())
        end
        H.appendRow(rows, self._tab_focus_row)
        return rows
    end

    local rows = {}
    H.appendRow(rows, self._top_focus_row)
    if self.is_offline and self.offline_banner then
        H.appendRow(rows, { self.offline_banner })
    end
    if self.grid and type(self.grid.getFocusLayout) == "function" then
        H.appendRows(rows, self.grid:getFocusLayout())
    end
    if self.pager_bar then
        if type(self.pager_bar.getFocusLayout) == "function" then
            H.appendRows(rows, self.pager_bar:getFocusLayout())
        else
            H.appendRow(rows, { self.pager_bar })
        end
    end
    H.appendRow(rows, self._tab_focus_row)
    return rows
end

function EinkShell:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    if type(self[1]) == "table" and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, rx, ry)
        return
    end
    -- Offline/headless fallback painter for unit tests without KOReader FrameContainer/VerticalGroup.
    local metrics = self.screen_metrics or self._theme.getScreenMetrics(self:_getScreen())
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448
    if type(self._theme.paintRect) == "function" then
        self._theme.paintRect(bb, rx, ry, screen_w, screen_h, self._theme.WHITE or "#FFFFFF")
    end
    local stages = self._current_stages
    if type(stages) ~= "table" then
        return
    end
    local cur_y = ry
    for i = 1, #stages do
        local st = stages[i]
        if type(st) == "table" then
            if type(st.paintTo) == "function" then
                st:paintTo(bb, rx, cur_y)
                cur_y = cur_y + H.measureWidgetH(st)
            elseif st._widget_kind == "HorizontalGroup" and type(st.children) == "table" then
                local cx = rx
                local row_h = 0
                for j = 1, #st.children do
                    local child = st.children[j]
                    if type(child) == "table" then
                        local csz = type(child.getSize) == "function" and child:getSize() or { w = 100, h = 44 }
                        if type(child.paintTo) == "function" then
                            child:paintTo(bb, cx, cur_y)
                        end
                        if not child.dimen or child.dimen.x ~= cx or child.dimen.y ~= cur_y then
                            child.dimen = { x = cx, y = cur_y, w = csz.w, h = csz.h }
                        end
                        cx = cx + csz.w
                        row_h = math.max(row_h, csz.h)
                    end
                end
                cur_y = cur_y + row_h
            end
        end
    end
end

function EinkShell:_dispatchTouchToWidget(widget, ev, is_hold)
    if type(widget) ~= "table" then
        return false
    end
    local fn = is_hold and widget.onHold or widget.onTap
    if type(fn) == "function" then
        if not widget.dimen or H.rectContainsPoint(widget.dimen, ev.pos) then
            return fn(widget, ev) == true
        end
    end
    return false
end

function EinkShell:onTap(ges, maybe_ges)
    local ev = H.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if self.mode == "setup" then
        return self:_dispatchTouchToWidget(self.setup_view, ev, false)
    end
    if type(self._tab_buttons) == "table" then
        for i = 1, #self._tab_buttons do
            local btn = self._tab_buttons[i]
            if btn and btn.enabled ~= false and H.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onTap) == "function" then
                    return btn:onTap(ev) ~= false
                elseif type(btn.callback) == "function" then
                    btn.callback()
                    return true
                end
            end
        end
    end
    if self.active_tab == "settings" then
        return self:_dispatchTouchToWidget(self._embedded_settings, ev, false)
    end
    if self._sub_bar_widget and self:_dispatchTouchToWidget(self._sub_bar_widget, ev, false) then
        return true
    end
    if self.offline_banner and H.rectContainsPoint(self.offline_banner.dimen, ev.pos) then
        if type(self.offline_banner.onTap) == "function" then
            return self.offline_banner:onTap(ev) ~= false
        elseif type(self.offline_banner.callback) == "function" then
            self.offline_banner.callback()
            return true
        end
    end
    if self.grid and self:_dispatchTouchToWidget(self.grid, ev, false) then
        return true
    end
    if self.pager_bar and self:_dispatchTouchToWidget(self.pager_bar, ev, false) then
        return true
    end
    return false
end

function EinkShell:onTapSelect(arg, ges)
    return self:onTap(H.extractGesture(arg, ges))
end

function EinkShell:onHold(ges, maybe_ges)
    local ev = H.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if self.mode == "setup" then
        return self:_dispatchTouchToWidget(self.setup_view, ev, true)
    end
    if self.active_tab == "settings" then
        return self:_dispatchTouchToWidget(self._embedded_settings, ev, true)
    end
    if self.grid and self:_dispatchTouchToWidget(self.grid, ev, true) then
        return true
    end
    return false
end

function EinkShell:onHoldSelect(arg, ges)
    return self:onHold(H.extractGesture(arg, ges))
end

-- ============================================================================
-- In-Flight Request Cancellation & Blitbuffer Cleanup
-- ============================================================================

function EinkShell:_freeAllCovers()
    -- INVARIANT(§1.1): Explicitly free all Blitbuffers on navigation, tab switch, and close.
    if self.grid and type(self.grid.freeCovers) == "function" then
        pcall(self.grid.freeCovers, self.grid)
    end
end

function EinkShell:cancelInFlightRequests()
    self._request_gen = self._request_gen + 1
    local pool = self.api_client and self.api_client.pool or nil
    local has_cancel = type(pool) == "table" and type(pool.cancel) == "function"

    if self._active_list_task_id ~= nil then
        if has_cancel then
            pcall(pool.cancel, pool, self._active_list_task_id)
        end
        self._active_list_task_id = nil
    end

    local task_ids = {}
    for tid in pairs(self._inflight_cover_tasks) do
        task_ids[#task_ids + 1] = tid
    end
    self._inflight_cover_tasks = {}
    if has_cancel then
        for i = 1, #task_ids do
            pcall(pool.cancel, pool, task_ids[i])
        end
    end

    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.unschedule) == "function" then
        for timer_cb in pairs(self._pending_retry_timers) do
            pcall(ui_mgr.unschedule, ui_mgr, timer_cb)
        end
    end
    self._pending_retry_timers = {}
    return self._request_gen
end

-- ============================================================================
-- Item Normalization & Pagination Parsing
-- ============================================================================

function EinkShell:_normalizeItem(raw, default_kind)
    if type(raw) ~= "table" then
        return nil
    end
    local kind = raw.kind or default_kind or "series"
    local id_val = raw.id or raw.seriesId or raw.bookId or raw.collectionId or raw.readListId or ""
    local id = tostring(id_val)

    local meta = type(raw.metadata) == "table" and raw.metadata or nil
    local title = (meta and type(meta.title) == "string" and meta.title ~= "" and meta.title)
        or (type(raw.title) == "string" and raw.title ~= "" and raw.title)
        or (type(raw.name) == "string" and raw.name ~= "" and raw.name)
        or (type(raw.seriesTitle) == "string" and raw.seriesTitle ~= "" and raw.seriesTitle)
        or id

    local badge = ""
    if type(self._theme.formatItemBadge) == "function" then
        local ok_b, formatted = pcall(self._theme.formatItemBadge, raw)
        if ok_b and type(formatted) == "string" then
            badge = formatted
        end
    end
    if badge == "" and kind == "collection" and type(raw.seriesIds) == "table" then
        badge = string.format("%d部", #raw.seriesIds)
    elseif badge == "" and kind == "readlist" and type(raw.bookIds) == "table" then
        badge = string.format("%d卷", #raw.bookIds)
    end

    local thumb_kind = raw.thumbnail_kind
    local thumb_id = raw.thumbnail_id
    if not thumb_kind or not thumb_id then
        if kind == "series" then
            thumb_kind = "series"
            thumb_id = id
        elseif kind == "book" then
            thumb_kind = "book"
            thumb_id = id
        elseif kind == "collection" then
            local sid = raw.coverSeriesId or raw.cover_series_id
                or (type(raw.seriesIds) == "table" and raw.seriesIds[1])
            local bid = raw.coverBookId or raw.cover_book_id
            if sid ~= nil and tostring(sid) ~= "" then
                thumb_kind = "series"
                thumb_id = tostring(sid)
            elseif bid ~= nil and tostring(bid) ~= "" then
                thumb_kind = "book"
                thumb_id = tostring(bid)
            end
        elseif kind == "readlist" then
            local bid = raw.coverBookId or raw.cover_book_id
                or (type(raw.bookIds) == "table" and raw.bookIds[1])
            local sid = raw.coverSeriesId or raw.cover_series_id
            if bid ~= nil and tostring(bid) ~= "" then
                thumb_kind = "book"
                thumb_id = tostring(bid)
            elseif sid ~= nil and tostring(sid) ~= "" then
                thumb_kind = "series"
                thumb_id = tostring(sid)
            end
        end
    end

    return {
        id = id,
        kind = kind,
        title = title,
        badge = badge,
        thumbnail_kind = thumb_kind,
        thumbnail_id = thumb_id,
        local_state = raw.local_state or "none",
        cover_key = id,
        key = id,
        raw = raw,
    }
end

function EinkShell:_parsePagePayload(data, default_kind, page_size)
    local raw_list = {}
    local total_pages = 1
    local total_elements = 0

    if type(data) == "table" and type(data.content) == "table" then
        raw_list = data.content
        total_elements = tonumber(data.totalElements or data.total_elements) or #raw_list
        local tp = tonumber(data.totalPages or data.total_pages)
        if tp then
            total_pages = math.max(1, math.floor(tp))
        else
            total_pages = math.max(1, math.ceil(total_elements / math.max(1, page_size)))
        end
    elseif type(data) == "table" then
        local is_arr, arr_len = H.isContiguousArray(data)
        if is_arr then
            total_elements = arr_len
            if arr_len > page_size then
                total_pages = math.max(1, math.ceil(arr_len / math.max(1, page_size)))
                local start_idx = (self.ui_page - 1) * page_size + 1
                local end_idx = math.min(arr_len, start_idx + page_size - 1)
                for i = start_idx, end_idx do
                    raw_list[#raw_list + 1] = data[i]
                end
            else
                raw_list = data
                total_pages = math.max(1, self.ui_page)
            end
        end
    end

    local normalized = {}
    for i = 1, #raw_list do
        local item = self:_normalizeItem(raw_list[i], default_kind)
        if item then
            normalized[#normalized + 1] = item
        end
    end
    return normalized, total_pages, total_elements
end

-- ============================================================================
-- Offline Shelf Provider & Network Reconnect
-- ============================================================================

function EinkShell:_loadOfflineShelf()
    local gen = self:cancelInFlightRequests()
    self:_freeAllCovers()
    self.is_offline = true
    local page_size = self.grid_layout.page_size
    local provided = {}

    -- Future offline hook (UD-05): NEVER scan local books; defaults to empty list.
    if type(self.offline_shelf_provider) == "function" then
        local ok, res = pcall(self.offline_shelf_provider, {
            tab = self.active_tab,
            home_mode = self.home_mode,
            page = self.ui_page,
            page_size = page_size,
        })
        if ok and type(res) == "table" then
            provided = res
        end
    end

    local items, total_pages, total_elements = self:_parsePagePayload(provided, "book", page_size)
    self.items = items
    self.total_pages = total_pages
    self.total_elements = total_elements
    self.status_message = (#items == 0) and _("当前离线 · 连接 Wi-Fi 后可刷新在线书库") or nil

    self:_computeGridLayout()
    local grid = self:_ensureGrid()
    grid:setItems(self.items, self.grid_layout)
    self:_rebuildShelfUI()
    self:_setDirty(self:_consumeRefreshMode("ui"))
    self:_scheduleCoversForItems(self.items, gen, true)
end

function EinkShell:reconnectAndRefresh(cb)
    local function onConnected()
        if self._closed then
            return
        end
        self.is_offline = false
        self.status_message = nil
        self:_computeGridLayout()
        self:_rebuildShelfUI()
        self:loadLibraries()
        self:_maybePullCloudSettings(true)
        self:loadCurrentTab()
        if type(cb) == "function" then
            cb(true)
        end
    end

    -- INVARIANT(§1.3): Strictly wake network via HttpWorker.runWhenConnected (never runWhenOnline).
    if self._http_worker and type(self._http_worker.runWhenConnected) == "function" then
        self._http_worker.runWhenConnected(onConnected, { _network_mgr = self.network_mgr })
    else
        local net_mgr = self:_getNetworkMgr()
        if net_mgr and type(net_mgr.runWhenConnected) == "function" then
            net_mgr:runWhenConnected(onConnected)
        else
            onConnected()
        end
    end
end

function EinkShell:onNetworkConnected()
    if self.mode == "shelf" and self.is_offline and not self._closed then
        self.is_offline = false
        self.status_message = nil
        self:_computeGridLayout()
        self:_rebuildShelfUI()
        self:loadLibraries()
        self:_maybePullCloudSettings(true)
        self:loadCurrentTab()
    end
end

-- ============================================================================
-- Online Data Fetching (5 Tabs + Libraries)
-- ============================================================================

function EinkShell:loadLibraries(cb)
    if not self.api_client or type(self.api_client.listLibraries) ~= "function" then
        return nil
    end
    return self.api_client:listLibraries(function(ok, data)
        if self._closed then
            return
        end
        if ok and type(data) == "table" then
            if type(data.content) == "table" then
                self.libraries = data.content
            else
                self.libraries = data
            end
            -- If a restored selected_library_id no longer exists on server, fall back to "all" (nil) cleanly.
            if self.selected_library_id ~= nil and self.selected_library_id ~= "" then
                local found = false
                for i = 1, #self.libraries do
                    local lib = self.libraries[i]
                    if type(lib) == "table" and tostring(lib.id) == tostring(self.selected_library_id) then
                        found = true
                        break
                    end
                end
                if not found then
                    self.selected_library_id = nil
                    self:_persistShelfState()
                    if self.mode == "shelf" and self.active_tab == "library" then
                        self.ui_page = 1
                        self:loadCurrentTab()
                    end
                end
            end
        end
        if type(cb) == "function" then
            cb(ok, self.libraries)
        end
    end)
end

function EinkShell:_applyLoadedPage(gen, ok, data, default_kind)
    if self._closed or gen ~= self._request_gen then
        return
    end
    self._active_list_task_id = nil
    local page_size = self.grid_layout.page_size

    if not ok then
        self.items = {}
        self.total_pages = math.max(1, self.ui_page)
        self.total_elements = 0
        self.status_message = _("加载失败：") .. tostring(data or "network_error")
        local grid = self:_ensureGrid()
        grid:setItems(self.items, self.grid_layout)
        self:_rebuildShelfUI()
        self:_setDirty(self:_consumeRefreshMode("ui"))
        return
    end

    local items, total_pages, total_elements = self:_parsePagePayload(data, default_kind, page_size)
    self.items = items
    self.total_pages = total_pages
    self.total_elements = total_elements
    if self.ui_page > self.total_pages then
        self.ui_page = self.total_pages
    end
    self.status_message = (#items == 0) and _("暂无内容") or nil

    local grid = self:_ensureGrid()
    grid:setItems(self.items, self.grid_layout)
    self:_rebuildShelfUI()
    self:_setDirty(self:_consumeRefreshMode("ui"))
    self:_scheduleCoversForItems(self.items, gen, false)
end

function EinkShell:loadCurrentTab()
    if self.mode ~= "shelf" or self._closed then
        return nil
    end
    if self.active_tab == "settings" then
        self:cancelInFlightRequests()
        self:_freeAllCovers()
        self:_rebuildShelfUI()
        self:_setDirty(self:_consumeRefreshMode("ui"))
        return nil
    end
    if self.is_offline then
        self:_loadOfflineShelf()
        return nil
    end

    local gen = self:cancelInFlightRequests()
    self:_freeAllCovers()

    local client = self.api_client
    if not client then
        self.status_message = _("网络客户端未初始化")
        self:_rebuildShelfUI()
        self:_setDirty(self:_consumeRefreshMode("ui"))
        return nil
    end

    local page_size = self.grid_layout.page_size
    local api_page = math.max(0, self.ui_page - 1)
    local did_sync_render = false
    local default_kind = "series"

    local function onDone(ok, data)
        did_sync_render = true
        self:_applyLoadedPage(gen, ok, data, default_kind)
    end

    local task_id = nil
    if self.active_tab == "home" then
        if self.home_mode == "continue" then
            default_kind = "book"
            task_id = client:listContinueReading({
                page = api_page,
                size = page_size,
            }, onDone)
        else
            default_kind = "series"
            task_id = client:listBookshelfSeries({
                sort = "createdDate,desc",
                page = api_page,
                size = page_size,
            }, onDone)
        end
    elseif self.active_tab == "library" then
        default_kind = "series"
        local params = {
            sort = self.sort_key,
            page = api_page,
            size = page_size,
        }
        if self.selected_library_id and self.selected_library_id ~= "" then
            params.library_id = self.selected_library_id
        end
        if self.merge_bangumi == true then
            params.merge_bangumi = 1
        end
        if self.search_query ~= "" then
            params.search = self.search_query
        end
        task_id = client:listBookshelfSeries(params, onDone)
    elseif self.active_tab == "collections" then
        if self.active_collection ~= nil then
            default_kind = "series"
            task_id = client:listCollectionSeries(self.active_collection.id, {
                page = api_page,
                size = page_size,
            }, onDone)
        else
            default_kind = "collection"
            task_id = client:listCollections({
                page = api_page,
                size = page_size,
            }, onDone)
        end
    elseif self.active_tab == "readlists" then
        if self.active_readlist ~= nil then
            default_kind = "book"
            task_id = client:listReadListBooks(self.active_readlist.id, {
                page = api_page,
                size = page_size,
            }, onDone)
        else
            default_kind = "readlist"
            task_id = client:listReadLists({
                page = api_page,
                size = page_size,
            }, onDone)
        end
    elseif self.active_tab == "history" then
        default_kind = "book"
        task_id = client:listHistory({
            page = api_page,
            size = page_size,
        }, onDone)
    end

    if not did_sync_render then
        self._active_list_task_id = task_id
        self.status_message = _("正在加载…")
        self:_rebuildShelfUI()
        self:_setDirty(self:_consumeRefreshMode("ui"))
    end
    return task_id
end

-- ============================================================================
-- Cold Cover Cache Scheduling, Cancellation, Retry & Blitbuffer Decoding
-- ============================================================================

function EinkShell:_decodeCoverFile(cache_path, item)
    local cw = self.grid_layout and self.grid_layout.cover_w or 240
    local ch = self.grid_layout and self.grid_layout.cover_h or 340
    if type(self.decode_cover_fn) == "function" then
        local ok, bb = pcall(self.decode_cover_fn, cache_path, item, self.grid_layout)
        if ok then
            return bb
        end
        return nil
    end
    -- Route cover decoding through ImagePipeline first: handles Adobe YCCK/CMYK JPEGs
    -- natively without hitting KOReader ffi/mupdf.lua's Kobo 32bpp BGR over-read SIGSEGV,
    -- avoids MuPDF malformed-WebP crashes, and works on Android monolithic builds.
    local ImagePipeline = H.safeRequire("reader/image_pipeline")
    if ImagePipeline and type(ImagePipeline.decodeCoverFile) == "function" then
        local ok, bb = pcall(ImagePipeline.decodeCoverFile, cache_path, cw, ch)
        if ok and bb ~= nil then
            return bb
        end
        return nil
    end
    local RenderImage = H.safeRequire("ui/renderimage")
    if RenderImage and type(RenderImage.renderImageFile) == "function" then
        local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, cache_path, false, cw, ch)
        if ok then
            return bb
        end
    end
    return nil
end

function EinkShell:_decodeAndApplyCover(item, cache_path, gen)
    if self._closed or gen ~= self._request_gen then
        return false
    end
    local bb = self:_decodeCoverFile(cache_path, item)
    if not bb then
        return false
    end
    if self._closed or gen ~= self._request_gen or not self.grid then
        H.safeFreeBlitbuffer(bb)
        return false
    end
    local applied = self.grid:setCoverBlitbuffer(item.cover_key or item.id, bb)
    if applied == false then
        H.safeFreeBlitbuffer(bb)
        return false
    end
    return true
end

function EinkShell:_onCoverDirtyFlush(rect)
    if self._closed then
        return
    end
    self:_setDirty("ui", rect)
end

function EinkShell:_buildCoverRequestHeaders()
    local client = self.api_client
    if client and type(client._buildHeaders) == "function" then
        return client:_buildHeaders({ Accept = "image/*, */*" })
    end
    local headers = { Accept = "image/*, */*" }
    if client and type(client.api_key) == "string" and client.api_key ~= "" then
        headers["X-API-Key"] = client.api_key
    end
    if client and type(client.device_id) == "string" and client.device_id ~= "" then
        headers["X-FK115-Device-Id"] = client.device_id
    end
    if self._http_worker and type(self._http_worker.stripForbiddenHeaders) == "function" then
        return self._http_worker.stripForbiddenHeaders(headers)
    end
    return headers
end

function EinkShell:_scheduleCoverRetry(item, cache_path, gen, attempt)
    if self._closed or gen ~= self._request_gen then
        return false
    end
    if attempt >= self._cover_retry_max then
        return false
    end
    local delay = self._cover_retry_delays[attempt + 1] or self._cover_retry_delays[#self._cover_retry_delays] or 1.0
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.scheduleIn) == "function" then
        local timer_cb
        timer_cb = function()
            self._pending_retry_timers[timer_cb] = nil
            if self._closed or gen ~= self._request_gen then
                return
            end
            self:_fetchCoverToCache(item, cache_path, gen, attempt + 1)
        end
        self._pending_retry_timers[timer_cb] = true
        ui_mgr:scheduleIn(delay, timer_cb)
        return true
    end
    return false
end

function EinkShell:_fetchCoverToCache(item, cache_path, gen, attempt)
    if self._closed or gen ~= self._request_gen then
        return nil
    end
    local client = self.api_client
    if not client or type(client.buildThumbnailUrl) ~= "function"
        or type(client.pool) ~= "table" or type(client.pool.enqueue) ~= "function"
    then
        return nil
    end

    local url = client:buildThumbnailUrl(item.thumbnail_kind, item.thumbnail_id)
    if type(url) ~= "string" or url == "" then
        return nil
    end

    -- INVARIANT(§1.4): Ensure hidden cache/covers/ zone exists before streaming sink write.
    if self._storage and type(self._storage.ensureZones) == "function" then
        pcall(self._storage.ensureZones, self.storage_opts)
    end

    local prefetch_lane = (self._http_worker and self._http_worker.LANE_PREFETCH) or "prefetch"
    local task_id_box = { id = nil }
    local finished_sync = false

    local task_id = client.pool:enqueue({
        url = url,
        method = "GET",
        headers = self:_buildCoverRequestHeaders(),
        lane = prefetch_lane,
        sink_path = cache_path,
        insecure_tls = client.insecure_tls == true,
        custom_cafile = client.custom_cafile,
    }, function(res)
        finished_sync = true
        if task_id_box.id ~= nil then
            self._inflight_cover_tasks[task_id_box.id] = nil
        end
        res = type(res) == "table" and res or { ok = false, status = nil }

        -- Reject late callbacks after page turn / tab switch / close before any Blitbuffer decode.
        if self._closed or gen ~= self._request_gen then
            if res.ok and H.fileSize(cache_path) == 0 then
                os.remove(cache_path)
            end
            return
        end

        if res.status == 503 then
            os.remove(cache_path)
            self:_scheduleCoverRetry(item, cache_path, gen, attempt)
            return
        end

        if not res.ok then
            return
        end

        local disk_size = H.fileSize(cache_path)
        if disk_size == 0 and type(res.body) == "string" and #res.body > 0 then
            if self._storage and type(self._storage.atomicWriteFile) == "function" then
                local wrote = self._storage.atomicWriteFile(cache_path, res.body, self.storage_opts)
                if wrote then
                    disk_size = #res.body
                end
            else
                local fh = io.open(cache_path, "wb")
                if fh then
                    fh:write(res.body)
                    fh:close()
                    disk_size = #res.body
                end
            end
        end

        if disk_size <= 0 then
            os.remove(cache_path)
            self:_scheduleCoverRetry(item, cache_path, gen, attempt)
            return
        end

        -- INVARIANT(§1.4): Enforce 32 MiB bounded LRU disk cover cache ceiling.
        if self._storage and type(self._storage.pruneCoverCache) == "function" then
            pcall(self._storage.pruneCoverCache, self.storage_opts)
        end

        self:_decodeAndApplyCover(item, cache_path, gen)
    end)

    task_id_box.id = task_id
    if not finished_sync and task_id ~= nil and gen == self._request_gen and not self._closed then
        self._inflight_cover_tasks[task_id] = true
    end
    return task_id
end

function EinkShell:_scheduleCoversForItems(items, gen, disk_only)
    if self._closed or gen ~= self._request_gen or type(items) ~= "table" then
        return
    end
    if not self._storage or type(self._storage.getCoverCachePath) ~= "function" then
        return
    end

    for i = 1, #items do
        if self._closed or gen ~= self._request_gen then
            break
        end
        local item = items[i]
        if item.thumbnail_kind and item.thumbnail_id then
            -- INVARIANT(§1.4): Cover disk cache MUST live under Storage hidden cache/covers/, NEVER /tmp.
            local ok_path, cache_path = pcall(
                self._storage.getCoverCachePath,
                item.thumbnail_kind,
                item.thumbnail_id,
                self.storage_opts
            )
            if ok_path and type(cache_path) == "string" and cache_path ~= "" then
                if H.fileSize(cache_path) > 0 then
                    self:_decodeAndApplyCover(item, cache_path, gen)
                elseif not disk_only then
                    self:_fetchCoverToCache(item, cache_path, gen, 0)
                end
            end
        end
    end
end

-- ============================================================================
-- User Actions: Tabs, Home Modes, Library Filters, Search, Paging, Drill-Down
-- ============================================================================

function EinkShell:switchTab(tab_id)
    local valid = false
    for i = 1, #EinkShell.TABS do
        if EinkShell.TABS[i] == tab_id then
            valid = true
            break
        end
    end
    if not valid then
        return false
    end
    if self.active_tab == tab_id then
        -- Tapping active collections/readlists tab at L2 pops back to L1.
        if tab_id == "collections" and self.active_collection ~= nil then
            return self:leaveCollection()
        end
        if tab_id == "readlists" and self.active_readlist ~= nil then
            return self:leaveReadList()
        end
        return false
    end

    self.active_tab = tab_id
    self.ui_page = 1
    self.total_pages = 1
    if tab_id ~= "collections" then
        self.active_collection = nil
    end
    if tab_id ~= "readlists" then
        self.active_readlist = nil
    end
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:setHomeMode(mode)
    local next_mode = (mode == "continue") and "continue" or "recent"
    if self.active_tab == "home" and self.home_mode == next_mode then
        return false
    end
    self.active_tab = "home"
    self.home_mode = next_mode
    self.ui_page = 1
    self:_persistShelfState()
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:setLibraryFilter(library_id)
    local norm_id = (library_id ~= nil and tostring(library_id) ~= "" and tostring(library_id) ~= "all")
        and tostring(library_id) or nil
    if self.selected_library_id == norm_id and self.active_tab == "library" then
        return false
    end
    self.active_tab = "library"
    self.selected_library_id = norm_id
    self.ui_page = 1
    self:_persistShelfState()
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:setSortKey(sort_key)
    local valid = false
    for i = 1, #EinkShell.SORT_OPTIONS do
        if EinkShell.SORT_OPTIONS[i].key == sort_key then
            valid = true
            break
        end
    end
    if not valid then
        return false
    end
    if self.sort_key == sort_key and self.active_tab == "library" then
        return false
    end
    self.active_tab = "library"
    self.sort_key = sort_key
    self.ui_page = 1
    self:_persistShelfState()
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:toggleMergeBangumi(enabled)
    local next_val
    if type(enabled) == "boolean" then
        next_val = enabled
    else
        next_val = not self.merge_bangumi
    end
    self.active_tab = "library"
    self.merge_bangumi = next_val
    self.ui_page = 1
    self:_persistShelfState()
    self:_recordPageTurn()
    self:loadCurrentTab()
    return self.merge_bangumi
end

function EinkShell:applySearch(query)
    local clean = H.trim(query)
    self.search_query = clean
    self.active_tab = "library"
    self.ui_page = 1
    self:_recordPageTurn()
    self:loadCurrentTab()
    return clean
end

function EinkShell:clearSearch()
    if self.search_query == "" then
        return false
    end
    self.search_query = ""
    self.ui_page = 1
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:openCollection(collection_item)
    if type(collection_item) ~= "table" or not collection_item.id then
        return false
    end
    self._collections_l1_page = self.ui_page
    self.active_tab = "collections"
    self.active_collection = {
        id = tostring(collection_item.id),
        name = collection_item.title or collection_item.name or tostring(collection_item.id),
        raw = collection_item.raw or collection_item,
    }
    self.ui_page = 1
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:leaveCollection()
    if self.active_collection == nil then
        return false
    end
    self.active_collection = nil
    self.active_tab = "collections"
    self.ui_page = math.max(1, self._collections_l1_page or 1)
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:openReadList(readlist_item)
    if type(readlist_item) ~= "table" or not readlist_item.id then
        return false
    end
    self._readlists_l1_page = self.ui_page
    self.active_tab = "readlists"
    self.active_readlist = {
        id = tostring(readlist_item.id),
        name = readlist_item.title or readlist_item.name or tostring(readlist_item.id),
        raw = readlist_item.raw or readlist_item,
    }
    self.ui_page = 1
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:leaveReadList()
    if self.active_readlist == nil then
        return false
    end
    self.active_readlist = nil
    self.active_tab = "readlists"
    self.ui_page = math.max(1, self._readlists_l1_page or 1)
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:prevPage()
    if self.ui_page <= 1 then
        return false
    end
    self.ui_page = self.ui_page - 1
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:nextPage()
    if self.ui_page >= self.total_pages then
        return false
    end
    self.ui_page = self.ui_page + 1
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

function EinkShell:jumpToPage(target_page)
    local p = tonumber(target_page)
    if not p then
        return false
    end
    p = math.max(1, math.min(self.total_pages, math.floor(p)))
    if p == self.ui_page then
        return false
    end
    self.ui_page = p
    self:_recordPageTurn()
    self:loadCurrentTab()
    return true
end

-- ============================================================================
-- Dialog Pickers & Sub-Views (DetailView, SettingsView, Reader Handoff)
-- ============================================================================

function EinkShell:openLibraryPicker()
    local choices = {
        {
            label = _("全部书库"),
            text = _("全部书库"),
            value = "",
            selected = (self.selected_library_id == nil),
        },
    }
    for i = 1, #self.libraries do
        local lib = self.libraries[i]
        local lid = tostring(lib.id or "")
        local lname = lib.name or lib.title or lid
        choices[#choices + 1] = {
            label = lname,
            text = lname,
            value = lid,
            selected = (self.selected_library_id == lid),
        }
    end
    return self._modal.showChoiceDialog({
        title = _("选择书库"),
        choices = choices,
        selected = self.selected_library_id or "",
        on_select = function(choice)
            local val = type(choice) == "table" and (choice.value ~= nil and choice.value or choice.key) or choice
            self:setLibraryFilter(val)
        end,
    })
end

function EinkShell:openSortPicker()
    local choices = {}
    for i = 1, #EinkShell.SORT_OPTIONS do
        local opt = EinkShell.SORT_OPTIONS[i]
        choices[i] = {
            label = opt.label,
            text = opt.label,
            value = opt.key,
            key = opt.key,
            selected = (self.sort_key == opt.key),
        }
    end
    return self._modal.showChoiceDialog({
        title = _("排序方式"),
        choices = choices,
        selected = self.sort_key,
        on_select = function(choice)
            local val = type(choice) == "table" and (choice.value or choice.key) or choice
            self:setSortKey(val)
        end,
    })
end

function EinkShell:openSearchDialog()
    return self._modal.showTextInputDialog({
        title = _("搜索书库"),
        input = self.search_query,
        value = self.search_query,
        text = self.search_query,
        input_hint = _("输入标题关键词（留空则清除搜索）"),
        hint = _("输入标题关键词（留空则清除搜索）"),
        on_confirm = function(val)
            self:applySearch(val)
        end,
    })
end

function EinkShell:openJumpPageDialog()
    local jumped = false
    local function handleJump(target_page)
        if jumped then
            return
        end
        jumped = true
        self:jumpToPage(target_page)
    end
    return self._modal.showJumpPageDialog({
        title = _("跳转到指定页"),
        page = self.ui_page,
        current_page = self.ui_page,
        total_pages = self.total_pages,
        on_confirm = handleJump,
        on_jump = handleJump,
    })
end

function EinkShell:_onGridItemSelect(item)
    if type(item) ~= "table" then
        return
    end
    if item.kind == "collection" then
        self:openCollection(item)
    elseif item.kind == "readlist" then
        self:openReadList(item)
    elseif item.kind == "series" then
        self:openSeriesDetail(item)
    elseif item.kind == "book" then
        self:openBook(item.raw or item, {
            item = item,
            tab = self.active_tab,
            source = "eink_shell",
        })
    end
end

function EinkShell:_onGridItemHold(item)
    if type(self.on_hold_item) == "function" then
        return self.on_hold_item(item)
    end
    if type(item) ~= "table" then
        return nil
    end
    local action_label = (item.kind == "book") and _("立即阅读") or _("打开")
    return self._modal.showChoiceDialog({
        title = item.title or item.id or "",
        choices = {
            { label = action_label, text = action_label, value = "open" },
        },
        on_select = function(choice)
            local val = type(choice) == "table" and choice.value or choice
            if val == "open" then
                self:_onGridItemSelect(item)
            end
        end,
    })
end

function EinkShell:openSeriesDetail(item)
    local series_id = type(item) == "table" and (item.id or item.series_id) or tostring(item or "")
    local series_raw = type(item) == "table" and (item.raw or item) or nil
    local DetailView = self.detail_view or H.safeRequire("ui/detail_view")
    if type(DetailView) == "table" and type(DetailView.new) == "function" then
        local view = DetailView:new{
            series = series_raw,
            series_id = series_id,
            api_client = self.api_client,
            storage = self._storage,
            storage_opts = self.storage_opts,
            diag = self._diag,
            device_id = self.device_id,
            grid_density = self.grid_density,
            text_scale = self.text_scale,
            auto_full_refresh_pages = self.shelf_full_refresh_every,
            auto_load = true,
            theme = self._raw_theme,
            widgets = self._raw_widgets,
            modal_sheet = self._raw_modal_sheet,
            ui_manager = self.ui_manager,
            on_open_book = function(book, ctx)
                return self:openBook(book, ctx)
            end,
            on_back = function()
                self:_setDirty("ui")
            end,
        }
        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.show) == "function" then
            ui_mgr:show(view)
        end
        return view
    end

    local InfoMessage = H.safeRequire("ui/widget/infomessage")
    local ui_mgr = self:_getUIManager()
    if InfoMessage and type(InfoMessage.new) == "function" and ui_mgr and type(ui_mgr.show) == "function" then
        ui_mgr:show(InfoMessage:new{
            text = _("系列详情模块暂不可用。"),
            timeout = 2,
        })
    end
    return nil
end

function EinkShell:openBook(book, ctx)
    if type(self.on_open_book) == "function" then
        return self.on_open_book(book, ctx)
    end
    local book_obj = (type(book) == "table" and type(book.raw) == "table") and book.raw or book
    if type(book_obj) ~= "table" then
        return nil
    end

    -- 1. Online reflowable/DRM EPUB -> hand off to native KOReader ReaderUI via NativeEpubBridge.
    local NativeEpubBridge = H.safeRequire("reader/native_epub_bridge")
    if type(NativeEpubBridge) == "table"
        and type(NativeEpubBridge.isTextOrDrmEpub) == "function"
        and NativeEpubBridge.isTextOrDrmEpub(book_obj) then
        local bridge = (type(NativeEpubBridge.default) == "function")
            and NativeEpubBridge.default() or NativeEpubBridge
        if type(bridge) == "table" and type(bridge.openEpub) == "function" then
            local epub_ctx = {
                api_client = self.api_client,
                storage = self._storage,
                storage_opts = self.storage_opts,
                launcher = self._launcher,
                diag = self._diag,
                books = type(ctx) == "table" and ctx.books or nil,
                index = type(ctx) == "table" and ctx.index or nil,
                series = type(ctx) == "table" and ctx.series or nil,
                ui_manager = self.ui_manager,
            }
            return bridge:openEpub(book_obj, epub_ctx)
        end
    end

    -- 2. Comic archive (CBZ/CBR/PDF/DIVINA) -> open inside our low-memory streaming MangaReader.
    local StreamReader = H.safeRequire("reader/stream_reader")
    if type(StreamReader) == "table" and type(StreamReader.new) == "function" then
        local reader = StreamReader.new({
            book = book_obj,
            books = type(ctx) == "table" and ctx.books or nil,
            book_index = type(ctx) == "table" and ctx.index or nil,
            series = type(ctx) == "table" and ctx.series or nil,
            api_client = self.api_client,
            storage = self._storage,
            storage_opts = self.storage_opts,
            diag = self._diag,
            device_id = self.device_id,
            is_admin = self.is_admin == true,
            screen = self.screen,
            device = self.device,
            ui_manager = self.ui_manager,
            text_scale = self.text_scale,
            on_close = function()
                self:_setDirty("ui")
            end,
        })
        if reader then
            if type(reader.open) == "function" then
                reader:open()
            end
            local ui_mgr = self:_getUIManager()
            if ui_mgr and type(ui_mgr.show) == "function" then
                ui_mgr:show(reader)
            end
            return reader
        end
    end

    local InfoMessage = H.safeRequire("ui/widget/infomessage")
    local ui_mgr = self:_getUIManager()
    if InfoMessage and type(InfoMessage.new) == "function" and ui_mgr and type(ui_mgr.show) == "function" then
        ui_mgr:show(InfoMessage:new{
            text = _("阅读器模块加载失败。"),
            timeout = 2,
        })
    end
    return nil
end

function EinkShell:openSettings()
    if self.mode ~= "shelf" then
        return nil
    end
    if self.active_tab ~= "settings" then
        self:switchTab("settings")
    else
        self:_rebuildShelfUI()
        self:_setDirty("ui")
    end
    return self._embedded_settings
end

function EinkShell:_handleLockscreenCoverToggled(enabled)
    self.lockscreen_manga_cover = (enabled ~= false)
    if not self.lockscreen_manga_cover
        and type(self.plugin) == "table"
        and type(self.plugin.restoreLockscreenCover) == "function" then
        pcall(self.plugin.restoreLockscreenCover, self.plugin)
    end
end

function EinkShell:_handleKeepWifiAliveToggled(enabled)
    self.keep_wifi_alive = (enabled ~= false)
    if self.keep_wifi_alive then
        self:_startWifiKeepalive()
    else
        if self._wifi_keepalive and type(self._wifi_keepalive.setEnabled) == "function" then
            pcall(self._wifi_keepalive.setEnabled, self._wifi_keepalive, false)
        end
        self:_stopWifiKeepalive()
    end
end

function EinkShell:_handleSettingsAuthChanged(new_auth)
    if type(new_auth) == "table" then
        self.auth = {
            server_url = new_auth.server_url or "",
            api_key = new_auth.api_key or "",
            insecure_tls = new_auth.insecure_tls == true,
        }
    else
        self:_loadConfigAndPrefs()
    end
    if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
        self.api_client:applyAuthConfig(self.auth)
    end
    if not self:_hasValidAuth() then
        self:_enterSetupMode()
    else
        self.ui_page = 1
        self:loadLibraries()
        if self.active_tab ~= "settings" then
            self:loadCurrentTab()
        else
            self:_setDirty("ui")
        end
    end
end

function EinkShell:_handleSettingsDisplayChanged(prefs)
    local prev_page_size = self.grid_layout and self.grid_layout.page_size or nil
    if type(prefs) == "table" then
        if type(prefs.grid_density) == "string" and prefs.grid_density ~= "" then
            self.grid_density = prefs.grid_density
        end
        if prefs.text_scale ~= nil then
            self.text_scale = self._theme.clampTextScale(prefs.text_scale)
        end
        local raw_refresh = prefs.shelf_full_refresh_every
        if raw_refresh == nil then
            raw_refresh = prefs.auto_full_refresh_pages
        end
        if raw_refresh ~= nil then
            self.shelf_full_refresh_every = math.max(0, math.floor(tonumber(raw_refresh) or 0))
        end
    else
        self:_loadConfigAndPrefs()
    end
    self:_computeGridLayout()
    if prev_page_size ~= self.grid_layout.page_size then
        self.ui_page = 1
    end
    self:_freeAllCovers()
    self.grid = nil
    self.pager_bar = nil
    self:_rebuildShelfUI()
    if self.active_tab ~= "settings" then
        self:loadCurrentTab()
    else
        self:_setDirty("ui")
    end
end

function EinkShell:_handleSettingsCacheCleared()
    local gen = self:cancelInFlightRequests()
    self:_freeAllCovers()
    if self.mode == "shelf" and self.active_tab ~= "settings" and #self.items > 0 and not self.is_offline then
        self:_scheduleCoversForItems(self.items, gen, false)
    end
    self:_setDirty("ui")
end

-- ============================================================================
-- Exit Routing & Widget Teardown
-- ============================================================================

-- INVARIANT(§1.1): Release all cover Blitbuffers and close shell when KOReader ReaderUI opens (e.g. EPUB handoff).
function EinkShell:onShowingReader()
    if self._closed then
        return true
    end
    self._closing_for_reader = true
    self._closed = true
    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    self:cancelInFlightRequests()
    self:_freeAllCovers()
    if self._embedded_settings and type(self._embedded_settings.onCloseWidget) == "function" then
        pcall(self._embedded_settings.onCloseWidget, self._embedded_settings)
    end
    if self.setup_view and type(self.setup_view.onCloseWidget) == "function" then
        pcall(self.setup_view.onCloseWidget, self.setup_view)
    end
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.close) == "function" then
        ui_mgr:close(self)
    end
    return true
end

function EinkShell:exitBookshelf(exit_opts)
    if self._exited then
        return self._last_exit_action or "return_fm"
    end
    self._exited = true
    self._closed = true

    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    self:cancelInFlightRequests()
    self:_freeAllCovers()
    if self._embedded_settings and type(self._embedded_settings.onCloseWidget) == "function" then
        pcall(self._embedded_settings.onCloseWidget, self._embedded_settings)
    end
    if self.setup_view and type(self.setup_view.onCloseWidget) == "function" then
        pcall(self.setup_view.onCloseWidget, self.setup_view)
    end
    self:_notifyPluginShellClosed()

    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.close) == "function" then
        ui_mgr:close(self)
    end

    local action = "return_fm"
    if self._launcher and type(self._launcher.resolveExitAction) == "function" then
        action = self._launcher.resolveExitAction(exit_opts)
    end
    self._last_exit_action = action

    if action == "quit_host" then
        local fm_inst = self.file_manager_instance
        if fm_inst == nil then
            local fm_mod = package.loaded["apps/filemanager/filemanager"]
                or H.safeRequire("apps/filemanager/filemanager")
            if type(fm_mod) == "table" and type(fm_mod.instance) == "table" then
                fm_inst = fm_mod.instance
            end
        end
        if type(fm_inst) == "table" and type(fm_inst.onClose) == "function" then
            pcall(fm_inst.onClose, fm_inst)
        elseif type(G_reader_settings) == "table" and type(G_reader_settings.flush) == "function" then
            pcall(G_reader_settings.flush, G_reader_settings)
        end
        if ui_mgr and type(ui_mgr.quit) == "function" then
            ui_mgr:quit(0)
        end
    end
    return action
end

function EinkShell:onCloseWidget()
    self._closed = true
    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    self:cancelInFlightRequests()
    self:_freeAllCovers()
    if self._embedded_settings and type(self._embedded_settings.onCloseWidget) == "function" then
        pcall(self._embedded_settings.onCloseWidget, self._embedded_settings)
    end
    if self.setup_view and type(self.setup_view.onCloseWidget) == "function" then
        pcall(self.setup_view.onCloseWidget, self.setup_view)
    end
    if not self._closing_for_reader then
        self:_notifyPluginShellClosed()
    end
end

return EinkShell
