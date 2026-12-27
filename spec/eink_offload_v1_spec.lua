-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Offline unit & integration tests for server-side E-Ink offload v1 (contract v1.2)
-- and koreader.* 3-layer cloud settings sync.

local bit = require("bit")
local ok_lfs, lfs = pcall(require, "lfs")
if not ok_lfs then lfs = nil end

local ApiClient = require("api_client")
local Storage = require("storage")
local OffloadClient = require("reader.offload_client")
local PageSource = require("reader.page_source")
local ImagePipeline = require("reader.image_pipeline")
local QuadrantZoom = require("reader.quadrant_zoom")
local ReaderSettings = require("reader.reader_settings")
local StreamReader = require("reader.stream_reader")

local FIXTURE_DIR = "spec/fixtures/contracts/eink_offload"

-- Pure-LuaJIT SHA-256 (avoids shelling out while verifying golden fixture digests).
local SHA256_K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function sha256Hex(msg)
    local band, bxor, bnot, rshift, ror, tobit = bit.band, bit.bxor, bit.bnot, bit.rshift, bit.ror, bit.tobit
    local len = #msg
    local bit_len = len * 8
    local pad_len = (55 - (len % 64)) % 64
    local hi, lo = math.floor(bit_len / 4294967296), bit_len % 4294967296
    local padded = msg .. "\128" .. string.rep("\0", pad_len) .. string.char(
        math.floor(hi / 16777216) % 256, math.floor(hi / 65536) % 256, math.floor(hi / 256) % 256, hi % 256,
        math.floor(lo / 16777216) % 256, math.floor(lo / 65536) % 256, math.floor(lo / 256) % 256, lo % 256
    )
    local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
    local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    local w = {}
    for chunk = 1, #padded, 64 do
        for i = 0, 15 do
            local off = chunk + i * 4
            local b1, b2, b3, b4 = padded:byte(off, off + 3)
            w[i + 1] = tobit(((b1 * 256 + b2) * 256 + b3) * 256 + b4)
        end
        for i = 17, 64 do
            local w15, w2 = w[i - 15], w[i - 2]
            w[i] = tobit(w[i - 16] + bxor(ror(w15, 7), ror(w15, 18), rshift(w15, 3))
                + w[i - 7] + bxor(ror(w2, 17), ror(w2, 19), rshift(w2, 10)))
        end
        local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i = 1, 64 do
            local t1 = tobit(h + bxor(ror(e, 6), ror(e, 11), ror(e, 25))
                + bxor(band(e, f), band(bnot(e), g)) + SHA256_K[i] + w[i])
            local t2 = tobit(bxor(ror(a, 2), ror(a, 13), ror(a, 22))
                + bxor(band(a, b), band(a, c), band(b, c)))
            h, g, f, e = g, f, e, tobit(d + t1)
            d, c, b, a = c, b, a, tobit(t1 + t2)
        end
        h0, h1, h2, h3 = tobit(h0 + a), tobit(h1 + b), tobit(h2 + c), tobit(h3 + d)
        h4, h5, h6, h7 = tobit(h4 + e), tobit(h5 + f), tobit(h6 + g), tobit(h7 + h)
    end
    local function u32hex(v)
        return string.format("%08x", v < 0 and (v + 4294967296) or v)
    end
    return table.concat({ u32hex(h0), u32hex(h1), u32hex(h2), u32hex(h3),
        u32hex(h4), u32hex(h5), u32hex(h6), u32hex(h7) })
end

local function loadFixtureJson(filename)
    local path = FIXTURE_DIR .. "/" .. filename
    local fh = assert(io.open(path, "rb"), "missing fixture: " .. path)
    local raw = fh:read("*a")
    fh:close()
    local decoded, err = ApiClient._builtinJson.decode(raw)
    assert.is_nil(err, "failed to decode " .. filename .. ": " .. tostring(err))
    return decoded, raw
end

local function lookupDottedPath(tbl, dotted)
    local cur = tbl
    for seg in dotted:gmatch("[^%.]+") do
        if type(cur) ~= "table" then return nil end
        cur = cur[seg]
    end
    return cur
end

local function makeTempDir()
    local base = os.tmpname()
    os.remove(base)
    if lfs then assert(lfs.mkdir(base)) else os.execute("mkdir -p '" .. base .. "'") end
    return base
end

local function removeDirRecursive(path)
    if not path or path == "" or not lfs then return end
    local attr = lfs.attributes(path)
    if not attr then return end
    if attr.mode ~= "directory" then os.remove(path); return end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then removeDirRecursive(path .. "/" .. entry) end
    end
    lfs.rmdir(path)
end

local function makeMockApiClient(handler, extra_opts)
    local reqs, next_id = {}, 0
    local pool = {
        enqueue = function(_self, req, on_done)
            next_id = next_id + 1
            reqs[#reqs + 1] = req
            if handler then
                local res = handler(req, next_id, on_done)
                if type(res) == "table" and type(on_done) == "function" then on_done(res) end
            end
            return next_id
        end,
        cancel = function() return true end,
        closeAll = function() end,
    }
    local opts = {
        server_url = "https://manga.example.com",
        api_key = "test-key-contract",
        device_id = "kobo_libra_2",
        pool = pool,
    }
    if type(extra_opts) == "table" then
        for k, v in pairs(extra_opts) do opts[k] = v end
    end
    return ApiClient.new(opts), reqs, pool
end

local function makeJpegHeader(w, h)
    return "\255\216\255\192\0\11\8"
        .. string.char(math.floor(h / 256), h % 256, math.floor(w / 256), w % 256)
        .. "\1\1\17\0\255\217"
end

local function makeBufferTracker()
    local tracker = { live_count = 0 }
    function tracker.newBuffer(w, h, gray_fill)
        tracker.live_count = tracker.live_count + 1
        local fill = gray_fill or 128
        local buf = {
            w = w, h = h, bpp = 1, bbtype = 1, freed = false,
            scale_calls = 0, rotate_calls = 0, crop_calls = 0, data = {},
        }
        for i = 1, w * h do buf.data[i] = fill end
        function buf:getWidth() return self.w end
        function buf:getHeight() return self.h end
        function buf:getBpp() return 8 end
        function buf:getBytesPerPixel() return 1 end
        function buf:getType() return 1 end
        function buf:getPixel(x, y) return self.data[y * self.w + x + 1] or 0 end
        function buf:setPixel(x, y, v) self.data[y * self.w + x + 1] = v end
        function buf:getGray(x, y) return self:getPixel(x, y) end
        function buf:free()
            if not self.freed then
                self.freed = true
                tracker.live_count = tracker.live_count - 1
            end
        end
        function buf:copy(x, y, cw, ch)
            self.crop_calls = self.crop_calls + 1
            local dst = tracker.newBuffer(cw, ch, self:getPixel(x, y))
            for ry = 0, ch - 1 do
                for rx = 0, cw - 1 do dst:setPixel(rx, ry, self:getPixel(x + rx, y + ry)) end
            end
            return dst
        end
        function buf:scale(dw, dh)
            self.scale_calls = self.scale_calls + 1
            return tracker.newBuffer(dw, dh, self:getPixel(0, 0))
        end
        function buf:rotatedCopy(deg)
            self.rotate_calls = self.rotate_calls + 1
            local sample = self:getPixel(0, 0)
            if deg == 90 or deg == 270 then return tracker.newBuffer(self.h, self.w, sample) end
            return tracker.newBuffer(self.w, self.h, sample)
        end
        return buf
    end
    return tracker
end

-- ============================================================================
-- 1. Golden Manifest Integrity, SHA-256, Key Vectors & sanitizeDeviceId
-- ============================================================================

describe("eink_offload_v1 contract manifest & koreader.* key vectors", function()
    local manifest = loadFixtureJson("schema_manifest.json")

    it("verifies schema_manifest.json version 1.2, all 3 Golden JSON SHA-256 digests, and requiredFields", function()
        assert.are.equal("1.2", manifest.schemaVersion)
        assert.are.equal("v1.2", manifest.contractVersion)
        assert.are.equal(64, OffloadClient.DEVICE_ID_MAX_LEN)
        assert.are.same({ "auto", "crisp_bw", "balanced", "fast", "custom", "off" }, OffloadClient.MODES)

        local file_count = 0
        for fname, expected_sha in pairs(manifest.files) do
            file_count = file_count + 1
            local decoded, raw = loadFixtureJson(fname)
            assert.are.equal(expected_sha, sha256Hex(raw), "SHA-256 mismatch for " .. fname)
            local req_paths = manifest.requiredFields[fname]
            assert.is_table(req_paths)
            for i = 1, #req_paths do
                assert.is_not_nil(lookupDottedPath(decoded, req_paths[i]), fname .. " missing " .. req_paths[i])
            end
        end
        assert.are.equal(3, file_count)
    end)

    it("validates all 13 invalid + 5 valid koreader.* key vectors and sanitizeDeviceId rules", function()
        local invalid_vecs = manifest.koreaderSettings.keyVectors.invalid
        local valid_vecs = manifest.koreaderSettings.keyVectors.valid
        assert.are.equal(13, #invalid_vecs)
        assert.are.equal(5, #valid_vecs)

        for i = 1, #invalid_vecs do
            assert.is_false(OffloadClient.isValidClientSettingKey(invalid_vecs[i].key), invalid_vecs[i].name)
        end
        for i = 1, #valid_vecs do
            assert.is_true(OffloadClient.isValidClientSettingKey(valid_vecs[i].key), valid_vecs[i].name)
        end

        local id1, gen1 = OffloadClient.sanitizeDeviceId("Kobo Aura ONE")
        assert.are.equal("Kobo_Aura_ONE", id1)
        assert.is_false(gen1)
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(id1)))

        local id2, gen2 = OffloadClient.sanitizeDeviceId("a..b")
        assert.are.equal("a_b", id2)
        assert.is_false(gen2)
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(id2)))

        local id3 = OffloadClient.sanitizeDeviceId("a...b/c..d")
        assert.is_nil(id3:find("..", 1, true))
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(id3)))

        local id_persisted, gen_p = OffloadClient.sanitizeDeviceId("  ...  ", "saved..device")
        assert.are.equal("saved_device", id_persisted)
        assert.is_false(gen_p)

        local id_gen, gen_flag = OffloadClient.sanitizeDeviceId("", nil)
        assert.is_true(gen_flag)
        assert.are.equal(16, #id_gen)
        assert.is_truthy(id_gen:match("^[0-9a-f]+$"))
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(id_gen)))

        local id_trunc = OffloadClient.sanitizeDeviceId(string.rep("x", 63) .. ".tail")
        assert.are.equal(string.rep("x", 63), id_trunc)
        assert.is_true(OffloadClient.isValidClientSettingKey(ApiClient.deviceKey(id_trunc)))
    end)

    it("strips all forbiddenLocalOnlyFields + remote_control_enabled and persists generated device_id", function()
        local forbidden = manifest.koreaderSettings.forbiddenLocalOnlyFields
        local src = {
            reading_mode = "default_rtl",
            remote_control_enabled = true,
            nested = {
                auto_crop = true,
                remote_control_enabled = true,
                deep = { proxy_password = "pw", api_key = "key", keep_me = 42 },
            },
        }
        for i = 1, #forbidden do
            src[forbidden[i]] = "v_" .. i
            src.nested[forbidden[i]] = "nv_" .. i
        end

        local cleaned = OffloadClient.stripLocalOnlyFields(src)
        assert.is_not_nil(src.api_key)
        assert.are.equal("default_rtl", cleaned.reading_mode)
        assert.are.equal(42, cleaned.nested.deep.keep_me)
        assert.is_nil(cleaned.remote_control_enabled)
        assert.is_nil(cleaned.nested.remote_control_enabled)
        assert.is_nil(cleaned.nested.deep.proxy_password)
        assert.is_nil(cleaned.nested.deep.api_key)
        for i = 1, #forbidden do
            assert.is_nil(cleaned[forbidden[i]], forbidden[i])
            assert.is_nil(cleaned.nested[forbidden[i]], "nested." .. forbidden[i])
        end

        -- ReaderSettings integration: empty device_id -> 16-hex persisted into cfg.auth.device_id,
        -- theme_mode enum, server_offload normalization & flushSyncNow stripping.
        local tmp_dir = makeTempDir()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local patched_bodies = {}
        local client = makeMockApiClient(function(req)
            if req.method == "PATCH" then
                patched_bodies[#patched_bodies + 1] = ApiClient._builtinJson.decode(req.body)
            end
            return { ok = true, status = 204, body = "" }
        end, { device_id = "" })
        local noop_sched = { scheduleIn = function() end, unschedule = function() end }

        local rs = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            api_client = client,
            device = { model = "unknown" },
            scheduler = noop_sched,
            rand_hex_fn = function() return "a1b2c3d4e5f60718" end,
        })
        assert.are.equal("a1b2c3d4e5f60718", rs.device_id)
        assert.are.equal("a1b2c3d4e5f60718", Storage.loadConfig(storage_opts).auth.device_id)

        local rs2 = ReaderSettings.new({
            storage = Storage,
            storage_opts = storage_opts,
            device = { model = "unknown" },
            scheduler = noop_sched,
            rand_hex_fn = function() return "ffffffffffffffff" end,
        })
        assert.are.equal("a1b2c3d4e5f60718", rs2.device_id)

        local eff_def = rs:getEffective("ser-1")
        assert.are.equal("follow_host", eff_def.theme_mode)
        assert.are.same({
            mode = "auto",
            anti_moire = "auto",
            dither = "floyd16",
            sharpen = "standard",
            anti_rainbow = false,
            custom = {},
        }, eff_def.server_offload)
        assert.is_false(rs:setSetting("device", nil, "theme_mode", "sepia"))
        assert.is_true(rs:setSetting("series", "ser-1", "theme_mode", "dark"))
        assert.is_nil(rs.cfg.series["ser-1"])
        assert.are.equal("dark", rs:getEffective("ser-1").theme_mode)
        assert.is_true(rs:setSetting("device", nil, "server_offload", { mode = "balanced", anti_rainbow = true }))
        assert.are.same({
            mode = "balanced",
            anti_moire = "auto",
            dither = "floyd16",
            sharpen = "standard",
            anti_rainbow = true,
            custom = {},
        }, rs:getEffective("ser-1").server_offload)

        rs.cfg.global.api_key = "leaked-key"
        rs.cfg.global.remote_control_enabled = true
        rs.cfg.devices[rs.device_id].device_prefs.proxy_url = "http://127.0.0.1:8888"
        rs.cfg.devices[rs.device_id].device_prefs.proxy_password = "pw"
        rs.cfg.devices[rs.device_id].device_prefs.insecure_tls = true
        rs.cfg.devices[rs.device_id].device_prefs.remote_control_enabled = true
        rs:setSetting("global", nil, "auto_crop", false)
        rs:setSetting("series", "ser-2", "invert_colors", true)
        rs.cfg.series["ser-2"].proxy_mode = "manual"
        rs:flushSyncNow()

        local last_patch = patched_bodies[#patched_bodies]
        assert.is_table(last_patch)
        local g_blob = ApiClient._builtinJson.decode(last_patch["koreader.reader.global"].value)
        local d_blob = ApiClient._builtinJson.decode(last_patch["koreader.device.a1b2c3d4e5f60718"].value)
        local s_blob = ApiClient._builtinJson.decode(last_patch["koreader.reader.series.ser-2"].value)
        assert.is_nil(g_blob.api_key)
        assert.is_nil(g_blob.remote_control_enabled)
        assert.is_nil(d_blob.device_prefs.proxy_url)
        assert.is_nil(d_blob.device_prefs.proxy_password)
        assert.is_nil(d_blob.device_prefs.insecure_tls)
        assert.is_nil(d_blob.device_prefs.remote_control_enabled)
        assert.are.equal("dark", d_blob.device_prefs.theme_mode)
        assert.is_nil(s_blob.proxy_mode)

        removeDirRecursive(tmp_dir)
    end)
end)

-- ============================================================================
-- 2. auth_status_capabilities.golden.json (All 4 Scenarios)
-- ============================================================================

describe("auth_status_capabilities.golden.json parsing", function()
    local auth_golden = loadFixtureJson("auth_status_capabilities.golden.json")

    it("parses all 4 golden auth/status scenarios via OffloadClient and ApiClient:checkAuthStatus", function()
        local c1 = OffloadClient.parseCapabilities(auth_golden.authenticatedApiKey.capabilities)
        assert.is_true(c1.koreader_settings)
        assert.is_true(c1.offload_enabled)
        assert.are.equal(3200, c1.max_edge)
        assert.are.equal(40000000, c1.max_pixels)
        assert.are.same({ "balanced", "crisp_bw", "fast", "custom" }, c1.presets)
        assert.is_true(c1.ops_set.crop and c1.ops_set.subrect and c1.ops_set.anti_rainbow and c1.ops_set.dither)

        local c2 = OffloadClient.parseCapabilities(auth_golden.authenticatedSession.capabilities)
        assert.is_true(c2.koreader_settings)
        assert.is_true(c2.offload_enabled)

        local c3 = OffloadClient.parseCapabilities(auth_golden.authenticatedOffloadDisabled.capabilities)
        assert.is_true(c3.koreader_settings)
        assert.is_false(c3.offload_enabled)

        local unauth = auth_golden.unauthenticated
        assert.is_false(unauth.authenticated)
        for i = 1, #unauth.forbiddenFields do
            assert.is_nil(unauth[unauth.forbiddenFields[i]])
        end
        local c4 = OffloadClient.parseCapabilities(unauth.capabilities)
        assert.is_false(c4.koreader_settings)
        assert.is_false(c4.offload_enabled)

        local client = makeMockApiClient(function()
            return { ok = true, status = 200, headers = {},
                body = ApiClient._builtinJson.encode(auth_golden.authenticatedApiKey) }
        end)
        local got_ok, got_data
        client:checkAuthStatus(function(ok, data) got_ok, got_data = ok, data end)
        assert.is_true(got_ok)
        assert.is_true(got_data.authenticated)
        assert.is_true(client.parsed_capabilities.koreader_settings)
        assert.is_true(client.parsed_capabilities.offload_enabled)
    end)
end)

-- ============================================================================
-- 3. offload_presets_and_query.golden.json (4 Presets, 6 Cases, Q2A, §5.3, §3.2)
-- ============================================================================

describe("offload_presets_and_query.golden.json plan building & header parsing", function()
    local pq_golden = loadFixtureJson("offload_presets_and_query.golden.json")
    local auth_golden = loadFixtureJson("auth_status_capabilities.golden.json")
    local caps_on = OffloadClient.parseCapabilities(auth_golden.authenticatedApiKey.capabilities)
    local caps_off = OffloadClient.parseCapabilities(auth_golden.authenticatedOffloadDisabled.capabilities)

    it("covers all 4 presets, Q2A mono/color auto, §5.3 levels guard, §3.2 rotate w/h, and night_mode decoupling", function()
        for preset_name in pairs(pq_golden.presets) do
            local p = OffloadClient.buildSlotOffloadPlan(
                { kind = "single" }, { page = 1 },
                { server_offload = { mode = preset_name }, auto_crop = true, scale_type = "fit_screen" },
                { capabilities = caps_on, screen_w = 1264, screen_h = 1680 }
            )
            assert.is_true(p.enabled)
            assert.are.equal(preset_name, p.preset)
            assert.are.equal(preset_name, p.query.eink_preset)
        end

        assert.is_false(OffloadClient.buildSlotOffloadPlan({}, { page = 1 }, {}, { capabilities = caps_off }).enabled)
        assert.is_false(OffloadClient.buildSlotOffloadPlan(
            {}, { page = 1 }, { server_offload = { mode = "off" } }, { capabilities = caps_on }
        ).enabled)
        assert.is_false(OffloadClient.buildSlotOffloadPlan({}, { page = 1, raw = true }, {}, { capabilities = caps_on }).enabled)
        assert.is_false(OffloadClient.buildSlotOffloadPlan(
            {}, { page = 1 }, {}, { capabilities = caps_on, force_transcode = true }
        ).enabled)

        -- Q2A mono -> crisp_bw (gray=1), §5.3 level_enabled=false MUST NOT send levels.
        local p_mono = OffloadClient.buildSlotOffloadPlan(
            { kind = "split", half_side = "left" }, { page = 1 },
            {
                server_offload = { mode = "auto", anti_rainbow = true },
                auto_crop = true, level_enabled = false,
                level_black = 12, level_white = 88, level_center = 46,
                invert_colors = false, scale_type = "fit_screen",
            },
            { capabilities = caps_on, screen_w = 180, screen_h = 200, is_color_screen = false }
        )
        assert.are.equal("crisp_bw", p_mono.preset)
        assert.are.equal(1, p_mono.query.gray)
        assert.is_nil(p_mono.query.anti_rainbow)
        assert.are.equal("left", p_mono.query.part)
        assert.are.equal(1, p_mono.query.crop)
        assert.are.equal(180, p_mono.query.w)
        assert.are.equal(200, p_mono.query.h)
        assert.are.equal("contain", p_mono.query.fit)
        assert.is_true(p_mono.is_sliced)
        assert.is_nil(p_mono.query.levels)
        assert.is_nil(p_mono.query.invert)

        -- Q2A color -> balanced (gray=0 + anti_rainbow=1); level_enabled=true -> levels=12,88,46.
        local p_color = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 2 },
            {
                server_offload = { mode = "auto", anti_rainbow = true },
                grayscale_mode = false, auto_crop = true,
                level_enabled = true, level_black = 12, level_white = 88, level_center = 46,
                scale_type = "fit_width",
            },
            { capabilities = caps_on, screen_w = 140, screen_h = 200, is_color_screen = true }
        )
        assert.are.equal("balanced", p_color.preset)
        assert.are.equal(0, p_color.query.gray)
        assert.are.equal(1, p_color.query.anti_rainbow)
        assert.are.equal("width", p_color.query.fit)
        assert.are.equal("12,88,46", p_color.query.levels)
        assert.is_false(p_color.is_sliced)

        -- §3.2 rotate=90 MUST NOT swap physical viewport w/h.
        local p_rot = OffloadClient.buildSlotOffloadPlan(
            { kind = "split", half_side = "right" }, { page = 3 },
            { server_offload = { mode = "balanced" }, auto_crop = true, scale_type = "fit_height" },
            { capabilities = caps_on, screen_w = 200, screen_h = 180, rotate_deg = 90 }
        )
        assert.are.equal(90, p_rot.query.rotate)
        assert.are.equal(200, p_rot.query.w)
        assert.are.equal(180, p_rot.query.h)
        assert.are.equal("height", p_rot.query.fit)
        assert.are.equal("right", p_rot.query.part)

        -- Dual halves screen_w; strip emits subrect and omits part; night_mode decoupled from invert.
        local p_dual = OffloadClient.buildSlotOffloadPlan(
            { kind = "dual" }, { page = 4 }, { scale_type = "original", auto_crop = false },
            { capabilities = caps_on, screen_w = 1872, screen_h = 1404 }
        )
        assert.are.equal(936, p_dual.query.w)
        assert.are.equal(1404, p_dual.query.h)
        assert.are.equal("original", p_dual.query.fit)
        assert.are.equal(0, p_dual.query.crop)

        local p_strip = OffloadClient.buildSlotOffloadPlan(
            { kind = "strip" }, { page = 5, strip_y_ratio = 0.25, strip_h_ratio = 0.5 },
            { server_offload = { mode = "balanced" }, auto_crop = true },
            { capabilities = caps_on, screen_w = 1200, screen_h = 1600 }
        )
        assert.are.equal("0.000000,0.250000,1.000000,0.500000", p_strip.query.subrect)
        assert.is_nil(p_strip.query.part)
        assert.is_true(p_strip.is_sliced)

        local saved_dev = package.loaded["device"]
        package.loaded["device"] = { screen = { night_mode = true } }
        local p_n_off = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 6 }, { invert_colors = false },
            { capabilities = caps_on, screen_w = 1000, screen_h = 1400 }
        )
        local p_n_on = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 6 }, { invert_colors = true },
            { capabilities = caps_on, screen_w = 1000, screen_h = 1400 }
        )
        package.loaded["device"] = saved_dev
        assert.is_nil(p_n_off.query.invert)
        assert.are.equal(1, p_n_on.query.invert)

        -- ApiClient:buildPageRequest omits convert=jpeg & low_bw when offload enabled; /raw bypasses offload.
        local client = makeMockApiClient()
        local req = client:buildPageRequest("bk-10", { page = 1 }, { offload_plan = p_mono, bypass_low_bw = true })
        assert.is_truthy(req.url:find("/opds/v1.2/books/bk-10/pages/1?zero_based=false&updateProgress=false&", 1, true))
        assert.is_truthy(req.url:find("eink=1", 1, true))
        assert.is_truthy(req.url:find("eink_preset=crisp_bw", 1, true))
        assert.is_nil(req.url:find("convert=", 1, true))
        assert.is_nil(req.url:find("low_bw=", 1, true))
        assert.are.same({ cropped = false, rotated = false, filtered = false, fitted = false, dithered = false },
            req.applied_ops)

        local req_raw = client:buildPageRequest("bk-10", { page = 1, raw = true }, { offload_plan = p_mono })
        assert.are.equal("https://manga.example.com/api/v1/books/bk-10/pages/1/raw", req_raw.url)
    end)

    it("parses all 7 golden offload_presets_and_query response header sets case-insensitively", function()
        assert.are.equal(7, #pq_golden.cases)
        local all_tokens = { "cropped", "rotated", "filtered", "fitted", "dithered" }
        for i = 1, #pq_golden.cases do
            local tc = pq_golden.cases[i]
            local hdrs = {}
            for k, v in pairs(tc.expectedHeaders) do
                hdrs[(i % 2 == 1) and string.lower(k) or k] = v
            end
            local parsed = OffloadClient.parseResponseHeaders(hdrs)
            assert.is_false(parsed.fallback, tc.name)
            assert.are.equal(tc.expectedHeaders["X-MA-Offload-Preset"], parsed.offload_preset, tc.name)
            local ow, oh = tc.expectedHeaders["X-MA-Orig-Size"]:match("^(%d+)x(%d+)$")
            assert.are.same({ w = tonumber(ow), h = tonumber(oh) }, parsed.orig_size, tc.name)
            local outw, outh = tc.expectedHeaders["X-MA-Out-Size"]:match("^(%d+)x(%d+)$")
            assert.are.same({ w = tonumber(outw), h = tonumber(outh) }, parsed.out_size, tc.name)
            local cx, cy, cw, ch = tc.expectedHeaders["X-MA-Crop-Rect"]:match("^(%d+),(%d+),(%d+),(%d+)$")
            assert.are.same({ x = tonumber(cx), y = tonumber(cy), w = tonumber(cw), h = tonumber(ch) },
                parsed.crop_rect, tc.name)
            local expected_set = {}
            for tok in tc.expectedHeaders["X-MA-Applied-Ops"]:gmatch("[^,]+") do expected_set[tok] = true end
            for t = 1, #all_tokens do
                local tok = all_tokens[t]
                assert.are.equal(expected_set[tok] == true, parsed.applied_ops[tok], tc.name .. ":" .. tok)
            end
        end
    end)
end)

-- ============================================================================
-- 4. offload_fallback_headers.golden.json (All 6 Cases + RemotePageSource)
-- ============================================================================

describe("offload_fallback_headers.golden.json & RemotePageSource fallback handling", function()
    local fb_golden = loadFixtureJson("offload_fallback_headers.golden.json")
    local auth_golden = loadFixtureJson("auth_status_capabilities.golden.json")
    local caps_on = OffloadClient.parseCapabilities(auth_golden.authenticatedApiKey.capabilities)

    it("clears all 5 applied_ops flags on all 6 fallback cases and hands off 100% to local ImagePipeline", function()
        assert.are.equal(6, #fb_golden.cases)
        local plan = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 }, { auto_crop = true },
            { capabilities = caps_on, screen_w = 400, screen_h = 600 }
        )
        local jpeg_bytes = makeJpegHeader(200, 300)

        for i = 1, #fb_golden.cases do
            local tc = fb_golden.cases[i]
            local client = makeMockApiClient(function()
                return { ok = true, status = tc.expectedStatus, headers = tc.requiredHeaders, body = jpeg_bytes }
            end)
            local src = PageSource.RemotePageSource.new(client)
            local got_ok, got_bytes, got_meta
            src:fetchSlotBytes("bk-fb", { page = 1 }, { offload_plan = plan }, function(ok, bytes, meta)
                got_ok, got_bytes, got_meta = ok, bytes, meta
            end)
            assert.is_true(got_ok, tc.name)
            assert.are.equal(jpeg_bytes, got_bytes, tc.name)
            assert.is_true(got_meta.offload_fallback, tc.name)
            assert.are.same({ cropped = false, rotated = false, filtered = false, fitted = false, dithered = false },
                got_meta.applied_ops, tc.name)

            local tracker = makeBufferTracker()
            local bb, dmeta, derr = ImagePipeline.decodeAndTransform(got_bytes, {
                max_w = 400, max_h = 600, want_color = false, auto_crop = false,
                levels = "clean_contrast", rotate_deg = 90, applied_ops = got_meta.applied_ops,
                _decoders = {
                    jpeg = function() return tracker.newBuffer(200, 300, 128), { orig_w = 200, orig_h = 300 } end,
                },
            })
            assert.is_nil(derr, tc.name)
            assert.is_false(dmeta.skipped_ops.crop, tc.name)
            assert.is_false(dmeta.skipped_ops.rotate, tc.name)
            assert.is_false(dmeta.skipped_ops.filter, tc.name)
            assert.is_false(dmeta.skipped_ops.fit, tc.name)
            assert.are.not_equal(128, bb:getGray(10, 10), tc.name)
            bb:free()
            assert.are.equal(0, tracker.live_count, tc.name)
        end
    end)

    it("skips low_bw retry when eink=1 succeeds without fallback, and retries once with low_bw=0 on fallback", function()
        local plan = OffloadClient.buildSlotOffloadPlan(
            { kind = "single" }, { page = 1 }, {}, { capabilities = caps_on, screen_w = 800, screen_h = 1200 }
        )

        local client1, reqs1 = makeMockApiClient(function()
            return {
                ok = true, status = 200, body = "OFFLOAD_OK",
                headers = { ["X-MA-Applied-Ops"] = "cropped,filtered,fitted", ["X-FK115-Low-Bandwidth"] = "1" },
            }
        end)
        local ok1, b1, m1
        PageSource.RemotePageSource.new(client1):fetchSlotBytes("bk-1", { page = 1 }, {
            offload_plan = plan, prefer_high_res = true, bypass_low_bw = true,
        }, function(ok, bytes, meta) ok1, b1, m1 = ok, bytes, meta end)
        assert.is_true(ok1)
        assert.are.equal("OFFLOAD_OK", b1)
        assert.are.equal(1, #reqs1)
        assert.is_false(m1.retried_high_res)
        assert.is_true(m1.applied_ops.cropped)

        local client2, reqs2 = makeMockApiClient(function(req)
            if req.url:find("low_bw=0", 1, true) then
                return { ok = true, status = 200, headers = {}, body = "FALLBACK_HIRES" }
            end
            return {
                ok = true, status = 200, body = "FALLBACK_LOWBW",
                headers = {
                    ["X-MA-Applied-Ops"] = "none",
                    ["X-MA-Offload-Fallback"] = "1",
                    ["X-FK115-Low-Bandwidth"] = "1",
                },
            }
        end)
        local ok2, b2, m2
        PageSource.RemotePageSource.new(client2):fetchSlotBytes("bk-1", { page = 1 }, {
            offload_plan = plan, prefer_high_res = true, bypass_low_bw = true,
        }, function(ok, bytes, meta) ok2, b2, m2 = ok, bytes, meta end)
        assert.is_true(ok2)
        assert.are.equal("FALLBACK_HIRES", b2)
        assert.are.equal(2, #reqs2)
        assert.is_truthy(reqs2[1].url:find("eink=1", 1, true))
        assert.is_truthy(reqs2[2].url:find("low_bw=0", 1, true))
        assert.is_nil(reqs2[2].url:find("eink=1", 1, true))
        assert.is_true(m2.retried_high_res)
    end)
end)

-- ============================================================================
-- 5. P0 ImagePipeline Anti-Double-Split / Anti-Double-Rotate + QuadrantZoom
-- ============================================================================

describe("P0 ImagePipeline anti-double-split & anti-double-rotate with QuadrantZoom /raw", function()
    it("short-circuits region promotion, half_rect, crop_rect, and rotate while preserving X-MA-Crop-Rect", function()
        local tracker = makeBufferTracker()
        -- Golden `landscape_rotate_90`: Orig 240x120, Crop 140,10,90,100, Out 200x180, rotate=90.
        local captured_dec_opts, src_bb
        local bb, meta, err = ImagePipeline.decodeAndTransform(makeJpegHeader(200, 180), {
            max_w = 200, max_h = 180, want_color = false, auto_crop = true,
            half_rect = { x = 0.5, y = 0.0, w = 0.5, h = 1.0, normalized = true },
            crop_rect = { x = 0.0, y = 0.25, w = 1.0, h = 0.5, normalized = true },
            rotate_deg = 90, levels = "clean_contrast",
            applied_ops = { cropped = true, rotated = true, filtered = true, fitted = true, dithered = false },
            server_orig_size = { w = 240, h = 120 },
            server_orig_crop_rect = { x = 140, y = 10, w = 90, h = 100 },
            _decoders = {
                jpeg = function(_bytes, d_opts)
                    captured_dec_opts = d_opts
                    src_bb = tracker.newBuffer(200, 180, 120)
                    return src_bb, { orig_w = 200, orig_h = 180, decoder = "mock-jpeg" }
                end,
            },
        })

        assert.is_nil(err)
        assert.is_nil(captured_dec_opts.region)
        assert.is_true(captured_dec_opts.skip_scale)
        assert.are.equal(0, src_bb.crop_calls)
        assert.are.equal(0, src_bb.scale_calls)
        assert.are.equal(0, src_bb.rotate_calls)
        assert.are.equal(200, bb:getWidth())
        assert.are.equal(180, bb:getHeight())
        assert.are.equal(120, bb:getGray(10, 10))
        assert.are.equal(240, meta.orig_w)
        assert.are.equal(120, meta.orig_h)
        assert.are.same({ x = 140, y = 10, w = 90, h = 100 }, meta.orig_crop_rect)
        assert.are.equal(90, meta.rotate_deg)
        assert.is_true(meta.skipped_ops.crop and meta.skipped_ops.rotate
            and meta.skipped_ops.filter and meta.skipped_ops.fit)

        -- QuadrantZoom.mapViewportToRawRegion accurately inverts rotate=90 back into X-MA-Crop-Rect.
        assert.are.same({ x = 140, y = 10, w = 90, h = 100 }, QuadrantZoom.mapViewportToRawRegion(
            { x = 0, y = 0, w = 200, h = 180 }, 200, 180, 240, 120, { source_meta = meta }
        ))
        assert.are.same({ x = 185, y = 10, w = 45, h = 50 }, QuadrantZoom.mapViewportToRawRegion(
            { x = 0, y = 0, w = 100, h = 90 }, 200, 180, 240, 120, { source_meta = meta }
        ))

        bb:free()
        assert.are.equal(0, tracker.live_count)
    end)
end)

-- ============================================================================
-- 6. ApiClient 400 Non-Circuit-Breaker, Proxy Seam & ReaderSessionIO
-- ============================================================================

describe("ApiClient capable-server 400 guard & ReaderSessionIO offload integration", function()
    local auth_golden = loadFixtureJson("auth_status_capabilities.golden.json")

    it("keeps cloud_settings_supported active on single-key 400 when koreader_settings == true", function()
        local client, reqs, pool = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return { ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode(auth_golden.authenticatedApiKey) }
            elseif req.body and req.body:find("bad_key", 1, true) then
                return { ok = false, status = 400, headers = {}, body = "{\"error\":\"bad key\"}" }
            end
            return { ok = true, status = 204, headers = {}, body = "" }
        end)

        -- Proxy forwarding seam tolerates missing pool.setProxyConfig and forwards when present.
        client:applyAuthConfig({ proxy_mode = "manual", proxy_url = "http://127.0.0.1:8080" })
        local forwarded_proxy = nil
        pool.setProxyConfig = function(_self, pcfg) forwarded_proxy = pcfg end
        client:setProxyConfig({ mode = "manual", url = "socks5://127.0.0.1:1080" })
        assert.are.equal("socks5://127.0.0.1:1080", forwarded_proxy.url)

        client:checkAuthStatus(function() end)
        assert.is_true(client.server_capabilities.koreader_settings)

        local p1_ok, p2_ok, d1_ok
        client:patchClientSettings({ ["koreader.device.bad_key"] = { value = "{}" } }, function(ok) p1_ok = ok end)
        assert.is_false(p1_ok)
        assert.is_true(client.cloud_settings_supported)

        client:patchClientSettings({ [ApiClient.KEY_GLOBAL] = { value = "{\"auto_crop\":true}" } }, function(ok) p2_ok = ok end)
        assert.is_true(p2_ok)

        client:deleteClientSettings({ "koreader.device.bad_key" }, function(ok) d1_ok = ok end)
        assert.is_false(d1_ok)
        assert.is_true(client.cloud_settings_supported)
        assert.are.equal(4, #reqs)
    end)

    it("isolates slot raw_cache, disables sibling stash, skips sliced cover bytes, and probes via X-MA-Orig-Size", function()
        local fetched_urls = {}
        local client = makeMockApiClient(function(req)
            if req.url:find("/admin/api/auth/status", 1, true) then
                return { ok = true, status = 200, headers = {},
                    body = ApiClient._builtinJson.encode(auth_golden.authenticatedApiKey) }
            elseif req.url:find("/api/v1/books/bk%-split/pages$", 1, false) then
                return { ok = true, status = 200, headers = {}, body = "[{\"number\":1,\"width\":2400,\"height\":1600}]" }
            elseif req.url:find("/api/v1/books/bk%-lazy/pages$", 1, false) then
                return { ok = true, status = 200, headers = {}, body = "[{\"number\":1,\"width\":0,\"height\":0}]" }
            elseif req.url:find("/page%-favorites$", 1, false) then
                return { ok = true, status = 200, headers = {}, body = "{\"items\":[]}" }
            end
            fetched_urls[#fetched_urls + 1] = req.url
            if req.url:find("part=right", 1, true) then
                return {
                    ok = true, status = 200, body = makeJpegHeader(1200, 1600),
                    headers = {
                        ["X-MA-Applied-Ops"] = "cropped,filtered,fitted",
                        ["X-MA-Orig-Size"] = "2400x1600",
                        ["X-MA-Crop-Rect"] = "1200,0,1200,1600",
                        ["X-MA-Out-Size"] = "1200x1600",
                    },
                }
            elseif req.url:find("part=left", 1, true) then
                return {
                    ok = true, status = 200, body = makeJpegHeader(1200, 1600),
                    headers = {
                        ["X-MA-Applied-Ops"] = "cropped,filtered,fitted",
                        ["X-MA-Orig-Size"] = "2400x1600",
                        ["X-MA-Crop-Rect"] = "0,0,1200,1600",
                        ["X-MA-Out-Size"] = "1200x1600",
                    },
                }
            end
            return {
                ok = true, status = 200, body = makeJpegHeader(900, 600),
                headers = {
                    ["X-MA-Applied-Ops"] = "filtered,fitted",
                    ["X-MA-Orig-Size"] = "2400x1600",
                    ["X-MA-Out-Size"] = "900x600",
                },
            }
        end)
        client:checkAuthStatus(function() end)

        local tracker = makeBufferTracker()
        local decode_calls = {}
        local fake_pipeline = {
            sniffFormat = ImagePipeline.sniffFormat,
            probeDimensions = ImagePipeline.probeDimensions,
            decodeAndTransform = function(bytes, dec_opts)
                decode_calls[#decode_calls + 1] = dec_opts
                local w, h = ImagePipeline.probeDimensions(bytes)
                local bb = tracker.newBuffer(w or 100, h or 100, 128)
                return bb, {
                    orig_w = (dec_opts.server_orig_size and dec_opts.server_orig_size.w) or w or 100,
                    orig_h = (dec_opts.server_orig_size and dec_opts.server_orig_size.h) or h or 100,
                    orig_crop_rect = dec_opts.server_orig_crop_rect,
                    out_w = w or 100, out_h = h or 100, rotate_deg = dec_opts.rotate_deg or 0,
                }, nil
            end,
        }
        local eff_split = {
            reading_mode = "default_rtl", dual_page_mode = "off", split_wide_pages = true,
            auto_crop = true, keep_wifi_alive = false, lockscreen_manga_cover = true,
            server_offload = { mode = "auto", anti_rainbow = false, custom = {} },
        }
        local mock_rs = {
            getEffective = function() return eff_split end,
            getRenderProfileGen = function() return 1 end,
        }
        local cover_sync_calls = {}
        local fake_plugin = {
            updateActiveScreensaverCover = function(_self, opts)
                cover_sync_calls[#cover_sync_calls + 1] = opts
                return "/tmp/cover.jpg"
            end,
        }
        local fake_ui = { setDirty = function() end, scheduleIn = function() end, unschedule = function() end }

        -- 1. Known wide split page 1: distinct raw_cache keys, allow_sibling=false, sliced page-1 cover uses full thumb.
        local reader1 = StreamReader.new({
            book = { id = "bk-split", title = "SplitTest" },
            api_client = client,
            page_source = PageSource.RemotePageSource.new(client),
            image_pipeline = fake_pipeline,
            reader_settings = mock_rs,
            plugin = fake_plugin,
            ui_manager = fake_ui,
            screen = { w = 1200, h = 1600, dpi = 300 },
            ram_mb = 512,
        })
        reader1:open()
        assert.are.equal(2, #reader1.slots)
        assert.are.equal("split", reader1.slots[1].kind)
        assert.are.equal(1, #decode_calls)
        assert.are.equal(2, #fetched_urls)
        assert.is_truthy(fetched_urls[1]:find("part=right", 1, true))
        assert.is_truthy(fetched_urls[2]:find("part=left", 1, true))
        local raw_key_count = 0
        for _k in pairs(reader1.raw_cache) do raw_key_count = raw_key_count + 1 end
        assert.are.equal(2, raw_key_count)
        assert.are.equal(1, #cover_sync_calls)
        assert.is_nil(cover_sync_calls[1].bytes)
        -- Even when cover was not yet synced, sliced page 1 triggers standard full-book thumbnail without sliced bytes.
        reader1._screensaver_synced_book_id = nil
        local sliced_plan = reader1:_buildRenderProfile(reader1.slots[1], "interactive", 1, reader1.slots[1].items[1]).offload_plan
        assert.is_true(sliced_plan.is_sliced)
        assert.is_true(reader1:_decodeAndStashItem(
            "bk-split", reader1.slots[1], reader1.slots[1].items[1], makeJpegHeader(1200, 1600), {}, 1, {}, sliced_plan
        ))
        assert.are.equal(2, #cover_sync_calls)
        assert.is_nil(cover_sync_calls[2].bytes)
        reader1:onCloseWidget()

        -- 2. Lazy probe (width=0, height=0) prioritizes X-MA-Orig-Size 2400x1600 over fitted output 900x600.
        fetched_urls = {}
        local reader2 = StreamReader.new({
            book = { id = "bk-lazy", title = "LazyOrigSize" },
            api_client = client,
            page_source = PageSource.RemotePageSource.new(client),
            image_pipeline = fake_pipeline,
            reader_settings = mock_rs,
            ui_manager = fake_ui,
            screen = { w = 1200, h = 1600, dpi = 300 },
            ram_mb = 512,
        })
        reader2:open()
        assert.are.equal(2, #reader2.slots)
        assert.are.equal("split", reader2:getCurrentSlot().kind)
        assert.are.equal(2400, reader2.manifest.pages[1].width)
        assert.are.equal(1600, reader2.manifest.pages[1].height)
        assert.is_nil(fetched_urls[1]:find("part=", 1, true))
        assert.is_truthy(fetched_urls[2]:find("part=right", 1, true))
        reader2:onCloseWidget()
        assert.are.equal(0, tracker.live_count)
    end)

    it("refetches once with rotate=90|270 after lazy-probing a 0x0 wide page under eink_offload_v1 without looping", function()
        for _, tc in ipairs({
            { reverse_180 = false, expected_rot = "rotate=90" },
            { reverse_180 = true, expected_rot = "rotate=270" },
        }) do
            local fetched_urls = {}
            local client = makeMockApiClient(function(req)
                if req.url:find("/admin/api/auth/status", 1, true) then
                    return { ok = true, status = 200, headers = {},
                        body = ApiClient._builtinJson.encode(auth_golden.authenticatedApiKey) }
                elseif req.url:find("/api/v1/books/bk%-cold%-rot/pages$", 1, false) then
                    return { ok = true, status = 200, headers = {}, body = "[{\"number\":1,\"width\":0,\"height\":0}]" }
                elseif req.url:find("/page%-favorites$", 1, false) then
                    return { ok = true, status = 200, headers = {}, body = "{\"items\":[]}" }
                end
                fetched_urls[#fetched_urls + 1] = req.url
                if req.url:find("rotate=90", 1, true) or req.url:find("rotate=270", 1, true) then
                    return {
                        ok = true, status = 200, body = makeJpegHeader(1200, 1600),
                        headers = {
                            ["X-MA-Applied-Ops"] = "cropped,rotated,filtered,fitted",
                            ["X-MA-Orig-Size"] = "2400x1600",
                            ["X-MA-Out-Size"] = "1200x1600",
                        },
                    }
                end
                return {
                    ok = true, status = 200, body = makeJpegHeader(1200, 800),
                    headers = {
                        ["X-MA-Applied-Ops"] = "cropped,filtered,fitted",
                        ["X-MA-Orig-Size"] = "2400x1600",
                        ["X-MA-Out-Size"] = "1200x800",
                    },
                }
            end)
            client:checkAuthStatus(function() end)

            local tracker = makeBufferTracker()
            local decode_calls = {}
            local fake_pipeline = {
                sniffFormat = ImagePipeline.sniffFormat,
                probeDimensions = ImagePipeline.probeDimensions,
                decodeAndTransform = function(bytes, dec_opts)
                    decode_calls[#decode_calls + 1] = dec_opts
                    local w, h = ImagePipeline.probeDimensions(bytes)
                    local bb = tracker.newBuffer(w or 100, h or 100, 128)
                    return bb, { orig_w = 2400, orig_h = 1600, out_w = w or 100, out_h = h or 100 }, nil
                end,
            }
            local eff_rot = {
                reading_mode = "default_rtl", dual_page_mode = "off", split_wide_pages = false,
                rotate_wide_pages = true, rotate_wide_180 = tc.reverse_180,
                auto_crop = true, keep_wifi_alive = false, lockscreen_manga_cover = false,
                server_offload = { mode = "auto", anti_rainbow = false, custom = {} },
            }
            local mock_rs = {
                getEffective = function() return eff_rot end,
                getRenderProfileGen = function() return 1 end,
            }
            local fake_ui = { setDirty = function() end, scheduleIn = function() end, unschedule = function() end }

            local reader = StreamReader.new({
                book = { id = "bk-cold-rot", title = "ColdWideRot" },
                api_client = client,
                page_source = PageSource.RemotePageSource.new(client),
                image_pipeline = fake_pipeline,
                reader_settings = mock_rs,
                ui_manager = fake_ui,
                screen = { w = 1200, h = 1600, dpi = 300 },
                ram_mb = 512,
            })
            reader:open()

            assert.are.equal(1, #reader.slots)
            assert.are.equal("single", reader:getCurrentSlot().kind)
            assert.are.equal(2400, reader.manifest.pages[1].width)
            assert.are.equal(1600, reader.manifest.pages[1].height)
            assert.are.equal(2, #fetched_urls)
            assert.is_nil(fetched_urls[1]:find("rotate=", 1, true))
            assert.is_truthy(fetched_urls[2]:find(tc.expected_rot, 1, true))
            assert.is_truthy(fetched_urls[2]:find("w=1200", 1, true))
            assert.is_truthy(fetched_urls[2]:find("h=1600", 1, true))
            assert.are.equal(1, #decode_calls)
            assert.is_true(decode_calls[1].applied_ops.rotated)
            -- Old unrotated raw_cache entry was evicted; only rotated key remains
            local raw_keys = {}
            for k in pairs(reader.raw_cache) do raw_keys[#raw_keys + 1] = k end
            assert.are.equal(1, #raw_keys)
            assert.is_truthy(raw_keys[1]:find(tc.expected_rot, 1, true))
            reader:onCloseWidget()
            assert.are.equal(0, tracker.live_count)
        end
    end)

    it("protects dirty/deleted settings, skips redundant writes, and preserves in-flight shelf_state on pullFromCloud", function()
        local tmp_dir = makeTempDir()
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local noop_sched = { scheduleIn = function() end, unschedule = function() end }

        -- Seed disk with baseline settings
        local seed = Storage.loadConfig(storage_opts)
        seed.auth.server_url = "https://manga.example.com"
        seed.auth.api_key = "initial-key"
        seed.global.reading_mode = "ltr"
        seed.global.auto_crop = false
        local dev_node = Storage.ensureDeviceNode(seed, "dev-pull-guard", { model = "KoboLibra2" })
        dev_node.device_prefs.swipe_mode = "fast"
        dev_node.device_prefs.server_offload = { mode = "balanced", anti_rainbow = false, custom = {} }
        dev_node.server_offload = { mode = "balanced", anti_rainbow = false, custom = {} }
        seed.series["s-same"] = { invert_colors = false }
        seed.series["s-del-offline"] = { auto_crop = false }
        seed.series["s-del-inflight"] = { auto_crop = false }
        assert(Storage.saveConfig(seed, storage_opts))

        local save_count = 0
        local spy_storage = {
            loadConfig = Storage.loadConfig,
            ensureDeviceNode = Storage.ensureDeviceNode,
            saveAuth = Storage.saveAuth,
            saveConfig = function(cfg_in, opts_in)
                save_count = save_count + 1
                return Storage.saveConfig(cfg_in, opts_in)
            end,
        }

        -- Case 1: Cloud returns exact same values -> 0 disk writes & no render_profile_gen bump
        local same_device_blob = ApiClient._builtinJson.encode({
            device_prefs = {
                swipe_mode = "fast",
                server_offload = { mode = "balanced", anti_rainbow = false },
            },
            server_offload = { mode = "balanced", anti_rainbow = false },
        })
        local same_payload = ApiClient._builtinJson.encode({
            ["koreader.reader.global"] = { value = "{\"reading_mode\":\"ltr\",\"auto_crop\":false}" },
            ["koreader.device.dev-pull-guard"] = { value = same_device_blob },
            ["koreader.reader.series.s-same"] = { value = "{\"invert_colors\":false}" },
        })
        local next_get_body = same_payload
        local defer_get = false
        local pending_get_done = nil
        local delete_should_succeed = false

        local client = makeMockApiClient(function(req, _id, on_done)
            if req.method == "GET" then
                if defer_get then
                    pending_get_done = function(body_override)
                        on_done({ ok = true, status = 200, headers = {}, body = body_override or next_get_body })
                    end
                    return nil
                end
                return { ok = true, status = 200, headers = {}, body = next_get_body }
            elseif req.method == "DELETE" then
                return { ok = delete_should_succeed, status = delete_should_succeed and 204 or 503, body = "" }
            end
            return { ok = true, status = 204, body = "" }
        end, { device_id = "dev-pull-guard" })

        local rs = ReaderSettings.new({
            storage = spy_storage,
            storage_opts = storage_opts,
            api_client = client,
            device_id = "dev-pull-guard",
            scheduler = noop_sched,
        })
        local gen0 = rs:getRenderProfileGen()
        save_count = 0
        local ok1 = false
        rs:pullFromCloud(function(ok) ok1 = ok end)
        assert.is_true(ok1)
        assert.are.equal(0, save_count)
        assert.are.equal(gen0, rs:getRenderProfileGen())

        -- Case 2: Local unsynced dirty edits + offline deleted series + in-flight delete MUST NOT be reverted/resurrected
        rs:setSetting("global", nil, "auto_crop", true)
        rs:setSetting("device", nil, "swipe_mode", "slow")
        rs:setSetting("series", "s-dirty", "invert_colors", true)
        delete_should_succeed = false
        rs:resetSeriesOverrides("s-del-offline")

        defer_get = true
        save_count = 0
        local ok2 = false
        rs:pullFromCloud(function(ok) ok2 = ok end)
        assert.is_function(pending_get_done)

        -- Delete s-del-inflight WHILE GET is in flight (even when remote DELETE succeeds!)
        delete_should_succeed = true
        rs:resetSeriesOverrides("s-del-inflight")
        local saves_after_inflight_del = save_count

        pending_get_done(ApiClient._builtinJson.encode({
            ["koreader.reader.global"] = { value = "{\"reading_mode\":\"default_rtl\",\"auto_crop\":false}" },
            ["koreader.device.dev-pull-guard"] = { value = "{\"device_prefs\":{\"swipe_mode\":\"off\"}}" },
            ["koreader.reader.series.s-dirty"] = { value = "{\"invert_colors\":false}" },
            ["koreader.reader.series.s-del-offline"] = { value = "{\"auto_crop\":false}" },
            ["koreader.reader.series.s-del-inflight"] = { value = "{\"auto_crop\":false}" },
        }))
        assert.is_true(ok2)
        assert.are.equal(saves_after_inflight_del, save_count)
        assert.is_true(rs.cfg.global.auto_crop)
        assert.are.equal("ltr", rs.cfg.global.reading_mode)
        assert.are.equal("slow", rs.cfg.devices["dev-pull-guard"].device_prefs.swipe_mode)
        assert.is_true(rs.cfg.series["s-dirty"].invert_colors)
        assert.is_nil(rs.cfg.series["s-del-offline"])
        assert.is_nil(rs.cfg.series["s-del-inflight"])

        -- Case 3: Clean pull with external disk shelf_state & auth updates during GET round-trip
        delete_should_succeed = true
        rs:flushSyncNow()
        save_count = 0
        defer_get = true
        local ok3 = false
        rs:pullFromCloud(function(ok) ok3 = ok end)
        assert.is_function(pending_get_done)

        -- Simulate EinkShell / USB import writing new shelf_state & auth directly to disk while GET is in flight
        local ext_cfg = Storage.loadConfig(storage_opts)
        ext_cfg.auth.api_key = "rotated-during-get"
        local ext_dev = Storage.ensureDeviceNode(ext_cfg, "dev-pull-guard")
        ext_dev.shelf_state = { tab = "library", page = 3, library_id = "lib-42" }
        ext_dev.device_prefs.home_mode = "continue"
        ext_dev.device_prefs.sort_key = "title_asc"
        assert(Storage.saveConfig(ext_cfg, storage_opts))

        pending_get_done(ApiClient._builtinJson.encode({
            ["koreader.reader.global"] = { value = "{\"reading_mode\":\"default_rtl\"}" },
            ["koreader.device.dev-pull-guard"] = { value = "{\"device_prefs\":{\"grid_density\":\"compact\"}}" },
        }))
        assert.is_true(ok3)
        assert.are.equal(1, save_count)

        local final_disk = Storage.loadConfig(storage_opts)
        assert.are.equal("rotated-during-get", final_disk.auth.api_key)
        assert.are.equal("default_rtl", final_disk.global.reading_mode)
        assert.are.equal("compact", final_disk.devices["dev-pull-guard"].device_prefs.grid_density)
        assert.are.same(
            { tab = "library", page = 3, library_id = "lib-42" },
            final_disk.devices["dev-pull-guard"].shelf_state
        )
        assert.are.equal("continue", final_disk.devices["dev-pull-guard"].device_prefs.home_mode)
        assert.are.equal("title_asc", final_disk.devices["dev-pull-guard"].device_prefs.sort_key)

        removeDirRecursive(tmp_dir)
    end)
end)
