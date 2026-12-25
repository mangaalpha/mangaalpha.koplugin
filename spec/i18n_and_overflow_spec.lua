--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Automated verification gate for:
1. Pure-plugin i18n kernel (`ui/i18n.lua` + `ui/i18n_en.lua`): genuine function `I18n.t`,
   4-level read-only `auto` probe, zero host `G_reader_settings` mutation, device_prefs
   isolation, and 0ms instant switching across `SettingsView` & `EinkShell`.
2. D3 `SettingsView` Display page alignment (D-1..D-9 + autonym language & sleep cover)
   and 4D `server_offload` sub-options persistence.
3. Static 100% English dictionary coverage across production Lua files and runtime
   zero-CJK-residue checks in `"en"` mode across all UI views.
4. Dual-viewport (`600x800` & `1404x1872`) @ `text_scale = 1.30` English zero-truncation
   and zero-overflow geometric gate for `SettingsView`, `EinkShell`, and `MonoBottomSheet`.
5. R5 regressions: dark-mode `wrapFullScreen` / `wrapFullScreenThemed` polarity and
   unified `OffloadClient.sanitizeDeviceId` across all 5 `_resolveDeviceId` sites.
--]]--

local lfs = require("lfs")
local I18n = require("ui/i18n")
local Theme = require("ui/theme")
local Widgets = require("ui/widgets")
local ModalSheet = require("ui/modal_sheet")
local Storage = require("storage")
local Launcher = require("launcher")
local HttpWorker = require("http_worker")
local OffloadClient = require("reader/offload_client")
local ReaderSettings = require("reader/reader_settings")
local DiagLogger = require("diag_logger")
local DetailHelpers = require("ui/detail_helpers")
local ShellFallbacks = require("ui/shell_fallbacks")
local EinkShell = require("ui/eink_shell")
local DetailView = require("ui/detail_view")
local SettingsView = require("ui/settings_view")
local SetupLoginView = require("ui/setup_login_view")

local tmp_counter = 0

local function makeTempDir(prefix)
    tmp_counter = tmp_counter + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "i18n_gate") .. "_" .. tostring(tmp_counter)
    assert(lfs.mkdir(dir), "mkdir failed: " .. dir)
    assert(lfs.mkdir(dir .. "/data"))
    assert(lfs.mkdir(dir .. "/settings"))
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

local function makeMockScreen(w, h, dpi, night_mode)
    return {
        w = w,
        h = h,
        dpi = dpi,
        night_mode = night_mode == true,
        getWidth = function(s) return s.w end,
        getHeight = function(s) return s.h end,
        getDPI = function(s) return s.dpi end,
    }
end

local function makeMockUIManager()
    local ui = {
        shown = {},
        closed = {},
        dirty_calls = {},
        scheduled = {},
    }
    function ui:show(w) self.shown[#self.shown + 1] = w end
    function ui:close(w) self.closed[#self.closed + 1] = w end
    function ui:setDirty(target, mode, region)
        self.dirty_calls[#self.dirty_calls + 1] = { target = target, mode = mode, region = region }
    end
    function ui:scheduleIn(delay, fn)
        self.scheduled[fn] = delay
    end
    function ui:unschedule(fn)
        self.scheduled[fn] = nil
    end
    function ui:nextTick(fn)
        if type(fn) == "function" then fn() end
    end
    return ui
end

local function makeTrackedBB(w, h)
    local bb = {
        w = w or 600,
        h = h or 800,
        rects = {},
        texts = {},
    }
    function bb:getWidth() return self.w end
    function bb:getHeight() return self.h end
    function bb:paintRect(x, y, rw, rh, color)
        self.rects[#self.rects + 1] = { x = x, y = y, w = rw, h = rh, color = color }
    end
    function bb:paintText(x, y, rw, rh, text, pt, opts)
        self.texts[#self.texts + 1] = {
            x = x, y = y, w = rw, h = rh, text = tostring(text or ""), pt = pt, opts = opts or {},
        }
    end
    function bb:blitFrom() end
    return bb
end

local function containsCjk(str)
    if type(str) ~= "string" or str == "" then
        return false
    end
    -- UTF-8 CJK Unified Ideographs (U+4E00..U+9FFF): 3-byte sequences E4..E9 80..BF 80..BF
    -- Plus CJK punctuation U+3000..U+303F (E3 80 80..BF) and full-width forms (EF BC 80..BF)
    if str:find("[\228-\233][\128-\191][\128-\191]") then
        return true
    end
    if str:find("\239\188[\128-\191]") then
        return true
    end
    return false
end

local function stripAllowedEnglishExceptions(str, extra_allowed)
    local s = tostring(str or "")
    -- Autonym & fixed bilingual title are explicitly allowed in English mode.
    s = s:gsub("语言 / Language", "Language")
    s = s:gsub("简体中文", "zh_CN")
    if type(extra_allowed) == "table" then
        for i = 1, #extra_allowed do
            local lit = extra_allowed[i]
            if type(lit) == "string" and lit ~= "" then
                local pos = 1
                while true do
                    local a, b = s:find(lit, pos, true)
                    if not a then break end
                    s = s:sub(1, a - 1) .. s:sub(b + 1)
                    pos = a
                end
            end
        end
    end
    return s
end

local function assertNoChineseResidue(texts, context_label, extra_allowed)
    for i = 1, #texts do
        local raw = tostring(texts[i] or "")
        local cleaned = stripAllowedEnglishExceptions(raw, extra_allowed)
        assert.is_false(
            containsCjk(cleaned),
            string.format("[%s] unexpected CJK residue in English UI text: %q", context_label, raw)
        )
    end
end

local function assertButtonTextFits(btn, label_ctx)
    assert.is_table(btn, label_ctx .. " button missing")
    assert.is_table(btn.dimen, label_ctx .. " button dimen missing")
    local text = tostring(btn.text or "")
    local font_size = btn.font_size or 16
    local pt = Theme.scaleFont(font_size, btn.text_scale or 1.0)
    local tw = Theme.measureText(text, pt, btn.bold == true)
    local bw = btn.border or 1
    local horiz_pad = (bw > 0) and (2 * (bw + 2)) or 0
    local avail = btn.dimen.w - horiz_pad
    assert.is_true(
        tw <= avail,
        string.format(
            "[%s] text %q width %dpx exceeds inner width %dpx (btn.w=%d, pt=%d)",
            label_ctx, text, tw, avail, btn.dimen.w, pt
        )
    )
end

local function assertRowNoOverlap(btns, label_ctx, container_right)
    for i = 1, #btns do
        assertButtonTextFits(btns[i], label_ctx .. "[" .. i .. "]")
        if i > 1 then
            local prev = btns[i - 1].dimen
            local cur = btns[i].dimen
            assert.is_true(
                (prev.x + prev.w) <= cur.x,
                string.format(
                    "[%s] adjacent overlap: btn[%d] right=%d > btn[%d] left=%d",
                    label_ctx, i - 1, prev.x + prev.w, i, cur.x
                )
            )
        end
        if container_right then
            local d = btns[i].dimen
            assert.is_true(
                (d.x + d.w) <= container_right,
                string.format(
                    "[%s] btn[%d] right=%d exceeds container right=%d",
                    label_ctx, i, d.x + d.w, container_right
                )
            )
        end
    end
end

local function makeCapableApi(overrides)
    local api = {
        server_url = "https://manga.example.com:8443",
        api_key = "fk115_test_i18n_key", -- privacy-scan: allow-test-fixture
        server_capabilities = {
            koreader_settings = true,
            eink_offload_v1 = {
                enabled = true,
                version = 1,
                pipeline_rev = 2,
                presets = { "crisp_bw", "balanced", "fast", "custom" },
                dithers = { "none", "floyd16", "atkinson16", "bayer16" },
                resamplers = { "mitchell", "lanczos3", "spline36", "catmullrom", "area", "bilinear" },
            },
        },
        listLibraries = function(_s, cb) cb(true, { { id = "lib-1", name = "MainLib" } }) end,
        listBookshelfSeries = function(_s, _p, cb)
            cb(true, {
                content = {
                    { id = "s1", title = "DemoManga", booksCount = 12, booksReadCount = 3 },
                },
                totalPages = 3,
                totalElements = 24,
            })
        end,
        listContinueReading = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listCollections = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listReadLists = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        listHistory = function(_s, _p, cb) cb(true, { content = {}, totalPages = 1, totalElements = 0 }) end,
        buildThumbnailUrl = function(_s, k, id) return "https://manga.example.com/thumb/" .. k .. "/" .. id end,
    }
    if type(overrides) == "table" then
        for k, v in pairs(overrides) do api[k] = v end
    end
    return api
end

-- ============================================================================
-- 1. Pure Plugin i18n Kernel, 4-Level Read-Only Probe & Zero Host Pollution
-- ============================================================================

describe("ui/i18n.lua pure plugin multi-language kernel", function()
    local tmp_dir
    local storage_opts
    local saved_reader_settings
    local saved_gettext

    before_each(function()
        tmp_dir = makeTempDir("i18n_core")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        saved_reader_settings = _G.G_reader_settings
        saved_gettext = package.loaded["gettext"]
        _G.G_reader_settings = nil
        I18n.setLanguageMode("auto")
        Theme.setThemeMode("follow_host")
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_test_key_0001", -- privacy-scan: allow-test-fixture
            insecure_tls = false,
            username = "alice",
            isAdmin = true,
        }, storage_opts))
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        Theme.setThemeMode("follow_host")
        _G.G_reader_settings = saved_reader_settings
        package.loaded["gettext"] = saved_gettext
        HttpWorker.closeAll()
        Launcher.resetState()
        removeTree(tmp_dir)
    end)

    it("exports genuine function I18n.t, shares dual-path singleton, and obeys 4-level read-only auto probe", function()
        -- KOReader upstream gettext is a callable TABLE, not a function; I18n.t MUST be a true function.
        local fake_ko_gettext = setmetatable({ current_lang = "en_US" }, {
            __call = function(_t, s) return s end,
        })
        package.loaded["gettext"] = fake_ko_gettext
        assert.are.equal("table", type(package.loaded["gettext"]))
        assert.are.equal("function", type(I18n.t))
        assert.are.equal("function", type(Theme.tr))
        assert.are.equal("function", type(ShellFallbacks.H.resolveGettext()))
        assert.are.equal(require("ui.i18n"), require("ui/i18n"))

        -- Read-only G_reader_settings spy that fails loudly if any write is attempted.
        local writes = 0
        local function makeReadOnlySettings(lang_val)
            return {
                readSetting = function(_s, k)
                    if k == "language" then return lang_val end
                    return nil
                end,
                saveSetting = function()
                    writes = writes + 1
                    error("plugin MUST NEVER mutate host G_reader_settings")
                end,
                delSetting = function()
                    writes = writes + 1
                    error("plugin MUST NEVER delete host G_reader_settings")
                end,
            }
        end

        -- Level 1: G_reader_settings["language"] wins over gettext.current_lang and KO_PLUGIN_LANG.
        assert.are.equal("zh_CN", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings("zh_CN"),
            gettext_mod = { current_lang = "en" },
            env_lang = "en",
        }))
        assert.are.equal("zh_CN", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings("zh_TW"),
            gettext_mod = { current_lang = "en" },
        }))
        assert.are.equal("en", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings("en_US"),
            gettext_mod = { current_lang = "zh_CN" },
            env_lang = "zh_CN",
        }))
        assert.are.equal("en", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings("ja"),
        }))
        assert.are.equal("en", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings("C"),
            gettext_mod = { current_lang = "zh_CN" },
        }))

        -- Level 2: gettext.current_lang when G_reader_settings lacks language; skips headless "C".
        assert.are.equal("en", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings(nil),
            gettext_mod = { current_lang = "de_DE" },
            env_lang = "zh_CN",
        }))
        assert.are.equal("zh_CN", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings(nil),
            gettext_mod = { current_lang = "zh_CN" },
            env_lang = "en",
        }))
        -- Headless gettext.current_lang == "C" MUST fall through to Level 3 KO_PLUGIN_LANG -> Level 4 zh_CN.
        assert.are.equal("en", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings(nil),
            gettext_mod = { current_lang = "C" },
            env_lang = "en",
        }))
        assert.are.equal("zh_CN", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = makeReadOnlySettings(nil),
            gettext_mod = { current_lang = "C" },
            env_lang = false,
        }))

        -- Level 3 & Level 4: env_lang -> offline fallback "zh_CN".
        assert.are.equal("en", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = false,
            gettext_mod = false,
            env_lang = "en_GB",
        }))
        assert.are.equal("zh_CN", I18n.getEffectiveLanguage({
            mode = "auto",
            reader_settings = false,
            gettext_mod = false,
            env_lang = false,
        }))

        -- Explicit modes override auto probe.
        I18n.setLanguageMode("en")
        assert.are.equal("en", I18n.getEffectiveLanguage())
        assert.are.equal("Home", I18n.t("首页"))
        assert.are.equal("Page 2 / 9", I18n.f("第 %d / %d 页", 2, 9))

        I18n.setLanguageMode("zh_CN")
        assert.are.equal("zh_CN", I18n.getEffectiveLanguage())
        assert.are.equal("首页", I18n.t("首页"))
        assert.are.equal("第 2 / 9 页", I18n.f("第 %d / %d 页", 2, 9))
        assert.are.equal(0, writes)
    end)

    it("persists language strictly in device_prefs (never cfg.global or G_reader_settings) and switches 0ms live in EinkShell", function()
        local host_writes = 0
        _G.G_reader_settings = {
            readSetting = function(_s, k)
                if k == "language" then return "zh_CN" end
                return nil
            end,
            saveSetting = function()
                host_writes = host_writes + 1
                error("must not write G_reader_settings")
            end,
        }

        local cfg0 = Storage.loadConfig(storage_opts)
        cfg0.global.reading_mode = "default_rtl"
        assert(Storage.saveConfig(cfg0, storage_opts))

        local ui = makeMockUIManager()
        local scr = makeMockScreen(1404, 1872, 300)
        local shell = EinkShell:new{
            device_id = "kobo-lang-live",
            storage_opts = storage_opts,
            api_client = makeCapableApi(),
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui,
            network_mgr = { isConnected = function() return true end },
            screen = scr,
            device = { hasColorScreen = function() return false end, hasKeys = function() return true end },
            initial_tab = "settings",
        }

        assert.are.equal("首页", shell._tab_buttons[1].text)
        assert.are.equal("设置", shell._tab_buttons[6].text)
        local sv = shell._embedded_settings
        assert.is_table(sv)
        sv:setPage("display")
        assert.is_table(sv._language_chips)
        assert.are.equal(3, #sv._language_chips)
        assert.are.equal("跟随系统", sv._language_chips[1].text)
        assert.are.equal("简体中文", sv._language_chips[2].text)
        assert.are.equal("English", sv._language_chips[3].text)

        -- Tap English chip -> 0ms instant live switch across SettingsView & EinkShell + full dirty!
        local dirty_before = #ui.dirty_calls
        sv._language_chips[3].callback()

        assert.are.equal("en", I18n.getLanguageMode())
        assert.are.equal("Home", shell._tab_buttons[1].text)
        assert.are.equal("Library", shell._tab_buttons[2].text)
        assert.are.equal("Saved", shell._tab_buttons[3].text)
        assert.are.equal("Lists", shell._tab_buttons[4].text)
        assert.are.equal("History", shell._tab_buttons[5].text)
        assert.are.equal("Settings", shell._tab_buttons[6].text)
        assert.are.equal("Search", sv._search_action_button.text)
        assert.are.equal("Exit MangaAlpha", sv._exit_app_button.text)
        assert.are.equal("Account", sv._tab_buttons[1].text)
        assert.are.equal("Display", sv._tab_buttons[2].text)
        assert.are.equal("Plugin", sv._tab_buttons[3].text)
        assert.are.equal("Auto", sv._language_chips[1].text)
        assert.are.equal("简体中文", sv._language_chips[2].text)
        assert.are.equal("English", sv._language_chips[3].text)
        assert.is_true(#ui.dirty_calls > dirty_before)
        assert.are.equal("full", ui.dirty_calls[#ui.dirty_calls].mode)

        -- Persisted strictly in cfg.devices[id].device_prefs.language; cfg.global & G_reader_settings untouched!
        local saved = Storage.loadConfig(storage_opts)
        assert.are.equal("en", saved.devices["kobo-lang-live"].device_prefs.language)
        assert.is_nil(saved.global.language)
        assert.are.same({ reading_mode = "default_rtl" }, saved.global)
        assert.are.equal(0, host_writes)

        -- Invalid mode rejected cleanly.
        local ok_bad, err_bad = sv:setLanguage("klingon")
        assert.is_false(ok_bad)
        assert.are.equal("invalid_language_mode", err_bad)

        -- Switch back to zh_CN instantaneously.
        sv._language_chips[2].callback()
        assert.are.equal("zh_CN", I18n.getLanguageMode())
        assert.are.equal("首页", shell._tab_buttons[1].text)
        assert.are.equal("搜索漫画", sv._search_action_button.text)

        shell:onCloseWidget()
    end)
end)

-- ============================================================================
-- 2. SettingsView D3 Display Page Order & 4D Offload Sub-Options
-- ============================================================================

describe("SettingsView D3 Display alignment & 4D offload controls", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("settings_d3")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        I18n.setLanguageMode("zh_CN")
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_d3_test_key", -- privacy-scan: allow-test-fixture
        }, storage_opts))
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        HttpWorker.closeAll()
        removeTree(tmp_dir)
    end)

    it("renders Display blocks in exact D-1..D-9 + tail order and persists 4D offload sub-options cleanly", function()
        local ui = makeMockUIManager()
        local bw_dev = { hasColorScreen = function() return false end }
        local api = makeCapableApi()
        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = api,
            device_id = "kobo-d3-bw",
            device = bw_dev,
            ui_manager = ui,
        })

        local sv = SettingsView:new{
            device_id = "kobo-d3-bw",
            storage_opts = storage_opts,
            api_client = api,
            reader_settings = rs,
            device = bw_dev,
            ui_manager = ui,
            theme = Theme,
            modal_sheet = ModalSheet,
            screen = makeMockScreen(1404, 1872, 300),
        }
        sv:setPage("display")

        local ids = {}
        for i = 1, #sv._all_page_blocks do
            ids[i] = sv._all_page_blocks[i].id
        end
        assert.are.same({
            "display_theme_mode",
            "display_offload_status",
            "display_offload_mode",
            "display_offload_anti_moire",
            "display_offload_dither",
            "display_offload_sharpen",
            "display_grid_density",
            "display_text_scale",
            "display_refresh_interval",
            "display_full_refresh",
            "display_clear_cache",
            "display_language",
            "display_lockscreen_cover",
        }, ids)

        assert.are.equal(4, #sv._offload_anti_moire_chips)
        assert.are.equal(4, #sv._offload_dither_chips)
        assert.are.equal(4, #sv._offload_sharpen_chips)

        -- Mutate all 3 fine dimensions and verify disk persistence survives ReaderSettings sync.
        assert.is_true((sv:setOffloadAntiMoire("pure")))
        assert.is_true((sv:setOffloadDither("atkinson16")))
        assert.is_true((sv:setOffloadSharpen("strong")))

        local saved = Storage.loadConfig(storage_opts)
        local off = saved.devices["kobo-d3-bw"].device_prefs.server_offload
        assert.are.equal("auto", off.mode)
        assert.are.equal("pure", off.anti_moire)
        assert.are.equal("atkinson16", off.dither)
        assert.are.equal("strong", off.sharpen)
        assert.is_nil(saved.global.server_offload)

        -- Invalid sub-option values rejected.
        assert.is_false((sv:setOffloadAntiMoire("invalid")))
        assert.is_false((sv:setOffloadDither("invalid")))
        assert.is_false((sv:setOffloadSharpen("invalid")))

        -- Switching offload to "off" hides D-3/D-4/D-5 chips.
        assert.is_true((sv:setServerOffload("off")))
        assert.is_nil(sv._offload_anti_moire_chips)
        assert.is_nil(sv._offload_dither_chips)
        assert.is_nil(sv._offload_sharpen_chips)

        rs:close()
        sv:onCloseWidget()

        -- Color screen without grayscale hides D-4 dither and shows anti_rainbow toggle.
        local color_sv = SettingsView:new{
            device_id = "kobo-d3-color",
            storage_opts = storage_opts,
            api_client = api,
            device = { hasColorScreen = function() return true end },
            ui_manager = ui,
            theme = Theme,
            modal_sheet = ModalSheet,
            screen = makeMockScreen(1264, 1680, 300),
        }
        color_sv:setPage("display")
        assert.is_table(color_sv._offload_anti_moire_chips)
        assert.is_nil(color_sv._offload_dither_chips)
        assert.is_table(color_sv._offload_sharpen_chips)
        assert.is_table(color_sv._offload_anti_rainbow_toggle)
        color_sv:onCloseWidget()
    end)
end)

-- ============================================================================
-- 3. 100% Static Dictionary Coverage & Runtime 0-CJK-Residue in English Mode
-- ============================================================================

describe("i18n dictionary coverage & English zero-Chinese-residue gate", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("i18n_cov")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_cov_key_01", -- privacy-scan: allow-test-fixture
            username = "reader_en",
            isAdmin = true,
        }, storage_opts))
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        HttpWorker.closeAll()
        Launcher.resetState()
        removeTree(tmp_dir)
    end)

    it("maps 100% of _()/tr()/I18n.t()/I18n.f()/Theme.tr() string literals across production Lua in ui/i18n_en.lua", function()
        local en_dict = I18n.getEnDict()
        assert.is_table(en_dict)

        local prod_files = {}
        local skip = {
            ["."] = true, [".."] = true, [".git"] = true, ["spec"] = true,
            ["scripts"] = true, ["docs"] = true, ["dist"] = true,
        }
        local function walk(dir)
            for entry in lfs.dir(dir) do
                if not skip[entry] then
                    local p = (dir == ".") and entry or (dir .. "/" .. entry)
                    local attr = lfs.attributes(p)
                    if attr and attr.mode == "directory" then
                        walk(p)
                    elseif attr and attr.mode == "file" and entry:match("%.lua$") then
                        prod_files[#prod_files + 1] = p
                    end
                end
            end
        end
        walk(".")
        table.sort(prod_files)

        local patterns = {
            '[^A-Za-z0-9_]_%(%s*"([^"\\]*)"',
            "[^A-Za-z0-9_]_%(%s*'([^'\\]*)'",
            '[^A-Za-z0-9_]tr%(%s*"([^"\\]*)"',
            "[^A-Za-z0-9_]tr%(%s*'([^'\\]*)'",
            'I18n%.t%(%s*"([^"\\]*)"',
            'I18n%.f%(%s*"([^"\\]*)"',
            'Theme%.tr%(%s*"([^"\\]*)"',
        }

        local scanned = 0
        local missing = {}
        for i = 1, #prod_files do
            local path = prod_files[i]
            if path ~= "ui/i18n_en.lua" then
                local fh = assert(io.open(path, "rb"))
                local src = fh:read("*a")
                fh:close()
                local cleaned = src:gsub("%-%-%[%[.-%]%]", ""):gsub("%-%-[^\n]*", "")
                for pi = 1, #patterns do
                    for lit in cleaned:gmatch(patterns[pi]) do
                        if lit ~= "" then
                            scanned = scanned + 1
                            local val = en_dict[lit]
                            if type(val) ~= "string" or val == "" then
                                missing[#missing + 1] = path .. ": " .. lit
                            end
                        end
                    end
                end
            end
        end

        assert.is_true(scanned >= 300, "expected >= 300 scanned i18n literals, got " .. tostring(scanned))
        assert.are.same({}, missing)
    end)

    it("renders EinkShell, DetailView, SetupLoginView, SettingsView (3 tabs), and ModalSheet with 0 CJK residue in English", function()
        I18n.setLanguageMode("en")
        local ui = makeMockUIManager()
        local scr = makeMockScreen(1404, 1872, 300)
        local api = makeCapableApi()
        local nm_dir = tmp_dir .. "/nm"
        assert(lfs.mkdir(nm_dir))

        -- 1. SettingsView across all 3 pages (including NickelMenu + proxy dialog)
        local sv = SettingsView:new{
            device_id = "en-audit-dev",
            storage_opts = storage_opts,
            api_client = api,
            theme = Theme,
            modal_sheet = ModalSheet,
            ui_manager = ui,
            screen = scr,
            device = { hasColorScreen = function() return false end, isKobo = function() return true end },
            launcher_opts = { is_kobo = true, nm_dir = nm_dir },
        }
        for _, pg in ipairs(SettingsView.PAGES) do
            sv:setPage(pg)
            assertNoChineseResidue(sv.rendered_texts, "SettingsView:" .. pg)
            local bb = makeTrackedBB(scr.w, scr.h)
            sv[1] = nil
            sv:paintTo(bb, 0, 0)
            local painted = {}
            for i = 1, #bb.texts do painted[i] = bb.texts[i].text end
            assertNoChineseResidue(painted, "SettingsView:paint:" .. pg)
        end
        local proxy_dlg = sv:openProxyConfigDialog({ auto_show = false })
        local dlg_texts = { proxy_dlg.title }
        local p_choices = proxy_dlg:getCurrentPageChoices()
        for i = 1, #p_choices do dlg_texts[#dlg_texts + 1] = p_choices[i].text end
        assertNoChineseResidue(dlg_texts, "SettingsView:proxy_dialog")
        sv:onCloseWidget()

        -- 2. EinkShell across all 5 catalog tabs + 6-Tab bottom bar
        local shell = EinkShell:new{
            device_id = "en-shell-dev",
            storage_opts = storage_opts,
            api_client = api,
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui,
            network_mgr = { isConnected = function() return true end },
            screen = scr,
            device = { hasColorScreen = function() return false end, hasKeys = function() return true end },
        }
        local shelf_tabs = { "home", "library", "collections", "readlists", "history" }
        for _, tid in ipairs(shelf_tabs) do
            shell:switchTab(tid)
            local bb = makeTrackedBB(scr.w, scr.h)
            shell[1] = nil
            shell:paintTo(bb, 0, 0)
            local painted = {}
            for i = 1, #bb.texts do painted[i] = bb.texts[i].text end
            assertNoChineseResidue(painted, "EinkShell:" .. tid, { "DemoManga", "MainLib" })
        end
        shell:onCloseWidget()

        -- 3. DetailView
        local versions = {}
        for i = 1, 7 do versions[i] = { seriesId = "ver-" .. i, libraryName = "Lib" .. i } end
        local dv = DetailView:new{
            series_id = "ver-1",
            series = {
                id = "ver-1",
                booksCount = 10,
                booksReadCount = 4,
                metadata = { title = "SampleSeries", summary = "English synopsis text." },
            },
            versions = versions,
            storage_opts = storage_opts,
            theme = Theme,
            widgets = Widgets,
            modal_sheet = ModalSheet,
            ui_manager = ui,
            screen = scr,
        }
        local dv_bb = makeTrackedBB(scr.w, scr.h)
        dv[1] = nil
        dv:paintTo(dv_bb, 0, 0)
        local dv_texts = { dv.stats_text, dv._back_button.text, dv._continue_button.text, dv._version_modal_button.text }
        for i = 1, #dv_bb.texts do dv_texts[#dv_texts + 1] = dv_bb.texts[i].text end
        assertNoChineseResidue(dv_texts, "DetailView", { "SampleSeries" })
        dv:onCloseWidget()

        -- 4. SetupLoginView (password + apikey modes)
        for _, amode in ipairs({ "password", "apikey" }) do
            local setup = SetupLoginView:new{
                auth_mode = amode,
                storage_opts = storage_opts,
                theme = Theme,
                modal_sheet = ModalSheet,
                ui_manager = ui,
                screen = scr,
                direct_launch = true,
            }
            local s_bb = makeTrackedBB(scr.w, scr.h)
            setup[1] = nil
            setup:paintTo(s_bb, 0, 0)
            local s_texts = { setup.status_message, setup:getProxyButtonText() }
            for i = 1, #s_bb.texts do s_texts[#s_texts + 1] = s_bb.texts[i].text end
            assertNoChineseResidue(s_texts, "SetupLoginView:" .. amode)
            setup:onCloseWidget()
        end
    end)
end)

-- ============================================================================
-- 4. Dual-Viewport (600x800 & 1404x1872) @ 1.30x Zero-Truncation / Zero-Overflow
-- ============================================================================

describe("English @ 1.30x dual-viewport zero-truncation and zero-overflow gate", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("geo_gate")
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        I18n.setLanguageMode("en")
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_geo_key_01", -- privacy-scan: allow-test-fixture
            username = "tester",
            isAdmin = true,
        }, storage_opts))
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        HttpWorker.closeAll()
        removeTree(tmp_dir)
    end)

    local VIEWPORTS = {
        { name = "kindle-entry-6", w = 600, h = 800, dpi = 167 },
        { name = "kobo-aura-one-78", w = 1404, h = 1872, dpi = 300 },
    }

    it("verifies SettingsView (3 tabs, standalone + embedded) and EinkShell 6-Tab zero-overflow at 1.30x", function()
        local nm_dir = tmp_dir .. "/nm"
        assert(lfs.mkdir(nm_dir))
        local api = makeCapableApi()

        for _, vp in ipairs(VIEWPORTS) do
            local scr = makeMockScreen(vp.w, vp.h, vp.dpi)
            local ui = makeMockUIManager()

            -- A. Standalone SettingsView across all 3 tabs and every sub-page
            local sv = SettingsView:new{
                device_id = "geo-" .. vp.name,
                storage_opts = storage_opts,
                api_client = api,
                theme = Theme,
                modal_sheet = ModalSheet,
                ui_manager = ui,
                screen = scr,
                device = { hasColorScreen = function() return false end, isKobo = function() return true end },
                launcher_opts = { is_kobo = true, nm_dir = nm_dir },
                text_scale = 1.30,
            }
            for _, pg in ipairs(SettingsView.PAGES) do
                sv:setPage(pg)
                assert.is_false(sv.has_scrollbar)
                for sp = 1, #sv._sub_pages do
                    sv._sub_page = sp
                    sv:rebuild()
                    local bb = makeTrackedBB(vp.w, vp.h)
                    sv[1] = nil
                    sv:paintTo(bb, 0, 0)

                    -- Verify 3-Tab header fits cleanly
                    assertRowNoOverlap(sv._tab_buttons, vp.name .. ":SettingsTabs:" .. pg, vp.w)

                    -- Verify every ChipGroup's chips fit inside chip width with zero overlap
                    local footer_top = sv._rendered_footer_top_y
                    for bi = 1, #sv._visible_blocks do
                        local blk = sv._visible_blocks[bi]
                        assert.is_table(blk.dimen)
                        assert.is_true(
                            (blk.dimen.y + blk.dimen.h) <= footer_top,
                            string.format(
                                "[%s:%s:p%d] block %s bottom=%d > footer_top=%d",
                                vp.name, pg, sp, tostring(blk.id), blk.dimen.y + blk.dimen.h, footer_top
                            )
                        )
                        if type(blk.widget) == "table" and blk.widget._kind == "ChipGroup" then
                            assertRowNoOverlap(
                                blk.widget.chips,
                                vp.name .. ":" .. pg .. ":" .. tostring(blk.id),
                                blk.dimen.x + blk.dimen.w
                            )
                        end
                    end
                    if sv._sub_pager_dimen then
                        assert.is_true(
                            (sv._sub_pager_dimen.y + sv._sub_pager_dimen.h) <= footer_top,
                            string.format(
                                "[%s:%s:p%d] sub-pager bottom=%d > footer_top=%d",
                                vp.name, pg, sp, sv._sub_pager_dimen.y + sv._sub_pager_dimen.h, footer_top
                            )
                        )
                    end
                end
            end
            sv:onCloseWidget()

            -- B. EinkShell 6-Tab bottom bar + embedded SettingsView top actions at 1.30x
            local cfg = Storage.loadConfig(storage_opts)
            local node = Storage.ensureDeviceNode(cfg, "geo-shell-" .. vp.name)
            node.device_prefs.text_scale = 1.30
            node.device_prefs.language = "en"
            assert(Storage.saveConfig(cfg, storage_opts))

            local shell = EinkShell:new{
                device_id = "geo-shell-" .. vp.name,
                storage_opts = storage_opts,
                api_client = api,
                theme = Theme,
                widgets = Widgets,
                modal_sheet = ModalSheet,
                ui_manager = ui,
                network_mgr = { isConnected = function() return true end },
                screen = scr,
                device = { hasColorScreen = function() return false end, hasKeys = function() return true end },
                initial_tab = "settings",
            }
            local s_bb = makeTrackedBB(vp.w, vp.h)
            shell[1] = nil
            shell:paintTo(s_bb, 0, 0)
            assert.are.equal(6, #shell._tab_buttons)
            assertRowNoOverlap(shell._tab_buttons, vp.name .. ":EinkShell:6Tabs", vp.w)
            local esv = shell._embedded_settings
            assert.is_table(esv)
            esv[1] = nil
            esv:paintTo(s_bb, 0, 56)
            assertRowNoOverlap(esv._action_buttons, vp.name .. ":EmbeddedSettings:TopActions", vp.w)
            assertRowNoOverlap(esv._tab_buttons, vp.name .. ":EmbeddedSettings:3Tabs", vp.w)
            shell:onCloseWidget()
        end
    end)

    it("verifies MonoBottomSheet 3-Tab reader drawer pagination, fixed height, and button fit at 1.30x", function()
        local function makeRowWidget(buttons, width, ts, weights)
            local row = Theme.BaseWidget:extend{
                buttons = buttons,
                width = width,
                weights = weights,
                gap = 6,
                text_scale = ts,
            }:new{}
            local h = math.max(36, math.floor(40 * ts + 0.5))
            for i = 1, #buttons do h = math.max(h, buttons[i]:getSize().h) end
            row._h = h
            function row:getSize() return Theme.newGeom(0, 0, self.width, self._h) end
            function row:getFocusRow() return self.buttons end
            function row:paintTo(bb, x, y)
                self.dimen = Theme.newGeom(x, y, self.width, self._h)
                local n = #self.buttons
                local avail = self.width - (n - 1) * self.gap
                local tw = 0
                for i = 1, n do tw = tw + ((self.weights and self.weights[i]) or 1) end
                local cx = x
                for i = 1, n do
                    local btn = self.buttons[i]
                    local w_i = (self.weights and self.weights[i]) or 1
                    local bw = (i == n) and (x + self.width - cx) or math.floor(avail * w_i / tw)
                    btn.width = bw
                    btn.height = self._h
                    btn:_recomputeSize()
                    btn:paintTo(bb, cx, y)
                    cx = cx + bw + self.gap
                end
            end
            return row
        end

        for _, vp in ipairs(VIEWPORTS) do
            local scr = makeMockScreen(vp.w, vp.h, vp.dpi)
            local ts = 1.30
            local pad_x = math.floor(14 * ts + 0.5)
            local inner_w = vp.w - 2 * pad_x

            local tab_btns = {
                Theme.MonoButton:new{ text = I18n.t("阅读模式"), selected = true, font_size = 14, text_scale = ts },
                Theme.MonoButton:new{ text = I18n.t("常规"), font_size = 14, text_scale = ts },
                Theme.MonoButton:new{ text = I18n.t("色彩滤镜"), font_size = 14, text_scale = ts },
            }
            local scope_btns = {
                Theme.MonoButton:new{ text = I18n.t("当前系列"), selected = true, font_size = 13, text_scale = ts },
                Theme.MonoButton:new{ text = I18n.t("全局默认"), font_size = 13, text_scale = ts },
                Theme.MonoButton:new{ text = I18n.t("重置本系列覆盖"), font_size = 13, text_scale = ts },
            }
            local tab_row = makeRowWidget(tab_btns, inner_w, ts)
            local scope_row = makeRowWidget(scope_btns, inner_w, ts, { 1, 1, 1.3 })

            local blocks = {}
            local titles = {
                "自动裁切白边", "宽幅双页自动拆分", "反转拆分顺序", "旋转宽幅双页适配屏幕",
                "反向旋转 180°", "双页首页单放", "显示底部页码", "始终显示切卷过渡页",
                "显示点击区引导", "反转实体翻页键", "净底强对比（色阶）", "反色模式",
            }
            for i = 1, #titles do
                blocks[i] = Theme.MonoToggleRow:new{
                    title = I18n.t(titles[i]),
                    value = (i % 2 == 1),
                    width = inner_w,
                    text_scale = ts,
                    screen = scr,
                }
            end

            local sheet = ModalSheet.MonoBottomSheet:new{
                title = I18n.t("阅读设置"),
                pinned_blocks = { tab_row, scope_row },
                blocks = blocks,
                width = vp.w,
                fixed_height = true,
                text_scale = ts,
                screen = scr,
            }

            local locked_h = nil
            local total_pages = sheet:getPageCount()
            assert.is_true(total_pages >= 1)
            for p = 1, total_pages do
                sheet:setPage(p)
                local bb = makeTrackedBB(vp.w, vp.h)
                sheet:paintTo(bb, 0, 0)

                if locked_h == nil then
                    locked_h = sheet.sheet_dimen.h
                else
                    assert.are.equal(locked_h, sheet.sheet_dimen.h, "fixed_height drawer height must never jump")
                end

                local footer_top_y = sheet.sheet_dimen.y + sheet.sheet_dimen.h - sheet._footer_h
                local page_blocks = sheet:getCurrentPageBlocks()
                assert.is_true(#page_blocks > 0)
                local last_blk = page_blocks[#page_blocks]
                assert.is_true(
                    (last_blk.dimen.y + last_blk.dimen.h) <= footer_top_y,
                    string.format(
                        "[%s:sheet:p%d] last block bottom=%d > footer_top_y=%d",
                        vp.name, p, last_blk.dimen.y + last_blk.dimen.h, footer_top_y
                    )
                )

                assertRowNoOverlap(tab_btns, vp.name .. ":DrawerTabs:p" .. p, sheet.sheet_dimen.x + vp.w - pad_x)
                assertRowNoOverlap(scope_btns, vp.name .. ":DrawerScope:p" .. p, sheet.sheet_dimen.x + vp.w - pad_x)
                assertRowNoOverlap(
                    { sheet.prev_button, sheet.page_label_button, sheet.next_button, sheet.close_button },
                    vp.name .. ":DrawerFooter:p" .. p,
                    sheet.sheet_dimen.x + vp.w - pad_x
                )

                -- Assert 0 CJK residue across all painted drawer texts
                local painted = {}
                for i = 1, #bb.texts do painted[i] = bb.texts[i].text end
                assertNoChineseResidue(painted, vp.name .. ":MonoBottomSheet:p" .. p)
            end
            sheet:free()
        end
    end)
end)

-- ============================================================================
-- 5. R5 Regressions: Dark-Mode Fullscreen Surfaces & 5 _resolveDeviceId Sites
-- ============================================================================

describe("R5 regressions: fullscreen dark polarity & unified device ID sanitization", function()
    local saved_fc
    local saved_reader_settings
    local saved_device_id

    before_each(function()
        saved_fc = package.loaded["ui/widget/container/framecontainer"]
        saved_reader_settings = _G.G_reader_settings
        saved_device_id = _G.DEVICE_ID
        _G.G_reader_settings = nil
        _G.DEVICE_ID = nil
        Theme.setThemeMode("follow_host")
    end)

    after_each(function()
        package.loaded["ui/widget/container/framecontainer"] = saved_fc
        _G.G_reader_settings = saved_reader_settings
        _G.DEVICE_ID = saved_device_id
        Theme.setThemeMode("follow_host")
    end)

    it("uses Theme.getSurface() in wrapFullScreenThemed and H.wrapFullScreen under dark mode", function()
        local fake_fc = {
            new = function(_cls, spec)
                spec._is_fake_fc = true
                return spec
            end,
        }

        -- Dark UI (host_night = false) -> Theme.getSurface() == Theme.BLACK
        Theme.setThemeMode("dark")
        assert.are.equal(Theme.BLACK, Theme.getSurface())

        -- Headless RootFrame path
        package.loaded["ui/widget/container/framecontainer"] = nil
        local r1 = DetailHelpers.Util.wrapFullScreenThemed({ _child = 1 }, 600, 800)
        local r2 = ShellFallbacks.H.wrapFullScreen({ _child = 2 }, 600, 800)
        assert.are.equal(Theme.BLACK, r1.background)
        assert.are.equal(Theme.BLACK, r2.background)

        -- Live FrameContainer path
        package.loaded["ui/widget/container/framecontainer"] = fake_fc
        local f1 = DetailHelpers.Util.wrapFullScreenThemed({ _child = 1 }, 600, 800)
        local f2 = ShellFallbacks.H.wrapFullScreen({ _child = 2 }, 600, 800)
        assert.is_true(f1._is_fake_fc)
        assert.is_true(f2._is_fake_fc)
        assert.are.equal(Theme.BLACK, f1.background)
        assert.are.equal(Theme.BLACK, f2.background)

        -- Light UI -> Theme.getSurface() == Theme.WHITE
        Theme.setThemeMode("light")
        local f3 = DetailHelpers.Util.wrapFullScreenThemed({ _child = 1 }, 600, 800)
        local f4 = ShellFallbacks.H.wrapFullScreen({ _child = 2 }, 600, 800)
        assert.are.equal(Theme.WHITE, f3.background)
        assert.are.equal(Theme.WHITE, f4.background)
    end)

    it("sanitizes dirty device IDs via OffloadClient.sanitizeDeviceId across all 5 _resolveDeviceId sites", function()
        local dirty = "../Kobo Clara 2E/..secret!!"
        local expected = OffloadClient.sanitizeDeviceId(dirty, "default-device")
        assert.is_truthy(expected:match("^[A-Za-z0-9%.%_%-]+$"))
        assert.is_nil(expected:find("..", 1, true))
        assert.is_true(#expected <= OffloadClient.DEVICE_ID_MAX_LEN)

        local overlong = string.rep("A", 100) .. "../tail"
        local expected_long = OffloadClient.sanitizeDeviceId(overlong, "default-device")
        assert.is_true(#expected_long <= OffloadClient.DEVICE_ID_MAX_LEN)
        assert.is_nil(expected_long:find("..", 1, true))

        -- 1. DiagLogger:_resolveDeviceId
        local diag = DiagLogger.new({ device_id = dirty })
        assert.are.equal(expected, diag:_resolveDeviceId())
        assert.are.equal(expected_long, diag:_resolveDeviceId({ device_id = overlong }))
        assert.are.equal("unknown-device", DiagLogger.new():_resolveDeviceId())

        -- 2. EinkShell:_resolveDeviceId
        assert.are.equal(expected, EinkShell._resolveDeviceId({ device_id = dirty }))
        assert.are.equal(expected_long, EinkShell._resolveDeviceId({ device_id = overlong }))

        -- 3. SettingsView:_resolveDeviceId
        assert.are.equal(expected, SettingsView._resolveDeviceId({ device_id = dirty }))
        assert.are.equal(expected_long, SettingsView._resolveDeviceId({ device_id = overlong }))

        -- 4. SetupLoginView:_resolveDeviceId
        assert.are.equal(expected, SetupLoginView._resolveDeviceId({ device_id = dirty }))
        assert.are.equal(expected_long, SetupLoginView._resolveDeviceId({ device_id = overlong }))

        -- 5. main.lua MangaAlpha:_resolveDeviceId (preload KOReader stubs cleanly)
        local stubs = {
            "dispatcher", "document/documentregistry", "ui/widget/infomessage",
            "ui/network/manager", "ui/uimanager", "ui/widget/container/widgetcontainer",
        }
        local saved_mods = {}
        local saved_main = package.loaded["main"]
        for i = 1, #stubs do
            saved_mods[stubs[i]] = package.loaded[stubs[i]]
            if stubs[i] == "ui/widget/container/widgetcontainer" then
                package.loaded[stubs[i]] = {
                    extend = function(_s, t)
                        t = t or {}
                        t.__index = t
                        return t
                    end,
                }
            else
                package.loaded[stubs[i]] = {}
            end
        end
        package.loaded["main"] = nil
        local ok_main, MangaAlpha = pcall(require, "main")
        for i = 1, #stubs do package.loaded[stubs[i]] = saved_mods[stubs[i]] end
        package.loaded["main"] = saved_main
        assert.is_true(ok_main)

        assert.are.equal(expected, MangaAlpha._resolveDeviceId({ device_id = dirty }))
        assert.are.equal(expected_long, MangaAlpha._resolveDeviceId({ device_id = overlong }))
        assert.is_nil(MangaAlpha._resolveDeviceId({}))
    end)
end)
