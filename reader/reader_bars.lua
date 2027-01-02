--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Lightweight 16-level e-ink reader wake-up top bar, compact borderless RTL-mirrored
jump bar, 1.1A dual-mode (`icon_text` / `icon_only`) 5-button SVG action bar, and
5 semantic long-press quick panels for `reader/reader_chrome.lua`
(UD-01, UD-06, KO-P03, KO-P04, KO-P05, INVARIANT §1.1, §1.6):
- Top bar ALWAYS displays `[☀ 亮度]` / `[☀ Light]` directly when `Device:hasFrontlight()`
  is true regardless of `icon_label_mode` (compact `☀` only on ultra-narrow screens),
  adjacent to `☆ 收藏本页` / `★ 已收藏本页`, with ZERO web reader button.
- Compact borderless jump bar (`«`, `‹`, `<page>`, `›`, `»`) preserving exact IDs &
  automatic RTL mirroring above a 1px `tokens.divider` hairline.
- 5-key bottom action bar using `ui/icons.lua` zero-white-box TYPE_BB8 stamps blended
  onto `tokens.surface_subtle` + centered 3dp active indicator bar on active toggles.
- 5 independent semantic long-press quick panels:
  1) `reading_mode` -> Quick layout/reading mode ChoiceDialog;
  2) `rotation` -> 4-way screen rotation ChoiceDialog;
  3) `auto_crop` -> Levels LUT quick preset ChoiceDialog (Off / Soft / Std / Strong);
  4) `zoom_hd` -> Immediate full-screen ghosting wipe `setDirty("all", "full")` + Toast;
  5) `settings` -> Native frontlight/warmth `ShowFlDialog` broadcast.
--]]--

-- INVARIANT(§1.1, §1.6)

local ok_i18n_mod, I18nMod = pcall(require, "ui.i18n")
local function defaultTranslate(s)
    local mod = package.loaded["ui.i18n"] or (ok_i18n_mod and I18nMod) or nil
    if type(mod) == "table" and type(mod.t) == "function" then
        return mod.t(s)
    end
    return s
end

local ReaderBars = {}

-- ============================================================================
-- Quick Long-Press Preset Tables & Pure Helpers
-- ============================================================================

ReaderBars.LAYOUT_QUICK_PRESETS = {
    {
        id = "single_rtl",
        label_key = "单页右→左",
        kvs = { reading_mode = "default_rtl", dual_page_mode = "off", split_wide_pages = false },
    },
    {
        id = "single_ltr",
        label_key = "单页左→右",
        kvs = { reading_mode = "ltr", dual_page_mode = "off", split_wide_pages = false },
    },
    {
        id = "split_wide",
        label_key = "宽图切半",
        kvs = { dual_page_mode = "off", split_wide_pages = true },
    },
    {
        id = "dual_landscape",
        label_key = "横屏双页",
        kvs = { dual_page_mode = "landscape_auto", split_wide_pages = false },
    },
    {
        id = "dual_always",
        label_key = "始终双页",
        kvs = { dual_page_mode = "always", split_wide_pages = false },
    },
}

ReaderBars.LEVELS_QUICK_PRESETS = {
    {
        id = "off",
        label_key = "关闭",
        kvs = { levels_enabled = false, levels_black_point = 0, levels_white_point = 100, levels_gamma = 50 },
    },
    {
        id = "soft",
        label_key = "柔和",
        kvs = { levels_enabled = true, levels_black_point = 6, levels_white_point = 94, levels_gamma = 48 },
    },
    {
        id = "standard",
        label_key = "标准",
        kvs = { levels_enabled = true, levels_black_point = 12, levels_white_point = 88, levels_gamma = 46 },
    },
    {
        id = "strong",
        label_key = "强对比",
        kvs = { levels_enabled = true, levels_black_point = 20, levels_white_point = 80, levels_gamma = 42 },
    },
}

local JUMP_BAR_WEIGHTS = { 0.85, 0.85, 2.0, 0.85, 0.85 }
local JUMP_BAR_TOTAL_WEIGHT = 5.4

local B = {}

function B.resolveIcons(Theme)
    return Theme.safeRequire("ui.icons") or Theme.safeRequire("ui/icons")
end

function B.normalizeIconLabelMode(Theme, raw)
    if type(Theme.normalizeIconLabelMode) == "function" then
        return Theme.normalizeIconLabelMode(raw)
    end
    return (raw == "icon_only") and "icon_only" or "icon_text"
end

function B.isValidIconLabelMode(raw)
    return raw == "icon_text" or raw == "icon_only"
end

function B.readStoredIconLabelMode(chrome)
    local storage = chrome.storage or (type(chrome.reader) == "table" and chrome.reader.storage) or nil
    local storage_opts = chrome.storage_opts or (type(chrome.reader) == "table" and chrome.reader.storage_opts) or nil
    if type(storage) ~= "table" or type(storage.loadConfig) ~= "function" or type(storage_opts) ~= "table" then
        return nil
    end
    local ok, cfg = pcall(storage.loadConfig, storage_opts)
    if not ok or type(cfg) ~= "table" or type(cfg.devices) ~= "table" then
        return nil
    end
    local dev_id = chrome.device_id
        or (type(chrome.reader) == "table" and chrome.reader.device_id)
        or (type(chrome.reader_settings) == "table" and chrome.reader_settings.device_id)
        or nil
    if type(dev_id) == "string" and dev_id ~= "" then
        local node = cfg.devices[dev_id]
        local prefs = type(node) == "table" and node.device_prefs or nil
        if type(prefs) == "table" and B.isValidIconLabelMode(prefs.icon_label_mode) then
            return prefs.icon_label_mode
        end
    end
    return nil
end

function B.closeActiveChoiceDialog(chrome)
    if chrome.active_choice_dialog and not chrome.active_choice_dialog._closed then
        if type(chrome.active_choice_dialog.close) == "function" then
            chrome.active_choice_dialog:close()
        end
    end
    chrome.active_choice_dialog = nil
end

function B.normalizeRotationValue(eff)
    local cur_rot = type(eff) == "table" and eff.screen_rotation or nil
    if cur_rot == nil or cur_rot == "follow" or cur_rot == "portrait_inverted" then
        cur_rot = (type(eff) == "table" and eff.rotation_mode) or cur_rot
    end
    if cur_rot == "follow" or cur_rot == nil then
        return "auto"
    elseif cur_rot == "portrait_inverted" then
        return "portrait_reversed"
    end
    return cur_rot
end

function B.resolveLayoutPresetId(eff, H)
    if type(eff) ~= "table" then
        return "single_rtl"
    end
    if eff.dual_page_mode == "always" then
        return "dual_always"
    elseif eff.dual_page_mode == "landscape_auto" then
        return "dual_landscape"
    elseif eff.split_wide_pages == true then
        return "split_wide"
    elseif not H.isRtl(eff) then
        return "single_ltr"
    end
    return "single_rtl"
end

function B.resolveLevelsPresetId(eff)
    if type(eff) ~= "table" then
        return "off"
    end
    local enabled = (eff.levels_enabled == true) or (eff.level_enabled == true)
    if not enabled then
        return "off"
    end
    local bp = tonumber(eff.levels_black_point ~= nil and eff.levels_black_point or eff.level_black)
    local wp = tonumber(eff.levels_white_point ~= nil and eff.levels_white_point or eff.level_white)
    if bp and wp then
        if bp <= 8 and wp >= 92 then
            return "soft"
        elseif bp >= 18 and wp <= 82 then
            return "strong"
        end
    end
    return "standard"
end

function B.findPresetById(list, id)
    for i = 1, #list do
        if list[i].id == id then
            return list[i]
        end
    end
    return nil
end

-- ============================================================================
-- ReaderActionButton (1.1A Dual-Mode SVG Stamp + Short Label + 3dp Active Bar)
-- ============================================================================

local function buildReaderActionButton(Theme, H)
    local ReaderActionButton = Theme.BaseWidget:extend{
        id = "",
        icon_id = nil,
        label = "",
        text = "",
        icon_label_mode = "icon_text",
        selected = false,
        enabled = true,
        width = 100,
        height = nil,
        font_size = 12,
        text_scale = 1.0,
        screen = nil,
        callback = nil,
        hold_callback = nil,
        border = 0,
        bold = false,
        radius = Theme.RADIUS,
        is_focusable = true,
        focusable = true,
        focused = false,
    }

    function ReaderActionButton:init()
        H.ensureInputContainerInit(self)
        self.text_scale = Theme.clampTextScale(self.text_scale)
        self.icon_label_mode = B.normalizeIconLabelMode(Theme, self.icon_label_mode)
        self.selected = self.selected == true
        self.bold = self.selected
        self.border = 0
        self.label = tostring(self.label ~= "" and self.label or self.text or "")
        self.text = (self.icon_label_mode == "icon_only") and "" or self.label
        if self.enabled == nil then
            self.enabled = true
        end
        self.is_focusable = self.enabled
        self.focusable = self.enabled
        self:_recomputeSize()
        Theme.bindTapHoldGestures(self)
    end

    function ReaderActionButton:_resolveIconSize()
        local metrics = Theme.getScreenMetrics(self.screen)
        local dpi = metrics and metrics.dpi or 160
        local scale = math.max(1.0, math.min(1.5, dpi / 160))
        local base = (self.icon_label_mode == "icon_only") and 24 or 20
        return math.floor(base * scale + 0.5), dpi
    end

    function ReaderActionButton:_recomputeSize()
        local icon_sz, dpi = self:_resolveIconSize()
        local bar_h = math.max(Theme.ACTIVE_BAR_H or 3, math.min(6, math.floor(3 * dpi / 160 + 0.5)))
        local h = self.height
        if not h then
            if self.icon_label_mode == "icon_only" then
                h = math.max(40, 6 + icon_sz + 5 + bar_h + 2)
            else
                local pt = Theme.scaleFont(self.font_size or 12, self.text_scale)
                local lh = Theme.lineHeight(pt, true)
                h = math.max(52, 4 + icon_sz + 2 + lh + 3 + bar_h + 2)
            end
        end
        local w = math.max(36, math.floor(tonumber(self.width) or 100))
        self._icon_size = icon_sz
        self._bar_h = bar_h
        self._size = Theme.newGeom(0, 0, w, math.floor(h))
        if not self.dimen then
            self.dimen = self._size:copy()
        else
            self.dimen.w = self._size.w
            self.dimen.h = self._size.h
        end
    end

    function ReaderActionButton:getSize()
        if not self._size then
            self:_recomputeSize()
        end
        return self._size:copy()
    end

    function ReaderActionButton:onFocus()
        if not self.is_focusable or self.enabled == false then
            return false
        end
        self.focused = true
        return true
    end

    function ReaderActionButton:onUnfocus()
        self.focused = false
        return true
    end

    function ReaderActionButton:onTap(_ges)
        if self.enabled == false then
            return false
        end
        if type(self.callback) == "function" then
            self.callback(self)
        end
        return true
    end

    function ReaderActionButton:onTapSelect(arg, ges)
        return self:onTap(Theme.extractGesture(arg, ges))
    end

    function ReaderActionButton:onHold(_ges)
        if self.enabled == false then
            return false
        end
        if type(self.hold_callback) == "function" then
            self.hold_callback(self)
            return true
        end
        return false
    end

    function ReaderActionButton:onHoldSelect(arg, ges)
        return self:onHold(Theme.extractGesture(arg, ges))
    end

    function ReaderActionButton:paintTo(bb, x, y)
        local sz = self:getSize()
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        self.dimen = Theme.newGeom(rx, ry, sz.w, sz.h)

        local scr = self.screen
        local tokens = type(Theme.resolvePaletteTokens) == "function" and Theme.resolvePaletteTokens(scr) or nil
        local bg = (tokens and type(tokens.surface_subtle) ~= "nil") and tokens.surface_subtle or Theme.surface(scr)
        local active_fg = (tokens and type(tokens.ink) ~= "nil") and tokens.ink or Theme.ink(scr)
        local idle_fg = (tokens and type(tokens.ink_secondary) ~= "nil") and tokens.ink_secondary or active_fg
        local fg = self.selected and active_fg or idle_fg
        self.bg = bg
        self.fg = fg

        Theme.paintRect(bb, rx, ry, sz.w, sz.h, bg)

        local Icons = B.resolveIcons(Theme)
        local bar_h = self._bar_h or (Theme.ACTIVE_BAR_H or 3)
        local content_h = math.max(12, sz.h - bar_h - 3)

        if self.icon_label_mode == "icon_only" then
            local icon_sz = math.min(
                self._icon_size or 24,
                math.max(12, content_h - 4),
                math.max(12, sz.w - 8)
            )
            local ix = rx + math.floor((sz.w - icon_sz) / 2)
            local iy = ry + math.max(2, math.floor((content_h - icon_sz) / 2))
            if type(Icons) == "table" and type(Icons.paint) == "function"
                and type(self.icon_id) == "string" and self.icon_id ~= "" then
                Icons.paint(bb, self.icon_id, ix, iy, icon_sz, fg, bg)
            end
        else
            local pt = Theme.scaleFont(self.font_size or 12, self.text_scale)
            local lh = Theme.lineHeight(pt, self.selected)
            local gap = 2
            local max_icon_h = math.max(12, content_h - lh - gap - 2)
            local icon_sz = math.min(self._icon_size or 20, max_icon_h, math.max(12, sz.w - 8))
            local block_h = icon_sz + gap + lh
            local top_y = ry + math.max(2, math.floor((content_h - block_h) / 2))
            local ix = rx + math.floor((sz.w - icon_sz) / 2)
            if type(Icons) == "table" and type(Icons.paint) == "function"
                and type(self.icon_id) == "string" and self.icon_id ~= "" then
                Icons.paint(bb, self.icon_id, ix, top_y, icon_sz, fg, bg)
            end
            Theme.paintText(bb, rx + 2, top_y + icon_sz + gap, math.max(1, sz.w - 4), lh, self.label, pt, {
                fg = fg,
                bg = bg,
                bold = self.selected,
                align = "center",
            })
        end

        if self.selected then
            if type(Theme.paintActiveIndicatorBar) == "function" then
                self._active_bar_rect = Theme.paintActiveIndicatorBar(bb, rx, ry + sz.h - bar_h - 1, sz.w, scr, {
                    height = bar_h,
                })
            else
                local bw = math.min(44, math.max(24, math.floor(sz.w * 0.44)))
                local bx = rx + math.floor((sz.w - bw) / 2)
                local by = ry + sz.h - bar_h - 1
                Theme.paintRect(bb, bx, by, bw, bar_h, active_fg)
                self._active_bar_rect = { x = bx, y = by, w = bw, h = bar_h, color = active_fg }
            end
        else
            self._active_bar_rect = nil
        end

        if self.focused then
            Theme.paintBorder(bb, rx + 1, ry + 1, math.max(1, sz.w - 2), math.max(1, sz.h - 2), Theme.BORDER_THICK, active_fg)
        end
    end

    return ReaderActionButton
end

-- ============================================================================
-- Chrome Bar Builders, Long-Press Quick Panels & Paint Delegation
-- ============================================================================

function ReaderBars.build(deps)
    local cfg = type(deps) == "table" and deps or {}
    local Theme = cfg.Theme or require("ui.theme")
    local ModalSheet = cfg.ModalSheet or require("ui.modal_sheet")
    local ReaderChrome = cfg.ReaderChrome or {}
    local H = cfg.H or {}
    local tr = type(cfg.gettext) == "function" and cfg.gettext or defaultTranslate

    local ReaderActionButton = buildReaderActionButton(Theme, H)

    local function attachToChrome(Chrome)
        -- Device:hasFrontlight() MUST be invoked with colon/self + parentheses (§1.6).
        function Chrome:_hasFrontlight()
            local dev = self.device
            if dev == nil and type(self.reader) == "table" and self.reader.device ~= nil then
                dev = self.reader.device
            end
            if dev == nil then
                dev = Theme.safeRequire("device")
            end
            if type(dev) == "table" and type(dev.hasFrontlight) == "function" then
                local ok, res = pcall(dev.hasFrontlight, dev)
                return ok and (res == true) or false
            end
            return false
        end

        function Chrome:_resolveIconLabelMode(eff)
            if B.isValidIconLabelMode(self.icon_label_mode) then
                return self.icon_label_mode
            end
            local settings = type(eff) == "table" and eff or self:_getEffectiveSettings()
            if type(settings) == "table" and B.isValidIconLabelMode(settings.icon_label_mode) then
                return settings.icon_label_mode
            end
            local stored = B.readStoredIconLabelMode(self)
            if stored then
                return stored
            end
            return B.normalizeIconLabelMode(Theme, nil)
        end

        function Chrome:setIconLabelMode(mode)
            self.icon_label_mode = (mode == nil) and nil or B.normalizeIconLabelMode(Theme, mode)
            self:syncFromReader()
            if self._bars_visible then
                self:_setDirty("ui")
            end
            return self:_resolveIconLabelMode()
        end

        function Chrome:_openQuickChoiceDialog(title, items, selected_value, opts, on_pick)
            local options = type(opts) == "table" and opts or {}
            B.closeActiveChoiceDialog(self)
            local this, dlg = self, nil
            dlg = ModalSheet.showChoiceDialog({
                title = title,
                choices = items,
                selected_value = selected_value,
                text_scale = self.text_scale,
                ui_manager = options.ui_manager or self.ui_manager,
                screen = options.screen or self:_getScreen(),
                is_remote_enabled = self:_resolveRemoteEnabled(options.is_remote_enabled),
                auto_show = options.auto_show,
                on_select = function(val)
                    this.active_choice_dialog = nil
                    if type(on_pick) == "function" then
                        on_pick(val)
                    end
                end,
                on_close = function()
                    if this.active_choice_dialog == dlg then
                        this.active_choice_dialog = nil
                    end
                end,
            })
            dlg.menu_items = items
            self.active_choice_dialog = dlg
            return dlg
        end

        -- KO-P04: Always display explicit `[☀ 亮度]` / `[☀ Light]` on top bar when
        -- Device:hasFrontlight() is true regardless of icon_label_mode (icon_text / icon_only).
        function Chrome:_buildTopBar(metrics)
            local this = self
            local scr = self:_getScreen()
            local subtle_r = Theme.SUBTLE_RADIUS or 4
            local series_title = (self.reader and type(self.reader.getSeriesTitle) == "function")
                and self.reader:getSeriesTitle() or ""
            local book_title = (self.reader and type(self.reader.getBookTitle) == "function")
                and self.reader:getBookTitle() or ""
            local header_title = ReaderChrome.formatHeaderTitle(series_title, book_title)

            local back_btn = Theme.MonoButton:new{
                text = tr("← 返回"),
                font_size = 15,
                corner_radius = subtle_r,
                bg_token = "surface",
                border_token = "border_subtle",
                screen = scr,
                text_scale = self.text_scale,
                callback = function()
                    if type(this.on_back) == "function" then
                        this.on_back()
                    elseif this.reader and type(this.reader.close) == "function" then
                        this.reader:close()
                    end
                end,
            }

            local fav_info = (self.reader and type(self.reader.getCurrentSlotFavoriteInfo) == "function")
                and self.reader:getCurrentSlotFavoriteInfo() or nil
            local is_fav = type(fav_info) == "table" and fav_info.favorited == true
            local fav_btn = Theme.MonoButton:new{
                id = "page_favorite",
                text = is_fav and ("★ " .. tr("已收藏本页")) or ("☆ " .. tr("收藏本页")),
                selected = is_fav,
                font_size = 15,
                corner_radius = subtle_r,
                bg_token = "surface",
                border_token = "border_subtle",
                screen = scr,
                text_scale = self.text_scale,
                callback = function() this:_handlePageFavoriteAction() end,
            }

            local right_buttons = {}
            local fl_btn = nil
            if self:_hasFrontlight() then
                local full_fl_label = "☀ " .. tr("亮度")
                local compact_fl_label = "☀"
                fl_btn = Theme.MonoButton:new{
                    id = "frontlight",
                    text = full_fl_label,
                    full_label = full_fl_label,
                    compact_label = compact_fl_label,
                    font_size = 15,
                    padding_h = math.floor(10 * self.text_scale + 0.5),
                    corner_radius = subtle_r,
                    bg_token = "surface",
                    border_token = "border_subtle",
                    screen = scr,
                    text_scale = self.text_scale,
                    callback = function() this:triggerFrontlightDialog() end,
                }
                -- Ultra-narrow adaptive rule: shrink to `☀` only when full label crowds title.
                local pad_x = math.floor(12 * self.text_scale + 0.5)
                local avail_w = math.max(120, (tonumber(metrics.w) or 600) - 2 * pad_x)
                local min_title_w = math.min(100, math.floor((tonumber(metrics.w) or 600) * 0.16))
                if (back_btn:getSize().w + fl_btn:getSize().w + fav_btn:getSize().w + 16 + min_title_w) > avail_w then
                    fl_btn.text = compact_fl_label
                    fl_btn.width = nil
                    fl_btn:_recomputeSize()
                end
                right_buttons[#right_buttons + 1] = fl_btn
            end
            right_buttons[#right_buttons + 1] = fav_btn

            -- Strict UD-06 parity: ZERO web reader button on top bar; subtle 16-level bar + 1px divider.
            self.top_bar = Theme.MonoHeader:new{
                title = header_title,
                left_button = back_btn,
                right_buttons = right_buttons,
                width = metrics.w,
                bg_token = "surface_subtle",
                divider_token = "divider",
                screen = scr,
                text_scale = self.text_scale,
            }
            self.back_button = back_btn
            self.frontlight_button = fl_btn
            self.page_favorite_button = fav_btn
        end

        function Chrome:_handlePageFavoriteAction(opts)
            local reader = self.reader
            if not reader or type(reader.getCurrentSlotFavoriteInfo) ~= "function"
                or type(reader.togglePageFavorite) ~= "function" then
                return false
            end
            local info = reader:getCurrentSlotFavoriteInfo()
            if type(info) ~= "table" then
                return false
            end
            if not (info.is_dual and info.left_page and info.right_page and info.left_page ~= info.right_page) then
                return info.page and reader:togglePageFavorite(info.page) or false
            end
            local left_fmt = info.left_favorited and tr("★ 取消收藏左页（第 %d 页）") or tr("☆ 收藏左页（第 %d 页）")
            local right_fmt = info.right_favorited and tr("★ 取消收藏右页（第 %d 页）") or tr("☆ 收藏右页（第 %d 页）")
            local items = {
                { id = "fav_left", value = info.left_page, selected = info.left_favorited == true,
                    label = string.format(left_fmt, info.left_page) },
                { id = "fav_right", value = info.right_page, selected = info.right_favorited == true,
                    label = string.format(right_fmt, info.right_page) },
            }
            return self:_openQuickChoiceDialog(tr("收藏当前双页"), items, nil, opts, function(page_num)
                reader:togglePageFavorite(page_num)
            end)
        end

        function Chrome:_computeBottomBarMetrics()
            local metrics = self:_getScreenMetrics()
            local dpi = metrics and metrics.dpi or 160
            local dpi_scale = math.max(1.0, math.min(1.5, dpi / 160))
            local icon_mode = self:_resolveIconLabelMode()
            local bar_h = math.max(Theme.ACTIVE_BAR_H or 3, math.min(6, math.floor(3 * dpi / 160 + 0.5)))

            local jump_pt = Theme.scaleFont(15, self.text_scale)
            local act_pt = Theme.scaleFont(13, self.text_scale)
            local lbl_pt = Theme.scaleFont(12, self.text_scale)
            local jump_lh = type(Theme.lineHeight) == "function" and Theme.lineHeight(jump_pt, true)
                or math.ceil(jump_pt * 1.4)
            local act_lh = type(Theme.lineHeight) == "function" and Theme.lineHeight(act_pt, false)
                or math.ceil(act_pt * 1.4)
            local lbl_lh = type(Theme.lineHeight) == "function" and Theme.lineHeight(lbl_pt, true)
                or math.ceil(lbl_pt * 1.4)

            local pad_x = math.max(8, math.floor(10 * self.text_scale + 0.5))
            local pad_y = math.max(4, math.floor(math.max(6 * self.text_scale, act_lh * 0.16) + 0.5))
            local jump_h = math.max(34, math.floor(38 * self.text_scale + 0.5), jump_lh + 16)

            local icon_sz = math.floor(((icon_mode == "icon_only") and 24 or 20) * dpi_scale + 0.5)
            local act_h
            if icon_mode == "icon_only" then
                act_h = math.max(40, math.floor(42 * self.text_scale + 0.5), icon_sz + bar_h + 12, act_lh + 18)
            else
                act_h = math.max(52, math.floor(54 * self.text_scale + 0.5), icon_sz + lbl_lh + bar_h + 12, act_lh + 18)
            end

            local bottom_h = Theme.BORDER_THIN + pad_y + jump_h + pad_y + Theme.BORDER_THIN + pad_y + act_h + pad_y
            return {
                pad_x = pad_x,
                pad_y = pad_y,
                gap = 6,
                jump_h = jump_h,
                act_h = act_h,
                bottom_h = bottom_h,
                icon_label_mode = icon_mode,
            }
        end

        function Chrome:_buildJumpBar(eff)
            local this = self
            local scr = self:_getScreen()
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
            local is_rtl = H.isRtl(eff)
            local subtle_r = Theme.SUBTLE_RADIUS or 4

            local function makeNavBtn(id, glyph, enabled, cb)
                return Theme.MonoButton:new{
                    id = id,
                    text = glyph,
                    height = btn_h,
                    font_size = 16,
                    bold = true,
                    bordersize = 0,
                    bg_token = "surface_subtle",
                    corner_radius = subtle_r,
                    enabled = enabled,
                    screen = scr,
                    text_scale = self.text_scale,
                    callback = cb,
                }
            end

            local prev_vol_btn = makeNavBtn("prev_vol", is_rtl and "»" or "«", has_prev_vol, function()
                if this.reader and type(this.reader.prevVolume) == "function" then this.reader:prevVolume() end
            end)
            local step_prev_btn = makeNavBtn("step_prev", is_rtl and "›" or "‹", true, function()
                if this.reader and type(this.reader.prevSlot) == "function" then this.reader:prevSlot() end
            end)
            local page_btn = Theme.MonoButton:new{
                id = "page_indicator",
                text = ReaderChrome.formatPageBadge(slot or cur_page, total_pages),
                height = btn_h,
                font_size = 14,
                bold = true,
                bg_token = "surface",
                border_token = "border_subtle",
                corner_radius = Theme.PILL_RADIUS or 10,
                screen = scr,
                text_scale = self.text_scale,
                callback = function() this:openJumpPageDialog() end,
            }
            local step_next_btn = makeNavBtn("step_next", is_rtl and "‹" or "›", true, function()
                if this.reader and type(this.reader.nextSlot) == "function" then this.reader:nextSlot() end
            end)
            local next_vol_btn = makeNavBtn("next_vol", is_rtl and "«" or "»", has_next_vol, function()
                if this.reader and type(this.reader.nextVolume) == "function" then this.reader:nextVolume() end
            end)

            self._jump_bar_is_rtl = is_rtl
            if is_rtl then
                self.jump_bar_buttons = { next_vol_btn, step_next_btn, page_btn, step_prev_btn, prev_vol_btn }
            else
                self.jump_bar_buttons = { prev_vol_btn, step_prev_btn, page_btn, step_next_btn, next_vol_btn }
            end
        end

        -- --------------------------------------------------------------------
        -- 5 Semantic Long-Press Quick Panels & Full Refresh Toast
        -- --------------------------------------------------------------------

        function Chrome:_showQuickToast(text)
            local msg = tostring(text or "")
            if msg == "" then
                return false
            end
            self._last_toast_text = msg
            if type(self.on_toast) == "function" then
                pcall(self.on_toast, msg, self)
            end
            local ui = H.getUIManager(self.ui_manager)
            local InfoMessage = Theme.safeRequire("ui/widget/infomessage")
            if type(ui) == "table" and type(ui.show) == "function"
                and type(InfoMessage) == "table" and type(InfoMessage.new) == "function" then
                ui:show(InfoMessage:new{ text = msg, timeout = 1.5 })
                return true
            end
            return false
        end

        function Chrome:_openLayoutModeQuickPanel(opts)
            local eff = self:_getEffectiveSettings()
            local cur_id = B.resolveLayoutPresetId(eff, H)
            local items = {}
            for i = 1, #ReaderBars.LAYOUT_QUICK_PRESETS do
                local p = ReaderBars.LAYOUT_QUICK_PRESETS[i]
                items[i] = { id = p.id, value = p.id, label = tr(p.label_key), selected = (p.id == cur_id) }
            end
            local this = self
            return self:_openQuickChoiceDialog(tr("快捷阅读模式"), items, cur_id, opts, function(preset_id)
                local preset = B.findPresetById(ReaderBars.LAYOUT_QUICK_PRESETS, preset_id)
                if preset then
                    local scope = this:_getSeriesId() and this._active_scope or "global"
                    this:_applySettingsBatch(scope, preset.kvs, true, "layout_mode")
                    if not (this.reader and type(this.reader.onSettingsChanged) == "function") then
                        this:_setDirty("ui")
                    end
                end
            end)
        end

        function Chrome:_openRotationQuickPanel(opts)
            local eff = self:_getEffectiveSettings()
            local cur_rot = B.normalizeRotationValue(eff)
            local rot_opts = ReaderChrome.getScreenRotationOptions()
            local items = {}
            for i = 1, #rot_opts do
                items[i] = {
                    id = rot_opts[i].value,
                    value = rot_opts[i].value,
                    label = rot_opts[i].label,
                    selected = (rot_opts[i].value == cur_rot),
                }
            end
            local this = self
            return self:_openQuickChoiceDialog(tr("屏幕旋转"), items, cur_rot, opts, function(val)
                local scope = this:_getSeriesId() and this._active_scope or "global"
                this:_applySettingValue(scope, "screen_rotation", val, true)
                if not (this.reader and type(this.reader.onSettingsChanged) == "function") then
                    this:_setDirty("ui")
                end
            end)
        end

        function Chrome:_openLevelsQuickPanel(opts)
            local eff = self:_getEffectiveSettings()
            local cur_id = B.resolveLevelsPresetId(eff)
            local items = {}
            for i = 1, #ReaderBars.LEVELS_QUICK_PRESETS do
                local p = ReaderBars.LEVELS_QUICK_PRESETS[i]
                items[i] = { id = p.id, value = p.id, label = tr(p.label_key), selected = (p.id == cur_id) }
            end
            local this = self
            return self:_openQuickChoiceDialog(tr("净底强对比（色阶）"), items, cur_id, opts, function(preset_id)
                local preset = B.findPresetById(ReaderBars.LEVELS_QUICK_PRESETS, preset_id)
                if preset then
                    local scope = this:_getSeriesId() and this._active_scope or "global"
                    this:_applySettingsBatch(scope, preset.kvs, false, "levels_preset")
                    if not (this.reader and type(this.reader.onSettingsChanged) == "function") then
                        this:_setDirty("ui")
                    end
                end
            end)
        end

        function Chrome:_triggerFullRefreshWithToast()
            if self.reader and self.reader.swipe_governor
                and type(self.reader.swipe_governor.resetGhosting) == "function" then
                pcall(self.reader.swipe_governor.resetGhosting, self.reader.swipe_governor)
            end
            local ui = H.getUIManager(self.ui_manager)
            if type(ui) == "table" and type(ui.setDirty) == "function" then
                ui:setDirty("all", "full")
            end
            self:_showQuickToast(tr("已完成全刷消残影"))
            return true
        end

        function Chrome:_buildActionBar(eff)
            local this = self
            local scr = self:_getScreen()
            local metrics = self:_getScreenMetrics()
            local bm = self:_computeBottomBarMetrics()
            local btn_h = bm.act_h
            local icon_mode = self:_resolveIconLabelMode(eff)

            local mode_label = tr("阅读模式")
            if eff.dual_page_mode == "always" or eff.dual_page_mode == "landscape_auto" then
                mode_label = tr("双页")
            elseif eff.split_wide_pages == true then
                mode_label = tr("切半")
            end

            local zoomed = self.reader and type(self.reader.isQuadrantZoomActive) == "function"
                and self.reader:isQuadrantZoomActive()
            local qz = self.reader and self.reader.quadrant_zoom or nil
            local zoom_label = tr("看大图")
            if zoomed then
                if type(qz) == "table" and qz.mode == "panel" and qz.is_hd == true then
                    zoom_label = tr("四象限")
                else
                    zoom_label = tr("HD 原图")
                end
            end
            local rot_label = tr("旋转")
            local crop_label = tr("裁白边")
            local set_label = tr("设置")

            -- Adaptive font size for 5-key label budget on narrow 6-inch screens @ 1.30x.
            local act_font_size = 12
            if icon_mode ~= "icon_only" then
                local sw = tonumber(metrics and metrics.w) or 600
                local inner_w = math.max(120, sw - 2 * bm.pad_x)
                local max_lbl_w = math.max(24, math.floor((inner_w - 4 * bm.gap) / 5) - 4)
                local labels = { mode_label, rot_label, crop_label, zoom_label, set_label }
                while act_font_size > 10 do
                    local fits = true
                    local pt = Theme.scaleFont(act_font_size, self.text_scale)
                    for i = 1, #labels do
                        if Theme.measureText(labels[i], pt, true) > max_lbl_w then
                            fits = false
                            break
                        end
                    end
                    if fits then
                        break
                    end
                    act_font_size = act_font_size - 1
                end
            end

            local function makeActBtn(id, icon_id, lbl, selected, tap_cb, hold_cb)
                return ReaderActionButton:new{
                    id = id,
                    icon_id = icon_id,
                    label = lbl,
                    icon_label_mode = icon_mode,
                    height = btn_h,
                    font_size = act_font_size,
                    selected = selected == true,
                    screen = scr,
                    text_scale = self.text_scale,
                    callback = tap_cb,
                    hold_callback = hold_cb,
                }
            end

            self.action_bar_buttons = {
                makeActBtn("reading_mode", "reader_mode", mode_label, false,
                    function() this:_cycleQuickLayoutMode() end,
                    function() this:_openLayoutModeQuickPanel() end),
                makeActBtn("rotation", "rotate", rot_label, false,
                    function() this:_cycleScreenRotation() end,
                    function() this:_openRotationQuickPanel() end),
                makeActBtn("auto_crop", "crop", crop_label, eff.auto_crop == true,
                    function() this:_toggleAutoCrop() end,
                    function() this:_openLevelsQuickPanel() end),
                makeActBtn("zoom_hd", "zoom", zoom_label, zoomed == true,
                    function() this:_handleZoomHdAction() end,
                    function() this:_triggerFullRefreshWithToast() end),
                makeActBtn("settings", "settings", set_label, false,
                    function() this:openSettingsDrawer() end,
                    function() this:triggerFrontlightDialog() end),
            }
        end

        -- Pure layout calculator shared by syncFromReader() and _paintBars() so hitboxes
        -- always reflect true screen coordinates even before the next paintTo frame.
        function Chrome:_layoutBottomBars(ox, oy, sw, sh)
            local metrics = self:_getScreenMetrics()
            local x0 = math.floor(ox or 0)
            local y0 = math.floor(oy or 0)
            local w0 = math.floor(sw or metrics.w)
            local h0 = math.floor(sh or metrics.h)
            local bm = self:_computeBottomBarMetrics()
            local pad_x = bm.pad_x
            local pad_y = bm.pad_y
            local gap = bm.gap
            local jump_h = bm.jump_h
            local act_h = bm.act_h
            local bottom_h = bm.bottom_h
            local bottom_y = y0 + h0 - bottom_h
            self._bottom_chrome_dimen = Theme.newGeom(x0, bottom_y, w0, bottom_h)

            local inner_w = math.max(120, w0 - 2 * pad_x)
            local jump_y = bottom_y + Theme.BORDER_THIN + pad_y
            local j_btns = self.jump_bar_buttons or {}
            local j_avail = math.max(5 * 24, inner_w - 4 * gap)
            local jx = x0 + pad_x
            for i = 1, #j_btns do
                local btn = j_btns[i]
                local w = (i == #j_btns) and math.max(24, (x0 + w0 - pad_x) - jx)
                    or math.max(24, math.floor(j_avail * (JUMP_BAR_WEIGHTS[i] or 1) / JUMP_BAR_TOTAL_WEIGHT))
                btn.width = w
                btn.height = jump_h
                btn:_recomputeSize()
                btn.dimen = Theme.newGeom(jx, jump_y, w, jump_h)
                jx = jx + w + gap
            end

            local div_y = jump_y + jump_h + pad_y
            local act_y = div_y + Theme.BORDER_THIN + pad_y
            local a_btns = self.action_bar_buttons or {}
            local n_act = #a_btns
            if n_act > 0 then
                local a_avail = math.max(n_act * 24, inner_w - (n_act - 1) * gap)
                local ax = x0 + pad_x
                for i = 1, n_act do
                    local btn = a_btns[i]
                    local w = (i == n_act) and math.max(24, (x0 + w0 - pad_x) - ax)
                        or math.max(24, math.floor(a_avail / n_act))
                    btn.width = w
                    btn.height = act_h
                    btn:_recomputeSize()
                    btn.dimen = Theme.newGeom(ax, act_y, w, act_h)
                    ax = ax + w + gap
                end
            end
            return bm, bottom_y, div_y
        end

        function Chrome:_paintBars(bb, ox, oy, sw, sh)
            self._last_bars_ox = ox
            self._last_bars_oy = oy
            local scr = self:_getScreen()
            local tokens = type(Theme.resolvePaletteTokens) == "function" and Theme.resolvePaletteTokens(scr) or nil
            local bar_bg = (tokens and type(tokens.surface_subtle) ~= "nil")
                and tokens.surface_subtle or Theme.surface(scr)
            local divider = (tokens and type(tokens.divider) ~= "nil")
                and tokens.divider or Theme.ink(scr)

            -- 1. Wake-up top bar (subtle 16-level bg + 1px fine divider).
            if self.top_bar then
                self.top_bar.screen = scr
                self.top_bar.width = sw
                self.top_bar:_recomputeSize()
                self.top_bar:paintTo(bb, ox, oy)
            end

            -- 2. Bottom container: 1px fine divider + compact jump bar + 1px divider + 5-key SVG action bar.
            local bm, bottom_y, div_y = self:_layoutBottomBars(ox, oy, sw, sh)
            Theme.paintRect(bb, ox, bottom_y, sw, bm.bottom_h, bar_bg)
            Theme.paintRect(bb, ox, bottom_y, sw, Theme.BORDER_THIN, divider)

            local j_btns = self.jump_bar_buttons or {}
            for i = 1, #j_btns do
                local btn = j_btns[i]
                btn.screen = scr
                btn:paintTo(bb, btn.dimen.x, btn.dimen.y)
            end

            Theme.paintRect(bb, ox, div_y, sw, Theme.BORDER_THIN, divider)

            local a_btns = self.action_bar_buttons or {}
            for i = 1, #a_btns do
                local btn = a_btns[i]
                btn.screen = scr
                btn:paintTo(bb, btn.dimen.x, btn.dimen.y)
            end
        end
    end

    return {
        ReaderActionButton = ReaderActionButton,
        attachToChrome = attachToChrome,
    }
end

return ReaderBars
