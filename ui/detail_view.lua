--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

1:1 e-ink series detail view (UD-05, INVARIANT §1.1, §1.3, §1.4, §1.5, §1.6):
- Monochrome 0dp three-section layout without bottom 5-tab bar.
- Compact header (no large cover, no author list, no tag cloud):
  back button, bold series title, volume stats, 2-line synopsis preview with
  full-synopsis dialog, inverted primary Continue Reading CTA, and adaptive
  multi-library version switcher (hidden / MonoChip strip / choice modal).
- Middle StaticGrid volume pager with cold cover prefetch into hidden cache/covers/,
  LRU pruning, task cancellation, and explicit Blitbuffer:free() on every transition.
- Bottom EinkPagerBar with prev/next/jump controls and zero-empty-row FocusManager layout.
--]]--

-- INVARIANT(§1.1, §1.4)

local Storage = require("storage")
local HttpWorker = require("http_worker")
local RemoteControl = require("remote_control")
local DetailHelpers = require("ui.detail_helpers")

local Util = DetailHelpers.Util
local FocusManagerBase = DetailHelpers.resolveFocusManagerBase()
local I18n = Util.tryRequire("ui.i18n") or Util.tryRequire("ui/i18n")
local _ = (type(I18n) == "table" and type(I18n.t) == "function") and I18n.t or function(s)
    return s
end

-- ============================================================================
-- DetailView Class
-- ============================================================================

local DetailView = FocusManagerBase:extend{
    _is_detail_view = true,
    covers_fullscreen = true,
    has_bottom_tabs = false,
    has_header_cover = false,
    has_author_list = false,
    has_tag_cloud = false,
}

DetailView.VERSION_CHIPS_MAX = 6

--- Select target book for the primary [Continue Reading] button:
--  1) Most recent (or first) IN_PROGRESS unfinished book
--  2) First UNREAD book
--  3) First book in series
--  4) nil when series has no books
function DetailView.selectContinueBook(self_or_books, maybe_books)
    local books
    if type(self_or_books) == "table" and maybe_books ~= nil then
        books = maybe_books
    elseif type(self_or_books) == "table" and self_or_books._is_detail_view then
        books = self_or_books.books
    else
        books = self_or_books
    end
    if type(books) ~= "table" or #books == 0 then
        return nil, nil
    end

    local best_in_progress = nil
    local best_in_progress_idx = nil
    local best_in_progress_ts = nil
    local first_unread = nil
    local first_unread_idx = nil

    for i = 1, #books do
        local book = books[i]
        local status, ts = Util.getBookReadStatus(book)
        if status == "IN_PROGRESS" then
            if best_in_progress == nil then
                best_in_progress = book
                best_in_progress_idx = i
                best_in_progress_ts = ts
            elseif ts ~= nil and (best_in_progress_ts == nil or ts > best_in_progress_ts) then
                best_in_progress = book
                best_in_progress_idx = i
                best_in_progress_ts = ts
            end
        elseif status == "UNREAD" and first_unread == nil then
            first_unread = book
            first_unread_idx = i
        end
    end

    if best_in_progress ~= nil then
        return best_in_progress, best_in_progress_idx
    end
    if first_unread ~= nil then
        return first_unread, first_unread_idx
    end
    return books[1], 1
end

--- Determine version bar rendering mode:
--  <= 1 -> "hidden"
--  2..6 -> "chips"
--  > 6  -> "modal"
function DetailView.getVersionBarMode(self_or_versions, maybe_versions)
    local versions
    if type(self_or_versions) == "table" and maybe_versions ~= nil then
        versions = maybe_versions
    elseif type(self_or_versions) == "table" and self_or_versions._is_detail_view then
        versions = self_or_versions.versions
    else
        versions = self_or_versions
    end
    local count = type(versions) == "table" and #versions or 0
    if count <= 1 then
        return "hidden"
    end
    if count <= DetailView.VERSION_CHIPS_MAX then
        return "chips"
    end
    return "modal"
end

function DetailView:init()
    self._ordered_touch_zones = self._ordered_touch_zones or {}
    self._zones = self._zones or {}
    self.ges_events = self.ges_events or {}
    if type(FocusManagerBase.init) == "function" then
        FocusManagerBase.init(self)
    end

    self._is_detail_view = true
    self._closed = false
    self._loaded_once = false
    self._req_gen = 0
    self._books_req_seq = 0
    self._books_req_in_flight = false
    self._books_api_task_id = nil
    self._api_tasks = {}
    self._cover_tasks = {}
    self._owned_covers = {}
    self._page_turns_since_full = 0

    self.theme = Util.resolveTheme(self.theme)
    self.widgets = Util.resolveWidgets(self.widgets)
    self.modal_sheet = Util.resolveModalSheet(self.modal_sheet)
    self.storage = self.storage or Storage
    self.http_worker = self.http_worker or HttpWorker
    self.screen = Util.resolveScreen(self)
    self.ui_manager = Util.resolveUIManager(self)
    self.device = self.device or Util.tryRequire("device")

    self.series = type(self.series) == "table" and self.series or nil
    if self.series_id == nil and self.series and self.series.id ~= nil then
        self.series_id = tostring(self.series.id)
    elseif self.series_id ~= nil then
        self.series_id = tostring(self.series_id)
    else
        self.series_id = ""
    end

    self.grid_density = self.grid_density or "standard"
    self.text_scale = self.theme.clampTextScale(self.text_scale or 1.0)
    self.auto_full_refresh_pages = tonumber(self.auto_full_refresh_pages) or 5

    self.page = math.max(1, math.floor(tonumber(self.page) or 1))
    self.total_pages = math.max(1, math.floor(tonumber(self.total_pages) or 1))
    self.total_elements = tonumber(self.total_elements) or 0
    self.books = {}
    self.versions = Util.normalizeVersionsList(self.versions)
    self.loading = false
    self.last_error = nil

    self.metrics = self.theme.getScreenMetrics(self.screen)
    local Geom = Util.tryRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ x = 0, y = 0, w = self.metrics.w, h = self.metrics.h }
    else
        self.dimen = { x = 0, y = 0, w = self.metrics.w, h = self.metrics.h }
    end

    if self.theme_mode ~= nil and type(self.theme.setThemeMode) == "function" then
        self.theme.setThemeMode(self.theme_mode, self.screen)
    end

    self:_initKeyEvents()
    self:_bindRemoteControl()
    self:rebuild()

    if self.auto_load == true then
        self:load()
    end
end

function DetailView:_isRemoteControlEnabled()
    return Util.isRemoteControlEnabled(self, self.storage, self.storage_opts)
end

function DetailView:setRemoteControlEnabled(enabled)
    self.remote_control_enabled = (enabled == true)
    return self.remote_control_enabled
end

function DetailView:_bindRemoteControl()
    if type(RemoteControl) == "table" and type(RemoteControl.bindView) == "function" then
        RemoteControl.bindView(self, {
            is_enabled = function(s) return s:_isRemoteControlEnabled() end,
            on_next = function(s) s:onNextPage() end,
            on_prev = function(s) s:onPrevPage() end,
            on_goto_page = function(page, s) s:goToPage(page) end,
            on_goto_view = function(page, s) s:goToPage(page) end,
            on_full_refresh = function(s) s._page_turns_since_full = 0 end,
            on_set_rotation = function(_r, s)
                s:rebuild()
                s:_markDirty("full")
            end,
        })
    end
end

function DetailView:_onNightModeEvent()
    return Util.dispatchNightModeRefresh(self.ui_manager, function()
        if self._closed then
            return
        end
        if self.theme and type(self.theme.getPolarity) == "function" then
            self.theme.getPolarity(self.screen)
        end
        self:rebuild()
        self:_markDirty("full")
    end)
end

function DetailView:onToggleNightMode()
    return self:_onNightModeEvent()
end

function DetailView:onSetNightMode()
    return self:_onNightModeEvent()
end

function DetailView:paintCover(bb, cover_bb, rect)
    return Util.paintCoverBlit(bb, cover_bb, rect, self.theme, self.screen)
end

function DetailView:paintTo(bb, x, y)
    local rx = math.floor(tonumber(x) or 0)
    local ry = math.floor(tonumber(y) or 0)
    if type(self[1]) == "table" and type(self[1].paintTo) == "function" then
        self[1]:paintTo(bb, rx, ry)
        return
    end
    if type(bb) == "nil" or bb == false then
        return
    end
    local metrics = self.metrics or self.theme.getScreenMetrics(self.screen)
    local w = metrics.w or 1072
    local h = metrics.h or 1448
    local surface, ink = Util.resolvePalette(self.theme, self.screen)
    if type(self.theme.paintRect) == "function" then
        self.theme.paintRect(bb, rx, ry, w, h, surface)
    end
    local pad_h = 14
    local cur_y = ry + 8
    local back_w = 0
    if self._back_button and type(self._back_button.paintTo) == "function" then
        self._back_button:paintTo(bb, rx + pad_h, cur_y)
        local bsz = type(self._back_button.getSize) == "function" and self._back_button:getSize() or { w = 96, h = 40 }
        back_w = (bsz.w or 96) + 8
    end
    local cta_w = 0
    if self._continue_button and type(self._continue_button.paintTo) == "function" then
        local csz = type(self._continue_button.getSize) == "function" and self._continue_button:getSize() or { w = 140, h = 44 }
        cta_w = (csz.w or 140) + 12
        self._continue_button:paintTo(bb, rx + w - pad_h - (csz.w or 140), cur_y)
    end
    if self._offline_button and type(self._offline_button.paintTo) == "function" then
        local osz = type(self._offline_button.getSize) == "function" and self._offline_button:getSize() or { w = 96, h = 44 }
        local ow = osz.w or 96
        self._offline_button:paintTo(bb, rx + w - pad_h - cta_w - ow + 4, cur_y)
        cta_w = cta_w + ow + 8
    end
    local title_w = math.max(60, w - pad_h * 2 - back_w - cta_w)
    local title_pt = self.theme.scaleFont(18, self.text_scale)
    local title_h = math.max(28, math.ceil(title_pt * 1.5))
    if type(self.theme.paintText) == "function" then
        self.theme.paintText(bb, rx + pad_h + back_w, cur_y, title_w, title_h, self.series_title or "", title_pt, {
            fg = ink, bg = surface, bold = true, align = "left",
        })
        cur_y = cur_y + title_h + 4
        local stats_pt = self.theme.scaleFont(13, self.text_scale)
        local stats_h = math.max(20, math.ceil(stats_pt * 1.4))
        self.theme.paintText(bb, rx + pad_h, cur_y, math.max(60, w - pad_h * 2 - cta_w), stats_h, self.stats_text or "", stats_pt, {
            fg = ink, bg = surface, bold = false, align = "left",
        })
        cur_y = cur_y + stats_h + 4
    else
        cur_y = cur_y + 56
    end
    if self._synopsis_button and type(self._synopsis_button.paintTo) == "function" then
        self._synopsis_button:paintTo(bb, rx + pad_h, cur_y)
        local ssz = type(self._synopsis_button.getSize) == "function" and self._synopsis_button:getSize() or { h = 36 }
        cur_y = cur_y + (ssz.h or 36) + 4
    end
    if self.version_bar_mode == "chips" and type(self._version_chips) == "table" and #self._version_chips > 0 then
        local cx = rx + pad_h
        local row_h = 0
        for i = 1, #self._version_chips do
            local chip = self._version_chips[i]
            if type(chip.paintTo) == "function" then
                chip:paintTo(bb, cx, cur_y)
                local csz = type(chip.getSize) == "function" and chip:getSize() or { w = 80, h = 32 }
                cx = cx + (csz.w or 80) + 6
                row_h = math.max(row_h, csz.h or 32)
            end
        end
        cur_y = cur_y + row_h + 6
    elseif self.version_bar_mode == "modal" and self._version_modal_button
        and type(self._version_modal_button.paintTo) == "function" then
        self._version_modal_button:paintTo(bb, rx + pad_h, cur_y)
        local msz = type(self._version_modal_button.getSize) == "function" and self._version_modal_button:getSize() or { h = 36 }
        cur_y = cur_y + (msz.h or 36) + 6
    end
    local border_thin = self.theme.BORDER_THIN or 1
    local tokens = type(self.theme.resolvePaletteTokens) == "function"
        and self.theme.resolvePaletteTokens(self.screen) or nil
    local divider_color = (tokens and type(tokens.divider) ~= "nil") and tokens.divider or ink
    if type(self.theme.paintRect) == "function" then
        self.theme.paintRect(bb, rx, cur_y, w, border_thin, divider_color)
    end
    cur_y = cur_y + border_thin
    local pager_h = 44
    if self.pager_bar and type(self.pager_bar.getSize) == "function" then
        local psz = self.pager_bar:getSize()
        if type(psz) == "table" and tonumber(psz.h) and psz.h > 0 then
            pager_h = math.ceil(psz.h)
        end
    end
    if self.grid and type(self.grid.paintTo) == "function" then
        self.grid:paintTo(bb, rx, cur_y)
    end
    local divider2_y = math.max(cur_y, ry + h - pager_h - border_thin)
    if type(self.theme.paintRect) == "function" then
        self.theme.paintRect(bb, rx, divider2_y, w, border_thin, divider_color)
    end
    if self.pager_bar and type(self.pager_bar.paintTo) == "function" then
        self.pager_bar:paintTo(bb, rx, divider2_y + border_thin)
    end
end

function DetailView:_initKeyEvents()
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
    self.key_events.NextPage = { { pg_fwd_group } }
    self.key_events.PrevPage = { { pg_back_group } }
end

function DetailView:onShow()
    if not self._loaded_once and self.api_client then
        self:load()
    end
    return true
end

function DetailView:_getPool()
    if self.pool then
        return self.pool
    end
    if self.api_client and self.api_client.pool then
        return self.api_client.pool
    end
    return nil
end

function DetailView:_trackApiTask(task_id)
    if task_id ~= nil then
        self._api_tasks[task_id] = true
    end
    return task_id
end

function DetailView:_untrackApiTask(task_id)
    if task_id ~= nil then
        self._api_tasks[task_id] = nil
    end
end

function DetailView:_cancelInFlightTasks(opts)
    local pool = self:_getPool()
    local covers_only = type(opts) == "table" and opts.covers_only == true
    local cancelled = 0

    for task_id in pairs(self._cover_tasks) do
        self._cover_tasks[task_id] = nil
        if pool and type(pool.cancel) == "function" then
            pcall(pool.cancel, pool, task_id)
        end
        cancelled = cancelled + 1
    end

    if type(self._cover_retry_timers) == "table" then
        for timer_cb in pairs(self._cover_retry_timers) do
            self._cover_retry_timers[timer_cb] = nil
            if self.ui_manager and type(self.ui_manager.unschedule) == "function" then
                pcall(self.ui_manager.unschedule, self.ui_manager, timer_cb)
            end
        end
    end

    if not covers_only then
        self._books_req_in_flight = false
        self._books_api_task_id = nil
        for task_id in pairs(self._api_tasks) do
            self._api_tasks[task_id] = nil
            if pool and type(pool.cancel) == "function" then
                pcall(pool.cancel, pool, task_id)
            end
            cancelled = cancelled + 1
        end
    end
    return cancelled
end

-- Explicitly free every cover Blitbuffer on page turn, version switch, or close.
function DetailView:_freeAllCovers()
    local grid_had_free = self.grid and type(self.grid.freeCovers) == "function"
    if grid_had_free then
        pcall(self.grid.freeCovers, self.grid)
    end
    for key, bb in pairs(self._owned_covers) do
        self._owned_covers[key] = nil
        if not grid_had_free then
            Util.freeBlitbuffer(bb)
        elseif type(bb) == "table" and bb.freed == false then
            -- Fallback if an injected test stub StaticGrid did not invoke bb:free().
            Util.freeBlitbuffer(bb)
        end
    end
end

function DetailView:_decodeCoverFile(file_path)
    local cover_w = (self.grid_layout and self.grid_layout.cover_w) or 200
    local cover_h = (self.grid_layout and self.grid_layout.cover_h) or 284
    if type(self.decode_cover_fn) == "function" then
        local ok, bb = pcall(self.decode_cover_fn, file_path, cover_w, cover_h)
        if ok and type(bb) ~= "nil" then
            return bb
        end
        return nil
    end
    -- Route cover decoding through ImagePipeline first: handles Adobe YCCK/CMYK JPEGs
    -- natively without hitting KOReader ffi/mupdf.lua's Kobo 32bpp BGR over-read SIGSEGV,
    -- avoids MuPDF malformed-WebP crashes, and works on Android monolithic builds.
    local ImagePipeline = Util.tryRequire("reader/image_pipeline")
    if ImagePipeline and type(ImagePipeline.decodeCoverFile) == "function" then
        local ok, bb = pcall(ImagePipeline.decodeCoverFile, file_path, cover_w, cover_h)
        if ok and type(bb) ~= "nil" then
            return bb
        end
        return nil
    end
    local RenderImage = Util.tryRequire("ui/renderimage")
    if RenderImage and type(RenderImage.renderImageFile) == "function" then
        local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, file_path, false, cover_w, cover_h)
        if ok and type(bb) ~= "nil" then
            return bb
        end
    end
    return nil
end

function DetailView:_attachCover(book_id, bb, gen)
    if type(bb) == "nil" then
        return false
    end
    if self._closed or gen ~= self._req_gen then
        Util.freeBlitbuffer(bb)
        return false
    end
    local prev = self._owned_covers[book_id]
    if type(prev) ~= "nil" and prev ~= bb then
        Util.freeBlitbuffer(prev)
    end
    self._owned_covers[book_id] = bb
    if self.grid and type(self.grid.setCoverBlitbuffer) == "function" then
        self.grid:setCoverBlitbuffer(book_id, bb)
    end
    return true
end

function DetailView:_scheduleCoverRetry(book, cache_path, gen, attempt)
    if self._closed or gen ~= self._req_gen then
        return false
    end
    local max_retries = 3
    if attempt >= max_retries then
        return false
    end
    local delays = { 0.8, 1.5, 2.5 }
    local delay = delays[attempt + 1] or delays[#delays]
    if self.ui_manager and type(self.ui_manager.scheduleIn) == "function" then
        self._cover_retry_timers = self._cover_retry_timers or {}
        local timer_cb
        timer_cb = function()
            if self._cover_retry_timers then
                self._cover_retry_timers[timer_cb] = nil
            end
            if self._closed or gen ~= self._req_gen then
                return
            end
            self:_fetchBookCover(book, cache_path, gen, attempt + 1)
        end
        self._cover_retry_timers[timer_cb] = true
        self.ui_manager:scheduleIn(delay, timer_cb)
        return true
    end
    return false
end

function DetailView:_fetchBookCover(book, cache_path, gen, attempt)
    if self._closed or gen ~= self._req_gen then
        return
    end
    local pool = self:_getPool()
    local api = self.api_client
    if not (pool and type(pool.enqueue) == "function" and api and type(api.buildThumbnailUrl) == "function") then
        return
    end
    local thumb_url = api:buildThumbnailUrl("book", book.id)
    if type(thumb_url) ~= "string" or thumb_url == "" then
        return
    end
    local headers
    if type(api._buildHeaders) == "function" then
        headers = api:_buildHeaders({ Accept = "image/*" })
    else
        headers = self.http_worker.stripForbiddenHeaders({
            Accept = "image/*",
            ["X-API-Key"] = api.api_key,
        })
    end
    local done = false
    local task_id
    task_id = pool:enqueue({
        url = thumb_url,
        method = "GET",
        headers = headers,
        lane = self.http_worker.LANE_PREFETCH,
        sink_path = cache_path,
        insecure_tls = api.insecure_tls == true,
        custom_cafile = api.custom_cafile,
    }, function(res)
        done = true
        if task_id ~= nil then
            self._cover_tasks[task_id] = nil
        end
        if self._closed or gen ~= self._req_gen then
            return
        end
        if type(res) == "table" and res.status == 503 then
            os.remove(cache_path)
            self:_scheduleCoverRetry(book, cache_path, gen, attempt or 0)
            return
        end
        if type(res) ~= "table" or not res.ok then
            return
        end
        if not Util.fileNonEmpty(cache_path) and type(res.body) == "string" and #res.body > 0 then
            pcall(self.storage.atomicWriteFile, cache_path, res.body, self.storage_opts)
        end
        if not Util.fileNonEmpty(cache_path) then
            os.remove(cache_path)
            self:_scheduleCoverRetry(book, cache_path, gen, attempt or 0)
            return
        end
        pcall(self.storage.pruneCoverCache, self.storage_opts)
        local bb = self:_decodeCoverFile(cache_path)
        self:_attachCover(book.id, bb, gen)
    end)
    if not done and task_id ~= nil then
        self._cover_tasks[task_id] = true
    end
end

-- Cold covers stream into hidden cache/covers/ and trigger bounded LRU prune.
function DetailView:_loadCoversForCurrentBooks(gen)
    if self._closed or gen ~= self._req_gen then
        return
    end
    pcall(self.storage.ensureZones, self.storage_opts)

    for i = 1, #self.books do
        local book = self.books[i]
        if book and book.id and book.id ~= "" then
            local ok_path, cache_path = pcall(self.storage.getCoverCachePath, "book", book.id, self.storage_opts)
            if ok_path and type(cache_path) == "string" then
                if Util.fileNonEmpty(cache_path) then
                    local bb = self:_decodeCoverFile(cache_path)
                    if self:_attachCover(book.id, bb, gen)
                        and self.storage and type(self.storage.touchCoverCache) == "function" then
                        pcall(self.storage.touchCoverCache, cache_path)
                    end
                else
                    self:_fetchBookCover(book, cache_path, gen, 0)
                end
            end
        end
    end
end

function DetailView:_computeHeaderReservedHeight()
    local dpi_scale = math.max(1.0, ((self.metrics and tonumber(self.metrics.dpi)) or 160) / 160)
    -- Compact vertical budget (back+title + stats + top/bottom padding) tuned so 7.8" 300-DPI
    -- (1404x1872) cleanly fits 2 rows x 3 cols = 6 full 7:10 covers even with a 2-line synopsis.
    local base = math.ceil(76 * dpi_scale * self.text_scale)
    if type(self.synopsis_preview) == "string" and self.synopsis_preview ~= "" then
        local syn_h = math.ceil(32 * dpi_scale * self.text_scale)
        if type(self._synopsis_button) == "table" and type(self._synopsis_button.getSize) == "function" then
            local ok_s, ssz = pcall(self._synopsis_button.getSize, self._synopsis_button)
            if ok_s and type(ssz) == "table" and type(ssz.h) == "number" and ssz.h > 0 then
                syn_h = math.ceil(ssz.h) + 4
            end
        end
        base = base + syn_h
    end
    if self.version_bar_mode == "chips" or self.version_bar_mode == "modal" then
        base = base + math.ceil(30 * dpi_scale * self.text_scale)
    end
    return base
end

function DetailView:_findCurrentVersionLabel()
    for i = 1, #self.versions do
        if self.versions[i].series_id == self.series_id then
            return self.versions[i].label
        end
    end
    if self.versions[1] then
        return self.versions[1].label
    end
    return self.series_title or self.series_id
end

function DetailView:_handleSelectBook(book, idx)
    if type(self.on_open_book) == "function" then
        self.on_open_book(book, {
            series = self.series,
            books = self.books,
            index = idx,
        })
    end
end

function DetailView:_handleHoldBook(book, idx)
    if type(self.on_book_hold) == "function" then
        self.on_book_hold(book, {
            series = self.series,
            books = self.books,
            index = idx,
        })
    end
end

function DetailView:_buildVersionControls()
    self.version_bar_mode = DetailView.getVersionBarMode(self.versions)
    self._version_chips = {}
    self._version_modal_button = nil

    if self.version_bar_mode == "chips" then
        for i = 1, #self.versions do
            local ver = self.versions[i]
            local is_cur = (ver.series_id == self.series_id)
            self._version_chips[#self._version_chips + 1] = self.theme.MonoChip:new{
                text = ver.label,
                selected = is_cur,
                active = is_cur,
                text_scale = self.text_scale,
                screen = self.screen,
                show_parent = self,
                callback = function()
                    self:switchVersion(ver.series_id)
                end,
            }
        end
    elseif self.version_bar_mode == "modal" then
        local cur_label = self:_findCurrentVersionLabel()
        local btn_text = string.format(_("版本: %s (共 %d 个) ▾"), cur_label, #self.versions)
        self._version_modal_button = self.theme.MonoButton:new{
            text = btn_text,
            bordersize = self.theme.BORDER_THIN,
            text_scale = self.text_scale,
            screen = self.screen,
            show_parent = self,
            callback = function()
                self:openVersionModal()
            end,
        }
    end
end

function DetailView:_freeTransientHeader()
    if type(self._header_frame) == "table" and type(self._header_frame.free) == "function" then
        pcall(self._header_frame.free, self._header_frame)
    end
    self._header_frame = nil
end

function DetailView:_clampFocusSelection()
    local layout = self.layout
    if type(layout) ~= "table" or #layout == 0 then
        self.selected = { x = 1, y = 1 }
        return
    end
    local cur_y = (type(self.selected) == "table" and tonumber(self.selected.y)) or 1
    local cur_x = (type(self.selected) == "table" and tonumber(self.selected.x)) or 1
    cur_y = math.max(1, math.min(#layout, math.floor(cur_y)))
    local row = layout[cur_y]
    if type(row) ~= "table" or #row == 0 then
        cur_y = 1
        row = layout[1]
    end
    local max_x = (type(row) == "table" and #row > 0) and #row or 1
    cur_x = math.max(1, math.min(max_x, math.floor(cur_x)))
    self.selected = { x = cur_x, y = cur_y }
end

function DetailView:rebuild()
    self:_freeTransientHeader()
    self.metrics = self.theme.getScreenMetrics(self.screen)
    local Geom = Util.tryRequire("ui/geometry")
    if Geom and type(Geom.new) == "function" then
        self.dimen = Geom:new{ x = 0, y = 0, w = self.metrics.w, h = self.metrics.h }
    else
        self.dimen = { x = 0, y = 0, w = self.metrics.w, h = self.metrics.h }
    end
    self.series_title = Util.extractSeriesTitle(self.series, self.series_id)
    local total_count, read_count = Util.extractSeriesCounts(self.series, self.books, self.total_elements)
    self.total_books_count = total_count
    self.read_books_count = read_count
    self.stats_text = string.format(_("共 %d 卷 · 已读 %d 卷"), total_count, read_count)

    self.synopsis_full = Util.extractSeriesSynopsis(self.series)
    local line_chars = math.max(18, math.floor((self.metrics.w * 0.65) / math.max(10, self.theme.scaleFont(14, self.text_scale))))
    local preview, truncated = Util.formatSynopsisPreview(self.synopsis_full, line_chars)
    self.synopsis_preview = preview
    self.synopsis_truncated = truncated

    self.continue_book, self.continue_book_index = DetailView.selectContinueBook(self.books)

    self._back_button = self.theme.MonoButton:new{
        text = _("← 返回"),
        bordersize = self.theme.BORDER_THIN,
        font_size = 15,
        padding_v = math.floor(5 * self.text_scale + 0.5),
        text_scale = self.text_scale,
        screen = self.screen,
        show_parent = self,
        callback = function()
            self:onClose()
        end,
    }

    local header_content_w = math.max(200, self.metrics.w - 28)
    local offline_w = math.max(82, math.floor(header_content_w * 0.13))
    local cta_w = math.max(116, math.floor(header_content_w * 0.20))
    local left_col_w = math.max(140, header_content_w - cta_w - offline_w - 20)

    self._offline_button = self.theme.MonoButton:new{
        text = _("离线下载"),
        width = offline_w,
        font_size = 14,
        padding_h = math.floor(6 * self.text_scale + 0.5),
        padding_v = math.floor(6 * self.text_scale + 0.5),
        bordersize = self.theme.BORDER_THIN,
        enabled = #self.books > 0,
        text_scale = self.text_scale,
        screen = self.screen,
        show_parent = self,
        callback = function()
            self:openOfflineDownloadDialog()
        end,
    }

    self._continue_button = self.theme.MonoButton:new{
        text = _("继续阅读"),
        inverted = true,
        primary = true,
        bold = true,
        width = cta_w,
        padding_v = math.floor(6 * self.text_scale + 0.5),
        bordersize = self.theme.BORDER_THICK,
        enabled = self.continue_book ~= nil,
        text_scale = self.text_scale,
        screen = self.screen,
        show_parent = self,
        callback = function()
            self:openContinueBook()
        end,
    }

    if self.synopsis_preview ~= "" then
        self._synopsis_button = self.theme.MonoButton:new{
            text = self.synopsis_preview,
            width = left_col_w,
            bordersize = 0,
            align = "left",
            font_size = 13,
            multiline = true,
            max_lines = 2,
            padding_h = 0,
            padding_v = 1,
            text_scale = self.text_scale,
            screen = self.screen,
            show_parent = self,
            callback = function()
                self:openSynopsisDialog()
            end,
        }
    else
        self._synopsis_button = nil
    end

    self:_buildVersionControls()

    self.pager_bar = self.widgets.EinkPagerBar:new{
        page = self.page,
        total_pages = self.total_pages,
        width = self.metrics.w,
        text_scale = self.text_scale,
        screen = self.screen,
        on_first = function()
            self:goToPage(1)
        end,
        on_prev = function()
            self:onPrevPage()
        end,
        on_next = function()
            self:onNextPage()
        end,
        on_last = function()
            self:goToPage(self.total_pages)
        end,
        on_jump = function()
            self:openJumpPageDialog()
        end,
    }

    local header_frame = Util.buildHeaderFrame(self)
    self._header_frame = header_frame
    local dpi = tonumber(self.metrics.dpi) or 160
    local dpi_scale = math.max(1.0, dpi / 160)
    local footer_h = math.ceil(64 * dpi_scale * self.text_scale)
    if type(self.pager_bar) == "table" and type(self.pager_bar.getSize) == "function" then
        local ok_ps, psz = pcall(self.pager_bar.getSize, self.pager_bar)
        if ok_ps and type(psz) == "table" and type(psz.h) == "number" and psz.h > 0 then
            footer_h = math.ceil(psz.h)
        end
    end
    local header_h = self:_computeHeaderReservedHeight()
    if type(header_frame) == "table" and type(header_frame.getSize) == "function" then
        local ok_hs, hsz = pcall(header_frame.getSize, header_frame)
        if ok_hs and type(hsz) == "table" and type(hsz.h) == "number" and hsz.h > 0 then
            header_h = math.ceil(hsz.h)
        end
    end
    local dividers_h = (self.theme.BORDER_THIN or 1) * 2
    local avail_h = math.max(160, self.metrics.h - header_h - footer_h - dividers_h)
    self.grid_layout = self.widgets.computeGridLayout(self.metrics, self.grid_density, {
        content_w = self.metrics.w,
        content_h = avail_h,
        avail_h = avail_h,
        header_h = header_h,
        footer_h = footer_h,
        pad_y = math.max(6, math.floor(dpi * 0.03 + 0.5)),
        gap_y = math.max(8, math.floor(dpi * 0.04 + 0.5)),
        prefer_min_rows = (not self.metrics.is_landscape) and 2 or nil,
        text_scale = self.text_scale,
    })

    if not self.grid then
        self.grid = self.widgets.StaticGrid:new{
            items = self.books,
            layout = self.grid_layout,
            text_scale = self.text_scale,
            theme = self.theme,
            screen = self.screen,
            on_select = function(a, b)
                local item, idx
                if type(a) == "table" then
                    item = a
                    idx = tonumber(b)
                elseif type(b) == "table" then
                    idx = tonumber(a)
                    item = b
                elseif type(a) == "number" then
                    idx = a
                    item = self.books[idx]
                end
                if item then
                    if not idx then
                        for i = 1, #self.books do
                            if self.books[i] == item or self.books[i].id == item.id then
                                idx = i
                                break
                            end
                        end
                    end
                    self:_handleSelectBook(item, idx or 1)
                end
            end,
            on_hold = function(a, b)
                local item = type(a) == "table" and a or (type(b) == "table" and b or nil)
                local idx = type(a) == "number" and a or tonumber(b) or 1
                if item then
                    self:_handleHoldBook(item, idx)
                end
            end,
            on_flush_dirty = function(rect)
                self:_markDirty("ui", rect)
            end,
        }
    elseif type(self.grid.setItems) == "function" then
        self.grid.screen = self.screen
        self.grid.theme = self.theme
        local layout_changed = self._last_grid_cols ~= self.grid_layout.cols
            or self._last_grid_rows ~= self.grid_layout.rows
            or self._last_grid_page_size ~= self.grid_layout.page_size
            or self._last_grid_content_h ~= self.grid_layout.content_h
        if self._last_grid_books ~= self.books or layout_changed then
            self.grid:setItems(self.books, self.grid_layout)
            if layout_changed and self._last_grid_books == self.books and #self.books > 0 then
                self:_loadCoversForCurrentBooks(self._req_gen)
            end
        end
    end
    self._last_grid_books = self.books
    self._last_grid_cols = self.grid_layout.cols
    self._last_grid_rows = self.grid_layout.rows
    self._last_grid_page_size = self.grid_layout.page_size
    self._last_grid_content_h = self.grid_layout.content_h

    self[1] = Util.buildRootTree(self, header_frame)
    self.layout = self:getFocusLayout()
    self:_clampFocusSelection()
end

function DetailView:_markDirty(refresh_mode, region)
    if self.ui_manager and type(self.ui_manager.setDirty) == "function" then
        local dirty_region = region
        if type(dirty_region) == "table" and type(dirty_region.openIntersectWith) ~= "function"
            and self.theme and type(self.theme.newGeom) == "function" then
            dirty_region = self.theme.newGeom(
                dirty_region.x or 0,
                dirty_region.y or 0,
                dirty_region.w or 0,
                dirty_region.h or 0
            )
        end
        if dirty_region ~= nil then
            self.ui_manager:setDirty(self, refresh_mode or "ui", dirty_region)
        else
            self.ui_manager:setDirty(self, refresh_mode or "ui")
        end
    end
end

function DetailView:_resolveOfflineContext()
    local store = self.offline_store or Util.tryRequire("offline.offline_store")
    local scope_key = self.scope_key
    if (type(scope_key) ~= "string" or scope_key == "") and type(self.api_client) == "table" then
        if type(self.api_client.scope_key) == "string" and self.api_client.scope_key ~= "" then
            scope_key = self.api_client.scope_key
        elseif type(self.api_client.server_url) == "string" and self.api_client.server_url ~= ""
            and type(store) == "table" and type(store.computeScopeKey) == "function" then
            scope_key = store.computeScopeKey(self.api_client.server_url, self.user_id or self.api_client.username)
        end
    end
    return store, scope_key, self.offline_downloader
end

function DetailView:_mergeOfflineStates(books)
    if type(books) ~= "table" or #books == 0 then
        return
    end
    local store, scope_key, downloader = self:_resolveOfflineContext()
    if type(scope_key) ~= "string" or scope_key == "" then
        return
    end
    for i = 1, #books do
        local nb = books[i]
        if type(nb) == "table" and nb.id and nb.id ~= "" and (nb.local_state == nil or nb.local_state == "none") then
            local state = nil
            if type(downloader) == "table" and type(downloader.getBookState) == "function" then
                local ok_s, st = pcall(downloader.getBookState, downloader, nb.id)
                if ok_s and (st == "ready" or st == "downloading" or st == "queued") then
                    state = st
                end
            elseif type(store) == "table" and type(store.isBookComplete) == "function" then
                local ok_c, complete = pcall(store.isBookComplete, scope_key, nb.id, self.storage_opts)
                if ok_c and complete == true then
                    state = "ready"
                end
            end
            if state then
                nb.local_state = state
                if self.theme and type(self.theme.formatItemBadge) == "function" then
                    nb.badge = self.theme.formatItemBadge(nb)
                end
            end
        end
    end
end

function DetailView:openOfflineDownloadDialog()
    local OfflineUI = Util.tryRequire("ui.offline_ui")
    if type(OfflineUI) ~= "table" or type(OfflineUI.showBatchDownloadDialog) ~= "function" then
        return nil
    end
    local store, scope_key, downloader = self:_resolveOfflineContext()
    if downloader == nil and self.api_client ~= nil and type(scope_key) == "string" and scope_key ~= "" then
        local OfflineDownloader = Util.tryRequire("offline.offline_downloader")
        if type(OfflineDownloader) == "table" and type(OfflineDownloader.new) == "function" then
            downloader = OfflineDownloader.new({
                api_client = self.api_client,
                offline_store = store,
                storage_opts = self.storage_opts,
                scope_key = scope_key,
            })
            self.offline_downloader = downloader
        end
    end
    local dlg = OfflineUI.showBatchDownloadDialog({
        series = self.series,
        books = self.books,
        downloader = downloader,
        offline_store = store,
        scope_key = scope_key,
        storage_opts = self.storage_opts,
        current_book_id = self.continue_book and self.continue_book.id or nil,
        current_index = self.continue_book_index,
        modal_sheet = self.modal_sheet,
        theme = self.theme,
        screen = self.screen,
        ui_manager = self.ui_manager,
        text_scale = self.text_scale,
        is_remote_enabled = function()
            return self:_isRemoteControlEnabled()
        end,
        on_enqueued = function()
            self:_mergeOfflineStates(self.books)
            self:rebuild()
            self:_markDirty("ui")
        end,
    })
    self._active_dialog = dlg
    return dlg
end

function DetailView:openContinueBook()
    local target, idx = DetailView.selectContinueBook(self.books)
    if not target then
        return false
    end
    self:_handleSelectBook(target, idx or 1)
    return true
end

function DetailView:openSynopsisDialog()
    if type(self.synopsis_full) ~= "string" or self.synopsis_full == "" then
        return nil
    end
    local dlg
    local close_fn = function()
        if self._active_dialog == dlg then
            self._active_dialog = nil
        end
        if dlg and self.ui_manager and type(self.ui_manager.close) == "function" then
            self.ui_manager:close(dlg)
        end
    end
    local button_close_fn = function()
        if dlg and type(dlg.close) == "function" then
            dlg:close()
        else
            close_fn()
        end
    end
    dlg = self.modal_sheet.MonoDialog:new{
        title = self.series_title,
        message = self.synopsis_full,
        text = self.synopsis_full,
        content = self.synopsis_full,
        width = math.floor(self.metrics.w * 0.86),
        text_scale = self.text_scale,
        screen = self.screen,
        ui_manager = self.ui_manager,
        buttons = {
            {
                {
                    text = _("关闭"),
                    callback = button_close_fn,
                },
            },
        },
        on_close = close_fn,
    }
    self._active_dialog = dlg
    if self.ui_manager and type(self.ui_manager.show) == "function" then
        dlg._shown_on_ui = self.ui_manager
        self.ui_manager:show(dlg)
    end
    return dlg
end

function DetailView:openVersionModal()
    if #self.versions == 0 then
        return nil
    end
    local choices = {}
    for i = 1, #self.versions do
        local ver = self.versions[i]
        choices[i] = {
            key = ver.series_id,
            value = ver.series_id,
            text = ver.label,
            label = ver.label,
            selected = ver.series_id == self.series_id,
        }
    end
    local dlg = self.modal_sheet.showChoiceDialog({
        title = _("切换书库版本"),
        items = choices,
        choices = choices,
        selected_key = self.series_id,
        selected_value = self.series_id,
        text_scale = self.text_scale,
        screen = self.screen,
        ui_manager = self.ui_manager,
        is_remote_enabled = function()
            return self:_isRemoteControlEnabled()
        end,
        on_select = function(choice, extra)
            local target_id
            if type(choice) == "table" then
                target_id = choice.value or choice.key or choice.series_id or choice.id
            elseif type(extra) == "table" then
                target_id = extra.value or extra.key or extra.series_id or extra.id
            else
                target_id = choice
            end
            if target_id ~= nil then
                self:switchVersion(target_id)
            end
        end,
    })
    self._active_dialog = dlg
    return dlg
end

function DetailView:openJumpPageDialog()
    if self.total_pages <= 1 then
        return nil
    end
    local jumped = false
    local function handleJump(target_page)
        if jumped then
            return
        end
        jumped = true
        self:goToPage(target_page)
    end
    local dlg = self.modal_sheet.showJumpPageDialog({
        current_page = self.page,
        page = self.page,
        total_pages = self.total_pages,
        text_scale = self.text_scale,
        screen = self.screen,
        ui_manager = self.ui_manager,
        on_jump = handleJump,
        on_confirm = handleJump,
    })
    self._active_dialog = dlg
    return dlg
end

function DetailView:_applyBooksResponse(data, gen, req_page_size)
    if self._closed or gen ~= self._req_gen then
        return
    end
    local cur_ps = math.max(1, (self.grid_layout and self.grid_layout.page_size) or 9)
    local raw_list = {}
    local total_elements = 0
    local total_pages = 1

    if type(data) == "table" and type(data.content) == "table" then
        raw_list = data.content
        total_elements = tonumber(data.totalElements or data.total_elements) or #raw_list
        local resp_pages = tonumber(data.totalPages or data.total_pages)
        -- Never trust server's totalPages computed for a stale req_page_size when page_size changed mid-flight.
        if req_page_size ~= nil and req_page_size ~= cur_ps then
            total_pages = math.max(1, math.ceil(total_elements / cur_ps))
        elseif resp_pages and resp_pages >= 1 then
            if total_elements > cur_ps and math.floor(resp_pages) == 1 then
                total_pages = math.max(1, math.ceil(total_elements / cur_ps))
            else
                total_pages = math.floor(resp_pages)
            end
        else
            total_pages = math.max(1, math.ceil(total_elements / cur_ps))
        end
    elseif type(data) == "table" then
        local is_arr, arr_len = Util.isContiguousArray(data)
        if is_arr and arr_len > 0 then
            total_elements = arr_len
            if arr_len > cur_ps then
                total_pages = math.max(1, math.ceil(arr_len / cur_ps))
                local clamped_page = math.min(self.page, total_pages)
                self.page = clamped_page
                local start_idx = (clamped_page - 1) * cur_ps + 1
                local end_idx = math.min(arr_len, start_idx + cur_ps - 1)
                for i = start_idx, end_idx do
                    raw_list[#raw_list + 1] = data[i]
                end
            else
                raw_list = data
                total_pages = math.max(1, self.page)
            end
        end
    end

    local normalized = {}
    for i = 1, #raw_list do
        local nb = Util.normalizeBook(raw_list[i], self.series_id, self.theme)
        if nb then
            normalized[#normalized + 1] = nb
        end
    end

    if req_page_size ~= nil and req_page_size ~= cur_ps then
        local has_cross_page_diff = (#normalized > cur_ps)
            or (total_elements > math.min(req_page_size, cur_ps))
        if has_cross_page_diff then
            if self.page == 1 and #normalized >= math.min(cur_ps, total_elements) then
                if #normalized > cur_ps then
                    local sliced = {}
                    for i = 1, cur_ps do
                        sliced[i] = normalized[i]
                    end
                    normalized = sliced
                end
                self._loaded_page_size = cur_ps
            else
                self.total_elements = total_elements
                self.total_pages = math.max(1, math.ceil(total_elements / cur_ps))
                if self.page > self.total_pages then
                    self.page = self.total_pages
                end
                self:_cancelInFlightTasks({ covers_only = true })
                self:_freeAllCovers()
                self:_fetchBooksPage(gen)
                return
            end
        else
            self._loaded_page_size = cur_ps
        end
    end

    self:_mergeOfflineStates(normalized)

    self.books = normalized
    self.total_elements = total_elements
    self.total_pages = math.max(1, total_pages)
    if self.page > self.total_pages then
        self.page = self.total_pages
    end

    self:rebuild()
    self:_loadCoversForCurrentBooks(gen)
    self:_markDirty("ui")
end

function DetailView:_fetchBooksPage(gen)
    if not self.api_client or type(self.api_client.listSeriesBooks) ~= "function" then
        return nil
    end
    if self._books_api_task_id ~= nil then
        local pool = self:_getPool()
        if pool and type(pool.cancel) == "function" then
            pcall(pool.cancel, pool, self._books_api_task_id)
        end
        self:_untrackApiTask(self._books_api_task_id)
        self._books_api_task_id = nil
    end

    local req_page_size = math.max(1, (self.grid_layout and self.grid_layout.page_size) or 9)
    self._loaded_page_size = req_page_size
    self._books_req_seq = (self._books_req_seq or 0) + 1
    local req_seq = self._books_req_seq
    self._books_req_in_flight = true

    local done = false
    local task_id
    task_id = self.api_client:listSeriesBooks(self.series_id, {
        page = math.max(0, self.page - 1),
        size = req_page_size,
    }, function(ok, data)
        done = true
        self:_untrackApiTask(task_id)
        if self._books_api_task_id == task_id then
            self._books_api_task_id = nil
        end
        if self._closed or gen ~= self._req_gen or req_seq ~= self._books_req_seq then
            return
        end
        self._books_req_in_flight = false
        self.loading = false
        if ok then
            self.last_error = nil
            self:_applyBooksResponse(data, gen, req_page_size)
        else
            self.last_error = tostring(data or "load_books_failed")
            self:_markDirty("ui")
        end
    end)
    if not done then
        self._books_api_task_id = task_id
        self:_trackApiTask(task_id)
    end
    return task_id
end

function DetailView:_maybeRefetchForPageSizeChange(gen)
    if self._closed or gen ~= self._req_gen then
        return false
    end
    local cur_ps = self.grid_layout and tonumber(self.grid_layout.page_size)
    local loaded_ps = tonumber(self._loaded_page_size)
    if not cur_ps or cur_ps < 1 or not loaded_ps or cur_ps == loaded_ps then
        return false
    end
    local total = math.max(
        tonumber(self.total_elements) or 0,
        tonumber(self.total_books_count) or 0,
        #self.books
    )
    if total <= math.min(cur_ps, loaded_ps) and #self.books <= cur_ps then
        return false
    end
    -- Header grew/shrank after async series/versions load; re-sync pagination so no volumes are clipped off-screen.
    self.total_pages = math.max(1, math.ceil(total / cur_ps))
    if self.page > self.total_pages then
        self.page = self.total_pages
    end
    if self._books_req_in_flight and self._books_api_task_id ~= nil then
        local pool = self:_getPool()
        if pool and type(pool.cancel) == "function" then
            pcall(pool.cancel, pool, self._books_api_task_id)
        end
        self:_untrackApiTask(self._books_api_task_id)
        self._books_api_task_id = nil
        self._books_req_in_flight = false
    end
    self:_cancelInFlightTasks({ covers_only = true })
    self:_freeAllCovers()
    self:_fetchBooksPage(gen)
    return true
end

function DetailView:load(opts)
    opts = type(opts) == "table" and opts or {}
    if self._closed then
        return false
    end
    self._loaded_once = true
    self._req_gen = self._req_gen + 1
    local gen = self._req_gen

    self:_cancelInFlightTasks()
    self:_freeAllCovers()

    if not self.api_client then
        return false
    end

    self.loading = true
    self.last_error = nil

    if type(self.api_client.getSeriesDetail) == "function" then
        local detail_done = false
        local detail_tid
        detail_tid = self.api_client:getSeriesDetail(self.series_id, function(ok, data)
            detail_done = true
            self:_untrackApiTask(detail_tid)
            if self._closed or gen ~= self._req_gen then
                return
            end
            if ok and type(data) == "table" then
                self.series = data
                self:rebuild()
                self:_maybeRefetchForPageSizeChange(gen)
                self:_markDirty("ui")
            end
        end)
        if not detail_done then
            self:_trackApiTask(detail_tid)
        end
    end

    if not opts.skip_versions and type(self.api_client.getSeriesVersions) == "function" then
        local ver_done = false
        local ver_tid
        ver_tid = self.api_client:getSeriesVersions(self.series_id, function(ok, data)
            ver_done = true
            self:_untrackApiTask(ver_tid)
            if self._closed or gen ~= self._req_gen then
                return
            end
            if ok then
                self.versions = Util.normalizeVersionsList(data)
                self:rebuild()
                self:_maybeRefetchForPageSizeChange(gen)
                self:_markDirty("ui")
            end
        end)
        if not ver_done then
            self:_trackApiTask(ver_tid)
        end
    end

    self:_fetchBooksPage(gen)
    return true
end

function DetailView:switchVersion(version_series_id)
    if self._closed or version_series_id == nil then
        return false
    end
    local target_id = tostring(version_series_id)
    if target_id == "" or target_id == self.series_id then
        return false
    end

    self._req_gen = self._req_gen + 1
    self:_cancelInFlightTasks()
    self:_freeAllCovers()

    self.series_id = target_id
    self.page = 1
    self.total_pages = 1
    self.total_elements = 0
    self.books = {}
    self._page_turns_since_full = 0

    self:rebuild()
    self:load({ skip_versions = true })
    return true
end

function DetailView:goToPage(page)
    if self._closed then
        return self.page
    end
    local max_page = math.max(1, self.total_pages)
    local target = math.floor(tonumber(page) or 1)
    if target < 1 then
        target = 1
    elseif target > max_page then
        target = max_page
    end

    self._req_gen = self._req_gen + 1
    local gen = self._req_gen
    self:_cancelInFlightTasks()
    self:_freeAllCovers()

    self.page = target
    self._page_turns_since_full = self._page_turns_since_full + 1
    local refresh_mode = "ui"
    if self.auto_full_refresh_pages > 0 and self._page_turns_since_full >= self.auto_full_refresh_pages then
        refresh_mode = "full"
        self._page_turns_since_full = 0
    end

    self:rebuild()
    self:_fetchBooksPage(gen)
    self:_markDirty(refresh_mode)
    return self.page
end

function DetailView:onNextPage()
    if self.page < self.total_pages then
        self:goToPage(self.page + 1)
    end
    return true
end

function DetailView:onPrevPage()
    if self.page > 1 then
        self:goToPage(self.page - 1)
    end
    return true
end

function DetailView:getFocusLayout()
    local rows = {}

    local top_row = {}
    if self._back_button then
        top_row[#top_row + 1] = self._back_button
    end
    if self._offline_button and self._offline_button.enabled ~= false then
        top_row[#top_row + 1] = self._offline_button
    end
    if self._continue_button then
        top_row[#top_row + 1] = self._continue_button
    end
    if #top_row > 0 then
        rows[#rows + 1] = top_row
    end

    if self._synopsis_button then
        rows[#rows + 1] = { self._synopsis_button }
    end

    if self.version_bar_mode == "chips" and #self._version_chips > 0 then
        local chip_row = {}
        for i = 1, #self._version_chips do
            chip_row[#chip_row + 1] = self._version_chips[i]
        end
        if #chip_row > 0 then
            rows[#rows + 1] = chip_row
        end
    elseif self.version_bar_mode == "modal" and self._version_modal_button then
        rows[#rows + 1] = { self._version_modal_button }
    end

    if self.grid and type(self.grid.getFocusLayout) == "function" then
        Util.appendNonEmptyRows(rows, self.grid:getFocusLayout())
    end

    if self.pager_bar then
        if type(self.pager_bar.getFocusLayout) == "function" then
            Util.appendNonEmptyRows(rows, self.pager_bar:getFocusLayout())
        elseif type(self.pager_bar.getFocusRow) == "function" then
            local row = self.pager_bar:getFocusRow()
            if type(row) == "table" and #row > 0 then
                Util.appendNonEmptyRows(rows, { row })
            end
        else
            local pager_row = {}
            local candidates = {
                self.pager_bar.prev_button,
                self.pager_bar.page_button or self.pager_bar.jump_button,
                self.pager_bar.next_button,
            }
            for i = 1, #candidates do
                local btn = candidates[i]
                if type(btn) == "table" and btn.enabled ~= false and btn.is_focusable ~= false then
                    pager_row[#pager_row + 1] = btn
                end
            end
            if #pager_row > 0 then
                rows[#rows + 1] = pager_row
            end
        end
    end

    return rows
end

function DetailView:onClose()
    if self._active_dialog and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self._active_dialog)
        self._active_dialog = nil
    end
    self:onCloseWidget()
    if self.ui_manager and type(self.ui_manager.close) == "function" then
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

-- Release all cover Blitbuffers and close DetailView when ReaderUI opens.
function DetailView:onShowingReader()
    if self._active_dialog and self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self._active_dialog)
        self._active_dialog = nil
    end
    self:onCloseWidget()
    if self.ui_manager and type(self.ui_manager.close) == "function" then
        pcall(self.ui_manager.close, self.ui_manager, self)
    end
    return true
end

function DetailView:onSuspend()
    if type(self._cover_retry_timers) == "table" then
        for timer_cb in pairs(self._cover_retry_timers) do
            self._cover_retry_timers[timer_cb] = nil
            if self.ui_manager and type(self.ui_manager.unschedule) == "function" then
                pcall(self.ui_manager.unschedule, self.ui_manager, timer_cb)
            end
        end
    end
    if self.grid then
        if self.grid.coalescer and type(self.grid.coalescer.cancel) == "function" then
            pcall(self.grid.coalescer.cancel, self.grid.coalescer)
        elseif self.grid._coalescer and type(self.grid._coalescer.cancel) == "function" then
            pcall(self.grid._coalescer.cancel, self.grid._coalescer)
        end
    end
    return nil
end

function DetailView:onCloseWidget()
    if self._closed then
        return
    end
    self._closed = true
    self._req_gen = self._req_gen + 1
    self:_cancelInFlightTasks()
    self:_freeAllCovers()
    self:_freeTransientHeader()
end

return DetailView
