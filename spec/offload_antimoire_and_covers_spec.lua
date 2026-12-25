--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Offline unit & integration tests for:
1. Scale-adaptive anti-moiré & 16-level server dither 3A/4B protocol
   (`pipeline_rev = 1` legacy antiblur fallback vs `pipeline_rev = 2` four-axis params
   and deterministic cache-key isolation).
2. Hardware dither unique-responsibility mutual exclusion between `StreamReader`
   (`applied_ops.dithered` x `device:canHWDither()`) and `EinkSwipeGovernor`.
3. Reader 3-Tab drawer D3 alignment (`双页首页单放`, `全刷消残影频率`, Tab 3 live 4D
   offload controls & badge) and runtime dynamic `ui.i18n` translation without reload.
4. Residual regressions R1 (cover upload skips offload cache & sets `disable_offload`),
   R2 (`invert_colors` & offload screensaver cover thumbnail fallback),
   R3 (cold 0x0 wide page auto-rotate refetch & dual rebuild cache invalidation),
   R4 (`MangaReader` relative remote rotations + modal passthrough guard),
   and R5 (`NativeEpubBridge:_resolveDeviceId` via `OffloadClient.sanitizeDeviceId`).
--]]--

local ok_lfs, lfs = pcall(require, "lfs")
if not ok_lfs then
    lfs = nil
end

local ApiClient = require("api_client")
local Storage = require("storage")
local Theme = require("ui.theme")
local ModalSheet = require("ui.modal_sheet")
local OffloadClient = require("reader.offload_client")
local PageSource = require("reader.page_source")
local ImagePipeline = require("reader.image_pipeline")
local QuadrantZoom = require("reader.quadrant_zoom")
local EinkSwipeGovernor = require("reader.eink_swipe_governor")
local ReaderSettings = require("reader.reader_settings")
local ReaderChrome = require("reader.reader_chrome")
local ReaderProgressAndCovers = require("reader.reader_progress_and_covers")
local StreamReader = require("reader.stream_reader")
local NativeEpubBridge = require("reader.native_epub_bridge")
local RemoteControl = require("remote_control")

local function makeTempDir()
    local base = os.tmpname()
    os.remove(base)
    if lfs then
        assert(lfs.mkdir(base))
    else
        os.execute("mkdir -p '" .. base .. "'")
    end
    return base
end

local function removeDirRecursive(path)
    if not path or path == "" or not lfs then
        return
    end
    local attr = lfs.attributes(path)
    if not attr then
        return
    end
    if attr.mode ~= "directory" then
        os.remove(path)
        return
    end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            removeDirRecursive(path .. "/" .. entry)
        end
    end
    lfs.rmdir(path)
end

local function makeJpegHeader(w, h)
    return "\255\216\255\192\0\11\8"
        .. string.char(math.floor(h / 256), h % 256, math.floor(w / 256), w % 256)
        .. "\1\1\17\0\255\217"
end

local function makeMockBuffer(w, h)
    local buf = { w = w or 100, h = h or 100, bpp = 8, freed = false }
    function buf:getWidth() return self.w end
    function buf:getHeight() return self.h end
    function buf:getBpp() return self.bpp end
    function buf:getPixel() return 200 end
    function buf:free() self.freed = true end
    return buf
end

local function makeMockApiClient(handler, extra_opts)
    local reqs = {}
    local next_id = 0
    local pool = {
        enqueue = function(_self, req, on_done)
            next_id = next_id + 1
            reqs[#reqs + 1] = req
            if handler then
                local res = handler(req, next_id, on_done)
                if type(res) == "table" and type(on_done) == "function" then
                    on_done(res)
                end
            end
            return next_id
        end,
        cancel = function() return true end,
        closeAll = function() end,
    }
    local opts = {
        server_url = "https://manga.example.com",
        api_key = "test-key-antimoire",
        device_id = "kobo_aura_one",
        pool = pool,
    }
    if type(extra_opts) == "table" then
        for k, v in pairs(extra_opts) do
            opts[k] = v
        end
    end
    return ApiClient.new(opts), reqs, pool
end

local function makeMockDevice(is_color, can_hw_dither, extra)
    local dev = {
        model = "KoboAuraONE",
        can_hw_dither_calls = 0,
        hasColorScreen = function() return is_color == true end,
        canHWDither = function(self_d)
            assert.is_table(self_d)
            self_d.can_hw_dither_calls = self_d.can_hw_dither_calls + 1
            return can_hw_dither == true
        end,
        isKobo = function() return true end,
        isKindle = function() return false end,
        isMTK = function() return false end,
        isAndroid = function() return false end,
        isPocketBook = function() return false end,
        isSunxi = function() return false end,
        isSDL = function() return false end,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            dev[k] = v
        end
    end
    return dev
end

local function makeFakeUIManager()
    local ui = { dirty = {}, shown = {}, closed = {} }
    function ui:setDirty(widget, mode, region, dither)
        self.dirty[#self.dirty + 1] = { widget = widget, mode = mode, region = region, dither = dither }
    end
    function ui:show(w) self.shown[#self.shown + 1] = w end
    function ui:close(w) self.closed[#self.closed + 1] = w end
    function ui:scheduleIn() end
    function ui:unschedule() end
    function ui:nextTick(fn) if type(fn) == "function" then fn() end end
    return ui
end

local function assertZeroEmptyFocusRows(layout)
    assert.is_table(layout)
    for r = 1, #layout do
        assert.is_table(layout[r])
        assert.is_true(#layout[r] > 0, "empty focus row at index " .. tostring(r))
    end
end

-- ============================================================================
-- 1. Offload 3A Legacy Compatibility & 4B Four-Axis Protocol + Cache Isolation
-- ============================================================================

describe("OffloadClient 3A legacy antiblur & 4B anti-moire/dither/sharpen protocol", function()
    local legacy_caps = OffloadClient.parseCapabilities({
        koreader_settings = true,
        eink_offload_v1 = {
            enabled = true,
            version = 1,
            presets = { "balanced", "crisp_bw", "fast", "custom" },
            dithers = { "none", "floyd16", "bayer16" },
            resamplers = { "catmullrom", "mitchell", "lanczos3", "area" },
            ops = { "crop", "rotate", "levels", "dither" },
        },
    })

    local modern_caps = OffloadClient.parseCapabilities({
        koreader_settings = true,
        eink_offload_v1 = {
            enabled = true,
            version = 1,
            pipeline_rev = 2,
            presets = { "balanced", "crisp_bw", "fast", "custom" },
            dithers = { "none", "floyd16", "atkinson16", "bayer16" },
            resamplers = { "catmullrom", "mitchell", "lanczos3", "spline36", "area", "bilinear" },
            ops = { "crop", "rotate", "levels", "dither", "descreen_adaptive" },
        },
    })

    it("parses pipeline_rev, dithers_set, resamplers_set and migrates legacy offload config", function()
        assert.are.equal(1, legacy_caps.pipeline_rev)
        assert.is_true(legacy_caps.dithers_set.floyd16)
        assert.is_nil(legacy_caps.dithers_set.atkinson16)
        assert.is_nil(legacy_caps.resamplers_set.bilinear)

        assert.are.equal(2, modern_caps.pipeline_rev)
        assert.is_true(modern_caps.dithers_set.atkinson16)
        assert.is_true(modern_caps.resamplers_set.bilinear)
        assert.is_true(modern_caps.resamplers_set.spline36)
        assert.is_true(modern_caps.ops_set.descreen_adaptive)

        -- Legacy config table lacking new fields auto-populates defaults
        local migrated = OffloadClient.normalizeOffloadConfig({ mode = "balanced", anti_rainbow = true })
        assert.are.same({
            mode = "balanced",
            anti_moire = "auto",
            dither = "floyd16",
            sharpen = "standard",
            anti_rainbow = true,
            custom = {},
        }, migrated)

        -- Invalid enum strings degrade safely to defaults
        local cleaned = OffloadClient.normalizeOffloadConfig({
            mode = "auto",
            anti_moire = "bogus",
            dither = "invalid",
            sharpen = "ultra",
        })
        assert.are.equal("auto", cleaned.anti_moire)
        assert.are.equal("floyd16", cleaned.dither)
        assert.are.equal("standard", cleaned.sharpen)
    end)

    it("injects descreen=0, usm=0, atkinson16->floyd16 fallback & compat_antiblur_active on pipeline_rev=1", function()
        local p_auto = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "auto", anti_moire = "auto", dither = "atkinson16", sharpen = "standard" } },
            { capabilities = legacy_caps, screen_w = 1404, screen_h = 1872, is_color_screen = false }
        )
        assert.is_true(p_auto.enabled)
        assert.is_true(p_auto.compat_antiblur_active)
        assert.are.equal("mitchell", p_auto.query.resample)
        assert.are.equal(0, p_auto.query.descreen)
        assert.is_nil(p_auto.query.descreen_adaptive)
        assert.are.equal(0, p_auto.query.usm)
        assert.are.equal("floyd16", p_auto.query.dither)

        local p_off = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "crisp_bw", anti_moire = "off", dither = "none", sharpen = "soft" } },
            { capabilities = legacy_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("catmullrom", p_off.query.resample)
        assert.are.equal(0, p_off.query.descreen)
        assert.are.equal(20, p_off.query.usm)
        assert.are.equal("none", p_off.query.dither)

        local p_strong = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "crisp_bw", anti_moire = "strong", dither = "bayer16", sharpen = "standard" } },
            { capabilities = legacy_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("mitchell", p_strong.query.resample)
        assert.are.equal(20, p_strong.query.descreen)
        assert.is_nil(p_strong.query.usm)
        assert.are.equal("bayer16", p_strong.query.dither)
    end)

    it("emits exact pipeline_rev=2 four-axis queries, omits grayscale dither on color, and isolates cache keys", function()
        local p_auto = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "auto", anti_moire = "auto", dither = "atkinson16", sharpen = "standard" } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872, is_color_screen = false }
        )
        assert.is_true(p_auto.enabled)
        assert.is_false(p_auto.compat_antiblur_active)
        assert.are.equal("mitchell", p_auto.query.resample)
        assert.are.equal(1, p_auto.query.descreen_adaptive)
        assert.are.equal(25, p_auto.query.descreen)
        assert.is_nil(p_auto.query.usm)
        assert.are.equal("atkinson16", p_auto.query.dither)

        local p_pure = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "crisp_bw", anti_moire = "pure", dither = "floyd16", sharpen = "standard" } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("mitchell", p_pure.query.resample)
        assert.are.equal(0, p_pure.query.descreen)
        assert.are.equal(0, p_pure.query.usm)
        assert.are.equal("floyd16", p_pure.query.dither)

        local p_strong = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "crisp_bw", anti_moire = "strong", dither = "bayer16", sharpen = "strong" } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("mitchell", p_strong.query.resample)
        assert.are.equal(0, p_strong.query.descreen_adaptive)
        assert.are.equal(45, p_strong.query.descreen)
        assert.are.equal(65, p_strong.query.usm)
        assert.are.equal("bayer16", p_strong.query.dither)

        local p_off = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "crisp_bw", anti_moire = "off", dither = "none", sharpen = "off" } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("bilinear", p_off.query.resample)
        assert.are.equal(0, p_off.query.descreen)
        assert.are.equal(0, p_off.query.usm)
        assert.are.equal("none", p_off.query.dither)

        -- Color screen (gray=0) MUST NOT emit 16-level grayscale dither; forced grayscale_mode=true DOES emit it
        local p_color = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            {
                grayscale_mode = false,
                server_offload = { mode = "auto", anti_moire = "auto", dither = "floyd16", sharpen = "soft" },
            },
            { capabilities = modern_caps, screen_w = 1264, screen_h = 1680, is_color_screen = true }
        )
        assert.are.equal(0, p_color.query.gray)
        assert.is_nil(p_color.query.dither)
        assert.are.equal(20, p_color.query.usm)

        local p_color_gray = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            {
                grayscale_mode = true,
                server_offload = { mode = "auto", anti_moire = "auto", dither = "atkinson16", sharpen = "standard" },
            },
            { capabilities = modern_caps, screen_w = 1264, screen_h = 1680, is_color_screen = true }
        )
        assert.are.equal(1, p_color_gray.query.gray)
        assert.are.equal("atkinson16", p_color_gray.query.dither)

        -- Every four-axis change yields a strictly unique deterministic raw cache key
        local k1 = OffloadClient.makeRawCacheKey("bk1", 1, p_auto)
        local k2 = OffloadClient.makeRawCacheKey("bk1", 1, p_pure)
        local k3 = OffloadClient.makeRawCacheKey("bk1", 1, p_strong)
        local k4 = OffloadClient.makeRawCacheKey("bk1", 1, p_off)
        assert.are_not.equal(k1, k2)
        assert.are_not.equal(k1, k3)
        assert.are_not.equal(k1, k4)
        assert.are_not.equal(k2, k3)
        assert.is_truthy(k1:find("descreen_adaptive=1", 1, true))
        assert.is_truthy(k1:find("dither=atkinson16", 1, true))
        assert.is_truthy(k3:find("usm=65", 1, true))
    end)

    it("enforces custom preset fixed-descreen, jpeg dither=none guard, and legacy capability downgrades (A-P2-1)", function()
        -- Modern server: explicit custom.descreen without descreen_adaptive clears pre-injected descreen_adaptive
        local p_fixed = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", anti_moire = "auto", custom = { descreen = 35 } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("custom", p_fixed.preset)
        assert.are.equal(35, p_fixed.query.descreen)
        assert.is_nil(p_fixed.query.descreen_adaptive)

        -- Explicit custom.descreen_adaptive is honored
        local p_adapt_on = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { descreen = 35, descreen_adaptive = true } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal(1, p_adapt_on.query.descreen_adaptive)

        local p_adapt_off = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { descreen = 35, descreen_adaptive = false } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal(0, p_adapt_off.query.descreen_adaptive)

        -- custom.fmt = "jpeg" without custom.dither forces dither="none" (even when monochrome default is floyd16)
        local p_jpeg = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", dither = "floyd16", custom = { fmt = "jpeg" } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872, is_color_screen = false }
        )
        assert.are.equal("jpeg", p_jpeg.query.fmt)
        assert.are.equal("none", p_jpeg.query.dither)
        assert.are.equal("none", p_jpeg.effective_dither)

        -- Explicit custom.dither alongside custom.fmt = "jpeg" is honored
        local p_jpeg_exp = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { fmt = "jpeg", dither = "bayer16" } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("jpeg", p_jpeg_exp.query.fmt)
        assert.are.equal("bayer16", p_jpeg_exp.query.dither)

        -- Modern server preserves atkinson16, spline36, bilinear in custom preset
        local p_mod_custom = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { dither = "atkinson16", resample = "spline36" } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("atkinson16", p_mod_custom.query.dither)
        assert.are.equal("spline36", p_mod_custom.query.resample)

        local p_mod_bilin = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { resample = "bilinear" } } },
            { capabilities = modern_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("bilinear", p_mod_bilin.query.resample)

        -- Legacy server downgrades unsupported custom dither/resamplers safely
        local p_leg_1 = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { dither = "atkinson16", resample = "spline36" } } },
            { capabilities = legacy_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("floyd16", p_leg_1.query.dither)
        assert.are.equal("mitchell", p_leg_1.query.resample)

        local p_leg_2 = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { resample = "bilinear", fmt = "jpeg" } } },
            { capabilities = legacy_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("catmullrom", p_leg_2.query.resample)
        assert.are.equal("none", p_leg_2.query.dither)

        local p_leg_3 = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 },
            { server_offload = { mode = "custom", custom = { resample = "bicubic" } } },
            { capabilities = legacy_caps, screen_w = 1404, screen_h = 1872 }
        )
        assert.are.equal("catmullrom", p_leg_3.query.resample)
    end)
end)

-- ============================================================================
-- 2. Hardware Dither Mutual Exclusion (StreamReader x EinkSwipeGovernor)
-- ============================================================================

describe("Hardware dither mutual exclusion (applied_ops.dithered vs device:canHWDither)", function()
    local cases = {
        { server_dithered = true, can_hw_dither = true, expected_dither = false },
        { server_dithered = false, can_hw_dither = true, expected_dither = true },
        { server_dithered = true, can_hw_dither = false, expected_dither = false },
        { server_dithered = false, can_hw_dither = false, expected_dither = false },
    }

    for i = 1, #cases do
        local tc = cases[i]
        it(string.format(
            "sets reader.dithered=%s and passes refreshdither=%s on full & partial (server_dithered=%s, canHWDither=%s)",
            tostring(tc.expected_dither), tostring(tc.expected_dither),
            tostring(tc.server_dithered), tostring(tc.can_hw_dither)
        ), function()
            for _, policy in ipairs({ "every_1", "follow_koreader" }) do
                local ui = makeFakeUIManager()
                local dev = makeMockDevice(false, tc.can_hw_dither)
                local screen = { w = 1264, h = 1680, dpi = 300 }
                local gov = EinkSwipeGovernor.new({
                    device = dev,
                    screen = screen,
                    ui_manager = ui,
                    swipe_mode = "off",
                })
                local rs = {
                    getRenderProfileGen = function() return 1 end,
                    getEffective = function()
                        return {
                            reading_mode = "ltr",
                            refresh_policy = policy,
                            full_refresh_policy = policy,
                            swipe_mode = "off",
                            keep_wifi_alive = false,
                            lockscreen_manga_cover = false,
                        }, {}
                    end,
                }
                local src = {
                    getManifest = function(_s, bid, cb)
                        cb(true, {
                            book_id = bid,
                            total_pages = 1,
                            pages = { { number = 1, width = 1000, height = 1400 } },
                        })
                    end,
                    fetchSlotBytes = function(_s, _bid, _item, _prof, cb)
                        cb(true, makeJpegHeader(1000, 1400), {
                            status = 200,
                            applied_ops = {
                                cropped = tc.server_dithered,
                                filtered = tc.server_dithered,
                                fitted = tc.server_dithered,
                                dithered = tc.server_dithered,
                            },
                        }, nil)
                    end,
                    cancelPrefetch = function() end,
                }
                local pipe = {
                    decodeAndTransform = function()
                        return makeMockBuffer(1000, 1400), { orig_w = 1000, orig_h = 1400, bytes = 1000 * 1400 }, nil
                    end,
                }

                local reader = StreamReader.new({
                    book = { id = "bk-dith", title = "DitherVol" },
                    page_source = src,
                    image_pipeline = pipe,
                    swipe_governor = gov,
                    reader_settings = rs,
                    ui_manager = ui,
                    device = dev,
                    screen = screen,
                })
                reader:open()

                assert.are.equal(tc.expected_dither, reader.dithered)
                assert.is_true(#ui.dirty >= 1)
                local last = ui.dirty[#ui.dirty]
                assert.are.equal(policy == "every_1" and "full" or "ui", last.mode)
                assert.are.equal(tc.expected_dither, last.dither)
                reader:onCloseWidget()
            end
        end)
    end

    it("reads widget.dithered fallback and omits refreshdither on MTK P2SW fast swipe strips", function()
        local ui = makeFakeUIManager()
        local mtk_dev = makeMockDevice(false, true, { isKindle = function() return true end, isMTK = function() return true end })
        local mtk_screen = {
            w = 1236,
            h = 1648,
            dither_alignment_constraint = 16,
            _MTK_ToggleFastMode = function() end,
        }
        local gov = EinkSwipeGovernor.new({ device = mtk_dev, screen = mtk_screen, ui_manager = ui })

        -- widget.dithered = false suppresses full-refresh hardware dither
        gov:performTurnRefresh({ widget = { dithered = false }, need_full_refresh = true })
        assert.is_false(ui.dirty[#ui.dirty].dither)

        -- widget.dithered = true enables standard partial/ui hardware dither
        gov:performTurnRefresh({ widget = { dithered = true }, swipe_mode = "off" })
        assert.is_true(ui.dirty[#ui.dirty].dither)

        -- MTK P2SW fast swipe strips never pass refreshdither
        local before = #ui.dirty
        local res = gov:performTurnRefresh({
            widget = { dithered = true },
            swipe_mode = "fast",
            refresh_dither = true,
        })
        assert.are.equal("mtk_p2sw", res.path)
        assert.is_false(res.refresh_dither)
        for idx = before + 1, #ui.dirty do
            assert.are.equal("fast", ui.dirty[idx].mode)
            assert.is_nil(ui.dirty[idx].dither)
        end
    end)

    it("syncs self.dithered before setDirty across zoom/HD/pan/step/exit/remote/clear paths (A-P1-1)", function()
        local ui = { dirty = {}, shown = {}, closed = {} }
        function ui:setDirty(widget, mode, region, dither)
            local w_dith = nil
            if type(widget) == "table" then
                w_dith = widget.dithered
            end
            -- Simulate real KOReader UIManager:setDirty unilateral contagion ("Dither always wins").
            local effective = (w_dith == true) or (dither == true)
            self.dirty[#self.dirty + 1] = {
                widget = widget,
                mode = mode,
                region = region,
                dither = dither,
                widget_dithered_at_call = w_dith,
                effective_dither = effective,
            }
        end
        function ui:show(w) self.shown[#self.shown + 1] = w end
        function ui:close(w) self.closed[#self.closed + 1] = w end
        function ui:scheduleIn() end
        function ui:unschedule() end
        function ui:nextTick(fn) if type(fn) == "function" then fn() end end

        local dev = makeMockDevice(false, true)
        local cur_rot = 0
        local screen = {
            dpi = 300,
            getWidth = function() return (cur_rot % 2 == 1) and 1680 or 1264 end,
            getHeight = function() return (cur_rot % 2 == 1) and 1264 or 1680 end,
            getRotationMode = function() return cur_rot end,
            setRotationMode = function(_s, r) cur_rot = r end,
        }
        local server_dithered = true
        local defer_fetch = false
        local pending_cb = nil

        local function makeZoomableBuf(w, h)
            local b = makeMockBuffer(w, h)
            function b:viewport()
                return makeMockBuffer(math.floor(self.w * 0.56), math.floor(self.h * 0.56))
            end
            return b
        end

        local pipe = {
            probeDimensions = ImagePipeline.probeDimensions,
            decodeAndTransform = function()
                return makeZoomableBuf(1264, 1680), { orig_w = 1264, orig_h = 1680, bytes = 1264 * 1680 }, nil
            end,
            decodeRegionCrop = function()
                return makeMockBuffer(700, 900), { orig_w = 1264, orig_h = 1680 }, nil
            end,
        }
        local src = {
            getManifest = function(_s, bid, cb)
                cb(true, {
                    book_id = bid,
                    total_pages = 1,
                    pages = { { number = 1, width = 1264, height = 1680 } },
                })
            end,
            fetchSlotBytes = function(_s, _bid, _item, _prof, cb)
                local finish = function()
                    cb(true, makeJpegHeader(1264, 1680), {
                        status = 200,
                        applied_ops = {
                            cropped = server_dithered,
                            filtered = server_dithered,
                            fitted = server_dithered,
                            dithered = server_dithered,
                        },
                    }, nil)
                end
                if defer_fetch then
                    pending_cb = finish
                else
                    finish()
                end
            end,
            cancelPrefetch = function() end,
        }

        local reader = StreamReader.new({
            book = { id = "bk-zoom-dith", title = "ZoomDither" },
            remote_control_enabled = true,
            page_source = src,
            image_pipeline = pipe,
            quadrant_zoom = QuadrantZoom.new({ image_pipeline = pipe, screen = screen }),
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return {
                        reading_mode = "ltr",
                        refresh_policy = "every_1",
                        swipe_mode = "off",
                        keep_wifi_alive = false,
                        lockscreen_manga_cover = false,
                    }, {}
                end,
            },
            ui_manager = ui,
            device = dev,
            screen = screen,
        })
        reader:open()
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Enter zoom on server-dithered page: still false
        assert.is_true(reader:enterQuadrantZoom(1))
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].dither)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Upgrade to /raw HD: flips reader.dithered=true BEFORE setDirty("partial", true)
        local up_ok = false
        assert.is_true(reader:upgradeZoomToRaw(function(ok) up_ok = ok end))
        assert.is_true(up_ok)
        assert.is_true(reader.dithered)
        assert.is_true(ui.dirty[#ui.dirty].dither)
        assert.is_true(ui.dirty[#ui.dirty].widget_dithered_at_call)
        assert.is_true(ui.dirty[#ui.dirty].effective_dither)

        -- Quadrant step forward (nextSlot) drops HD -> immediately restores false before setDirty
        assert.is_true(reader:nextSlot())
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].dither)
        assert.is_false(ui.dirty[#ui.dirty].widget_dithered_at_call)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Re-upgrade HD then step backward (prevSlot) -> restores false
        assert.is_true(reader:upgradeZoomToRaw())
        assert.is_true(reader.dithered)
        assert.is_true(reader:prevSlot())
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Re-upgrade HD then panQuadrantZoom -> restores false
        assert.is_true(reader:upgradeZoomToRaw())
        assert.is_true(reader.dithered)
        assert.is_true(reader:panQuadrantZoom(12, 12))
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Re-upgrade HD then zoomQuadrantBy -> restores false
        assert.is_true(reader:upgradeZoomToRaw())
        assert.is_true(reader.dithered)
        assert.is_true(reader:zoomQuadrantBy(1.25))
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Re-upgrade HD then exit via onClose -> restores false before setDirty("partial", false)
        assert.is_true(reader:upgradeZoomToRaw())
        assert.is_true(reader.dithered)
        assert.is_true(reader:onClose())
        assert.is_false(reader:isQuadrantZoomActive())
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].dither)
        assert.is_false(ui.dirty[#ui.dirty].widget_dithered_at_call)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Direct exitQuadrantZoom also restores reader.dithered immediately
        assert.is_true(reader:enterQuadrantZoom(1))
        assert.is_true(reader:upgradeZoomToRaw())
        assert.is_true(reader.dithered)
        assert.is_true(reader:exitQuadrantZoom())
        assert.is_false(reader.dithered)

        -- Remote onFullRefresh refreshes self.dithered first and emits exactly one clean full setDirty
        reader.dithered = true
        local dirty_before = #ui.dirty
        assert.is_true(reader:onFullRefresh())
        assert.are.equal(dirty_before + 1, #ui.dirty)
        assert.are.equal("full", ui.dirty[#ui.dirty].mode)
        assert.is_false(ui.dirty[#ui.dirty].dither)
        assert.is_false(ui.dirty[#ui.dirty].widget_dithered_at_call)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Remote onSetRotationMode clears stash, reloads, and syncs self.dithered before _markDirty("full", want)
        reader.dithered = true
        assert.is_true(reader:onSetRotationMode(1))
        assert.are.equal("full", ui.dirty[#ui.dirty].mode)
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].dither)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)

        -- Switch to non-server-dithered page -> reader.dithered=true, then _clearDecodedStash resets to false
        server_dithered = false
        reader:_clearRawCache()
        reader:_clearDecodedStash()
        assert.is_false(reader.dithered)
        reader:loadCurrentSlot({ skip_swipe = true })
        assert.is_true(reader.dithered)

        -- Async rotation clears stash and keeps dithered=false while loading, then flips true on decode completion
        defer_fetch = true
        reader:_clearRawCache()
        assert.is_true(reader:onSetRotationMode(0))
        assert.is_false(reader.dithered)
        assert.is_false(ui.dirty[#ui.dirty].effective_dither)
        assert.is_function(pending_cb)
        pending_cb()
        assert.is_true(reader.dithered)

        reader:_clearDecodedStash()
        assert.is_false(reader.dithered)
        reader:onCloseWidget()
    end)

    it("suppresses widget.dithered during active mtk_p2sw, passes nil on strips 2..N, and restores cleanly (A-P1-1)", function()
        local pending = {}
        local sched = {
            scheduleIn = function(_s, _delay, fn) pending[#pending + 1] = fn end,
            unschedule = function(_s, fn)
                for i = #pending, 1, -1 do
                    if pending[i] == fn then table.remove(pending, i) end
                end
            end,
        }
        local dirty = {}
        local ui = {
            setDirty = function(_s, target, mode, region, dither)
                local w_dith = nil
                if type(target) == "table" then
                    w_dith = target.dithered
                end
                dirty[#dirty + 1] = {
                    target = target,
                    mode = mode,
                    region = region,
                    dither = dither,
                    widget_dithered_at_call = w_dith,
                    effective_dither = (w_dith == true) or (dither == true),
                }
            end,
        }
        local mtk_dev = makeMockDevice(false, true, {
            isKindle = function() return true end,
            isMTK = function() return true end,
        })
        local mtk_screen = {
            w = 1236, h = 1648,
            dither_alignment_constraint = 16,
            _MTK_ToggleFastMode = function() end,
        }
        local gov = EinkSwipeGovernor.new({
            device = mtk_dev,
            screen = mtk_screen,
            ui_manager = ui,
            scheduler = sched,
        })

        -- 1. Active mtk_p2sw swipe: strip 1 sees widget.dithered==false, strips 2..6 pass target==nil, completion restores true
        local widget = { dithered = true }
        local res = gov:performTurnRefresh({ widget = widget, swipe_mode = "fast", refresh_dither = true })
        assert.are.equal("mtk_p2sw", res.path)
        assert.are.equal(6, res.steps)
        assert.is_true(gov:isSwipePending())
        assert.is_false(widget.dithered)
        assert.are.equal(1, #dirty)
        assert.are.equal(widget, dirty[1].target)
        assert.are.equal("fast", dirty[1].mode)
        assert.is_false(dirty[1].widget_dithered_at_call)
        assert.is_false(dirty[1].effective_dither)

        while #pending > 0 do
            local fn = table.remove(pending, 1)
            fn()
        end
        assert.is_false(gov:isSwipePending())
        assert.is_true(widget.dithered)
        assert.are.equal(6, #dirty)
        for idx = 2, 6 do
            assert.is_nil(dirty[idx].target)
            assert.are.equal("fast", dirty[idx].mode)
            assert.is_nil(dirty[idx].dither)
            assert.is_false(dirty[idx].effective_dither)
        end

        -- 2. Interruption via cancelPendingSwipe restores prior widget.dithered (including nil)
        local w_nil = {}
        gov:performTurnRefresh({ widget = w_nil, swipe_mode = "fast" })
        assert.is_false(w_nil.dithered)
        gov:cancelPendingSwipe()
        assert.is_nil(w_nil.dithered)

        -- 3. Rapid turn interrupting active mtk_p2sw with server-dithered refresh_dither=false never leaks stale true
        widget.dithered = true
        gov:performTurnRefresh({ widget = widget, swipe_mode = "fast", refresh_dither = true })
        assert.is_false(widget.dithered)
        local before_int = #dirty
        gov:performTurnRefresh({ widget = widget, need_full_refresh = true, refresh_dither = false })
        assert.is_false(widget.dithered)
        assert.are.equal("full", dirty[before_int + 1].mode)
        assert.is_false(dirty[before_int + 1].dither)
        assert.is_false(dirty[before_int + 1].widget_dithered_at_call)
        assert.is_false(dirty[before_int + 1].effective_dither)
    end)
end)

-- ============================================================================
-- 3. Reader 3-Tab Drawer D3 Alignment & Dynamic ui.i18n Switching
-- ============================================================================

describe("Reader 3-Tab drawer D3 alignment, 4D offload switching & dynamic i18n", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir()
    end)

    after_each(function()
        package.loaded["ui.i18n"] = nil
        removeDirRecursive(tmp_dir)
    end)

    it("aligns Tab 1/2 labels, drives live device-scoped Tab 3 offload controls & dynamically translates via ui.i18n", function()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local ui = makeFakeUIManager()
        local fetched_urls = {}
        local cancel_calls = 0

        local client = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode({
                        authenticated = true,
                        capabilities = {
                            koreader_settings = true,
                            eink_offload_v1 = {
                                enabled = true,
                                version = 1,
                                pipeline_rev = 2,
                                presets = { "crisp_bw", "balanced", "fast", "custom" },
                                dithers = { "none", "floyd16", "atkinson16", "bayer16" },
                                resamplers = { "catmullrom", "mitchell", "lanczos3", "spline36", "area", "bilinear" },
                                ops = { "crop", "rotate", "levels", "dither", "descreen_adaptive" },
                            },
                        },
                    }),
                }
            elseif req.url:find("/pages$", 1, false) then
                return { ok = true, status = 200, headers = {}, body = "[{\"number\":1,\"width\":1000,\"height\":1400}]" }
            end
            fetched_urls[#fetched_urls + 1] = req.url
            return {
                ok = true, status = 200, body = makeJpegHeader(1000, 1400),
                headers = { ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered" },
            }
        end)
        client:checkAuthStatus(function() end)

        local page_source = PageSource.RemotePageSource.new(client)
        local orig_cancel = page_source.cancelPrefetch
        page_source.cancelPrefetch = function(self_ps, tid)
            cancel_calls = cancel_calls + 1
            return orig_cancel(self_ps, tid)
        end

        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = client,
            device_id = "kobo-d3",
            device = makeMockDevice(false, false),
            scheduler = ui,
        })

        local reader = StreamReader.new({
            book = { id = "bk-d3", title = "D3Vol", seriesId = "ser-d3" },
            series = { id = "ser-d3", title = "D3Series" },
            api_client = client,
            page_source = page_source,
            image_pipeline = {
                decodeAndTransform = function()
                    return makeMockBuffer(1000, 1400), { orig_w = 1000, orig_h = 1400, bytes = 1000 * 1400 }, nil
                end,
            },
            reader_settings = rs,
            storage = Storage,
            storage_opts = storage_opts,
            ui_manager = ui,
            device = makeMockDevice(false, false),
            screen = { w = 600, h = 800, dpi = 212 },
        })
        reader:open()

        -- Tab 1 & Tab 2 aligned labels
        local tab1 = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_READING_MODE, 564)
        local found_cover_first = false
        for i = 1, #tab1 do
            if tab1[i].key == "cover_first" then
                assert.are.equal("双页首页单放", tab1[i].title)
                found_cover_first = true
            end
        end
        assert.is_true(found_cover_first)

        local tab2 = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_GENERAL, 564)
        local found_refresh_freq = false
        for i = 1, #tab2 do
            if tab2[i].key == "full_refresh_policy" then
                assert.are.equal("全刷消残影频率", tab2[i].title)
                found_refresh_freq = true
            end
        end
        assert.is_true(found_refresh_freq)

        -- Tab 3 on pipeline_rev=2: clean badge (no legacy warning), 4D controls, device-scoped live updates
        local sheet = reader.chrome:openSettingsDrawer({ tab = ReaderChrome.TAB_COLOR_FILTER, auto_show = false })
        assert.are.equal("服务端卸载：锐利黑白 · 智能防撞网 · Floyd", sheet.blocks[1].offload_badge_text)
        assert.are.equal("server_offload_mode", sheet.blocks[1].key)
        assert.are.equal("server_offload_anti_moire", sheet.blocks[2].key)
        assert.are.equal("server_offload_dither", sheet.blocks[3].key)
        assert.are.equal("server_offload_sharpen", sheet.blocks[4].key)
        for p = 1, sheet:getPageCount() do
            sheet:setPage(p)
            assertZeroEmptyFocusRows(sheet:getFocusLayout())
        end

        local gen0 = rs:getRenderProfileGen()
        local fetches_before = #fetched_urls
        -- Click Atkinson dither & Strong sharpen -> persists to device scope, bumps gen, cancels prefetch & refetches!
        sheet.blocks[3].buttons[2]:onTap() -- Atkinson
        assert.are.equal("atkinson16", rs:getEffective("ser-d3").server_offload.dither)
        assert.is_nil(rs.cfg.series["ser-d3"])
        assert.is_true(rs:getRenderProfileGen() > gen0)
        assert.is_true(cancel_calls >= 1)
        assert.is_true(#fetched_urls > fetches_before)
        assert.is_truthy(fetched_urls[#fetched_urls]:find("dither=atkinson16", 1, true))
        assert.are.equal("服务端卸载：锐利黑白 · 智能防撞网 · Atkinson", sheet.blocks[1].offload_badge_text)

        sheet.blocks[4].buttons[3]:onTap() -- Strong sharpen
        assert.are.equal("strong", rs:getEffective("ser-d3").server_offload.sharpen)
        assert.is_truthy(fetched_urls[#fetched_urls]:find("usm=65", 1, true))

        -- Turn offload off -> collapses anti-moire/dither/sharpen rows cleanly with zero empty focus rows
        sheet.blocks[1].buttons[5]:onTap() -- 关
        assert.are.equal("off", rs:getEffective("ser-d3").server_offload.mode)
        assert.are.equal(7, #sheet.blocks)
        assert.are.equal("服务端算力卸载：已关闭（本机渲染）", sheet.blocks[1].offload_badge_text)
        assertZeroEmptyFocusRows(sheet:getFocusLayout())

        -- Dynamic ui.i18n runtime switching (no module reload!) translates Chrome, Drawer, QuadrantZoom, RemoteControl
        package.loaded["ui.i18n"] = {
            t = function(s)
                local dict = {
                    ["阅读模式"] = "Mode",
                    ["常规"] = "General",
                    ["色彩滤镜"] = "Filter",
                    ["双页首页单放"] = "Cover First",
                    ["全刷消残影频率"] = "Full Refresh",
                    ["跟随系统"] = "Auto",
                    ["页面加载失败"] = "Page load failed",
                    ["象限 %d/4"] = "Quad %d/4",
                    ["未启动（端口 %d）"] = "Stopped (port %d)",
                }
                return dict[s] or s
            end,
        }
        local tab1_en = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_READING_MODE, 564)
        assert.are.equal("Mode", tab1_en[1].title)
        assert.are.equal("Auto", tab1_en[2].value_button.text)
        assert.are.equal("Cover First", tab1_en[13].title)
        local tab2_en = reader.chrome:buildSettingsTabBlocks(ReaderChrome.TAB_GENERAL, 564)
        assert.are.equal("Full Refresh", tab2_en[5].title)
        assert.are.equal("Page load failed", ReaderProgressAndCovers.sanitizeErrorText(""))
        assert.are.equal("Stopped (port 8080)", RemoteControl.formatStatusText({ available = true, running = false, port = 8080 }))

        local qz = QuadrantZoom.new()
        local parent_bb = makeMockBuffer(1000, 1400)
        parent_bb.viewport = function() return makeMockBuffer(560, 784) end
        qz:openQuadrant(parent_bb, 2)
        assert.are.equal("Quad 2/4", qz:getStatusText())
        qz:close()

        sheet:close()
        reader:onCloseWidget()
    end)
end)

-- ============================================================================
-- 4. R1, R2, R3, R4 (MangaReader) & R5 (NativeEpubBridge) Regressions
-- ============================================================================

describe("R1..R5 residual regressions (cover, invert screensaver, cold wide rotate, remote, deviceId)", function()
    it("R1: setCurrentPageAsCover skips offloaded cache and fetches clean non-offload original bytes", function()
        local fetched_urls = {}
        local uploaded = {}
        local client = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode({
                        authenticated = true,
                        capabilities = {
                            eink_offload_v1 = { enabled = true, version = 1, pipeline_rev = 2, presets = { "crisp_bw" } },
                        },
                    }),
                }
            elseif req.url:find("/pages$", 1, false) then
                return { ok = true, status = 200, headers = {}, body = "[{\"number\":1,\"width\":1000,\"height\":1400}]" }
            elseif req.url:find("/cover$", 1, false) then
                uploaded[#uploaded + 1] = req.body
                return { ok = true, status = 200, headers = {}, body = "{\"ok\":true}" }
            end
            fetched_urls[#fetched_urls + 1] = req.url
            if req.url:find("eink=1", 1, true) then
                return {
                    ok = true, status = 200, body = "\255\216\255\224OFFLOAD_GRAY_BYTES",
                    headers = { ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered" },
                }
            end
            return {
                ok = true, status = 200, body = "\255\216\255\224CLEAN_COLOR_ORIGINAL",
                headers = {},
            }
        end)
        client:checkAuthStatus(function() end)

        local page_source = PageSource.RemotePageSource.new(client)
        -- RemotePageSource directly honors disable_offload=true even if offload_plan is passed
        local direct_plan = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 }, {}, { capabilities = client.parsed_capabilities, screen_w = 1000, screen_h = 1400 }
        )
        local direct_ok, direct_bytes
        page_source:fetchSlotBytes("bk-r1", { page = 1 }, {
            bypass_low_bw = true,
            disable_offload = true,
            offload_plan = direct_plan,
        }, function(ok, b) direct_ok, direct_bytes = ok, b end)
        assert.is_true(direct_ok)
        assert.are.equal("\255\216\255\224CLEAN_COLOR_ORIGINAL", direct_bytes)
        assert.is_nil(fetched_urls[#fetched_urls]:find("eink=1", 1, true))
        assert.is_truthy(fetched_urls[#fetched_urls]:find("low_bw=0", 1, true))

        -- Even if offloaded bytes sit under plain raw_cache key, setCurrentPageAsCover refuses them and refetches clean
        local uploaded_raw = nil
        client.uploadBookCover = function(_s, _bid, bytes, _fn, _mime, cb)
            uploaded_raw = bytes
            if cb then cb(true, { ok = true }) end
        end

        local reader = StreamReader.new({
            book = { id = "bk-r1", title = "CoverR1" },
            is_admin = true,
            api_client = client,
            page_source = page_source,
            image_pipeline = {
                decodeAndTransform = function()
                    return makeMockBuffer(1000, 1400), { orig_w = 1000, orig_h = 1400 }, nil
                end,
            },
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return { keep_wifi_alive = false, lockscreen_manga_cover = false, server_offload = { mode = "auto" } }, {}
                end,
            },
            ui_manager = makeFakeUIManager(),
            screen = { w = 1000, h = 1400, dpi = 300 },
        })
        reader:open()
        reader:_putRawCache("bk-r1", 1, "\255\216\255\224OFFLOAD_GRAY_BYTES", { offload_applied = true }, true)

        local done_ok = false
        assert.is_true(reader:setCurrentPageAsCover(function(ok) done_ok = ok end))
        assert.is_true(done_ok)
        assert.are.equal("\255\216\255\224CLEAN_COLOR_ORIGINAL", uploaded_raw)
        assert.is_nil(fetched_urls[#fetched_urls]:find("eink=1", 1, true))
        assert.is_truthy(fetched_urls[#fetched_urls]:find("low_bw=0", 1, true))
        reader:onCloseWidget()
    end)

    it("R2: falls back to positive book cover thumbnail under invert_colors or offloaded frames", function()
        local cover_calls = {}
        local fake_plugin = {
            updateActiveScreensaverCover = function(_s, payload)
                cover_calls[#cover_calls + 1] = payload
                return "/tmp/pos_thumb.jpg"
            end,
        }
        local invert_on = true
        local rs = {
            getRenderProfileGen = function() return 1 end,
            getEffective = function()
                return {
                    invert_colors = invert_on,
                    lockscreen_manga_cover = true,
                    keep_wifi_alive = false,
                }, {}
            end,
        }
        local src = {
            getManifest = function(_s, bid, cb)
                cb(true, { book_id = bid, total_pages = 1, pages = { { number = 1, width = 800, height = 1200 } } })
            end,
            fetchSlotBytes = function(_s, _bid, _item, _prof, cb)
                cb(true, makeJpegHeader(800, 1200), { status = 200 }, nil)
            end,
            cancelPrefetch = function() end,
        }
        local reader = StreamReader.new({
            book = { id = "bk-r2", title = "InvertR2" },
            plugin = fake_plugin,
            page_source = src,
            image_pipeline = {
                sniffFormat = ImagePipeline.sniffFormat,
                decodeAndTransform = function() return makeMockBuffer(800, 1200), {}, nil end,
            },
            reader_settings = rs,
            ui_manager = makeFakeUIManager(),
            screen = { w = 800, h = 1200, dpi = 300 },
        })
        reader:open()
        -- init() synced thumbnail without bytes; page 1 decode under invert_colors=true MUST NOT send page raw bytes
        assert.are.equal(1, #cover_calls)
        assert.is_nil(cover_calls[1].bytes)

        -- Direct call with raw bytes while invert_colors=true strips bytes and requests positive thumbnail
        reader._screensaver_synced_book_id = nil
        assert.is_true(reader:_syncScreensaverCover({ bytes = "\255\216\255\224INVERTED_BYTES" }))
        assert.are.equal(2, #cover_calls)
        assert.is_nil(cover_calls[2].bytes)

        -- Direct call with offload_applied=true while invert_colors=false also strips bytes and uses positive thumbnail
        invert_on = false
        reader._screensaver_synced_book_id = nil
        assert.is_true(reader:_syncScreensaverCover({
            bytes = "\255\216\255\224OFFLOAD_BYTES",
            meta = { offload_applied = true },
        }))
        assert.are.equal(3, #cover_calls)
        assert.is_nil(cover_calls[3].bytes)
        reader:onCloseWidget()
    end)

    it("R3: invalidates stale half-width/unrotated cache and refetches rotated HD for cold 0x0 wide page", function()
        local fetched_urls = {}
        local client = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode({
                        authenticated = true,
                        capabilities = {
                            eink_offload_v1 = {
                                enabled = true, version = 1, pipeline_rev = 2,
                                presets = { "crisp_bw" }, dithers = { "floyd16" },
                            },
                        },
                    }),
                }
            elseif req.url:find("/pages$", 1, false) then
                return {
                    ok = true, status = 200, headers = {},
                    body = "["
                        .. "{\"number\":1,\"width\":1000,\"height\":1400},"
                        .. "{\"number\":2,\"width\":0,\"height\":0},"
                        .. "{\"number\":3,\"width\":1000,\"height\":1400}]",
                }
            end
            fetched_urls[#fetched_urls + 1] = req.url
            if req.url:find("/pages/2?", 1, true) then
                if req.url:find("rotate=90", 1, true) then
                    return {
                        ok = true, status = 200, body = makeJpegHeader(1872, 1404),
                        headers = {
                            ["X-MA-Applied-Ops"] = "cropped,rotated,filtered,fitted,dithered",
                            ["X-MA-Orig-Size"] = "2400x1600",
                            ["X-MA-Out-Size"] = "1872x1404",
                        },
                    }
                end
                return {
                    ok = true, status = 200, body = makeJpegHeader(936, 624),
                    headers = {
                        ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered",
                        ["X-MA-Orig-Size"] = "2400x1600",
                        ["X-MA-Out-Size"] = "936x624",
                    },
                }
            end
            return {
                ok = true, status = 200, body = makeJpegHeader(936, 1404),
                headers = { ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered" },
            }
        end)
        client:checkAuthStatus(function() end)

        -- Landscape dual-page mode + rotate_wide_pages=true: page 2 starts inside dual(2,3) at half-width 936,
        -- probes 2400x1600, rebuilds into full-width single wide slot, evicts half-width cache, and refetches rotate=90!
        local reader = StreamReader.new({
            book = { id = "bk-r3", title = "ColdDualWide" },
            api_client = client,
            page_source = PageSource.RemotePageSource.new(client),
            image_pipeline = {
                sniffFormat = ImagePipeline.sniffFormat,
                probeDimensions = ImagePipeline.probeDimensions,
                decodeAndTransform = function(bytes)
                    local w, h = ImagePipeline.probeDimensions(bytes)
                    return makeMockBuffer(w or 100, h or 100), { orig_w = 2400, orig_h = 1600 }, nil
                end,
            },
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return {
                        reading_mode = "default_rtl",
                        dual_page_mode = "landscape_auto",
                        cover_first = true,
                        rotate_wide_pages = true,
                        keep_wifi_alive = false,
                        lockscreen_manga_cover = false,
                        server_offload = { mode = "auto" },
                    }, {}
                end,
            },
            ui_manager = makeFakeUIManager(),
            screen = { w = 1872, h = 1404, dpi = 300 },
            ram_mb = 512,
        })
        reader:open()
        reader:nextSlot() -- moves to page 2 (initially dual(2,3) -> probes wide -> rebuilds to single w=1872 rotate=90!)

        local cur_slot = reader:getCurrentSlot()
        assert.are.equal("single", cur_slot.kind)
        assert.is_true(cur_slot.is_wide)
        assert.are.equal(2, cur_slot.progress_page)
        local saw_rotated_full = false
        for i = 1, #fetched_urls do
            if fetched_urls[i]:find("/pages/2?", 1, true)
                and fetched_urls[i]:find("w=1872", 1, true)
                and fetched_urls[i]:find("rotate=90", 1, true) then
                saw_rotated_full = true
            end
        end
        assert.is_true(saw_rotated_full)
        -- Stale half-width raw_cache entry for page 2 was evicted
        for k, entry in pairs(reader.raw_cache) do
            if entry.page == 2 then
                assert.is_truthy(k:find("rotate=90", 1, true))
                assert.is_truthy(k:find("w=1872", 1, true))
            end
        end
        reader:onCloseWidget()
    end)

    it("R3 (A-P1-3): reverse turn into dual(2,3) anchors p3, frees sibling p3:dual bb & evicts half-width cache", function()
        local fetched_urls = {}
        local pending_p2_cb = nil
        local client = makeMockApiClient(function(req, _id, on_done)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return {
                    ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode({
                        authenticated = true,
                        capabilities = {
                            eink_offload_v1 = {
                                enabled = true, version = 1, pipeline_rev = 2,
                                presets = { "crisp_bw" }, dithers = { "floyd16" },
                            },
                        },
                    }),
                }
            elseif req.url:find("/pages$", 1, false) then
                -- Cover p1, cold wide p2 (0x0 -> 2400x1600), normal p3, wide p4
                -- Initial slots: single(1), dual(2,3), single(4). After probe: single(1), single(2), single(3), single(4).
                return {
                    ok = true, status = 200, headers = {},
                    body = "["
                        .. "{\"number\":1,\"width\":1000,\"height\":1400},"
                        .. "{\"number\":2,\"width\":0,\"height\":0},"
                        .. "{\"number\":3,\"width\":1000,\"height\":1400},"
                        .. "{\"number\":4,\"width\":2400,\"height\":1600}]",
                }
            end
            fetched_urls[#fetched_urls + 1] = req.url
            if req.url:find("/pages/2?", 1, true) and req.url:find("w=936", 1, true) then
                -- Defer cold page 2 so sibling page 3 decodes first into p3:dual stash & half-width raw_cache!
                pending_p2_cb = function()
                    on_done({
                        ok = true, status = 200, body = makeJpegHeader(936, 624),
                        headers = {
                            ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered",
                            ["X-MA-Orig-Size"] = "2400x1600",
                            ["X-MA-Out-Size"] = "936x624",
                        },
                    })
                end
                return nil
            elseif req.url:find("/pages/2?", 1, true) then
                return {
                    ok = true, status = 200, body = makeJpegHeader(1872, 1248),
                    headers = {
                        ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered",
                        ["X-MA-Orig-Size"] = "2400x1600",
                        ["X-MA-Out-Size"] = "1872x1248",
                    },
                }
            elseif req.url:find("/pages/3?", 1, true) then
                local out_w = req.url:find("w=936", 1, true) and 936 or 1872
                return {
                    ok = true, status = 200, body = makeJpegHeader(out_w, 1404),
                    headers = {
                        ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered",
                        ["X-MA-Orig-Size"] = "1000x1400",
                        ["X-MA-Out-Size"] = tostring(out_w) .. "x1404",
                    },
                }
            end
            return {
                ok = true, status = 200, body = makeJpegHeader(1872, 1404),
                headers = { ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered" },
            }
        end)
        client:checkAuthStatus(function() end)

        local created_buffers = {}
        local reader = StreamReader.new({
            book = { id = "bk-r3-rev", title = "ColdDualRev" },
            api_client = client,
            page_source = PageSource.RemotePageSource.new(client),
            image_pipeline = {
                sniffFormat = ImagePipeline.sniffFormat,
                probeDimensions = ImagePipeline.probeDimensions,
                decodeAndTransform = function(bytes)
                    local w, h = ImagePipeline.probeDimensions(bytes)
                    local b = makeMockBuffer(w or 100, h or 100)
                    created_buffers[#created_buffers + 1] = b
                    return b, { orig_w = w or 100, orig_h = h or 100 }, nil
                end,
            },
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return {
                        reading_mode = "default_rtl",
                        dual_page_mode = "landscape_auto",
                        cover_first = true,
                        rotate_wide_pages = false,
                        keep_wifi_alive = false,
                        lockscreen_manga_cover = false,
                        server_offload = { mode = "auto" },
                    }, {}
                end,
            },
            ui_manager = makeFakeUIManager(),
            screen = { w = 1872, h = 1404, dpi = 300 },
            ram_mb = 512,
        })
        reader:open({ start_page = 4 })
        assert.are.equal(4, reader:getCurrentSlot().progress_page)

        -- Reverse turn from single(4) into dual(2,3): sibling p3 decodes immediately into p3:dual while p2 is in-flight
        reader:prevSlot()
        assert.are.equal("dual", reader:getCurrentSlot().kind)
        local p3_dual_entry = reader.decoded_stash["bk-r3-rev:p3:dual:1"]
        assert.is_table(p3_dual_entry)
        local p3_half_bb = p3_dual_entry.bb
        assert.is_false(p3_half_bb.freed)
        assert.is_function(pending_p2_cb)

        -- Now cold page 2 finishes, probes 2400x1600, rebuilds dual(2,3) -> single(2) + single(3)
        pending_p2_cb()

        -- 1. Reverse turn MUST anchor on single(3) without skipping page 3!
        local cur_slot = reader:getCurrentSlot()
        assert.are.equal("single", cur_slot.kind)
        assert.are.equal(3, cur_slot.progress_page)

        -- 2. Orphan sibling half-width Blitbuffer p3:dual MUST be explicitly freed & removed from decoded_stash
        assert.is_true(p3_half_bb.freed)
        assert.is_nil(reader.decoded_stash["bk-r3-rev:p3:dual:1"])
        assert.is_nil(reader.decoded_stash["bk-r3-rev:p2:dual:1"])
        assert.is_table(reader.decoded_stash["bk-r3-rev:p3:single:1"])
        assert.are.equal(1872, reader.decoded_stash["bk-r3-rev:p3:single:1"].bb.w)

        -- 3. Stale half-width (w=936) raw_cache entries for BOTH page 2 and page 3 MUST be purged
        for k, entry in pairs(reader.raw_cache) do
            if entry.page == 2 or entry.page == 3 then
                assert.is_nil(k:find("w=936", 1, true), "stale half-width raw_cache leaked: " .. k)
            end
        end

        -- Turning back once more visits wide page 2 cleanly
        reader:prevSlot()
        assert.are.equal("single", reader:getCurrentSlot().kind)
        assert.are.equal(2, reader:getCurrentSlot().progress_page)
        assert.are.equal(1872, reader.decoded_stash["bk-r3-rev:p2:single:1"].bb.w)

        reader:onCloseWidget()
        for i = 1, #created_buffers do
            assert.is_true(created_buffers[i].freed)
        end
    end)

    it("R4: wires relative remote rotation onto MangaReader and prevents modal passthrough", function()
        local cur_rot = 0
        local screen = {
            dpi = 300,
            getWidth = function() return (cur_rot % 2 == 1) and 1448 or 1072 end,
            getHeight = function() return (cur_rot % 2 == 1) and 1072 or 1448 end,
            getRotationMode = function() return cur_rot end,
            setRotationMode = function(_s, r) cur_rot = r end,
        }
        local reader = StreamReader.new({
            book = { id = "bk-r4", title = "RemoteRot" },
            remote_control_enabled = true,
            page_source = {
                getManifest = function(_s, bid, cb)
                    cb(true, { book_id = bid, total_pages = 2, pages = {
                        { number = 1, width = 800, height = 1200 },
                        { number = 2, width = 800, height = 1200 },
                    } })
                end,
                fetchSlotBytes = function(_s, _bid, _item, _prof, cb)
                    cb(true, makeJpegHeader(800, 1200), { status = 200 }, nil)
                end,
                cancelPrefetch = function() end,
            },
            image_pipeline = {
                decodeAndTransform = function() return makeMockBuffer(800, 1200), {}, nil end,
            },
            reader_settings = {
                getRenderProfileGen = function() return 1 end,
                getEffective = function()
                    return { keep_wifi_alive = false, lockscreen_manga_cover = false }, {}
                end,
            },
            ui_manager = makeFakeUIManager(),
            screen = screen,
        })
        reader:open()
        assert.are.equal(1072, reader.dimen.w)

        assert.is_true(reader:onIterateRotation())
        assert.are.equal(1, cur_rot)
        assert.are.equal(1448, reader.dimen.w)

        assert.is_true(reader:onSwapRotation())
        assert.are.equal(0, cur_rot)
        assert.are.equal(1072, reader.dimen.w)

        assert.is_true(reader:onInvertRotation())
        assert.are.equal(2, cur_rot)

        -- MonoDialog on top of MangaReader swallows FullRefresh & all rotation events
        local dlg = ModalSheet.MonoDialog:new{
            title = "ModalGuard",
            message = "Top modal",
            buttons = { { Theme.MonoButton:new{ text = "OK" } } },
            screen = screen,
            ui_manager = makeFakeUIManager(),
        }
        local stack = { reader, dlg }
        local function dispatch(ev, arg)
            for i = #stack, 1, -1 do
                if type(stack[i][ev]) == "function" and stack[i][ev](stack[i], arg) then
                    return true
                end
            end
            return false
        end

        assert.is_true(dispatch("onFullRefresh"))
        assert.is_true(dispatch("onSetRotationMode", 1))
        assert.is_true(dispatch("onIterateRotation"))
        assert.is_true(dispatch("onSwapRotation"))
        assert.is_true(dispatch("onInvertRotation"))
        assert.are.equal(2, cur_rot)

        dlg:close()
        reader:onCloseWidget()
    end)

    it("R5: NativeEpubBridge:_resolveDeviceId delegates cleanly to OffloadClient.sanitizeDeviceId", function()
        local bridge = NativeEpubBridge.new({ device_id = "Kobo Aura ONE/../bad" })
        local clean1 = bridge:_resolveDeviceId({ device_id = "Kobo Clara..BW " }, nil)
        assert.are.equal("Kobo_Clara_BW", clean1)
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(clean1)))

        local clean2 = bridge:_resolveDeviceId(nil, nil)
        assert.are.equal("Kobo_Aura_ONE___bad", clean2)
        assert.is_nil(clean2:find("..", 1, true))
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(clean2)))

        local bridge_empty = NativeEpubBridge.new({
            storage = {
                loadConfig = function() return { auth = { device_id = "saved..id" } } end,
            },
        })
        assert.are.equal("saved_id", bridge_empty:_resolveDeviceId(nil, nil))
    end)
end)
