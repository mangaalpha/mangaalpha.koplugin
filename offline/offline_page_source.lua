--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Zero-network local PageDataSource (`offline/offline_page_source.lua`):
- Implements the exact `PageDataSource` contract of `reader/page_source.lua`
  (`isLocal`, `getManifest`, `fetchSlotBytes`, `cancelPrefetch`, `close`) plus
  direct `fetchPage`, `prefetchPages`, and `cancelAll`.
- Reads `<book_dir>/manifest.json` and `<book_dir>/pages/NNNN.img` directly from
  private offline storage with zero HTTP traffic (`< 15ms`).
- Supports optional `fallback_remote` delegation for partially cached volumes.
--]]--

-- INVARIANT(§1.1, §1.4)

local OfflineStore = require("offline.offline_store")

local OfflinePageSource = {}
OfflinePageSource.__index = OfflinePageSource

local function readBinaryFile(path)
    if type(path) ~= "string" or path == "" then
        return nil, "invalid_path"
    end
    local fh, open_err = io.open(path, "rb")
    if not fh then
        return nil, open_err or "not_found"
    end
    local data = fh:read("*a")
    fh:close()
    if type(data) ~= "string" or #data == 0 then
        return nil, "empty_file"
    end
    return data, nil
end

local function makeLocalMeta(status)
    return {
        status = status or 200,
        headers = {},
        applied_ops = {
            cropped = false,
            rotated = false,
            filtered = false,
            fitted = false,
            dithered = false,
        },
        offload_applied = false,
        offload_fallback = false,
        low_bandwidth = false,
        archive_locked = false,
        local_cache = true,
    }
end

local function normalizeLocalManifest(book_id, raw_manifest)
    local pages_out = {}
    local by_num = {}
    local raw_pages = type(raw_manifest.pages) == "table" and raw_manifest.pages or {}
    local max_num = tonumber(raw_manifest.total_pages) or #raw_pages
    for i = 1, #raw_pages do
        local p = raw_pages[i]
        if type(p) == "table" then
            local num = tonumber(p.number or p.page) or i
            if num > max_num then
                max_num = num
            end
            by_num[num] = {
                number = num,
                width = tonumber(p.width) or 0,
                height = tonumber(p.height) or 0,
                media_type = tostring(p.media_type or p.mediaType or ""),
                file_name = p.file or p.file_name,
                size_bytes = tonumber(p.size_bytes),
            }
        end
    end
    if max_num > 0 then
        for i = 1, max_num do
            pages_out[i] = by_num[i] or {
                number = i,
                width = 0,
                height = 0,
                media_type = "",
                file_name = OfflineStore.getPageFilename(i),
            }
        end
    end
    return {
        book_id = tostring(book_id),
        pages = pages_out,
        total_pages = math.max(max_num, #pages_out),
        local_cache = true,
    }
end

function OfflinePageSource.new(opts)
    opts = type(opts) == "table" and opts or {}
    local fb = opts.fallback_remote
    return setmetatable({
        offline_store = opts.offline_store or OfflineStore,
        scope_key = opts.scope_key,
        storage_opts = opts.storage_opts,
        fallback_remote = fb,
        api_client = opts.api_client or (type(fb) == "table" and fb.api_client or nil),
        is_online_fn = opts.is_online_fn,
        _owns_fallback_remote = opts.owns_fallback_remote == true,
        _closed = false,
    }, OfflinePageSource)
end

function OfflinePageSource:isLocal()
    return true
end

function OfflinePageSource:_lookupOfflineBook(book_id)
    if type(self.scope_key) ~= "string" or self.scope_key == "" then
        return nil, "missing_scope_key"
    end
    if type(self.offline_store) ~= "table" or type(self.offline_store.getOfflineBook) ~= "function" then
        return nil, "offline_store_unavailable"
    end
    local ok, manifest_data, err = pcall(
        self.offline_store.getOfflineBook, self.scope_key, tostring(book_id or ""), self.storage_opts
    )
    if not ok then
        return nil, tostring(manifest_data)
    end
    return manifest_data, err
end

function OfflinePageSource:_lookupOfflinePagePath(book_id, pnum)
    if type(self.scope_key) ~= "string" or self.scope_key == "" then
        return nil
    end
    if type(self.offline_store) ~= "table" or type(self.offline_store.getOfflinePagePath) ~= "function" then
        return nil
    end
    local ok, path = pcall(
        self.offline_store.getOfflinePagePath, self.scope_key, book_id, pnum, self.storage_opts
    )
    if ok and type(path) == "string" and path ~= "" then
        return path
    end
    return nil
end

function OfflinePageSource:hasLocalBook(book_id)
    local m = self:_lookupOfflineBook(book_id)
    return type(m) == "table"
end

function OfflinePageSource:hasLocalPage(book_id, page_number)
    local pnum = tonumber(page_number)
    if not pnum or math.floor(pnum) ~= pnum or pnum < 1 then
        return false
    end
    return self:_lookupOfflinePagePath(book_id, pnum) ~= nil
end

function OfflinePageSource:_canUseRemote()
    if type(self.fallback_remote) ~= "table" then
        return false
    end
    if type(self.is_online_fn) == "function" then
        local ok, online = pcall(self.is_online_fn)
        if ok and online == false then
            return false
        end
    end
    return true
end

function OfflinePageSource:getManifest(book_id, cb)
    if self._closed then
        if type(cb) == "function" then
            cb(false, nil, "page_source_closed")
        end
        return nil
    end
    local bid = tostring(book_id or "")
    local manifest_data, err = self:_lookupOfflineBook(bid)
    if type(manifest_data) == "table" then
        local manifest = normalizeLocalManifest(bid, manifest_data)
        if type(cb) == "function" then
            cb(true, manifest, nil, makeLocalMeta(200))
        end
        return nil
    end
    if type(self.fallback_remote) == "table" and type(self.fallback_remote.getManifest) == "function" then
        return self.fallback_remote:getManifest(book_id, cb)
    end
    if type(cb) == "function" then
        cb(false, nil, err or "offline_manifest_not_found", makeLocalMeta(404))
    end
    return nil
end

function OfflinePageSource:fetchPage(book_id, page_number, opts, cb)
    if type(opts) == "function" and cb == nil then
        cb = opts
        opts = nil
    end
    if self._closed then
        local meta = makeLocalMeta(nil)
        meta.cancelled = true
        if type(cb) == "function" then
            cb(false, nil, meta, "page_source_closed")
        end
        return nil
    end
    local pnum = tonumber(page_number)
    if not pnum or math.floor(pnum) ~= pnum or pnum < 1 then
        if type(cb) == "function" then
            cb(false, nil, makeLocalMeta(400), "invalid_page_number")
        end
        return nil
    end

    local local_path = self:_lookupOfflinePagePath(book_id, pnum)
    if local_path then
        local bytes, read_err = readBinaryFile(local_path)
        if bytes then
            if type(cb) == "function" then
                cb(true, bytes, makeLocalMeta(200), nil)
            end
            return nil
        end
        if not self.fallback_remote then
            if type(cb) == "function" then
                cb(false, nil, makeLocalMeta(500), read_err or "offline_page_read_failed")
            end
            return nil
        end
    end

    if type(self.fallback_remote) == "table" then
        if type(self.fallback_remote.fetchPage) == "function" then
            return self.fallback_remote:fetchPage(book_id, pnum, opts, cb)
        elseif type(self.fallback_remote.fetchSlotBytes) == "function" then
            return self.fallback_remote:fetchSlotBytes(book_id, { page = pnum }, opts, cb)
        end
    end

    if type(cb) == "function" then
        cb(false, nil, makeLocalMeta(404), "offline_page_not_found")
    end
    return nil
end

function OfflinePageSource:fetchSlotBytes(book_id, slot_item, render_profile, cb)
    if self._closed then
        local meta = makeLocalMeta(nil)
        meta.cancelled = true
        if type(cb) == "function" then
            cb(false, nil, meta, "page_source_closed")
        end
        return nil
    end
    local is_tbl = type(slot_item) == "table"
    local raw_page = is_tbl and (slot_item.page or slot_item.number or slot_item.page_number) or slot_item
    local pnum = tonumber(raw_page)
    if not pnum or math.floor(pnum) ~= pnum or pnum < 1 then
        if type(cb) == "function" then
            cb(false, nil, makeLocalMeta(400), "invalid_page_number")
        end
        return nil
    end

    local local_path = self:_lookupOfflinePagePath(book_id, pnum)

    -- Quadrant zoom /raw upgrade: prefer remote full-resolution /raw when online,
    -- falling back seamlessly to local cached page if offline or remote fails.
    if is_tbl and slot_item.raw == true and self:_canUseRemote() then
        local fb = self.fallback_remote
        local use_slot_fn = type(fb.fetchSlotBytes) == "function"
        local use_page_fn = (not use_slot_fn) and type(fb.fetchPage) == "function"
        if use_slot_fn or use_page_fn then
            local wrapped_cb = function(ok, bytes, meta, err)
                if ok and type(bytes) == "string" and #bytes > 0 then
                    if type(cb) == "function" then
                        cb(true, bytes, meta, nil)
                    end
                    return
                end
                if local_path and not self._closed then
                    local lbytes = readBinaryFile(local_path)
                    if lbytes then
                        if type(cb) == "function" then
                            cb(true, lbytes, makeLocalMeta(200), nil)
                        end
                        return
                    end
                end
                if type(cb) == "function" then
                    cb(false, bytes, meta, err)
                end
            end
            if use_slot_fn then
                return fb:fetchSlotBytes(book_id, slot_item, render_profile, wrapped_cb)
            end
            return fb:fetchPage(book_id, pnum, render_profile, wrapped_cb)
        end
    end

    -- Standard request (or offline /raw): check local page cache first (zero network I/O).
    if local_path then
        local bytes = readBinaryFile(local_path)
        if bytes then
            if type(cb) == "function" then
                cb(true, bytes, makeLocalMeta(200), nil)
            end
            return nil
        end
    end

    -- Delegate uncached pages to optional fallback_remote with original slot_item & render_profile.
    if type(self.fallback_remote) == "table" then
        if type(self.fallback_remote.fetchSlotBytes) == "function" then
            return self.fallback_remote:fetchSlotBytes(book_id, slot_item, render_profile, cb)
        elseif type(self.fallback_remote.fetchPage) == "function" then
            return self.fallback_remote:fetchPage(book_id, pnum, render_profile, cb)
        end
    end

    if type(cb) == "function" then
        cb(false, nil, makeLocalMeta(404), "offline_page_not_found")
    end
    return nil
end

function OfflinePageSource:prefetchPages(book_id, page_numbers, opts)
    if self._closed then
        return 0
    end
    if type(self.fallback_remote) == "table" and type(self.fallback_remote.prefetchPages) == "function" then
        return self.fallback_remote:prefetchPages(book_id, page_numbers, opts)
    end
    return 0
end

function OfflinePageSource:cancelPrefetch(task_id_or_nil)
    if type(self.fallback_remote) == "table" and type(self.fallback_remote.cancelPrefetch) == "function" then
        return self.fallback_remote:cancelPrefetch(task_id_or_nil)
    end
    return 0
end

function OfflinePageSource:cancelAll()
    if type(self.fallback_remote) == "table" then
        if type(self.fallback_remote.cancelAll) == "function" then
            return self.fallback_remote:cancelAll()
        elseif type(self.fallback_remote.cancelPrefetch) == "function" then
            return self.fallback_remote:cancelPrefetch(nil)
        end
    end
    return 0
end

function OfflinePageSource:close()
    self._closed = true
    if type(self.fallback_remote) == "table" then
        if self._owns_fallback_remote and type(self.fallback_remote.close) == "function" then
            pcall(self.fallback_remote.close, self.fallback_remote)
        elseif type(self.fallback_remote.cancelPrefetch) == "function" then
            pcall(self.fallback_remote.cancelPrefetch, self.fallback_remote, nil)
        end
    end
    return 0
end

return OfflinePageSource
