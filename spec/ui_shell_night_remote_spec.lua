--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Unit tests for Wave V2-2 Track 2B:
- EinkShell, DetailView & SetupLoginView night-mode XOR polarity palette
  across all 6 (follow_host / light / dark) x (host_night = false / true) states;
- Host onToggleNightMode / onSetNightMode non-swallowing (return nil) + nextTick full refresh;
- DetailView zero-copy cover invertRect compensation (after blitFrom, before border,
  strictly zero copy():invert() allocations);
- EinkShell & DetailView external RemoteControl.bindView page turns, 0-step probes,
  full refresh counter reset, and rotation rebuild;
- SetupLoginView compact bottom network proxy button, modal config, ProxyTunnel.parseConfig
  validation, Storage.saveAuth persistence, off-mode proxy_url retention,
  api_client:setProxyConfig sync, and testProxyConnection reporting.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local lfs = require("lfs")
local Storage = require("storage")
local Launcher = require("launcher")
local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local DiagLogger = require("diag_logger")
local Theme = require("ui/theme")
local DetailHelpers = require("ui/detail_helpers")
local DetailView = require("ui/detail_view")
local SetupLoginView = require("ui/setup_login_view")
local EinkShell = require("ui/eink_shell")

local tmp_seq = 0

local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "ma_v2_2b") .. "_" .. tostring(tmp_seq)
    assert(lfs.mkdir(dir))
    assert(lfs.mkdir(dir .. "/data"))
    assert(lfs.mkdir(dir .. "/settings"))
    return dir, {
        data_dir = dir .. "/data",
        settings_dir = dir .. "/settings",
        ffi_util = false,
    }
end

local function removeTree(path)
    local stat_fn = lfs.symlinkattributes or lfs.attributes
    local attr = stat_fn(path)
    if not attr then return end
    if attr.mode ~= "directory" then
        os.remove(path)
        return
    end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            removeTree(path .. "/" .. entry)
        end
    end
    lfs.rmdir(path)
end

local function makeMockScreen(w, h, dpi, night_mode)
    local scr = {
        w = w or 1072,
        h = h or 1448,
        dpi = dpi or 300,
        night_mode = night_mode == true,
        rotation_mode = 0,
        rotation_calls = {},
    }
    function scr:getWidth() return self.w end
    function scr:getHeight() return self.h end
    function scr:getDPI() return self.dpi end
    function scr:getRotationMode() return self.rotation_mode end
    function scr:setRotationMode(mode)
        self.rotation_calls[#self.rotation_calls + 1] = mode
        if (mode == 1 or mode == 3) ~= (self.rotation_mode == 1 or self.rotation_mode == 3) then
            self.w, self.h = self.h, self.w
        end
        self.rotation_mode = mode
    end
    return scr
end

local function makeMockUIManager(opts)
    opts = type(opts) == "table" and opts or {}
    local mgr = {
        shown = {},
        closed = {},
        dirty_calls = {},
        next_ticks = {},
        scheduled = {},
    }
    function mgr:show(w) self.shown[#self.shown + 1] = w end
    function mgr:close(w) self.closed[#self.closed + 1] = w end
    function mgr:setDirty(widget, mode, region)
        self.dirty_calls[#self.dirty_calls + 1] = { widget = widget, mode = mode, region = region }
    end
    function mgr:scheduleIn(delay, cb)
        self.scheduled[#self.scheduled + 1] = { delay = delay, cb = cb, cancelled = false }
    end
    function mgr:unschedule(cb)
        for i = 1, #self.scheduled do
            if self.scheduled[i].cb == cb then self.scheduled[i].cancelled = true end
        end
    end
    if opts.with_next_tick ~= false then
        function mgr:nextTick(cb)
            self.next_ticks[#self.next_ticks + 1] = cb
        end
    end
    function mgr:flushNextTicks()
        local batch = self.next_ticks
        self.next_ticks = {}
        for i = 1, #batch do batch[i]() end
    end
    function mgr:preventStandby() end
    function mgr:allowStandby() end
    return mgr
end

local function makeMockDevice(has_keys, screen)
    return {
        model = "KoboLibra2",
        screen = screen,
        hasKeys = function() return has_keys ~= false end,
        hasBattery = function() return false end,
    }
end

local function makeMockNetworkMgr(connected)
    return {
        connected = connected == true,
        run_when_connected_calls = 0,
        isConnected = function(self) return self.connected end,
        runWhenConnected = function(self, cb)
            self.run_when_connected_calls = self.run_when_connected_calls + 1
            self.connected = true
            return cb()
        end,
        runWhenOnline = function()
            error("FORBIDDEN: must never call NetworkMgr:runWhenOnline")
        end,
    }
end

local function makeRecordingBlitbuffer(w, h)
    local bb = {
        w = w or 1072,
        h = h or 1448,
        rects = {},
        texts = {},
        blits = {},
        inverts = {},
        ops = {},
    }
    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:paintRect(x, y, rw, rh, color)
        local rec = { op = "rect", x = x, y = y, w = rw, h = rh, color = color }
        self.rects[#self.rects + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        local rec = { op = "text", x = x, y = y, w = rw, h = rh, text = text, pt = pt, fg = opts and opts.fg, bg = opts and opts.bg }
        self.texts[#self.texts + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:blitFrom(src, dx, dy, sx, sy, bw, bh)
        local rec = { op = "blit", src = src, x = dx, y = dy, sx = sx, sy = sy, w = bw, h = bh }
        self.blits[#self.blits + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:invertRect(x, y, rw, rh)
        local rec = { op = "invert", x = x, y = y, w = rw, h = rh }
        self.inverts[#self.inverts + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    -- Poison pills: zero-copy media compensation must never allocate via copy():invert().
    function bb:copy()
        error("FORBIDDEN: must not allocate via bb:copy()")
    end
    function bb:invert()
        error("FORBIDDEN: must not call bb:invert()")
    end
    return bb
end

local function makeCoverBlitbuffer(w, h)
    local c = { w = w or 180, h = h or 260, freed = false }
    function c:getWidth() return self.w end
    function c:getHeight() return self.h end
    function c:free() self.freed = true end
    function c:copy()
        error("FORBIDDEN: cover_bb:copy() must never be called for night compensation")
    end
    function c:invert()
        error("FORBIDDEN: cover_bb:invert() must never be called for night compensation")
    end
    return c
end

local function makePagedShelfPool(total_pages)
    local tp = total_pages or 4
    return HttpWorker.Pool.new({
        transport = function(req, cbs)
            if req.url:match("/api/v1/libraries") then
                cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
            elseif req.url:match("/api/v1/series/.-/books") then
                cbs.on_done({
                    ok = true, status = 200, headers = {},
                    body = string.format(
                        '{"content":[{"id":"b1","name":"Vol 1","media":{"pagesCount":20}}],"totalElements":%d,"totalPages":%d}',
                        tp * 6, tp
                    ),
                })
            elseif req.url:match("/api/v1/series/") then
                cbs.on_done({
                    ok = true, status = 200, headers = {},
                    body = '{"id":"s1","name":"Demo Series","booksCount":24,"metadata":{"title":"Demo Series","summary":"Test summary"}}',
                })
            elseif req.url:match("/admin/api/bookshelf/versions/") then
                cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
            else
                cbs.on_done({
                    ok = true, status = 200, headers = {},
                    body = string.format(
                        '{"content":[{"id":"s1","name":"Demo Series","booksCount":12}],"totalElements":%d,"totalPages":%d}',
                        tp * 6, tp
                    ),
                })
            end
        end,
    })
end

describe("Wave V2-2 Track 2B: night polarity, zero-copy detail cover, remote control & login proxy", function()
    local tmp_dir
    local storage_opts
    local saved_reader_settings
    local saved_device_loaded

    before_each(function()
        tmp_dir, storage_opts = makeTempDir("v2_2b")
        saved_reader_settings = _G.G_reader_settings
        saved_device_loaded = package.loaded["device"]
        _G.G_reader_settings = nil
        package.loaded["device"] = nil
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    after_each(function()
        HttpWorker.closeAll()
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
        _G.G_reader_settings = saved_reader_settings
        package.loaded["device"] = saved_device_loaded
        removeTree(tmp_dir)
    end)

    describe("1. EinkShell & DetailView 6-state polarity matrix & host night-mode events", function()
        local polarity_cases = {
            { mode = "follow_host", host_night = false, surface = Theme.WHITE, ink = Theme.BLACK },
            { mode = "follow_host", host_night = true,  surface = Theme.WHITE, ink = Theme.BLACK },
            { mode = "light",       host_night = false, surface = Theme.WHITE, ink = Theme.BLACK },
            { mode = "light",       host_night = true,  surface = Theme.BLACK, ink = Theme.WHITE },
            { mode = "dark",        host_night = false, surface = Theme.BLACK, ink = Theme.WHITE },
            { mode = "dark",        host_night = true,  surface = Theme.WHITE, ink = Theme.BLACK },
        }

        it("renders EinkShell canvas & StatusBarWidget with exact XOR semantic colors across all 6 states", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://127.0.0.1:25600",
                api_key = "fk115_testkey_01", -- privacy-scan: allow-test-fixture
                insecure_tls = false,
            }, storage_opts))

            for i = 1, #polarity_cases do
                local c = polarity_cases[i]
                local cfg = Storage.loadConfig(storage_opts)
                Storage.ensureDeviceNode(cfg, "dev-night").device_prefs.theme_mode = c.mode
                assert.is_true(Storage.saveConfig(cfg, storage_opts))

                local screen = makeMockScreen(1072, 1448, 300, c.host_night)
                local ui_mgr = makeMockUIManager()
                local api_client = ApiClient.new({ pool = makePagedShelfPool(2) })
                local shell = EinkShell:new{
                    device_id = "dev-night",
                    storage = Storage,
                    storage_opts = storage_opts,
                    launcher = Launcher,
                    http_worker = HttpWorker,
                    api_client = api_client,
                    ui_manager = ui_mgr,
                    network_mgr = makeMockNetworkMgr(true),
                    device = makeMockDevice(true, screen),
                    screen = screen,
                    theme = Theme,
                }

                assert.are.equal(c.mode, shell.theme_mode)
                assert.are.equal(c.mode, Theme.getThemeMode())
                assert.are.equal(c.surface, shell[1].background)

                local bb = makeRecordingBlitbuffer(1072, 1448)
                shell:paintTo(bb, 0, 0)
                -- First rect is full-screen canvas background; next two are StatusBar bg & divider.
                assert.are.equal(c.surface, bb.rects[1].color)
                assert.are.equal(c.surface, bb.rects[2].color)
                assert.are.equal(c.ink, bb.rects[3].color)
                assert.is_true(#bb.texts >= 2)
                assert.are.equal(c.ink, bb.texts[1].fg)
                assert.are.equal(c.surface, bb.texts[1].bg)
                shell:onCloseWidget()
            end
        end)

        it("loads theme_mode fallback from cfg.display.theme_mode and updates via applyThemeMode", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://127.0.0.1:25600",
                api_key = "fk115_testkey_02", -- privacy-scan: allow-test-fixture
            }, storage_opts))
            local cfg = Storage.loadConfig(storage_opts)
            cfg.display.theme_mode = "dark"
            assert.is_true(Storage.saveConfig(cfg, storage_opts))

            local screen = makeMockScreen(1072, 1448, 300, false)
            local ui_mgr = makeMockUIManager()
            local shell = EinkShell:new{
                device_id = "dev-disp-fallback",
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = ApiClient.new({ pool = makePagedShelfPool(2) }),
                ui_manager = ui_mgr,
                network_mgr = makeMockNetworkMgr(true),
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
            }
            assert.are.equal("dark", shell.theme_mode)
            assert.are.equal(Theme.BLACK, shell[1].background)

            ui_mgr.dirty_calls = {}
            shell:applyThemeMode("light")
            assert.are.equal("light", shell.theme_mode)
            assert.are.equal(Theme.WHITE, shell[1].background)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)
            shell:onCloseWidget()
        end)

        it("renders DetailView with exact XOR semantic colors across all 6 states", function()
            for i = 1, #polarity_cases do
                local c = polarity_cases[i]
                local screen = makeMockScreen(1072, 1448, 300, c.host_night)
                Theme.setThemeMode(c.mode, screen)
                local dv = DetailView:new{
                    series_id = "s1",
                    series = { id = "s1", name = "测试系列", booksCount = 2, metadata = { title = "测试系列", summary = "简介" } },
                    storage = Storage,
                    storage_opts = storage_opts,
                    ui_manager = makeMockUIManager(),
                    device = makeMockDevice(true, screen),
                    screen = screen,
                    theme = Theme,
                    widgets = DetailHelpers.Fallback,
                }

                assert.are.equal(c.surface, dv[1].background)
                assert.are.equal(c.ink, dv[1].foreground)

                local bb = makeRecordingBlitbuffer(1072, 1448)
                dv:paintTo(bb, 0, 0)
                assert.are.equal(c.surface, bb.rects[1].color)
                local found_title = nil
                for ti = 1, #bb.texts do
                    if bb.texts[ti].text == "测试系列" then
                        found_title = bb.texts[ti]
                        break
                    end
                end
                assert.is_not_nil(found_title)
                assert.are.equal(c.ink, found_title.fg)
                assert.are.equal(c.surface, found_title.bg)
                dv:onCloseWidget()
            end
        end)

        it("handles onToggleNightMode & onSetNightMode non-swallowing (nil) with nextTick full refresh", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://127.0.0.1:25600",
                api_key = "fk115_testkey_03", -- privacy-scan: allow-test-fixture
            }, storage_opts))
            local cfg = Storage.loadConfig(storage_opts)
            Storage.ensureDeviceNode(cfg, "dev-toggle").device_prefs.theme_mode = "dark"
            assert.is_true(Storage.saveConfig(cfg, storage_opts))

            local screen = makeMockScreen(1072, 1448, 300, false)
            local ui_mgr = makeMockUIManager({ with_next_tick = true })
            local shell = EinkShell:new{
                device_id = "dev-toggle",
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = ApiClient.new({ pool = makePagedShelfPool(2) }),
                ui_manager = ui_mgr,
                network_mgr = makeMockNetworkMgr(true),
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
            }
            assert.are.equal(Theme.BLACK, shell[1].background)
            ui_mgr.dirty_calls = {}

            -- Must return nil so host DeviceListener completes Screen:toggleNightMode().
            assert.is_nil(shell:onToggleNightMode())
            assert.are.equal(1, #ui_mgr.next_ticks)
            assert.are.equal(0, #ui_mgr.dirty_calls)

            -- Simulate host DeviceListener flipping Screen.night_mode before nextTick executes.
            screen.night_mode = true
            ui_mgr:flushNextTicks()
            assert.are.equal(Theme.WHITE, shell[1].background)
            assert.are.equal(1, #ui_mgr.dirty_calls)
            assert.are.equal("full", ui_mgr.dirty_calls[1].mode)

            -- onSetNightMode also returns nil and refreshes via nextTick.
            ui_mgr.dirty_calls = {}
            assert.is_nil(shell:onSetNightMode())
            screen.night_mode = false
            ui_mgr:flushNextTicks()
            assert.are.equal(Theme.BLACK, shell[1].background)
            assert.are.equal("full", ui_mgr.dirty_calls[1].mode)
            shell:onCloseWidget()

            -- DetailView without nextTick (direct headless fallback) also returns nil and marks full dirty.
            local ui_no_tick = makeMockUIManager({ with_next_tick = false })
            local dv = DetailView:new{
                series_id = "s1",
                series = { id = "s1", name = "Series" },
                storage = Storage,
                storage_opts = storage_opts,
                ui_manager = ui_no_tick,
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
                widgets = DetailHelpers.Fallback,
            }
            ui_no_tick.dirty_calls = {}
            screen.night_mode = true
            assert.is_nil(dv:onToggleNightMode())
            assert.are.equal(Theme.WHITE, dv[1].background)
            assert.are.equal("full", ui_no_tick.dirty_calls[#ui_no_tick.dirty_calls].mode)
            ui_no_tick.dirty_calls = {}
            assert.is_nil(dv:onSetNightMode())
            assert.are.equal("full", ui_no_tick.dirty_calls[#ui_no_tick.dirty_calls].mode)
            dv:onCloseWidget()
        end)
    end)

    describe("2. DetailView zero-copy cover media invert compensation", function()
        it("skips invertRect when host_night=false and calls invertRect after blitFrom before border when host_night=true", function()
            local screen = makeMockScreen(1072, 1448, 300, false)
            Theme.setThemeMode("follow_host", screen)
            local dv = DetailView:new{
                series_id = "s1",
                series = { id = "s1", name = "Cover Test" },
                storage = Storage,
                storage_opts = storage_opts,
                ui_manager = makeMockUIManager(),
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
                widgets = DetailHelpers.Fallback,
            }
            local cover_bb = makeCoverBlitbuffer(180, 260)

            -- host_night = false: blitFrom runs, zero invertRect, zero copy/invert.
            local bb_day = makeRecordingBlitbuffer(1072, 1448)
            assert.is_true(dv:paintCover(bb_day, cover_bb, { x = 20, y = 40, w = 200, h = 280 }))
            assert.are.equal(1, #bb_day.blits)
            assert.are.equal(0, #bb_day.inverts)

            -- host_night = true: strict order -> bg rect -> blitFrom -> invertRect(dst rect) -> 4 border rects.
            screen.night_mode = true
            local bb_night = makeRecordingBlitbuffer(1072, 1448)
            assert.is_true(dv:paintCover(bb_night, cover_bb, { x = 20, y = 40, w = 200, h = 280 }))
            assert.are.equal(1, #bb_night.blits)
            assert.are.equal(1, #bb_night.inverts)
            -- Centered dst rect inside (20, 40, 200, 280) for (180x260) is (30, 50, 180, 260).
            assert.are.same({ op = "invert", x = 30, y = 50, w = 180, h = 260 }, bb_night.inverts[1])

            local blit_idx, invert_idx, first_border_idx = nil, nil, nil
            for idx = 1, #bb_night.ops do
                local op = bb_night.ops[idx].op
                if op == "blit" and not blit_idx then blit_idx = idx end
                if op == "invert" and not invert_idx then invert_idx = idx end
                if op == "rect" and idx > (invert_idx or 9999) and not first_border_idx then
                    first_border_idx = idx
                end
            end
            assert.is_truthy(blit_idx and invert_idx and first_border_idx)
            assert.is_true(blit_idx < invert_idx)
            assert.is_true(invert_idx < first_border_idx)

            -- Also verify through DetailView:paintTo with volume cover attached to FallbackStaticGrid.
            dv.books = { { id = "b1", cover_key = "b1", title = "Vol 1" } }
            dv:rebuild()
            dv.grid:setCoverBlitbuffer("b1", cover_bb)
            local bb_grid = makeRecordingBlitbuffer(1072, 1448)
            dv:paintTo(bb_grid, 0, 0)
            assert.are.equal(1, #bb_grid.blits)
            assert.are.equal(1, #bb_grid.inverts)
            dv:onCloseWidget()
            assert.is_true(cover_bb.freed)
        end)
    end)

    describe("3. EinkShell & DetailView RemoteControl.bindView gating and page turns", function()
        it("blocks remote turns by default and handles 0-probe, +/-1 page turns, full refresh, and rotation when enabled", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://127.0.0.1:25600",
                api_key = "fk115_testkey_04", -- privacy-scan: allow-test-fixture
            }, storage_opts))

            local screen = makeMockScreen(1072, 1448, 300, false)
            local ui_mgr = makeMockUIManager()
            local shell = EinkShell:new{
                device_id = "dev-rc",
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = ApiClient.new({ pool = makePagedShelfPool(4) }),
                ui_manager = ui_mgr,
                network_mgr = makeMockNetworkMgr(true),
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
            }

            assert.is_false(shell.remote_control_enabled)
            assert.are.equal(1, shell.ui_page)
            assert.are.equal(4, shell.total_pages)

            -- Disabled by default: returns nil, no page turn, no full refresh.
            assert.is_nil(shell:onGotoViewRel(1))
            assert.are.equal(1, shell.ui_page)
            assert.is_nil(shell:onFullRefresh())

            -- Enable dynamically via callback: 0 probe is no-op returning true; +1/-1 turns pages.
            shell:setRemoteControlEnabled(true)
            assert.is_true(shell:onGotoViewRel(0))
            assert.is_true(shell:onGotoViewRel("0"))
            assert.are.equal(1, shell.ui_page)

            assert.is_true(shell:onGotoViewRel(1))
            assert.are.equal(2, shell.ui_page)
            assert.is_true(shell:onGotoViewRel("1"))
            assert.are.equal(3, shell.ui_page)
            assert.is_true(shell:onGotoViewRel(-1))
            assert.are.equal(2, shell.ui_page)

            -- onFullRefresh resets _page_turns_since_full and triggers UIManager:setDirty(shell, "full").
            shell._page_turns_since_full = 3
            ui_mgr.dirty_calls = {}
            assert.is_true(shell:onFullRefresh())
            assert.are.equal(0, shell._page_turns_since_full)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)

            -- onSetRotationMode updates screen rotation, rebuilds layout, and triggers full refresh.
            ui_mgr.dirty_calls = {}
            assert.is_true(shell:onSetRotationMode(1))
            assert.are.same({ 1 }, screen.rotation_calls)
            assert.are.equal(1448, shell.dimen.w)
            assert.are.equal(1072, shell.dimen.h)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)
            shell:onCloseWidget()
        end)

        it("loads cfg.plugin.remote_control_enabled from Storage on DetailView and turns volume pages", function()
            local screen = makeMockScreen(1072, 1448, 300, false)
            local ui_mgr = makeMockUIManager()
            local api_client = ApiClient.new({ pool = makePagedShelfPool(3) })

            -- Default disabled in Storage
            local dv_off = DetailView:new{
                series_id = "s1",
                api_client = api_client,
                storage = Storage,
                storage_opts = storage_opts,
                ui_manager = ui_mgr,
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
                widgets = DetailHelpers.Fallback,
                auto_load = true,
            }
            assert.are.equal(1, dv_off.page)
            assert.are.equal(3, dv_off.total_pages)
            assert.is_nil(dv_off:onGotoViewRel(1))
            assert.are.equal(1, dv_off.page)
            dv_off:onCloseWidget()

            -- Persist cfg.plugin.remote_control_enabled = true
            local cfg = Storage.loadConfig(storage_opts)
            cfg.plugin.remote_control_enabled = true
            assert.is_true(Storage.saveConfig(cfg, storage_opts))

            local dv = DetailView:new{
                series_id = "s1",
                api_client = api_client,
                storage = Storage,
                storage_opts = storage_opts,
                ui_manager = ui_mgr,
                device = makeMockDevice(true, screen),
                screen = screen,
                theme = Theme,
                widgets = DetailHelpers.Fallback,
                auto_load = true,
            }
            assert.is_true(dv:onGotoViewRel(0))
            assert.are.equal(1, dv.page)
            assert.is_true(dv:onGotoViewRel(1))
            assert.are.equal(2, dv.page)
            assert.is_true(dv:onGotoViewRel(-1))
            assert.are.equal(1, dv.page)

            dv._page_turns_since_full = 4
            ui_mgr.dirty_calls = {}
            assert.is_true(dv:onFullRefresh())
            assert.are.equal(0, dv._page_turns_since_full)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)

            ui_mgr.dirty_calls = {}
            assert.is_true(dv:onSetRotationMode(1))
            assert.are.equal(1448, dv.dimen.w)
            assert.are.equal(1072, dv.dimen.h)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)
            dv:onCloseWidget()
        end)
    end)

    describe("4. SetupLoginView night polarity & network proxy config modal", function()
        it("manages proxy button, URL validation, Storage.saveAuth, off-mode retention, client sync & connectivity test", function()
            local screen = makeMockScreen(1072, 1448, 300, false)
            local ui_mgr = makeMockUIManager({ with_next_tick = true })
            local net_mgr = makeMockNetworkMgr(true)
            local diag = DiagLogger.new({ storage_opts = storage_opts })

            local set_proxy_calls = {}
            local test_proxy_calls = {}
            local mock_api = {
                setProxyConfig = function(_self, cfg)
                    set_proxy_calls[#set_proxy_calls + 1] = cfg
                end,
                testProxyConnection = function(_self, server_url, opts, cb)
                    test_proxy_calls[#test_proxy_calls + 1] = { server_url = server_url, opts = opts }
                    cb({
                        ok = true,
                        status = 200,
                        service = "mangaalpha",
                        elapsed_ms = 42,
                        via_proxy = true,
                    })
                end,
            }

            local choice_dialogs = {}
            local input_dialogs = {}
            local tracked_modal = {
                showChoiceDialog = function(opts)
                    choice_dialogs[#choice_dialogs + 1] = opts
                    return opts
                end,
                showTextInputDialog = function(opts)
                    input_dialogs[#input_dialogs + 1] = opts
                    return opts
                end,
            }

            local view = SetupLoginView:new{
                initial_server_url = "https://manga.example.internal:8443",
                storage = Storage,
                storage_opts = storage_opts,
                api_client = mock_api,
                diag = diag,
                theme = Theme,
                modal_sheet = tracked_modal,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true, screen),
                screen = screen,
            }

            -- Initial button reflects default off mode
            assert.are.equal("网络代理：关", view._proxy_button.text)

            -- Open proxy modal via bottom button callback
            view._proxy_button.callback()
            assert.are.equal(1, #choice_dialogs)
            local main_menu = choice_dialogs[1]
            assert.are.equal("网络代理配置", main_menu.title)

            -- 1. Switch mode to auto via modal
            main_menu.on_select("mode")
            assert.are.equal(2, #choice_dialogs)
            choice_dialogs[2].on_select("auto")
            assert.are.equal("auto", view.proxy_mode)
            assert.are.equal("网络代理：自动", view._proxy_button.text)
            assert.are.equal("auto", Storage.loadConfig(storage_opts).auth.proxy_mode)
            assert.are.equal(1, #set_proxy_calls)
            assert.are.equal("auto", set_proxy_calls[1].mode)

            -- 2. Enter valid SOCKS5 proxy URL via modal
            main_menu.on_select("url")
            assert.are.equal(1, #input_dialogs)
            input_dialogs[1].on_confirm("socks5://127.0.0.1:1080")
            assert.are.equal("socks5://127.0.0.1:1080", view.proxy_url)
            assert.are.equal("socks5://127.0.0.1:1080", Storage.loadConfig(storage_opts).auth.proxy_url)
            assert.are.equal("socks5://127.0.0.1:1080", set_proxy_calls[#set_proxy_calls].url)

            -- 3. Enter optional proxy username & password (password input masked, never logged plaintext)
            main_menu.on_select("username")
            input_dialogs[2].on_confirm("proxyuser")
            main_menu.on_select("password")
            assert.is_true(input_dialogs[3].is_password)
            assert.are.equal("password", input_dialogs[3].text_type)
            local secret_pw = "SuperSecretProxyPass99!"
            input_dialogs[3].on_confirm(secret_pw)

            local saved_auth = Storage.loadConfig(storage_opts).auth
            assert.are.equal("proxyuser", saved_auth.proxy_username)
            assert.are.equal(secret_pw, saved_auth.proxy_password)
            assert.are.equal("proxyuser", set_proxy_calls[#set_proxy_calls].username)
            assert.are.equal(secret_pw, set_proxy_calls[#set_proxy_calls].password)

            -- Re-open menu: password must be masked, never plaintext in UI or logs
            view:openProxyConfigDialog()
            local reopened = choice_dialogs[#choice_dialogs]
            local joined_labels = ""
            for i = 1, #reopened.choices do
                joined_labels = joined_labels .. "\n" .. tostring(reopened.choices[i].label)
            end
            assert.is_nil(joined_labels:find(secret_pw, 1, true))
            local probe_report = diag:buildProbePayload().report
            assert.is_nil(probe_report:find(secret_pw, 1, true))

            -- 4. Reject invalid proxy URLs without mutating stored proxy_url
            local prev_sync_count = #set_proxy_calls
            for _, bad_url in ipairs({
                "ftp://127.0.0.1:21",
                "not-a-valid-url",
                "http://127.0.0.1:99999",
                "http://127.0.0.1:8080/badpath",
            }) do
                local ok_bad, err_bad = view:setProxyUrl(bad_url)
                assert.is_false(ok_bad)
                assert.is_truthy(err_bad)
                assert.are.equal("socks5://127.0.0.1:1080", view.proxy_url)
                assert.are.equal("socks5://127.0.0.1:1080", Storage.loadConfig(storage_opts).auth.proxy_url)
            end
            assert.are.equal(prev_sync_count, #set_proxy_calls)

            -- 5. Switch mode to always, then back to off: proxy_url MUST be preserved!
            assert.is_true(view:setProxyMode("always"))
            assert.are.equal("网络代理：始终", view._proxy_button.text)
            assert.is_true(view:setProxyMode("off"))
            assert.are.equal("网络代理：关", view._proxy_button.text)
            assert.are.equal("socks5://127.0.0.1:1080", view.proxy_url)
            assert.are.equal("socks5://127.0.0.1:1080", Storage.loadConfig(storage_opts).auth.proxy_url)

            -- 6. Trigger [测试代理连通性] via modal & verify route/fingerprint/ms output
            local test_ok, test_res
            assert.is_true(view:testProxyConnection(function(ok, res)
                test_ok = ok
                test_res = res
            end))
            assert.is_true(test_ok)
            assert.are.equal("mangaalpha", test_res.service)
            assert.are.equal(1, #test_proxy_calls)
            assert.are.equal("https://manga.example.internal:8443", test_proxy_calls[1].server_url)
            assert.are.equal("socks5://127.0.0.1:1080", test_proxy_calls[1].opts.proxy_url)
            assert.is_truthy(view.status_message:find("代理路由", 1, true))
            assert.is_truthy(view.status_message:find("mangaalpha", 1, true))
            assert.is_truthy(view.status_message:find("42 ms", 1, true))

            -- 7. Semantic night polarity & non-swallowing onToggleNightMode / onSetNightMode
            Theme.setThemeMode("dark", screen)
            view:_rebuildUI()
            assert.are.equal(Theme.BLACK, view[1].background)
            local bb = makeRecordingBlitbuffer(1072, 1448)
            view:paintTo(bb, 0, 0)
            assert.are.equal(Theme.BLACK, bb.rects[1].color)
            local status_draw = nil
            for ti = 1, #bb.texts do
                if bb.texts[ti].text == view.status_message then
                    status_draw = bb.texts[ti]
                    break
                end
            end
            assert.is_not_nil(status_draw)
            assert.are.equal(Theme.WHITE, status_draw.fg)
            assert.are.equal(Theme.BLACK, status_draw.bg)

            ui_mgr.dirty_calls = {}
            assert.is_nil(view:onToggleNightMode())
            screen.night_mode = true
            ui_mgr:flushNextTicks()
            assert.are.equal(Theme.WHITE, view[1].background)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)

            ui_mgr.dirty_calls = {}
            assert.is_nil(view:onSetNightMode())
            screen.night_mode = false
            ui_mgr:flushNextTicks()
            assert.are.equal(Theme.BLACK, view[1].background)
            assert.are.equal("full", ui_mgr.dirty_calls[#ui_mgr.dirty_calls].mode)

            view:onCloseWidget()
            assert.are.equal("", view.proxy_password)
        end)
    end)
end)
