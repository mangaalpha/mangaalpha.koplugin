-- Comprehensive offline unit & integration tests for ui/detail_view.lua and ui/settings_view.lua (Wave K-2 Track 3).

local lfs = require("lfs")
local Storage = require("storage")
local Launcher = require("launcher")
local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local DiagLogger = require("diag_logger")
local DetailView = require("ui/detail_view")
local SettingsView = require("ui/settings_view")

local tmp_counter = 0

local function makeTempDir(prefix)
    tmp_counter = tmp_counter + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "ma_ui_test") .. "_" .. tostring(tmp_counter)
    assert(lfs.mkdir(dir), "failed to create temp test dir: " .. dir)
    return dir
end

local function removeTree(path)
    local stat_fn = lfs.symlinkattributes or lfs.attributes
    local attr = stat_fn(path)
    if not attr then
        return
    end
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

local function writeFile(path, content)
    local fh = assert(io.open(path, "wb"))
    assert(fh:write(content))
    assert(fh:close())
end

local function readFile(path)
    local fh = assert(io.open(path, "rb"))
    local data = fh:read("*a")
    fh:close()
    return data
end

local function assertZeroEmptyFocusRows(layout)
    assert.is_table(layout)
    assert.is_true(#layout > 0, "focus layout should contain at least one row")
    for i = 1, #layout do
        local row = layout[i]
        assert.is_table(row, "focus row " .. tostring(i) .. " must be a table")
        assert.is_true(#row > 0, "focus row " .. tostring(i) .. " must not be empty")
        for j = 1, #row do
            assert.is_not_nil(row[j], "focus cell must not be nil")
        end
    end
end

local function makeMockBlitbuffer(id)
    local bb = {
        id = id,
        freed = false,
        free_count = 0,
    }
    function bb:free()
        self.freed = true
        self.free_count = self.free_count + 1
    end
    return bb
end

local function makeTrackedModalSheet()
    local calls = {
        dialogs = {},
        confirms = {},
        choices = {},
        jumps = {},
    }
    local MonoDialog = {}
    MonoDialog.__index = MonoDialog
    function MonoDialog:new(opts)
        local obj = setmetatable(opts or {}, self)
        calls.dialogs[#calls.dialogs + 1] = obj
        return obj
    end

    local modal = {
        calls = calls,
        MonoDialog = MonoDialog,
        showConfirm = function(opts)
            calls.confirms[#calls.confirms + 1] = opts
            return { _kind = "ConfirmDialog", opts = opts }
        end,
        showChoiceDialog = function(opts)
            calls.choices[#calls.choices + 1] = opts
            return { _kind = "ChoiceDialog", opts = opts }
        end,
        showJumpPageDialog = function(opts)
            calls.jumps[#calls.jumps + 1] = opts
            return { _kind = "JumpDialog", opts = opts }
        end,
    }
    return modal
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

-- ============================================================================
-- 1. DetailView Test Suite
-- ============================================================================

describe("ui/detail_view.lua", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("detail_view")
        assert(lfs.mkdir(tmp_dir .. "/data"))
        assert(lfs.mkdir(tmp_dir .. "/settings"))
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
    end)

    after_each(function()
        HttpWorker.closeAll()
        removeTree(tmp_dir)
    end)

    describe("selectContinueBook priority", function()
        it("prefers most recent IN_PROGRESS > first IN_PROGRESS > first UNREAD > first volume > nil", function()
            -- Empty series -> nil
            assert.is_nil(DetailView.selectContinueBook({}))
            assert.is_nil(DetailView.selectContinueBook(nil))

            -- Multiple IN_PROGRESS with timestamps -> pick most recent
            local books_recent = {
                { id = "b1", read_progress = { page = 12, completed = false, readDate = "2026-01-01T10:00:00Z" } },
                { id = "b2", read_progress = { page = 4, completed = false, readDate = "2026-02-15T12:00:00Z" } },
                { id = "b3", read_progress = nil },
            }
            local chosen, idx = DetailView.selectContinueBook(books_recent)
            assert.are.equal("b2", chosen.id)
            assert.are.equal(2, idx)

            -- Multiple IN_PROGRESS without timestamps -> pick first IN_PROGRESS
            local books_first_prog = {
                { id = "b1", read_progress = { page = 20, completed = true } },
                { id = "b2", read_progress = { page = 5, completed = false } },
                { id = "b3", read_progress = { page = 9, completed = false } },
            }
            chosen, idx = DetailView.selectContinueBook(books_first_prog)
            assert.are.equal("b2", chosen.id)
            assert.are.equal(2, idx)

            -- No IN_PROGRESS -> pick first UNREAD
            local books_unread = {
                { id = "b1", read_progress = { page = 24, completed = true } },
                { id = "b2", read_progress = { page = 28, completed = true } },
                { id = "b3", read_progress = nil },
                { id = "b4", read_progress = nil },
            }
            chosen, idx = DetailView.selectContinueBook(books_unread)
            assert.are.equal("b3", chosen.id)
            assert.are.equal(3, idx)

            -- All READ -> pick first volume
            local books_all_read = {
                { id = "b1", read_progress = { page = 20, completed = true } },
                { id = "b2", read_progress = { page = 22, completed = true } },
            }
            chosen, idx = DetailView.selectContinueBook(books_all_read)
            assert.are.equal("b1", chosen.id)
            assert.are.equal(1, idx)
        end)
    end)

    describe("getVersionBarMode", function()
        it("returns hidden for <=1, chips for 2..6, and modal for >6", function()
            assert.are.equal("hidden", DetailView.getVersionBarMode(nil))
            assert.are.equal("hidden", DetailView.getVersionBarMode({}))
            assert.are.equal("hidden", DetailView.getVersionBarMode({ { id = "s1" } }))

            assert.are.equal("chips", DetailView.getVersionBarMode({ { id = "s1" }, { id = "s2" } }))
            local six = {}
            for i = 1, 6 do
                six[i] = { id = "s" .. i }
            end
            assert.are.equal("chips", DetailView.getVersionBarMode(six))

            local seven = {}
            for i = 1, 7 do
                seven[i] = { id = "s" .. i }
            end
            assert.are.equal("modal", DetailView.getVersionBarMode(seven))
        end)
    end)

    describe("compact header, synopsis modal, version switch, cover prefetch & Blitbuffer free", function()
        it("renders compact header without bottom tabs/cover/authors/tags and opens full synopsis dialog", function()
            local modal = makeTrackedModalSheet()
            local shown_widgets = {}
            local ui_mgr = {
                show = function(_self, w)
                    shown_widgets[#shown_widgets + 1] = w
                end,
                close = function() end,
                setDirty = function() end,
            }

            local long_summary = string.rep("这是一段很长的漫画系列简介用于测试两行截断和完整弹窗展示。", 6)
            local view = DetailView:new{
                series_id = "ser-1",
                series = {
                    id = "ser-1",
                    booksCount = 12,
                    booksReadCount = 5,
                    metadata = {
                        title = "孤独摇滚",
                        summary = long_summary,
                    },
                },
                storage_opts = storage_opts,
                modal_sheet = modal,
                ui_manager = ui_mgr,
                screen = makeMockScreen(1072, 1448, 300),
            }

            assert.is_false(view.has_bottom_tabs)
            assert.is_false(view.has_header_cover)
            assert.is_false(view.has_author_list)
            assert.is_false(view.has_tag_cloud)
            assert.are.equal("孤独摇滚", view.series_title)
            assert.are.equal("共 12 卷 · 已读 5 卷", view.stats_text)
            assert.is_true(view.synopsis_truncated)
            assert.is_true(#view.synopsis_preview < #long_summary)
            assert.is_false(view._continue_button.enabled)
            assertZeroEmptyFocusRows(view:getFocusLayout())

            local dlg = view:openSynopsisDialog()
            assert.is_not_nil(dlg)
            assert.are.equal(1, #modal.calls.dialogs)
            assert.are.equal("孤独摇滚", modal.calls.dialogs[1].title)
            assert.are.equal(long_summary, modal.calls.dialogs[1].text)
            assert.are.equal(dlg, shown_widgets[1])
        end)

        it("loads books, preserves local_state, prefetches cold covers, and frees Blitbuffers on transitions", function()
            local pending_jobs = {}
            local cancelled_ids = {}
            local enqueued_reqs = {}
            local next_id = 0

            local mock_pool = {
                enqueue = function(_self, req, on_done)
                    next_id = next_id + 1
                    local id = next_id
                    enqueued_reqs[#enqueued_reqs + 1] = { id = id, req = req }
                    pending_jobs[id] = { req = req, on_done = on_done, cancelled = false }
                    return id
                end,
                cancel = function(_self, id)
                    cancelled_ids[id] = true
                    if pending_jobs[id] then
                        pending_jobs[id].cancelled = true
                        pending_jobs[id] = nil
                    end
                    return true
                end,
            }

            local api = ApiClient.new({
                server_url = "https://manga.example.com",
                api_key = "fk115_testkey",
                pool = mock_pool,
            })

            local decoded_bbs = {}
            local opened_calls = {}
            local modal = makeTrackedModalSheet()

            local view = DetailView:new{
                series_id = "ser-v1",
                api_client = api,
                storage_opts = storage_opts,
                modal_sheet = modal,
                screen = makeMockScreen(1072, 1448, 300),
                decode_cover_fn = function(path)
                    local bb = makeMockBlitbuffer(path)
                    decoded_bbs[#decoded_bbs + 1] = bb
                    return bb
                end,
                on_open_book = function(book, ctx)
                    opened_calls[#opened_calls + 1] = { book = book, ctx = ctx }
                end,
            }

            assert.is_true(view:load())
            -- Expect 3 API requests: getSeriesDetail, getSeriesVersions, listSeriesBooks
            assert.are.equal(3, #enqueued_reqs)

            -- Complete getSeriesDetail (id=1)
            pending_jobs[1].on_done({
                ok = true,
                status = 200,
                body = '{"id":"ser-v1","booksCount":15,"booksReadCount":2,"metadata":{"title":"测试漫画","summary":"简介内容"}}',
            })
            -- Complete getSeriesVersions (id=2) with 3 versions -> chips mode
            pending_jobs[2].on_done({
                ok = true,
                status = 200,
                body = '[{"seriesId":"ser-v1","libraryName":"国漫库"},'
                    .. '{"seriesId":"ser-v2","libraryName":"日版库"},'
                    .. '{"seriesId":"ser-v3","libraryName":"扫图库"}]',
            })
            assert.are.equal("chips", view.version_bar_mode)
            assert.are.equal(3, #view._version_chips)
            assert.is_true(view._version_chips[1].selected)
            assert.is_false(view._version_chips[2].selected)

            -- Complete listSeriesBooks (id=3)
            pending_jobs[3].on_done({
                ok = true,
                status = 200,
                body = '{"content":['
                    .. '{"id":"bk-1","seriesId":"ser-v1","metadata":{"title":"第1卷","numberSort":1},'
                    .. '"media":{"mediaProfile":"DIVINA","pagesCount":180},'
                    .. '"readProgress":{"page":180,"completed":true},"local_state":"downloaded"},'
                    .. '{"id":"bk-2","seriesId":"ser-v1","metadata":{"title":"第2卷","numberSort":2},'
                    .. '"media":{"mediaProfile":"EPUB","pagesCount":210},'
                    .. '"readProgress":{"page":45,"completed":false}}'
                    .. '],"totalPages":3,"totalElements":15}',
            })

            assert.are.equal(2, #view.books)
            assert.are.equal(3, view.total_pages)
            assert.are.equal("book", view.books[1].kind)
            assert.are.equal("downloaded", view.books[1].local_state)
            assert.are.equal("none", view.books[2].local_state)
            assert.are.equal("EPUB", view.books[2].media_profile)
            assert.are.equal(210, view.books[2].pages_count)
            assert.are.equal("bk-2", view.continue_book.id)
            assert.is_true(view._continue_button.enabled)
            assertZeroEmptyFocusRows(view:getFocusLayout())

            -- Verify cold cover requests were enqueued on LANE_PREFETCH with ?placeholder=0&defer=1 into cache/covers/
            assert.are.equal(5, #enqueued_reqs)
            local cover_req1 = enqueued_reqs[4]
            local cover_req2 = enqueued_reqs[5]
            assert.are.equal(HttpWorker.LANE_PREFETCH, cover_req1.req.lane)
            assert.is_truthy(cover_req1.req.url:find("/api/v1/books/bk%-1/thumbnail%?placeholder=0&defer=1"))
            assert.is_truthy(cover_req1.req.sink_path:find("/mangaalpha/cache/covers/book_bk%-1%.img$"))
            assert.is_nil(cover_req1.req.sink_path:find("^/tmp/mangaalpha"))

            -- Finish first cover download (leave second cover in-flight to verify cancellation!)
            pending_jobs[cover_req1.id].on_done({
                ok = true,
                status = 200,
                body = "\255\216\255\224fakejpegdata",
            })
            assert.are.equal(1, #decoded_bbs)
            local bb1 = decoded_bbs[1]
            assert.is_false(bb1.freed)
            assert.is_not_nil(lfs.attributes(cover_req1.req.sink_path))

            -- Test clicking Continue Reading button
            assert.is_true(view:openContinueBook())
            assert.are.equal(1, #opened_calls)
            assert.are.equal("bk-2", opened_calls[1].book.id)
            assert.are.equal(2, opened_calls[1].ctx.index)

            -- Switch to page 2 first, then switch version -> must cancel pending cover & free bb1
            view:goToPage(2)
            assert.are.equal(2, view.page)
            assert.is_true(cancelled_ids[cover_req2.id])
            assert.is_true(bb1.freed)
            assert.are.equal(1, bb1.free_count)

            local page2_api_req = enqueued_reqs[#enqueued_reqs]
            assert.is_truthy(page2_api_req.req.url:find("page=1"))

            -- Switch version while page 2 API call is still in-flight!
            assert.is_true(view:switchVersion("ser-v2"))
            assert.are.equal("ser-v2", view.series_id)
            assert.are.equal(1, view.page)
            assert.is_true(cancelled_ids[page2_api_req.id])
            assert.is_true(view._version_chips[2].selected)

            -- Stale late callback from page 2 must be ignored
            local reqs_after_switch = #enqueued_reqs
            assert.are.equal(2, reqs_after_switch - page2_api_req.id) -- getSeriesDetail + listSeriesBooks
            assert.is_truthy(enqueued_reqs[reqs_after_switch - 1].req.url:find("/api/v1/series/ser%-v2$"))
            assert.is_truthy(enqueued_reqs[reqs_after_switch].req.url:find("/api/v1/series/ser%-v2/books"))

            -- Complete new version books response using pure array shape
            local v2_books_id = enqueued_reqs[reqs_after_switch].id
            pending_jobs[v2_books_id].on_done({
                ok = true,
                status = 200,
                body = '[{"id":"bk-v2-1","title":"日版第1卷","pagesCount":160}]',
            })
            assert.are.equal(1, #view.books)
            assert.are.equal("bk-v2-1", view.books[1].id)
            assert.are.equal("none", view.books[1].local_state)

            -- Complete v2 cover and verify onCloseWidget frees it explicitly
            local v2_cover_id = enqueued_reqs[#enqueued_reqs].id
            pending_jobs[v2_cover_id].on_done({
                ok = true,
                status = 200,
                body = "\255\216\255\224fakejpegdata2",
            })
            local bb2 = decoded_bbs[2]
            assert.is_not_nil(bb2)
            assert.is_false(bb2.freed)

            view:onCloseWidget()
            assert.is_true(bb2.freed)
            assert.are.equal(1, bb2.free_count)
        end)

        it("renders modal version switcher when >6 versions and switches via ModalSheet.showChoiceDialog", function()
            local modal = makeTrackedModalSheet()
            local versions = {}
            for i = 1, 8 do
                versions[i] = {
                    seriesId = "ver-" .. i,
                    libraryName = "书库" .. i,
                }
            end

            local view = DetailView:new{
                series_id = "ver-1",
                versions = versions,
                storage_opts = storage_opts,
                modal_sheet = modal,
                screen = makeMockScreen(1072, 1448, 300),
            }

            assert.are.equal("modal", view.version_bar_mode)
            assert.is_not_nil(view._version_modal_button)
            assert.is_truthy(view._version_modal_button.text:find("版本: 书库1", 1, true))
            assert.is_truthy(view._version_modal_button.text:find("共 8 个", 1, true))
            assertZeroEmptyFocusRows(view:getFocusLayout())

            view:openVersionModal()
            assert.are.equal(1, #modal.calls.choices)
            assert.are.equal(8, #modal.calls.choices[1].items)

            -- Simulate choosing version 5 in choice dialog
            modal.calls.choices[1].on_select({ key = "ver-5", value = "ver-5", text = "书库5" })
            assert.are.equal("ver-5", view.series_id)
            assert.is_truthy(view._version_modal_button.text:find("版本: 书库5", 1, true))
        end)
    end)
end)

-- ============================================================================
-- 2. SettingsView Test Suite
-- ============================================================================

describe("ui/settings_view.lua", function()
    local tmp_dir
    local storage_opts
    local nm_dir
    local secret_key = "fk115_SecretUnitTestKey_1234567890" -- privacy-scan: allow-test-fixture

    before_each(function()
        Launcher.resetState()
        DiagLogger.resetDefault()
        tmp_dir = makeTempDir("settings_view")
        assert(lfs.mkdir(tmp_dir .. "/data"))
        assert(lfs.mkdir(tmp_dir .. "/settings"))
        nm_dir = tmp_dir .. "/nm"
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = secret_key,
            insecure_tls = false,
            username = "reader_admin",
            isAdmin = true,
        }, storage_opts))
    end)

    after_each(function()
        HttpWorker.closeAll()
        Launcher.resetState()
        DiagLogger.resetDefault()
        removeTree(tmp_dir)
    end)

    it("exports locked page and option constants and switches across 3 pages with zero empty focus rows", function()
        assert.are.same({ "account", "display", "plugin" }, SettingsView.PAGES)
        assert.are.same({ account = "账户", display = "显示", plugin = "插件" }, SettingsView.PAGE_LABELS)
        assert.are.equal(3, #SettingsView.DENSITY_OPTIONS)
        assert.are.equal(3, #SettingsView.TEXT_SCALE_OPTIONS)
        assert.are.equal(4, #SettingsView.REFRESH_OPTIONS)

        local view = SettingsView:new{
            device_id = "kobo-libra-2",
            storage_opts = storage_opts,
            launcher_opts = { is_kobo = false, nm_dir = nm_dir },
            screen = makeMockScreen(1072, 1448, 300),
        }

        assert.is_false(view.has_scrollbar)
        assert.are.equal("account", view.current_page)
        assertZeroEmptyFocusRows(view:getFocusLayout())

        assert.is_true(view:setPage("display"))
        assert.are.equal("display", view.current_page)
        assertZeroEmptyFocusRows(view:getFocusLayout())

        assert.is_true(view:setPage("plugin"))
        assert.are.equal("plugin", view.current_page)
        assertZeroEmptyFocusRows(view:getFocusLayout())

        local ok_bad, err_bad = view:setPage("nonexistent")
        assert.is_false(ok_bad)
        assert.are.equal("invalid_page", err_bad)

        -- Small-screen zero-scroll auto-pagination
        local tiny_view = SettingsView:new{
            device_id = "mini-eink",
            storage_opts = storage_opts,
            launcher_opts = { is_kobo = false, nm_dir = nm_dir },
            screen = makeMockScreen(600, 360, 212),
        }
        assert.is_true(#tiny_view._sub_pages > 1)
        assert.is_false(tiny_view.has_scrollbar)
        assertZeroEmptyFocusRows(tiny_view:getFocusLayout())
        tiny_view:onNextSubPage()
        assert.are.equal(2, tiny_view._sub_page)
        assertZeroEmptyFocusRows(tiny_view:getFocusLayout())
    end)

    it("never exposes plaintext api_key on account page and toggles insecure_tls atomically", function()
        local api_tls_calls = {}
        local mock_api = {
            setInsecureTls = function(_self, flag)
                api_tls_calls[#api_tls_calls + 1] = flag
            end,
        }

        local view = SettingsView:new{
            device_id = "kindle-pw5",
            storage_opts = storage_opts,
            api_client = mock_api,
            launcher_opts = { is_kobo = false, nm_dir = nm_dir },
            screen = makeMockScreen(1072, 1448, 300),
        }

        local joined = table.concat(view.rendered_texts, "\n")
        local meta = dofile("_meta.lua")
        assert.is_truthy(joined:find("https://manga.example.com:8443", 1, true))
        assert.is_truthy(joined:find("reader_admin（管理员）", 1, true))
        assert.is_truthy(joined:find("MangaAlpha KOReader 插件 v" .. tostring(meta.version), 1, true))
        assert.is_nil(joined:find(secret_key, 1, true), "plaintext api_key must never appear in UI")
        assert.is_nil(joined:find("fk115_", 1, true), "api_key prefix must never appear in UI")

        local ok, err = view:toggleInsecureTls(true)
        assert.is_true(ok)
        assert.is_nil(err)
        assert.are.same({ true }, api_tls_calls)

        local reloaded = Storage.loadConfig(storage_opts)
        assert.is_true(reloaded.auth.insecure_tls)
        assert.are.equal(secret_key, reloaded.auth.api_key)
    end)

    it("imports mangaalpha.txt via UsbAuth and updates ApiClient without leaking secret key", function()
        local usb_dir = tmp_dir .. "/usb"
        assert(lfs.mkdir(usb_dir))
        local new_key = "fk115_NewImportedKey_0987654321ab" -- privacy-scan: allow-test-fixture
        writeFile(usb_dir .. "/mangaalpha.txt", "https://new-host.example.com/\n" .. new_key .. "\ninsecure_tls=1\n")

        local applied_auth = nil
        local auth_events = {}
        local mock_api = {
            applyAuthConfig = function(_self, auth)
                applied_auth = auth
            end,
        }

        local view = SettingsView:new{
            device_id = "kobo-clara",
            storage_opts = storage_opts,
            usb_auth_opts = { roots = { usb_dir } },
            api_client = mock_api,
            on_auth_changed = function(reason, auth)
                auth_events[#auth_events + 1] = { reason = reason, auth = auth }
            end,
        }

        local res = view:importUsbAuth()
        assert.is_true(res.imported)
        assert.is_true(res.removed)
        assert.is_nil(lfs.attributes(usb_dir .. "/mangaalpha.txt"))
        assert.are.equal("https://new-host.example.com", applied_auth.server_url)
        assert.are.equal(new_key, applied_auth.api_key)
        assert.are.equal(1, #auth_events)
        assert.are.equal("usb_import", auth_events[1].reason)

        local joined = table.concat(view.rendered_texts, "\n")
        assert.is_nil(joined:find(new_key, 1, true))
        assert.is_nil(joined:find(usb_dir, 1, true))
    end)

    it("flushes progress_outbox BEFORE clearing auth on confirmed logout", function()
        -- Queue an offline progress item
        assert(Storage.enqueueProgress({
            book_id = "bk-99",
            page = 14,
            completed = false,
            client_ts = 1770000100,
        }, storage_opts))

        local events = {}
        local requests = {}
        local pool = HttpWorker.Pool.new({
            transport = function(req, callbacks)
                requests[#requests + 1] = req
                events[#events + 1] = req.method .. ":" .. req.url
                -- Verify API key is STILL present during outbox flush!
                assert.are.equal(secret_key, req.headers["X-API-Key"])
                if req.method == "GET" then
                    callbacks.on_done({
                        ok = true,
                        status = 200,
                        headers = {},
                        body = '{"id":"bk-99","readProgress":{"page":3,"completed":false,"lastModified":"2026-01-01T00:00:00Z"}}',
                    })
                    return
                end
                if req.method == "PATCH" then
                    callbacks.on_done({
                        ok = true,
                        status = 204,
                        headers = {},
                        body = "",
                    })
                    return
                end
                callbacks.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
            end,
        })

        local api = ApiClient.new({
            server_url = "https://manga.example.com:8443",
            api_key = secret_key,
            device_id = "boox-leaf",
            pool = pool,
            storage = Storage,
            storage_opts = storage_opts,
        })

        local modal = makeTrackedModalSheet()
        local view = SettingsView:new{
            device_id = "boox-leaf",
            storage_opts = storage_opts,
            api_client = api,
            modal_sheet = modal,
            on_auth_changed = function(reason)
                events[#events + 1] = "auth_changed:" .. tostring(reason)
            end,
            on_switch_server = function(info)
                events[#events + 1] = "switch_server:" .. tostring(info.reason)
            end,
        }

        -- Step 1: unconfirmed logout shows confirm dialog and keeps auth intact
        local ok_unconfirmed, reason = view:logout(false)
        assert.is_false(ok_unconfirmed)
        assert.are.equal("confirmation_required", reason)
        assert.are.equal(1, #modal.calls.confirms)
        assert.are.equal(secret_key, Storage.loadConfig(storage_opts).auth.api_key)

        -- Step 2: confirm dialog executes flush BEFORE clearAuth
        modal.calls.confirms[1].on_confirm()

        assert.are.equal(2, #requests)
        assert.are.equal("GET", requests[1].method)
        assert.are.equal("PATCH", requests[2].method)
        assert.are.equal("auth_changed:logout", events[3])
        assert.are.equal("switch_server:logout", events[4])

        -- Outbox flushed & auth cleared on disk
        assert.are.same({}, Storage.loadProgressOutbox(storage_opts))
        assert.are.equal("", Storage.loadConfig(storage_opts).auth.api_key)
        assert.are.equal("", api.api_key)
    end)

    it("writes display prefs strictly to cfg.devices[device_id].device_prefs and never pollutes cfg.global", function()
        -- Seed cfg.global with sentinel values to verify untouched isolation
        local initial_cfg = Storage.loadConfig(storage_opts)
        initial_cfg.global.reading_direction = "rtl"
        assert(Storage.saveConfig(initial_cfg, storage_opts))

        local dirty_calls = {}
        local prefs_changes = {}
        local view = SettingsView:new{
            device_id = "kobo-elipsa-2e",
            storage_opts = storage_opts,
            ui_manager = {
                setDirty = function(_self, target, mode)
                    dirty_calls[#dirty_calls + 1] = { target = target, mode = mode }
                end,
            },
            on_prefs_changed = function(k, v)
                prefs_changes[#prefs_changes + 1] = { k = k, v = v }
            end,
        }

        view:setPage("display")
        assert.is_true((view:setDevicePref("grid_density", "compact")))
        assert.is_true((view:setDevicePref("text_scale", 1.15)))
        assert.is_true((view:setDevicePref("auto_full_refresh_pages", 10)))

        local reloaded = Storage.loadConfig(storage_opts)
        -- Strictly isolated under cfg.devices[device_id].device_prefs
        local node = reloaded.devices["kobo-elipsa-2e"]
        assert.is_table(node)
        assert.are.equal("compact", node.device_prefs.grid_density)
        assert.are.equal(1.15, node.device_prefs.text_scale)
        assert.are.equal(10, node.device_prefs.auto_full_refresh_pages)

        -- cfg.global MUST remain completely unpolluted
        assert.are.same({ reading_direction = "rtl" }, reloaded.global)
        assert.is_nil(reloaded.global.grid_density)
        assert.is_nil(reloaded.global.text_scale)
        assert.is_nil(reloaded.global.auto_full_refresh_pages)
        assert.are.equal(3, #prefs_changes)

        -- Manual full refresh
        view:triggerFullRefresh()
        local last_dirty = dirty_calls[#dirty_calls]
        assert.are.equal("all", last_dirty.target)
        assert.are.equal("full", last_dirty.mode)
    end)

    it("clears cache/ (including .sdr) via clearTempCache() while preserving 100% of downloads/ and state/", function()
        local zones = assert(Storage.ensureZones(storage_opts))
        -- Populate cache/covers and cache/epub_temp (including .sdr sidecar dir)
        writeFile(zones.covers .. "/book_1.img", string.rep("A", 1200))
        writeFile(zones.epub_temp .. "/vol1.epub", string.rep("B", 2400))
        assert(lfs.mkdir(zones.epub_temp .. "/vol1.sdr"))
        writeFile(zones.epub_temp .. "/vol1.sdr/metadata.epub.lua", "return { percent_finished = 0.5 }\n")

        -- Populate downloads/ and state/ (MUST remain untouched!)
        local dl_file = zones.downloads .. "/offline_book_42.cbz"
        local state_outbox = zones.state .. "/progress_outbox.lua"
        local state_index = zones.state .. "/offline_index.lua"
        writeFile(dl_file, "OFFLINE_ARCHIVE_BYTES_12345")
        writeFile(state_outbox, "return { ['42'] = { book_id = '42', page = 9 } }\n")
        writeFile(state_index, "return { version = 1 }\n")

        local cleared_events = {}
        local view = SettingsView:new{
            device_id = "pocketbook-era",
            storage_opts = storage_opts,
            on_cache_cleared = function(res)
                cleared_events[#cleared_events + 1] = res
            end,
        }

        -- Verify computeStorageUsage before clearing
        local before_usage = view:computeStorageUsage()
        assert.are.equal(1200, before_usage.covers_bytes)
        assert.is_true(before_usage.epub_temp_bytes > 2400)
        assert.are.equal(before_usage.covers_bytes + before_usage.epub_temp_bytes, before_usage.cache_bytes)
        assert.are.equal(27, before_usage.downloads_bytes)

        -- Clear temp cache
        local res = view:clearTempCache()
        assert.is_true(res.ok)
        assert.are.equal(3, res.removed_files)
        assert.are.equal(before_usage.cache_bytes, res.freed_bytes)
        assert.are.equal(1, #cleared_events)

        -- cache/ emptied (and subdirs recreated), .sdr gone
        assert.is_nil(lfs.attributes(zones.covers .. "/book_1.img"))
        assert.is_nil(lfs.attributes(zones.epub_temp .. "/vol1.epub"))
        assert.is_nil(lfs.attributes(zones.epub_temp .. "/vol1.sdr"))
        assert.are.equal("directory", lfs.attributes(zones.covers, "mode"))
        assert.are.equal("directory", lfs.attributes(zones.epub_temp, "mode"))

        -- downloads/ and state/ 100% preserved!
        assert.are.equal("OFFLINE_ARCHIVE_BYTES_12345", readFile(dl_file))
        assert.are.equal("return { ['42'] = { book_id = '42', page = 9 } }\n", readFile(state_outbox))
        assert.are.equal("return { version = 1 }\n", readFile(state_index))

        local after_usage = view:computeStorageUsage()
        assert.are.equal(0, after_usage.cache_bytes)
        assert.are.equal(27, after_usage.downloads_bytes)
    end)

    it("hides NickelMenu block when unsupported and performs real install/uninstall + direct-launch switch when supported", function()
        -- Case A: Unsupported device (non-Kobo) -> completely hidden
        local non_kobo_dev = {
            isKobo = function(self_d)
                assert.is_table(self_d)
                return false
            end,
        }
        local hidden_view = SettingsView:new{
            device_id = "kindle-scribe",
            storage_opts = storage_opts,
            device = non_kobo_dev,
            launcher_opts = { nm_dir = nm_dir },
        }
        hidden_view:setPage("plugin")
        assert.is_false(hidden_view.nickelmenu_visible)
        assert.is_nil(hidden_view._nm_install_button)
        assert.is_nil(hidden_view._nm_uninstall_button)
        assert.is_nil(hidden_view._exit_to_native_toggle)
        local hidden_text = table.concat(hidden_view.rendered_texts, "\n")
        assert.is_nil(hidden_text:find("NickelMenu", 1, true))
        assert.is_truthy(hidden_text:find("独立保留，不受清缓存影响", 1, true))
        assertZeroEmptyFocusRows(hidden_view:getFocusLayout())

        -- Case B: Kobo with real nm_dir -> visible, installable, uninstallable, direct-launch button
        assert(lfs.mkdir(nm_dir))
        local is_kobo_colon_checked = false
        local kobo_dev = {
            isKobo = function(self_d)
                assert.is_table(self_d)
                is_kobo_colon_checked = true
                return true
            end,
        }
        Launcher.state.direct_launch = true
        local switched_to_koreader = false

        local kobo_view = SettingsView:new{
            device_id = "kobo-libra-colour",
            storage_opts = storage_opts,
            device = kobo_dev,
            launcher_opts = { nm_dir = nm_dir },
            on_exit_to_koreader = function()
                switched_to_koreader = true
            end,
        }
        kobo_view:setPage("plugin")
        assert.is_true(is_kobo_colon_checked)
        assert.is_true(kobo_view.nickelmenu_visible)
        assert.is_not_nil(kobo_view._nm_install_button)
        assert.is_nil(kobo_view._nm_uninstall_button)
        assert.is_not_nil(kobo_view._exit_to_native_toggle)
        assert.is_true(kobo_view._exit_to_native_toggle.checked) -- default true
        assert.is_not_nil(kobo_view._switch_koreader_button)
        assertZeroEmptyFocusRows(kobo_view:getFocusLayout())

        -- Real install creates nm_dir/mangaalpha
        local ok_ins, err_ins = kobo_view:installNickelMenu()
        assert.is_true(ok_ins)
        assert.is_nil(err_ins)
        assert.are.equal("file", lfs.attributes(nm_dir .. "/mangaalpha", "mode"))
        assert.is_not_nil(kobo_view._nm_uninstall_button)
        assert.is_nil(kobo_view._nm_install_button)

        -- Toggle exit_to_native writes to device_prefs, not global
        assert.is_true((kobo_view:setDevicePref("exit_to_native", false)))
        local cfg = Storage.loadConfig(storage_opts)
        assert.is_false(cfg.devices["kobo-libra-colour"].device_prefs.exit_to_native)
        assert.is_nil(cfg.global.exit_to_native)

        -- Direct-launch button switches to KOReader
        assert.is_true(kobo_view:exitToKoreader())
        assert.is_true(switched_to_koreader)
        assert.is_false(Launcher.isDirectLaunch())

        -- Real uninstall removes nm_dir/mangaalpha
        local ok_un, err_un = kobo_view:uninstallNickelMenu()
        assert.is_true(ok_un)
        assert.is_nil(err_un)
        assert.is_nil(lfs.attributes(nm_dir .. "/mangaalpha"))
        assert.is_not_nil(kobo_view._nm_install_button)
        assertZeroEmptyFocusRows(kobo_view:getFocusLayout())
    end)

    it("uploads diagnostic report via diag:uploadNow('manual-settings') and redacts secrets on error", function()
        local diag = DiagLogger.new({
            device_id = "kobo-sage",
            secrets_provider = function()
                return { api_key = secret_key, server_url = "https://manga.example.com:8443" }
            end,
        })
        diag:record("INFO", "settings", "user opened plugin settings")

        local probe_calls = {}
        local mock_api = {
            postEinkProbe = function(_self, dev_id, label, report, cb)
                probe_calls[#probe_calls + 1] = {
                    device_id = dev_id,
                    label = label,
                    report = report,
                }
                cb(true, { ok = true })
            end,
        }

        local view = SettingsView:new{
            device_id = "kobo-sage",
            storage_opts = storage_opts,
            api_client = mock_api,
            diag = diag,
        }
        view:setPage("plugin")

        local cb_ok = nil
        view:uploadDiagReport(function(ok)
            cb_ok = ok
        end)

        assert.is_true(cb_ok)
        assert.are.equal(1, #probe_calls)
        assert.are.equal("manual-settings", probe_calls[1].label)
        assert.is_truthy(view.status_text:find("上传成功", 1, true))

        -- Failure case with secret in error string must redact secret from status_text
        local fail_api = {
            postEinkProbe = function(_self, _dev_id, _label, _report, cb)
                cb(false, "401 rejected key=" .. secret_key)
            end,
        }
        view.api_client = fail_api
        local fail_ok = nil
        view:uploadDiagReport(function(ok)
            fail_ok = ok
        end)
        assert.is_false(fail_ok)
        assert.is_nil(view.status_text:find(secret_key, 1, true))
        assert.is_truthy(view.status_text:find("[REDACTED]", 1, true))
    end)

    it("flushes progress_outbox on switchServer and honors injected Track-1 Theme/Widgets/ModalSheet contracts", function()
        local flushed = false
        local switched_info = nil
        local mock_api = {
            flushProgressOutbox = function(_self, st, s_opts, cb)
                assert.are.equal(Storage, st)
                assert.are.equal(storage_opts, s_opts)
                flushed = true
                cb(true, { total = 1, flushed = 1, discarded = 0, failed = 0 })
            end,
        }

        local counters = {
            buttons = 0,
            chips = 0,
            toggles = 0,
            headers = 0,
            grid_layout = 0,
            static_grid = 0,
            pager_bar = 0,
            jump_dialog = 0,
        }
        local function makeCounterCls(field)
            local cls = {}
            cls.__index = cls
            function cls:new(o)
                counters[field] = counters[field] + 1
                return setmetatable(o or {}, self)
            end
            return cls
        end

        local injected_theme = {
            RADIUS = 0,
            BORDER_THIN = 1,
            BORDER_THICK = 2,
            clampTextScale = function(s)
                return s or 1.0
            end,
            scaleFont = function(pt, s)
                return math.floor(pt * (s or 1.0))
            end,
            getScreenMetrics = function()
                return { w = 1072, h = 1448, dpi = 300, is_landscape = false }
            end,
            formatItemBadge = function(item)
                return "BADGE:" .. tostring(item.id)
            end,
            MonoButton = makeCounterCls("buttons"),
            MonoChip = makeCounterCls("chips"),
            MonoToggleRow = makeCounterCls("toggles"),
            MonoHeader = makeCounterCls("headers"),
        }

        local injected_grid_cls = {}
        injected_grid_cls.__index = injected_grid_cls
        function injected_grid_cls:new(o)
            counters.static_grid = counters.static_grid + 1
            o = o or {}
            o._covers = {}
            return setmetatable(o, self)
        end
        function injected_grid_cls:setItems(items, layout)
            self.items = items
            self.layout = layout
        end
        function injected_grid_cls:setCoverBlitbuffer(key, bb)
            self._covers[key] = bb
        end
        function injected_grid_cls:getFocusLayout()
            return {}
        end
        function injected_grid_cls:freeCovers()
            for k, bb in pairs(self._covers) do
                bb:free()
                self._covers[k] = nil
            end
        end

        local injected_pager_cls = {}
        injected_pager_cls.__index = injected_pager_cls
        function injected_pager_cls:new(o)
            counters.pager_bar = counters.pager_bar + 1
            o = o or {}
            o.prev_button = { _kind = "Prev" }
            o.jump_button = { _kind = "Jump" }
            o.next_button = { _kind = "Next" }
            return setmetatable(o, self)
        end
        function injected_pager_cls:getFocusLayout()
            return { { self.prev_button, self.jump_button, self.next_button } }
        end

        local injected_widgets = {
            computeGridLayout = function()
                counters.grid_layout = counters.grid_layout + 1
                return {
                    cols = 3, rows = 2, page_size = 6,
                    card_w = 300, card_h = 440, cover_w = 296, cover_h = 400,
                    title_h = 40, gap_x = 12, gap_y = 12, pad_x = 16, pad_y = 12,
                }
            end,
            StaticGrid = injected_grid_cls,
            EinkPagerBar = injected_pager_cls,
        }

        local modal = makeTrackedModalSheet()
        local orig_jump = modal.showJumpPageDialog
        modal.showJumpPageDialog = function(opts)
            counters.jump_dialog = counters.jump_dialog + 1
            return orig_jump(opts)
        end

        local settings = SettingsView:new{
            device_id = "kobo-forma",
            storage_opts = storage_opts,
            api_client = mock_api,
            theme = injected_theme,
            modal_sheet = modal,
            on_switch_server = function(info)
                switched_info = info
            end,
        }
        assert.is_true(counters.headers > 0)
        assert.is_true(counters.toggles > 0)
        assert.is_true(counters.buttons > 0)
        settings:setPage("display")
        assert.is_true(counters.chips > 0)

        settings:switchServer()
        assert.is_true(flushed)
        assert.is_table(switched_info)
        assert.is_true(switched_info.flushed)

        local detail = DetailView:new{
            series_id = "ser-injected",
            total_pages = 4,
            storage_opts = storage_opts,
            theme = injected_theme,
            widgets = injected_widgets,
            modal_sheet = modal,
        }
        assert.is_true(counters.grid_layout > 0)
        assert.is_true(counters.static_grid > 0)
        assert.is_true(counters.pager_bar > 0)
        assertZeroEmptyFocusRows(detail:getFocusLayout())

        detail:openJumpPageDialog()
        assert.are.equal(1, counters.jump_dialog)
        modal.calls.jumps[1].on_jump(3)
        assert.are.equal(3, detail.page)
        detail:onNextPage()
        assert.are.equal(4, detail.page)
        detail:onPrevPage()
        assert.are.equal(3, detail.page)

        -- Stale late Blitbuffer attach after close must immediately free the Blitbuffer
        detail:onClose()
        local late_bb = makeMockBlitbuffer("stale-late")
        assert.is_false(detail:_attachCover("bk-stale", late_bb, detail._req_gen))
        assert.is_true(late_bb.freed)
        assert.are.equal(1, late_bb.free_count)
    end)

    it("supports KOReader (nil, ev) header/pager/grid dispatch, blank-area tap safety, and DetailView onShowingReader", function()
        local Theme = require("ui/theme")
        local Widgets = require("ui/widgets")
        local ModalSheet = require("ui/modal_sheet")

        local function dispatchKoTap(widget, pos)
            local ev = { ges = "tap", pos = { x = pos.x, y = pos.y, w = 0, h = 0 } }
            return widget:handleEvent({
                handler = "onTapSelect",
                args = { [1] = nil, [2] = ev, n = 2 },
            })
        end

        local function makePaintBB()
            return {
                paintRect = function() end,
                paintText = function() end,
                blitFrom = function() end,
            }
        end

        local bb = makePaintBB()
        local closed_widgets = {}
        local ui_mgr = {
            show = function() end,
            close = function(_self, w) closed_widgets[#closed_widgets + 1] = w end,
            setDirty = function() end,
            scheduleIn = function() end,
            unschedule = function() end,
        }

        -- 1. SettingsView: _ordered_touch_zones non-nil & MonoHeader back button responds to (nil, ev)
        local back_fired = false
        local settings = SettingsView:new{
            device_id = "kobo-aura-one",
            storage_opts = storage_opts,
            theme = Theme,
            modal_sheet = ModalSheet,
            ui_manager = ui_mgr,
            screen = makeMockScreen(1072, 1448, 300),
            on_back = function() back_fired = true end,
        }
        assert.is_table(settings._ordered_touch_zones)
        assert.is_table(settings.ges_events)
        settings._header_widget:paintTo(bb, 0, 0)
        local bd = settings._back_button.dimen
        assert.is_true(dispatchKoTap(settings._header_widget, {
            x = bd.x + math.floor(bd.w / 2),
            y = bd.y + math.floor(bd.h / 2),
        }))
        assert.is_true(back_fired)

        -- 2. DetailView: _ordered_touch_zones non-nil, synopsis dialog sets message, pager/grid (nil, ev), onShowingReader
        local detail = DetailView:new{
            series_id = "ser-ko-1",
            series = {
                id = "ser-ko-1",
                booksCount = 2,
                metadata = { title = "测试", summary = "完整简介内容" },
            },
            page = 1,
            total_pages = 3,
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui_mgr,
            screen = makeMockScreen(1072, 1448, 300),
        }
        assert.is_table(detail._ordered_touch_zones)
        assert.is_table(detail.ges_events)

        local syn_dlg = detail:openSynopsisDialog()
        assert.are.equal("完整简介内容", syn_dlg.message)
        syn_dlg:paintTo(bb, 0, 0)
        local syn_close_btn = syn_dlg.button_rows[1][1]
        assert.is_true(dispatchKoTap(syn_dlg, {
            x = syn_close_btn.dimen.x + math.floor(syn_close_btn.dimen.w / 2),
            y = syn_close_btn.dimen.y + math.floor(syn_close_btn.dimen.h / 2),
        }))
        assert.is_true(syn_dlg._closed)

        detail.pager_bar:paintTo(bb, 0, 1300)
        local nd = detail.pager_bar.next_button.dimen
        assert.is_true(dispatchKoTap(detail.pager_bar, {
            x = nd.x + math.floor(nd.w / 2),
            y = nd.y + math.floor(nd.h / 2),
        }))
        assert.are.equal(2, detail.page)

        local cover_bb = makeMockBlitbuffer("cov-1")
        detail._owned_covers["b1"] = cover_bb
        assert.is_true(detail:onShowingReader())
        assert.is_true(cover_bb.freed)
        assert.are.equal(detail, closed_widgets[#closed_widgets])
    end)

    it("fits 1-line multiline MonoButton tightly and re-paginates DetailView if async metadata shrinks page_size", function()
        local Theme = require("ui.theme")
        local Widgets = require("ui.widgets")

        -- 1. Single-line multiline MonoButton should not reserve blank extra rows
        local btn1 = Theme.MonoButton:new{
            text = "短简介",
            width = 800,
            bordersize = 0,
            font_size = 13,
            multiline = true,
            max_lines = 2,
            padding_h = 0,
            padding_v = 2,
        }
        local btn2 = Theme.MonoButton:new{
            text = "第一行简介\n第二行简介",
            width = 800,
            bordersize = 0,
            font_size = 13,
            multiline = true,
            max_lines = 2,
            padding_h = 0,
            padding_v = 2,
        }
        assert.is_true(btn1:getSize().h < btn2:getSize().h)

        -- 2. Async versions arrival shrinking grid page_size triggers clean re-fetch so no volumes are orphaned
        local list_calls = {}
        local pending_versions_cb = nil
        local api = {
            getSeriesDetail = function(_self, _sid, cb)
                cb(true, { id = "s-shrink", name = "测试漫画", booksCount = 6 })
            end,
            getSeriesVersions = function(_self, _sid, cb)
                pending_versions_cb = cb
            end,
            listSeriesBooks = function(_self, _sid, params, cb)
                list_calls[#list_calls + 1] = { page = params.page, size = params.size }
                local sz = params.size or 6
                local items = {}
                for i = 1, math.min(sz, 6) do
                    items[i] = { id = "b-" .. i, name = "Vol.0" .. i, number = i, media = { pagesCount = 10 } }
                end
                cb(true, {
                    content = items,
                    totalElements = 6,
                    totalPages = math.ceil(6 / sz),
                })
            end,
            getBookCoverUrl = function(_self, bid) return "http://127.0.0.1/books/" .. bid .. "/thumbnail" end,
        }
        -- Craft a viewport where header without version chips fits 2 rows (6 cards) and with version chips shrinks to 1 row (3 cards)
        local screen = makeMockScreen(1404, 1960, 300)
        local detail = DetailView:new{
            series_id = "s-shrink",
            api_client = api,
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            screen = screen,
            auto_load = true,
        }
        assert.are.equal(1, #list_calls)
        local initial_ps = detail.grid_layout.page_size
        -- Simulate version chips arriving asynchronously, increasing header height -> shrinking page_size
        assert.is_function(pending_versions_cb)
        -- Force header reserved height jump via versions + verify refetch when page_size changes
        local orig_reserved = detail._computeHeaderReservedHeight
        detail._computeHeaderReservedHeight = function(self_d)
            if self_d.version_bar_mode == "chips" then
                return 950
            end
            return orig_reserved(self_d)
        end
        pending_versions_cb(true, {
            { seriesId = "s-shrink", libraryName = "联合库", booksCount = 6 },
            { seriesId = "s-alt", libraryName = "本地库", booksCount = 4 },
        })
        assert.is_true(detail.grid_layout.page_size < initial_ps)
        assert.are.equal(2, #list_calls)
        assert.are.equal(detail.grid_layout.page_size, list_calls[2].size)
        assert.are.equal(math.ceil(6 / detail.grid_layout.page_size), detail.total_pages)
    end)

    it("supports embedded SettingsView with top actions, lockscreen_manga_cover, and keep_wifi_alive strictly in device_prefs", function()
        local Theme = require("ui.theme")
        local initial_cfg = Storage.loadConfig(storage_opts)
        initial_cfg.global.reading_direction = "rtl"
        assert(Storage.saveConfig(initial_cfg, storage_opts))

        local search_opened = 0
        local exit_clicked = 0
        local lockscreen_events = {}
        local wifi_events = {}
        local plugin_restored = 0

        local embedded_view = SettingsView:new{
            embedded = true,
            viewport_w = 1072,
            viewport_h = 1280,
            device_id = "kobo-aura-one",
            storage_opts = storage_opts,
            theme = Theme,
            screen = makeMockScreen(1072, 1448, 300),
            on_open_search = function() search_opened = search_opened + 1 end,
            on_exit_app = function() exit_clicked = exit_clicked + 1 end,
            on_lockscreen_cover_toggled = function(v) lockscreen_events[#lockscreen_events + 1] = v end,
            on_keep_wifi_alive_toggled = function(v) wifi_events[#wifi_events + 1] = v end,
        }

        assert.is_true(embedded_view.embedded)
        assert.is_false(embedded_view.covers_fullscreen)
        assert.is_nil(embedded_view._header_widget)
        assert.is_nil(embedded_view._back_button)
        assert.are.equal(1280, embedded_view:getSize().h)
        assert.is_not_nil(embedded_view._search_action_button)
        assert.is_not_nil(embedded_view._exit_app_button)
        assert.are.equal("搜索漫画", embedded_view._search_action_button.text)
        assert.are.equal("退出 MangaAlpha", embedded_view._exit_app_button.text)
        assert.are.equal(Theme.BORDER_THICK, embedded_view._exit_app_button.bordersize)

        -- Paint and dispatch real coordinates via onTap on [搜索漫画], [退出 MangaAlpha], and sub-tabs.
        local bb = { paintRect = function() end, paintText = function() end, blitFrom = function() end }
        embedded_view:paintTo(bb, 0, 44)
        local sb = embedded_view._search_action_button.dimen
        local eb = embedded_view._exit_app_button.dimen
        assert.is_true(embedded_view:onTap({ pos = { x = sb.x + 10, y = sb.y + 10 } }))
        assert.is_true(embedded_view:onTap({ pos = { x = eb.x + 10, y = eb.y + 10 } }))
        assert.are.equal(1, search_opened)
        assert.are.equal(1, exit_clicked)

        -- Default values are true; switch to display tab and toggle lockscreen_manga_cover -> false.
        assert.is_true(embedded_view.device_prefs.lockscreen_manga_cover)
        assert.is_true(embedded_view.device_prefs.keep_wifi_alive)
        embedded_view:setPage("display")
        assert.is_not_nil(embedded_view._lockscreen_cover_toggle)
        assert.is_true(embedded_view._lockscreen_cover_toggle.checked)
        assert.is_true((embedded_view:setDevicePref("lockscreen_manga_cover", false)))
        assert.are.same({ false }, lockscreen_events)

        -- Switch to plugin tab and toggle keep_wifi_alive -> false.
        embedded_view:setPage("plugin")
        assert.is_not_nil(embedded_view._keep_wifi_alive_toggle)
        assert.is_true(embedded_view._keep_wifi_alive_toggle.checked)
        assert.is_true((embedded_view:setDevicePref("keep_wifi_alive", false)))
        assert.are.same({ false }, wifi_events)

        -- Verify strict isolation under cfg.devices[device_id].device_prefs; cfg.global untouched!
        local saved = Storage.loadConfig(storage_opts)
        assert.is_false(saved.devices["kobo-aura-one"].device_prefs.lockscreen_manga_cover)
        assert.is_false(saved.devices["kobo-aura-one"].device_prefs.keep_wifi_alive)
        assert.are.same({ reading_direction = "rtl" }, saved.global)
        assert.is_nil(saved.global.lockscreen_manga_cover)
        assert.is_nil(saved.global.keep_wifi_alive)

        -- Fallback to plugin:restoreLockscreenCover() when on_lockscreen_cover_toggled is omitted.
        local fallback_view = SettingsView:new{
            embedded = true,
            viewport_h = 400,
            device_id = "kobo-aura-one",
            storage_opts = storage_opts,
            theme = Theme,
            plugin = { restoreLockscreenCover = function() plugin_restored = plugin_restored + 1 end },
            screen = makeMockScreen(1072, 1448, 300),
        }
        assert.is_true((fallback_view:setDevicePref("lockscreen_manga_cover", false)))
        assert.are.equal(1, plugin_restored)
        assert.is_true(fallback_view:onNextPage())
        assert.is_true(fallback_view:onPrevPage())
        assertZeroEmptyFocusRows(fallback_view:getFocusLayout())
    end)

    it("resolves DetailView async pagination race without 1/1 lock and fits 6 covers on 7.8-inch 300-DPI", function()
        local Theme = require("ui.theme")
        local Widgets = require("ui.widgets")

        -- 1. 7.8-inch (1404x1872 @ 300 DPI) with 2-line synopsis must cleanly fit rows=2, cols=3, page_size=6.
        local aura_screen = makeMockScreen(1404, 1872, 300)
        local dv_78 = DetailView:new{
            series_id = "ser-78",
            series = {
                id = "ser-78",
                booksCount = 6,
                metadata = {
                    title = "七点八寸排版验证",
                    summary = "第一行简介文字长度测试验证排版留白。\n第二行简介文字长度测试验证六封面不裁切。",
                },
            },
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            screen = aura_screen,
        }
        assert.are.equal(3, dv_78.grid_layout.cols)
        assert.are.equal(2, dv_78.grid_layout.rows)
        assert.are.equal(6, dv_78.grid_layout.page_size)
        assert.is_true(dv_78.grid_layout.total_h <= dv_78.grid_layout.content_h)

        -- 2. Async race A: getSeriesDetail returns BEFORE _fetchBooksPage and shrinks page_size from 6 -> 3.
        -- Even when booksCount was NOT on series so stale size=6 response arrives with totalPages=1,
        -- DetailView MUST recalculate total_pages=2, slice page 1 to 3 items, and reach volumes 4..6 on page 2!
        local pending_detail_cb = nil
        local pending_books_cbs = {}
        local book_reqs = {}
        local race_api = {
            getSeriesDetail = function(_self, _sid, cb)
                pending_detail_cb = cb
                return "detail-1"
            end,
            getSeriesVersions = function(_self, _sid, cb)
                cb(true, {})
                return "ver-1"
            end,
            listSeriesBooks = function(_self, _sid, params, cb)
                local idx = #book_reqs + 1
                book_reqs[idx] = { page = params.page, size = params.size }
                pending_books_cbs[idx] = cb
                return "books-" .. idx
            end,
        }

        local dv_race = DetailView:new{
            series_id = "ser-race",
            api_client = race_api,
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            screen = aura_screen,
            auto_load = false,
        }
        local orig_hdr_h = dv_race._computeHeaderReservedHeight
        dv_race._computeHeaderReservedHeight = function(self_d)
            if self_d.series and self_d.series.metadata and self_d.series.metadata.summary ~= "" then
                return 800 -- forces page_size shrink from 6 -> 3
            end
            return orig_hdr_h(self_d)
        end

        dv_race:load()
        assert.are.equal(6, book_reqs[1].size)
        assert.is_true(dv_race._books_req_in_flight)

        -- Step A: getSeriesDetail returns first WITHOUT booksCount, shrinking page_size from 6 -> 3!
        pending_detail_cb(true, {
            id = "ser-race",
            metadata = { title = "竞态漫画", summary = "很长的简介把首屏缩成单排" },
        })
        assert.are.equal(3, dv_race.grid_layout.page_size)

        -- Step B: stale in-flight size=6 response arrives with all 6 books and server-computed totalPages=1!
        local six_books = {}
        for i = 1, 6 do
            six_books[i] = { id = "v-" .. i, metadata = { title = "第" .. i .. "卷" }, media = { pagesCount = 20 } }
        end
        pending_books_cbs[1](true, {
            content = six_books,
            totalElements = 6,
            totalPages = 1,
        })

        -- Must NOT be locked at 1/1! Must slice page 1 to 3 items and show total_pages = 2!
        assert.are.equal(2, dv_race.total_pages)
        assert.are.equal(3, #dv_race.books)
        assert.are.equal("v-1", dv_race.books[1].id)
        assert.are.equal("v-3", dv_race.books[3].id)

        -- Turning to page 2 fetches volumes 4..6 with size=3!
        dv_race:onNextPage()
        assert.are.equal(2, dv_race.page)
        assert.are.equal(1, book_reqs[#book_reqs].page)
        assert.are.equal(3, book_reqs[#book_reqs].size)
        pending_books_cbs[#pending_books_cbs](true, {
            content = { six_books[4], six_books[5], six_books[6] },
            totalElements = 6,
            totalPages = 2,
        })
        assert.are.equal(3, #dv_race.books)
        assert.are.equal("v-4", dv_race.books[1].id)
        assert.are.equal("v-6", dv_race.books[3].id)

        -- 3. Async race B: when getSeriesDetail DOES know booksCount=6 while size=6 request is still in-flight,
        -- _maybeRefetchForPageSizeChange immediately cancels old size=6 task and re-issues size=3!
        local cancelled_tasks = {}
        local race_reqs_b = {}
        local race_cbs_b = {}
        local detail_cb_b = nil
        local dv_race_b = DetailView:new{
            series_id = "ser-race-b",
            pool = {
                cancel = function(_self, tid) cancelled_tasks[tid] = true end,
            },
            api_client = {
                getSeriesDetail = function(_self, _sid, cb)
                    detail_cb_b = cb
                    return "detail-b"
                end,
                getSeriesVersions = function(_self, _sid, cb)
                    cb(true, {})
                    return "ver-b"
                end,
                listSeriesBooks = function(_self, _sid, params, cb)
                    local idx = #race_reqs_b + 1
                    race_reqs_b[idx] = { page = params.page, size = params.size }
                    race_cbs_b[idx] = cb
                    return "books-b-" .. idx
                end,
            },
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            screen = aura_screen,
            auto_load = false,
        }
        dv_race_b._computeHeaderReservedHeight = function(self_d)
            if self_d.series and self_d.series.booksCount == 6 then
                return 800
            end
            return orig_hdr_h(self_d)
        end
        dv_race_b:load()
        assert.are.equal(1, #race_reqs_b)
        assert.are.equal(6, race_reqs_b[1].size)

        detail_cb_b(true, { id = "ser-race-b", booksCount = 6, metadata = { title = "竞态B" } })
        assert.is_true(cancelled_tasks["books-b-1"])
        assert.are.equal(2, #race_reqs_b)
        assert.are.equal(3, race_reqs_b[2].size)
        assert.are.equal(2, dv_race_b.total_pages)

        -- Stale callback from cancelled books-b-1 is ignored; fresh books-b-2 populates page 1 cleanly.
        race_cbs_b[1](true, { content = six_books, totalElements = 6, totalPages = 1 })
        assert.are.equal(0, #dv_race_b.books)
        race_cbs_b[2](true, {
            content = { six_books[1], six_books[2], six_books[3] },
            totalElements = 6,
            totalPages = 2,
        })
        assert.are.equal(3, #dv_race_b.books)
        assert.are.equal(2, dv_race_b.total_pages)
    end)

    it("hardens SettingsView & DetailView focus, suspend timers, widget frees, diag cache, and LRU touch", function()
        local Theme = require("ui.theme")
        local Widgets = require("ui.widgets")

        -- 1. [A-P0-1] & [A-P1-1] & [A-P1-4] & [A-P1-8] SettingsView
        local diag_invalidated = 0
        local apply_lockscreen_calls = 0
        local restore_lockscreen_calls = 0
        local fake_diag = {
            invalidateSecretsCache = function() diag_invalidated = diag_invalidated + 1 end,
        }
        local fake_plugin = {
            applyLockscreenCover = function() apply_lockscreen_calls = apply_lockscreen_calls + 1 end,
            restoreLockscreenCover = function() restore_lockscreen_calls = restore_lockscreen_calls + 1 end,
        }
        local sv = SettingsView:new{
            embedded = true,
            device_id = "kobo-test-focus",
            storage_opts = storage_opts,
            diag = fake_diag,
            plugin = fake_plugin,
            usb_auth = {
                scanAndImport = function()
                    return {
                        imported = true,
                        removed = true,
                        auth = { server_url = "http://mynas:8080", api_key = "fk115_usb_01" },
                    }
                end,
            },
            theme = Theme,
            screen = makeMockScreen(1072, 1448, 300),
        }
        -- Embedded SettingsView disables FocusManager key interception
        assert.is_false(sv.key_events_enabled)
        assert.are.same({}, sv.key_events)

        -- Turning lockscreen_manga_cover ON with no cover on disk does NOT call applyLockscreenCover;
        -- once a valid cover exists, toggling ON calls plugin:applyLockscreenCover().
        sv:setDevicePref("lockscreen_manga_cover", false)
        assert.are.equal(1, restore_lockscreen_calls)
        sv:setDevicePref("lockscreen_manga_cover", true)
        assert.are.equal(0, apply_lockscreen_calls)
        assert(Storage.saveScreensaverCover("\255\216\255\224\000\016JFIFcover", storage_opts))
        sv:setDevicePref("lockscreen_manga_cover", true)
        assert.are.equal(1, apply_lockscreen_calls)

        -- importUsbAuth & logout both invalidate DiagLogger secrets cache
        sv:importUsbAuth()
        assert.are.equal(1, diag_invalidated)
        sv:logout(true)
        assert.are.equal(2, diag_invalidated)

        -- Out-of-bounds focus selection clamped after rebuild; replaced blocks/root freed on rebuild & close
        local blk_freed, root_freed = 0, 0
        sv._all_page_blocks = { { widget = { free = function() blk_freed = blk_freed + 1 end } } }
        sv._visible_blocks = {}
        sv[1] = { free = function() root_freed = root_freed + 1 end }
        sv.selected = { x = 99, y = 99 }
        sv:rebuild()
        assert.are.equal(1, blk_freed)
        assert.are.equal(1, root_freed)
        assert.is_true(sv.selected.y >= 1 and sv.selected.y <= #sv.layout)
        assert.is_true(sv.selected.x >= 1 and sv.selected.x <= #sv.layout[sv.selected.y])
        sv[1] = { free = function() root_freed = root_freed + 1 end }
        sv:onCloseWidget()
        assert.are.equal(2, root_freed)

        -- 2. [A-P1-4] & [A-P1-7] & [A-P1-8] & [A-P2-2] DetailView
        local unscheduled = {}
        local fake_ui = {
            show = function() end,
            close = function() end,
            setDirty = function() end,
            scheduleIn = function() end,
            unschedule = function(_s, cb) unscheduled[#unscheduled + 1] = cb end,
        }
        local touched = {}
        local orig_touch = Storage.touchCoverCache
        Storage.touchCoverCache = function(p)
            touched[#touched + 1] = p
            return orig_touch(p)
        end
        local ok_dv, err_dv = pcall(function()
            assert(Storage.ensureZones(storage_opts))
            local cover_path = Storage.getCoverCachePath("book", "bk-lru", storage_opts)
            assert(Storage.atomicWriteFile(cover_path, "\255\216\255\217JPG", storage_opts))
            assert.is_not_nil(lfs.attributes(cover_path))

            local dv = DetailView:new{
                series_id = "ser-hard",
                page = 1,
                total_pages = 1,
                storage = Storage,
                storage_opts = storage_opts,
                theme = Theme,
                widgets = Widgets,
                ui_manager = fake_ui,
                screen = makeMockScreen(1072, 1448, 300),
                decode_cover_fn = function() return makeMockBlitbuffer("bk-lru") end,
            }
            -- Single page (1/1): pager focus row must exclude disabled prev/next and include page_button!
            local focus_rows = dv:getFocusLayout()
            assertZeroEmptyFocusRows(focus_rows)
            assert.are.equal(1, #focus_rows[#focus_rows])
            assert.are.equal(dv.pager_bar.page_button, focus_rows[#focus_rows][1])

            -- Clamp out-of-bounds focus selection + free transient _header_frame without freeing reused grid
            local hdr_freed, grid_freed = 0, 0
            dv._header_frame = { free = function() hdr_freed = hdr_freed + 1 end }
            dv.grid.free = function() grid_freed = grid_freed + 1 end
            dv.selected = { x = 88, y = 88 }
            dv:rebuild()
            assert.are.equal(1, hdr_freed)
            assert.are.equal(0, grid_freed)
            assert.is_true(dv.selected.y >= 1 and dv.selected.y <= #dv.layout)
            assert.is_true(dv.selected.x >= 1 and dv.selected.x <= #dv.layout[dv.selected.y])

            -- Disk cache hit touches cover mtime for true LRU
            dv.books = { { id = "bk-lru", title = "Vol 1" } }
            dv:_loadCoversForCurrentBooks(dv._req_gen)
            assert.are.same({ cover_path }, touched)

            -- onSuspend unschedules _cover_retry_timers and cancels grid.coalescer
            local coalescer_cancelled = false
            dv.grid.coalescer = { cancel = function() coalescer_cancelled = true end }
            local retry_cb = function() end
            dv._cover_retry_timers = { [retry_cb] = true }
            assert.is_nil(dv:onSuspend())
            assert.is_true(coalescer_cancelled)
            assert.are.same({ retry_cb }, unscheduled)
            assert.is_nil(next(dv._cover_retry_timers))

            dv._header_frame = { free = function() hdr_freed = hdr_freed + 1 end }
            dv:onCloseWidget()
            assert.are.equal(2, hdr_freed)
        end)
        Storage.touchCoverCache = orig_touch
        assert.is_true(ok_dv, tostring(err_dv))
    end)
end)
