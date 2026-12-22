--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1:1 e-ink series detail view (UD-05, INVARIANT §1.1, §1.3, §1.4, §1.5, §1.6):
- Monochrome 0dp three-section layout without bottom 5-tab bar.
- Compact header (no large cover, no author list, no tag cloud):
  back button, bold series title, volume stats, 2-line synopsis preview with
  full-synopsis dialog, inverted primary Continue Reading CTA, and adaptive
  multi-library version switcher (hidden / MonoChip strip / choice modal).
- Middle StaticGrid volume pager with cold cover prefetch into hidden cache/covers/,
  LRU pruning, task cancellation, and explicit Blitbuffer:free() on every transition.
- Bottom EinkPagerBar with prev/next/jump controls and zero-empty-row FocusManager layout.
--]]--

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Storage = require("storage")
local HttpWorker = require("http_worker")

local Util = {}
local Fallback = {}

function Util.tryRequire(name)
    local ok, mod = pcall(require, name)
    if ok and mod ~= nil then
        return mod
    end
    return nil
end

local FocusManagerBase = Util.tryRequire("ui/widget/focusmanager")
if type(FocusManagerBase) ~= "table" or type(FocusManagerBase.extend) ~= "function" then
    FocusManagerBase = {}
    FocusManagerBase.__index = FocusManagerBase

    function FocusManagerBase:extend(subclass)
        subclass = type(subclass) == "table" and subclass or {}
        subclass.__index = subclass
        setmetatable(subclass, { __index = self })
        return subclass
    end

    function FocusManagerBase:_init()
        self._ordered_touch_zones = self._ordered_touch_zones or {}
        self._zones = self._zones or {}
        self.ges_events = self.ges_events or {}
        self.key_events = self.key_events or {}
    end

    function FocusManagerBase:new(o)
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

    function FocusManagerBase:init()
        self.layout = self.layout or {}
    end

    function FocusManagerBase:getSize()
        return self.dimen or { x = 0, y = 0, w = 1072, h = 1448 }
    end

    function FocusManagerBase:paintTo(_bb, _x, _y)
        return
    end

    function FocusManagerBase:onCloseWidget()
        return
    end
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
    if bb == nil then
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
    if prev and prev ~= bb then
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
    local cta_w = math.max(140, math.floor(content_w * 0.28))
    local left_w = math.max(140, content_w - cta_w - 12)

    local left_col = VerticalGroup:new{ align = "left" }
    left_col[#left_col + 1] = HorizontalGroup:new{
        align = "center",
        view._back_button,
        TextWidget:new{
            text = "  " .. view.series_title,
            face = Font:getFace("cfont", theme.scaleFont(18, ts)),
            bold = true,
            max_width = math.max(80, left_w - 110),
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

    local header_rows = VerticalGroup:new{ align = "left" }
    header_rows[#header_rows + 1] = HorizontalGroup:new{
        align = "top",
        left_col,
        view._continue_button,
    }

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

-- ============================================================================
-- DetailView Class
-- ============================================================================

local DetailView = FocusManagerBase:extend{
    _is_detail_view = true,
    covers_fullscreen = true,
    has_bottom_tabs = false,
    has_header_cover = false,
    has_author_list = false,
    has_tag_cloud = false,
}

DetailView.VERSION_CHIPS_MAX = 6

--- Select target book for the primary [Continue Reading] button:
--  1) Most recent (or first) IN_PROGRESS unfinished book
--  2) First UNREAD book
--  3) First book in series
--  4) nil when series has no books
function DetailView.selectContinueBook(self_or_books, maybe_books)
    local books
    if type(self_or_books) == "table" and maybe_books ~= nil then
        books = maybe_books
    elseif type(self_or_books) == "table" and self_or_books._is_detail_view then
        books = self_or_books.books
    else
        books = self_or_books
    end
    if type(books) ~= "table" or #books == 0 then
        return nil, nil
    end

    local best_in_progress = nil
    local best_in_progress_idx = nil
    local best_in_progress_ts = nil
    local first_unread = nil
    local first_unread_idx = nil

    for i = 1, #books do
        local book = books[i]
        local status, ts = Util.getBookReadStatus(book)
        if status == "IN_PROGRESS" then
            if best_in_progress == nil then
                best_in_progress = book
                best_in_progress_idx = i
                best_in_progress_ts = ts
            elseif ts ~= nil and (best_in_progress_ts == nil or ts > best_in_progress_ts) then
                best_in_progress = book
                best_in_progress_idx = i
                best_in_progress_ts = ts
            end
        elseif status == "UNREAD" and first_unread == nil then
            first_unread = book
            first_unread_idx = i
        end
    end

    if best_in_progress ~= nil then
        return best_in_progress, best_in_progress_idx
    end
    if first_unread ~= nil then
        return first_unread, first_unread_idx
    end
    return books[1], 1
end

--- Determine version bar rendering mode:
--  <= 1 -> "hidden"
--  2..6 -> "chips"
--  > 6  -> "modal"
function DetailView.getVersionBarMode(self_or_versions, maybe_versions)
    local versions
    if type(self_or_versions) == "table" and maybe_versions ~= nil then
        versions = maybe_versions
    elseif type(self_or_versions) == "table" and self_or_versions._is_detail_view then
        versions = self_or_versions.versions
    else
        versions = self_or_versions
    end
    local count = type(versions) == "table" and #versions or 0
    if count <= 1 then
        return "hidden"
    end
    if count <= DetailView.VERSION_CHIPS_MAX then
        return "chips"
    end
    return "modal"
end

function DetailView:init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    if type(FocusManagerBase.init) == "function" then
        FocusManagerBase.init(self)
    end

    self._is_detail_view = true
    self._closed = false
    self._loaded_once = false
    self._req_gen = 0
    self._books_req_seq = 0
    self._books_req_in_flight = false
    self._books_api_task_id = nil
    self._api_tasks = {}
    self._cover_tasks = {}
    self._owned_covers = {}
    self._page_turns_since_full = 0

    self.theme = Util.resolveTheme(self.theme)
    self.widgets = Util.resolveWidgets(self.widgets)
    self.modal_sheet = Util.resolveModalSheet(self.modal_sheet)
    self.storage = self.storage or Storage
    self.http_worker = self.http_worker or HttpWorker
    self.screen = Util.resolveScreen(self)
    self.ui_manager = Util.resolveUIManager(self)
    self.device = self.device or Util.tryRequire("device")

    self.series = type(self.series) == "table" and self.series or nil
    if self.series_id == nil and self.series and self.series.id ~= nil then
        self.series_id = tostring(self.series.id)
    elseif self.series_id ~= nil then
        self.series_id = tostring(self.series_id)
    else
        self.series_id = ""
    end

    self.grid_density = self.grid_density or "standard"
    self.text_scale = self.theme.clampTextScale(self.text_scale or 1.0)
    self.auto_full_refresh_pages = tonumber(self.auto_full_refresh_pages) or 5

    self.page = math.max(1, math.floor(tonumber(self.page) or 1))
    self.total_pages = math.max(1, math.floor(tonumber(self.total_pages) or 1))
    self.total_elements = tonumber(self.total_elements) or 0
    self.books = {}
    self.versions = Util.normalizeVersionsList(self.versions)
    self.loading = false
    self.last_error = nil

    self.metrics = self.theme.getScreenMetrics(self.screen)
    local Geom = Util.tryRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ x = 0, y = 0, w = self.metrics.w, h = self.metrics.h }
    else
        self.dimen = { x = 0, y = 0, w = self.metrics.w, h = self.metrics.h }
    end

    self:_initKeyEvents()
    self:rebuild()

    if self.auto_load == true then
        self:load()
    end
end

function DetailView:_initKeyEvents()
    local back_group = { "Back" }
    local pg_fwd_group = { "RPgFwd", "LPgFwd" }
    local pg_back_group = { "RPgBack", "LPgBack" }
    if type(self.device) == "table" and type(self.device.input) == "table"
        and type(self.device.input.group) == "table" then
        local grp = self.device.input.group
        if grp.Back then
            back_group = grp.Back
        end
        if grp.PgFwd then
            pg_fwd_group = grp.PgFwd
        end
        if grp.PgBack then
            pg_back_group = grp.PgBack
        end
    end
    self.key_events = self.key_events or {}
    self.key_events.Close = { { back_group } }
    self.key_events.NextPage = { { pg_fwd_group } }
    self.key_events.PrevPage = { { pg_back_group } }
end

function DetailView:onShow()
    if not self._loaded_once and self.api_client then
        self:load()
    end
    return true
end

function DetailView:_getPool()
    if self.pool then
        return self.pool
    end
    if self.api_client and self.api_client.pool then
        return self.api_client.pool
    end
    return nil
end

function DetailView:_trackApiTask(task_id)
    if task_id ~= nil then
        self._api_tasks[task_id] = true
    end
    return task_id
end

function DetailView:_untrackApiTask(task_id)
    if task_id ~= nil then
        self._api_tasks[task_id] = nil
    end
end

function DetailView:_cancelInFlightTasks(opts)
    local pool = self:_getPool()
    local covers_only = type(opts) == "table" and opts.covers_only == true
    local cancelled = 0

    for task_id in pairs(self._cover_tasks) do
        self._cover_tasks[task_id] = nil
        if pool and type(pool.cancel) == "function" then
            pcall(pool.cancel, pool, task_id)
        end
        cancelled = cancelled + 1
    end

    if type(self._cover_retry_timers) == "table" then
        for timer_cb in pairs(self._cover_retry_timers) do
            self._cover_retry_timers[timer_cb] = nil
            if self.ui_manager and type(self.ui_manager.unschedule) == "function" then
                pcall(self.ui_manager.unschedule, self.ui_manager, timer_cb)
            end
        end
    end

    if not covers_only then
        self._books_req_in_flight = false
        self._books_api_task_id = nil
        for task_id in pairs(self._api_tasks) do
            self._api_tasks[task_id] = nil
            if pool and type(pool.cancel) == "function" then
                pcall(pool.cancel, pool, task_id)
            end
            cancelled = cancelled + 1
        end
    end
    return cancelled
end

-- INVARIANT(§1.1): Explicitly free every cover Blitbuffer on page turn, version switch, or close.
function DetailView:_freeAllCovers()
    local grid_had_free = self.grid and type(self.grid.freeCovers) == "function"
    if grid_had_free then
        pcall(self.grid.freeCovers, self.grid)
    end
    for key, bb in pairs(self._owned_covers) do
        self._owned_covers[key] = nil
        if not grid_had_free then
            Util.freeBlitbuffer(bb)
        elseif type(bb) == "table" and bb.freed == false then
            -- Fallback if an injected test stub StaticGrid did not invoke bb:free().
            Util.freeBlitbuffer(bb)
        end
    end
end

function DetailView:_decodeCoverFile(file_path)
    local cover_w = (self.grid_layout and self.grid_layout.cover_w) or 200
    local cover_h = (self.grid_layout and self.grid_layout.cover_h) or 284
    if type(self.decode_cover_fn) == "function" then
        local ok, bb = pcall(self.decode_cover_fn, file_path, cover_w, cover_h)
        if ok and bb ~= nil then
            return bb
        end
        return nil
    end
    -- Route cover decoding through ImagePipeline first: handles Adobe YCCK/CMYK JPEGs
    -- natively without hitting KOReader ffi/mupdf.lua's Kobo 32bpp BGR over-read SIGSEGV,
    -- avoids MuPDF malformed-WebP crashes, and works on Android monolithic builds.
    local ImagePipeline = Util.tryRequire("reader/image_pipeline")
    if ImagePipeline and type(ImagePipeline.decodeCoverFile) == "function" then
        local ok, bb = pcall(ImagePipeline.decodeCoverFile, file_path, cover_w, cover_h)
        if ok and bb ~= nil then
            return bb
        end
        return nil
    end
    local RenderImage = Util.tryRequire("ui/renderimage")
    if RenderImage and type(RenderImage.renderImageFile) == "function" then
        local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, file_path, false, cover_w, cover_h)
        if ok and bb ~= nil then
            return bb
        end
    end
    return nil
end

function DetailView:_attachCover(book_id, bb, gen)
    if bb == nil then
        return false
    end
    if self._closed or gen ~= self._req_gen then
        Util.freeBlitbuffer(bb)
        return false
    end
    local prev = self._owned_covers[book_id]
    if prev and prev ~= bb then
        Util.freeBlitbuffer(prev)
    end
    self._owned_covers[book_id] = bb
    if self.grid and type(self.grid.setCoverBlitbuffer) == "function" then
        self.grid:setCoverBlitbuffer(book_id, bb)
    end
    return true
end

function DetailView:_scheduleCoverRetry(book, cache_path, gen, attempt)
    if self._closed or gen ~= self._req_gen then
        return false
    end
    local max_retries = 3
    if attempt >= max_retries then
        return false
    end
    local delays = { 0.8, 1.5, 2.5 }
    local delay = delays[attempt + 1] or delays[#delays]
    if self.ui_manager and type(self.ui_manager.scheduleIn) == "function" then
        self._cover_retry_timers = self._cover_retry_timers or {}
        local timer_cb
        timer_cb = function()
            if self._cover_retry_timers then
                self._cover_retry_timers[timer_cb] = nil
            end
            if self._closed or gen ~= self._req_gen then
                return
            end
            self:_fetchBookCover(book, cache_path, gen, attempt + 1)
        end
        self._cover_retry_timers[timer_cb] = true
        self.ui_manager:scheduleIn(delay, timer_cb)
        return true
    end
    return false
end

function DetailView:_fetchBookCover(book, cache_path, gen, attempt)
    if self._closed or gen ~= self._req_gen then
        return
    end
    local pool = self:_getPool()
    local api = self.api_client
    if not (pool and type(pool.enqueue) == "function" and api and type(api.buildThumbnailUrl) == "function") then
        return
    end
    local thumb_url = api:buildThumbnailUrl("book", book.id)
    if type(thumb_url) ~= "string" or thumb_url == "" then
        return
    end
    local headers
    if type(api._buildHeaders) == "function" then
        headers = api:_buildHeaders({ Accept = "image/*" })
    else
        headers = self.http_worker.stripForbiddenHeaders({
            Accept = "image/*",
            ["X-API-Key"] = api.api_key,
        })
    end
    local done = false
    local task_id
    task_id = pool:enqueue({
        url = thumb_url,
        method = "GET",
        headers = headers,
        lane = self.http_worker.LANE_PREFETCH,
        sink_path = cache_path,
        insecure_tls = api.insecure_tls == true,
        custom_cafile = api.custom_cafile,
    }, function(res)
        done = true
        if task_id ~= nil then
            self._cover_tasks[task_id] = nil
        end
        if self._closed or gen ~= self._req_gen then
            return
        end
        if type(res) == "table" and res.status == 503 then
            os.remove(cache_path)
            self:_scheduleCoverRetry(book, cache_path, gen, attempt or 0)
            return
        end
        if type(res) ~= "table" or not res.ok then
            return
        end
        if not Util.fileNonEmpty(cache_path) and type(res.body) == "string" and #res.body > 0 then
            pcall(self.storage.atomicWriteFile, cache_path, res.body, self.storage_opts)
        end
        if not Util.fileNonEmpty(cache_path) then
            os.remove(cache_path)
            self:_scheduleCoverRetry(book, cache_path, gen, attempt or 0)
            return
        end
        pcall(self.storage.pruneCoverCache, self.storage_opts)
        local bb = self:_decodeCoverFile(cache_path)
        self:_attachCover(book.id, bb, gen)
    end)
    if not done and task_id ~= nil then
        self._cover_tasks[task_id] = true
    end
end

-- INVARIANT(§1.4): Cold covers stream into hidden cache/covers/ and trigger bounded LRU prune.
function DetailView:_loadCoversForCurrentBooks(gen)
    if self._closed or gen ~= self._req_gen then
        return
    end
    pcall(self.storage.ensureZones, self.storage_opts)

    for i = 1, #self.books do
        local book = self.books[i]
        if book and book.id and book.id ~= "" then
            local ok_path, cache_path = pcall(self.storage.getCoverCachePath, "book", book.id, self.storage_opts)
            if ok_path and type(cache_path) == "string" then
                if Util.fileNonEmpty(cache_path) then
                    local bb = self:_decodeCoverFile(cache_path)
                    self:_attachCover(book.id, bb, gen)
                else
                    self:_fetchBookCover(book, cache_path, gen, 0)
                end
            end
        end
    end
end

function DetailView:_computeHeaderReservedHeight()
    local dpi_scale = math.max(1.0, ((self.metrics and tonumber(self.metrics.dpi)) or 160) / 160)
    -- Compact vertical budget (back+title + stats + top/bottom padding) tuned so 7.8" 300-DPI
    -- (1404x1872) cleanly fits 2 rows x 3 cols = 6 full 7:10 covers even with a 2-line synopsis.
    local base = math.ceil(76 * dpi_scale * self.text_scale)
    if type(self.synopsis_preview) == "string" and self.synopsis_preview ~= "" then
        local syn_h = math.ceil(32 * dpi_scale * self.text_scale)
        if type(self._synopsis_button) == "table" and type(self._synopsis_button.getSize) == "function" then
            local ok_s, ssz = pcall(self._synopsis_button.getSize, self._synopsis_button)
            if ok_s and type(ssz) == "table" and type(ssz.h) == "number" and ssz.h > 0 then
                syn_h = math.ceil(ssz.h) + 4
            end
        end
        base = base + syn_h
    end
    if self.version_bar_mode == "chips" or self.version_bar_mode == "modal" then
        base = base + math.ceil(30 * dpi_scale * self.text_scale)
    end
    return base
end

function DetailView:_findCurrentVersionLabel()
    for i = 1, #self.versions do
        if self.versions[i].series_id == self.series_id then
            return self.versions[i].label
        end
    end
    if self.versions[1] then
        return self.versions[1].label
    end
    return self.series_title or self.series_id
end

function DetailView:_handleSelectBook(book, idx)
    if type(self.on_open_book) == "function" then
        self.on_open_book(book, {
            series = self.series,
            books = self.books,
            index = idx,
        })
    end
end

function DetailView:_handleHoldBook(book, idx)
    if type(self.on_book_hold) == "function" then
        self.on_book_hold(book, {
            series = self.series,
            books = self.books,
            index = idx,
        })
    end
end

function DetailView:_buildVersionControls()
    self.version_bar_mode = DetailView.getVersionBarMode(self.versions)
    self._version_chips = {}
    self._version_modal_button = nil

    if self.version_bar_mode == "chips" then
        for i = 1, #self.versions do
            local ver = self.versions[i]
            local is_cur = (ver.series_id == self.series_id)
            self._version_chips[#self._version_chips + 1] = self.theme.MonoChip:new{
                text = ver.label,
                selected = is_cur,
                active = is_cur,
                text_scale = self.text_scale,
                show_parent = self,
                callback = function()
                    self:switchVersion(ver.series_id)
                end,
            }
        end
    elseif self.version_bar_mode == "modal" then
        local cur_label = self:_findCurrentVersionLabel()
        local btn_text = string.format("版本: %s (共 %d 个) ▾", cur_label, #self.versions)
        self._version_modal_button = self.theme.MonoButton:new{
            text = btn_text,
            bordersize = self.theme.BORDER_THIN,
            text_scale = self.text_scale,
            show_parent = self,
            callback = function()
                self:openVersionModal()
            end,
        }
    end
end

function DetailView:rebuild()
    self.metrics = self.theme.getScreenMetrics(self.screen)
    self.series_title = Util.extractSeriesTitle(self.series, self.series_id)
    local total_count, read_count = Util.extractSeriesCounts(self.series, self.books, self.total_elements)
    self.total_books_count = total_count
    self.read_books_count = read_count
    self.stats_text = string.format("共 %d 卷 · 已读 %d 卷", total_count, read_count)

    self.synopsis_full = Util.extractSeriesSynopsis(self.series)
    local line_chars = math.max(18, math.floor((self.metrics.w * 0.65) / math.max(10, self.theme.scaleFont(14, self.text_scale))))
    local preview, truncated = Util.formatSynopsisPreview(self.synopsis_full, line_chars)
    self.synopsis_preview = preview
    self.synopsis_truncated = truncated

    self.continue_book, self.continue_book_index = DetailView.selectContinueBook(self.books)

    self._back_button = self.theme.MonoButton:new{
        text = "← 返回",
        bordersize = self.theme.BORDER_THIN,
        font_size = 15,
        padding_v = math.floor(5 * self.text_scale + 0.5),
        text_scale = self.text_scale,
        show_parent = self,
        callback = function()
            self:onClose()
        end,
    }

    local header_content_w = math.max(200, self.metrics.w - 28)
    local cta_w = math.max(140, math.floor(header_content_w * 0.28))
    local left_col_w = math.max(140, header_content_w - cta_w - 12)

    self._continue_button = self.theme.MonoButton:new{
        text = "继续阅读",
        inverted = true,
        primary = true,
        bold = true,
        width = cta_w,
        padding_v = math.floor(6 * self.text_scale + 0.5),
        bordersize = self.theme.BORDER_THICK,
        enabled = self.continue_book ~= nil,
        text_scale = self.text_scale,
        show_parent = self,
        callback = function()
            self:openContinueBook()
        end,
    }

    if self.synopsis_preview ~= "" then
        self._synopsis_button = self.theme.MonoButton:new{
            text = self.synopsis_preview,
            width = left_col_w,
            bordersize = 0,
            align = "left",
            font_size = 13,
            multiline = true,
            max_lines = 2,
            padding_h = 0,
            padding_v = 1,
            text_scale = self.text_scale,
            show_parent = self,
            callback = function()
                self:openSynopsisDialog()
            end,
        }
    else
        self._synopsis_button = nil
    end

    self:_buildVersionControls()

    self.pager_bar = self.widgets.EinkPagerBar:new{
        page = self.page,
        total_pages = self.total_pages,
        width = self.metrics.w,
        text_scale = self.text_scale,
        on_prev = function()
            self:onPrevPage()
        end,
        on_next = function()
            self:onNextPage()
        end,
        on_jump = function()
            self:openJumpPageDialog()
        end,
    }

    local header_frame = Util.buildHeaderFrame(self)
    local dpi = tonumber(self.metrics.dpi) or 160
    local dpi_scale = math.max(1.0, dpi / 160)
    local footer_h = math.ceil(64 * dpi_scale * self.text_scale)
    if type(self.pager_bar) == "table" and type(self.pager_bar.getSize) == "function" then
        local ok_ps, psz = pcall(self.pager_bar.getSize, self.pager_bar)
        if ok_ps and type(psz) == "table" and type(psz.h) == "number" and psz.h > 0 then
            footer_h = math.ceil(psz.h)
        end
    end
    local header_h = self:_computeHeaderReservedHeight()
    if type(header_frame) == "table" and type(header_frame.getSize) == "function" then
        local ok_hs, hsz = pcall(header_frame.getSize, header_frame)
        if ok_hs and type(hsz) == "table" and type(hsz.h) == "number" and hsz.h > 0 then
            header_h = math.ceil(hsz.h)
        end
    end
    local dividers_h = (self.theme.BORDER_THIN or 1) * 2
    local avail_h = math.max(160, self.metrics.h - header_h - footer_h - dividers_h)
    self.grid_layout = self.widgets.computeGridLayout(self.metrics, self.grid_density, {
        content_w = self.metrics.w,
        content_h = avail_h,
        avail_h = avail_h,
        header_h = header_h,
        footer_h = footer_h,
        pad_y = math.max(6, math.floor(dpi * 0.03 + 0.5)),
        gap_y = math.max(8, math.floor(dpi * 0.04 + 0.5)),
        prefer_min_rows = (not self.metrics.is_landscape) and 2 or nil,
        text_scale = self.text_scale,
    })

    if not self.grid then
        self.grid = self.widgets.StaticGrid:new{
            items = self.books,
            layout = self.grid_layout,
            text_scale = self.text_scale,
            on_select = function(a, b)
                local item, idx
                if type(a) == "table" then
                    item = a
                    idx = tonumber(b)
                elseif type(b) == "table" then
                    idx = tonumber(a)
                    item = b
                elseif type(a) == "number" then
                    idx = a
                    item = self.books[idx]
                end
                if item then
                    if not idx then
                        for i = 1, #self.books do
                            if self.books[i] == item or self.books[i].id == item.id then
                                idx = i
                                break
                            end
                        end
                    end
                    self:_handleSelectBook(item, idx or 1)
                end
            end,
            on_hold = function(a, b)
                local item = type(a) == "table" and a or (type(b) == "table" and b or nil)
                local idx = type(a) == "number" and a or tonumber(b) or 1
                if item then
                    self:_handleHoldBook(item, idx)
                end
            end,
            on_flush_dirty = function(rect)
                self:_markDirty("ui", rect)
            end,
        }
    elseif type(self.grid.setItems) == "function" then
        local layout_changed = self._last_grid_cols ~= self.grid_layout.cols
            or self._last_grid_rows ~= self.grid_layout.rows
            or self._last_grid_page_size ~= self.grid_layout.page_size
            or self._last_grid_content_h ~= self.grid_layout.content_h
        if self._last_grid_books ~= self.books or layout_changed then
            self.grid:setItems(self.books, self.grid_layout)
            if layout_changed and self._last_grid_books == self.books and #self.books > 0 then
                self:_loadCoversForCurrentBooks(self._req_gen)
            end
        end
    end
    self._last_grid_books = self.books
    self._last_grid_cols = self.grid_layout.cols
    self._last_grid_rows = self.grid_layout.rows
    self._last_grid_page_size = self.grid_layout.page_size
    self._last_grid_content_h = self.grid_layout.content_h

    self[1] = Util.buildRootTree(self, header_frame)
    self.layout = self:getFocusLayout()
end

function DetailView:_markDirty(refresh_mode, region)
    if self.ui_manager and type(self.ui_manager.setDirty) == "function" then
        local dirty_region = region
        if type(dirty_region) == "table" and type(dirty_region.openIntersectWith) ~= "function"
            and self.theme and type(self.theme.newGeom) == "function" then
            dirty_region = self.theme.newGeom(
                dirty_region.x or 0,
                dirty_region.y or 0,
                dirty_region.w or 0,
                dirty_region.h or 0
            )
        end
        if dirty_region ~= nil then
            self.ui_manager:setDirty(self, refresh_mode or "ui", dirty_region)
        else
            self.ui_manager:setDirty(self, refresh_mode or "ui")
        end
    end
end

function DetailView:openContinueBook()
    local target, idx = DetailView.selectContinueBook(self.books)
    if not target then
        return false
    end
    self:_handleSelectBook(target, idx or 1)
    return true
end

function DetailView:openSynopsisDialog()
    if type(self.synopsis_full) ~= "string" or self.synopsis_full == "" then
        return nil
    end
    local dlg
    local close_fn = function()
        if self._active_dialog == dlg then
            self._active_dialog = nil
        end
        if dlg and self.ui_manager and type(self.ui_manager.close) == "function" then
            self.ui_manager:close(dlg)
        end
    end
    local button_close_fn = function()
        if dlg and type(dlg.close) == "function" then
            dlg:close()
        else
            close_fn()
        end
    end
    dlg = self.modal_sheet.MonoDialog:new{
        title = self.series_title,
        message = self.synopsis_full,
        text = self.synopsis_full,
        content = self.synopsis_full,
        width = math.floor(self.metrics.w * 0.86),
        text_scale = self.text_scale,
        ui_manager = self.ui_manager,
        buttons = {
            {
                {
                    text = "关闭",
                    callback = button_close_fn,
                },
            },
        },
        on_close = close_fn,
    }
    self._active_dialog = dlg
    if self.ui_manager and type(self.ui_manager.show) == "function" then
        dlg._shown_on_ui = self.ui_manager
        self.ui_manager:show(dlg)
    end
    return dlg
end

function DetailView:openVersionModal()
    if #self.versions == 0 then
        return nil
    end
    local choices = {}
    for i = 1, #self.versions do
        local ver = self.versions[i]
        choices[i] = {
            key = ver.series_id,
            value = ver.series_id,
            text = ver.label,
            label = ver.label,
            selected = ver.series_id == self.series_id,
        }
    end
    local dlg = self.modal_sheet.showChoiceDialog({
        title = "切换书库版本",
        items = choices,
        choices = choices,
        selected_key = self.series_id,
        selected_value = self.series_id,
        text_scale = self.text_scale,
        on_select = function(choice, extra)
            local target_id
            if type(choice) == "table" then
                target_id = choice.value or choice.key or choice.series_id or choice.id
            elseif type(extra) == "table" then
                target_id = extra.value or extra.key or extra.series_id or extra.id
            else
                target_id = choice
            end
            if target_id ~= nil then
                self:switchVersion(target_id)
            end
        end,
    })
    self._active_dialog = dlg
    return dlg
end

function DetailView:openJumpPageDialog()
    if self.total_pages <= 1 then
        return nil
    end
    local jumped = false
    local function handleJump(target_page)
        if jumped then
            return
        end
        jumped = true
        self:goToPage(target_page)
    end
    local dlg = self.modal_sheet.showJumpPageDialog({
        current_page = self.page,
        page = self.page,
        total_pages = self.total_pages,
        text_scale = self.text_scale,
        on_jump = handleJump,
        on_confirm = handleJump,
    })
    self._active_dialog = dlg
    return dlg
end

function DetailView:_applyBooksResponse(data, gen, req_page_size)
    if self._closed or gen ~= self._req_gen then
        return
    end
    local cur_ps = math.max(1, (self.grid_layout and self.grid_layout.page_size) or 9)
    local raw_list = {}
    local total_elements = 0
    local total_pages = 1

    if type(data) == "table" and type(data.content) == "table" then
        raw_list = data.content
        total_elements = tonumber(data.totalElements or data.total_elements) or #raw_list
        local resp_pages = tonumber(data.totalPages or data.total_pages)
        -- Never trust server's totalPages computed for a stale req_page_size when page_size changed mid-flight.
        if req_page_size ~= nil and req_page_size ~= cur_ps then
            total_pages = math.max(1, math.ceil(total_elements / cur_ps))
        elseif resp_pages and resp_pages >= 1 then
            if total_elements > cur_ps and math.floor(resp_pages) == 1 then
                total_pages = math.max(1, math.ceil(total_elements / cur_ps))
            else
                total_pages = math.floor(resp_pages)
            end
        else
            total_pages = math.max(1, math.ceil(total_elements / cur_ps))
        end
    elseif type(data) == "table" then
        local is_arr, arr_len = Util.isContiguousArray(data)
        if is_arr and arr_len > 0 then
            total_elements = arr_len
            if arr_len > cur_ps then
                total_pages = math.max(1, math.ceil(arr_len / cur_ps))
                local clamped_page = math.min(self.page, total_pages)
                self.page = clamped_page
                local start_idx = (clamped_page - 1) * cur_ps + 1
                local end_idx = math.min(arr_len, start_idx + cur_ps - 1)
                for i = start_idx, end_idx do
                    raw_list[#raw_list + 1] = data[i]
                end
            else
                raw_list = data
                total_pages = math.max(1, self.page)
            end
        end
    end

    local normalized = {}
    for i = 1, #raw_list do
        local nb = Util.normalizeBook(raw_list[i], self.series_id, self.theme)
        if nb then
            normalized[#normalized + 1] = nb
        end
    end

    if req_page_size ~= nil and req_page_size ~= cur_ps then
        local has_cross_page_diff = (#normalized > cur_ps)
            or (total_elements > math.min(req_page_size, cur_ps))
        if has_cross_page_diff then
            if self.page == 1 and #normalized >= math.min(cur_ps, total_elements) then
                if #normalized > cur_ps then
                    local sliced = {}
                    for i = 1, cur_ps do
                        sliced[i] = normalized[i]
                    end
                    normalized = sliced
                end
                self._loaded_page_size = cur_ps
            else
                self.total_elements = total_elements
                self.total_pages = math.max(1, math.ceil(total_elements / cur_ps))
                if self.page > self.total_pages then
                    self.page = self.total_pages
                end
                self:_cancelInFlightTasks({ covers_only = true })
                self:_freeAllCovers()
                self:_fetchBooksPage(gen)
                return
            end
        else
            self._loaded_page_size = cur_ps
        end
    end

    self.books = normalized
    self.total_elements = total_elements
    self.total_pages = math.max(1, total_pages)
    if self.page > self.total_pages then
        self.page = self.total_pages
    end

    self:rebuild()
    self:_loadCoversForCurrentBooks(gen)
    self:_markDirty("ui")
end

function DetailView:_fetchBooksPage(gen)
    if not self.api_client or type(self.api_client.listSeriesBooks) ~= "function" then
        return nil
    end
    if self._books_api_task_id ~= nil then
        local pool = self:_getPool()
        if pool and type(pool.cancel) == "function" then
            pcall(pool.cancel, pool, self._books_api_task_id)
        end
        self:_untrackApiTask(self._books_api_task_id)
        self._books_api_task_id = nil
    end

    local req_page_size = math.max(1, (self.grid_layout and self.grid_layout.page_size) or 9)
    self._loaded_page_size = req_page_size
    self._books_req_seq = (self._books_req_seq or 0) + 1
    local req_seq = self._books_req_seq
    self._books_req_in_flight = true

    local done = false
    local task_id
    task_id = self.api_client:listSeriesBooks(self.series_id, {
        page = math.max(0, self.page - 1),
        size = req_page_size,
    }, function(ok, data)
        done = true
        self:_untrackApiTask(task_id)
        if self._books_api_task_id == task_id then
            self._books_api_task_id = nil
        end
        if self._closed or gen ~= self._req_gen or req_seq ~= self._books_req_seq then
            return
        end
        self._books_req_in_flight = false
        self.loading = false
        if ok then
            self.last_error = nil
            self:_applyBooksResponse(data, gen, req_page_size)
        else
            self.last_error = tostring(data or "load_books_failed")
            self:_markDirty("ui")
        end
    end)
    if not done then
        self._books_api_task_id = task_id
        self:_trackApiTask(task_id)
    end
    return task_id
end

function DetailView:_maybeRefetchForPageSizeChange(gen)
    if self._closed or gen ~= self._req_gen then
        return false
    end
    local cur_ps = self.grid_layout and tonumber(self.grid_layout.page_size)
    local loaded_ps = tonumber(self._loaded_page_size)
    if not cur_ps or cur_ps < 1 or not loaded_ps or cur_ps == loaded_ps then
        return false
    end
    local total = math.max(
        tonumber(self.total_elements) or 0,
        tonumber(self.total_books_count) or 0,
        #self.books
    )
    if total <= math.min(cur_ps, loaded_ps) and #self.books <= cur_ps then
        return false
    end
    -- Header grew/shrank after async series/versions load; re-sync pagination so no volumes are clipped off-screen.
    self.total_pages = math.max(1, math.ceil(total / cur_ps))
    if self.page > self.total_pages then
        self.page = self.total_pages
    end
    if self._books_req_in_flight and self._books_api_task_id ~= nil then
        local pool = self:_getPool()
        if pool and type(pool.cancel) == "function" then
            pcall(pool.cancel, pool, self._books_api_task_id)
        end
        self:_untrackApiTask(self._books_api_task_id)
        self._books_api_task_id = nil
        self._books_req_in_flight = false
    end
    self:_cancelInFlightTasks({ covers_only = true })
    self:_freeAllCovers()
    self:_fetchBooksPage(gen)
    return true
end

function DetailView:load(opts)
    opts = type(opts) == "table" and opts or {}
    if self._closed then
        return false
    end
    self._loaded_once = true
    self._req_gen = self._req_gen + 1
    local gen = self._req_gen

    self:_cancelInFlightTasks()
    self:_freeAllCovers()

    if not self.api_client then
        return false
    end

    self.loading = true
    self.last_error = nil

    if type(self.api_client.getSeriesDetail) == "function" then
        local detail_done = false
        local detail_tid
        detail_tid = self.api_client:getSeriesDetail(self.series_id, function(ok, data)
            detail_done = true
            self:_untrackApiTask(detail_tid)
            if self._closed or gen ~= self._req_gen then
                return
            end
            if ok and type(data) == "table" then
                self.series = data
                self:rebuild()
                self:_maybeRefetchForPageSizeChange(gen)
                self:_markDirty("ui")
            end
        end)
        if not detail_done then
            self:_trackApiTask(detail_tid)
        end
    end

    if not opts.skip_versions and type(self.api_client.getSeriesVersions) == "function" then
        local ver_done = false
        local ver_tid
        ver_tid = self.api_client:getSeriesVersions(self.series_id, function(ok, data)
            ver_done = true
            self:_untrackApiTask(ver_tid)
            if self._closed or gen ~= self._req_gen then
                return
            end
            if ok then
                self.versions = Util.normalizeVersionsList(data)
                self:rebuild()
                self:_maybeRefetchForPageSizeChange(gen)
                self:_markDirty("ui")
            end
        end)
        if not ver_done then
            self:_trackApiTask(ver_tid)
        end
    end

    self:_fetchBooksPage(gen)
    return true
end

function DetailView:switchVersion(version_series_id)
    if self._closed or version_series_id == nil then
        return false
    end
    local target_id = tostring(version_series_id)
    if target_id == "" or target_id == self.series_id then
        return false
    end

    self._req_gen = self._req_gen + 1
    self:_cancelInFlightTasks()
    self:_freeAllCovers()

    self.series_id = target_id
    self.page = 1
    self.total_pages = 1
    self.total_elements = 0
    self.books = {}
    self._page_turns_since_full = 0

    self:rebuild()
    self:load({ skip_versions = true })
    return true
end

function DetailView:goToPage(page)
    if self._closed then
        return self.page
    end
    local max_page = math.max(1, self.total_pages)
    local target = math.floor(tonumber(page) or 1)
    if target < 1 then
        target = 1
    elseif target > max_page then
        target = max_page
    end

    self._req_gen = self._req_gen + 1
    local gen = self._req_gen
    self:_cancelInFlightTasks()
    self:_freeAllCovers()

    self.page = target
    self._page_turns_since_full = self._page_turns_since_full + 1
    local refresh_mode = "ui"
    if self.auto_full_refresh_pages > 0 and self._page_turns_since_full >= self.auto_full_refresh_pages then
        refresh_mode = "full"
        self._page_turns_since_full = 0
    end

    self:rebuild()
    self:_fetchBooksPage(gen)
    self:_markDirty(refresh_mode)
    return self.page
end

function DetailView:onNextPage()
    if self.page < self.total_pages then
        self:goToPage(self.page + 1)
    end
    return true
end

function DetailView:onPrevPage()
    if self.page > 1 then
        self:goToPage(self.page - 1)
    end
    return true
end

function DetailView:getFocusLayout()
    local rows = {}

    local top_row = {}
    if self._back_button then
        top_row[#top_row + 1] = self._back_button
    end
    if self._continue_button then
        top_row[#top_row + 1] = self._continue_button
    end
    if #top_row > 0 then
        rows[#rows + 1] = top_row
    end

    if self._synopsis_button then
        rows[#rows + 1] = { self._synopsis_button }
    end

    if self.version_bar_mode == "chips" and #self._version_chips > 0 then
        local chip_row = {}
        for i = 1, #self._version_chips do
            chip_row[#chip_row + 1] = self._version_chips[i]
        end
        if #chip_row > 0 then
            rows[#rows + 1] = chip_row
        end
    elseif self.version_bar_mode == "modal" and self._version_modal_button then
        rows[#rows + 1] = { self._version_modal_button }
    end

    if self.grid and type(self.grid.getFocusLayout) == "function" then
        Util.appendNonEmptyRows(rows, self.grid:getFocusLayout())
    end

    if self.pager_bar then
        if type(self.pager_bar.getFocusLayout) == "function" then
            Util.appendNonEmptyRows(rows, self.pager_bar:getFocusLayout())
        else
            local pager_row = {}
            if self.pager_bar.prev_button then
                pager_row[#pager_row + 1] = self.pager_bar.prev_button
            end
            if self.pager_bar.jump_button then
                pager_row[#pager_row + 1] = self.pager_bar.jump_button
            end
            if self.pager_bar.next_button then
                pager_row[#pager_row + 1] = self.pager_bar.next_button
            end
            if #pager_row > 0 then
                rows[#rows + 1] = pager_row
            end
        end
    end

    return rows
end

function DetailView:onClose()
    if self._active_dialog and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self._active_dialog)
        self._active_dialog = nil
    end
    self:onCloseWidget()
    if self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self)
    end
    if not self._close_notified then
        self._close_notified = true
        if type(self.on_back) == "function" then
            self.on_back(self)
        elseif type(self.on_close) == "function" then
            self.on_close(self)
        end
    end
    return true
end

-- INVARIANT(§1.1): Release all cover Blitbuffers and close DetailView when ReaderUI opens.
function DetailView:onShowingReader()
    if self._active_dialog and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self._active_dialog)
        self._active_dialog = nil
    end
    self:onCloseWidget()
    if self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self)
    end
    return true
end

function DetailView:onCloseWidget()
    if self._closed then
        return
    end
    self._closed = true
    self._req_gen = self._req_gen + 1
    self:_cancelInFlightTasks()
    self:_freeAllCovers()
end

return DetailView
