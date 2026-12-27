--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Black-box foundation regression specs for Track K (KO-CPF-2):
- [S18-F02] Server readingDirection propagation into MangaReader effective
  settings, fallback precedence, RenderSlots.isRtl normalization, and user
  explicit override priority.
- [S18-F03] NativeEpubBridge dedicated ApiClient proxy forwarding (auth +
  fallback_client) and pre-download orphan temp file pruning with low-space
  aggressive recovery and active resume .part protection.
- [S18-F04] MangaReader backward page jump force-overwriting stale higher
  progress outbox entries, clearing cleanly on PATCH success, and preserving
  concurrent same-second completed entries via expected_completed /
  expected_write_seq CAS guards.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s)
        return s
    end
end

local ApiClient = require("api_client")
local Launcher = require("launcher")
local Storage = require("storage")
local RenderSlots = require("reader.render_slots")
local ReaderSettings = require("reader.reader_settings")
local StreamReader = require("reader.stream_reader")
local NativeEpubBridge = require("reader.native_epub_bridge")
local Mocks = require("spec.helpers.reader_stream_mocks")

local makeTempDir = Mocks.makeTempDir
local removeDirRecursive = Mocks.removeDirRecursive
local makeFakeUIManager = Mocks.makeFakeUIManager
local makeMockDevice = Mocks.makeMockDevice
local makeMockReaderSettings = Mocks.makeMockReaderSettings
local makeMockPageSource = Mocks.makeMockPageSource
local makeMockImagePipeline = Mocks.makeMockImagePipeline

local function makePages(count)
    local pages = {}
    for i = 1, count do
        pages[i] = { number = i, width = 1000, height = 1400 }
    end
    return pages
end

-- ============================================================================
-- [S18-F02] Server readingDirection Propagation & Explicit Override Priority
-- ============================================================================

describe("[S18-F02] MangaReader server readingDirection injection & RenderSlots.isRtl", function()
    it("normalizes whitespace/case and safely handles non-string values in RenderSlots.isRtl", function()
        assert.is_false(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = "LEFT_TO_RIGHT",
        }))
        assert.is_false(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = "  left_to_right \t\n",
        }))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = "RIGHT_TO_LEFT",
        }))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = "",
        }))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = "   ",
        }))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = 123,
        }))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "default_rtl",
            series_reading_direction = {},
        }))
        assert.is_true(RenderSlots.isRtl({
            reading_mode = "rtl",
            series_reading_direction = " left_to_right ",
        }))
        assert.is_false(RenderSlots.isRtl({
            reading_mode = "ltr",
            series_reading_direction = "RIGHT_TO_LEFT",
        }))
    end)

    it("injects series.metadata.readingDirection into getEffectiveSettings and turns pages LTR on right tap", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl" })
        local src = makeMockPageSource({
            ["b-ltr-1"] = {
                book_id = "b-ltr-1",
                total_pages = 5,
                pages = makePages(5),
            },
        })

        local reader = StreamReader.new({
            series = {
                id = "s-ltr",
                metadata = { readingDirection = " left_to_right " },
            },
            book = { id = "b-ltr-1", seriesId = "s-ltr", title = "Western Vol 1" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            device = makeMockDevice(false),
            chrome = false,
        })

        reader:open()
        local eff = reader:getEffectiveSettings()
        assert.are.equal("LEFT_TO_RIGHT", eff.series_reading_direction)
        assert.is_false(StreamReader.isRtl(eff))
        assert.are.equal(1, reader.current_slot_index)

        -- In LTR mode, tapping the right third MUST advance forward to page 2.
        reader:onTapReader(nil, { pos = { x = 880, y = 700 } })
        assert.are.equal(2, reader.current_slot_index)

        -- Tapping the left third MUST go backward to page 1.
        reader:onTapReader(nil, { pos = { x = 120, y = 700 } })
        assert.are.equal(1, reader.current_slot_index)

        reader:onCloseWidget()
    end)

    it("falls back through series.readingDirection, book.readingDirectionHint, book.metadata, and manifest", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl" })
        local src = makeMockPageSource({
            ["b-hint"] = {
                book_id = "b-hint",
                total_pages = 4,
                pages = makePages(4),
            },
            ["b-manifest"] = {
                book_id = "b-manifest",
                readingDirection = " left_to_right ",
                total_pages = 4,
                pages = makePages(4),
            },
        })

        -- 1. book.readingDirectionHint when series has no readingDirection.
        local reader_hint = StreamReader.new({
            series = { id = "s-hint", metadata = { readingDirection = "   " } },
            book = { id = "b-hint", seriesId = "s-hint", readingDirectionHint = "LEFT_TO_RIGHT" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader_hint:open()
        local eff_hint = reader_hint:getEffectiveSettings()
        assert.are.equal("LEFT_TO_RIGHT", eff_hint.series_reading_direction)
        assert.is_false(StreamReader.isRtl(eff_hint))
        reader_hint:onTapReader(nil, { pos = { x = 880, y = 700 } })
        assert.are.equal(2, reader_hint.current_slot_index)
        reader_hint:onCloseWidget()

        -- 2. series.readingDirection beats book.readingDirectionHint.
        local reader_ser_flat = StreamReader.new({
            series = { id = "s-flat", readingDirection = "right_to_left" },
            book = { id = "b-hint", seriesId = "s-flat", readingDirectionHint = "LEFT_TO_RIGHT" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader_ser_flat:open()
        assert.are.equal("RIGHT_TO_LEFT", reader_ser_flat:getEffectiveSettings().series_reading_direction)
        assert.is_true(StreamReader.isRtl(reader_ser_flat:getEffectiveSettings()))
        reader_ser_flat:onCloseWidget()

        -- 3. book.metadata.readingDirection when hint is absent.
        local reader_book_meta = StreamReader.new({
            series = { id = "s-bmeta" },
            book = { id = "b-hint", seriesId = "s-bmeta", metadata = { readingDirection = "left_to_right" } },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader_book_meta:open()
        assert.are.equal("LEFT_TO_RIGHT", reader_book_meta:getEffectiveSettings().series_reading_direction)
        assert.is_false(StreamReader.isRtl(reader_book_meta:getEffectiveSettings()))
        reader_book_meta:onCloseWidget()

        -- 4. manifest.readingDirection as last server fallback.
        local reader_manifest = StreamReader.new({
            series = { id = "s-man" },
            book = { id = "b-manifest", seriesId = "s-man" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader_manifest:open()
        assert.are.equal("LEFT_TO_RIGHT", reader_manifest:getEffectiveSettings().series_reading_direction)
        assert.is_false(StreamReader.isRtl(reader_manifest:getEffectiveSettings()))
        reader_manifest:onCloseWidget()
    end)

    it("keeps default RTL when server specifies RIGHT_TO_LEFT or omits readingDirection", function()
        local ui = makeFakeUIManager()
        local rs = makeMockReaderSettings({ reading_mode = "default_rtl" })
        local src = makeMockPageSource({
            ["b-rtl"] = { book_id = "b-rtl", total_pages = 3, pages = makePages(3) },
        })

        local r_rtl = StreamReader.new({
            series = { id = "s-rtl", metadata = { readingDirection = "RIGHT_TO_LEFT" } },
            book = { id = "b-rtl", seriesId = "s-rtl" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        r_rtl:open()
        assert.are.equal("RIGHT_TO_LEFT", r_rtl:getEffectiveSettings().series_reading_direction)
        assert.is_true(StreamReader.isRtl(r_rtl:getEffectiveSettings()))
        -- In RTL mode, tapping the left third advances forward to page 2.
        r_rtl:onTapReader(nil, { pos = { x = 120, y = 700 } })
        assert.are.equal(2, r_rtl.current_slot_index)
        r_rtl:onCloseWidget()

        local r_default = StreamReader.new({
            series = { id = "s-none" },
            book = { id = "b-rtl", seriesId = "s-none" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = rs,
            ui_manager = ui,
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        r_default:open()
        assert.is_nil(r_default:getEffectiveSettings().series_reading_direction)
        assert.is_true(StreamReader.isRtl(r_default:getEffectiveSettings()))
        r_default:onCloseWidget()
    end)

    it("honors explicit series/device reading_mode overrides over server readingDirection", function()
        local tmp_dir = makeTempDir("ma_s18_f02_ov")
        local ok_test, err_test = pcall(function()
            local s_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
            local rs = ReaderSettings.new({
                storage = Storage,
                storage_opts = s_opts,
                device_id = "dev-f02",
            })
            local src = makeMockPageSource({
                ["b-ov"] = { book_id = "b-ov", total_pages = 3, pages = makePages(3) },
            })

            local reader = StreamReader.new({
                series = { id = "s-ov-ltr", metadata = { readingDirection = "LEFT_TO_RIGHT" } },
                book = { id = "b-ov", seriesId = "s-ov-ltr" },
                page_source = src,
                image_pipeline = makeMockImagePipeline(),
                reader_settings = rs,
                storage = Storage,
                storage_opts = s_opts,
                ui_manager = makeFakeUIManager(),
                screen = { w = 1000, h = 1400, dpi = 300 },
                chrome = false,
            })
            reader:open()
            assert.is_false(StreamReader.isRtl(reader:getEffectiveSettings()))

            -- Series-level explicit "rtl" override MUST beat server LEFT_TO_RIGHT.
            assert.is_true(rs:setSetting("series", "s-ov-ltr", "reading_mode", "rtl"))
            assert.is_true(StreamReader.isRtl(reader:getEffectiveSettings()))

            -- Removing series override and applying device-level "rtl" override also beats server LEFT_TO_RIGHT.
            assert.is_true(rs:clearSeriesKey("s-ov-ltr", "reading_mode"))
            assert.is_true(rs:setSetting("device", nil, "reading_mode", "rtl"))
            assert.is_true(StreamReader.isRtl(reader:getEffectiveSettings()))

            -- Reverting device override back to default_rtl resumes server LEFT_TO_RIGHT.
            assert.is_true(rs:setSetting("device", nil, "reading_mode", "default_rtl"))
            assert.is_false(StreamReader.isRtl(reader:getEffectiveSettings()))
            reader:onCloseWidget()

            -- Reverse case: server RIGHT_TO_LEFT with explicit user "ltr" returns false.
            local reader_rtl_srv = StreamReader.new({
                series = { id = "s-ov-rtl", metadata = { readingDirection = "RIGHT_TO_LEFT" } },
                book = { id = "b-ov", seriesId = "s-ov-rtl" },
                page_source = src,
                image_pipeline = makeMockImagePipeline(),
                reader_settings = rs,
                storage = Storage,
                storage_opts = s_opts,
                ui_manager = makeFakeUIManager(),
                screen = { w = 1000, h = 1400, dpi = 300 },
                chrome = false,
            })
            reader_rtl_srv:open()
            assert.is_true(StreamReader.isRtl(reader_rtl_srv:getEffectiveSettings()))
            assert.is_true(rs:setSetting("series", "s-ov-rtl", "reading_mode", "ltr"))
            assert.is_false(StreamReader.isRtl(reader_rtl_srv:getEffectiveSettings()))
            reader_rtl_srv:onCloseWidget()
        end)
        removeDirRecursive(tmp_dir)
        assert.is_true(ok_test, tostring(err_test))
    end)

    it("also injects series_reading_direction when reader_settings is nil (_fallback_settings branch)", function()
        local src = makeMockPageSource({
            ["b-fb"] = { book_id = "b-fb", total_pages = 3, pages = makePages(3) },
        })
        local reader = StreamReader.new({
            series = { id = "s-fb", metadata = { readingDirection = "LEFT_TO_RIGHT" } },
            book = { id = "b-fb", seriesId = "s-fb" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = false,
            ui_manager = makeFakeUIManager(),
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader.reader_settings = nil
        local eff = reader:getEffectiveSettings()
        assert.are.equal("LEFT_TO_RIGHT", eff.series_reading_direction)
        assert.is_false(StreamReader.isRtl(eff))
        reader:onCloseWidget()
    end)
end)

-- ============================================================================
-- [S18-F03] & [S18-F01] NativeEpubBridge Proxy Forwarding & Pre-Download Prune
-- ============================================================================

describe("[S18-F03] NativeEpubBridge proxy forwarding and pre-download orphan temp pruning", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("ma_s18_f03")
        Launcher.resetState()
        NativeEpubBridge._resetDefaultForTest()
    end)

    after_each(function()
        NativeEpubBridge._resetDefaultForTest()
        Launcher.resetState()
        removeDirRecursive(tmp_dir)
    end)

    it("forwards auth proxy_mode/url/username/password verbatim into dedicated ApiClient client_opts", function()
        local s_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }

        -- 1. Real Storage.saveAuth persisted config (normalized valid mode "always" + socks5 URL + creds).
        assert.is_true(Storage.saveAuth({
            server_url = "https://epub-proxy.example.com",
            api_key = "fk115_proxy_key",
            proxy_mode = "always",
            proxy_url = "socks5://127.0.0.1:1080",
            proxy_username = "alice",
            proxy_password = "secret",
        }, s_opts))

        local captured_disk = {}
        local bridge_disk = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = s_opts,
            launcher = Launcher,
            api_client_factory = function(opts)
                captured_disk[#captured_disk + 1] = opts
                return { close = function() end }
            end,
        })

        -- Even with a stale fallback_client carrying different proxy values, persisted cfg.auth MUST win.
        local stale_fb = {
            server_url = "https://stale.example.com",
            proxy_config = {
                mode = "off",
                url = "http://old-proxy:8080",
                username = "old_user",
                password = "old_pass",
            },
        }
        bridge_disk:_createDedicatedApiClient({ storage = Storage, storage_opts = s_opts }, stale_fb)
        assert.are.equal(1, #captured_disk)
        assert.are.equal("always", captured_disk[1].proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", captured_disk[1].proxy_url)
        assert.are.equal("alice", captured_disk[1].proxy_username)
        assert.are.equal("secret", captured_disk[1].proxy_password)

        -- 2. Custom storage returning arbitrary proxy_mode="socks5" verbatim without dropping fields.
        local custom_storage = {
            loadConfig = function()
                return {
                    auth = {
                        server_url = "https://epub-custom.example.com",
                        api_key = "fk115_custom_key",
                        proxy_mode = "socks5",
                        proxy_url = "socks5://127.0.0.1:1080",
                        proxy_username = "alice",
                        proxy_password = "secret",
                    },
                }
            end,
        }
        local captured_custom = {}
        local bridge_custom = NativeEpubBridge.new({
            storage = custom_storage,
            launcher = Launcher,
            api_client_factory = function(opts)
                captured_custom[#captured_custom + 1] = opts
                return { close = function() end }
            end,
        })
        bridge_custom:_createDedicatedApiClient({ storage = custom_storage }, nil)
        assert.are.equal(1, #captured_custom)
        assert.are.equal("socks5", captured_custom[1].proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", captured_custom[1].proxy_url)
        assert.are.equal("alice", captured_custom[1].proxy_username)
        assert.are.equal("secret", captured_custom[1].proxy_password)
    end)

    it("falls back to fallback_client.proxy_config and flat fields when cfg.auth omits proxy settings", function()
        local s_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        -- Save auth WITHOUT any proxy fields on disk.
        assert.is_true(Storage.saveAuth({
            server_url = "https://epub-fb.example.com",
            api_key = "fk115_fb_key",
        }, s_opts))

        local fm_client = ApiClient.new({
            server_url = "https://epub-fb.example.com",
            api_key = "fk115_fb_key",
            proxy_mode = "auto",
            proxy_url = "socks5://127.0.0.1:1080",
            proxy_username = "bob",
            proxy_password = "pw_bob",
        })

        local captured = {}
        local bridge = NativeEpubBridge.new({
            storage = Storage,
            storage_opts = s_opts,
            launcher = Launcher,
            api_client_factory = function(opts)
                captured[#captured + 1] = opts
                return { close = function() end }
            end,
        })

        -- 1. Fallback to ApiClient.proxy_config (mode/url/username/password).
        bridge:_createDedicatedApiClient({ storage = Storage, storage_opts = s_opts }, fm_client)
        fm_client:close()
        assert.are.equal(1, #captured)
        assert.are.equal("auto", captured[1].proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", captured[1].proxy_url)
        assert.are.equal("bob", captured[1].proxy_username)
        assert.are.equal("pw_bob", captured[1].proxy_password)

        -- 2. Fallback to flat fallback_client.proxy_* fields.
        local flat_fb = {
            server_url = "https://epub-fb.example.com",
            proxy_mode = "always",
            proxy_url = "http://127.0.0.1:8080",
            proxy_username = "carol",
            proxy_password = "pw_carol",
        }
        bridge:_createDedicatedApiClient({ storage = Storage, storage_opts = s_opts }, flat_fb)
        assert.are.equal(2, #captured)
        assert.are.equal("always", captured[2].proxy_mode)
        assert.are.equal("http://127.0.0.1:8080", captured[2].proxy_url)
        assert.are.equal("carol", captured[2].proxy_username)
        assert.are.equal("pw_carol", captured[2].proxy_password)

        -- 3. Explicit persisted proxy_mode="off" MUST override stale fallback_client.proxy_config.
        assert.is_true(Storage.saveAuth({
            proxy_mode = "off",
        }, s_opts))
        bridge:_createDedicatedApiClient({ storage = Storage, storage_opts = s_opts }, flat_fb)
        assert.are.equal(3, #captured)
        assert.are.equal("off", captured[3].proxy_mode)
        assert.are.equal("", captured[3].proxy_url)
    end)

    it("prunes orphan temp files before probeFreeBytes, retries on low space, and protects active resume .part", function()
        local s_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local epub_path = Storage.getEpubCachePath("epub-prune-1", s_opts)
        local expected_part = epub_path .. ".part"

        local events = {}
        local prune_calls = {}
        local simulated_free = 10 * 1024 * 1024 -- < 32 MiB initially

        local spy_storage = setmetatable({}, { __index = Storage })
        function spy_storage.pruneOrphanTempFiles(opts)
            prune_calls[#prune_calls + 1] = opts
            events[#events + 1] = "prune:" .. tostring(opts.part_max_age_sec)
            if opts.part_max_age_sec == 0 then
                -- Aggressive orphan .part sweep frees 40 MiB!
                simulated_free = 50 * 1024 * 1024
                return 2, 40 * 1024 * 1024
            end
            return 1, 1024 * 1024
        end

        local downloads = {}
        local shown = {}
        local mock_client = {
            downloadEpub = function(_self, book_id, sink_path, dl_opts, cb)
                events[#events + 1] = "download"
                downloads[#downloads + 1] = { book_id = book_id, sink_path = sink_path, dl_opts = dl_opts }
                if cb then
                    cb(true, { sink_path = sink_path, bytes_written = 8192 })
                end
                return true
            end,
        }

        local bridge = NativeEpubBridge.new({
            storage = spy_storage,
            storage_opts = s_opts,
            launcher = Launcher,
            api_client = mock_client,
            reader_ui = {
                showReader = function(_self, path)
                    shown[#shown + 1] = path
                end,
            },
            free_bytes_fn = function()
                events[#events + 1] = "probe"
                return simulated_free
            end,
            file_exists_fn = function()
                return false
            end,
        })

        local done_ok, done_res
        local ok_open = bridge:openEpub(
            { id = "epub-prune-1", mediaProfile = "EPUB" },
            { download_opts = { resume_from_bytes = 4096 } },
            function(ok, res)
                done_ok, done_res = ok, res
            end
        )

        assert.is_true(ok_open)
        assert.is_true(done_ok)
        assert.are.equal(epub_path, done_res.epub_path)
        assert.are.equal(1, #downloads)
        assert.are.equal(epub_path, shown[1])

        -- Verify exact sequence: initial prune(3600) -> probe(10M) -> aggressive prune(0) -> probe(50M) -> download.
        assert.are.same({ "prune:3600", "probe", "prune:0", "probe", "download" }, events)
        assert.are.equal(2, #prune_calls)
        assert.are.equal(3600, prune_calls[1].part_max_age_sec)
        assert.are.equal(0, prune_calls[1].tmp_max_age_sec)
        assert.are.equal(tmp_dir, prune_calls[1].data_dir)
        assert.is_table(prune_calls[1].keep_paths)
        assert.is_true(prune_calls[1].keep_paths[expected_part])

        assert.are.equal(0, prune_calls[2].part_max_age_sec)
        assert.are.equal(0, prune_calls[2].tmp_max_age_sec)
        assert.is_table(prune_calls[2].keep_paths)
        assert.is_true(prune_calls[2].keep_paths[expected_part])

        -- Must never mutate caller's storage_opts table.
        assert.is_nil(s_opts.part_max_age_sec)
        assert.is_nil(s_opts.keep_paths)

        -- Also verify insufficient_disk_space rejection when aggressive prune still cannot free enough room.
        local low_events = {}
        local low_bridge = NativeEpubBridge.new({
            storage = spy_storage,
            storage_opts = s_opts,
            launcher = Launcher,
            api_client = mock_client,
            free_bytes_fn = function()
                low_events[#low_events + 1] = "probe"
                return 8 * 1024 * 1024
            end,
            file_exists_fn = function()
                return false
            end,
        })
        local rej_ok, rej_err = low_bridge:openEpub({ id = "epub-prune-low", mediaProfile = "EPUB" }, {})
        assert.is_false(rej_ok)
        assert.are.equal("insufficient_disk_space", rej_err)
        assert.are.equal(2, #low_events)
        assert.are.equal(1, #downloads)
    end)
end)

-- ============================================================================
-- [S18-F04] Backward Jump Outbox Force Overwrite & expected_completed CAS Guard
-- ============================================================================

describe("[S18-F04] MangaReader flushProgressNow backward jump overwrite & CAS guards", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("ma_s18_f04")
    end)

    after_each(function()
        removeDirRecursive(tmp_dir)
    end)

    it("force-overwrites higher stale outbox page on backward jump and removes entry cleanly on PATCH success", function()
        local s_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        Storage.ensureZones(s_opts)

        -- Pre-seed offline outbox with a higher page (page 15) and also test a completed book (page 20).
        assert.is_true(Storage.enqueueProgress({
            book_id = "b-back",
            page = 15,
            completed = false,
            client_ts = 1700000100,
        }, s_opts))
        assert.is_true(Storage.enqueueProgress({
            book_id = "b-reread",
            page = 20,
            completed = true,
            client_ts = 1700000100,
        }, s_opts))

        local pending_cbs = {}
        local deferred_api = {}
        function deferred_api:patchReadProgress(book_id, payload, cb)
            pending_cbs[#pending_cbs + 1] = { book_id = book_id, payload = payload, cb = cb }
        end

        local src = makeMockPageSource({
            ["b-back"] = { book_id = "b-back", total_pages = 20, pages = makePages(20) },
            ["b-reread"] = { book_id = "b-reread", total_pages = 20, pages = makePages(20) },
        })

        -- 1. Uncompleted book with outbox page=15: explicit jump back to page 5.
        local reader = StreamReader.new({
            book = { id = "b-back", title = "BackJump" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = makeMockReaderSettings(),
            storage = Storage,
            storage_opts = s_opts,
            api_client = deferred_api,
            ui_manager = makeFakeUIManager(),
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader:open()
        reader:goToPage(5)
        assert.is_true(reader:flushProgressNow())

        -- Outbox MUST be overwritten immediately to page=5 (NOT clamped at 15!).
        local mid_outbox = Storage.loadProgressOutbox(s_opts)
        assert.is_table(mid_outbox["b-back"])
        assert.are.equal(5, mid_outbox["b-back"].page)
        assert.is_false(mid_outbox["b-back"].completed)

        -- Once server PATCH succeeds, outbox entry MUST be completely removed (nil).
        assert.are.equal(1, #pending_cbs)
        assert.are.equal(5, pending_cbs[1].payload.page)
        assert.is_false(pending_cbs[1].payload.completed)
        pending_cbs[1].cb(true)

        local after_outbox = Storage.loadProgressOutbox(s_opts)
        assert.is_nil(after_outbox["b-back"])
        reader:onCloseWidget()

        -- 2. Completed book with outbox page=20, completed=true: explicit re-read jump to page 5.
        local reread_pending = {}
        local reread_api = {
            patchReadProgress = function(_self, book_id, payload, cb)
                reread_pending[#reread_pending + 1] = { book_id = book_id, payload = payload, cb = cb }
            end,
        }
        local reader2 = StreamReader.new({
            book = { id = "b-reread", title = "Reread" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = makeMockReaderSettings(),
            storage = Storage,
            storage_opts = s_opts,
            api_client = reread_api,
            ui_manager = makeFakeUIManager(),
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })
        reader2:open()
        reader2:goToPage(5)
        assert.is_true(reader2:flushProgressNow())

        local mid_reread = Storage.loadProgressOutbox(s_opts)
        assert.is_table(mid_reread["b-reread"])
        assert.are.equal(5, mid_reread["b-reread"].page)
        assert.is_false(mid_reread["b-reread"].completed)

        assert.are.equal(1, #reread_pending)
        reread_pending[1].cb(true)
        assert.is_nil(Storage.loadProgressOutbox(s_opts)["b-reread"])
        reader2:onCloseWidget()
    end)

    it("guards same-second concurrent completed=true updates via expected_completed and forwards expected_write_seq", function()
        local fixed_ts = 1700000500
        local s_opts = {
            data_dir = tmp_dir,
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
            now_fn = function()
                return fixed_ts
            end,
        }
        Storage.ensureZones(s_opts)

        local seq_counter = 0
        local remove_records = {}
        local spy_storage = setmetatable({}, { __index = Storage })
        function spy_storage.enqueueProgress(entry, opts)
            local ok, err, saved = Storage.enqueueProgress(entry, opts)
            if ok and type(saved) == "table" then
                seq_counter = seq_counter + 1
                saved.write_seq = seq_counter
            end
            return ok, err, saved
        end
        function spy_storage.removeProgressOutbox(book_id, opts)
            local ok, status = Storage.removeProgressOutbox(book_id, opts)
            remove_records[#remove_records + 1] = {
                book_id = book_id,
                opts = opts,
                ok = ok,
                status = status,
            }
            return ok, status
        end

        local pending_cbs = {}
        local deferred_api = {
            patchReadProgress = function(_self, book_id, payload, cb)
                pending_cbs[#pending_cbs + 1] = { book_id = book_id, payload = payload, cb = cb }
            end,
        }

        local src = makeMockPageSource({
            ["b-race"] = { book_id = "b-race", total_pages = 20, pages = makePages(20) },
        })
        local reader = StreamReader.new({
            book = { id = "b-race", title = "SameSecondRace" },
            page_source = src,
            image_pipeline = makeMockImagePipeline(),
            reader_settings = makeMockReaderSettings(),
            storage = spy_storage,
            storage_opts = s_opts,
            api_client = deferred_api,
            ui_manager = makeFakeUIManager(),
            screen = { w = 1000, h = 1400, dpi = 300 },
            chrome = false,
        })

        reader:open()
        reader:goToPage(5)
        -- Flush #1: page=5, completed=false at fixed_ts stays in-flight.
        assert.is_true(reader:flushProgressNow())
        assert.are.equal(1, #pending_cbs)

        -- Same second (same client_ts AND same page=5), outbox transitions to completed=true!
        assert.is_true(Storage.enqueueProgress({
            book_id = "b-race",
            page = 5,
            completed = true,
            client_ts = fixed_ts,
        }, s_opts))

        -- Slow Flush #1 (completed=false) resolves ok=true: MUST NOT evict the completed=true outbox record!
        pending_cbs[1].cb(true)

        assert.are.equal(1, #remove_records)
        assert.is_false(remove_records[1].opts.expected_completed)
        assert.are.equal(1, remove_records[1].opts.expected_write_seq)
        assert.are.equal("stale_skipped", remove_records[1].status)

        local preserved = Storage.loadProgressOutbox(s_opts)
        assert.is_table(preserved["b-race"])
        assert.is_true(preserved["b-race"].completed)
        assert.are.equal(5, preserved["b-race"].page)

        -- Must never mutate reader.storage_opts in place.
        assert.is_nil(s_opts.expected_completed)
        assert.is_nil(s_opts.expected_write_seq)

        reader:onCloseWidget()
    end)
end)
