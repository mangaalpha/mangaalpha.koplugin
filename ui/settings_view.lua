--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Zero-scroll 3-page e-ink bookshelf settings view (UD-04, UD-05, UD-06,
INVARIANT §1.4, §1.5, §1.6):
- Monochrome 0dp three-section layout: top header, 3 equal-width text tabs
  (账户 | 显示 | 插件), zero-scroll auto-paginated body, and bottom hint bar.
- Page 1 (account): safe server URL (never plaintext api_key), account/admin badge,
  plugin version, atomic insecure_tls toggle, USB mangaalpha.txt import,
  outbox-flushing server switch, and confirm-gated logout.
- Page 2 (display): device-scoped prefs strictly persisted under
  cfg.devices[device_id].device_prefs (never polluting cfg.global), manual full
  refresh, and cache-only clearTempCache().
- Page 3 (plugin): conditional Kobo NickelMenu installer/uninstaller (completely
  hidden when unsupported), exit_to_native toggle, direct-launch KOReader switch,
  cache/ vs downloads/ usage breakdown, and manual redacted diagnostic upload.
--]]--

-- INVARIANT(§1.4, §1.5, §1.6)

local Storage = require("storage")
local UsbAuth = require("usb_auth")
local Launcher = require("launcher")
local SettingsBlocks = require("ui/settings_blocks")
local SettingsActions = require("ui/settings_actions")
local OffloadClient = require("reader/offload_client")
local RemoteControl = require("remote_control")
local I18n = require("ui/i18n")

local _ = I18n.t
local Util = SettingsBlocks.Util
local FocusManagerBase = SettingsBlocks.resolveFocusManagerBase()

-- ============================================================================
-- SettingsView Class & Locked Public Constants
-- ============================================================================

local SettingsView = FocusManagerBase:extend{
    _is_settings_view = true,
    covers_fullscreen = true,
    has_scrollbar = false,
}

local function resolvePluginVersionNumber()
    local ok_meta, meta = pcall(require, "_meta")
    if ok_meta and type(meta) == "table" and type(meta.version) == "string" and meta.version ~= "" then
        return meta.version
    end
    return "0.4.0"
end

SettingsView.PLUGIN_VERSION = "MangaAlpha KOReader 插件 v" .. resolvePluginVersionNumber()

function SettingsView:_formatPluginVersion()
    return _("MangaAlpha KOReader 插件") .. " v" .. resolvePluginVersionNumber()
end

SettingsView.PAGES = { "account", "display", "plugin" }
SettingsView.PAGE_LABELS = {
    account = "账户",
    display = "显示",
    plugin = "插件",
}

function SettingsView.getPageLabel(page_key)
    return _(SettingsView.PAGE_LABELS[page_key] or page_key)
end

SettingsView.DENSITY_OPTIONS = {
    { key = "large", label = "大图 2列" },
    { key = "standard", label = "标准 3列" },
    { key = "compact", label = "紧凑 4列" },
}

SettingsView.TEXT_SCALE_OPTIONS = {
    { value = 1.0, label = "标准 1.0x" },
    { value = 1.15, label = "大号 1.15x" },
    { value = 1.30, label = "超大 1.30x" },
}

SettingsView.REFRESH_OPTIONS = {
    { value = 0, label = "关闭" },
    { value = 3, label = "每 3 页" },
    { value = 5, label = "每 5 页" },
    { value = 10, label = "每 10 页" },
}

SettingsView.PROXY_MODE_OPTIONS = {
    { key = "off", label = "关" },
    { key = "auto", label = "自动" },
    { key = "always", label = "始终" },
}

SettingsView.THEME_MODE_OPTIONS = {
    { key = "follow_host", label = "跟随系统" },
    { key = "light", label = "白天" },
    { key = "dark", label = "黑夜" },
}

SettingsView.ICON_LABEL_MODE_OPTIONS = {
    { key = "icon_text", label = "图标+文字" },
    { key = "icon_only", label = "仅图标" },
}

SettingsView.OFFLOAD_MODE_OPTIONS = {
    { key = "auto", label = "自动" },
    { key = "crisp_bw", label = "锐利黑白" },
    { key = "balanced", label = "平衡" },
    { key = "fast", label = "极速" },
    { key = "off", label = "关" },
}

SettingsView.OFFLOAD_ANTI_MOIRE_OPTIONS = {
    { key = "auto", label = "智能自适应" },
    { key = "pure", label = "纯净重采样" },
    { key = "strong", label = "强力去网" },
    { key = "off", label = "关" },
}

SettingsView.OFFLOAD_DITHER_OPTIONS = {
    { key = "floyd16", label = "Floyd" },
    { key = "atkinson16", label = "Atkinson" },
    { key = "bayer16", label = "Bayer" },
    { key = "none", label = "关" },
}

SettingsView.OFFLOAD_SHARPEN_OPTIONS = {
    { key = "standard", label = "标准" },
    { key = "soft", label = "柔和" },
    { key = "strong", label = "增强" },
    { key = "off", label = "关" },
}

SettingsView.LANGUAGE_OPTIONS = {
    { key = "auto", label = "跟随系统" },
    { key = "zh_CN", label = "简体中文" },
    { key = "en", label = "English" },
}

local VALID_ANTI_MOIRE = { auto = true, pure = true, strong = true, off = true }
local VALID_DITHER = { floyd16 = true, atkinson16 = true, bayer16 = true, none = true, preset = true }
local VALID_SHARPEN = { standard = true, soft = true, strong = true, off = true }

function SettingsView.normalizeOffloadConfig(raw)
    local base = OffloadClient.normalizeOffloadConfig(raw)
    local src = type(raw) == "table" and raw or {}
    local am = (type(src.anti_moire) == "string" and VALID_ANTI_MOIRE[src.anti_moire]) and src.anti_moire
        or ((type(base.anti_moire) == "string" and VALID_ANTI_MOIRE[base.anti_moire]) and base.anti_moire or "auto")
    local dt = (type(src.dither) == "string" and VALID_DITHER[src.dither]) and src.dither
        or ((type(base.dither) == "string" and VALID_DITHER[base.dither]) and base.dither or "floyd16")
    local sh = (type(src.sharpen) == "string" and VALID_SHARPEN[src.sharpen]) and src.sharpen
        or ((type(base.sharpen) == "string" and VALID_SHARPEN[base.sharpen]) and base.sharpen or "standard")
    base.anti_moire = am
    base.dither = dt
    base.sharpen = sh
    return base
end

local VALID_PAGES = {
    account = true,
    display = true,
    plugin = true,
}

local VALID_DENSITIES = {
    large = true,
    standard = true,
    compact = true,
}

local VALID_THEME_MODES = {
    follow_host = true,
    light = true,
    dark = true,
}

local OFFLOAD_MODE_LABELS = {
    auto = "自动",
    crisp_bw = "锐利黑白",
    balanced = "平衡",
    fast = "极速",
    custom = "自定义",
    off = "关闭",
}

function SettingsView:init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    self.embedded = (self.embedded == true)
    if self.embedded then
        self.key_events_enabled = false
    end
    if type(FocusManagerBase.init) == "function" then
        FocusManagerBase.init(self)
    end
    if self.embedded then
        self.key_events_enabled = false
        self.key_events = {}
    end

    self._is_settings_view = true
    self._closed = false
    self._sub_page = 1
    self._sub_pages = {}
    self.rendered_texts = {}
    self.covers_fullscreen = (not self.embedded)
    if self.show_top_actions == nil then
        self.show_top_actions = self.embedded
    else
        self.show_top_actions = (self.show_top_actions == true)
    end
    self.viewport_w = tonumber(self.viewport_w) or nil
    self.viewport_h = tonumber(self.viewport_h) or nil

    self.theme = Util.resolveTheme(self.theme)
    self.modal_sheet = Util.resolveModalSheet(self.modal_sheet)
    self.storage = self.storage or Storage
    self.usb_auth = self.usb_auth or UsbAuth
    self.launcher = self.launcher or Launcher
    self.screen = Util.resolveScreen(self)
    self.ui_manager = Util.resolveUIManager(self)
    self.device = self.device or Util.tryRequire("device")

    self.device_id = self:_resolveDeviceId()
    self.config = self:_loadConfigSafe()
    self.device_prefs = self:_extractDevicePrefs(self.config)
    self.text_scale = self.theme.clampTextScale(self.text_scale or self.device_prefs.text_scale or 1.0)

    local acc = type(self.account) == "table" and Util.copyTable(self.account) or {}
    if acc.username == nil then
        acc.username = self.username or (self.config.auth and self.config.auth.username) or nil
    end
    if acc.is_admin == nil then
        if self.is_admin ~= nil then
            acc.is_admin = self.is_admin == true
        elseif acc.isAdmin ~= nil then
            acc.is_admin = acc.isAdmin == true
        elseif self.config.auth then
            acc.is_admin = (self.config.auth.is_admin == true) or (self.config.auth.isAdmin == true)
        else
            acc.is_admin = false
        end
    end
    self.account = acc

    local initial_page = self.initial_page or self.page or "account"
    if not VALID_PAGES[initial_page] then
        initial_page = "account"
    end
    self.current_page = initial_page
    self._custom_footer_hint = self.footer_hint
    self.footer_hint = self:_getFooterHint()
    self.status_text = nil
    self.storage_usage = self:computeStorageUsage()

    self.metrics = self.theme.getScreenMetrics(self.screen)
    local view_w, view_h = self:_resolveViewportSize()
    local Geom = Util.tryRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ x = 0, y = 0, w = view_w, h = view_h }
    else
        self.dimen = { x = 0, y = 0, w = view_w, h = view_h }
    end

    self:_initKeyEvents()
    self:_bindRemoteControl()
    self:rebuild()
end

function SettingsView:_bindRemoteControl()
    if type(RemoteControl) ~= "table" or type(RemoteControl.bindView) ~= "function" then
        return
    end
    RemoteControl.bindView(self, {
        is_enabled = function(view)
            return view:isRemoteControlEnabled()
        end,
        on_next = function(view)
            view:onNextSubPage()
        end,
        on_prev = function(view)
            view:onPrevSubPage()
        end,
        on_goto_view = function(idx, view)
            local total = type(view._sub_pages) == "table" and #view._sub_pages or 1
            local target = math.max(1, math.min(total, idx))
            if target ~= view._sub_page then
                view._sub_page = target
                view:rebuild()
                view:_markDirty("ui")
            end
        end,
        on_full_refresh = function(view)
            view:_markDirty("full")
        end,
        on_set_rotation = (not self.embedded) and function(_mode, view)
            view.metrics = view.theme.getScreenMetrics(view.screen)
            view:rebuild()
            view:_markDirty("full")
        end or nil,
    })
    if self.embedded == true then
        self.onSetRotationMode = nil
    end
end

function SettingsView:_scheduleNightModeRepaint()
    if self._closed then
        return nil
    end
    local this = self
    local function repaint()
        if not this._closed then
            this:rebuild()
            this:_markDirty("full")
        end
    end
    if self.ui_manager and type(self.ui_manager.nextTick) == "function" then
        self.ui_manager:nextTick(repaint)
    else
        repaint()
    end
    return nil
end

function SettingsView:onToggleNightMode()
    return self:_scheduleNightModeRepaint()
end

function SettingsView:onSetNightMode()
    return self:_scheduleNightModeRepaint()
end

function SettingsView:_resolveViewportSize()
    local metrics = self.metrics or self.theme.getScreenMetrics(self.screen)
    local w = math.max(200, math.floor(tonumber(self.viewport_w) or metrics.w or 1072))
    local h = math.max(180, math.floor(tonumber(self.viewport_h) or metrics.h or 1448))
    return w, h
end

function SettingsView:setViewport(w, h)
    local next_w = tonumber(w)
    local next_h = tonumber(h)
    local changed = false
    if next_w and next_w > 0 and math.floor(next_w) ~= self.viewport_w then
        self.viewport_w = math.floor(next_w)
        changed = true
    end
    if next_h and next_h > 0 and math.floor(next_h) ~= self.viewport_h then
        self.viewport_h = math.floor(next_h)
        changed = true
    end
    if changed then
        self:rebuild()
    end
    return changed
end

function SettingsView:_initKeyEvents()
    if self.embedded == true then
        self.key_events_enabled = false
        self.key_events = {}
        return
    end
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
    self.key_events.NextSubPage = { { pg_fwd_group } }
    self.key_events.PrevSubPage = { { pg_back_group } }
end

function SettingsView:_getFooterHint()
    if type(self._custom_footer_hint) == "string" and self._custom_footer_hint ~= "" then
        return self._custom_footer_hint
    end
    return _("所有本机显示偏好自动原子保存，不影响其他设备。")
end

function SettingsView:_resolveDeviceId()
    local raw = nil
    if type(self.device_id) == "string" and self.device_id ~= "" then
        raw = self.device_id
    elseif self.api_client and type(self.api_client.device_id) == "string" and self.api_client.device_id ~= "" then
        raw = self.api_client.device_id
    elseif type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, sid = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(sid) == "string" and sid ~= "" then
            raw = sid
        end
    end
    if raw == nil and type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        raw = DEVICE_ID
    end
    if raw == nil and type(self.device) == "table" and type(self.device.model) == "string" and self.device.model ~= "" then
        raw = self.device.model
    end
    local clean = OffloadClient.sanitizeDeviceId(raw, "default-device")
    return clean
end

function SettingsView:_loadConfigSafe()
    if self.storage and type(self.storage.loadConfig) == "function" then
        local ok, cfg = pcall(self.storage.loadConfig, self.storage_opts)
        if ok and type(cfg) == "table" then
            return cfg
        end
    end
    return {
        auth = { server_url = "", api_key = "", insecure_tls = false },
        global = {},
        devices = {},
        series = {},
    }
end

function SettingsView:reloadConfig()
    if type(self._reader_settings_sync) == "table" then
        if type(self._reader_settings_sync._cancelSyncTimer) == "function" then
            pcall(self._reader_settings_sync._cancelSyncTimer, self._reader_settings_sync)
        end
    end
    self._reader_settings_sync = nil

    local cfg = self:_loadConfigSafe()
    self.config = cfg
    if type(self.account) == "table" and type(cfg) == "table" and type(cfg.auth) == "table" then
        if type(cfg.auth.username) == "string" and cfg.auth.username ~= "" then
            self.account.username = cfg.auth.username
        elseif cfg.auth.api_key == "" then
            self.account.username = nil
        end
    end
    self.device_prefs = self:_extractDevicePrefs(cfg)
    self.text_scale = self.theme.clampTextScale(self.device_prefs.text_scale or self.text_scale or 1.0)
    return cfg
end

function SettingsView:_extractDevicePrefs(cfg)
    local node = type(cfg) == "table"
        and type(cfg.devices) == "table"
        and type(cfg.devices[self.device_id]) == "table"
        and cfg.devices[self.device_id]
        or nil
    local raw = (node and type(node.device_prefs) == "table") and node.device_prefs or {}
    local prefs = Util.copyTable(raw)
    if not VALID_DENSITIES[prefs.grid_density] then
        prefs.grid_density = "standard"
    end
    if type(prefs.text_scale) ~= "number" then
        prefs.text_scale = 1.0
    end
    if prefs.auto_full_refresh_pages == nil then
        if prefs.shelf_full_refresh_every ~= nil then
            prefs.auto_full_refresh_pages = prefs.shelf_full_refresh_every
        else
            prefs.auto_full_refresh_pages = 5
        end
    end
    if prefs.shelf_full_refresh_every == nil then
        prefs.shelf_full_refresh_every = prefs.auto_full_refresh_pages
    end
    if prefs.exit_to_native == nil then
        prefs.exit_to_native = true
    end
    if prefs.lockscreen_manga_cover == nil then
        prefs.lockscreen_manga_cover = true
    end
    if prefs.keep_wifi_alive == nil then
        prefs.keep_wifi_alive = true
    end
    if prefs.auto_delete_read_offline == nil then
        prefs.auto_delete_read_offline = false
    end
    local raw_display = type(cfg) == "table" and rawget(cfg, "display") or nil
    local raw_theme = raw.theme_mode
    if raw_theme == nil and type(raw_display) == "table" then
        raw_theme = raw_display.theme_mode
    end
    prefs.theme_mode = self.theme.normalizeThemeMode(raw_theme)
    prefs.icon_label_mode = (type(self.theme.normalizeIconLabelMode) == "function")
        and self.theme.normalizeIconLabelMode(raw.icon_label_mode)
        or ((raw.icon_label_mode == "icon_only") and "icon_only" or "icon_text")
    local raw_offload = raw.server_offload
    if raw_offload == nil and type(node) == "table" and type(node.server_offload) == "table"
        and next(node.server_offload) ~= nil then
        raw_offload = node.server_offload
    end
    prefs.server_offload = SettingsView.normalizeOffloadConfig(raw_offload)
    if type(raw.language) == "string" and raw.language ~= "" then
        prefs.language = I18n.setLanguageMode(raw.language)
    else
        prefs.language = I18n.getLanguageMode()
    end
    return prefs
end

function SettingsView:_isGrayscaleMode()
    local rs = self.reader_settings or self._reader_settings_sync
    if type(rs) == "table" and type(rs.getEffective) == "function" then
        local ok, eff = pcall(rs.getEffective, rs)
        if ok and type(eff) == "table" and eff.grayscale_mode ~= nil then
            return eff.grayscale_mode == true
        end
    end
    if type(self.config) == "table" and type(self.config.global) == "table" then
        return self.config.global.grayscale_mode == true
    end
    return false
end

function SettingsView:_hasColorScreen()
    local dev = self.device
    if type(dev) == "table" and type(dev.hasColorScreen) == "function" then
        local ok, val = pcall(dev.hasColorScreen, dev)
        if ok then
            return val == true
        end
    end
    return false
end

function SettingsView:_getReaderSettings()
    if type(self.reader_settings) == "table" and type(self.reader_settings.setSetting) == "function" then
        return self.reader_settings
    end
    if type(self._reader_settings_sync) == "table" then
        return self._reader_settings_sync
    end
    if not (self.storage and type(self.storage.loadConfig) == "function"
        and type(self.storage.saveConfig) == "function") then
        return nil
    end
    local ReaderSettings = Util.tryRequire("reader/reader_settings")
    if type(ReaderSettings) ~= "table" or type(ReaderSettings.new) ~= "function" then
        return nil
    end
    local ok, rs = pcall(ReaderSettings.new, {
        storage = self.storage,
        storage_opts = self.storage_opts,
        api_client = self.api_client,
        device_id = self.device_id,
        device = self.device,
        screen = self.screen,
        ui_manager = self.ui_manager,
    })
    if ok and type(rs) == "table" then
        self._reader_settings_sync = rs
        return rs
    end
    return nil
end

function SettingsView:_syncProxyToApiClient()
    local auth = type(self.config) == "table" and type(self.config.auth) == "table" and self.config.auth or {}
    if type(self.diag) == "table" and type(self.diag.invalidateSecretsCache) == "function" then
        pcall(self.diag.invalidateSecretsCache, self.diag)
    end
    local api = self.api_client
    if type(api) == "table" then
        if type(api.applyAuthConfig) == "function" then
            pcall(api.applyAuthConfig, api, auth)
        elseif type(api.setProxyConfig) == "function" then
            pcall(api.setProxyConfig, api, {
                mode = auth.proxy_mode,
                url = auth.proxy_url,
                username = auth.proxy_username,
                password = auth.proxy_password,
            })
        end
        if type(api.pool) == "table" and type(api.pool.invalidateProxyProbe) == "function" then
            pcall(api.pool.invalidateProxyProbe, api.pool)
        end
    end
    if type(self.pool) == "table" and type(self.pool.invalidateProxyProbe) == "function"
        and (type(api) ~= "table" or api.pool ~= self.pool) then
        pcall(self.pool.invalidateProxyProbe, self.pool)
    end
end

function SettingsView:_getLauncherOpts()
    local opts = Util.copyTable(self.launcher_opts)
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do
            if opts[k] == nil then
                opts[k] = v
            end
        end
    end
    if opts.device == nil and self.device ~= nil then
        opts.device = self.device
    end
    if opts.storage == nil and self.storage ~= nil then
        opts.storage = self.storage
    end
    return opts
end

function SettingsView:_markDirty(refresh_mode)
    if self.embedded == true and type(self.on_dirty) == "function" then
        self.on_dirty(refresh_mode or "ui")
        return
    end
    if self.ui_manager and type(self.ui_manager.setDirty) == "function" then
        if refresh_mode == "full" then
            self.ui_manager:setDirty("all", "full")
        else
            self.ui_manager:setDirty(self, refresh_mode or "ui")
        end
    end
end

function SettingsView:_formatAccountDisplay()
    local name = self.account and self.account.username
    if type(name) ~= "string" or name == "" then
        local auth = type(self.config) == "table" and type(self.config.auth) == "table" and self.config.auth or nil
        if auth and type(auth.api_key) == "string" and auth.api_key ~= "" then
            return _("已连接（API 密钥）")
        end
        return _("未登录")
    end
    if self.account.is_admin == true then
        return name .. _("（管理员）")
    end
    return name
end

function SettingsView:_recordText(text)
    if type(text) == "string" and text ~= "" then
        self.rendered_texts[#self.rendered_texts + 1] = text
    end
end

function SettingsView:_buildAccountBlocks(content_w)
    return SettingsBlocks.buildAccountBlocks(self, content_w)
end

function SettingsView:_buildDisplayBlocks(content_w)
    return SettingsBlocks.buildDisplayBlocks(self, content_w)
end

function SettingsView:_buildPluginBlocks(content_w)
    return SettingsBlocks.buildPluginBlocks(self, content_w)
end

function SettingsView:_paginateBlocks(blocks, body_h)
    local pages = {}
    local cur_page = {}
    local cur_h = 0
    local budget = math.max(120, body_h)

    for i = 1, #blocks do
        local blk = blocks[i]
        local h = tonumber(blk.estimated_h) or 64
        if type(blk.widget) == "table" and type(blk.widget.getSize) == "function" then
            local ok_sz, wsz = pcall(blk.widget.getSize, blk.widget)
            if ok_sz and type(wsz) == "table" and tonumber(wsz.h) and wsz.h > h then
                h = math.ceil(wsz.h)
            end
        end
        local gap = (#cur_page > 0) and 6 or 0
        if #cur_page > 0 and (cur_h + gap + h) > budget then
            pages[#pages + 1] = cur_page
            cur_page = { blk }
            cur_h = h
        else
            cur_page[#cur_page + 1] = blk
            cur_h = cur_h + gap + h
        end
    end
    if #cur_page > 0 then
        pages[#pages + 1] = cur_page
    end
    if #pages == 0 then
        pages[1] = {}
    end
    return pages
end

function SettingsView:_freeTransientTree()
    local freed = {}
    local function safeFreeWidget(w)
        if type(w) ~= "table" or freed[w] then
            return
        end
        freed[w] = true
        if type(w.free) == "function" then
            pcall(w.free, w)
        end
    end

    local root = self[1]
    local root_has_free = type(root) == "table" and type(root.free) == "function"
    local visible_widgets = {}
    if root_has_free and type(self._visible_blocks) == "table" then
        for i = 1, #self._visible_blocks do
            local blk = self._visible_blocks[i]
            if type(blk) == "table" and type(blk.widget) == "table" then
                visible_widgets[blk.widget] = true
            end
        end
    end

    if type(self._all_page_blocks) == "table" then
        for i = 1, #self._all_page_blocks do
            local blk = self._all_page_blocks[i]
            if type(blk) == "table" and type(blk.widget) == "table" then
                if not (root_has_free and visible_widgets[blk.widget]) then
                    safeFreeWidget(blk.widget)
                end
            end
        end
    end

    if root_has_free then
        safeFreeWidget(root)
    end
    self._all_page_blocks = nil
    self._visible_blocks = nil
    self[1] = nil
end

function SettingsView:_clampFocusSelection()
    local layout = self.layout
    if type(layout) ~= "table" or #layout == 0 then
        self.selected = { x = 1, y = 1 }
        return
    end
    local cur_y = (type(self.selected) == "table" and tonumber(self.selected.y)) or 1
    local cur_x = (type(self.selected) == "table" and tonumber(self.selected.x)) or 1
    cur_y = math.max(1, math.min(#layout, math.floor(cur_y)))
    local row = layout[cur_y]
    if type(row) ~= "table" or #row == 0 then
        cur_y = 1
        row = layout[1]
    end
    local max_x = (type(row) == "table" and #row > 0) and #row or 1
    cur_x = math.max(1, math.min(max_x, math.floor(cur_x)))
    self.selected = { x = cur_x, y = cur_y }
end

function SettingsView:rebuild()
    self:_freeTransientTree()
    self.metrics = self.theme.getScreenMetrics(self.screen)
    local view_w, view_h = self:_resolveViewportSize()
    if self.theme.newGeom then
        local ox = self.dimen and self.dimen.x or 0
        local oy = self.dimen and self.dimen.y or 0
        self.dimen = self.theme.newGeom(ox, oy, view_w, view_h)
    else
        self.dimen = {
            x = self.dimen and self.dimen.x or 0,
            y = self.dimen and self.dimen.y or 0,
            w = view_w,
            h = view_h,
        }
    end

    self.rendered_texts = {}
    local ts = self.text_scale
    local pad = 16
    local content_w = math.max(200, view_w - pad * 2)

    if self.embedded then
        self._back_button = nil
        self._header_widget = nil
    else
        local back_fn = function()
            self:onClose()
        end
        local back_label = _("← 返回")
        local title_label = _("设置")
        self._back_button = self.theme.MonoButton:new{
            text = back_label,
            bordersize = self.theme.BORDER_THIN,
            text_scale = ts,
            show_parent = self,
            callback = back_fn,
        }
        self._header_widget = self.theme.MonoHeader:new{
            title = title_label,
            left_text = back_label,
            left_button = self._back_button,
            on_back = back_fn,
            back_callback = back_fn,
            width = view_w,
            text_scale = ts,
            show_parent = self,
        }
        self:_recordText(title_label)
    end

    if self.show_top_actions then
        local action_gap = 12
        local left_w = math.max(80, math.floor((content_w - action_gap) / 2))
        local right_w = math.max(80, content_w - action_gap - left_w)
        local action_h = math.max(
            44,
            math.floor(48 * ts + 0.5),
            self.theme.lineHeight and (self.theme.lineHeight(self.theme.scaleFont(16, ts), true) + 18) or 0
        )
        local search_label = _("搜索漫画")
        local exit_label = _("退出 MangaAlpha")
        self:_recordText(search_label)
        self:_recordText(exit_label)
        self._search_action_button = self.theme.MonoButton:new{
            text = search_label,
            width = left_w,
            height = action_h,
            bordersize = self.theme.BORDER_THIN,
            bold = true,
            text_scale = ts,
            show_parent = self,
            callback = function()
                if type(self.on_open_search) == "function" then
                    self.on_open_search(self)
                end
            end,
        }
        self._exit_app_button = self.theme.MonoButton:new{
            text = exit_label,
            width = right_w,
            height = action_h,
            bordersize = self.theme.BORDER_THICK,
            bold = true,
            text_scale = ts,
            show_parent = self,
            callback = function()
                if type(self.on_exit_app) == "function" then
                    self.on_exit_app(self)
                end
            end,
        }
        self._action_buttons = { self._search_action_button, self._exit_app_button }
    else
        self._search_action_button = nil
        self._exit_app_button = nil
        self._action_buttons = nil
    end

    self._tab_buttons = {}
    local n_tabs = #SettingsView.PAGES
    local base_tab_w = math.floor(view_w / n_tabs)
    local tab_rem = view_w - base_tab_w * n_tabs
    for i = 1, n_tabs do
        local page_key = SettingsView.PAGES[i]
        local label = SettingsView.getPageLabel(page_key)
        local is_active = (self.current_page == page_key)
        self:_recordText(label)
        self._tab_buttons[i] = self.theme.MonoButton:new{
            text = label,
            inverted = is_active,
            selected = is_active,
            active = is_active,
            bold = is_active,
            width = base_tab_w + (i <= tab_rem and 1 or 0),
            bordersize = self.theme.BORDER_THIN,
            text_scale = ts,
            show_parent = self,
            callback = function()
                self:setPage(page_key)
            end,
        }
    end

    local blocks
    if self.current_page == "account" then
        blocks = self:_buildAccountBlocks(content_w)
    elseif self.current_page == "display" then
        blocks = self:_buildDisplayBlocks(content_w)
    else
        blocks = self:_buildPluginBlocks(content_w)
    end
    self._all_page_blocks = blocks

    local header_h = self._header_widget
        and (Util.measureWidgetHeight(self._header_widget, math.floor(56 * ts)) + self.theme.BORDER_THIN) or 0
    local actions_h = 0
    if self._action_buttons and #self._action_buttons > 0 then
        actions_h = Util.measureWidgetHeight(self._action_buttons[1], math.floor(48 * ts)) + 16 + self.theme.BORDER_THIN
    end
    local tab_h = (self._tab_buttons[1]
        and Util.measureWidgetHeight(self._tab_buttons[1], math.floor(44 * ts))
        or math.floor(44 * ts)) + self.theme.BORDER_THICK
    local footer_lh = self.theme.lineHeight and self.theme.lineHeight(self.theme.scaleFont(13, ts), false)
        or math.ceil(self.theme.scaleFont(13, ts) * 1.4)
    local footer_h = footer_lh + 20 + self.theme.BORDER_THIN
    self._footer_h = footer_h
    self._footer_top_y = view_h - footer_h
    local body_pad_v = 24
    local chrome_h = header_h + actions_h + tab_h + footer_h + body_pad_v
    local avail_body_h = math.max(120, view_h - chrome_h)
    self._sub_pages = self:_paginateBlocks(blocks, avail_body_h)
    if #self._sub_pages > 1 then
        local pager_reserve = math.max(46, math.floor(52 * ts)) + 6
        self._sub_pages = self:_paginateBlocks(blocks, math.max(120, avail_body_h - pager_reserve))
    end
    if self._sub_page < 1 then
        self._sub_page = 1
    elseif self._sub_page > #self._sub_pages then
        self._sub_page = #self._sub_pages
    end

    if #self._sub_pages > 1 then
        self._sub_pager_buttons = {
            prev = self.theme.MonoButton:new{
                text = _("上一页"),
                enabled = self._sub_page > 1,
                bordersize = self.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:onPrevSubPage()
                end,
            },
            next = self.theme.MonoButton:new{
                text = _("下一页"),
                enabled = self._sub_page < #self._sub_pages,
                bordersize = self.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:onNextSubPage()
                end,
            },
        }
    else
        self._sub_pager_buttons = nil
    end

    local visible_blocks = self._sub_pages[self._sub_page] or {}
    self._visible_blocks = visible_blocks
    self.footer_hint = self:_getFooterHint()
    self:_recordText(self.status_text or self.footer_hint)
    self[1] = Util.buildRootTree(self, visible_blocks)
    self.layout = self:getFocusLayout()
    self:_clampFocusSelection()
    if type(self.on_rebuild) == "function" then
        self.on_rebuild(self)
    end
end

-- ============================================================================
-- Public Testable Actions & Lifecycle Methods
-- ============================================================================

function SettingsView:setPage(page_key)
    if not VALID_PAGES[page_key] then
        return false, "invalid_page"
    end
    self.current_page = page_key
    self._sub_page = 1
    if page_key == "plugin" then
        self.storage_usage = self:computeStorageUsage()
    end
    self:rebuild()
    self:_markDirty("ui")
    return true
end

function SettingsView:onNextSubPage()
    if self._sub_page < #self._sub_pages then
        self._sub_page = self._sub_page + 1
        self:rebuild()
        self:_markDirty("ui")
    end
    return true
end

function SettingsView:onPrevSubPage()
    if self._sub_page > 1 then
        self._sub_page = self._sub_page - 1
        self:rebuild()
        self:_markDirty("ui")
    end
    return true
end

function SettingsView:onPrevPage()
    return self:onPrevSubPage()
end

function SettingsView:onNextPage()
    return self:onNextSubPage()
end

-- ============================================================================
-- Theme Polarity, Server Offload Readouts & Remote Control Status
-- ============================================================================

function SettingsView:setThemeMode(mode)
    if not VALID_THEME_MODES[mode] then
        return false, "invalid_theme_mode"
    end
    local cfg = self:_loadConfigSafe()
    local node = self.storage.ensureDeviceNode(cfg, self.device_id, self.hardware_profile)
    node.device_prefs.theme_mode = mode
    cfg.display.theme_mode = mode
    local ok, err = self.storage.saveConfig(cfg, self.storage_opts)
    if not ok then
        self.status_text = _("保存界面主题失败：") .. Util.sanitizeUiText(err, self.diag, cfg.auth)
        self:rebuild()
        return false, err
    end
    local rs = self:_getReaderSettings()
    if rs and type(rs.setSetting) == "function" then
        pcall(rs.setSetting, rs, "device", nil, "theme_mode", mode)
    end
    self.theme.setThemeMode(mode, self.screen)
    self.config = cfg
    self.device_prefs = self:_extractDevicePrefs(cfg)
    self.status_text = _("界面主题已切换为：") .. self.theme.getThemeModeLabel(mode)
    self:rebuild()
    self:_markDirty("full")
    if type(self.on_theme_changed) == "function" then
        self.on_theme_changed(mode, self)
    end
    if type(self.on_prefs_changed) == "function" then
        self.on_prefs_changed("theme_mode", mode, Util.copyTable(self.device_prefs))
    elseif type(self.on_display_changed) == "function" then
        self.on_display_changed(Util.copyTable(self.device_prefs))
    end
    return true, nil
end

function SettingsView:getOffloadCapabilities()
    return OffloadClient.resolveClientCapabilities(self.api_client)
end

function SettingsView:getServerOffloadConfig()
    return SettingsView.normalizeOffloadConfig(self.device_prefs and self.device_prefs.server_offload)
end

function SettingsView:formatOffloadStatusText(caps, offload_cfg)
    local c = type(caps) == "table" and caps or self:getOffloadCapabilities()
    local cfg = SettingsView.normalizeOffloadConfig(offload_cfg ~= nil and offload_cfg or self:getServerOffloadConfig())
    if c.offload_enabled ~= true then
        return _("旧版服务端 / 未开启（本机渲染）")
    end
    if cfg.mode == "off" then
        return _("服务端支持 · 当前生效：关闭（本机渲染）")
    end
    if cfg.mode == "auto" then
        local auto_preset = (self:_hasColorScreen() and not self:_isGrayscaleMode()) and _("平衡") or _("锐利黑白")
        return I18n.f("服务端支持 · 当前生效：自动（%s）", auto_preset)
    end
    return I18n.f("服务端支持 · 当前生效：%s", _(OFFLOAD_MODE_LABELS[cfg.mode] or tostring(cfg.mode)))
end

function SettingsView:isRemoteControlEnabled()
    return type(self.config) == "table"
        and type(self.config.plugin) == "table"
        and self.config.plugin.remote_control_enabled == true
end

function SettingsView:_getHostUI()
    if type(self.ui) == "table" then
        return self.ui
    end
    if type(self.plugin) == "table" and type(self.plugin.ui) == "table" then
        return self.plugin.ui
    end
    return nil
end

function SettingsView:getInspectorStatus()
    local status = RemoteControl.getInspectorStatus(self:_getHostUI(), self.remote_control_opts)
    self._inspector_status = status
    return status, RemoteControl.formatStatusText(status)
end

-- Explicit user-triggered start/stop of official KOReader :8080 HTTP Inspector (zero autostart mutation).
function SettingsView:toggleInspectorServer()
    local ok, status, err = RemoteControl.toggleInspectorServer(self:_getHostUI(), self.remote_control_opts)
    self._inspector_status = status
    if ok then
        self.status_text = _("8080 远程服务：") .. Util.translateInspectorStatus(RemoteControl.formatStatusText(status))
    else
        self.status_text = _("切换 8080 远程服务失败：") .. Util.sanitizeUiText(err or "unavailable", self.diag, self.config.auth)
    end
    self:rebuild()
    self:_markDirty("ui")
    return ok, status, err
end

function SettingsView:importUsbAuth()
    if not self.usb_auth or type(self.usb_auth.scanAndImport) ~= "function" then
        return { imported = false, error = "usb_auth_unavailable" }
    end

    local scan_opts = Util.copyTable(self.usb_auth_opts)
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do
            if scan_opts[k] == nil then
                scan_opts[k] = v
            end
        end
    end
    scan_opts.storage = self.storage
    if scan_opts.plugin_dir == nil and self.plugin_dir ~= nil then
        scan_opts.plugin_dir = self.plugin_dir
    end

    local res = self.usb_auth.scanAndImport(scan_opts)
    if type(res) == "table" and res.imported and type(res.auth) == "table" then
        self.config = self:_loadConfigSafe()
        if type(self.diag) == "table" and type(self.diag.invalidateSecretsCache) == "function" then
            pcall(self.diag.invalidateSecretsCache, self.diag)
        end
        if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
            self.api_client:applyAuthConfig(res.auth)
        end
        if res.removed then
            self.status_text = _("已导入 mangaalpha.txt 并销毁原文件")
        else
            self.status_text = _("已导入 mangaalpha.txt（请手动移除原文件）")
        end
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_auth_changed) == "function" then
            self.on_auth_changed("usb_import", Util.copyTable(self.config.auth))
        end
    else
        local reason = type(res) == "table" and res.error or "not_found"
        self.status_text = I18n.f("未找到有效配对文件（%s）", Util.sanitizeUiText(reason, self.diag, self.config.auth))
        self:rebuild()
        self:_markDirty("ui")
    end
    return res
end

function SettingsView:_bestEffortFlushOutbox(on_done)
    local finished = false
    local function finish(ok, summary)
        if finished then
            return
        end
        finished = true
        on_done(ok == true, summary)
    end

    if self.api_client and type(self.api_client.flushProgressOutbox) == "function" then
        local ok_call, call_err = pcall(
            self.api_client.flushProgressOutbox,
            self.api_client,
            self.storage,
            self.storage_opts,
            function(flush_ok, summary)
                finish(flush_ok, summary)
            end
        )
        if not ok_call then
            finish(false, call_err)
        end
    else
        finish(false, nil)
    end
end

function SettingsView:switchServer(cb)
    self:_bestEffortFlushOutbox(function(flushed, summary)
        if type(self.on_switch_server) == "function" then
            self.on_switch_server({
                reason = "switch_server",
                flushed = flushed,
                summary = summary,
            })
        end
        if type(cb) == "function" then
            cb(true, { flushed = flushed, summary = summary })
        end
    end)
    return true
end

function SettingsView:triggerFullRefresh()
    self.status_text = _("已执行全屏刷新清除残影")
    self:rebuild()
    self:_markDirty("full")
    if type(self.on_full_refresh) == "function" then
        self.on_full_refresh("full")
    end
    return true
end

function SettingsView:installNickelMenu()
    if not self.launcher or type(self.launcher.installNickelMenu) ~= "function" then
        return false, "launcher_unavailable"
    end
    local ok, err = self.launcher.installNickelMenu(self:_getLauncherOpts())
    if ok then
        self.status_text = _("已安装 Kobo NickelMenu 直达入口（重启 Kobo 后生效）")
    else
        self.status_text = _("安装 NickelMenu 入口失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth)
    end
    self:rebuild()
    self:_markDirty("ui")
    return ok, err
end

function SettingsView:uninstallNickelMenu()
    if not self.launcher or type(self.launcher.uninstallNickelMenu) ~= "function" then
        return false, "launcher_unavailable"
    end
    local ok, err = self.launcher.uninstallNickelMenu(self:_getLauncherOpts())
    if ok then
        self.status_text = _("已卸载 Kobo NickelMenu 直达入口")
    else
        self.status_text = _("卸载 NickelMenu 入口失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth)
    end
    self:rebuild()
    self:_markDirty("ui")
    return ok, err
end

function SettingsView:exitToKoreader()
    if self.launcher and type(self.launcher.resolveExitAction) == "function" then
        self.launcher.resolveExitAction({ switch_to_koreader = true })
    end
    if type(self.on_exit_to_koreader) == "function" then
        self.on_exit_to_koreader()
    end
    return true
end

function SettingsView:computeStorageUsage()
    local empty = {
        covers_bytes = 0,
        covers_files = 0,
        epub_temp_bytes = 0,
        epub_temp_files = 0,
        cache_bytes = 0,
        cache_files = 0,
        downloads_bytes = 0,
        downloads_files = 0,
    }
    if not self.storage or type(self.storage.getZones) ~= "function" then
        return empty
    end
    local ok_zones, zones = pcall(self.storage.getZones, self.storage_opts)
    if not ok_zones or type(zones) ~= "table" then
        return empty
    end
    local covers_b, covers_f = Util.measureDir(zones.covers)
    local epub_b, epub_f = Util.measureDir(zones.epub_temp)
    local cache_b, cache_f = Util.measureDir(zones.cache)
    local dl_b, dl_f = Util.measureDir(zones.downloads)
    local OfflineStore = Util.tryRequire("offline/offline_store")
    if type(OfflineStore) == "table" then
        local root_fn = OfflineStore.getRootDir or OfflineStore.getOfflineRoot
        if type(root_fn) == "function" then
            local ok_off, off_root = pcall(root_fn, self.storage_opts)
            if ok_off and type(off_root) == "string" and off_root ~= "" and off_root ~= zones.downloads then
                local off_b, off_f = Util.measureDir(off_root)
                dl_b = dl_b + off_b
                dl_f = dl_f + off_f
            end
        end
    end
    return {
        covers_bytes = covers_b,
        covers_files = covers_f,
        epub_temp_bytes = epub_b,
        epub_temp_files = epub_f,
        cache_bytes = cache_b,
        cache_files = cache_f,
        downloads_bytes = dl_b,
        downloads_files = dl_f,
    }
end

function SettingsView:getSize()
    local view_w, view_h = self:_resolveViewportSize()
    if self.theme and type(self.theme.newGeom) == "function" then
        return self.theme.newGeom(0, 0, view_w, view_h)
    end
    return { x = 0, y = 0, w = view_w, h = view_h }
end

function SettingsView:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local view_w, view_h = self:_resolveViewportSize()
    if self.theme and type(self.theme.newGeom) == "function" then
        self.dimen = self.theme.newGeom(rx, ry, view_w, view_h)
    else
        self.dimen = { x = rx, y = ry, w = view_w, h = view_h }
    end

    if type(self[1]) == "table" and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, rx, ry)
        return
    end
    Util.paintFallback(self, bb, rx, ry, view_w, view_h)
end

function SettingsView:_dispatchGesture(ev, is_hold)
    return Util.dispatchGesture(self, ev, is_hold)
end

function SettingsView:onTap(ges, maybe_ges)
    return self:_dispatchGesture(Util.extractGesture(ges, maybe_ges), false)
end

-- KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function SettingsView:onTapSelect(arg, ges)
    return self:onTap(Util.extractGesture(arg, ges))
end

function SettingsView:onHold(ges, maybe_ges)
    return self:_dispatchGesture(Util.extractGesture(ges, maybe_ges), true)
end

function SettingsView:onHoldSelect(arg, ges)
    return self:onHold(Util.extractGesture(arg, ges))
end

function SettingsView:getFocusLayout()
    local rows = {}

    if not self.embedded then
        local before_hdr = #rows
        if self._header_widget and type(self._header_widget.getFocusLayout) == "function" then
            Util.appendNonEmptyRows(rows, self._header_widget:getFocusLayout())
        elseif self._header_widget and self._header_widget.back_button then
            rows[#rows + 1] = { self._header_widget.back_button }
        end
        if #rows == before_hdr and self._back_button then
            rows[#rows + 1] = { self._back_button }
        end
    end

    if self.show_top_actions and type(self._action_buttons) == "table" and #self._action_buttons > 0 then
        local action_row = {}
        for i = 1, #self._action_buttons do
            action_row[#action_row + 1] = self._action_buttons[i]
        end
        if #action_row > 0 then
            rows[#rows + 1] = action_row
        end
    end

    if type(self._tab_buttons) == "table" and #self._tab_buttons > 0 then
        local tab_row = {}
        for i = 1, #self._tab_buttons do
            tab_row[#tab_row + 1] = self._tab_buttons[i]
        end
        if #tab_row > 0 then
            rows[#rows + 1] = tab_row
        end
    end

    local visible = self._visible_blocks or {}
    for i = 1, #visible do
        Util.appendNonEmptyRows(rows, visible[i].focus_rows)
    end

    if self._sub_pager_buttons then
        local pager_row = {}
        if self._sub_pager_buttons.prev then
            pager_row[#pager_row + 1] = self._sub_pager_buttons.prev
        end
        if self._sub_pager_buttons.next then
            pager_row[#pager_row + 1] = self._sub_pager_buttons.next
        end
        if #pager_row > 0 then
            rows[#rows + 1] = pager_row
        end
    end

    return rows
end

function SettingsView:onSuspend()
    if self._updater_dialog and type(self._updater_dialog.onSuspend) == "function" then
        pcall(self._updater_dialog.onSuspend, self._updater_dialog)
    end
    local rs = self._reader_settings_sync
    if type(rs) == "table" then
        if type(rs._cancelSyncTimer) == "function" then
            pcall(rs._cancelSyncTimer, rs)
        end
        if type(rs.close) == "function" then
            pcall(rs.close, rs)
        end
    end
    return nil
end

function SettingsView:onClose()
    if self._updater_dialog and type(self._updater_dialog.close) == "function" then
        pcall(self._updater_dialog.close, self._updater_dialog)
        self._updater_dialog = nil
    end
    if self._active_dialog and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self._active_dialog)
        self._active_dialog = nil
    end
    self:onCloseWidget()
    if not self.embedded and self.ui_manager and type(self.ui_manager.close) == "function" then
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

function SettingsView:onCloseWidget()
    self._closed = true
    if self._updater_dialog and type(self._updater_dialog.close) == "function" then
        pcall(self._updater_dialog.close, self._updater_dialog)
        self._updater_dialog = nil
    end
    if type(self._reader_settings_sync) == "table" and type(self._reader_settings_sync.close) == "function" then
        pcall(self._reader_settings_sync.close, self._reader_settings_sync)
    end
    self._reader_settings_sync = nil
    self:_freeTransientTree()
end

SettingsActions.attach(SettingsView, {
    Util = Util,
    OffloadClient = OffloadClient,
    VALID_DENSITIES = VALID_DENSITIES,
    OFFLOAD_MODE_LABELS = OFFLOAD_MODE_LABELS,
})

return SettingsView
