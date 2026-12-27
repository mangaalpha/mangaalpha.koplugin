--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Offline behavioral tests for single-page favorites:
- `net/page_favorites_api.lua`: path encoding, HTTP methods, JSON bodies, lanes,
  200/201/204 parsing, 404 legacy degradation vs structured not_found, 5xx errors,
  and zero forbidden CSRF headers (Origin / Referer / Sec-Fetch-Site).
- Single-page `MangaReader` background load on open + top bar star toggle.
- Dual-page spread RTL vs LTR left/right choice dialog mapping & actions.
- Legacy server (404) silent open degradation + bilingual toast & rollback.
- Network rollback, `switchVolume` stale response discard, `pending` guard.
- 600x800 @ 1.30x zh_CN / en top bar & spread dialog zero-overflow / zero-CJK.
--]]--

local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local PageFavoritesApi = require("net.page_favorites_api")
local Theme = require("ui.theme")
local I18n = require("ui.i18n")
local StreamReader = require("reader.stream_reader")

local function assertNoForbiddenHeaders(headers)
    assert.is_table(headers)
    for k in pairs(headers) do
        local low = string.lower(tostring(k))
        assert.is_not.equal("origin", low)
        assert.is_not.equal("referer", low)
        assert.is_not.equal("sec-fetch-site", low)
    end
end

local function containsCjk(str)
    if type(str) ~= "string" or str == "" then return false end
    return str:find("[\228-\233][\128-\191][\128-\191]") ~= nil
        or str:find("\239\188[\128-\191]") ~= nil
end

local function makeMockPool(handler)
    local pool = { calls = {}, pending = {} }
    function pool:enqueue(req, cb)
        local rec = { req = req, cb = cb }
        self.calls[#self.calls + 1] = rec
        if type(handler) == "function" then
            local res = handler(req, #self.calls, rec)
            if res ~= "DEFER" then cb(res) else self.pending[#self.pending + 1] = rec end
        else
            self.pending[#self.pending + 1] = rec
        end
        return "task-" .. tostring(#self.calls)
    end
    function pool:findLastPending(method, url_pat)
        for i = #self.pending, 1, -1 do
            local r = self.pending[i]
            if (not method or r.req.method == method) and (not url_pat or r.req.url:find(url_pat)) then
                return r
            end
        end
        return nil
    end
    function pool:closeAll() end
    return pool
end

local function makeApiClient(pool)
    return ApiClient.new({
        server_url = "https://manga.example.com:8443",
        api_key = "fk115_fav_test_key_0001", -- privacy-scan: allow-test-fixture
        device_id = "kobo-fav-dev",
        pool = pool,
    })
end

local function makeFakeUIManager()
    local ui = { shown = {}, closed = {}, dirty = {}, scheduled = {} }
    function ui:show(w) self.shown[#self.shown + 1] = w end
    function ui:close(w) self.closed[#self.closed + 1] = w end
    function ui:setDirty(target, mode, region)
        self.dirty[#self.dirty + 1] = { target = target, mode = mode, region = region }
    end
    function ui:scheduleIn(delay, fn) self.scheduled[fn] = delay end
    function ui:unschedule(fn) self.scheduled[fn] = nil end
    function ui:nextTick(fn) if type(fn) == "function" then fn() end end
    function ui:debounce() error("FORBIDDEN: UIManager:debounce") end
    return ui
end

local function makeMockScreen(w, h, dpi)
    return {
        w = w or 1404, h = h or 1872, dpi = dpi or 300,
        getWidth = function(s) return s.w end, getHeight = function(s) return s.h end, getDPI = function(s) return s.dpi end,
    }
end

local function makeTrackedBB(w, h)
    local bb = { w = w or 600, h = h or 800, rects = {}, texts = {}, blits = {} }
    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:getBpp() return 8 end
    function bb:paintRect(x, y, rw, rh, c) self.rects[#self.rects + 1] = { x = x, y = y, w = rw, h = rh, c = c } end
    function bb:paintText(x, y, rw, rh, txt, pt, opts)
        self.texts[#self.texts + 1] = { x = x, y = y, w = rw, h = rh, text = tostring(txt or ""), pt = pt, opts = opts }
    end
    function bb:blitFrom() end
    function bb:free() end
    return bb
end

local function makeMockReaderSettings(initial)
    local cfg = {}
    for k, v in pairs(StreamReader.DEFAULT_SETTINGS) do cfg[k] = v end
    for k, v in pairs(initial or {}) do cfg[k] = v end
    return {
        gen = 1,
        getEffective = function() return cfg, {} end,
        getRenderProfileGen = function(s) return s.gen end,
        setSetting = function(s, _sc, _sid, k, v) cfg[k] = v; s.gen = s.gen + 1; return true end,
        flushSyncNow = function() return true end,
    }
end

local function assertButtonTextFits(btn, ctx)
    assert.is_table(btn, ctx .. " missing")
    assert.is_table(btn.dimen, ctx .. " dimen missing")
    local pt = Theme.scaleFont(btn.font_size or 16, btn.text_scale or 1.0)
    local tw = Theme.measureText(tostring(btn.text or ""), pt, btn.bold == true)
    local bw = btn.border or 1
    local avail = btn.dimen.w - ((bw > 0) and (2 * (bw + 2)) or 0)
    assert.is_true(tw <= avail, string.format("[%s] %q tw=%d > avail=%d", ctx, tostring(btn.text), tw, avail))
end

local function makeReaderFixture(opts)
    opts = opts or {}
    local pool, ui, toasts = makeMockPool(opts.http_handler), makeFakeUIManager(), {}
    local books = {
        { id = "b1", title = "Vol 1", seriesId = "s1", seriesTitle = "DemoSeries" },
        { id = "b2", title = "Vol 2", seriesId = "s1", seriesTitle = "DemoSeries" },
    }
    local p = {
        { number = 1, width = 900, height = 1300 }, { number = 2, width = 900, height = 1300 },
        { number = 3, width = 900, height = 1300 }, { number = 4, width = 900, height = 1300 },
    }
    local manifests = {
        b1 = { book_id = "b1", total_pages = 4, pages = p },
        b2 = { book_id = "b2", total_pages = 3, pages = { p[1], p[2], p[3] } },
    }
    local page_source = {
        getManifest = function(_s, bid, cb)
            if manifests[bid] then cb(true, manifests[bid]) else cb(false, "missing", { status = 404 }) end
        end,
        fetchSlotBytes = function(_s, _b, _i, _p, cb) cb(true, "\255\216\255\217", { status = 200 }) end,
        prefetchPages = function() end, cancelPrefetch = function() end, close = function() end,
    }
    local reader = StreamReader.new({
        book = books[1], books = books, book_index = 1, series = { id = "s1", title = "DemoSeries" },
        api_client = makeApiClient(pool), page_source = page_source,
        image_pipeline = { decodeAndTransform = function() return makeTrackedBB(800, 1200), { bytes = 960000 } end },
        reader_settings = makeMockReaderSettings(opts.settings), ui_manager = ui,
        screen = makeMockScreen(opts.w or 1404, opts.h or 1872, opts.dpi or 300),
        device = { hasColorScreen = function() return false end, canHWDither = function() return false end },
        text_scale = opts.text_scale or 1.0,
        on_page_favorite_toast = function(msg) toasts[#toasts + 1] = msg end,
    })
    return { reader = reader, pool = pool, ui = ui, toasts = toasts }
end

-- ============================================================================
-- 1. net/page_favorites_api.lua Contract, Encoding, Headers & 404 Degradation
-- ============================================================================

describe("net/page_favorites_api.lua REST contract", function()
    after_each(function() HttpWorker.closeAll() end)

    it("encodes book IDs, sets methods/bodies/lanes, enforces zero forbidden headers, and parses responses", function()
        local pool = makeMockPool(function(req)
            assertNoForbiddenHeaders(req.headers)
            assert.are.equal("fk115_fav_test_key_0001", req.headers["X-API-Key"]) -- privacy-scan: allow-test-fixture
            assert.are.equal("kobo-fav-dev", req.headers["X-FK115-Device-Id"])
            if req.method == "GET" then
                return {
                    ok = true, status = 200,
                    body = '{"bookId":"book/a b#1","items":[{"id":"0H00000000001","pageNumber":3,"crop":[0,0,1,1]},'
                        .. '{"id":"0H00000000002","pageNumber":7}]}',
                }
            elseif req.method == "POST" then
                return {
                    ok = true, status = 201,
                    body = '{"id":"0H00000000009","bookId":"book/a b#1","pageNumber":12,"crop":[0,0,1,1]}',
                }
            end
            return { ok = true, status = 204, body = "" }
        end)
        local api = makeApiClient(pool)

        local l_ok, l_res
        PageFavoritesApi.listBookPageFavorites(api, "book/a b#1", function(ok, res) l_ok, l_res = ok, res end)
        assert.is_true(l_ok)
        assert.is_true(l_res.supported)
        assert.is_true(l_res.pages[3])
        assert.is_true(l_res.pages[7])
        assert.is_nil(l_res.pages[1])
        assert.are.equal("0H00000000001", l_res.by_page[3].id)
        assert.are.equal(2, #l_res.items)
        assert.are.equal("GET", pool.calls[1].req.method)
        assert.are.equal("https://manga.example.com:8443/api/v1/books/book%2Fa%20b%231/page-favorites",
            pool.calls[1].req.url)
        assert.are.equal(HttpWorker.LANE_PREFETCH, pool.calls[1].req.lane)

        local a_ok, a_res
        PageFavoritesApi.addPageFavorite(api, "book/a b#1", 12, { crop = { 0, 0, 1, 1 } }, function(ok, res)
            a_ok, a_res = ok, res
        end)
        assert.is_true(a_ok)
        assert.is_true(a_res.favorited)
        assert.are.equal(12, a_res.pageNumber)
        assert.are.equal("0H00000000009", a_res.item.id)
        assert.are.equal("POST", pool.calls[2].req.method)
        assert.are.equal(HttpWorker.LANE_INTERACTIVE, pool.calls[2].req.lane)
        local body = ApiClient._builtinJson.decode(pool.calls[2].req.body)
        assert.are.equal(12, body.pageNumber)
        assert.are.same({ 0, 0, 1, 1 }, body.crop)

        local d1_ok, d1_res
        PageFavoritesApi.removePageFavorite(api, "book/a b#1", 12, function(ok, res) d1_ok, d1_res = ok, res end)
        assert.is_true(d1_ok)
        assert.is_false(d1_res.favorited)
        assert.are.equal("DELETE", pool.calls[3].req.method)
        assert.are.equal("https://manga.example.com:8443/api/v1/books/book%2Fa%20b%231/page-favorites/12",
            pool.calls[3].req.url)

        local d2_ok, d2_res
        PageFavoritesApi.removePageFavorite(api, nil, "0H00000000009", function(ok, res) d2_ok, d2_res = ok, res end)
        assert.is_true(d2_ok)
        assert.are.equal("0H00000000009", d2_res.target)
        assert.are.equal("https://manga.example.com:8443/api/v1/page-favorites/0H00000000009", pool.calls[4].req.url)

        local d3_ok
        PageFavoritesApi.removePageFavorite(api, "b1", "99", { by_id = true }, function(ok) d3_ok = ok end)
        assert.is_true(d3_ok)
        assert.are.equal("https://manga.example.com:8443/api/v1/page-favorites/99", pool.calls[5].req.url)
    end)

    it("distinguishes legacy 404 degradation from structured not_found, handles 5xx, and validates inputs", function()
        assert.is_true(PageFavoritesApi.isUnsupported404({ status = 404, raw_body = "404 page not found\n" }))
        assert.is_true(PageFavoritesApi.isUnsupported404({ status = 404, body = { message = "route not found" } }))
        assert.is_false(PageFavoritesApi.isUnsupported404({
            status = 404, body = { code = "PAGE_FAVORITE_NOT_FOUND", error = "not_found" },
        }))
        assert.is_false(PageFavoritesApi.isUnsupported404({ status = 500 }))

        local mode = "legacy_404"
        local pool = makeMockPool(function()
            if mode == "legacy_404" then
                return { ok = false, status = 404, body = "404 page not found\n", error = "HTTP 404" }
            elseif mode == "biz_404" then
                return { ok = false, status = 404, body = '{"code":"NOT_FOUND","error":"favorite_missing"}' }
            end
            return { ok = false, status = 503, body = '{"error":"service_unavailable"}', error = "HTTP 503" }
        end)
        local api = makeApiClient(pool)

        local ok_l, res_l
        PageFavoritesApi.listBookPageFavorites(api, "b1", function(ok, res) ok_l, res_l = ok, res end)
        assert.is_true(ok_l)
        assert.is_false(res_l.supported)
        assert.are.same({}, res_l.pages)

        local ok_a, err_a, meta_a
        PageFavoritesApi.addPageFavorite(api, "b1", 2, function(ok, err, m) ok_a, err_a, meta_a = ok, err, m end)
        assert.is_false(ok_a); assert.are.equal("unsupported_server_version", err_a); assert.is_true(meta_a.unsupported)

        local ok_d, err_d, meta_d
        PageFavoritesApi.removePageFavorite(api, "b1", 2, function(ok, err, m) ok_d, err_d, meta_d = ok, err, m end)
        assert.is_false(ok_d); assert.are.equal("unsupported_server_version", err_d); assert.is_true(meta_d.unsupported)

        mode = "biz_404"
        local ok_ba, err_ba, meta_ba
        PageFavoritesApi.addPageFavorite(api, "b1", 2, function(ok, err, m) ok_ba, err_ba, meta_ba = ok, err, m end)
        assert.is_false(ok_ba); assert.are.equal("favorite_missing", err_ba); assert.is_nil(meta_ba.unsupported)
        local ok_nf, res_nf, meta_nf
        PageFavoritesApi.removePageFavorite(api, "b1", 2, { known_supported = true }, function(ok, res, m)
            ok_nf, res_nf, meta_nf = ok, res, m
        end)
        assert.is_true(ok_nf); assert.is_true(res_nf.not_found); assert.is_true(meta_nf.not_found)

        mode = "503"
        local ok_5, err_5, meta_5
        PageFavoritesApi.addPageFavorite(api, "b1", 2, function(ok, err, m) ok_5, err_5, meta_5 = ok, err, m end)
        assert.is_false(ok_5); assert.are.equal("service_unavailable", err_5); assert.are.equal(503, meta_5.status)

        local v1, e1 = PageFavoritesApi.addPageFavorite(api, "b1", 0)
        assert.is_nil(v1); assert.are.equal("invalid_page_number", e1)
        local v2, e2 = PageFavoritesApi.listBookPageFavorites(nil, "b1")
        assert.is_nil(v2); assert.are.equal("invalid_api_client", e2)
    end)
end)

-- ============================================================================
-- 2. Single-Page Lifecycle, Dual-Page RTL/LTR Spreads & Legacy 404 Degradation
-- ============================================================================

describe("MangaReader & ReaderChrome single-page favorites", function()
    before_each(function() I18n.setLanguageMode("zh_CN") end)
    after_each(function()
        I18n.setLanguageMode("auto")
        HttpWorker.closeAll()
    end)

    it("loads favorites on prefetch lane on open and toggles top bar star for single page", function()
        local fx = makeReaderFixture({
            http_handler = function(req)
                if req.method == "GET" then
                    return { ok = true, status = 200, body = '{"bookId":"b1","items":[{"id":"fav2","pageNumber":2}]}' }
                elseif req.method == "POST" then
                    return { ok = true, status = 201, body = '{"id":"fav1","pageNumber":1}' }
                end
                return { ok = true, status = 204, body = "" }
            end,
        })
        local reader = fx.reader

        reader:open({ auto_show = false })
        assert.are.equal(1, #fx.pool.calls)
        assert.are.equal("GET", fx.pool.calls[1].req.method)
        assert.are.equal(HttpWorker.LANE_PREFETCH, fx.pool.calls[1].req.lane)
        assert.is_false(reader:isPageFavorited(1))
        assert.is_true(reader:isPageFavorited(2))

        reader.chrome:showBars()
        reader:paintTo(makeTrackedBB(1404, 1872), 0, 0)
        local fav_btn = reader.chrome.page_favorite_button
        assert.are.equal("page_favorite", fav_btn.id)
        assert.are.equal("☆ 收藏本页", fav_btn.text)
        assert.is_false(fav_btn.selected)

        local saved_im = package.loaded["ui/widget/infomessage"]
        package.loaded["ui/widget/infomessage"] = { new = function(_cls, o) return o end }
        local dirty_before = #fx.ui.dirty
        reader:onTapReader({ pos = { x = fav_btn.dimen.x + 10, y = fav_btn.dimen.y + 10 } })
        package.loaded["ui/widget/infomessage"] = saved_im
        assert.is_true(reader:isPageFavorited(1))
        assert.are.equal("POST", fx.pool.calls[2].req.method)
        assert.are.equal("★ 已收藏本页", reader.chrome.page_favorite_button.text)
        assert.is_true(reader.chrome.page_favorite_button.selected)
        assert.are.equal("已收藏第 1 页", fx.toasts[#fx.toasts])
        assert.are.equal("已收藏第 1 页", fx.ui.shown[#fx.ui.shown].text)
        assert.are.equal(2, fx.ui.shown[#fx.ui.shown].timeout)
        assert.is_true(#fx.ui.dirty > dirty_before)

        reader.chrome.page_favorite_button.callback()
        assert.is_false(reader:isPageFavorited(1))
        assert.are.equal("DELETE", fx.pool.calls[3].req.method)
        assert.is_truthy(fx.pool.calls[3].req.url:find("/api/v1/page%-favorites/fav1$", 1, false))
        assert.are.equal("☆ 收藏本页", reader.chrome.page_favorite_button.text)
        assert.is_false(reader.chrome.page_favorite_button.selected)
        assert.are.equal("已取消收藏第 1 页", fx.toasts[#fx.toasts])

        reader:goToPage(2)
        assert.are.equal("★ 已收藏本页", reader.chrome.page_favorite_button.text)
        assert.is_true(reader.chrome.page_favorite_button.selected)
        reader:onCloseWidget()
    end)

    it("maps dual-page spread [p2, p3] strictly for RTL (left=3, right=2) and LTR (left=2, right=3)", function()
        local fx = makeReaderFixture({
            w = 1872, h = 1404,
            settings = { reading_mode = "default_rtl", dual_page_mode = "always", dual_cover_first = true },
            http_handler = function(req)
                if req.method == "GET" then
                    return { ok = true, status = 200, body = '{"bookId":"b1","items":[]}' }
                elseif req.method == "POST" then
                    local dec = ApiClient._builtinJson.decode(req.body)
                    return {
                        ok = true, status = 201,
                        body = '{"id":"f' .. dec.pageNumber .. '","pageNumber":' .. dec.pageNumber .. '}',
                    }
                end
                return { ok = true, status = 204, body = "" }
            end,
        })
        local reader = fx.reader

        reader:open({ auto_show = false })
        reader:goToSlot(2) -- cover_first=true -> slot 2 is dual [p2, p3]
        local rtl_info = reader:getCurrentSlotFavoriteInfo()
        assert.is_true(rtl_info.is_dual)
        assert.is_true(rtl_info.is_rtl)
        assert.are.equal(3, rtl_info.left_page)
        assert.are.equal(2, rtl_info.right_page)

        local dlg = reader.chrome:_handlePageFavoriteAction({ auto_show = false })
        assert.are.equal(dlg, reader.chrome.active_choice_dialog)
        assert.are.equal("收藏当前双页", dlg.title)
        assert.are.equal(3, dlg.menu_items[1].value)
        assert.are.equal("☆ 收藏左页（第 3 页）", dlg.menu_items[1].label)
        assert.are.equal(2, dlg.menu_items[2].value)
        assert.are.equal("☆ 收藏右页（第 2 页）", dlg.menu_items[2].label)

        assert.is_true(reader.chrome:dismissTopLayer())
        assert.is_nil(reader.chrome.active_choice_dialog)

        -- Select left page (p3) -> POST pageNumber=3
        dlg = reader.chrome:_handlePageFavoriteAction({ auto_show = false })
        dlg:getCurrentPageChoices()[1].callback()
        assert.is_nil(reader.chrome.active_choice_dialog)
        assert.is_true(reader:isPageFavorited(3))
        assert.is_false(reader:isPageFavorited(2))
        assert.are.equal("★ 已收藏本页", reader.chrome.page_favorite_button.text)
        assert.are.equal("已收藏第 3 页", fx.toasts[#fx.toasts])
        assert.are.equal(3, ApiClient._builtinJson.decode(fx.pool.calls[#fx.pool.calls].req.body).pageNumber)

        -- Reopen in RTL -> left page offers unsave -> DELETE /api/v1/page-favorites/f3 (by stored id)
        dlg = reader.chrome:_handlePageFavoriteAction({ auto_show = false })
        assert.are.equal("★ 取消收藏左页（第 3 页）", dlg.menu_items[1].label)
        assert.are.equal("☆ 收藏右页（第 2 页）", dlg.menu_items[2].label)
        dlg:getCurrentPageChoices()[1].callback()
        assert.is_false(reader:isPageFavorited(3))
        assert.are.equal("DELETE", fx.pool.calls[#fx.pool.calls].req.method)
        assert.is_truthy(fx.pool.calls[#fx.pool.calls].req.url:find("/page%-favorites/f3$"))

        -- Switch to LTR: left=2, right=3
        reader.reader_settings:setSetting("global", nil, "reading_mode", "ltr")
        reader:onSettingsChanged({ key = "reading_mode", rebuild_slots = true })
        reader:goToSlot(2)
        local ltr_info = reader:getCurrentSlotFavoriteInfo()
        assert.is_true(ltr_info.is_dual)
        assert.is_false(ltr_info.is_rtl)
        assert.are.equal(2, ltr_info.left_page)
        assert.are.equal(3, ltr_info.right_page)

        local ltr_dlg = reader.chrome:_handlePageFavoriteAction({ auto_show = false })
        assert.are.equal(2, ltr_dlg.menu_items[1].value)
        assert.are.equal("☆ 收藏左页（第 2 页）", ltr_dlg.menu_items[1].label)
        assert.are.equal(3, ltr_dlg.menu_items[2].value)
        assert.are.equal("☆ 收藏右页（第 3 页）", ltr_dlg.menu_items[2].label)
        ltr_dlg:getCurrentPageChoices()[2].callback()
        assert.is_true(reader:isPageFavorited(3))
        assert.is_false(reader:isPageFavorited(2))
        reader:onCloseWidget()
    end)

    it("degrades gracefully on legacy v4.10.0 server 404 with bilingual toast and zero star residue", function()
        local fx = makeReaderFixture({
            http_handler = function()
                return { ok = false, status = 404, body = "404 page not found\n", error = "HTTP 404" }
            end,
        })
        local reader = fx.reader

        reader:open({ auto_show = false })
        assert.is_false(reader._page_favorites_supported)
        assert.are.equal(0, #fx.toasts)
        assert.are.equal("☆ 收藏本页", reader.chrome.page_favorite_button.text)

        local calls_before = #fx.pool.calls
        reader.chrome.page_favorite_button.callback()
        assert.are.equal(calls_before, #fx.pool.calls)
        assert.is_false(reader:isPageFavorited(1))
        assert.are.equal("☆ 收藏本页", reader.chrome.page_favorite_button.text)
        assert.are.equal("当前服务端版本暂不支持单页收藏（需 v4.11.0+）", fx.toasts[#fx.toasts])

        I18n.setLanguageMode("en")
        reader.chrome:syncFromReader()
        assert.are.equal("☆ Save Page", reader.chrome.page_favorite_button.text)
        reader.chrome.page_favorite_button.callback()
        assert.are.equal("Server v4.11.0+ required for page favorites", fx.toasts[#fx.toasts])

        reader._page_favorites_supported = nil
        local cb_ok, cb_err
        reader:togglePageFavorite(1, function(ok, err) cb_ok, cb_err = ok, err end)
        assert.is_false(cb_ok)
        assert.are.equal("unsupported_server_version", cb_err)
        assert.is_false(reader._page_favorites_supported)
        assert.is_false(reader:isPageFavorited(1))
        assert.are.equal("☆ Save Page", reader.chrome.page_favorite_button.text)
        reader:onCloseWidget()
    end)

    it("rolls back on network failure, guards duplicate pending clicks, and discards stale switchVolume responses", function()
        local fx = makeReaderFixture({ http_handler = function() return "DEFER" end })
        local reader = fx.reader

        -- P1 race: slow initial GET returns AFTER a local POST & DELETE already completed -> local wins
        reader:open({ auto_show = false })
        local b1_get = fx.pool:findLastPending("GET", "/books/b1/page%-favorites$")
        assert.is_table(b1_get)
        assert.is_true((reader:togglePageFavorite(1)))
        local early_post = fx.pool:findLastPending("POST", "/books/b1/page%-favorites$")
        early_post.cb({ ok = true, status = 201, body = '{"id":"f_early","pageNumber":1}' })
        assert.is_true(reader:isPageFavorited(1))
        b1_get.cb({ ok = true, status = 200, body = '{"bookId":"b1","items":[{"id":"f2","pageNumber":2}]}' })
        assert.is_true(reader:isPageFavorited(1))
        assert.is_true(reader:isPageFavorited(2))
        assert.is_true(reader._page_favorites_supported)
        -- Business JSON 404 on add never downgrades supported=true to false
        assert.is_true((reader:togglePageFavorite(3)))
        local biz_post = fx.pool:findLastPending("POST", "/books/b1/page%-favorites$")
        biz_post.cb({ ok = false, status = 404, body = '{"code":"NOT_FOUND","error":"book_not_found"}' })
        assert.is_false(reader:isPageFavorited(3))
        assert.is_true(reader._page_favorites_supported)
        assert.are.equal("收藏操作失败，请稍后重试", fx.toasts[#fx.toasts])
        -- Optimistic + duplicate pending guard + 500 rollback on page 3
        assert.is_true((reader:togglePageFavorite(3)))
        local dup_ok, dup_err = reader:togglePageFavorite(3)
        assert.is_false(dup_ok); assert.are.equal("pending", dup_err)
        local post_fail = fx.pool:findLastPending("POST", "/books/b1/page%-favorites$")
        post_fail.cb({ ok = false, status = 500, body = '{"error":"db_locked"}', error = "HTTP 500" })
        assert.is_false(reader:isPageFavorited(3))
        -- Start POST on b1, switchVolume to b2 before b1 resolves -> stale b1 reply discarded
        assert.is_true((reader:togglePageFavorite(3)))
        local b1_post = fx.pool:findLastPending("POST", "/books/b1/page%-favorites$")
        assert.is_true(reader:switchVolume(reader.books[2], 2))
        assert.is_false(reader:isPageFavorited(1)); assert.are.equal("b2", reader:getBookId())
        local toast_cnt = #fx.toasts
        b1_post.cb({ ok = true, status = 201, body = '{"id":"stale","pageNumber":3}' })
        assert.is_false(reader:isPageFavorited(3)); assert.are.equal(toast_cnt, #fx.toasts)
        -- Resolve b2 GET cleanly; DELETE prefers stored id /api/v1/page-favorites/b2p1
        local b2_get = fx.pool:findLastPending("GET", "/books/b2/page%-favorites$")
        b2_get.cb({ ok = true, status = 200, body = '{"bookId":"b2","items":[{"id":"b2p1","pageNumber":1}]}' })
        assert.is_true(reader:isPageFavorited(1))
        assert.is_true((reader:togglePageFavorite(1)))
        local del_fail = fx.pool:findLastPending("DELETE", "/page%-favorites/b2p1$")
        assert.is_table(del_fail)
        del_fail.cb({ ok = false, status = 0, error = "timeout" })
        assert.is_true(reader:isPageFavorited(1))
        -- Without stored id, DELETE falls back to /books/{id}/page-favorites/{page}
        reader._page_favorites[1] = true
        assert.is_true((reader:togglePageFavorite(1)))
        local close_del = fx.pool:findLastPending("DELETE", "/books/b2/page%-favorites/1$")
        assert.is_table(close_del)
        reader:onCloseWidget()
        local toast_before = #fx.toasts
        close_del.cb({ ok = true, status = 204, body = "" })
        assert.are.equal(toast_before, #fx.toasts)
    end)

    it("fits top bar star button and dual-page dialog at 600x800 @ 1.30x in zh_CN & en with zero CJK/colon leak", function()
        for _, lang in ipairs({ "zh_CN", "en" }) do
            I18n.setLanguageMode(lang)
            local fx = makeReaderFixture({
                w = 600, h = 800, dpi = 167, text_scale = 1.30,
                settings = { reading_mode = "default_rtl", dual_page_mode = "always", dual_cover_first = true },
                http_handler = function(req)
                    if req.method == "GET" then
                        return { ok = true, status = 200, body = '{"bookId":"b1","items":[{"id":"f3","pageNumber":3}]}' }
                    end
                    return { ok = true, status = 200, body = "{}" }
                end,
            })
            local reader = fx.reader
            reader:open({ auto_show = false })
            reader:goToSlot(2)
            reader.chrome:showBars()

            for _, force_fav in ipairs({ true, false }) do
                reader._page_favorites = force_fav and { [3] = true } or {}
                reader.chrome:syncFromReader()
                reader.chrome:paintTo(makeTrackedBB(600, 800), 0, 0)
                local back_btn, fav_btn = reader.chrome.back_button, reader.chrome.page_favorite_button
                assertButtonTextFits(back_btn, lang .. ":back@" .. tostring(force_fav))
                assertButtonTextFits(fav_btn, lang .. ":fav@" .. tostring(force_fav))
                assert.is_true((back_btn.dimen.x + back_btn.dimen.w) <= fav_btn.dimen.x)
                assert.is_true((fav_btn.dimen.x + fav_btn.dimen.w) <= 600)
                if lang == "en" then
                    assert.is_false(containsCjk(fav_btn.text))
                    assert.is_nil(fav_btn.text:find("：", 1, true))
                end
            end

            reader._page_favorites = { [3] = true }
            local dlg = reader.chrome:_handlePageFavoriteAction({ auto_show = false })
            local dbb = makeTrackedBB(600, 800)
            dlg:paintTo(dbb, 0, 0)
            local choices = dlg:getCurrentPageChoices()
            assert.are.equal(2, #choices)
            for i = 1, #choices do
                assertButtonTextFits(choices[i], lang .. ":spread_choice[" .. i .. "]")
                assert.is_true((choices[i].dimen.x + choices[i].dimen.w) <= (dlg.box_dimen.x + dlg.box_dimen.w))
            end
            if lang == "en" then
                for i = 1, #dbb.texts do
                    local txt = dbb.texts[i].text
                    assert.is_false(containsCjk(txt), "CJK leaked in EN spread dialog: " .. txt)
                    assert.is_nil(txt:find("：", 1, true), "Full-width colon leaked in EN spread dialog: " .. txt)
                end
            end
            dlg:close()
            reader:onCloseWidget()
        end
    end)
end)
