--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

PageDataSource contract and RemotePageSource implementation (Wave K-3).
Decouples reader/stream_reader.lua from HTTP transport so future offline
comic archives can swap in an OfflinePageSource with zero reader changes.
--]]--

-- INVARIANT(§1.3, §1.5)

local OffloadClient = require("reader.offload_client")

local PageSource = {}

-- ============================================================================
-- Internal Helpers
-- ============================================================================

local function getHeaderCI(headers, lower_name)
    if type(headers) ~= "table" then
        return nil
    end
    for k, v in pairs(headers) do
        if type(k) == "string" and string.lower(k) == lower_name then
            return v
        end
    end
    return nil
end

local function trimStr(val)
    if type(val) ~= "string" then
        return ""
    end
    return val:match("^%s*(.-)%s*$") or ""
end

local function shallowCopy(tbl)
    local out = {}
    if type(tbl) == "table" then
        for k, v in pairs(tbl) do
            out[k] = v
        end
    end
    return out
end

local function buildInflightKey(book_id, req, is_raw, profile)
    local p = type(profile) == "table" and profile or {}
    local method = string.upper(tostring((type(req) == "table" and req.method) or "GET"))
    local url = tostring((type(req) == "table" and req.url) or "")
    return table.concat({
        tostring(book_id or ""),
        method,
        url,
        (is_raw == true) and "raw1" or "raw0",
        (p.bypass_low_bw == true) and "lbw1" or "lbw0",
        (p.prefer_high_res == true) and "hr1" or "hr0",
        (p.force_transcode == true) and "ft1" or "ft0",
    }, "\0")
end

PageSource.buildInflightKey = buildInflightKey

local function isLowBandwidthHeader(headers)
    local raw = getHeaderCI(headers, "x-fk115-low-bandwidth")
    if raw == nil then
        return false
    end
    if type(raw) == "table" then
        for i = 1, #raw do
            if trimStr(tostring(raw[i])) == "1" then
                return true
            end
        end
        return false
    end
    return trimStr(tostring(raw)) == "1"
end

local function isArchiveLockedResponse(res, headers)
    if type(res) ~= "table" then
        return false
    end
    if tonumber(res.status) == 423 then
        return true
    end
    if type(res.error) == "string" and res.error:find("ARCHIVE_LOCKED", 1, true) ~= nil then
        return true
    end
    if type(res.body) == "string" and #res.body > 0 then
        local content_type = string.lower(tostring(getHeaderCI(headers, "content-type") or ""))
        local is_image_ct = content_type:find("^image/") ~= nil
        -- Only inspect textual/error payloads (or non-ok responses) to avoid scanning large image binaries.
        if (not res.ok) or ((not is_image_ct) and #res.body <= 8192) then
            if res.body:find("ARCHIVE_LOCKED", 1, true) ~= nil then
                return true
            end
        end
    end
    return false
end

local function normalizePagesList(raw_data)
    local src = nil
    if type(raw_data) == "table" then
        if type(raw_data.pages) == "table" then
            src = raw_data.pages
        elseif type(raw_data.content) == "table" then
            src = raw_data.content
        else
            src = raw_data
        end
    end
    local pages = {}
    if type(src) ~= "table" then
        return pages
    end
    for idx = 1, #src do
        local item = src[idx]
        if type(item) == "table" then
            local num = tonumber(item.number or item.page or item.page_number)
            if not num or num < 1 or math.floor(num) ~= num then
                num = idx
            end
            pages[#pages + 1] = {
                number = num,
                width = tonumber(item.width) or 0,
                height = tonumber(item.height) or 0,
                media_type = tostring(item.mediaType or item.media_type or ""),
                file_name = item.fileName or item.file_name,
                size_bytes = tonumber(item.sizeBytes or item.size_bytes),
            }
        end
    end
    return pages
end

-- ============================================================================
-- Abstract PageDataSource Contract (RemotePageSource / future OfflinePageSource)
-- ============================================================================

local PageDataSource = {}
PageDataSource.__index = PageDataSource

function PageDataSource:isLocal()
    return false
end

function PageDataSource:getManifest(_book_id, cb)
    if type(cb) == "function" then
        cb(false, nil, "not_implemented")
    end
    return nil
end

function PageDataSource:fetchSlotBytes(_book_id, _slot_item, _render_profile, cb)
    if type(cb) == "function" then
        cb(false, nil, {}, "not_implemented")
    end
    return nil
end

function PageDataSource:cancelPrefetch(_task_id_or_nil)
    return 0
end

function PageDataSource:close()
    self:cancelPrefetch(nil)
end

PageSource.PageDataSource = PageDataSource

-- ============================================================================
-- RemotePageSource (HTTP-backed via ApiClient single page-request router)
-- ============================================================================

local RemotePageSource = setmetatable({}, { __index = PageDataSource })
RemotePageSource.__index = RemotePageSource

function RemotePageSource.new(api_client, opts)
    if type(api_client) ~= "table" then
        error("RemotePageSource.new: api_client table is required")
    end
    opts = type(opts) == "table" and opts or {}
    return setmetatable({
        api_client = api_client,
        opts = opts,
        _closed = false,
        _next_handle_id = 0,
        _next_listener_seq = 0,
        _inflight = {},
        _inflight_by_key = {},
        _prefetch_tasks = {},
        _handles = {},
    }, RemotePageSource)
end

function RemotePageSource:isLocal()
    return false
end

function RemotePageSource:getManifest(book_id, cb)
    if self._closed then
        if type(cb) == "function" then
            cb(false, nil, "page_source_closed")
        end
        return nil
    end
    if type(self.api_client.getBookPages) ~= "function" then
        if type(cb) == "function" then
            cb(false, nil, "api_client missing getBookPages")
        end
        return nil
    end

    local bid = tostring(book_id)
    return self.api_client:getBookPages(book_id, function(ok, data, meta)
        if self._closed then
            return
        end
        if not ok then
            local err_meta = shallowCopy(meta)
            if tonumber(err_meta.status) == 423
                or (type(data) == "string" and data:find("ARCHIVE_LOCKED", 1, true) ~= nil)
                or (type(err_meta.raw_body) == "string" and err_meta.raw_body:find("ARCHIVE_LOCKED", 1, true) ~= nil) then
                err_meta.archive_locked = true
            end
            if type(cb) == "function" then
                cb(false, nil, data or "get_manifest_failed", err_meta)
            end
            return
        end

        local pages_list = normalizePagesList(data)
        local manifest = {
            book_id = bid,
            pages = pages_list,
            total_pages = #pages_list,
        }
        if type(cb) == "function" then
            cb(true, manifest, nil, meta)
        end
    end)
end

local function isListenerHandle(id)
    return type(id) == "string" and id:match("^ps_%d+$") ~= nil
end

function RemotePageSource:_allocListenerHandle()
    local hid
    repeat
        self._next_listener_seq = self._next_listener_seq + 1
        hid = "ps_" .. tostring(self._next_listener_seq)
    until self._handles[hid] == nil
    return hid
end

function RemotePageSource:_untrackEntry(entry)
    if not entry then
        return
    end
    self._inflight[entry.id] = nil
    self._prefetch_tasks[entry.id] = nil
    if entry.key ~= nil and self._inflight_by_key[entry.key] == entry then
        self._inflight_by_key[entry.key] = nil
    end
    if type(entry.listeners) == "table" then
        for i = 1, #entry.listeners do
            local hid = entry.listeners[i].handle_id
            if hid ~= nil and self._handles[hid] and self._handles[hid].listener == entry.listeners[i] then
                self._handles[hid] = nil
            end
        end
    end
end

function RemotePageSource:_recomputeEntryPrefetch(entry)
    local active_total = 0
    local active_interactive = 0
    local listeners = entry and entry.listeners or {}
    for i = 1, #listeners do
        local l = listeners[i]
        if not l.cancelled then
            active_total = active_total + 1
            if not l.is_prefetch then
                active_interactive = active_interactive + 1
            end
        end
    end
    if active_total > 0 then
        if active_interactive == 0 then
            entry.is_prefetch = true
            self._prefetch_tasks[entry.id] = entry
        else
            entry.is_prefetch = false
            self._prefetch_tasks[entry.id] = nil
        end
    end
    return active_total, active_interactive
end

function RemotePageSource:_fanOut(entry, ok, body, meta, err)
    if not entry then
        return
    end
    -- Detach dedup key first so callbacks re-requesting the same page start a fresh entry,
    -- while preserving entry/handles during dispatch so reentrant cancelPrefetch/close work safely.
    if entry.key ~= nil and self._inflight_by_key[entry.key] == entry then
        self._inflight_by_key[entry.key] = nil
    end
    entry.pool_task_id = nil
    local listeners = entry.listeners or {}
    for i = 1, #listeners do
        local l = listeners[i]
        if not self._closed and not entry.cancelled and not l.cancelled and type(l.cb) == "function" then
            pcall(l.cb, ok, body, shallowCopy(meta), err)
        end
    end
    self:_untrackEntry(entry)
end

function RemotePageSource:_findEntryByPoolTaskId(pool_task_id)
    if pool_task_id == nil then
        return nil
    end
    for _k, entry in pairs(self._inflight) do
        if entry.pool_task_id == pool_task_id then
            return entry
        end
    end
    return nil
end

function RemotePageSource:fetchSlotBytes(book_id, slot_item, render_profile, cb)
    if self._closed then
        if type(cb) == "function" then
            cb(false, nil, {
                status = nil,
                headers = {},
                applied_ops = nil,
                low_bandwidth = false,
                archive_locked = false,
                cancelled = true,
            }, "page_source_closed")
        end
        return nil
    end

    if type(self.api_client.buildPageRequest) ~= "function" then
        if type(cb) == "function" then
            cb(false, nil, {
                status = nil,
                headers = {},
                applied_ops = nil,
                low_bandwidth = false,
                archive_locked = false,
            }, "api_client missing buildPageRequest")
        end
        return nil
    end

    local pool = self.api_client.pool
    if type(pool) ~= "table" or type(pool.enqueue) ~= "function" then
        if type(cb) == "function" then
            cb(false, nil, {
                status = nil,
                headers = {},
                applied_ops = nil,
                low_bandwidth = false,
                archive_locked = false,
            }, "api_client missing pool:enqueue")
        end
        return nil
    end

    local profile = type(render_profile) == "table" and shallowCopy(render_profile) or {}
    if profile.disable_offload == true then
        profile.offload_plan = nil
    end
    local req, req_err = self.api_client:buildPageRequest(book_id, slot_item, profile)
    if not req then
        if type(cb) == "function" then
            cb(false, nil, {
                status = nil,
                headers = {},
                applied_ops = nil,
                low_bandwidth = false,
                archive_locked = false,
            }, req_err or "invalid_page_request")
        end
        return nil
    end

    local is_prefetch = (req.lane == "prefetch")
        or (type(slot_item) == "table" and slot_item.prefetch == true)
        or (profile.prefetch == true)
    local is_raw = type(slot_item) == "table" and slot_item.raw == true
    local inflight_key = buildInflightKey(book_id, req, is_raw, profile)

    -- In-flight dedup & prefetch-to-interactive lane promotion: piggyback on any live
    -- identical request instead of issuing a duplicate HTTP download.
    local existing = self._inflight_by_key[inflight_key]
    if existing and not existing.cancelled and self._inflight[existing.id] == existing then
        local handle_id = self:_allocListenerHandle()
        local listener = {
            handle_id = handle_id,
            cb = cb,
            is_prefetch = is_prefetch,
            cancelled = false,
        }
        existing.listeners[#existing.listeners + 1] = listener
        self._handles[handle_id] = { entry = existing, listener = listener }
        if (not is_prefetch) and existing.is_prefetch then
            existing.is_prefetch = false
            self._prefetch_tasks[existing.id] = nil
            if type(pool.promoteToInteractive) == "function" and existing.pool_task_id ~= nil then
                pcall(pool.promoteToInteractive, pool, existing.pool_task_id)
            end
        end
        return handle_id
    end

    self._next_handle_id = self._next_handle_id + 1
    local first_handle_id = self:_allocListenerHandle()
    local first_listener = {
        handle_id = first_handle_id,
        cb = cb,
        is_prefetch = is_prefetch,
        cancelled = false,
    }
    local entry = {
        id = self._next_handle_id,
        key = inflight_key,
        pool_task_id = nil,
        is_prefetch = is_prefetch,
        cancelled = false,
        listeners = { first_listener },
    }
    self._inflight[entry.id] = entry
    self._inflight_by_key[inflight_key] = entry
    self._handles[first_handle_id] = { entry = entry, listener = first_listener }
    if is_prefetch then
        self._prefetch_tasks[entry.id] = entry
    end

    local function dispatchAttempt(cur_req, attempt)
        local finished_sync = false

        local function onDone(res)
            finished_sync = true
            if entry.cancelled or self._closed then
                self:_untrackEntry(entry)
                return
            end

            res = type(res) == "table" and res or { ok = false, error = "empty_worker_result" }
            local headers = type(res.headers) == "table" and res.headers or {}
            local low_bw = isLowBandwidthHeader(headers)
            local archive_locked = isArchiveLockedResponse(res, headers)
            local offload_meta = OffloadClient.parseResponseHeaders(headers)
            local is_eink_req = (cur_req.eink_offload == true)
                or (type(cur_req.url) == "string" and cur_req.url:find("[?&]eink=1", 1, false) ~= nil)
            local offload_fallback = (offload_meta.fallback == true)
            local ops_tbl = type(offload_meta.applied_ops) == "table" and offload_meta.applied_ops or {}
            local any_applied_op = (ops_tbl.cropped == true)
                or (ops_tbl.rotated == true)
                or (ops_tbl.filtered == true)
                or (ops_tbl.fitted == true)
                or (ops_tbl.dithered == true)
            local offload_applied = (not offload_fallback)
                and (is_eink_req or any_applied_op or offload_meta.offload_preset ~= nil)
            local skip_low_bw_retry = is_eink_req and (not offload_fallback)

            -- Automatically retry once with bypass_low_bw=true (&low_bw=0) when high-res decoding
            -- receives a low-bandwidth response; skip redundant retry when eink=1 succeeded without fallback,
            -- and fall back to standard low_bw=0 fetch when eink=1 degraded with X-MA-Offload-Fallback: 1.
            if attempt == 1
                and res.ok == true
                and not archive_locked
                and low_bw == true
                and not is_raw
                and not skip_low_bw_retry
                and profile.force_transcode ~= true
                and profile.prefer_high_res == true
                and (profile.bypass_low_bw ~= true or is_eink_req) then
                local retry_profile = shallowCopy(profile)
                retry_profile.bypass_low_bw = true
                if not entry.is_prefetch then
                    retry_profile.lane = "interactive"
                    retry_profile.prefetch = false
                end
                if is_eink_req then
                    retry_profile.offload_plan = nil
                end
                local retry_slot = slot_item
                if not entry.is_prefetch and type(slot_item) == "table"
                    and (slot_item.lane == "prefetch" or slot_item.prefetch == true) then
                    retry_slot = shallowCopy(slot_item)
                    retry_slot.lane = "interactive"
                    retry_slot.prefetch = false
                end
                local retry_req, retry_err = self.api_client:buildPageRequest(book_id, retry_slot, retry_profile)
                if retry_req then
                    dispatchAttempt(retry_req, 2)
                    return
                end
                self:_fanOut(entry, false, nil, {
                    status = res.status,
                    headers = headers,
                    applied_ops = offload_meta.applied_ops,
                    orig_size = offload_meta.orig_size,
                    crop_rect = offload_meta.crop_rect,
                    out_size = offload_meta.out_size,
                    offload_preset = offload_meta.offload_preset,
                    offload_fallback = offload_fallback,
                    offload_applied = offload_applied,
                    low_bandwidth = true,
                    archive_locked = false,
                }, retry_err or "retry_request_build_failed")
                return
            end

            local meta = {
                status = res.status,
                headers = headers,
                applied_ops = offload_meta.applied_ops,
                orig_size = offload_meta.orig_size,
                crop_rect = offload_meta.crop_rect,
                out_size = offload_meta.out_size,
                offload_preset = offload_meta.offload_preset,
                offload_fallback = offload_fallback,
                offload_applied = offload_applied,
                low_bandwidth = low_bw,
                archive_locked = archive_locked,
                retried_high_res = (attempt > 1),
                bypass_low_bw = (profile.bypass_low_bw == true) or (attempt > 1),
            }

            if archive_locked then
                local lock_err = res.error or "ARCHIVE_LOCKED"
                self:_fanOut(entry, false, nil, meta, lock_err)
                return
            end

            if not res.ok then
                local err_msg = res.error
                if type(err_msg) ~= "string" or err_msg == "" then
                    err_msg = res.status and ("HTTP " .. tostring(res.status)) or "page_fetch_failed"
                end
                self:_fanOut(entry, false, nil, meta, err_msg)
                return
            end

            self:_fanOut(entry, true, res.body, meta, nil)
        end

        local returned_tid = pool:enqueue(cur_req, onDone)
        if not finished_sync and not entry.cancelled and not self._closed then
            entry.pool_task_id = returned_tid
        end
        return returned_tid
    end

    dispatchAttempt(req, 1)
    return first_handle_id
end

function RemotePageSource:cancelPrefetch(task_id_or_nil)
    local pool = self.api_client and self.api_client.pool

    if task_id_or_nil ~= nil then
        local binding = self._handles[task_id_or_nil]
        if binding then
            self._handles[task_id_or_nil] = nil
            local entry = binding.entry
            local listener = binding.listener
            if listener.cancelled then
                return false
            end
            listener.cancelled = true
            local active_total = self:_recomputeEntryPrefetch(entry)
            if active_total == 0 then
                entry.cancelled = true
                local pid = entry.pool_task_id
                self:_untrackEntry(entry)
                if pool and type(pool.cancel) == "function" and pid ~= nil then
                    return pool:cancel(pid) == true
                end
                return true
            end
            return true
        end

        -- Opaque listener handle ("ps_*") already cancelled or completed: strict idempotent no-op.
        if isListenerHandle(task_id_or_nil) then
            return false
        end

        -- Backward-compatible raw pool_task_id path: never kill underlying task while interactive listeners exist.
        local entry = self:_findEntryByPoolTaskId(task_id_or_nil)
        if entry then
            local active_interactive = select(2, self:_recomputeEntryPrefetch(entry))
            if active_interactive > 0 then
                local cancelled_any = false
                for i = 1, #entry.listeners do
                    local l = entry.listeners[i]
                    if l.is_prefetch and not l.cancelled then
                        l.cancelled = true
                        if l.handle_id ~= nil and self._handles[l.handle_id]
                            and self._handles[l.handle_id].listener == l then
                            self._handles[l.handle_id] = nil
                        end
                        cancelled_any = true
                    end
                end
                return cancelled_any
            end
            for i = 1, #entry.listeners do
                entry.listeners[i].cancelled = true
            end
            entry.cancelled = true
            local pid = entry.pool_task_id
            self:_untrackEntry(entry)
            if pool and type(pool.cancel) == "function" and pid ~= nil then
                return pool:cancel(pid) == true
            end
            return true
        end
        if pool and type(pool.cancel) == "function" then
            return pool:cancel(task_id_or_nil) == true
        end
        return false
    end

    local to_cancel = {}
    local mixed_entries = {}
    for _k, entry in pairs(self._inflight) do
        if entry.is_prefetch then
            to_cancel[#to_cancel + 1] = entry
        else
            mixed_entries[#mixed_entries + 1] = entry
        end
    end
    local count = 0
    for i = 1, #to_cancel do
        local entry = to_cancel[i]
        for j = 1, #entry.listeners do
            entry.listeners[j].cancelled = true
        end
        entry.cancelled = true
        local pid = entry.pool_task_id
        self:_untrackEntry(entry)
        if pool and type(pool.cancel) == "function" and pid ~= nil then
            pcall(pool.cancel, pool, pid)
        end
        count = count + 1
    end
    -- On mixed/promoted entries, detach only prefetch listeners without touching the live interactive request.
    for i = 1, #mixed_entries do
        local entry = mixed_entries[i]
        for j = 1, #entry.listeners do
            local l = entry.listeners[j]
            if l.is_prefetch and not l.cancelled then
                l.cancelled = true
                if l.handle_id ~= nil and self._handles[l.handle_id]
                    and self._handles[l.handle_id].listener == l then
                    self._handles[l.handle_id] = nil
                end
            end
        end
    end
    return count
end

function RemotePageSource:getActivePrefetchCount()
    local n = 0
    for _k in pairs(self._prefetch_tasks) do
        n = n + 1
    end
    return n
end

function RemotePageSource:close()
    self._closed = true
    local pool = self.api_client and self.api_client.pool
    local to_cancel = {}
    for _k, entry in pairs(self._inflight) do
        to_cancel[#to_cancel + 1] = entry
    end
    self._inflight = {}
    self._inflight_by_key = {}
    self._prefetch_tasks = {}
    self._handles = {}
    for i = 1, #to_cancel do
        local entry = to_cancel[i]
        entry.cancelled = true
        if type(entry.listeners) == "table" then
            for j = 1, #entry.listeners do
                entry.listeners[j].cancelled = true
            end
        end
        if pool and type(pool.cancel) == "function" and entry.pool_task_id ~= nil then
            pcall(pool.cancel, pool, entry.pool_task_id)
        end
    end
    return #to_cancel
end

PageSource.RemotePageSource = RemotePageSource

function PageSource.new(api_client_or_opts, opts)
    if type(api_client_or_opts) == "table" and type(api_client_or_opts.api_client) == "table"
        and type(api_client_or_opts.getBookPages) ~= "function" then
        return RemotePageSource.new(api_client_or_opts.api_client, api_client_or_opts)
    end
    return RemotePageSource.new(api_client_or_opts, opts)
end

return PageSource
