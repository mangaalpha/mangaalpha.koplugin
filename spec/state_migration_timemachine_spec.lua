-- State migration time-machine contract tests against sanitized v0_1_0 state fixtures.
-- Ensures zero loss of credentials, 3-layer reader/device/series settings, dedup_bgm,
-- browse state, progress outbox maxima/completion flags, screensaver backup restore,
-- offline index compatibility, forward-compatibility for unknown future keys, and
-- strict read-only immutability of committed fixture files.

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = assert((ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs), "lfs required for state migration tests")

local Storage = require("storage")

local FIXTURE_DIR = "spec/fixtures/state_migrations/v0_1_0"
local FIXTURE_FILES = {
    "mangaalpha.lua",
    "progress_outbox.lua",
    "screensaver_backup.lua",
    "offline_index.lua",
}

local function readRawFile(path)
    local fh = assert(io.open(path, "rb"))
    local content = fh:read("*a")
    fh:close()
    return content
end

local function writeRawFile(path, content)
    local fh = assert(io.open(path, "wb"))
    assert(fh:write(content))
    fh:close()
end

local function mkdirP(dir)
    local clean = dir:gsub("/+$", "")
    local attr = lfs.attributes(clean)
    if attr and attr.mode == "directory" then
        return
    end
    local parent = clean:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and parent ~= clean then
        mkdirP(parent)
    end
    assert(lfs.mkdir(clean))
end

local function removeRecursive(path)
    local attr = lfs.attributes(path)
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

local tmp_seq = 0
local function makeTempDir()
    tmp_seq = tmp_seq + 1
    local base = "/tmp/mangaalpha_timemachine_" .. tostring(os.time()) .. "_" .. tostring(tmp_seq)
    removeRecursive(base)
    mkdirP(base)
    return base
end

local function copyFixturesToSandbox(sandbox_dir)
    local data_dir = sandbox_dir .. "/data"
    local settings_dir = sandbox_dir .. "/settings"
    local opts = {
        data_dir = data_dir,
        settings_dir = settings_dir,
        ffi_util = false,
    }
    assert(Storage.ensureZones(opts))
    mkdirP(settings_dir)

    writeRawFile(Storage.getSettingsPath(opts), readRawFile(FIXTURE_DIR .. "/mangaalpha.lua"))
    writeRawFile(Storage.getProgressOutboxPath(opts), readRawFile(FIXTURE_DIR .. "/progress_outbox.lua"))
    writeRawFile(Storage.getScreensaverBackupPath(opts), readRawFile(FIXTURE_DIR .. "/screensaver_backup.lua"))
    writeRawFile(Storage.getOfflineIndexPath(opts), readRawFile(FIXTURE_DIR .. "/offline_index.lua"))
    return opts
end

local function loadMainWithMocks()
    local saved = {}
    local mock_modules = {
        ["dispatcher"] = { registerAction = function() end },
        ["document/documentregistry"] = { addProvider = function() end },
        ["ui/widget/infomessage"] = { new = function(_self, o) return o end },
        ["ui/network/manager"] = { isConnected = function() return false end },
        ["ui/uimanager"] = { nextTick = function() end, show = function() end },
        ["ui/widget/container/widgetcontainer"] = {
            extend = function(_self, tbl)
                local cls = tbl or {}
                cls.__index = cls
                function cls:new(o)
                    return setmetatable(o or {}, cls)
                end
                return cls
            end,
        },
        ["gettext"] = function(s) return s end,
    }
    for name, mod in pairs(mock_modules) do
        saved[name] = package.loaded[name]
        package.loaded[name] = mod
    end
    local prev_main = package.loaded["main"]
    package.loaded["main"] = nil
    local ok, mod = pcall(require, "main")
    package.loaded["main"] = prev_main
    for name in pairs(mock_modules) do
        package.loaded[name] = saved[name]
    end
    assert(ok, tostring(mod))
    return mod
end

describe("State migration time-machine (v0_1_0 baseline fixtures)", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir()
    end)

    after_each(function()
        removeRecursive(tmp_dir)
    end)

    it("loads v0_1_0 config, outbox, screensaver backup & offline index with zero data loss", function()
        local opts = copyFixturesToSandbox(tmp_dir)

        -- 1. Config: credentials, 3-layer global/series/device prefs, dedup_bgm, browse state
        local cfg, cfg_err = Storage.loadConfig(opts)
        assert.is_nil(cfg_err)
        assert.are.equal("http://127.0.0.1:25600", cfg.auth.server_url)
        assert.are.equal("fk115_testfixture0100000000000000", cfg.auth.api_key) -- privacy-scan: allow-test-fixture
        assert.is_false(cfg.auth.insecure_tls)
        assert.is_true(cfg.dedup_bgm)
        assert.are.same({
            active_tab = "library",
            home_mode = "continue",
            selected_library_id = "lib-fixture-01",
            sort_key = "recent",
        }, cfg.last_browse_state)
        assert.are.equal("default_rtl", cfg.global.reading_mode)
        assert.are.equal(12, cfg.global.level_black)
        assert.are.equal(88, cfg.global.level_white)
        assert.are.equal(46, cfg.global.level_center)
        assert.is_true(cfg.global.level_enabled)
        assert.are.equal("ltr", cfg.series["01HZY00000010"].reading_mode)
        assert.is_true(cfg.series["01HZY00000010"].split_wide_pages)
        assert.is_false(cfg.series["01HZY00000010"].auto_crop)
        local dev = cfg.devices["dev-fixture-01"]
        assert.is_table(dev)
        assert.is_true(dev.device_prefs.lockscreen_manga_cover)
        assert.is_true(dev.device_prefs.keep_wifi_alive)
        assert.is_true(dev.device_prefs.merge_bangumi)
        assert.are.equal("every_1", dev.device_prefs.refresh_policy)
        assert.are.equal(512, dev.hardware_profile.ram_mb)

        -- Round-trip saveConfig + reload keeps 100% of fields intact
        local ok_save, err_save = Storage.saveConfig(cfg, opts)
        assert.is_true(ok_save)
        assert.is_nil(err_save)
        local reloaded, reload_err = Storage.loadConfig(opts)
        assert.is_nil(reload_err)
        assert.are.same(cfg, reloaded)

        -- 2. Progress outbox: preserves max_page monotonic guard and completed=true flag
        local outbox, ob_err = Storage.loadProgressOutbox(opts)
        assert.is_nil(ob_err)
        assert.are.equal(42, outbox["01HZY00000001"].page)
        assert.are.equal(42, outbox["01HZY00000001"].max_page)
        assert.is_false(outbox["01HZY00000001"].completed)
        assert.are.equal(188, outbox["01HZY00000002"].page)
        assert.is_true(outbox["01HZY00000002"].completed)

        -- Enqueueing a regressed page without force must NEVER regress page or strip max_page/completed
        local ok_e1, err_e1, merged1 = Storage.enqueueProgress({
            book_id = "01HZY00000001",
            page = 17,
            completed = false,
            client_ts = 1735000300,
        }, opts)
        assert.is_true(ok_e1)
        assert.is_nil(err_e1)
        assert.are.equal(42, merged1.page)
        assert.are.equal(42, merged1.max_page)

        local ok_e2, err_e2, merged2 = Storage.enqueueProgress({
            book_id = "01HZY00000002",
            page = 12,
            completed = false,
            client_ts = 1735000400,
        }, opts)
        assert.is_true(ok_e2)
        assert.is_nil(err_e2)
        assert.are.equal(188, merged2.page)
        assert.is_true(merged2.completed)

        -- 3. Screensaver backup: loads cleanly & restores host settings without polluting lastfile
        local backup, bk_err = Storage.loadScreensaverBackup(opts)
        assert.is_nil(bk_err)
        assert.is_true(backup.active)
        assert.are.equal("random_image", backup.saved_screensaver_type)
        assert.are.equal("random_image", backup.screensaver_type)
        assert.are.equal("/mnt/onboard/.adds/koreader/cache/sample_cover.jpg", backup.saved_screensaver_image)
        assert.are.equal("/mnt/onboard/.adds/koreader/mangaalpha/cache/screensaver_cover.jpg", backup.cover_path)

        local host_settings = {
            lastfile = "/mnt/onboard/books/host_book.epub",
            screensaver_type = "document_cover",
            screensaver_document_cover = backup.cover_path,
        }
        local reader_settings_mock = {
            readSetting = function(_self, k) return host_settings[k] end,
            has = function(_self, k) return host_settings[k] ~= nil end,
            saveSetting = function(_self, k, v) host_settings[k] = v end,
            delSetting = function(_self, k) host_settings[k] = nil end,
        }
        local MangaAlpha = loadMainWithMocks()
        local plugin = MangaAlpha:new({
            storage = Storage,
            storage_opts = opts,
            reader_settings = reader_settings_mock,
        })
        assert.is_true(plugin:restoreLockscreenCover())
        assert.are.equal("random_image", host_settings.screensaver_type)
        assert.are.equal("/mnt/onboard/.adds/koreader/cache/sample_cover.jpg", host_settings.screensaver_document_cover)
        assert.are.equal("/mnt/onboard/books/host_book.epub", host_settings.lastfile)
        assert.is_nil(Storage.loadScreensaverBackup(opts))

        -- 4. Offline index loads schema_version=1 and empty books table
        local offline_idx, oi_err = Storage.loadOfflineIndex(opts)
        assert.is_nil(oi_err)
        assert.are.equal(1, offline_idx.schema_version)
        assert.are.same({}, offline_idx.books)
    end)

    it("preserves unknown future fields verbatim across saveConfig and loadConfig round-trips", function()
        local opts = copyFixturesToSandbox(tmp_dir)
        local cfg = assert(Storage.loadConfig(opts))

        -- Inject unknown future keys across auth, global, devices, series, and top-level
        cfg.auth.proxy_mode = "auto"
        cfg.auth.proxy_url = "socks5://127.0.0.1:1080"
        cfg.auth.proxy_bypass = { "127.0.0.1", "localhost" }
        cfg.global.theme_mode = "night"
        cfg.global.future_layout_tuning = { gutter_px = 14, snap = true }
        cfg.devices["dev-fixture-01"].server_offload = {
            dither = true,
            target_format = "png",
            quality = 92,
        }
        cfg.devices["dev-fixture-01"].future_hw_caps = { has_wacom = false }
        cfg.series["01HZY00000010"].future_panel_hint = "4koma"
        cfg.future_top_section = {
            schema_epoch = 2,
            nested = { enabled = true, tags = { "alpha", "beta" } },
        }

        local ok_save, err_save = Storage.saveConfig(cfg, opts)
        assert.is_true(ok_save)
        assert.is_nil(err_save)

        local reloaded, err_load = Storage.loadConfig(opts)
        assert.is_nil(err_load)
        assert.are.same(cfg, reloaded)
        assert.are.equal("auto", reloaded.auth.proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", reloaded.auth.proxy_url)
        assert.are.same({ "127.0.0.1", "localhost" }, reloaded.auth.proxy_bypass)
        assert.are.equal("night", reloaded.global.theme_mode)
        assert.are.same({ gutter_px = 14, snap = true }, reloaded.global.future_layout_tuning)
        assert.is_true(reloaded.devices["dev-fixture-01"].server_offload.dither)
        assert.are.equal("png", reloaded.devices["dev-fixture-01"].server_offload.target_format)
        assert.are.equal("4koma", reloaded.series["01HZY00000010"].future_panel_hint)
        assert.are.same({
            schema_epoch = 2,
            nested = { enabled = true, tags = { "alpha", "beta" } },
        }, reloaded.future_top_section)

        -- saveAuth must also keep unknown future fields across auth and top-level
        assert.is_true(Storage.saveAuth({ insecure_tls = true }, opts))
        local after_auth = assert(Storage.loadConfig(opts))
        assert.is_true(after_auth.auth.insecure_tls)
        assert.are.equal("auto", after_auth.auth.proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", after_auth.auth.proxy_url)
        assert.are.equal("night", after_auth.global.theme_mode)
        assert.are.equal(2, after_auth.future_top_section.schema_epoch)
    end)

    it("leaves committed fixture files byte-for-byte unmodified on read-only inspection", function()
        local before = {}
        for i = 1, #FIXTURE_FILES do
            local name = FIXTURE_FILES[i]
            before[name] = readRawFile(FIXTURE_DIR .. "/" .. name)
        end

        -- Directly inspect committed fixtures via Storage.readLuaTable (strictly read-only)
        local raw_cfg, err1 = Storage.readLuaTable(FIXTURE_DIR .. "/mangaalpha.lua")
        assert.is_nil(err1)
        assert.is_table(raw_cfg)
        local raw_ob, err2 = Storage.readLuaTable(FIXTURE_DIR .. "/progress_outbox.lua")
        assert.is_nil(err2)
        assert.is_table(raw_ob)
        local raw_ss, err3 = Storage.readLuaTable(FIXTURE_DIR .. "/screensaver_backup.lua")
        assert.is_nil(err3)
        assert.is_table(raw_ss)
        local raw_oi, err4 = Storage.readLuaTable(FIXTURE_DIR .. "/offline_index.lua")
        assert.is_nil(err4)
        assert.is_table(raw_oi)

        -- Also run a full read/write cycle in sandbox and verify source fixtures remain untouched
        local opts = copyFixturesToSandbox(tmp_dir)
        local cfg = assert(Storage.loadConfig(opts))
        cfg.global.reading_mode = "ltr"
        assert.is_true(Storage.saveConfig(cfg, opts))

        for i = 1, #FIXTURE_FILES do
            local name = FIXTURE_FILES[i]
            assert.are.equal(before[name], readRawFile(FIXTURE_DIR .. "/" .. name))
        end
    end)
end)
