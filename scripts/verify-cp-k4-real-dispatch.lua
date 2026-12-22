-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- CP-K4 REAL KOReader Event/Gesture Dispatch & P0/P1 Zero-Regression Gate.
-- Exercises real KOReader InputContainer:onGesture + Event:new("Gesture", ...)
-- (NEVER bypassing KOReader event dispatch via direct widget:onTap calls!).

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
local Event = require("ui/event")
local Geom = require("ui/geometry")

local plugin_root = assert(os.getenv("MANGAALPHA_PLUGIN_ROOT"), "MANGAALPHA_PLUGIN_ROOT required")
package.path = plugin_root .. "/?.lua;" .. plugin_root .. "/?/init.lua;" .. package.path

local Storage = require("storage")
local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local DiagLogger = require("diag_logger")
local MangaAlpha = require("main")
local Theme = require("ui/theme")
local ModalSheet = require("ui/modal_sheet")
local SetupLoginView = require("ui/setup_login_view")
local EinkShell = require("ui/eink_shell")
local SettingsView = require("ui/settings_view")
local ImagePipeline = require("reader/image_pipeline")
local EinkSwipeGovernor = require("reader/eink_swipe_governor")
local ReaderSettings = require("reader/reader_settings")
local NativeEpubBridge = require("reader/native_epub_bridge")
local StreamReader = require("reader/stream_reader")

local function makeTapEvent(x, y)
    return Event:new("Gesture", {
        ges = "tap",
        pos = Geom:new{ x = math.floor(x), y = math.floor(y), w = 0, h = 0 },
    })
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

local tmp_dir = makeTempDir("ma_cp_k4")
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
        api_key = "fk115_cp_k4_init",
        insecure_tls = false,
    }, storage_opts))

    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local bb = Blitbuffer.new(sw, sh, Screen.bb:getType())
    local ok_run, err_run = pcall(function()
        local sample_series = {}
        for i = 1, 12 do
            sample_series[i] = {
                id = "s-" .. tostring(i),
                name = "测试系列 " .. tostring(i),
                booksCount = 5,
                booksReadCount = 1,
                booksUnreadCount = 4,
            }
        end

        local sample_cover_bb = Blitbuffer.new(14, 20, Blitbuffer.TYPE_BBRGB24)
        sample_cover_bb:fill(Blitbuffer.COLOR_WHITE)
        sample_cover_bb:paintRect(2, 2, 10, 16, Blitbuffer.COLOR_BLACK)
        local sample_cover_path = tmp_dir .. "/k4_cover.png"
        sample_cover_bb:writePNG(sample_cover_path)
        sample_cover_bb:free()
        local cfh = assert(io.open(sample_cover_path, "rb"))
        local sample_cover_png = cfh:read("*a")
        cfh:close()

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
                elseif req.url:find("/read-progress", 1, true) then
                    callbacks.on_done({ ok = true, status = 204, headers = {}, body = "" })
                else
                    callbacks.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                end
            end,
        })

        local api_client = ApiClient.new({
            server_url = "https://manga.example.com",
            api_key = "fk115_cp_k4_init",
            device_id = "kobo-aura-one-cp-k4",
            storage = Storage,
            storage_opts = storage_opts,
            pool = pool,
        })
        local diag = DiagLogger.new({ device_id = "kobo-aura-one-cp-k4", api_client = api_client })

        local closed_widgets = {}
        local mock_ui_mgr = {
            show = function() end,
            close = function(_self, w) closed_widgets[#closed_widgets + 1] = w end,
            setDirty = function() end,
            scheduleIn = function() end,
            unschedule = function() end,
            broadcastEvent = function() end,
        }

        -- ================================================================
        -- 1. P0-1, P0-2, P0-3: REAL KOReader Event:new("Gesture", ...) on EinkShell
        -- ================================================================
        local selected_series = nil
        local shell = EinkShell:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "kobo-aura-one-cp-k4",
            network_mgr = { isConnected = function() return true end, runWhenConnected = function(_s, cb) return cb() end },
            screen = Screen,
            device = Device,
            ui_manager = mock_ui_mgr,
        }
        assert(type(shell._ordered_touch_zones) == "table", "P0-2: EinkShell must initialize _ordered_touch_zones")
        shell:paintTo(bb, 0, 0)

        -- Verify top StatusBarWidget & on-demand sub-bar painted cleanly; blank-area taps must NOT crash!
        local status_bar = shell._status_bar
        assert(status_bar ~= nil and status_bar.dimen ~= nil and status_bar.dimen.w > 0 and status_bar.dimen.h > 0,
            "P0-3: StatusBarWidget must be painted with valid dimen")
        assert(type(status_bar.left_text) == "string" and status_bar.left_text ~= "",
            "P0-3: StatusBarWidget must populate clock left_text")
        assert(type(status_bar.right_text) == "string" and status_bar.right_text:find("Wi-Fi", 1, true) ~= nil,
            "P0-3: StatusBarWidget must populate Wi-Fi status right_text")
        shell:handleEvent(makeTapEvent(status_bar.dimen.x + math.floor(status_bar.dimen.w * 0.5), status_bar.dimen.y + 2))
        if shell._sub_bar_widget and shell._sub_bar_widget.dimen then
            local sb = shell._sub_bar_widget.dimen
            shell:handleEvent(makeTapEvent(sb.x + math.floor(sb.w * 0.8), sb.y + math.floor(sb.h * 0.5)))
        end

        -- P0-1: Real Gesture tap on first cover card in StaticGrid!
        local grid = shell.grid
        assert(grid ~= nil and type(grid.cards) == "table" and #grid.cards >= 1, "StaticGrid must hold cards")
        local orig_open_detail = shell.openSeriesDetail
        shell.openSeriesDetail = function(_self, item)
            selected_series = item
        end
        local c1 = grid.cards[1]
        assert(c1.dimen and c1.dimen.w > 0 and c1.dimen.h > 0, "Grid card must have painted screen dimen")
        local handled_card = shell:handleEvent(makeTapEvent(
            c1.dimen.x + c1.dimen.w / 2,
            c1.dimen.y + c1.dimen.h / 2
        ))
        assert(handled_card and selected_series ~= nil, "P0-1: Real Gesture tap on cover card must open series detail")
        shell.openSeriesDetail = orig_open_detail

        -- P0-1: Real Gesture tap on EinkPagerBar Next button!
        local pager = shell.pager_bar
        assert(pager ~= nil and pager.next_button and pager.next_button.dimen,
            "EinkPagerBar must have painted next_button")
        assert(shell.ui_page == 1, "Shell starts on page 1")
        local nb = pager.next_button.dimen
        assert(nb.y + nb.h <= sh, "300 DPI layout invariant: PagerBar must stay inside screen bounds")
        local handled_next = shell:handleEvent(makeTapEvent(nb.x + nb.w / 2, nb.y + nb.h / 2))
        assert(handled_next and shell.ui_page == 2, "P0-1: Real Gesture tap on PagerBar Next must advance to page 2")

        -- P0-3: Real Gesture tap on bottom 6th Tab ("设置") switches to embedded SettingsView + top-row "退出 MangaAlpha"!
        shell:paintTo(bb, 0, 0)
        assert(type(shell._tab_buttons) == "table" and #shell._tab_buttons == 6,
            "P0-3: EinkShell bottom bar must render 6 tabs")
        local settings_tab_btn = shell._tab_buttons[6]
        assert(settings_tab_btn ~= nil and tostring(settings_tab_btn.text or ""):find("设置", 1, true) ~= nil,
            "P0-3: 6th Tab button must be Settings")
        assert(settings_tab_btn.dimen and settings_tab_btn.dimen.w > 0 and settings_tab_btn.dimen.y + settings_tab_btn.dimen.h <= sh,
            "P0-3: 6th Tab button must be painted inside screen bounds")
        local handled_tab = shell:handleEvent(makeTapEvent(
            settings_tab_btn.dimen.x + settings_tab_btn.dimen.w / 2,
            settings_tab_btn.dimen.y + settings_tab_btn.dimen.h / 2
        ))
        assert(handled_tab and shell.active_tab == "settings" and shell._embedded_settings ~= nil,
            "P0-3: Real Gesture tap on 6th Tab must activate embedded SettingsView")
        assert(shell._embedded_settings.embedded == true and shell._embedded_settings.key_events_enabled == false,
            "P0-3: Embedded SettingsView must disable its own FocusManager key interception")

        shell:paintTo(bb, 0, 0)
        local exit_btn = shell._embedded_settings._exit_app_button
        assert(exit_btn ~= nil and exit_btn.dimen and exit_btn.dimen.w > 0 and exit_btn.dimen.h > 0,
            "P0-3: Embedded SettingsView top-row '退出 MangaAlpha' button must be painted with valid dimen")
        local prev_closed_cnt = #closed_widgets
        local handled_exit = shell:handleEvent(makeTapEvent(
            exit_btn.dimen.x + exit_btn.dimen.w / 2,
            exit_btn.dimen.y + exit_btn.dimen.h / 2
        ))
        assert(handled_exit and shell._exited == true and #closed_widgets == prev_closed_cnt + 1,
            "P0-3: Real Gesture tap on embedded '退出 MangaAlpha' must exit and close EinkShell")

        -- P1-2 Shell: onShowingReader closes shell cleanly!
        local shell_for_reader = EinkShell:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "kobo-aura-one-cp-k4",
            network_mgr = { isConnected = function() return true end, runWhenConnected = function(_s, cb) return cb() end },
            screen = Screen,
            device = Device,
            ui_manager = mock_ui_mgr,
        }
        prev_closed_cnt = #closed_widgets
        shell_for_reader:onShowingReader()
        assert(#closed_widgets == prev_closed_cnt + 1, "P1-2: EinkShell:onShowingReader must close shell")

        -- ================================================================
        -- 2. P0-1 & P0-2: Real Gesture on SetupLoginView, SettingsView, MonoDialog & MonoBottomSheet
        -- ================================================================
        local setup = SetupLoginView:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            screen = Screen,
            ui_manager = mock_ui_mgr,
        }
        assert(type(setup._ordered_touch_zones) == "table", "P0-2: SetupLoginView must initialize _ordered_touch_zones")
        setup:paintTo(bb, 0, 0)
        setup:handleEvent(makeTapEvent(sw - 3, sh - 3)) -- blank tap must not crash

        local settings_closed = false
        local settings = SettingsView:new{
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            diag = diag,
            device_id = "kobo-aura-one-cp-k4",
            screen = Screen,
            ui_manager = mock_ui_mgr,
            on_back = function() settings_closed = true end,
        }
        settings:paintTo(bb, 0, 0)
        local shdr = settings._header_widget
        assert(shdr and shdr.left_widgets and #shdr.left_widgets >= 1 and shdr.left_widgets[1].dimen,
            "P0-3: SettingsView header must have painted back button")
        local back_d = shdr.left_widgets[1].dimen
        settings:handleEvent(makeTapEvent(back_d.x + back_d.w / 2, back_d.y + back_d.h / 2))
        assert(settings_closed, "P0-3: Real Gesture tap on SettingsView Back button must close SettingsView")

        -- MonoDialog: tap Cancel button AND tap outside box both close cleanly (Aura ONE no physical Back key!)
        local dlg_closed = false
        local dlg = ModalSheet.MonoDialog:new{
            title = "真机手势验证",
            message = "测试真实 Gesture 分发关闭弹窗",
            buttons = {
                { text = "取消", callback = function() end },
                { text = "确定", selected = true, callback = function() end },
            },
            screen = Screen,
            ui_manager = mock_ui_mgr,
            on_close = function() dlg_closed = true end,
        }
        dlg:paintTo(bb, 0, 0)
        dlg:handleEvent(makeTapEvent(2, 2)) -- tap outside centered box closes dialog
        assert(dlg_closed, "P0-1: Tapping outside MonoDialog must close it on Aura ONE")

        -- MonoBottomSheet: tap Close button closes sheet cleanly
        local sheet_closed = false
        local sheet = ModalSheet.MonoBottomSheet:new{
            title = "阅读设置",
            blocks = {
                Theme.MonoToggleRow:new{ title = "自动裁切白边", value = true, width = sw - 40 },
            },
            width = sw,
            max_height = math.floor(sh * 0.5),
            screen = Screen,
            ui_manager = mock_ui_mgr,
            on_close = function() sheet_closed = true end,
        }
        sheet:paintTo(bb, 0, 0)
        sheet:handleEvent(makeTapEvent(sw / 2, 10)) -- tap above bottom sheet closes sheet
        assert(sheet_closed, "P0-1: Tapping above MonoBottomSheet must close it on Aura ONE")

        -- ================================================================
        -- 3. P0-4, P1-1, P1-2: Real ReaderUI + EventListener + Non-swallowing hooks + Pool isolation
        -- ================================================================
        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = storage_opts,
            ui_manager = mock_ui_mgr,
        })
        local epub_path = Storage.getEpubCachePath("epub-k4", storage_opts)
        assert(Storage.atomicWriteFile(epub_path, "dummy-epub-bytes", storage_opts))
        local shown_epub = nil
        local ReaderUICls = require("apps/reader/readerui")
        assert(ReaderUICls.postInitCallback == nil, "Sanity: real KOReader ReaderUI class postInitCallback is nil")
        local orig_show_reader = ReaderUICls.showReader
        ReaderUICls.showReader = function(_self, path)
            shown_epub = path
        end
        local open_ok = bridge:openEpub(
            { id = "epub-k4", media = { mediaProfile = "EPUB", pagesCount = 0 } },
            {
                api_client = api_client,
                storage = Storage,
                storage_opts = storage_opts,
                reader_ui = ReaderUICls,
                books = {
                    { id = "epub-k4", media = { mediaProfile = "EPUB", pagesCount = 0 } },
                    { id = "epub-k4-next", media = { mediaProfile = "EPUB", pagesCount = 0 } },
                },
                index = 1,
            }
        )
        ReaderUICls.showReader = orig_show_reader
        assert(open_ok and shown_epub == epub_path,
            "P0-4: NativeEpubBridge:openEpub must succeed with real ReaderUI class (postInitCallback == nil)")

        -- Verify MangaAlpha observational hooks return nil (P1-1) & onReaderReady installs valid EventListener (P0-4)
        local fake_rui_instance = {
            document = { file = epub_path, info = { has_pages = false } },
            { name = "slot1" },
            { name = "slot2" },
        }
        local plugin_reader = MangaAlpha:new{
            path = plugin_root,
            storage_opts = storage_opts,
            ui = fake_rui_instance,
            native_epub_bridge = bridge,
        }
        assert(plugin_reader:onReadSettings({}) == nil, "P1-1: onReadSettings must return nil")
        assert(plugin_reader:onReaderReady() == nil, "P1-1: onReaderReady must return nil")
        assert(type(fake_rui_instance[2]) == "table" and type(fake_rui_instance[2].handleEvent) == "function",
            "P0-4: Index-2 EndOfBook listener MUST be a real EventListener with :handleEvent")
        assert(plugin_reader:onPosUpdate(10, 0.5) == nil, "P1-1: onPosUpdate must return nil")
        assert(plugin_reader:onCloseDocument() == nil, "P1-1: onCloseDocument must return nil")

        -- P1-2: Closing FM plugin instance MUST NOT close unrelated pools!
        local other_pool = HttpWorker.Pool.new({
            transport = function(_req, cbs) cbs.on_done({ ok = true, status = 200, headers = {}, body = "{}" }) end,
        })
        local fm_plugin = MangaAlpha:new{
            path = plugin_root,
            storage_opts = storage_opts,
            ui = { menu = { registerToMainMenu = function() end } },
        }
        fm_plugin:onCloseWidget()
        local other_ok = false
        other_pool:enqueue({ url = "http://example.com" }, function(res) other_ok = res.ok == true end)
        assert(other_ok, "P1-2: MangaAlpha:onCloseWidget MUST NOT close unrelated/EPUB HTTP pools")
        other_pool:closeAll()

        -- ================================================================
        -- 4. P0-5: EinkSwipeGovernor full refresh MUST pass non-nil widget to setDirty
        -- ================================================================
        local dirty_widget_arg = "unset"
        local gov = EinkSwipeGovernor.new({
            device = Device,
            screen = Screen,
            ui_manager = {
                setDirty = function(_self, w, mode)
                    if mode == "full" then
                        dirty_widget_arg = w
                    end
                end,
            },
        })
        local sentinel_widget = { name = "manga_reader_sentinel" }
        gov:performTurnRefresh({ widget = sentinel_widget, need_full_refresh = true })
        assert(dirty_widget_arg == sentinel_widget, "P0-5: Full refresh MUST pass widget (never nil) to setDirty")

        -- ================================================================
        -- 5. P1-4: ReaderSettings save MUST NOT clobber freshly imported auth key
        -- ================================================================
        local rsettings = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api_client,
            device_id = "kobo-aura-one-cp-k4",
            device = Device,
            screen = Screen,
        })
        -- Simulate mangaalpha.txt hot import updating disk key AFTER ReaderSettings initialized.
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com",
            api_key = "fk115_fresh_hot_key",
            insecure_tls = true,
        }, storage_opts))
        assert(rsettings:setSetting("global", nil, "auto_crop", false))
        rsettings:flushSyncNow()
        local disk_after = Storage.loadConfig(storage_opts)
        assert(disk_after.auth.api_key == "fk115_fresh_hot_key" and disk_after.auth.insecure_tls == true,
            "P1-4: ReaderSettings save MUST preserve freshly imported disk auth credentials")
        assert(disk_after.global.auto_crop == false, "P1-4: ReaderSettings must still save its own subtree")

        -- ================================================================
        -- 6. P1-6: Corrupt/truncated PNG MUST return error cleanly (ZERO abort() crash!)
        -- ================================================================
        local corrupt_png = "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\16\0\0\0\16\8\2\0\0\0\0\0\0\0\0\0\0\8IDAT\120\156\255\255"
        local bad_bb, bad_meta, bad_err = ImagePipeline.decodeAndTransform(corrupt_png, { max_w = sw, max_h = sh })
        assert(bad_bb == nil and bad_meta == nil and bad_err ~= nil,
            "P1-6: Corrupt PNG must fail cleanly with Lua error, never abort()")

        -- ================================================================
        -- 7. P1-7: QuadrantZoom in StreamReader MUST actually magnify viewport to fill screen!
        -- ================================================================
        local src_page = Blitbuffer.new(sw, sh, Screen.bb:getType())
        src_page:fill(Blitbuffer.COLOR_WHITE)
        src_page:paintRect(math.floor(sw * 0.6), math.floor(sh * 0.1), 100, 100, Blitbuffer.COLOR_BLACK)
        local tmp_png = tmp_dir .. "/quad_page.png"
        src_page:writePNG(tmp_png)
        src_page:free()
        local pfh = assert(io.open(tmp_png, "rb"))
        local valid_png = pfh:read("*a")
        pfh:close()

        local fake_src = {
            isLocal = function() return false end,
            getManifest = function(_self, bid, cb)
                cb(true, { book_id = bid, pages = { { number = 1, width = sw, height = sh } }, total_pages = 1 })
            end,
            fetchSlotBytes = function(_self, _bid, _item, _prof, cb)
                cb(true, valid_png, { status = 200, headers = {} }, nil)
                return 1
            end,
            cancelPrefetch = function() end,
            close = function() end,
        }
        local reader = StreamReader.new({
            book = { id = "zoom-b1", seriesId = "zoom-s1", name = "Zoom Test" },
            page_source = fake_src,
            api_client = api_client,
            storage = Storage,
            storage_opts = storage_opts,
            device_id = "kobo-aura-one-cp-k4",
            screen = Screen,
            device = Device,
            ui_manager = mock_ui_mgr,
        })
        reader:open()
        assert(reader:enterQuadrantZoom(), "P1-7: enterQuadrantZoom must succeed")
        reader:paintTo(bb, 0, 0)
        local vp_bb = reader.quadrant_zoom:getCurrentBlitbuffer()
        assert(reader._zoom_scaled_bb ~= nil, "P1-7: StreamReader must build magnified _zoom_scaled_bb")
        assert(reader._zoom_scaled_bb:getWidth() > vp_bb:getWidth()
            or reader._zoom_scaled_bb:getHeight() > vp_bb:getHeight(),
            "P1-7: Quadrant zoom display must actually magnify beyond 1:1 cropped viewport")
        reader:exitQuadrantZoom()
        assert(reader._zoom_scaled_bb == nil, "P1-7: Exiting quadrant zoom must free _zoom_scaled_bb")
        reader:onCloseWidget()

        api_client:close()
    end)

    bb:free()
    assert(ok_run, err_run)
end, debug.traceback)

HttpWorker.closeAll()
removeRecursive(tmp_dir)

if not ok_all then
    io.stderr:write("CP-K4 REAL DISPATCH FAILED:\n" .. tostring(err_all) .. "\n")
    os.exit(1)
end

print(string.format("CP-K4 REAL KOReader DISPATCH OK: %dx%d @ %d DPI (color=%s)",
    Screen:getWidth(), Screen:getHeight(), Screen:getDPI(), tostring(Device:hasColorScreen())))
