--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Shared offline test doubles for `spec/reader_stream_spec.lua` and
`spec/reader_zoom_progress_cover_spec.lua` (mock Blitbuffer, fake scheduler
with UIManager:debounce poison pill, mock device/settings/source/pipeline,
quadrant zoom, swipe governor, and API client).
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local lfs = require("lfs")
local StreamReader = require("reader.stream_reader")

local Mocks = {}

function Mocks.makeTempDir(prefix)
    local base = "/tmp/" .. (prefix or "ma_reader_spec") .. "_" .. tostring(os.time()) .. "_"
        .. tostring(math.random(100000, 999999))
    assert(lfs.mkdir(base))
    return base
end

function Mocks.removeDirRecursive(path)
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
            Mocks.removeDirRecursive(path .. "/" .. entry)
        end
    end
    lfs.rmdir(path)
end

function Mocks.makeMockBlitbuffer(w, h, tag, free_log)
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

function Mocks.makeFakeUIManager()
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

function Mocks.makeMockDevice(is_color)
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

function Mocks.makeMockReaderSettings(initial_global, initial_series)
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

function Mocks.makeMockPageSource(manifests_by_book, page_bytes_fn)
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

function Mocks.makeMockImagePipeline(opts)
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
        local bb = Mocks.makeMockBlitbuffer(w, h, tag, options.event_log)
        allocated[#allocated + 1] = bb
        return bb, { width = w, height = h, bytes = options.fixed_bytes or (w * h) }, nil
    end

    return pipe
end

function Mocks.makeMockQuadrantZoom(event_log)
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

function Mocks.makeMockSwipeGovernor()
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

function Mocks.makeMockApiClient()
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

return Mocks
