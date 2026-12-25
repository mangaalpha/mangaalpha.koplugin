--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

E-ink bookshelf widgets: zero-overflow integer StaticGrid (7:10 covers, 3-element
cards), dashed cold-cover placeholder box, coalesced dirty-rect refresh scheduler
(AT-06), and e-ink pager bar (UD-01, UD-05).
--]]--

-- INVARIANT(§1.1, §1.6)

local Theme = require("ui.theme")
local I18n = Theme.safeRequire("ui.i18n") or Theme.safeRequire("ui/i18n")
local _ = (type(Theme.tr) == "function" and Theme.tr)
    or (type(I18n) == "table" and type(I18n.t) == "function" and I18n.t)
    or function(s)
        return s
    end

local Widgets = {}

-- Locked by docs/DECISIONS.md (AT-06): cover dirty-rect refresh coalescing window & max-wait ceiling.
Widgets.COVER_REFRESH_COALESCE_SEC = 0.20
Widgets.COVER_REFRESH_MAX_WAIT_SEC = 0.45

-- ============================================================================
-- Helper: Monotonic Wall Clock & Safe UIManager Lookup
-- ============================================================================

local function defaultClock()
    local sock = Theme.safeRequire("socket")
    if type(sock) == "table" and type(sock.gettime) == "function" then
        return sock.gettime()
    end
    return os.clock()
end

local function defaultUIManager()
    return Theme.safeRequire("ui/uimanager")
end

-- ============================================================================
-- 1. Zero-Overflow Integer Grid Layout Calculator (7:10 Cover Ratio)
-- ============================================================================

local DENSITY_BASE_COLS = {
    large = 2,
    standard = 3,
    compact = 4,
}

function Widgets.computeGridLayout(metrics, grid_density, opts)
    local m = Theme.getScreenMetrics(metrics)
    local options = type(opts) == "table" and opts or {}

    local density = DENSITY_BASE_COLS[grid_density] and grid_density or "standard"
    local base_cols = DENSITY_BASE_COLS[density]
    local text_scale = Theme.clampTextScale(options.text_scale)

    local content_w = math.max(1, math.floor(tonumber(options.content_w) or m.w))
    local raw_content_h = tonumber(options.content_h) or tonumber(options.avail_h) or tonumber(options.available_h)
    if not raw_content_h then
        local chrome_h = (tonumber(options.header_h) or 0)
            + (tonumber(options.pager_h) or 0)
            + (tonumber(options.tab_h) or 0)
            + (tonumber(options.footer_h) or 0)
            + (tonumber(options.banner_h) or 0)
        if chrome_h > 0 then
            raw_content_h = math.max(120, m.h - chrome_h)
        else
            raw_content_h = m.h
        end
    end
    local content_h = math.max(1, math.floor(raw_content_h))
    local dpi = m.dpi
    local width_in = m.width_in or (m.w / dpi)
    local is_landscape = m.is_landscape == true

    -- Wide-screen / landscape column bonus (UD-01: physical inches, never hardcoded device pixels).
    -- 10"+ portrait tablets (e.g. Kindle Scribe 10.2" width_in=6.2") get +1 col so 2 full rows fit cleanly.
    local bonus_cols = 0
    if is_landscape and width_in >= 7.0 then
        bonus_cols = 2
    elseif is_landscape or width_in >= 6.0 then
        bonus_cols = 1
    end
    local cols = base_cols + bonus_cols

    local pad_x = math.floor(tonumber(options.pad_x) or math.max(8, math.floor(dpi * 0.05 + 0.5)))
    local pad_y = math.floor(tonumber(options.pad_y) or math.max(8, math.floor(dpi * 0.045 + 0.5)))
    local gap_x = math.floor(tonumber(options.gap_x) or math.max(8, math.floor(dpi * 0.05 + 0.5)))
    local gap_y = math.floor(tonumber(options.gap_y) or math.max(10, math.floor(dpi * 0.055 + 0.5)))

    pad_x = math.min(pad_x, math.floor(content_w / 8))
    pad_y = math.min(pad_y, math.floor(content_h / 12))

    local min_card_w = math.max(90, math.floor(dpi * 1.05))
    local avail_w = math.max(1, content_w - 2 * pad_x)

    while cols > 1 do
        local candidate_w = math.floor((avail_w - (cols - 1) * gap_x) / cols)
        if candidate_w >= min_card_w then
            break
        end
        cols = cols - 1
    end

    local card_w = math.max(1, math.floor((avail_w - (cols - 1) * gap_x) / cols))
    local cover_w = card_w
    local cover_h = math.max(1, math.floor(cover_w * 10 / 7))

    -- Reserve 2 lines for bold centered book/series title scaled by DPI & text_scale.
    local dpi_scale = dpi / 160
    local title_pt = Theme.scaleFont(14, text_scale)
    local measured_lh = type(Theme.lineHeight) == "function" and Theme.lineHeight(title_pt, true) or 0
    local line_h = math.max(14, math.ceil(title_pt * dpi_scale * 1.28), measured_lh)
    local title_h = 2 * line_h + math.max(4, math.floor(6 * dpi_scale + 0.5))

    -- Guarantee zero vertical overflow even on very short viewports while preserving exact 7:10 ratio.
    local max_card_h = math.max(2, content_h - 2 * pad_y)
    if (cover_h + title_h) > max_card_h then
        if title_h >= max_card_h then
            title_h = math.max(0, math.floor(max_card_h * 0.25))
        end
        local max_cover_h = math.max(1, max_card_h - title_h)
        cover_w = math.max(1, math.floor(max_cover_h * 7 / 10))
        cover_h = math.floor(cover_w * 10 / 7)
        while cover_h > max_cover_h and cover_w > 1 do
            cover_w = cover_w - 1
            cover_h = math.floor(cover_w * 10 / 7)
        end
        card_w = cover_w
    end

    local card_h = cover_h + title_h
    local avail_h = math.max(card_h, content_h - 2 * pad_y)
    local rows = math.max(1, math.floor((avail_h + gap_y) / (card_h + gap_y)))
    while rows > 1 and (rows * card_h + (rows - 1) * gap_y + 2 * pad_y) > content_h do
        rows = rows - 1
    end

    -- When caller prefers >= 2 balanced rows (e.g. bookshelf on 6" portrait / 10.3" landscape
    -- or DetailView with synopsis/versions) and the viewport falls just short of 2 rows, gently
    -- shrink card width (down to 72% / 0.85in floor) while preserving exact 7:10 aspect ratio
    -- so the bottom half of the screen is not left blank.
    local prefer_min_rows = tonumber(options.prefer_min_rows)
    if prefer_min_rows and prefer_min_rows > rows and prefer_min_rows >= 2 then
        local target_card_h = math.floor((content_h - 2 * pad_y - (prefer_min_rows - 1) * gap_y) / prefer_min_rows)
        local target_cover_h = target_card_h - title_h
        if target_cover_h >= 60 then
            local target_cover_w = math.floor(target_cover_h * 7 / 10)
            local adj_cover_h = math.floor(target_cover_w * 10 / 7)
            while adj_cover_h > target_cover_h and target_cover_w > 1 do
                target_cover_w = target_cover_w - 1
                adj_cover_h = math.floor(target_cover_w * 10 / 7)
            end
            local shrink_min_w = math.max(90, math.floor(dpi * 0.85), math.floor(card_w * 0.72))
            if target_cover_w >= shrink_min_w
                and (prefer_min_rows * (adj_cover_h + title_h) + (prefer_min_rows - 1) * gap_y + 2 * pad_y) <= content_h then
                cover_w = target_cover_w
                cover_h = adj_cover_h
                card_w = cover_w
                card_h = cover_h + title_h
                rows = prefer_min_rows
                local used_w = cols * card_w + (cols - 1) * gap_x
                if content_w > used_w then
                    pad_x = math.floor((content_w - used_w) / 2)
                end
            end
        end
    end

    local total_w = cols * card_w + (cols - 1) * gap_x + 2 * pad_x
    local total_h = rows * card_h + (rows - 1) * gap_y + 2 * pad_y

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
        total_w = total_w,
        total_h = total_h,
        content_w = content_w,
        content_h = content_h,
        text_scale = text_scale,
        grid_density = density,
    }
end

-- ============================================================================
-- 2. DashedPlaceholderBox (1-bit white fill + 1px black 0dp dashed border)
-- ============================================================================

local DashedPlaceholderBox = Theme.BaseWidget:extend{
    width = 140,
    height = 200,
    text = "",
    dash_len = 6,
    gap_len = 4,
    text_scale = 1.0,
    screen = nil,
    radius = Theme.RADIUS,
    is_focusable = false,
    focusable = false,
}

function DashedPlaceholderBox:init()
    self.width = math.max(4, math.floor(tonumber(self.width) or 140))
    self.height = math.max(4, math.floor(tonumber(self.height) or 200))
    self.dash_len = math.max(1, math.floor(tonumber(self.dash_len) or 6))
    self.gap_len = math.max(1, math.floor(tonumber(self.gap_len) or 4))
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.radius = Theme.RADIUS
    self.bg = Theme.surface(self.screen)
    self.border = Theme.BORDER_THIN
    self._size = Theme.newGeom(0, 0, self.width, self.height)
    self.dimen = self._size:copy()
end

function DashedPlaceholderBox:getSize()
    return self._size:copy()
end

function DashedPlaceholderBox:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local w = self.width
    local h = self.height
    local scr = self.screen
    local surface = Theme.surface(scr)
    local ink = Theme.ink(scr)
    self.bg = surface
    self.dimen = Theme.newGeom(rx, ry, w, h)

    Theme.paintRect(bb, rx, ry, w, h, surface)

    local step = self.dash_len + self.gap_len
    -- Top & bottom 1px dashed edges
    local dx = 0
    while dx < w do
        local seg_w = math.min(self.dash_len, w - dx)
        Theme.paintRect(bb, rx + dx, ry, seg_w, Theme.BORDER_THIN, ink)
        Theme.paintRect(bb, rx + dx, ry + h - Theme.BORDER_THIN, seg_w, Theme.BORDER_THIN, ink)
        dx = dx + step
    end

    -- Left & right 1px dashed edges
    local dy = 0
    while dy < h do
        local seg_h = math.min(self.dash_len, h - dy)
        Theme.paintRect(bb, rx, ry + dy, Theme.BORDER_THIN, seg_h, ink)
        Theme.paintRect(bb, rx + w - Theme.BORDER_THIN, ry + dy, Theme.BORDER_THIN, seg_h, ink)
        dy = dy + step
    end

    if type(self.text) == "string" and self.text ~= "" and w > 12 and h > 16 then
        local pt = Theme.scaleFont(13, self.text_scale)
        Theme.paintText(bb, rx + 4, ry + 4, w - 8, h - 8, self.text, pt, {
            fg = ink,
            bg = surface,
            bold = false,
            align = "center",
        })
    end
end

Widgets.DashedPlaceholderBox = DashedPlaceholderBox

-- ============================================================================
-- 3. CoverRefreshCoalescer (AT-06: 0.20s window / 0.45s ceiling, scheduleIn only)
-- ============================================================================

local CoverRefreshCoalescer = {}
CoverRefreshCoalescer.__index = CoverRefreshCoalescer

-- schedules exclusively via UIManager:scheduleIn/unschedule,
-- never using the buggy unit-mismatched helper in KOReader UIManager.
function CoverRefreshCoalescer.new(opts_or_self, maybe_opts)
    local opts = opts_or_self
    if opts_or_self == CoverRefreshCoalescer then
        opts = maybe_opts
    end
    opts = type(opts) == "table" and opts or {}

    local self = setmetatable({
        coalesce_sec = tonumber(opts.coalesce_sec) or Widgets.COVER_REFRESH_COALESCE_SEC,
        max_wait_sec = tonumber(opts.max_wait_sec) or Widgets.COVER_REFRESH_MAX_WAIT_SEC,
        on_flush = opts.on_flush,
        ui_manager = opts.ui_manager,
        _has_explicit_ui_manager = opts.ui_manager ~= nil,
        clock = type(opts.clock) == "function" and opts.clock or defaultClock,
        dirty_rect = nil,
        first_dirty_ts = nil,
        scheduled_fn = nil,
        scheduled_delay = nil,
    }, CoverRefreshCoalescer)

    self._timer_cb = function()
        self.scheduled_fn = nil
        self.scheduled_delay = nil
        self:flushNow()
    end

    return self
end

function CoverRefreshCoalescer:_getUIManager()
    if self._has_explicit_ui_manager then
        return self.ui_manager
    end
    return defaultUIManager()
end

function CoverRefreshCoalescer:_unschedule()
    if self.scheduled_fn ~= nil then
        local ui = self:_getUIManager()
        if type(ui) == "table" and type(ui.unschedule) == "function" then
            ui:unschedule(self.scheduled_fn)
        end
        self.scheduled_fn = nil
        self.scheduled_delay = nil
    end
end

function CoverRefreshCoalescer:markDirty(rect)
    if type(rect) ~= "table" then
        return false
    end
    local rx = math.floor(tonumber(rect.x) or 0)
    local ry = math.floor(tonumber(rect.y) or 0)
    local rw = math.floor(tonumber(rect.w) or 0)
    local rh = math.floor(tonumber(rect.h) or 0)
    if rw <= 0 or rh <= 0 then
        return false
    end

    local now = self.clock()
    if self.dirty_rect == nil then
        self.dirty_rect = { x = rx, y = ry, w = rw, h = rh }
        self.first_dirty_ts = now
    else
        local d = self.dirty_rect
        local x1 = math.min(d.x, rx)
        local y1 = math.min(d.y, ry)
        local x2 = math.max(d.x + d.w, rx + rw)
        local y2 = math.max(d.y + d.h, ry + rh)
        self.dirty_rect = { x = x1, y = y1, w = x2 - x1, h = y2 - y1 }
    end

    local elapsed = math.max(0, now - (self.first_dirty_ts or now))
    local remaining = math.max(0, self.max_wait_sec - elapsed)
    local delay = math.min(self.coalesce_sec, remaining)

    self:_unschedule()

    if delay <= 0 then
        self:flushNow()
        return true
    end

    local ui = self:_getUIManager()
    if type(ui) == "table" and type(ui.scheduleIn) == "function" then
        self.scheduled_fn = self._timer_cb
        self.scheduled_delay = delay
        ui:scheduleIn(delay, self.scheduled_fn)
    end
    return true
end

function CoverRefreshCoalescer:flushNow()
    self:_unschedule()
    local raw_rect = self.dirty_rect
    self.dirty_rect = nil
    self.first_dirty_ts = nil
    if raw_rect ~= nil then
        local geom_rect = Theme.newGeom(raw_rect.x, raw_rect.y, raw_rect.w, raw_rect.h)
        if type(self.on_flush) == "function" then
            self.on_flush(geom_rect)
        end
        return geom_rect
    end
    return nil
end

function CoverRefreshCoalescer:cancel()
    self:_unschedule()
    self.dirty_rect = nil
    self.first_dirty_ts = nil
end

function CoverRefreshCoalescer:hasPending()
    return self.dirty_rect ~= nil
end

function CoverRefreshCoalescer:getPendingRect()
    if not self.dirty_rect then
        return nil
    end
    return {
        x = self.dirty_rect.x,
        y = self.dirty_rect.y,
        w = self.dirty_rect.w,
        h = self.dirty_rect.h,
    }
end

Widgets.CoverRefreshCoalescer = CoverRefreshCoalescer

-- ============================================================================
-- 4. StaticGrid (Strict 3-element cards, explicit Blitbuffer :free(), zero empty rows)
-- ============================================================================

local GridCard = Theme.BaseWidget:extend{
    item = nil,
    item_key = nil,
    index = 1,
    row = 1,
    col = 1,
    cover_bb = nil,
    placeholder = nil,
    badge_text = "",
    local_state = Theme.LOCAL_STATES.NONE,
    title_text = "",
    text_scale = 1.0,
    screen = nil,
    on_select = nil,
    on_hold = nil,
    radius = Theme.RADIUS,
    is_focusable = true,
    focusable = true,
    focused = false,
}

function GridCard:init()
    self.radius = Theme.RADIUS
    self.is_focusable = true
    self.focusable = true
    self.text_scale = Theme.clampTextScale(self.text_scale)
    Theme.bindTapHoldGestures(self)
end

function GridCard:getSize()
    return self.dimen and self.dimen:copy() or Theme.newGeom(0, 0, self.card_w or 0, self.card_h or 0)
end

function GridCard:onFocus()
    self.focused = true
    return true
end

function GridCard:onUnfocus()
    self.focused = false
    return true
end

function GridCard:onTap(_ges)
    if type(self.on_select) == "function" then
        self.on_select(self.item, self.index, self)
    end
    return true
end

-- KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function GridCard:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function GridCard:onHold(_ges)
    if type(self.on_hold) == "function" then
        self.on_hold(self.item, self.index, self)
        return true
    end
    return false
end

function GridCard:onHoldSelect(arg, ges)
    return self:onHold(Theme.extractGesture(arg, ges))
end

function GridCard:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local cw = self.cover_w
    local ch = self.cover_h
    local th = self.title_h
    local scr = self.screen
    local surface = Theme.surface(scr)
    local ink = Theme.ink(scr)
    local accent_bg = Theme.accentBg(scr)
    local accent_ink = Theme.accentInk(scr)
    self.dimen = Theme.newGeom(rx, ry, self.card_w, self.card_h)
    self.cover_rect = Theme.newGeom(rx, ry, cw, ch)

    -- Element 1: 7:10 cover Blitbuffer OR 1px dashed placeholder box
    Theme.paintRect(bb, rx, ry, cw, ch, surface)
    local blit_fn = Theme.getMethod(bb, "blitFrom")
    if type(self.cover_bb) ~= "nil" and self.cover_bb ~= false and blit_fn then
        local get_w = Theme.getMethod(self.cover_bb, "getWidth")
        local get_h = Theme.getMethod(self.cover_bb, "getHeight")
        local src_w = get_w and get_w(self.cover_bb) or cw
        local src_h = get_h and get_h(self.cover_bb) or ch
        local draw_w = math.min(cw, math.max(1, src_w))
        local draw_h = math.min(ch, math.max(1, src_h))
        local dst_x = rx + math.floor((cw - draw_w) / 2)
        local dst_y = ry + math.floor((ch - draw_h) / 2)
        local src_x = math.max(0, math.floor((src_w - draw_w) / 2))
        local src_y = math.max(0, math.floor((src_h - draw_h) / 2))
        blit_fn(bb, self.cover_bb, dst_x, dst_y, src_x, src_y, draw_w, draw_h)
        -- Zero-copy in-place framebuffer invert compensation (0 B alloc; never mutate cover_bb).
        Theme.applyMediaInvertCompensation(bb, { x = dst_x, y = dst_y, w = draw_w, h = draw_h }, scr)
        Theme.paintBorder(bb, rx, ry, cw, ch, Theme.BORDER_THIN, ink)
    elseif self.placeholder then
        local prev_ps = self.placeholder.screen
        if type(scr) ~= "nil" then
            self.placeholder.screen = scr
        end
        self.placeholder:paintTo(bb, rx, ry)
        self.placeholder.screen = prev_ps
    end

    -- Element 2: Single compact bottom-right badge inside cover bounds (drawn AFTER invert compensation)
    if type(self.badge_text) == "string" and self.badge_text ~= "" then
        local badge_pt = Theme.scaleFont(12, self.text_scale)
        local tw, text_h = Theme.measureText(self.badge_text, badge_pt, true)
        local bw = math.min(math.max(24, cw - 8), tw + 12)
        local bh = math.min(math.max(18, math.floor(ch * 0.25)), text_h + 6)
        local bx = rx + cw - bw - 3
        local by = ry + ch - bh - 3
        Theme.paintRect(bb, bx - 1, by - 1, bw + 2, bh + 2, surface)
        Theme.paintRect(bb, bx, by, bw, bh, accent_bg)
        Theme.paintText(bb, bx + 2, by, math.max(1, bw - 4), bh, self.badge_text, badge_pt, {
            fg = accent_ink,
            bg = accent_bg,
            bold = true,
            align = "center",
        })
    end

    -- Element 3: 2-line bold centered title below cover (zero progress bar, zero author, zero rating)
    if th > 0 then
        local title_pt = Theme.scaleFont(14, self.text_scale)
        Theme.paintRect(bb, rx, ry + ch, self.card_w, th, surface)
        Theme.paintText(bb, rx + 2, ry + ch + 3, math.max(1, self.card_w - 4), math.max(1, th - 4), self.title_text, title_pt, {
            fg = ink,
            bg = surface,
            bold = true,
            align = "center",
            multiline = true,
        })
    end

    if self.focused then
        Theme.paintBorder(bb, rx, ry, self.card_w, self.card_h, Theme.BORDER_THICK, ink)
    end
end

Widgets.GridCard = GridCard

local function extractItemKey(item, idx)
    if type(item) == "table" then
        if item.key ~= nil then
            return tostring(item.key)
        end
        if item.id ~= nil then
            return tostring(item.id)
        end
        if item.book_id ~= nil then
            return tostring(item.book_id)
        end
        if item.series_id ~= nil then
            return tostring(item.series_id)
        end
    end
    return tostring(idx)
end

local function extractItemTitle(item)
    if type(item) ~= "table" then
        return ""
    end
    local title = item.title or item.name
    if (title == nil or title == "") and type(item.metadata) == "table" then
        title = item.metadata.title
    end
    return tostring(title or "")
end

local StaticGrid = Theme.BaseWidget:extend{
    items = nil,
    layout = nil,
    text_scale = 1.0,
    screen = nil,
    on_select = nil,
    on_hold = nil,
    on_flush_dirty = nil,
    ui_manager = nil,
    clock = nil,
    radius = Theme.RADIUS,
    is_focusable = false,
}

function StaticGrid:init()
    self.radius = Theme.RADIUS
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self._origin_x = 0
    self._origin_y = 0
    self._covers = {}
    self._card_by_key = {}
    self.cards = {}
    self.coalescer = CoverRefreshCoalescer.new({
        ui_manager = self.ui_manager,
        clock = self.clock,
        on_flush = function(merged_rect)
            if type(self.on_flush_dirty) == "function" then
                self.on_flush_dirty(merged_rect, self)
            else
                local ui = self.ui_manager or defaultUIManager()
                if type(ui) == "table" and type(ui.setDirty) == "function" then
                    ui:setDirty(self.show_parent or "all", "ui", Theme.newGeom(
                        merged_rect.x, merged_rect.y, merged_rect.w, merged_rect.h
                    ))
                end
            end
        end,
    })

    local initial_items = self.items or {}
    local initial_layout = self.layout or Widgets.computeGridLayout(Theme.getScreenMetrics(), "standard", {
        text_scale = self.text_scale,
    })
    self:setItems(initial_items, initial_layout)
    Theme.bindTapHoldGestures(self)
end

-- explicitly free every owned cover Blitbuffer once and cancel pending refresh timers.
function StaticGrid:freeCovers()
    if self.coalescer then
        self.coalescer:cancel()
    end
    local freed = {}
    if type(self._covers) == "table" then
        for key, bb in pairs(self._covers) do
            if type(bb) ~= "nil" and bb ~= false and not freed[bb] then
                freed[bb] = true
                Theme.safeFree(bb)
            end
            self._covers[key] = nil
        end
    end
    if type(self.cards) == "table" then
        for i = 1, #self.cards do
            local card = self.cards[i]
            if card and type(card.cover_bb) ~= "nil" and card.cover_bb ~= false then
                if not freed[card.cover_bb] then
                    freed[card.cover_bb] = true
                    Theme.safeFree(card.cover_bb)
                end
                card.cover_bb = nil
            end
        end
    end
end

function StaticGrid:_computeCardPosition(row, col)
    local l = self.layout
    local cx = self._origin_x + l.pad_x + (col - 1) * (l.card_w + l.gap_x)
    local cy = self._origin_y + l.pad_y + (row - 1) * (l.card_h + l.gap_y)
    return cx, cy
end

function StaticGrid:setItems(items, layout)
    -- Always release previous page covers & pending dirty timers before rebuilding cards.
    self:freeCovers()

    if type(layout) == "table" then
        self.layout = layout
    elseif not self.layout then
        self.layout = Widgets.computeGridLayout(Theme.getScreenMetrics(), "standard", {
            text_scale = self.text_scale,
        })
    end

    local l = self.layout
    self.items = type(items) == "table" and items or {}
    self.cards = {}
    self._card_by_key = {}

    local max_visible = math.min(#self.items, l.page_size or (l.cols * l.rows))
    for idx = 1, max_visible do
        local item = self.items[idx]
        local row = math.floor((idx - 1) / l.cols) + 1
        local col = ((idx - 1) % l.cols) + 1
        local cx, cy = self:_computeCardPosition(row, col)
        local key = extractItemKey(item, idx)
        local badge, local_state = Theme.formatItemBadge(item)
        local card = GridCard:new{
            item = item,
            item_key = key,
            index = idx,
            row = row,
            col = col,
            card_w = l.card_w,
            card_h = l.card_h,
            cover_w = l.cover_w,
            cover_h = l.cover_h,
            title_h = l.title_h,
            dimen = Theme.newGeom(cx, cy, l.card_w, l.card_h),
            cover_rect = Theme.newGeom(cx, cy, l.cover_w, l.cover_h),
            placeholder = DashedPlaceholderBox:new{
                width = l.cover_w,
                height = l.cover_h,
                text = "",
                text_scale = self.text_scale,
                screen = self.screen,
            },
            badge_text = badge,
            local_state = local_state,
            title_text = extractItemTitle(item),
            text_scale = self.text_scale,
            screen = self.screen,
            on_select = self.on_select,
            on_hold = self.on_hold,
        }
        self.cards[idx] = card
        self._card_by_key[key] = card
    end

    self._size = Theme.newGeom(0, 0, l.content_w or l.total_w, l.content_h or l.total_h)
    self.dimen = Theme.newGeom(self._origin_x, self._origin_y, self._size.w, self._size.h)
end

-- replace old Blitbuffer with explicit :free(); immediately :free() stale/off-page covers.
function StaticGrid:setCoverBlitbuffer(item_key, bb)
    local key = tostring(item_key)
    local card = self._card_by_key[key]
    if not card then
        -- Cover arrived late after page turn or tab switch: free immediately to prevent leak.
        Theme.safeFree(bb)
        return false
    end

    local old_bb = card.cover_bb
    if type(old_bb) ~= "nil" and old_bb ~= false and (type(bb) == "nil" or bb == false or old_bb ~= bb) then
        Theme.safeFree(old_bb)
    end
    card.cover_bb = bb
    self._covers[key] = bb

    local dirty = card.cover_rect or card.dimen
    if dirty then
        self.coalescer:markDirty({
            x = dirty.x,
            y = dirty.y,
            w = dirty.w,
            h = dirty.h,
        })
    end
    return true
end

function StaticGrid:getSize()
    if not self._size then
        local l = self.layout
        self._size = Theme.newGeom(0, 0, l.content_w or l.total_w, l.content_h or l.total_h)
    end
    return self._size:copy()
end

-- Guaranteed FocusManager compatibility: NEVER produces any empty row.
function StaticGrid:getFocusLayout()
    local focus_rows = {}
    if #self.cards == 0 then
        return focus_rows
    end
    local cols = self.layout and self.layout.cols or 1
    local cur_row = {}
    for i = 1, #self.cards do
        local card = self.cards[i]
        if card and card.is_focusable then
            cur_row[#cur_row + 1] = card
            if #cur_row == cols then
                focus_rows[#focus_rows + 1] = cur_row
                cur_row = {}
            end
        end
    end
    if #cur_row > 0 then
        focus_rows[#focus_rows + 1] = cur_row
    end
    return focus_rows
end

function StaticGrid:findCardAt(point)
    if type(point) ~= "table" then
        return nil
    end
    for i = 1, #self.cards do
        local card = self.cards[i]
        if card and Theme.rectContainsPoint(card.dimen, point) then
            return card
        end
    end
    return nil
end

function StaticGrid:onTap(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    local card = self:findCardAt(ev.pos)
    if card then
        return card:onTap(ev)
    end
    return false
end

-- KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function StaticGrid:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function StaticGrid:onHold(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    local card = self:findCardAt(ev.pos)
    if card then
        return card:onHold(ev)
    end
    return false
end

function StaticGrid:onHoldSelect(arg, ges)
    return self:onHold(Theme.extractGesture(arg, ges))
end

function StaticGrid:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    self._origin_x = rx
    self._origin_y = ry
    local sz = self:getSize()
    local scr = self.screen
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, Theme.surface(scr))

    for i = 1, #self.cards do
        local card = self.cards[i]
        local cx, cy = self:_computeCardPosition(card.row, card.col)
        if type(scr) ~= "nil" then
            card.screen = scr
        end
        card:paintTo(bb, cx, cy)
    end
end

function StaticGrid:free()
    self:freeCovers()
end

function StaticGrid:onCloseWidget()
    self:freeCovers()
end

Widgets.StaticGrid = StaticGrid

-- ============================================================================
-- 5. EinkPagerBar ([上一页] [第 X / Y 页] [下一页])
-- ============================================================================

local EinkPagerBar = Theme.BaseWidget:extend{
    page = 1,
    total_pages = 1,
    width = 600,
    height = nil,
    text_scale = 1.0,
    screen = nil,
    on_prev = nil,
    on_next = nil,
    on_jump = nil,
    radius = Theme.RADIUS,
    is_focusable = false,
}

function EinkPagerBar:init()
    self.radius = Theme.RADIUS
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.width = math.max(180, math.floor(tonumber(self.width) or 600))

    local this = self
    self.prev_button = Theme.MonoButton:new{
        text = _("上一页"),
        text_scale = self.text_scale,
        enabled = false,
        screen = self.screen,
        callback = function()
            if this.page > 1 and type(this.on_prev) == "function" then
                this.on_prev(this.page - 1, this)
            end
        end,
    }
    self.page_button = Theme.MonoButton:new{
        text = "",
        text_scale = self.text_scale,
        enabled = true,
        bold = true,
        screen = self.screen,
        callback = function()
            if type(this.on_jump) == "function" then
                this.on_jump(this.page, this.total_pages, this)
            end
        end,
    }
    self.next_button = Theme.MonoButton:new{
        text = _("下一页"),
        text_scale = self.text_scale,
        enabled = false,
        screen = self.screen,
        callback = function()
            if this.page < this.total_pages and type(this.on_next) == "function" then
                this.on_next(this.page + 1, this)
            end
        end,
    }

    self:setPage(self.page, self.total_pages)
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function EinkPagerBar:_recomputeSize()
    local btn_h = math.max(
        self.prev_button:getSize().h,
        self.page_button:getSize().h,
        self.next_button:getSize().h
    )
    local pad_v = math.floor(8 * self.text_scale + 0.5)
    local h = math.floor(self.height or (btn_h + 2 * pad_v + Theme.BORDER_THIN))
    self._size = Theme.newGeom(0, 0, self.width, math.max(40, h))
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function EinkPagerBar:getSize()
    if not self._size then
        self:_recomputeSize()
    end
    return self._size:copy()
end

function EinkPagerBar:setPage(page, total_pages)
    local tp = math.max(1, math.floor(tonumber(total_pages) or self.total_pages or 1))
    local p = math.max(1, math.min(tp, math.floor(tonumber(page) or 1)))
    self.page = p
    self.total_pages = tp

    self.prev_button:setText(_("上一页"))
    self.prev_button:setEnabled(p > 1)
    self.next_button:setText(_("下一页"))
    self.next_button:setEnabled(p < tp)
    self.page_button:setEnabled(true)
    self.page_button:setText(string.format(_("第 %d / %d 页"), p, tp))
end

-- Guaranteed to return a non-empty button row (page_button is always focusable).
function EinkPagerBar:getFocusRow()
    local row = {}
    if self.prev_button and self.prev_button.is_focusable then
        row[#row + 1] = self.prev_button
    end
    if self.page_button and self.page_button.is_focusable then
        row[#row + 1] = self.page_button
    end
    if self.next_button and self.next_button.is_focusable then
        row[#row + 1] = self.next_button
    end
    return row
end

function EinkPagerBar:getFocusLayout()
    local row = self:getFocusRow()
    if type(row) == "table" and #row > 0 then
        return { row }
    end
    return {}
end

function EinkPagerBar:onTap(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    local buttons = { self.prev_button, self.page_button, self.next_button }
    for i = 1, #buttons do
        local btn = buttons[i]
        if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
            return btn:onTap(ev)
        end
    end
    return false
end

-- KOReader onTapSelect receives (_arg, ges) two-arg signature.
function EinkPagerBar:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function EinkPagerBar:paintTo(bb, x, y)
    local sz = self:getSize()
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local scr = self.screen
    local surface = Theme.surface(scr)
    local ink = Theme.ink(scr)
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, surface)
    Theme.paintRect(bb, rx, ry, sz.w, Theme.BORDER_THIN, ink)

    local pad_x = math.floor(12 * self.text_scale + 0.5)
    local gap = 8
    local inner_w = math.max(60, sz.w - 2 * pad_x - 2 * gap)
    local side_w = math.max(56, math.floor(inner_w * 0.28))
    local mid_w = math.max(60, inner_w - 2 * side_w)
    local btn_h = math.max(28, sz.h - Theme.BORDER_THIN - 12)
    local btn_y = ry + Theme.BORDER_THIN + math.floor((sz.h - Theme.BORDER_THIN - btn_h) / 2)

    self.prev_button.screen = scr
    self.prev_button.width = side_w
    self.prev_button.height = btn_h
    self.prev_button:_recomputeSize()

    self.page_button.screen = scr
    self.page_button.width = mid_w
    self.page_button.height = btn_h
    self.page_button:_recomputeSize()

    self.next_button.screen = scr
    self.next_button.width = side_w
    self.next_button.height = btn_h
    self.next_button:_recomputeSize()

    local x1 = rx + pad_x
    local x2 = x1 + side_w + gap
    local x3 = x2 + mid_w + gap
    self.prev_button:paintTo(bb, x1, btn_y)
    self.page_button:paintTo(bb, x2, btn_y)
    self.next_button:paintTo(bb, x3, btn_y)
end

Widgets.EinkPagerBar = EinkPagerBar

return Widgets
