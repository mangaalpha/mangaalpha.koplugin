--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Comprehensive offline unit & integration tests for:
1. SettingsView 3-tab UI (Account network proxy, Display theme & server offload,
   Plugin local-only remote control & manual 8080 HTTP Inspector toggle, polarity
   palette, night mode repaint & remote sub-page navigation).
2. main.lua startup/bookshelf wiring (proxy config injection, saved theme_mode
   restoration, onNetworkConnected proxy probe invalidation, idempotent &
   re-entrancy-guarded checkAuthStatus -> pullFromCloud sync).
3. MangaReader night canvas, zero-copy invertRect media compensation across all
   5 render modes (single / split / strip / dual / quadrant_zoom), non-evicting
   onToggleNightMode/onSetNightMode, RemoteControl delegation, and ReaderChrome
   polarity + Tab 2 Color Filter offload status badge.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local lfs = require("lfs")
local Storage = require("storage")
local HttpWorker = require("http_worker")
local Theme = require("ui.theme")
local SettingsView = require("ui/settings_view")
local ReaderSettings = require("reader.reader_settings")
local StreamReader = require("reader.stream_reader")
local RenderSlots = require("reader.render_slots")
local ReaderChrome = require("reader.reader_chrome")
local QuadrantZoom = require("reader.quadrant_zoom")

local tmp_seq = 0

local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "ma_ui_v2") .. "_" .. tostring(tmp_seq)
    assert(lfs.mkdir(dir))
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

local function assertZeroEmptyFocusRows(layout)
    assert.is_table(layout)
    assert.is_true(#layout > 0, "focus layout must not be empty")
    for r = 1, #layout do
        local row = layout[r]
        assert.is_table(row, "focus row " .. tostring(r) .. " must be a table")
        assert.is_true(#row > 0, "focus row " .. tostring(r) .. " must not be empty")
    end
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
        self.rotation_mode = mode
        self.rotation_calls[#self.rotation_calls + 1] = mode
        if mode == 1 or mode == 3 then
            self.w, self.h = math.max(self.w, self.h), math.min(self.w, self.h)
        else
            self.w, self.h = math.min(self.w, self.h), math.max(self.w, self.h)
        end
    end
    return scr
end

local function makeMockDevice(is_color)
    local dev = {
        model = is_color and "Kobo_libra_colour" or "Kobo_libra_2",
        color_calls = 0,
    }
    function dev:hasColorScreen()
        self.color_calls = self.color_calls + 1
        return is_color == true
    end
    function dev:isKobo() return false end
    function dev:isKindle() return false end
    function dev:isPocketBook() return false end
    function dev:isAndroid() return false end
    function dev:isSDL() return false end
    return dev
end

local function makeFakeUIManager()
    local ui = {
        shown = {},
        closed = {},
        dirty_calls = {},
        next_ticks = {},
        timers = {},
        broadcasts = {},
    }
    function ui:show(w) self.shown[#self.shown + 1] = w end
    function ui:close(w) self.closed[#self.closed + 1] = w end
    function ui:setDirty(target, mode)
        self.dirty_calls[#self.dirty_calls + 1] = { target = target, mode = mode }
    end
    function ui:nextTick(fn)
        self.next_ticks[#self.next_ticks + 1] = fn
    end
    function ui:flushNextTicks()
        local list = self.next_ticks
        self.next_ticks = {}
        for i = 1, #list do list[i]() end
    end
    function ui:scheduleIn(delay, fn)
        self.timers[#self.timers + 1] = { delay = delay, fn = fn, active = true }
    end
    function ui:unschedule(fn)
        for i = 1, #self.timers do
            if self.timers[i].fn == fn then self.timers[i].active = false end
        end
    end
    function ui:broadcastEvent(ev)
        self.broadcasts[#self.broadcasts + 1] = ev
    end
    return ui
end

local function makeTrackedBB(w, h, tag)
    local bb = {
        w = w or 1072,
        h = h or 1448,
        tag = tag or "screen",
        ops = {},
        rects = {},
        texts = {},
        blits = {},
        inverted_rects = {},
        freed = false,
        free_count = 0,
    }
    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:getBpp() return 8 end
    function bb:free()
        self.freed = true
        self.free_count = self.free_count + 1
    end
    function bb:copy()
        error("FORBIDDEN: media compensation must never allocate via bb:copy()")
    end
    function bb:invert()
        error("FORBIDDEN: media compensation must never call bb:invert()")
    end
    function bb:paintRect(x, y, rw, rh, color)
        local rec = { op = "rect", x = x, y = y, w = rw, h = rh, color = color }
        self.rects[#self.rects + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        local rec = { op = "text", x = x, y = y, w = rw, h = rh, text = text, pt = pt, opts = opts }
        self.texts[#self.texts + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:blitFrom(src, dx, dy, sx, sy, rw, rh)
        local rec = { op = "blit", src = src, x = dx, y = dy, sx = sx, sy = sy, w = rw, h = rh }
        self.blits[#self.blits + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:invertRect(x, y, rw, rh)
        local rec = { op = "invert", x = x, y = y, w = rw, h = rh }
        self.inverted_rects[#self.inverted_rects + 1] = rec
        self.ops[#self.ops + 1] = rec
    end
    function bb:viewport(x, y, rw, rh)
        local vp = makeTrackedBB(rw, rh, "vp")
        vp.is_viewport = true
        vp.parent_bb = self
        vp.vp_x, vp.vp_y = x, y
        return vp
    end
    return bb
end

local function makeReadOnlyInspectorSettings(port, autostart)
    local http_cfg = { port = port or 8080, autostart = autostart == true }
    local settings = { data = { httpinspector = http_cfg } }
    function settings:readSetting(k) return self.data[k] end
    function settings:saveSetting() error("FORBIDDEN: must never mutate G_reader_settings") end
    function settings:makeTrue() error("FORBIDDEN: must never call makeTrue on G_reader_settings") end
    function settings:makeFalse() error("FORBIDDEN: must never call makeFalse on G_reader_settings") end
    function settings:flush() error("FORBIDDEN: must never flush G_reader_settings") end
    return settings, http_cfg
end

-- ============================================================================
-- 1. SettingsView 3-Tab UI, Polarity Palette, Night Mode & RemoteControl
-- ============================================================================

describe("SettingsView 3-tab enhancements (proxy, theme, server offload, remote control)", function()
    local tmp_dir
    local storage_opts
    local saved_reader_settings
    local saved_pluginloader

    before_each(function()
        tmp_dir = makeTempDir("settings_ui")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "demo-key-alpha",
            insecure_tls = false,
        }, storage_opts))
        saved_reader_settings = _G.G_reader_settings
        saved_pluginloader = package.loaded["pluginloader"]
        _G.G_reader_settings = nil
        package.loaded["pluginloader"] = nil
        Theme.setThemeMode("follow_host")
    end)

    after_each(function()
        HttpWorker.closeAll()
        Theme.setThemeMode("follow_host")
        _G.G_reader_settings = saved_reader_settings
        package.loaded["pluginloader"] = saved_pluginloader
        removeTree(tmp_dir)
    end)

    it("manages Account network proxy 3-state mode, preserves URL on off, masks secrets, and probes health", function()
        local applied_auths = {}
        local probe_invalidations = 0
        local test_calls = {}
        local mock_pool = {
            invalidateProxyProbe = function() probe_invalidations = probe_invalidations + 1 end,
        }
        local mock_api = {
            server_url = "https://manga.example.com:8443",
            pool = mock_pool,
            applyAuthConfig = function(_self, auth) applied_auths[#applied_auths + 1] = auth end,
            testProxyConnection = function(_self, url, opts, cb)
                test_calls[#test_calls + 1] = { url = url, opts = opts }
                cb({
                    ok = true,
                    status = 200,
                    service = "mangaalpha",
                    elapsed_ms = 42,
                    via_proxy = true,
                })
            end,
        }
        local ui = makeFakeUIManager()
        local view = SettingsView:new{
            device_id = "kobo-proxy-1",
            storage_opts = storage_opts,
            api_client = mock_api,
            ui_manager = ui,
            screen = makeMockScreen(1072, 1448, 300),
        }

        assert.are.same({ "account", "display", "plugin" }, SettingsView.PAGES)
        assert.are.equal("account", view.current_page)
        assert.are.equal(3, #view._proxy_mode_chips)
        assert.is_true(view._proxy_mode_chips[1].selected) -- default "off"

        -- Reject invalid proxy URL via ProxyTunnel.parseConfig without persisting
        local ok_bad, err_bad = view:saveProxyConfig({ proxy_url = "ftp://bad.example.com:21" })
        assert.is_false(ok_bad)
        assert.is_string(err_bad)
        assert.are.equal("", Storage.loadConfig(storage_opts).auth.proxy_url)

        -- Save valid socks5h proxy + credentials and verify atomic persistence + ApiClient/Pool sync
        local ok_save, err_save = view:saveProxyConfig({
            proxy_url = "socks5h://proxy-node.example.com:1080",
            proxy_username = "proxy_alice",
            proxy_password = "super_proxy_password_99",
        })
        assert.is_true(ok_save)
        assert.is_nil(err_save)
        assert.is_true(#applied_auths >= 1)
        assert.is_true(probe_invalidations >= 1)

        -- Masked endpoint shown in UI; host, username, and password MUST NEVER appear in UI texts!
        local rendered = table.concat(view.rendered_texts, "\n")
        assert.is_truthy(rendered:find("socks5h://***:1080", 1, true))
        assert.is_truthy(rendered:find("密码：已设置", 1, true))
        assert.is_nil(rendered:find("proxy-node.example.com", 1, true))
        assert.is_nil(rendered:find("proxy_alice", 1, true))
        assert.is_nil(rendered:find("super_proxy_password_99", 1, true))

        -- Switch proxy mode off -> auto -> always -> off: proxy_url MUST remain preserved!
        assert.is_true((view:setProxyMode("auto")))
        assert.are.equal("auto", Storage.loadConfig(storage_opts).auth.proxy_mode)
        assert.is_true((view:setProxyMode("always")))
        assert.are.equal("always", Storage.loadConfig(storage_opts).auth.proxy_mode)
        assert.is_true((view:setProxyMode("off")))
        local after_off = Storage.loadConfig(storage_opts).auth
        assert.are.equal("off", after_off.proxy_mode)
        assert.are.equal("socks5h://proxy-node.example.com:1080", after_off.proxy_url)
        assert.are.equal("proxy_alice", after_off.proxy_username)
        assert.are.equal("super_proxy_password_99", after_off.proxy_password)

        -- Interactive dialog edits proxy URL cleanly
        local choice_dlg = view:openProxyConfigDialog({ auto_show = false })
        assert.is_table(choice_dlg)
        local choices_on_page = choice_dlg:getCurrentPageChoices()
        assert.is_true(#choices_on_page >= 1)
        choices_on_page[1]:onTap()
        local input_dlg = view._active_dialog
        assert.is_table(input_dlg)
        input_dlg:submit("http://proxy2.example.com:8088")
        assert.are.equal("http://proxy2.example.com:8088", Storage.loadConfig(storage_opts).auth.proxy_url)

        -- Test connection / proxy probe reports route, service=mangaalpha verification, and elapsed ms
        local probe_ok, probe_summary = nil, nil
        view:testProxyConnection({ auto_show = false }, function(ok, _res, summary)
            probe_ok = ok
            probe_summary = summary
        end)
        assert.is_true(probe_ok)
        assert.are.equal(1, #test_calls)
        assert.are.equal("https://manga.example.com:8443", test_calls[1].url)
        assert.is_truthy(probe_summary:find("代理", 1, true))
        assert.is_truthy(probe_summary:find("mangaalpha", 1, true))
        assert.is_truthy(probe_summary:find("42 ms", 1, true))
        assertZeroEmptyFocusRows(view:getFocusLayout())

        view:onCloseWidget()
    end)

    it("controls Display theme polarity with instant Theme.setThemeMode, full repaint, and night-mode events", function()
        local screen = makeMockScreen(1072, 1448, 300, false)
        local ui = makeFakeUIManager()
        local theme_events = {}
        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            device_id = "kobo-theme-1",
            screen = screen,
            ui_manager = ui,
        })

        local view = SettingsView:new{
            device_id = "kobo-theme-1",
            storage_opts = storage_opts,
            reader_settings = rs,
            screen = screen,
            ui_manager = ui,
            on_theme_changed = function(mode) theme_events[#theme_events + 1] = mode end,
        }
        view:setPage("display")
        assert.are.equal(3, #view._theme_mode_chips)
        assert.is_true(view._theme_mode_chips[1].selected) -- default follow_host

        -- Switch to dark mode: updates Theme immediately, writes device_prefs & cfg.display, marks full dirty
        assert.is_true((view:setThemeMode("dark")))
        assert.are.equal("dark", Theme.getThemeMode())
        assert.are.same({ "dark" }, theme_events)
        local saved = Storage.loadConfig(storage_opts)
        assert.are.equal("dark", saved.devices["kobo-theme-1"].device_prefs.theme_mode)
        assert.are.equal("dark", saved.display.theme_mode)
        assert.are.equal("dark", rs:getEffective().theme_mode)
        assert.are.equal("full", ui.dirty_calls[#ui.dirty_calls].mode)

        -- Offline fallback paint uses polarity surface/ink (dark UI with host_night=false -> BLACK bg)
        local bb = makeTrackedBB(1072, 1448)
        view[1] = nil
        view:paintTo(bb, 0, 0)
        assert.are.equal(Theme.BLACK, bb.rects[1].color)

        -- Host toggles night mode on -> anti-double-invert flips logical surface back to WHITE
        screen.night_mode = true
        local dirty_before = #ui.dirty_calls
        assert.is_nil(view:onToggleNightMode())
        assert.are.equal(dirty_before, #ui.dirty_calls) -- deferred to nextTick
        ui:flushNextTicks()
        assert.are.equal("full", ui.dirty_calls[#ui.dirty_calls].mode)
        assert.is_nil(view:onSetNightMode())
        ui:flushNextTicks()

        local bb2 = makeTrackedBB(1072, 1448)
        view[1] = nil
        view:paintTo(bb2, 0, 0)
        assert.are.equal(Theme.WHITE, bb2.rects[1].color)

        rs:close()
        view:onCloseWidget()
    end)

    it("surfaces Display server offload capability status, disables on legacy server, and gates color anti_rainbow", function()
        local ui = makeFakeUIManager()
        local bw_dev = makeMockDevice(false)
        local color_dev = makeMockDevice(true)

        -- Case A: Legacy server (offload disabled) -> explicit fallback text & disabled chips
        local legacy_api = { server_capabilities = {} }
        local v_legacy = SettingsView:new{
            device_id = "kobo-bw",
            storage_opts = storage_opts,
            api_client = legacy_api,
            device = bw_dev,
            ui_manager = ui,
            screen = makeMockScreen(1072, 1448, 300),
        }
        v_legacy:setPage("display")
        local legacy_txt = table.concat(v_legacy.rendered_texts, "\n")
        assert.is_truthy(legacy_txt:find("旧版服务端 / 未开启（本机渲染）", 1, true))
        assert.are.equal(5, #v_legacy._offload_mode_chips)
        for i = 1, 5 do
            assert.is_false(v_legacy._offload_mode_chips[i].enabled)
        end
        assert.is_nil(v_legacy._offload_anti_rainbow_toggle)
        assertZeroEmptyFocusRows(v_legacy:getFocusLayout())
        v_legacy:onCloseWidget()

        -- Case B: Capable server on B&W device -> auto resolves to crisp_bw, mode change bumps render_profile_gen
        local capable_api = {
            server_capabilities = {
                koreader_settings = true,
                eink_offload_v1 = {
                    enabled = true,
                    version = 1,
                    presets = { "balanced", "crisp_bw", "fast", "custom" },
                },
            },
        }
        local rs_bw = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = capable_api,
            device_id = "kobo-bw",
            device = bw_dev,
            ui_manager = ui,
        })
        local gen_before = rs_bw:getRenderProfileGen()
        local v_bw = SettingsView:new{
            device_id = "kobo-bw",
            storage_opts = storage_opts,
            api_client = capable_api,
            reader_settings = rs_bw,
            device = bw_dev,
            ui_manager = ui,
            screen = makeMockScreen(1072, 1448, 300),
        }
        v_bw:setPage("display")
        local bw_txt = table.concat(v_bw.rendered_texts, "\n")
        assert.is_truthy(bw_txt:find("服务端支持 · 当前生效：自动（锐利黑白）", 1, true))
        assert.is_true(v_bw._offload_mode_chips[1].enabled)
        assert.is_nil(v_bw._offload_anti_rainbow_toggle)

        assert.is_true((v_bw:setServerOffload("fast")))
        assert.is_true(rs_bw:getRenderProfileGen() > gen_before)
        assert.are.equal("fast", Storage.loadConfig(storage_opts).devices["kobo-bw"].device_prefs.server_offload.mode)
        assert.is_truthy(v_bw:formatOffloadStatusText():find("极速", 1, true))
        rs_bw:close()
        v_bw:onCloseWidget()

        -- Case C: Capable server on color e-ink -> auto resolves to balanced + anti_rainbow toggle visible
        local rs_color = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = capable_api,
            device_id = "kobo-color",
            device = color_dev,
            ui_manager = ui,
        })
        local gen_c0 = rs_color:getRenderProfileGen()
        local v_color = SettingsView:new{
            device_id = "kobo-color",
            storage_opts = storage_opts,
            api_client = capable_api,
            reader_settings = rs_color,
            device = color_dev,
            ui_manager = ui,
            screen = makeMockScreen(1264, 1680, 300),
        }
        v_color:setPage("display")
        local color_txt = table.concat(v_color.rendered_texts, "\n")
        assert.is_truthy(color_txt:find("服务端支持 · 当前生效：自动（平衡）", 1, true))
        assert.is_not_nil(v_color._offload_anti_rainbow_toggle)
        assert.is_false(v_color._offload_anti_rainbow_toggle.checked)

        assert.is_true((v_color:setOffloadAntiRainbow(true)))
        assert.is_true(rs_color:getRenderProfileGen() > gen_c0)
        assert.is_true(Storage.loadConfig(storage_opts).devices["kobo-color"].device_prefs.server_offload.anti_rainbow)
        assertZeroEmptyFocusRows(v_color:getFocusLayout())
        rs_color:close()
        v_color:onCloseWidget()
    end)

    it("enforces Q1A Plugin remote control default OFF, local-only storage, manual 8080 toggle, and sub-page remote", function()
        local ro_settings, http_cfg = makeReadOnlyInspectorSettings(8080, false)
        _G.G_reader_settings = ro_settings

        local inspector = {
            running = false,
            start_calls = 0,
            stop_calls = 0,
            isRunning = function(s) return s.running end,
            start = function(s) s.start_calls = s.start_calls + 1; s.running = true end,
            stop = function(s) s.stop_calls = s.stop_calls + 1; s.running = false end,
        }
        package.loaded["pluginloader"] = {
            getPluginInstance = function(_self, name) return name == "httpinspector" and inspector or nil end,
        }

        local view = SettingsView:new{
            device_id = "kobo-rc-1",
            storage_opts = storage_opts,
            screen = makeMockScreen(600, 380, 212),
            ui_manager = makeFakeUIManager(),
        }
        view:setPage("plugin")

        -- Default OFF; opening Settings MUST NOT start 8080 or mutate autostart!
        assert.is_false(view:isRemoteControlEnabled())
        assert.is_false(view._remote_control_toggle.checked)
        assert.are.equal(0, inspector.start_calls)
        assert.is_false(http_cfg.autostart)
        assert.are.equal("启动 8080 远程服务", view._inspector_toggle_button.text)
        assert.is_true(view._inspector_toggle_button.enabled)
        assert.is_nil(view:onGotoViewRel("1")) -- ignored while disabled

        -- Enable remote control -> stored ONLY in local cfg.plugin.remote_control_enabled
        assert.is_true((view:setRemoteControlEnabled(true)))
        local cfg = Storage.loadConfig(storage_opts)
        assert.is_true(cfg.plugin.remote_control_enabled)
        assert.is_nil(cfg.global.remote_control_enabled)
        assert.is_nil(cfg.devices["kobo-rc-1"])

        -- Remote control now flips settings sub-pages & ignores GotoViewRel(0)
        assert.is_true(#view._sub_pages >= 2)
        assert.are.equal(1, view._sub_page)
        assert.is_true(view:onGotoViewRel("0"))
        assert.are.equal(1, view._sub_page)
        assert.is_true(view:onGotoViewRel("1"))
        assert.are.equal(2, view._sub_page)
        assert.is_true(view:onGotoViewRel("-1"))
        assert.are.equal(1, view._sub_page)

        -- Explicit manual toggle starts & stops 8080 without ever touching G_reader_settings.httpinspector.autostart
        local ok1, st1 = view:toggleInspectorServer()
        assert.is_true(ok1)
        assert.is_true(st1.running)
        assert.are.equal(1, inspector.start_calls)
        assert.are.equal("停止 8080 远程服务", view._inspector_toggle_button.text)
        assert.is_false(http_cfg.autostart)

        local ok2, st2 = view:toggleInspectorServer()
        assert.is_true(ok2)
        assert.is_false(st2.running)
        assert.are.equal(1, inspector.stop_calls)
        assert.are.equal("启动 8080 远程服务", view._inspector_toggle_button.text)
        assert.is_false(http_cfg.autostart)

        view:onCloseWidget()
    end)
end)

-- ============================================================================
-- 2. main.lua Proxy Injection, Theme Restore, Reconnect Probe & Cloud Sync
-- ============================================================================

describe("main.lua v2 wiring (proxy, theme_mode, onNetworkConnected, checkAuthStatus -> pullFromCloud)", function()
    local tmp_dir
    local storage_opts
    local saved_loaded = {}
    local saved_preload = {}
    local mocked_names = {
        "main", "dispatcher", "document/documentregistry", "ui/widget/infomessage",
        "ui/network/manager", "ui/uimanager", "ui/widget/container/widgetcontainer",
        "launcher", "usb_auth", "reader/native_epub_bridge", "device",
    }

    local function saveAndClearMocks()
        for i = 1, #mocked_names do
            local name = mocked_names[i]
            saved_loaded[name] = package.loaded[name]
            saved_preload[name] = package.preload[name]
            package.loaded[name] = nil
            package.preload[name] = nil
        end
    end

    local function restoreMocks()
        for i = 1, #mocked_names do
            local name = mocked_names[i]
            package.loaded[name] = saved_loaded[name]
            package.preload[name] = saved_preload[name]
        end
    end

    local function installMainEnv(network_connected, screen)
        local WidgetBase = {}
        WidgetBase.__index = WidgetBase
        function WidgetBase:extend(sub)
            sub = sub or {}
            sub.__index = sub
            return setmetatable(sub, { __index = self })
        end
        function WidgetBase:new(o)
            o = setmetatable(o or {}, self)
            if type(o.init) == "function" then o:init() end
            return o
        end

        package.preload["dispatcher"] = function() return { registerAction = function() end } end
        package.preload["document/documentregistry"] = function() return { addProvider = function() end } end
        package.preload["ui/widget/infomessage"] = function() return { new = function(_s, o) return o end } end
        package.preload["ui/network/manager"] = function()
            return { isConnected = function() return network_connected == true end }
        end
        package.preload["ui/uimanager"] = function()
            return { show = function() end, nextTick = function(_s, fn) fn() end }
        end
        package.preload["ui/widget/container/widgetcontainer"] = function() return WidgetBase end
        package.preload["launcher"] = function()
            return {
                consumeReturnToBookshelf = function() return nil end,
                consumeDirectLaunch = function() return nil end,
                isDirectLaunch = function() return false end,
            }
        end
        package.preload["usb_auth"] = function()
            return { scanAndImport = function() return { imported = false } end }
        end
        package.preload["reader/native_epub_bridge"] = function() return {} end
        package.preload["device"] = function()
            return { model = "Kobo_libra_2", screen = screen or makeMockScreen(1072, 1448, 300, false) }
        end
    end

    before_each(function()
        saveAndClearMocks()
        tmp_dir = makeTempDir("main_v2")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        Theme.setThemeMode("follow_host")
    end)

    after_each(function()
        HttpWorker.closeAll()
        Theme.setThemeMode("follow_host")
        restoreMocks()
        removeTree(tmp_dir)
    end)

    it("injects saved proxy config into ApiClient, applies saved theme_mode, and invalidates proxy probe on reconnect", function()
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "demo-key-main",
            proxy_mode = "auto",
            proxy_url = "socks5h://proxy.example.com:1080",
            proxy_username = "u1",
            proxy_password = "p1",
        }, storage_opts))
        local cfg = Storage.loadConfig(storage_opts)
        local node = Storage.ensureDeviceNode(cfg, "kobo-main-1", {})
        node.device_prefs.theme_mode = "dark"
        cfg.display.theme_mode = "dark"
        assert(Storage.saveConfig(cfg, storage_opts))

        local scr = makeMockScreen(1072, 1448, 300, false)
        installMainEnv(false, scr)
        local MangaAlpha = require("main")
        local opened_client = nil
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            device_id = "kobo-main-1",
            storage = Storage,
            storage_opts = storage_opts,
            screen = scr,
            shell_factory = function(opts)
                opened_client = opts.api_client
                return { _kind = "MockShell", _closed = false }
            end,
        }

        -- init() restored saved theme_mode immediately
        assert.are.equal("dark", Theme.getThemeMode())

        plugin:openBookshelf()
        assert.is_table(opened_client)
        assert.is_table(opened_client.proxy_config)
        assert.are.equal("auto", opened_client.proxy_config.mode)
        assert.are.equal("socks5h://proxy.example.com:1080", opened_client.proxy_config.url)
        assert.are.equal("auto", opened_client.pool:getProxyState().mode)

        -- Spy on pool:invalidateProxyProbe and fire onNetworkConnected()
        local invalidated = 0
        local orig_inv = opened_client.pool.invalidateProxyProbe
        opened_client.pool.invalidateProxyProbe = function(self_p)
            invalidated = invalidated + 1
            return orig_inv(self_p)
        end
        plugin:onNetworkConnected()
        assert.is_true(invalidated >= 1)

        plugin:onCloseWidget()
    end)

    it("triggers idempotent & re-entrancy-guarded pullFromCloud after checkAuthStatus confirms koreader_settings", function()
        installMainEnv(true, makeMockScreen(1072, 1448, 300, false))
        local MangaAlpha = require("main")

        -- Case 1: Capable server -> pullFromCloud runs once; concurrent and repeat calls are guarded
        local status_cbs = {}
        local pull_cbs = {}
        local auth_status_calls = 0
        local pull_calls = 0
        local mock_api = {
            server_url = "https://manga.example.com:8443",
            api_key = "demo-key-sync",
            checkAuthStatus = function(_self, cb)
                auth_status_calls = auth_status_calls + 1
                status_cbs[#status_cbs + 1] = cb
            end,
        }
        local mock_rs = {
            pullFromCloud = function(_self, cb)
                pull_calls = pull_calls + 1
                pull_cbs[#pull_cbs + 1] = cb
            end,
        }

        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            device_id = "kobo-sync-1",
            storage = Storage,
            storage_opts = storage_opts,
            api_client = mock_api,
            cloud_reader_settings = mock_rs,
        }

        local ok1 = plugin:syncAuthCapabilitiesAndSettings()
        assert.is_true(ok1)
        assert.are.equal(1, auth_status_calls)

        -- Re-entrancy guard blocks overlapping call while checkAuthStatus is still in flight
        local ok_dup, reason_dup = plugin:syncAuthCapabilitiesAndSettings()
        assert.is_false(ok_dup)
        assert.are.equal("in_flight", reason_dup)
        assert.are.equal(1, auth_status_calls)

        -- Complete checkAuthStatus with koreader_settings = true -> triggers pullFromCloud
        status_cbs[1](true, {
            authenticated = true,
            capabilities = { koreader_settings = true },
            parsed_capabilities = { koreader_settings = true, offload_enabled = true },
        })
        assert.are.equal(1, pull_calls)

        -- Still guarded while pullFromCloud is in flight
        local ok_dup2, reason_dup2 = plugin:syncAuthCapabilitiesAndSettings()
        assert.is_false(ok_dup2)
        assert.are.equal("in_flight", reason_dup2)

        -- Finish pullFromCloud with cloud theme_mode="dark" -> applied and marked synced (idempotent!)
        pull_cbs[1](true, {
            devices = { ["kobo-sync-1"] = { device_prefs = { theme_mode = "dark" } } },
        })
        assert.are.equal("dark", Theme.getThemeMode())

        local ok_repeat, reason_repeat = plugin:syncAuthCapabilitiesAndSettings()
        assert.is_false(ok_repeat)
        assert.are.equal("already_synced", reason_repeat)
        assert.are.equal(1, auth_status_calls)
        assert.are.equal(1, pull_calls)

        -- Case 2: Legacy server (koreader_settings = false) -> NEVER calls pullFromCloud
        local legacy_pulls = 0
        local legacy_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            storage = Storage,
            storage_opts = storage_opts,
            api_client = {
                server_url = "https://legacy.example.com:8443",
                api_key = "demo-key-old",
                checkAuthStatus = function(_self, cb)
                    cb(true, {
                        authenticated = true,
                        capabilities = {},
                        parsed_capabilities = { koreader_settings = false, offload_enabled = false },
                    })
                end,
            },
            cloud_reader_settings = {
                pullFromCloud = function() legacy_pulls = legacy_pulls + 1 end,
            },
        }
        assert.is_true((legacy_plugin:syncAuthCapabilitiesAndSettings()))
        assert.are.equal(0, legacy_pulls)
    end)
end)

-- ============================================================================
-- 3. MangaReader Night Mode (All 5 Modes), RemoteControl & Chrome Offload Badge
-- ============================================================================

describe("MangaReader night canvas, 5-mode invertRect, RemoteControl & Chrome offload badge", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("reader_ui_v2")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        Theme.setThemeMode("follow_host")
    end)

    after_each(function()
        Theme.setThemeMode("follow_host")
        removeTree(tmp_dir)
    end)

    local function makeReaderFixture(opts)
        opts = opts or {}
        local ui = makeFakeUIManager()
        local screen = opts.screen or makeMockScreen(1000, 1400, 300, opts.host_night == true)
        local dev = opts.device or makeMockDevice(opts.is_color == true)
        local eff_overrides = opts.eff or {}
        local rs = {
            _gen = 1,
            getRenderProfileGen = function(s) return s._gen end,
            getEffective = function()
                local eff = {
                    reading_mode = "ltr",
                    show_page_number = opts.show_page_number == true,
                    invert_colors = opts.invert_colors == true,
                    server_offload = opts.server_offload or { mode = "auto", anti_rainbow = false },
                }
                for k, v in pairs(eff_overrides) do eff[k] = v end
                return eff, {}
            end,
        }
        local pages = opts.pages or {
            { number = 1, width = 800, height = 1200 },
            { number = 2, width = 800, height = 1200 },
            { number = 3, width = 800, height = 1200 },
        }
        local src = {
            api_client = opts.api_client,
            getManifest = function(_s, _bid, cb)
                cb(true, { book_id = "bk-1", total_pages = #pages, pages = pages })
            end,
            fetchSlotBytes = function(_s, _bid, item, _prof, cb)
                cb(true, "FAKEIMG_" .. tostring(item.page), { orig_w = 800, orig_h = 1200 })
            end,
            cancelPrefetch = function() end,
        }
        local pipe = {
            decodeAndTransform = function(_bytes, dec_opts)
                local dw = (dec_opts and dec_opts.max_w) and math.min(600, dec_opts.max_w) or 600
                local dh = (dec_opts and dec_opts.max_h) and math.min(900, dec_opts.max_h) or 900
                return makeTrackedBB(dw, dh, "decoded"), { orig_w = 800, orig_h = 1200, bytes = dw * dh }
            end,
        }
        local gov = {
            reset_calls = 0,
            cancelPendingSwipe = function() end,
            resetGhosting = function(s) s.reset_calls = s.reset_calls + 1 end,
            performTurnRefresh = function() return "partial" end,
        }
        local reader = StreamReader.new({
            book = { id = "bk-1", title = "Vol 1", seriesId = "ser-1", seriesTitle = "DemoSeries" },
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = QuadrantZoom.new({ screen = screen }),
            swipe_governor = gov,
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            api_client = opts.api_client,
            ui_manager = ui,
            screen = screen,
            device = dev,
        })
        return reader, ui, screen, gov
    end

    it("applies Theme.readerCanvasBg and zero-copy invertRect after blitFrom across all 5 render modes", function()
        local reader, ui, screen = makeReaderFixture({
            host_night = true,
            show_page_number = true,
        })
        Theme.setThemeMode("follow_host", screen)
        reader:open()

        local gen = reader:getRenderProfileGen()
        local function indexOfFirstOp(ops, op_name)
            for i = 1, #ops do
                if ops[i].op == op_name then return i end
            end
            return nil
        end

        -- 1. single mode: canvas bg + invertRect strictly after blitFrom & before page badge text
        local bb_single = makeTrackedBB(1000, 1400)
        reader:paintTo(bb_single, 0, 0)
        assert.are.equal(Theme.readerCanvasBg(screen, false), bb_single.rects[1].color)
        assert.are.equal(1, #bb_single.blits)
        assert.are.equal(1, #bb_single.inverted_rects)
        assert.are.equal(bb_single.blits[1].x, bb_single.inverted_rects[1].x)
        assert.are.equal(bb_single.blits[1].w, bb_single.inverted_rects[1].w)
        assert.is_true(indexOfFirstOp(bb_single.ops, "blit") < indexOfFirstOp(bb_single.ops, "invert"))
        assert.is_true(indexOfFirstOp(bb_single.ops, "invert") < indexOfFirstOp(bb_single.ops, "text"))

        -- 2. split mode
        local split_slot = {
            slot_index = 1, kind = "split", label = "1①", progress_page = 1, half_side = "left",
            items = { { page = 1, side = "left", width = 1600, height = 1000 } },
        }
        reader.slots = { split_slot }
        reader.current_slot_index = 1
        local split_bb = makeTrackedBB(500, 900, "split")
        reader:_putDecodedStash("bk-1", RenderSlots.slotItemCacheKey(split_slot, split_slot.items[1]), 1, gen, split_bb, {})
        local bb_split = makeTrackedBB(1000, 1400)
        reader:paintTo(bb_split, 0, 0)
        assert.are.equal(1, #bb_split.inverted_rects)
        assert.are.equal(500, bb_split.inverted_rects[1].w)

        -- 3. strip mode
        local strip_slot = {
            slot_index = 1, kind = "strip", label = "1(1/2)", progress_page = 1, strip_index = 1,
            items = { { page = 1, strip_index = 1, strip_total = 2, width = 800, height = 3000 } },
        }
        reader.slots = { strip_slot }
        local strip_bb = makeTrackedBB(640, 1100, "strip")
        reader:_putDecodedStash("bk-1", RenderSlots.slotItemCacheKey(strip_slot, strip_slot.items[1]), 1, gen, strip_bb, {})
        local bb_strip = makeTrackedBB(1000, 1400)
        reader:paintTo(bb_strip, 0, 0)
        assert.are.equal(1, #bb_strip.inverted_rects)
        assert.are.equal(640, bb_strip.inverted_rects[1].w)

        -- 4. dual mode: BOTH left_rect and right_rect compensated individually!
        local dual_slot = {
            slot_index = 1, kind = "dual", label = "1-2", progress_page = 2,
            items = {
                { page = 1, width = 420, height = 900 },
                { page = 2, width = 430, height = 900 },
            },
        }
        reader.slots = { dual_slot }
        reader:_putDecodedStash("bk-1", "p1:dual", 1, gen, makeTrackedBB(420, 900, "d1"), {})
        reader:_putDecodedStash("bk-1", "p2:dual", 2, gen, makeTrackedBB(430, 900, "d2"), {})
        local bb_dual = makeTrackedBB(1000, 1400)
        reader:paintTo(bb_dual, 0, 0)
        assert.are.equal(2, #bb_dual.blits)
        assert.are.equal(2, #bb_dual.inverted_rects)
        assert.are.equal(420, bb_dual.inverted_rects[1].w)
        assert.are.equal(430, bb_dual.inverted_rects[2].w)

        -- 5. quadrant_zoom mode
        local single_slot = {
            slot_index = 1, kind = "single", label = "1", progress_page = 1,
            items = { { page = 1, width = 800, height = 1200 } },
        }
        reader.slots = { single_slot }
        local parent_bb = makeTrackedBB(800, 1200, "zoom_parent")
        reader:_putDecodedStash("bk-1", "p1:single", 1, gen, parent_bb, {})
        assert.is_true(reader:enterQuadrantZoom(1))
        local bb_zoom = makeTrackedBB(1000, 1400)
        reader:paintTo(bb_zoom, 0, 0)
        assert.are.equal("quadrant_zoom", reader._last_paint_layout.kind)
        assert.are.equal(1, #bb_zoom.blits)
        assert.are.equal(1, #bb_zoom.inverted_rects)
        assert.are.equal(bb_zoom.blits[1].w, bb_zoom.inverted_rects[1].w)
        assert.are.equal(bb_zoom.blits[1].h, bb_zoom.inverted_rects[1].h)

        -- Q3A: onToggleNightMode / onSetNightMode schedules nextTick full repaint, NEVER clears decoded_stash, returns nil!
        local stash_count_before = 0
        for _k in pairs(reader.decoded_stash) do stash_count_before = stash_count_before + 1 end
        assert.is_true(stash_count_before >= 1)
        local dirty_before = #ui.dirty_calls
        assert.is_nil(reader:onToggleNightMode())
        assert.are.equal(dirty_before, #ui.dirty_calls)
        ui:flushNextTicks()
        assert.are.equal("full", ui.dirty_calls[#ui.dirty_calls].mode)
        assert.is_nil(reader:onSetNightMode())
        ui:flushNextTicks()
        assert.is_false(parent_bb.freed)
        local stash_count_after = 0
        for _k in pairs(reader.decoded_stash) do stash_count_after = stash_count_after + 1 end
        assert.are.equal(stash_count_before, stash_count_after)

        -- Daytime host_night=false skips invertRect completely
        screen.night_mode = false
        local bb_day = makeTrackedBB(1000, 1400)
        reader:paintTo(bb_day, 0, 0)
        assert.are.equal(0, #bb_day.inverted_rects)

        reader:close()
    end)

    it("gates MangaReader RemoteControl off by default and handles turn/zoom-exit/refresh/rotation when enabled", function()
        local reader, ui, screen, gov = makeReaderFixture()
        reader:open()
        assert.are.equal(1, reader.current_slot_index)

        -- Disabled by default (Q1A): returns nil with zero side effects
        assert.is_nil(reader:onGotoViewRel("1"))
        assert.is_nil(reader:onGotoView("2"))
        assert.is_nil(reader:onGotoPage("3"))
        assert.is_nil(reader:onFullRefresh())
        assert.is_nil(reader:onSetRotationMode("1"))
        assert.are.equal(1, reader.current_slot_index)
        assert.are.equal(0, gov.reset_calls)
        assert.are.equal(0, #screen.rotation_calls)

        -- Enable remote control in local config
        local cfg = Storage.loadConfig(storage_opts)
        cfg.plugin.remote_control_enabled = true
        assert(Storage.saveConfig(cfg, storage_opts))

        -- GotoViewRel(0) probe: zero side effects & does NOT exit zoom
        assert.is_true(reader:enterQuadrantZoom(1))
        assert.is_true(reader:isQuadrantZoomActive())
        assert.is_true(reader:onGotoViewRel("0"))
        assert.is_true(reader:isQuadrantZoomActive())
        assert.are.equal(1, reader.current_slot_index)

        -- GotoViewRel(1): exits quadrant zoom first via on_before_turn, then advances slot
        assert.is_true(reader:onGotoViewRel("1"))
        assert.is_false(reader:isQuadrantZoomActive())
        assert.are.equal(2, reader.current_slot_index)

        assert.is_true(reader:onGotoViewRel("-1"))
        assert.are.equal(1, reader.current_slot_index)
        assert.is_true(reader:onGotoView("3"))
        assert.are.equal(3, reader.current_slot_index)
        assert.is_true(reader:onGotoPage("2"))
        assert.are.equal(2, reader.current_slot_index)

        -- FullRefresh resets ghosting governor and marks full dirty
        assert.is_true(reader:onFullRefresh())
        assert.are.equal(1, gov.reset_calls)
        assert.are.equal("full", ui.dirty_calls[#ui.dirty_calls].mode)

        -- SetRotationMode rotates screen, recomputes reader.dimen, and triggers full repaint
        assert.is_true(reader:onSetRotationMode("1"))
        assert.are.same({ 1 }, screen.rotation_calls)
        assert.are.equal(1400, reader.dimen.w)
        assert.are.equal(1000, reader.dimen.h)
        assert.are.equal("full", ui.dirty_calls[#ui.dirty_calls].mode)

        reader:close()
    end)

    it("renders ReaderChrome polarity palette and Tab 2 Color Filter server offload status badge cleanly", function()
        local screen = makeMockScreen(1072, 1448, 300, false)
        Theme.setThemeMode("dark", screen)

        local capable_api = {
            server_capabilities = {
                eink_offload_v1 = { enabled = true, version = 1, presets = { "crisp_bw", "balanced", "fast" } },
            },
        }
        local reader_bw = makeReaderFixture({
            screen = screen,
            is_color = false,
            api_client = capable_api,
            server_offload = { mode = "auto", anti_rainbow = false },
        })
        reader_bw:open()

        -- Chrome bars, page badge & migrated status overlay follow dark polarity (BLACK surface, WHITE ink)
        reader_bw.chrome:showBars()
        local bb_chrome = makeTrackedBB(1072, 1448)
        reader_bw.chrome:paintPageNumberBadge(bb_chrome, 0, 0, 1072, 1448, { label = "1" }, 10)
        assert.are.equal(Theme.BLACK, bb_chrome.rects[1].color)
        assert.are.equal(Theme.WHITE, bb_chrome.texts[1].opts.fg)

        local bb_status = makeTrackedBB(1072, 1448)
        reader_bw._slot_load_state = "loading"
        ReaderChrome.paintSlotStatusOverlay(reader_bw, bb_status, 0, 0, 1072, 1448, { label = "1" })
        assert.are.equal(Theme.BLACK, bb_status.rects[1].color)
        assert.are.equal(Theme.WHITE, bb_status.texts[1].opts.fg)

        -- Tab 2 Color Filter: interactive 4D offload block group at top + local levels/invert blocks
        local sheet_bw = reader_bw.chrome:openSettingsDrawer({ tab = ReaderChrome.TAB_COLOR_FILTER, auto_show = false })
        assert.are.equal(10, #sheet_bw.blocks)
        assert.are.equal(
            "服务端卸载：锐利黑白 · 智能防撞网 · Floyd · 兼容防糊已启用",
            sheet_bw.blocks[1].offload_badge_text
        )
        assertZeroEmptyFocusRows(sheet_bw:getFocusLayout())

        local bb_presets = makeTrackedBB(800, 200)
        sheet_bw.blocks[1]:paintTo(bb_presets, 10, 20)
        local badge_found = false
        for i = 1, #bb_presets.texts do
            if bb_presets.texts[i].text == "服务端卸载：锐利黑白 · 智能防撞网 · Floyd · 兼容防糊已启用" then
                badge_found = true
                assert.are.equal(Theme.WHITE, bb_presets.texts[i].opts.fg)
                assert.are.equal(Theme.BLACK, bb_presets.texts[i].opts.bg)
            end
        end
        assert.is_true(badge_found)
        reader_bw:close()

        -- Color screen + capable server -> 平衡 + anti_rainbow (11 blocks); legacy server -> 未开启（本机渲染）
        local reader_color = makeReaderFixture({
            screen = screen,
            is_color = true,
            api_client = capable_api,
            server_offload = { mode = "auto", anti_rainbow = true },
        })
        local sheet_color = reader_color.chrome:openSettingsDrawer({ tab = ReaderChrome.TAB_COLOR_FILTER, auto_show = false })
        assert.are.equal(11, #sheet_color.blocks)
        assert.are.equal(
            "服务端卸载：平衡 · 智能防撞网 · 兼容防糊已启用",
            sheet_color.blocks[1].offload_badge_text
        )
        reader_color:close()

        local reader_legacy = makeReaderFixture({
            screen = screen,
            is_color = false,
            api_client = { server_capabilities = {} },
            server_offload = { mode = "auto" },
        })
        local sheet_legacy = reader_legacy.chrome:openSettingsDrawer({ tab = ReaderChrome.TAB_COLOR_FILTER, auto_show = false })
        assert.are.equal(6, #sheet_legacy.blocks)
        assert.are.equal("服务端算力卸载：未开启（本机渲染）", sheet_legacy.blocks[1].offload_badge_text)
        reader_legacy:close()
    end)

    it("guards loading (#slots==0) turns and stops multi-step GotoViewRel at volume boundaries without stacking dialogs", function()
        local ui = makeFakeUIManager()
        local progress_patches = {}
        local mock_api = {
            patchReadProgress = function(_s, bid, payload, cb)
                progress_patches[#progress_patches + 1] = { book_id = bid, payload = payload }
                if cb then cb(true) end
            end,
        }
        local books = {
            { id = "vol-1", title = "Vol 1", seriesId = "s-b0", seriesTitle = "GuardSeries", media = { pagesCount = 3 } },
            { id = "vol-2", title = "Vol 2", seriesId = "s-b0", seriesTitle = "GuardSeries", media = { pagesCount = 3 } },
            { id = "vol-3", title = "Vol 3", seriesId = "s-b0", seriesTitle = "GuardSeries", media = { pagesCount = 3 } },
        }

        local cfg = Storage.loadConfig(storage_opts)
        cfg.plugin.remote_control_enabled = true
        assert(Storage.saveConfig(cfg, storage_opts))

        -- 1. Unready loading state (#slots == 0, manifest pending):
        -- nextSlot/prevSlot/GotoViewRel must NEVER mark completed or switch volume.
        local pending_manifest_cb = nil
        local always_transition = true
        local switch_count = 0
        local reader_loading = StreamReader.new({
            book = books[1],
            books = books,
            book_index = 1,
            page_source = {
                getManifest = function(_s, _bid, cb) pending_manifest_cb = cb end,
                fetchSlotBytes = function(_s, _bid, item, _prof, cb)
                    cb(true, "IMG_" .. tostring(item.page), { orig_w = 800, orig_h = 1200 })
                end,
                cancelPrefetch = function() end,
            },
            image_pipeline = {
                decodeAndTransform = function()
                    return makeTrackedBB(600, 900, "p"), { orig_w = 800, orig_h = 1200, bytes = 600 * 900 }
                end,
            },
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return { reading_mode = "ltr", always_show_chapter_transition = always_transition }, {}
                end,
            },
            storage = Storage,
            storage_opts = storage_opts,
            api_client = mock_api,
            ui_manager = ui,
            screen = makeMockScreen(1000, 1400, 300),
            device = makeMockDevice(false),
            on_volume_changed = function() switch_count = switch_count + 1 end,
        })
        reader_loading:open()
        assert.is_function(pending_manifest_cb)
        assert.are.equal(0, #reader_loading.slots)

        assert.is_false(reader_loading:nextSlot())
        assert.is_false(reader_loading:prevSlot())
        assert.is_true(reader_loading:onGotoViewRel(1))
        assert.is_true(reader_loading:onGotoViewRel(-1))
        assert.are.equal(0, #progress_patches)
        assert.are.equal(0, switch_count)
        assert.is_nil(reader_loading.chrome.active_transition_dialog)
        assert.are.same({}, Storage.loadProgressOutbox(storage_opts))

        -- 2. Ready volume + always_show_chapter_transition = true: GotoViewRel(10) opens exactly ONE transition overlay (zero stacking)
        pending_manifest_cb(true, {
            book_id = "vol-1",
            total_pages = 3,
            pages = {
                { number = 1, width = 800, height = 1200 },
                { number = 2, width = 800, height = 1200 },
                { number = 3, width = 800, height = 1200 },
            },
        })
        assert.are.equal(3, #reader_loading.slots)
        local shown_before = #ui.shown
        assert.is_true(reader_loading:onGotoViewRel(10))
        assert.are.equal(3, reader_loading.current_slot_index)
        assert.are.equal(shown_before + 1, #ui.shown)
        local first_dlg = reader_loading.chrome.active_transition_dialog
        assert.is_table(first_dlg)
        assert.is_false(first_dlg._closed)
        assert.are.equal(0, switch_count)

        -- Repeated GotoViewRel while transition dialog is open does NOT stack another overlay
        assert.is_true(reader_loading:onGotoViewRel(5))
        assert.are.equal(shown_before + 1, #ui.shown)

        -- Direct showVolumeTransitionOverlay safely closes previous dialog instead of stacking orphans
        local second_dlg = reader_loading.chrome:showVolumeTransitionOverlay({
            direction = "next",
            current_book = books[1],
            target_book = books[2],
        })
        assert.is_true(first_dlg._closed)
        assert.are.equal(second_dlg, reader_loading.chrome.active_transition_dialog)
        assert.is_false(second_dlg._closed)
        reader_loading:close()

        -- 3. always_show_chapter_transition = false: GotoViewRel(10) switches at most 1 volume and stops on vol-2 page 1
        always_transition = false
        switch_count = 0
        local ui2 = makeFakeUIManager()
        local reader_auto = StreamReader.new({
            book = books[1],
            books = books,
            book_index = 1,
            page_source = {
                getManifest = function(_s, bid, cb)
                    cb(true, {
                        book_id = bid,
                        total_pages = 3,
                        pages = {
                            { number = 1, width = 800, height = 1200 },
                            { number = 2, width = 800, height = 1200 },
                            { number = 3, width = 800, height = 1200 },
                        },
                    })
                end,
                fetchSlotBytes = function(_s, _bid, item, _prof, cb)
                    cb(true, "IMG_" .. tostring(item.page), { orig_w = 800, orig_h = 1200 })
                end,
                cancelPrefetch = function() end,
            },
            image_pipeline = {
                decodeAndTransform = function()
                    return makeTrackedBB(600, 900, "p"), { orig_w = 800, orig_h = 1200, bytes = 600 * 900 }
                end,
            },
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return { reading_mode = "ltr", always_show_chapter_transition = false }, {}
                end,
            },
            storage = Storage,
            storage_opts = storage_opts,
            api_client = mock_api,
            ui_manager = ui2,
            screen = makeMockScreen(1000, 1400, 300),
            device = makeMockDevice(false),
            on_volume_changed = function() switch_count = switch_count + 1 end,
        })
        reader_auto:open()
        reader_auto:goToSlot(2)
        assert.is_true(reader_auto:onGotoViewRel(10))
        assert.are.equal("vol-2", reader_auto:getBookId())
        assert.are.equal(1, reader_auto.current_slot_index)
        assert.are.equal(1, switch_count)

        -- Reverse GotoViewRel(-10) at vol-2 page 1 switches once to vol-1 last page and stops
        assert.is_true(reader_auto:onGotoViewRel(-10))
        assert.are.equal("vol-1", reader_auto:getBookId())
        assert.are.equal(3, reader_auto.current_slot_index)
        assert.are.equal(2, switch_count)
        reader_auto:close()
    end)

    it("propagates reader screen and is_remote_enabled to 3-Tab settings drawer and choice/long-press dialogs", function()
        local compact_screen = makeMockScreen(600, 380, 212, false)
        local reader = makeReaderFixture({ screen = compact_screen })
        reader:open()

        -- Simulate attachReader where chrome.screen itself is nil (must inherit reader.screen via _getScreen)
        reader.chrome.screen = nil
        assert.are.equal(compact_screen, reader.chrome:_getScreen())

        local cfg = Storage.loadConfig(storage_opts)
        cfg.plugin.remote_control_enabled = true
        assert(Storage.saveConfig(cfg, storage_opts))

        local function dispatchTop(stack, handler_name, arg)
            for i = #stack, 1, -1 do
                local w = stack[i]
                if type(w[handler_name]) == "function" then
                    local res = w[handler_name](w, arg)
                    if res then return true end
                end
            end
            return false
        end

        -- 1. Multi-page 3-Tab settings drawer turns drawer pages via remote without leaking to underlying reader
        local sheet = reader.chrome:openSettingsDrawer({ tab = ReaderChrome.TAB_READING_MODE, auto_show = false })
        assert.are.equal(compact_screen, sheet.screen)
        assert.is_true(sheet:getPageCount() > 1)
        assert.are.equal(1, sheet:getPage())
        assert.are.equal(1, reader.current_slot_index)

        assert.is_true(dispatchTop({ reader, sheet }, "onGotoViewRel", "1"))
        assert.are.equal(2, sheet:getPage())
        assert.are.equal(1, reader.current_slot_index)

        assert.is_true(dispatchTop({ reader, sheet }, "onGotoViewRel", "-1"))
        assert.are.equal(1, sheet:getPage())
        assert.are.equal(1, reader.current_slot_index)

        -- 2. Option choice dialog opened from _buildOptionBlock inherits screen & turns pages without leaking
        local gen_blocks = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_GENERAL, 540)
        local refresh_blk = nil
        for i = 1, #gen_blocks do
            if gen_blocks[i].key == "full_refresh_policy" then
                refresh_blk = gen_blocks[i]
                break
            end
        end
        assert.is_table(refresh_blk)
        refresh_blk.on_choose(refresh_blk)
        local choice_dlg = reader.chrome.active_choice_dialog
        assert.is_table(choice_dlg)
        assert.are.equal(compact_screen, choice_dlg.screen)
        assert.is_true(choice_dlg:getPageCount() > 1)
        assert.are.equal(1, choice_dlg:getPage())

        assert.is_true(dispatchTop({ reader, sheet, choice_dlg }, "onGotoViewRel", "1"))
        assert.are.equal(2, choice_dlg:getPage())
        assert.are.equal(1, sheet:getPage())
        assert.are.equal(1, reader.current_slot_index)

        assert.is_true(dispatchTop({ reader, sheet, choice_dlg }, "onGotoViewRel", "-1"))
        assert.are.equal(1, choice_dlg:getPage())
        assert.are.equal(1, reader.current_slot_index)
        choice_dlg:close()

        -- 3. Multi-page long-press menu also inherits screen & turns pages without leaking to reader
        local lp_dlg = reader.chrome:showPageLongPressMenu({ is_admin = true, auto_show = false })
        assert.are.equal(compact_screen, lp_dlg.screen)
        assert.is_true(lp_dlg:getPageCount() > 1)
        assert.are.equal(1, lp_dlg:getPage())

        assert.is_true(dispatchTop({ reader, lp_dlg }, "onGotoViewRel", "1"))
        assert.are.equal(2, lp_dlg:getPage())
        assert.are.equal(1, reader.current_slot_index)

        assert.is_true(dispatchTop({ reader, lp_dlg }, "onGotoViewRel", "-1"))
        assert.are.equal(1, lp_dlg:getPage())
        assert.are.equal(1, reader.current_slot_index)

        -- 4. Disabling remote control dynamically stops modal turns while still blocking passthrough
        cfg.plugin.remote_control_enabled = false
        assert(Storage.saveConfig(cfg, storage_opts))
        assert.is_true(dispatchTop({ reader, lp_dlg }, "onGotoViewRel", "1"))
        assert.are.equal(1, lp_dlg:getPage())
        assert.are.equal(1, reader.current_slot_index)

        lp_dlg:close()
        sheet:close()
        reader:close()
    end)
end)
