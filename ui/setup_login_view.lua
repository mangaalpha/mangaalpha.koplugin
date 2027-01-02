--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

First-run onboarding, server switcher, and 3-way zero-friction pairing view:
1. One-tap USB/MTP `mangaalpha.txt` scan + atomic import-and-burn (recommended);
2. Username/password one-shot login to mint a permanent `fk115_...` API key;
3. Manual `server_url` + `fk115_...` API key entry with status verification.
Pure 1-bit monochrome, 0dp corners, zero animation, FocusManager D-pad ready (UD-01, UD-05).
--]]--

-- INVARIANT(§1.3, §1.4, §1.5, §1.6)

local DetailHelpers = require("ui/detail_helpers")
local UIUtil = DetailHelpers.Util

local H = {}

function H.safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, mod_name:gsub("/", "."))
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local I18n = H.safeRequire("ui.i18n") or H.safeRequire("ui/i18n")
local _ = (type(I18n) == "table" and type(I18n.t) == "function") and I18n.t or function(s)
    return s
end

local function resolveBaseClass()
    local fm = H.safeRequire("ui/widget/focusmanager")
    if type(fm) == "table" and type(fm.extend) == "function" then
        return fm
    end
    local ic = H.safeRequire("ui/widget/container/inputcontainer")
    if type(ic) == "table" and type(ic.extend) == "function" then
        return ic
    end
    local wc = H.safeRequire("ui/widget/container/widgetcontainer")
    if type(wc) == "table" and type(wc.extend) == "function" then
        return wc
    end
    local Base = {}
    Base.__index = Base
    function Base:extend(tbl)
        tbl = tbl or {}
        tbl.__index = tbl
        return setmetatable(tbl, { __index = self })
    end
    function Base:_init()
        self._ordered_touch_zones = self._ordered_touch_zones or {}
        self._zones = self._zones or {}
        self.ges_events = self.ges_events or {}
        self.key_events = self.key_events or {}
    end
    function Base:new(o)
        o = o or {}
        setmetatable(o, self)
        self.__index = self
        if type(o._init) == "function" then
            o:_init()
        end
        if type(o.init) == "function" then
            o:init()
        end
        return o
    end
    return Base
end

local BaseWidget = resolveBaseClass()

-- ============================================================================
-- Lightweight Fallback Shims for Wave K-2 Track 1 Modules (ui/theme, ui/modal_sheet)
-- ============================================================================

local FallbackTheme = {
    RADIUS = 0,
    BORDER_THIN = 1,
    BORDER_THICK = 2,
}

function FallbackTheme.clampTextScale(s)
    local n = tonumber(s) or 1.0
    if n < 0.85 then
        return 0.85
    end
    if n > 1.35 then
        return 1.35
    end
    return n
end

function FallbackTheme.scaleFont(pt, s)
    local scale = FallbackTheme.clampTextScale(s)
    return math.max(10, math.floor((tonumber(pt) or 16) * scale + 0.5))
end

function FallbackTheme.getScreenMetrics(screen)
    local w = 1072
    local h = 1448
    local dpi = 300
    if type(screen) == "table" then
        if type(screen.getWidth) == "function" then
            local ok_w, sw = pcall(screen.getWidth, screen)
            if ok_w and type(sw) == "number" and sw > 0 then
                w = sw
            end
        end
        if type(screen.getHeight) == "function" then
            local ok_h, sh = pcall(screen.getHeight, screen)
            if ok_h and type(sh) == "number" and sh > 0 then
                h = sh
            end
        end
        if type(screen.getDPI) == "function" then
            local ok_d, sd = pcall(screen.getDPI, screen)
            if ok_d and type(sd) == "number" and sd > 0 then
                dpi = sd
            end
        end
    end
    local diag_in = math.sqrt(w * w + h * h) / dpi
    return {
        w = w,
        h = h,
        width = w,
        height = h,
        dpi = dpi,
        diag_in = diag_in,
        is_landscape = w > h,
    }
end

local function makeSimpleWidgetClass(kind)
    local Cls = {}
    Cls.__index = Cls
    function Cls:new(opts)
        local obj = {}
        if type(opts) == "table" then
            for k, v in pairs(opts) do
                obj[k] = v
            end
        end
        obj._widget_kind = kind
        return setmetatable(obj, self)
    end
    function Cls:getSize()
        return { w = self.width or 120, h = self.height or 44 }
    end
    function Cls:paintTo()
        -- No-op fallback when KOReader paint pipeline is absent.
    end
    function Cls:onFocus()
        self.focused = true
    end
    function Cls:onUnfocus()
        self.focused = false
    end
    function Cls:onPress()
        if type(self.on_toggle) == "function" then
            self.checked = self.checked ~= true
            self.on_toggle(self.checked)
            return true
        end
        if type(self.callback) == "function" then
            self.callback()
            return true
        end
        return false
    end
    return Cls
end

FallbackTheme.MonoButton = makeSimpleWidgetClass("MonoButton")
FallbackTheme.MonoChip = makeSimpleWidgetClass("MonoChip")
FallbackTheme.MonoToggleRow = makeSimpleWidgetClass("MonoToggleRow")
FallbackTheme.MonoHeader = makeSimpleWidgetClass("MonoHeader")

local FallbackModalSheet = {}

function FallbackModalSheet.showChoiceDialog(opts)
    return opts
end

function FallbackModalSheet.showTextInputDialog(opts)
    local UIManager = H.safeRequire("ui/uimanager")
    local InputDialog = H.safeRequire("ui/widget/inputdialog")
    if UIManager and type(UIManager.show) == "function" and InputDialog and type(InputDialog.new) == "function" then
        local dlg
        dlg = InputDialog:new{
            title = opts.title or "",
            input = opts.value or opts.text or "",
            input_hint = opts.hint or "",
            text_type = opts.is_password and "password" or "text",
            buttons = {
                {
                    {
                        text = opts.cancel_text or _("取消"),
                        callback = function()
                            UIManager:close(dlg)
                            if type(opts.on_cancel) == "function" then
                                opts.on_cancel()
                            end
                        end,
                    },
                    {
                        text = opts.ok_text or _("确定"),
                        is_enter_default = true,
                        callback = function()
                            local val = dlg:getInputText()
                            UIManager:close(dlg)
                            if type(opts.on_confirm) == "function" then
                                opts.on_confirm(val)
                            end
                        end,
                    },
                },
            },
        }
        UIManager:show(dlg)
        if type(dlg.onShowKeyboard) == "function" then
            dlg:onShowKeyboard()
        end
        return dlg
    end
    return opts
end

function H.resolveProxy(injected, mod_name, fallback)
    local primary = injected or H.safeRequire(mod_name)
    if type(primary) ~= "table" then
        return fallback
    end
    return setmetatable({}, {
        __index = function(_tbl, key)
            local val = primary[key]
            -- Use type(val) ~= "nil" so LuaJIT FFI cdata (e.g. Color8) never invokes __eq(cdata, nil).
            if type(val) ~= "nil" then
                return val
            end
            return fallback[key]
        end,
    })
end

function H.trim(str)
    if type(str) ~= "string" then
        return ""
    end
    return str:match("^%s*(.-)%s*$") or ""
end

function H.normalizeServerUrl(raw)
    local trimmed = H.trim(raw)
    if trimmed == "" then
        return nil, "missing_server_url"
    end
    local scheme, rest = trimmed:match("^(https?)://(%S+)$")
    if not scheme or not rest then
        return nil, "invalid_server_url"
    end
    local normalized = (scheme .. "://" .. rest):gsub("/+$", "")
    if not normalized:match("^https?://[^/%s]+") then
        return nil, "invalid_server_url"
    end
    return normalized, nil
end

function H.maskSecret(secret)
    if type(secret) ~= "string" or secret == "" then
        return _("未填写")
    end
    if secret:match("^fk115_") and #secret > 10 then
        return secret:sub(1, 8) .. "…" .. secret:sub(-3)
    end
    return string.rep("*", math.min(8, math.max(4, #secret)))
end

function H.maskProxyUrlForDisplay(raw)
    if type(raw) ~= "string" or raw == "" then
        return _("未设置")
    end
    local scheme, rest = raw:match("^([A-Za-z][A-Za-z0-9+.-]*://)(.+)$")
    if scheme and rest then
        local hostport = rest:match("^.+@([^@]+)$")
        if hostport then
            return scheme .. "***@" .. hostport
        end
    end
    return raw
end

function H.normalizeProxyMode(raw)
    if type(raw) == "string" then
        local low = string.lower(H.trim(raw))
        if low == "off" or low == "auto" or low == "always" then
            return low
        end
    end
    return "off"
end

function H.formatProxyModeShort(mode)
    local norm = H.normalizeProxyMode(mode)
    if norm == "auto" then return _("自动") end
    if norm == "always" then return _("始终") end
    return _("关")
end

function H.formatProxyModeLabel(mode)
    local norm = H.normalizeProxyMode(mode)
    if norm == "auto" then return _("自动回退") end
    if norm == "always" then return _("始终") end
    return _("关")
end

function H.formatUsbAuthError(err_code)
    if err_code == "utf16_unsupported" then
        return _("检测到 mangaalpha.txt 为 UTF-16 编码，暂不支持。请用记事本另存为 UTF-8 编码后重试。")
    elseif err_code == "empty_content" then
        return _("mangaalpha.txt 内容为空。请第 1 行填服务器地址，第 2 行填 fk115_ 密钥。")
    elseif err_code == "missing_api_key" then
        return _("mangaalpha.txt 缺少第 2 行 API Key（须以 fk115_ 开头）。")
    elseif err_code == "invalid_server_url" then
        return _("mangaalpha.txt 第 1 行服务器地址格式无效，须以 http:// 或 https:// 开头。")
    elseif err_code == "invalid_api_key" then
        return _("mangaalpha.txt 第 2 行 API Key 无效，须以 fk115_ 开头。")
    elseif err_code == "save_auth_failed" then
        return _("写入本地凭据失败，请检查电纸书存储空间后重试。")
    elseif err_code == nil or err_code == "" then
        return _("未在电纸书根目录或插件目录找到 mangaalpha.txt，请复制配对文件后重试。")
    end
    return _("导入 mangaalpha.txt 失败：") .. tostring(err_code)
end

function H.appendRow(layout, row)
    if type(row) ~= "table" then
        return
    end
    local clean = {}
    for i = 1, #row do
        if row[i] ~= nil then
            clean[#clean + 1] = row[i]
        end
    end
    if #clean > 0 then
        layout[#layout + 1] = clean
    end
end

function H.buildTextLine(text, font_size, max_width, surface, ink)
    return UIUtil.buildTextLineThemed(text, font_size, max_width, surface, ink)
end

function H.buildVerticalGroup(items)
    local VerticalGroup = H.safeRequire("ui/widget/verticalgroup")
    if VerticalGroup and type(VerticalGroup.new) == "function" then
        local cfg = { align = "left" }
        for i = 1, #items do cfg[i] = items[i] end
        return VerticalGroup:new(cfg)
    end
    return { _widget_kind = "VerticalGroup", children = items }
end

function H.buildHorizontalGroup(items)
    local HorizontalGroup = H.safeRequire("ui/widget/horizontalgroup")
    if HorizontalGroup and type(HorizontalGroup.new) == "function" then
        local cfg = { align = "center" }
        for i = 1, #items do cfg[i] = items[i] end
        return HorizontalGroup:new(cfg)
    end
    return { _widget_kind = "HorizontalGroup", children = items }
end

function H.wrapFullScreen(inner, width, height, surface)
    local root = UIUtil.wrapFullScreenThemed(inner, width, height, surface)
    if type(root) == "table" and root._widget_kind ~= "RootFrame" then
        root.padding = 12
    end
    return root
end

-- ============================================================================
-- SetupLoginView
-- ============================================================================

local SetupLoginView = BaseWidget:extend{
    name = "mangaalpha_setup_login_view",
    covers_fullscreen = true,
}

-- Custom :new MUST invoke InputContainer/FocusManager:_init()
-- so _ordered_touch_zones and ges_events are initialized before any blank-area tap.
function SetupLoginView:new(o)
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

function SetupLoginView:init()
    if self._initialized then
        return
    end
    self._initialized = true

    self._theme = H.resolveProxy(self.theme, "ui/theme", FallbackTheme)
    self._modal = H.resolveProxy(self.modal_sheet, "ui/modal_sheet", FallbackModalSheet)
    self._storage = self.storage or H.safeRequire("storage")
    self._usb_auth = self.usb_auth or H.safeRequire("usb_auth")
    self._launcher = self.launcher or H.safeRequire("launcher")
    self._http_worker = self.http_worker or H.safeRequire("http_worker")
    self._proxy_tunnel = self.proxy_tunnel or H.safeRequire("net/proxy_tunnel")
    self._diag = self.diag
    if self.storage_opts == nil and type(self.plugin) == "table" and self.plugin.storage_opts ~= nil then
        self.storage_opts = self.plugin.storage_opts
    end
    self._closed = false
    self._busy = false
    self._transient_widgets = {}

    self.auth_mode = (self.auth_mode == "apikey") and "apikey" or "password"
    self.server_url = H.trim(self.initial_server_url or self.server_url or "")
    self.username = H.trim(self.username or "")
    self.password = ""
    self.api_key = ""
    self.insecure_tls = self.insecure_tls == true
    local explicit_proxy_mode = self.proxy_mode ~= nil
    self.proxy_mode = H.normalizeProxyMode(self.proxy_mode)
    self.proxy_url = H.trim(self.proxy_url or "")
    self.proxy_username = type(self.proxy_username) == "string" and H.trim(self.proxy_username) or ""
    self.proxy_password = type(self.proxy_password) == "string" and self.proxy_password or ""
    self.text_scale = self._theme.clampTextScale(self.text_scale or 1.0)
    self.status_message = self.status_message or _("请选择配对方式连接到 MangaAlpha 服务端。")

    -- Pre-fill existing server_url, insecure_tls, and network proxy config from local storage.
    if self._storage and type(self._storage.loadConfig) == "function" then
        local ok_cfg, cfg = pcall(self._storage.loadConfig, self.storage_opts)
        if ok_cfg and type(cfg) == "table" and type(cfg.auth) == "table" then
            if self.server_url == "" and type(cfg.auth.server_url) == "string" and cfg.auth.server_url ~= "" then
                self.server_url = cfg.auth.server_url
            end
            if self.insecure_tls == false and cfg.auth.insecure_tls == true then
                self.insecure_tls = true
            end
            if not explicit_proxy_mode and cfg.auth.proxy_mode ~= nil then
                self.proxy_mode = H.normalizeProxyMode(cfg.auth.proxy_mode)
            end
            if self.proxy_url == "" and type(cfg.auth.proxy_url) == "string" and cfg.auth.proxy_url ~= "" then
                self.proxy_url = H.trim(cfg.auth.proxy_url)
            end
            if self.proxy_username == "" and type(cfg.auth.proxy_username) == "string" then
                self.proxy_username = H.trim(cfg.auth.proxy_username)
            end
            if self.proxy_password == "" and type(cfg.auth.proxy_password) == "string" then
                self.proxy_password = cfg.auth.proxy_password
            end
        end
        if ok_cfg and type(cfg) == "table" and type(cfg.devices) == "table" and type(I18n) == "table" then
            local node = cfg.devices[self:_resolveDeviceId()]
            if type(node) == "table" and type(node.device_prefs) == "table"
                and type(node.device_prefs.language) == "string" and node.device_prefs.language ~= "" then
                I18n.setLanguageMode(node.device_prefs.language)
                self.status_message = _("请选择配对方式连接到 MangaAlpha 服务端。")
            end
        end
    end

    if type(BaseWidget.init) == "function" and BaseWidget.init ~= SetupLoginView.init then
        self.layout = self.layout or {}
        pcall(BaseWidget.init, self)
    end

    self:_bindKeyEvents()
    self:_rebuildUI()
end

function SetupLoginView:_getUIManager()
    if self.ui_manager ~= nil then
        return self.ui_manager or nil
    end
    return H.safeRequire("ui/uimanager")
end

function SetupLoginView:_getDevice()
    if self.device ~= nil then
        return self.device or nil
    end
    return H.safeRequire("device")
end

function SetupLoginView:_getScreen()
    if type(self.screen) ~= "nil" then
        return self.screen or nil
    end
    local dev = self:_getDevice()
    if type(dev) == "table" and type(dev.screen) ~= "nil" and dev.screen ~= false then
        return dev.screen
    end
    return nil
end

function SetupLoginView:_getApiClient()
    if self.api_client then
        return self.api_client
    end
    local ApiClient = H.safeRequire("api_client")
    if type(ApiClient) == "table" and type(ApiClient.new) == "function" then
        self.api_client = ApiClient.new({
            server_url = self.server_url,
            insecure_tls = self.insecure_tls,
            proxy_mode = self.proxy_mode,
            proxy_url = self.proxy_url,
            proxy_username = self.proxy_username,
            proxy_password = self.proxy_password,
            storage = self._storage,
            storage_opts = self.storage_opts,
            diag_logger = self._diag,
        })
        return self.api_client
    end
    return nil
end

function SetupLoginView:_buildProxyConfigTable()
    return {
        mode = self.proxy_mode,
        proxy_mode = self.proxy_mode,
        url = self.proxy_url,
        proxy_url = self.proxy_url,
        username = self.proxy_username,
        proxy_username = self.proxy_username,
        password = self.proxy_password,
        proxy_password = self.proxy_password,
    }
end

function SetupLoginView:_syncProxyToClient(client)
    local c = client or self.api_client
    if type(c) ~= "table" then
        return
    end
    local proxy_cfg = self:_buildProxyConfigTable()
    if type(c.setProxyConfig) == "function" then
        c:setProxyConfig(proxy_cfg)
    elseif type(c.applyAuthConfig) == "function" then
        c:applyAuthConfig({
            server_url = self.server_url,
            insecure_tls = self.insecure_tls == true,
            proxy_mode = self.proxy_mode,
            proxy_url = self.proxy_url,
            proxy_username = self.proxy_username,
            proxy_password = self.proxy_password,
        })
    end
end

function SetupLoginView:_resolveDeviceLabel()
    if type(self.device_label) == "string" and self.device_label ~= "" then
        return self.device_label
    end
    local dev = self:_getDevice()
    if type(dev) == "table" and type(dev.model) == "string" and dev.model ~= "" then
        return dev.model
    end
    return "e-ink"
end

function SetupLoginView:_resolveDeviceId()
    local raw = nil
    if type(self.device_id) == "string" and self.device_id ~= "" then
        raw = self.device_id
    elseif self.api_client and type(self.api_client.device_id) == "string" and self.api_client.device_id ~= "" then
        raw = self.api_client.device_id
    elseif type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, sid = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(sid) == "string" and sid ~= "" then raw = sid end
    end
    if raw == nil and type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then raw = DEVICE_ID end
    if raw == nil then
        local dev = self:_getDevice()
        if type(dev) == "table" and type(dev.model) == "string" and dev.model ~= "" then raw = dev.model end
    end
    local oc = H.safeRequire("reader/offload_client")
    if type(oc) == "table" and type(oc.sanitizeDeviceId) == "function" then
        return (oc.sanitizeDeviceId(raw, "default-device"))
    end
    return raw or "default-device"
end

function SetupLoginView:_readExitToNativePref()
    if not self._storage or type(self._storage.loadConfig) ~= "function" then
        return true
    end
    local ok_cfg, cfg = pcall(self._storage.loadConfig, self.storage_opts)
    if not ok_cfg or type(cfg) ~= "table" or type(cfg.devices) ~= "table" then
        return true
    end
    local dev_id = self:_resolveDeviceId()
    local node = cfg.devices[dev_id]
    if type(node) == "table" and type(node.device_prefs) == "table"
        and type(node.device_prefs.exit_to_native) == "boolean" then
        return node.device_prefs.exit_to_native
    end
    return true
end

function SetupLoginView:_invalidateDiagSecretsCache()
    local diag = self.diag or self._diag
    if type(diag) == "table" and type(diag.invalidateSecretsCache) == "function" then
        pcall(diag.invalidateSecretsCache, diag)
    end
end

function SetupLoginView:_freeTransientWidgets()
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

function SetupLoginView:_trackTransientWidget(w)
    if type(w) == "table" then
        self._transient_widgets = self._transient_widgets or {}
        self._transient_widgets[#self._transient_widgets + 1] = w
    end
    return w
end

function SetupLoginView:_clampFocusSelection()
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

function SetupLoginView:_isDirectLaunch()
    if self.direct_launch ~= nil then
        return self.direct_launch == true
    end
    if self._launcher and type(self._launcher.isDirectLaunch) == "function" then
        local ok, flag = pcall(self._launcher.isDirectLaunch)
        if ok and type(flag) == "boolean" then
            return flag
        end
    end
    return false
end

function SetupLoginView:_bindKeyEvents()
    -- Device:hasKeys() MUST be called with colon + parentheses.
    local dev = self:_getDevice()
    local has_keys = type(dev) == "table" and type(dev.hasKeys) == "function" and dev:hasKeys() == true
    if not has_keys and self.force_key_events ~= true then
        return
    end
    local Input = H.safeRequire("device/input")
    local back_group = (Input and Input.group and Input.group.Back) or { "Back" }
    self.key_events = self.key_events or {}
    self.key_events.Back = { { back_group } }
end

function SetupLoginView:onBack()
    self:exitView()
    return true
end

function SetupLoginView:_onNightModeEvent()
    return UIUtil.dispatchNightModeRefresh(self:_getUIManager(), function()
        if self._closed then return end
        if self._theme and type(self._theme.getPolarity) == "function" then
            self._theme.getPolarity(self:_getScreen())
        end
        self:_rebuildUI()
        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.setDirty) == "function" then
            ui_mgr:setDirty(self, "full")
        end
    end)
end

function SetupLoginView:onToggleNightMode()
    return self:_onNightModeEvent()
end

function SetupLoginView:onSetNightMode()
    return self:_onNightModeEvent()
end

function SetupLoginView:getProxyButtonText()
    return _("网络代理：") .. H.formatProxyModeShort(self.proxy_mode)
end

function SetupLoginView:_runWhenConnected(fn)
    -- Strictly wake network via HttpWorker.runWhenConnected (never runWhenOnline).
    if self._http_worker and type(self._http_worker.runWhenConnected) == "function" then
        self._http_worker.runWhenConnected(fn, { _network_mgr = self.network_mgr })
        return
    end
    local net_mgr = self.network_mgr or H.safeRequire("ui/network/manager")
    if net_mgr and type(net_mgr.runWhenConnected) == "function" then
        net_mgr:runWhenConnected(fn)
    else
        fn()
    end
end

function SetupLoginView:_setStatus(msg)
    self.status_message = tostring(msg or "")
    self:_rebuildUI()
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.setDirty) == "function" then
        ui_mgr:setDirty(self, "ui")
    end
end

function SetupLoginView:_logSafe(level, message)
    -- Never log raw passwords, API keys, or private hostnames.
    if self._diag and type(self._diag.record) == "function" then
        pcall(self._diag.record, self._diag, level, "setup_login", message)
    end
end

function SetupLoginView:_setAuthMode(mode)
    local next_mode = (mode == "apikey") and "apikey" or "password"
    if self.auth_mode == next_mode then
        return
    end
    self.auth_mode = next_mode
    self:_rebuildUI()
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.setDirty) == "function" then
        ui_mgr:setDirty(self, "ui")
    end
end

function SetupLoginView:_openFieldEditor(title, initial_val, hint, is_password, on_save, opts)
    local raw_opts = type(opts) == "table" and opts or {}
    self._modal.showTextInputDialog({
        title = title,
        input = initial_val or "",
        value = initial_val or "",
        text = initial_val or "",
        input_hint = hint or "",
        hint = hint or "",
        text_type = is_password and "password" or nil,
        is_password = is_password == true,
        screen = self:_getScreen(),
        ui_manager = self.ui_manager,
        on_confirm = function(val)
            if self._closed then return end
            on_save(raw_opts.raw == true and tostring(val or "") or H.trim(val))
            if raw_opts.skip_rebuild ~= true then
                self:_rebuildUI()
                local ui_mgr = self:_getUIManager()
                if ui_mgr and type(ui_mgr.setDirty) == "function" then
                    ui_mgr:setDirty(self, "ui")
                end
            end
        end,
    })
end

function SetupLoginView:_validateProxyUrl(raw_url)
    local clean = H.trim(raw_url or "")
    if clean == "" then
        return "", nil
    end
    local pt = self._proxy_tunnel
    if type(pt) == "table" and type(pt.parseConfig) == "function" then
        local parsed, err = pt.parseConfig(clean)
        if not parsed then
            return nil, err or "invalid_proxy_url"
        end
        return clean, nil
    end
    if not clean:match("^https?://[^/%s]+") and not clean:match("^socks5h?://[^/%s]+") then
        return nil, "invalid_proxy_url"
    end
    return clean, nil
end

function SetupLoginView:_redactProxyMessage(msg)
    local pt = self._proxy_tunnel
    if type(pt) == "table" and type(pt.redactProxyText) == "function" then
        return pt.redactProxyText(msg, self:_buildProxyConfigTable())
    end
    return tostring(msg or "")
end

function SetupLoginView:updateProxyConfig(fields)
    if type(fields) ~= "table" then
        return false, "invalid_proxy_fields"
    end
    local next_mode = fields.proxy_mode ~= nil and H.normalizeProxyMode(fields.proxy_mode) or self.proxy_mode
    local next_url = self.proxy_url
    if fields.proxy_url ~= nil then
        local valid_url, url_err = self:_validateProxyUrl(fields.proxy_url)
        if not valid_url then
            local msg = _("代理地址格式无效，请使用 http://host:port、socks5://host:port 或 socks5h://host:port。")
            self:_logSafe("WARN", "rejected invalid network proxy url")
            self:_setStatus(msg)
            return false, url_err or "invalid_proxy_url"
        end
        next_url = valid_url
    end
    local next_user = fields.proxy_username ~= nil and H.trim(fields.proxy_username) or self.proxy_username
    local next_pass = fields.proxy_password ~= nil and tostring(fields.proxy_password) or self.proxy_password

    local auth_patch = {
        proxy_mode = next_mode,
        proxy_url = next_url,
        proxy_username = next_user,
        proxy_password = next_pass,
    }
    if self._storage and type(self._storage.saveAuth) == "function" then
        local saved, save_err = self._storage.saveAuth(auth_patch, self.storage_opts)
        if not saved then
            local msg = _("保存网络代理配置失败：") .. tostring(save_err or "save_auth_failed")
            self:_logSafe("WARN", "saveAuth failed for network proxy config")
            self:_setStatus(msg)
            return false, save_err or "save_auth_failed"
        end
    end

    self.proxy_mode = next_mode
    self.proxy_url = next_url
    self.proxy_username = next_user
    self.proxy_password = next_pass
    self:_invalidateDiagSecretsCache()
    self:_syncProxyToClient()
    self:_logSafe("INFO", "updated network proxy config mode=" .. next_mode)
    self:_setStatus(string.format(_("已保存网络代理配置（模式：%s）。"), H.formatProxyModeLabel(next_mode)))
    return true, nil
end

function SetupLoginView:setProxyMode(mode)
    return self:updateProxyConfig({ proxy_mode = mode })
end

function SetupLoginView:setProxyUrl(url)
    return self:updateProxyConfig({ proxy_url = url })
end

function SetupLoginView:setProxyUsername(username)
    return self:updateProxyConfig({ proxy_username = username })
end

function SetupLoginView:setProxyPassword(password)
    return self:updateProxyConfig({ proxy_password = password })
end

function SetupLoginView:openProxyModeDialog()
    local choices = {
        { label = _("关（直连）"), text = _("关（直连）"), value = "off", selected = self.proxy_mode == "off" },
        { label = _("自动回退（直连失败后走代理）"), text = _("自动回退（直连失败后走代理）"), value = "auto", selected = self.proxy_mode == "auto" },
        { label = _("始终（强制通过代理）"), text = _("始终（强制通过代理）"), value = "always", selected = self.proxy_mode == "always" },
    }
    return self._modal.showChoiceDialog({
        title = _("选择网络代理模式"),
        choices = choices,
        items = choices,
        selected = self.proxy_mode,
        selected_value = self.proxy_mode,
        text_scale = self.text_scale,
        screen = self:_getScreen(),
        ui_manager = self.ui_manager,
        on_select = function(choice)
            local val = type(choice) == "table" and (choice.value or choice.key) or choice
            if val ~= nil then
                self:setProxyMode(val)
            end
        end,
    })
end

function SetupLoginView:openProxyConfigDialog()
    local mode_label = H.formatProxyModeLabel(self.proxy_mode)
    local url_display = H.maskProxyUrlForDisplay(self.proxy_url)
    local user_display = self.proxy_username ~= "" and self.proxy_username or _("未填写")
    local pass_display = H.maskSecret(self.proxy_password)
    local choices = {
        { label = _("代理模式：") .. mode_label, value = "mode" },
        { label = _("代理地址：") .. url_display, value = "url" },
        { label = _("代理用户名（可选）：") .. user_display, value = "username" },
        { label = _("代理密码（可选）：") .. pass_display, value = "password" },
        { label = _("测试代理连通性"), value = "test" },
    }
    return self._modal.showChoiceDialog({
        title = _("网络代理配置"),
        choices = choices,
        items = choices,
        text_scale = self.text_scale,
        screen = self:_getScreen(),
        ui_manager = self.ui_manager,
        on_select = function(choice)
            local action = type(choice) == "table" and (choice.value or choice.key) or choice
            if action == "mode" then
                self:openProxyModeDialog()
            elseif action == "url" then
                self:_openFieldEditor(
                    _("输入代理地址"), self.proxy_url, _("http://host:port 或 socks5://host:port"),
                    false, function(val) self:setProxyUrl(val) end, { skip_rebuild = true }
                )
            elseif action == "username" then
                self:_openFieldEditor(
                    _("输入代理用户名（可选）"), self.proxy_username, _("留空表示无需认证"),
                    false, function(val) self:setProxyUsername(val) end, { skip_rebuild = true }
                )
            elseif action == "password" then
                self:_openFieldEditor(
                    _("输入代理密码（可选）"), "", _("留空可清除已保存代理密码"),
                    true, function(val) self:setProxyPassword(val) end, { skip_rebuild = true, raw = true }
                )
            elseif action == "test" then
                self:testProxyConnection()
            end
        end,
    })
end

function SetupLoginView:testProxyConnection(cb)
    local norm_url, url_err = H.normalizeServerUrl(self.server_url)
    if not norm_url then
        local msg = _("请先填写有效的服务器地址后再测试代理连通性。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, { ok = false, error = url_err or "invalid_server_url" })
        end
        return false, url_err or "invalid_server_url"
    end
    local clean_proxy, proxy_err = self:_validateProxyUrl(self.proxy_url)
    if not clean_proxy or clean_proxy == "" then
        local msg = proxy_err
            and _("代理地址格式无效，请检查后重试。")
            or _("请先填写代理地址后再测试代理连通性。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, { ok = false, error = proxy_err or "missing_proxy_url" })
        end
        return false, proxy_err or "missing_proxy_url"
    end
    local client = self:_getApiClient()
    if not client or type(client.testProxyConnection) ~= "function" then
        local msg = _("网络代理测试不可用。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, { ok = false, error = "proxy_test_unavailable" })
        end
        return false, "proxy_test_unavailable"
    end

    self._busy = true
    self:_setStatus(_("正在测试网络代理连通性…"))

    local function runTest()
        if self._closed then
            return
        end
        self:_syncProxyToClient(client)
        local test_opts = {
            proxy_url = clean_proxy,
            proxy_username = self.proxy_username ~= "" and self.proxy_username or nil,
            proxy_password = self.proxy_password ~= "" and self.proxy_password or nil,
            insecure_tls = self.insecure_tls == true,
        }
        client:testProxyConnection(norm_url, test_opts, function(a, b)
            self._busy = false
            if self._closed then
                return
            end
            local res
            if type(a) == "table" then
                res = a
            elseif type(b) == "table" then
                res = b
                if res.ok == nil and type(a) == "boolean" then
                    res.ok = a
                end
            else
                res = { ok = (a == true), error = (a ~= true and b ~= nil) and tostring(b) or nil }
            end
            local via_proxy = (res.via_proxy == true) or (res.route == "proxy")
            local route_label = via_proxy and _("代理路由") or _("直连")
            local elapsed_ms = math.max(0, math.floor(tonumber(res.elapsed_ms) or 0))
            local service = type(res.service) == "string" and res.service or nil
            local msg
            if res.ok == true then
                local fp = (service == "mangaalpha")
                    and _("服务指纹正常 (mangaalpha)")
                    or (service and (_("服务指纹：") .. service) or _("服务指纹已校验"))
                msg = string.format(_("连通测试成功（%s · %s · 耗时 %d ms）"), route_label, fp, elapsed_ms)
                self:_logSafe("INFO", "network proxy connectivity test succeeded")
            else
                local raw_err = res.error or res.reason or "proxy_test_failed"
                local safe_err = self:_redactProxyMessage(raw_err)
                msg = string.format(_("连通测试失败（%s · 耗时 %d ms）：%s"), route_label, elapsed_ms, safe_err)
                self:_logSafe("WARN", "network proxy connectivity test failed")
            end
            self:_setStatus(msg)
            if type(cb) == "function" then
                cb(res.ok == true, res, msg)
            end
        end)
    end

    self:_runWhenConnected(runTest)
    return true, nil
end

function SetupLoginView:_rebuildUI()
    self:_freeTransientWidgets()
    local scr = self:_getScreen()
    local surface, ink = UIUtil.resolvePalette(self._theme, scr)
    local metrics = self._theme.getScreenMetrics(scr)
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448
    local content_w = math.max(240, screen_w - 24)
    local ts = self.text_scale

    local Geom = H.safeRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ w = screen_w, h = screen_h }
    else
        self.dimen = { x = 0, y = 0, w = screen_w, h = screen_h }
    end

    local focus_rows = {}

    -- 1. Header bar with Exit (+ optional Switch to KOReader under direct-launch).
    local exit_btn = self._theme.MonoButton:new{
        text = _("退出"),
        text_scale = ts, screen = scr,
        callback = function()
            self:exitView()
        end,
    }
    local header_right = { exit_btn }
    local header_focus_row = { exit_btn }
    if self:_isDirectLaunch() then
        local switch_btn = self._theme.MonoButton:new{
            text = _("切换到 KOReader"),
            text_scale = ts, screen = scr,
            callback = function()
                self:exitView({ switch_to_koreader = true })
            end,
        }
        header_right = { switch_btn, exit_btn }
        header_focus_row = { switch_btn, exit_btn }
    end
    local header = self._theme.MonoHeader:new{
        title = _("MangaAlpha 登录配对"),
        right_widgets = header_right,
        right_buttons = header_right,
        right = header_right,
        width = content_w,
        text_scale = ts, screen = scr,
    }
    H.appendRow(focus_rows, header_focus_row)

    -- 2. Primary Entry: One-tap USB/MTP mangaalpha.txt scan.
    local scan_btn = self._theme.MonoButton:new{
        text = _("一键扫描 mangaalpha.txt（推荐免打字）"),
        width = content_w,
        border = self._theme.BORDER_THICK,
        text_scale = ts, screen = scr,
        callback = function()
            self:scanUsbAuth()
        end,
    }
    H.appendRow(focus_rows, { scan_btn })

    -- 3. Mode Switcher Chips: Password Login vs Manual API Key.
    local pwd_chip = self._theme.MonoChip:new{
        text = _("账号密码换签密钥"),
        selected = self.auth_mode == "password",
        active = self.auth_mode == "password",
        text_scale = ts, screen = scr,
        callback = function()
            self:_setAuthMode("password")
        end,
    }
    local key_chip = self._theme.MonoChip:new{
        text = _("手动输入 API Key"),
        selected = self.auth_mode == "apikey",
        active = self.auth_mode == "apikey",
        text_scale = ts, screen = scr,
        callback = function()
            self:_setAuthMode("apikey")
        end,
    }
    H.appendRow(focus_rows, { pwd_chip, key_chip })

    -- 4. Shared Server URL + insecure_tls toggle.
    local server_btn = self._theme.MonoButton:new{
        text = _("服务器地址：") .. (self.server_url ~= "" and self.server_url or _("点此输入 https://...")),
        width = content_w,
        text_scale = ts, screen = scr,
        callback = function()
            self:_openFieldEditor(
                _("输入服务器地址"),
                self.server_url,
                "https://nas.example.internal:8443",
                false,
                function(val)
                    self.server_url = val
                end
            )
        end,
    }
    H.appendRow(focus_rows, { server_btn })

    local tls_label = _("允许内网自签 HTTPS（insecure_tls）")
    local function handleTlsToggle(new_val)
        if type(new_val) == "boolean" then
            self.insecure_tls = new_val
        else
            self.insecure_tls = not self.insecure_tls
        end
        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.setDirty) == "function" then
            ui_mgr:setDirty(self, "ui")
        end
    end
    local tls_toggle = self._theme.MonoToggleRow:new{
        title = tls_label,
        text = tls_label,
        label = tls_label,
        checked = self.insecure_tls == true,
        value = self.insecure_tls == true,
        width = content_w,
        text_scale = ts, screen = scr,
        callback = handleTlsToggle,
        on_toggle = handleTlsToggle,
    }
    H.appendRow(focus_rows, { tls_toggle })

    local function makeSubtleDivider()
        if type(self._theme.MonoDivider) == "table" and type(self._theme.MonoDivider.new) == "function" then
            return self._theme.MonoDivider:new{ width = content_w, thickness = 1, subtle = true, screen = scr }
        end
        return nil
    end

    -- 5. Mode-specific credentials & submit buttons.
    local body_widgets = {
        header,
        scan_btn,
        self:_trackTransientWidget(H.buildTextLine(
            _("提示：可将含服务器地址与 fk115_ 密钥的 mangaalpha.txt 放入根目录，导入即焚。"),
            self._theme.scaleFont(14, ts), content_w, surface, ink
        )),
    }
    local div1 = makeSubtleDivider()
    if div1 then body_widgets[#body_widgets + 1] = div1 end
    body_widgets[#body_widgets + 1] = H.buildHorizontalGroup({ pwd_chip, key_chip })
    body_widgets[#body_widgets + 1] = server_btn
    body_widgets[#body_widgets + 1] = tls_toggle

    if self.auth_mode == "password" then
        local user_btn = self._theme.MonoButton:new{
            text = _("用户名：") .. (self.username ~= "" and self.username or _("点此输入")),
            width = content_w, text_scale = ts, screen = scr,
            callback = function()
                self:_openFieldEditor(_("输入用户名"), self.username, "admin", false, function(val) self.username = val end)
            end,
        }
        local pwd_btn = self._theme.MonoButton:new{
            text = _("密码：") .. (self.password ~= "" and H.maskSecret(self.password) or _("点此输入")),
            width = content_w, text_scale = ts, screen = scr,
            callback = function()
                self:_openFieldEditor(_("输入密码"), "", "", true, function(val) self.password = val end)
            end,
        }
        local login_btn = self._theme.MonoButton:new{
            text = self._busy and _("正在登录并签发密钥…") or _("登录并换签永久 API Key"),
            width = content_w, border = self._theme.BORDER_THICK, enabled = not self._busy, text_scale = ts, screen = scr,
            callback = function() self:submitPasswordLogin() end,
        }
        H.appendRow(focus_rows, { user_btn })
        H.appendRow(focus_rows, { pwd_btn })
        H.appendRow(focus_rows, { login_btn })
        body_widgets[#body_widgets + 1] = user_btn
        body_widgets[#body_widgets + 1] = pwd_btn
        body_widgets[#body_widgets + 1] = login_btn
    else
        local key_btn = self._theme.MonoButton:new{
            text = _("API Key：") .. H.maskSecret(self.api_key),
            width = content_w, text_scale = ts, screen = scr,
            callback = function()
                self:_openFieldEditor(_("输入 API Key"), self.api_key, "fk115_...", false, function(val) self.api_key = val end)
            end,
        }
        local verify_btn = self._theme.MonoButton:new{
            text = self._busy and _("正在校验 API Key…") or _("校验 API Key 并进入书架"),
            width = content_w, border = self._theme.BORDER_THICK, enabled = not self._busy, text_scale = ts, screen = scr,
            callback = function() self:submitApiKeyLogin() end,
        }
        H.appendRow(focus_rows, { key_btn })
        H.appendRow(focus_rows, { verify_btn })
        body_widgets[#body_widgets + 1] = key_btn
        body_widgets[#body_widgets + 1] = verify_btn
    end

    -- 6. Compact bottom network proxy entry button (separated by subtle 1px rule).
    local div2 = makeSubtleDivider()
    if div2 then body_widgets[#body_widgets + 1] = div2 end
    local proxy_btn = self._theme.MonoButton:new{
        text = self:getProxyButtonText(), width = content_w, border = self._theme.BORDER_THIN, text_scale = ts, screen = scr,
        callback = function() self:openProxyConfigDialog() end,
    }
    self._proxy_button = proxy_btn
    H.appendRow(focus_rows, { proxy_btn })
    body_widgets[#body_widgets + 1] = proxy_btn

    -- 7. Status message footer.
    body_widgets[#body_widgets + 1] = self:_trackTransientWidget(H.buildTextLine(
        self.status_message, self._theme.scaleFont(15, ts), content_w, surface, ink
    ))

    self._body_widgets = body_widgets
    self._focus_layout = focus_rows
    self.layout = focus_rows
    self:_clampFocusSelection()
    self[1] = H.wrapFullScreen(H.buildVerticalGroup(body_widgets), screen_w, screen_h, surface)
end

function SetupLoginView:paintTo(bb, x, y)
    local rx = math.floor(tonumber(x) or 0)
    local ry = math.floor(tonumber(y) or 0)
    if type(self[1]) == "table" and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, rx, ry)
        return
    end
    if type(bb) == "nil" or bb == false then
        return
    end
    local scr = self:_getScreen()
    local surface, ink = UIUtil.resolvePalette(self._theme, scr)
    local metrics = self._theme.getScreenMetrics(scr)
    local screen_w = metrics.width or metrics.w or 1072
    local screen_h = metrics.height or metrics.h or 1448
    if type(self._theme.paintRect) == "function" then
        self._theme.paintRect(bb, rx, ry, screen_w, screen_h, surface)
    end
    local widgets = self._body_widgets
    if type(widgets) ~= "table" then
        return
    end
    local cur_y = ry + 12
    for i = 1, #widgets do
        local w = widgets[i]
        if type(w) == "table" then
            if type(w.paintTo) == "function" then
                w:paintTo(bb, rx + 12, cur_y)
                local sz = type(w.getSize) == "function" and w:getSize() or { h = 44 }
                cur_y = cur_y + (sz.h or 44) + 6
            elseif w._widget_kind == "TextLine" and type(self._theme.paintText) == "function" then
                local pt = self._theme.scaleFont(15, self.text_scale)
                local lh = math.max(24, math.ceil(pt * 1.5))
                self._theme.paintText(bb, rx + 12, cur_y, math.max(1, screen_w - 24), lh, w.text or "", pt, {
                    fg = ink, bg = surface, align = "left",
                })
                cur_y = cur_y + lh + 6
            end
        end
    end
end

function SetupLoginView:getFocusLayout()
    local rows = {}
    if type(self._focus_layout) == "table" then
        for i = 1, #self._focus_layout do
            H.appendRow(rows, self._focus_layout[i])
        end
    end
    return rows
end

-- ============================================================================
-- Public Pairing / Auth Operations
-- ============================================================================

function SetupLoginView:scanUsbAuth(extra_opts)
    local usb_auth = self._usb_auth
    if not usb_auth or type(usb_auth.scanAndImport) ~= "function" then
        local msg = _("USB 配对模块不可用。")
        self:_setStatus(msg)
        return { imported = false, error = "usb_auth_unavailable" }, msg
    end

    local scan_opts = {
        plugin_dir = self.plugin_dir,
    }
    if self._storage ~= nil then
        scan_opts.storage = self._storage
    end
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do
            if scan_opts[k] == nil then
                scan_opts[k] = v
            end
        end
    end
    if type(extra_opts) == "table" then
        for k, v in pairs(extra_opts) do
            scan_opts[k] = v
        end
    end

    local res = usb_auth.scanAndImport(scan_opts)
    if type(res) == "table" and res.imported == true and type(res.auth) == "table" then
        self:_invalidateDiagSecretsCache()
        local client = self:_getApiClient()
        if client and type(client.applyAuthConfig) == "function" then
            client:applyAuthConfig(res.auth)
        end
        self.server_url = res.auth.server_url or self.server_url
        self.insecure_tls = res.auth.insecure_tls == true
        self.password = ""
        self.api_key = ""
        local ok_msg = res.removed
            and _("已导入 mangaalpha.txt 并自动销毁明文，正在进入书架…")
            or _("已导入 mangaalpha.txt（请手动删除明文文件），正在进入书架…")
        self:_logSafe("INFO", "usb auth pairing imported")
        self:_setStatus(ok_msg)
        if type(self.on_authenticated) == "function" then
            self.on_authenticated(res.auth)
        end
        return res, ok_msg
    end

    local err_code = type(res) == "table" and res.error or nil
    local err_msg = H.formatUsbAuthError(err_code)
    self:_logSafe("WARN", "usb auth pairing scan failed: " .. tostring(err_code or "not_found"))
    self:_setStatus(err_msg)
    return res or { imported = false, error = err_code }, err_msg
end

function SetupLoginView:submitPasswordLogin(server_url, username, password, insecure_tls, cb)
    if type(insecure_tls) == "function" and cb == nil then
        cb = insecure_tls
        insecure_tls = nil
    end
    local raw_url = server_url ~= nil and server_url or self.server_url
    local raw_user = username ~= nil and username or self.username
    local raw_pwd = password ~= nil and password or self.password
    local use_insecure = (insecure_tls ~= nil) and (insecure_tls == true) or (self.insecure_tls == true)

    self.server_url = H.trim(raw_url)
    self.username = H.trim(raw_user)
    self.insecure_tls = use_insecure

    local norm_url, url_err = H.normalizeServerUrl(raw_url)
    if not norm_url then
        self.password = ""
        local msg = _("服务器地址无效，请输入以 http:// 或 https:// 开头的完整地址。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, url_err or "invalid_server_url")
        end
        return false, url_err
    end

    local uname = H.trim(raw_user)
    if uname == "" then
        self.password = ""
        local msg = _("请输入用户名。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, "missing_username")
        end
        return false, "missing_username"
    end

    if type(raw_pwd) ~= "string" or raw_pwd == "" then
        self.password = ""
        local msg = _("请输入密码。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, "missing_password")
        end
        return false, "missing_password"
    end

    local client = self:_getApiClient()
    if not client or type(client.loginWithPasswordAndMintKey) ~= "function" then
        self.password = ""
        local msg = _("网络客户端未初始化。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false, "api_client_unavailable"
    end

    -- Clear plaintext password from view state immediately; hold only in transient local upvalue.
    local transient_pwd = raw_pwd
    self.password = ""
    self.server_url = norm_url
    self._busy = true
    self:_setStatus(_("正在连接网络并登录换签永久 API Key…"))

    local function runLogin()
        if self._closed then
            transient_pwd = nil
            return
        end
        if type(client.setServerUrl) == "function" then
            client:setServerUrl(norm_url)
        end
        if type(client.setInsecureTls) == "function" then
            client:setInsecureTls(use_insecure)
        end
        self:_syncProxyToClient(client)

        local pwd_to_send = transient_pwd
        transient_pwd = nil
        client:loginWithPasswordAndMintKey(uname, pwd_to_send, self:_resolveDeviceLabel(), function(ok, data, meta)
            self._busy = false
            self.password = ""
            if self._closed then
                return
            end
            if not ok or type(data) ~= "table" or type(data.api_key) ~= "string" or data.api_key == "" then
                local err_text = (not ok and tostring(data or "login_failed")) or "missing_minted_api_key"
                self:_logSafe("WARN", "password login failed")
                self:_setStatus(_("账号密码登录失败：") .. err_text)
                if type(cb) == "function" then
                    cb(false, err_text, meta)
                end
                return
            end

            local verified_user = (type(data.username) == "string" and data.username ~= "") and data.username or uname
            local auth = {
                server_url = norm_url,
                api_key = data.api_key,
                username = verified_user,
                insecure_tls = use_insecure,
                proxy_mode = self.proxy_mode,
                proxy_url = self.proxy_url,
                proxy_username = self.proxy_username,
                proxy_password = self.proxy_password,
            }
            -- Persist minted API key atomically via Storage.saveAuth.
            if self._storage and type(self._storage.saveAuth) == "function" then
                local saved, save_err = self._storage.saveAuth(auth, self.storage_opts)
                if not saved then
                    self:_logSafe("WARN", "saveAuth failed after password login")
                    self:_setStatus(_("密钥落盘失败：") .. tostring(save_err or "save_auth_failed"))
                    if type(cb) == "function" then
                        cb(false, save_err or "save_auth_failed", meta)
                    end
                    return
                end
            end

            self:_invalidateDiagSecretsCache()
            if type(client.applyAuthConfig) == "function" then
                client:applyAuthConfig(auth)
            end
            self.password = ""
            self:_logSafe("INFO", "password login minted permanent api key")
            self:_setStatus(_("登录成功，已签发永久 API Key，正在进入书架…"))
            if type(cb) == "function" then
                cb(true, auth, meta)
            end
            if type(self.on_authenticated) == "function" then
                self.on_authenticated(auth)
            end
        end)
    end

    self:_runWhenConnected(runLogin)
    return true, nil
end

function SetupLoginView:submitApiKeyLogin(server_url, api_key, insecure_tls, cb)
    if type(insecure_tls) == "function" and cb == nil then
        cb = insecure_tls
        insecure_tls = nil
    end
    local raw_url = server_url ~= nil and server_url or self.server_url
    local raw_key = api_key ~= nil and api_key or self.api_key
    local use_insecure = (insecure_tls ~= nil) and (insecure_tls == true) or (self.insecure_tls == true)

    self.server_url = H.trim(raw_url)
    self.insecure_tls = use_insecure

    local norm_url, url_err = H.normalizeServerUrl(raw_url)
    if not norm_url then
        local msg = _("服务器地址无效，请输入以 http:// 或 https:// 开头的完整地址。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, url_err or "invalid_server_url")
        end
        return false, url_err
    end

    local clean_key = H.trim(raw_key)
    if not clean_key:match("^fk115_%S+$") then
        local msg = _("API Key 格式无效，须以 fk115_ 开头。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, "invalid_api_key")
        end
        return false, "invalid_api_key"
    end

    local client = self:_getApiClient()
    if not client or type(client.checkAuthStatus) ~= "function" then
        local msg = _("网络客户端未初始化。")
        self:_setStatus(msg)
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false, "api_client_unavailable"
    end

    self.server_url = norm_url
    self.api_key = clean_key
    self._busy = true
    self:_setStatus(_("正在连接网络并校验 API Key…"))

    local function runCheck()
        if self._closed then
            return
        end
        if type(client.setServerUrl) == "function" then
            client:setServerUrl(norm_url)
        end
        if type(client.setApiKey) == "function" then
            client:setApiKey(clean_key)
        end
        if type(client.setInsecureTls) == "function" then
            client:setInsecureTls(use_insecure)
        end
        self:_syncProxyToClient(client)

        client:checkAuthStatus(function(ok, status_data, meta)
            self._busy = false
            if self._closed then
                return
            end
            if not ok then
                local err_text = tostring(status_data or "auth_check_failed")
                self:_logSafe("WARN", "api key check request failed")
                self:_setStatus(_("API Key 校验失败：") .. err_text)
                if type(cb) == "function" then
                    cb(false, err_text, meta)
                end
                return
            end
            if type(status_data) ~= "table" or status_data.authenticated ~= true then
                self:_logSafe("WARN", "api key rejected as unauthenticated")
                self:_setStatus(_("API Key 校验未通过，请确认密钥有效且未吊销。"))
                if type(cb) == "function" then
                    cb(false, "unauthenticated", meta)
                end
                return
            end

            local verified_user = (type(status_data.username) == "string" and status_data.username ~= "")
                and status_data.username or nil
            local auth = {
                server_url = norm_url,
                api_key = clean_key,
                username = verified_user,
                insecure_tls = use_insecure,
                proxy_mode = self.proxy_mode,
                proxy_url = self.proxy_url,
                proxy_username = self.proxy_username,
                proxy_password = self.proxy_password,
            }
            -- Persist verified API key atomically via Storage.saveAuth.
            if self._storage and type(self._storage.saveAuth) == "function" then
                local saved, save_err = self._storage.saveAuth(auth, self.storage_opts)
                if not saved then
                    self:_logSafe("WARN", "saveAuth failed after api key verification")
                    self:_setStatus(_("凭据保存失败：") .. tostring(save_err or "save_auth_failed"))
                    if type(cb) == "function" then
                        cb(false, save_err or "save_auth_failed", meta)
                    end
                    return
                end
            end

            self:_invalidateDiagSecretsCache()
            if type(client.applyAuthConfig) == "function" then
                client:applyAuthConfig(auth)
            end
            self.api_key = ""
            self.password = ""
            self:_logSafe("INFO", "manual api key verified and persisted")
            self:_setStatus(_("API Key 校验通过，正在进入书架…"))
            if type(cb) == "function" then
                cb(true, auth, meta)
            end
            if type(self.on_authenticated) == "function" then
                self.on_authenticated(auth)
            end
        end)
    end

    self:_runWhenConnected(runCheck)
    return true, nil
end

function SetupLoginView:exitView(exit_opts)
    self.password = ""
    self.api_key = ""
    self.proxy_password = ""
    local resolved_opts = {}
    if type(exit_opts) == "table" then
        for k, v in pairs(exit_opts) do
            resolved_opts[k] = v
        end
    end
    if resolved_opts.exit_to_native == nil then
        resolved_opts.exit_to_native = self:_readExitToNativePref()
    end
    if type(self.on_exit) == "function" then
        return self.on_exit(resolved_opts)
    end
    self._closed = true
    self:_freeTransientWidgets()
    local ui_mgr = self:_getUIManager()
    if ui_mgr and type(ui_mgr.close) == "function" then
        ui_mgr:close(self)
    end
    local action = "return_fm"
    if self._launcher and type(self._launcher.resolveExitAction) == "function" then
        action = self._launcher.resolveExitAction(resolved_opts)
    end
    if action == "quit_host" and ui_mgr and type(ui_mgr.quit) == "function" then
        ui_mgr:quit(0)
    end
    return action
end

function SetupLoginView:onCloseWidget()
    self._closed = true
    self.password = ""
    self.api_key = ""
    self.proxy_password = ""
    self:_freeTransientWidgets()
end

return SetupLoginView
