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
local _ = require("gettext")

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
    return {
        api_key = creds.api_key,
        server_url = creds.server_url,
    }
end

function MangaAlpha:_resolveDeviceId()
    if type(self.device_id) == "string" and self.device_id ~= "" then
        return self.device_id
    end
    if type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, setting_id = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(setting_id) == "string" and setting_id ~= "" then
            return setting_id
        end
    end
    if type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        return DEVICE_ID
    end
    return nil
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
        local ok, inst = pcall(ApiClient.new, {
            server_url = auth.server_url,
            api_key = auth.api_key,
            insecure_tls = auth.insecure_tls == true,
            device_id = self:_resolveDeviceId(),
            storage = storage,
            storage_opts = self.storage_opts,
            pool = self.http_pool,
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
    local diag = self:_getDiag()

    -- Re-scan USB/MTP mangaalpha.txt on every bookshelf entry (Kindle Scribe / Android MTP).
    self:_scanUsbAuth("usb_auth.open_bookshelf")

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
        api_client = self:_getApiClient(),
        launcher = self:_getLauncher(),
        usb_auth = self:_getUsbAuth(),
        direct_launch = direct_launch,
        launch_context = effective_ctx,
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
        return shell
    end
    return nil
end

function MangaAlpha:onResume(...)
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
end

-- Close ONLY the ApiClient instance created by this plugin instance.
-- NEVER call global HttpWorker.closeAll() here: tearing down FileManager on ReaderUI launch
-- would otherwise kill active pools owned by an ongoing online EPUB session.
function MangaAlpha:onCloseWidget()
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
    self:onCloseWidget()
    local bridge = self:_getNativeEpubBridge()
    if bridge and type(bridge.onExit) == "function" then
        local diag = self:_getDiag()
        diag:xpcall("epub_bridge.on_exit", function()
            bridge:onExit()
        end)
    end
    local http_worker = self:_getHttpWorker()
    if http_worker and type(http_worker.closeAll) == "function" then
        local diag = self:_getDiag()
        diag:xpcall("http_worker.close_all", function()
            http_worker.closeAll()
        end)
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
    return self:_forwardEpubEvent("onSuspend", ...)
end

return MangaAlpha
