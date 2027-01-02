--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Offline unit & integration tests for `reader/reader_chrome.lua` and
`reader/reader_drawer_blocks.lua`:
- 5 tap-zone schemes + automatic RTL mirroring + 4 inversions & rect alignment.
- Top bar without web button, RTL-mirrored jump bar, 5-button bottom bar +
  `ShowFlDialog` long-press, page badge formatting, admin-gated 5-item
  long-press menu, and 5s wireframe tap guide (never `debounce`).
- Encrypted archive 423 unlock dialog with immediate plaintext password clearing.
- 3-Tab zero-scroll `MonoBottomSheet` settings drawer with scope switching,
  color-screen-only grayscale gating & zero-empty-row `getFocusLayout`.
- Dual-arg `(arg, ges)` / direct `(ges)` gestures on all 4 drawer block types,
  defaults (`show_page_number=false`, `every_1`, `分段刷新`), and loading/error
  status panels without blocking chrome bars.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local lfs = require("lfs")
local Theme = require("ui.theme")
local Storage = require("storage")
local StreamReader = require("reader.stream_reader")
local ReaderChrome = require("reader.reader_chrome")

-- ============================================================================
-- Test Doubles (Mock Blitbuffer, Fake Scheduler, Fake Settings/Source/Pipeline)
-- ============================================================================

local function makeTempDir(prefix)
    local base = "/tmp/" .. (prefix or "ma_chrome_spec") .. "_" .. tostring(os.time()) .. "_"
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
        patch_should_succeed = true,
        unlock_should_succeed = true,
    }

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

    return api
end

local function assertZeroEmptyFocusRows(layout)
    assert.is_table(layout)
    assert.is_true(#layout > 0, "focus layout should have at least one row")
    for r = 1, #layout do
        assert.is_table(layout[r], "focus row must be a table")
        assert.is_true(#layout[r] > 0, "focus row #" .. tostring(r) .. " must NEVER be empty")
    end
end

-- ============================================================================
-- 1. Tap-Zone Schemes, RTL Mirroring, 4 Inversions & Guide Rect Alignment
-- ============================================================================

describe("StreamReader.resolveTapAction (5 schemes + RTL mirroring + 4 inversions)", function()
    it("handles default_lr with LTR, RTL auto-mirror, and horizontal/vertical/both invert", function()
        -- LTR, none
        assert.are.equal("prev", StreamReader.resolveTapAction(0.1, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.9, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "ltr", tap_zone_invert = "none",
        }))

        -- RTL auto-mirrors left <-> right (left tap advances manga page!)
        assert.are.equal("next", StreamReader.resolveTapAction(0.1, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "default_rtl", tap_zone_invert = "none",
        }))
        assert.are.equal("prev", StreamReader.resolveTapAction(0.9, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "rtl", tap_zone_invert = "none",
        }))

        -- RTL + horizontal invert cancels horizontal mirror
        assert.are.equal("prev", StreamReader.resolveTapAction(0.1, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "rtl", tap_zone_invert = "horizontal",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.9, 0.5, {
            tap_zone_scheme = "default_lr", reading_mode = "rtl", tap_zone_invert = "both",
        }))
    end)

    it("handles kindle, l_shape, edge, and off schemes across RTL and inversions", function()
        -- Kindle LTR: top menu, left narrow prev, main next
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.1, {
            tap_zone_scheme = "kindle", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("prev", StreamReader.resolveTapAction(0.1, 0.5, {
            tap_zone_scheme = "kindle", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.6, 0.5, {
            tap_zone_scheme = "kindle", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        -- Kindle vertical invert moves menu to bottom
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.9, {
            tap_zone_scheme = "kindle", reading_mode = "ltr", tap_zone_invert = "vertical",
        }))
        -- Kindle RTL + both invert: menu bottom, left next, right prev
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.9, {
            tap_zone_scheme = "kindle", reading_mode = "rtl", tap_zone_invert = "both",
        }))
        assert.are.equal("prev", StreamReader.resolveTapAction(0.1, 0.4, {
            tap_zone_scheme = "kindle", reading_mode = "rtl", tap_zone_invert = "both",
        }))

        -- L-shape LTR vs RTL vs vertical
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.5, {
            tap_zone_scheme = "l_shape", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("prev", StreamReader.resolveTapAction(0.1, 0.1, {
            tap_zone_scheme = "l_shape", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.5, 0.85, {
            tap_zone_scheme = "l_shape", reading_mode = "ltr", tap_zone_invert = "none",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.1, 0.1, {
            tap_zone_scheme = "l_shape", reading_mode = "rtl", tap_zone_invert = "none",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.5, 0.1, {
            tap_zone_scheme = "l_shape", reading_mode = "ltr", tap_zone_invert = "vertical",
        }))

        -- Edge scheme
        assert.are.equal("prev", StreamReader.resolveTapAction(0.05, 0.5, {
            tap_zone_scheme = "edge", reading_mode = "ltr",
        }))
        assert.are.equal("next", StreamReader.resolveTapAction(0.95, 0.5, {
            tap_zone_scheme = "edge", reading_mode = "ltr",
        }))
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.5, {
            tap_zone_scheme = "edge", reading_mode = "ltr",
        }))
        assert.are.equal("none", StreamReader.resolveTapAction(0.5, 0.05, {
            tap_zone_scheme = "edge", reading_mode = "ltr",
        }))

        -- Off scheme: only center opens menu, edges return none
        assert.are.equal("menu", StreamReader.resolveTapAction(0.5, 0.5, {
            tap_zone_scheme = "off", reading_mode = "rtl", tap_zone_invert = "both",
        }))
        assert.are.equal("none", StreamReader.resolveTapAction(0.1, 0.5, {
            tap_zone_scheme = "off", reading_mode = "rtl",
        }))
        assert.are.equal("none", StreamReader.resolveTapAction(0.9, 0.5, {
            tap_zone_scheme = "off", reading_mode = "ltr",
        }))
    end)

    it("aligns getTapZoneRects centers with resolveTapAction across all 5 schemes", function()
        local schemes = { "default_lr", "kindle", "l_shape", "edge", "off" }
        local inverts = { "none", "horizontal", "vertical", "both" }
        for s = 1, #schemes do
            for iv = 1, #inverts do
                local cfg = {
                    tap_zone_scheme = schemes[s],
                    reading_mode = "default_rtl",
                    tap_zone_invert = inverts[iv],
                }
                local rects = StreamReader.getTapZoneRects(cfg)
                assert.is_true(#rects >= 1)
                for i = 1, #rects do
                    local r = rects[i]
                    local cx = r.x + r.w * 0.5
                    local cy = r.y + r.h * 0.5
                    assert.are.equal(r.action, StreamReader.resolveTapAction(cx, cy, cfg))
                end
            end
        end
    end)
end)

-- ============================================================================
-- 2. ReaderChrome UI, RTL Jump Bar, 5-Button Bar, Overlays & 3-Tab Drawer
-- ============================================================================

describe("ReaderChrome bars, menus, tap guide, overlays & 3-Tab zero-scroll settings drawer", function()
    it("handles 423 encrypted archive unlock dialog, clears plaintext password, and reloads manifest", function()
        local tmp_dir = makeTempDir("ma_chrome_unlock")
        local ok_test, err_test = pcall(function()
            local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings" }
            Storage.ensureZones(storage_opts)

            local ui = makeFakeUIManager()
            local rs = makeMockReaderSettings()
            local api = makeMockApiClient()
            local pipe = makeMockImagePipeline()
            local src = makeMockPageSource({
                locked1 = {
                    book_id = "locked1",
                    total_pages = 2,
                    pages = {
                        { number = 1, width = 1000, height = 1400 },
                        { number = 2, width = 1000, height = 1400 },
                    },
                },
            })
            src.locked_books.locked1 = true

            local reader = StreamReader.new({
                book = { id = "locked1", title = "Secret Vol" },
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
            assert.is_true(reader._archive_locked)
            assert.is_table(reader.chrome.active_unlock_dialog)

            -- Simulate server unlocking when password is submitted
            local orig_unlock = api.unlockBookArchive
            function api:unlockBookArchive(book_id, password, cb)
                src.locked_books[book_id] = nil
                return orig_unlock(self, book_id, password, cb)
            end

            local dlg = reader.chrome.active_unlock_dialog
            dlg:submit("demo-pass-123")

            assert.are.equal(1, #api.unlock_calls)
            assert.are.equal("locked1", api.unlock_calls[1].book_id)
            assert.are.equal("demo-pass-123", api.unlock_calls[1].password)
            -- Plaintext password cleared in dialog immediately (INVARIANT §1.5)
            assert.are.equal("", dlg:getInputText())
            -- Manifest automatically reloaded!
            assert.is_false(reader._archive_locked)
            assert.are.equal(2, reader:getTotalPages())
            assert.are.equal(1, reader:getCurrentSlot().progress_page)

            reader:onCloseWidget()
        end)
        removeDirRecursive(tmp_dir)
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("mirrors slider-free jump bar in RTL vs LTR and omits web reader button on top bar", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "ltr" })
        local src = makeMockPageSource({
            b1 = {
                book_id = "b1",
                total_pages = 20,
                pages = { { number = 1, width = 1000, height = 1400 } },
            },
        })
        local pipe = makeMockImagePipeline()
        local books = {
            { id = "b0", title = "Vol 0", seriesId = "s1", seriesTitle = "SeriesA" },
            { id = "b1", title = "Vol 1", seriesId = "s1", seriesTitle = "SeriesA" },
            { id = "b2", title = "Vol 2", seriesId = "s1", seriesTitle = "SeriesA" },
        }

        local reader = StreamReader.new({
            book = books[2],
            books = books,
            book_index = 2,
            series = { id = "s1", title = "SeriesA" },
            page_source = src,
            image_pipeline = pipe,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            device = makeMockDevice(false),
        })
        reader:open()
        local chrome = reader.chrome

        -- Top bar: "SeriesA · Vol 1", compact page-favorite toggle, and ZERO web reader button
        assert.are.equal("SeriesA · Vol 1", chrome.top_bar.title)
        assert.are.equal(1, #chrome.top_bar.right_buttons)
        assert.are.equal("page_favorite", chrome.top_bar.right_buttons[1].id)
        assert.is_nil(tostring(chrome.top_bar.right_buttons[1].text or ""):lower():find("web", 1, true))

        -- LTR jump bar order: [上一卷] [-1] [第 X / Y 页] [+1] [下一卷]
        local ltr_btns = chrome:getJumpBarButtons()
        assert.are.equal(5, #ltr_btns)
        assert.are.equal("prev_vol", ltr_btns[1].id)
        assert.are.equal("step_prev", ltr_btns[2].id)
        assert.are.equal("page_indicator", ltr_btns[3].id)
        assert.are.equal("step_next", ltr_btns[4].id)
        assert.are.equal("next_vol", ltr_btns[5].id)

        -- RTL auto-mirrored order: [下一卷] [+1] [第 X / Y 页] [-1] [上一卷]
        rs:setSetting("global", nil, "reading_mode", "default_rtl")
        chrome:syncFromReader()
        local rtl_btns = chrome:getJumpBarButtons()
        assert.are.equal(5, #rtl_btns)
        assert.are.equal("next_vol", rtl_btns[1].id)
        assert.are.equal("step_next", rtl_btns[2].id)
        assert.are.equal("page_indicator", rtl_btns[3].id)
        assert.are.equal("step_prev", rtl_btns[4].id)
        assert.are.equal("prev_vol", rtl_btns[5].id)

        -- Page badge formatting covers single, split, strip & dual
        assert.are.equal("12 / 180", ReaderChrome.formatPageBadge({ label = "12" }, 180))
        assert.are.equal("12① / 180", ReaderChrome.formatPageBadge({ label = "12①" }, 180))
        assert.are.equal("12(1/3) / 180", ReaderChrome.formatPageBadge({ label = "12(1/3)" }, 180))
        assert.are.equal("12-13 / 180", ReaderChrome.formatPageBadge({ label = "12-13" }, 180))

        reader:onCloseWidget()
    end)

    it("provides 5 bottom action buttons with ShowFlDialog long-press and admin-gated 5-item page menu", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local chrome_user = ReaderChrome.new({
            reader_settings = rs,
            is_admin = false,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
            device = makeMockDevice(false),
        })

        -- Bottom 5 action buttons
        local act = chrome_user:getActionBarButtons()
        assert.are.equal(5, #act)
        assert.are.equal("reading_mode", act[1].id)
        assert.are.equal("rotation", act[2].id)
        assert.are.equal("auto_crop", act[3].id)
        assert.are.equal("zoom_hd", act[4].id)
        assert.are.equal("settings", act[5].id)

        -- Paint bars & long-press bottom settings action button -> broadcasts ShowFlDialog!
        chrome_user:showBars()
        local bb = makeMockBlitbuffer(1072, 1448, "screen")
        chrome_user:paintTo(bb, 0, 0)
        local painted_act = chrome_user:getActionBarButtons()
        local btn5_rect = painted_act[5].dimen
        local handled = chrome_user:handleHold({
            pos = { x = btn5_rect.x + 5, y = btn5_rect.y + 5 },
        })
        assert.is_true(handled)
        assert.are.equal(1, #ui.broadcasts)
        assert.is_true(
            ui.broadcasts[1].name == "ShowFlDialog" or ui.broadcasts[1].handler == "onShowFlDialog"
        )

        -- Long-press page menu: non-admin gets 4 items (no set_cover); admin gets all 5 items
        local user_items = chrome_user:buildLongPressMenuItems({ is_admin = false })
        assert.are.equal(4, #user_items)
        for i = 1, #user_items do
            assert.are_not.equal("set_cover", user_items[i].id)
        end

        local admin_items = chrome_user:buildLongPressMenuItems({ is_admin = true })
        assert.are.equal(5, #admin_items)
        assert.are.equal("set_cover", admin_items[5].id)

        -- 5-second tap-zone wireframe guide auto-dismisses via scheduleIn (never debounce)
        chrome_user:showTapZoneGuide()
        assert.is_true(chrome_user:isTapZoneGuideVisible())
        ui:advance(4.5)
        assert.is_true(chrome_user:isTapZoneGuideVisible())
        ui:advance(1.0)
        assert.is_false(chrome_user:isTapZoneGuideVisible())

        chrome_user:onCloseWidget()
    end)

    it("builds zero-scroll 3-Tab settings drawer with scope switch, color-screen grayscale gating & zero empty focus rows", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({}, { s1 = { auto_crop = true } })
        local bw_dev = makeMockDevice(false)
        local color_dev = makeMockDevice(true)

        local stub_reader = {
            getSeriesId = function() return "s1" end,
            getSeriesTitle = function() return "DemoSeries" end,
            getBookTitle = function() return "Vol 1" end,
            getScreenMetrics = function() return { w = 600, h = 800, dpi = 212, is_landscape = false } end,
            getEffectiveSettings = function() return rs:getEffective("s1") end,
            onSettingsChanged = function() end,
        }

        local chrome_bw = ReaderChrome.new({
            reader = stub_reader,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 600, h = 800, dpi = 212 },
            device = bw_dev,
        })

        local sheet = chrome_bw:openSettingsDrawer()
        -- 2 pinned rows: 3-Tab bar + scope bar
        assert.are.equal(2, #sheet.pinned_blocks)
        -- Tab 0 (阅读模式): 15 items, paginated into multiple pages on 600x800 screen with zero scroll
        assert.are.equal(15, #sheet.blocks)
        assert.is_true(sheet:getPageCount() >= 2)
        -- Verify NO continuous webtoon in READING_MODE_OPTIONS
        assert.are.equal(4, #ReaderChrome.READING_MODE_OPTIONS)
        for i = 1, #ReaderChrome.READING_MODE_OPTIONS do
            assert.is_nil(ReaderChrome.READING_MODE_OPTIONS[i].value:find("webtoon", 1, true))
        end

        -- Verify ZERO empty focus rows across ALL pages of Tab 0
        for p = 1, sheet:getPageCount() do
            sheet:setPage(p)
            assertZeroEmptyFocusRows(sheet:getFocusLayout())
        end

        -- Switch to Tab 1 (常规): 7 items including ShowFlDialog button, zero pruned items
        chrome_bw:selectSettingsTab(ReaderChrome.TAB_GENERAL)
        assert.are.equal(7, #sheet.blocks)
        for p = 1, sheet:getPageCount() do
            sheet:setPage(p)
            assertZeroEmptyFocusRows(sheet:getFocusLayout())
        end
        -- Clicking native frontlight button broadcasts ShowFlDialog
        local fl_block = sheet.blocks[7]
        fl_block.buttons[1]:onTap()
        assert.are.equal(1, #ui.broadcasts)
        assert.is_true(
            ui.broadcasts[1].name == "ShowFlDialog" or ui.broadcasts[1].handler == "onShowFlDialog"
        )

        -- Switch to Tab 2 (色彩滤镜) on B&W device: 6 blocks (NO grayscale_mode!)
        chrome_bw:selectSettingsTab(ReaderChrome.TAB_COLOR_FILTER)
        assert.are.equal(6, #sheet.blocks)
        assert.is_true(bw_dev.has_color_calls >= 1)
        for i = 1, #sheet.blocks do
            assert.are_not.equal("grayscale_mode", sheet.blocks[i].key)
        end
        for p = 1, sheet:getPageCount() do
            sheet:setPage(p)
            assertZeroEmptyFocusRows(sheet:getFocusLayout())
        end

        -- Test levels preset button (墨水屏净底强对比 12/88/46)
        sheet.blocks[1].buttons[2]:onTap()
        assert.are.equal(1, #rs.preset_calls)
        assert.are.equal("eink_contrast", rs.preset_calls[1].preset)
        assert.are.equal("series", rs.preset_calls[1].scope)
        local eff_after = rs:getEffective("s1")
        assert.is_true(eff_after.levels_enabled)
        assert.are.equal(12, eff_after.levels_black_point)
        assert.are.equal(88, eff_after.levels_white_point)
        assert.are.equal(46, eff_after.levels_gamma)

        -- Switch scope to global, verify scope state and resetSeriesOverrides
        chrome_bw:setSettingsScope("global")
        assert.are.equal("global", chrome_bw:getSettingsScope())
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        chrome_bw:setSettingsScope("series")
        -- Reset all series overrides button (3rd button on pinned scope bar)
        local scope_row = sheet.pinned_blocks[2]
        assert.is_true(scope_row.buttons[3].enabled)
        scope_row.buttons[3]:onTap()
        local ov_reset = select(2, rs:getEffective("s1"))
        assert.is_nil(ov_reset.auto_crop)
        assert.is_nil(ov_reset.levels_enabled)
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        chrome_bw:onCloseWidget()

        -- Color e-ink device: Tab 2 MUST include grayscale_mode (7 blocks total)
        local chrome_color = ReaderChrome.new({
            reader = stub_reader,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
            device = color_dev,
        })
        local color_sheet = chrome_color:openSettingsDrawer({ tab = ReaderChrome.TAB_COLOR_FILTER })
        assert.are.equal(7, #color_sheet.blocks)
        assert.are.equal("grayscale_mode", color_sheet.blocks[7].key)
        assert.is_true(color_dev.has_color_calls >= 1)
        for p = 1, color_sheet:getPageCount() do
            color_sheet:setPage(p)
            assertZeroEmptyFocusRows(color_sheet:getFocusLayout())
        end
        chrome_color:onCloseWidget()
    end)

    it("supports dual-arg (args, ges) and direct (ges) gestures with absolute coords on all Chrome blocks and MangaReader", function()
        local bb = makeMockBlitbuffer(1000, 1400, "screen")
        local ox, oy = 40, 320

        -- 1. ButtonRowBlock: dual-arg onTapSelect(nil, ges), direct onTap(ges), and onHoldSelect(nil, ges)
        local b1_taps, b2_taps, b2_holds = 0, 0, 0
        local row_blk = ReaderChrome.ButtonRowBlock:new{
            width = 500,
            buttons = {
                Theme.MonoButton:new{ text = "A", callback = function() b1_taps = b1_taps + 1 end },
                Theme.MonoButton:new{
                    text = "B",
                    callback = function() b2_taps = b2_taps + 1 end,
                    hold_callback = function() b2_holds = b2_holds + 1 end,
                },
            },
        }
        assert.is_table(row_blk._ordered_touch_zones)
        row_blk:paintTo(bb, ox, oy)
        assert.are.equal(ox, row_blk.dimen.x)
        assert.are.equal(oy, row_blk.dimen.y)
        local b1_d = row_blk.buttons[1].dimen
        local b2_d = row_blk.buttons[2].dimen
        assert.is_true(b1_d.x >= ox and b1_d.y >= oy)
        assert.is_true(row_blk:onTapSelect(nil, { pos = { x = b1_d.x + 4, y = b1_d.y + 4 } }))
        assert.is_true(row_blk:onTap({ pos = { x = b2_d.x + 4, y = b2_d.y + 4 } }))
        assert.is_true(row_blk:onHoldSelect(nil, { pos = { x = b2_d.x + 4, y = b2_d.y + 4 } }))
        assert.are.equal(1, b1_taps)
        assert.are.equal(1, b2_taps)
        assert.are.equal(1, b2_holds)

        -- 2. SettingOptionBlock: value tap + reset tap via (args, ges) and (ges)
        local opt_chosen, opt_reset = 0, 0
        local opt_blk = ReaderChrome.SettingOptionBlock:new{
            title = "Mode",
            value_label = "RTL",
            show_reset = true,
            width = 500,
            on_choose = function() opt_chosen = opt_chosen + 1 end,
            on_reset = function() opt_reset = opt_reset + 1 end,
        }
        assert.is_table(opt_blk._ordered_touch_zones)
        opt_blk:paintTo(bb, ox, oy + 80)
        local opt_val_d = opt_blk.value_button.dimen
        local opt_rst_d = opt_blk.reset_button.dimen
        assert.is_true(opt_blk:onTapSelect(nil, { pos = { x = opt_val_d.x + 4, y = opt_val_d.y + 4 } }))
        assert.is_true(opt_blk:onTap({ pos = { x = opt_rst_d.x + 4, y = opt_rst_d.y + 4 } }))
        assert.are.equal(1, opt_chosen)
        assert.are.equal(1, opt_reset)

        -- 3. SettingToggleBlock: toggle tap + reset tap via (args, ges)
        local tog_vals, tog_reset = {}, 0
        local tog_blk = ReaderChrome.SettingToggleBlock:new{
            title = "AutoCrop",
            value = false,
            show_reset = true,
            width = 500,
            on_toggle = function(v) tog_vals[#tog_vals + 1] = v end,
            on_reset = function() tog_reset = tog_reset + 1 end,
        }
        assert.is_table(tog_blk._ordered_touch_zones)
        tog_blk:paintTo(bb, ox, oy + 160)
        local td = tog_blk.toggle.dimen
        local trd = tog_blk.reset_button.dimen
        assert.is_true(tog_blk:onTapSelect(nil, { pos = { x = td.x + 4, y = td.y + 4 } }))
        assert.is_true(tog_blk:onTapSelect(nil, { pos = { x = trd.x + 4, y = trd.y + 4 } }))
        assert.are.same({ true }, tog_vals)
        assert.are.equal(1, tog_reset)

        -- 4. SettingStepperBlock: increment + decrement + reset via (args, ges)
        local step_vals, step_reset = {}, 0
        local step_blk = ReaderChrome.SettingStepperBlock:new{
            title = "Black",
            value = 10,
            min = 0,
            max = 95,
            step = 2,
            show_reset = true,
            width = 500,
            on_change = function(v) step_vals[#step_vals + 1] = v end,
            on_reset = function() step_reset = step_reset + 1 end,
        }
        assert.is_table(step_blk._ordered_touch_zones)
        step_blk:paintTo(bb, ox, oy + 240)
        local inc_d = step_blk.stepper.inc_button.dimen
        local dec_d = step_blk.stepper.dec_button.dimen
        local srd = step_blk.reset_button.dimen
        assert.is_true(step_blk:onTapSelect(nil, { pos = { x = inc_d.x + 4, y = inc_d.y + 4 } }))
        assert.is_true(step_blk:onTap({ pos = { x = dec_d.x + 4, y = dec_d.y + 4 } }))
        assert.is_true(step_blk:onTapSelect(nil, { pos = { x = srd.x + 4, y = srd.y + 4 } }))
        assert.are.same({ 12, 10 }, step_vals)
        assert.are.equal(1, step_reset)

        -- 5. Chrome top/jump/action bars + MangaReader _ordered_touch_zones & dual-arg gesture dispatch
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl" })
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
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
        })
        assert.is_table(reader._ordered_touch_zones)
        reader:open()
        reader.chrome:showBars()
        reader:paintTo(bb, 0, 0)

        -- Dual-arg onTapSelect(nil, ges) on Chrome bottom jump bar "+1" advances page 1 -> 2
        local j_btns = reader.chrome:getJumpBarButtons()
        local plus_btn = nil
        for i = 1, #j_btns do
            if j_btns[i].id == "step_next" then
                plus_btn = j_btns[i]
                break
            end
        end
        assert.is_not_nil(plus_btn)
        assert.is_true(reader.chrome:onTapSelect(nil, { pos = { x = plus_btn.dimen.x + 4, y = plus_btn.dimen.y + 4 } }))
        assert.are.equal(2, reader:getCurrentSlot().progress_page)

        -- Dual-arg onHoldSelect(nil, ges) on Chrome settings action button broadcasts ShowFlDialog
        local act_btn = reader.chrome:getActionBarButtons()[5]
        assert.is_true(reader.chrome:onHoldSelect(nil, { pos = { x = act_btn.dimen.x + 4, y = act_btn.dimen.y + 4 } }))
        assert.are.equal(1, #ui.broadcasts)

        reader:onCloseWidget()
    end)

    it("uses new defaults (show_page_number=false, every_1, swipe off, 分段刷新) and passes fit_max_w/h", function()
        assert.is_false(StreamReader.DEFAULT_SETTINGS.show_page_number)
        assert.are.equal("every_1", StreamReader.DEFAULT_SETTINGS.full_refresh_policy)
        assert.are.equal("off", StreamReader.DEFAULT_SETTINGS.swipe_animation)
        assert.is_true(StreamReader.DEFAULT_SETTINGS.lockscreen_manga_cover)
        assert.is_true(StreamReader.DEFAULT_SETTINGS.keep_wifi_alive)

        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local pipe = makeMockImagePipeline()
        local gov = makeMockSwipeGovernor()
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

        local reader = StreamReader.new({
            book = { id = "b1", title = "Vol 1", seriesId = "s1" },
            page_source = src,
            image_pipeline = pipe,
            swipe_governor = gov,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            device = makeMockDevice(false),
        })
        reader:open()

        -- Default single-page requests bypass_low_bw=true and passes fit_max_w/h + scale_type.
        assert.is_true(src.fetch_calls[1].render_profile.bypass_low_bw)
        assert.are.equal(1404, pipe.decode_calls[1].opts.fit_max_w)
        assert.are.equal(1872, pipe.decode_calls[1].opts.fit_max_h)
        assert.are.equal("fit_screen", pipe.decode_calls[1].opts.scale_type)
        assert.are.equal("every_1", gov.evaluate_calls[1].policy)
        assert.are.equal("off", gov.refresh_calls[1].swipe_mode)

        -- Page badge MUST stay hidden by default when show_page_number == false.
        local bb = makeMockBlitbuffer(1404, 1872, "screen")
        reader:paintTo(bb, 0, 0)
        assert.is_nil(reader.chrome._last_page_badge)

        -- Oversized single-axis blit (e.g. fit_height) respects zoom_start (RTL auto -> right edge, center -> mid).
        local wide_bb = makeMockBlitbuffer(2400, 1872, "wide_fit_h")
        local placed_rtl = reader:_blitCentered(bb, wide_bb, 0, 0, 1404, 1872, "center", "right", "top")
        assert.are.equal(2400 - 1404, placed_rtl.sx)
        assert.are.equal(0, placed_rtl.sy)
        local placed_ctr = reader:_blitCentered(bb, wide_bb, 0, 0, 1404, 1872, "center", "center", "center")
        assert.are.equal(math.floor((2400 - 1404) / 2), placed_ctr.sx)

        -- ReaderChrome Tab 1 menu item MUST be named "分段刷新" (not "丝滑无闪扫页").
        local tab1_blocks = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_GENERAL, 600)
        local found_new_label = false
        for i = 1, #tab1_blocks do
            assert.are_not.equal("丝滑无闪扫页", tab1_blocks[i].title)
            if tab1_blocks[i].key == "swipe_animation" then
                assert.are.equal("分段刷新", tab1_blocks[i].title)
                found_new_label = true
            end
        end
        assert.is_true(found_new_label)

        reader:onCloseWidget()
    end)

    it("renders loading box & sanitized dual-button error panel with tap/key actions without blocking chrome menu", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings()
        local reconnect_calls = 0
        local mock_hw = {
            runWhenConnected = function(cb)
                reconnect_calls = reconnect_calls + 1
                cb()
            end,
        }

        local mode = "defer"
        local deferred_cb = nil
        local src = {
            getManifest = function(_self, bid, cb)
                cb(true, {
                    book_id = bid,
                    total_pages = 3,
                    pages = {
                        { number = 1, width = 1000, height = 1400 },
                        { number = 2, width = 1000, height = 1400 },
                        { number = 3, width = 1000, height = 1400 },
                    },
                })
            end,
            fetchSlotBytes = function(_self, _bid, slot_item, _profile, cb)
                if mode == "defer" then
                    deferred_cb = cb
                elseif mode == "fail" then
                    cb(false, nil, { status = 500 },
                        "HTTP 500 from http://192.168.1.100:8080/api X-API-Key: demo_secret_token")
                else
                    cb(true, "\255\216\255\224OKJPEG_" .. tostring(slot_item.page), { status = 200 }, nil)
                end
            end,
            cancelPrefetch = function() end,
        }

        local closed_called = false
        local reader = StreamReader.new({
            book = { id = "b_ui", title = "Vol 1" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            http_worker = mock_hw,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
            on_close = function()
                closed_called = true
            end,
        })

        -- 1. Deferred fetch -> loading state paints loading box (never silent white screen).
        reader:open()
        assert.are.equal("loading", reader._slot_load_state)
        local screen_load = makeMockBlitbuffer(1072, 1448, "screen_load")
        reader:paintTo(screen_load, 0, 0)
        assert.are.equal("status_loading", reader._last_paint_layout.kind)
        assert.is_truthy(reader._last_paint_layout.text:find("1 / 3", 1, true))

        -- 2. Non-network HTTP 500 error -> error panel with sanitized summary & 2 clickable buttons.
        mode = "fail"
        deferred_cb(false, nil, { status = 500 },
            "HTTP 500 from http://192.168.1.100:8080/api X-API-Key: demo_secret_token")
        assert.are.equal("error", reader._slot_load_state)
        assert.is_nil(reader._slot_error_msg:find("192.168.1.100", 1, true))
        assert.is_nil(reader._slot_error_msg:find("demo_secret_token", 1, true))

        local screen_err = makeMockBlitbuffer(1072, 1448, "screen_err")
        reader:paintTo(screen_err, 0, 0)
        assert.are.equal("status_error", reader._last_paint_layout.kind)
        assert.is_table(reader._error_panel_buttons)
        local retry_d = reader._error_panel_buttons.retry.dimen
        local back_d = reader._error_panel_buttons.back.dimen
        assert.is_true(retry_d.w > 0 and retry_d.h > 0)
        assert.is_true(back_d.w > 0 and back_d.h > 0)

        -- 3. Tapping outside the panel in center zone STILL opens top/bottom chrome bars!
        reader:onTapReader(nil, { pos = { x = 536, y = 120 } })
        assert.is_true(reader.chrome:isBarsVisible())
        reader.chrome:hideBars()

        -- 4. Tapping [重连 Wi-Fi 并重试] runs runWhenConnected and reloads page to ready!
        mode = "ok"
        reader:onTapReader(nil, { pos = { x = retry_d.x + 10, y = retry_d.y + 10 } })
        assert.are.equal(1, reconnect_calls)
        assert.is_true(reader:isCurrentSlotReady())
        assert.are.equal("ready", reader._slot_load_state)

        -- 5. Fail again on uncached page 3 -> keyboard focus Left/Right + Press on [返回书架] closes reader!
        reader:_clearRawCache()
        mode = "fail"
        reader:goToSlot(3)
        assert.are.equal("error", reader._slot_load_state)
        reader:paintTo(makeMockBlitbuffer(1072, 1448, "screen_err2"), 0, 0)
        assert.are.equal(1, reader._error_panel_focus_idx)
        assert.is_true(reader:onKeyPress("Right"))
        assert.are.equal(2, reader._error_panel_focus_idx)
        assert.is_true(reader:onKeyPress("Press"))
        assert.is_true(reader._closed)
        assert.is_true(closed_called)
    end)

    it("handles real RemotePageSource 4-arg manifest errors (423 unlock, 404/500 no reconnect) (B-P1-1)", function()
        local ApiClient = require("api_client")
        local PageSource = require("reader.page_source")

        local function runManifestCase(http_res)
            local ui = makeFakeUIManager()
            local reconnects = 0
            local pool = {
                enqueue = function(_self, _req, on_done)
                    on_done(http_res)
                    return 1
                end,
                cancel = function() return true end,
            }
            local client = ApiClient.new({
                server_url = "https://manga.example.com",
                api_key = "test-key",
                pool = pool,
            })
            local real_src = PageSource.RemotePageSource.new(client)
            local reader = StreamReader.new({
                book = { id = "bk-real", title = "RealSrc" },
                page_source = real_src,
                image_pipeline = makeMockImagePipeline(),
                reader_settings = makeMockReaderSettings({ keep_wifi_alive = false }),
                api_client = client,
                http_worker = {
                    runWhenConnected = function(cb)
                        reconnects = reconnects + 1
                        cb()
                    end,
                },
                ui_manager = ui,
                screen = { w = 1072, h = 1448, dpi = 300 },
            })
            reader:open()
            return reader, reconnects
        end

        -- 1. HTTP 423 -> opens unlock dialog, zero Wi-Fi reconnects!
        local r423, rec423 = runManifestCase({
            ok = false, status = 423, headers = { ["content-type"] = "application/json" },
            body = "{\"code\":\"ARCHIVE_LOCKED\"}",
        })
        assert.is_true(r423._archive_locked)
        assert.is_table(r423.chrome.active_unlock_dialog)
        assert.are.equal(0, rec423)
        r423:onCloseWidget()

        -- 2. HTTP 404 -> immediate error panel, zero Wi-Fi reconnects!
        local r404, rec404 = runManifestCase({
            ok = false, status = 404, headers = {}, body = "Not Found",
        })
        assert.are.equal("error", r404._slot_load_state)
        assert.are.equal(0, rec404)
        r404:onCloseWidget()

        -- 3. HTTP 500 -> immediate error panel, zero Wi-Fi reconnects!
        local r500, rec500 = runManifestCase({
            ok = false, status = 500, headers = {}, body = "Internal Error",
        })
        assert.are.equal("error", r500._slot_load_state)
        assert.are.equal(0, rec500)
        r500:onCloseWidget()
    end)

    it("applies real Screen:setRotationMode, restores orig mode on close, syncs drawer & batches mode/preset (B-P1-3/4)", function()
        local ReaderSettings = require("reader.reader_settings")
        local tmp_dir = makeTempDir("ma_chrome_rot")
        local ok_test, err_test = pcall(function()
            local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
            Storage.ensureZones(storage_opts)
            local ui = makeFakeUIManager()

            local cur_rot = 0
            local rot_calls = {}
            local mock_screen = {
                DEVICE_ROTATED_UPRIGHT = 0,
                DEVICE_ROTATED_CLOCKWISE = 1,
                DEVICE_ROTATED_UPSIDE_DOWN = 2,
                dpi = 300,
                getWidth = function() return (cur_rot == 1) and 1872 or 1404 end,
                getHeight = function() return (cur_rot == 1) and 1404 or 1872 end,
                getRotationMode = function() return cur_rot end,
                setRotationMode = function(_self, mode)
                    cur_rot = mode
                    rot_calls[#rot_calls + 1] = mode
                end,
            }

            local real_rs = ReaderSettings.new({
                storage = Storage,
                storage_opts = storage_opts,
                device_id = "dev-rot",
                scheduler = ui,
                screen = mock_screen,
            })
            local pipe = makeMockImagePipeline()
            local src = makeMockPageSource({
                b1 = {
                    book_id = "b1",
                    total_pages = 4,
                    pages = {
                        { number = 1, width = 1000, height = 1400 },
                        { number = 2, width = 1000, height = 1400 },
                        { number = 3, width = 1000, height = 1400 },
                        { number = 4, width = 1000, height = 1400 },
                    },
                },
            })
            local reader = StreamReader.new({
                book = { id = "b1", title = "RotVol", seriesId = "s1" },
                series = { id = "s1", title = "RotSeries" },
                page_source = src,
                image_pipeline = pipe,
                reader_settings = real_rs,
                storage = Storage,
                storage_opts = storage_opts,
                ui_manager = ui,
                screen = mock_screen,
                device = makeMockDevice(false),
            })
            reader:open()
            assert.are.equal(0, cur_rot)
            assert.are.equal(1404, reader.dimen.w)

            -- Switch screen_rotation to landscape -> calls Screen:setRotationMode(1), updates dimen, builds dual slots!
            reader.chrome:_applySettingValue("series", "screen_rotation", "landscape", true)
            assert.are.equal(1, cur_rot)
            assert.are.equal(1872, reader.dimen.w)
            assert.are.equal(1404, reader.dimen.h)
            assert.are.equal("dual", reader.slots[2].kind)

            -- Switch to portrait_reversed -> setRotationMode(2) and drawer option label matches "反向竖屏".
            reader.chrome:_applySettingValue("series", "screen_rotation", "portrait_reversed", true)
            assert.are.equal(2, cur_rot)
            local tab0 = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_READING_MODE, 600)
            assert.are.equal("反向竖屏", tab0[2].value_button.text)

            -- Change zoom_start_position via drawer -> canonical zoom_start updates & drawer shows "居中".
            reader.chrome:_applySettingValue("series", "zoom_start_position", "center", false)
            assert.are.equal("center", real_rs:getEffective("s1").zoom_start)
            tab0 = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_READING_MODE, 600)
            assert.are.equal("居中", tab0[4].value_button.text)

            -- Levels preset "eink_contrast" & quick layout toggle each trigger ONLY ONE onSettingsChanged/decode!
            local settings_calls = 0
            local orig_on_chg = reader.onSettingsChanged
            reader.onSettingsChanged = function(self_r, o)
                settings_calls = settings_calls + 1
                return orig_on_chg(self_r, o)
            end
            local decodes_before = #pipe.decode_calls
            reader.chrome:_applyLevelsPreset("series", "eink_contrast")
            assert.are.equal(1, settings_calls)
            assert.are.equal(decodes_before + 1, #pipe.decode_calls)

            local decodes_before_mode = #pipe.decode_calls
            reader.chrome:_cycleQuickLayoutMode()
            assert.are.equal(2, settings_calls)
            assert.are.equal(decodes_before_mode + 1, #pipe.decode_calls)

            -- Closing reader MUST unconditionally restore original host rotation mode (0)!
            reader:onCloseWidget()
            assert.are.equal(0, cur_rot)
            assert.are.equal(0, rot_calls[#rot_calls])
        end)
        removeDirRecursive(tmp_dir)
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("passes physical ltr/rtl sweep direction + screen_w/h and avoids zoom failure ghosting (B-P2-1)", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl", swipe_animation = "fast", keep_wifi_alive = false })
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
            book = { id = "b1", title = "SwipeDir" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            swipe_governor = gov,
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1264, h = 1680, dpi = 300 },
        })
        reader:open()
        reader:nextSlot() -- RTL forward -> physical "ltr"
        local r_fwd = gov.refresh_calls[#gov.refresh_calls]
        assert.are.equal("ltr", r_fwd.direction)
        assert.are.equal(1264, r_fwd.screen_w)
        assert.are.equal(1680, r_fwd.screen_h)

        reader:prevSlot() -- RTL backward -> physical "rtl"
        assert.are.equal("rtl", gov.refresh_calls[#gov.refresh_calls].direction)

        rs:setSetting("global", nil, "reading_mode", "ltr")
        reader:nextSlot() -- LTR forward -> physical "rtl"
        assert.are.equal("rtl", gov.refresh_calls[#gov.refresh_calls].direction)
        reader:prevSlot() -- LTR backward -> physical "ltr"
        assert.are.equal("ltr", gov.refresh_calls[#gov.refresh_calls].direction)

        -- _handleZoomHdAction when enterQuadrantZoom returns false keeps bars visible & marks UI dirty!
        reader.chrome:showBars()
        reader.enterQuadrantZoom = function() return false end
        local dirty_before = #ui.dirty
        assert.is_false(reader.chrome:_handleZoomHdAction())
        assert.is_true(reader.chrome:isBarsVisible())
        assert.is_true(#ui.dirty > dirty_before)
        assert.are.equal("ui", ui.dirty[#ui.dirty].mode)
        reader:onCloseWidget()
    end)

    it("overlays error and reconnecting panels even when one side of a dual-page slot already decoded (B-P2-2)", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({
            dual_page_mode = "landscape_auto",
            cover_first = true,
            keep_wifi_alive = false,
        })
        local fail_p3 = true
        local src = {
            getManifest = function(_self, bid, cb)
                cb(true, {
                    book_id = bid,
                    total_pages = 3,
                    pages = {
                        { number = 1, width = 900, height = 1300 },
                        { number = 2, width = 900, height = 1300 },
                        { number = 3, width = 900, height = 1300 },
                    },
                })
            end,
            fetchSlotBytes = function(_self, _bid, slot_item, _profile, cb)
                if slot_item.page == 3 and fail_p3 then
                    cb(false, nil, { status = 500 }, "HTTP 500 page 3 failed")
                    return
                end
                cb(true, "\255\216\255\224JPEG_" .. tostring(slot_item.page), { status = 200 }, nil)
            end,
            cancelPrefetch = function() end,
        }
        local reader = StreamReader.new({
            book = { id = "b_dual_err", title = "DualErr" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1872, h = 1404, dpi = 300 },
        })
        reader:open()
        reader:nextSlot() -- dual(2,3): page 2 decoded, page 3 failed with HTTP 500!
        assert.are.equal("error", reader._slot_load_state)

        local screen_bb = makeMockBlitbuffer(1872, 1404, "dual_err_screen")
        reader:paintTo(screen_bb, 0, 0)
        assert.is_true(#screen_bb.blits >= 1) -- page 2 rendered
        assert.are.equal("status_error", reader._last_paint_layout.kind)
        assert.are.equal("dual", reader._last_paint_layout.underlay.kind)
        assert.is_table(reader._error_panel_buttons)
        assert.is_table(reader._error_panel_buttons.retry)
        assert.is_table(reader._error_panel_buttons.back)

        -- Same guarantee for reconnecting overlay when one side is already rendered.
        reader._slot_load_state = "reconnecting"
        reader:paintTo(makeMockBlitbuffer(1872, 1404, "dual_rec_screen"), 0, 0)
        assert.are.equal("status_reconnecting", reader._last_paint_layout.kind)
        assert.are.equal("dual", reader._last_paint_layout.underlay.kind)
        reader:onCloseWidget()
    end)

    it("passes bypass_low_bw=true when setCurrentPageAsCover refetches uncached page bytes (B-P2-3)", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ keep_wifi_alive = false })
        local uploads = {}
        local api = makeMockApiClient()
        api.uploadBookCover = function(_self, book_id, bytes, filename, mime, cb)
            uploads[#uploads + 1] = { book_id = book_id, bytes = bytes, filename = filename, mime = mime }
            if cb then cb(true, { ok = true }, { status = 200 }) end
        end
        local src = makeMockPageSource({
            b_cov = {
                book_id = "b_cov",
                total_pages = 1,
                pages = { { number = 1, width = 1000, height = 1400 } },
            },
        })
        local reader = StreamReader.new({
            book = { id = "b_cov", title = "CoverBypass" },
            is_admin = true,
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            api_client = api,
            ui_manager = ui,
            screen = { w = 1072, h = 1448, dpi = 300 },
        })
        reader:open()
        reader:_clearRawCache()
        local before_fetches = #src.fetch_calls
        local done_ok = false
        assert.is_true(reader:setCurrentPageAsCover(function(ok) done_ok = ok end))
        assert.is_true(done_ok)
        assert.are.equal(1, #uploads)
        assert.are.equal(before_fetches + 1, #src.fetch_calls)
        local cov_fetch = src.fetch_calls[#src.fetch_calls]
        assert.are.equal("interactive", cov_fetch.render_profile.lane)
        assert.is_true(cov_fetch.render_profile.bypass_low_bw)
        reader:onCloseWidget()
    end)
end)
