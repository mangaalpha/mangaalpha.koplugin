--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Atomic settings mutation, proxy probing, server offload, logout, cache purge,
and redacted diagnostic upload mixin attached onto `SettingsView` via
`SettingsActions.attach(SettingsView, helpers)`:
- Device-scoped display/behavior preferences (`cfg.devices[device_id].device_prefs`)
  and atomic `insecure_tls` toggle;
- Network proxy mode/config save, validation, and connectivity probe dialog;
- Server offload preset/anti-rainbow persistence and local-only remote-control toggle;
- Confirm-gated outbox-flushing logout, cache-only `clearTempCache`, and manual
  redacted diagnostic log upload.
--]]--

-- INVARIANT(§1.3, §1.4, §1.5)

local SettingsBlocks = require("ui/settings_blocks")
local ProxyTunnel = require("net/proxy_tunnel")
local DefaultOffloadClient = require("reader/offload_client")
local I18n = require("ui/i18n")

local _ = I18n.t
local SettingsActions = {}

local DEFAULT_VALID_DENSITIES = {
    large = true,
    standard = true,
    compact = true,
}

local VALID_PROXY_MODES = {
    off = true,
    auto = true,
    always = true,
}

local VALID_OFFLOAD_MODES = {
    auto = true,
    crisp_bw = true,
    balanced = true,
    fast = true,
    custom = true,
    off = true,
}

local VALID_ANTI_MOIRE = {
    auto = true,
    pure = true,
    strong = true,
    off = true,
}

local VALID_DITHER = {
    floyd16 = true,
    atkinson16 = true,
    bayer16 = true,
    none = true,
    preset = true,
}

local VALID_SHARPEN = {
    standard = true,
    soft = true,
    strong = true,
    off = true,
}

local VALID_LANGUAGE_MODES = {
    auto = true,
    zh_CN = true,
    en = true,
}

local VALID_ICON_LABEL_MODES = {
    icon_text = true,
    icon_only = true,
}

local DEFAULT_OFFLOAD_MODE_LABELS = {
    auto = "自动",
    crisp_bw = "锐利黑白",
    balanced = "平衡",
    fast = "极速",
    custom = "自定义",
    off = "关闭",
}

function SettingsActions.attach(SettingsView, helpers)
    local Util = (type(helpers) == "table" and helpers.Util) or SettingsBlocks.Util
    local OffloadClient = (type(helpers) == "table" and helpers.OffloadClient) or DefaultOffloadClient
    local VALID_DENSITIES = (type(helpers) == "table" and helpers.VALID_DENSITIES) or DEFAULT_VALID_DENSITIES
    local OFFLOAD_MODE_LABELS = (type(helpers) == "table" and helpers.OFFLOAD_MODE_LABELS) or DEFAULT_OFFLOAD_MODE_LABELS

    -- ========================================================================
    -- Device Preferences & TLS Security Actions
    -- ========================================================================

    -- Device/display prefs write ONLY to cfg.devices[device_id].device_prefs, never cfg.global.
    function SettingsView:setLanguage(mode)
        if not VALID_LANGUAGE_MODES[mode] then
            return false, "invalid_language_mode"
        end
        local cfg = self:_loadConfigSafe()
        local node = self.storage.ensureDeviceNode(cfg, self.device_id, self.hardware_profile)
        node.device_prefs.language = mode
        local ok, err = self.storage.saveConfig(cfg, self.storage_opts)
        if not ok then
            self.status_text = _("保存语言设置失败：") .. Util.sanitizeUiText(err, self.diag, cfg.auth)
            self:rebuild()
            return false, err
        end
        local rs = self:_getReaderSettings()
        if rs and type(rs.setSetting) == "function" then
            pcall(rs.setSetting, rs, "device", nil, "language", mode)
        end

        I18n.setLanguageMode(mode)
        self.config = cfg
        self.device_prefs = self:_extractDevicePrefs(cfg)
        local lang_label = (mode == "zh_CN") and "简体中文" or ((mode == "en") and "English" or _("跟随系统"))
        self.status_text = I18n.f("界面语言已切换为：%s", lang_label)
        self:rebuild()
        self:_markDirty("full")

        if type(self.on_language_changed) == "function" then
            self.on_language_changed(mode, self)
        end
        if type(self.on_prefs_changed) == "function" then
            self.on_prefs_changed("language", mode, Util.copyTable(self.device_prefs))
        end
        return true, nil
    end

    function SettingsView:setDevicePref(key, value)
        if type(key) ~= "string" or key == "" then
            return false, "invalid_pref_key"
        end
        if key == "language" then
            return self:setLanguage(value)
        end

        local norm_val = value
        if key == "grid_density" then
            if not VALID_DENSITIES[value] then
                return false, "invalid_grid_density"
            end
        elseif key == "icon_label_mode" then
            if not VALID_ICON_LABEL_MODES[value] then
                return false, "invalid_icon_label_mode"
            end
            norm_val = value
        elseif key == "text_scale" then
            local num = tonumber(value)
            if not num then
                return false, "invalid_text_scale"
            end
            norm_val = self.theme.clampTextScale(num)
        elseif key == "auto_full_refresh_pages" or key == "shelf_full_refresh_every" then
            local num = tonumber(value)
            if not num or num < 0 or math.floor(num) ~= num then
                return false, "invalid_refresh_interval"
            end
            norm_val = num
        elseif key == "exit_to_native" or key == "lockscreen_manga_cover"
            or key == "keep_wifi_alive" or key == "auto_delete_read_offline" then
            norm_val = (value == true)
        end

        local cfg = self:_loadConfigSafe()
        local node = self.storage.ensureDeviceNode(cfg, self.device_id, self.hardware_profile)
        node.device_prefs[key] = norm_val
        if key == "auto_full_refresh_pages" then
            node.device_prefs.shelf_full_refresh_every = norm_val
        elseif key == "shelf_full_refresh_every" then
            node.device_prefs.auto_full_refresh_pages = norm_val
        end

        local ok, err = self.storage.saveConfig(cfg, self.storage_opts)
        if not ok then
            self.status_text = _("保存本机设置失败：") .. Util.sanitizeUiText(err, self.diag, cfg.auth)
            self:rebuild()
            return false, err
        end
        local rs = self:_getReaderSettings()
        if rs and type(rs.setSetting) == "function" then
            pcall(rs.setSetting, rs, "device", nil, key, norm_val)
            if key == "auto_full_refresh_pages" then
                pcall(rs.setSetting, rs, "device", nil, "shelf_full_refresh_every", norm_val)
            elseif key == "shelf_full_refresh_every" then
                pcall(rs.setSetting, rs, "device", nil, "auto_full_refresh_pages", norm_val)
            end
        end

        self.config = cfg
        self.device_prefs = self:_extractDevicePrefs(cfg)
        if key == "text_scale" then
            self.text_scale = norm_val
        end
        self.status_text = _("已保存本机显示偏好")
        self:rebuild()
        self:_markDirty((key == "icon_label_mode") and "full" or "ui")

        if key == "lockscreen_manga_cover" then
            if type(self.on_lockscreen_cover_toggled) == "function" then
                self.on_lockscreen_cover_toggled(norm_val)
            elseif type(self.plugin) == "table" then
                if norm_val == false and type(self.plugin.restoreLockscreenCover) == "function" then
                    pcall(self.plugin.restoreLockscreenCover, self.plugin)
                elseif norm_val == true and type(self.plugin.applyLockscreenCover) == "function" then
                    local has_cover = true
                    if self.storage and type(self.storage.findActiveScreensaverCover) == "function" then
                        local ok_c, cp = pcall(self.storage.findActiveScreensaverCover, self.storage_opts)
                        has_cover = ok_c and type(cp) == "string" and cp ~= ""
                    end
                    if has_cover then
                        pcall(self.plugin.applyLockscreenCover, self.plugin)
                    end
                end
            end
        elseif key == "keep_wifi_alive" then
            if type(self.on_keep_wifi_alive_toggled) == "function" then
                self.on_keep_wifi_alive_toggled(norm_val)
            end
        end

        if type(self.on_prefs_changed) == "function" then
            self.on_prefs_changed(key, norm_val, Util.copyTable(self.device_prefs))
        elseif type(self.on_display_changed) == "function" then
            self.on_display_changed(Util.copyTable(self.device_prefs))
        end
        return true, nil
    end

    function SettingsView:setIconLabelMode(mode)
        return self:setDevicePref("icon_label_mode", mode)
    end

    function SettingsView:toggleInsecureTls(flag)
        local cur = type(self.config.auth) == "table" and self.config.auth.insecure_tls == true
        local next_val
        if flag == nil then
            next_val = not cur
        else
            next_val = (flag == true)
        end

        local ok, err = self.storage.saveAuth({ insecure_tls = next_val }, self.storage_opts)
        if not ok then
            self.status_text = _("保存 HTTPS 选项失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth)
            self:rebuild()
            return false, err
        end

        self.config = self:_loadConfigSafe()
        if self.api_client and type(self.api_client.setInsecureTls) == "function" then
            self.api_client:setInsecureTls(next_val)
        end
        self.status_text = next_val and _("已允许内网自签 HTTPS") or _("已关闭内网自签 HTTPS")
        self:rebuild()
        self:_markDirty("ui")
        return true, nil
    end

    -- ========================================================================
    -- Network Proxy Save & Connectivity Probe Actions
    -- ========================================================================

    function SettingsView:setProxyMode(mode)
        if not VALID_PROXY_MODES[mode] then
            return false, "invalid_proxy_mode"
        end
        -- Preserves existing proxy_url/username/password when switching to "off".
        local ok, err = self.storage.saveAuth({ proxy_mode = mode }, self.storage_opts)
        if not ok then
            self.status_text = _("保存代理模式失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth)
            self:rebuild()
            return false, err
        end
        self.config = self:_loadConfigSafe()
        self:_syncProxyToApiClient()
        local label = (mode == "auto") and _("自动") or ((mode == "always") and _("始终") or _("关"))
        self.status_text = _("网络代理模式已切换为：") .. label
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_auth_changed) == "function" then
            self.on_auth_changed("proxy_updated", Util.copyTable(self.config.auth))
        end
        return true, nil
    end

    function SettingsView:saveProxyConfig(fields)
        if type(fields) ~= "table" then
            return false, "invalid_proxy_fields"
        end
        local cur_auth = type(self.config.auth) == "table" and self.config.auth or {}
        local next_url = (fields.proxy_url ~= nil) and tostring(fields.proxy_url):match("^%s*(.-)%s*$")
            or (cur_auth.proxy_url or "")
        local next_user = (fields.proxy_username ~= nil) and tostring(fields.proxy_username)
            or (cur_auth.proxy_username or "")
        local next_pass = (fields.proxy_password ~= nil) and tostring(fields.proxy_password)
            or (cur_auth.proxy_password or "")
        local next_mode = fields.proxy_mode
        if next_mode ~= nil and not VALID_PROXY_MODES[next_mode] then
            return false, "invalid_proxy_mode"
        end

        if next_url ~= "" then
            local parsed, parse_err = ProxyTunnel.parseConfig({
                proxy_url = next_url,
                proxy_username = next_user,
                proxy_password = next_pass,
            })
            if not parsed then
                local safe_err = Util.sanitizeUiText(parse_err or "invalid proxy url", self.diag, {
                    proxy_url = next_url, proxy_username = next_user, proxy_password = next_pass,
                })
                self.status_text = _("代理配置无效：") .. safe_err
                self:rebuild()
                self:_markDirty("ui")
                return false, parse_err or "invalid_proxy_url"
            end
        end

        local patch = {}
        if fields.proxy_url ~= nil then patch.proxy_url = next_url end
        if fields.proxy_username ~= nil then patch.proxy_username = next_user end
        if fields.proxy_password ~= nil then patch.proxy_password = next_pass end
        if next_mode ~= nil then patch.proxy_mode = next_mode end

        local ok, err = self.storage.saveAuth(patch, self.storage_opts)
        if not ok then
            self.status_text = _("保存网络代理配置失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth)
            self:rebuild()
            return false, err
        end
        self.config = self:_loadConfigSafe()
        self:_syncProxyToApiClient()
        self.status_text = _("已保存网络代理配置")
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_auth_changed) == "function" then
            self.on_auth_changed("proxy_updated", Util.copyTable(self.config.auth))
        end
        return true, nil
    end

    function SettingsView:openProxyConfigDialog(opts)
        return Util.openProxyConfigDialog(self, opts)
    end

    function SettingsView:testProxyConnection(opts, cb)
        if type(opts) == "function" and cb == nil then
            cb, opts = opts, {}
        end
        local options = type(opts) == "table" and opts or {}
        local auth = type(self.config.auth) == "table" and self.config.auth or {}
        local server_url = (type(options.server_url) == "string" and options.server_url ~= "")
            and options.server_url
            or ((type(auth.server_url) == "string" and auth.server_url ~= "") and auth.server_url
                or (self.api_client and self.api_client.server_url or ""))

        if type(server_url) ~= "string" or server_url == "" then
            local msg = _("请先配置服务器地址后再测试连接")
            self.status_text = msg
            self:rebuild()
            self:_markDirty("ui")
            if type(cb) == "function" then cb(false, { ok = false, error = "missing_server_url" }, msg) end
            return false, "missing_server_url"
        end

        local runner, runner_obj = nil, nil
        if type(self.api_client) == "table" and type(self.api_client.testProxyConnection) == "function" then
            runner, runner_obj = self.api_client.testProxyConnection, self.api_client
        elseif type(self.api_client) == "table" and type(self.api_client.pool) == "table"
            and type(self.api_client.pool.testProxyConnection) == "function" then
            runner, runner_obj = self.api_client.pool.testProxyConnection, self.api_client.pool
        elseif type(self.pool) == "table" and type(self.pool.testProxyConnection) == "function" then
            runner, runner_obj = self.pool.testProxyConnection, self.pool
        end

        if not runner then
            local msg = _("当前环境不支持代理探活测试")
            self.status_text = msg
            self:rebuild()
            self:_markDirty("ui")
            if type(cb) == "function" then cb(false, { ok = false, error = "proxy_test_unavailable" }, msg) end
            return false, "proxy_test_unavailable"
        end

        local test_opts = { insecure_tls = auth.insecure_tls == true }
        if type(auth.proxy_url) == "string" and auth.proxy_url ~= "" then
            test_opts.proxy_url = auth.proxy_url
            test_opts.proxy_username = auth.proxy_username
            test_opts.proxy_password = auth.proxy_password
        end

        local this = self
        runner(runner_obj, server_url, test_opts, function(arg1, arg2)
            local ok_probe, res, summary = Util.formatProxyTestResult(arg1, arg2, auth, this.diag)
            this.status_text = summary
            this:rebuild()
            this:_markDirty("ui")
            if options.show_dialog ~= false then
                this._active_dialog = this.modal_sheet.showConfirm({
                    title = ok_probe and _("连接测试通过") or _("连接测试失败"),
                    text = summary, message = summary,
                    confirm_text = _("确定"), cancel_text = _("关闭"),
                    text_scale = this.text_scale,
                    ui_manager = options.ui_manager or this.ui_manager,
                    screen = options.screen or this.screen,
                    auto_show = options.auto_show,
                })
            end
            if type(cb) == "function" then
                cb(ok_probe, res, summary)
            end
        end)
        return true, nil
    end

    -- ========================================================================
    -- Server Offload & Local Remote-Control Persistence Actions
    -- ========================================================================

    function SettingsView:setServerOffload(mode_or_patch)
        local cur = self:getServerOffloadConfig()
        local next_cfg = {
            mode = cur.mode,
            anti_moire = cur.anti_moire or "auto",
            dither = cur.dither or "floyd16",
            sharpen = cur.sharpen or "standard",
            anti_rainbow = cur.anti_rainbow == true,
            custom = Util.copyTable(cur.custom),
        }
        if type(mode_or_patch) == "string" then
            if not VALID_OFFLOAD_MODES[mode_or_patch] then
                return false, "invalid_offload_mode"
            end
            next_cfg.mode = mode_or_patch
        elseif type(mode_or_patch) == "table" then
            if mode_or_patch.mode ~= nil then
                if not VALID_OFFLOAD_MODES[mode_or_patch.mode] then
                    return false, "invalid_offload_mode"
                end
                next_cfg.mode = mode_or_patch.mode
            end
            if mode_or_patch.anti_moire ~= nil then
                if not VALID_ANTI_MOIRE[mode_or_patch.anti_moire] then
                    return false, "invalid_offload_anti_moire"
                end
                next_cfg.anti_moire = mode_or_patch.anti_moire
            end
            if mode_or_patch.dither ~= nil then
                if not VALID_DITHER[mode_or_patch.dither] then
                    return false, "invalid_offload_dither"
                end
                next_cfg.dither = mode_or_patch.dither
            end
            if mode_or_patch.sharpen ~= nil then
                if not VALID_SHARPEN[mode_or_patch.sharpen] then
                    return false, "invalid_offload_sharpen"
                end
                next_cfg.sharpen = mode_or_patch.sharpen
            end
            if mode_or_patch.anti_rainbow ~= nil then
                next_cfg.anti_rainbow = (mode_or_patch.anti_rainbow == true)
            end
            if type(mode_or_patch.custom) == "table" then
                next_cfg.custom = Util.copyTable(mode_or_patch.custom)
            end
        else
            return false, "invalid_offload_config"
        end

        local normalized = SettingsView.normalizeOffloadConfig(next_cfg)
        local cfg = self:_loadConfigSafe()
        local node = self.storage.ensureDeviceNode(cfg, self.device_id, self.hardware_profile)
        node.device_prefs.server_offload = Util.copyTable(normalized)
        node.server_offload = Util.copyTable(normalized)
        local ok, err = self.storage.saveConfig(cfg, self.storage_opts)
        if not ok then
            self.status_text = _("保存服务端算力卸载配置失败：") .. Util.sanitizeUiText(err, self.diag, cfg.auth)
            self:rebuild()
            return false, err
        end
        local rs = self:_getReaderSettings()
        if rs and type(rs.setSetting) == "function" then
            pcall(rs.setSetting, rs, "device", nil, "server_offload", normalized)
            local probe = OffloadClient.normalizeOffloadConfig({ anti_moire = "pure" })
            if probe.anti_moire ~= "pure" then
                local cfg2 = self:_loadConfigSafe()
                local n2 = self.storage.ensureDeviceNode(cfg2, self.device_id, self.hardware_profile)
                n2.device_prefs.server_offload = Util.copyTable(normalized)
                n2.server_offload = Util.copyTable(normalized)
                pcall(self.storage.saveConfig, cfg2, self.storage_opts)
                cfg = cfg2
            end
        end
        self.config = cfg
        self.device_prefs = self:_extractDevicePrefs(cfg)
        self.status_text = _("已更新服务端算力卸载：") .. _(OFFLOAD_MODE_LABELS[next_cfg.mode] or next_cfg.mode)
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_prefs_changed) == "function" then
            self.on_prefs_changed("server_offload", self:getServerOffloadConfig(), Util.copyTable(self.device_prefs))
        elseif type(self.on_display_changed) == "function" then
            self.on_display_changed(Util.copyTable(self.device_prefs))
        end
        return true, nil
    end

    function SettingsView:setOffloadAntiMoire(val)
        return self:setServerOffload({ anti_moire = val })
    end

    function SettingsView:setOffloadDither(val)
        return self:setServerOffload({ dither = val })
    end

    function SettingsView:setOffloadSharpen(val)
        return self:setServerOffload({ sharpen = val })
    end

    function SettingsView:setOffloadAntiRainbow(flag)
        return self:setServerOffload({ anti_rainbow = (flag == true) })
    end

    -- Local-only toggle (Q1A): writes strictly to cfg.plugin.remote_control_enabled, never syncs to cloud
    -- and never starts KOReader HTTP Inspector or mutates G_reader_settings.httpinspector.autostart.
    function SettingsView:setRemoteControlEnabled(flag)
        local next_val = (flag == true)
        local cfg = self:_loadConfigSafe()
        cfg.plugin.remote_control_enabled = next_val
        local ok, err = self.storage.saveConfig(cfg, self.storage_opts)
        if not ok then
            self.status_text = _("保存远程翻页开关失败：") .. Util.sanitizeUiText(err, self.diag, cfg.auth)
            self:rebuild()
            return false, err
        end
        self.config = cfg
        self.status_text = next_val and _("已允许外部远程翻页 / 遥控（仅本机）") or _("已关闭外部远程翻页 / 遥控")
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_remote_control_changed) == "function" then
            self.on_remote_control_changed(next_val, self)
        end
        return true, nil
    end

    -- ========================================================================
    -- Account Logout, Cache Purge & Diagnostic Upload Actions
    -- ========================================================================

    function SettingsView:logout(confirmed, cb)
        if confirmed ~= true then
            local dlg = self.modal_sheet.showConfirm({
                title = _("退出登录"),
                text = _("退出登录前将尝试回传离线阅读进度，确认退出吗？"),
                message = _("退出登录前将尝试回传离线阅读进度，确认退出吗？"),
                confirm_text = _("确认退出"),
                cancel_text = _("取消"),
                text_scale = self.text_scale,
                on_confirm = function()
                    self:logout(true, cb)
                end,
                on_cancel = function()
                    if type(cb) == "function" then
                        cb(false, "cancelled")
                    end
                end,
            })
            self._active_dialog = dlg
            return false, "confirmation_required", dlg
        end

        local final_ok, final_err = nil, nil
        self:_bestEffortFlushOutbox(function(flushed, summary)
            local ok, err = self.storage.clearAuth(self.storage_opts)
            final_ok, final_err = ok, err

            self.config = self:_loadConfigSafe()
            if type(self.diag) == "table" and type(self.diag.invalidateSecretsCache) == "function" then
                pcall(self.diag.invalidateSecretsCache, self.diag)
            end
            if self.api_client and type(self.api_client.setApiKey) == "function" then
                self.api_client:setApiKey("")
            end
            self.account.username = nil
            self.account.is_admin = false
            self.status_text = ok and _("已退出登录")
                or (_("退出登录失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth))
            self:rebuild()
            self:_markDirty("ui")

            if type(self.on_auth_changed) == "function" then
                self.on_auth_changed("logout", Util.copyTable(self.config.auth))
            end
            if type(self.on_switch_server) == "function" then
                self.on_switch_server({
                    reason = "logout",
                    flushed = flushed,
                    summary = summary,
                })
            end
            if type(cb) == "function" then
                cb(ok, err, { flushed = flushed, summary = summary })
            end
        end)

        return final_ok, final_err
    end

    -- Clear volatile cache/ ONLY via Storage.clearTempCache; NEVER touch downloads/ or state/.
    function SettingsView:clearTempCache()
        local res = self.storage.clearTempCache(self.storage_opts)
        self.storage_usage = self:computeStorageUsage()
        if type(res) == "table" and res.ok then
            self.status_text = I18n.f(
                "已清理临时缓存：释放 %s（%d 个文件）",
                Util.formatBytes(res.freed_bytes or 0),
                tonumber(res.removed_files) or 0
            )
        else
            local err = type(res) == "table" and res.error or "clear_cache_failed"
            self.status_text = _("清理临时缓存失败：") .. Util.sanitizeUiText(err, self.diag, self.config.auth)
        end
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_cache_cleared) == "function" then
            self.on_cache_cleared(res)
        end
        return res
    end

    function SettingsView:_resolveOfflineDownloader()
        if type(self.offline_downloader_fn) == "function" then
            local ok_d, dl = pcall(self.offline_downloader_fn)
            if ok_d and type(dl) == "table" then
                return dl
            end
        end
        return type(self.offline_downloader) == "table" and self.offline_downloader or nil
    end

    function SettingsView:_resolveOfflineScopeKey()
        if type(self.offline_scope_key_fn) == "function" then
            local ok_s, sk = pcall(self.offline_scope_key_fn)
            if ok_s and type(sk) == "string" and sk ~= "" then
                return sk
            end
        end
        if type(self.scope_key) == "string" and self.scope_key ~= "" then
            return self.scope_key
        end
        local OfflineStore = Util.tryRequire("offline/offline_store")
        local auth = type(self.config) == "table" and type(self.config.auth) == "table" and self.config.auth or {}
        local origin = (type(auth.server_url) == "string" and auth.server_url ~= "") and auth.server_url
            or (type(self.api_client) == "table" and self.api_client.server_url)
            or ""
        local function nonEmpty(v)
            return (type(v) == "string" and v ~= "") and v or nil
        end
        local uid = nonEmpty(type(self.account) == "table" and self.account.username or nil)
            or nonEmpty(auth.username)
            or nonEmpty(type(self.api_client) == "table" and self.api_client.username or nil)
        if uid == nil and type(self.api_client) == "table"
            and type(self.api_client.scope_key) == "string" and self.api_client.scope_key ~= "" then
            return self.api_client.scope_key
        end
        if origin ~= "" and type(OfflineStore) == "table" and type(OfflineStore.computeScopeKey) == "function" then
            return OfflineStore.computeScopeKey(origin, uid or "default")
        end
        return nil
    end

    function SettingsView:openOfflineManager(opts)
        local OfflineUI = Util.tryRequire("ui/offline_ui")
        if type(OfflineUI) ~= "table" or type(OfflineUI.openOfflineManager) ~= "function" then
            self.status_text = _("离线缓存管理模块不可用")
            self:rebuild()
            self:_markDirty("ui")
            return nil, "offline_ui_unavailable"
        end
        local options = type(opts) == "table" and opts or {}
        local scope_key = options.scope_key or self:_resolveOfflineScopeKey()
        local dlg = OfflineUI.openOfflineManager({
            offline_store = options.offline_store,
            downloader = options.downloader or self:_resolveOfflineDownloader(),
            scope_key = scope_key,
            storage_opts = self.storage_opts,
            modal_sheet = self.modal_sheet,
            theme = self.theme,
            screen = options.screen or self.screen,
            ui_manager = options.ui_manager or self.ui_manager,
            text_scale = self.text_scale,
            auto_show = options.auto_show,
            on_open_book = options.on_open_book or self.on_open_offline_book,
            on_changed = function(action, res)
                self.storage_usage = self:computeStorageUsage()
                if action == "clear_read" and type(res) == "table" then
                    self.status_text = I18n.f(
                        "已清理已读离线缓存：%d 卷（释放 %s）",
                        tonumber(res.deleted_count) or 0,
                        Util.formatBytes(res.freed_bytes or 0)
                    )
                end
                if not self._closed then
                    self:rebuild()
                    self:_markDirty("ui")
                end
                if type(self.on_offline_changed) == "function" then
                    self.on_offline_changed(action, res)
                end
            end,
        })
        self._active_dialog = dlg
        return dlg, nil
    end

    function SettingsView:clearReadOfflineCache(opts)
        local OfflineStore = (type(opts) == "table" and opts.offline_store) or Util.tryRequire("offline/offline_store")
        if type(OfflineStore) ~= "table" or type(OfflineStore.clearReadOfflineBooks) ~= "function" then
            self.status_text = _("离线缓存模块不可用")
            self:rebuild()
            self:_markDirty("ui")
            return { deleted_count = 0, freed_bytes = 0 }
        end
        local scope_key = (type(opts) == "table" and opts.scope_key) or self:_resolveOfflineScopeKey()
        local res = (type(scope_key) == "string" and scope_key ~= "")
            and OfflineStore.clearReadOfflineBooks(scope_key, self.storage_opts)
            or { deleted_count = 0, freed_bytes = 0 }
        self.storage_usage = self:computeStorageUsage()
        self.status_text = I18n.f(
            "已清理已读离线缓存：%d 卷（释放 %s）",
            tonumber(res.deleted_count) or 0,
            Util.formatBytes(res.freed_bytes or 0)
        )
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_offline_changed) == "function" then
            self.on_offline_changed("clear_read", res)
        end
        return res
    end

    function SettingsView:checkPluginUpdate(opts)
        local options = type(opts) == "table" and opts or {}
        local UpdaterDialog = options.updater_dialog or Util.tryRequire("ui/updater_dialog")
        if type(UpdaterDialog) ~= "table" or type(UpdaterDialog.open) ~= "function" then
            self.status_text = _("插件更新模块不可用")
            self:rebuild()
            self:_markDirty("ui")
            return nil, "updater_unavailable"
        end
        if self._updater_dialog and type(self._updater_dialog.close) == "function" then
            pcall(self._updater_dialog.close, self._updater_dialog)
        end
        local this = self
        local dlg_ctrl
        dlg_ctrl = UpdaterDialog.open({
            plugin_dir = options.plugin_dir or self.plugin_dir,
            auth = self.config and self.config.auth or nil,
            proxy_config = self.config and self.config.auth or nil,
            current_version = options.current_version,
            text_scale = self.text_scale,
            ui_manager = options.ui_manager or self.ui_manager,
            network_mgr = options.network_mgr or self.network_mgr,
            screen = options.screen or self.screen,
            modal_sheet = self.modal_sheet,
            updater = options.updater,
            updater_opts = options.updater_opts,
            diag = self.diag,
            auto_show = options.auto_show,
            sync_schedule = options.sync_schedule,
            on_status_change = function(_state, summary)
                if type(summary) == "string" and summary ~= "" then
                    this.status_text = summary
                    if not this._closed then
                        this:rebuild()
                        this:_markDirty("ui")
                    end
                end
            end,
            on_close = function()
                if this._updater_dialog == dlg_ctrl then
                    this._updater_dialog = nil
                end
            end,
        })
        self._updater_dialog = dlg_ctrl
        return dlg_ctrl, nil
    end

    function SettingsView:uploadDiagReport(cb)
        if not self.diag or type(self.diag.uploadNow) ~= "function" then
            self.status_text = _("诊断日志模块不可用")
            self:rebuild()
            if type(cb) == "function" then
                cb(false, "diag_unavailable")
            end
            return false, "diag_unavailable"
        end

        local ok_call, payload_or_err = self.diag:uploadNow(
            self.api_client,
            "manual-settings",
            function(upload_ok, resp_or_err, meta)
                if upload_ok then
                    self.status_text = _("脱敏诊断日志上传成功")
                else
                    local safe_err = Util.sanitizeUiText(resp_or_err or "upload_failed", self.diag, self.config.auth)
                    self.status_text = _("诊断日志上传失败：") .. safe_err
                end
                self:rebuild()
                self:_markDirty("ui")
                if type(cb) == "function" then
                    cb(upload_ok, resp_or_err, meta)
                end
            end
        )
        return ok_call, payload_or_err
    end
end

return SettingsActions
