--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors
Single-concurrency streaming offline downloader via HttpWorker.LANE_DOWNLOAD
(64 KiB sink, page-level resume, EPUB support, 32 MiB disk guard, <= 10 Hz throttle, 3.2A presets).
--]]--

-- INVARIANT(§1.2, §1.3, §1.4)

local HttpWorker = require("http_worker")
local OfflineStore = require("offline.offline_store")
local NativeEpubBridge = require("reader.native_epub_bridge")

local OfflineDownloader = {}
OfflineDownloader.__index = OfflineDownloader

-- Locked by docs/DECISIONS.md (AT-17): source-throttled offline progress cadence (<= 10 Hz).
OfflineDownloader.OFFLINE_PROGRESS_THROTTLE_SEC = 0.12

local ACTIVE_INSTANCES = setmetatable({}, { __mode = "k" })
local fileSize = OfflineStore.fileSize

-- ============================================================================
-- Pure Helpers & 3.2A Batch Download Presets
-- ============================================================================

local function extractBookId(book)
    if type(book) ~= "table" then return "" end
    local raw = book.id or book.book_id or (type(book.raw) == "table" and (book.raw.id or book.raw.book_id))
    return raw ~= nil and tostring(raw) or ""
end

local function extractBookMeta(book, series)
    local b = type(book) == "table" and book or {}
    local rb = type(b.raw) == "table" and b.raw or {}
    local meta, rmeta = type(b.metadata) == "table" and b.metadata or nil, type(rb.metadata) == "table" and rb.metadata or nil
    local bid = extractBookId(b)
    local title = (meta and meta.title) or b.title or b.name or (rmeta and rmeta.title) or rb.title or rb.name
    local num = tonumber((meta and (meta.numberSort or meta.number)) or b.number or b.book_number
        or (rmeta and (rmeta.numberSort or rmeta.number)) or rb.number)
    local sm = type(series) == "table" and type(series.metadata) == "table" and series.metadata or nil
    local sid = (type(series) == "table" and (series.id or series.series_id)) or b.series_id or b.seriesId or rb.series_id or rb.seriesId
    local stitle = (sm and (sm.title or sm.name)) or (type(series) == "table" and (series.title or series.name))
        or b.series_title or b.seriesTitle or rb.series_title or rb.seriesTitle
    return {
        book_id = bid, title = (type(title) == "string" and title ~= "") and title or bid, book_number = num,
        series_id = sid ~= nil and tostring(sid) or nil, series_title = stitle ~= nil and tostring(stitle) or nil,
        is_epub = b.is_epub == true or NativeEpubBridge.isTextOrDrmEpub(type(b.raw) == "table" and b.raw or b),
        virtual_chapter = b.virtualChapter == true or b.virtual_chapter == true
            or rb.virtualChapter == true or rb.virtual_chapter == true,
    }
end

local function getReadProgress(book)
    if type(book) ~= "table" then return nil end
    local rp = book.read_progress or book.readProgress
    if type(rp) ~= "table" and type(book.raw) == "table" then rp = book.raw.read_progress or book.raw.readProgress end
    return type(rp) == "table" and rp or nil
end

local function getReadStatusUpper(book)
    local st = type(book) == "table" and (book.read_status or book.readStatus
        or (type(book.raw) == "table" and (book.raw.read_status or book.raw.readStatus))) or nil
    return type(st) == "string" and string.upper(st) or ""
end

local function isBookCompleted(book)
    local rp = getReadProgress(book)
    if rp and rp.completed == true then return true end
    local up = getReadStatusUpper(book)
    return up == "READ" or up == "COMPLETED"
end

local function isBookInProgress(book)
    if isBookCompleted(book) then return false end
    local rp = getReadProgress(book)
    return (rp and tonumber(rp.page) and tonumber(rp.page) > 0) or getReadStatusUpper(book) == "IN_PROGRESS"
end

local function normalizePagesList(raw_data)
    local src = type(raw_data) == "table" and (raw_data.pages or raw_data.content or raw_data) or nil
    local pages = {}
    if type(src) ~= "table" then return pages end
    for idx = 1, #src do
        local item = src[idx]
        if type(item) == "table" then
            local num = tonumber(item.number or item.page or item.page_number)
            num = (num and num >= 1 and math.floor(num) == num) and num or idx
            pages[#pages + 1] = {
                number = num, width = tonumber(item.width) or 0, height = tonumber(item.height) or 0,
                media_type = tostring(item.mediaType or item.media_type or ""),
                file_name = item.fileName or item.file_name,
            }
        end
    end
    return pages
end

local function buildSelectedIdSet(selected_ids)
    local set = {}
    if type(selected_ids) ~= "table" then return set end
    for k, v in pairs(selected_ids) do
        if type(k) == "number" and v ~= nil and v ~= false then set[tostring(v)] = true
        elseif type(k) == "string" and v == true then set[k] = true end
    end
    return set
end

--- Pure 3.2A batch preset selector: `"all"`, `"unread"`, `"next_5"`, `"custom"`.
-- Automatically deduplicates and skips books already complete offline.
function OfflineDownloader.selectBooksForPreset(books, preset, opts)
    if type(books) ~= "table" or #books == 0 then return {} end
    opts = type(opts) == "table" and opts or {}
    local store, scope_key, storage_opts = opts.offline_store or OfflineStore, opts.scope_key, opts.storage_opts
    local is_complete_fn = opts.is_complete_fn

    local function alreadyOffline(bid)
        if type(is_complete_fn) == "function" then return is_complete_fn(bid) == true end
        if type(scope_key) == "string" and scope_key ~= "" and type(store.isBookComplete) == "function" then
            local ok_c, complete = pcall(store.isBookComplete, scope_key, bid, storage_opts)
            return ok_c and complete == true
        end
        return false
    end

    local start_idx, max_count, selected_set = 1, math.huge, nil
    if preset == "next_5" then
        max_count = math.max(1, math.floor(tonumber(opts.count) or 5))
        local anchor = tonumber(opts.current_index)
        if not anchor and opts.current_book_id ~= nil then
            local target_id = tostring(opts.current_book_id)
            for i = 1, #books do
                if extractBookId(books[i]) == target_id then anchor = i; break end
            end
        end
        if not anchor then
            local in_prog, first_unread = nil, nil
            for i = 1, #books do
                if isBookInProgress(books[i]) and not in_prog then in_prog = i
                elseif not isBookCompleted(books[i]) and not first_unread then first_unread = i end
            end
            anchor = in_prog or first_unread or 1
        end
        start_idx = math.max(1, math.min(#books, math.floor(anchor)))
    elseif preset == "custom" then
        selected_set = buildSelectedIdSet(opts.selected_ids)
    end

    local out, seen = {}, {}
    for i = start_idx, #books do
        local book = books[i]
        local bid = extractBookId(book)
        if bid ~= "" and not seen[bid] then
            seen[bid] = true
            local eligible = (preset == "all")
                or ((preset == "unread" or preset == "next_5") and not isBookCompleted(book))
                or (preset == "custom" and selected_set[bid] == true)
            if eligible and not alreadyOffline(bid) then
                out[#out + 1] = book
                if #out >= max_count then break end
            end
        end
    end
    return out
end

-- ============================================================================
-- OfflineDownloader Instance Lifecycle & Queue Control
-- ============================================================================

function OfflineDownloader.cancelAllActive()
    local list = {}
    for inst in pairs(ACTIVE_INSTANCES) do list[#list + 1] = inst end
    for i = 1, #list do pcall(list[i].cancelAll, list[i]) end
end

function OfflineDownloader.new(opts)
    opts = type(opts) == "table" and opts or {}
    local api = opts.api_client
    local origin = opts.server_origin or (type(api) == "table" and api.server_url) or ""
    local uid = (type(opts.user_id) == "string" and opts.user_id ~= "" and opts.user_id)
        or (type(api) == "table" and type(api.username) == "string" and api.username ~= "" and api.username)
        or "default"
    local scope_key = opts.scope_key
    if (type(scope_key) ~= "string" or scope_key == "")
        and type(api) == "table" and type(api.scope_key) == "string" and api.scope_key ~= "" then
        scope_key = api.scope_key
    end
    if (type(scope_key) ~= "string" or scope_key == "") and origin ~= "" then
        scope_key = OfflineStore.computeScopeKey(origin, uid)
    end
    local self = setmetatable({
        api_client = api, pool = opts.pool or (type(api) == "table" and api.pool) or nil,
        offline_store = opts.offline_store or OfflineStore, storage_opts = opts.storage_opts,
        server_origin = OfflineStore.normalizeOrigin(origin), user_id = tostring(uid), scope_key = scope_key,
        clock = opts.clock or os.clock, now_fn = opts.now_fn or os.time,
        throttle_sec = tonumber(opts.throttle_sec) or OfflineDownloader.OFFLINE_PROGRESS_THROTTLE_SEC,
        free_bytes_fn = opts.free_bytes_fn,
        min_free_bytes = tonumber(opts.min_free_bytes) or OfflineStore.OFFLINE_MIN_FREE_MARGIN_BYTES,
        on_progress = opts.on_progress, on_book_done = opts.on_book_done,
        on_queue_done = opts.on_queue_done, on_low_space = opts.on_low_space,
        _queue = {}, _active = nil, _paused = false, _inflight_task_id = nil,
        _inflight_part_path = nil, _inflight_resume_part_path = nil, _inflight_keep_resume_part = false,
        _gen = 0, _last_progress_emit = nil, _pumping = false, _pump_pending = false,
    }, OfflineDownloader)
    ACTIVE_INSTANCES[self] = true
    return self
end

function OfflineDownloader:_commitOpts(kind)
    return { expected_kind = kind, ffi_util = type(self.storage_opts) == "table" and self.storage_opts.ffi_util or nil }
end

function OfflineDownloader:_emitJobEvent(phase, job, extra)
    local info = {
        book_id = job.book_id, title = job.title,
        current_page = job.current_page, total_pages = job.total_pages,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do info[k] = v end
    end
    return self:_emitProgress(phase, info)
end

function OfflineDownloader:_diskCheckOpts()
    local o = { free_bytes_fn = self.free_bytes_fn, min_free_bytes = self.min_free_bytes }
    if type(self.storage_opts) == "table" then
        for k, v in pairs(self.storage_opts) do o[k] = v end
    end
    return o
end

function OfflineDownloader:_emitProgress(phase, info)
    if type(self.on_progress) ~= "function" then return false end
    local now = self.clock()
    local mandatory = (phase == "start" or phase == "complete"
        or phase == "paused" or phase == "cancelled" or phase == "error")
    if not mandatory and self._last_progress_emit ~= nil and (now - self._last_progress_emit) < self.throttle_sec then
        return false
    end
    self._last_progress_emit = now
    local payload = type(info) == "table" and info or {}
    payload.phase, payload.timestamp, payload.queued_count = phase, now, #self._queue
    pcall(self.on_progress, payload)
    return true
end

function OfflineDownloader:_getPool()
    return self.pool or (type(self.api_client) == "table" and self.api_client.pool) or nil
end

function OfflineDownloader:_cleanupJobTempFiles(job)
    if type(job) ~= "table" or not job.is_epub then return end
    if type(self.scope_key) ~= "string" or self.scope_key == "" then return end
    local ok_d, bdir = pcall(self.offline_store.getBookDir, self.scope_key, job.book_id, self.storage_opts)
    if ok_d and type(bdir) == "string" and bdir ~= "" then
        local epub_stage = bdir .. "/book.epub.tmp"
        pcall(os.remove, epub_stage)
        pcall(os.remove, epub_stage .. ".part")
    end
end

function OfflineDownloader:_cancelInFlightHttp(remove_resume_part)
    local tid = self._inflight_task_id
    local stage_path = self._inflight_part_path
    local resume_part = self._inflight_resume_part_path
    local keep_resume = self._inflight_keep_resume_part == true
    self._inflight_task_id = nil
    self._inflight_part_path = nil
    self._inflight_resume_part_path = nil
    self._inflight_keep_resume_part = false
    local pool = self:_getPool()
    if tid ~= nil and type(pool) == "table" and type(pool.cancel) == "function" then
        pcall(pool.cancel, pool, tid)
    end
    if type(stage_path) == "string" and stage_path ~= "" then
        pcall(os.remove, stage_path)
    end
    if (remove_resume_part == true or not keep_resume) and type(resume_part) == "string" and resume_part ~= "" then
        pcall(os.remove, resume_part)
    end
end

function OfflineDownloader:getBookState(book_id)
    local bid = tostring(book_id or "")
    if bid == "" then return "none" end
    if self._active and self._active.book_id == bid then
        return self._paused and "paused" or "downloading"
    end
    for i = 1, #self._queue do
        if self._queue[i].book_id == bid then return "queued" end
    end
    if type(self.scope_key) == "string" and self.scope_key ~= "" then
        local ok_c, complete = pcall(self.offline_store.isBookComplete, self.scope_key, bid, self.storage_opts)
        if ok_c and complete == true then return "ready" end
    end
    return "none"
end

function OfflineDownloader:getStatus()
    local state = "idle"
    if self._paused and (self._active ~= nil or #self._queue > 0) then state = "paused"
    elseif self._active ~= nil then state = "downloading" end
    local active, queued_ids = self._active, {}
    for i = 1, #self._queue do queued_ids[i] = self._queue[i].book_id end
    return {
        state = state, paused = self._paused == true,
        active_book_id = active and active.book_id or nil,
        active_title = active and active.title or nil,
        active_page = active and active.current_page or 0,
        active_total_pages = active and active.total_pages or 0,
        queued_count = #self._queue, queued_ids = queued_ids,
    }
end

function OfflineDownloader:enqueueBook(book, series, opts)
    opts = type(opts) == "table" and opts or {}
    local info = extractBookMeta(book, series)
    local safe_id, id_err = self.offline_store.sanitizeBookId(info.book_id)
    if not safe_id then return false, id_err end
    if type(self.scope_key) ~= "string" or self.scope_key == "" then return false, "missing_scope_key" end
    if self._active and self._active.book_id == safe_id then return false, "already_active" end
    for i = 1, #self._queue do
        if self._queue[i].book_id == safe_id then return false, "already_queued" end
    end
    if opts.force ~= true then
        local ok_c, complete = pcall(self.offline_store.isBookComplete, self.scope_key, safe_id, self.storage_opts)
        if ok_c and complete == true then return false, "already_complete" end
    end
    self._queue[#self._queue + 1] = {
        book_id = safe_id, book = book, series = series, series_id = info.series_id, series_title = info.series_title,
        title = info.title, book_number = info.book_number, is_epub = info.is_epub,
        virtual_chapter = info.virtual_chapter, pages_override = opts.pages,
        current_page = 0, total_pages = 0, step = "init",
    }
    if not self._paused and not self._active then self:_pump() end
    return true, safe_id
end

function OfflineDownloader:enqueueBatch(books, series, preset, opts)
    opts = type(opts) == "table" and opts or {}
    local chosen = OfflineDownloader.selectBooksForPreset(books, preset or "all", {
        offline_store = self.offline_store, scope_key = self.scope_key, storage_opts = self.storage_opts,
        selected_ids = opts.selected_ids, current_book_id = opts.current_book_id,
        current_index = opts.current_index, count = opts.count,
    })
    local queued, was_paused = {}, self._paused
    self._paused = true
    for i = 1, #chosen do
        if self:enqueueBook(chosen[i], series, opts) then queued[#queued + 1] = chosen[i] end
    end
    self._paused = was_paused
    if not self._paused and not self._active and #self._queue > 0 then self:_pump() end
    return queued
end

function OfflineDownloader:pause()
    if self._paused then return true end
    self._paused, self._gen = true, self._gen + 1
    self:_cancelInFlightHttp(false)
    if self._active then self:_emitJobEvent("paused", self._active, { reason = "user_paused" }) end
    return true
end

function OfflineDownloader:resume()
    self._paused = false
    if self._active or #self._queue > 0 then self:_pump() end
    return true
end

function OfflineDownloader:cancelBook(book_id)
    local bid = tostring(book_id or "")
    if self._active and self._active.book_id == bid then
        local cancelled = self._active
        self._gen, self._active = self._gen + 1, nil
        self:_cancelInFlightHttp(true)
        self:_cleanupJobTempFiles(cancelled)
        self:_emitJobEvent("cancelled", cancelled)
        if not self._paused then self:_pump() end
        return true
    end
    for i = 1, #self._queue do
        if self._queue[i].book_id == bid then
            local removed = table.remove(self._queue, i)
            self:_cleanupJobTempFiles(removed)
            return true
        end
    end
    return false
end

function OfflineDownloader:cancelAll()
    local had_active = self._active
    local queued = self._queue
    self._gen, self._active, self._queue, self._paused = self._gen + 1, nil, {}, false
    self:_cancelInFlightHttp(true)
    if had_active then self:_cleanupJobTempFiles(had_active) end
    for i = 1, #queued do self:_cleanupJobTempFiles(queued[i]) end
    if had_active then self:_emitJobEvent("cancelled", had_active) end
    return true
end

function OfflineDownloader:_pump()
    if self._pumping then self._pump_pending = true; return end
    self._pumping = true
    repeat
        self._pump_pending = false
        if self._paused or self._inflight_task_id ~= nil then break end
        if self._active == nil then
            if #self._queue == 0 then
                if type(self.on_queue_done) == "function" then pcall(self.on_queue_done, self:getStatus()) end
                break
            end
            self._active, self._last_progress_emit = table.remove(self._queue, 1), nil
        end
        self:_advanceActiveJob()
    until not self._pump_pending
    self._pumping = false
end

function OfflineDownloader:_handleLowSpace(job, space_info)
    self._paused, self._gen = true, self._gen + 1
    self:_cancelInFlightHttp(false)
    self:_emitJobEvent("paused", job, {
        reason = "insufficient_disk_space",
        free_bytes = space_info and space_info.free_bytes or nil,
        required_bytes = space_info and space_info.required_bytes or self.min_free_bytes,
    })
    if type(self.on_low_space) == "function" then pcall(self.on_low_space, job.book_id, space_info) end
end

function OfflineDownloader:_failActiveJob(job, err_msg)
    self._active = nil
    self:_emitJobEvent("error", job, { error = tostring(err_msg or "download_failed") })
    if type(self.on_book_done) == "function" then pcall(self.on_book_done, false, job.book_id, err_msg) end
    self:_pump()
end

function OfflineDownloader:_completeActiveJob(job)
    local m = job.manifest
    m.complete, m.downloaded_at = true, self.now_fn()
    local bdir = self.offline_store.getBookDir(self.scope_key, job.book_id, self.storage_opts)
    if bdir then
        local total_sz = m.cover_file and fileSize(bdir .. "/" .. m.cover_file) or 0
        if m.is_epub and m.epub_file then
            total_sz = total_sz + fileSize(bdir .. "/" .. m.epub_file)
        elseif type(m.pages) == "table" then
            for i = 1, #m.pages do
                if type(m.pages[i].file) == "string" then total_sz = total_sz + fileSize(bdir .. "/" .. m.pages[i].file) end
            end
        end
        m.bytes_size = total_sz
    end
    local ok_w, err_w = self.offline_store.writeManifest(self.scope_key, job.book_id, m, self.storage_opts)
    if not ok_w then self:_failActiveJob(job, err_w or "manifest_write_failed"); return end
    self._active = nil
    self:_emitProgress("complete", {
        book_id = job.book_id, title = job.title, current_page = m.total_pages,
        total_pages = m.total_pages, bytes_size = m.bytes_size, is_epub = m.is_epub == true,
    })
    if type(self.on_book_done) == "function" then pcall(self.on_book_done, true, job.book_id, m) end
    self:_pump()
end

function OfflineDownloader:_ensureJobManifest(job)
    if job.manifest then return job.manifest end
    local existing = self.offline_store.getOfflineBook(self.scope_key, job.book_id, self.storage_opts)
    local m = type(existing) == "table" and existing or {}
    m.schema_version = OfflineStore.SCHEMA_VERSION
    m.scope_key, m.server_origin, m.user_id = self.scope_key, self.server_origin, self.user_id
    m.book_id, m.series_id, m.series_title = job.book_id, job.series_id or m.series_id, job.series_title or m.series_title
    m.title = job.title or m.title or job.book_id
    m.book_number = job.book_number ~= nil and job.book_number or m.book_number
    m.is_epub, m.virtual_chapter, m.complete = job.is_epub == true, job.virtual_chapter == true, false
    if type(m.progress) ~= "table" then
        local rp = getReadProgress(job.book)
        local p = rp and tonumber(rp.page)
        m.progress = {
            page = (p and p >= 1) and math.floor(p) or nil,
            completed = rp and rp.completed == true or false,
            updated_at = self.now_fn(),
        }
    end
    m.pages = type(m.pages) == "table" and m.pages or {}
    m.total_pages = tonumber(m.total_pages) or 0
    m.cached_pages = tonumber(m.cached_pages) or 0
    m.bytes_size = tonumber(m.bytes_size) or 0
    job.manifest = m
    return m
end

function OfflineDownloader:_streamToPart(url, headers, sink_path, expected_kind, extra, cb)
    local pool = self:_getPool()
    if type(pool) ~= "table" or type(pool.enqueue) ~= "function" then cb(false, "pool_unavailable"); return end
    if type(self.offline_store.ensureParentDir) == "function" then
        local ok_dir, err_dir = self.offline_store.ensureParentDir(sink_path)
        if not ok_dir then cb(false, err_dir or "ensure_parent_dir_failed"); return end
    end
    local gen = self._gen
    local keep_resume_part = type(extra) == "table" and extra.keep_resume_part == true
    local resume_part_path = sink_path .. ".part"
    local req = {
        url = url, method = "GET", headers = HttpWorker.stripForbiddenHeaders(headers or {}),
        lane = HttpWorker.LANE_DOWNLOAD, sink_path = sink_path,
        resume_from_bytes = type(extra) == "table" and extra.resume_from_bytes or nil,
        insecure_tls = type(self.api_client) == "table" and self.api_client.insecure_tls == true,
        custom_cafile = type(self.api_client) == "table" and self.api_client.custom_cafile or nil,
    }
    self._inflight_part_path = sink_path
    self._inflight_resume_part_path = resume_part_path
    self._inflight_keep_resume_part = keep_resume_part
    local finished_sync, tid = false, nil
    tid = pool:enqueue(req, function(res)
        finished_sync = true
        if self._inflight_task_id == tid then self._inflight_task_id = nil end
        if self._inflight_part_path == sink_path then
            self._inflight_part_path = nil
            self._inflight_resume_part_path = nil
            self._inflight_keep_resume_part = false
        end
        if gen ~= self._gen or self._paused then
            -- Never clobber a live resumed request writing the same stage/part path.
            if self._inflight_part_path ~= sink_path then
                pcall(os.remove, sink_path)
                if not (keep_resume_part and self._paused) then
                    pcall(os.remove, resume_part_path)
                end
            end
            return
        end
        res = type(res) == "table" and res or { ok = false, error = "empty_response" }
        if not res.ok then
            pcall(os.remove, sink_path)
            local st = tonumber(res.status)
            local non_resumable_4xx = (st ~= nil and st >= 400 and st < 500 and st ~= 408 and st ~= 429)
            if (not keep_resume_part) or non_resumable_4xx then
                pcall(os.remove, resume_part_path)
            end
            cb(false, res.error or (res.status and ("HTTP " .. tostring(res.status))) or "download_failed")
            return
        end
        if fileSize(sink_path) <= 0 and type(res.body) == "string" and #res.body > 0 then
            local ok_w, err_w = self.offline_store.atomicWritePart(sink_path, res.body, self.storage_opts)
            if not ok_w then cb(false, err_w or "write_part_failed"); return end
        end
        local ok_v, err_v = self.offline_store.validateFileMagic(sink_path, expected_kind)
        if not ok_v then
            pcall(os.remove, sink_path)
            pcall(os.remove, resume_part_path)
            cb(false, err_v or "invalid_payload")
            return
        end
        pcall(os.remove, resume_part_path)
        cb(true, nil, fileSize(sink_path))
    end, type(extra) == "table" and extra.on_chunk or nil)
    if not finished_sync and tid ~= nil then self._inflight_task_id = tid end
end

function OfflineDownloader:_buildAuthHeaders(accept)
    if type(self.api_client) == "table" and type(self.api_client._buildHeaders) == "function" then
        return self.api_client:_buildHeaders({ Accept = accept or "*/*" })
    end
    local h = { Accept = accept or "*/*" }
    if type(self.api_client) == "table" and type(self.api_client.api_key) == "string" and self.api_client.api_key ~= "" then
        h["X-API-Key"] = self.api_client.api_key
    end
    return HttpWorker.stripForbiddenHeaders(h)
end

function OfflineDownloader:_downloadCoverBestEffort(job, next_step)
    local bdir = self.offline_store.getBookDir(self.scope_key, job.book_id, self.storage_opts)
    local cover_final = bdir .. "/cover.jpg"
    if fileSize(cover_final) > 0 then
        job.manifest.cover_file, job.step = "cover.jpg", next_step
        self:_pump(); return
    end
    local thumb_url = (type(self.api_client) == "table" and type(self.api_client.buildThumbnailUrl) == "function")
        and self.api_client:buildThumbnailUrl("book", job.book_id) or nil
    if type(thumb_url) ~= "string" or thumb_url == "" then job.step = next_step; self:_pump(); return end
    local cover_stage = cover_final .. ".tmp"
    self:_streamToPart(thumb_url, self:_buildAuthHeaders("image/*, */*"), cover_stage, "image", nil, function(ok)
        if ok and self.offline_store.commitPartFile(cover_stage, cover_final, self:_commitOpts("image")) then
            job.manifest.cover_file = "cover.jpg"
        end
        job.step = next_step
        self:_pump()
    end)
end

local function makePageEntry(pnum, rel_file, pinfo, sz)
    return {
        number = pnum, file = rel_file, width = pinfo.width or 0, height = pinfo.height or 0,
        media_type = pinfo.media_type or "", size_bytes = sz or 0,
    }
end

function OfflineDownloader:_advanceEpubStep(job, m)
    local bdir, b_err = self.offline_store.getBookDir(self.scope_key, job.book_id, self.storage_opts)
    if not bdir then self:_failActiveJob(job, b_err); return end
    local epub_final = bdir .. "/book.epub"
    if fileSize(epub_final) > 0 then
        m.epub_file, m.total_pages = "book.epub", math.max(1, tonumber(m.total_pages) or 1)
        m.cached_pages, job.current_page, job.total_pages, job.step = m.total_pages, m.total_pages, m.total_pages, "epub_cover"
        self:_pump(); return
    end
    local ok_sp, _, sp_info = self.offline_store.checkFreeDiskSpace(self:_diskCheckOpts())
    if not ok_sp then self:_handleLowSpace(job, sp_info); return end
    if type(self.api_client) ~= "table" then self:_failActiveJob(job, "api_client_unavailable"); return end

    local enc_id = tostring(job.book_id):gsub("([^A-Za-z0-9%-_%.~])", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end)
    local epub_url = (self.api_client.server_url or "") .. "/api/v1/books/" .. enc_id .. "/file"
    local epub_stage = epub_final .. ".tmp"
    local epub_part = epub_stage .. ".part"
    local resume_bytes = fileSize(epub_part)
    self:_streamToPart(epub_url, self:_buildAuthHeaders("application/epub+zip, application/octet-stream, */*"), epub_stage, "epub", {
        resume_from_bytes = resume_bytes > 0 and resume_bytes or nil,
        keep_resume_part = true,
        on_chunk = function(loaded, total)
            self:_emitJobEvent("progress", job, { bytes_loaded = loaded, bytes_total = total, is_epub = true })
        end,
    }, function(ok, err_msg)
        if not ok then self:_failActiveJob(job, err_msg); return end
        local ok_c, err_c = self.offline_store.commitPartFile(epub_stage, epub_final, self:_commitOpts("epub"))
        pcall(os.remove, epub_part)
        if not ok_c then self:_failActiveJob(job, err_c or "epub_commit_failed"); return end
        m.epub_file, m.total_pages = "book.epub", math.max(1, tonumber(m.total_pages) or 1)
        m.cached_pages, job.current_page, job.total_pages = m.total_pages, m.total_pages, m.total_pages
        self.offline_store.writeManifest(self.scope_key, job.book_id, m, self.storage_opts)
        job.step = "epub_cover"; self:_pump()
    end)
end

function OfflineDownloader:_advanceComicPageStep(job, m)
    local plist, idx = job.page_list or {}, job.next_page_idx or 1
    if idx > #plist then job.step = "finish"; self:_pump(); return end
    local pinfo = plist[idx]
    local pnum = pinfo.number or idx
    local rel_file = self.offline_store.getPageFilename(pnum)
    local final_path = self.offline_store.getBookDir(self.scope_key, job.book_id, self.storage_opts) .. "/" .. rel_file

    -- Page-level resume: skip already-downloaded valid page files without re-fetching.
    local existing_path = self.offline_store.getOfflinePagePath(self.scope_key, job.book_id, pnum, self.storage_opts)
    if existing_path then
        m.pages[idx] = makePageEntry(pnum, rel_file, pinfo, fileSize(existing_path))
        m.cached_pages, job.current_page, job.next_page_idx = math.max(m.cached_pages or 0, idx), idx, idx + 1
        self:_emitJobEvent("progress", job, { total_pages = #plist, resumed_page = true })
        self:_pump(); return
    end

    local ok_sp, _, sp_info = self.offline_store.checkFreeDiskSpace(self:_diskCheckOpts())
    if not ok_sp then self:_handleLowSpace(job, sp_info); return end
    if type(self.api_client) ~= "table" or type(self.api_client.buildPageRequest) ~= "function" then
        self:_failActiveJob(job, "api_client_missing_buildPageRequest"); return
    end
    local req, req_err = self.api_client:buildPageRequest(
        job.book_id, { page = pnum, lane = HttpWorker.LANE_DOWNLOAD }, { lane = HttpWorker.LANE_DOWNLOAD, bypass_low_bw = false }
    )
    if not req then self:_failActiveJob(job, req_err or "build_page_request_failed"); return end

    local stage_path = final_path .. ".tmp"
    self:_streamToPart(req.url, req.headers, stage_path, "image", nil, function(ok, err_msg, sz)
        if not ok then self:_failActiveJob(job, err_msg); return end
        local ok_c, err_c = self.offline_store.commitPartFile(stage_path, final_path, self:_commitOpts("image"))
        if not ok_c then self:_failActiveJob(job, err_c or "page_commit_failed"); return end
        local actual_sz = sz or fileSize(final_path)
        m.pages[idx] = makePageEntry(pnum, rel_file, pinfo, actual_sz)
        m.cached_pages, m.bytes_size = idx, (tonumber(m.bytes_size) or 0) + actual_sz
        self.offline_store.writeManifest(self.scope_key, job.book_id, m, self.storage_opts)
        job.current_page, job.next_page_idx = idx, idx + 1
        self:_emitJobEvent("progress", job, { total_pages = #plist })
        self:_pump()
    end)
end

function OfflineDownloader:_advanceActiveJob()
    local job = self._active
    if not job then return end
    local m = self:_ensureJobManifest(job)

    if job.step == "init" then
        self:_emitJobEvent("start", job, { current_page = 0, total_pages = m.total_pages, is_epub = job.is_epub == true })
        job.step = job.is_epub and "epub_file" or "fetch_pages"; self:_pump()
    elseif job.step == "epub_file" then self:_advanceEpubStep(job, m)
    elseif job.step == "epub_cover" then self:_downloadCoverBestEffort(job, "finish")
    elseif job.step == "fetch_pages" then
        if type(job.pages_override) == "table" and #job.pages_override > 0 then
            job.page_list = normalizePagesList(job.pages_override)
            m.total_pages, job.total_pages, job.next_page_idx = #job.page_list, #job.page_list, 1
            self.offline_store.writeManifest(self.scope_key, job.book_id, m, self.storage_opts)
            job.step = "comic_cover"; self:_pump(); return
        end
        if type(self.api_client) ~= "table" or type(self.api_client.getBookPages) ~= "function" then
            self:_failActiveJob(job, "api_client_missing_getBookPages"); return
        end
        local gen, finished_sync = self._gen, false
        local tid = self.api_client:getBookPages(job.book_id, function(ok, data)
            finished_sync, self._inflight_task_id = true, nil
            if gen ~= self._gen or self._paused then return end
            if not ok then self:_failActiveJob(job, data or "get_pages_failed"); return end
            local plist = normalizePagesList(data)
            if #plist == 0 then self:_failActiveJob(job, "empty_book_pages"); return end
            job.page_list, m.total_pages, job.total_pages, job.next_page_idx = plist, #plist, #plist, 1
            self.offline_store.writeManifest(self.scope_key, job.book_id, m, self.storage_opts)
            job.step = "comic_cover"; self:_pump()
        end)
        if not finished_sync and tid ~= nil then self._inflight_task_id = tid end
    elseif job.step == "comic_cover" then self:_downloadCoverBestEffort(job, "comic_pages")
    elseif job.step == "comic_pages" then self:_advanceComicPageStep(job, m)
    elseif job.step == "finish" then self:_completeActiveJob(job) end
end

return OfflineDownloader
