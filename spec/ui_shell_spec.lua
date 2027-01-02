-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Comprehensive offline unit tests for ui/setup_login_view.lua and ui/eink_shell.lua.

local lfs = require("lfs")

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

local function writeFile(path, content)
    local fh = assert(io.open(path, "wb"))
    fh:write(content)
    fh:close()
end

local function assertFocusLayoutNoEmptyRows(layout)
    assert.is_table(layout)
    assert.is_true(#layout >= 1)
    for r = 1, #layout do
        assert.is_table(layout[r])
        assert.is_true(#layout[r] >= 1)
        for c = 1, #layout[r] do
            assert.is_not_nil(layout[r][c])
        end
    end
end

local function makeMockUIManager()
    local mgr = {
        shown = {},
        closed = {},
        quit_codes = {},
        dirty_calls = {},
        scheduled = {},
        unscheduled = {},
    }
    function mgr:show(w)
        self.shown[#self.shown + 1] = w
    end
    function mgr:close(w)
        self.closed[#self.closed + 1] = w
    end
    function mgr:quit(code)
        self.quit_codes[#self.quit_codes + 1] = code
    end
    function mgr:setDirty(widget, mode, region)
        self.dirty_calls[#self.dirty_calls + 1] = {
            widget = widget,
            mode = mode,
            region = region,
        }
    end
    function mgr:scheduleIn(delay, cb)
        self.scheduled[#self.scheduled + 1] = {
            delay = delay,
            cb = cb,
            cancelled = false,
            fired = false,
        }
    end
    function mgr:unschedule(cb)
        self.unscheduled[#self.unscheduled + 1] = cb
        for i = 1, #self.scheduled do
            if self.scheduled[i].cb == cb then
                self.scheduled[i].cancelled = true
            end
        end
    end
    function mgr:runAllScheduled()
        local snapshot = {}
        for i = 1, #self.scheduled do
            local entry = self.scheduled[i]
            if not entry.cancelled and not entry.fired then
                snapshot[#snapshot + 1] = entry
            end
        end
        for i = 1, #snapshot do
            if not snapshot[i].cancelled and not snapshot[i].fired then
                snapshot[i].fired = true
                snapshot[i].cb()
            end
        end
    end
    function mgr:preventStandby() end
    function mgr:allowStandby() end
    return mgr
end

local function makeMockNetworkMgr(connected)
    local nm = {
        connected = connected == true,
        run_when_connected_calls = 0,
        run_when_online_calls = 0,
    }
    function nm:isConnected()
        return self.connected
    end
    function nm:runWhenConnected(cb)
        self.run_when_connected_calls = self.run_when_connected_calls + 1
        self.connected = true
        return cb()
    end
    function nm:runWhenOnline(_cb)
        self.run_when_online_calls = self.run_when_online_calls + 1
        error("FORBIDDEN: NetworkMgr:runWhenOnline must NEVER be called (§1.3)")
    end
    return nm
end

local function makeMockScreen(w, h, dpi)
    return {
        getWidth = function()
            return w or 1072
        end,
        getHeight = function()
            return h or 1448
        end,
        getDPI = function()
            return dpi or 300
        end,
    }
end

local function makeMockDevice(has_keys, screen)
    return {
        model = "KoboLibra2",
        screen = screen or makeMockScreen(1072, 1448, 300),
        hasKeys = function()
            return has_keys ~= false
        end,
        isKobo = function()
            return true
        end,
    }
end

local function makeFakeBlitbuffer(id, freed_list)
    local bb = {
        id = id,
        freed = false,
    }
    function bb:free()
        self.freed = true
        if freed_list then
            freed_list[#freed_list + 1] = self.id
        end
    end
    return bb
end

describe("Wave K-2 SetupLoginView & EinkShell", function()
    local tmp_dir
    local storage_opts
    local Storage
    local UsbAuth
    local Launcher
    local HttpWorker
    local ApiClient
    local SetupLoginView
    local EinkShell
    local saved_preload = {}
    local saved_loaded = {}
    local saved_reader_settings

    local RELOAD_MODS = {
        "storage",
        "usb_auth",
        "launcher",
        "http_worker",
        "api_client",
        "ui/setup_login_view",
        "ui/eink_shell",
    }

    before_each(function()
        tmp_dir = makeTempDir("ma_ui_shell")
        assert(lfs.mkdir(tmp_dir .. "/data"))
        assert(lfs.mkdir(tmp_dir .. "/settings"))
        assert(lfs.mkdir(tmp_dir .. "/plugin"))

        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
            export_roots = {},
        }

        saved_reader_settings = _G.G_reader_settings
        _G.G_reader_settings = {
            readSetting = function(_self, key)
                if key == "device_id" then
                    return "kobo-test-dev"
                end
                return nil
            end,
        }

        saved_preload["gettext"] = package.preload["gettext"]
        saved_loaded["gettext"] = package.loaded["gettext"]
        package.loaded["gettext"] = nil
        package.preload["gettext"] = function()
            return function(s)
                return s
            end
        end

        for _, name in ipairs(RELOAD_MODS) do
            saved_loaded[name] = package.loaded[name]
            package.loaded[name] = nil
        end

        Storage = require("storage")
        UsbAuth = require("usb_auth")
        Launcher = require("launcher")
        HttpWorker = require("http_worker")
        ApiClient = require("api_client")
        SetupLoginView = require("ui/setup_login_view")
        EinkShell = require("ui/eink_shell")
        Launcher.resetState()
    end)

    after_each(function()
        if HttpWorker and HttpWorker.closeAll then
            pcall(HttpWorker.closeAll)
        end
        if Launcher and Launcher.resetState then
            Launcher.resetState()
        end
        _G.G_reader_settings = saved_reader_settings
        package.preload["gettext"] = saved_preload["gettext"]
        package.loaded["gettext"] = saved_loaded["gettext"]
        for _, name in ipairs(RELOAD_MODS) do
            package.loaded[name] = saved_loaded[name]
        end
        removeRecursive(tmp_dir)
    end)

    -- ========================================================================
    -- 1. SetupLoginView Tests
    -- ========================================================================

    describe("SetupLoginView", function()
        it("reports plain-Chinese UTF-16 error and imports valid UTF-8 mangaalpha.txt cleanly", function()
            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(false)
            local pool = HttpWorker.Pool.new({
                transport = function(_req, cbs)
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local authed = nil
            local view = SetupLoginView:new{
                plugin_dir = tmp_dir .. "/plugin",
                storage = Storage,
                storage_opts = storage_opts,
                usb_auth = UsbAuth,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                on_authenticated = function(auth)
                    authed = auth
                end,
            }

            -- UTF-16 LE BOM file must fail with user-friendly Chinese hint and NOT be burned.
            local pair_file = tmp_dir .. "/plugin/mangaalpha.txt"
            writeFile(pair_file, "\255\254h\0t\0t\0p\0")
            local bad_res, bad_msg = view:scanUsbAuth({ roots = { tmp_dir .. "/plugin" } })
            assert.is_false(bad_res.imported)
            assert.are.equal("utf16_unsupported", bad_res.error)
            assert.is_truthy(bad_msg:find("UTF-16", 1, true))
            assert.is_truthy(bad_msg:find("UTF-8", 1, true))
            assert.is_nil(authed)
            assert.is_not_nil(lfs.attributes(pair_file))

            -- Valid UTF-8 file imports atomically, burns plaintext, syncs ApiClient, fires callback.
            writeFile(pair_file, "https://nas.example.internal:8443/\nfk115_demo_01\ninsecure_tls=1\n")
            local ok_res = view:scanUsbAuth({ roots = { tmp_dir .. "/plugin" } })
            assert.is_true(ok_res.imported)
            assert.is_true(ok_res.removed)
            assert.is_nil(lfs.attributes(pair_file))
            assert.is_table(authed)
            assert.are.equal("https://nas.example.internal:8443", authed.server_url)
            assert.are.equal("fk115_demo_01", authed.api_key)
            assert.is_true(authed.insecure_tls)
            assert.are.equal("https://nas.example.internal:8443", api_client.server_url)
            assert.are.equal("fk115_demo_01", api_client.api_key)
            assert.is_true(api_client.insecure_tls)

            -- USB import never triggers network wakeup.
            assert.are.equal(0, net_mgr.run_when_connected_calls)
            assert.are.equal(0, net_mgr.run_when_online_calls)
            assertFocusLayoutNoEmptyRows(view:getFocusLayout())
        end)

        it("submits password login via runWhenConnected, mints key, saves atomically, and clears memory password", function()
            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(false)
            local seen_urls = {}
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    seen_urls[#seen_urls + 1] = req.method .. " " .. req.url
                    if req.url:match("/admin/api/auth/login$") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = { ["Set-Cookie"] = "ma_session=sess123; Path=/; HttpOnly" },
                            body = '{"username":"reader","isAdmin":true}',
                        })
                        return
                    end
                    if req.url:match("/admin/api/auth/api%-keys$") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"key":"fk115_minted_01","record":{"id":"k1"}}',
                        })
                        return
                    end
                    if req.url:match("/admin/api/auth/logout$") then
                        cbs.on_done({ ok = true, status = 204, headers = {}, body = "" })
                        return
                    end
                    cbs.on_done({ ok = false, status = 404, headers = {}, body = "{}" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local authed = nil
            local cb_ok = nil
            local view = SetupLoginView:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                on_authenticated = function(auth)
                    authed = auth
                end,
            }
            view.password = "super-secret-pass"

            view:submitPasswordLogin(
                "https://nas.example.internal:8443/",
                "reader",
                "super-secret-pass",
                true,
                function(ok)
                    cb_ok = ok
                end
            )

            assert.is_true(cb_ok)
            assert.are.equal("", view.password)
            assert.are.equal(1, net_mgr.run_when_connected_calls)
            assert.are.equal(0, net_mgr.run_when_online_calls)
            assert.is_table(authed)
            assert.are.equal("https://nas.example.internal:8443", authed.server_url)
            assert.are.equal("fk115_minted_01", authed.api_key)
            assert.is_true(authed.insecure_tls)

            local persisted = Storage.loadConfig(storage_opts)
            assert.are.equal("https://nas.example.internal:8443", persisted.auth.server_url)
            assert.are.equal("fk115_minted_01", persisted.auth.api_key)
            assert.is_true(persisted.auth.insecure_tls)
            assert.are.equal("fk115_minted_01", api_client.api_key)
            assert.are.equal(3, #seen_urls)
        end)

        it("verifies manual API Key via checkAuthStatus before saving atomically", function()
            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local allow_auth = false
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/admin/api/auth/status$") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = allow_auth
                                and '{"claimed":true,"authenticated":true,"username":"reader","isAdmin":false}'
                                or '{"claimed":true,"authenticated":false}',
                        })
                        return
                    end
                    cbs.on_done({ ok = false, status = 404, headers = {}, body = "{}" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local authed = nil
            local view = SetupLoginView:new{
                auth_mode = "apikey",
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                direct_launch = true,
                on_authenticated = function(auth)
                    authed = auth
                end,
            }
            assertFocusLayoutNoEmptyRows(view:getFocusLayout())

            -- Unauthenticated response must NOT persist credentials.
            local fail_ok, fail_err
            view:submitApiKeyLogin("http://192.168.1.10:8080", "fk115_manual_01", false, function(ok, err)
                fail_ok, fail_err = ok, err
            end)
            assert.is_false(fail_ok)
            assert.are.equal("unauthenticated", fail_err)
            assert.is_nil(authed)
            assert.are.equal("", Storage.loadConfig(storage_opts).auth.api_key)

            -- Verified response persists via Storage.saveAuth and invokes on_authenticated.
            allow_auth = true
            local pass_ok
            view:submitApiKeyLogin("http://192.168.1.10:8080/", "fk115_manual_01", false, function(ok)
                pass_ok = ok
            end)
            assert.is_true(pass_ok)
            assert.is_table(authed)
            assert.are.equal("http://192.168.1.10:8080", authed.server_url)
            assert.are.equal("fk115_manual_01", authed.api_key)
            assert.are.equal("fk115_manual_01", Storage.loadConfig(storage_opts).auth.api_key)
            assert.are.equal(0, net_mgr.run_when_online_calls)
        end)
    end)

    -- ========================================================================
    -- 2. EinkShell 0ms Offline Opening & Setup Transition
    -- ========================================================================

    describe("EinkShell 0ms offline-first opening", function()
        it("opens SetupLoginView immediately when unauthenticated without blocking on network", function()
            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(false)
            local pool = HttpWorker.Pool.new({
                transport = function(_req, cbs)
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"content":[],"totalPages":1}' })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local shell = EinkShell.open({
                plugin_dir = tmp_dir .. "/plugin",
                storage = Storage,
                storage_opts = storage_opts,
                usb_auth = UsbAuth,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
            })

            assert.are.equal("setup", shell.mode)
            assert.is_not_nil(shell.setup_view)
            assert.are.equal(0, net_mgr.run_when_connected_calls)
            assert.are.equal(0, net_mgr.run_when_online_calls)
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())

            -- Authenticating via SetupLoginView transitions directly into shelf mode (still offline-safe).
            writeFile(tmp_dir .. "/plugin/mangaalpha.txt", "http://192.168.1.10:8080\nfk115_demo_01\n")
            shell.setup_view:scanUsbAuth({ roots = { tmp_dir .. "/plugin" } })
            assert.are.equal("shelf", shell.mode)
            assert.is_true(shell.is_offline)
            assert.is_not_nil(shell.offline_banner)
            assert.are.equal(0, net_mgr.run_when_connected_calls)
            assert.are.equal(0, net_mgr.run_when_online_calls)
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())
        end)

        it("opens 4-stage shelf in 0ms offline with banner and offline_shelf_provider hook (no local book scan)", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(false)
            local requests = {}
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    requests[#requests + 1] = req
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = '[{"id":"lib-1","name":"日漫"}]' })
                        return
                    end
                    cbs.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = '{"content":[{"id":"s-online-1","name":"在线系列"}],"totalPages":1,"totalElements":1}',
                    })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local provider_calls = 0
            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                offline_shelf_provider = function(ctx)
                    provider_calls = provider_calls + 1
                    assert.are.equal("home", ctx.tab)
                    return {
                        {
                            id = "bk-offline-1",
                            kind = "book",
                            title = "已缓存单卷",
                            local_state = "downloaded",
                        },
                    }
                end,
            }

            assert.are.equal("shelf", shell.mode)
            assert.is_true(shell.is_offline)
            assert.is_not_nil(shell.offline_banner)
            assert.is_truthy(shell.offline_banner.text:find("未连接网络", 1, true))
            assert.are.equal(0, net_mgr.run_when_connected_calls)
            assert.are.equal(0, net_mgr.run_when_online_calls)
            assert.are.equal(0, #requests)
            assert.are.equal(1, provider_calls)
            assert.are.equal(1, #shell.items)
            assert.are.equal("downloaded", shell.items[1].local_state)
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())

            -- Tapping offline banner wakes Wi-Fi via runWhenConnected and refreshes online shelf.
            shell.offline_banner.callback()
            assert.are.equal(1, net_mgr.run_when_connected_calls)
            assert.are.equal(0, net_mgr.run_when_online_calls)
            assert.is_false(shell.is_offline)
            assert.is_nil(shell.offline_banner)
            assert.are.equal("s-online-1", shell.items[1].id)
            assert.are.equal("none", shell.items[1].local_state)
        end)
    end)

    -- ========================================================================
    -- 3. 6-Tab Routing, Pagination, Filters, Search & Drill-Down
    -- ========================================================================

    describe("EinkShell 6-Tab API routing and pagination", function()
        it("exposes exact locked Tab/Mode/Sort constants and maps all 6 Tabs with size = cols * rows and 0-based page", function()
            assert.are.same({ "home", "library", "collections", "readlists", "history", "settings" }, EinkShell.TABS)
            assert.are.same({
                home = "首页",
                library = "书库",
                collections = "收藏",
                readlists = "列表",
                history = "历史",
                settings = "设置",
            }, EinkShell.TAB_LABELS)
            assert.are.same({ "recent", "continue" }, EinkShell.HOME_MODES)
            assert.are.same({
                { key = "lastModifiedDate,desc", label = "最近更新" },
                { key = "createdDate,desc", label = "最新入库" },
                { key = "metadata.titleSort,asc", label = "标题" },
                { key = "bgmRank,asc", label = "Bangumi 排名" },
            }, EinkShell.SORT_OPTIONS)

            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local recorded = {}

            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    recorded[#recorded + 1] = req
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '[{"id":"lib-jp","name":"日漫库"},{"id":"lib-en","name":"美漫库"}]',
                        })
                        return
                    end
                    if req.url:match("/api/v1/collections/col%-9/series") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"ser-col-1","name":"收藏内系列"}],"totalPages":2,"totalElements":10}',
                        })
                        return
                    end
                    if req.url:match("/api/v1/collections") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"col-9","name":"精选收藏","seriesIds":["ser-col-1"]}],"totalPages":2,"totalElements":10}',
                        })
                        return
                    end
                    if req.url:match("/api/v1/readlists/rl%-7/books") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '[{"id":"bk-rl-1","name":"列表分卷 1","local_state":"cached"}]',
                        })
                        return
                    end
                    if req.url:match("/api/v1/readlists") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"rl-7","name":"周末补番","bookIds":["bk-rl-1"]}],"totalPages":1,"totalElements":1}',
                        })
                        return
                    end
                    if req.url:match("/api/v1/books%?") then
                        local books_body = '{"content":[{"id":"bk-1","name":"第一卷",'
                            .. '"readProgress":{"page":12,"completed":false}}],"totalPages":3,"totalElements":20}'
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = books_body,
                        })
                        return
                    end
                    if req.url:match("/admin/api/bookshelf/series") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"ser-1","name":"测试漫画","booksCount":5}],"totalPages":4,"totalElements":30}',
                        })
                        return
                    end
                    -- Ignore cover thumbnail calls in this test
                    cbs.on_done({ ok = false, status = 404, headers = {}, body = "" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local custom_widgets = {
                computeGridLayout = function()
                    return {
                        cols = 4,
                        rows = 2,
                        page_size = 8,
                        card_w = 240,
                        card_h = 340,
                        cover_w = 240,
                        cover_h = 280,
                        title_h = 60,
                        gap_x = 12,
                        gap_y = 12,
                        pad_x = 16,
                        pad_y = 10,
                    }
                end,
            }

            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                widgets = custom_widgets,
            }

            local function lastApiRequest()
                for i = #recorded, 1, -1 do
                    if not recorded[i].url:match("/thumbnail") then
                        return recorded[i]
                    end
                end
                return nil
            end

            -- 1. Home -> recent (default): page=0, size=8 (4*2), sort=createdDate,desc
            assert.are.equal(8, shell.grid_layout.page_size)
            local req_recent = lastApiRequest()
            assert.is_truthy(req_recent.url:find("/admin/api/bookshelf/series?", 1, true))
            assert.is_truthy(req_recent.url:find("page=0", 1, true))
            assert.is_truthy(req_recent.url:find("size=8", 1, true))
            assert.is_truthy(req_recent.url:find("sort=createdDate,desc", 1, true))
            assert.are.equal(2, #shell.libraries)

            -- Hardware PgFwd / PgBack pagination maps ui_page 2 -> page=1, ui_page 1 -> page=0.
            shell:onNextPage()
            assert.are.equal(2, shell.ui_page)
            assert.is_truthy(lastApiRequest().url:find("page=1", 1, true))
            shell:jumpToPage(4)
            assert.are.equal(4, shell.ui_page)
            assert.is_truthy(lastApiRequest().url:find("page=3", 1, true))
            shell:onPrevPage()
            assert.are.equal(3, shell.ui_page)
            assert.is_truthy(lastApiRequest().url:find("page=2", 1, true))

            -- 2. Home -> continue
            shell:setHomeMode("continue")
            local req_cont = lastApiRequest()
            assert.is_truthy(req_cont.url:find("/api/v1/books?", 1, true))
            assert.is_truthy(req_cont.url:find("read_status=IN_PROGRESS", 1, true))
            assert.is_truthy(req_cont.url:find("sort=readDate,desc", 1, true))
            assert.is_truthy(req_cont.url:find("page=0", 1, true))
            assert.is_truthy(req_cont.url:find("size=8", 1, true))
            assert.are.equal("book", shell.items[1].kind)
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())

            -- 3. Library -> 4 sorts + library_id + merge_bangumi + search + clearSearch
            shell:switchTab("library")
            for _, opt in ipairs(EinkShell.SORT_OPTIONS) do
                shell:setSortKey(opt.key)
                local req_sort = lastApiRequest()
                assert.is_truthy(req_sort.url:find("/admin/api/bookshelf/series?", 1, true))
                assert.is_truthy(req_sort.url:find("sort=" .. opt.key, 1, true))
                assert.is_truthy(req_sort.url:find("size=8", 1, true))
            end

            shell:setLibraryFilter("lib-jp")
            assert.is_truthy(lastApiRequest().url:find("library_id=lib%-jp"))
            shell:toggleMergeBangumi(true)
            assert.is_truthy(lastApiRequest().url:find("merge_bangumi=1", 1, true))
            shell:applySearch("海贼")
            assert.is_truthy(lastApiRequest().url:find("search=", 1, true))
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())
            shell:clearSearch()
            assert.is_nil(lastApiRequest().url:find("search=", 1, true))

            -- 4. Collections L1 -> drill into L2 -> return to L1 preserving page
            shell:switchTab("collections")
            assert.is_truthy(lastApiRequest().url:find("/api/v1/collections?", 1, true))
            assert.are.equal("collection", shell.items[1].kind)
            assert.are.equal("series", shell.items[1].thumbnail_kind)
            assert.are.equal("ser-col-1", shell.items[1].thumbnail_id)
            shell:nextPage()
            assert.are.equal(2, shell.ui_page)

            shell:openCollection(shell.items[1])
            assert.is_not_nil(shell.active_collection)
            local req_col_l2 = lastApiRequest()
            assert.is_truthy(req_col_l2.url:find("/api/v1/collections/col%-9/series?"))
            assert.is_truthy(req_col_l2.url:find("page=0", 1, true))
            assert.is_truthy(req_col_l2.url:find("size=8", 1, true))
            assert.are.equal("series", shell.items[1].kind)
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())

            -- Back key in L2 pops back to L1 page 2 without exiting shell.
            shell:onBack()
            assert.is_nil(shell.active_collection)
            assert.are.equal(2, shell.ui_page)
            assert.is_false(shell._exited)

            -- 5. ReadLists L1 -> drill into L2 (plain-array response + local_state passthrough) -> back to L1
            shell:switchTab("readlists")
            assert.is_truthy(lastApiRequest().url:find("/api/v1/readlists?", 1, true))
            assert.are.equal("readlist", shell.items[1].kind)
            assert.are.equal("book", shell.items[1].thumbnail_kind)
            assert.are.equal("bk-rl-1", shell.items[1].thumbnail_id)

            shell:openReadList(shell.items[1])
            assert.is_not_nil(shell.active_readlist)
            local req_rl_l2 = lastApiRequest()
            assert.is_truthy(req_rl_l2.url:find("/api/v1/readlists/rl%-7/books?"))
            assert.are.equal("book", shell.items[1].kind)
            assert.are.equal("cached", shell.items[1].local_state)
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())

            shell:leaveReadList()
            assert.is_nil(shell.active_readlist)

            -- 6. History tab
            shell:switchTab("history")
            local req_hist = lastApiRequest()
            assert.is_truthy(req_hist.url:find("/api/v1/books?", 1, true))
            assert.is_truthy(req_hist.url:find("read_status=IN_PROGRESS", 1, true))
            assert.is_truthy(req_hist.url:find("read_status=READ", 1, true))
            assert.is_truthy(req_hist.url:find("sort=readDate,desc", 1, true))
            assert.is_truthy(req_hist.url:find("size=8", 1, true))
            assertFocusLayoutNoEmptyRows(shell:getFocusLayout())
        end)
    end)

    -- ========================================================================
    -- 4. Cover Cache, Cancellation, Generation Guard, 503 Retry & Full Refresh
    -- ========================================================================

    describe("EinkShell cover pipeline, Blitbuffer cleanup, and periodic full refresh", function()
        it("caches covers under cache/covers/, cancels stale tasks, ignores late callbacks, and frees Blitbuffers", function()
            local cfg = Storage.loadConfig(storage_opts)
            cfg.auth = {
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }
            local dev_node = Storage.ensureDeviceNode(cfg, "kobo-test-dev")
            dev_node.device_prefs.shelf_full_refresh_every = 3
            assert.is_true(Storage.saveConfig(cfg, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local pending_cover_jobs = {}
            local cancelled_jobs = {}
            local cover_reqs = {}

            local pool = HttpWorker.Pool.new({
                max_workers = 4,
                transport = function(req, cbs)
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
                        return
                    end
                    if req.url:match("/admin/api/bookshelf/series") then
                        local page_num = tonumber(req.url:match("page=(%d+)")) or 0
                        local sid = "ser-p" .. tostring(page_num)
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = string.format(
                                '{"content":[{"id":"%s","name":"系列 %d"}],"totalPages":5,"totalElements":45}',
                                sid,
                                page_num
                            ),
                        })
                        return
                    end
                    if req.url:match("/thumbnail") then
                        cover_reqs[#cover_reqs + 1] = req
                        local job_rec = {
                            req = req,
                            cbs = cbs,
                            cancelled = false,
                        }
                        pending_cover_jobs[#pending_cover_jobs + 1] = job_rec
                        return {
                            cancel = function()
                                job_rec.cancelled = true
                                cancelled_jobs[#cancelled_jobs + 1] = req.url
                            end,
                        }
                    end
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local decoded_paths = {}
            local freed_bbs = {}
            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                decode_cover_fn = function(cache_path, item)
                    decoded_paths[#decoded_paths + 1] = cache_path
                    return makeFakeBlitbuffer(item.id, freed_bbs)
                end,
            }

            -- Page 1 cover request must target hidden cache/covers/ (never /tmp/cover*) in prefetch lane.
            assert.are.equal(1, #cover_reqs)
            local first_req = cover_reqs[1]
            assert.are.equal(HttpWorker.LANE_PREFETCH, first_req.lane)
            assert.is_truthy(first_req.sink_path:find(storage_opts.data_dir .. "/mangaalpha/cache/covers/", 1, true) == 1)
            for hk in pairs(first_req.headers or {}) do
                local lh = hk:lower()
                assert.are_not.equal("origin", lh)
                assert.are_not.equal("referer", lh)
                assert.are_not.equal("sec-fetch-site", lh)
            end

            -- Deliver page 1 cover -> writes to hidden cache, decodes bb, coalesces dirty refresh.
            local job1 = pending_cover_jobs[1]
            job1.cbs.on_done({ ok = true, status = 200, headers = {}, body = "\255\216\255\217FAKEJPEG" })
            assert.are.equal(1, #decoded_paths)
            assert.is_not_nil(lfs.attributes(first_req.sink_path))
            ui_mgr:runAllScheduled()

            -- Turn to page 2 -> frees page 1 Blitbuffer and enqueues page 2 cover.
            assert.is_true(shell:nextPage())
            assert.are.same({ "ser-p0" }, freed_bbs)
            assert.are.equal(1, shell.page_turn_count)
            assert.are.equal("ui", shell.last_refresh_mode)
            assert.are.equal(2, #pending_cover_jobs)

            -- Immediately turn to page 3 BEFORE page 2 cover finishes -> MUST cancel page 2 cover task!
            local job2 = pending_cover_jobs[2]
            assert.is_true(shell:nextPage())
            assert.is_true(job2.cancelled)
            assert.are.equal(1, #cancelled_jobs)
            assert.are.equal(2, shell.page_turn_count)
            assert.are.equal("ui", shell.last_refresh_mode)

            -- Simulate a late callback from stale page 2 cover -> MUST be ignored (no decode!).
            local decoded_before_late = #decoded_paths
            job2.cbs.on_done({ ok = true, status = 200, headers = {}, body = "\255\216\255\217LATE" })
            assert.are.equal(decoded_before_late, #decoded_paths)

            -- Turn 3 triggers shelf_full_refresh_every = 3 -> MUST emit "full" refresh!
            assert.is_true(shell:nextPage())
            assert.are.equal(3, shell.page_turn_count)
            assert.are.equal("full", shell.last_refresh_mode)
            local saw_full = false
            for _, d in ipairs(ui_mgr.dirty_calls) do
                if d.mode == "full" then
                    saw_full = true
                    break
                end
            end
            assert.is_true(saw_full)
        end)

        it("keeps placeholder and performs bounded retries on HTTP 503 and empty cover responses", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local cover_attempts = 0

            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
                        return
                    end
                    if req.url:match("/admin/api/bookshelf/series") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"ser-503","name":"延迟封面"}],"totalPages":1,"totalElements":1}',
                        })
                        return
                    end
                    if req.url:match("/thumbnail") then
                        cover_attempts = cover_attempts + 1
                        if cover_attempts == 1 then
                            cbs.on_done({ ok = false, status = 503, headers = {}, body = "" })
                        elseif cover_attempts == 2 then
                            cbs.on_done({ ok = true, status = 200, headers = {}, body = "" })
                        else
                            cbs.on_done({ ok = false, status = 503, headers = {}, body = "" })
                        end
                        return
                    end
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local decode_calls = 0
            local _shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                cover_retry_max = 2,
                decode_cover_fn = function()
                    decode_calls = decode_calls + 1
                    return makeFakeBlitbuffer("ser-503")
                end,
            }

            assert.are.equal(1, cover_attempts)
            assert.are.equal(0, decode_calls)

            -- Run scheduled retry 1 (returns empty body -> schedules retry 2).
            ui_mgr:runAllScheduled()
            assert.are.equal(2, cover_attempts)
            assert.are.equal(0, decode_calls)

            -- Run scheduled retry 2 (returns 503 -> hits max retries = 2, stops retrying!).
            ui_mgr:runAllScheduled()
            assert.are.equal(3, cover_attempts)
            ui_mgr:runAllScheduled()
            assert.are.equal(3, cover_attempts)
            assert.are.equal(0, decode_calls)
            assert.is_not_nil(_shell)
        end)
    end)

    -- ========================================================================
    -- 5. DetailView, SettingsView, Book Handoff & Direct-Launch Exit Routing
    -- ========================================================================

    describe("EinkShell sub-view routing and exit semantics", function()
        it("routes series to DetailView, books to on_open_book, and handles direct-launch quit_host vs return_fm", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
                        return
                    end
                    if req.url:match("/admin/api/bookshelf/series") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"ser-42","name":"钢之炼金术师"}],"totalPages":1,"totalElements":1}',
                        })
                        return
                    end
                    if req.url:match("/api/v1/books") then
                        local book_body = '{"content":[{"id":"bk-88","name":"第 1 卷",'
                            .. '"local_state":"downloaded"}],"totalPages":1,"totalElements":1}'
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = book_body,
                        })
                        return
                    end
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = "\255\216\255\217JPG" })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local opened_details = {}
            local mock_detail_view = {
                new = function(_self, opts)
                    opened_details[#opened_details + 1] = opts
                    return { _kind = "MockDetailView", opts = opts }
                end,
            }

            local opened_settings = {}
            local mock_settings_view = {
                new = function(_self, opts)
                    opened_settings[#opened_settings + 1] = opts
                    return { _kind = "MockSettingsView", opts = opts }
                end,
            }

            local opened_books = {}
            local freed_bbs = {}

            -- Case A: Direct launch active -> default exit resolves to quit_host and calls UIManager:quit(0).
            Launcher.state.direct_launch = true
            local shell_a = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                direct_launch = true,
                detail_view = mock_detail_view,
                settings_view = mock_settings_view,
                decode_cover_fn = function(_p, item)
                    return makeFakeBlitbuffer(item.id, freed_bbs)
                end,
                on_open_book = function(book, ctx)
                    opened_books[#opened_books + 1] = { book = book, ctx = ctx }
                end,
            }

            -- Selecting a series item opens DetailView.
            shell_a:_onGridItemSelect(shell_a.items[1])
            assert.are.equal(1, #opened_details)
            assert.are.equal("ser-42", opened_details[1].series_id)

            -- Switch to Continue Reading (books) and select book -> calls on_open_book with local_state intact.
            shell_a:setHomeMode("continue")
            assert.are.equal("downloaded", shell_a.items[1].local_state)
            shell_a:_onGridItemSelect(shell_a.items[1])
            assert.are.equal(1, #opened_books)
            assert.are.equal("bk-88", opened_books[1].book.id)
            assert.are.equal("downloaded", opened_books[1].ctx.item.local_state)

            -- SettingsView wiring check.
            shell_a:openSettings()
            assert.are.equal(1, #opened_settings)
            assert.is_function(opened_settings[1].on_display_changed)
            assert.is_function(opened_settings[1].on_cache_cleared)
            assert.is_function(opened_settings[1].on_switch_server)
            assert.is_function(opened_settings[1].on_exit_to_koreader)

            local action_a = shell_a:exitBookshelf()
            assert.are.equal("quit_host", action_a)
            assert.are.same({ 0 }, ui_mgr.quit_codes)
            -- All Blitbuffers allocated during session must have been freed.
            assert.is_true(#freed_bbs >= 2)

            -- Case B: Direct launch active + switch_to_koreader -> returns return_fm and NEVER calls quit(0).
            local ui_mgr_b = makeMockUIManager()
            Launcher.state.direct_launch = true
            local shell_b = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr_b,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                direct_launch = true,
                settings_view = mock_settings_view,
            }
            shell_b:openSettings()
            opened_settings[#opened_settings].on_exit_to_koreader()
            assert.are.equal("return_fm", shell_b._last_exit_action)
            assert.are.same({}, ui_mgr_b.quit_codes)
            assert.is_false(Launcher.isDirectLaunch())
        end)

        it("handles blank taps safely, closes onShowingReader, closes FM before quit, and pulls cloud settings once", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local freed_bbs = {}
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
                    elseif req.url:match("/admin/api/bookshelf/series") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"ser-r1","name":"测试漫画"}],"totalPages":1,"totalElements":1}',
                        })
                    elseif req.url:match("/thumbnail") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "\255\216\255\217JPG" })
                    else
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                    end
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local cloud_pulls = 0
            local mock_reader_settings = {
                new = function(_opts)
                    return {
                        pullFromCloud = function(_self, cb)
                            cloud_pulls = cloud_pulls + 1
                            if type(cb) == "function" then
                                cb(true, {})
                            end
                        end,
                    }
                end,
            }

            -- Emulate KOReader InputContainer:onGesture(ev) walking self._ordered_touch_zones & ges_events
            local function simulateBlankGesture(widget)
                assert.is_table(widget._ordered_touch_zones)
                assert.is_table(widget.ges_events)
                for _, tzone in ipairs(widget._ordered_touch_zones) do
                    if tzone.gs_range then
                        tzone.gs_range:match({ ges = "tap", pos = { x = 999, y = 999 } })
                    end
                end
            end

            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                reader_settings_class = mock_reader_settings,
                decode_cover_fn = function(_p, item)
                    return makeFakeBlitbuffer(item.id, freed_bbs)
                end,
            }

            -- 1. Blank-area touch zone table is initialized (no ipairs(nil) crash)
            assert.has_no.errors(function()
                simulateBlankGesture(shell)
            end)

            -- 2. Online entry triggers ReaderSettings:pullFromCloud() once per session
            assert.are.equal(1, cloud_pulls)
            shell:onNetworkConnected()
            assert.are.equal(1, cloud_pulls)

            -- 3. onShowingReader releases covers and closes shell via UIManager
            assert.is_true(shell:onShowingReader())
            assert.are.same({ "ser-r1" }, freed_bbs)
            assert.are.equal(shell, ui_mgr.closed[#ui_mgr.closed])
            assert.is_true(shell._closed)

            -- 4. SetupLoginView initializes _ordered_touch_zones and survives blank tap
            local setup = SetupLoginView:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
            }
            assert.has_no.errors(function()
                simulateBlankGesture(setup)
            end)

            -- 5. Direct-launch exitBookshelf closes FileManager.instance cleanly before UIManager:quit(0)
            local order = {}
            local ui_mgr_quit = makeMockUIManager()
            local orig_quit = ui_mgr_quit.quit
            function ui_mgr_quit:quit(code)
                order[#order + 1] = "quit:" .. tostring(code)
                return orig_quit(self, code)
            end
            local mock_fm = {
                onClose = function()
                    order[#order + 1] = "fm_close"
                end,
            }
            Launcher.state.direct_launch = true
            local shell_q = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr_quit,
                network_mgr = makeMockNetworkMgr(false),
                device = makeMockDevice(true),
                direct_launch = true,
                file_manager_instance = mock_fm,
                reader_settings_class = mock_reader_settings,
            }
            -- Offline shell must NOT call pullFromCloud()
            assert.are.equal(1, cloud_pulls)
            assert.are.equal("quit_host", shell_q:exitBookshelf())
            assert.are.same({ "fm_close", "quit:0" }, order)
        end)
    end)

    -- ========================================================================
    -- 6. Top Status Bar, On-Demand Sub-Bars, 6-Tab Embedded Settings, State Memory & Keepalive
    -- ========================================================================

    describe("EinkShell status bar, on-demand sub-bars, 6-Tab embedded settings, and filter persistence", function()
        it("renders 24h/12h clock, Wi-Fi, optional battery, aligns minute timer, and cancels timers on suspend/exit", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
                        return
                    end
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"content":[],"totalPages":1}' })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local has_bat_colon_ok = false
            local charging = false
            local capacity = 86
            local dev_with_bat = {
                model = "KoboAuraONE",
                screen = makeMockScreen(1404, 1872, 300),
                hasKeys = function() return false end,
                hasBattery = function(self_d)
                    assert.is_table(self_d)
                    has_bat_colon_ok = true
                    return true
                end,
                getPowerDevice = function()
                    return {
                        getCapacity = function() return capacity end,
                        isCharging = function() return charging end,
                    }
                end,
            }

            local cur_time = { hour = 16, min = 30, sec = 25 }
            local clock_date = function(fmt)
                if fmt == "*t" then
                    return cur_time
                elseif fmt == "%S" then
                    return string.format("%02d", cur_time.sec)
                end
                return string.format("%02d:%02d", cur_time.hour, cur_time.min)
            end

            local keepalive_events = {}
            local mock_hw = {
                runWhenConnected = HttpWorker.runWhenConnected,
                LANE_PREFETCH = HttpWorker.LANE_PREFETCH,
                stripForbiddenHeaders = HttpWorker.stripForbiddenHeaders,
                createWifiKeepaliveController = function(opts)
                    keepalive_events[#keepalive_events + 1] = "create:" .. tostring(opts.enabled)
                    return {
                        setEnabled = function(_self, v)
                            keepalive_events[#keepalive_events + 1] = "enabled:" .. tostring(v)
                        end,
                        start = function()
                            keepalive_events[#keepalive_events + 1] = "start"
                        end,
                        stop = function()
                            keepalive_events[#keepalive_events + 1] = "stop"
                        end,
                    }
                end,
            }

            local shell_closed_calls = 0
            local lockscreen_restored_calls = 0
            local mock_plugin = {
                onShellClosed = function(_self, sh)
                    assert.is_table(sh)
                    shell_closed_calls = shell_closed_calls + 1
                end,
                restoreLockscreenCover = function()
                    lockscreen_restored_calls = lockscreen_restored_calls + 1
                end,
            }

            local shell = EinkShell:new{
                plugin = mock_plugin,
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = mock_hw,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = dev_with_bat,
                clock_date_fn = clock_date,
            }

            assert.is_true(has_bat_colon_ok)
            assert.is_not_nil(shell._status_bar)
            assert.are.equal("16:30", shell._status_bar.left_text)
            assert.are.equal("Wi-Fi · 86%", shell._status_bar.right_text)
            -- Next-minute alignment: 60 - 25 = 35s via UIManager:scheduleIn
            assert.is_true(shell._status_clock_scheduled)
            assert.are.equal(35, shell._status_clock_last_delay)
            assert.are.equal("create:true", keepalive_events[1])
            assert.are.equal("start", keepalive_events[#keepalive_events])

            -- Charging icon + 12-hour clock setting + offline text
            charging = true
            _G.G_reader_settings.isTrue = function(_self, k)
                return k == "twelve_hour_clock"
            end
            shell._status_bar:refreshTexts()
            assert.are.equal("04:30 PM", shell._status_bar.left_text)
            assert.are.equal("Wi-Fi · ⚡86%", shell._status_bar.right_text)

            net_mgr.connected = false
            shell._status_bar:refreshTexts()
            assert.are.equal("未联网 · ⚡86%", shell._status_bar.right_text)

            -- Suspend immediately cancels clock timer and stops Wi-Fi keepalive; resume restarts both.
            shell:onSuspend()
            assert.is_false(shell._status_clock_scheduled)
            assert.are.equal("stop", keepalive_events[#keepalive_events])
            assert.is_true(#ui_mgr.unscheduled >= 1)

            net_mgr.connected = true
            shell:onResume()
            assert.is_true(shell._status_clock_scheduled)
            assert.are.equal("start", keepalive_events[#keepalive_events])

            -- Exit stops clock timer & Wi-Fi keepalive and notifies plugin:onShellClosed(shell).
            shell:exitBookshelf()
            assert.is_false(shell._status_clock_scheduled)
            assert.are.equal("stop", keepalive_events[#keepalive_events])
            assert.are.equal(1, shell_closed_calls)

            -- Desktop/SDL environment (Device:hasBattery() == false) gracefully omits battery.
            _G.G_reader_settings.isTrue = nil
            local dev_no_bat = {
                model = "SDL",
                screen = makeMockScreen(1072, 1448, 300),
                hasKeys = function() return false end,
                hasBattery = function() return false end,
            }
            local sdl_shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = makeMockUIManager(),
                network_mgr = makeMockNetworkMgr(true),
                device = dev_no_bat,
                clock_date_fn = clock_date,
            }
            assert.are.equal("16:30", sdl_shell._status_bar.left_text)
            assert.are.equal("Wi-Fi", sdl_shell._status_bar.right_text)
            assert.are.equal(0, lockscreen_restored_calls)
        end)

        it("enforces on-demand sub-bars, embeds SettingsView in 6th Tab, routes search/exit, and persists 4 shelf states", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.168.1.10:8080",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local recorded_urls = {}
            local libs_json = '[{"id":"lib-a","name":"日漫"},{"id":"lib-b","name":"国漫"}]'
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    recorded_urls[#recorded_urls + 1] = req.url
                    if req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = libs_json })
                        return
                    end
                    if req.url:match("/api/v1/collections") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"col-1","name":"我的收藏"}],"totalPages":1,"totalElements":1}',
                        })
                        return
                    end
                    if req.url:match("/api/v1/readlists") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"rl-1","name":"必看清单"}],"totalPages":1,"totalElements":1}',
                        })
                        return
                    end
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"content":[],"totalPages":1}' })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local search_dialog_opts = nil
            local mock_modal = {
                showTextInputDialog = function(opts)
                    search_dialog_opts = opts
                    return opts
                end,
                showChoiceDialog = function(opts) return opts end,
                showJumpPageDialog = function(opts) return opts end,
                showConfirm = function(opts) return opts end,
            }

            local restore_calls = 0
            local closed_calls = 0
            local mock_plugin = {
                restoreLockscreenCover = function() restore_calls = restore_calls + 1 end,
                onShellClosed = function() closed_calls = closed_calls + 1 end,
            }

            local shell = EinkShell:new{
                plugin = mock_plugin,
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                modal_sheet = mock_modal,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
            }

            -- Bottom bar has 6 equal-width Tabs summing cleanly to screen width.
            assert.are.equal(6, #shell._tab_buttons)
            local total_tab_w = 0
            for i = 1, 6 do
                total_tab_w = total_tab_w + shell._tab_buttons[i]:getSize().w
            end
            assert.are.equal(1072, total_tab_w)

            -- Home tab has sub-bar with ONLY [最近添加] [继续阅读] (no 搜索/设置/退出 buttons).
            assert.is_not_nil(shell._sub_bar_widget)
            assert.are.equal(2, #shell._top_focus_row)
            for i = 1, #shell._top_focus_row do
                local txt = tostring(shell._top_focus_row[i].text or "")
                assert.is_nil(txt:find("搜索", 1, true))
                assert.is_nil(txt:find("设置", 1, true))
                assert.is_nil(txt:find("退出", 1, true))
            end

            -- Collections L1, ReadLists L1, History have NO sub-bar at all.
            shell:switchTab("collections")
            assert.is_nil(shell._sub_bar_widget)
            shell:openCollection({ id = "col-1", title = "我的收藏" })
            assert.is_not_nil(shell._sub_bar_widget)
            assert.are.equal("← 返回收藏", shell._top_focus_row[1].text)
            shell:leaveCollection()
            assert.is_nil(shell._sub_bar_widget)

            shell:switchTab("readlists")
            assert.is_nil(shell._sub_bar_widget)
            shell:openReadList({ id = "rl-1", title = "必看清单" })
            assert.is_not_nil(shell._sub_bar_widget)
            assert.are.equal("← 返回列表", shell._top_focus_row[1].text)
            shell:leaveReadList()
            assert.is_nil(shell._sub_bar_widget)

            shell:switchTab("history")
            assert.is_nil(shell._sub_bar_widget)

            -- Library tab sub-bar has NO search button when search_query is empty.
            shell:switchTab("library")
            assert.is_not_nil(shell._sub_bar_widget)
            assert.are.equal(3, #shell._top_focus_row)
            for i = 1, #shell._top_focus_row do
                assert.is_nil(tostring(shell._top_focus_row[i].text or ""):find("搜索", 1, true))
            end

            -- 4-state persistence: toggle/change all 4 shelf states -> persisted in device_prefs, never cfg.global!
            shell:setLibraryFilter("lib-a")
            shell:setSortKey("bgmRank,asc")
            shell:toggleMergeBangumi(true)
            shell:setHomeMode("continue")

            local persisted = Storage.loadConfig(storage_opts)
            local dp = persisted.devices["kobo-test-dev"].device_prefs
            assert.are.equal("lib-a", dp.selected_library_id)
            assert.are.equal("bgmRank,asc", dp.sort_key)
            assert.is_true(dp.merge_bangumi)
            assert.are.equal("continue", dp.home_mode)
            assert.is_nil(persisted.global.merge_bangumi)
            assert.is_nil(persisted.global.selected_library_id)
            assert.is_nil(persisted.global.sort_key)
            assert.is_nil(persisted.global.home_mode)

            -- Cold start of a fresh EinkShell restores all 4 states cleanly.
            local shell2 = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = makeMockUIManager(),
                network_mgr = net_mgr,
                device = makeMockDevice(true),
            }
            assert.are.equal("lib-a", shell2.selected_library_id)
            assert.are.equal("bgmRank,asc", shell2.sort_key)
            assert.is_true(shell2.merge_bangumi)
            assert.are.equal("continue", shell2.home_mode)

            -- If saved library no longer exists on server, loadLibraries gracefully falls back to nil (all).
            libs_json = '[{"id":"lib-b","name":"国漫"}]'
            local shell3 = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = makeMockUIManager(),
                network_mgr = net_mgr,
                device = makeMockDevice(true),
            }
            assert.is_nil(shell3.selected_library_id)
            assert.are.equal("", Storage.loadConfig(storage_opts).devices["kobo-test-dev"].device_prefs.selected_library_id)

            -- Switch to 6th Tab ("settings"): embeds SettingsView with top [搜索漫画] + [退出 MangaAlpha].
            assert.is_true(shell:switchTab("settings"))
            assert.is_nil(shell._sub_bar_widget)
            assert.is_not_nil(shell._embedded_settings)
            assert.is_true(shell._embedded_settings.embedded)
            assert.is_not_nil(shell._embedded_settings._search_action_button)
            assert.is_not_nil(shell._embedded_settings._exit_app_button)
            local focus_rows = shell:getFocusLayout()
            assertFocusLayoutNoEmptyRows(focus_rows)
            -- Top row is StatusBarWidget search capsule; row 2 is SettingsView action row; bottom row is 6-Tab bar.
            assert.are.equal(shell.search_button, focus_rows[1][1])
            assert.are.equal(shell._embedded_settings._search_action_button, focus_rows[2][1])
            assert.are.equal(shell._embedded_settings._exit_app_button, focus_rows[2][2])
            assert.are.equal(6, #focus_rows[#focus_rows])

            -- Toggling lockscreen_manga_cover = false inside embedded SettingsView notifies plugin:restoreLockscreenCover().
            shell._embedded_settings:setDevicePref("lockscreen_manga_cover", false)
            assert.are.equal(1, restore_calls)

            -- Clicking [搜索漫画] in embedded SettingsView opens search dialog and confirming jumps to Library with query!
            shell._embedded_settings._search_action_button.callback()
            assert.is_table(search_dialog_opts)
            search_dialog_opts.on_confirm("孤独摇滚")
            assert.are.equal("library", shell.active_tab)
            assert.are.equal("孤独摇滚", shell.search_query)
            assert.is_truthy(recorded_urls[#recorded_urls]:find("search=", 1, true))
            -- Library sub-bar now displays clear-search chip on the right.
            local saw_clear = false
            for i = 1, #shell._top_focus_row do
                if tostring(shell._top_focus_row[i].text or ""):find("清除搜索", 1, true) then
                    saw_clear = true
                end
            end
            assert.is_true(saw_clear)

            -- Switch back to Settings and click [退出 MangaAlpha] -> exits bookshelf and calls plugin:onShellClosed.
            shell:openSettings()
            assert.are.equal("settings", shell.active_tab)
            shell._embedded_settings._exit_app_button.callback()
            assert.is_true(shell._exited)
            assert.are.equal(1, closed_calls)
        end)

        it("fits at least 2 balanced rows (6 cards) on 7.8-inch portrait (1404x1872@300DPI) with top status bar + sub-bar", function()
            assert.is_true(Storage.saveAuth({
                server_url = "http://127.0.0.1:25600",
                api_key = "fk115_demo_01",
                insecure_tls = false,
            }, storage_opts))

            local Theme = require("ui.theme")
            local Widgets = require("ui.widgets")
            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local pool = HttpWorker.Pool.new({
                transport = function(_req, cbs)
                    cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"content":[],"totalPages":1}' })
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                launcher = Launcher,
                http_worker = HttpWorker,
                api_client = api_client,
                ui_manager = ui_mgr,
                network_mgr = net_mgr,
                device = makeMockDevice(true),
                screen = makeMockScreen(1404, 1872, 300),
                theme = Theme,
                widgets = Widgets,
            }
            -- Simulate real status bar + sub-bar + pager + 6-Tab chrome height (~320px at 300 DPI)
            local layout = shell:_computeGridLayout(340)
            assert.are.equal(3, layout.cols)
            assert.is_true(layout.rows >= 2)
            assert.is_true(layout.page_size >= 6)
            shell:onCloseWidget()
        end)

        it("invalidates DiagLogger cache for single-label host, routes openBook/exit_to_native, and hardens covers/focus", function()
            local DiagLogger = require("diag_logger")
            local ShellFallbacks = require("ui/shell_fallbacks")

            -- 1. [A-P0-1] Pre-pairing log caches empty secrets; pairing http://mynas:8080 must invalidate cache & redact!
            local diag = DiagLogger.new({
                secrets_provider = function()
                    local cfg = Storage.loadConfig(storage_opts)
                    return { api_key = cfg.auth.api_key, server_url = cfg.auth.server_url }
                end,
            })
            diag:record("INFO", "boot", "before pairing")
            assert.is_true(diag._secrets_cache_loaded)

            local ui_mgr = makeMockUIManager()
            local net_mgr = makeMockNetworkMgr(true)
            local cover_enqueues = {}
            local pending_covers = {}
            local pool = HttpWorker.Pool.new({
                max_workers = 4,
                transport = function(req, cbs)
                    if req.url:match("/admin/api/auth/status$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"authenticated":true}' })
                    elseif req.url:match("/api/v1/libraries$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "[]" })
                    elseif req.url:match("/admin/api/bookshelf/series") then
                        -- Two cards sharing identical thumbnail_id to exercise [A-P2-4] in-flight dedup!
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '{"content":[{"id":"c1","name":"一","thumbnail_kind":"series","thumbnail_id":"shared-1"},'
                                .. '{"id":"c2","name":"二","thumbnail_kind":"series","thumbnail_id":"shared-1"}],"totalPages":1}',
                        })
                    elseif req.url:match("/thumbnail") then
                        cover_enqueues[#cover_enqueues + 1] = req
                        pending_covers[#pending_covers + 1] = cbs
                        return { cancel = function() end }
                    else
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
                    end
                end,
            })
            local api_client = ApiClient.new({ pool = pool })

            -- Persist exit_to_native = false on kobo-test-dev to verify [A-P1-6].
            local cfg0 = Storage.loadConfig(storage_opts)
            Storage.ensureDeviceNode(cfg0, "kobo-test-dev").device_prefs.exit_to_native = false
            assert.is_true(Storage.saveConfig(cfg0, storage_opts))

            local applied_cards = {}
            local touched_paths = {}
            local orig_touch = Storage.touchCoverCache
            Storage.touchCoverCache = function(path)
                touched_paths[#touched_paths + 1] = path
                return orig_touch(path)
            end
            local ok_inner, err_inner = pcall(function()
                local shell = EinkShell:new{
                    plugin = { name = "mangaalpha_sentinel" },
                    diag = diag,
                    storage = Storage,
                    storage_opts = storage_opts,
                    launcher = Launcher,
                    http_worker = HttpWorker,
                    api_client = api_client,
                    ui_manager = ui_mgr,
                    network_mgr = net_mgr,
                    device = makeMockDevice(true),
                    direct_launch = true,
                    decode_cover_fn = function(_p, item)
                        applied_cards[#applied_cards + 1] = item.id
                        return makeFakeBlitbuffer(item.id)
                    end,
                }
                assert.are.equal("setup", shell.mode)
                assert.are.equal(diag, shell.setup_view.diag)

                -- Pair via SetupLoginView:submitApiKeyLogin with custom single-label host http://mynas:8080
                shell.setup_view:submitApiKeyLogin("http://mynas:8080", "fk115_secret_99", false)
                assert.are.equal("shelf", shell.mode)
                diag:record("ERROR", "net", "connect failed to http://mynas:8080/api key=fk115_secret_99")
                local report = diag:buildProbePayload({ include_crash_log = false }).report
                assert.is_nil(report:find("mynas", 1, true))
                assert.is_nil(report:find("fk115_secret_99", 1, true))
                assert.is_truthy(report:find("[REDACTED_HOST]", 1, true))

                -- [A-P2-4] Two items sharing same cache_path coalesced into 1 HTTP request & applied to both!
                assert.are.equal(1, #cover_enqueues)
                pending_covers[1].on_done({ ok = true, status = 200, headers = {}, body = "\255\216\255\217JPG" })
                assert.are.same({ "c1", "c2" }, applied_cards)

                -- [A-P2-2] Reloading hits disk cache and calls Storage.touchCoverCache!
                shell:loadCurrentTab()
                assert.is_true(#touched_paths >= 2)

                -- [A-P1-7] onSuspend cancels pending retry timers & grid coalescer
                local coalescer_cancelled = false
                shell.grid.coalescer = { cancel = function() coalescer_cancelled = true end }
                local dummy_timer = function() end
                shell._pending_retry_timers[dummy_timer] = true
                shell:onSuspend()
                assert.is_true(coalescer_cancelled)
                assert.is_nil(next(shell._pending_retry_timers))

                -- [A-P1-4] Out-of-bounds focus selection gets clamped after rebuild
                shell.selected = { x = 99, y = 99 }
                shell:_rebuildShelfUI()
                assert.is_true(shell.selected.y >= 1 and shell.selected.y <= #shell.layout)
                assert.is_true(shell.selected.x >= 1 and shell.selected.x <= #shell.layout[shell.selected.y])

                -- [A-P1-1] openBook passes plugin to StreamReader (no duplicate ui_mgr:show) & epub_ctx
                local sr_opts, sr_open_calls = nil, 0
                local epub_open_ctx = nil
                local saved_sr = package.loaded["reader/stream_reader"]
                local saved_eb = package.loaded["reader/native_epub_bridge"]
                package.loaded["reader/stream_reader"] = {
                    new = function(opts)
                        sr_opts = opts
                        return { open = function() sr_open_calls = sr_open_calls + 1 end }
                    end,
                }
                package.loaded["reader/native_epub_bridge"] = {
                    isTextOrDrmEpub = function(b) return b.is_epub == true end,
                    openEpub = function(_s, _b, ctx) epub_open_ctx = ctx; return true end,
                }
                local shown_before = #ui_mgr.shown
                shell:openBook({ id = "cbz-1" })
                assert.are.equal(shell.plugin, sr_opts.plugin)
                assert.are.equal(1, sr_open_calls)
                assert.are.equal(shown_before, #ui_mgr.shown)

                shell:openBook({ id = "epub-1", is_epub = true })
                assert.are.equal(shell.plugin, epub_open_ctx.plugin)
                assert.are.equal("kobo-test-dev", epub_open_ctx.device_id)
                assert.is_function(epub_open_ctx.on_open_next_comic)
                package.loaded["reader/stream_reader"] = saved_sr
                package.loaded["reader/native_epub_bridge"] = saved_eb

                -- [A-P1-8] Transient widgets freed on rebuild & close without touching reused self.grid
                local tw_freed, grid_freed = 0, 0
                shell._transient_widgets = { { free = function() tw_freed = tw_freed + 1 end } }
                shell.grid.free = function() grid_freed = grid_freed + 1 end
                shell:_rebuildShelfUI()
                assert.are.equal(1, tw_freed)
                assert.are.equal(0, grid_freed)

                -- [A-P1-6] exit_to_native = false routes direct_launch exit to return_fm (no quit)
                Launcher.state.direct_launch = true
                assert.are.equal("return_fm", shell:exitBookshelf())
                assert.are.same({}, ui_mgr.quit_codes)

                -- Standalone SetupLoginView:exitView also respects persisted exit_to_native = false
                local standalone_setup = SetupLoginView:new{
                    storage = Storage,
                    storage_opts = storage_opts,
                    launcher = Launcher,
                    ui_manager = ui_mgr,
                    device = makeMockDevice(true),
                    direct_launch = true,
                }
                assert.are.equal("return_fm", standalone_setup:exitView())
                assert.are.same({}, ui_mgr.quit_codes)

                -- [A-P1-3] H.safeFreeBlitbuffer frees LuaJIT FFI cdata
                local ffi = require("ffi")
                local cdata_freed = 0
                local ct = ffi.metatype("struct { int v; }", {
                    __index = { free = function() cdata_freed = cdata_freed + 1 end },
                })
                ShellFallbacks.H.safeFreeBlitbuffer(ct(1))
                assert.are.equal(1, cdata_freed)

                -- [A-P2-5] EinkShell:_resolveDeviceId falls back to Device.model -> "default-device"
                local saved_grs = _G.G_reader_settings
                _G.G_reader_settings = nil
                local sh_model = setmetatable({ device = { model = "KoboClaraBW" } }, { __index = EinkShell })
                assert.are.equal("KoboClaraBW", sh_model:_resolveDeviceId())
                local sh_def = setmetatable({ device = false }, { __index = EinkShell })
                assert.are.equal("default-device", sh_def:_resolveDeviceId())
                _G.G_reader_settings = saved_grs
            end)
            Storage.touchCoverCache = orig_touch
            assert.is_true(ok_inner, tostring(err_inner))
        end)
    end)
end)
