-- Comprehensive unit tests for storage.lua, usb_auth.lua, and launcher.lua (Wave K-1).

local lfs = require("lfs")
local Storage = require("storage")
local UsbAuth = require("usb_auth")
local Launcher = require("launcher")

local tmp_counter = 0

local function makeTempDir(prefix)
    tmp_counter = tmp_counter + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "ma_test") .. "_" .. tostring(tmp_counter)
    assert(lfs.mkdir(dir), "failed to create temp test directory: " .. dir)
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

local function writeRawFile(path, content)
    local f = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:close())
end

local function readRawFile(path)
    local f = assert(io.open(path, "rb"))
    local data = f:read("*a")
    f:close()
    return data
end

describe("storage.lua", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("storage")
    end)

    after_each(function()
        removeTree(tmp_dir)
    end)

    it("resolves hidden 3-zone paths from DataStorage and supports sd_override", function()
        local mock_ds = {
            getDataDir = function()
                return tmp_dir .. "/.adds/koreader/data"
            end,
            getSettingsDir = function()
                return tmp_dir .. "/.adds/koreader/settings"
            end,
        }

        local root = Storage.getDataRoot({ data_storage = mock_ds })
        assert.are.equal(tmp_dir .. "/.adds/koreader/data/mangaalpha", root)
        assert.is_nil(root:match("^/tmp/mangaalpha"))

        local zones = Storage.getZones({ data_storage = mock_ds })
        assert.are.equal(root, zones.root)
        assert.are.equal(root .. "/cache", zones.cache)
        assert.are.equal(root .. "/cache/covers", zones.covers)
        assert.are.equal(root .. "/cache/epub_temp", zones.epub_temp)
        assert.are.equal(root .. "/downloads", zones.downloads)
        assert.are.equal(root .. "/state", zones.state)

        assert.are.equal(tmp_dir .. "/.adds/koreader/settings/mangaalpha.lua", Storage.getSettingsPath({ data_storage = mock_ds }))
        assert.are.equal(zones.state .. "/progress_outbox.lua", Storage.getProgressOutboxPath({ data_storage = mock_ds }))
        assert.are.equal(zones.state .. "/offline_index.lua", Storage.getOfflineIndexPath({ data_storage = mock_ds }))

        local sd_root = Storage.getDataRoot({
            data_storage = mock_ds,
            sd_override = tmp_dir .. "/ext_sd/.mangaalpha/",
        })
        assert.are.equal(tmp_dir .. "/ext_sd/.mangaalpha", sd_root)

        local ensured = assert(Storage.ensureZones({ data_dir = tmp_dir .. "/data" }))
        assert.are.equal("directory", lfs.attributes(ensured.root, "mode"))
        assert.are.equal("directory", lfs.attributes(ensured.cache, "mode"))
        assert.are.equal("directory", lfs.attributes(ensured.covers, "mode"))
        assert.are.equal("directory", lfs.attributes(ensured.epub_temp, "mode"))
        assert.are.equal("directory", lfs.attributes(ensured.downloads, "mode"))
        assert.are.equal("directory", lfs.attributes(ensured.state, "mode"))
    end)

    it("produces deterministic sanitized EPUB and cover cache paths without traversal", function()
        local opts = { data_dir = tmp_dir .. "/data" }
        local epub1 = Storage.getEpubCachePath("0K8X-book_42", opts)
        local epub2 = Storage.getEpubCachePath("0K8X-book_42", opts)
        assert.are.equal(epub1, epub2)
        assert.are.equal(tmp_dir .. "/data/mangaalpha/cache/epub_temp/0K8X-book_42.epub", epub1)

        local evil_epub = Storage.getEpubCachePath("../../etc/passwd", opts)
        assert.is_nil(evil_epub:find("%.%.", 1, true))
        assert.are.equal(tmp_dir .. "/data/mangaalpha/cache/epub_temp/______etc_passwd.epub", evil_epub)

        local cover_path = Storage.getCoverCachePath("series", "vol/1..2", opts)
        assert.is_nil(cover_path:find("%.%.", 1, true))
        assert.are.equal(tmp_dir .. "/data/mangaalpha/cache/covers/series_vol_1__2.img", cover_path)
    end)

    it("performs atomicWriteFile with fsync ordering, FUSE tolerance, and tmp cleanup on failure", function()
        local target = tmp_dir .. "/nested/config.dat"
        local events = {}
        local mock_ffi = {
            fsyncOpenedFile = function(fh, data_only)
                assert.is_not_nil(fh)
                assert.is_true(data_only)
                events[#events + 1] = "fsync_file"
            end,
            fsyncDirectory = function(dir)
                assert.are.equal(tmp_dir .. "/nested", dir)
                events[#events + 1] = "fsync_dir"
            end,
        }

        local ok, err = Storage.atomicWriteFile(target, "v1-payload", {
            ffi_util = mock_ffi,
            rename_fn = function(src, dst)
                events[#events + 1] = "rename"
                return os.rename(src, dst)
            end,
        })
        assert.is_true(ok)
        assert.is_nil(err)
        assert.are.same({ "fsync_file", "rename", "fsync_dir" }, events)
        assert.are.equal("v1-payload", readRawFile(target))
        assert.is_nil(lfs.attributes(target .. ".tmp"))

        -- Tolerate fsync errors on Android FUSE / FAT32 mounts.
        local ok_fuse, err_fuse = Storage.atomicWriteFile(target, "v2-payload", {
            ffi_util = {
                fsyncOpenedFile = function()
                    error("EINVAL: unsupported on FUSE")
                end,
                fsyncDirectory = function()
                    error("EINVAL: unsupported on FAT32")
                end,
            },
        })
        assert.is_true(ok_fuse)
        assert.is_nil(err_fuse)
        assert.are.equal("v2-payload", readRawFile(target))

        -- On rename failure, clean up .tmp and keep previous file content intact.
        local ok_fail, err_fail = Storage.atomicWriteFile(target, "v3-broken", {
            ffi_util = false,
            rename_fn = function()
                return nil, "simulated_rename_error"
            end,
        })
        assert.is_false(ok_fail)
        assert.are.equal("simulated_rename_error", err_fail)
        assert.is_nil(lfs.attributes(target .. ".tmp"))
        -- On write failure, close handle, clean up .tmp, and preserve previous file content.
        local closed_on_write_err = false
        local ok_wfail, err_wfail = Storage.atomicWriteFile(target, "v4-write-fail", {
            ffi_util = false,
            open_fn = function(p, mode)
                local real_f = assert(io.open(p, mode))
                return {
                    write = function()
                        return nil, "simulated_enospc"
                    end,
                    flush = function()
                        return true
                    end,
                    close = function()
                        closed_on_write_err = true
                        return real_f:close()
                    end,
                }
            end,
        })
        assert.is_false(ok_wfail)
        assert.are.equal("simulated_enospc", err_wfail)
        assert.is_true(closed_on_write_err)
        assert.is_nil(lfs.attributes(target .. ".tmp"))
        assert.are.equal("v2-payload", readRawFile(target))
    end)

    it("serializes Lua tables deterministically and sandboxes readLuaTable", function()
        local t1 = {
            z = true,
            a = 42,
            nested = {
                ["end"] = "keyword_key",
                ["has\"quote\nline\\slash\0001"] = 0.125,
                list = { 10, 20, 30 },
                sparse = { [1] = "first", [3] = "third" },
                [false] = "bool_false",
                [true] = "bool_true",
            },
        }
        local t2 = {
            nested = {
                [true] = "bool_true",
                sparse = { [3] = "third", [1] = "first" },
                list = { 10, 20, 30 },
                ["has\"quote\nline\\slash\0001"] = 0.125,
                ["end"] = "keyword_key",
                [false] = "bool_false",
            },
            a = 42,
            z = true,
        }

        local s1, e1 = Storage.serializeLuaTable(t1)
        local s2, e2 = Storage.serializeLuaTable(t2)
        assert.is_nil(e1)
        assert.is_nil(e2)
        assert.are.equal(s1, s2)

        local tbl_path = tmp_dir .. "/state/table.lua"
        local ok_w, err_w = Storage.atomicWriteLuaTable(tbl_path, t1, { ffi_util = false })
        assert.is_true(ok_w)
        assert.is_nil(err_w)

        local loaded, err_r = Storage.readLuaTable(tbl_path)
        assert.is_nil(err_r)
        assert.are.same(t1, loaded)

        -- Cyclic table rejection
        local cyclic = {}
        cyclic.self_ref = cyclic
        local ok_cyc, err_cyc = Storage.atomicWriteLuaTable(tbl_path, cyclic)
        assert.is_false(ok_cyc)
        assert.is_truthy(tostring(err_cyc):find("cyclic", 1, true))

        -- Sandbox blocks host OS execution inside untrusted file
        local pwn_marker = tmp_dir .. "/pwned.txt"
        local evil_path = tmp_dir .. "/evil.lua"
        writeRawFile(evil_path, 'os.execute("touch ' .. pwn_marker .. '"); return { hacked = true }\n')
        local evil_tbl, evil_err = Storage.readLuaTable(evil_path)
        assert.is_nil(evil_tbl)
        assert.is_not_nil(evil_err)
        assert.is_nil(lfs.attributes(pwn_marker))

        -- Reject precompiled LuaJIT bytecode chunks
        local bc_path = tmp_dir .. "/bytecode.lua"
        writeRawFile(bc_path, string.dump(function()
            return { safe = false }
        end))
        local bc_tbl, bc_err = Storage.readLuaTable(bc_path)
        assert.is_nil(bc_tbl)
        assert.are.equal("bytecode_rejected", bc_err)

        -- Reject non-table return values & report missing files cleanly
        local non_tbl_path = tmp_dir .. "/scalar.lua"
        writeRawFile(non_tbl_path, "return 123\n")
        local sc_tbl, sc_err = Storage.readLuaTable(non_tbl_path)
        assert.is_nil(sc_tbl)
        assert.are.equal("invalid_table", sc_err)

        local missing_tbl, missing_err = Storage.readLuaTable(tmp_dir .. "/does_not_exist.lua")
        assert.is_nil(missing_tbl)
        assert.are.equal("not_found", missing_err)
    end)

    it("manages 3-subtree config tree, auth merging/clearing, and device nodes", function()
        local opts = { data_dir = tmp_dir .. "/data", settings_dir = tmp_dir .. "/settings", ffi_util = false }

        local initial, err_init = Storage.loadConfig(opts)
        assert.is_nil(err_init)
        assert.are.same({
            auth = { server_url = "", api_key = "", insecure_tls = false },
            global = {},
            devices = {},
            series = {},
        }, initial)

        initial.global.reading_direction = "rtl"
        initial.series["series-99"] = { display_mode = "split" }
        local node = Storage.ensureDeviceNode(initial, "kobo-libra-2", { dpi = 300, is_color = false })
        node.device_prefs.frontlight_warmth = 40
        assert.are.same({}, node.server_offload)

        assert.is_true(Storage.saveConfig(initial, opts))

        -- saveAuth merges credentials without losing global/devices/series
        assert.is_true(Storage.saveAuth({
            server_url = "https://manga.example.com",
            api_key = "fk115_demo_001",
            insecure_tls = true,
        }, opts))

        local cfg = Storage.loadConfig(opts)
        assert.are.equal("https://manga.example.com", cfg.auth.server_url)
        assert.are.equal("fk115_demo_001", cfg.auth.api_key)
        assert.is_true(cfg.auth.insecure_tls)
        assert.are.equal("rtl", cfg.global.reading_direction)
        assert.are.equal("split", cfg.series["series-99"].display_mode)
        assert.are.equal(40, cfg.devices["kobo-libra-2"].device_prefs.frontlight_warmth)
        assert.are.same({}, cfg.devices["kobo-libra-2"].server_offload)

        -- ensureDeviceNode preserves existing device_prefs & server_offload on re-call
        local updated_node = Storage.ensureDeviceNode(cfg, "kobo-libra-2", { dpi = 300, ram_mb = 512 })
        assert.are.equal(512, updated_node.hardware_profile.ram_mb)
        assert.are.equal(40, updated_node.device_prefs.frontlight_warmth)
        assert.are.same({}, updated_node.server_offload)

        -- clearAuth keeps server_url by default
        assert.is_true(Storage.clearAuth(opts))
        local after_clear = Storage.loadConfig(opts)
        assert.are.equal("", after_clear.auth.api_key)
        assert.are.equal("https://manga.example.com", after_clear.auth.server_url)
        assert.are.equal("rtl", after_clear.global.reading_direction)

        -- clearAuth with clear_server clears server_url and insecure_tls too
        assert.is_true(Storage.clearAuth({
            data_dir = opts.data_dir,
            settings_dir = opts.settings_dir,
            ffi_util = false,
            clear_server = true,
        }))
        local after_full_clear = Storage.loadConfig(opts)
        assert.are.equal("", after_full_clear.auth.api_key)
        assert.are.equal("", after_full_clear.auth.server_url)
        assert.is_false(after_full_clear.auth.insecure_tls)
    end)

    it("evicts oldest disk covers by modification time up to COVER_DISK_CACHE_MAX_BYTES", function()
        local opts = { data_dir = tmp_dir .. "/data" }
        local zones = assert(Storage.ensureZones(opts))

        local c1 = Storage.getCoverCachePath("series", "old_1", opts)
        local c2 = Storage.getCoverCachePath("series", "old_2", opts)
        local c3 = Storage.getCoverCachePath("series", "new_3", opts)
        local c4 = Storage.getCoverCachePath("series", "new_4", opts)
        local tmp_inflight = zones.covers .. "/inflight.img.tmp"

        writeRawFile(c1, string.rep("A", 1000))
        writeRawFile(c2, string.rep("B", 1000))
        writeRawFile(c3, string.rep("C", 1000))
        writeRawFile(c4, string.rep("D", 1000))
        writeRawFile(tmp_inflight, string.rep("T", 5000))

        assert(lfs.touch(c1, 1000, 1000))
        assert(lfs.touch(c2, 2000, 2000))
        assert(lfs.touch(c3, 3000, 3000))
        assert(lfs.touch(c4, 4000, 4000))

        -- Touching c1 via Storage.touchCoverCache refreshes mtime (true LRU -> c2 & c3 evicted instead of c1).
        local ok_t, err_t = Storage.touchCoverCache(c1, { now = 5000 })
        assert.is_true(ok_t)
        assert.is_nil(err_t)
        local ok_miss, err_miss = Storage.touchCoverCache(zones.covers .. "/missing.img")
        assert.is_false(ok_miss)
        assert.are.equal("not_found", err_miss)

        local stats = Storage.pruneCoverCache({ data_dir = opts.data_dir, max_bytes = 2000 })
        assert.are.equal(2, stats.deleted)
        assert.are.equal(2000, stats.freed_bytes)
        assert.are.equal(2000, stats.remaining_bytes)
        assert.is_not_nil(lfs.attributes(c1))
        assert.is_nil(lfs.attributes(c2))
        assert.is_nil(lfs.attributes(c3))
        assert.is_not_nil(lfs.attributes(c4))
        assert.is_not_nil(lfs.attributes(tmp_inflight))
    end)

    it("clears only cache/ (covers + epub_temp + .sdr) and never touches downloads/ or state/", function()
        local opts = { data_dir = tmp_dir .. "/data", settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local zones = assert(Storage.ensureZones(opts))

        local cover_file = Storage.getCoverCachePath("book", "b1", opts)
        local epub_file = Storage.getEpubCachePath("b1", opts)
        local sdr_dir = zones.epub_temp .. "/b1.sdr"
        assert(lfs.mkdir(sdr_dir))
        local sdr_meta = sdr_dir .. "/metadata.epub.lua"
        local download_file = zones.downloads .. "/vol01.cbz"
        local offline_index = Storage.getOfflineIndexPath(opts)

        writeRawFile(cover_file, "cover-bytes")
        writeRawFile(epub_file, "epub-bytes")
        writeRawFile(sdr_meta, "return { page = 7 }\n")
        writeRawFile(download_file, "precious-offline-archive")
        writeRawFile(offline_index, "return { count = 1 }\n")
        assert.is_true(Storage.enqueueProgress({ book_id = "b1", page = 12, completed = false }, opts))
        assert.is_true(Storage.saveAuth({ server_url = "https://manga.example.com", api_key = "fk115_keep" }, opts))

        local res = Storage.clearTempCache(opts)
        assert.is_true(res.ok)
        assert.is_nil(res.error)
        assert.is_nil(lfs.attributes(cover_file))
        assert.is_nil(lfs.attributes(epub_file))
        assert.is_nil(lfs.attributes(sdr_dir))
        assert.are.equal("directory", lfs.attributes(zones.covers, "mode"))
        assert.are.equal("directory", lfs.attributes(zones.epub_temp, "mode"))

        -- downloads/, state/, and settings/ MUST remain 100% untouched
        assert.are.equal("precious-offline-archive", readRawFile(download_file))
        assert.are.equal("return { count = 1 }\n", readRawFile(offline_index))
        local outbox = Storage.loadProgressOutbox(opts)
        assert.are.equal(12, outbox["b1"].page)
        local cfg = Storage.loadConfig(opts)
        assert.are.equal("fk115_keep", cfg.auth.api_key)
    end)

    it("merges and removes persistent offline progress outbox entries atomically", function()
        local opts = {
            data_dir = tmp_dir .. "/data",
            ffi_util = false,
            now_fn = function()
                return 1700000100
            end,
        }

        local ok1, err1 = Storage.enqueueProgress({ book_id = "b1", page = 10, completed = false }, opts)
        assert.is_true(ok1)
        assert.is_nil(err1)

        -- Lower page without force must not regress progress
        assert.is_true(Storage.enqueueProgress({ book_id = "b1", page = 4, completed = false, client_ts = 1700000200 }, opts))
        local ob = Storage.loadProgressOutbox(opts)
        assert.are.equal(10, ob["b1"].page)
        assert.is_false(ob["b1"].completed)
        assert.are.equal(1700000200, ob["b1"].client_ts)

        -- Force override rewinds page when not yet completed and strips directive flag
        assert.is_true(Storage.enqueueProgress({ book_id = "b1", page = 3, completed = false, force = true }, opts))
        ob = Storage.loadProgressOutbox(opts)
        assert.are.equal(3, ob["b1"].page)
        assert.is_nil(ob["b1"].force)

        -- Once completed == true, later non-completed writes preserve completed == true
        assert.is_true(Storage.enqueueProgress({ book_id = "b1", page = 25, completed = true }, opts))
        assert.is_true(Storage.enqueueProgress({ book_id = "b1", page = 12, completed = false }, opts))
        ob = Storage.loadProgressOutbox(opts)
        assert.is_true(ob["b1"].completed)
        assert.are.equal(25, ob["b1"].page)

        -- Independent book entry and atomic removal
        assert.is_true(Storage.enqueueProgress({ book_id = "b2", page = 5, completed = false }, opts))
        assert.is_true(Storage.removeProgressOutbox("b1", opts))
        ob = Storage.loadProgressOutbox(opts)
        assert.is_nil(ob["b1"])
        assert.are.equal(5, ob["b2"].page)

        -- Idempotent removal of already-deleted key
        assert.is_true(Storage.removeProgressOutbox("b1", opts))

        -- EPUB completion without page MUST keep page = nil (NEVER 0!)
        local ok_done, err_done, merged_done = Storage.enqueueProgress({
            book_id = "epub_done",
            completed = true,
            client_ts = 1700000300,
        }, opts)
        assert.is_true(ok_done)
        assert.is_nil(err_done)
        assert.is_nil(merged_done.page)
        assert.is_true(merged_done.completed)
        local ob_done = Storage.loadProgressOutbox(opts)
        assert.is_nil(ob_done["epub_done"].page)
        assert.is_true(ob_done["epub_done"].completed)

        -- CAS removeProgressOutbox protects newer client_ts and higher page from stale deletion.
        assert.is_true(Storage.enqueueProgress({
            book_id = "b_cas",
            page = 20,
            completed = false,
            client_ts = 1700000500,
        }, opts))
        local ok_s1, reason_s1 = Storage.removeProgressOutbox("b_cas", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = 1700000400,
            expected_page = 20,
        })
        assert.is_true(ok_s1)
        assert.are.equal("stale_skipped", reason_s1)
        assert.is_not_nil(Storage.loadProgressOutbox(opts)["b_cas"])

        local ok_s2, reason_s2 = Storage.removeProgressOutbox("b_cas", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = 1700000500,
            expected_page = 15,
        })
        assert.is_true(ok_s2)
        assert.are.equal("stale_skipped", reason_s2)
        assert.is_not_nil(Storage.loadProgressOutbox(opts)["b_cas"])

        local ok_del, reason_del = Storage.removeProgressOutbox("b_cas", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = 1700000500,
            expected_page = 20,
        })
        assert.is_true(ok_del)
        assert.is_nil(reason_del)
        assert.is_nil(Storage.loadProgressOutbox(opts)["b_cas"])
    end)

    it("validates image magic, saves/replaces screensaver covers atomically, and picks latest active cover", function()
        local opts = { data_dir = tmp_dir .. "/data", ffi_util = false }
        local zones = assert(Storage.ensureZones(opts))

        assert.are.equal(zones.cache .. "/screensaver_cover.jpg", Storage.getScreensaverCoverPath("jpeg", opts))
        assert.are.equal(zones.cache .. "/screensaver_cover.png", Storage.getScreensaverCoverPath(".PNG", opts))
        assert.are.equal(zones.cache .. "/screensaver_cover.webp", Storage.getScreensaverCoverPath("webp", opts))
        assert.are.equal(zones.state .. "/screensaver_backup.lua", Storage.getScreensaverBackupPath(opts))
        assert.is_nil(Storage.findActiveScreensaverCover(opts))

        -- Reject non-image bytes (HTML, JSON, empty, GIF).
        local bad_p1, bad_e1 = Storage.saveScreensaverCover("<html>error</html>", opts)
        assert.is_nil(bad_p1)
        assert.are.equal("unsupported_image_format", bad_e1)
        local bad_p2, bad_e2 = Storage.saveScreensaverCover("GIF89a123456", opts)
        assert.is_nil(bad_p2)
        assert.are.equal("unsupported_image_format", bad_e2)
        local bad_p3, bad_e3 = Storage.saveScreensaverCover("", opts)
        assert.is_nil(bad_p3)
        assert.are.equal("unsupported_image_format", bad_e3)

        -- Save JPEG cover -> found as active.
        local jpg_bytes = "\255\216\255\224\000\016JFIF\000\001jpgdata"
        local p_jpg, ext_jpg = Storage.saveScreensaverCover(jpg_bytes, opts)
        assert.are.equal(zones.cache .. "/screensaver_cover.jpg", p_jpg)
        assert.are.equal("jpg", ext_jpg)
        assert.are.equal(jpg_bytes, readRawFile(p_jpg))
        assert.are.equal(p_jpg, Storage.findActiveScreensaverCover(opts))

        -- Save PNG cover -> writes PNG atomically and removes stale .jpg variant.
        local png_bytes = "\137PNG\r\n\26\n\000\000\000\rIHDRpngdata"
        local p_png, ext_png = Storage.saveScreensaverCover(png_bytes, opts)
        assert.are.equal(zones.cache .. "/screensaver_cover.png", p_png)
        assert.are.equal("png", ext_png)
        assert.is_nil(lfs.attributes(p_jpg))
        assert.are.equal(png_bytes, readRawFile(p_png))
        assert.are.equal(p_png, Storage.findActiveScreensaverCover(opts))

        -- Save WebP cover from file -> writes WebP and removes stale .png variant.
        local webp_src = tmp_dir .. "/source_cover.img"
        local webp_bytes = "RIFF\020\000\000\000WEBPVP8 webpdata"
        writeRawFile(webp_src, webp_bytes)
        local p_webp, ext_webp = Storage.saveScreensaverCoverFromFile(webp_src, opts)
        assert.are.equal(zones.cache .. "/screensaver_cover.webp", p_webp)
        assert.are.equal("webp", ext_webp)
        assert.is_nil(lfs.attributes(p_png))
        assert.are.equal(webp_bytes, readRawFile(p_webp))
        assert.are.equal(p_webp, Storage.findActiveScreensaverCover(opts))

        -- When multiple non-empty variants coexist, findActiveScreensaverCover picks the newest mtime
        -- and ignores 0-byte empty files.
        writeRawFile(p_jpg, jpg_bytes)
        writeRawFile(p_png, "")
        assert(lfs.touch(p_webp, 1000, 1000))
        assert(lfs.touch(p_jpg, 2000, 2000))
        assert(lfs.touch(p_png, 3000, 3000))
        assert.are.equal(p_jpg, Storage.findActiveScreensaverCover(opts))

        assert(lfs.touch(p_webp, 4000, 4000))
        assert.are.equal(p_webp, Storage.findActiveScreensaverCover(opts))
    end)

    it("preserves active screensaver_cover.* inside cache/ during clearTempCache", function()
        local opts = { data_dir = tmp_dir .. "/data", ffi_util = false }
        local zones = assert(Storage.ensureZones(opts))

        local jpg_bytes = "\255\216\255\224\000\016JFIFkeep-cover"
        local ss_path = assert(Storage.saveScreensaverCover(jpg_bytes, opts))
        local stray_file = zones.cache .. "/stray_temp.dat"
        local cover_file = Storage.getCoverCachePath("series", "s9", opts)
        local epub_file = Storage.getEpubCachePath("b9", opts)
        writeRawFile(stray_file, "delete-me")
        writeRawFile(cover_file, "delete-cover")
        writeRawFile(epub_file, "delete-epub")
        assert.is_true(Storage.saveScreensaverBackup({ had_type = true, screensaver_type = "message" }, opts))

        local res = Storage.clearTempCache(opts)
        assert.is_true(res.ok)
        assert.is_nil(lfs.attributes(stray_file))
        assert.is_nil(lfs.attributes(cover_file))
        assert.is_nil(lfs.attributes(epub_file))
        -- Active screensaver cover and state/ backup MUST survive temp cache clearing.
        assert.are.equal(jpg_bytes, readRawFile(ss_path))
        assert.are.equal(ss_path, Storage.findActiveScreensaverCover(opts))
        local backup = Storage.loadScreensaverBackup(opts)
        assert.are.same({ had_type = true, screensaver_type = "message" }, backup)
    end)

    it("guards screensaver_backup.lua against consecutive overwrite unless opts.force == true", function()
        local opts = { data_dir = tmp_dir .. "/data", ffi_util = false }

        -- Removing non-existent backup is idempotent.
        local ok_rm0, err_rm0 = Storage.removeScreensaverBackup(opts)
        assert.is_true(ok_rm0)
        assert.is_nil(err_rm0)
        assert.is_nil(Storage.loadScreensaverBackup(opts))

        local first_backup = {
            had_type = true,
            screensaver_type = "random_image",
            had_cover = false,
        }
        local ok1, err1 = Storage.saveScreensaverBackup(first_backup, opts)
        assert.is_true(ok1)
        assert.is_nil(err1)
        assert.are.same(first_backup, Storage.loadScreensaverBackup(opts))

        -- Second save without force MUST NOT overwrite original host backup!
        local clobber_attempt = {
            had_type = true,
            screensaver_type = "document_cover",
            had_cover = true,
            screensaver_document_cover = "/cache/screensaver_cover.jpg",
        }
        local ok2, reason2 = Storage.saveScreensaverBackup(clobber_attempt, opts)
        assert.is_true(ok2)
        assert.are.equal("already_backed_up", reason2)
        assert.are.same(first_backup, Storage.loadScreensaverBackup(opts))

        -- Explicit opts.force == true replaces backup.
        local ok3, err3 = Storage.saveScreensaverBackup(clobber_attempt, {
            data_dir = opts.data_dir,
            ffi_util = false,
            force = true,
        })
        assert.is_true(ok3)
        assert.is_nil(err3)
        assert.are.same(clobber_attempt, Storage.loadScreensaverBackup(opts))

        -- Clean removal.
        assert.is_true(Storage.removeScreensaverBackup(opts))
        assert.is_nil(Storage.loadScreensaverBackup(opts))
        assert.is_true(Storage.removeScreensaverBackup(opts))
    end)
end)

describe("usb_auth.lua", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("usb_auth")
    end)

    after_each(function()
        removeTree(tmp_dir)
    end)

    it("collects deduplicated roots in priority order, uses Device.home_dir, and bans /mnt/base-us", function()
        local plugin_dir = tmp_dir .. "/plugin"
        local dev_home = tmp_dir .. "/dev_home"
        local settings_home = tmp_dir .. "/settings_home"
        local full_data = tmp_dir .. "/full_data"
        assert(lfs.mkdir(plugin_dir))
        assert(lfs.mkdir(dev_home))
        assert(lfs.mkdir(settings_home))
        assert(lfs.mkdir(full_data))

        local mock_device = setmetatable({ home_dir = dev_home }, {
            __index = function(tbl, key)
                if key == "getHomeDir" then
                    error("Device:getHomeDir() does not exist in KOReader")
                end
                return rawget(tbl, key)
            end,
        })

        local roots = UsbAuth.getCandidateRoots({
            plugin_dir = plugin_dir,
            device = mock_device,
            export_roots = { "/mnt/onboard", "/mnt/sd", "/mnt/us", "/mnt/base-us", "/mnt/ext1", "/mnt/ext2", dev_home },
            reader_settings = {
                readSetting = function(self_ref, key)
                    if key == "home_dir" then
                        return settings_home
                    end
                    return nil
                end,
            },
            data_storage = {
                getFullDataDir = function()
                    return full_data
                end,
            },
            is_dir = function()
                return true
            end,
        })

        assert.are.same({
            plugin_dir,
            dev_home,
            "/mnt/onboard",
            "/mnt/sd",
            "/mnt/us",
            "/mnt/ext1",
            "/mnt/ext2",
            settings_home,
            full_data,
        }, roots)

        for i = 1, #roots do
            assert.is_nil(roots[i]:match("^/mnt/base%-us"))
        end
    end)

    it("parses UTF-8 BOM, zero-width chars, comments, CRLF, insecure_tls and rejects UTF-16 BOM", function()
        local raw_ok = "\239\187\191# MangaAlpha pairing key\r\n"
            .. "\226\128\139  https://manga.example.com///  \r\n"
            .. "\r\n"
            .. "# personal api key\r\n"
            .. "  fk115_bom_test\226\128\139  \r\n"
            .. "  INSECURE_TLS = True \r\n"

        local parsed, err = UsbAuth.parseAuthContent(raw_ok)
        assert.is_nil(err)
        assert.are.same({
            server_url = "https://manga.example.com",
            api_key = "fk115_bom_test",
            insecure_tls = true,
        }, parsed)

        -- Default insecure_tls = false and insecure_tls=1 support
        local parsed2, err2 = UsbAuth.parseAuthContent("http://192.168.1.100:8080/\nfk115_demo_002\n")
        assert.is_nil(err2)
        assert.are.same({
            server_url = "http://192.168.1.100:8080",
            api_key = "fk115_demo_002",
            insecure_tls = false,
        }, parsed2)

        local parsed3, err3 = UsbAuth.parseAuthContent("http://192.168.1.100:8080\nfk115_demo_003\ninsecure_tls=1\n")
        assert.is_nil(err3)
        assert.is_true(parsed3.insecure_tls)

        -- UTF-16 LE & BE rejection
        local p_le, e_le = UsbAuth.parseAuthContent("\255\254h\0t\0t\0p\0:\0/\0/\0")
        assert.is_nil(p_le)
        assert.are.equal("utf16_unsupported", e_le)

        local p_be, e_be = UsbAuth.parseAuthContent("\254\255\0h\0t\0t\0p\0:\0/\0/")
        assert.is_nil(p_be)
        assert.are.equal("utf16_unsupported", e_be)

        -- Invalid URL / API key / missing line
        local p_url, e_url = UsbAuth.parseAuthContent("ftp://example.com\nfk115_demo_004\n")
        assert.is_nil(p_url)
        assert.are.equal("invalid_server_url", e_url)

        local p_key, e_key = UsbAuth.parseAuthContent("https://manga.example.com\nwrong_prefix\n")
        assert.is_nil(p_key)
        assert.are.equal("invalid_api_key", e_key)

        local p_short, e_short = UsbAuth.parseAuthContent("https://manga.example.com\n")
        assert.is_nil(p_short)
        assert.are.equal("missing_api_key", e_short)
    end)

    it("imports Windows .txt.txt atomically and burns plaintext only after saveAuth succeeds", function()
        local usb_root = tmp_dir .. "/usb"
        local settings_dir = tmp_dir .. "/settings"
        local data_dir = tmp_dir .. "/data"
        assert(lfs.mkdir(usb_root))

        local key_file = usb_root .. "/mangaalpha.txt.txt"
        writeRawFile(key_file, "https://manga.example.com/\r\nfk115_win_pair\r\ninsecure_tls=1\r\n")

        -- 1. If saveAuth fails, plaintext file MUST NOT be deleted!
        local fail_res = UsbAuth.scanAndImport({
            roots = { usb_root },
            storage = {
                saveAuth = function()
                    return false, "disk_full"
                end,
            },
            ffi_util = false,
        })
        assert.is_false(fail_res.imported)
        assert.is_false(fail_res.removed)
        assert.are.equal("disk_full", fail_res.error)
        assert.are.equal(key_file, fail_res.source_path)
        assert.is_not_nil(lfs.attributes(key_file))

        -- 2. When saveAuth succeeds, credentials persist and plaintext file is burned + dir fsynced.
        local synced_dirs = {}
        local ok_res = UsbAuth.scanAndImport({
            roots = { usb_root },
            data_dir = data_dir,
            settings_dir = settings_dir,
            ffi_util = {
                fsyncOpenedFile = function() end,
                fsyncDirectory = function(dir)
                    synced_dirs[#synced_dirs + 1] = dir
                end,
            },
        })
        assert.is_true(ok_res.imported)
        assert.is_true(ok_res.removed)
        assert.is_nil(ok_res.error)
        assert.are.equal(key_file, ok_res.source_path)
        assert.is_nil(lfs.attributes(key_file))

        local saved_cfg = Storage.loadConfig({ data_dir = data_dir, settings_dir = settings_dir })
        assert.are.equal("https://manga.example.com", saved_cfg.auth.server_url)
        assert.are.equal("fk115_win_pair", saved_cfg.auth.api_key)
        assert.is_true(saved_cfg.auth.insecure_tls)

        local saw_usb_fsync = false
        for i = 1, #synced_dirs do
            if synced_dirs[i] == usb_root then
                saw_usb_fsync = true
            end
        end
        assert.is_true(saw_usb_fsync)
    end)

    it("preserves unreadable UTF-16 file on disk and reports utf16_unsupported", function()
        local usb_root = tmp_dir .. "/usb_utf16"
        assert(lfs.mkdir(usb_root))
        local bad_file = usb_root .. "/mangaalpha.txt"
        writeRawFile(bad_file, "\255\254h\0t\0t\0p\0")

        local res = UsbAuth.scanAndImport({
            roots = { usb_root },
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        })
        assert.is_false(res.imported)
        assert.is_false(res.removed)
        assert.are.equal("utf16_unsupported", res.error)
        assert.are.equal(bad_file, res.source_path)
        assert.is_not_nil(lfs.attributes(bad_file))
    end)

    it("honors root priority, alternate candidate filenames, and reports read-only burn failure", function()
        local plugin_dir = tmp_dir .. "/plugin_prio"
        local home_dir = tmp_dir .. "/home_prio"
        assert(lfs.mkdir(plugin_dir))
        assert(lfs.mkdir(home_dir))

        writeRawFile(plugin_dir .. "/.mangaalpha.auth", "https://plugin.example.com\nfk115_prio_1\n")
        writeRawFile(home_dir .. "/MANGAALPHA.TXT", "https://home.example.com\nfk115_prio_2\n")

        local res = UsbAuth.scanAndImport({
            plugin_dir = plugin_dir,
            device = { home_dir = home_dir },
            export_roots = false,
            reader_settings = false,
            data_storage = false,
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
            remove_fn = function()
                return nil, "read_only_fs"
            end,
        })
        assert.is_true(res.imported)
        assert.is_false(res.removed)
        assert.are.equal("read_only_fs", res.error)
        assert.are.equal("https://plugin.example.com", res.auth.server_url)
        assert.are.equal("fk115_prio_1", res.auth.api_key)
    end)
end)

describe("launcher.lua", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("launcher")
        Launcher.resetState()
    end)

    after_each(function()
        Launcher.resetState()
        removeTree(tmp_dir)
    end)

    it("consumes fresh autolaunch flag once and discards stale or future flags immediately", function()
        local settings_dir = tmp_dir .. "/settings"
        assert(lfs.mkdir(settings_dir))
        local flag_path = Launcher.getAutolaunchFlagPath({ settings_dir = settings_dir })
        assert.are.equal(settings_dir .. "/mangaalpha.autolaunch", flag_path)

        -- 1. Fresh flag at exact boundary (120s)
        writeRawFile(flag_path, "")
        assert(lfs.touch(flag_path, 1000, 1000))
        local triggered, source = Launcher.consumeDirectLaunch({
            settings_dir = settings_dir,
            now = 1120,
            ffi_util = false,
            getenv = function()
                return nil
            end,
        })
        assert.is_true(triggered)
        assert.are.equal("flag_file", source)
        assert.is_true(Launcher.isDirectLaunch())
        assert.is_nil(lfs.attributes(flag_path))

        -- Second call without new flag does not re-trigger
        local triggered2, source2 = Launcher.consumeDirectLaunch({
            settings_dir = settings_dir,
            now = 1121,
            ffi_util = false,
            getenv = function()
                return nil
            end,
        })
        assert.is_false(triggered2)
        assert.is_nil(source2)

        -- 2. Stale flag (> 120s) is deleted immediately and ignored
        Launcher.resetState()
        writeRawFile(flag_path, "")
        assert(lfs.touch(flag_path, 1000, 1000))
        local stale_ok, stale_reason = Launcher.consumeDirectLaunch({
            settings_dir = settings_dir,
            now = 1121,
            ffi_util = false,
            getenv = function()
                return nil
            end,
        })
        assert.is_false(stale_ok)
        assert.are.equal("stale_flag", stale_reason)
        assert.is_false(Launcher.isDirectLaunch())
        assert.is_nil(lfs.attributes(flag_path))

        -- 3. Malformed future timestamp (> now) is deleted immediately and rejected
        Launcher.resetState()
        writeRawFile(flag_path, "")
        assert(lfs.touch(flag_path, 2000, 2000))
        local future_ok, future_reason = Launcher.consumeDirectLaunch({
            settings_dir = settings_dir,
            now = 1500,
            ffi_util = false,
            getenv = function()
                return nil
            end,
        })
        assert.is_false(future_ok)
        assert.are.equal("future_flag", future_reason)
        assert.is_false(Launcher.isDirectLaunch())
        assert.is_nil(lfs.attributes(flag_path))
    end)

    it("guards MANGAALPHA_AUTO_LAUNCH env trigger with one-shot latch", function()
        local settings_dir = tmp_dir .. "/settings"
        assert(lfs.mkdir(settings_dir))

        local env_fn = function(name)
            if name == "MANGAALPHA_AUTO_LAUNCH" then
                return "1"
            end
            return nil
        end

        local ok1, src1 = Launcher.consumeDirectLaunch({ settings_dir = settings_dir, getenv = env_fn })
        assert.is_true(ok1)
        assert.are.equal("env", src1)
        assert.is_true(Launcher.isDirectLaunch())
        assert.is_true(Launcher.getState().env_consumed)

        local ok2, src2 = Launcher.consumeDirectLaunch({ settings_dir = settings_dir, getenv = env_fn })
        assert.is_false(ok2)
        assert.is_nil(src2)
    end)

    it("routes direct-launch exit, switch-to-KOReader, and EPUB return-to-bookshelf state", function()
        -- Normal launch returns to FileManager
        assert.are.equal("return_fm", Launcher.resolveExitAction())

        -- Simulate direct launch
        Launcher.getState().direct_launch = true
        assert.are.equal("quit_host", Launcher.resolveExitAction())
        assert.are.equal("return_fm", Launcher.resolveExitAction({ exit_to_native = false }))
        assert.is_true(Launcher.isDirectLaunch())

        -- Explicit switch to KOReader clears direct_launch latch permanently for this session
        assert.are.equal("return_fm", Launcher.resolveExitAction({ switch_to_koreader = true }))
        assert.is_false(Launcher.isDirectLaunch())
        assert.are.equal("return_fm", Launcher.resolveExitAction())

        -- EPUB close-book return-to-bookshelf one-shot latch
        assert.is_false(Launcher.consumeReturnToBookshelf())
        Launcher.setReturnToBookshelf(true)
        assert.is_true(Launcher.consumeReturnToBookshelf())
        assert.is_false(Launcher.consumeReturnToBookshelf())
    end)

    it("installs and uninstalls Kobo NickelMenu entry with explicit /bin/sh without touching sibling files", function()
        local nm_dir = tmp_dir .. "/nm"
        assert(lfs.mkdir(nm_dir))
        local sibling = nm_dir .. "/user_config"
        writeRawFile(sibling, "menu_item :main :Custom :dbg_msg :hello\n")

        local kobo_device = {
            isKobo = function(self_ref)
                assert.is_table(self_ref)
                return true
            end,
        }
        local kindle_device = {
            isKobo = function(self_ref)
                assert.is_table(self_ref)
                return false
            end,
        }

        -- Unsupported on non-Kobo or missing nm_dir
        assert.is_false(Launcher.isNickelMenuSupported({ device = kindle_device, nm_dir = nm_dir }))
        assert.is_false(Launcher.isNickelMenuSupported({ device = kobo_device, nm_dir = tmp_dir .. "/missing_nm" }))
        local ok_bad, err_bad = Launcher.installNickelMenu({ device = kindle_device, nm_dir = nm_dir, ffi_util = false })
        assert.is_false(ok_bad)
        assert.are.equal("nickelmenu_unsupported", err_bad)

        -- Supported on Kobo with existing nm_dir
        assert.is_true(Launcher.isNickelMenuSupported({ device = kobo_device, nm_dir = nm_dir }))
        assert.is_false(Launcher.isNickelMenuInstalled({ nm_dir = nm_dir }))

        local ok_inst, err_inst = Launcher.installNickelMenu({ device = kobo_device, nm_dir = nm_dir, ffi_util = false })
        assert.is_true(ok_inst)
        assert.is_nil(err_inst)
        assert.is_true(Launcher.isNickelMenuInstalled({ nm_dir = nm_dir }))

        local written = readRawFile(nm_dir .. "/mangaalpha")
        assert.are.equal(Launcher.NICKELMENU_ENTRY, written)
        assert.is_truthy(written:find("exec /bin/sh /mnt/onboard/.adds/koreader/koreader.sh /mnt/onboard", 1, true))
        assert.are.equal("menu_item :main :Custom :dbg_msg :hello\n", readRawFile(sibling))

        -- Uninstall removes only mangaalpha and is idempotent
        local ok_un1, err_un1 = Launcher.uninstallNickelMenu({ nm_dir = nm_dir, ffi_util = false })
        assert.is_true(ok_un1)
        assert.is_nil(err_un1)
        assert.is_false(Launcher.isNickelMenuInstalled({ nm_dir = nm_dir }))
        assert.are.equal("menu_item :main :Custom :dbg_msg :hello\n", readRawFile(sibling))

        local ok_un2, err_un2 = Launcher.uninstallNickelMenu({ nm_dir = nm_dir, ffi_util = false })
        assert.is_true(ok_un2)
        assert.is_nil(err_un2)
    end)

    it("builds safe shortcut file provider spec with enabled_func returning false", function()
        local spec = Launcher.buildShortcutProviderSpec("mangaalpha")
        assert.are.equal("MangaAlpha", spec.provider_name)
        assert.are.equal("mangaalpha", spec.provider)
        assert.are.equal(30, spec.order)
        assert.is_true(spec.disable_file)
        assert.is_false(spec.disable_type)
        assert.is_function(spec.enabled_func)
        assert.is_false(spec.enabled_func())
    end)
end)
