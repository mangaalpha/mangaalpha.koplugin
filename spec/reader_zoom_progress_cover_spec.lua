--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Offline unit & integration tests for `reader/stream_reader.lua`,
`reader/reader_remote_and_zoom.lua`, and `reader/reader_progress_and_covers.lua`:
- Quadrant zoom proportional upscaling, cached scaled buffer release, and
  split/strip/cropped/rotated `/raw` coordinate mapping.
- Atomic progress outbox CAS guard (`expected_client_ts` + `expected_page`).
- 1-shot rare-format (AVIF/HEIC/JXL) JPEG transcode fallback.
- Non-polluting lockscreen screensaver cover sync across volume switches.
- Foreground Wi-Fi keepalive, pure-LAN `runWhenConnected` auto-reconnect,
  `onSuspend` timer/MTK cancellation, and dual/tall lazy dimension probing.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local Storage = require("storage")
local QuadrantZoom = require("reader.quadrant_zoom")
local StreamReader = require("reader.stream_reader")
local Mocks = require("spec.helpers.reader_stream_mocks")

local makeTempDir = Mocks.makeTempDir
local removeDirRecursive = Mocks.removeDirRecursive
local makeMockBlitbuffer = Mocks.makeMockBlitbuffer
local makeFakeUIManager = Mocks.makeFakeUIManager
local makeMockDevice = Mocks.makeMockDevice
local makeMockReaderSettings = Mocks.makeMockReaderSettings
local makeMockPageSource = Mocks.makeMockPageSource
local makeMockImagePipeline = Mocks.makeMockImagePipeline
local makeMockApiClient = Mocks.makeMockApiClient

-- ============================================================================
-- MangaReader Zoom Upscaling, CAS Outbox, Transcode Fallback, Cover & Wi-Fi
-- ============================================================================

describe("MangaReader zoom upscaling, CAS progress, format fallback, lockscreen cover & Wi-Fi", function()
    it("upscales quadrant zoom viewports proportionally to fill screen and frees cached scaled buffers on every switch/exit", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl" })
        local scaled_allocs = {}
        local pipe = makeMockImagePipeline()

        -- Give mock decoded Blitbuffers real viewport() and scale() tracking.
        local orig_decode = pipe.decodeAndTransform
        function pipe.decodeAndTransform(bytes, dec_opts)
            local bb, meta, err = orig_decode(bytes, dec_opts)
            local function attachZoomMethods(buf)
                function buf:viewport(vx, vy, vw, vh)
                    local vp = makeMockBlitbuffer(vw, vh, "vp_" .. vx .. "_" .. vy)
                    vp.allocated = 0
                    attachZoomMethods(vp)
                    return vp
                end
                function buf:scale(nw, nh)
                    local sc = makeMockBlitbuffer(nw, nh, "scaled_" .. nw .. "x" .. nh)
                    scaled_allocs[#scaled_allocs + 1] = sc
                    return sc
                end
            end
            attachZoomMethods(bb)
            return bb, meta, err
        end
        function pipe.decodeRegionCrop(_bytes, region)
            local hd = makeMockBlitbuffer(900, 1200, "hd_crop")
            function hd:scale(nw, nh)
                local sc = makeMockBlitbuffer(nw, nh, "scaled_hd_" .. nw .. "x" .. nh)
                scaled_allocs[#scaled_allocs + 1] = sc
                return sc
            end
            return hd, { region = region, orig_w = 1800, orig_h = 2400 }, nil
        end

        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 2,
                pages = {
                    { number = 1, width = 1404, height = 1872 },
                    { number = 2, width = 1404, height = 1872 },
                },
            },
        })

        local qz = QuadrantZoom.new({ image_pipeline = pipe })
        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1" },
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = qz,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            device = makeMockDevice(false),
        })

        reader:open()
        assert.is_true(reader:enterQuadrantZoom(1))
        -- RTL manga order passes rtl = true -> quadrant 1 is top_right (x > 0)
        local r1 = qz:getCurrentRect()
        assert.is_true(r1.x > 0)
        local raw_vp = qz:getCurrentBlitbuffer()
        local raw_vp_w, raw_vp_h = raw_vp:getWidth(), raw_vp:getHeight()
        assert.is_true(raw_vp_w < 1404 and raw_vp_h < 1872)

        -- Paint quadrant 1: drawn image MUST be proportionally upscaled strictly larger than 1:1 viewport!
        local screen_bb1 = makeMockBlitbuffer(1404, 1872, "screen1")
        reader:paintTo(screen_bb1, 0, 0)
        assert.are.equal(1, #screen_bb1.blits)
        assert.is_true(screen_bb1.blits[1].w > raw_vp_w)
        assert.is_true(screen_bb1.blits[1].h > raw_vp_h)
        assert.are.equal(1404, screen_bb1.blits[1].w)
        assert.is_true(screen_bb1.blits[1].h >= 1870)
        assert.is_true(reader._last_paint_layout.scaled)
        assert.are.equal(1, #scaled_allocs)
        local sc1 = scaled_allocs[1]
        assert.are.equal(0, sc1.free_count)

        -- Second repaint on SAME quadrant reuses cached _zoom_scaled_bb (zero redundant scale)
        local screen_bb1b = makeMockBlitbuffer(1404, 1872, "screen1b")
        reader:paintTo(screen_bb1b, 0, 0)
        assert.are.equal(1, #scaled_allocs)
        assert.are.equal(0, sc1.free_count)

        -- Switching quadrant 1 -> 2 MUST explicitly free sc1!
        reader:nextSlot()
        assert.are.equal(1, sc1.free_count)
        local screen_bb2 = makeMockBlitbuffer(1404, 1872, "screen2")
        reader:paintTo(screen_bb2, 0, 0)
        assert.are.equal(2, #scaled_allocs)
        local sc2 = scaled_allocs[2]
        assert.are.equal(1404, screen_bb2.blits[1].w)

        -- Switching back 2 -> 1 MUST explicitly free sc2!
        reader:prevSlot()
        assert.are.equal(1, sc2.free_count)
        reader:paintTo(makeMockBlitbuffer(1404, 1872, "screen3"), 0, 0)
        assert.are.equal(3, #scaled_allocs)
        local sc3 = scaled_allocs[3]

        -- Upgrading to /raw MUST free sc3; painting smaller HD crop still fills screen!
        local upgraded = false
        reader:upgradeZoomToRaw(function(ok)
            upgraded = ok
        end)
        assert.is_true(upgraded)
        assert.are.equal(1, sc3.free_count)
        local screen_hd = makeMockBlitbuffer(1404, 1872, "screen_hd")
        reader:paintTo(screen_hd, 0, 0)
        assert.are.equal(4, #scaled_allocs)
        local sc_hd = scaled_allocs[4]
        assert.is_true(screen_hd.blits[1].w > 900 and screen_hd.blits[1].h > 1200)

        -- Exiting quadrant zoom MUST explicitly free sc_hd and clear cache
        reader:exitQuadrantZoom()
        assert.are.equal(1, sc_hd.free_count)
        assert.is_nil(reader._zoom_scaled_bb)

        -- Re-enter zoom, paint, then tear down widget -> 100% freed!
        assert.is_true(reader:enterQuadrantZoom(1))
        reader:paintTo(makeMockBlitbuffer(1404, 1872, "screen_teardown"), 0, 0)
        assert.are.equal(5, #scaled_allocs)
        local sc5 = scaled_allocs[5]
        reader:onCloseWidget()
        assert.are.equal(1, sc5.free_count)
        for i = 1, #scaled_allocs do
            assert.are.equal(1, scaled_allocs[i].free_count)
        end
    end)

    it("passes expected_client_ts and expected_page CAS options to Storage.removeProgressOutbox on async PATCH", function()
        local tmp_dir = makeTempDir("ma_progress_cas")
        local ok_test, err_test = pcall(function()
            local s_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
            Storage.ensureZones(s_opts)

            local ts_counter = 1000
            local remove_calls = {}
            local spy_storage = {}
            function spy_storage.enqueueProgress(entry, opts)
                ts_counter = ts_counter + 10
                local merged_opts = {}
                for k, v in pairs(opts or {}) do
                    merged_opts[k] = v
                end
                merged_opts.now_fn = function()
                    return ts_counter
                end
                return Storage.enqueueProgress(entry, merged_opts)
            end
            function spy_storage.removeProgressOutbox(book_id, opts)
                remove_calls[#remove_calls + 1] = { book_id = book_id, opts = opts }
                return Storage.removeProgressOutbox(book_id, opts)
            end

            -- Deferred API client: holds callbacks so page 2 resolves AFTER page 3 is flushed.
            local pending_cbs = {}
            local deferred_api = {}
            function deferred_api:patchReadProgress(book_id, payload, cb)
                pending_cbs[#pending_cbs + 1] = { book_id = book_id, payload = payload, cb = cb }
            end

            local ui = makeFakeUIManager()
            local src = makeMockPageSource({
                b1 = {
                    book_id = "b1",
                    total_pages = 5,
                    pages = {
                        { number = 1, width = 1000, height = 1400 },
                        { number = 2, width = 1000, height = 1400 },
                        { number = 3, width = 1000, height = 1400 },
                        { number = 4, width = 1000, height = 1400 },
                        { number = 5, width = 1000, height = 1400 },
                    },
                },
            })
            local reader = StreamReader.new({
                book = { id = "b1", title = "Vol 1" },
                page_source = src,
                image_pipeline = makeMockImagePipeline(),
                reader_settings = makeMockReaderSettings(),
                storage = spy_storage,
                storage_opts = s_opts,
                api_client = deferred_api,
                ui_manager = ui,
                screen = { w = 1000, h = 1400, dpi = 300 },
            })

            reader:open()
            reader:nextSlot() -- page 2
            reader:flushProgressNow() -- enqueues ts=1010, page=2
            reader:nextSlot() -- page 3
            reader:flushProgressNow() -- enqueues ts=1020, page=3

            assert.are.equal(2, #pending_cbs)
            -- Resolve slow page 2 callback first, then page 3 callback
            pending_cbs[1].cb(true)
            pending_cbs[2].cb(true)

            assert.are.equal(2, #remove_calls)
            assert.are.equal("b1", remove_calls[1].book_id)
            assert.are.equal(1010, remove_calls[1].opts.expected_client_ts)
            assert.are.equal(2, remove_calls[1].opts.expected_page)
            assert.are.equal(tmp_dir, remove_calls[1].opts.data_dir)

            assert.are.equal(1020, remove_calls[2].opts.expected_client_ts)
            assert.are.equal(3, remove_calls[2].opts.expected_page)

            -- Must NEVER mutate reader.storage_opts in place
            assert.is_nil(s_opts.expected_client_ts)
            assert.is_nil(s_opts.expected_page)

            reader:onCloseWidget()
        end)
        removeDirRecursive(tmp_dir)
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("falls back ONCE from bypass_low_bw=true to server JPEG transcode on unsupported AVIF/HEIC/JXL", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()

        -- Page 1 returns AVIF when bypass_low_bw=true, and valid JPEG when bypass_low_bw=false.
        -- Page 2 returns unsupported AVIF on BOTH attempts to verify strict 1-retry cap (no infinite loop!).
        local src = makeMockPageSource({
            b_rare = {
                book_id = "b_rare",
                total_pages = 2,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 1000, height = 1400 },
                },
            },
        }, function(_bid, slot_item, render_profile)
            if slot_item.page == 1 and render_profile and render_profile.bypass_low_bw == false then
                return "\255\216\255\224TRANSCODED_JPEG_P1", { status = 200, bypass_low_bw = false }
            end
            return "\0\0\0\24ftypavifRAW_UNSUPPORTED", { status = 200, bypass_low_bw = true }
        end)

        local pipe = makeMockImagePipeline()
        local orig_decode = pipe.decodeAndTransform
        function pipe.decodeAndTransform(bytes, dec_opts)
            if bytes:find("ftypavif", 1, true) then
                return nil, nil, "unsupported or unknown image format"
            end
            return orig_decode(bytes, dec_opts)
        end

        local reader = StreamReader.new({
            book = { id = "b_rare", title = "RareFmt" },
            page_source = src,
            image_pipeline = pipe,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
        })

        reader:open()
        -- Page 1: first fetched with bypass_low_bw=true -> failed unsupported -> retried ONCE with false -> ready!
        assert.is_true(reader:isCurrentSlotReady())
        assert.are.equal("ready", reader._slot_load_state)
        assert.is_true(reader._transcode_fallback_pages["b_rare:1"])
        local p1_calls = {}
        for i = 1, #src.fetch_calls do
            if src.fetch_calls[i].slot_item.page == 1 then
                p1_calls[#p1_calls + 1] = src.fetch_calls[i].render_profile.bypass_low_bw
            end
        end
        assert.are.same({ true, false }, p1_calls)

        -- Page 2: even when server still returns unsupported payload on fallback, stops after 1 fallback!
        reader:nextSlot()
        assert.is_false(reader:isCurrentSlotReady())
        assert.are.equal("error", reader._slot_load_state)
        assert.is_true(reader._transcode_fallback_pages["b_rare:2"])
        local p2_calls = {}
        for i = 1, #src.fetch_calls do
            if src.fetch_calls[i].slot_item.page == 2 and src.fetch_calls[i].render_profile.lane == "interactive" then
                p2_calls[#p2_calls + 1] = src.fetch_calls[i].render_profile.bypass_low_bw
            end
        end
        -- Either prefetched with true (then 1 interactive false) or interactive true + interactive false; <= 1 false!
        local false_count = 0
        for i = 1, #p2_calls do
            if p2_calls[i] == false then
                false_count = false_count + 1
            end
        end
        assert.are.equal(1, false_count)

        reader:onCloseWidget()
    end)

    it("syncs screensaver cover on init, switchVolume, and page-1 bytes fallback without stale disk short-circuit", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local cover_calls = {}
        local active_cover_path = nil
        local return_saved_for = {}
        local mock_plugin = {
            updateActiveScreensaverCover = function(_self, payload)
                cover_calls[#cover_calls + 1] = payload
                if return_saved_for[payload.book_id] and payload.bytes == nil then
                    if type(payload.on_done) == "function" then
                        payload.on_done(return_saved_for[payload.book_id])
                    end
                    return return_saved_for[payload.book_id], ".jpg"
                end
                return nil
            end,
        }
        local spy_storage = {}
        for k, v in pairs(Storage) do
            spy_storage[k] = v
        end
        spy_storage.findActiveScreensaverCover = function()
            return active_cover_path
        end

        local books = {
            { id = "bk1", title = "V1", seriesId = "ser1" },
            { id = "bk2", title = "V2", seriesId = "ser1" },
            { id = "bk3", title = "V3", seriesId = "ser1" },
        }
        local src = makeMockPageSource({
            bk1 = { book_id = "bk1", total_pages = 1, pages = { { number = 1, width = 800, height = 1200 } } },
            bk2 = { book_id = "bk2", total_pages = 1, pages = { { number = 1, width = 800, height = 1200 } } },
            bk3 = { book_id = "bk3", total_pages = 1, pages = { { number = 1, width = 800, height = 1200 } } },
        })
        local reader = StreamReader.new({
            book = books[1],
            books = books,
            book_index = 1,
            series = { id = "ser1", title = "Ser1" },
            plugin = mock_plugin,
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            storage = spy_storage,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
        })
        assert.is_true(StreamReader.MangaReader.covers_fullscreen)
        assert.is_true(reader.covers_fullscreen)

        -- init() called updateActiveScreensaverCover for bk1 (thumbnail pending/nil -> not yet synced).
        assert.are.equal(1, #cover_calls)
        assert.are.equal("bk1", cover_calls[1].book_id)
        assert.is_nil(cover_calls[1].bytes)

        -- open() decodes page 1 -> sends bk1 page-1 bytes and marks _screensaver_synced_book_id = "bk1".
        reader:open()
        assert.are.equal(2, #cover_calls)
        assert.are.equal("bk1", cover_calls[2].book_id)
        assert.is_string(cover_calls[2].bytes)
        assert.are.equal("bk1", reader._screensaver_synced_book_id)

        -- Same volume page-1 fallback is skipped once already synced.
        assert.is_false(reader:_syncScreensaverCover({ bytes = "DUP_P1" }))
        assert.are.equal(2, #cover_calls)

        -- switchVolume to bk2 while bk1's old cover still sits on disk: MUST clear synced id & overwrite via bk2 page 1!
        active_cover_path = "/tmp/old_bk1_cover.jpg"
        reader:switchVolume(books[2], 2)
        assert.are.equal(4, #cover_calls)
        assert.are.equal("bk2", cover_calls[3].book_id)
        assert.is_nil(cover_calls[3].bytes)
        assert.are.equal("bk2", cover_calls[4].book_id)
        assert.is_string(cover_calls[4].bytes)
        assert.are.equal("bk2", reader._screensaver_synced_book_id)

        -- switchVolume to bk3 where thumbnail succeeds immediately -> skips redundant bk3 page-1 bytes fallback.
        return_saved_for.bk3 = "/tmp/bk3_cover.jpg"
        reader:switchVolume(books[3], 3)
        assert.are.equal(5, #cover_calls)
        assert.are.equal("bk3", cover_calls[5].book_id)
        assert.is_nil(cover_calls[5].bytes)
        assert.are.equal("bk3", reader._screensaver_synced_book_id)

        reader:onCloseWidget()
    end)

    it("manages Wi-Fi keepalive on open/suspend/resume/close and auto-reconnects via runWhenConnected", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local ka_events = {}
        local run_when_connected_cbs = {}

        local mock_hw = {
            createWifiKeepaliveController = function(opts)
                ka_events[#ka_events + 1] = "create:" .. tostring(opts.enabled)
                return {
                    start = function() ka_events[#ka_events + 1] = "start" end,
                    onSuspend = function() ka_events[#ka_events + 1] = "suspend" end,
                    onResume = function() ka_events[#ka_events + 1] = "resume" end,
                    stop = function() ka_events[#ka_events + 1] = "stop" end,
                }
            end,
            runWhenConnected = function(cb)
                run_when_connected_cbs[#run_when_connected_cbs + 1] = cb
            end,
        }

        local is_connected = false
        local mock_net = {
            isConnected = function()
                return is_connected
            end,
            -- Poison pill (INVARIANT §1.3): NEVER call runWhenOnline!
            runWhenOnline = function()
                error("FORBIDDEN: must never call NetworkMgr:runWhenOnline")
            end,
        }

        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 2,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 1000, height = 1400 },
                },
            },
        })
        local api = makeMockApiClient()
        api.server_url = "https://manga.example.com"

        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            api_client = api,
            http_worker = mock_hw,
            network_mgr = mock_net,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
        })

        -- Keepalive created and started on init!
        assert.are.same({ "create:true", "start" }, ka_events)

        -- Open while disconnected -> enters reconnecting state, paints reconnect box, invokes runWhenConnected!
        reader:open()
        assert.are.equal("reconnecting", reader._slot_load_state)
        assert.are.equal(1, #run_when_connected_cbs)
        local screen_reconn = makeMockBlitbuffer(1072, 1448, "screen_reconn")
        reader:paintTo(screen_reconn, 0, 0)
        assert.are.equal("status_reconnecting", reader._last_paint_layout.kind)
        assert.is_true(#screen_reconn.texts >= 1)

        -- Wi-Fi reconnects -> callback loads manifest & page 1 cleanly!
        is_connected = true
        run_when_connected_cbs[1]()
        assert.is_true(reader:isCurrentSlotReady())
        assert.are.equal("ready", reader._slot_load_state)

        -- Suspend stops keepalive immediately; resume restores keepalive and reloads unready slot!
        reader:onSuspend()
        assert.are.equal("suspend", ka_events[#ka_events])

        -- Simulate returning from sleep on an uncached page 2 while Wi-Fi dropped
        reader:_clearRawCache()
        reader.current_slot_index = 2
        is_connected = false
        reader:onResume()
        assert.are.equal("resume", ka_events[#ka_events])
        assert.are.equal("reconnecting", reader._slot_load_state)
        assert.are.equal(2, #run_when_connected_cbs)
        is_connected = true
        run_when_connected_cbs[2]()
        assert.is_true(reader:isCurrentSlotReady())

        -- Close stops keepalive immediately!
        reader:close()
        assert.are.equal("stop", ka_events[#ka_events])
    end)

    it("cancels 5s tap guide timer, 24ms swipe timer & Kindle MTK fast mode on onSuspend (B-P1-5)", function()
        local EinkSwipeGovernor = require("reader.eink_swipe_governor")
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({
            refresh_policy = "follow_koreader",
            swipe_mode = "fast",
            keep_wifi_alive = false,
        })
        local fast_toggles = {}
        local mtk_dev = {
            hasColorScreen = function() return false end,
            isKindle = function() return true end,
            isMTK = function() return true end,
        }
        local mtk_screen = {
            w = 1236, h = 1648, dpi = 300, dither_alignment_constraint = 16,
            _MTK_ToggleFastMode = function(_self, on) fast_toggles[#fast_toggles + 1] = on end,
        }
        local gov = EinkSwipeGovernor.new({
            device = mtk_dev, screen = mtk_screen, ui_manager = ui, scheduler = ui,
            refresh_policy = "follow_koreader", swipe_mode = "fast",
        })
        local src = makeMockPageSource({
            b_sus = {
                book_id = "b_sus", total_pages = 2,
                pages = { { number = 1, width = 1000, height = 1400 }, { number = 2, width = 1000, height = 1400 } },
            },
        })
        local reader = StreamReader.new({
            book = { id = "b_sus", title = "SuspendVol" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            swipe_governor = gov,
            reader_settings = rs,
            ui_manager = ui,
            device = mtk_dev,
            screen = mtk_screen,
        })

        reader:open()
        reader.chrome:showTapZoneGuide()
        assert.is_true(reader.chrome:isTapZoneGuideVisible())
        reader:nextSlot()
        assert.is_true(gov:isSwipePending())
        assert.are.same({ true }, fast_toggles)

        -- onSuspend MUST cancel pending MTK swipe, release waveform lock, and dismiss 5s tap guide!
        reader:onSuspend()
        assert.is_false(gov:isSwipePending())
        assert.are.same({ true, false }, fast_toggles)
        assert.is_false(reader.chrome:isTapZoneGuideVisible())
        assert.are.equal(0, ui:activeTimerCount())

        reader:onCloseWidget()
    end)

    it("lazy-probes both items of landscape dual slots and rebuilds portrait tall strips <1.85 aspect (B-P1-7)", function()
        local ui = makeFakeUIManager()
        local rs_dual = makeMockReaderSettings({
            dual_page_mode = "landscape_auto",
            cover_first = true,
            keep_wifi_alive = false,
        })
        local pipe_dual = makeMockImagePipeline({
            probe_fn = function(bytes)
                if bytes:find("_P3", 1, true) then
                    return 2400, 1400, "jpeg" -- second item in dual(2,3) turns out to be wide!
                end
                return 1000, 1400, "jpeg"
            end,
        })
        local src_dual = makeMockPageSource({
            b_dual = {
                book_id = "b_dual",
                total_pages = 4,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 0, height = 0 },
                    { number = 3, width = 0, height = 0 },
                    { number = 4, width = 1000, height = 1400 },
                },
            },
        })
        local reader_dual = StreamReader.new({
            book = { id = "b_dual", title = "DualLazy" },
            page_source = src_dual,
            image_pipeline = pipe_dual,
            reader_settings = rs_dual,
            ui_manager = ui,
            screen = { w = 1872, h = 1404, dpi = 300 },
        })
        reader_dual:open()
        assert.are.equal("dual", reader_dual.slots[2].kind)
        assert.is_true(reader_dual.slots[2].lazy_probe)

        -- Turning to slot 2 probes p2 (normal) then p3 (wide 2400x1400) -> splits into single(2) + wide single(3)!
        reader_dual:nextSlot()
        assert.are.equal("single", reader_dual:getCurrentSlot().kind)
        assert.are.equal(2, reader_dual:getCurrentSlot().progress_page)
        assert.are.equal("single", reader_dual.slots[3].kind)
        assert.is_true(reader_dual.slots[3].is_wide)
        assert.are.equal(3, reader_dual.slots[3].progress_page)
        reader_dual:onCloseWidget()

        -- Portrait tall page (1000x1820 on 1404x1872): ph/pw=1.82 (<1.85), scaled_ratio=1.365 (>1.35) -> strip rebuild!
        local rs_port = makeMockReaderSettings({ dual_page_mode = "off", keep_wifi_alive = false })
        local pipe_tall = makeMockImagePipeline({
            probe_fn = function()
                return 1000, 1820, "jpeg"
            end,
        })
        local src_tall = makeMockPageSource({
            b_tall = {
                book_id = "b_tall",
                total_pages = 1,
                pages = { { number = 1, width = 0, height = 0 } },
            },
        })
        local reader_tall = StreamReader.new({
            book = { id = "b_tall", title = "TallLazy" },
            page_source = src_tall,
            image_pipeline = pipe_tall,
            reader_settings = rs_port,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
        })
        reader_tall:open()
        assert.are.equal("strip", reader_tall:getCurrentSlot().kind)
        assert.is_true(#reader_tall.slots >= 2)
        reader_tall:onCloseWidget()
    end)

    it("maps split/strip/cropped/rotated viewports accurately on upgradeZoomToRaw and passes levels/max_w/max_h (B-P1-8)", function()
        -- 1. Pure coordinate checks: split right half, strip, auto_crop, and rotate_deg=90/270.
        local r_split = QuadrantZoom.mapViewportToRawRegion(
            { x = 440, y = 0, w = 560, h = 840 }, 1000, 1500, 3200, 2000,
            { half_rect = { x = 0.5, y = 0.0, w = 0.5, h = 1.0, normalized = true } }
        )
        assert.are.equal(2304, r_split.x)
        assert.are.equal(896, r_split.w)
        assert.are.equal(0, r_split.y)
        assert.are.equal(1120, r_split.h)

        local r_rot90 = QuadrantZoom.mapViewportToRawRegion(
            { x = 0, y = 0, w = 560, h = 1120 }, 1000, 2000, 2000, 1000,
            { rotate_deg = 90 }
        )
        assert.are.same({ x = 880, y = 0, w = 1120, h = 560 }, r_rot90)
        local r_rot270 = QuadrantZoom.mapViewportToRawRegion(
            { x = 0, y = 0, w = 560, h = 1120 }, 1000, 2000, 2000, 1000,
            { rotate_deg = 270 }
        )
        assert.are.same({ x = 0, y = 440, w = 1120, h = 560 }, r_rot270)
        local r_strip = QuadrantZoom.mapViewportToRawRegion(
            { x = 0, y = 440, w = 560, h = 560 }, 1000, 1000, 1000, 4000,
            { strip_crop_rect = { x = 0, y = 0.35, w = 1.0, h = 0.40, normalized = true } }
        )
        assert.are.same({ x = 0, y = 2104, w = 560, h = 896 }, r_strip)

        local r_crop = QuadrantZoom.mapViewportToRawRegion(
            { x = 0, y = 0, w = 560, h = 840 }, 1000, 1500, 2000, 3000,
            { crop_rect = { x = 200, y = 300, w = 1600, h = 2400 }, orig_w = 2000, orig_h = 3000, used_lowmem = false }
        )
        assert.are.same({ x = 200, y = 300, w = 896, h = 1344 }, r_crop)

        -- 2. End-to-end MangaReader:upgradeZoomToRaw forwards split half_rect + max_w/h + levels + rotate_deg.
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({
            reading_mode = "default_rtl",
            split_wide_pages = true,
            dual_page_mode = "off",
            levels_enabled = true,
            levels_black_point = 12,
            levels_white_point = 88,
            levels_gamma = 46,
            invert_colors = true,
            keep_wifi_alive = false,
        })
        local crop_calls = {}
        local pipe = makeMockImagePipeline({
            probe_fn = function()
                return 3200, 2000, "jpeg"
            end,
        })
        local orig_dec = pipe.decodeAndTransform
        function pipe.decodeAndTransform(bytes, dec_opts)
            local bb, meta, err = orig_dec(bytes, dec_opts)
            function bb:viewport(vx, vy, vw, vh)
                return makeMockBlitbuffer(vw, vh, "vp_" .. vx .. "_" .. vy)
            end
            meta.orig_w = 3200
            meta.orig_h = 2000
            return bb, meta, err
        end
        function pipe.decodeRegionCrop(_bytes, region, opts)
            crop_calls[#crop_calls + 1] = { region = region, opts = opts }
            return makeMockBlitbuffer(800, 1000, "hd_split"), { region = region }, nil
        end
        local src = makeMockPageSource({
            b_hd = {
                book_id = "b_hd",
                total_pages = 1,
                pages = { { number = 1, width = 3200, height = 2000 } },
            },
        })
        local qz = QuadrantZoom.new({ image_pipeline = pipe })
        local reader = StreamReader.new({
            book = { id = "b_hd", title = "SplitHD" },
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = qz,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
        })
        reader:open()
        assert.are.equal("split", reader:getCurrentSlot().kind)
        assert.are.equal("right", reader:getCurrentSlot().items[1].side)
        assert.is_true(reader:enterQuadrantZoom(1))
        local ok_up = false
        reader:upgradeZoomToRaw(function(ok) ok_up = ok end)
        assert.is_true(ok_up)
        assert.are.equal(1, #crop_calls)
        -- Right half of 3200px wide image starts at x >= 1600; TR quadrant starts strictly > 2200!
        assert.is_true(crop_calls[1].region.x >= 2200)
        assert.is_true(crop_calls[1].region.x + crop_calls[1].region.w <= 3200)
        assert.are.equal(1404, crop_calls[1].opts.max_w)
        assert.are.equal(1872, crop_calls[1].opts.max_h)
        assert.is_table(crop_calls[1].opts.levels)
        assert.is_true(crop_calls[1].opts.levels.level_enabled)
        assert.is_true(crop_calls[1].opts.levels.invert)
        assert.are.equal(0, crop_calls[1].opts.rotate_deg)
        reader:onCloseWidget()
    end)
end)
