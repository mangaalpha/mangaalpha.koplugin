--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

External remote-control bridge compatible with KOReader HTTP Inspector clients
(including Hugo koreader_remote_turnpages and ecosystem page-turn remotes).
Never auto-starts HTTP Inspector or mutates G_reader_settings.httpinspector.autostart.
--]]--

-- INVARIANT(§1.6)

local RemoteControl = {}

-- Locked engineering ceiling (pending AT-15 registration): clamp single relative jump steps.
RemoteControl.REMOTE_MAX_REL_STEP = 50

local DEFAULT_INSPECTOR_PORT = 8080

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then return mod end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, mod_name:gsub("/", "."))
        if ok_dot then return mod_dot end
    end
    return nil
end

local ok_i18n, I18nMod = pcall(require, "ui.i18n")
local function _(s)
    local mod = package.loaded["ui.i18n"] or (ok_i18n and I18nMod) or nil
    if type(mod) == "table" and type(mod.t) == "function" then
        return mod.t(s)
    end
    return s
end

local function indexField(obj, key)
    return obj[key]
end

local function getMethod(obj, key)
    if not obj then return nil end
    local t = type(obj)
    if t == "table" then
        local fn = obj[key]
        return type(fn) == "function" and fn or nil
    end
    if t == "userdata" or t == "cdata" then
        local ok, fn = pcall(indexField, obj, key)
        if ok and type(fn) == "function" then return fn end
    end
    return nil
end

local function normalizePort(val)
    local n = tonumber(val)
    if type(n) == "number" and n == n and n >= 1 and n <= 65535 then
        return math.floor(n)
    end
    return nil
end

local function getReaderSettings(opts)
    if type(opts) == "table" and type(opts.reader_settings) ~= "nil" then
        return opts.reader_settings or nil
    end
    if type(G_reader_settings) ~= "nil" then
        return G_reader_settings
    end
    return nil
end

-- Pure read-only port lookup; never writes to G_reader_settings.
local function readInspectorPort(inspector, opts)
    local settings = getReaderSettings(opts)
    local read_fn = getMethod(settings, "readSetting")
    if read_fn then
        local ok_cfg, cfg = pcall(read_fn, settings, "httpinspector")
        if ok_cfg and type(cfg) == "table" then
            local port = normalizePort(cfg.port)
            if port then return port end
        end
    end
    if type(inspector) == "table" then
        local port = normalizePort(inspector.port)
        if port then return port end
    end
    return DEFAULT_INSPECTOR_PORT
end

local function probeInspectorRunning(inspector)
    local is_running = getMethod(inspector, "isRunning")
    if not is_running then return false end
    local ok, running = pcall(is_running, inspector)
    return ok and running == true or false
end

-- Resolves KOReader's httpinspector plugin via frontend/pluginloader.lua
-- (module name "pluginloader", never "ui/pluginloader"), with ui.httpinspector fallback.
function RemoteControl.getInspectorInstance(ui, opts)
    if type(opts) == "table" and type(opts.inspector) ~= "nil" then
        return opts.inspector or nil
    end
    local plugin_loader = (type(opts) == "table" and type(opts.plugin_loader) ~= "nil")
        and (opts.plugin_loader or nil) or safeRequire("pluginloader")
    local get_inst = getMethod(plugin_loader, "getPluginInstance")
    if get_inst then
        local ok, inst = pcall(get_inst, plugin_loader, "httpinspector")
        if ok and type(inst) == "table" then return inst end
    end
    if type(ui) == "table" and type(ui.httpinspector) == "table" then
        return ui.httpinspector
    end
    return nil
end

-- Pure read-only status probe: never starts the server or mutates G_reader_settings.
function RemoteControl.getInspectorStatus(ui, opts)
    local inspector = RemoteControl.getInspectorInstance(ui, opts)
    local port = readInspectorPort(inspector, opts)
    if not inspector then
        return { available = false, running = false, port = port }
    end
    return { available = true, running = probeInspectorRunning(inspector), port = port }
end

-- Explicit user-triggered start/stop toggle for HTTP Inspector.
-- Strictly forbidden from modifying G_reader_settings.httpinspector.autostart.
function RemoteControl.toggleInspectorServer(ui, opts)
    local inspector = RemoteControl.getInspectorInstance(ui, opts)
    if not inspector then
        return false, RemoteControl.getInspectorStatus(ui, opts), "unavailable"
    end
    local action_name = probeInspectorRunning(inspector) and "stop" or "start"
    local action_fn = getMethod(inspector, action_name)
    if not action_fn then
        return false, RemoteControl.getInspectorStatus(ui, opts), "missing_" .. action_name
    end
    local ok_call, call_err = pcall(action_fn, inspector)
    local status = RemoteControl.getInspectorStatus(ui, opts)
    if not ok_call then
        return false, status, tostring(call_err)
    end
    return true, status, nil
end

function RemoteControl.formatStatusText(status)
    if type(status) ~= "table" or status.available ~= true then
        return _("未启用 KOReader HTTP Inspector 插件")
    end
    local port = normalizePort(status.port) or DEFAULT_INSPECTOR_PORT
    if status.running == true then
        return string.format(_("运行中（端口 %d，仅限受信任局域网）"), port)
    end
    return string.format(_("未启动（端口 %d）"), port)
end

local function resolveUIManager(widget, spec)
    if type(spec.ui_manager) == "table" then return spec.ui_manager end
    if type(widget) == "table" and type(widget.ui_manager) == "table" then return widget.ui_manager end
    return safeRequire("ui/uimanager")
end

local function resolveScreen(widget, spec)
    if type(spec.screen) ~= "nil" and spec.screen ~= false then return spec.screen end
    if type(spec.device) == "table" and type(spec.device.screen) ~= "nil" and spec.device.screen ~= false then
        return spec.device.screen
    end
    if type(widget) == "table" then
        if type(widget.screen) ~= "nil" and widget.screen ~= false then return widget.screen end
        if type(widget.device) == "table" and type(widget.device.screen) ~= "nil" and widget.device.screen ~= false then
            return widget.device.screen
        end
    end
    local dev = safeRequire("device")
    if type(dev) == "table" and type(dev.screen) ~= "nil" and dev.screen ~= false then
        return dev.screen
    end
    return nil
end

local function evalFlag(flag, self)
    if type(flag) == "function" then
        local ok, res = pcall(flag, self)
        return ok and res == true
    end
    return flag == true
end

local function isRotationAllowed(cfg, self)
    if cfg.allow_rotation == nil then
        return true
    end
    if type(cfg.allow_rotation) == "function" then
        local ok, res = pcall(cfg.allow_rotation, self)
        return ok and res ~= false and res ~= nil
    end
    return cfg.allow_rotation ~= false
end

-- Binds the 8 standard KOReader remote-control event handlers onto a widget while
-- preserving any pre-existing handlers for backward compatibility when disabled.
function RemoteControl.bindView(widget, spec)
    if type(widget) ~= "table" then return widget end
    local cfg = type(spec) == "table" and spec or {}

    local prev_map = widget._ma_remote_prev_handlers
    if type(prev_map) ~= "table" then
        prev_map = {
            onGotoViewRel = widget.onGotoViewRel,
            onGotoView = widget.onGotoView,
            onGotoPage = widget.onGotoPage,
            onFullRefresh = widget.onFullRefresh,
            onSetRotationMode = widget.onSetRotationMode,
            onIterateRotation = widget.onIterateRotation,
            onSwapRotation = widget.onSwapRotation,
            onInvertRotation = widget.onInvertRotation,
        }
        widget._ma_remote_prev_handlers = prev_map
    end

    local function callPrev(name, self, ...)
        local fn = prev_map[name]
        if type(fn) == "function" then
            return fn(self, ...)
        end
        return nil
    end

    local function readCurrentRotation(screen)
        local get_rot = getMethod(screen, "getRotationMode")
        if get_rot then
            local ok_cur, cur = pcall(get_rot, screen)
            local n = ok_cur and tonumber(cur) or nil
            if n == 0 or n == 1 or n == 2 or n == 3 then
                return n
            end
        end
        return 0
    end

    local function applyRotationMode(self, r)
        if r ~= 0 and r ~= 1 and r ~= 2 and r ~= 3 then
            return true
        end
        local screen = resolveScreen(self, cfg)
        local set_rot = getMethod(screen, "setRotationMode")
        if set_rot then
            local get_rot = getMethod(screen, "getRotationMode")
            local should_apply = true
            if get_rot then
                local ok_cur, cur = pcall(get_rot, screen)
                if ok_cur and cur == r then should_apply = false end
            end
            if should_apply then pcall(set_rot, screen, r) end
        end
        if type(cfg.on_set_rotation) == "function" then
            cfg.on_set_rotation(r, self)
        end
        return true
    end

    widget.onGotoViewRel = function(self, diff)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onGotoViewRel", self, diff) end
        local n = tonumber(diff)
        -- Strictly no-op on 0 / non-numeric to support Hugo /koreader/event/GotoViewRel/0 probes.
        if not n or n ~= n or n == 0 then return true end
        local steps = math.min(math.abs(math.floor(n)), RemoteControl.REMOTE_MAX_REL_STEP)
        if steps <= 0 then return true end
        local turn_fn = (n > 0) and cfg.on_next or cfg.on_prev
        if type(turn_fn) == "function" then
            if type(cfg.on_before_turn) == "function" then
                cfg.on_before_turn(self, n, steps)
            end
            for _step = 1, steps do
                if turn_fn(self) == false then
                    break
                end
            end
        end
        return true
    end

    widget.onGotoView = function(self, view_idx)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onGotoView", self, view_idx) end
        local idx = tonumber(view_idx)
        if idx and idx == idx and idx ~= math.huge and idx ~= -math.huge and type(cfg.on_goto_view) == "function" then
            cfg.on_goto_view(math.floor(idx), self)
        end
        return true
    end

    widget.onGotoPage = function(self, page_num)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onGotoPage", self, page_num) end
        local page = tonumber(page_num)
        if page and page == page and page ~= math.huge and page ~= -math.huge and type(cfg.on_goto_page) == "function" then
            cfg.on_goto_page(math.floor(page), self)
        end
        return true
    end

    widget.onFullRefresh = function(self)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onFullRefresh", self) end
        local handled = false
        if type(cfg.on_full_refresh) == "function" then
            handled = (cfg.on_full_refresh(self) == true)
        end
        if not handled then
            local ui_mgr = resolveUIManager(self, cfg)
            local set_dirty = getMethod(ui_mgr, "setDirty")
            if set_dirty then
                if type(self.dithered) == "boolean" then
                    set_dirty(ui_mgr, self, "full", nil, self.dithered)
                else
                    set_dirty(ui_mgr, self, "full")
                end
            end
        end
        return true
    end

    widget.onSetRotationMode = function(self, mode)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onSetRotationMode", self, mode) end
        if not isRotationAllowed(cfg, self) then return true end
        return applyRotationMode(self, tonumber(mode))
    end

    widget.onIterateRotation = function(self, ccw)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onIterateRotation", self, ccw) end
        if not isRotationAllowed(cfg, self) then return true end
        local cur = readCurrentRotation(resolveScreen(self, cfg))
        local is_ccw = (ccw == true) or (tonumber(ccw) == 1)
            or (type(ccw) == "string" and string.lower(ccw) == "ccw")
        local step = is_ccw and 3 or 1
        return applyRotationMode(self, (cur + step) % 4)
    end

    widget.onSwapRotation = function(self)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onSwapRotation", self) end
        if not isRotationAllowed(cfg, self) then return true end
        local cur = readCurrentRotation(resolveScreen(self, cfg))
        local target
        if cur == 0 then
            target = 1
        elseif cur == 1 then
            target = 0
        elseif cur == 2 then
            target = 3
        else
            target = 2
        end
        return applyRotationMode(self, target)
    end

    widget.onInvertRotation = function(self)
        if evalFlag(cfg.block_passthrough, self) then return true end
        if not evalFlag(cfg.is_enabled, self) then return callPrev("onInvertRotation", self) end
        if not isRotationAllowed(cfg, self) then return true end
        local cur = readCurrentRotation(resolveScreen(self, cfg))
        return applyRotationMode(self, (cur + 2) % 4)
    end

    return widget
end

return RemoteControl
