--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1:1 Android E-Ink 4-stage 5-Tab online-only bookshelf shell:
- 0ms offline-first open (NEVER gates construction on NetworkMgr:runWhenConnected/runWhenOnline);
- 100% online bookshelf (NEVER scans local device books, UD-05), with clean
  `offline_shelf_provider` seam for future offline downloads;
- 5 Tabs: Home (recent/continue), Library (library/4-sort/merge_bangumi/search),
  Collections (L1/L2), ReadLists (L1/L2), History;
- Hidden disk cover cache under `Storage.getCoverCachePath` (`cache/covers/`, NEVER `/tmp`),
  prefetch lane scheduling, immediate cancellation + generation guard on navigation,
  bounded retry on HTTP 503 / empty body, explicit Blitbuffer `:free()` (§1.1, §1.3, §1.4);
- Periodic full refresh (`shelf_full_refresh_every`), PgFwd/PgBack hardware keys,
  zero-empty-row FocusManager layout, and NickelMenu/KUAL exit routing.
--]]--

-- INVARIANT(§1.1, §1.3, §1.4, §1.6)

local ShellFallbacks = require("ui/shell_fallbacks")
local ShellCatalogIO = require("ui/shell_catalog_io")
local ShellSubviews = require("ui/shell_subviews")
local DetailHelpers = require("ui/detail_helpers")
local OffloadClient = require("reader/offload_client")
local RemoteControl = require("remote_control")
local I18n = require("ui/i18n")

local H = ShellFallbacks.H
local UIUtil = DetailHelpers.Util
local StatusBarWidget = DetailHelpers.StatusBarWidget
local _ = H.resolveGettext()
local BaseWidget = ShellFallbacks.resolveBaseClass()
local FallbackTheme = ShellFallbacks.FallbackTheme
local FallbackWidgets = ShellFallbacks.FallbackWidgets
local FallbackModalSheet = ShellFallbacks.FallbackModalSheet

-- Bounded retry policy for deferred cover generation (HTTP 503 or empty body).
local COVER_RETRY_MAX_DEFAULT = 2
local COVER_RETRY_DELAYS_DEFAULT = { 0.5, 1.5 }

-- ============================================================================
-- EinkShell Class & Locked Constants
-- ============================================================================

local EinkShell = BaseWidget:extend{
    name = "mangaalpha_eink_shell",
    covers_fullscreen = true,
}

EinkShell.TABS = { "home", "library", "collections", "readlists", "history", "settings" }
EinkShell.TAB_ICONS = {
    home = "home",
    library = "library",
    collections = "collections",
    readlists = "readlists",
    history = "history",
    settings = "settings",
}
EinkShell.TAB_LABELS = {
    home = "首页",
    library = "书库",
    collections = "收藏",
    readlists = "列表",
    history = "历史",
    settings = "设置",
}
EinkShell.HOME_MODES = { "recent", "continue" }
EinkShell.SORT_OPTIONS = {
    { key = "lastModifiedDate,desc", label = "最近更新" },
    { key = "createdDate,desc", label = "最新入库" },
    { key = "metadata.titleSort,asc", label = "标题" },
    { key = "bgmRank,asc", label = "Bangumi 排名" },
}

function EinkShell.getTabLabel(tab_id)
    return _(EinkShell.TAB_LABELS[tab_id] or tab_id)
end

function EinkShell.getSortOptions()
    local out = {}
    for i = 1, #EinkShell.SORT_OPTIONS do
        local opt = EinkShell.SORT_OPTIONS[i]
        out[i] = { key = opt.key, label = _(opt.label) }
    end
    return out
end

local function isValidSortKey(key)
    if type(key) ~= "string" then
        return false
    end
    for i = 1, #EinkShell.SORT_OPTIONS do
        if EinkShell.SORT_OPTIONS[i].key == key then
            return true
        end
    end
    return false
end

-- Custom :new MUST invoke InputContainer/FocusManager:_init()
-- so _ordered_touch_zones and ges_events are initialized before any blank-area tap.
function EinkShell:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    if type(o._init) == "function" then
        o:_init()
    end
    o._ordered_touch_zones = o._ordered_touch_zones or {}
    o._zones = o._zones or {}
    o.ges_events = o.ges_events or {}
    o.key_events = o.key_events or {}
    if not o._initialized then
        o:init()
    end
    return o
end

function EinkShell.open(opts)
    local shell = EinkShell:new(opts)
    local ui_mgr = shell:_getUIManager()
    if ui_mgr and type(ui_mgr.show) == "function" then
        ui_mgr:show(shell)
    end
    return shell
end

-- ============================================================================
-- Dependency Resolvers & Configuration Loading
-- ============================================================================

function EinkShell:_getUIManager()
    if self.ui_manager ~= nil then
        return self.ui_manager or nil
    end
    return H.safeRequire("ui/uimanager")
end

function EinkShell:_getDevice()
    if self.device ~= nil then
        return self.device or nil
    end
    return H.safeRequire("device")
end

function EinkShell:_getScreen()
    if type(self.screen) ~= "nil" then
        return self.screen or nil
    end
    local dev = self:_getDevice()
    if type(dev) == "table" and type(dev.screen) ~= "nil" and dev.screen ~= false then
        return dev.screen
    end
    return nil
end

function EinkShell:_getNetworkMgr()
    if self.network_mgr ~= nil then
        return self.network_mgr or nil
    end
    return H.safeRequire("ui/network/manager")
end

function EinkShell:_resolveDeviceId()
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
    if raw == nil then
        local dev = self:_getDevice()
        if type(dev) == "table" and type(dev.model) == "string" and dev.model ~= "" then
            raw = dev.model
        end
    end
    local clean = OffloadClient.sanitizeDeviceId(raw, "default-device")
    return clean
end

local function isLoopbackServerUrl(url)
    if type(url) ~= "string" or url == "" then
        return false
    end
    local authority = url:match("^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]+)")
    if not authority then
        return false
    end
    local hostport = authority:match("^.*@([^@]+)$") or authority
    local host = hostport:match("^%[([^%]]+)%]") or hostport:match("^([^:]+)") or ""
    host = string.lower(host)
    return host == "127.0.0.1" or host == "localhost" or host == "::1"
end

function EinkShell:_isNetworkConnected()
    -- Loopback servers (127.0.0.1 / localhost / ::1 — e.g. Android adb reverse, Termux,
    -- USB-tethered Kobo tunnels) are kernel-local and reachable regardless of Wi-Fi state.
    if isLoopbackServerUrl(self.auth and self.auth.server_url) then
        return true
    end
    -- Passive connectivity check ONLY on shell open; NEVER trigger runWhenOnline.
    local net_mgr = self:_getNetworkMgr()
    if type(net_mgr) == "table" and type(net_mgr.isConnected) == "function" then
        local ok, connected = pcall(net_mgr.isConnected, net_mgr)
        if ok then
            return connected == true
        end
    end
    return false
end

function EinkShell:_loadConfigAndPrefs(restore_shelf_state)
    local cfg = {
        auth = { server_url = "", api_key = "", insecure_tls = false },
        global = {},
        devices = {},
        series = {},
    }
    if self._storage and type(self._storage.loadConfig) == "function" then
        local ok, loaded = pcall(self._storage.loadConfig, self.storage_opts)
        if ok and type(loaded) == "table" then
            cfg = loaded
        end
    end

    local auth = type(self._explicit_auth) == "table" and self._explicit_auth or (type(cfg.auth) == "table" and cfg.auth or {})
    self.auth = {
        server_url = type(auth.server_url) == "string" and auth.server_url or "",
        api_key = type(auth.api_key) == "string" and auth.api_key or "",
        username = (type(auth.username) == "string" and auth.username ~= "") and auth.username or nil,
        insecure_tls = auth.insecure_tls == true,
        proxy_mode = type(auth.proxy_mode) == "string" and auth.proxy_mode or nil,
        proxy_url = type(auth.proxy_url) == "string" and auth.proxy_url or nil,
        proxy_username = type(auth.proxy_username) == "string" and auth.proxy_username or nil,
        proxy_password = type(auth.proxy_password) == "string" and auth.proxy_password or nil,
    }

    local dev_node = type(cfg.devices) == "table" and cfg.devices[self.device_id] or nil
    local prefs = (type(dev_node) == "table" and type(dev_node.device_prefs) == "table") and dev_node.device_prefs or {}

    self.grid_density = (type(prefs.grid_density) == "string" and prefs.grid_density ~= "") and prefs.grid_density or "standard"
    self.text_scale = self._theme.clampTextScale(prefs.text_scale ~= nil and prefs.text_scale or 1.0)
    self.icon_label_mode = (type(self._theme.normalizeIconLabelMode) == "function")
        and self._theme.normalizeIconLabelMode(prefs.icon_label_mode)
        or ((prefs.icon_label_mode == "icon_only") and "icon_only" or "icon_text")
    self.theme_mode = UIUtil.resolveConfigThemeMode(cfg, self.device_id, self._theme)
    if self._theme and type(self._theme.setThemeMode) == "function" then
        self._theme.setThemeMode(self.theme_mode, self:_getScreen())
    end
    if type(prefs.language) == "string" and prefs.language ~= "" then
        self.language_mode = I18n.setLanguageMode(prefs.language)
    else
        self.language_mode = I18n.getLanguageMode()
    end
    if self._explicit_remote_control ~= nil then
        self.remote_control_enabled = (self._explicit_remote_control == true)
    else
        local plugin_cfg = type(cfg.plugin) == "table" and cfg.plugin or nil
        self.remote_control_enabled = (plugin_cfg ~= nil and plugin_cfg.remote_control_enabled == true)
    end
    local raw_refresh = prefs.shelf_full_refresh_every
    if raw_refresh == nil then
        raw_refresh = prefs.auto_full_refresh_pages
    end
    local refresh_n = tonumber(raw_refresh)
    if refresh_n == nil then
        refresh_n = 5
    else
        refresh_n = math.max(0, math.floor(refresh_n))
    end
    self.shelf_full_refresh_every = refresh_n
    self.lockscreen_manga_cover = (prefs.lockscreen_manga_cover ~= false)
    self.keep_wifi_alive = (prefs.keep_wifi_alive ~= false)
    self.exit_to_native = (prefs.exit_to_native ~= false)

    if restore_shelf_state then
        if self.initial_home_mode == nil and (prefs.home_mode == "recent" or prefs.home_mode == "continue") then
            self.home_mode = prefs.home_mode
        end
        if self.initial_sort_key == nil and isValidSortKey(prefs.sort_key) then
            self.sort_key = prefs.sort_key
        end
        if type(prefs.selected_library_id) == "string"
            and prefs.selected_library_id ~= ""
            and prefs.selected_library_id ~= "all" then
            self.selected_library_id = prefs.selected_library_id
        else
            self.selected_library_id = nil
        end
        if type(prefs.merge_bangumi) == "boolean" then
            self.merge_bangumi = prefs.merge_bangumi
        end
    end
    return cfg
end

function EinkShell:_persistShelfState()
    if not self._storage
        or type(self._storage.loadConfig) ~= "function"
        or type(self._storage.ensureDeviceNode) ~= "function"
        or type(self._storage.saveConfig) ~= "function" then
        return false
    end
    local ok = pcall(function()
        local cfg = self._storage.loadConfig(self.storage_opts)
        local node = self._storage.ensureDeviceNode(cfg, self.device_id)
        node.device_prefs.merge_bangumi = (self.merge_bangumi == true)
        node.device_prefs.selected_library_id = self.selected_library_id or ""
        node.device_prefs.sort_key = self.sort_key
        node.device_prefs.home_mode = self.home_mode
        self._storage.saveConfig(cfg, self.storage_opts)
    end)
    return ok == true
end

function EinkShell:_hasValidAuth()
    return type(self.auth) == "table"
        and H.trim(self.auth.server_url) ~= ""
        and H.trim(self.auth.api_key) ~= ""
end

-- ============================================================================
-- Lifecycle Initialization
-- ============================================================================

function EinkShell:init()
    if self._initialized then
        return
    end
    self._initialized = true

    self._raw_theme = self.theme
    self._raw_widgets = self.widgets
    self._raw_modal_sheet = self.modal_sheet
    self._theme = H.resolveProxy(self.theme, "ui/theme", FallbackTheme)
    self._widgets = H.resolveProxy(self.widgets, "ui/widgets", FallbackWidgets)
    self._modal = H.resolveProxy(self.modal_sheet, "ui/modal_sheet", FallbackModalSheet)
    self._storage = self.storage or H.safeRequire("storage")
    self._usb_auth = self.usb_auth or H.safeRequire("usb_auth")
    self._launcher = self.launcher or H.safeRequire("launcher")
    self._http_worker = self.http_worker or H.safeRequire("http_worker")
    self._diag = self.diag
    if self.storage_opts == nil and type(self.plugin) == "table" and self.plugin.storage_opts ~= nil then
        self.storage_opts = self.plugin.storage_opts
    end
    self._explicit_auth = self.auth
    self._explicit_remote_control = (type(self.remote_control_enabled) == "boolean")
        and self.remote_control_enabled or nil

    self.device_id = self:_resolveDeviceId()
    self._closed = false
    self._exited = false
    self._suspended = false
    self._closing_for_reader = false
    self._shell_closed_notified = false
    self._status_clock_scheduled = false
    self._status_clock_cb = nil
    self._wifi_keepalive = nil
    self._embedded_settings = nil
    self._cloud_settings_pulled = false
    self._request_gen = 0
    self._active_list_task_id = nil
    self._inflight_cover_tasks = {}
    self._inflight_cover_paths = {}
    self._pending_retry_timers = {}
    self._transient_widgets = {}
    self._pending_refresh_mode = nil
    self._cover_retry_max = tonumber(self.cover_retry_max) or COVER_RETRY_MAX_DEFAULT
    self._cover_retry_delays = type(self.cover_retry_delays) == "table" and self.cover_retry_delays or COVER_RETRY_DELAYS_DEFAULT

    -- Shelf navigation state
    self.mode = "shelf"
    self.active_tab = self.initial_tab or "home"
    self.home_mode = self.initial_home_mode or "recent"
    self.sort_key = self.initial_sort_key or EinkShell.SORT_OPTIONS[1].key
    self.selected_library_id = nil
    self.merge_bangumi = false
    self.search_query = ""
    self.libraries = {}
    self.active_collection = nil
    self.active_readlist = nil
    self._collections_l1_page = 1
    self._readlists_l1_page = 1

    self.ui_page = 1
    self.total_pages = 1
    self.total_elements = 0
    self.page_turn_count = 0
    self._page_turns_since_full = 0
    self.last_refresh_mode = nil
    self.is_offline = false
    self.offline_banner = nil
    self.status_message = nil
    self.items = {}

    self:_loadConfigAndPrefs(true)

    if type(BaseWidget.init) == "function" and BaseWidget.init ~= EinkShell.init then
        self.layout = self.layout or {}
        pcall(BaseWidget.init, self)
    end
    self:_bindKeyEvents()
    if type(RemoteControl) == "table" and type(RemoteControl.bindView) == "function" then
        RemoteControl.bindView(self, {
            is_enabled = function(s) return s:_isRemoteControlEnabled() end,
            on_next = function(s) s:onNextPage() end,
            on_prev = function(s) s:onPrevPage() end,
            on_goto_page = function(p, s) if s.mode == "shelf" and s.active_tab ~= "settings" then s:jumpToPage(p) end end,
            on_goto_view = function(p, s) if s.mode == "shelf" and s.active_tab ~= "settings" then s:jumpToPage(p) end end,
            on_full_refresh = function(s) s._page_turns_since_full = 0; s.page_turn_count = 0 end,
            on_set_rotation = function(_r, s) s:rebuild(); s:_markDirty("full") end,
        })
    end

    -- 0ms offline-first opening: NEVER block on NetworkMgr:runWhenConnected / runWhenOnline.
    if not self:_hasValidAuth() then
        self:_enterSetupMode()
    else
        if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
            self.api_client:applyAuthConfig(self.auth)
        end
        self:_enterShelfMode()
    end
end

function EinkShell:_bindKeyEvents()
    local Input = H.safeRequire("device/input")
    local pg_fwd = (Input and Input.group and Input.group.PgFwd) or { "RPgFwd", "LPgFwd", "PgFwd" }
    local pg_back = (Input and Input.group and Input.group.PgBack) or { "RPgBack", "LPgBack", "PgBack" }
    local back_key = (Input and Input.group and Input.group.Back) or { "Back" }

    -- Device:hasKeys() MUST be called with colon + parentheses.
    local dev = self:_getDevice()
    local has_keys = type(dev) == "table" and type(dev.hasKeys) == "function" and dev:hasKeys() == true
    if has_keys or self.force_key_events ~= false then
        self.key_events = self.key_events or {}
        self.key_events.NextPage = { { pg_fwd } }
        self.key_events.PrevPage = { { pg_back } }
        self.key_events.Back = { { back_key } }
    end
end

function EinkShell:onNextPage()
    if self.mode == "shelf" then
        if self.active_tab == "settings" and self._embedded_settings then
            if type(self._embedded_settings.onNextPage) == "function" then
                return self._embedded_settings:onNextPage()
            elseif type(self._embedded_settings.onNextSubPage) == "function" then
                return self._embedded_settings:onNextSubPage()
            end
            return true
        end
        self:nextPage()
    end
    return true
end

function EinkShell:onPrevPage()
    if self.mode == "shelf" then
        if self.active_tab == "settings" and self._embedded_settings then
            if type(self._embedded_settings.onPrevPage) == "function" then
                return self._embedded_settings:onPrevPage()
            elseif type(self._embedded_settings.onPrevSubPage) == "function" then
                return self._embedded_settings:onPrevSubPage()
            end
            return true
        end
        self:prevPage()
    end
    return true
end

function EinkShell:onBack()
    if self.mode == "setup" then
        self:exitBookshelf()
        return true
    end
    if self.active_tab == "collections" and self.active_collection ~= nil then
        self:leaveCollection()
        return true
    end
    if self.active_tab == "readlists" and self.active_readlist ~= nil then
        self:leaveReadList()
        return true
    end
    self:exitBookshelf()
    return true
end

function EinkShell:_isRemoteControlEnabled()
    return UIUtil.isRemoteControlEnabled(self, self._storage, self.storage_opts)
end

function EinkShell:setRemoteControlEnabled(enabled)
    self._explicit_remote_control = nil
    self.remote_control_enabled = (enabled == true)
    return self.remote_control_enabled
end

function EinkShell:applyThemeMode(mode)
    local norm = (self._theme and type(self._theme.normalizeThemeMode) == "function")
        and self._theme.normalizeThemeMode(mode)
        or ((mode == "light" or mode == "dark" or mode == "follow_host") and mode or "follow_host")
    self.theme_mode = norm
    if self._theme and type(self._theme.setThemeMode) == "function" then
        self._theme.setThemeMode(norm, self:_getScreen())
    end
    if not self._closed then
        self:rebuild()
        self:_markDirty("full")
    end
    return norm
end

function EinkShell:setIconLabelMode(mode)
    local norm = (self._theme and type(self._theme.normalizeIconLabelMode) == "function")
        and self._theme.normalizeIconLabelMode(mode)
        or ((mode == "icon_only") and "icon_only" or "icon_text")
    self.icon_label_mode = norm
    if self._storage
        and type(self._storage.loadConfig) == "function"
        and type(self._storage.ensureDeviceNode) == "function"
        and type(self._storage.saveConfig) == "function" then
        pcall(function()
            local cfg = self._storage.loadConfig(self.storage_opts)
            local node = self._storage.ensureDeviceNode(cfg, self.device_id)
            node.device_prefs.icon_label_mode = norm
            self._storage.saveConfig(cfg, self.storage_opts)
        end)
    end
    if not self._closed and self.mode == "shelf" then
        self:_computeGridLayout()
        self:_rebuildShelfUI()
        local ui_mgr = self:_getUIManager()
        self.last_refresh_mode = "full"
        if ui_mgr and type(ui_mgr.setDirty) == "function" then
            ui_mgr:setDirty("all", "full")
        end
    end
    return norm
end

function EinkShell:_refreshItemBadges()
    if type(self.items) ~= "table" then
        return
    end
    for i = 1, #self.items do
        local item = self.items[i]
        if type(item) == "table" then
            local raw = type(item.raw) == "table" and item.raw or item
            local badge = ""
            if type(self._theme.formatItemBadge) == "function" then
                local ok_b, formatted = pcall(self._theme.formatItemBadge, raw)
                if ok_b and type(formatted) == "string" then
                    badge = formatted
                end
            end
            if badge == "" and item.kind == "collection" and type(raw.seriesIds) == "table" then
                badge = string.format(_("%d部"), #raw.seriesIds)
            elseif badge == "" and item.kind == "readlist" and type(raw.bookIds) == "table" then
                badge = string.format(_("%d卷"), #raw.bookIds)
            end
            item.badge = badge
        end
    end
end

function EinkShell:_onLanguageChanged(mode)
    if mode ~= nil then
        self.language_mode = I18n.setLanguageMode(mode)
    else
        self.language_mode = I18n.getLanguageMode()
    end
    if self._closed then
        return self.language_mode
    end
    self.pager_bar = nil
    if self.mode == "shelf" then
        self:_computeGridLayout()
        local has_shelf_items = (self.active_tab ~= "settings")
            and type(self.items) == "table" and #self.items > 0
        if has_shelf_items then
            self:_refreshItemBadges()
            if self.grid and type(self.grid.setItems) == "function" then
                self.grid:setItems(self.items, self.grid_layout)
            end
        end
        self:_rebuildShelfUI()
        if self.active_tab == "settings" and self._embedded_settings
            and type(self._embedded_settings.rebuild) == "function" then
            self._embedded_settings:rebuild()
        end
        if has_shelf_items and type(self._scheduleCoversForItems) == "function" then
            self:_scheduleCoversForItems(self.items, self._request_gen, self.is_offline)
        end
    elseif self.setup_view and type(self.setup_view._rebuildUI) == "function" then
        self.setup_view:_rebuildUI()
    end
    local ui_mgr = self:_getUIManager()
    self.last_refresh_mode = "full"
    if ui_mgr and type(ui_mgr.setDirty) == "function" then
        ui_mgr:setDirty("all", "full")
    end
    return self.language_mode
end

function EinkShell:rebuild()
    if self.mode == "shelf" then
        self:_computeGridLayout()
        self:_rebuildShelfUI()
    elseif self.setup_view and type(self.setup_view._rebuildUI) == "function" then
        self.setup_view:_rebuildUI()
    end
end

function EinkShell:_onNightModeEvent()
    return UIUtil.dispatchNightModeRefresh(self:_getUIManager(), function()
        if self._closed then return end
        if self._theme and type(self._theme.getPolarity) == "function" then
            self._theme.getPolarity(self:_getScreen())
        end
        if self.mode == "shelf" then
            self:_rebuildShelfUI()
        elseif self.setup_view and type(self.setup_view._rebuildUI) == "function" then
            self.setup_view:_rebuildUI()
        end
        self:_markDirty("full")
    end)
end

function EinkShell:onToggleNightMode()
    return self:_onNightModeEvent()
end

function EinkShell:onSetNightMode()
    return self:_onNightModeEvent()
end

-- ============================================================================
-- Top System Status Bar (Time, Wi-Fi, Battery) & Foreground Wi-Fi Keepalive
-- ============================================================================

function EinkShell:_formatStatusTime()
    local date_fn = type(self.clock_date_fn) == "function" and self.clock_date_fn or os.date
    local hour, min = 0, 0
    local ok_t, t = pcall(date_fn, "*t")
    if ok_t and type(t) == "table" and tonumber(t.hour) ~= nil and tonumber(t.min) ~= nil then
        hour = tonumber(t.hour) or 0
        min = tonumber(t.min) or 0
    else
        local ok_s, s = pcall(date_fn, "%H:%M")
        if ok_s and type(s) == "string" then
            local h_s, m_s = s:match("^(%d+):(%d+)")
            hour = tonumber(h_s) or 0
            min = tonumber(m_s) or 0
        end
    end

    local is_12h = false
    if type(G_reader_settings) == "table" and type(G_reader_settings.isTrue) == "function" then
        local ok_12, val_12 = pcall(G_reader_settings.isTrue, G_reader_settings, "twelve_hour_clock")
        is_12h = ok_12 and (val_12 == true) or false
    end

    if is_12h then
        local suffix = (hour >= 12) and "PM" or "AM"
        local h12 = hour % 12
        if h12 == 0 then
            h12 = 12
        end
        return string.format("%02d:%02d %s", h12, min, suffix)
    end
    return string.format("%02d:%02d", hour, min)
end

function EinkShell:_secondsUntilNextMinute()
    local date_fn = type(self.clock_date_fn) == "function" and self.clock_date_fn or os.date
    local sec = nil
    local ok_s, raw_s = pcall(date_fn, "%S")
    if ok_s then
        sec = tonumber(raw_s)
    end
    if sec == nil then
        local ok_t, t = pcall(date_fn, "*t")
        if ok_t and type(t) == "table" then
            sec = tonumber(t.sec)
        end
    end
    return math.max(1, 60 - (sec or 0))
end

function EinkShell:_formatStatusRight()
    local wifi_part = self:_isNetworkConnected() and "Wi-Fi" or _("未联网")
    local dev = self:_getDevice()
    -- Device:hasBattery() MUST be called with colon/self + parentheses.
    local has_battery = false
    if type(dev) == "table" and type(dev.hasBattery) == "function" then
        local ok_hb, hb = pcall(dev.hasBattery, dev)
        has_battery = ok_hb and (hb == true) or false
    end

    local bat_part = nil
    if has_battery and type(dev.getPowerDevice) == "function" then
        local ok_pd, powerd = pcall(dev.getPowerDevice, dev)
        if ok_pd and type(powerd) == "table" then
            local cap = nil
            if type(powerd.getCapacity) == "function" then
                local ok_c, c = pcall(powerd.getCapacity, powerd)
                if ok_c and type(c) == "number" then
                    cap = math.max(0, math.min(100, math.floor(c + 0.5)))
                end
            end
            local charging = false
            if type(powerd.isCharging) == "function" then
                local ok_ch, ch = pcall(powerd.isCharging, powerd)
                charging = ok_ch and (ch == true) or false
            end
            if cap ~= nil and (cap > 0 or charging) then
                bat_part = (charging and "⚡" or "") .. string.format("%d%%", cap)
            end
        end
    end

    if bat_part then
        return wifi_part .. " · " .. bat_part
    end
    return wifi_part
end

function EinkShell:_unscheduleStatusBarClock()
    if self._status_clock_scheduled and self._status_clock_cb then
        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.unschedule) == "function" then
            pcall(ui_mgr.unschedule, ui_mgr, self._status_clock_cb)
        end
    end
    self._status_clock_scheduled = false
end

-- Use UIManager:scheduleIn/unschedule aligned to next minute (NEVER UIManager:debounce).
function EinkShell:_scheduleStatusBarClock()
    self:_unscheduleStatusBarClock()
    if self._closed or self._exited or self._suspended or self.mode ~= "shelf" then
        return false
    end
    local ui_mgr = self:_getUIManager()
    if not (ui_mgr and type(ui_mgr.scheduleIn) == "function") then
        return false
    end
    if not self._status_clock_cb then
        self._status_clock_cb = function()
            self._status_clock_scheduled = false
            if self._closed or self._exited or self._suspended or self.mode ~= "shelf" then
                return
            end
            if self._status_bar and type(self._status_bar.refreshTexts) == "function" then
                self._status_bar:refreshTexts()
            end
            local region = self._status_bar and self._status_bar.dimen or nil
            self:_setDirty("ui", region)
            self:_scheduleStatusBarClock()
        end
    end
    local delay = self:_secondsUntilNextMinute()
    self._status_clock_scheduled = true
    self._status_clock_last_delay = delay
    ui_mgr:scheduleIn(delay, self._status_clock_cb)
    return true
end

function EinkShell:_ensureWifiKeepalive()
    if self._wifi_keepalive then
        return self._wifi_keepalive
    end
    local hw = self._http_worker
    if type(hw) == "table" and type(hw.createWifiKeepaliveController) == "function" then
        local ok, ctrl = pcall(hw.createWifiKeepaliveController, {
            api_client = self.api_client,
            api_client_fn = function()
                return self.api_client
            end,
            pool_fn = function()
                return self.api_client and self.api_client.pool or nil
            end,
            server_url_fn = function()
                if self.api_client and type(self.api_client.server_url) == "string" and self.api_client.server_url ~= "" then
                    return self.api_client.server_url
                end
                return self.auth and self.auth.server_url or nil
            end,
            insecure_tls_fn = function()
                if self.api_client and self.api_client.insecure_tls ~= nil then
                    return self.api_client.insecure_tls == true
                end
                return self.auth and self.auth.insecure_tls == true
            end,
            custom_cafile_fn = function()
                return self.api_client and self.api_client.custom_cafile or nil
            end,
            ui_manager = self:_getUIManager(),
            scheduler = self:_getUIManager(),
            network_mgr = self:_getNetworkMgr(),
            device = self:_getDevice(),
            storage = self._storage,
            storage_opts = self.storage_opts,
            device_id = self.device_id,
            enabled = self.keep_wifi_alive ~= false,
            enabled_fn = function()
                return self.keep_wifi_alive ~= false
            end,
        })
        if ok and type(ctrl) == "table" then
            self._wifi_keepalive = ctrl
            return ctrl
        end
    end
    return nil
end

function EinkShell:_startWifiKeepalive()
    if self._closed or self._exited or self._suspended or self.mode ~= "shelf" then
        return false
    end
    if self.keep_wifi_alive == false then
        return false
    end
    local ctrl = self:_ensureWifiKeepalive()
    if not ctrl then
        return false
    end
    if type(ctrl.setEnabled) == "function" then
        pcall(ctrl.setEnabled, ctrl, true)
    end
    if type(ctrl.start) == "function" then
        pcall(ctrl.start, ctrl)
        return true
    elseif type(ctrl.resume) == "function" then
        pcall(ctrl.resume, ctrl)
        return true
    end
    return false
end

function EinkShell:_stopWifiKeepalive()
    local ctrl = self._wifi_keepalive
    if not ctrl then
        return
    end
    if type(ctrl.stop) == "function" then
        pcall(ctrl.stop, ctrl)
    elseif type(ctrl.pause) == "function" then
        pcall(ctrl.pause, ctrl)
    elseif type(ctrl.close) == "function" then
        pcall(ctrl.close, ctrl)
    end
end

function EinkShell:_notifyPluginShellClosed()
    if self._shell_closed_notified then
        return
    end
    self._shell_closed_notified = true
    if type(self.plugin) == "table" and type(self.plugin.onShellClosed) == "function" then
        pcall(self.plugin.onShellClosed, self.plugin, self)
    end
end

function EinkShell:onSuspend()
    self._suspended = true
    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.unschedule) == "function" and type(self._pending_retry_timers) == "table" then
        for timer_cb in pairs(self._pending_retry_timers) do
            pcall(ui_mgr.unschedule, ui_mgr, timer_cb)
        end
    end
    self._pending_retry_timers = {}
    if self.grid then
        if self.grid.coalescer and type(self.grid.coalescer.cancel) == "function" then
            pcall(self.grid.coalescer.cancel, self.grid.coalescer)
        elseif self.grid._coalescer and type(self.grid._coalescer.cancel) == "function" then
            pcall(self.grid._coalescer.cancel, self.grid._coalescer)
        end
    end
    if self._embedded_settings and type(self._embedded_settings.onSuspend) == "function" then
        pcall(self._embedded_settings.onSuspend, self._embedded_settings)
    end
    return nil
end

function EinkShell:onResume()
    self._suspended = false
    if not self._closed and not self._exited and self.mode == "shelf" then
        if self._status_bar and type(self._status_bar.refreshTexts) == "function" then
            self._status_bar:refreshTexts()
        end
        self:_scheduleStatusBarClock()
        self:_startWifiKeepalive()
        if self._status_bar then
            self:_setDirty("ui", self._status_bar.dimen)
        end
    end
    return nil
end

-- ============================================================================
-- Setup Mode vs Shelf Mode Switching
-- ============================================================================

function EinkShell:_freeTransientWidgets()
    if type(self._transient_widgets) ~= "table" then
        self._transient_widgets = {}
        return
    end
    for i = 1, #self._transient_widgets do
        local w = self._transient_widgets[i]
        if type(w) == "table" and type(w.free) == "function" then
            pcall(w.free, w)
        end
    end
    self._transient_widgets = {}
end

function EinkShell:_trackTransientWidget(w)
    if type(w) == "table" then
        self._transient_widgets = self._transient_widgets or {}
        self._transient_widgets[#self._transient_widgets + 1] = w
    end
    return w
end

function EinkShell:_clampFocusSelection()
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

-- ============================================================================
-- Refresh, Layout, and UI Tree Construction
-- ============================================================================

function EinkShell:_setDirty(mode, region)
    local effective_mode = mode or "ui"
    self.last_refresh_mode = effective_mode
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.setDirty) == "function" then
        if region ~= nil then
            local dirty_region = region
            if type(dirty_region) == "table" and type(dirty_region.openIntersectWith) ~= "function"
                and self._theme and type(self._theme.newGeom) == "function" then
                dirty_region = self._theme.newGeom(
                    dirty_region.x or 0,
                    dirty_region.y or 0,
                    dirty_region.w or 0,
                    dirty_region.h or 0
                )
            end
            ui_mgr:setDirty(self, effective_mode, dirty_region)
        else
            ui_mgr:setDirty(self, effective_mode)
        end
    end
end

function EinkShell:_markDirty(mode, region)
    return self:_setDirty(mode, region)
end

function EinkShell:_recordPageTurn()
    self.page_turn_count = self.page_turn_count + 1
    self._page_turns_since_full = (self._page_turns_since_full or 0) + 1
    if self.shelf_full_refresh_every > 0
        and (self.page_turn_count % self.shelf_full_refresh_every) == 0
    then
        self._pending_refresh_mode = "full"
        self._page_turns_since_full = 0
    else
        self._pending_refresh_mode = "ui"
    end
    return self._pending_refresh_mode
end

function EinkShell:_consumeRefreshMode(default_mode)
    local mode = self._pending_refresh_mode or default_mode or "ui"
    self._pending_refresh_mode = nil
    return mode
end

function EinkShell:_computeGridLayout(explicit_chrome_h)
    local metrics = self._theme.getScreenMetrics(self:_getScreen())
    self.screen_metrics = metrics
    local ts = self.text_scale
    local dpi_scale = math.max(1.0, (tonumber(metrics.dpi) or 160) / 160)
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448
    local header_h = math.ceil(58 * dpi_scale * ts)
    local pager_h = math.ceil(44 * dpi_scale * ts)
    local tab_base_h = (self.icon_label_mode == "icon_only") and 44 or 58
    local tab_h = math.ceil(tab_base_h * dpi_scale * ts)
    local banner_h = self.is_offline and math.ceil(48 * dpi_scale * ts) or 0
    local chrome_h = tonumber(explicit_chrome_h) or (header_h + pager_h + tab_h + banner_h)
    local content_h = math.max(160, screen_h - chrome_h)
    local layout = self._widgets.computeGridLayout(metrics, self.grid_density, {
        content_w = screen_w,
        content_h = content_h,
        available_h = content_h,
        header_h = header_h,
        pager_h = pager_h,
        tab_h = tab_h,
        banner_h = banner_h,
        prefer_min_rows = 2,
        text_scale = ts,
    })
    -- Ensure page_size is strictly cols * rows >= 1.
    local cols = math.max(1, tonumber(layout.cols) or 3)
    local rows = math.max(1, tonumber(layout.rows) or 3)
    layout.cols = cols
    layout.rows = rows
    layout.page_size = cols * rows
    self.grid_layout = layout
    return layout
end

function EinkShell:_ensureGrid()
    local scr = self:_getScreen()
    if not self.grid then
        self.grid = self._widgets.StaticGrid:new{
            items = self.items,
            layout = self.grid_layout,
            text_scale = self.text_scale, screen = scr,
            ui_manager = self.ui_manager,
            on_select = function(item)
                self:_onGridItemSelect(item)
            end,
            on_hold = function(item)
                self:_onGridItemHold(item)
            end,
            on_flush_dirty = function(rect)
                self:_onCoverDirtyFlush(rect)
            end,
        }
    else
        self.grid.screen = scr
    end
    return self.grid
end

function EinkShell:_buildPagerBar(screen_w)
    local scr = self:_getScreen()
    if self.pager_bar and type(self.pager_bar.setPage) == "function" then
        self.pager_bar.screen = scr
        self.pager_bar:setPage(self.ui_page, self.total_pages)
        return self.pager_bar
    end
    self.pager_bar = self._widgets.EinkPagerBar:new{
        page = self.ui_page,
        total_pages = self.total_pages,
        width = screen_w,
        text_scale = self.text_scale, screen = scr,
        on_first = function()
            self:jumpToPage(1)
        end,
        on_prev = function()
            self:prevPage()
        end,
        on_next = function()
            self:nextPage()
        end,
        on_last = function()
            self:jumpToPage(self.total_pages)
        end,
        on_jump = function()
            self:openJumpPageDialog()
        end,
    }
    return self.pager_bar
end

function EinkShell:_buildTabBar(screen_w)
    local ts = self.text_scale
    local scr = self:_getScreen()
    local n_tabs = #EinkShell.TABS
    local base_w = math.max(48, math.floor(screen_w / n_tabs))
    local rem = math.max(0, screen_w - base_w * n_tabs)
    local icon_mode = (type(self._theme.normalizeIconLabelMode) == "function")
        and self._theme.normalizeIconLabelMode(self.icon_label_mode)
        or ((self.icon_label_mode == "icon_only") and "icon_only" or "icon_text")
    local tab_font_size = 12
    if icon_mode ~= "icon_only" and type(self._theme.measureText) == "function" and type(self._theme.scaleFont) == "function" then
        local max_inner = math.max(24, base_w - 6)
        while tab_font_size > 10 do
            local fits = true
            local pt = self._theme.scaleFont(tab_font_size, ts)
            for i = 1, n_tabs do
                local lbl = EinkShell.getTabLabel(EinkShell.TABS[i])
                local tw = self._theme.measureText(lbl, pt, true)
                if tw > max_inner then
                    fits = false
                    break
                end
            end
            if fits then
                break
            end
            tab_font_size = tab_font_size - 1
        end
    end
    local TabCls = type(self._widgets) == "table" and type(self._widgets.MonoTabButton) == "table"
        and self._widgets.MonoTabButton or nil
    local tab_buttons = {}
    for i = 1, n_tabs do
        local tab_id = EinkShell.TABS[i]
        local is_active = (self.active_tab == tab_id)
        local lbl = EinkShell.getTabLabel(tab_id)
        local w_i = base_w + (i <= rem and 1 or 0)
        if TabCls then
            tab_buttons[i] = TabCls:new{
                id = tab_id,
                icon_id = EinkShell.TAB_ICONS[tab_id] or tab_id,
                label = lbl,
                text = lbl,
                icon_label_mode = icon_mode,
                selected = is_active,
                active = is_active,
                width = w_i,
                font_size = tab_font_size,
                text_scale = ts,
                screen = scr,
                callback = function()
                    self:switchTab(tab_id)
                end,
            }
        else
            tab_buttons[i] = self._theme.MonoButton:new{
                text = (icon_mode == "icon_only") and "" or lbl,
                label = lbl,
                icon_id = EinkShell.TAB_ICONS[tab_id] or tab_id,
                selected = is_active,
                active = is_active,
                width = w_i,
                font_size = tab_font_size,
                padding_h = 2,
                border = is_active and self._theme.BORDER_THICK or self._theme.BORDER_THIN,
                text_scale = ts, screen = scr,
                callback = function()
                    self:switchTab(tab_id)
                end,
            }
        end
    end
    self._tab_buttons = tab_buttons
    return H.buildHorizontalGroup(tab_buttons), tab_buttons
end

function EinkShell:_rebuildShelfUI()
    self:_freeTransientWidgets()
    local scr = self:_getScreen()
    local surface, ink = UIUtil.resolvePalette(self._theme, scr)
    local metrics = self.screen_metrics or self._theme.getScreenMetrics(scr)
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448

    local Geom = H.safeRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ w = screen_w, h = screen_h }
    else
        self.dimen = { x = 0, y = 0, w = screen_w, h = screen_h }
    end

    local status_bar = self:_buildStatusBar(screen_w)
    local tab_bar, tab_focus = self:_buildTabBar(screen_w)
    self._tab_bar_widget = tab_bar
    self._tab_focus_row = tab_focus

    if self.active_tab == "settings" then
        self._sub_bar_widget = nil
        self._header_widget = nil
        self._top_focus_row = {}
        self.offline_banner = nil

        local status_h = H.measureWidgetH(status_bar)
        local tab_h = H.measureWidgetH(tab_bar)
        if tab_h <= 0 then
            tab_h = math.floor(48 * self.text_scale)
        end
        local settings_h = math.max(180, screen_h - status_h - tab_h)
        local sv = self:_ensureEmbeddedSettings(screen_w, settings_h)

        local stages = { status_bar }
        if sv then
            stages[#stages + 1] = sv
        else
            stages[#stages + 1] = self:_trackTransientWidget(
                UIUtil.buildTextLineThemed(_("设置页面模块暂不可用。"), 18, screen_w - 24, surface, ink)
            )
        end
        stages[#stages + 1] = tab_bar

        self._current_stages = stages
        self[1] = UIUtil.wrapFullScreenThemed(H.buildVerticalGroup(stages), screen_w, screen_h, surface)
        self.layout = self:getFocusLayout()
        self:_clampFocusSelection()
        return
    end

    local sub_bar, top_focus = self:_buildSubFilterBar(screen_w)
    local offline_banner = self:_buildOfflineBanner(screen_w)
    local status_widget = nil
    if type(self.status_message) == "string" and self.status_message ~= "" then
        status_widget = self:_trackTransientWidget(
            UIUtil.buildTextLineThemed(self.status_message, self._theme.scaleFont(15, self.text_scale), screen_w - 24, surface, ink)
        )
    end
    local pager = self:_buildPagerBar(screen_w)

    local actual_chrome_h = H.measureWidgetH(status_bar)
        + H.measureWidgetH(sub_bar)
        + H.measureWidgetH(offline_banner)
        + H.measureWidgetH(status_widget)
        + H.measureWidgetH(pager)
        + H.measureWidgetH(tab_bar)
    local target_grid_h = math.max(120, screen_h - actual_chrome_h)
    if actual_chrome_h > 0 and self.grid_layout and type(self.grid_layout.content_h) == "number"
        and self.grid_layout.content_h ~= target_grid_h then
        self:_computeGridLayout(actual_chrome_h)
        if self.grid and type(self.grid.setItems) == "function" then
            self.grid:setItems(self.items, self.grid_layout)
        end
    end

    local grid = self:_ensureGrid()

    self._sub_bar_widget = sub_bar
    self._header_widget = sub_bar
    self._top_focus_row = top_focus

    local stages = { status_bar }
    if sub_bar then
        stages[#stages + 1] = sub_bar
    end
    if offline_banner then
        stages[#stages + 1] = offline_banner
    end
    if status_widget then
        stages[#stages + 1] = status_widget
    end
    stages[#stages + 1] = grid
    stages[#stages + 1] = pager
    stages[#stages + 1] = tab_bar

    self._current_stages = stages
    self[1] = UIUtil.wrapFullScreenThemed(H.buildVerticalGroup(stages), screen_w, screen_h, surface)
    self.layout = self:getFocusLayout()
    self:_clampFocusSelection()
end

function EinkShell:_hasFrontlight()
    local dev = self:_getDevice()
    -- Device:hasFrontlight() MUST be called with colon/self + parentheses (§1.6).
    if type(dev) == "table" and type(dev.hasFrontlight) == "function" then
        local ok, res = pcall(dev.hasFrontlight, dev)
        return ok and (res == true) or false
    end
    return false
end

function EinkShell:triggerFrontlightDialog()
    local ui_mgr = self:_getUIManager()
    if type(ui_mgr) ~= "table" or type(ui_mgr.broadcastEvent) ~= "function" then
        return false
    end
    local KoEvent = H.safeRequire("ui/event")
    local ev = (type(KoEvent) == "table" and type(KoEvent.new) == "function")
        and KoEvent:new("ShowFlDialog")
        or { name = "ShowFlDialog", handler = "onShowFlDialog", args = {} }
    ui_mgr:broadcastEvent(ev)
    return true
end

function EinkShell:getFocusLayout()
    if self.mode == "setup" and self.setup_view and type(self.setup_view.getFocusLayout) == "function" then
        return self.setup_view:getFocusLayout()
    end

    if self.active_tab == "settings" then
        local rows = {}
        if self._status_bar and type(self._status_bar.getFocusRow) == "function" then
            H.appendRow(rows, self._status_bar:getFocusRow())
        end
        if self._embedded_settings and type(self._embedded_settings.getFocusLayout) == "function" then
            H.appendRows(rows, self._embedded_settings:getFocusLayout())
        end
        H.appendRow(rows, self._tab_focus_row)
        return rows
    end

    local rows = {}
    if self._status_bar and type(self._status_bar.getFocusRow) == "function" then
        H.appendRow(rows, self._status_bar:getFocusRow())
    end
    H.appendRow(rows, self._top_focus_row)
    if self.is_offline and self.offline_banner then
        H.appendRow(rows, { self.offline_banner })
    end
    if self.grid and type(self.grid.getFocusLayout) == "function" then
        H.appendRows(rows, self.grid:getFocusLayout())
    end
    if self.pager_bar then
        if type(self.pager_bar.getFocusLayout) == "function" then
            H.appendRows(rows, self.pager_bar:getFocusLayout())
        elseif type(self.pager_bar.getFocusRow) == "function" then
            H.appendRow(rows, self.pager_bar:getFocusRow())
        else
            H.appendRow(rows, { self.pager_bar })
        end
    end
    H.appendRow(rows, self._tab_focus_row)
    return rows
end

function EinkShell:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    if type(self[1]) == "table" and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, rx, ry)
        return
    end
    -- Offline/headless fallback painter for unit tests without KOReader FrameContainer/VerticalGroup.
    local scr = self:_getScreen()
    local surface, ink = UIUtil.resolvePalette(self._theme, scr)
    local metrics = self.screen_metrics or self._theme.getScreenMetrics(scr)
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448
    if type(self._theme.paintRect) == "function" then
        self._theme.paintRect(bb, rx, ry, screen_w, screen_h, surface)
    end
    local stages = self._current_stages
    if type(stages) ~= "table" then
        return
    end
    local cur_y = ry
    for i = 1, #stages do
        local st = stages[i]
        if type(st) == "table" then
            if type(st.paintTo) == "function" then
                st:paintTo(bb, rx, cur_y)
                cur_y = cur_y + H.measureWidgetH(st)
            elseif st._widget_kind == "TextLine" then
                local pt = self._theme.scaleFont(15, self.text_scale)
                local lh = math.max(24, math.ceil(pt * 1.5))
                if type(self._theme.paintText) == "function" then
                    self._theme.paintText(bb, rx + 12, cur_y, math.max(1, screen_w - 24), lh, st.text or "", pt, {
                        fg = ink, bg = surface, align = "left",
                    })
                end
                cur_y = cur_y + lh
            elseif st._widget_kind == "HorizontalGroup" and type(st.children) == "table" then
                local cx = rx
                local row_h = 0
                for j = 1, #st.children do
                    local child = st.children[j]
                    if type(child) == "table" then
                        local csz = type(child.getSize) == "function" and child:getSize() or { w = 100, h = 44 }
                        if type(child.paintTo) == "function" then
                            child:paintTo(bb, cx, cur_y)
                        end
                        if not child.dimen or child.dimen.x ~= cx or child.dimen.y ~= cur_y then
                            child.dimen = { x = cx, y = cur_y, w = csz.w, h = csz.h }
                        end
                        cx = cx + csz.w
                        row_h = math.max(row_h, csz.h)
                    end
                end
                cur_y = cur_y + row_h
            end
        end
    end
end

function EinkShell:_dispatchTouchToWidget(widget, ev, is_hold)
    if type(widget) ~= "table" then
        return false
    end
    local fn = is_hold and widget.onHold or widget.onTap
    if type(fn) == "function" then
        if not widget.dimen or H.rectContainsPoint(widget.dimen, ev.pos) then
            return fn(widget, ev) == true
        end
    end
    return false
end

function EinkShell:onTap(ges, maybe_ges)
    local ev = H.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if self.mode == "setup" then
        return self:_dispatchTouchToWidget(self.setup_view, ev, false)
    end
    if self._status_bar and self:_dispatchTouchToWidget(self._status_bar, ev, false) then
        return true
    end
    if type(self._tab_buttons) == "table" then
        for i = 1, #self._tab_buttons do
            local btn = self._tab_buttons[i]
            if btn and btn.enabled ~= false and H.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onTap) == "function" then
                    return btn:onTap(ev) ~= false
                elseif type(btn.callback) == "function" then
                    btn.callback()
                    return true
                end
            end
        end
    end
    if self.active_tab == "settings" then
        return self:_dispatchTouchToWidget(self._embedded_settings, ev, false)
    end
    if self._sub_bar_widget and self:_dispatchTouchToWidget(self._sub_bar_widget, ev, false) then
        return true
    end
    if self.offline_banner and H.rectContainsPoint(self.offline_banner.dimen, ev.pos) then
        if type(self.offline_banner.onTap) == "function" then
            return self.offline_banner:onTap(ev) ~= false
        elseif type(self.offline_banner.callback) == "function" then
            self.offline_banner.callback()
            return true
        end
    end
    if self.grid and self:_dispatchTouchToWidget(self.grid, ev, false) then
        return true
    end
    if self.pager_bar and self:_dispatchTouchToWidget(self.pager_bar, ev, false) then
        return true
    end
    return false
end

function EinkShell:onTapSelect(arg, ges)
    return self:onTap(H.extractGesture(arg, ges))
end

function EinkShell:onHold(ges, maybe_ges)
    local ev = H.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if self.mode == "setup" then
        return self:_dispatchTouchToWidget(self.setup_view, ev, true)
    end
    if self.active_tab == "settings" then
        return self:_dispatchTouchToWidget(self._embedded_settings, ev, true)
    end
    if self.grid and self:_dispatchTouchToWidget(self.grid, ev, true) then
        return true
    end
    return false
end

function EinkShell:onHoldSelect(arg, ges)
    return self:onHold(H.extractGesture(arg, ges))
end

-- ============================================================================
-- Exit Routing & Widget Teardown
-- ============================================================================

function EinkShell:_teardownResources()
    self:_unscheduleStatusBarClock()
    self:_stopWifiKeepalive()
    self:cancelInFlightRequests()
    if type(self._resetOfflineDownloader) == "function" then
        self:_resetOfflineDownloader()
    end
    self:_freeAllCovers()
    self:_freeTransientWidgets()
    if self._embedded_settings and type(self._embedded_settings.onCloseWidget) == "function" then
        pcall(self._embedded_settings.onCloseWidget, self._embedded_settings)
    end
    if self.setup_view and type(self.setup_view.onCloseWidget) == "function" then
        pcall(self.setup_view.onCloseWidget, self.setup_view)
    end
end

-- Release all cover Blitbuffers and close shell when KOReader ReaderUI opens (e.g. EPUB handoff).
function EinkShell:onShowingReader()
    if self._closed then
        return true
    end
    self._closing_for_reader = true
    self._closed = true
    self:_teardownResources()
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.close) == "function" then
        ui_mgr:close(self)
    end
    return true
end

function EinkShell:exitBookshelf(exit_opts)
    if self._exited then
        return self._last_exit_action or "return_fm"
    end
    self._exited = true
    self._closed = true

    self:_teardownResources()
    local Icons = H.safeRequire("ui/icons")
    if type(Icons) == "table" and type(Icons.freeAll) == "function" then
        pcall(Icons.freeAll)
    end
    self:_notifyPluginShellClosed()

    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.close) == "function" then
        ui_mgr:close(self)
    end

    local resolved_opts = {}
    if type(exit_opts) == "table" then
        for k, v in pairs(exit_opts) do
            resolved_opts[k] = v
        end
    end
    if resolved_opts.exit_to_native == nil then
        resolved_opts.exit_to_native = (self.exit_to_native ~= false)
    end

    local action = "return_fm"
    if self._launcher and type(self._launcher.resolveExitAction) == "function" then
        action = self._launcher.resolveExitAction(resolved_opts)
    end
    self._last_exit_action = action

    if action == "quit_host" then
        local fm_inst = self.file_manager_instance
        if fm_inst == nil then
            local fm_mod = package.loaded["apps/filemanager/filemanager"]
                or H.safeRequire("apps/filemanager/filemanager")
            if type(fm_mod) == "table" and type(fm_mod.instance) == "table" then
                fm_inst = fm_mod.instance
            end
        end
        if type(fm_inst) == "table" and type(fm_inst.onClose) == "function" then
            pcall(fm_inst.onClose, fm_inst)
        elseif type(G_reader_settings) == "table" and type(G_reader_settings.flush) == "function" then
            pcall(G_reader_settings.flush, G_reader_settings)
        end
        if ui_mgr and type(ui_mgr.quit) == "function" then
            ui_mgr:quit(0)
        end
    end
    return action
end

function EinkShell:onCloseWidget()
    self._closed = true
    self:_teardownResources()
    if not self._closing_for_reader then
        self:_notifyPluginShellClosed()
    end
end

ShellCatalogIO.attach(EinkShell, {
    H = H,
    gettext = _,
})

ShellSubviews.attach(EinkShell, {
    H = H,
    UIUtil = UIUtil,
    StatusBarWidget = StatusBarWidget,
    gettext = _,
})

return EinkShell
