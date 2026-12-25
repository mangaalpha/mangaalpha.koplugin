--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Unit tests for remote_control.lua:
- Default-disabled zero side effects & pre-existing handler preservation
- GotoViewRel("0")/0 Hugo scan probe zero-turn contract
- Step clamping to REMOTE_MAX_REL_STEP (50) and on_before_turn single call
- block_passthrough modal swallow preventing background reader turns
- GotoView / GotoPage / FullRefresh / SetRotationMode validation & dedup
- HTTP Inspector pluginloader resolution, read-only probe, start/stop toggle,
  and strict non-mutation of G_reader_settings.httpinspector.autostart
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local RemoteControl = require("remote_control")

local function makeMockInspector(initial_running, port)
    local inst = {
        running = initial_running == true,
        port = port,
        start_calls = 0,
        stop_calls = 0,
        is_running_calls = 0,
    }
    function inst:isRunning()
        self.is_running_calls = self.is_running_calls + 1
        return self.running
    end
    function inst:start()
        self.start_calls = self.start_calls + 1
        self.running = true
    end
    function inst:stop()
        self.stop_calls = self.stop_calls + 1
        self.running = false
    end
    return inst
end

local function makeReadOnlySettings(httpinspector_tbl)
    local settings = {
        data = {
            httpinspector = httpinspector_tbl,
        },
        read_calls = 0,
    }
    function settings:readSetting(key)
        self.read_calls = self.read_calls + 1
        return self.data[key]
    end
    -- Poison pills: RemoteControl must NEVER persist or mutate G_reader_settings (especially autostart).
    function settings:saveSetting()
        error("FORBIDDEN: RemoteControl must never call G_reader_settings:saveSetting")
    end
    function settings:makeTrue()
        error("FORBIDDEN: RemoteControl must never call G_reader_settings:makeTrue")
    end
    function settings:makeFalse()
        error("FORBIDDEN: RemoteControl must never call G_reader_settings:makeFalse")
    end
    function settings:flush()
        error("FORBIDDEN: RemoteControl must never call G_reader_settings:flush")
    end
    return settings
end

describe("remote_control external remote bridge", function()
    local saved_reader_settings
    local saved_pluginloader_loaded
    local saved_pluginloader_preload
    local saved_ui_pluginloader_loaded
    local saved_ui_pluginloader_preload
    local saved_device_loaded
    local saved_uimanager_loaded

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        saved_pluginloader_loaded = package.loaded["pluginloader"]
        saved_pluginloader_preload = package.preload["pluginloader"]
        saved_ui_pluginloader_loaded = package.loaded["ui/pluginloader"]
        saved_ui_pluginloader_preload = package.preload["ui/pluginloader"]
        saved_device_loaded = package.loaded["device"]
        saved_uimanager_loaded = package.loaded["ui/uimanager"]

        _G.G_reader_settings = nil
        package.loaded["pluginloader"] = nil
        package.preload["pluginloader"] = nil
        package.loaded["ui/pluginloader"] = nil
        package.preload["ui/pluginloader"] = function()
            error("FORBIDDEN: must require 'pluginloader', never 'ui/pluginloader'")
        end
        package.loaded["device"] = nil
        package.loaded["ui/uimanager"] = nil
    end)

    after_each(function()
        _G.G_reader_settings = saved_reader_settings
        package.loaded["pluginloader"] = saved_pluginloader_loaded
        package.preload["pluginloader"] = saved_pluginloader_preload
        package.loaded["ui/pluginloader"] = saved_ui_pluginloader_loaded
        package.preload["ui/pluginloader"] = saved_ui_pluginloader_preload
        package.loaded["device"] = saved_device_loaded
        package.loaded["ui/uimanager"] = saved_uimanager_loaded
    end)

    it("locks REMOTE_MAX_REL_STEP = 50", function()
        assert.are.equal(50, RemoteControl.REMOTE_MAX_REL_STEP)
    end)

    it("ignores all 5 events when disabled by default and preserves pre-existing handlers", function()
        local calls = { next = 0, prev = 0, before = 0, view = 0, page = 0, refresh = 0, rot = 0, dirty = 0, screen_rot = 0 }
        local ui_mgr = {
            setDirty = function()
                calls.dirty = calls.dirty + 1
            end,
        }
        local screen = {
            getRotationMode = function()
                return 0
            end,
            setRotationMode = function()
                calls.screen_rot = calls.screen_rot + 1
            end,
        }
        local w = {}
        RemoteControl.bindView(w, {
            on_next = function() calls.next = calls.next + 1 end,
            on_prev = function() calls.prev = calls.prev + 1 end,
            on_before_turn = function() calls.before = calls.before + 1 end,
            on_goto_view = function() calls.view = calls.view + 1 end,
            on_goto_page = function() calls.page = calls.page + 1 end,
            on_full_refresh = function() calls.refresh = calls.refresh + 1 end,
            on_set_rotation = function() calls.rot = calls.rot + 1 end,
            ui_manager = ui_mgr,
            screen = screen,
        })

        assert.is_nil(w:onGotoViewRel("1"))
        assert.is_nil(w:onGotoViewRel(0))
        assert.is_nil(w:onGotoView("3"))
        assert.is_nil(w:onGotoPage("4"))
        assert.is_nil(w:onFullRefresh())
        assert.is_nil(w:onSetRotationMode("1"))
        assert.are.same({ next = 0, prev = 0, before = 0, view = 0, page = 0, refresh = 0, rot = 0, dirty = 0, screen_rot = 0 }, calls)

        -- Pre-existing widget handler is preserved when remote control is disabled
        local legacy_called = {}
        local legacy_w = {
            onGotoViewRel = function(_, diff)
                legacy_called[#legacy_called + 1] = diff
                return "legacy_ok"
            end,
        }
        RemoteControl.bindView(legacy_w, {
            is_enabled = false,
            on_next = function() error("must not run while disabled") end,
        })
        assert.are.equal("legacy_ok", legacy_w:onGotoViewRel(2))
        assert.are.same({ 2 }, legacy_called)
    end)

    it("handles GotoViewRel zero probes, string/numeric steps, on_before_turn, and 50-step clamp", function()
        local events = {}
        local next_cnt, prev_cnt, before_cnt = 0, 0, 0
        local enabled = true
        local w = {}
        RemoteControl.bindView(w, {
            is_enabled = function()
                return enabled
            end,
            on_before_turn = function()
                before_cnt = before_cnt + 1
                events[#events + 1] = "before"
            end,
            on_next = function()
                next_cnt = next_cnt + 1
                events[#events + 1] = "next"
            end,
            on_prev = function()
                prev_cnt = prev_cnt + 1
                events[#events + 1] = "prev"
            end,
        })

        -- Hugo /koreader/event/GotoViewRel/0 probe: strictly zero side effects, returns true
        assert.is_true(w:onGotoViewRel("0"))
        assert.is_true(w:onGotoViewRel(0))
        assert.is_true(w:onGotoViewRel(nil))
        assert.is_true(w:onGotoViewRel("not_a_number"))
        assert.are.equal(0, before_cnt)
        assert.are.equal(0, next_cnt)
        assert.are.equal(0, prev_cnt)

        -- String "1" and "-1" from HTTP Inspector
        assert.is_true(w:onGotoViewRel("1"))
        assert.are.same({ "before", "next" }, events)
        assert.is_true(w:onGotoViewRel("-1"))
        assert.are.same({ "before", "next", "before", "prev" }, events)

        -- Multi-step calls on_before_turn once then turns N times
        next_cnt, prev_cnt, before_cnt = 0, 0, 0
        assert.is_true(w:onGotoViewRel(3))
        assert.are.equal(1, before_cnt)
        assert.are.equal(3, next_cnt)

        -- Clamping positive and negative huge steps to REMOTE_MAX_REL_STEP (50)
        next_cnt, prev_cnt, before_cnt = 0, 0, 0
        assert.is_true(w:onGotoViewRel(999))
        assert.are.equal(1, before_cnt)
        assert.are.equal(50, next_cnt)
        assert.are.equal(0, prev_cnt)

        next_cnt, prev_cnt, before_cnt = 0, 0, 0
        assert.is_true(w:onGotoViewRel("-999"))
        assert.are.equal(1, before_cnt)
        assert.are.equal(0, next_cnt)
        assert.are.equal(50, prev_cnt)

        -- Dynamic disable takes effect immediately
        enabled = false
        assert.is_nil(w:onGotoViewRel("1"))
        assert.are.equal(50, prev_cnt)
    end)

    it("aborts multi-step GotoViewRel immediately when on_next or on_prev returns false", function()
        local next_calls, prev_calls = 0, 0
        local max_next_ok = 2
        local w = {}
        RemoteControl.bindView(w, {
            is_enabled = true,
            on_next = function()
                next_calls = next_calls + 1
                if next_calls >= max_next_ok then
                    return false
                end
                return true
            end,
            on_prev = function()
                prev_calls = prev_calls + 1
                return false
            end,
        })

        -- Stops on step 2 instead of running all 10 steps
        assert.is_true(w:onGotoViewRel(10))
        assert.are.equal(2, next_calls)

        -- Stops on step 1 when immediately unready/at boundary
        max_next_ok = 1
        next_calls = 0
        assert.is_true(w:onGotoViewRel(5))
        assert.are.equal(1, next_calls)

        -- Reverse multi-step also breaks immediately on false
        assert.is_true(w:onGotoViewRel(-10))
        assert.are.equal(1, prev_calls)
    end)

    it("swallows navigation events on block_passthrough modals to prevent background reader turns", function()
        local reader_turns = 0
        local modal_turns = 0
        local reader = {}
        RemoteControl.bindView(reader, {
            is_enabled = true,
            on_next = function() reader_turns = reader_turns + 1 end,
            on_prev = function() reader_turns = reader_turns + 1 end,
            on_goto_view = function() reader_turns = reader_turns + 1 end,
            on_goto_page = function() reader_turns = reader_turns + 1 end,
        })

        local modal = {}
        RemoteControl.bindView(modal, {
            block_passthrough = true,
            on_next = function() modal_turns = modal_turns + 1 end,
            on_prev = function() modal_turns = modal_turns + 1 end,
        })

        -- Simulate KOReader UIManager top-to-bottom event dispatch
        local stack = { reader, modal }
        local function dispatch(handler_name, arg)
            for i = #stack, 1, -1 do
                local res = stack[i][handler_name](stack[i], arg)
                if res then
                    return true
                end
            end
            return false
        end

        assert.is_true(dispatch("onGotoViewRel", "1"))
        assert.is_true(dispatch("onGotoViewRel", "-1"))
        assert.is_true(dispatch("onGotoViewRel", "0"))
        assert.is_true(dispatch("onGotoView", "5"))
        assert.is_true(dispatch("onGotoPage", "12"))
        assert.are.equal(0, reader_turns)
        assert.are.equal(0, modal_turns)
    end)

    it("handles GotoView, GotoPage, FullRefresh ordering, and SetRotationMode validation", function()
        local goto_views = {}
        local goto_pages = {}
        local refresh_seq = {}
        local rot_callbacks = {}
        local screen_rot_calls = {}
        local cur_rot = 0

        local ui_mgr = {
            setDirty = function(_, target, mode)
                refresh_seq[#refresh_seq + 1] = { kind = "dirty", target = target, mode = mode }
            end,
        }
        local screen = {
            getRotationMode = function()
                return cur_rot
            end,
            setRotationMode = function(_, r)
                cur_rot = r
                screen_rot_calls[#screen_rot_calls + 1] = r
            end,
        }

        local w = {}
        RemoteControl.bindView(w, {
            is_enabled = true,
            on_goto_view = function(idx) goto_views[#goto_views + 1] = idx end,
            on_goto_page = function(page) goto_pages[#goto_pages + 1] = page end,
            on_full_refresh = function() refresh_seq[#refresh_seq + 1] = { kind = "cb" } end,
            on_set_rotation = function(r) rot_callbacks[#rot_callbacks + 1] = r end,
            ui_manager = ui_mgr,
            screen = screen,
        })

        -- GotoView & GotoPage
        assert.is_true(w:onGotoView("7"))
        assert.is_true(w:onGotoView(12))
        assert.is_true(w:onGotoView("bad"))
        assert.are.same({ 7, 12 }, goto_views)

        assert.is_true(w:onGotoPage("19"))
        assert.is_true(w:onGotoPage(3))
        assert.is_true(w:onGotoPage(nil))
        assert.are.same({ 19, 3 }, goto_pages)

        -- FullRefresh: callback runs before UIManager:setDirty(self, "full")
        assert.is_true(w:onFullRefresh())
        assert.are.equal(2, #refresh_seq)
        assert.are.equal("cb", refresh_seq[1].kind)
        assert.are.equal("dirty", refresh_seq[2].kind)
        assert.are.equal(w, refresh_seq[2].target)
        assert.are.equal("full", refresh_seq[2].mode)

        -- SetRotationMode valid codes (0..3) + skip duplicate Screen:setRotationMode
        assert.is_true(w:onSetRotationMode("1"))
        assert.are.same({ 1 }, screen_rot_calls)
        assert.are.same({ 1 }, rot_callbacks)

        -- Already at mode 1: Screen:setRotationMode skipped, callback still notified
        assert.is_true(w:onSetRotationMode(1))
        assert.are.same({ 1 }, screen_rot_calls)
        assert.are.same({ 1, 1 }, rot_callbacks)

        assert.is_true(w:onSetRotationMode("3"))
        assert.is_true(w:onSetRotationMode("0"))
        assert.is_true(w:onSetRotationMode("2"))
        assert.are.same({ 1, 3, 0, 2 }, screen_rot_calls)

        -- Reject invalid rotation codes strictly
        local before_screen = #screen_rot_calls
        local before_cb = #rot_callbacks
        for _, bad in ipairs({ -1, 4, 99, 1.5, "4", "-1", "landscape", "" }) do
            assert.is_true(w:onSetRotationMode(bad))
        end
        assert.is_true(w:onSetRotationMode(nil))
        assert.are.equal(before_screen, #screen_rot_calls)
        assert.are.equal(before_cb, #rot_callbacks)
    end)

    it("resolves httpinspector via pluginloader or ui fallback and keeps getInspectorStatus read-only", function()
        -- Pure offline: unavailable, default port 8080
        assert.is_nil(RemoteControl.getInspectorInstance())
        assert.are.same({ available = false, running = false, port = 8080 }, RemoteControl.getInspectorStatus())

        -- Resolve via require("pluginloader") (poison pill ensures ui/pluginloader is never required)
        local loader_inst = makeMockInspector(false)
        local requested_names = {}
        package.loaded["pluginloader"] = {
            getPluginInstance = function(_, name)
                requested_names[#requested_names + 1] = name
                if name == "httpinspector" then
                    return loader_inst
                end
                return nil
            end,
        }
        local http_cfg = { port = 8099, autostart = false }
        _G.G_reader_settings = makeReadOnlySettings(http_cfg)

        assert.are.equal(loader_inst, RemoteControl.getInspectorInstance())
        assert.are.same({ "httpinspector" }, requested_names)

        local st = RemoteControl.getInspectorStatus()
        assert.are.same({ available = true, running = false, port = 8099 }, st)
        assert.are.equal(0, loader_inst.start_calls)
        assert.are.equal(0, loader_inst.stop_calls)
        assert.is_false(http_cfg.autostart)

        -- Fallback to ui.httpinspector when pluginloader returns nil
        package.loaded["pluginloader"] = {
            getPluginInstance = function()
                return nil
            end,
        }
        local ui_inst = makeMockInspector(true)
        assert.are.equal(ui_inst, RemoteControl.getInspectorInstance({ httpinspector = ui_inst }))
        assert.are.same(
            { available = true, running = true, port = 8099 },
            RemoteControl.getInspectorStatus({ httpinspector = ui_inst })
        )
    end)

    it("toggles official httpinspector start/stop without ever touching G_reader_settings.httpinspector.autostart", function()
        local inst = makeMockInspector(false)
        local http_cfg = { port = 8080, autostart = false }
        _G.G_reader_settings = makeReadOnlySettings(http_cfg)
        package.loaded["pluginloader"] = {
            getPluginInstance = function(_, name)
                return name == "httpinspector" and inst or nil
            end,
        }

        -- Start from stopped
        local ok1, st1, err1 = RemoteControl.toggleInspectorServer()
        assert.is_true(ok1)
        assert.is_nil(err1)
        assert.are.same({ available = true, running = true, port = 8080 }, st1)
        assert.are.equal(1, inst.start_calls)
        assert.are.equal(0, inst.stop_calls)
        assert.is_false(http_cfg.autostart)

        -- Stop from running
        local ok2, st2, err2 = RemoteControl.toggleInspectorServer()
        assert.is_true(ok2)
        assert.is_nil(err2)
        assert.are.same({ available = true, running = false, port = 8080 }, st2)
        assert.are.equal(1, inst.start_calls)
        assert.are.equal(1, inst.stop_calls)
        assert.is_false(http_cfg.autostart)

        -- Unavailable inspector returns false cleanly
        package.loaded["pluginloader"] = nil
        local ok3, st3, err3 = RemoteControl.toggleInspectorServer()
        assert.is_false(ok3)
        assert.are.equal("unavailable", err3)
        assert.are.same({ available = false, running = false, port = 8080 }, st3)
        assert.is_false(http_cfg.autostart)
    end)

    it("formats concise Chinese status strings for all states", function()
        assert.are.equal(
            "未启用 KOReader HTTP Inspector 插件",
            RemoteControl.formatStatusText({ available = false, running = false, port = 8080 })
        )
        assert.are.equal(
            "未启用 KOReader HTTP Inspector 插件",
            RemoteControl.formatStatusText(nil)
        )
        assert.are.equal(
            "未启动（端口 8080）",
            RemoteControl.formatStatusText({ available = true, running = false, port = 8080 })
        )
        assert.are.equal(
            "运行中（端口 8080，仅限受信任局域网）",
            RemoteControl.formatStatusText({ available = true, running = true, port = 8080 })
        )
        assert.are.equal(
            "运行中（端口 9090，仅限受信任局域网）",
            RemoteControl.formatStatusText({ available = true, running = true, port = 9090 })
        )
    end)

    it("supports IterateRotation, SwapRotation, InvertRotation and blocks passthrough for all 8 events on modals (R4)", function()
        local cur_rot = 0
        local screen_rot_calls = {}
        local cb_rot_calls = {}
        local refresh_calls = 0
        local ui_dirty = 0

        local screen = {
            getRotationMode = function()
                return cur_rot
            end,
            setRotationMode = function(_, r)
                cur_rot = r
                screen_rot_calls[#screen_rot_calls + 1] = r
            end,
        }
        local ui_mgr = {
            setDirty = function()
                ui_dirty = ui_dirty + 1
            end,
        }

        local w = {}
        RemoteControl.bindView(w, {
            is_enabled = true,
            screen = screen,
            ui_manager = ui_mgr,
            on_full_refresh = function() refresh_calls = refresh_calls + 1 end,
            on_set_rotation = function(r) cb_rot_calls[#cb_rot_calls + 1] = r end,
        })

        -- onIterateRotation: 0 -> 1 -> 2 -> 3 -> 0
        assert.is_true(w:onIterateRotation())
        assert.is_true(w:onIterateRotation())
        assert.is_true(w:onIterateRotation())
        assert.is_true(w:onIterateRotation())
        assert.are.same({ 1, 2, 3, 0 }, screen_rot_calls)
        assert.are.same({ 1, 2, 3, 0 }, cb_rot_calls)

        -- onSwapRotation: 0 <-> 1, 2 <-> 3
        screen_rot_calls = {}
        cur_rot = 0
        assert.is_true(w:onSwapRotation())
        assert.are.equal(1, cur_rot)
        assert.is_true(w:onSwapRotation())
        assert.are.equal(0, cur_rot)
        cur_rot = 2
        assert.is_true(w:onSwapRotation())
        assert.are.equal(3, cur_rot)
        assert.is_true(w:onSwapRotation())
        assert.are.equal(2, cur_rot)
        assert.are.same({ 1, 0, 3, 2 }, screen_rot_calls)

        -- onInvertRotation: 0 <-> 2, 1 <-> 3
        screen_rot_calls = {}
        cur_rot = 0
        assert.is_true(w:onInvertRotation())
        assert.are.equal(2, cur_rot)
        assert.is_true(w:onInvertRotation())
        assert.are.equal(0, cur_rot)
        cur_rot = 1
        assert.is_true(w:onInvertRotation())
        assert.are.equal(3, cur_rot)
        assert.is_true(w:onInvertRotation())
        assert.are.equal(1, cur_rot)
        assert.are.same({ 2, 0, 3, 1 }, screen_rot_calls)

        -- Modal with block_passthrough=true MUST swallow FullRefresh, SetRotationMode, and all 3 relative rotations
        local modal = {}
        RemoteControl.bindView(modal, {
            block_passthrough = true,
            screen = screen,
            ui_manager = ui_mgr,
            on_full_refresh = function() error("modal must not fire full refresh when blocked") end,
            on_set_rotation = function() error("modal must not fire rotation when blocked") end,
        })

        local stack = { w, modal }
        local function dispatch(handler_name, arg)
            for i = #stack, 1, -1 do
                local res = stack[i][handler_name](stack[i], arg)
                if res then
                    return true
                end
            end
            return false
        end

        local rot_before = #screen_rot_calls
        local cb_before = #cb_rot_calls
        assert.is_true(dispatch("onFullRefresh"))
        assert.is_true(dispatch("onSetRotationMode", 2))
        assert.is_true(dispatch("onIterateRotation"))
        assert.is_true(dispatch("onSwapRotation"))
        assert.is_true(dispatch("onInvertRotation"))
        assert.are.equal(0, refresh_calls)
        assert.are.equal(0, ui_dirty)
        assert.are.equal(rot_before, #screen_rot_calls)
        assert.are.equal(cb_before, #cb_rot_calls)

        -- Disabled view ignores relative rotations & preserves pre-existing handlers
        local legacy_called = 0
        local legacy_ccw = nil
        local legacy = {
            onIterateRotation = function(_, ccw)
                legacy_called = legacy_called + 1
                legacy_ccw = ccw
                return "legacy_iter"
            end,
        }
        RemoteControl.bindView(legacy, { is_enabled = false, allow_rotation = false, screen = screen })
        assert.are.equal("legacy_iter", legacy:onIterateRotation(true))
        assert.are.equal(1, legacy_called)
        assert.is_true(legacy_ccw)
        assert.is_nil(legacy:onSwapRotation())
        assert.is_nil(legacy:onInvertRotation())
    end)

    it("supports onIterateRotation(ccw) counter-clockwise and allow_rotation guard (A-P1-2)", function()
        local cur_rot = 0
        local screen_rot_calls = {}
        local cb_rot_calls = {}
        local turns = 0

        local screen = {
            getRotationMode = function() return cur_rot end,
            setRotationMode = function(_, r)
                cur_rot = r
                screen_rot_calls[#screen_rot_calls + 1] = r
            end,
        }

        local w = {}
        RemoteControl.bindView(w, {
            is_enabled = true,
            screen = screen,
            on_set_rotation = function(r) cb_rot_calls[#cb_rot_calls + 1] = r end,
        })

        -- Counter-clockwise IterateRotation: true, 1, "1", "ccw", "CCW" -> 0 -> 3 -> 2 -> 1 -> 0 -> 3
        assert.is_true(w:onIterateRotation(true))
        assert.is_true(w:onIterateRotation(1))
        assert.is_true(w:onIterateRotation("1"))
        assert.is_true(w:onIterateRotation("ccw"))
        assert.is_true(w:onIterateRotation("CCW"))
        assert.are.same({ 3, 2, 1, 0, 3 }, screen_rot_calls)
        assert.are.same({ 3, 2, 1, 0, 3 }, cb_rot_calls)

        -- Non-CCW values remain clockwise: false, 0, "0", "cw", nil -> 3 -> 0 -> 1 -> 2 -> 3 -> 0
        screen_rot_calls = {}
        assert.is_true(w:onIterateRotation(false))
        assert.is_true(w:onIterateRotation(0))
        assert.is_true(w:onIterateRotation("0"))
        assert.is_true(w:onIterateRotation("cw"))
        assert.is_true(w:onIterateRotation(nil))
        assert.are.same({ 0, 1, 2, 3, 0 }, screen_rot_calls)

        -- Multi-page modal (e.g. MonoBottomSheet / ChoiceDialog) with allow_rotation=false
        -- allows page turns while intercepting all 4 rotation events (blocking passthrough to underlying view)
        local sheet = {}
        RemoteControl.bindView(sheet, {
            is_enabled = true,
            allow_rotation = false,
            screen = screen,
            on_next = function() turns = turns + 1 end,
            on_set_rotation = function() error("must not invoke on_set_rotation when allow_rotation=false") end,
        })

        local stack = { w, sheet }
        local function dispatch(ev, arg)
            for i = #stack, 1, -1 do
                if stack[i][ev](stack[i], arg) then
                    return true
                end
            end
            return false
        end

        local rot_before = #screen_rot_calls
        local cb_before = #cb_rot_calls
        assert.is_true(dispatch("onGotoViewRel", "1"))
        assert.are.equal(1, turns)
        assert.is_true(dispatch("onSetRotationMode", 2))
        assert.is_true(dispatch("onIterateRotation"))
        assert.is_true(dispatch("onIterateRotation", true))
        assert.is_true(dispatch("onSwapRotation"))
        assert.is_true(dispatch("onInvertRotation"))
        assert.are.equal(rot_before, #screen_rot_calls)
        assert.are.equal(cb_before, #cb_rot_calls)
        assert.are.equal(0, cur_rot)

        -- Callback form of allow_rotation dynamically gates rotation
        local allow = false
        local dyn = {}
        RemoteControl.bindView(dyn, {
            is_enabled = true,
            allow_rotation = function() return allow end,
            screen = screen,
            on_set_rotation = function(r) cb_rot_calls[#cb_rot_calls + 1] = r end,
        })
        assert.is_true(dyn:onSetRotationMode(1))
        assert.is_true(dyn:onIterateRotation(true))
        assert.is_true(dyn:onSwapRotation())
        assert.is_true(dyn:onInvertRotation())
        assert.are.equal(0, cur_rot)

        allow = true
        assert.is_true(dyn:onIterateRotation(true))
        assert.are.equal(3, cur_rot)
    end)
end)
