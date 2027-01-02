-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.
--
-- Offline unit tests for Wave K-3 Lane 2:
--   * reader/page_source.lua
--   * reader/eink_swipe_governor.lua
--   * reader/reader_settings.lua
--   * reader/native_epub_bridge.lua

local ok_lfs, lfs = pcall(require, "lfs")
if not ok_lfs then
    lfs = nil
end

local ApiClient = require("api_client")
local Launcher = require("launcher")
local Storage = require("storage")
local PageSource = require("reader.page_source")
local EinkSwipeGovernor = require("reader.eink_swipe_governor")
local ReaderSettings = require("reader.reader_settings")
local NativeEpubBridge = require("reader.native_epub_bridge")

-- ============================================================================
-- Shared Offline Test Helpers
-- ============================================================================

local function makeTempDir()
    local base = os.tmpname()
    os.remove(base)
    if lfs then
        assert(lfs.mkdir(base))
    else
        os.execute("mkdir -p '" .. base .. "'")
    end
    return base
end

local function removeDirRecursive(path)
    if not path or path == "" then
        return
    end
    if lfs then
        local attr = lfs.attributes(path)
        if not attr then
            return
        end
        if attr.mode ~= "directory" then
            os.remove(path)
            return
        end
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                removeDirRecursive(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    end
end

local function makeFakeScheduler()
    local sched = {
        now = 0,
        tasks = {},
        schedule_calls = 0,
        unschedule_calls = 0,
    }
    function sched:scheduleIn(delay_sec, fn)
        self.schedule_calls = self.schedule_calls + 1
        self.tasks[#self.tasks + 1] = {
            due = self.now + delay_sec,
            delay = delay_sec,
            fn = fn,
            cancelled = false,
        }
    end
    function sched:unschedule(fn)
        self.unschedule_calls = self.unschedule_calls + 1
        for i = #self.tasks, 1, -1 do
            if self.tasks[i].fn == fn then
                self.tasks[i].cancelled = true
                table.remove(self.tasks, i)
            end
        end
    end
    function sched:advance(dt)
        local target = self.now + dt
        local ran = 0
        while true do
            local next_idx = nil
            local earliest = nil
            for i = 1, #self.tasks do
                local t = self.tasks[i]
                if not t.cancelled and t.due <= target + 1e-9 then
                    if earliest == nil or t.due < earliest then
                        earliest = t.due
                        next_idx = i
                    end
                end
            end
            if not next_idx then
                break
            end
            local task = table.remove(self.tasks, next_idx)
            if task.due > self.now then
                self.now = task.due
            end
            ran = ran + 1
            task.fn()
        end
        self.now = target
        return ran
    end
    function sched:pendingCount()
        return #self.tasks
    end
    return sched
end

local function makeMockApiClient(handler)
    local reqs = {}
    local cancelled = {}
    local next_id = 0
    local deferred = {}

    local pool = {
        enqueue = function(_self, req, on_done)
            next_id = next_id + 1
            local tid = next_id
            reqs[#reqs + 1] = req
            if handler then
                local res = handler(req, tid, on_done)
                if res == "DEFER" then
                    deferred[tid] = { req = req, on_done = on_done }
                elseif type(res) == "table" and type(on_done) == "function" then
                    on_done(res)
                end
            end
            return tid
        end,
        cancel = function(_self, tid)
            cancelled[tid] = true
            deferred[tid] = nil
            return true
        end,
        closeAll = function() end,
    }

    local client = ApiClient.new({
        server_url = "https://manga.example.com",
        api_key = "test-api-key-001",
        device_id = "dev-kobo-test",
        pool = pool,
    })
    return client, reqs, cancelled, deferred
end

local function makeUniformGrid(val)
    local g = {}
    for i = 1, EinkSwipeGovernor.GHOSTING_GRID_W * EinkSwipeGovernor.GHOSTING_GRID_H do
        g[i] = val
    end
    return g
end

local function makeCheckerboardGrid(low, high)
    local w = EinkSwipeGovernor.GHOSTING_GRID_W
    local h = EinkSwipeGovernor.GHOSTING_GRID_H
    local g = {}
    for gy = 1, h do
        for gx = 1, w do
            local idx = (gy - 1) * w + gx
            g[idx] = ((gx + gy) % 2 == 0) and low or high
        end
    end
    return g
end

local function makeStrictDevice(flags)
    flags = flags or {}
    local dev = {
        model = flags.model or "MockEink",
        call_log = {},
    }
    local methods = {
        "isKindle", "isKobo", "isMTK", "hasColorScreen", "isAndroid",
        "isPocketBook", "isSunxi", "isSDL", "hasHardwareDithering",
    }
    for i = 1, #methods do
        local m = methods[i]
        dev[m] = function(self_arg)
            -- Enforce colon + parentheses call contract (INVARIANTS.md §1.6).
            assert.are.equal(dev, self_arg, "Device:" .. m .. "() must be invoked with colon")
            dev.call_log[m] = (dev.call_log[m] or 0) + 1
            return flags[m] == true
        end
    end
    return dev
end

-- ============================================================================
-- 1. RemotePageSource (reader/page_source.lua)
-- ============================================================================

describe("RemotePageSource (reader/page_source.lua)", function()
    it("reports isLocal() == false and normalizes getManifest from api_client:getBookPages", function()
        local client, reqs = makeMockApiClient(function(req)
            if req.url:find("/api/v1/books/bk%-42/pages$", 1, false) then
                return {
                    ok = true,
                    status = 200,
                    headers = { ["content-type"] = "application/json" },
                    body = "[{\"number\":1,\"width\":1200,\"height\":1800,\"mediaType\":\"image/jpeg\"},"
                        .. "{\"number\":2,\"mediaType\":\"image/png\"}]",
                }
            end
            return { ok = false, status = 404, body = "{}" }
        end)

        local src = PageSource.RemotePageSource.new(client)
        assert.is_false(src:isLocal())

        local got_ok, manifest
        src:getManifest("bk-42", function(ok, m)
            got_ok = ok
            manifest = m
        end)

        assert.is_true(got_ok)
        assert.are.equal(1, #reqs)
        assert.are.equal("bk-42", manifest.book_id)
        assert.are.equal(2, manifest.total_pages)
        assert.are.equal(1, manifest.pages[1].number)
        assert.are.equal(1200, manifest.pages[1].width)
        assert.are.equal(1800, manifest.pages[1].height)
        assert.are.equal("image/jpeg", manifest.pages[1].media_type)
        assert.are.equal(2, manifest.pages[2].number)
        assert.are.equal(0, manifest.pages[2].width)
        assert.are.equal(0, manifest.pages[2].height)
        assert.are.equal("image/png", manifest.pages[2].media_type)
    end)

    it("routes fetchSlotBytes solely through buildPageRequest and retries once with low_bw=0 when prefer_high_res", function()
        local build_calls = 0
        local client, reqs = makeMockApiClient(function(req)
            if req.url:find("low_bw=0", 1, true) then
                return {
                    ok = true,
                    status = 200,
                    headers = { ["Content-Type"] = "image/jpeg" },
                    body = "HIGH_RES_JPEG_BYTES",
                }
            end
            return {
                ok = true,
                status = 200,
                headers = { ["x-fk115-low-bandwidth"] = "1", ["Content-Type"] = "image/jpeg" },
                body = "LOW_BW_JPEG_BYTES",
            }
        end)

        local orig_build = client.buildPageRequest
        client.buildPageRequest = function(self_arg, book_id, slot_item, profile)
            build_calls = build_calls + 1
            return orig_build(self_arg, book_id, slot_item, profile)
        end

        local src = PageSource.RemotePageSource.new(client)
        local got_ok, got_bytes, got_meta, got_err
        src:fetchSlotBytes("bk-7", { page = 3 }, { prefer_high_res = true }, function(ok, bytes, meta, err)
            got_ok, got_bytes, got_meta, got_err = ok, bytes, meta, err
        end)

        assert.is_true(got_ok)
        assert.is_nil(got_err)
        assert.are.equal("HIGH_RES_JPEG_BYTES", got_bytes)
        assert.are.equal(2, build_calls)
        assert.are.equal(2, #reqs)
        assert.is_nil(reqs[1].url:find("low_bw=0", 1, true))
        assert.is_not_nil(reqs[2].url:find("low_bw=0", 1, true))
        assert.is_false(got_meta.low_bandwidth)
        assert.is_true(got_meta.retried_high_res)
        assert.is_table(got_meta.applied_ops)
        assert.is_false(got_meta.applied_ops.cropped)
    end)

    it("does not retry low-bandwidth response when prefer_high_res is false and caps retry at once", function()
        local client, reqs = makeMockApiClient(function()
            return {
                ok = true,
                status = 200,
                headers = { ["X-FK115-Low-Bandwidth"] = "1" },
                body = "LOW_BW_ONLY",
            }
        end)

        local src = PageSource.RemotePageSource.new(client)
        local ok1, bytes1, meta1
        src:fetchSlotBytes("bk-8", { page = 1 }, {}, function(ok, bytes, meta)
            ok1, bytes1, meta1 = ok, bytes, meta
        end)
        assert.is_true(ok1)
        assert.are.equal("LOW_BW_ONLY", bytes1)
        assert.is_true(meta1.low_bandwidth)
        assert.are.equal(1, #reqs)

        -- Even with prefer_high_res, a server still returning low-bw must not infinite-loop.
        local ok2, bytes2, meta2
        src:fetchSlotBytes("bk-8", { page = 2 }, { prefer_high_res = true }, function(ok, bytes, meta)
            ok2, bytes2, meta2 = ok, bytes, meta
        end)
        assert.is_true(ok2)
        assert.are.equal("LOW_BW_ONLY", bytes2)
        assert.is_true(meta2.low_bandwidth)
        assert.is_true(meta2.retried_high_res)
        assert.are.equal(3, #reqs)

        -- Explicit force_transcode suppresses low_bw=0 retry even if prefer_high_res were set.
        local ok3, bytes3, meta3
        src:fetchSlotBytes("bk-8", { page = 3 }, { prefer_high_res = true, force_transcode = true }, function(ok, bytes, meta)
            ok3, bytes3, meta3 = ok, bytes, meta
        end)
        assert.is_true(ok3)
        assert.are.equal("LOW_BW_ONLY", bytes3)
        assert.is_false(meta3.retried_high_res)
        assert.are.equal(4, #reqs)
        assert.is_nil(reqs[4].url:find("low_bw=0", 1, true))
    end)

    it("flags meta.archive_locked on HTTP 423 or ARCHIVE_LOCKED payload", function()
        local client = makeMockApiClient(function(req)
            if req.url:find("/pages/1?", 1, true) then
                return {
                    ok = false,
                    status = 423,
                    headers = { ["content-type"] = "application/json" },
                    body = "{\"code\":\"ARCHIVE_LOCKED\"}",
                }
            end
            return {
                ok = false,
                status = 403,
                headers = { ["content-type"] = "application/json" },
                body = "{\"error\":\"ARCHIVE_LOCKED: password required\"}",
            }
        end)

        local src = PageSource.RemotePageSource.new(client)
        local ok1, bytes1, meta1
        src:fetchSlotBytes("bk-enc", { page = 1 }, {}, function(ok, bytes, meta)
            ok1, bytes1, meta1 = ok, bytes, meta
        end)
        assert.is_false(ok1)
        assert.is_nil(bytes1)
        assert.are.equal(423, meta1.status)
        assert.is_true(meta1.archive_locked)

        local ok2, bytes2, meta2
        src:fetchSlotBytes("bk-enc", { page = 2 }, {}, function(ok, bytes, meta)
            ok2, bytes2, meta2 = ok, bytes, meta
        end)
        assert.is_false(ok2)
        assert.is_nil(bytes2)
        assert.is_true(meta2.archive_locked)
    end)

    it("cancels individual or all in-flight prefetch tasks and cleans up all tasks on close()", function()
        local client, reqs, cancelled, deferred = makeMockApiClient(function()
            return "DEFER"
        end)

        local src = PageSource.RemotePageSource.new(client)
        local cb_called = 0
        local t_inter = src:fetchSlotBytes("bk-9", { page = 1, lane = "interactive" }, {}, function()
            cb_called = cb_called + 1
        end)
        local t_pf1 = src:fetchSlotBytes("bk-9", { page = 2, lane = "prefetch" }, {}, function()
            cb_called = cb_called + 1
        end)
        local t_pf2 = src:fetchSlotBytes("bk-9", { page = 3, lane = "prefetch" }, {}, function()
            cb_called = cb_called + 1
        end)

        assert.are.equal(3, #reqs)
        assert.are.equal(2, src:getActivePrefetchCount())
        -- Opaque listener handles are decoupled from underlying mock pool task IDs (1, 2, 3).
        local tid_inter, tid_pf1, tid_pf2 = 1, 2, 3
        assert.are_not.equal(t_inter, t_pf1)
        assert.are_not.equal(t_pf1, t_pf2)

        -- Cancel a single prefetch task via its opaque handle (and verify idempotent 2nd cancel).
        assert.is_true(src:cancelPrefetch(t_pf1))
        assert.is_false(src:cancelPrefetch(t_pf1))
        assert.is_true(cancelled[tid_pf1])
        assert.is_nil(cancelled[tid_pf2])
        assert.is_nil(cancelled[tid_inter])
        assert.are.equal(1, src:getActivePrefetchCount())

        -- Cancel all remaining prefetch tasks without cancelling interactive task.
        local count = src:cancelPrefetch(nil)
        assert.are.equal(1, count)
        assert.is_true(cancelled[tid_pf2])
        assert.is_nil(cancelled[tid_inter])
        assert.are.equal(0, src:getActivePrefetchCount())

        -- Close cancels remaining interactive tasks as well.
        src:close()
        assert.is_true(cancelled[tid_inter])
        assert.are.equal(0, cb_called)
        assert.is_nil(deferred[tid_inter])
    end)
end)

-- ============================================================================
-- 2. EinkSwipeGovernor (reader/eink_swipe_governor.lua)
-- ============================================================================

describe("EinkSwipeGovernor (reader/eink_swipe_governor.lua)", function()
    it("computes horizontal alignment dynamically for 8px i.MX and 16px MTK screens", function()
        assert.are.equal(8, EinkSwipeGovernor.computeAlignment(nil))
        assert.are.equal(8, EinkSwipeGovernor.computeAlignment({ alignment_constraint = 8 }))
        assert.are.equal(16, EinkSwipeGovernor.computeAlignment({ dither_alignment_constraint = 16 }))
        assert.are.equal(16, EinkSwipeGovernor.computeAlignment({
            dither_alignment_constraint = 8,
            alignment_constraint = 16,
        }))
    end)

    it("detects swipe paths across Kindle MTK, i.MX Kobo, Sunxi, color, Android, PocketBook and SDL", function()
        -- Kindle MTK grayscale with _MTK_ToggleFastMode -> mtk_p2sw
        local kindle_mtk = makeStrictDevice({ isKindle = true, isMTK = true, hasColorScreen = false })
        local mtk_screen = { _MTK_ToggleFastMode = function() end, refreshPartial = function() end }
        assert.are.equal("mtk_p2sw", EinkSwipeGovernor.detectSwipePath(kindle_mtk, mtk_screen))
        assert.is_true((kindle_mtk.call_log.isKindle or 0) >= 1)
        assert.is_true((kindle_mtk.call_log.isMTK or 0) >= 1)
        assert.is_true((kindle_mtk.call_log.hasColorScreen or 0) >= 1)

        -- i.MX Kobo grayscale with refreshPartial -> mxcfb_strips
        local kobo_imx = makeStrictDevice({ isKobo = true, hasColorScreen = false })
        local kobo_screen = { refreshPartial = function() end }
        assert.are.equal("mxcfb_strips", EinkSwipeGovernor.detectSwipePath(kobo_imx, kobo_screen))

        -- Sunxi (Elipsa 1 / Sage) must be excluded from mxcfb_strips -> standard
        local kobo_sunxi = makeStrictDevice({ isKobo = true, isSunxi = true, hasColorScreen = false })
        assert.are.equal("standard", EinkSwipeGovernor.detectSwipePath(kobo_sunxi, kobo_screen))

        -- Color e-ink (Kaleido) must always fall back to standard (even on Kindle MTK)
        local color_kindle = makeStrictDevice({ isKindle = true, isMTK = true, hasColorScreen = true })
        assert.are.equal("standard", EinkSwipeGovernor.detectSwipePath(color_kindle, mtk_screen))

        -- Android / PocketBook / SDL -> standard
        local android = makeStrictDevice({ isAndroid = true })
        assert.are.equal("standard", EinkSwipeGovernor.detectSwipePath(android, kobo_screen))
        local pocketbook = makeStrictDevice({ isPocketBook = true })
        assert.are.equal("standard", EinkSwipeGovernor.detectSwipePath(pocketbook, kobo_screen))
        local sdl = makeStrictDevice({ isSDL = true })
        assert.are.equal("standard", EinkSwipeGovernor.detectSwipePath(sdl, kobo_screen))
    end)

    it("computes <=8 aligned non-MTK strips covering 100% of width without overflow", function()
        -- Kobo MTK 16px alignment, request 20 strips -> clamped to 8; LTR sweeps left-to-right (x=0 -> sw).
        local strips_ltr = EinkSwipeGovernor.computeNonMtkStrips(1264, 1680, "ltr", 16, 20)
        assert.are.equal(8, #strips_ltr)
        local total_w = 0
        local prev_end = 0
        for i = 1, #strips_ltr do
            local s = strips_ltr[i]
            assert.are.equal(0, s.x % 16)
            assert.are.equal(0, s.w % 16)
            assert.are.equal(prev_end, s.x)
            assert.are.equal(0, s.y)
            assert.are.equal(1680, s.h)
            assert.is_true(s.x + s.w <= 1264)
            prev_end = s.x + s.w
            total_w = total_w + s.w
        end
        assert.are.equal(1264, total_w)

        -- RTL reverses sweep order (right-to-left: x descending from right edge down to 0).
        local strips_rtl = EinkSwipeGovernor.computeNonMtkStrips(1264, 1680, "rtl", 16, 8)
        assert.are.equal(8, #strips_rtl)
        assert.are.equal(strips_ltr[8].x, strips_rtl[1].x)
        assert.are.equal(0, strips_rtl[8].x)
        for i = 2, #strips_rtl do
            assert.is_true(strips_rtl[i].x < strips_rtl[i - 1].x)
        end

        -- Non-multiple screen width clamps final strip cleanly to screen_w.
        local strips_odd = EinkSwipeGovernor.computeNonMtkStrips(1000, 1400, "ltr", 16, 8)
        assert.are.equal(8, #strips_odd)
        for i = 1, #strips_odd - 1 do
            assert.are.equal(0, strips_odd[i].x % 16)
            assert.are.equal(0, strips_odd[i].w % 16)
        end
        local last = strips_odd[#strips_odd]
        assert.are.equal(0, last.x % 16)
        assert.are.equal(1000, last.x + last.w)
    end)

    it("samples 24x32 normalized luma grid from mock Blitbuffer and color structs", function()
        local mock_u8 = {
            w = 240,
            h = 320,
            getPixel = function(_self, x, _y)
                return x < 120 and 0 or 255
            end,
        }
        local grid = EinkSwipeGovernor.sampleGrid24x32(mock_u8)
        assert.are.equal(768, #grid)
        assert.are.equal(0.0, grid[1])
        assert.are.equal(1.0, grid[24])

        local strict_color_mt = {
            __eq = function(_a, b)
                if b == nil then
                    error("KOReader FFI Color __eq crashes on nil comparison")
                end
                return false
            end,
        }
        local mock_c8 = {
            getWidth = function() return 48 end,
            getHeight = function() return 64 end,
            getPixel = function(_self, _x, _y)
                return setmetatable({
                    getColor8 = function()
                        return setmetatable({ a = 128 }, strict_color_mt)
                    end,
                }, strict_color_mt)
            end,
        }
        local grid_c8 = EinkSwipeGovernor.sampleGrid24x32(mock_c8)
        assert.are.equal(768, #grid_c8)
        assert.is_true(math.abs(grid_c8[1] - (128 / 255)) < 1e-6)
    end)

    it("defaults to every_1 full refresh and swipe_mode off out of the box", function()
        local gov = EinkSwipeGovernor.new()
        assert.are.equal("every_1", gov.refresh_policy)
        assert.are.equal("off", gov.swipe_mode)

        local r = gov:evaluateTurn(makeUniformGrid(0.5))
        assert.is_true(r.need_full_refresh)
        assert.are.equal("every_1", r.reason)

        local dirty_calls = {}
        local kobo = makeStrictDevice({ isKobo = true, hasColorScreen = false })
        local screen = { w = 1072, h = 1448, alignment_constraint = 8, refreshPartial = function() end }
        local res = gov:performTurnRefresh({
            device = kobo,
            screen = screen,
            ui_manager = {
                setDirty = function(_self, widget, mode)
                    dirty_calls[#dirty_calls + 1] = { widget = widget, mode = mode }
                end,
            },
            widget = "reader_w",
            need_full_refresh = false,
        })
        assert.are.equal("standard", res.path)
        assert.are.equal(0, res.steps)
        assert.are.equal(1, #dirty_calls)
    end)

    it("triggers peak, global, hard_max=36, resets cleanly, and suppresses high-texture false positives", function()
        local gov = EinkSwipeGovernor.new({ refresh_policy = "smart_ghosting" })

        -- 1. Dark (<80/255) -> Bright (>200/255) in flat region immediately triggers peak >= 0.34.
        local r1 = gov:evaluateTurn(makeUniformGrid(0.05))
        assert.is_false(r1.need_full_refresh)
        local r2 = gov:evaluateTurn(makeUniformGrid(0.98))
        assert.is_true(r2.need_full_refresh)
        assert.are.equal("peak", r2.reason)
        assert.is_true(r2.peak_ghost >= EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD)

        -- 2. Reset zeros state.
        gov:resetGhosting()
        assert.are.equal(0, gov:getGhostingState().pages_since_full)

        -- 3. Global threshold (>= 0.14) without reaching peak (>= 0.34): uniform mild brightening.
        -- prev=0.35 (>80/255 so mild jump), curr=0.95 -> delta=0.6, jump=0.15, G=0.164 -> global>=0.14 & peak<0.34.
        local g1 = gov:evaluateTurn(makeUniformGrid(0.35))
        assert.is_false(g1.need_full_refresh)
        local g2 = gov:evaluateTurn(makeUniformGrid(0.95))
        assert.is_true(g2.need_full_refresh)
        assert.are.equal("global", g2.reason)
        assert.is_true(g2.peak_ghost < EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD)
        assert.is_true(g2.global_ghost >= EinkSwipeGovernor.GHOSTING_GLOBAL_THRESHOLD)

        -- 4. Static page turns stay below peak/global until exact page 36 triggers hard_max.
        gov:resetGhosting()
        local flat_white = makeUniformGrid(0.95)
        for p = 1, 35 do
            local r = gov:evaluateTurn(flat_white)
            assert.is_false(r.need_full_refresh, "unexpected full refresh at static page " .. tostring(p))
            assert.are.equal(p, r.pages_since_full)
        end
        local r36 = gov:evaluateTurn(flat_white)
        assert.is_true(r36.need_full_refresh)
        assert.are.equal("hard_max", r36.reason)
        assert.are.equal(36, r36.pages_since_full)

        -- 5. Texture masking suppresses dark -> high-contrast checkerboard transition.
        gov:resetGhosting()
        gov:evaluateTurn(makeUniformGrid(0.05))
        local r_tex = gov:evaluateTurn(makeCheckerboardGrid(0.0, 1.0))
        assert.is_false(r_tex.need_full_refresh)
        assert.is_true(r_tex.peak_ghost < EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD)

        -- 6. Fixed-interval & follow_koreader policies.
        gov:resetGhosting()
        assert.is_false(gov:evaluateTurn(flat_white, "follow_koreader").need_full_refresh)
        gov:resetGhosting()
        assert.is_false(gov:evaluateTurn(flat_white, "every_3").need_full_refresh)
        assert.is_false(gov:evaluateTurn(flat_white, "every_3").need_full_refresh)
        assert.is_true(gov:evaluateTurn(flat_white, "every_3").need_full_refresh)
    end)

    it("cancels in-flight swipe timers on rapid next turn, toggles MTK fast mode safely, and handles full/color", function()
        local sched = makeFakeScheduler()
        local dirty_calls = {}
        local ui_mgr = {
            setDirty = function(_self, widget, mode, region, dither)
                dirty_calls[#dirty_calls + 1] = {
                    widget = widget,
                    mode = mode,
                    region = region,
                    dither = dither,
                }
            end,
        }
        local kobo = makeStrictDevice({ isKobo = true, hasColorScreen = false })
        local screen = {
            w = 1072,
            h = 1448,
            alignment_constraint = 8,
            refreshPartial = function() end,
        }

        local gov = EinkSwipeGovernor.new({
            device = kobo,
            screen = screen,
            ui_manager = ui_mgr,
            scheduler = sched,
            swipe_mode = "standard",
        })

        -- Start non-MTK 8-strip swipe (first strip runs immediately, 7 scheduled at 0.024s intervals).
        local res1 = gov:performTurnRefresh({ widget = "reader_w", direction = "rtl" })
        assert.are.equal("mxcfb_strips", res1.path)
        assert.are.equal(8, res1.steps)
        assert.are.equal(0.024, res1.interval_sec)
        assert.are.equal(1, #dirty_calls)
        assert.is_true(gov:isSwipePending())

        -- Advance 2 strips then interrupt with a rapid full refresh.
        sched:advance(0.048)
        assert.are.equal(3, #dirty_calls)

        local res_full = gov:performTurnRefresh({ widget = "reader_w", need_full_refresh = true })
        assert.are.equal("full", res_full.mode)
        assert.is_false(gov:isSwipePending())
        assert.are.equal(0, sched:pendingCount())
        local last_dirty = dirty_calls[#dirty_calls]
        assert.are.equal("reader_w", last_dirty.widget)
        assert.are.equal("full", last_dirty.mode)
        assert.is_true(last_dirty.dither)
        assert.are.equal(0, gov:getGhostingState().pages_since_full)

        -- Full refresh without explicit widget falls back to "all" (NEVER nil!).
        gov:performTurnRefresh({ need_full_refresh = true })
        local fallback_dirty = dirty_calls[#dirty_calls]
        assert.are.equal("all", fallback_dirty.widget)
        assert.are.equal("full", fallback_dirty.mode)
        assert.is_true(fallback_dirty.dither)

        -- MTK P2SW pairs _MTK_ToggleFastMode(true) and (false) even when interrupted.
        local fast_toggles = {}
        local kindle_mtk = makeStrictDevice({ isKindle = true, isMTK = true, hasColorScreen = false })
        local mtk_screen = {
            w = 1236,
            h = 1648,
            dither_alignment_constraint = 16,
            _MTK_ToggleFastMode = function(_self, on)
                fast_toggles[#fast_toggles + 1] = on
            end,
        }
        local res_mtk = gov:performTurnRefresh({
            device = kindle_mtk,
            screen = mtk_screen,
            widget = "reader_w",
            swipe_mode = "fast",
        })
        assert.are.equal("mtk_p2sw", res_mtk.path)
        assert.are.equal(6, res_mtk.steps)
        assert.are.same({ true }, fast_toggles)
        gov:cancelPendingSwipe()
        assert.are.same({ true, false }, fast_toggles)

        -- Color screen falls back to UIManager:setDirty(widget, "partial").
        local color_dev = makeStrictDevice({ isKobo = true, hasColorScreen = true })
        local before_len = #dirty_calls
        local res_col = gov:performTurnRefresh({
            device = color_dev,
            screen = screen,
            widget = "reader_w",
        })
        assert.are.equal("partial", res_col.mode)
        assert.are.equal("standard", res_col.path)
        assert.are.equal("partial", dirty_calls[before_len + 1].mode)
        assert.are.equal("reader_w", dirty_calls[before_len + 1].widget)
    end)
end)

-- ============================================================================
-- 3. ReaderSettings (reader/reader_settings.lua)
-- ============================================================================

describe("ReaderSettings (reader/reader_settings.lua)", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir()
    end)

    after_each(function()
        removeDirRecursive(tmp_dir)
    end)

    it("collects hardware profile via colon Device:*() calls and parses /proc/meminfo", function()
        local dev = makeStrictDevice({
            model = "KoboClaraBW",
            isKobo = true,
            hasColorScreen = false,
            hasHardwareDithering = true,
        })
        local scr = {
            getWidth = function() return 1072 end,
            getHeight = function() return 1448 end,
            getDPI = function() return 300 end,
            hw_dithering = true,
        }
        local prof = ReaderSettings.collectHardwareProfile(dev, scr, "MemTotal:         524288 kB\nMemFree: 100000 kB\n")
        assert.are.equal("KoboClaraBW", prof.model)
        assert.are.equal(1072, prof.screen_w)
        assert.are.equal(1448, prof.screen_h)
        assert.are.equal(300, prof.dpi)
        assert.is_false(prof.is_color)
        assert.is_true(prof.has_hw_dither)
        assert.are.equal(512, prof.ram_mb)
        assert.are.equal("kobo", prof.platform)
    end)

    it("enforces device-only key isolation and strict series > device > global > defaults evaluation", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
        local sched = makeFakeScheduler()

        local rs_a = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            device_id = "dev-A",
            scheduler = sched,
        })

        -- Reject continuous webtoon mode per UD-05.
        local ok_wt, err_wt = rs_a:setSetting("global", nil, "reading_mode", "webtoon")
        assert.is_false(ok_wt)
        assert.is_string(err_wt)

        -- Set global, device, and series layers for reading/filter keys.
        local gen0 = rs_a:getRenderProfileGen()
        assert.is_true(rs_a:setSetting("global", nil, "reading_mode", "ltr"))
        assert.are.equal(gen0 + 1, rs_a:getRenderProfileGen())
        assert.is_true(rs_a:setSetting("device", nil, "reading_mode", "rtl"))
        assert.are.equal(gen0 + 2, rs_a:getRenderProfileGen())
        assert.is_true(rs_a:setSetting("series", "ser-1", "reading_mode", "vertical_paged"))
        assert.are.equal(gen0 + 3, rs_a:getRenderProfileGen())

        -- Non-visual key must not bump render_profile_gen.
        assert.is_true(rs_a:setSetting("global", nil, "show_page_number", false))
        assert.are.equal(gen0 + 3, rs_a:getRenderProfileGen())

        -- Hardware-only key written with scope="series" must be forced into devices["dev-A"].device_prefs.
        assert.is_true(rs_a:setSetting("series", "ser-1", "swipe_mode", "fast"))
        assert.is_nil(rs_a.cfg.series["ser-1"].swipe_mode)
        assert.is_nil(rs_a.cfg.global.swipe_mode)
        assert.are.equal("fast", rs_a.cfg.devices["dev-A"].device_prefs.swipe_mode)

        local eff_s1, ov_s1 = rs_a:getEffective("ser-1")
        assert.are.equal("vertical_paged", eff_s1.reading_mode)
        assert.is_true(ov_s1.reading_mode)
        assert.are.equal("fast", eff_s1.swipe_mode)
        assert.is_false(ov_s1.swipe_mode)
        assert.is_false(eff_s1.show_page_number)
        assert.is_true(eff_s1.auto_crop) -- from DEFAULTS

        -- Series without override falls back to device > global > DEFAULTS.
        local eff_s2, ov_s2 = rs_a:getEffective("ser-2")
        assert.are.equal("rtl", eff_s2.reading_mode) -- device overrides global
        assert.is_false(ov_s2.reading_mode)

        -- Persist and open on device B: device A's hardware prefs MUST NOT bleed into device B.
        rs_a:flushSyncNow()
        local rs_b = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            device_id = "dev-B",
            scheduler = sched,
        })
        local eff_b1 = rs_b:getEffective("ser-1")
        assert.are.equal("off", eff_b1.swipe_mode) -- dev-B default, unaffected by dev-A's "fast"
        assert.are.equal("every_1", eff_b1.refresh_policy)
        assert.is_false(eff_b1.show_page_number)
        assert.is_true(eff_b1.lockscreen_manga_cover)
        assert.is_true(eff_b1.keep_wifi_alive)
        assert.are.equal("vertical_paged", eff_b1.reading_mode) -- series override shared
        local eff_b2 = rs_b:getEffective("ser-2")
        assert.are.equal("ltr", eff_b2.reading_mode) -- global (not dev-A's device override)

        -- Verify scale_type="original" and new device-only keys stay isolated per device.
        assert.is_true(rs_b:setSetting("global", nil, "scale_type", "original"))
        assert.are.equal("original", rs_b:getEffective("ser-1").scale_type)
        assert.is_true(rs_b:setSetting("series", "ser-1", "lockscreen_manga_cover", false))
        assert.is_true(rs_b:setSetting("series", "ser-1", "keep_wifi_alive", false))
        assert.is_nil(rs_b.cfg.series["ser-1"].lockscreen_manga_cover)
        assert.is_nil(rs_b.cfg.series["ser-1"].keep_wifi_alive)
        assert.is_false(rs_b.cfg.devices["dev-B"].device_prefs.lockscreen_manga_cover)
        assert.is_false(rs_b.cfg.devices["dev-B"].device_prefs.keep_wifi_alive)
    end)

    it("debounces 250ms, atomically persists locally BEFORE pushing koreader.* keys, and degrades silently on HTTP 400", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
        local sched = makeFakeScheduler()
        local order_log = {}

        local wrapped_storage = {}
        for k, v in pairs(Storage) do
            wrapped_storage[k] = v
        end
        wrapped_storage.saveConfig = function(cfg, opts)
            order_log[#order_log + 1] = "save_local"
            return Storage.saveConfig(cfg, opts)
        end

        local client, reqs = makeMockApiClient(function(req)
            order_log[#order_log + 1] = "http_" .. req.method
            if req.method == "PATCH" then
                return {
                    ok = false,
                    status = 400,
                    body = "{\"code\":\"INVALID_CLIENT_SETTING\"}",
                }
            end
            return { ok = true, status = 200, body = "{}" }
        end)

        local rs = ReaderSettings.new({
            storage = wrapped_storage,
            storage_opts = storage_opts,
            api_client = client,
            device_id = "dev-sync-1",
            scheduler = sched,
        })

        -- Apply 4-key levels preset ("clean_contrast": 12/88/46) -> coalesced into 1 debounced sync.
        assert.is_true(rs:applyLevelsPreset("series", "ser-9", "clean_contrast"))
        assert.is_true(rs:setSetting("global", nil, "auto_crop", false))
        assert.is_true(rs:setSetting("device", nil, "refresh_policy", "every_5"))

        -- Before 250ms: nothing persisted or sent yet.
        assert.are.equal(0, #order_log)
        assert.are.equal(0, #reqs)

        -- Advance past 250ms -> single local atomic write followed by single PATCH.
        sched:advance(0.25)
        assert.are.same({ "save_local", "http_PATCH" }, order_log)
        assert.are.equal(1, #reqs)

        -- Verify strict koreader.* keys and zero webui.* leakage.
        local body = reqs[1].body
        assert.is_not_nil(body:find("koreader.reader.global", 1, true))
        assert.is_not_nil(body:find("koreader.reader.series.ser-9", 1, true))
        assert.is_not_nil(body:find("koreader.device.dev-sync-1", 1, true))
        assert.is_nil(body:find("webui.", 1, true))

        -- Legacy 400 degraded silently: local file still saved with exact preset values.
        assert.is_false(client.cloud_settings_supported)
        local persisted = Storage.loadConfig(storage_opts)
        assert.is_true(persisted.series["ser-9"].level_enabled)
        assert.are.equal(12, persisted.series["ser-9"].level_black)
        assert.are.equal(88, persisted.series["ser-9"].level_white)
        assert.are.equal(46, persisted.series["ser-9"].level_center)
        assert.are.equal("every_5", persisted.devices["dev-sync-1"].device_prefs.refresh_policy)

        -- Subsequent edits still save locally while ApiClient short-circuits HTTP PATCH cleanly.
        rs:setSetting("global", nil, "invert_colors", true)
        sched:advance(0.25)
        assert.are.equal(1, #reqs)
        assert.is_true(Storage.loadConfig(storage_opts).global.invert_colors)
    end)

    it("supports clearSeriesKey, resetSeriesOverrides DELETE, and pullFromCloud foreign-device isolation", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
        local sched = makeFakeScheduler()
        local client, reqs = makeMockApiClient(function(req)
            if req.method == "GET" then
                return {
                    ok = true,
                    status = 200,
                    body = ApiClient._builtinJson.encode({
                        ["koreader.reader.global"] = { value = "{\"reading_mode\":\"ltr\",\"swipe_mode\":\"off\"}" },
                        ["koreader.reader.series.s-cloud"] = { value = "{\"auto_crop\":false}" },
                        ["koreader.device.dev-mine"] = {
                            value = "{\"device_prefs\":{\"swipe_mode\":\"slow\",\"grid_density\":\"compact\"}}",
                        },
                        ["koreader.device.dev-other"] = {
                            value = "{\"device_prefs\":{\"swipe_mode\":\"off\",\"grid_density\":\"large\"}}",
                        },
                        ["webui.reader.global"] = { value = "{\"reading_mode\":\"webtoon\"}" },
                    }),
                }
            end
            return { ok = true, status = 204, body = "" }
        end)

        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = client,
            device_id = "dev-mine",
            scheduler = sched,
        })

        -- pullFromCloud merges own device + global + series, ignores foreign device & webui.* & global device-only leak.
        local pulled_ok = false
        rs:pullFromCloud(function(ok)
            pulled_ok = ok
        end)
        assert.is_true(pulled_ok)
        local eff_sc, ov_sc = rs:getEffective("s-cloud")
        assert.are.equal("ltr", eff_sc.reading_mode)
        assert.is_false(eff_sc.auto_crop)
        assert.is_true(ov_sc.auto_crop)
        assert.are.equal("slow", eff_sc.swipe_mode) -- from dev-mine, NOT dev-other or global leak
        assert.are.equal("compact", eff_sc.grid_density)
        assert.is_nil(rs.cfg.devices["dev-other"])

        -- clearSeriesKey falls back to global/default.
        rs:setSetting("series", "s-cloud", "invert_colors", true)
        assert.is_true(rs:clearSeriesKey("s-cloud", "invert_colors"))
        local eff_after_clear, ov_after_clear = rs:getEffective("s-cloud")
        assert.is_false(eff_after_clear.invert_colors)
        assert.is_false(ov_after_clear.invert_colors)

        -- resetSeriesOverrides removes local series node and emits DELETE for koreader.reader.series.<id>.
        local del_ok = false
        rs:resetSeriesOverrides("s-cloud", function(ok)
            del_ok = ok
        end)
        assert.is_true(del_ok)
        assert.is_nil(rs.cfg.series["s-cloud"])
        local last_req = reqs[#reqs]
        assert.are.equal("DELETE", last_req.method)
        assert.are.equal("[\"koreader.reader.series.s-cloud\"]", last_req.body)
    end)

    it("preserves externally updated disk cfg.auth and sibling devices across all saves and tolerates load errors", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local sched = makeFakeScheduler()

        -- Seed disk with initial auth + sibling device node.
        assert.is_true(Storage.saveAuth({
            server_url = "https://old.example.com",
            api_key = "fk115_old_key",
            insecure_tls = false,
        }, storage_opts))
        local seed_cfg = Storage.loadConfig(storage_opts)
        local sibling = Storage.ensureDeviceNode(seed_cfg, "dev-sibling", { model = "KindlePW5" })
        sibling.device_prefs.swipe_mode = "slow"
        assert.is_true(Storage.saveConfig(seed_cfg, storage_opts))

        local client = makeMockApiClient(function(req)
            if req.method == "GET" then
                return {
                    ok = true,
                    status = 200,
                    body = ApiClient._builtinJson.encode({
                        ["koreader.reader.global"] = { value = "{\"reading_mode\":\"ltr\"}" },
                    }),
                }
            end
            return { ok = true, status = 204, body = "" }
        end)

        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = client,
            device_id = "dev-mine",
            scheduler = sched,
        })

        -- Simulate mangaalpha.txt USB import updating disk cfg.auth AFTER ReaderSettings initialized.
        assert.is_true(Storage.saveAuth({
            server_url = "https://new.example.com",
            api_key = "fk115_fresh_usb",
            insecure_tls = true,
        }, storage_opts))

        -- 1. flushSyncNow must preserve fresh disk auth and sibling device node.
        rs:setSetting("global", nil, "auto_crop", false)
        rs:setSetting("series", "ser-auth", "invert_colors", true)
        rs:flushSyncNow()

        local after_flush = Storage.loadConfig(storage_opts)
        assert.are.equal("https://new.example.com", after_flush.auth.server_url)
        assert.are.equal("fk115_fresh_usb", after_flush.auth.api_key)
        assert.is_true(after_flush.auth.insecure_tls)
        assert.are.equal("slow", after_flush.devices["dev-sibling"].device_prefs.swipe_mode)
        assert.is_false(after_flush.global.auto_crop)
        assert.is_true(after_flush.series["ser-auth"].invert_colors)

        -- 2. Another auth rotation followed by resetSeriesOverrides must still preserve disk auth.
        assert.is_true(Storage.saveAuth({ api_key = "fk115_rotated_2" }, storage_opts))
        rs:resetSeriesOverrides("ser-auth")
        local after_reset = Storage.loadConfig(storage_opts)
        assert.are.equal("fk115_rotated_2", after_reset.auth.api_key)
        assert.are.equal("slow", after_reset.devices["dev-sibling"].device_prefs.swipe_mode)
        assert.is_nil(after_reset.series["ser-auth"])

        -- 3. Another auth rotation followed by pullFromCloud must still preserve disk auth.
        assert.is_true(Storage.saveAuth({ api_key = "fk115_rotated_3" }, storage_opts))
        rs:pullFromCloud()
        local after_pull = Storage.loadConfig(storage_opts)
        assert.are.equal("fk115_rotated_3", after_pull.auth.api_key)
        assert.are.equal("ltr", after_pull.global.reading_mode)
        assert.are.equal("slow", after_pull.devices["dev-sibling"].device_prefs.swipe_mode)

        -- 4. If loadConfig fails with a read error, existing in-memory auth MUST NOT be wiped.
        local saved_configs = {}
        local flaky_storage = {
            loadConfig = function()
                return { auth = { server_url = "", api_key = "", insecure_tls = false }, global = {}, devices = {}, series = {} },
                    "simulated_io_error"
            end,
            saveConfig = function(cfg_in)
                saved_configs[#saved_configs + 1] = cfg_in
                return true, nil
            end,
            ensureDeviceNode = Storage.ensureDeviceNode,
        }
        rs.storage = flaky_storage
        rs:setSetting("global", nil, "auto_crop", true)
        rs:flushSyncNow()
        assert.are.equal(1, #saved_configs)
        assert.are.equal("fk115_rotated_3", saved_configs[1].auth.api_key)
    end)

    it("retains dirty flags on network failure and preserves newer in-flight edits during async flush", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local sched = makeFakeScheduler()
        local mode = "fail"
        local client, reqs, cancelled, deferred = makeMockApiClient(function(req)
            if mode == "fail" then
                return { ok = false, status = 503, body = "{\"error\":\"offline\"}" }
            elseif mode == "defer" then
                return "DEFER"
            end
            return { ok = true, status = 204, body = "" }
        end)
        assert.is_table(cancelled)

        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = client,
            device_id = "dev-retry",
            scheduler = sched,
        })

        -- 1. Network failure keeps dirty flags intact so next flush retries PATCH.
        rs:setSetting("global", nil, "auto_crop", false)
        rs:setSetting("series", "ser-r1", "invert_colors", true)
        local ok_fail = nil
        rs:flushSyncNow(function(ok)
            ok_fail = ok
        end)
        assert.is_false(ok_fail)
        assert.are.equal(1, #reqs)
        assert.is_true(rs._dirty.global)
        assert.is_true(rs._dirty.series["ser-r1"])

        -- 2. Retry succeeds asynchronously; meanwhile user makes a newer global edit while PATCH #2 is in-flight!
        mode = "defer"
        local ok_retry = nil
        rs:flushSyncNow(function(ok)
            ok_retry = ok
        end)
        assert.are.equal(2, #reqs)
        local inflight_tid = 2
        assert.is_not_nil(deferred[inflight_tid])

        -- Newer edit arrives BEFORE PATCH #2 callback fires.
        rs:setSetting("global", nil, "reading_mode", "ltr")

        -- Now PATCH #2 completes with ok = true: ser-r1 clears, but global MUST stay dirty!
        deferred[inflight_tid].on_done({ ok = true, status = 204, headers = {}, body = "" })
        assert.is_true(ok_retry)
        assert.is_nil(rs._dirty.series["ser-r1"])
        assert.is_true(rs._dirty.global)

        -- 3. Next flush sends ONLY the newer global change and clears dirty on ok = true.
        mode = "ok"
        rs:flushSyncNow()
        assert.are.equal(3, #reqs)
        assert.is_not_nil(reqs[3].body:find("koreader.reader.global", 1, true))
        assert.is_nil(reqs[3].body:find("koreader.reader.series.ser-r1", 1, true))
        assert.is_false(rs._dirty.global)

        -- 4. Failed DELETE also stays in _deleted_series and retries cleanly.
        mode = "fail"
        local del_fail = nil
        rs:resetSeriesOverrides("ser-r1", function(ok)
            del_fail = ok
        end)
        assert.is_false(del_fail)
        assert.is_true(rs._deleted_series["ser-r1"])

        mode = "ok"
        local del_retry_ok = nil
        rs:flushSyncNow(function(ok)
            del_retry_ok = ok
        end)
        assert.is_true(del_retry_ok)
        assert.is_nil(rs._deleted_series["ser-r1"])
        assert.are.equal("DELETE", reqs[#reqs].method)
    end)

    it("aligns cover_first=true, bidirectional rotation/zoom/landscape aliases, setBatch, and eink_contrast/off presets", function()
        local RenderSlots = require("reader.render_slots")
        assert.is_true(ReaderSettings.DEFAULTS.cover_first)
        assert.is_true(RenderSlots.DEFAULT_SETTINGS.cover_first)
        assert.are.equal(ReaderSettings.DEFAULTS.auto_crop, RenderSlots.DEFAULT_SETTINGS.auto_crop)
        assert.are.equal(ReaderSettings.DEFAULTS.dual_page_mode, RenderSlots.DEFAULT_SETTINGS.dual_page_mode)
        assert.are.equal(
            ReaderSettings.DEFAULTS.always_show_chapter_transition,
            RenderSlots.DEFAULT_SETTINGS.always_show_chapter_transition
        )
        assert.are.equal(ReaderSettings.DEFAULTS.tap_pan_wide_first, RenderSlots.DEFAULT_SETTINGS.tap_pan_wide_first)
        assert.are.equal(ReaderSettings.DEFAULTS.landscape_auto_zoom_wide, RenderSlots.DEFAULT_SETTINGS.landscape_zoom_wide)

        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local sched = makeFakeScheduler()
        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            device_id = "dev-alias",
            scheduler = sched,
        })

        -- Alias writes store strictly canonical keys and map rotation enums bidirectionally.
        assert.is_true(rs:setSetting("global", nil, "zoom_start_position", "center"))
        assert.is_true(rs:setSetting("global", nil, "screen_rotation", "portrait_reversed"))
        assert.is_true(rs:setSetting("global", nil, "landscape_zoom_wide", true))
        assert.are.equal("center", rs.cfg.global.zoom_start)
        assert.are.equal("portrait_inverted", rs.cfg.global.rotation_mode)
        assert.is_true(rs.cfg.global.landscape_auto_zoom_wide)
        assert.is_nil(rs.cfg.global.zoom_start_position)
        assert.is_nil(rs.cfg.global.screen_rotation)
        assert.is_nil(rs.cfg.global.landscape_zoom_wide)

        local eff = rs:getEffective(nil)
        assert.are.equal("center", eff.zoom_start)
        assert.are.equal("center", eff.zoom_start_position)
        assert.are.equal("portrait_inverted", eff.rotation_mode)
        assert.are.equal("portrait_reversed", eff.screen_rotation)
        assert.is_true(eff.landscape_auto_zoom_wide)
        assert.is_true(eff.landscape_zoom_wide)

        -- Bidirectional auto <-> follow mapping.
        assert.is_true(rs:setSetting("global", nil, "screen_rotation", "auto"))
        eff = rs:getEffective(nil)
        assert.are.equal("follow", eff.rotation_mode)
        assert.are.equal("auto", eff.screen_rotation)

        -- setBatch updates multiple keys with ONE render_profile_gen bump & ONE scheduleIn.
        local gen_before = rs:getRenderProfileGen()
        local sched_before = sched.schedule_calls
        assert.is_true(rs:setBatch("series", "ser-b", { dual_page_mode = "off", split_wide_pages = true }))
        assert.are.equal(gen_before + 1, rs:getRenderProfileGen())
        assert.are.equal(sched_before + 1, sched.schedule_calls)
        local eff_b = rs:getEffective("ser-b")
        assert.are.equal("off", eff_b.dual_page_mode)
        assert.is_true(eff_b.split_wide_pages)

        -- applyLevelsPreset accepts UI aliases "eink_contrast" and "off" with single batch bump/schedule.
        local gen_p1 = rs:getRenderProfileGen()
        local sched_p1 = sched.schedule_calls
        assert.is_true(rs:applyLevelsPreset("series", "ser-b", "eink_contrast"))
        assert.are.equal(gen_p1 + 1, rs:getRenderProfileGen())
        assert.are.equal(sched_p1 + 1, sched.schedule_calls)
        eff_b = rs:getEffective("ser-b")
        assert.is_true(eff_b.level_enabled)
        assert.are.equal(12, eff_b.level_black)
        assert.are.equal(88, eff_b.level_white)
        assert.are.equal(46, eff_b.level_center)

        local gen_p2 = rs:getRenderProfileGen()
        local sched_p2 = sched.schedule_calls
        assert.is_true(rs:applyLevelsPreset("global", "off"))
        assert.are.equal(gen_p2 + 1, rs:getRenderProfileGen())
        assert.are.equal(sched_p2 + 1, sched.schedule_calls)
        local eff_g = rs:getEffective(nil)
        assert.is_false(eff_g.level_enabled)
        assert.are.equal(0, eff_g.level_black)
        assert.are.equal(100, eff_g.level_white)
        assert.are.equal(50, eff_g.level_center)
    end)
end)

-- ============================================================================
-- 4. NativeEpubBridge (reader/native_epub_bridge.lua)
-- ============================================================================

describe("NativeEpubBridge (reader/native_epub_bridge.lua)", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir()
        Launcher.resetState()
        NativeEpubBridge._resetDefaultForTest()
    end)

    after_each(function()
        NativeEpubBridge._resetDefaultForTest()
        Launcher.resetState()
        removeDirRecursive(tmp_dir)
    end)

    it("classifies text/DRM EPUB strictly and excludes comics, PDF, DIVINA, and image-pack EPUBs", function()
        assert.is_true(NativeEpubBridge.isTextOrDrmEpub({ mediaProfile = "EPUB" }))
        assert.is_true(NativeEpubBridge.isTextOrDrmEpub({ media = { mediaProfile = "EPUB", epubDivinaCompatible = false } }))
        assert.is_true(NativeEpubBridge.isTextOrDrmEpub({ name = "Volume1.epub" }))
        assert.is_true(NativeEpubBridge.isTextOrDrmEpub({ url = "/books/novel.EPUB?dl=1" }))

        -- Comics & fixed-layout image packs must be strictly rejected.
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub({ mediaProfile = "DIVINA", url = "/books/v1.epub" }))
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub({ mediaProfile = "PDF", url = "/books/v1.pdf" }))
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub({ url = "/books/manga.cbz" }))
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub({ url = "/books/manga.cbr" }))
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub({
            media = { mediaProfile = "EPUB", epubDivinaCompatible = true },
        }))
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub({
            mediaProfile = "EPUB",
            is_image_pack = true,
        }))
    end)

    it("maps EPUB progress strictly without xpointer, percent, or page=0 (100% ApiClient-sanitizer safe)", function()
        local function assertStrictPayload(p)
            assert.is_table(p)
            for k in pairs(p) do
                assert.is_true(k == "page" or k == "completed", "unexpected key: " .. tostring(k))
            end
            assert.is_nil(p.xpointer)
            assert.is_nil(p.percent)
            if p.page ~= nil then
                assert.is_true(p.page >= 1)
            end
            local clean, err = ApiClient.sanitizeReadProgressPayload(p)
            assert.is_table(clean, tostring(err))
        end

        -- Zero or negative percent -> nil (never reports page=0).
        assert.is_nil(NativeEpubBridge.mapEpubProgressPayload(0, 0, false))
        assert.is_nil(NativeEpubBridge.mapEpubProgressPayload(-0.2, 200, false))

        -- remote_pages == 0 -> clamps cleanly into 1..99.
        local p_tiny = NativeEpubBridge.mapEpubProgressPayload(0.001, 0, false)
        assertStrictPayload(p_tiny)
        assert.are.equal(1, p_tiny.page)
        assert.is_false(p_tiny.completed)

        local p_mid = NativeEpubBridge.mapEpubProgressPayload(0.45, 0, false)
        assertStrictPayload(p_mid)
        assert.are.equal(45, p_mid.page)
        assert.is_false(p_mid.completed)

        local p_hi = NativeEpubBridge.mapEpubProgressPayload(0.989, 0, false)
        assertStrictPayload(p_hi)
        assert.are.equal(99, p_hi.page)
        assert.is_false(p_hi.completed)

        -- remote_pages > 0 -> clamps cleanly into 1..remote_pages.
        local p_rp = NativeEpubBridge.mapEpubProgressPayload(0.5, 240, false)
        assertStrictPayload(p_rp)
        assert.are.equal(120, p_rp.page)
        assert.is_false(p_rp.completed)

        -- >= 0.99 or explicit is_completed -> completed = true.
        local p_done_no_rp = NativeEpubBridge.mapEpubProgressPayload(0.99, 0, false)
        assertStrictPayload(p_done_no_rp)
        assert.is_true(p_done_no_rp.completed)
        assert.is_nil(p_done_no_rp.page)

        local p_done_rp = NativeEpubBridge.mapEpubProgressPayload(0.995, 240, false)
        assertStrictPayload(p_done_rp)
        assert.is_true(p_done_rp.completed)
        assert.are.equal(240, p_done_rp.page)

        local p_done_force = NativeEpubBridge.mapEpubProgressPayload(0.0, 0, true)
        assertStrictPayload(p_done_force)
        assert.is_true(p_done_force.completed)
        assert.is_nil(p_done_force.page)
    end)

    it("refuses download when free disk space < 32 MiB and uses deterministic epub_temp/<id>.epub path", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
        local download_calls = 0
        local mock_client = {
            downloadEpub = function(_self, _id, _sink, _opts, cb)
                download_calls = download_calls + 1
                cb(true, {})
            end,
        }

        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            api_client = mock_client,
            free_bytes_fn = function()
                return NativeEpubBridge.EPUB_CACHE_MIN_FREE_MARGIN_BYTES - 1
            end,
        })

        local got_ok, got_err
        bridge:openEpub({ id = "epub-lowdisk", mediaProfile = "EPUB" }, {}, function(ok, err)
            got_ok, got_err = ok, err
        end)

        assert.is_false(got_ok)
        assert.are.equal("insufficient_disk_space", got_err)
        assert.are.equal(0, download_calls)
    end)

    it("skips ReaderUI class registerPostInitCallback, attaches index-2 EventListener onReaderReady, and handles EndOfBook", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local expected_path_1 = Storage.getEpubCachePath("vol-1", storage_opts)
        local expected_path_2 = Storage.getEpubCachePath("vol-2", storage_opts)
        assert.is_not_nil(expected_path_1:find("/mangaalpha/cache/epub_temp/vol-1.epub", 1, true))

        local downloaded = {}
        local patched = {}
        local mock_client = {
            downloadEpub = function(_self, book_id, sink_path, _opts, cb)
                downloaded[#downloaded + 1] = { book_id = book_id, sink_path = sink_path }
                Storage.atomicWriteFile(sink_path, "PK\3\4EPUBDATA", { ffi_util = false })
                cb(true, { sink_path = sink_path, bytes_written = 12 })
            end,
            patchReadProgress = function(_self, book_id, payload, cb)
                patched[#patched + 1] = { book_id = book_id, payload = payload }
                if cb then cb(true, {}) end
            end,
        }

        -- Simulate real KOReader ReaderUI class where postInitCallback is nil until instance init().
        local shown_paths = {}
        local post_init_called = 0
        local ReaderUIClass = {}
        ReaderUIClass.__index = ReaderUIClass
        ReaderUIClass.postInitCallback = nil
        function ReaderUIClass:registerPostInitCallback(cb)
            post_init_called = post_init_called + 1
            table.insert(self.postInitCallback, cb) -- crashes on class table just like real KOReader!
        end
        function ReaderUIClass:showReader(path)
            shown_paths[#shown_paths + 1] = path
        end

        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            api_client = mock_client,
            reader_ui = ReaderUIClass,
            free_bytes_fn = function()
                return NativeEpubBridge.EPUB_CACHE_MIN_FREE_MARGIN_BYTES * 4
            end,
        })

        local vol1 = { id = "vol-1", mediaProfile = "EPUB", media = { pagesCount = 180 } }
        local vol2 = { id = "vol-2", mediaProfile = "EPUB", media = { pagesCount = 200 } }

        local open_ok
        bridge:openEpub(vol1, { books = { vol1, vol2 }, index = 1 }, function(ok)
            open_ok = ok
        end)

        assert.is_true(open_ok)
        assert.are.equal(0, post_init_called)
        assert.are.equal(1, #downloaded)
        assert.are.equal(expected_path_1, downloaded[1].sink_path)
        assert.are.equal(expected_path_1, shown_paths[1])
        assert.is_true(Launcher.state.return_to_bookshelf)

        -- Simulate KOReader ReaderUI instance broadcasting onReaderReady (call twice to verify dedup).
        local fake_rui = {
            { name = "ReaderView" },
            { name = "DefaultEndOfBook" },
            document = { file = expected_path_1, info = { has_pages = false } },
        }
        local plugin = { ui = fake_rui }
        assert.is_nil(bridge:onReaderReady(plugin))
        assert.is_nil(bridge:onReaderReady(plugin))

        -- EventListener MUST be inserted strictly at index 2 (ahead of DefaultEndOfBook at index 3), once only.
        assert.are.equal(3, #fake_rui)
        assert.are.equal("mangaalpha_epub_end_of_book", fake_rui[2].name)
        assert.are.equal("DefaultEndOfBook", fake_rui[3].name)
        assert.is_function(fake_rui[2].handleEvent)
        assert.is_function(fake_rui[2].onEndOfBook)

        -- Dispatch real KOReader-shaped Event:new("EndOfBook") via handleEvent (plus unrelated event no-op).
        assert.is_nil(fake_rui[2]:handleEvent({ name = "Unrelated", handler = "onUnrelated", args = {} }))
        local handled = fake_rui[2]:handleEvent({ name = "EndOfBook", handler = "onEndOfBook", args = {} })
        assert.is_true(handled)
        assert.are.equal(1, #patched)
        assert.are.equal("vol-1", patched[1].book_id)
        assert.is_true(patched[1].payload.completed)
        assert.are.equal(180, patched[1].payload.page)
        assert.are.equal(2, #shown_paths)
        assert.are.equal(expected_path_2, shown_paths[2])
        assert.are.equal("vol-2", bridge:getActiveSession().book_id)

        -- Also verify genuine KOReader ui/widget/eventlistener class path when available.
        local saved_el_loaded = package.loaded["ui/widget/eventlistener"]
        local saved_el_preload = package.preload["ui/widget/eventlistener"]
        local EventListenerMock = {}
        EventListenerMock.__index = EventListenerMock
        function EventListenerMock:new(o)
            return setmetatable(o or {}, self)
        end
        function EventListenerMock:handleEvent(ev)
            local h = self[ev.handler]
            if h then
                return h(self, unpack(ev.args or {}))
            end
        end
        package.loaded["ui/widget/eventlistener"] = EventListenerMock

        local fake_rui_2 = {
            { name = "ReaderView" },
            { name = "DefaultEndOfBook" },
            document = { file = expected_path_2, info = { has_pages = false } },
        }
        assert.is_nil(bridge:onReaderReady({ ui = fake_rui_2 }))
        package.loaded["ui/widget/eventlistener"] = saved_el_loaded
        package.preload["ui/widget/eventlistener"] = saved_el_preload

        assert.are.equal(EventListenerMock, getmetatable(fake_rui_2[2]))
        assert.is_nil(fake_rui_2[2]:handleEvent({ name = "EndOfBook", handler = "onEndOfBook", args = {} }))
        assert.are.equal(2, #patched)
        assert.are.equal("vol-2", patched[2].book_id)
        assert.is_true(patched[2].payload.completed)
        assert.are.equal(200, patched[2].payload.page)
    end)

    it("debounces 10s reflowable progress, never swallows observation hooks, and guards onCloseDocument re-entrancy", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local sched = makeFakeScheduler()
        local epub_path = Storage.getEpubCachePath("epub-guard", storage_opts)
        Storage.ensureZones(storage_opts)
        Storage.atomicWriteFile(epub_path, "PK\3\4CACHED", { ffi_util = false })

        local patch_calls = {}
        local bridge
        local plugin = {
            ui = {
                { name = "ReaderView" },
                document = {
                    file = epub_path,
                    info = { has_pages = false },
                },
            },
        }

        local reentrant_suspend_result = "not_called"
        local reentrant_resume_result = "not_called"
        local mock_client = {
            patchReadProgress = function(_self, book_id, payload, cb)
                patch_calls[#patch_calls + 1] = { book_id = book_id, payload = payload }
                -- Simulate Android Wi-Fi prompt firing onSuspend & onResume synchronously during close flush!
                if #patch_calls == 3 then
                    reentrant_suspend_result = bridge:onSuspend(plugin)
                    reentrant_resume_result = bridge:onResume(plugin)
                end
                if cb then cb(true, {}) end
            end,
        }

        local fake_reader_ui = {
            showReader = function() end,
        }

        bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            api_client = mock_client,
            reader_ui = fake_reader_ui,
            scheduler = sched,
            now_fn = function() return 1700000100 end,
        })

        -- Cached file exists -> skips download and opens immediately.
        local opened = false
        bridge:openEpub({ id = "epub-guard", mediaProfile = "EPUB" }, {}, function(ok)
            opened = ok
        end)
        assert.is_true(opened)

        -- Real KOReader onReadSettings hook loads percent_finished and returns nil (never swallows!).
        assert.is_nil(bridge:onReadSettings(plugin, {
            readSetting = function(_self, key)
                if key == "percent_finished" then return 0.15 end
                return nil
            end,
        }))
        assert.are.equal(0.15, bridge:getActiveSession().last_percent)
        assert.is_nil(bridge:onReaderReady(plugin))

        -- Fixed-page document (has_pages == true) must be ignored and return nil.
        local fixed_plugin = {
            ui = { document = { file = epub_path, info = { has_pages = true } } },
        }
        assert.is_nil(bridge:onPosUpdate(fixed_plugin, 100, 0.30))
        assert.are.equal(0, sched:pendingCount())

        -- Unrelated local file must be ignored and return nil.
        local other_plugin = {
            ui = { document = { file = "/mnt/us/other_local.epub", info = { has_pages = false } } },
        }
        assert.is_nil(bridge:onPosUpdate(other_plugin, 100, 0.30))
        assert.are.equal(0, sched:pendingCount())

        -- Reflowable EPUB updates coalesce over READER_PROGRESS_DEBOUNCE_SEC (10s) and return nil.
        assert.is_nil(bridge:onPosUpdate(plugin, 100, 0.20))
        assert.are.equal(1, sched:pendingCount())
        sched:advance(5)
        assert.are.equal(0, #patch_calls)
        assert.is_nil(bridge:onPosUpdate(plugin, 200, 0.42))
        sched:advance(9.5)
        assert.are.equal(0, #patch_calls)
        sched:advance(1.0)
        assert.are.equal(1, #patch_calls)
        assert.are.equal(42, patch_calls[1].payload.page)
        assert.is_false(patch_calls[1].payload.completed)

        -- Normal suspend (not closing) flushes latest progress immediately, returns nil, keeps outbox on failure.
        assert.is_nil(bridge:onPosUpdate(plugin, 300, 0.61))
        assert.are.equal(1, sched:pendingCount())
        local orig_patch = mock_client.patchReadProgress
        mock_client.patchReadProgress = function(_self, book_id, payload, cb)
            patch_calls[#patch_calls + 1] = { book_id = book_id, payload = payload }
            if cb then cb(false, "offline") end
        end
        assert.is_nil(bridge:onSuspend(plugin))
        assert.are.equal(0, sched:pendingCount())
        assert.are.equal(2, #patch_calls)
        assert.are.equal(61, patch_calls[2].payload.page)
        local outbox = Storage.loadProgressOutbox(storage_opts)
        assert.is_table(outbox["epub-guard"])
        assert.are.equal(61, outbox["epub-guard"].page)
        mock_client.patchReadProgress = orig_patch

        -- Update progress again (not yet flushed), then close document.
        assert.is_nil(bridge:onPosUpdate(plugin, 350, 0.77))
        assert.are.equal(1, sched:pendingCount())

        -- Reset launcher flag to confirm onCloseDocument keeps return_to_bookshelf armed.
        Launcher.setReturnToBookshelf(false)
        assert.is_nil(bridge:onCloseDocument(plugin))

        -- Closing guard MUST cancel debounce timer, flush final progress exactly once,
        -- short-circuit re-entrant onSuspend/onResume without extra PATCH, keep return_to_bookshelf=true, clear session.
        assert.are.equal(0, sched:pendingCount())
        assert.are.equal(3, #patch_calls)
        assert.are.equal(77, patch_calls[3].payload.page)
        assert.is_nil(reentrant_suspend_result)
        assert.is_nil(reentrant_resume_result)
        assert.is_nil(bridge:getActiveSession())
        assert.is_true(Launcher.consumeReturnToBookshelf())
    end)

    it("creates a dedicated ApiClient when FileManager closes its pool and closes it only after final close PATCH", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local sched = makeFakeScheduler()
        assert.is_true(Storage.saveAuth({
            server_url = "https://epub.example.com",
            api_key = "fk115_epub_key",
            insecure_tls = true,
        }, storage_opts))

        local epub_path = Storage.getEpubCachePath("epub-pool", storage_opts)
        Storage.ensureZones(storage_opts)
        Storage.atomicWriteFile(epub_path, "PK\3\4EPUB", { ffi_util = false })

        -- FileManager's ApiClient (owns its own pool) will be closed on ReaderUI transition.
        local fm_client = ApiClient.new({
            server_url = "https://epub.example.com",
            api_key = "fk115_epub_key",
            device_id = "kobo-epub-dev",
        })

        local dedicated_created = {}
        local pending_patch_cb = nil
        local dedicated_closed = 0
        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            reader_ui = { showReader = function() end },
            scheduler = sched,
            api_client_factory = function(opts)
                local inst = {
                    opts = opts,
                    patches = {},
                    patchReadProgress = function(self_c, book_id, payload, cb)
                        self_c.patches[#self_c.patches + 1] = { book_id = book_id, payload = payload }
                        pending_patch_cb = cb
                    end,
                    close = function(self_c)
                        self_c._closed = true
                        dedicated_closed = dedicated_closed + 1
                    end,
                }
                dedicated_created[#dedicated_created + 1] = inst
                return inst
            end,
        })

        assert.is_true(bridge:openEpub({ id = "epub-pool", mediaProfile = "EPUB" }, {
            api_client = fm_client,
        }))

        -- Simulate FileManager:onCloseWidget() closing fm_client & its pool!
        fm_client:close()
        assert.is_true(fm_client.pool._closed)

        local plugin = {
            ui = { document = { file = epub_path, info = { has_pages = false } } },
        }
        bridge:onPosUpdate(plugin, 100, 0.55)
        sched:advance(10)

        -- Bridge MUST have provisioned a dedicated ApiClient from Storage.loadConfig!
        assert.are.equal(1, #dedicated_created)
        assert.are.equal("https://epub.example.com", dedicated_created[1].opts.server_url)
        assert.are.equal("fk115_epub_key", dedicated_created[1].opts.api_key)
        assert.is_true(dedicated_created[1].opts.insecure_tls)
        assert.are.equal(1, #dedicated_created[1].patches)
        assert.are.equal(55, dedicated_created[1].patches[1].payload.page)
        pending_patch_cb(true)
        assert.are.equal(0, dedicated_closed)

        -- Closing document flushes final progress; dedicated client MUST stay open until PATCH callback returns.
        bridge:onPosUpdate(plugin, 200, 0.80)
        bridge:onCloseDocument(plugin)
        assert.are.equal(2, #dedicated_created[1].patches)
        assert.are.equal(80, dedicated_created[1].patches[2].payload.page)
        assert.are.equal(0, dedicated_closed)

        pending_patch_cb(true)
        assert.are.equal(1, dedicated_closed)
    end)

    it("uses CAS when clearing outbox so an in-flight PATCH response never deletes newer local progress", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local sched = makeFakeScheduler()
        local epub_path = Storage.getEpubCachePath("epub-cas", storage_opts)
        Storage.ensureZones(storage_opts)
        Storage.atomicWriteFile(epub_path, "PK\3\4EPUB", { ffi_util = false })

        local now = 1700001000
        local patch_cbs = {}
        local mock_client = {
            patchReadProgress = function(_self, _book_id, _payload, cb)
                patch_cbs[#patch_cbs + 1] = cb
            end,
        }

        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            api_client = mock_client,
            reader_ui = { showReader = function() end },
            scheduler = sched,
            now_fn = function() return now end,
        })

        assert.is_true(bridge:openEpub({ id = "epub-cas", mediaProfile = "EPUB" }, {}))
        local plugin = {
            ui = { document = { file = epub_path, info = { has_pages = false } } },
        }

        -- Flush #1 at page 30 (ts=1700001000) stays in-flight.
        bridge:onPosUpdate(plugin, 100, 0.30)
        sched:advance(10)
        assert.are.equal(1, #patch_cbs)

        -- Before Flush #1 finishes, user advances to page 65 (ts=1700001015).
        now = 1700001015
        bridge:onPosUpdate(plugin, 200, 0.65)
        sched:advance(10)
        assert.are.equal(2, #patch_cbs)

        -- Stale Flush #1 succeeds first: CAS MUST keep page 65 in disk outbox!
        patch_cbs[1](true)
        local after_stale = Storage.loadProgressOutbox(storage_opts)
        assert.is_table(after_stale["epub-cas"])
        assert.are.equal(65, after_stale["epub-cas"].page)

        -- Fresh Flush #2 succeeds: matching CAS removes entry cleanly.
        patch_cbs[2](true)
        local after_fresh = Storage.loadProgressOutbox(storage_opts)
        assert.is_nil(after_fresh["epub-cas"])
    end)

    it("syncs active screensaver cover on openOnlineEpub handoff and onReaderReady", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local epub1 = Storage.getEpubCachePath("epub-cov-1", storage_opts)
        local epub2 = Storage.getEpubCachePath("epub-cov-2", storage_opts)
        Storage.ensureZones(storage_opts)
        Storage.atomicWriteFile(epub1, "PK\3\4EPUB1", { ffi_util = false })
        Storage.atomicWriteFile(epub2, "PK\3\4EPUB2", { ffi_util = false })

        local cover_updates = {}
        local mock_plugin = {
            updateActiveScreensaverCover = function(_self, payload)
                cover_updates[#cover_updates + 1] = payload
            end,
        }

        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            reader_ui = { showReader = function() end },
        })

        -- 1. Passing ctx.plugin triggers cover update immediately during openOnlineEpub handoff.
        assert.is_true(bridge:openOnlineEpub(
            { id = "epub-cov-1", seriesId = "ser-epub-1", mediaProfile = "EPUB" },
            { plugin = mock_plugin }
        ))
        assert.are.equal(1, #cover_updates)
        assert.are.equal("epub-cov-1", cover_updates[1].book_id)
        assert.are.equal("ser-epub-1", cover_updates[1].series_id)

        -- 2. When openEpub did not have plugin, ReaderUI's onReaderReady(plugin) syncs the cover.
        assert.is_true(bridge:openEpub({ id = "epub-cov-2", seriesId = "ser-epub-2", mediaProfile = "EPUB" }, {}))
        assert.are.equal(1, #cover_updates)
        local rui_plugin = {
            ui = { document = { file = epub2, info = { has_pages = false } } },
            updateActiveScreensaverCover = function(_self, payload)
                cover_updates[#cover_updates + 1] = payload
            end,
        }
        assert.is_nil(bridge:onReaderReady(rui_plugin))
        assert.are.equal(2, #cover_updates)
        assert.are.equal("epub-cov-2", cover_updates[2].book_id)
        assert.are.equal("ser-epub-2", cover_updates[2].series_id)
    end)

    it("does not swallow native EndOfBook dialog when next_book is a comic without on_open_next_comic", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local epub_path = Storage.getEpubCachePath("epub-last", storage_opts)
        Storage.ensureZones(storage_opts)
        Storage.atomicWriteFile(epub_path, "PK\3\4EPUB_LAST", { ffi_util = false })

        local epub_book = { id = "epub-last", mediaProfile = "EPUB", media = { pagesCount = 100 } }
        local next_comic = { id = "comic-next", mediaProfile = "DIVINA", url = "/books/v2.cbz" }
        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            reader_ui = { showReader = function() end },
        })

        -- 1. Without on_open_next_comic, EndOfBook MUST return nil (not swallow KOReader's native dialog).
        assert.is_true(bridge:openEpub(epub_book, { books = { epub_book, next_comic }, index = 1 }))
        local plugin = { ui = { document = { file = epub_path, info = { has_pages = false } } } }
        assert.is_nil(bridge:onEndOfBook(plugin))

        -- 2. With on_open_next_comic callback, EndOfBook takes over continuation and returns true.
        local opened_comic = nil
        assert.is_true(bridge:openEpub(epub_book, {
            books = { epub_book, next_comic },
            index = 1,
            on_open_next_comic = function(bk)
                opened_comic = bk.id
            end,
        }))
        assert.is_true(bridge:onEndOfBook(plugin))
        assert.are.equal("comic-next", opened_comic)
    end)

    it("hands off lazily-probed reflowable EPUBs (optimistic epubDivinaCompatible=true) on HTTP 422", function()
        local StreamReader = require("reader.stream_reader")
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local epub_path = Storage.getEpubCachePath("epub-lazy-422", storage_opts)
        Storage.ensureZones(storage_opts)
        Storage.atomicWriteFile(epub_path, "PK\3\4EPUB_LAZY", { ffi_util = false })

        -- Server Zero-Implicit-Archive-Opening scans fresh .epub with optimistic DIVINA flags.
        local fresh_epub = {
            id = "epub-lazy-422",
            name = "02_koplugin_multilang.epub",
            media = {
                mediaType = "application/epub+zip",
                mediaProfile = "DIVINA",
                epubDivinaCompatible = true,
                pagesCount = 0,
            },
        }
        assert.is_false(NativeEpubBridge.isTextOrDrmEpub(fresh_epub))
        assert.is_true(NativeEpubBridge.isEpubFileCandidate(fresh_epub))

        local handed_off_path = nil
        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            reader_ui = {
                showReader = function(_self, path)
                    handed_off_path = path
                end,
            },
        })

        local handed_off_book = nil
        local reader = StreamReader.new({
            book = fresh_epub,
            page_source = {
                getManifest = function(_self, _bid, cb)
                    cb(false, "HTTP 422", { status = 422, error = "reflowable epub" })
                end,
            },
            storage = Storage,
            storage_opts = storage_opts,
            on_epub_handoff = function(bk, hctx)
                handed_off_book = bk
                hctx = hctx or {}
                hctx.force_epub_handoff = true
                bridge:openEpub(bk, hctx)
            end,
        })
        reader:loadManifest()
        assert.is_true(reader._closed == true)
        assert.are.equal("epub-lazy-422", handed_off_book and handed_off_book.id)
        assert.are.equal(epub_path, handed_off_path)
    end)
end)
