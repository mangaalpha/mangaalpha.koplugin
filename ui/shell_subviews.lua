--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Setup mode, embedded settings sub-view, status bar, offline banner, and
per-tab sub-filter bar mixin attached onto `EinkShell` via
`ShellSubviews.attach(EinkShell, deps)`:
- Setup pairing view mounting & authenticated transition back to shelf mode
  (with explicit cover/transient widget free and embedded settings teardown);
- Top compact system status bar, per-tab sub-filter bar (Home / Library /
  Collections L2 / ReadLists L2), and offline Wi-Fi reconnect banner;
- 6th-Tab embedded `SettingsView` lifecycle & callback wiring.
--]]--

-- INVARIANT(§1.1, §1.6)

local ShellFallbacks = require("ui/shell_fallbacks")
local DetailHelpers = require("ui/detail_helpers")

local ShellSubviews = {}

function ShellSubviews.attach(EinkShell, deps)
    local H = (type(deps) == "table" and deps.H) or ShellFallbacks.H
    local UIUtil = (type(deps) == "table" and deps.UIUtil) or DetailHelpers.Util
    local StatusBarWidget = (type(deps) == "table" and deps.StatusBarWidget) or DetailHelpers.StatusBarWidget
    local _ = (type(deps) == "table" and type(deps.gettext) == "function" and deps.gettext) or H.resolveGettext()

    -- ========================================================================
    -- Setup Mode vs Shelf Mode Switching
    -- ========================================================================

    function EinkShell:_enterSetupMode(extra_opts)
        self:_unscheduleStatusBarClock()
        self:_stopWifiKeepalive()
        self:cancelInFlightRequests()
        self:_resetOfflineDownloader()
        if not self:_hasValidAuth() then
            self.user_id = nil
        end
        self:_freeAllCovers()
        self:_freeTransientWidgets()
        if self._embedded_settings and type(self._embedded_settings.onCloseWidget) == "function" then
            pcall(self._embedded_settings.onCloseWidget, self._embedded_settings)
        end
        self._embedded_settings = nil
        self.mode = "setup"
        self.is_offline = false
        self.offline_banner = nil

        local SetupLoginView = self.setup_login_view_class or H.safeRequire("ui/setup_login_view")
        local init_url = (type(extra_opts) == "table" and extra_opts.initial_server_url) or self.auth.server_url or ""
        if type(SetupLoginView) == "table" and type(SetupLoginView.new) == "function" then
            self.setup_view = SetupLoginView:new{
                plugin_dir = self.plugin_dir,
                api_client = self.api_client,
                storage = self._storage,
                storage_opts = self.storage_opts,
                usb_auth = self._usb_auth,
                launcher = self._launcher,
                http_worker = self._http_worker,
                diag = self.diag or self._diag,
                device_id = self.device_id,
                theme = self._raw_theme,
                modal_sheet = self._raw_modal_sheet,
                ui_manager = self.ui_manager,
                network_mgr = self.network_mgr,
                device = self.device,
                screen = self.screen,
                direct_launch = self.direct_launch,
                text_scale = self.text_scale,
                initial_server_url = init_url,
                insecure_tls = self.auth and self.auth.insecure_tls == true,
                on_authenticated = function(new_auth)
                    self:_onAuthenticated(new_auth)
                end,
                on_exit = function(exit_opts)
                    return self:exitBookshelf(exit_opts)
                end,
            }
            self[1] = self.setup_view
            self.layout = self.setup_view:getFocusLayout()
        else
            self.setup_view = nil
            local surface, ink = UIUtil.resolvePalette(self._theme, self:_getScreen())
            self[1] = self:_trackTransientWidget(UIUtil.buildTextLineThemed(_("登录视图不可用"), 18, 600, surface, ink))
            self.layout = {}
        end
        self:_clampFocusSelection()
        self:_setDirty("ui")
    end

    function EinkShell:showSetupView(extra_opts)
        self:_enterSetupMode(extra_opts)
    end

    function EinkShell:_onAuthenticated(new_auth)
        if self._closed then
            return
        end
        self:_resetOfflineDownloader()
        if type(new_auth) == "table" then
            self.auth = {
                server_url = new_auth.server_url or "",
                api_key = new_auth.api_key or "",
                username = (type(new_auth.username) == "string" and new_auth.username ~= "") and new_auth.username or nil,
                insecure_tls = new_auth.insecure_tls == true,
                proxy_mode = new_auth.proxy_mode,
                proxy_url = new_auth.proxy_url,
                proxy_username = new_auth.proxy_username,
                proxy_password = new_auth.proxy_password,
            }
            if self.auth.username ~= nil then
                self.user_id = self.auth.username
            else
                self.user_id = nil
            end
            self._explicit_auth = nil
        else
            self:_loadConfigAndPrefs()
        end
        local diag = self.diag or self._diag
        if type(diag) == "table" and type(diag.invalidateSecretsCache) == "function" then
            pcall(diag.invalidateSecretsCache, diag)
        end
        if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
            self.api_client:applyAuthConfig(self.auth)
        end
        if self.setup_view and type(self.setup_view.onCloseWidget) == "function" then
            pcall(self.setup_view.onCloseWidget, self.setup_view)
        end
        self.setup_view = nil
        self.active_tab = "home"
        self.home_mode = "recent"
        self.active_collection = nil
        self.active_readlist = nil
        self.ui_page = 1
        self:_enterShelfMode()
    end

    function EinkShell:_enterShelfMode()
        self.mode = "shelf"
        self.setup_view = nil
        self.is_offline = not self:_isNetworkConnected()
        self:_computeGridLayout()
        if self.active_tab == "settings" and self._embedded_settings then
            if type(self._embedded_settings.reloadConfig) == "function" then
                self._embedded_settings:reloadConfig()
            end
            if type(self._embedded_settings.rebuild) == "function" then
                self._embedded_settings:rebuild()
            end
        end
        self:_rebuildShelfUI()
        self:_scheduleStatusBarClock()
        self:_startWifiKeepalive()

        if self.active_tab == "settings" then
            self:_setDirty("ui")
            return
        end

        if self.is_offline then
            self:_loadOfflineShelf()
        else
            self:loadLibraries()
            self:_maybePullCloudSettings(true)
            self:loadCurrentTab()
        end
    end

    -- ========================================================================
    -- Status Bar, Sub-Filter Bar & Offline Banner Builders
    -- ========================================================================

    function EinkShell:_getSelectedLibraryLabel()
        if not self.selected_library_id or self.selected_library_id == "" then
            return _("全部书库")
        end
        for i = 1, #self.libraries do
            local lib = self.libraries[i]
            if tostring(lib.id) == tostring(self.selected_library_id) then
                return lib.name or lib.title or tostring(lib.id)
            end
        end
        return tostring(self.selected_library_id)
    end

    function EinkShell:_getSelectedSortLabel()
        for i = 1, #EinkShell.SORT_OPTIONS do
            if EinkShell.SORT_OPTIONS[i].key == self.sort_key then
                return _(EinkShell.SORT_OPTIONS[i].label)
            end
        end
        return _(EinkShell.SORT_OPTIONS[1].label)
    end

    function EinkShell:_buildStatusBar(screen_w)
        local ts = self.text_scale
        local pt = self._theme.scaleFont(14, ts)
        local lh = type(self._theme.lineHeight) == "function"
            and self._theme.lineHeight(pt, true)
            or math.ceil(pt * 1.4)
        local h = math.max(40, math.floor(42 * ts + 0.5), lh + 12)
        local scr = self:_getScreen()
        local search_label = _("搜索")
        local search_btn = self._theme.MonoButton:new{
            id = "search",
            icon_id = "search",
            text = search_label,
            full_label = search_label,
            compact_label = "",
            corner_radius = self._theme.PILL_RADIUS or 10,
            bg_token = "surface_tint",
            border_token = "border_subtle",
            font_size = 13,
            padding_h = math.floor(8 * ts + 0.5),
            padding_v = math.floor(2 * ts + 0.5),
            border = self._theme.BORDER_THIN,
            text_scale = ts,
            screen = scr,
            callback = function()
                self:openSearchDialog()
            end,
        }
        self._search_button = search_btn
        self.search_button = search_btn

        -- KO-P04: Always display explicit frontlight button when Device:hasFrontlight() is true
        -- regardless of icon_label_mode (icon_text / icon_only).
        local fl_btn = nil
        if type(self._hasFrontlight) == "function" and self:_hasFrontlight() then
            local full_label = "☀ " .. _("亮度")
            fl_btn = self._theme.MonoButton:new{
                id = "frontlight",
                text = full_label,
                full_label = full_label,
                compact_label = "☀",
                corner_radius = self._theme.SUBTLE_RADIUS or 4,
                font_size = 13,
                padding_h = math.floor(8 * ts + 0.5),
                padding_v = math.floor(2 * ts + 0.5),
                border = self._theme.BORDER_THIN,
                text_scale = ts,
                screen = scr,
                callback = function()
                    self:triggerFrontlightDialog()
                end,
            }
        end
        self._frontlight_button = fl_btn
        self.frontlight_button = fl_btn
        local bar = StatusBarWidget:new{
            width = screen_w,
            height = h,
            text_scale = ts,
            search_button = search_btn,
            frontlight_button = fl_btn,
            theme = self._theme,
            screen = scr,
            get_screen = function() return self:_getScreen() end,
            get_texts = function()
                return self:_formatStatusTime(), self:_formatStatusRight()
            end,
        }
        self._status_bar = bar
        return bar
    end

    function EinkShell:_buildSubFilterBar(screen_w)
        local ts = self.text_scale
        local scr = self:_getScreen()
        local left_widgets = {}
        local right_widgets = {}
        local title_text = ""

        if self.active_tab == "home" then
            left_widgets[#left_widgets + 1] = self._theme.MonoChip:new{
                text = _("最近添加"),
                selected = self.home_mode == "recent",
                active = self.home_mode == "recent",
                text_scale = ts, screen = scr,
                callback = function()
                    self:setHomeMode("recent")
                end,
            }
            left_widgets[#left_widgets + 1] = self._theme.MonoChip:new{
                text = _("继续阅读"),
                selected = self.home_mode == "continue",
                active = self.home_mode == "continue",
                text_scale = ts, screen = scr,
                callback = function()
                    self:setHomeMode("continue")
                end,
            }
        elseif self.active_tab == "library" then
            left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
                text = self:_getSelectedLibraryLabel() .. " ▾",
                text_scale = ts, screen = scr,
                callback = function()
                    self:openLibraryPicker()
                end,
            }
            left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
                text = self:_getSelectedSortLabel() .. " ▾",
                text_scale = ts, screen = scr,
                callback = function()
                    self:openSortPicker()
                end,
            }
            left_widgets[#left_widgets + 1] = self._theme.MonoChip:new{
                text = _("合并同名"),
                selected = self.merge_bangumi == true,
                active = self.merge_bangumi == true,
                text_scale = ts, screen = scr,
                callback = function()
                    self:toggleMergeBangumi()
                end,
            }
            if self.search_query ~= "" then
                right_widgets[#right_widgets + 1] = self._theme.MonoChip:new{
                    text = _("清除搜索:") .. " " .. self.search_query .. " ×",
                    selected = true,
                    active = true,
                    text_scale = ts, screen = scr,
                    callback = function()
                        self:clearSearch()
                    end,
                }
            end
        elseif self.active_tab == "collections" then
            if self.active_collection == nil then
                return nil, {}
            end
            left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
                text = _("← 返回收藏"),
                text_scale = ts, screen = scr,
                callback = function()
                    self:leaveCollection()
                end,
            }
            title_text = self.active_collection.name or ""
        elseif self.active_tab == "readlists" then
            if self.active_readlist == nil then
                return nil, {}
            end
            left_widgets[#left_widgets + 1] = self._theme.MonoButton:new{
                text = _("← 返回列表"),
                text_scale = ts, screen = scr,
                callback = function()
                    self:leaveReadList()
                end,
            }
            title_text = self.active_readlist.name or ""
        else
            -- history & settings have NO sub-filter bar.
            return nil, {}
        end

        local sub_bar = self._theme.MonoHeader:new{
            title = title_text,
            left_widgets = left_widgets,
            left = left_widgets,
            right_widgets = right_widgets,
            right_buttons = right_widgets,
            right = right_widgets,
            width = screen_w,
            text_scale = ts, screen = scr,
        }

        local focus_row = {}
        for i = 1, #left_widgets do
            focus_row[#focus_row + 1] = left_widgets[i]
        end
        for i = 1, #right_widgets do
            focus_row[#focus_row + 1] = right_widgets[i]
        end
        return sub_bar, focus_row
    end

    function EinkShell:_buildOfflineBanner(screen_w)
        if not self.is_offline then
            self.offline_banner = nil
            return nil
        end
        local banner = self._theme.MonoButton:new{
            text = _("当前未连接网络 · 点此连接 Wi-Fi 刷新在线书库"),
            width = screen_w,
            border = self._theme.BORDER_THIN,
            text_scale = self.text_scale, screen = self:_getScreen(),
            callback = function()
                self:reconnectAndRefresh()
            end,
        }
        self.offline_banner = banner
        return banner
    end

    -- ========================================================================
    -- Offline Scope Key & Single-Concurrency Downloader Lifecycle
    -- ========================================================================

    function EinkShell:_resetOfflineDownloader()
        local dl = self.offline_downloader
        self.offline_downloader = nil
        self._offline_downloader_scope_key = nil
        if type(dl) == "table" and type(dl.cancelAll) == "function" then
            pcall(dl.cancelAll, dl)
        end
    end

    function EinkShell:_resolveOfflineScopeKey()
        local OfflineStore = H.safeRequire("offline/offline_store")
        if type(OfflineStore) ~= "table" or type(OfflineStore.computeScopeKey) ~= "function" then
            return (type(self.api_client) == "table" and type(self.api_client.scope_key) == "string"
                and self.api_client.scope_key ~= "") and self.api_client.scope_key or nil
        end
        local origin = (type(self.auth) == "table" and type(self.auth.server_url) == "string" and self.auth.server_url ~= "")
            and self.auth.server_url
            or (type(self.api_client) == "table" and self.api_client.server_url)
            or ""
        if origin == "" then
            return nil
        end
        local function nonEmpty(v)
            return (type(v) == "string" and v ~= "") and v or nil
        end
        local uid = nonEmpty(type(self.auth) == "table" and self.auth.username or nil)
            or nonEmpty(type(self.api_client) == "table" and self.api_client.username or nil)
            or nonEmpty(self.user_id)
        local scope_key
        if uid ~= nil then
            scope_key = OfflineStore.computeScopeKey(origin, uid)
            if type(self.api_client) == "table" then
                self.api_client.scope_key = scope_key
            end
        elseif type(self.api_client) == "table"
            and type(self.api_client.scope_key) == "string"
            and self.api_client.scope_key ~= "" then
            -- Preserve verified scope_key already computed on api_client; NEVER overwrite with "default".
            scope_key = self.api_client.scope_key
        else
            scope_key = OfflineStore.computeScopeKey(origin, "default")
        end
        if self._offline_downloader_scope_key ~= nil and self._offline_downloader_scope_key ~= scope_key then
            self:_resetOfflineDownloader()
        end
        return scope_key
    end

    function EinkShell:_getOfflineDownloader()
        local scope_key = self:_resolveOfflineScopeKey()
        if type(self.offline_downloader) == "table" then
            local dl_sk = self.offline_downloader.scope_key or self._offline_downloader_scope_key
            if scope_key == nil or (dl_sk ~= nil and dl_sk ~= scope_key) then
                self:_resetOfflineDownloader()
            else
                return self.offline_downloader
            end
        end
        if not scope_key or not self.api_client then
            return nil
        end
        local OfflineDownloader = H.safeRequire("offline/offline_downloader")
        if type(OfflineDownloader) == "table" and type(OfflineDownloader.new) == "function" then
            local uid = (type(self.auth) == "table" and type(self.auth.username) == "string" and self.auth.username ~= "")
                and self.auth.username
                or (type(self.api_client) == "table" and type(self.api_client.username) == "string"
                    and self.api_client.username ~= "" and self.api_client.username)
                or self.user_id
                or "default"
            self.offline_downloader = OfflineDownloader.new({
                api_client = self.api_client,
                storage_opts = self.storage_opts,
                scope_key = scope_key,
                server_origin = self.auth and self.auth.server_url or "",
                user_id = uid,
            })
            self._offline_downloader_scope_key = scope_key
            return self.offline_downloader
        end
        return nil
    end

    -- ========================================================================
    -- 6th-Tab Embedded SettingsView Lifecycle
    -- ========================================================================

    function EinkShell:_ensureEmbeddedSettings(screen_w, viewport_h)
        if self._embedded_settings then
            if type(self._embedded_settings.setViewport) == "function" then
                self._embedded_settings:setViewport(screen_w, viewport_h)
            end
            return self._embedded_settings
        end
        local SettingsView = self.settings_view or H.safeRequire("ui/settings_view")
        if type(SettingsView) ~= "table" or type(SettingsView.new) ~= "function" then
            return nil
        end
        local view = SettingsView:new{
            embedded = true,
            show_top_actions = true,
            viewport_w = screen_w,
            viewport_h = viewport_h,
            plugin = self.plugin,
            plugin_dir = self.plugin_dir,
            api_client = self.api_client,
            storage = self._storage,
            storage_opts = self.storage_opts,
            usb_auth = self._usb_auth,
            launcher = self._launcher,
            diag = self.diag or self._diag,
            device_id = self.device_id,
            device = self.device,
            screen = self.screen,
            direct_launch = self.direct_launch,
            text_scale = self.text_scale,
            theme = self._raw_theme,
            widgets = self._raw_widgets,
            modal_sheet = self._raw_modal_sheet,
            ui_manager = self.ui_manager,
            network_mgr = self.network_mgr,
            offline_downloader_fn = function()
                return self:_getOfflineDownloader()
            end,
            offline_scope_key_fn = function()
                return self:_resolveOfflineScopeKey()
            end,
            on_open_offline_book = function(book, ctx)
                return self:openBook(book, ctx)
            end,
            on_offline_changed = function()
                if self.mode == "shelf" and self.is_offline then
                    self:_loadOfflineShelf()
                end
            end,
            on_open_search = function()
                self:openSearchDialog()
            end,
            on_exit_app = function()
                self:exitBookshelf()
            end,
            on_lockscreen_cover_toggled = function(enabled)
                self:_handleLockscreenCoverToggled(enabled)
            end,
            on_keep_wifi_alive_toggled = function(enabled)
                self:_handleKeepWifiAliveToggled(enabled)
            end,
            on_auth_changed = function(reason_or_auth, maybe_auth)
                local auth_tbl = type(maybe_auth) == "table" and maybe_auth or reason_or_auth
                self:_handleSettingsAuthChanged(auth_tbl)
            end,
            on_display_changed = function(prefs)
                self:_handleSettingsDisplayChanged(prefs)
            end,
            on_theme_mode_changed = function(mode)
                self:applyThemeMode(mode)
            end,
            on_language_changed = function(mode)
                self:_onLanguageChanged(mode)
            end,
            on_remote_control_changed = function(enabled)
                self:setRemoteControlEnabled(enabled)
            end,
            on_prefs_changed = function(key, val, prefs)
                if key == "exit_to_native" then
                    self.exit_to_native = (val ~= false)
                elseif key == "theme_mode" then
                    self:applyThemeMode(val)
                elseif key == "remote_control_enabled" then
                    self:setRemoteControlEnabled(val)
                elseif key == "grid_density"
                    or key == "text_scale"
                    or key == "icon_label_mode"
                    or key == "auto_full_refresh_pages"
                    or key == "shelf_full_refresh_every"
                then
                    self:_handleSettingsDisplayChanged(prefs)
                end
            end,
            on_cache_cleared = function()
                self:_handleSettingsCacheCleared()
            end,
            on_switch_server = function()
                self:showSetupView({ initial_server_url = self.auth and self.auth.server_url or "" })
            end,
            on_exit_to_koreader = function()
                self:exitBookshelf({ switch_to_koreader = true })
            end,
            on_dirty = function(mode)
                if mode == "full" then
                    local ui_mgr = self:_getUIManager()
                    self.last_refresh_mode = "full"
                    if ui_mgr and type(ui_mgr.setDirty) == "function" then
                        ui_mgr:setDirty("all", "full")
                    end
                else
                    self:_setDirty(mode or "ui")
                end
            end,
            on_rebuild = function()
                if self.mode == "shelf" and self.active_tab == "settings" then
                    self.layout = self:getFocusLayout()
                    self:_clampFocusSelection()
                end
            end,
            on_back = function()
                self:_setDirty("ui")
            end,
        }
        self._embedded_settings = view
        return view
    end
end

return ShellSubviews
