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

-- INVARIANT(§1.5, §1.6)

local Theme = require("ui.theme")
local ModalSheet = require("ui.modal_sheet")
local DrawerBlocks = require("reader.reader_drawer_blocks")
local RenderSlots = Theme.safeRequire("reader.render_slots")

local ok_i18n, I18nMod = pcall(require, "ui.i18n")
local function _(s)
    local mod = package.loaded["ui.i18n"] or (ok_i18n and I18nMod) or nil
    if type(mod) == "table" and type(mod.t) == "function" then
        return mod.t(s)
    end
    return s
end

local ReaderChrome = {}

ReaderChrome.TAP_GUIDE_DURATION_SEC = 5
ReaderChrome.TAB_READING_MODE = 0
ReaderChrome.TAB_GENERAL = 1
ReaderChrome.TAB_COLOR_FILTER = 2

-- ============================================================================
-- Dynamic Settings Option Builders (Zero Module-Load Freeze, Strict 1:1 Parity)
-- ============================================================================

function ReaderChrome.getReadingModeOptions()
    return {
        { value = "default_rtl", label = _("默认 (日漫右→左)") },
        { value = "rtl", label = _("右向左 (RTL)") },
        { value = "ltr", label = _("左向右 (LTR)") },
        { value = "vertical", label = _("上下分页") },
    }
end

function ReaderChrome.getScreenRotationOptions()
    return {
        { value = "auto", label = _("跟随系统") },
        { value = "portrait", label = _("竖屏") },
        { value = "landscape", label = _("横屏") },
        { value = "portrait_reversed", label = _("反向竖屏") },
    }
end

function ReaderChrome.getScaleTypeOptions()
    return {
        { value = "fit_screen", label = _("适应屏幕") },
        { value = "fit_width", label = _("适应宽度") },
        { value = "fit_height", label = _("适应高度") },
        { value = "original", label = _("原始尺寸") },
    }
end

function ReaderChrome.getZoomStartOptions()
    return {
        { value = "auto", label = _("自动") },
        { value = "left", label = _("左侧") },
        { value = "right", label = _("右侧") },
        { value = "center", label = _("居中") },
    }
end

function ReaderChrome.getDualPageOptions()
    return {
        { value = "off", label = _("关闭") },
        { value = "landscape_auto", label = _("横屏自动") },
        { value = "always", label = _("始终开启") },
    }
end

function ReaderChrome.getTapZoneSchemeOptions()
    return {
        { value = "default_lr", label = _("标准三区") },
        { value = "kindle", label = _("Kindle 式") },
        { value = "l_shape", label = _("L 形单手") },
        { value = "edge", label = _("仅边缘翻页") },
        { value = "off", label = _("关闭点击翻页") },
    }
end

function ReaderChrome.getTapZoneInvertOptions()
    return {
        { value = "none", label = _("不翻转") },
        { value = "horizontal", label = _("水平翻转") },
        { value = "vertical", label = _("垂直翻转") },
        { value = "both", label = _("水平+垂直") },
    }
end

function ReaderChrome.getFullRefreshPolicyOptions()
    return {
        { value = "smart_ghosting", label = _("智能感知 24×32") },
        { value = "every_1", label = _("每1页") },
        { value = "every_3", label = _("每3页") },
        { value = "every_5", label = _("每5页") },
        { value = "every_10", label = _("每10页") },
        { value = "follow_koreader", label = _("跟随 KOReader") },
    }
end

function ReaderChrome.getSwipeAnimationOptions()
    return {
        { value = "off", label = _("关") },
        { value = "fast", label = _("快 6步") },
        { value = "standard", label = _("标准 12步") },
        { value = "slow", label = _("慢 20步") },
    }
end

-- Backward-compatible table exports (UI rendering always calls dynamic get*Options() above).
ReaderChrome.READING_MODE_OPTIONS = ReaderChrome.getReadingModeOptions()
ReaderChrome.SCREEN_ROTATION_OPTIONS = ReaderChrome.getScreenRotationOptions()
ReaderChrome.SCALE_TYPE_OPTIONS = ReaderChrome.getScaleTypeOptions()
ReaderChrome.ZOOM_START_OPTIONS = ReaderChrome.getZoomStartOptions()
ReaderChrome.DUAL_PAGE_OPTIONS = ReaderChrome.getDualPageOptions()
ReaderChrome.TAP_ZONE_SCHEME_OPTIONS = ReaderChrome.getTapZoneSchemeOptions()
ReaderChrome.TAP_ZONE_INVERT_OPTIONS = ReaderChrome.getTapZoneInvertOptions()
ReaderChrome.FULL_REFRESH_POLICY_OPTIONS = ReaderChrome.getFullRefreshPolicyOptions()
ReaderChrome.SWIPE_ANIMATION_OPTIONS = ReaderChrome.getSwipeAnimationOptions()

-- ============================================================================
-- Helper Namespace (keeps upvalues well under LuaJIT 60-upvalue limit, §1.6)
-- ============================================================================

local H = {}

function H.getUIManager(explicit_ui)
    if type(explicit_ui) ~= "nil" then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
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
    local rs = (type(RenderSlots) == "table" and RenderSlots) or Theme.safeRequire("reader.render_slots")
    if type(rs) == "table" and type(rs.isRtl) == "function" then
        return rs.isRtl(settings)
    end
    if type(settings) ~= "table" then
        return true
    end
    local mode = settings.reading_mode
    if mode == "ltr" or mode == "vertical" or mode == "vertical_paged" then
        return false
    end
    if mode == "default_rtl" then
        local dir = settings.series_reading_direction
        if type(dir) == "string" and string.upper(dir:match("^%s*(.-)%s*$")) == "LEFT_TO_RIGHT" then
            return false
        end
    end
    return true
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

function Chrome:_getScreen()
    if self.screen ~= nil then
        return self.screen
    end
    if type(self.reader) == "table" then
        if type(self.reader._getScreen) == "function" then
            return self.reader:_getScreen()
        end
        if self.reader.screen ~= nil then
            return self.reader.screen
        end
    end
    local dev = self.device or Theme.safeRequire("device")
    return (type(dev) == "table" and dev.screen) or nil
end

function Chrome:_resolveRemoteEnabled(override)
    if override ~= nil then
        return override
    end
    local this = self
    return function()
        return this.reader ~= nil
            and type(this.reader._isRemoteControlEnabled) == "function"
            and this.reader:_isRemoteControlEnabled()
    end
end

function Chrome:_getScreenMetrics()
    if self.reader and type(self.reader.getScreenMetrics) == "function" then
        return self.reader:getScreenMetrics()
    end
    return Theme.getScreenMetrics(self:_getScreen())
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

function Chrome:_applySettingsBatch(scope, kvs, rebuild_slots, notify_key)
    if type(kvs) ~= "table" then
        return
    end
    local series_id = self:_getSeriesId()
    local target_scope = (scope == "series" and series_id ~= nil) and "series" or "global"
    if self.reader_settings and type(self.reader_settings.setBatch) == "function" then
        self.reader_settings:setBatch(target_scope, series_id, kvs)
    elseif self.reader_settings and type(self.reader_settings.setSetting) == "function" then
        for k, v in pairs(kvs) do
            self.reader_settings:setSetting(target_scope, series_id, k, v)
        end
    else
        self._local_settings = self._local_settings or {}
        if self.reader then
            self.reader._fallback_settings = self.reader._fallback_settings or {}
        end
        for k, v in pairs(kvs) do
            self._local_settings[k] = v
            if self.reader then
                self.reader._fallback_settings[k] = v
            end
        end
        if self.reader then
            self.reader._fallback_render_gen = (self.reader._fallback_render_gen or 1) + 1
        end
    end
    self:_notifySettingsChanged(notify_key or "batch", rebuild_slots)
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

function Chrome:_hasFrontlight()
    local dev = self.device
    if dev == nil and type(self.reader) == "table" and self.reader.device ~= nil then
        dev = self.reader.device
    end
    if dev == nil then
        dev = Theme.safeRequire("device")
    end
    -- Device:hasFrontlight() MUST be called with colon/self + parentheses (§1.6).
    if type(dev) == "table" and type(dev.hasFrontlight) == "function" then
        local ok, res = pcall(dev.hasFrontlight, dev)
        return ok and (res == true) or false
    end
    return false
end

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
        screen = self:_getScreen(),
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
        text = is_fav and ("★ " .. _("已收藏本页")) or ("☆ " .. _("收藏本页")),
        selected = is_fav,
        font_size = 15,
        screen = self:_getScreen(),
        text_scale = self.text_scale,
        callback = function() this:_handlePageFavoriteAction() end,
    }

    local right_buttons = {}
    local fl_btn = nil
    if self:_hasFrontlight() then
        local full_fl_label = "☀ " .. _("亮度")
        local compact_fl_label = "☀"
        local fl_pad_h = math.floor(10 * self.text_scale + 0.5)
        fl_btn = Theme.MonoButton:new{
            id = "frontlight",
            text = full_fl_label,
            full_label = full_fl_label,
            compact_label = compact_fl_label,
            font_size = 15,
            padding_h = fl_pad_h,
            screen = self:_getScreen(),
            text_scale = self.text_scale,
            callback = function() this:triggerFrontlightDialog() end,
        }
        -- Narrow-screen adaptive label: shrink to icon-only `☀` if full label crowds the title.
        local pad_x = math.floor(12 * self.text_scale + 0.5)
        local avail_w = math.max(120, (tonumber(metrics.w) or 600) - 2 * pad_x)
        local back_w = back_btn:getSize().w
        local fav_w = fav_btn:getSize().w
        local fl_w = fl_btn:getSize().w
        local min_title_w = math.min(100, math.floor((tonumber(metrics.w) or 600) * 0.16))
        if (back_w + fl_w + fav_w + 16 + min_title_w) > avail_w then
            fl_btn.text = compact_fl_label
            fl_btn.width = nil
            fl_btn:_recomputeSize()
        end
        right_buttons[#right_buttons + 1] = fl_btn
    end
    right_buttons[#right_buttons + 1] = fav_btn

    -- Strict UD-06 parity: ZERO web reader button on top bar; compact frontlight (when hw supports) + page-favorite.
    self.top_bar = Theme.MonoHeader:new{
        title = header_title,
        left_button = back_btn,
        right_buttons = right_buttons,
        width = metrics.w,
        screen = self:_getScreen(),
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

    local options = type(opts) == "table" and opts or {}
    if self.active_choice_dialog and not self.active_choice_dialog._closed then
        self.active_choice_dialog:close()
    end
    local left_fmt = info.left_favorited and _("★ 取消收藏左页（第 %d 页）") or _("☆ 收藏左页（第 %d 页）")
    local right_fmt = info.right_favorited and _("★ 取消收藏右页（第 %d 页）") or _("☆ 收藏右页（第 %d 页）")
    local items = {
        { id = "fav_left", value = info.left_page, selected = info.left_favorited == true,
            label = string.format(left_fmt, info.left_page) },
        { id = "fav_right", value = info.right_page, selected = info.right_favorited == true,
            label = string.format(right_fmt, info.right_page) },
    }
    local this, dlg = self, nil
    dlg = ModalSheet.showChoiceDialog({
        title = _("收藏当前双页"),
        choices = items,
        text_scale = self.text_scale,
        ui_manager = options.ui_manager or self.ui_manager,
        screen = options.screen or self:_getScreen(),
        is_remote_enabled = self:_resolveRemoteEnabled(options.is_remote_enabled),
        auto_show = options.auto_show,
        on_select = function(page_num)
            this.active_choice_dialog = nil
            reader:togglePageFavorite(page_num)
        end,
        on_close = function()
            if this.active_choice_dialog == dlg then this.active_choice_dialog = nil end
        end,
    })
    dlg.menu_items = items
    self.active_choice_dialog = dlg
    return dlg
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
        text = string.format(_("第 %s 页"), ReaderChrome.formatPageBadge(slot or cur_page, total_pages)),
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
    local kvs
    if eff.dual_page_mode == "always" or eff.dual_page_mode == "landscape_auto" then
        kvs = { dual_page_mode = "off", split_wide_pages = false }
    elseif eff.split_wide_pages == true then
        kvs = { split_wide_pages = false, dual_page_mode = "landscape_auto" }
    else
        kvs = { dual_page_mode = "off", split_wide_pages = true }
    end
    self:_applySettingsBatch(scope, kvs, true, "layout_mode")
end

function Chrome:_cycleScreenRotation()
    local eff = self:_getEffectiveSettings()
    local scope = self:_getSeriesId() and self._active_scope or "global"
    local cur_rot = eff.screen_rotation
    if cur_rot == nil or cur_rot == "follow" or cur_rot == "portrait_inverted" then
        cur_rot = eff.rotation_mode or cur_rot
    end
    if cur_rot == "follow" then
        cur_rot = "auto"
    elseif cur_rot == "portrait_inverted" then
        cur_rot = "portrait_reversed"
    end
    local next_rot = H.nextOptionValue(ReaderChrome.getScreenRotationOptions(), cur_rot)
    self:_applySettingValue(scope, "screen_rotation", next_rot, true)
end

function Chrome:_toggleAutoCrop()
    local eff = self:_getEffectiveSettings()
    local scope = self:_getSeriesId() and self._active_scope or "global"
    self:_applySettingValue(scope, "auto_crop", eff.auto_crop ~= true, false)
end

function Chrome:_handleZoomHdAction()
    if not self.reader then
        return false
    end
    local zoomed = type(self.reader.isQuadrantZoomActive) == "function" and self.reader:isQuadrantZoomActive()
    if zoomed then
        if type(self.reader.upgradeZoomToRaw) == "function" then
            return self.reader:upgradeZoomToRaw()
        end
        return false
    end
    local entered = false
    if type(self.reader.enterQuadrantZoom) == "function" then
        entered = self.reader:enterQuadrantZoom(1) == true
    end
    if entered then
        local was_visible = self._bars_visible == true
        self:hideBars()
        if was_visible then
            self:_setDirty("ui")
        end
        return true
    end
    self:_setDirty("ui")
    return false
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
    local scr = self:_getScreen()
    local surf = Theme.surface(scr)
    local ink = Theme.ink(scr)

    Theme.paintRect(bb, bx, by, bw, bh, surf)
    Theme.paintBorder(bb, bx, by, bw, bh, Theme.BORDER_THIN, ink)
    Theme.paintText(bb, bx + 1, by + 1, bw - 2, bh - 2, text, pt, {
        fg = ink,
        bg = surf,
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
        screen = options.screen or self:_getScreen(),
        is_remote_enabled = self:_resolveRemoteEnabled(options.is_remote_enabled),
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
        screen = options.screen or self:_getScreen(),
        is_remote_enabled = self:_resolveRemoteEnabled(options.is_remote_enabled),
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
    if self.active_transition_dialog and not self.active_transition_dialog._closed then
        if type(self.active_transition_dialog.close) == "function" then
            self.active_transition_dialog:close()
        end
        self.active_transition_dialog = nil
    end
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
        screen = options.screen or self:_getScreen(),
        is_remote_enabled = self:_resolveRemoteEnabled(options.is_remote_enabled),
        on_close = function()
            if this.active_transition_dialog == dlg then
                this.active_transition_dialog = nil
            end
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
    if self.active_transition_dialog and not self.active_transition_dialog._closed
        and type(self.active_transition_dialog.close) == "function" then
        self.active_transition_dialog:close()
    end
    self.active_transition_dialog = nil
end

-- Never retain plaintext archive password in dialog or chrome state after submit.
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
        screen = options.screen or self:_getScreen(),
        is_remote_enabled = self:_resolveRemoteEnabled(options.is_remote_enabled),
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

-- Auto-dismiss uses scheduleIn/unschedule — NEVER UIManager:debounce.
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
    local scr = self:_getScreen()
    local surf = Theme.surface(scr)
    local ink = Theme.ink(scr)
    for i = 1, #rects do
        local r = rects[i]
        local rx = ox + math.floor(r.x * sw)
        local ry = oy + math.floor(r.y * sh)
        local rw = math.max(4, math.floor(r.w * sw))
        local rh = math.max(4, math.floor(r.h * sh))
        Theme.paintRect(bb, rx, ry, rw, rh, surf)
        Theme.paintBorder(bb, rx, ry, rw, rh, Theme.BORDER_THICK, ink)
        Theme.paintText(bb, rx + 4, ry + 4, math.max(1, rw - 8), math.max(1, rh - 8), H.actionLabel(r.action), pt, {
            fg = ink,
            bg = surf,
            bold = true,
            align = "center",
        })
    end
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
    local scr = self:_getScreen()
    local surf = Theme.surface(scr)
    local ink = Theme.ink(scr)

    Theme.paintRect(bb, ox, bottom_y, sw, bottom_h, surf)
    Theme.paintRect(bb, ox, bottom_y, sw, Theme.BORDER_THICK, ink)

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
    Theme.paintRect(bb, ox, div_y, sw, Theme.BORDER_THIN, ink)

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

-- ============================================================================
-- Slot Loading / Reconnecting / Error Overlay (migrated from stream_reader.lua)
-- ============================================================================

function ReaderChrome.paintSlotStatusOverlay(reader, bb, ox, oy, sw, sh, slot)
    local scale = Theme.clampTextScale(reader.text_scale)
    local pad_x = math.max(14, math.floor(18 * scale + 0.5))
    local pad_y = math.max(12, math.floor(16 * scale + 0.5))
    local state = reader._slot_load_state or "loading"
    local scr = (type(reader._getScreen) == "function") and reader:_getScreen() or reader.screen
    local surf = Theme.surface(scr)
    local ink = Theme.ink(scr)

    if state == "error" then
        local title = _("页面加载失败")
        local summary = reader._slot_error_msg or reader:_sanitizeErrorMessage(reader.last_error)
        local title_pt = Theme.scaleFont(16, scale)
        local msg_pt = Theme.scaleFont(13, scale)
        local btn_pt = Theme.scaleFont(14, scale)
        local title_h = Theme.lineHeight(title_pt, true)
        local msg_h = math.max(Theme.lineHeight(msg_pt, false) * 2, math.floor(38 * scale + 0.5))
        local btn_h = math.max(38, math.floor(42 * scale + 0.5), Theme.lineHeight(btn_pt, true) + 14)

        local box_w = math.min(sw - 32, math.max(260, math.floor(sw * 0.78)))
        local inner_w = math.max(180, box_w - 2 * pad_x)
        local gap_y = math.max(10, math.floor(12 * scale + 0.5))
        local btn_gap = 10
        local stacked = (inner_w < 300)
        local btns_total_h = stacked and (btn_h * 2 + btn_gap) or btn_h
        local box_h = math.min(sh - 32, pad_y + title_h + gap_y + msg_h + gap_y + btns_total_h + pad_y)

        local bx = ox + math.floor((sw - box_w) / 2)
        local by = oy + math.floor((sh - box_h) / 2)
        reader._error_panel_dimen = Theme.newGeom(bx, by, box_w, box_h)

        Theme.paintRect(bb, bx, by, box_w, box_h, surf)
        Theme.paintBorder(bb, bx, by, box_w, box_h, Theme.BORDER_THIN, ink)

        local cy = by + pad_y
        Theme.paintText(bb, bx + pad_x, cy, inner_w, title_h, title, title_pt, {
            fg = ink, bg = surf, bold = true, align = "center",
        })
        cy = cy + title_h + gap_y
        Theme.paintText(bb, bx + pad_x, cy, inner_w, msg_h, summary, msg_pt, {
            fg = ink, bg = surf, bold = false, align = "center",
        })
        cy = cy + msg_h + gap_y

        local retry_btn = Theme.MonoButton:new{
            id = "error_retry_wifi",
            text = _("重连 Wi-Fi 并重试"),
            font_size = 14,
            bold = true,
            selected = (reader._error_panel_focus_idx == 1),
            focused = (reader._error_panel_focus_idx == 1),
            height = btn_h,
            text_scale = scale,
            callback = function()
                reader:retryCurrentSlotWithReconnect()
            end,
        }
        local back_btn = Theme.MonoButton:new{
            id = "error_return_bookshelf",
            text = _("返回书架"),
            font_size = 14,
            bold = false,
            selected = (reader._error_panel_focus_idx == 2),
            focused = (reader._error_panel_focus_idx == 2),
            height = btn_h,
            text_scale = scale,
            callback = function()
                reader:close()
            end,
        }

        if stacked then
            retry_btn.width = inner_w
            retry_btn:_recomputeSize()
            retry_btn:paintTo(bb, bx + pad_x, cy)
            back_btn.width = inner_w
            back_btn:_recomputeSize()
            back_btn:paintTo(bb, bx + pad_x, cy + btn_h + btn_gap)
        else
            local retry_w = math.max(120, math.floor((inner_w - btn_gap) * 0.62))
            local back_w = math.max(80, inner_w - btn_gap - retry_w)
            retry_btn.width = retry_w
            retry_btn:_recomputeSize()
            retry_btn:paintTo(bb, bx + pad_x, cy)
            back_btn.width = back_w
            back_btn:_recomputeSize()
            back_btn:paintTo(bb, bx + pad_x + retry_w + btn_gap, cy)
        end

        reader._error_panel_buttons = { retry = retry_btn, back = back_btn }
        reader._last_paint_layout = {
            kind = "status_error",
            rect = reader._error_panel_dimen,
            message = summary,
            buttons = reader._error_panel_buttons,
            composite_allocated = false,
        }
        return
    end

    reader._error_panel_buttons = nil
    reader._error_panel_dimen = nil

    local msg, kind
    if state == "reconnecting" then
        msg = _("正在重新连接 Wi-Fi…")
        kind = "status_reconnecting"
    else
        kind = "status_loading"
        local total = reader:getTotalPages()
        if slot and total > 0 then
            msg = string.format(_("正在加载第 %s / %d 页…"), tostring(slot.label or slot.progress_page or 1), total)
        else
            msg = _("正在加载页面…")
        end
    end

    local pt = Theme.scaleFont(15, scale)
    local tw, th = Theme.measureText(msg, pt, true)
    local box_w = math.min(sw - 32, math.max(200, (tw or 180) + 2 * pad_x + 4))
    local box_h = math.max(48, (th or Theme.lineHeight(pt, true)) + 2 * pad_y + 2)
    local bx = ox + math.floor((sw - box_w) / 2)
    local by = oy + math.floor((sh - box_h) / 2)

    Theme.paintRect(bb, bx, by, box_w, box_h, surf)
    Theme.paintBorder(bb, bx, by, box_w, box_h, Theme.BORDER_THIN, ink)
    Theme.paintText(bb, bx + pad_x, by + pad_y, math.max(1, box_w - 2 * pad_x), math.max(1, box_h - 2 * pad_y), msg, pt, {
        fg = ink, bg = surf, bold = true, align = "center",
    })
    reader._last_paint_layout = {
        kind = kind,
        text = msg,
        rect = Theme.newGeom(bx, by, box_w, box_h),
        composite_allocated = false,
    }
end

local drawer_kit = DrawerBlocks.build({
    Theme = Theme,
    ModalSheet = ModalSheet,
    options = ReaderChrome,
    gettext = _,
})
drawer_kit.attachToChrome(Chrome)

ReaderChrome.ButtonRowBlock = drawer_kit.ButtonRowBlock
ReaderChrome.SettingOptionBlock = drawer_kit.SettingOptionBlock
ReaderChrome.SettingToggleBlock = drawer_kit.SettingToggleBlock
ReaderChrome.SettingStepperBlock = drawer_kit.SettingStepperBlock
ReaderChrome.Chrome = Chrome

function ReaderChrome.new(a, b)
    local opts = (a == ReaderChrome) and b or a
    return Chrome:new(type(opts) == "table" and opts or {})
end

return ReaderChrome
