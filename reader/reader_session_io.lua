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
- Foreground Wi-Fi keepalive and pure-LAN `runWhenConnected` auto-reconnect.
- Delegates progress debounce/atomic outbox, screensaver cover sync, 423
  archive unlock, admin set-cover & error redaction to
  `reader/reader_progress_and_covers.lua` inside `ReaderSessionIO.attach`.
--]]--

-- INVARIANT(§1.1, §1.3, §1.4, §1.5, §1.6)

local Theme = require("ui.theme")
local Storage = require("storage")
local RenderSlots = require("reader.render_slots")
local OffloadClient = require("reader.offload_client")
local ReaderProgressAndCovers = require("reader.reader_progress_and_covers")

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

IO.sanitizeErrorText = ReaderProgressAndCovers.sanitizeErrorText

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
    local stored_meta = type(meta) == "table" and meta or {}
    if stored_meta.offload_applied == nil then
        local is_offload_key = (type(key_or_plan) == "table" and key_or_plan.enabled == true)
            or (type(key) == "string" and key:find(":eink:", 1, true) ~= nil)
        if is_offload_key and stored_meta.offload_fallback ~= true then
            local copied = {}
            for k, v in pairs(stored_meta) do
                copied[k] = v
            end
            copied.offload_applied = true
            stored_meta = copied
        end
    end
    self.raw_cache[key] = {
        key = key,
        book_id = tostring(book_id),
        page = tonumber(page_num) or 0,
        bytes = bytes,
        size = size,
        meta = stored_meta,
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
    self.dithered = false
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

function Methods:_isCurrentBookLocal()
    if not self.page_source then
        return false
    end
    if type(self.page_source.hasLocalBook) == "function" then
        local ok_hb, has_b = pcall(self.page_source.hasLocalBook, self.page_source, self:getBookId())
        if ok_hb and has_b == true then
            return true
        end
        return self.page_source.fallback_remote == nil
    end
    if type(self.page_source.isLocal) == "function" then
        local ok_loc, is_loc = pcall(self.page_source.isLocal, self.page_source)
        return ok_loc and is_loc == true
    end
    return false
end

function Methods:_isPageLocal(book_id, page_num)
    if not self.page_source then
        return false
    end
    if type(self.page_source.hasLocalPage) == "function" then
        local ok_hp, has_p = pcall(self.page_source.hasLocalPage, self.page_source, book_id, page_num)
        if ok_hp and has_p == true then
            return true
        end
        return self.page_source.fallback_remote == nil
    end
    if type(self.page_source.isLocal) == "function" then
        local ok_loc, is_loc = pcall(self.page_source.isLocal, self.page_source)
        return ok_loc and is_loc == true
    end
    return false
end

function Methods:_isServerLoopback()
    if self.page_source and type(self.page_source.isLocal) == "function"
        and self.page_source.fallback_remote == nil then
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

    if not options.after_reconnect and not self:_isCurrentBookLocal() and self:_isNetworkDisconnected() then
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
    if not slot or not item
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
    local spread_min = (type(sr) == "table" and tonumber(sr.SPREAD_ASPECT_THRESHOLD)) or 1.15
    if (pw / ph) >= spread_min then
        slot.is_wide = true
    end
    local needs_rebuild = RenderSlots.shouldRebuildAfterLazyProbe(slot, pw, ph, eff, metrics, {
        spread_aspect_threshold = spread_min,
        spread_max_aspect = type(sr) == "table" and sr.SPREAD_MAX_ASPECT or nil,
        tall_strip_step_ratio = type(sr) == "table" and sr.TALL_STRIP_STEP_RATIO or nil,
    })

    local bid = book_id or self:getBookId()
    local cur_gen = self:getRenderProfileGen()
    if needs_rebuild then
        local old_items = type(slot.items) == "table" and slot.items or { item }
        local old_raw_keys = {}
        for i = 1, #old_items do
            local old_it = old_items[i]
            local old_sk = RenderSlots.slotItemCacheKey(slot, old_it)
            self:_freeStashEntry(self:_makeStashKey(bid, old_sk, cur_gen))
            if old_it.page ~= nil then
                if old_it == item and rkey then
                    old_raw_keys[i] = rkey
                else
                    local old_prof = self:_buildRenderProfile(slot, "interactive", old_it.page, old_it)
                    old_raw_keys[i] = old_prof and old_prof.raw_cache_key or nil
                end
            end
        end
        local anchor_page = item.page
        if slot.kind == "dual" and type(slot.items) == "table" and #slot.items > 0 then
            local anchor_item = (self._last_nav_dir == -1)
                and slot.items[#slot.items] or slot.items[1]
            if anchor_item and anchor_item.page then
                anchor_page = anchor_item.page
            end
        end
        local prefer_second = (self._last_nav_dir == -1)
        self:rebuildSlots(anchor_page, prefer_second)
        for i = 1, #old_items do
            local old_it = old_items[i]
            local old_rkey = old_raw_keys[i]
            if old_rkey and old_it.page ~= nil then
                local target_idx = self.page_to_slot and self.page_to_slot[old_it.page] or nil
                local target_slot = target_idx and self.slots[target_idx] or nil
                local target_item = nil
                if target_slot and type(target_slot.items) == "table" then
                    for j = 1, #target_slot.items do
                        if target_slot.items[j].page == old_it.page then
                            target_item = target_slot.items[j]
                            break
                        end
                    end
                end
                local new_prof = target_slot
                    and self:_buildRenderProfile(target_slot, "interactive", old_it.page, target_item)
                    or nil
                if not new_prof or new_prof.raw_cache_key ~= old_rkey then
                    self:_deleteRawCacheEntry(bid, old_it.page, old_rkey)
                end
            end
        end
        return true
    end

    -- R3: Cold wide page under rotate_wide_pages (or changed offload geometry): invalidate stale
    -- unrotated raw_cache & decoded_stash and trigger one clean oriented refetch without looping.
    local next_prof = self:_buildRenderProfile(slot, "interactive", item.page, item)
    if next_prof and next_prof.raw_cache_key and rkey and next_prof.raw_cache_key ~= rkey then
        self._lazy_probe_refetched = self._lazy_probe_refetched or {}
        local refetch_key = tostring(bid) .. ":" .. tostring(item.page) .. ":" .. tostring(next_prof.raw_cache_key)
        if not self._lazy_probe_refetched[refetch_key] then
            self._lazy_probe_refetched[refetch_key] = true
            local sk = RenderSlots.slotItemCacheKey(slot, item)
            self:_freeStashEntry(self:_makeStashKey(bid, sk, cur_gen))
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

    -- R2: Sync page 1 as lockscreen cover; when user invert_colors is on or server offloaded the frame,
    -- never write current-page bytes (trigger clean positive full-book cover thumbnail instead).
    local offload_active = (type(offload_plan) == "table" and offload_plan.enabled == true)
        or (type(meta) == "table" and meta.offload_applied == true)
    if item.page == 1 then
        local eff_cov = self:getEffectiveSettings()
        if eff_cov.invert_colors == true or offload_active then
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
                self:_syncScreensaverCover({ bytes = bytes, meta = meta })
            end
        end
    end

    -- opdsforcomic 0.1.5 optimization: pre-stash sibling half only when offload is off (offloaded bytes are already sliced).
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

    -- Sync widget hardware-dither flag strictly exclusive with server-side 16-level dither.
    local want_hw_dither = (type(self._syncSlotDitherState) == "function")
        and self:_syncSlotDitherState(slot, book_id, gen) or false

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
                refresh_dither = want_hw_dither,
                swipe_mode = eff_swipe,
                swipe_animation = eff_swipe,
                direction = sweep_dir,
                screen_w = metrics.w,
                screen_h = metrics.h,
            })
        else
            self:_setDirty(refresh_mode, want_hw_dither)
        end
    else
        self:_setDirty(refresh_mode, want_hw_dither)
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
            if not self:_getRawCache(book_id, item.page, prof.raw_cache_key)
                and not self:_isPageLocal(book_id, item.page) then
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
    ReaderProgressAndCovers.attach(MangaReader, IO)
    return MangaReader
end

return ReaderSessionIO
