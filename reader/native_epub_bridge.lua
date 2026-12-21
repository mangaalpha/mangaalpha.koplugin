--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Online text/DRM EPUB native KOReader ReaderUI handoff, index-2 onEndOfBook
continuation hook, anti-400 progress mapper, 10s debounced outbox/API push,
and Android onCloseDocument/onSuspend recursion guard (UD-05, AT-11).
--]]--

local ok_lfs, lfs = pcall(require, "lfs")
if not ok_lfs then
    lfs = nil
end

local Launcher = require("launcher")
local Storage = require("storage")

local NativeEpubBridge = {}
NativeEpubBridge.__index = NativeEpubBridge

-- Locked by docs/DECISIONS.md (AT-11): EPUB temp-cache disk margin & progress push debounce.
NativeEpubBridge.EPUB_CACHE_MIN_FREE_MARGIN_BYTES = 33554432
NativeEpubBridge.READER_PROGRESS_DEBOUNCE_SEC = 10

local NON_EPUB_PROFILES = {
    DIVINA = true,
    PDF = true,
    CBZ = true,
    CBR = true,
    CB7 = true,
    CBT = true,
    ARCHIVE = true,
}

local NON_EPUB_EXTS = {
    cbz = true,
    cbr = true,
    cb7 = true,
    cbt = true,
    zip = true,
    rar = true,
    ["7z"] = true,
    pdf = true,
}

local default_instance = nil

-- ============================================================================
-- Internal Helpers
-- ============================================================================

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local dot_name = mod_name:gsub("/", ".")
        local ok_dot, mod_dot = pcall(require, dot_name)
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local function extractLowerExt(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end
    local clean = raw:gsub("[?#].*$", "")
    local ext = clean:match("%.([A-Za-z0-9]+)$")
    if ext then
        return string.lower(ext)
    end
    return nil
end

local function parentDir(path)
    if type(path) ~= "string" or path == "" then
        return "."
    end
    local clean = path:gsub("/+$", "")
    if clean == "" then
        return "/"
    end
    local parent = clean:match("^(.*)/[^/]+$")
    if not parent then
        return "."
    end
    if parent == "" then
        return "/"
    end
    return parent
end

local function findExistingDir(dir)
    if not lfs or type(dir) ~= "string" or dir == "" then
        return dir
    end
    local cur = dir
    for _step = 1, 16 do
        local attr = lfs.attributes(cur)
        if attr and attr.mode == "directory" then
            return cur
        end
        local p = parentDir(cur)
        if p == cur or p == "" or p == "." then
            break
        end
        cur = p
    end
    return dir
end

local function defaultFileExists(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    if lfs then
        local attr = lfs.attributes(path)
        return type(attr) == "table" and attr.mode == "file" and (tonumber(attr.size) or 0) > 0
    end
    local fh = io.open(path, "rb")
    if not fh then
        return false
    end
    local size = fh:seek("end")
    fh:close()
    return (tonumber(size) or 0) > 0
end

local function probeFreeBytes(dir, free_bytes_fn)
    if type(free_bytes_fn) == "function" then
        local ok, bytes = pcall(free_bytes_fn, dir)
        if ok and type(bytes) == "number" then
            return bytes
        end
        return nil
    end

    local probe_dir = findExistingDir(dir)

    local ffi_util = safeRequire("ffi/util")
    if type(ffi_util) == "table" and type(ffi_util.statvfs) == "function" then
        local ok_sv, sv = pcall(ffi_util.statvfs, probe_dir)
        if ok_sv then
            if type(sv) == "number" then
                return sv
            elseif type(sv) == "table" then
                local bavail = tonumber(sv.bavail or sv.f_bavail)
                local frsize = tonumber(sv.frsize or sv.f_frsize or sv.bsize or sv.f_bsize)
                if bavail and frsize then
                    return bavail * frsize
                end
            end
        end
    end

    -- Safe POSIX df fallback only when path contains strictly shell-safe characters.
    if type(probe_dir) == "string" and probe_dir:match("^[A-Za-z0-9_./-]+$") then
        local ok_p, pipe = pcall(io.popen, "df -kP '" .. probe_dir .. "' 2>/dev/null", "r")
        if ok_p and pipe then
            pipe:read("*l")
            local line = pipe:read("*l")
            pipe:close()
            if type(line) == "string" then
                local avail_kb = line:match("^%S+%s+%d+%s+%d+%s+(%d+)")
                local kb = tonumber(avail_kb)
                if kb then
                    return kb * 1024
                end
            end
        end
    end

    return nil
end

local function getPluginDocument(plugin)
    if type(plugin) == "table" and type(plugin.ui) == "table" then
        return plugin.ui.document
    end
    return nil
end

local function getDocumentFile(doc)
    if type(doc) ~= "table" then
        return nil
    end
    if type(doc.file) == "string" and doc.file ~= "" then
        return doc.file
    end
    if type(doc.file_path) == "string" and doc.file_path ~= "" then
        return doc.file_path
    end
    return nil
end

local function isFixedPageDocument(doc)
    return type(doc) == "table"
        and type(doc.info) == "table"
        and doc.info.has_pages == true
end

local function extractPercentFromPosUpdate(plugin, doc, arg1, arg2)
    if type(arg2) == "number" and arg2 >= 0 and arg2 <= 1 then
        return arg2
    end
    if type(arg1) == "number" and arg1 > 0 and arg1 <= 1 then
        return arg1
    end
    if type(doc) == "table" and type(doc.getCurrentPercent) == "function" then
        local ok_p, pct = pcall(doc.getCurrentPercent, doc)
        if ok_p and type(pct) == "number" then
            return pct
        end
    end
    if type(plugin) == "table" and type(plugin.ui) == "table"
        and type(plugin.ui.rolling) == "table"
        and type(plugin.ui.rolling.current_percent) == "number" then
        return plugin.ui.rolling.current_percent
    end
    return nil
end

local function extractPercentFromPageUpdate(plugin, doc, page)
    if type(doc) == "table" and type(doc.getCurrentPercent) == "function" then
        local ok_p, pct = pcall(doc.getCurrentPercent, doc)
        if ok_p and type(pct) == "number" then
            return pct
        end
    end
    if type(plugin) == "table" and type(plugin.ui) == "table"
        and type(plugin.ui.rolling) == "table"
        and type(plugin.ui.rolling.current_percent) == "number" then
        return plugin.ui.rolling.current_percent
    end
    if type(doc) == "table" and type(doc.getPageCount) == "function" and type(page) == "number" and page > 0 then
        local ok_c, total = pcall(doc.getPageCount, doc)
        if ok_c and type(total) == "number" and total > 0 then
            return page / total
        end
    end
    if type(page) == "number" and page > 0 and page <= 1 then
        return page
    end
    return nil
end

local function findNextBook(book, ctx)
    if type(ctx) ~= "table" then
        return nil, nil
    end
    if type(ctx.next_book) == "table" then
        return ctx.next_book, (tonumber(ctx.index) and (tonumber(ctx.index) + 1) or nil)
    end
    if type(ctx.books) ~= "table" then
        return nil, nil
    end
    local idx = tonumber(ctx.index)
    if not idx and type(book) == "table" and book.id ~= nil then
        local target_id = tostring(book.id)
        for i = 1, #ctx.books do
            local item = ctx.books[i]
            if type(item) == "table" and tostring(item.id or item.book_id or "") == target_id then
                idx = i
                break
            end
        end
    end
    if idx and ctx.books[idx + 1] then
        return ctx.books[idx + 1], idx + 1
    end
    return nil, nil
end

local function resolveRemotePages(book)
    if type(book) ~= "table" then
        return 0
    end
    local media = type(book.media) == "table" and book.media or {}
    local raw = media.pagesCount or media.pages_count or book.pagesCount or book.pages_count or book.page_count
    local n = tonumber(raw)
    if n and n > 0 then
        return math.floor(n)
    end
    return 0
end

-- ============================================================================
-- Pure Classification & Anti-400 Progress Payload Mapper
-- ============================================================================

--- Identify reflowable text/DRM EPUBs eligible for native KOReader ReaderUI handoff.
-- Strictly excludes comics (CBZ/CBR/PDF/DIVINA) and image-pack fixed-layout EPUBs.
function NativeEpubBridge.isTextOrDrmEpub(book)
    if type(book) ~= "table" then
        return false
    end

    local media = type(book.media) == "table" and book.media or {}
    local profile = string.upper(tostring(
        book.mediaProfile or book.media_profile or media.mediaProfile or media.media_profile or ""
    ))
    local media_type = string.lower(tostring(
        book.mediaType or book.media_type or media.mediaType or media.media_type or ""
    ))

    if NON_EPUB_PROFILES[profile] then
        return false
    end

    -- Reject Komga image-pack / DIVINA-compatible EPUBs (handled by streaming manga reader).
    if book.epubDivinaCompatible == true
        or media.epubDivinaCompatible == true
        or book.is_image_pack == true
        or media.is_image_pack == true
        or book.isImageBased == true
        or media.isImageBased == true
        or book.is_image_based == true
        or media.is_image_based == true then
        return false
    end

    local name_candidates = {
        book.url,
        book.filename,
        book.file_name,
        book.fileName,
        book.name,
    }
    local has_epub_ext = false
    for i = 1, #name_candidates do
        local ext = extractLowerExt(name_candidates[i])
        if ext then
            if NON_EPUB_EXTS[ext] then
                return false
            end
            if ext == "epub" then
                has_epub_ext = true
            end
        end
    end

    if profile == "EPUB" then
        return true
    end
    if media_type == "application/epub+zip" then
        return true
    end
    if has_epub_ext then
        return true
    end

    return false
end

--- Map reflowable EPUB reading percentage to strict server `/read-progress` payload.
-- NEVER emits unknown fields (`xpointer`, `percent`) or `page = 0` (prevents HTTP 400).
function NativeEpubBridge.mapEpubProgressPayload(percent, remote_pages, is_completed)
    local pct = tonumber(percent) or 0
    if pct ~= pct then
        pct = 0
    end

    local rp = tonumber(remote_pages)
    if rp then
        rp = math.floor(rp)
    end
    local has_remote = (rp ~= nil and rp > 0)

    if is_completed == true or pct >= 0.99 then
        if has_remote then
            return {
                completed = true,
                page = rp,
            }
        end
        return {
            completed = true,
        }
    end

    if pct <= 0 then
        return nil
    end

    local mapped_page
    if has_remote then
        mapped_page = math.floor(pct * rp + 0.5)
        if mapped_page < 1 then
            mapped_page = 1
        elseif mapped_page > rp then
            mapped_page = rp
        end
    else
        mapped_page = math.floor(pct * 100 + 0.5)
        if mapped_page < 1 then
            mapped_page = 1
        elseif mapped_page > 99 then
            mapped_page = 99
        end
    end

    return {
        page = mapped_page,
        completed = false,
    }
end

-- ============================================================================
-- Singleton & Constructor
-- ============================================================================

function NativeEpubBridge.new(opts)
    opts = type(opts) == "table" and opts or {}
    return setmetatable({
        storage = opts.storage or Storage,
        storage_opts = opts.storage_opts,
        launcher = opts.launcher or Launcher,
        api_client = opts.api_client,
        reader_ui = opts.reader_ui,
        ui_manager = opts.ui_manager,
        scheduler = opts.scheduler,
        free_bytes_fn = opts.free_bytes_fn,
        file_exists_fn = opts.file_exists_fn,
        now_fn = opts.now_fn or os.time,
        debounce_sec = tonumber(opts.debounce_sec) or NativeEpubBridge.READER_PROGRESS_DEBOUNCE_SEC,
        min_free_margin_bytes = tonumber(opts.min_free_margin_bytes)
            or NativeEpubBridge.EPUB_CACHE_MIN_FREE_MARGIN_BYTES,
        _active_session = nil,
        _progress_timer_cb = nil,
    }, NativeEpubBridge)
end

function NativeEpubBridge.default()
    if not default_instance then
        default_instance = NativeEpubBridge.new()
    end
    return default_instance
end

function NativeEpubBridge._resetDefaultForTest()
    if default_instance then
        default_instance:_cancelProgressTimer()
        default_instance._active_session = nil
    end
    default_instance = nil
end

function NativeEpubBridge:getActiveSession()
    return self._active_session
end

function NativeEpubBridge:_getReaderUI(ctx)
    if type(ctx) == "table" and ctx.reader_ui ~= nil then
        return ctx.reader_ui
    end
    if self.reader_ui ~= nil then
        return self.reader_ui
    end
    return safeRequire("apps/reader/readerui")
end

function NativeEpubBridge:_getUIManager()
    if self.ui_manager ~= nil then
        return self.ui_manager
    end
    return safeRequire("ui/uimanager")
end

function NativeEpubBridge:_cancelProgressTimer()
    local cb = self._progress_timer_cb
    if cb == nil then
        return
    end
    self._progress_timer_cb = nil
    if type(self.scheduler) == "table" and type(self.scheduler.unschedule) == "function" then
        pcall(self.scheduler.unschedule, self.scheduler, cb)
        return
    end
    local ui_mgr = self:_getUIManager()
    if type(ui_mgr) == "table" and type(ui_mgr.unschedule) == "function" then
        pcall(ui_mgr.unschedule, ui_mgr, cb)
    end
end

-- INVARIANT(§1.6): Never use UIManager:debounce; debounce progress flushes via explicit scheduleIn/unschedule.
function NativeEpubBridge:_scheduleDebouncedProgressFlush(session)
    self:_cancelProgressTimer()

    local function onTimer()
        self._progress_timer_cb = nil
        if self._active_session ~= session or session.closing == true then
            return
        end
        self:_flushProgressNow(session)
    end

    if type(self.scheduler) == "table" and type(self.scheduler.scheduleIn) == "function" then
        self._progress_timer_cb = onTimer
        self.scheduler:scheduleIn(self.debounce_sec, onTimer)
        return true
    elseif type(self.scheduler) == "function" then
        self._progress_timer_cb = onTimer
        self.scheduler(self.debounce_sec, onTimer)
        return true
    end

    local ui_mgr = self:_getUIManager()
    if type(ui_mgr) == "table" and type(ui_mgr.scheduleIn) == "function" then
        self._progress_timer_cb = onTimer
        ui_mgr:scheduleIn(self.debounce_sec, onTimer)
        return true
    end

    -- Fallback without scheduler: persist immediately to outbox/API.
    self:_flushProgressNow(session)
    return false
end

function NativeEpubBridge:_flushProgressNow(session)
    if type(session) ~= "table" then
        return false, nil
    end
    local payload = NativeEpubBridge.mapEpubProgressPayload(
        session.last_percent,
        session.remote_pages,
        session.last_completed
    )
    if not payload then
        return false, nil
    end

    local storage = session.storage or self.storage
    local storage_opts = session.storage_opts or self.storage_opts
    local api_client = session.api_client or self.api_client

    if storage and type(storage.enqueueProgress) == "function" then
        local outbox_entry = {
            book_id = session.book_id,
            page = payload.page,
            completed = payload.completed == true,
            client_ts = self.now_fn(),
        }
        storage.enqueueProgress(outbox_entry, storage_opts)
    end

    if api_client and type(api_client.patchReadProgress) == "function" then
        api_client:patchReadProgress(session.book_id, payload, function(ok)
            if ok and storage and type(storage.removeProgressOutbox) == "function" then
                storage.removeProgressOutbox(session.book_id, storage_opts)
            end
        end)
    end

    return true, payload
end

function NativeEpubBridge:_handleEndOfBook(session)
    if self._active_session ~= session or session.end_handled == true then
        return false
    end
    session.end_handled = true
    session.last_completed = true
    session.last_percent = 1.0
    session.has_progress = true

    self:_cancelProgressTimer()
    self:_flushProgressNow(session)

    local launcher = session.launcher or self.launcher
    if launcher and type(launcher.setReturnToBookshelf) == "function" then
        launcher.setReturnToBookshelf(true)
    end

    if type(session.next_book) == "table" then
        local next_ctx = {
            books = session.books,
            index = session.next_index,
            series = session.series,
            series_id = session.series_id,
            api_client = session.api_client,
            storage = session.storage,
            storage_opts = session.storage_opts,
            launcher = session.launcher,
            reader_ui = session.reader_ui,
            free_bytes_fn = session.free_bytes_fn,
            file_exists_fn = session.file_exists_fn,
            on_open_next_comic = session.on_open_next_comic,
        }
        if NativeEpubBridge.isTextOrDrmEpub(session.next_book) then
            self:openEpub(session.next_book, next_ctx)
        elseif type(session.on_open_next_comic) == "function" then
            session.on_open_next_comic(session.next_book, next_ctx)
        end
        -- Return true so KOReader's default end-of-book dialog does not fire twice.
        return true
    end

    return false
end

function NativeEpubBridge:_handoffToReaderUI(session, cb)
    self:_cancelProgressTimer()
    self._active_session = session

    local launcher = session.launcher or self.launcher
    if launcher and type(launcher.setReturnToBookshelf) == "function" then
        launcher.setReturnToBookshelf(true)
    end

    local reader_ui = session.reader_ui
    if type(reader_ui) == "table" and type(reader_ui.registerPostInitCallback) == "function" then
        local hooked = false
        reader_ui:registerPostInitCallback(function(rui)
            if hooked or self._active_session ~= session or type(rui) ~= "table" then
                return
            end
            local rui_doc = rui.document
            local rui_file = getDocumentFile(rui_doc)
            if rui_file ~= nil and rui_file ~= session.epub_path then
                return
            end
            hooked = true

            local listener = {
                name = "mangaalpha_epub_end_of_book",
                onEndOfBook = function()
                    return self:_handleEndOfBook(session)
                end,
            }
            -- Insert strictly at index 2 so our onEndOfBook runs ahead of KOReader's built-in handler.
            if #rui >= 1 then
                table.insert(rui, 2, listener)
            else
                rui[2] = listener
            end
        end)
    end

    if type(reader_ui) == "table" and type(reader_ui.showReader) == "function" then
        reader_ui:showReader(session.epub_path)
    end

    if type(cb) == "function" then
        cb(true, {
            epub_path = session.epub_path,
            book_id = session.book_id,
            session = session,
        })
    end
    return true, session.epub_path
end

--- Stream-download (if uncached) and hand off an online text/DRM EPUB to KOReader ReaderUI.
function NativeEpubBridge:openEpub(book, ctx, cb)
    if type(ctx) == "function" and cb == nil then
        cb = ctx
        ctx = nil
    end
    ctx = type(ctx) == "table" and ctx or {}

    if not NativeEpubBridge.isTextOrDrmEpub(book) then
        if type(cb) == "function" then
            cb(false, "not_text_epub")
        end
        return false, "not_text_epub"
    end

    local book_id = tostring(book.id or book.book_id or "")
    if book_id == "" then
        if type(cb) == "function" then
            cb(false, "missing_book_id")
        end
        return false, "missing_book_id"
    end

    local storage = ctx.storage or self.storage
    local storage_opts = ctx.storage_opts or self.storage_opts
    local api_client = ctx.api_client or self.api_client
    local launcher = ctx.launcher or self.launcher
    local reader_ui = self:_getReaderUI(ctx)
    local free_bytes_fn = ctx.free_bytes_fn or self.free_bytes_fn
    local file_exists_fn = ctx.file_exists_fn or self.file_exists_fn or defaultFileExists

    if type(storage.ensureZones) == "function" then
        pcall(storage.ensureZones, storage_opts)
    end

    -- Deterministic cache path preserves KOReader .sdr xpointer sidecars across sessions.
    local epub_path = storage.getEpubCachePath(book_id, storage_opts)
    local next_book, next_index = findNextBook(book, ctx)
    local series_id = book.seriesId or book.series_id
        or (type(ctx.series) == "table" and (ctx.series.id or ctx.series.series_id))
        or ctx.series_id

    local session = {
        book_id = book_id,
        series_id = series_id,
        series = ctx.series,
        book = book,
        epub_path = epub_path,
        remote_pages = resolveRemotePages(book),
        books = ctx.books,
        index = ctx.index,
        next_book = next_book,
        next_index = next_index,
        api_client = api_client,
        storage = storage,
        storage_opts = storage_opts,
        launcher = launcher,
        reader_ui = reader_ui,
        free_bytes_fn = free_bytes_fn,
        file_exists_fn = file_exists_fn,
        on_open_next_comic = ctx.on_open_next_comic or ctx.on_open_book,
        closing = false,
        end_handled = false,
        last_percent = 0,
        last_completed = false,
        has_progress = false,
    }

    if file_exists_fn(epub_path) then
        return self:_handoffToReaderUI(session, cb)
    end

    -- Check partition free-space safety margin (>= 32 MiB) before downloading EPUB.
    local zones = storage.getZones(storage_opts)
    local free_bytes = probeFreeBytes(zones.epub_temp, free_bytes_fn)
    if free_bytes ~= nil and free_bytes < self.min_free_margin_bytes then
        if type(cb) == "function" then
            cb(false, "insufficient_disk_space", {
                free_bytes = free_bytes,
                required_bytes = self.min_free_margin_bytes,
            })
        end
        return false, "insufficient_disk_space"
    end

    if not api_client or type(api_client.downloadEpub) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_missing_downloadEpub")
        end
        return false, "api_client_missing_downloadEpub"
    end

    return api_client:downloadEpub(book_id, epub_path, ctx.download_opts, function(ok, dl_res, dl_meta)
        if not ok then
            if type(cb) == "function" then
                cb(false, dl_res or "epub_download_failed", dl_meta)
            end
            return
        end
        self:_handoffToReaderUI(session, cb)
    end, ctx.on_progress)
end

-- ============================================================================
-- ReaderUI Document Lifecycle Hooks (forwarded from main.lua:_forwardEpubEvent)
-- ============================================================================

function NativeEpubBridge:_matchActiveSession(plugin)
    local session = self._active_session
    if not session or session.closing == true then
        return nil, nil
    end
    local doc = getPluginDocument(plugin)
    local doc_file = getDocumentFile(doc)
    if doc_file ~= nil and doc_file ~= session.epub_path then
        return nil, nil
    end
    return session, doc
end

function NativeEpubBridge:onDocSettingsLoad(plugin, doc_settings)
    local session = self:_matchActiveSession(plugin)
    if not session then
        return false
    end
    session.doc_settings = doc_settings
    if type(doc_settings) == "table" and type(doc_settings.readSetting) == "function" then
        local ok_p, pct = pcall(doc_settings.readSetting, doc_settings, "percent_finished")
        if ok_p and type(pct) == "number" and pct > 0 then
            session.last_percent = pct
        end
    end
    return true
end

function NativeEpubBridge:onReaderReady(plugin)
    local session = self:_matchActiveSession(plugin)
    if not session then
        return false
    end
    session.reader_ready = true
    return true
end

function NativeEpubBridge:_recordProgressSample(session, pct)
    if type(pct) ~= "number" or pct ~= pct or pct <= 0 then
        return false
    end
    if pct > 1 then
        pct = 1
    end
    session.last_percent = pct
    session.has_progress = true
    if pct >= 0.99 then
        session.last_completed = true
    end
    self:_scheduleDebouncedProgressFlush(session)
    return true
end

function NativeEpubBridge:onPageUpdate(plugin, page)
    local session, doc = self:_matchActiveSession(plugin)
    if not session then
        return false
    end
    -- Reflowable EPUBs only: skip fixed-page documents (doc.info.has_pages == true).
    if isFixedPageDocument(doc) then
        return false
    end
    local pct = extractPercentFromPageUpdate(plugin, doc, page)
    return self:_recordProgressSample(session, pct)
end

function NativeEpubBridge:onPosUpdate(plugin, pos, percent)
    local session, doc = self:_matchActiveSession(plugin)
    if not session then
        return false
    end
    if isFixedPageDocument(doc) then
        return false
    end
    local pct = extractPercentFromPosUpdate(plugin, doc, pos, percent)
    return self:_recordProgressSample(session, pct)
end

function NativeEpubBridge:onSuspend(plugin)
    local session = self._active_session
    if not session or session.closing == true then
        return false
    end
    local doc = getPluginDocument(plugin)
    local doc_file = getDocumentFile(doc)
    if doc_file ~= nil and doc_file ~= session.epub_path then
        return false
    end
    self:_cancelProgressTimer()
    if session.has_progress then
        self:_flushProgressNow(session)
    end
    return true
end

function NativeEpubBridge:onResume(_plugin)
    local session = self._active_session
    if not session or session.closing == true then
        return false
    end
    return true
end

function NativeEpubBridge:onCloseDocument(plugin)
    local session = self._active_session
    if not session or session.closing == true then
        return false
    end
    local doc = getPluginDocument(plugin)
    local doc_file = getDocumentFile(doc)
    if doc_file ~= nil and doc_file ~= session.epub_path then
        return false
    end

    -- First line on matching session: shield re-entrant onSuspend/onResume (prevents Android Wi-Fi dialog loop).
    session.closing = true
    self:_cancelProgressTimer()

    if session.has_progress then
        self:_flushProgressNow(session)
    end

    local launcher = session.launcher or self.launcher
    if launcher and type(launcher.setReturnToBookshelf) == "function" then
        launcher.setReturnToBookshelf(true)
    end

    if self._active_session == session then
        self._active_session = nil
    end
    return true
end

return NativeEpubBridge
