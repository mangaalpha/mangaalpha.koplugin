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

local _ = H.safeRequire("gettext")
if type(_) ~= "function" then
    _ = function(s)
        return s
    end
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

function H.buildTextLine(text, font_size, max_width)
    local TextWidget = H.safeRequire("ui/widget/textwidget")
    local Font = H.safeRequire("ui/font")
    if TextWidget and type(TextWidget.new) == "function" and Font and type(Font.getFace) == "function" then
        return TextWidget:new{
            text = tostring(text or ""),
            face = Font:getFace("cfont", font_size or 16),
            max_width = max_width,
        }
    end
    return { _widget_kind = "TextLine", text = tostring(text or "") }
end

function H.buildVerticalGroup(items)
    local VerticalGroup = H.safeRequire("ui/widget/verticalgroup")
    if VerticalGroup and type(VerticalGroup.new) == "function" then
        local cfg = { align = "left" }
        for i = 1, #items do
            cfg[i] = items[i]
        end
        return VerticalGroup:new(cfg)
    end
    return { _widget_kind = "VerticalGroup", children = items }
end

function H.buildHorizontalGroup(items)
    local HorizontalGroup = H.safeRequire("ui/widget/horizontalgroup")
    if HorizontalGroup and type(HorizontalGroup.new) == "function" then
        local cfg = { align = "center" }
        for i = 1, #items do
            cfg[i] = items[i]
        end
        return HorizontalGroup:new(cfg)
    end
    return { _widget_kind = "HorizontalGroup", children = items }
end

function H.wrapFullScreen(inner, width, height)
    local FrameContainer = H.safeRequire("ui/widget/container/framecontainer")
    local Blitbuffer = H.safeRequire("ffi/blitbuffer")
    if FrameContainer and type(FrameContainer.new) == "function" then
        return FrameContainer:new{
            width = width,
            height = height,
            padding = 12,
            margin = 0,
            bordersize = 0,
            radius = 0,
            background = Blitbuffer and Blitbuffer.COLOR_WHITE or nil,
            inner,
        }
    end
    return { _widget_kind = "RootFrame", width = width, height = height, child = inner }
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
    self.text_scale = self._theme.clampTextScale(self.text_scale or 1.0)
    self.status_message = self.status_message or _("请选择配对方式连接到 MangaAlpha 服务端。")

    -- Pre-fill existing server_url and insecure_tls when switching servers.
    if self.server_url == "" and self._storage and type(self._storage.loadConfig) == "function" then
        local ok_cfg, cfg = pcall(self._storage.loadConfig, self.storage_opts)
        if ok_cfg and type(cfg) == "table" and type(cfg.auth) == "table" then
            if type(cfg.auth.server_url) == "string" and cfg.auth.server_url ~= "" then
                self.server_url = cfg.auth.server_url
            end
            if self.insecure_tls == false and cfg.auth.insecure_tls == true then
                self.insecure_tls = true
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
    if self.screen ~= nil then
        return self.screen or nil
    end
    local dev = self:_getDevice()
    if type(dev) == "table" and type(dev.screen) == "table" then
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
            storage = self._storage,
            storage_opts = self.storage_opts,
            diag_logger = self._diag,
        })
        return self.api_client
    end
    return nil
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
    if type(self.device_id) == "string" and self.device_id ~= "" then
        return self.device_id
    end
    if self.api_client and type(self.api_client.device_id) == "string" and self.api_client.device_id ~= "" then
        return self.api_client.device_id
    end
    if type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, sid = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(sid) == "string" and sid ~= "" then
            return sid
        end
    end
    if type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        return DEVICE_ID
    end
    local dev = self:_getDevice()
    if type(dev) == "table" and type(dev.model) == "string" and dev.model ~= "" then
        return dev.model
    end
    return "default-device"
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

function SetupLoginView:_openFieldEditor(title, initial_val, hint, is_password, on_save)
    self._modal.showTextInputDialog({
        title = title,
        input = initial_val or "",
        value = initial_val or "",
        text = initial_val or "",
        input_hint = hint or "",
        hint = hint or "",
        text_type = is_password and "password" or nil,
        is_password = is_password == true,
        on_confirm = function(val)
            if self._closed then
                return
            end
            on_save(H.trim(val))
            self:_rebuildUI()
            local ui_mgr = self:_getUIManager()
            if ui_mgr and type(ui_mgr.setDirty) == "function" then
                ui_mgr:setDirty(self, "ui")
            end
        end,
    })
end

function SetupLoginView:_rebuildUI()
    self:_freeTransientWidgets()
    local metrics = self._theme.getScreenMetrics(self:_getScreen())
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
        text_scale = ts,
        callback = function()
            self:exitView()
        end,
    }
    local header_right = { exit_btn }
    local header_focus_row = { exit_btn }
    if self:_isDirectLaunch() then
        local switch_btn = self._theme.MonoButton:new{
            text = _("切换到 KOReader"),
            text_scale = ts,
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
        text_scale = ts,
    }
    H.appendRow(focus_rows, header_focus_row)

    -- 2. Primary Entry: One-tap USB/MTP mangaalpha.txt scan.
    local scan_btn = self._theme.MonoButton:new{
        text = _("一键扫描 mangaalpha.txt（推荐免打字）"),
        width = content_w,
        border = self._theme.BORDER_THICK,
        text_scale = ts,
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
        text_scale = ts,
        callback = function()
            self:_setAuthMode("password")
        end,
    }
    local key_chip = self._theme.MonoChip:new{
        text = _("手动输入 API Key"),
        selected = self.auth_mode == "apikey",
        active = self.auth_mode == "apikey",
        text_scale = ts,
        callback = function()
            self:_setAuthMode("apikey")
        end,
    }
    H.appendRow(focus_rows, { pwd_chip, key_chip })

    -- 4. Shared Server URL + insecure_tls toggle.
    local server_btn = self._theme.MonoButton:new{
        text = _("服务器地址：") .. (self.server_url ~= "" and self.server_url or _("点此输入 https://...")),
        width = content_w,
        text_scale = ts,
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
        text_scale = ts,
        callback = handleTlsToggle,
        on_toggle = handleTlsToggle,
    }
    H.appendRow(focus_rows, { tls_toggle })

    -- 5. Mode-specific credentials & submit buttons.
    local body_widgets = {
        header,
        scan_btn,
        self:_trackTransientWidget(H.buildTextLine(
            _("提示：可将含服务器地址与 fk115_ 密钥的 mangaalpha.txt 放入根目录，导入即焚。"),
            self._theme.scaleFont(14, ts),
            content_w
        )),
        H.buildHorizontalGroup({ pwd_chip, key_chip }),
        server_btn,
        tls_toggle,
    }

    if self.auth_mode == "password" then
        local user_btn = self._theme.MonoButton:new{
            text = _("用户名：") .. (self.username ~= "" and self.username or _("点此输入")),
            width = content_w,
            text_scale = ts,
            callback = function()
                self:_openFieldEditor(_("输入用户名"), self.username, "admin", false, function(val)
                    self.username = val
                end)
            end,
        }
        local pwd_btn = self._theme.MonoButton:new{
            text = _("密码：") .. (self.password ~= "" and H.maskSecret(self.password) or _("点此输入")),
            width = content_w,
            text_scale = ts,
            callback = function()
                self:_openFieldEditor(_("输入密码"), "", "", true, function(val)
                    self.password = val
                end)
            end,
        }
        local login_btn = self._theme.MonoButton:new{
            text = self._busy and _("正在登录并签发密钥…") or _("登录并换签永久 API Key"),
            width = content_w,
            border = self._theme.BORDER_THICK,
            enabled = not self._busy,
            text_scale = ts,
            callback = function()
                self:submitPasswordLogin()
            end,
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
            width = content_w,
            text_scale = ts,
            callback = function()
                self:_openFieldEditor(_("输入 API Key"), self.api_key, "fk115_...", false, function(val)
                    self.api_key = val
                end)
            end,
        }
        local verify_btn = self._theme.MonoButton:new{
            text = self._busy and _("正在校验 API Key…") or _("校验 API Key 并进入书架"),
            width = content_w,
            border = self._theme.BORDER_THICK,
            enabled = not self._busy,
            text_scale = ts,
            callback = function()
                self:submitApiKeyLogin()
            end,
        }
        H.appendRow(focus_rows, { key_btn })
        H.appendRow(focus_rows, { verify_btn })
        body_widgets[#body_widgets + 1] = key_btn
        body_widgets[#body_widgets + 1] = verify_btn
    end

    -- 6. Status message footer.
    body_widgets[#body_widgets + 1] = self:_trackTransientWidget(H.buildTextLine(
        self.status_message,
        self._theme.scaleFont(15, ts),
        content_w
    ))

    self._focus_layout = focus_rows
    self.layout = focus_rows
    self:_clampFocusSelection()
    self[1] = H.wrapFullScreen(H.buildVerticalGroup(body_widgets), screen_w, screen_h)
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

            local auth = {
                server_url = norm_url,
                api_key = data.api_key,
                insecure_tls = use_insecure,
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

    -- Strictly wake network via HttpWorker.runWhenConnected (never runWhenOnline).
    if self._http_worker and type(self._http_worker.runWhenConnected) == "function" then
        self._http_worker.runWhenConnected(runLogin, { _network_mgr = self.network_mgr })
    else
        local net_mgr = self.network_mgr or H.safeRequire("ui/network/manager")
        if net_mgr and type(net_mgr.runWhenConnected) == "function" then
            net_mgr:runWhenConnected(runLogin)
        else
            runLogin()
        end
    end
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

            local auth = {
                server_url = norm_url,
                api_key = clean_key,
                insecure_tls = use_insecure,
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

    -- Strictly wake network via HttpWorker.runWhenConnected (never runWhenOnline).
    if self._http_worker and type(self._http_worker.runWhenConnected) == "function" then
        self._http_worker.runWhenConnected(runCheck, { _network_mgr = self.network_mgr })
    else
        local net_mgr = self.network_mgr or H.safeRequire("ui/network/manager")
        if net_mgr and type(net_mgr.runWhenConnected) == "function" then
            net_mgr:runWhenConnected(runCheck)
        else
            runCheck()
        end
    end
    return true, nil
end

function SetupLoginView:exitView(exit_opts)
    self.password = ""
    self.api_key = ""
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
    self:_freeTransientWidgets()
end

return SetupLoginView
