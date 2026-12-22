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
    return nil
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
        RADIUS = type(mod.RADIUS) ~= "nil" and mod.RADIUS or 0,
        BORDER_THIN = type(mod.BORDER_THIN) ~= "nil" and mod.BORDER_THIN or 1,
        BORDER_THICK = type(mod.BORDER_THICK) ~= "nil" and mod.BORDER_THICK or 2,
        BLACK = type(mod.BLACK) ~= "nil" and mod.BLACK or "#000000",
        WHITE = type(mod.WHITE) ~= "nil" and mod.WHITE or "#FFFFFF",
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
-- Section Block Constructors (Account / Display / Plugin)
-- ============================================================================

local function buildAccountBlocks(view, content_w)
    local blocks = {}
    local ts = view.text_scale
    local auth = type(view.config.auth) == "table" and view.config.auth or {}

    local server_display = Util.formatSafeServerUrl(auth.server_url)
    local account_display = view:_formatAccountDisplay()
    local version_display = view.PLUGIN_VERSION

    view:_recordText("服务器地址：" .. server_display)
    view:_recordText("当前账号：" .. account_display)
    view:_recordText("插件版本：" .. version_display)

    blocks[#blocks + 1] = {
        id = "account_server",
        widget = Util.makeInfoRowWidget("服务器地址", server_display, content_w, view.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }
    blocks[#blocks + 1] = {
        id = "account_user",
        widget = Util.makeInfoRowWidget("当前账号", account_display, content_w, view.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }
    blocks[#blocks + 1] = {
        id = "account_version",
        widget = Util.makeInfoRowWidget("插件版本", version_display, content_w, view.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }

    local insecure_flag = auth.insecure_tls == true
    local tls_label = "允许内网自签 HTTPS"
    view:_recordText(tls_label)
    local tls_row = view.theme.MonoToggleRow:new{
        label = tls_label,
        title = tls_label,
        text = tls_label,
        checked = insecure_flag,
        value = insecure_flag,
        width = content_w,
        text_scale = ts,
        show_parent = view,
        callback = function(next_val)
            local target = (type(next_val) == "boolean") and next_val or (view.config.auth.insecure_tls ~= true)
            view:toggleInsecureTls(target)
        end,
    }
    view._tls_toggle = tls_row
    blocks[#blocks + 1] = {
        id = "account_insecure_tls",
        widget = tls_row,
        estimated_h = math.floor(66 * ts),
        focus_rows = { { tls_row } },
    }

    local import_label = "扫描导入 mangaalpha.txt"
    view:_recordText(import_label)
    local import_btn = view.theme.MonoButton:new{
        text = import_label,
        width = content_w,
        bordersize = view.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:importUsbAuth()
        end,
    }
    view._usb_import_button = import_btn
    blocks[#blocks + 1] = {
        id = "account_usb_import",
        widget = import_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { import_btn } },
    }

    local switch_label = "切换服务器 / 重新登录"
    view:_recordText(switch_label)
    local switch_btn = view.theme.MonoButton:new{
        text = switch_label,
        width = content_w,
        bordersize = view.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:switchServer()
        end,
    }
    view._switch_server_button = switch_btn
    blocks[#blocks + 1] = {
        id = "account_switch_server",
        widget = switch_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { switch_btn } },
    }

    local logout_label = "退出登录"
    view:_recordText(logout_label)
    local logout_btn = view.theme.MonoButton:new{
        text = logout_label,
        width = content_w,
        bordersize = view.theme.BORDER_THICK,
        bold = true,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:logout(false)
        end,
    }
    view._logout_button = logout_btn
    blocks[#blocks + 1] = {
        id = "account_logout",
        widget = logout_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { logout_btn } },
    }

    return blocks
end

local function buildDisplayBlocks(view, content_w)
    local blocks = {}
    local ts = view.text_scale
    local prefs = view.device_prefs

    local density_chips = {}
    local density_opts = view.DENSITY_OPTIONS
    local density_w = math.floor((content_w - 36) / #density_opts)
    view:_recordText("书架网格密度")
    for i = 1, #density_opts do
        local opt = density_opts[i]
        local active = (prefs.grid_density == opt.key)
        view:_recordText(opt.label)
        density_chips[i] = view.theme.MonoChip:new{
            text = opt.label,
            selected = active,
            active = active,
            width = density_w,
            text_scale = ts,
            show_parent = view,
            callback = function()
                view:setDevicePref("grid_density", opt.key)
            end,
        }
    end
    blocks[#blocks + 1] = {
        id = "display_grid_density",
        widget = Util.makeChipGroupWidget("书架网格密度", density_chips, content_w, view.theme, ts),
        estimated_h = math.floor(96 * ts),
        focus_rows = { density_chips },
    }

    local scale_chips = {}
    local scale_opts = view.TEXT_SCALE_OPTIONS
    local scale_w = math.floor((content_w - 36) / #scale_opts)
    view:_recordText("界面字号缩放")
    for i = 1, #scale_opts do
        local opt = scale_opts[i]
        local active = Util.isApproxEqual(prefs.text_scale, opt.value)
        view:_recordText(opt.label)
        scale_chips[i] = view.theme.MonoChip:new{
            text = opt.label,
            selected = active,
            active = active,
            width = scale_w,
            text_scale = ts,
            show_parent = view,
            callback = function()
                view:setDevicePref("text_scale", opt.value)
            end,
        }
    end
    blocks[#blocks + 1] = {
        id = "display_text_scale",
        widget = Util.makeChipGroupWidget("界面字号缩放", scale_chips, content_w, view.theme, ts),
        estimated_h = math.floor(96 * ts),
        focus_rows = { scale_chips },
    }

    local refresh_chips = {}
    local refresh_opts = view.REFRESH_OPTIONS
    local refresh_w = math.floor((content_w - 44) / #refresh_opts)
    view:_recordText("书架自动全刷间隔")
    for i = 1, #refresh_opts do
        local opt = refresh_opts[i]
        local active = (tonumber(prefs.auto_full_refresh_pages) == opt.value)
        view:_recordText(opt.label)
        refresh_chips[i] = view.theme.MonoChip:new{
            text = opt.label,
            selected = active,
            active = active,
            width = refresh_w,
            text_scale = ts,
            show_parent = view,
            callback = function()
                view:setDevicePref("auto_full_refresh_pages", opt.value)
            end,
        }
    end
    blocks[#blocks + 1] = {
        id = "display_refresh_interval",
        widget = Util.makeChipGroupWidget("书架自动全刷间隔", refresh_chips, content_w, view.theme, ts),
        estimated_h = math.floor(96 * ts),
        focus_rows = { refresh_chips },
    }

    local lockscreen_label = "休眠锁屏显示当前漫画封面"
    local lockscreen_sub = "合盖自动展示当前在看漫画封面，退出插件无痕还原"
    local lockscreen_flag = prefs.lockscreen_manga_cover ~= false
    view:_recordText(lockscreen_label)
    view:_recordText(lockscreen_sub)
    local lockscreen_row = view.theme.MonoToggleRow:new{
        label = lockscreen_label,
        title = lockscreen_label,
        subtitle = lockscreen_sub,
        text = lockscreen_label,
        checked = lockscreen_flag,
        value = lockscreen_flag,
        width = content_w,
        text_scale = ts,
        show_parent = view,
        callback = function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (view.device_prefs.lockscreen_manga_cover == false)
            view:setDevicePref("lockscreen_manga_cover", target)
        end,
    }
    view._lockscreen_cover_toggle = lockscreen_row
    blocks[#blocks + 1] = {
        id = "display_lockscreen_cover",
        widget = lockscreen_row,
        estimated_h = math.floor(84 * ts),
        focus_rows = { { lockscreen_row } },
    }

    local full_refresh_label = "立即全刷清残影"
    view:_recordText(full_refresh_label)
    local full_refresh_btn = view.theme.MonoButton:new{
        text = full_refresh_label,
        width = content_w,
        bordersize = view.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:triggerFullRefresh()
        end,
    }
    view._full_refresh_button = full_refresh_btn
    blocks[#blocks + 1] = {
        id = "display_full_refresh",
        widget = full_refresh_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { full_refresh_btn } },
    }

    local clear_cache_label = "清理临时缓存"
    view:_recordText(clear_cache_label)
    local clear_cache_btn = view.theme.MonoButton:new{
        text = clear_cache_label,
        width = content_w,
        bordersize = view.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:clearTempCache()
        end,
    }
    view._display_clear_cache_button = clear_cache_btn
    blocks[#blocks + 1] = {
        id = "display_clear_cache",
        widget = clear_cache_btn,
        estimated_h = math.floor(64 * ts),
        focus_rows = { { clear_cache_btn } },
    }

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
        local status_str = nm_installed
            and "当前状态：已安装 NickelMenu 直达入口"
            or "当前状态：未安装 NickelMenu 直达入口"
        view:_recordText("Kobo NickelMenu 直达入口")
        view:_recordText(status_str)
        blocks[#blocks + 1] = {
            id = "plugin_nickelmenu_header",
            widget = Util.makeSectionTitleWidget("Kobo NickelMenu 直达入口", status_str, content_w, view.theme, ts),
            estimated_h = math.floor(64 * ts),
            focus_rows = {},
        }

        if nm_installed then
            local uninstall_label = "卸载 NickelMenu 入口"
            view:_recordText(uninstall_label)
            local uninstall_btn = view.theme.MonoButton:new{
                text = uninstall_label,
                width = content_w,
                bordersize = view.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = view,
                callback = function()
                    view:uninstallNickelMenu()
                end,
            }
            view._nm_uninstall_button = uninstall_btn
            blocks[#blocks + 1] = {
                id = "plugin_nickelmenu_uninstall",
                widget = uninstall_btn,
                estimated_h = math.floor(62 * ts),
                focus_rows = { { uninstall_btn } },
            }
        else
            local install_label = "安装 NickelMenu 直达入口"
            view:_recordText(install_label)
            local install_btn = view.theme.MonoButton:new{
                text = install_label,
                width = content_w,
                bordersize = view.theme.BORDER_THICK,
                inverted = true,
                bold = true,
                text_scale = ts,
                show_parent = view,
                callback = function()
                    view:installNickelMenu()
                end,
            }
            view._nm_install_button = install_btn
            blocks[#blocks + 1] = {
                id = "plugin_nickelmenu_install",
                widget = install_btn,
                estimated_h = math.floor(62 * ts),
                focus_rows = { { install_btn } },
            }
        end

        local exit_native_label = "直达模式退出返回 Kobo 原生界面"
        local exit_native_flag = prefs.exit_to_native ~= false
        view:_recordText(exit_native_label)
        local exit_toggle = view.theme.MonoToggleRow:new{
            label = exit_native_label,
            title = exit_native_label,
            text = exit_native_label,
            checked = exit_native_flag,
            value = exit_native_flag,
            width = content_w,
            text_scale = ts,
            show_parent = view,
            callback = function(next_val)
                local target = (type(next_val) == "boolean") and next_val or (view.device_prefs.exit_to_native == false)
                view:setDevicePref("exit_to_native", target)
            end,
        }
        view._exit_to_native_toggle = exit_toggle
        blocks[#blocks + 1] = {
            id = "plugin_exit_to_native",
            widget = exit_toggle,
            estimated_h = math.floor(64 * ts),
            focus_rows = { { exit_toggle } },
        }

        local is_direct = type(view.launcher.isDirectLaunch) == "function"
            and view.launcher.isDirectLaunch() == true
        if is_direct then
            local switch_kr_label = "切换到 KOReader"
            view:_recordText(switch_kr_label)
            local switch_kr_btn = view.theme.MonoButton:new{
                text = switch_kr_label,
                width = content_w,
                bordersize = view.theme.BORDER_THIN,
                text_scale = ts,
                show_parent = view,
                callback = function()
                    view:exitToKoreader()
                end,
            }
            view._switch_koreader_button = switch_kr_btn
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
    view:_recordText(wifi_label)
    view:_recordText(wifi_sub)
    local wifi_row = view.theme.MonoToggleRow:new{
        label = wifi_label,
        title = wifi_label,
        subtitle = wifi_sub,
        text = wifi_label,
        checked = wifi_flag,
        value = wifi_flag,
        width = content_w,
        text_scale = ts,
        show_parent = view,
        callback = function(next_val)
            local target = (type(next_val) == "boolean") and next_val
                or (view.device_prefs.keep_wifi_alive == false)
            view:setDevicePref("keep_wifi_alive", target)
        end,
    }
    view._keep_wifi_alive_toggle = wifi_row
    blocks[#blocks + 1] = {
        id = "plugin_keep_wifi_alive",
        widget = wifi_row,
        estimated_h = math.floor(84 * ts),
        focus_rows = { { wifi_row } },
    }

    local usage = view.storage_usage or view:computeStorageUsage()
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
    view:_recordText("临时缓存 (cache)：" .. cache_summary)
    view:_recordText("离线下载 (downloads)：" .. downloads_summary)

    blocks[#blocks + 1] = {
        id = "plugin_storage_cache",
        widget = Util.makeInfoRowWidget("临时缓存 (cache)", cache_summary, content_w, view.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }
    blocks[#blocks + 1] = {
        id = "plugin_storage_downloads",
        widget = Util.makeInfoRowWidget("离线下载 (downloads)", downloads_summary, content_w, view.theme, ts),
        estimated_h = math.floor(72 * ts),
        focus_rows = {},
    }

    local quick_clear_label = "清理临时缓存"
    view:_recordText(quick_clear_label)
    local quick_clear_btn = view.theme.MonoButton:new{
        text = quick_clear_label,
        width = content_w,
        bordersize = view.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:clearTempCache()
        end,
    }
    view._plugin_clear_cache_button = quick_clear_btn
    blocks[#blocks + 1] = {
        id = "plugin_clear_cache",
        widget = quick_clear_btn,
        estimated_h = math.floor(62 * ts),
        focus_rows = { { quick_clear_btn } },
    }

    local diag_label = "一键上传脱敏诊断日志"
    view:_recordText(diag_label)
    local diag_btn = view.theme.MonoButton:new{
        text = diag_label,
        width = content_w,
        bordersize = view.theme.BORDER_THIN,
        text_scale = ts,
        show_parent = view,
        callback = function()
            view:uploadDiagReport()
        end,
    }
    view._upload_diag_button = diag_btn
    blocks[#blocks + 1] = {
        id = "plugin_upload_diag",
        widget = diag_btn,
        estimated_h = math.floor(62 * ts),
        focus_rows = { { diag_btn } },
    }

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
