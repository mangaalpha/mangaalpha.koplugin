--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Three-layer orthogonal reader settings evaluator (series > device > global > defaults),
strict hardware-preference device isolation, and 250ms debounced koreader.* cloud sync
with legacy-server HTTP 400 silent degradation (UD-01, UD-06).
--]]--

-- INVARIANT(§1.4, §1.6)

local ApiClient = require("api_client")
local Storage = require("storage")
local OffloadClient = require("reader.offload_client")

local ReaderSettings = {}
ReaderSettings.__index = ReaderSettings

local SYNC_DEBOUNCE_SEC = 0.25

-- Strict hardware-specific keys: ONLY read/written under cfg.devices[device_id].device_prefs.
ReaderSettings.DEVICE_ONLY_KEYS = {
    grid_density = true,
    text_scale = true,
    shelf_full_refresh_every = true,
    auto_full_refresh_pages = true,
    default_layout_mode = true,
    refresh_policy = true,
    swipe_mode = true,
    exit_to_native = true,
    server_offload = true,
    theme_mode = true,
    icon_label_mode = true,
    language = true,
    lockscreen_manga_cover = true,
    keep_wifi_alive = true,
    auto_delete_read_offline = true,
}

-- Complete reader/filter/device defaults (1:1 aligned with Android e-ink edition, no continuous webtoon).
ReaderSettings.DEFAULTS = {
    -- Tab 0: Reading mode & layout
    reading_mode = "default_rtl",
    rotation_mode = "follow",
    scale_type = "fit_screen",
    zoom_start = "auto",
    landscape_auto_zoom_wide = false,
    tap_pan_wide_first = true,
    auto_crop = true,
    split_wide_pages = false,
    reverse_split_order = false,
    rotate_wide_pages = false,
    rotate_wide_180 = false,
    dual_page_mode = "landscape_auto",
    cover_first = true,
    tap_zone_scheme = "default_lr",
    tap_zone_invert = "none",

    -- Tab 1: General & refresh
    show_page_number = false,
    always_show_chapter_transition = true,
    show_tap_guide = false,
    invert_hw_keys = false,
    refresh_policy = "every_1",
    swipe_mode = "off",
    panel_zoom_enabled = true,
    panel_zoom_autorotate = true,

    -- Tab 2: Color & levels filter
    level_enabled = false,
    level_black = 12,
    level_white = 88,
    level_center = 46,
    invert_colors = false,
    grayscale_mode = false,

    -- Device/display hardware defaults
    grid_density = "standard",
    text_scale = 1.0,
    shelf_full_refresh_every = 5,
    auto_full_refresh_pages = 5,
    default_layout_mode = "single",
    exit_to_native = true,
    theme_mode = "follow_host",
    icon_label_mode = "icon_text",
    language = "auto",
    server_offload = {
        mode = "auto",
        anti_moire = "auto",
        dither = "floyd16",
        sharpen = "standard",
        anti_rainbow = false,
        custom = {},
    },
    lockscreen_manga_cover = true,
    keep_wifi_alive = true,
    auto_delete_read_offline = false,
}

-- Enum whitelists (notably excludes continuous webtoon scrolling per UD-05).
local VALID_ENUMS = {
    reading_mode = {
        default_rtl = true,
        ltr = true,
        rtl = true,
        vertical_paged = true,
    },
    rotation_mode = {
        follow = true,
        portrait = true,
        landscape = true,
        portrait_inverted = true,
    },
    scale_type = {
        fit_screen = true,
        fit_width = true,
        fit_height = true,
        smart_fit = true,
        original = true,
    },
    zoom_start = {
        auto = true,
        left = true,
        right = true,
        center = true,
    },
    dual_page_mode = {
        off = true,
        landscape_auto = true,
        always = true,
    },
    tap_zone_scheme = {
        default_lr = true,
        kindle = true,
        l_shape = true,
        edge = true,
        off = true,
    },
    tap_zone_invert = {
        none = true,
        horizontal = true,
        vertical = true,
        both = true,
    },
    refresh_policy = {
        smart_ghosting = true,
        every_1 = true,
        every_3 = true,
        every_5 = true,
        every_10 = true,
        follow_koreader = true,
    },
    swipe_mode = {
        off = true,
        fast = true,
        standard = true,
        slow = true,
    },
    theme_mode = {
        follow_host = true,
        light = true,
        dark = true,
    },
    icon_label_mode = {
        icon_text = true,
        icon_only = true,
    },
    language = {
        auto = true,
        zh_CN = true,
        en = true,
    },
}

-- Keys that affect decoded/rendered image geometry or pixel LUTs (bump render_profile_gen).
local VISUAL_KEYS = {
    reading_mode = true,
    rotation_mode = true,
    scale_type = true,
    zoom_start = true,
    landscape_auto_zoom_wide = true,
    auto_crop = true,
    split_wide_pages = true,
    reverse_split_order = true,
    rotate_wide_pages = true,
    rotate_wide_180 = true,
    dual_page_mode = true,
    cover_first = true,
    level_enabled = true,
    level_black = true,
    level_white = true,
    level_center = true,
    invert_colors = true,
    grayscale_mode = true,
    default_layout_mode = true,
    server_offload = true,
}

local LEVELS_PRESETS = {
    original = {
        level_enabled = false,
        level_black = 0,
        level_white = 100,
        level_center = 50,
    },
    clean_contrast = {
        level_enabled = true,
        level_black = 12,
        level_white = 88,
        level_center = 46,
    },
}

local LEVELS_PRESET_ALIASES = {
    off = "original",
    eink_contrast = "clean_contrast",
}

-- Bidirectional alias normalization between canonical cloud/storage keys and ReaderChrome/StreamReader keys.
local KEY_TO_CANONICAL = {
    levels_enabled = "level_enabled",
    levels_black_point = "level_black",
    levels_white_point = "level_white",
    levels_gamma = "level_center",
    full_refresh_policy = "refresh_policy",
    swipe_animation = "swipe_mode",
    show_tap_zone_guide = "show_tap_guide",
    rotate_wide_reverse = "rotate_wide_180",
    zoom_start_position = "zoom_start",
    screen_rotation = "rotation_mode",
    landscape_zoom_wide = "landscape_auto_zoom_wide",
}

local CANONICAL_TO_ALIASES = {}
for alias_k, canon_k in pairs(KEY_TO_CANONICAL) do
    local list = CANONICAL_TO_ALIASES[canon_k]
    if not list then
        list = {}
        CANONICAL_TO_ALIASES[canon_k] = list
    end
    list[#list + 1] = alias_k
end

local function canonicalizeKeyAndValue(key, value)
    local canon = KEY_TO_CANONICAL[key] or key
    local val = value
    if canon == "reading_mode" and val == "vertical" then
        val = "vertical_paged"
    elseif canon == "rotation_mode" then
        if val == "auto" then
            val = "follow"
        elseif val == "portrait_reversed" then
            val = "portrait_inverted"
        end
    elseif canon == "refresh_policy" then
        if val == "smart" then
            val = "smart_ghosting"
        elseif val == "koreader" then
            val = "follow_koreader"
        end
    end
    return canon, val
end

local function toUiAliasValue(alias_key, canon_val)
    if alias_key == "screen_rotation" then
        if canon_val == "follow" then
            return "auto"
        elseif canon_val == "portrait_inverted" then
            return "portrait_reversed"
        end
    end
    return canon_val
end

-- ============================================================================
-- Internal Helpers
-- ============================================================================

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local dot_name = mod_name:gsub("/", ".")
        local ok_dot, mod_dot = pcall(require, dot_name)
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local function deepCopy(val)
    if type(val) ~= "table" then
        return val
    end
    local out = {}
    for k, v in pairs(val) do
        out[k] = deepCopy(v)
    end
    return out
end

local function valuesEqual(a, b)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    for k, v in pairs(a) do
        if not valuesEqual(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

local function parseMemTotalMb(meminfo_content)
    local raw = meminfo_content
    if type(raw) ~= "string" then
        local fh = io.open("/proc/meminfo", "rb")
        if fh then
            raw = fh:read(4096)
            fh:close()
        end
    end
    if type(raw) ~= "string" then
        return 0
    end
    local kb_str = raw:match("MemTotal:%s*(%d+)%s*[kK][bB]")
    local kb = tonumber(kb_str)
    if not kb or kb <= 0 then
        return 0
    end
    return math.floor(kb / 1024 + 0.5)
end

local function getJsonCodec(api_client, injected_json)
    if type(injected_json) == "table" and injected_json.encode and injected_json.decode then
        return injected_json
    end
    if type(api_client) == "table" and type(api_client.json) == "table"
        and api_client.json.encode and api_client.json.decode then
        return api_client.json
    end
    return ApiClient._builtinJson
end

local function decodeSettingBlob(codec, entry)
    local raw = entry
    if type(entry) == "table" and entry.value ~= nil then
        raw = entry.value
    end
    if type(raw) == "table" then
        return raw
    end
    if type(raw) == "string" and raw ~= "" then
        local ok, decoded = pcall(codec.decode, raw)
        if ok and type(decoded) == "table" then
            return decoded
        end
    end
    return nil
end

local function encodeSettingBlob(codec, tbl)
    local ok, encoded = pcall(codec.encode, tbl)
    if ok and type(encoded) == "string" then
        return encoded
    end
    return "{}"
end

local function isTableEmpty(tbl)
    return type(tbl) ~= "table" or next(tbl) == nil
end

local function resolveDeviceId(opts, hw_profile, cfg)
    local raw_id = nil
    if opts and type(opts.device_id) == "string" and opts.device_id ~= "" then
        raw_id = opts.device_id
    elseif opts and type(opts.api_client) == "table"
        and type(opts.api_client.device_id) == "string" and opts.api_client.device_id ~= "" then
        raw_id = opts.api_client.device_id
    elseif type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, sid = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(sid) == "string" and sid ~= "" then
            raw_id = sid
        end
    end
    if not raw_id and type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        raw_id = DEVICE_ID
    end
    if not raw_id and type(hw_profile) == "table" and type(hw_profile.model) == "string"
        and hw_profile.model ~= "" and hw_profile.model ~= "unknown" then
        raw_id = hw_profile.model
    end
    local persisted_id = (type(cfg) == "table" and type(cfg.auth) == "table"
        and type(cfg.auth.device_id) == "string" and cfg.auth.device_id ~= "")
        and cfg.auth.device_id or nil
    local rand_fn = (type(opts) == "table" and type(opts.rand_hex_fn) == "function") and opts.rand_hex_fn or nil
    return OffloadClient.sanitizeDeviceId(raw_id, persisted_id, rand_fn)
end

-- ============================================================================
-- Hardware Profile Collector
-- ============================================================================

--- Collect device hardware capabilities for per-device settings isolation & diagnostics.
-- Every Device:is*()/has*() query MUST use colon + parentheses.
function ReaderSettings.collectHardwareProfile(device, screen, meminfo_content)
    local has_dev = (type(device) == "table")
    local has_scr = (type(screen) == "table")

    local is_color = has_dev
        and type(device.hasColorScreen) == "function"
        and device:hasColorScreen() == true

    local has_hw_dither = false
    if has_scr then
        if screen.hw_dithering == true then
            has_hw_dither = true
        elseif type(screen.hasHardwareDithering) == "function" then
            local ok_hd, res_hd = pcall(screen.hasHardwareDithering, screen)
            has_hw_dither = ok_hd and (res_hd == true)
        end
    end
    if (not has_hw_dither) and has_dev and type(device.hasHardwareDithering) == "function" then
        has_hw_dither = device:hasHardwareDithering() == true
    end

    local platform = "unknown"
    if has_dev then
        if type(device.isKindle) == "function" and device:isKindle() == true then
            platform = "kindle"
        elseif type(device.isKobo) == "function" and device:isKobo() == true then
            platform = "kobo"
        elseif type(device.isPocketBook) == "function" and device:isPocketBook() == true then
            platform = "pocketbook"
        elseif type(device.isAndroid) == "function" and device:isAndroid() == true then
            platform = "android"
        elseif type(device.isSDL) == "function" and device:isSDL() == true then
            platform = "sdl"
        end
    end

    local model = "unknown"
    if has_dev then
        if type(device.model) == "string" and device.model ~= "" then
            model = device.model
        elseif type(device.model_name) == "string" and device.model_name ~= "" then
            model = device.model_name
        end
    end

    local screen_w = 0
    local screen_h = 0
    local dpi = 0
    if has_scr then
        if type(screen.getWidth) == "function" then
            screen_w = tonumber(screen:getWidth()) or 0
        else
            screen_w = tonumber(screen.w) or 0
        end
        if type(screen.getHeight) == "function" then
            screen_h = tonumber(screen:getHeight()) or 0
        else
            screen_h = tonumber(screen.h) or 0
        end
        if type(screen.getDPI) == "function" then
            dpi = tonumber(screen:getDPI()) or 0
        else
            dpi = tonumber(screen.dpi) or 0
        end
    end

    return {
        model = model,
        screen_w = screen_w,
        screen_h = screen_h,
        dpi = dpi,
        is_color = is_color,
        has_hw_dither = has_hw_dither,
        ram_mb = parseMemTotalMb(meminfo_content),
        platform = platform,
    }
end

-- ============================================================================
-- ReaderSettings Instance
-- ============================================================================

function ReaderSettings.new(opts)
    opts = type(opts) == "table" and opts or {}
    local storage = opts.storage or Storage
    local device = opts.device
    if device == nil then
        device = safeRequire("device")
    end
    local screen = opts.screen
    if screen == nil and type(device) == "table" then
        screen = device.screen
    end

    local hw_profile = ReaderSettings.collectHardwareProfile(device, screen, opts.meminfo_content)

    local cfg = nil
    if type(storage.loadConfig) == "function" then
        local ok_load, loaded = pcall(storage.loadConfig, opts.storage_opts)
        if ok_load and type(loaded) == "table" then
            cfg = loaded
        end
    end
    if type(cfg) ~= "table" then
        cfg = {
            auth = { server_url = "", api_key = "", insecure_tls = false },
            global = {},
            devices = {},
            series = {},
        }
    end

    local device_id, generated_id = resolveDeviceId(opts, hw_profile, cfg)
    if generated_id then
        cfg.auth = type(cfg.auth) == "table" and cfg.auth or {}
        cfg.auth.device_id = device_id
        if type(storage.saveAuth) == "function" then
            pcall(storage.saveAuth, { device_id = device_id }, opts.storage_opts)
        elseif type(storage.saveConfig) == "function" then
            pcall(storage.saveConfig, cfg, opts.storage_opts)
        end
        if type(opts.on_device_id_generated) == "function" then
            pcall(opts.on_device_id_generated, device_id)
        end
    end

    if type(storage.ensureDeviceNode) == "function" then
        storage.ensureDeviceNode(cfg, device_id, hw_profile)
    else
        cfg.devices = type(cfg.devices) == "table" and cfg.devices or {}
        cfg.devices[device_id] = type(cfg.devices[device_id]) == "table" and cfg.devices[device_id] or {
            hardware_profile = hw_profile,
            device_prefs = {},
            server_offload = {},
        }
    end

    return setmetatable({
        storage = storage,
        storage_opts = opts.storage_opts,
        api_client = opts.api_client,
        device_id = device_id,
        device = device,
        screen = screen,
        scheduler = opts.scheduler,
        ui_manager = opts.ui_manager,
        json = getJsonCodec(opts.api_client, opts.json),
        hardware_profile = hw_profile,
        cfg = cfg,
        render_profile_gen = 1,
        _sync_debounce_sec = tonumber(opts.sync_debounce_sec) or SYNC_DEBOUNCE_SEC,
        _sync_timer_cb = nil,
        _dirty = {
            global = false,
            device = false,
            series = {},
        },
        _deleted_series = {},
        _rev_counter = 0,
        _dirty_rev = {
            global = 0,
            device = 0,
            series = {},
            deleted_series = {},
        },
    }, ReaderSettings)
end

function ReaderSettings:_nextRev()
    self._rev_counter = self._rev_counter + 1
    return self._rev_counter
end

--- Reload latest disk config before saving so externally updated cfg.auth (e.g. USB import)
--- and sibling cfg.devices[other_id] nodes are preserved intact.
function ReaderSettings:_saveMergedConfig(merge_opts)
    if type(self.storage.saveConfig) ~= "function" then
        return true, nil
    end
    merge_opts = type(merge_opts) == "table" and merge_opts or {}

    local disk_cfg = nil
    local load_failed = false
    if type(self.storage.loadConfig) == "function" then
        local ok_load, loaded, load_err = pcall(self.storage.loadConfig, self.storage_opts)
        if ok_load and type(loaded) == "table" and load_err == nil then
            disk_cfg = loaded
        else
            load_failed = true
        end
    end

    local merged
    if disk_cfg then
        merged = deepCopy(disk_cfg)
    else
        -- On disk read error, preserve in-memory cfg (including auth) rather than zeroing it.
        merged = deepCopy(self.cfg)
    end

    merged.auth = type(merged.auth) == "table" and merged.auth
        or (type(self.cfg.auth) == "table" and deepCopy(self.cfg.auth))
        or { server_url = "", api_key = "", insecure_tls = false }
    merged.global = type(merged.global) == "table" and merged.global or {}
    merged.devices = type(merged.devices) == "table" and merged.devices or {}
    merged.series = type(merged.series) == "table" and merged.series or {}

    if merge_opts.save_global == true then
        merged.global = deepCopy(type(self.cfg.global) == "table" and self.cfg.global or {})
    end

    if merge_opts.save_device == true or merged.devices[self.device_id] == nil then
        local own_node = self:_ensureOwnDeviceNode()
        local existing_disk_node = merged.devices[self.device_id]
        if type(existing_disk_node) == "table" then
            local merged_own = deepCopy(existing_disk_node)
            merged_own.hardware_profile = deepCopy(own_node.hardware_profile)
            merged_own.device_prefs = type(merged_own.device_prefs) == "table" and merged_own.device_prefs or {}
            if type(own_node.device_prefs) == "table" then
                for k, v in pairs(own_node.device_prefs) do
                    merged_own.device_prefs[k] = deepCopy(v)
                end
            end
            merged_own.server_offload = deepCopy(own_node.server_offload)
            merged.devices[self.device_id] = merged_own
        else
            merged.devices[self.device_id] = deepCopy(own_node)
        end
    end

    if type(merge_opts.dirty_series) == "table" then
        for sid in pairs(merge_opts.dirty_series) do
            local s_tbl = type(self.cfg.series) == "table" and self.cfg.series[sid] or nil
            if type(s_tbl) == "table" and next(s_tbl) ~= nil then
                merged.series[sid] = deepCopy(s_tbl)
            else
                merged.series[sid] = nil
            end
        end
    end

    if type(merge_opts.deleted_series) == "table" then
        for sid in pairs(merge_opts.deleted_series) do
            merged.series[sid] = nil
        end
    end

    local save_ok, save_err = self.storage.saveConfig(merged, self.storage_opts)
    if save_ok and not load_failed then
        self.cfg.auth = deepCopy(merged.auth)
        self.cfg.devices = type(self.cfg.devices) == "table" and self.cfg.devices or {}
        for other_id, other_node in pairs(merged.devices) do
            if other_id ~= self.device_id then
                self.cfg.devices[other_id] = deepCopy(other_node)
            end
        end
        if merge_opts.save_device == true and type(merged.devices[self.device_id]) == "table" then
            self.cfg.devices[self.device_id] = deepCopy(merged.devices[self.device_id])
        end
    end
    return save_ok, save_err
end

function ReaderSettings:_getUIManager()
    if self.ui_manager ~= nil then
        return self.ui_manager
    end
    return safeRequire("ui/uimanager")
end

function ReaderSettings:_cancelSyncTimer()
    local cb = self._sync_timer_cb
    if cb == nil then
        return
    end
    self._sync_timer_cb = nil
    if type(self.scheduler) == "table" and type(self.scheduler.unschedule) == "function" then
        pcall(self.scheduler.unschedule, self.scheduler, cb)
        return
    end
    local ui_mgr = self:_getUIManager()
    if type(ui_mgr) == "table" and type(ui_mgr.unschedule) == "function" then
        pcall(ui_mgr.unschedule, ui_mgr, cb)
    end
end

-- Never call UIManager:debounce; use explicit scheduleIn/unschedule timers.
function ReaderSettings:_scheduleDebouncedSync()
    self:_cancelSyncTimer()

    local function onTimer()
        self._sync_timer_cb = nil
        self:flushSyncNow()
    end

    if type(self.scheduler) == "table" and type(self.scheduler.scheduleIn) == "function" then
        self._sync_timer_cb = onTimer
        self.scheduler:scheduleIn(self._sync_debounce_sec, onTimer)
        return true
    elseif type(self.scheduler) == "function" then
        self._sync_timer_cb = onTimer
        self.scheduler(self._sync_debounce_sec, onTimer)
        return true
    end

    local ui_mgr = self:_getUIManager()
    if type(ui_mgr) == "table" and type(ui_mgr.scheduleIn) == "function" then
        self._sync_timer_cb = onTimer
        ui_mgr:scheduleIn(self._sync_debounce_sec, onTimer)
        return true
    end

    -- Fallback when running synchronously without a scheduler/UIManager event loop.
    self:flushSyncNow()
    return false
end

function ReaderSettings:_ensureOwnDeviceNode()
    if type(self.storage.ensureDeviceNode) == "function" then
        return self.storage.ensureDeviceNode(self.cfg, self.device_id, self.hardware_profile)
    end
    self.cfg.devices = type(self.cfg.devices) == "table" and self.cfg.devices or {}
    local node = self.cfg.devices[self.device_id]
    if type(node) ~= "table" then
        node = {
            hardware_profile = deepCopy(self.hardware_profile),
            device_prefs = {},
            server_offload = {},
        }
        self.cfg.devices[self.device_id] = node
    end
    node.device_prefs = type(node.device_prefs) == "table" and node.device_prefs or {}
    return node
end

function ReaderSettings:getRenderProfileGen()
    return self.render_profile_gen
end

local function readLayerCanonical(layer_tbl, canon_key)
    if type(layer_tbl) ~= "table" then
        return nil
    end
    if layer_tbl[canon_key] ~= nil then
        local _, v = canonicalizeKeyAndValue(canon_key, layer_tbl[canon_key])
        return v
    end
    local aliases = CANONICAL_TO_ALIASES[canon_key]
    if aliases then
        for i = 1, #aliases do
            local ak = aliases[i]
            if layer_tbl[ak] ~= nil then
                local _, v = canonicalizeKeyAndValue(ak, layer_tbl[ak])
                return v
            end
        end
    end
    return nil
end

--- Evaluate effective settings for a series_id.
-- Hardware keys strictly read ONLY cfg.devices[device_id].device_prefs -> DEFAULTS.
-- Reader/filter keys strictly follow series > device > global > DEFAULTS.
function ReaderSettings:getEffective(series_id)
    local dev_node = type(self.cfg.devices) == "table" and self.cfg.devices[self.device_id] or nil
    local dev_prefs = (type(dev_node) == "table" and type(dev_node.device_prefs) == "table")
        and dev_node.device_prefs or {}
    local global_tbl = type(self.cfg.global) == "table" and self.cfg.global or {}
    local sid = (series_id ~= nil and tostring(series_id) ~= "") and tostring(series_id) or nil
    local series_tbl = (sid and type(self.cfg.series) == "table" and type(self.cfg.series[sid]) == "table")
        and self.cfg.series[sid] or nil

    local keys_seen = {}
    local function addKeys(tbl)
        if type(tbl) ~= "table" then
            return
        end
        for k in pairs(tbl) do
            keys_seen[KEY_TO_CANONICAL[k] or k] = true
        end
    end
    addKeys(ReaderSettings.DEFAULTS)
    addKeys(global_tbl)
    addKeys(dev_prefs)
    addKeys(series_tbl)

    local effective = {}
    local is_series_override = {}

    for k in pairs(keys_seen) do
        if ReaderSettings.DEVICE_ONLY_KEYS[k] then
            local dv = readLayerCanonical(dev_prefs, k)
            if k == "server_offload" then
                if dv == nil and type(dev_node) == "table" and type(dev_node.server_offload) == "table"
                    and next(dev_node.server_offload) ~= nil then
                    dv = dev_node.server_offload
                end
                effective[k] = OffloadClient.normalizeOffloadConfig(dv ~= nil and dv or ReaderSettings.DEFAULTS[k])
            elseif dv ~= nil then
                effective[k] = deepCopy(dv)
            else
                effective[k] = deepCopy(ReaderSettings.DEFAULTS[k])
            end
            is_series_override[k] = false
        else
            local sv = readLayerCanonical(series_tbl, k)
            local dv = readLayerCanonical(dev_prefs, k)
            local gv = readLayerCanonical(global_tbl, k)
            if sv ~= nil then
                effective[k] = deepCopy(sv)
                is_series_override[k] = true
            elseif dv ~= nil then
                effective[k] = deepCopy(dv)
                is_series_override[k] = false
            elseif gv ~= nil then
                effective[k] = deepCopy(gv)
                is_series_override[k] = false
            else
                effective[k] = deepCopy(ReaderSettings.DEFAULTS[k])
                is_series_override[k] = false
            end
        end
    end

    -- Expose legacy/UI aliases in effective view while keeping stored cfg & cloud keys strictly canonical.
    for alias_key, canon_key in pairs(KEY_TO_CANONICAL) do
        if effective[canon_key] ~= nil then
            effective[alias_key] = deepCopy(toUiAliasValue(alias_key, effective[canon_key]))
            is_series_override[alias_key] = is_series_override[canon_key] == true
        end
    end

    return effective, is_series_override
end

function ReaderSettings:_writeCanonicalEntry(scope, sid, key, value)
    local prev_val
    local layer
    if ReaderSettings.DEVICE_ONLY_KEYS[key] then
        -- Device-only preferences never leak into cfg.global or cfg.series.
        local node = self:_ensureOwnDeviceNode()
        if key == "server_offload" then
            prev_val = OffloadClient.normalizeOffloadConfig(
                node.device_prefs[key] ~= nil and node.device_prefs[key] or node.server_offload
            )
            value = OffloadClient.normalizeOffloadConfig(value)
            node.device_prefs[key] = deepCopy(value)
            node.server_offload = deepCopy(value)
        else
            prev_val = node.device_prefs[key]
            node.device_prefs[key] = deepCopy(value)
        end
        layer = "device"
    elseif scope == "series" then
        self.cfg.series = type(self.cfg.series) == "table" and self.cfg.series or {}
        if type(self.cfg.series[sid]) ~= "table" then
            self.cfg.series[sid] = {}
        end
        prev_val = self.cfg.series[sid][key]
        self.cfg.series[sid][key] = deepCopy(value)
        layer = "series"
    elseif scope == "device" then
        local node = self:_ensureOwnDeviceNode()
        prev_val = node.device_prefs[key]
        node.device_prefs[key] = deepCopy(value)
        layer = "device"
    else
        self.cfg.global = type(self.cfg.global) == "table" and self.cfg.global or {}
        prev_val = self.cfg.global[key]
        self.cfg.global[key] = deepCopy(value)
        layer = "global"
    end
    local visual_changed = (VISUAL_KEYS[key] == true) and (not valuesEqual(prev_val, value))
    return layer, visual_changed
end

--- Update multiple settings atomically in one batch with a single render_profile_gen bump
--- and a single debounced atomic save + cloud sync.
-- Accepts both `setBatch(scope, series_id, kvs)` and `setBatch(scope, kvs)`.
function ReaderSettings:setBatch(scope, series_id, kvs)
    if type(series_id) == "table" and kvs == nil then
        kvs = series_id
        series_id = nil
    end
    if type(kvs) ~= "table" then
        return false, "invalid_batch_table"
    end

    local sid = (series_id ~= nil and tostring(series_id) ~= "") and tostring(series_id) or nil
    local entries = {}
    for raw_k, raw_v in pairs(kvs) do
        if type(raw_k) ~= "string" or raw_k == "" then
            return false, "invalid_setting_key"
        end
        local canon_k, canon_v = canonicalizeKeyAndValue(raw_k, raw_v)
        local allowed = VALID_ENUMS[canon_k]
        if allowed and not allowed[canon_v] then
            return false, "invalid_setting_value:" .. tostring(canon_k)
        end
        if not ReaderSettings.DEVICE_ONLY_KEYS[canon_k] and scope == "series" and not sid then
            return false, "missing_series_id"
        end
        entries[#entries + 1] = { key = canon_k, value = canon_v }
    end

    if #entries == 0 then
        return true, nil
    end

    local touched_global = false
    local touched_device = false
    local touched_series = false
    local visual_changed = false

    for i = 1, #entries do
        local e = entries[i]
        local layer, v_changed = self:_writeCanonicalEntry(scope, sid, e.key, e.value)
        if layer == "device" then
            touched_device = true
        elseif layer == "series" then
            touched_series = true
        else
            touched_global = true
        end
        if v_changed then
            visual_changed = true
        end
    end

    if touched_device then
        self._dirty.device = true
        self._dirty_rev.device = self:_nextRev()
    end
    if touched_series and sid then
        self._dirty.series[sid] = true
        self._dirty_rev.series[sid] = self:_nextRev()
        self._deleted_series[sid] = nil
        self._dirty_rev.deleted_series[sid] = nil
    end
    if touched_global then
        self._dirty.global = true
        self._dirty_rev.global = self:_nextRev()
    end

    if visual_changed then
        self.render_profile_gen = self.render_profile_gen + 1
    end

    self:_scheduleDebouncedSync()
    return true, nil
end

--- Update a setting in the appropriate layer and schedule 250ms debounced atomic save + cloud sync.
function ReaderSettings:setSetting(scope, series_id, key, value)
    if type(key) ~= "string" or key == "" then
        return false, "invalid_setting_key"
    end
    if value ~= nil then
        return self:setBatch(scope, series_id, { [key] = value })
    end
    local canon_k, canon_v = canonicalizeKeyAndValue(key, value)
    local allowed = VALID_ENUMS[canon_k]
    if allowed and not allowed[canon_v] then
        return false, "invalid_setting_value:" .. tostring(canon_k)
    end
    local sid = (series_id ~= nil and tostring(series_id) ~= "") and tostring(series_id) or nil
    if not ReaderSettings.DEVICE_ONLY_KEYS[canon_k] and scope == "series" and not sid then
        return false, "missing_series_id"
    end
    local layer, visual_changed = self:_writeCanonicalEntry(scope, sid, canon_k, canon_v)
    if layer == "device" then
        self._dirty.device = true
        self._dirty_rev.device = self:_nextRev()
    elseif layer == "series" and sid then
        self._dirty.series[sid] = true
        self._dirty_rev.series[sid] = self:_nextRev()
        self._deleted_series[sid] = nil
        self._dirty_rev.deleted_series[sid] = nil
    else
        self._dirty.global = true
        self._dirty_rev.global = self:_nextRev()
    end
    if visual_changed then
        self.render_profile_gen = self.render_profile_gen + 1
    end
    self:_scheduleDebouncedSync()
    return true, nil
end

--- Remove a single key override for a series so it falls back to device/global/default.
function ReaderSettings:clearSeriesKey(series_id, key)
    local sid = (series_id ~= nil and tostring(series_id) ~= "") and tostring(series_id) or nil
    if not sid or type(key) ~= "string" or key == "" then
        return false, "invalid_args"
    end
    local canon_key = KEY_TO_CANONICAL[key] or key
    local series_tbl = type(self.cfg.series) == "table" and self.cfg.series[sid] or nil
    if type(series_tbl) ~= "table" or (series_tbl[canon_key] == nil and series_tbl[key] == nil) then
        return true, nil
    end

    series_tbl[canon_key] = nil
    if key ~= canon_key then
        series_tbl[key] = nil
    end
    if VISUAL_KEYS[canon_key] then
        self.render_profile_gen = self.render_profile_gen + 1
    end

    if isTableEmpty(series_tbl) then
        self.cfg.series[sid] = nil
        self._dirty.series[sid] = nil
        self._dirty_rev.series[sid] = nil
        self._deleted_series[sid] = true
        self._dirty_rev.deleted_series[sid] = self:_nextRev()
    else
        self._dirty.series[sid] = true
        self._dirty_rev.series[sid] = self:_nextRev()
    end

    self:_scheduleDebouncedSync()
    return true, nil
end

--- Reset all overrides for a series, atomically persist locally, and delete koreader.reader.series.<id> on server.
function ReaderSettings:resetSeriesOverrides(series_id, cb)
    local sid = (series_id ~= nil and tostring(series_id) ~= "") and tostring(series_id) or nil
    if not sid then
        if type(cb) == "function" then
            cb(false, "missing_series_id")
        end
        return false, "missing_series_id"
    end

    local prev_tbl = type(self.cfg.series) == "table" and self.cfg.series[sid] or nil
    if type(prev_tbl) == "table" then
        for k in pairs(prev_tbl) do
            if VISUAL_KEYS[k] then
                self.render_profile_gen = self.render_profile_gen + 1
                break
            end
        end
        self.cfg.series[sid] = nil
    end

    self._dirty.series[sid] = nil
    self._dirty_rev.series[sid] = nil
    local del_rev = self:_nextRev()
    self._deleted_series[sid] = true
    self._dirty_rev.deleted_series[sid] = del_rev

    -- Local-first merged atomic persistence before remote DELETE (preserves disk auth & other devices).
    local save_ok, save_err = self:_saveMergedConfig({
        deleted_series = { [sid] = true },
    })
    if not save_ok then
        if type(cb) == "function" then
            cb(false, save_err)
        end
        return false, save_err
    end

    if self.api_client and type(self.api_client.deleteClientSettings) == "function" then
        self.api_client:deleteClientSettings({ ApiClient.seriesKey(sid) }, function(ok, data, meta)
            if ok == true and self._dirty_rev.deleted_series[sid] == del_rev then
                self._deleted_series[sid] = nil
            end
            if type(cb) == "function" then
                cb(ok, data, meta)
            end
        end)
    elseif type(cb) == "function" then
        cb(true, { local_only = true })
    end
    return true, nil
end

--- Apply a named levels preset ("original"/"off" or "clean_contrast"/"eink_contrast": 12/88/46)
--- in a single batched write (1 render_profile_gen bump & 1 debounced sync).
function ReaderSettings:applyLevelsPreset(scope, series_id, preset_name)
    if preset_name == nil and type(series_id) == "string" and scope ~= "series"
        and (LEVELS_PRESETS[series_id] ~= nil or LEVELS_PRESET_ALIASES[series_id] ~= nil) then
        preset_name = series_id
        series_id = nil
    end
    local resolved = LEVELS_PRESET_ALIASES[preset_name] or preset_name
    local preset = LEVELS_PRESETS[resolved]
    if not preset then
        return false, "unknown_levels_preset"
    end
    return self:setBatch(scope, series_id, {
        level_enabled = preset.level_enabled,
        level_black = preset.level_black,
        level_white = preset.level_white,
        level_center = preset.level_center,
    })
end

--- Immediately persist config atomically to disk, then push dirty koreader.* keys to server.
function ReaderSettings:flushSyncNow(cb)
    self:_cancelSyncTimer()

    -- Snapshot pending dirty flags and their revisions BEFORE any save or network call.
    -- NEVER clear self._dirty before the remote callback confirms ok == true.
    local snap_global = self._dirty.global == true
    local snap_global_rev = self._dirty_rev.global
    local snap_device = self._dirty.device == true
    local snap_device_rev = self._dirty_rev.device
    local snap_patch_series = {}
    local snap_delete_series = {}
    local save_dirty_series = {}
    local save_deleted_series = {}

    local patch_map = {}
    local delete_keys = {}

    if snap_global then
        local clean_global = {}
        if type(self.cfg.global) == "table" then
            for k, v in pairs(self.cfg.global) do
                if not ReaderSettings.DEVICE_ONLY_KEYS[k] then
                    clean_global[k] = v
                end
            end
        end
        clean_global = OffloadClient.stripLocalOnlyFields(clean_global)
        patch_map[ApiClient.KEY_GLOBAL] = {
            value = encodeSettingBlob(self.json, clean_global),
        }
    end

    if snap_device then
        local node = self:_ensureOwnDeviceNode()
        local device_payload = OffloadClient.stripLocalOnlyFields({
            hardware_profile = node.hardware_profile,
            device_prefs = node.device_prefs,
            server_offload = node.server_offload,
        })
        patch_map[ApiClient.deviceKey(self.device_id)] = {
            value = encodeSettingBlob(self.json, device_payload),
        }
    end

    for sid in pairs(self._dirty.series) do
        local s_rev = self._dirty_rev.series[sid] or 0
        local s_tbl = type(self.cfg.series) == "table" and self.cfg.series[sid] or nil
        if type(s_tbl) == "table" and next(s_tbl) ~= nil then
            local clean_series = {}
            for k, v in pairs(s_tbl) do
                if not ReaderSettings.DEVICE_ONLY_KEYS[k] then
                    clean_series[k] = v
                end
            end
            clean_series = OffloadClient.stripLocalOnlyFields(clean_series)
            patch_map[ApiClient.seriesKey(sid)] = {
                value = encodeSettingBlob(self.json, clean_series),
            }
            snap_patch_series[sid] = s_rev
            save_dirty_series[sid] = true
        else
            delete_keys[#delete_keys + 1] = ApiClient.seriesKey(sid)
            snap_delete_series[sid] = { series_rev = s_rev }
            save_deleted_series[sid] = true
        end
    end

    for sid in pairs(self._deleted_series) do
        local key_name = ApiClient.seriesKey(sid)
        save_deleted_series[sid] = true
        if patch_map[key_name] == nil then
            local d_rev = self._dirty_rev.deleted_series[sid] or 0
            if snap_delete_series[sid] then
                snap_delete_series[sid].deleted_rev = d_rev
            else
                delete_keys[#delete_keys + 1] = key_name
                snap_delete_series[sid] = { deleted_rev = d_rev }
            end
        end
    end

    table.sort(delete_keys)

    -- Step 1: Local-first merged atomic disk write (preserves latest disk cfg.auth & other devices).
    local save_ok, save_err = self:_saveMergedConfig({
        save_global = snap_global,
        save_device = snap_device,
        dirty_series = save_dirty_series,
        deleted_series = save_deleted_series,
    })
    if not save_ok then
        if type(cb) == "function" then
            cb(false, save_err)
        end
        return false, save_err
    end

    -- Step 2: Push strict koreader.* PATCH / DELETE payloads (NEVER emit webui.* keys).
    local has_patch = (next(patch_map) ~= nil)
    local has_delete = (#delete_keys > 0)

    if not self.api_client or (not has_patch and not has_delete) then
        if type(cb) == "function" then
            cb(true, { local_saved = true })
        end
        return true, nil
    end

    local function clearPatchedDirty()
        if snap_global and self._dirty_rev.global == snap_global_rev then
            self._dirty.global = false
        end
        if snap_device and self._dirty_rev.device == snap_device_rev then
            self._dirty.device = false
        end
        for sid, rev in pairs(snap_patch_series) do
            if self._dirty_rev.series[sid] == rev then
                self._dirty.series[sid] = nil
            end
        end
    end

    local function clearDeletedDirty()
        for sid, revs in pairs(snap_delete_series) do
            if revs.deleted_rev ~= nil and self._dirty_rev.deleted_series[sid] == revs.deleted_rev then
                self._deleted_series[sid] = nil
            end
            if revs.series_rev ~= nil and self._dirty_rev.series[sid] == revs.series_rev then
                self._dirty.series[sid] = nil
            end
        end
    end

    local function runDelete(prev_ok, prev_data, prev_meta)
        if not has_delete or type(self.api_client.deleteClientSettings) ~= "function" then
            if type(cb) == "function" then
                cb(prev_ok, prev_data, prev_meta)
            end
            return
        end
        self.api_client:deleteClientSettings(delete_keys, function(del_ok, del_data, del_meta)
            if del_ok == true then
                clearDeletedDirty()
            end
            if type(cb) == "function" then
                cb(prev_ok and del_ok, del_data, del_meta)
            end
        end)
    end

    if has_patch and type(self.api_client.patchClientSettings) == "function" then
        self.api_client:patchClientSettings(patch_map, function(p_ok, p_data, p_meta)
            if p_ok == true then
                clearPatchedDirty()
            end
            runDelete(p_ok, p_data, p_meta)
        end)
    else
        runDelete(true, { local_saved = true }, nil)
    end

    return true, nil
end

--- Pull cloud client-settings and merge ONLY koreader.reader.global, koreader.reader.series.*,
--- and koreader.device.<own_device_id>. Never merges foreign device nodes or webui.* keys.
function ReaderSettings:pullFromCloud(cb)
    if not self.api_client or type(self.api_client.fetchClientSettings) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client missing fetchClientSettings")
        end
        return nil
    end

    local own_device_key = ApiClient.deviceKey(self.device_id)
    local pull_rev = self._rev_counter

    return self.api_client:fetchClientSettings(function(ok, data, meta)
        if not ok then
            if type(cb) == "function" then
                cb(false, data, meta)
            end
            return
        end

        local skip_global = (self._dirty.global == true) or ((self._dirty_rev.global or 0) > pull_rev)
        local skip_device = (self._dirty.device == true) or ((self._dirty_rev.device or 0) > pull_rev)
        local function isSeriesProtected(sid)
            return (self._dirty.series[sid] == true)
                or (self._deleted_series[sid] == true)
                or ((self._dirty_rev.series[sid] or 0) > pull_rev)
                or ((self._dirty_rev.deleted_series[sid] or 0) > pull_rev)
        end

        -- Reload latest disk config before merging so externally written auth, shelf_state,
        -- and non-dirty fields written during the GET round-trip are never clobbered.
        if self.storage and type(self.storage.loadConfig) == "function" then
            local ok_load, disk_cfg, load_err = pcall(self.storage.loadConfig, self.storage_opts)
            if ok_load and type(disk_cfg) == "table" and load_err == nil then
                if type(disk_cfg.auth) == "table" then
                    self.cfg.auth = deepCopy(disk_cfg.auth)
                end
                for tk, tv in pairs(disk_cfg) do
                    if tk ~= "auth" and tk ~= "global" and tk ~= "devices" and tk ~= "series" then
                        self.cfg[tk] = deepCopy(tv)
                    end
                end
                if not skip_global and type(disk_cfg.global) == "table" then
                    self.cfg.global = type(self.cfg.global) == "table" and self.cfg.global or {}
                    for k, v in pairs(disk_cfg.global) do
                        self.cfg.global[k] = deepCopy(v)
                    end
                end
                if type(disk_cfg.devices) == "table" then
                    self.cfg.devices = type(self.cfg.devices) == "table" and self.cfg.devices or {}
                    for dev_id, disk_node in pairs(disk_cfg.devices) do
                        if type(disk_node) == "table" then
                            if dev_id ~= self.device_id then
                                self.cfg.devices[dev_id] = deepCopy(disk_node)
                            else
                                local own_node = self:_ensureOwnDeviceNode()
                                for nk, nv in pairs(disk_node) do
                                    if nk ~= "hardware_profile" and nk ~= "device_prefs" and nk ~= "server_offload" then
                                        own_node[nk] = deepCopy(nv)
                                    end
                                end
                                if not skip_device then
                                    if type(disk_node.device_prefs) == "table" then
                                        own_node.device_prefs = type(own_node.device_prefs) == "table"
                                            and own_node.device_prefs or {}
                                        for pk, pv in pairs(disk_node.device_prefs) do
                                            own_node.device_prefs[pk] = deepCopy(pv)
                                        end
                                    end
                                    if type(disk_node.server_offload) == "table"
                                        and next(disk_node.server_offload) ~= nil then
                                        own_node.server_offload = deepCopy(disk_node.server_offload)
                                    end
                                end
                            end
                        end
                    end
                end
                if type(disk_cfg.series) == "table" then
                    self.cfg.series = type(self.cfg.series) == "table" and self.cfg.series or {}
                    for sid, disk_series in pairs(disk_cfg.series) do
                        if not isSeriesProtected(sid) and type(disk_series) == "table" then
                            self.cfg.series[sid] = type(self.cfg.series[sid]) == "table"
                                and self.cfg.series[sid] or {}
                            for sk, sv in pairs(disk_series) do
                                self.cfg.series[sid][sk] = deepCopy(sv)
                            end
                        end
                    end
                end
            end
        end

        local visual_changed = false
        local any_changed = false
        local changed_global = false
        local changed_device = false
        local changed_series = {}

        if type(data) == "table" then
            for cloud_key, raw_entry in pairs(data) do
                if type(cloud_key) == "string" then
                    if cloud_key == ApiClient.KEY_GLOBAL then
                        if not skip_global then
                            local blob = decodeSettingBlob(self.json, raw_entry)
                            if type(blob) == "table" then
                                blob = OffloadClient.stripLocalOnlyFields(blob)
                                self.cfg.global = type(self.cfg.global) == "table" and self.cfg.global or {}
                                for k, v in pairs(blob) do
                                    if not ReaderSettings.DEVICE_ONLY_KEYS[k]
                                        and not valuesEqual(self.cfg.global[k], v) then
                                        if VISUAL_KEYS[k] then
                                            visual_changed = true
                                        end
                                        self.cfg.global[k] = deepCopy(v)
                                        any_changed = true
                                        changed_global = true
                                    end
                                end
                            end
                        end
                    elseif cloud_key == own_device_key then
                        if not skip_device then
                            local blob = decodeSettingBlob(self.json, raw_entry)
                            if type(blob) == "table" then
                                blob = OffloadClient.stripLocalOnlyFields(blob)
                                local node = self:_ensureOwnDeviceNode()
                                local src_prefs = type(blob.device_prefs) == "table" and blob.device_prefs or blob
                                for k, v in pairs(src_prefs) do
                                    if k ~= "hardware_profile" and k ~= "device_prefs" and k ~= "server_offload" then
                                        if not valuesEqual(node.device_prefs[k], v) then
                                            if VISUAL_KEYS[k] then
                                                visual_changed = true
                                            end
                                            node.device_prefs[k] = deepCopy(v)
                                            any_changed = true
                                            changed_device = true
                                        end
                                    elseif k == "server_offload" then
                                        local norm_so = OffloadClient.normalizeOffloadConfig(v)
                                        local cur_pref_so = node.device_prefs.server_offload ~= nil
                                            and OffloadClient.normalizeOffloadConfig(node.device_prefs.server_offload)
                                            or nil
                                        local cur_node_so = (type(node.server_offload) == "table"
                                            and next(node.server_offload) ~= nil)
                                            and OffloadClient.normalizeOffloadConfig(node.server_offload) or nil
                                        if not valuesEqual(cur_pref_so, norm_so)
                                            or not valuesEqual(cur_node_so, norm_so) then
                                            if not valuesEqual(cur_pref_so or cur_node_so, norm_so) then
                                                visual_changed = true
                                            end
                                            node.device_prefs.server_offload = deepCopy(norm_so)
                                            node.server_offload = deepCopy(norm_so)
                                            any_changed = true
                                            changed_device = true
                                        end
                                    end
                                end
                                if type(blob.server_offload) == "table" and next(blob.server_offload) ~= nil then
                                    local norm_so = OffloadClient.normalizeOffloadConfig(blob.server_offload)
                                    local cur_node_so = (type(node.server_offload) == "table"
                                        and next(node.server_offload) ~= nil)
                                        and OffloadClient.normalizeOffloadConfig(node.server_offload) or nil
                                    local cur_pref_so = node.device_prefs.server_offload ~= nil
                                        and OffloadClient.normalizeOffloadConfig(node.device_prefs.server_offload)
                                        or nil
                                    if not valuesEqual(cur_node_so, norm_so)
                                        or not valuesEqual(cur_pref_so, norm_so) then
                                        if not valuesEqual(cur_node_so or cur_pref_so, norm_so) then
                                            visual_changed = true
                                        end
                                        node.server_offload = deepCopy(norm_so)
                                        node.device_prefs.server_offload = deepCopy(norm_so)
                                        any_changed = true
                                        changed_device = true
                                    end
                                end
                            end
                        end
                    else
                        local sid = cloud_key:match("^koreader%.reader%.series%.(.+)$")
                        if sid and sid ~= "" and not isSeriesProtected(sid) then
                            local blob = decodeSettingBlob(self.json, raw_entry)
                            if type(blob) == "table" then
                                blob = OffloadClient.stripLocalOnlyFields(blob)
                                local existing_series = (type(self.cfg.series) == "table"
                                    and type(self.cfg.series[sid]) == "table") and self.cfg.series[sid] or nil
                                for k, v in pairs(blob) do
                                    if not ReaderSettings.DEVICE_ONLY_KEYS[k] then
                                        local cur_v = nil
                                        if existing_series ~= nil then
                                            cur_v = existing_series[k]
                                        end
                                        if not valuesEqual(cur_v, v) then
                                            if VISUAL_KEYS[k] then
                                                visual_changed = true
                                            end
                                            self.cfg.series = type(self.cfg.series) == "table" and self.cfg.series or {}
                                            if type(self.cfg.series[sid]) ~= "table" then
                                                self.cfg.series[sid] = {}
                                            end
                                            existing_series = self.cfg.series[sid]
                                            existing_series[k] = deepCopy(v)
                                            any_changed = true
                                            changed_series[sid] = true
                                        end
                                    end
                                end
                            end
                        end
                        -- All other koreader.device.<other> and non-koreader keys (e.g. webui.*) are ignored.
                    end
                end
            end
        end

        if visual_changed then
            self.render_profile_gen = self.render_profile_gen + 1
        end

        if any_changed then
            self:_saveMergedConfig({
                save_global = changed_global,
                save_device = changed_device,
                dirty_series = changed_series,
            })
        end

        if type(cb) == "function" then
            cb(true, self.cfg, meta)
        end
    end)
end

function ReaderSettings:close(opts)
    local has_dirty = self._dirty.global
        or self._dirty.device
        or (next(self._dirty.series) ~= nil)
        or (next(self._deleted_series) ~= nil)

    self:_cancelSyncTimer()

    if has_dirty then
        if type(opts) == "table" and opts.flush == true then
            self:flushSyncNow()
        else
            -- Persist locally without blocking close on network calls, preserving disk auth & sibling devices.
            self:_saveMergedConfig({
                save_global = self._dirty.global == true,
                save_device = self._dirty.device == true,
                dirty_series = self._dirty.series,
                deleted_series = self._deleted_series,
            })
        end
    end
end

return ReaderSettings
