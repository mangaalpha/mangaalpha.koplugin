--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1-bit monochrome 0dp self-update dialog (`ui/updater_dialog.lua`):
- Strictly user-triggered check -> preview notes -> verified streaming download ->
  FAT32 rollback install -> UIManager:askForRestart() flow;
- Narrow state enum (`idle`/`checking`/`up_to_date`/`available`/`updating`/
  `installed`/`error`), zero multi-boolean drift;
- Pure-LAN safe network gating via `HttpWorker.runWhenConnected` (NEVER
  `runWhenOnline`), `scheduleIn`/`unschedule` timer cleanup on close/suspend,
  and credential/proxy error redaction.
--]]--

-- INVARIANT(§1.3, §1.5, §1.6)

local Theme = require("ui/theme")
local ModalSheet = require("ui/modal_sheet")
local HttpWorker = require("http_worker")
local HttpTransport = require("net.http_transport")
local ProxyTunnel = require("net.proxy_tunnel")
local SelfUpdater = require("net.self_updater")
local I18n = require("ui/i18n")

local _ = I18n.t

local UpdaterDialog = {}
UpdaterDialog.__index = UpdaterDialog

UpdaterDialog.STATES = {
    IDLE = "idle",
    CHECKING = "checking",
    UP_TO_DATE = "up_to_date",
    AVAILABLE = "available",
    UPDATING = "updating",
    INSTALLED = "installed",
    ERROR = "error",
}

local function resolveUIManager(explicit_ui)
    if explicit_ui ~= nil then
        return explicit_ui or nil
    end
    return Theme.safeRequire("ui/uimanager")
end

local function sanitizeError(err, proxy_cfg, diag)
    local msg = tostring(err or _("未知错误"))
    msg = HttpTransport.redactUrl(msg)
    msg = ProxyTunnel.redactProxyText(msg, proxy_cfg)
    if type(diag) == "table" and type(diag.redact) == "function" then
        local ok_r, cleaned = pcall(diag.redact, diag, msg, proxy_cfg)
        if ok_r and type(cleaned) == "string" then
            msg = cleaned
        end
    end
    return msg
end

local function truncateUtf8(str, max_chars)
    if type(str) ~= "string" or str == "" then
        return ""
    end
    local clean = (str:gsub("\r\n", "\n"):gsub("^%s+", ""):gsub("%s+$", ""))
    if clean == "" then
        return ""
    end
    local pos, len, count = 1, #clean, 0
    while pos <= len do
        local b = clean:byte(pos)
        local step = (b < 0x80) and 1 or ((b < 0xE0) and 2 or ((b < 0xF0) and 3 or 4))
        count = count + 1
        if count > max_chars then
            return clean:sub(1, math.max(1, pos - 1)) .. "…"
        end
        pos = pos + step
    end
    return clean
end

local function formatBytes(n)
    local v = tonumber(n) or 0
    if v < 1024 then
        return string.format("%d B", math.floor(v))
    elseif v < 1024 * 1024 then
        return string.format("%.1f KB", v / 1024)
    end
    return string.format("%.2f MB", v / (1024 * 1024))
end

local function formatStageMessage(ev)
    if type(ev) ~= "table" then
        return _("正在下载更新包…")
    end
    if ev.stage == "downloading" then
        local loaded = tonumber(ev.loaded) or 0
        local total = tonumber(ev.total)
        if total and total > 0 then
            local pct = math.min(100, math.floor((loaded * 100) / total + 0.5))
            return I18n.f("正在下载更新包… %s / %s (%d%%)", formatBytes(loaded), formatBytes(total), pct)
        end
        return I18n.f("正在下载更新包… %s", formatBytes(loaded))
    elseif ev.stage == "verifying" then
        return _("正在校验 Ed25519 签名与 SHA-256…")
    elseif ev.stage == "extracting" then
        return _("正在安全解压更新包…")
    elseif ev.stage == "installing" then
        return _("正在原子替换插件目录…")
    elseif ev.stage == "done" then
        return _("更新完成，准备重启…")
    end
    return _("正在更新插件…")
end

function UpdaterDialog.new(opts)
    local o = type(opts) == "table" and opts or {}
    local self = setmetatable({
        state = UpdaterDialog.STATES.IDLE,
        plugin_dir = o.plugin_dir,
        auth = type(o.auth) == "table" and o.auth or nil,
        proxy_config = type(o.proxy_config) == "table" and o.proxy_config or o.auth,
        current_version = o.current_version or SelfUpdater.getCurrentVersion({ plugin_dir = o.plugin_dir }),
        text_scale = Theme.clampTextScale(o.text_scale or 1.0),
        ui_manager = resolveUIManager(o.ui_manager),
        network_mgr = o.network_mgr,
        screen = o.screen,
        modal_sheet = o.modal_sheet or ModalSheet,
        updater = o.updater or SelfUpdater,
        diag = o.diag,
        updater_opts = type(o.updater_opts) == "table" and o.updater_opts or {},
        auto_show = (o.auto_show ~= false),
        sync_schedule = (o.sync_schedule == true),
        on_status_change = o.on_status_change,
        on_close = o.on_close,
        release_info = nil,
        update_result = nil,
        last_error = nil,
        progress_text = nil,
        active_dialog = nil,
        _scheduled_fn = nil,
        _closed = false,
        _op_gen = 0,
    }, UpdaterDialog)
    return self
end

function UpdaterDialog:_unschedulePending()
    if self._scheduled_fn and self.ui_manager and type(self.ui_manager.unschedule) == "function" then
        pcall(self.ui_manager.unschedule, self.ui_manager, self._scheduled_fn)
    end
    self._scheduled_fn = nil
end

function UpdaterDialog:_closeActiveDialog(silent)
    local dlg = self.active_dialog
    self.active_dialog = nil
    if type(dlg) == "table" and not dlg._closed then
        local prev_close = dlg.on_close
        if silent then
            dlg.on_close = nil
        end
        if type(dlg.close) == "function" then
            pcall(dlg.close, dlg)
        elseif self.ui_manager and type(self.ui_manager.close) == "function" then
            pcall(self.ui_manager.close, self.ui_manager, dlg)
        end
        if silent then
            dlg.on_close = prev_close
        end
    end
end

function UpdaterDialog:_markDirty(mode)
    if self.ui_manager and type(self.ui_manager.setDirty) == "function" then
        self.ui_manager:setDirty("all", mode or "ui")
    end
end

function UpdaterDialog:_notifyStatus(summary)
    if type(self.on_status_change) == "function" then
        pcall(self.on_status_change, self.state, summary, self)
    end
end

function UpdaterDialog:_scheduleDeferred(fn)
    self:_unschedulePending()
    if self._closed then
        return
    end
    if self.sync_schedule or not (self.ui_manager and type(self.ui_manager.scheduleIn) == "function") then
        fn()
        return
    end
    local this = self
    local wrapper
    wrapper = function()
        if this._scheduled_fn == wrapper then
            this._scheduled_fn = nil
        end
        if not this._closed then
            fn()
        end
    end
    self._scheduled_fn = wrapper
    self.ui_manager:scheduleIn(0.05, wrapper)
end

function UpdaterDialog:_buildUpdaterOpts()
    local uopts = {}
    for k, v in pairs(self.updater_opts) do
        uopts[k] = v
    end
    if uopts.plugin_dir == nil then
        uopts.plugin_dir = self.plugin_dir
    end
    if uopts.current_version == nil then
        uopts.current_version = self.current_version
    end
    if uopts.proxy_config == nil then
        uopts.proxy_config = self.proxy_config
    end
    return uopts
end

function UpdaterDialog:_showStateDialog(title, message, button_rows)
    self:_closeActiveDialog(true)
    if self._closed then
        return nil
    end
    local this = self
    local dlg
    dlg = self.modal_sheet.MonoDialog:new{
        title = title,
        message = message,
        buttons = button_rows,
        text_scale = self.text_scale,
        ui_manager = self.ui_manager,
        screen = self.screen,
        on_close = function()
            if this.active_dialog == dlg then
                this.active_dialog = nil
                this:close()
            end
        end,
    }
    self.active_dialog = dlg
    if self.auto_show and self.ui_manager and type(self.ui_manager.show) == "function" then
        dlg._shown_on_ui = self.ui_manager
        self.ui_manager:show(dlg)
    end
    self:_markDirty("ui")
    return dlg
end

function UpdaterDialog:_renderCurrentState()
    local this = self
    if self.state == UpdaterDialog.STATES.CHECKING then
        local msg = I18n.f("当前版本：v%s\n正在检查最新版本…", self.current_version)
        self:_showStateDialog(_("检查插件更新"), msg, {
            { { text = _("取消"), callback = function() this:close() end } },
        })
    elseif self.state == UpdaterDialog.STATES.UP_TO_DATE then
        local info = self.release_info or {}
        local msg = I18n.f(
            "当前版本：v%s\n官方最新：v%s（来源：%s）",
            self.current_version,
            tostring(info.latest_version or self.current_version),
            tostring(info.source or "-")
        )
        self:_showStateDialog(_("已是最新版本"), msg, {
            { { text = _("关闭"), selected = true, callback = function() this:close() end } },
        })
    elseif self.state == UpdaterDialog.STATES.AVAILABLE then
        local info = self.release_info or {}
        local lines = {
            I18n.f("当前版本：v%s → 最新版本：v%s", self.current_version, tostring(info.latest_version or "")),
            I18n.f("发布来源：%s", tostring(info.source or "-")),
        }
        local notes = truncateUtf8(info.release_notes, 220)
        if notes ~= "" then
            lines[#lines + 1] = ""
            lines[#lines + 1] = notes
        end
        self:_showStateDialog(_("发现新版本"), table.concat(lines, "\n"), {
            {
                { text = _("暂不更新"), callback = function() this:close() end },
                { text = _("立即更新"), selected = true, bold = true, callback = function() this:startInstall() end },
            },
        })
    elseif self.state == UpdaterDialog.STATES.UPDATING then
        local msg = self.progress_text or _("正在下载更新包…")
        self:_showStateDialog(_("正在更新插件"), msg, {
            { { text = _("取消"), callback = function() this:close() end } },
        })
    elseif self.state == UpdaterDialog.STATES.INSTALLED then
        local res = self.update_result or {}
        local msg = I18n.f(
            "已安全更新至 v%s（签名与摘要校验通过）。\n请重启 KOReader 以加载新版本。",
            tostring(res.version or (self.release_info and self.release_info.latest_version) or "")
        )
        self:_showStateDialog(_("更新完成"), msg, {
            {
                { text = _("稍后重启"), callback = function() this:close() end },
                { text = _("立即重启"), selected = true, bold = true, callback = function() this:requestRestart() end },
            },
        })
    elseif self.state == UpdaterDialog.STATES.ERROR then
        local msg = I18n.f("更新过程未完成，现有插件未受影响。\n%s", tostring(self.last_error or _("未知错误")))
        self:_showStateDialog(_("更新失败"), msg, {
            {
                { text = _("关闭"), callback = function() this:close() end },
                { text = _("重试"), selected = true, callback = function() this:startCheck() end },
            },
        })
    end
end

function UpdaterDialog:startCheck()
    if self._closed then
        return false
    end
    self._op_gen = self._op_gen + 1
    local gen = self._op_gen
    self.state = UpdaterDialog.STATES.CHECKING
    self.last_error = nil
    self.release_info = nil
    self:_renderCurrentState()
    self:_notifyStatus(_("正在检查插件更新…"))

    local this = self
    self:_scheduleDeferred(function()
        if this._closed or this._op_gen ~= gen then
            return
        end
        HttpWorker.runWhenConnected(function()
            if this._closed or this._op_gen ~= gen then
                return
            end
            local res, err = this.updater.checkForUpdate(this:_buildUpdaterOpts())
            if this._closed or this._op_gen ~= gen then
                return
            end
            if type(res) == "table" and res.ok == true then
                this.release_info = res
                if res.update_available == true then
                    this.state = UpdaterDialog.STATES.AVAILABLE
                    this:_notifyStatus(I18n.f("发现新版本：v%s", res.latest_version))
                else
                    this.state = UpdaterDialog.STATES.UP_TO_DATE
                    this:_notifyStatus(I18n.f("当前已是最新版本：v%s", this.current_version))
                end
            else
                this.state = UpdaterDialog.STATES.ERROR
                this.last_error = sanitizeError(err or (res and res.error), this.proxy_config, this.diag)
                this:_notifyStatus(_("检查更新失败：") .. this.last_error)
            end
            this:_renderCurrentState()
        end, { _network_mgr = this.network_mgr })
    end)
    return true
end

function UpdaterDialog:startInstall()
    if self._closed or type(self.release_info) ~= "table" then
        return false
    end
    self._op_gen = self._op_gen + 1
    local gen = self._op_gen
    self.state = UpdaterDialog.STATES.UPDATING
    self.last_error = nil
    self.progress_text = _("正在下载更新包…")
    self:_renderCurrentState()
    self:_notifyStatus(self.progress_text)

    local this = self
    self:_scheduleDeferred(function()
        if this._closed or this._op_gen ~= gen then
            return
        end
        HttpWorker.runWhenConnected(function()
            if this._closed or this._op_gen ~= gen then
                return
            end
            local res = this.updater.performUpdate(this.release_info, this:_buildUpdaterOpts(), function(ev)
                if this._closed or this._op_gen ~= gen then
                    return
                end
                this.progress_text = formatStageMessage(ev)
                if this.active_dialog then
                    this.active_dialog.message = this.progress_text
                    this:_markDirty("ui")
                end
            end)
            if this._closed or this._op_gen ~= gen then
                return
            end
            if type(res) == "table" and res.ok == true then
                this.update_result = res
                this.state = UpdaterDialog.STATES.INSTALLED
                this:_notifyStatus(I18n.f("已更新至 v%s，请重启 KOReader", tostring(res.version or "")))
            else
                this.state = UpdaterDialog.STATES.ERROR
                this.last_error = sanitizeError(res and res.error, this.proxy_config, this.diag)
                this:_notifyStatus(_("更新失败：") .. this.last_error)
            end
            this:_renderCurrentState()
        end, { _network_mgr = this.network_mgr })
    end)
    return true
end

function UpdaterDialog:requestRestart()
    self:close()
    if self.ui_manager and type(self.ui_manager.askForRestart) == "function" then
        self.ui_manager:askForRestart(_("MangaAlpha 插件已更新，是否立即重启 KOReader？"))
        return true
    end
    return false
end

function UpdaterDialog:onSuspend()
    if self._scheduled_fn and not self._closed then
        self._suspended_fn = self._scheduled_fn
    end
    self:_unschedulePending()
    return nil
end

function UpdaterDialog:onResume()
    if not self._closed and self._suspended_fn then
        local fn = self._suspended_fn
        self._suspended_fn = nil
        if self.state == UpdaterDialog.STATES.CHECKING or self.state == UpdaterDialog.STATES.UPDATING then
            self._scheduled_fn = fn
            if self.ui_manager and type(self.ui_manager.scheduleIn) == "function" then
                self.ui_manager:scheduleIn(0.05, fn)
            else
                fn()
            end
        end
    end
    return nil
end

function UpdaterDialog:close()
    if self._closed then
        return
    end
    self._closed = true
    self._op_gen = self._op_gen + 1
    self._suspended_fn = nil
    self:_unschedulePending()
    self:_closeActiveDialog(true)
    self:_markDirty("ui")
    if type(self.on_close) == "function" then
        pcall(self.on_close, self)
    end
end

UpdaterDialog.onCloseWidget = UpdaterDialog.close

function UpdaterDialog.open(opts)
    local ctrl = UpdaterDialog.new(opts)
    ctrl:startCheck()
    return ctrl
end

return UpdaterDialog
