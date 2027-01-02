--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1-bit pure black-and-white 0dp interactive controls (MonoButton, MonoChip,
MonoToggleRow, MonoStepper, MonoHeader, MonoDivider) attached onto ui/theme.
Factory-bound via MonoControls.attach(Theme) to avoid circular require and
stay cleanly isolated across loadFresh("ui.theme") reloads.
--]]--

-- INVARIANT(§1.1, §1.6)

local MonoControls = {}

local function paintChildWithScreen(child, bb, x, y, screen)
    if type(child) ~= "table" or type(child.paintTo) ~= "function" then
        return
    end
    local inherited = (type(screen) ~= "nil") and (type(child.screen) == "nil")
    if inherited then
        child.screen = screen
    end
    local ok, err = pcall(child.paintTo, child, bb, x, y)
    if inherited then
        child.screen = nil
    end
    if not ok then
        error(err)
    end
end

-- ============================================================================
-- Header Layout Pure Helpers
-- ============================================================================

local function normalizeHeaderWidgets(primary_list, alt_list, single_widget, alias_field)
    local out = {}
    local src = nil
    if type(primary_list) == "table" and #primary_list > 0 then
        src = primary_list
    elseif type(alt_list) == "table" and #alt_list > 0 then
        src = alt_list
    elseif type(single_widget) == "table" and type(single_widget.paintTo) == "function" then
        out[1] = single_widget
        return out
    elseif type(alias_field) == "table" then
        if type(alias_field.paintTo) == "function" then
            out[1] = alias_field
            return out
        end
        src = alias_field
    end
    if type(src) == "table" then
        for i = 1, #src do
            if type(src[i]) == "table" then
                out[#out + 1] = src[i]
            end
        end
    end
    return out
end

local function computeHeaderWidgetWidths(left_list, right_list, avail_w, gap)
    local left_w = {}
    local right_w = {}
    local total_w = 0
    local count = 0

    for i = 1, #left_list do
        local btn = left_list[i]
        local nw = btn._header_natural_w
        if not nw and type(btn.getSize) == "function" then
            nw = btn:getSize().w
            btn._header_natural_w = nw
        end
        nw = math.max(24, math.floor(nw or 40))
        left_w[i] = nw
        total_w = total_w + nw
        count = count + 1
    end
    for i = 1, #right_list do
        local btn = right_list[i]
        local nw = btn._header_natural_w
        if not nw and type(btn.getSize) == "function" then
            nw = btn:getSize().w
            btn._header_natural_w = nw
        end
        nw = math.max(24, math.floor(nw or 40))
        right_w[i] = nw
        total_w = total_w + nw
        count = count + 1
    end

    local sep_gaps = math.max(0, #left_list - 1) + math.max(0, #right_list - 1)
    if #left_list > 0 and #right_list > 0 then
        sep_gaps = sep_gaps + 1
    end
    local eff_gap = gap
    if (total_w + sep_gaps * eff_gap) > avail_w and count > 0 then
        eff_gap = math.min(eff_gap, 4)
        local budget = math.max(count * 24, avail_w - sep_gaps * eff_gap)
        if total_w > budget then
            local scale = budget / total_w
            local used = 0
            for i = 1, #left_w do
                left_w[i] = math.max(24, math.floor(left_w[i] * scale))
                used = used + left_w[i]
            end
            for i = 1, #right_w do
                right_w[i] = math.max(24, math.floor(right_w[i] * scale))
                used = used + right_w[i]
            end
            -- Trim any rounding excess from the widest button so left and right never overlap.
            while used > budget do
                local max_side, max_idx, max_val = nil, nil, 24
                for i = 1, #left_w do
                    if left_w[i] > max_val then
                        max_side, max_idx, max_val = "left", i, left_w[i]
                    end
                end
                for i = 1, #right_w do
                    if right_w[i] > max_val then
                        max_side, max_idx, max_val = "right", i, right_w[i]
                    end
                end
                if not max_side then
                    break
                end
                if max_side == "left" then
                    left_w[max_idx] = left_w[max_idx] - 1
                else
                    right_w[max_idx] = right_w[max_idx] - 1
                end
                used = used - 1
            end
        end
    end
    return left_w, right_w, eff_gap
end

-- ============================================================================
-- 1. MonoButton
-- ============================================================================

local function buildMonoButton(Theme)
    local MonoButton = Theme.BaseWidget:extend{
        text = "",
        icon_id = nil,
        icon_size = nil,
        corner_radius = nil,
        bg_token = nil,
        border_token = nil,
        selected = false,
        enabled = true,
        width = nil,
        height = nil,
        text_scale = 1.0,
        bold = false,
        font_size = 16,
        padding_h = nil,
        padding_v = nil,
        callback = nil,
        hold_callback = nil,
        screen = nil,
        radius = Theme.RADIUS,
        is_focusable = true,
        focusable = true,
        focused = false,
    }

    function MonoButton:_resolveColors(screen)
        local scr = (type(screen) ~= "nil") and screen or self.screen
        if self.enabled == false then
            if type(self.bg_token) == "string" and type(Theme.resolvePaletteTokens) == "function" then
                local tokens = Theme.resolvePaletteTokens(scr)
                local tok_bg = tokens and tokens[self.bg_token]
                local tok_fg = tokens and tokens.ink_muted
                if type(tok_bg) ~= "nil" then
                    return tok_bg, (type(tok_fg) ~= "nil") and tok_fg or Theme.ink(scr)
                end
            end
            return Theme.surface(scr), Theme.ink(scr)
        elseif self.selected == true then
            return Theme.accentBg(scr), Theme.accentInk(scr)
        elseif type(self.bg_token) == "string" and type(Theme.resolvePaletteTokens) == "function" then
            local tokens = Theme.resolvePaletteTokens(scr)
            local tok_bg = tokens and tokens[self.bg_token]
            if type(tok_bg) ~= "nil" then
                return tok_bg, Theme.ink(scr)
            end
        end
        return Theme.surface(scr), Theme.ink(scr)
    end

    function MonoButton:init()
        self._explicit_bold = self.bold == true
        if self.enabled == nil then
            self.enabled = true
        end
        self.selected = (self.selected == true) or (self.inverted == true)
        self.text_scale = Theme.clampTextScale(self.text_scale)
        self.radius = Theme.RADIUS
        self.padding_h = self.padding_h or math.floor(14 * self.text_scale + 0.5)
        self.padding_v = self.padding_v or math.floor(8 * self.text_scale + 0.5)
        self:_applyStyle()
        self:_recomputeSize()
        Theme.bindTapHoldGestures(self)
    end

    function MonoButton:_applyStyle()
        self.radius = Theme.RADIUS
        self.bg, self.fg = self:_resolveColors(self.screen)
        if self.enabled == false then
            -- Disabled degrades cleanly to thin/explicit box and drops focusability.
            self.border = (self.bordersize ~= nil) and math.max(0, math.floor(tonumber(self.bordersize) or 0))
                or Theme.BORDER_THIN
            self.bold = false
            self.is_focusable = false
            self.focusable = false
            self.focused = false
        elseif self.selected == true then
            self.border = (self.bordersize ~= nil) and math.max(0, math.floor(tonumber(self.bordersize) or 0))
                or Theme.BORDER_THICK
            self.bold = true
            self.is_focusable = true
            self.focusable = true
        else
            self.border = (self.bordersize ~= nil) and math.max(0, math.floor(tonumber(self.bordersize) or 0))
                or Theme.BORDER_THIN
            self.bold = self._explicit_bold
            self.is_focusable = true
            self.focusable = true
        end
    end

    function MonoButton:_recomputeSize()
        local pt = Theme.scaleFont(self.font_size or 16, self.text_scale)
        local raw_text = tostring(self.text or "")
        local tw, th = Theme.measureText(raw_text, pt, self.bold)
        local has_icon = type(self.icon_id) == "string" and self.icon_id ~= ""
        local icon_sz = has_icon and math.max(12, math.floor(tonumber(self.icon_size) or (pt + 2))) or 0
        local icon_extra_w = 0
        if has_icon then
            icon_extra_w = (raw_text ~= "") and (icon_sz + 5) or icon_sz
        end
        local lines = 1
        if self.multiline == true then
            local max_lines = math.max(1, math.floor(tonumber(self.max_lines) or 2))
            local explicit_lines = 1
            for _nl in raw_text:gmatch("\n") do
                explicit_lines = explicit_lines + 1
            end
            local wrap_lines = 1
            if type(self.width) == "number" and self.width > 0 then
                local pad_x = (self.border > 0) and (self.border + 2) or 0
                local inner_w = math.max(1, self.width - 2 * pad_x)
                if tw > inner_w then
                    wrap_lines = math.ceil(tw / inner_w)
                end
            elseif raw_text == "" then
                wrap_lines = 1
            else
                wrap_lines = max_lines
            end
            lines = math.min(max_lines, math.max(1, explicit_lines, wrap_lines))
        end
        local content_h = (lines > 1) and math.ceil(th * lines * 1.18) or math.max(th, icon_sz)
        local content_w = (raw_text ~= "") and (tw + icon_extra_w) or icon_extra_w
        local w = self.width or (content_w + 2 * self.padding_h + 2 * self.border)
        local h = self.height or (content_h + 2 * self.padding_v + 2 * self.border)
        self._size = Theme.newGeom(0, 0, math.max(24, math.floor(w)), math.max(24, math.floor(h)))
        if not self.dimen then
            self.dimen = self._size:copy()
        else
            self.dimen.w = self._size.w
            self.dimen.h = self._size.h
        end
    end

    function MonoButton:getSize()
        if not self._size then
            self:_recomputeSize()
        end
        return self._size:copy()
    end

    function MonoButton:setSelected(flag)
        self.selected = flag == true
        self:_applyStyle()
        self:_recomputeSize()
    end

    function MonoButton:setEnabled(flag)
        self.enabled = flag ~= false
        self:_applyStyle()
        self:_recomputeSize()
    end

    function MonoButton:setText(text)
        self.text = tostring(text or "")
        self:_recomputeSize()
    end

    function MonoButton:onFocus()
        if not self.is_focusable or self.enabled == false then
            return false
        end
        self.focused = true
        return true
    end

    function MonoButton:onUnfocus()
        self.focused = false
        return true
    end

    function MonoButton:onTap(_ges)
        if self.enabled == false then
            return false
        end
        if type(self.callback) == "function" then
            self.callback(self)
        end
        return true
    end

    -- KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
    function MonoButton:onTapSelect(arg, ges)
        return self:onTap(Theme.extractGesture(arg, ges))
    end

    function MonoButton:onHold(_ges)
        if self.enabled == false then
            return false
        end
        if type(self.hold_callback) == "function" then
            self.hold_callback(self)
            return true
        end
        return false
    end

    function MonoButton:onHoldSelect(arg, ges)
        return self:onHold(Theme.extractGesture(arg, ges))
    end

    function MonoButton:paintTo(bb, x, y)
        local sz = self:getSize()
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

        local scr = self.screen
        local bg, fg = self:_resolveColors(scr)
        self.bg = bg
        self.fg = fg
        local ink = Theme.ink(scr)
        local accent_ink = Theme.accentInk(scr)
        local border_color = ink
        if type(self.border_token) == "string" and not self.focused and not self.selected
            and type(Theme.resolvePaletteTokens) == "function" then
            local tokens = Theme.resolvePaletteTokens(scr)
            if tokens and type(tokens[self.border_token]) ~= "nil" then
                border_color = tokens[self.border_token]
            end
        end

        local cr = math.max(0, math.floor(tonumber(self.corner_radius) or 0))
        if cr > 0 and type(Theme.paintRoundedRect) == "function" then
            Theme.paintRoundedRect(bb, rx, ry, sz.w, sz.h, cr, bg)
        else
            Theme.paintRect(bb, rx, ry, sz.w, sz.h, bg)
        end
        local bw = self.focused and Theme.BORDER_THICK or self.border
        if bw > 0 then
            if cr > 0 and type(Theme.paintRoundedBorder) == "function" then
                Theme.paintRoundedBorder(bb, rx, ry, sz.w, sz.h, cr, border_color, bw)
            else
                Theme.paintBorder(bb, rx, ry, sz.w, sz.h, bw, border_color)
            end
        end
        if self.focused and self.selected and sz.w > 8 and sz.h > 8 then
            Theme.paintBorder(bb, rx + 2, ry + 2, sz.w - 4, sz.h - 4, Theme.BORDER_THIN, accent_ink)
        end

        local pt = Theme.scaleFont(self.font_size or 16, self.text_scale)
        local pad_x = (bw > 0) and (bw + 2) or 0
        local inner_w = math.max(1, sz.w - 2 * pad_x)
        local inner_h = math.max(1, sz.h - 2 * bw)
        local has_icon = type(self.icon_id) == "string" and self.icon_id ~= ""
        if has_icon then
            local Icons = Theme.safeRequire("ui.icons") or Theme.safeRequire("ui/icons")
            local icon_sz = math.min(
                math.max(12, math.floor(tonumber(self.icon_size) or (pt + 2))),
                math.max(12, inner_h - 4),
                math.max(12, inner_w - 2)
            )
            local raw_text = tostring(self.text or "")
            local iy = ry + bw + math.floor((inner_h - icon_sz) / 2)
            if raw_text == "" then
                local ix = rx + pad_x + math.floor((inner_w - icon_sz) / 2)
                if type(Icons) == "table" and type(Icons.paint) == "function" then
                    Icons.paint(bb, self.icon_id, ix, iy, icon_sz, fg, bg)
                end
            else
                local gap = 4
                local tw = Theme.measureText(raw_text, pt, self.bold)
                local text_w = math.max(1, inner_w - icon_sz - gap)
                local draw_tw = math.min(tw, text_w)
                local total_w = icon_sz + gap + draw_tw
                local start_x = rx + pad_x + math.max(0, math.floor((inner_w - total_w) / 2))
                if type(Icons) == "table" and type(Icons.paint) == "function" then
                    Icons.paint(bb, self.icon_id, start_x, iy, icon_sz, fg, bg)
                end
                Theme.paintText(bb, start_x + icon_sz + gap, ry + bw, text_w, inner_h, raw_text, pt, {
                    fg = fg,
                    bg = bg,
                    bold = self.bold,
                    align = "left",
                    multiline = self.multiline == true,
                })
            end
        else
            Theme.paintText(bb, rx + pad_x, ry + bw, inner_w, inner_h, self.text, pt, {
                fg = fg,
                bg = bg,
                bold = self.bold,
                align = self.align or "center",
                multiline = self.multiline == true,
            })
        end
    end

    return MonoButton
end

-- ============================================================================
-- 2. MonoChip (compact 0dp tag button)
-- ============================================================================

local function buildMonoChip(Theme, MonoButton)
    local MonoChip = MonoButton:extend{
        font_size = 14,
    }

    function MonoChip:init()
        self.text_scale = Theme.clampTextScale(self.text_scale)
        self.padding_h = self.padding_h or math.floor(10 * self.text_scale + 0.5)
        self.padding_v = self.padding_v or math.floor(4 * self.text_scale + 0.5)
        MonoButton.init(self)
    end

    return MonoChip
end

-- ============================================================================
-- 3. MonoToggleRow (right-side 1-bit [开]/[关] box)
-- ============================================================================

local function buildMonoToggleRow(Theme, tr)
    local MonoToggleRow = Theme.BaseWidget:extend{
        title = "",
        subtitle = nil,
        value = false,
        enabled = true,
        width = 480,
        height = nil,
        text_scale = 1.0,
        callback = nil,
        screen = nil,
        divider_token = nil,
        radius = Theme.RADIUS,
        is_focusable = true,
        focusable = true,
        focused = false,
    }

    function MonoToggleRow:init()
        if self.enabled == nil then
            self.enabled = true
        end
        if type(self.title) ~= "string" or self.title == "" then
            if type(self.label) == "string" and self.label ~= "" then
                self.title = self.label
            elseif type(self.text) == "string" and self.text ~= "" then
                self.title = self.text
            else
                self.title = ""
            end
        end
        if rawget(self, "value") == nil and self.checked ~= nil then
            self.value = self.checked == true
        else
            self.value = self.value == true
        end
        self.checked = self.value
        if type(self.callback) ~= "function" and type(self.on_toggle) == "function" then
            self.callback = self.on_toggle
        end
        self.text_scale = Theme.clampTextScale(self.text_scale)
        self.radius = Theme.RADIUS
        self.is_focusable = self.enabled
        self.focusable = self.enabled
        self.bg = Theme.surface(self.screen)
        self.fg = Theme.ink(self.screen)
        self:_recomputeSize()
        Theme.bindTapHoldGestures(self)
    end

    function MonoToggleRow:_recomputeSize()
        local title_pt = Theme.scaleFont(16, self.text_scale)
        local sub_pt = Theme.scaleFont(13, self.text_scale)
        local badge_pt = Theme.scaleFont(14, self.text_scale)
        local pad_v = math.floor(10 * self.text_scale + 0.5)
        local h = self.height
        if not h then
            local title_h = Theme.lineHeight(title_pt, true)
            local text_h = title_h + 2 * pad_v + 2
            if type(self.subtitle) == "string" and self.subtitle ~= "" then
                text_h = text_h + Theme.lineHeight(sub_pt, false) + 6
            end
            local badge_h = Theme.lineHeight(badge_pt, true) + 12
            h = math.max(text_h, badge_h + 2 * pad_v)
        end
        local w = math.max(120, math.floor(self.width or 480))
        self._size = Theme.newGeom(0, 0, w, math.max(36, math.floor(h)))
        if not self.dimen then
            self.dimen = self._size:copy()
        else
            self.dimen.w = self._size.w
            self.dimen.h = self._size.h
        end
    end

    function MonoToggleRow:getSize()
        if not self._size then
            self:_recomputeSize()
        end
        return self._size:copy()
    end

    function MonoToggleRow:getIndicatorText()
        return self.value and tr("开") or tr("关")
    end

    function MonoToggleRow:getBadgeLabel()
        return "[" .. self:getIndicatorText() .. "]"
    end

    function MonoToggleRow:setValue(val, silent)
        self.value = val == true
        self.checked = self.value
        if not silent and type(self.callback) == "function" then
            self.callback(self.value, self)
        end
    end

    function MonoToggleRow:setEnabled(flag)
        self.enabled = flag ~= false
        self.is_focusable = self.enabled
        self.focusable = self.enabled
        if not self.enabled then
            self.focused = false
        end
    end

    function MonoToggleRow:onFocus()
        if not self.is_focusable or self.enabled == false then
            return false
        end
        self.focused = true
        return true
    end

    function MonoToggleRow:onUnfocus()
        self.focused = false
        return true
    end

    function MonoToggleRow:onTap(_ges)
        if self.enabled == false then
            return false
        end
        self.value = not self.value
        self.checked = self.value
        if type(self.callback) == "function" then
            self.callback(self.value, self)
        end
        return true
    end

    function MonoToggleRow:onTapSelect(arg, ges)
        return self:onTap(Theme.extractGesture(arg, ges))
    end

    function MonoToggleRow:paintTo(bb, x, y)
        local sz = self:getSize()
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

        local scr = self.screen
        local surface = Theme.surface(scr)
        local ink = Theme.ink(scr)
        local accent_bg = Theme.accentBg(scr)
        local accent_ink = Theme.accentInk(scr)
        self.bg = surface
        self.fg = ink

        Theme.paintRect(bb, rx, ry, sz.w, sz.h, surface)
        if self.focused then
            Theme.paintBorder(bb, rx, ry, sz.w, sz.h, Theme.BORDER_THICK, ink)
        else
            local div_col = ink
            if type(self.divider_token) == "string" and type(Theme.resolvePaletteTokens) == "function" then
                local tokens = Theme.resolvePaletteTokens(scr)
                if tokens and type(tokens[self.divider_token]) ~= "nil" then
                    div_col = tokens[self.divider_token]
                end
            end
            Theme.paintRect(bb, rx, ry + sz.h - 1, sz.w, Theme.BORDER_THIN, div_col)
        end

        local pad_x = math.floor(12 * self.text_scale + 0.5)
        local badge_pt = Theme.scaleFont(14, self.text_scale)
        local badge_txt = self:getIndicatorText()
        local badge_tw, badge_th = Theme.measureText(badge_txt, badge_pt, true)
        local badge_w = math.max(44, math.floor(52 * self.text_scale + 0.5), math.floor((badge_tw or 0) + 20))
        local badge_h = math.min(sz.h - 8, math.max(26, math.floor((badge_th or 0) + 10)))
        local badge_x = rx + sz.w - pad_x - badge_w
        local badge_y = ry + math.floor((sz.h - badge_h) / 2)

        local is_on = self.value and self.enabled
        local box_bg = is_on and accent_bg or surface
        local box_fg = is_on and accent_ink or ink
        local box_bw = is_on and Theme.BORDER_THICK or Theme.BORDER_THIN
        Theme.paintRect(bb, badge_x, badge_y, badge_w, badge_h, box_bg)
        Theme.paintBorder(bb, badge_x, badge_y, badge_w, badge_h, box_bw, ink)
        Theme.paintText(bb, badge_x, badge_y, badge_w, badge_h, badge_txt, badge_pt, {
            fg = box_fg,
            bg = box_bg,
            bold = is_on,
            align = "center",
        })

        local text_w = math.max(1, badge_x - (rx + pad_x) - 8)
        local title_pt = Theme.scaleFont(16, self.text_scale)
        if type(self.subtitle) == "string" and self.subtitle ~= "" then
            local title_h = Theme.lineHeight(title_pt, true)
            local sub_pt = Theme.scaleFont(13, self.text_scale)
            local sub_h = Theme.lineHeight(sub_pt, false)
            local gap_y = 4
            local top_y = ry + math.max(4, math.floor((sz.h - (title_h + sub_h + gap_y)) / 2))
            Theme.paintText(bb, rx + pad_x, top_y, text_w, title_h, self.title, title_pt, {
                fg = ink,
                bg = surface,
                bold = true,
                align = "left",
            })
            Theme.paintText(bb, rx + pad_x, top_y + title_h + gap_y, text_w, sub_h, self.subtitle, sub_pt, {
                fg = ink,
                bg = surface,
                bold = false,
                align = "left",
            })
        else
            Theme.paintText(bb, rx + pad_x, ry, text_w, sz.h, self.title, title_pt, {
                fg = ink,
                bg = surface,
                bold = true,
                align = "left",
            })
        end
    end

    return MonoToggleRow
end

-- ============================================================================
-- 4. MonoStepper ([-] [val] [+])
-- ============================================================================

local function buildMonoStepper(Theme, MonoButton)
    local MonoStepper = Theme.BaseWidget:extend{
        title = "",
        value = 0,
        min = 0,
        max = 100,
        step = 1,
        unit = "",
        width = 480,
        height = nil,
        text_scale = 1.0,
        enabled = true,
        on_change = nil,
        callback = nil,
        screen = nil,
        divider_token = nil,
        radius = Theme.RADIUS,
        is_focusable = true,
        focusable = true,
        focused = false,
    }

    function MonoStepper:init()
        if self.enabled == nil then
            self.enabled = true
        end
        self.text_scale = Theme.clampTextScale(self.text_scale)
        self.radius = Theme.RADIUS
        self.min = tonumber(self.min) or 0
        self.max = tonumber(self.max) or 100
        if self.max < self.min then
            self.max = self.min
        end
        self.step = tonumber(self.step) or 1
        if self.step <= 0 then
            self.step = 1
        end
        self.unit = tostring(self.unit or "")
        self.value = self:_clamp(tonumber(self.value) or self.min)

        local step_line_h = Theme.lineHeight(Theme.scaleFont(16, self.text_scale), true) + 12
        local btn_h = math.max(32, math.floor(34 * self.text_scale + 0.5), step_line_h)
        local btn_w = math.max(36, math.floor(40 * self.text_scale + 0.5), btn_h)
        local this = self
        self.dec_button = MonoButton:new{
            text = "-",
            width = btn_w,
            height = btn_h,
            text_scale = self.text_scale,
            enabled = self.enabled and (self.value > self.min),
            screen = self.screen,
            callback = function()
                this:decrement()
            end,
        }
        self.inc_button = MonoButton:new{
            text = "+",
            width = btn_w,
            height = btn_h,
            text_scale = self.text_scale,
            enabled = self.enabled and (self.value < self.max),
            screen = self.screen,
            callback = function()
                this:increment()
            end,
        }
        self.bg = Theme.surface(self.screen)
        self.fg = Theme.ink(self.screen)
        self.is_focusable = self.enabled
        self.focusable = self.enabled
        self:_recomputeSize()
        Theme.bindTapHoldGestures(self)
    end

    function MonoStepper:_clamp(v)
        if v < self.min then
            return self.min
        end
        if v > self.max then
            return self.max
        end
        return v
    end

    function MonoStepper:_syncButtons()
        self.dec_button:setEnabled(self.enabled and (self.value > self.min))
        self.inc_button:setEnabled(self.enabled and (self.value < self.max))
    end

    function MonoStepper:_recomputeSize()
        local btn_sz = self.dec_button:getSize()
        local pad_v = math.floor(8 * self.text_scale + 0.5)
        local h = self.height or (btn_sz.h + 2 * pad_v)
        local w = math.max(180, math.floor(self.width or 480))
        self._size = Theme.newGeom(0, 0, w, math.max(40, math.floor(h)))
        if not self.dimen then
            self.dimen = self._size:copy()
        else
            self.dimen.w = self._size.w
            self.dimen.h = self._size.h
        end
    end

    function MonoStepper:getSize()
        if not self._size then
            self:_recomputeSize()
        end
        return self._size:copy()
    end

    function MonoStepper:getValueText()
        return tostring(self.value) .. self.unit
    end

    function MonoStepper:setValue(new_val, silent)
        local clamped = self:_clamp(tonumber(new_val) or self.value)
        local changed = clamped ~= self.value
        self.value = clamped
        self:_syncButtons()
        if changed and not silent then
            local cb = self.on_change or self.callback
            if type(cb) == "function" then
                cb(self.value, self)
            end
        end
        return self.value
    end

    function MonoStepper:decrement()
        if self.enabled == false then
            return self.value
        end
        return self:setValue(self.value - self.step)
    end

    function MonoStepper:increment()
        if self.enabled == false then
            return self.value
        end
        return self:setValue(self.value + self.step)
    end

    function MonoStepper:getFocusRow()
        local row = {}
        if self.dec_button and self.dec_button.is_focusable then
            row[#row + 1] = self.dec_button
        end
        if self.inc_button and self.inc_button.is_focusable then
            row[#row + 1] = self.inc_button
        end
        return row
    end

    function MonoStepper:onFocus()
        if not self.is_focusable or self.enabled == false then
            return false
        end
        self.focused = true
        return true
    end

    function MonoStepper:onUnfocus()
        self.focused = false
        return true
    end

    function MonoStepper:onTap(ges, maybe_ges)
        if self.enabled == false then
            return false
        end
        local ev = Theme.extractGesture(ges, maybe_ges)
        if type(ev) == "table" and type(ev.pos) == "table" then
            if Theme.rectContainsPoint(self.dec_button.dimen, ev.pos) then
                return self.dec_button:onTap(ev)
            end
            if Theme.rectContainsPoint(self.inc_button.dimen, ev.pos) then
                return self.inc_button:onTap(ev)
            end
        end
        return false
    end

    function MonoStepper:onTapSelect(arg, ges)
        return self:onTap(Theme.extractGesture(arg, ges))
    end

    function MonoStepper:paintTo(bb, x, y)
        local sz = self:getSize()
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

        local scr = self.screen
        local surface = Theme.surface(scr)
        local ink = Theme.ink(scr)
        self.bg = surface
        self.fg = ink

        Theme.paintRect(bb, rx, ry, sz.w, sz.h, surface)
        if self.focused then
            Theme.paintBorder(bb, rx, ry, sz.w, sz.h, Theme.BORDER_THICK, ink)
        else
            local div_col = ink
            if type(self.divider_token) == "string" and type(Theme.resolvePaletteTokens) == "function" then
                local tokens = Theme.resolvePaletteTokens(scr)
                if tokens and type(tokens[self.divider_token]) ~= "nil" then
                    div_col = tokens[self.divider_token]
                end
            end
            Theme.paintRect(bb, rx, ry + sz.h - 1, sz.w, Theme.BORDER_THIN, div_col)
        end

        local pad_x = math.floor(12 * self.text_scale + 0.5)
        local gap = 6
        local inc_sz = self.inc_button:getSize()
        local dec_sz = self.dec_button:getSize()
        local val_pt = Theme.scaleFont(15, self.text_scale)
        local val_txt = self:getValueText()
        local val_tw = Theme.measureText(val_txt, val_pt, true)
        local val_w = math.max(56, math.floor(72 * self.text_scale + 0.5), math.floor((val_tw or 0) + 20))
        local ctrl_y = ry + math.floor((sz.h - inc_sz.h) / 2)

        local inc_x = rx + sz.w - pad_x - inc_sz.w
        local val_x = inc_x - gap - val_w
        local dec_x = val_x - gap - dec_sz.w

        self.dec_button.screen = scr
        self.inc_button.screen = scr
        self.dec_button:paintTo(bb, dec_x, ctrl_y)
        Theme.paintRect(bb, val_x, ctrl_y, val_w, inc_sz.h, surface)
        Theme.paintBorder(bb, val_x, ctrl_y, val_w, inc_sz.h, Theme.BORDER_THIN, ink)
        Theme.paintText(bb, val_x, ctrl_y, val_w, inc_sz.h, self:getValueText(), val_pt, {
            fg = ink,
            bg = surface,
            bold = true,
            align = "center",
        })
        self.inc_button:paintTo(bb, inc_x, ctrl_y)

        local title_w = math.max(1, dec_x - (rx + pad_x) - 8)
        local title_pt = Theme.scaleFont(16, self.text_scale)
        Theme.paintText(bb, rx + pad_x, ry, title_w, sz.h, self.title, title_pt, {
            fg = ink,
            bg = surface,
            bold = true,
            align = "left",
        })
    end

    return MonoStepper
end

-- ============================================================================
-- 5. MonoHeader (pure white background + 1px solid black bottom line)
-- ============================================================================

local function buildMonoHeader(Theme)
    local MonoHeader = Theme.BaseWidget:extend{
        title = "",
        subtitle = nil,
        left_button = nil,
        left_widgets = nil,
        left_buttons = nil,
        right_buttons = nil,
        right_widgets = nil,
        width = 600,
        height = nil,
        text_scale = 1.0,
        screen = nil,
        bg_token = nil,
        divider_token = nil,
        radius = Theme.RADIUS,
        is_focusable = false,
        focusable = false,
    }

    function MonoHeader:init()
        self.text_scale = Theme.clampTextScale(self.text_scale)
        self.radius = Theme.RADIUS
        self.bg = Theme.surface(self.screen)
        self.fg = Theme.ink(self.screen)
        self.border_bottom = Theme.BORDER_THIN
        self.left_widgets = normalizeHeaderWidgets(
            self.left_widgets, self.left_buttons, self.left_button, self.left
        )
        self.left_button = self.left_widgets[1]
        self.right_widgets = normalizeHeaderWidgets(
            self.right_widgets, self.right_buttons, self.right_button, self.right
        )
        self.right_buttons = self.right_widgets
        self:_recomputeSize()
        Theme.bindTapHoldGestures(self)
    end

    function MonoHeader:_recomputeSize()
        local title_pt = Theme.scaleFont(18, self.text_scale)
        local sub_pt = Theme.scaleFont(13, self.text_scale)
        local min_h = Theme.lineHeight(title_pt, true) + math.floor(16 * self.text_scale + 0.5)
        if type(self.subtitle) == "string" and self.subtitle ~= "" then
            min_h = min_h + Theme.lineHeight(sub_pt, false) + 4
        end
        for i = 1, #self.left_widgets do
            local btn = self.left_widgets[i]
            if btn and type(btn.getSize) == "function" then
                min_h = math.max(min_h, btn:getSize().h + 12)
            end
        end
        for i = 1, #self.right_widgets do
            local btn = self.right_widgets[i]
            if btn and type(btn.getSize) == "function" then
                min_h = math.max(min_h, btn:getSize().h + 12)
            end
        end
        local w = math.max(120, math.floor(self.width or 600))
        local h = math.floor(self.height or min_h)
        self._size = Theme.newGeom(0, 0, w, math.max(36, h))
        if not self.dimen then
            self.dimen = self._size:copy()
        else
            self.dimen.w = self._size.w
            self.dimen.h = self._size.h
        end
    end

    function MonoHeader:getSize()
        if not self._size then
            self:_recomputeSize()
        end
        return self._size:copy()
    end

    function MonoHeader:getFocusRow()
        local row = {}
        for i = 1, #self.left_widgets do
            local btn = self.left_widgets[i]
            if btn and btn.is_focusable and btn.enabled ~= false then
                row[#row + 1] = btn
            end
        end
        for i = 1, #self.right_widgets do
            local btn = self.right_widgets[i]
            if btn and btn.is_focusable and btn.enabled ~= false then
                row[#row + 1] = btn
            end
        end
        return row
    end

    function MonoHeader:getFocusLayout()
        local row = self:getFocusRow()
        if #row > 0 then
            return { row }
        end
        return {}
    end

    function MonoHeader:onTap(ges, maybe_ges)
        local ev = Theme.extractGesture(ges, maybe_ges)
        if type(ev) ~= "table" or type(ev.pos) ~= "table" then
            return false
        end
        for i = 1, #self.left_widgets do
            local btn = self.left_widgets[i]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onTap) == "function" then
                    return btn:onTap(ev)
                end
            end
        end
        for i = 1, #self.right_widgets do
            local btn = self.right_widgets[i]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onTap) == "function" then
                    return btn:onTap(ev)
                end
            end
        end
        return false
    end

    function MonoHeader:onTapSelect(arg, ges)
        return self:onTap(Theme.extractGesture(arg, ges))
    end

    function MonoHeader:onHold(ges, maybe_ges)
        local ev = Theme.extractGesture(ges, maybe_ges)
        if type(ev) ~= "table" or type(ev.pos) ~= "table" then
            return false
        end
        for i = 1, #self.left_widgets do
            local btn = self.left_widgets[i]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onHold) == "function" then
                    return btn:onHold(ev)
                end
            end
        end
        for i = 1, #self.right_widgets do
            local btn = self.right_widgets[i]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onHold) == "function" then
                    return btn:onHold(ev)
                end
            end
        end
        return false
    end

    function MonoHeader:onHoldSelect(arg, ges)
        return self:onHold(Theme.extractGesture(arg, ges))
    end

    function MonoHeader:paintTo(bb, x, y)
        local sz = self:getSize()
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

        local scr = self.screen
        local tokens = (type(self.bg_token) == "string" or type(self.divider_token) == "string")
            and type(Theme.resolvePaletteTokens) == "function"
            and Theme.resolvePaletteTokens(scr) or nil
        local surface = (tokens and type(self.bg_token) == "string" and type(tokens[self.bg_token]) ~= "nil")
            and tokens[self.bg_token] or Theme.surface(scr)
        local ink = Theme.ink(scr)
        local div_col = (tokens and type(self.divider_token) == "string" and type(tokens[self.divider_token]) ~= "nil")
            and tokens[self.divider_token] or ink
        self.bg = surface
        self.fg = ink

        Theme.paintRect(bb, rx, ry, sz.w, sz.h, surface)
        Theme.paintRect(bb, rx, ry + sz.h - Theme.BORDER_THIN, sz.w, Theme.BORDER_THIN, div_col)

        local pad_x = math.floor(12 * self.text_scale + 0.5)
        local avail_w = math.max(24, sz.w - 2 * pad_x)
        local left_widths, right_widths, gap = computeHeaderWidgetWidths(
            self.left_widgets,
            self.right_widgets,
            avail_w,
            8
        )

        local left_edge = rx + pad_x
        for i = 1, #self.left_widgets do
            local btn = self.left_widgets[i]
            if btn and type(btn.paintTo) == "function" then
                local target_w = left_widths[i]
                local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = target_w, h = sz.h - 12 }
                if bsz.w ~= target_w and type(btn._recomputeSize) == "function" then
                    btn.width = target_w
                    btn:_recomputeSize()
                    bsz = btn:getSize()
                end
                local ly = ry + math.floor((sz.h - 1 - bsz.h) / 2)
                paintChildWithScreen(btn, bb, left_edge, ly, scr)
                if not btn.dimen or btn.dimen.x ~= left_edge or btn.dimen.y ~= ly then
                    btn.dimen = Theme.newGeom(left_edge, ly, bsz.w, bsz.h)
                end
                left_edge = left_edge + bsz.w + gap
            end
        end

        local right_edge = rx + sz.w - pad_x
        for i = #self.right_widgets, 1, -1 do
            local btn = self.right_widgets[i]
            if btn and type(btn.paintTo) == "function" then
                local target_w = right_widths[i]
                local bsz = type(btn.getSize) == "function" and btn:getSize() or { w = target_w, h = sz.h - 12 }
                if bsz.w ~= target_w and type(btn._recomputeSize) == "function" then
                    btn.width = target_w
                    btn:_recomputeSize()
                    bsz = btn:getSize()
                end
                right_edge = right_edge - bsz.w
                local by = ry + math.floor((sz.h - 1 - bsz.h) / 2)
                paintChildWithScreen(btn, bb, right_edge, by, scr)
                if not btn.dimen or btn.dimen.x ~= right_edge or btn.dimen.y ~= by then
                    btn.dimen = Theme.newGeom(right_edge, by, bsz.w, bsz.h)
                end
                right_edge = right_edge - gap
            end
        end

        local title_w = right_edge - left_edge
        if title_w > 4 and type(self.title) == "string" and self.title ~= "" then
            local title_pt = Theme.scaleFont(18, self.text_scale)
            if type(self.subtitle) == "string" and self.subtitle ~= "" then
                local title_h = Theme.lineHeight(title_pt, true)
                local sub_pt = Theme.scaleFont(13, self.text_scale)
                local sub_h = Theme.lineHeight(sub_pt, false)
                local top_y = ry + math.max(2, math.floor((sz.h - 1 - (title_h + sub_h + 2)) / 2))
                Theme.paintText(bb, left_edge, top_y, title_w, title_h, self.title, title_pt, {
                    fg = ink,
                    bg = surface,
                    bold = true,
                    align = "left",
                })
                Theme.paintText(bb, left_edge, top_y + title_h + 2, title_w, sub_h, self.subtitle, sub_pt, {
                    fg = ink,
                    bg = surface,
                    bold = false,
                    align = "left",
                })
            else
                Theme.paintText(bb, left_edge, ry, title_w, sz.h - 1, self.title, title_pt, {
                    fg = ink,
                    bg = surface,
                    bold = true,
                    align = "left",
                })
            end
        end
    end

    return MonoHeader
end

-- ============================================================================
-- 6. MonoDivider (crisp horizontal 1-bit rule)
-- ============================================================================

local function buildMonoDivider(Theme)
    local MonoDivider = Theme.BaseWidget:extend{
        width = 100,
        thickness = Theme.BORDER_THIN,
        subtle = false,
        screen = nil,
        radius = Theme.RADIUS,
        is_focusable = false,
        focusable = false,
    }

    function MonoDivider:init()
        self.radius = Theme.RADIUS
        self.thickness = math.max(1, math.floor(tonumber(self.thickness) or Theme.BORDER_THIN))
        self.width = math.max(1, math.floor(tonumber(self.width) or 100))
        local col = (self.subtle == true and type(Theme.resolvePaletteTokens) == "function")
            and Theme.resolvePaletteTokens(self.screen).divider or Theme.ink(self.screen)
        self.fg = col
        self._size = Theme.newGeom(0, 0, self.width, self.thickness)
        self.dimen = self._size:copy()
    end

    function MonoDivider:getSize()
        return self._size:copy()
    end

    function MonoDivider:paintTo(bb, x, y)
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        local col = (self.subtle == true and type(Theme.resolvePaletteTokens) == "function")
            and Theme.resolvePaletteTokens(self.screen).divider or Theme.ink(self.screen)
        self.fg = col
        self.dimen = Theme.newGeom(rx, ry, self.width, self.thickness)
        Theme.paintRect(bb, rx, ry, self.width, self.thickness, col)
    end

    return MonoDivider
end

-- ============================================================================
-- Factory Attachment onto Theme
-- ============================================================================

function MonoControls.attach(Theme, gettext_fn)
    local tr = type(gettext_fn) == "function" and gettext_fn or nil
    if not tr and type(Theme.tr) == "function" then
        tr = Theme.tr
    end
    if not tr and type(Theme.safeRequire) == "function" then
        local i18n = Theme.safeRequire("ui.i18n") or Theme.safeRequire("ui/i18n")
        if type(i18n) == "table" and type(i18n.t) == "function" then
            tr = i18n.t
        end
    end
    if not tr then
        tr = function(s)
            return s
        end
    end

    local MonoButton = buildMonoButton(Theme)
    local MonoChip = buildMonoChip(Theme, MonoButton)
    local MonoToggleRow = buildMonoToggleRow(Theme, tr)
    local MonoStepper = buildMonoStepper(Theme, MonoButton)
    local MonoHeader = buildMonoHeader(Theme)
    local MonoDivider = buildMonoDivider(Theme)

    Theme.MonoButton = MonoButton
    Theme.MonoChip = MonoChip
    Theme.MonoToggleRow = MonoToggleRow
    Theme.MonoStepper = MonoStepper
    Theme.MonoHeader = MonoHeader
    Theme.MonoDivider = MonoDivider

    return {
        MonoButton = MonoButton,
        MonoChip = MonoChip,
        MonoToggleRow = MonoToggleRow,
        MonoStepper = MonoStepper,
        MonoHeader = MonoHeader,
        MonoDivider = MonoDivider,
    }
end

MonoControls.build = MonoControls.attach

return MonoControls
