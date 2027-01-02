--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Catalog I/O, cover cache scheduling, navigation actions, and sub-view handoff
mixin attached onto `EinkShell` via `ShellCatalogIO.attach(EinkShell, deps)`:
- In-flight request cancellation, generation guard, and explicit Blitbuffer `:free()`;
- Item normalization, pagination parsing, offline provider, and `runWhenConnected` reconnect;
- 5-Tab + library data fetching and cloud settings pull;
- Hidden disk cover cache under `Storage.getCoverCachePath` (`cache/covers/`, NEVER `/tmp`),
  bounded HTTP 503/empty-body retries, and `ImagePipeline.decodeCoverFile` decoding;
- Filter/search/paging/drill-down actions, modal pickers, `DetailView`, `SettingsView`,
  and `NativeEpubBridge` / `StreamReader` handoff.
--]]--

-- INVARIANT(§1.1, §1.3, §1.4, §1.6)

local ShellFallbacks = require("ui/shell_fallbacks")

local ShellCatalogIO = {}

function ShellCatalogIO.attach(EinkShell, deps)
    local H = (type(deps) == "table" and deps.H) or ShellFallbacks.H
    local _ = (type(deps) == "table" and type(deps.gettext) == "function" and deps.gettext) or H.resolveGettext()

    -- ========================================================================
    -- Cloud Settings Pull
    -- ========================================================================

    function EinkShell:_maybePullCloudSettings(is_initial_enter)
        if self._cloud_settings_pulled or self._closed or self.is_offline then
            return false
        end
        if self.skip_initial_cloud_pull == true then
            self.skip_initial_cloud_pull = false
            if is_initial_enter then
                return false
            end
        end
        if type(self.plugin) == "table" then
            if self.plugin._cloud_sync_in_flight == true then
                return false
            end
            if self.plugin._cloud_sync_done == true then
                local synced_url = self.plugin._cloud_sync_server_url
                local cur_url = self.auth and self.auth.server_url or ""
                if synced_url == nil or synced_url == cur_url then
                    return false
                end
            end
        end
        if not self:_hasValidAuth() or not self.api_client then
            return false
        end
        local ReaderSettings = self.reader_settings_class or H.safeRequire("reader/reader_settings")
        if type(ReaderSettings) ~= "table" or type(ReaderSettings.new) ~= "function" then
            return false
        end
        self._cloud_settings_pulled = true
        local sync_in_progress = true
        local ok = pcall(function()
            local rs = ReaderSettings.new({
                api_client = self.api_client,
                storage = self._storage,
                storage_opts = self.storage_opts,
                device_id = self.device_id,
                device = self:_getDevice(),
                screen = self:_getScreen(),
                ui_manager = self:_getUIManager(),
            })
            if type(rs) == "table" and type(rs.pullFromCloud) == "function" then
                rs:pullFromCloud(function(pull_ok)
                    if not pull_ok or self._closed then
                        return
                    end
                    local prev_density = self.grid_density
                    local prev_scale = self.text_scale
                    local prev_refresh = self.shelf_full_refresh_every
                    local prev_theme_mode = self.theme_mode
                    local prev_lang = self.language_mode
                    local prev_page_size = self.grid_layout and self.grid_layout.page_size or nil
                    self:_loadConfigAndPrefs()
                    local theme_changed = (self.theme_mode ~= prev_theme_mode)
                    local lang_changed = (self.language_mode ~= prev_lang)
                    if theme_changed and self._theme and type(self._theme.setThemeMode) == "function" then
                        self._theme.setThemeMode(self.theme_mode, self:_getScreen())
                    end
                    if self._embedded_settings then
                        if type(self._embedded_settings.reloadConfig) == "function" then
                            self._embedded_settings:reloadConfig()
                        end
                        if type(self._embedded_settings.rebuild) == "function" then
                            self._embedded_settings:rebuild()
                        end
                    end
                    local layout_changed = (
                        self.grid_density ~= prev_density
                        or self.text_scale ~= prev_scale
                        or self.shelf_full_refresh_every ~= prev_refresh
                    )
                    if self.mode == "shelf" and (layout_changed or theme_changed or lang_changed) then
                        self:_computeGridLayout()
                        local need_cover_rebind = false
                        if layout_changed or lang_changed then
                            if layout_changed then
                                self:_freeAllCovers()
                                self.grid = nil
                            elseif self.active_tab ~= "settings"
                                and type(self.items) == "table" and #self.items > 0 then
                                if type(self._refreshItemBadges) == "function" then
                                    self:_refreshItemBadges()
                                end
                                if self.grid and type(self.grid.setItems) == "function" then
                                    self.grid:setItems(self.items, self.grid_layout)
                                end
                                need_cover_rebind = true
                            end
                            self.pager_bar = nil
                        end
                        self:_rebuildShelfUI()
                        if need_cover_rebind and type(self._scheduleCoversForItems) == "function" then
                            self:_scheduleCoversForItems(self.items, self._request_gen, self.is_offline)
                        end
                        if layout_changed
                            and not (is_initial_enter and sync_in_progress)
                            and prev_page_size ~= (self.grid_layout and self.grid_layout.page_size) then
                            self.ui_page = 1
                            self:loadCurrentTab()
                            if theme_changed or lang_changed then
                                self:_setDirty("full")
                            end
                        else
                            self:_setDirty((theme_changed or lang_changed) and "full" or "ui")
                        end
                    elseif theme_changed or lang_changed then
                        self:rebuild()
                        self:_setDirty("full")
                    elseif self.mode == "shelf" and self.active_tab == "settings" and self._embedded_settings then
                        self:_setDirty("ui")
                    end
                end)
            end
        end)
        sync_in_progress = false
        return ok
    end

    -- ========================================================================
    -- In-Flight Request Cancellation & Blitbuffer Cleanup
    -- ========================================================================

    function EinkShell:_freeAllCovers()
        -- Explicitly free all Blitbuffers on navigation, tab switch, and close.
        if self.grid and type(self.grid.freeCovers) == "function" then
            pcall(self.grid.freeCovers, self.grid)
        end
    end

    function EinkShell:cancelInFlightRequests()
        self._request_gen = self._request_gen + 1
        local pool = self.api_client and self.api_client.pool or nil
        local has_cancel = type(pool) == "table" and type(pool.cancel) == "function"

        if self._active_list_task_id ~= nil then
            if has_cancel then
                pcall(pool.cancel, pool, self._active_list_task_id)
            end
            self._active_list_task_id = nil
        end

        local task_ids = {}
        for tid in pairs(self._inflight_cover_tasks) do
            task_ids[#task_ids + 1] = tid
        end
        self._inflight_cover_tasks = {}
        self._inflight_cover_paths = {}
        if has_cancel then
            for i = 1, #task_ids do
                pcall(pool.cancel, pool, task_ids[i])
            end
        end

        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.unschedule) == "function" then
            for timer_cb in pairs(self._pending_retry_timers) do
                pcall(ui_mgr.unschedule, ui_mgr, timer_cb)
            end
        end
        self._pending_retry_timers = {}
        return self._request_gen
    end

    -- ========================================================================
    -- Item Normalization & Pagination Parsing
    -- ========================================================================

    function EinkShell:_normalizeItem(raw, default_kind)
        if type(raw) ~= "table" then
            return nil
        end
        local kind = raw.kind or default_kind or "series"
        local id_val = raw.id or raw.seriesId or raw.bookId or raw.collectionId or raw.readListId or ""
        local id = tostring(id_val)

        local meta = type(raw.metadata) == "table" and raw.metadata or nil
        local title = (meta and type(meta.title) == "string" and meta.title ~= "" and meta.title)
            or (type(raw.title) == "string" and raw.title ~= "" and raw.title)
            or (type(raw.name) == "string" and raw.name ~= "" and raw.name)
            or (type(raw.seriesTitle) == "string" and raw.seriesTitle ~= "" and raw.seriesTitle)
            or id

        local badge = ""
        if type(self._theme.formatItemBadge) == "function" then
            local ok_b, formatted = pcall(self._theme.formatItemBadge, raw)
            if ok_b and type(formatted) == "string" then
                badge = formatted
            end
        end
        if badge == "" and kind == "collection" and type(raw.seriesIds) == "table" then
            badge = string.format(_("%d部"), #raw.seriesIds)
        elseif badge == "" and kind == "readlist" and type(raw.bookIds) == "table" then
            badge = string.format(_("%d卷"), #raw.bookIds)
        end

        local thumb_kind = raw.thumbnail_kind
        local thumb_id = raw.thumbnail_id
        if not thumb_kind or not thumb_id then
            if kind == "series" then
                thumb_kind = "series"
                thumb_id = id
            elseif kind == "book" then
                thumb_kind = "book"
                thumb_id = id
            elseif kind == "collection" then
                local sid = raw.coverSeriesId or raw.cover_series_id
                    or (type(raw.seriesIds) == "table" and raw.seriesIds[1])
                local bid = raw.coverBookId or raw.cover_book_id
                if sid ~= nil and tostring(sid) ~= "" then
                    thumb_kind = "series"
                    thumb_id = tostring(sid)
                elseif bid ~= nil and tostring(bid) ~= "" then
                    thumb_kind = "book"
                    thumb_id = tostring(bid)
                end
            elseif kind == "readlist" then
                local bid = raw.coverBookId or raw.cover_book_id
                    or (type(raw.bookIds) == "table" and raw.bookIds[1])
                local sid = raw.coverSeriesId or raw.cover_series_id
                if bid ~= nil and tostring(bid) ~= "" then
                    thumb_kind = "book"
                    thumb_id = tostring(bid)
                elseif sid ~= nil and tostring(sid) ~= "" then
                    thumb_kind = "series"
                    thumb_id = tostring(sid)
                end
            end
        end

        return {
            id = id,
            kind = kind,
            title = title,
            badge = badge,
            thumbnail_kind = thumb_kind,
            thumbnail_id = thumb_id,
            local_state = raw.local_state or "none",
            cover_key = id,
            key = id,
            raw = raw,
        }
    end

    function EinkShell:_parsePagePayload(data, default_kind, page_size)
        local raw_list = {}
        local total_pages = 1
        local total_elements = 0

        if type(data) == "table" and type(data.content) == "table" then
            raw_list = data.content
            total_elements = tonumber(data.totalElements or data.total_elements) or #raw_list
            local tp = tonumber(data.totalPages or data.total_pages)
            if tp then
                total_pages = math.max(1, math.floor(tp))
            else
                total_pages = math.max(1, math.ceil(total_elements / math.max(1, page_size)))
            end
        elseif type(data) == "table" then
            local is_arr, arr_len = H.isContiguousArray(data)
            if is_arr then
                total_elements = arr_len
                if arr_len > page_size then
                    total_pages = math.max(1, math.ceil(arr_len / math.max(1, page_size)))
                    local start_idx = (self.ui_page - 1) * page_size + 1
                    local end_idx = math.min(arr_len, start_idx + page_size - 1)
                    for i = start_idx, end_idx do
                        raw_list[#raw_list + 1] = data[i]
                    end
                else
                    raw_list = data
                    total_pages = math.max(1, self.ui_page)
                end
            end
        end

        local normalized = {}
        for i = 1, #raw_list do
            local item = self:_normalizeItem(raw_list[i], default_kind)
            if item then
                normalized[#normalized + 1] = item
            end
        end
        return normalized, total_pages, total_elements
    end

    -- ========================================================================
    -- Offline Shelf Provider & Network Reconnect
    -- ========================================================================

    function EinkShell:_loadOfflineShelf()
        local gen = self:cancelInFlightRequests()
        self:_freeAllCovers()
        self.is_offline = true
        local page_size = self.grid_layout.page_size
        local provided = {}

        -- Private offline store (UD-05): NEVER scan KOReader local book directories.
        if type(self.offline_shelf_provider) == "function" then
            local ok, res = pcall(self.offline_shelf_provider, {
                tab = self.active_tab,
                home_mode = self.home_mode,
                page = self.ui_page,
                page_size = page_size,
            })
            if ok and type(res) == "table" then
                provided = res
            end
        else
            local OfflineStore = H.safeRequire("offline/offline_store")
            local scope_key = type(self._resolveOfflineScopeKey) == "function" and self:_resolveOfflineScopeKey() or nil
            if type(OfflineStore) == "table" and type(OfflineStore.buildOfflineShelfPayload) == "function"
                and type(scope_key) == "string" and scope_key ~= "" then
                local ok_off, off_items = pcall(OfflineStore.buildOfflineShelfPayload, scope_key, self.storage_opts)
                if ok_off and type(off_items) == "table" then
                    provided = off_items
                end
            end
        end

        local items, total_pages, total_elements = self:_parsePagePayload(provided, "book", page_size)
        self.items = items
        self.total_pages = total_pages
        self.total_elements = total_elements
        self.status_message = (#items == 0) and _("当前离线 · 连接 Wi-Fi 后可刷新在线书库") or nil

        self:_computeGridLayout()
        local grid = self:_ensureGrid()
        grid:setItems(self.items, self.grid_layout)
        self:_rebuildShelfUI()
        self:_setDirty(self:_consumeRefreshMode("ui"))
        self:_scheduleCoversForItems(self.items, gen, true)
    end

    function EinkShell:reconnectAndRefresh(cb)
        local function onConnected()
            if self._closed then
                return
            end
            self.is_offline = false
            self.status_message = nil
            self:_computeGridLayout()
            self:_rebuildShelfUI()
            self:loadLibraries()
            self:_maybePullCloudSettings(true)
            if self.api_client and type(self.api_client.flushProgressOutbox) == "function" and self._storage then
                if type(self._resolveOfflineScopeKey) == "function" then
                    self:_resolveOfflineScopeKey()
                end
                pcall(self.api_client.flushProgressOutbox, self.api_client, self._storage, self.storage_opts)
            end
            self:loadCurrentTab()
            if type(cb) == "function" then
                cb(true)
            end
        end

        -- Strictly wake network via HttpWorker.runWhenConnected (never runWhenOnline).
        if self._http_worker and type(self._http_worker.runWhenConnected) == "function" then
            self._http_worker.runWhenConnected(onConnected, { _network_mgr = self.network_mgr })
        else
            local net_mgr = self:_getNetworkMgr()
            if net_mgr and type(net_mgr.runWhenConnected) == "function" then
                net_mgr:runWhenConnected(onConnected)
            else
                onConnected()
            end
        end
    end

    function EinkShell:onNetworkConnected()
        if self.mode == "shelf" and self.is_offline and not self._closed then
            self.is_offline = false
            self.status_message = nil
            self:_computeGridLayout()
            self:_rebuildShelfUI()
            self:loadLibraries()
            self:_maybePullCloudSettings(true)
            if self.api_client and type(self.api_client.flushProgressOutbox) == "function" and self._storage then
                if type(self._resolveOfflineScopeKey) == "function" then
                    self:_resolveOfflineScopeKey()
                end
                pcall(self.api_client.flushProgressOutbox, self.api_client, self._storage, self.storage_opts)
            end
            self:loadCurrentTab()
        end
    end

    -- ========================================================================
    -- Online Data Fetching (5 Tabs + Libraries)
    -- ========================================================================

    function EinkShell:loadLibraries(cb)
        if not self.api_client or type(self.api_client.listLibraries) ~= "function" then
            return nil
        end
        return self.api_client:listLibraries(function(ok, data)
            if self._closed then
                return
            end
            if ok and type(data) == "table" then
                if type(data.content) == "table" then
                    self.libraries = data.content
                else
                    self.libraries = data
                end
                -- If a restored selected_library_id no longer exists on server, fall back to "all" (nil) cleanly.
                if self.selected_library_id ~= nil and self.selected_library_id ~= "" then
                    local found = false
                    for i = 1, #self.libraries do
                        local lib = self.libraries[i]
                        if type(lib) == "table" and tostring(lib.id) == tostring(self.selected_library_id) then
                            found = true
                            break
                        end
                    end
                    if not found then
                        self.selected_library_id = nil
                        self:_persistShelfState()
                        if self.mode == "shelf" and self.active_tab == "library" then
                            self.ui_page = 1
                            self:loadCurrentTab()
                        end
                    end
                end
            end
            if type(cb) == "function" then
                cb(ok, self.libraries)
            end
        end)
    end

    function EinkShell:_applyLoadedPage(gen, ok, data, default_kind)
        if self._closed or gen ~= self._request_gen then
            return
        end
        self._active_list_task_id = nil
        local page_size = self.grid_layout.page_size

        if not ok then
            self.items = {}
            self.total_pages = math.max(1, self.ui_page)
            self.total_elements = 0
            self.status_message = _("加载失败：") .. tostring(data or "network_error")
            local grid = self:_ensureGrid()
            grid:setItems(self.items, self.grid_layout)
            self:_rebuildShelfUI()
            self:_setDirty(self:_consumeRefreshMode("ui"))
            return
        end

        local items, total_pages, total_elements = self:_parsePagePayload(data, default_kind, page_size)
        self.items = items
        self.total_pages = total_pages
        self.total_elements = total_elements
        if self.ui_page > self.total_pages then
            self.ui_page = self.total_pages
        end
        self.status_message = (#items == 0) and _("暂无内容") or nil

        local grid = self:_ensureGrid()
        grid:setItems(self.items, self.grid_layout)
        self:_rebuildShelfUI()
        self:_setDirty(self:_consumeRefreshMode("ui"))
        self:_scheduleCoversForItems(self.items, gen, false)
    end

    function EinkShell:loadCurrentTab()
        if self.mode ~= "shelf" or self._closed then
            return nil
        end
        if self.active_tab == "settings" then
            self:cancelInFlightRequests()
            self:_freeAllCovers()
            if self._embedded_settings then
                if type(self._embedded_settings.reloadConfig) == "function" then
                    self._embedded_settings:reloadConfig()
                end
                if type(self._embedded_settings.rebuild) == "function" then
                    self._embedded_settings:rebuild()
                end
            end
            self:_rebuildShelfUI()
            self:_setDirty(self:_consumeRefreshMode("ui"))
            return nil
        end
        if self.is_offline then
            self:_loadOfflineShelf()
            return nil
        end

        local gen = self:cancelInFlightRequests()
        self:_freeAllCovers()

        local client = self.api_client
        if not client then
            self.status_message = _("网络客户端未初始化")
            self:_rebuildShelfUI()
            self:_setDirty(self:_consumeRefreshMode("ui"))
            return nil
        end

        local page_size = self.grid_layout.page_size
        local api_page = math.max(0, self.ui_page - 1)
        local did_sync_render = false
        local default_kind = "series"

        local function onDone(ok, data)
            did_sync_render = true
            self:_applyLoadedPage(gen, ok, data, default_kind)
        end

        local task_id = nil
        if self.active_tab == "home" then
            if self.home_mode == "continue" then
                default_kind = "book"
                task_id = client:listContinueReading({
                    page = api_page,
                    size = page_size,
                }, onDone)
            else
                default_kind = "series"
                task_id = client:listBookshelfSeries({
                    sort = "createdDate,desc",
                    page = api_page,
                    size = page_size,
                }, onDone)
            end
        elseif self.active_tab == "library" then
            default_kind = "series"
            local params = {
                sort = self.sort_key,
                page = api_page,
                size = page_size,
            }
            if self.selected_library_id and self.selected_library_id ~= "" then
                params.library_id = self.selected_library_id
            end
            if self.merge_bangumi == true then
                params.merge_bangumi = 1
            end
            if self.search_query ~= "" then
                params.search = self.search_query
            end
            task_id = client:listBookshelfSeries(params, onDone)
        elseif self.active_tab == "collections" then
            if self.active_collection ~= nil then
                default_kind = "series"
                task_id = client:listCollectionSeries(self.active_collection.id, {
                    page = api_page,
                    size = page_size,
                }, onDone)
            else
                default_kind = "collection"
                task_id = client:listCollections({
                    page = api_page,
                    size = page_size,
                }, onDone)
            end
        elseif self.active_tab == "readlists" then
            if self.active_readlist ~= nil then
                default_kind = "book"
                task_id = client:listReadListBooks(self.active_readlist.id, {
                    page = api_page,
                    size = page_size,
                }, onDone)
            else
                default_kind = "readlist"
                task_id = client:listReadLists({
                    page = api_page,
                    size = page_size,
                }, onDone)
            end
        elseif self.active_tab == "history" then
            default_kind = "book"
            task_id = client:listHistory({
                page = api_page,
                size = page_size,
            }, onDone)
        end

        if not did_sync_render then
            self._active_list_task_id = task_id
            self.status_message = _("正在加载…")
            self:_rebuildShelfUI()
            self:_setDirty(self:_consumeRefreshMode("ui"))
        end
        return task_id
    end

    -- ========================================================================
    -- Cold Cover Cache Scheduling, Cancellation, Retry & Blitbuffer Decoding
    -- ========================================================================

    function EinkShell:_decodeCoverFile(cache_path, item)
        local cw = self.grid_layout and self.grid_layout.cover_w or 240
        local ch = self.grid_layout and self.grid_layout.cover_h or 340
        if type(self.decode_cover_fn) == "function" then
            local ok, bb = pcall(self.decode_cover_fn, cache_path, item, self.grid_layout)
            if ok then
                return bb
            end
            return nil
        end
        -- Route cover decoding through ImagePipeline first: handles Adobe YCCK/CMYK JPEGs
        -- natively without hitting KOReader ffi/mupdf.lua's Kobo 32bpp BGR over-read SIGSEGV,
        -- avoids MuPDF malformed-WebP crashes, and works on Android monolithic builds.
        local ImagePipeline = H.safeRequire("reader/image_pipeline")
        if ImagePipeline and type(ImagePipeline.decodeCoverFile) == "function" then
            local ok, bb = pcall(ImagePipeline.decodeCoverFile, cache_path, cw, ch)
            if ok and type(bb) ~= "nil" then
                return bb
            end
            return nil
        end
        local RenderImage = H.safeRequire("ui/renderimage")
        if RenderImage and type(RenderImage.renderImageFile) == "function" then
            local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, cache_path, false, cw, ch)
            if ok then
                return bb
            end
        end
        return nil
    end

    function EinkShell:_decodeAndApplyCover(item, cache_path, gen)
        if self._closed or gen ~= self._request_gen then
            return false
        end
        local bb = self:_decodeCoverFile(cache_path, item)
        if not bb then
            return false
        end
        if self._closed or gen ~= self._request_gen or not self.grid then
            H.safeFreeBlitbuffer(bb)
            return false
        end
        local applied = self.grid:setCoverBlitbuffer(item.cover_key or item.id, bb)
        if applied == false then
            H.safeFreeBlitbuffer(bb)
            return false
        end
        return true
    end

    function EinkShell:_onCoverDirtyFlush(rect)
        if self._closed then
            return
        end
        self:_setDirty("ui", rect)
    end

    function EinkShell:_buildCoverRequestHeaders()
        local client = self.api_client
        if client and type(client._buildHeaders) == "function" then
            return client:_buildHeaders({ Accept = "image/*, */*" })
        end
        local headers = { Accept = "image/*, */*" }
        if client and type(client.api_key) == "string" and client.api_key ~= "" then
            headers["X-API-Key"] = client.api_key
        end
        if client and type(client.device_id) == "string" and client.device_id ~= "" then
            headers["X-FK115-Device-Id"] = client.device_id
        end
        if self._http_worker and type(self._http_worker.stripForbiddenHeaders) == "function" then
            return self._http_worker.stripForbiddenHeaders(headers)
        end
        return headers
    end

    function EinkShell:_scheduleCoverRetry(item_or_items, cache_path, gen, attempt)
        if self._closed or gen ~= self._request_gen then
            return false
        end
        if attempt >= self._cover_retry_max then
            return false
        end
        local delay = self._cover_retry_delays[attempt + 1]
            or self._cover_retry_delays[#self._cover_retry_delays]
            or 1.0
        local ui_mgr = self:_getUIManager()
        if ui_mgr and type(ui_mgr.scheduleIn) == "function" then
            local timer_cb
            timer_cb = function()
                self._pending_retry_timers[timer_cb] = nil
                if self._closed or gen ~= self._request_gen then
                    return
                end
                self:_fetchCoverToCache(item_or_items, cache_path, gen, attempt + 1)
            end
            self._pending_retry_timers[timer_cb] = true
            ui_mgr:scheduleIn(delay, timer_cb)
            return true
        end
        return false
    end

    function EinkShell:_fetchCoverToCache(item_or_items, cache_path, gen, attempt)
        if self._closed or gen ~= self._request_gen then
            return nil
        end
        local items_list = {}
        if type(item_or_items) == "table" then
            if item_or_items.thumbnail_kind ~= nil or item_or_items.id ~= nil then
                items_list[1] = item_or_items
            else
                for i = 1, #item_or_items do
                    if type(item_or_items[i]) == "table" then
                        items_list[#items_list + 1] = item_or_items[i]
                    end
                end
            end
        end
        local primary = items_list[1]
        if not primary then
            return nil
        end

        self._inflight_cover_paths = self._inflight_cover_paths or {}
        local existing = self._inflight_cover_paths[cache_path]
        if type(existing) == "table" and existing.gen == gen then
            for i = 1, #items_list do
                local cand = items_list[i]
                local seen = false
                for j = 1, #existing.items do
                    if existing.items[j] == cand then
                        seen = true
                        break
                    end
                end
                if not seen then
                    existing.items[#existing.items + 1] = cand
                end
            end
            return existing.task_id
        end

        local client = self.api_client
        if not client or type(client.buildThumbnailUrl) ~= "function"
            or type(client.pool) ~= "table" or type(client.pool.enqueue) ~= "function"
        then
            return nil
        end

        local url = client:buildThumbnailUrl(primary.thumbnail_kind, primary.thumbnail_id)
        if type(url) ~= "string" or url == "" then
            return nil
        end

        -- Ensure hidden cache/covers/ zone exists before streaming sink write.
        if self._storage and type(self._storage.ensureZones) == "function" then
            pcall(self._storage.ensureZones, self.storage_opts)
        end

        local entry = {
            gen = gen,
            items = items_list,
            task_id = nil,
        }
        self._inflight_cover_paths[cache_path] = entry

        local prefetch_lane = (self._http_worker and self._http_worker.LANE_PREFETCH) or "prefetch"
        local task_id_box = { id = nil }
        local finished_sync = false

        local task_id = client.pool:enqueue({
            url = url,
            method = "GET",
            headers = self:_buildCoverRequestHeaders(),
            lane = prefetch_lane,
            sink_path = cache_path,
            insecure_tls = client.insecure_tls == true,
            custom_cafile = client.custom_cafile,
        }, function(res)
            finished_sync = true
            if task_id_box.id ~= nil then
                self._inflight_cover_tasks[task_id_box.id] = nil
            end
            if self._inflight_cover_paths and self._inflight_cover_paths[cache_path] == entry then
                self._inflight_cover_paths[cache_path] = nil
            end
            res = type(res) == "table" and res or { ok = false, status = nil }

            -- Reject late callbacks after page turn / tab switch / close before any Blitbuffer decode.
            if self._closed or gen ~= self._request_gen then
                if res.ok and H.fileSize(cache_path) == 0 then
                    os.remove(cache_path)
                end
                return
            end

            if res.status == 503 then
                os.remove(cache_path)
                self:_scheduleCoverRetry(entry.items, cache_path, gen, attempt)
                return
            end

            if not res.ok then
                return
            end

            local disk_size = H.fileSize(cache_path)
            if disk_size == 0 and type(res.body) == "string" and #res.body > 0 then
                if self._storage and type(self._storage.atomicWriteFile) == "function" then
                    local wrote = self._storage.atomicWriteFile(cache_path, res.body, self.storage_opts)
                    if wrote then
                        disk_size = #res.body
                    end
                else
                    local fh = io.open(cache_path, "wb")
                    if fh then
                        fh:write(res.body)
                        fh:close()
                        disk_size = #res.body
                    end
                end
            end

            if disk_size <= 0 then
                os.remove(cache_path)
                self:_scheduleCoverRetry(entry.items, cache_path, gen, attempt)
                return
            end

            -- Enforce 32 MiB bounded LRU disk cover cache ceiling.
            if self._storage and type(self._storage.pruneCoverCache) == "function" then
                pcall(self._storage.pruneCoverCache, self.storage_opts)
            end

            for i = 1, #entry.items do
                self:_decodeAndApplyCover(entry.items[i], cache_path, gen)
            end
        end)

        task_id_box.id = task_id
        entry.task_id = task_id
        if finished_sync then
            if self._inflight_cover_paths and self._inflight_cover_paths[cache_path] == entry then
                self._inflight_cover_paths[cache_path] = nil
            end
        elseif task_id ~= nil and gen == self._request_gen and not self._closed then
            self._inflight_cover_tasks[task_id] = true
        end
        return task_id
    end

    function EinkShell:_scheduleCoversForItems(items, gen, disk_only)
        if self._closed or gen ~= self._request_gen or type(items) ~= "table" then
            return
        end
        if not self._storage or type(self._storage.getCoverCachePath) ~= "function" then
            return
        end

        for i = 1, #items do
            if self._closed or gen ~= self._request_gen then
                break
            end
            local item = items[i]
            local offline_cover = type(item.raw) == "table" and item.raw.offline_cover_path or nil
            if type(offline_cover) == "string" and offline_cover ~= "" and H.fileSize(offline_cover) > 0 then
                self:_decodeAndApplyCover(item, offline_cover, gen)
            elseif item.thumbnail_kind and item.thumbnail_id then
                -- Cover disk cache MUST live under Storage hidden cache/covers/, NEVER /tmp.
                local ok_path, cache_path = pcall(
                    self._storage.getCoverCachePath,
                    item.thumbnail_kind,
                    item.thumbnail_id,
                    self.storage_opts
                )
                if ok_path and type(cache_path) == "string" and cache_path ~= "" then
                    if H.fileSize(cache_path) > 0 then
                        if self:_decodeAndApplyCover(item, cache_path, gen)
                            and self._storage and type(self._storage.touchCoverCache) == "function" then
                            pcall(self._storage.touchCoverCache, cache_path)
                        end
                    elseif not disk_only then
                        self:_fetchCoverToCache(item, cache_path, gen, 0)
                    end
                end
            end
        end
    end

    -- ========================================================================
    -- User Actions: Tabs, Home Modes, Library Filters, Search, Paging, Drill-Down
    -- ========================================================================

    function EinkShell:switchTab(tab_id)
        local valid = false
        for i = 1, #EinkShell.TABS do
            if EinkShell.TABS[i] == tab_id then
                valid = true
                break
            end
        end
        if not valid then
            return false
        end
        if self.active_tab == tab_id then
            -- Tapping active collections/readlists tab at L2 pops back to L1.
            if tab_id == "collections" and self.active_collection ~= nil then
                return self:leaveCollection()
            end
            if tab_id == "readlists" and self.active_readlist ~= nil then
                return self:leaveReadList()
            end
            return false
        end

        self.active_tab = tab_id
        self.ui_page = 1
        self.total_pages = 1
        if tab_id ~= "collections" then
            self.active_collection = nil
        end
        if tab_id ~= "readlists" then
            self.active_readlist = nil
        end
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:setHomeMode(mode)
        local next_mode = (mode == "continue") and "continue" or "recent"
        if self.active_tab == "home" and self.home_mode == next_mode then
            return false
        end
        self.active_tab = "home"
        self.home_mode = next_mode
        self.ui_page = 1
        self:_persistShelfState()
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:setLibraryFilter(library_id)
        local norm_id = (library_id ~= nil and tostring(library_id) ~= "" and tostring(library_id) ~= "all")
            and tostring(library_id) or nil
        if self.selected_library_id == norm_id and self.active_tab == "library" then
            return false
        end
        self.active_tab = "library"
        self.selected_library_id = norm_id
        self.ui_page = 1
        self:_persistShelfState()
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:setSortKey(sort_key)
        local valid = false
        for i = 1, #EinkShell.SORT_OPTIONS do
            if EinkShell.SORT_OPTIONS[i].key == sort_key then
                valid = true
                break
            end
        end
        if not valid then
            return false
        end
        if self.sort_key == sort_key and self.active_tab == "library" then
            return false
        end
        self.active_tab = "library"
        self.sort_key = sort_key
        self.ui_page = 1
        self:_persistShelfState()
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:toggleMergeBangumi(enabled)
        local next_val
        if type(enabled) == "boolean" then
            next_val = enabled
        else
            next_val = not self.merge_bangumi
        end
        self.active_tab = "library"
        self.merge_bangumi = next_val
        self.ui_page = 1
        self:_persistShelfState()
        self:_recordPageTurn()
        self:loadCurrentTab()
        return self.merge_bangumi
    end

    function EinkShell:applySearch(query)
        local clean = H.trim(query)
        self.search_query = clean
        self.active_tab = "library"
        self.ui_page = 1
        self:_recordPageTurn()
        self:loadCurrentTab()
        return clean
    end

    function EinkShell:clearSearch()
        if self.search_query == "" then
            return false
        end
        self.search_query = ""
        self.ui_page = 1
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:openCollection(collection_item)
        if type(collection_item) ~= "table" or not collection_item.id then
            return false
        end
        self._collections_l1_page = self.ui_page
        self.active_tab = "collections"
        self.active_collection = {
            id = tostring(collection_item.id),
            name = collection_item.title or collection_item.name or tostring(collection_item.id),
            raw = collection_item.raw or collection_item,
        }
        self.ui_page = 1
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:leaveCollection()
        if self.active_collection == nil then
            return false
        end
        self.active_collection = nil
        self.active_tab = "collections"
        self.ui_page = math.max(1, self._collections_l1_page or 1)
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:openReadList(readlist_item)
        if type(readlist_item) ~= "table" or not readlist_item.id then
            return false
        end
        self._readlists_l1_page = self.ui_page
        self.active_tab = "readlists"
        self.active_readlist = {
            id = tostring(readlist_item.id),
            name = readlist_item.title or readlist_item.name or tostring(readlist_item.id),
            raw = readlist_item.raw or readlist_item,
        }
        self.ui_page = 1
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:leaveReadList()
        if self.active_readlist == nil then
            return false
        end
        self.active_readlist = nil
        self.active_tab = "readlists"
        self.ui_page = math.max(1, self._readlists_l1_page or 1)
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:prevPage()
        if self.ui_page <= 1 then
            return false
        end
        self.ui_page = self.ui_page - 1
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:nextPage()
        if self.ui_page >= self.total_pages then
            return false
        end
        self.ui_page = self.ui_page + 1
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    function EinkShell:jumpToPage(target_page)
        local p = tonumber(target_page)
        if not p then
            return false
        end
        p = math.max(1, math.min(self.total_pages, math.floor(p)))
        if p == self.ui_page then
            return false
        end
        self.ui_page = p
        self:_recordPageTurn()
        self:loadCurrentTab()
        return true
    end

    -- ========================================================================
    -- Dialog Pickers & Sub-Views (DetailView, SettingsView, Reader Handoff)
    -- ========================================================================

    function EinkShell:_captureVisualSnapshot()
        local scr = self:_getScreen()
        local metrics = self._theme.getScreenMetrics(scr)
        local w = metrics and (metrics.width or metrics.w) or 0
        local h = metrics and (metrics.height or metrics.h) or 0
        local pol = (self._theme and type(self._theme.getPolarity) == "function")
            and self._theme.getPolarity(scr) or nil
        return {
            w = w,
            h = h,
            want_dark_ui = pol and pol.want_dark_ui == true or false,
            sw_dark_ui = pol and pol.sw_dark_ui == true or false,
            host_night_mode = pol and pol.host_night_mode == true or false,
        }
    end

    function EinkShell:_refreshAfterSubViewReturn(snap)
        if self._closed then
            return
        end
        if self._embedded_settings then
            if type(self._embedded_settings.reloadConfig) == "function" then
                self._embedded_settings:reloadConfig()
            end
            if type(self._embedded_settings.rebuild) == "function" then
                self._embedded_settings:rebuild()
            end
        end
        local cur = self:_captureVisualSnapshot()
        local changed = type(snap) == "table" and (
            cur.w ~= snap.w
            or cur.h ~= snap.h
            or cur.want_dark_ui ~= snap.want_dark_ui
            or cur.sw_dark_ui ~= snap.sw_dark_ui
            or cur.host_night_mode ~= snap.host_night_mode
        )
        if changed then
            self:rebuild()
            self:_setDirty("full")
        else
            self:_setDirty("ui")
        end
    end

    function EinkShell:openLibraryPicker()
        local choices = {
            {
                label = _("全部书库"),
                text = _("全部书库"),
                value = "",
                selected = (self.selected_library_id == nil),
            },
        }
        for i = 1, #self.libraries do
            local lib = self.libraries[i]
            local lid = tostring(lib.id or "")
            local lname = lib.name or lib.title or lid
            choices[#choices + 1] = {
                label = lname,
                text = lname,
                value = lid,
                selected = (self.selected_library_id == lid),
            }
        end
        return self._modal.showChoiceDialog({
            title = _("选择书库"),
            choices = choices,
            selected = self.selected_library_id or "",
            screen = self:_getScreen(),
            ui_manager = self.ui_manager,
            text_scale = self.text_scale,
            is_remote_enabled = function()
                return self:_isRemoteControlEnabled()
            end,
            on_select = function(choice)
                local val = type(choice) == "table" and (choice.value ~= nil and choice.value or choice.key) or choice
                self:setLibraryFilter(val)
            end,
        })
    end

    function EinkShell:openSortPicker()
        local choices = {}
        for i = 1, #EinkShell.SORT_OPTIONS do
            local opt = EinkShell.SORT_OPTIONS[i]
            local lbl = _(opt.label)
            choices[i] = {
                label = lbl,
                text = lbl,
                value = opt.key,
                key = opt.key,
                selected = (self.sort_key == opt.key),
            }
        end
        return self._modal.showChoiceDialog({
            title = _("排序方式"),
            choices = choices,
            selected = self.sort_key,
            screen = self:_getScreen(),
            ui_manager = self.ui_manager,
            text_scale = self.text_scale,
            is_remote_enabled = function()
                return self:_isRemoteControlEnabled()
            end,
            on_select = function(choice)
                local val = type(choice) == "table" and (choice.value or choice.key) or choice
                self:setSortKey(val)
            end,
        })
    end

    function EinkShell:openSearchDialog()
        return self._modal.showTextInputDialog({
            title = _("搜索书库"),
            input = self.search_query,
            value = self.search_query,
            text = self.search_query,
            input_hint = _("输入标题关键词（留空则清除搜索）"),
            hint = _("输入标题关键词（留空则清除搜索）"),
            screen = self:_getScreen(),
            ui_manager = self.ui_manager,
            text_scale = self.text_scale,
            on_confirm = function(val)
                self:applySearch(val)
            end,
        })
    end

    function EinkShell:openJumpPageDialog()
        local jumped = false
        local function handleJump(target_page)
            if jumped then
                return
            end
            jumped = true
            self:jumpToPage(target_page)
        end
        return self._modal.showJumpPageDialog({
            title = _("跳转到指定页"),
            page = self.ui_page,
            current_page = self.ui_page,
            total_pages = self.total_pages,
            screen = self:_getScreen(),
            ui_manager = self.ui_manager,
            text_scale = self.text_scale,
            on_confirm = handleJump,
            on_jump = handleJump,
        })
    end

    function EinkShell:_onGridItemSelect(item)
        if type(item) ~= "table" then
            return
        end
        if item.kind == "collection" then
            self:openCollection(item)
        elseif item.kind == "readlist" then
            self:openReadList(item)
        elseif item.kind == "series" then
            self:openSeriesDetail(item)
        elseif item.kind == "book" then
            self:openBook(item.raw or item, {
                item = item,
                tab = self.active_tab,
                source = "eink_shell",
            })
        end
    end

    function EinkShell:_onGridItemHold(item)
        if type(self.on_hold_item) == "function" then
            return self.on_hold_item(item)
        end
        if type(item) ~= "table" then
            return nil
        end
        local action_label = (item.kind == "book") and _("立即阅读") or _("打开")
        return self._modal.showChoiceDialog({
            title = item.title or item.id or "",
            choices = {
                { label = action_label, text = action_label, value = "open" },
            },
            screen = self:_getScreen(),
            ui_manager = self.ui_manager,
            text_scale = self.text_scale,
            is_remote_enabled = function()
                return self:_isRemoteControlEnabled()
            end,
            on_select = function(choice)
                local val = type(choice) == "table" and choice.value or choice
                if val == "open" then
                    self:_onGridItemSelect(item)
                end
            end,
        })
    end

    function EinkShell:openSeriesDetail(item)
        local series_id = type(item) == "table" and (item.id or item.series_id) or tostring(item or "")
        local series_raw = type(item) == "table" and (item.raw or item) or nil
        local DetailView = self.detail_view or H.safeRequire("ui/detail_view")
        if type(DetailView) == "table" and type(DetailView.new) == "function" then
            local snap = self:_captureVisualSnapshot()
            local view = DetailView:new{
                series = series_raw,
                series_id = series_id,
                api_client = self.api_client,
                storage = self._storage,
                storage_opts = self.storage_opts,
                offline_downloader = type(self._getOfflineDownloader) == "function" and self:_getOfflineDownloader() or nil,
                scope_key = type(self._resolveOfflineScopeKey) == "function" and self:_resolveOfflineScopeKey() or nil,
                diag = self._diag,
                device_id = self.device_id,
                grid_density = self.grid_density,
                text_scale = self.text_scale,
                auto_full_refresh_pages = self.shelf_full_refresh_every,
                auto_load = true,
                theme = self._raw_theme,
                widgets = self._raw_widgets,
                modal_sheet = self._raw_modal_sheet,
                ui_manager = self.ui_manager,
                screen = self:_getScreen(),
                device = self.device,
                remote_control_enabled = self:_isRemoteControlEnabled(),
                on_open_book = function(book, ctx)
                    return self:openBook(book, ctx)
                end,
                on_back = function()
                    self:_refreshAfterSubViewReturn(snap)
                end,
            }
            local ui_mgr = self:_getUIManager()
            if ui_mgr and type(ui_mgr.show) == "function" then
                ui_mgr:show(view)
            end
            return view
        end

        local InfoMessage = H.safeRequire("ui/widget/infomessage")
        local ui_mgr = self:_getUIManager()
        if InfoMessage and type(InfoMessage.new) == "function" and ui_mgr and type(ui_mgr.show) == "function" then
            ui_mgr:show(InfoMessage:new{
                text = _("系列详情模块暂不可用。"),
                timeout = 2,
            })
        end
        return nil
    end

    function EinkShell:openBook(book, ctx)
        if type(self.on_open_book) == "function" then
            return self.on_open_book(book, ctx)
        end
        local book_obj = (type(book) == "table" and type(book.raw) == "table") and book.raw or book
        if type(book_obj) ~= "table" then
            return nil
        end

        local OfflineStore = H.safeRequire("offline/offline_store")
        local scope_key = (type(ctx) == "table" and type(ctx.scope_key) == "string" and ctx.scope_key ~= "")
            and ctx.scope_key
            or (type(book_obj.offline_scope_key) == "string" and book_obj.offline_scope_key ~= "" and book_obj.offline_scope_key)
            or (type(self._resolveOfflineScopeKey) == "function" and self:_resolveOfflineScopeKey())
            or nil

        local NativeEpubBridge = H.safeRequire("reader/native_epub_bridge")
        local function handoffToNativeEpub(target_book, target_ctx, force_handoff)
            if type(NativeEpubBridge) ~= "table" then
                return nil
            end
            local bridge = (type(NativeEpubBridge.default) == "function")
                and NativeEpubBridge.default() or NativeEpubBridge
            if type(bridge) ~= "table" or type(bridge.openEpub) ~= "function" then
                return nil
            end
            local epub_ctx = {
                plugin = self.plugin,
                api_client = self.api_client,
                storage = self._storage,
                storage_opts = self.storage_opts,
                offline_store = OfflineStore,
                scope_key = scope_key,
                launcher = self._launcher,
                diag = self.diag or self._diag,
                device_id = self:_resolveDeviceId(),
                books = type(target_ctx) == "table" and target_ctx.books or nil,
                index = type(target_ctx) == "table" and target_ctx.index or nil,
                series = type(target_ctx) == "table" and target_ctx.series or nil,
                ui_manager = self.ui_manager,
                force_epub_handoff = force_handoff == true,
                on_open_next_comic = function(next_book, next_ctx)
                    return self:openBook(next_book, next_ctx)
                end,
            }
            return bridge:openEpub(target_book, epub_ctx)
        end

        -- 1. Online/offline reflowable/DRM EPUB -> hand off to native KOReader ReaderUI via NativeEpubBridge.
        if type(NativeEpubBridge) == "table"
            and type(NativeEpubBridge.isTextOrDrmEpub) == "function"
            and NativeEpubBridge.isTextOrDrmEpub(book_obj) then
            local epub_res = handoffToNativeEpub(book_obj, ctx, false)
            if epub_res ~= nil then
                return epub_res
            end
        end

        -- 2. Comic archive (CBZ/CBR/PDF/DIVINA) -> open inside our low-memory streaming MangaReader.
        --    Always mount hybrid OfflinePageSource (with RemotePageSource fallback when api_client exists)
        --    whenever scope_key is available so in-place switchVolume & partial caches hit local first seamlessly.
        local offline_page_source = nil
        if type(OfflineStore) == "table" and type(scope_key) == "string" and scope_key ~= "" then
            local OfflinePageSource = H.safeRequire("offline/offline_page_source")
            if type(OfflinePageSource) == "table" and type(OfflinePageSource.new) == "function" then
                local fallback_remote = nil
                if self.api_client then
                    local PageSource = H.safeRequire("reader/page_source")
                    if type(PageSource) == "table" and type(PageSource.RemotePageSource) == "table"
                        and type(PageSource.RemotePageSource.new) == "function" then
                        fallback_remote = PageSource.RemotePageSource.new(self.api_client)
                    end
                end
                offline_page_source = OfflinePageSource.new({
                    offline_store = OfflineStore,
                    scope_key = scope_key,
                    storage_opts = self.storage_opts,
                    fallback_remote = fallback_remote,
                    owns_fallback_remote = fallback_remote ~= nil,
                })
            end
        end

        local StreamReader = H.safeRequire("reader/stream_reader")
        if type(StreamReader) == "table" and type(StreamReader.new) == "function" then
            local snap = self:_captureVisualSnapshot()
            local reader = StreamReader.new({
                book = book_obj,
                books = type(ctx) == "table" and ctx.books or nil,
                book_index = type(ctx) == "table" and ctx.index or nil,
                series = type(ctx) == "table" and ctx.series or nil,
                plugin = self.plugin,
                api_client = self.api_client,
                page_source = offline_page_source,
                offline_store = OfflineStore,
                scope_key = scope_key,
                storage = self._storage,
                storage_opts = self.storage_opts,
                diag = self.diag or self._diag,
                device_id = self.device_id,
                is_admin = self.is_admin == true,
                screen = self.screen,
                device = self.device,
                ui_manager = self.ui_manager,
                network_mgr = self.network_mgr,
                text_scale = self.text_scale,
                on_epub_handoff = function(hbook, hctx)
                    return handoffToNativeEpub(hbook, hctx or ctx, true)
                end,
                on_close = function()
                    self:_refreshAfterSubViewReturn(snap)
                end,
            })
            if reader then
                if type(reader.open) == "function" then
                    reader:open()
                else
                    local ui_mgr = self:_getUIManager()
                    if ui_mgr and type(ui_mgr.show) == "function" then
                        ui_mgr:show(reader)
                    end
                end
                return reader
            end
        end

        local InfoMessage = H.safeRequire("ui/widget/infomessage")
        local ui_mgr = self:_getUIManager()
        if InfoMessage and type(InfoMessage.new) == "function" and ui_mgr and type(ui_mgr.show) == "function" then
            ui_mgr:show(InfoMessage:new{
                text = _("阅读器模块加载失败。"),
                timeout = 2,
            })
        end
        return nil
    end

    function EinkShell:openSettings()
        if self.mode ~= "shelf" then
            return nil
        end
        if self.active_tab ~= "settings" then
            self:switchTab("settings")
        else
            if self._embedded_settings then
                if type(self._embedded_settings.reloadConfig) == "function" then
                    self._embedded_settings:reloadConfig()
                end
                if type(self._embedded_settings.rebuild) == "function" then
                    self._embedded_settings:rebuild()
                end
            end
            self:_rebuildShelfUI()
            self:_setDirty("ui")
        end
        return self._embedded_settings
    end

    function EinkShell:_handleLockscreenCoverToggled(enabled)
        self.lockscreen_manga_cover = (enabled ~= false)
        if type(self.plugin) == "table" then
            if not self.lockscreen_manga_cover
                and type(self.plugin.restoreLockscreenCover) == "function" then
                pcall(self.plugin.restoreLockscreenCover, self.plugin)
            elseif self.lockscreen_manga_cover
                and type(self.plugin.applyLockscreenCover) == "function" then
                local has_cover = true
                if self._storage and type(self._storage.findActiveScreensaverCover) == "function" then
                    local ok_c, cp = pcall(self._storage.findActiveScreensaverCover, self.storage_opts)
                    has_cover = ok_c and type(cp) == "string" and cp ~= ""
                end
                if has_cover then
                    pcall(self.plugin.applyLockscreenCover, self.plugin)
                end
            end
        end
    end

    function EinkShell:_handleKeepWifiAliveToggled(enabled)
        self.keep_wifi_alive = (enabled ~= false)
        if self.keep_wifi_alive then
            self:_startWifiKeepalive()
        else
            if self._wifi_keepalive and type(self._wifi_keepalive.setEnabled) == "function" then
                pcall(self._wifi_keepalive.setEnabled, self._wifi_keepalive, false)
            end
            self:_stopWifiKeepalive()
        end
    end

    function EinkShell:_handleSettingsAuthChanged(new_auth)
        if type(new_auth) == "table" then
            local prev = type(self.auth) == "table" and self.auth or {}
            local next_url = new_auth.server_url or ""
            local next_key = new_auth.api_key or ""
            local next_user = nil
            if type(new_auth.username) == "string" and new_auth.username ~= "" then
                next_user = new_auth.username
            elseif new_auth.username == nil
                and next_url == (prev.server_url or "") and next_key == (prev.api_key or "") then
                next_user = prev.username
            end
            self.auth = {
                server_url = next_url,
                api_key = next_key,
                username = next_user,
                insecure_tls = new_auth.insecure_tls == true,
                proxy_mode = new_auth.proxy_mode ~= nil and new_auth.proxy_mode or prev.proxy_mode,
                proxy_url = new_auth.proxy_url ~= nil and new_auth.proxy_url or prev.proxy_url,
                proxy_username = new_auth.proxy_username ~= nil and new_auth.proxy_username or prev.proxy_username,
                proxy_password = new_auth.proxy_password ~= nil and new_auth.proxy_password or prev.proxy_password,
            }
            self.user_id = next_user
            self._explicit_auth = nil
        else
            self:_loadConfigAndPrefs()
        end
        if type(self._resetOfflineDownloader) == "function" then
            self:_resetOfflineDownloader()
        end
        local diag = self.diag or self._diag
        if type(diag) == "table" and type(diag.invalidateSecretsCache) == "function" then
            pcall(diag.invalidateSecretsCache, diag)
        end
        if self.api_client and type(self.api_client.applyAuthConfig) == "function" then
            self.api_client:applyAuthConfig(self.auth)
        end
        if not self:_hasValidAuth() then
            self:_enterSetupMode()
        else
            self.ui_page = 1
            self:loadLibraries()
            if self.active_tab ~= "settings" then
                self:loadCurrentTab()
            else
                self:_setDirty("ui")
            end
        end
    end

    function EinkShell:_handleSettingsDisplayChanged(prefs)
        local prev_page_size = self.grid_layout and self.grid_layout.page_size or nil
        local prev_icon_mode = self.icon_label_mode
        if type(prefs) == "table" then
            if type(prefs.grid_density) == "string" and prefs.grid_density ~= "" then
                self.grid_density = prefs.grid_density
            end
            if prefs.text_scale ~= nil then
                self.text_scale = self._theme.clampTextScale(prefs.text_scale)
            end
            if prefs.icon_label_mode ~= nil then
                self.icon_label_mode = (type(self._theme.normalizeIconLabelMode) == "function")
                    and self._theme.normalizeIconLabelMode(prefs.icon_label_mode)
                    or ((prefs.icon_label_mode == "icon_only") and "icon_only" or "icon_text")
            end
            local raw_refresh = prefs.shelf_full_refresh_every
            if raw_refresh == nil then
                raw_refresh = prefs.auto_full_refresh_pages
            end
            if raw_refresh ~= nil then
                self.shelf_full_refresh_every = math.max(0, math.floor(tonumber(raw_refresh) or 0))
            end
        else
            self:_loadConfigAndPrefs()
        end
        local icon_mode_changed = (prev_icon_mode ~= self.icon_label_mode)
        self:_computeGridLayout()
        if prev_page_size ~= self.grid_layout.page_size then
            self.ui_page = 1
        end
        self:_freeAllCovers()
        self.grid = nil
        self.pager_bar = nil
        self:_rebuildShelfUI()
        if icon_mode_changed then
            local ui_mgr = self:_getUIManager()
            self.last_refresh_mode = "full"
            if ui_mgr and type(ui_mgr.setDirty) == "function" then
                ui_mgr:setDirty("all", "full")
            end
        elseif self.active_tab ~= "settings" then
            self:loadCurrentTab()
        else
            self:_setDirty("ui")
        end
    end

    function EinkShell:_handleSettingsCacheCleared()
        local gen = self:cancelInFlightRequests()
        self:_freeAllCovers()
        if self.mode == "shelf" and self.active_tab ~= "settings" and #self.items > 0 and not self.is_offline then
            self:_scheduleCoversForItems(self.items, gen, false)
        end
        self:_setDirty("ui")
    end

    return EinkShell
end

return ShellCatalogIO
