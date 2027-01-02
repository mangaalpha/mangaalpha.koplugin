--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Acknowledgements & Third-Party Attribution (AGPL-3.0):
- KOReader Contributors (https://github.com/koreader/koreader) — plugin host,
  WidgetContainer, Dispatcher, DocumentRegistry, and ReaderUI architecture.
- hugo1120/opdsforcomic.koplugin (https://github.com/hugo1120/opdsforcomic.koplugin,
  derived from KOReader's opds.koplugin) — inspiration for e-ink manga plugin ergonomics.

Plugin entrypoint: safe DocumentRegistry shortcut provider, NickelMenu/KUAL
direct-launch & EPUB return-to-bookshelf handoff, offline-first bookshelf shell,
and full FileManager + ReaderUI lifecycle hooks (UD-02, UD-04, UD-05).
--]]--

local Dispatcher = require("dispatcher")
local DocumentRegistry = require("document/documentregistry")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local unpack_fn = unpack

local function noop() end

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

local I18n = safeRequire("ui.i18n") or safeRequire("ui/i18n")
local _ = (type(I18n) == "table" and type(I18n.t) == "function") and I18n.t or require("gettext")

local function urlEncodePath(str)
    return (tostring(str):gsub("([^A-Za-z0-9%-_%.~])", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end

local function readReaderSetting(settings, key)
    if type(settings) ~= "table" or type(settings.readSetting) ~= "function" then
        return nil, false
    end
    local ok_r, val = pcall(settings.readSetting, settings, key)
    if not ok_r then
        return nil, false
    end
    if type(settings.has) == "function" then
        local ok_h, exists = pcall(settings.has, settings, key)
        if ok_h and type(exists) == "boolean" then
            return val, exists
        end
    end
    return val, val ~= nil
end

local function deleteReaderSetting(settings, key)
    if type(settings) ~= "table" then
        return
    end
    if type(settings.delSetting) == "function" then
        pcall(settings.delSetting, settings, key)
    elseif type(settings.saveSetting) == "function" then
        pcall(settings.saveSetting, settings, key, nil)
    end
end

local function getReaderSettings(inst, opts)
    if type(opts) == "table" and opts.reader_settings ~= nil then
        return opts.reader_settings or nil
    end
    if type(inst) == "table" and inst.reader_settings ~= nil then
        return inst.reader_settings or nil
    end
    return G_reader_settings
end

local function buildShortcutProviderSpec(launcher_mod, plugin_name)
    if launcher_mod and type(launcher_mod.buildShortcutProviderSpec) == "function" then
        return launcher_mod.buildShortcutProviderSpec(plugin_name)
    end
    return {
        provider = plugin_name,
        provider_name = _("MangaAlpha"),
        order = 30,
        disable_file = true,
        disable_type = false,
        mimetype = "application/x-mangaalpha",
        extensions = { "mangaalpha" },
        enabled_func = function()
            return false
        end,
    }
end

local function extractDirectLaunchFlag(state, extra, launcher_mod, current_flag)
    if type(state) == "table" and state.direct_launch ~= nil then
        return state.direct_launch and true or false
    end
    if type(extra) == "table" and extra.direct_launch ~= nil then
        return extra.direct_launch and true or false
    end
    if type(extra) == "boolean" then
        return extra
    end
    if launcher_mod and type(launcher_mod.isDirectLaunch) == "function" then
        local ok, flag = pcall(launcher_mod.isDirectLaunch)
        if ok and type(flag) == "boolean" then
            return flag
        end
    end
    if launcher_mod and type(launcher_mod.isDirectLaunchSession) == "function" then
        local ok, flag = pcall(launcher_mod.isDirectLaunchSession)
        if ok and type(flag) == "boolean" then
            return flag
        end
    end
    return current_flag and true or false
end

-- Module-level guard ensuring DocumentRegistry:addProvider runs at most once per KOReader process.
local shortcut_provider_registered = false

-- NOTE: Deliberately omit is_fm_only = true so ReaderUI instances also receive online EPUB progress hooks.
local MangaAlpha = WidgetContainer:extend{
    name = "mangaalpha",
    is_doc_only = false,
}

function MangaAlpha:_getDiag()
    if self.diag then
        return self.diag
    end
    if not self._diag then
        local DiagLogger = safeRequire("diag_logger")
        if DiagLogger and type(DiagLogger.default) == "function" then
            self._diag = DiagLogger.default()
        elseif DiagLogger and type(DiagLogger.new) == "function" then
            self._diag = DiagLogger.new()
        else
            -- Minimal fallback shim if diag_logger is unavailable.
            self._diag = {
                record = noop,
                xpcall = function(_self, _tag, fn, ...)
                    return pcall(fn, ...)
                end,
            }
        end
        self:_wireDiagProviders(self._diag)
    end
    return self._diag
end

function MangaAlpha:_wireDiagProviders(diag)
    if type(diag) ~= "table" then
        return
    end
    if type(diag.setApiClientProvider) == "function" then
        diag:setApiClientProvider(function()
            return self:_getApiClient()
        end)
    end
    if type(diag.setSecretsProvider) == "function" then
        diag:setSecretsProvider(function()
            return self:_loadSecretsForDiag()
        end)
    end
end

function MangaAlpha:_loadSecretsForDiag()
    local storage = self:_getStorage()
    if not storage then
        return nil
    end
    local target = storage
    if type(storage.default) == "function" then
        local ok_def, inst = pcall(storage.default)
        if ok_def and type(inst) == "table" then
            target = inst
        end
    end
    local creds
    if type(target.loadConfig) == "function" then
        local ok, cfg = pcall(target.loadConfig, self.storage_opts)
        if ok and type(cfg) == "table" and type(cfg.auth) == "table" then
            creds = cfg.auth
        end
    elseif type(target.loadCredentials) == "function" then
        local ok, res = pcall(target.loadCredentials, target)
        if ok and type(res) == "table" then
            creds = res
        end
    elseif type(target.getCredentials) == "function" then
        local ok, res = pcall(target.getCredentials, target)
        if ok and type(res) == "table" then
            creds = res
        end
    end
    if type(creds) ~= "table" then
        return nil
    end
    local out = {
        api_key = creds.api_key,
        server_url = creds.server_url,
    }
    if type(creds.proxy_url) == "string" and creds.proxy_url ~= "" then
        out.proxy_url = creds.proxy_url
    end
    if type(creds.proxy_username) == "string" and creds.proxy_username ~= "" then
        out.proxy_username = creds.proxy_username
    end
    if type(creds.proxy_password) == "string" and creds.proxy_password ~= "" then
        out.proxy_password = creds.proxy_password
    end
    return out
end

local function isLoopbackUrl(url)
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

function MangaAlpha:_loadStoredConfig()
    local storage = self:_getStorage()
    if not storage or type(storage.loadConfig) ~= "function" then
        return nil
    end
    local ok_cfg, cfg = pcall(storage.loadConfig, self.storage_opts)
    if ok_cfg and type(cfg) == "table" then
        return cfg
    end
    return nil
end

function MangaAlpha:_getHostScreen()
    if self.screen ~= nil then
        return self.screen
    end
    if type(self.ui) == "table" and self.ui.screen ~= nil then
        return self.ui.screen
    end
    local dev_mod = safeRequire("device")
    if type(dev_mod) == "table" and dev_mod.screen ~= nil then
        return dev_mod.screen
    end
    return nil
end

local function appendModelCandidates(candidates, dev_mod)
    if type(dev_mod) ~= "table" or type(dev_mod.model) ~= "string" or dev_mod.model == "" then
        return
    end
    local OffloadClient = safeRequire("reader/offload_client")
    if type(OffloadClient) == "table" and type(OffloadClient.sanitizeDeviceId) == "function" then
        local clean = OffloadClient.sanitizeDeviceId(dev_mod.model, "default-device")
        if type(clean) == "string" and clean ~= "" and clean ~= dev_mod.model then
            candidates[#candidates + 1] = clean
        end
    end
    candidates[#candidates + 1] = dev_mod.model
end

function MangaAlpha:_applySavedThemeMode(cfg_override)
    local cfg = type(cfg_override) == "table" and cfg_override or self:_loadStoredConfig()
    local mode = nil
    if type(cfg) == "table" then
        if type(cfg.devices) == "table" then
            local candidates = {}
            if type(self._active_shell) == "table"
                and type(self._active_shell.device_id) == "string"
                and self._active_shell.device_id ~= "" then
                candidates[#candidates + 1] = self._active_shell.device_id
            end
            local dev_id = self:_resolveDeviceId()
            if type(dev_id) == "string" and dev_id ~= "" then
                candidates[#candidates + 1] = dev_id
            end
            local dev_mod = safeRequire("device")
            appendModelCandidates(candidates, dev_mod)
            candidates[#candidates + 1] = "default-device"
            candidates[#candidates + 1] = "default"
            for i = 1, #candidates do
                local node = cfg.devices[candidates[i]]
                if type(node) == "table" and type(node.device_prefs) == "table"
                    and type(node.device_prefs.theme_mode) == "string" and node.device_prefs.theme_mode ~= "" then
                    mode = node.device_prefs.theme_mode
                    break
                end
            end
        end
        if mode == nil then
            local disp = rawget(cfg, "display")
            if type(disp) == "table" and type(disp.theme_mode) == "string" and disp.theme_mode ~= "" then
                mode = disp.theme_mode
            end
        end
    end
    local Theme = self.theme or package.loaded["ui.theme"] or safeRequire("ui.theme") or safeRequire("ui/theme")
    local screen = self:_getHostScreen()
    local resolved = mode or "follow_host"
    if type(Theme) == "table" and type(Theme.normalizeThemeMode) == "function" then
        resolved = Theme.normalizeThemeMode(mode)
    end
    if type(Theme) == "table" and type(Theme.setThemeMode) == "function" then
        pcall(Theme.setThemeMode, resolved, screen)
    end
    local t_dot = package.loaded["ui.theme"]
    if type(t_dot) == "table" and t_dot ~= Theme and type(t_dot.setThemeMode) == "function" then
        pcall(t_dot.setThemeMode, resolved, screen)
    end
    local t_slash = package.loaded["ui/theme"]
    if type(t_slash) == "table" and t_slash ~= Theme and t_slash ~= t_dot and type(t_slash.setThemeMode) == "function" then
        pcall(t_slash.setThemeMode, resolved, screen)
    end
    return resolved
end

function MangaAlpha:_applySavedLanguageMode(cfg_override)
    local cfg = type(cfg_override) == "table" and cfg_override or self:_loadStoredConfig()
    local lang = nil
    if type(cfg) == "table" and type(cfg.devices) == "table" then
        local candidates = {}
        if type(self._active_shell) == "table"
            and type(self._active_shell.device_id) == "string"
            and self._active_shell.device_id ~= "" then
            candidates[#candidates + 1] = self._active_shell.device_id
        end
        local dev_id = self:_resolveDeviceId()
        if type(dev_id) == "string" and dev_id ~= "" then
            candidates[#candidates + 1] = dev_id
        end
        local dev_mod = safeRequire("device")
        appendModelCandidates(candidates, dev_mod)
        candidates[#candidates + 1] = "default-device"
        candidates[#candidates + 1] = "default"
        for i = 1, #candidates do
            local node = cfg.devices[candidates[i]]
            if type(node) == "table" and type(node.device_prefs) == "table"
                and type(node.device_prefs.language) == "string" and node.device_prefs.language ~= "" then
                lang = node.device_prefs.language
                break
            end
        end
    end
    local i18n_mod = I18n or safeRequire("ui.i18n") or safeRequire("ui/i18n")
    if type(lang) == "string" and lang ~= ""
        and type(i18n_mod) == "table" and type(i18n_mod.setLanguageMode) == "function" then
        return i18n_mod.setLanguageMode(lang)
    end
    if type(i18n_mod) == "table" and type(i18n_mod.getLanguageMode) == "function" then
        return i18n_mod.getLanguageMode()
    end
    return "auto"
end

function MangaAlpha:_resolveDeviceId()
    local raw = nil
    if type(self.device_id) == "string" and self.device_id ~= "" then
        raw = self.device_id
    else
        local client = self.api_client or self._api_client
        if type(client) == "table" and type(client.device_id) == "string" and client.device_id ~= "" then
            raw = client.device_id
        else
            local settings = getReaderSettings(self, nil)
            if type(settings) == "table" and type(settings.readSetting) == "function" then
                local ok, setting_id = pcall(settings.readSetting, settings, "device_id")
                if ok and type(setting_id) == "string" and setting_id ~= "" then
                    raw = setting_id
                end
            end
            if raw == nil and type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
                raw = DEVICE_ID
            end
        end
    end
    if raw == nil then
        return nil
    end
    local OffloadClient = safeRequire("reader/offload_client")
    if type(OffloadClient) == "table" and type(OffloadClient.sanitizeDeviceId) == "function" then
        local clean = OffloadClient.sanitizeDeviceId(raw, "default-device")
        return clean
    end
    return raw
end

local function isPluginReceiver(val)
    return type(val) == "table"
        and (val == MangaAlpha or val.name == "mangaalpha" or type(val._getStorage) == "function")
end

local function resolveReceiverAndArg(first, second)
    if isPluginReceiver(first) then
        return first, second
    end
    return MangaAlpha, first
end

function MangaAlpha:_isOnlineEpubSessionActive()
    if not (self.ui and self.ui.document) then
        return false
    end
    local bridge = self:_getNativeEpubBridge()
    if type(bridge) ~= "table" then
        return false
    end
    local session = nil
    if type(bridge.getActiveSession) == "function" then
        local ok_s, res_s = pcall(bridge.getActiveSession, bridge)
        if ok_s then
            session = res_s
        end
    elseif type(bridge._active_session) == "table" then
        session = bridge._active_session
    end
    if type(session) ~= "table" or session.closing == true then
        return false
    end
    local doc = self.ui.document
    local doc_file = type(doc) == "table" and (doc.file or doc.file_path) or nil
    if type(doc_file) == "string" and doc_file ~= ""
        and type(session.epub_path) == "string" and session.epub_path ~= ""
        and doc_file ~= session.epub_path then
        return false
    end
    return true
end

function MangaAlpha:_readDeviceBoolPref(pref_key, default_val, opts)
    local fallback = default_val ~= false
    local storage = (type(opts) == "table" and opts.storage) or self:_getStorage()
    if not storage or type(storage.loadConfig) ~= "function" then
        return fallback
    end
    local storage_opts = (type(opts) == "table" and opts.storage_opts) or self.storage_opts
    local ok_cfg, cfg = pcall(storage.loadConfig, storage_opts)
    if not ok_cfg or type(cfg) ~= "table" or type(cfg.devices) ~= "table" then
        return fallback
    end

    local dev_id = nil
    if type(self._active_shell) == "table"
        and type(self._active_shell.device_id) == "string"
        and self._active_shell.device_id ~= "" then
        dev_id = self._active_shell.device_id
    end
    if not dev_id then
        dev_id = self:_resolveDeviceId()
    end

    local candidates = {}
    if type(dev_id) == "string" and dev_id ~= "" then
        candidates[1] = dev_id
    else
        local dev_mod = safeRequire("device")
        appendModelCandidates(candidates, dev_mod)
        candidates[#candidates + 1] = "default-device"
        candidates[#candidates + 1] = "default"
    end

    for i = 1, #candidates do
        local node = cfg.devices[candidates[i]]
        if type(node) == "table" and type(node.device_prefs) == "table" then
            local val = node.device_prefs[pref_key]
            if type(val) == "boolean" then
                return val
            end
        end
    end
    return fallback
end

function MangaAlpha:isPluginStackActive()
    local inst = isPluginReceiver(self) and self or MangaAlpha
    if type(inst._active_shell) == "table" and inst._active_shell._closed ~= true then
        return true
    end
    return inst:_isOnlineEpubSessionActive()
end

function MangaAlpha:isLockscreenCoverEnabled(opts)
    local inst, effective_opts = resolveReceiverAndArg(self, opts)
    return inst:_readDeviceBoolPref("lockscreen_manga_cover", true, effective_opts)
end

function MangaAlpha:isKeepWifiAliveEnabled(opts)
    local inst, effective_opts = resolveReceiverAndArg(self, opts)
    return inst:_readDeviceBoolPref("keep_wifi_alive", true, effective_opts)
end

--- Temporarily apply the active MangaAlpha manga cover to KOReader's native screensaver settings.
-- NEVER modifies host `lastfile`; backs up host screensaver settings atomically before writing.
function MangaAlpha:applyLockscreenCover(opts)
    local inst, effective_opts = resolveReceiverAndArg(self, opts)
    if not inst:isLockscreenCoverEnabled(effective_opts) then
        return false
    end
    local storage = (type(effective_opts) == "table" and effective_opts.storage) or inst:_getStorage()
    if not storage
        or type(storage.findActiveScreensaverCover) ~= "function"
        or type(storage.saveScreensaverBackup) ~= "function" then
        return false
    end
    local storage_opts = (type(effective_opts) == "table" and effective_opts.storage_opts) or inst.storage_opts
    local ok_find, cover_path = pcall(storage.findActiveScreensaverCover, storage_opts)
    if not ok_find or type(cover_path) ~= "string" or cover_path == "" then
        return false
    end
    local settings = getReaderSettings(inst, effective_opts)
    if type(settings) ~= "table" or type(settings.saveSetting) ~= "function" then
        return false
    end

    local orig_type, had_type = readReaderSetting(settings, "screensaver_type")
    local orig_cover, had_cover = readReaderSetting(settings, "screensaver_document_cover")
    local orig_prefix, had_prefix = readReaderSetting(settings, "screensaver_cover_prefix")

    local backup_tbl = {
        had_type = had_type,
        screensaver_type = orig_type,
        had_cover = had_cover,
        screensaver_document_cover = orig_cover,
        had_prefix = had_prefix,
        screensaver_cover_prefix = orig_prefix,
    }
    local ok_bk, saved_bk = pcall(storage.saveScreensaverBackup, backup_tbl, storage_opts)
    if not ok_bk or not saved_bk then
        return false
    end

    pcall(settings.saveSetting, settings, "screensaver_type", "document_cover")
    pcall(settings.saveSetting, settings, "screensaver_document_cover", cover_path)
    return true, cover_path
end

--- Restore host KOReader screensaver settings from state/screensaver_backup.lua and clear backup.
function MangaAlpha:restoreLockscreenCover(opts)
    local inst, effective_opts = resolveReceiverAndArg(self, opts)
    local storage = (type(effective_opts) == "table" and effective_opts.storage) or inst:_getStorage()
    if not storage or type(storage.loadScreensaverBackup) ~= "function" then
        return false
    end
    local storage_opts = (type(effective_opts) == "table" and effective_opts.storage_opts) or inst.storage_opts
    local ok_load, backup = pcall(storage.loadScreensaverBackup, storage_opts)
    if not ok_load or type(backup) ~= "table" then
        return false
    end
    local settings = getReaderSettings(inst, effective_opts)
    if type(settings) ~= "table" then
        return false
    end

    if backup.had_type == true or (backup.had_type == nil and backup.screensaver_type ~= nil) then
        if type(settings.saveSetting) == "function" then
            pcall(settings.saveSetting, settings, "screensaver_type", backup.screensaver_type)
        end
    else
        deleteReaderSetting(settings, "screensaver_type")
    end

    if backup.had_cover == true or (backup.had_cover == nil and backup.screensaver_document_cover ~= nil) then
        if type(settings.saveSetting) == "function" then
            pcall(settings.saveSetting, settings, "screensaver_document_cover", backup.screensaver_document_cover)
        end
    else
        deleteReaderSetting(settings, "screensaver_document_cover")
    end

    if backup.had_prefix == true then
        if type(settings.saveSetting) == "function" then
            pcall(settings.saveSetting, settings, "screensaver_cover_prefix", backup.screensaver_cover_prefix)
        end
    end

    if type(storage.removeScreensaverBackup) == "function" then
        pcall(storage.removeScreensaverBackup, storage_opts)
    end
    return true
end

function MangaAlpha:_buildThumbnailRequest(api_client, path, http_worker)
    if type(api_client) ~= "table" then
        return nil
    end
    local base_url = type(api_client.server_url) == "string" and api_client.server_url:gsub("/+$", "") or ""
    if base_url == "" then
        return nil
    end
    local headers
    if type(api_client._buildHeaders) == "function" then
        local ok_h, built = pcall(api_client._buildHeaders, api_client, { Accept = "image/*" })
        if ok_h and type(built) == "table" then
            headers = built
        end
    end
    if not headers then
        headers = { Accept = "image/*" }
        if type(api_client.api_key) == "string" and api_client.api_key ~= "" then
            headers["X-API-Key"] = api_client.api_key
        end
        if type(api_client.device_id) == "string" and api_client.device_id ~= "" then
            headers["X-FK115-Device-Id"] = api_client.device_id
        end
        if type(http_worker) == "table" and type(http_worker.stripForbiddenHeaders) == "function" then
            headers = http_worker.stripForbiddenHeaders(headers)
        end
    end
    local lane = (type(http_worker) == "table" and http_worker.LANE_PREFETCH) or "prefetch"
    return {
        url = base_url .. path,
        method = "GET",
        headers = headers,
        lane = lane,
        insecure_tls = api_client.insecure_tls == true,
        custom_cafile = api_client.custom_cafile,
    }
end

--- Update cache/screensaver_cover.<ext> from bytes, local file, local cover cache, or async prefetch thumbnail.
function MangaAlpha:updateActiveScreensaverCover(info)
    local inst, payload = resolveReceiverAndArg(self, info)
    if type(payload) ~= "table" then
        return nil, "invalid_info"
    end
    local storage = payload.storage or inst:_getStorage()
    if not storage or type(storage.saveScreensaverCover) ~= "function" then
        return nil, "storage_unavailable"
    end
    local storage_opts = payload.storage_opts or inst.storage_opts
    local on_done = type(payload.on_done) == "function" and payload.on_done or nil

    inst._screensaver_cover_gen = (inst._screensaver_cover_gen or 0) + 1
    local gen = inst._screensaver_cover_gen

    local function finish(path, ext)
        if type(path) == "string" and path ~= "" and inst:isPluginStackActive() then
            inst:applyLockscreenCover({
                storage = storage,
                storage_opts = storage_opts,
            })
        end
        if on_done then
            pcall(on_done, path, ext)
        end
        return path, ext
    end

    if type(payload.bytes) == "string" and #payload.bytes > 0 then
        local path, ext = storage.saveScreensaverCover(payload.bytes, storage_opts)
        return finish(path, ext)
    end

    if type(payload.file_path) == "string" and payload.file_path ~= ""
        and type(storage.saveScreensaverCoverFromFile) == "function" then
        local path, ext = storage.saveScreensaverCoverFromFile(payload.file_path, storage_opts)
        if path then
            return finish(path, ext)
        end
        if payload.book_id == nil and payload.series_id == nil then
            return finish(nil, ext)
        end
    end

    local function tryLocalCache(kind, id)
        if id == nil or tostring(id) == "" then
            return nil, nil
        end
        if type(storage.getCoverCachePath) ~= "function"
            or type(storage.saveScreensaverCoverFromFile) ~= "function" then
            return nil, nil
        end
        local cache_path = storage.getCoverCachePath(kind, id, storage_opts)
        if type(cache_path) ~= "string" or cache_path == "" then
            return nil, nil
        end
        local saved_path, saved_ext = storage.saveScreensaverCoverFromFile(cache_path, storage_opts)
        if saved_path then
            return saved_path, saved_ext
        end
        return nil, nil
    end

    local api_client = payload.api_client or inst:_getApiClient()
    local pool = payload.pool or (type(api_client) == "table" and api_client.pool) or inst.http_pool
    local http_worker = inst:_getHttpWorker()

    local function trySeriesFallback()
        local series_id = payload.series_id
        if series_id == nil or tostring(series_id) == "" then
            return finish(nil, "not_found")
        end
        local local_path, local_ext = tryLocalCache("series", series_id)
        if local_path then
            return finish(local_path, local_ext)
        end
        if type(pool) ~= "table" or type(pool.enqueue) ~= "function" then
            return finish(nil, "pool_unavailable")
        end
        local req = inst:_buildThumbnailRequest(
            api_client,
            "/api/v1/series/" .. urlEncodePath(series_id) .. "/thumbnail?placeholder=0",
            http_worker
        )
        if not req then
            return finish(nil, "server_url_unavailable")
        end
        pool:enqueue(req, function(res)
            if gen ~= inst._screensaver_cover_gen then
                return
            end
            if type(res) == "table" and res.ok and type(res.body) == "string" and #res.body > 0 then
                local saved_path, saved_ext = storage.saveScreensaverCover(res.body, storage_opts)
                finish(saved_path, saved_ext)
                return
            end
            finish(nil, "series_thumbnail_failed")
        end)
        return nil, "pending"
    end

    local book_id = payload.book_id
    if book_id ~= nil and tostring(book_id) ~= "" then
        local local_path, local_ext = tryLocalCache("book", book_id)
        if local_path then
            return finish(local_path, local_ext)
        end
        if type(pool) == "table" and type(pool.enqueue) == "function" then
            local req = inst:_buildThumbnailRequest(
                api_client,
                "/api/v1/books/" .. urlEncodePath(book_id) .. "/thumbnail?placeholder=0",
                http_worker
            )
            if req then
                pool:enqueue(req, function(res)
                    if gen ~= inst._screensaver_cover_gen then
                        return
                    end
                    if type(res) == "table" and res.ok and type(res.body) == "string" and #res.body > 0 then
                        local saved_path, saved_ext = storage.saveScreensaverCover(res.body, storage_opts)
                        if saved_path then
                            finish(saved_path, saved_ext)
                            return
                        end
                    end
                    trySeriesFallback()
                end)
                return nil, "pending"
            end
        end
    end

    return trySeriesFallback()
end

function MangaAlpha:onShellClosed(shell)
    local inst, closed_shell = resolveReceiverAndArg(self, shell)
    if closed_shell == nil or inst._active_shell == closed_shell then
        inst._active_shell = nil
    end
    inst:restoreLockscreenCover()
end

function MangaAlpha:_getLauncher()
    if self.launcher then
        return self.launcher
    end
    return safeRequire("launcher")
end

function MangaAlpha:_getUsbAuth()
    if self.usb_auth then
        return self.usb_auth
    end
    return safeRequire("usb_auth")
end

function MangaAlpha:_getHttpWorker()
    if self.http_worker then
        return self.http_worker
    end
    return safeRequire("http_worker")
end

function MangaAlpha:_getStorage()
    if self.storage then
        return self.storage
    end
    return safeRequire("storage")
end

function MangaAlpha:_getRamTierInfo()
    if type(self._ram_tier_info) == "table" then
        return self._ram_tier_info
    end
    local RenderSlots = safeRequire("reader/render_slots")
    if type(RenderSlots) == "table" and type(RenderSlots.detectRamTier) == "function" then
        local ok, info = pcall(RenderSlots.detectRamTier, self.ram_tier_opts)
        if ok and type(info) == "table" then
            self._ram_tier_info = info
            return info
        end
    end
    return nil
end

function MangaAlpha:_getApiClient()
    if self.api_client then
        return self.api_client
    end
    if self._api_client then
        return self._api_client
    end
    local ApiClient = safeRequire("api_client")
    if type(ApiClient) ~= "table" then
        return nil
    end
    if type(ApiClient.default) == "function" then
        local ok, inst = pcall(ApiClient.default)
        if ok and type(inst) == "table" then
            self._api_client = inst
            return self._api_client
        end
    end
    if type(ApiClient.new) == "function" then
        local storage = self:_getStorage()
        local auth = {}
        if storage and type(storage.loadConfig) == "function" then
            local ok_cfg, cfg = pcall(storage.loadConfig, self.storage_opts)
            if ok_cfg and type(cfg) == "table" and type(cfg.auth) == "table" then
                auth = cfg.auth
            end
        end
        local ram_info = self:_getRamTierInfo()
        local scope_key = nil
        if type(auth.server_url) == "string" and auth.server_url ~= "" then
            local OfflineStore = safeRequire("offline.offline_store")
            if type(OfflineStore) == "table" and type(OfflineStore.computeScopeKey) == "function" then
                scope_key = OfflineStore.computeScopeKey(auth.server_url, auth.username)
            end
        end
        local ok, inst = pcall(ApiClient.new, {
            server_url = auth.server_url,
            api_key = auth.api_key,
            username = (type(auth.username) == "string" and auth.username ~= "") and auth.username or nil,
            insecure_tls = auth.insecure_tls == true,
            proxy_mode = auth.proxy_mode,
            proxy_url = auth.proxy_url,
            proxy_username = auth.proxy_username,
            proxy_password = auth.proxy_password,
            device_id = self:_resolveDeviceId(),
            scope_key = scope_key,
            storage = storage,
            storage_opts = self.storage_opts,
            pool = self.http_pool,
            ram_info = ram_info,
            ram_tier = ram_info and ram_info.tier or nil,
            is_high_ram = ram_info and ram_info.is_high_ram or nil,
            is_ultra_low_ram = ram_info and ram_info.is_ultra_low_ram or nil,
            max_workers = ram_info and ram_info.max_workers or nil,
            diag_logger = self:_getDiag(),
        })
        if ok and type(inst) == "table" then
            self._api_client = inst
            return self._api_client
        end
    end
    if type(ApiClient.flushProgressOutbox) == "function"
        or type(ApiClient.postEinkProbe) == "function" then
        self._api_client = ApiClient
        return self._api_client
    end
    return nil
end

function MangaAlpha:_getNativeEpubBridge()
    if self.native_epub_bridge then
        return self.native_epub_bridge
    end
    local mod = safeRequire("reader/native_epub_bridge")
    if type(mod) ~= "table" then
        return nil
    end
    if type(mod.default) == "function" then
        local ok_def, inst = pcall(mod.default)
        if ok_def and type(inst) == "table" then
            return inst
        end
    end
    return mod
end

function MangaAlpha:_scanUsbAuth(tag)
    local usb_auth = self:_getUsbAuth()
    if not usb_auth or type(usb_auth.scanAndImport) ~= "function" then
        return false, nil
    end
    local diag = self:_getDiag()
    local scan_opts = {
        plugin_dir = self.path,
    }
    if self.storage ~= nil then
        scan_opts.storage = self.storage
    end
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do
            if scan_opts[k] == nil then
                scan_opts[k] = v
            end
        end
    end
    local ok, res = diag:xpcall(tag or "usb_auth.scan", function()
        return usb_auth.scanAndImport(scan_opts)
    end)
    if ok and type(res) == "table" and res.imported then
        if type(diag.invalidateSecretsCache) == "function" then
            diag:invalidateSecretsCache()
        end
        if type(res.auth) == "table" then
            local client = self.api_client or self._api_client
            if client and type(client.applyAuthConfig) == "function" then
                pcall(client.applyAuthConfig, client, res.auth)
            end
        end
    end
    return ok, res
end

function MangaAlpha:_getCloudReaderSettings(api_client, opts)
    if type(opts) == "table" and type(opts.reader_settings_client) == "table" then
        return opts.reader_settings_client
    end
    if type(self.cloud_reader_settings) == "table" and type(self.cloud_reader_settings.pullFromCloud) == "function" then
        return self.cloud_reader_settings
    end
    -- Honor explicit reader_settings injection only if it implements pullFromCloud (not host G_reader_settings).
    if type(self.reader_settings) == "table" and type(self.reader_settings.pullFromCloud) == "function" then
        return self.reader_settings
    end
    if type(self._cloud_reader_settings) == "table" then
        self._cloud_reader_settings.api_client = api_client or self._cloud_reader_settings.api_client
        return self._cloud_reader_settings
    end
    local ReaderSettings = safeRequire("reader/reader_settings")
    if type(ReaderSettings) ~= "table" or type(ReaderSettings.new) ~= "function" then
        return nil
    end
    local ok_rs, rs = pcall(ReaderSettings.new, {
        storage = self:_getStorage(),
        storage_opts = self.storage_opts,
        api_client = api_client,
        device_id = self:_resolveDeviceId(),
        device = safeRequire("device"),
        screen = self:_getHostScreen(),
        ui_manager = UIManager,
    })
    if ok_rs and type(rs) == "table" then
        self._cloud_reader_settings = rs
        return rs
    end
    return nil
end

--- Non-blocking, idempotent & re-entrancy-guarded auth capability probe + cloud settings pull.
-- Pulls koreader.* cloud settings only after checkAuthStatus confirms koreader_settings capability.
function MangaAlpha:syncAuthCapabilitiesAndSettings(opts)
    local options = type(opts) == "table" and opts or {}
    local cb = type(options.cb) == "function" and options.cb or nil
    local api_client = options.api_client or self:_getApiClient()
    if type(api_client) ~= "table" or type(api_client.checkAuthStatus) ~= "function" then
        if cb then cb(false, "check_auth_status_unavailable") end
        return false, "check_auth_status_unavailable"
    end

    local server_url = type(api_client.server_url) == "string" and api_client.server_url or ""
    local api_key = type(api_client.api_key) == "string" and api_client.api_key or ""
    if options.allow_unconfigured ~= true and (server_url == "" or api_key == "") then
        if cb then cb(false, "unconfigured") end
        return false, "unconfigured"
    end

    if self._cloud_sync_server_url ~= server_url or self._cloud_sync_api_key ~= api_key then
        self._cloud_sync_done = false
        self._cloud_sync_server_url = server_url
        self._cloud_sync_api_key = api_key
    end
    if self._cloud_sync_in_flight == true then
        if cb then cb(false, "in_flight") end
        return false, "in_flight"
    end
    if self._cloud_sync_done == true and options.force ~= true then
        if cb then cb(true, { skipped = true }) end
        return false, "already_synced"
    end

    if options.skip_network_check ~= true and not isLoopbackUrl(server_url) then
        local is_connected = false
        if NetworkMgr and type(NetworkMgr.isConnected) == "function" then
            local ok_c, conn = pcall(function()
                return NetworkMgr:isConnected()
            end)
            is_connected = ok_c and (conn == true) or false
        end
        if not is_connected then
            if cb then cb(false, "offline") end
            return false, "offline"
        end
    end

    self._cloud_sync_in_flight = true
    local this = self
    local diag = self:_getDiag()
    local ok_call = diag:xpcall("auth_status.sync", function()
        api_client:checkAuthStatus(function(ok, status_data, meta)
            if this._closed_widget == true then
                this._cloud_sync_in_flight = false
                if cb then cb(false, "closed") end
                return
            end
            if not ok then
                this._cloud_sync_in_flight = false
                if cb then cb(false, status_data, meta) end
                return
            end
            if type(status_data) == "table" and type(status_data.username) == "string"
                and status_data.username ~= "" then
                api_client.username = status_data.username
                if type(api_client.server_url) == "string" and api_client.server_url ~= "" then
                    local OfflineStore = safeRequire("offline.offline_store")
                    if type(OfflineStore) == "table" and type(OfflineStore.computeScopeKey) == "function" then
                        api_client.scope_key = OfflineStore.computeScopeKey(api_client.server_url, status_data.username)
                    end
                end
                local st = this:_getStorage()
                if type(st) == "table" and type(st.saveAuth) == "function" then
                    local need_save = true
                    if type(st.loadConfig) == "function" then
                        local ok_c, cur_cfg = pcall(st.loadConfig, this.storage_opts)
                        if ok_c and type(cur_cfg) == "table" and type(cur_cfg.auth) == "table"
                            and cur_cfg.auth.username == status_data.username then
                            need_save = false
                        end
                    end
                    if need_save then
                        pcall(st.saveAuth, { username = status_data.username }, this.storage_opts)
                    end
                end
                if type(this._active_shell) == "table" and this._active_shell._closed ~= true then
                    if type(this._active_shell.auth) == "table" then
                        this._active_shell.auth.username = status_data.username
                    end
                    if type(this._active_shell._resolveOfflineScopeKey) == "function" then
                        pcall(this._active_shell._resolveOfflineScopeKey, this._active_shell)
                    end
                end
            end
            local caps = (type(status_data) == "table" and type(status_data.parsed_capabilities) == "table")
                and status_data.parsed_capabilities
                or (type(api_client.parsed_capabilities) == "table" and api_client.parsed_capabilities or nil)
            local raw_caps = (type(status_data) == "table" and type(status_data.capabilities) == "table")
                and status_data.capabilities or nil
            local supports_settings = (type(caps) == "table" and caps.koreader_settings == true)
                or (type(raw_caps) == "table" and raw_caps.koreader_settings == true)

            if not supports_settings then
                this._cloud_sync_in_flight = false
                this._cloud_sync_done = true
                if cb then cb(true, { pulled = false, status = status_data }, meta) end
                return
            end

            local rs = this:_getCloudReaderSettings(api_client, options)
            if not rs or type(rs.pullFromCloud) ~= "function" then
                this._cloud_sync_in_flight = false
                this._cloud_sync_done = true
                if cb then cb(true, { pulled = false, status = status_data }, meta) end
                return
            end

            rs:pullFromCloud(function(pull_ok, pull_data, pull_meta)
                this._cloud_sync_in_flight = false
                if pull_ok then
                    this._cloud_sync_done = true
                    local prev_mode = nil
                    local Theme = this.theme or package.loaded["ui.theme"]
                        or safeRequire("ui.theme") or safeRequire("ui/theme")
                    if type(Theme) == "table" and type(Theme.getThemeMode) == "function" then
                        local ok_gm, cur = pcall(Theme.getThemeMode)
                        if ok_gm then
                            prev_mode = cur
                        end
                    end
                    local shell = this._active_shell
                    local shell_alive = type(shell) == "table" and shell._closed ~= true
                    local prev_shell_mode = shell_alive and shell.theme_mode or nil
                    local prev_lang = (type(I18n) == "table" and type(I18n.getLanguageMode) == "function")
                        and I18n.getLanguageMode() or nil
                    local resolved = this:_applySavedThemeMode(type(pull_data) == "table" and pull_data or nil)
                    local resolved_lang = this:_applySavedLanguageMode(type(pull_data) == "table" and pull_data or nil)
                    if shell_alive and type(shell._embedded_settings) == "table" then
                        if type(shell._embedded_settings.reloadConfig) == "function" then
                            pcall(shell._embedded_settings.reloadConfig, shell._embedded_settings)
                        end
                        if type(shell._embedded_settings.rebuild) == "function" then
                            pcall(shell._embedded_settings.rebuild, shell._embedded_settings)
                        end
                    end
                    local theme_changed = (resolved ~= prev_mode
                        or (prev_shell_mode ~= nil and resolved ~= prev_shell_mode))
                    local lang_changed = (prev_lang ~= nil and resolved_lang ~= prev_lang)
                    if shell_alive and theme_changed and type(shell.applyThemeMode) == "function" then
                        pcall(shell.applyThemeMode, shell, resolved)
                    end
                    if shell_alive and lang_changed and type(shell._onLanguageChanged) == "function" then
                        pcall(shell._onLanguageChanged, shell, resolved_lang)
                    elseif shell_alive and (not theme_changed) and shell.active_tab == "settings"
                        and type(shell._embedded_settings) == "table"
                        and type(shell._setDirty) == "function" then
                        pcall(shell._setDirty, shell, "ui")
                    end
                end
                if cb then cb(pull_ok, pull_data, pull_meta) end
            end)
        end)
    end)
    if not ok_call then
        self._cloud_sync_in_flight = false
        if cb then cb(false, "check_auth_status_error") end
        return false, "check_auth_status_error"
    end
    return true, nil
end

function MangaAlpha:_flushProgressOutbox(reason)
    local api_client = self:_getApiClient()
    if not api_client or type(api_client.flushProgressOutbox) ~= "function" then
        return false
    end
    local diag = self:_getDiag()
    local ok = diag:xpcall("outbox.flush." .. tostring(reason or "bg"), function()
        api_client:flushProgressOutbox(noop)
    end)
    return ok
end

function MangaAlpha:onDispatcherRegisterActions()
    if Dispatcher and type(Dispatcher.registerAction) == "function" then
        Dispatcher:registerAction("open_mangaalpha", {
            category = "none",
            event = "OpenMangaAlpha",
            title = _("Open MangaAlpha"),
            general = true,
        })
    end
end

function MangaAlpha:onOpenMangaAlpha()
    self:openBookshelf()
    return true
end

function MangaAlpha:addToMainMenu(menu_items)
    menu_items.mangaalpha = {
        text = _("MangaAlpha"),
        sorting_hint = "search",
        callback = function()
            self:openBookshelf()
        end,
    }
end

function MangaAlpha:_checkPendingAutoLaunch(opts)
    local launcher = self:_getLauncher()
    if not launcher then
        return false
    end
    local diag = self:_getDiag()
    local check_return = not (type(opts) == "table" and opts.direct_only == true)

    -- 1. Prefer returning to bookshelf after finishing an online EPUB in ReaderUI (FileManager only).
    if check_return and type(launcher.consumeReturnToBookshelf) == "function" then
        local ok_ret, ret_state, ret_extra = diag:xpcall("launcher.consume_return", function()
            return launcher.consumeReturnToBookshelf()
        end)
        if ok_ret and ret_state then
            local direct_flag = extractDirectLaunchFlag(ret_state, ret_extra, launcher, self._direct_launch)
            self._direct_launch = direct_flag
            self._launch_context = {
                reason = "return_to_bookshelf",
                direct_launch = direct_flag,
                payload = ret_state,
            }
            UIManager:nextTick(function()
                self:openBookshelf()
            end)
            return true
        end
    end

    -- 2. Check one-shot Kobo NickelMenu / Kindle KUAL / Android direct-launch trigger.
    -- Runs even if KOReader booted into ReaderUI (e.g. default start_with="last" or QuickStart Guide).
    if type(launcher.consumeDirectLaunch) == "function" then
        local ok_direct, direct_state = diag:xpcall("launcher.consume_direct", function()
            return launcher.consumeDirectLaunch()
        end)
        if ok_direct and direct_state then
            self._direct_launch = true
            self._launch_context = {
                reason = "direct_launch",
                direct_launch = true,
                payload = direct_state,
            }
            UIManager:nextTick(function()
                self:openBookshelf()
            end)
            return true
        end
    end

    return false
end

function MangaAlpha:init()
    local diag = self:_getDiag()
    local init_launcher = self:_getLauncher()
    self._direct_launch = extractDirectLaunchFlag(nil, nil, init_launcher, false)
    self._launch_context = nil
    self._closed_widget = false
    self._cloud_sync_in_flight = false
    self._cloud_sync_done = false
    self._cloud_sync_server_url = nil
    self._cloud_sync_api_key = nil
    self:_getRamTierInfo()

    -- 0. Crash/power-loss safety net: restore any leftover host screensaver backup immediately.
    self:restoreLockscreenCover()

    -- 0b. Restore saved interface theme polarity & plugin language early (non-blocking).
    self:_applySavedThemeMode()
    self:_applySavedLanguageMode()

    -- 0c. Sweep leftover crashed/killed EPUB temp files on FileManager startup (non-blocking).
    if not (self.ui and self.ui.document) then
        local storage = self:_getStorage()
        if type(storage) == "table" and type(storage.pruneOrphanTempFiles) == "function" then
            local prune_opts = {}
            if type(self.storage_opts) == "table" then
                for k, v in pairs(self.storage_opts) do
                    prune_opts[k] = v
                end
            end
            local part_max_age = storage.ORPHAN_PART_MAX_AGE_SEC
            if part_max_age == nil then
                local StorageMod = safeRequire("storage")
                if type(StorageMod) == "table" then
                    part_max_age = StorageMod.ORPHAN_PART_MAX_AGE_SEC
                end
            end
            prune_opts.part_max_age_sec = part_max_age
            prune_opts.tmp_max_age_sec = 0
            diag:xpcall("storage.prune_orphan_temps", function()
                storage.pruneOrphanTempFiles(prune_opts)
            end)
        end
        -- 0d. Lightweight non-blocking sweep of stale orphan .part files under mangaalpha_offline/.
        local OfflineStore = safeRequire("offline.offline_store")
        if type(OfflineStore) == "table" and type(OfflineStore.sweepOrphanParts) == "function" then
            diag:xpcall("offline.sweep_orphan_parts", function()
                OfflineStore.sweepOrphanParts(self.storage_opts)
            end)
        end
    end

    -- 1. Register Dispatcher hotkey/gesture action.
    self:onDispatcherRegisterActions()

    -- 2. Register safe DocumentRegistry shortcut provider once per process.
    if not shortcut_provider_registered then
        local launcher = self:_getLauncher()
        local spec = buildShortcutProviderSpec(launcher, self.name)
        if DocumentRegistry and type(DocumentRegistry.addProvider) == "function" then
            diag:xpcall("shortcut.register_provider", function()
                DocumentRegistry:addProvider("mangaalpha", "application/x-mangaalpha", spec, 100)
                shortcut_provider_registered = true
            end)
        end
    end

    local is_filemanager = self.ui and not self.ui.document

    -- 3. Register main menu entry strictly in FileManager (not ReaderUI).
    if is_filemanager and self.ui.menu and type(self.ui.menu.registerToMainMenu) == "function" then
        self.ui.menu:registerToMainMenu(self)
    end

    -- 4. First-start USB/MTP credential scan & import (guarded by diag:xpcall).
    self:_scanUsbAuth("usb_auth.init")

    -- 5. Check pending auto-launch triggers:
    --    - In FileManager: check both EPUB return-to-bookshelf and one-shot direct-launch.
    --    - In ReaderUI (e.g. default start_with="last" / QuickStart): still honor explicit one-shot direct-launch.
    if is_filemanager then
        self:_checkPendingAutoLaunch({ direct_only = false })
    else
        self:_checkPendingAutoLaunch({ direct_only = true })
    end
end

-- Double guard against KOReader "Open with..." dialog crashes (paired with provider enabled_func = false).
function MangaAlpha:isFileTypeSupported(_file)
    return false
end

function MangaAlpha:openFile(_file)
    return self:openBookshelf()
end

-- Offline-first bookshelf launcher: NEVER gate shell opening behind NetworkMgr:runWhenConnected/runWhenOnline.
function MangaAlpha:openBookshelf(launch_opts)
    if type(self._active_shell) == "table" and self._active_shell._closed ~= true then
        return self._active_shell
    end
    local diag = self:_getDiag()

    -- Re-scan USB/MTP mangaalpha.txt on every bookshelf entry (Kindle Scribe / Android MTP).
    self:_scanUsbAuth("usb_auth.open_bookshelf")

    local stored_cfg = self:_loadStoredConfig()
    self:_applySavedThemeMode(stored_cfg)
    self:_applySavedLanguageMode(stored_cfg)

    local api_client = self:_getApiClient()
    if type(stored_cfg) == "table" and type(stored_cfg.auth) == "table" and type(api_client) == "table" then
        local a = stored_cfg.auth
        local auth_patch = {
            proxy_mode = a.proxy_mode,
            proxy_url = a.proxy_url,
            proxy_username = a.proxy_username,
            proxy_password = a.proxy_password,
        }
        if type(a.server_url) == "string" and a.server_url ~= "" then
            auth_patch.server_url = a.server_url
        end
        if type(a.api_key) == "string" and a.api_key ~= "" then
            auth_patch.api_key = a.api_key
        end
        if type(a.username) == "string" and a.username ~= "" then
            auth_patch.username = a.username
        end
        if a.insecure_tls ~= nil then
            auth_patch.insecure_tls = a.insecure_tls == true
        end
        if type(api_client.applyAuthConfig) == "function" then
            pcall(api_client.applyAuthConfig, api_client, auth_patch)
        elseif type(api_client.setProxyConfig) == "function" then
            pcall(api_client.setProxyConfig, api_client, {
                mode = a.proxy_mode,
                url = a.proxy_url,
                username = a.proxy_username,
                password = a.proxy_password,
            })
        end
    end

    local effective_ctx = launch_opts or self._launch_context
    local direct_launch = self._direct_launch and true or false
    if type(launch_opts) == "table" and launch_opts.direct_launch ~= nil then
        direct_launch = launch_opts.direct_launch and true or false
    end

    local shell_opts = {
        plugin = self,
        ui = self.ui,
        plugin_dir = self.path,
        diag = diag,
        storage = self:_getStorage(),
        api_client = api_client,
        launcher = self:_getLauncher(),
        usb_auth = self:_getUsbAuth(),
        direct_launch = direct_launch,
        launch_context = effective_ctx,
        skip_initial_cloud_pull = (type(api_client) == "table" and type(api_client.checkAuthStatus) == "function"),
    }

    local ok, shell = diag:xpcall("bookshelf.open", function()
        if type(self.shell_factory) == "function" then
            local created = self.shell_factory(shell_opts)
            if type(created) == "table" then
                if type(created.show) == "function" then
                    created:show()
                elseif UIManager and type(UIManager.show) == "function" then
                    UIManager:show(created)
                end
            end
            return created
        end

        local EinkShell = safeRequire("ui/eink_shell")
        if type(EinkShell) == "table" then
            local created
            if type(EinkShell.new) == "function" then
                created = EinkShell:new(shell_opts)
                if created and UIManager and type(UIManager.show) == "function" then
                    UIManager:show(created)
                end
            elseif type(EinkShell.open) == "function" then
                created = EinkShell.open(shell_opts)
            end
            return created
        end

        diag:record("INFO", "main", "ui/eink_shell unavailable; showing placeholder notice")
        if UIManager and type(UIManager.show) == "function"
            and InfoMessage and type(InfoMessage.new) == "function" then
            UIManager:show(InfoMessage:new{
                text = _("MangaAlpha bookshelf UI is not installed yet."),
                timeout = 3,
            })
        end
        return nil
    end)

    if ok and shell then
        self._active_shell = shell
        self:syncAuthCapabilitiesAndSettings({ api_client = api_client })
        if type(shell) == "table" and shell.skip_initial_cloud_pull == true then
            shell.skip_initial_cloud_pull = false
        end
        return shell
    end
    return nil
end

function MangaAlpha:onResume(...)
    -- While plugin stack is active, preserve the lockscreen cover mapping across wake-ups because
    -- KOReader executes Screensaver:setup/show BEFORE emitting Suspend on the next sleep.
    -- Restore immediately when woken outside an active plugin stack.
    if not self:isPluginStackActive() then
        self:restoreLockscreenCover()
    end

    -- Forward onResume to active bookshelf shell (e.g. resume foreground Wi-Fi keepalive).
    local shell = self._active_shell
    if type(shell) == "table" and shell._closed ~= true and type(shell.onResume) == "function" then
        local diag = self:_getDiag()
        local argc = select("#", ...)
        local args = { ... }
        diag:xpcall("shell.on_resume", function()
            shell:onResume(unpack_fn(args, 1, argc))
        end)
    end

    -- Re-scan USB/MTP pairing file after device wake-up / MTP disconnect.
    self:_scanUsbAuth("usb_auth.resume")

    -- Passively check existing connectivity (never trigger captive-portal/online probes).
    local is_connected = false
    if NetworkMgr and type(NetworkMgr.isConnected) == "function" then
        local ok, connected = pcall(function()
            return NetworkMgr:isConnected()
        end)
        is_connected = ok and (connected and true or false) or false
    end
    if is_connected then
        self:_flushProgressOutbox("resume")
    end

    self:_forwardEpubEvent("onResume", ...)
    return nil
end

function MangaAlpha:onNetworkConnected()
    local api_client = self:_getApiClient()
    if api_client then
        local diag = self:_getDiag()
        if type(api_client.onNetworkConnected) == "function" then
            diag:xpcall("api_client.network_connected", function()
                api_client:onNetworkConnected()
            end)
        elseif type(api_client.setNetworkConnected) == "function" then
            diag:xpcall("api_client.set_network_connected", function()
                api_client:setNetworkConnected(true)
            end)
        elseif type(api_client.setOnline) == "function" then
            diag:xpcall("api_client.set_online", function()
                api_client:setOnline(true)
            end)
        end
    end
    self:_flushProgressOutbox("network_connected")
    if self._cloud_sync_done ~= true then
        self:syncAuthCapabilitiesAndSettings({ skip_network_check = true })
    end
end

-- Close ONLY the ApiClient instance created by this plugin instance.
-- NEVER call global HttpWorker.closeAll() here: tearing down FileManager on ReaderUI launch
-- would otherwise kill active pools owned by an ongoing online EPUB session.
function MangaAlpha:onCloseWidget()
    self._closed_widget = true
    self._cloud_sync_in_flight = false
    self._cloud_sync_done = false
    self._cloud_sync_server_url = nil
    self._cloud_sync_api_key = nil
    if type(self._cloud_reader_settings) == "table" and type(self._cloud_reader_settings.close) == "function" then
        pcall(self._cloud_reader_settings.close, self._cloud_reader_settings)
    end
    self._cloud_reader_settings = nil
    self:restoreLockscreenCover()
    local client = self._api_client
    self._api_client = nil
    if client and type(client.close) == "function" then
        local diag = self:_getDiag()
        diag:xpcall("api_client.close", function()
            client:close()
        end)
    end
end

-- INVARIANT(§1.2): Reclaim all subprocess workers and paired preventStandby refcounts on app exit.
function MangaAlpha:onExit()
    self:restoreLockscreenCover()
    self:onCloseWidget()
    local bridge = self:_getNativeEpubBridge()
    if bridge and type(bridge.onExit) == "function" then
        local diag = self:_getDiag()
        diag:xpcall("epub_bridge.on_exit", function()
            bridge:onExit()
        end)
    end
    local offline_dl = package.loaded["offline.offline_downloader"] or package.loaded["offline/offline_downloader"]
    if type(offline_dl) == "table" and type(offline_dl.cancelAllActive) == "function" then
        pcall(offline_dl.cancelAllActive)
    end
    local http_worker = self:_getHttpWorker()
    if http_worker and type(http_worker.closeAll) == "function" then
        local diag = self:_getDiag()
        diag:xpcall("http_worker.close_all", function()
            http_worker.closeAll()
        end)
    end
    local icons = package.loaded["ui.icons"] or package.loaded["ui/icons"]
    if type(icons) == "table" and type(icons.freeAll) == "function" then
        pcall(icons.freeAll)
    end
end

-- Forwards ReaderUI document lifecycle events to reader/native_epub_bridge (Wave K-3):
--   bridge:<event_name>(plugin, ...)
-- Observation hooks MUST always return nil so downstream KOReader modules/plugins (e.g. statistics)
-- continue receiving events; ONLY onEndOfBook returns result (true when chaining next volume).
function MangaAlpha:_forwardEpubEvent(event_name, ...)
    if not (self.ui and self.ui.document) then
        return nil
    end
    local bridge = self:_getNativeEpubBridge()
    if not bridge then
        return nil
    end
    local handler = bridge[event_name]
    if type(handler) ~= "function" then
        return nil
    end
    local diag = self:_getDiag()
    local argc = select("#", ...)
    local args = { ... }
    local ok, result = diag:xpcall("epub_bridge." .. event_name, function()
        return handler(bridge, self, unpack_fn(args, 1, argc))
    end)
    if event_name == "onEndOfBook" and ok then
        return result
    end
    return nil
end

function MangaAlpha:onReadSettings(...)
    return self:_forwardEpubEvent("onReadSettings", ...)
end

function MangaAlpha:onDocSettingsLoad(...)
    return self:_forwardEpubEvent("onDocSettingsLoad", ...)
end

function MangaAlpha:onReaderReady(...)
    return self:_forwardEpubEvent("onReaderReady", ...)
end

function MangaAlpha:onPageUpdate(...)
    return self:_forwardEpubEvent("onPageUpdate", ...)
end

function MangaAlpha:onPosUpdate(...)
    return self:_forwardEpubEvent("onPosUpdate", ...)
end

function MangaAlpha:onEndOfBook(...)
    return self:_forwardEpubEvent("onEndOfBook", ...)
end

function MangaAlpha:onCloseDocument(...)
    return self:_forwardEpubEvent("onCloseDocument", ...)
end

function MangaAlpha:onSuspend(...)
    if self:isPluginStackActive() then
        self:applyLockscreenCover()
    end
    local shell = self._active_shell
    if type(shell) == "table" and shell._closed ~= true and type(shell.onSuspend) == "function" then
        local diag = self:_getDiag()
        local argc = select("#", ...)
        local args = { ... }
        diag:xpcall("shell.on_suspend", function()
            shell:onSuspend(unpack_fn(args, 1, argc))
        end)
    end
    self:_forwardEpubEvent("onSuspend", ...)
    return nil
end

return MangaAlpha
