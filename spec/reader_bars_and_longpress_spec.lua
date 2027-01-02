--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Black-box verification suite for `reader/reader_bars.lua` & K1 reader chrome
lightweight overhaul (`KO-P03`, `KO-P04`, `KO-P05`):
1. Reader top bar always-visible frontlight button (`☀ 亮度` / `☀ Light`) in both
   `icon_text` and `icon_only` modes when `Device:hasFrontlight() == true`, zero
   web reader button, and 16-level `surface_subtle` + `divider` styling.
2. Compact borderless RTL-mirrored jump bar (`«`, `‹`, `<page>`, `›`, `»`),
   enabled/disabled states, click callbacks, and 600x800 @ 1.30x zero-overlap.
3. Dual-mode (`icon_text` / `icon_only`) 5-button SVG action bar: zero-white-box
   TYPE_BB8 stamps blended onto `surface_subtle` (light `0xEE` & dark `0x11`),
   3dp active indicator bar on active toggles, and 600x800 @ 1.30x zero-truncation.
4. All 5 independent semantic long-press quick panels via both `onHoldSelect(nil, ges)`
   and `handleHold(ges)` (Layout / Rotation / Levels LUT / Full Refresh + Toast /
   Native Frontlight `ShowFlDialog`).
5. Adaptive-height reader settings drawer (`fixed_height == false`) with shrink
   full-screen `"all"` dirty wipe while preserving `MonoBottomSheet` default
   `fixed_height == true`.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s) return s end
end

local lfs = require("lfs")
local Theme = require("ui.theme")
local Icons = require("ui.icons")
local ModalSheet = require("ui.modal_sheet")
local Storage = require("storage")
local I18n = require("ui.i18n")
local StreamReader = require("reader.stream_reader")
local ReaderChrome = require("reader.reader_chrome")
local ReaderSettings = require("reader.reader_settings")

local tmp_seq = 0

local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "rbars") .. "_" .. tostring(tmp_seq)
    assert(lfs.mkdir(dir) and lfs.mkdir(dir .. "/data") and lfs.mkdir(dir .. "/settings"))
    return dir
end

local function removeTree(path)
    local attr = (lfs.symlinkattributes or lfs.attributes)(path)
    if not attr then return end
    if attr.mode ~= "directory" then os.remove(path); return end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then removeTree(path .. "/" .. entry) end
    end
    lfs.rmdir(path)
end

local function makeMockScreen(w, h, dpi, night_mode)
    return {
        w = w or 600, h = h or 800, dpi = dpi or 167, night_mode = night_mode == true,
        getWidth = function(s) return s.w end,
        getHeight = function(s) return s.h end,
        getDPI = function(s) return s.dpi end,
    }
end

local function makeMockUIManager()
    local ui = { shown = {}, closed = {}, dirty = {}, broadcasts = {} }
    function ui:show(w) self.shown[#self.shown + 1] = w end
    function ui:close(w) self.closed[#self.closed + 1] = w end
    function ui:setDirty(target, mode, region)
        self.dirty[#self.dirty + 1] = { target = target, mode = mode, region = region }
    end
    function ui:scheduleIn() end
    function ui:unschedule() end
    function ui:broadcastEvent(ev) self.broadcasts[#self.broadcasts + 1] = ev end
    return ui
end

local function makeTrackedBB(w, h)
    local bb = { w = w or 600, h = h or 800, rects = {}, texts = {}, icons = {}, blits = {} }
    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:paintRect(x, y, rw, rh, color)
        self.rects[#self.rects + 1] = { x = x, y = y, w = rw, h = rh, color = color }
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        self.texts[#self.texts + 1] = {
            x = x, y = y, w = rw, h = rh, text = tostring(text or ""), pt = pt,
            fg = opts and opts.fg, bg = opts and opts.bg, bold = opts and opts.bold,
        }
    end
    function bb:paintIcon(x, y, size, icon_id, fg, bg, stamp)
        self.icons[#self.icons + 1] = {
            x = x, y = y, size = size, icon_id = icon_id, fg = fg, bg = bg, stamp = stamp,
        }
    end
    function bb:blitFrom(src, dx, dy, sx, sy, bw, bh)
        self.blits[#self.blits + 1] = { src = src, dx = dx, dy = dy, sx = sx, sy = sy, w = bw, h = bh }
    end
    function bb:free() end
    return bb
end

local function makeMockDevice(screen, has_fl, is_color)
    local dev = { screen = screen, has_fl_colon_ok = false, has_fl_calls = 0 }
    function dev:hasFrontlight()
        self.has_fl_calls = self.has_fl_calls + 1
        if self == dev then self.has_fl_colon_ok = true end
        return has_fl == true
    end
    function dev:hasColorScreen() return is_color == true end
    return dev
end

local function makeMockSettings(initial)
    local rs = { global = {}, series = {}, device = {}, gen = 1 }
    for k, v in pairs(StreamReader.DEFAULT_SETTINGS) do
        rs.global[k] = v
    end
    rs.device.icon_label_mode = "icon_text"
    if type(initial) == "table" then
        for k, v in pairs(initial) do
            if k == "icon_label_mode" then
                rs.device[k] = v
            else
                rs.global[k] = v
            end
        end
    end
    function rs:getEffective(series_id)
        local eff, ov = {}, {}
        for k, v in pairs(self.global) do eff[k] = v end
        for k, v in pairs(self.device) do eff[k] = v end
        if series_id and type(self.series[series_id]) == "table" then
            for k, v in pairs(self.series[series_id]) do
                eff[k] = v
                ov[k] = true
            end
        end
        return eff, ov
    end
    function rs:setSetting(scope, series_id, key, val)
        if key == "icon_label_mode" or scope == "device" then
            self.device[key] = val
        elseif scope == "series" and series_id then
            self.series[series_id] = self.series[series_id] or {}
            self.series[series_id][key] = val
        else
            self.global[key] = val
        end
        self.gen = self.gen + 1
    end
    function rs:setBatch(scope, series_id, kvs)
        for k, v in pairs(kvs) do
            self:setSetting(scope, series_id, k, v)
        end
    end
    function rs:getRenderProfileGen() return self.gen end
    return rs
end

local function makeStubReader(opts)
    local o = type(opts) == "table" and opts or {}
    local rs = o.reader_settings or makeMockSettings(o.settings)
    local screen = o.screen or makeMockScreen(o.w or 600, o.h or 800, o.dpi or 167, o.night_mode)
    local calls = {
        prev_vol = 0, next_vol = 0, prev_slot = 0, next_slot = 0,
        settings_changed = {}, reset_ghost = 0,
    }
    local reader = {
        reader_settings = rs,
        screen = screen,
        device = o.device,
        ui_manager = o.ui_manager,
        calls = calls,
        zoomed = o.zoomed == true,
        has_prev_vol = o.has_prev_vol ~= false,
        has_next_vol = o.has_next_vol ~= false,
        cur_page = o.cur_page or 5,
        total_pages = o.total_pages or 20,
        swipe_governor = {
            resetGhosting = function() calls.reset_ghost = calls.reset_ghost + 1 end,
        },
        _remote_enabled = o.remote_enabled == true,
    }
    function reader:getSeriesId() return o.series_id or "s1" end
    function reader:getSeriesTitle() return "DemoSeries" end
    function reader:getBookTitle() return "Vol 1" end
    function reader:getScreenMetrics() return Theme.getScreenMetrics(self.screen) end
    function reader:getEffectiveSettings() return rs:getEffective(self:getSeriesId()) end
    function reader:getCurrentSlot() return { progress_page = self.cur_page, label = tostring(self.cur_page) } end
    function reader:getTotalPages() return self.total_pages end
    function reader:hasPrevVolume() return self.has_prev_vol end
    function reader:hasNextVolume() return self.has_next_vol end
    function reader:prevVolume() calls.prev_vol = calls.prev_vol + 1 end
    function reader:nextVolume() calls.next_vol = calls.next_vol + 1 end
    function reader:prevSlot() calls.prev_slot = calls.prev_slot + 1 end
    function reader:nextSlot() calls.next_slot = calls.next_slot + 1 end
    function reader:isQuadrantZoomActive() return self.zoomed end
    function reader:_isRemoteControlEnabled() return self._remote_enabled end
    function reader:onSettingsChanged(ev) calls.settings_changed[#calls.settings_changed + 1] = ev end
    return reader, rs, calls
end

local function containsCjk(s)
    return type(s) == "string" and s:find("[\228-\233]") ~= nil
end

local function assertRowNoOverlap(buttons, ctx, max_right)
    local prev_right = -1
    for i = 1, #buttons do
        local d = buttons[i].dimen
        assert.is_table(d, ctx .. "[" .. i .. "] missing dimen")
        assert.is_true(d.w > 0 and d.h > 0, ctx .. "[" .. i .. "] non-positive size")
        assert.is_true(d.x >= prev_right, string.format("[%s] overlap at #%d: x=%d < prev=%d", ctx, i, d.x, prev_right))
        assert.is_true((d.x + d.w) <= max_right, string.format("[%s] overflow at #%d: %d > %d", ctx, i, d.x + d.w, max_right))
        prev_right = d.x + d.w
    end
end

local function pickChoiceById(dlg, target_id)
    local choices = dlg:getCurrentPageChoices()
    for i = 1, #(dlg.menu_items or {}) do
        if dlg.menu_items[i].id == target_id then
            assert.is_table(choices[i], "missing choice button for " .. tostring(target_id))
            return choices[i]:onTap()
        end
    end
    error("choice id not found: " .. tostring(target_id))
end

describe("reader/reader_bars.lua & K1 lightweight reader chrome", function()
    before_each(function()
        I18n.setLanguageMode("zh_CN")
        Theme.setThemeMode("follow_host")
        Icons.freeAll()
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        Theme.setThemeMode("follow_host")
        Icons.freeAll()
    end)

    -- ========================================================================
    -- 1. Reader Top Bar Frontlight Always-Visible Redline (KO-P04)
    -- ========================================================================
    it("always displays explicit frontlight button on top bar in both icon_text & icon_only modes with 0 web button", function()
        for _, lang_case in ipairs({
            { lang = "zh_CN", expected = "☀ 亮度" },
            { lang = "en", expected = "☀ Light" },
        }) do
            I18n.setLanguageMode(lang_case.lang)
            for _, icon_mode in ipairs({ "icon_text", "icon_only" }) do
                local scr = makeMockScreen(758, 1024, 212)
                local ui = makeMockUIManager()
                local dev = makeMockDevice(scr, true, false)
                local reader = makeStubReader({
                    screen = scr, device = dev, ui_manager = ui,
                    settings = { icon_label_mode = icon_mode },
                })
                local chrome = ReaderChrome.new({
                    reader = reader, reader_settings = reader.reader_settings,
                    screen = scr, device = dev, ui_manager = ui,
                })
                chrome:showBars()
                local bb = makeTrackedBB(scr.w, scr.h)
                chrome:paintTo(bb, 0, 0)

                assert.is_true(dev.has_fl_colon_ok)
                assert.is_table(chrome.frontlight_button)
                assert.are.equal(lang_case.expected, chrome.frontlight_button.text)
                assert.are.equal(2, #chrome.top_bar.right_buttons)
                assert.are.equal("frontlight", chrome.top_bar.right_buttons[1].id)
                assert.are.equal("page_favorite", chrome.top_bar.right_buttons[2].id)
                -- Zero web reader button anywhere in top bar
                for i = 1, #chrome.top_bar.right_buttons do
                    assert.is_nil(tostring(chrome.top_bar.right_buttons[i].text or ""):lower():find("web", 1, true))
                end

                -- Top bar uses 16-level surface_subtle bg + tokens.divider hairline
                local tokens = Theme.resolvePaletteTokens(scr)
                assert.are.equal(tokens.surface_subtle, chrome.top_bar.bg)
                assert.are.equal(tokens.surface_subtle, bb.rects[1].color)
                assert.are.equal(tokens.divider, bb.rects[2].color)

                -- Tap broadcasts ShowFlDialog via two-arg onTapSelect
                local fd = chrome.frontlight_button.dimen
                assert.is_true(chrome:onTapSelect(nil, { pos = { x = fd.x + 4, y = fd.y + 4 } }))
                assert.are.equal(1, #ui.broadcasts)
                assert.is_true(
                    ui.broadcasts[1].name == "ShowFlDialog" or ui.broadcasts[1].handler == "onShowFlDialog"
                )
                chrome:onCloseWidget()
            end
        end

        -- Device:hasFrontlight() == false -> no frontlight button
        local scr_no = makeMockScreen(758, 1024, 212)
        local dev_no = makeMockDevice(scr_no, false, false)
        local chrome_no = ReaderChrome.new({
            screen = scr_no, device = dev_no, ui_manager = makeMockUIManager(),
        })
        assert.is_nil(chrome_no.frontlight_button)
        assert.are.equal(1, #chrome_no.top_bar.right_buttons)
        assert.are.equal("page_favorite", chrome_no.top_bar.right_buttons[1].id)
        chrome_no:onCloseWidget()
    end)

    -- ========================================================================
    -- 2. Compact Borderless Jump Bar (LTR/RTL, Enabled/Disabled, 600x800@1.30x)
    -- ========================================================================
    it("renders compact borderless jump bar with LTR/RTL mirroring, callbacks & zero overlap at 600x800 @ 1.30x", function()
        for _, lang in ipairs({ "zh_CN", "en" }) do
            I18n.setLanguageMode(lang)
            local scr = makeMockScreen(600, 800, 167)
            local ui = makeMockUIManager()
            local reader, rs, calls = makeStubReader({
                screen = scr, ui_manager = ui, settings = { reading_mode = "ltr" },
                has_prev_vol = false, has_next_vol = true, cur_page = 5, total_pages = 20,
            })
            local chrome = ReaderChrome.new({
                reader = reader, reader_settings = rs, screen = scr, ui_manager = ui, text_scale = 1.30,
            })
            chrome:showBars()
            local bb = makeTrackedBB(600, 800)
            chrome:paintTo(bb, 0, 0)

            -- LTR order & glyphs
            local j_ltr = chrome:getJumpBarButtons()
            assert.are.same(
                { "prev_vol", "step_prev", "page_indicator", "step_next", "next_vol" },
                { j_ltr[1].id, j_ltr[2].id, j_ltr[3].id, j_ltr[4].id, j_ltr[5].id }
            )
            assert.are.same({ "«", "‹", "5 / 20", "›", "»" }, {
                j_ltr[1].text, j_ltr[2].text, j_ltr[3].text, j_ltr[4].text, j_ltr[5].text,
            })
            -- All 4 arrow buttons are borderless (0px), disabled prev_vol ignores tap
            assert.are.equal(0, j_ltr[1].border)
            assert.are.equal(0, j_ltr[2].border)
            assert.are.equal(0, j_ltr[4].border)
            assert.are.equal(0, j_ltr[5].border)
            assert.is_false(j_ltr[1].enabled)
            assert.is_true(j_ltr[5].enabled)
            assertRowNoOverlap(j_ltr, lang .. ":LTR:jump", 600)

            -- Tap callbacks
            j_ltr[1]:onTap()
            assert.are.equal(0, calls.prev_vol)
            j_ltr[2]:onTap()
            assert.are.equal(1, calls.prev_slot)
            j_ltr[4]:onTap()
            assert.are.equal(1, calls.next_slot)
            j_ltr[5]:onTap()
            assert.are.equal(1, calls.next_vol)
            j_ltr[3]:onTap()
            assert.is_table(chrome.active_jump_dialog)
            chrome.active_jump_dialog:close()

            -- RTL mirroring flips IDs while keeping left-to-right directional arrows « ‹ <page> › »
            reader.has_prev_vol = true
            rs:setSetting("global", nil, "reading_mode", "default_rtl")
            chrome:syncFromReader()
            chrome:paintTo(makeTrackedBB(600, 800), 0, 0)
            local j_rtl = chrome:getJumpBarButtons()
            assert.are.same(
                { "next_vol", "step_next", "page_indicator", "step_prev", "prev_vol" },
                { j_rtl[1].id, j_rtl[2].id, j_rtl[3].id, j_rtl[4].id, j_rtl[5].id }
            )
            assert.are.same({ "«", "‹", "5 / 20", "›", "»" }, {
                j_rtl[1].text, j_rtl[2].text, j_rtl[3].text, j_rtl[4].text, j_rtl[5].text,
            })
            assertRowNoOverlap(j_rtl, lang .. ":RTL:jump", 600)
            chrome:onCloseWidget()
        end
    end)

    -- ========================================================================
    -- 3. Bottom 5-Key Dual-Mode SVG Action Bar (Zero White-Box & Zero Truncation)
    -- ========================================================================
    it("switches 5-key SVG bar between icon_text & icon_only, blends 0-white-box stamps in light/dark & fits 600x800@1.30x", function()
        local tmp_dir = makeTempDir("rbars_prefs")
        local ok_test, err_test = pcall(function()
            local storage_opts = { data_dir = tmp_dir .. "/data", settings_dir = tmp_dir .. "/settings", ffi_util = false }
            Storage.ensureZones(storage_opts)
            local cfg = Storage.loadConfig(storage_opts)
            local node = Storage.ensureDeviceNode(cfg, "dev-bars-1")
            node.device_prefs.icon_label_mode = "icon_only"
            assert(Storage.saveConfig(cfg, storage_opts))

            -- Reads icon_label_mode from real ReaderSettings / Storage seamlessly
            local real_rs = ReaderSettings.new({
                storage = Storage,
                storage_opts = storage_opts,
                device_id = "dev-bars-1",
                scheduler = makeMockUIManager(),
                screen = makeMockScreen(600, 800, 167),
            })
            local scr_pref = makeMockScreen(600, 800, 167)
            local chrome_pref = ReaderChrome.new({
                reader_settings = real_rs,
                screen = scr_pref,
                ui_manager = makeMockUIManager(),
            })
            assert.are.equal("icon_only", chrome_pref:_resolveIconLabelMode())
            chrome_pref:onCloseWidget()

            -- Check icon_text vs icon_only, 3dp active bars, light (0xEE) & dark (0x11) zero-white-box stamps
            for _, theme_case in ipairs({
                { mode = "light", expected_bg_byte = 0xEE },
                { mode = "dark", expected_bg_byte = 0x11 },
            }) do
                Theme.setThemeMode(theme_case.mode)
                for _, lang in ipairs({ "zh_CN", "en" }) do
                    I18n.setLanguageMode(lang)
                    local scr = makeMockScreen(600, 800, 167)
                    local reader, rs = makeStubReader({
                        screen = scr,
                        ui_manager = makeMockUIManager(),
                        zoomed = true,
                        settings = { auto_crop = true, icon_label_mode = "icon_text" },
                    })
                    local chrome = ReaderChrome.new({
                        reader = reader,
                        reader_settings = rs,
                        screen = scr,
                        ui_manager = reader.ui_manager,
                        text_scale = 1.30,
                    })
                    chrome:showBars()

                    -- Mode A: icon_text (default)
                    local bb_it = makeTrackedBB(600, 800)
                    chrome:paintTo(bb_it, 0, 0)
                    local act_it = chrome:getActionBarButtons()
                    assert.are.equal(5, #act_it)
                    assertRowNoOverlap(act_it, lang .. ":" .. theme_case.mode .. ":icon_text", 600)
                    assert.are.equal(5, #bb_it.icons)

                    local expected_icons = { "reader_mode", "rotate", "crop", "zoom", "settings" }
                    for i = 1, 5 do
                        assert.are.equal(expected_icons[i], bb_it.icons[i].icon_id)
                        local corner = bb_it.icons[i].stamp:getPixel(0, 0).a
                        assert.are.equal(theme_case.expected_bg_byte, corner)
                        assert.are_not.equal(0xFF, corner)
                        -- Label fits inside button width with 0 truncation
                        local pt = Theme.scaleFont(act_it[i].font_size or 12, act_it[i].text_scale)
                        local tw = Theme.measureText(act_it[i].label, pt, act_it[i].selected == true)
                        assert.is_true(tw <= act_it[i].dimen.w - 4,
                            string.format("[%s] %q width %d > %d", lang, act_it[i].label, tw, act_it[i].dimen.w - 4))
                        if lang == "en" then
                            assert.is_false(containsCjk(act_it[i].label))
                        end
                    end
                    -- Active toggles (auto_crop #3, zoom_hd #4) paint centered >= 3px indicator bar; inactive do not
                    assert.is_nil(act_it[1]._active_bar_rect)
                    assert.is_nil(act_it[2]._active_bar_rect)
                    assert.is_table(act_it[3]._active_bar_rect)
                    assert.is_true(act_it[3]._active_bar_rect.h >= 3)
                    assert.is_table(act_it[4]._active_bar_rect)
                    assert.is_true(act_it[4]._active_bar_rect.h >= 3)
                    assert.is_nil(act_it[5]._active_bar_rect)

                    -- Mode B: live switch to icon_only via reader_settings
                    rs:setSetting("device", nil, "icon_label_mode", "icon_only")
                    chrome:syncFromReader()
                    local bb_io = makeTrackedBB(600, 800)
                    chrome:paintTo(bb_io, 0, 0)
                    local act_io = chrome:getActionBarButtons()
                    assert.are.equal(5, #bb_io.icons)
                    assert.is_table(act_io[3]._active_bar_rect)
                    assert.is_table(act_io[4]._active_bar_rect)
                    -- Zero bottom action button text painted in icon_only mode
                    local act_top = act_io[1].dimen.y
                    for t = 1, #bb_io.texts do
                        assert.is_true(bb_io.texts[t].y < act_top, "icon_only painted unexpected text: " .. bb_io.texts[t].text)
                    end
                    for i = 1, 5 do
                        assert.are.equal("", act_io[i].text)
                        assert.are.equal(theme_case.expected_bg_byte, bb_io.icons[i].stamp:getPixel(0, 0).a)
                    end
                    chrome:onCloseWidget()
                end
            end
        end)
        removeTree(tmp_dir)
        assert.is_true(ok_test, tostring(err_test))
    end)

    -- ========================================================================
    -- 4. All 5 Independent Semantic Long-Press Quick Panels (Dual-Arg Routing)
    -- ========================================================================
    it("routes all 5 bottom action buttons to distinct semantic long-press panels via onHoldSelect(nil, ges)", function()
        local scr = makeMockScreen(758, 1024, 212)
        local ui = makeMockUIManager()
        local toasts = {}
        local reader, rs, calls = makeStubReader({
            screen = scr, ui_manager = ui, remote_enabled = true,
            settings = {
                reading_mode = "default_rtl", dual_page_mode = "off",
                split_wide_pages = false, screen_rotation = "auto", levels_enabled = false,
            },
        })
        local chrome = ReaderChrome.new({
            reader = reader, reader_settings = rs, screen = scr, ui_manager = ui,
            on_toast = function(msg) toasts[#toasts + 1] = msg end,
        })
        chrome:showBars()
        chrome:paintTo(makeTrackedBB(scr.w, scr.h), 0, 0)

        local function holdBtn(idx, use_direct)
            local btn = chrome:getActionBarButtons()[idx]
            local ges = { pos = { x = btn.dimen.x + 6, y = btn.dimen.y + 6 } }
            if use_direct then
                return chrome:handleHold(ges)
            end
            return chrome:onHoldSelect(nil, ges)
        end

        -- Btn 1: reading_mode -> 5-option Quick Layout/Mode ChoiceDialog
        assert.is_true(holdBtn(1, false))
        local dlg1 = chrome.active_choice_dialog
        assert.is_table(dlg1)
        assert.are.equal(5, #dlg1.menu_items)
        assert.are.same(
            { "single_rtl", "single_ltr", "split_wide", "dual_landscape", "dual_always" },
            { dlg1.menu_items[1].id, dlg1.menu_items[2].id, dlg1.menu_items[3].id, dlg1.menu_items[4].id, dlg1.menu_items[5].id }
        )
        pickChoiceById(dlg1, "dual_always")
        local eff1 = rs:getEffective("s1")
        assert.are.equal("always", eff1.dual_page_mode)
        assert.is_false(eff1.split_wide_pages)
        assert.is_nil(chrome.active_choice_dialog)

        -- Direct handleHold(ges) also opens Btn 1 and switches cleanly to single_ltr
        assert.is_true(holdBtn(1, true))
        pickChoiceById(chrome.active_choice_dialog, "single_ltr")
        local eff1b = rs:getEffective("s1")
        assert.are.equal("ltr", eff1b.reading_mode)
        assert.are.equal("off", eff1b.dual_page_mode)

        -- Btn 2: rotation -> 4-way Screen Rotation ChoiceDialog (closes prior open dialog safely)
        assert.is_true(holdBtn(1, false))
        local prev_dlg = chrome.active_choice_dialog
        assert.is_true(holdBtn(2, false))
        assert.is_true(prev_dlg._closed)
        local dlg2 = chrome.active_choice_dialog
        assert.is_table(dlg2)
        assert.are.equal(4, #dlg2.menu_items)
        pickChoiceById(dlg2, "landscape")
        assert.are.equal("landscape", rs:getEffective("s1").screen_rotation)

        -- Btn 3: auto_crop -> 4-preset Levels LUT ChoiceDialog (Off / Soft / Std / Strong)
        assert.is_true(holdBtn(3, false))
        local dlg3 = chrome.active_choice_dialog
        assert.is_table(dlg3)
        assert.are.same(
            { "off", "soft", "standard", "strong" },
            { dlg3.menu_items[1].id, dlg3.menu_items[2].id, dlg3.menu_items[3].id, dlg3.menu_items[4].id }
        )
        local sc_before = #calls.settings_changed
        pickChoiceById(dlg3, "strong")
        local eff3 = rs:getEffective("s1")
        assert.is_true(eff3.levels_enabled)
        assert.are.equal(20, eff3.levels_black_point)
        assert.are.equal(80, eff3.levels_white_point)
        assert.are.equal(42, eff3.levels_gamma)
        assert.is_true(#calls.settings_changed > sc_before)

        -- Soft preset & Off preset
        assert.is_true(holdBtn(3, true))
        pickChoiceById(chrome.active_choice_dialog, "soft")
        local eff3s = rs:getEffective("s1")
        assert.is_true(eff3s.levels_enabled)
        assert.are.equal(6, eff3s.levels_black_point)
        assert.are.equal(94, eff3s.levels_white_point)
        assert.are.equal(48, eff3s.levels_gamma)

        assert.is_true(holdBtn(3, false))
        pickChoiceById(chrome.active_choice_dialog, "off")
        assert.is_false(rs:getEffective("s1").levels_enabled)

        -- Btn 4: zoom_hd -> Immediate full-screen ghosting wipe setDirty("all", "full") + Toast
        local dirty_before = #ui.dirty
        assert.is_true(holdBtn(4, false))
        assert.are.equal(1, calls.reset_ghost)
        assert.are.equal(dirty_before + 1, #ui.dirty)
        assert.are.equal("all", ui.dirty[#ui.dirty].target)
        assert.are.equal("full", ui.dirty[#ui.dirty].mode)
        assert.are.equal("已完成全刷消残影", toasts[#toasts])
        assert.are.equal("已完成全刷消残影", chrome._last_toast_text)

        -- English toast & quick dialogs have zero CJK residue
        I18n.setLanguageMode("en")
        chrome:syncFromReader()
        assert.is_true(holdBtn(4, false))
        assert.are.equal("Full refresh complete", toasts[#toasts])
        assert.is_true(holdBtn(1, false))
        assert.is_false(containsCjk(chrome.active_choice_dialog.title))
        for i = 1, #chrome.active_choice_dialog.menu_items do
            assert.is_false(containsCjk(chrome.active_choice_dialog.menu_items[i].label))
        end
        chrome.active_choice_dialog:close()

        -- Btn 5: settings -> Native Frontlight ShowFlDialog broadcast via onHoldSelect(nil, ges)
        assert.are.equal(0, #ui.broadcasts)
        assert.is_true(holdBtn(5, false))
        assert.are.equal(1, #ui.broadcasts)
        assert.is_true(
            ui.broadcasts[1].name == "ShowFlDialog" or ui.broadcasts[1].handler == "onShowFlDialog"
        )
        chrome:onCloseWidget()
    end)

    -- ========================================================================
    -- 5. Adaptive-Height Reader Settings Drawer (fixed_height == false)
    -- ========================================================================
    it("opens adaptive-height settings drawer that shrinks cleanly across tabs/pages with full-screen dirty wipe", function()
        -- MonoBottomSheet standalone default stays fixed_height == true
        local default_sheet = ModalSheet.MonoBottomSheet:new{
            title = "Default",
            blocks = { Theme.MonoToggleRow:new{ title = "Row", width = 560 } },
            width = 600,
            max_height = 480,
            screen = makeMockScreen(600, 800, 167),
        }
        assert.is_true(default_sheet.fixed_height)

        local scr = makeMockScreen(1072, 1448, 300)
        local ui = makeMockUIManager()
        local dev = makeMockDevice(scr, true, false)
        local reader, rs = makeStubReader({ screen = scr, device = dev, ui_manager = ui })
        local chrome = ReaderChrome.new({
            reader = reader,
            reader_settings = rs,
            screen = scr,
            device = dev,
            ui_manager = ui,
        })

        local sheet = chrome:openSettingsDrawer({ tab = ReaderChrome.TAB_READING_MODE })
        assert.is_false(sheet.fixed_height)
        assert.is_true(sheet.subtle_dividers)
        assert.is_true(sheet:getPageCount() >= 2)

        sheet:paintTo(makeTrackedBB(scr.w, scr.h), 0, 0)
        local h_tab0_p1 = sheet.sheet_dimen.h
        assert.is_true(h_tab0_p1 <= sheet.max_height)

        -- Advancing to shorter last page shrinks sheet height and triggers full-screen "all" dirty wipe
        ui.dirty = {}
        sheet:setPage(sheet:getPageCount())
        local h_tab0_last = sheet.sheet_dimen.h
        assert.is_true(h_tab0_last < h_tab0_p1)
        assert.is_true(#ui.dirty >= 1)
        assert.are.equal("all", ui.dirty[#ui.dirty].target)
        assert.are.equal("ui", ui.dirty[#ui.dirty].mode)

        -- Switching from tall Tab 0 (page 1) to shorter Tab 2 (6 blocks) shrinks height & dirties "all"
        sheet:setPage(1)
        assert.are.equal(h_tab0_p1, sheet.sheet_dimen.h)
        ui.dirty = {}
        chrome:selectSettingsTab(ReaderChrome.TAB_COLOR_FILTER)
        local h_tab2 = sheet.sheet_dimen.h
        assert.is_true(h_tab2 < h_tab0_p1)
        assert.is_true(h_tab2 <= sheet.max_height)
        local saw_all_dirty = false
        for i = 1, #ui.dirty do
            if ui.dirty[i].target == "all" and ui.dirty[i].mode == "ui" then
                saw_all_dirty = true
                break
            end
        end
        assert.is_true(saw_all_dirty)

        -- Closing adaptive drawer also dirties "all" cleanly
        ui.dirty = {}
        sheet:close()
        assert.are.equal("all", ui.dirty[#ui.dirty].target)
        chrome:onCloseWidget()
    end)
end)
