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

Long-lived streaming comic reader facade (`StreamReader` / `MangaReader`):
- Preserves locked AT-04 / AT-05 threshold literals and 100% backward-compatible
  re-exports of pure functions from `reader/render_slots.lua`.
- Mixes two-layer caching, prefetch, Wi-Fi keepalive/reconnect, screensaver
  cover sync, manifest/lazy-probe pipeline, 10s atomic progress outbox, 423
  unlock, and admin set-cover from `reader/reader_session_io.lua`.
- Owns `MangaReader` main lifecycle, slot navigation, quadrant zoom, in-place
  flashless `switchVolume`, input/hardware-key dispatch, zero-composite direct
  side-by-side dual-page `paintTo` (including loading/reconnect/error panels),
  and strict teardown (closing `quadrant_zoom` before freeing parent buffers).
--]]--

-- INVARIANT(§1.1, §1.3, §1.5, §1.6)

local Theme = require("ui.theme")
local Storage = require("storage")
local RenderSlots = require("reader.render_slots")
local ReaderSessionIO = require("reader.reader_session_io")
local RemoteControl = Theme.safeRequire("remote_control")

local gettext_mod = Theme.safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local StreamReader = {}

-- Locked by docs/DECISIONS.md (AT-04, AT-05): RAM-only prefetch budgets, tiering & spread/tall-strip ratios.
StreamReader.RAW_CACHE_MB_ULTRA_LOW_RAM = 3
StreamReader.RAW_CACHE_MB_LOW_RAM = 8
StreamReader.RAW_CACHE_MB_HIGH_RAM = 24
StreamReader.ULTRA_LOW_RAM_TIER_THRESHOLD_MB = 384
StreamReader.RAM_TIER_THRESHOLD_MB = 768
StreamReader.SPREAD_ASPECT_THRESHOLD = 1.15
StreamReader.SPREAD_MAX_ASPECT = 2.1
StreamReader.TALL_STRIP_STEP_RATIO = 0.85

local DEFAULT_PROGRESS_DEBOUNCE_SEC = 10

-- 100% backward-compatible re-exports from reader/render_slots.lua.
StreamReader.DEFAULT_SETTINGS = RenderSlots.DEFAULT_SETTINGS
StreamReader.isRtl = RenderSlots.isRtl
StreamReader.findSlotForPage = RenderSlots.findSlotForPage
StreamReader.resolveTapAction = RenderSlots.resolveTapAction
StreamReader.getTapZoneRects = RenderSlots.getTapZoneRects

function StreamReader.detectRamTier(meminfo_content_or_ram_mb, opts)
    local merged = {
        ultra_low_ram_tier_threshold_mb = StreamReader.ULTRA_LOW_RAM_TIER_THRESHOLD_MB,
        ram_tier_threshold_mb = StreamReader.RAM_TIER_THRESHOLD_MB,
        raw_cache_mb_ultra_low_ram = StreamReader.RAW_CACHE_MB_ULTRA_LOW_RAM,
        raw_cache_mb_low_ram = StreamReader.RAW_CACHE_MB_LOW_RAM,
        raw_cache_mb_high_ram = StreamReader.RAW_CACHE_MB_HIGH_RAM,
    }
    if type(opts) == "table" then
        for k, v in pairs(opts) do
            merged[k] = v
        end
    end
    return RenderSlots.detectRamTier(meminfo_content_or_ram_mb, merged)
end

function StreamReader.buildRenderSlots(pages, settings, screen_metrics)
    return RenderSlots.buildRenderSlots(pages, settings, screen_metrics, {
        spread_aspect_threshold = StreamReader.SPREAD_ASPECT_THRESHOLD,
        spread_max_aspect = StreamReader.SPREAD_MAX_ASPECT,
        tall_strip_step_ratio = StreamReader.TALL_STRIP_STEP_RATIO,
    })
end

-- ============================================================================
-- Helper Namespace (keeps module upvalue count tiny)
-- ============================================================================

local H = {}

H.clamp = RenderSlots.clamp
H.mergeDefaults = RenderSlots.mergeDefaults
H.extractBookId = RenderSlots.extractBookId
H.extractSeriesId = RenderSlots.extractSeriesId
H.extractBookTitle = RenderSlots.extractBookTitle
H.extractSeriesTitle = RenderSlots.extractSeriesTitle
H.extractBookResumePage = RenderSlots.extractBookResumePage
H.slotItemCacheKey = RenderSlots.slotItemCacheKey

function H.safeInvoke(obj, method_name, ...)
    local fn = Theme.getMethod(obj, method_name)
    if not fn then
        return false, nil
    end
    return pcall(fn, obj, ...)
end

function H.getDevice(explicit_device)
    if type(explicit_device) ~= "nil" then
        return explicit_device
    end
    return Theme.safeRequire("device")
end

function H.getUIManager(explicit_ui)
    if type(explicit_ui) ~= "nil" then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
end

-- Device:has*() MUST be invoked with colon + parentheses.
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

-- ============================================================================
-- Long-Lived MangaReader Class (Zero-Flash Volume Switch & Cache Hygiene)
-- ============================================================================

local MangaReader = Theme.BaseWidget:extend{
    covers_fullscreen = true,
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
    on_epub_handoff = nil,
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
    self._lazy_probe_refetched = {}
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil
    self._error_panel_focus_idx = 1
    self._transcode_fallback_pages = {}
    self._wifi_keepalive = nil
    self._wifi_keepalive_active = false
    self._screensaver_synced_book_id = nil
    self._orig_rotation_mode = nil
    self._orig_rotation_captured = false
    self._applied_rotation_mode = nil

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
    self:_captureOrigRotationMode()
    self:_applyScreenRotation()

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
    self:_bindRemoteControl()
    self:_initChrome()
    self:_startWifiKeepalive()
    self:_syncScreensaverCover()
end

function MangaReader:_isRemoteControlEnabled()
    if type(self.remote_control_enabled) == "boolean" then
        return self.remote_control_enabled
    end
    if self.storage and type(self.storage.loadConfig) == "function" then
        local ok, cfg = pcall(self.storage.loadConfig, self.storage_opts)
        if ok and type(cfg) == "table" and type(cfg.plugin) == "table" then
            return cfg.plugin.remote_control_enabled == true
        end
    end
    return false
end

function MangaReader:_bindRemoteControl()
    if type(RemoteControl) ~= "table" or type(RemoteControl.bindView) ~= "function" then
        return
    end
    local function hasOpenTransition(reader)
        return reader.chrome ~= nil
            and type(reader.chrome.active_transition_dialog) == "table"
            and not reader.chrome.active_transition_dialog._closed
    end
    local function stepTurn(reader, is_next)
        if not reader.manifest or type(reader.slots) ~= "table" or #reader.slots == 0
            or hasOpenTransition(reader) then
            return false
        end
        local prev_bid = reader:getBookId()
        local at_boundary, ok
        if is_next then
            at_boundary = reader.current_slot_index >= #reader.slots
            ok = reader:nextSlot()
        else
            at_boundary = reader.current_slot_index <= 1
            ok = reader:prevSlot()
        end
        if at_boundary or ok == false or reader:getBookId() ~= prev_bid or hasOpenTransition(reader) then
            return false
        end
        return true
    end
    RemoteControl.bindView(self, {
        is_enabled = function(reader)
            return reader:_isRemoteControlEnabled()
        end,
        on_before_turn = function(reader)
            if reader._zoom_active then
                reader:exitZoomMode()
            end
        end,
        on_next = function(reader)
            return stepTurn(reader, true)
        end,
        on_prev = function(reader)
            return stepTurn(reader, false)
        end,
        on_goto_view = function(idx, reader)
            reader:goToSlot(idx)
        end,
        on_goto_page = function(page, reader)
            reader:goToPage(page)
        end,
        on_full_refresh = function(reader)
            local gov = reader.swipe_governor or reader.governor
            if type(gov) == "table" then
                if type(gov.onFullRefresh) == "function" then
                    pcall(gov.onFullRefresh, gov)
                elseif type(gov.resetGhosting) == "function" then
                    pcall(gov.resetGhosting, gov)
                elseif type(gov.reset) == "function" then
                    pcall(gov.reset, gov)
                end
            end
        end,
        on_set_rotation = function(mode, reader)
            reader._applied_rotation_mode = mode
            local m = reader:getScreenMetrics()
            reader.dimen = Theme.newGeom(0, 0, m.w, m.h)
            local cur_slot = reader:getCurrentSlot()
            local anchor_page = cur_slot and cur_slot.progress_page or 1
            reader:_clearDecodedStash()
            if type(reader.rebuildSlots) == "function" and type(reader.manifest) == "table" then
                reader:rebuildSlots(anchor_page, false)
            end
            if reader.chrome and type(reader.chrome.syncFromReader) == "function" then
                reader.chrome:syncFromReader()
            end
            if type(reader.loadCurrentSlot) == "function" and #reader.slots > 0 then
                reader:loadCurrentSlot({ skip_swipe = true })
            end
            reader:_markDirty("full")
        end,
    })
end

-- Q3A: Night mode toggle repaints full screen on nextTick without clearing decoded_stash or swallowing the event.
function MangaReader:_scheduleNightModeRepaint()
    if self._closed then
        return nil
    end
    local this = self
    local function repaint()
        if not this._closed then
            this:_markDirty("full")
        end
    end
    local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.nextTick) == "function" then
        ui:nextTick(repaint)
    else
        repaint()
    end
    return nil
end

function MangaReader:onToggleNightMode()
    return self:_scheduleNightModeRepaint()
end

function MangaReader:onSetNightMode()
    return self:_scheduleNightModeRepaint()
end

function MangaReader:_getScreen()
    if self.screen ~= nil then
        return self.screen
    end
    local dev = H.getDevice(self.device)
    return (type(dev) == "table" and dev.screen) or nil
end

function MangaReader:_captureOrigRotationMode()
    if self._orig_rotation_captured then
        return self._orig_rotation_mode
    end
    local ok, mode = H.safeInvoke(self:_getScreen(), "getRotationMode")
    if ok and mode ~= nil then
        self._orig_rotation_mode = mode
        self._orig_rotation_captured = true
        self._applied_rotation_mode = mode
    end
    return self._orig_rotation_mode
end

function MangaReader:_applyScreenRotation(eff)
    local scr = self:_getScreen()
    local set_fn = Theme.getMethod(scr, "setRotationMode")
    if not set_fn then
        return false
    end
    self:_captureOrigRotationMode()
    local target = RenderSlots.resolveRotationTarget(eff or self:getEffectiveSettings(), scr, self._orig_rotation_mode)
    if target == nil then
        return false
    end
    local ok_g, cur = H.safeInvoke(scr, "getRotationMode")
    if ok_g and cur == target and self._applied_rotation_mode == target then
        return false
    end
    if not pcall(set_fn, scr, target) then
        return false
    end
    self._applied_rotation_mode = target
    local m = self:getScreenMetrics()
    self.dimen = Theme.newGeom(0, 0, m.w, m.h)
    return true
end

function MangaReader:_restoreOrigRotationMode()
    if not self._orig_rotation_captured or self._orig_rotation_mode == nil then
        return false
    end
    local scr = self:_getScreen()
    local ok_set = H.safeInvoke(scr, "setRotationMode", self._orig_rotation_mode)
    if ok_set then
        self._applied_rotation_mode = self._orig_rotation_mode
        local m = self:getScreenMetrics()
        self.dimen = Theme.newGeom(0, 0, m.w, m.h)
    end
    return ok_set
end

function MangaReader:open(opts)
    self:_applyScreenRotation()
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
    if self.ram_tier and self.ram_tier.is_ultra_low_ram == true then
        self:_evictNonCurrentDecodedStash()
    end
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

    if not self.manifest or type(self.slots) ~= "table" or #self.slots == 0 then
        return false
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

    if not self.manifest or type(self.slots) ~= "table" or #self.slots == 0 then
        return false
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

    -- 3. Close quadrant zoom FIRST, then explicitly :free() every decoded Blitbuffer.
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
    self._lazy_probe_refetched = {}
    self._error_panel_buttons = nil
    self._error_panel_dimen = nil
    self._pending_progress_page = nil
    self._pending_progress_completed = false
    self._progress_dirty = false
    self._screensaver_synced_book_id = nil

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

-- Explicitly free cached upscaled quadrant-zoom Blitbuffer on every change/exit.
function MangaReader:_releaseZoomScaledBuffer()
    if type(self._zoom_scaled_bb) ~= "nil" then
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
    if not entry or type(entry.bb) == "nil" or entry.bb == false then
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
    local metrics = self:getScreenMetrics()
    local want_color = H.isColorScreen(self.device) and (eff.grayscale_mode ~= true)
    local gen = self:getRenderProfileGen()
    local stash_entry = self:_getDecodedStash(book_id, H.slotItemCacheKey(slot, item), gen)
    local stash_meta = (stash_entry and type(stash_entry.meta) == "table") and stash_entry.meta or {}
    local decode_opts = self:_buildDecodeOpts(slot, item, stash_meta)
    local rotate_deg = stash_meta.rotate_deg
    if rotate_deg == nil then
        rotate_deg = decode_opts.rotate_deg or 0
    end
    local source_meta = {
        half_rect = stash_meta.half_rect or decode_opts.half_rect,
        strip_crop_rect = stash_meta.strip_crop_rect or decode_opts.crop_rect,
        orig_crop_rect = stash_meta.orig_crop_rect,
        crop_rect = stash_meta.crop_rect,
        auto_crop_rect = stash_meta.auto_crop_rect,
        orig_w = stash_meta.orig_w,
        orig_h = stash_meta.orig_h,
        used_lowmem = stash_meta.used_lowmem,
        rotate_deg = rotate_deg,
    }

    local function applyRawBytes(raw_bytes)
        local orig_w, orig_h = 0, 0
        if self.image_pipeline and type(self.image_pipeline.probeDimensions) == "function" then
            local pok, pw, ph = pcall(self.image_pipeline.probeDimensions, raw_bytes)
            if pok and type(pw) == "number" and type(ph) == "number" and pw > 0 and ph > 0 then
                orig_w, orig_h = pw, ph
            end
        end
        if orig_w <= 0 or orig_h <= 0 then
            orig_w = tonumber(stash_meta.orig_w) or tonumber(item.width) or 0
            orig_h = tonumber(stash_meta.orig_h) or tonumber(item.height) or 0
        end
        self:_releaseZoomScaledBuffer()
        self.quadrant_zoom:upgradeToRaw(raw_bytes, orig_w, orig_h, {
            max_w = metrics.w,
            max_h = metrics.h,
            levels = decode_opts.levels,
            rotate_deg = rotate_deg,
            source_meta = source_meta,
            is_high_ram = self.ram_tier.is_high_ram,
            is_ultra_low_ram = self.ram_tier.is_ultra_low_ram == true,
            ram_tier = self.ram_tier.tier,
            lowmem_output_bytes = self.ram_tier.lowmem_output_bytes,
            lowmem_work_max_bytes = self.ram_tier.lowmem_work_max_bytes,
            want_color = want_color,
            device = self.device,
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
    -- Free cached upscaled zoom buffer before releasing viewport/HD handles.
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

MangaReader.exitZoomMode = MangaReader.exitQuadrantZoom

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
    -- Cancel any pending swipe strip timer / MTK fast waveform lock & 5s tap guide timer before sleep.
    if self.swipe_governor and type(self.swipe_governor.cancelPendingSwipe) == "function" then
        pcall(self.swipe_governor.cancelPendingSwipe, self.swipe_governor)
    end
    if self.chrome and type(self.chrome.isTapZoneGuideVisible) == "function"
        and self.chrome:isTapZoneGuideVisible() then
        pcall(self.chrome.hideTapZoneGuide, self.chrome)
    end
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

MangaReader._markDirty = MangaReader._setDirty

function MangaReader:_blitCentered(target_bb, src_bb, box_x, box_y, box_w, box_h, align_h, src_align_h, src_align_v)
    local blit_fn = Theme.getMethod(target_bb, "blitFrom")
    if not blit_fn or type(src_bb) == "nil" or src_bb == false then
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
    if type(qbb) == "nil" or qbb == false then
        return nil
    end
    if type(qbb) == "table" and type(qbb.scale) == "function" then
        local ok_sc, scaled = pcall(qbb.scale, qbb, target_w, target_h)
        if ok_sc and type(scaled) ~= "nil" and scaled ~= false then
            return scaled
        end
    end
    if self.image_pipeline and type(self.image_pipeline.scaleBlitbufferCopy) == "function" then
        local has_backing = (type(qbb) == "cdata") or (type(qbb) == "table" and type(qbb.data) ~= "nil")
        if has_backing then
            local ok_sc, scaled = pcall(self.image_pipeline.scaleBlitbufferCopy, qbb, target_w, target_h)
            if ok_sc and type(scaled) ~= "nil" and scaled ~= false then
                return scaled
            end
        end
    end
    local scale_fn = Theme.getMethod(qbb, "scale")
    if scale_fn then
        local ok_sc, scaled = pcall(scale_fn, qbb, target_w, target_h)
        if ok_sc and type(scaled) ~= "nil" and scaled ~= false then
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
    if not ok_q or type(qbb) == "nil" or qbb == false then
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
        if type(self._zoom_scaled_bb) ~= "nil" and self._zoom_scaled_src == qbb
            and self._zoom_scaled_key == cache_key then
            draw_bb = self._zoom_scaled_bb
        else
            -- Explicitly free stale scaled zoom Blitbuffer before allocating replacement.
            self:_releaseZoomScaledBuffer()
            local scaled_bb = self:_scaleZoomBlitbuffer(qbb, target_w, target_h)
            if type(scaled_bb) ~= "nil" and scaled_bb ~= false and scaled_bb ~= qbb then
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
    if placed then
        Theme.applyMediaInvertCompensation(bb, placed, self:_getScreen())
    end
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
    local ChromeMod = Theme.safeRequire("reader.reader_chrome")
    if type(ChromeMod) == "table" and type(ChromeMod.paintSlotStatusOverlay) == "function" then
        ChromeMod.paintSlotStatusOverlay(self, bb, ox, oy, sw, sh, slot)
    end
end

function MangaReader:paintTo(bb, x, y)
    local metrics = self:getScreenMetrics()
    local ox = math.floor(x or 0)
    local oy = math.floor(y or 0)
    local sw = metrics.w
    local sh = metrics.h
    self.dimen = Theme.newGeom(ox, oy, sw, sh)

    local eff = self:getEffectiveSettings()
    local screen = self:_getScreen()
    local bg = Theme.readerCanvasBg(screen, eff.invert_colors == true)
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

        if type(bb1) ~= "nil" or type(bb2) ~= "nil" then
            local is_rtl = StreamReader.isRtl(eff)
            local left_bb = is_rtl and bb2 or bb1
            local right_bb = is_rtl and bb1 or bb2
            local left_page = is_rtl and (item2 and item2.page) or (item1 and item1.page)
            local right_page = is_rtl and (item1 and item1.page) or (item2 and item2.page)

            local half_w = math.floor(sw / 2)
            local left_rect = (type(left_bb) ~= "nil")
                and self:_blitCentered(bb, left_bb, ox, oy, half_w, sh, "right") or nil
            if left_rect then
                Theme.applyMediaInvertCompensation(bb, left_rect, screen)
            end
            local right_rect = (type(right_bb) ~= "nil")
                and self:_blitCentered(bb, right_bb, ox + half_w, oy, sw - half_w, sh, "left") or nil
            if right_rect then
                Theme.applyMediaInvertCompensation(bb, right_rect, screen)
            end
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
        if entry and type(entry.bb) ~= "nil" and entry.bb ~= false then
            local zoom_start = eff.zoom_start or eff.zoom_start_position or "auto"
            local src_align_h = zoom_start
            if zoom_start == "auto" then
                src_align_h = StreamReader.isRtl(eff) and "right" or "left"
            end
            local src_align_v = (zoom_start == "center") and "center" or "top"
            local placed = self:_blitCentered(bb, entry.bb, ox, oy, sw, sh, "center", src_align_h, src_align_v)
            if placed then
                Theme.applyMediaInvertCompensation(bb, placed, screen)
            end
            self._last_paint_layout = {
                kind = slot.kind,
                page = item.page,
                rect = placed,
                composite_allocated = false,
            }
            rendered_any = (placed ~= nil)
        end
    end

    local status_overlay_needed = (not rendered_any)
        or (self._slot_load_state == "error")
        or (self._slot_load_state == "reconnecting")
    if status_overlay_needed then
        local prev_layout = rendered_any and self._last_paint_layout or nil
        self:_paintSlotStatusOverlay(bb, ox, oy, sw, sh, slot)
        if prev_layout and type(self._last_paint_layout) == "table" then
            self._last_paint_layout.underlay = prev_layout
        end
    else
        self._error_panel_buttons = nil
        self._error_panel_dimen = nil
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
-- Lifecycle Teardown (100% Blitbuffer Free Guarantee)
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

    -- 3. Close quadrant_zoom BEFORE freeing decoded_stash parent Blitbuffers.
    self:_clearDecodedStash()
    self:_clearRawCache()

    -- 4. Clean up chrome overlays & timers.
    if self.chrome and type(self.chrome.onCloseWidget) == "function" then
        pcall(self.chrome.onCloseWidget, self.chrome)
    end

    -- 5. Unconditionally restore host KOReader screen rotation mode on exit.
    self:_restoreOrigRotationMode()
end

-- Attach two-layer cache, prefetch, keepalive, screensaver, manifest, progress & unlock mixin.
ReaderSessionIO.attach(MangaReader, {
    StreamReader = StreamReader,
    RenderSlots = RenderSlots,
    Storage = Storage,
    Theme = Theme,
    H = H,
})

StreamReader.MangaReader = MangaReader

function StreamReader.new(a, b)
    local opts = (a == StreamReader) and b or a
    return MangaReader:new(type(opts) == "table" and opts or {})
end

return StreamReader
