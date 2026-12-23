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

MangaReader session I/O & cache mixin (`ReaderSessionIO.attach(MangaReader, deps)`):
- Two-layer RAM cache (`raw_cache` compressed bytes + `decoded_stash` decoded
  Blitbuffers keyed by `book_id:slot_key:render_profile_gen`) with strict
  explicit `:free()` and quadrant_zoom-first teardown ordering.
- Interactive fetch, 1-shot rare-format transcode fallback, lazy wide-page
  dimension probe & reverse-turn re-anchoring, and RAM-tiered prefetch.
- Foreground Wi-Fi keepalive, pure-LAN `runWhenConnected` auto-reconnect,
  case-insensitive error redaction, and non-polluting screensaver cover sync.
- 10s `scheduleIn`/`unschedule` progress debounce with atomic outbox-first
  persistence, 423 encrypted archive unlock, and admin-gated set-cover upload.
--]]--

-- INVARIANT(§1.1, §1.3, §1.4, §1.5, §1.6)

local Theme = require("ui.theme")
local Storage = require("storage")
local RenderSlots = require("reader.render_slots")
local OffloadClient = require("reader.offload_client")

local gettext_mod = Theme.safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local ReaderSessionIO = {}

-- ============================================================================
-- Helper Namespace (keeps module upvalue count tiny)
-- ============================================================================

local IO = {}

local DEFAULT_DEPS = {
    StreamReader = nil,
    RenderSlots = RenderSlots,
    Storage = Storage,
    Theme = Theme,
    H = nil,
}

function IO.getDeps(self)
    if type(self) == "table" and type(self._session_io_deps) == "table" then
        return self._session_io_deps
    end
    return DEFAULT_DEPS
end

function IO.safeInvoke(obj, method_name, ...)
    local fn = Theme.getMethod(obj, method_name)
    if not fn then
        return false, nil
    end
    return pcall(fn, obj, ...)
end

function IO.getDevice(explicit_device)
    if type(explicit_device) ~= "nil" then
        return explicit_device
    end
    return Theme.safeRequire("device")
end

function IO.getUIManager(explicit_ui)
    if type(explicit_ui) ~= "nil" then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
end

-- Device:has*() MUST be invoked with colon + parentheses.
function IO.isColorScreen(device)
    local dev = IO.getDevice(device)
    local fn = Theme.getMethod(dev, "hasColorScreen")
    if fn then
        local ok, val = pcall(fn, dev)
        if ok then
            return val == true
        end
    end
    return false
end

function IO.estimateBlitbufferBytes(bb, meta, is_color)
    if type(meta) == "table" and type(meta.bytes) == "number" and meta.bytes > 0 then
        return math.floor(meta.bytes)
    end
    local ok_w, w = IO.safeInvoke(bb, "getWidth")
    local ok_h, h = IO.safeInvoke(bb, "getHeight")
    local bw = (ok_w and tonumber(w)) or (type(bb) == "table" and tonumber(bb.w)) or 0
    local bh = (ok_h and tonumber(h)) or (type(bb) == "table" and tonumber(bb.h)) or 0
    if bw <= 0 or bh <= 0 then
        return 1024
    end
    local ok_bpp, bpp = IO.safeInvoke(bb, "getBpp")
    local bytes_per_px = is_color and 4 or 1
    if ok_bpp and type(bpp) == "number" and bpp > 0 then
        bytes_per_px = math.max(1, math.ceil(bpp / 8))
    end
    return math.floor(bw * bh * bytes_per_px)
end

IO.detectMimeFromBytes = OffloadClient.detectMimeFromBytes

function IO.isLoopbackUrl(url)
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

IO.isUnsupportedFormatError = OffloadClient.isUnsupportedFormatError

function IO.isNetworkError(err, meta)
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

-- Redact API keys, Authorization headers, query tokens, and private LAN hosts before UI paint.
function IO.sanitizeErrorText(raw_err, diag)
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

ReaderSessionIO.estimateBlitbufferBytes = IO.estimateBlitbufferBytes
ReaderSessionIO.detectMimeFromBytes = IO.detectMimeFromBytes
ReaderSessionIO.isLoopbackUrl = IO.isLoopbackUrl
ReaderSessionIO.isUnsupportedFormatError = IO.isUnsupportedFormatError
ReaderSessionIO.isNetworkError = IO.isNetworkError
ReaderSessionIO.sanitizeErrorText = IO.sanitizeErrorText

-- ============================================================================
-- Mixin Methods Attached onto MangaReader
-- ============================================================================

local Methods = {}

-- ----------------------------------------------------------------------------
-- Two-Layer Cache Management (`raw_cache` & `decoded_stash`)
-- ----------------------------------------------------------------------------

function Methods:_makeRawKey(book_id, page_num, key_or_plan)
    if type(key_or_plan) == "string" and key_or_plan ~= "" then
        return key_or_plan
    end
    return OffloadClient.makeRawCacheKey(book_id, page_num, key_or_plan)
end

function Methods:_makeStashKey(book_id, slot_key, gen)
    return tostring(book_id) .. ":" .. tostring(slot_key) .. ":" .. tostring(gen)
end

function Methods:_putRawCache(book_id, page_num, bytes, meta, bypass_low_bw, key_or_plan)
    if type(bytes) ~= "string" then
        return
    end
    local key = self:_makeRawKey(book_id, page_num, key_or_plan)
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

function Methods:_deleteRawCacheEntry(book_id, page_num, key_or_plan)
    local key = self:_makeRawKey(book_id, page_num, key_or_plan)
    local existing = self.raw_cache[key]
    if existing then
        self._raw_cache_bytes = math.max(0, self._raw_cache_bytes - (existing.size or 0))
        self.raw_cache[key] = nil
        return true
    end
    return false
end

function Methods:_getRawCache(book_id, page_num, key_or_plan)
    local key = self:_makeRawKey(book_id, page_num, key_or_plan)
    local entry = self.raw_cache[key]
    if entry then
        self._cache_tick = self._cache_tick + 1
        entry.last_used = self._cache_tick
    end
    return entry
end

function Methods:_evictRawCache(current_page)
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
        -- Retain at least 2 pages (1 in ultra_low) in raw_cache to avoid back-and-forth thrashing.
        local min_keep = (self.ram_tier and self.ram_tier.is_ultra_low_ram == true) and 1 or 2
        if count <= min_keep or not victim_key then
            break
        end
        local removed = self.raw_cache[victim_key]
        self.raw_cache[victim_key] = nil
        self._raw_cache_bytes = math.max(0, self._raw_cache_bytes - removed.size)
    end
end

function Methods:_clearRawCache()
    self.raw_cache = {}
    self._raw_cache_bytes = 0
end

-- Never free a parent Blitbuffer while a quadrant_zoom viewport is alive.
function Methods:_freeStashEntry(key)
    local entry = self.decoded_stash[key]
    if not entry then
        return false
    end
    if self._zoom_active and type(self._zoom_parent_bb) ~= "nil" and type(entry.bb) ~= "nil"
        and self._zoom_parent_bb == entry.bb then
        self:exitQuadrantZoom()
    end
    self.decoded_stash[key] = nil
    self._decoded_stash_bytes = math.max(0, self._decoded_stash_bytes - (entry.bytes or 0))
    Theme.safeFree(entry.bb)
    entry.bb = nil
    return true
end

function Methods:_purgeStaleDecodedGen(current_gen)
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

function Methods:_evictNonCurrentDecodedStash()
    local cur_slot = self:getCurrentSlot()
    local protected = cur_slot and self:_getSlotProtectedKeys(
        self:getBookId(), cur_slot, self:getRenderProfileGen()
    ) or {}
    local stale_keys = {}
    for k, entry in pairs(self.decoded_stash) do
        local is_protected = protected[k] == true
            or (self._zoom_active and type(self._zoom_parent_bb) ~= "nil" and type(entry.bb) ~= "nil"
                and self._zoom_parent_bb == entry.bb)
        if not is_protected then
            stale_keys[#stale_keys + 1] = k
        end
    end
    for i = 1, #stale_keys do
        self:_freeStashEntry(stale_keys[i])
    end
    return #stale_keys
end

function Methods:_evictDecodedStash(current_page, protected_keys)
    local budget = self.ram_tier.stash_max_bytes
    local cur_bid = self:getBookId()
    while self._decoded_stash_bytes > budget do
        local victim_key = nil
        local victim_dist = -1
        local victim_tick = math.huge
        for k, entry in pairs(self.decoded_stash) do
            local is_protected = (type(protected_keys) == "table" and protected_keys[k] == true)
                or (self._zoom_active and type(self._zoom_parent_bb) ~= "nil" and type(entry.bb) ~= "nil"
                    and self._zoom_parent_bb == entry.bb)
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

function Methods:_putDecodedStash(book_id, slot_key, page_num, gen, bb, meta, protected_keys)
    local key = self:_makeStashKey(book_id, slot_key, gen)
    if self.decoded_stash[key] then
        if type(self.decoded_stash[key].bb) ~= "nil" and type(bb) ~= "nil"
            and self.decoded_stash[key].bb == bb then
            self._cache_tick = self._cache_tick + 1
            self.decoded_stash[key].last_used = self._cache_tick
            return key
        end
        self:_freeStashEntry(key)
    end
    self._cache_tick = self._cache_tick + 1
    local is_color = IO.isColorScreen(self.device)
    local est_bytes = IO.estimateBlitbufferBytes(bb, meta, is_color)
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

function Methods:_getDecodedStash(book_id, slot_key, gen)
    local key = self:_makeStashKey(book_id, slot_key, gen)
    local entry = self.decoded_stash[key]
    if entry then
        self._cache_tick = self._cache_tick + 1
        entry.last_used = self._cache_tick
    end
    return entry
end

-- Close quadrant_zoom viewport FIRST before freeing parent Blitbuffers.
function Methods:_clearDecodedStash()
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

function Methods:getDecodedStashCount()
    local n = 0
    for _k in pairs(self.decoded_stash) do
        n = n + 1
    end
    return n
end

function Methods:isCurrentSlotReady()
    if self._closed then
        return false
    end
    local slot = self:getCurrentSlot()
    if not slot then
        return false
    end
    return self:_isSlotFullyDecoded(self:getBookId(), slot, self:getRenderProfileGen())
end

-- ----------------------------------------------------------------------------
-- Wi-Fi Keepalive, Network Reconnect, Error Sanitization & Screensaver Cover
-- ----------------------------------------------------------------------------

function Methods:_getHttpWorker()
    if self.http_worker ~= nil then
        return self.http_worker
    end
    return Theme.safeRequire("http_worker")
end

function Methods:_getNetworkMgr()
    if self.network_mgr ~= nil then
        return self.network_mgr
    end
    return Theme.safeRequire("ui/network/manager")
end

function Methods:_isServerLoopback()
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
    return IO.isLoopbackUrl(url)
end

function Methods:_isNetworkDisconnected()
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

-- Always wake LAN Wi-Fi via HttpWorker.runWhenConnected (NEVER runWhenOnline).
function Methods:_runWhenConnected(callback)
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

function Methods:_ensureWifiKeepaliveController()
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

function Methods:_startWifiKeepalive()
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

function Methods:_resumeWifiKeepalive()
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

function Methods:_stopWifiKeepalive(is_suspend)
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

function Methods:_sanitizeErrorMessage(raw_err)
    return IO.sanitizeErrorText(raw_err, self.diag)
end

function Methods:_setSlotError(raw_err)
    self.last_error = raw_err or "load_failed"
    self._slot_load_state = "error"
    self._slot_error_msg = self:_sanitizeErrorMessage(self.last_error)
    self._error_panel_focus_idx = 1
    self:_setDirty("ui")
end

-- Sync active manga cover for suspend lockscreen without polluting host lastfile.
function Methods:_syncScreensaverCover(opts)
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
    local deps = IO.getDeps(self)
    local storage = self.storage or deps.Storage or Storage
    local pool = self.pool or (type(self.api_client) == "table" and self.api_client.pool) or nil

    if type(raw_bytes) == "string" and #raw_bytes > 0 then
        if cur_book_id ~= "" and self._screensaver_synced_book_id == cur_book_id then
            return false
        end
        if self.plugin and type(self.plugin.updateActiveScreensaverCover) == "function" then
            local ok_c, saved_path = pcall(self.plugin.updateActiveScreensaverCover, self.plugin, {
                book_id = cur_book_id,
                series_id = cur_series_id,
                api_client = self.api_client,
                pool = pool,
                bytes = raw_bytes,
            })
            if ok_c and saved_path ~= false then
                self._screensaver_synced_book_id = cur_book_id
            end
            return ok_c
        elseif storage and type(storage.saveScreensaverCover) == "function" then
            local ok_s, saved_path = pcall(storage.saveScreensaverCover, raw_bytes, self.storage_opts)
            if ok_s and saved_path ~= false then
                self._screensaver_synced_book_id = cur_book_id
            end
            return ok_s
        end
        return false
    end

    if self.plugin and type(self.plugin.updateActiveScreensaverCover) == "function" then
        local ok_c, saved_path = pcall(self.plugin.updateActiveScreensaverCover, self.plugin, {
            book_id = cur_book_id,
            series_id = cur_series_id,
            api_client = self.api_client,
            pool = pool,
            on_done = function(done_path)
                if type(done_path) == "string" and done_path ~= ""
                    and not self._closed and self:getBookId() == cur_book_id then
                    self._screensaver_synced_book_id = cur_book_id
                end
            end,
        })
        if ok_c and type(saved_path) == "string" and saved_path ~= "" then
            self._screensaver_synced_book_id = cur_book_id
        end
        return ok_c
    end
    return false
end

-- ----------------------------------------------------------------------------
-- Manifest Loading, Lazy Wide-Page Probe & Slot Rendering Pipeline
-- ----------------------------------------------------------------------------

function Methods:rebuildSlots(anchor_page, prefer_second_half)
    local pages = (type(self.manifest) == "table" and self.manifest.pages) or {}
    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    local deps = IO.getDeps(self)
    local sr = deps.StreamReader
    local build_fn = (type(sr) == "table" and type(sr.buildRenderSlots) == "function")
        and sr.buildRenderSlots or RenderSlots.buildRenderSlots
    self.slots, self.page_to_slot = build_fn(pages, eff, metrics)
    if #self.slots == 0 then
        self.current_slot_index = 1
        return
    end
    if anchor_page ~= nil then
        self:reanchorSlotForPage(anchor_page, prefer_second_half)
    else
        self.current_slot_index = RenderSlots.clamp(self.current_slot_index or 1, 1, #self.slots)
    end
end

--- Re-anchor current slot index after lazy dimension probe or settings rebuild.
-- When navigating backward (`prefer_second_half == true`), lands on the trailing half/strip.
function Methods:reanchorSlotForPage(page_num, prefer_second_half)
    local deps = IO.getDeps(self)
    local sr = deps.StreamReader
    local find_fn = (type(sr) == "table" and type(sr.findSlotForPage) == "function")
        and sr.findSlotForPage or RenderSlots.findSlotForPage
    local idx = find_fn(self.slots, page_num, prefer_second_half)
    self.current_slot_index = RenderSlots.clamp(idx, 1, math.max(1, #self.slots))
    return self.current_slot_index
end

function Methods:loadManifest(opts)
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

    self.page_source:getManifest(book_id, function(ok, data, meta_or_err, fourth_meta)
        if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
            return
        end
        if not ok then
            local meta = (type(fourth_meta) == "table" and fourth_meta)
                or (type(meta_or_err) == "table" and meta_or_err)
                or (type(data) == "table" and data)
                or {}
            if meta.archive_locked == true or tonumber(meta.status) == 423 then
                local lock_err = (type(data) == "string" and data ~= "" and data)
                    or (type(meta_or_err) == "string" and meta_or_err ~= "" and meta_or_err)
                    or meta.error
                self:_handleArchiveLocked(meta, lock_err)
                return
            end
            if tonumber(meta.status) == 422 and type(self.on_epub_handoff) == "function" then
                local bridge = Theme.safeRequire("reader.native_epub_bridge")
                if type(bridge) == "table" and type(bridge.isEpubFileCandidate) == "function"
                    and bridge.isEpubFileCandidate(self.book) then
                    local hbook, hfn = self.book, self.on_epub_handoff
                    local hctx = { books = self.books, index = self.book_index, series = self.series }
                    self:close()
                    pcall(hfn, hbook, hctx)
                    return
                end
            end
            local err_text = (type(data) == "string" and data ~= "" and data)
                or (type(meta_or_err) == "string" and meta_or_err ~= "" and meta_or_err)
                or meta.error
                or "manifest_failed"
            if not options.after_reconnect and not self:_isServerLoopback() and IO.isNetworkError(err_text, meta) then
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
            start_page = RenderSlots.extractBookResumePage(self.book)
        end

        self:rebuildSlots(start_page, prefer_last)
        if self.chrome and type(self.chrome.syncFromReader) == "function" then
            self.chrome:syncFromReader()
        end
        self:loadCurrentSlot({ skip_swipe = true })
    end)
    return true
end

function Methods:_buildRenderProfile(slot, lane, page_num, item)
    local eff = self:getEffectiveSettings()
    local book_id = self:getBookId()
    local pno = page_num or (type(item) == "table" and item.page)
        or (type(slot) == "table" and type(slot.items) == "table" and slot.items[1] and slot.items[1].page)
    local fb_key = (pno ~= nil) and self:_makeRawKey(book_id, pno) or nil
    local force_transcode = (fb_key ~= nil and type(self._transcode_fallback_pages) == "table"
        and self._transcode_fallback_pages[fb_key] == true)
    local deps = IO.getDeps(self)
    local sr = deps.StreamReader
    return OffloadClient.buildSlotRenderProfile(slot, item, eff, self:getScreenMetrics(), {
        lane = lane or "interactive",
        page_num = pno,
        book_id = book_id,
        force_transcode = force_transcode,
        render_profile_gen = self:getRenderProfileGen(),
        capabilities = OffloadClient.resolveClientCapabilities(self.api_client, self.page_source),
        is_color_screen = IO.isColorScreen(self.device),
        spread_aspect_threshold = type(sr) == "table" and sr.SPREAD_ASPECT_THRESHOLD or nil,
        build_base_profile_fn = RenderSlots.buildRenderProfile,
    })
end

function Methods:_buildDecodeOpts(slot, item, meta)
    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    local deps = IO.getDeps(self)
    local sr = deps.StreamReader
    return RenderSlots.buildDecodeOpts(slot, item, eff, metrics, {
        is_color = IO.isColorScreen(self.device),
        is_high_ram = self.ram_tier.is_high_ram,
        is_ultra_low_ram = self.ram_tier.is_ultra_low_ram == true,
        ram_tier = self.ram_tier.tier,
        lowmem_output_bytes = self.ram_tier.lowmem_output_bytes,
        lowmem_work_max_bytes = self.ram_tier.lowmem_work_max_bytes,
        device = self.device,
        applied_ops = type(meta) == "table" and meta.applied_ops or nil,
        server_orig_size = type(meta) == "table" and meta.orig_size or nil,
        server_orig_crop_rect = type(meta) == "table" and meta.crop_rect or nil,
        spread_aspect_threshold = type(sr) == "table" and sr.SPREAD_ASPECT_THRESHOLD or nil,
    })
end

function Methods:_maybeLazyProbeAndReanchor(slot, item, bytes, meta, book_id, rkey)
    if not slot or not slot.lazy_probe or not item
        or (item.width and item.width > 0 and item.height and item.height > 0) then
        return false
    end
    local probe_fn = self.image_pipeline and self.image_pipeline.probeDimensions or nil
    local pw, ph = OffloadClient.extractOriginalDimensions(meta, bytes, probe_fn)
    if not pw or not ph then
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

    local any_unprobed = false
    if type(slot.items) == "table" then
        for i = 1, #slot.items do
            local it = slot.items[i]
            if not (it.width and it.width > 0 and it.height and it.height > 0) then
                any_unprobed = true
                break
            end
        end
    end
    if not any_unprobed then
        slot.lazy_probe = nil
    end

    local eff = self:getEffectiveSettings()
    local metrics = self:getScreenMetrics()
    local deps = IO.getDeps(self)
    local sr = deps.StreamReader
    local needs_rebuild = RenderSlots.shouldRebuildAfterLazyProbe(slot, pw, ph, eff, metrics, {
        spread_aspect_threshold = type(sr) == "table" and sr.SPREAD_ASPECT_THRESHOLD or nil,
        spread_max_aspect = type(sr) == "table" and sr.SPREAD_MAX_ASPECT or nil,
        tall_strip_step_ratio = type(sr) == "table" and sr.TALL_STRIP_STEP_RATIO or nil,
    })

    if needs_rebuild then
        local anchor_page = item.page
        if slot.kind == "dual" and type(slot.items) == "table" and slot.items[1] and slot.items[1].page
            and self._last_nav_dir ~= -1 then
            anchor_page = slot.items[1].page
        end
        local prefer_second = (self._last_nav_dir == -1)
        self:rebuildSlots(anchor_page, prefer_second)
        return true
    end

    local bid = book_id or self:getBookId()
    local next_prof = self:_buildRenderProfile(slot, "interactive", item.page, item)
    if next_prof and next_prof.raw_cache_key and rkey and next_prof.raw_cache_key ~= rkey then
        self._lazy_probe_refetched = self._lazy_probe_refetched or {}
        local refetch_key = tostring(bid) .. ":" .. tostring(item.page)
        if not self._lazy_probe_refetched[refetch_key] then
            self._lazy_probe_refetched[refetch_key] = true
            self:_deleteRawCacheEntry(bid, item.page, rkey)
            return true
        end
    end
    return false
end

function Methods:_getSlotProtectedKeys(book_id, slot, gen)
    local keys = {}
    if type(slot) ~= "table" or type(slot.items) ~= "table" then
        return keys
    end
    for i = 1, #slot.items do
        local sk = RenderSlots.slotItemCacheKey(slot, slot.items[i])
        keys[self:_makeStashKey(book_id, sk, gen)] = true
    end
    return keys
end

function Methods:_isSlotFullyDecoded(book_id, slot, gen)
    if type(slot) ~= "table" or type(slot.items) ~= "table" or #slot.items == 0 then
        return false
    end
    for i = 1, #slot.items do
        local sk = RenderSlots.slotItemCacheKey(slot, slot.items[i])
        if not self:_getDecodedStash(book_id, sk, gen) then
            return false
        end
    end
    return true
end

function Methods:_decodeAndStashItem(book_id, slot, item, bytes, meta, gen, opts, offload_plan)
    if not self.image_pipeline or type(self.image_pipeline.decodeAndTransform) ~= "function" then
        self.last_error = "image_pipeline_unavailable"
        return false, self.last_error
    end

    local decode_opts = self:_buildDecodeOpts(slot, item, meta)
    local bb, dec_meta, err = self.image_pipeline.decodeAndTransform(bytes, decode_opts)
    if type(bb) == "nil" or bb == false then
        self.last_error = err or "decode_failed"
        return false, self.last_error
    end

    -- Free decoded Blitbuffer immediately if reader closed, switched volume, or changed gen.
    if self._closed or book_id ~= self:getBookId() or gen ~= self:getRenderProfileGen() then
        Theme.safeFree(bb)
        return false, "stale_or_closed"
    end

    local sk = RenderSlots.slotItemCacheKey(slot, item)
    local protected = self:_getSlotProtectedKeys(book_id, slot, gen)
    self:_putDecodedStash(book_id, sk, item.page, gen, bb, OffloadClient.enrichDecodeMeta(dec_meta, decode_opts), protected)

    -- Sync page 1 as lockscreen cover; when server offloaded a sliced half/strip, trigger full book cover thumbnail.
    if item.page == 1 then
        if type(offload_plan) == "table" and offload_plan.is_sliced == true then
            if self._screensaver_synced_book_id ~= book_id then
                self:_syncScreensaverCover()
            end
        elseif type(bytes) == "string" and #bytes > 0 then
            local fmt_ok = true
            if type(self.image_pipeline.sniffFormat) == "function" then
                local ok_sn, fmt = pcall(self.image_pipeline.sniffFormat, bytes)
                fmt_ok = (not ok_sn) or (fmt ~= "unknown")
            end
            if fmt_ok then
                self:_syncScreensaverCover({ bytes = bytes })
            end
        end
    end

    -- opdsforcomic 0.1.5 optimization: pre-stash sibling half only when offload is off (offloaded bytes are already sliced).
    local offload_active = (type(offload_plan) == "table" and offload_plan.enabled == true)
    local allow_sibling = (not offload_active)
        and (not self.ram_tier or self.ram_tier.stash_sibling ~= false)
        and (not opts or opts.stash_sibling ~= false)
    if slot.kind == "split" and allow_sibling then
        local sibling_idx = (item.half == "first") and (slot.slot_index + 1) or (slot.slot_index - 1)
        local sibling_slot = self.slots[sibling_idx]
        if sibling_slot and sibling_slot.kind == "split"
            and sibling_slot.progress_page == slot.progress_page
            and sibling_slot.items[1] then
            local sib_item = sibling_slot.items[1]
            local sib_sk = RenderSlots.slotItemCacheKey(sibling_slot, sib_item)
            if not self:_getDecodedStash(book_id, sib_sk, gen) then
                local sib_opts = self:_buildDecodeOpts(sibling_slot, sib_item, meta)
                local sib_bb, sib_meta = self.image_pipeline.decodeAndTransform(bytes, sib_opts)
                if type(sib_bb) ~= "nil" and sib_bb ~= false then
                    if self._closed or book_id ~= self:getBookId() or gen ~= self:getRenderProfileGen() then
                        Theme.safeFree(sib_bb)
                    else
                        self:_putDecodedStash(
                            book_id, sib_sk, sib_item.page, gen, sib_bb,
                            OffloadClient.enrichDecodeMeta(sib_meta, sib_opts), protected
                        )
                    end
                end
            end
        end
    end

    return true, nil
end

function Methods:_onSlotReady(slot, opts)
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
        local entry = self:_getDecodedStash(book_id, RenderSlots.slotItemCacheKey(slot, slot.items[1]), gen)
        primary_bb = entry and entry.bb or nil
    end

    local refresh_mode = "partial"
    if self.swipe_governor then
        local need_full = false
        if type(primary_bb) ~= "nil" and primary_bb ~= false
            and type(self.swipe_governor.sampleGrid24x32) == "function"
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
            local raw_dir = (opts and opts.direction) or self._last_nav_dir
            local sweep_dir
            if raw_dir == "ltr" or raw_dir == "rtl" then
                sweep_dir = raw_dir
            else
                local nav_sign = (tonumber(raw_dir) == -1) and -1 or 1
                local is_rtl = RenderSlots.isRtl(eff)
                sweep_dir = ((is_rtl and nav_sign == 1) or ((not is_rtl) and nav_sign == -1)) and "ltr" or "rtl"
            end
            local metrics = self:getScreenMetrics()
            pcall(self.swipe_governor.performTurnRefresh, self.swipe_governor, {
                widget = self,
                need_full_refresh = need_full,
                swipe_mode = eff_swipe,
                swipe_animation = eff_swipe,
                direction = sweep_dir,
                screen_w = metrics.w,
                screen_h = metrics.h,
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

function Methods:_schedulePrefetch()
    if self._closed or not self.page_source then
        return
    end
    if type(self.page_source.cancelPrefetch) == "function" then
        pcall(self.page_source.cancelPrefetch, self.page_source, nil)
    end
    if type(self.page_source.fetchSlotBytes) ~= "function" then
        return
    end

    local ahead = tonumber(self.ram_tier and self.ram_tier.prefetch_ahead)
    if ahead == nil then
        if self.ram_tier and self.ram_tier.is_ultra_low_ram == true then
            ahead = 0
        else
            ahead = (self.ram_tier and self.ram_tier.is_high_ram) and 2 or 1
        end
    end
    if ahead <= 0 then
        return
    end
    local book_id = self:getBookId()
    local seq = self._load_seq
    local seen_keys = {}
    for offset = 1, ahead do
        local s = self.slots[self.current_slot_index + offset]
        if s and type(s.items) == "table" then
            for j = 1, #s.items do
                local item = s.items[j]
                if item.page then
                    local profile = self:_buildRenderProfile(s, "prefetch", item.page, item)
                    local rkey = profile.raw_cache_key
                    if not seen_keys[rkey] and not self:_getRawCache(book_id, item.page, rkey) then
                        seen_keys[rkey] = true
                        self.page_source:fetchSlotBytes(book_id, item, profile, function(ok, bytes, meta)
                            if self._closed or seq ~= self._load_seq or book_id ~= self:getBookId() then
                                return
                            end
                            if ok and type(bytes) == "string" then
                                self:_putRawCache(book_id, item.page, bytes, meta, profile.bypass_low_bw, rkey)
                            end
                        end)
                    end
                end
            end
        end
    end
end

function Methods:_fetchAndDecodeSlotItem(book_id, slot, item, seq, slot_idx, opts, prebuilt_profile)
    local profile = prebuilt_profile or self:_buildRenderProfile(slot, "interactive", item.page, item)
    local used_bypass = (profile.bypass_low_bw == true)
    local rkey = profile.raw_cache_key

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
                and IO.isNetworkError(err_msg, m) then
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
        self:_putRawCache(book_id, item.page, bytes, meta, used_bypass, rkey)

        if self:getCurrentSlot() ~= slot then
            return
        end

        -- Check lazy dimension probe before decoding (prefers server X-MA-Orig-Size).
        if self:_maybeLazyProbeAndReanchor(slot, item, bytes, meta, book_id, rkey) then
            self:loadCurrentSlot(opts)
            return
        end

        local cur_gen = self:getRenderProfileGen()
        if cur_gen ~= self._last_render_gen then
            self:_purgeStaleDecodedGen(cur_gen)
        end
        local active_slot = self:getCurrentSlot()
        if not active_slot or self.current_slot_index ~= slot_idx or active_slot ~= slot then
            return
        end

        local dec_ok, dec_err = self:_decodeAndStashItem(
            book_id, active_slot, item, bytes, meta, cur_gen, opts, profile.offload_plan
        )
        if not dec_ok then
            if self:_tryTranscodeFallback(book_id, active_slot, item, used_bypass, dec_err, seq, slot_idx, opts, rkey) then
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

-- When bypass_low_bw=true returns a rare format (e.g. AVIF/HEIC/JXL) unsupported by local
-- decoders, transparently fall back ONCE to server JPEG transcoding (bypass_low_bw=false).
function Methods:_tryTranscodeFallback(book_id, slot, item, used_bypass, dec_err, seq, slot_idx, opts, raw_key)
    if not used_bypass or not IO.isUnsupportedFormatError(dec_err) then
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
    self:_deleteRawCacheEntry(book_id, item.page, raw_key)
    self:_deleteRawCacheEntry(book_id, item.page)
    self.last_error = nil
    self._slot_load_state = "loading"
    self._slot_error_msg = nil
    self:_fetchAndDecodeSlotItem(book_id, slot, item, seq, slot_idx, opts)
    return true
end

function Methods:loadCurrentSlot(opts)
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
    local profiles = {}
    local needs_network = false
    for i = 1, #slot.items do
        local item = slot.items[i]
        local sk = RenderSlots.slotItemCacheKey(slot, item)
        if not self:_getDecodedStash(book_id, sk, gen) then
            local prof = self:_buildRenderProfile(slot, "interactive", item.page, item)
            profiles[i] = prof
            if not self:_getRawCache(book_id, item.page, prof.raw_cache_key) then
                needs_network = true
            end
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
        local sk = RenderSlots.slotItemCacheKey(slot, item)
        if not self:_getDecodedStash(book_id, sk, gen) then
            local prof = profiles[i] or self:_buildRenderProfile(slot, "interactive", item.page, item)
            local rkey = prof.raw_cache_key
            local cached = self:_getRawCache(book_id, item.page, rkey)
            if cached then
                if self:_maybeLazyProbeAndReanchor(slot, item, cached.bytes, cached.meta, book_id, rkey) then
                    return self:loadCurrentSlot(opts)
                end
                local dec_ok, dec_err = self:_decodeAndStashItem(
                    book_id, slot, item, cached.bytes, cached.meta, gen, opts, prof.offload_plan
                )
                if not dec_ok then
                    local fb_triggered = self:_tryTranscodeFallback(
                        book_id, slot, item, cached.bypass_low_bw ~= false, dec_err, seq, slot_idx, opts, rkey
                    )
                    if not fb_triggered then
                        self:_setSlotError(dec_err or "decode_failed")
                        return false
                    end
                end
            else
                self:_fetchAndDecodeSlotItem(book_id, slot, item, seq, slot_idx, opts, prof)
            end
        end
    end

    if self:_isSlotFullyDecoded(book_id, slot, gen) then
        self:_onSlotReady(slot, opts)
    end
    return true
end

function Methods:reloadCurrentPage(opts)
    local slot = self:getCurrentSlot()
    if not slot then
        return self:loadManifest({ after_reconnect = opts and opts.after_reconnect })
    end
    local book_id = self:getBookId()
    local gen = self:getRenderProfileGen()
    for i = 1, #slot.items do
        local item = slot.items[i]
        local prof = self:_buildRenderProfile(slot, "interactive", item.page, item)
        self:_deleteRawCacheEntry(book_id, item.page, prof.raw_cache_key)
        self:_deleteRawCacheEntry(book_id, item.page)
        local sk = RenderSlots.slotItemCacheKey(slot, item)
        self:_freeStashEntry(self:_makeStashKey(book_id, sk, gen))
    end
    return self:loadCurrentSlot({
        skip_swipe = true,
        after_reconnect = opts and opts.after_reconnect,
    })
end

function Methods:retryCurrentSlotWithReconnect()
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

function Methods:onSettingsChanged(opts)
    local cur_slot = self:getCurrentSlot()
    local anchor_page = cur_slot and cur_slot.progress_page or 1
    local rotated = false
    if type(self._applyScreenRotation) == "function" then
        rotated = self:_applyScreenRotation() == true
    end
    local new_gen = self:getRenderProfileGen()
    if rotated then
        self:_clearDecodedStash()
        self._last_render_gen = new_gen
    elseif new_gen ~= self._last_render_gen then
        self:_purgeStaleDecodedGen(new_gen)
    end
    local eff = self:getEffectiveSettings()
    if eff.keep_wifi_alive == false then
        self:_stopWifiKeepalive(false)
    else
        self:_startWifiKeepalive()
    end
    if rotated or not opts or opts.rebuild_slots ~= false then
        self:rebuildSlots(anchor_page, false)
    end
    if self.chrome and type(self.chrome.syncFromReader) == "function" then
        self.chrome:syncFromReader()
    end
    self:loadCurrentSlot({ skip_swipe = true })
end

-- ----------------------------------------------------------------------------
-- Atomic Outbox-First Progress Sync (10s scheduleIn/unschedule, NO debounce!)
-- ----------------------------------------------------------------------------

function Methods:_markProgressDirty(page_num, completed)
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

-- Use scheduleIn/unschedule — NEVER call UIManager:debounce.
function Methods:_scheduleProgressSave()
    local ui = IO.getUIManager(self.ui_manager)
    if type(ui) ~= "table" or type(ui.scheduleIn) ~= "function" then
        return
    end
    if self._progress_timer_scheduled and type(ui.unschedule) == "function" then
        ui:unschedule(self._progress_timer_fn)
    end
    self._progress_timer_scheduled = true
    ui:scheduleIn(self.progress_debounce_sec, self._progress_timer_fn)
end

function Methods:_cancelProgressTimer()
    if not self._progress_timer_scheduled then
        return
    end
    self._progress_timer_scheduled = false
    local ui = IO.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.unschedule) == "function" then
        ui:unschedule(self._progress_timer_fn)
    end
end

function Methods:flushProgressNow(opts)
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

    -- Step 1: True atomic write into persistent progress outbox FIRST.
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

-- ----------------------------------------------------------------------------
-- 423 Encrypted Archive Unlock & Admin Set-Cover
-- ----------------------------------------------------------------------------

function Methods:_handleArchiveLocked(meta, err)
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

function Methods:unlockArchive(password, cb)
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
            self:loadManifest({ start_page = RenderSlots.extractBookResumePage(self.book) })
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

function Methods:setCurrentPageAsCover(cb)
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
        local mime, ext = IO.detectMimeFromBytes(bytes, item.media_type)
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
            { lane = "interactive", bypass_low_bw = true }, function(ok, bytes, _meta, err)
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
-- Mixin Attachment Entry Point
-- ============================================================================

--- Attach all session I/O, caching, prefetch, keepalive, progress & cover methods
-- directly onto `MangaReader`, binding `deps` without extra closure wrapping.
function ReaderSessionIO.attach(MangaReader, deps)
    assert(type(MangaReader) == "table", "ReaderSessionIO.attach requires MangaReader class table")
    local d = type(deps) == "table" and deps or {}
    MangaReader._session_io_deps = {
        StreamReader = d.StreamReader,
        RenderSlots = d.RenderSlots or RenderSlots,
        Storage = d.Storage or Storage,
        Theme = d.Theme or Theme,
        H = d.H,
    }
    for name, fn in pairs(Methods) do
        MangaReader[name] = fn
    end
    return MangaReader
end

return ReaderSessionIO
