--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Shared utilities and offline/headless UI fallback shims for `ui/eink_shell.lua`:
- Safe module/gettext/lfs resolution (prefers `libs/libkoreader-lfs` over bare `lfs`);
- LuaJIT FFI-safe `resolveProxy` (`type(val) ~= "nil"` prevents `Color8 == nil` crash);
- Explicit Blitbuffer release (`safeFreeBlitbuffer` & `FallbackStaticGrid:freeCovers`);
- Headless shims for `FallbackTheme`, `FallbackWidgets`, `FallbackCoalescer`,
  `FallbackStaticGrid`, `FallbackPagerBar`, and `FallbackModalSheet`.
--]]--

-- INVARIANT(§1.1, §1.6)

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

function H.resolveGettext()
    local i18n = H.safeRequire("ui.i18n") or H.safeRequire("ui/i18n")
    if type(i18n) == "table" and type(i18n.t) == "function" then
        return i18n.t
    end
    local gt = H.safeRequire("gettext")
    if type(gt) == "function" then
        return gt
    end
    return function(s)
        return s
    end
end

function H.resolveLfs()
    local loaded_ko = package.loaded["libs/libkoreader-lfs"]
    if type(loaded_ko) == "table" then
        return loaded_ko
    end
    return H.safeRequire("libs/libkoreader-lfs") or H.safeRequire("lfs")
end

local _ = H.resolveGettext()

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
    -- Explicit Blitbuffer release on every normal and error path (including LuaJIT FFI cdata).
    local t = type(bb)
    if t == "table" or t == "userdata" or t == "cdata" then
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
    local lfs = H.resolveLfs()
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
    SUBTLE_RADIUS = 4,
    PILL_RADIUS = 10,
    ACTIVE_BAR_H = 3,
    DEFAULT_ICON_LABEL_MODE = "icon_text",
    BORDER_THIN = 1,
    BORDER_THICK = 2,
}

function FallbackTheme.normalizeIconLabelMode(mode)
    if mode == "icon_only" or mode == "icon_text" then
        return mode
    end
    return "icon_text"
end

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
        return string.format(_("%d卷"), books_count)
    end
    if type(item.seriesIds) == "table" then
        return string.format(_("%d部"), #item.seriesIds)
    end
    if type(item.bookIds) == "table" then
        return string.format(_("%d卷"), #item.bookIds)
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
            if card.cover_bb and (type(bb) == "nil" or card.cover_bb ~= bb) then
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

function H.wrapFullScreen(inner, width, height, screen)
    local Theme = package.loaded["ui.theme"] or package.loaded["ui/theme"]
        or H.safeRequire("ui.theme") or H.safeRequire("ui/theme")
    local bg
    if type(Theme) == "table" and type(Theme.getSurface) == "function" then
        bg = Theme.getSurface(screen)
    elseif type(Theme) == "table" and type(Theme.surface) == "function" then
        bg = Theme.surface(screen)
    else
        local Blitbuffer = H.safeRequire("ffi/blitbuffer")
        bg = Blitbuffer and Blitbuffer.COLOR_WHITE or "#FFFFFF"
    end
    local FrameContainer = H.safeRequire("ui/widget/container/framecontainer")
    if FrameContainer and type(FrameContainer.new) == "function" then
        return FrameContainer:new{
            width = width,
            height = height,
            padding = 0,
            margin = 0,
            bordersize = 0,
            radius = 0,
            background = bg,
            inner,
        }
    end
    return { _widget_kind = "RootFrame", width = width, height = height, background = bg, child = inner }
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

return {
    H = H,
    resolveBaseClass = resolveBaseClass,
    FallbackTheme = FallbackTheme,
    FallbackWidgets = FallbackWidgets,
    FallbackCoalescer = FallbackCoalescer,
    FallbackStaticGrid = FallbackStaticGrid,
    FallbackPagerBar = FallbackPagerBar,
    FallbackModalSheet = FallbackModalSheet,
}
