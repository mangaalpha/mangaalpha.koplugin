--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

MonoBottomSheet: bottom-anchored 2px-top-rule 0dp e-ink drawer with pinned
header blocks, zero-scroll automatic block pagination, fixed_height lock,
immediate repaint on setBlocks/setPinnedBlocks, physical PgFwd/PgBack keys,
and full-screen dirty wipe on close or height shrink (UD-01, UD-05, UD-06).
--]]--

-- INVARIANT(§1.1, §1.6)

local RemoteControl = require("remote_control")

local BottomSheet = {}

local function dispatchHoldInBlocks(Theme, blocks, ges)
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

function BottomSheet.build(Theme, H, modal_sheet, gettext_fn)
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

    local paginateBlocks = type(modal_sheet) == "function" and modal_sheet
        or function(blocks, max_body_h, opts)
            return modal_sheet.paginateBlocks(blocks, max_body_h, opts)
        end

    local MonoBottomSheet = Theme.FocusBase:extend{
        title = nil,
        pinned_blocks = nil,
        blocks = nil,
        width = nil,
        max_height = nil,
        fixed_height = true,
        subtle_dividers = false,
        text_scale = 1.0,
        page = 1,
        block_gap = 6,
        on_close = nil,
        ui_manager = nil,
        screen = nil,
        remote_control_enabled = nil,
        is_remote_enabled = nil,
        remote_enabled = nil,
        config = nil,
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
        local btn_radius = (self.subtle_dividers == true) and (Theme.SUBTLE_RADIUS or 4) or nil
        local btn_border_tok = (self.subtle_dividers == true) and "border_subtle" or nil
        self.prev_button = Theme.MonoButton:new{
            text = tr("上一页"),
            text_scale = self.text_scale,
            enabled = false,
            corner_radius = btn_radius,
            border_token = btn_border_tok,
            screen = self.screen,
            callback = function()
                this:prevPage()
            end,
        }
        self.page_label_button = Theme.MonoButton:new{
            text = "",
            text_scale = self.text_scale,
            enabled = true,
            bold = true,
            corner_radius = btn_radius,
            border_token = btn_border_tok,
            screen = self.screen,
        }
        self.next_button = Theme.MonoButton:new{
            text = tr("下一页"),
            text_scale = self.text_scale,
            enabled = false,
            corner_radius = btn_radius,
            border_token = btn_border_tok,
            screen = self.screen,
            callback = function()
                this:nextPage()
            end,
        }
        self.close_button = Theme.MonoButton:new{
            text = tr("关闭"),
            text_scale = self.text_scale,
            selected = true,
            corner_radius = btn_radius,
            screen = self.screen,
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

        -- Bind external remote control: flip drawer pages when enabled & multi-page;
        -- swallow unconditionally on single-page/disabled/closed to block passthrough.
        local function canSheetRemoteTurn(sheet)
            return (not sheet._closed) and H.isRemoteEnabled(sheet) and sheet:getPageCount() > 1
        end
        RemoteControl.bindView(self, {
            allow_rotation = false,
            block_passthrough = function(sheet)
                return not canSheetRemoteTurn(sheet)
            end,
            is_enabled = function(sheet)
                return canSheetRemoteTurn(sheet)
            end,
            on_next = function(sheet)
                sheet:nextPage()
            end,
            on_prev = function(sheet)
                sheet:prevPage()
            end,
            ui_manager = self.ui_manager,
            screen = self.screen,
        })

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
        self.pages = paginateBlocks(self.blocks, max_body_h, { gap = self.block_gap })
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

        self.prev_button:setText(tr("上一页"))
        self.prev_button:setEnabled(p > 1)
        self.next_button:setText(tr("下一页"))
        self.next_button:setEnabled(p < tp)
        self.close_button:setText(tr("关闭"))
        self.page_label_button:setText(string.format(tr("第 %d / %d 页"), p, tp))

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

    -- KOReader onTapSelect/onHoldSelect receive (_arg, ges) two-arg signature.
    function MonoBottomSheet:onTapSelect(arg, ges)
        return self:onTap(Theme.extractGesture(arg, ges))
    end

    function MonoBottomSheet:onHold(ges, maybe_ges)
        local ev = Theme.extractGesture(ges, maybe_ges)
        if type(ev) ~= "table" or type(ev.pos) ~= "table" then
            return false
        end
        if dispatchHoldInBlocks(Theme, self.pinned_blocks, ev) then
            return true
        end
        if dispatchHoldInBlocks(Theme, self:getCurrentPageBlocks(), ev) then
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
        local scr = self.screen
        local surface = Theme.surface(scr)
        local ink = Theme.ink(scr)
        local div_col = ink
        if self.subtle_dividers == true and type(Theme.resolvePaletteTokens) == "function" then
            local tokens = Theme.resolvePaletteTokens(scr)
            if tokens and type(tokens.divider) ~= "nil" then
                div_col = tokens.divider
            end
        end
        self.dimen = Theme.newGeom(ox, oy, self._metrics.w, self._metrics.h)
        self.sheet_dimen = Theme.newGeom(sx, sy, sw, sh)

        -- Pure 1-bit / 16-level drawer anchored at screen bottom with 2px solid top border (no scrim).
        Theme.paintRect(bb, sx, sy, sw, sh, surface)
        Theme.paintRect(bb, sx, sy, sw, self.top_border, ink)

        local inner_x = sx + self._pad_x
        local inner_w = math.max(1, sw - 2 * self._pad_x)
        local cur_y = sy + self.top_border + self._pad_y

        if self._title_h > 0 then
            local title_pt = Theme.scaleFont(18, self.text_scale)
            Theme.paintText(bb, inner_x, cur_y, inner_w, self._title_h - 8, self.title, title_pt, {
                fg = ink,
                bg = surface,
                bold = true,
                align = "left",
            })
            Theme.paintRect(bb, inner_x, cur_y + self._title_h - 5, inner_w, Theme.BORDER_THIN, div_col)
            cur_y = cur_y + self._title_h
        end

        -- Always paint pinned_blocks at the top of every page.
        for i = 1, #self.pinned_blocks do
            local blk = self.pinned_blocks[i]
            if type(blk.paintTo) == "function" then
                H.paintChildWithScreen(blk, bb, inner_x, cur_y, scr)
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
                H.paintChildWithScreen(blk, bb, inner_x, cur_y, scr)
            end
            cur_y = cur_y + bh + self.block_gap
        end

        -- Fixed bottom footer: 1px top divider + [上一页] [第 X / Y 页] [下一页] [关闭]
        Theme.paintRect(bb, sx, footer_y, sw, Theme.BORDER_THIN, div_col)
        local gap = 6
        local btn_y = footer_y + Theme.BORDER_THIN
            + math.floor((self._footer_h - Theme.BORDER_THIN - self._footer_btn_h) / 2)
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
            spec.btn.screen = scr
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

    return MonoBottomSheet
end

return BottomSheet
