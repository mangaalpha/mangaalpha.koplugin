--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Utilities, headless fallbacks, root tree builder, and 3-section block builders
(account / display / plugin) for `ui/settings_view.lua`:
- UI text credential redaction & safe server URL rendering (never plaintext api_key);
- Byte formatting & recursive directory usage measurement (prefers `libs/libkoreader-lfs`);
- Headless fallback widgets & theme/modal resolvers;
- Account, Display, and Plugin page block constructors.
--]]--

-- INVARIANT(§1.4, §1.5, §1.6)

local Util = {}
local Fallback = {}

function Util.tryRequire(name)
    local ok, mod = pcall(require, name)
    if ok and type(mod) ~= "nil" then
        return mod
    end
    if type(name) == "string" and name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, name:gsub("/", "."))
        if ok_dot and type(mod_dot) ~= "nil" then
            return mod_dot
        end
    end
    return nil
end

local I18n = Util.tryRequire("ui.i18n") or Util.tryRequire("ui/i18n")
local _ = (type(I18n) == "table" and type(I18n.t) == "function") and I18n.t or function(s)
    return s
end

function Util.resolveLfs()
    local loaded_ko = package.loaded["libs/libkoreader-lfs"]
    if type(loaded_ko) == "table" then
        return loaded_ko
    end
    local ok_ko, ko_lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_ko and type(ko_lfs) == "table" then
        return ko_lfs
    end
    local ok_std, std_lfs = pcall(require, "lfs")
    if ok_std and type(std_lfs) == "table" then
        return std_lfs
    end
    return nil
end

local function resolveFocusManagerBase()
    local base = Util.tryRequire("ui/widget/focusmanager")
    if type(base) == "table" and type(base.extend) == "function" then
        return base
    end

    local FocusManagerBase = {}
    FocusManagerBase.__index = FocusManagerBase

    function FocusManagerBase:extend(subclass)
        subclass = type(subclass) == "table" and subclass or {}
        subclass.__index = subclass
        setmetatable(subclass, { __index = self })
        return subclass
    end

    function FocusManagerBase:_init()
        self._ordered_touch_zones = self._ordered_touch_zones or {}
        self._zones = self._zones or {}
        self.ges_events = self.ges_events or {}
        self.key_events = self.key_events or {}
    end

    function FocusManagerBase:new(o)
        o = type(o) == "table" and o or {}
        setmetatable(o, self)
        if type(o._init) == "function" then
            o:_init()
        end
        if type(o.init) == "function" then
            o:init()
        end
        return o
    end

    function FocusManagerBase:init()
        self.layout = self.layout or {}
    end

    function FocusManagerBase:getSize()
        return self.dimen or { x = 0, y = 0, w = 1072, h = 1448 }
    end

    function FocusManagerBase:paintTo(_bb, _x, _y)
        return
    end

    function FocusManagerBase:onCloseWidget()
        return
    end

    return FocusManagerBase
end

-- ============================================================================
-- Utilities (sanitization, byte formatting, recursive directory usage, focus rows)
-- ============================================================================

function Util.replaceLiteral(text, needle, replacement)
    if type(text) ~= "string" or type(needle) ~= "string" or needle == "" then
        return text
    end
    local out = {}
    local pos = 1
    while true do
        local s, e = text:find(needle, pos, true)
        if not s then
            out[#out + 1] = text:sub(pos)
            break
        end
        out[#out + 1] = text:sub(pos, s - 1)
        out[#out + 1] = replacement
        pos = e + 1
    end
    return table.concat(out)
end

-- Strip credentials/API keys/private paths before rendering any UI string.
function Util.formatSafeServerUrl(raw_url)
    if type(raw_url) ~= "string" or raw_url == "" then
        return _("未配置")
    end
    local trimmed = raw_url:match("^%s*(.-)%s*$")
    if trimmed == "" then
        return _("未配置")
    end
    -- Strip accidental embedded userinfo (scheme://user:pass@host -> scheme://host).
    local safe = trimmed:gsub("^([A-Za-z][A-Za-z0-9%+%.%-]*://)[^/%?#%s]+@", "%1")
    -- Strip query string in case a secret query parameter was pasted.
    safe = safe:gsub("%?.*$", "")
    return safe
end

function Util.sanitizeUiText(raw, diag, auth)
    local text = tostring(raw or "")
    if type(auth) == "table" and type(auth.api_key) == "string" and auth.api_key ~= "" then
        text = Util.replaceLiteral(text, auth.api_key, "[REDACTED]")
    end
    text = text:gsub("fk115_[A-Za-z0-9_%-]+", "fk115_[REDACTED]")
    local ProxyTunnel = Util.tryRequire("net/proxy_tunnel")
    if type(ProxyTunnel) == "table" and type(ProxyTunnel.redactProxyText) == "function" then
        local ok_p, scrubbed = pcall(ProxyTunnel.redactProxyText, text, auth)
        if ok_p and type(scrubbed) == "string" then
            text = scrubbed
        end
    end
    if diag and type(diag.redact) == "function" then
        local ok, redacted = pcall(diag.redact, diag, text, auth)
        if ok and type(redacted) == "string" then
            text = redacted
        end
    end
    return text
end

-- Render a masked proxy endpoint summary (never leaks host, IP, username, or password).
function Util.formatMaskedProxyEndpoint(auth)
    local a = type(auth) == "table" and auth or {}
    local raw_url = type(a.proxy_url) == "string" and a.proxy_url:match("^%s*(.-)%s*$") or ""
    local standalone_pwd = type(a.proxy_password) == "string" and a.proxy_password ~= ""
    if raw_url == "" then
        if standalone_pwd then
            return _("未设置 · 密码：已设置")
        end
        return _("未设置")
    end
    local ProxyTunnel = Util.tryRequire("net/proxy_tunnel")
    local parsed = nil
    if type(ProxyTunnel) == "table" and type(ProxyTunnel.parseConfig) == "function" then
        local ok_p, res = pcall(ProxyTunnel.parseConfig, a)
        if ok_p and type(res) == "table" then
            parsed = res
        end
    end
    local has_pwd = standalone_pwd or (parsed ~= nil and type(parsed.password) == "string" and parsed.password ~= "")
    local pwd_label = has_pwd and _("已设置") or _("未设置")
    if parsed and type(parsed.scheme) == "string" and type(parsed.port) == "number" then
        return string.format(_("%s://***:%d · 密码：%s"), parsed.scheme, parsed.port, pwd_label)
    end
    local scheme = raw_url:match("^([A-Za-z][A-Za-z0-9+.-]*)://")
    if scheme then
        return string.format(_("%s://*** · 密码：%s"), string.lower(scheme), pwd_label)
    end
    return string.format(_("*** · 密码：%s"), pwd_label)
end

function Util.formatBytes(bytes)
    local n = tonumber(bytes) or 0
    if n < 0 then
        n = 0
    end
    if n < 1024 then
        return string.format("%d B", math.floor(n))
    elseif n < 1024 * 1024 then
        return string.format("%.1f KB", n / 1024)
    elseif n < 1024 * 1024 * 1024 then
        return string.format("%.2f MB", n / (1024 * 1024))
    end
    return string.format("%.2f GB", n / (1024 * 1024 * 1024))
end

function Util.measureDir(dir_path)
    local total_bytes = 0
    local total_files = 0
    local lfs = Util.resolveLfs()
    if not lfs or type(dir_path) ~= "string" or dir_path == "" then
        return 0, 0
    end
    local stat_fn = lfs.symlinkattributes or lfs.attributes
    local root_attr = stat_fn(dir_path)
    if not root_attr or root_attr.mode ~= "directory" then
        return 0, 0
    end

    local function walk(cur_dir)
        for entry in lfs.dir(cur_dir) do
            if entry ~= "." and entry ~= ".." then
                local child = cur_dir .. "/" .. entry
                local attr = stat_fn(child)
                if attr then
                    if attr.mode == "directory" then
                        walk(child)
                    elseif attr.mode == "file" then
                        total_bytes = total_bytes + (tonumber(attr.size) or 0)
                        total_files = total_files + 1
                    end
                end
            end
        end
    end

    pcall(walk, dir_path)
    return total_bytes, total_files
end

function Util.appendNonEmptyRows(dst, rows)
    if type(rows) ~= "table" then
        return
    end
    for i = 1, #rows do
        local row = rows[i]
        if type(row) == "table" then
            local clean = {}
            for j = 1, #row do
                if row[j] ~= nil then
                    clean[#clean + 1] = row[j]
                end
            end
            if #clean > 0 then
                dst[#dst + 1] = clean
            end
        end
    end
end

function Util.copyTable(src)
    local out = {}
    if type(src) == "table" then
        for k, v in pairs(src) do
            out[k] = v
        end
    end
    return out
end

function Util.isApproxEqual(a, b)
    if type(a) ~= "number" or type(b) ~= "number" then
        return a == b
    end
    return math.abs(a - b) < 1e-4
end

-- ============================================================================
-- Lightweight Fallbacks for Parallel Track-1 UI Primitives (ui/theme, modal_sheet)
-- ============================================================================

function Fallback.clampTextScale(s)
    local n = tonumber(s) or 1.0
    if n < 0.85 then
        return 0.85
    end
    if n > 1.50 then
        return 1.50
    end
    return n
end

function Fallback.scaleFont(pt, s)
    return math.max(8, math.floor((tonumber(pt) or 16) * Fallback.clampTextScale(s) + 0.5))
end

function Fallback.getScreenMetrics(screen)
    local w, h, dpi = 1072, 1448, 300
    if type(screen) == "table" then
        if type(screen.getWidth) == "function" then
            w = tonumber(screen:getWidth()) or w
        end
        if type(screen.getHeight) == "function" then
            h = tonumber(screen:getHeight()) or h
        end
        if type(screen.getDPI) == "function" then
            dpi = tonumber(screen:getDPI()) or dpi
        end
    end
    if dpi <= 0 then
        dpi = 300
    end
    return {
        w = w,
        h = h,
        dpi = dpi,
        is_landscape = w > h,
        inch_w = w / dpi,
        inch_h = h / dpi,
    }
end

local function makeSimpleWidgetClass(kind)
    local cls = { _kind = kind }
    cls.__index = cls
    function cls:new(o)
        o = type(o) == "table" and o or {}
        o._kind = kind
        return setmetatable(o, self)
    end
    function cls:getSize()
        return { w = self.width or 140, h = self.height or 48 }
    end
    function cls:paintTo()
        return
    end
    function cls:tap()
        if self.enabled == false then
            return false
        end
        if kind == "MonoToggleRow" then
            local next_val = not (self.checked == true or self.value == true)
            self.checked = next_val
            self.value = next_val
            if type(self.callback) == "function" then
                self.callback(next_val)
                return true
            end
            return false
        end
        if type(self.callback) == "function" then
            self.callback()
            return true
        end
        return false
    end
    return cls
end

Fallback.MonoButton = makeSimpleWidgetClass("MonoButton")
Fallback.MonoChip = makeSimpleWidgetClass("MonoChip")
Fallback.MonoToggleRow = makeSimpleWidgetClass("MonoToggleRow")
Fallback.MonoHeader = makeSimpleWidgetClass("MonoHeader")
Fallback.MonoDialog = makeSimpleWidgetClass("MonoDialog")

function Fallback.showConfirm(opts)
    return Fallback.MonoDialog:new{
        _dialog_type = "confirm",
        title = opts and opts.title or "",
        text = opts and (opts.text or opts.message) or "",
        confirm_text = opts and opts.confirm_text or _("确认"),
        cancel_text = opts and opts.cancel_text or _("取消"),
        on_confirm = opts and opts.on_confirm,
        on_cancel = opts and opts.on_cancel,
    }
end

function Fallback.showChoiceDialog(opts)
    return Fallback.MonoDialog:new{
        _dialog_type = "choice",
        title = opts and opts.title or "",
        items = opts and (opts.items or opts.choices) or {},
        on_select = opts and opts.on_select,
        on_cancel = opts and opts.on_cancel,
    }
end

function Fallback.showJumpPageDialog(opts)
    return Fallback.MonoDialog:new{
        _dialog_type = "jump_page",
        current_page = opts and (opts.current_page or opts.page) or 1,
        total_pages = opts and opts.total_pages or 1,
        on_jump = opts and (opts.on_jump or opts.on_confirm),
    }
end

function Fallback.showTextInputDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local current_text = tostring(options.input or options.value or options.text or "")
    local dlg = Fallback.MonoDialog:new{
        _dialog_type = "text_input",
        title = options.title or "",
        description = options.description or "",
        text_type = options.text_type,
        on_confirm = options.on_confirm,
        on_cancel = options.on_cancel,
        on_close = options.on_close,
    }
    function dlg:getInputText()
        return current_text
    end
    function dlg:setText(str)
        current_text = tostring(str or "")
    end
    function dlg:submit(override_text)
        if override_text ~= nil then
            current_text = tostring(override_text)
        end
        if type(options.on_confirm) == "function" then
            options.on_confirm(current_text, self)
        end
        return current_text
    end
    function dlg:cancel()
        if type(options.on_cancel) == "function" then
            options.on_cancel(self)
        end
    end
    return dlg
end

function Util.rectContainsPoint(rect, point)
    if type(rect) ~= "table" or type(point) ~= "table" then
        return false
    end
    local px, py = point.x, point.y
    if type(px) ~= "number" or type(py) ~= "number" then
        return false
    end
    local rx = rect.x or 0
    local ry = rect.y or 0
    local rw = rect.w or 0
    local rh = rect.h or 0
    return px >= rx and px < (rx + rw) and py >= ry and py < (ry + rh)
end

function Util.extractGesture(arg_or_ges, maybe_ges)
    if type(maybe_ges) == "table" then
        return maybe_ges
    end
    if type(arg_or_ges) == "table" then
        return arg_or_ges
    end
    return nil
end

function Util.measureWidgetHeight(widget, fallback_h)
    if type(widget) == "table" and type(widget.getSize) == "function" then
        local ok, sz = pcall(widget.getSize, widget)
        if ok and type(sz) == "table" and type(sz.h) == "number" and sz.h > 0 then
            return math.ceil(sz.h)
        end
    end
    return math.max(0, math.floor(tonumber(fallback_h) or 0))
end

function Util.invokeWidgetGesture(widget, ev, is_hold)
    if type(widget) ~= "table" or widget.enabled == false then
        return false
    end
    if not Util.rectContainsPoint(widget.dimen, ev.pos) then
        return false
    end
    if is_hold then
        if type(widget.onHold) == "function" then
            return widget:onHold(ev) == true
        end
        return false
    end
    if type(widget.onTap) == "function" then
        return widget:onTap(ev) ~= false
    end
    if type(widget.tap) == "function" then
        return widget:tap() ~= false
    end
    return false
end

function Util.resolveTheme(injected)
    local mod = injected or package.loaded["ui.theme"] or Util.tryRequire("ui.theme") or Util.tryRequire("ui/theme")
    mod = type(mod) == "table" and mod or {}
    local black = type(mod.BLACK) ~= "nil" and mod.BLACK or "#000000"
    local white = type(mod.WHITE) ~= "nil" and mod.WHITE or "#FFFFFF"
    local fallback_mode = "follow_host"
    local function normMode(m)
        if m == "follow_host" or m == "light" or m == "dark" then
            return m
        end
        return "follow_host"
    end
    local function syncLoadedThemes(m, screen)
        local t_dot = package.loaded["ui.theme"]
        local t_slash = package.loaded["ui/theme"]
        local res
        if type(mod.setThemeMode) == "function" then
            res = mod.setThemeMode(m, screen)
        else
            fallback_mode = normMode(m)
            res = { theme_mode = fallback_mode }
        end
        if type(t_dot) == "table" and t_dot ~= mod and type(t_dot.setThemeMode) == "function" then
            pcall(t_dot.setThemeMode, m, screen)
        end
        if type(t_slash) == "table" and t_slash ~= mod and t_slash ~= t_dot and type(t_slash.setThemeMode) == "function" then
            pcall(t_slash.setThemeMode, m, screen)
        end
        return res
    end
    return {
        RADIUS = type(mod.RADIUS) ~= "nil" and mod.RADIUS or 0,
        BORDER_THIN = type(mod.BORDER_THIN) ~= "nil" and mod.BORDER_THIN or 1,
        BORDER_THICK = type(mod.BORDER_THICK) ~= "nil" and mod.BORDER_THICK or 2,
        BLACK = black,
        WHITE = white,
        surface = type(mod.surface) == "function" and mod.surface or function()
            return white
        end,
        ink = type(mod.ink) == "function" and mod.ink or function()
            return black
        end,
        accentBg = type(mod.accentBg) == "function" and mod.accentBg or function()
            return black
        end,
        accentInk = type(mod.accentInk) == "function" and mod.accentInk or function()
            return white
        end,
        normalizeThemeMode = type(mod.normalizeThemeMode) == "function" and mod.normalizeThemeMode or normMode,
        normalizeIconLabelMode = type(mod.normalizeIconLabelMode) == "function" and mod.normalizeIconLabelMode or function(v)
            return (v == "icon_only") and "icon_only" or "icon_text"
        end,
        resolvePaletteTokens = type(mod.resolvePaletteTokens) == "function" and mod.resolvePaletteTokens or nil,
        getThemeModeLabel = type(mod.getThemeModeLabel) == "function" and mod.getThemeModeLabel or function(m)
            local nm = normMode(m)
            if nm == "light" then return _("白天") end
            if nm == "dark" then return _("黑夜") end
            return _("跟随宿主")
        end,
        setThemeMode = syncLoadedThemes,
        getThemeMode = type(mod.getThemeMode) == "function" and mod.getThemeMode or function()
            return fallback_mode
        end,
        getPolarity = type(mod.getPolarity) == "function" and mod.getPolarity or function()
            return {
                theme_mode = fallback_mode,
                host_night_mode = false,
                want_dark_ui = fallback_mode == "dark",
                sw_dark_ui = fallback_mode == "dark",
                compensate_media_invert = false,
            }
        end,
        isHostNightMode = type(mod.isHostNightMode) == "function" and mod.isHostNightMode or function()
            return false
        end,
        clampTextScale = type(mod.clampTextScale) == "function" and mod.clampTextScale or Fallback.clampTextScale,
        scaleFont = type(mod.scaleFont) == "function" and mod.scaleFont or Fallback.scaleFont,
        lineHeight = type(mod.lineHeight) == "function" and mod.lineHeight or nil,
        newGeom = type(mod.newGeom) == "function" and mod.newGeom or nil,
        paintRect = type(mod.paintRect) == "function" and mod.paintRect or nil,
        paintBorder = type(mod.paintBorder) == "function" and mod.paintBorder or nil,
        paintText = type(mod.paintText) == "function" and mod.paintText or nil,
        rectContainsPoint = type(mod.rectContainsPoint) == "function"
            and mod.rectContainsPoint or Util.rectContainsPoint,
        extractGesture = type(mod.extractGesture) == "function" and mod.extractGesture or Util.extractGesture,
        getScreenMetrics = type(mod.getScreenMetrics) == "function"
            and mod.getScreenMetrics or Fallback.getScreenMetrics,
        MonoButton = type(mod.MonoButton) == "table" and mod.MonoButton or Fallback.MonoButton,
        MonoChip = type(mod.MonoChip) == "table" and mod.MonoChip or Fallback.MonoChip,
        MonoToggleRow = type(mod.MonoToggleRow) == "table" and mod.MonoToggleRow or Fallback.MonoToggleRow,
        MonoHeader = type(mod.MonoHeader) == "table" and mod.MonoHeader or Fallback.MonoHeader,
    }
end

function Util.resolvePalette(theme, screen)
    local t = type(theme) == "table" and theme or {}
    local surf = (type(t.surface) == "function") and t.surface(screen) or t.WHITE
    local ink = (type(t.ink) == "function") and t.ink(screen) or t.BLACK
    local acc_bg = (type(t.accentBg) == "function") and t.accentBg(screen) or ink
    local acc_ink = (type(t.accentInk) == "function") and t.accentInk(screen) or surf
    return surf, ink, acc_bg, acc_ink
end

function Util.resolveModalSheet(injected)
    local mod = injected or Util.tryRequire("ui/modal_sheet")
    mod = type(mod) == "table" and mod or {}
    return {
        MonoDialog = type(mod.MonoDialog) == "table" and mod.MonoDialog or Fallback.MonoDialog,
        showConfirm = type(mod.showConfirm) == "function" and mod.showConfirm or Fallback.showConfirm,
        showChoiceDialog = type(mod.showChoiceDialog) == "function"
            and mod.showChoiceDialog or Fallback.showChoiceDialog,
        showJumpPageDialog = type(mod.showJumpPageDialog) == "function"
            and mod.showJumpPageDialog or Fallback.showJumpPageDialog,
        showTextInputDialog = type(mod.showTextInputDialog) == "function"
            and mod.showTextInputDialog or Fallback.showTextInputDialog,
    }
end

function Util.resolveScreen(opts)
    if type(opts) == "table" and type(opts.screen) ~= "nil" then
        return opts.screen or nil
    end
    local dev = (type(opts) == "table" and type(opts.device) ~= "nil" and opts.device)
        or Util.tryRequire("device")
    if type(dev) == "table" and type(dev.screen) ~= "nil" and dev.screen ~= false then
        return dev.screen
    end
    return nil
end

function Util.resolveUIManager(opts)
    if opts and opts.ui_manager ~= nil then
        return opts.ui_manager or nil
    end
    return Util.tryRequire("ui/uimanager")
end

-- ============================================================================
-- Widget Block & Root Tree Builders (KOReader + Headless Fallback)
-- ============================================================================

function Util.makeInfoRowWidget(label, value, width, theme, text_scale, screen)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")
    local surface, ink = Util.resolvePalette(theme, screen)

    if not (FrameContainer and VerticalGroup and TextWidget and Blitbuffer and Font) then
        local sep = (type(I18n) == "table" and I18n.getEffectiveLanguage() == "en") and ": " or "："
        return {
            _kind = "InfoRow",
            label = label,
            value = value,
            text = label .. sep .. value,
            width = width,
            bg = surface,
            fg = ink,
            border_color = ink,
        }
    end

    return FrameContainer:new{
        background = surface,
        color = ink,
        bordersize = theme.BORDER_THIN,
        radius = theme.RADIUS,
        padding = 10,
        width = width,
        VerticalGroup:new{
            align = "left",
            TextWidget:new{
                text = label,
                fgcolor = ink,
                face = Font:getFace("smallinfofont", theme.scaleFont(13, text_scale)),
                max_width = math.max(80, width - 20),
            },
            TextWidget:new{
                text = value,
                fgcolor = ink,
                face = Font:getFace("cfont", theme.scaleFont(16, text_scale)),
                bold = true,
                max_width = math.max(80, width - 20),
            },
        },
    }
end

function Util.makeChipGroupWidget(title, chips, width, theme, text_scale, screen)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local HorizontalGroup = Util.tryRequire("ui/widget/horizontalgroup")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")
    local surface, ink = Util.resolvePalette(theme, screen)

    if not (FrameContainer and VerticalGroup and HorizontalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "ChipGroup",
            title = title,
            chips = chips,
            width = width,
            bg = surface,
            fg = ink,
            border_color = ink,
        }
    end

    local chip_row = HorizontalGroup:new{ align = "center" }
    for i = 1, #chips do
        chip_row[#chip_row + 1] = chips[i]
    end
    return FrameContainer:new{
        background = surface,
        color = ink,
        bordersize = theme.BORDER_THIN,
        radius = theme.RADIUS,
        padding = 10,
        width = width,
        VerticalGroup:new{
            align = "left",
            TextWidget:new{
                text = title,
                fgcolor = ink,
                face = Font:getFace("cfont", theme.scaleFont(15, text_scale)),
                bold = true,
                max_width = math.max(80, width - 20),
            },
            chip_row,
        },
    }
end

function Util.makeSectionTitleWidget(title, subtitle, width, theme, text_scale, screen)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")
    local surface, ink = Util.resolvePalette(theme, screen)

    if not (FrameContainer and VerticalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "SectionHeader",
            title = title,
            subtitle = subtitle,
            text = subtitle and (title .. " — " .. subtitle) or title,
            width = width,
            bg = surface,
            fg = ink,
        }
    end

    local group = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = title,
            fgcolor = ink,
            face = Font:getFace("cfont", theme.scaleFont(16, text_scale)),
            bold = true,
            max_width = math.max(80, width - 20),
        },
    }
    if subtitle and subtitle ~= "" then
        group[#group + 1] = TextWidget:new{
            text = subtitle,
            fgcolor = ink,
            face = Font:getFace("smallinfofont", theme.scaleFont(13, text_scale)),
            max_width = math.max(80, width - 20),
        }
    end
    return FrameContainer:new{
        background = surface,
        color = ink,
        bordersize = 0,
        radius = theme.RADIUS,
        padding = 6,
        width = width,
        group,
    }
end

function Util.buildRootTree(view, visible_blocks)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local HorizontalGroup = Util.tryRequire("ui/widget/horizontalgroup")
    local HorizontalSpan = Util.tryRequire("ui/widget/horizontalspan")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local LineWidget = Util.tryRequire("ui/widget/linewidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")

    local view_w, view_h = view:_resolveViewportSize()
    local theme = view.theme
    local ts = view.text_scale
    local surface, ink, acc_bg, acc_ink = Util.resolvePalette(theme, view.screen)

    if not (FrameContainer and VerticalGroup and HorizontalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "SettingsViewRoot",
            width = view_w,
            height = view_h,
            embedded = view.embedded == true,
            radius = theme.RADIUS,
            has_scrollbar = false,
            surface = surface,
            ink = ink,
            accent_bg = acc_bg,
            accent_ink = acc_ink,
            page = view.current_page,
            sub_page = view._sub_page,
            total_sub_pages = #view._sub_pages,
            header = view._header_widget,
            action_buttons = view._action_buttons,
            tabs = view._tab_buttons,
            blocks = visible_blocks,
            sub_pager = view._sub_pager_buttons,
            footer_text = view.status_text or view.footer_hint,
        }
    end

    local tab_row = HorizontalGroup:new{ align = "center" }
    for i = 1, #view._tab_buttons do
        tab_row[#tab_row + 1] = view._tab_buttons[i]
    end

    local body_group = VerticalGroup:new{ align = "left" }
    for i = 1, #visible_blocks do
        body_group[#body_group + 1] = visible_blocks[i].widget
    end
    if #view._sub_pages > 1 and view._sub_pager_buttons then
        local pager_row = HorizontalGroup:new{ align = "center" }
        pager_row[#pager_row + 1] = view._sub_pager_buttons.prev
        pager_row[#pager_row + 1] = TextWidget:new{
            text = "  " .. string.format(_("第 %d / %d 页"), view._sub_page, #view._sub_pages) .. "  ",
            fgcolor = ink,
            face = Font:getFace("smallinfofont", theme.scaleFont(14, ts)),
        }
        pager_row[#pager_row + 1] = view._sub_pager_buttons.next
        body_group[#body_group + 1] = pager_row
    end

    local root_group = VerticalGroup:new{ align = "left" }
    if not view.embedded and view._header_widget then
        root_group[#root_group + 1] = view._header_widget
        if LineWidget then
            root_group[#root_group + 1] = LineWidget:new{
                background = ink,
                dimen = { w = view_w, h = theme.BORDER_THIN },
            }
        end
    end

    if view.show_top_actions and type(view._action_buttons) == "table" and #view._action_buttons > 0 then
        local action_row = HorizontalGroup:new{ align = "center" }
        for i = 1, #view._action_buttons do
            if i > 1 and HorizontalSpan then
                action_row[#action_row + 1] = HorizontalSpan:new{ width = 12 }
            end
            action_row[#action_row + 1] = view._action_buttons[i]
        end
        root_group[#root_group + 1] = FrameContainer:new{
            background = surface,
            color = ink,
            bordersize = 0,
            radius = theme.RADIUS,
            padding_top = 8,
            padding_bottom = 8,
            padding_left = 16,
            padding_right = 16,
            width = view_w,
            action_row,
        }
        if LineWidget then
            root_group[#root_group + 1] = LineWidget:new{
                background = ink,
                dimen = { w = view_w, h = theme.BORDER_THIN },
            }
        end
    end

    root_group[#root_group + 1] = tab_row
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = ink,
            dimen = { w = view_w, h = theme.BORDER_THICK },
        }
    end
    root_group[#root_group + 1] = FrameContainer:new{
        background = surface,
        color = ink,
        bordersize = 0,
        radius = theme.RADIUS,
        padding_top = 12,
        padding_bottom = 12,
        padding_left = 16,
        padding_right = 16,
        width = view_w,
        body_group,
    }
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = ink,
            dimen = { w = view_w, h = theme.BORDER_THIN },
        }
    end
    root_group[#root_group + 1] = FrameContainer:new{
        background = surface,
        color = ink,
        bordersize = 0,
        radius = theme.RADIUS,
        padding = 10,
        width = view_w,
        TextWidget:new{
            text = view.status_text or view.footer_hint,
            fgcolor = ink,
            face = Font:getFace("smallinfofont", theme.scaleFont(13, ts)),
            max_width = math.max(100, view_w - 20),
        },
    }

    return FrameContainer:new{
        background = surface,
        color = ink,
        bordersize = 0,
        radius = theme.RADIUS,
        margin = 0,
        padding = 0,
        width = view_w,
        height = view_h,
        root_group,
    }
end

-- ============================================================================
-- Fallback Painter & Proxy Dialog/Result Helpers (keeps settings_view.lua <= 1,800 L)
-- ============================================================================

local function setChildDimen(theme, widget, x, y, w, h)
    if not widget.dimen or widget.dimen.x ~= x or widget.dimen.y ~= y then
        widget.dimen = theme.newGeom and theme.newGeom(x, y, w, h) or { x = x, y = y, w = w, h = h }
    end
end

function Util.paintFallback(view, bb, rx, ry, view_w, view_h)
    local theme = view.theme
    local ts = view.text_scale
    local pad_x = 16
    local cur_y = ry
    local surface, ink = Util.resolvePalette(theme, view.screen)

    if theme.paintRect then
        theme.paintRect(bb, rx, ry, view_w, view_h, surface)
    end

    if not view.embedded and view._header_widget and type(view._header_widget.paintTo) == "function" then
        local hdr_h = Util.measureWidgetHeight(view._header_widget, math.floor(56 * ts))
        view._header_widget:paintTo(bb, rx, cur_y)
        cur_y = cur_y + hdr_h
        if theme.paintRect then theme.paintRect(bb, rx, cur_y, view_w, theme.BORDER_THIN, ink) end
        cur_y = cur_y + theme.BORDER_THIN
    end

    if view.show_top_actions and type(view._action_buttons) == "table" and #view._action_buttons > 0 then
        local btn_h = Util.measureWidgetHeight(view._action_buttons[1], math.floor(48 * ts))
        local bx, by = rx + pad_x, cur_y + 8
        for i = 1, #view._action_buttons do
            local btn = view._action_buttons[i]
            local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = 160, h = btn_h }
            if type(btn.paintTo) == "function" then btn:paintTo(bb, bx, by) end
            setChildDimen(theme, btn, bx, by, bsz.w, bsz.h)
            bx = bx + bsz.w + 12
        end
        cur_y = by + btn_h + 8
        if theme.paintRect then theme.paintRect(bb, rx, cur_y, view_w, theme.BORDER_THIN, ink) end
        cur_y = cur_y + theme.BORDER_THIN
    end

    if type(view._tab_buttons) == "table" and #view._tab_buttons > 0 then
        local tab_h = Util.measureWidgetHeight(view._tab_buttons[1], math.floor(44 * ts))
        local tx = rx
        for i = 1, #view._tab_buttons do
            local tbtn = view._tab_buttons[i]
            local tsz = type(tbtn.getSize) == "function" and tbtn:getSize()
                or { w = math.floor(view_w / #view._tab_buttons), h = tab_h }
            if type(tbtn.paintTo) == "function" then tbtn:paintTo(bb, tx, cur_y) end
            setChildDimen(theme, tbtn, tx, cur_y, tsz.w, tsz.h)
            tx = tx + tsz.w
        end
        cur_y = cur_y + tab_h
        if theme.paintRect then theme.paintRect(bb, rx, cur_y, view_w, theme.BORDER_THICK, ink) end
        cur_y = cur_y + theme.BORDER_THICK
    end

    cur_y = cur_y + 12
    local content_w = math.max(100, view_w - pad_x * 2)
    local visible = view._visible_blocks or {}
    local title_pt = theme.scaleFont(15, ts)
    local title_lh = math.max(24, theme.lineHeight and theme.lineHeight(title_pt, true) or math.ceil(title_pt * 1.4))
    for i = 1, #visible do
        local blk = visible[i]
        local w = blk.widget
        local bh = tonumber(blk.estimated_h) or 64
        if type(w) == "table" and type(w.paintTo) == "function" then
            bh = Util.measureWidgetHeight(w, bh)
            w:paintTo(bb, rx + pad_x, cur_y)
        elseif type(w) == "table" and w._kind == "ChipGroup" and type(w.chips) == "table" then
            if theme.paintBorder then
                theme.paintBorder(bb, rx + pad_x, cur_y, content_w, bh, theme.BORDER_THIN, ink)
            end
            if theme.paintText then
                theme.paintText(bb, rx + pad_x + 10, cur_y + 6, content_w - 20, title_lh, w.title or "", title_pt, {
                    fg = ink, bg = surface, bold = true, align = "left",
                })
            end
            local cx, cy = rx + pad_x + 10, cur_y + 6 + title_lh + 4
            for j = 1, #w.chips do
                local chip = w.chips[j]
                local csz = type(chip.getSize) == "function" and chip:getSize() or { w = 100, h = 36 }
                if type(chip.paintTo) == "function" then chip:paintTo(bb, cx, cy) end
                setChildDimen(theme, chip, cx, cy, csz.w, csz.h)
                cx = cx + csz.w + 8
            end
        elseif type(w) == "table" and theme.paintText then
            theme.paintText(bb, rx + pad_x + 8, cur_y, content_w - 16, bh, w.text or "", title_pt, {
                fg = ink, bg = surface, align = "left",
            })
        end
        blk.dimen = { x = rx + pad_x, y = cur_y, w = content_w, h = bh }
        cur_y = cur_y + bh + 6
    end

    if #view._sub_pages > 1 and view._sub_pager_buttons then
        local px = rx + pad_x
        local pager_h = 0
        for _i, pbtn in ipairs({ view._sub_pager_buttons.prev, view._sub_pager_buttons.next }) do
            if pbtn then
                local psz = type(pbtn.getSize) == "function" and pbtn:getSize() or { w = 100, h = 40 }
                if type(pbtn.paintTo) == "function" then pbtn:paintTo(bb, px, cur_y) end
                setChildDimen(theme, pbtn, px, cur_y, psz.w, psz.h)
                px = px + psz.w + 24
                pager_h = math.max(pager_h, psz.h)
            end
        end
        view._sub_pager_dimen = { x = rx + pad_x, y = cur_y, w = content_w, h = pager_h }
    else
        view._sub_pager_dimen = nil
    end

    local footer_lh = theme.lineHeight and theme.lineHeight(theme.scaleFont(13, ts), false)
        or math.ceil(theme.scaleFont(13, ts) * 1.4)
    local footer_h = tonumber(view._footer_h) or (footer_lh + 20 + theme.BORDER_THIN)
    local footer_top = ry + view_h - footer_h
    view._rendered_footer_top_y = footer_top
    if theme.paintRect then
        theme.paintRect(bb, rx, footer_top, view_w, theme.BORDER_THIN, ink)
    end
    if theme.paintText then
        theme.paintText(bb, rx + 10, footer_top + theme.BORDER_THIN + 4, math.max(100, view_w - 20),
            footer_h - theme.BORDER_THIN - 8, view.status_text or view.footer_hint or "",
            theme.scaleFont(13, ts), { fg = ink, bg = surface, align = "left" })
    end
end

function Util.dispatchGesture(view, ev, is_hold)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if not view.embedded and view._header_widget then
        if Util.rectContainsPoint(view._header_widget.dimen, ev.pos) then
            local fn = is_hold and view._header_widget.onHold or view._header_widget.onTap
            if type(fn) == "function" and fn(view._header_widget, ev) then
                return true
            end
        end
        if view._back_button and Util.invokeWidgetGesture(view._back_button, ev, is_hold) then
            return true
        end
    end
    for _idx, list in ipairs({ view._action_buttons, view._tab_buttons }) do
        if type(list) == "table" then
            for i = 1, #list do
                if Util.invokeWidgetGesture(list[i], ev, is_hold) then
                    return true
                end
            end
        end
    end
    local visible = view._visible_blocks or {}
    for i = 1, #visible do
        local blk = visible[i]
        if type(blk.focus_rows) == "table" then
            for r = 1, #blk.focus_rows do
                local row = blk.focus_rows[r]
                if type(row) == "table" then
                    for c = 1, #row do
                        if Util.invokeWidgetGesture(row[c], ev, is_hold) then
                            return true
                        end
                    end
                end
            end
        end
        if type(blk.widget) == "table" and Util.invokeWidgetGesture(blk.widget, ev, is_hold) then
            return true
        end
    end
    if view._sub_pager_buttons then
        if view._sub_pager_buttons.prev and Util.invokeWidgetGesture(view._sub_pager_buttons.prev, ev, is_hold) then
            return true
        end
        if view._sub_pager_buttons.next and Util.invokeWidgetGesture(view._sub_pager_buttons.next, ev, is_hold) then
            return true
        end
    end
    return false
end

function Util.openProxyConfigDialog(view, opts)
    local options = type(opts) == "table" and opts or {}
    local auth = type(view.config.auth) == "table" and view.config.auth or {}

    local function openFieldInput(field)
        local title, desc, init_val, text_type
        if field == "url" then
            title = _("代理服务器地址")
            desc = _("支持 http://、socks5://、socks5h://（留空则清除）")
            init_val = auth.proxy_url or ""
        elseif field == "username" then
            title = _("代理用户名（可选）")
            desc = _("无需认证可留空")
            init_val = auth.proxy_username or ""
        else
            title = _("代理密码（可选）")
            desc = _("留空则清除已保存密码")
            init_val = ""
            text_type = "password"
        end
        local input_dlg = view.modal_sheet.showTextInputDialog({
            title = title, description = desc, input = init_val, text_type = text_type,
            confirm_text = _("保存"), cancel_text = _("取消"), text_scale = view.text_scale,
            ui_manager = options.ui_manager or view.ui_manager,
            screen = options.screen or view.screen, auto_show = options.auto_show,
            on_confirm = function(raw_val, dlg_ref)
                local box = { val = tostring(raw_val or "") }
                if field == "password" and dlg_ref and type(dlg_ref.setText) == "function" then dlg_ref:setText("") end
                view._active_dialog = nil
                if field == "url" then
                    view:saveProxyConfig({ proxy_url = box.val })
                elseif field == "username" then
                    view:saveProxyConfig({ proxy_username = box.val })
                else
                    view:saveProxyConfig({ proxy_password = box.val })
                end
                box.val = nil
            end,
            on_cancel = function(dlg_ref)
                if field == "password" and dlg_ref and type(dlg_ref.setText) == "function" then dlg_ref:setText("") end
                view._active_dialog = nil
            end,
        })
        view._active_dialog = input_dlg
        return input_dlg
    end

    local choices = {
        { id = "url", value = "url", label = _("编辑代理地址（http / socks5 / socks5h）") },
        { id = "username", value = "username", label = _("编辑代理用户名（可选）") },
        { id = "password", value = "password", label = _("编辑代理密码（可选）") },
        { id = "clear_auth", value = "clear_auth", label = _("清除代理认证信息") },
    }
    local dlg = view.modal_sheet.showChoiceDialog({
        title = _("配置网络代理"), choices = choices, items = choices, text_scale = view.text_scale,
        ui_manager = options.ui_manager or view.ui_manager,
        screen = options.screen or view.screen, auto_show = options.auto_show,
        on_select = function(action_id)
            view._active_dialog = nil
            if action_id == "clear_auth" then
                view:saveProxyConfig({ proxy_username = "", proxy_password = "" })
            elseif action_id == "url" or action_id == "username" or action_id == "password" then
                openFieldInput(action_id)
            end
        end,
        on_cancel = function() view._active_dialog = nil end,
    })
    view._active_dialog = dlg
    return dlg
end

function Util.translateInspectorStatus(inspector_text)
    if type(inspector_text) ~= "string" or inspector_text == "" then
        return ""
    end
    local tr_text = _(inspector_text)
    if tr_text ~= inspector_text then
        return tr_text
    end
    local port_run = inspector_text:match("^运行中（端口 (%d+)，仅限受信任局域网）$")
    if port_run then
        return string.format(_("运行中（端口 %d，仅限受信任局域网）"), tonumber(port_run))
    end
    local port_stop = inspector_text:match("^未启动（端口 (%d+)）$")
    if port_stop then
        return string.format(_("未启动（端口 %d）"), tonumber(port_stop))
    end
    return inspector_text
end

function Util.formatProxyTestResult(arg1, arg2, auth, diag)
    local res
    if type(arg1) == "table" then
        res = Util.copyTable(arg1)
    elseif type(arg2) == "table" then
        res = Util.copyTable(arg2)
        if res.ok == nil then res.ok = (arg1 == true) end
    else
        res = { ok = (arg1 == true), error = (arg1 ~= true) and tostring(arg2 or "test_failed") or nil }
    end
    local ok_probe = (res.ok == true)
    local route_label
    if res.route == "direct" or res.via_proxy == false then
        route_label = _("直连")
    elseif res.route == "proxy" or res.via_proxy == true then
        route_label = _("代理")
    else
        route_label = (auth and auth.proxy_mode == "off") and _("直连") or _("代理")
    end
    local svc_label
    if res.service == "mangaalpha" then
        svc_label = _("service=mangaalpha（校验通过）")
    elseif type(res.service) == "string" and res.service ~= "" then
        svc_label = "service=" .. Util.sanitizeUiText(res.service, diag, auth) .. _("（不匹配）")
    else
        svc_label = ok_probe and _("service=mangaalpha（校验通过）") or _("未通过 mangaalpha 校验")
    end
    local ms_num = tonumber(res.elapsed_ms)
    local ms_label = ms_num and string.format("%d ms", math.max(0, math.floor(ms_num + 0.5))) or "-- ms"
    local summary
    if ok_probe then
        summary = string.format(_("连接成功 · 路由：%s · %s · 耗时 %s"), route_label, svc_label, ms_label)
    else
        local safe_err = Util.sanitizeUiText(res.error or res.reason or _("连接失败"), diag, auth)
        summary = string.format(_("连接失败 · 路由：%s · %s · 耗时 %s（%s）"), route_label, svc_label, ms_label, safe_err)
    end
    return ok_probe, res, summary
end

-- ============================================================================
-- Section Block Constructors (Account / Display / Plugin)
-- ============================================================================

local function addInfoBlock(blocks, view, id, label, value, content_w)
    local tr_label = _(label)
    local sep = (type(I18n) == "table" and I18n.getEffectiveLanguage() == "en") and ": " or "："
    view:_recordText(tr_label .. sep .. value)
    blocks[#blocks + 1] = {
        id = id,
        widget = Util.makeInfoRowWidget(tr_label, value, content_w, view.theme, view.text_scale, view.screen),
        estimated_h = math.floor(72 * view.text_scale),
        focus_rows = {},
    }
end

local function addButtonBlock(blocks, view, id, label, content_w, cb, opts)
    local o = type(opts) == "table" and opts or {}
    local tr_label = o.raw_label == true and label or _(label)
    view:_recordText(tr_label)
    local enabled = (o.enabled ~= false)
    local btn = view.theme.MonoButton:new{
        text = tr_label,
        width = content_w,
        enabled = enabled,
        bordersize = o.bordersize or view.theme.BORDER_THIN,
        inverted = o.inverted,
        bold = o.bold,
        screen = view.screen,
        text_scale = view.text_scale,
        show_parent = view,
        callback = cb,
    }
    blocks[#blocks + 1] = {
        id = id,
        widget = btn,
        estimated_h = math.floor((o.base_h or 64) * view.text_scale),
        focus_rows = enabled and { { btn } } or {},
    }
    return btn
end

local function addToggleBlock(blocks, view, id, label, checked, content_w, cb, opts)
    local o = type(opts) == "table" and opts or {}
    local enabled = (o.enabled ~= false)
    local tr_label = _(label)
    local tr_sub = (type(o.subtitle) == "string" and o.subtitle ~= "") and _(o.subtitle) or nil
    view:_recordText(tr_label)
    if tr_sub then
        view:_recordText(tr_sub)
    end
    local row = view.theme.MonoToggleRow:new{
        label = tr_label, title = tr_label, subtitle = tr_sub, text = tr_label,
        checked = checked == true, value = checked == true, enabled = enabled,
        width = content_w, screen = view.screen, text_scale = view.text_scale, show_parent = view,
        callback = cb,
    }
    blocks[#blocks + 1] = {
        id = id,
        widget = row,
        estimated_h = math.floor((o.base_h or (tr_sub and 84 or 66)) * view.text_scale),
        focus_rows = enabled and { { row } } or {},
    }
    return row
end

local function addChipGroupBlock(blocks, view, id, title, options, is_active_fn, content_w, on_select, opts)
    local o = type(opts) == "table" and opts or {}
    local enabled = (o.enabled ~= false)
    local pad = o.pad or (20 + math.max(0, #options - 1) * 8)
    local chip_w = math.floor((content_w - pad) / #options)
    local chips = {}
    local tr_title = _(title)
    view:_recordText(tr_title)
    for i = 1, #options do
        local opt = options[i]
        local active = is_active_fn(opt) == true
        local tr_lbl = _(opt.label)
        view:_recordText(tr_lbl)
        chips[i] = view.theme.MonoChip:new{
            text = tr_lbl,
            selected = active and enabled,
            active = active and enabled,
            enabled = enabled,
            width = chip_w,
            screen = view.screen,
            text_scale = view.text_scale,
            show_parent = view,
            callback = function() on_select(opt) end,
        }
    end
    blocks[#blocks + 1] = {
        id = id,
        widget = Util.makeChipGroupWidget(tr_title, chips, content_w, view.theme, view.text_scale, view.screen),
        estimated_h = math.floor(96 * view.text_scale),
        focus_rows = enabled and { chips } or {},
    }
    return chips
end

local function buildAccountBlocks(view, content_w)
    local blocks = {}
    local auth = type(view.config.auth) == "table" and view.config.auth or {}

    addInfoBlock(blocks, view, "account_server", "服务器地址", Util.formatSafeServerUrl(auth.server_url), content_w)
    addInfoBlock(blocks, view, "account_user", "当前账号", view:_formatAccountDisplay(), content_w)
    local version_str = type(view._formatPluginVersion) == "function"
        and view:_formatPluginVersion() or view.PLUGIN_VERSION
    addInfoBlock(blocks, view, "account_version", "插件版本", version_str, content_w)

    view._tls_toggle = addToggleBlock(blocks, view, "account_insecure_tls", "允许内网自签 HTTPS",
        auth.insecure_tls == true, content_w, function(next_val)
            local target = (type(next_val) == "boolean") and next_val or (view.config.auth.insecure_tls ~= true)
            view:toggleInsecureTls(target)
        end)

    local proxy_mode = auth.proxy_mode or "off"
    view._proxy_mode_chips = addChipGroupBlock(blocks, view, "account_proxy_mode", "网络代理模式",
        view.PROXY_MODE_OPTIONS, function(opt) return proxy_mode == opt.key end, content_w,
        function(opt) view:setProxyMode(opt.key) end)

    local proxy_ep_label = _("代理服务器地址与认证：") .. Util.formatMaskedProxyEndpoint(auth)
    view._proxy_config_button = addButtonBlock(blocks, view, "account_proxy_endpoint", proxy_ep_label, content_w,
        function() view:openProxyConfigDialog() end, { raw_label = true })
    view._proxy_test_button = addButtonBlock(blocks, view, "account_proxy_test", "测试连接 / 代理探活", content_w,
        function() view:testProxyConnection() end)
    view._usb_import_button = addButtonBlock(blocks, view, "account_usb_import", "扫描导入 mangaalpha.txt", content_w,
        function() view:importUsbAuth() end)
    view._switch_server_button = addButtonBlock(blocks, view, "account_switch_server", "切换服务器 / 重新登录", content_w,
        function() view:switchServer() end)
    view._logout_button = addButtonBlock(blocks, view, "account_logout", "退出登录", content_w,
        function() view:logout(false) end, { bordersize = view.theme.BORDER_THICK, bold = true })

    return blocks
end

local function buildDisplayBlocks(view, content_w)
    local blocks = {}
    local prefs = view.device_prefs

    -- D-1: UI Theme
    local cur_theme = view.theme.normalizeThemeMode(prefs.theme_mode)
    view._theme_mode_chips = addChipGroupBlock(blocks, view, "display_theme_mode", "界面主题",
        view.THEME_MODE_OPTIONS, function(opt) return cur_theme == opt.key end, content_w,
        function(opt) view:setThemeMode(opt.key) end)

    -- D-1b: Dual-Mode Tab Icon Labels (1.1A: icon_text default / icon_only)
    local cur_icon_mode = (type(view.theme.normalizeIconLabelMode) == "function")
        and view.theme.normalizeIconLabelMode(prefs.icon_label_mode)
        or ((prefs.icon_label_mode == "icon_only") and "icon_only" or "icon_text")
    view._icon_label_mode_chips = addChipGroupBlock(blocks, view, "display_icon_label_mode", "图标标签模式",
        view.ICON_LABEL_MODE_OPTIONS, function(opt) return cur_icon_mode == opt.key end, content_w,
        function(opt) view:setDevicePref("icon_label_mode", opt.key) end)

    -- D-2: Server Offload status + Offload Preset
    local offload_caps = view:getOffloadCapabilities()
    local offload_supported = offload_caps and offload_caps.offload_enabled == true
    local offload_cfg = view:getServerOffloadConfig()
    addInfoBlock(blocks, view, "display_offload_status", "服务端算力卸载",
        view:formatOffloadStatusText(offload_caps, offload_cfg), content_w)

    view._offload_mode_chips = addChipGroupBlock(blocks, view, "display_offload_mode", "算力卸载档位",
        view.OFFLOAD_MODE_OPTIONS, function(opt) return offload_cfg.mode == opt.key end, content_w,
        function(opt) view:setServerOffload(opt.key) end, { enabled = offload_supported, pad = 52 })

    -- D-3 / D-4 / D-5: 4D offload fine controls (Anti-Moire, Server Dither, Line Sharpen + Color Anti-Rainbow)
    local offload_active = offload_supported and (offload_cfg.mode ~= "off")
    local is_color = view:_hasColorScreen()
    local is_gray = (not is_color) or (type(view._isGrayscaleMode) == "function" and view:_isGrayscaleMode())

    view._offload_anti_moire_chips = nil
    view._offload_dither_chips = nil
    view._offload_sharpen_chips = nil
    if offload_active then
        view._offload_anti_moire_chips = addChipGroupBlock(blocks, view, "display_offload_anti_moire", "抗摩尔纹",
            view.OFFLOAD_ANTI_MOIRE_OPTIONS, function(opt) return offload_cfg.anti_moire == opt.key end, content_w,
            function(opt) view:setOffloadAntiMoire(opt.key) end, { pad = 44 })
        if is_gray then
            view._offload_dither_chips = addChipGroupBlock(blocks, view, "display_offload_dither", "服务端抖动",
                view.OFFLOAD_DITHER_OPTIONS, function(opt) return offload_cfg.dither == opt.key end, content_w,
                function(opt) view:setOffloadDither(opt.key) end, { pad = 44 })
        end
        view._offload_sharpen_chips = addChipGroupBlock(blocks, view, "display_offload_sharpen", "线条锐化",
            view.OFFLOAD_SHARPEN_OPTIONS, function(opt) return offload_cfg.sharpen == opt.key end, content_w,
            function(opt) view:setOffloadSharpen(opt.key) end, { pad = 44 })
    end

    view._offload_anti_rainbow_toggle = nil
    if is_color then
        view._offload_anti_rainbow_toggle = addToggleBlock(blocks, view, "display_offload_anti_rainbow",
            "彩墨去彩虹纹", offload_cfg.anti_rainbow == true, content_w, function(next_val)
                local target = (type(next_val) == "boolean") and next_val
                    or (view:getServerOffloadConfig().anti_rainbow ~= true)
                view:setOffloadAntiRainbow(target)
            end, { subtitle = "在彩墨屏启用服务端卸载时抑制网点彩虹纹", enabled = offload_active })
    end

    -- D-6: Grid Density
    addChipGroupBlock(blocks, view, "display_grid_density", "书架网格密度", view.DENSITY_OPTIONS,
        function(opt) return prefs.grid_density == opt.key end, content_w,
        function(opt) view:setDevicePref("grid_density", opt.key) end)

    -- D-7: Text Scale
    addChipGroupBlock(blocks, view, "display_text_scale", "界面字号缩放", view.TEXT_SCALE_OPTIONS,
        function(opt) return Util.isApproxEqual(prefs.text_scale, opt.value) end, content_w,
        function(opt) view:setDevicePref("text_scale", opt.value) end)

    -- D-8: Shelf Full Refresh
    addChipGroupBlock(blocks, view, "display_refresh_interval", "书架自动全刷间隔", view.REFRESH_OPTIONS,
        function(opt) return tonumber(prefs.auto_full_refresh_pages) == opt.value end, content_w,
        function(opt) view:setDevicePref("auto_full_refresh_pages", opt.value) end, { pad = 44 })

    -- D-9: Full Refresh Now & Clear Temp Cache
    view._full_refresh_button = addButtonBlock(blocks, view, "display_full_refresh", "立即全刷清残影", content_w,
        function() view:triggerFullRefresh() end)
    view._display_clear_cache_button = addButtonBlock(blocks, view, "display_clear_cache", "清理临时缓存", content_w,
        function() view:clearTempCache() end)

    -- Platform-specific tail: Autonym Language Switcher + Sleep Cover Lockscreen
    local cur_lang = (type(I18n) == "table" and type(I18n.getLanguageMode) == "function")
        and I18n.getLanguageMode() or (prefs.language or "auto")
    view._language_chips = addChipGroupBlock(blocks, view, "display_language", "语言 / Language",
        view.LANGUAGE_OPTIONS, function(opt) return cur_lang == opt.key end, content_w,
        function(opt) view:setLanguage(opt.key) end)

    view._lockscreen_cover_toggle = addToggleBlock(blocks, view, "display_lockscreen_cover",
        "休眠锁屏显示当前漫画封面", prefs.lockscreen_manga_cover ~= false, content_w, function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (view.device_prefs.lockscreen_manga_cover == false)
            view:setDevicePref("lockscreen_manga_cover", target)
        end, { subtitle = "合盖自动展示当前在看漫画封面，退出插件无痕还原" })

    return blocks
end

local function buildPluginBlocks(view, content_w)
    local blocks = {}
    local ts = view.text_scale
    local prefs = view.device_prefs

    local launcher_opts = view:_getLauncherOpts()
    local nm_supported = view.launcher
        and type(view.launcher.isNickelMenuSupported) == "function"
        and view.launcher.isNickelMenuSupported(launcher_opts) == true
    view.nickelmenu_visible = nm_supported

    view._nm_install_button = nil
    view._nm_uninstall_button = nil
    view._exit_to_native_toggle = nil
    view._switch_koreader_button = nil

    if nm_supported then
        local nm_installed = type(view.launcher.isNickelMenuInstalled) == "function"
            and view.launcher.isNickelMenuInstalled(launcher_opts) == true
        local nm_title = _("Kobo NickelMenu 直达入口")
        local status_str = nm_installed
            and _("当前状态：已安装 NickelMenu 直达入口")
            or _("当前状态：未安装 NickelMenu 直达入口")
        view:_recordText(nm_title)
        view:_recordText(status_str)
        blocks[#blocks + 1] = {
            id = "plugin_nickelmenu_header",
            widget = Util.makeSectionTitleWidget(
                nm_title, status_str, content_w, view.theme, ts, view.screen
            ),
            estimated_h = math.floor(64 * ts),
            focus_rows = {},
        }

        if nm_installed then
            view._nm_uninstall_button = addButtonBlock(blocks, view, "plugin_nickelmenu_uninstall",
                "卸载 NickelMenu 入口", content_w, function() view:uninstallNickelMenu() end, { base_h = 62 })
        else
            view._nm_install_button = addButtonBlock(blocks, view, "plugin_nickelmenu_install",
                "安装 NickelMenu 直达入口", content_w, function() view:installNickelMenu() end,
                { bordersize = view.theme.BORDER_THICK, inverted = true, bold = true, base_h = 62 })
        end

        view._exit_to_native_toggle = addToggleBlock(blocks, view, "plugin_exit_to_native",
            "直达模式退出返回 Kobo 原生界面", prefs.exit_to_native ~= false, content_w, function(next_val)
                local target = (type(next_val) == "boolean") and next_val or (view.device_prefs.exit_to_native == false)
                view:setDevicePref("exit_to_native", target)
            end, { base_h = 64 })

        if type(view.launcher.isDirectLaunch) == "function" and view.launcher.isDirectLaunch() == true then
            view._switch_koreader_button = addButtonBlock(blocks, view, "plugin_switch_koreader",
                "切换到 KOReader", content_w, function() view:exitToKoreader() end, { base_h = 62 })
        end
    end

    view._keep_wifi_alive_toggle = addToggleBlock(blocks, view, "plugin_keep_wifi_alive",
        "阅读期间保持 Wi-Fi 不断连", prefs.keep_wifi_alive ~= false, content_w, function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (view.device_prefs.keep_wifi_alive == false)
            view:setDevicePref("keep_wifi_alive", target)
        end, { subtitle = "亮屏轻量保活防自动断网，休眠自动停用零耗电" })

    -- External remote page-turn / HTTP Inspector section (Q1A: local-only, default OFF, never mutates autostart).
    view._remote_control_toggle = addToggleBlock(blocks, view, "plugin_remote_control_enabled",
        "允许外部远程翻页 / 遥控", view:isRemoteControlEnabled(), content_w, function(next_val)
            local target = (type(next_val) == "boolean") and next_val or (not view:isRemoteControlEnabled())
            view:setRemoteControlEnabled(target)
        end, { subtitle = "默认关闭，仅本机生效不上云，兼容 KOReader 8080 远程翻页器" })

    local inspector_status, inspector_text = view:getInspectorStatus()
    addInfoBlock(blocks, view, "plugin_inspector_status",
        "KOReader 8080 远程服务（仅限受信任局域网）", Util.translateInspectorStatus(inspector_text), content_w)

    local insp_port = (type(inspector_status) == "table" and tonumber(inspector_status.port)) or 8080
    local insp_running = type(inspector_status) == "table" and inspector_status.running == true
    local insp_available = type(inspector_status) == "table" and inspector_status.available == true
    local insp_btn_label = string.format(_("%s %d 远程服务"), insp_running and _("停止") or _("启动"), insp_port)
    view._inspector_toggle_button = addButtonBlock(blocks, view, "plugin_inspector_toggle", insp_btn_label, content_w,
        function() view:toggleInspectorServer() end, {
            raw_label = true,
            enabled = insp_available,
            bordersize = insp_running and view.theme.BORDER_THICK or view.theme.BORDER_THIN,
            bold = insp_running,
            base_h = 62,
        })

    local usage = view.storage_usage or view:computeStorageUsage()
    local cache_summary = string.format(_("%s（封面 %s · EPUB临时 %s）"),
        Util.formatBytes(usage.cache_bytes), Util.formatBytes(usage.covers_bytes), Util.formatBytes(usage.epub_temp_bytes))
    local downloads_summary = string.format(_("%s（独立保留，不受清缓存影响）"), Util.formatBytes(usage.downloads_bytes))
    addInfoBlock(blocks, view, "plugin_storage_cache", "临时缓存 (cache)", cache_summary, content_w)
    addInfoBlock(blocks, view, "plugin_storage_downloads", "离线下载 (downloads)", downloads_summary, content_w)

    view._offline_manager_button = addButtonBlock(blocks, view, "plugin_offline_manage", "离线缓存管理", content_w,
        function() view:openOfflineManager() end, { base_h = 62 })
    view._clear_read_offline_button = addButtonBlock(blocks, view, "plugin_clear_read_offline", "清理已读离线缓存", content_w,
        function() view:clearReadOfflineCache() end, { base_h = 62 })
    view._auto_delete_read_offline_toggle = addToggleBlock(blocks, view, "plugin_auto_delete_read_offline",
        "读完自动删离线缓存", prefs.auto_delete_read_offline == true, content_w, function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (view.device_prefs.auto_delete_read_offline ~= true)
            view:setDevicePref("auto_delete_read_offline", target)
        end, { subtitle = "默认关闭，读完且进度安全入箱后自动清理该卷离线缓存" })

    local plugin_ver = type(view._formatPluginVersion) == "function"
        and view:_formatPluginVersion() or view.PLUGIN_VERSION
    addInfoBlock(blocks, view, "plugin_version", "插件版本", plugin_ver, content_w)
    view._check_update_button = addButtonBlock(blocks, view, "plugin_check_update", "检查插件更新", content_w,
        function() view:checkPluginUpdate() end, { base_h = 62 })
    view._plugin_clear_cache_button = addButtonBlock(blocks, view, "plugin_clear_cache", "清理临时缓存", content_w,
        function() view:clearTempCache() end, { base_h = 62 })
    view._upload_diag_button = addButtonBlock(blocks, view, "plugin_upload_diag", "一键上传脱敏诊断日志", content_w,
        function() view:uploadDiagReport() end, { base_h = 62 })

    return blocks
end

return {
    Util = Util,
    Fallback = Fallback,
    resolveFocusManagerBase = resolveFocusManagerBase,
    buildAccountBlocks = buildAccountBlocks,
    buildDisplayBlocks = buildDisplayBlocks,
    buildPluginBlocks = buildPluginBlocks,
}
