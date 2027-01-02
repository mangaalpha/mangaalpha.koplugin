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

local I18n = Util.tryRequire("ui.i18n") or Util.tryRequire("ui/i18n")
local _ = (type(I18n) == "table" and type(I18n.t) == "function") and I18n.t or function(s)
    return s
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

local function indexField(obj, key)
    return obj[key]
end

function Util.getMethod(obj, key)
    if type(obj) == "nil" or obj == false then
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

function Util.resolvePalette(theme, screen)
    local t = type(theme) == "table" and theme or nil
    local surf = (t and type(t.surface) == "function") and t.surface(screen) or nil
    if type(surf) == "nil" then
        surf = (t and type(t.WHITE) ~= "nil") and t.WHITE or "#FFFFFF"
    end
    local ink = (t and type(t.ink) == "function") and t.ink(screen) or nil
    if type(ink) == "nil" then
        ink = (t and type(t.BLACK) ~= "nil") and t.BLACK or "#000000"
    end
    local acc_bg = (t and type(t.accentBg) == "function") and t.accentBg(screen) or nil
    if type(acc_bg) == "nil" then
        acc_bg = ink
    end
    local acc_ink = (t and type(t.accentInk) == "function") and t.accentInk(screen) or nil
    if type(acc_ink) == "nil" then
        acc_ink = surf
    end
    return surf, ink, acc_bg, acc_ink
end

function Util.resolveConfigThemeMode(cfg, dev_id, theme)
    local raw = nil
    if type(cfg) == "table" then
        local dev_node = type(cfg.devices) == "table" and dev_id and cfg.devices[dev_id] or nil
        if type(dev_node) == "table" and type(dev_node.device_prefs) == "table" then
            local dv = dev_node.device_prefs.theme_mode
            if type(dv) == "string" and dv ~= "" then
                raw = dv
            end
        end
        if raw == nil and type(cfg.display) == "table" then
            local dp = cfg.display.theme_mode
            if type(dp) == "string" and dp ~= "" then
                raw = dp
            end
        end
    end
    if type(theme) == "table" and type(theme.normalizeThemeMode) == "function" then
        return theme.normalizeThemeMode(raw)
    end
    if raw == "light" or raw == "dark" or raw == "follow_host" then
        return raw
    end
    return "follow_host"
end

function Util.isRemoteControlEnabled(view, storage, storage_opts)
    if type(view) == "table" and type(view.remote_control_enabled) == "boolean" then
        return view.remote_control_enabled
    end
    if type(storage) == "table" and type(storage.loadConfig) == "function" then
        local ok, cfg = pcall(storage.loadConfig, storage_opts)
        if ok and type(cfg) == "table" and type(cfg.plugin) == "table" then
            return cfg.plugin.remote_control_enabled == true
        end
    end
    return false
end

-- Schedules polarity refresh after KOReader host DeviceListener flips Screen.night_mode.
-- Always returns nil so the host ToggleNightMode/SetNightMode event is never swallowed.
function Util.dispatchNightModeRefresh(ui_mgr, refresh_fn)
    if type(refresh_fn) ~= "function" then
        return nil
    end
    if type(ui_mgr) == "table" and type(ui_mgr.nextTick) == "function" then
        ui_mgr:nextTick(refresh_fn)
    else
        refresh_fn()
    end
    return nil
end

function Util.wrapFullScreenThemed(inner, width, height, surface, screen)
    local bg = surface
    if type(bg) == "nil" then
        local Theme = package.loaded["ui.theme"] or package.loaded["ui/theme"]
            or Util.tryRequire("ui.theme") or Util.tryRequire("ui/theme")
        if type(Theme) == "table" and type(Theme.getSurface) == "function" then
            bg = Theme.getSurface(screen)
        elseif type(Theme) == "table" and type(Theme.surface) == "function" then
            bg = Theme.surface(screen)
        else
            local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
            bg = Blitbuffer and Blitbuffer.COLOR_WHITE or "#FFFFFF"
        end
    end
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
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

function Util.buildTextLineThemed(text, font_size, max_width, surface, ink)
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Font = Util.tryRequire("ui/font")
    if TextWidget and type(TextWidget.new) == "function" and Font and type(Font.getFace) == "function" then
        return TextWidget:new{
            text = tostring(text or ""),
            face = Font:getFace("cfont", font_size or 16),
            fgcolor = ink,
            max_width = max_width,
        }
    end
    return { _widget_kind = "TextLine", text = tostring(text or ""), fgcolor = ink, bgcolor = surface }
end

-- Blit cover_bb onto target bb with zero-copy in-place host night-mode compensation
-- strictly AFTER blitFrom and BEFORE drawing the cover border (zero copy():invert()).
function Util.paintCoverBlit(bb, cover_bb, rect, theme, screen)
    if type(bb) == "nil" or bb == false or type(rect) ~= "table" then
        return false
    end
    local t = type(theme) == "table" and theme or Util.resolveTheme(nil)
    local surface, ink = Util.resolvePalette(t, screen)
    local rx = math.floor(tonumber(rect.x) or 0)
    local ry = math.floor(tonumber(rect.y) or 0)
    local cw = math.floor(tonumber(rect.w) or 0)
    local ch = math.floor(tonumber(rect.h) or 0)
    if cw <= 0 or ch <= 0 then
        return false
    end
    if type(t.paintRect) == "function" then
        t.paintRect(bb, rx, ry, cw, ch, surface)
    end
    local blit_fn = Util.getMethod(bb, "blitFrom")
    local blitted = false
    if type(cover_bb) ~= "nil" and cover_bb ~= false and blit_fn then
        local get_w = Util.getMethod(cover_bb, "getWidth")
        local get_h = Util.getMethod(cover_bb, "getHeight")
        local raw_w = get_w and get_w(cover_bb) or cw
        local raw_h = get_h and get_h(cover_bb) or ch
        local src_w = math.max(1, math.floor(tonumber(raw_w) or cw))
        local src_h = math.max(1, math.floor(tonumber(raw_h) or ch))
        local draw_w = math.min(cw, src_w)
        local draw_h = math.min(ch, src_h)
        local dst_x = rx + math.floor((cw - draw_w) / 2)
        local dst_y = ry + math.floor((ch - draw_h) / 2)
        local src_x = math.max(0, math.floor((src_w - draw_w) / 2))
        local src_y = math.max(0, math.floor((src_h - draw_h) / 2))
        blit_fn(bb, cover_bb, dst_x, dst_y, src_x, src_y, draw_w, draw_h)
        blitted = true
        if type(t.applyMediaInvertCompensation) == "function" then
            t.applyMediaInvertCompensation(bb, { x = dst_x, y = dst_y, w = draw_w, h = draw_h }, screen)
        end
    end
    if type(t.paintBorder) == "function" then
        t.paintBorder(bb, rx, ry, cw, ch, t.BORDER_THIN or 1, ink)
    end
    return blitted
end

local DetailCoverWidget = {}
DetailCoverWidget.__index = DetailCoverWidget

function DetailCoverWidget:new(o)
    local obj = setmetatable(type(o) == "table" and o or {}, self)
    obj.width = math.max(1, math.floor(tonumber(obj.width) or 140))
    obj.height = math.max(1, math.floor(tonumber(obj.height) or 200))
    obj.dimen = { x = 0, y = 0, w = obj.width, h = obj.height }
    return obj
end

function DetailCoverWidget:getSize()
    return { x = 0, y = 0, w = self.width, h = self.height }
end

function DetailCoverWidget:paintTo(bb, x, y)
    local rx, ry = math.floor(tonumber(x) or 0), math.floor(tonumber(y) or 0)
    self.dimen = { x = rx, y = ry, w = self.width, h = self.height }
    return Util.paintCoverBlit(bb, self.cover_bb, self.dimen, self.theme, self.screen)
end

function DetailCoverWidget:free()
    if self.owns_cover == true and type(self.cover_bb) ~= "nil" then
        Util.freeBlitbuffer(self.cover_bb)
        self.cover_bb = nil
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
    local is_virtual = (raw_book.virtualChapter == true) or (raw_book.virtual_chapter == true)
    local parent_book_id = raw_book.parentBookId or raw_book.parent_book_id
    local pack_chapter_index = tonumber(raw_book.packChapterIndex or raw_book.pack_chapter_index)
    local pack_chapter_count = tonumber(raw_book.packChapterCount or raw_book.pack_chapter_count)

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
        virtualChapter = is_virtual or nil,
        virtual_chapter = is_virtual,
        parent_book_id = parent_book_id ~= nil and tostring(parent_book_id) or nil,
        pack_chapter_index = pack_chapter_index,
        pack_chapter_count = pack_chapter_count,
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
    local base = ""
    if type(rp) == "table" and rp.completed == true then
        base = profile == "EPUB" and _("EPUB · 已读") or _("已读")
    elseif type(rp) == "table" and tonumber(rp.page) and tonumber(rp.page) > 0 then
        if pages > 0 then
            base = string.format("%d/%d", math.floor(tonumber(rp.page)), math.floor(pages))
        else
            base = string.format("P.%d", math.floor(tonumber(rp.page)))
        end
    elseif profile == "EPUB" then
        base = "EPUB"
    elseif pages > 0 then
        base = string.format("%dP", math.floor(pages))
    end
    local is_virtual = (item.virtualChapter == true)
        or (item.virtual_chapter == true)
        or (type(item.raw) == "table" and (item.raw.virtualChapter == true or item.raw.virtual_chapter == true))
    if is_virtual then
        local tag = _("[合集]")
        return (base ~= "") and (tag .. " " .. base) or tag
    end
    return base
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

function FallbackStaticGrid:paintTo(bb, x, y)
    if type(bb) == "nil" or bb == false then
        return
    end
    local t = type(self.theme) == "table" and self.theme or Util.resolveTheme(nil)
    local surface, ink = Util.resolvePalette(t, self.screen)
    local l = type(self.layout) == "table" and self.layout or {}
    local cols = math.max(1, math.floor(tonumber(l.cols) or 3))
    local rows = math.max(1, math.floor(tonumber(l.rows) or 2))
    local pad_x = math.floor(tonumber(l.pad_x) or 16)
    local pad_y = math.floor(tonumber(l.pad_y) or 12)
    local gap_x = math.floor(tonumber(l.gap_x) or 12)
    local gap_y = math.floor(tonumber(l.gap_y) or 12)
    local card_w = math.floor(tonumber(l.card_w) or 200)
    local card_h = math.floor(tonumber(l.card_h) or 300)
    local cover_w = math.floor(tonumber(l.cover_w) or card_w)
    local cover_h = math.floor(tonumber(l.cover_h) or math.floor(card_h * 0.8))
    local title_h = math.max(0, card_h - cover_h)
    local rx = math.floor(tonumber(x) or 0)
    local ry = math.floor(tonumber(y) or 0)
    local grid_w = math.floor(tonumber(l.content_w) or (pad_x * 2 + cols * card_w + math.max(0, cols - 1) * gap_x))
    local grid_h = math.floor(tonumber(l.content_h) or (pad_y * 2 + rows * card_h + math.max(0, rows - 1) * gap_y))
    if type(t.paintRect) == "function" then
        t.paintRect(bb, rx, ry, grid_w, grid_h, surface)
    end
    local max_visible = math.min(#self.items, cols * rows)
    for i = 1, max_visible do
        local item = self.items[i]
        local r = math.floor((i - 1) / cols)
        local c = (i - 1) % cols
        local cx = rx + pad_x + c * (card_w + gap_x)
        local cy = ry + pad_y + r * (card_h + gap_y)
        local key = type(item) == "table" and (item.cover_key or item.id or tostring(i)) or tostring(i)
        local cover_bb = self._covers[key] or (type(item) == "table" and self._covers[item.id] or nil)
        Util.paintCoverBlit(bb, cover_bb, { x = cx, y = cy, w = cover_w, h = cover_h }, t, self.screen)
        if title_h > 0 and type(t.paintText) == "function" and type(item) == "table" and item.title then
            t.paintText(bb, cx, cy + cover_h + 2, card_w, math.max(1, title_h - 2), item.title,
                t.scaleFont(14, self.text_scale), { fg = ink, bg = surface, bold = true, align = "center" })
        end
    end
end

Fallback.StaticGrid = FallbackStaticGrid

local FallbackPagerBar = {}
FallbackPagerBar.__index = FallbackPagerBar

function FallbackPagerBar:new(o)
    o = type(o) == "table" and o or {}
    o.page = o.page or 1
    o.total_pages = o.total_pages or 1
    o.prev_button = Fallback.MonoButton:new{
        text = _("上一页"),
        enabled = o.page > 1,
        callback = o.on_prev,
    }
    o.jump_button = Fallback.MonoButton:new{
        text = string.format(_("第 %d / %d 页"), o.page, o.total_pages),
        enabled = o.total_pages > 1,
        callback = o.on_jump,
    }
    o.next_button = Fallback.MonoButton:new{
        text = _("下一页"),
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
    local black = type(mod.BLACK) ~= "nil" and mod.BLACK or "#000000"
    local white = type(mod.WHITE) ~= "nil" and mod.WHITE or "#FFFFFF"
    return {
        RADIUS = mod.RADIUS ~= nil and mod.RADIUS or 0,
        SUBTLE_RADIUS = mod.SUBTLE_RADIUS ~= nil and mod.SUBTLE_RADIUS or 4,
        PILL_RADIUS = mod.PILL_RADIUS ~= nil and mod.PILL_RADIUS or 10,
        ACTIVE_BAR_H = mod.ACTIVE_BAR_H ~= nil and mod.ACTIVE_BAR_H or 3,
        DEFAULT_ICON_LABEL_MODE = mod.DEFAULT_ICON_LABEL_MODE or "icon_text",
        BORDER_THIN = mod.BORDER_THIN ~= nil and mod.BORDER_THIN or 1,
        BORDER_THICK = mod.BORDER_THICK ~= nil and mod.BORDER_THICK or 2,
        BLACK = black,
        WHITE = white,
        clampTextScale = type(mod.clampTextScale) == "function" and mod.clampTextScale or Fallback.clampTextScale,
        scaleFont = type(mod.scaleFont) == "function" and mod.scaleFont or Fallback.scaleFont,
        lineHeight = type(mod.lineHeight) == "function" and mod.lineHeight or nil,
        newGeom = type(mod.newGeom) == "function" and mod.newGeom or nil,
        getScreenMetrics = type(mod.getScreenMetrics) == "function" and mod.getScreenMetrics or Fallback.getScreenMetrics,
        formatItemBadge = type(mod.formatItemBadge) == "function" and mod.formatItemBadge or Fallback.formatItemBadge,
        normalizeThemeMode = type(mod.normalizeThemeMode) == "function" and mod.normalizeThemeMode or nil,
        normalizeIconLabelMode = type(mod.normalizeIconLabelMode) == "function" and mod.normalizeIconLabelMode or nil,
        setThemeMode = type(mod.setThemeMode) == "function" and mod.setThemeMode or nil,
        getThemeMode = type(mod.getThemeMode) == "function" and mod.getThemeMode or nil,
        isHostNightMode = type(mod.isHostNightMode) == "function" and mod.isHostNightMode or nil,
        resolvePolarity = type(mod.resolvePolarity) == "function" and mod.resolvePolarity or nil,
        getPolarity = type(mod.getPolarity) == "function" and mod.getPolarity or nil,
        resolvePaletteTokens = type(mod.resolvePaletteTokens) == "function" and mod.resolvePaletteTokens or nil,
        surface = type(mod.surface) == "function" and mod.surface or function() return white end,
        ink = type(mod.ink) == "function" and mod.ink or function() return black end,
        accentBg = type(mod.accentBg) == "function" and mod.accentBg or function() return black end,
        accentInk = type(mod.accentInk) == "function" and mod.accentInk or function() return white end,
        applyMediaInvertCompensation = type(mod.applyMediaInvertCompensation) == "function"
            and mod.applyMediaInvertCompensation or nil,
        paintRect = type(mod.paintRect) == "function" and mod.paintRect or nil,
        paintBorder = type(mod.paintBorder) == "function" and mod.paintBorder or nil,
        paintSubtleDivider = type(mod.paintSubtleDivider) == "function" and mod.paintSubtleDivider or nil,
        paintRoundedRect = type(mod.paintRoundedRect) == "function" and mod.paintRoundedRect or nil,
        paintRoundedBorder = type(mod.paintRoundedBorder) == "function" and mod.paintRoundedBorder or nil,
        paintActiveIndicatorBar = type(mod.paintActiveIndicatorBar) == "function"
            and mod.paintActiveIndicatorBar or nil,
        paintText = type(mod.paintText) == "function" and mod.paintText or nil,
        getMethod = type(mod.getMethod) == "function" and mod.getMethod or Util.getMethod,
        MonoButton = type(mod.MonoButton) == "table" and mod.MonoButton or Fallback.MonoButton,
        MonoChip = type(mod.MonoChip) == "table" and mod.MonoChip or Fallback.MonoChip,
        MonoToggleRow = type(mod.MonoToggleRow) == "table" and mod.MonoToggleRow or Fallback.MonoToggleRow,
        MonoHeader = type(mod.MonoHeader) == "table" and mod.MonoHeader or Fallback.MonoHeader,
        MonoDivider = type(mod.MonoDivider) == "table" and mod.MonoDivider or nil,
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
    if opts and type(opts.screen) ~= "nil" then
        return opts.screen or nil
    end
    local dev = (opts and opts.device) or Util.tryRequire("device")
    if type(dev) == "table" and type(dev.screen) ~= "nil" and dev.screen ~= false then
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
    local surface, ink = Util.resolvePalette(theme, view.screen)
    local ts = view.text_scale
    local pad_h = 14
    local pad_v = 8
    local content_w = math.max(200, metrics.w - pad_h * 2)
    local cta_group = HorizontalGroup:new{ align = "center" }
    if view._offline_button then
        cta_group[#cta_group + 1] = view._offline_button
        if HorizontalSpan then
            cta_group[#cta_group + 1] = HorizontalSpan:new{ width = 8 }
        end
    end
    if view._continue_button then
        cta_group[#cta_group + 1] = view._continue_button
    end
    local cta_sz = type(cta_group.getSize) == "function" and cta_group:getSize() or nil
    local actual_cta_w = (type(cta_sz) == "table" and tonumber(cta_sz.w)) or 0
    local cta_w = math.max(140, math.floor(content_w * 0.30), actual_cta_w)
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
            fgcolor = ink,
            bold = true,
            max_width = math.max(60, left_w - back_w - 8),
        },
    }
    left_col[#left_col + 1] = TextWidget:new{
        text = view.stats_text,
        face = Font:getFace("smallinfofont", theme.scaleFont(13, ts)),
        fgcolor = ink,
        max_width = left_w,
    }
    if view._synopsis_button then
        left_col[#left_col + 1] = view._synopsis_button
    elseif view.synopsis_preview ~= "" and TextBoxWidget then
        left_col[#left_col + 1] = TextBoxWidget:new{
            text = view.synopsis_preview,
            face = Font:getFace("smallinfofont", theme.scaleFont(13, ts)),
            fgcolor = ink,
            bgcolor = surface,
            width = left_w,
        }
    end

    -- FrameContainer in KOReader sizes to child width rather than self.width, so insert an
    -- explicit HorizontalSpan filler to right-align [离线下载][继续阅读] and guarantee >= gap_w (12px)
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
            background = surface,
            bordersize = 0,
            margin = 0,
            padding = 0,
            padding_left = spacer_w,
            TextWidget:new{ text = "", face = Font:getFace("smallinfofont", 10), fgcolor = ink },
        }
    end
    top_row[#top_row + 1] = cta_group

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
        background = surface,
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
    local surface, ink, acc_bg, acc_ink = Util.resolvePalette(theme, view.screen)
    local header_frame = prebuilt_header_frame or Util.buildHeaderFrame(view)

    if not (FrameContainer and VerticalGroup and Blitbuffer and header_frame) then
        return {
            _kind = "DetailViewRoot",
            width = metrics.w,
            height = metrics.h,
            radius = theme.RADIUS,
            background = surface,
            foreground = ink,
            accent_bg = acc_bg,
            accent_ink = acc_ink,
            has_bottom_tabs = false,
            has_header_cover = false,
            has_author_list = false,
            has_tag_cloud = false,
            header = {
                background = surface,
                foreground = ink,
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

    local tokens = (type(theme.resolvePaletteTokens) == "function")
        and theme.resolvePaletteTokens(view.screen) or nil
    local divider_color = (tokens and type(tokens.divider) ~= "nil") and tokens.divider or ink
    local root_group = VerticalGroup:new{ align = "left" }
    root_group[#root_group + 1] = header_frame
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = divider_color,
            dimen = { w = metrics.w, h = theme.BORDER_THIN },
        }
    end
    root_group[#root_group + 1] = view.grid
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = divider_color,
            dimen = { w = metrics.w, h = theme.BORDER_THIN },
        }
    end
    root_group[#root_group + 1] = view.pager_bar

    return FrameContainer:new{
        background = surface,
        bordersize = 0,
        radius = theme.RADIUS,
        margin = 0,
        padding = 0,
        width = metrics.w,
        height = metrics.h,
        root_group,
    }
end

local StatusBarWidget = resolveFocusManagerBase():extend{
    width = 1072,
    height = 42,
    text_scale = 1.0,
    left_text = "",
    right_text = "",
    get_texts = nil,
    search_button = nil,
    frontlight_button = nil,
    theme = nil,
    screen = nil,
    get_screen = nil,
    is_focusable = false,
    focusable = false,
}

function StatusBarWidget:init()
    self.width = math.max(120, math.floor(tonumber(self.width) or 1072))
    self.height = math.max(36, math.floor(tonumber(self.height) or 42))
    local theme = self.theme
    if theme and type(theme.newGeom) == "function" then
        self._size = theme.newGeom(0, 0, self.width, self.height)
        self.dimen = self._size:copy()
    else
        self._size = { x = 0, y = 0, w = self.width, h = self.height }
        self.dimen = { x = 0, y = 0, w = self.width, h = self.height }
    end
    if (type(self.frontlight_button) == "table" or type(self.search_button) == "table")
        and theme and type(theme.bindTapHoldGestures) == "function" then
        theme.bindTapHoldGestures(self)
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

function StatusBarWidget:getFocusRow()
    local row = {}
    if type(self.search_button) == "table" and self.search_button.enabled ~= false then
        row[#row + 1] = self.search_button
    end
    if type(self.frontlight_button) == "table" and self.frontlight_button.enabled ~= false then
        row[#row + 1] = self.frontlight_button
    end
    return row
end

local function hitTestStatusButton(btn, ev)
    if type(btn) ~= "table" or btn.enabled == false or type(btn.dimen) ~= "table" then
        return false
    end
    local d = btn.dimen
    local px, py = ev.pos.x, ev.pos.y
    if px >= d.x and px <= (d.x + d.w) and py >= d.y and py <= (d.y + d.h) then
        if type(btn.onTap) == "function" then
            return btn:onTap(ev) ~= false
        elseif type(btn.callback) == "function" then
            btn.callback()
            return true
        end
    end
    return false
end

function StatusBarWidget:onTap(ges, maybe_ges)
    local ev = (type(maybe_ges) == "table" and type(maybe_ges.pos) == "table") and maybe_ges
        or ((type(ges) == "table" and type(ges.pos) == "table") and ges or nil)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if hitTestStatusButton(self.frontlight_button, ev) then
        return true
    end
    if hitTestStatusButton(self.search_button, ev) then
        return true
    end
    return false
end

function StatusBarWidget:onTapSelect(arg, ges)
    return self:onTap(ges or arg)
end

local function estimateStatusTextWidth(theme, text, pt, bold)
    if type(theme) == "table" and type(theme.measureText) == "function" then
        local tw = theme.measureText(text, pt, bold)
        return tonumber(tw) or (#tostring(text or "") * math.ceil(pt * 0.6))
    end
    return #tostring(text or "") * math.ceil(pt * 0.6)
end

local function measureStatusButton(btn, label_text, avail_h, scr, fallback_w)
    btn.text = label_text
    btn.width = nil
    btn.height = avail_h
    btn.screen = scr
    if type(btn._recomputeSize) == "function" then
        btn:_recomputeSize()
    end
    local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = fallback_w, h = avail_h }
    return bsz.w, math.min(avail_h, bsz.h)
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
    if type(bb) == "nil" or bb == false or type(theme) ~= "table" then
        return
    end
    local scr = type(self.get_screen) == "function" and self.get_screen() or self.screen
    local surface, ink = Util.resolvePalette(theme, scr)
    local tokens = type(theme.resolvePaletteTokens) == "function" and theme.resolvePaletteTokens(scr) or nil
    local bar_bg = (tokens and type(tokens.surface_subtle) ~= "nil") and tokens.surface_subtle or surface
    local divider_col = (tokens and type(tokens.divider) ~= "nil") and tokens.divider or ink
    local right_fg = (tokens and type(tokens.ink_secondary) ~= "nil") and tokens.ink_secondary or ink
    local border_thin = theme.BORDER_THIN or 1
    if type(theme.paintRect) == "function" then
        theme.paintRect(bb, rx, ry, w, h, bar_bg)
        theme.paintRect(bb, rx, ry + h - border_thin, w, border_thin, divider_col)
    end
    local ts = self.text_scale or 1.0
    local pad_x = math.floor(14 * ts + 0.5)
    local inner_w = math.max(20, w - 2 * pad_x)
    local pt = type(theme.scaleFont) == "function" and theme.scaleFont(14, ts) or 14

    local fl_btn = self.frontlight_button
    local srch_btn = self.search_button
    local has_fl = type(fl_btn) == "table" and type(fl_btn.paintTo) == "function"
    local has_srch = type(srch_btn) == "table" and type(srch_btn.paintTo) == "function"
    local avail_h = math.max(24, h - border_thin - 6)
    local gap = math.max(8, math.floor(10 * ts + 0.5))
    local btn_gap = math.max(6, math.floor(8 * ts + 0.5))
    local left_tw = estimateStatusTextWidth(theme, self.left_text, pt, true)
    local right_tw = estimateStatusTextWidth(theme, self.right_text, pt, false)

    local fl_w, fl_h = 0, 0
    local srch_w, srch_h = 0, 0
    if has_fl then
        local full_fl = type(fl_btn.full_label) == "string" and fl_btn.full_label or fl_btn.text
        fl_w, fl_h = measureStatusButton(fl_btn, full_fl, avail_h, scr, 72)
    end
    if has_srch then
        local full_srch = type(srch_btn.full_label) == "string" and srch_btn.full_label or srch_btn.text
        srch_w, srch_h = measureStatusButton(srch_btn, full_srch, avail_h, scr, 72)
    end

    local function totalButtonsWidth()
        local bw = 0
        if has_fl then bw = bw + fl_w end
        if has_srch then bw = bw + srch_w end
        if has_fl and has_srch then bw = bw + btn_gap end
        return bw
    end

    -- Narrow-screen degradation priority (KO-P04):
    -- 1) First collapse search capsule to icon-only while preserving full frontlight label;
    -- 2) Only if still tight, degrade frontlight label to compact "☀".
    if has_srch and (left_tw + gap + right_tw + gap + totalButtonsWidth()) > inner_w then
        local compact_srch = type(srch_btn.compact_label) == "string" and srch_btn.compact_label or ""
        srch_w, srch_h = measureStatusButton(srch_btn, compact_srch, avail_h, scr, 32)
    end
    if has_fl and (left_tw + gap + right_tw + gap + totalButtonsWidth()) > inner_w then
        local compact_fl = type(fl_btn.compact_label) == "string" and fl_btn.compact_label or nil
        if compact_fl then
            fl_w, fl_h = measureStatusButton(fl_btn, compact_fl, avail_h, scr, 36)
        end
    end

    local right_cursor = rx + w - pad_x
    local fl_x, fl_y = nil, nil
    if has_fl then
        fl_w = math.min(fl_w, math.max(28, math.floor(inner_w * 0.45)))
        fl_btn.width = fl_w
        fl_btn.height = fl_h
        if type(fl_btn._recomputeSize) == "function" then
            fl_btn:_recomputeSize()
        end
        fl_x = right_cursor - fl_w
        fl_y = ry + math.max(2, math.floor((h - border_thin - fl_h) / 2))
        right_cursor = fl_x - btn_gap
    end

    local srch_x, srch_y = nil, nil
    if has_srch then
        local srch_max_w = math.max(28, math.floor(inner_w * (has_fl and 0.34 or 0.45)))
        srch_w = math.min(srch_w, srch_max_w)
        srch_btn.width = srch_w
        srch_btn.height = srch_h
        if type(srch_btn._recomputeSize) == "function" then
            srch_btn:_recomputeSize()
        end
        srch_x = right_cursor - srch_w
        srch_y = ry + math.max(2, math.floor((h - border_thin - srch_h) / 2))
        right_cursor = srch_x - gap
    elseif has_fl then
        right_cursor = fl_x - gap
    end

    local text_area_w = math.max(20, right_cursor - (rx + pad_x))
    if type(theme.paintText) == "function" then
        local left_w = math.min(
            math.floor(text_area_w * 0.45),
            math.max(math.ceil(left_tw) + math.floor(8 * ts + 0.5), math.floor(48 * ts + 0.5))
        )
        left_w = math.min(left_w, math.max(12, text_area_w - 12))
        local right_w = math.max(0, text_area_w - left_w)
        theme.paintText(bb, rx + pad_x, ry, left_w, h - border_thin, self.left_text, pt, {
            fg = ink, bg = bar_bg, bold = true, align = "left",
        })
        theme.paintText(bb, rx + pad_x + left_w, ry, right_w, h - border_thin, self.right_text, pt, {
            fg = right_fg, bg = bar_bg, bold = false, align = "right",
        })
    end

    if has_srch and srch_x ~= nil then
        srch_btn:paintTo(bb, srch_x, srch_y)
        if not srch_btn.dimen or srch_btn.dimen.x ~= srch_x or srch_btn.dimen.y ~= srch_y then
            srch_btn.dimen = (type(theme.newGeom) == "function")
                and theme.newGeom(srch_x, srch_y, srch_w, srch_h)
                or { x = srch_x, y = srch_y, w = srch_w, h = srch_h }
        end
    end
    if has_fl and fl_x ~= nil then
        fl_btn:paintTo(bb, fl_x, fl_y)
        if not fl_btn.dimen or fl_btn.dimen.x ~= fl_x or fl_btn.dimen.y ~= fl_y then
            fl_btn.dimen = (type(theme.newGeom) == "function")
                and theme.newGeom(fl_x, fl_y, fl_w, fl_h)
                or { x = fl_x, y = fl_y, w = fl_w, h = fl_h }
        end
    end
end

return {
    Util = Util,
    Fallback = Fallback,
    DetailCoverWidget = DetailCoverWidget,
    StatusBarWidget = StatusBarWidget,
    resolveFocusManagerBase = resolveFocusManagerBase,
}
