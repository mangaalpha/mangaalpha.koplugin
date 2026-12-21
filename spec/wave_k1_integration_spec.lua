-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- End-to-end Wave K-1 cross-module integration tests wiring real:
-- storage.lua + usb_auth.lua + launcher.lua + http_worker.lua + api_client.lua + diag_logger.lua + main.lua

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

describe("Wave K-1 cross-module integration", function()
    local tmp_dir
    local saved_preload = {}
    local saved_loaded = {}
    local saved_reader_settings
    local next_tick_queue
    local registered_providers
    local dispatcher_actions
    local network_connected

    local MOCK_MODS = {
        "dispatcher",
        "document/documentregistry",
        "ui/widget/infomessage",
        "ui/network/manager",
        "ui/uimanager",
        "ui/widget/container/widgetcontainer",
        "gettext",
    }

    local REAL_MODS = {
        "main",
        "storage",
        "usb_auth",
        "launcher",
        "http_worker",
        "api_client",
        "diag_logger",
    }

    before_each(function()
        tmp_dir = makeTempDir("ma_k1_integ")
        assert(lfs.mkdir(tmp_dir .. "/data"))
        assert(lfs.mkdir(tmp_dir .. "/settings"))
        assert(lfs.mkdir(tmp_dir .. "/plugin"))

        next_tick_queue = {}
        registered_providers = {}
        dispatcher_actions = {}
        network_connected = true
        saved_reader_settings = _G.G_reader_settings

        _G.G_reader_settings = {
            readSetting = function(_self, key)
                if key == "device_id" then
                    return "kobo-aura-one-test-01"
                end
                if key == "home_dir" then
                    return tmp_dir .. "/plugin"
                end
                return nil
            end,
        }

        for _, name in ipairs(MOCK_MODS) do
            saved_preload[name] = package.preload[name]
            saved_loaded[name] = package.loaded[name]
            package.loaded[name] = nil
        end
        for _, name in ipairs(REAL_MODS) do
            saved_loaded[name] = package.loaded[name]
            package.loaded[name] = nil
        end

        package.preload["gettext"] = function()
            return function(s)
                return s
            end
        end
        package.preload["dispatcher"] = function()
            return {
                registerAction = function(_self, id, spec)
                    dispatcher_actions[id] = spec
                end,
            }
        end
        package.preload["document/documentregistry"] = function()
            return {
                addProvider = function(_self, ext, mime, spec, weight)
                    registered_providers[#registered_providers + 1] = {
                        ext = ext,
                        mime = mime,
                        spec = spec,
                        weight = weight,
                    }
                end,
            }
        end
        package.preload["ui/widget/infomessage"] = function()
            return {
                new = function(_self, opts)
                    return opts
                end,
            }
        end
        package.preload["ui/network/manager"] = function()
            return {
                isConnected = function()
                    return network_connected
                end,
                runWhenConnected = function(_self, cb)
                    return cb()
                end,
            }
        end
        package.preload["ui/uimanager"] = function()
            return {
                nextTick = function(_self, cb)
                    next_tick_queue[#next_tick_queue + 1] = cb
                end,
                show = function() end,
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            }
        end
        package.preload["ui/widget/container/widgetcontainer"] = function()
            local WC = {}
            WC.__index = WC
            function WC:extend(tbl)
                tbl = tbl or {}
                tbl.__index = tbl
                return setmetatable(tbl, { __index = self })
            end
            function WC:new(o)
                o = o or {}
                return setmetatable(o, self)
            end
            return WC
        end
    end)

    after_each(function()
        local HttpWorker = package.loaded["http_worker"]
        if HttpWorker and HttpWorker.closeAll then
            pcall(HttpWorker.closeAll)
        end
        local Launcher = package.loaded["launcher"]
        if Launcher and Launcher.resetState then
            Launcher.resetState()
        end
        local DiagLogger = package.loaded["diag_logger"]
        if DiagLogger and DiagLogger.resetDefault then
            DiagLogger.resetDefault()
        end

        _G.G_reader_settings = saved_reader_settings
        for _, name in ipairs(MOCK_MODS) do
            package.preload[name] = saved_preload[name]
            package.loaded[name] = saved_loaded[name]
        end
        for _, name in ipairs(REAL_MODS) do
            package.loaded[name] = saved_loaded[name]
        end
        removeRecursive(tmp_dir)
    end)

    it("wires UsbAuth -> Storage -> ApiClient -> DiagLogger -> Launcher -> HttpWorker end-to-end", function()
        local Storage = require("storage")
        local Launcher = require("launcher")
        local HttpWorker = require("http_worker")
        local MangaAlpha = require("main")

        -- 1. Drop a UTF-8 BOM mangaalpha.txt with insecure_tls=1 in plugin dir.
        local pair_file = tmp_dir .. "/plugin/mangaalpha.txt"
        writeFile(
            pair_file,
            "\239\187\191https://nas.example.internal:8443/\r\nfk115_demo_01\r\ninsecure_tls=1\r\n"
        )

        local storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
            export_roots = {},
        }

        local requests = {}
        local pool = HttpWorker.Pool.new({
            transport = function(req, callbacks)
                requests[#requests + 1] = req
                if req.method == "GET" and req.url:match("/api/v1/books/book%-42$") then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = '{"id":"book-42","readProgress":{"page":3,"completed":false,"lastModified":"2026-01-01T00:00:00Z"}}',
                    })
                    return
                end
                if req.method == "PATCH" and req.url:match("/api/v1/books/book%-42/read%-progress$") then
                    callbacks.on_done({
                        ok = true,
                        status = 204,
                        headers = {},
                        body = "",
                    })
                    return
                end
                if req.method == "POST" and req.url:match("/api/v1/eink/probe$") then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = '{"ok":true}',
                    })
                    return
                end
                callbacks.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
            end,
        })

        local opened_shells = {}
        local plugin = MangaAlpha:new{
            path = tmp_dir .. "/plugin",
            storage_opts = storage_opts,
            http_pool = pool,
            ui = {
                menu = {
                    registerToMainMenu = function() end,
                },
            },
            shell_factory = function(opts)
                opened_shells[#opened_shells + 1] = opts
                return { show = function() end }
            end,
        }

        -- Simulate active NickelMenu direct launch + return from EPUB before FM rebuild.
        Launcher.state.direct_launch = true
        Launcher.setReturnToBookshelf(true)

        -- 2. init() imports & burns mangaalpha.txt, registers safe provider, preserves direct_launch.
        plugin:init()
        assert.is_nil(lfs.attributes(pair_file))
        local cfg = Storage.loadConfig(storage_opts)
        assert.are.equal("https://nas.example.internal:8443", cfg.auth.server_url)
        assert.are.equal("fk115_demo_01", cfg.auth.api_key)
        assert.is_true(cfg.auth.insecure_tls)

        assert.is_not_nil(dispatcher_actions["open_mangaalpha"])
        assert.are.equal(1, #registered_providers)
        assert.are.equal(30, registered_providers[1].spec.order)
        assert.is_false(registered_providers[1].spec.enabled_func("/any/book.epub"))
        assert.is_false(plugin:isFileTypeSupported("/any/book.epub"))

        -- Run nextTick callback from EPUB return-to-bookshelf and verify direct_launch was preserved!
        assert.are.equal(1, #next_tick_queue)
        next_tick_queue[1]()
        assert.are.equal(1, #opened_shells)
        assert.is_true(opened_shells[1].direct_launch)

        -- Verify hydrated ApiClient carries exact imported credentials and device_id.
        local api_client = opened_shells[1].api_client
        assert.are.equal("https://nas.example.internal:8443", api_client.server_url)
        assert.are.equal("fk115_demo_01", api_client.api_key)
        assert.is_true(api_client.insecure_tls)
        assert.are.equal("kobo-aura-one-test-01", api_client.device_id)

        -- 3. Enqueue offline progress and flush via plugin:onNetworkConnected().
        assert.is_true(Storage.enqueueProgress({
            book_id = "book-42",
            page = 17,
            completed = false,
            client_ts = 1800000000,
        }, storage_opts))

        plugin:onNetworkConnected()

        local saw_get = false
        local saw_patch = false
        for _, req in ipairs(requests) do
            -- Verify zero forbidden CSRF headers on every outbound request.
            for hk in pairs(req.headers or {}) do
                local lh = hk:lower()
                assert.are_not.equal("origin", lh)
                assert.are_not.equal("referer", lh)
                assert.are_not.equal("sec-fetch-site", lh)
            end
            if req.method == "GET" and req.url:match("/api/v1/books/book%-42$") then
                saw_get = true
            elseif req.method == "PATCH" and req.url:match("/api/v1/books/book%-42/read%-progress$") then
                saw_patch = true
                assert.are.equal("fk115_demo_01", req.headers["X-API-Key"])
                assert.are.equal("kobo-aura-one-test-01", req.headers["X-FK115-Device-Id"])
                assert.is_truthy(req.body:find('"page":17', 1, true))
                assert.is_truthy(req.body:find('"completed":false', 1, true))
            end
        end
        assert.is_true(saw_get)
        assert.is_true(saw_patch)

        -- Entry must be atomically cleared from disk outbox after successful flush.
        local remaining = Storage.loadProgressOutbox(storage_opts)
        assert.is_nil(remaining["book-42"])

        -- 4. DiagLogger xpcall auto-reports with live secrets & LAN host scrubbed and deviceId resolved.
        local diag = opened_shells[1].diag
        local ok_call = diag:xpcall("integ.boom", function()
            error("failed talking to https://nas.example.internal:8443 with fk115_demo_01")
        end)
        assert.is_false(ok_call)

        local probe_req
        for _, req in ipairs(requests) do
            if req.method == "POST" and req.url:match("/api/v1/eink/probe$") then
                probe_req = req
            end
        end
        assert.is_not_nil(probe_req)
        assert.is_true(#probe_req.body <= 63488)
        assert.is_nil(probe_req.body:find("fk115_demo_01", 1, true))
        assert.is_nil(probe_req.body:find("nas.example.internal", 1, true))
        assert.is_truthy(probe_req.body:find('"deviceId":"kobo-aura-one-test-01"', 1, true))

        -- 5. onExit cleans up active HttpWorker pools without errors.
        plugin:onExit()
        assert.are.equal(0, pool:stats().standby_holds)
    end)

    it("keeps EPUB bridge alive across FileManager close, handles EventListener EndOfBook, and refreshes diag cache", function()
        local Storage = require("storage")
        local Launcher = require("launcher")
        local ApiClient = require("api_client")
        local NativeEpubBridge = require("reader.native_epub_bridge")
        local MangaAlpha = require("main")

        NativeEpubBridge._resetDefaultForTest()
        local storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
            export_roots = {},
        }
        assert.is_true(Storage.saveAuth({
            server_url = "https://initial.example.com",
            api_key = "fk115_init_01",
            insecure_tls = false,
        }, storage_opts))

        local epub1_path = Storage.getEpubCachePath("epub-v1", storage_opts)
        local epub2_path = Storage.getEpubCachePath("epub-v2", storage_opts)
        Storage.ensureZones(storage_opts)
        writeFile(epub1_path, "PK\3\4VOL1")
        writeFile(epub2_path, "PK\3\4VOL2")

        -- 1. FileManager plugin instance: prime DiagLogger secrets cache, then rotate USB key on resume.
        local fm_plugin = MangaAlpha:new{
            path = tmp_dir .. "/plugin",
            storage_opts = storage_opts,
            ui = { menu = { registerToMainMenu = function() end } },
        }
        fm_plugin:init()
        local diag = fm_plugin:_getDiag()
        assert.are.equal("old https://[REDACTED_HOST]/api", diag:redact("old https://initial.example.com/api"))
        assert.are.equal("not yet https://rotated.example.com/api", diag:redact("not yet https://rotated.example.com/api"))

        writeFile(tmp_dir .. "/plugin/mangaalpha.txt", "https://rotated.example.com\nfk115_rot_02\n")
        network_connected = false
        assert.is_nil(fm_plugin:onResume())
        assert.are.equal("new https://[REDACTED_HOST]/api", diag:redact("new https://rotated.example.com/api"))

        -- 2. Open EPUB against KOReader-style ReaderUI class (postInitCallback = nil).
        local shown_paths = {}
        local ReaderUIClass = {}
        ReaderUIClass.__index = ReaderUIClass
        ReaderUIClass.postInitCallback = nil
        function ReaderUIClass:registerPostInitCallback(cb)
            table.insert(self.postInitCallback, cb)
        end
        function ReaderUIClass:showReader(path)
            shown_paths[#shown_paths + 1] = path
        end

        local epub_patches = {}
        local bridge = NativeEpubBridge.default()
        bridge.storage_opts = storage_opts
        bridge.api_client_factory = function(opts)
            return {
                opts = opts,
                patchReadProgress = function(_self, book_id, payload, cb)
                    epub_patches[#epub_patches + 1] = { book_id = book_id, payload = payload }
                    if cb then cb(true, {}) end
                end,
                close = function(self_c)
                    self_c._closed = true
                end,
            }
        end

        local fm_client = ApiClient.new({
            server_url = "https://rotated.example.com",
            api_key = "fk115_rot_02",
            device_id = "kobo-aura-one-test-01",
        })
        fm_plugin._api_client = fm_client

        local vol1 = { id = "epub-v1", mediaProfile = "EPUB", media = { pagesCount = 120 } }
        local vol2 = { id = "epub-v2", mediaProfile = "EPUB", media = { pagesCount = 140 } }
        assert.is_true(bridge:openEpub(vol1, {
            api_client = fm_client,
            reader_ui = ReaderUIClass,
            storage = Storage,
            storage_opts = storage_opts,
            launcher = Launcher,
            books = { vol1, vol2 },
            index = 1,
        }))
        assert.are.equal(epub1_path, shown_paths[1])

        -- FileManager closes when ReaderUI opens: fm_client closes, but global pools / EPUB session survive!
        fm_plugin:onCloseWidget()
        assert.is_true(fm_client.pool._closed)
        assert.is_nil(fm_plugin._api_client)

        -- 3. ReaderUI plugin receives observation events (all return nil!) and attaches real EventListener at [2].
        local reader_ui_instance = {
            { name = "ReaderView" },
            { name = "DefaultEndOfBook" },
            document = { file = epub1_path, info = { has_pages = false } },
        }
        local reader_plugin = MangaAlpha:new{
            path = tmp_dir .. "/plugin",
            storage_opts = storage_opts,
            native_epub_bridge = bridge,
            ui = reader_ui_instance,
        }
        reader_plugin:init()
        assert.is_nil(reader_plugin:onReadSettings({
            readSetting = function(_self, key)
                if key == "percent_finished" then return 0.25 end
                return nil
            end,
        }))
        assert.is_nil(reader_plugin:onReaderReady())
        assert.are.equal("mangaalpha_epub_end_of_book", reader_ui_instance[2].name)

        -- Real Event:new("EndOfBook") dispatch succeeds, PATCHes vol1 via dedicated client, and opens vol2!
        local handled = reader_ui_instance[2]:handleEvent({
            name = "EndOfBook",
            handler = "onEndOfBook",
            args = {},
        })
        assert.is_true(handled)
        assert.are.equal(1, #epub_patches)
        assert.are.equal("epub-v1", epub_patches[1].book_id)
        assert.is_true(epub_patches[1].payload.completed)
        assert.are.equal(120, epub_patches[1].payload.page)
        assert.are.equal(epub2_path, shown_paths[2])

        reader_plugin:onExit()
        NativeEpubBridge._resetDefaultForTest()
    end)
end)
