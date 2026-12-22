--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Dual-mode 1-bit e-ink modals (UD-01, UD-05, UD-06):
- MonoDialog: centered double-line 2px/4px/1px 0dp box without gray scrim,
  plus showConfirm, showChoiceDialog (auto-paginated), showJumpPageDialog,
  and showTextInputDialog factories.
- MonoBottomSheet: bottom-anchored 2px-top-rule drawer with pinned header blocks,
  zero-scroll automatic block pagination, fixed pager/close footer, and physical
  PgFwd/PgBack page-turn bindings.
--]]--

local Theme = require("ui.theme")

local gettext_mod = Theme.safeRequire("gettext")
local _ = type(gettext_mod) == "function" and gettext_mod or function(s)
    return s
end

local ModalSheet = {}
local H = {}

-- ============================================================================
-- Internal Helpers (UIManager, Focus Layout Aggregation, Key Extraction)
-- ============================================================================

function H.getUIManager(explicit_ui)
    if explicit_ui ~= nil then
        return explicit_ui
    end
    return Theme.safeRequire("ui/uimanager")
end

function H.blockHeight(block)
    if type(block) ~= "table" then
        return 0
    end
    if type(block.height) == "number" then
        return math.max(0, math.floor(block.height))
    end
    if type(block.getSize) == "function" then
        local ok, sz = pcall(block.getSize, block)
        if ok and type(sz) == "table" and type(sz.h) == "number" then
            return math.max(0, math.floor(sz.h))
        end
    end
    if type(block.dimen) == "table" and type(block.dimen.h) == "number" then
        return math.max(0, math.floor(block.dimen.h))
    end
    return 0
end

function H.appendNonEmptyRow(rows, candidates)
    if type(candidates) ~= "table" then
        return
    end
    local clean = {}
    for i = 1, #candidates do
        local item = candidates[i]
        if type(item) == "table" and item.is_focusable == true and item.enabled ~= false then
            clean[#clean + 1] = item
        end
    end
    if #clean > 0 then
        rows[#rows + 1] = clean
    end
end

function H.collectFocusRowsFromWidget(rows, widget)
    if type(widget) ~= "table" then
        return
    end
    if type(widget.getFocusLayout) == "function" then
        local sub = widget:getFocusLayout()
        if type(sub) == "table" then
            for i = 1, #sub do
                H.appendNonEmptyRow(rows, sub[i])
            end
        end
        return
    end
    if type(widget.getFocusRow) == "function" then
        H.appendNonEmptyRow(rows, widget:getFocusRow())
        return
    end
    if widget.is_focusable == true and widget.enabled ~= false then
        rows[#rows + 1] = { widget }
    end
end

function H.normalizeButton(btn_spec, text_scale)
    if type(btn_spec) ~= "table" then
        return nil
    end
    if type(btn_spec.paintTo) == "function" and type(btn_spec.getSize) == "function" then
        return btn_spec
    end
    return Theme.MonoButton:new{
        text = btn_spec.text or "",
        selected = btn_spec.selected == true,
        enabled = btn_spec.enabled ~= false,
        width = btn_spec.width,
        height = btn_spec.height,
        bold = btn_spec.bold == true,
        text_scale = btn_spec.text_scale or text_scale,
        callback = btn_spec.callback,
        hold_callback = btn_spec.hold_callback,
    }
end

function H.normalizeButtonRows(buttons, text_scale)
    local out_rows = {}
    if type(buttons) ~= "table" or #buttons == 0 then
        return out_rows
    end
    local first = buttons[1]
    local is_2d = type(first) == "table"
        and type(first.paintTo) ~= "function"
        and first.text == nil
        and first.callback == nil
    if is_2d then
        for r = 1, #buttons do
            local src_row = buttons[r]
            if type(src_row) == "table" then
                local row = {}
                for c = 1, #src_row do
                    local btn = H.normalizeButton(src_row[c], text_scale)
                    if btn then
                        row[#row + 1] = btn
                    end
                end
                if #row > 0 then
                    out_rows[#out_rows + 1] = row
                end
            end
        end
    else
        local row = {}
        for i = 1, #buttons do
            local btn = H.normalizeButton(buttons[i], text_scale)
            if btn then
                row[#row + 1] = btn
            end
        end
        if #row > 0 then
            out_rows[#out_rows + 1] = row
        end
    end
    return out_rows
end

function H.getKeyGroup(group_name, fallback)
    local keys = {}
    local seen = {}
    local function addKey(k)
        if type(k) == "string" and k ~= "" and not seen[k] then
            seen[k] = true
            keys[#keys + 1] = k
        end
    end
    local Device = Theme.safeRequire("device")
    if type(Device) == "table" and type(Device.input) == "table" and type(Device.input.group) == "table" then
        local grp = Device.input.group[group_name]
        if type(grp) == "table" then
            for i = 1, #grp do
                addKey(grp[i])
            end
        end
    end
    for i = 1, #fallback do
        addKey(fallback[i])
    end
    return keys
end

function H.extractKeyName(key)
    if type(key) == "string" then
        return key
    end
    if type(key) == "table" then
        if type(key.key) == "string" then
            return key.key
        end
        if type(key.name) == "string" then
            return key.name
        end
    end
    return nil
end

function H.matchKeyList(key, key_list)
    if type(key) == "table" and type(key.match) == "function" then
        local ok, matched = pcall(key.match, key, { key_list })
        if ok and matched then
            return true
        end
    end
    local name = H.extractKeyName(key)
    if name then
        for i = 1, #key_list do
            if name == key_list[i] then
                return true
            end
        end
    end
    return false
end

function H.dispatchTapInBlocks(blocks, ges)
    if type(blocks) ~= "table" or type(ges) ~= "table" or type(ges.pos) ~= "table" then
        return false
    end
    for i = 1, #blocks do
        local blk = blocks[i]
        if type(blk) == "table" and Theme.rectContainsPoint(blk.dimen, ges.pos) then
            if type(blk.onTap) == "function" then
                if blk:onTap(ges) then
                    return true
                end
            elseif type(blk.onTapSelect) == "function" then
                if blk:onTapSelect(nil, ges) then
                    return true
                end
            end
        end
    end
    return false
end

function H.dispatchHoldInBlocks(blocks, ges)
    if type(blocks) ~= "table" or type(ges) ~= "table" or type(ges.pos) ~= "table" then
        return false
    end
    for i = 1, #blocks do
        local blk = blocks[i]
        if type(blk) == "table" and Theme.rectContainsPoint(blk.dimen, ges.pos) then
            if type(blk.onHold) == "function" then
                if blk:onHold(ges) then
                    return true
                end
            elseif type(blk.onHoldSelect) == "function" then
                if blk:onHoldSelect(nil, ges) then
                    return true
                end
            end
        end
    end
    return false
end

function H.syncFocusSelection(widget)
    widget.layout = widget:getFocusLayout()
    if type(widget.layout) ~= "table" or #widget.layout == 0 then
        widget.selected = { x = 1, y = 1 }
        return
    end
    local cur_y = (type(widget.selected) == "table" and widget.selected.y) or 1
    local cur_x = (type(widget.selected) == "table" and widget.selected.x) or 1
    if cur_y < 1 or cur_y > #widget.layout then
        cur_y = 1
    end
    local row = widget.layout[cur_y]
    if type(row) ~= "table" or #row == 0 then
        cur_y = 1
        row = widget.layout[1]
    end
    if cur_x < 1 or cur_x > #row then
        cur_x = 1
    end
    widget.selected = { x = cur_x, y = cur_y }
end

function H.maybeShow(widget, opts)
    local ui = H.getUIManager(opts and opts.ui_manager)
    if opts and opts.auto_show == false then
        return
    end
    if type(ui) == "table" and type(ui.show) == "function" then
        widget._shown_on_ui = ui
        ui:show(widget)
    end
end

-- ============================================================================
-- 1. Pure Function: Zero-Scroll Whole-Block Pagination
-- ============================================================================

function ModalSheet.paginateBlocks(blocks, max_body_h, opts)
    if type(blocks) ~= "table" or #blocks == 0 then
        return { {} }
    end
    local limit_h = math.max(1, math.floor(tonumber(max_body_h) or 1))
    local gap = (type(opts) == "table" and tonumber(opts.gap)) or 0
    gap = math.max(0, math.floor(gap))

    local pages = {}
    local current_page = {}
    local current_h = 0

    for i = 1, #blocks do
        local blk = blocks[i]
        local bh = H.blockHeight(blk)
        if #current_page == 0 then
            -- Always place at least one whole block per page (oversized block gets its own page; zero infinite loops).
            current_page[1] = blk
            current_h = bh
        elseif (current_h + gap + bh) <= limit_h then
            current_page[#current_page + 1] = blk
            current_h = current_h + gap + bh
        else
            pages[#pages + 1] = current_page
            current_page = { blk }
            current_h = bh
        end
    end

    if #current_page > 0 then
        pages[#pages + 1] = current_page
    end
    if #pages == 0 then
        pages[1] = {}
    end
    return pages
end

-- ============================================================================
-- 2. MonoDialog (Centered 2px/4px/1px Double-Line 0dp Box, Zero Gray Scrim)
-- ============================================================================

local MonoDialog = Theme.FocusBase:extend{
    title = nil,
    content_widget = nil,
    message = nil,
    buttons = nil,
    width = nil,
    max_height = nil,
    text_scale = 1.0,
    on_close = nil,
    ui_manager = nil,
    screen = nil,
    radius = Theme.RADIUS,
    outer_border = Theme.DIALOG_OUTER_BORDER,
    inner_gap = Theme.DIALOG_GAP,
    inner_border = Theme.DIALOG_INNER_BORDER,
    has_scrim = false,
}

function MonoDialog:init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    self.radius = Theme.RADIUS
    self.outer_border = Theme.DIALOG_OUTER_BORDER
    self.inner_gap = Theme.DIALOG_GAP
    self.inner_border = Theme.DIALOG_INNER_BORDER
    self.has_scrim = false
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self._closed = false
    if (type(self.message) ~= "string" or self.message == "") and type(self.text) == "string" then
        self.message = self.text
    end

    local metrics = Theme.getScreenMetrics(self.screen)
    self._metrics = metrics
    local default_w = math.min(metrics.w - 32, math.max(280, math.floor(metrics.w * 0.84)))
    self.width = math.max(220, math.min(metrics.w - 16, math.floor(tonumber(self.width) or default_w)))
    local default_max_h = math.max(200, math.floor(metrics.h * 0.84))
    self.max_height = math.max(160, math.min(metrics.h - 16, math.floor(tonumber(self.max_height) or default_max_h)))

    self.button_rows = H.normalizeButtonRows(self.buttons, self.text_scale)
    self._frame_inset = self.outer_border + self.inner_gap + self.inner_border
    self._inner_pad = math.floor(14 * self.text_scale + 0.5)

    local back_keys = H.getKeyGroup("Back", { "Back" })
    self._back_keys = back_keys
    if type(self.key_events) ~= "table" then
        self.key_events = {}
    end
    self.key_events.Close = { { back_keys }, event = "Close" }

    self:_recomputeSize()
    H.syncFocusSelection(self)
    Theme.bindTapHoldGestures(self)
end

function MonoDialog:_measureMessageHeight(inner_w)
    if type(self.message) ~= "string" or self.message == "" then
        return 0
    end
    local msg_pt = Theme.scaleFont(15, self.text_scale)
    local line_h = Theme.lineHeight(msg_pt, false)
    local est_w = Theme.measureText(self.message, msg_pt, false)
    local lines = math.max(1, math.ceil(est_w / math.max(1, inner_w)))
    local explicit_newlines = 0
    for _match in self.message:gmatch("\n") do
        explicit_newlines = explicit_newlines + 1
    end
    lines = math.max(lines, explicit_newlines + 1)
    return lines * line_h + 6
end

function MonoDialog:_recomputeSize()
    local inset = self._frame_inset
    local pad = self._inner_pad
    local inner_w = math.max(120, self.width - 2 * (inset + pad))
    local total_h = 2 * inset + 2 * pad

    if type(self.title) == "string" and self.title ~= "" then
        local title_pt = Theme.scaleFont(18, self.text_scale)
        self._title_h = Theme.lineHeight(title_pt, true) + 12
        total_h = total_h + self._title_h + 8
    else
        self._title_h = 0
    end

    self._message_h = self:_measureMessageHeight(inner_w)
    if self._message_h > 0 then
        total_h = total_h + self._message_h + 8
    end

    self._content_h = self.content_widget and H.blockHeight(self.content_widget) or 0
    if self._content_h > 0 then
        total_h = total_h + self._content_h + 10
    end

    local btn_area_h = 0
    local btn_row_gap = 8
    for r = 1, #self.button_rows do
        local row = self.button_rows[r]
        local row_h = 0
        for c = 1, #row do
            row_h = math.max(row_h, row[c]:getSize().h)
        end
        btn_area_h = btn_area_h + row_h
        if r > 1 then
            btn_area_h = btn_area_h + btn_row_gap
        end
    end
    self._btn_area_h = btn_area_h
    if btn_area_h > 0 then
        total_h = total_h + btn_area_h
    end

    local box_h = math.min(self.max_height, math.max(96, total_h))
    self._box_size = Theme.newGeom(0, 0, self.width, box_h)
    local ox = (type(self.dimen) == "table" and tonumber(self.dimen.x)) or 0
    local oy = (type(self.dimen) == "table" and tonumber(self.dimen.y)) or 0
    self.dimen = Theme.newGeom(ox, oy, self._metrics.w, self._metrics.h)
    local bx = ox + math.floor((self._metrics.w - self.width) / 2)
    local by = oy + math.floor((self._metrics.h - box_h) / 2)
    self.box_dimen = Theme.newGeom(bx, by, self.width, box_h)
end

function MonoDialog:getSize()
    return self._box_size:copy()
end

function MonoDialog:getFocusLayout()
    local rows = {}
    if self.content_widget then
        H.collectFocusRowsFromWidget(rows, self.content_widget)
    end
    for r = 1, #self.button_rows do
        H.appendNonEmptyRow(rows, self.button_rows[r])
    end
    return rows
end

function MonoDialog:close()
    if self._closed then
        return true
    end
    self._closed = true
    local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.close) == "function" then
        self._shown_on_ui = nil
        ui:close(self)
    end
    if type(self.on_close) == "function" then
        self.on_close(self)
    end
    return true
end

function MonoDialog:onClose()
    return self:close()
end

function MonoDialog:onBack()
    return self:close()
end

function MonoDialog:onKeyPress(key)
    if H.matchKeyList(key, self._back_keys or { "Back" }) then
        return self:close()
    end
    if type(Theme.FocusBase.onKeyPress) == "function" then
        return Theme.FocusBase.onKeyPress(self, key)
    end
    return false
end

function MonoDialog:onTap(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if self.content_widget and Theme.rectContainsPoint(self.content_widget.dimen, ev.pos) then
        if type(self.content_widget.onTap) == "function" and self.content_widget:onTap(ev) then
            return true
        end
    end
    for r = 1, #self.button_rows do
        local row = self.button_rows[r]
        for c = 1, #row do
            local btn = row[c]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                return btn:onTap(ev)
            end
        end
    end
    if self.dismiss_on_outside_tap ~= false and self.box_dimen
        and not Theme.rectContainsPoint(self.box_dimen, ev.pos) then
        return self:close()
    end
    return true
end

-- INVARIANT(§1.6): KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function MonoDialog:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function MonoDialog:onHold(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if self.content_widget and Theme.rectContainsPoint(self.content_widget.dimen, ev.pos) then
        if type(self.content_widget.onHold) == "function" and self.content_widget:onHold(ev) then
            return true
        end
    end
    for r = 1, #self.button_rows do
        local row = self.button_rows[r]
        for c = 1, #row do
            local btn = row[c]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                if type(btn.onHold) == "function" and btn:onHold(ev) then
                    return true
                end
            end
        end
    end
    return false
end

function MonoDialog:onHoldSelect(arg, ges)
    return self:onHold(Theme.extractGesture(arg, ges))
end

function MonoDialog:paintTo(bb, x, y)
    self:_recomputeSize()
    local ox = math.floor(x or 0)
    local oy = math.floor(y or 0)
    local bw = self._box_size.w
    local bh = self._box_size.h
    local bx = ox + math.floor((self._metrics.w - bw) / 2)
    local by = oy + math.floor((self._metrics.h - bh) / 2)
    self.dimen = Theme.newGeom(ox, oy, self._metrics.w, self._metrics.h)
    self.box_dimen = Theme.newGeom(bx, by, bw, bh)

    -- Pure white 0dp box (NO gray scrim over background) + 2px outer -> 4px white gap -> 1px inner border.
    Theme.paintRect(bb, bx, by, bw, bh, Theme.WHITE)
    Theme.paintBorder(bb, bx, by, bw, bh, self.outer_border, Theme.BLACK)
    local inner_off = self.outer_border + self.inner_gap
    Theme.paintBorder(
        bb,
        bx + inner_off,
        by + inner_off,
        math.max(1, bw - 2 * inner_off),
        math.max(1, bh - 2 * inner_off),
        self.inner_border,
        Theme.BLACK
    )

    local content_x = bx + self._frame_inset + self._inner_pad
    local cur_y = by + self._frame_inset + self._inner_pad
    local inner_w = math.max(1, bw - 2 * (self._frame_inset + self._inner_pad))

    if self._title_h > 0 then
        local title_pt = Theme.scaleFont(18, self.text_scale)
        Theme.paintText(bb, content_x, cur_y, inner_w, self._title_h - 4, self.title, title_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "left",
        })
        Theme.paintRect(bb, content_x, cur_y + self._title_h - 1, inner_w, Theme.BORDER_THIN, Theme.BLACK)
        cur_y = cur_y + self._title_h + 8
    end

    if self._message_h > 0 then
        local msg_pt = Theme.scaleFont(15, self.text_scale)
        Theme.paintText(bb, content_x, cur_y, inner_w, self._message_h, self.message, msg_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = false,
            align = "left",
            multiline = true,
        })
        cur_y = cur_y + self._message_h + 8
    end

    if self.content_widget and type(self.content_widget.paintTo) == "function" then
        self.content_widget:paintTo(bb, content_x, cur_y)
        cur_y = cur_y + H.blockHeight(self.content_widget) + 10
    end

    -- Bottom-aligned button rows inside inner dialog frame
    local btn_y = by + bh - self._frame_inset - self._inner_pad - self._btn_area_h
    if btn_y < cur_y then
        btn_y = cur_y
    end
    local btn_gap = 8
    for r = 1, #self.button_rows do
        local row = self.button_rows[r]
        local col_count = #row
        local cell_w = math.max(40, math.floor((inner_w - (col_count - 1) * btn_gap) / col_count))
        local row_h = 0
        for c = 1, col_count do
            row_h = math.max(row_h, row[c]:getSize().h)
        end
        for c = 1, col_count do
            local btn = row[c]
            btn.width = cell_w
            btn.height = row_h
            btn:_recomputeSize()
            local cx = content_x + (c - 1) * (cell_w + btn_gap)
            btn:paintTo(bb, cx, btn_y)
        end
        btn_y = btn_y + row_h + btn_gap
    end
end

function MonoDialog:free()
    if self.content_widget then
        Theme.safeFree(self.content_widget)
    end
end

function MonoDialog:onCloseWidget()
    self:free()
end

ModalSheet.MonoDialog = MonoDialog

-- ============================================================================
-- 3. MonoDialog Factories (Confirm, Auto-Paginated Choice, JumpPage, TextInput)
-- ============================================================================

function ModalSheet.showConfirm(opts)
    local options = type(opts) == "table" and opts or {}
    local text_scale = Theme.clampTextScale(options.text_scale)
    local dialog

    local cancel_btn = Theme.MonoButton:new{
        text = options.cancel_text or _("取消"),
        selected = false,
        text_scale = text_scale,
        callback = function()
            dialog:close()
            if type(options.on_cancel) == "function" then
                options.on_cancel(dialog)
            end
        end,
    }
    local confirm_btn = Theme.MonoButton:new{
        text = options.confirm_text or _("确认"),
        selected = true,
        text_scale = text_scale,
        callback = function()
            dialog:close()
            if type(options.on_confirm) == "function" then
                options.on_confirm(dialog)
            end
        end,
    }

    dialog = MonoDialog:new{
        title = options.title or _("确认操作"),
        message = options.message or "",
        buttons = { { cancel_btn, confirm_btn } },
        width = options.width,
        max_height = options.max_height,
        text_scale = text_scale,
        on_close = options.on_close,
        ui_manager = options.ui_manager,
        screen = options.screen,
    }
    dialog.cancel_button = cancel_btn
    dialog.confirm_button = confirm_btn

    H.maybeShow(dialog, options)
    return dialog
end

-- Auto-paginated zero-scroll single-choice dialog
local ChoiceListBody = Theme.BaseWidget:extend{
    width = 360,
    page_blocks = nil,
    gap = 6,
    is_focusable = false,
}

function ChoiceListBody:init()
    self.page_blocks = self.page_blocks or {}
    self:_recomputeSize()
end

function ChoiceListBody:_recomputeSize()
    local h = 0
    for i = 1, #self.page_blocks do
        h = h + H.blockHeight(self.page_blocks[i])
        if i > 1 then
            h = h + self.gap
        end
    end
    self._size = Theme.newGeom(0, 0, self.width, math.max(1, h))
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function ChoiceListBody:getSize()
    return self._size:copy()
end

function ChoiceListBody:setBlocks(blocks)
    self.page_blocks = blocks or {}
    self:_recomputeSize()
end

function ChoiceListBody:getFocusLayout()
    local rows = {}
    for i = 1, #self.page_blocks do
        H.collectFocusRowsFromWidget(rows, self.page_blocks[i])
    end
    return rows
end

function ChoiceListBody:onTap(ges, maybe_ges)
    return H.dispatchTapInBlocks(self.page_blocks, Theme.extractGesture(ges, maybe_ges))
end

function ChoiceListBody:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function ChoiceListBody:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local cur_y = ry
    for i = 1, #self.page_blocks do
        local blk = self.page_blocks[i]
        blk.width = self.width
        if type(blk._recomputeSize) == "function" then
            blk:_recomputeSize()
        end
        blk:paintTo(bb, rx, cur_y)
        cur_y = cur_y + H.blockHeight(blk) + self.gap
    end
    self.dimen = Theme.newGeom(rx, ry, self.width, math.max(1, cur_y - ry))
end

function ModalSheet.showChoiceDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local text_scale = Theme.clampTextScale(options.text_scale)
    local metrics = Theme.getScreenMetrics(options.screen)
    local dialog_w = math.max(240, math.min(metrics.w - 16, math.floor(tonumber(options.width) or (metrics.w * 0.84))))
    local max_h = math.max(220, math.min(metrics.h - 16, math.floor(tonumber(options.max_height) or (metrics.h * 0.80))))
    local inner_w = math.max(160, dialog_w - 2 * (Theme.DIALOG_OUTER_BORDER + Theme.DIALOG_GAP + Theme.DIALOG_INNER_BORDER + 14))

    local dialog
    local choices = type(options.choices) == "table" and options.choices
        or (type(options.items) == "table" and options.items or {})
    local selected_val = options.selected_value
    if selected_val == nil then
        selected_val = options.selected
    end
    if selected_val == nil then
        selected_val = options.selected_key
    end
    local choice_buttons = {}
    local choice_h = math.max(
        38,
        math.floor(42 * text_scale + 0.5),
        Theme.lineHeight(Theme.scaleFont(16, text_scale), false) + 18
    )

    for i = 1, #choices do
        local entry = choices[i]
        local label = type(entry) == "table" and (entry.label or entry.text or tostring(entry.value or "")) or tostring(entry)
        local value = type(entry) == "table" and (entry.value ~= nil and entry.value or entry) or entry
        local is_sel = (type(entry) == "table" and entry.selected == true)
            or (selected_val ~= nil and value == selected_val)
        local is_enabled = not (type(entry) == "table" and entry.enabled == false)
        local idx = i
        choice_buttons[i] = Theme.MonoButton:new{
            text = label,
            selected = is_sel,
            enabled = is_enabled,
            width = inner_w,
            height = choice_h,
            text_scale = text_scale,
            callback = function()
                dialog:close()
                if type(options.on_select) == "function" then
                    options.on_select(value, idx, entry)
                end
            end,
        }
    end

    local chrome_h = math.floor(175 * text_scale + 0.5)
    local body_budget = math.max(choice_h, max_h - chrome_h)
    local pages = ModalSheet.paginateBlocks(choice_buttons, body_budget, { gap = 6 })
    local body = ChoiceListBody:new{
        width = inner_w,
        page_blocks = pages[1],
        gap = 6,
    }

    local prev_btn = Theme.MonoButton:new{
        text = _("上一页"),
        text_scale = text_scale,
        enabled = false,
        callback = function()
            dialog:prevPage()
        end,
    }
    local page_info_btn = Theme.MonoButton:new{
        text = "",
        text_scale = text_scale,
        enabled = true,
        bold = true,
    }
    local next_btn = Theme.MonoButton:new{
        text = _("下一页"),
        text_scale = text_scale,
        enabled = #pages > 1,
        callback = function()
            dialog:nextPage()
        end,
    }
    local cancel_btn = Theme.MonoButton:new{
        text = options.cancel_text or _("取消"),
        text_scale = text_scale,
        callback = function()
            dialog:close()
            if type(options.on_cancel) == "function" then
                options.on_cancel(dialog)
            end
        end,
    }

    local button_rows
    if #pages > 1 then
        button_rows = {
            { prev_btn, page_info_btn, next_btn },
            { cancel_btn },
        }
    else
        button_rows = {
            { cancel_btn },
        }
    end

    dialog = MonoDialog:new{
        title = options.title or _("请选择"),
        content_widget = body,
        buttons = button_rows,
        width = dialog_w,
        max_height = max_h,
        text_scale = text_scale,
        on_close = options.on_close,
        ui_manager = options.ui_manager,
        screen = options.screen,
    }

    dialog._choice_pages = pages
    dialog._choice_page = 1
    dialog._choice_body = body
    dialog.prev_button = prev_btn
    dialog.page_info_button = page_info_btn
    dialog.next_button = next_btn
    dialog.cancel_button = cancel_btn
    dialog._pg_fwd_keys = H.getKeyGroup("PgFwd", { "RPgFwd", "LPgFwd", "PgFwd" })
    dialog._pg_back_keys = H.getKeyGroup("PgBack", { "RPgBack", "LPgBack", "PgBack" })
    dialog.key_events.ChoiceNextPage = { { dialog._pg_fwd_keys }, event = "ChoiceNextPage" }
    dialog.key_events.ChoicePrevPage = { { dialog._pg_back_keys }, event = "ChoicePrevPage" }

    function dialog:getPage()
        return self._choice_page
    end

    function dialog:getPageCount()
        return #self._choice_pages
    end

    function dialog:getCurrentPageChoices()
        return self._choice_pages[self._choice_page] or {}
    end

    function dialog:setPage(p)
        local tp = #self._choice_pages
        local target = math.max(1, math.min(tp, math.floor(tonumber(p) or 1)))
        self._choice_page = target
        self._choice_body:setBlocks(self._choice_pages[target])
        self.prev_button:setEnabled(target > 1)
        self.next_button:setEnabled(target < tp)
        self.page_info_button:setText(string.format("%s %d / %d %s", _("第"), target, tp, _("页")))
        self:_recomputeSize()
        H.syncFocusSelection(self)
        local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
        if type(ui) == "table" and type(ui.setDirty) == "function" and self._shown_on_ui then
            ui:setDirty(self, "ui")
        end
        return target
    end

    function dialog:nextPage()
        if self._choice_page < #self._choice_pages then
            self:setPage(self._choice_page + 1)
            return true
        end
        return false
    end

    function dialog:prevPage()
        if self._choice_page > 1 then
            self:setPage(self._choice_page - 1)
            return true
        end
        return false
    end

    function dialog:onChoiceNextPage()
        self:nextPage()
        return true
    end

    function dialog:onChoicePrevPage()
        self:prevPage()
        return true
    end

    dialog.onPgFwd = dialog.onChoiceNextPage
    dialog.onPgBack = dialog.onChoicePrevPage

    local base_keypress = dialog.onKeyPress
    function dialog:onKeyPress(key)
        if H.matchKeyList(key, self._pg_fwd_keys) then
            self:nextPage()
            return true
        end
        if H.matchKeyList(key, self._pg_back_keys) then
            self:prevPage()
            return true
        end
        return base_keypress(self, key)
    end

    dialog:setPage(1)
    H.maybeShow(dialog, options)
    return dialog
end

-- Discrete 1-bit numeric/quick-step jump-page dialog
local JumpPageBody = Theme.BaseWidget:extend{
    width = 360,
    text_scale = 1.0,
    total_pages = 1,
    input_str = "1",
    error_message = nil,
    rows = nil,
    is_focusable = false,
}

function JumpPageBody:init()
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.rows = self.rows or {}
    self:_recomputeSize()
end

function JumpPageBody:_recomputeSize()
    local disp_h = math.max(36, math.floor(40 * self.text_scale + 0.5))
    local err_h = (type(self.error_message) == "string" and self.error_message ~= "") and 24 or 0
    local h = disp_h + err_h + 10
    for r = 1, #self.rows do
        local row_h = 0
        for c = 1, #self.rows[r] do
            row_h = math.max(row_h, self.rows[r][c]:getSize().h)
        end
        h = h + row_h + 6
    end
    self._disp_h = disp_h
    self._err_h = err_h
    self._size = Theme.newGeom(0, 0, self.width, h)
    if not self.dimen then
        self.dimen = self._size:copy()
    else
        self.dimen.w = self._size.w
        self.dimen.h = self._size.h
    end
end

function JumpPageBody:getSize()
    return self._size:copy()
end

function JumpPageBody:getFocusLayout()
    local out = {}
    for r = 1, #self.rows do
        H.appendNonEmptyRow(out, self.rows[r])
    end
    return out
end

function JumpPageBody:onTap(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    for r = 1, #self.rows do
        for c = 1, #self.rows[r] do
            local btn = self.rows[r][c]
            if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
                return btn:onTap(ev)
            end
        end
    end
    return false
end

function JumpPageBody:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function JumpPageBody:paintTo(bb, x, y)
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)
    local cur_y = ry

    -- Numeric readout box
    Theme.paintRect(bb, rx, cur_y, self.width, self._disp_h, Theme.WHITE)
    Theme.paintBorder(bb, rx, cur_y, self.width, self._disp_h, Theme.BORDER_THICK, Theme.BLACK)
    local label = string.format("%s / %d", (self.input_str ~= "" and self.input_str or "-"), self.total_pages)
    Theme.paintText(bb, rx + 6, cur_y, self.width - 12, self._disp_h, label, Theme.scaleFont(18, self.text_scale), {
        fg = Theme.BLACK,
        bg = Theme.WHITE,
        bold = true,
        align = "center",
    })
    cur_y = cur_y + self._disp_h + 4

    if self._err_h > 0 then
        Theme.paintText(bb, rx, cur_y, self.width, self._err_h, self.error_message, Theme.scaleFont(13, self.text_scale), {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "center",
        })
        cur_y = cur_y + self._err_h + 4
    else
        cur_y = cur_y + 4
    end

    local gap = 6
    for r = 1, #self.rows do
        local row = self.rows[r]
        local n = #row
        local cell_w = math.max(32, math.floor((self.width - (n - 1) * gap) / n))
        local row_h = 0
        for c = 1, n do
            row_h = math.max(row_h, row[c]:getSize().h)
        end
        for c = 1, n do
            local btn = row[c]
            btn.width = cell_w
            btn.height = row_h
            btn:_recomputeSize()
            btn:paintTo(bb, rx + (c - 1) * (cell_w + gap), cur_y)
        end
        cur_y = cur_y + row_h + gap
    end
    self.dimen = Theme.newGeom(rx, ry, self.width, math.max(1, cur_y - ry))
end

function ModalSheet.showJumpPageDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local text_scale = Theme.clampTextScale(options.text_scale)
    local total_pages = math.max(1, math.floor(tonumber(options.total_pages) or 1))
    local current_page = math.max(1, math.min(total_pages, math.floor(tonumber(options.current_page or options.page) or 1)))
    local metrics = Theme.getScreenMetrics(options.screen)
    local dialog_w = math.max(260, math.min(metrics.w - 16, math.floor(tonumber(options.width) or math.min(480, metrics.w * 0.84))))
    local inner_w = math.max(180, dialog_w - 2 * (Theme.DIALOG_OUTER_BORDER + Theme.DIALOG_GAP + Theme.DIALOG_INNER_BORDER + 14))

    local dialog
    local body

    local function makeKey(label, cb)
        return Theme.MonoButton:new{
            text = label,
            text_scale = text_scale,
            callback = cb,
        }
    end

    local keypad_rows = {
        {
            makeKey("-10", function() dialog:stepBy(-10) end),
            makeKey("-1", function() dialog:stepBy(-1) end),
            makeKey("+1", function() dialog:stepBy(1) end),
            makeKey("+10", function() dialog:stepBy(10) end),
        },
        {
            makeKey("1", function() dialog:appendDigit("1") end),
            makeKey("2", function() dialog:appendDigit("2") end),
            makeKey("3", function() dialog:appendDigit("3") end),
            makeKey("4", function() dialog:appendDigit("4") end),
            makeKey("5", function() dialog:appendDigit("5") end),
        },
        {
            makeKey("6", function() dialog:appendDigit("6") end),
            makeKey("7", function() dialog:appendDigit("7") end),
            makeKey("8", function() dialog:appendDigit("8") end),
            makeKey("9", function() dialog:appendDigit("9") end),
            makeKey("0", function() dialog:appendDigit("0") end),
        },
        {
            makeKey(_("首页"), function() dialog:setInput("1") end),
            makeKey(_("退格"), function() dialog:backspace() end),
            makeKey(_("清空"), function() dialog:clearInput() end),
            makeKey(_("末页"), function() dialog:setInput(tostring(total_pages)) end),
        },
    }

    body = JumpPageBody:new{
        width = inner_w,
        text_scale = text_scale,
        total_pages = total_pages,
        input_str = tostring(current_page),
        rows = keypad_rows,
    }

    local cancel_btn = Theme.MonoButton:new{
        text = options.cancel_text or _("取消"),
        selected = false,
        text_scale = text_scale,
        callback = function()
            dialog:close()
            if type(options.on_cancel) == "function" then
                options.on_cancel(dialog)
            end
        end,
    }
    local confirm_btn = Theme.MonoButton:new{
        text = options.confirm_text or _("跳转"),
        selected = true,
        text_scale = text_scale,
        callback = function()
            dialog:confirm()
        end,
    }

    dialog = MonoDialog:new{
        title = options.title or _("跳转页码"),
        content_widget = body,
        buttons = { { cancel_btn, confirm_btn } },
        width = dialog_w,
        max_height = options.max_height,
        text_scale = text_scale,
        on_close = options.on_close,
        ui_manager = options.ui_manager,
        screen = options.screen,
    }
    dialog.total_pages = total_pages
    dialog.current_page = current_page
    dialog.cancel_button = cancel_btn
    dialog.confirm_button = confirm_btn
    dialog.error_message = nil
    dialog._fresh_input = true

    local function markJumpDirty()
        local ui = dialog._shown_on_ui or H.getUIManager(dialog.ui_manager)
        if type(ui) == "table" and type(ui.setDirty) == "function" and dialog._shown_on_ui then
            ui:setDirty(dialog, "ui")
        end
    end

    function dialog:getInputText()
        return body.input_str
    end

    function dialog:setInput(val)
        self._fresh_input = false
        body.input_str = tostring(val or "")
        body.error_message = nil
        self.error_message = nil
        body:_recomputeSize()
        markJumpDirty()
    end

    function dialog:appendDigit(d)
        local ch = tostring(d or "")
        if not ch:match("^%d$") then
            return
        end
        if self._fresh_input then
            body.input_str = ch
            self._fresh_input = false
        elseif #body.input_str < 7 then
            body.input_str = body.input_str .. ch
        end
        body.error_message = nil
        self.error_message = nil
        body:_recomputeSize()
        markJumpDirty()
    end

    function dialog:backspace()
        self._fresh_input = false
        if #body.input_str > 0 then
            body.input_str = body.input_str:sub(1, #body.input_str - 1)
        end
        body.error_message = nil
        self.error_message = nil
        body:_recomputeSize()
        markJumpDirty()
    end

    function dialog:clearInput()
        self._fresh_input = false
        body.input_str = ""
        body.error_message = nil
        self.error_message = nil
        body:_recomputeSize()
        markJumpDirty()
    end

    function dialog:stepBy(delta)
        self._fresh_input = false
        local cur = tonumber(body.input_str) or self.current_page
        local next_val = math.max(1, math.min(self.total_pages, math.floor(cur) + math.floor(tonumber(delta) or 0)))
        body.input_str = tostring(next_val)
        body.error_message = nil
        self.error_message = nil
        body:_recomputeSize()
        markJumpDirty()
        return next_val
    end

    function dialog:validatePage(raw)
        local str = raw ~= nil and tostring(raw) or body.input_str
        if not str:match("^%s*%d+%s*$") then
            return false, string.format("%s 1 ~ %d", _("请输入有效页码"), self.total_pages)
        end
        local n = tonumber(str)
        if not n or math.floor(n) ~= n or n < 1 or n > self.total_pages then
            return false, string.format("%s 1 ~ %d", _("页码超出范围"), self.total_pages)
        end
        return true, n
    end

    function dialog:confirm()
        local ok, res = self:validatePage(body.input_str)
        if not ok then
            self.error_message = res
            body.error_message = res
            body:_recomputeSize()
            self:_recomputeSize()
            markJumpDirty()
            return false, res
        end
        self.error_message = nil
        body.error_message = nil
        self:close()
        local confirm_cb = options.on_confirm or options.on_jump
        if type(confirm_cb) == "function" then
            confirm_cb(res, self)
        end
        return true, res
    end

    H.maybeShow(dialog, options)
    return dialog
end

function ModalSheet.showTextInputDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local ui = H.getUIManager(options.ui_manager)
    local initial_input = options.input
    if initial_input == nil then
        initial_input = options.value
    end
    if initial_input == nil then
        initial_input = options.text
    end
    local input_hint = options.input_hint or options.hint
    local text_type = options.text_type or (options.is_password and "password" or nil)
    local confirm_text = options.confirm_text or options.ok_text or _("确定")
    local InputDialog = options.input_dialog_class
    if InputDialog == nil and options.prefer_native ~= false then
        InputDialog = Theme.safeRequire("ui/widget/inputdialog")
    end

    if type(InputDialog) == "table" and type(InputDialog.new) == "function" then
        local native_dlg
        local closed = false
        local function closeNative()
            if closed then
                return
            end
            closed = true
            if type(ui) == "table" and type(ui.close) == "function" then
                ui:close(native_dlg)
            end
            if type(options.on_close) == "function" then
                options.on_close(native_dlg)
            end
        end

        native_dlg = InputDialog:new{
            title = options.title or _("输入"),
            input = tostring(initial_input or ""),
            input_hint = input_hint,
            description = options.description,
            text_type = text_type,
            input_type = options.input_type,
            buttons = {
                {
                    {
                        text = options.cancel_text or _("取消"),
                        id = "close",
                        callback = function()
                            closeNative()
                            if type(options.on_cancel) == "function" then
                                options.on_cancel(native_dlg)
                            end
                        end,
                    },
                    {
                        text = confirm_text,
                        is_enter_default = true,
                        callback = function()
                            local txt = type(native_dlg.getInputText) == "function"
                                and native_dlg:getInputText() or tostring(initial_input or "")
                            closeNative()
                            if type(options.on_confirm) == "function" then
                                options.on_confirm(txt, native_dlg)
                            end
                        end,
                    },
                },
            },
        }
        native_dlg.is_native_input_dialog = true
        function native_dlg:submit(override_text)
            local txt = override_text ~= nil and tostring(override_text)
                or (type(self.getInputText) == "function" and self:getInputText() or "")
            closeNative()
            if type(options.on_confirm) == "function" then
                options.on_confirm(txt, self)
            end
            return txt
        end
        function native_dlg:cancel()
            closeNative()
            if type(options.on_cancel) == "function" then
                options.on_cancel(self)
            end
        end

        if options.auto_show ~= false and type(ui) == "table" and type(ui.show) == "function" then
            ui:show(native_dlg)
            if type(native_dlg.onShowKeyboard) == "function" then
                pcall(native_dlg.onShowKeyboard, native_dlg)
            end
        end
        return native_dlg
    end

    -- Offline / 1-bit fallback wrapper dialog
    local text_scale = Theme.clampTextScale(options.text_scale)
    local current_text = tostring(initial_input or "")
    local dialog

    local cancel_btn = Theme.MonoButton:new{
        text = options.cancel_text or _("取消"),
        selected = false,
        text_scale = text_scale,
        callback = function()
            dialog:cancel()
        end,
    }
    local confirm_btn = Theme.MonoButton:new{
        text = confirm_text,
        selected = true,
        text_scale = text_scale,
        callback = function()
            dialog:submit()
        end,
    }

    dialog = MonoDialog:new{
        title = options.title or _("输入"),
        message = options.description or input_hint or current_text,
        buttons = { { cancel_btn, confirm_btn } },
        width = options.width,
        max_height = options.max_height,
        text_scale = text_scale,
        on_close = options.on_close,
        ui_manager = options.ui_manager,
        screen = options.screen,
    }
    dialog.is_native_input_dialog = false
    dialog.cancel_button = cancel_btn
    dialog.confirm_button = confirm_btn

    function dialog:getInputText()
        return current_text
    end

    function dialog:setText(str)
        current_text = tostring(str or "")
    end

    function dialog:submit(override_text)
        if override_text ~= nil then
            current_text = tostring(override_text)
        end
        self:close()
        if type(options.on_confirm) == "function" then
            options.on_confirm(current_text, self)
        end
        return current_text
    end

    function dialog:cancel()
        self:close()
        if type(options.on_cancel) == "function" then
            options.on_cancel(self)
        end
    end

    H.maybeShow(dialog, options)
    return dialog
end

-- ============================================================================
-- 4. MonoBottomSheet (Bottom 2px-Top-Rule Drawer, Pinned Header, Zero-Scroll Paged)
-- ============================================================================

local MonoBottomSheet = Theme.FocusBase:extend{
    title = nil,
    pinned_blocks = nil,
    blocks = nil,
    width = nil,
    max_height = nil,
    fixed_height = true,
    text_scale = 1.0,
    page = 1,
    block_gap = 6,
    on_close = nil,
    ui_manager = nil,
    screen = nil,
    radius = Theme.RADIUS,
    top_border = Theme.BORDER_THICK,
    has_scrim = false,
}

function MonoBottomSheet:init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    self.radius = Theme.RADIUS
    self.top_border = Theme.BORDER_THICK
    self.has_scrim = false
    if self.fixed_height == nil then
        self.fixed_height = true
    end
    self.text_scale = Theme.clampTextScale(self.text_scale)
    self.block_gap = math.max(0, math.floor(tonumber(self.block_gap) or 6))
    self._closed = false
    self._initializing = true

    local metrics = Theme.getScreenMetrics(self.screen)
    self._metrics = metrics
    self.width = math.max(240, math.min(metrics.w, math.floor(tonumber(self.width) or metrics.w)))
    local default_max_h = math.max(220, math.floor(metrics.h * 0.72))
    self.max_height = math.max(180, math.min(metrics.h, math.floor(tonumber(self.max_height) or default_max_h)))
    self._pad_x = math.floor(14 * self.text_scale + 0.5)
    self._pad_y = math.floor(10 * self.text_scale + 0.5)

    self.pinned_blocks = type(self.pinned_blocks) == "table" and self.pinned_blocks or {}
    self.blocks = type(self.blocks) == "table" and self.blocks or {}

    local this = self
    self.prev_button = Theme.MonoButton:new{
        text = _("上一页"),
        text_scale = self.text_scale,
        enabled = false,
        callback = function()
            this:prevPage()
        end,
    }
    self.page_label_button = Theme.MonoButton:new{
        text = "",
        text_scale = self.text_scale,
        enabled = true,
        bold = true,
    }
    self.next_button = Theme.MonoButton:new{
        text = _("下一页"),
        text_scale = self.text_scale,
        enabled = false,
        callback = function()
            this:nextPage()
        end,
    }
    self.close_button = Theme.MonoButton:new{
        text = _("关闭"),
        text_scale = self.text_scale,
        selected = true,
        callback = function()
            this:close()
        end,
    }

    -- Bind physical page-turn keys (PgFwd / PgBack) and Back key.
    self._pg_fwd_keys = H.getKeyGroup("PgFwd", { "RPgFwd", "LPgFwd", "PgFwd" })
    self._pg_back_keys = H.getKeyGroup("PgBack", { "RPgBack", "LPgBack", "PgBack" })
    self._back_keys = H.getKeyGroup("Back", { "Back" })
    if type(self.key_events) ~= "table" then
        self.key_events = {}
    end
    self.key_events.SheetNextPage = { { self._pg_fwd_keys }, event = "SheetNextPage" }
    self.key_events.SheetPrevPage = { { self._pg_back_keys }, event = "SheetPrevPage" }
    self.key_events.Close = { { self._back_keys }, event = "Close" }

    self:_repaginate(false)
    self:setPage(self.page or 1)
    self._initializing = false
    Theme.bindTapHoldGestures(self)
end

function MonoBottomSheet:onShow()
    self._shown_on_ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    return true
end

function MonoBottomSheet:_requestRepaint(full_region)
    if self._initializing or self._closed then
        return false
    end
    local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    if type(ui) == "table" and type(ui.setDirty) == "function" then
        ui:setDirty(full_region and "all" or self, "ui")
        return true
    end
    return false
end

function MonoBottomSheet:_computeChromeHeights()
    local title_h = 0
    if type(self.title) == "string" and self.title ~= "" then
        local title_pt = Theme.scaleFont(18, self.text_scale)
        title_h = Theme.lineHeight(title_pt, true) + 16
    end

    local pinned_h = 0
    for i = 1, #self.pinned_blocks do
        pinned_h = pinned_h + H.blockHeight(self.pinned_blocks[i])
        if i > 1 then
            pinned_h = pinned_h + self.block_gap
        end
    end
    if pinned_h > 0 then
        pinned_h = pinned_h + self.block_gap
    end

    local footer_btn_h = math.max(
        self.prev_button:getSize().h,
        self.page_label_button:getSize().h,
        self.next_button:getSize().h,
        self.close_button:getSize().h
    )
    local footer_h = footer_btn_h + 14 + Theme.BORDER_THIN

    self._title_h = title_h
    self._pinned_h = pinned_h
    self._footer_h = footer_h
    self._footer_btn_h = footer_btn_h

    local chrome = self.top_border + self._pad_y + title_h + pinned_h + footer_h + self._pad_y
    return math.max(1, self.max_height - chrome)
end

function MonoBottomSheet:_repaginate(reset_page)
    local max_body_h = self:_computeChromeHeights()
    self._max_body_h = max_body_h
    self.pages = ModalSheet.paginateBlocks(self.blocks, max_body_h, { gap = self.block_gap })
    if reset_page then
        self.page = 1
    else
        self.page = math.max(1, math.min(#self.pages, math.floor(tonumber(self.page) or 1)))
    end
    self:_syncFooterAndSize()
end

function MonoBottomSheet:_syncFooterAndSize()
    local prev_h = self._sheet_size and self._sheet_size.h or nil
    local tp = #self.pages
    local p = math.max(1, math.min(tp, self.page or 1))
    self.page = p

    self.prev_button:setEnabled(p > 1)
    self.next_button:setEnabled(p < tp)
    self.page_label_button:setText(string.format("%s %d / %d %s", _("第"), p, tp, _("页")))

    local cur_blocks = self.pages[p] or {}
    local body_h = 0
    for i = 1, #cur_blocks do
        body_h = body_h + H.blockHeight(cur_blocks[i])
        if i > 1 then
            body_h = body_h + self.block_gap
        end
    end

    local total_h = self.top_border + self._pad_y + self._title_h + self._pinned_h
        + body_h + self._pad_y + self._footer_h
    local sheet_h
    if self.fixed_height ~= false then
        -- Lock outer height across pages/tabs so top rule & footer never jump and blank area paints solid white.
        sheet_h = math.min(self._metrics.h, math.max(self._footer_h + 40, self.max_height))
    else
        sheet_h = math.min(self.max_height, math.max(self._footer_h + 40, total_h))
    end

    self._sheet_size = Theme.newGeom(0, 0, self.width, sheet_h)
    self.dimen = Theme.newGeom(0, 0, self._metrics.w, self._metrics.h)
    local sx = math.floor((self._metrics.w - self.width) / 2)
    local sy = self._metrics.h - sheet_h
    self.sheet_dimen = Theme.newGeom(sx, sy, self.width, sheet_h)

    H.syncFocusSelection(self)
    return (prev_h ~= nil and sheet_h < prev_h)
end

function MonoBottomSheet:getSize()
    return self._sheet_size:copy()
end

function MonoBottomSheet:getPage()
    return self.page
end

function MonoBottomSheet:getPageCount()
    return #self.pages
end

function MonoBottomSheet:getCurrentPageBlocks()
    return self.pages[self.page] or {}
end

function MonoBottomSheet:getRenderedBlocks()
    return {
        pinned = self.pinned_blocks,
        body = self:getCurrentPageBlocks(),
        footer = { self.prev_button, self.page_label_button, self.next_button, self.close_button },
    }
end

function MonoBottomSheet:setPage(p)
    local tp = self:getPageCount()
    local target = math.max(1, math.min(tp, math.floor(tonumber(p) or 1)))
    self.page = target
    local shrank = self:_syncFooterAndSize()
    self:_requestRepaint(shrank)
    return target
end

function MonoBottomSheet:nextPage()
    if self.page < self:getPageCount() then
        self:setPage(self.page + 1)
        return true
    end
    return false
end

function MonoBottomSheet:prevPage()
    if self.page > 1 then
        self:setPage(self.page - 1)
        return true
    end
    return false
end

function MonoBottomSheet:setBlocks(blocks, reset_page)
    local prev_h = self._sheet_size and self._sheet_size.h or nil
    self.blocks = type(blocks) == "table" and blocks or {}
    self:_repaginate(reset_page ~= false)
    local cur_h = self._sheet_size and self._sheet_size.h or nil
    self:_requestRepaint(prev_h ~= nil and cur_h ~= nil and cur_h < prev_h)
    return self:getPageCount()
end

function MonoBottomSheet:setPinnedBlocks(pinned_blocks)
    local prev_h = self._sheet_size and self._sheet_size.h or nil
    self.pinned_blocks = type(pinned_blocks) == "table" and pinned_blocks or {}
    self:_repaginate(false)
    local cur_h = self._sheet_size and self._sheet_size.h or nil
    self:_requestRepaint(prev_h ~= nil and cur_h ~= nil and cur_h < prev_h)
    return self:getPageCount()
end

-- Guaranteed FocusManager compatibility: ZERO empty rows across pinned, paged body, and footer.
function MonoBottomSheet:getFocusLayout()
    local rows = {}
    for i = 1, #self.pinned_blocks do
        H.collectFocusRowsFromWidget(rows, self.pinned_blocks[i])
    end
    local page_blocks = self:getCurrentPageBlocks()
    for i = 1, #page_blocks do
        H.collectFocusRowsFromWidget(rows, page_blocks[i])
    end
    H.appendNonEmptyRow(rows, {
        self.prev_button,
        self.page_label_button,
        self.next_button,
        self.close_button,
    })
    return rows
end

function MonoBottomSheet:close()
    if self._closed then
        return true
    end
    self._closed = true
    local ui = self._shown_on_ui or H.getUIManager(self.ui_manager)
    if type(ui) == "table" then
        if type(ui.close) == "function" then
            self._shown_on_ui = nil
            ui:close(self)
        end
        if type(ui.setDirty) == "function" then
            ui:setDirty("all", "ui")
        end
    end
    if type(self.on_close) == "function" then
        self.on_close(self)
    end
    return true
end

function MonoBottomSheet:onClose()
    return self:close()
end

function MonoBottomSheet:onBack()
    return self:close()
end

function MonoBottomSheet:onSheetNextPage()
    self:nextPage()
    return true
end

function MonoBottomSheet:onSheetPrevPage()
    self:prevPage()
    return true
end

MonoBottomSheet.onPgFwd = MonoBottomSheet.onSheetNextPage
MonoBottomSheet.onRPgFwd = MonoBottomSheet.onSheetNextPage
MonoBottomSheet.onLPgFwd = MonoBottomSheet.onSheetNextPage
MonoBottomSheet.onPgBack = MonoBottomSheet.onSheetPrevPage
MonoBottomSheet.onRPgBack = MonoBottomSheet.onSheetPrevPage
MonoBottomSheet.onLPgBack = MonoBottomSheet.onSheetPrevPage

function MonoBottomSheet:onKeyPress(key)
    if H.matchKeyList(key, self._pg_fwd_keys) then
        self:nextPage()
        return true
    end
    if H.matchKeyList(key, self._pg_back_keys) then
        self:prevPage()
        return true
    end
    if H.matchKeyList(key, self._back_keys) then
        return self:close()
    end
    if type(Theme.FocusBase.onKeyPress) == "function" then
        return Theme.FocusBase.onKeyPress(self, key)
    end
    return false
end

function MonoBottomSheet:onTap(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if H.dispatchTapInBlocks(self.pinned_blocks, ev) then
        return true
    end
    if H.dispatchTapInBlocks(self:getCurrentPageBlocks(), ev) then
        return true
    end
    local footer = { self.prev_button, self.page_label_button, self.next_button, self.close_button }
    for i = 1, #footer do
        local btn = footer[i]
        if btn and btn.enabled ~= false and Theme.rectContainsPoint(btn.dimen, ev.pos) then
            return btn:onTap(ev)
        end
    end
    if self.dismiss_on_outside_tap ~= false and self.sheet_dimen
        and not Theme.rectContainsPoint(self.sheet_dimen, ev.pos) then
        return self:close()
    end
    return true
end

-- INVARIANT(§1.6): KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
function MonoBottomSheet:onTapSelect(arg, ges)
    return self:onTap(Theme.extractGesture(arg, ges))
end

function MonoBottomSheet:onHold(ges, maybe_ges)
    local ev = Theme.extractGesture(ges, maybe_ges)
    if type(ev) ~= "table" or type(ev.pos) ~= "table" then
        return false
    end
    if H.dispatchHoldInBlocks(self.pinned_blocks, ev) then
        return true
    end
    if H.dispatchHoldInBlocks(self:getCurrentPageBlocks(), ev) then
        return true
    end
    return false
end

function MonoBottomSheet:onHoldSelect(arg, ges)
    return self:onHold(Theme.extractGesture(arg, ges))
end

function MonoBottomSheet:paintTo(bb, x, y)
    self:_syncFooterAndSize()
    local ox = math.floor(x or 0)
    local oy = math.floor(y or 0)
    local sw = self._sheet_size.w
    local sh = self._sheet_size.h
    local sx = ox + math.floor((self._metrics.w - sw) / 2)
    local sy = oy + (self._metrics.h - sh)
    self.dimen = Theme.newGeom(ox, oy, self._metrics.w, self._metrics.h)
    self.sheet_dimen = Theme.newGeom(sx, sy, sw, sh)

    -- Pure white 0dp drawer anchored at screen bottom with 2px solid black top border (no scrim).
    Theme.paintRect(bb, sx, sy, sw, sh, Theme.WHITE)
    Theme.paintRect(bb, sx, sy, sw, self.top_border, Theme.BLACK)

    local inner_x = sx + self._pad_x
    local inner_w = math.max(1, sw - 2 * self._pad_x)
    local cur_y = sy + self.top_border + self._pad_y

    if self._title_h > 0 then
        local title_pt = Theme.scaleFont(18, self.text_scale)
        Theme.paintText(bb, inner_x, cur_y, inner_w, self._title_h - 8, self.title, title_pt, {
            fg = Theme.BLACK,
            bg = Theme.WHITE,
            bold = true,
            align = "left",
        })
        Theme.paintRect(bb, inner_x, cur_y + self._title_h - 5, inner_w, Theme.BORDER_THIN, Theme.BLACK)
        cur_y = cur_y + self._title_h
    end

    -- Always paint pinned_blocks at the top of every page.
    for i = 1, #self.pinned_blocks do
        local blk = self.pinned_blocks[i]
        if type(blk.paintTo) == "function" then
            blk:paintTo(bb, inner_x, cur_y)
        end
        cur_y = cur_y + H.blockHeight(blk) + self.block_gap
    end

    -- Paint current page blocks in the middle body.
    local page_blocks = self:getCurrentPageBlocks()
    local footer_y = sy + sh - self._footer_h
    for i = 1, #page_blocks do
        local blk = page_blocks[i]
        local bh = H.blockHeight(blk)
        if type(blk.paintTo) == "function" then
            blk:paintTo(bb, inner_x, cur_y)
        end
        cur_y = cur_y + bh + self.block_gap
    end

    -- Fixed bottom footer: 1px top divider + [上一页] [第 X / Y 页] [下一页] [关闭]
    Theme.paintRect(bb, sx, footer_y, sw, Theme.BORDER_THIN, Theme.BLACK)
    local gap = 6
    local btn_y = footer_y + Theme.BORDER_THIN + math.floor((self._footer_h - Theme.BORDER_THIN - self._footer_btn_h) / 2)
    local close_w = math.max(58, math.floor(inner_w * 0.20))
    local nav_w = math.max(58, math.floor(inner_w * 0.22))
    local info_w = math.max(64, inner_w - 2 * nav_w - close_w - 3 * gap)

    local buttons = {
        { btn = self.prev_button, w = nav_w },
        { btn = self.page_label_button, w = info_w },
        { btn = self.next_button, w = nav_w },
        { btn = self.close_button, w = close_w },
    }
    local bx = inner_x
    for i = 1, #buttons do
        local spec = buttons[i]
        spec.btn.width = spec.w
        spec.btn.height = self._footer_btn_h
        spec.btn:_recomputeSize()
        spec.btn:paintTo(bb, bx, btn_y)
        bx = bx + spec.w + gap
    end
end

function MonoBottomSheet:free()
    for i = 1, #self.pinned_blocks do
        Theme.safeFree(self.pinned_blocks[i])
    end
    for i = 1, #self.blocks do
        Theme.safeFree(self.blocks[i])
    end
end

function MonoBottomSheet:onCloseWidget()
    self:free()
end

ModalSheet.MonoBottomSheet = MonoBottomSheet

return ModalSheet
