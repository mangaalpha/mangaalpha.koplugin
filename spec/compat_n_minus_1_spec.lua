-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Cross-repo `koplugin_api` golden contract parity and N-1 forward/backward
-- compatibility tests ("wide-in responses, strict-out requests") under LuaJIT 2.1.

local bit = require("bit")

local ApiClient = require("api_client")
local HttpWorker = require("http_worker")
local OffloadClient = require("reader.offload_client")
local RenderSlots = require("reader.render_slots")
local DetailHelpers = require("ui.detail_helpers")

local KOPLUGIN_API_DIR = "spec/fixtures/contracts/koplugin_api"
local EINK_OFFLOAD_DIR = "spec/fixtures/contracts/eink_offload"

-- Pure-LuaJIT SHA-256 for deterministic offline golden fixture verification.
local SHA256_K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function sha256Hex(msg)
    local band, bxor, bnot, rshift, ror, tobit = bit.band, bit.bxor, bit.bnot, bit.rshift, bit.ror, bit.tobit
    local len = #msg
    local bit_len = len * 8
    local pad_len = (55 - (len % 64)) % 64
    local hi, lo = math.floor(bit_len / 4294967296), bit_len % 4294967296
    local padded = msg .. "\128" .. string.rep("\0", pad_len) .. string.char(
        math.floor(hi / 16777216) % 256, math.floor(hi / 65536) % 256, math.floor(hi / 256) % 256, hi % 256,
        math.floor(lo / 16777216) % 256, math.floor(lo / 65536) % 256, math.floor(lo / 256) % 256, lo % 256
    )
    local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
    local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    local w = {}
    for chunk = 1, #padded, 64 do
        for i = 0, 15 do
            local off = chunk + i * 4
            local b1, b2, b3, b4 = padded:byte(off, off + 3)
            w[i + 1] = tobit(((b1 * 256 + b2) * 256 + b3) * 256 + b4)
        end
        for i = 17, 64 do
            local w15, w2 = w[i - 15], w[i - 2]
            w[i] = tobit(w[i - 16] + bxor(ror(w15, 7), ror(w15, 18), rshift(w15, 3))
                + w[i - 7] + bxor(ror(w2, 17), ror(w2, 19), rshift(w2, 10)))
        end
        local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i = 1, 64 do
            local t1 = tobit(h + bxor(ror(e, 6), ror(e, 11), ror(e, 25))
                + bxor(band(e, f), band(bnot(e), g)) + SHA256_K[i] + w[i])
            local t2 = tobit(bxor(ror(a, 2), ror(a, 13), ror(a, 22))
                + bxor(band(a, b), band(a, c), band(b, c)))
            h, g, f, e = g, f, e, tobit(d + t1)
            d, c, b, a = c, b, a, tobit(t1 + t2)
        end
        h0, h1, h2, h3 = tobit(h0 + a), tobit(h1 + b), tobit(h2 + c), tobit(h3 + d)
        h4, h5, h6, h7 = tobit(h4 + e), tobit(h5 + f), tobit(h6 + g), tobit(h7 + h)
    end
    local function u32hex(v)
        return string.format("%08x", v < 0 and (v + 4294967296) or v)
    end
    return table.concat({
        u32hex(h0), u32hex(h1), u32hex(h2), u32hex(h3),
        u32hex(h4), u32hex(h5), u32hex(h6), u32hex(h7),
    })
end

local function loadFixtureJson(dir, filename)
    local path = dir .. "/" .. filename
    local fh = assert(io.open(path, "rb"), "missing fixture: " .. path)
    local raw = fh:read("*a")
    fh:close()
    local decoded, err = ApiClient._builtinJson.decode(raw)
    assert.is_nil(err, "failed to decode " .. path .. ": " .. tostring(err))
    return decoded, raw
end

local function hasDottedField(tbl, dotted)
    local cur = tbl
    local segs = {}
    for seg in dotted:gmatch("[^%.]+") do
        segs[#segs + 1] = seg
    end
    for i = 1, #segs do
        if type(cur) ~= "table" then
            return false
        end
        local key = segs[i]
        if i == #segs then
            return cur[key] ~= nil
        end
        cur = cur[key]
    end
    return false
end

local function deepCopy(val)
    if type(val) ~= "table" then
        return val
    end
    local out = {}
    for k, v in pairs(val) do
        out[k] = deepCopy(v)
    end
    return out
end

local function assertNoForbiddenHeaders(headers)
    assert.is_table(headers)
    for k in pairs(headers) do
        local low = string.lower(tostring(k))
        assert.is_not.equal("origin", low)
        assert.is_not.equal("referer", low)
        assert.is_not.equal("sec-fetch-site", low)
    end
end

local function makeMockApiClient(handler, extra_opts)
    local reqs, next_id = {}, 0
    local pool = {
        enqueue = function(_self, req, on_done)
            next_id = next_id + 1
            reqs[#reqs + 1] = req
            assertNoForbiddenHeaders(req.headers)
            if handler then
                local res = handler(req, next_id, on_done)
                if type(res) == "table" and type(on_done) == "function" then
                    on_done(res)
                end
            end
            return next_id
        end,
        cancel = function() return true end,
        closeAll = function() end,
    }
    local opts = {
        server_url = "https://manga.example.com",
        api_key = "test-key-compat",
        device_id = "kobo_libra_2",
        pool = pool,
        json = ApiClient._builtinJson,
    }
    if type(extra_opts) == "table" then
        for k, v in pairs(extra_opts) do
            opts[k] = v
        end
    end
    return ApiClient.new(opts), reqs, pool
end

local function countTableKeys(tbl)
    local n = 0
    for _k in pairs(tbl) do
        n = n + 1
    end
    return n
end

local function makePageEnvelope(template, items)
    local env = deepCopy(template)
    env.content = items
    env.totalElements = #items
    env.numberOfElements = #items
    env.empty = (#items == 0)
    return env
end

-- ============================================================================
-- 1. koplugin_api Golden Manifest SHA-256 & Structural Integrity
-- ============================================================================

describe("koplugin_api golden contract SHA-256 & manifest self-check", function()
    local manifest = loadFixtureJson(KOPLUGIN_API_DIR, "schema_manifest.json")

    it("verifies schema_manifest.json metadata, exact SHA-256 digests, and all requiredFields", function()
        assert.are.equal("v1.0", manifest.contractVersion)
        assert.are.equal("1.0", manifest.schemaVersion)
        assert.is_table(manifest.kopluginAPI)
        assert.is_false(manifest.kopluginAPI.allowUnauthenticated)
        assert.are.equal("X-FK115-Catalog-Revision", manifest.kopluginAPI.catalogRevisionHeader)
        assert.are.equal("X-FK115-Reading-Direction-Explicit", manifest.kopluginAPI.readingDirectionExplicitHeader)
        assert.are.equal(12, #manifest.kopluginAPI.endpoints)
        assert.are.equal(5, #manifest.kopluginAPI.progressHeaders)

        local has_api_key_auth = false
        for i = 1, #manifest.kopluginAPI.authMethods do
            if manifest.kopluginAPI.authMethods[i] == "X-API-Key" then
                has_api_key_auth = true
            end
        end
        assert.is_true(has_api_key_auth)

        local file_count = 0
        for fname, expected_sha in pairs(manifest.files) do
            file_count = file_count + 1
            local decoded, raw = loadFixtureJson(KOPLUGIN_API_DIR, fname)
            assert.are.equal(expected_sha, sha256Hex(raw), "SHA-256 mismatch for " .. fname)
            local req_paths = manifest.requiredFields[fname]
            assert.is_table(req_paths, "missing requiredFields for " .. fname)
            for i = 1, #req_paths do
                assert.is_true(hasDottedField(decoded, req_paths[i]), fname .. " missing " .. req_paths[i])
            end
        end
        assert.are.equal(2, file_count)
    end)
end)

-- ============================================================================
-- 2. koplugin_api Golden DTO & Read-Progress Sync Parity via ApiClient
-- ============================================================================

describe("koplugin_api golden DTO & read-progress contract parity", function()
    local manifest = loadFixtureJson(KOPLUGIN_API_DIR, "schema_manifest.json")
    local bookshelf = loadFixtureJson(KOPLUGIN_API_DIR, "bookshelf_dto.golden.json")
    local progress_golden = loadFixtureJson(KOPLUGIN_API_DIR, "read_progress_sync.golden.json")

    it("parses libraries, series page/detail, books, pages, collections, readlists & continue-reading", function()
        local rev_hdr = bookshelf.commonHeaders.catalogRevisionHeader
        local rdir_hdr = bookshelf.commonHeaders.readingDirectionExplicitHeader
        local base_headers = {
            ["Cache-Control"] = bookshelf.commonHeaders.cacheControl,
            [rev_hdr] = "42",
        }

        local series_item = deepCopy(bookshelf.seriesPage.contentSample)
        series_item.metadata.summary = "Contract summary text"
        series_item.metadata.readingDirection = "LEFT_TO_RIGHT"

        local book_item = deepCopy(bookshelf.booksPage.contentSample)
        local page_item = deepCopy(bookshelf.bookPages.itemSample)
        local col_item = deepCopy(bookshelf.collectionsPage.contentSample)
        col_item.seriesIds = { series_item.id }
        local rl_item = deepCopy(bookshelf.readlistsPage.contentSample)
        rl_item.bookIds = { book_item.id }

        local continue_entry = deepCopy(book_item)
        for k, v in pairs(bookshelf.continueReading.itemSample) do
            continue_entry[k] = deepCopy(v)
        end
        continue_entry.readProgress = deepCopy(progress_golden.progressDtoSample)
        local continue_resp = deepCopy(bookshelf.continueReading.responseSample)
        continue_resp.content = { continue_entry }

        local client, reqs = makeMockApiClient(function(req)
            if req.url:find("/api/v1/libraries$", 1, false) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode({ bookshelf.libraries.itemSample }),
                }
            elseif req.url:find("/admin/api/bookshelf/series", 1, true)
                or req.url:find("/api/v1/series$", 1, false) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode(
                        makePageEnvelope(bookshelf.seriesPage.pageEnvelopeSample, { series_item })
                    ),
                }
            elseif req.url:find("/api/v1/series/" .. series_item.id .. "/books", 1, true) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode(
                        makePageEnvelope(bookshelf.seriesPage.pageEnvelopeSample, { book_item })
                    ),
                }
            elseif req.url:find("/api/v1/series/" .. series_item.id .. "$", 1, false) then
                local detail_hdrs = deepCopy(base_headers)
                detail_hdrs[rdir_hdr] = bookshelf.seriesDetail.requiredHeaders[rdir_hdr]
                return {
                    ok = true, status = 200, headers = detail_hdrs,
                    body = ApiClient._builtinJson.encode(series_item),
                }
            elseif req.url:find("/api/v1/books/" .. book_item.id .. "/pages$", 1, false) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode({ page_item }),
                }
            elseif req.url:find("/api/v1/books/" .. book_item.id .. "$", 1, false) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode(book_item),
                }
            elseif req.url:find("/api/v1/collections", 1, true) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode(
                        makePageEnvelope(bookshelf.seriesPage.pageEnvelopeSample, { col_item })
                    ),
                }
            elseif req.url:find("/api/v1/readlists", 1, true) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode(
                        makePageEnvelope(bookshelf.seriesPage.pageEnvelopeSample, { rl_item })
                    ),
                }
            elseif req.url:find(bookshelf.continueReading.endpoint, 1, true)
                or req.url:find("/api/v1/books?", 1, true) then
                return {
                    ok = true, status = 200, headers = base_headers,
                    body = ApiClient._builtinJson.encode(continue_resp),
                }
            end
            return { ok = false, status = 404, headers = {}, body = "{\"error\":\"NOT_FOUND\"}" }
        end)

        -- 1. Libraries
        local ok_lib, libs, meta_lib
        client:listLibraries(function(ok, data, meta) ok_lib, libs, meta_lib = ok, data, meta end)
        assert.is_true(ok_lib)
        assert.are.equal(1, #libs)
        assert.are.equal("0A1B2C3D4E5F6", libs[1].id)
        assert.are.equal("Contract Local Library", libs[1].name)
        assert.is_truthy(tostring(meta_lib.headers[rev_hdr]):match("^%d+$"))
        assert.are.equal("private, no-store", meta_lib.headers["Cache-Control"])

        -- 2. Series page (/api/v1/series & /admin/api/bookshelf/series)
        local ok_sp, sp_data
        client:_requestJson("GET", bookshelf.seriesPage.endpoint, nil, function(ok, d) ok_sp, sp_data = ok, d end)
        assert.is_true(ok_sp)
        assert.are.equal(1, sp_data.totalElements)
        assert.are.equal("0S1B2C3D4E5F6", sp_data.content[1].id)
        assert.are.equal("Contract Series", RenderSlots.extractSeriesTitle(sp_data.content[1]))

        local ok_bs, bs_data
        client:listBookshelfSeries({ page = 0, size = 20 }, function(ok, d) ok_bs, bs_data = ok, d end)
        assert.is_true(ok_bs)
        assert.are.equal("0S1B2C3D4E5F6", RenderSlots.extractSeriesId(bs_data.content[1]))

        -- 3. Series detail with X-FK115-Catalog-Revision & X-FK115-Reading-Direction-Explicit
        local ok_sd, sd_data, sd_meta
        client:getSeriesDetail(series_item.id, function(ok, d, m) ok_sd, sd_data, sd_meta = ok, d, m end)
        assert.is_true(ok_sd)
        assert.are.equal("42", sd_meta.headers[rev_hdr])
        assert.are.equal("1", sd_meta.headers[rdir_hdr])
        assert.are.equal("Contract summary text", DetailHelpers.Util.extractSeriesSynopsis(sd_data))
        local total_b, read_b = DetailHelpers.Util.extractSeriesCounts(sd_data, {}, 0)
        assert.are.equal(2, total_b)
        assert.are.equal(0, read_b)
        assert.is_false(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = sd_data.metadata.readingDirection,
        }))

        -- 4. Series books & single book detail
        local ok_sb, sb_data
        client:listSeriesBooks(series_item.id, { page = 0, size = 20 }, function(ok, d) ok_sb, sb_data = ok, d end)
        assert.is_true(ok_sb)
        assert.are.equal("0B1B2C3D4E5F6", sb_data.content[1].id)
        local norm_book = DetailHelpers.Util.normalizeBook(sb_data.content[1], series_item.id)
        assert.are.equal("Vol.01.cbz", norm_book.title)
        assert.are.equal(2, norm_book.pages_count)
        assert.are.equal("DIVINA", norm_book.media_profile)
        assert.are.equal(1, RenderSlots.extractBookResumePage(sb_data.content[1]))

        local ok_bk, bk_data
        client:getBook(book_item.id, function(ok, d) ok_bk, bk_data = ok, d end)
        assert.is_true(ok_bk)
        assert.are.equal("Contract Series", RenderSlots.extractSeriesTitle(nil, bk_data))

        -- 5. Book pages (with nullable width/height omitted)
        local ok_pg, pg_data
        client:getBookPages(book_item.id, function(ok, d) ok_pg, pg_data = ok, d end)
        assert.is_true(ok_pg)
        assert.are.equal(1, #pg_data)
        assert.are.equal("001.png", pg_data[1].fileName)
        assert.is_nil(pg_data[1].width)
        local slots = RenderSlots.buildRenderSlots(pg_data, {}, { w = 1072, h = 1448 })
        assert.are.equal(1, #slots)
        assert.are.equal("single", slots[1].kind)

        -- 6. Collections & ReadLists
        local ok_col, col_data
        client:listCollections({ page = 0 }, function(ok, d) ok_col, col_data = ok, d end)
        assert.is_true(ok_col)
        assert.are.equal("0C1B2C3D4E5F6", col_data.content[1].id)
        assert.are.equal("Contract Collection", col_data.content[1].name)

        local ok_rl, rl_data
        client:listReadLists({ page = 0 }, function(ok, d) ok_rl, rl_data = ok, d end)
        assert.is_true(ok_rl)
        assert.are.equal("0R1B2C3D4E5F6", rl_data.content[1].id)
        assert.is_true(rl_data.content[1].ordered)

        -- 7. Continue Reading (both golden /admin/api/bookshelf/continue-reading and ApiClient:listContinueReading)
        local ok_cr1, cr1_data
        client:_requestJson("GET", bookshelf.continueReading.endpoint, nil, function(ok, d) ok_cr1, cr1_data = ok, d end)
        assert.is_true(ok_cr1)
        assert.are.equal("series:0S1B2C3D4E5F6", cr1_data.content[1].groupKey)
        assert.is_false(cr1_data.content[1].mergedByBangumi)

        local ok_cr2, cr2_data
        client:listContinueReading({ page = 0, size = 10 }, function(ok, d) ok_cr2, cr2_data = ok, d end)
        assert.is_true(ok_cr2)
        assert.are.equal(1, cr2_data.totalElements)

        -- Every request carried the golden authHeader (X-API-Key).
        assert.is_true(#reqs >= 10)
        for i = 1, #reqs do
            assert.are.equal("test-key-compat", reqs[i].headers[bookshelf.authHeader])
        end
    end)

    it("exercises all 11 read_progress_sync golden cases plus next/previous book navigation", function()
        assert.are.equal(11, #progress_golden.cases)
        local order_hdr = progress_golden.headers.orderHeader
        local updated_hdr = progress_golden.headers.updatedAtResponseHeader
        local stale_hdr = progress_golden.headers.staleResponseHeader
        local book_id = "0B1B2C3D4E5F6"

        local state = {
            progress = nil,
            last_seq = 0,
        }
        local hold_next_patch = false
        local held_patches = {}

        local function parseOrderHeader(raw_order)
            if type(raw_order) ~= "string" then
                return nil, nil
            end
            local writer_hex, s_str = raw_order:match("^(" .. string.rep("[0-9a-f]", 32) .. "):([1-9]%d*)$")
            if not writer_hex or not s_str then
                return nil, nil
            end
            return writer_hex, tonumber(s_str)
        end

        local function deliverToServer(req)
            if req.url:find("/api/v1/books/" .. book_id .. "/next$", 1, false) then
                local nxt = deepCopy(bookshelf.booksPage.contentSample)
                nxt.id = "0B2B2C3D4E5F6"
                nxt.number = 2
                return { ok = true, status = 200, headers = {}, body = ApiClient._builtinJson.encode(nxt) }
            elseif req.url:find("/api/v1/books/" .. book_id .. "/previous$", 1, false) then
                local prev = deepCopy(bookshelf.booksPage.contentSample)
                prev.id = "0B0B2C3D4E5F6"
                prev.number = 0
                return { ok = true, status = 200, headers = {}, body = ApiClient._builtinJson.encode(prev) }
            end

            local raw_order = req.headers[order_hdr]
            local _, parsed_seq = parseOrderHeader(raw_order)
            local seq_val = parsed_seq or 0

            if req.method == "GET" then
                local body_str = state.progress and ApiClient._builtinJson.encode(state.progress) or "null"
                return {
                    ok = true,
                    status = 200,
                    headers = { ["Cache-Control"] = "private, no-store" },
                    body = body_str,
                }
            elseif req.method == "PATCH" then
                local decoded = ApiClient._builtinJson.decode(req.body)
                for k in pairs(decoded) do
                    if k ~= "page" and k ~= "completed" then
                        return {
                            ok = false, status = 400, headers = {},
                            body = ApiClient._builtinJson.encode({
                                error = "INVALID_REQUEST", message = "unknown field: " .. k,
                            }),
                        }
                    end
                end
                if decoded.page ~= nil and decoded.page < 1 then
                    return {
                        ok = false, status = 400, headers = {},
                        body = ApiClient._builtinJson.encode({
                            error = "INVALID_PROGRESS", message = "page must be >= 1",
                        }),
                    }
                end
                if not parsed_seq then
                    return {
                        ok = false, status = 400, headers = {},
                        body = ApiClient._builtinJson.encode({
                            error = "INVALID_PROGRESS", message = "missing or invalid X-FK115-Progress-Order",
                        }),
                    }
                end
                if seq_val <= state.last_seq then
                    return { ok = true, status = 204, headers = { [stale_hdr] = "1" }, body = "" }
                end
                state.last_seq = seq_val
                local dto = deepCopy(progress_golden.progressDtoSample)
                dto.page = decoded.page or 1
                dto.completed = decoded.completed == true
                state.progress = dto
                return {
                    ok = true, status = 204,
                    headers = { [updated_hdr] = "2026-01-01T00:00:01Z" },
                    body = "",
                }
            elseif req.method == "DELETE" then
                if seq_val > state.last_seq then
                    state.last_seq = seq_val
                end
                state.progress = nil
                return { ok = true, status = 204, headers = {}, body = "" }
            end
            return { ok = false, status = 404, headers = {}, body = "" }
        end

        local client, reqs = makeMockApiClient(function(req, _next_id, on_done)
            if hold_next_patch and req.method == "PATCH" then
                hold_next_patch = false
                held_patches[#held_patches + 1] = { req = req, on_done = on_done }
                return nil
            end
            return deliverToServer(req)
        end)

        local observed_writer_id = nil
        local expected_patch_seq = 0
        local function assertClientPatchOrderHeader(req, label)
            local raw_hdr = req.headers[order_hdr]
            assert.is_string(raw_hdr, label .. ": public patchReadProgress must send " .. order_hdr)
            local w_hex, seq_num = parseOrderHeader(raw_hdr)
            assert.is_string(w_hex, label .. ": invalid " .. order_hdr .. " format: " .. tostring(raw_hdr))
            expected_patch_seq = expected_patch_seq + 1
            assert.are.equal(expected_patch_seq, seq_num, label .. ": monotonic sequence mismatch")
            if observed_writer_id == nil then
                observed_writer_id = w_hex
            else
                assert.are.equal(observed_writer_id, w_hex, label .. ": writer_id must stay constant per ApiClient")
            end
        end

        local deferred_results = {}

        for i = 1, #progress_golden.cases do
            local tc = progress_golden.cases[i]
            local path = tc.path:gsub("{book1}", book_id)
            if type(tc.requestHeaders) == "table" and tc.requestHeaders[order_hdr] ~= nil then
                assert.is_truthy(
                    tc.requestHeaders[order_hdr]:match("^" .. string.rep("[0-9a-f]", 32) .. ":[1-9]%d*$"),
                    tc.name
                )
            end

            local got_ok, got_data, got_meta
            if tc.name == "patch_in_progress" then
                client:patchReadProgress(book_id, deepCopy(tc.requestBody), function(ok, d, m)
                    got_ok, got_data, got_meta = ok, d, m
                end)
                assertClientPatchOrderHeader(reqs[#reqs], tc.name)
            elseif tc.name == "patch_completed" then
                -- Enqueue an earlier public patchReadProgress on a delayed worker first (seq 2),
                -- then complete patch_completed immediately on a faster worker (seq 3).
                hold_next_patch = true
                client:patchReadProgress(book_id, { page = 1, completed = false }, function(ok, d, m)
                    deferred_results.patch_stale_order_ignored = { ok = ok, data = d, meta = m }
                end)
                assertClientPatchOrderHeader(reqs[#reqs], "patch_stale_order_ignored(enqueued)")

                client:patchReadProgress(book_id, deepCopy(tc.requestBody), function(ok, d, m)
                    got_ok, got_data, got_meta = ok, d, m
                end)
                assertClientPatchOrderHeader(reqs[#reqs], tc.name)
            elseif tc.name == "patch_stale_order_ignored" then
                local held = table.remove(held_patches, 1)
                assert.is_table(held, tc.name .. ": expected held in-flight patchReadProgress request")
                held.on_done(deliverToServer(held.req))
                local res = deferred_results.patch_stale_order_ignored
                got_ok, got_data, got_meta = res.ok, res.data, res.meta
            elseif tc.name == "patch_invalid_page_zero" then
                -- Public patchReadProgress blocks invalid page=0 client-side without burning a sequence slot.
                local req_count_before = #reqs
                local local_ok, local_err, local_meta
                client:patchReadProgress(book_id, deepCopy(tc.requestBody), function(ok, d, m)
                    local_ok, local_err, local_meta = ok, d, m
                end)
                assert.is_false(local_ok, tc.name)
                assert.is_string(local_err, tc.name)
                assert.is_true(local_meta.validation_error, tc.name)
                assert.are.equal(req_count_before, #reqs, tc.name)
                -- Also verify raw server 400 INVALID_PROGRESS golden error envelope decoding.
                client:_requestJson(tc.method, path, { body = deepCopy(tc.requestBody) }, function(ok, d, m)
                    got_ok, got_data, got_meta = ok, d, m
                end)
            elseif tc.name == "patch_unknown_field_rejected" then
                local sanitized = ApiClient.sanitizeReadProgressPayload(tc.requestBody)
                assert.are.same({ page = 1 }, sanitized, tc.name)
                client:_requestJson(tc.method, path, { body = deepCopy(tc.requestBody) }, function(ok, d, m)
                    got_ok, got_data, got_meta = ok, d, m
                end)
            elseif tc.name == "delete_progress" then
                -- Enqueue a slow in-flight public patchReadProgress (seq 4) before DELETE (seq 5).
                hold_next_patch = true
                client:patchReadProgress(book_id, { page = 2, completed = true }, function(ok, d, m)
                    deferred_results.patch_stale_after_delete_blocked = { ok = ok, data = d, meta = m }
                end)
                assertClientPatchOrderHeader(reqs[#reqs], "patch_stale_after_delete_blocked(enqueued)")

                local del_seq = expected_patch_seq + 1
                client:_requestJson("DELETE", path, {
                    headers = { [order_hdr] = observed_writer_id .. ":" .. tostring(del_seq) },
                }, function(ok, d, m)
                    got_ok, got_data, got_meta = ok, d, m
                end)
            elseif tc.name == "patch_stale_after_delete_blocked" then
                local held = table.remove(held_patches, 1)
                assert.is_table(held, tc.name .. ": expected held in-flight patchReadProgress request")
                held.on_done(deliverToServer(held.req))
                local res = deferred_results.patch_stale_after_delete_blocked
                got_ok, got_data, got_meta = res.ok, res.data, res.meta
            else
                local req_cfg = {}
                if type(tc.requestHeaders) == "table" then
                    req_cfg.headers = deepCopy(tc.requestHeaders)
                end
                if type(tc.requestBody) == "table" then
                    req_cfg.body = deepCopy(tc.requestBody)
                end
                client:_requestJson(tc.method, path, req_cfg, function(ok, d, m)
                    got_ok, got_data, got_meta = ok, d, m
                end)
            end
            assert.are.equal(tc.expectedStatus, got_meta.status, tc.name)

            if tc.expectedStatus >= 400 then
                assert.is_false(got_ok, tc.name)
                assert.are.equal(tc.expectedErrorCode, got_meta.body[progress_golden.errorEnvelope.codeField], tc.name)
                assert.is_string(got_meta.body[progress_golden.errorEnvelope.messageField], tc.name)
            else
                assert.is_true(got_ok, tc.name)
                if tc.expectNullBody then
                    assert.is_nil(got_meta.body, tc.name)
                    assert.are.same({}, got_data, tc.name)
                end
                if tc.expectProgressDtoShape then
                    assert.are.equal(tc.expectedPage, got_data.page, tc.name)
                    assert.are.equal(tc.expectedCompleted, got_data.completed, tc.name)
                    assert.is_string(got_data.readDate, tc.name)
                    assert.is_string(got_data.lastModified, tc.name)
                end
                if tc.expectUpdatedAtHeader then
                    assert.is_truthy(got_meta.headers[updated_hdr], tc.name)
                end
                if tc.expectStaleHeader then
                    assert.are.equal("1", got_meta.headers[stale_hdr], tc.name)
                elseif tc.expectStaleHeader == false then
                    assert.is_nil(got_meta.headers[stale_hdr], tc.name)
                end
            end
        end

        -- Verify nextBook & previousBook endpoints from read_progress_sync.golden.json.
        local nxt_path = progress_golden.endpoints.nextBook:gsub("{bookId}", book_id)
        local prev_path = progress_golden.endpoints.previousBook:gsub("{bookId}", book_id)
        local ok_n, data_n, ok_p, data_p
        client:_requestJson("GET", nxt_path, nil, function(ok, d) ok_n, data_n = ok, d end)
        client:_requestJson("GET", prev_path, nil, function(ok, d) ok_p, data_p = ok, d end)
        assert.is_true(ok_n)
        assert.are.equal("0B2B2C3D4E5F6", data_n.id)
        assert.is_true(ok_p)
        assert.are.equal("0B0B2C3D4E5F6", data_p.id)
        assert.are.equal(13, #reqs)

        -- Verify rapidjson-style null sentinel on `GET /read-progress -> 200 null` also strips cleanly.
        local null_sentinel = {}
        local sentinel_client = makeMockApiClient(function()
            return { ok = true, status = 200, headers = {}, body = "null" }
        end, {
            json = {
                null = null_sentinel,
                encode = ApiClient._builtinJson.encode,
                decode = function(s)
                    if s == "null" then
                        return null_sentinel
                    end
                    return ApiClient._builtinJson.decode(s)
                end,
            },
        })
        local s_ok, s_data, s_meta
        sentinel_client:_requestJson("GET", "/api/v1/books/" .. book_id .. "/read-progress", nil, function(ok, d, m)
            s_ok, s_data, s_meta = ok, d, m
        end)
        assert.is_true(s_ok)
        assert.is_nil(s_meta.body)
        assert.are.same({}, s_data)

        -- Verify every core koplugin_api endpoint in schema_manifest.json is well-formed.
        local endpoint_set = {}
        for i = 1, #manifest.kopluginAPI.endpoints do
            endpoint_set[manifest.kopluginAPI.endpoints[i]] = true
        end
        assert.is_true(endpoint_set[bookshelf.libraries.endpoint])
        assert.is_true(endpoint_set[bookshelf.seriesPage.endpoint])
        assert.is_true(endpoint_set[bookshelf.seriesDetail.endpoint])
        assert.is_true(endpoint_set[bookshelf.booksPage.endpoint])
        assert.is_true(endpoint_set[bookshelf.bookPages.endpoint])
        assert.is_true(endpoint_set[bookshelf.collectionsPage.endpoint])
        assert.is_true(endpoint_set[bookshelf.readlistsPage.endpoint])
        assert.is_true(endpoint_set[bookshelf.continueReading.endpoint])
        assert.is_true(endpoint_set[progress_golden.endpoints.patchReadProgress])
        assert.is_true(endpoint_set[progress_golden.endpoints.nextBook])
        assert.is_true(endpoint_set[progress_golden.endpoints.previousBook])
    end)
end)

-- ============================================================================
-- 3. N-1 Forward & Backward Compatibility Matrix (Wide-In Responses)
-- ============================================================================

describe("N-1 forward & backward compatibility matrix (wide-in responses)", function()
    local bookshelf = loadFixtureJson(KOPLUGIN_API_DIR, "bookshelf_dto.golden.json")
    local progress_golden = loadFixtureJson(KOPLUGIN_API_DIR, "read_progress_sync.golden.json")
    local auth_golden = loadFixtureJson(EINK_OFFLOAD_DIR, "auth_status_capabilities.golden.json")

    it("tolerates v5_future_extended responses with unknown fields, nested structures, and unknown enums", function()
        local future_series = deepCopy(bookshelf.seriesPage.contentSample)
        future_series.futureScalar = "v5-feature"
        future_series.futureFlags = { experimental = true, tags = { "ai_v5", "hdr" } }
        future_series.futureArray = { 10, 20, { deep = "ok" } }
        future_series.metadata.readingDirection = "VERTICAL_3D_FUTURE"
        future_series.metadata.status = "FUTURE_SEASONAL_PAUSE"
        future_series.metadata.futureMetaMap = { score = 9.8, tiers = { "S+", "A" } }

        local future_book = deepCopy(bookshelf.booksPage.contentSample)
        future_book.futureArchiveEngine = "zstd-solid-v5"
        future_book.media.mediaProfile = "FUTURE_3D_HOLO"
        future_book.media.futureCodecHints = { "jxl_v9", "avif2" }
        future_book.readProgress = deepCopy(progress_golden.progressDtoSample)
        future_book.readProgress.page = 14
        future_book.readProgress.futureXPointer = "/v5/fragment[3]"
        future_book.readProgress.futureSyncVector = { node = "n9", lamport = 77 }

        local future_pages = {
            {
                number = 1,
                fileName = "001.jxl",
                mediaType = "image/jxl_v9",
                width = 1200,
                height = 1800,
                sizeBytes = 40960,
                futureHdrMetadata = { peakNits = 1000, profile = "pq" },
                futurePanelBoxes = { { 0, 0, 600, 900 } },
            },
        }

        local future_auth = deepCopy(auth_golden.authenticatedApiKey)
        future_auth.futureSessionTokenHint = "ignored-scalar"
        future_auth.futureOrgMeta = { tenant = "home", roles = { "reader", "curator" } }
        future_auth.capabilities.future_sync_v5 = { enabled = true, mode = "delta_crdt" }
        local feo = future_auth.capabilities.eink_offload_v1
        feo.pipeline_rev = 3
        feo.presets[#feo.presets + 1] = "future_ultra_99"
        feo.formats[#feo.formats + 1] = "jxl_v9"
        feo.dithers[#feo.dithers + 1] = "future_blue_noise"
        feo.resamplers[#feo.resamplers + 1] = "future_ewa"
        feo.applied_ops_tokens[#feo.applied_ops_tokens + 1] = "future_superres"
        feo.futureExperimentalLimits = { maxFrames = 64 }

        local client = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return {
                    ok = true, status = 200,
                    headers = { ["X-FK115-Future-Rev"] = "5" },
                    body = ApiClient._builtinJson.encode(future_auth),
                }
            elseif req.url:find("/api/v1/series/" .. future_series.id .. "/books", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode(
                        makePageEnvelope(bookshelf.seriesPage.pageEnvelopeSample, { future_book })
                    ),
                }
            elseif req.url:find("/api/v1/series/" .. future_series.id, 1, true) then
                return {
                    ok = true, status = 200,
                    headers = { ["X-FK115-Catalog-Revision"] = "999", ["X-FK115-Future-Banner"] = "v5" },
                    body = ApiClient._builtinJson.encode(future_series),
                }
            elseif req.url:find("/api/v1/books/" .. future_book.id .. "/pages", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode(future_pages),
                }
            elseif req.url:find("/api/v1/books/" .. future_book.id .. "/read-progress", 1, true) then
                return {
                    ok = true, status = 200,
                    headers = { ["X-FK115-Progress-Future-Epoch"] = "42" },
                    body = ApiClient._builtinJson.encode(future_book.readProgress),
                }
            end
            return { ok = false, status = 404, headers = {}, body = "{}" }
        end)

        -- 1. Auth capabilities with pipeline_rev=3 & unknown enums parse cleanly without crash.
        local ok_auth, auth_data
        client:checkAuthStatus(function(ok, d) ok_auth, auth_data = ok, d end)
        assert.is_true(ok_auth)
        assert.is_true(auth_data.authenticated)
        assert.is_true(client.parsed_capabilities.offload_enabled)
        assert.is_true(client.parsed_capabilities.koreader_settings)
        assert.are.equal(3, client.parsed_capabilities.pipeline_rev)

        -- 2. Unknown offload config enums safely degrade to known defaults & never leak into query.
        local norm_cfg = OffloadClient.normalizeOffloadConfig({
            mode = "future_ultra_99",
            anti_moire = "quantum_moire_v5",
            dither = "future_blue_noise",
            sharpen = "hyper_edge_v5",
            anti_rainbow = false,
            future_flag = true,
        })
        assert.are.equal("auto", norm_cfg.mode)
        assert.are.equal("auto", norm_cfg.anti_moire)
        assert.are.equal("floyd16", norm_cfg.dither)
        assert.are.equal("standard", norm_cfg.sharpen)

        local plan_future_mode = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "future_ultra_99" }, auto_crop = true },
            { capabilities = client.parsed_capabilities, screen_w = 1264, screen_h = 1680, is_color_screen = false }
        )
        assert.is_true(plan_future_mode.enabled)
        assert.are.equal("crisp_bw", plan_future_mode.preset)
        assert.are.equal("crisp_bw", plan_future_mode.query.eink_preset)
        assert.are.equal(3, plan_future_mode.pipeline_rev)
        assert.is_false(plan_future_mode.compat_antiblur_active)

        local plan_future_custom = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            {
                server_offload = {
                    mode = "custom",
                    custom = {
                        resample = "future_ewa",
                        dither = "future_blue_noise",
                        fmt = "jxl_v9",
                        future_unknown_knob = "drop-me",
                    },
                },
            },
            { capabilities = client.parsed_capabilities, screen_w = 1264, screen_h = 1680, is_color_screen = false }
        )
        assert.is_true(plan_future_custom.enabled)
        assert.are.equal("custom", plan_future_custom.preset)
        assert.is_nil(plan_future_custom.query.fmt)
        assert.is_nil(plan_future_custom.query.future_unknown_knob)
        assert.are.not_equal("future_ewa", plan_future_custom.query.resample)
        assert.are.not_equal("future_blue_noise", plan_future_custom.query.dither)

        -- 3. Unknown X-MA-Applied-Ops tokens and future headers are ignored safely.
        local parsed_hdrs = OffloadClient.parseResponseHeaders({
            ["X-MA-Applied-Ops"] = "cropped,filtered,future_superres,future_hdr",
            ["X-MA-Orig-Size"] = "1200x1800",
            ["X-MA-Out-Size"] = "1072x1448",
            ["X-MA-Offload-Preset"] = "future_ultra_99",
            ["X-MA-Future-Score"] = "99.9",
        })
        assert.is_false(parsed_hdrs.fallback)
        assert.is_true(parsed_hdrs.applied_ops.cropped)
        assert.is_true(parsed_hdrs.applied_ops.filtered)
        assert.is_false(parsed_hdrs.applied_ops.rotated)
        assert.is_false(parsed_hdrs.applied_ops.fitted)
        assert.is_false(parsed_hdrs.applied_ops.dithered)
        assert.is_nil(parsed_hdrs.applied_ops.future_superres)

        -- 4. Series / book / pages / progress DTOs with future unknown fields & unknown readingDirection.
        local ok_s, s_data
        client:getSeriesDetail(future_series.id, function(ok, d) ok_s, s_data = ok, d end)
        assert.is_true(ok_s)
        assert.are.equal("Contract Series", RenderSlots.extractSeriesTitle(s_data))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = s_data.metadata.readingDirection,
        }))
        assert.is_true(RenderSlots.isRtl({ reading_mode = "VERTICAL_3D_FUTURE" }))

        local ok_b, b_data
        client:listSeriesBooks(future_series.id, nil, function(ok, d) ok_b, b_data = ok, d end)
        assert.is_true(ok_b)
        local nb = DetailHelpers.Util.normalizeBook(b_data.content[1], future_series.id)
        assert.are.equal("Vol.01.cbz", nb.title)
        assert.are.equal(14, RenderSlots.extractBookResumePage(b_data.content[1]))

        local ok_p, p_data
        client:getBookPages(future_book.id, function(ok, d) ok_p, p_data = ok, d end)
        assert.is_true(ok_p)
        local slots = RenderSlots.buildRenderSlots(p_data, {}, { w = 1072, h = 1448 })
        assert.are.equal(1, #slots)

        local ok_rp, rp_data
        client:_requestJson("GET", "/api/v1/books/" .. future_book.id .. "/read-progress", nil, function(ok, d)
            ok_rp, rp_data = ok, d
        end)
        assert.is_true(ok_rp)
        assert.are.equal(14, rp_data.page)
        assert.is_false(rp_data.completed)
    end)

    it("tolerates v4_9_legacy_minimal responses missing newer optional fields, headers, and rev-2 capabilities", function()
        local legacy_series = {
            id = "0S_LEGACY_1",
            libraryId = "0A_LEGACY_1",
            name = "Legacy Series",
            booksCount = 3,
            metadata = { title = "Legacy Series" }, -- no readingDirection, no bgmRank, no booksMetadata
        }
        local legacy_book = {
            id = "0B_LEGACY_1",
            seriesId = "0S_LEGACY_1",
            name = "Vol.01.cbz",
            media = { status = "READY", pagesCount = 12 }, -- no mediaProfile, no readProgress, no epubLayout
        }
        local legacy_pages = {
            { number = 1 }, -- no width, height, fileName, mediaType, sizeBytes
            { number = 2 },
        }
        local legacy_progress = {
            page = 4,
            completed = false, -- no deviceId, deviceName, created, lastModified
        }
        local legacy_auth_rev1 = {
            claimed = true,
            authenticated = true,
            username = "legacy_user",
            isAdmin = false,
            capabilities = {
                koreader_settings = true,
                eink_offload_v1 = {
                    enabled = true,
                    version = 1,
                    -- pipeline_rev omitted (pre-rev-2 v4.9.0 server)
                    presets = { "balanced", "crisp_bw", "fast", "custom" },
                    ops = { "crop", "part", "rotate", "descreen", "resample", "dither" },
                    dithers = { "none", "floyd16", "bayer16" }, -- no atkinson16
                    resamplers = { "catmullrom", "mitchell", "lanczos3", "area" }, -- no spline36/bilinear
                    formats = { "auto", "png", "jpeg" },
                    max_edge = 3200,
                    max_pixels = 40000000,
                },
            },
        }
        local ancient_auth_no_caps = {
            claimed = true,
            authenticated = true,
            username = "ancient_user",
            -- capabilities field completely absent
        }

        local use_ancient = false
        local client = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode(use_ancient and ancient_auth_no_caps or legacy_auth_rev1),
                }
            elseif req.url:find("/api/v1/series/0S_LEGACY_1/books", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode({ content = { legacy_book }, totalElements = 1 }),
                }
            elseif req.url:find("/api/v1/series/0S_LEGACY_1", 1, true) then
                return {
                    ok = true, status = 200, headers = {}, -- missing X-FK115-Catalog-Revision & Explicit header
                    body = ApiClient._builtinJson.encode(legacy_series),
                }
            elseif req.url:find("/api/v1/books/0B_LEGACY_1/pages", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode(legacy_pages),
                }
            elseif req.url:find("/api/v1/books/0B_LEGACY_1/read-progress", 1, true) then
                return {
                    ok = true, status = 200, headers = {}, -- missing X-FK115-Progress-Stale/Updated-At
                    body = ApiClient._builtinJson.encode(legacy_progress),
                }
            end
            return { ok = false, status = 404, headers = {}, body = "{}" }
        end)

        -- 1. Legacy series/book/pages/progress without optional headers or fields -> zero nil-index crash.
        local ok_s, s_data, s_meta
        client:getSeriesDetail("0S_LEGACY_1", function(ok, d, m) ok_s, s_data, s_meta = ok, d, m end)
        assert.is_true(ok_s)
        assert.is_nil(s_meta.headers["X-FK115-Catalog-Revision"])
        assert.are.equal("", DetailHelpers.Util.extractSeriesSynopsis(s_data))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = s_data.metadata and s_data.metadata.readingDirection,
        }))

        local ok_b, b_data
        client:listSeriesBooks("0S_LEGACY_1", nil, function(ok, d) ok_b, b_data = ok, d end)
        assert.is_true(ok_b)
        local norm_b = DetailHelpers.Util.normalizeBook(b_data.content[1], "0S_LEGACY_1")
        assert.are.equal("Vol.01.cbz", norm_b.title)
        assert.are.equal(12, norm_b.pages_count)
        assert.are.equal(1, RenderSlots.extractBookResumePage(b_data.content[1]))

        local ok_p, p_data
        client:getBookPages("0B_LEGACY_1", function(ok, d) ok_p, p_data = ok, d end)
        assert.is_true(ok_p)
        local slots = RenderSlots.buildRenderSlots(p_data, {}, { w = 1072, h = 1448 })
        assert.are.equal(2, #slots)
        assert.are.equal("single", slots[1].kind)

        local ok_rp, rp_data, rp_meta
        client:_requestJson("GET", "/api/v1/books/0B_LEGACY_1/read-progress", nil, function(ok, d, m)
            ok_rp, rp_data, rp_meta = ok, d, m
        end)
        assert.is_true(ok_rp)
        assert.are.equal(4, rp_data.page)
        assert.is_nil(rp_meta.headers["X-FK115-Progress-Stale"])

        -- 2. Legacy rev-1 eink_offload_v1 degrades cleanly (compat_antiblur_active, atkinson16->floyd16, spline36->mitchell).
        local ok_a1
        client:checkAuthStatus(function(ok) ok_a1 = ok end)
        assert.is_true(ok_a1)
        assert.is_true(client.parsed_capabilities.offload_enabled)
        assert.are.equal(1, client.parsed_capabilities.pipeline_rev)

        local plan_rev1 = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            {
                server_offload = {
                    mode = "custom",
                    anti_moire = "auto",
                    dither = "atkinson16",
                    custom = { resample = "spline36", dither = "atkinson16" },
                },
            },
            { capabilities = client.parsed_capabilities, screen_w = 1072, screen_h = 1448, is_color_screen = false }
        )
        assert.is_true(plan_rev1.enabled)
        assert.is_true(plan_rev1.compat_antiblur_active)
        assert.are.equal("mitchell", plan_rev1.query.resample)
        assert.are.equal("floyd16", plan_rev1.query.dither)
        assert.is_nil(plan_rev1.query.descreen_adaptive)

        -- 3. Pre-offload server missing `capabilities` entirely disables offload cleanly.
        use_ancient = true
        local ok_a2
        client:checkAuthStatus(function(ok) ok_a2 = ok end)
        assert.is_true(ok_a2)
        assert.is_false(client.parsed_capabilities.offload_enabled)
        assert.is_false(client.parsed_capabilities.koreader_settings)

        -- 4. Empty X-MA-* headers degrade to 100% local pipeline without crash.
        local empty_hdrs = OffloadClient.parseResponseHeaders({})
        assert.is_false(empty_hdrs.fallback)
        assert.are.same({
            cropped = false,
            rotated = false,
            filtered = false,
            fitted = false,
            dithered = false,
        }, empty_hdrs.applied_ops)
    end)
end)

-- ============================================================================
-- 4. Outbound Request Strict-Out Contract Enforcement (请求严出)
-- ============================================================================

describe("outbound request strict-out contract enforcement", function()
    local bookshelf = loadFixtureJson(KOPLUGIN_API_DIR, "bookshelf_dto.golden.json")
    local progress_golden = loadFixtureJson(KOPLUGIN_API_DIR, "read_progress_sync.golden.json")

    it("strictly whitelists read-progress payloads and rejects invalid fields before network", function()
        -- Valid payloads strip every unknown / non-contract key.
        local clean1, err1 = ApiClient.sanitizeReadProgressPayload({
            page = 7,
            completed = false,
            unexpectedField = true,
            xpointer = "/body/DocFragment[1]",
            percent = 0.42,
            client_ts = 1766300000,
            nested = { a = 1 },
        })
        assert.is_nil(err1)
        assert.are.equal(2, countTableKeys(clean1))
        assert.are.same({ page = 7, completed = false }, clean1)

        local clean2, err2 = ApiClient.sanitizeReadProgressPayload({
            completed = true,
            unexpectedField = "drop",
        })
        assert.is_nil(err2)
        assert.are.equal(1, countTableKeys(clean2))
        assert.are.same({ completed = true }, clean2)

        -- Invalid types, non-positive/fractional/NaN/Inf pages, empty or unknown-only payloads fail closed.
        local invalid_payloads = {
            nil,
            "not-a-table",
            42,
            {},
            { unexpectedField = true },
            { page = 0 },
            { page = -3 },
            { page = 1.5 },
            { page = "1" },
            { page = 0 / 0 },
            { page = math.huge },
            { completed = "true" },
            { completed = 1 },
        }
        for i = 1, #invalid_payloads do
            local sanitized, serr = ApiClient.sanitizeReadProgressPayload(invalid_payloads[i])
            assert.is_nil(sanitized, "case #" .. i .. " should be rejected")
            assert.is_string(serr, "case #" .. i .. " should return error message")
        end

        -- ApiClient:patchReadProgress blocks invalid payload before pool:enqueue and strips extras on valid send.
        local client, reqs = makeMockApiClient(function()
            return { ok = true, status = 204, headers = {}, body = "" }
        end)

        local bad_ok, bad_err, bad_meta
        client:patchReadProgress("0B1B2C3D4E5F6", { page = 0, unexpectedField = true }, function(ok, e, m)
            bad_ok, bad_err, bad_meta = ok, e, m
        end)
        assert.is_false(bad_ok)
        assert.is_string(bad_err)
        assert.is_true(bad_meta.validation_error)
        assert.are.equal(0, #reqs)

        local send_ok
        client:patchReadProgress("0B1B2C3D4E5F6", {
            page = 3,
            completed = false,
            unexpectedField = true,
            deviceId = "must-not-send",
        }, function(ok)
            send_ok = ok
        end)
        assert.is_true(send_ok)
        assert.are.equal(1, #reqs)
        assert.are.equal("PATCH", reqs[1].method)
        assert.are.equal("https://manga.example.com/api/v1/books/0B1B2C3D4E5F6/read-progress", reqs[1].url)
        local order_hdr_1 = reqs[1].headers["X-FK115-Progress-Order"]
        assert.is_string(order_hdr_1)
        local writer_id_1 = order_hdr_1:match("^(" .. string.rep("[0-9a-f]", 32) .. "):1$")
        assert.is_string(writer_id_1)
        local sent_body = ApiClient._builtinJson.decode(reqs[1].body)
        assert.are.equal(2, countTableKeys(sent_body))
        assert.are.same({ page = 3, completed = false }, sent_body)

        local send2_ok
        client:patchReadProgress("0B1B2C3D4E5F6", { page = 5, completed = true }, function(ok)
            send2_ok = ok
        end)
        assert.is_true(send2_ok)
        assert.are.equal(2, #reqs)
        assert.are.equal(writer_id_1 .. ":2", reqs[2].headers["X-FK115-Progress-Order"])
    end)

    it("whitelists bookshelf query params and enforces koplugin_api headers with zero forbidden headers", function()
        local client, reqs = makeMockApiClient(function()
            return { ok = true, status = 200, headers = {}, body = "{\"content\":[]}" }
        end)

        -- Bookshelf series query strictly omits unknown/injected params.
        client:listBookshelfSeries({
            library_id = "lib-1",
            merge_bangumi = true,
            sort = "recent",
            search = "manga",
            page = 0,
            size = 20,
            unknown_param = "drop-me",
            admin_override = true,
            csrf_token = "leak",
        }, function() end)

        assert.are.equal(1, #reqs)
        assert.is_truthy(reqs[1].url:find("library_id=lib%-1", 1, false))
        assert.is_truthy(reqs[1].url:find("merge_bangumi=true", 1, true))
        assert.is_truthy(reqs[1].url:find("size=20", 1, true))
        assert.is_nil(reqs[1].url:find("unknown_param", 1, true))
        assert.is_nil(reqs[1].url:find("admin_override", 1, true))
        assert.is_nil(reqs[1].url:find("csrf_token", 1, true))

        -- Outgoing headers include X-API-Key, preserve koplugin_api progress headers,
        -- and strip Origin/Referer/Sec-Fetch-Site in any casing.
        local order_hdr = progress_golden.headers.orderHeader
        local base_hdr = progress_golden.headers.baselineUpdatedAtHeader
        local client_ts_hdr = progress_golden.headers.clientUpdatedAtHeader
        local order_val = "0123456789abcdef0123456789abcdef:4"

        client:_requestJson("PATCH", "/api/v1/books/0B1B2C3D4E5F6/read-progress", {
            body = { page = 5, completed = false },
            headers = {
                [order_hdr] = order_val,
                [base_hdr] = "2026-01-01T00:00:00Z",
                [client_ts_hdr] = "2026-01-01T00:00:05Z",
                ["Origin"] = "https://evil.example.com",
                ["REFERER"] = "https://evil.example.com/page",
                ["sec-fetch-site"] = "cross-site",
            },
        }, function() end)

        assert.are.equal(2, #reqs)
        local hdrs = reqs[2].headers
        assert.are.equal("test-key-compat", hdrs[bookshelf.authHeader])
        assert.are.equal("kobo_libra_2", hdrs["X-FK115-Device-Id"])
        assert.are.equal(order_val, hdrs[order_hdr])
        assert.are.equal("2026-01-01T00:00:00Z", hdrs[base_hdr])
        assert.are.equal("2026-01-01T00:00:05Z", hdrs[client_ts_hdr])
        assertNoForbiddenHeaders(hdrs)

        -- Direct HttpWorker.stripForbiddenHeaders check on mixed-case forbidden headers.
        local cleaned_hdrs = HttpWorker.stripForbiddenHeaders({
            ["X-API-Key"] = "test-key-compat",
            [order_hdr] = order_val,
            ["oRiGiN"] = "https://manga.example.com",
            ["Referer"] = "https://manga.example.com/",
            ["Sec-Fetch-Site"] = "same-origin",
        })
        assertNoForbiddenHeaders(cleaned_hdrs)
        assert.are.equal("test-key-compat", cleaned_hdrs["X-API-Key"])
        assert.are.equal(order_val, cleaned_hdrs[order_hdr])

        -- Outgoing cloud settings strip all forbidden local-only secret/transport keys.
        local stripped = OffloadClient.stripLocalOnlyFields({
            auto_crop = true,
            api_key = "secret-must-strip",
            proxy_mode = "manual",
            proxy_url = "http://127.0.0.1:8888",
            proxy_username = "u",
            proxy_password = "p",
            insecure_tls = true,
            remote_control_enabled = true,
        })
        assert.are.same({ auto_crop = true }, stripped)
    end)
end)
