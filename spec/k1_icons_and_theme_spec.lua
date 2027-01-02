--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Black-box verification suite for K1 visual refinements, zero-white-box TYPE_BB8
SVG icons, 16-level e-ink theme tokens, 1.1A dual-mode 6-Tab bottom bar
(`icon_text` / `icon_only`), dual top-bar search + always-visible frontlight
button (`KO-P04`), compact 5-key `EinkPagerBar`, and `#25-2A` virtual chapter
zero-modal `[合集]` / `[Pack]` badge compatibility (`KO-P07`).
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s) return s end
end

local lfs = require("lfs")
local Icons = require("ui/icons")
local ThemeTokens = require("ui/theme_tokens")
local Theme = require("ui/theme")
local Widgets = require("ui/widgets")
local ModalSheet = require("ui/modal_sheet")
local Storage = require("storage")
local Launcher = require("launcher")
local HttpWorker = require("http_worker")
local I18n = require("ui/i18n")
local EinkShell = require("ui/eink_shell")
local DetailView = require("ui/detail_view")
local DetailHelpers = require("ui/detail_helpers")
local ReaderSettings = require("reader/reader_settings")

local tmp_seq = 0

local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "k1_spec") .. "_" .. tostring(tmp_seq)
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
        w = w, h = h, dpi = dpi, night_mode = night_mode == true,
        getWidth = function(s) return s.w end,
        getHeight = function(s) return s.h end,
        getDPI = function(s) return s.dpi end,
    }
end

local function makeMockUIManager()
    local ui = { shown = {}, closed = {}, dirty_calls = {}, scheduled = {}, broadcasts = {} }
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
        self.icons[#self.icons + 1] = { x = x, y = y, size = size, icon_id = icon_id, fg = fg, bg = bg, stamp = stamp }
    end
    function bb:blitFrom(src, dx, dy, sx, sy, bw, bh)
        self.blits[#self.blits + 1] = { src = src, dx = dx, dy = dy, sx = sx, sy = sy, w = bw, h = bh }
    end
    function bb:free() end
    return bb
end

local function makeStrictRgb32Pixel(r, g, b, alpha)
    -- Mimics KOReader ColorRGB32 cdata: exposes r/g/b/alpha & :getAlpha(), throws on `.a`!
    return setmetatable({ r = r, g = g, b = b, alpha = alpha, getAlpha = function(s) return s.alpha end }, {
        __index = function(_tbl, key)
            if key == "a" then error("forbidden ColorRGB32.a access") end
            return nil
        end,
    })
end

local function makeMockDevice(screen, has_fl)
    local dev = {
        model = "KoboClara2E", screen = screen,
        hasKeys = function() return true end,
        hasColorScreen = function() return false end,
        hasBattery = function() return true end,
        getPowerDevice = function()
            return { getCapacity = function() return 82 end, isCharging = function() return false end }
        end,
    }
    function dev:hasFrontlight() return has_fl == true end
    return dev
end

local function makeStubApi()
    return {
        server_url = "https://manga.example.com:8443",
        api_key = "fk115_k1_test_01", -- privacy-scan: allow-test-fixture
        listLibraries = function(_s, cb) cb(true, { { id = "l1", name = "Main" } }) end,
        listBookshelfSeries = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listContinueReading = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listCollections = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listReadLists = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listHistory = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
    }
end

-- ============================================================================
-- 1. ui/icons.lua: Zero-White-Box SVG -> TYPE_BB8 Blending, Fallback & LRU
-- ============================================================================

describe("ui/icons TYPE_BB8 SVG stamp engine", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("icons")
        Icons.freeAll()
        Icons.resetStats()
    end)

    after_each(function()
        Icons.freeAll()
        removeTree(tmp_dir)
    end)

    it("blends SVG ColorRGB32 alpha onto subtle gray (0xEE) & dark (0x00) with 0 white-box patch and frees src_bb", function()
        -- Create a dummy SVG file on disk so resolveSvgPath finds it deterministically
        local svg_path = tmp_dir .. "/home.svg"
        local fh = assert(io.open(svg_path, "wb"))
        fh:write("<svg/>")
        fh:close()

        local freed_sources = {}
        local fake_render_image = {
            renderSVGImageFile = function(_self, _path, w, h)
                local src = {
                    w = w,
                    h = h,
                    freed = false,
                    getWidth = function(s) return s.w end,
                    getHeight = function(s) return s.h end,
                    getPixel = function(_s, x, y)
                        -- Corner pixels transparent (alpha=0); center stroke opaque (alpha=255); ring half (alpha=128)
                        if x == 0 and y == 0 then
                            return makeStrictRgb32Pixel(0, 0, 0, 0)
                        elseif x == 12 and y == 12 then
                            return makeStrictRgb32Pixel(0, 0, 0, 255)
                        elseif x == 11 and y == 12 then
                            return makeStrictRgb32Pixel(0, 0, 0, 128)
                        end
                        return makeStrictRgb32Pixel(0, 0, 0, 0)
                    end,
                    free = function(s)
                        s.freed = true
                        freed_sources[#freed_sources + 1] = s
                    end,
                }
                return src, true
            end,
        }

        -- Case A: Subtle gray background (0xEE) + pure black foreground (0x00)
        local stamp_gray, src_kind = Icons.getStamp("home", 24, 0x00, 0xEE, {
            search_dirs = { tmp_dir },
            render_image = fake_render_image,
            blitbuffer = false,
        })
        assert.are.equal("svg", src_kind)
        assert.is_table(stamp_gray)
        assert.are.equal(1, #freed_sources)
        assert.is_true(freed_sources[1].freed)
        -- Transparent corner MUST equal bg_gray (0xEE), NEVER 0xFF white box!
        assert.are.equal(0xEE, stamp_gray:getPixel(0, 0).a)
        assert.are_not.equal(0xFF, stamp_gray:getPixel(0, 0).a)
        -- Opaque center MUST equal fg_gray (0x00)
        assert.are.equal(0x00, stamp_gray:getPixel(12, 12).a)
        -- Semi-transparent pixel follows exact integer blend formula
        local expected_mid = math.floor((0xEE * (255 - 128) + 0x00 * 128 + 127) / 255)
        assert.are.equal(expected_mid, stamp_gray:getPixel(11, 12).a)

        -- Case B: Dark background (0x00) + white foreground (0xFF)
        local stamp_dark = Icons.getStamp("home", 24, "#FFFFFF", "#000000", {
            search_dirs = { tmp_dir },
            render_image = fake_render_image,
            blitbuffer = false,
        })
        assert.are.equal(2, #freed_sources)
        assert.is_true(freed_sources[2].freed)
        assert.are.equal(0x00, stamp_dark:getPixel(0, 0).a)
        assert.are.equal(0xFF, stamp_dark:getPixel(12, 12).a)

        -- Case C: Error inside pixel read still immediately frees src_bb and falls back cleanly to vector
        local err_freed = false
        local bad_render_image = {
            renderSVGImageFile = function(_self, _path, w, h)
                return {
                    w = w,
                    h = h,
                    getWidth = function(s) return s.w end,
                    getHeight = function(s) return s.h end,
                    getPixel = function() error("simulated decode error") end,
                    free = function() err_freed = true end,
                }, true
            end,
        }
        local fallback_stamp, fb_source = Icons.getStamp("home", 24, 0x22, 0xEE, {
            search_dirs = { tmp_dir },
            render_image = bad_render_image,
            blitbuffer = false,
        })
        assert.is_true(err_freed)
        assert.are.equal("vector", fb_source)
        assert.are.equal(0xEE, fallback_stamp:getPixel(0, 0).a)
    end)

    it("renders 2x supersampled vector fallback stamps for non-SVG icons with zero white-box border", function()
        local ids = { "history", "frontlight", "download", "offline", "search", "nonexistent_icon" }
        for i = 1, #ids do
            local st, kind = Icons.getStamp(ids[i], 24, 0x00, 0xEE, { force_vector = true, blitbuffer = false })
            assert.are.equal("vector", kind)
            assert.are.equal(24, st:getWidth())
            assert.are.equal(24, st:getHeight())
            -- All 4 corners must equal bg_gray (0xEE), never 0xFF white box
            assert.are.equal(0xEE, st:getPixel(0, 0).a)
            assert.are.equal(0xEE, st:getPixel(23, 0).a)
            assert.are.equal(0xEE, st:getPixel(0, 23).a)
            assert.are.equal(0xEE, st:getPixel(23, 23).a)
            -- Must actually draw foreground strokes (some pixel darker than bg_gray)
            local saw_ink = false
            for y = 0, 23 do
                for x = 0, 23 do
                    if st:getPixel(x, y).a < 0xEE then
                        saw_ink = true
                        break
                    end
                end
                if saw_ink then break end
            end
            assert.is_true(saw_ink, "vector stamp must render visible foreground strokes for " .. ids[i])
        end
    end)

    it("enforces MAX_CACHE_ENTRIES = 48 with automatic :free() eviction and Icons.freeAll() cleanup", function()
        assert.are.equal(48, Icons.MAX_CACHE_ENTRIES)
        local stamps = {}
        for i = 1, 56 do
            local st = Icons.getStamp("history", 24, i, 0xEE, { force_vector = true, blitbuffer = false })
            stamps[i] = st
        end
        local stats = Icons.getStats()
        assert.are.equal(48, stats.count)
        assert.are.equal(8, stats.evictions)
        assert.are.equal(8, stats.freed)
        assert.is_true(stats.approx_bytes < 30 * 1024)
        -- Oldest 8 stamps were explicitly freed; newest 48 remain live
        for i = 1, 8 do
            assert.is_true(stamps[i].freed)
        end
        for i = 9, 56 do
            assert.is_false(stamps[i].freed)
        end

        local released = Icons.freeAll()
        assert.are.equal(48, released)
        assert.are.equal(0, Icons.getStats().count)
        for i = 9, 56 do
            assert.is_true(stamps[i].freed)
        end
    end)

    it("explicitly frees temporary TYPE_BB8 stamp in Icons.paint when opts.no_cache == true (P2-2)", function()
        local free_count = 0
        local fake_bb_mod = {
            TYPE_BB8 = 1,
            Color8 = function(v) return v end,
            new = function(w, h)
                return {
                    w = w,
                    h = h,
                    getWidth = function(s) return s.w end,
                    getHeight = function(s) return s.h end,
                    setPixel = function() end,
                    free = function() free_count = free_count + 1 end,
                }
            end,
        }
        local target_bb = makeTrackedBB(120, 120)
        assert.is_true(Icons.paint(target_bb, "home", 4, 4, 24, 0x00, 0xEE, {
            no_cache = true,
            force_vector = true,
            blitbuffer = fake_bb_mod,
        }))
        assert.are.equal(1, free_count)
        assert.are.equal(1, #target_bb.blits)
        assert.are.equal(0, Icons.getStats().count)

        -- Cached paint preserves stamp until Icons.freeAll().
        assert.is_true(Icons.paint(target_bb, "home", 32, 4, 24, 0x00, 0xEE, {
            force_vector = true,
            blitbuffer = fake_bb_mod,
        }))
        assert.are.equal(1, free_count)
        assert.are.equal(1, Icons.getStats().count)
        Icons.freeAll()
        assert.are.equal(2, free_count)
    end)
end)

-- ============================================================================
-- 2. ui/theme_tokens.lua & ui/theme.lua: 16-Level Tokens & Primitives
-- ============================================================================

describe("ui/theme_tokens 16-level e-ink tokens and drawing primitives", function()
    after_each(function()
        Theme.setThemeMode("follow_host")
    end)

    it("preserves Theme.RADIUS == 0 while exposing semantic micro-radius, active bar, and 16-level day/night palettes", function()
        assert.are.equal(0, Theme.RADIUS)
        assert.are.equal(4, Theme.SUBTLE_RADIUS)
        assert.are.equal(10, Theme.PILL_RADIUS)
        assert.are.equal(3, Theme.ACTIVE_BAR_H)
        assert.are.equal("icon_text", Theme.DEFAULT_ICON_LABEL_MODE)
        assert.are.equal("icon_only", Theme.normalizeIconLabelMode("icon_only"))
        assert.are.equal("icon_text", Theme.normalizeIconLabelMode("icon_text"))
        assert.are.equal("icon_text", Theme.normalizeIconLabelMode("invalid"))

        local light_scr = makeMockScreen(600, 800, 167, false)
        Theme.setThemeMode("light", light_scr)
        local lt = Theme.resolvePaletteTokens(light_scr)
        assert.are.equal("#FFFFFF", lt.surface)
        assert.are.equal("#EEEEEE", lt.surface_subtle)
        assert.are.equal("#DDDDDD", lt.surface_tint)
        assert.are.equal("#DDDDDD", lt.divider)
        assert.are.equal("#BBBBBB", lt.border_subtle)
        assert.are.equal("#555555", lt.ink_muted)
        assert.are.equal("#222222", lt.ink_secondary)
        assert.are.equal("#000000", lt.ink)

        Theme.setThemeMode("dark", light_scr)
        local dk = Theme.resolvePaletteTokens(light_scr)
        assert.are.equal("#000000", dk.surface)
        assert.are.equal("#111111", dk.surface_subtle)
        assert.are.equal("#222222", dk.surface_tint)
        assert.are.equal("#333333", dk.divider)
        assert.are.equal("#555555", dk.border_subtle)
        assert.are.equal("#AAAAAA", dk.ink_muted)
        assert.are.equal("#DDDDDD", dk.ink_secondary)
        assert.are.equal("#FFFFFF", dk.ink)

        -- Subtle divider, rounded border, and 3dp centered active indicator bar draw cleanly
        local bb = makeTrackedBB(600, 800)
        Theme.paintSubtleDivider(bb, 0, 40, 600, light_scr)
        assert.are.equal(dk.divider, bb.rects[1].color)
        assert.are.equal(1, bb.rects[1].h)

        Theme.paintRoundedBorder(bb, 10, 50, 120, 36, Theme.SUBTLE_RADIUS, dk.border_subtle, 1)
        assert.is_true(#bb.rects > 1)

        local bar_rect = Theme.paintActiveIndicatorBar(bb, 100, 795, 100, light_scr)
        assert.is_table(bar_rect)
        assert.is_true(bar_rect.w >= 24 and bar_rect.w <= 44)
        assert.is_true(bar_rect.h >= 3)
        assert.are.equal(dk.accent_bg, bar_rect.color)
        -- Centered within [100, 200]
        local bar_center = bar_rect.x + bar_rect.w / 2
        assert.is_true(math.abs(bar_center - 150) <= 1.0)
        assert.are.equal(0xFF, ThemeTokens.LIGHT_BYTES.surface)
        assert.are.equal(0x11, ThemeTokens.DARK_BYTES.surface_subtle)
    end)
end)

-- ============================================================================
-- 3. 1.1A Dual-Mode 6-Tab Bar, Top Bar Search + Frontlight (KO-P04), Pager & #25-2A
-- ============================================================================

describe("K1 1.1A dual-mode tabs, top-bar search+frontlight, 5-key pager, and #25-2A virtual chapters", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("k1_ui")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_k1_ui_01", -- privacy-scan: allow-test-fixture
        }, storage_opts))
        Theme.setThemeMode("follow_host")
        I18n.setLanguageMode("auto")
        Icons.freeAll()
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        Theme.setThemeMode("follow_host")
        Icons.freeAll()
        HttpWorker.closeAll()
        Launcher.resetState()
        removeTree(tmp_dir)
    end)

    it("defaults to icon_text, switches to icon_only in device_prefs with instant full refresh, and fits 600x800@1.30x en", function()
        I18n.setLanguageMode("en")
        local cfg = Storage.loadConfig(storage_opts)
        local node = Storage.ensureDeviceNode(cfg, "k1-dev-6")
        node.device_prefs.text_scale = 1.30
        node.device_prefs.language = "en"
        assert(Storage.saveConfig(cfg, storage_opts))

        local scr = makeMockScreen(600, 800, 167, false)
        local ui = makeMockUIManager()
        local dev = makeMockDevice(scr, true)
        local shell = EinkShell:new{
            device_id = "k1-dev-6",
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

        -- Default mode is icon_text
        assert.are.equal("icon_text", shell.icon_label_mode)
        assert.are.equal(6, #shell._tab_buttons)
        local bb_text = makeTrackedBB(600, 800)
        shell[1] = nil
        shell:paintTo(bb_text, 0, 0)

        local sum_w = 0
        local icon_text_h = shell._tab_buttons[1]:getSize().h
        local expected_labels = { "Home", "Library", "Saved", "Lists", "History", "Settings" }
        for i = 1, 6 do
            local tab = shell._tab_buttons[i]
            assert.are.equal(expected_labels[i], tab.text)
            assert.are.equal("icon_text", tab.icon_label_mode)
            sum_w = sum_w + tab.dimen.w
            if i > 1 then
                assert.is_true((shell._tab_buttons[i - 1].dimen.x + shell._tab_buttons[i - 1].dimen.w) <= tab.dimen.x)
            end
            assert.is_true((tab.dimen.x + tab.dimen.w) <= 600)
            local pt = Theme.scaleFont(tab.font_size, tab.text_scale)
            assert.is_true(Theme.measureText(tab.text, pt, tab.bold) <= tab.dimen.w)
        end
        assert.are.equal(600, sum_w)
        assert.is_table(shell._tab_buttons[1]._active_bar_rect)
        assert.is_nil(shell._tab_buttons[2]._active_bar_rect)

        -- Switch to icon_only via embedded SettingsView Display tab
        shell:switchTab("settings")
        local sv = shell._embedded_settings
        sv:setPage("display")
        assert.is_table(sv._icon_label_mode_chips)
        assert.are.equal(2, #sv._icon_label_mode_chips)
        assert.is_false((sv:setDevicePref("icon_label_mode", "bogus")))

        local dirty_before = #ui.dirty_calls
        assert.is_true((sv:setDevicePref("icon_label_mode", "icon_only")))
        assert.are.equal("icon_only", shell.icon_label_mode)

        -- Persisted strictly to cfg.devices[device_id].device_prefs, never cfg.global
        local persisted = Storage.loadConfig(storage_opts)
        assert.are.equal("icon_only", persisted.devices["k1-dev-6"].device_prefs.icon_label_mode)
        assert.is_nil(persisted.global.icon_label_mode)
        assert.is_true(ReaderSettings.DEVICE_ONLY_KEYS.icon_label_mode)

        -- Triggered full refresh to clear ink ghosting
        local saw_full = false
        for i = dirty_before + 1, #ui.dirty_calls do
            if ui.dirty_calls[i].target == "all" and ui.dirty_calls[i].mode == "full" then
                saw_full = true
                break
            end
        end
        assert.is_true(saw_full)

        -- icon_only tab bar is shorter, renders icons + active bar without tab label text
        local icon_only_h = shell._tab_buttons[1]:getSize().h
        assert.is_true(icon_only_h < icon_text_h)
        local bb_only = makeTrackedBB(600, 800)
        for i = 1, 6 do
            local tab = shell._tab_buttons[i]
            assert.are.equal("", tab.text)
            tab:paintTo(bb_only, (i - 1) * 100, 750)
        end
        assert.are.equal(0, #bb_only.texts)
        assert.are.equal(6, #bb_only.icons)
        assert.is_table(shell._tab_buttons[6]._active_bar_rect)

        shell:onCloseWidget()
    end)

    it("keeps top-bar frontlight button ALWAYS visible in both icon_text & icon_only alongside search capsule (KO-P04)", function()
        local search_opened = 0
        local mock_modal = {
            showTextInputDialog = function(opts)
                search_opened = search_opened + 1
                return opts
            end,
            showChoiceDialog = ModalSheet.showChoiceDialog,
            showJumpPageDialog = ModalSheet.showJumpPageDialog,
            showConfirm = ModalSheet.showConfirm,
            MonoDialog = ModalSheet.MonoDialog,
        }

        for _, mode in ipairs({ "icon_text", "icon_only" }) do
            for _, lang in ipairs({ "zh_CN", "en" }) do
                I18n.setLanguageMode(lang)
                local cfg = Storage.loadConfig(storage_opts)
                local node = Storage.ensureDeviceNode(cfg, "k1-fl-" .. mode)
                node.device_prefs.icon_label_mode = mode
                node.device_prefs.text_scale = 1.30
                node.device_prefs.language = lang
                assert(Storage.saveConfig(cfg, storage_opts))

                local scr = makeMockScreen(600, 800, 167, false)
                local ui = makeMockUIManager()
                local dev = makeMockDevice(scr, true)
                local shell = EinkShell:new{
                    device_id = "k1-fl-" .. mode,
                    storage = Storage,
                    storage_opts = storage_opts,
                    launcher = Launcher,
                    http_worker = HttpWorker,
                    api_client = makeStubApi(),
                    theme = Theme,
                    widgets = Widgets,
                    modal_sheet = mock_modal,
                    ui_manager = ui,
                    network_mgr = { isConnected = function() return true end },
                    screen = scr,
                    device = dev,
                    clock_date_fn = function(fmt) return (fmt == "%S") and "10" or { hour = 21, min = 45, sec = 10 } end,
                }
                local bb = makeTrackedBB(600, 800)
                shell[1] = nil
                shell:paintTo(bb, 0, 0)

                -- Both frontlight AND search buttons MUST be visible & non-overlapping
                assert.is_table(shell.frontlight_button)
                assert.is_table(shell.search_button)
                local fd = shell.frontlight_button.dimen
                local sd = shell.search_button.dimen
                assert.is_true((sd.x + sd.w) < fd.x)
                assert.is_true((fd.x + fd.w) <= 600)
                local expected_fl = (lang == "en") and "☀ Light" or "☀ 亮度"
                assert.are.equal(expected_fl, shell.frontlight_button.text)

                -- Tap frontlight -> broadcasts ShowFlDialog
                assert.is_true(shell:onTap({ pos = { x = fd.x + 4, y = fd.y + 4 } }))
                assert.are.equal(1, #ui.broadcasts)
                assert.is_true(ui.broadcasts[1].name == "ShowFlDialog" or ui.broadcasts[1].handler == "onShowFlDialog")

                -- Tap search capsule -> opens search dialog
                local before_search = search_opened
                assert.is_true(shell:onTap({ pos = { x = sd.x + 4, y = sd.y + 4 } }))
                assert.are.equal(before_search + 1, search_opened)
                shell:onCloseWidget()
            end
        end

        -- Narrow screen prioritizes collapsing search to icon-only FIRST while keeping full frontlight label!
        I18n.setLanguageMode("en")
        local ncfg = Storage.loadConfig(storage_opts)
        local nnode = Storage.ensureDeviceNode(ncfg, "k1-fl-narrow")
        nnode.device_prefs.text_scale = 1.30
        nnode.device_prefs.language = "en"
        assert(Storage.saveConfig(ncfg, storage_opts))

        local narrow_scr = makeMockScreen(400, 640, 167, false)
        local narrow_shell = EinkShell:new{
            device_id = "k1-fl-narrow",
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            http_worker = HttpWorker,
            api_client = makeStubApi(),
            theme = Theme,
            widgets = Widgets,
            modal_sheet = mock_modal,
            ui_manager = makeMockUIManager(),
            network_mgr = { isConnected = function() return true end },
            screen = narrow_scr,
            device = makeMockDevice(narrow_scr, true),
            clock_date_fn = function(fmt) return (fmt == "%S") and "10" or { hour = 21, min = 45, sec = 10 } end,
        }
        narrow_shell[1] = nil
        narrow_shell:paintTo(makeTrackedBB(400, 640), 0, 0)
        assert.are.equal("", narrow_shell.search_button.text)
        assert.are.equal("☀ Light", narrow_shell.frontlight_button.text)
        assert.is_true((narrow_shell.search_button.dimen.x + narrow_shell.search_button.dimen.w) < narrow_shell.frontlight_button.dimen.x)
        narrow_shell:onCloseWidget()

        -- Compact 5-key EinkPagerBar first/prev/jump/next/last callbacks
        local pager_events = {}
        local bar = Widgets.EinkPagerBar:new{
            page = 3,
            total_pages = 8,
            width = 600,
            on_first = function(p) pager_events[#pager_events + 1] = "first:" .. p end,
            on_prev = function(p) pager_events[#pager_events + 1] = "prev:" .. p end,
            on_jump = function(p, tp) pager_events[#pager_events + 1] = "jump:" .. p .. "/" .. tp end,
            on_next = function(p) pager_events[#pager_events + 1] = "next:" .. p end,
            on_last = function(p) pager_events[#pager_events + 1] = "last:" .. p end,
        }
        local pbb = makeTrackedBB(600, 800)
        bar:paintTo(pbb, 0, 740)
        for _, btn in ipairs({ bar.first_button, bar.prev_button, bar.page_button, bar.next_button, bar.last_button }) do
            local d = btn.dimen
            assert.is_true(bar:onTap({ pos = { x = d.x + 2, y = d.y + 2 } }))
        end
        assert.are.same({ "first:1", "prev:2", "jump:3/8", "next:4", "last:8" }, pager_events)
    end)

    it("renders [合集]/[Pack] badge for #25-2A virtualChapter books and opens directly with zero modal", function()
        local virtual_raw = {
            id = "0V12345678901",
            seriesId = "0S12345678901",
            name = "Ch.01",
            metadata = { title = "Chapter 01", number = "1", numberSort = 1 },
            media = { mediaProfile = "DIVINA", pagesCount = 28 },
            virtualChapter = true,
            parentBookId = "0P12345678901",
            packChapterIndex = 1,
            packChapterCount = 12,
        }
        local regular_raw = {
            id = "0B12345678902",
            seriesId = "0S12345678901",
            name = "Vol.02",
            metadata = { title = "Volume 02", number = "2", numberSort = 2 },
            media = { mediaProfile = "DIVINA", pagesCount = 180 },
        }

        -- Chinese: [合集] for virtualChapter, absent for regular book
        I18n.setLanguageMode("zh_CN")
        local nb_v_zh = DetailHelpers.Util.normalizeBook(virtual_raw, "0S12345678901", Theme)
        local nb_r_zh = DetailHelpers.Util.normalizeBook(regular_raw, "0S12345678901", Theme)
        assert.is_true(nb_v_zh.virtualChapter)
        assert.are.equal("0P12345678901", nb_v_zh.parent_book_id)
        assert.is_truthy(nb_v_zh.badge:find("[合集]", 1, true))
        assert.is_nil(nb_r_zh.virtualChapter)
        assert.is_nil(nb_r_zh.badge:find("[合集]", 1, true))

        -- English: [Pack] with zero CJK residue
        I18n.setLanguageMode("en")
        local nb_v_en = DetailHelpers.Util.normalizeBook(virtual_raw, "0S12345678901", Theme)
        local nb_r_en = DetailHelpers.Util.normalizeBook(regular_raw, "0S12345678901", Theme)
        assert.is_truthy(nb_v_en.badge:find("[Pack]", 1, true))
        assert.is_nil(nb_v_en.badge:find("[\228-\233]"))
        assert.is_nil(nb_r_en.badge:find("[Pack]", 1, true))

        -- DetailView renders virtualChapter book directly in grid and opens on tap with ZERO intermediate dialog
        local ui = makeMockUIManager()
        local opened = {}
        local scr = makeMockScreen(758, 1024, 212, false)
        local dv = DetailView:new{
            series_id = "0S12345678901",
            series = { id = "0S12345678901", metadata = { title = "PackSeries" } },
            api_client = {
                getSeriesDetail = function(_s, _sid, cb)
                    cb(true, { id = "0S12345678901", booksCount = 2, metadata = { title = "PackSeries" } })
                end,
                getSeriesVersions = function(_s, _sid, cb) cb(true, {}) end,
                listSeriesBooks = function(_s, _sid, _p, cb)
                    cb(true, { content = { virtual_raw, regular_raw }, totalElements = 2, totalPages = 1 })
                end,
            },
            storage = Storage,
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui,
            screen = scr,
            on_open_book = function(book)
                opened[#opened + 1] = book
            end,
        }
        dv:load()

        assert.are.equal(2, #dv.grid.cards)
        assert.is_truthy(dv.grid.cards[1].badge_text:find("[Pack]", 1, true))
        assert.is_nil(dv.grid.cards[2].badge_text:find("[Pack]", 1, true))

        -- Tap virtual chapter card -> opens reader immediately with zero popup modal
        dv.grid.cards[1]:onTap()
        assert.are.equal(1, #opened)
        assert.are.equal("0V12345678901", opened[1].id)
        assert.is_nil(dv._active_dialog)
        assert.are.equal(0, #ui.shown)
        dv:onCloseWidget()
    end)
end)
