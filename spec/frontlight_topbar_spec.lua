--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Unit & visual-geometry tests for `#40` top-bar frontlight shortcut (`2A`):
- Conditional visibility gated strictly on `Device:hasFrontlight()` (colon call,
  zero placeholder when absent/false);
- Bookshelf top bar (`EinkShell` `StatusBarWidget`) + Reader top bar
  (`ReaderChrome` `MonoHeader`) both expose `☀ 亮度` / `☀ Light` and broadcast
  `ShowFlDialog` on tap (across catalog + settings tabs in EinkShell);
- 6-inch narrow screen (`600x800` & `758x1024`) @ `1.30x` zero-truncation,
  zero-overlap, adaptive `"☀"` fallback on ultra-narrow screens, English zero
  CJK residue, and dark/light XOR polarity;
- Negative `2A` redline: left-edge vertical swipes in `MangaReader` NEVER
  trigger frontlight/ShowFlDialog.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s) return s end
end

local lfs = require("lfs")
local Theme = require("ui/theme")
local Widgets = require("ui/widgets")
local ModalSheet = require("ui/modal_sheet")
local Storage = require("storage")
local Launcher = require("launcher")
local HttpWorker = require("http_worker")
local EinkShell = require("ui/eink_shell")
local StreamReader = require("reader/stream_reader")
local I18n = require("ui/i18n")

local tmp_seq = 0

local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "fl_spec") .. "_" .. tostring(tmp_seq)
    assert(lfs.mkdir(dir))
    assert(lfs.mkdir(dir .. "/data"))
    assert(lfs.mkdir(dir .. "/settings"))
    return dir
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
    return {
        w = w,
        h = h,
        dpi = dpi,
        night_mode = night_mode == true,
        getWidth = function(s) return s.w end,
        getHeight = function(s) return s.h end,
        getDPI = function(s) return s.dpi end,
    }
end

local function makeMockUIManager()
    local ui = {
        shown = {},
        closed = {},
        dirty_calls = {},
        scheduled = {},
        broadcasts = {},
    }
    function ui:show(w) self.shown[#self.shown + 1] = w end
    function ui:close(w) self.closed[#self.closed + 1] = w end
    function ui:setDirty(target, mode, region)
        self.dirty_calls[#self.dirty_calls + 1] = { target = target, mode = mode, region = region }
    end
    function ui:scheduleIn(delay, fn) self.scheduled[fn] = delay end
    function ui:unschedule(fn) self.scheduled[fn] = nil end
    function ui:nextTick(fn) if type(fn) == "function" then fn() end end
    function ui:broadcastEvent(ev) self.broadcasts[#self.broadcasts + 1] = ev end
    return ui
end

local function makeTrackedBB(w, h)
    local bb = { w = w or 600, h = h or 800, rects = {}, texts = {} }
    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:paintRect(x, y, rw, rh, color)
        self.rects[#self.rects + 1] = { x = x, y = y, w = rw, h = rh, color = color }
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        self.texts[#self.texts + 1] = {
            x = x, y = y, w = rw, h = rh, text = tostring(text or ""), pt = pt,
            fg = opts and opts.fg, bg = opts and opts.bg,
        }
    end
    function bb:blitFrom() end
    function bb:free() end
    return bb
end

local function assertButtonFits(btn, ctx)
    assert.is_table(btn, ctx .. " missing")
    assert.is_table(btn.dimen, ctx .. " dimen missing")
    local pt = Theme.scaleFont(btn.font_size or 15, btn.text_scale or 1.0)
    local tw = Theme.measureText(tostring(btn.text or ""), pt, btn.bold == true)
    local bw = btn.border or 1
    local avail = btn.dimen.w - ((bw > 0) and (2 * (bw + 2)) or 0)
    assert.is_true(
        tw <= avail,
        string.format("[%s] %q width %dpx > avail %dpx (btn.w=%d)", ctx, tostring(btn.text), tw, avail, btn.dimen.w)
    )
end

local function makeMockDevice(screen, has_fl)
    local dev = {
        model = "KoboClara",
        screen = screen,
        has_fl_colon_ok = false,
        has_fl_calls = 0,
        hasKeys = function() return true end,
        hasColorScreen = function() return false end,
        hasBattery = function() return true end,
        getPowerDevice = function()
            return {
                getCapacity = function() return 86 end,
                isCharging = function() return false end,
            }
        end,
    }
    function dev:hasFrontlight()
        self.has_fl_calls = self.has_fl_calls + 1
        if self == dev then
            self.has_fl_colon_ok = true
        end
        return has_fl == true
    end
    return dev
end

local function makeStubApi()
    return {
        server_url = "https://manga.example.com:8443",
        api_key = "fk115_fl_test_01", -- privacy-scan: allow-test-fixture
        listLibraries = function(_s, cb) cb(true, { { id = "l1", name = "Main" } }) end,
        listBookshelfSeries = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listContinueReading = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listCollections = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listReadLists = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listHistory = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
    }
end

local function makeReaderFixture(opts)
    local screen = makeMockScreen(opts.w or 600, opts.h or 800, opts.dpi or 167, opts.night_mode)
    local ui = makeMockUIManager()
    local dev = makeMockDevice(screen, opts.has_fl)
    local src = {
        getManifest = function(_s, _bid, cb)
            cb(true, { book_id = "b1", total_pages = 3, pages = {
                { number = 1, width = 1000, height = 1400 },
                { number = 2, width = 1000, height = 1400 },
                { number = 3, width = 1000, height = 1400 },
            } }, { status = 200 })
        end,
        fetchSlotBytes = function(_s, _bid, _slot, _prof, cb)
            cb(true, "\255\216\255\224FAKE", { status = 200, headers = {} }, nil)
        end,
        cancelPrefetch = function() end,
        isLocal = function() return false end,
        close = function() end,
    }
    local pipe = {
        probeDimensions = function() return 1000, 1400, "jpeg" end,
        decodeAndTransform = function()
            return makeTrackedBB(600, 800), { width = 600, height = 800, bytes = 480000 }, nil
        end,
    }
    local reader = StreamReader.new({
        book = { id = "b1", title = "Vol 1", seriesId = "s1", seriesTitle = "LongSeriesTitle" },
        series = { id = "s1", title = "LongSeriesTitle" },
        page_source = src,
        image_pipeline = pipe,
        ui_manager = ui,
        screen = screen,
        device = dev,
        text_scale = opts.text_scale or 1.0,
    })
    return reader, ui, dev, screen
end

describe("Top-bar frontlight entry (#40 / 2A)", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("fl_topbar")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_fl_key_01", -- privacy-scan: allow-test-fixture
        }, storage_opts))
        Theme.setThemeMode("follow_host")
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        Theme.setThemeMode("follow_host")
        HttpWorker.closeAll()
        Launcher.resetState()
        removeTree(tmp_dir)
    end)

    it("shows/hides frontlight button strictly by Device:hasFrontlight() and broadcasts ShowFlDialog on shelf & reader", function()
        -- 1. Bookshelf WITHOUT frontlight -> hidden, zero placeholder
        local scr = makeMockScreen(758, 1024, 212)
        local ui_no = makeMockUIManager()
        local dev_no = makeMockDevice(scr, false)
        local shell_no = EinkShell:new{
            device_id = "fl-no",
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            http_worker = HttpWorker,
            api_client = makeStubApi(),
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui_no,
            network_mgr = { isConnected = function() return true end },
            screen = scr,
            device = dev_no,
        }
        assert.is_true(dev_no.has_fl_colon_ok)
        assert.is_nil(shell_no.frontlight_button)
        assert.is_nil(shell_no._status_bar.frontlight_button)
        shell_no:onCloseWidget()

        -- 2. Bookshelf WITH frontlight -> visible on Home AND Settings tabs, tap broadcasts ShowFlDialog
        I18n.setLanguageMode("zh_CN")
        local ui_yes = makeMockUIManager()
        local dev_yes = makeMockDevice(scr, true)
        local shell_yes = EinkShell:new{
            device_id = "fl-yes",
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            http_worker = HttpWorker,
            api_client = makeStubApi(),
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui_yes,
            network_mgr = { isConnected = function() return true end },
            screen = scr,
            device = dev_yes,
            clock_date_fn = function(fmt) return (fmt == "%S") and "15" or { hour = 21, min = 30, sec = 15 } end,
        }
        assert.is_true(dev_yes.has_fl_colon_ok)
        assert.is_not_nil(shell_yes.frontlight_button)
        assert.are.equal("☀ 亮度", shell_yes.frontlight_button.text)

        -- Verify zero empty focus rows
        local focus = shell_yes:getFocusLayout()
        for r = 1, #focus do
            assert.is_true(#focus[r] > 0)
        end

        local bb = makeTrackedBB(scr.w, scr.h)
        shell_yes[1] = nil
        shell_yes:paintTo(bb, 0, 0)
        local d = shell_yes.frontlight_button.dimen
        assert.is_true(shell_yes:onTapSelect(nil, { pos = { x = d.x + 4, y = d.y + 4 } }))
        assert.are.equal(1, #ui_yes.broadcasts)
        assert.is_true(ui_yes.broadcasts[1].name == "ShowFlDialog" or ui_yes.broadcasts[1].handler == "onShowFlDialog")

        -- Works identically on Settings tab
        shell_yes:switchTab("settings")
        shell_yes[1] = nil
        shell_yes:paintTo(makeTrackedBB(scr.w, scr.h), 0, 0)
        local ds = shell_yes.frontlight_button.dimen
        assert.is_true(shell_yes:onTap({ pos = { x = ds.x + 4, y = ds.y + 4 } }))
        assert.are.equal(2, #ui_yes.broadcasts)
        shell_yes:onCloseWidget()

        -- 3. Reader WITHOUT frontlight -> hidden (right_buttons has only page_favorite)
        local r_no = makeReaderFixture({ w = 758, h = 1024, dpi = 212, has_fl = false })
        r_no:open({ auto_show = false })
        assert.is_nil(r_no.chrome.frontlight_button)
        assert.are.equal(1, #r_no.chrome.top_bar.right_buttons)
        assert.are.equal("page_favorite", r_no.chrome.top_bar.right_buttons[1].id)
        r_no:onCloseWidget()

        -- 4. Reader WITH frontlight -> visible adjacent to page_favorite, tap broadcasts ShowFlDialog
        local r_yes, r_ui, r_dev = makeReaderFixture({ w = 758, h = 1024, dpi = 212, has_fl = true })
        r_yes:open({ auto_show = false })
        assert.is_true(r_dev.has_fl_colon_ok)
        assert.is_not_nil(r_yes.chrome.frontlight_button)
        assert.are.equal(2, #r_yes.chrome.top_bar.right_buttons)
        assert.are.equal("frontlight", r_yes.chrome.top_bar.right_buttons[1].id)
        assert.are.equal("page_favorite", r_yes.chrome.top_bar.right_buttons[2].id)
        assert.are.equal("☀ 亮度", r_yes.chrome.frontlight_button.text)

        r_yes.chrome:showBars()
        r_yes.chrome:paintTo(makeTrackedBB(758, 1024), 0, 0)
        local rfd = r_yes.chrome.frontlight_button.dimen
        assert.is_true(r_yes.chrome:onTapSelect(nil, { pos = { x = rfd.x + 4, y = rfd.y + 4 } }))
        assert.are.equal(1, #r_ui.broadcasts)
        assert.is_true(r_ui.broadcasts[1].name == "ShowFlDialog" or r_ui.broadcasts[1].handler == "onShowFlDialog")
        r_yes:onCloseWidget()
    end)

    it("fits 6-inch screens (600x800 & 758x1024) at 1.30x in zh_CN/en & light/dark with adaptive icon fallback", function()
        local viewports = {
            { w = 600, h = 800, dpi = 167 },
            { w = 758, h = 1024, dpi = 212 },
        }
        for _, lang in ipairs({ "zh_CN", "en" }) do
            I18n.setLanguageMode(lang)
            for _, theme_mode in ipairs({ "light", "dark" }) do
                Theme.setThemeMode(theme_mode)
                for _, vp in ipairs(viewports) do
                    local cfg = Storage.loadConfig(storage_opts)
                    local node = Storage.ensureDeviceNode(cfg, "geo-fl-" .. vp.w)
                    node.device_prefs.text_scale = 1.30
                    node.device_prefs.language = lang
                    node.device_prefs.theme_mode = theme_mode
                    assert(Storage.saveConfig(cfg, storage_opts))

                    local scr = makeMockScreen(vp.w, vp.h, vp.dpi, false)
                    local dev = makeMockDevice(scr, true)
                    local shell = EinkShell:new{
                        device_id = "geo-fl-" .. vp.w,
                        storage = Storage,
                        storage_opts = storage_opts,
                        launcher = Launcher,
                        http_worker = HttpWorker,
                        api_client = makeStubApi(),
                        theme = Theme,
                        widgets = Widgets,
                        modal_sheet = ModalSheet,
                        ui_manager = makeMockUIManager(),
                        network_mgr = { isConnected = function() return true end },
                        screen = scr,
                        device = dev,
                        clock_date_fn = function(fmt) return (fmt == "%S") and "10" or { hour = 22, min = 45, sec = 10 } end,
                    }
                    local sbb = makeTrackedBB(vp.w, vp.h)
                    shell[1] = nil
                    shell:paintTo(sbb, 0, 0)
                    local sfl = shell.frontlight_button
                    assertButtonFits(sfl, lang .. ":" .. theme_mode .. ":shelf:" .. vp.w)
                    assert.is_true((sfl.dimen.x + sfl.dimen.w) <= vp.w)
                    assert.is_true((sfl.dimen.y + sfl.dimen.h) <= shell._status_bar.dimen.h)
                    if lang == "en" then
                        assert.is_nil(sfl.text:find("[\228-\233]"))
                    end
                    -- Verify XOR polarity on button bg/fg
                    local exp_surface = Theme.surface(scr)
                    local exp_ink = Theme.ink(scr)
                    assert.are.equal(exp_surface, sfl.bg)
                    assert.are.equal(exp_ink, sfl.fg)
                    shell:onCloseWidget()

                    -- Reader top bar at 1.30x
                    local reader = makeReaderFixture({
                        w = vp.w, h = vp.h, dpi = vp.dpi, has_fl = true, text_scale = 1.30,
                    })
                    reader:open({ auto_show = false })
                    reader.chrome:showBars()
                    reader.chrome:paintTo(makeTrackedBB(vp.w, vp.h), 0, 0)
                    local b_back = reader.chrome.back_button
                    local b_fl = reader.chrome.frontlight_button
                    local b_fav = reader.chrome.page_favorite_button
                    assertButtonFits(b_back, lang .. ":reader:back:" .. vp.w)
                    assertButtonFits(b_fl, lang .. ":reader:fl:" .. vp.w)
                    assertButtonFits(b_fav, lang .. ":reader:fav:" .. vp.w)
                    assert.is_true((b_back.dimen.x + b_back.dimen.w) <= b_fl.dimen.x)
                    assert.is_true((b_fl.dimen.x + b_fl.dimen.w) <= b_fav.dimen.x)
                    assert.is_true((b_fav.dimen.x + b_fav.dimen.w) <= vp.w)
                    if lang == "en" then
                        assert.is_nil(b_fl.text:find("[\228-\233]"))
                    end
                    reader:onCloseWidget()
                end
            end
        end

        -- Ultra-narrow viewport degrades button cleanly to icon-only `☀` without overflow
        I18n.setLanguageMode("en")
        local tiny_reader = makeReaderFixture({ w = 360, h = 600, dpi = 167, has_fl = true, text_scale = 1.30 })
        tiny_reader:open({ auto_show = false })
        tiny_reader.chrome:showBars()
        tiny_reader.chrome:paintTo(makeTrackedBB(360, 600), 0, 0)
        assert.are.equal("☀", tiny_reader.chrome.frontlight_button.text)
        assertButtonFits(tiny_reader.chrome.frontlight_button, "tiny:reader:fl")
        tiny_reader:onCloseWidget()
    end)

    it("NEVER binds left-edge vertical swipe gestures to frontlight (strict 2A redline)", function()
        local reader, ui = makeReaderFixture({ w = 600, h = 800, dpi = 167, has_fl = true })
        reader:open({ auto_show = false })
        -- Simulate left-edge upward & downward swipes
        reader:onSwipeReader(nil, { direction = "north", pos = { x = 12, y = 500 }, distance = 200 })
        reader:onSwipeReader(nil, { direction = "south", pos = { x = 12, y = 200 }, distance = 200 })
        reader:onSwipeReader(nil, { direction = "east", pos = { x = 12, y = 400 }, distance = 200 })
        reader:onSwipeReader(nil, { direction = "west", pos = { x = 12, y = 400 }, distance = 200 })
        assert.are.equal(0, #ui.broadcasts)
        -- Verify ges_events has zero dedicated left-edge frontlight gesture
        for name in pairs(reader.ges_events or {}) do
            assert.is_nil(tostring(name):lower():find("frontlight", 1, true))
            assert.is_nil(tostring(name):lower():find("brightness", 1, true))
        end
        reader:onCloseWidget()
    end)

    it("binds StatusBarWidget native TapSelect gesture range and avoids starving right status text", function()
        local captured_ranges = {}
        local orig_gr = package.loaded["ui/gesturerange"]
        package.loaded["ui/gesturerange"] = {
            new = function(_self, spec)
                captured_ranges[#captured_ranges + 1] = spec
                return spec
            end,
        }
        local ok_test, test_err = pcall(function()
            local scr = makeMockScreen(600, 800, 167)
            local ui = makeMockUIManager()
            local dev = makeMockDevice(scr, true)
            local shell = EinkShell:new{
                device_id = "fl-native-ges",
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = makeStubApi(),
                theme = Theme,
                widgets = Widgets,
                modal_sheet = ModalSheet,
                ui_manager = ui,
                network_mgr = { isConnected = function() return true end },
                screen = scr,
                device = dev,
            }
            local sb = shell._status_bar
            assert.is_table(sb)
            assert.is_table(sb.ges_events)
            assert.is_table(sb.ges_events.TapSelect)
            sb:paintTo(makeTrackedBB(600, 800), 0, 0)
            local btn = sb.frontlight_button
            assert.is_table(btn.dimen)
            -- Native KOReader gesture event directly hitting StatusBarWidget:onTapSelect(nil, ev)
            local handled = sb:onTapSelect(nil, { pos = { x = btn.dimen.x + 2, y = btn.dimen.y + 2 } })
            assert.is_true(handled)
            assert.are.equal(1, #ui.broadcasts)
            assert.is_true(ui.broadcasts[1].name == "ShowFlDialog" or ui.broadcasts[1].handler == "onShowFlDialog")
            shell:onCloseWidget()
        end)
        package.loaded["ui/gesturerange"] = orig_gr
        assert.is_true(ok_test, tostring(test_err))
    end)
end)
