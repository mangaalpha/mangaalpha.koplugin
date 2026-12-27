--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Standalone REST helper for single-page favorites (`/api/v1/books/{id}/page-favorites`
and `/api/v1/page-favorites/{id}`), delegating transport to `client:_requestJson`
so every call inherits X-API-Key, X-FK115-Device-Id, proxy/TLS settings, and
zero forbidden CSRF headers (Origin / Referer / Sec-Fetch-Site).
--]]--

-- INVARIANT(§1.3)

local HttpWorker = require("http_worker")

local PageFavoritesApi = {}

local function urlEncodePath(str)
    return (tostring(str):gsub("([^A-Za-z0-9%-_%.~])", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end

local function normalizePositiveInt(v)
    if type(v) == "string" then
        if not v:match("^[1-9]%d*$") then
            return nil
        end
        v = tonumber(v)
    end
    if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
        return nil
    end
    if math.floor(v) ~= v or v < 1 then
        return nil
    end
    return v
end

local function normalizeNonEmptyId(raw)
    if type(raw) == "number" then
        raw = tostring(raw)
    end
    if type(raw) ~= "string" then
        return nil
    end
    local trimmed = raw:match("^%s*(.-)%s*$")
    return (trimmed and trimmed ~= "") and trimmed or nil
end

local function invokeCb(cb, ok, payload, meta)
    if type(cb) == "function" then
        cb(ok, payload, meta)
    end
end

local function failValidation(cb, err)
    invokeCb(cb, false, err, { validation_error = true })
    return nil, err
end

local function hasRequestJson(client)
    return type(client) == "table" and type(client._requestJson) == "function"
end

local function isStructuredErrorObject(body)
    if type(body) ~= "table" then
        return false
    end
    return (type(body.code) == "string" and body.code ~= "")
        or (type(body.error) == "string" and body.error ~= "")
        or (type(body.message) == "string" and body.message ~= "")
        or (type(body.detail) == "string" and body.detail ~= "")
end

local function unsupported404Meta(raw_error, meta)
    return { status = 404, unsupported = true, raw_error = raw_error, meta = meta }
end

--- Return true when a 404 response indicates an older server (e.g. v4.10.0) without
-- page-favorites routes rather than a structured business not-found JSON object.
function PageFavoritesApi.isUnsupported404(meta)
    if type(meta) ~= "table" or tonumber(meta.status) ~= 404 then
        return false
    end
    local body = meta.body
    if not isStructuredErrorObject(body) then
        return true
    end
    local msg = string.lower(tostring(body.message or body.error or body.detail or ""))
    return msg:find("page not found", 1, true) ~= nil
        or msg:find("route not found", 1, true) ~= nil
        or msg:find("not implemented", 1, true) ~= nil
        or msg:find("no route", 1, true) ~= nil
end

--- GET /api/v1/books/{book_id}/page-favorites (defaults to non-interactive LANE_PREFETCH).
-- Silently degrades to `supported = false` on HTTP 404 from legacy servers.
function PageFavoritesApi.listBookPageFavorites(client, book_id, opts, cb)
    if type(opts) == "function" and cb == nil then
        cb, opts = opts, nil
    end
    if not hasRequestJson(client) then
        return failValidation(cb, "invalid_api_client")
    end
    local bid = normalizeNonEmptyId(book_id)
    if not bid then
        return failValidation(cb, "invalid_book_id")
    end

    local lane = (type(opts) == "table" and opts.lane) or HttpWorker.LANE_PREFETCH or "prefetch"
    local path = "/api/v1/books/" .. urlEncodePath(bid) .. "/page-favorites"
    return client:_requestJson("GET", path, { lane = lane }, function(ok, data, meta)
        if not ok then
            if type(meta) == "table" and tonumber(meta.status) == 404 then
                invokeCb(cb, true, { bookId = bid, supported = false, pages = {}, by_page = {}, items = {} }, meta)
                return
            end
            invokeCb(cb, false, data, meta)
            return
        end

        local raw_items = (type(data) == "table" and type(data.items) == "table") and data.items or {}
        local pages, by_page, items = {}, {}, {}
        for i = 1, #raw_items do
            local entry = raw_items[i]
            if type(entry) == "table" then
                local pno = normalizePositiveInt(entry.pageNumber or entry.page_number or entry.page)
                if pno then
                    local norm = {
                        id = entry.id,
                        pageNumber = pno,
                        crop = entry.crop,
                        createdAt = entry.createdAt or entry.created_at,
                    }
                    pages[pno] = true
                    if by_page[pno] == nil then
                        by_page[pno] = norm
                    end
                    items[#items + 1] = norm
                end
            end
        end

        invokeCb(cb, true, {
            bookId = (type(data) == "table" and data.bookId) or bid,
            supported = true,
            pages = pages,
            by_page = by_page,
            items = items,
        }, meta)
    end)
end

--- POST /api/v1/books/{book_id}/page-favorites (1-based pageNumber, interactive lane).
function PageFavoritesApi.addPageFavorite(client, book_id, page_number, opts, cb)
    if type(opts) == "function" and cb == nil then
        cb, opts = opts, nil
    end
    if not hasRequestJson(client) then
        return failValidation(cb, "invalid_api_client")
    end
    local bid = normalizeNonEmptyId(book_id)
    if not bid then
        return failValidation(cb, "invalid_book_id")
    end
    local pno = normalizePositiveInt(page_number)
    if not pno then
        return failValidation(cb, "invalid_page_number")
    end

    local body = { pageNumber = pno }
    if type(opts) == "table" and type(opts.crop) == "table" then
        body.crop = opts.crop
    end
    local lane = (type(opts) == "table" and opts.lane) or HttpWorker.LANE_INTERACTIVE
    local path = "/api/v1/books/" .. urlEncodePath(bid) .. "/page-favorites"
    return client:_requestJson("POST", path, { body = body, lane = lane }, function(ok, data, meta)
        if not ok then
            if type(meta) == "table" and tonumber(meta.status) == 404 then
                invokeCb(cb, false, "unsupported_server_version", unsupported404Meta(data, meta))
                return
            end
            invokeCb(cb, false, data, meta)
            return
        end
        invokeCb(cb, true, {
            supported = true,
            favorited = true,
            bookId = bid,
            pageNumber = pno,
            item = type(data) == "table" and data or nil,
        }, meta)
    end)
end

--- DELETE /api/v1/books/{book_id}/page-favorites/{page} or /api/v1/page-favorites/{id}.
function PageFavoritesApi.removePageFavorite(client, book_id, page_number_or_id, opts, cb)
    if type(opts) == "function" and cb == nil then
        cb, opts = opts, nil
    end
    if not hasRequestJson(client) then
        return failValidation(cb, "invalid_api_client")
    end

    local options = type(opts) == "table" and opts or {}
    local pno = normalizePositiveInt(page_number_or_id)
    local use_by_id = (options.by_id == true) or (book_id == nil) or (pno == nil)
    local bid = normalizeNonEmptyId(book_id)
    local path, target

    if use_by_id then
        local fav_id = normalizeNonEmptyId(page_number_or_id)
        if not fav_id then
            return failValidation(cb, "invalid_page_favorite_target")
        end
        path = "/api/v1/page-favorites/" .. urlEncodePath(fav_id)
        target = fav_id
    else
        if not bid then
            return failValidation(cb, "invalid_book_id")
        end
        path = "/api/v1/books/" .. urlEncodePath(bid) .. "/page-favorites/" .. tostring(pno)
        target = pno
    end

    local lane = options.lane or HttpWorker.LANE_INTERACTIVE
    return client:_requestJson("DELETE", path, { lane = lane }, function(ok, data, meta)
        if not ok then
            if type(meta) == "table" and tonumber(meta.status) == 404 then
                if options.known_supported == true and not PageFavoritesApi.isUnsupported404(meta) then
                    invokeCb(
                        cb,
                        true,
                        { supported = true, favorited = false, bookId = bid, target = target, not_found = true },
                        { status = 404, not_found = true, raw_error = data, meta = meta }
                    )
                    return
                end
                invokeCb(cb, false, "unsupported_server_version", unsupported404Meta(data, meta))
                return
            end
            invokeCb(cb, false, data, meta)
            return
        end
        invokeCb(cb, true, { supported = true, favorited = false, bookId = bid, target = target }, meta)
    end)
end

return PageFavoritesApi
