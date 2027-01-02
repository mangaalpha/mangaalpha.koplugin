--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Offline download presets & cache manager UI (`ui/offline_ui.lua`, UD-05):
- `OfflineUI.showBatchDownloadDialog`: 3.2A 4-option ChoiceDialog preset picker
  (`下载整部` / `下载全部未读` / `下载后续 5 话` / `自选分卷下载...`).
- `OfflineUI.showCustomVolumeSelector`: zero-scroll paginated multi-select dialog
  with `[✓]` toggle rows and `[开始下载]` CTA.
- `OfflineUI.openOfflineManager`: paginated offline cache & queue manager displaying
  total volume count/size, queue pause/resume/cancel controls, one-tap clear-read
  cache, and per-volume direct read or delete actions.
--]]--

-- INVARIANT(§1.1, §1.4, §1.6)

local Theme = require("ui.theme")
local ModalSheet = require("ui.modal_sheet")
local OfflineStore = require("offline.offline_store")
local OfflineDownloader = require("offline.offline_downloader")
local I18n = require("ui.i18n")

local _ = I18n.t
local OfflineUI = {}

-- ============================================================================
-- Pure Formatting & Layout Helpers
-- ============================================================================

function OfflineUI.formatBytes(bytes)
    local n = math.max(0, tonumber(bytes) or 0)
    if n >= 1073741824 then return string.format("%.2f GB", n / 1073741824) end
    if n >= 1048576 then return string.format("%.1f MB", n / 1048576) end
    if n >= 1024 then return string.format("%.1f KB", n / 1024) end
    return string.format("%d B", math.floor(n))
end

local function resolveUIManager(explicit_ui)
    if explicit_ui ~= nil then return explicit_ui or nil end
    return Theme.safeRequire("ui/uimanager")
end

local function markFullCleanDirty(ui_mgr)
    if type(ui_mgr) == "table" and type(ui_mgr.setDirty) == "function" then
        pcall(ui_mgr.setDirty, ui_mgr, "all", "ui")
    end
end

local function extractBookId(book)
    if type(book) ~= "table" then return "" end
    local raw = book.id or book.book_id or (type(book.raw) == "table" and (book.raw.id or book.raw.book_id))
    return raw ~= nil and tostring(raw) or ""
end

local function extractBookTitle(book, fallback_id)
    if type(book) ~= "table" then return tostring(fallback_id or "") end
    local meta = type(book.metadata) == "table" and book.metadata or nil
    local t = (meta and meta.title) or book.title or book.name
    return (type(t) == "string" and t ~= "") and t or tostring(fallback_id or "")
end

local function buildPresetChoices()
    return {
        { id = "all", value = "all", key = "all", label = _("下载整部"), text = _("下载整部") },
        { id = "unread", value = "unread", key = "unread", label = _("下载全部未读"), text = _("下载全部未读") },
        { id = "next_5", value = "next_5", key = "next_5", label = _("下载后续 5 话"), text = _("下载后续 5 话") },
        { id = "custom", value = "custom", key = "custom", label = _("自选分卷下载..."), text = _("自选分卷下载...") },
    }
end

local function computeDialogGeometry(theme, metrics, text_scale, width_override)
    local sw, sh = metrics.w or 1072, metrics.h or 1448
    local dlg_w = math.max(260, math.min(sw - 16, math.floor(tonumber(width_override) or math.floor(sw * 0.88))))
    local pad = math.floor(14 * text_scale + 0.5)
    local inset = (theme.DIALOG_OUTER_BORDER or 2) + (theme.DIALOG_GAP or 4) + (theme.DIALOG_INNER_BORDER or 1)
    local inner_w = math.max(180, dlg_w - 2 * (inset + pad))
    local row_h = math.max(44, math.floor(48 * text_scale + 0.5))
    local max_body_h = math.max(180, math.floor(sh * 0.56))
    local per_page = math.max(2, math.floor((max_body_h + 6) / (row_h + 6)))
    return dlg_w, inner_w, row_h, per_page
end

local function makeButton(theme, text, text_scale, screen, cb, extra)
    local spec = { text = text, text_scale = text_scale, screen = screen, callback = cb }
    if type(extra) == "table" then
        for k, v in pairs(extra) do spec[k] = v end
    end
    return theme.MonoButton:new(spec)
end

-- ============================================================================
-- Zero-Scroll Paginated List Body Widget
-- ============================================================================

local PagedListBody = Theme.BaseWidget:extend{
    width = 400, gap = 6, blocks = nil, screen = nil, is_focusable = false,
}

function PagedListBody:init()
    self.blocks = self.blocks or {}
    self:_recomputeSize()
end

function PagedListBody:_recomputeSize()
    local h = 0
    for i = 1, #self.blocks do
        local blk, bh = self.blocks[i], 44
        if type(blk) == "table" and type(blk.getSize) == "function" then
            local ok, sz = pcall(blk.getSize, blk)
            if ok and type(sz) == "table" and tonumber(sz.h) then bh = math.max(1, math.floor(sz.h)) end
        end
        h = h + bh + (i > 1 and self.gap or 0)
    end
    self._size = Theme.newGeom(0, 0, self.width, math.max(1, h))
end

function PagedListBody:getSize()
    return self._size:copy()
end

function PagedListBody:getFocusLayout()
    local rows = {}
    for i = 1, #self.blocks do
        local blk = self.blocks[i]
        if type(blk) == "table" and blk.is_focusable == true and blk.enabled ~= false then
            rows[#rows + 1] = { blk }
        end
    end
    return rows
end

function PagedListBody:onTap(ges)
    if type(ges) ~= "table" or type(ges.pos) ~= "table" then return false end
    for i = 1, #self.blocks do
        local blk = self.blocks[i]
        if type(blk) == "table" and Theme.rectContainsPoint(blk.dimen, ges.pos) then
            if type(blk.onTap) == "function" and blk:onTap(ges) then return true end
            if type(blk.callback) == "function" and blk.enabled ~= false then blk.callback(); return true end
        end
    end
    return false
end

function PagedListBody:paintTo(bb, x, y)
    local rx, ry = math.floor(tonumber(x) or 0), math.floor(tonumber(y) or 0)
    local cur_y = ry
    for i = 1, #self.blocks do
        local blk = self.blocks[i]
        if type(blk) == "table" then
            blk.width = self.width
            if type(blk._recomputeSize) == "function" then blk:_recomputeSize() end
            local sz = type(blk.getSize) == "function" and blk:getSize() or nil
            local bh = math.max(1, math.floor(tonumber(sz and sz.h) or 44))
            if type(blk.paintTo) == "function" then blk:paintTo(bb, rx, cur_y) end
            cur_y = cur_y + bh + self.gap
        end
    end
    self.dimen = Theme.newGeom(rx, ry, self.width, math.max(1, cur_y - ry))
end

-- ============================================================================
-- 1. 3.2A Custom Multi-Select Volume Picker
-- ============================================================================

function OfflineUI.showCustomVolumeSelector(opts)
    local options = type(opts) == "table" and opts or {}
    local theme, modal = options.theme or Theme, options.modal_sheet or ModalSheet
    local store, downloader = options.offline_store or OfflineStore, options.downloader
    local scope_key, storage_opts = options.scope_key, options.storage_opts
    local books, series = type(options.books) == "table" and options.books or {}, options.series
    local ui_mgr = resolveUIManager(options.ui_manager)
    local ts = theme.clampTextScale(options.text_scale)
    local dlg_w, inner_w, row_h, per_page = computeDialogGeometry(theme, theme.getScreenMetrics(options.screen), ts, options.width)

    local selected = {}
    if type(options.initial_selected) == "table" then
        for k, v in pairs(options.initial_selected) do
            if type(k) == "string" and v == true then selected[k] = true
            elseif type(k) == "number" and v ~= nil then selected[tostring(v)] = true end
        end
    end

    local current_page, total_pages = 1, math.max(1, math.ceil(#books / per_page))
    local dialog = nil
    local body = PagedListBody:new{ width = inner_w, blocks = {}, screen = options.screen }

    local function isBookOffline(bid)
        if type(scope_key) ~= "string" or scope_key == "" or type(store.isBookComplete) ~= "function" then return false end
        local ok_c, done = pcall(store.isBookComplete, scope_key, bid, storage_opts)
        return ok_c and done == true
    end

    local function countSelected()
        local n = 0
        for _k, v in pairs(selected) do if v == true then n = n + 1 end end
        return n
    end

    local function rebuildPage()
        local blocks = {}
        local s_idx = (current_page - 1) * per_page + 1
        for i = s_idx, math.min(#books, s_idx + per_page - 1) do
            local book = books[i]
            local bid = extractBookId(book)
            local already = isBookOffline(bid)
            local is_sel = (not already) and (selected[bid] == true)
            local prefix = already and ("[" .. _("已离线") .. "] ") or (is_sel and "[✓] " or "[ ] ")
            blocks[#blocks + 1] = makeButton(theme, prefix .. extractBookTitle(book, bid), ts, options.screen, function()
                if not already and bid ~= "" then
                    selected[bid] = (selected[bid] ~= true) and true or nil
                    rebuildPage()
                    if dialog then dialog:_recomputeSize(); markFullCleanDirty(ui_mgr) end
                end
            end, { width = inner_w, height = row_h, align = "left", selected = is_sel, enabled = not already })
        end
        body.blocks = blocks
        body:_recomputeSize()
        if dialog then
            local cnt = countSelected()
            if dialog.confirm_button then
                dialog.confirm_button.text = cnt > 0 and string.format("%s (%d)", _("开始下载"), cnt) or _("开始下载")
                dialog.confirm_button.enabled = cnt > 0
            end
            if dialog.prev_button then dialog.prev_button.enabled = current_page > 1 end
            if dialog.next_button then dialog.next_button.enabled = current_page < total_pages end
            dialog.message = string.format(_("第 %d/%d 页 · 已选 %d 卷"), current_page, total_pages, cnt)
        end
    end

    local cancel_btn = makeButton(theme, _("取消"), ts, options.screen, function()
        if dialog then dialog:close() end
        markFullCleanDirty(ui_mgr)
        if type(options.on_cancel) == "function" then options.on_cancel() end
    end)
    local confirm_btn = makeButton(theme, _("开始下载"), ts, options.screen, function()
        if dialog then dialog:confirm() end
    end, { selected = true, bold = true })

    local btn_rows, prev_btn, next_btn = {}, nil, nil
    if total_pages > 1 then
        prev_btn = makeButton(theme, _("上一页"), ts, options.screen, function() if dialog then dialog:prevPage() end end)
        next_btn = makeButton(theme, _("下一页"), ts, options.screen, function() if dialog then dialog:nextPage() end end)
        btn_rows[#btn_rows + 1] = { prev_btn, next_btn }
    end
    btn_rows[#btn_rows + 1] = { cancel_btn, confirm_btn }

    dialog = modal.MonoDialog:new{
        title = options.title or _("自选分卷下载"), message = "", content_widget = body,
        buttons = btn_rows, width = dlg_w, text_scale = ts, screen = options.screen, ui_manager = ui_mgr,
        on_close = function()
            markFullCleanDirty(ui_mgr)
            if type(options.on_close) == "function" then options.on_close() end
        end,
    }
    dialog.confirm_button, dialog.cancel_button = confirm_btn, cancel_btn
    dialog.prev_button, dialog.next_button, dialog._body = prev_btn, next_btn, body

    function dialog:toggleBook(book_id)
        local bid = tostring(book_id or "")
        if bid == "" or isBookOffline(bid) then return false end
        selected[bid] = (selected[bid] ~= true) and true or nil
        rebuildPage(); self:_recomputeSize(); markFullCleanDirty(ui_mgr)
        return selected[bid] == true
    end

    function dialog:getSelectedIds()
        local out = {}
        for i = 1, #books do
            local bid = extractBookId(books[i])
            if selected[bid] == true then out[#out + 1] = bid end
        end
        return out
    end

    function dialog:nextPage()
        if current_page < total_pages then
            current_page = current_page + 1
            rebuildPage(); self:_recomputeSize(); markFullCleanDirty(ui_mgr)
        end
        return current_page
    end

    function dialog:prevPage()
        if current_page > 1 then
            current_page = current_page - 1
            rebuildPage(); self:_recomputeSize(); markFullCleanDirty(ui_mgr)
        end
        return current_page
    end

    function dialog:confirm()
        local ids = self:getSelectedIds()
        self:close(); markFullCleanDirty(ui_mgr)
        local queued = {}
        if #ids > 0 then
            if type(downloader) == "table" and type(downloader.enqueueBatch) == "function" then
                queued = downloader:enqueueBatch(books, series, "custom", { selected_ids = selected })
            else
                queued = OfflineDownloader.selectBooksForPreset(books, "custom", {
                    offline_store = store, scope_key = scope_key, storage_opts = storage_opts, selected_ids = selected,
                })
            end
        end
        if type(options.on_enqueued) == "function" then options.on_enqueued(queued, "custom") end
        return queued
    end

    rebuildPage()
    dialog:_recomputeSize()
    if options.auto_show ~= false and type(ui_mgr) == "table" and type(ui_mgr.show) == "function" then
        dialog._shown_on_ui = ui_mgr
        ui_mgr:show(dialog)
    end
    return dialog
end

-- ============================================================================
-- 2. 3.2A Batch Download Preset Dialog
-- ============================================================================

function OfflineUI.showBatchDownloadDialog(opts)
    local options = type(opts) == "table" and opts or {}
    local modal, store, downloader = options.modal_sheet or ModalSheet, options.offline_store or OfflineStore, options.downloader
    local books, series = type(options.books) == "table" and options.books or {}, options.series
    local choices = buildPresetChoices()

    local function dispatchPreset(preset)
        if preset == "custom" then return OfflineUI.showCustomVolumeSelector(options) end
        local queued
        if type(downloader) == "table" and type(downloader.enqueueBatch) == "function" then
            queued = downloader:enqueueBatch(books, series, preset, {
                current_book_id = options.current_book_id, current_index = options.current_index,
            })
        else
            queued = OfflineDownloader.selectBooksForPreset(books, preset, {
                offline_store = store, scope_key = options.scope_key, storage_opts = options.storage_opts,
                current_book_id = options.current_book_id, current_index = options.current_index,
            })
        end
        if type(options.on_enqueued) == "function" then options.on_enqueued(queued, preset) end
        return queued
    end

    local dlg = modal.showChoiceDialog({
        title = options.title or _("离线下载预设"), choices = choices, items = choices,
        text_scale = options.text_scale, screen = options.screen, ui_manager = options.ui_manager,
        auto_show = options.auto_show, is_remote_enabled = options.is_remote_enabled,
        on_select = function(choice)
            local preset = type(choice) == "table" and (choice.value or choice.key or choice.id) or choice
            if type(preset) == "string" and preset ~= "" then dispatchPreset(preset) end
        end,
        on_cancel = options.on_cancel,
    })
    if type(dlg) == "table" then
        dlg.preset_choices = choices
        dlg.selectPreset = function(_self, preset) return dispatchPreset(preset) end
    end
    return dlg
end

-- ============================================================================
-- 3. Paginated Offline Cache & Download Queue Manager
-- ============================================================================

function OfflineUI.openOfflineManager(opts)
    local options = type(opts) == "table" and opts or {}
    local theme, modal = options.theme or Theme, options.modal_sheet or ModalSheet
    local store, downloader = options.offline_store or OfflineStore, options.downloader
    local scope_key, storage_opts = options.scope_key, options.storage_opts
    local ui_mgr = resolveUIManager(options.ui_manager)
    local ts = theme.clampTextScale(options.text_scale)
    local dlg_w, inner_w, row_h, per_page = computeDialogGeometry(theme, theme.getScreenMetrics(options.screen), ts, options.width)

    local current_page, cached_books, total_pages, dialog = 1, {}, 1, nil
    local body = PagedListBody:new{ width = inner_w, blocks = {}, screen = options.screen }

    local function formatSummaryMessage()
        local stats = (type(scope_key) == "string" and scope_key ~= "")
            and store.getStorageStats(scope_key, storage_opts)
            or { book_count = 0, total_bytes = 0, read_count = 0 }
        local line1 = string.format(_("已离线 %d 卷 · 共 %s（已读 %d 卷）"),
            stats.book_count or 0, OfflineUI.formatBytes(stats.total_bytes or 0), stats.read_count or 0)
        if type(downloader) == "table" and type(downloader.getStatus) == "function" then
            local st = downloader:getStatus()
            if st.state == "downloading" then
                return line1 .. "\n" .. string.format(_("下载中：%s（%d/%d · 队列 %d）"),
                    tostring(st.active_title or st.active_book_id or ""),
                    st.active_page or 0, st.active_total_pages or 0, st.queued_count or 0)
            elseif st.state == "paused" then
                return line1 .. "\n" .. string.format(_("下载队列已暂停（剩余 %d 卷）"),
                    (st.queued_count or 0) + (st.active_book_id and 1 or 0))
            end
        end
        return line1
    end

    local function openVolumeActions(m)
        local choices = {
            { id = "read", value = "read", label = _("立即阅读") },
            { id = "delete", value = "delete", label = _("删除离线缓存") },
        }
        return modal.showChoiceDialog({
            title = m.title or m.book_id or "", choices = choices, items = choices,
            text_scale = ts, screen = options.screen, ui_manager = ui_mgr,
            on_select = function(choice)
                local act = type(choice) == "table" and (choice.value or choice.id) or choice
                if act == "read" and dialog then dialog:openBook(m.book_id)
                elseif act == "delete" and dialog then dialog:deleteBook(m.book_id) end
            end,
        })
    end

    local function rebuildManager()
        cached_books = (type(scope_key) == "string" and scope_key ~= "")
            and store.listOfflineBooks(scope_key, storage_opts) or {}
        total_pages = math.max(1, math.ceil(#cached_books / per_page))
        if current_page > total_pages then current_page = total_pages end

        local blocks = {}
        if #cached_books == 0 then
            blocks[1] = makeButton(theme, _("暂无已离线漫画"), ts, options.screen, nil, {
                width = inner_w, height = row_h, enabled = false,
            })
        else
            local s_idx = (current_page - 1) * per_page + 1
            for i = s_idx, math.min(#cached_books, s_idx + per_page - 1) do
                local m = cached_books[i]
                local tag = (type(m.progress) == "table" and m.progress.completed == true) and _("已读") or _("未读")
                local label = string.format("%s [%s%s · %s]", tostring(m.title or m.book_id),
                    m.is_epub and "EPUB · " or "", tag, OfflineUI.formatBytes(m.bytes_size or 0))
                blocks[#blocks + 1] = makeButton(theme, label, ts, options.screen, function()
                    openVolumeActions(m)
                end, { width = inner_w, height = row_h, align = "left" })
            end
        end
        body.blocks = blocks
        body:_recomputeSize()

        if dialog then
            dialog.message = formatSummaryMessage()
            if type(downloader) == "table" and type(downloader.getStatus) == "function" then
                local st = downloader:getStatus()
                local active_q = (st.state == "downloading" or st.state == "paused")
                if dialog.pause_button then
                    dialog.pause_button.text = (st.state == "paused") and _("继续队列") or _("暂停队列")
                    dialog.pause_button.enabled = active_q
                end
                if dialog.cancel_queue_button then dialog.cancel_queue_button.enabled = active_q end
            end
            if dialog.prev_button then dialog.prev_button.enabled = current_page > 1 end
            if dialog.next_button then dialog.next_button.enabled = current_page < total_pages end
            dialog:_recomputeSize()
        end
    end

    local btn_rows, pause_btn, cancel_q_btn = {}, nil, nil
    if type(downloader) == "table" then
        pause_btn = makeButton(theme, _("暂停队列"), ts, options.screen, function() if dialog then dialog:togglePause() end end)
        cancel_q_btn = makeButton(theme, _("取消队列"), ts, options.screen, function() if dialog then dialog:cancelQueue() end end)
        btn_rows[#btn_rows + 1] = { pause_btn, cancel_q_btn }
    end
    local prev_btn = makeButton(theme, _("上一页"), ts, options.screen, function() if dialog then dialog:prevPage() end end)
    local next_btn = makeButton(theme, _("下一页"), ts, options.screen, function() if dialog then dialog:nextPage() end end)
    local clear_read_btn = makeButton(theme, _("清理已读离线缓存"), ts, options.screen, function() if dialog then dialog:clearRead() end end)
    local close_btn = makeButton(theme, _("关闭"), ts, options.screen, function()
        if dialog then dialog:close() end
        markFullCleanDirty(ui_mgr)
    end, { selected = true })
    btn_rows[#btn_rows + 1] = { prev_btn, next_btn }
    btn_rows[#btn_rows + 1] = { clear_read_btn, close_btn }

    dialog = modal.MonoDialog:new{
        title = options.title or _("离线缓存管理"), message = "", content_widget = body,
        buttons = btn_rows, width = dlg_w, text_scale = ts, screen = options.screen, ui_manager = ui_mgr,
        on_close = function()
            markFullCleanDirty(ui_mgr)
            if type(options.on_close) == "function" then options.on_close() end
        end,
    }
    dialog.clear_read_button, dialog.close_button = clear_read_btn, close_btn
    dialog.pause_button, dialog.cancel_queue_button = pause_btn, cancel_q_btn
    dialog.prev_button, dialog.next_button = prev_btn, next_btn

    function dialog:refresh() rebuildManager(); markFullCleanDirty(ui_mgr); return cached_books end

    function dialog:clearRead()
        if type(scope_key) ~= "string" or scope_key == "" then return { deleted_count = 0, freed_bytes = 0 } end
        local res = store.clearReadOfflineBooks(scope_key, storage_opts)
        rebuildManager(); markFullCleanDirty(ui_mgr)
        if type(options.on_changed) == "function" then options.on_changed("clear_read", res) end
        return res
    end

    function dialog:togglePause()
        if type(downloader) ~= "table" or type(downloader.getStatus) ~= "function" then return false end
        if downloader:getStatus().state == "paused" then downloader:resume() else downloader:pause() end
        rebuildManager(); markFullCleanDirty(ui_mgr)
        return true
    end

    function dialog:cancelQueue()
        if type(downloader) ~= "table" or type(downloader.cancelAll) ~= "function" then return false end
        downloader:cancelAll()
        rebuildManager(); markFullCleanDirty(ui_mgr)
        if type(options.on_changed) == "function" then options.on_changed("cancel_queue") end
        return true
    end

    function dialog:deleteBook(book_id)
        if type(scope_key) ~= "string" or scope_key == "" then return false, 0 end
        local ok_d, freed = store.deleteOfflineBook(scope_key, book_id, storage_opts)
        rebuildManager(); markFullCleanDirty(ui_mgr)
        if type(options.on_changed) == "function" then
            options.on_changed("delete_book", { book_id = book_id, freed_bytes = freed })
        end
        return ok_d, freed
    end

    function dialog:openBook(book_id)
        if type(options.on_open_book) ~= "function" then return false end
        local items = (type(scope_key) == "string" and scope_key ~= "")
            and store.buildOfflineShelfPayload(scope_key, storage_opts) or {}
        for i = 1, #items do
            if tostring(items[i].id) == tostring(book_id) then
                self:close(); markFullCleanDirty(ui_mgr)
                options.on_open_book(items[i], { source = "offline_manager", scope_key = scope_key })
                return true
            end
        end
        return false
    end

    function dialog:nextPage()
        if current_page < total_pages then current_page = current_page + 1; rebuildManager(); markFullCleanDirty(ui_mgr) end
        return current_page
    end

    function dialog:prevPage()
        if current_page > 1 then current_page = current_page - 1; rebuildManager(); markFullCleanDirty(ui_mgr) end
        return current_page
    end

    rebuildManager()
    if options.auto_show ~= false and type(ui_mgr) == "table" and type(ui_mgr.show) == "function" then
        dialog._shown_on_ui = ui_mgr
        ui_mgr:show(dialog)
    end
    return dialog
end

return OfflineUI
