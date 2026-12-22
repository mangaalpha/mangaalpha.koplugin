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

local lfs = require("lfs")
local Storage = require("storage")
local QuadrantZoom = require("reader.quadrant_zoom")
local StreamReader = require("reader.stream_reader")

-- ============================================================================
-- Test Doubles (Mock Blitbuffer, Fake Scheduler, Fake Settings/Source/Pipeline)
-- ============================================================================

local function makeTempDir(prefix)
    local base = "/tmp/" .. (prefix or "ma_reader_spec") .. "_" .. tostring(os.time()) .. "_"
        .. tostring(math.random(100000, 999999))
    assert(lfs.mkdir(base))
    return base
end

local function removeDirRecursive(path)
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

local function makeMockBlitbuffer(w, h, tag, free_log)
    local bb = {
        w = w or 1404,
        h = h or 1872,
        tag = tag or "bb",
        bpp = 8,
        rects = {},
        texts = {},
        blits = {},
        free_count = 0,
        freed = false,
    }
    function bb:getWidth()
        return self.w
    end
    function bb:getHeight()
        return self.h
    end
    function bb:getBpp()
        return self.bpp
    end
    function bb:paintRect(x, y, rw, rh, color)
        self.rects[#self.rects + 1] = { x = x, y = y, w = rw, h = rh, color = color }
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        self.texts[#self.texts + 1] = {
            x = x, y = y, w = rw, h = rh, text = text, pt = pt, opts = opts,
        }
    end
    function bb:blitFrom(src, dx, dy, sx, sy, bw, bh)
        self.blits[#self.blits + 1] = {
            src = src, dx = dx, dy = dy, sx = sx, sy = sy, w = bw, h = bh,
        }
    end
    function bb:free()
        self.free_count = self.free_count + 1
        self.freed = true
        if type(free_log) == "table" then
            free_log[#free_log + 1] = "free:" .. tostring(self.tag)
        end
    end
    return bb
end

local function makeFakeUIManager()
    local now = 0
    local tasks = {}
    local ui = {
        shown = {},
        closed = {},
        dirty = {},
        broadcasts = {},
        schedule_calls = 0,
        unschedule_calls = 0,
    }

    -- Poison pill (INVARIANT §1.6): KOReader's UIManager:debounce MUST NEVER be called.
    function ui:debounce()
        error("FORBIDDEN: UIManager:debounce must never be called")
    end

    function ui:scheduleIn(delay, fn)
        self.schedule_calls = self.schedule_calls + 1
        tasks[#tasks + 1] = {
            run_at = now + delay,
            delay = delay,
            fn = fn,
            active = true,
        }
    end

    function ui:unschedule(fn)
        self.unschedule_calls = self.unschedule_calls + 1
        for i = 1, #tasks do
            if tasks[i].active and tasks[i].fn == fn then
                tasks[i].active = false
            end
        end
    end

    function ui:show(w)
        self.shown[#self.shown + 1] = w
    end

    function ui:close(w)
        self.closed[#self.closed + 1] = w
    end

    function ui:setDirty(w, mode, rect)
        self.dirty[#self.dirty + 1] = { widget = w, mode = mode, rect = rect }
    end

    function ui:broadcastEvent(ev)
        self.broadcasts[#self.broadcasts + 1] = ev
    end

    function ui:advance(dt)
        now = now + dt
        local guard = 0
        while guard < 100 do
            guard = guard + 1
            local next_idx = nil
            local next_at = math.huge
            for i = 1, #tasks do
                local t = tasks[i]
                if t.active and t.run_at <= (now + 1e-9) and t.run_at < next_at then
                    next_at = t.run_at
                    next_idx = i
                end
            end
            if not next_idx then
                break
            end
            local task = tasks[next_idx]
            task.active = false
            task.fn()
        end
    end

    function ui:activeTimerCount()
        local c = 0
        for i = 1, #tasks do
            if tasks[i].active then
                c = c + 1
            end
        end
        return c
    end

    return ui
end

local function makeMockDevice(is_color)
    local dev = {
        has_color_calls = 0,
        _is_color = is_color == true,
    }
    function dev:hasColorScreen()
        assert(self == dev, "Device:hasColorScreen() must be invoked with colon")
        self.has_color_calls = self.has_color_calls + 1
        return self._is_color
    end
    return dev
end

local function makeMockReaderSettings(initial_global, initial_series)
    local rs = {
        global = {},
        series = {},
        gen = 1,
        preset_calls = {},
        flush_calls = 0,
    }
    for k, v in pairs(StreamReader.DEFAULT_SETTINGS) do
        rs.global[k] = v
    end
    if type(initial_global) == "table" then
        for k, v in pairs(initial_global) do
            rs.global[k] = v
        end
    end
    if type(initial_series) == "table" then
        for sid, tbl in pairs(initial_series) do
            rs.series[sid] = {}
            for k, v in pairs(tbl) do
                rs.series[sid][k] = v
            end
        end
    end

    function rs:getEffective(series_id)
        local eff = {}
        local ov = {}
        for k, v in pairs(self.global) do
            eff[k] = v
        end
        if series_id and type(self.series[series_id]) == "table" then
            for k, v in pairs(self.series[series_id]) do
                eff[k] = v
                ov[k] = true
            end
        end
        return eff, ov
    end

    function rs:setSetting(scope, series_id, key, value)
        if scope == "series" and series_id then
            self.series[series_id] = self.series[series_id] or {}
            self.series[series_id][key] = value
        else
            self.global[key] = value
        end
        self.gen = self.gen + 1
    end

    function rs:clearSeriesKey(series_id, key)
        if series_id and type(self.series[series_id]) == "table" then
            self.series[series_id][key] = nil
        end
        self.gen = self.gen + 1
    end

    function rs:resetSeriesOverrides(series_id)
        if series_id then
            self.series[series_id] = {}
        end
        self.gen = self.gen + 1
    end

    function rs:applyLevelsPreset(scope, series_id, preset_name)
        self.preset_calls[#self.preset_calls + 1] = {
            scope = scope,
            series_id = series_id,
            preset = preset_name,
        }
        if preset_name == "eink_contrast" then
            self:setSetting(scope, series_id, "levels_enabled", true)
            self:setSetting(scope, series_id, "levels_black_point", 12)
            self:setSetting(scope, series_id, "levels_white_point", 88)
            self:setSetting(scope, series_id, "levels_gamma", 46)
        else
            self:setSetting(scope, series_id, "levels_enabled", false)
            self:setSetting(scope, series_id, "levels_black_point", 0)
            self:setSetting(scope, series_id, "levels_white_point", 100)
            self:setSetting(scope, series_id, "levels_gamma", 50)
        end
        return true
    end

    function rs:getRenderProfileGen()
        return self.gen
    end

    function rs:flushSyncNow()
        self.flush_calls = self.flush_calls + 1
    end

    return rs
end

local function makeMockPageSource(manifests_by_book, page_bytes_fn)
    local src = {
        manifest_calls = {},
        fetch_calls = {},
        cancel_calls = 0,
        close_calls = 0,
        locked_books = {},
        _seq = 0,
    }

    function src:getManifest(book_id, cb)
        self.manifest_calls[#self.manifest_calls + 1] = book_id
        if self.locked_books[book_id] then
            cb(false, "archive locked", { status = 423, archive_locked = true })
            return
        end
        local m = manifests_by_book[book_id]
        if not m then
            cb(false, "not_found", { status = 404 })
            return
        end
        cb(true, m, { status = 200 })
    end

    function src:fetchSlotBytes(book_id, slot_item, render_profile, cb)
        self._seq = self._seq + 1
        local tid = "t" .. tostring(self._seq)
        self.fetch_calls[#self.fetch_calls + 1] = {
            book_id = book_id,
            slot_item = slot_item,
            render_profile = render_profile,
        }
        if self.locked_books[book_id] then
            cb(false, nil, { status = 423, archive_locked = true }, "archive locked")
            return tid
        end
        local bytes, meta
        if type(page_bytes_fn) == "function" then
            bytes, meta = page_bytes_fn(book_id, slot_item, render_profile)
        else
            bytes = "\255\216\255\224FAKEJPEG_" .. tostring(book_id) .. "_P" .. tostring(slot_item.page)
            meta = {
                status = 200,
                headers = {},
                applied_ops = { cropped = false, filtered = false, fitted = false, dithered = false },
                low_bandwidth = false,
                archive_locked = false,
            }
        end
        cb(true, bytes, meta, nil)
        return tid
    end

    function src:cancelPrefetch(_task_id)
        self.cancel_calls = self.cancel_calls + 1
    end

    function src:isLocal()
        return false
    end

    function src:close()
        self.close_calls = self.close_calls + 1
    end

    return src
end

local function makeMockImagePipeline(opts)
    local options = type(opts) == "table" and opts or {}
    local allocated = {}
    local pipe = {
        allocated = allocated,
        decode_calls = {},
        probe_calls = 0,
    }

    function pipe.probeDimensions(bytes)
        pipe.probe_calls = pipe.probe_calls + 1
        if type(options.probe_fn) == "function" then
            return options.probe_fn(bytes)
        end
        return 1000, 1400, "jpeg"
    end

    function pipe.decodeAndTransform(bytes, dec_opts)
        pipe.decode_calls[#pipe.decode_calls + 1] = { bytes = bytes, opts = dec_opts }
        local w = (dec_opts and dec_opts.target_w) or 700
        local h = (dec_opts and dec_opts.target_h) or 1000
        local tag = "bb_" .. tostring(#allocated + 1)
        local bb = makeMockBlitbuffer(w, h, tag, options.event_log)
        allocated[#allocated + 1] = bb
        return bb, { width = w, height = h, bytes = options.fixed_bytes or (w * h) }, nil
    end

    return pipe
end

local function makeMockQuadrantZoom(event_log)
    local qz = {
        open_calls = {},
        next_calls = 0,
        prev_calls = 0,
        upgrade_calls = {},
        close_calls = 0,
        active = false,
        current_bb = nil,
    }

    function qz:openQuadrant(parent_bb, start_index, opts)
        self.active = true
        self.current_bb = parent_bb
        self.open_calls[#self.open_calls + 1] = {
            parent_bb = parent_bb,
            start_index = start_index,
            opts = opts,
        }
        if type(event_log) == "table" then
            event_log[#event_log + 1] = "zoom:open"
        end
    end

    function qz:nextQuadrant()
        self.next_calls = self.next_calls + 1
    end

    function qz:prevQuadrant()
        self.prev_calls = self.prev_calls + 1
    end

    function qz:upgradeToRaw(raw_bytes, orig_w, orig_h, opts)
        self.upgrade_calls[#self.upgrade_calls + 1] = {
            raw_bytes = raw_bytes,
            orig_w = orig_w,
            orig_h = orig_h,
            opts = opts,
        }
    end

    function qz:getCurrentBlitbuffer()
        return self.current_bb
    end

    function qz:close()
        self.active = false
        self.current_bb = nil
        self.close_calls = self.close_calls + 1
        if type(event_log) == "table" then
            event_log[#event_log + 1] = "zoom:close"
        end
    end

    return qz
end

local function makeMockSwipeGovernor()
    local gov = {
        sample_calls = 0,
        evaluate_calls = {},
        refresh_calls = {},
        cancel_calls = 0,
        reset_calls = 0,
    }
    function gov:sampleGrid24x32(_bb)
        self.sample_calls = self.sample_calls + 1
        return { 0.5 }
    end
    function gov:evaluateTurn(grid, policy)
        self.evaluate_calls[#self.evaluate_calls + 1] = { grid = grid, policy = policy }
        return { need_full_refresh = false, reason = "ok" }
    end
    function gov:performTurnRefresh(opts)
        self.refresh_calls[#self.refresh_calls + 1] = opts
    end
    function gov:cancelPendingSwipe()
        self.cancel_calls = self.cancel_calls + 1
    end
    function gov:resetGhosting()
        self.reset_calls = self.reset_calls + 1
    end
    return gov
end

local function makeMockApiClient()
    local api = {
        progress_patches = {},
        unlock_calls = {},
        cover_uploads = {},
        page_request_calls = 0,
        patch_should_succeed = true,
        unlock_should_succeed = true,
    }

    -- Poison pill: MangaReader must fetch page images via PageDataSource, NEVER directly via ApiClient!
    function api:buildPageRequest()
        self.page_request_calls = self.page_request_calls + 1
        error("FORBIDDEN: MangaReader must consume PageDataSource instead of direct HTTP")
    end

    function api:patchReadProgress(book_id, payload, cb)
        self.progress_patches[#self.progress_patches + 1] = {
            book_id = book_id,
            payload = payload,
        }
        if type(cb) == "function" then
            cb(self.patch_should_succeed, {}, { status = self.patch_should_succeed and 204 or 500 })
        end
    end

    function api:unlockBookArchive(book_id, password, cb)
        self.unlock_calls[#self.unlock_calls + 1] = {
            book_id = book_id,
            password = password,
        }
        if type(cb) == "function" then
            cb(self.unlock_should_succeed, { unlocked = self.unlock_should_succeed }, {
                status = self.unlock_should_succeed and 200 or 403,
            })
        end
    end

    function api:uploadBookCover(book_id, image_bytes, filename, mime_type, cb)
        self.cover_uploads[#self.cover_uploads + 1] = {
            book_id = book_id,
            bytes = image_bytes,
            filename = filename,
            mime_type = mime_type,
        }
        if type(cb) == "function" then
            cb(true, { ok = true }, { status = 200 })
        end
    end

    return api
end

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

-- ============================================================================
-- 3. MangaReader Zoom Upscaling, CAS Outbox, Transcode Fallback, Cover & Wi-Fi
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
