--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Zero-scroll 3-page e-ink bookshelf settings view (UD-04, UD-05, UD-06,
INVARIANT §1.4, §1.5, §1.6):
- Monochrome 0dp three-section layout: top header, 3 equal-width text tabs
  (账户 | 显示 | 插件), zero-scroll auto-paginated body, and bottom hint bar.
- Page 1 (account): safe server URL (never plaintext api_key), account/admin badge,
  plugin version, atomic insecure_tls toggle, USB mangaalpha.txt import,
  outbox-flushing server switch, and confirm-gated logout.
- Page 2 (display): device-scoped prefs strictly persisted under
  cfg.devices[device_id].device_prefs (never polluting cfg.global), manual full
  refresh, and cache-only clearTempCache().
- Page 3 (plugin): conditional Kobo NickelMenu installer/uninstaller (completely
  hidden when unsupported), exit_to_native toggle, direct-launch KOReader switch,
  cache/ vs downloads/ usage breakdown, and manual redacted diagnostic upload.
--]]--

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Storage = require("storage")
local UsbAuth = require("usb_auth")
local Launcher = require("launcher")

local Util = {}
local Fallback = {}

function Util.tryRequire(name)
    local ok, mod = pcall(require, name)
    if ok and mod ~= nil then
        return mod
    end
    return nil
end

local FocusManagerBase = Util.tryRequire("ui/widget/focusmanager")
if type(FocusManagerBase) ~= "table" or type(FocusManagerBase.extend) ~= "function" then
    FocusManagerBase = {}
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

-- INVARIANT(§1.5): Strip credentials/API keys/private paths before rendering any UI string.
function Util.formatSafeServerUrl(raw_url)
    if type(raw_url) ~= "string" or raw_url == "" then
        return "未配置"
    end
    local trimmed = raw_url:match("^%s*(.-)%s*$")
    if trimmed == "" then
        return "未配置"
    end
    -- Strip accidental embedded userinfo (scheme://user:pass@host -> scheme://host).
    local safe = trimmed:gsub("^([A-Za-z][A-Za-z0-9%+%.%-]*://)[^/@]+@", "%1")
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
    if diag and type(diag.redact) == "function" then
        local ok, redacted = pcall(diag.redact, diag, text, auth)
        if ok and type(redacted) == "string" then
            text = redacted
        end
    end
    return text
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
        confirm_text = opts and opts.confirm_text or "确认",
        cancel_text = opts and opts.cancel_text or "取消",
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
    local mod = injected or Util.tryRequire("ui/theme")
    mod = type(mod) == "table" and mod or {}
    return {
        RADIUS = mod.RADIUS ~= nil and mod.RADIUS or 0,
        BORDER_THIN = mod.BORDER_THIN ~= nil and mod.BORDER_THIN or 1,
        BORDER_THICK = mod.BORDER_THICK ~= nil and mod.BORDER_THICK or 2,
        BLACK = mod.BLACK or "#000000",
        WHITE = mod.WHITE or "#FFFFFF",
        clampTextScale = type(mod.clampTextScale) == "function" and mod.clampTextScale or Fallback.clampTextScale,
        scaleFont = type(mod.scaleFont) == "function" and mod.scaleFont or Fallback.scaleFont,
        lineHeight = type(mod.lineHeight) == "function" and mod.lineHeight or nil,
        newGeom = type(mod.newGeom) == "function" and mod.newGeom or nil,
        paintRect = type(mod.paintRect) == "function" and mod.paintRect or nil,
        paintBorder = type(mod.paintBorder) == "function" and mod.paintBorder or nil,
        paintText = type(mod.paintText) == "function" and mod.paintText or nil,
        rectContainsPoint = type(mod.rectContainsPoint) == "function" and mod.rectContainsPoint or Util.rectContainsPoint,
        extractGesture = type(mod.extractGesture) == "function" and mod.extractGesture or Util.extractGesture,
        getScreenMetrics = type(mod.getScreenMetrics) == "function" and mod.getScreenMetrics or Fallback.getScreenMetrics,
        MonoButton = type(mod.MonoButton) == "table" and mod.MonoButton or Fallback.MonoButton,
        MonoChip = type(mod.MonoChip) == "table" and mod.MonoChip or Fallback.MonoChip,
        MonoToggleRow = type(mod.MonoToggleRow) == "table" and mod.MonoToggleRow or Fallback.MonoToggleRow,
        MonoHeader = type(mod.MonoHeader) == "table" and mod.MonoHeader or Fallback.MonoHeader,
    }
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
    }
end

function Util.resolveScreen(opts)
    if opts and opts.screen ~= nil then
        return opts.screen
    end
    local dev = (opts and opts.device) or Util.tryRequire("device")
    if type(dev) == "table" and type(dev.screen) == "table" then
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

function Util.makeInfoRowWidget(label, value, width, theme, text_scale)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")

    if not (FrameContainer and VerticalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "InfoRow",
            label = label,
            value = value,
            text = label .. "：" .. value,
            width = width,
        }
    end

    return FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = theme.BORDER_THIN,
        radius = theme.RADIUS,
        padding = 10,
        width = width,
        VerticalGroup:new{
            align = "left",
            TextWidget:new{
                text = label,
                face = Font:getFace("smallinfofont", theme.scaleFont(13, text_scale)),
                max_width = math.max(80, width - 20),
            },
            TextWidget:new{
                text = value,
                face = Font:getFace("cfont", theme.scaleFont(16, text_scale)),
                bold = true,
                max_width = math.max(80, width - 20),
            },
        },
    }
end

function Util.makeChipGroupWidget(title, chips, width, theme, text_scale)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local HorizontalGroup = Util.tryRequire("ui/widget/horizontalgroup")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")

    if not (FrameContainer and VerticalGroup and HorizontalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "ChipGroup",
            title = title,
            chips = chips,
            width = width,
        }
    end

    local chip_row = HorizontalGroup:new{ align = "center" }
    for i = 1, #chips do
        chip_row[#chip_row + 1] = chips[i]
    end
    return FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = theme.BORDER_THIN,
        radius = theme.RADIUS,
        padding = 10,
        width = width,
        VerticalGroup:new{
            align = "left",
            TextWidget:new{
                text = title,
                face = Font:getFace("cfont", theme.scaleFont(15, text_scale)),
                bold = true,
                max_width = math.max(80, width - 20),
            },
            chip_row,
        },
    }
end

function Util.makeSectionTitleWidget(title, subtitle, width, theme, text_scale)
    local FrameContainer = Util.tryRequire("ui/widget/container/framecontainer")
    local VerticalGroup = Util.tryRequire("ui/widget/verticalgroup")
    local TextWidget = Util.tryRequire("ui/widget/textwidget")
    local Blitbuffer = Util.tryRequire("ffi/blitbuffer")
    local Font = Util.tryRequire("ui/font")

    if not (FrameContainer and VerticalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "SectionHeader",
            title = title,
            subtitle = subtitle,
            text = subtitle and (title .. " — " .. subtitle) or title,
            width = width,
        }
    end

    local group = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = title,
            face = Font:getFace("cfont", theme.scaleFont(16, text_scale)),
            bold = true,
            max_width = math.max(80, width - 20),
        },
    }
    if subtitle and subtitle ~= "" then
        group[#group + 1] = TextWidget:new{
            text = subtitle,
            face = Font:getFace("smallinfofont", theme.scaleFont(13, text_scale)),
            max_width = math.max(80, width - 20),
        }
    end
    return FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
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

    if not (FrameContainer and VerticalGroup and HorizontalGroup and TextWidget and Blitbuffer and Font) then
        return {
            _kind = "SettingsViewRoot",
            width = view_w,
            height = view_h,
            embedded = view.embedded == true,
            radius = theme.RADIUS,
            has_scrollbar = false,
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
            text = string.format("  第 %d / %d 页  ", view._sub_page, #view._sub_pages),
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
                background = Blitbuffer.COLOR_BLACK,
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
            background = Blitbuffer.COLOR_WHITE,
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
                background = Blitbuffer.COLOR_BLACK,
                dimen = { w = view_w, h = theme.BORDER_THIN },
            }
        end
    end

    root_group[#root_group + 1] = tab_row
    if LineWidget then
        root_group[#root_group + 1] = LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = { w = view_w, h = theme.BORDER_THICK },
        }
    end
    root_group[#root_group + 1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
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
            background = Blitbuffer.COLOR_BLACK,
            dimen = { w = view_w, h = theme.BORDER_THIN },
        }
    end
    root_group[#root_group + 1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        radius = theme.RADIUS,
        padding = 10,
        width = view_w,
        TextWidget:new{
            text = view.status_text or view.footer_hint,
            face = Font:getFace("smallinfofont", theme.scaleFont(13, ts)),
            max_width = math.max(100, view_w - 20),
        },
    }

    return FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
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
-- SettingsView Class & Locked Public Constants
-- ============================================================================

local SettingsView = FocusManagerBase:extend{
    _is_settings_view = true,
    covers_fullscreen = true,
    has_scrollbar = false,
}

SettingsView.PLUGIN_VERSION = "MangaAlpha KOReader 插件 v0.1.0"

SettingsView.PAGES = { "account", "display", "plugin" }
SettingsView.PAGE_LABELS = {
    account = "账户",
    display = "显示",
    plugin = "插件",
}

SettingsView.DENSITY_OPTIONS = {
    { key = "large", label = "大图 2列" },
    { key = "standard", label = "标准 3列" },
    { key = "compact", label = "紧凑 4列" },
}

SettingsView.TEXT_SCALE_OPTIONS = {
    { value = 1.0, label = "标准 1.0x" },
    { value = 1.15, label = "大号 1.15x" },
    { value = 1.30, label = "超大 1.30x" },
}

SettingsView.REFRESH_OPTIONS = {
    { value = 0, label = "关闭" },
    { value = 3, label = "每3页" },
    { value = 5, label = "每5页" },
    { value = 10, label = "每10页" },
}

local VALID_PAGES = {
    account = true,
    display = true,
    plugin = true,
}

local VALID_DENSITIES = {
    large = true,
    standard = true,
    compact = true,
}

function SettingsView:init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    if type(FocusManagerBase.init) == "function" then
        FocusManagerBase.init(self)
    end

    self._is_settings_view = true
    self._closed = false
    self._sub_page = 1
    self._sub_pages = {}
    self.rendered_texts = {}
    self.embedded = (self.embedded == true)
    self.covers_fullscreen = (not self.embedded)
    if self.show_top_actions == nil then
        self.show_top_actions = self.embedded
    else
        self.show_top_actions = (self.show_top_actions == true)
    end
    self.viewport_w = tonumber(self.viewport_w) or nil
    self.viewport_h = tonumber(self.viewport_h) or nil

    self.theme = Util.resolveTheme(self.theme)
    self.modal_sheet = Util.resolveModalSheet(self.modal_sheet)
    self.storage = self.storage or Storage
    self.usb_auth = self.usb_auth or UsbAuth
    self.launcher = self.launcher or Launcher
    self.screen = Util.resolveScreen(self)
    self.ui_manager = Util.resolveUIManager(self)
    self.device = self.device or Util.tryRequire("device")

    self.device_id = self:_resolveDeviceId()
    self.config = self:_loadConfigSafe()
    self.device_prefs = self:_extractDevicePrefs(self.config)
    self.text_scale = self.theme.clampTextScale(self.text_scale or self.device_prefs.text_scale or 1.0)

    local acc = type(self.account) == "table" and Util.copyTable(self.account) or {}
    if acc.username == nil then
        acc.username = self.username or (self.config.auth and self.config.auth.username) or nil
    end
    if acc.is_admin == nil then
        if self.is_admin ~= nil then
            acc.is_admin = self.is_admin == true
        elseif acc.isAdmin ~= nil then
            acc.is_admin = acc.isAdmin == true
        elseif self.config.auth then
            acc.is_admin = (self.config.auth.is_admin == true) or (self.config.auth.isAdmin == true)
        else
            acc.is_admin = false
        end
    end
    self.account = acc

    local initial_page = self.initial_page or self.page or "account"
    if not VALID_PAGES[initial_page] then
        initial_page = "account"
    end
    self.current_page = initial_page
    self.footer_hint = "所有本机显示偏好自动原子保存，不影响其他设备。"
    self.status_text = nil
    self.storage_usage = self:computeStorageUsage()

    self.metrics = self.theme.getScreenMetrics(self.screen)
    local view_w, view_h = self:_resolveViewportSize()
    local Geom = Util.tryRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ x = 0, y = 0, w = view_w, h = view_h }
    else
        self.dimen = { x = 0, y = 0, w = view_w, h = view_h }
    end

    self:_initKeyEvents()
    self:rebuild()
end

function SettingsView:_resolveViewportSize()
    local metrics = self.metrics or self.theme.getScreenMetrics(self.screen)
    local w = math.max(200, math.floor(tonumber(self.viewport_w) or metrics.w or 1072))
    local h = math.max(180, math.floor(tonumber(self.viewport_h) or metrics.h or 1448))
    return w, h
end

function SettingsView:setViewport(w, h)
    local next_w = tonumber(w)
    local next_h = tonumber(h)
    local changed = false
    if next_w and next_w > 0 and math.floor(next_w) ~= self.viewport_w then
        self.viewport_w = math.floor(next_w)
        changed = true
    end
    if next_h and next_h > 0 and math.floor(next_h) ~= self.viewport_h then
        self.viewport_h = math.floor(next_h)
        changed = true
    end
    if changed then
        self:rebuild()
    end
    return changed
end

function SettingsView:_initKeyEvents()
    local back_group = { "Back" }
    local pg_fwd_group = { "RPgFwd", "LPgFwd" }
    local pg_back_group = { "RPgBack", "LPgBack" }
    if type(self.device) == "table" and type(self.device.input) == "table"
        and type(self.device.input.group) == "table" then
        local grp = self.device.input.group
        if grp.Back then
            back_group = grp.Back
        end
        if grp.PgFwd then
            pg_fwd_group = grp.PgFwd
        end
        if grp.PgBack then
            pg_back_group = grp.PgBack
        end
    end
    self.key_events = self.key_events or {}
    self.key_events.Close = { { back_group } }
    self.key_events.NextSubPage = { { pg_fwd_group } }
    self.key_events.PrevSubPage = { { pg_back_group } }
end

function SettingsView:_resolveDeviceId()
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
    if type(self.device) == "table" and type(self.device.model) == "string" and self.device.model ~= "" then
        return self.device.model
    end
    return "default-device"
end

function SettingsView:_loadConfigSafe()
    if self.storage and type(self.storage.loadConfig) == "function" then
        local ok, cfg = pcall(self.storage.loadConfig, self.storage_opts)
        if ok and type(cfg) == "table" then
            return cfg
        end
    end
    return {
        auth = { server_url = "", api_key = "", insecure_tls = false },
        global = {},
        devices = {},
        series = {},
    }
end

function SettingsView:_extractDevicePrefs(cfg)
    local node = type(cfg) == "table"
        and type(cfg.devices) == "table"
        and type(cfg.devices[self.device_id]) == "table"
        and cfg.devices[self.device_id]
        or nil
    local raw = (node and type(node.device_prefs) == "table") and node.device_prefs or {}
    local prefs = Util.copyTable(raw)
    if not VALID_DENSITIES[prefs.grid_density] then
        prefs.grid_density = "standard"
    end
    if type(prefs.text_scale) ~= "number" then
        prefs.text_scale = 1.0
    end
    if prefs.auto_full_refresh_pages == nil then
        if prefs.shelf_full_refresh_every ~= nil then
            prefs.auto_full_refresh_pages = prefs.shelf_full_refresh_every
        else
            prefs.auto_full_refresh_pages = 5
        end
    end
    if prefs.shelf_full_refresh_every == nil then
        prefs.shelf_full_refresh_every = prefs.auto_full_refresh_pages
    end
    if prefs.exit_to_native == nil then
        prefs.exit_to_native = true
    end
    if prefs.lockscreen_manga_cover == nil then
        prefs.lockscreen_manga_cover = true
    end
    if prefs.keep_wifi_alive == nil then
        prefs.keep_wifi_alive = true
    end
    return prefs
end

function SettingsView:_getLauncherOpts()
    local opts = Util.copyTable(self.launcher_opts)
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do
            if opts[k] == nil then
                opts[k] = v
            end
        end
    end
    if opts.device == nil and self.device ~= nil then
        opts.device = self.device
    end
    if opts.storage == nil and self.storage ~= nil then
        opts.storage = self.storage
    end
    return opts
end

function SettingsView:_markDirty(refresh_mode)
    if self.embedded == true and type(self.on_dirty) == "function" then
        self.on_dirty(refresh_mode or "ui")
        return
    end
    if self.ui_manager and type(self.ui_manager.setDirty) == "function" then
        if refresh_mode == "full" then
            self.ui_manager:setDirty("all", "full")
        else
            self.ui_manager:setDirty(self, refresh_mode or "ui")
        end
    end
end

function SettingsView:_formatAccountDisplay()
    local name = self.account and self.account.username
    if type(name) ~= "string" or name == "" then
        local auth = type(self.config) == "table" and type(self.config.auth) == "table" and self.config.auth or nil
        if auth and type(auth.api_key) == "string" and auth.api_key ~= "" then
            return "已连接（API 密钥）"
        end
        return "未登录"
    end
    if self.account.is_admin == true then
        return name .. "（管理员）"
    end
    return name
end

function SettingsView:_recordText(text)
    if type(text) == "string" and text ~= "" then
        self.rendered_texts[#self.rendered_texts + 1] = text
    end
end

function SettingsView:_buildAccountBlocks(content_w)
    local blocks = {}
    local ts = self.text_scale
    local auth = type(self.config.auth) == "table" and self.config.auth or {}

    local server_display = Util.formatSafeServerUrl(auth.server_url)
    local account_display = self:_formatAccountDisplay()
    local version_display = SettingsView.PLUGIN_VERSION

    self:_recordText("服务器地址：" .. server_display)
    self:_recordText("当前账号：" .. account_display)
    self:_recordText("插件版本：" .. version_display)

    blocks[#blocks + 1] = {
        id = "account_server",
        widget = Util.makeInfoRowWidget("服务器地址", server_display, content_w, self.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }
    blocks[#blocks + 1] = {
        id = "account_user",
        widget = Util.makeInfoRowWidget("当前账号", account_display, content_w, self.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }
    blocks[#blocks + 1] = {
        id = "account_version",
        widget = Util.makeInfoRowWidget("插件版本", version_display, content_w, self.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }

    local insecure_flag = auth.insecure_tls == true
    local tls_label = "允许内网自签 HTTPS"
    self:_recordText(tls_label)
    local tls_row = self.theme.MonoToggleRow:new{
        label = tls_label,
        title = tls_label,
        text = tls_label,
        checked = insecure_flag,
        value = insecure_flag,
        width = content_w,
        text_scale = ts,
        show_parent = self,
        callback = function(next_val)
            local target = (type(next_val) == "boolean") and next_val or (self.config.auth.insecure_tls ~= true)
            self:toggleInsecureTls(target)
        end,
    }
    self._tls_toggle = tls_row
    blocks[#blocks + 1] = {
        id = "account_insecure_tls",
        widget = tls_row,
        estimated_h = math.floor(66 * ts),
        focus_rows = { { tls_row } },
    }

    local import_label = "扫描导入 mangaalpha.txt"
    self:_recordText(import_label)
    local import_btn = self.theme.MonoButton:new{
        text = import_label,
        width = content_w,
        bordersize = self.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:importUsbAuth()
        end,
    }
    self._usb_import_button = import_btn
    blocks[#blocks + 1] = {
        id = "account_usb_import",
        widget = import_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { import_btn } },
    }

    local switch_label = "切换服务器 / 重新登录"
    self:_recordText(switch_label)
    local switch_btn = self.theme.MonoButton:new{
        text = switch_label,
        width = content_w,
        bordersize = self.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:switchServer()
        end,
    }
    self._switch_server_button = switch_btn
    blocks[#blocks + 1] = {
        id = "account_switch_server",
        widget = switch_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { switch_btn } },
    }

    local logout_label = "退出登录"
    self:_recordText(logout_label)
    local logout_btn = self.theme.MonoButton:new{
        text = logout_label,
        width = content_w,
        bordersize = self.theme.BORDER_THICK,
        bold = true,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:logout(false)
        end,
    }
    self._logout_button = logout_btn
    blocks[#blocks + 1] = {
        id = "account_logout",
        widget = logout_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { logout_btn } },
    }

    return blocks
end

function SettingsView:_buildDisplayBlocks(content_w)
    local blocks = {}
    local ts = self.text_scale
    local prefs = self.device_prefs

    local density_chips = {}
    local density_w = math.floor((content_w - 36) / #SettingsView.DENSITY_OPTIONS)
    self:_recordText("书架网格密度")
    for i = 1, #SettingsView.DENSITY_OPTIONS do
        local opt = SettingsView.DENSITY_OPTIONS[i]
        local active = (prefs.grid_density == opt.key)
        self:_recordText(opt.label)
        density_chips[i] = self.theme.MonoChip:new{
            text = opt.label,
            selected = active,
            active = active,
            width = density_w,
            text_scale = ts,
            show_parent = self,
            callback = function()
                self:setDevicePref("grid_density", opt.key)
            end,
        }
    end
    blocks[#blocks + 1] = {
        id = "display_grid_density",
        widget = Util.makeChipGroupWidget("书架网格密度", density_chips, content_w, self.theme, ts),
        estimated_h = math.floor(96 * ts),
        focus_rows = { density_chips },
    }

    local scale_chips = {}
    local scale_w = math.floor((content_w - 36) / #SettingsView.TEXT_SCALE_OPTIONS)
    self:_recordText("界面字号缩放")
    for i = 1, #SettingsView.TEXT_SCALE_OPTIONS do
        local opt = SettingsView.TEXT_SCALE_OPTIONS[i]
        local active = Util.isApproxEqual(prefs.text_scale, opt.value)
        self:_recordText(opt.label)
        scale_chips[i] = self.theme.MonoChip:new{
            text = opt.label,
            selected = active,
            active = active,
            width = scale_w,
            text_scale = ts,
            show_parent = self,
            callback = function()
                self:setDevicePref("text_scale", opt.value)
            end,
        }
    end
    blocks[#blocks + 1] = {
        id = "display_text_scale",
        widget = Util.makeChipGroupWidget("界面字号缩放", scale_chips, content_w, self.theme, ts),
        estimated_h = math.floor(96 * ts),
        focus_rows = { scale_chips },
    }

    local refresh_chips = {}
    local refresh_w = math.floor((content_w - 44) / #SettingsView.REFRESH_OPTIONS)
    self:_recordText("书架自动全刷间隔")
    for i = 1, #SettingsView.REFRESH_OPTIONS do
        local opt = SettingsView.REFRESH_OPTIONS[i]
        local active = (tonumber(prefs.auto_full_refresh_pages) == opt.value)
        self:_recordText(opt.label)
        refresh_chips[i] = self.theme.MonoChip:new{
            text = opt.label,
            selected = active,
            active = active,
            width = refresh_w,
            text_scale = ts,
            show_parent = self,
            callback = function()
                self:setDevicePref("auto_full_refresh_pages", opt.value)
            end,
        }
    end
    blocks[#blocks + 1] = {
        id = "display_refresh_interval",
        widget = Util.makeChipGroupWidget("书架自动全刷间隔", refresh_chips, content_w, self.theme, ts),
        estimated_h = math.floor(96 * ts),
        focus_rows = { refresh_chips },
    }

    local lockscreen_label = "休眠锁屏显示当前漫画封面"
    local lockscreen_sub = "合盖自动展示当前在看漫画封面，退出插件无痕还原"
    local lockscreen_flag = prefs.lockscreen_manga_cover ~= false
    self:_recordText(lockscreen_label)
    self:_recordText(lockscreen_sub)
    local lockscreen_row = self.theme.MonoToggleRow:new{
        label = lockscreen_label,
        title = lockscreen_label,
        subtitle = lockscreen_sub,
        text = lockscreen_label,
        checked = lockscreen_flag,
        value = lockscreen_flag,
        width = content_w,
        text_scale = ts,
        show_parent = self,
        callback = function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (self.device_prefs.lockscreen_manga_cover == false)
            self:setDevicePref("lockscreen_manga_cover", target)
        end,
    }
    self._lockscreen_cover_toggle = lockscreen_row
    blocks[#blocks + 1] = {
        id = "display_lockscreen_cover",
        widget = lockscreen_row,
        estimated_h = math.floor(84 * ts),
        focus_rows = { { lockscreen_row } },
    }

    local full_refresh_label = "立即全刷清残影"
    self:_recordText(full_refresh_label)
    local full_refresh_btn = self.theme.MonoButton:new{
        text = full_refresh_label,
        width = content_w,
        bordersize = self.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:triggerFullRefresh()
        end,
    }
    self._full_refresh_button = full_refresh_btn
    blocks[#blocks + 1] = {
        id = "display_full_refresh",
        widget = full_refresh_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { full_refresh_btn } },
    }

    local clear_cache_label = "清理临时缓存"
    self:_recordText(clear_cache_label)
    local clear_cache_btn = self.theme.MonoButton:new{
        text = clear_cache_label,
        width = content_w,
        bordersize = self.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:clearTempCache()
        end,
    }
    self._display_clear_cache_button = clear_cache_btn
    blocks[#blocks + 1] = {
        id = "display_clear_cache",
        widget = clear_cache_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { clear_cache_btn } },
    }

    return blocks
end

function SettingsView:_buildPluginBlocks(content_w)
    local blocks = {}
    local ts = self.text_scale
    local prefs = self.device_prefs

    local launcher_opts = self:_getLauncherOpts()
    local nm_supported = self.launcher
        and type(self.launcher.isNickelMenuSupported) == "function"
        and self.launcher.isNickelMenuSupported(launcher_opts) == true
    self.nickelmenu_visible = nm_supported

    self._nm_install_button = nil
    self._nm_uninstall_button = nil
    self._exit_to_native_toggle = nil
    self._switch_koreader_button = nil

    if nm_supported then
        local nm_installed = type(self.launcher.isNickelMenuInstalled) == "function"
            and self.launcher.isNickelMenuInstalled(launcher_opts) == true
        local status_str = nm_installed and "当前状态：已安装 NickelMenu 直达入口" or "当前状态：未安装 NickelMenu 直达入口"
        self:_recordText("Kobo NickelMenu 直达入口")
        self:_recordText(status_str)
        blocks[#blocks + 1] = {
            id = "plugin_nickelmenu_header",
            widget = Util.makeSectionTitleWidget("Kobo NickelMenu 直达入口", status_str, content_w, self.theme, ts),
            estimated_h = math.floor(64 * ts),
            focus_rows = {},
        }

        if nm_installed then
            local uninstall_label = "卸载 NickelMenu 入口"
            self:_recordText(uninstall_label)
            local uninstall_btn = self.theme.MonoButton:new{
                text = uninstall_label,
                width = content_w,
                bordersize = self.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:uninstallNickelMenu()
                end,
            }
            self._nm_uninstall_button = uninstall_btn
            blocks[#blocks + 1] = {
                id = "plugin_nickelmenu_uninstall",
                widget = uninstall_btn,
                estimated_h = math.floor(62 * ts),
                focus_rows = { { uninstall_btn } },
            }
        else
            local install_label = "安装 NickelMenu 直达入口"
            self:_recordText(install_label)
            local install_btn = self.theme.MonoButton:new{
                text = install_label,
                width = content_w,
                bordersize = self.theme.BORDER_THICK,
                inverted = true,
                bold = true,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:installNickelMenu()
                end,
            }
            self._nm_install_button = install_btn
            blocks[#blocks + 1] = {
                id = "plugin_nickelmenu_install",
                widget = install_btn,
                estimated_h = math.floor(62 * ts),
                focus_rows = { { install_btn } },
            }
        end

        local exit_native_label = "直达模式退出返回 Kobo 原生界面"
        local exit_native_flag = prefs.exit_to_native ~= false
        self:_recordText(exit_native_label)
        local exit_toggle = self.theme.MonoToggleRow:new{
            label = exit_native_label,
            title = exit_native_label,
            text = exit_native_label,
            checked = exit_native_flag,
            value = exit_native_flag,
            width = content_w,
            text_scale = ts,
            show_parent = self,
            callback = function(next_val)
                local target = (type(next_val) == "boolean") and next_val or (self.device_prefs.exit_to_native == false)
                self:setDevicePref("exit_to_native", target)
            end,
        }
        self._exit_to_native_toggle = exit_toggle
        blocks[#blocks + 1] = {
            id = "plugin_exit_to_native",
            widget = exit_toggle,
            estimated_h = math.floor(64 * ts),
            focus_rows = { { exit_toggle } },
        }

        local is_direct = type(self.launcher.isDirectLaunch) == "function"
            and self.launcher.isDirectLaunch() == true
        if is_direct then
            local switch_kr_label = "切换到 KOReader"
            self:_recordText(switch_kr_label)
            local switch_kr_btn = self.theme.MonoButton:new{
                text = switch_kr_label,
                width = content_w,
                bordersize = self.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:exitToKoreader()
                end,
            }
            self._switch_koreader_button = switch_kr_btn
            blocks[#blocks + 1] = {
                id = "plugin_switch_koreader",
                widget = switch_kr_btn,
                estimated_h = math.floor(62 * ts),
                focus_rows = { { switch_kr_btn } },
            }
        end
    end

    local wifi_label = "阅读期间保持 Wi-Fi 不断连"
    local wifi_sub = "亮屏轻量保活防自动断网，休眠自动停用零耗电"
    local wifi_flag = prefs.keep_wifi_alive ~= false
    self:_recordText(wifi_label)
    self:_recordText(wifi_sub)
    local wifi_row = self.theme.MonoToggleRow:new{
        label = wifi_label,
        title = wifi_label,
        subtitle = wifi_sub,
        text = wifi_label,
        checked = wifi_flag,
        value = wifi_flag,
        width = content_w,
        text_scale = ts,
        show_parent = self,
        callback = function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (self.device_prefs.keep_wifi_alive == false)
            self:setDevicePref("keep_wifi_alive", target)
        end,
    }
    self._keep_wifi_alive_toggle = wifi_row
    blocks[#blocks + 1] = {
        id = "plugin_keep_wifi_alive",
        widget = wifi_row,
        estimated_h = math.floor(84 * ts),
        focus_rows = { { wifi_row } },
    }

    local usage = self.storage_usage or self:computeStorageUsage()
    local cache_summary = string.format(
        "%s（封面 %s · EPUB临时 %s）",
        Util.formatBytes(usage.cache_bytes),
        Util.formatBytes(usage.covers_bytes),
        Util.formatBytes(usage.epub_temp_bytes)
    )
    local downloads_summary = string.format(
        "%s（独立保留，不受清缓存影响）",
        Util.formatBytes(usage.downloads_bytes)
    )
    self:_recordText("临时缓存 (cache)：" .. cache_summary)
    self:_recordText("离线下载 (downloads)：" .. downloads_summary)

    blocks[#blocks + 1] = {
        id = "plugin_storage_cache",
        widget = Util.makeInfoRowWidget("临时缓存 (cache)", cache_summary, content_w, self.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }
    blocks[#blocks + 1] = {
        id = "plugin_storage_downloads",
        widget = Util.makeInfoRowWidget("离线下载 (downloads)", downloads_summary, content_w, self.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }

    local quick_clear_label = "清理临时缓存"
    self:_recordText(quick_clear_label)
    local quick_clear_btn = self.theme.MonoButton:new{
        text = quick_clear_label,
        width = content_w,
        bordersize = self.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:clearTempCache()
        end,
    }
    self._plugin_clear_cache_button = quick_clear_btn
    blocks[#blocks + 1] = {
        id = "plugin_clear_cache",
        widget = quick_clear_btn,
        estimated_h = math.floor(62 * ts),
        focus_rows = { { quick_clear_btn } },
    }

    local diag_label = "一键上传脱敏诊断日志"
    self:_recordText(diag_label)
    local diag_btn = self.theme.MonoButton:new{
        text = diag_label,
        width = content_w,
        bordersize = self.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = self,
        callback = function()
            self:uploadDiagReport()
        end,
    }
    self._upload_diag_button = diag_btn
    blocks[#blocks + 1] = {
        id = "plugin_upload_diag",
        widget = diag_btn,
        estimated_h = math.floor(62 * ts),
        focus_rows = { { diag_btn } },
    }

    return blocks
end

function SettingsView:_paginateBlocks(blocks, body_h)
    local pages = {}
    local cur_page = {}
    local cur_h = 0
    local budget = math.max(120, body_h)

    for i = 1, #blocks do
        local blk = blocks[i]
        local h = tonumber(blk.estimated_h) or 64
        if type(blk.widget) == "table" and type(blk.widget.getSize) == "function" then
            local ok_sz, wsz = pcall(blk.widget.getSize, blk.widget)
            if ok_sz and type(wsz) == "table" and tonumber(wsz.h) and wsz.h > h then
                h = math.ceil(wsz.h)
            end
        end
        if #cur_page > 0 and (cur_h + h) > budget then
            pages[#pages + 1] = cur_page
            cur_page = { blk }
            cur_h = h
        else
            cur_page[#cur_page + 1] = blk
            cur_h = cur_h + h
        end
    end
    if #cur_page > 0 then
        pages[#pages + 1] = cur_page
    end
    if #pages == 0 then
        pages[1] = {}
    end
    return pages
end

function SettingsView:rebuild()
    self.metrics = self.theme.getScreenMetrics(self.screen)
    local view_w, view_h = self:_resolveViewportSize()
    if self.theme.newGeom then
        local ox = self.dimen and self.dimen.x or 0
        local oy = self.dimen and self.dimen.y or 0
        self.dimen = self.theme.newGeom(ox, oy, view_w, view_h)
    else
        self.dimen = {
            x = self.dimen and self.dimen.x or 0,
            y = self.dimen and self.dimen.y or 0,
            w = view_w,
            h = view_h,
        }
    end

    self.rendered_texts = {}
    local ts = self.text_scale
    local pad = 16
    local content_w = math.max(200, view_w - pad * 2)

    if self.embedded then
        self._back_button = nil
        self._header_widget = nil
    else
        local back_fn = function()
            self:onClose()
        end
        self._back_button = self.theme.MonoButton:new{
            text = "← 返回",
            bordersize = self.theme.BORDER_THIN,
            text_scale = ts,
            show_parent = self,
            callback = back_fn,
        }
        self._header_widget = self.theme.MonoHeader:new{
            title = "设置",
            left_text = "← 返回",
            left_button = self._back_button,
            on_back = back_fn,
            back_callback = back_fn,
            width = view_w,
            text_scale = ts,
            show_parent = self,
        }
        self:_recordText("设置")
    end

    if self.show_top_actions then
        local action_gap = 12
        local left_w = math.max(80, math.floor((content_w - action_gap) / 2))
        local right_w = math.max(80, content_w - action_gap - left_w)
        local action_h = math.max(
            44,
            math.floor(48 * ts + 0.5),
            self.theme.lineHeight and (self.theme.lineHeight(self.theme.scaleFont(16, ts), true) + 18) or 0
        )
        local search_label = "搜索漫画"
        local exit_label = "退出 MangaAlpha"
        self:_recordText(search_label)
        self:_recordText(exit_label)
        self._search_action_button = self.theme.MonoButton:new{
            text = search_label,
            width = left_w,
            height = action_h,
            bordersize = self.theme.BORDER_THIN,
            bold = true,
            text_scale = ts,
            show_parent = self,
            callback = function()
                if type(self.on_open_search) == "function" then
                    self.on_open_search(self)
                end
            end,
        }
        self._exit_app_button = self.theme.MonoButton:new{
            text = exit_label,
            width = right_w,
            height = action_h,
            bordersize = self.theme.BORDER_THICK,
            bold = true,
            text_scale = ts,
            show_parent = self,
            callback = function()
                if type(self.on_exit_app) == "function" then
                    self.on_exit_app(self)
                end
            end,
        }
        self._action_buttons = { self._search_action_button, self._exit_app_button }
    else
        self._search_action_button = nil
        self._exit_app_button = nil
        self._action_buttons = nil
    end

    self._tab_buttons = {}
    local n_tabs = #SettingsView.PAGES
    local base_tab_w = math.floor(view_w / n_tabs)
    local tab_rem = view_w - base_tab_w * n_tabs
    for i = 1, n_tabs do
        local page_key = SettingsView.PAGES[i]
        local label = SettingsView.PAGE_LABELS[page_key]
        local is_active = (self.current_page == page_key)
        self:_recordText(label)
        self._tab_buttons[i] = self.theme.MonoButton:new{
            text = label,
            inverted = is_active,
            selected = is_active,
            active = is_active,
            bold = is_active,
            width = base_tab_w + (i <= tab_rem and 1 or 0),
            bordersize = self.theme.BORDER_THIN,
            text_scale = ts,
            show_parent = self,
            callback = function()
                self:setPage(page_key)
            end,
        }
    end

    local blocks
    if self.current_page == "account" then
        blocks = self:_buildAccountBlocks(content_w)
    elseif self.current_page == "display" then
        blocks = self:_buildDisplayBlocks(content_w)
    else
        blocks = self:_buildPluginBlocks(content_w)
    end
    self._all_page_blocks = blocks

    local header_h = self._header_widget
        and (Util.measureWidgetHeight(self._header_widget, math.floor(56 * ts)) + self.theme.BORDER_THIN) or 0
    local actions_h = 0
    if self._action_buttons and #self._action_buttons > 0 then
        actions_h = Util.measureWidgetHeight(self._action_buttons[1], math.floor(48 * ts)) + 16 + self.theme.BORDER_THIN
    end
    local tab_h = (self._tab_buttons[1]
        and Util.measureWidgetHeight(self._tab_buttons[1], math.floor(44 * ts))
        or math.floor(44 * ts)) + self.theme.BORDER_THICK
    local footer_lh = self.theme.lineHeight and self.theme.lineHeight(self.theme.scaleFont(13, ts), false)
        or math.ceil(self.theme.scaleFont(13, ts) * 1.4)
    local footer_h = footer_lh + 20 + self.theme.BORDER_THIN
    local body_pad_v = 24
    local chrome_h = header_h + actions_h + tab_h + footer_h + body_pad_v
    local avail_body_h = math.max(120, view_h - chrome_h)
    self._sub_pages = self:_paginateBlocks(blocks, avail_body_h)
    if #self._sub_pages > 1 then
        local pager_reserve = math.max(46, math.floor(52 * ts))
        self._sub_pages = self:_paginateBlocks(blocks, math.max(120, avail_body_h - pager_reserve))
    end
    if self._sub_page < 1 then
        self._sub_page = 1
    elseif self._sub_page > #self._sub_pages then
        self._sub_page = #self._sub_pages
    end

    if #self._sub_pages > 1 then
        self._sub_pager_buttons = {
            prev = self.theme.MonoButton:new{
                text = "上一页",
                enabled = self._sub_page > 1,
                bordersize = self.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:onPrevSubPage()
                end,
            },
            next = self.theme.MonoButton:new{
                text = "下一页",
                enabled = self._sub_page < #self._sub_pages,
                bordersize = self.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = self,
                callback = function()
                    self:onNextSubPage()
                end,
            },
        }
    else
        self._sub_pager_buttons = nil
    end

    local visible_blocks = self._sub_pages[self._sub_page] or {}
    self._visible_blocks = visible_blocks
    self:_recordText(self.status_text or self.footer_hint)
    self[1] = Util.buildRootTree(self, visible_blocks)
    self.layout = self:getFocusLayout()
    if type(self.on_rebuild) == "function" then
        self.on_rebuild(self)
    end
end

-- ============================================================================
-- Public Testable Actions & Lifecycle Methods
-- ============================================================================

function SettingsView:setPage(page_key)
    if not VALID_PAGES[page_key] then
        return false, "invalid_page"
    end
    self.current_page = page_key
    self._sub_page = 1
    if page_key == "plugin" then
        self.storage_usage = self:computeStorageUsage()
    end
    self:rebuild()
    self:_markDirty("ui")
    return true
end

function SettingsView:onNextSubPage()
    if self._sub_page < #self._sub_pages then
        self._sub_page = self._sub_page + 1
        self:rebuild()
        self:_markDirty("ui")
    end
    return true
end

function SettingsView:onPrevSubPage()
    if self._sub_page > 1 then
        self._sub_page = self._sub_page - 1
        self:rebuild()
        self:_markDirty("ui")
    end
    return true
end

function SettingsView:onPrevPage()
    return self:onPrevSubPage()
end

function SettingsView:onNextPage()
    return self:onNextSubPage()
end

-- INVARIANT(§1.4): Device/display prefs write ONLY to cfg.devices[device_id].device_prefs, never cfg.global.
function SettingsView:setDevicePref(key, value)
    if type(key) ~= "string" or key == "" then
        return false, "invalid_pref_key"
    end

    local norm_val = value
    if key == "grid_density" then
        if not VALID_DENSITIES[value] then
            return false, "invalid_grid_density"
        end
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
    elseif key == "exit_to_native" or key == "lockscreen_manga_cover" or key == "keep_wifi_alive" then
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
        self.status_text = "保存本机设置失败：" .. Util.sanitizeUiText(err, self.diag, cfg.auth)
        self:rebuild()
        return false, err
    end

    self.config = cfg
    self.device_prefs = self:_extractDevicePrefs(cfg)
    if key == "text_scale" then
        self.text_scale = norm_val
    end
    self.status_text = "已保存本机显示偏好"
    self:rebuild()
    self:_markDirty("ui")

    if key == "lockscreen_manga_cover" then
        if type(self.on_lockscreen_cover_toggled) == "function" then
            self.on_lockscreen_cover_toggled(norm_val)
        elseif norm_val == false
            and type(self.plugin) == "table"
            and type(self.plugin.restoreLockscreenCover) == "function" then
            pcall(self.plugin.restoreLockscreenCover, self.plugin)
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
        self.status_text = "保存 HTTPS 选项失败：" .. Util.sanitizeUiText(err, self.diag, self.config.auth)
        self:rebuild()
        return false, err
    end

    self.config = self:_loadConfigSafe()
    if self.api_client and type(self.api_client.setInsecureTls) == "function" then
        self.api_client:setInsecureTls(next_val)
    end
    self.status_text = next_val and "已允许内网自签 HTTPS" or "已关闭内网自签 HTTPS"
    self:rebuild()
    self:_markDirty("ui")
    return true, nil
end

function SettingsView:importUsbAuth()
    if not self.usb_auth or type(self.usb_auth.scanAndImport) ~= "function" then
        return { imported = false, error = "usb_auth_unavailable" }
    end

    local scan_opts = Util.copyTable(self.usb_auth_opts)
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do
            if scan_opts[k] == nil then
                scan_opts[k] = v
            end
        end
    end
    scan_opts.storage = self.storage
    if scan_opts.plugin_dir == nil and self.plugin_dir ~= nil then
        scan_opts.plugin_dir = self.plugin_dir
    end

    local res = self.usb_auth.scanAndImport(scan_opts)
    if type(res) == "table" and res.imported and type(res.auth) == "table" then
        self.config = self:_loadConfigSafe()
        if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
            self.api_client:applyAuthConfig(res.auth)
        end
        if res.removed then
            self.status_text = "已导入 mangaalpha.txt 并销毁原文件"
        else
            self.status_text = "已导入 mangaalpha.txt（请手动移除原文件）"
        end
        self:rebuild()
        self:_markDirty("ui")
        if type(self.on_auth_changed) == "function" then
            self.on_auth_changed("usb_import", Util.copyTable(self.config.auth))
        end
    else
        local reason = type(res) == "table" and res.error or "not_found"
        self.status_text = "未找到有效配对文件（" .. Util.sanitizeUiText(reason, self.diag, self.config.auth) .. "）"
        self:rebuild()
        self:_markDirty("ui")
    end
    return res
end

function SettingsView:_bestEffortFlushOutbox(on_done)
    local finished = false
    local function finish(ok, summary)
        if finished then
            return
        end
        finished = true
        on_done(ok == true, summary)
    end

    if self.api_client and type(self.api_client.flushProgressOutbox) == "function" then
        local ok_call, call_err = pcall(
            self.api_client.flushProgressOutbox,
            self.api_client,
            self.storage,
            self.storage_opts,
            function(flush_ok, summary)
                finish(flush_ok, summary)
            end
        )
        if not ok_call then
            finish(false, call_err)
        end
    else
        finish(false, nil)
    end
end

function SettingsView:switchServer(cb)
    self:_bestEffortFlushOutbox(function(flushed, summary)
        if type(self.on_switch_server) == "function" then
            self.on_switch_server({
                reason = "switch_server",
                flushed = flushed,
                summary = summary,
            })
        end
        if type(cb) == "function" then
            cb(true, { flushed = flushed, summary = summary })
        end
    end)
    return true
end

function SettingsView:logout(confirmed, cb)
    if confirmed ~= true then
        local dlg = self.modal_sheet.showConfirm({
            title = "退出登录",
            text = "退出登录前将尝试回传离线阅读进度，确认退出吗？",
            message = "退出登录前将尝试回传离线阅读进度，确认退出吗？",
            confirm_text = "确认退出",
            cancel_text = "取消",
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
        if self.api_client and type(self.api_client.setApiKey) == "function" then
            self.api_client:setApiKey("")
        end
        self.account.username = nil
        self.account.is_admin = false
        self.status_text = ok and "已退出登录" or ("退出登录失败：" .. Util.sanitizeUiText(err, self.diag, self.config.auth))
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

function SettingsView:triggerFullRefresh()
    self.status_text = "已执行全屏刷新清除残影"
    self:rebuild()
    self:_markDirty("full")
    if type(self.on_full_refresh) == "function" then
        self.on_full_refresh("full")
    end
    return true
end

-- INVARIANT(§1.4): Clear volatile cache/ ONLY via Storage.clearTempCache; NEVER touch downloads/ or state/.
function SettingsView:clearTempCache()
    local res = self.storage.clearTempCache(self.storage_opts)
    self.storage_usage = self:computeStorageUsage()
    if type(res) == "table" and res.ok then
        self.status_text = string.format(
            "已清理临时缓存：释放 %s（%d 个文件）",
            Util.formatBytes(res.freed_bytes or 0),
            tonumber(res.removed_files) or 0
        )
    else
        local err = type(res) == "table" and res.error or "clear_cache_failed"
        self.status_text = "清理临时缓存失败：" .. Util.sanitizeUiText(err, self.diag, self.config.auth)
    end
    self:rebuild()
    self:_markDirty("ui")
    if type(self.on_cache_cleared) == "function" then
        self.on_cache_cleared(res)
    end
    return res
end

function SettingsView:installNickelMenu()
    if not self.launcher or type(self.launcher.installNickelMenu) ~= "function" then
        return false, "launcher_unavailable"
    end
    local ok, err = self.launcher.installNickelMenu(self:_getLauncherOpts())
    if ok then
        self.status_text = "已安装 Kobo NickelMenu 直达入口（重启 Kobo 后生效）"
    else
        self.status_text = "安装 NickelMenu 入口失败：" .. Util.sanitizeUiText(err, self.diag, self.config.auth)
    end
    self:rebuild()
    self:_markDirty("ui")
    return ok, err
end

function SettingsView:uninstallNickelMenu()
    if not self.launcher or type(self.launcher.uninstallNickelMenu) ~= "function" then
        return false, "launcher_unavailable"
    end
    local ok, err = self.launcher.uninstallNickelMenu(self:_getLauncherOpts())
    if ok then
        self.status_text = "已卸载 Kobo NickelMenu 直达入口"
    else
        self.status_text = "卸载 NickelMenu 入口失败：" .. Util.sanitizeUiText(err, self.diag, self.config.auth)
    end
    self:rebuild()
    self:_markDirty("ui")
    return ok, err
end

function SettingsView:exitToKoreader()
    if self.launcher and type(self.launcher.resolveExitAction) == "function" then
        self.launcher.resolveExitAction({ switch_to_koreader = true })
    end
    if type(self.on_exit_to_koreader) == "function" then
        self.on_exit_to_koreader()
    end
    return true
end

function SettingsView:computeStorageUsage()
    local empty = {
        covers_bytes = 0,
        covers_files = 0,
        epub_temp_bytes = 0,
        epub_temp_files = 0,
        cache_bytes = 0,
        cache_files = 0,
        downloads_bytes = 0,
        downloads_files = 0,
    }
    if not self.storage or type(self.storage.getZones) ~= "function" then
        return empty
    end
    local ok_zones, zones = pcall(self.storage.getZones, self.storage_opts)
    if not ok_zones or type(zones) ~= "table" then
        return empty
    end
    local covers_b, covers_f = Util.measureDir(zones.covers)
    local epub_b, epub_f = Util.measureDir(zones.epub_temp)
    local cache_b, cache_f = Util.measureDir(zones.cache)
    local dl_b, dl_f = Util.measureDir(zones.downloads)
    return {
        covers_bytes = covers_b,
        covers_files = covers_f,
        epub_temp_bytes = epub_b,
        epub_temp_files = epub_f,
        cache_bytes = cache_b,
        cache_files = cache_f,
        downloads_bytes = dl_b,
        downloads_files = dl_f,
    }
end

function SettingsView:uploadDiagReport(cb)
    if not self.diag or type(self.diag.uploadNow) ~= "function" then
        self.status_text = "诊断日志模块不可用"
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
                self.status_text = "脱敏诊断日志上传成功"
            else
                local safe_err = Util.sanitizeUiText(resp_or_err or "upload_failed", self.diag, self.config.auth)
                self.status_text = "诊断日志上传失败：" .. safe_err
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

function SettingsView:getSize()
    local view_w, view_h = self:_resolveViewportSize()
    if self.theme and type(self.theme.newGeom) == "function" then
        return self.theme.newGeom(0, 0, view_w, view_h)
    end
    return { x = 0, y = 0, w = view_w, h = view_h }
end

function SettingsView:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local view_w, view_h = self:_resolveViewportSize()
    if self.theme and type(self.theme.newGeom) == "function" then
        self.dimen = self.theme.newGeom(rx, ry, view_w, view_h)
    else
        self.dimen = { x = rx, y = ry, w = view_w, h = view_h }
    end

    if type(self[1]) == "table" and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, rx, ry)
        return
    end

    -- Pure-Lua / offline fallback painter: paints layout and records child dimens for gesture hit-testing.
    local theme = self.theme
    local ts = self.text_scale
    local pad_x = 16
    local cur_y = ry

    if theme.paintRect then
        theme.paintRect(bb, rx, ry, view_w, view_h, theme.WHITE)
    end

    if not self.embedded and self._header_widget and type(self._header_widget.paintTo) == "function" then
        local hdr_h = Util.measureWidgetHeight(self._header_widget, math.floor(56 * ts))
        self._header_widget:paintTo(bb, rx, cur_y)
        cur_y = cur_y + hdr_h
        if theme.paintRect then
            theme.paintRect(bb, rx, cur_y, view_w, theme.BORDER_THIN, theme.BLACK)
        end
        cur_y = cur_y + theme.BORDER_THIN
    end

    if self.show_top_actions and type(self._action_buttons) == "table" and #self._action_buttons > 0 then
        local gap = 12
        local btn_h = Util.measureWidgetHeight(self._action_buttons[1], math.floor(48 * ts))
        local bx = rx + pad_x
        local by = cur_y + 8
        for i = 1, #self._action_buttons do
            local btn = self._action_buttons[i]
            local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = 160, h = btn_h }
            if type(btn.paintTo) == "function" then
                btn:paintTo(bb, bx, by)
            end
            if not btn.dimen or btn.dimen.x ~= bx or btn.dimen.y ~= by then
                btn.dimen = theme.newGeom and theme.newGeom(bx, by, bsz.w, bsz.h) or { x = bx, y = by, w = bsz.w, h = bsz.h }
            end
            bx = bx + bsz.w + gap
        end
        cur_y = by + btn_h + 8
        if theme.paintRect then
            theme.paintRect(bb, rx, cur_y, view_w, theme.BORDER_THIN, theme.BLACK)
        end
        cur_y = cur_y + theme.BORDER_THIN
    end

    if type(self._tab_buttons) == "table" and #self._tab_buttons > 0 then
        local tab_h = Util.measureWidgetHeight(self._tab_buttons[1], math.floor(44 * ts))
        local tx = rx
        for i = 1, #self._tab_buttons do
            local tbtn = self._tab_buttons[i]
            local tsz = type(tbtn.getSize) == "function" and tbtn:getSize() or { w = math.floor(view_w / #self._tab_buttons), h = tab_h }
            if type(tbtn.paintTo) == "function" then
                tbtn:paintTo(bb, tx, cur_y)
            end
            if not tbtn.dimen or tbtn.dimen.x ~= tx or tbtn.dimen.y ~= cur_y then
                tbtn.dimen = theme.newGeom and theme.newGeom(tx, cur_y, tsz.w, tsz.h) or { x = tx, y = cur_y, w = tsz.w, h = tsz.h }
            end
            tx = tx + tsz.w
        end
        cur_y = cur_y + tab_h
        if theme.paintRect then
            theme.paintRect(bb, rx, cur_y, view_w, theme.BORDER_THICK, theme.BLACK)
        end
        cur_y = cur_y + theme.BORDER_THICK
    end

    cur_y = cur_y + 12
    local content_w = math.max(100, view_w - pad_x * 2)
    local visible = self._visible_blocks or {}
    for i = 1, #visible do
        local blk = visible[i]
        local w = blk.widget
        local bh = tonumber(blk.estimated_h) or 64
        if type(w) == "table" and type(w.paintTo) == "function" then
            bh = Util.measureWidgetHeight(w, bh)
            w:paintTo(bb, rx + pad_x, cur_y)
        elseif type(w) == "table" and w._kind == "ChipGroup" and type(w.chips) == "table" then
            if theme.paintBorder then
                theme.paintBorder(bb, rx + pad_x, cur_y, content_w, bh, theme.BORDER_THIN, theme.BLACK)
            end
            if theme.paintText then
                theme.paintText(bb, rx + pad_x + 10, cur_y + 6, content_w - 20, 24, w.title or "", theme.scaleFont(15, ts), {
                    fg = theme.BLACK,
                    bg = theme.WHITE,
                    bold = true,
                    align = "left",
                })
            end
            local cx = rx + pad_x + 10
            local cy = cur_y + 34
            for j = 1, #w.chips do
                local chip = w.chips[j]
                local csz = type(chip.getSize) == "function" and chip:getSize() or { w = 100, h = 36 }
                if type(chip.paintTo) == "function" then
                    chip:paintTo(bb, cx, cy)
                end
                if not chip.dimen or chip.dimen.x ~= cx or chip.dimen.y ~= cy then
                    chip.dimen = theme.newGeom and theme.newGeom(cx, cy, csz.w, csz.h) or { x = cx, y = cy, w = csz.w, h = csz.h }
                end
                cx = cx + csz.w + 8
            end
        elseif type(w) == "table" and theme.paintText then
            theme.paintText(bb, rx + pad_x + 8, cur_y, content_w - 16, bh, w.text or "", theme.scaleFont(15, ts), {
                fg = theme.BLACK,
                bg = theme.WHITE,
                align = "left",
            })
        end
        cur_y = cur_y + bh + 6
    end

    if #self._sub_pages > 1 and self._sub_pager_buttons then
        local prev_btn = self._sub_pager_buttons.prev
        local next_btn = self._sub_pager_buttons.next
        local px = rx + pad_x
        if prev_btn then
            local psz = type(prev_btn.getSize) == "function" and prev_btn:getSize() or { w = 100, h = 40 }
            if type(prev_btn.paintTo) == "function" then
                prev_btn:paintTo(bb, px, cur_y)
            end
            if not prev_btn.dimen or prev_btn.dimen.x ~= px or prev_btn.dimen.y ~= cur_y then
                prev_btn.dimen = theme.newGeom and theme.newGeom(px, cur_y, psz.w, psz.h) or { x = px, y = cur_y, w = psz.w, h = psz.h }
            end
            px = px + psz.w + 24
        end
        if next_btn then
            local nsz = type(next_btn.getSize) == "function" and next_btn:getSize() or { w = 100, h = 40 }
            if type(next_btn.paintTo) == "function" then
                next_btn:paintTo(bb, px, cur_y)
            end
            if not next_btn.dimen or next_btn.dimen.x ~= px or next_btn.dimen.y ~= cur_y then
                next_btn.dimen = theme.newGeom and theme.newGeom(px, cur_y, nsz.w, nsz.h) or { x = px, y = cur_y, w = nsz.w, h = nsz.h }
            end
        end
    end
end

function SettingsView:_dispatchGesture(ev, is_hold)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end

    if not self.embedded and self._header_widget then
        if Util.rectContainsPoint(self._header_widget.dimen, ev.pos) then
            local fn = is_hold and self._header_widget.onHold or self._header_widget.onTap
            if type(fn) == "function" and fn(self._header_widget, ev) then
                return true
            end
        end
        if self._back_button and Util.invokeWidgetGesture(self._back_button, ev, is_hold) then
            return true
        end
    end

    if type(self._action_buttons) == "table" then
        for i = 1, #self._action_buttons do
            if Util.invokeWidgetGesture(self._action_buttons[i], ev, is_hold) then
                return true
            end
        end
    end

    if type(self._tab_buttons) == "table" then
        for i = 1, #self._tab_buttons do
            if Util.invokeWidgetGesture(self._tab_buttons[i], ev, is_hold) then
                return true
            end
        end
    end

    local visible = self._visible_blocks or {}
    for i = 1, #visible do
        local blk = visible[i]
        local frows = blk.focus_rows
        if type(frows) == "table" then
            for r = 1, #frows do
                local row = frows[r]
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

    if self._sub_pager_buttons then
        if self._sub_pager_buttons.prev and Util.invokeWidgetGesture(self._sub_pager_buttons.prev, ev, is_hold) then
            return true
        end
        if self._sub_pager_buttons.next and Util.invokeWidgetGesture(self._sub_pager_buttons.next, ev, is_hold) then
            return true
        end
    end

    return false
end

function SettingsView:onTap(ges, maybe_ges)
    return self:_dispatchGesture(Util.extractGesture(ges, maybe_ges), false)
end

-- INVARIANT(§1.6): KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function SettingsView:onTapSelect(arg, ges)
    return self:onTap(Util.extractGesture(arg, ges))
end

function SettingsView:onHold(ges, maybe_ges)
    return self:_dispatchGesture(Util.extractGesture(ges, maybe_ges), true)
end

function SettingsView:onHoldSelect(arg, ges)
    return self:onHold(Util.extractGesture(arg, ges))
end

function SettingsView:getFocusLayout()
    local rows = {}

    if not self.embedded then
        local before_hdr = #rows
        if self._header_widget and type(self._header_widget.getFocusLayout) == "function" then
            Util.appendNonEmptyRows(rows, self._header_widget:getFocusLayout())
        elseif self._header_widget and self._header_widget.back_button then
            rows[#rows + 1] = { self._header_widget.back_button }
        end
        if #rows == before_hdr and self._back_button then
            rows[#rows + 1] = { self._back_button }
        end
    end

    if self.show_top_actions and type(self._action_buttons) == "table" and #self._action_buttons > 0 then
        local action_row = {}
        for i = 1, #self._action_buttons do
            action_row[#action_row + 1] = self._action_buttons[i]
        end
        if #action_row > 0 then
            rows[#rows + 1] = action_row
        end
    end

    if type(self._tab_buttons) == "table" and #self._tab_buttons > 0 then
        local tab_row = {}
        for i = 1, #self._tab_buttons do
            tab_row[#tab_row + 1] = self._tab_buttons[i]
        end
        if #tab_row > 0 then
            rows[#rows + 1] = tab_row
        end
    end

    local visible = self._visible_blocks or {}
    for i = 1, #visible do
        Util.appendNonEmptyRows(rows, visible[i].focus_rows)
    end

    if self._sub_pager_buttons then
        local pager_row = {}
        if self._sub_pager_buttons.prev then
            pager_row[#pager_row + 1] = self._sub_pager_buttons.prev
        end
        if self._sub_pager_buttons.next then
            pager_row[#pager_row + 1] = self._sub_pager_buttons.next
        end
        if #pager_row > 0 then
            rows[#rows + 1] = pager_row
        end
    end

    return rows
end

function SettingsView:onClose()
    if self._active_dialog and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self._active_dialog)
        self._active_dialog = nil
    end
    self:onCloseWidget()
    if not self.embedded and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self)
    end
    if not self._close_notified then
        self._close_notified = true
        if type(self.on_back) == "function" then
            self.on_back(self)
        elseif type(self.on_close) == "function" then
            self.on_close(self)
        end
    end
    return true
end

function SettingsView:onCloseWidget()
    self._closed = true
end

return SettingsView
