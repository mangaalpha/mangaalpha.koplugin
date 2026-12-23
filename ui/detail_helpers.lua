--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Pure helpers, offline UI primitive fallbacks, dependency resolvers, and
KOReader widget-tree builders shared by ui/detail_view.lua (UD-05).
--]]--

-- INVARIANT(§1.1, §1.4, §1.6)

local Util = {}
local Fallback = {}

function Util.tryRequire(name)
    local ok, mod = pcall(require, name)
    if ok and mod ~= nil then
        return mod
    end
    return nil
end

local function resolveLfs()
    local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_ko_lfs and type(ko_lfs) == "table" then
        return ko_lfs
    end
    local ok_std_lfs, std_lfs = pcall(require, "lfs")
    if ok_std_lfs and type(std_lfs) == "table" then
        return std_lfs
    end
    return nil
end

local FallbackFocusManagerBase = {}
FallbackFocusManagerBase.__index = FallbackFocusManagerBase

function FallbackFocusManagerBase:extend(subclass)
    subclass = type(subclass) == "table" and subclass or {}
    subclass.__index = subclass
    setmetatable(subclass, { __index = self })
    return subclass
end

function FallbackFocusManagerBase:_init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    self.key_events = self.key_events or {}
end

function FallbackFocusManagerBase:new(o)
    o = type(o) == "table" and o or {}
    setmetatable(o, self)
    if type(o._init) == "function" then
        o:_init()
    end
    if type(o.init) == "function" then
        o:init()
    end
    return o
end

function FallbackFocusManagerBase:init()
    self.layout = self.layout or {}
end

function FallbackFocusManagerBase:getSize()
    return self.dimen or { x = 0, y = 0, w = 1072, h = 1448 }
end

function FallbackFocusManagerBase:paintTo(_bb, _x, _y)
    return
end

function FallbackFocusManagerBase:onCloseWidget()
    return
end

local function resolveFocusManagerBase()
    local base = Util.tryRequire("ui/widget/focusmanager")
    if type(base) == "table" and type(base.extend) == "function" then
        return base
    end
    return FallbackFocusManagerBase
end

-- ============================================================================
-- Pure-Lua Utilities (UTF-8 truncation, timestamp parsing, book normalization)
-- ============================================================================

function Util.trim(str)
    if type(str) ~= "string" then
        return ""
    end
    return (str:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Util.normalizeWhitespace(str)
    if type(str) ~= "string" then
        return ""
    end
    return Util.trim((str:gsub("[\r\n\t]+", " "):gsub("  +", " ")))
end

function Util.utf8CharLen(byte)
    if byte < 0x80 then
        return 1
    elseif byte < 0xE0 then
        return 2
    elseif byte < 0xF0 then
        return 3
    end
    return 4
end

function Util.truncateUtf8(str, max_chars)
    if type(str) ~= "string" or str == "" then
        return "", false
    end
    if type(max_chars) ~= "number" or max_chars < 1 then
        return "", true
    end
    local pos = 1
    local len = #str
    local count = 0
    while pos <= len do
        local b = str:byte(pos)
        local step = Util.utf8CharLen(b)
        count = count + 1
        if count > max_chars then
            local cut = math.max(1, pos - 1)
            return str:sub(1, cut) .. "…", true
        end
        pos = pos + step
    end
    return str, false
end

function Util.formatSynopsisPreview(raw_synopsis, line_chars)
    local clean = Util.normalizeWhitespace(raw_synopsis)
    if clean == "" then
        return "", false
    end
    local max_per_line = math.max(16, math.floor(tonumber(line_chars) or 36))
    local max_total = max_per_line * 2
    return Util.truncateUtf8(clean, max_total)
end

local function daysFromCivil(y, m, d)
    if m <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m > 2) and (m - 3) or (m + 9)
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

function Util.parseTimestampSec(val)
    if type(val) == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            return nil
        end
        if val > 1e12 then
            return val / 1000
        end
        return val
    end
    if type(val) ~= "string" or val == "" then
        return nil
    end
    local as_num = tonumber(val)
    if as_num then
        if as_num > 1e12 then
            return as_num / 1000
        end
        return as_num
    end
    local ys, ms, ds, hs, mins, secs, rest =
        val:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
    if not ys then
        return nil
    end
    local frac_sec = 0
    local frac_str, after_frac = rest:match("^(%.%d+)(.*)$")
    if frac_str then
        frac_sec = tonumber("0" .. frac_str) or 0
        rest = after_frac
    end
    local offset_sec = 0
    if rest ~= "" and rest ~= "Z" and rest ~= "z" then
        local sign, tzh, tzm = rest:match("^([+-])(%d%d):?(%d%d)$")
        if not sign then
            return nil
        end
        offset_sec = tonumber(tzh) * 3600 + tonumber(tzm) * 60
        if sign == "+" then
            offset_sec = -offset_sec
        end
    end
    local days = daysFromCivil(tonumber(ys), tonumber(ms), tonumber(ds))
    return days * 86400 + tonumber(hs) * 3600 + tonumber(mins) * 60 + tonumber(secs) + frac_sec + offset_sec
end

function Util.fileNonEmpty(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local lfs = resolveLfs()
    if lfs then
        local attr = lfs.attributes(path)
        return attr ~= nil and attr.mode == "file" and (attr.size or 0) > 0
    end
    local fh = io.open(path, "rb")
    if not fh then
        return false
    end
    local sz = fh:seek("end") or 0
    fh:close()
    return sz > 0
end

function Util.getReadProgress(book)
    if type(book) ~= "table" then
        return nil
    end
    local rp = book.read_progress or book.readProgress
    if type(rp) == "table" then
        return rp
    end
    if type(book.raw) == "table" then
        local raw_rp = book.raw.read_progress or book.raw.readProgress
        if type(raw_rp) == "table" then
            return raw_rp
        end
    end
    return nil
end

function Util.getBookReadStatus(book)
    if type(book) ~= "table" then
        return "UNREAD", nil
    end
    local rp = Util.getReadProgress(book)
    local explicit = book.read_status or book.readStatus
    if explicit == nil and type(book.raw) == "table" then
        explicit = book.raw.read_status or book.raw.readStatus
    end
    local upper_status = type(explicit) == "string" and explicit:upper() or nil

    if (rp and rp.completed == true) or upper_status == "READ" or upper_status == "COMPLETED" then
        return "READ", nil
    end

    local page = rp and tonumber(rp.page) or 0
    if (rp and page > 0) or upper_status == "IN_PROGRESS" then
        local ts = nil
        if rp then
            local t1 = Util.parseTimestampSec(rp.readDate or rp.read_date)
            local t2 = Util.parseTimestampSec(rp.lastModified or rp.last_modified)
            local t3 = Util.parseTimestampSec(rp.updated_at or rp.client_ts)
            ts = t1
            if t2 and (not ts or t2 > ts) then
                ts = t2
            end
            if t3 and (not ts or t3 > ts) then
                ts = t3
            end
        end
        return "IN_PROGRESS", ts
    end

    return "UNREAD", nil
end

function Util.isContiguousArray(tbl)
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
    return count == max_idx, max_idx
end

function Util.appendNonEmptyRows(dst, rows)
    if type(rows) ~= "table" then
        return
    end
    for i = 1, #rows do
        local row = rows[i]
        if type(row) == "table" then
            local clean_row = {}
            for j = 1, #row do
                if row[j] ~= nil then
                    clean_row[#clean_row + 1] = row[j]
                end
            end
            if #clean_row > 0 then
                dst[#dst + 1] = clean_row
            end
        end
    end
end

function Util.freeBlitbuffer(bb)
    if type(bb) == "nil" then
        return
    end
    if type(bb) == "table" and (bb.freed == true or bb._freed == true) then
        return
    end
    local ok_fn, free_fn = pcall(function()
        return bb.free
    end)
    if ok_fn and type(free_fn) == "function" then
        pcall(free_fn, bb)
    end
end

function Util.extractSeriesTitle(series, fallback_id)
    if type(series) == "table" then
        local meta = type(series.metadata) == "table" and series.metadata or nil
        local title = (meta and (meta.title or meta.name))
            or series.title
            or series.name
        if type(title) == "string" and Util.trim(title) ~= "" then
            return Util.trim(title)
        end
    end
    return tostring(fallback_id or "")
end

function Util.extractSeriesSynopsis(series)
    if type(series) ~= "table" then
        return ""
    end
    local meta = type(series.metadata) == "table" and series.metadata or nil
    local books_meta = type(series.booksMetadata) == "table" and series.booksMetadata or nil
    local raw = (meta and meta.summary)
        or series.summary
        or series.description
        or (books_meta and books_meta.summary)
        or ""
    if type(raw) ~= "string" then
        return ""
    end
    return Util.trim(raw)
end

function Util.extractSeriesCounts(series, books, total_elements)
    local total = nil
    local read = nil
    if type(series) == "table" then
        total = tonumber(series.booksCount or series.books_count or series.totalBooks)
        read = tonumber(series.booksReadCount or series.books_read_count or series.readBooksCount)
    end
    if total == nil then
        if type(total_elements) == "number" and total_elements >= 0 then
            total = total_elements
        elseif type(books) == "table" then
            total = #books
        else
            total = 0
        end
    end
    if read == nil then
        local counted = 0
        if type(books) == "table" then
            for i = 1, #books do
                if Util.getBookReadStatus(books[i]) == "READ" then
                    counted = counted + 1
                end
            end
        end
        read = counted
    end
    return math.max(0, math.floor(total)), math.max(0, math.floor(read))
end

function Util.normalizeVersionEntry(raw_ver)
    if type(raw_ver) ~= "table" then
        return nil
    end
    local sid = raw_ver.series_id or raw_ver.seriesId or raw_ver.id
    if sid == nil or tostring(sid) == "" then
        return nil
    end
    local sid_str = tostring(sid)
    local label = raw_ver.libraryName
        or raw_ver.library_name
        or raw_ver.versionName
        or raw_ver.version_name
        or raw_ver.label
        or raw_ver.name
        or raw_ver.title
        or sid_str
    return {
        series_id = sid_str,
        id = sid_str,
        library_id = raw_ver.library_id or raw_ver.libraryId,
        library_name = raw_ver.libraryName or raw_ver.library_name,
        label = tostring(label),
        books_count = tonumber(raw_ver.booksCount or raw_ver.books_count),
        raw = raw_ver,
    }
end

function Util.normalizeVersionsList(data)
    local list = nil
    if type(data) == "table" then
        if type(data.versions) == "table" then
            list = data.versions
        elseif type(data.items) == "table" then
            list = data.items
        elseif type(data.content) == "table" then
            list = data.content
        else
            list = data
        end
    end
    local out = {}
    if type(list) == "table" then
        for i = 1, #list do
            local entry = Util.normalizeVersionEntry(list[i])
            if entry then
                out[#out + 1] = entry
            end
        end
    end
    return out
end

function Util.normalizeBook(raw_book, fallback_series_id, theme)
    if type(raw_book) ~= "table" then
        return nil
    end
    local meta = type(raw_book.metadata) == "table" and raw_book.metadata or {}
    local media = type(raw_book.media) == "table" and raw_book.media or {}
    local rp = raw_book.read_progress or raw_book.readProgress
    local id = raw_book.id ~= nil and tostring(raw_book.id) or ""
    local sid = raw_book.series_id or raw_book.seriesId or fallback_series_id
    if sid ~= nil then
        sid = tostring(sid)
    end
    local title = meta.title or raw_book.title or raw_book.name or id
    local number = meta.numberSort or meta.number or raw_book.number
    local media_profile = media.mediaProfile
        or media.profile
        or raw_book.media_profile
        or raw_book.mediaProfile
        or ""
    local pages_count = tonumber(
        media.pagesCount or media.pages_count or raw_book.pages_count or raw_book.pagesCount
    ) or 0
    local local_state = raw_book.local_state or "none"

    local item = {
        id = id,
        cover_key = id,
        series_id = sid,
        kind = "book",
        title = tostring(title),
        number = number,
        media_profile = tostring(media_profile),
        pages_count = pages_count,
        read_progress = rp,
        local_state = local_state,
        raw = raw_book,
    }
    if theme and type(theme.formatItemBadge) == "function" then
        item.badge = theme.formatItemBadge(item)
    else
        item.badge = Fallback.formatItemBadge(item)
    end
    return item
end

-- ============================================================================
-- Lightweight Fallbacks for Parallel Track-1 UI Primitives (ui/theme, widgets, modal_sheet)
-- ============================================================================

function Fallback.clampTextScale(s)
    local n = tonumber(s) or 1.0
    if n < 0.85 then
        return 0.85
    end
    if n > 1.50 then
        return 1.50
    end
    return n
end

function Fallback.scaleFont(pt, s)
    return math.max(8, math.floor((tonumber(pt) or 16) * Fallback.clampTextScale(s) + 0.5))
end

function Fallback.getScreenMetrics(screen)
    local w, h, dpi = 1072, 1448, 300
    if type(screen) == "table" then
        if type(screen.getWidth) == "function" then
            w = tonumber(screen:getWidth()) or w
        end
        if type(screen.getHeight) == "function" then
            h = tonumber(screen:getHeight()) or h
        end
        if type(screen.getDPI) == "function" then
            dpi = tonumber(screen:getDPI()) or dpi
        end
    end
    if dpi <= 0 then
        dpi = 300
    end
    return {
        w = w,
        h = h,
        dpi = dpi,
        is_landscape = w > h,
        inch_w = w / dpi,
        inch_h = h / dpi,
    }
end

function Fallback.formatItemBadge(item)
    if type(item) ~= "table" then
        return ""
    end
    local rp = item.read_progress or item.readProgress
    local pages = tonumber(item.pages_count) or 0
    local profile = type(item.media_profile) == "string" and item.media_profile:upper() or ""
    if type(rp) == "table" and rp.completed == true then
        return profile == "EPUB" and "EPUB · 已读" or "已读"
    end
    if type(rp) == "table" and tonumber(rp.page) and tonumber(rp.page) > 0 then
        if pages > 0 then
            return string.format("%d/%d", math.floor(tonumber(rp.page)), math.floor(pages))
        end
        return string.format("P.%d", math.floor(tonumber(rp.page)))
    end
    if profile == "EPUB" then
        return "EPUB"
    end
    if pages > 0 then
        return string.format("%dP", math.floor(pages))
    end
    return ""
end

local function makeSimpleWidgetClass(kind)
    local cls = { _kind = kind }
    cls.__index = cls
    function cls:new(o)
        o = type(o) == "table" and o or {}
        o._kind = kind
        return setmetatable(o, self)
    end
    function cls:getSize()
        return { w = self.width or 120, h = self.height or 44 }
    end
    function cls:paintTo()
        return
    end
    function cls:tap()
        if self.enabled == false then
            return false
        end
        if type(self.callback) == "function" then
            self.callback()
            return true
        end
        return false
    end
    return cls
end

Fallback.MonoButton = makeSimpleWidgetClass("MonoButton")
Fallback.MonoChip = makeSimpleWidgetClass("MonoChip")
Fallback.MonoToggleRow = makeSimpleWidgetClass("MonoToggleRow")
Fallback.MonoHeader = makeSimpleWidgetClass("MonoHeader")
Fallback.MonoDialog = makeSimpleWidgetClass("MonoDialog")

function Fallback.computeGridLayout(metrics, grid_density, opts)
    opts = type(opts) == "table" and opts or {}
    local w = (metrics and metrics.w) or 1072
    local h = (metrics and metrics.h) or 1448
    local avail_h = tonumber(opts.avail_h) or math.max(300, h - 280)
    local cols = 3
    if grid_density == "large" then
        cols = 2
    elseif grid_density == "compact" then
        cols = 4
    end
    if metrics and metrics.is_landscape and cols < 4 then
        cols = cols + 1
    end
    local pad_x = 16
    local pad_y = 12
    local gap_x = 12
    local gap_y = 12
    local title_h = 44
    local card_w = math.max(80, math.floor((w - pad_x * 2 - gap_x * (cols - 1)) / cols))
    local cover_w = card_w - 4
    local cover_h = math.floor(cover_w * 1.42)
    local card_h = cover_h + title_h
    local rows = math.max(1, math.floor((avail_h - pad_y * 2 + gap_y) / (card_h + gap_y)))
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

local FallbackStaticGrid = {}
FallbackStaticGrid.__index = FallbackStaticGrid

function FallbackStaticGrid:new(o)
    o = type(o) == "table" and o or {}
    o.items = o.items or {}
    o._covers = {}
    return setmetatable(o, self)
end

function FallbackStaticGrid:setItems(items, layout)
    self.items = type(items) == "table" and items or {}
    if layout ~= nil then
        self.layout = layout
    end
end

function FallbackStaticGrid:setCoverBlitbuffer(key, bb)
    if key == nil then
        return
    end
    local prev = self._covers[key]
    if type(prev) ~= "nil" and prev ~= bb then
        Util.freeBlitbuffer(prev)
    end
    self._covers[key] = bb
end

function FallbackStaticGrid:freeCovers()
    for k, bb in pairs(self._covers) do
        Util.freeBlitbuffer(bb)
        self._covers[k] = nil
    end
end

function FallbackStaticGrid:getFocusLayout()
    local rows = {}
    local cols = (type(self.layout) == "table" and tonumber(self.layout.cols)) or 3
    if cols < 1 then
        cols = 1
    end
    local current_row = {}
    for i = 1, #self.items do
        local item = self.items[i]
        current_row[#current_row + 1] = {
            _kind = "GridCell",
            item = item,
            index = i,
            tap = function()
                if type(self.on_select) == "function" then
                    self.on_select(item, i)
                end
            end,
        }
        if #current_row >= cols then
            rows[#rows + 1] = current_row
            current_row = {}
        end
    end
    if #current_row > 0 then
        rows[#rows + 1] = current_row
    end
    return rows
end

function FallbackStaticGrid:getSize()
    local l = self.layout or {}
    return { w = l.card_w and (l.card_w * (l.cols or 3)) or 800, h = l.card_h and (l.card_h * (l.rows or 2)) or 600 }
end

function FallbackStaticGrid:paintTo()
    return
end

Fallback.StaticGrid = FallbackStaticGrid

local FallbackPagerBar = {}
FallbackPagerBar.__index = FallbackPagerBar

function FallbackPagerBar:new(o)
    o = type(o) == "table" and o or {}
    o.page = o.page or 1
    o.total_pages = o.total_pages or 1
    o.prev_button = Fallback.MonoButton:new{
        text = "上一页",
        enabled = o.page > 1,
        callback = o.on_prev,
    }
    o.jump_button = Fallback.MonoButton:new{
        text = string.format("第 %d / %d 页", o.page, o.total_pages),
        enabled = o.total_pages > 1,
        callback = o.on_jump,
    }
    o.next_button = Fallback.MonoButton:new{
        text = "下一页",
        enabled = o.page < o.total_pages,
        callback = o.on_next,
    }
    return setmetatable(o, self)
end

function FallbackPagerBar:getFocusLayout()
    return { { self.prev_button, self.jump_button, self.next_button } }
end

function FallbackPagerBar:getSize()
    return { w = self.width or 800, h = 56 }
end

function FallbackPagerBar:paintTo()
    return
end

Fallback.EinkPagerBar = FallbackPagerBar

function Fallback.showConfirm(opts)
    return Fallback.MonoDialog:new{
        _dialog_type = "confirm",
        title = opts and opts.title or "",
        text = opts and (opts.text or opts.message) or "",
        on_confirm = opts and opts.on_confirm,
        on_cancel = opts and opts.on_cancel,
    }
end

function Fallback.showChoiceDialog(opts)
    return Fallback.MonoDialog:new{
        _dialog_type = "choice",
        title = opts and opts.title or "",
        items = opts and (opts.items or opts.choices) or {},
        selected_key = opts and (opts.selected_key or opts.selected_value),
        on_select = opts and opts.on_select,
        on_cancel = opts and opts.on_cancel,
    }
end

function Fallback.showJumpPageDialog(opts)
    return Fallback.MonoDialog:new{
        _dialog_type = "jump_page",
        current_page = opts and (opts.current_page or opts.page) or 1,
        total_pages = opts and opts.total_pages or 1,
        on_jump = opts and (opts.on_jump or opts.on_confirm),
    }
end

-- ============================================================================
-- Dependency Resolvers (supports opts injection + pcall(require, ...))
-- ============================================================================

function Util.resolveTheme(injected)
    local mod = injected or Util.tryRequire("ui/theme")
    mod = type(mod) == "table" and mod or {}
    return {
        RADIUS = mod.RADIUS ~= nil and mod.RADIUS or 0,
        BORDER_THIN = mod.BORDER_THIN ~= nil and mod.BORDER_THIN or 1,
        BORDER_THICK = mod.BORDER_THICK ~= nil and mod.BORDER_THICK or 2,
        clampTextScale = type(mod.clampTextScale) == "function" and mod.clampTextScale or Fallback.clampTextScale,
        scaleFont = type(mod.scaleFont) == "function" and mod.scaleFont or Fallback.scaleFont,
        lineHeight = type(mod.lineHeight) == "function" and mod.lineHeight or nil,
        newGeom = type(mod.newGeom) == "function" and mod.newGeom or nil,
        getScreenMetrics = type(mod.getScreenMetrics) == "function" and mod.getScreenMetrics or Fallback.getScreenMetrics,
        formatItemBadge = type(mod.formatItemBadge) == "function" and mod.formatItemBadge or Fallback.formatItemBadge,
        MonoButton = type(mod.MonoButton) == "table" and mod.MonoButton or Fallback.MonoButton,
        MonoChip = type(mod.MonoChip) == "table" and mod.MonoChip or Fallback.MonoChip,
        MonoToggleRow = type(mod.MonoToggleRow) == "table" and mod.MonoToggleRow or Fallback.MonoToggleRow,
        MonoHeader = type(mod.MonoHeader) == "table" and mod.MonoHeader or Fallback.MonoHeader,
    }
end

function Util.resolveWidgets(injected)
    local mod = injected or Util.tryRequire("ui/widgets")
    mod = type(mod) == "table" and mod or {}
    return {
        computeGridLayout = type(mod.computeGridLayout) == "function"
            and mod.computeGridLayout or Fallback.computeGridLayout,
        StaticGrid = type(mod.StaticGrid) == "table" and mod.StaticGrid or Fallback.StaticGrid,
        EinkPagerBar = type(mod.EinkPagerBar) == "table" and mod.EinkPagerBar or Fallback.EinkPagerBar,
    }
end

function Util.resolveModalSheet(injected)
    local mod = injected or Util.tryRequire("ui/modal_sheet")
    mod = type(mod) == "table" and mod or {}
    return {
        MonoDialog = type(mod.MonoDialog) == "table" and mod.MonoDialog or Fallback.MonoDialog,
        showConfirm = type(mod.showConfirm) == "function" and mod.showConfirm or Fallback.showConfirm,
        showChoiceDialog = type(mod.showChoiceDialog) == "function"
            and mod.showChoiceDialog or Fallback.showChoiceDialog,
        showJumpPageDialog = type(mod.showJumpPageDialog) == "function"
            and mod.showJumpPageDialog or Fallback.showJumpPageDialog,
    }
end

function Util.resolveScreen(opts)
    if opts and opts.screen ~= nil then
        return opts.screen
    end
    local dev = (opts and opts.device) or Util.tryRequire("device")
    if type(dev) == "table" and type(dev.screen) == "table" then
        return dev.screen
    end
    return nil
end

function Util.resolveUIManager(opts)
    if opts and opts.ui_manager ~= nil then
        return opts.ui_manager or nil
    end
    return Util.tryRequire("ui/uimanager")
end

-- ============================================================================
-- KOReader Widget Tree Composition Helper (with pure-Lua headless fallback)
-- ============================================================================

function Util.buildHeaderFrame(view)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local HorizontalGroup = Util.tryRequire("ui/widget/horizontalgroup")
    local HorizontalSpan = Util.tryRequire("ui/widget/horizontalspan")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local TextBoxWidget = Util.tryRequire("ui/widget/textboxwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")

    if not (FrameContainer and VerticalGroup and HorizontalGroup and TextWidget and Blitbuffer and Font) then
        return nil
    end

    local metrics = view.metrics
    local theme = view.theme
    local ts = view.text_scale
    local pad_h = 14
    local pad_v = 8
    local content_w = math.max(200, metrics.w - pad_h * 2)
    local cta_sz = view._continue_button and type(view._continue_button.getSize) == "function"
        and view._continue_button:getSize() or nil
    local actual_cta_w = (type(cta_sz) == "table" and tonumber(cta_sz.w)) or 0
    local cta_w = math.max(140, math.floor(content_w * 0.28), actual_cta_w)
    local gap_w = 12
    local left_w = math.max(120, content_w - cta_w - gap_w)
    local back_sz = view._back_button and type(view._back_button.getSize) == "function"
        and view._back_button:getSize() or nil
    local back_w = math.max(60, (type(back_sz) == "table" and tonumber(back_sz.w)) or 110)

    local left_col = VerticalGroup:new{ align = "left" }
    left_col[#left_col + 1] = HorizontalGroup:new{
        align = "center",
        view._back_button,
        TextWidget:new{
            text = "  " .. view.series_title,
            face = Font:getFace("cfont", theme.scaleFont(18, ts)),
            bold = true,
            max_width = math.max(60, left_w - back_w - 8),
        },
    }
    left_col[#left_col + 1] = TextWidget:new{
        text = view.stats_text,
        face = Font:getFace("smallinfofont", theme.scaleFont(13, ts)),
        max_width = left_w,
    }
    if view._synopsis_button then
        left_col[#left_col + 1] = view._synopsis_button
    elseif view.synopsis_preview ~= "" and TextBoxWidget then
        left_col[#left_col + 1] = TextBoxWidget:new{
            text = view.synopsis_preview,
            face = Font:getFace("smallinfofont", theme.scaleFont(13, ts)),
            width = left_w,
        }
    end

    -- FrameContainer in KOReader sizes to child width rather than self.width, so insert an
    -- explicit HorizontalSpan filler to right-align [继续阅读] and guarantee >= gap_w (12px)
    -- whitespace even when a cold series has no synopsis TextBoxWidget on narrow 600px screens.
    local left_sz = type(left_col.getSize) == "function" and left_col:getSize() or nil
    local left_nat_w = math.min(left_w, (type(left_sz) == "table" and tonumber(left_sz.w)) or 0)
    local spacer_w = math.max(gap_w, content_w - actual_cta_w - left_nat_w)

    local top_row = HorizontalGroup:new{ align = "top" }
    top_row[#top_row + 1] = left_col
    if HorizontalSpan then
        top_row[#top_row + 1] = HorizontalSpan:new{ width = spacer_w }
    else
        top_row[#top_row + 1] = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            margin = 0,
            padding = 0,
            padding_left = spacer_w,
            TextWidget:new{ text = "", face = Font:getFace("smallinfofont", 10) },
        }
    end
    top_row[#top_row + 1] = view._continue_button

    local header_rows = VerticalGroup:new{ align = "left" }
    header_rows[#header_rows + 1] = top_row

    if view.version_bar_mode == "chips" and #view._version_chips > 0 then
        local chip_row = HorizontalGroup:new{ align = "center" }
        for i = 1, #view._version_chips do
            chip_row[#chip_row + 1] = view._version_chips[i]
        end
        header_rows[#header_rows + 1] = chip_row
    elseif view.version_bar_mode == "modal" and view._version_modal_button then
        header_rows[#header_rows + 1] = view._version_modal_button
    end

    return FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        radius = theme.RADIUS,
        padding = 0,
        padding_top = pad_v,
        padding_bottom = pad_v,
        padding_left = pad_h,
        padding_right = pad_h,
        width = metrics.w,
        header_rows,
    }
end

function Util.buildRootTree(view, prebuilt_header_frame)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local LineWidget = Util.tryRequire("ui/widget/linewidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")

    local metrics = view.metrics
    local theme = view.theme
    local header_frame = prebuilt_header_frame or Util.buildHeaderFrame(view)

    if not (FrameContainer and VerticalGroup and Blitbuffer and header_frame) then
        return {
            _kind = "DetailViewRoot",
            width = metrics.w,
            height = metrics.h,
            radius = theme.RADIUS,
            has_bottom_tabs = false,
            has_header_cover = false,
            has_author_list = false,
            has_tag_cloud = false,
            header = {
                back_button = view._back_button,
                title = view.series_title,
                stats_text = view.stats_text,
                synopsis_preview = view.synopsis_preview,
                synopsis_button = view._synopsis_button,
                continue_button = view._continue_button,
                version_mode = view.version_bar_mode,
                version_chips = view._version_chips,
                version_modal_button = view._version_modal_button,
            },
            grid = view.grid,
            pager_bar = view.pager_bar,
        }
    end

    local root_group = VerticalGroup:new{ align = "left" }
    root_group[#root_group + 1] = header_frame
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = { w = metrics.w, h = theme.BORDER_THIN },
        }
    end
    root_group[#root_group + 1] = view.grid
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = { w = metrics.w, h = theme.BORDER_THIN },
        }
    end
    root_group[#root_group + 1] = view.pager_bar

    return FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        radius = theme.RADIUS,
        margin = 0,
        padding = 0,
        width = metrics.w,
        height = metrics.h,
        root_group,
    }
end

return {
    Util = Util,
    Fallback = Fallback,
    resolveFocusManagerBase = resolveFocusManagerBase,
}
