-- Black-box unit & integration tests for offline single-volume/batch streaming cache,
-- scope-isolated private storage, zero-network comic/EPUB reading, 3.2A presets,
-- low-space pause guard, clear-read/auto-delete prefs, and scope-isolated outbox replay.

local lfs = require("lfs")

if package.preload["gettext"] == nil then
    package.preload["gettext"] = function()
        return function(s)
            return s
        end
    end
end

local Storage = require("storage")
local HttpWorker = require("http_worker")
local HttpTransport = require("net.http_transport")
local ApiClient = require("api_client")
local OfflineStore = require("offline.offline_store")
local OfflineDownloader = require("offline.offline_downloader")
local OfflinePageSource = require("offline.offline_page_source")
local OfflineUI = require("ui.offline_ui")
local NativeEpubBridge = require("reader.native_epub_bridge")
local StreamReader = require("reader.stream_reader")
local ReaderSettings = require("reader.reader_settings")
local SetupLoginView = require("ui.setup_login_view")
local EinkShell = require("ui/eink_shell")
local DetailView = require("ui.detail_view")
local SettingsView = require("ui.settings_view")
local Theme = require("ui.theme")
local Widgets = require("ui.widgets")
local ModalSheet = require("ui.modal_sheet")

local FAKE_JPEG = "\255\216\255\224\000\016JFIF\000\001\001\000\000\001\000\001\000\000" .. string.rep("A", 128) .. "\255\217"
local FAKE_EPUB = "PK\003\004" .. string.rep("E", 256)

local function makeTempDir(prefix)
    local p = string.format("/tmp/%s_%d_%d", prefix, os.time(), math.random(100000, 999999))
    assert(lfs.mkdir(p))
    return p
end

local function rmTree(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then
        return
    end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                rmTree(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function writeRawFile(path, content)
    local fh = assert(io.open(path, "wb"))
    fh:write(content)
    fh:close()
end

local function makeMockScreen(w, h, dpi)
    return {
        getWidth = function() return w or 1072 end,
        getHeight = function() return h or 1448 end,
        getDPI = function() return dpi or 300 end,
    }
end

local function makeMockUIManager()
    return {
        shown = {},
        closed = {},
        dirty = {},
        show = function(self, w) self.shown[#self.shown + 1] = w end,
        close = function(self, w) self.closed[#self.closed + 1] = w end,
        setDirty = function(self, target, mode)
            self.dirty[#self.dirty + 1] = { target = target, mode = mode }
        end,
        scheduleIn = function() end,
        unschedule = function() end,
        nextTick = function(_self, fn) if type(fn) == "function" then fn() end end,
    }
end

describe("Offline cache storage, streaming downloader, and zero-network reading", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("ma_offline_spec")
        assert(lfs.mkdir(tmp_dir .. "/data"))
        assert(lfs.mkdir(tmp_dir .. "/settings"))
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
    end)

    after_each(function()
        if tmp_dir then
            rmTree(tmp_dir)
            tmp_dir = nil
        end
    end)

    describe("1. Private path isolation, path traversal guards, and orphan .part sweep", function()
        it("isolates scopes by normalized (origin, user_id), blocks traversal, ignores local books, and sweeps old .part files", function()
            local scope_a1 = OfflineStore.computeScopeKey("HTTP://192.0.2.10:8080/", "alice")
            local scope_a2 = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "alice")
            local scope_b = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "bob")
            local scope_srv2 = OfflineStore.computeScopeKey("http://192.0.2.20:8080", "alice")

            assert.are.equal(64, #scope_a1)
            assert.is_truthy(scope_a1:match("^[0-9a-f]+$"))
            assert.are.equal(scope_a1, scope_a2)
            assert.are_not.equal(scope_a1, scope_b)
            assert.are_not.equal(scope_a1, scope_srv2)

            -- Reject path traversal & invalid book_id values.
            for _, bad_id in ipairs({ "", ".", "..", "../escape", "a/b", "a\\b", ".hidden", "bad\0id" }) do
                local safe, err = OfflineStore.sanitizeBookId(bad_id)
                assert.is_nil(safe)
                assert.is_string(err)
                assert.is_nil(OfflineStore.getBookDir(scope_a1, bad_id, storage_opts))
            end

            -- Verify private path root under <data_dir>/mangaalpha_offline/<scope_key>/<book_id>.
            local bdir = OfflineStore.getBookDir(scope_a1, "bk-01", storage_opts)
            assert.are.equal(tmp_dir .. "/data/mangaalpha_offline/" .. scope_a1 .. "/bk-01", bdir)

            -- Place a fake KOReader local book outside mangaalpha_offline/ -> must NEVER be scanned.
            assert(lfs.mkdir(tmp_dir .. "/data/books"))
            writeRawFile(tmp_dir .. "/data/books/local_manga.cbz", "PK\003\004local")

            -- Populate book under scope A only.
            assert.is_true(OfflineStore.atomicWritePart(bdir .. "/pages/0001.img", FAKE_JPEG, storage_opts))
            assert.is_true(OfflineStore.writeManifest(scope_a1, "bk-01", {
                book_id = "bk-01",
                title = "Alice Vol 1",
                is_epub = false,
                total_pages = 1,
                cached_pages = 1,
                complete = true,
                bytes_size = #FAKE_JPEG,
                pages = { { number = 1, file = "pages/0001.img", size_bytes = #FAKE_JPEG } },
                progress = { page = 1, completed = false, updated_at = 1700000000 },
                downloaded_at = 1700000000,
            }, storage_opts))

            assert.is_true(OfflineStore.isBookComplete(scope_a1, "bk-01", storage_opts))
            assert.is_false(OfflineStore.isBookComplete(scope_b, "bk-01", storage_opts))
            assert.are.equal(1, #OfflineStore.listOfflineBooks(scope_a1, storage_opts))
            assert.are.equal(0, #OfflineStore.listOfflineBooks(scope_b, storage_opts))
            assert.are.equal(0, #OfflineStore.listOfflineBooks(scope_srv2, storage_opts))

            -- Orphan .part sweep removes stale .part (> 3600s) and preserves fresh .part & valid files.
            local stale_part = bdir .. "/pages/0002.img.part"
            local fresh_part = bdir .. "/pages/0003.img.part"
            writeRawFile(stale_part, "stale-part-bytes")
            writeRawFile(fresh_part, "fresh-part-bytes")
            local now_ts = 1700010000
            lfs.touch(stale_part, now_ts - 4000, now_ts - 4000)
            lfs.touch(fresh_part, now_ts - 30, now_ts - 30)

            local removed, freed = OfflineStore.sweepOrphanParts({
                data_dir = storage_opts.data_dir,
                now_fn = function() return now_ts end,
            })
            assert.are.equal(1, removed)
            assert.are.equal(16, freed)
            assert.is_nil(lfs.attributes(stale_part))
            assert.is_not_nil(lfs.attributes(fresh_part))
            assert.is_not_nil(lfs.attributes(bdir .. "/pages/0001.img"))
            assert.is_not_nil(lfs.attributes(tmp_dir .. "/data/books/local_manga.cbz"))
        end)
    end)

    describe("2. Single-concurrency LANE_DOWNLOAD streaming, page-level resume & <=10Hz throttling", function()
        it("downloads 3 comic pages + 1 EPUB at concurrency <= 1, resumes at page 2, and throttles progress", function()
            local scope_key = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "reader1")
            local active_dl = 0
            local max_dl_concurrency = 0
            local page_fetches = {}
            local fail_page_2_once = true
            local lanes_used = {}
            local sink_paths_used = {}
            local fake_clock = 100.0

            local pool = HttpWorker.Pool.new({
                max_workers = 2,
                max_download_workers = 1,
                transport = function(req, cbs)
                    if req.lane == HttpWorker.LANE_DOWNLOAD then
                        active_dl = active_dl + 1
                        if active_dl > max_dl_concurrency then
                            max_dl_concurrency = active_dl
                        end
                    end
                    lanes_used[#lanes_used + 1] = req.lane
                    if req.sink_path then
                        sink_paths_used[#sink_paths_used + 1] = req.sink_path
                    end

                    -- Simulate page list endpoint
                    if req.url:match("/api/v1/books/bk%-comic/pages$") then
                        cbs.on_done({
                            ok = true,
                            status = 200,
                            headers = {},
                            body = '[{"number":1,"width":800,"height":1200},'
                                .. '{"number":2,"width":800,"height":1200},'
                                .. '{"number":3,"width":800,"height":1200}]',
                        })
                        return
                    end

                    -- Simulate thumbnail
                    if req.url:match("/thumbnail") then
                        if req.sink_path then
                            OfflineStore.atomicWritePart(req.sink_path, FAKE_JPEG, storage_opts)
                        end
                        active_dl = math.max(0, active_dl - 1)
                        cbs.on_done({ ok = true, status = 200, headers = {}, sink_path = req.sink_path, bytes_written = #FAKE_JPEG })
                        return
                    end

                    -- Simulate comic page streaming write
                    local pnum = tonumber(req.url:match("/pages/(%d+)"))
                    if pnum then
                        page_fetches[pnum] = (page_fetches[pnum] or 0) + 1
                        fake_clock = fake_clock + 0.03 -- 30ms per page (> 30Hz if unthrottled)
                        active_dl = math.max(0, active_dl - 1)
                        if pnum == 2 and fail_page_2_once then
                            fail_page_2_once = false
                            cbs.on_done({ ok = false, status = 503, headers = {}, error = "simulated_disconnect" })
                            return
                        end
                        local payload = FAKE_JPEG .. "PAGE" .. tostring(pnum)
                        if req.sink_path then
                            OfflineStore.atomicWritePart(req.sink_path, payload, storage_opts)
                        end
                        cbs.on_done({ ok = true, status = 200, headers = {}, sink_path = req.sink_path, bytes_written = #payload })
                        return
                    end

                    -- Simulate EPUB streaming download
                    if req.url:match("/api/v1/books/bk%-epub/file$") then
                        fake_clock = fake_clock + 0.05
                        if req.sink_path then
                            OfflineStore.atomicWritePart(req.sink_path, FAKE_EPUB, storage_opts)
                        end
                        active_dl = math.max(0, active_dl - 1)
                        cbs.on_done({ ok = true, status = 200, headers = {}, sink_path = req.sink_path, bytes_written = #FAKE_EPUB })
                        return
                    end

                    active_dl = math.max(0, active_dl - 1)
                    cbs.on_done({ ok = false, status = 404, headers = {}, error = "not_found" })
                end,
            })

            local api = ApiClient.new({
                server_url = "http://192.0.2.10:8080",
                api_key = "fk115_test",
                pool = pool,
                scope_key = scope_key,
            })

            local progress_events = {}
            local done_events = {}
            local dl = OfflineDownloader.new({
                api_client = api,
                storage_opts = storage_opts,
                scope_key = scope_key,
                clock = function() return fake_clock end,
                free_bytes_fn = function() return 100 * 1024 * 1024 end,
                on_progress = function(ev)
                    progress_events[#progress_events + 1] = ev
                end,
                on_book_done = function(ok, bid, info)
                    done_events[#done_events + 1] = { ok = ok, book_id = bid, info = info }
                end,
            })

            -- First attempt fails on page 2 after committing page 1.
            local ok_enq = dl:enqueueBook({ id = "bk-comic", title = "Comic Vol 1", media = { mediaProfile = "DIVINA" } })
            assert.is_true(ok_enq)
            assert.are.equal(1, #done_events)
            assert.is_false(done_events[1].ok)
            assert.is_not_nil(OfflineStore.getOfflinePagePath(scope_key, "bk-comic", 1, storage_opts))
            assert.is_nil(OfflineStore.getOfflinePagePath(scope_key, "bk-comic", 2, storage_opts))
            assert.is_false(OfflineStore.isBookComplete(scope_key, "bk-comic", storage_opts))
            assert.are.equal(1, page_fetches[1])
            assert.are.equal(1, page_fetches[2])

            -- Re-enqueue comic + enqueue EPUB: comic resumes at page 2 (ZERO refetch of page 1!).
            progress_events = {}
            assert.is_true(dl:enqueueBook({ id = "bk-comic", title = "Comic Vol 1", media = { mediaProfile = "DIVINA" } }))
            assert.is_true(dl:enqueueBook({
                id = "bk-epub",
                title = "Novel Vol 1",
                media = { mediaProfile = "EPUB", mediaType = "application/epub+zip" },
            }))

            assert.are.equal(1, page_fetches[1]) -- Page 1 was NOT refetched!
            assert.are.equal(2, page_fetches[2]) -- Page 2 retried once
            assert.are.equal(1, page_fetches[3]) -- Page 3 fetched once
            assert.is_true(OfflineStore.isBookComplete(scope_key, "bk-comic", storage_opts))
            assert.is_true(OfflineStore.isBookComplete(scope_key, "bk-epub", storage_opts))
            assert.is_not_nil(OfflineStore.getOfflineEpubPath(scope_key, "bk-epub", storage_opts))
            assert.are.equal(1, max_dl_concurrency)
            assert.is_true(#sink_paths_used >= 5)

            -- Verify start + complete frames are guaranteed and intermediate frames obey >= 0.12s throttle.
            local comic_events = {}
            for i = 1, #progress_events do
                if progress_events[i].book_id == "bk-comic" then
                    comic_events[#comic_events + 1] = progress_events[i]
                end
            end
            assert.is_true(#comic_events >= 2)
            assert.are.equal("start", comic_events[1].phase)
            assert.are.equal("complete", comic_events[#comic_events].phase)
            local last_prog_ts = nil
            for i = 1, #comic_events do
                if comic_events[i].phase == "progress" then
                    if last_prog_ts ~= nil then
                        assert.is_true((comic_events[i].timestamp - last_prog_ts) >= 0.12 - 1e-6)
                    end
                    last_prog_ts = comic_events[i].timestamp
                end
            end
        end)
    end)

    describe("3. 3.2A batch presets, <32 MiB low-space pause, clear-read, and auto_delete_read_offline", function()
        it("selects 3.2A presets, pauses on <32 MiB free disk, clears read books, and honors auto_delete_read_offline", function()
            local scope_key = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "u1")
            local books = {
                { id = "b1", title = "Ch 1", readProgress = { page = 10, completed = true } },
                { id = "b2", title = "Ch 2", readProgress = { page = 4, completed = false } },
                { id = "b3", title = "Ch 3" },
                { id = "b4", title = "Ch 4" },
                { id = "b5", title = "Ch 5" },
                { id = "b6", title = "Ch 6" },
                { id = "b7", title = "Ch 7" },
                { id = "b8", title = "Ch 8" },
            }

            -- Pre-mark b3 as already offline complete so presets skip it.
            local b3_dir = OfflineStore.getBookDir(scope_key, "b3", storage_opts)
            assert.is_true(OfflineStore.atomicWritePart(b3_dir .. "/pages/0001.img", FAKE_JPEG, storage_opts))
            assert.is_true(OfflineStore.writeManifest(scope_key, "b3", {
                book_id = "b3",
                title = "Ch 3",
                total_pages = 1,
                cached_pages = 1,
                complete = true,
                bytes_size = #FAKE_JPEG,
                pages = { { number = 1, file = "pages/0001.img" } },
                progress = { page = 1, completed = false, updated_at = 1700000000 },
            }, storage_opts))

            local sel_all = OfflineDownloader.selectBooksForPreset(
                books, "all", { scope_key = scope_key, storage_opts = storage_opts }
            )
            assert.are.equal(7, #sel_all) -- 8 minus already-offline b3

            local sel_unread = OfflineDownloader.selectBooksForPreset(
                books, "unread", { scope_key = scope_key, storage_opts = storage_opts }
            )
            assert.are.equal(6, #sel_unread) -- skips b1 (read) & b3 (offline)
            assert.are.equal("b2", sel_unread[1].id)

            local sel_next5 = OfflineDownloader.selectBooksForPreset(
                books, "next_5", { scope_key = scope_key, storage_opts = storage_opts }
            )
            assert.are.equal(5, #sel_next5) -- b2, b4, b5, b6, b7
            assert.are.equal("b2", sel_next5[1].id)
            assert.are.equal("b4", sel_next5[2].id)
            assert.are.equal("b7", sel_next5[5].id)

            local sel_custom = OfflineDownloader.selectBooksForPreset(books, "custom", {
                scope_key = scope_key,
                storage_opts = storage_opts,
                selected_ids = { b3 = true, b5 = true, b8 = true },
            })
            assert.are.equal(2, #sel_custom) -- skips b3 (already complete), keeps b5 & b8
            assert.are.equal("b5", sel_custom[1].id)
            assert.are.equal("b8", sel_custom[2].id)

            -- Test OfflineUI.showBatchDownloadDialog & custom volume selector
            local ui_mgr = makeMockUIManager()
            local ui_selected = nil
            local batch_dlg = OfflineUI.showBatchDownloadDialog({
                books = books,
                scope_key = scope_key,
                storage_opts = storage_opts,
                ui_manager = ui_mgr,
                screen = makeMockScreen(1072, 1448, 300),
                on_enqueued = function(q, preset)
                    ui_selected = { count = #q, preset = preset }
                end,
            })
            assert.are.equal(4, #batch_dlg.preset_choices)
            local custom_dlg = batch_dlg:selectPreset("custom")
            assert.is_table(custom_dlg)
            assert.is_false(custom_dlg:toggleBook("b3")) -- already offline
            assert.is_true(custom_dlg:toggleBook("b4"))
            assert.is_true(custom_dlg:toggleBook("b6"))
            custom_dlg:confirm()
            assert.are.equal("custom", ui_selected.preset)
            assert.are.equal(2, ui_selected.count)

            -- Low-space guard (< 32 MiB) gracefully pauses download and resumes once space frees up.
            local fake_free = 16 * 1024 * 1024
            local low_space_hits = 0
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/pages$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = '[{"number":1}]' })
                        return
                    end
                    if req.sink_path then
                        OfflineStore.atomicWritePart(req.sink_path, FAKE_JPEG, storage_opts)
                    end
                    cbs.on_done({ ok = true, status = 200, headers = {}, sink_path = req.sink_path, bytes_written = #FAKE_JPEG })
                end,
            })
            local api = ApiClient.new({ server_url = "http://192.0.2.10:8080", api_key = "fk115_k", pool = pool })
            local dl = OfflineDownloader.new({
                api_client = api,
                storage_opts = storage_opts,
                scope_key = scope_key,
                free_bytes_fn = function() return fake_free end,
                on_low_space = function() low_space_hits = low_space_hits + 1 end,
            })
            assert.is_true(dl:enqueueBook({ id = "b4", title = "Ch 4" }))
            assert.are.equal(1, low_space_hits)
            assert.are.equal("paused", dl:getStatus().state)
            assert.is_false(OfflineStore.isBookComplete(scope_key, "b4", storage_opts))

            -- Free up space and resume -> completes cleanly.
            fake_free = 64 * 1024 * 1024
            dl:resume()
            assert.is_true(OfflineStore.isBookComplete(scope_key, "b4", storage_opts))

            -- Clear read offline books: mark b3 completed, leave b4 unread -> only b3 is deleted.
            assert.is_true(OfflineStore.updateLocalProgress(scope_key, "b3", 1, true, storage_opts))
            local cleared = OfflineStore.clearReadOfflineBooks(scope_key, storage_opts)
            assert.are.equal(1, cleared.deleted_count)
            assert.is_false(OfflineStore.isBookComplete(scope_key, "b3", storage_opts))
            assert.is_true(OfflineStore.isBookComplete(scope_key, "b4", storage_opts))

            -- Verify auto_delete_read_offline defaults to false in SettingsView & ReaderSettings.
            local rs = ReaderSettings.new({ storage = Storage, storage_opts = storage_opts, device_id = "dev-off-1" })
            assert.is_false(rs:getEffective("s1").auto_delete_read_offline)

            local sv = SettingsView:new{
                initial_page = "plugin",
                device_id = "dev-off-1",
                storage = Storage,
                storage_opts = storage_opts,
                scope_key = scope_key,
                theme = Theme,
                modal_sheet = ModalSheet,
                ui_manager = ui_mgr,
                screen = makeMockScreen(1072, 1448, 300),
            }
            assert.is_not_nil(sv._offline_manager_button)
            assert.is_not_nil(sv._clear_read_offline_button)
            assert.is_not_nil(sv._auto_delete_read_offline_toggle)
            assert.is_false(sv._auto_delete_read_offline_toggle.checked)

            -- Turning on auto_delete_read_offline persists strictly in device_prefs and deletes volume on read completion.
            assert.is_true(sv:setDevicePref("auto_delete_read_offline", true))
            local cfg_after = Storage.loadConfig(storage_opts)
            assert.is_true(cfg_after.devices["dev-off-1"].device_prefs.auto_delete_read_offline)
            assert.is_nil(cfg_after.global.auto_delete_read_offline)

            local reader = StreamReader.new({
                book = { id = "b4", title = "Ch 4" },
                device_id = "dev-off-1",
                storage = Storage,
                storage_opts = storage_opts,
                offline_store = OfflineStore,
                scope_key = scope_key,
                page_source = OfflinePageSource.new({
                    offline_store = OfflineStore,
                    scope_key = scope_key,
                    storage_opts = storage_opts,
                }),
                chrome = false,
                screen = makeMockScreen(1072, 1448, 300),
                ui_manager = ui_mgr,
            })
            reader.manifest = { book_id = "b4", total_pages = 1, pages = { { number = 1 } } }
            reader._pending_progress_page = 1
            reader._pending_progress_completed = true
            assert.is_true(reader:flushProgressNow({ completed = true }))
            -- Progress safely persisted to scoped outbox AND offline volume auto-deleted!
            local outbox = Storage.loadProgressOutboxForScope(scope_key, storage_opts)
            assert.is_not_nil(outbox[scope_key .. "::b4"])
            assert.is_true(outbox[scope_key .. "::b4"].completed)
            assert.is_false(OfflineStore.isBookComplete(scope_key, "b4", storage_opts))
            reader:close()
        end)
    end)

    describe("4. Zero-network offline comic/EPUB direct reading, UI wiring & scope-isolated outbox replay", function()
        it("reads offline comic & EPUB with zero HTTP, populates offline shelf, and isolates cross-account outbox replay", function()
            local scope_a = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "alice")
            local scope_b = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "bob")

            -- Prepare complete offline comic + complete offline EPUB under scope_a.
            local cdir = OfflineStore.getBookDir(scope_a, "bk-off-comic", storage_opts)
            assert.is_true(OfflineStore.atomicWritePart(cdir .. "/cover.jpg", FAKE_JPEG, storage_opts))
            assert.is_true(OfflineStore.atomicWritePart(cdir .. "/pages/0001.img", FAKE_JPEG .. "P1", storage_opts))
            assert.is_true(OfflineStore.atomicWritePart(cdir .. "/pages/0002.img", FAKE_JPEG .. "P2", storage_opts))
            assert.is_true(OfflineStore.writeManifest(scope_a, "bk-off-comic", {
                book_id = "bk-off-comic",
                series_id = "ser-1",
                title = "Offline Comic",
                is_epub = false,
                total_pages = 2,
                cached_pages = 2,
                complete = true,
                bytes_size = 512,
                cover_file = "cover.jpg",
                pages = {
                    { number = 1, file = "pages/0001.img", width = 800, height = 1200 },
                    { number = 2, file = "pages/0002.img", width = 800, height = 1200 },
                },
                progress = { page = 1, completed = false, updated_at = 1700000000 },
                downloaded_at = 1700000100,
            }, storage_opts))

            local edir = OfflineStore.getBookDir(scope_a, "bk-off-epub", storage_opts)
            assert.is_true(OfflineStore.atomicWritePart(edir .. "/book.epub", FAKE_EPUB, storage_opts))
            assert.is_true(OfflineStore.writeManifest(scope_a, "bk-off-epub", {
                book_id = "bk-off-epub",
                series_id = "ser-2",
                title = "Offline Novel",
                is_epub = true,
                total_pages = 10,
                cached_pages = 10,
                complete = true,
                bytes_size = #FAKE_EPUB,
                epub_file = "book.epub",
                progress = { page = 1, completed = false, updated_at = 1700000000 },
                downloaded_at = 1700000200,
            }, storage_opts))

            -- 4a. OfflinePageSource reads pages with ZERO network and falls back only on uncached page.
            local remote_calls = 0
            local fallback_remote = {
                fetchPage = function(_self, _bid, pnum, _opts, cb)
                    remote_calls = remote_calls + 1
                    cb(true, FAKE_JPEG .. "REMOTE" .. tostring(pnum), { status = 200 }, nil)
                end,
            }
            local ops = OfflinePageSource.new({
                offline_store = OfflineStore,
                scope_key = scope_a,
                storage_opts = storage_opts,
                fallback_remote = fallback_remote,
            })
            assert.is_true(ops:isLocal())

            local m_ok, m_data
            ops:getManifest("bk-off-comic", function(ok, manifest) m_ok, m_data = ok, manifest end)
            assert.is_true(m_ok)
            assert.are.equal(2, m_data.total_pages)

            local p1_ok, p1_bytes, p2_ok, p2_bytes
            ops:fetchPage("bk-off-comic", 1, nil, function(ok, bytes) p1_ok, p1_bytes = ok, bytes end)
            ops:fetchSlotBytes("bk-off-comic", { page = 2 }, {}, function(ok, bytes) p2_ok, p2_bytes = ok, bytes end)
            assert.is_true(p1_ok)
            assert.are.equal(FAKE_JPEG .. "P1", p1_bytes)
            assert.is_true(p2_ok)
            assert.are.equal(FAKE_JPEG .. "P2", p2_bytes)
            assert.are.equal(0, remote_calls) -- ZERO HTTP!

            -- Missing page 3 delegates to optional fallback_remote.
            local p3_ok, p3_bytes
            ops:fetchPage("bk-off-comic", 3, nil, function(ok, bytes) p3_ok, p3_bytes = ok, bytes end)
            assert.is_true(p3_ok)
            assert.are.equal(FAKE_JPEG .. "REMOTE3", p3_bytes)
            assert.are.equal(1, remote_calls)

            -- 4b. NativeEpubBridge hits local book.epub directly with ZERO HTTP calls and records scoped progress.
            local epub_http_calls = 0
            local shown_epub_path = nil
            local bridge = NativeEpubBridge.new({
                storage = Storage,
                storage_opts = storage_opts,
                offline_store = OfflineStore,
                scope_key = scope_a,
                reader_ui = {
                    showReader = function(_self, path)
                        shown_epub_path = path
                    end,
                },
                api_client = {
                    downloadEpub = function()
                        epub_http_calls = epub_http_calls + 1
                    end,
                },
            })
            local open_ok = bridge:openEpub({
                id = "bk-off-epub",
                media = { mediaProfile = "EPUB", pagesCount = 10 },
            }, { scope_key = scope_a })
            assert.is_true(open_ok)
            assert.are.equal(0, epub_http_calls)
            assert.are.equal(edir .. "/book.epub", shown_epub_path)

            -- Simulate reading progress & close document offline -> updates manifest + scoped outbox.
            local fake_plugin = { ui = { document = { file = edir .. "/book.epub", info = { has_pages = false } } } }
            bridge:onPosUpdate(fake_plugin, 0.5, 0.5)
            bridge:onCloseDocument(fake_plugin)
            local updated_epub = OfflineStore.getOfflineBook(scope_a, "bk-off-epub", storage_opts)
            assert.are.equal(5, updated_epub.progress.page)
            local scoped_box = Storage.loadProgressOutboxForScope(scope_a, storage_opts)
            assert.is_not_nil(scoped_box[scope_a .. "::bk-off-epub"])
            assert.are.equal(5, scoped_box[scope_a .. "::bk-off-epub"].page)

            -- 4c. EinkShell in offline mode (without explicit offline_shelf_provider) loads OfflineStore payload.
            assert.is_true(Storage.saveAuth({
                server_url = "http://192.0.2.10:8080",
                api_key = "fk115_alice",
                username = "alice",
            }, storage_opts))
            local ui_mgr = makeMockUIManager()
            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                user_id = "alice",
                ui_manager = ui_mgr,
                network_mgr = { isConnected = function() return false end },
                screen = makeMockScreen(1072, 1448, 300),
            }
            assert.is_true(shell.is_offline)
            assert.are.equal(2, #shell.items)
            assert.are.equal("ready", shell.items[1].local_state)
            shell:onCloseWidget()

            -- 4d. DetailView exposes offline download button & merges local offline state onto cards.
            local dv = DetailView:new{
                series_id = "ser-1",
                scope_key = scope_a,
                storage_opts = storage_opts,
                theme = Theme,
                widgets = Widgets,
                modal_sheet = ModalSheet,
                ui_manager = ui_mgr,
                screen = makeMockScreen(1072, 1448, 300),
                api_client = {
                    getSeriesDetail = function(_s, _id, cb) cb(true, { id = "ser-1", name = "S1" }) end,
                    getSeriesVersions = function(_s, _id, cb) cb(true, {}) end,
                    listSeriesBooks = function(_s, _id, _p, cb)
                        cb(true, {
                            content = {
                                { id = "bk-off-comic", title = "Vol 1", media = { pagesCount = 2 } },
                                { id = "bk-online-only", title = "Vol 2", media = { pagesCount = 20 } },
                            },
                            totalElements = 2,
                            totalPages = 1,
                        })
                    end,
                },
                auto_load = true,
            }
            assert.is_not_nil(dv._offline_button)
            assert.are.equal("ready", dv.books[1].local_state)
            assert.is_truthy(dv.books[1].badge:find("离线", 1, true))
            assert.are.equal("none", dv.books[2].local_state)
            dv:onCloseWidget()

            -- 4e. Cross-account scope_key progress outbox isolation & exact replay on reconnect.
            assert.is_true(Storage.enqueueProgress({
                book_id = "bk-shared",
                scope_key = scope_a,
                page = 7,
                completed = false,
                client_ts = 1700000500,
            }, storage_opts))
            assert.is_true(Storage.enqueueProgress({
                book_id = "bk-shared",
                scope_key = scope_b,
                page = 2,
                completed = false,
                client_ts = 1700000501,
            }, storage_opts))

            local bob_reqs = {}
            local client_b = ApiClient.new({
                server_url = "http://192.0.2.10:8080",
                api_key = "fk115_bob",
                scope_key = scope_b,
                pool = HttpWorker.Pool.new({
                    transport = function(req, cbs)
                        bob_reqs[#bob_reqs + 1] = req
                        if req.method == "GET" then
                            cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"id":"bk-shared"}' })
                        else
                            cbs.on_done({ ok = true, status = 204, headers = {}, body = "" })
                        end
                    end,
                }),
            })
            local b_ok, b_sum
            client_b:flushProgressOutbox(Storage, storage_opts, function(ok, sum) b_ok, b_sum = ok, sum end)
            assert.is_true(b_ok)
            assert.are.equal(1, b_sum.flushed)
            assert.are.equal(2, b_sum.skipped) -- Alice's bk-off-epub & bk-shared skipped!

            -- Alice's entries MUST remain untouched in outbox while Bob's was flushed & removed.
            local box_after_bob = Storage.loadProgressOutbox(storage_opts)
            assert.is_nil(box_after_bob[scope_b .. "::bk-shared"])
            assert.is_not_nil(box_after_bob[scope_a .. "::bk-shared"])
            assert.are.equal(7, box_after_bob[scope_a .. "::bk-shared"].page)
            assert.is_not_nil(box_after_bob[scope_a .. "::bk-off-epub"])

            -- Now Alice reconnects -> replays both of Alice's entries and empties outbox cleanly.
            local alice_patches = {}
            local client_a = ApiClient.new({
                server_url = "http://192.0.2.10:8080",
                api_key = "fk115_alice",
                scope_key = scope_a,
                pool = HttpWorker.Pool.new({
                    transport = function(req, cbs)
                        if req.method == "PATCH" then
                            alice_patches[#alice_patches + 1] = { url = req.url, body = req.body }
                            cbs.on_done({ ok = true, status = 204, headers = {}, body = "" })
                        else
                            cbs.on_done({ ok = true, status = 200, headers = {}, body = '{}' })
                        end
                    end,
                }),
            })
            local a_ok, a_sum
            client_a:flushProgressOutbox(Storage, storage_opts, function(ok, sum) a_ok, a_sum = ok, sum end)
            assert.is_true(a_ok)
            assert.are.equal(2, a_sum.flushed)
            assert.are.equal(2, #alice_patches)
            local box_after_alice = Storage.loadProgressOutbox(storage_opts)
            assert.is_nil(next(box_after_alice))
        end)
    end)

    describe("5. Step K-3 regressions: HttpTransport 206 resume, username/scope_key/downloader, hybrid switchVolume & usage", function()
        it("streams comic & EPUB via real HttpTransport.requestSync from missing dirs, resumes 206, cleans cancel/4xx (P0-1)", function()
            local scope_key = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "real-io")
            local epub_prefix = FAKE_EPUB:sub(1, 100)
            local epub_suffix = FAKE_EPUB:sub(101)
            local epub_attempt = 0
            local saw_range_hdr = nil
            local fail_404_epub = false

            -- Real HttpTransport.requestSync path (ZERO fake mkdir bypass!).
            local pool = HttpWorker.Pool.new({
                max_workers = 2,
                max_download_workers = 1,
                transport = function(req, cbs)
                    local res = HttpTransport.requestSync({
                        url = req.url,
                        method = req.method,
                        headers = req.headers,
                        sink_path = req.sink_path,
                        resume_from_bytes = req.resume_from_bytes,
                        _socketutil = false,
                        _ffiutil = false,
                        _posix = { getpid = function() return 9101 end },
                        _http = {
                            request = function(hreq)
                                if hreq.url:match("/api/v1/books/bk%-cold/pages$") then
                                    hreq.sink('[{"number":1,"width":800,"height":1200},{"number":2,"width":800,"height":1200}]')
                                    hreq.sink(nil)
                                    return 1, 200, {}
                                elseif hreq.url:match("/thumbnail") then
                                    hreq.sink(FAKE_JPEG)
                                    hreq.sink(nil)
                                    return 1, 200, {}
                                elseif hreq.url:match("/pages/(%d+)") then
                                    local p = hreq.url:match("/pages/(%d+)")
                                    hreq.sink(FAKE_JPEG .. "REAL" .. p)
                                    hreq.sink(nil)
                                    return 1, 200, {}
                                elseif hreq.url:match("/api/v1/books/bk%-cold%-epub/file$") then
                                    if fail_404_epub then
                                        hreq.sink("not found")
                                        hreq.sink(nil)
                                        return 1, 404, {}
                                    end
                                    epub_attempt = epub_attempt + 1
                                    if epub_attempt == 1 then
                                        hreq.sink(epub_prefix)
                                        hreq.sink(nil, "closed")
                                        return nil, "closed"
                                    end
                                    saw_range_hdr = hreq.headers["Range"]
                                    hreq.sink(epub_suffix)
                                    hreq.sink(nil)
                                    return 1, 206, {
                                        ["content-range"] = string.format("bytes %d-%d/%d", #epub_prefix, #FAKE_EPUB - 1, #FAKE_EPUB),
                                    }
                                end
                                hreq.sink(nil)
                                return 1, 404, {}
                            end,
                        },
                    })
                    cbs.on_done(res)
                end,
            })

            local api = ApiClient.new({ server_url = "http://192.0.2.10:8080", api_key = "fk115_real", pool = pool, scope_key = scope_key })
            local dl = OfflineDownloader.new({
                api_client = api,
                storage_opts = storage_opts,
                scope_key = scope_key,
                free_bytes_fn = function() return 100 * 1024 * 1024 end,
            })

            -- Cold start: mangaalpha_offline/ does not exist at all yet!
            assert.is_nil(lfs.attributes(OfflineStore.getRootDir(storage_opts)))
            assert.is_true(dl:enqueueBook({ id = "bk-cold", title = "Cold Comic", media = { mediaProfile = "DIVINA" } }))
            assert.is_true(OfflineStore.isBookComplete(scope_key, "bk-cold", storage_opts))
            assert.is_not_nil(OfflineStore.getOfflineCoverPath(scope_key, "bk-cold", storage_opts))

            -- EPUB cold start: attempt 1 drops after 100 bytes -> promotes single .part (NO .part.part) & preserves it!
            assert.is_true(dl:enqueueBook({ id = "bk-cold-epub", title = "Cold EPUB", media = { mediaProfile = "EPUB" } }))
            local epub_dir = OfflineStore.getBookDir(scope_key, "bk-cold-epub", storage_opts)
            local single_part = epub_dir .. "/book.epub.tmp.part"
            assert.is_false(OfflineStore.isBookComplete(scope_key, "bk-cold-epub", storage_opts))
            assert.are.equal(100, OfflineStore.fileSize(single_part))
            assert.is_nil(lfs.attributes(epub_dir .. "/book.epub.part.part"))

            -- Attempt 2 resumes with Range: bytes=100- -> HTTP 206 merges exact FAKE_EPUB & cleans temp files!
            assert.is_true(dl:enqueueBook({ id = "bk-cold-epub", title = "Cold EPUB", media = { mediaProfile = "EPUB" } }))
            assert.are.equal("bytes=100-", saw_range_hdr)
            assert.is_true(OfflineStore.isBookComplete(scope_key, "bk-cold-epub", storage_opts))
            local epub_path = OfflineStore.getOfflineEpubPath(scope_key, "bk-cold-epub", storage_opts)
            local fh = assert(io.open(epub_path, "rb"))
            local epub_bytes = fh:read("*a")
            fh:close()
            assert.are.equal(FAKE_EPUB, epub_bytes)
            assert.is_nil(lfs.attributes(single_part))
            assert.is_nil(lfs.attributes(epub_dir .. "/book.epub.tmp"))

            -- Non-resumable 404 removes stale .part immediately.
            assert.is_true(OfflineStore.deleteOfflineBook(scope_key, "bk-cold-epub", storage_opts))
            assert.is_true(OfflineStore.ensureParentDir(single_part))
            writeRawFile(single_part, epub_prefix)
            fail_404_epub = true
            assert.is_true(dl:enqueueBook({ id = "bk-cold-epub", title = "Cold EPUB", media = { mediaProfile = "EPUB" } }))
            assert.is_nil(lfs.attributes(single_part))

            -- Explicit cancelAll removes preserved .part; SettingsView:computeStorageUsage counts mangaalpha_offline/ (P2-1).
            writeRawFile(single_part, epub_prefix)
            dl._active = { book_id = "bk-cold-epub", title = "Cold EPUB", is_epub = true, current_page = 0, total_pages = 1 }
            dl:cancelAll()
            assert.is_nil(lfs.attributes(single_part))

            local sv = SettingsView:new{
                device_id = "dev-p2-1",
                storage = Storage,
                storage_opts = storage_opts,
                scope_key = scope_key,
                theme = Theme,
                modal_sheet = ModalSheet,
                ui_manager = makeMockUIManager(),
                screen = makeMockScreen(1072, 1448, 300),
            }
            local usage = sv:computeStorageUsage()
            assert.is_true(usage.downloads_bytes >= (#FAKE_JPEG * 3))
            assert.is_true(usage.downloads_files >= 3)
            local clear_res = sv:clearTempCache()
            assert.is_true(clear_res.ok)
            assert.are.equal(usage.downloads_bytes, sv:computeStorageUsage().downloads_bytes)
        end)

        it("persists username, isolates alice->bob scope_key & resets OfflineDownloader with dynamic SettingsView (P0-3)", function()
            local server = "http://192.0.2.10:8080"
            local scope_default = OfflineStore.computeScopeKey(server, "default")
            local scope_alice = OfflineStore.computeScopeKey(server, "alice")
            local scope_bob = OfflineStore.computeScopeKey(server, "bob")
            assert.are_not.equal(scope_default, scope_alice)
            assert.are_not.equal(scope_default, scope_bob)
            assert.are_not.equal(scope_alice, scope_bob)

            -- 1. SetupLoginView password login & API key login persist verified username via Storage.saveAuth.
            local auth_user = "alice"
            local login_pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    if req.url:match("/admin/api/auth/login$") then
                        cbs.on_done({
                            ok = true, status = 200,
                            headers = { ["set-cookie"] = "sid=abc; Path=/" },
                            body = '{"username":"alice","isAdmin":false}',
                        })
                    elseif req.url:match("/admin/api/auth/api%-keys$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"key":"fk115_alice_key"}' })
                    elseif req.url:match("/admin/api/auth/logout$") then
                        cbs.on_done({ ok = true, status = 204, headers = {}, body = "" })
                    elseif req.url:match("/admin/api/auth/status$") then
                        local st_body = '{"claimed":true,"authenticated":true,"username":"'
                            .. auth_user .. '","capabilities":{}}'
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = st_body })
                    else
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = '{"content":[],"totalPages":1,"totalElements":0}' })
                    end
                end,
            })
            local api = ApiClient.new({ server_url = server, pool = login_pool })
            local login_view = SetupLoginView:new{
                api_client = api,
                storage = Storage,
                storage_opts = storage_opts,
                network_mgr = { isConnected = function() return true end, runWhenConnected = function(_s, fn) fn() end },
                ui_manager = makeMockUIManager(),
                screen = makeMockScreen(1072, 1448, 300),
            }
            local pwd_ok, pwd_auth
            login_view:submitPasswordLogin(server, "alice", "secret123", false, function(ok, a) pwd_ok, pwd_auth = ok, a end)
            assert.is_true(pwd_ok)
            assert.are.equal("alice", pwd_auth.username)
            assert.are.equal("alice", Storage.loadConfig(storage_opts).auth.username)
            assert.are.equal(scope_alice, api.scope_key)

            -- API key check persists bob's username and updates api.scope_key.
            auth_user = "bob"
            local key_ok, key_auth
            login_view:submitApiKeyLogin(server, "fk115_bob_key", false, function(ok, a) key_ok, key_auth = ok, a end)
            assert.is_true(key_ok)
            assert.are.equal("bob", key_auth.username)
            assert.are.equal("bob", Storage.loadConfig(storage_opts).auth.username)
            assert.are.equal(scope_bob, api.scope_key)
            login_view:onCloseWidget()

            -- USB mangaalpha.txt import clears stale username; syncAuthCapabilitiesAndSettings persists verified user.
            assert.is_true(Storage.saveAuth({ server_url = server, api_key = "fk115_usb_alice" }, storage_opts))
            assert.are.equal("", Storage.loadConfig(storage_opts).auth.username)
            auth_user = "alice"
            api:applyAuthConfig({ server_url = server, api_key = "fk115_usb_alice" })
            assert.is_nil(api.username)
            local function loadMainIsolated()
                local stub_names = {
                    "main",
                    "dispatcher",
                    "document/documentregistry",
                    "ui/widget/infomessage",
                    "ui/network/manager",
                    "ui/uimanager",
                    "ui/widget/container/widgetcontainer",
                }
                local saved_loaded, saved_preload = {}, {}
                for _, name in ipairs(stub_names) do
                    saved_loaded[name] = package.loaded[name]
                    saved_preload[name] = package.preload[name]
                end
                package.loaded["main"] = nil
                local wc = {}
                wc.__index = wc
                function wc:extend(sub)
                    sub = sub or {}
                    sub.__index = sub
                    return setmetatable(sub, { __index = self })
                end
                package.loaded["dispatcher"] = { registerAction = function() end }
                package.loaded["document/documentregistry"] = { addAuxProvider = function() end }
                package.loaded["ui/widget/infomessage"] = { new = function(_c, o) return o or {} end }
                package.loaded["ui/network/manager"] = {
                    isConnected = function() return true end,
                    runWhenConnected = function(_s, fn) if type(fn) == "function" then fn() end end,
                }
                package.loaded["ui/uimanager"] = makeMockUIManager()
                package.loaded["ui/widget/container/widgetcontainer"] = wc
                local ok_m, mod = pcall(require, "main")
                for _, name in ipairs(stub_names) do
                    package.loaded[name] = saved_loaded[name]
                    package.preload[name] = saved_preload[name]
                end
                assert(ok_m, tostring(mod))
                return mod
            end
            local MangaAlpha = loadMainIsolated()
            local plugin = setmetatable({ storage = Storage, storage_opts = storage_opts, api_client = api }, { __index = MangaAlpha })
            local sync_ok
            plugin:syncAuthCapabilitiesAndSettings({ skip_network_check = true, cb = function(ok) sync_ok = ok end })
            assert.is_true(sync_ok)
            assert.are.equal("alice", Storage.loadConfig(storage_opts).auth.username)
            assert.are.equal(scope_alice, api.scope_key)

            -- 2. EinkShell preserves username, never degrades api_client.scope_key to "default",
            --    dynamically wires SettingsView -> OfflineDownloader, and cancels/resets downloader on logout/switch.
            local ui_mgr = makeMockUIManager()
            local shell = EinkShell:new{
                storage = Storage,
                storage_opts = storage_opts,
                api_client = api,
                ui_manager = ui_mgr,
                network_mgr = { isConnected = function() return true end },
                screen = makeMockScreen(1072, 1448, 300),
            }
            assert.are.equal("alice", shell.auth.username)
            assert.are.equal(scope_alice, shell:_resolveOfflineScopeKey())

            -- Verify _resolveOfflineScopeKey never clobbers api_client's real scope_key with "default" even if auth.username is cleared.
            shell.auth.username = nil
            shell.user_id = nil
            api.username = nil
            api.scope_key = scope_alice
            assert.are.equal(scope_alice, shell:_resolveOfflineScopeKey())
            assert.are.equal(scope_alice, api.scope_key)
            shell.auth.username = "alice"
            api.username = "alice"

            -- Open Settings tab BEFORE downloader exists, then create downloader -> SettingsView resolves it dynamically!
            shell:switchTab("settings")
            local sv = shell._embedded_settings
            assert.is_nil(shell.offline_downloader)
            local dl_alice = shell:_getOfflineDownloader()
            assert.is_table(dl_alice)
            assert.are.equal(scope_alice, dl_alice.scope_key)
            assert.are.equal(dl_alice, sv:_resolveOfflineDownloader())

            -- Spy on cancelAll to confirm logout/account switch destroys old downloader!
            local cancel_calls = 0
            local orig_cancel = dl_alice.cancelAll
            dl_alice.cancelAll = function(self_dl)
                cancel_calls = cancel_calls + 1
                return orig_cancel(self_dl)
            end

            -- Logout via Storage.clearAuth clears username & shell auth change resets downloader.
            assert.is_true(Storage.clearAuth(storage_opts))
            assert.are.equal("", Storage.loadConfig(storage_opts).auth.username)
            shell:_handleSettingsAuthChanged({ server_url = server, api_key = "", username = "" })
            assert.is_true(cancel_calls >= 1)
            assert.is_nil(shell.offline_downloader)
            assert.is_nil(api.username)
            assert.is_nil(api.scope_key)

            -- Switch account to bob -> distinct scope_key, fresh downloader, dynamic SettingsView resolves new bob downloader!
            shell:_onAuthenticated({ server_url = server, api_key = "fk115_bob_key", username = "bob" })
            assert.are.equal("bob", shell.auth.username)
            assert.are.equal(scope_bob, shell:_resolveOfflineScopeKey())
            local dl_bob = shell:_getOfflineDownloader()
            assert.are_not.equal(dl_alice, dl_bob)
            assert.are.equal(scope_bob, dl_bob.scope_key)
            shell:switchTab("settings")
            assert.are.equal(dl_bob, shell._embedded_settings:_resolveOfflineDownloader())

            -- 3. NativeEpubBridge:_createDedicatedApiClient forwards scope_key and username.
            local captured_opts = nil
            local bridge = NativeEpubBridge.new({
                storage = Storage,
                storage_opts = storage_opts,
                api_client_factory = function(opts)
                    captured_opts = opts
                    return { _closed = false, scope_key = opts.scope_key, username = opts.username }
                end,
            })
            bridge:_createDedicatedApiClient({ scope_key = scope_bob }, api)
            assert.are.equal(scope_bob, captured_opts.scope_key)
            assert.are.equal("bob", captured_opts.username)
            shell:onCloseWidget()
        end)

        it("supports hybrid switchVolume (online->offline zero HTTP), partial cache & online /raw zoom fallback (P1-1)", function()
            local scope_key = OfflineStore.computeScopeKey("http://192.0.2.10:8080", "hybrid-user")
            -- Prepare Vol 2 completely offline.
            local v2_dir = OfflineStore.getBookDir(scope_key, "vol-2", storage_opts)
            assert.is_true(OfflineStore.atomicWritePart(v2_dir .. "/pages/0001.img", FAKE_JPEG .. "V2P1", storage_opts))
            assert.is_true(OfflineStore.writeManifest(scope_key, "vol-2", {
                book_id = "vol-2", title = "Vol 2 Offline", total_pages = 1, cached_pages = 1, complete = true,
                pages = { { number = 1, file = "pages/0001.img", width = 800, height = 1200 } },
                progress = { page = 1, completed = false, updated_at = 1700000000 },
            }, storage_opts))

            -- Prepare Vol 3 partially cached (total_pages = 3, only page 1 on disk).
            local v3_dir = OfflineStore.getBookDir(scope_key, "vol-3", storage_opts)
            assert.is_true(OfflineStore.atomicWritePart(v3_dir .. "/pages/0001.img", FAKE_JPEG .. "V3P1", storage_opts))
            assert.is_true(OfflineStore.writeManifest(scope_key, "vol-3", {
                book_id = "vol-3", title = "Vol 3 Partial", total_pages = 3, cached_pages = 1, complete = false,
                pages = { { number = 1, file = "pages/0001.img", width = 800, height = 1200 } },
                progress = { page = 1, completed = false, updated_at = 1700000000 },
            }, storage_opts))

            local http_urls = {}
            local fail_raw = false
            local pool = HttpWorker.Pool.new({
                transport = function(req, cbs)
                    http_urls[#http_urls + 1] = req.url
                    if req.url:match("/api/v1/books/vol%-1/pages$") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = '[{"number":1,"width":800,"height":1200}]' })
                    elseif req.url:match("/books/vol%-1/pages/1") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = FAKE_JPEG .. "V1P1" })
                    elseif req.url:match("/books/vol%-3/pages/2") then
                        cbs.on_done({ ok = true, status = 200, headers = {}, body = FAKE_JPEG .. "V3P2_REMOTE" })
                    elseif req.url:match("/books/vol%-2/pages/1/raw") then
                        if fail_raw then
                            cbs.on_done({ ok = false, status = 503, headers = {}, error = "offline_raw_fail" })
                        else
                            cbs.on_done({ ok = true, status = 200, headers = {}, body = FAKE_JPEG .. "V2P1_RAW_HD" })
                        end
                    else
                        cbs.on_done({ ok = false, status = 404, headers = {}, error = "unexpected_http:" .. req.url })
                    end
                end,
            })
            local api = ApiClient.new({ server_url = "http://192.0.2.10:8080", api_key = "fk115_h", pool = pool, scope_key = scope_key })

            -- 1. Open online Vol 1 via StreamReader default construction (mounts hybrid OfflinePageSource),
            --    then switchVolume -> offline Vol 2 with ZERO HTTP calls!
            local books = {
                { id = "vol-1", title = "Vol 1 Online" },
                { id = "vol-2", title = "Vol 2 Offline" },
                { id = "vol-3", title = "Vol 3 Partial" },
            }
            local reader = StreamReader.new({
                book = books[1],
                books = books,
                book_index = 1,
                api_client = api,
                storage = Storage,
                storage_opts = storage_opts,
                scope_key = scope_key,
                chrome = false,
                screen = makeMockScreen(1072, 1448, 300),
                ui_manager = makeMockUIManager(),
            })
            assert.is_true(reader.page_source:isLocal())
            assert.is_not_nil(reader.page_source.fallback_remote)
            reader:loadManifest()
            assert.is_true(#http_urls >= 1)

            local urls_before_v2 = #http_urls
            assert.is_true(reader:switchVolume(books[2], 2))
            assert.are.equal(1, reader.manifest.total_pages)
            local v2_ok, v2_bytes
            reader.page_source:fetchSlotBytes("vol-2", { page = 1 }, {}, function(ok, b) v2_ok, v2_bytes = ok, b end)
            assert.is_true(v2_ok)
            assert.are.equal(FAKE_JPEG .. "V2P1", v2_bytes)
            -- ZERO HTTP page/manifest requests for offline Vol 2 (ignore unrelated vol-1 progress/page-favorites)!
            for i = urls_before_v2 + 1, #http_urls do
                assert.is_nil(http_urls[i]:match("/books/vol%-2/pages"))
            end

            -- 2. Partial cache Vol 3: normalizeLocalManifest pads pages 2..3; page 1 local (0 HTTP), page 2 falls back to remote!
            local m3_ok, m3
            reader.page_source:getManifest("vol-3", function(ok, m) m3_ok, m3 = ok, m end)
            assert.is_true(m3_ok)
            assert.are.equal(3, m3.total_pages)
            assert.are.equal(3, #m3.pages)
            assert.are.equal(2, m3.pages[2].number)
            assert.are.equal(3, m3.pages[3].number)

            local urls_before_v3p1 = #http_urls
            local v3p1_ok, v3p1_bytes
            reader.page_source:fetchSlotBytes("vol-3", { page = 1 }, {}, function(ok, b) v3p1_ok, v3p1_bytes = ok, b end)
            assert.is_true(v3p1_ok)
            assert.are.equal(FAKE_JPEG .. "V3P1", v3p1_bytes)
            assert.are.equal(urls_before_v3p1, #http_urls) -- Page 1 served locally!

            local v3p2_ok, v3p2_bytes
            reader.page_source:fetchSlotBytes("vol-3", { page = 2 }, {}, function(ok, b) v3p2_ok, v3p2_bytes = ok, b end)
            assert.is_true(v3p2_ok)
            assert.are.equal(FAKE_JPEG .. "V3P2_REMOTE", v3p2_bytes)
            assert.are.equal(urls_before_v3p1 + 1, #http_urls) -- Page 2 delegated to remote!

            -- 3. Quadrant zoom /raw (slot_item.raw == true): hits remote /raw online, falls back to local on failure or pure offline!
            local raw_ok, raw_bytes
            reader.page_source:fetchSlotBytes("vol-2", { page = 1, raw = true }, { bypass_low_bw = true },
                function(ok, b) raw_ok, raw_bytes = ok, b end)
            assert.is_true(raw_ok)
            assert.are.equal(FAKE_JPEG .. "V2P1_RAW_HD", raw_bytes)

            fail_raw = true
            local fb_ok, fb_bytes
            reader.page_source:fetchSlotBytes("vol-2", { page = 1, raw = true }, { bypass_low_bw = true },
                function(ok, b) fb_ok, fb_bytes = ok, b end)
            assert.is_true(fb_ok)
            assert.are.equal(FAKE_JPEG .. "V2P1", fb_bytes)

            local pure_offline = OfflinePageSource.new({ offline_store = OfflineStore, scope_key = scope_key, storage_opts = storage_opts })
            local off_ok, off_bytes
            pure_offline:fetchSlotBytes("vol-2", { page = 1, raw = true }, {}, function(ok, b) off_ok, off_bytes = ok, b end)
            assert.is_true(off_ok)
            assert.are.equal(FAKE_JPEG .. "V2P1", off_bytes)
            reader:close()
        end)
    end)
end)
