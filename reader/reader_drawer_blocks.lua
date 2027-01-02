--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1-bit e-ink settings row blocks & 3-Tab zero-scroll settings drawer builder
for `reader/reader_chrome.lua` (UD-01, UD-06, INVARIANT §1.6):
- Four reusable 1-bit focusable row widgets (`ButtonRowBlock`,
  `SettingOptionBlock`, `SettingToggleBlock`, `SettingStepperBlock`) supporting
  both direct `(ges)` and dual-arg `(arg, ges)` touch dispatch.
- Pinned 2-row drawer header (3-Tab bar + series/global scope & reset bar).
- 3-Tab (`阅读模式 / 常规 / 色彩滤镜`) zero-scroll paginated block assembly
  with color-screen-only grayscale gating (`Device:hasColorScreen()`).
- Factory-built (`DrawerBlocks.build(deps)`) receiving `Theme`, `ModalSheet`,
  option tables, and gettext to prevent circular `require` and `loadFresh`
  cache pollution.
--]]--

-- INVARIANT(§1.6)

local ok_i18n_mod, I18nMod = pcall(require, "ui.i18n")
local function defaultTranslate(s)
    local mod = package.loaded["ui.i18n"] or (ok_i18n_mod and I18nMod) or nil
    if type(mod) == "table" and type(mod.t) == "function" then
        return mod.t(s)
    end
    return s
end

local DrawerBlocks = {}

-- ============================================================================
-- Internal Helper Namespace (zero module-level UI singletons, §1.6)
-- ============================================================================

local D = {}

function D.getUIManager(Theme, explicit_ui)
    if type(explicit_ui) ~= "nil" then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
end

function D.getDevice(Theme, explicit_device)
    if type(explicit_device) ~= "nil" then
        return explicit_device
    end
    return Theme.safeRequire("device")
end

-- Device:hasColorScreen() MUST be called with colon + parentheses.
function D.hasColorScreen(Theme, device)
    local dev = D.getDevice(Theme, device)
    local fn = Theme.getMethod(dev, "hasColorScreen")
    if fn then
        local ok, val = pcall(fn, dev)
        if ok then
            return val == true
        end
    end
    return false
end

local DRAWER_KEY_TO_CANONICAL = {
    screen_rotation = "rotation_mode",
    zoom_start_position = "zoom_start",
    landscape_zoom_wide = "landscape_auto_zoom_wide",
    rotate_wide_reverse = "rotate_wide_180",
    show_tap_zone_guide = "show_tap_guide",
    full_refresh_policy = "refresh_policy",
    swipe_animation = "swipe_mode",
    levels_enabled = "level_enabled",
    levels_black_point = "level_black",
    levels_white_point = "level_white",
    levels_gamma = "level_center",
}

function D.resolveEffectiveValue(key, eff)
    if type(eff) ~= "table" then
        return nil
    end
    local val = eff[key]
    local canon = DRAWER_KEY_TO_CANONICAL[key]
    if val == nil and canon then
        val = eff[canon]
    end
    if key == "screen_rotation" or key == "rotation_mode" then
        if val == "follow" then
            return "auto"
        elseif val == "portrait_inverted" then
            return "portrait_reversed"
        end
    elseif key == "reading_mode" and val == "vertical_paged" then
        return "vertical"
    elseif key == "full_refresh_policy" or key == "refresh_policy" then
        if val == "smart" then
            return "smart_ghosting"
        elseif val == "koreader" then
            return "follow_koreader"
        end
    end
    return val
end

function D.isKeyOverridden(key, overrides)
    if type(overrides) ~= "table" then
        return false
    end
    if overrides[key] == true then
        return true
    end
    local canon = DRAWER_KEY_TO_CANONICAL[key]
    return canon ~= nil and overrides[canon] == true
end

function D.findOptionLabel(options, value)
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

function D.hasAnySeriesOverride(overrides)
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

function D.extractGesture(arg, ges)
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

function D.ensureInputContainerInit(Theme, widget)
    if type(widget._ordered_touch_zones) == "nil" then
        if type(Theme.BaseWidget._init) == "function" then
            Theme.BaseWidget._init(widget)
        end
        widget._zones = widget._zones or {}
        widget._ordered_touch_zones = widget._ordered_touch_zones or {}
    end
end

function D.resolveOptions(Options, getter_name, table_name)
    if type(Options) == "table" then
        local getter = Options[getter_name]
        if type(getter) == "function" then
            return getter()
        end
        if type(Options[table_name]) == "table" then
            return Options[table_name]
        end
    end
    return {}
end

function D.resolveRemoteEnabled(chrome, override)
    if override ~= nil then
        return override
    end
    return function()
        return chrome.reader ~= nil
            and type(chrome.reader._isRemoteControlEnabled) == "function"
            and chrome.reader:_isRemoteControlEnabled()
    end
end

-- ============================================================================
-- Reusable 1-Bit Paged Drawer Blocks (Guaranteed Zero-Empty-Row FocusLayout)
-- ============================================================================

-- Horizontal row of equal-width (or weighted) MonoButtons for pinned tabs, scope, presets, actions.
local function buildButtonRowBlock(Theme)
    local ButtonRowBlock = Theme.BaseWidget:extend{
        buttons = nil,
        weights = nil,
        header_badge = nil,
        screen = nil,
        width = 600,
        height = nil,
        gap = 6,
        text_scale = 1.0,
        is_focusable = false,
    }

    function ButtonRowBlock:init()
        D.ensureInputContainerInit(Theme, self)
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
        local badge_h, badge_gap = 0, 0
        if type(self.header_badge) == "string" and self.header_badge ~= "" then
            local badge_pt = Theme.scaleFont(12, self.text_scale)
            badge_h = Theme.lineHeight(badge_pt, false) + 6
            badge_gap = 4
        end
        self._btn_row_h = math.floor(h)
        self._badge_h = badge_h
        self._badge_gap = badge_gap
        self._size = Theme.newGeom(
            0, 0, math.max(120, math.floor(self.width or 600)), self._btn_row_h + badge_h + badge_gap
        )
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
        local g = D.extractGesture(arg, ges)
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
        local g = D.extractGesture(arg, ges)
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

        local cur_y = ry
        if type(self.header_badge) == "string" and self.header_badge ~= "" and (self._badge_h or 0) > 0 then
            local surf = (type(Theme.surface) == "function") and Theme.surface(self.screen) or Theme.WHITE
            local ink = (type(Theme.ink) == "function") and Theme.ink(self.screen) or Theme.BLACK
            local tokens = type(Theme.resolvePaletteTokens) == "function" and Theme.resolvePaletteTokens(self.screen) or nil
            local bcol = (tokens and type(tokens.border_subtle) ~= "nil") and tokens.border_subtle or ink
            local bh = self._badge_h
            Theme.paintRect(bb, rx, cur_y, sz.w, bh, surf)
            Theme.paintBorder(bb, rx, cur_y, sz.w, bh, Theme.BORDER_THIN, bcol)
            Theme.paintText(
                bb, rx + 6, cur_y + 1, math.max(1, sz.w - 12), math.max(1, bh - 2),
                self.header_badge, Theme.scaleFont(12, self.text_scale),
                { fg = ink, bg = surf, bold = false, align = "left" }
            )
            cur_y = cur_y + bh + (self._badge_gap or 4)
        end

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

        local btn_h = self._btn_row_h or math.max(24, sz.h - (cur_y - ry))
        local cx = rx
        for i = 1, n do
            local btn = self.buttons[i]
            local w = (type(self.weights) == "table" and tonumber(self.weights[i])) or 1
            local bw = (i == n) and math.max(24, (rx + sz.w) - cx)
                or math.max(24, math.floor(avail * w / total_weight))
            btn.width = bw
            btn.height = btn_h
            if type(btn._recomputeSize) == "function" then
                btn:_recomputeSize()
            end
            btn:paintTo(bb, cx, cur_y)
            cx = cx + bw + gap
        end
    end

    return ButtonRowBlock
end

-- Option selector row with scope status subtitle + optional per-item reset button.
local function buildSettingOptionBlock(Theme, tr)
    local SettingOptionBlock = Theme.BaseWidget:extend{
        key = "",
        title = "",
        subtitle = nil,
        value_label = "",
        show_reset = false,
        on_choose = nil,
        on_reset = nil,
        screen = nil,
        width = 600,
        text_scale = 1.0,
        is_focusable = false,
    }

    function SettingOptionBlock:init()
        D.ensureInputContainerInit(Theme, self)
        self.text_scale = Theme.clampTextScale(self.text_scale)
        local this = self
        local val_pt = Theme.scaleFont(14, self.text_scale)
        local btn_h = math.max(32, math.floor(34 * self.text_scale + 0.5), Theme.lineHeight(val_pt, true) + 14)
        local subtle_r = Theme.SUBTLE_RADIUS or 4
        self.value_button = Theme.MonoButton:new{
            text = tostring(self.value_label or ""),
            height = btn_h,
            font_size = 14,
            corner_radius = subtle_r,
            border_token = "border_subtle",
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
                text = tr("恢复"),
                height = btn_h,
                font_size = 13,
                corner_radius = subtle_r,
                border_token = "border_subtle",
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
        local g = D.extractGesture(arg, ges)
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
        local g = D.extractGesture(arg, ges)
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

        local surf = (type(Theme.surface) == "function") and Theme.surface(self.screen) or Theme.WHITE
        local ink = (type(Theme.ink) == "function") and Theme.ink(self.screen) or Theme.BLACK
        local tokens = type(Theme.resolvePaletteTokens) == "function" and Theme.resolvePaletteTokens(self.screen) or nil
        local div_col = (tokens and type(tokens.divider) ~= "nil") and tokens.divider or ink
        local sub_fg = (tokens and type(tokens.ink_muted) ~= "nil") and tokens.ink_muted or ink
        Theme.paintRect(bb, rx, ry, sz.w, sz.h, surf)
        Theme.paintRect(bb, rx, ry + sz.h - 1, sz.w, Theme.BORDER_THIN, div_col)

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
                fg = ink, bg = surf, bold = true, align = "left",
            })
            Theme.paintText(bb, rx + pad_x, top_y + th + gap_y, text_w, sh, self.subtitle, sub_pt, {
                fg = sub_fg, bg = surf, bold = false, align = "left",
            })
        else
            Theme.paintText(bb, rx + pad_x, ry, text_w, sz.h, self.title, title_pt, {
                fg = ink, bg = surf, bold = true, align = "left",
            })
        end
    end

    return SettingOptionBlock
end

-- Wrapper for MonoToggleRow + optional series per-item reset button.
local function buildSettingToggleBlock(Theme, tr)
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
        D.ensureInputContainerInit(Theme, self)
        self.text_scale = Theme.clampTextScale(self.text_scale)
        local this = self
        local reset_pt = Theme.scaleFont(13, self.text_scale)
        local reset_tw = Theme.measureText(tr("恢复"), reset_pt, false)
        local reset_w = self.show_reset
            and math.max(56, math.floor(62 * self.text_scale + 0.5), math.floor((reset_tw or 0) + 24)) or 0
        local reset_h = math.max(30, math.floor(32 * self.text_scale + 0.5), Theme.lineHeight(reset_pt, false) + 12)
        local gap = self.show_reset and 6 or 0
        local toggle_w = math.max(140, math.floor(self.width or 600) - reset_w - gap)
        self.toggle = Theme.MonoToggleRow:new{
            title = self.title,
            subtitle = self.subtitle,
            value = self.value == true,
            width = toggle_w,
            divider_token = "divider",
            text_scale = self.text_scale,
            callback = function(val)
                if type(this.on_toggle) == "function" then
                    this.on_toggle(val, this)
                end
            end,
        }
        if self.show_reset == true then
            self.reset_button = Theme.MonoButton:new{
                text = tr("恢复"),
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
        local g = D.extractGesture(arg, ges)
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
        local g = D.extractGesture(arg, ges)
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

    return SettingToggleBlock
end

-- Wrapper for MonoStepper + optional series per-item reset button.
local function buildSettingStepperBlock(Theme, tr)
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
        D.ensureInputContainerInit(Theme, self)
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
            divider_token = "divider",
            text_scale = self.text_scale,
            on_change = function(val)
                if type(this.on_change) == "function" then
                    this.on_change(val, this)
                end
            end,
        }
        if self.show_reset == true then
            self.reset_button = Theme.MonoButton:new{
                text = tr("恢复"),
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
        local g = D.extractGesture(arg, ges)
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
        local g = D.extractGesture(arg, ges)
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

    return SettingStepperBlock
end

-- ============================================================================
-- 3-Tab Zero-Scroll Auto-Paginated Settings Drawer Assembler (`MonoBottomSheet`)
-- ============================================================================

local function buildDrawerMethods(Theme, ModalSheet, Options, blocks, tr)
    local ButtonRowBlock = blocks.ButtonRowBlock
    local SettingOptionBlock = blocks.SettingOptionBlock
    local SettingToggleBlock = blocks.SettingToggleBlock
    local SettingStepperBlock = blocks.SettingStepperBlock

    local TAB_READING_MODE = type(Options.TAB_READING_MODE) == "number" and Options.TAB_READING_MODE or 0
    local TAB_GENERAL = type(Options.TAB_GENERAL) == "number" and Options.TAB_GENERAL or 1
    local TAB_COLOR_FILTER = type(Options.TAB_COLOR_FILTER) == "number" and Options.TAB_COLOR_FILTER or 2

    local function attachToChrome(Chrome)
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
            local target_scope = (scope == "series" and type(series_id) ~= "nil") and "series" or "global"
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
                local kvs
                if preset_name == "eink_contrast" or preset_name == "clean_contrast" then
                    kvs = {
                        levels_enabled = true,
                        levels_black_point = 12,
                        levels_white_point = 88,
                        levels_gamma = 46,
                    }
                else
                    kvs = {
                        levels_enabled = false,
                        levels_black_point = 0,
                        levels_white_point = 100,
                        levels_gamma = 50,
                    }
                end
                if type(self._applySettingsBatch) == "function" then
                    self:_applySettingsBatch(target_scope, kvs, false, "levels_preset")
                else
                    for k, v in pairs(kvs) do
                        self:_applySettingValue(target_scope, k, v, false)
                    end
                end
                return
            end
            self:_notifySettingsChanged("levels_preset", false)
        end

        function Chrome:_makeScopeSubtitle(key, overrides)
            if self._active_scope ~= "series" or not self:_getSeriesId() then
                return nil
            end
            if D.isKeyOverridden(key, overrides) then
                return tr("本系列覆盖")
            end
            return tr("沿用全局")
        end

        function Chrome:_isSeriesKeyOverridden(key, overrides)
            return self._active_scope == "series" and type(self:_getSeriesId()) ~= "nil"
                and D.isKeyOverridden(key, overrides)
        end

        function Chrome:_buildOptionBlock(key, title, options, eff, overrides, inner_w, rebuild_slots)
            local this = self
            local current_val = D.resolveEffectiveValue(key, eff)
            local show_reset = self:_isSeriesKeyOverridden(key, overrides)
            local scr = type(self._getScreen) == "function" and self:_getScreen() or self.screen
            return SettingOptionBlock:new{
                key = key,
                title = title,
                subtitle = self:_makeScopeSubtitle(key, overrides),
                value_label = D.findOptionLabel(options, current_val),
                show_reset = show_reset,
                screen = scr,
                width = inner_w,
                text_scale = self.text_scale,
                on_choose = function()
                    local cdlg = ModalSheet.showChoiceDialog({
                        title = title,
                        choices = options,
                        selected_value = current_val,
                        text_scale = this.text_scale,
                        ui_manager = this.ui_manager,
                        screen = type(this._getScreen) == "function" and this:_getScreen() or this.screen,
                        is_remote_enabled = D.resolveRemoteEnabled(this),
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
                value = D.resolveEffectiveValue(key, eff) == true,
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
                value = tonumber(D.resolveEffectiveValue(key, eff)) or min_v,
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
            local has_series = type(self:_getSeriesId()) ~= "nil"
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
                        text = tr("阅读模式"),
                        selected = (tab == TAB_READING_MODE),
                        font_size = 14,
                        text_scale = self.text_scale,
                        callback = function()
                            this:selectSettingsTab(TAB_READING_MODE)
                        end,
                    },
                    Theme.MonoButton:new{
                        id = "tab_general",
                        text = tr("常规"),
                        selected = (tab == TAB_GENERAL),
                        font_size = 14,
                        text_scale = self.text_scale,
                        callback = function()
                            this:selectSettingsTab(TAB_GENERAL)
                        end,
                    },
                    Theme.MonoButton:new{
                        id = "tab_color_filter",
                        text = tr("色彩滤镜"),
                        selected = (tab == TAB_COLOR_FILTER),
                        font_size = 14,
                        text_scale = self.text_scale,
                        callback = function()
                            this:selectSettingsTab(TAB_COLOR_FILTER)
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
                        text = tr("当前系列"),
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
                        text = tr("全局默认"),
                        selected = (self._active_scope == "global" or not has_series),
                        font_size = 13,
                        text_scale = self.text_scale,
                        callback = function()
                            this:setSettingsScope("global")
                        end,
                    },
                    Theme.MonoButton:new{
                        id = "reset_series_overrides",
                        text = tr("重置本系列覆盖"),
                        enabled = has_series and D.hasAnySeriesOverride(overrides),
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

        function Chrome:_resolveOffloadCapabilities()
            local OffloadClient = Theme.safeRequire("reader.offload_client")
            local api_client = self.api_client or (type(self.reader) == "table" and self.reader.api_client or nil)
            local page_source = type(self.reader) == "table" and self.reader.page_source or nil
            if type(OffloadClient) == "table" and type(OffloadClient.resolveClientCapabilities) == "function" then
                return OffloadClient.resolveClientCapabilities(api_client, page_source), OffloadClient
            end
            return { offload_enabled = false, pipeline_rev = 1, dithers_set = {}, resamplers_set = {} }, OffloadClient
        end

        function Chrome:_applyServerOffloadPatch(patch)
            if type(patch) ~= "table" then
                return
            end
            local OffloadClient = Theme.safeRequire("reader.offload_client")
            local eff = self:_getEffectiveSettings()
            local raw_cur = type(eff) == "table" and eff.server_offload or nil
            local cur = (type(OffloadClient) == "table" and type(OffloadClient.normalizeOffloadConfig) == "function")
                and OffloadClient.normalizeOffloadConfig(raw_cur)
                or {
                    mode = "auto",
                    anti_moire = "auto",
                    dither = "floyd16",
                    sharpen = "standard",
                    anti_rainbow = false,
                    custom = {},
                }
            for k, v in pairs(patch) do
                cur[k] = v
            end
            local next_cfg = (type(OffloadClient) == "table"
                and type(OffloadClient.normalizeOffloadConfig) == "function")
                and OffloadClient.normalizeOffloadConfig(cur) or cur

            -- server_offload is strictly device-scoped (ReaderSettings.DEVICE_ONLY_KEYS).
            if self.reader_settings and type(self.reader_settings.setSetting) == "function" then
                self.reader_settings:setSetting("device", nil, "server_offload", next_cfg)
            else
                self._local_settings = self._local_settings or {}
                self._local_settings.server_offload = next_cfg
                if self.reader then
                    self.reader._fallback_settings = self.reader._fallback_settings or {}
                    self.reader._fallback_settings.server_offload = next_cfg
                    self.reader._fallback_render_gen = (self.reader._fallback_render_gen or 1) + 1
                end
            end

            if self.reader and self.reader.page_source
                and type(self.reader.page_source.cancelPrefetch) == "function" then
                pcall(self.reader.page_source.cancelPrefetch, self.reader.page_source, nil)
            end
            self:_notifySettingsChanged("server_offload", false)
        end

        function Chrome:formatOffloadStatusBadge(eff, is_color_override)
            local caps, OffloadClient = self:_resolveOffloadCapabilities()
            local cfg = (type(OffloadClient) == "table" and type(OffloadClient.normalizeOffloadConfig) == "function")
                and OffloadClient.normalizeOffloadConfig(type(eff) == "table" and eff.server_offload or nil)
                or { mode = "auto", anti_moire = "auto", dither = "floyd16", sharpen = "standard" }
            if caps.offload_enabled ~= true then
                return tr("服务端算力卸载：未开启（本机渲染）")
            end
            if cfg.mode == "off" then
                return tr("服务端算力卸载：已关闭（本机渲染）")
            end
            local is_color = (is_color_override ~= nil) and (is_color_override == true)
                or D.hasColorScreen(Theme, self.device)
            local grayscale = D.resolveEffectiveValue("grayscale_mode", eff) == true
            local want_mono = (not is_color) or grayscale

            local mode_labels = {
                crisp_bw = tr("锐利黑白"),
                balanced = tr("平衡"),
                fast = tr("极速"),
                custom = tr("自定义"),
            }
            local preset_lbl = (cfg.mode == "auto")
                and (want_mono and tr("锐利黑白") or tr("平衡"))
                or (mode_labels[cfg.mode] or tostring(cfg.mode))

            local am_labels = {
                auto = tr("智能防撞网"),
                pure = tr("纯净重采样"),
                strong = tr("强力去网"),
                off = tr("抗摩尔纹关"),
            }
            local parts = {
                preset_lbl,
                am_labels[cfg.anti_moire] or tr("智能防撞网"),
            }

            if want_mono then
                local dithers_set = type(caps.dithers_set) == "table" and caps.dithers_set or {}
                local eff_dither = cfg.dither or "floyd16"
                if eff_dither == "atkinson16" and not dithers_set.atkinson16 then
                    eff_dither = "floyd16"
                end
                local dither_labels = {
                    floyd16 = "Floyd",
                    atkinson16 = "Atkinson",
                    bayer16 = "Bayer",
                    none = tr("无抖动"),
                    preset = tr("预设抖动"),
                }
                parts[#parts + 1] = dither_labels[eff_dither] or "Floyd"
            end

            if (tonumber(caps.pipeline_rev) or 1) < 2 then
                parts[#parts + 1] = tr("兼容防糊已启用")
            end

            return string.format(tr("%s：%s"), tr("服务端卸载"), table.concat(parts, " · "))
        end

        function Chrome:_buildOffloadChipRow(key, badge_text, choices, selected_val, on_pick, width, scr)
            local btns = {}
            for i = 1, #choices do
                local item = choices[i]
                local val = item.value
                btns[i] = Theme.MonoButton:new{
                    id = item.id,
                    text = item.label,
                    selected = (selected_val == val),
                    font_size = 13,
                    screen = scr,
                    text_scale = self.text_scale,
                    callback = function()
                        on_pick(val)
                    end,
                }
            end
            return ButtonRowBlock:new{
                key = key,
                header_badge = badge_text,
                offload_badge_text = (key == "server_offload_mode") and badge_text or nil,
                screen = scr,
                width = width,
                text_scale = self.text_scale,
                buttons = btns,
            }
        end

        function Chrome:buildSettingsTabBlocks(tab_idx, inner_w)
            local eff, overrides = self:_getEffectiveSettings()
            local w = inner_w or math.max(240, self:_getScreenMetrics().w - 28)
            local this = self

            if tab_idx == TAB_READING_MODE then
                return {
                    self:_buildOptionBlock(
                        "reading_mode", tr("阅读模式"),
                        D.resolveOptions(Options, "getReadingModeOptions", "READING_MODE_OPTIONS"),
                        eff, overrides, w, true
                    ),
                    self:_buildOptionBlock(
                        "screen_rotation", tr("屏幕旋转"),
                        D.resolveOptions(Options, "getScreenRotationOptions", "SCREEN_ROTATION_OPTIONS"),
                        eff, overrides, w, true
                    ),
                    self:_buildOptionBlock(
                        "scale_type", tr("缩放类型"),
                        D.resolveOptions(Options, "getScaleTypeOptions", "SCALE_TYPE_OPTIONS"),
                        eff, overrides, w, false
                    ),
                    self:_buildOptionBlock(
                        "zoom_start_position", tr("缩放起始位置"),
                        D.resolveOptions(Options, "getZoomStartOptions", "ZOOM_START_OPTIONS"),
                        eff, overrides, w, false
                    ),
                    self:_buildToggleBlock("landscape_zoom_wide", tr("横屏自动缩放宽图"), eff, overrides, w, false),
                    self:_buildToggleBlock("tap_pan_wide_first", tr("点击翻页优先平移宽图"), eff, overrides, w, false),
                    self:_buildToggleBlock("auto_crop", tr("自动裁切白边"), eff, overrides, w, false),
                    self:_buildToggleBlock("split_wide_pages", tr("宽幅双页自动拆分"), eff, overrides, w, true),
                    self:_buildToggleBlock("reverse_split_order", tr("反转拆分顺序"), eff, overrides, w, true),
                    self:_buildToggleBlock("rotate_wide_pages", tr("旋转宽幅双页适配屏幕"), eff, overrides, w, false),
                    self:_buildToggleBlock("rotate_wide_reverse", tr("反向旋转 180°"), eff, overrides, w, false),
                    self:_buildOptionBlock(
                        "dual_page_mode", tr("单页并排合并双页"),
                        D.resolveOptions(Options, "getDualPageOptions", "DUAL_PAGE_OPTIONS"),
                        eff, overrides, w, true
                    ),
                    self:_buildToggleBlock("cover_first", tr("双页首页单放"), eff, overrides, w, true),
                    self:_buildOptionBlock(
                        "tap_zone_scheme", tr("点击区域方案"),
                        D.resolveOptions(Options, "getTapZoneSchemeOptions", "TAP_ZONE_SCHEME_OPTIONS"),
                        eff, overrides, w, false
                    ),
                    self:_buildOptionBlock(
                        "tap_zone_invert", tr("点击区翻转"),
                        D.resolveOptions(Options, "getTapZoneInvertOptions", "TAP_ZONE_INVERT_OPTIONS"),
                        eff, overrides, w, false
                    ),
                }
            elseif tab_idx == TAB_GENERAL then
                local fl_row = ButtonRowBlock:new{
                    key = "native_frontlight",
                    width = w,
                    text_scale = self.text_scale,
                    buttons = {
                        Theme.MonoButton:new{
                            id = "open_frontlight_dialog",
                            text = tr("打开设备原生前光/色温面板"),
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
                    self:_buildToggleBlock("show_page_number", tr("显示底部页码"), eff, overrides, w, false),
                    self:_buildToggleBlock("always_show_chapter_transition", tr("始终显示切卷过渡页"), eff, overrides, w, false),
                    self:_buildToggleBlock("show_tap_zone_guide", tr("显示点击区引导"), eff, overrides, w, false, function(val)
                        if val then
                            this:showTapZoneGuide()
                        end
                    end),
                    self:_buildToggleBlock("invert_hw_keys", tr("反转实体翻页键"), eff, overrides, w, false),
                    self:_buildOptionBlock(
                        "full_refresh_policy",
                        tr("全刷消残影频率"),
                        D.resolveOptions(Options, "getFullRefreshPolicyOptions", "FULL_REFRESH_POLICY_OPTIONS"),
                        eff,
                        overrides,
                        w,
                        false
                    ),
                    self:_buildOptionBlock(
                        "swipe_animation",
                        tr("分段刷新"),
                        D.resolveOptions(Options, "getSwipeAnimationOptions", "SWIPE_ANIMATION_OPTIONS"),
                        eff,
                        overrides,
                        w,
                        false
                    ),
                    fl_row,
                }
            end

            -- Tab 2: 色彩滤镜 (Group 1: Server Offload 4D Controls; Group 2: Local Levels/Invert/Grayscale)
            local is_color_screen = D.hasColorScreen(Theme, self.device)
            local grayscale_on = D.resolveEffectiveValue("grayscale_mode", eff) == true
            local want_mono = (not is_color_screen) or grayscale_on
            local caps, OffloadClient = self:_resolveOffloadCapabilities()
            local offload_cfg = (type(OffloadClient) == "table"
                and type(OffloadClient.normalizeOffloadConfig) == "function")
                and OffloadClient.normalizeOffloadConfig(type(eff) == "table" and eff.server_offload or nil)
                or {
                    mode = "auto",
                    anti_moire = "auto",
                    dither = "floyd16",
                    sharpen = "standard",
                    anti_rainbow = false,
                }
            local offload_badge = self:formatOffloadStatusBadge(eff, is_color_screen)
            self._last_offload_badge_text = offload_badge
            local scr = type(self._getScreen) == "function" and self:_getScreen() or self.screen

            local color_blocks = {}
            if caps.offload_enabled == true then
                color_blocks[#color_blocks + 1] = self:_buildOffloadChipRow(
                    "server_offload_mode",
                    offload_badge,
                    {
                        { id = "offload_mode_auto", value = "auto", label = tr("自动") },
                        { id = "offload_mode_crisp_bw", value = "crisp_bw", label = tr("锐利黑白") },
                        { id = "offload_mode_balanced", value = "balanced", label = tr("平衡") },
                        { id = "offload_mode_fast", value = "fast", label = tr("极速") },
                        { id = "offload_mode_off", value = "off", label = tr("关") },
                    },
                    offload_cfg.mode,
                    function(val)
                        this:_applyServerOffloadPatch({ mode = val })
                    end,
                    w,
                    scr
                )

                if offload_cfg.mode ~= "off" then
                    color_blocks[#color_blocks + 1] = self:_buildOffloadChipRow(
                        "server_offload_anti_moire",
                        tr("抗摩尔纹"),
                        {
                            { id = "offload_am_auto", value = "auto", label = tr("智能自适应") },
                            { id = "offload_am_pure", value = "pure", label = tr("纯净重采样") },
                            { id = "offload_am_strong", value = "strong", label = tr("强力去网") },
                            { id = "offload_am_off", value = "off", label = tr("关") },
                        },
                        offload_cfg.anti_moire,
                        function(val)
                            this:_applyServerOffloadPatch({ anti_moire = val })
                        end,
                        w,
                        scr
                    )

                    if want_mono then
                        color_blocks[#color_blocks + 1] = self:_buildOffloadChipRow(
                            "server_offload_dither",
                            tr("服务端抖动"),
                            {
                                { id = "offload_dither_floyd16", value = "floyd16", label = "Floyd" },
                                { id = "offload_dither_atkinson16", value = "atkinson16", label = "Atkinson" },
                                { id = "offload_dither_bayer16", value = "bayer16", label = "Bayer" },
                                { id = "offload_dither_none", value = "none", label = tr("关") },
                            },
                            offload_cfg.dither,
                            function(val)
                                this:_applyServerOffloadPatch({ dither = val })
                            end,
                            w,
                            scr
                        )
                    end

                    color_blocks[#color_blocks + 1] = self:_buildOffloadChipRow(
                        "server_offload_sharpen",
                        tr("线条锐化"),
                        {
                            { id = "offload_sharpen_standard", value = "standard", label = tr("标准") },
                            { id = "offload_sharpen_soft", value = "soft", label = tr("柔和") },
                            { id = "offload_sharpen_strong", value = "strong", label = tr("增强") },
                            { id = "offload_sharpen_off", value = "off", label = tr("关") },
                        },
                        offload_cfg.sharpen,
                        function(val)
                            this:_applyServerOffloadPatch({ sharpen = val })
                        end,
                        w,
                        scr
                    )

                    if is_color_screen and not want_mono then
                        color_blocks[#color_blocks + 1] = SettingToggleBlock:new{
                            key = "server_offload_anti_rainbow",
                            title = tr("彩墨去彩虹纹"),
                            value = offload_cfg.anti_rainbow == true,
                            show_reset = false,
                            width = w,
                            text_scale = self.text_scale,
                            on_toggle = function(val)
                                this:_applyServerOffloadPatch({ anti_rainbow = val == true })
                            end,
                        }
                    end
                end
            end

            local lvl_en = D.resolveEffectiveValue("levels_enabled", eff) == true
            local lvl_blk = tonumber(D.resolveEffectiveValue("levels_black_point", eff))
            local lvl_wht = tonumber(D.resolveEffectiveValue("levels_white_point", eff))
            local lvl_gam = tonumber(D.resolveEffectiveValue("levels_gamma", eff))
            local presets_row = ButtonRowBlock:new{
                key = "levels_presets",
                header_badge = (caps.offload_enabled ~= true) and offload_badge or nil,
                offload_badge_text = (caps.offload_enabled ~= true) and offload_badge or nil,
                screen = scr,
                width = w,
                text_scale = self.text_scale,
                weights = { 1, 1.5 },
                buttons = {
                    Theme.MonoButton:new{
                        id = "preset_original_off",
                        text = tr("原图关闭"),
                        selected = (not lvl_en),
                        font_size = 13,
                        screen = scr,
                        text_scale = self.text_scale,
                        callback = function()
                            this:_applyLevelsPreset(this._active_scope, "off")
                        end,
                    },
                    Theme.MonoButton:new{
                        id = "preset_eink_contrast",
                        text = tr("墨水屏净底强对比 12/88/46"),
                        selected = (lvl_en and lvl_blk == 12 and lvl_wht == 88 and lvl_gam == 46),
                        font_size = 13,
                        screen = scr,
                        text_scale = self.text_scale,
                        callback = function()
                            this:_applyLevelsPreset(this._active_scope, "eink_contrast")
                        end,
                    },
                },
            }

            color_blocks[#color_blocks + 1] = presets_row
            color_blocks[#color_blocks + 1] = self:_buildToggleBlock(
                "levels_enabled", tr("净底强对比（色阶）"), eff, overrides, w, false
            )
            color_blocks[#color_blocks + 1] = self:_buildStepperBlock(
                "levels_black_point", tr("输入黑场"), 0, 95, 1, eff, overrides, w
            )
            color_blocks[#color_blocks + 1] = self:_buildStepperBlock(
                "levels_white_point", tr("输入白场"), 5, 100, 1, eff, overrides, w
            )
            color_blocks[#color_blocks + 1] = self:_buildStepperBlock(
                "levels_gamma", tr("伽马中点"), 5, 95, 1, eff, overrides, w
            )
            color_blocks[#color_blocks + 1] = self:_buildToggleBlock(
                "invert_colors", tr("反色模式"), eff, overrides, w, false
            )

            -- Grayscale toggle ONLY shown on color e-ink screens (Device:hasColorScreen() == true).
            if is_color_screen then
                color_blocks[#color_blocks + 1] = self:_buildToggleBlock(
                    "grayscale_mode",
                    tr("灰度模式"),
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
            local blocks_list = self:buildSettingsTabBlocks(self._active_settings_tab, inner_w)
            sheet:setPinnedBlocks(pinned)
            sheet:setBlocks(blocks_list, reset_page)
        end

        function Chrome:selectSettingsTab(tab_idx)
            if tab_idx == "reading_mode" then
                tab_idx = TAB_READING_MODE
            elseif tab_idx == "general" then
                tab_idx = TAB_GENERAL
            elseif tab_idx == "color_filter" then
                tab_idx = TAB_COLOR_FILTER
            end
            if tab_idx ~= TAB_READING_MODE and tab_idx ~= TAB_GENERAL
                and tab_idx ~= TAB_COLOR_FILTER then
                tab_idx = TAB_READING_MODE
            end
            self._active_settings_tab = tab_idx
            self:_refreshSettingsSheet(true)
            return self._active_settings_tab
        end

        function Chrome:setSettingsScope(scope)
            if scope == "series" and type(self:_getSeriesId()) ~= "nil" then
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
            if type(options.tab) ~= "nil" then
                if options.tab == "reading_mode" then
                    self._active_settings_tab = TAB_READING_MODE
                elseif options.tab == "general" then
                    self._active_settings_tab = TAB_GENERAL
                elseif options.tab == "color_filter" then
                    self._active_settings_tab = TAB_COLOR_FILTER
                else
                    self._active_settings_tab = options.tab
                end
            end
            if options.scope == "global" or options.scope == "series" then
                self._active_scope = (options.scope == "series" and type(self:_getSeriesId()) ~= "nil")
                    and "series" or "global"
            elseif type(self:_getSeriesId()) == "nil" then
                self._active_scope = "global"
            end

            local metrics = self:_getScreenMetrics()
            local pad_x = math.floor(14 * self.text_scale + 0.5)
            local sheet_w = math.floor(tonumber(options.width) or metrics.w)
            local inner_w = math.max(200, sheet_w - 2 * pad_x)
            local overrides = select(2, self:_getEffectiveSettings())

            local pinned = self:_buildPinnedDrawerBlocks(inner_w, overrides)
            local blocks_list = self:buildSettingsTabBlocks(self._active_settings_tab, inner_w)
            local this = self

            local sheet = ModalSheet.MonoBottomSheet:new{
                title = tr("阅读设置"),
                pinned_blocks = pinned,
                blocks = blocks_list,
                width = sheet_w,
                max_height = options.max_height or math.floor(metrics.h * 0.72),
                fixed_height = (options.fixed_height == true),
                subtle_dividers = true,
                text_scale = self.text_scale,
                ui_manager = options.ui_manager or self.ui_manager,
                screen = options.screen
                    or (type(self._getScreen) == "function" and self:_getScreen() or self.screen),
                is_remote_enabled = D.resolveRemoteEnabled(self, options.is_remote_enabled),
                on_close = function()
                    this.active_settings_sheet = nil
                    if type(options.on_close) == "function" then
                        options.on_close()
                    end
                end,
            }
            self.active_settings_sheet = sheet

            local ui = D.getUIManager(Theme, options.ui_manager or self.ui_manager)
            if options.auto_show ~= false and type(ui) == "table" and type(ui.show) == "function" then
                sheet._shown_on_ui = ui
                ui:show(sheet)
            end
            return sheet
        end
    end

    return attachToChrome
end

function DrawerBlocks.build(deps)
    local cfg = type(deps) == "table" and deps or {}
    local Theme = cfg.Theme or require("ui.theme")
    local ModalSheet = cfg.ModalSheet or require("ui.modal_sheet")
    local Options = cfg.options or cfg.ReaderChrome or {}
    local tr = cfg.gettext
    if type(tr) ~= "function" then
        tr = defaultTranslate
    end

    local blocks = {
        ButtonRowBlock = buildButtonRowBlock(Theme),
        SettingOptionBlock = buildSettingOptionBlock(Theme, tr),
        SettingToggleBlock = buildSettingToggleBlock(Theme, tr),
        SettingStepperBlock = buildSettingStepperBlock(Theme, tr),
    }

    blocks.attachToChrome = buildDrawerMethods(Theme, ModalSheet, Options, blocks, tr)
    return blocks
end

return DrawerBlocks
