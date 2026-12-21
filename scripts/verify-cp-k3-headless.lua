-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- CP-K3 headless KOReader full-stack & 24MP (JPEG + WebP) 50-page continuous turn
-- memory-stability verifier across all 5 virtual e-ink screen profiles.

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

local plugin_root = assert(os.getenv("MANGAALPHA_PLUGIN_ROOT"), "MANGAALPHA_PLUGIN_ROOT required")
package.path = plugin_root .. "/?.lua;" .. plugin_root .. "/?/init.lua;" .. package.path

local Storage = require("storage")
local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local DiagLogger = require("diag_logger")
local EinkShell = require("ui/eink_shell")
local ImagePipeline = require("reader/image_pipeline")
local NativeEpubBridge = require("reader/native_epub_bridge")

local function readFileBytes(path)
    local fh = assert(io.open(path, "rb"), "missing fixture: " .. tostring(path))
    local data = assert(fh:read("*a"))
    fh:close()
    return data
end

local function readVmRssKb()
    local fh = io.open("/proc/self/status", "rb")
    if not fh then
        return 0
    end
    local text = fh:read("*a") or ""
    fh:close()
    return tonumber(text:match("VmRSS:%s*(%d+)%s*kB")) or 0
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

local fixtures_dir = assert(os.getenv("MANGAALPHA_CP_K3_FIXTURES_DIR"), "MANGAALPHA_CP_K3_FIXTURES_DIR required")
local jpg_24mp = readFileBytes(fixtures_dir .. "/page_24mp.jpg")
local webp_24mp = readFileBytes(fixtures_dir .. "/page_24mp.webp")
local jpg_dark_24mp = readFileBytes(fixtures_dir .. "/page_24mp_dark.jpg")
local jpg_light_24mp = readFileBytes(fixtures_dir .. "/page_24mp_light.jpg")

local tmp_dir = makeTempDir("ma_cp_k3")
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
        api_key = "fk115_cp_k3_01",
        insecure_tls = false,
    }, storage_opts))

    -- Verify fixtures truly are 24MP (4000x6000) via magic-byte header probing.
    local jw, jh, jfmt = ImagePipeline.probeDimensions(jpg_24mp)
    local ww, wh, wfmt = ImagePipeline.probeDimensions(webp_24mp)
    assert(jfmt == "jpeg" and jw == 4000 and jh == 6000,
        string.format("expected 4000x6000 JPEG fixture, got %s %sx%s", tostring(jfmt), tostring(jw), tostring(jh)))
    assert(wfmt == "webp" and ww == 4000 and wh == 6000,
        string.format("expected 4000x6000 WebP fixture, got %s %sx%s", tostring(wfmt), tostring(ww), tostring(wh)))

    -- Build 50-page comic manifest (vol 1 + vol 2) alternating 24MP JPEG, WebP, dark/light contrast pages.
    local pages_50 = {}
    for i = 1, 50 do
        pages_50[i] = {
            number = i,
            width = 4000,
            height = 6000,
            mediaType = (i % 2 == 0) and "image/webp" or "image/jpeg",
        }
    end
    local pages_vol2 = {
        { number = 1, width = 4000, height = 6000, mediaType = "image/jpeg" },
        { number = 2, width = 4000, height = 6000, mediaType = "image/webp" },
    }
    local pages_json_vol1 = ApiClient._builtinJson.encode(pages_50)
    local pages_json_vol2 = ApiClient._builtinJson.encode(pages_vol2)

    local page_fetches = 0
    local raw_fetches = 0
    local pool = HttpWorker.Pool.new({
        transport = function(req, callbacks)
            if req.url:find("/api/v1/books/vol-1/pages", 1, true) and not req.url:find("/raw", 1, true) then
                callbacks.on_done({ ok = true, status = 200, headers = {}, body = pages_json_vol1 })
                return
            end
            if req.url:find("/api/v1/books/vol-2/pages", 1, true) and not req.url:find("/raw", 1, true) then
                callbacks.on_done({ ok = true, status = 200, headers = {}, body = pages_json_vol2 })
                return
            end
            if req.url:find("/raw", 1, true) then
                raw_fetches = raw_fetches + 1
                callbacks.on_done({
                    ok = true,
                    status = 200,
                    headers = { ["Content-Type"] = "image/jpeg" },
                    body = jpg_24mp,
                })
                return
            end
            local page_str = req.url:match("/opds/v1%.2/books/[^/]+/pages/(%d+)")
            if page_str then
                page_fetches = page_fetches + 1
                local p = tonumber(page_str) or 1
                local body_bytes
                local ct
                if p % 4 == 1 then
                    body_bytes = jpg_dark_24mp
                    ct = "image/jpeg"
                elseif p % 4 == 2 then
                    body_bytes = webp_24mp
                    ct = "image/webp"
                elseif p % 4 == 3 then
                    body_bytes = jpg_light_24mp
                    ct = "image/jpeg"
                else
                    body_bytes = jpg_24mp
                    ct = "image/jpeg"
                end
                callbacks.on_done({
                    ok = true,
                    status = 200,
                    headers = { ["Content-Type"] = ct },
                    body = body_bytes,
                })
                return
            end
            if req.method == "PATCH" and req.url:find("/read-progress", 1, true) then
                callbacks.on_done({ ok = true, status = 204, headers = {}, body = "" })
                return
            end
            if req.url:find("/api/v1/client-settings/user", 1, true) then
                -- Simulate legacy v4.8.0 server returning 400 INVALID_CLIENT_SETTING to verify silent degradation.
                callbacks.on_done({
                    ok = false,
                    status = 400,
                    headers = {},
                    body = '{"code":"INVALID_CLIENT_SETTING"}',
                })
                return
            end
            callbacks.on_done({ ok = true, status = 200, headers = {}, body = "{}" })
        end,
    })

    local api_client = ApiClient.new({
        server_url = "https://manga.example.com",
        api_key = "fk115_cp_k3_01",
        device_id = "cp-k3-headless-dev",
        storage = Storage,
        storage_opts = storage_opts,
        pool = pool,
    })
    local diag = DiagLogger.new({ device_id = "cp-k3-headless-dev", api_client = api_client })

    local full_refresh_count = 0
    local dirty_calls = 0
    local closed_widgets = 0
    local noop_ui_mgr = {
        show = function() end,
        close = function() closed_widgets = closed_widgets + 1 end,
        setDirty = function(_self, _widget, mode)
            dirty_calls = dirty_calls + 1
            if mode == "full" then
                full_refresh_count = full_refresh_count + 1
            end
        end,
        scheduleIn = function() end,
        unschedule = function() end,
        broadcastEvent = function() end,
    }

    local shell = EinkShell:new{
        api_client = api_client,
        storage = Storage,
        storage_opts = storage_opts,
        diag = diag,
        device_id = "cp-k3-headless-dev",
        network_mgr = { isConnected = function() return true end, runWhenConnected = function(_s, cb) return cb() end },
        screen = Screen,
        device = Device,
        ui_manager = noop_ui_mgr,
    }

    -- 1. Verify EPUB vs Comic routing boundary via NativeEpubBridge.isTextOrDrmEpub.
    local comic_vol1 = {
        id = "vol-1",
        seriesId = "series-stress-1",
        name = "第 1 卷 (24MP 压测)",
        number = 1,
        media = { mediaProfile = "DIVINA", pagesCount = 50 },
    }
    local comic_vol2 = {
        id = "vol-2",
        seriesId = "series-stress-1",
        name = "第 2 卷 (零闪切卷)",
        number = 2,
        media = { mediaProfile = "DIVINA", pagesCount = 2 },
    }
    local epub_book = {
        id = "epub-1",
        seriesId = "series-novel-1",
        name = "轻小说第 1 卷",
        media = { mediaProfile = "EPUB", pagesCount = 0 },
    }
    assert(NativeEpubBridge.isTextOrDrmEpub(comic_vol1) == false, "DIVINA comic MUST NOT route to NativeEpubBridge")
    assert(NativeEpubBridge.isTextOrDrmEpub(epub_book) == true, "EPUB book MUST route to NativeEpubBridge")

    -- 2. Open comic via real EinkShell:openBook -> real StreamReader + all 7 Wave K-3 submodules.
    local reader = shell:openBook(comic_vol1, {
        series = { id = "series-stress-1", name = "24MP 压力测试系列" },
        books = { comic_vol1, comic_vol2 },
        index = 1,
    })
    assert(reader ~= nil and type(reader.nextSlot) == "function", "EinkShell:openBook must return live MangaReader")
    assert(#reader.slots >= 25, "MangaReader must build render slots from 50-page manifest")

    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local screen_bb = Blitbuffer.new(sw, sh, Screen.bb:getType())
    local ok_run, err_run = pcall(function()
        reader:paintTo(screen_bb, 0, 0)

        -- Measure baseline RSS after page 1 warmup.
        collectgarbage("collect")
        local rss_start_kb = readVmRssKb()
        local rss_peak_kb = rss_start_kb
        local turns_done = 1

        -- 3. Continuous 50-page turn stress test (alternating 24MP JPEG & 24MP WebP)!
        while reader.current_slot_index < #reader.slots do
            -- Midway at turn 20: enable 256B LUT clean_contrast (12/88/46) to verify render_profile_gen
            -- cache invalidation, old Blitbuffer freeing, and color-eink luminance-ratio LUT!
            if turns_done == 20 and reader.reader_settings then
                assert(reader.reader_settings:applyLevelsPreset("series", "series-stress-1", "clean_contrast"))
                reader.reader_settings:flushSyncNow()
                reader:onSettingsChanged()
                assert(api_client.cloud_settings_supported == false,
                    "legacy server 400 must silently suspend cloud settings sync")
            end

            reader:nextSlot()
            reader:paintTo(screen_bb, 0, 0)
            turns_done = turns_done + 1

            if turns_done % 10 == 0 then
                collectgarbage("collect")
                local cur_rss = readVmRssKb()
                if cur_rss > rss_peak_kb then
                    rss_peak_kb = cur_rss
                end
            end
        end

        collectgarbage("collect")
        local rss_end_kb = readVmRssKb()
        if rss_end_kb > rss_peak_kb then
            rss_peak_kb = rss_end_kb
        end

        -- Verify Smart Ghosting Governor triggered at least 1 real full refresh over 50 high-contrast turns.
        assert(full_refresh_count >= 1,
            "24x32 Smart Ghosting Governor must trigger >= 1 full refresh across 50 pages")

        -- Verify memory did NOT leak unboundedly across 50 x 24MP pages (50 x 72MB uncompressed = 3.6 GB!).
        -- Growth from start to end must remain well below 96 MiB even on 1GB profiles.
        local rss_delta_mb = (rss_end_kb - rss_start_kb) / 1024
        assert(rss_delta_mb < 96,
            string.format("suspected memory leak across 50x24MP turns: start=%dKB end=%dKB delta=%.1fMB",
                rss_start_kb, rss_end_kb, rss_delta_mb))

        -- 4. Test zero-copy QuadrantZoom + /raw 24MP HD region crop + ReaderChrome 3-Tab drawer paintTo.
        assert(reader:enterQuadrantZoom(), "enterQuadrantZoom must succeed on active page")
        reader:paintTo(screen_bb, 0, 0)
        assert(reader:upgradeZoomToRaw(), "upgradeZoomToRaw must succeed on 24MP JPEG")
        assert(raw_fetches >= 1, "upgradeZoomToRaw must request /raw endpoint")
        reader:paintTo(screen_bb, 0, 0)
        reader:exitQuadrantZoom()

        if reader.chrome then
            reader.chrome:showBars()
            reader:paintTo(screen_bb, 0, 0)
            local sheet = reader.chrome:openSettingsDrawer(0)
            assert(sheet ~= nil, "3-Tab settings drawer must open")
            sheet:paintTo(screen_bb, 0, 0)
            reader.chrome:selectSettingsTab(2)
            reader.chrome:hideBars()
        end

        -- 5. Test zero-flash in-place switchVolume (MUST NOT call UIManager:close!).
        local closed_before_switch = closed_widgets
        reader:switchVolume(comic_vol2, 2)
        assert(closed_widgets == closed_before_switch,
            "in-place switchVolume MUST NOT close MangaReader widget (zero-flash invariant)")
        assert(reader:getBookId() == "vol-2", "switchVolume must hot-swap active book_id to vol-2")
        reader:paintTo(screen_bb, 0, 0)

        -- 6. Clean close: frees all Blitbuffers and persists progress to atomic outbox.
        reader:onCloseWidget()
        shell:onCloseWidget()
        api_client:close()

        local outbox = Storage.loadProgressOutbox(storage_opts)
        assert(type(outbox) == "table", "progress outbox must remain valid Lua table")

        print(string.format(
            "CP-K3 HEADLESS OK: %dx%d@%dDPI color=%s turns=%d fetches=%d "
                .. "full_refreshes=%d rss_start=%dMB rss_peak=%dMB rss_end=%dMB delta=%.1fMB",
            sw, sh, Screen:getDPI(), tostring(Device:hasColorScreen()),
            turns_done, page_fetches, full_refresh_count,
            math.floor(rss_start_kb / 1024), math.floor(rss_peak_kb / 1024),
            math.floor(rss_end_kb / 1024), rss_delta_mb
        ))
    end)

    screen_bb:free()
    assert(ok_run, err_run)
end, debug.traceback)

HttpWorker.closeAll()
removeRecursive(tmp_dir)

if not ok_all then
    io.stderr:write("CP-K3 HEADLESS FAILED:\n" .. tostring(err_all) .. "\n")
    os.exit(1)
end
