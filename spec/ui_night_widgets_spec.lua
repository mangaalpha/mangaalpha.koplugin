--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Unit tests for Wave V2-2 Lane 2A:
- ui/mono_controls.lua polarity across all 6 (theme_mode x host_night_mode) states
- ui/widgets.lua polarity & GridCard:paintTo zero-copy invertRect compensation
- ui/modal_sheet.lua & ui/bottom_sheet.lua night polarity + RemoteControl passthrough guard
- reader/eink_swipe_governor.lua night smart_ghost refresh count relaxation & daytime parity
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local Theme = require("ui.theme")
local Widgets = require("ui.widgets")
local ModalSheet = require("ui.modal_sheet")
local RemoteControl = require("remote_control")
local EinkSwipeGovernor = require("reader.eink_swipe_governor")

-- ============================================================================
-- Shared Offline Mocks
-- ============================================================================

local function makeOrderedMockBlitbuffer(w, h)
    local bb = {
        w = w or 1404,
        h = h or 1872,
        ops = {},
        rects = {},
        texts = {},
        blits = {},
        inverted_rects = {},
        free_count = 0,
    }
    function bb:getWidth()
        return self.w
    end
    function bb:getHeight()
        return self.h
    end
    function bb:paintRect(x, y, rw, rh, color)
        local rec = { op = "paintRect", x = x, y = y, w = rw, h = rh, color = color }
        self.rects[#self.rects + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        local rec = {
            op = "paintText",
            x = x, y = y, w = rw, h = rh,
            text = text, pt = pt, opts = opts,
        }
        self.texts[#self.texts + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:blitFrom(src, dx, dy, sx, sy, bw, bh)
        local rec = {
            op = "blitFrom",
            src = src, dx = dx, dy = dy, sx = sx, sy = sy, w = bw, h = bh,
        }
        self.blits[#self.blits + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:invertRect(x, y, rw, rh)
        local rec = { op = "invertRect", x = x, y = y, w = rw, h = rh }
        self.inverted_rects[#self.inverted_rects + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:copy()
        error("FORBIDDEN: target framebuffer copy() must not be called")
    end
    function bb:invert()
        error("FORBIDDEN: target framebuffer invert() must not be called")
    end
    function bb:free()
        self.free_count = self.free_count + 1
    end
    return bb
end

local function makePoisonCoverBlitbuffer(w, h)
    local bb = {
        w = w or 120,
        h = h or 170,
        free_count = 0,
    }
    function bb:getWidth()
        return self.w
    end
    function bb:getHeight()
        return self.h
    end
    function bb:copy()
        error("FORBIDDEN: GridCard:paintTo must never call cover_bb:copy()")
    end
    function bb:invert()
        error("FORBIDDEN: GridCard:paintTo must never call cover_bb:invert()")
    end
    function bb:invertRect()
        error("FORBIDDEN: GridCard:paintTo must never mutate cover_bb via invertRect()")
    end
    function bb:free()
        self.free_count = self.free_count + 1
    end
    return bb
end

local function makeFakeUi()
    local ui = {
        shown = {},
        closed = {},
        dirty = {},
    }
    function ui:show(w)
        self.shown[#self.shown + 1] = w
    end
    function ui:close(w)
        self.closed[#self.closed + 1] = w
    end
    function ui:setDirty(target, mode, rect)
        self.dirty[#self.dirty + 1] = { target = target, mode = mode, rect = rect }
    end
    return ui
end

local function makeUniformGrid(val)
    local g = {}
    for i = 1, EinkSwipeGovernor.GHOSTING_GRID_W * EinkSwipeGovernor.GHOSTING_GRID_H do
        g[i] = val
    end
    return g
end

local function makeReadOnlySettings(night_count)
    local settings = {
        read_keys = {},
    }
    function settings:readSetting(key)
        self.read_keys[#self.read_keys + 1] = key
        if key == "night_full_refresh_count" then
            return night_count
        end
        return nil
    end
    function settings:saveSetting()
        error("FORBIDDEN: governor must never call saveSetting")
    end
    function settings:flush()
        error("FORBIDDEN: governor must never call flush")
    end
    return settings
end

local POLARITY_CASES = {
    {
        name = "follow_host + host_night=false",
        mode = "follow_host", host_night = false, sw_dark = false,
        surface = Theme.WHITE, ink = Theme.BLACK,
        accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
    },
    {
        name = "follow_host + host_night=true",
        mode = "follow_host", host_night = true, sw_dark = false,
        surface = Theme.WHITE, ink = Theme.BLACK,
        accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
    },
    {
        name = "light + host_night=false",
        mode = "light", host_night = false, sw_dark = false,
        surface = Theme.WHITE, ink = Theme.BLACK,
        accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
    },
    {
        name = "light + host_night=true",
        mode = "light", host_night = true, sw_dark = true,
        surface = Theme.BLACK, ink = Theme.WHITE,
        accent_bg = Theme.WHITE, accent_ink = Theme.BLACK,
    },
    {
        name = "dark + host_night=false",
        mode = "dark", host_night = false, sw_dark = true,
        surface = Theme.BLACK, ink = Theme.WHITE,
        accent_bg = Theme.WHITE, accent_ink = Theme.BLACK,
    },
    {
        name = "dark + host_night=true",
        mode = "dark", host_night = true, sw_dark = false,
        surface = Theme.WHITE, ink = Theme.BLACK,
        accent_bg = Theme.BLACK, accent_ink = Theme.WHITE,
    },
}

-- ============================================================================
-- 1. MonoControls 6 Polarity Combinations
-- ============================================================================

describe("ui.mono_controls night polarity palette", function()
    local saved_reader_settings
    local saved_device_loaded

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        saved_device_loaded = package.loaded["device"]
        _G.G_reader_settings = nil
        package.loaded["device"] = nil
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    after_each(function()
        _G.G_reader_settings = saved_reader_settings
        package.loaded["device"] = saved_device_loaded
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    it("renders all 6 MonoControls with exact semantic colors across all 6 (theme_mode x host_night) states", function()
        for i = 1, #POLARITY_CASES do
            local c = POLARITY_CASES[i]
            local screen = { w = 1404, h = 1872, dpi = 300, night_mode = c.host_night }
            Theme.setThemeMode(c.mode, screen)
            assert.are.equal(c.sw_dark, Theme.getPolarity(screen).sw_dark_ui, c.name)

            -- 1. MonoButton: unselected, selected (+focused inner ring), disabled
            local btn_norm = Theme.MonoButton:new{
                text = "普通按钮",
                selected = false,
                enabled = true,
                screen = screen,
            }
            assert.are.equal(c.surface, btn_norm.bg, c.name .. " norm bg")
            assert.are.equal(c.ink, btn_norm.fg, c.name .. " norm fg")
            local bb_norm = makeOrderedMockBlitbuffer()
            btn_norm:paintTo(bb_norm, 10, 20)
            assert.are.equal(c.surface, bb_norm.rects[1].color, c.name .. " norm fill")
            assert.are.equal(c.ink, bb_norm.rects[2].color, c.name .. " norm border")
            assert.are.equal(c.ink, bb_norm.texts[1].opts.fg, c.name .. " norm text fg")
            assert.are.equal(c.surface, bb_norm.texts[1].opts.bg, c.name .. " norm text bg")

            local btn_sel = Theme.MonoButton:new{
                text = "选中按钮",
                selected = true,
                enabled = true,
                focused = true,
                screen = screen,
            }
            assert.are.equal(c.accent_bg, btn_sel.bg, c.name .. " sel bg")
            assert.are.equal(c.accent_ink, btn_sel.fg, c.name .. " sel fg")
            local bb_sel = makeOrderedMockBlitbuffer()
            btn_sel:paintTo(bb_sel, 10, 20)
            assert.are.equal(c.accent_bg, bb_sel.rects[1].color, c.name .. " sel fill")
            assert.are.equal(c.ink, bb_sel.rects[2].color, c.name .. " sel outer border")
            -- rects[2..5] = 4 outer edges, rects[6..9] = 4 inner focus ring edges
            assert.are.equal(c.accent_ink, bb_sel.rects[6].color, c.name .. " sel focus inner border")
            assert.are.equal(c.accent_ink, bb_sel.texts[1].opts.fg, c.name .. " sel text fg")
            assert.are.equal(c.accent_bg, bb_sel.texts[1].opts.bg, c.name .. " sel text bg")

            local btn_dis = Theme.MonoButton:new{
                text = "禁用",
                selected = true,
                enabled = false,
                screen = screen,
            }
            assert.are.equal(c.surface, btn_dis.bg, c.name .. " dis bg")
            assert.are.equal(c.ink, btn_dis.fg, c.name .. " dis fg")

            -- 2. MonoChip: selected & unselected
            local chip_sel = Theme.MonoChip:new{ text = "标签", selected = true, screen = screen }
            assert.are.equal(c.accent_bg, chip_sel.bg, c.name .. " chip sel bg")
            assert.are.equal(c.accent_ink, chip_sel.fg, c.name .. " chip sel fg")
            local chip_norm = Theme.MonoChip:new{ text = "标签", selected = false, screen = screen }
            assert.are.equal(c.surface, chip_norm.bg, c.name .. " chip norm bg")
            assert.are.equal(c.ink, chip_norm.fg, c.name .. " chip norm fg")

            -- 3. MonoToggleRow: ON vs OFF + focused
            local toggle_on = Theme.MonoToggleRow:new{
                title = "夜间反色",
                subtitle = "高对比",
                value = true,
                width = 480,
                screen = screen,
            }
            local bb_ton = makeOrderedMockBlitbuffer()
            toggle_on:paintTo(bb_ton, 0, 0)
            assert.are.equal(c.surface, bb_ton.rects[1].color, c.name .. " toggle row bg")
            assert.are.equal(c.ink, bb_ton.rects[2].color, c.name .. " toggle bottom divider")
            assert.are.equal(c.accent_bg, bb_ton.rects[3].color, c.name .. " toggle ON badge fill")
            assert.are.equal(c.accent_ink, bb_ton.texts[1].opts.fg, c.name .. " toggle ON badge fg")
            assert.are.equal(c.accent_bg, bb_ton.texts[1].opts.bg, c.name .. " toggle ON badge bg")
            assert.are.equal(c.ink, bb_ton.texts[2].opts.fg, c.name .. " toggle title fg")
            assert.are.equal(c.surface, bb_ton.texts[2].opts.bg, c.name .. " toggle title bg")

            local toggle_off = Theme.MonoToggleRow:new{
                title = "关闭项",
                value = false,
                focused = true,
                width = 480,
                screen = screen,
            }
            local bb_toff = makeOrderedMockBlitbuffer()
            toggle_off:paintTo(bb_toff, 0, 0)
            assert.are.equal(c.surface, bb_toff.rects[1].color, c.name .. " toggle OFF row bg")
            -- focused draws 4-edge border (rects[2..5]) in ink, then badge fill at rects[6]
            assert.are.equal(c.ink, bb_toff.rects[2].color, c.name .. " toggle focus border")
            assert.are.equal(c.surface, bb_toff.rects[6].color, c.name .. " toggle OFF badge fill")
            assert.are.equal(c.ink, bb_toff.texts[1].opts.fg, c.name .. " toggle OFF badge fg")

            -- 4. MonoStepper
            local stepper = Theme.MonoStepper:new{
                title = "全刷间隔",
                value = 5,
                min = 1,
                max = 10,
                step = 1,
                width = 480,
                screen = screen,
            }
            local bb_stp = makeOrderedMockBlitbuffer()
            stepper:paintTo(bb_stp, 0, 0)
            assert.are.equal(c.surface, bb_stp.rects[1].color, c.name .. " stepper bg")
            assert.are.equal(c.ink, bb_stp.rects[2].color, c.name .. " stepper bottom rule")
            for t = 1, #bb_stp.texts do
                assert.are.equal(c.ink, bb_stp.texts[t].opts.fg, c.name .. " stepper text fg")
                assert.are.equal(c.surface, bb_stp.texts[t].opts.bg, c.name .. " stepper text bg")
            end

            -- 5. MonoHeader (with child button without explicit screen inheriting header screen)
            local child_btn = Theme.MonoButton:new{ text = "返回" }
            local header = Theme.MonoHeader:new{
                title = "书架",
                subtitle = "漫画",
                left_button = child_btn,
                width = 600,
                screen = screen,
            }
            local bb_hdr = makeOrderedMockBlitbuffer()
            header:paintTo(bb_hdr, 0, 0)
            assert.are.equal(c.surface, bb_hdr.rects[1].color, c.name .. " header bg")
            assert.are.equal(c.ink, bb_hdr.rects[2].color, c.name .. " header bottom divider")
            assert.is_nil(child_btn.screen) -- caller-owned child screen restored cleanly
            for t = 1, #bb_hdr.texts do
                assert.are.equal(c.ink, bb_hdr.texts[t].opts.fg, c.name .. " header text fg")
                assert.are.equal(c.surface, bb_hdr.texts[t].opts.bg, c.name .. " header text bg")
            end

            -- 6. MonoDivider
            local div = Theme.MonoDivider:new{ width = 600, thickness = 2, screen = screen }
            local bb_div = makeOrderedMockBlitbuffer()
            div:paintTo(bb_div, 0, 0)
            assert.are.equal(c.ink, bb_div.rects[1].color, c.name .. " divider ink")
        end
    end)

    it("dynamically flips control polarity on repaint after runtime theme_mode change", function()
        local screen = { w = 1404, h = 1872, dpi = 300, night_mode = false }
        Theme.setThemeMode("follow_host", screen)

        local btn = Theme.MonoButton:new{ text = "切换", selected = false, screen = screen }
        local sel = Theme.MonoButton:new{ text = "确认", selected = true, screen = screen }
        assert.are.equal(Theme.WHITE, btn.bg)
        assert.are.equal(Theme.BLACK, sel.bg)

        -- Switch to dark mode at runtime without recreating buttons
        Theme.setThemeMode("dark", screen)
        local bb = makeOrderedMockBlitbuffer()
        btn:paintTo(bb, 0, 0)
        sel:paintTo(bb, 0, 50)

        assert.are.equal(Theme.BLACK, btn.bg)
        assert.are.equal(Theme.WHITE, btn.fg)
        assert.are.equal(Theme.WHITE, sel.bg)
        assert.are.equal(Theme.BLACK, sel.fg)
        assert.are.equal(Theme.BLACK, bb.texts[1].opts.bg)
        assert.are.equal(Theme.WHITE, bb.texts[1].opts.fg)
        assert.are.equal(Theme.WHITE, bb.texts[2].opts.bg)
        assert.are.equal(Theme.BLACK, bb.texts[2].opts.fg)
    end)
end)

-- ============================================================================
-- 2. GridCard Zero-Copy Cover Invert Compensation & Widget Polarity
-- ============================================================================

describe("ui.widgets cover invertRect compensation and night polarity", function()
    local saved_reader_settings
    local saved_device_loaded

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        saved_device_loaded = package.loaded["device"]
        _G.G_reader_settings = nil
        package.loaded["device"] = nil
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    after_each(function()
        _G.G_reader_settings = saved_reader_settings
        package.loaded["device"] = saved_device_loaded
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    it("preserves AT-06 constants untouched", function()
        assert.are.equal(0.20, Widgets.COVER_REFRESH_COALESCE_SEC)
        assert.are.equal(0.45, Widgets.COVER_REFRESH_MAX_WAIT_SEC)
    end)

    it("calls bb:invertRect(dst_x, dst_y, draw_w, draw_h) strictly after blitFrom and before border/badge when host_night=true", function()
        for _, mode in ipairs(Theme.THEME_MODES) do
            local screen = { w = 1404, h = 1872, dpi = 300, night_mode = true }
            Theme.setThemeMode(mode, screen)
            local expected_surface = Theme.surface(screen)
            local expected_ink = Theme.ink(screen)
            local expected_accent_bg = Theme.accentBg(screen)
            local expected_accent_ink = Theme.accentInk(screen)

            local cover_bb = makePoisonCoverBlitbuffer(120, 170)
            local card = Widgets.GridCard:new{
                item = { id = "s1", type = "series", title = "进击的巨人" },
                card_w = 140,
                card_h = 250,
                cover_w = 140,
                cover_h = 200,
                title_h = 50,
                cover_bb = cover_bb,
                badge_text = "3/12",
                title_text = "进击的巨人",
                screen = screen,
            }

            local bb = makeOrderedMockBlitbuffer(1404, 1872)
            card:paintTo(bb, 30, 40)

            -- Centered cover geometry inside (30, 40, 140, 200): dst_x = 40, dst_y = 55, draw_w = 120, draw_h = 170
            assert.are.equal(1, #bb.blits, mode .. ": blitFrom once")
            assert.are.equal(1, #bb.inverted_rects, mode .. ": invertRect once")
            assert.are.same({
                op = "invertRect",
                x = 40,
                y = 55,
                w = 120,
                h = 170,
            }, bb.inverted_rects[1], mode .. ": exact cover rect inverted")

            -- Locate exact operation indices to prove strict blitFrom -> invertRect -> cover border -> badge order
            local blit_idx, invert_idx, border_idx, badge_text_idx = nil, nil, nil, nil
            for idx = 1, #bb.ops do
                local op = bb.ops[idx]
                if op.op == "blitFrom" and not blit_idx then
                    blit_idx = idx
                elseif op.op == "invertRect" and not invert_idx then
                    invert_idx = idx
                elseif op.op == "paintRect" and invert_idx and not border_idx
                    and op.x == 30 and op.y == 40 and op.w == 140 and op.h == 1 then
                    border_idx = idx
                elseif op.op == "paintText" and op.text == "3/12" then
                    badge_text_idx = idx
                end
            end
            assert.is_number(blit_idx, mode .. ": found blitFrom")
            assert.is_number(invert_idx, mode .. ": found invertRect")
            assert.is_number(border_idx, mode .. ": found cover border after invertRect")
            assert.is_number(badge_text_idx, mode .. ": found badge text")
            assert.is_true(blit_idx < invert_idx, mode .. ": invertRect after blitFrom")
            assert.is_true(invert_idx < border_idx, mode .. ": cover border after invertRect")
            assert.is_true(border_idx < badge_text_idx, mode .. ": badge drawn after cover border")

            -- Verify cover border & badge keep UI semantic polarity
            assert.are.equal(expected_ink, bb.ops[border_idx].color, mode .. ": cover border ink")
            assert.are.equal(expected_accent_ink, bb.ops[badge_text_idx].opts.fg, mode .. ": badge fg")
            assert.are.equal(expected_accent_bg, bb.ops[badge_text_idx].opts.bg, mode .. ": badge bg")

            -- Verify title uses surface/ink polarity
            local title_op = bb.texts[#bb.texts]
            assert.are.equal("进击的巨人", title_op.text)
            assert.are.equal(expected_ink, title_op.opts.fg, mode .. ": title fg")
            assert.are.equal(expected_surface, title_op.opts.bg, mode .. ": title bg")
        end
    end)

    it("never calls invertRect when host_night=false across all theme modes and skips placeholder covers", function()
        for _, mode in ipairs(Theme.THEME_MODES) do
            local screen = { w = 1404, h = 1872, dpi = 300, night_mode = false }
            Theme.setThemeMode(mode, screen)
            local cover_bb = makePoisonCoverBlitbuffer(140, 200)
            local card = Widgets.GridCard:new{
                card_w = 140,
                card_h = 250,
                cover_w = 140,
                cover_h = 200,
                title_h = 50,
                cover_bb = cover_bb,
                badge_text = "12卷",
                title_text = "海贼王",
                screen = screen,
            }
            local bb = makeOrderedMockBlitbuffer(1404, 1872)
            card:paintTo(bb, 10, 20)
            assert.are.equal(1, #bb.blits, mode .. ": cover blitted")
            assert.are.equal(0, #bb.inverted_rects, mode .. ": zero invertRect when host_night=false")
        end

        -- Placeholder card without cover_bb must NOT invoke invertRect even when host_night=true
        local night_screen = { w = 1404, h = 1872, dpi = 300, night_mode = true }
        Theme.setThemeMode("light", night_screen) -- sw_dark_ui == true, compensate_media_invert == true
        local placeholder = Widgets.DashedPlaceholderBox:new{
            width = 140,
            height = 200,
            text = "加载中",
            screen = night_screen,
        }
        local card_ph = Widgets.GridCard:new{
            card_w = 140,
            card_h = 250,
            cover_w = 140,
            cover_h = 200,
            title_h = 50,
            placeholder = placeholder,
            badge_text = "未读",
            title_text = "占位书",
            screen = night_screen,
        }
        local bb_ph = makeOrderedMockBlitbuffer(1404, 1872)
        card_ph:paintTo(bb_ph, 10, 20)
        assert.are.equal(0, #bb_ph.blits)
        assert.are.equal(0, #bb_ph.inverted_rects)
        -- DashedPlaceholderBox uses sw_dark_ui polarity (BLACK fill, WHITE dashes/text)
        assert.are.equal(Theme.BLACK, bb_ph.rects[1].color)
        assert.are.equal(Theme.WHITE, bb_ph.rects[3].color)
        assert.are.equal(Theme.WHITE, bb_ph.texts[1].opts.fg)
        assert.are.equal(Theme.BLACK, bb_ph.texts[1].opts.bg)
    end)

    it("applies dark polarity across StaticGrid and EinkPagerBar", function()
        local screen = { w = 600, h = 800, dpi = 167, night_mode = false }
        Theme.setThemeMode("dark", screen)

        local layout = Widgets.computeGridLayout(Theme.getScreenMetrics(screen), "standard", {
            content_w = 600,
            content_h = 620,
        })
        local grid = Widgets.StaticGrid:new{
            items = { { id = "b1", type = "book", title = "第一卷", pages_count = 100 } },
            layout = layout,
            screen = screen,
        }
        local bb_grid = makeOrderedMockBlitbuffer(600, 800)
        grid:paintTo(bb_grid, 0, 50)
        assert.are.equal(Theme.BLACK, bb_grid.rects[1].color)

        local bar = Widgets.EinkPagerBar:new{
            page = 2,
            total_pages = 5,
            width = 600,
            screen = screen,
        }
        local tokens = Theme.resolvePaletteTokens(screen)
        local bb_bar = makeOrderedMockBlitbuffer(600, 800)
        bar:paintTo(bb_bar, 0, 740)
        assert.are.equal(Theme.BLACK, bb_bar.rects[1].color)
        assert.are.equal(tokens.divider, bb_bar.rects[2].color)
        for i = 1, #bb_bar.texts do
            assert.are.equal(Theme.WHITE, bb_bar.texts[i].opts.fg)
            assert.are.equal(Theme.BLACK, bb_bar.texts[i].opts.bg)
        end
    end)
end)

-- ============================================================================
-- 3. MonoDialog & MonoBottomSheet Polarity + Remote Passthrough Guard
-- ============================================================================

describe("ui.modal_sheet and ui.bottom_sheet night polarity and remote passthrough guard", function()
    local saved_reader_settings
    local saved_device_loaded

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        saved_device_loaded = package.loaded["device"]
        _G.G_reader_settings = nil
        package.loaded["device"] = nil
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    after_each(function()
        _G.G_reader_settings = saved_reader_settings
        package.loaded["device"] = saved_device_loaded
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    local function makeStackWithReader()
        local reader_events = { next = 0, prev = 0, goto_view = 0, goto_page = 0 }
        local reader = {}
        RemoteControl.bindView(reader, {
            is_enabled = true,
            on_next = function() reader_events.next = reader_events.next + 1 end,
            on_prev = function() reader_events.prev = reader_events.prev + 1 end,
            on_goto_view = function() reader_events.goto_view = reader_events.goto_view + 1 end,
            on_goto_page = function() reader_events.goto_page = reader_events.goto_page + 1 end,
        })
        local function dispatch(modal, handler_name, arg)
            local stack = { reader, modal }
            for i = #stack, 1, -1 do
                local fn = stack[i][handler_name]
                if type(fn) == "function" then
                    local handled = fn(stack[i], arg)
                    if handled then
                        return true
                    end
                end
            end
            return false
        end
        return reader_events, dispatch
    end

    it("paints MonoDialog, JumpPageBody, and MonoBottomSheet with dark polarity when sw_dark_ui=true", function()
        local screen = { w = 600, h = 800, dpi = 167, night_mode = false }
        Theme.setThemeMode("dark", screen)
        local ui = makeFakeUi()

        -- MonoDialog (confirm)
        local confirm = ModalSheet.showConfirm({
            title = "黑夜确认",
            message = "双线白框黑底",
            ui_manager = ui,
            screen = screen,
        })
        local bb_dlg = makeOrderedMockBlitbuffer(600, 800)
        confirm:paintTo(bb_dlg, 0, 0)
        assert.are.equal(Theme.BLACK, bb_dlg.rects[1].color) -- dialog surface
        assert.are.equal(Theme.WHITE, bb_dlg.rects[2].color) -- outer 2px border
        assert.are.equal(Theme.WHITE, bb_dlg.rects[6].color) -- inner 1px border
        assert.are.equal(Theme.WHITE, bb_dlg.texts[1].opts.fg) -- title ink
        assert.are.equal(Theme.BLACK, bb_dlg.texts[1].opts.bg)
        -- Selected confirm button: WHITE bg / BLACK fg
        assert.are.equal(Theme.WHITE, confirm.confirm_button.bg)
        assert.are.equal(Theme.BLACK, confirm.confirm_button.fg)
        assert.are.equal(Theme.BLACK, confirm.cancel_button.bg)
        assert.are.equal(Theme.WHITE, confirm.cancel_button.fg)

        -- JumpPageDialog
        local jump = ModalSheet.showJumpPageDialog({
            current_page = 3,
            total_pages = 20,
            ui_manager = ui,
            screen = screen,
        })
        jump:setInput("99")
        assert.is_false((jump:confirm()))
        local bb_jump = makeOrderedMockBlitbuffer(600, 800)
        jump:paintTo(bb_jump, 0, 0)
        local found_readout = false
        for i = 1, #bb_jump.texts do
            if bb_jump.texts[i].text == "99 / 20" then
                found_readout = true
                assert.are.equal(Theme.WHITE, bb_jump.texts[i].opts.fg)
                assert.are.equal(Theme.BLACK, bb_jump.texts[i].opts.bg)
            end
        end
        assert.is_true(found_readout)

        -- MonoBottomSheet
        local row = Theme.MonoToggleRow:new{ title = "自动裁边", value = true, width = 572 }
        local sheet = ModalSheet.MonoBottomSheet:new{
            title = "阅读设置",
            blocks = { row },
            width = 600,
            max_height = 420,
            ui_manager = ui,
            screen = screen,
        }
        local bb_sheet = makeOrderedMockBlitbuffer(600, 800)
        sheet:paintTo(bb_sheet, 0, 0)
        assert.are.equal(Theme.BLACK, bb_sheet.rects[1].color) -- drawer fill
        assert.are.equal(Theme.WHITE, bb_sheet.rects[2].color) -- top 2px border
        assert.are.equal(Theme.WHITE, sheet.close_button.bg) -- selected close button
        assert.are.equal(Theme.BLACK, sheet.close_button.fg)
        assert.are.equal(Theme.BLACK, sheet.prev_button.bg)
        assert.are.equal(Theme.WHITE, sheet.prev_button.fg)
    end)

    it("blocks remote passthrough on MonoDialog, showConfirm, showJumpPageDialog, and showTextInputDialog", function()
        local ui = makeFakeUi()
        local screen = { w = 600, h = 800, dpi = 167 }
        local FakeNativeInput = {}
        function FakeNativeInput:new(spec)
            return {
                _spec = spec,
                getInputText = function() return "val" end,
                onShowKeyboard = function() end,
            }
        end

        local modals = {
            ModalSheet.MonoDialog:new{ title = "基础", message = "测试", ui_manager = ui, screen = screen },
            ModalSheet.showConfirm({ title = "确认", ui_manager = ui, screen = screen }),
            ModalSheet.showJumpPageDialog({ current_page = 1, total_pages = 30, ui_manager = ui, screen = screen }),
            ModalSheet.showTextInputDialog({ title = "回退输入", ui_manager = ui, screen = screen }),
            ModalSheet.showTextInputDialog({
                title = "原生输入",
                input_dialog_class = FakeNativeInput,
                ui_manager = ui,
                screen = screen,
            }),
        }

        for i = 1, #modals do
            local reader_events, dispatch = makeStackWithReader()
            local dlg = modals[i]
            assert.is_true(dispatch(dlg, "onGotoViewRel", 1))
            assert.is_true(dispatch(dlg, "onGotoViewRel", "-1"))
            assert.is_true(dispatch(dlg, "onGotoViewRel", "0"))
            assert.is_true(dispatch(dlg, "onGotoView", 3))
            assert.is_true(dispatch(dlg, "onGotoPage", 5))
            assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_events)
        end
    end)

    it("supports multi-page remote turns on showChoiceDialog when enabled and blocks single-page/disabled/closed", function()
        local ui = makeFakeUi()
        local screen = { w = 600, h = 800, dpi = 167 }
        local many_choices = {}
        for i = 1, 15 do
            many_choices[i] = { label = "版本 " .. i, value = i }
        end

        -- 1. Multi-page with remote disabled -> swallows without turning dialog or underlying reader
        local reader_off, dispatch_off = makeStackWithReader()
        local dlg_off = ModalSheet.showChoiceDialog({
            title = "选择",
            choices = many_choices,
            max_height = 420,
            ui_manager = ui,
            screen = screen,
        })
        assert.is_true(dlg_off:getPageCount() > 1)
        assert.is_true(dispatch_off(dlg_off, "onGotoViewRel", 1))
        assert.is_true(dispatch_off(dlg_off, "onGotoPage", 5))
        assert.are.equal(1, dlg_off:getPage())
        assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_off)

        -- 2. Multi-page with remote enabled -> turns dialog pages, blocks GotoPage, stops after close
        local reader_on, dispatch_on = makeStackWithReader()
        local dlg_on = ModalSheet.showChoiceDialog({
            title = "选择",
            choices = many_choices,
            max_height = 420,
            ui_manager = ui,
            screen = screen,
            remote_control_enabled = true,
        })
        assert.is_true(dlg_on:getPageCount() > 1)
        assert.is_true(dispatch_on(dlg_on, "onGotoViewRel", 1))
        assert.are.equal(2, dlg_on:getPage())
        assert.is_true(dispatch_on(dlg_on, "onGotoViewRel", -1))
        assert.are.equal(1, dlg_on:getPage())
        assert.is_true(dispatch_on(dlg_on, "onGotoViewRel", "0"))
        assert.are.equal(1, dlg_on:getPage())
        assert.is_true(dispatch_on(dlg_on, "onGotoPage", 5))
        assert.are.equal(1, dlg_on:getPage())
        dlg_on:close()
        assert.is_true(dispatch_on(dlg_on, "onGotoViewRel", 1))
        assert.are.equal(1, dlg_on:getPage())
        assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_on)

        -- 3. Single-page even when remote enabled -> still swallows without leaking
        local reader_single, dispatch_single = makeStackWithReader()
        local dlg_single = ModalSheet.showChoiceDialog({
            title = "单页选择",
            choices = { { label = "唯一项", value = 1 } },
            max_height = 420,
            ui_manager = ui,
            screen = screen,
            remote_control_enabled = true,
        })
        assert.are.equal(1, dlg_single:getPageCount())
        assert.is_true(dispatch_single(dlg_single, "onGotoViewRel", 1))
        assert.is_true(dispatch_single(dlg_single, "onGotoPage", 5))
        assert.are.equal(1, dlg_single:getPage())
        assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_single)
    end)

    it("supports multi-page remote turns on MonoBottomSheet and blocks single-page/disabled/shrunk passthrough", function()
        local ui = makeFakeUi()
        local screen = { w = 600, h = 800, dpi = 167 }
        local function makeBlocks(n)
            local list = {}
            for i = 1, n do
                list[i] = Theme.MonoToggleRow:new{ title = "项 " .. i, height = 44, width = 572 }
            end
            return list
        end

        -- 1. Multi-page with remote disabled -> swallows without turning sheet or reader
        local reader_off, dispatch_off = makeStackWithReader()
        local sheet_off = ModalSheet.MonoBottomSheet:new{
            title = "设置",
            blocks = makeBlocks(16),
            width = 600,
            max_height = 420,
            ui_manager = ui,
            screen = screen,
        }
        assert.is_true(sheet_off:getPageCount() >= 3)
        assert.is_true(dispatch_off(sheet_off, "onGotoViewRel", 1))
        assert.is_true(dispatch_off(sheet_off, "onGotoPage", 5))
        assert.are.equal(1, sheet_off:getPage())
        assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_off)

        -- 2. Multi-page with remote enabled -> turns drawer pages, blocks GotoPage/GotoView,
        --    and switches to swallow-only when setBlocks shrinks to 1 page
        local remote_flag = true
        local reader_on, dispatch_on = makeStackWithReader()
        local sheet_on = ModalSheet.MonoBottomSheet:new{
            title = "设置",
            blocks = makeBlocks(16),
            width = 600,
            max_height = 420,
            ui_manager = ui,
            screen = screen,
            is_remote_enabled = function() return remote_flag end,
        }
        assert.is_true(sheet_on:getPageCount() >= 3)
        assert.is_true(dispatch_on(sheet_on, "onGotoViewRel", "1"))
        assert.are.equal(2, sheet_on:getPage())
        assert.is_true(dispatch_on(sheet_on, "onGotoViewRel", 1))
        assert.are.equal(3, sheet_on:getPage())
        assert.is_true(dispatch_on(sheet_on, "onGotoViewRel", "-1"))
        assert.are.equal(2, sheet_on:getPage())
        assert.is_true(dispatch_on(sheet_on, "onGotoViewRel", "0"))
        assert.are.equal(2, sheet_on:getPage())
        assert.is_true(dispatch_on(sheet_on, "onGotoPage", 9))
        assert.is_true(dispatch_on(sheet_on, "onGotoView", 1))
        assert.are.equal(2, sheet_on:getPage())

        -- Shrink to 1 page -> remote turns blocked cleanly without leaking
        sheet_on:setBlocks(makeBlocks(1), true)
        assert.are.equal(1, sheet_on:getPageCount())
        assert.is_true(dispatch_on(sheet_on, "onGotoViewRel", 1))
        assert.are.equal(1, sheet_on:getPage())

        -- Re-expand to multi-page and disable remote dynamically
        sheet_on:setBlocks(makeBlocks(16), true)
        remote_flag = false
        assert.is_true(dispatch_on(sheet_on, "onGotoViewRel", 1))
        assert.are.equal(1, sheet_on:getPage())
        assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_on)

        -- 3. Single-page sheet initialized with config.plugin.remote_control_enabled = true -> swallows
        local reader_single, dispatch_single = makeStackWithReader()
        local sheet_single = ModalSheet.MonoBottomSheet:new{
            title = "单页抽屉",
            blocks = makeBlocks(1),
            width = 600,
            max_height = 420,
            ui_manager = ui,
            screen = screen,
            config = { plugin = { remote_control_enabled = true } },
        }
        assert.are.equal(1, sheet_single:getPageCount())
        assert.is_true(dispatch_single(sheet_single, "onGotoViewRel", 1))
        assert.is_true(dispatch_single(sheet_single, "onGotoPage", 5))
        assert.are.equal(1, sheet_single:getPage())
        assert.are.same({ next = 0, prev = 0, goto_view = 0, goto_page = 0 }, reader_single)
    end)
end)

-- ============================================================================
-- 4. EinkSwipeGovernor Night Mode smart_ghost & Daytime Non-Regression
-- ============================================================================

describe("reader.eink_swipe_governor night smart_ghost refresh governance", function()
    local saved_reader_settings
    local saved_device_loaded

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        saved_device_loaded = package.loaded["device"]
        _G.G_reader_settings = nil
        package.loaded["device"] = nil
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    after_each(function()
        _G.G_reader_settings = saved_reader_settings
        package.loaded["device"] = saved_device_loaded
        Theme.setThemeMode(Theme.DEFAULT_THEME_MODE)
    end)

    it("keeps UD-06 every_1 default and all AT-10 constants intact", function()
        local gov = EinkSwipeGovernor.new()
        assert.are.equal("every_1", gov.refresh_policy)
        assert.are.equal(24, EinkSwipeGovernor.GHOSTING_GRID_W)
        assert.are.equal(32, EinkSwipeGovernor.GHOSTING_GRID_H)
        assert.are.equal(0.62, EinkSwipeGovernor.GHOSTING_DECAY_GAMMA)
        assert.are.equal(0.014, EinkSwipeGovernor.GHOSTING_DRIFT_EPSILON)
        assert.are.equal(9.0, EinkSwipeGovernor.GHOSTING_MASKING_BETA)
        assert.are.equal(0.34, EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD)
        assert.are.equal(0.14, EinkSwipeGovernor.GHOSTING_GLOBAL_THRESHOLD)
        assert.are.equal(36, EinkSwipeGovernor.GHOSTING_HARD_MAX_PAGES)
        assert.are.equal(8, EinkSwipeGovernor.SWIPE_STRIPS_NON_MTK)
        assert.are.equal(24000, EinkSwipeGovernor.SWIPE_STRIP_INTERVAL_US)
    end)

    it("relaxes smart_ghost soft refresh count using night_full_refresh_count in dark UI", function()
        local settings = makeReadOnlySettings(5)
        local screen = { w = 1072, h = 1448, night_mode = true }
        Theme.setThemeMode("follow_host", screen) -- want_dark_ui == true

        local gov = EinkSwipeGovernor.new({
            refresh_policy = "smart_ghost",
            screen = screen,
            reader_settings = settings,
        })

        -- Alternate dark (0.05) -> bright (0.98) transitions that would trigger peak on turn 2 in daytime
        local dark = makeUniformGrid(0.05)
        local bright = makeUniformGrid(0.98)

        local r1 = gov:evaluateTurn(dark)
        assert.is_false(r1.need_full_refresh)
        assert.are.equal(5, r1.soft_min_pages)
        assert.are.equal(5, r1.night_full_refresh_count)

        local r2 = gov:evaluateTurn(bright)
        assert.is_true(r2.peak_ghost >= EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD)
        assert.is_false(r2.need_full_refresh)
        assert.is_nil(r2.reason)

        local r3 = gov:evaluateTurn(dark)
        assert.is_false(r3.need_full_refresh)

        local r4 = gov:evaluateTurn(bright)
        assert.is_true(r4.peak_ghost >= EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD)
        assert.is_false(r4.need_full_refresh)

        -- Page 5 meets night_full_refresh_count=5 -> soft refresh now allowed (global/peak still high)
        local r5 = gov:evaluateTurn(bright)
        assert.is_true(r5.need_full_refresh)
        assert.is_true(r5.reason == "peak" or r5.reason == "global")
        assert.are.equal(5, r5.pages_since_full)
        assert.is_true(#settings.read_keys >= 5)
    end)

    it("supports explicit opts.want_dark_ui, performTurnRefresh forwarding, and G_reader_settings fallback", function()
        _G.G_reader_settings = makeReadOnlySettings("4")
        local gov = EinkSwipeGovernor.new({ refresh_policy = "smart_ghosting" })
        local dark = makeUniformGrid(0.05)
        local bright = makeUniformGrid(0.98)

        -- Explicit opts.want_dark_ui=true activates night_full_refresh_count even without dark screen
        assert.is_false(gov:evaluateTurn(dark, "smart_ghost", { want_dark_ui = true }).need_full_refresh)
        local r2 = gov:evaluateTurn(bright, "smart_ghost", { want_dark_ui = true })
        assert.is_false(r2.need_full_refresh)
        assert.are.equal(4, r2.soft_min_pages)

        -- performTurnRefresh forwards opts.want_dark_ui & opts.reader_settings into evaluateTurn
        local dirty_modes = {}
        local ui_mgr = {
            setDirty = function(_, _widget, mode)
                dirty_modes[#dirty_modes + 1] = mode
            end,
        }
        local res3 = gov:performTurnRefresh({
            curr_luma_grid = dark,
            policy = "smart_ghost",
            want_dark_ui = true,
            ui_manager = ui_mgr,
            widget = "reader",
        })
        assert.are.not_equal("full", res3.mode)

        local res4 = gov:performTurnRefresh({
            curr_luma_grid = bright,
            policy = "smart_ghost",
            want_dark_ui = true,
            ui_manager = ui_mgr,
            widget = "reader",
        })
        assert.are.equal("full", res4.mode)
        assert.are.equal("full", dirty_modes[#dirty_modes])
    end)

    it("enforces GHOSTING_HARD_MAX_PAGES (36) safety guardrail when night_full_refresh_count exceeds 36", function()
        local settings = makeReadOnlySettings(120)
        local gov = EinkSwipeGovernor.new({
            refresh_policy = "smart_ghosting",
            reader_settings = settings,
            want_dark_ui = true,
        })
        local dark = makeUniformGrid(0.05)
        local bright = makeUniformGrid(0.98)

        for p = 1, 35 do
            local r = gov:evaluateTurn((p % 2 == 1) and dark or bright)
            assert.is_false(r.need_full_refresh, "page " .. p .. " soft refresh should be deferred")
            assert.are.equal(36, r.soft_min_pages)
        end
        local r36 = gov:evaluateTurn(bright)
        assert.is_true(r36.need_full_refresh)
        assert.are.equal("hard_max", r36.reason)
        assert.are.equal(36, r36.pages_since_full)
    end)

    it("ignores invalid/missing/throwing night_full_refresh_count and preserves daytime & every_1 behavior", function()
        local dark = makeUniformGrid(0.05)
        local bright = makeUniformGrid(0.98)

        -- 1. Invalid values fall back cleanly to soft_min_pages = 1
        for _, bad_val in ipairs({ nil, 0, -5, 2.5, "abc", false }) do
            local gov_bad = EinkSwipeGovernor.new({
                refresh_policy = "smart_ghosting",
                want_dark_ui = true,
                reader_settings = makeReadOnlySettings(bad_val),
            })
            gov_bad:evaluateTurn(dark)
            local r = gov_bad:evaluateTurn(bright)
            assert.is_true(r.need_full_refresh)
            assert.are.equal("peak", r.reason)
            assert.are.equal(1, r.soft_min_pages)
        end

        -- Throwing readSetting never crashes
        local throwing_settings = {
            readSetting = function() error("corrupt settings") end,
        }
        local gov_err = EinkSwipeGovernor.new({
            refresh_policy = "smart_ghosting",
            want_dark_ui = true,
            reader_settings = throwing_settings,
        })
        gov_err:evaluateTurn(dark)
        assert.is_true(gov_err:evaluateTurn(bright).need_full_refresh)

        -- 2. Daytime (want_dark_ui=false): ignores night_full_refresh_count=12 completely
        local day_screen = { w = 1072, h = 1448, night_mode = false }
        Theme.setThemeMode("follow_host", day_screen)
        local gov_day = EinkSwipeGovernor.new({
            refresh_policy = "smart_ghosting",
            screen = day_screen,
            reader_settings = makeReadOnlySettings(12),
        })
        gov_day:evaluateTurn(dark)
        local r_day = gov_day:evaluateTurn(bright)
        assert.is_true(r_day.need_full_refresh)
        assert.are.equal("peak", r_day.reason)
        assert.are.equal(1, r_day.soft_min_pages)
        assert.is_nil(r_day.night_full_refresh_count)

        -- Forced light mode even when host_night=true -> want_dark_ui=false -> daytime behavior
        local host_night_screen = { w = 1072, h = 1448, night_mode = true }
        Theme.setThemeMode("light", host_night_screen)
        local gov_light = EinkSwipeGovernor.new({
            refresh_policy = "smart_ghosting",
            screen = host_night_screen,
            reader_settings = makeReadOnlySettings(12),
        })
        gov_light:evaluateTurn(dark)
        local r_light = gov_light:evaluateTurn(bright)
        assert.is_true(r_light.need_full_refresh)
        assert.are.equal("peak", r_light.reason)
        assert.are.equal(1, r_light.soft_min_pages)

        -- 3. Default every_1 policy is untouched in dark mode
        local gov_every1 = EinkSwipeGovernor.new({
            want_dark_ui = true,
            reader_settings = makeReadOnlySettings(12),
        })
        local r_e1 = gov_every1:evaluateTurn(dark)
        assert.is_true(r_e1.need_full_refresh)
        assert.are.equal("every_1", r_e1.reason)
    end)
end)
