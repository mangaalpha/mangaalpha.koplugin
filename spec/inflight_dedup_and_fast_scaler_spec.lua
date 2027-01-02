-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Comprehensive unit & live FFI tests for:
--   * KO-D01: HttpWorker.Pool:promoteToInteractive, PoolRouter:promoteToInteractive,
--             and RemotePageSource in-flight request coalescing + lane promotion
--   * KO-D03: FastGrayScaler (fixed-point k=1/2/4 anti-moire grayscale downscaler)
--             and PngBandDecoder (4 MiB horizontal band streaming PNG decoder with
--             strict CRC + libz pre-verification shield, zero fork, zero /tmp)

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    ffi = nil
end

local ok_bit, bit = pcall(require, "bit")
if not ok_bit then
    bit = nil
end

local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local PageSource = require("reader.page_source")
local FastGrayScaler = require("reader.fast_gray_scaler")
local PngBandDecoder = require("reader.png_band_decoder")
local ImagePipeline = require("reader.image_pipeline")

-- ============================================================================
-- Shared Helpers
-- ============================================================================

local function makeDeferredMockPool()
    local state = {
        enqueued = {},
        cancelled = {},
        promoted = {},
        deferred = {},
        next_id = 0,
    }
    local pool = {
        enqueue = function(_self, req, on_done)
            state.next_id = state.next_id + 1
            local tid = state.next_id
            state.enqueued[#state.enqueued + 1] = { tid = tid, req = req }
            state.deferred[tid] = { req = req, on_done = on_done }
            return tid
        end,
        cancel = function(_self, tid)
            if state.deferred[tid] then
                state.cancelled[tid] = true
                state.deferred[tid] = nil
                return true
            end
            return false
        end,
        promoteToInteractive = function(_self, tid)
            state.promoted[#state.promoted + 1] = tid
            if state.deferred[tid] then
                state.deferred[tid].req.lane = HttpWorker.LANE_INTERACTIVE
                return true, "promoted_queued"
            end
            return false, "not_found"
        end,
        closeAll = function() end,
    }
    local client = ApiClient.new({
        server_url = "https://manga.example.com",
        api_key = "test-api-key-dedup",
        device_id = "dev-eink-dedup",
        pool = pool,
    })
    return client, state
end

local function makeCdataGray8Mod()
    local created = {}
    local mod = {
        TYPE_BB8 = "BB8",
        TYPE_BBRGB24 = "BBRGB24",
        created = created,
    }
    function mod.new(w, h, bb_type)
        local bpp = (bb_type == mod.TYPE_BBRGB24) and 3 or 1
        local stride = w * bpp
        local raw = ffi.new("uint8_t[?]", math.max(1, stride * h))
        local bb = {
            w = w,
            h = h,
            bpp = bpp,
            stride = stride,
            is_color = (bpp >= 3),
            bbtype = bb_type or mod.TYPE_BB8,
            data = raw,
            _cdata_owner = raw,
            free_count = 0,
            freed = false,
            rot = 0,
        }
        function bb:getWidth() return self.w end
        function bb:getHeight() return self.h end
        function bb:getBpp() return self.bpp * 8 end
        function bb:getBytesPerPixel() return self.bpp end
        function bb:isRGB() return self.is_color end
        function bb:getType() return self.bbtype end
        function bb:getRotation() return self.rot end
        function bb:newLike(nw, nh, nbpp, ncolor)
            local t = (nbpp == 3 or ncolor) and mod.TYPE_BBRGB24 or mod.TYPE_BB8
            return mod.new(nw, nh, t)
        end
        function bb:free()
            self.free_count = self.free_count + 1
            self.freed = true
        end
        created[#created + 1] = bb
        return bb
    end
    return mod
end

local function loadTestZlib()
    if not ffi then
        return nil
    end
    pcall(ffi.cdef, [[
        unsigned long compressBound(unsigned long sourceLen);
        int compress2(unsigned char *dest, unsigned long *destLen,
                      const unsigned char *source, unsigned long sourceLen, int level);
    ]])
    for _i, name in ipairs({ "libz.so.1", "libz.so", "z" }) do
        local ok, lib = pcall(ffi.load, name)
        if ok and lib ~= nil then
            local has_c = pcall(function()
                return type(lib.compressBound) ~= "nil" and type(lib.compress2) ~= "nil"
            end)
            if has_c then
                return lib
            end
        end
    end
    return nil
end

local CRC_TBL = {}
for idx = 0, 255 do
    local c = idx
    for _b = 1, 8 do
        if (c % 2) == 1 then
            if bit then
                c = bit.bxor(bit.rshift(c, 1), 0xEDB88320)
                if c < 0 then c = c + 4294967296 end
            else
                c = math.floor(c / 2)
            end
        else
            c = math.floor(c / 2)
        end
    end
    CRC_TBL[idx] = c
end

local function testCrc32(s)
    local crc = 0xFFFFFFFF
    for i = 1, #s do
        crc = bit.bxor(bit.rshift(crc, 8), CRC_TBL[bit.band(bit.bxor(crc, s:byte(i)), 0xFF)])
    end
    crc = bit.bxor(crc, 0xFFFFFFFF)
    if crc < 0 then crc = crc + 4294967296 end
    return crc
end

local function u32be(n)
    return string.char(
        math.floor(n / 16777216) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256,
        n % 256
    )
end

local function makePngChunk(ctype, payload)
    local body = ctype .. payload
    return u32be(#payload) .. body .. u32be(testCrc32(body))
end

local function zlibCompress(zlib, raw_bytes)
    local bound = tonumber(zlib.compressBound(#raw_bytes))
    local out = ffi.new("unsigned char[?]", math.max(16, bound))
    local out_len = ffi.new("unsigned long[1]", math.max(16, bound))
    assert.are.equal(0, zlib.compress2(out, out_len, raw_bytes, #raw_bytes, 6))
    return ffi.string(out, tonumber(out_len[0]))
end

local function buildSyntheticPng(zlib, w, h, color_type, bit_depth, raw_scanlines, extra)
    extra = type(extra) == "table" and extra or {}
    local interlace = extra.interlace or 0
    local parts = {
        "\137PNG\r\n\026\n",
        makePngChunk("IHDR", u32be(w) .. u32be(h) .. string.char(bit_depth, color_type, 0, 0, interlace)),
    }
    if extra.pre_chunks then
        for i = 1, #extra.pre_chunks do
            parts[#parts + 1] = makePngChunk(extra.pre_chunks[i][1], extra.pre_chunks[i][2])
        end
    end
    if extra.plte then
        parts[#parts + 1] = makePngChunk("PLTE", extra.plte)
    end
    if extra.trns then
        parts[#parts + 1] = makePngChunk("tRNS", extra.trns)
    end
    local compressed = extra.raw_idat or zlibCompress(zlib, raw_scanlines)
    if extra.split_idat then
        local mid = math.max(1, math.floor(#compressed / 2))
        parts[#parts + 1] = makePngChunk("IDAT", compressed:sub(1, mid))
        if extra.between_idat then
            parts[#parts + 1] = makePngChunk(extra.between_idat[1], extra.between_idat[2])
        end
        parts[#parts + 1] = makePngChunk("IDAT", compressed:sub(mid + 1))
    else
        parts[#parts + 1] = makePngChunk("IDAT", compressed)
    end
    parts[#parts + 1] = makePngChunk("IEND", "")
    return table.concat(parts)
end

-- ============================================================================
-- 1. KO-D01: HttpWorker.Pool:promoteToInteractive & PoolRouter Promotion
-- ============================================================================

describe("KO-D01: HttpWorker.Pool:promoteToInteractive", function()
    it("promotes a queued prefetch job to interactive priority and preserves stats counts", function()
        local started = {}
        local handles = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 1,
            auto_detect_ram = false,
            transport = function(req, cbs)
                local idx = #started + 1
                started[idx] = req.url
                handles[req.url] = cbs
                return { cancel = function() end }
            end,
        })

        local t1 = pool:enqueue({ url = "http://127.0.0.1/p1", lane = HttpWorker.LANE_INTERACTIVE }, function() end)
        local t2 = pool:enqueue({ url = "http://127.0.0.1/p2", lane = HttpWorker.LANE_PREFETCH }, function() end)
        local t3 = pool:enqueue({ url = "http://127.0.0.1/p3", lane = HttpWorker.LANE_PREFETCH }, function() end)

        local st0 = pool:stats()
        assert.are.equal(1, st0.active)
        assert.are.equal(2, st0.queued_by_lane.prefetch)
        assert.are.equal(0, st0.queued_by_lane.interactive)

        -- Already-interactive active job reports already_interactive
        local ok_ai, r_ai = pool:promoteToInteractive(t1)
        assert.is_true(ok_ai)
        assert.are.equal("already_interactive", r_ai)

        -- Promote t3 (behind t2 in prefetch queue) -> jumps ahead of t2 into interactive lane
        local ok_p, reason_p = pool:promoteToInteractive(t3)
        assert.is_true(ok_p)
        assert.are.equal("promoted_queued", reason_p)

        local st1 = pool:stats()
        assert.are.equal(1, st1.queued_by_lane.interactive)
        assert.are.equal(1, st1.queued_by_lane.prefetch)

        -- Already-interactive queued job reports already_interactive
        local ok_q, r_q = pool:promoteToInteractive(t3)
        assert.is_true(ok_q)
        assert.are.equal("already_interactive", r_q)

        -- Finish t1: t3 must dispatch BEFORE t2!
        handles["http://127.0.0.1/p1"].on_done({ ok = true, status = 200, body = "P1" })
        assert.are.same({ "http://127.0.0.1/p1", "http://127.0.0.1/p3" }, started)

        -- Cancelling prefetch lane now cancels t2 but leaves promoted active t3 untouched
        local cancelled_n = pool:cancelLane(HttpWorker.LANE_PREFETCH)
        assert.are.equal(1, cancelled_n)
        local st2 = pool:stats()
        assert.are.equal(1, st2.active_by_lane.interactive)
        assert.are.equal(0, st2.active_by_lane.prefetch)
        assert.are.equal(0, st2.queued)

        -- Finish t3 cleanly and verify zero leaked counts
        handles["http://127.0.0.1/p3"].on_done({ ok = true, status = 200, body = "P3" })
        local st3 = pool:stats()
        assert.are.equal(0, st3.active)
        assert.are.equal(0, st3.active_by_lane.interactive)
        assert.are.equal(0, st3.active_by_lane.prefetch)
        assert.is_not_nil(t2)

        -- Unknown / completed task returns false, "not_found"
        local ok_nf, r_nf = pool:promoteToInteractive(99999)
        assert.is_false(ok_nf)
        assert.are.equal("not_found", r_nf)

        pool:closeAll()
    end)

    it("promotes an active prefetch job in-place so cancelLane('prefetch') never kills it", function()
        local active_cbs = {}
        local cancel_calls = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            auto_detect_ram = false,
            transport = function(req, cbs)
                active_cbs[req.url] = cbs
                return {
                    cancel = function()
                        cancel_calls[req.url] = true
                    end,
                }
            end,
        })

        local done_a, done_b = nil, nil
        local ta = pool:enqueue({ url = "http://127.0.0.1/a", lane = HttpWorker.LANE_PREFETCH }, function(res)
            done_a = res
        end)
        local tb = pool:enqueue({ url = "http://127.0.0.1/b", lane = HttpWorker.LANE_PREFETCH }, function(res)
            done_b = res
        end)
        assert.are.equal(2, pool:stats().active_by_lane.prefetch)

        local ok_p, reason_p = pool:promoteToInteractive(ta)
        assert.is_true(ok_p)
        assert.are.equal("promoted_active", reason_p)
        assert.are.equal(1, pool:stats().active_by_lane.interactive)
        assert.are.equal(1, pool:stats().active_by_lane.prefetch)

        local cancelled = pool:cancelLane(HttpWorker.LANE_PREFETCH)
        assert.are.equal(1, cancelled)
        assert.is_nil(cancel_calls["http://127.0.0.1/a"])
        assert.is_true(cancel_calls["http://127.0.0.1/b"])
        assert.is_not_nil(tb)

        active_cbs["http://127.0.0.1/a"].on_done({ ok = true, status = 200, body = "OK_A" })
        assert.is_table(done_a)
        assert.are.equal("OK_A", done_a.body)
        assert.is_nil(done_b)
        assert.are.equal(0, pool:stats().active_by_lane.interactive)
        assert.are.equal(0, pool:stats().active_by_lane.prefetch)
        pool:closeAll()
    end)

    it("promotes a prefetch job parked in auto-proxy router and dispatches it ahead of prefetch", function()
        local now = 100
        local started = {}
        local probe_cbs = nil
        local pool = HttpWorker.Pool.new({
            max_workers = 1,
            auto_detect_ram = false,
            clock = function() return now end,
            proxy_config = {
                mode = "auto",
                proxy_url = "http://proxy.internal:8080",
                server_url = "http://server.internal:8080",
            },
            transport = function(req, cbs)
                if req._is_router_probe then
                    probe_cbs = cbs
                    return { cancel = function() end }
                end
                started[#started + 1] = req.url
                cbs.on_done({ ok = true, status = 200, body = "OK" })
                return { cancel = function() end }
            end,
        })

        local t1 = pool:enqueue({ url = "http://server.internal:8080/p1", lane = HttpWorker.LANE_PREFETCH }, function() end)
        local t2 = pool:enqueue({ url = "http://server.internal:8080/p2", lane = HttpWorker.LANE_PREFETCH }, function() end)
        assert.is_not_nil(probe_cbs)
        assert.are.equal(2, pool:stats().queued_by_lane.prefetch)

        local ok_r, reason_r = pool:promoteToInteractive(t2)
        assert.is_true(ok_r)
        assert.are.equal("promoted_router", reason_r)
        assert.are.equal(1, pool:stats().queued_by_lane.interactive)
        assert.are.equal(1, pool:stats().queued_by_lane.prefetch)

        -- Resolve direct probe: promoted t2 must execute before t1!
        probe_cbs.on_done({ ok = true, status = 200, body = '{"status":"ok"}' })
        assert.are.same({
            "http://server.internal:8080/p2",
            "http://server.internal:8080/p1",
        }, started)
        assert.is_not_nil(t1)
        pool:closeAll()
    end)

    it("preserves promoted interactive lane when auto-proxy direct attempt fails back into router pending queue", function()
        local now = 100
        local direct_cbs = {}
        local proxy_started = {}
        local probe_cbs = nil
        local probe_count = 0
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            auto_detect_ram = false,
            clock = function() return now end,
            proxy_config = {
                mode = "auto",
                proxy_url = "http://proxy.internal:8080",
                server_url = "http://server.internal:8080",
            },
            transport = function(req, cbs)
                if req._is_router_probe then
                    probe_count = probe_count + 1
                    if probe_count == 1 then
                        -- Initial probe succeeds -> route becomes "direct".
                        cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha"}' })
                    else
                        probe_cbs = cbs
                    end
                    return { cancel = function() end }
                end
                if req.proxy ~= nil then
                    proxy_started[#proxy_started + 1] = { url = req.url, lane = req.lane }
                    cbs.on_done({ ok = true, status = 200, body = "VIA_PROXY" })
                    return { cancel = function() end }
                end
                direct_cbs[req.url] = cbs
                return { cancel = function() end }
            end,
        })

        -- Enqueue two direct prefetch jobs (after probe #1 caches route="direct").
        local t_stay_pf = pool:enqueue({
            url = "http://server.internal:8080/pf_stay",
            lane = HttpWorker.LANE_PREFETCH,
        }, function() end)
        local t_prom = pool:enqueue({
            url = "http://server.internal:8080/pf_promoted",
            lane = HttpWorker.LANE_PREFETCH,
        }, function() end)
        assert.is_not_nil(direct_cbs["http://server.internal:8080/pf_stay"])
        assert.is_not_nil(direct_cbs["http://server.internal:8080/pf_promoted"])

        -- Promote the second direct prefetch job to interactive while in-flight.
        local ok_p, reason_p = pool:promoteToInteractive(t_prom)
        assert.is_true(ok_p)
        assert.are.equal("promoted_active", reason_p)

        -- Fail the unpromoted prefetch job first -> parks in router._pending as prefetch & starts probe #2.
        direct_cbs["http://server.internal:8080/pf_stay"].on_done({
            ok = false, status = nil, error = "connection reset",
        })
        assert.is_not_nil(probe_cbs)

        -- Fail the promoted job second -> MUST preserve interactive lane & jump ahead in router._pending!
        direct_cbs["http://server.internal:8080/pf_promoted"].on_done({
            ok = false, status = nil, error = "connection reset",
        })
        local st = pool:stats()
        assert.are.equal(1, st.queued_by_lane.interactive)
        assert.are.equal(1, st.queued_by_lane.prefetch)

        -- Probe #2 fails -> route switches to "proxy"; promoted job must run FIRST with interactive lane!
        probe_cbs.on_done({ ok = false, status = nil, error = "unreachable" })
        assert.are.equal(2, #proxy_started)
        assert.are.equal("http://server.internal:8080/pf_promoted", proxy_started[1].url)
        assert.are.equal(HttpWorker.LANE_INTERACTIVE, proxy_started[1].lane)
        assert.are.equal("http://server.internal:8080/pf_stay", proxy_started[2].url)
        assert.are.equal(HttpWorker.LANE_PREFETCH, proxy_started[2].lane)
        assert.is_not_nil(t_stay_pf)
        pool:closeAll()
    end)
end)

-- ============================================================================
-- 2. KO-D01: RemotePageSource In-Flight Dedup & Lane Promotion
-- ============================================================================

describe("KO-D01: RemotePageSource in-flight dedup & lane promotion", function()
    it("coalesces interactive turn onto in-flight prefetch with 1 HTTP call, promotes lane, and isolates meta", function()
        local client, state = makeDeferredMockPool()
        local src = PageSource.RemotePageSource.new(client)

        local pf_ok, pf_bytes, pf_meta
        local h_pf = src:fetchSlotBytes("bk-10", { page = 2 }, { lane = "prefetch", bypass_low_bw = true },
            function(ok, bytes, meta)
                pf_ok, pf_bytes, pf_meta = ok, bytes, meta
                meta.mutated_by_pf = true
            end)
        assert.are.equal(1, #state.enqueued)
        assert.are.equal(1, src:getActivePrefetchCount())
        local tid1 = state.enqueued[1].tid
        assert.is_truthy(tostring(h_pf):match("^ps_%d+$"))

        local int_ok, int_bytes, int_meta
        local h_int = src:fetchSlotBytes("bk-10", { page = 2 }, { lane = "interactive", bypass_low_bw = true },
            function(ok, bytes, meta)
                int_ok, int_bytes, int_meta = ok, bytes, meta
            end)
        -- Zero duplicate pool:enqueue calls!
        assert.are.equal(1, #state.enqueued)
        assert.are.same({ tid1 }, state.promoted)
        assert.are.equal(0, src:getActivePrefetchCount())
        assert.are_not.equal(h_pf, h_int)
        assert.is_truthy(tostring(h_int):match("^ps_%d+$"))

        -- Resolve single underlying request -> both listeners receive same bytes & independent meta copies
        state.deferred[tid1].on_done({
            ok = true,
            status = 200,
            headers = { ["content-type"] = "image/jpeg" },
            body = "PAGE2_JPEG_BYTES",
        })
        assert.is_true(pf_ok)
        assert.is_true(int_ok)
        assert.are.equal("PAGE2_JPEG_BYTES", pf_bytes)
        assert.are.equal("PAGE2_JPEG_BYTES", int_bytes)
        assert.is_true(pf_meta.mutated_by_pf)
        assert.is_nil(int_meta.mutated_by_pf)
    end)

    it("protects promoted interactive listener from cancelPrefetch(nil) and single-handle prefetch cancel", function()
        local client, state = makeDeferredMockPool()
        local src = PageSource.RemotePageSource.new(client)

        local pf_called, int_called, other_pf_called = 0, 0, 0
        local h_pf2 = src:fetchSlotBytes("bk-11", { page = 2 }, { lane = "prefetch" }, function()
            pf_called = pf_called + 1
        end)
        local h_pf3 = src:fetchSlotBytes("bk-11", { page = 3 }, { lane = "prefetch" }, function()
            other_pf_called = other_pf_called + 1
        end)
        local h_int2 = src:fetchSlotBytes("bk-11", { page = 2 }, { lane = "interactive" }, function(ok, bytes)
            int_called = int_called + 1
            assert.is_true(ok)
            assert.are.equal("P2_DATA", bytes)
        end)
        assert.are.equal(2, #state.enqueued)
        local tid2 = state.enqueued[1].tid
        local tid3 = state.enqueued[2].tid

        -- cancelPrefetch(nil) cancels page 3 pure prefetch and detaches page 2 prefetch listener,
        -- NEVER cancelling page 2's promoted underlying HTTP request.
        local cancelled_cnt = src:cancelPrefetch(nil)
        assert.are.equal(1, cancelled_cnt)
        assert.is_true(state.cancelled[tid3])
        assert.is_nil(state.cancelled[tid2])

        state.deferred[tid2].on_done({ ok = true, status = 200, headers = {}, body = "P2_DATA" })
        assert.are.equal(0, pf_called)
        assert.are.equal(0, other_pf_called)
        assert.are.equal(1, int_called)
        assert.is_not_nil(h_pf2)
        assert.is_not_nil(h_pf3)
        assert.is_not_nil(h_int2)

        -- Single-handle cancel on a shared entry cancels only that listener; cancelling both kills pool task.
        local pf4_cb, int4_cb = 0, 0
        local h_pf4 = src:fetchSlotBytes("bk-11", { page = 4 }, { lane = "prefetch" }, function()
            pf4_cb = pf4_cb + 1
        end)
        local h_int4 = src:fetchSlotBytes("bk-11", { page = 4 }, { lane = "interactive" }, function()
            int4_cb = int4_cb + 1
        end)
        local tid4 = state.enqueued[3].tid
        assert.is_true(src:cancelPrefetch(h_pf4))
        assert.is_false(src:cancelPrefetch(h_pf4)) -- idempotent 2nd cancel MUST NOT kill h_int4 or tid4!
        assert.is_nil(state.cancelled[tid4])
        assert.is_true(src:cancelPrefetch(h_int4))
        assert.is_true(state.cancelled[tid4])
        assert.are.equal(0, pf4_cb)
        assert.are.equal(0, int4_cb)
    end)

    it("deduplicates repeated prefetch calls and preserves interactive lane across low_bw=0 retry", function()
        local client, state = makeDeferredMockPool()
        local src = PageSource.RemotePageSource.new(client)

        -- Duplicate prefetch coalescing
        local c1, c2 = 0, 0
        local hp1 = src:fetchSlotBytes("bk-12", { page = 1 }, { lane = "prefetch" }, function(ok)
            if ok then c1 = c1 + 1 end
        end)
        local hp2 = src:fetchSlotBytes("bk-12", { page = 1 }, { lane = "prefetch" }, function(ok)
            if ok then c2 = c2 + 1 end
        end)
        assert.are.equal(1, #state.enqueued)
        assert.are.equal(1, src:getActivePrefetchCount())
        assert.are_not.equal(hp1, hp2)
        local tid1 = state.enqueued[1].tid
        state.deferred[tid1].on_done({ ok = true, status = 200, headers = {}, body = "P1" })
        assert.are.equal(1, c1)
        assert.are.equal(1, c2)

        -- Promoted prefetch triggering attempt 2 low_bw=0 retry must stay on interactive lane
        local retry_bytes, retry_meta
        local h_pf = src:fetchSlotBytes("bk-12", { page = 5, lane = "prefetch" }, { prefer_high_res = true }, function() end)
        src:fetchSlotBytes("bk-12", { page = 5, lane = "interactive" }, { prefer_high_res = true }, function(ok, b, m)
            assert.is_true(ok)
            retry_bytes, retry_meta = b, m
        end)
        assert.are.equal(2, #state.enqueued)
        assert.is_not_nil(h_pf)
        local tid5 = state.enqueued[2].tid

        -- First response has low-bandwidth header -> triggers attempt 2
        state.deferred[tid5].on_done({
            ok = true,
            status = 200,
            headers = { ["X-FK115-Low-Bandwidth"] = "1" },
            body = "LOW_BW",
        })
        assert.are.equal(3, #state.enqueued)
        local retry_entry = state.enqueued[3]
        assert.are.equal(HttpWorker.LANE_INTERACTIVE, retry_entry.req.lane)
        assert.is_truthy(retry_entry.req.url:find("low_bw=0", 1, true))

        state.deferred[retry_entry.tid].on_done({ ok = true, status = 200, headers = {}, body = "HIGH_RES" })
        assert.are.equal("HIGH_RES", retry_bytes)
        assert.is_true(retry_meta.retried_high_res)
    end)

    it("keeps idempotent cancelPrefetch(h1) isolated from sibling prefetch & isolates _fanOut exceptions/reentrancy", function()
        local client, state = makeDeferredMockPool()
        local src = PageSource.RemotePageSource.new(client)

        -- 1. Two coalesced prefetch listeners: duplicate cancelPrefetch(h1) returns false and NEVER kills h2 or tid1!
        local pf1_hits, pf2_hits = 0, 0
        local h1 = src:fetchSlotBytes("bk-iso", { page = 1 }, { lane = "prefetch" }, function()
            pf1_hits = pf1_hits + 1
        end)
        local h2 = src:fetchSlotBytes("bk-iso", { page = 1 }, { lane = "prefetch" }, function(ok, b)
            if ok and b == "P1_OK" then pf2_hits = pf2_hits + 1 end
        end)
        local tid1 = state.enqueued[1].tid
        assert.is_true(src:cancelPrefetch(h1))
        assert.is_false(src:cancelPrefetch(h1))
        assert.is_nil(state.cancelled[tid1])
        assert.are.equal(1, src:getActivePrefetchCount())
        state.deferred[tid1].on_done({ ok = true, status = 200, headers = {}, body = "P1_OK" })
        assert.are.equal(0, pf1_hits)
        assert.are.equal(1, pf2_hits)
        assert.is_not_nil(h2)

        -- 2. _fanOut isolates listener exception via pcall so subsequent interactive callback still fires!
        local int_got_body = nil
        local h_bad = src:fetchSlotBytes("bk-iso", { page = 2 }, { lane = "prefetch" }, function()
            error("listener_boom")
        end)
        local h_good = src:fetchSlotBytes("bk-iso", { page = 2 }, { lane = "interactive" }, function(ok, body)
            assert.is_true(ok)
            int_got_body = body
        end)
        local tid2 = state.enqueued[2].tid
        state.deferred[tid2].on_done({ ok = true, status = 200, headers = {}, body = "P2_SAFE" })
        assert.are.equal("P2_SAFE", int_got_body)
        assert.is_not_nil(h_bad)
        assert.is_not_nil(h_good)

        -- 3. Reentrant cancelPrefetch & re-enqueue during _fanOut: sibling cancelled skipped, fresh enqueue preserved.
        local l2_called = 0
        local re_enqueued_body = nil
        local h_r2 = nil
        src:fetchSlotBytes("bk-iso", { page = 3 }, { lane = "prefetch" }, function()
            assert.is_true(src:cancelPrefetch(h_r2))
            -- Re-requesting the same page inside callback must create a new pool request (dedup key detached first).
            src:fetchSlotBytes("bk-iso", { page = 3 }, { lane = "interactive" }, function(ok, body)
                if ok then re_enqueued_body = body end
            end)
        end)
        h_r2 = src:fetchSlotBytes("bk-iso", { page = 3 }, { lane = "prefetch" }, function()
            l2_called = l2_called + 1
        end)
        local tid3 = state.enqueued[3].tid
        state.deferred[tid3].on_done({ ok = true, status = 200, headers = {}, body = "P3_OLD" })
        assert.are.equal(0, l2_called)
        assert.are.equal(4, #state.enqueued)
        local tid4 = state.enqueued[4].tid
        state.deferred[tid4].on_done({ ok = true, status = 200, headers = {}, body = "P3_NEW" })
        assert.are.equal("P3_NEW", re_enqueued_body)

        -- 4. Legacy raw pool_task_id cancel respects active interactive listeners (never kills live interactive task).
        local leg_pf, leg_int = 0, 0
        src:fetchSlotBytes("bk-iso", { page = 4 }, { lane = "prefetch" }, function() leg_pf = leg_pf + 1 end)
        src:fetchSlotBytes("bk-iso", { page = 4 }, { lane = "interactive" }, function(ok)
            if ok then leg_int = leg_int + 1 end
        end)
        local tid5 = state.enqueued[5].tid
        assert.is_true(src:cancelPrefetch(tid5))
        assert.is_false(src:cancelPrefetch(tid5))
        assert.is_nil(state.cancelled[tid5])
        state.deferred[tid5].on_done({ ok = true, status = 200, headers = {}, body = "P4_INT" })
        assert.are.equal(0, leg_pf)
        assert.are.equal(1, leg_int)
    end)

    it("integrates end-to-end with real HttpWorker.Pool to prioritize promoted prefetch over older prefetch", function()
        local dispatch_order = {}
        local pending_cbs = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 1,
            auto_detect_ram = false,
            transport = function(req, cbs)
                dispatch_order[#dispatch_order + 1] = req.url
                pending_cbs[req.url] = cbs
                return { cancel = function() end }
            end,
        })
        local client = ApiClient.new({
            server_url = "https://manga.example.com",
            api_key = "k",
            pool = pool,
        })
        local src = PageSource.RemotePageSource.new(client)

        -- Page 1 occupies the sole worker; Pages 2 and 3 queue in LANE_PREFETCH.
        src:fetchSlotBytes("bk-e2e", { page = 1 }, { lane = "interactive" }, function() end)
        src:fetchSlotBytes("bk-e2e", { page = 2 }, { lane = "prefetch" }, function() end)
        src:fetchSlotBytes("bk-e2e", { page = 3 }, { lane = "prefetch" }, function() end)

        -- User jumps directly to Page 3 while still queued -> promoted ahead of Page 2!
        local got_p3 = nil
        src:fetchSlotBytes("bk-e2e", { page = 3 }, { lane = "interactive" }, function(ok, body)
            if ok then got_p3 = body end
        end)
        assert.are.equal(1, #dispatch_order)
        assert.are.equal(1, pool:stats().queued_by_lane.interactive)
        assert.are.equal(1, pool:stats().queued_by_lane.prefetch)

        -- Complete Page 1 -> Page 3 must start before Page 2!
        pending_cbs[dispatch_order[1]].on_done({ ok = true, status = 200, headers = {}, body = "P1" })
        assert.are.equal(2, #dispatch_order)
        assert.is_truthy(dispatch_order[2]:find("/pages/3?", 1, true))
        pending_cbs[dispatch_order[2]].on_done({ ok = true, status = 200, headers = {}, body = "P3" })
        assert.are.equal("P3", got_p3)
        pool:closeAll()
    end)
end)

-- ============================================================================
-- 3. KO-D03: FastGrayScaler (Fixed-Point Anti-Moire TYPE_BB8 Downscaler)
-- ============================================================================

if ffi then
    describe("KO-D03: FastGrayScaler (reader/fast_gray_scaler.lua)", function()
        it("selects k=1 (>=0.5x), k=2 (0.25..0.5x), k=4 (0.125..0.25x) and preserves solid shades exactly", function()
            local bb_mod = makeCdataGray8Mod()
            local cases = {
                { sw = 120, sh = 80, tw = 72, th = 48, exp_k = 1, val = 173 },
                { sw = 120, sh = 80, tw = 40, th = 28, exp_k = 2, val = 64 },
                { sw = 160, sh = 120, tw = 24, th = 18, exp_k = 4, val = 231 },
            }
            for i = 1, #cases do
                local c = cases[i]
                local src = bb_mod.new(c.sw, c.sh, bb_mod.TYPE_BB8)
                ffi.fill(src.data, c.sw * c.sh, c.val)

                local sc = FastGrayScaler.create(src, c.tw, c.th, { bb_mod = bb_mod })
                assert.is_not_nil(sc)
                assert.are.equal(c.exp_k, sc.k)
                local out = sc:finish()
                assert.is_not_nil(out)
                assert.are.equal(c.tw, out:getWidth())
                assert.are.equal(c.th, out:getHeight())
                assert.are.equal(0, src.free_count)

                local p = ffi.cast("uint8_t *", out.data)
                for y = 0, c.th - 1 do
                    for x = 0, c.tw - 1 do
                        assert.are.equal(c.val, p[y * out.stride + x])
                    end
                end
                out:free()
                src:free()
            end
        end)

        it("eliminates checkerboard moire aliasing at k=2 and k=4 and matches step() vs scaleDown()", function()
            local bb_mod = makeCdataGray8Mod()
            for _i, cfg in ipairs({
                { sw = 128, sh = 128, tw = 48, th = 48, cell = 1, exp_k = 2 },
                { sw = 192, sh = 192, tw = 32, th = 32, cell = 2, exp_k = 4 },
            }) do
                local src = bb_mod.new(cfg.sw, cfg.sh, bb_mod.TYPE_BB8)
                local sp = ffi.cast("uint8_t *", src.data)
                for y = 0, cfg.sh - 1 do
                    for x = 0, cfg.sw - 1 do
                        local dark = ((math.floor(x / cfg.cell) + math.floor(y / cfg.cell)) % 2) == 0
                        sp[y * src.stride + x] = dark and 0 or 255
                    end
                end

                local oneshot = FastGrayScaler.scaleDown(src, cfg.tw, cfg.th, { bb_mod = bb_mod })
                assert.is_not_nil(oneshot)

                local stepper = FastGrayScaler.create(src, cfg.tw, cfg.th, { bb_mod = bb_mod })
                assert.are.equal(cfg.exp_k, stepper.k)
                local steps = 0
                while not stepper:step(5) do
                    steps = steps + 1
                end
                assert.is_true(steps >= 3)
                local stepped = stepper:finish()
                assert.is_not_nil(stepped)

                local p1 = ffi.cast("uint8_t *", oneshot.data)
                local p2 = ffi.cast("uint8_t *", stepped.data)
                for y = 0, cfg.th - 1 do
                    for x = 0, cfg.tw - 1 do
                        local v1 = p1[y * oneshot.stride + x]
                        local v2 = p2[y * stepped.stride + x]
                        assert.are.equal(v1, v2)
                        assert.is_true(v1 >= 124 and v1 <= 132,
                            "expected anti-moire mid-gray ~128, got " .. tostring(v1))
                    end
                end
                oneshot:free()
                stepped:free()
                src:free()
            end
        end)

        it("frees uncommitted dst on :free() without freeing source and rejects ineligible inputs", function()
            local bb_mod = makeCdataGray8Mod()
            local src = bb_mod.new(100, 100, bb_mod.TYPE_BB8)
            local sc = FastGrayScaler.create(src, 50, 50, { bb_mod = bb_mod })
            assert.is_not_nil(sc)
            local dst_ref = bb_mod.created[#bb_mod.created]
            sc:step(10)
            sc:free()
            assert.are.equal(1, dst_ref.free_count)
            assert.are.equal(0, src.free_count)
            assert.is_nil(sc:finish())

            -- < 0.125x, upscaling, same-size, RGB, rotated -> nil
            assert.is_nil(FastGrayScaler.scaleDown(src, 10, 10, { bb_mod = bb_mod }))
            assert.is_nil(FastGrayScaler.scaleDown(src, 120, 120, { bb_mod = bb_mod }))
            assert.is_nil(FastGrayScaler.scaleDown(src, 100, 100, { bb_mod = bb_mod }))

            -- ImagePipeline.scaleBlitbufferCopy falls back cleanly on < 0.125x without failing
            ffi.fill(src.data, 100 * 100, 140)
            local fb = ImagePipeline.scaleBlitbufferCopy(src, 10, 10)
            assert.is_not_nil(fb)
            assert.are.equal(10, fb:getWidth())
            assert.are.equal(140, ffi.cast("uint8_t *", fb.data)[0])
            fb:free()

            src.rot = 90
            assert.is_nil(FastGrayScaler.scaleDown(src, 50, 50, { bb_mod = bb_mod }))
            src:free()

            local rgb = bb_mod.new(64, 64, bb_mod.TYPE_BBRGB24)
            assert.is_nil(FastGrayScaler.scaleDown(rgb, 32, 32, { bb_mod = bb_mod }))
            rgb:free()
        end)

        it("supports raw downscaleGrayBufferInto for 1:1 copy, k=1/2/4, and <0.125x extreme shrink", function()
            local sw, sh = 128, 128
            local src_buf = ffi.new("uint8_t[?]", sw * sh)
            for y = 0, sh - 1 do
                for x = 0, sw - 1 do
                    src_buf[y * sw + x] = ((x + y) % 2 == 0) and 20 or 220
                end
            end
            -- 1:1 copy
            local dst_same = ffi.new("uint8_t[?]", sw * sh)
            assert.is_true(FastGrayScaler.downscaleGrayBufferInto(src_buf, sw, sw, sh, dst_same, sw, sw, sh))
            assert.are.equal(20, dst_same[0])
            assert.are.equal(220, dst_same[1])

            -- Extreme < 0.125x shrink (128 -> 8 = 0.0625x) preserves mean ~120
            local dst_tiny = ffi.new("uint8_t[?]", 8 * 8)
            assert.is_true(FastGrayScaler.downscaleGrayBufferInto(src_buf, sw, sw, sh, dst_tiny, 8, 8, 8))
            assert.is_true(dst_tiny[0] >= 118 and dst_tiny[0] <= 122)
        end)
    end)

    -- ========================================================================
    -- 4. KO-D03: PngBandDecoder (4 MiB Horizontal Band Streaming PNG Decoder)
    -- ========================================================================

    describe("KO-D03: PngBandDecoder (reader/png_band_decoder.lua)", function()
        it("locks AT-18 constants and plans contiguous <=4 MiB horizontal bands with full coverage", function()
            assert.are.equal(4194304, PngBandDecoder.STREAM_PNG_BAND_BYTES)
            assert.are.equal(536870912, PngBandDecoder.STREAM_PNG_MAX_PIXELS)
            assert.are.equal(65536, PngBandDecoder.STREAM_PNG_MAX_DIM)

            for _i, cfg in ipairs({
                { w = 4096, h = 4096, tw = 1024, th = 1024, limit = 4194304 },
                { w = 3000, h = 5000, tw = 900, th = 1500, limit = 4194304 },
                { w = 2000, h = 2000, tw = 500, th = 500, limit = 65536 },
                { w = 800, h = 600, tw = 400, th = 300, limit = 4194304 },
            }) do
                local bands = PngBandDecoder.planBands(cfg.w, cfg.h, cfg.tw, cfg.th, cfg.limit)
                assert.is_true(#bands >= 1)
                assert.are.equal(0, bands[1].dy0)
                assert.are.equal(0, bands[1].sy0)
                for b = 1, #bands do
                    assert.is_true(bands[b].dy1 > bands[b].dy0)
                    assert.is_true(bands[b].sy1 > bands[b].sy0)
                    assert.is_true((bands[b].sy1 - bands[b].sy0) * cfg.w <= cfg.limit)
                    if b > 1 then
                        assert.are.equal(bands[b - 1].dy1, bands[b].dy0)
                        assert.are.equal(bands[b - 1].sy1, bands[b].sy0)
                    end
                end
                assert.are.equal(cfg.th, bands[#bands].dy1)
                assert.are.equal(cfg.h, bands[#bands].sy1)
            end
        end)

        it("streams oversized RGBA/Palette/16-bit PNGs via ImagePipeline with white alpha composite & region crop", function()
            local zlib = loadTestZlib()
            if not zlib or not bit then
                return
            end
            local saved_bb = package.loaded["ffi/blitbuffer"]
            local saved_pipe = package.loaded["reader.image_pipeline"]
            local bb_mod = makeCdataGray8Mod()
            package.loaded["ffi/blitbuffer"] = bb_mod
            package.loaded["reader.image_pipeline"] = nil

            local ok_test, test_err = pcall(function()
                local FreshPipeline = require("reader.image_pipeline")

                -- 1) 600x600 RGBA8 PNG (4bpp work = 1.44 MiB > 512 KiB work cap -> triggers png-band-stream!)
                -- Top half: left=transparent black (composited to white 255), right=opaque black (0)
                -- Bottom half: solid mid-gray (120, 120, 120, 255)
                -- Include malformed-content ancillary tEXt chunk to verify safe chunk-skipping!
                local w, h = 600, 600
                local rows = {}
                local top_row = "\0" .. string.rep("\0\0\0\0", 300) .. string.rep("\0\0\0\255", 300)
                local bot_row = "\0" .. string.rep("\120\120\120\255", 600)
                for y = 1, h do
                    rows[y] = (y <= 300) and top_row or bot_row
                end
                local rgba_png = buildSyntheticPng(zlib, w, h, 6, 8, table.concat(rows), {
                    pre_chunks = { { "tEXt", "Comment\0test-ancillary" } },
                    split_idat = true,
                })

                local bb, meta, err = FreshPipeline.decodeAndTransform(rgba_png, {
                    want_color = false,
                    max_w = 300,
                    max_h = 300,
                    lowmem_work_max_bytes = 512 * 1024,
                })
                assert.is_nil(err)
                assert.is_not_nil(bb)
                assert.are.equal("png-band-stream", meta.decoder)
                assert.is_true(meta.used_lowmem)
                assert.are.equal(600, meta.orig_w)
                assert.are.equal(600, meta.orig_h)
                assert.are.equal(300, bb:getWidth())
                assert.are.equal(300, bb:getHeight())

                local p = ffi.cast("uint8_t *", bb.data)
                -- Top-left transparent -> white 255; top-right opaque black -> 0; bottom -> 120
                assert.are.equal(255, p[20 * bb.stride + 20])
                assert.are.equal(0, p[20 * bb.stride + 250])
                assert.are.equal(120, p[250 * bb.stride + 150])
                bb:free()

                -- 2) /raw region crop into top-right opaque quadrant + bottom strip across band boundary
                local rbb, rmeta, rerr = FreshPipeline.decodeRegionCrop(rgba_png, {
                    x = 250, y = 250, w = 100, h = 100,
                }, {
                    want_color = false,
                    lowmem_work_max_bytes = 512 * 1024,
                })
                assert.is_nil(rerr)
                assert.is_not_nil(rbb)
                assert.are.equal("png-band-stream", rmeta.decoder)
                assert.are.equal(100, rbb:getWidth())
                assert.are.equal(100, rbb:getHeight())
                local rp = ffi.cast("uint8_t *", rbb.data)
                assert.are.equal(255, rp[10 * rbb.stride + 10]) -- x=260,y=260 (transparent -> 255)
                assert.are.equal(0, rp[10 * rbb.stride + 80])   -- x=330,y=260 (black -> 0)
                assert.are.equal(120, rp[80 * rbb.stride + 50]) -- x=300,y=330 (mid-gray -> 120)
                rbb:free()

                -- 3) Palette 8-bit PNG + tRNS + PNG Sub filter (filter_type=1)
                local pw, ph = 200, 200
                local prows = {}
                -- Row with filter=1 (Sub): idx[0]=0 (transparent), delta=0 -> all 0 on top; idx[0]=1 on bottom
                local prow_top = "\1\0" .. string.rep("\0", pw - 1)
                local prow_bot = "\1\1" .. string.rep("\0", pw - 1)
                for y = 1, ph do
                    prows[y] = (y <= 100) and prow_top or prow_bot
                end
                local pal_png = buildSyntheticPng(zlib, pw, ph, 3, 8, table.concat(prows), {
                    plte = "\0\0\0\80\80\80",
                    trns = "\0\255",
                })
                local pbb, pmeta, perr = FreshPipeline.decodeAndTransform(pal_png, {
                    want_color = false,
                    max_w = 100,
                    max_h = 100,
                    lowmem_work_max_bytes = 64 * 1024,
                })
                assert.is_nil(perr)
                assert.are.equal("png-band-stream", pmeta.decoder)
                local pp = ffi.cast("uint8_t *", pbb.data)
                assert.are.equal(255, pp[10 * pbb.stride + 10])
                assert.are.equal(80, pp[80 * pbb.stride + 10])
                pbb:free()

                -- Verify every allocated BlitBuffer was explicitly freed (zero leaks)
                for idx = 1, #bb_mod.created do
                    assert.are.equal(1, bb_mod.created[idx].free_count)
                end
            end)

            package.loaded["ffi/blitbuffer"] = saved_bb
            package.loaded["reader.image_pipeline"] = saved_pipe
            assert.is_true(ok_test, tostring(test_err))
        end)

        it("safely rejects malformed/interlaced/huge PNGs and degrades cleanly on missing symbols (zero abort)", function()
            local zlib = loadTestZlib()
            if not zlib or not bit then
                return
            end
            local bb_mod = makeCdataGray8Mod()
            local base_deps = {
                pipeline = ImagePipeline,
                getBlitbuffer = function() return bb_mod end,
                safeFree = function(b) if b and b.free then b:free() end end,
                clampInt = function(v, lo, hi) return math.max(lo, math.min(hi, math.floor(v))) end,
                host = {},
            }

            -- 1) Bad CRC-32
            local valid_small = buildSyntheticPng(zlib, 4, 4, 0, 8, string.rep("\0\128\128\128\128", 4))
            local bad_crc = valid_small:sub(1, 29) .. "\255\255\255\255" .. valid_small:sub(34)
            local ok_c, i1, err_c, st_c = PngBandDecoder.validateStreamablePng(bad_crc, base_deps)
            assert.is_false(ok_c)
            assert.is_nil(i1)
            assert.are.equal("invalid", st_c)
            assert.is_truthy(err_c:find("CRC", 1, true))

            -- 2) Truncated / corrupt zlib IDAT
            local bad_zlib = buildSyntheticPng(zlib, 4, 4, 0, 8, "", { raw_idat = "\120\156\255\255\255\255" })
            local ok_z, i2, err_z, st_z = PngBandDecoder.validateStreamablePng(bad_zlib, base_deps)
            assert.is_false(ok_z)
            assert.is_nil(i2)
            assert.is_string(err_z)
            assert.are.equal("invalid", st_z)

            -- 3) Invalid scanline filter byte (= 5)
            local bad_filt = buildSyntheticPng(zlib, 4, 2, 0, 8, "\5\0\0\0\0\0\0\0\0\0")
            local ok_f, i3, err_f, st_f = PngBandDecoder.validateStreamablePng(bad_filt, base_deps)
            assert.is_false(ok_f)
            assert.is_nil(i3)
            assert.are.equal("invalid", st_f)
            assert.is_truthy(err_f:find("filter", 1, true))

            -- 4) Out-of-range palette index after PNG Sub filter (filter=1: 1 + 1 = 2 >= 2 entries!)
            local bad_pal = buildSyntheticPng(zlib, 2, 1, 3, 8, "\1\1\1", { plte = "\0\0\0\255\255\255" })
            local ok_p, i4, err_p, st_p = PngBandDecoder.validateStreamablePng(bad_pal, base_deps)
            assert.is_false(ok_p)
            assert.is_nil(i4)
            assert.are.equal("invalid", st_p)
            assert.is_truthy(err_p:find("palette", 1, true))

            -- 5) Unknown critical chunk ("ABCD")
            local bad_crit = buildSyntheticPng(zlib, 2, 2, 0, 8, "\0\1\2\0\3\4", {
                pre_chunks = { { "ABCD", "\1\2\3" } },
            })
            local ok_u, i5, err_u, st_u = PngBandDecoder.validateStreamablePng(bad_crit, base_deps)
            assert.is_false(ok_u)
            assert.is_nil(i5)
            assert.are.equal("invalid", st_u)
            assert.is_truthy(err_u:find("critical", 1, true))

            -- 6) Interlaced PNG (interlace=1) -> unsupported, attempted=false (graceful fallback)
            local interlaced = buildSyntheticPng(zlib, 4, 4, 0, 8, string.rep("\0\0\0\0\0", 4), { interlace = 1 })
            local ibb, imeta, ierr, iatt = PngBandDecoder.decode(base_deps, interlaced, { want_color = false })
            assert.is_nil(ibb)
            assert.is_nil(imeta)
            assert.are.equal("interlaced_png_unsupported", ierr)
            assert.is_false(iatt)

            -- 7) Dimensions exceeding 512 Mpx limit -> invalid, attempted=true
            local huge_ihdr = "\137PNG\r\n\026\n"
                .. makePngChunk("IHDR", u32be(30000) .. u32be(30000) .. string.char(8, 0, 0, 0, 0))
                .. makePngChunk("IDAT", "\0")
                .. makePngChunk("IEND", "")
            local hbb, hmeta, herr, hatt = PngBandDecoder.decode(base_deps, huge_ihdr, { want_color = false })
            assert.is_nil(hbb)
            assert.is_nil(hmeta)
            assert.are.equal("png_dimensions_exceed_stream_limit", herr)
            assert.is_true(hatt)

            -- 8) Missing libz -> conservative abort-free fallback (attempted=false)
            local no_z_deps = {
                pipeline = ImagePipeline,
                getBlitbuffer = function() return bb_mod end,
                safeFree = function(b) if b and b.free then b:free() end end,
                loadSharedLib = function() return nil end,
                host = {},
            }
            local zbb, zm, zerr, zatt = PngBandDecoder.decode(no_z_deps, valid_small, { want_color = false })
            assert.is_nil(zbb)
            assert.is_nil(zm)
            assert.are.equal("zlib_precheck_unavailable", zerr)
            assert.is_false(zatt)

            -- 9) Missing libpng16 symbol (Android monolibtic simulation) -> attempted=false
            local no_png_deps = {
                pipeline = ImagePipeline,
                getBlitbuffer = function() return bb_mod end,
                safeFree = function(b) if b and b.free then b:free() end end,
                loadSharedLib = function(ko_args)
                    if ko_args and ko_args[1] == "z" then
                        return zlib
                    end
                    return {} -- stub table missing png_* symbols
                end,
                host = {},
            }
            local pbb, pm, perr, patt = PngBandDecoder.decode(no_png_deps, valid_small, { want_color = false })
            assert.is_nil(pbb)
            assert.is_nil(pm)
            assert.are.equal("libpng_stream_unavailable", perr)
            assert.is_false(patt)

            -- 10) Lowercase reserved bit (byte 3) chunk type "tExt" with valid CRC-32 -> blocked before libpng!
            local big_rows = string.rep("\0" .. string.rep("\160", 200), 200)
            local text_reserved_png = buildSyntheticPng(zlib, 200, 200, 0, 8, big_rows, {
                pre_chunks = { { "tExt", "Comment\0bad-reserved-bit" } },
            })
            local ok_res, i_res, err_res, st_res = PngBandDecoder.validateStreamablePng(text_reserved_png, base_deps)
            assert.is_false(ok_res)
            assert.is_nil(i_res)
            assert.are.equal("invalid PNG chunk type", err_res)
            assert.are.equal("invalid", st_res)
            local rbb, rmeta, rerr, ratt = PngBandDecoder.decode(base_deps, text_reserved_png, {
                want_color = false,
                lowmem_work_max_bytes = 64 * 1024,
            })
            assert.is_nil(rbb)
            assert.is_nil(rmeta)
            assert.are.equal("invalid PNG chunk type", rerr)
            assert.is_true(ratt)
            -- ImageDecoders.validatePngIntegrity (non-band path) MUST also reject lowercase byte 3 ("tExt")!
            local small_text_reserved = buildSyntheticPng(zlib, 4, 4, 0, 8, string.rep("\0\128\128\128\128", 4), {
                pre_chunks = { { "tExt", "Comment\0bad-reserved-bit" } },
            })
            local sbb, smeta, serr = ImagePipeline.decodeAndTransform(small_text_reserved, {
                want_color = false,
            })
            assert.is_nil(sbb)
            assert.is_nil(smeta)
            assert.are.equal("invalid PNG chunk type", serr)

            -- 11) tRNS before PLTE on RGB PNG -> blocked before libpng!
            local rgb_rows = string.rep("\0" .. string.rep("\10\20\30", 4), 4)
            local trns_before_plte = buildSyntheticPng(zlib, 4, 4, 2, 8, rgb_rows, {
                pre_chunks = { { "tRNS", "\0\0\0\0\0\0" } },
                plte = "\0\0\0\255\255\255",
            })
            local ok_tp, i_tp, err_tp, st_tp = PngBandDecoder.validateStreamablePng(trns_before_plte, base_deps)
            assert.is_false(ok_tp)
            assert.is_nil(i_tp)
            assert.are.equal("invalid", st_tp)
            assert.is_truthy(err_tp:find("PLTE", 1, true))

            -- 12) Malformed cLLI, mDCV, and unknown ancillary chunks on oversized PNG -> safely ignored (0 SIGABRT)!
            local hdr_ancillary_png = buildSyntheticPng(zlib, 200, 200, 0, 8, big_rows, {
                pre_chunks = {
                    { "cLLI", "\1" },
                    { "mDCV", "\2\3" },
                    { "aBCd", "\9\8\7" },
                },
            })
            local abb, ameta, aerr, aatt = PngBandDecoder.decode(base_deps, hdr_ancillary_png, {
                want_color = false,
                max_w = 100,
                max_h = 100,
                lowmem_work_max_bytes = 64 * 1024,
            })
            assert.is_nil(aerr)
            assert.is_true(aatt)
            assert.is_not_nil(abb)
            assert.are.equal("png-band-stream", ameta.decoder)
            assert.are.equal(160, ffi.cast("uint8_t *", abb.data)[10 * abb.stride + 10])
            abb:free()

            -- 13) Missing required png_set_benign_errors / png_set_keep_unknown_chunks -> attempted=false!
            local partial_png_lib = {
                png_get_libpng_ver = true, png_create_read_struct = true, png_create_info_struct = true,
                png_destroy_read_struct = true, png_init_io = true, png_read_info = true,
                png_get_image_width = true, png_get_image_height = true, png_set_strip_16 = true,
                png_set_palette_to_rgb = true, png_set_expand_gray_1_2_4_to_8 = true,
                png_set_tRNS_to_alpha = true, png_read_update_info = true, png_get_rowbytes = true,
                png_read_row = true, png_set_background_fixed = true, png_set_rgb_to_gray_fixed = true,
            }
            local partial_deps = {
                pipeline = ImagePipeline,
                getBlitbuffer = function() return bb_mod end,
                safeFree = function(b) if b and b.free then b:free() end end,
                loadSharedLib = function(ko_args)
                    if ko_args and ko_args[1] == "z" then return zlib end
                    return partial_png_lib
                end,
                host = {},
            }
            local mbb, mm, merr, matt = PngBandDecoder.decode(partial_deps, valid_small, { want_color = false })
            assert.is_nil(mbb)
            assert.is_nil(mm)
            assert.are.equal("libpng_stream_unavailable", merr)
            assert.is_false(matt)
        end)
    end)
end
