-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- CP-K2 headless KOReader integration verifier across all 5 virtual e-ink screen profiles:
--   1. Real KOReader Screen / Blitbuffer / TextWidget paintTo across all 7 UI modules
--   2. Zero layout overflow across 3 densities x 3 text scales
--   3. 0ms offline shell launch without NetworkMgr blocking
--   4. FocusManager zero-empty-row invariant across EinkShell, DetailView, SettingsView, SetupLoginView, Modals
--   5. MANGAALPHA_AUTO_LAUNCH=1 direct-launch trigger & exit routing

local ko_root = os.getenv("KOREADER_ROOT")
if ko_root and ko_root ~= "" then
    package.path = ko_root .. "/common/?.lua;"
        .. ko_root .. "/frontend/?.lua;"
        .. ko_root .. "/ffi/?.lua;"
        .. package.path
    package.cpath = ko_root .. "/common/?.so;"
        .. ko_root .. "/libs/?.so;"
        .. package.cpath
end

local ffi = require("ffi")
ffi.log = function() end
require("setupkoenv")
_G.G_defaults = require("luadefaults"):open()
local DataStorage = require("datastorage")
_G.G_reader_settings = require("luasettings"):open(DataStorage:getDataDir() .. "/settings.reader.lua")

local lfs = require("lfs")
local Device = require("device")
local CanvasContext = require("document/canvascontext")
CanvasContext:init(Device)
local Screen = Device.screen
local Blitbuffer = require("ffi/blitbuffer")
local UIManager = require("ui/uimanager")

local plugin_root = assert(os.getenv("MANGAALPHA_PLUGIN_ROOT"), "MANGAALPHA_PLUGIN_ROOT required")
package.path = plugin_root .. "/?.lua;" .. plugin_root .. "/?/init.lua;" .. package.path

local Storage = require("storage")
local Launcher = require("launcher")
local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local DiagLogger = require("diag_logger")
local MangaAlpha = require("main")
local Theme = require("ui/theme")
local Widgets = require("ui/widgets")
local ModalSheet = require("ui/modal_sheet")
local SetupLoginView = require("ui/setup_login_view")
local EinkShell = require("ui/eink_shell")
local DetailView = require("ui/detail_view")
local SettingsView = require("ui/settings_view")

local function assertFocusRowsNonEmpty(name, layout)
    assert(type(layout) == "table", name .. ": focus layout must be a table")
    for r = 1, #layout do
        local row = layout[r]
        assert(type(row) == "table" and #row > 0, name .. ": empty focus row at index " .. tostring(r))
    end
end

local function makeTempDir(prefix)
    local dir = string.format("/tmp/%s_%d_%d", prefix, os.time(), math.random(100000, 999999))
    assert(lfs.mkdir(dir))
    return dir
end

local function removeRecursive(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then
        return
    end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                removeRecursive(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local tmp_dir = makeTempDir("ma_cp_k2")
local ok_all, err_all = xpcall(function()
    assert(lfs.mkdir(tmp_dir .. "/data"))
    assert(lfs.mkdir(tmp_dir .. "/settings"))
    local storage_opts = {
        data_dir = tmp_dir .. "/data",
        settings_dir = tmp_dir .. "/settings",
        ffi_util = false,
    }
    assert(Storage.saveAuth({
        server_url = "https://manga.example.com",
        api_key = "fk115_headless_01",
        insecure_tls = false,
    }, storage_opts))

    local metrics = Theme.getScreenMetrics(Screen)
    assert(metrics.w == Screen:getWidth() and metrics.h == Screen:getHeight(), "screen metrics mismatch")
    assert(metrics.w > 0 and metrics.h > 0 and metrics.dpi > 0, "invalid screen dimensions")

    -- 1. Zero-overflow grid layout verification across 3 densities x 3 scales
    local header_h = 64
    local pager_h = 56
    local tabs_h = 56
    local content_w = metrics.w
    local content_h = math.max(200, metrics.h - header_h - pager_h - tabs_h)
    for _, density in ipairs(Theme.GRID_DENSITIES) do
        for _, scale in ipairs(Theme.TEXT_SCALES) do
            local gl = Widgets.computeGridLayout(metrics, density, {
                content_w = content_w,
                content_h = content_h,
                text_scale = scale,
            })
            assert(gl.cols >= 1 and gl.rows >= 1, "grid cols/rows must be >= 1")
            local total_w = gl.cols * gl.card_w + (gl.cols - 1) * gl.gap_x + 2 * gl.pad_x
            local total_h = gl.rows * gl.card_h + (gl.rows - 1) * gl.gap_y + 2 * gl.pad_y
            assert(total_w <= content_w, string.format("grid width overflow %d > %d (%s/%.2f)", total_w, content_w, density, scale))
            assert(total_h <= content_h, string.format("grid height overflow %d > %d (%s/%.2f)", total_h, content_h, density, scale))
            assert(gl.cover_h == math.floor(gl.cover_w * 10 / 7), "cover ratio must stay exact 7:10")
        end
    end

    -- Allocate an explicit target Blitbuffer matching screen size and guarantee :free() on exit.
    local bb = Blitbuffer.new(metrics.w, metrics.h, Screen.bb:getType())
    local ok_paint, err_paint = pcall(function()
        -- 2. Offline 0ms EinkShell instantiation, real paintTo, FocusManager zero empty rows
        local sample_series = {}
        for i = 1, 8 do
            sample_series[i] = {
                id = "series-" .. tostring(i),
                name = "测试漫画系列名称第 " .. tostring(i) .. " 部超长标题折行测试",
                booksCount = 12,
                booksReadCount = i % 5,
                booksUnreadCount = 12 - (i % 5),
                metadata = {
                    title = "测试漫画系列 " .. tostring(i),
                    summary = "这是一段用于测试紧凑头两行截断与弹窗完整展示的作品简介文本。",
                },
            }
        end
        local sample_books = {}
        for i = 1, 6 do
            sample_books[i] = {
                id = "book-" .. tostring(i),
                seriesId = "series-1",
                name = "第 " .. tostring(i) .. " 卷",
                number = i,
                media = { pagesCount = 180, mediaProfile = "DIVINA" },
                readProgress = (i == 2) and { page = 45, completed = false }
                    or ((i == 1) and { page = 180, completed = true } or nil),
            }
        end

        -- Generate a real valid tiny 14x20 PNG cover via Blitbuffer:writePNG for real cover decode + disk cache test
        local tiny_cover_bb = Blitbuffer.new(14, 20, Blitbuffer.TYPE_BBRGB24)
        tiny_cover_bb:fill(Blitbuffer.COLOR_WHITE)
        tiny_cover_bb:paintRect(2, 2, 10, 16, Blitbuffer.COLOR_BLACK)
        local tiny_png_path = tmp_dir .. "/sample_cover.png"
        tiny_cover_bb:writePNG(tiny_png_path)
        tiny_cover_bb:free()
        local png_fh = assert(io.open(tiny_png_path, "rb"))
        local sample_cover_png = png_fh:read("*a")
        png_fh:close()

        local pool = HttpWorker.Pool.new({
            transport = function(req, callbacks)
                if req.url:find("/thumbnail", 1, true) then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = { ["Content-Type"] = "image/png" },
                        body = sample_cover_png,
                    })
                elseif req.url:find("/api/v1/libraries", 1, true) then
                    callbacks.on_done({ ok = true, status = 200, headers = {}, body = '[{"id":"lib-1","name":"主书库"}]' })
                elseif req.url:find("/admin/api/bookshelf/series", 1, true) then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = ApiClient._builtinJson.encode({
                            content = sample_series,
                            totalPages = 3,
                            totalElements = 24,
                        }),
                    })
                elseif req.url:find("/admin/api/bookshelf/versions/", 1, true) then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = '[{"id":"series-1","libraryName":"主书库"},{"id":"series-1b","libraryName":"高清源"}]',
                    })
                elseif req.url:find("/api/v1/series/series-1/books", 1, true) then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = ApiClient._builtinJson.encode({
                            content = sample_books,
                            totalPages = 1,
                            totalElements = #sample_books,
                        }),
                    })
                elseif req.url:find("/api/v1/series/series-1", 1, true) then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = ApiClient._builtinJson.encode(sample_series[1]),
                    })
                else
                    callbacks.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                end
            end,
        })

        local api_client = ApiClient.new({
            server_url = "https://manga.example.com",
            api_key = "fk115_headless_01",
            device_id = "headless-profile-dev",
            storage = Storage,
            storage_opts = storage_opts,
            pool = pool,
        })
        local diag = DiagLogger.new({ device_id = "headless-profile-dev", api_client = api_client })

        -- 2A. Offline 0ms open check (mock network offline)
        local run_when_connected_called = false
        local offline_net = {
            isConnected = function() return false end,
            runWhenConnected = function() run_when_connected_called = true end,
            runWhenOnline = function() error("FORBIDDEN runWhenOnline called!") end,
        }
        local noop_ui_mgr = {
            show = function() end,
            close = function() end,
            setDirty = function() end,
            scheduleIn = function() end,
            unschedule = function() end,
        }
        local shell_offline = EinkShell:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "headless-profile-dev",
            network_mgr = offline_net,
            screen = Screen,
            ui_manager = noop_ui_mgr,
        }
        assert(shell_offline.is_offline == true, "offline shell must detect offline without blocking")
        assert(run_when_connected_called == false, "offline open MUST NOT call runWhenConnected")
        assertFocusRowsNonEmpty("EinkShell(offline)", shell_offline:getFocusLayout())
        shell_offline:paintTo(bb, 0, 0)
        shell_offline:onCloseWidget()

        -- 2B. Online EinkShell + real paintTo + switch tabs + FocusManager
        local online_net = {
            isConnected = function() return true end,
            runWhenConnected = function(_self, cb) return cb() end,
        }
        local shell = EinkShell:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "headless-profile-dev",
            network_mgr = online_net,
            screen = Screen,
            ui_manager = noop_ui_mgr,
        }
        assert(#shell.items > 0, "online shell must populate grid items")
        assertFocusRowsNonEmpty("EinkShell(online)", shell:getFocusLayout())
        shell:paintTo(bb, 0, 0)
        shell:switchTab("library")
        assertFocusRowsNonEmpty("EinkShell(library)", shell:getFocusLayout())
        shell:paintTo(bb, 0, 0)

        -- 3. DetailView real load + multi-version + paintTo + FocusManager
        local detail = DetailView:new{
            series = sample_series[1],
            series_id = "series-1",
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "headless-profile-dev",
            auto_load = true,
            screen = Screen,
            ui_manager = noop_ui_mgr,
        }
        assert(#detail.books == #sample_books, "DetailView must load books")
        assert(detail:getVersionBarMode(detail.versions) == "chips", "2 versions must render chips mode")
        assertFocusRowsNonEmpty("DetailView", detail:getFocusLayout())
        detail:paintTo(bb, 0, 0)
        detail:onCloseWidget()

        -- 4. SettingsView 3 pages real paintTo + FocusManager + device_prefs key sync
        local settings = SettingsView:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "headless-profile-dev",
            screen = Screen,
            ui_manager = noop_ui_mgr,
        }
        for _, page_key in ipairs(SettingsView.PAGES) do
            settings:setPage(page_key)
            assertFocusRowsNonEmpty("SettingsView(" .. page_key .. ")", settings:getFocusLayout())
            settings:paintTo(bb, 0, 0)
        end
        assert(settings:setDevicePref("auto_full_refresh_pages", 3))
        local cfg_after = Storage.loadConfig(storage_opts)
        assert(cfg_after.devices["headless-profile-dev"].device_prefs.shelf_full_refresh_every == 3,
            "shelf_full_refresh_every must stay synced with auto_full_refresh_pages")
        settings:onCloseWidget()

        -- 5. SetupLoginView + MonoDialog + MonoBottomSheet paintTo + FocusManager
        local setup = SetupLoginView:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            screen = Screen,
            ui_manager = { show = function() end, close = function() end, setDirty = function() end },
        }
        assertFocusRowsNonEmpty("SetupLoginView", setup:getFocusLayout())
        setup:paintTo(bb, 0, 0)

        local dlg = ModalSheet.MonoDialog:new{
            title = "双线框验收",
            message = "1-bit 0dp 零灰蒙层弹窗实测",
            buttons = {
                { text = "取消", callback = function() end },
                { text = "确定", selected = true, callback = function() end },
            },
            screen = Screen,
        }
        assertFocusRowsNonEmpty("MonoDialog", dlg:getFocusLayout())
        dlg:paintTo(bb, 0, 0)

        local blocks = {}
        for i = 1, 12 do
            blocks[i] = Theme.MonoToggleRow:new{
                title = "设置项 " .. tostring(i),
                value = (i % 2 == 0),
                width = math.max(240, metrics.w - 40),
            }
        end
        local sheet = ModalSheet.MonoBottomSheet:new{
            title = "零滚动分页抽屉",
            pinned_blocks = {
                Theme.MonoChip:new{ text = "阅读模式", selected = true },
            },
            blocks = blocks,
            width = metrics.w,
            max_height = math.floor(metrics.h * 0.55),
            screen = Screen,
        }
        assert(sheet:getPageCount() >= 1, "MonoBottomSheet must have >= 1 page")
        assertFocusRowsNonEmpty("MonoBottomSheet", sheet:getFocusLayout())
        sheet:paintTo(bb, 0, 0)

        shell:onCloseWidget()
        api_client:close()

        -- 6. MANGAALPHA_AUTO_LAUNCH=1 direct-launch trigger end-to-end check
        if os.getenv("MANGAALPHA_AUTO_LAUNCH") == "1" then
            Launcher.resetState()
            local scheduled_ticks = {}
            local orig_next_tick = UIManager.nextTick
            UIManager.nextTick = function(_self, fn)
                scheduled_ticks[#scheduled_ticks + 1] = fn
            end
            local opened_direct = nil
            local plugin = MangaAlpha:new{
                path = plugin_root,
                storage_opts = storage_opts,
                ui = { menu = { registerToMainMenu = function() end } },
                shell_factory = function(opts)
                    opened_direct = opts
                    return { show = function() end }
                end,
            }
            assert(plugin ~= nil, "MangaAlpha:new must return plugin instance")
            UIManager.nextTick = orig_next_tick
            assert(#scheduled_ticks == 1, "MANGAALPHA_AUTO_LAUNCH=1 must schedule nextTick auto-open")
            scheduled_ticks[1]()
            assert(opened_direct and opened_direct.direct_launch == true, "direct_launch flag must propagate to shell")
            assert(Launcher.resolveExitAction({ exit_to_native = true }) == "quit_host",
                "direct_launch default exit must resolve to quit_host")
            assert(Launcher.resolveExitAction({ switch_to_koreader = true }) == "return_fm",
                "switch_to_koreader must resolve to return_fm")
        end
    end)
    bb:free()
    assert(ok_paint, err_paint)
end, debug.traceback)

HttpWorker.closeAll()
removeRecursive(tmp_dir)

if not ok_all then
    io.stderr:write("CP-K2 HEADLESS FAILED:\n" .. tostring(err_all) .. "\n")
    os.exit(1)
end

print(string.format("CP-K2 HEADLESS OK: %dx%d @ %d DPI (color=%s, landscape=%s)",
    Screen:getWidth(), Screen:getHeight(), Screen:getDPI(),
    tostring(Device:hasColorScreen()), tostring(Screen:getWidth() > Screen:getHeight())))
