-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Runtime behavioral regression tests for zero-mock cross-platform E2E & fuzz findings
-- (POSIX struct pollfd compatibility, malformed WebP/unknown/JPEG MuPDF guard + YCCK/CMYK,
-- libs/libkoreader-lfs priority loader, DetailView synopsis whitespace & HTTP 503 retry,
-- Geom dirty-rect normalization, 300-DPI Theme.lineHeight layout scaling, API-key account
-- display, loopback connectivity bypass, ReaderUI direct-launch + FAT32 skew, and
-- StreamReader dual-slot readiness).

local function loadFresh(mod_name)
    package.loaded[mod_name] = nil
    return require(mod_name)
end

describe("Live E2E & Fuzz Runtime Regressions", function()
    describe("Bug #1: HttpWorker POSIX struct pollfd compatibility", function()
        it("polls real subprocess pipes using standard struct pollfd even when ffi/posix_h already declared poll()", function()
            local ok_ffi, ffi = pcall(require, "ffi")
            assert.is_true(ok_ffi)
            -- Simulate KOReader's preloaded ffi/posix_h declaration of struct pollfd + poll().
            pcall(ffi.cdef, [[
                struct pollfd {
                    int fd;
                    short events;
                    short revents;
                };
                int poll(struct pollfd *fds, unsigned long nfds, int timeout);
            ]])

            local HttpWorker = loadFresh("http_worker")
            -- Omit transport override so Pool exercises the real POSIX fork + pipe + C.poll(struct pollfd *) path.
            local pool = HttpWorker.Pool.new({
                max_workers = 1,
                scheduler = {
                    scheduleIn = function() end,
                    unschedule = function() end,
                    preventStandby = function() end,
                    allowStandby = function() end,
                },
            })

            local result = nil
            pool:enqueue({
                url = "http://127.0.0.1:1/ping",
                method = "GET",
                timeout = 1,
            }, function(res)
                result = res
            end)

            local deadline = os.clock() + 3.0
            while result == nil and os.clock() < deadline do
                pool:pollOnce()
            end
            pool:closeAll()

            -- Real POSIX subprocess pipe + struct pollfd polling completed without any FFI ctype crash.
            assert.is_table(result)
            assert.is_boolean(result.ok)
        end)
    end)

    describe("Bug #2 & #10: ImagePipeline malformed WebP/unknown/JPEG MuPDF guard & YCCK/CMYK", function()
        it("identifies bmp and tiff magic and rejects unknown/malformed WebP/GIF payloads cleanly without crashing", function()
            local ImagePipeline = loadFresh("reader/image_pipeline")
            assert.are.equal("bmp", ImagePipeline.sniffFormat("BM" .. string.rep("\0", 30)))
            assert.are.equal("tiff", ImagePipeline.sniffFormat("II\042\000\008\000\000\000"))
            assert.are.equal("tiff", ImagePipeline.sniffFormat("MM\000\042\000\000\000\008"))
            assert.are.equal("unknown", ImagePipeline.sniffFormat("RANDOM_JUNK_NOT_AN_IMAGE"))

            -- Unknown payload rejected in Lua before any native decoder.
            local bb_unk, meta_unk, err_unk = ImagePipeline.decodeAndTransform("RANDOM_JUNK_NOT_AN_IMAGE", {})
            assert.is_nil(bb_unk)
            assert.is_nil(meta_unk)
            assert.are.equal("unsupported or unknown image format", err_unk)

            -- Truncated GIF rejected in Lua before MuPDF.
            local bb_gif, meta_gif, err_gif = ImagePipeline.decodeAndTransform("GIF89a\000\000", {})
            assert.is_nil(bb_gif)
            assert.is_nil(meta_gif)
            assert.are.equal("malformed GIF header", err_gif)

            -- Malformed WebP bitstream (previously SIGSEGV'd MuPDF 1.27.2 on fallback) returns clean Lua error.
            local bad_webp = "RIFF\024\000\000\000WEBPVP8L\010\000\000\000\047\255\255\255\255\000"
            assert.are.equal("webp", ImagePipeline.sniffFormat(bad_webp))
            local bb_w, meta_w, err_w = ImagePipeline.decodeAndTransform(bad_webp, {})
            assert.is_nil(bb_w)
            assert.is_nil(meta_w)
            assert.is_string(err_w)
        end)

        it("supports custom BMP/TIFF decode dispatch without falling through unknown formats", function()
            local ImagePipeline = loadFresh("reader/image_pipeline")
            local mock_bb = {
                w = 4, h = 4, bpp = 1, stride = 4, is_color = false,
                data = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
                getWidth = function(s) return s.w end,
                getHeight = function(s) return s.h end,
                getBytesPerPixel = function(s) return s.bpp end,
                isRGB = function(s) return s.is_color end,
                getType = function() return "BB8" end,
                free = function(s) s.freed = true end,
            }
            local got_fmt = nil
            local bb, meta = ImagePipeline.decodeAndTransform("BM" .. string.rep("\0", 30), {
                _decoders = {
                    bmp = function(_bytes, _opts, fmt)
                        got_fmt = fmt
                        return mock_bb, { orig_w = 4, orig_h = 4, decoder = "mock_bmp" }
                    end,
                },
            })
            assert.are.equal("bmp", got_fmt)
            assert.is_not_nil(bb)
            assert.are.equal("mock_bmp", meta.decoder)
            bb:free()
        end)
    end)

    describe("Bug #3: libs/libkoreader-lfs priority loader across runtime modules", function()
        it("prefers libs/libkoreader-lfs over bare lfs in all 7 filesystem-using modules", function()
            local orig_ko_lfs = package.loaded["libs/libkoreader-lfs"]
            local orig_std_lfs = package.loaded["lfs"]
            local orig_preload_lfs = package.preload["lfs"]

            local sentinel_attrs_calls = 0
            local fake_ko_lfs = {
                attributes = function()
                    sentinel_attrs_calls = sentinel_attrs_calls + 1
                    return nil
                end,
                mkdir = function() return true end,
                dir = function() return function() return nil end end,
                touch = function() return true end,
            }

            package.loaded["libs/libkoreader-lfs"] = fake_ko_lfs
            package.loaded["lfs"] = nil
            package.preload["lfs"] = function()
                error("bare lfs unavailable on Kobo/Android")
            end

            local modules = {
                "storage",
                "usb_auth",
                "launcher",
                "ui/eink_shell",
                "ui/settings_view",
                "ui/detail_view",
                "reader/native_epub_bridge",
            }
            local ok_all, err_all = pcall(function()
                for idx = 1, #modules do
                    local m = loadFresh(modules[idx])
                    assert.is_table(m)
                end
                local Launcher = require("launcher")
                Launcher.consumeDirectLaunch({ flag_path = "/tmp/nonexistent-ma-test-flag" })
                assert.is_true(sentinel_attrs_calls >= 1)
            end)

            package.loaded["libs/libkoreader-lfs"] = orig_ko_lfs
            package.loaded["lfs"] = orig_std_lfs
            package.preload["lfs"] = orig_preload_lfs
            for idx = 1, #modules do
                package.loaded[modules[idx]] = nil
            end

            assert.is_true(ok_all, tostring(err_all))
        end)
    end)

    describe("Bug #4: DetailView synopsis whitespace pattern & MonoButton borderless multiline", function()
        it("preserves ASCII letters r, n, t while collapsing control whitespace \\r \\n \\t", function()
            local DetailView = loadFresh("ui/detail_view")
            local sample = "Alpha Beta Gamma Return\r\nNote\tTitle 含 English text"
            local view = DetailView:new({
                series = {
                    id = "s-synopsis-1",
                    name = "Test Series",
                    metadata = { summary = sample },
                },
                books = {},
                screen_w = 1072,
                screen_h = 1448,
            })
            assert.is_not_nil(view._synopsis_button)
            local txt = view._synopsis_button.text
            assert.is_truthy(txt:find("Return", 1, true))
            assert.is_truthy(txt:find("Note", 1, true))
            assert.is_truthy(txt:find("Title", 1, true))
            assert.is_truthy(txt:find("English", 1, true))
            assert.is_nil(txt:find("\r", 1, true))
            assert.is_nil(txt:find("\n", 1, true))
            assert.is_nil(txt:find("\t", 1, true))
            assert.are.equal(0, view._synopsis_button.bordersize)
            assert.are.equal("left", view._synopsis_button.align)
            assert.is_true(view._synopsis_button.multiline)
            assert.are.equal(2, view._synopsis_button.max_lines)
        end)
    end)

    describe("Bug #5: Geom dirty-rect normalization in CoverRefreshCoalescer, EinkShell, and DetailView", function()
        it("emits Geom-wrapped dirty rects and normalizes plain rect tables before UIManager:setDirty", function()
            package.loaded["ui/theme"] = nil
            local Theme = loadFresh("ui.theme")
            package.loaded["ui/theme"] = Theme
            local Widgets = loadFresh("ui/widgets")
            local EinkShell = loadFresh("ui/eink_shell")
            local DetailView = loadFresh("ui/detail_view")

            local orig_newGeom = Theme.newGeom
            local geom_calls = 0
            Theme.newGeom = function(x, y, w, h)
                geom_calls = geom_calls + 1
                local g = orig_newGeom(x, y, w, h)
                g._is_geom_wrapped = true
                return g
            end

            local flushed_rect = nil
            local coalescer = Widgets.CoverRefreshCoalescer.new({
                ui_manager = {
                    scheduleIn = function() end,
                    unschedule = function() end,
                },
                on_flush = function(rect)
                    flushed_rect = rect
                end,
            })
            coalescer:markDirty({ x = 10, y = 20, w = 100, h = 150 })
            coalescer:markDirty({ x = 120, y = 20, w = 100, h = 150 })
            coalescer:flushNow()
            assert.is_table(flushed_rect)
            assert.is_true(flushed_rect._is_geom_wrapped)
            assert.are.equal(10, flushed_rect.x)
            assert.are.equal(20, flushed_rect.y)
            assert.are.equal(210, flushed_rect.w)
            assert.are.equal(150, flushed_rect.h)

            local captured_regions = {}
            local fake_ui = {
                setDirty = function(_ui, _w, _mode, region)
                    captured_regions[#captured_regions + 1] = region
                end,
                scheduleIn = function() end,
                unschedule = function() end,
            }

            local shell = EinkShell:new({
                ui_manager = fake_ui,
                theme = Theme,
                auth = { server_url = "http://127.0.0.1:25600", api_key = "k" },
                screen_w = 1072,
                screen_h = 1448,
            })
            local detail = DetailView:new({
                ui_manager = fake_ui,
                theme = Theme,
                series = { id = "s1", name = "S1" },
                books = {},
                screen_w = 1072,
                screen_h = 1448,
            })
            captured_regions = {}
            shell:_setDirty("fast", { x = 5, y = 6, w = 70, h = 80 })
            detail:_markDirty("fast", { x = 8, y = 9, w = 90, h = 100 })

            Theme.newGeom = orig_newGeom

            assert.are.equal(2, #captured_regions)
            assert.is_true(captured_regions[1]._is_geom_wrapped)
            assert.is_true(captured_regions[2]._is_geom_wrapped)
            assert.is_true(geom_calls >= 3)
        end)
    end)

    describe("Bug #6: 300-DPI Theme.lineHeight scaling & zero-overlap widget sizing", function()
        it("scales lineHeight, MonoToggleRow, and SettingsView pagination cleanly under 300-DPI font metrics", function()
            package.loaded["ui/theme"] = nil
            local Theme = loadFresh("ui.theme")
            package.loaded["ui/theme"] = Theme
            local Widgets = loadFresh("ui/widgets")
            local SettingsView = loadFresh("ui/settings_view")

            local orig_measure = Theme.measureText
            -- Simulate 300-DPI screen where font rendering pixel height is ~2.15x nominal pt.
            Theme.measureText = function(text, size_pt, _bold)
                local pt = tonumber(size_pt) or 18
                local h = math.ceil(pt * 2.15)
                local w = math.ceil((#tostring(text or "")) * pt * 1.1)
                return w, h
            end

            local lh19 = Theme.lineHeight(19, true)
            local lh14 = Theme.lineHeight(14, false)
            assert.is_true(lh19 >= 41)
            assert.is_true(lh14 >= 30)

            local row = Theme.MonoToggleRow:new({
                width = 1200,
                label = "自动切白边",
                subtitle = "沿用全局",
                value = true,
            })
            local row_sz = row:getSize()
            -- Total row height must strictly exceed title + subtitle + vertical padding (zero overlap).
            assert.is_true(row_sz.h >= lh19 + lh14 + 18)

            local layout = Widgets.computeGridLayout(1404, 1872, 3, 2, 1.0)
            assert.is_true(layout.title_h >= Theme.lineHeight(16, true) * 2)

            local sv = SettingsView:new({
                storage = {
                    loadConfig = function()
                        return { auth = { server_url = "http://127.0.0.1:25600", api_key = "demo-key" } }
                    end,
                },
                screen_w = 1404,
                screen_h = 1872,
            })
            local pages = sv:_paginateBlocks(sv:_buildDisplayBlocks(1300), 1200)
            assert.is_true(#pages >= 1)

            Theme.measureText = orig_measure
            -- Reload Theme to restore default line-height cache for subsequent specs.
            package.loaded["ui/theme"] = nil
            package.loaded["ui.theme"] = nil
            loadFresh("ui.theme")
        end)
    end)

    describe("Bug #7: SettingsView API-key account display", function()
        it("shows API-key connected status when api_key is present without username", function()
            local SettingsView = loadFresh("ui/settings_view")
            local sv_key = SettingsView:new({
                storage = {
                    loadConfig = function()
                        return { auth = { server_url = "http://127.0.0.1:25600", api_key = "ma-test-key" } }
                    end,
                },
            })
            assert.are.equal("已连接（API 密钥）", sv_key:_formatAccountDisplay())

            local sv_user = SettingsView:new({
                storage = {
                    loadConfig = function()
                        return { auth = { server_url = "http://127.0.0.1:25600", username = "alice", api_key = "ma-test-key" } }
                    end,
                },
            })
            assert.are.equal("alice", sv_user:_formatAccountDisplay())

            local sv_none = SettingsView:new({
                storage = {
                    loadConfig = function()
                        return { auth = {} }
                    end,
                },
            })
            assert.are.equal("未登录", sv_none:_formatAccountDisplay())
        end)
    end)

    describe("Bug #8: EinkShell loopback server reachability without Wi-Fi daemon", function()
        it("treats loopback servers as reachable while preserving offline-first for remote servers", function()
            local EinkShell = loadFresh("ui/eink_shell")
            local offline_net = {
                isConnected = function() return false end,
            }

            local loop_urls = {
                "http://127.0.0.1:25600",
                "http://localhost:8080/prefix",
                "http://[::1]:25600",
            }
            for idx = 1, #loop_urls do
                local sh = EinkShell:new({
                    auth = { server_url = loop_urls[idx], api_key = "k" },
                    network_mgr = offline_net,
                })
                assert.is_true(sh:_isNetworkConnected())
            end

            local remote_sh = EinkShell:new({
                auth = { server_url = "http://192.0.2.10:25600", api_key = "k" },
                network_mgr = offline_net,
            })
            assert.is_false(remote_sh:_isNetworkConnected())
        end)
    end)

    describe("Bug #9: Direct-launch FAT32 5s mtime skew tolerance", function()
        it("accepts +3s FAT32/clock skew on mangaalpha.autolaunch while still rejecting far-future flags", function()
            local Launcher = loadFresh("launcher")
            local tmp_ok = os.tmpname()
            local f1 = assert(io.open(tmp_ok, "wb"))
            f1:write("launch\n")
            f1:close()

            local ok_skew, reason_skew = Launcher.consumeDirectLaunch({
                flag_path = tmp_ok,
                now = os.time() - 3,
                max_age_sec = 30,
            })
            assert.is_true(ok_skew)
            assert.are.equal("flag_file", reason_skew)

            local tmp_far = os.tmpname()
            local f2 = assert(io.open(tmp_far, "wb"))
            f2:write("launch\n")
            f2:close()

            local ok_far, reason_far = Launcher.consumeDirectLaunch({
                flag_path = tmp_far,
                now = os.time() - 120,
                max_age_sec = 30,
            })
            assert.is_false(ok_far)
            assert.are.equal("future_flag", reason_far)
        end)
    end)

    describe("Bug #11: DetailView HTTP 503 cold-cover retry & StreamReader isCurrentSlotReady", function()
        it("retries cold book thumbnail HTTP 503 up to bounded cap and cancels timers on teardown", function()
            local DetailView = loadFresh("ui/detail_view")
            local scheduled = {}
            local unscheduled = 0
            local fake_ui = {
                scheduleIn = function(_u, delay, fn)
                    scheduled[#scheduled + 1] = { delay = delay, fn = fn }
                end,
                unschedule = function(_u, _fn)
                    unscheduled = unscheduled + 1
                end,
                setDirty = function() end,
            }

            local attempts = 0
            local fake_pool = {
                enqueue = function(_p, _req, cb)
                    attempts = attempts + 1
                    cb({ ok = false, status = 503, body = "" })
                    return "task-" .. tostring(attempts)
                end,
                cancel = function() end,
            }
            local fake_api = {
                buildThumbnailUrl = function(_a, kind, id)
                    return "http://127.0.0.1:25600/api/v1/" .. kind .. "s/" .. id .. "/thumbnail?placeholder=0&defer=1"
                end,
                _buildHeaders = function(_a, extra) return extra or {} end,
            }

            local dv = DetailView:new({
                ui_manager = fake_ui,
                pool = fake_pool,
                api_client = fake_api,
                series = { id = "s-cold", name = "Cold Series" },
                books = { { id = "b-cold-1", name = "Vol 1" } },
                screen_w = 1072,
                screen_h = 1448,
            })

            local cache_path = os.tmpname()
            os.remove(cache_path)
            dv._req_gen = 1
            dv:_fetchBookCover({ id = "b-cold-1" }, cache_path, 1, 0)
            assert.are.equal(1, attempts)
            assert.are.equal(1, #scheduled)
            assert.are.equal(0.8, scheduled[1].delay)

            -- Run first retry -> schedules 2nd retry (1.5s), then cancel in-flight tasks.
            scheduled[1].fn()
            assert.are.equal(2, attempts)
            assert.are.equal(2, #scheduled)
            assert.are.equal(1.5, scheduled[2].delay)

            dv:_cancelInFlightTasks()
            assert.is_true(unscheduled >= 1)
            os.remove(cache_path)
        end)

        it("reports StreamReader:isCurrentSlotReady() false until every item in a dual-page slot is decoded", function()
            local StreamReader = loadFresh("reader/stream_reader")
            local reader = StreamReader.MangaReader:new({
                book = { id = "b-dual", name = "Dual Vol" },
                screen_w = 1872,
                screen_h = 1404,
                chrome = false,
            })
            reader.slots = {
                {
                    slot_index = 1,
                    kind = "dual",
                    items = {
                        { page = 1, width = 800, height = 1200 },
                        { page = 2, width = 800, height = 1200 },
                    },
                    progress_page = 2,
                    label = "1-2",
                },
            }
            reader.current_slot_index = 1
            assert.is_false(reader:isCurrentSlotReady())

            local gen = reader:getRenderProfileGen()
            local dummy_bb1 = { w = 10, h = 10, free = function() end }
            local dummy_bb2 = { w = 10, h = 10, free = function() end }
            reader:_putDecodedStash("b-dual", "p1:dual", 1, gen, dummy_bb1, {})
            assert.is_false(reader:isCurrentSlotReady())

            reader:_putDecodedStash("b-dual", "p2:dual", 2, gen, dummy_bb2, {})
            assert.is_true(reader:isCurrentSlotReady())
            reader:close()
        end)
    end)

    describe("Bug #14: ReaderChrome DPI-aware bottom bar height scaling", function()
        it("expands jump bar and action bar heights above 300-DPI lineHeight to prevent border-through-text", function()
            package.loaded["ui/theme"] = nil
            local Theme = loadFresh("ui.theme")
            package.loaded["ui/theme"] = Theme
            local ReaderChrome = loadFresh("reader/reader_chrome")

            local orig_measure = Theme.measureText
            -- Simulate 10-inch Scribe 300-DPI where scaleBySize yields ~58-62px line height.
            Theme.measureText = function(text, size_pt, _bold)
                local pt = tonumber(size_pt) or 15
                return math.ceil(#tostring(text or "") * pt * 1.6), math.ceil(pt * 4.0)
            end

            local chrome = ReaderChrome.new({
                screen = {
                    getWidth = function() return 1860 end,
                    getHeight = function() return 2480 end,
                    getDPI = function() return 300 end,
                },
                text_scale = 1.0,
            })
            local bm = chrome:_computeBottomBarMetrics()
            local lh15 = Theme.lineHeight(15, true)
            local lh13 = Theme.lineHeight(13, false)
            assert.is_true(bm.jump_h >= lh15 + 16)
            assert.is_true(bm.act_h >= lh13 + 18)
            assert.is_true(bm.bottom_h >= bm.jump_h + bm.act_h + 4 * bm.pad_y)

            Theme.measureText = orig_measure
            package.loaded["ui/theme"] = nil
            package.loaded["ui.theme"] = nil
            loadFresh("ui.theme")
        end)
    end)

    describe("Bug #15 & #16: Kindle Scribe 10-inch DetailView zero-clip & Portrait 2-row shelf grid", function()
        it("allocates 4 columns x 2 rows on 10.2-inch portrait tablets (width_in=6.20) with zero overflow", function()
            local Widgets = loadFresh("ui/widgets")
            local layout = Widgets.computeGridLayout(
                { w = 1860, h = 2480, dpi = 300, is_landscape = false },
                "standard",
                { content_w = 1860, content_h = 2080, text_scale = 1.0 }
            )
            assert.are.equal(4, layout.cols)
            assert.are.equal(2, layout.rows)
            assert.are.equal(8, layout.page_size)
            assert.is_true(layout.total_h <= 2080)
        end)

        it("recovers EinkShell grid content_h cleanly after transient status_message clears", function()
            local EinkShell = loadFresh("ui/eink_shell")
            local sh = EinkShell:new({
                auth = { server_url = "http://127.0.0.1:25600", api_key = "k" },
                screen = {
                    getWidth = function() return 1860 end,
                    getHeight = function() return 2480 end,
                    getDPI = function() return 300 end,
                },
            })
            sh:_computeGridLayout()
            sh.status_message = "正在加载..."
            sh:_rebuildShelfUI()
            local h_with_status = sh.grid_layout.content_h

            sh.status_message = nil
            sh:_rebuildShelfUI()
            local h_without_status = sh.grid_layout.content_h
            assert.is_true(h_without_status >= h_with_status)
        end)

        it("clamps DetailView grid height using actual header & pager heights so pager never clips", function()
            local DetailView = loadFresh("ui/detail_view")
            local dv = DetailView:new({
                series = { id = "s-scribe", name = "Scribe Series", metadata = { summary = "Line 1\nLine 2" } },
                books = { { id = "b1", name = "Vol 1" } },
                screen = {
                    getWidth = function() return 1860 end,
                    getHeight = function() return 2480 end,
                    getDPI = function() return 300 end,
                },
            })
            local header_h = dv:_computeHeaderReservedHeight()
            local pager_h = dv.pager_bar:getSize().h
            assert.is_true(dv.grid_layout.total_h <= dv.grid_layout.content_h)
            assert.is_true(header_h + dv.grid_layout.content_h + pager_h <= 2480)
        end)
    end)

    describe("Bug #18: Safe cover decoding via ImagePipeline (avoids Kobo 32bpp BGR MuPDF CMYK SIGSEGV)", function()
        it("upscales small covers aspect-ratio-preservingly and frees superseded buffers without leaking", function()
            local ImagePipeline = loadFresh("reader/image_pipeline")
            local tmp_path = os.tmpname()
            local fh = assert(io.open(tmp_path, "wb"))
            fh:write("\255\216\255\217")
            fh:close()

            local freed_count = 0
            local function makeDummyBB(w, h)
                local data = {}
                for i = 1, w * h do
                    data[i] = 128
                end
                return {
                    w = w,
                    h = h,
                    stride = w,
                    data = data,
                    bpp = 1,
                    is_rgb = false,
                    getWidth = function(self) return self.w end,
                    getHeight = function(self) return self.h end,
                    free = function(self)
                        if not self._freed then
                            self._freed = true
                            freed_count = freed_count + 1
                        end
                    end,
                }
            end

            local orig_bb = makeDummyBB(70, 100)
            local bb, meta, err = ImagePipeline.decodeCoverFile(tmp_path, 210, 300, {
                want_color = false,
                has_bgr = true,
                _decoders = {
                    jpeg = function()
                        return orig_bb, { orig_w = 70, orig_h = 100, decoder = "stub-jpeg" }, nil
                    end,
                },
            })
            os.remove(tmp_path)

            assert.is_nil(err)
            assert.is_table(bb)
            assert.are.equal(210, bb:getWidth())
            assert.are.equal(300, bb:getHeight())
            assert.are.equal(210, meta.out_w)
            assert.are.equal(300, meta.out_h)
            assert.are.equal(1, freed_count)
            bb:free()
        end)

        it("routes EinkShell and DetailView cover decoding through ImagePipeline rather than RenderImage", function()
            local saved_ip = package.loaded["reader/image_pipeline"]
            local saved_ri = package.loaded["ui/renderimage"]
            local ip_calls = 0
            local ri_calls = 0

            package.loaded["reader/image_pipeline"] = {
                decodeCoverFile = function(path, cw, ch)
                    ip_calls = ip_calls + 1
                    return { path = path, w = cw, h = ch, free = function() end }
                end,
            }
            package.loaded["ui/renderimage"] = {
                renderImageFile = function()
                    ri_calls = ri_calls + 1
                    error("RenderImage must not be called when ImagePipeline is present")
                end,
            }

            local EinkShell = loadFresh("ui/eink_shell")
            local DetailView = loadFresh("ui/detail_view")
            local sh = EinkShell:new({
                auth = { server_url = "http://127.0.0.1:25600", api_key = "k" },
                screen_w = 1404,
                screen_h = 1872,
            })
            local dv = DetailView:new({
                series = { id = "s1", name = "S1" },
                books = {},
                screen_w = 1404,
                screen_h = 1872,
            })

            local bb1 = sh:_decodeCoverFile("/tmp/fake_cover.jpg", { id = "s1" })
            local bb2 = dv:_decodeCoverFile("/tmp/fake_book_cover.jpg")

            package.loaded["reader/image_pipeline"] = saved_ip
            package.loaded["ui/renderimage"] = saved_ri

            assert.is_table(bb1)
            assert.is_table(bb2)
            assert.are.equal(2, ip_calls)
            assert.are.equal(0, ri_calls)
        end)
    end)

    describe("Bug #19: Real-Device Polish — MonoBottomSheet repaint/fixed_height, 6-Tab status bar, and 7.8-inch DetailView", function()
        it("keeps MonoBottomSheet fixed_height, repaints on setBlocks, and fits 6 covers on 7.8-inch DetailView", function()
            package.loaded["ui/theme"] = nil
            local Theme = loadFresh("ui.theme")
            package.loaded["ui/theme"] = Theme
            local Widgets = loadFresh("ui/widgets")
            local ModalSheet = loadFresh("ui/modal_sheet")
            local DetailView = loadFresh("ui/detail_view")
            local EinkShell = loadFresh("ui/eink_shell")

            local dirty_targets = {}
            local fake_ui = {
                setDirty = function(_u, target) dirty_targets[#dirty_targets + 1] = target end,
                close = function() end,
                scheduleIn = function() end,
                unschedule = function() end,
            }

            local blocks = {}
            for i = 1, 9 do
                blocks[i] = Theme.MonoToggleRow:new{ title = "项 " .. i, height = 44, width = 560 }
            end
            local sheet = ModalSheet.MonoBottomSheet:new{
                title = "阅读设置",
                blocks = blocks,
                width = 600,
                max_height = 420,
                ui_manager = fake_ui,
                screen = { w = 600, h = 800, dpi = 167 },
            }
            local sy1 = sheet.sheet_dimen.y
            local sh1 = sheet.sheet_dimen.h
            sheet:setBlocks({ blocks[1], blocks[2] }, true)
            assert.are.equal(sy1, sheet.sheet_dimen.y)
            assert.are.equal(sh1, sheet.sheet_dimen.h)
            assert.are.equal(sheet, dirty_targets[#dirty_targets])
            sheet:close()
            assert.are.equal("all", dirty_targets[#dirty_targets])

            -- Simulate 300-DPI CJK font metrics on 7.8-inch Kobo Aura ONE (1404x1872).
            local orig_measure = Theme.measureText
            Theme.measureText = function(text, size_pt)
                local pt = tonumber(size_pt) or 16
                return math.ceil(#tostring(text or "") * pt * 0.9), math.ceil(pt * 2.3)
            end
            local dv = DetailView:new{
                series_id = "s-aura",
                series = {
                    id = "s-aura",
                    booksCount = 6,
                    metadata = { title = "AuraONE", summary = "第一行简介\n第二行简介" },
                },
                screen = {
                    getWidth = function() return 1404 end,
                    getHeight = function() return 1872 end,
                    getDPI = function() return 300 end,
                },
                theme = Theme,
                widgets = Widgets,
            }
            Theme.measureText = orig_measure
            assert.are.equal(3, dv.grid_layout.cols)
            assert.are.equal(2, dv.grid_layout.rows)
            assert.are.equal(6, dv.grid_layout.page_size)

            -- EinkShell exposes 6 Tabs including embedded settings and top status bar.
            assert.are.equal(6, #EinkShell.TABS)
            assert.are.equal("settings", EinkShell.TABS[6])
            package.loaded["ui/theme"] = nil
            package.loaded["ui.theme"] = nil
            loadFresh("ui.theme")
        end)
    end)
end)
