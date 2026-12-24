--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Offline unit & integration tests for `reader/stream_reader.lua`:
- RAM tiering (<768 MiB Low-RAM vs >=768 MiB High-RAM, AT-04) & AT-05 constants.
- 4-branch `buildRenderSlots` (single, wide split 1.15..2.1, 10-inch landscape
  dual-page with Cover First, 85% tall vertical strips with 15% overlap).
- Two-layer raw/decoded cache with `render_profile_gen` eviction & 100% `:free()`.
- Zero-composite dual-page `paintTo`, lazy 0.1.5 dimension probe & reverse-turn
  re-anchoring, in-place flashless `switchVolume`, 10s `scheduleIn`/`unschedule`
  progress debounce + atomic CAS outbox, admin set-cover gating, swipe-down guard,
  hardware keys, quadrant zoom upscaling & teardown order, AVIF/HEIC/JXL single
  fallback, screensaver cover sync, and Wi-Fi keepalive/auto-reconnect.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local Storage = require("storage")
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
local makeMockQuadrantZoom = Mocks.makeMockQuadrantZoom
local makeMockSwipeGovernor = Mocks.makeMockSwipeGovernor
local makeMockApiClient = Mocks.makeMockApiClient

-- ============================================================================
-- 1. StreamReader Pure Functions: RAM Tier & RenderSlots
-- ============================================================================

describe("StreamReader AT-04/AT-05 constants & RAM tiering", function()
    it("preserves all 6 locked AT-04 and AT-05 constants verbatim", function()
        assert.are.equal(8, StreamReader.RAW_CACHE_MB_LOW_RAM)
        assert.are.equal(24, StreamReader.RAW_CACHE_MB_HIGH_RAM)
        assert.are.equal(768, StreamReader.RAM_TIER_THRESHOLD_MB)
        assert.are.equal(1.15, StreamReader.SPREAD_ASPECT_THRESHOLD)
        assert.are.equal(2.1, StreamReader.SPREAD_MAX_ASPECT)
        assert.are.equal(0.85, StreamReader.TALL_STRIP_STEP_RATIO)
    end)

    it("tiers 512MB as Low-RAM (8 MiB raw / 16 MiB stash) and 1024MB as High-RAM (24 MiB / 32 MiB)", function()
        local low = StreamReader.detectRamTier(512)
        assert.is_false(low.is_high_ram)
        assert.are.equal(512, low.ram_mb)
        assert.are.equal(8 * 1024 * 1024, low.raw_cache_bytes)
        assert.are.equal(16 * 1024 * 1024, low.stash_max_bytes)

        local edge_low = StreamReader.detectRamTier(767)
        assert.is_false(edge_low.is_high_ram)

        local edge_high = StreamReader.detectRamTier(768)
        assert.is_true(edge_high.is_high_ram)

        local high = StreamReader.detectRamTier(1024)
        assert.is_true(high.is_high_ram)
        assert.are.equal(1024, high.ram_mb)
        assert.are.equal(24 * 1024 * 1024, high.raw_cache_bytes)
        assert.are.equal(32 * 1024 * 1024, high.stash_max_bytes)

        -- Also supports /proc/meminfo string parsing
        local from_meminfo_low = StreamReader.detectRamTier("MemTotal:        524288 kB\nMemFree: 100000 kB\n")
        assert.is_false(from_meminfo_low.is_high_ram)
        assert.are.equal(512, from_meminfo_low.ram_mb)

        local from_meminfo_high = StreamReader.detectRamTier("MemTotal:       1048576 kB\n")
        assert.is_true(from_meminfo_high.is_high_ram)
        assert.are.equal(1024, from_meminfo_high.ram_mb)
    end)
end)

describe("StreamReader.buildRenderSlots (all 4 layout branches)", function()
    local portrait = { w = 1404, h = 1872, is_landscape = false }
    local landscape = { w = 1872, h = 1404, is_landscape = true }

    it("builds standard single-page slots with accurate reverse page_to_slot mapping", function()
        local pages = {
            { number = 1, width = 1000, height = 1400 },
            { number = 2, width = 1000, height = 1400 },
            { number = 3, width = 1000, height = 1400 },
        }
        local slots, p2s = StreamReader.buildRenderSlots(pages, { dual_page_mode = "off" }, portrait)
        assert.are.equal(3, #slots)
        assert.are.equal("single", slots[1].kind)
        assert.are.equal("1", slots[1].label)
        assert.are.equal(2, slots[2].progress_page)
        assert.are.equal(3, p2s[3])
    end)

    it("splits 1.15..2.1 wide spreads, respects reverse_split_order, and NEVER cuts >2.1 ultra-wide banners", function()
        local pages = {
            { number = 1, width = 1000, height = 1400 }, -- normal
            { number = 2, width = 2000, height = 1200 }, -- aspect 1.667 -> split!
            { number = 3, width = 2500, height = 1000 }, -- aspect 2.500 -> NEVER cut!
        }

        -- RTL default: right half first, left half second
        local rtl_slots, rtl_p2s = StreamReader.buildRenderSlots(pages, {
            reading_mode = "default_rtl",
            split_wide_pages = true,
            reverse_split_order = false,
        }, portrait)
        assert.are.equal(4, #rtl_slots)
        assert.are.equal("single", rtl_slots[1].kind)
        assert.are.equal("split", rtl_slots[2].kind)
        assert.are.equal("2①", rtl_slots[2].label)
        assert.are.equal("first", rtl_slots[2].items[1].half)
        assert.are.equal("right", rtl_slots[2].items[1].side)
        assert.are.equal(2, rtl_slots[2].progress_page)
        assert.are.equal("split", rtl_slots[3].kind)
        assert.are.equal("2②", rtl_slots[3].label)
        assert.are.equal("second", rtl_slots[3].items[1].half)
        assert.are.equal("left", rtl_slots[3].items[1].side)
        assert.are.equal(2, rtl_slots[3].progress_page)
        -- Ultra-wide banner (2.5 > 2.1) stays uncut single slot!
        assert.are.equal("single", rtl_slots[4].kind)
        assert.are.equal("3", rtl_slots[4].label)
        assert.is_true(rtl_slots[4].is_ultra_wide)
        assert.are.equal(2, rtl_p2s[2])
        assert.are.equal(4, rtl_p2s[3])

        -- Reverse split order swaps sides
        local rev_slots = StreamReader.buildRenderSlots(pages, {
            reading_mode = "default_rtl",
            split_wide_pages = true,
            reverse_split_order = true,
        }, portrait)
        assert.are.equal("left", rev_slots[2].items[1].side)
        assert.are.equal("right", rev_slots[3].items[1].side)

        -- Reverse-turn re-anchor helper picks trailing half when prefer_second_half == true
        assert.are.equal(2, StreamReader.findSlotForPage(rtl_slots, 2, false))
        assert.are.equal(3, StreamReader.findSlotForPage(rtl_slots, 2, true))
    end)

    it("builds 10-inch landscape dual-page slots with Cover First, wide auto-single, and max physical progress", function()
        local pages = {
            { number = 1, width = 1000, height = 1400 }, -- cover
            { number = 2, width = 1000, height = 1400 }, -- pair (2,3)
            { number = 3, width = 1000, height = 1400 },
            { number = 4, width = 1000, height = 1400 }, -- orphan before wide spread
            { number = 5, width = 2200, height = 1400 }, -- wide (1.57 >= 1.15) -> auto single full-screen!
            { number = 6, width = 1000, height = 1400 }, -- pair (6,7)
            { number = 7, width = 1000, height = 1400 },
        }

        local slots, p2s = StreamReader.buildRenderSlots(pages, {
            reading_mode = "default_rtl",
            dual_page_mode = "landscape_auto",
            cover_first = true,
        }, landscape)

        assert.are.equal(5, #slots)
        assert.are.equal("single", slots[1].kind)
        assert.is_true(slots[1].is_cover)
        assert.are.equal(1, slots[1].progress_page)

        assert.are.equal("dual", slots[2].kind)
        assert.are.equal("2-3", slots[2].label)
        assert.are.equal(3, slots[2].progress_page)
        assert.are.equal(2, p2s[2])
        assert.are.equal(2, p2s[3])

        assert.are.equal("single", slots[3].kind)
        assert.are.equal(4, slots[3].progress_page)

        assert.are.equal("single", slots[4].kind)
        assert.is_true(slots[4].is_wide)
        assert.are.equal(5, slots[4].progress_page)

        assert.are.equal("dual", slots[5].kind)
        assert.are.equal("6-7", slots[5].label)
        assert.are.equal(7, slots[5].progress_page)

        -- In LTR dual mode, progress_page STILL uses max physical archive page (3, 7)
        local ltr_slots = StreamReader.buildRenderSlots(pages, {
            reading_mode = "ltr",
            dual_page_mode = "always",
            cover_first = true,
        }, portrait)
        assert.are.equal("dual", ltr_slots[2].kind)
        assert.are.equal(3, ltr_slots[2].progress_page)

        -- On portrait screen, landscape_auto stays single-page
        local portrait_slots = StreamReader.buildRenderSlots(pages, {
            dual_page_mode = "landscape_auto",
            cover_first = true,
        }, portrait)
        assert.are.equal(7, #portrait_slots)
        assert.are.equal("single", portrait_slots[2].kind)
    end)

    it("segments tall vertical strips by 85% screen height with 15% overlap and constant physical progress", function()
        local pages = {
            { number = 12, width = 800, height = 3200 }, -- scaled_h = 5616 = 3.0 * 1872 (>1.35x)
        }
        local slots, p2s = StreamReader.buildRenderSlots(pages, {
            dual_page_mode = "off",
            split_wide_pages = false,
        }, portrait)

        assert.is_true(#slots >= 3)
        assert.are.equal(1, p2s[12])
        for k = 1, #slots do
            assert.are.equal("strip", slots[k].kind)
            assert.are.equal(12, slots[k].progress_page)
            assert.are.equal(string.format("12(%d/%d)", k, #slots), slots[k].label)
        end

        -- Verify exact 15% overlap between consecutive normal strips
        local it1 = slots[1].items[1]
        local it2 = slots[2].items[1]
        local step = it2.strip_y_ratio - it1.strip_y_ratio
        local overlap_ratio = ((it1.strip_y_ratio + it1.strip_h_ratio) - it2.strip_y_ratio) / it1.strip_h_ratio
        assert.is_true(math.abs((step / it1.strip_h_ratio) - 0.85) < 1e-5)
        assert.is_true(math.abs(overlap_ratio - 0.15) < 1e-5)

        -- Verify last strip reaches exact bottom (1.0) with >= 15% overlap
        local last = slots[#slots].items[1]
        assert.is_true(math.abs((last.strip_y_ratio + last.strip_h_ratio) - 1.0) < 1e-5)

        -- Normal manga page on landscape screen does NOT falsely segment into tall strips
        local normal_land = StreamReader.buildRenderSlots({
            { number = 1, width = 1000, height = 1400 },
        }, { dual_page_mode = "off" }, landscape)
        assert.are.equal(1, #normal_land)
        assert.are.equal("single", normal_land[1].kind)
    end)
end)

-- ============================================================================
-- 2. MangaReader Integration: Cache, Dual-Page Zero-Composite, Volume Switch,
--    Lazy Probe, Progress Debounce, Admin Cover Gate, Teardown
-- ============================================================================

describe("MangaReader end-to-end streaming, caching & lifecycle", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("ma_stream_reader")
        storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
        Storage.ensureZones(storage_opts)
    end)

    after_each(function()
        removeDirRecursive(tmp_dir)
    end)

    it("consumes PageDataSource (zero direct HTTP) and frees stale Blitbuffers when render_profile_gen changes", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl" })
        local api = makeMockApiClient()
        local pipe = makeMockImagePipeline()
        local gov = makeMockSwipeGovernor()
        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 3,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 1000, height = 1400 },
                    { number = 3, width = 1000, height = 1400 },
                },
            },
        })

        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1", seriesId = "s1", seriesTitle = "TestManga" },
            series = { id = "s1", title = "TestManga" },
            page_source = src,
            image_pipeline = pipe,
            swipe_governor = gov,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            device = makeMockDevice(false),
            ram_mb = 512,
        })

        reader:open()
        assert.are.equal(0, api.page_request_calls)
        assert.is_true(#src.fetch_calls >= 1)
        assert.are.equal(1, #pipe.allocated)
        local bb_gen1 = pipe.allocated[1]
        assert.are.equal(0, bb_gen1.free_count)

        -- Mutate render filter -> render_profile_gen increments -> stale gen Blitbuffer MUST be freed!
        rs:setSetting("series", "s1", "auto_crop", true)
        reader:onSettingsChanged({ rebuild_slots = false })

        assert.are.equal(1, bb_gen1.free_count)
        assert.are.equal(2, #pipe.allocated)
        assert.are.equal(0, pipe.allocated[2].free_count)

        -- Teardown frees 100% of remaining Blitbuffers and flushes progress & settings
        reader:onCloseWidget()
        assert.are.equal(1, pipe.allocated[2].free_count)
        assert.are.equal(0, reader:getDecodedStashCount())
        assert.are.equal(1, rs.flush_calls)
        assert.is_true(src.cancel_calls >= 1)
        assert.is_true(gov.cancel_calls >= 1)
    end)

    it("paints dual-page slots directly side-by-side without allocating a 3rd composite Blitbuffer", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({
            reading_mode = "default_rtl",
            dual_page_mode = "landscape_auto",
            cover_first = true,
        })
        local pipe = makeMockImagePipeline()
        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 3,
                pages = {
                    { number = 1, width = 900, height = 1300 },
                    { number = 2, width = 900, height = 1300 },
                    { number = 3, width = 900, height = 1300 },
                },
            },
        })

        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1", seriesId = "s1" },
            page_source = src,
            image_pipeline = pipe,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            ui_manager = ui,
            screen = { w = 1872, h = 1404, dpi = 300 },
            device = makeMockDevice(false),
            ram_mb = 1024,
        })

        reader:open()
        reader:nextSlot() -- moves to dual slot (2-3)
        assert.are.equal("dual", reader:getCurrentSlot().kind)
        assert.are.equal(3, reader:getCurrentSlot().progress_page)

        -- Verify bypass_low_bw was requested for dual-page slot
        local found_bypass = false
        for i = 1, #src.fetch_calls do
            local call = src.fetch_calls[i]
            if call.slot_item.page == 2 and call.render_profile and call.render_profile.bypass_low_bw == true then
                found_bypass = true
            end
        end
        assert.is_true(found_bypass)

        local alloc_before_paint = #pipe.allocated
        local screen_bb = makeMockBlitbuffer(1872, 1404, "screen")
        reader:paintTo(screen_bb, 0, 0)

        -- ZERO composite buffer allocated during paintTo; 2 direct blits with RTL placement (p3 left, p2 right)
        assert.are.equal(alloc_before_paint, #pipe.allocated)
        assert.are.equal(2, #screen_bb.blits)
        assert.is_false(reader._last_paint_layout.composite_allocated)
        assert.are.equal(3, reader._last_paint_layout.left_page)
        assert.are.equal(2, reader._last_paint_layout.right_page)
        assert.is_true(screen_bb.blits[1].dx < 936)
        assert.is_true(screen_bb.blits[2].dx >= 936)

        -- Switch to LTR: p2 on left, p3 on right
        rs:setSetting("global", nil, "reading_mode", "ltr")
        reader:onSettingsChanged({ rebuild_slots = false })
        local screen_ltr = makeMockBlitbuffer(1872, 1404, "screen_ltr")
        reader:paintTo(screen_ltr, 0, 0)
        assert.are.equal(2, reader._last_paint_layout.left_page)
        assert.are.equal(3, reader._last_paint_layout.right_page)

        reader:onCloseWidget()
        for i = 1, #pipe.allocated do
            assert.are.equal(1, pipe.allocated[i].free_count)
        end
    end)

    it("supports opdsforcomic 0.1.5 lazy dimension probe & reverse-turn re-anchoring to second half", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({
            reading_mode = "default_rtl",
            split_wide_pages = true,
        })
        -- Manifest omits width/height on page 2; probeDimensions discovers it is a 2400x1600 spread!
        local pipe = makeMockImagePipeline({
            probe_fn = function(bytes)
                if bytes:find("_P2", 1, true) then
                    return 2400, 1600, "jpeg"
                end
                return 1000, 1400, "jpeg"
            end,
        })
        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 3,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 0, height = 0 }, -- unknown dimensions!
                    { number = 3, width = 1000, height = 1400 },
                },
            },
        })

        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1", readProgress = { page = 3, completed = false } },
            page_source = src,
            image_pipeline = pipe,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            ram_mb = 512,
        })

        reader:open()
        assert.are.equal(3, reader:getCurrentSlot().progress_page)

        -- Navigate BACKWARD into unknown-dimension page 2 -> probes wide -> re-anchors to 2② (second half)!
        reader:prevSlot()
        local cur = reader:getCurrentSlot()
        assert.are.equal("split", cur.kind)
        assert.are.equal("2②", cur.label)
        assert.are.equal("second", cur.items[1].half)
        assert.are.equal("left", cur.items[1].side)

        -- Stepping backward once more lands on pre-stashed 2① with ZERO additional network fetches
        local fetch_count_before = #src.fetch_calls
        reader:prevSlot()
        local cur_first = reader:getCurrentSlot()
        assert.are.equal("2①", cur_first.label)
        assert.are.equal("first", cur_first.items[1].half)
        -- No extra interactive fetch for page 2 (only possible prefetch for adjacent slots)
        for i = fetch_count_before + 1, #src.fetch_calls do
            assert.are_not.equal(2, src.fetch_calls[i].slot_item.page)
        end

        reader:onCloseWidget()
        for i = 1, #pipe.allocated do
            assert.are.equal(1, pipe.allocated[i].free_count)
        end
    end)

    it("performs in-place flashless switchVolume without UIManager:close, flushes progress & frees old buffers", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local api = makeMockApiClient()
        local pipe = makeMockImagePipeline()
        local gov = makeMockSwipeGovernor()
        local src = makeMockPageSource({
            vol1 = {
                book_id = "vol1",
                total_pages = 2,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 1000, height = 1400 },
                },
            },
            vol2 = {
                book_id = "vol2",
                total_pages = 2,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 1000, height = 1400 },
                },
            },
        })

        local books = {
            { id = "vol1", title = "Vol 1", seriesId = "s1", seriesTitle = "Alpha" },
            { id = "vol2", title = "Vol 2", seriesId = "s1", seriesTitle = "Alpha" },
        }

        local reader = StreamReader.new({
            book = books[1],
            books = books,
            book_index = 1,
            series = { id = "s1", title = "Alpha" },
            page_source = src,
            image_pipeline = pipe,
            swipe_governor = gov,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            ram_mb = 512,
        })

        reader:open()
        reader:nextSlot() -- page 2 of vol1
        local vol1_allocs = {}
        for i = 1, #pipe.allocated do
            vol1_allocs[i] = pipe.allocated[i]
        end
        assert.is_true(#vol1_allocs >= 2)

        -- Switch to Vol 2 in place!
        local switched = reader:switchVolume(books[2], 2)
        assert.is_true(switched)

        -- ZERO UIManager:close(reader) calls (zero flash back to bookshelf!)
        assert.are.equal(0, #ui.closed)
        assert.are.equal("vol2", reader:getBookId())
        assert.are.equal(2, reader.book_index)
        assert.are.equal(1, reader:getCurrentSlot().progress_page)

        -- Every Vol 1 Blitbuffer was explicitly freed!
        for i = 1, #vol1_allocs do
            assert.are.equal(1, vol1_allocs[i].free_count)
        end

        -- Vol 1 progress was flushed with strictly { page = 2, completed = true } (no page=0, no extra fields)
        assert.is_true(#api.progress_patches >= 1)
        local p1 = api.progress_patches[1]
        assert.are.equal("vol1", p1.book_id)
        assert.are.equal(2, p1.payload.page)
        assert.is_true(p1.payload.completed)
        for k in pairs(p1.payload) do
            assert.is_true(k == "page" or k == "completed")
        end
        assert.is_true(gov.reset_calls >= 1)

        reader:onCloseWidget()
        for i = 1, #pipe.allocated do
            assert.are.equal(1, pipe.allocated[i].free_count)
        end
    end)

    it("debounces progress via 10s scheduleIn/unschedule, persists to atomic outbox first, and keeps outbox on failure", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ keep_wifi_alive = false })
        local api = makeMockApiClient()
        api.patch_should_succeed = false -- simulate offline so outbox retains entry!
        local pipe = makeMockImagePipeline()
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
            image_pipeline = pipe,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
        })

        reader:open()
        reader:nextSlot() -- p2
        reader:nextSlot() -- p3
        -- Still within 10s debounce window -> zero PATCHes yet, only 1 active scheduled timer
        assert.are.equal(0, #api.progress_patches)
        assert.are.equal(1, ui:activeTimerCount())
        assert.is_true(ui.unschedule_calls >= 1)

        -- Advance 9.5s -> still not fired
        ui:advance(9.5)
        assert.are.equal(0, #api.progress_patches)

        -- Advance +1.0s (total 10.5s) -> fires!
        ui:advance(1.0)
        assert.are.equal(1, #api.progress_patches)
        assert.are.equal(3, api.progress_patches[1].payload.page)
        assert.is_false(api.progress_patches[1].payload.completed)

        -- Outbox file on disk has atomic entry retained because PATCH failed
        local outbox = Storage.loadProgressOutbox(storage_opts)
        assert.is_table(outbox.b1)
        assert.are.equal(3, outbox.b1.page)

        -- Now network recovers: onSuspend flushes and removes from outbox!
        api.patch_should_succeed = true
        reader:onSuspend()
        local outbox_after = Storage.loadProgressOutbox(storage_opts)
        assert.is_nil(outbox_after.b1)

        reader:onCloseWidget()
    end)

    it("gates admin set-cover permission and uploads raw bytes with detected mime type for admins", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local api = makeMockApiClient()
        local pipe = makeMockImagePipeline()
        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 1,
                pages = { { number = 1, width = 1000, height = 1400 } },
            },
        }, function()
            return "\137PNG\r\n\26\nFAKEPNGDATA", { status = 200 }
        end)

        -- Non-admin MUST be rejected
        local user_reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1" },
            is_admin = false,
            page_source = src,
            image_pipeline = pipe,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
        })
        user_reader:open()
        local ok_u, err_u = user_reader:setCurrentPageAsCover()
        assert.is_false(ok_u)
        assert.are.equal("forbidden_not_admin", err_u)
        assert.are.equal(0, #api.cover_uploads)
        user_reader:onCloseWidget()

        -- Admin uploads cached page bytes with PNG mime type
        local admin_reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1" },
            is_admin = true,
            page_source = src,
            image_pipeline = pipe,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
        })
        admin_reader:open()
        local upload_done = false
        local ok_a = admin_reader:setCurrentPageAsCover(function(ok)
            upload_done = ok
        end)
        assert.is_true(ok_a)
        assert.is_true(upload_done)
        assert.are.equal(1, #api.cover_uploads)
        assert.are.equal("image/png", api.cover_uploads[1].mime_type)
        assert.are.equal("page_1.png", api.cover_uploads[1].filename)
        admin_reader:onCloseWidget()
    end)

    it("guards against accidental swipe-down close, respects invert_hw_keys, and closes zoom before freeing parent", function()
        local event_log = {}
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ invert_hw_keys = false })
        local pipe = makeMockImagePipeline({ event_log = event_log })
        local qz = makeMockQuadrantZoom(event_log)
        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 3,
                pages = {
                    { number = 1, width = 1000, height = 1400 },
                    { number = 2, width = 1000, height = 1400 },
                    { number = 3, width = 1000, height = 1400 },
                },
            },
        })

        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1" },
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = qz,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
        })
        reader:open()

        -- Accidental downward swipe MUST NOT close reader
        reader:onSwipeReader(nil, { direction = "south" })
        assert.is_false(reader._closed)
        assert.are.equal(0, #ui.closed)

        -- PgFwd moves 1 -> 2; invert_hw_keys reverses PgFwd to move 2 -> 1
        reader:onKeyPress("PgFwd")
        assert.are.equal(2, reader:getCurrentSlot().progress_page)
        rs:setSetting("global", nil, "invert_hw_keys", true)
        reader:onKeyPress("PgFwd")
        assert.are.equal(1, reader:getCurrentSlot().progress_page)

        -- Enter quadrant zoom: PgBack (inverted -> forward) steps quadrant, upgradeZoomToRaw fetches raw
        assert.is_true(reader:enterQuadrantZoom(1))
        local parent_tag = qz.open_calls[1].parent_bb.tag
        reader:onKeyPress("PgBack")
        assert.are.equal(1, qz.next_calls)
        local upgraded = false
        reader:upgradeZoomToRaw(function(ok)
            upgraded = ok
        end)
        assert.is_true(upgraded)
        assert.are.equal(1, #qz.upgrade_calls)

        -- INVARIANT(§1.1): Closing widget closes quadrant_zoom viewport BEFORE freeing its parent Blitbuffer!
        reader:onCloseWidget()
        local zoom_close_pos = nil
        local parent_free_pos = nil
        for i = 1, #event_log do
            if event_log[i] == "zoom:close" and not zoom_close_pos then
                zoom_close_pos = i
            elseif event_log[i] == ("free:" .. parent_tag) and not parent_free_pos then
                parent_free_pos = i
            end
        end
        assert.is_number(zoom_close_pos)
        assert.is_number(parent_free_pos)
        assert.is_true(
            zoom_close_pos < parent_free_pos,
            "quadrant_zoom MUST close before its parent Blitbuffer is freed"
        )
    end)
end)
