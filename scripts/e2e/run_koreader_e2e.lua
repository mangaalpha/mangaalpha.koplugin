-- MangaAlpha KOReader Zero-Mock Runtime E2E Journey Driver (AGPL-3.0)
-- Bootstraps real KOReader (setupkoenv, Device, CanvasContext, Screen, UIManager, PluginLoader)
-- and runs Stage-A harness selftest (selftest_canary.koplugin), Stage-B full package E2E
-- (unpacked mangaalpha.koplugin.zip), or lightweight cage E2E (MA_E2E_JOURNEY_PROFILE=cage)
-- against a real MangaAlpha / fake-komga-115 HTTP server over real OS sockets/subprocesses.
--
-- Anti-Mock Hard Law:
--   * NEVER require plugin modules from the source repository directory.
--   * NEVER inject fake transport callbacks or override package.preload for http_worker/api_client/ffi.

local ko_root = os.getenv("KOREADER_ROOT")
if ko_root and ko_root ~= "" then
    package.path = ko_root .. "/?.lua;"
        .. ko_root .. "/common/?.lua;"
        .. ko_root .. "/frontend/?.lua;"
        .. ko_root .. "/ffi/?.lua;"
        .. package.path
    package.cpath = ko_root .. "/?.so;"
        .. ko_root .. "/common/?.so;"
        .. ko_root .. "/libs/?.so;"
        .. package.cpath
else
    package.path = "?.lua;common/?.lua;frontend/?.lua;ffi/?.lua;" .. package.path
    package.cpath = "?.so;common/?.so;libs/?.so;" .. package.cpath
end

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then
    lfs = require("lfs")
end
local ORIG_CWD = lfs.currentdir() or "."
local RAW_SCRIPT_ARG = (type(arg) == "table" and arg[0]) or ""
local ABS_SCRIPT_PATH = RAW_SCRIPT_ARG
if ABS_SCRIPT_PATH ~= "" and ABS_SCRIPT_PATH:sub(1, 1) ~= "/" then
    ABS_SCRIPT_PATH = ORIG_CWD .. "/" .. ABS_SCRIPT_PATH
end
if ko_root and ko_root ~= "" then
    assert(lfs.chdir(ko_root), "failed to chdir into KOREADER_ROOT: " .. ko_root)
end

local ffi = require("ffi")
ffi.log = function() end
require("setupkoenv")

local ffi_util = require("ffi/util")

-- Group environment config and runtime handles in tables to keep closure upvalue counts minimal (§1.6).
local function envOrNil(name)
    local v = os.getenv(name)
    if type(v) == "string" and v ~= "" then
        return v
    end
    return nil
end

local CFG = {
    mode = os.getenv("MA_E2E_MODE") or "selftest",
    journey_profile = os.getenv("MA_E2E_JOURNEY_PROFILE") or "full",
    server_url = assert(os.getenv("MA_E2E_SERVER_URL"), "MA_E2E_SERVER_URL is required"):gsub("/+$", ""),
    api_key = os.getenv("MA_E2E_API_KEY") or "fk115_synth_01",
    out_dir = assert(os.getenv("MA_E2E_OUT_DIR"), "MA_E2E_OUT_DIR is required"):gsub("/+$", ""),
    profile = os.getenv("MA_E2E_PROFILE") or os.getenv("KOREADER_HEADLESS_PROFILE") or "unknown",
    platform = os.getenv("MA_E2E_PLATFORM") or "desktop",
    plugin_zip = os.getenv("MA_E2E_PLUGIN_ZIP") or "",
    inject_missing_char = os.getenv("MA_SELFTEST_INJECT_MISSING_CHAR") or "",
    is_synthetic_env = os.getenv("MA_E2E_IS_SYNTHETIC") == "1",
    stack_id = envOrNil("MA_E2E_STACK_ID"),
    special_series_id = envOrNil("MA_E2E_SPECIAL_SERIES_ID"),
    special_geom_book_id = envOrNil("MA_E2E_SPECIAL_GEOM_BOOK_ID"),
    special_epub_book_id = envOrNil("MA_E2E_SPECIAL_EPUB_BOOK_ID"),
    expected_ram_tier = envOrNil("MA_E2E_EXPECTED_RAM_TIER"),
    expect_swipe_path = envOrNil("MA_E2E_EXPECT_SWIPE_PATH"),
    proxy_url = envOrNil("MA_E2E_PROXY_URL"),
}

local H = {}

function H.dirname(path)
    if type(path) ~= "string" then return "." end
    return path:gsub("/+$", ""):match("^(.*)/[^/]+$") or "."
end

function H.mkdirRecursive(dir)
    if type(dir) ~= "string" or dir == "" or dir == "." or dir == "/" then return true end
    local clean = dir:gsub("/+$", "")
    local attr = lfs.attributes(clean)
    if attr then return attr.mode == "directory" end
    H.mkdirRecursive(H.dirname(clean))
    return lfs.mkdir(clean) ~= nil or lfs.attributes(clean, "mode") == "directory"
end

function H.removeRecursive(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then H.removeRecursive(path .. "/" .. entry) end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

function H.copyFile(src, dst)
    local rf = assert(io.open(src, "rb"), "failed to open source file: " .. tostring(src))
    local data = rf:read("*a")
    rf:close()
    assert(H.mkdirRecursive(H.dirname(dst)), "failed to create parent dir for: " .. tostring(dst))
    local wf = assert(io.open(dst, "wb"), "failed to open dest file: " .. tostring(dst))
    assert(wf:write(data))
    wf:close()
end

function H.copyDirRecursive(src_dir, dst_dir)
    assert(H.mkdirRecursive(dst_dir), "failed to create dir: " .. tostring(dst_dir))
    for entry in lfs.dir(src_dir) do
        if entry ~= "." and entry ~= ".." then
            local s, d = src_dir .. "/" .. entry, dst_dir .. "/" .. entry
            local mode = lfs.attributes(s, "mode")
            if mode == "directory" then H.copyDirRecursive(s, d)
            elseif mode == "file" then H.copyFile(s, d) end
        end
    end
end

function H.shellQuote(str)
    return "'" .. tostring(str):gsub("'", "'\\''") .. "'"
end

function H.unzipPackage(zip_path, dest_dir)
    assert(lfs.attributes(zip_path, "mode") == "file", "plugin zip not found: " .. tostring(zip_path))
    assert(H.mkdirRecursive(dest_dir), "failed to create unzip target dir: " .. tostring(dest_dir))
    local cmd = string.format("unzip -q -o %s -d %s", H.shellQuote(zip_path), H.shellQuote(dest_dir))
    local rc = os.execute(cmd)
    if rc == 0 or rc == true then
        return true
    end
    local py_cmd = string.format(
        "python3 -c \"import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])\" %s %s",
        H.shellQuote(zip_path),
        H.shellQuote(dest_dir)
    )
    local py_rc = os.execute(py_cmd)
    assert(py_rc == 0 or py_rc == true, "failed to unzip plugin archive: " .. tostring(zip_path))
    return true
end

function H.jsonEscape(str)
    local map = { ["\\"] = "\\\\", ['"'] = '\\"', ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
    return (tostring(str):gsub('[\\"\b\f\n\r\t%z\001-\031]', function(ch)
        return map[ch] or string.format("\\u%04x", ch:byte(1))
    end))
end

function H.encodeJson(val)
    local t = type(val)
    if val == nil then return "null"
    elseif t == "boolean" then return val and "true" or "false"
    elseif t == "number" then
        if val ~= val or val == math.huge or val == -math.huge then return "null" end
        return tostring(val)
    elseif t == "string" then return '"' .. H.jsonEscape(val) .. '"'
    elseif t == "table" then
        local count, max_idx, is_array = 0, 0, true
        for k in pairs(val) do
            count = count + 1
            if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then is_array = false
            elseif k > max_idx then max_idx = k end
        end
        if is_array and max_idx == count then
            local parts = {}
            for i = 1, max_idx do parts[i] = H.encodeJson(val[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(val) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        local parts = {}
        for i = 1, #keys do
            local k = keys[i]
            parts[i] = '"' .. H.jsonEscape(k) .. '":' .. H.encodeJson(val[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

function H.writeJsonFile(path, tbl)
    assert(H.mkdirRecursive(H.dirname(path)))
    local tmp = path .. ".tmp"
    local fh = assert(io.open(tmp, "wb"))
    assert(fh:write(H.encodeJson(tbl) .. "\n"))
    fh:close()
    assert(os.rename(tmp, path))
end

function H.decodeJsonSafe(raw)
    for _, mod_name in ipairs({ "rapidjson", "json" }) do
        local ok_m, mod = pcall(require, mod_name)
        if ok_m and type(mod) == "table" and type(mod.decode) == "function" then
            local ok_d, parsed = pcall(mod.decode, raw)
            if ok_d then return parsed end
        end
    end
    return nil
end

function H.appendNonEmptyText(dst, val)
    if type(val) ~= "string" then return end
    local trimmed = val:match("^%s*(.-)%s*$")
    if trimmed and trimmed ~= "" then
        for i = 1, #dst do
            if dst[i] == trimmed then return end
        end
        dst[#dst + 1] = trimmed
    end
end

function H.extractDynamicTextsFromSeries(series_obj)
    local out = {}
    if type(series_obj) ~= "table" then return out end
    local function addLines(s)
        if type(s) == "string" and s ~= "" then
            H.appendNonEmptyText(out, s)
            for line in (s .. "\n"):gmatch("([^\n]*)\n") do H.appendNonEmptyText(out, line) end
        end
    end
    H.appendNonEmptyText(out, series_obj.title)
    H.appendNonEmptyText(out, series_obj.name)
    local meta = series_obj.metadata
    if type(meta) == "table" then
        H.appendNonEmptyText(out, meta.title)
        addLines(meta.summary)
    end
    addLines(series_obj.summary)
    return out
end

function H.isEpubBookItem(book)
    if type(book) ~= "table" then return false end
    local media = book.media
    local mt = (type(media) == "table" and type(media.mediaType) == "string" and media.mediaType:lower())
        or (type(book.mediaType) == "string" and book.mediaType:lower()) or ""
    if mt:find("epub", 1, true) then return true end
    return tostring(book.url or book.name or ""):lower():match("%.epub$") ~= nil
end

function H.resolveCanaryDir()
    local env_dir = os.getenv("MA_E2E_CANARY_DIR")
    if env_dir and env_dir ~= "" then
        return env_dir
    end
    if ABS_SCRIPT_PATH ~= "" then
        local candidate = H.dirname(ABS_SCRIPT_PATH) .. "/fixtures/selftest_canary.koplugin"
        if lfs.attributes(candidate, "mode") == "directory" then
            return candidate
        end
    end
    error("MA_E2E_CANARY_DIR not set and could not auto-detect selftest_canary.koplugin")
end

assert(H.mkdirRecursive(CFG.out_dir), "failed to create MA_E2E_OUT_DIR: " .. CFG.out_dir)
local isolated_plugins_dir = CFG.out_dir .. "/_isolated_plugins"
local isolated_settings_path = CFG.out_dir .. "/_ko_settings.reader.lua"
H.removeRecursive(isolated_plugins_dir)
assert(H.mkdirRecursive(isolated_plugins_dir))

-- Bootstrap real KOReader subsystems
_G.G_defaults = require("luadefaults"):open()
_G.G_reader_settings = require("luasettings"):open(isolated_settings_path)

local CTX = {
    http = require("socket.http"),
    ltn12 = require("ltn12"),
    socketutil = require("socketutil"),
    Device = require("device"),
    CanvasContext = require("document/canvascontext"),
    isolated_plugins_dir = isolated_plugins_dir,
    is_synthetic_server = CFG.is_synthetic_env,
}

-- KOReader requires CanvasContext:init(Device) and UIManager:init() BEFORE
-- requiring pluginloader / fontlist / UI widgets (otherwise Device:isKindle() is nil).
CTX.CanvasContext:init(CTX.Device)
CTX.Screen = CTX.Device.screen
CTX.UIManager = require("ui/uimanager")
CTX.UIManager:init()
CTX.Event = require("ui/event")
CTX.Geom = require("ui/geometry")
CTX.PluginLoader = require("pluginloader")
CTX.sw = CTX.Screen:getWidth()
CTX.sh = CTX.Screen:getHeight()
CTX.has_color = CTX.Device:hasColorScreen()
CTX.has_bgr = (type(CTX.Device.hasBGRFrameBuffer) == "function" and CTX.Device:hasBGRFrameBuffer()) or false

local groundtruth = {
    schema_version = 2,
    mode = CFG.mode,
    journey_profile = CFG.journey_profile,
    stack_id = CFG.stack_id,
    platform = CFG.platform,
    profile = CFG.profile,
    screen_w = CTX.sw,
    screen_h = CTX.sh,
    screen_dpi = CTX.Screen:getDPI(),
    has_color_screen = CTX.has_color,
    expect_color_calibration = false,
    expected_texts = {},
    rendered_text_mismatch = false,
    fault_injected = (CFG.inject_missing_char == "1") and "missing_char" or nil,
    ram_tier = nil,
    effective_ram_mb = nil,
    expected_ram_tier = CFG.expected_ram_tier,
    swipe_path = nil,
    expected_swipe_path = CFG.expect_swipe_path,
    special_geometry_checked = false,
    special_epub_checked = false,
    night_mode_checked = false,
    remote_control_checked = false,
    server_capabilities = nil,
    offload_live_verified = nil,
    koreader_cloud_sync_verified = nil,
    proxy_tunnel_e2e_ok = nil,
    screenshots = {},
    api_probe = {},
    crash_count = 0,
    crash_error = nil,
}

function H.realHttpGet(url, extra_headers)
    local chunks = {}
    local headers = {}
    if type(extra_headers) == "table" then
        for k, v in pairs(extra_headers) do
            headers[k] = v
        end
    end
    CTX.socketutil:set_timeout(5, 10)
    local ok, res, code, resp_headers = pcall(CTX.http.request, {
        url = url,
        method = "GET",
        headers = headers,
        sink = CTX.ltn12.sink.table(chunks),
    })
    -- INVARIANT(§1.3): Always reset socketutil timeout outside pcall.
    CTX.socketutil:reset_timeout()
    if not ok then
        return false, 0, tostring(res), {}
    end
    return true, tonumber(code) or 0, table.concat(chunks), resp_headers or {}
end

function H.makeTapEvent(x, y)
    return CTX.Event:new("Gesture", {
        ges = "tap",
        pos = CTX.Geom:new{ x = math.floor(x), y = math.floor(y), w = 0, h = 0 },
    })
end

function H.pumpUiLoop(predicate_fn, timeout_sec)
    local deadline = os.clock() + (timeout_sec or 8.0)
    local wall_deadline = os.time() + math.ceil(timeout_sec or 8) + 2
    while true do
        CTX.UIManager:_checkTasks()
        CTX.UIManager:forceRePaint()
        if type(predicate_fn) == "function" and predicate_fn() then
            return true
        end
        if os.clock() >= deadline or os.time() >= wall_deadline then
            return false
        end
        if type(ffi_util.usleep) == "function" then
            ffi_util.usleep(15000)
        end
    end
end

function H.captureScreen(filename, step_meta)
    CTX.UIManager:forceRePaint()
    if type(CTX.Screen.refreshFull) == "function" then
        CTX.Screen:refreshFull(0, 0, CTX.sw, CTX.sh)
    end
    local full_path = CFG.out_dir .. "/" .. filename
    CTX.Screen.bb:writePNG(full_path, CTX.has_bgr)
    assert(lfs.attributes(full_path, "mode") == "file", "screenshot write failed: " .. full_path)
    local entry = {
        filename = filename,
        step = step_meta.step or filename,
        platform = CFG.platform,
        profile = CFG.profile,
        stack_id = CFG.stack_id,
        expected_texts = step_meta.expected_texts or {},
        expect_color_calibration = step_meta.expect_color_calibration == true,
        calibration_blocks = step_meta.calibration_blocks,
        rendered_text_mismatch = step_meta.rendered_text_mismatch == true,
    }
    groundtruth.screenshots[#groundtruth.screenshots + 1] = entry
    return full_path
end

function H.captureScreenCrop(filename, cx, cy, cw, ch, meta)
    CTX.UIManager:forceRePaint()
    if type(CTX.Screen.refreshFull) == "function" then
        CTX.Screen:refreshFull(0, 0, CTX.sw, CTX.sh)
    end
    local Blitbuffer = require("ffi/blitbuffer")
    local src_bb = CTX.Screen.bb
    local bb_w, bb_h = src_bb:getWidth(), src_bb:getHeight()
    local w = math.max(1, math.min(bb_w, math.floor(cw or 640)))
    local h = math.max(1, math.min(bb_h, math.floor(ch or 480)))
    local sx = math.max(0, math.min(bb_w - w, math.floor(cx or 0)))
    local sy = math.max(0, math.min(bb_h - h, math.floor(cy or 0)))
    local full_path = CFG.out_dir .. "/" .. filename
    local crop_bb = Blitbuffer.new(w, h, src_bb:getType())
    assert(type(crop_bb) ~= "nil", "Blitbuffer.new failed for crop: " .. tostring(filename))
    -- INVARIANT(§1.1): Explicit crop_bb:free() on both normal and pcall error paths.
    local ok_crop, crop_err = pcall(function()
        crop_bb:blitFrom(src_bb, 0, 0, sx, sy, w, h)
        crop_bb:writePNG(full_path, CTX.has_bgr)
    end)
    crop_bb:free()
    assert(ok_crop, "captureScreenCrop failed for " .. tostring(filename) .. ": " .. tostring(crop_err))
    assert(lfs.attributes(full_path, "mode") == "file", "crop screenshot write failed: " .. full_path)
    local step_meta = type(meta) == "table" and meta or {}
    groundtruth.screenshots[#groundtruth.screenshots + 1] = {
        filename = filename,
        step = step_meta.step or filename,
        platform = CFG.platform,
        profile = CFG.profile,
        stack_id = CFG.stack_id,
        crop_rect = { x = sx, y = sy, w = w, h = h },
        expected_texts = step_meta.expected_texts or {},
        expect_color_calibration = step_meta.expect_color_calibration == true,
        calibration_blocks = step_meta.calibration_blocks,
        rendered_text_mismatch = step_meta.rendered_text_mismatch == true,
    }
    return full_path
end

function H.findLoadedPlugin(plugins, plugin_name, expected_root_prefix)
    for i = 1, #plugins do
        local p = plugins[i]
        if p and p.name == plugin_name then
            assert(
                type(p.path) == "string" and p.path:sub(1, #expected_root_prefix) == expected_root_prefix,
                string.format("anti-mock violation: plugin %s loaded from %s instead of %s",
                    plugin_name, tostring(p.path), expected_root_prefix)
            )
            return p
        end
    end
    return nil
end

function H.runRealApiProbe()
    local ok_h, st_h, body_h = H.realHttpGet(CFG.server_url .. "/health")
    assert(ok_h and st_h == 200 and body_h:find('"ok"', 1, true),
        "real /health probe failed: status=" .. tostring(st_h) .. " body=" .. tostring(body_h))
    if CFG.is_synthetic_env then
        CTX.is_synthetic_server = true
    end

    local ok_u, st_u = H.realHttpGet(CFG.server_url .. "/api/v1/series?size=5")
    assert(ok_u and (st_u == 401 or st_u == 403),
        "expected 401/403 on unauthenticated /api/v1/series, got: " .. tostring(st_u))

    local ok_s, st_s, body_s = H.realHttpGet(CFG.server_url .. "/api/v1/series?size=5", { ["X-API-Key"] = CFG.api_key })
    assert(ok_s and st_s == 200 and #body_s > 20
        and (body_s:find('"content"', 1, true) or body_s:find('"id"', 1, true)),
        "real /api/v1/series dynamic selection probe failed: status=" .. tostring(st_s))

    groundtruth.is_synthetic_server = CTX.is_synthetic_server
    groundtruth.api_probe = {
        health_status = st_h,
        unauth_rejected_status = st_u,
        series_status = st_s,
        series_bytes = #body_s,
    }
end

function H.fetchJsonApi(path)
    local ok_r, st_r, body_r = H.realHttpGet(CFG.server_url .. path, { ["X-API-Key"] = CFG.api_key })
    if not (ok_r and st_r == 200 and type(body_r) == "string" and #body_r > 2) then
        return nil
    end
    return H.decodeJsonSafe(body_r)
end

function H.fetchSeriesBooks(series_id)
    if type(series_id) ~= "string" or series_id == "" then
        return {}
    end
    local parsed = H.fetchJsonApi("/api/v1/series/" .. series_id .. "/books?size=50")
    local list = (type(parsed) == "table" and type(parsed.content) == "table") and parsed.content or parsed
    if type(list) == "table" then
        return list
    end
    return {}
end

function H.findSpecialBooks()
    local geom_book, epub_book = nil, nil
    if CFG.special_geom_book_id then
        local b = H.fetchJsonApi("/api/v1/books/" .. CFG.special_geom_book_id)
        if type(b) == "table" and b.id then geom_book = b end
    end
    if CFG.special_epub_book_id then
        local b = H.fetchJsonApi("/api/v1/books/" .. CFG.special_epub_book_id)
        if type(b) == "table" and b.id then epub_book = b end
    end
    if (not geom_book or not epub_book) and CFG.special_series_id then
        local sbooks = H.fetchSeriesBooks(CFG.special_series_id)
        for i = 1, #sbooks do
            local b = sbooks[i]
            if type(b) == "table" then
                if H.isEpubBookItem(b) then epub_book = epub_book or b
                else geom_book = geom_book or b end
            end
        end
    end
    if not geom_book or not epub_book then
        local parsed = H.fetchJsonApi("/api/v1/books?size=100")
        local list = (type(parsed) == "table" and type(parsed.content) == "table") and parsed.content or parsed
        if type(list) == "table" then
            for i = 1, #list do
                local b = list[i]
                if type(b) == "table" then
                    local nm = tostring(b.name or b.url or ""):lower()
                    if not geom_book and not H.isEpubBookItem(b)
                        and (nm:find("geometry_cal", 1, true) or nm:find("koplugin_geometry", 1, true)) then
                        geom_book = b
                    end
                    if not epub_book and H.isEpubBookItem(b)
                        and (nm:find("multilang", 1, true) or nm:find("koplugin", 1, true)) then
                        epub_book = b
                    end
                end
            end
            if not epub_book then
                for i = 1, #list do
                    if H.isEpubBookItem(list[i]) then epub_book = list[i]; break end
                end
            end
        end
    end
    return geom_book, epub_book
end

function H.measurePluginTelemetry(reader_widget)
    local rs = package.loaded["reader.render_slots"] or package.loaded["reader/render_slots"]
    local sr = package.loaded["reader.stream_reader"] or package.loaded["reader/stream_reader"]
    local gov_mod = package.loaded["reader.eink_swipe_governor"] or package.loaded["reader/eink_swipe_governor"]
    local tier_info = (type(reader_widget) == "table" and type(reader_widget.ram_tier) == "table")
        and reader_widget.ram_tier or nil
    if tier_info == nil and type(sr) == "table" and type(sr.detectRamTier) == "function" then
        local ok_t, res = pcall(sr.detectRamTier)
        if ok_t and type(res) == "table" then tier_info = res end
    end
    if tier_info == nil and type(rs) == "table" and type(rs.detectRamTier) == "function" then
        local ok_t, res = pcall(rs.detectRamTier)
        if ok_t and type(res) == "table" then tier_info = res end
    end
    if type(tier_info) == "table" then
        groundtruth.ram_tier = tier_info.tier
        groundtruth.effective_ram_mb = tonumber(tier_info.effective_ram_mb or tier_info.ram_mb)
    elseif type(tier_info) == "string" then
        groundtruth.ram_tier = tier_info
    end
    local swipe_path = nil
    if type(reader_widget) == "table" and type(reader_widget.swipe_governor) == "table" then
        local g = reader_widget.swipe_governor
        if type(g.getSwipePath) == "function" then
            local ok_s, sp = pcall(g.getSwipePath, g)
            if ok_s and type(sp) == "string" then swipe_path = sp end
        end
        if not swipe_path and type(g.swipe_path) == "string" then swipe_path = g.swipe_path end
    end
    if not swipe_path and type(gov_mod) == "table" and type(gov_mod.detectSwipePath) == "function" then
        local ok_s, sp = pcall(gov_mod.detectSwipePath, CTX.Device, CTX.Screen)
        if ok_s and type(sp) == "string" then swipe_path = sp end
    end
    groundtruth.swipe_path = swipe_path
    if CFG.expect_swipe_path then
        assert(swipe_path == CFG.expect_swipe_path,
            string.format("expected swipe_path=%s, measured=%s", tostring(CFG.expect_swipe_path), tostring(swipe_path)))
    end
    if CFG.expected_ram_tier then
        assert(groundtruth.ram_tier == CFG.expected_ram_tier,
            string.format("expected ram_tier=%s, measured=%s (effective_ram_mb=%s)",
                tostring(CFG.expected_ram_tier), tostring(groundtruth.ram_tier), tostring(groundtruth.effective_ram_mb)))
    end
end

function H.isReaderReady(rw)
    if type(rw) ~= "table" then return false end
    if type(rw.isCurrentSlotReady) == "function" then return rw:isCurrentSlotReady() end
    if type(rw.getDecodedStashCount) == "function" then return rw:getDecodedStashCount() >= 1 end
    return rw._current_bb ~= nil
end

function H.closeWidget(w)
    if not w then return end
    if type(w.close) == "function" then pcall(w.close, w)
    elseif type(w.onClose) == "function" then pcall(w.onClose, w)
    else CTX.UIManager:close(w) end
    H.pumpUiLoop(function() return CTX.UIManager:getTopmostVisibleWidget() ~= w end, 2.5)
end

function H.navigateReaderToPage(rw, target_page)
    if type(rw.goToPage) == "function" then
        pcall(rw.goToPage, rw, target_page)
    elseif type(rw.jumpToPage) == "function" then
        pcall(rw.jumpToPage, rw, target_page)
    else
        local guard = 0
        while guard < 12 do
            local cur = tonumber(rw.current_page)
                or (type(rw.getCurrentPage) == "function" and tonumber(rw:getCurrentPage()))
                or 1
            if cur == target_page then
                break
            elseif cur < target_page and type(rw.nextSlot) == "function" then
                pcall(rw.nextSlot, rw)
            elseif cur > target_page and type(rw.prevSlot) == "function" then
                pcall(rw.prevSlot, rw)
            else
                break
            end
            guard = guard + 1
            H.pumpUiLoop(function() return H.isReaderReady(rw) end, 5.0)
        end
    end
    H.pumpUiLoop(function() return H.isReaderReady(rw) end, 10.0)
    H.pumpUiLoop(function() return false end, 0.3)
end

function H.runSpecialGeometryJourney(shell, geom_book)
    if type(geom_book) ~= "table" then
        return
    end
    groundtruth.special_geom_book_id = geom_book.id
    shell:openBook(geom_book, { books = { geom_book }, index = 1 })
    local ready = H.pumpUiLoop(function()
        local top = CTX.UIManager:getTopmostVisibleWidget()
        return top ~= nil and top ~= shell and H.isReaderReady(top)
    end, 15.0)
    assert(ready, "special geometry book failed to open page 1")
    H.pumpUiLoop(function() return false end, 0.25)

    local rw = CTX.UIManager:getTopmostVisibleWidget()
    -- Reset to page 1 explicitly so prior profile progress synced on the shared server never pollutes P1 capture.
    H.navigateReaderToPage(rw, 1)
    -- Page 1: small page upscale + auto-crop
    H.captureScreen("09_special_geom_p1_upscale.png", {
        step = "special_geom_p1_upscale",
        expected_texts = {},
    })
    assert(rw._last_paint_layout ~= nil, "special geometry page 1 did not paint")

    -- Page 2: wide spread split / dual page
    local split_toggled = false
    local orig_split_wide = nil
    if CTX.sh > CTX.sw and type(rw.reader_settings) == "table" then
        if type(rw.reader_settings.cfg) == "table" and type(rw.reader_settings.cfg.global) == "table" then
            orig_split_wide = rw.reader_settings.cfg.global.split_wide_pages
        end
        if type(rw.reader_settings.setSetting) == "function" then
            assert(rw.reader_settings:setSetting("global", nil, "split_wide_pages", true))
            split_toggled = true
        elseif type(rw.reader_settings.set) == "function" then
            assert(rw.reader_settings:set("global", "split_wide_pages", true))
            split_toggled = true
        end
        if split_toggled and type(rw.onSettingsChanged) == "function" then
            rw:onSettingsChanged({ rebuild_slots = true })
        end
    end
    H.navigateReaderToPage(rw, 2)
    H.captureScreen("10_special_geom_p2_spread.png", {
        step = "special_geom_p2_spread",
        expected_texts = {},
    })
    if split_toggled and type(rw.reader_settings) == "table" then
        if type(rw.reader_settings.setSetting) == "function" then
            assert(rw.reader_settings:setSetting("global", nil, "split_wide_pages", orig_split_wide))
        elseif type(rw.reader_settings.set) == "function" then
            assert(rw.reader_settings:set("global", "split_wide_pages", orig_split_wide))
        end
        if type(rw.onSettingsChanged) == "function" then
            rw:onSettingsChanged({ rebuild_slots = true })
        end
    end

    -- Page 3: 85% tall vertical strip slice
    H.navigateReaderToPage(rw, 3)
    H.captureScreen("11_special_geom_p3_tall_strip.png", {
        step = "special_geom_p3_tall_strip",
        expected_texts = {},
    })

    -- Page 4: 4-color RGBK calibration page
    H.navigateReaderToPage(rw, 4)
    local check_cal = (CTX.has_color == true)
    H.captureScreen("12_special_geom_p4_color_cal.png", {
        step = "special_geom_p4_color_cal",
        expected_texts = {},
        expect_color_calibration = check_cal,
    })

    -- Pages P5/P6: 1:1 native framebuffer 640x480 ROI crops (local vs offload + downscale + ramp/white)
    local p5_page, p6_page = H.findP5AndP6Pages(rw)
    local want_roi_1to1 = (CFG.platform == "desktop") and (CTX.sw >= 1000) and (CTX.sh > CTX.sw)
        and (not CTX.has_color) and (CFG.profile == "kobo-aura-one-78" or (CTX.sw >= 1360 and CTX.sw <= 1480))
    if p5_page and p6_page and want_roi_1to1 then
        H.runP5P6Roi1to1Captures(shell, rw, p5_page, p6_page)
    end

    H.closeWidget(rw)
    groundtruth.special_geometry_checked = true
end

function H.findP5AndP6Pages(rw)
    local pages = (type(rw.manifest) == "table" and type(rw.manifest.pages) == "table") and rw.manifest.pages or {}
    local p5, p6 = nil, nil
    for i = 1, #pages do
        local p = pages[i]
        if type(p) == "table" then
            local num = tonumber(p.number or p.page) or i
            local fn = string.lower(tostring(p.file_name or p.fileName or ""))
            local pw, ph = tonumber(p.width) or 0, tonumber(p.height) or 0
            if not p5 and (fn:find("p5_1to1", 1, true) or (pw == 1360 and ph == 1814)) then p5 = num end
            if not p6 and (fn:find("p6_downscale", 1, true) or (pw == 2880 and ph == 3840)) then p6 = num end
        end
    end
    if #pages == 6 then
        local f5 = string.lower(tostring(pages[5] and (pages[5].file_name or pages[5].fileName) or ""))
        local f6 = string.lower(tostring(pages[6] and (pages[6].file_name or pages[6].fileName) or ""))
        if not p5 and not f5:find("webp", 1, true) then p5 = tonumber(pages[5] and pages[5].number) or 5 end
        if not p6 and not f6:find("baseline", 1, true) then p6 = tonumber(pages[6] and pages[6].number) or 6 end
    end
    return p5, p6
end

function H.findRawCacheOffloadMeta(rw, pnum)
    local bid = rw:getBookId()
    local slot = rw:getCurrentSlot()
    local item = slot and slot.items and slot.items[1] or { page = pnum }
    if type(rw._buildRenderProfile) == "function" and type(rw._getRawCache) == "function" then
        local prof = rw:_buildRenderProfile(slot, "interactive", pnum, item)
        local ent = prof and rw:_getRawCache(bid, pnum, prof.raw_cache_key)
        if type(ent) == "table" and type(ent.meta) == "table" then return ent.meta end
    end
    if type(rw.raw_cache) == "table" then
        for k, ent in pairs(rw.raw_cache) do
            if type(k) == "string" and k:find(":eink:", 1, true)
                and type(ent) == "table" and ent.page == pnum and type(ent.meta) == "table" then
                return ent.meta
            end
        end
    end
    return nil
end

function H.packRoiOffloadMeta(meta, pnum)
    local m = type(meta) == "table" and meta or {}
    local aops = type(m.applied_ops) == "table" and m.applied_ops or {}
    return {
        page = pnum,
        offload_preset = m.offload_preset,
        offload_fallback = m.offload_fallback == true,
        applied_ops = {
            cropped = aops.cropped == true, rotated = aops.rotated == true,
            filtered = aops.filtered == true, fitted = aops.fitted == true,
            dithered = aops.dithered == true,
        },
    }
end

function H.runP5P6Roi1to1Captures(shell, rw, p5_page, p6_page)
    local orig_eff = (type(rw.getEffectiveSettings) == "function" and rw:getEffectiveSettings()) or {}
    local orig_off = type(orig_eff.server_offload) == "table" and orig_eff.server_offload or { mode = "auto" }
    local saved_offload = {
        mode = orig_off.mode or "auto", anti_moire = orig_off.anti_moire or "auto",
        dither = orig_off.dither or "floyd16", sharpen = orig_off.sharpen or "standard",
        anti_rainbow = orig_off.anti_rainbow == true, custom = orig_off.custom or {},
    }
    local api_client = rw.api_client or (type(rw.page_source) == "table" and rw.page_source.api_client)
        or (type(shell) == "table" and shell.api_client) or nil
    local caps = type(api_client) == "table" and api_client.parsed_capabilities or nil
    local offload_enabled = (type(caps) == "table" and caps.offload_enabled == true)
        or (type(groundtruth.server_capabilities) == "table" and groundtruth.server_capabilities.offload_enabled == true)

    local function applyOffloadMode(mode_str, rebuild)
        if type(rw.reader_settings) == "table" and type(rw.reader_settings.setSetting) == "function" then
            rw.reader_settings:setSetting("device", nil, "server_offload", {
                mode = mode_str, anti_moire = saved_offload.anti_moire, dither = saved_offload.dither,
                sharpen = saved_offload.sharpen, anti_rainbow = saved_offload.anti_rainbow, custom = saved_offload.custom,
            })
        end
        if type(rw._clearDecodedStash) == "function" then rw:_clearDecodedStash() end
        if type(rw._clearRawCache) == "function" then rw:_clearRawCache() end
        if rebuild and type(rw.onSettingsChanged) == "function" then
            rw:onSettingsChanged({ rebuild_slots = true })
        end
    end

    local ok_roi, err_roi = pcall(function()
        applyOffloadMode("off", true)
        H.navigateReaderToPage(rw, p5_page)
        CTX.UIManager:forceRePaint()
        local r_loc = rw._last_paint_layout and rw._last_paint_layout.rect
        assert(type(r_loc) == "table", "P5 local render missing _last_paint_layout.rect")
        local cx_l = math.floor(r_loc.x + r_loc.w * 0.5 - 320 + 0.5)
        local cy_l = math.floor(r_loc.y + r_loc.h * 0.5 - 240 + 0.5)
        H.captureScreenCrop("09a_roi_1to1_p5_local.png", cx_l, cy_l, 640, 480, { step = "roi_1to1_p5_local" })

        if offload_enabled then
            applyOffloadMode("crisp_bw", true)
            H.navigateReaderToPage(rw, p5_page)
            CTX.UIManager:forceRePaint()
            local r5 = rw._last_paint_layout and rw._last_paint_layout.rect
            assert(type(r5) == "table", "P5 offload render missing _last_paint_layout.rect")
            local cx5 = math.floor(r5.x + r5.w * 0.5 - 320 + 0.5)
            local cy5 = math.floor(r5.y + r5.h * 0.5 - 240 + 0.5)
            H.captureScreenCrop("09b_roi_1to1_p5_offload.png", cx5, cy5, 640, 480, { step = "roi_1to1_p5_offload" })
            local y_center_d = r5.y + r5.h * ((674 + 466 + 60 + 233) / 1814)
            local cy5_d = math.floor(y_center_d - 240 + 0.5)
            H.captureScreenCrop("09d_roi_1to1_ramp_and_white.png", cx5, cy5_d, 640, 480,
                { step = "roi_1to1_ramp_and_white" })
            local m5 = H.packRoiOffloadMeta(H.findRawCacheOffloadMeta(rw, p5_page), p5_page)

            H.navigateReaderToPage(rw, p6_page)
            CTX.UIManager:forceRePaint()
            local r6 = rw._last_paint_layout and rw._last_paint_layout.rect
            assert(type(r6) == "table", "P6 offload render missing _last_paint_layout.rect")
            local cx6 = math.floor(r6.x + r6.w * 0.5 - 320 + 0.5)
            local cy6 = math.floor(r6.y + r6.h * 0.5 - 240 + 0.5)
            H.captureScreenCrop("09c_roi_1to1_p6_offload_downscale.png", cx6, cy6, 640, 480,
                { step = "roi_1to1_p6_offload_downscale" })
            local m6 = H.packRoiOffloadMeta(H.findRawCacheOffloadMeta(rw, p6_page), p6_page)

            groundtruth.roi_1to1_meta = {
                p5_page = p5_page, p6_page = p6_page,
                dithered = m5.applied_ops.dithered == true,
                offload_preset = m5.offload_preset,
                offload_fallback = (m5.offload_fallback == true) or (m6.offload_fallback == true),
                applied_ops = m5.applied_ops,
                p5 = m5, p6 = m6,
            }
        end
    end)
    pcall(applyOffloadMode, saved_offload.mode, false)
    assert(ok_roi, "P5/P6 1:1 ROI capture failed: " .. tostring(err_roi))
end

function H.runEpubHandoff(shell, epub_book)
    if type(epub_book) ~= "table" then
        groundtruth.epub_handoff_ok = nil
        return
    end
    groundtruth.epub_book_id = epub_book.id
    local ok_ep, ep_err = pcall(function()
        shell:openBook(epub_book, { books = { epub_book }, index = 1 })
        local ReaderUI = require("apps/reader/readerui")
        local epub_ready = H.pumpUiLoop(function()
            return ReaderUI.instance ~= nil and ReaderUI.instance.document ~= nil
        end, 20.0)
        assert(epub_ready, "native ReaderUI did not open streaming EPUB")
        local epub_texts = {}
        if CTX.is_synthetic_server
            or (CFG.special_epub_book_id ~= "" and tostring(epub_book.id) == CFG.special_epub_book_id) then
            H.appendNonEmptyText(epub_texts, "第一章 起点 — Chapter 1: Beginning")
            H.appendNonEmptyText(epub_texts, "English words, 12345 & 日本語テスト。")
        else
            H.appendNonEmptyText(epub_texts, epub_book.name)
            if type(epub_book.metadata) == "table" then
                H.appendNonEmptyText(epub_texts, epub_book.metadata.title)
            end
        end
        H.captureScreen("08_epub_reader.png", {
            step = "epub_reader",
            expected_texts = epub_texts,
        })
        CTX.UIManager:close(ReaderUI.instance)
        H.pumpUiLoop(function() return ReaderUI.instance == nil end, 5.0)
        groundtruth.epub_handoff_ok = true
        groundtruth.special_epub_checked = true
    end)
    if not ok_ep then
        groundtruth.epub_handoff_ok = false
        groundtruth.epub_handoff_error = tostring(ep_err)
        error("EPUB native ReaderUI handoff failed: " .. tostring(ep_err))
    end
end

function H.samplePixelLuma(bb, x, y)
    local ix = math.max(0, math.min(bb:getWidth() - 1, math.floor(x)))
    local iy = math.max(0, math.min(bb:getHeight() - 1, math.floor(y)))
    local px = bb:getPixel(ix, iy)
    local ok_c8, luma = pcall(function() return px:getColor8().a end)
    if ok_c8 and type(luma) == "number" then return luma end
    local ok_rgb, r, g, b = pcall(function() return px:getR(), px:getG(), px:getB() end)
    if ok_rgb and type(r) == "number" then return math.floor((77 * r + 150 * g + 29 * b) / 256) end
    return tonumber(px) or 0
end

function H.getLoadedTheme(shell)
    local t = package.loaded["ui.theme"] or package.loaded["ui/theme"]
        or (type(shell) == "table" and shell._theme or nil)
    assert(type(t) == "table" and type(t.setThemeMode) == "function", "unpacked ui.theme missing setThemeMode")
    return t
end

function H.setThemeModeSynced(shell, mode)
    local seen, pol = {}, nil
    local mods = { type(shell) == "table" and shell._theme or false,
        package.loaded["ui.theme"] or false, package.loaded["ui/theme"] or false }
    for i = 1, #mods do
        local m = mods[i]
        if type(m) == "table" and not seen[m] and type(m.setThemeMode) == "function" then
            seen[m] = true
            pol = m.setThemeMode(mode, CTX.Screen)
        end
    end
    if type(shell) == "table" then shell.theme_mode = mode end
    return pol
end

function H.waitAuthCapabilitiesReady(plugin)
    local api_client = type(plugin._getApiClient) == "function" and plugin:_getApiClient() or nil
    if type(api_client) ~= "table" then return nil end
    if plugin._cloud_sync_in_flight == true then
        H.pumpUiLoop(function() return plugin._cloud_sync_in_flight ~= true end, 8.0)
    end
    if plugin._cloud_sync_done ~= true and type(api_client.checkAuthStatus) == "function" then
        local done = false
        api_client:checkAuthStatus(function() done = true end)
        H.pumpUiLoop(function() return done end, 8.0)
    end
    return api_client.parsed_capabilities
end

function H.verifyReaderNightModePreserveStash(reader_widget)
    local stash_before = (type(reader_widget.getDecodedStashCount) == "function")
        and reader_widget:getDecodedStashCount() or 0
    assert(stash_before >= 1, "expected >= 1 decoded stash entry before night-mode toggle")
    local stash_keys = {}
    if type(reader_widget.decoded_stash) == "table" then
        for k, entry in pairs(reader_widget.decoded_stash) do
            stash_keys[k] = (type(entry) == "table" and entry.bb ~= nil) and entry.bb or true
        end
    end
    local ok_test, err_test = pcall(function()
        CTX.Screen.night_mode = true
        H.setThemeModeSynced(nil, "follow_host")
        assert(reader_widget:onToggleNightMode() == nil, "MangaReader:onToggleNightMode() must return nil")
        H.pumpUiLoop(function() return false end, 0.15)
        assert(reader_widget:getDecodedStashCount() == stash_before, "MangaReader decoded_stash mutated on night toggle")
        if type(reader_widget.decoded_stash) == "table" then
            for k, bb_before in pairs(stash_keys) do
                local ea = reader_widget.decoded_stash[k]
                assert(ea ~= nil and (bb_before == true or ea.bb == bb_before), "decoded_stash entry lost")
            end
        end
    end)
    CTX.Screen.night_mode = false
    H.setThemeModeSynced(nil, "follow_host")
    pcall(reader_widget.onToggleNightMode, reader_widget)
    H.pumpUiLoop(function() return false end, 0.15)
    CTX.UIManager:forceRePaint()
    assert(ok_test, tostring(err_test))
    CTX._reader_night_mode_ok, CTX._reader_night_stash_count = true, stash_before
end

function H.verifyNightModeAndMediaInvert(shell)
    H.pumpUiLoop(function()
        local c1 = shell.grid and type(shell.grid.cards) == "table" and shell.grid.cards[1]
        return c1 ~= nil and c1.cover_bb ~= nil and type(c1.cover_rect) == "table"
    end, 8.0)
    H.pumpUiLoop(function() return false end, 0.2)
    local card1 = shell.grid and shell.grid.cards and shell.grid.cards[1]
    assert(card1 and card1.cover_bb ~= nil and type(card1.cover_rect) == "table",
        "night-mode check requires painted bookshelf card with cover_bb and cover_rect")
    local Theme, stats = H.getLoadedTheme(shell), {}

    local ok_test, err_test = pcall(function()
        -- 1. Daytime baseline (theme_mode="follow_host", Screen.night_mode=false)
        CTX.Screen.night_mode = false
        H.setThemeModeSynced(shell, "follow_host")
        shell:_rebuildShelfUI()
        CTX.UIManager:setDirty(shell, "full")
        H.pumpUiLoop(function() return false end, 0.12)
        CTX.UIManager:forceRePaint()

        local cr = card1.cover_rect
        local bg_cands = {
            { math.max(1, math.floor((card1.dimen.x or 4) / 2)), math.floor(cr.y + cr.h * 0.5) },
            { CTX.sw - 2, math.floor(cr.y + cr.h * 0.5) },
            { math.floor(CTX.sw * 0.5), math.min(CTX.sh - 2, (card1.dimen.y or 0) + (card1.dimen.h or 0) + 2) },
        }
        local bg_x, bg_y, day_bg_luma = bg_cands[1][1], bg_cands[1][2], 0
        for i = 1, #bg_cands do
            local luma = H.samplePixelLuma(CTX.Screen.bb, bg_cands[i][1], bg_cands[i][2])
            if luma >= 192 then bg_x, bg_y, day_bg_luma = bg_cands[i][1], bg_cands[i][2], luma; break end
        end
        assert(day_bg_luma >= 192, string.format("expected day bg luma >= 192, got %d", day_bg_luma))

        -- Pick an interior cover sample far from mid-gray (128) and clear of borders/bottom-right badge.
        local cov_x, cov_y = math.floor(cr.x + cr.w * 0.5), math.floor(cr.y + cr.h * 0.35)
        local day_cov_luma = H.samplePixelLuma(CTX.Screen.bb, cov_x, cov_y)
        local best_dist = math.abs(day_cov_luma - 127.5)
        local y_fracs, x_fracs = { 0.22, 0.30, 0.38, 0.44, 0.58 }, { 0.30, 0.50, 0.70 }
        for yi = 1, #y_fracs do
            for xi = 1, #x_fracs do
                local sx, sy = math.floor(cr.x + cr.w * x_fracs[xi]), math.floor(cr.y + cr.h * y_fracs[yi])
                local lv = H.samplePixelLuma(CTX.Screen.bb, sx, sy)
                if math.abs(lv - 127.5) > best_dist then
                    best_dist, cov_x, cov_y, day_cov_luma = math.abs(lv - 127.5), sx, sy, lv
                end
            end
        end
        assert(best_dist >= 24, string.format("cover lacks non-midgray pixel (best=%d)", day_cov_luma))

        local cbb = card1.cover_bb
        local cbb_w, cbb_h = cbb:getWidth(), cbb:getHeight()
        local src_p1 = H.samplePixelLuma(cbb, math.floor(cbb_w * 0.5), math.floor(cbb_h * 0.25))
        local src_p2 = H.samplePixelLuma(cbb, math.floor(cbb_w * 0.5), math.floor(cbb_h * 0.40))

        -- 2. Software dark mode (theme_mode="dark", Screen.night_mode=false)
        local pol_dark = H.setThemeModeSynced(shell, "dark")
        assert(pol_dark.sw_dark_ui == true and pol_dark.compensate_media_invert == false, "invalid dark polarity")
        shell:_rebuildShelfUI()
        CTX.UIManager:setDirty(shell, "full")
        H.pumpUiLoop(function() return false end, 0.12)
        CTX.UIManager:forceRePaint()
        local dark_bg_luma = H.samplePixelLuma(CTX.Screen.bb, bg_x, bg_y)
        local dark_cov_luma = H.samplePixelLuma(CTX.Screen.bb, cov_x, cov_y)
        assert(dark_bg_luma < 64, string.format("expected dark bg luma < 64, got %d", dark_bg_luma))
        assert(math.abs(dark_cov_luma - day_cov_luma) <= 4,
            string.format("cover inverted in software dark mode: day=%d dark=%d", day_cov_luma, dark_cov_luma))
        if CFG.platform == "desktop" then
            H.captureScreen("07b_bookshelf_night.png", { step = "bookshelf_night", expected_texts = {} })
        end

        -- 3. Host night mode (Screen.night_mode=true, follow_host): anti-double-invert + invertRect compensation
        CTX.Screen.night_mode = true
        H.setThemeModeSynced(shell, "follow_host")
        local pol_host = Theme.getPolarity(CTX.Screen)
        assert(pol_host.sw_dark_ui == false and pol_host.compensate_media_invert == true,
            "anti-double-invert / media compensation polarity check failed")
        assert(shell:onToggleNightMode() == nil, "EinkShell:onToggleNightMode() must return nil")
        H.pumpUiLoop(function() return false end, 0.15)
        CTX.UIManager:forceRePaint()
        local host_bg_luma = H.samplePixelLuma(CTX.Screen.bb, bg_x, bg_y)
        local host_cov_luma = H.samplePixelLuma(CTX.Screen.bb, cov_x, cov_y)
        assert(host_bg_luma >= 192, string.format("double-invert detected: logical bg luma=%d", host_bg_luma))
        local exp_inv = 255 - day_cov_luma
        assert(math.abs(host_cov_luma - exp_inv) <= 6 and math.abs(host_cov_luma - day_cov_luma) >= 32,
            string.format("cover invertRect mismatch: day=%d got=%d exp=%d", day_cov_luma, host_cov_luma, exp_inv))
        assert(H.samplePixelLuma(cbb, math.floor(cbb_w * 0.5), math.floor(cbb_h * 0.25)) == src_p1
            and H.samplePixelLuma(cbb, math.floor(cbb_w * 0.5), math.floor(cbb_h * 0.40)) == src_p2,
            "card.cover_bb source Blitbuffer mutated during invert compensation")

        stats = {
            day_bg_luma = day_bg_luma, dark_bg_luma = dark_bg_luma, host_night_bg_luma = host_bg_luma,
            day_cover_luma = day_cov_luma, dark_cover_luma = dark_cov_luma, host_night_cover_luma = host_cov_luma,
            cover_source_unmodified = true, reader_stash_preserved = CTX._reader_night_mode_ok == true,
            reader_stash_count = CTX._reader_night_stash_count or 0,
        }
    end)

    CTX.Screen.night_mode = false
    H.setThemeModeSynced(shell, "follow_host")
    pcall(shell._rebuildShelfUI, shell)
    CTX.UIManager:setDirty(shell, "full")
    H.pumpUiLoop(function() return false end, 0.12)
    CTX.UIManager:forceRePaint()
    assert(ok_test, tostring(err_test))
    assert(CTX._reader_night_mode_ok == true, "reader night-mode stash preservation check did not run")
    groundtruth.night_mode_checked, groundtruth.night_mode_stats = true, stats
end

function H.verifyRemoteControlEvents(reader_widget)
    assert(type(reader_widget.slots) == "table" and #reader_widget.slots >= 2, "remote check requires >= 2 slots")
    local orig_slot, storage = reader_widget.current_slot_index, reader_widget.storage
    local function setPersistedRemote(flag)
        reader_widget.remote_control_enabled = flag
        if type(storage) == "table" and type(storage.loadConfig) == "function"
            and type(storage.saveConfig) == "function" then
            local cfg = storage.loadConfig(reader_widget.storage_opts)
            if type(cfg) == "table" then
                if type(rawget(cfg, "plugin")) ~= "table" then cfg.plugin = {} end
                cfg.plugin.remote_control_enabled = (flag == true)
                storage.saveConfig(cfg, reader_widget.storage_opts)
            end
        end
    end

    local ok_test, err_test = pcall(function()
        assert(reader_widget:_isRemoteControlEnabled() == false, "expected default remote_control_enabled == false")
        CTX.UIManager:sendEvent(CTX.Event:new("GotoViewRel", 1))
        H.pumpUiLoop(function() return false end, 0.1)
        assert(reader_widget.current_slot_index == orig_slot, "GotoViewRel moved slot while disabled")

        setPersistedRemote(true)
        assert(reader_widget:_isRemoteControlEnabled() == true, "failed to enable remote_control_enabled")
        assert(reader_widget:handleEvent(CTX.Event:new("GotoViewRel", "0")) == true, "GotoViewRel('0') not handled")
        CTX.UIManager:sendEvent(CTX.Event:new("GotoViewRel", "0"))
        H.pumpUiLoop(function() return false end, 0.08)
        assert(reader_widget.current_slot_index == orig_slot, "GotoViewRel('0') mutated slot index")

        CTX.UIManager:sendEvent(CTX.Event:new("GotoViewRel", 1))
        assert(H.pumpUiLoop(function()
            return reader_widget.current_slot_index == (orig_slot + 1) and H.isReaderReady(reader_widget)
        end, 8.0), "GotoViewRel(1) failed to advance slot")
        CTX.UIManager:sendEvent(CTX.Event:new("GotoViewRel", -1))
        assert(H.pumpUiLoop(function()
            return reader_widget.current_slot_index == orig_slot and H.isReaderReady(reader_widget)
        end, 8.0), "GotoViewRel(-1) failed to return to orig_slot")
        assert(reader_widget:handleEvent(CTX.Event:new("FullRefresh")) == true, "FullRefresh not handled")
        CTX.UIManager:sendEvent(CTX.Event:new("FullRefresh"))
        H.pumpUiLoop(function() return false end, 0.12)
    end)

    setPersistedRemote(false)
    assert(reader_widget:_isRemoteControlEnabled() == false, "failed to restore remote_control_enabled = false")
    assert(ok_test, tostring(err_test))
    groundtruth.remote_control_checked = true
end

function H.verifyServerOffloadAndCloudSync(plugin, reader_widget)
    local api_client = plugin:_getApiClient()
    assert(type(api_client) == "table", "api_client missing during offload/cloud-sync check")
    local caps = H.waitAuthCapabilitiesReady(plugin) or api_client.parsed_capabilities or {}
    local has_offload, has_ko_settings = (caps.offload_enabled == true), (caps.koreader_settings == true)
    groundtruth.server_capabilities = { koreader_settings = has_ko_settings, offload_enabled = has_offload }

    if has_offload then
        local eff = reader_widget:getEffectiveSettings()
        assert(type(eff.server_offload) == "table" and eff.server_offload.mode == "auto",
            "expected default server_offload.mode == 'auto'")
        local found_meta = nil
        if type(reader_widget.raw_cache) == "table" then
            for key, entry in pairs(reader_widget.raw_cache) do
                if type(key) == "string" and key:find(":eink:", 1, true)
                    and type(entry) == "table" and type(entry.meta) == "table" then
                    found_meta = entry.meta
                    break
                end
            end
        end
        if not found_meta and reader_widget.page_source then
            local slot = reader_widget:getCurrentSlot()
            local item = slot and slot.items and slot.items[1] or { page = 1 }
            local profile = reader_widget:_buildRenderProfile(slot, "interactive", item.page, item)
            assert(type(profile.offload_plan) == "table" and profile.offload_plan.enabled == true,
                "expected active offload_plan when server advertises eink_offload_v1")
            local done, f_ok, f_meta, f_err = false, false, nil, nil
            reader_widget.page_source:fetchSlotBytes(reader_widget:getBookId(), item, profile,
                function(ok, _b, meta, err) f_ok, f_meta, f_err, done = ok, meta, err, true end)
            H.pumpUiLoop(function() return done end, 10.0)
            assert(done and f_ok and type(f_meta) == "table", "live eink=1 fetch failed: " .. tostring(f_err))
            found_meta = f_meta
        end
        assert(type(found_meta) == "table" and type(found_meta.offload_preset) == "string"
            and found_meta.offload_preset ~= "" and found_meta.offload_fallback ~= true,
            "missing valid X-MA-Offload-Preset or unexpected fallback in live eink=1 response")
        local aops = type(found_meta.applied_ops) == "table" and found_meta.applied_ops or {}
        assert(aops.cropped or aops.rotated or aops.filtered or aops.fitted or aops.dithered,
            "expected >= 1 parsed X-MA-Applied-Ops flag in live eink=1 response")
        groundtruth.offload_live_verified, groundtruth.offload_live_preset = true, found_meta.offload_preset
    else
        groundtruth.offload_live_verified = false
    end

    if has_ko_settings then
        local rs = reader_widget.reader_settings
        assert(type(rs) == "table" and type(rs.flushSyncNow) == "function"
            and type(rs.pullFromCloud) == "function", "reader_settings missing flushSyncNow/pullFromCloud")
        assert(rs:setSetting("global", nil, "show_tap_guide", false))
        assert(rs:setSetting("device", nil, "theme_mode", "follow_host"))
        local flush_done, flush_ok, flush_data = false, false, nil
        rs:flushSyncNow(function(ok, data) flush_ok, flush_data, flush_done = ok == true, data, true end)
        H.pumpUiLoop(function() return flush_done end, 10.0)
        assert(flush_done and flush_ok and not (type(flush_data) == "table" and flush_data.degraded == true),
            "koreader.* flushSyncNow failed or degraded: " .. tostring(flush_data))
        local pull_done, pull_ok, pull_err = false, false, nil
        rs:pullFromCloud(function(ok, data) pull_ok, pull_err, pull_done = ok == true, data, true end)
        H.pumpUiLoop(function() return pull_done end, 10.0)
        assert(pull_done and pull_ok and api_client.cloud_settings_supported == true,
            "koreader.* pullFromCloud failed: " .. tostring(pull_err))
        groundtruth.koreader_cloud_sync_verified = true
    else
        groundtruth.koreader_cloud_sync_verified = false
    end
end

function H.verifyProxyTunnelLive(plugin)
    if not CFG.proxy_url then return end
    local api_client = plugin:_getApiClient()
    assert(type(api_client) == "table" and type(api_client.setProxyConfig) == "function"
        and type(api_client.testProxyConnection) == "function", "api_client missing proxy API")
    local done, res = false, nil
    api_client:setProxyConfig({ mode = "always", url = CFG.proxy_url })
    local ok_call, call_err = pcall(function()
        api_client:testProxyConnection(CFG.server_url, {}, function(a, b)
            res = type(a) == "table" and a or (type(b) == "table" and b or { ok = a == true })
            done = true
        end)
        H.pumpUiLoop(function() return done end, 10.0)
    end)
    api_client:setProxyConfig({ mode = "off" })
    assert(ok_call, "proxy tunnel probe threw: " .. tostring(call_err))
    assert(done and type(res) == "table" and res.ok == true and res.status == 200
        and res.service == "mangaalpha" and res.via_proxy == true,
        string.format("proxy tunnel E2E failed: ok=%s status=%s service=%s err=%s",
            tostring(res and res.ok), tostring(res and res.status),
            tostring(res and res.service), tostring(res and res.error)))
    groundtruth.proxy_tunnel_e2e_ok = true
end

local function waitGridCoversLoaded(owner)
    H.pumpUiLoop(function()
        local cards = owner.grid and owner.grid.cards
        if type(cards) ~= "table" or #cards < 1 then return false end
        for i = 1, #cards do
            if cards[i].cover_bb == nil then return false end
        end
        return true
    end, 6.0)
    H.pumpUiLoop(function() return false end, 0.35)
end

local function bootstrapUnpackedPlugin()
    assert(CFG.plugin_zip ~= "", "MA_E2E_PLUGIN_ZIP is required in MA_E2E_MODE=full")
    H.unzipPackage(CFG.plugin_zip, CTX.isolated_plugins_dir)
    local unpacked_root = CTX.isolated_plugins_dir .. "/mangaalpha.koplugin"
    assert(lfs.attributes(unpacked_root .. "/main.lua", "mode") == "file",
        "unpacked zip missing mangaalpha.koplugin/main.lua")

    local auth_txt = unpacked_root .. "/mangaalpha.txt"
    local af = assert(io.open(auth_txt, "wb"))
    assert(af:write(CFG.server_url .. "\n" .. CFG.api_key .. "\n"))
    af:close()

    _G.G_reader_settings:saveSetting("extra_plugin_paths", { CTX.isolated_plugins_dir })
    local enabled = CTX.PluginLoader:loadPlugins()
    local ma_mod = H.findLoadedPlugin(enabled, "mangaalpha", CTX.isolated_plugins_dir)
    assert(ma_mod ~= nil, "PluginLoader failed to discover unpacked mangaalpha.koplugin")

    H.runRealApiProbe()
    local fm_stub = { menu = { registerToMainMenu = function() end } }
    local ok_inst, plugin = CTX.PluginLoader:createPluginInstance(ma_mod, { ui = fm_stub })
    assert(ok_inst and type(plugin) == "table", "PluginLoader failed to instantiate mangaalpha: " .. tostring(plugin))

    local auth_burned = lfs.attributes(auth_txt) == nil
    groundtruth.auth_txt_burned = auth_burned
    assert(auth_burned, "expected mangaalpha.txt to be burned after automatic import")

    local shell = plugin:openBookshelf()
    assert(type(shell) == "table", "plugin:openBookshelf() returned nil")
    assert(H.pumpUiLoop(function()
        return shell.grid and type(shell.grid.cards) == "table" and #shell.grid.cards >= 1
    end, 15.0), "bookshelf grid failed to load items over real HTTP")
    waitGridCoversLoaded(shell)

    local shelf_expected = {}
    local shelf_items = (type(shell.items) == "table" and shell.items) or {}
    for i = 1, math.min(6, #shelf_items) do
        local it = shelf_items[i]
        if type(it) == "table" then H.appendNonEmptyText(shelf_expected, it.title or it.name) end
    end
    for i = 1, math.min(6, #shell.grid.cards) do
        local card = shell.grid.cards[i]
        if type(card) == "table" and type(card.item) == "table" then
            H.appendNonEmptyText(shelf_expected, card.item.title or card.item.name)
        end
    end
    return plugin, shell, shelf_expected
end

local function openFirstSeriesDetail(shell)
    local card1 = shell.grid.cards[1]
    assert(card1 and card1.dimen and card1.dimen.w > 0, "first bookshelf card lacks painted dimen")
    CTX.UIManager:sendEvent(H.makeTapEvent(card1.dimen.x + card1.dimen.w / 2, card1.dimen.y + card1.dimen.h / 2))
    assert(H.pumpUiLoop(function()
        local top = CTX.UIManager:getTopmostVisibleWidget()
        return top ~= nil and top ~= shell and type(top.books) == "table" and #top.books >= 1
    end, 15.0), "series detail view failed to open and load books over real HTTP")

    local detail_widget = CTX.UIManager:getTopmostVisibleWidget()
    waitGridCoversLoaded(detail_widget)

    local detail_expected = H.extractDynamicTextsFromSeries(detail_widget.series or detail_widget.item)
    local sid = (type(detail_widget.series) == "table" and detail_widget.series.id)
        or (type(detail_widget.item) == "table" and detail_widget.item.id)
        or detail_widget.series_id
    if type(sid) == "string" and sid ~= "" then
        local api_texts = H.extractDynamicTextsFromSeries(H.fetchJsonApi("/api/v1/series/" .. sid))
        for i = 1, #api_texts do H.appendNonEmptyText(detail_expected, api_texts[i]) end
    end
    return detail_widget, detail_expected
end

local function runSelfTestMode()
    H.copyDirRecursive(H.resolveCanaryDir(), CTX.isolated_plugins_dir .. "/selftest_canary.koplugin")
    _G.G_reader_settings:saveSetting("extra_plugin_paths", { CTX.isolated_plugins_dir })
    local canary_mod = H.findLoadedPlugin(CTX.PluginLoader:loadPlugins(), "selftest_canary", CTX.isolated_plugins_dir)
    assert(canary_mod ~= nil, "PluginLoader failed to discover selftest_canary.koplugin")

    local fm_stub = { menu = { registerToMainMenu = function() end } }
    local ok_inst, canary = CTX.PluginLoader:createPluginInstance(canary_mod, { ui = fm_stub })
    assert(ok_inst and type(canary) == "table", "PluginLoader failed to instantiate selftest_canary: " .. tostring(canary))

    H.runRealApiProbe()
    local widget = canary:showCanary()
    assert(type(widget) == "table", "canary:showCanary() returned nil")

    local check_cal = CTX.has_color or (CFG.platform == "kobo")
    local function capCanary(fname, step)
        H.captureScreen(fname, {
            step = step, expected_texts = widget.expected_texts,
            expect_color_calibration = check_cal, calibration_blocks = widget.calibration_blocks,
            rendered_text_mismatch = widget.rendered_text_mismatch == true,
        })
    end
    capCanary("01_canary_boot.png", "canary_boot")
    CTX.UIManager:sendEvent(H.makeTapEvent(CTX.sw / 2, CTX.sh / 2))
    assert(widget.tap_count == 1, "expected canary tap_count == 1 after real Gesture tap, got: " .. tostring(widget.tap_count))
    assert(widget.health_ok == true, "expected real HTTP /health probe to succeed on canary tap")
    capCanary("02_canary_after_tap.png", "canary_after_tap")

    groundtruth.expect_color_calibration = check_cal
    groundtruth.calibration_blocks = widget.calibration_blocks
    groundtruth.expected_texts = widget.expected_texts
    groundtruth.rendered_text_mismatch = widget.rendered_text_mismatch == true
    groundtruth.tap_count = widget.tap_count
    CTX.UIManager:close(widget)
    CTX.PluginLoader:finalize()
end

local function runCageMode()
    local plugin, shell, shelf_expected = bootstrapUnpackedPlugin()
    H.captureScreen("01_bookshelf.png", { step = "bookshelf", expected_texts = shelf_expected })
    local detail_widget, detail_expected = openFirstSeriesDetail(shell)
    H.captureScreen("02_detail.png", { step = "series_detail", expected_texts = detail_expected })

    local geom_book = CFG.special_geom_book_id and H.fetchJsonApi("/api/v1/books/" .. CFG.special_geom_book_id) or nil
    local target_book, target_books, target_idx = geom_book, detail_widget.books, 1
    if not target_book then
        for i = 1, #detail_widget.books do
            if not H.isEpubBookItem(detail_widget.books[i]) then target_idx = i; break end
        end
        target_book = detail_widget.books[target_idx]
    else
        target_books, target_idx = { target_book }, 1
    end
    assert(target_book ~= nil, "cage mode has no readable comic book")

    shell:openBook(target_book, { books = target_books, index = target_idx })
    local reader_ready = H.pumpUiLoop(function()
        local top = CTX.UIManager:getTopmostVisibleWidget()
        return top ~= nil and top ~= detail_widget and top ~= shell and H.isReaderReady(top)
    end, 15.0)
    assert(reader_ready, "cage mode StreamReader failed to fetch and decode page 1")
    H.pumpUiLoop(function() return false end, 0.25)

    local reader_widget = CTX.UIManager:getTopmostVisibleWidget()
    -- Always anchor cage-mode reader evidence at page 1 so prior stack progress never leaks across cages.
    H.navigateReaderToPage(reader_widget, 1)
    H.measurePluginTelemetry(reader_widget)

    H.captureScreen("03_reader_page.png", {
        step = "reader_page",
        expected_texts = {},
    })

    -- Turn 1~2 pages to exercise hardware refresh & swipe governor
    if type(reader_widget.nextSlot) == "function" then
        pcall(reader_widget.nextSlot, reader_widget)
        H.pumpUiLoop(function() return H.isReaderReady(reader_widget) end, 8.0)
        H.pumpUiLoop(function() return false end, 0.25)
    end
    if type(reader_widget.nextSlot) == "function" then
        pcall(reader_widget.nextSlot, reader_widget)
        H.pumpUiLoop(function() return H.isReaderReady(reader_widget) end, 8.0)
        H.pumpUiLoop(function() return false end, 0.25)
    end

    H.captureScreen("04_reader_page_turn.png", {
        step = "reader_page_turn",
        expected_texts = {},
    })

    -- On color closed e-ink stacks (e.g. Kobo Libra Colour 32bpp/16bpp, Kindle Colorsoft),
    -- turn to page 4 of the special geometry/color calibration book and capture 04b_color_cal.png
    -- so both the stack verifier and verify-visual-groundtruth.py verify zero R/B channel swap.
    if CTX.has_color == true and CFG.special_geom_book_id ~= ""
        and tostring(target_book.id or "") == CFG.special_geom_book_id then
        H.navigateReaderToPage(reader_widget, 4)
        H.captureScreen("04b_color_cal.png", {
            step = "color_cal",
            expected_texts = {},
            expect_color_calibration = true,
        })
    end

    H.closeWidget(reader_widget)
    H.closeWidget(detail_widget)

    if type(shell.switchTab) == "function" then
        shell:switchTab("settings")
        H.pumpUiLoop(function() return shell.active_tab == "settings" end, 2.0)
        H.pumpUiLoop(function() return false end, 0.25)
        H.captureScreen("05_bookshelf_settings.png", {
            step = "bookshelf_settings",
            expected_texts = { "搜索漫画", "退出 MangaAlpha", "账户", "显示", "插件" },
        })
    end

    if type(plugin.onExit) == "function" then
        plugin:onExit()
    end
    CTX.PluginLoader:finalize()
end

local function runFullMode()
    local plugin, shell, shelf_expected = bootstrapUnpackedPlugin()
    H.waitAuthCapabilitiesReady(plugin)

    assert(type(shell.TABS) == "table" and #shell.TABS == 6 and shell.TABS[6] == "settings",
        "expected 6-Tab EinkShell with settings as 6th tab, got: " .. tostring(shell.TABS and #shell.TABS))
    assert(type(shell._status_bar) == "table", "expected top system status bar widget on EinkShell")
    local st_left = type(shell._formatStatusTime) == "function" and shell:_formatStatusTime() or ""
    local st_right = type(shell._formatStatusRight) == "function" and shell:_formatStatusRight() or ""
    assert(type(st_left) == "string" and st_left ~= "", "expected top system status bar time text")
    assert(type(st_right) == "string" and st_right ~= "", "expected top system status bar Wi-Fi/battery text")
    if CTX.sh > CTX.sw and CTX.sh >= 1200 and type(shell.grid_layout) == "table" then
        assert((tonumber(shell.grid_layout.rows) or 0) >= 2,
            string.format("expected >=7\" portrait bookshelf >= 2 rows (avoid half-blank shelf), got %sx%s",
                tostring(shell.grid_layout.rows), tostring(shell.grid_layout.cols)))
    end

    H.captureScreen("01_bookshelf.png", {
        step = "bookshelf",
        expected_texts = shelf_expected,
    })

    local detail_widget, detail_expected = openFirstSeriesDetail(shell)
    local d_ps = math.max(1, (detail_widget.grid_layout and detail_widget.grid_layout.page_size) or 1)
    local d_total = tonumber(detail_widget.total_elements) or #(detail_widget.books or {})
    local expected_pages = math.max(1, math.ceil(d_total / d_ps))
    assert(detail_widget.total_pages == expected_pages,
        string.format("DetailView total_pages mismatch: got %s expected %d (total=%d page_size=%d)",
            tostring(detail_widget.total_pages), expected_pages, d_total, d_ps))
    if CTX.sw == 1404 and CTX.sh == 1872 and detail_widget.grid_layout then
        assert(detail_widget.grid_layout.rows >= 2 and detail_widget.grid_layout.cols >= 3,
            string.format("expected 7.8\" DetailView >= 2x3 grid, got %dx%d",
                tonumber(detail_widget.grid_layout.rows) or 0,
                tonumber(detail_widget.grid_layout.cols) or 0))
    end

    H.captureScreen("02_detail.png", {
        step = "series_detail",
        expected_texts = detail_expected,
    })

    local comic_idx = 1
    for i = 1, #detail_widget.books do
        if not H.isEpubBookItem(detail_widget.books[i]) then
            comic_idx = i
            break
        end
    end
    local first_book = detail_widget.books[comic_idx]
    assert(first_book ~= nil, "detail view has no books")
    shell:openBook(first_book, { books = detail_widget.books, index = comic_idx })

    local reader_ready = H.pumpUiLoop(function()
        local top = CTX.UIManager:getTopmostVisibleWidget()
        return top ~= nil and top ~= detail_widget and top ~= shell and H.isReaderReady(top)
    end, 15.0)
    assert(reader_ready, "StreamReader failed to fetch and decode page 1 over real HTTP")
    H.pumpUiLoop(function() return false end, 0.25)

    local reader_widget = CTX.UIManager:getTopmostVisibleWidget()
    -- Always anchor cage-mode reader evidence at page 1 so prior stack progress never leaks across cages.
    H.navigateReaderToPage(reader_widget, 1)
    H.measurePluginTelemetry(reader_widget)

    H.captureScreen("03_reader_page.png", {
        step = "reader_page",
        expected_texts = {},
    })
    assert(reader_widget._last_paint_layout ~= nil, "StreamReader did not paint decoded page onto Screen.bb")
    local eff_r = (type(reader_widget.getEffectiveSettings) == "function" and reader_widget:getEffectiveSettings())
        or reader_widget.settings or {}
    assert(eff_r.show_page_number == false,
        "expected default show_page_number == false, got: " .. tostring(eff_r.show_page_number))
    if CTX.is_synthetic_server and CTX.sw >= 1000 and CTX.sh > CTX.sw
        and type(reader_widget._last_paint_layout.rect) == "table" then
        local pr = reader_widget._last_paint_layout.rect
        local filled_w = (tonumber(pr.w) or 0) >= math.floor(CTX.sw * 0.90)
        local filled_h = (tonumber(pr.h) or 0) >= math.floor(CTX.sh * 0.90)
        assert(filled_w or filled_h,
            string.format("expected small synthetic page to upscale flush to %dx%d viewport, got painted %sx%s",
                CTX.sw, CTX.sh, tostring(pr.w), tostring(pr.h)))
    end

    H.verifyReaderNightModePreserveStash(reader_widget)
    H.verifyRemoteControlEvents(reader_widget)
    H.verifyServerOffloadAndCloudSync(plugin, reader_widget)

    local function getReaderChrome(rw)
        return rw.chrome or rw._chrome
    end

    CTX.UIManager:sendEvent(H.makeTapEvent(CTX.sw / 2, CTX.sh / 2))
    H.pumpUiLoop(function()
        local ch = getReaderChrome(reader_widget)
        return reader_widget.chrome_visible == true
            or (ch and type(ch.isBarsVisible) == "function" and ch:isBarsVisible())
    end, 2.0)
    H.captureScreen("04_reader_chrome.png", {
        step = "reader_chrome",
        expected_texts = {},
    })

    local ch_now = getReaderChrome(reader_widget)
    if ch_now and type(ch_now.hideBars) == "function" then
        ch_now:hideBars()
    elseif reader_widget.chrome_visible and type(reader_widget.hideChrome) == "function" then
        reader_widget:hideChrome()
    end
    if type(reader_widget.nextSlot) == "function" then
        pcall(reader_widget.nextSlot, reader_widget)
        H.pumpUiLoop(function() return H.isReaderReady(reader_widget) end, 6.0)
        H.pumpUiLoop(function() return false end, 0.35)
    end

    ch_now = getReaderChrome(reader_widget)
    if ch_now and type(ch_now.openSettingsDrawer) == "function" then
        pcall(ch_now.openSettingsDrawer, ch_now)
        H.pumpUiLoop(function() return false end, 0.3)
        H.captureScreen("05_reader_settings_drawer.png", {
            step = "reader_settings_drawer",
            expected_texts = {},
        })
        local sheet = ch_now.active_settings_sheet
        if type(sheet) == "table" and type(sheet.sheet_dimen) == "table" then
            local orig_y = sheet.sheet_dimen.y
            local orig_h = sheet.sheet_dimen.h
            local total_p = (type(sheet.pages) == "table" and #sheet.pages)
                or tonumber(sheet.total_pages)
                or 1
            if total_p > 1 and type(sheet.setPage) == "function" then
                sheet:setPage(total_p)
                H.pumpUiLoop(function() return false end, 0.25)
                assert(sheet.page == total_p, "settings sheet failed to turn to last page")
                assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                    string.format("MonoBottomSheet height jumped on page %d: (%d,%d) -> (%d,%d)",
                        sheet.page, orig_y, orig_h, sheet.sheet_dimen.y, sheet.sheet_dimen.h))
                H.captureScreen("05b_reader_settings_page3.png", {
                    step = "reader_settings_page3",
                    expected_texts = {},
                })
            end
            if type(ch_now.selectSettingsTab) == "function" then
                ch_now:selectSettingsTab(1)
                H.pumpUiLoop(function() return false end, 0.25)
                assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                    "MonoBottomSheet height jumped switching to 常规 tab")
                local gen_pages = (type(sheet.pages) == "table" and #sheet.pages)
                    or tonumber(sheet.total_pages)
                    or 1
                if gen_pages > 1 and type(sheet.setPage) == "function" then
                    sheet:setPage(gen_pages)
                    H.pumpUiLoop(function() return false end, 0.25)
                    assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                        "MonoBottomSheet height jumped turning to 常规 tab last page")
                end
                local gen_expected = {}
                local visible_blocks = type(sheet.pages) == "table" and sheet.pages[sheet.page] or nil
                if type(visible_blocks) == "table" then
                    local key_labels = {
                        show_page_number = "显示底部页码",
                        full_refresh_policy = "每1页",
                        swipe_animation = "分段刷新",
                        native_frontlight = "打开设备原生前光/色温面板",
                    }
                    for i = 1, #visible_blocks do
                        local b = visible_blocks[i]
                        local lbl = type(b) == "table" and key_labels[b.key]
                        if lbl then
                            gen_expected[#gen_expected + 1] = lbl
                        end
                    end
                end
                if #gen_expected == 0 then
                    gen_expected = { "分段刷新", "每1页", "显示底部页码" }
                end
                H.captureScreen("05c_reader_settings_general.png", {
                    step = "reader_settings_general",
                    expected_texts = gen_expected,
                })
                ch_now:selectSettingsTab(2)
                H.pumpUiLoop(function() return false end, 0.25)
                assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                    "MonoBottomSheet height jumped switching to 色彩滤镜 tab")
            end
        end
        if type(ch_now.dismissTopLayer) == "function" then
            pcall(ch_now.dismissTopLayer, ch_now)
        end
        if CFG.platform == "desktop" then
            local ok_nd, err_nd = pcall(function()
                pcall(H.navigateReaderToPage, reader_widget, 1)
                CTX.Screen.night_mode = false
                H.setThemeModeSynced(shell, "dark")
                if type(ch_now.syncFromReader) == "function" then pcall(ch_now.syncFromReader, ch_now) end
                pcall(ch_now.openSettingsDrawer, ch_now)
                CTX.UIManager:setDirty("all", "full")
                H.pumpUiLoop(function() return false end, 0.3)
                H.captureScreen("07c_reader_night_drawer.png", { step = "reader_night_drawer", expected_texts = {} })
            end)
            if type(ch_now.dismissTopLayer) == "function" then pcall(ch_now.dismissTopLayer, ch_now) end
            CTX.Screen.night_mode = false
            H.setThemeModeSynced(shell, "follow_host")
            if type(ch_now.syncFromReader) == "function" then pcall(ch_now.syncFromReader, ch_now) end
            CTX.UIManager:setDirty("all", "full")
            H.pumpUiLoop(function() return false end, 0.15)
            assert(ok_nd, "reader night drawer capture failed: " .. tostring(err_nd))
        end
    end

    if type(reader_widget.enterQuadrantZoom) == "function" then
        pcall(reader_widget.enterQuadrantZoom, reader_widget)
    end
    H.pumpUiLoop(function() return false end, 0.25)
    H.captureScreen("06_reader_lut_zoom.png", {
        step = "reader_lut_zoom",
        expected_texts = {},
    })

    H.closeWidget(reader_widget)
    if detail_widget and detail_widget ~= shell then
        H.closeWidget(detail_widget)
    end

    if type(shell.switchTab) == "function" then
        shell:switchTab("settings")
        H.pumpUiLoop(function() return shell.active_tab == "settings" end, 2.0)
        H.pumpUiLoop(function() return false end, 0.25)
        H.captureScreen("07_bookshelf_settings.png", {
            step = "bookshelf_settings",
            expected_texts = { "搜索漫画", "退出 MangaAlpha", "账户", "显示", "插件" },
        })
        if CFG.platform == "desktop" and type(shell._embedded_settings) == "table" then
            local sv = shell._embedded_settings
            local ok_en, err_en = pcall(function()
                if type(sv.setPage) == "function" then sv:setPage("display") end
                if type(sv.setLanguage) == "function" then sv:setLanguage("en") end
                CTX.UIManager:setDirty("all", "full"); H.pumpUiLoop(function() return false end, 0.25)
                H.captureScreen("07d_bookshelf_settings_en.png", { step = "bookshelf_settings_en",
                    expected_texts = { "Search", "Exit MangaAlpha", "Account", "Display", "Plugin" } })
                if type(sv.setDevicePref) == "function" then
                    sv:setDevicePref("text_scale", 1.30)
                    for _i, pg in ipairs({ "account", "display", "plugin" }) do
                        if type(sv.setPage) == "function" then sv:setPage(pg) end
                        H.pumpUiLoop(function() return false end, 0.1)
                    end
                end
                groundtruth.i18n_en_smoke_ok = true
            end)
            if type(sv.setDevicePref) == "function" then pcall(sv.setDevicePref, sv, "text_scale", 1.0) end
            if type(sv.setLanguage) == "function" then pcall(sv.setLanguage, sv, "auto") end
            if type(sv.setPage) == "function" then pcall(sv.setPage, sv, "account") end
            CTX.UIManager:setDirty("all", "full"); H.pumpUiLoop(function() return false end, 0.15)
            assert(ok_en, "English live i18n smoke failed: " .. tostring(err_en))
        end
        shell:switchTab("home")
        H.pumpUiLoop(function() return shell.active_tab == "home" end, 2.0)
        H.verifyNightModeAndMediaInvert(shell)
    end

    -- Special geometry calibration book (4~8 pages) and special multilingual EPUB book
    local special_geom_book, special_epub_book = H.findSpecialBooks()
    if special_geom_book ~= nil then H.runSpecialGeometryJourney(shell, special_geom_book)
    elseif CFG.special_geom_book_id then
        error("MA_E2E_SPECIAL_GEOM_BOOK_ID specified (" .. CFG.special_geom_book_id .. ") but book not found")
    end
    if special_epub_book ~= nil then H.runEpubHandoff(shell, special_epub_book)
    elseif CFG.special_epub_book_id then
        error("MA_E2E_SPECIAL_EPUB_BOOK_ID specified (" .. CFG.special_epub_book_id .. ") but book not found")
    end

    local diag, api_client = plugin:_getDiag(), plugin:_getApiClient()
    if diag and api_client and type(diag.uploadNow) == "function" then
        local probe_done, probe_ok = false, false
        diag:uploadNow(api_client, "e2e-full-" .. CFG.profile, nil, function(ok)
            probe_ok, probe_done = (ok == true), true
        end)
        H.pumpUiLoop(function() return probe_done end, 10.0)
        groundtruth.diag_probe_uploaded = probe_ok
    end

    H.verifyProxyTunnelLive(plugin)

    -- Only assert /_test/state when explicitly running against synthetic server (MA_E2E_IS_SYNTHETIC=1).
    if CFG.is_synthetic_env then
        local ok_st, code_st, body_st = H.realHttpGet(CFG.server_url .. "/_test/state")
        assert(ok_st and code_st == 200, "failed to query synthetic /_test/state")
        assert(body_st:find('"forbidden_header_violations":[]', 1, true)
            or body_st:find('"forbidden_header_violations": []', 1, true),
            "INVARIANT §1.3 violation: server observed forbidden Origin/Referer/Sec-Fetch-Site header!")
    end

    if type(plugin.onExit) == "function" then plugin:onExit() end
    CTX.PluginLoader:finalize()
end

local ok_all, err_all = xpcall(function()
    if CFG.mode == "selftest" then runSelfTestMode()
    elseif CFG.mode == "full" then
        if CFG.journey_profile == "cage" then runCageMode() else runFullMode() end
    else error("unsupported MA_E2E_MODE: " .. tostring(CFG.mode)) end
end, debug.traceback)

if not ok_all then
    groundtruth.crash_count, groundtruth.crash_error = 1, tostring(err_all)
    pcall(H.writeJsonFile, CFG.out_dir .. "/journey_groundtruth.json", groundtruth)
    if type(CTX.Device.exit) == "function" then pcall(CTX.Device.exit, CTX.Device) end
    io.stderr:write("KOREADER E2E FAILED (" .. CFG.mode .. "/" .. CFG.journey_profile .. "):\n" .. tostring(err_all) .. "\n")
    os.exit(1)
end

-- Always persist journey_groundtruth.json and flush stdout BEFORE Device:exit() / os.exit(0, false)!
H.writeJsonFile(CFG.out_dir .. "/journey_groundtruth.json", groundtruth)
print(string.format(
    "KOREADER_E2E_OK mode=%s journey=%s platform=%s profile=%s stack=%s ram_tier=%s swipe=%s screen=%dx%d screenshots=%d",
    CFG.mode, CFG.journey_profile, CFG.platform, CFG.profile,
    tostring(CFG.stack_id or "none"), tostring(groundtruth.ram_tier or "unknown"),
    tostring(groundtruth.swipe_path or "unknown"), CTX.sw, CTX.sh, #groundtruth.screenshots
))
if type(CTX.Device.exit) == "function" then pcall(CTX.Device.exit, CTX.Device) end
io.stdout:flush()
io.stderr:flush()
-- Explicit clean exit avoids glibc 2.36 dlclose() ordering crash on older Kobo ARMv7 .so libs during lua_close().
os.exit(0, false)
