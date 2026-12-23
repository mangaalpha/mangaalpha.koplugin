--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Unit tests for ui/theme.lua polarity palette, anti-double-invert night mode
truth table (6 UI states + 12 reader canvas states), host night mode probing,
and zero-copy BlitBuffer:invertRect media compensation.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local Theme = require("ui.theme")

local function makeMockBlitbuffer(w, h, with_invert)
    local bb = {
        w = w or 1404,
        h = h or 1872,
        inverted_rects = {},
    }
    function bb:getWidth()
        return self.w
    end
    function bb:getHeight()
        return self.h
    end
    -- Poison pills: zero-copy media compensation must never allocate via copy():invert().
    function bb:copy()
        error("FORBIDDEN: applyMediaInvertCompensation must not call bb:copy()")
    end
    function bb:invert()
        error("FORBIDDEN: applyMediaInvertCompensation must not call bb:invert()")
    end
    if with_invert ~= false then
        function bb:invertRect(x, y, rw, rh)
            self.inverted_rects[#self.inverted_rects + 1] = { x = x, y = y, w = rw, h = rh }
        end
    end
    return bb
end

describe("ui.theme night mode polarity palette & media compensation", function()
    local saved_reader_settings
    local saved_device_loaded
    local saved_device_preload

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        saved_device_loaded = package.loaded["device"]
        saved_device_preload = package.preload["device"]
        _G.G_reader_settings = nil
        package.loaded["device"] = nil
        package.preload["device"] = nil
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    after_each(function()
        _G.G_reader_settings = saved_reader_settings
        package.loaded["device"] = saved_device_loaded
        package.preload["device"] = saved_device_preload
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    it("preserves Theme.BLACK/WHITE compatibility and exposes theme mode constants & labels", function()
        assert.is_not_nil(Theme.BLACK)
        assert.is_not_nil(Theme.WHITE)
        assert.are_not.equal(Theme.BLACK, Theme.WHITE)
        assert.are.same({ "follow_host", "light", "dark" }, Theme.THEME_MODES)
        assert.are.equal("follow_host", Theme.DEFAULT_THEME_MODE)
        assert.are.equal("follow_host", Theme.getThemeMode())

        assert.are.equal("follow_host", Theme.normalizeThemeMode("follow_host"))
        assert.are.equal("light", Theme.normalizeThemeMode("light"))
        assert.are.equal("dark", Theme.normalizeThemeMode("dark"))
        assert.are.equal("follow_host", Theme.normalizeThemeMode(nil))
        assert.are.equal("follow_host", Theme.normalizeThemeMode(""))
        assert.are.equal("follow_host", Theme.normalizeThemeMode("auto"))
        assert.are.equal("follow_host", Theme.normalizeThemeMode("DARK"))
        assert.are.equal("follow_host", Theme.normalizeThemeMode(123))
        assert.are.equal("follow_host", Theme.normalizeThemeMode({}))

        assert.are.equal("跟随宿主", Theme.getThemeModeLabel("follow_host"))
        assert.are.equal("白天", Theme.getThemeModeLabel("light"))
        assert.are.equal("黑夜", Theme.getThemeModeLabel("dark"))
        assert.are.equal("跟随宿主", Theme.getThemeModeLabel("invalid"))
        assert.are.equal("跟随宿主", Theme.getThemeModeLabel(nil))
    end)

    it("detects host night mode safely from explicit screen, Device.screen, G_reader_settings, or offline fallback", function()
        -- Pure offline default
        assert.is_false(Theme.isHostNightMode())
        assert.is_false(Theme.isHostNightMode(nil))
        assert.is_false(Theme.isHostNightMode(false))

        -- Explicit screen takes precedence over G_reader_settings
        _G.G_reader_settings = {
            isTrue = function(_, key)
                return key == "night_mode"
            end,
        }
        assert.is_true(Theme.isHostNightMode())
        assert.is_false(Theme.isHostNightMode({ night_mode = false }))
        assert.is_false(Theme.isHostNightMode({}))
        assert.is_true(Theme.isHostNightMode({ night_mode = true }))

        -- Device.screen.night_mode takes precedence over G_reader_settings when boolean
        package.loaded["device"] = { screen = { night_mode = false } }
        assert.is_false(Theme.isHostNightMode())

        package.loaded["device"] = { screen = { night_mode = true } }
        _G.G_reader_settings = {
            isTrue = function()
                return false
            end,
        }
        assert.is_true(Theme.isHostNightMode())

        -- Falls back to G_reader_settings when Device.screen lacks boolean night_mode
        package.loaded["device"] = { screen = { w = 1404, h = 1872 } }
        _G.G_reader_settings = {
            readSetting = function(_, key)
                return key == "night_mode"
            end,
        }
        assert.is_true(Theme.isHostNightMode())
    end)

    it("exhaustively verifies all 6 (theme_mode x host_night) UI polarity states and anti-double-invert", function()
        local cases = {
            {
                mode = "follow_host", host_night = false,
                want_dark = false, sw_dark = false, comp_media = false,
                surface = Theme.WHITE, ink = Theme.BLACK, accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
            },
            {
                mode = "follow_host", host_night = true,
                want_dark = true, sw_dark = false, comp_media = true,
                surface = Theme.WHITE, ink = Theme.BLACK, accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
            },
            {
                mode = "light", host_night = false,
                want_dark = false, sw_dark = false, comp_media = false,
                surface = Theme.WHITE, ink = Theme.BLACK, accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
            },
            {
                mode = "light", host_night = true,
                want_dark = false, sw_dark = true, comp_media = true,
                surface = Theme.BLACK, ink = Theme.WHITE, accent_bg = Theme.WHITE, accent_ink = Theme.BLACK,
            },
            {
                mode = "dark", host_night = false,
                want_dark = true, sw_dark = true, comp_media = false,
                surface = Theme.BLACK, ink = Theme.WHITE, accent_bg = Theme.WHITE, accent_ink = Theme.BLACK,
            },
            {
                mode = "dark", host_night = true,
                want_dark = true, sw_dark = false, comp_media = true,
                surface = Theme.WHITE, ink = Theme.BLACK, accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
            },
        }

        for i = 1, #cases do
            local c = cases[i]
            local screen = { night_mode = c.host_night }
            local direct = Theme.resolvePolarity(c.mode, screen)
            assert.are.equal(c.mode, direct.theme_mode)
            assert.are.equal(c.host_night, direct.host_night_mode)
            assert.are.equal(c.want_dark, direct.want_dark_ui)
            assert.are.equal(c.sw_dark, direct.sw_dark_ui)
            assert.are.equal(c.comp_media, direct.compensate_media_invert)

            local applied = Theme.setThemeMode(c.mode, screen)
            assert.are.same(direct, applied)
            assert.are.equal(c.mode, Theme.getThemeMode())
            assert.are.same(direct, Theme.getPolarity(screen))

            local surf = Theme.surface(screen)
            local ink = Theme.ink(screen)
            local acc_bg = Theme.accentBg(screen)
            local acc_ink = Theme.accentInk(screen)
            assert.are.equal(c.surface, surf)
            assert.are.equal(c.ink, ink)
            assert.are.equal(c.accent_bg, acc_bg)
            assert.are.equal(c.accent_ink, acc_ink)

            -- Physical output after host framebuffer inversion must match want_dark_ui (never double-inverted)
            local phys_surface_is_dark = ((surf == Theme.BLACK) ~= c.host_night)
            local phys_ink_is_dark = ((ink == Theme.BLACK) ~= c.host_night)
            assert.are.equal(c.want_dark, phys_surface_is_dark)
            assert.are.equal(not c.want_dark, phys_ink_is_dark)
        end
    end)

    it("reacts dynamically when host screen.night_mode toggles without re-calling setThemeMode", function()
        local screen = { night_mode = false }
        Theme.setThemeMode("dark", screen)
        assert.is_true(Theme.getPolarity(screen).sw_dark_ui)
        assert.are.equal(Theme.BLACK, Theme.surface(screen))
        assert.is_false(Theme.getPolarity(screen).compensate_media_invert)

        -- Host toggles night mode on at runtime: logical surface flips to WHITE so host invert renders dark
        screen.night_mode = true
        assert.is_false(Theme.getPolarity(screen).sw_dark_ui)
        assert.are.equal(Theme.WHITE, Theme.surface(screen))
        assert.is_true(Theme.getPolarity(screen).compensate_media_invert)
    end)

    it("exhaustively verifies all 12 readerCanvasBg states (3 modes x 2 host_night x 2 user_invert)", function()
        local cases = {
            { mode = "follow_host", host_night = false, user_inv = false, expected = Theme.WHITE, phys_dark = false },
            { mode = "follow_host", host_night = false, user_inv = true,  expected = Theme.BLACK, phys_dark = true  },
            { mode = "follow_host", host_night = true,  user_inv = false, expected = Theme.WHITE, phys_dark = true  },
            { mode = "follow_host", host_night = true,  user_inv = true,  expected = Theme.WHITE, phys_dark = true  },
            { mode = "light",       host_night = false, user_inv = false, expected = Theme.WHITE, phys_dark = false },
            { mode = "light",       host_night = false, user_inv = true,  expected = Theme.BLACK, phys_dark = true  },
            { mode = "light",       host_night = true,  user_inv = false, expected = Theme.BLACK, phys_dark = false },
            { mode = "light",       host_night = true,  user_inv = true,  expected = Theme.WHITE, phys_dark = true  },
            { mode = "dark",        host_night = false, user_inv = false, expected = Theme.BLACK, phys_dark = true  },
            { mode = "dark",        host_night = false, user_inv = true,  expected = Theme.BLACK, phys_dark = true  },
            { mode = "dark",        host_night = true,  user_inv = false, expected = Theme.WHITE, phys_dark = true  },
            { mode = "dark",        host_night = true,  user_inv = true,  expected = Theme.WHITE, phys_dark = true  },
        }

        for i = 1, #cases do
            local c = cases[i]
            local screen = { night_mode = c.host_night }
            Theme.setThemeMode(c.mode, screen)
            local logical_bg = Theme.readerCanvasBg(screen, c.user_inv)
            assert.are.equal(c.expected, logical_bg)
            local physical_dark = ((logical_bg == Theme.BLACK) ~= c.host_night)
            assert.are.equal(c.phys_dark, physical_dark)
        end
    end)

    it("skips applyMediaInvertCompensation when host night mode is off across all theme modes", function()
        local screen = { night_mode = false }
        for _, mode in ipairs(Theme.THEME_MODES) do
            Theme.setThemeMode(mode, screen)
            local bb = makeMockBlitbuffer(800, 1000)
            local ok = Theme.applyMediaInvertCompensation(bb, { x = 10, y = 20, w = 200, h = 300 }, screen)
            assert.is_false(ok)
            assert.are.equal(0, #bb.inverted_rects)
        end
    end)

    it("runs zero-copy invertRect with safe clipping when host night mode is on", function()
        local screen = { night_mode = true }
        for _, mode in ipairs(Theme.THEME_MODES) do
            Theme.setThemeMode(mode, screen)
            local bb = makeMockBlitbuffer(100, 200)
            local ok = Theme.applyMediaInvertCompensation(bb, { x = 10, y = 20, w = 50, h = 60 }, screen)
            assert.is_true(ok)
            assert.are.same({ { x = 10, y = 20, w = 50, h = 60 } }, bb.inverted_rects)
        end

        -- Top-left negative overflow clipping
        local bb_tl = makeMockBlitbuffer(100, 200)
        assert.is_true(Theme.applyMediaInvertCompensation(bb_tl, { x = -15, y = -10, w = 40, h = 30 }, screen))
        assert.are.same({ { x = 0, y = 0, w = 25, h = 20 } }, bb_tl.inverted_rects)

        -- Bottom-right overflow clipping
        local bb_br = makeMockBlitbuffer(100, 200)
        assert.is_true(Theme.applyMediaInvertCompensation(bb_br, { x = 80, y = 175, w = 50, h = 60 }, screen))
        assert.are.same({ { x = 80, y = 175, w = 20, h = 25 } }, bb_br.inverted_rects)

        -- Full overscan rect clamps to exact framebuffer bounds
        local bb_full = makeMockBlitbuffer(100, 200)
        assert.is_true(Theme.applyMediaInvertCompensation(bb_full, { x = -20, y = -30, w = 500, h = 600 }, screen))
        assert.are.same({ { x = 0, y = 0, w = 100, h = 200 } }, bb_full.inverted_rects)

        -- Fractional coordinates floor safely
        local bb_frac = makeMockBlitbuffer(100, 200)
        assert.is_true(Theme.applyMediaInvertCompensation(bb_frac, { x = 1.9, y = 2.8, w = 10.7, h = 20.4 }, screen))
        assert.are.same({ { x = 1, y = 2, w = 10, h = 20 } }, bb_frac.inverted_rects)
    end)

    it("safely rejects empty, out-of-bounds, nil inputs, and minimal mocks lacking invertRect", function()
        local screen = { night_mode = true }
        local bb = makeMockBlitbuffer(100, 200)

        assert.is_false(Theme.applyMediaInvertCompensation(nil, { x = 0, y = 0, w = 10, h = 10 }, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, nil, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, { x = 10, y = 10, w = 0, h = 20 }, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, { x = 10, y = 10, w = 20, h = -5 }, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, { x = 100, y = 10, w = 20, h = 20 }, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, { x = 10, y = 200, w = 20, h = 20 }, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, { x = -50, y = 10, w = 30, h = 20 }, screen))
        assert.is_false(Theme.applyMediaInvertCompensation(bb, { x = 0 / 0, y = 10, w = 20, h = 20 }, screen))
        assert.are.equal(0, #bb.inverted_rects)

        -- Minimal Blitbuffer mock without invertRect must not throw
        local minimal_bb = makeMockBlitbuffer(100, 200, false)
        assert.is_false(Theme.applyMediaInvertCompensation(minimal_bb, { x = 0, y = 0, w = 50, h = 50 }, screen))
    end)
end)
