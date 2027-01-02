--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Comprehensive offline unit tests for Wave K-2 UI primitives:
- ui/theme.lua (1-bit 0dp primitives, scaling, metrics, item badges)
- ui/widgets.lua (5-profile x 3-density x 3-scale zero-overflow grid, dashed box,
  CoverRefreshCoalescer 0.20s/0.45s without debounce, StaticGrid Blitbuffer :free()
  zero-leak & zero-empty-row FocusManager layout, EinkPagerBar)
- ui/modal_sheet.lua (paginateBlocks, MonoDialog 2/4/1 double-border & factories,
  MonoBottomSheet pinned header + zero-scroll pagination + PgFwd/PgBack keys)
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local Theme = require("ui.theme")
local Widgets = require("ui.widgets")
local ModalSheet = require("ui.modal_sheet")

local function makeMockBlitbuffer(w, h)
    local bb = {
        w = w or 1404,
        h = h or 1872,
        rects = {},
        texts = {},
        blits = {},
        free_count = 0,
    }
    function bb:getWidth()
        return self.w
    end
    function bb:getHeight()
        return self.h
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
    end
    return bb
end

local function makeFakeScheduler(start_time)
    local now = start_time or 0
    local tasks = {}
    local ui = {
        shown = {},
        closed = {},
        dirty = {},
        schedule_calls = 0,
        unschedule_calls = 0,
    }

    -- Poison pill: verify no widget ever invokes KOReader's buggy debounce method (INVARIANT §1.6).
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

    local function clock()
        return now
    end

    local function advance(dt)
        now = now + dt
        local safety = 0
        while safety < 100 do
            safety = safety + 1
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

    local function activeCount()
        local count = 0
        for i = 1, #tasks do
            if tasks[i].active then
                count = count + 1
            end
        end
        return count
    end

    local function lastScheduledDelay()
        for i = #tasks, 1, -1 do
            if tasks[i].active then
                return tasks[i].delay
            end
        end
        return nil
    end

    return {
        ui = ui,
        clock = clock,
        advance = advance,
        activeCount = activeCount,
        lastScheduledDelay = lastScheduledDelay,
    }
end

local function assertZeroEmptyFocusRows(layout)
    assert.is_table(layout)
    for r = 1, #layout do
        local row = layout[r]
        assert.is_table(row)
        assert.is_true(#row > 0, string.format("focus layout row %d must not be empty", r))
        for c = 1, #row do
            assert.is_not_nil(row[c], string.format("focus layout[%d][%d] must not be nil", r, c))
            assert.is_true(row[c].is_focusable == true, "all widgets in focus layout must be focusable")
        end
    end
end

describe("ui.theme 1-bit 0dp primitives and pure utilities", function()
    it("enforces global 1-bit 0dp constants and scales", function()
        assert.are.equal(0, Theme.RADIUS)
        assert.are.equal(1, Theme.BORDER_THIN)
        assert.are.equal(2, Theme.BORDER_THICK)
        assert.are.equal(2, Theme.DIALOG_OUTER_BORDER)
        assert.are.equal(4, Theme.DIALOG_GAP)
        assert.are.equal(1, Theme.DIALOG_INNER_BORDER)
        assert.are.same({ 1.0, 1.15, 1.30 }, Theme.TEXT_SCALES)
        assert.are.same({ "large", "standard", "compact" }, Theme.GRID_DENSITIES)
        assert.is_not_nil(Theme.BLACK)
        assert.is_not_nil(Theme.WHITE)
        assert.are_not.equal(Theme.BLACK, Theme.WHITE)
    end)

    it("clamps text scales and scales font sizes with minimum floor of 10pt", function()
        assert.are.equal(1.0, Theme.clampTextScale(nil))
        assert.are.equal(1.0, Theme.clampTextScale("bad"))
        assert.are.equal(1.0, Theme.clampTextScale(0 / 0))
        assert.are.equal(1.0, Theme.clampTextScale(0.5))
        assert.are.equal(1.0, Theme.clampTextScale(1.0))
        assert.are.equal(1.15, Theme.clampTextScale(1.15))
        assert.are.equal(1.15, Theme.clampTextScale(1.12))
        assert.are.equal(1.30, Theme.clampTextScale(1.30))
        assert.are.equal(1.30, Theme.clampTextScale(2.5))

        assert.are.equal(16, Theme.scaleFont(16, 1.0))
        assert.are.equal(18, Theme.scaleFont(16, 1.15))
        assert.are.equal(21, Theme.scaleFont(16, 1.30))
        assert.are.equal(10, Theme.scaleFont(6, 1.0))
    end)

    it("computes screen metrics from mock objects, method screens, and safe defaults", function()
        local def = Theme.getScreenMetrics(nil)
        assert.are.equal(1404, def.w)
        assert.are.equal(1872, def.h)
        assert.are.equal(300, def.dpi)
        assert.is_false(def.is_landscape)
        assert.is_true(math.abs(def.width_in - (1404 / 300)) < 1e-6)
        assert.is_true(math.abs(def.height_in - (1872 / 300)) < 1e-6)

        local land = Theme.getScreenMetrics({
            getWidth = function() return 2480 end,
            getHeight = function() return 1860 end,
            getDPI = function() return 300 end,
        })
        assert.are.equal(2480, land.w)
        assert.are.equal(1860, land.h)
        assert.are.equal(300, land.dpi)
        assert.is_true(land.is_landscape)
        assert.is_true(land.width_in > 8.2)
    end)

    it("formats concise series/book badges and preserves local_state offline contract", function()
        assert.are.equal("12卷", Theme.formatItemBadge({ type = "series", books_count = 12 }))
        assert.are.equal("3/12", Theme.formatItemBadge({ type = "series", books_count = 12, unread_count = 3 }))
        assert.are.equal("已读", Theme.formatItemBadge({ type = "series", books_count = 12, unread_count = 0 }))
        assert.are.equal("4/12", Theme.formatItemBadge({ booksCount = 12, booksReadCount = 8 }))

        assert.are.equal("已读", Theme.formatItemBadge({ type = "book", completed = true, pages_count = 180 }))
        assert.are.equal("12/180", Theme.formatItemBadge({ type = "book", page = 12, pages_count = 180 }))
        assert.are.equal("未读", Theme.formatItemBadge({ type = "book", page = 0, pages_count = 180 }))
        assert.are.equal("55/200", Theme.formatItemBadge({
            type = "book",
            readProgress = { page = 55, completed = false },
            media = { pagesCount = 200 },
        }))

        local badge_ready, state_ready = Theme.formatItemBadge({
            type = "book",
            page = 12,
            pages_count = 180,
            local_state = "ready",
        })
        assert.are.equal("ready", state_ready)
        assert.is_truthy(badge_ready:find("12/180", 1, true))
        assert.is_truthy(badge_ready:find("离线", 1, true))

        local badge_queued, state_queued = Theme.formatItemBadge({
            type = "series",
            books_count = 6,
            local_state = "queued",
        })
        assert.are.equal("queued", state_queued)
        assert.are.equal("6卷", badge_queued)
    end)

    it("enforces selected, unselected, and disabled 1-bit semantics on MonoButton and MonoChip", function()
        local tapped = 0
        local held = 0
        local primary = Theme.MonoButton:new{
            text = "开始阅读",
            selected = true,
            enabled = true,
            callback = function() tapped = tapped + 1 end,
            hold_callback = function() held = held + 1 end,
        }
        assert.are.equal(0, primary.radius)
        assert.are.equal(Theme.BLACK, primary.bg)
        assert.are.equal(Theme.WHITE, primary.fg)
        assert.is_true(primary.bold)
        assert.are.equal(Theme.BORDER_THICK, primary.border)
        assert.is_true(primary.is_focusable)
        assert.is_true(primary:onFocus())
        assert.is_true(primary.focused)
        assert.is_true(primary:onTap())
        assert.is_true(primary:onHold())
        assert.are.equal(1, tapped)
        assert.are.equal(1, held)
        assert.is_true(primary:onUnfocus())
        assert.is_false(primary.focused)

        local bb = makeMockBlitbuffer()
        primary:paintTo(bb, 10, 20)
        assert.is_true(#bb.rects >= 5)
        for i = 1, #bb.rects do
            assert.is_true(bb.rects[i].color == Theme.BLACK or bb.rects[i].color == Theme.WHITE)
        end

        local normal = Theme.MonoButton:new{ text = "详情", selected = false, enabled = true }
        assert.are.equal(Theme.WHITE, normal.bg)
        assert.are.equal(Theme.BLACK, normal.fg)
        assert.are.equal(Theme.BORDER_THIN, normal.border)
        assert.are.equal(0, normal.radius)
        assert.is_true(normal.is_focusable)

        local disabled_called = 0
        local disabled = Theme.MonoButton:new{
            text = "不可用",
            selected = true,
            enabled = false,
            callback = function() disabled_called = disabled_called + 1 end,
        }
        assert.are.equal(Theme.WHITE, disabled.bg)
        assert.are.equal(Theme.BLACK, disabled.fg)
        assert.are.equal(Theme.BORDER_THIN, disabled.border)
        assert.is_false(disabled.is_focusable)
        assert.is_false(disabled:onFocus())
        assert.is_false(disabled:onTap())
        assert.are.equal(0, disabled_called)

        local chip = Theme.MonoChip:new{ text = "已读", selected = true }
        assert.are.equal(0, chip.radius)
        assert.are.equal(Theme.BLACK, chip.bg)
        assert.are.equal(Theme.WHITE, chip.fg)
        assert.is_true(chip:getSize().h <= normal:getSize().h)
    end)

    it("supports MonoToggleRow, MonoStepper, MonoHeader, and MonoDivider interactions", function()
        local last_toggle = nil
        local row = Theme.MonoToggleRow:new{
            title = "反色显示",
            subtitle = "夜间纯黑底",
            value = false,
            width = 480,
            callback = function(v) last_toggle = v end,
        }
        assert.are.equal("[关]", row:getBadgeLabel())
        assert.is_true(row:onTap())
        assert.is_true(row.value)
        assert.is_true(last_toggle)
        assert.are.equal("[开]", row:getBadgeLabel())
        local bb = makeMockBlitbuffer()
        row:paintTo(bb, 0, 0)
        assert.is_true(#bb.rects > 0)

        local changes = {}
        local stepper = Theme.MonoStepper:new{
            title = "残影上限",
            value = 10,
            min = 10,
            max = 20,
            step = 5,
            unit = "页",
            width = 480,
            on_change = function(v) changes[#changes + 1] = v end,
        }
        assert.is_false(stepper.dec_button.enabled)
        assert.is_true(stepper.inc_button.enabled)
        assert.are.equal("10页", stepper:getValueText())
        stepper.inc_button:onTap()
        assert.are.equal(15, stepper.value)
        assert.is_true(stepper.dec_button.enabled)
        stepper:increment()
        assert.are.equal(20, stepper.value)
        assert.is_false(stepper.inc_button.enabled)
        stepper:increment()
        assert.are.equal(20, stepper.value)
        assert.are.same({ 15, 20 }, changes)
        assert.is_true(#stepper:getFocusRow() >= 1)
        stepper:paintTo(bb, 0, 60)

        local left_btn = Theme.MonoButton:new{ text = "返回" }
        local right_btn = Theme.MonoButton:new{ text = "搜索" }
        local header = Theme.MonoHeader:new{
            title = "MangaAlpha",
            subtitle = "书架",
            left_button = left_btn,
            right_buttons = { right_btn },
            width = 600,
        }
        assert.are.same({ left_btn, right_btn }, header:getFocusRow())
        header:paintTo(bb, 0, 0)

        local div = Theme.MonoDivider:new{ width = 600, thickness = 2 }
        assert.is_false(div.is_focusable)
        assert.are.equal(2, div:getSize().h)
        div:paintTo(bb, 0, 120)
    end)
end)

describe("ui.widgets grid layout, coalescer, StaticGrid, and EinkPagerBar", function()
    local SCREEN_PROFILES = {
        { name = "kindle-entry-6", w = 600, h = 800, dpi = 167 },
        { name = "kobo-aura-one-78", w = 1404, h = 1872, dpi = 300 },
        { name = "kindle-scribe-10-portrait", w = 1860, h = 2480, dpi = 300 },
        { name = "kindle-scribe-10-landscape", w = 2480, h = 1860, dpi = 300 },
        { name = "color-eink-7", w = 1264, h = 1680, dpi = 300 },
    }

    it("preserves AT-06 locked constants", function()
        assert.are.equal(0.20, Widgets.COVER_REFRESH_COALESCE_SEC)
        assert.are.equal(0.45, Widgets.COVER_REFRESH_MAX_WAIT_SEC)
    end)

    it("computes zero-overflow 7:10 grid across all 5 virtual screen profiles x 3 densities x 3 text scales", function()
        for p_idx = 1, #SCREEN_PROFILES do
            local prof = SCREEN_PROFILES[p_idx]
            local metrics = Theme.getScreenMetrics(prof)
            -- Simulate realistic bookshelf viewport (after header, pager & 5-tab bar)
            local content_w = metrics.w
            local content_h = math.floor(metrics.h * 0.78)
            for d_idx = 1, #Theme.GRID_DENSITIES do
                local density = Theme.GRID_DENSITIES[d_idx]
                for s_idx = 1, #Theme.TEXT_SCALES do
                    local scale = Theme.TEXT_SCALES[s_idx]
                    local layout = Widgets.computeGridLayout(metrics, density, {
                        content_w = content_w,
                        content_h = content_h,
                        text_scale = scale,
                    })
                    local ctx = string.format("%s/%s/%.2f", prof.name, density, scale)
                    assert.is_true(layout.cols >= 1, ctx .. ": cols >= 1")
                    assert.is_true(layout.rows >= 1, ctx .. ": rows >= 1")
                    assert.are.equal(layout.cols * layout.rows, layout.page_size, ctx .. ": page_size")
                    assert.are.equal(math.floor(layout.cover_w * 10 / 7), layout.cover_h, ctx .. ": strict 7:10 ratio")

                    local used_w = layout.cols * layout.card_w + (layout.cols - 1) * layout.gap_x + 2 * layout.pad_x
                    local used_h = layout.rows * layout.card_h + (layout.rows - 1) * layout.gap_y + 2 * layout.pad_y
                    assert.is_true(used_w <= content_w, string.format("%s: width overflow %d > %d", ctx, used_w, content_w))
                    assert.is_true(used_h <= content_h, string.format("%s: height overflow %d > %d", ctx, used_h, content_h))
                    assert.is_true(layout.total_w <= content_w, ctx .. ": total_w <= content_w")
                    assert.is_true(layout.total_h <= content_h, ctx .. ": total_h <= content_h")
                end
            end
        end

        -- Landscape Scribe 10" gets wide-screen bonus columns over portrait Scribe 10"
        local scribe_p = Widgets.computeGridLayout(Theme.getScreenMetrics(SCREEN_PROFILES[3]), "standard")
        local scribe_l = Widgets.computeGridLayout(Theme.getScreenMetrics(SCREEN_PROFILES[4]), "standard")
        assert.is_true(scribe_l.cols > scribe_p.cols)
    end)

    it("delivers balanced >=2-row shelves on 6-inch portrait and 10.3-inch landscape when prefer_min_rows=2", function()
        local cases = {
            { name = "kindle-entry-6", w = 600, h = 800, dpi = 167, chrome = 175, min_cols = 3, min_rows = 2 },
            { name = "kobo-clara-6", w = 758, h = 1024, dpi = 212, chrome = 225, min_cols = 3, min_rows = 2 },
            { name = "boox-103-land", w = 2480, h = 1860, dpi = 300, chrome = 315, min_cols = 5, min_rows = 2 },
        }
        for i = 1, #cases do
            local c = cases[i]
            local m = Theme.getScreenMetrics({ w = c.w, h = c.h, dpi = c.dpi })
            local content_h = c.h - c.chrome
            local layout = Widgets.computeGridLayout(m, "standard", {
                content_w = c.w,
                content_h = content_h,
                prefer_min_rows = 2,
                text_scale = 1.0,
            })
            assert.is_true(layout.cols >= c.min_cols, c.name .. " cols")
            assert.is_true(layout.rows >= c.min_rows, c.name .. " rows")
            assert.is_true(layout.total_w <= c.w, c.name .. " total_w")
            assert.is_true(layout.total_h <= content_h, c.name .. " total_h")
            assert.are.equal(math.floor(layout.cover_w * 10 / 7), layout.cover_h, c.name .. " 7:10 ratio")
        end
    end)

    it("draws pure 1-bit 1px black dashed segments on DashedPlaceholderBox", function()
        local box = Widgets.DashedPlaceholderBox:new{
            width = 140,
            height = 200,
            dash_len = 6,
            gap_len = 4,
            text = "加载中",
        }
        local bb = makeMockBlitbuffer()
        box:paintTo(bb, 10, 20)
        assert.are.equal(Theme.WHITE, bb.rects[1].color)
        assert.is_true(#bb.rects > 40)
        for i = 2, #bb.rects do
            assert.are.equal(Theme.BLACK, bb.rects[i].color)
            assert.is_true(bb.rects[i].w == 1 or bb.rects[i].h == 1)
        end
        assert.are.equal(1, #bb.texts)
    end)

    it("coalesces dirty rects within 0.20s, enforces 0.45s ceiling, supports cancel, and never calls debounce", function()
        -- Static source invariant check (INVARIANT §1.6)
        local fh = assert(io.open("ui/widgets.lua", "rb"))
        local src = fh:read("*a")
        fh:close()
        assert.is_nil(src:find("UIManager:debounce", 1, true))
        assert.is_nil(src:find(":debounce%(", 1, false))

        local sched = makeFakeScheduler(10.0)
        local flushes = {}
        local coalescer = Widgets.CoverRefreshCoalescer.new({
            ui_manager = sched.ui,
            clock = sched.clock,
            on_flush = function(rect)
                flushes[#flushes + 1] = { t = sched.clock(), rect = rect }
            end,
        })

        -- Two covers arrive within 0.10s -> merged bounding box flushed once at +0.30s
        coalescer:markDirty({ x = 10, y = 20, w = 100, h = 140 })
        assert.is_true(math.abs(sched.lastScheduledDelay() - 0.20) < 1e-6)
        sched.advance(0.10)
        assert.are.equal(0, #flushes)
        coalescer:markDirty({ x = 130, y = 30, w = 100, h = 140 })
        assert.is_true(math.abs(sched.lastScheduledDelay() - 0.20) < 1e-6)
        sched.advance(0.20)
        assert.are.equal(1, #flushes)
        assert.are.same({ x = 10, y = 20, w = 220, h = 150 }, flushes[1].rect)

        -- Continuous trickle every 0.15s -> capped at 0.45s ceiling (anti-starvation)
        coalescer:markDirty({ x = 0, y = 0, w = 50, h = 70 })
        sched.advance(0.15)
        coalescer:markDirty({ x = 60, y = 0, w = 50, h = 70 })
        sched.advance(0.15)
        coalescer:markDirty({ x = 120, y = 0, w = 50, h = 70 })
        -- Elapsed is 0.30s, remaining ceiling is 0.15s (< 0.20s coalesce window)
        assert.is_true(math.abs(sched.lastScheduledDelay() - 0.15) < 1e-6)
        sched.advance(0.15)
        assert.are.equal(2, #flushes)
        assert.are.same({ x = 0, y = 0, w = 170, h = 70 }, flushes[2].rect)

        -- cancel() aborts scheduled flush and clears dirty state
        coalescer:markDirty({ x = 5, y = 5, w = 40, h = 50 })
        assert.are.equal(1, sched.activeCount())
        coalescer:cancel()
        assert.are.equal(0, sched.activeCount())
        assert.is_false(coalescer:hasPending())
        sched.advance(1.0)
        assert.are.equal(2, #flushes)
    end)

    it("explicitly frees all Blitbuffers on replace, stale cover, page turn, and close (INVARIANT §1.1)", function()
        local sched = makeFakeScheduler(0)
        local dirty_flushes = {}
        local metrics = Theme.getScreenMetrics({ w = 1404, h = 1872, dpi = 300 })
        local layout = Widgets.computeGridLayout(metrics, "standard", {
            content_w = 1404,
            content_h = 1500,
        })
        assert.are.equal(3, layout.cols)

        local selected_item = nil
        local held_item = nil
        local grid = Widgets.StaticGrid:new{
            items = {
                { id = "s1", type = "series", title = "海贼王", books_count = 108, unread_count = 3, local_state = "ready" },
                { id = "s2", type = "series", title = "进击的巨人", books_count = 34, unread_count = 0 },
                { id = "b3", type = "book", title = "单行本", page = 12, pages_count = 180 },
            },
            layout = layout,
            ui_manager = sched.ui,
            clock = sched.clock,
            on_select = function(item) selected_item = item end,
            on_hold = function(item) held_item = item end,
            on_flush_dirty = function(rect) dirty_flushes[#dirty_flushes + 1] = rect end,
        }

        assert.are.equal("ready", grid.cards[1].local_state)
        assert.is_truthy(grid.cards[1].badge_text:find("离线", 1, true))

        local bb1 = makeMockBlitbuffer(layout.cover_w, layout.cover_h)
        local bb1_new = makeMockBlitbuffer(layout.cover_w, layout.cover_h)
        local bb2 = makeMockBlitbuffer(layout.cover_w, layout.cover_h)
        local bb_stale = makeMockBlitbuffer(layout.cover_w, layout.cover_h)

        -- Attach cover 1 & cover 2
        assert.is_true(grid:setCoverBlitbuffer("s1", bb1))
        assert.is_true(grid:setCoverBlitbuffer("s2", bb2))
        assert.are.equal(0, bb1.free_count)

        -- Replace cover 1 -> old bb1 must be freed immediately
        assert.is_true(grid:setCoverBlitbuffer("s1", bb1_new))
        assert.are.equal(1, bb1.free_count)
        assert.are.equal(0, bb1_new.free_count)

        -- Late cover for item not on current page -> freed immediately, returns false
        assert.is_false(grid:setCoverBlitbuffer("off-page-999", bb_stale))
        assert.are.equal(1, bb_stale.free_count)

        -- Painting grid blits attached covers & placeholders
        local screen_bb = makeMockBlitbuffer(1404, 1872)
        grid:paintTo(screen_bb, 0, 80)
        assert.are.equal(2, #screen_bb.blits)

        -- Hit test tap & hold on first card
        local c1 = grid.cards[1]
        assert.is_true(grid:onTap({ pos = { x = c1.dimen.x + 5, y = c1.dimen.y + 5 } }))
        assert.are.equal("s1", selected_item.id)
        assert.is_true(grid:onHold({ pos = { x = c1.dimen.x + 5, y = c1.dimen.y + 5 } }))
        assert.are.equal("s1", held_item.id)

        -- Coalesced dirty refresh triggers after 0.20s
        sched.advance(0.20)
        assert.are.equal(1, #dirty_flushes)

        -- Page turn via setItems -> frees bb1_new & bb2 and cancels pending dirty timers
        local bb3 = makeMockBlitbuffer(layout.cover_w, layout.cover_h)
        grid:setCoverBlitbuffer("b3", bb3)
        assert.is_true(grid.coalescer:hasPending())
        grid:setItems({ { id = "s4", type = "series", title = "第二页", books_count = 5 } }, layout)
        assert.are.equal(1, bb1_new.free_count)
        assert.are.equal(1, bb2.free_count)
        assert.are.equal(1, bb3.free_count)
        assert.is_false(grid.coalescer:hasPending())

        -- Attach cover on page 2 then close widget -> freed exactly once
        local bb4 = makeMockBlitbuffer(layout.cover_w, layout.cover_h)
        assert.is_true(grid:setCoverBlitbuffer("s4", bb4))
        grid:onCloseWidget()
        assert.are.equal(1, bb4.free_count)
        -- Double close safety: must NOT double-free
        grid:onCloseWidget()
        assert.are.equal(1, bb4.free_count)
    end)

    it("produces zero empty rows in StaticGrid:getFocusLayout for 0, 1, 5, and 9 items", function()
        local layout = Widgets.computeGridLayout(
            Theme.getScreenMetrics({ w = 1404, h = 1872, dpi = 300 }),
            "standard",
            { content_w = 1404, content_h = 2400 }
        )
        -- Ensure page_size >= 9 with cols == 3
        layout.cols = 3
        layout.rows = 3
        layout.page_size = 9

        local function makeItems(n)
            local out = {}
            for i = 1, n do
                out[i] = { id = "item-" .. i, type = "book", title = "卷 " .. i, pages_count = 100 }
            end
            return out
        end

        local grid = Widgets.StaticGrid:new{ items = {}, layout = layout }
        assert.are.equal(0, #grid:getFocusLayout())

        grid:setItems(makeItems(1), layout)
        local f1 = grid:getFocusLayout()
        assertZeroEmptyFocusRows(f1)
        assert.are.equal(1, #f1)
        assert.are.equal(1, #f1[1])

        grid:setItems(makeItems(5), layout)
        local f5 = grid:getFocusLayout()
        assertZeroEmptyFocusRows(f5)
        assert.are.equal(2, #f5)
        assert.are.equal(3, #f5[1])
        assert.are.equal(2, #f5[2])

        grid:setItems(makeItems(9), layout)
        local f9 = grid:getFocusLayout()
        assertZeroEmptyFocusRows(f9)
        assert.are.equal(3, #f9)
        assert.are.equal(3, #f9[1])
        assert.are.equal(3, #f9[2])
        assert.are.equal(3, #f9[3])
    end)

    it("manages EinkPagerBar page state, callbacks, and guaranteed non-empty focus row", function()
        local events = {}
        local bar = Widgets.EinkPagerBar:new{
            page = 1,
            total_pages = 5,
            width = 600,
            on_prev = function(p) events[#events + 1] = "prev:" .. p end,
            on_next = function(p) events[#events + 1] = "next:" .. p end,
            on_jump = function(p, tp) events[#events + 1] = "jump:" .. p .. "/" .. tp end,
        }
        assert.is_false(bar.first_button.enabled)
        assert.is_false(bar.prev_button.enabled)
        assert.is_true(bar.next_button.enabled)
        assert.is_true(bar.last_button.enabled)
        assert.are.equal("第 1 / 5 页", bar.page_button.text)
        assert.are.equal(3, #bar:getFocusRow())

        bar.next_button:onTap()
        bar.page_button:onTap()
        assert.are.same({ "next:2", "jump:1/5" }, events)

        bar:setPage(3, 5)
        assert.is_true(bar.first_button.enabled)
        assert.is_true(bar.prev_button.enabled)
        assert.is_true(bar.next_button.enabled)
        assert.is_true(bar.last_button.enabled)
        assert.are.equal(5, #bar:getFocusRow())

        -- Single-page case: prev & next disabled, page_button still guarantees non-empty focus row
        bar:setPage(1, 1)
        assert.is_false(bar.prev_button.enabled)
        assert.is_false(bar.next_button.enabled)
        local row = bar:getFocusRow()
        assert.are.equal(1, #row)
        assert.are.equal(bar.page_button, row[1])

        local bb = makeMockBlitbuffer(600, 800)
        bar:paintTo(bb, 0, 740)
        assert.is_true(#bb.rects > 0)
    end)
end)

describe("ui.modal_sheet paginateBlocks, MonoDialog, factories, and MonoBottomSheet", function()
    it("paginates whole blocks greedily without splitting or infinite loops", function()
        local empty = ModalSheet.paginateBlocks({}, 300)
        assert.are.equal(1, #empty)
        assert.are.equal(0, #empty[1])

        local blocks = {
            { id = 1, height = 100 },
            { id = 2, height = 100 },
            { id = 3, height = 150 },
            { id = 4, height = 50 },
        }
        local pages = ModalSheet.paginateBlocks(blocks, 220)
        assert.are.equal(2, #pages)
        assert.are.equal(2, #pages[1])
        assert.are.equal(2, #pages[2])
        assert.are.equal(1, pages[1][1].id)
        assert.are.equal(4, pages[2][2].id)

        -- Oversized single block gets its own page without infinite loop
        local oversized = {
            { id = "a", height = 90 },
            { id = "huge", getSize = function() return { w = 400, h = 650 } end },
            { id = "b", height = 80 },
        }
        local opages = ModalSheet.paginateBlocks(oversized, 200)
        assert.are.equal(3, #opages)
        assert.are.equal("a", opages[1][1].id)
        assert.are.equal("huge", opages[2][1].id)
        assert.are.equal("b", opages[3][1].id)
    end)

    it("renders MonoDialog with 2/4/1 double border, 0dp corners, zero gray scrim, and Back close", function()
        local sched = makeFakeScheduler(0)
        local closed_count = 0
        local dlg = ModalSheet.MonoDialog:new{
            title = "双线弹窗",
            message = "确认执行此操作？",
            buttons = {
                { text = "禁用项", enabled = false },
                { text = "取消" },
                { text = "确认", selected = true },
            },
            ui_manager = sched.ui,
            screen = { w = 1404, h = 1872, dpi = 300 },
            on_close = function() closed_count = closed_count + 1 end,
        }

        assert.are.equal(2, dlg.outer_border)
        assert.are.equal(4, dlg.inner_gap)
        assert.are.equal(1, dlg.inner_border)
        assert.are.equal(0, dlg.radius)
        assert.is_false(dlg.has_scrim)

        local focus = dlg:getFocusLayout()
        assertZeroEmptyFocusRows(focus)
        assert.are.equal(1, #focus)
        assert.are.equal(2, #focus[1]) -- disabled button excluded

        local bb = makeMockBlitbuffer(1404, 1872)
        dlg:paintTo(bb, 0, 0)
        -- First rect must be dialog box white fill (NOT full-screen gray scrim)
        assert.are.equal(Theme.WHITE, bb.rects[1].color)
        assert.is_true(bb.rects[1].w < 1404 and bb.rects[1].h < 1872)
        -- Outer border (2px) & inner border (1px inset by 2+4=6px)
        assert.are.equal(2, bb.rects[2].h)
        assert.are.equal(Theme.BLACK, bb.rects[2].color)
        assert.are.equal(bb.rects[1].x + 6, bb.rects[6].x)
        assert.are.equal(bb.rects[1].y + 6, bb.rects[6].y)
        assert.are.equal(1, bb.rects[6].h)

        -- Back key closes idempotently
        assert.is_true(dlg:onKeyPress("Back"))
        assert.are.equal(1, closed_count)
        assert.is_true(dlg:onBack())
        assert.are.equal(1, closed_count)
    end)

    it("supports showConfirm, auto-paginated showChoiceDialog, showJumpPageDialog validation, and showTextInputDialog", function()
        local sched = makeFakeScheduler(0)
        local confirmed = false
        local confirm_dlg = ModalSheet.showConfirm({
            title = "删除缓存",
            message = "仅清理 cache/ 目录",
            ui_manager = sched.ui,
            on_confirm = function() confirmed = true end,
        })
        assert.is_true(confirm_dlg.confirm_button.selected)
        assert.is_false(confirm_dlg.cancel_button.selected)
        confirm_dlg.confirm_button:onTap()
        assert.is_true(confirmed)

        -- Auto-paginated ChoiceDialog with 15 choices in short height -> zero scrolling, multi-page
        local choices = {}
        for i = 1, 15 do
            choices[i] = { label = "版本 " .. i, value = "v" .. i }
        end
        local picked_val = nil
        local choice_dlg = ModalSheet.showChoiceDialog({
            title = "选择版本",
            choices = choices,
            selected_value = "v2",
            max_height = 420,
            ui_manager = sched.ui,
            screen = { w = 600, h = 800, dpi = 167 },
            on_select = function(v) picked_val = v end,
        })
        assert.is_true(choice_dlg:getPageCount() > 1)
        assert.are.equal(1, choice_dlg:getPage())
        assertZeroEmptyFocusRows(choice_dlg:getFocusLayout())
        assert.is_true(choice_dlg:onKeyPress("PgFwd"))
        assert.are.equal(2, choice_dlg:getPage())
        assertZeroEmptyFocusRows(choice_dlg:getFocusLayout())
        assert.is_true(choice_dlg:onKeyPress("PgBack"))
        assert.are.equal(1, choice_dlg:getPage())
        choice_dlg:getCurrentPageChoices()[2]:onTap()
        assert.are.equal("v2", picked_val)

        -- JumpPageDialog strict 1..total_pages range validation
        local jumped_to = nil
        local jump_dlg = ModalSheet.showJumpPageDialog({
            current_page = 5,
            total_pages = 42,
            ui_manager = sched.ui,
            on_confirm = function(n) jumped_to = n end,
        })
        assertZeroEmptyFocusRows(jump_dlg:getFocusLayout())
        jump_dlg:setInput("0")
        local ok0, err0 = jump_dlg:confirm()
        assert.is_false(ok0)
        assert.is_string(err0)
        assert.is_nil(jumped_to)

        jump_dlg:setInput("43")
        local ok43 = jump_dlg:confirm()
        assert.is_false(ok43)
        assert.is_nil(jumped_to)

        jump_dlg:clearInput()
        local ok_empty = jump_dlg:confirm()
        assert.is_false(ok_empty)

        jump_dlg:appendDigit("2")
        jump_dlg:appendDigit("7")
        assert.are.equal("27", jump_dlg:getInputText())
        jump_dlg:stepBy(10)
        assert.are.equal("37", jump_dlg:getInputText())
        local ok_valid, res = jump_dlg:confirm()
        assert.is_true(ok_valid)
        assert.are.equal(37, res)
        assert.are.equal(37, jumped_to)

        -- TextInputDialog offline fallback + native injection path
        local submitted_text = nil
        local text_dlg = ModalSheet.showTextInputDialog({
            title = "输入 API Key",
            input = "init",
            ui_manager = sched.ui,
            on_confirm = function(txt) submitted_text = txt end,
        })
        text_dlg:setText("my-api-key-123")
        assert.are.equal("my-api-key-123", text_dlg:getInputText())
        text_dlg:submit()
        assert.are.equal("my-api-key-123", submitted_text)

        local native_val = nil
        local FakeNativeInput = {}
        function FakeNativeInput:new(spec)
            return {
                _spec = spec,
                getInputText = function() return "native-input" end,
                onShowKeyboard = function() end,
            }
        end
        local native_dlg = ModalSheet.showTextInputDialog({
            title = "原生输入",
            input_dialog_class = FakeNativeInput,
            ui_manager = sched.ui,
            on_confirm = function(txt) native_val = txt end,
        })
        assert.is_true(native_dlg.is_native_input_dialog)
        native_dlg:submit()
        assert.are.equal("native-input", native_val)
    end)

    it("renders MonoBottomSheet with pinned_blocks on every page, auto-pagination, PgFwd/PgBack, and zero empty focus rows", function()
        local sched = makeFakeScheduler(0)
        local tab1 = Theme.MonoChip:new{ text = "阅读", selected = true }
        local tab2 = Theme.MonoChip:new{ text = "画面" }
        local tab3 = Theme.MonoChip:new{ text = "操控" }
        local pinned_bar = Theme.MonoHeader:new{
            title = "作用域：全局",
            right_buttons = { tab1, tab2, tab3 },
            width = 572,
        }

        local blocks = {}
        for i = 1, 10 do
            blocks[i] = Theme.MonoToggleRow:new{
                title = "设置项 " .. i,
                value = (i % 2 == 0),
                width = 572,
            }
        end

        local closed = false
        local sheet = ModalSheet.MonoBottomSheet:new{
            title = "阅读器设置",
            pinned_blocks = { pinned_bar },
            blocks = blocks,
            width = 600,
            max_height = 420,
            ui_manager = sched.ui,
            screen = { w = 600, h = 800, dpi = 167 },
            on_close = function() closed = true end,
        }

        assert.are.equal(Theme.BORDER_THICK, sheet.top_border)
        assert.are.equal(0, sheet.radius)
        assert.is_false(sheet.has_scrim)
        assert.is_true(sheet:getPageCount() >= 3)
        assert.are.equal(1, sheet:getPage())
        assert.are.same({ pinned_bar }, sheet:getRenderedBlocks().pinned)
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        -- Paint page 1 and verify bottom-anchored position
        local bb = makeMockBlitbuffer(600, 800)
        sheet:paintTo(bb, 0, 0)
        assert.are.equal(800, sheet.sheet_dimen.y + sheet.sheet_dimen.h)

        -- Physical page-turn keys PgFwd / RPgFwd / PgBack / LPgBack turn sheet pages
        assert.is_true(sheet:onKeyPress("PgFwd"))
        assert.are.equal(2, sheet:getPage())
        assert.are.same({ pinned_bar }, sheet:getRenderedBlocks().pinned)
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        assert.is_true(sheet:onKeyPress("RPgFwd"))
        assert.are.equal(3, sheet:getPage())
        assert.are.same({ pinned_bar }, sheet:getRenderedBlocks().pinned)
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        assert.is_true(sheet:onKeyPress("LPgBack"))
        assert.are.equal(2, sheet:getPage())

        assert.is_true(sheet:onKeyPress("PgBack"))
        assert.are.equal(1, sheet:getPage())

        -- Replacing blocks with empty list keeps 1 page and zero empty focus rows (footer + pinned)
        assert.are.equal(1, sheet:setBlocks({}, true))
        assert.are.equal(1, sheet:getPage())
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        -- Back key closes bottom sheet
        assert.is_true(sheet:onKeyPress("Back"))
        assert.is_true(closed)
    end)

    it("repaints immediately on setBlocks/setPinnedBlocks, locks fixed_height across pages/tabs, and dirties all on close", function()
        local dirty_calls = {}
        local fake_ui = {
            show = function() end,
            close = function() end,
            setDirty = function(_self, target, mode)
                dirty_calls[#dirty_calls + 1] = { target = target, mode = mode }
            end,
        }

        -- Build 15 blocks so page 1 has 6 items, page 2 has 6 items, page 3 has 3 items.
        local function makeBlocks(n)
            local list = {}
            for i = 1, n do
                list[i] = Theme.MonoToggleRow:new{
                    title = "设置项 " .. i,
                    height = 44,
                    width = 572,
                }
            end
            return list
        end

        local pinned1 = Theme.MonoHeader:new{ title = "阅读模式", width = 572 }
        local pinned2 = Theme.MonoHeader:new{ title = "色彩滤镜", width = 572 }

        -- 1. Default fixed_height = true: page 1 (6 items) -> page 3 (3 items) keeps sy and h constant.
        local sheet = ModalSheet.MonoBottomSheet:new{
            title = "阅读设置",
            pinned_blocks = { pinned1 },
            blocks = makeBlocks(15),
            width = 600,
            max_height = 480,
            ui_manager = fake_ui,
            screen = { w = 600, h = 800, dpi = 167 },
        }
        sheet._shown_on_ui = fake_ui
        assert.is_true(sheet.fixed_height)
        assert.are.equal(0, #dirty_calls) -- init does not emit spurious setDirty

        local bb = makeMockBlitbuffer(600, 800)
        sheet:paintTo(bb, 0, 0)
        local p1_y = sheet.sheet_dimen.y
        local p1_h = sheet.sheet_dimen.h
        local p1_count = #sheet:getCurrentPageBlocks()
        assert.is_true(sheet:getPageCount() >= 3)

        sheet:setPage(sheet:getPageCount())
        sheet:paintTo(bb, 0, 0)
        assert.is_true(#sheet:getCurrentPageBlocks() < p1_count)
        assert.are.equal(p1_y, sheet.sheet_dimen.y)
        assert.are.equal(p1_h, sheet.sheet_dimen.h)
        assert.are.equal(1, #dirty_calls)
        assert.are.equal(sheet, dirty_calls[1].target)
        assert.are.equal("ui", dirty_calls[1].mode)

        -- setPinnedBlocks & setBlocks (switching tab to fewer items) immediately trigger setDirty and keep height fixed.
        sheet:setPinnedBlocks({ pinned2 })
        assert.are.equal(2, #dirty_calls)
        assert.are.equal(sheet, dirty_calls[2].target)
        assert.are.equal("ui", dirty_calls[2].mode)

        sheet:setBlocks(makeBlocks(2), true)
        assert.are.equal(3, #dirty_calls)
        assert.are.equal(sheet, dirty_calls[3].target)
        assert.are.equal("ui", dirty_calls[3].mode)
        assert.are.equal(p1_y, sheet.sheet_dimen.y)
        assert.are.equal(p1_h, sheet.sheet_dimen.h)

        -- Closing sheet always dirties "all" so underlying page is cleanly restored.
        sheet:close()
        assert.are.equal(4, #dirty_calls)
        assert.are.equal("all", dirty_calls[4].target)
        assert.are.equal("ui", dirty_calls[4].mode)

        -- 2. Explicit fixed_height = false: shrinking height triggers "all" dirty repaint as safety net.
        local dyn_dirty = {}
        local dyn_ui = {
            close = function() end,
            setDirty = function(_self, target, mode)
                dyn_dirty[#dyn_dirty + 1] = { target = target, mode = mode }
            end,
        }
        local dyn_sheet = ModalSheet.MonoBottomSheet:new{
            title = "动态抽屉",
            blocks = makeBlocks(15),
            width = 600,
            max_height = 480,
            fixed_height = false,
            ui_manager = dyn_ui,
            screen = { w = 600, h = 800, dpi = 167 },
        }
        dyn_sheet._shown_on_ui = dyn_ui
        local tall_h = dyn_sheet.sheet_dimen.h
        dyn_sheet:setBlocks(makeBlocks(1), true)
        assert.is_true(dyn_sheet.sheet_dimen.h < tall_h)
        assert.are.equal(1, #dyn_dirty)
        assert.are.equal("all", dyn_dirty[1].target)
        assert.are.equal("ui", dyn_dirty[1].mode)
    end)
end)

describe("KOReader two-arg InputContainer:onGesture(nil, ev) dispatch regressions", function()
    -- Mirrors KOReader InputContainer:onGesture -> self:handleEvent(Event:new(eventname, gsseq.args, ev))
    local function dispatchKoGesture(widget, eventname, pos)
        local ev = {
            ges = eventname == "HoldSelect" and "hold" or "tap",
            pos = { x = pos.x, y = pos.y, w = 0, h = 0 },
        }
        return widget:handleEvent({
            handler = "on" .. eventname,
            args = { [1] = nil, [2] = ev, n = 2 },
        })
    end

    local function centerOf(dimen)
        return {
            x = dimen.x + math.floor(dimen.w / 2),
            y = dimen.y + math.floor(dimen.h / 2),
        }
    end

    it("extracts gesture from both KOReader (nil, ev) and single-arg (ev) invocations", function()
        local ev = { pos = { x = 12, y = 34 } }
        assert.are.equal(ev, Theme.extractGesture(nil, ev))
        assert.are.equal(ev, Theme.extractGesture("ignored_arg", ev))
        assert.are.equal(ev, Theme.extractGesture(ev))
        assert.is_nil(Theme.extractGesture(nil, nil))
    end)

    it("renders and routes (nil, ev) taps/holds on MonoHeader for both left_widgets/right_widgets and left_button/right_buttons", function()
        local hits = {}
        local l1 = Theme.MonoChip:new{ text = "最近添加", callback = function() hits[#hits + 1] = "l1" end }
        local l2 = Theme.MonoChip:new{ text = "继续阅读", callback = function() hits[#hits + 1] = "l2" end }
        local r1 = Theme.MonoButton:new{
            text = "搜索",
            callback = function() hits[#hits + 1] = "r1" end,
            hold_callback = function() hits[#hits + 1] = "r1_hold" end,
        }
        local r2 = Theme.MonoButton:new{ text = "设置", callback = function() hits[#hits + 1] = "r2" end }
        local r3 = Theme.MonoButton:new{ text = "退出", callback = function() hits[#hits + 1] = "r3" end }

        -- Style A: left_widgets / right_widgets (EinkShell / SetupLoginView contract)
        local hdr_a = Theme.MonoHeader:new{
            title = "",
            left_widgets = { l1, l2 },
            right_widgets = { r1, r2, r3 },
            width = 600,
        }
        local bb = makeMockBlitbuffer(600, 800)
        hdr_a:paintTo(bb, 10, 20)
        assert.are.equal(10, hdr_a.dimen.x)
        assert.are.equal(20, hdr_a.dimen.y)
        -- All 5 buttons painted within header bounds with zero overlap
        local all_btns = { l1, l2, r1, r2, r3 }
        for i = 1, #all_btns do
            local d = all_btns[i].dimen
            assert.is_true(d.x >= 10 and (d.x + d.w) <= 610)
            assert.is_true(d.y >= 20 and (d.y + d.h) <= (20 + hdr_a.dimen.h))
            for j = i + 1, #all_btns do
                local d2 = all_btns[j].dimen
                local ov_x = d.x < (d2.x + d2.w) and (d.x + d.w) > d2.x
                assert.is_false(ov_x, "header buttons must not overlap horizontally")
            end
        end

        assert.is_true(dispatchKoGesture(hdr_a, "TapSelect", centerOf(l1.dimen)))
        assert.is_true(dispatchKoGesture(hdr_a, "TapSelect", centerOf(l2.dimen)))
        assert.is_true(dispatchKoGesture(hdr_a, "TapSelect", centerOf(r1.dimen)))
        assert.is_true(dispatchKoGesture(hdr_a, "HoldSelect", centerOf(r1.dimen)))
        assert.is_true(dispatchKoGesture(hdr_a, "TapSelect", centerOf(r2.dimen)))
        assert.is_true(dispatchKoGesture(hdr_a, "TapSelect", centerOf(r3.dimen)))
        assert.are.same({ "l1", "l2", "r1", "r1_hold", "r2", "r3" }, hits)

        -- Style B: left_button / right_buttons (SettingsView / ReaderChrome contract)
        local back_hits = 0
        local right_hits = 0
        local back_btn = Theme.MonoButton:new{ text = "← 返回", callback = function() back_hits = back_hits + 1 end }
        local aux_btn = Theme.MonoButton:new{ text = "更多", callback = function() right_hits = right_hits + 1 end }
        local hdr_b = Theme.MonoHeader:new{
            title = "设置",
            left_button = back_btn,
            right_buttons = { aux_btn },
            width = 600,
        }
        hdr_b:paintTo(bb, 0, 0)
        assert.is_true(dispatchKoGesture(hdr_b, "TapSelect", centerOf(back_btn.dimen)))
        assert.is_true(dispatchKoGesture(hdr_b, "TapSelect", centerOf(aux_btn.dimen)))
        assert.are.equal(1, back_hits)
        assert.are.equal(1, right_hits)
        assert.are.same({ { back_btn, aux_btn } }, hdr_b:getFocusLayout())
    end)

    it("dispatches (nil, ev) gestures on StaticGrid, EinkPagerBar, MonoStepper, MonoToggleRow, MonoDialog, and MonoBottomSheet", function()
        local sched = makeFakeScheduler(0)
        local bb = makeMockBlitbuffer(600, 800)

        -- 1. StaticGrid tap & hold at non-zero screen offset
        local tapped_id, held_id = nil, nil
        local layout = Widgets.computeGridLayout(Theme.getScreenMetrics({ w = 600, h = 800, dpi = 167 }), "standard", {
            content_w = 600,
            content_h = 620,
        })
        local grid = Widgets.StaticGrid:new{
            items = {
                { id = "s-1", type = "series", title = "一", books_count = 3 },
                { id = "s-2", type = "series", title = "二", books_count = 5 },
            },
            layout = layout,
            ui_manager = sched.ui,
            clock = sched.clock,
            on_select = function(item) tapped_id = item.id end,
            on_hold = function(item) held_id = item.id end,
        }
        grid:paintTo(bb, 0, 70)
        assert.is_true(dispatchKoGesture(grid, "TapSelect", centerOf(grid.cards[2].dimen)))
        assert.are.equal("s-2", tapped_id)
        assert.is_true(dispatchKoGesture(grid, "HoldSelect", centerOf(grid.cards[1].dimen)))
        assert.are.equal("s-1", held_id)

        -- 2. EinkPagerBar prev / page / next via (nil, ev)
        local pager_events = {}
        local pager = Widgets.EinkPagerBar:new{
            page = 2,
            total_pages = 5,
            width = 600,
            on_prev = function(p) pager_events[#pager_events + 1] = "prev:" .. p end,
            on_next = function(p) pager_events[#pager_events + 1] = "next:" .. p end,
            on_jump = function(p, tp) pager_events[#pager_events + 1] = "jump:" .. p .. "/" .. tp end,
        }
        pager:paintTo(bb, 0, 700)
        assert.is_true(dispatchKoGesture(pager, "TapSelect", centerOf(pager.prev_button.dimen)))
        assert.is_true(dispatchKoGesture(pager, "TapSelect", centerOf(pager.page_button.dimen)))
        assert.is_true(dispatchKoGesture(pager, "TapSelect", centerOf(pager.next_button.dimen)))
        assert.are.same({ "prev:1", "jump:2/5", "next:3" }, pager_events)

        -- 3. MonoStepper inc / dec & MonoToggleRow aliases via (nil, ev)
        local step_val = 5
        local stepper = Theme.MonoStepper:new{
            title = "间隔",
            value = 5,
            min = 0,
            max = 10,
            step = 1,
            width = 500,
            on_change = function(v) step_val = v end,
        }
        stepper:paintTo(bb, 20, 120)
        assert.is_true(dispatchKoGesture(stepper, "TapSelect", centerOf(stepper.inc_button.dimen)))
        assert.are.equal(6, step_val)
        assert.is_true(dispatchKoGesture(stepper, "TapSelect", centerOf(stepper.dec_button.dimen)))
        assert.are.equal(5, step_val)

        local toggle_val = false
        local toggle = Theme.MonoToggleRow:new{
            label = "允许自签证书",
            checked = false,
            width = 500,
            on_toggle = function(v) toggle_val = v end,
        }
        assert.are.equal("允许自签证书", toggle.title)
        toggle:paintTo(bb, 20, 200)
        assert.is_true(dispatchKoGesture(toggle, "TapSelect", centerOf(toggle.dimen)))
        assert.is_true(toggle_val)

        -- 4. MonoDialog (confirm cancel button + JumpPageBody keypad + outside tap close)
        local confirm_cancelled = false
        local confirm_closed = false
        local confirm_dlg = ModalSheet.showConfirm({
            title = "测试确认",
            message = "请点击取消",
            ui_manager = sched.ui,
            screen = { w = 600, h = 800, dpi = 167 },
            on_cancel = function() confirm_cancelled = true end,
            on_close = function() confirm_closed = true end,
        })
        confirm_dlg:paintTo(bb, 0, 0)
        assert.is_true(dispatchKoGesture(confirm_dlg, "TapSelect", centerOf(confirm_dlg.cancel_button.dimen)))
        assert.is_true(confirm_cancelled)
        assert.is_true(confirm_closed)

        local outside_closed = false
        local outside_dlg = ModalSheet.showConfirm({
            title = "点外部关闭",
            message = "Aura ONE 无返回键",
            ui_manager = sched.ui,
            screen = { w = 600, h = 800, dpi = 167 },
            on_close = function() outside_closed = true end,
        })
        outside_dlg:paintTo(bb, 0, 0)
        assert.is_true(dispatchKoGesture(outside_dlg, "TapSelect", { x = 2, y = 2 }))
        assert.is_true(outside_closed)

        local jumped_val = nil
        local jump_dlg = ModalSheet.showJumpPageDialog({
            current_page = 1,
            total_pages = 30,
            ui_manager = sched.ui,
            screen = { w = 600, h = 800, dpi = 167 },
            on_jump = function(p) jumped_val = p end,
        })
        jump_dlg:paintTo(bb, 0, 0)
        local plus10_btn = jump_dlg.content_widget.rows[1][4]
        assert.is_true(dispatchKoGesture(jump_dlg, "TapSelect", centerOf(plus10_btn.dimen)))
        assert.are.equal("11", jump_dlg:getInputText())
        assert.is_true(dispatchKoGesture(jump_dlg, "TapSelect", centerOf(jump_dlg.confirm_button.dimen)))
        assert.are.equal(11, jumped_val)

        -- 5. MonoBottomSheet pinned header + stepper + close button via (nil, ev)
        local tab_hit = false
        local tab_chip = Theme.MonoChip:new{ text = "显示", callback = function() tab_hit = true end }
        local pinned_hdr = Theme.MonoHeader:new{ title = "设置", right_widgets = { tab_chip }, width = 572 }
        local sheet_step_val = 2
        local sheet_stp = Theme.MonoStepper:new{
            title = "全刷",
            value = 2,
            min = 1,
            max = 10,
            step = 1,
            width = 572,
            on_change = function(v) sheet_step_val = v end,
        }
        local sheet_closed = false
        local sheet = ModalSheet.MonoBottomSheet:new{
            title = "抽屉",
            pinned_blocks = { pinned_hdr },
            blocks = { sheet_stp },
            width = 600,
            max_height = 420,
            ui_manager = sched.ui,
            screen = { w = 600, h = 800, dpi = 167 },
            on_close = function() sheet_closed = true end,
        }
        sheet:paintTo(bb, 0, 0)
        assert.is_true(dispatchKoGesture(sheet, "TapSelect", centerOf(tab_chip.dimen)))
        assert.is_true(tab_hit)
        assert.is_true(dispatchKoGesture(sheet, "TapSelect", centerOf(sheet_stp.inc_button.dimen)))
        assert.are.equal(3, sheet_step_val)
        assert.is_true(dispatchKoGesture(sheet, "TapSelect", centerOf(sheet.close_button.dimen)))
        assert.is_true(sheet_closed)
    end)

    it("adds EinkPagerBar:getFocusLayout, dirties all on MonoDialog shrink, and routes StaticGrid default flush", function()
        -- 1. [A-P1-4] EinkPagerBar:getFocusLayout() returns non-empty 2D row
        local bar = Widgets.EinkPagerBar:new{ page = 1, total_pages = 3, width = 600 }
        local bar_focus = bar:getFocusLayout()
        assertZeroEmptyFocusRows(bar_focus)
        assert.are.equal(1, #bar_focus)
        assert.are.same(bar:getFocusRow(), bar_focus[1])

        -- 2. [A-P2-5] StaticGrid default on_flush calls ui:setDirty(show_parent or "all", "ui", rect)
        local sched = makeFakeScheduler(0)
        local parent_sentinel = { name = "parent_shell" }
        local layout = Widgets.computeGridLayout(Theme.getScreenMetrics({ w = 600, h = 800, dpi = 167 }), "standard", {
            content_w = 600,
            content_h = 620,
        })
        local grid_with_parent = Widgets.StaticGrid:new{
            items = { { id = "g1", title = "A" } },
            layout = layout,
            show_parent = parent_sentinel,
            ui_manager = sched.ui,
            clock = sched.clock,
        }
        grid_with_parent:setCoverBlitbuffer("g1", makeMockBlitbuffer(100, 140))
        sched.advance(0.20)
        assert.are.equal(1, #sched.ui.dirty)
        assert.are.equal(parent_sentinel, sched.ui.dirty[1].widget)
        assert.are.equal("ui", sched.ui.dirty[1].mode)

        local grid_no_parent = Widgets.StaticGrid:new{
            items = { { id = "g2", title = "B" } },
            layout = layout,
            ui_manager = sched.ui,
            clock = sched.clock,
        }
        grid_no_parent:setCoverBlitbuffer("g2", makeMockBlitbuffer(100, 140))
        sched.advance(0.20)
        assert.are.equal(2, #sched.ui.dirty)
        assert.are.equal("all", sched.ui.dirty[2].widget)
        assert.are.equal("ui", sched.ui.dirty[2].mode)

        -- 3. [A-P1-5] showChoiceDialog shrinking on shorter last page triggers ui:setDirty("all", "ui")
        local dlg_dirty = {}
        local fake_ui = {
            show = function() end,
            close = function() end,
            setDirty = function(_self, target, mode)
                dlg_dirty[#dlg_dirty + 1] = { target = target, mode = mode }
            end,
        }
        local choices = {}
        for i = 1, 7 do
            choices[i] = { label = "选项 " .. i, value = i }
        end
        local choice_dlg = ModalSheet.showChoiceDialog({
            title = "选择",
            choices = choices,
            max_height = 420,
            ui_manager = fake_ui,
            screen = { w = 600, h = 800, dpi = 167 },
        })
        assert.is_true(choice_dlg:getPageCount() >= 2)
        local p1_h = choice_dlg._box_size.h
        choice_dlg:setPage(choice_dlg:getPageCount())
        assert.is_true(choice_dlg._box_size.h < p1_h)
        assert.are.equal("all", dlg_dirty[#dlg_dirty].target)
        assert.are.equal("ui", dlg_dirty[#dlg_dirty].mode)
        choice_dlg:setPage(1)
        assert.are.equal(choice_dlg, dlg_dirty[#dlg_dirty].target)

        -- 4. [A-P1-5] showJumpPageDialog growing on validation error and shrinking when cleared triggers "all"
        local jump_dirty = {}
        local jump_ui = {
            show = function() end,
            close = function() end,
            setDirty = function(_self, target, mode)
                jump_dirty[#jump_dirty + 1] = { target = target, mode = mode }
            end,
        }
        local jump_dlg = ModalSheet.showJumpPageDialog({
            current_page = 1,
            total_pages = 20,
            ui_manager = jump_ui,
            screen = { w = 600, h = 800, dpi = 167 },
        })
        local base_h = jump_dlg._box_size.h
        jump_dlg:setInput("99")
        assert.is_false((jump_dlg:confirm()))
        assert.is_true(jump_dlg._box_size.h > base_h)
        assert.are.equal(jump_dlg, jump_dirty[#jump_dirty].target)
        jump_dlg:appendDigit("5")
        assert.are.equal(base_h, jump_dlg._box_size.h)
        assert.are.equal("all", jump_dirty[#jump_dirty].target)
        assert.are.equal("ui", jump_dirty[#jump_dirty].mode)
    end)
end)
