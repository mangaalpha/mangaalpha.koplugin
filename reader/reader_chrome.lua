--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1:1 e-ink manga reader chrome & overlays (UD-01, UD-06, INVARIANT §1.1, §1.5, §1.6):
- Pure 1-bit #000000/#FFFFFF 0dp zero-animation bars & dialogs reusing ui/theme.lua
  and ui/modal_sheet.lua.
- Wake-up top bar ([← 返回] + "系列名 · 卷名", zero web reader button).
- Slider-free bottom horizontal page-jump bar with automatic RTL mirroring
  (LTR: [上一卷][-1][第 X / Y 页][+1][下一卷]; RTL: mirrored).
- Bottom 5-button action bar ([阅读模式][屏幕旋转][自动裁白边][看大图/HD原图][阅读设置])
  with long-press native frontlight/warmth `ShowFlDialog` broadcast.
- Persistent bottom-center outlined monochrome page badge (`X / N`, `X① / N`, `X(1/3) / N`).
- Long-press 5-item page menu (admin-gated "设为作品封面").
- Pure monochrome double-line volume transition overlay.
- Encrypted archive password unlock dialog (clears plaintext password immediately).
- 5-second wireframe tap-zone guide overlay using scheduleIn/unschedule (never debounce).
- Bottom 3-Tab zero-scroll auto-paginated settings drawer (`MonoBottomSheet`) with
  2 pinned rows (3-Tab bar + scope bar) and color-screen-only grayscale toggle.
--]]--

local Theme = require("ui.theme")
local ModalSheet = require("ui.modal_sheet")

local gettext_mod = Theme.safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local ReaderChrome = {}

ReaderChrome.TAP_GUIDE_DURATION_SEC = 5
ReaderChrome.TAB_READING_MODE = 0
ReaderChrome.TAB_GENERAL = 1
ReaderChrome.TAB_COLOR_FILTER = 2

-- ============================================================================
-- Settings Option Tables (Strict 1:1 E-Ink Parity, Zero Pruned Webtoon/AI Items)
-- ============================================================================

ReaderChrome.READING_MODE_OPTIONS = {
    { value = "default_rtl", label = _("默认 (日漫右→左)") },
    { value = "rtl", label = _("右向左 (RTL)") },
    { value = "ltr", label = _("左向右 (LTR)") },
    { value = "vertical", label = _("上下分页") },
}

ReaderChrome.SCREEN_ROTATION_OPTIONS = {
    { value = "auto", label = _("跟随系统") },
    { value = "portrait", label = _("竖屏") },
    { value = "landscape", label = _("横屏") },
    { value = "portrait_reversed", label = _("反向竖屏") },
}

ReaderChrome.SCALE_TYPE_OPTIONS = {
    { value = "fit_screen", label = _("适应屏幕") },
    { value = "fit_width", label = _("适应宽度") },
    { value = "fit_height", label = _("适应高度") },
    { value = "original", label = _("原始尺寸") },
}

ReaderChrome.ZOOM_START_OPTIONS = {
    { value = "auto", label = _("自动") },
    { value = "left", label = _("左侧") },
    { value = "right", label = _("右侧") },
    { value = "center", label = _("居中") },
}

ReaderChrome.DUAL_PAGE_OPTIONS = {
    { value = "off", label = _("关闭") },
    { value = "landscape_auto", label = _("横屏自动") },
    { value = "always", label = _("始终开启") },
}

ReaderChrome.TAP_ZONE_SCHEME_OPTIONS = {
    { value = "default_lr", label = _("标准三区") },
    { value = "kindle", label = _("Kindle 式") },
    { value = "l_shape", label = _("L 形单手") },
    { value = "edge", label = _("仅边缘翻页") },
    { value = "off", label = _("关闭点击翻页") },
}

ReaderChrome.TAP_ZONE_INVERT_OPTIONS = {
    { value = "none", label = _("不翻转") },
    { value = "horizontal", label = _("水平翻转") },
    { value = "vertical", label = _("垂直翻转") },
    { value = "both", label = _("水平+垂直") },
}

ReaderChrome.FULL_REFRESH_POLICY_OPTIONS = {
    { value = "smart_ghosting", label = _("智能感知 24×32") },
    { value = "every_1", label = _("每1页") },
    { value = "every_3", label = _("每3页") },
    { value = "every_5", label = _("每5页") },
    { value = "every_10", label = _("每10页") },
    { value = "follow_koreader", label = _("跟随 KOReader") },
}

ReaderChrome.SWIPE_ANIMATION_OPTIONS = {
    { value = "off", label = _("关") },
    { value = "fast", label = _("快 6步") },
    { value = "standard", label = _("标准 12步") },
    { value = "slow", label = _("慢 20步") },
}

-- ============================================================================
-- Helper Namespace (keeps upvalues well under LuaJIT 60-upvalue limit, §1.6)
-- ============================================================================

local H = {}

function H.getUIManager(explicit_ui)
    if explicit_ui ~= nil then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
end

function H.getDevice(explicit_device)
    if explicit_device ~= nil then
        return explicit_device
    end
    return Theme.safeRequire("device")
end

-- INVARIANT(§1.6): Device:hasColorScreen() MUST be called with colon + parentheses.
function H.hasColorScreen(device)
    local dev = H.getDevice(device)
    local fn = Theme.getMethod(dev, "hasColorScreen")
    if fn then
        local ok, val = pcall(fn, dev)
        if ok then
            return val == true
        end
    end
    return false
end

function H.findOptionLabel(options, value)
    if type(options) == "table" then
        for i = 1, #options do
            if options[i].value == value then
                return options[i].label
            end
        end
        if options[1] then
            return options[1].label
        end
    end
    return tostring(value or "")
end

function H.nextOptionValue(options, current_value)
    if type(options) ~= "table" or #options == 0 then
        return current_value
    end
    for i = 1, #options do
        if options[i].value == current_value then
            local nxt = (i % #options) + 1
            return options[nxt].value
        end
    end
    return options[1].value
end

function H.isRtl(settings)
    if type(settings) ~= "table" then
        return true
    end
    local mode = settings.reading_mode
    if mode == "ltr" or mode == "vertical" then
        return false
    end
    if mode == "default_rtl" and settings.series_reading_direction == "LEFT_TO_RIGHT" then
        return false
    end
    return true
end

function H.hasAnySeriesOverride(overrides)
    if type(overrides) ~= "table" then
        return false
    end
    for _k, v in pairs(overrides) do
        if v == true then
            return true
        end
    end
    return false
end

function H.actionLabel(action)
    if action == "prev" then
        return _("上一页")
    elseif action == "next" then
        return _("下一页")
    elseif action == "menu" then
        return _("菜单")
    end
    return _("无操作")
end

function H.extractGesture(arg, ges)
    if type(ges) == "table" and type(ges.pos) == "table" then
        return ges
    end
    if type(arg) == "table" and type(arg.pos) == "table" then
        return arg
    end
    if type(ges) == "table" then
        return ges
    end
    if type(arg) == "table" then
        return arg
    end
    return nil
end

function H.ensureInputContainerInit(widget)
    if widget._ordered_touch_zones == nil then
        if type(Theme.BaseWidget._init) == "function" then
            Theme.BaseWidget._init(widget)
        end
        widget._zones = widget._zones or {}
        widget._ordered_touch_zones = widget._ordered_touch_zones or {}
    end
end

function H.getTapZoneRects(settings)
    local sr = Theme.safeRequire("reader.stream_reader")
    if type(sr) == "table" and type(sr.getTapZoneRects) == "function" then
        return sr.getTapZoneRects(settings)
    end
    local is_rtl = H.isRtl(settings)
    return {
        { x = 0.0, y = 0.0, w = 1 / 3, h = 1.0, action = is_rtl and "next" or "prev" },
        { x = 1 / 3, y = 0.0, w = 1 / 3, h = 1.0, action = "menu" },
        { x = 2 / 3, y = 0.0, w = 1 / 3, h = 1.0, action = is_rtl and "prev" or "next" },
    }
end

-- ============================================================================
-- Pure Formatters (Page Badge & Header Title)
-- ============================================================================

function ReaderChrome.formatPageBadge(slot, total_pages)
    local tp = math.max(0, math.floor(tonumber(total_pages) or 0))
    local lbl = "1"
    if type(slot) == "table" then
        if type(slot.label) == "string" and slot.label ~= "" then
            lbl = slot.label
        elseif slot.progress_page ~= nil then
            lbl = tostring(slot.progress_page)
        end
    elseif type(slot) == "number" or type(slot) == "string" then
        lbl = tostring(slot)
    end
    if tp > 0 then
        return string.format("%s / %d", lbl, tp)
    end
    return lbl
end

function ReaderChrome.formatHeaderTitle(series_title, book_title)
    local st = type(series_title) == "string" and series_title or ""
    local bt = type(book_title) == "string" and book_title or ""
    if st ~= "" and bt ~= "" and st ~= bt then
        return st .. " · " .. bt
    end
    if bt ~= "" then
        return bt
    end
    if st ~= "" then
        return st
    end
    return _("阅读器")
end

-- ============================================================================
-- Reusable 1-Bit Paged Drawer Blocks (Guaranteed Zero-Empty-Row FocusLayout)
-- ============================================================================

-- Horizontal row of equal-width (or weighted) MonoButtons for pinned tabs, scope, presets, actions.
local ButtonRowBlock = Theme.BaseWidget:extend{
    buttons = nil,
    weights = nil,
    width = 600,
    height = nil,
    gap = 6,
    text_scale = 1.0,
    is_focusable = false,
}

function ButtonRowBlock:init()
    H.ensureInputContainerInit(self)
    self.buttons = type(self.buttons) == "table" and self.buttons or {}
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function ButtonRowBlock:_recomputeSize()
    local h = self.height or math.max(36, math.floor(40 * self.text_scale + 0.5))
    for i = 1, #self.buttons do
        if type(self.buttons[i].getSize) == "function" then
            h = math.max(h, self.buttons[i]:getSize().h)
        end
    end
    self._size = Theme.newGeom(0, 0, math.max(120, math.floor(self.width or 600)), math.floor(h))
    self.dimen = self._size:copy()
end

function ButtonRowBlock:getSize()
    return self._size:copy()
end

function ButtonRowBlock:getFocusRow()
    local row = {}
    for i = 1, #self.buttons do
        local btn = self.buttons[i]
        if btn and btn.is_focusable == true and btn.enabled ~= false then
            row[#row + 1] = btn
        end
    end
    return row
end

function ButtonRowBlock:onTap(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    for i = 1, #self.buttons do
        local btn = self.buttons[i]
        if btn and Theme.rectContainsPoint(btn.dimen, g.pos) then
            return btn:onTap(g)
        end
    end
    return false
end

ButtonRowBlock.onTapSelect = ButtonRowBlock.onTap

function ButtonRowBlock:onHold(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    for i = 1, #self.buttons do
        local btn = self.buttons[i]
        if btn and Theme.rectContainsPoint(btn.dimen, g.pos) and type(btn.onHold) == "function" then
            return btn:onHold(g)
        end
    end
    return false
end

ButtonRowBlock.onHoldSelect = ButtonRowBlock.onHold

function ButtonRowBlock:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local sz = self:getSize()
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    local n = #self.buttons
    if n == 0 then
        return
    end
    local gap = self.gap or 6
    local avail = math.max(n * 24, sz.w - (n - 1) * gap)
    local total_weight = 0
    for i = 1, n do
        local w = (type(self.weights) == "table" and tonumber(self.weights[i])) or 1
        total_weight = total_weight + w
    end

    local cx = rx
    for i = 1, n do
        local btn = self.buttons[i]
        local w = (type(self.weights) == "table" and tonumber(self.weights[i])) or 1
        local bw = (i == n) and math.max(24, (rx + sz.w) - cx) or math.max(24, math.floor(avail * w / total_weight))
        btn.width = bw
        btn.height = sz.h
        if type(btn._recomputeSize) == "function" then
            btn:_recomputeSize()
        end
        btn:paintTo(bb, cx, ry)
        cx = cx + bw + gap
    end
end

-- Option selector row with scope status subtitle + optional per-item reset button.
local SettingOptionBlock = Theme.BaseWidget:extend{
    key = "",
    title = "",
    subtitle = nil,
    value_label = "",
    show_reset = false,
    on_choose = nil,
    on_reset = nil,
    width = 600,
    text_scale = 1.0,
    is_focusable = false,
}

function SettingOptionBlock:init()
    H.ensureInputContainerInit(self)
    self.text_scale = Theme.clampTextScale(self.text_scale)
    local this = self
    local val_pt = Theme.scaleFont(14, self.text_scale)
    local btn_h = math.max(32, math.floor(34 * self.text_scale + 0.5), Theme.lineHeight(val_pt, true) + 14)
    self.value_button = Theme.MonoButton:new{
        text = tostring(self.value_label or ""),
        height = btn_h,
        font_size = 14,
        text_scale = self.text_scale,
        bold = true,
        callback = function()
            if type(this.on_choose) == "function" then
                this.on_choose(this)
            end
        end,
    }
    if self.show_reset == true then
        self.reset_button = Theme.MonoButton:new{
            text = _("恢复"),
            height = btn_h,
            font_size = 13,
            text_scale = self.text_scale,
            callback = function()
                if type(this.on_reset) == "function" then
                    this.on_reset(this)
                end
            end,
        }
    end
    self:_recomputeSize()
    Theme.bindTapHoldGestures(self)
end

function SettingOptionBlock:_recomputeSize()
    local title_pt = Theme.scaleFont(15, self.text_scale)
    local sub_pt = Theme.scaleFont(12, self.text_scale)
    local pad_v = math.floor(8 * self.text_scale + 0.5)
    local text_h = Theme.lineHeight(title_pt, true)
    if type(self.subtitle) == "string" and self.subtitle ~= "" then
        text_h = text_h + Theme.lineHeight(sub_pt, false) + 4
    end
    local h = math.max(self.value_button:getSize().h + 2 * pad_v, text_h + 2 * pad_v + 2)
    self._size = Theme.newGeom(0, 0, math.max(180, math.floor(self.width or 600)), math.max(44, h))
    self.dimen = self._size:copy()
end

function SettingOptionBlock:getSize()
    return self._size:copy()
end

function SettingOptionBlock:getFocusRow()
    local row = {}
    if self.value_button and self.value_button.is_focusable then
        row[#row + 1] = self.value_button
    end
    if self.reset_button and self.reset_button.is_focusable then
        row[#row + 1] = self.reset_button
    end
    return row
end

function SettingOptionBlock:onTap(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.reset_button and Theme.rectContainsPoint(self.reset_button.dimen, g.pos) then
        return self.reset_button:onTap(g)
    end
    if Theme.rectContainsPoint(self.dimen, g.pos) then
        return self.value_button:onTap(g)
    end
    return false
end

SettingOptionBlock.onTapSelect = SettingOptionBlock.onTap

function SettingOptionBlock:onHold(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.reset_button and Theme.rectContainsPoint(self.reset_button.dimen, g.pos)
        and type(self.reset_button.onHold) == "function" then
        return self.reset_button:onHold(g)
    end
    if Theme.rectContainsPoint(self.dimen, g.pos)
        and self.value_button and type(self.value_button.onHold) == "function" then
        return self.value_button:onHold(g)
    end
    return false
end

SettingOptionBlock.onHoldSelect = SettingOptionBlock.onHold

function SettingOptionBlock:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local sz = self:getSize()
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    Theme.paintRect(bb, rx, ry, sz.w, sz.h, Theme.WHITE)
    Theme.paintRect(bb, rx, ry + sz.h - 1, sz.w, Theme.BORDER_THIN, Theme.BLACK)

    local pad_x = math.floor(10 * self.text_scale + 0.5)
    local gap = 6
    local right_edge = rx + sz.w - pad_x

    if self.reset_button then
        local rsz = self.reset_button:getSize()
        right_edge = right_edge - rsz.w
        local by = ry + math.floor((sz.h - rsz.h) / 2)
        self.reset_button:paintTo(bb, right_edge, by)
        right_edge = right_edge - gap
    end

    local val_w = math.min(math.floor(sz.w * 0.42), math.max(96, self.value_button:getSize().w))
    self.value_button.width = val_w
    self.value_button:_recomputeSize()
    local vsz = self.value_button:getSize()
    right_edge = right_edge - vsz.w
    local vy = ry + math.floor((sz.h - vsz.h) / 2)
    self.value_button:paintTo(bb, right_edge, vy)

    local text_w = math.max(1, right_edge - (rx + pad_x) - 8)
    local title_pt = Theme.scaleFont(15, self.text_scale)
    if type(self.subtitle) == "string" and self.subtitle ~= "" then
        local th = Theme.lineHeight(title_pt, true)
        local sub_pt = Theme.scaleFont(12, self.text_scale)
        local sh = Theme.lineHeight(sub_pt, false)
        local gap_y = 4
        local top_y = ry + math.max(2, math.floor((sz.h - (th + sh + gap_y)) / 2))
        Theme.paintText(bb, rx + pad_x, top_y, text_w, th, self.title, title_pt, {
            fg = Theme.BLACK, bg = Theme.WHITE, bold = true, align = "left",
        })
        Theme.paintText(bb, rx + pad_x, top_y + th + gap_y, text_w, sh, self.subtitle, sub_pt, {
            fg = Theme.BLACK, bg = Theme.WHITE, bold = false, align = "left",
        })
    else
        Theme.paintText(bb, rx + pad_x, ry, text_w, sz.h, self.title, title_pt, {
            fg = Theme.BLACK, bg = Theme.WHITE, bold = true, align = "left",
        })
    end
end

-- Wrapper for MonoToggleRow + optional series per-item reset button.
local SettingToggleBlock = Theme.BaseWidget:extend{
    key = "",
    title = "",
    subtitle = nil,
    value = false,
    show_reset = false,
    on_toggle = nil,
    on_reset = nil,
    width = 600,
    text_scale = 1.0,
    is_focusable = false,
}

function SettingToggleBlock:init()
    H.ensureInputContainerInit(self)
    self.text_scale = Theme.clampTextScale(self.text_scale)
    local this = self
    local reset_pt = Theme.scaleFont(13, self.text_scale)
    local reset_tw = Theme.measureText(_("恢复"), reset_pt, false)
    local reset_w = self.show_reset and math.max(56, math.floor(62 * self.text_scale + 0.5), math.floor((reset_tw or 0) + 24)) or 0
    local reset_h = math.max(30, math.floor(32 * self.text_scale + 0.5), Theme.lineHeight(reset_pt, false) + 12)
    local gap = self.show_reset and 6 or 0
    local toggle_w = math.max(140, math.floor(self.width or 600) - reset_w - gap)
    self.toggle = Theme.MonoToggleRow:new{
        title = self.title,
        subtitle = self.subtitle,
        value = self.value == true,
        width = toggle_w,
        text_scale = self.text_scale,
        callback = function(val)
            if type(this.on_toggle) == "function" then
                this.on_toggle(val, this)
            end
        end,
    }
    if self.show_reset == true then
        self.reset_button = Theme.MonoButton:new{
            text = _("恢复"),
            width = reset_w,
            height = reset_h,
            font_size = 13,
            text_scale = self.text_scale,
            callback = function()
                if type(this.on_reset) == "function" then
                    this.on_reset(this)
                end
            end,
        }
    end
    self._size = Theme.newGeom(0, 0, math.max(180, math.floor(self.width or 600)), self.toggle:getSize().h)
    self.dimen = self._size:copy()
    Theme.bindTapHoldGestures(self)
end

function SettingToggleBlock:getSize()
    return self._size:copy()
end

function SettingToggleBlock:getFocusRow()
    local row = {}
    if self.toggle and self.toggle.is_focusable then
        row[#row + 1] = self.toggle
    end
    if self.reset_button and self.reset_button.is_focusable then
        row[#row + 1] = self.reset_button
    end
    return row
end

function SettingToggleBlock:onTap(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.reset_button and Theme.rectContainsPoint(self.reset_button.dimen, g.pos) then
        return self.reset_button:onTap(g)
    end
    if Theme.rectContainsPoint(self.toggle.dimen, g.pos) then
        return self.toggle:onTap(g)
    end
    return false
end

SettingToggleBlock.onTapSelect = SettingToggleBlock.onTap

function SettingToggleBlock:onHold(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.reset_button and Theme.rectContainsPoint(self.reset_button.dimen, g.pos)
        and type(self.reset_button.onHold) == "function" then
        return self.reset_button:onHold(g)
    end
    if Theme.rectContainsPoint(self.toggle.dimen, g.pos)
        and type(self.toggle.onHold) == "function" then
        return self.toggle:onHold(g)
    end
    return false
end

SettingToggleBlock.onHoldSelect = SettingToggleBlock.onHold

function SettingToggleBlock:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local sz = self:getSize()
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    if self.reset_button then
        local rsz = self.reset_button:getSize()
        local gap = 6
        local tw = math.max(120, sz.w - rsz.w - gap)
        self.toggle.width = tw
        self.toggle:_recomputeSize()
        self.toggle:paintTo(bb, rx, ry)
        local by = ry + math.floor((sz.h - rsz.h) / 2)
        self.reset_button:paintTo(bb, rx + tw + gap, by)
    else
        self.toggle.width = sz.w
        self.toggle:_recomputeSize()
        self.toggle:paintTo(bb, rx, ry)
    end
end

-- Wrapper for MonoStepper + optional series per-item reset button.
local SettingStepperBlock = Theme.BaseWidget:extend{
    key = "",
    title = "",
    value = 0,
    min = 0,
    max = 100,
    step = 1,
    unit = "%",
    show_reset = false,
    on_change = nil,
    on_reset = nil,
    width = 600,
    text_scale = 1.0,
    is_focusable = false,
}

function SettingStepperBlock:init()
    H.ensureInputContainerInit(self)
    self.text_scale = Theme.clampTextScale(self.text_scale)
    local this = self
    local reset_w = self.show_reset and math.max(56, math.floor(62 * self.text_scale + 0.5)) or 0
    local gap = self.show_reset and 6 or 0
    local sw = math.max(180, math.floor(self.width or 600) - reset_w - gap)
    self.stepper = Theme.MonoStepper:new{
        title = self.title,
        value = self.value,
        min = self.min,
        max = self.max,
        step = self.step,
        unit = self.unit,
        width = sw,
        text_scale = self.text_scale,
        on_change = function(val)
            if type(this.on_change) == "function" then
                this.on_change(val, this)
            end
        end,
    }
    if self.show_reset == true then
        self.reset_button = Theme.MonoButton:new{
            text = _("恢复"),
            width = reset_w,
            height = math.max(30, math.floor(32 * self.text_scale + 0.5)),
            font_size = 13,
            text_scale = self.text_scale,
            callback = function()
                if type(this.on_reset) == "function" then
                    this.on_reset(this)
                end
            end,
        }
    end
    self._size = Theme.newGeom(0, 0, math.max(180, math.floor(self.width or 600)), self.stepper:getSize().h)
    self.dimen = self._size:copy()
    Theme.bindTapHoldGestures(self)
end

function SettingStepperBlock:getSize()
    return self._size:copy()
end

function SettingStepperBlock:getFocusRow()
    local row = self.stepper:getFocusRow()
    if self.reset_button and self.reset_button.is_focusable then
        row[#row + 1] = self.reset_button
    end
    return row
end

function SettingStepperBlock:onTap(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.reset_button and Theme.rectContainsPoint(self.reset_button.dimen, g.pos) then
        return self.reset_button:onTap(g)
    end
    if Theme.rectContainsPoint(self.stepper.dimen, g.pos) then
        return self.stepper:onTap(g)
    end
    return false
end

SettingStepperBlock.onTapSelect = SettingStepperBlock.onTap

function SettingStepperBlock:onHold(arg, ges)
    local g = H.extractGesture(arg, ges)
    if type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.reset_button and Theme.rectContainsPoint(self.reset_button.dimen, g.pos)
        and type(self.reset_button.onHold) == "function" then
        return self.reset_button:onHold(g)
    end
    if Theme.rectContainsPoint(self.stepper.dimen, g.pos)
        and type(self.stepper.onHold) == "function" then
        return self.stepper:onHold(g)
    end
    return false
end

SettingStepperBlock.onHoldSelect = SettingStepperBlock.onHold

function SettingStepperBlock:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local sz = self:getSize()
    self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

    if self.reset_button then
        local rsz = self.reset_button:getSize()
        local gap = 6
        local sw = math.max(180, sz.w - rsz.w - gap)
        self.stepper.width = sw
        self.stepper:_recomputeSize()
        self.stepper:paintTo(bb, rx, ry)
        local by = ry + math.floor((sz.h - rsz.h) / 2)
        self.reset_button:paintTo(bb, rx + sw + gap, by)
    else
        self.stepper.width = sz.w
        self.stepper:_recomputeSize()
        self.stepper:paintTo(bb, rx, ry)
    end
end

-- ============================================================================
-- ReaderChrome Main Controller Class
-- ============================================================================

local Chrome = Theme.BaseWidget:extend{
    reader = nil,
    reader_settings = nil,
    is_admin = false,
    screen = nil,
    device = nil,
    ui_manager = nil,
    text_scale = 1.0,
    on_back = nil,
    on_settings_changed = nil,
}

function Chrome:init()
    H.ensureInputContainerInit(self)
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self._bars_visible = false
    self._tap_guide_visible = false
    self._tap_guide_timer_active = false
    self._active_settings_tab = ReaderChrome.TAB_READING_MODE
    self._active_scope = "series"
    self.active_settings_sheet = nil
    self.active_long_press_menu = nil
    self.active_transition_dialog = nil
    self.active_unlock_dialog = nil
    self.active_jump_dialog = nil
    self.active_choice_dialog = nil

    local this = self
    self._tap_guide_dismiss_fn = function()
        this._tap_guide_timer_active = false
        this:hideTapZoneGuide()
    end

    Theme.bindTapHoldGestures(self)
    self:syncFromReader()
end

function Chrome:attachReader(reader)
    self.reader = reader
    if type(reader) == "table" then
        if reader.reader_settings ~= nil then
            self.reader_settings = reader.reader_settings
        end
        if reader.is_admin ~= nil then
            self.is_admin = reader.is_admin == true
        end
        if self.screen == nil then
            self.screen = reader.screen
        end
        if self.device == nil then
            self.device = reader.device
        end
        if self.ui_manager == nil then
            self.ui_manager = reader.ui_manager
        end
    end
    self:syncFromReader()
end

function Chrome:_getScreenMetrics()
    if self.reader and type(self.reader.getScreenMetrics) == "function" then
        return self.reader:getScreenMetrics()
    end
    return Theme.getScreenMetrics(self.screen)
end

function Chrome:_getSeriesId()
    if self.reader and type(self.reader.getSeriesId) == "function" then
        return self.reader:getSeriesId()
    end
    return self.series_id
end

function Chrome:_getEffectiveSettings()
    if self.reader and type(self.reader.getEffectiveSettings) == "function" then
        return self.reader:getEffectiveSettings()
    end
    if self.reader_settings and type(self.reader_settings.getEffective) == "function" then
        local ok, eff, overrides = pcall(self.reader_settings.getEffective, self.reader_settings, self:_getSeriesId())
        if ok and type(eff) == "table" then
            return eff, overrides or {}
        end
    end
    return self._local_settings or {}, {}
end

function Chrome:_setDirty(mode)
    local ui = H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.setDirty) == "function" then
        ui:setDirty(self.reader or self, mode or "ui")
    end
end

function Chrome:_applySettingValue(scope, key, value, rebuild_slots)
    local series_id = self:_getSeriesId()
    local target_scope = (scope == "series" and series_id ~= nil) and "series" or "global"
    if self.reader_settings and type(self.reader_settings.setSetting) == "function" then
        self.reader_settings:setSetting(target_scope, series_id, key, value)
    else
        self._local_settings = self._local_settings or {}
        self._local_settings[key] = value
        if self.reader then
            self.reader._fallback_settings = self.reader._fallback_settings or {}
            self.reader._fallback_settings[key] = value
            self.reader._fallback_render_gen = (self.reader._fallback_render_gen or 1) + 1
        end
    end
    self:_notifySettingsChanged(key, rebuild_slots)
end

function Chrome:_clearSeriesSettingKey(key, rebuild_slots)
    local series_id = self:_getSeriesId()
    if series_id and self.reader_settings and type(self.reader_settings.clearSeriesKey) == "function" then
        self.reader_settings:clearSeriesKey(series_id, key)
    end
    self:_notifySettingsChanged(key, rebuild_slots)
end

function Chrome:_resetAllSeriesOverrides()
    local series_id = self:_getSeriesId()
    if series_id and self.reader_settings and type(self.reader_settings.resetSeriesOverrides) == "function" then
        self.reader_settings:resetSeriesOverrides(series_id)
    end
    self:_notifySettingsChanged("*", true)
end

function Chrome:_applyLevelsPreset(scope, preset_name)
    local series_id = self:_getSeriesId()
    local target_scope = (scope == "series" and series_id ~= nil) and "series" or "global"
    local handled = false
    if self.reader_settings and type(self.reader_settings.applyLevelsPreset) == "function" then
        local ok, res = pcall(
            self.reader_settings.applyLevelsPreset,
            self.reader_settings,
            target_scope,
            series_id,
            preset_name
        )
        if ok and res ~= false then
            handled = true
        end
    end
    if not handled then
        if preset_name == "eink_contrast" then
            self:_applySettingValue(target_scope, "levels_enabled", true, false)
            self:_applySettingValue(target_scope, "levels_black_point", 12, false)
            self:_applySettingValue(target_scope, "levels_white_point", 88, false)
            self:_applySettingValue(target_scope, "levels_gamma", 46, false)
            return
        else
            self:_applySettingValue(target_scope, "levels_enabled", false, false)
            self:_applySettingValue(target_scope, "levels_black_point", 0, false)
            self:_applySettingValue(target_scope, "levels_white_point", 100, false)
            self:_applySettingValue(target_scope, "levels_gamma", 50, false)
            return
        end
    end
    self:_notifySettingsChanged("levels_preset", false)
end

function Chrome:_notifySettingsChanged(key, rebuild_slots)
    if self.reader and type(self.reader.onSettingsChanged) == "function" then
        self.reader:onSettingsChanged({ key = key, rebuild_slots = rebuild_slots ~= false })
    end
    if type(self.on_settings_changed) == "function" then
        pcall(self.on_settings_changed, key, self)
    end
    self:syncFromReader()
    if self.active_settings_sheet and not self.active_settings_sheet._closed then
        self:_refreshSettingsSheet(false)
    end
end

-- ============================================================================
-- Native Frontlight Broadcast (`ShowFlDialog`)
-- ============================================================================

function Chrome:triggerFrontlightDialog()
    if self.reader and type(self.reader.openFrontlightDialog) == "function" then
        return self.reader:openFrontlightDialog()
    end
    local ui = H.getUIManager(self.ui_manager)
    if type(ui) ~= "table" or type(ui.broadcastEvent) ~= "function" then
        return false
    end
    local KoEvent = Theme.safeRequire("ui/event")
    local ev = (type(KoEvent) == "table" and type(KoEvent.new) == "function")
        and KoEvent:new("ShowFlDialog")
        or { name = "ShowFlDialog", handler = "onShowFlDialog", args = {} }
    ui:broadcastEvent(ev)
    return true
end

-- ============================================================================
-- Top Bar, RTL-Mirrored Slider-Free Jump Bar, and 5-Button Action Bar
-- ============================================================================

function Chrome:_buildTopBar(metrics)
    local this = self
    local series_title = (self.reader and type(self.reader.getSeriesTitle) == "function")
        and self.reader:getSeriesTitle() or ""
    local book_title = (self.reader and type(self.reader.getBookTitle) == "function")
        and self.reader:getBookTitle() or ""
    local header_title = ReaderChrome.formatHeaderTitle(series_title, book_title)

    local back_btn = Theme.MonoButton:new{
        text = _("← 返回"),
        font_size = 15,
        text_scale = self.text_scale,
        callback = function()
            if type(this.on_back) == "function" then
                this.on_back()
            elseif this.reader and type(this.reader.close) == "function" then
                this.reader:close()
            end
        end,
    }

    -- Strict UD-06 parity: ZERO web reader button on top bar (right_buttons = {}).
    self.top_bar = Theme.MonoHeader:new{
        title = header_title,
        left_button = back_btn,
        right_buttons = {},
        width = metrics.w,
        text_scale = self.text_scale,
    }
    self.back_button = back_btn
end

function Chrome:_computeBottomBarMetrics()
    local jump_pt = Theme.scaleFont(15, self.text_scale)
    local act_pt = Theme.scaleFont(13, self.text_scale)
    local jump_lh = type(Theme.lineHeight) == "function" and Theme.lineHeight(jump_pt, true)
        or math.ceil(jump_pt * 1.4)
    local act_lh = type(Theme.lineHeight) == "function" and Theme.lineHeight(act_pt, false)
        or math.ceil(act_pt * 1.4)
    local pad_x = math.max(8, math.floor(10 * self.text_scale + 0.5))
    local pad_y = math.max(6, math.floor(math.max(8 * self.text_scale, act_lh * 0.24) + 0.5))
    local jump_h = math.max(38, math.floor(42 * self.text_scale + 0.5), jump_lh + 16)
    local act_h = math.max(42, math.floor(46 * self.text_scale + 0.5), act_lh + 18)
    local bottom_h = Theme.BORDER_THICK + pad_y + jump_h + pad_y + Theme.BORDER_THIN + pad_y + act_h + pad_y
    return {
        pad_x = pad_x,
        pad_y = pad_y,
        gap = 6,
        jump_h = jump_h,
        act_h = act_h,
        bottom_h = bottom_h,
    }
end

function Chrome:_buildJumpBar(eff)
    local this = self
    local slot = (self.reader and type(self.reader.getCurrentSlot) == "function")
        and self.reader:getCurrentSlot() or nil
    local total_pages = (self.reader and type(self.reader.getTotalPages) == "function")
        and self.reader:getTotalPages() or 1
    local cur_page = (slot and slot.progress_page) or 1
    local has_prev_vol = (self.reader and type(self.reader.hasPrevVolume) == "function")
        and self.reader:hasPrevVolume() or false
    local has_next_vol = (self.reader and type(self.reader.hasNextVolume) == "function")
        and self.reader:hasNextVolume() or false

    local bm = self:_computeBottomBarMetrics()
    local btn_h = bm.jump_h

    local prev_vol_btn = Theme.MonoButton:new{
        id = "prev_vol",
        text = _("上一卷"),
        height = btn_h,
        font_size = 14,
        enabled = has_prev_vol,
        text_scale = self.text_scale,
        callback = function()
            if this.reader and type(this.reader.prevVolume) == "function" then
                this.reader:prevVolume()
            end
        end,
    }
    local step_prev_btn = Theme.MonoButton:new{
        id = "step_prev",
        text = "-1",
        height = btn_h,
        font_size = 15,
        text_scale = self.text_scale,
        callback = function()
            if this.reader and type(this.reader.prevSlot) == "function" then
                this.reader:prevSlot()
            end
        end,
    }
    local page_btn = Theme.MonoButton:new{
        id = "page_indicator",
        text = string.format("%s %s %s", _("第"), ReaderChrome.formatPageBadge(slot or cur_page, total_pages), _("页")),
        height = btn_h,
        font_size = 15,
        bold = true,
        text_scale = self.text_scale,
        callback = function()
            this:openJumpPageDialog()
        end,
    }
    local step_next_btn = Theme.MonoButton:new{
        id = "step_next",
        text = "+1",
        height = btn_h,
        font_size = 15,
        text_scale = self.text_scale,
        callback = function()
            if this.reader and type(this.reader.nextSlot) == "function" then
                this.reader:nextSlot()
            end
        end,
    }
    local next_vol_btn = Theme.MonoButton:new{
        id = "next_vol",
        text = _("下一卷"),
        height = btn_h,
        font_size = 14,
        enabled = has_next_vol,
        text_scale = self.text_scale,
        callback = function()
            if this.reader and type(this.reader.nextVolume) == "function" then
                this.reader:nextVolume()
            end
        end,
    }

    -- Slider-free horizontal jump bar with automatic RTL left/right mirroring.
    local is_rtl = H.isRtl(eff)
    self._jump_bar_is_rtl = is_rtl
    if is_rtl then
        self.jump_bar_buttons = { next_vol_btn, step_next_btn, page_btn, step_prev_btn, prev_vol_btn }
    else
        self.jump_bar_buttons = { prev_vol_btn, step_prev_btn, page_btn, step_next_btn, next_vol_btn }
    end
end

function Chrome:_cycleQuickLayoutMode()
    local eff = self:_getEffectiveSettings()
    local scope = self:_getSeriesId() and self._active_scope or "global"
    if eff.dual_page_mode == "always" or eff.dual_page_mode == "landscape_auto" then
        self:_applySettingValue(scope, "dual_page_mode", "off", true)
        self:_applySettingValue(scope, "split_wide_pages", false, true)
    elseif eff.split_wide_pages == true then
        self:_applySettingValue(scope, "split_wide_pages", false, true)
        self:_applySettingValue(scope, "dual_page_mode", "landscape_auto", true)
    else
        self:_applySettingValue(scope, "dual_page_mode", "off", true)
        self:_applySettingValue(scope, "split_wide_pages", true, true)
    end
end

function Chrome:_cycleScreenRotation()
    local eff = self:_getEffectiveSettings()
    local scope = self:_getSeriesId() and self._active_scope or "global"
    local next_rot = H.nextOptionValue(ReaderChrome.SCREEN_ROTATION_OPTIONS, eff.screen_rotation)
    self:_applySettingValue(scope, "screen_rotation", next_rot, true)
end

function Chrome:_toggleAutoCrop()
    local eff = self:_getEffectiveSettings()
    local scope = self:_getSeriesId() and self._active_scope or "global"
    self:_applySettingValue(scope, "auto_crop", eff.auto_crop ~= true, false)
end

function Chrome:_handleZoomHdAction()
    if not self.reader then
        return
    end
    local zoomed = type(self.reader.isQuadrantZoomActive) == "function" and self.reader:isQuadrantZoomActive()
    if zoomed then
        if type(self.reader.upgradeZoomToRaw) == "function" then
            self.reader:upgradeZoomToRaw()
        end
    else
        self:hideBars()
        if type(self.reader.enterQuadrantZoom) == "function" then
            self.reader:enterQuadrantZoom(1)
        end
    end
end

function Chrome:_buildActionBar(eff)
    local this = self
    local bm = self:_computeBottomBarMetrics()
    local btn_h = bm.act_h
    local hold_fl = function()
        this:triggerFrontlightDialog()
    end

    local mode_label = _("阅读模式")
    if eff.dual_page_mode == "always" or eff.dual_page_mode == "landscape_auto" then
        mode_label = _("双页")
    elseif eff.split_wide_pages == true then
        mode_label = _("切半")
    end

    local zoomed = self.reader and type(self.reader.isQuadrantZoomActive) == "function"
        and self.reader:isQuadrantZoomActive()

    self.action_bar_buttons = {
        Theme.MonoButton:new{
            id = "reading_mode",
            text = "▤ " .. mode_label,
            height = btn_h,
            font_size = 13,
            text_scale = self.text_scale,
            callback = function()
                this:_cycleQuickLayoutMode()
            end,
            hold_callback = hold_fl,
        },
        Theme.MonoButton:new{
            id = "rotation",
            text = "↻ " .. _("旋转"),
            height = btn_h,
            font_size = 13,
            text_scale = self.text_scale,
            callback = function()
                this:_cycleScreenRotation()
            end,
            hold_callback = hold_fl,
        },
        Theme.MonoButton:new{
            id = "auto_crop",
            text = "⌗ " .. _("裁白边"),
            height = btn_h,
            font_size = 13,
            selected = eff.auto_crop == true,
            text_scale = self.text_scale,
            callback = function()
                this:_toggleAutoCrop()
            end,
            hold_callback = hold_fl,
        },
        Theme.MonoButton:new{
            id = "zoom_hd",
            text = zoomed and ("⊕ " .. _("HD 原图")) or ("⊕ " .. _("看大图")),
            height = btn_h,
            font_size = 13,
            selected = zoomed == true,
            text_scale = self.text_scale,
            callback = function()
                this:_handleZoomHdAction()
            end,
            hold_callback = hold_fl,
        },
        Theme.MonoButton:new{
            id = "settings",
            text = "⚙ " .. _("设置"),
            height = btn_h,
            font_size = 13,
            text_scale = self.text_scale,
            callback = function()
                this:openSettingsDrawer()
            end,
            hold_callback = hold_fl,
        },
    }
end

function Chrome:syncFromReader()
    local metrics = self:_getScreenMetrics()
    local eff = self:_getEffectiveSettings()
    self:_buildTopBar(metrics)
    self:_buildJumpBar(eff)
    self:_buildActionBar(eff)
end

function Chrome:getJumpBarButtons()
    return self.jump_bar_buttons or {}
end

function Chrome:getActionBarButtons()
    return self.action_bar_buttons or {}
end

function Chrome:isBarsVisible()
    return self._bars_visible == true
end

function Chrome:showBars()
    self._bars_visible = true
    self:syncFromReader()
end

function Chrome:hideBars()
    self._bars_visible = false
end

function Chrome:toggleBars()
    if self._bars_visible then
        self:hideBars()
    else
        self:showBars()
    end
    return self._bars_visible
end

-- ============================================================================
-- Persistent Bottom-Center Outlined Monochrome Page Number Badge
-- ============================================================================

function Chrome:paintPageNumberBadge(bb, x, y, sw, sh, slot, total_pages)
    local text = ReaderChrome.formatPageBadge(slot, total_pages)
    local pt = Theme.scaleFont(13, self.text_scale)
    local tw, th = Theme.measureText(text, pt, true)
    local pad_x = 10
    local pad_y = 3
    local bw = math.min(sw - 16, tw + 2 * pad_x + 2)
    local bh = th + 2 * pad_y + 2
    local bx = math.floor(x + (sw - bw) / 2)
    local by = math.floor(y + sh - bh - 8)

    Theme.paintRect(bb, bx, by, bw, bh, Theme.WHITE)
    Theme.paintBorder(bb, bx, by, bw, bh, Theme.BORDER_THIN, Theme.BLACK)
    Theme.paintText(bb, bx + 1, by + 1, bw - 2, bh - 2, text, pt, {
        fg = Theme.BLACK,
        bg = Theme.WHITE,
        bold = true,
        align = "center",
    })
    self._last_page_badge = { text = text, x = bx, y = by, w = bw, h = bh }
end

-- ============================================================================
-- Jump Page Dialog, Long-Press 5-Item Menu, Transition & Unlock Overlays
-- ============================================================================

function Chrome:openJumpPageDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local slot = (self.reader and type(self.reader.getCurrentSlot) == "function")
        and self.reader:getCurrentSlot() or nil
    local cur_page = tonumber(options.current_page) or (slot and slot.progress_page) or 1
    local total_pages = tonumber(options.total_pages)
        or ((self.reader and type(self.reader.getTotalPages) == "function") and self.reader:getTotalPages())
        or 1
    local this = self

    local dlg = ModalSheet.showJumpPageDialog({
        title = _("跳转页码"),
        current_page = cur_page,
        total_pages = math.max(1, total_pages),
        text_scale = self.text_scale,
        ui_manager = options.ui_manager or self.ui_manager,
        screen = options.screen or self.screen,
        auto_show = options.auto_show,
        on_confirm = function(target_page)
            this.active_jump_dialog = nil
            if type(options.on_confirm) == "function" then
                options.on_confirm(target_page)
            elseif this.reader and type(this.reader.goToPage) == "function" then
                this.reader:goToPage(target_page)
            end
        end,
        on_close = function()
            this.active_jump_dialog = nil
        end,
    })
    self.active_jump_dialog = dlg
    return dlg
end

function Chrome:buildLongPressMenuItems(opts)
    local is_admin = self.is_admin == true
    if type(opts) == "table" and opts.is_admin ~= nil then
        is_admin = opts.is_admin == true
    elseif self.reader and self.reader.is_admin ~= nil then
        is_admin = self.reader.is_admin == true
    end

    local items = {
        { id = "zoom", value = "zoom", label = _("看大图（四象限 / HD 原图）") },
        { id = "full_refresh", value = "full_refresh", label = _("立即全刷清残影") },
        { id = "reload", value = "reload", label = _("重新加载当前页") },
        { id = "jump", value = "jump", label = _("跳转到指定页码") },
    }
    if is_admin then
        items[#items + 1] = { id = "set_cover", value = "set_cover", label = _("设为作品封面") }
    end
    return items
end

function Chrome:showPageLongPressMenu(opts)
    local options = type(opts) == "table" and opts or {}
    local items = self:buildLongPressMenuItems(options)
    local this = self

    local dlg = ModalSheet.showChoiceDialog({
        title = _("页面操作"),
        choices = items,
        text_scale = self.text_scale,
        ui_manager = options.ui_manager or self.ui_manager,
        screen = options.screen or self.screen,
        auto_show = options.auto_show,
        on_select = function(action_id)
            this.active_long_press_menu = nil
            if type(options.on_select) == "function" then
                options.on_select(action_id)
                return
            end
            if action_id == "zoom" then
                this:_handleZoomHdAction()
            elseif action_id == "full_refresh" then
                if this.reader and type(this.reader.triggerFullRefresh) == "function" then
                    this.reader:triggerFullRefresh()
                end
            elseif action_id == "reload" then
                if this.reader and type(this.reader.reloadCurrentPage) == "function" then
                    this.reader:reloadCurrentPage()
                end
            elseif action_id == "jump" then
                this:openJumpPageDialog()
            elseif action_id == "set_cover" then
                if this.reader and type(this.reader.setCurrentPageAsCover) == "function" then
                    this.reader:setCurrentPageAsCover()
                end
            end
        end,
        on_close = function()
            this.active_long_press_menu = nil
        end,
    })
    dlg.menu_items = items
    self.active_long_press_menu = dlg
    return dlg
end

function Chrome:showVolumeTransitionOverlay(opts)
    local options = type(opts) == "table" and opts or {}
    local dir = options.direction or "next"
    local cur_book = options.current_book or (self.reader and self.reader.book)
    local target_book = options.target_book
    local cur_title = type(cur_book) == "table" and (cur_book.title or cur_book.name or tostring(cur_book.id or ""))
        or ""
    local tgt_title = type(target_book) == "table"
        and (target_book.title or target_book.name or tostring(target_book.id or "")) or nil

    local msg_lines = {}
    if dir == "prev" then
        msg_lines[#msg_lines + 1] = _("当前卷：") .. cur_title
        if tgt_title then
            msg_lines[#msg_lines + 1] = _("上一卷：") .. tgt_title
        else
            msg_lines[#msg_lines + 1] = _("已是第一卷")
        end
    else
        msg_lines[#msg_lines + 1] = _("已完成：") .. cur_title
        if tgt_title then
            msg_lines[#msg_lines + 1] = _("下一卷：") .. tgt_title
        else
            msg_lines[#msg_lines + 1] = _("已是最新一卷")
        end
    end

    local this = self
    local dlg
    local row_btns = {}

    local return_btn = Theme.MonoButton:new{
        id = "return_bookshelf",
        text = _("返回书架"),
        text_scale = self.text_scale,
        callback = function()
            if dlg then
                dlg:close()
            end
            if type(options.on_return) == "function" then
                options.on_return()
            elseif this.reader and type(this.reader.close) == "function" then
                this.reader:close()
            end
        end,
    }
    row_btns[#row_btns + 1] = return_btn

    if target_book then
        local proceed_btn = Theme.MonoButton:new{
            id = "proceed_volume",
            text = (dir == "prev") and _("进入上一卷") or _("继续下一卷"),
            selected = true,
            text_scale = self.text_scale,
            callback = function()
                if dlg then
                    dlg:close()
                end
                if type(options.on_proceed) == "function" then
                    options.on_proceed(target_book)
                elseif this.reader then
                    if dir == "prev" and type(this.reader.prevVolume) == "function" then
                        this.reader:prevVolume({ start_page = "last" })
                    elseif type(this.reader.nextVolume) == "function" then
                        this.reader:nextVolume()
                    end
                end
            end,
        }
        row_btns[#row_btns + 1] = proceed_btn
    end

    local stay_btn = Theme.MonoButton:new{
        id = "stay",
        text = _("留在当前页"),
        text_scale = self.text_scale,
        callback = function()
            if dlg then
                dlg:close()
            end
        end,
    }

    dlg = ModalSheet.MonoDialog:new{
        title = (dir == "prev") and _("切换上一卷") or _("章节过渡"),
        message = table.concat(msg_lines, "\n"),
        buttons = { row_btns, { stay_btn } },
        text_scale = self.text_scale,
        ui_manager = options.ui_manager or self.ui_manager,
        screen = options.screen or self.screen,
        on_close = function()
            this.active_transition_dialog = nil
        end,
    }
    dlg.return_button = return_btn
    dlg.stay_button = stay_btn
    if target_book then
        dlg.proceed_button = row_btns[2]
    end

    local ui = H.getUIManager(options.ui_manager or self.ui_manager)
    if options.auto_show ~= false and type(ui) == "table" and type(ui.show) == "function" then
        dlg._shown_on_ui = ui
        ui:show(dlg)
    end
    self.active_transition_dialog = dlg
    return dlg
end

function Chrome:hideVolumeTransitionOverlay()
    if self.active_transition_dialog and type(self.active_transition_dialog.close) == "function" then
        self.active_transition_dialog:close()
    end
    self.active_transition_dialog = nil
end

-- INVARIANT(§1.5): Never retain plaintext archive password in dialog or chrome state after submit.
function Chrome:showUnlockArchiveDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local this = self
    local dlg
    dlg = ModalSheet.showTextInputDialog({
        title = _("加密归档解锁"),
        description = _("此卷受密码保护，请输入归档密码以解锁："),
        input = "",
        input_hint = _("输入密码"),
        text_type = "password",
        input_type = "string",
        confirm_text = _("解锁"),
        cancel_text = _("取消"),
        text_scale = self.text_scale,
        ui_manager = options.ui_manager or self.ui_manager,
        screen = options.screen or self.screen,
        auto_show = options.auto_show,
        prefer_native = options.prefer_native,
        on_confirm = function(raw_pwd, dialog_ref)
            local box = { pwd = tostring(raw_pwd or "") }
            if dialog_ref and type(dialog_ref.setText) == "function" then
                dialog_ref:setText("")
            end
            this.active_unlock_dialog = nil
            if type(options.on_submit) == "function" then
                options.on_submit(box.pwd)
            end
            box.pwd = nil
        end,
        on_cancel = function(dialog_ref)
            if dialog_ref and type(dialog_ref.setText) == "function" then
                dialog_ref:setText("")
            end
            this.active_unlock_dialog = nil
            if type(options.on_cancel) == "function" then
                options.on_cancel()
            end
        end,
        on_close = function()
            this.active_unlock_dialog = nil
        end,
    })
    self.active_unlock_dialog = dlg
    return dlg
end

-- ============================================================================
-- 5-Second Pure Monochrome Wireframe Tap-Zone Guide (scheduleIn/unschedule)
-- ============================================================================

-- INVARIANT(§1.6): Auto-dismiss uses scheduleIn/unschedule — NEVER UIManager:debounce.
function Chrome:showTapZoneGuide(opts)
    local options = type(opts) == "table" and opts or {}
    local duration = tonumber(options.duration_sec) or ReaderChrome.TAP_GUIDE_DURATION_SEC
    self._tap_guide_visible = true
    self._tap_guide_rects = H.getTapZoneRects(options.settings or self:_getEffectiveSettings())

    local ui = H.getUIManager(options.ui_manager or self.ui_manager)
    if type(ui) == "table" and type(ui.scheduleIn) == "function" then
        if self._tap_guide_timer_active and type(ui.unschedule) == "function" then
            ui:unschedule(self._tap_guide_dismiss_fn)
        end
        self._tap_guide_timer_active = true
        ui:scheduleIn(duration, self._tap_guide_dismiss_fn)
    end
    self:_setDirty("ui")
    return self._tap_guide_rects
end

function Chrome:hideTapZoneGuide()
    self._tap_guide_visible = false
    if self._tap_guide_timer_active then
        self._tap_guide_timer_active = false
        local ui = H.getUIManager(self.ui_manager)
        if type(ui) == "table" and type(ui.unschedule) == "function" then
            ui:unschedule(self._tap_guide_dismiss_fn)
        end
    end
    self:_setDirty("ui")
end

function Chrome:isTapZoneGuideVisible()
    return self._tap_guide_visible == true
end

function Chrome:_paintTapZoneGuide(bb, ox, oy, sw, sh)
    local rects = self._tap_guide_rects or H.getTapZoneRects(self:_getEffectiveSettings())
    local pt = Theme.scaleFont(16, self.text_scale)
    for i = 1, #rects do
        local r = rects[i]
        local rx = ox + math.floor(r.x * sw)
        local ry = oy + math.floor(r.y * sh)
        local rw = math.max(4, math.floor(r.w * sw))
        local rh = math.max(4, math.floor(r.h * sh))
        Theme.paintRect(bb, rx, ry, rw, rh, Theme.WHITE)
        Theme.paintBorder(bb, rx, ry, rw, rh, Theme.BORDER_THICK, Theme.BLACK)
        Theme.paintText(bb, rx + 4, ry + 4, math.max(1, rw - 8), math.max(1, rh - 8), H.actionLabel(r.action), pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "center",
        })
    end
end

-- ============================================================================
-- 3-Tab Zero-Scroll Auto-Paginated Settings Drawer (`MonoBottomSheet`)
-- ============================================================================

function Chrome:_makeScopeSubtitle(key, overrides)
    if self._active_scope ~= "series" or not self:_getSeriesId() then
        return nil
    end
    if type(overrides) == "table" and overrides[key] == true then
        return _("本系列覆盖")
    end
    return _("沿用全局")
end

function Chrome:_isSeriesKeyOverridden(key, overrides)
    return self._active_scope == "series" and self:_getSeriesId() ~= nil
        and type(overrides) == "table" and overrides[key] == true
end

function Chrome:_buildOptionBlock(key, title, options, eff, overrides, inner_w, rebuild_slots)
    local this = self
    local current_val = eff[key]
    local show_reset = self:_isSeriesKeyOverridden(key, overrides)
    return SettingOptionBlock:new{
        key = key,
        title = title,
        subtitle = self:_makeScopeSubtitle(key, overrides),
        value_label = H.findOptionLabel(options, current_val),
        show_reset = show_reset,
        width = inner_w,
        text_scale = self.text_scale,
        on_choose = function()
            local cdlg = ModalSheet.showChoiceDialog({
                title = title,
                choices = options,
                selected_value = current_val,
                text_scale = this.text_scale,
                ui_manager = this.ui_manager,
                screen = this.screen,
                on_select = function(val)
                    this.active_choice_dialog = nil
                    this:_applySettingValue(this._active_scope, key, val, rebuild_slots)
                end,
                on_close = function()
                    this.active_choice_dialog = nil
                end,
            })
            this.active_choice_dialog = cdlg
        end,
        on_reset = function()
            this:_clearSeriesSettingKey(key, rebuild_slots)
        end,
    }
end

function Chrome:_buildToggleBlock(key, title, eff, overrides, inner_w, rebuild_slots, extra_cb)
    local this = self
    local show_reset = self:_isSeriesKeyOverridden(key, overrides)
    return SettingToggleBlock:new{
        key = key,
        title = title,
        subtitle = self:_makeScopeSubtitle(key, overrides),
        value = eff[key] == true,
        show_reset = show_reset,
        width = inner_w,
        text_scale = self.text_scale,
        on_toggle = function(val)
            this:_applySettingValue(this._active_scope, key, val, rebuild_slots)
            if type(extra_cb) == "function" then
                extra_cb(val)
            end
        end,
        on_reset = function()
            this:_clearSeriesSettingKey(key, rebuild_slots)
        end,
    }
end

function Chrome:_buildStepperBlock(key, title, min_v, max_v, step_v, eff, overrides, inner_w)
    local this = self
    local show_reset = self:_isSeriesKeyOverridden(key, overrides)
    return SettingStepperBlock:new{
        key = key,
        title = title,
        value = tonumber(eff[key]) or min_v,
        min = min_v,
        max = max_v,
        step = step_v,
        unit = "%",
        show_reset = show_reset,
        width = inner_w,
        text_scale = self.text_scale,
        on_change = function(val)
            this:_applySettingValue(this._active_scope, key, val, false)
        end,
        on_reset = function()
            this:_clearSeriesSettingKey(key, false)
        end,
    }
end

function Chrome:_buildPinnedDrawerBlocks(inner_w, overrides)
    local this = self
    local tab = self._active_settings_tab
    local has_series = self:_getSeriesId() ~= nil
    if not has_series then
        self._active_scope = "global"
    end

    local tab_bar = ButtonRowBlock:new{
        id = "settings_tabs",
        width = inner_w,
        text_scale = self.text_scale,
        buttons = {
            Theme.MonoButton:new{
                id = "tab_reading_mode",
                text = _("阅读模式"),
                selected = (tab == ReaderChrome.TAB_READING_MODE),
                font_size = 14,
                text_scale = self.text_scale,
                callback = function()
                    this:selectSettingsTab(ReaderChrome.TAB_READING_MODE)
                end,
            },
            Theme.MonoButton:new{
                id = "tab_general",
                text = _("常规"),
                selected = (tab == ReaderChrome.TAB_GENERAL),
                font_size = 14,
                text_scale = self.text_scale,
                callback = function()
                    this:selectSettingsTab(ReaderChrome.TAB_GENERAL)
                end,
            },
            Theme.MonoButton:new{
                id = "tab_color_filter",
                text = _("色彩滤镜"),
                selected = (tab == ReaderChrome.TAB_COLOR_FILTER),
                font_size = 14,
                text_scale = self.text_scale,
                callback = function()
                    this:selectSettingsTab(ReaderChrome.TAB_COLOR_FILTER)
                end,
            },
        },
    }

    local scope_bar = ButtonRowBlock:new{
        id = "settings_scope",
        width = inner_w,
        text_scale = self.text_scale,
        weights = { 1, 1, 1.3 },
        buttons = {
            Theme.MonoButton:new{
                id = "scope_series",
                text = _("当前系列"),
                selected = (self._active_scope == "series" and has_series),
                enabled = has_series,
                font_size = 13,
                text_scale = self.text_scale,
                callback = function()
                    this:setSettingsScope("series")
                end,
            },
            Theme.MonoButton:new{
                id = "scope_global",
                text = _("全局默认"),
                selected = (self._active_scope == "global" or not has_series),
                font_size = 13,
                text_scale = self.text_scale,
                callback = function()
                    this:setSettingsScope("global")
                end,
            },
            Theme.MonoButton:new{
                id = "reset_series_overrides",
                text = _("重置本系列覆盖"),
                enabled = has_series and H.hasAnySeriesOverride(overrides),
                font_size = 13,
                text_scale = self.text_scale,
                callback = function()
                    this:_resetAllSeriesOverrides()
                end,
            },
        },
    }

    return { tab_bar, scope_bar }
end

function Chrome:buildSettingsTabBlocks(tab_idx, inner_w)
    local eff, overrides = self:_getEffectiveSettings()
    local w = inner_w or math.max(240, self:_getScreenMetrics().w - 28)
    local this = self

    if tab_idx == ReaderChrome.TAB_READING_MODE then
        return {
            self:_buildOptionBlock("reading_mode", _("阅读模式"), ReaderChrome.READING_MODE_OPTIONS, eff, overrides, w, true),
            self:_buildOptionBlock("screen_rotation", _("屏幕旋转"), ReaderChrome.SCREEN_ROTATION_OPTIONS, eff, overrides, w, true),
            self:_buildOptionBlock("scale_type", _("缩放类型"), ReaderChrome.SCALE_TYPE_OPTIONS, eff, overrides, w, false),
            self:_buildOptionBlock("zoom_start_position", _("缩放起始位置"), ReaderChrome.ZOOM_START_OPTIONS, eff, overrides, w, false),
            self:_buildToggleBlock("landscape_zoom_wide", _("横屏自动缩放宽图"), eff, overrides, w, false),
            self:_buildToggleBlock("tap_pan_wide_first", _("点击翻页优先平移宽图"), eff, overrides, w, false),
            self:_buildToggleBlock("auto_crop", _("自动裁切白边"), eff, overrides, w, false),
            self:_buildToggleBlock("split_wide_pages", _("宽幅双页自动拆分"), eff, overrides, w, true),
            self:_buildToggleBlock("reverse_split_order", _("反转拆分顺序"), eff, overrides, w, true),
            self:_buildToggleBlock("rotate_wide_pages", _("旋转宽幅双页适配屏幕"), eff, overrides, w, false),
            self:_buildToggleBlock("rotate_wide_reverse", _("反向旋转 180°"), eff, overrides, w, false),
            self:_buildOptionBlock("dual_page_mode", _("单页并排合并双页"), ReaderChrome.DUAL_PAGE_OPTIONS, eff, overrides, w, true),
            self:_buildToggleBlock("cover_first", _("双页首页单放（Cover First）"), eff, overrides, w, true),
            self:_buildOptionBlock("tap_zone_scheme", _("点击区域方案"), ReaderChrome.TAP_ZONE_SCHEME_OPTIONS, eff, overrides, w, false),
            self:_buildOptionBlock("tap_zone_invert", _("点击区翻转"), ReaderChrome.TAP_ZONE_INVERT_OPTIONS, eff, overrides, w, false),
        }
    elseif tab_idx == ReaderChrome.TAB_GENERAL then
        local fl_row = ButtonRowBlock:new{
            key = "native_frontlight",
            width = w,
            text_scale = self.text_scale,
            buttons = {
                Theme.MonoButton:new{
                    id = "open_frontlight_dialog",
                    text = _("打开设备原生前光/色温面板"),
                    font_size = 15,
                    bold = true,
                    text_scale = self.text_scale,
                    callback = function()
                        this:triggerFrontlightDialog()
                    end,
                },
            },
        }
        return {
            self:_buildToggleBlock("show_page_number", _("显示底部页码"), eff, overrides, w, false),
            self:_buildToggleBlock("always_show_chapter_transition", _("始终显示切卷过渡页"), eff, overrides, w, false),
            self:_buildToggleBlock("show_tap_zone_guide", _("显示点击区引导"), eff, overrides, w, false, function(val)
                if val then
                    this:showTapZoneGuide()
                end
            end),
            self:_buildToggleBlock("invert_hw_keys", _("反转实体翻页键"), eff, overrides, w, false),
            self:_buildOptionBlock(
                "full_refresh_policy",
                _("全刷消残影策略"),
                ReaderChrome.FULL_REFRESH_POLICY_OPTIONS,
                eff,
                overrides,
                w,
                false
            ),
            self:_buildOptionBlock(
                "swipe_animation",
                _("分段刷新"),
                ReaderChrome.SWIPE_ANIMATION_OPTIONS,
                eff,
                overrides,
                w,
                false
            ),
            fl_row,
        }
    end

    -- Tab 2: 色彩滤镜
    local presets_row = ButtonRowBlock:new{
        key = "levels_presets",
        width = w,
        text_scale = self.text_scale,
        weights = { 1, 1.5 },
        buttons = {
            Theme.MonoButton:new{
                id = "preset_original_off",
                text = _("原图关闭"),
                selected = (eff.levels_enabled ~= true),
                font_size = 13,
                text_scale = self.text_scale,
                callback = function()
                    this:_applyLevelsPreset(this._active_scope, "off")
                end,
            },
            Theme.MonoButton:new{
                id = "preset_eink_contrast",
                text = _("墨水屏净底强对比 12/88/46"),
                selected = (eff.levels_enabled == true and eff.levels_black_point == 12
                    and eff.levels_white_point == 88 and eff.levels_gamma == 46),
                font_size = 13,
                text_scale = self.text_scale,
                callback = function()
                    this:_applyLevelsPreset(this._active_scope, "eink_contrast")
                end,
            },
        },
    }

    local color_blocks = {
        presets_row,
        self:_buildToggleBlock("levels_enabled", _("净底强对比（色阶）"), eff, overrides, w, false),
        self:_buildStepperBlock("levels_black_point", _("输入黑场"), 0, 95, 1, eff, overrides, w),
        self:_buildStepperBlock("levels_white_point", _("输入白场"), 5, 100, 1, eff, overrides, w),
        self:_buildStepperBlock("levels_gamma", _("伽马中点"), 5, 95, 1, eff, overrides, w),
        self:_buildToggleBlock("invert_colors", _("反色模式"), eff, overrides, w, false),
    }

    -- Grayscale toggle ONLY shown on color e-ink screens (Device:hasColorScreen() == true).
    if H.hasColorScreen(self.device) then
        color_blocks[#color_blocks + 1] = self:_buildToggleBlock(
            "grayscale_mode",
            _("灰度模式"),
            eff,
            overrides,
            w,
            false
        )
    end

    return color_blocks
end

function Chrome:_refreshSettingsSheet(reset_page)
    local sheet = self.active_settings_sheet
    if not sheet then
        return
    end
    local overrides = select(2, self:_getEffectiveSettings())
    local inner_w = math.max(200, sheet.width - 2 * sheet._pad_x)
    local pinned = self:_buildPinnedDrawerBlocks(inner_w, overrides)
    local blocks = self:buildSettingsTabBlocks(self._active_settings_tab, inner_w)
    sheet:setPinnedBlocks(pinned)
    sheet:setBlocks(blocks, reset_page)
end

function Chrome:selectSettingsTab(tab_idx)
    if tab_idx == "reading_mode" then
        tab_idx = ReaderChrome.TAB_READING_MODE
    elseif tab_idx == "general" then
        tab_idx = ReaderChrome.TAB_GENERAL
    elseif tab_idx == "color_filter" then
        tab_idx = ReaderChrome.TAB_COLOR_FILTER
    end
    if tab_idx ~= ReaderChrome.TAB_READING_MODE and tab_idx ~= ReaderChrome.TAB_GENERAL
        and tab_idx ~= ReaderChrome.TAB_COLOR_FILTER then
        tab_idx = ReaderChrome.TAB_READING_MODE
    end
    self._active_settings_tab = tab_idx
    self:_refreshSettingsSheet(true)
    return self._active_settings_tab
end

function Chrome:setSettingsScope(scope)
    if scope == "series" and self:_getSeriesId() ~= nil then
        self._active_scope = "series"
    else
        self._active_scope = "global"
    end
    self:_refreshSettingsSheet(false)
    return self._active_scope
end

function Chrome:getSettingsScope()
    return self._active_scope
end

function Chrome:getActiveSettingsTab()
    return self._active_settings_tab
end

function Chrome:openSettingsDrawer(opts)
    local options = type(opts) == "table" and opts or {}
    if options.tab ~= nil then
        if options.tab == "reading_mode" then
            self._active_settings_tab = ReaderChrome.TAB_READING_MODE
        elseif options.tab == "general" then
            self._active_settings_tab = ReaderChrome.TAB_GENERAL
        elseif options.tab == "color_filter" then
            self._active_settings_tab = ReaderChrome.TAB_COLOR_FILTER
        else
            self._active_settings_tab = options.tab
        end
    end
    if options.scope == "global" or options.scope == "series" then
        self._active_scope = (options.scope == "series" and self:_getSeriesId() ~= nil) and "series" or "global"
    elseif self:_getSeriesId() == nil then
        self._active_scope = "global"
    end

    local metrics = self:_getScreenMetrics()
    local pad_x = math.floor(14 * self.text_scale + 0.5)
    local sheet_w = math.floor(tonumber(options.width) or metrics.w)
    local inner_w = math.max(200, sheet_w - 2 * pad_x)
    local overrides = select(2, self:_getEffectiveSettings())

    local pinned = self:_buildPinnedDrawerBlocks(inner_w, overrides)
    local blocks = self:buildSettingsTabBlocks(self._active_settings_tab, inner_w)
    local this = self

    local sheet = ModalSheet.MonoBottomSheet:new{
        title = _("阅读设置"),
        pinned_blocks = pinned,
        blocks = blocks,
        width = sheet_w,
        max_height = options.max_height or math.floor(metrics.h * 0.72),
        text_scale = self.text_scale,
        ui_manager = options.ui_manager or self.ui_manager,
        screen = options.screen or self.screen,
        on_close = function()
            this.active_settings_sheet = nil
            if type(options.on_close) == "function" then
                options.on_close()
            end
        end,
    }
    self.active_settings_sheet = sheet

    local ui = H.getUIManager(options.ui_manager or self.ui_manager)
    if options.auto_show ~= false and type(ui) == "table" and type(ui.show) == "function" then
        sheet._shown_on_ui = ui
        ui:show(sheet)
    end
    return sheet
end

-- ============================================================================
-- Hit-Testing, Dismiss Layer Stack, Painting & Cleanup
-- ============================================================================

function Chrome:dismissTopLayer()
    if self._tap_guide_visible then
        self:hideTapZoneGuide()
        return true
    end
    if self.active_choice_dialog and not self.active_choice_dialog._closed then
        self.active_choice_dialog:close()
        return true
    end
    if self.active_settings_sheet and not self.active_settings_sheet._closed then
        self.active_settings_sheet:close()
        return true
    end
    if self.active_long_press_menu and not self.active_long_press_menu._closed then
        self.active_long_press_menu:close()
        return true
    end
    if self.active_transition_dialog and not self.active_transition_dialog._closed then
        self.active_transition_dialog:close()
        return true
    end
    if self.active_unlock_dialog and not self.active_unlock_dialog._closed then
        self.active_unlock_dialog:close()
        return true
    end
    if self.active_jump_dialog and not self.active_jump_dialog._closed then
        self.active_jump_dialog:close()
        return true
    end
    if self._bars_visible then
        self:hideBars()
        return true
    end
    return false
end

function Chrome:handleTap(arg, ges)
    if self._tap_guide_visible then
        self:hideTapZoneGuide()
        return true
    end
    local g = H.extractGesture(arg, ges)
    if not self._bars_visible or type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    if self.top_bar and Theme.rectContainsPoint(self.top_bar.dimen, g.pos) then
        self.top_bar:onTap(g)
        return true
    end
    for i = 1, #(self.jump_bar_buttons or {}) do
        local btn = self.jump_bar_buttons[i]
        if btn and Theme.rectContainsPoint(btn.dimen, g.pos) then
            btn:onTap(g)
            return true
        end
    end
    for i = 1, #(self.action_bar_buttons or {}) do
        local btn = self.action_bar_buttons[i]
        if btn and Theme.rectContainsPoint(btn.dimen, g.pos) then
            btn:onTap(g)
            return true
        end
    end
    if self._bottom_chrome_dimen and Theme.rectContainsPoint(self._bottom_chrome_dimen, g.pos) then
        return true
    end
    return false
end

Chrome.onTap = Chrome.handleTap
Chrome.onTapSelect = Chrome.handleTap

function Chrome:handleHold(arg, ges)
    local g = H.extractGesture(arg, ges)
    if not self._bars_visible or type(g) ~= "table" or type(g.pos) ~= "table" then
        return false
    end
    for i = 1, #(self.action_bar_buttons or {}) do
        local btn = self.action_bar_buttons[i]
        if btn and Theme.rectContainsPoint(btn.dimen, g.pos) then
            return btn:onHold(g)
        end
    end
    return false
end

Chrome.onHold = Chrome.handleHold
Chrome.onHoldSelect = Chrome.handleHold

function Chrome:paintTo(bb, x, y)
    local metrics = self:_getScreenMetrics()
    local ox = math.floor(x or 0)
    local oy = math.floor(y or 0)
    local sw = metrics.w
    local sh = metrics.h
    self.dimen = Theme.newGeom(ox, oy, sw, sh)

    if self._tap_guide_visible then
        self:_paintTapZoneGuide(bb, ox, oy, sw, sh)
    end

    if not self._bars_visible then
        return
    end

    -- 1. Wake-up top bar (white bg + 1px black bottom rule).
    if self.top_bar then
        self.top_bar.width = sw
        self.top_bar:_recomputeSize()
        self.top_bar:paintTo(bb, ox, oy)
    end

    -- 2. Bottom container: slider-free RTL-mirrored jump bar + 5-button action bar (DPI-aware heights).
    local bm = self:_computeBottomBarMetrics()
    local pad_x = bm.pad_x
    local pad_y = bm.pad_y
    local gap = bm.gap
    local jump_h = bm.jump_h
    local act_h = bm.act_h
    local bottom_h = bm.bottom_h
    local bottom_y = oy + sh - bottom_h
    self._bottom_chrome_dimen = Theme.newGeom(ox, bottom_y, sw, bottom_h)

    Theme.paintRect(bb, ox, bottom_y, sw, bottom_h, Theme.WHITE)
    Theme.paintRect(bb, ox, bottom_y, sw, Theme.BORDER_THICK, Theme.BLACK)

    -- Paint jump bar row (weighted: outer vol buttons 1.1, -1/+1 0.7, center page readout 1.8)
    local inner_w = math.max(120, sw - 2 * pad_x)
    local jump_y = bottom_y + Theme.BORDER_THICK + pad_y
    local j_btns = self.jump_bar_buttons or {}
    local j_weights = { 1.1, 0.7, 1.8, 0.7, 1.1 }
    local j_total_w = 5.4
    local j_avail = math.max(5 * 24, inner_w - 4 * gap)
    local jx = ox + pad_x
    for i = 1, #j_btns do
        local btn = j_btns[i]
        local w = (i == #j_btns) and math.max(24, (ox + sw - pad_x) - jx)
            or math.max(24, math.floor(j_avail * (j_weights[i] or 1) / j_total_w))
        btn.width = w
        btn.height = jump_h
        btn:_recomputeSize()
        btn:paintTo(bb, jx, jump_y)
        jx = jx + w + gap
    end

    local div_y = jump_y + jump_h + pad_y
    Theme.paintRect(bb, ox, div_y, sw, Theme.BORDER_THIN, Theme.BLACK)

    -- Paint 5 equal-width bottom action buttons
    local act_y = div_y + Theme.BORDER_THIN + pad_y
    local a_btns = self.action_bar_buttons or {}
    local n_act = #a_btns
    if n_act > 0 then
        local a_avail = math.max(n_act * 24, inner_w - (n_act - 1) * gap)
        local ax = ox + pad_x
        for i = 1, n_act do
            local btn = a_btns[i]
            local w = (i == n_act) and math.max(24, (ox + sw - pad_x) - ax)
                or math.max(24, math.floor(a_avail / n_act))
            btn.width = w
            btn.height = act_h
            btn:_recomputeSize()
            btn:paintTo(bb, ax, act_y)
            ax = ax + w + gap
        end
    end
end

function Chrome:onCloseWidget()
    self:hideTapZoneGuide()
    if self.active_choice_dialog and not self.active_choice_dialog._closed then
        self.active_choice_dialog:close()
    end
    if self.active_settings_sheet and not self.active_settings_sheet._closed then
        self.active_settings_sheet:close()
    end
    if self.active_long_press_menu and not self.active_long_press_menu._closed then
        self.active_long_press_menu:close()
    end
    if self.active_transition_dialog and not self.active_transition_dialog._closed then
        self.active_transition_dialog:close()
    end
    if self.active_unlock_dialog and not self.active_unlock_dialog._closed then
        self.active_unlock_dialog:close()
    end
    if self.active_jump_dialog and not self.active_jump_dialog._closed then
        self.active_jump_dialog:close()
    end
    self._bars_visible = false
end

ReaderChrome.ButtonRowBlock = ButtonRowBlock
ReaderChrome.SettingOptionBlock = SettingOptionBlock
ReaderChrome.SettingToggleBlock = SettingToggleBlock
ReaderChrome.SettingStepperBlock = SettingStepperBlock
ReaderChrome.Chrome = Chrome

function ReaderChrome.new(a, b)
    local opts = (a == ReaderChrome) and b or a
    return Chrome:new(type(opts) == "table" and opts or {})
end

return ReaderChrome
