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

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Launcher = require("launcher")
local Storage = require("storage")
local OffloadClient = require("reader.offload_client")

local unpack_fn = unpack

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

--- Identify any `.epub` file candidate even when server scan optimistically marks
-- `epubDivinaCompatible = true` prior to first-open layout probing (Zero Implicit
-- Archive Opening). Used as the safe gate for StreamReader HTTP 422 fallback handoff.
function NativeEpubBridge.isEpubFileCandidate(book)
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
    if profile == "EPUB" or media_type == "application/epub+zip" then
        return true
    end
    local name_candidates = {
        book.url,
        book.filename,
        book.file_name,
        book.fileName,
        book.name,
    }
    for i = 1, #name_candidates do
        if extractLowerExt(name_candidates[i]) == "epub" then
            return true
        end
    end
    return false
end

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
        plugin = opts.plugin,
        storage = opts.storage or Storage,
        storage_opts = opts.storage_opts,
        offline_store = opts.offline_store,
        scope_key = opts.scope_key,
        launcher = opts.launcher or Launcher,
        api_client = opts.api_client,
        api_client_factory = opts.api_client_factory,
        device_id = opts.device_id,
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
        _owned_clients = {},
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
        default_instance:onExit()
    end
    default_instance = nil
end

function NativeEpubBridge:onExit()
    self:_cancelProgressTimer()
    local active = self._active_session
    self._active_session = nil
    if type(active) == "table" then
        self:_closeSessionApiClient(active)
    end
    if type(self._owned_clients) == "table" then
        local clients = {}
        for client in pairs(self._owned_clients) do
            clients[#clients + 1] = client
        end
        self._owned_clients = {}
        for i = 1, #clients do
            local client = clients[i]
            if type(client) == "table" and type(client.close) == "function" then
                pcall(client.close, client)
            end
        end
    end
end

function NativeEpubBridge:getActiveSession()
    return self._active_session
end

function NativeEpubBridge:_isClientClosed(client)
    if type(client) ~= "table" then
        return true
    end
    if client._closed == true then
        return true
    end
    if type(client.pool) == "table" and client.pool._closed == true then
        return true
    end
    return false
end

function NativeEpubBridge:_resolveDeviceId(session, fallback_client, auth_hint)
    local raw_id = nil
    if type(session) == "table" and type(session.device_id) == "string" and session.device_id ~= "" then
        raw_id = session.device_id
    elseif type(fallback_client) == "table" and type(fallback_client.device_id) == "string"
        and fallback_client.device_id ~= "" then
        raw_id = fallback_client.device_id
    elseif type(self.device_id) == "string" and self.device_id ~= "" then
        raw_id = self.device_id
    elseif type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok, sid = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok and type(sid) == "string" and sid ~= "" then
            raw_id = sid
        end
    end
    if not raw_id and type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        raw_id = DEVICE_ID
    end
    local persisted_id = (type(auth_hint) == "table" and type(auth_hint.device_id) == "string"
        and auth_hint.device_id ~= "") and auth_hint.device_id or nil
    if not persisted_id then
        local storage = (type(session) == "table" and session.storage) or self.storage
        local storage_opts = (type(session) == "table" and session.storage_opts) or self.storage_opts
        if storage and type(storage.loadConfig) == "function" then
            local ok_cfg, cfg = pcall(storage.loadConfig, storage_opts)
            if ok_cfg and type(cfg) == "table" and type(cfg.auth) == "table"
                and type(cfg.auth.device_id) == "string" and cfg.auth.device_id ~= "" then
                persisted_id = cfg.auth.device_id
            end
        end
    end
    local clean_id = OffloadClient.sanitizeDeviceId(raw_id, persisted_id)
    return clean_id
end

local function resolveDedicatedProxyFields(auth, fallback_client)
    local fb_cfg = (type(fallback_client) == "table" and type(fallback_client.proxy_config) == "table")
        and fallback_client.proxy_config or nil
    local fb_mode = (fb_cfg and (fb_cfg.mode ~= nil and fb_cfg.mode or fb_cfg.proxy_mode))
        or (type(fallback_client) == "table" and fallback_client.proxy_mode)
        or nil
    local fb_url = (fb_cfg and (fb_cfg.url ~= nil and fb_cfg.url or fb_cfg.proxy_url))
        or (type(fallback_client) == "table" and fallback_client.proxy_url)
        or nil
    local fb_user = (fb_cfg and (fb_cfg.username ~= nil and fb_cfg.username or fb_cfg.proxy_username))
        or (type(fallback_client) == "table" and fallback_client.proxy_username)
        or nil
    local fb_pass = (fb_cfg and (fb_cfg.password ~= nil and fb_cfg.password or fb_cfg.proxy_password))
        or (type(fallback_client) == "table" and fallback_client.proxy_password)
        or nil

    local raw_mode = type(auth) == "table" and rawget(auth, "proxy_mode") or nil
    local raw_url = type(auth) == "table" and rawget(auth, "proxy_url") or nil
    local raw_user = type(auth) == "table" and rawget(auth, "proxy_username") or nil
    local raw_pass = type(auth) == "table" and rawget(auth, "proxy_password") or nil

    -- When auth explicitly persisted a non-empty proxy_mode, cfg.auth is authoritative
    -- and must not be overwritten by a stale fallback_client.
    if type(raw_mode) == "string" and raw_mode ~= "" then
        return raw_mode,
            raw_url ~= nil and raw_url or auth.proxy_url,
            raw_user ~= nil and raw_user or auth.proxy_username,
            raw_pass ~= nil and raw_pass or auth.proxy_password
    end

    local proxy_mode = raw_mode
    if proxy_mode == nil then
        proxy_mode = fb_mode
    end
    if proxy_mode == nil and type(auth) == "table" then
        proxy_mode = auth.proxy_mode
    end

    local proxy_url = raw_url
    if proxy_url == nil then
        proxy_url = fb_url
    end
    if proxy_url == nil and type(auth) == "table" then
        proxy_url = auth.proxy_url
    end

    local proxy_username = raw_user
    if proxy_username == nil then
        proxy_username = fb_user
    end
    if proxy_username == nil and type(auth) == "table" then
        proxy_username = auth.proxy_username
    end

    local proxy_password = raw_pass
    if proxy_password == nil then
        proxy_password = fb_pass
    end
    if proxy_password == nil and type(auth) == "table" then
        proxy_password = auth.proxy_password
    end

    return proxy_mode, proxy_url, proxy_username, proxy_password
end

function NativeEpubBridge:_createDedicatedApiClient(session, fallback_client)
    local storage = (type(session) == "table" and session.storage) or self.storage
    local storage_opts = (type(session) == "table" and session.storage_opts) or self.storage_opts

    local auth = {}
    if storage and type(storage.loadConfig) == "function" then
        local ok_cfg, cfg = pcall(storage.loadConfig, storage_opts)
        if ok_cfg and type(cfg) == "table" and type(cfg.auth) == "table" then
            auth = cfg.auth
        end
    end

    local server_url = (type(auth.server_url) == "string" and auth.server_url ~= "")
        and auth.server_url
        or (type(fallback_client) == "table" and fallback_client.server_url)
        or ""
    local api_key = (type(auth.api_key) == "string" and auth.api_key ~= "")
        and auth.api_key
        or (type(fallback_client) == "table" and fallback_client.api_key)
        or nil
    local insecure_tls = auth.insecure_tls == true
        or (auth.insecure_tls == nil and type(fallback_client) == "table" and fallback_client.insecure_tls == true)
    local custom_cafile = type(fallback_client) == "table" and fallback_client.custom_cafile or nil
    local diag_logger = (type(session) == "table" and session.diag)
        or (type(fallback_client) == "table" and fallback_client.diag_logger)
        or nil
    local proxy_mode, proxy_url, proxy_username, proxy_password =
        resolveDedicatedProxyFields(auth, fallback_client)

    local username = (type(auth.username) == "string" and auth.username ~= "")
        and auth.username
        or (type(fallback_client) == "table" and type(fallback_client.username) == "string"
            and fallback_client.username ~= "" and fallback_client.username)
        or nil
    local scope_key = (type(session) == "table" and type(session.scope_key) == "string"
            and session.scope_key ~= "" and session.scope_key)
        or (type(fallback_client) == "table" and type(fallback_client.scope_key) == "string"
            and fallback_client.scope_key ~= "" and fallback_client.scope_key)
        or nil
    local client_opts = {
        server_url = server_url,
        api_key = api_key,
        username = username,
        scope_key = scope_key,
        insecure_tls = insecure_tls,
        custom_cafile = custom_cafile,
        proxy_mode = proxy_mode,
        proxy_url = proxy_url,
        proxy_username = proxy_username,
        proxy_password = proxy_password,
        device_id = self:_resolveDeviceId(session, fallback_client, auth),
        storage = storage,
        storage_opts = storage_opts,
        diag_logger = diag_logger,
    }

    local factory = (type(session) == "table" and session.api_client_factory) or self.api_client_factory
    local inst = nil
    if type(factory) == "function" then
        local ok_f, created = pcall(factory, client_opts)
        if ok_f and type(created) == "table" then
            inst = created
        end
    else
        local ApiClient = safeRequire("api_client")
        if type(ApiClient) == "table" and type(ApiClient.new) == "function" then
            local ok_new, created = pcall(ApiClient.new, client_opts)
            if ok_new and type(created) == "table" then
                inst = created
            end
        end
    end

    if inst and type(session) == "table" then
        session._owned_api_client = inst
        self._owned_clients = self._owned_clients or {}
        self._owned_clients[inst] = true
    end
    return inst
end

--- Resolve an alive ApiClient for an EPUB session.
-- Reuses injected mock clients, but creates a dedicated ApiClient from Storage.loadConfig
-- whenever the FileManager-owned client/pool is closed (or owned by FileManager post-handoff).
function NativeEpubBridge:_ensureSessionApiClient(session)
    if type(session) ~= "table" then
        return self.api_client
    end
    if session._owned_api_client and not self:_isClientClosed(session._owned_api_client) then
        return session._owned_api_client
    end

    local candidate = session.api_client or self.api_client
    local closed = self:_isClientClosed(candidate)
    local fm_owned_pool = type(candidate) == "table"
        and candidate._owns_pool == true
        and type(candidate.pool) == "table"

    if candidate and not closed and not (session.handed_off == true and fm_owned_pool) then
        return candidate
    end

    local dedicated = self:_createDedicatedApiClient(session, candidate)
    if dedicated then
        return dedicated
    end
    if candidate and not closed then
        return candidate
    end
    return nil
end

function NativeEpubBridge:_closeSessionApiClient(session)
    if type(session) ~= "table" then
        return
    end
    local owned = session._owned_api_client
    session._owned_api_client = nil
    if owned then
        if type(self._owned_clients) == "table" then
            self._owned_clients[owned] = nil
        end
        if type(owned.close) == "function" then
            pcall(owned.close, owned)
        end
    end
end

function NativeEpubBridge:_createEndOfBookListener(plugin, session)
    local bridge = self
    local listener_spec = {
        name = "mangaalpha_epub_end_of_book",
        _mangaalpha_epub_eob = true,
        _session = session,
        onEndOfBook = function()
            return bridge:onEndOfBook(plugin)
        end,
    }

    local EventListener = safeRequire("ui/widget/eventlistener")
    if type(EventListener) == "table" and type(EventListener.new) == "function" then
        local ok_new, inst = pcall(EventListener.new, EventListener, listener_spec)
        if ok_new and type(inst) == "table" and type(inst.handleEvent) == "function" then
            return inst
        end
    end

    listener_spec.handleEvent = function(self_listener, event)
        if type(event) ~= "table" then
            return nil
        end
        local handler_name = event.handler
        if type(handler_name) ~= "string" and type(event.name) == "string" then
            handler_name = "on" .. event.name
        end
        local fn = type(handler_name) == "string" and self_listener[handler_name] or nil
        if type(fn) == "function" then
            if type(event.args) == "table" then
                return fn(self_listener, unpack_fn(event.args))
            end
            return fn(self_listener)
        end
        return nil
    end

    return listener_spec
end

function NativeEpubBridge:_attachEndOfBookListener(target_ui, plugin, session)
    if type(target_ui) ~= "table" or type(session) ~= "table" then
        return nil
    end

    local scan_limit = math.max(#target_ui, 2)
    for i = 1, scan_limit do
        local child = target_ui[i]
        if type(child) == "table"
            and (child._mangaalpha_epub_eob == true or child.name == "mangaalpha_epub_end_of_book") then
            if child._session ~= session then
                child._session = session
                child.onEndOfBook = function()
                    return self:onEndOfBook(plugin)
                end
            end
            session.eob_listener_attached = true
            return child
        end
    end

    local listener = self:_createEndOfBookListener(plugin, session)
    -- Insert strictly at index 2 so our onEndOfBook runs ahead of KOReader's built-in handler.
    if #target_ui >= 1 then
        table.insert(target_ui, 2, listener)
    else
        target_ui[2] = listener
    end
    session.eob_listener_attached = true
    return listener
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

function NativeEpubBridge:_flushProgressNow(session, on_done)
    if type(session) ~= "table" then
        if type(on_done) == "function" then
            on_done(false, nil)
        end
        return false, nil
    end
    local payload = NativeEpubBridge.mapEpubProgressPayload(
        session.last_percent,
        session.remote_pages,
        session.last_completed
    )
    if not payload then
        if type(on_done) == "function" then
            on_done(false, nil)
        end
        return false, nil
    end

    local storage = session.storage or self.storage
    local storage_opts = session.storage_opts or self.storage_opts
    local api_client = self:_ensureSessionApiClient(session)
    local scope_key = (type(session.scope_key) == "string" and session.scope_key ~= "") and session.scope_key
        or (type(api_client) == "table" and type(api_client.scope_key) == "string"
            and api_client.scope_key ~= "" and api_client.scope_key)
        or nil
    local offline_store = session.offline_store or (scope_key and safeRequire("offline.offline_store") or nil)

    if type(offline_store) == "table" and scope_key ~= nil
        and type(offline_store.updateLocalProgress) == "function" then
        pcall(offline_store.updateLocalProgress, scope_key, session.book_id, payload.page, payload.completed == true, storage_opts)
    end

    local client_ts = self.now_fn()
    local outbox_entry = {
        book_id = session.book_id,
        scope_key = scope_key,
        page = payload.page,
        completed = payload.completed == true,
        client_ts = client_ts,
    }
    local outbox_persisted = false
    if storage and type(storage.enqueueProgress) == "function" then
        local ok_enq, err_enq, merged_entry = storage.enqueueProgress(outbox_entry, storage_opts)
        if ok_enq and err_enq == nil then
            outbox_persisted = true
            if type(merged_entry) == "table" then
                outbox_entry = merged_entry
            end
        end
    end

    local function maybeAutoDeleteOfflineEpub()
        if payload.completed ~= true or scope_key == nil or session._auto_deleted_offline then
            return
        end
        if type(offline_store) ~= "table" or type(offline_store.deleteOfflineBook) ~= "function" then
            return
        end
        local auto_del = false
        if storage and type(storage.loadConfig) == "function" then
            local ok_cfg, cfg = pcall(storage.loadConfig, storage_opts)
            if ok_cfg and type(cfg) == "table" and type(cfg.devices) == "table" then
                local dev_id = self:_resolveDeviceId(session, api_client, cfg.auth)
                local node = dev_id and cfg.devices[dev_id] or nil
                if type(node) == "table" and type(node.device_prefs) == "table"
                    and node.device_prefs.auto_delete_read_offline == true then
                    auto_del = true
                end
            end
        end
        if auto_del then
            session._auto_deleted_offline = true
            pcall(offline_store.deleteOfflineBook, scope_key, session.book_id, storage_opts)
        end
    end

    if payload.completed == true and outbox_persisted then
        maybeAutoDeleteOfflineEpub()
    end

    if api_client and type(api_client.patchReadProgress) == "function" then
        api_client:patchReadProgress(session.book_id, payload, function(ok)
            if ok then
                if storage and type(storage.removeProgressOutbox) == "function" then
                    local remove_opts = {}
                    if type(storage_opts) == "table" then
                        for k, v in pairs(storage_opts) do
                            remove_opts[k] = v
                        end
                    end
                    if scope_key ~= nil then
                        remove_opts.scope_key = scope_key
                    end
                    remove_opts.expected_client_ts = outbox_entry.client_ts
                    remove_opts.expected_page = outbox_entry.page
                    remove_opts.expected_completed = outbox_entry.completed == true
                    remove_opts.expected_write_seq = outbox_entry.write_seq
                    storage.removeProgressOutbox(session.book_id, remove_opts)
                end
                if payload.completed == true and not outbox_persisted then
                    maybeAutoDeleteOfflineEpub()
                end
            end
            if type(on_done) == "function" then
                on_done(ok == true, payload)
            end
        end)
    elseif type(on_done) == "function" then
        on_done(false, payload)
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

    local next_is_epub = type(session.next_book) == "table"
        and NativeEpubBridge.isTextOrDrmEpub(session.next_book)
    local next_is_comic = type(session.next_book) == "table"
        and not next_is_epub
        and type(session.on_open_next_comic) == "function"

    local close_after_flush = next_is_comic
    self:_flushProgressNow(session, close_after_flush and function()
        self:_closeSessionApiClient(session)
    end or nil)

    local launcher = session.launcher or self.launcher
    if launcher and type(launcher.setReturnToBookshelf) == "function" then
        launcher.setReturnToBookshelf(true)
    end

    if next_is_epub or next_is_comic then
        local transferred_owned = nil
        if next_is_epub and session._owned_api_client and not self:_isClientClosed(session._owned_api_client) then
            transferred_owned = session._owned_api_client
            session._owned_api_client = nil
        end
        local next_ctx = {
            books = session.books,
            index = session.next_index,
            series = session.series,
            series_id = session.series_id,
            plugin = session.plugin,
            api_client = session.api_client,
            api_client_factory = session.api_client_factory,
            _reused_owned_api_client = transferred_owned,
            device_id = session.device_id,
            diag = session.diag,
            storage = session.storage,
            storage_opts = session.storage_opts,
            offline_store = session.offline_store,
            scope_key = session.scope_key,
            launcher = session.launcher,
            reader_ui = session.reader_ui,
            free_bytes_fn = session.free_bytes_fn,
            file_exists_fn = session.file_exists_fn,
            on_open_next_comic = session.on_open_next_comic,
        }
        if next_is_epub then
            self:openEpub(session.next_book, next_ctx)
        elseif next_is_comic then
            session.on_open_next_comic(session.next_book, next_ctx)
        end
        -- Return true ONLY when MangaAlpha actually took over next-volume continuation.
        return true
    end

    return false
end

function NativeEpubBridge:_syncScreensaverCover(session, plugin)
    if type(session) ~= "table" or session._screensaver_synced == true then
        return false
    end
    local target_plugin = (type(plugin) == "table" and plugin) or session.plugin or self.plugin
    if type(target_plugin) ~= "table" or type(target_plugin.updateActiveScreensaverCover) ~= "function" then
        return false
    end
    local api_client = session.api_client or self.api_client
    local pool = (type(api_client) == "table" and api_client.pool) or nil
    local ok = pcall(target_plugin.updateActiveScreensaverCover, target_plugin, {
        book_id = session.book_id,
        series_id = session.series_id,
        api_client = api_client,
        pool = pool,
    })
    if ok then
        session._screensaver_synced = true
        return true
    end
    return false
end

function NativeEpubBridge:_handoffToReaderUI(session, cb)
    self:_cancelProgressTimer()
    local prev_session = self._active_session
    if prev_session and prev_session ~= session then
        self:_closeSessionApiClient(prev_session)
    end
    session.handed_off = true
    self._active_session = session

    self:_syncScreensaverCover(session, session.plugin)

    local launcher = session.launcher or self.launcher
    if launcher and type(launcher.setReturnToBookshelf) == "function" then
        launcher.setReturnToBookshelf(true)
    end

    local reader_ui = session.reader_ui
    -- NEVER call ReaderUI:registerPostInitCallback on the ReaderUI class table
    -- (KOReader's class ReaderUI.postInitCallback is nil until instance init()).
    -- Only support custom mock instances that explicitly carry a valid postInitCallback table.
    if type(reader_ui) == "table"
        and type(reader_ui.postInitCallback) == "table"
        and type(reader_ui.registerPostInitCallback) == "function"
        and reader_ui.__index ~= reader_ui then
        reader_ui:registerPostInitCallback(function(rui)
            if self._active_session ~= session or type(rui) ~= "table" then
                return
            end
            local rui_doc = rui.document
            local rui_file = getDocumentFile(rui_doc)
            if rui_file ~= nil and rui_file ~= session.epub_path then
                return
            end
            self:_attachEndOfBookListener(rui, { ui = rui }, session)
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

    local epub_eligible = NativeEpubBridge.isTextOrDrmEpub(book)
        or (ctx.force_epub_handoff == true and NativeEpubBridge.isEpubFileCandidate(book))
    if not epub_eligible then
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

    -- Prefer complete offline book.epub (zero-network direct handoff) before volatile epub_temp cache.
    local scope_key = (type(ctx.scope_key) == "string" and ctx.scope_key ~= "") and ctx.scope_key
        or (type(self.scope_key) == "string" and self.scope_key ~= "" and self.scope_key)
        or (type(book.offline_scope_key) == "string" and book.offline_scope_key ~= "" and book.offline_scope_key)
        or (type(api_client) == "table" and type(api_client.scope_key) == "string"
            and api_client.scope_key ~= "" and api_client.scope_key)
        or nil
    local offline_store = ctx.offline_store or self.offline_store
    if offline_store == nil and scope_key ~= nil then
        offline_store = safeRequire("offline.offline_store")
    end

    local epub_path = nil
    local is_offline_epub = false
    if type(book.offline_epub_path) == "string" and book.offline_epub_path ~= ""
        and file_exists_fn(book.offline_epub_path) then
        epub_path = book.offline_epub_path
        is_offline_epub = true
    elseif type(offline_store) == "table" and type(offline_store.getOfflineEpubPath) == "function"
        and scope_key ~= nil then
        local ok_op, off_path = pcall(offline_store.getOfflineEpubPath, scope_key, book_id, storage_opts)
        if ok_op and type(off_path) == "string" and off_path ~= "" and file_exists_fn(off_path) then
            epub_path = off_path
            is_offline_epub = true
        end
    end
    if not epub_path then
        -- Deterministic cache path preserves KOReader .sdr xpointer sidecars across sessions.
        epub_path = storage.getEpubCachePath(book_id, storage_opts)
    end
    local next_book, next_index = findNextBook(book, ctx)
    local series_id = book.seriesId or book.series_id
        or (type(ctx.series) == "table" and (ctx.series.id or ctx.series.series_id))
        or ctx.series_id

    local session = {
        book_id = book_id,
        series_id = series_id,
        series = ctx.series,
        book = book,
        plugin = ctx.plugin or self.plugin,
        epub_path = epub_path,
        is_offline_epub = is_offline_epub,
        offline_store = offline_store,
        scope_key = scope_key,
        remote_pages = resolveRemotePages(book),
        books = ctx.books,
        index = ctx.index,
        next_book = next_book,
        next_index = next_index,
        api_client = api_client,
        api_client_factory = ctx.api_client_factory,
        _owned_api_client = ctx._reused_owned_api_client,
        device_id = ctx.device_id,
        diag = ctx.diag,
        storage = storage,
        storage_opts = storage_opts,
        launcher = launcher,
        reader_ui = reader_ui,
        free_bytes_fn = free_bytes_fn,
        file_exists_fn = file_exists_fn,
        on_open_next_comic = ctx.on_open_next_comic or ctx.on_open_book,
        handed_off = false,
        eob_listener_attached = false,
        closing = false,
        end_handled = false,
        last_percent = 0,
        last_completed = false,
        has_progress = false,
        _screensaver_synced = false,
    }

    if file_exists_fn(epub_path) then
        return self:_handoffToReaderUI(session, cb)
    end

    local dl_opts = type(ctx.download_opts) == "table" and ctx.download_opts or nil
    local resume_from_bytes = tonumber((dl_opts and dl_opts.resume_from_bytes) or ctx.resume_from_bytes) or 0
    local keep_paths = nil
    if resume_from_bytes > 0 then
        keep_paths = {
            [epub_path .. ".part"] = true,
        }
    end

    local can_prune = type(storage) == "table" and type(storage.pruneOrphanTempFiles) == "function"
    local function buildPruneOpts(part_max_age_sec)
        local prune_opts = {}
        if type(storage_opts) == "table" then
            for k, v in pairs(storage_opts) do
                prune_opts[k] = v
            end
        end
        prune_opts.part_max_age_sec = part_max_age_sec
        prune_opts.tmp_max_age_sec = 0
        if keep_paths then
            prune_opts.keep_paths = keep_paths
        end
        return prune_opts
    end

    -- Sweep stale orphan temp/part artifacts before checking partition margin so
    -- leftover failed downloads never starve the 32 MiB AT-11 safety margin.
    if can_prune then
        pcall(storage.pruneOrphanTempFiles, buildPruneOpts(
            storage.ORPHAN_PART_MAX_AGE_SEC or Storage.ORPHAN_PART_MAX_AGE_SEC
        ))
    end

    -- Check partition free-space safety margin (>= 32 MiB) before downloading EPUB.
    local zones = storage.getZones(storage_opts)
    local free_bytes = probeFreeBytes(zones.epub_temp, free_bytes_fn)
    if free_bytes ~= nil and free_bytes < self.min_free_margin_bytes and can_prune then
        pcall(storage.pruneOrphanTempFiles, buildPruneOpts(0))
        free_bytes = probeFreeBytes(zones.epub_temp, free_bytes_fn)
    end
    if free_bytes ~= nil and free_bytes < self.min_free_margin_bytes then
        if type(cb) == "function" then
            cb(false, "insufficient_disk_space", {
                free_bytes = free_bytes,
                required_bytes = self.min_free_margin_bytes,
            })
        end
        return false, "insufficient_disk_space"
    end

    local dl_client = self:_ensureSessionApiClient(session)
    if not dl_client or type(dl_client.downloadEpub) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_missing_downloadEpub")
        end
        return false, "api_client_missing_downloadEpub"
    end

    local effective_dl_opts = dl_opts
    local top_resume = tonumber(ctx.resume_from_bytes)
    if top_resume and top_resume > 0 and (not dl_opts or dl_opts.resume_from_bytes == nil) then
        effective_dl_opts = {}
        if dl_opts then
            for k, v in pairs(dl_opts) do
                effective_dl_opts[k] = v
            end
        end
        effective_dl_opts.resume_from_bytes = top_resume
    end

    return dl_client:downloadEpub(book_id, epub_path, effective_dl_opts, function(ok, dl_res, dl_meta)
        if not ok then
            self:_closeSessionApiClient(session)
            if type(cb) == "function" then
                cb(false, dl_res or "epub_download_failed", dl_meta)
            end
            return
        end
        self:_handoffToReaderUI(session, cb)
    end, ctx.on_progress)
end

NativeEpubBridge.openOnlineEpub = NativeEpubBridge.openEpub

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

function NativeEpubBridge:onReadSettings(plugin, doc_settings)
    local session = self:_matchActiveSession(plugin)
    if not session then
        return nil
    end
    session.doc_settings = doc_settings
    if type(doc_settings) == "table" and type(doc_settings.readSetting) == "function" then
        local ok_p, pct = pcall(doc_settings.readSetting, doc_settings, "percent_finished")
        if ok_p and type(pct) == "number" and pct > 0 then
            session.last_percent = pct
        end
    end
    return nil
end

function NativeEpubBridge:onDocSettingsLoad(plugin, doc_settings)
    return self:onReadSettings(plugin, doc_settings)
end

function NativeEpubBridge:onReaderReady(plugin)
    local session = self:_matchActiveSession(plugin)
    if not session then
        return nil
    end
    session.reader_ready = true
    self:_syncScreensaverCover(session, plugin)
    if type(plugin) == "table" and type(plugin.ui) == "table" then
        self:_attachEndOfBookListener(plugin.ui, plugin, session)
    end
    return nil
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
        return nil
    end
    -- Reflowable EPUBs only: skip fixed-page documents (doc.info.has_pages == true).
    if isFixedPageDocument(doc) then
        return nil
    end
    local pct = extractPercentFromPageUpdate(plugin, doc, page)
    self:_recordProgressSample(session, pct)
    return nil
end

function NativeEpubBridge:onPosUpdate(plugin, pos, percent)
    local session, doc = self:_matchActiveSession(plugin)
    if not session then
        return nil
    end
    if isFixedPageDocument(doc) then
        return nil
    end
    local pct = extractPercentFromPosUpdate(plugin, doc, pos, percent)
    self:_recordProgressSample(session, pct)
    return nil
end

function NativeEpubBridge:onEndOfBook(plugin)
    local session = self:_matchActiveSession(plugin)
    if not session then
        return nil
    end
    local handled = self:_handleEndOfBook(session)
    if handled == true then
        return true
    end
    return nil
end

function NativeEpubBridge:onSuspend(plugin)
    local session = self._active_session
    if not session or session.closing == true then
        return nil
    end
    local doc = getPluginDocument(plugin)
    local doc_file = getDocumentFile(doc)
    if doc_file ~= nil and doc_file ~= session.epub_path then
        return nil
    end
    self:_cancelProgressTimer()
    if session.has_progress then
        self:_flushProgressNow(session)
    end
    return nil
end

function NativeEpubBridge:onResume(_plugin)
    return nil
end

function NativeEpubBridge:onCloseDocument(plugin)
    local session = self._active_session
    if not session or session.closing == true then
        return nil
    end
    local doc = getPluginDocument(plugin)
    local doc_file = getDocumentFile(doc)
    if doc_file ~= nil and doc_file ~= session.epub_path then
        return nil
    end

    -- First line on matching session: shield re-entrant onSuspend/onResume (prevents Android Wi-Fi dialog loop).
    session.closing = true
    self:_cancelProgressTimer()

    local launcher = session.launcher or self.launcher
    if launcher and type(launcher.setReturnToBookshelf) == "function" then
        launcher.setReturnToBookshelf(true)
    end

    if self._active_session == session then
        self._active_session = nil
    end

    if session.has_progress then
        self:_flushProgressNow(session, function()
            self:_closeSessionApiClient(session)
        end)
    else
        self:_closeSessionApiClient(session)
    end

    return nil
end

return NativeEpubBridge
