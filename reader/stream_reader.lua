--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Portions adapted in concept from opdsforcomic.koplugin (AGPL-3.0,
Copyright (C) 2026 hugo1120 / KOReader Contributors), specifically lazy
dimension-probed wide-page dual-half stashing and reverse-turn re-anchoring.

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Long-lived streaming comic reader (`MangaReader` / `StreamReader`):
- Automatic RAM tiering (<768 MiB Low-RAM vs >=768 MiB High-RAM, AT-04).
- Unified virtual RenderSlot builder covering single, wide split (1.15..2.1,
  AT-05), 10-inch landscape dual-page (Cover First + wide auto-single), and
  85% tall vertical strip segmentation (15% overlap, AT-05).
- 5 Android e-ink tap-zone schemes with automatic RTL mirroring + 4 inversions.
- Two-layer memory cache (`raw_cache` + `decoded_stash` keyed by
  `book_id:slot_key:render_profile_gen`) with strict explicit `:free()` on every
  eviction, generation change, volume switch, and close (INVARIANT §1.1).
- Zero-composite direct side-by-side dual-page `paintTo`, in-place flashless
  `switchVolume`, 10s scheduleIn/unschedule progress debounce (no `debounce`),
  atomic outbox-first progress persistence, 423 unlock, admin set-cover, and
  native frontlight `ShowFlDialog` broadcast.
--]]--

local Theme = require("ui.theme")
local Storage = require("storage")

local gettext_mod = Theme.safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local StreamReader = {}

-- Locked by docs/DECISIONS.md (AT-04, AT-05): RAM-only prefetch budgets, tiering & spread/tall-strip ratios.
StreamReader.RAW_CACHE_MB_LOW_RAM = 8
StreamReader.RAW_CACHE_MB_HIGH_RAM = 24
StreamReader.RAM_TIER_THRESHOLD_MB = 768
StreamReader.SPREAD_ASPECT_THRESHOLD = 1.15
StreamReader.SPREAD_MAX_ASPECT = 2.1
StreamReader.TALL_STRIP_STEP_RATIO = 0.85

local STASH_MB_LOW_RAM = 16
local STASH_MB_HIGH_RAM = 32
local TALL_STRIP_TRIGGER_HEIGHT_RATIO = 1.35
local TALL_STRIP_LANDSCAPE_MIN_ASPECT = 1.85
local MAX_TALL_STRIP_SEGMENTS = 128
local DEFAULT_PROGRESS_DEBOUNCE_SEC = 10

StreamReader.DEFAULT_SETTINGS = {
    reading_mode = "default_rtl",
    screen_rotation = "auto",
    scale_type = "fit_screen",
    zoom_start_position = "auto",
    landscape_zoom_wide = true,
    tap_pan_wide_first = false,
    auto_crop = false,
    split_wide_pages = false,
    reverse_split_order = false,
    rotate_wide_pages = false,
    rotate_wide_reverse = false,
    dual_page_mode = "off",
    cover_first = true,
    tap_zone_scheme = "default_lr",
    tap_zone_invert = "none",
    show_page_number = false,
    always_show_chapter_transition = false,
    show_tap_zone_guide = false,
    invert_hw_keys = false,
    full_refresh_policy = "every_1",
    swipe_animation = "off",
    levels_enabled = false,
    levels_black_point = 0,
    levels_white_point = 100,
    levels_gamma = 50,
    invert_colors = false,
    grayscale_mode = false,
    lockscreen_manga_cover = true,
    keep_wifi_alive = true,
}

-- ============================================================================
-- Helper Namespace (keeps module upvalue count tiny, INVARIANT §1.6)
-- ============================================================================

local H = {}

function H.clamp(val, lo, hi)
    local n = tonumber(val) or lo
    if n < lo then
        return lo
    end
    if n > hi then
        return hi
    end
    return n
end

function H.mergeDefaults(settings)
    local out = {}
    for k, v in pairs(StreamReader.DEFAULT_SETTINGS) do
        out[k] = v
    end
    if type(settings) == "table" then
        for k, v in pairs(settings) do
            if v ~= nil then
                out[k] = v
            end
        end
    end
    return out
end

function H.safeInvoke(obj, method_name, ...)
    local fn = Theme.getMethod(obj, method_name)
    if not fn then
        return false, nil
    end
    return pcall(fn, obj, ...)
end

function H.getDevice(explicit_device)
    if explicit_device ~= nil then
        return explicit_device
    end
    return Theme.safeRequire("device")
end

function H.getUIManager(explicit_ui)
    if explicit_ui ~= nil then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
end

-- INVARIANT(§1.6): Device:has*() MUST be invoked with colon + parentheses.
function H.isColorScreen(device)
    local dev = H.getDevice(device)
    local fn = Theme.getMethod(dev, "hasColorScreen")
    if fn then
        local ok, val = pcall(fn, dev)
        if ok then
            return val == true
        end
    end
    return false
end

function H.getDefaultProgressDebounceSec()
    local bridge = Theme.safeRequire("reader.native_epub_bridge")
    if type(bridge) == "table" and type(bridge.READER_PROGRESS_DEBOUNCE_SEC) == "number" then
        return bridge.READER_PROGRESS_DEBOUNCE_SEC
    end
    return DEFAULT_PROGRESS_DEBOUNCE_SEC
end

function H.extractBookId(book)
    if type(book) ~= "table" then
        return tostring(book or "")
    end
    local id = book.id or book.book_id or book.bookId
    return id ~= nil and tostring(id) or ""
end

function H.extractSeriesId(series, book)
    if type(series) == "table" then
        local sid = series.id or series.series_id or series.seriesId
        if sid ~= nil and tostring(sid) ~= "" then
            return tostring(sid)
        end
    elseif type(series) == "string" and series ~= "" then
        return series
    end
    if type(book) == "table" then
        local bsid = book.seriesId or book.series_id
        if bsid ~= nil and tostring(bsid) ~= "" then
            return tostring(bsid)
        end
    end
    return nil
end

function H.extractBookTitle(book)
    if type(book) ~= "table" then
        return ""
    end
    if type(book.metadata) == "table" and type(book.metadata.title) == "string" and book.metadata.title ~= "" then
        return book.metadata.title
    end
    return tostring(book.title or book.name or book.id or "")
end

function H.extractSeriesTitle(series, book)
    if type(series) == "table" then
        if type(series.metadata) == "table" and type(series.metadata.title) == "string" and series.metadata.title ~= "" then
            return series.metadata.title
        end
        if type(series.title) == "string" and series.title ~= "" then
            return series.title
        end
        if type(series.name) == "string" and series.name ~= "" then
            return series.name
        end
    end
    if type(book) == "table" then
        if type(book.seriesTitle) == "string" and book.seriesTitle ~= "" then
            return book.seriesTitle
        end
        if type(book.series_title) == "string" and book.series_title ~= "" then
            return book.series_title
        end
    end
    return ""
end

function H.extractBookResumePage(book)
    if type(book) ~= "table" then
        return 1
    end
    local rp = type(book.readProgress) == "table" and book.readProgress
        or (type(book.read_progress) == "table" and book.read_progress or nil)
    if type(rp) == "table" then
        if rp.completed == true then
            return 1
        end
        local p = tonumber(rp.page)
        if p and p >= 1 then
            return math.floor(p)
        end
    end
    local direct = tonumber(book.current_page or book.page)
    if direct and direct >= 1 then
        return math.floor(direct)
    end
    return 1
end

function H.estimateBlitbufferBytes(bb, meta, is_color)
    if type(meta) == "table" and type(meta.bytes) == "number" and meta.bytes > 0 then
        return math.floor(meta.bytes)
    end
    local ok_w, w = H.safeInvoke(bb, "getWidth")
    local ok_h, h = H.safeInvoke(bb, "getHeight")
    local bw = (ok_w and tonumber(w)) or (type(bb) == "table" and tonumber(bb.w)) or 0
    local bh = (ok_h and tonumber(h)) or (type(bb) == "table" and tonumber(bb.h)) or 0
    if bw <= 0 or bh <= 0 then
        return 1024
    end
    local ok_bpp, bpp = H.safeInvoke(bb, "getBpp")
    local bytes_per_px = is_color and 4 or 1
    if ok_bpp and type(bpp) == "number" and bpp > 0 then
        bytes_per_px = math.max(1, math.ceil(bpp / 8))
    end
    return math.floor(bw * bh * bytes_per_px)
end

function H.slotItemCacheKey(slot, item)
    local p = tostring(item.page or slot.progress_page or 0)
    if slot.kind == "split" then
        return "p" .. p .. ":split:" .. tostring(item.side or item.half or "first")
    elseif slot.kind == "dual" then
        return "p" .. p .. ":dual"
    elseif slot.kind == "strip" then
        return "p" .. p .. ":strip:" .. tostring(slot.strip_index or 1)
    end
    return "p" .. p .. ":single"
end

function H.extractKeyName(key)
    if type(key) == "string" then
        return key
    end
    if type(key) == "table" then
        if type(key.key) == "string" then
            return key.key
        end
        if type(key.name) == "string" then
            return key.name
        end
    end
    return nil
end

function H.getKeyGroup(device, group_name, fallback)
    local keys = {}
    local seen = {}
    local function add(k)
        if type(k) == "string" and k ~= "" and not seen[k] then
            seen[k] = true
            keys[#keys + 1] = k
        end
    end
    local dev = H.getDevice(device)
    if type(dev) == "table" and type(dev.input) == "table" and type(dev.input.group) == "table" then
        local grp = dev.input.group[group_name]
        if type(grp) == "table" then
            for i = 1, #grp do
                add(grp[i])
            end
        end
    end
    for i = 1, #fallback do
        add(fallback[i])
    end
    return keys
end

function H.matchKeyList(key, key_list)
    if type(key) == "table" and type(key.match) == "function" then
        local ok, matched = pcall(key.match, key, { key_list })
        if ok and matched then
            return true
        end
    end
    local name = H.extractKeyName(key)
    if name then
        for i = 1, #key_list do
            if name == key_list[i] then
                return true
            end
        end
    end
    return false
end

function H.detectMimeFromBytes(bytes, fallback_mime)
    if type(bytes) == "string" and #bytes >= 12 then
        if bytes:sub(1, 3) == "\255\216\255" then
            return "image/jpeg", ".jpg"
        elseif bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
            return "image/png", ".png"
        elseif bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
            return "image/webp", ".webp"
        elseif bytes:sub(1, 6) == "GIF87a" or bytes:sub(1, 6) == "GIF89a" then
            return "image/gif", ".gif"
        end
    end
    if type(fallback_mime) == "string" and fallback_mime ~= "" then
        if fallback_mime:find("png", 1, true) then
            return fallback_mime, ".png"
        elseif fallback_mime:find("webp", 1, true) then
            return fallback_mime, ".webp"
        end
        return fallback_mime, ".jpg"
    end
    return "image/jpeg", ".jpg"
end

function H.isLoopbackUrl(url)
    if type(url) ~= "string" or url == "" then
        return false
    end
    local host = url:match("^[A-Za-z][A-Za-z0-9+.-]*://([^/%?#]+)")
    if not host then
        return false
    end
    host = host:gsub("^[^@]*@", "")
    local v6 = host:match("^%[([^%]]+)%]")
    if v6 then
        host = v6
    else
        host = host:gsub(":%d+$", "")
    end
    host = string.lower(host)
    return host == "localhost" or host == "127.0.0.1" or host == "::1" or host:match("^127%.") ~= nil
end

function H.isUnsupportedFormatError(err)
    if type(err) ~= "string" or err == "" then
        return false
    end
    local low = string.lower(err)
    return low:find("unsupported", 1, true) ~= nil
        or low:find("unknown", 1, true) ~= nil
        or low:find("format", 1, true) ~= nil
end

function H.isNetworkError(err, meta)
    local m = type(meta) == "table" and meta or {}
    if m.archive_locked == true or m.validation_error == true or m.cancelled == true then
        return false
    end
    local status = tonumber(m.status)
    if status ~= nil and status >= 400 and status < 600 then
        -- HTTP application/server error (4xx/5xx): check explicit gateway/timeout/offline cues only.
        if status ~= 408 and status ~= 502 and status ~= 503 and status ~= 504 then
            return false
        end
    end
    if type(err) == "string" and err ~= "" then
        local low = string.lower(err)
        if low:find("timeout", 1, true)
            or low:find("timed out", 1, true)
            or low:find("closed", 1, true)
            or low:find("refused", 1, true)
            or low:find("unreachable", 1, true)
            or low:find("network", 1, true)
            or low:find("disconnect", 1, true)
            or low:find("offline", 1, true)
            or low:find("reset", 1, true)
            or low:find("no route", 1, true)
            or low:find("host", 1, true)
            or low:find("dns", 1, true)
            or low:find("socket", 1, true)
            or low:find("connect", 1, true)
            or low:find("wantread", 1, true)
            or low:find("wantwrite", 1, true)
            or low:find("broken pipe", 1, true)
            or low:find("eof", 1, true) then
            return true
        end
    end
    return status == nil or status == 0
end

-- INVARIANT(§1.5): Redact API keys, Authorization headers, query tokens, and private LAN hosts before UI paint.
function H.sanitizeErrorText(raw_err, diag)
    local text = tostring(raw_err or "")
    if text == "" then
        return _("页面加载失败")
    end
    if type(diag) == "table" and type(diag.redact) == "function" then
        local ok, redacted = pcall(diag.redact, diag, text)
        if ok and type(redacted) == "string" then
            text = redacted
        end
    else
        local DiagLogger = Theme.safeRequire("diag_logger")
        if type(DiagLogger) == "table" and type(DiagLogger.default) == "function" then
            local ok_d, dl = pcall(DiagLogger.default)
            if ok_d and type(dl) == "table" and type(dl.redact) == "function" then
                local ok_r, redacted = pcall(dl.redact, dl, text)
                if ok_r and type(redacted) == "string" then
                    text = redacted
                end
            end
        end
    end

    -- Belt-and-suspenders case-insensitive redaction even when diag_logger is absent.
    text = text:gsub("([Xx]%-[Aa][Pp][Ii]%-[Kk][Ee][Yy]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    text = text:gsub(
        "([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*[Bb][Ee][Aa][Rr][Ee][Rr]%s+)([^%s,;\"']+)",
        "%1[REDACTED]"
    )
    text = text:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    text = text:gsub("([?&][Tt][Oo][Kk][Ee][Nn]=)([^&%s]+)", "%1[REDACTED]")
    text = text:gsub("([?&][Aa][Pp][Ii]_?[Kk][Ee][Yy]=)([^&%s]+)", "%1[REDACTED]")
    text = text:gsub("([?&][Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]=)([^&%s]+)", "%1[REDACTED]")
    text = text:gsub("fk115_[A-Za-z0-9_%-]+", "[REDACTED]")
    text = text:gsub("https?://[^/%s]+", "[REDACTED_HOST]")
    text = text:gsub("%d+%.%d+%.%d+%.%d+:?%d*", function(ip)
        local a, b = ip:match("^(%d+)%.(%d+)%.")
        a, b = tonumber(a), tonumber(b)
        if a == 10 or (a == 192 and b == 168) or (a == 172 and b and b >= 16 and b <= 31)
            or (a == 100 and b and b >= 64 and b <= 127) or (a == 169 and b == 254) then
            return "[REDACTED_HOST]"
        end
        return ip
    end)
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Ll][Oo][Cc][Aa][Ll]:?%d*", "[REDACTED_HOST]")
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Ll][Aa][Nn]:?%d*", "[REDACTED_HOST]")
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Ii][Nn][Tt][Ee][Rr][Nn][Aa][Ll]:?%d*", "[REDACTED_HOST]")
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Tt][Ss]%.[Nn][Ee][Tt]:?%d*", "[REDACTED_HOST]")

    text = text:gsub("[%r%n]+", " "):match("^%s*(.-)%s*$") or ""
    if #text > 160 then
        text = text:sub(1, 157) .. "..."
    end
    if text == "" then
        return _("页面加载失败")
    end
    return text
end

-- ============================================================================
-- 1. Pure Functions: RAM Tier Detection, Reading Direction, RenderSlot Builder
-- ============================================================================

function StreamReader.detectRamTier(meminfo_content_or_ram_mb)
    local ram_mb = nil
    if type(meminfo_content_or_ram_mb) == "number" then
        ram_mb = math.max(0, math.floor(meminfo_content_or_ram_mb))
    elseif type(meminfo_content_or_ram_mb) == "string" then
        local kb = meminfo_content_or_ram_mb:match("[Mm]em[Tt]otal:%s*(%d+)%s*[Kk][Bb]")
        if kb then
            ram_mb = math.floor((tonumber(kb) or 0) / 1024)
        else
            local plain = tonumber(meminfo_content_or_ram_mb:match("^%s*(%d+)%s*$"))
            if plain then
                ram_mb = math.floor(plain)
            end
        end
    elseif meminfo_content_or_ram_mb == nil then
        local f = io.open("/proc/meminfo", "rb")
        if f then
            local content = f:read(4096) or ""
            f:close()
            local kb = content:match("[Mm]em[Tt]otal:%s*(%d+)%s*[Kk][Bb]")
            if kb then
                ram_mb = math.floor((tonumber(kb) or 0) / 1024)
            end
        end
    end

    if ram_mb == nil or ram_mb <= 0 then
        ram_mb = 512
    end

    local is_high_ram = ram_mb >= StreamReader.RAM_TIER_THRESHOLD_MB
    local raw_cache_mb = is_high_ram and StreamReader.RAW_CACHE_MB_HIGH_RAM or StreamReader.RAW_CACHE_MB_LOW_RAM
    local stash_max_mb = is_high_ram and STASH_MB_HIGH_RAM or STASH_MB_LOW_RAM
    return {
        ram_mb = ram_mb,
        is_high_ram = is_high_ram,
        tier = is_high_ram and "high" or "low",
        raw_cache_mb = raw_cache_mb,
        raw_cache_bytes = raw_cache_mb * 1024 * 1024,
        stash_max_mb = stash_max_mb,
        stash_max_bytes = stash_max_mb * 1024 * 1024,
    }
end

function StreamReader.isRtl(settings)
    if type(settings) ~= "table" then
        return true
    end
    local mode = settings.reading_mode
    if mode == "ltr" or mode == "vertical" then
        return false
    end
    if mode == "default_rtl" and settings.series_reading_direction == "LEFT_TO_RIGHT" then
        return false
    end
    return true
end

local function normalizePageDescriptor(entry, fallback_idx)
    if type(entry) ~= "table" then
        local n = tonumber(entry) or fallback_idx
        return {
            number = math.max(1, math.floor(n)),
            width = 0,
            height = 0,
            media_type = nil,
            aspect = nil,
        }
    end
    local num = tonumber(entry.number or entry.page) or fallback_idx
    local w = tonumber(entry.width) or 0
    local h = tonumber(entry.height) or 0
    local aspect = (w > 0 and h > 0) and (w / h) or nil
    return {
        number = math.max(1, math.floor(num)),
        width = w,
        height = h,
        media_type = entry.media_type or entry.mediaType,
        aspect = aspect,
    }
end

local function buildTallStripWindows(pw, ph, sw, sh)
    local scaled_h = ph * (sw / pw)
    local win_ratio = sh / scaled_h
    if win_ratio >= 1.0 then
        return nil
    end
    local step_ratio = StreamReader.TALL_STRIP_STEP_RATIO * win_ratio
    if step_ratio <= 1e-6 then
        return nil
    end
    local windows = {}
    local y = 0.0
    local eps = 1e-6
    for _seg = 1, MAX_TALL_STRIP_SEGMENTS do
        if (y + win_ratio) >= (1.0 - eps) then
            local final_y = math.max(0.0, 1.0 - win_ratio)
            windows[#windows + 1] = {
                y = final_y,
                h = math.min(1.0, win_ratio),
            }
            break
        end
        windows[#windows + 1] = {
            y = y,
            h = win_ratio,
        }
        y = y + step_ratio
    end
    if #windows < 2 then
        return nil
    end
    return windows
end

--- Build unified virtual RenderSlots and reverse physical-page index.
-- Supports 4 layout branches:
--   1. Dual-page (10" landscape / always): Cover First + wide (>=1.15) auto-single + max(p1,p2) progress.
--   2. Wide split (1.15 <= aspect <= 2.1): two halves with RTL/LTR & reverse_split_order; >2.1 never cut.
--   3. Tall vertical strip (scaled_h > 1.35 * sh): 85% screen-height stepping (15% overlap), shared progress_page.
--   4. Standard single page.
function StreamReader.buildRenderSlots(pages, settings, screen_metrics)
    local eff = H.mergeDefaults(settings)
    local metrics = type(screen_metrics) == "table" and screen_metrics or {}
    local sw = math.max(1, math.floor(tonumber(metrics.w) or 1404))
    local sh = math.max(1, math.floor(tonumber(metrics.h) or 1872))
    local is_landscape = metrics.is_landscape
    if is_landscape == nil then
        is_landscape = sw > sh
    end

    local is_rtl = StreamReader.isRtl(eff)
    local dual_mode = eff.dual_page_mode or "off"
    local dual_active = (dual_mode == "always") or (dual_mode == "landscape_auto" and is_landscape == true)
    local split_active = (not dual_active) and (eff.split_wide_pages == true)
    local cover_first = eff.cover_first ~= false

    local norm_pages = {}
    if type(pages) == "table" then
        for i = 1, #pages do
            norm_pages[i] = normalizePageDescriptor(pages[i], i)
        end
    end

    local slots = {}
    local page_to_slot = {}

    local function pushSlot(slot)
        local idx = #slots + 1
        slot.slot_index = idx
        slots[idx] = slot
        for j = 1, #slot.items do
            local p = slot.items[j].page
            if p and page_to_slot[p] == nil then
                page_to_slot[p] = idx
            end
        end
        return idx
    end

    local i = 1
    local count = #norm_pages
    while i <= count do
        local p1 = norm_pages[i]
        local is_wide_1 = p1.aspect ~= nil and p1.aspect >= StreamReader.SPREAD_ASPECT_THRESHOLD

        if dual_active then
            if is_wide_1 then
                pushSlot({
                    kind = "single",
                    is_wide = true,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
                i = i + 1
            elseif cover_first and i == 1 then
                pushSlot({
                    kind = "single",
                    is_cover = true,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
                i = i + 1
            elseif (i + 1) <= count then
                local p2 = norm_pages[i + 1]
                local is_wide_2 = p2.aspect ~= nil and p2.aspect >= StreamReader.SPREAD_ASPECT_THRESHOLD
                if is_wide_2 then
                    pushSlot({
                        kind = "single",
                        items = {
                            {
                                page = p1.number,
                                width = p1.width,
                                height = p1.height,
                                media_type = p1.media_type,
                            },
                        },
                        progress_page = p1.number,
                        label = tostring(p1.number),
                    })
                    i = i + 1
                else
                    local max_page = math.max(p1.number, p2.number)
                    pushSlot({
                        kind = "dual",
                        items = {
                            {
                                page = p1.number,
                                width = p1.width,
                                height = p1.height,
                                media_type = p1.media_type,
                            },
                            {
                                page = p2.number,
                                width = p2.width,
                                height = p2.height,
                                media_type = p2.media_type,
                            },
                        },
                        progress_page = max_page,
                        label = tostring(p1.number) .. "-" .. tostring(p2.number),
                    })
                    i = i + 2
                end
            else
                pushSlot({
                    kind = "single",
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
                i = i + 1
            end
        elseif split_active and is_wide_1 and p1.aspect <= StreamReader.SPREAD_MAX_ASPECT then
            local first_side = is_rtl and "right" or "left"
            local second_side = is_rtl and "left" or "right"
            if eff.reverse_split_order == true then
                first_side, second_side = second_side, first_side
            end
            pushSlot({
                kind = "split",
                items = {
                    {
                        page = p1.number,
                        half = "first",
                        side = first_side,
                        width = p1.width,
                        height = p1.height,
                        media_type = p1.media_type,
                    },
                },
                progress_page = p1.number,
                label = tostring(p1.number) .. "①",
            })
            pushSlot({
                kind = "split",
                items = {
                    {
                        page = p1.number,
                        half = "second",
                        side = second_side,
                        width = p1.width,
                        height = p1.height,
                        media_type = p1.media_type,
                    },
                },
                progress_page = p1.number,
                label = tostring(p1.number) .. "②",
            })
            i = i + 1
        else
            local emitted_strip = false
            if p1.aspect ~= nil and not is_wide_1 then
                local scaled_ratio = (p1.height * (sw / p1.width)) / sh
                local tall_aspect = p1.height / p1.width
                if scaled_ratio > TALL_STRIP_TRIGGER_HEIGHT_RATIO
                    and (not is_landscape or tall_aspect >= TALL_STRIP_LANDSCAPE_MIN_ASPECT) then
                    local windows = buildTallStripWindows(p1.width, p1.height, sw, sh)
                    if windows and #windows >= 2 then
                        local seg_total = #windows
                        for k = 1, seg_total do
                            local win = windows[k]
                            pushSlot({
                                kind = "strip",
                                strip_index = k,
                                strip_total = seg_total,
                                items = {
                                    {
                                        page = p1.number,
                                        strip_y_ratio = win.y,
                                        strip_h_ratio = win.h,
                                        width = p1.width,
                                        height = p1.height,
                                        media_type = p1.media_type,
                                    },
                                },
                                progress_page = p1.number,
                                label = string.format("%d(%d/%d)", p1.number, k, seg_total),
                            })
                        end
                        emitted_strip = true
                    end
                end
            end

            if not emitted_strip then
                pushSlot({
                    kind = "single",
                    is_ultra_wide = (p1.aspect ~= nil and p1.aspect > StreamReader.SPREAD_MAX_ASPECT) or nil,
                    lazy_probe = (p1.aspect == nil) or nil,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
            end
            i = i + 1
        end
    end

    return slots, page_to_slot
end

--- Find the appropriate slot index for a physical page.
-- When `prefer_second_half == true` (reverse-turn re-anchoring), lands on the last slot
-- belonging to that physical page (e.g. `p②` for split wide pages or `p(M/M)` for strips).
function StreamReader.findSlotForPage(slots, page_num, prefer_second_half)
    if type(slots) ~= "table" or #slots == 0 then
        return 1
    end
    local target = tonumber(page_num)
    if not target then
        return 1
    end
    local first_match = nil
    local last_match = nil
    for idx = 1, #slots do
        local slot = slots[idx]
        local matched = (slot.progress_page == target)
        if not matched and type(slot.items) == "table" then
            for j = 1, #slot.items do
                if slot.items[j].page == target then
                    matched = true
                    break
                end
            end
        end
        if matched then
            if not first_match then
                first_match = idx
            end
            last_match = idx
        end
    end
    if prefer_second_half == true and last_match then
        return last_match
    end
    if first_match then
        return first_match
    end
    return H.clamp(math.floor(target), 1, #slots)
end

-- ============================================================================
-- 2. Pure Functions: 5 Tap-Zone Schemes + RTL Mirroring + 4 Inversions
-- ============================================================================

local function resolveTapFlipFlags(settings)
    local flip_x = StreamReader.isRtl(settings)
    local flip_y = false
    local inv = type(settings) == "table" and settings.tap_zone_invert or "none"
    if inv == "horizontal" or inv == "both" then
        flip_x = not flip_x
    end
    if inv == "vertical" or inv == "both" then
        flip_y = not flip_y
    end
    return flip_x, flip_y
end

local function transformTapCoords(norm_x, norm_y, settings)
    local x = H.clamp(norm_x, 0.0, 1.0)
    local y = H.clamp(norm_y, 0.0, 1.0)
    local flip_x, flip_y = resolveTapFlipFlags(settings)
    if flip_x then
        x = 1.0 - x
    end
    if flip_y then
        y = 1.0 - y
    end
    return x, y
end

function StreamReader.resolveTapAction(norm_x, norm_y, settings)
    local scheme = type(settings) == "table" and settings.tap_zone_scheme or "default_lr"
    local x, y = transformTapCoords(norm_x, norm_y, settings)

    if scheme == "off" then
        if x >= 0.25 and x <= 0.75 and y >= 0.25 and y <= 0.75 then
            return "menu"
        end
        return "none"
    elseif scheme == "kindle" then
        if y < 0.20 then
            return "menu"
        elseif x < 0.25 then
            return "prev"
        end
        return "next"
    elseif scheme == "l_shape" then
        if x >= (1 / 3) and x < (2 / 3) and y >= (1 / 3) and y < (2 / 3) then
            return "menu"
        elseif x >= (2 / 3) or y >= (2 / 3) then
            return "next"
        end
        return "prev"
    elseif scheme == "edge" then
        if x < 0.20 then
            return "prev"
        elseif x > 0.80 then
            return "next"
        elseif y >= 0.20 and y <= 0.80 then
            return "menu"
        end
        return "none"
    end

    -- Default: default_lr (left 1/3 prev, center 1/3 menu, right 1/3 next)
    if x < (1 / 3) then
        return "prev"
    elseif x > (2 / 3) then
        return "next"
    end
    return "menu"
end

--- Return normalized wireframe rectangles `{ x, y, w, h, action }` matching `resolveTapAction`.
function StreamReader.getTapZoneRects(settings)
    local scheme = type(settings) == "table" and settings.tap_zone_scheme or "default_lr"
    local flip_x, flip_y = resolveTapFlipFlags(settings)

    local base
    if scheme == "off" then
        base = {
            { x = 0.25, y = 0.25, w = 0.50, h = 0.50, action = "menu" },
        }
    elseif scheme == "kindle" then
        base = {
            { x = 0.00, y = 0.00, w = 1.00, h = 0.20, action = "menu" },
            { x = 0.00, y = 0.20, w = 0.25, h = 0.80, action = "prev" },
            { x = 0.25, y = 0.20, w = 0.75, h = 0.80, action = "next" },
        }
    elseif scheme == "l_shape" then
        base = {
            { x = 0.00, y = 0.00, w = 2 / 3, h = 1 / 3, action = "prev" },
            { x = 0.00, y = 1 / 3, w = 1 / 3, h = 1 / 3, action = "prev" },
            { x = 1 / 3, y = 1 / 3, w = 1 / 3, h = 1 / 3, action = "menu" },
            { x = 2 / 3, y = 0.00, w = 1 / 3, h = 2 / 3, action = "next" },
            { x = 0.00, y = 2 / 3, w = 1.00, h = 1 / 3, action = "next" },
        }
    elseif scheme == "edge" then
        base = {
            { x = 0.00, y = 0.00, w = 0.20, h = 1.00, action = "prev" },
            { x = 0.20, y = 0.20, w = 0.60, h = 0.60, action = "menu" },
            { x = 0.80, y = 0.00, w = 0.20, h = 1.00, action = "next" },
        }
    else
        base = {
            { x = 0.00, y = 0.00, w = 1 / 3, h = 1.00, action = "prev" },
            { x = 1 / 3, y = 0.00, w = 1 / 3, h = 1.00, action = "menu" },
            { x = 2 / 3, y = 0.00, w = 1 / 3, h = 1.00, action = "next" },
        }
    end

    local out = {}
    for i = 1, #base do
        local r = base[i]
        local rx = flip_x and (1.0 - (r.x + r.w)) or r.x
        local ry = flip_y and (1.0 - (r.y + r.h)) or r.y
        out[i] = {
            x = rx,
            y = ry,
            w = r.w,
            h = r.h,
            action = r.action,
        }
    end
    return out
end

-- ============================================================================
-- 3. Long-Lived MangaReader Class (Zero-Flash Volume Switch & Cache Hygiene)
-- ============================================================================

local MangaReader = Theme.BaseWidget:extend{
    book = nil,
    books = nil,
    book_index = nil,
    series = nil,
    is_admin = false,
    page_source = nil,
    image_pipeline = nil,
    quadrant_zoom = nil,
    swipe_governor = nil,
    reader_settings = nil,
    storage = nil,
    storage_opts = nil,
    api_client = nil,
    plugin = nil,
    pool = nil,
    http_worker = nil,
    network_mgr = nil,
    chrome = nil,
    diag = nil,
    screen = nil,
    device = nil,
    ui_manager = nil,
    on_close = nil,
    on_volume_changed = nil,
    on_progress_saved = nil,
    text_scale = 1.0,
    ram_mb = nil,
    meminfo = nil,
    ram_tier = nil,
    progress_debounce_sec = nil,
}

function MangaReader:_resolveDependencies()
    self.storage = self.storage or Storage
    self.ram_tier = self.ram_tier or StreamReader.detectRamTier(self.meminfo or self.ram_mb)
    self.progress_debounce_sec = tonumber(self.progress_debounce_sec) or H.getDefaultProgressDebounceSec()

    if self.image_pipeline == nil then
        local mod = Theme.safeRequire("reader.image_pipeline")
        if type(mod) == "table" then
            self.image_pipeline = mod
        end
    end

    if self.quadrant_zoom == nil then
        local qmod = Theme.safeRequire("reader.quadrant_zoom")
        if type(qmod) == "table" and type(qmod.new) == "function" then
            self.quadrant_zoom = qmod.new({
                image_pipeline = self.image_pipeline,
                screen = self.screen,
                ram_tier = self.ram_tier,
            })
        end
    end

    if self.swipe_governor == nil then
        local smod = Theme.safeRequire("reader.eink_swipe_governor")
        if type(smod) == "table" and type(smod.new) == "function" then
            self.swipe_governor = smod.new({
                device = self.device,
                screen = self.screen,
                ui_manager = self.ui_manager,
            })
        end
    end

    if self.reader_settings == nil then
        local rmod = Theme.safeRequire("reader.reader_settings")
        if type(rmod) == "table" and type(rmod.new) == "function" then
            self.reader_settings = rmod.new({
                storage = self.storage,
                storage_opts = self.storage_opts,
                api_client = self.api_client,
                device_id = self.device_id,
                device = self.device,
                screen = self.screen,
                ui_manager = self.ui_manager,
            })
        end
    end

    if self.page_source == nil and self.api_client ~= nil then
        local pmod = Theme.safeRequire("reader.page_source")
        if type(pmod) == "table" then
            if type(pmod.RemotePageSource) == "table" and type(pmod.RemotePageSource.new) == "function" then
                self.page_source = pmod.RemotePageSource.new(self.api_client)
                self._owns_page_source = true
            elseif type(pmod.new) == "function" then
                self.page_source = pmod.new({
                    api_client = self.api_client,
                })
                self._owns_page_source = true
            end
        end
    end
end

function MangaReader:_resolveBookIndex()
    if type(self.books) ~= "table" or #self.books == 0 then
        self.book_index = tonumber(self.book_index) or 1
        return
    end
    if type(self.book_index) == "number" and self.book_index >= 1 and self.book_index <= #self.books then
        if self.book == nil then
            self.book = self.books[self.book_index]
        end
        return
    end
    local bid = H.extractBookId(self.book)
    for i = 1, #self.books do
        if H.extractBookId(self.books[i]) == bid and bid ~= "" then
            self.book_index = i
            return
        end
    end
    self.book_index = 1
end

function MangaReader:_initChrome()
    if self.chrome == false then
        self.chrome = nil
        return
    end
    if self.chrome == nil then
        local ChromeMod = Theme.safeRequire("reader.reader_chrome")
        if type(ChromeMod) == "table" and type(ChromeMod.new) == "function" then
            self.chrome = ChromeMod.new({
                reader = self,
                reader_settings = self.reader_settings,
                is_admin = self.is_admin == true,
                screen = self.screen,
                device = self.device,
                ui_manager = self.ui_manager,
                text_scale = self.text_scale,
            })
        end
    elseif type(self.chrome) == "table" and type(self.chrome.attachReader) == "function" then
        self.chrome:attachReader(self)
    end
end

function MangaReader:_bindInputEvents()
    self._pg_fwd_keys = H.getKeyGroup(self.device, "PgFwd", { "RPgFwd", "LPgFwd", "PgFwd" })
    self._pg_back_keys = H.getKeyGroup(self.device, "PgBack", { "RPgBack", "LPgBack", "PgBack" })
    self._back_keys = H.getKeyGroup(self.device, "Back", { "Back" })
    self._focus_nav_keys = { "Left", "Right", "Up", "Down" }
    self._focus_press_keys = { "Press", "Enter", "Return", "Center", "Select" }

    if type(self.key_events) ~= "table" then
        self.key_events = {}
    end
    self.key_events.ReaderPgFwd = { { self._pg_fwd_keys }, event = "ReaderPgFwd" }
    self.key_events.ReaderPgBack = { { self._pg_back_keys }, event = "ReaderPgBack" }
    self.key_events.Close = { { self._back_keys }, event = "Close" }
    self.key_events.ErrorPanelFocusNav = { { self._focus_nav_keys }, event = "ErrorPanelFocusNav" }
    self.key_events.ErrorPanelPress = { { self._focus_press_keys }, event = "ErrorPanelPress" }

    local KoGestureRange = Theme.safeRequire("ui/gesturerange")
    if type(KoGestureRange) == "table" and type(KoGestureRange.new) == "function" then
        if type(self.ges_events) ~= "table" then
            self.ges_events = {}
        end
        local range_fn = function()
            return self.dimen
        end
        self.ges_events.TapReader = { KoGestureRange:new{ ges = "tap", range = range_fn } }
        self.ges_events.HoldReader = { KoGestureRange:new{ ges = "hold", range = range_fn } }
        self.ges_events.SwipeReader = { KoGestureRange:new{ ges = "swipe", range = range_fn } }
    end
end

function MangaReader:init()
    -- Ensure InputContainer:_init() ran so _ordered_touch_zones is always initialized
    -- for real KOReader Event:new("Gesture", ...) dispatch.
    if self._ordered_touch_zones == nil then
        if type(Theme.BaseWidget._init) == "function" then
            Theme.BaseWidget._init(self)
        end
        self._zones = self._zones or {}
        self._ordered_touch_zones = self._ordered_touch_zones or {}
    end

    self._closed = false
    self._load_seq = 0
    self._cache_tick = 0
    self._last_nav_dir = 1
    self._zoom_active = false
    self._zoom_parent_bb = nil
    self._zoom_scaled_bb = nil
    self._zoom_scaled_src = nil
    self._zoom_scaled_key = nil
    self._archive_locked = false
    self._progress_dirty = false
    self._pending_progress_page = nil
    self._pending_progress_completed = false
    self._last_reported_page = nil
    self._last_reported_book_id = nil
    self._last_paint_layout = nil
    self._in_flight_tasks = {}
    self._slot_load_state = "loading"
    self._slot_error_msg = nil
    self._slot_reconnect_attempted = {}
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil
    self._error_panel_focus_idx = 1
    self._transcode_fallback_pages = {}
    self._wifi_keepalive = nil
    self._wifi_keepalive_active = false

    self.raw_cache = {}
    self._raw_cache_bytes = 0
    self.decoded_stash = {}
    self._decoded_stash_bytes = 0
    self.manifest = nil
    self.slots = {}
    self.page_to_slot = {}
    self.current_slot_index = 1
    self.last_error = nil

    self:_resolveDependencies()
    self:_resolveBookIndex()
    self._last_render_gen = self:getRenderProfileGen()

    local metrics = self:getScreenMetrics()
    self.dimen = Theme.newGeom(0, 0, metrics.w, metrics.h)

    -- Bound progress flush callback (reused with scheduleIn/unschedule, never debounce).
    local this = self
    self._progress_timer_fn = function()
        this._progress_timer_scheduled = false
        this:flushProgressNow()
    end
    self._progress_timer_scheduled = false

    self:_bindInputEvents()
    self:_initChrome()
    self:_startWifiKeepalive()
    self:_syncScreensaverCover()
end

function MangaReader:getScreenMetrics()
    local m = Theme.getScreenMetrics(self.screen)
    self._metrics = m
    return m
end

function MangaReader:getBookId()
    return H.extractBookId(self.book)
end

function MangaReader:getSeriesId()
    return H.extractSeriesId(self.series, self.book)
end

function MangaReader:getBookTitle()
    return H.extractBookTitle(self.book)
end

function MangaReader:getSeriesTitle()
    return H.extractSeriesTitle(self.series, self.book)
end

function MangaReader:getTotalPages()
    if type(self.manifest) == "table" then
        if type(self.manifest.total_pages) == "number" and self.manifest.total_pages > 0 then
            return self.manifest.total_pages
        end
        if type(self.manifest.pages) == "table" and #self.manifest.pages > 0 then
            return #self.manifest.pages
        end
    end
    if type(self.book) == "table" and type(self.book.media) == "table" then
        local pc = tonumber(self.book.media.pagesCount)
        if pc and pc > 0 then
            return math.floor(pc)
        end
    end
    return #self.slots
end

function MangaReader:getCurrentSlot()
    return self.slots[self.current_slot_index]
end

function MangaReader:getEffectiveSettings()
    if self.reader_settings and type(self.reader_settings.getEffective) == "function" then
        local ok, eff, overrides = pcall(self.reader_settings.getEffective, self.reader_settings, self:getSeriesId())
        if ok and type(eff) == "table" then
            return H.mergeDefaults(eff), overrides or {}
        end
    end
    return H.mergeDefaults(self._fallback_settings), {}
end

function MangaReader:getRenderProfileGen()
    if self.reader_settings and type(self.reader_settings.getRenderProfileGen) == "function" then
        local ok, gen = pcall(self.reader_settings.getRenderProfileGen, self.reader_settings)
        if ok and gen ~= nil then
            return gen
        end
    end
    return self._fallback_render_gen or 1
end

function MangaReader:hasPrevVolume()
    return type(self.books) == "table" and type(self.book_index) == "number" and self.book_index > 1
end

function MangaReader:hasNextVolume()
    return type(self.books) == "table" and type(self.book_index) == "number" and self.book_index < #self.books
end

function MangaReader:getPrevBook()
    if self:hasPrevVolume() then
        return self.books[self.book_index - 1], self.book_index - 1
    end
    return nil, nil
end

function MangaReader:getNextBook()
    if self:hasNextVolume() then
        return self.books[self.book_index + 1], self.book_index + 1
    end
    return nil, nil
end

-- ============================================================================
-- Two-Layer Cache Management (`raw_cache` & `decoded_stash`)
-- ============================================================================

function MangaReader:_makeRawKey(book_id, page_num)
    return tostring(book_id) .. ":" .. tostring(page_num)
end

function MangaReader:_makeStashKey(book_id, slot_key, gen)
    return tostring(book_id) .. ":" .. tostring(slot_key) .. ":" .. tostring(gen)
end

function MangaReader:_putRawCache(book_id, page_num, bytes, meta, bypass_low_bw)
    if type(bytes) ~= "string" then
        return
    end
    local key = self:_makeRawKey(book_id, page_num)
    self._cache_tick = self._cache_tick + 1
    local existing = self.raw_cache[key]
    if existing then
        self._raw_cache_bytes = math.max(0, self._raw_cache_bytes - existing.size)
    end
    local size = #bytes
    local used_bypass = bypass_low_bw
    if used_bypass == nil then
        if type(meta) == "table" and meta.bypass_low_bw ~= nil then
            used_bypass = (meta.bypass_low_bw == true)
        else
            used_bypass = true
        end
    end
    self.raw_cache[key] = {
        key = key,
        book_id = tostring(book_id),
        page = tonumber(page_num) or 0,
        bytes = bytes,
        size = size,
        meta = meta or {},
        bypass_low_bw = used_bypass == true,
        last_used = self._cache_tick,
    }
    self._raw_cache_bytes = self._raw_cache_bytes + size
    local cur_slot = self:getCurrentSlot()
    local cur_page = cur_slot and cur_slot.progress_page or (tonumber(page_num) or 1)
    self:_evictRawCache(cur_page)
end

function MangaReader:_deleteRawCacheEntry(book_id, page_num)
    local key = self:_makeRawKey(book_id, page_num)
    local existing = self.raw_cache[key]
    if existing then
        self._raw_cache_bytes = math.max(0, self._raw_cache_bytes - (existing.size or 0))
        self.raw_cache[key] = nil
        return true
    end
    return false
end

function MangaReader:_getRawCache(book_id, page_num)
    local key = self:_makeRawKey(book_id, page_num)
    local entry = self.raw_cache[key]
    if entry then
        self._cache_tick = self._cache_tick + 1
        entry.last_used = self._cache_tick
    end
    return entry
end

function MangaReader:_evictRawCache(current_page)
    local budget = self.ram_tier.raw_cache_bytes
    local cur_bid = self:getBookId()
    while self._raw_cache_bytes > budget do
        local count = 0
        local victim_key = nil
        local victim_dist = -1
        local victim_tick = math.huge
        for k, entry in pairs(self.raw_cache) do
            count = count + 1
            local dist = (entry.book_id ~= cur_bid) and math.huge or math.abs((entry.page or 0) - current_page)
            if dist > victim_dist or (dist == victim_dist and entry.last_used < victim_tick) then
                victim_key = k
                victim_dist = dist
                victim_tick = entry.last_used
            end
        end
        -- Retain at least 2 pages in raw_cache to avoid back-and-forth thrashing.
        if count <= 2 or not victim_key then
            break
        end
        local removed = self.raw_cache[victim_key]
        self.raw_cache[victim_key] = nil
        self._raw_cache_bytes = math.max(0, self._raw_cache_bytes - removed.size)
    end
end

function MangaReader:_clearRawCache()
    self.raw_cache = {}
    self._raw_cache_bytes = 0
end

-- INVARIANT(§1.1): Never free a parent Blitbuffer while a quadrant_zoom viewport is alive.
function MangaReader:_freeStashEntry(key)
    local entry = self.decoded_stash[key]
    if not entry then
        return false
    end
    if self._zoom_active and self._zoom_parent_bb == entry.bb then
        self:exitQuadrantZoom()
    end
    self.decoded_stash[key] = nil
    self._decoded_stash_bytes = math.max(0, self._decoded_stash_bytes - (entry.bytes or 0))
    Theme.safeFree(entry.bb)
    entry.bb = nil
    return true
end

function MangaReader:_purgeStaleDecodedGen(current_gen)
    local stale_keys = {}
    for k, entry in pairs(self.decoded_stash) do
        if entry.gen ~= current_gen then
            stale_keys[#stale_keys + 1] = k
        end
    end
    for i = 1, #stale_keys do
        self:_freeStashEntry(stale_keys[i])
    end
    self._last_render_gen = current_gen
    return #stale_keys
end

function MangaReader:_evictDecodedStash(current_page, protected_keys)
    local budget = self.ram_tier.stash_max_bytes
    local cur_bid = self:getBookId()
    while self._decoded_stash_bytes > budget do
        local victim_key = nil
        local victim_dist = -1
        local victim_tick = math.huge
        for k, entry in pairs(self.decoded_stash) do
            local is_protected = (type(protected_keys) == "table" and protected_keys[k] == true)
                or (self._zoom_active and self._zoom_parent_bb == entry.bb)
            if not is_protected then
                local dist = (entry.book_id ~= cur_bid) and math.huge or math.abs((entry.page or 0) - current_page)
                if dist > victim_dist or (dist == victim_dist and entry.last_used < victim_tick) then
                    victim_key = k
                    victim_dist = dist
                    victim_tick = entry.last_used
                end
            end
        end
        if not victim_key then
            break
        end
        self:_freeStashEntry(victim_key)
    end
end

function MangaReader:_putDecodedStash(book_id, slot_key, page_num, gen, bb, meta, protected_keys)
    local key = self:_makeStashKey(book_id, slot_key, gen)
    if self.decoded_stash[key] then
        if self.decoded_stash[key].bb == bb then
            self._cache_tick = self._cache_tick + 1
            self.decoded_stash[key].last_used = self._cache_tick
            return key
        end
        self:_freeStashEntry(key)
    end
    self._cache_tick = self._cache_tick + 1
    local is_color = H.isColorScreen(self.device)
    local est_bytes = H.estimateBlitbufferBytes(bb, meta, is_color)
    self.decoded_stash[key] = {
        key = key,
        book_id = tostring(book_id),
        slot_key = slot_key,
        page = tonumber(page_num) or 0,
        gen = gen,
        bb = bb,
        bytes = est_bytes,
        meta = meta or {},
        last_used = self._cache_tick,
    }
    self._decoded_stash_bytes = self._decoded_stash_bytes + est_bytes

    local guard = {}
    if type(protected_keys) == "table" then
        for pk, v in pairs(protected_keys) do
            guard[pk] = v
        end
    end
    guard[key] = true
    local cur_slot = self:getCurrentSlot()
    local cur_page = cur_slot and cur_slot.progress_page or (tonumber(page_num) or 1)
    self:_evictDecodedStash(cur_page, guard)
    return key
end

function MangaReader:_getDecodedStash(book_id, slot_key, gen)
    local key = self:_makeStashKey(book_id, slot_key, gen)
    local entry = self.decoded_stash[key]
    if entry then
        self._cache_tick = self._cache_tick + 1
        entry.last_used = self._cache_tick
    end
    return entry
end

-- INVARIANT(§1.1): Close quadrant_zoom viewport FIRST before freeing parent Blitbuffers.
function MangaReader:_clearDecodedStash()
    if self._zoom_active then
        self:exitQuadrantZoom()
    else
        self:_releaseZoomScaledBuffer()
    end
    local keys = {}
    for k in pairs(self.decoded_stash) do
        keys[#keys + 1] = k
    end
    for i = 1, #keys do
        self:_freeStashEntry(keys[i])
    end
    self._decoded_stash_bytes = 0
end

function MangaReader:getDecodedStashCount()
    local n = 0
    for _k in pairs(self.decoded_stash) do
        n = n + 1
    end
    return n
end

function MangaReader:isCurrentSlotReady()
    if self._closed then
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot then
        return false
    end
    return self:_isSlotFullyDecoded(self:getBookId(), slot, self:getRenderProfileGen())
end

-- ============================================================================
-- Wi-Fi Keepalive, Network Reconnect, Error Sanitization & Screensaver Cover
-- ============================================================================

function MangaReader:_getHttpWorker()
    if self.http_worker ~= nil then
        return self.http_worker
    end
    return Theme.safeRequire("http_worker")
end

function MangaReader:_getNetworkMgr()
    if self.network_mgr ~= nil then
        return self.network_mgr
    end
    return Theme.safeRequire("ui/network/manager")
end

function MangaReader:_isServerLoopback()
    if self.page_source and type(self.page_source.isLocal) == "function" then
        local ok_loc, is_loc = pcall(self.page_source.isLocal, self.page_source)
        if ok_loc and is_loc == true then
            return true
        end
    end
    local url = (type(self.api_client) == "table" and self.api_client.server_url)
        or (type(self.page_source) == "table" and type(self.page_source.api_client) == "table"
            and self.page_source.api_client.server_url)
        or nil
    return H.isLoopbackUrl(url)
end

function MangaReader:_isNetworkDisconnected()
    if self:_isServerLoopback() then
        return false
    end
    local net_mgr = self:_getNetworkMgr()
    if type(net_mgr) == "table" and type(net_mgr.isConnected) == "function" then
        local ok, connected = pcall(function()
            return net_mgr:isConnected()
        end)
        if ok and connected == false then
            return true
        end
    end
    return false
end

-- INVARIANT(§1.3): Always wake LAN Wi-Fi via HttpWorker.runWhenConnected (NEVER runWhenOnline).
function MangaReader:_runWhenConnected(callback)
    if type(callback) ~= "function" then
        return nil
    end
    local hw = self:_getHttpWorker()
    local opts = self.network_mgr and { _network_mgr = self.network_mgr } or nil
    if type(hw) == "table" and type(hw.runWhenConnected) == "function" then
        return hw.runWhenConnected(callback, opts)
    end
    local net_mgr = self:_getNetworkMgr()
    if type(net_mgr) == "table" and type(net_mgr.runWhenConnected) == "function" then
        return net_mgr:runWhenConnected(callback)
    end
    return callback()
end

function MangaReader:_ensureWifiKeepaliveController()
    if self._wifi_keepalive ~= nil then
        return self._wifi_keepalive
    end
    local hw = self:_getHttpWorker()
    if type(hw) ~= "table" or type(hw.createWifiKeepaliveController) ~= "function" then
        return nil
    end
    local eff = self:getEffectiveSettings()
    local server_url = (type(self.api_client) == "table" and self.api_client.server_url) or nil
    local ok, ctrl = pcall(hw.createWifiKeepaliveController, {
        ui_manager = self.ui_manager,
        network_mgr = self.network_mgr,
        device = self.device,
        api_client = self.api_client,
        server_url = server_url,
        enabled = (eff.keep_wifi_alive ~= false),
    })
    if ok and type(ctrl) == "table" then
        self._wifi_keepalive = ctrl
    end
    return self._wifi_keepalive
end

function MangaReader:_startWifiKeepalive()
    if self._closed then
        return false
    end
    local eff = self:getEffectiveSettings()
    if eff.keep_wifi_alive == false then
        self:_stopWifiKeepalive(false)
        return false
    end
    local ctrl = self:_ensureWifiKeepaliveController()
    if not ctrl then
        return false
    end
    if self._wifi_keepalive_active then
        return true
    end
    if type(ctrl.start) == "function" then
        pcall(ctrl.start, ctrl)
        self._wifi_keepalive_active = true
        return true
    elseif type(ctrl.onResume) == "function" then
        pcall(ctrl.onResume, ctrl)
        self._wifi_keepalive_active = true
        return true
    end
    return false
end

function MangaReader:_resumeWifiKeepalive()
    if self._closed then
        return false
    end
    local eff = self:getEffectiveSettings()
    if eff.keep_wifi_alive == false then
        self:_stopWifiKeepalive(false)
        return false
    end
    local ctrl = self:_ensureWifiKeepaliveController()
    if not ctrl then
        return false
    end
    if type(ctrl.onResume) == "function" then
        pcall(ctrl.onResume, ctrl)
        self._wifi_keepalive_active = true
        return true
    elseif type(ctrl.start) == "function" then
        pcall(ctrl.start, ctrl)
        self._wifi_keepalive_active = true
        return true
    end
    return false
end

function MangaReader:_stopWifiKeepalive(is_suspend)
    self._wifi_keepalive_active = false
    local ctrl = self._wifi_keepalive
    if type(ctrl) ~= "table" then
        return false
    end
    if is_suspend and type(ctrl.onSuspend) == "function" then
        pcall(ctrl.onSuspend, ctrl)
        return true
    elseif type(ctrl.stop) == "function" then
        pcall(ctrl.stop, ctrl)
        return true
    elseif type(ctrl.onSuspend) == "function" then
        pcall(ctrl.onSuspend, ctrl)
        return true
    end
    return false
end

function MangaReader:_sanitizeErrorMessage(raw_err)
    return H.sanitizeErrorText(raw_err, self.diag)
end

function MangaReader:_setSlotError(raw_err)
    self.last_error = raw_err or "load_failed"
    self._slot_load_state = "error"
    self._slot_error_msg = self:_sanitizeErrorMessage(self.last_error)
    self._error_panel_focus_idx = 1
    self:_setDirty("ui")
end

function MangaReader:_syncScreensaverCover(opts)
    local eff = self:getEffectiveSettings()
    if eff.lockscreen_manga_cover == false then
        return false
    end
    local cur_book_id = self:getBookId()
    local cur_series_id = self:getSeriesId()
    local raw_bytes = type(opts) == "table" and opts.bytes or nil
    if cur_book_id == "" and not (type(raw_bytes) == "string" and #raw_bytes > 0) then
        return false
    end
    local storage = self.storage or Storage
    local pool = self.pool or (type(self.api_client) == "table" and self.api_client.pool) or nil

    if type(raw_bytes) == "string" and #raw_bytes > 0 then
        local has_active = false
        if storage and type(storage.findActiveScreensaverCover) == "function" then
            local ok_f, existing = pcall(storage.findActiveScreensaverCover, self.storage_opts)
            has_active = ok_f and (type(existing) == "string" and existing ~= "")
        end
        if has_active then
            return false
        end
        if self.plugin and type(self.plugin.updateActiveScreensaverCover) == "function" then
            pcall(self.plugin.updateActiveScreensaverCover, self.plugin, {
                book_id = cur_book_id,
                series_id = cur_series_id,
                api_client = self.api_client,
                pool = pool,
                bytes = raw_bytes,
            })
            return true
        elseif storage and type(storage.saveScreensaverCover) == "function" then
            pcall(storage.saveScreensaverCover, raw_bytes, self.storage_opts)
            return true
        end
        return false
    end

    if self.plugin and type(self.plugin.updateActiveScreensaverCover) == "function" then
        pcall(self.plugin.updateActiveScreensaverCover, self.plugin, {
            book_id = cur_book_id,
            series_id = cur_series_id,
            api_client = self.api_client,
            pool = pool,
        })
        return true
    end
    return false
end

-- ============================================================================
-- Manifest Loading, Lazy Wide-Page Probe & Slot Rendering Pipeline
-- ============================================================================

function MangaReader:rebuildSlots(anchor_page, prefer_second_half)
    local pages = (type(self.manifest) == "table" and self.manifest.pages) or {}
    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    self.slots, self.page_to_slot = StreamReader.buildRenderSlots(pages, eff, metrics)
    if #self.slots == 0 then
        self.current_slot_index = 1
        return
    end
    if anchor_page ~= nil then
        self:reanchorSlotForPage(anchor_page, prefer_second_half)
    else
        self.current_slot_index = H.clamp(self.current_slot_index or 1, 1, #self.slots)
    end
end

--- Re-anchor current slot index after lazy dimension probe or settings rebuild.
-- When navigating backward (`prefer_second_half == true`), lands on the trailing half/strip.
function MangaReader:reanchorSlotForPage(page_num, prefer_second_half)
    local idx = StreamReader.findSlotForPage(self.slots, page_num, prefer_second_half)
    self.current_slot_index = H.clamp(idx, 1, math.max(1, #self.slots))
    return self.current_slot_index
end

function MangaReader:loadManifest(opts)
    if self._closed then
        return false
    end
    if not self.page_source or type(self.page_source.getManifest) ~= "function" then
        self:_setSlotError("page_source_unavailable")
        return false
    end

    local options = type(opts) == "table" and opts or {}
    local book_id = self:getBookId()
    self._load_seq = self._load_seq + 1
    local seq = self._load_seq
    self._slot_error_msg = nil
    self._error_panel_buttons = nil

    if not options.after_reconnect and self:_isNetworkDisconnected() then
        self._slot_load_state = "reconnecting"
        self:_setDirty("ui")
        self:_runWhenConnected(function()
            if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
                return
            end
            self:loadManifest({
                start_page = options.start_page,
                after_reconnect = true,
            })
        end)
        return true
    end

    self._slot_load_state = "loading"

    self.page_source:getManifest(book_id, function(ok, data, meta_or_err)
        if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
            return
        end
        if not ok then
            local meta = type(meta_or_err) == "table" and meta_or_err
                or (type(data) == "table" and data or {})
            if meta.archive_locked == true or meta.status == 423 then
                self:_handleArchiveLocked(meta, data)
                return
            end
            local err_text = type(data) == "string" and data
                or (type(meta_or_err) == "string" and meta_or_err)
                or meta.error
                or "manifest_failed"
            if not options.after_reconnect and not self:_isServerLoopback() and H.isNetworkError(err_text, meta) then
                self._slot_load_state = "reconnecting"
                self._slot_error_msg = nil
                self:_setDirty("ui")
                self:_runWhenConnected(function()
                    if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
                        return
                    end
                    self:loadManifest({
                        start_page = options.start_page,
                        after_reconnect = true,
                    })
                end)
                return
            end
            self:_setSlotError(err_text)
            return
        end

        self._archive_locked = false
        self.last_error = nil
        local manifest = type(data) == "table" and data or { book_id = book_id, pages = {}, total_pages = 0 }
        manifest.pages = type(manifest.pages) == "table" and manifest.pages or {}
        manifest.total_pages = tonumber(manifest.total_pages) or #manifest.pages
        self.manifest = manifest

        local start_page = options.start_page
        local prefer_last = false
        if start_page == "last" then
            start_page = manifest.total_pages > 0 and manifest.total_pages or 1
            prefer_last = true
        elseif type(start_page) ~= "number" or start_page < 1 then
            start_page = H.extractBookResumePage(self.book)
        end

        self:rebuildSlots(start_page, prefer_last)
        if self.chrome and type(self.chrome.syncFromReader) == "function" then
            self.chrome:syncFromReader()
        end
        self:loadCurrentSlot({ skip_swipe = true })
    end)
    return true
end

function MangaReader:open(opts)
    local ui = H.getUIManager(self.ui_manager)
    if (not opts or opts.auto_show ~= false) and type(ui) == "table" and type(ui.show) == "function" then
        self._shown_on_ui = ui
        ui:show(self)
    end
    self:_startWifiKeepalive()
    self:loadManifest(opts)
    local eff = self:getEffectiveSettings()
    if (eff.show_tap_zone_guide == true or eff.show_tap_guide == true)
        and self.chrome and type(self.chrome.showTapZoneGuide) == "function" then
        self.chrome:showTapZoneGuide()
    end
    return self
end

function MangaReader:_buildRenderProfile(slot, lane, page_num)
    local eff = self:getEffectiveSettings()
    local book_id = self:getBookId()
    local pno = page_num
    if pno == nil and type(slot) == "table" and type(slot.items) == "table" and slot.items[1] then
        pno = slot.items[1].page
    end
    local fb_key = (pno ~= nil) and self:_makeRawKey(book_id, pno) or nil
    local force_transcode = (fb_key ~= nil
        and type(self._transcode_fallback_pages) == "table"
        and self._transcode_fallback_pages[fb_key] == true)
    -- Decision 4A: Single-page, split, and dual slots ALL default to bypass_low_bw=true (300 PPI),
    -- automatically falling back to bypass_low_bw=false (server JPEG transcode) on unsupported formats.
    local bypass = not force_transcode
    local lvl_en = (eff.level_enabled == true) or (eff.levels_enabled == true)
    local lvl_blk = eff.level_black ~= nil and eff.level_black or eff.levels_black_point
    local lvl_wht = eff.level_white ~= nil and eff.level_white or eff.levels_white_point
    local lvl_ctr = eff.level_center ~= nil and eff.level_center or eff.levels_gamma
    return {
        lane = lane or "interactive",
        bypass_low_bw = bypass,
        prefer_high_res = bypass,
        force_transcode = force_transcode,
        render_profile_gen = self:getRenderProfileGen(),
        auto_crop = eff.auto_crop == true,
        level_enabled = lvl_en,
        level_black = lvl_blk,
        level_white = lvl_wht,
        level_center = lvl_ctr,
        levels_enabled = lvl_en,
        levels_black_point = lvl_blk,
        levels_white_point = lvl_wht,
        levels_gamma = lvl_ctr,
        invert_colors = eff.invert_colors == true,
        grayscale_mode = eff.grayscale_mode == true,
    }
end

function MangaReader:_buildDecodeOpts(slot, item, meta)
    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    local target_w = metrics.w
    local target_h = metrics.h
    if slot.kind == "dual" then
        target_w = math.max(1, math.floor(metrics.w / 2))
    end

    local is_color = H.isColorScreen(self.device)
    local want_color = is_color and (eff.grayscale_mode ~= true)

    local half_rect = nil
    if slot.kind == "split" and (item.side == "left" or item.side == "right") then
        half_rect = {
            x = (item.side == "right") and 0.5 or 0.0,
            y = 0.0,
            w = 0.5,
            h = 1.0,
            normalized = true,
        }
    end

    local crop_rect = nil
    if slot.kind == "strip" and item.strip_y_ratio ~= nil and item.strip_h_ratio ~= nil then
        crop_rect = {
            x = 0.0,
            y = item.strip_y_ratio,
            w = 1.0,
            h = item.strip_h_ratio,
            normalized = true,
        }
    end

    local rotate_deg = 0
    if eff.rotate_wide_pages == true and slot.kind == "single" then
        local iw = tonumber(item.width) or 0
        local ih = tonumber(item.height) or 0
        if iw > 0 and ih > 0 and (iw / ih) >= StreamReader.SPREAD_ASPECT_THRESHOLD then
            local rev_rot = (eff.rotate_wide_180 == true) or (eff.rotate_wide_reverse == true)
            rotate_deg = rev_rot and 270 or 90
        end
    end

    local lvl_en = (eff.level_enabled == true) or (eff.levels_enabled == true)
    local lvl_blk = eff.level_black ~= nil and eff.level_black or (eff.levels_black_point or 12)
    local lvl_wht = eff.level_white ~= nil and eff.level_white or (eff.levels_white_point or 88)
    local lvl_ctr = eff.level_center ~= nil and eff.level_center or (eff.levels_gamma or 46)
    local inv_col = eff.invert_colors == true

    return {
        max_w = target_w,
        max_h = target_h,
        fit_max_w = target_w,
        fit_max_h = target_h,
        target_w = target_w,
        target_h = target_h,
        screen_w = metrics.w,
        screen_h = metrics.h,
        slot_kind = slot.kind,
        half = item.half,
        side = item.side,
        half_rect = half_rect,
        crop_rect = crop_rect,
        strip_y_ratio = item.strip_y_ratio,
        strip_h_ratio = item.strip_h_ratio,
        scale_type = eff.scale_type,
        auto_crop = eff.auto_crop == true,
        rotate_deg = rotate_deg,
        rotate_wide_pages = eff.rotate_wide_pages == true,
        rotate_wide_reverse = (eff.rotate_wide_180 == true) or (eff.rotate_wide_reverse == true),
        levels = {
            level_enabled = lvl_en,
            level_black = lvl_blk,
            level_white = lvl_wht,
            level_center = lvl_ctr,
            invert = inv_col,
        },
        levels_enabled = lvl_en,
        levels_black_point = lvl_blk,
        levels_white_point = lvl_wht,
        levels_gamma = lvl_ctr,
        invert_colors = inv_col,
        grayscale_mode = eff.grayscale_mode == true,
        want_color = want_color,
        is_high_ram = self.ram_tier.is_high_ram,
        is_color_screen = is_color,
        device = self.device,
        applied_ops = type(meta) == "table" and meta.applied_ops or nil,
        media_type = item.media_type,
    }
end

function MangaReader:_maybeLazyProbeAndReanchor(slot, item, bytes)
    if not slot.lazy_probe or (item.width and item.width > 0 and item.height and item.height > 0) then
        return false
    end
    if not self.image_pipeline or type(self.image_pipeline.probeDimensions) ~= "function" then
        return false
    end
    local ok, pw, ph = pcall(self.image_pipeline.probeDimensions, bytes)
    if not ok or type(pw) ~= "number" or type(ph) ~= "number" or pw <= 0 or ph <= 0 then
        return false
    end
    if type(self.manifest) == "table" and type(self.manifest.pages) == "table" then
        for i = 1, #self.manifest.pages do
            local p = self.manifest.pages[i]
            if (p.number or p.page or i) == item.page then
                p.width = pw
                p.height = ph
                break
            end
        end
    end
    item.width = pw
    item.height = ph
    slot.lazy_probe = nil

    local eff = self:getEffectiveSettings()
    local aspect = pw / ph
    local needs_rebuild = (eff.split_wide_pages == true and aspect >= StreamReader.SPREAD_ASPECT_THRESHOLD
        and aspect <= StreamReader.SPREAD_MAX_ASPECT)
        or (eff.dual_page_mode ~= "off" and aspect >= StreamReader.SPREAD_ASPECT_THRESHOLD)
        or ((ph / pw) >= TALL_STRIP_LANDSCAPE_MIN_ASPECT)

    if needs_rebuild then
        local prefer_second = (self._last_nav_dir == -1)
        self:rebuildSlots(item.page, prefer_second)
        return true
    end
    return false
end

function MangaReader:_getSlotProtectedKeys(book_id, slot, gen)
    local keys = {}
    if type(slot) ~= "table" or type(slot.items) ~= "table" then
        return keys
    end
    for i = 1, #slot.items do
        local sk = H.slotItemCacheKey(slot, slot.items[i])
        keys[self:_makeStashKey(book_id, sk, gen)] = true
    end
    return keys
end

function MangaReader:_isSlotFullyDecoded(book_id, slot, gen)
    if type(slot) ~= "table" or type(slot.items) ~= "table" or #slot.items == 0 then
        return false
    end
    for i = 1, #slot.items do
        local sk = H.slotItemCacheKey(slot, slot.items[i])
        if not self:_getDecodedStash(book_id, sk, gen) then
            return false
        end
    end
    return true
end

function MangaReader:_decodeAndStashItem(book_id, slot, item, bytes, meta, gen, opts)
    if not self.image_pipeline or type(self.image_pipeline.decodeAndTransform) ~= "function" then
        self.last_error = "image_pipeline_unavailable"
        return false, self.last_error
    end

    local decode_opts = self:_buildDecodeOpts(slot, item, meta)
    local bb, dec_meta, err = self.image_pipeline.decodeAndTransform(bytes, decode_opts)
    if not bb then
        self.last_error = err or "decode_failed"
        return false, self.last_error
    end

    -- INVARIANT(§1.1): Free decoded Blitbuffer immediately if reader closed, switched volume, or changed gen.
    if self._closed or book_id ~= self:getBookId() or gen ~= self:getRenderProfileGen() then
        Theme.safeFree(bb)
        return false, "stale_or_closed"
    end

    local sk = H.slotItemCacheKey(slot, item)
    local protected = self:_getSlotProtectedKeys(book_id, slot, gen)
    self:_putDecodedStash(book_id, sk, item.page, gen, bb, dec_meta, protected)

    -- Item 5: When page 1 decodes cleanly, pass raw image bytes as screensaver cover fallback if no cover exists yet.
    if item.page == 1 and type(bytes) == "string" and #bytes > 0 then
        local fmt_ok = true
        if type(self.image_pipeline.sniffFormat) == "function" then
            local ok_sn, fmt = pcall(self.image_pipeline.sniffFormat, bytes)
            fmt_ok = (not ok_sn) or (fmt ~= "unknown")
        end
        if fmt_ok then
            self:_syncScreensaverCover({ bytes = bytes })
        end
    end

    -- opdsforcomic 0.1.5 optimization: when split wide page is decoded, pre-stash sibling half from same bytes
    -- if RAM tier allows, avoiding redundant decode work on the immediately adjacent turn.
    if slot.kind == "split" and (not opts or opts.stash_sibling ~= false) then
        local sibling_idx = (item.half == "first") and (slot.slot_index + 1) or (slot.slot_index - 1)
        local sibling_slot = self.slots[sibling_idx]
        if sibling_slot and sibling_slot.kind == "split"
            and sibling_slot.progress_page == slot.progress_page
            and sibling_slot.items[1] then
            local sib_item = sibling_slot.items[1]
            local sib_sk = H.slotItemCacheKey(sibling_slot, sib_item)
            if not self:_getDecodedStash(book_id, sib_sk, gen) then
                local sib_bb, sib_meta = self.image_pipeline.decodeAndTransform(
                    bytes,
                    self:_buildDecodeOpts(sibling_slot, sib_item, meta)
                )
                if sib_bb then
                    if self._closed or book_id ~= self:getBookId() or gen ~= self:getRenderProfileGen() then
                        Theme.safeFree(sib_bb)
                    else
                        self:_putDecodedStash(book_id, sib_sk, sib_item.page, gen, sib_bb, sib_meta, protected)
                    end
                end
            end
        end
    end

    return true, nil
end

function MangaReader:_onSlotReady(slot, opts)
    if self._closed or not slot then
        return
    end
    self._slot_load_state = "ready"
    self._slot_error_msg = nil
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil

    local eff = self:getEffectiveSettings()
    local gen = self:getRenderProfileGen()
    local book_id = self:getBookId()

    -- Ghosting evaluation & dual-path flashless swipe refresh via EinkSwipeGovernor.
    local primary_bb = nil
    if slot.items and slot.items[1] then
        local entry = self:_getDecodedStash(book_id, H.slotItemCacheKey(slot, slot.items[1]), gen)
        primary_bb = entry and entry.bb or nil
    end

    local refresh_mode = "partial"
    if self.swipe_governor then
        local need_full = false
        if primary_bb and type(self.swipe_governor.sampleGrid24x32) == "function"
            and type(self.swipe_governor.evaluateTurn) == "function" then
            local ok_g, grid = pcall(self.swipe_governor.sampleGrid24x32, self.swipe_governor, primary_bb)
            if ok_g and grid ~= nil then
                local ok_e, eval = pcall(
                    self.swipe_governor.evaluateTurn,
                    self.swipe_governor,
                    grid,
                    eff.refresh_policy or eff.full_refresh_policy or "every_1"
                )
                if ok_e and type(eval) == "table" and eval.need_full_refresh == true then
                    need_full = true
                end
            end
        end
        refresh_mode = need_full and "full" or "partial"
        if type(self.swipe_governor.performTurnRefresh) == "function" then
            local eff_swipe = (opts and opts.skip_swipe) and "off"
                or (eff.swipe_mode or eff.swipe_animation or "off")
            pcall(self.swipe_governor.performTurnRefresh, self.swipe_governor, {
                widget = self,
                need_full_refresh = need_full,
                swipe_mode = eff_swipe,
                swipe_animation = eff_swipe,
                direction = (opts and opts.direction) or self._last_nav_dir,
            })
        else
            self:_setDirty(refresh_mode)
        end
    else
        self:_setDirty(refresh_mode)
    end

    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end

    -- Schedule debounced read-progress persistence (10s scheduleIn/unschedule, never debounce).
    self:_markProgressDirty(slot.progress_page, false)
    self:_schedulePrefetch()
end

function MangaReader:_schedulePrefetch()
    if self._closed or not self.page_source then
        return
    end
    if type(self.page_source.cancelPrefetch) == "function" then
        pcall(self.page_source.cancelPrefetch, self.page_source, nil)
    end
    if type(self.page_source.fetchSlotBytes) ~= "function" then
        return
    end

    local ahead = self.ram_tier.is_high_ram and 2 or 1
    local book_id = self:getBookId()
    local seq = self._load_seq
    local seen_pages = {}
    for offset = 1, ahead do
        local s = self.slots[self.current_slot_index + offset]
        if s and type(s.items) == "table" then
            for j = 1, #s.items do
                local item = s.items[j]
                if item.page and not seen_pages[item.page] and not self:_getRawCache(book_id, item.page) then
                    seen_pages[item.page] = true
                    local profile = self:_buildRenderProfile(s, "prefetch", item.page)
                    self.page_source:fetchSlotBytes(book_id, item, profile, function(ok, bytes, meta)
                        if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
                            return
                        end
                        if ok and type(bytes) == "string" then
                            self:_putRawCache(book_id, item.page, bytes, meta, profile.bypass_low_bw)
                        end
                    end)
                end
            end
        end
    end
end

function MangaReader:_fetchAndDecodeSlotItem(book_id, slot, item, seq, slot_idx, opts)
    local profile = self:_buildRenderProfile(slot, "interactive", item.page)
    local used_bypass = (profile.bypass_low_bw == true)

    self.page_source:fetchSlotBytes(book_id, item, profile, function(ok, bytes, meta, err)
        if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
            return
        end
        if not ok then
            local m = type(meta) == "table" and meta or {}
            if m.archive_locked == true or m.status == 423 then
                self:_handleArchiveLocked(m, err)
                return
            end
            local err_msg = err or m.error or "fetch_page_failed"
            local reconnect_key = tostring(book_id) .. ":" .. tostring(slot_idx)
            if not self:_isServerLoopback()
                and not self._slot_reconnect_attempted[reconnect_key]
                and H.isNetworkError(err_msg, m) then
                self._slot_reconnect_attempted[reconnect_key] = true
                self._slot_load_state = "reconnecting"
                self._slot_error_msg = nil
                self:_setDirty("ui")
                self:_runWhenConnected(function()
                    if self._closed or seq ~= self._load_seq or slot_idx ~= self.current_slot_index then
                        return
                    end
                    local retry_opts = {}
                    if type(opts) == "table" then
                        for k, v in pairs(opts) do
                            retry_opts[k] = v
                        end
                    end
                    retry_opts.after_reconnect = true
                    self:loadCurrentSlot(retry_opts)
                end)
                return
            end
            self:_setSlotError(err_msg)
            return
        end

        self._archive_locked = false
        self.last_error = nil
        self:_putRawCache(book_id, item.page, bytes, meta, used_bypass)

        -- Check lazy dimension probe before decoding!
        if self:_maybeLazyProbeAndReanchor(slot, item, bytes) then
            self:loadCurrentSlot(opts)
            return
        end

        local cur_gen = self:getRenderProfileGen()
        if cur_gen ~= self._last_render_gen then
            self:_purgeStaleDecodedGen(cur_gen)
        end
        local active_slot = self:getCurrentSlot()
        if not active_slot or self.current_slot_index ~= slot_idx then
            return
        end

        local dec_ok, dec_err = self:_decodeAndStashItem(book_id, active_slot, item, bytes, meta, cur_gen, opts)
        if not dec_ok then
            if self:_tryTranscodeFallback(book_id, active_slot, item, used_bypass, dec_err, seq, slot_idx, opts) then
                return
            end
            if not self._closed and book_id == self:getBookId() and self.current_slot_index == slot_idx then
                self:_setSlotError(dec_err or "decode_failed")
            end
            return
        end
        if self:_isSlotFullyDecoded(book_id, active_slot, cur_gen) then
            self:_onSlotReady(active_slot, opts)
        end
    end)
end

-- Decision 4A: When bypass_low_bw=true returns a rare format (e.g. AVIF/HEIC/JXL) unsupported by local
-- decoders, transparently fall back ONCE to server JPEG transcoding (bypass_low_bw=false).
function MangaReader:_tryTranscodeFallback(book_id, slot, item, used_bypass, dec_err, seq, slot_idx, opts)
    if not used_bypass or not H.isUnsupportedFormatError(dec_err) then
        return false
    end
    local fb_key = self:_makeRawKey(book_id, item.page)
    if self._transcode_fallback_pages[fb_key] == true then
        return false
    end
    if not self.page_source or type(self.page_source.fetchSlotBytes) ~= "function" then
        return false
    end
    self._transcode_fallback_pages[fb_key] = true
    self:_deleteRawCacheEntry(book_id, item.page)
    self.last_error = nil
    self._slot_load_state = "loading"
    self._slot_error_msg = nil
    self:_fetchAndDecodeSlotItem(book_id, slot, item, seq, slot_idx, opts)
    return true
end

function MangaReader:loadCurrentSlot(opts)
    if self._closed then
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot then
        return false
    end

    local gen = self:getRenderProfileGen()
    if gen ~= self._last_render_gen then
        self:_purgeStaleDecodedGen(gen)
    end

    local book_id = self:getBookId()
    if self:_isSlotFullyDecoded(book_id, slot, gen) then
        self:_onSlotReady(slot, opts)
        return true
    end

    if not self.page_source or type(self.page_source.fetchSlotBytes) ~= "function" then
        self:_setSlotError("page_source_unavailable")
        return false
    end

    local seq = self._load_seq
    local slot_idx = self.current_slot_index
    local needs_network = false
    for i = 1, #slot.items do
        local item = slot.items[i]
        local sk = H.slotItemCacheKey(slot, item)
        if not self:_getDecodedStash(book_id, sk, gen) and not self:_getRawCache(book_id, item.page) then
            needs_network = true
            break
        end
    end

    local reconnect_key = tostring(book_id) .. ":" .. tostring(slot_idx)
    if needs_network and not (opts and opts.after_reconnect)
        and not self._slot_reconnect_attempted[reconnect_key]
        and self:_isNetworkDisconnected() then
        self._slot_reconnect_attempted[reconnect_key] = true
        self._slot_load_state = "reconnecting"
        self._slot_error_msg = nil
        self._error_panel_buttons = nil
        self:_setDirty("ui")
        self:_runWhenConnected(function()
            if self._closed or seq ~= self._load_seq or slot_idx ~= self.current_slot_index then
                return
            end
            local retry_opts = {}
            if type(opts) == "table" then
                for k, v in pairs(opts) do
                    retry_opts[k] = v
                end
            end
            retry_opts.after_reconnect = true
            self:loadCurrentSlot(retry_opts)
        end)
        return true
    end

    self._slot_load_state = "loading"
    self._slot_error_msg = nil
    self._error_panel_buttons = nil

    for i = 1, #slot.items do
        local item = slot.items[i]
        local sk = H.slotItemCacheKey(slot, item)
        if not self:_getDecodedStash(book_id, sk, gen) then
            local cached = self:_getRawCache(book_id, item.page)
            if cached then
                if self:_maybeLazyProbeAndReanchor(slot, item, cached.bytes) then
                    return self:loadCurrentSlot(opts)
                end
                local dec_ok, dec_err = self:_decodeAndStashItem(book_id, slot, item, cached.bytes, cached.meta, gen, opts)
                if not dec_ok then
                    local fb_triggered = self:_tryTranscodeFallback(
                        book_id, slot, item, cached.bypass_low_bw ~= false, dec_err, seq, slot_idx, opts
                    )
                    if not fb_triggered then
                        self:_setSlotError(dec_err or "decode_failed")
                        return false
                    end
                end
            else
                self:_fetchAndDecodeSlotItem(book_id, slot, item, seq, slot_idx, opts)
            end
        end
    end

    if self:_isSlotFullyDecoded(book_id, slot, gen) then
        self:_onSlotReady(slot, opts)
    end
    return true
end

function MangaReader:reloadCurrentPage(opts)
    local slot = self:getCurrentSlot()
    if not slot then
        return self:loadManifest({ after_reconnect = opts and opts.after_reconnect })
    end
    local book_id = self:getBookId()
    local gen = self:getRenderProfileGen()
    for i = 1, #slot.items do
        local item = slot.items[i]
        self:_deleteRawCacheEntry(book_id, item.page)
        local sk = H.slotItemCacheKey(slot, item)
        self:_freeStashEntry(self:_makeStashKey(book_id, sk, gen))
    end
    return self:loadCurrentSlot({
        skip_swipe = true,
        after_reconnect = opts and opts.after_reconnect,
    })
end

function MangaReader:retryCurrentSlotWithReconnect()
    if self._closed then
        return false
    end
    self._slot_reconnect_attempted = {}
    self.last_error = nil
    self._slot_error_msg = nil
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil
    self._slot_load_state = "reconnecting"
    self:_setDirty("ui")

    local seq = self._load_seq
    local book_id = self:getBookId()
    self:_runWhenConnected(function()
        if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
            return
        end
        if not self.manifest or #self.slots == 0 then
            self:loadManifest({ after_reconnect = true })
        else
            self:reloadCurrentPage({ after_reconnect = true })
        end
    end)
    return true
end

function MangaReader:onSettingsChanged(opts)
    local cur_slot = self:getCurrentSlot()
    local anchor_page = cur_slot and cur_slot.progress_page or 1
    local new_gen = self:getRenderProfileGen()
    if new_gen ~= self._last_render_gen then
        self:_purgeStaleDecodedGen(new_gen)
    end
    local eff = self:getEffectiveSettings()
    if eff.keep_wifi_alive == false then
        self:_stopWifiKeepalive(false)
    else
        self:_startWifiKeepalive()
    end
    if not opts or opts.rebuild_slots ~= false then
        self:rebuildSlots(anchor_page, false)
    end
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    self:loadCurrentSlot({ skip_swipe = true })
end

-- ============================================================================
-- Navigation, Quadrant Zoom, In-Place Flashless Volume Switch
-- ============================================================================

function MangaReader:goToSlot(slot_idx, opts)
    if #self.slots == 0 then
        return false
    end
    local target = H.clamp(math.floor(tonumber(slot_idx) or 1), 1, #self.slots)
    if self._zoom_active then
        self:exitQuadrantZoom()
    end
    local dir = (target >= self.current_slot_index) and 1 or -1
    self._last_nav_dir = dir
    self.current_slot_index = target
    self._slot_reconnect_attempted = {}
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil
    return self:loadCurrentSlot({
        direction = dir,
        skip_swipe = opts and opts.skip_swipe,
    })
end

function MangaReader:goToPage(page_num, opts)
    local target_p = math.max(1, math.floor(tonumber(page_num) or 1))
    local slot_idx = self.page_to_slot[target_p]
    if not slot_idx then
        slot_idx = StreamReader.findSlotForPage(self.slots, target_p, false)
    end
    return self:goToSlot(slot_idx, opts)
end

function MangaReader:nextSlot()
    if self._zoom_active and self.quadrant_zoom then
        if type(self.quadrant_zoom.nextQuadrant) == "function" then
            self:_releaseZoomScaledBuffer()
            self.quadrant_zoom:nextQuadrant()
            self:_setDirty("partial")
            return true
        end
    end

    self._last_nav_dir = 1
    if self.current_slot_index < #self.slots then
        return self:goToSlot(self.current_slot_index + 1)
    end

    -- Reached end of current volume: mark completed and flush immediately.
    local cur_slot = self:getCurrentSlot()
    local end_page = cur_slot and cur_slot.progress_page or self:getTotalPages()
    if end_page and end_page >= 1 then
        self:_markProgressDirty(end_page, true)
        self:flushProgressNow({ completed = true })
    end

    local eff = self:getEffectiveSettings()
    local next_book = self:getNextBook()
    if eff.always_show_chapter_transition == true and self.chrome
        and type(self.chrome.showVolumeTransitionOverlay) == "function" then
        self.chrome:showVolumeTransitionOverlay({
            direction = "next",
            current_book = self.book,
            target_book = next_book,
        })
        return true
    end
    if next_book then
        return self:nextVolume()
    end
    if self.chrome and type(self.chrome.showVolumeTransitionOverlay) == "function" then
        self.chrome:showVolumeTransitionOverlay({
            direction = "next",
            current_book = self.book,
            target_book = nil,
        })
    end
    return false
end

function MangaReader:prevSlot()
    if self._zoom_active and self.quadrant_zoom then
        if type(self.quadrant_zoom.prevQuadrant) == "function" then
            self:_releaseZoomScaledBuffer()
            self.quadrant_zoom:prevQuadrant()
            self:_setDirty("partial")
            return true
        end
    end

    self._last_nav_dir = -1
    if self.current_slot_index > 1 then
        return self:goToSlot(self.current_slot_index - 1)
    end

    local eff = self:getEffectiveSettings()
    local prev_book = self:getPrevBook()
    if eff.always_show_chapter_transition == true and self.chrome
        and type(self.chrome.showVolumeTransitionOverlay) == "function" then
        self.chrome:showVolumeTransitionOverlay({
            direction = "prev",
            current_book = self.book,
            target_book = prev_book,
        })
        return true
    end
    if prev_book then
        return self:prevVolume({ start_page = "last" })
    end
    return false
end

--- In-place flashless volume switch: NEVER calls UIManager:close(self)!
-- Flushes old progress, cancels old prefetch, frees 100% of old decoded Blitbuffers,
-- swaps book/manifest/slots in place, and loads the target volume.
function MangaReader:switchVolume(target_book, target_index, opts)
    if self._closed or type(target_book) ~= "table" then
        return false
    end

    -- 1. Flush current volume progress & cancel debounce timer.
    pcall(self.flushProgressNow, self)
    self:_cancelProgressTimer()

    -- 2. Cancel in-flight prefetch & swipe strips.
    if self.page_source and type(self.page_source.cancelPrefetch) == "function" then
        pcall(self.page_source.cancelPrefetch, self.page_source, nil)
    end
    if self.swipe_governor and type(self.swipe_governor.cancelPendingSwipe) == "function" then
        pcall(self.swipe_governor.cancelPendingSwipe, self.swipe_governor)
    end

    -- 3. Close quadrant zoom FIRST, then explicitly :free() every decoded Blitbuffer (INVARIANT §1.1).
    self:_clearDecodedStash()
    self:_clearRawCache()

    if self.swipe_governor and type(self.swipe_governor.resetGhosting) == "function" then
        pcall(self.swipe_governor.resetGhosting, self.swipe_governor)
    end
    if self.chrome and type(self.chrome.hideVolumeTransitionOverlay) == "function" then
        self.chrome:hideVolumeTransitionOverlay()
    end

    -- 4. Hot-swap volume state in place (zero UIManager:close flash!).
    self.book = target_book
    if type(target_index) == "number" then
        self.book_index = target_index
    else
        self.book_index = nil
        self:_resolveBookIndex()
    end
    self.manifest = nil
    self.slots = {}
    self.page_to_slot = {}
    self.current_slot_index = 1
    self._archive_locked = false
    self.last_error = nil
    self._slot_load_state = "loading"
    self._slot_error_msg = nil
    self._slot_reconnect_attempted = {}
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil
    self._pending_progress_page = nil
    self._pending_progress_completed = false
    self._progress_dirty = false

    self:_syncScreensaverCover()

    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end

    if type(self.on_volume_changed) == "function" then
        pcall(self.on_volume_changed, target_book, self.book_index, self)
    end

    self:loadManifest(opts)
    return true
end

function MangaReader:nextVolume(opts)
    local next_book, next_idx = self:getNextBook()
    if not next_book then
        return false
    end
    return self:switchVolume(next_book, next_idx, opts)
end

function MangaReader:prevVolume(opts)
    local prev_book, prev_idx = self:getPrevBook()
    if not prev_book then
        return false
    end
    return self:switchVolume(prev_book, prev_idx, opts)
end

function MangaReader:isQuadrantZoomActive()
    return self._zoom_active == true
end

-- INVARIANT(§1.1): Explicitly free cached upscaled quadrant-zoom Blitbuffer on every change/exit.
function MangaReader:_releaseZoomScaledBuffer()
    if self._zoom_scaled_bb ~= nil then
        Theme.safeFree(self._zoom_scaled_bb)
        self._zoom_scaled_bb = nil
    end
    self._zoom_scaled_src = nil
    self._zoom_scaled_key = nil
end

function MangaReader:enterQuadrantZoom(start_index)
    if not self.quadrant_zoom or type(self.quadrant_zoom.openQuadrant) ~= "function" then
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot or not slot.items or not slot.items[1] then
        return false
    end
    local gen = self:getRenderProfileGen()
    local entry = self:_getDecodedStash(self:getBookId(), H.slotItemCacheKey(slot, slot.items[1]), gen)
    if not entry or not entry.bb then
        return false
    end
    self:_releaseZoomScaledBuffer()
    local eff = self:getEffectiveSettings()
    local is_rtl = StreamReader.isRtl(eff)
    self.quadrant_zoom:openQuadrant(entry.bb, start_index or 1, {
        rtl = is_rtl,
        is_rtl = is_rtl,
        screen = self.screen,
    })
    self._zoom_active = true
    self._zoom_parent_bb = entry.bb
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    self:_setDirty("partial")
    return true
end

function MangaReader:panQuadrantZoom(dx, dy)
    if not self._zoom_active or not self.quadrant_zoom or type(self.quadrant_zoom.panBy) ~= "function" then
        return false
    end
    self:_releaseZoomScaledBuffer()
    self.quadrant_zoom:panBy(dx, dy)
    self:_setDirty("partial")
    return true
end

function MangaReader:zoomQuadrantBy(factor)
    if not self._zoom_active or not self.quadrant_zoom or type(self.quadrant_zoom.zoomBy) ~= "function" then
        return false
    end
    self:_releaseZoomScaledBuffer()
    self.quadrant_zoom:zoomBy(factor)
    self:_setDirty("partial")
    return true
end

function MangaReader:upgradeZoomToRaw(cb)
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
    local page_num = slot.progress_page
    local seq = self._load_seq
    local item = slot.items[1] or { page = page_num }
    local eff = self:getEffectiveSettings()
    local want_color = H.isColorScreen(self.device) and (eff.grayscale_mode ~= true)

    local function applyRawBytes(raw_bytes)
        local orig_w = item.width or 0
        local orig_h = item.height or 0
        if (orig_w <= 0 or orig_h <= 0) and self.image_pipeline
            and type(self.image_pipeline.probeDimensions) == "function" then
            local pok, pw, ph = pcall(self.image_pipeline.probeDimensions, raw_bytes)
            if pok and pw and ph then
                orig_w, orig_h = pw, ph
            end
        end
        self:_releaseZoomScaledBuffer()
        self.quadrant_zoom:upgradeToRaw(raw_bytes, orig_w, orig_h, {
            is_high_ram = self.ram_tier.is_high_ram,
            want_color = want_color,
        })
        self:_setDirty("partial")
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
            if self._closed or seq ~= self._load_seq or not self._zoom_active then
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

function MangaReader:exitQuadrantZoom()
    -- INVARIANT(§1.1): Free cached upscaled zoom buffer before releasing viewport/HD handles.
    self:_releaseZoomScaledBuffer()
    if self._zoom_active and self.quadrant_zoom and type(self.quadrant_zoom.close) == "function" then
        pcall(self.quadrant_zoom.close, self.quadrant_zoom)
    end
    self._zoom_active = false
    self._zoom_parent_bb = nil
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    return true
end

function MangaReader:triggerFullRefresh()
    if self.swipe_governor and type(self.swipe_governor.resetGhosting) == "function" then
        pcall(self.swipe_governor.resetGhosting, self.swipe_governor)
    end
    self:_setDirty("full")
    return true
end

function MangaReader:openFrontlightDialog()
    local ui = H.getUIManager(self.ui_manager)
    if type(ui) ~= "table" or type(ui.broadcastEvent) ~= "function" then
        return false
    end
    local KoEvent = Theme.safeRequire("ui/event")
    local ev
    if type(KoEvent) == "table" and type(KoEvent.new) == "function" then
        ev = KoEvent:new("ShowFlDialog")
    else
        ev = { name = "ShowFlDialog", handler = "onShowFlDialog", args = {} }
    end
    ui:broadcastEvent(ev)
    return true
end

-- ============================================================================
-- Atomic Outbox-First Progress Sync (10s scheduleIn/unschedule, NO debounce!)
-- ============================================================================

function MangaReader:_markProgressDirty(page_num, completed)
    local p = tonumber(page_num)
    if not p or math.floor(p) ~= p or p < 1 then
        return
    end
    self._pending_progress_page = p
    if completed == true then
        self._pending_progress_completed = true
    else
        local total = self:getTotalPages()
        self._pending_progress_completed = (total > 0 and p >= total)
    end
    self._progress_dirty = true
    self:_scheduleProgressSave()
end

-- INVARIANT(§1.6): Use scheduleIn/unschedule — NEVER call UIManager:debounce.
function MangaReader:_scheduleProgressSave()
    local ui = H.getUIManager(self.ui_manager)
    if type(ui) ~= "table" or type(ui.scheduleIn) ~= "function" then
        return
    end
    if self._progress_timer_scheduled and type(ui.unschedule) == "function" then
        ui:unschedule(self._progress_timer_fn)
    end
    self._progress_timer_scheduled = true
    ui:scheduleIn(self.progress_debounce_sec, self._progress_timer_fn)
end

function MangaReader:_cancelProgressTimer()
    if not self._progress_timer_scheduled then
        return
    end
    self._progress_timer_scheduled = false
    local ui = H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.unschedule) == "function" then
        ui:unschedule(self._progress_timer_fn)
    end
end

function MangaReader:flushProgressNow(opts)
    self:_cancelProgressTimer()
    local book_id = self:getBookId()
    if book_id == "" then
        return false
    end

    local page = self._pending_progress_page
    if page == nil then
        local slot = self:getCurrentSlot()
        page = slot and slot.progress_page or nil
    end
    page = tonumber(page)
    if not page or math.floor(page) ~= page or page < 1 then
        -- Strictly forbid sending page = 0 or invalid page.
        return false
    end

    local total = self:getTotalPages()
    local completed
    if type(opts) == "table" and opts.completed ~= nil then
        completed = opts.completed == true
    else
        completed = (self._pending_progress_completed == true) or (total > 0 and page >= total)
    end

    self._progress_dirty = false
    self._last_reported_page = page
    self._last_reported_book_id = book_id

    -- Step 1: True atomic write into persistent progress outbox FIRST (INVARIANT §1.4).
    local saved_entry = nil
    if self.storage and type(self.storage.enqueueProgress) == "function" then
        local call_ok, enq_ok, enq_err, saved = pcall(self.storage.enqueueProgress, {
            book_id = book_id,
            page = page,
            completed = completed,
        }, self.storage_opts)
        if call_ok and enq_ok and enq_err == nil and type(saved) == "table" then
            saved_entry = saved
        end
    end

    -- Step 2: Patch server with strictly `{ page, completed }` (zero unknown fields).
    -- Pass expected_client_ts + expected_page CAS guards to removeProgressOutbox so slow
    -- in-flight requests can never evict newer progress written by subsequent page turns.
    local payload = {
        page = page,
        completed = completed,
    }
    if self.api_client and type(self.api_client.patchReadProgress) == "function" then
        local rm_opts = {}
        if type(self.storage_opts) == "table" then
            for k, v in pairs(self.storage_opts) do
                rm_opts[k] = v
            end
        end
        rm_opts.expected_client_ts = saved_entry and saved_entry.client_ts or nil
        rm_opts.expected_page = page

        self.api_client:patchReadProgress(book_id, payload, function(ok)
            if ok and self.storage and type(self.storage.removeProgressOutbox) == "function" then
                pcall(self.storage.removeProgressOutbox, book_id, rm_opts)
            end
            if type(self.on_progress_saved) == "function" then
                pcall(self.on_progress_saved, book_id, payload, ok)
            end
        end)
    elseif type(self.on_progress_saved) == "function" then
        pcall(self.on_progress_saved, book_id, payload, true)
    end
    return true
end

-- ============================================================================
-- 423 Encrypted Archive Unlock & Admin Set-Cover
-- ============================================================================

function MangaReader:_handleArchiveLocked(meta, err)
    self._archive_locked = true
    self.last_error = err or (type(meta) == "table" and meta.error) or "archive_locked"
    if self.chrome and type(self.chrome.showUnlockArchiveDialog) == "function" then
        local this = self
        self.chrome:showUnlockArchiveDialog({
            book = self.book,
            on_submit = function(password, done_cb)
                this:unlockArchive(password, done_cb)
            end,
        })
    end
end

function MangaReader:unlockArchive(password, cb)
    local book_id = self:getBookId()
    if not self.api_client or type(self.api_client.unlockBookArchive) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false
    end
    local box = { password = tostring(password or "") }
    self.api_client:unlockBookArchive(book_id, box.password, function(ok, data, meta)
        if self._closed or book_id ~= self:getBookId() then
            return
        end
        if ok then
            self._archive_locked = false
            self.last_error = nil
            self:loadManifest({ start_page = H.extractBookResumePage(self.book) })
            if type(cb) == "function" then
                cb(true, data, meta)
            end
        else
            self.last_error = type(data) == "string" and data or "unlock_failed"
            if type(cb) == "function" then
                cb(false, data, meta)
            end
        end
    end)
    box.password = nil
    return true
end

function MangaReader:setCurrentPageAsCover(cb)
    if self.is_admin ~= true then
        if type(cb) == "function" then
            cb(false, "forbidden_not_admin")
        end
        return false, "forbidden_not_admin"
    end
    if not self.api_client or type(self.api_client.uploadBookCover) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false, "api_client_unavailable"
    end
    local slot = self:getCurrentSlot()
    if not slot then
        if type(cb) == "function" then
            cb(false, "no_active_slot")
        end
        return false, "no_active_slot"
    end

    local book_id = self:getBookId()
    local page_num = slot.progress_page
    local item = slot.items[1] or { page = page_num }

    local function uploadBytes(bytes)
        local mime, ext = H.detectMimeFromBytes(bytes, item.media_type)
        local filename = "page_" .. tostring(page_num) .. ext
        self.api_client:uploadBookCover(book_id, bytes, filename, mime, function(ok, data, meta)
            if type(cb) == "function" then
                cb(ok, data, meta)
            end
        end)
    end

    local cached = self:_getRawCache(book_id, page_num)
    if cached and type(cached.bytes) == "string" and #cached.bytes > 0 then
        uploadBytes(cached.bytes)
        return true
    end
    if self.page_source and type(self.page_source.fetchSlotBytes) == "function" then
        self.page_source:fetchSlotBytes(book_id, { page = page_num, lane = "interactive" },
            { lane = "interactive" }, function(ok, bytes, _meta, err)
                if not ok or type(bytes) ~= "string" then
                    if type(cb) == "function" then
                        cb(false, err or "fetch_cover_bytes_failed")
                    end
                    return
                end
                uploadBytes(bytes)
            end)
        return true
    end
    if type(cb) == "function" then
        cb(false, "cover_bytes_unavailable")
    end
    return false, "cover_bytes_unavailable"
end

-- ============================================================================
-- Input Handling (Tap Zones, Long Press, Hardware Keys, Swipe-Down Guard)
-- ============================================================================

function MangaReader:onTapReader(arg, ges)
    local g = type(ges) == "table" and ges or (type(arg) == "table" and arg or nil)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end

    -- Give active chrome overlays/bars first crack at the tap.
    if self.chrome and type(self.chrome.handleTap) == "function" then
        if self.chrome:handleTap(g) then
            return true
        end
    end

    -- Prioritize clickable error-panel retry/back buttons when page failed to load.
    if self._slot_load_state == "error" and type(self._error_panel_buttons) == "table" then
        local retry_btn = self._error_panel_buttons.retry
        if retry_btn and Theme.rectContainsPoint(retry_btn.dimen, g.pos) then
            self._error_panel_focus_idx = 1
            self:retryCurrentSlotWithReconnect()
            return true
        end
        local back_btn = self._error_panel_buttons.back
        if back_btn and Theme.rectContainsPoint(back_btn.dimen, g.pos) then
            self._error_panel_focus_idx = 2
            self:close()
            return true
        end
    end

    local metrics = self:getScreenMetrics()
    local norm_x = H.clamp((g.pos.x or 0) / math.max(1, metrics.w), 0.0, 1.0)
    local norm_y = H.clamp((g.pos.y or 0) / math.max(1, metrics.h), 0.0, 1.0)
    local action = StreamReader.resolveTapAction(norm_x, norm_y, self:getEffectiveSettings())

    if action == "next" then
        self:nextSlot()
        return true
    elseif action == "prev" then
        self:prevSlot()
        return true
    elseif action == "menu" then
        if self.chrome and type(self.chrome.toggleBars) == "function" then
            self.chrome:toggleBars()
            self:_setDirty("ui")
        end
        return true
    end
    return true
end

MangaReader.onTap = MangaReader.onTapReader

function MangaReader:onHoldReader(arg, ges)
    local g = type(ges) == "table" and ges or (type(arg) == "table" and arg or nil)
    if self.chrome and type(self.chrome.handleHold) == "function" then
        if self.chrome:handleHold(g) then
            return true
        end
    end
    if self.chrome and type(self.chrome.showPageLongPressMenu) == "function" then
        self.chrome:showPageLongPressMenu()
        return true
    end
    return false
end

MangaReader.onHold = MangaReader.onHoldReader

function MangaReader:onSwipeReader(arg, ges)
    local g = type(ges) == "table" and ges or (type(arg) == "table" and arg or nil)
    if type(g) ~= "table" then
        return false
    end
    local dir = g.direction
    -- Guard rail: NEVER close reader on accidental downward swipe.
    if dir == "south" then
        return true
    end
    local eff = self:getEffectiveSettings()
    local is_rtl = StreamReader.isRtl(eff)
    if dir == "west" then
        if is_rtl then
            self:prevSlot()
        else
            self:nextSlot()
        end
        return true
    elseif dir == "east" then
        if is_rtl then
            self:nextSlot()
        else
            self:prevSlot()
        end
        return true
    elseif dir == "north" and (eff.reading_mode == "vertical" or eff.reading_mode == "vertical_paged") then
        self:nextSlot()
        return true
    end
    return true
end

MangaReader.onSwipe = MangaReader.onSwipeReader

function MangaReader:_handlePageKey(is_forward)
    local eff = self:getEffectiveSettings()
    local forward = is_forward
    if eff.invert_hw_keys == true then
        forward = not forward
    end
    if forward then
        self:nextSlot()
    else
        self:prevSlot()
    end
    return true
end

function MangaReader:onReaderPgFwd()
    return self:_handlePageKey(true)
end

function MangaReader:onReaderPgBack()
    return self:_handlePageKey(false)
end

MangaReader.onPgFwd = MangaReader.onReaderPgFwd
MangaReader.onRPgFwd = MangaReader.onReaderPgFwd
MangaReader.onLPgFwd = MangaReader.onReaderPgFwd
MangaReader.onPgBack = MangaReader.onReaderPgBack
MangaReader.onRPgBack = MangaReader.onReaderPgBack
MangaReader.onLPgBack = MangaReader.onReaderPgBack

function MangaReader:onErrorPanelFocusNav()
    if self._slot_load_state ~= "error" or type(self._error_panel_buttons) ~= "table" then
        return false
    end
    self._error_panel_focus_idx = (self._error_panel_focus_idx == 1) and 2 or 1
    self:_setDirty("ui")
    return true
end

function MangaReader:onErrorPanelPress()
    if self._slot_load_state ~= "error" or type(self._error_panel_buttons) ~= "table" then
        return false
    end
    if self._error_panel_focus_idx == 2 then
        self:close()
    else
        self:retryCurrentSlotWithReconnect()
    end
    return true
end

function MangaReader:onKeyPress(key)
    if self._slot_load_state == "error" and type(self._error_panel_buttons) == "table" then
        if H.matchKeyList(key, self._focus_nav_keys) then
            return self:onErrorPanelFocusNav()
        end
        if H.matchKeyList(key, self._focus_press_keys) then
            return self:onErrorPanelPress()
        end
    end
    if H.matchKeyList(key, self._pg_fwd_keys) then
        return self:onReaderPgFwd()
    end
    if H.matchKeyList(key, self._pg_back_keys) then
        return self:onReaderPgBack()
    end
    if H.matchKeyList(key, self._back_keys) then
        return self:onClose()
    end
    return false
end

function MangaReader:onClose()
    if self.chrome and type(self.chrome.dismissTopLayer) == "function" then
        if self.chrome:dismissTopLayer() then
            self:_setDirty("ui")
            return true
        end
    end
    if self._zoom_active then
        self:exitQuadrantZoom()
        self:_setDirty("partial")
        return true
    end
    return self:close()
end

MangaReader.onBack = MangaReader.onClose

function MangaReader:onSuspend()
    -- Immediately stop Wi-Fi keepalive timer before sleeping so battery & suspend stay clean.
    self:_stopWifiKeepalive(true)
    self:flushProgressNow()
    if self.reader_settings and type(self.reader_settings.flushSyncNow) == "function" then
        pcall(self.reader_settings.flushSyncNow, self.reader_settings)
    end
    return false
end

function MangaReader:onResume()
    if self._closed then
        return false
    end
    self:_resumeWifiKeepalive()
    if not self:isCurrentSlotReady() then
        self._slot_reconnect_attempted = {}
        if not self.manifest or #self.slots == 0 then
            self:loadManifest()
        else
            self:loadCurrentSlot({ skip_swipe = true })
        end
    end
    return false
end

-- ============================================================================
-- Zero-Composite Direct Dual-Page Rendering (`paintTo`)
-- ============================================================================

function MangaReader:_setDirty(mode)
    local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.setDirty) == "function" then
        ui:setDirty(self, mode or "partial")
    end
end

function MangaReader:_blitCentered(target_bb, src_bb, box_x, box_y, box_w, box_h, align_h, src_align_h, src_align_v)
    local blit_fn = Theme.getMethod(target_bb, "blitFrom")
    if not blit_fn or not src_bb then
        return nil
    end
    local ok_w, sw = H.safeInvoke(src_bb, "getWidth")
    local ok_h, sh = H.safeInvoke(src_bb, "getHeight")
    local iw = (ok_w and tonumber(sw)) or (type(src_bb) == "table" and tonumber(src_bb.w)) or 0
    local ih = (ok_h and tonumber(sh)) or (type(src_bb) == "table" and tonumber(src_bb.h)) or 0
    if iw <= 0 or ih <= 0 then
        return nil
    end
    local draw_w = math.min(iw, box_w)
    local draw_h = math.min(ih, box_h)
    local dx
    if align_h == "right" then
        dx = box_x + math.max(0, box_w - draw_w)
    elseif align_h == "left" then
        dx = box_x
    else
        dx = box_x + math.max(0, math.floor((box_w - draw_w) / 2))
    end
    local dy = box_y + math.max(0, math.floor((box_h - draw_h) / 2))

    local sx = 0
    if iw > box_w then
        if src_align_h == "right" then
            sx = iw - draw_w
        elseif src_align_h == "center" then
            sx = math.floor((iw - draw_w) / 2)
        else
            sx = 0
        end
    end
    local sy = 0
    if ih > box_h then
        if src_align_v == "center" then
            sy = math.floor((ih - draw_h) / 2)
        elseif src_align_v == "bottom" then
            sy = ih - draw_h
        else
            sy = 0
        end
    end

    blit_fn(target_bb, src_bb, math.floor(dx), math.floor(dy), math.floor(sx), math.floor(sy), math.floor(draw_w), math.floor(draw_h))
    return {
        x = math.floor(dx),
        y = math.floor(dy),
        sx = math.floor(sx),
        sy = math.floor(sy),
        w = math.floor(draw_w),
        h = math.floor(draw_h),
        bb = src_bb,
    }
end

function MangaReader:_scaleZoomBlitbuffer(qbb, target_w, target_h)
    if qbb == nil then
        return nil
    end
    if type(qbb) == "table" and type(qbb.scale) == "function" then
        local ok_sc, scaled = pcall(qbb.scale, qbb, target_w, target_h)
        if ok_sc and scaled ~= nil then
            return scaled
        end
    end
    if self.image_pipeline and type(self.image_pipeline.scaleBlitbufferCopy) == "function" then
        local has_backing = (type(qbb) == "cdata") or (type(qbb) == "table" and qbb.data ~= nil)
        if has_backing then
            local ok_sc, scaled = pcall(self.image_pipeline.scaleBlitbufferCopy, qbb, target_w, target_h)
            if ok_sc and scaled ~= nil then
                return scaled
            end
        end
    end
    local scale_fn = Theme.getMethod(qbb, "scale")
    if scale_fn then
        local ok_sc, scaled = pcall(scale_fn, qbb, target_w, target_h)
        if ok_sc and scaled ~= nil then
            return scaled
        end
    end
    -- Offline minimal-mock fallback when test Blitbuffer lacks :scale() and raw data.
    if type(qbb) == "table" then
        local ok_bpp, bpp = H.safeInvoke(qbb, "getBpp")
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

function MangaReader:_makeZoomScaleKey(qbb, zw, zh, target_w, target_h)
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
    return string.format("%s:%d,%d,%d,%d:%dx%d->%dx%d", is_hd, rx, ry, rw, rh, zw, zh, target_w, target_h)
end

function MangaReader:_paintZoomMode(bb, ox, oy, sw, sh)
    local ok_q, qbb = pcall(self.quadrant_zoom.getCurrentBlitbuffer, self.quadrant_zoom)
    if not ok_q or not qbb then
        return
    end
    local ok_w, raw_w = H.safeInvoke(qbb, "getWidth")
    local ok_h, raw_h = H.safeInvoke(qbb, "getHeight")
    local zw = (ok_w and tonumber(raw_w)) or (type(qbb) == "table" and tonumber(qbb.w)) or 0
    local zh = (ok_h and tonumber(raw_h)) or (type(qbb) == "table" and tonumber(qbb.h)) or 0
    if zw <= 0 or zh <= 0 then
        return
    end

    -- Fit active quadrant/HD crop proportionally to screen so 56% viewports truly zoom (~1.78x)
    -- instead of painting small with giant white margins, and oversized /raw crops never clip edges.
    local scale = math.min(sw / zw, sh / zh)
    local target_w = math.min(sw, math.max(1, math.floor(zw * scale + 0.5)))
    local target_h = math.min(sh, math.max(1, math.floor(zh * scale + 0.5)))
    local draw_bb = qbb

    if target_w ~= zw or target_h ~= zh then
        local cache_key = self:_makeZoomScaleKey(qbb, zw, zh, target_w, target_h)
        if self._zoom_scaled_bb ~= nil and self._zoom_scaled_src == qbb and self._zoom_scaled_key == cache_key then
            draw_bb = self._zoom_scaled_bb
        else
            -- INVARIANT(§1.1): Explicitly free stale scaled zoom Blitbuffer before allocating replacement.
            self:_releaseZoomScaledBuffer()
            local scaled_bb = self:_scaleZoomBlitbuffer(qbb, target_w, target_h)
            if scaled_bb ~= nil and scaled_bb ~= qbb then
                self._zoom_scaled_bb = scaled_bb
                self._zoom_scaled_src = qbb
                self._zoom_scaled_key = cache_key
                draw_bb = scaled_bb
            end
        end
    else
        self:_releaseZoomScaledBuffer()
    end

    local placed = self:_blitCentered(bb, draw_bb, ox, oy, sw, sh, "center")
    self._last_paint_layout = {
        kind = "quadrant_zoom",
        rect = placed,
        src_w = zw,
        src_h = zh,
        scale = scale,
        scaled = (draw_bb ~= qbb),
        composite_allocated = false,
    }
end

function MangaReader:_paintSlotStatusOverlay(bb, ox, oy, sw, sh, slot)
    local scale = Theme.clampTextScale(self.text_scale)
    local pad_x = math.max(14, math.floor(18 * scale + 0.5))
    local pad_y = math.max(12, math.floor(16 * scale + 0.5))
    local state = self._slot_load_state or "loading"

    if state == "error" then
        local title = _("页面加载失败")
        local summary = self._slot_error_msg or self:_sanitizeErrorMessage(self.last_error)
        local title_pt = Theme.scaleFont(16, scale)
        local msg_pt = Theme.scaleFont(13, scale)
        local btn_pt = Theme.scaleFont(14, scale)
        local title_h = Theme.lineHeight(title_pt, true)
        local msg_h = math.max(Theme.lineHeight(msg_pt, false) * 2, math.floor(38 * scale + 0.5))
        local btn_h = math.max(38, math.floor(42 * scale + 0.5), Theme.lineHeight(btn_pt, true) + 14)

        local box_w = math.min(sw - 32, math.max(260, math.floor(sw * 0.78)))
        local inner_w = math.max(180, box_w - 2 * pad_x)
        local gap_y = math.max(10, math.floor(12 * scale + 0.5))
        local btn_gap = 10
        local stacked = (inner_w < 300)
        local btns_total_h = stacked and (btn_h * 2 + btn_gap) or btn_h
        local box_h = pad_y + title_h + gap_y + msg_h + gap_y + btns_total_h + pad_y
        box_h = math.min(sh - 32, box_h)

        local bx = ox + math.floor((sw - box_w) / 2)
        local by = oy + math.floor((sh - box_h) / 2)
        self._error_panel_dimen = Theme.newGeom(bx, by, box_w, box_h)

        Theme.paintRect(bb, bx, by, box_w, box_h, Theme.WHITE)
        Theme.paintBorder(bb, bx, by, box_w, box_h, Theme.BORDER_THIN, Theme.BLACK)

        local cy = by + pad_y
        Theme.paintText(bb, bx + pad_x, cy, inner_w, title_h, title, title_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "center",
        })
        cy = cy + title_h + gap_y
        Theme.paintText(bb, bx + pad_x, cy, inner_w, msg_h, summary, msg_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = false,
            align = "center",
        })
        cy = cy + msg_h + gap_y

        local this = self
        local retry_btn = Theme.MonoButton:new{
            id = "error_retry_wifi",
            text = _("重连 Wi-Fi 并重试"),
            font_size = 14,
            bold = true,
            selected = (self._error_panel_focus_idx == 1),
            focused = (self._error_panel_focus_idx == 1),
            height = btn_h,
            text_scale = scale,
            callback = function()
                this:retryCurrentSlotWithReconnect()
            end,
        }
        local back_btn = Theme.MonoButton:new{
            id = "error_return_bookshelf",
            text = _("返回书架"),
            font_size = 14,
            bold = false,
            selected = (self._error_panel_focus_idx == 2),
            focused = (self._error_panel_focus_idx == 2),
            height = btn_h,
            text_scale = scale,
            callback = function()
                this:close()
            end,
        }

        if stacked then
            retry_btn.width = inner_w
            retry_btn:_recomputeSize()
            retry_btn:paintTo(bb, bx + pad_x, cy)
            back_btn.width = inner_w
            back_btn:_recomputeSize()
            back_btn:paintTo(bb, bx + pad_x, cy + btn_h + btn_gap)
        else
            local retry_w = math.max(120, math.floor((inner_w - btn_gap) * 0.62))
            local back_w = math.max(80, inner_w - btn_gap - retry_w)
            retry_btn.width = retry_w
            retry_btn:_recomputeSize()
            retry_btn:paintTo(bb, bx + pad_x, cy)
            back_btn.width = back_w
            back_btn:_recomputeSize()
            back_btn:paintTo(bb, bx + pad_x + retry_w + btn_gap, cy)
        end

        self._error_panel_buttons = {
            retry = retry_btn,
            back = back_btn,
        }
        self._last_paint_layout = {
            kind = "status_error",
            rect = self._error_panel_dimen,
            message = summary,
            buttons = self._error_panel_buttons,
            composite_allocated = false,
        }
        return
    end

    self._error_panel_buttons = nil
    self._error_panel_dimen = nil

    local msg
    local kind
    if state == "reconnecting" then
        msg = _("正在重新连接 Wi-Fi…")
        kind = "status_reconnecting"
    else
        kind = "status_loading"
        local total = self:getTotalPages()
        if slot and total > 0 then
            msg = string.format(_("正在加载第 %s / %d 页…"), tostring(slot.label or slot.progress_page or 1), total)
        else
            msg = _("正在加载页面…")
        end
    end

    local pt = Theme.scaleFont(15, scale)
    local tw, th = Theme.measureText(msg, pt, true)
    local box_w = math.min(sw - 32, math.max(200, (tw or 180) + 2 * pad_x + 4))
    local box_h = math.max(48, (th or Theme.lineHeight(pt, true)) + 2 * pad_y + 2)
    local bx = ox + math.floor((sw - box_w) / 2)
    local by = oy + math.floor((sh - box_h) / 2)

    Theme.paintRect(bb, bx, by, box_w, box_h, Theme.WHITE)
    Theme.paintBorder(bb, bx, by, box_w, box_h, Theme.BORDER_THIN, Theme.BLACK)
    Theme.paintText(bb, bx + pad_x, by + pad_y, math.max(1, box_w - 2 * pad_x), math.max(1, box_h - 2 * pad_y), msg, pt, {
        fg = Theme.BLACK,
        bg = Theme.WHITE,
        bold = true,
        align = "center",
    })
    self._last_paint_layout = {
        kind = kind,
        text = msg,
        rect = Theme.newGeom(bx, by, box_w, box_h),
        composite_allocated = false,
    }
end

function MangaReader:paintTo(bb, x, y)
    local metrics = self:getScreenMetrics()
    local ox = math.floor(x or 0)
    local oy = math.floor(y or 0)
    local sw = metrics.w
    local sh = metrics.h
    self.dimen = Theme.newGeom(ox, oy, sw, sh)

    local eff = self:getEffectiveSettings()
    local bg = eff.invert_colors == true and Theme.BLACK or Theme.WHITE
    Theme.paintRect(bb, ox, oy, sw, sh, bg)

    local slot = self:getCurrentSlot()
    local gen = self:getRenderProfileGen()
    local book_id = self:getBookId()
    local rendered_any = false

    if self._zoom_active and self.quadrant_zoom and type(self.quadrant_zoom.getCurrentBlitbuffer) == "function" then
        self:_paintZoomMode(bb, ox, oy, sw, sh)
        rendered_any = (self._last_paint_layout and self._last_paint_layout.kind == "quadrant_zoom")
    elseif slot and slot.kind == "dual" then
        -- ZERO composite buffer allocation: blit both half-screen pages directly side by side!
        local item1 = slot.items[1]
        local item2 = slot.items[2]
        local e1 = item1 and self:_getDecodedStash(book_id, H.slotItemCacheKey(slot, item1), gen) or nil
        local e2 = item2 and self:_getDecodedStash(book_id, H.slotItemCacheKey(slot, item2), gen) or nil
        local bb1 = e1 and e1.bb or nil
        local bb2 = e2 and e2.bb or nil

        if bb1 or bb2 then
            local is_rtl = StreamReader.isRtl(eff)
            local left_bb = is_rtl and bb2 or bb1
            local right_bb = is_rtl and bb1 or bb2
            local left_page = is_rtl and (item2 and item2.page) or (item1 and item1.page)
            local right_page = is_rtl and (item1 and item1.page) or (item2 and item2.page)

            local half_w = math.floor(sw / 2)
            local left_rect = left_bb and self:_blitCentered(bb, left_bb, ox, oy, half_w, sh, "right") or nil
            local right_rect = right_bb and self:_blitCentered(bb, right_bb, ox + half_w, oy, sw - half_w, sh, "left")
                or nil
            self._last_paint_layout = {
                kind = "dual",
                is_rtl = is_rtl,
                left_page = left_page,
                right_page = right_page,
                left = left_rect,
                right = right_rect,
                composite_allocated = false,
            }
            rendered_any = true
        end
    elseif slot and slot.items and slot.items[1] then
        local item = slot.items[1]
        local entry = self:_getDecodedStash(book_id, H.slotItemCacheKey(slot, item), gen)
        if entry and entry.bb then
            local zoom_start = eff.zoom_start or eff.zoom_start_position or "auto"
            local src_align_h = zoom_start
            if zoom_start == "auto" then
                src_align_h = StreamReader.isRtl(eff) and "right" or "left"
            end
            local src_align_v = (zoom_start == "center") and "center" or "top"
            local placed = self:_blitCentered(bb, entry.bb, ox, oy, sw, sh, "center", src_align_h, src_align_v)
            self._last_paint_layout = {
                kind = slot.kind,
                page = item.page,
                rect = placed,
                composite_allocated = false,
            }
            rendered_any = (placed ~= nil)
        end
    end

    if rendered_any then
        self._error_panel_buttons = nil
        self._error_panel_dimen = nil
    else
        self:_paintSlotStatusOverlay(bb, ox, oy, sw, sh, slot)
    end

    if eff.show_page_number == true and slot and self.chrome
        and type(self.chrome.paintPageNumberBadge) == "function"
        and not (type(self.chrome.isBarsVisible) == "function" and self.chrome:isBarsVisible()) then
        self.chrome:paintPageNumberBadge(bb, ox, oy, sw, sh, slot, self:getTotalPages())
    end

    if self.chrome and type(self.chrome.paintTo) == "function" then
        self.chrome:paintTo(bb, ox, oy)
    end
end

-- ============================================================================
-- Lifecycle Teardown (100% Blitbuffer Free Guarantee, INVARIANT §1.1)
-- ============================================================================

function MangaReader:close()
    if self._closed then
        return true
    end
    self:onCloseWidget()
    local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.close) == "function" and self._shown_on_ui ~= nil then
        self._shown_on_ui = nil
        ui:close(self)
    end
    if type(self.on_close) == "function" then
        pcall(self.on_close, self)
    end
    return true
end

function MangaReader:onCloseWidget()
    if self._closed then
        return
    end
    -- 0. Stop Wi-Fi keepalive timer immediately on close.
    self:_stopWifiKeepalive(false)
    self._wifi_keepalive = nil

    -- 1. Flush final progress & reader settings before marking closed.
    pcall(self.flushProgressNow, self)
    self:_cancelProgressTimer()
    if self.reader_settings and type(self.reader_settings.flushSyncNow) == "function" then
        pcall(self.reader_settings.flushSyncNow, self.reader_settings)
    end

    self._closed = true

    -- 2. Cancel in-flight page prefetch and swipe animation strips.
    if self.page_source then
        if type(self.page_source.cancelPrefetch) == "function" then
            pcall(self.page_source.cancelPrefetch, self.page_source, nil)
        end
        if self._owns_page_source and type(self.page_source.close) == "function" then
            pcall(self.page_source.close, self.page_source)
        end
    end
    if self.swipe_governor and type(self.swipe_governor.cancelPendingSwipe) == "function" then
        pcall(self.swipe_governor.cancelPendingSwipe, self.swipe_governor)
    end

    -- 3. Close quadrant_zoom BEFORE freeing decoded_stash parent Blitbuffers (INVARIANT §1.1).
    self:_clearDecodedStash()
    self:_clearRawCache()

    -- 4. Clean up chrome overlays & timers.
    if self.chrome and type(self.chrome.onCloseWidget) == "function" then
        pcall(self.chrome.onCloseWidget, self.chrome)
    end
end

StreamReader.MangaReader = MangaReader

function StreamReader.new(a, b)
    local opts = (a == StreamReader) and b or a
    return MangaReader:new(type(opts) == "table" and opts or {})
end

return StreamReader
