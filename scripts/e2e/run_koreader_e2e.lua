-- MangaAlpha KOReader Zero-Mock Runtime E2E Journey Driver (AGPL-3.0)
-- Bootstraps real KOReader (setupkoenv, Device, CanvasContext, Screen, UIManager, PluginLoader)
-- and runs either Stage-A harness selftest (selftest_canary.koplugin) or Stage-B full package E2E
-- (unpacked mangaalpha.koplugin.zip) against a real HTTP server over real OS sockets/subprocesses.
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
local http
local ltn12
local socketutil

local function dirname(path)
    if type(path) ~= "string" then
        return "."
    end
    local clean = path:gsub("/+$", "")
    return clean:match("^(.*)/[^/]+$") or "."
end

local function mkdirRecursive(dir)
    if type(dir) ~= "string" or dir == "" or dir == "." or dir == "/" then
        return true
    end
    local clean = dir:gsub("/+$", "")
    local attr = lfs.attributes(clean)
    if attr then
        return attr.mode == "directory"
    end
    mkdirRecursive(dirname(clean))
    return lfs.mkdir(clean) ~= nil or lfs.attributes(clean, "mode") == "directory"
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

local function copyFile(src, dst)
    local rf = assert(io.open(src, "rb"), "failed to open source file: " .. tostring(src))
    local data = rf:read("*a")
    rf:close()
    assert(mkdirRecursive(dirname(dst)), "failed to create parent dir for: " .. tostring(dst))
    local wf = assert(io.open(dst, "wb"), "failed to open dest file: " .. tostring(dst))
    assert(wf:write(data))
    wf:close()
end

local function copyDirRecursive(src_dir, dst_dir)
    assert(mkdirRecursive(dst_dir), "failed to create dir: " .. tostring(dst_dir))
    for entry in lfs.dir(src_dir) do
        if entry ~= "." and entry ~= ".." then
            local s = src_dir .. "/" .. entry
            local d = dst_dir .. "/" .. entry
            local mode = lfs.attributes(s, "mode")
            if mode == "directory" then
                copyDirRecursive(s, d)
            elseif mode == "file" then
                copyFile(s, d)
            end
        end
    end
end

local function shellQuote(str)
    return "'" .. tostring(str):gsub("'", "'\\''") .. "'"
end

local function unzipPackage(zip_path, dest_dir)
    assert(lfs.attributes(zip_path, "mode") == "file", "plugin zip not found: " .. tostring(zip_path))
    assert(mkdirRecursive(dest_dir), "failed to create unzip target dir: " .. tostring(dest_dir))
    local cmd = string.format("unzip -q -o %s -d %s", shellQuote(zip_path), shellQuote(dest_dir))
    local rc = os.execute(cmd)
    if rc == 0 or rc == true then
        return true
    end
    -- Fallback to python3 stdlib zipfile if unzip binary is unavailable.
    local py_cmd = string.format(
        "python3 -c \"import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])\" %s %s",
        shellQuote(zip_path),
        shellQuote(dest_dir)
    )
    local py_rc = os.execute(py_cmd)
    assert(py_rc == 0 or py_rc == true, "failed to unzip plugin archive: " .. tostring(zip_path))
    return true
end

local function jsonEscape(str)
    return (tostring(str):gsub('[\\"\b\f\n\r\t%z\001-\031]', function(ch)
        local map = {
            ["\\"] = "\\\\",
            ['"'] = '\\"',
            ["\b"] = "\\b",
            ["\f"] = "\\f",
            ["\n"] = "\\n",
            ["\r"] = "\\r",
            ["\t"] = "\\t",
        }
        return map[ch] or string.format("\\u%04x", ch:byte(1))
    end))
end

local function encodeJson(val)
    local t = type(val)
    if val == nil then
        return "null"
    elseif t == "boolean" then
        return val and "true" or "false"
    elseif t == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            return "null"
        end
        return tostring(val)
    elseif t == "string" then
        return '"' .. jsonEscape(val) .. '"'
    elseif t == "table" then
        local count = 0
        local max_idx = 0
        local is_array = true
        for k in pairs(val) do
            count = count + 1
            if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
                is_array = false
            elseif k > max_idx then
                max_idx = k
            end
        end
        if is_array and max_idx == count then
            local parts = {}
            for i = 1, max_idx do
                parts[i] = encodeJson(val[i])
            end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(val) do
            keys[#keys + 1] = tostring(k)
        end
        table.sort(keys)
        local parts = {}
        for i = 1, #keys do
            local k = keys[i]
            parts[i] = '"' .. jsonEscape(k) .. '":' .. encodeJson(val[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

local function writeJsonFile(path, tbl)
    assert(mkdirRecursive(dirname(path)))
    local tmp = path .. ".tmp"
    local fh = assert(io.open(tmp, "wb"))
    assert(fh:write(encodeJson(tbl) .. "\n"))
    fh:close()
    assert(os.rename(tmp, path))
end

local function realHttpGet(url, extra_headers)
    local chunks = {}
    local headers = {}
    if type(extra_headers) == "table" then
        for k, v in pairs(extra_headers) do
            headers[k] = v
        end
    end
    socketutil:set_timeout(5, 10)
    local ok, _res, code, resp_headers = pcall(http.request, {
        url = url,
        method = "GET",
        headers = headers,
        sink = ltn12.sink.table(chunks),
    })
    -- INVARIANT(§1.3): Always reset socketutil timeout outside pcall.
    socketutil:reset_timeout()
    if not ok then
        return false, 0, tostring(_res), {}
    end
    return true, tonumber(code) or 0, table.concat(chunks), resp_headers or {}
end

local function resolveCanaryDir()
    local env_dir = os.getenv("MA_E2E_CANARY_DIR")
    if env_dir and env_dir ~= "" then
        return env_dir
    end
    if ABS_SCRIPT_PATH ~= "" then
        local candidate = dirname(ABS_SCRIPT_PATH) .. "/fixtures/selftest_canary.koplugin"
        if lfs.attributes(candidate, "mode") == "directory" then
            return candidate
        end
    end
    error("MA_E2E_CANARY_DIR not set and could not auto-detect selftest_canary.koplugin")
end

-- Read E2E runtime configuration from environment
local E2E_MODE = os.getenv("MA_E2E_MODE") or "selftest"
local SERVER_URL = assert(os.getenv("MA_E2E_SERVER_URL"), "MA_E2E_SERVER_URL is required"):gsub("/+$", "")
local API_KEY = os.getenv("MA_E2E_API_KEY") or "fk115_synth_01"
local OUT_DIR = assert(os.getenv("MA_E2E_OUT_DIR"), "MA_E2E_OUT_DIR is required"):gsub("/+$", "")
local PROFILE = os.getenv("MA_E2E_PROFILE") or os.getenv("KOREADER_HEADLESS_PROFILE") or "unknown"
local PLATFORM = os.getenv("MA_E2E_PLATFORM") or "desktop"
local PLUGIN_ZIP = os.getenv("MA_E2E_PLUGIN_ZIP") or ""
local INJECT_MISSING_CHAR = os.getenv("MA_SELFTEST_INJECT_MISSING_CHAR") or ""

assert(mkdirRecursive(OUT_DIR), "failed to create MA_E2E_OUT_DIR: " .. OUT_DIR)
local isolated_plugins_dir = OUT_DIR .. "/_isolated_plugins"
local isolated_settings_path = OUT_DIR .. "/_ko_settings.reader.lua"
removeRecursive(isolated_plugins_dir)
assert(mkdirRecursive(isolated_plugins_dir))

-- Bootstrap real KOReader subsystems
_G.G_defaults = require("luadefaults"):open()
_G.G_reader_settings = require("luasettings"):open(isolated_settings_path)

http = require("socket.http")
ltn12 = require("ltn12")
socketutil = require("socketutil")

local Device = require("device")
local CanvasContext = require("document/canvascontext")
CanvasContext:init(Device)
local Screen = Device.screen
local UIManager = require("ui/uimanager")
UIManager:init()
local Event = require("ui/event")
local Geom = require("ui/geometry")
local PluginLoader = require("pluginloader")

local sw, sh = Screen:getWidth(), Screen:getHeight()
local has_color = Device:hasColorScreen()
local has_bgr = (type(Device.hasBGRFrameBuffer) == "function" and Device:hasBGRFrameBuffer()) or false
local IS_SYNTHETIC_ENV = os.getenv("MA_E2E_IS_SYNTHETIC") == "1"
local is_synthetic_server = IS_SYNTHETIC_ENV

local groundtruth = {
    schema_version = 2,
    mode = E2E_MODE,
    platform = PLATFORM,
    profile = PROFILE,
    screen_w = sw,
    screen_h = sh,
    screen_dpi = Screen:getDPI(),
    has_color_screen = has_color,
    expect_color_calibration = false,
    expected_texts = {},
    rendered_text_mismatch = false,
    fault_injected = (INJECT_MISSING_CHAR == "1") and "missing_char" or nil,
    screenshots = {},
    api_probe = {},
    crash_count = 0,
    crash_error = nil,
}

local function makeTapEvent(x, y)
    return Event:new("Gesture", {
        ges = "tap",
        pos = Geom:new{ x = math.floor(x), y = math.floor(y), w = 0, h = 0 },
    })
end

local function pumpUiLoop(predicate_fn, timeout_sec)
    local deadline = os.clock() + (timeout_sec or 8.0)
    local wall_deadline = os.time() + math.ceil(timeout_sec or 8) + 2
    while true do
        UIManager:_checkTasks()
        UIManager:forceRePaint()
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

local function captureScreen(filename, step_meta)
    UIManager:forceRePaint()
    if type(Screen.refreshFull) == "function" then
        Screen:refreshFull(0, 0, sw, sh)
    end
    local full_path = OUT_DIR .. "/" .. filename
    -- P1-1: Pass Device:hasBGRFrameBuffer() so Kobo 32bpp BGRA screenshots match true RGB channels.
    Screen.bb:writePNG(full_path, has_bgr)
    assert(lfs.attributes(full_path, "mode") == "file", "screenshot write failed: " .. full_path)
    local entry = {
        filename = filename,
        step = step_meta.step or filename,
        platform = PLATFORM,
        profile = PROFILE,
        expected_texts = step_meta.expected_texts or {},
        expect_color_calibration = step_meta.expect_color_calibration == true,
        calibration_blocks = step_meta.calibration_blocks,
        rendered_text_mismatch = step_meta.rendered_text_mismatch == true,
    }
    groundtruth.screenshots[#groundtruth.screenshots + 1] = entry
    return full_path
end

local function findLoadedPlugin(plugins, plugin_name, expected_root_prefix)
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

local function runRealApiProbe()
    local ok_h, st_h, body_h = realHttpGet(SERVER_URL .. "/health")
    assert(ok_h and st_h == 200 and body_h:find('"ok"', 1, true),
        "real /health probe failed: status=" .. tostring(st_h) .. " body=" .. tostring(body_h))
    if body_h:find('"synthetic"%s*:%s*true') then
        is_synthetic_server = true
    end

    local ok_u, st_u = realHttpGet(SERVER_URL .. "/api/v1/series?size=5")
    assert(ok_u and (st_u == 401 or st_u == 403),
        "expected 401/403 on unauthenticated /api/v1/series, got: " .. tostring(st_u))

    local ok_s, st_s, body_s = realHttpGet(SERVER_URL .. "/api/v1/series?size=5", { ["X-API-Key"] = API_KEY })
    assert(ok_s and st_s == 200 and #body_s > 20
        and (body_s:find('"content"', 1, true) or body_s:find('"id"', 1, true)),
        "real /api/v1/series dynamic selection probe failed: status=" .. tostring(st_s))

    groundtruth.is_synthetic_server = is_synthetic_server
    groundtruth.api_probe = {
        health_status = st_h,
        unauth_rejected_status = st_u,
        series_status = st_s,
        series_bytes = #body_s,
    }
end

local function appendNonEmptyText(dst, val)
    if type(val) ~= "string" then
        return
    end
    local trimmed = val:match("^%s*(.-)%s*$")
    if trimmed and trimmed ~= "" then
        for i = 1, #dst do
            if dst[i] == trimmed then
                return
            end
        end
        dst[#dst + 1] = trimmed
    end
end

local function extractDynamicTextsFromSeries(series_obj)
    local out = {}
    if type(series_obj) ~= "table" then
        return out
    end
    appendNonEmptyText(out, series_obj.title)
    appendNonEmptyText(out, series_obj.name)
    local meta = series_obj.metadata
    if type(meta) == "table" then
        appendNonEmptyText(out, meta.title)
        if type(meta.summary) == "string" and meta.summary ~= "" then
            appendNonEmptyText(out, meta.summary)
            for line in (meta.summary .. "\n"):gmatch("([^\n]*)\n") do
                appendNonEmptyText(out, line)
            end
        end
    end
    if type(series_obj.summary) == "string" and series_obj.summary ~= "" then
        appendNonEmptyText(out, series_obj.summary)
        for line in (series_obj.summary .. "\n"):gmatch("([^\n]*)\n") do
            appendNonEmptyText(out, line)
        end
    end
    return out
end

local function isEpubBookItem(book)
    if type(book) ~= "table" then
        return false
    end
    local media = book.media
    local mt = ""
    if type(media) == "table" and type(media.mediaType) == "string" then
        mt = media.mediaType:lower()
    elseif type(book.mediaType) == "string" then
        mt = book.mediaType:lower()
    end
    if mt:find("epub", 1, true) then
        return true
    end
    local url = tostring(book.url or book.name or ""):lower()
    return url:match("%.epub$") ~= nil
end

local function decodeJsonSafe(raw)
    local ok_r, rj = pcall(require, "rapidjson")
    if ok_r and type(rj) == "table" and type(rj.decode) == "function" then
        local ok_d, parsed = pcall(rj.decode, raw)
        if ok_d then
            return parsed
        end
    end
    local ok_j, json_mod = pcall(require, "json")
    if not ok_j or type(json_mod) ~= "table" or type(json_mod.decode) ~= "function" then
        return nil
    end
    local ok_d, parsed = pcall(json_mod.decode, raw)
    if ok_d then
        return parsed
    end
    return nil
end

local function findDynamicEpubBook()
    local ok_b, st_b, body_b = realHttpGet(SERVER_URL .. "/api/v1/books?size=50", { ["X-API-Key"] = API_KEY })
    if not (ok_b and st_b == 200 and type(body_b) == "string" and #body_b > 2) then
        return nil
    end
    local parsed = decodeJsonSafe(body_b)
    local list = (type(parsed) == "table" and type(parsed.content) == "table") and parsed.content or parsed
    if type(list) ~= "table" then
        return nil
    end
    for i = 1, #list do
        if isEpubBookItem(list[i]) then
            return list[i]
        end
    end
    return nil
end

local function runSelfTestMode()
    local canary_src = resolveCanaryDir()
    local canary_dst = isolated_plugins_dir .. "/selftest_canary.koplugin"
    copyDirRecursive(canary_src, canary_dst)

    G_reader_settings:saveSetting("extra_plugin_paths", { isolated_plugins_dir })
    local enabled = PluginLoader:loadPlugins()
    local canary_mod = findLoadedPlugin(enabled, "selftest_canary", isolated_plugins_dir)
    assert(canary_mod ~= nil, "PluginLoader failed to discover selftest_canary.koplugin")

    local fm_stub = {
        menu = {
            registerToMainMenu = function() end,
        },
    }
    local ok_inst, canary = PluginLoader:createPluginInstance(canary_mod, { ui = fm_stub })
    assert(ok_inst and type(canary) == "table", "PluginLoader failed to instantiate selftest_canary: " .. tostring(canary))

    runRealApiProbe()

    local widget = canary:showCanary()
    assert(type(widget) == "table", "canary:showCanary() returned nil")

    -- P1-1: Verify corner RGB calibration on BOTH color e-ink AND Kobo 32bpp BGRA framebuffer.
    local check_cal = has_color or (PLATFORM == "kobo")

    captureScreen("01_canary_boot.png", {
        step = "canary_boot",
        expected_texts = widget.expected_texts,
        expect_color_calibration = check_cal,
        calibration_blocks = widget.calibration_blocks,
        rendered_text_mismatch = widget.rendered_text_mismatch == true,
    })

    -- Inject real KOReader Gesture tap event through UIManager window stack.
    UIManager:sendEvent(makeTapEvent(sw / 2, sh / 2))
    assert(widget.tap_count == 1, "expected canary tap_count == 1 after real Gesture tap, got: " .. tostring(widget.tap_count))
    assert(widget.health_ok == true, "expected real HTTP /health probe to succeed on canary tap")

    captureScreen("02_canary_after_tap.png", {
        step = "canary_after_tap",
        expected_texts = widget.expected_texts,
        expect_color_calibration = check_cal,
        calibration_blocks = widget.calibration_blocks,
        rendered_text_mismatch = widget.rendered_text_mismatch == true,
    })

    groundtruth.expect_color_calibration = check_cal
    groundtruth.calibration_blocks = widget.calibration_blocks
    groundtruth.expected_texts = widget.expected_texts
    groundtruth.rendered_text_mismatch = widget.rendered_text_mismatch == true
    groundtruth.tap_count = widget.tap_count

    UIManager:close(widget)
    PluginLoader:finalize()
end

local function runFullMode()
    assert(PLUGIN_ZIP ~= "", "MA_E2E_PLUGIN_ZIP is required in MA_E2E_MODE=full")
    unzipPackage(PLUGIN_ZIP, isolated_plugins_dir)

    local unpacked_root = isolated_plugins_dir .. "/mangaalpha.koplugin"
    assert(lfs.attributes(unpacked_root .. "/main.lua", "mode") == "file",
        "unpacked zip missing mangaalpha.koplugin/main.lua")

    -- Stage real mangaalpha.txt for zero-typing import-and-burn verification.
    local auth_txt = unpacked_root .. "/mangaalpha.txt"
    local af = assert(io.open(auth_txt, "wb"))
    assert(af:write(SERVER_URL .. "\n" .. API_KEY .. "\n"))
    af:close()

    G_reader_settings:saveSetting("extra_plugin_paths", { isolated_plugins_dir })
    local enabled = PluginLoader:loadPlugins()
    local ma_mod = findLoadedPlugin(enabled, "mangaalpha", isolated_plugins_dir)
    assert(ma_mod ~= nil, "PluginLoader failed to discover unpacked mangaalpha.koplugin")

    runRealApiProbe()

    local fm_stub = {
        menu = {
            registerToMainMenu = function() end,
        },
    }
    local ok_inst, plugin = PluginLoader:createPluginInstance(ma_mod, { ui = fm_stub })
    assert(ok_inst and type(plugin) == "table", "PluginLoader failed to instantiate mangaalpha: " .. tostring(plugin))

    -- Verify mangaalpha.txt was imported and burned on init.
    local auth_burned = lfs.attributes(auth_txt) == nil
    groundtruth.auth_txt_burned = auth_burned
    assert(auth_burned, "expected mangaalpha.txt to be burned after automatic import")

    local shell = plugin:openBookshelf()
    assert(type(shell) == "table", "plugin:openBookshelf() returned nil")

    -- Wait for real subprocess HTTP requests to populate the bookshelf grid AND decode covers.
    local shelf_ready = pumpUiLoop(function()
        return shell.grid and type(shell.grid.cards) == "table" and #shell.grid.cards >= 1
    end, 12.0)
    assert(shelf_ready, "bookshelf grid failed to load items over real HTTP")
    -- Allow async cover thumbnails to arrive, decode, and flush coalesced dirty rects.
    pumpUiLoop(function()
        if not (shell.grid and type(shell.grid.cards) == "table" and #shell.grid.cards >= 1) then
            return false
        end
        local loaded = 0
        for i = 1, #shell.grid.cards do
            if shell.grid.cards[i].cover_bb ~= nil then
                loaded = loaded + 1
            end
        end
        return loaded == #shell.grid.cards
    end, 5.0)
    pumpUiLoop(function() return false end, 0.35)

    -- P0-2: Dynamically extract real displayed shelf titles (never hardcode synthetic strings on real DB!).
    local shelf_expected = {}
    local shelf_items = (type(shell.items) == "table" and shell.items) or {}
    for i = 1, math.min(6, #shelf_items) do
        local it = shelf_items[i]
        if type(it) == "table" then
            appendNonEmptyText(shelf_expected, it.title or it.name)
        end
    end
    for i = 1, math.min(6, #shell.grid.cards) do
        local card = shell.grid.cards[i]
        if type(card) == "table" and type(card.item) == "table" then
            appendNonEmptyText(shelf_expected, card.item.title or card.item.name)
        end
    end

    -- Verify 6-Tab main shell + top system status bar contract (UD-05) + portrait >= 2 balanced rows
    assert(type(shell.TABS) == "table" and #shell.TABS == 6 and shell.TABS[6] == "settings",
        "expected 6-Tab EinkShell with settings as 6th tab, got: " .. tostring(shell.TABS and #shell.TABS))
    assert(type(shell._status_bar) == "table", "expected top system status bar widget on EinkShell")
    local st_left = type(shell._formatStatusTime) == "function" and shell:_formatStatusTime() or ""
    local st_right = type(shell._formatStatusRight) == "function" and shell:_formatStatusRight() or ""
    assert(type(st_left) == "string" and st_left ~= "", "expected top system status bar time text")
    assert(type(st_right) == "string" and st_right ~= "", "expected top system status bar Wi-Fi/battery text")
    if sh > sw and sh >= 1200 and type(shell.grid_layout) == "table" then
        assert((tonumber(shell.grid_layout.rows) or 0) >= 2,
            string.format("expected >=7\" portrait bookshelf >= 2 rows (avoid half-blank shelf), got %sx%s",
                tostring(shell.grid_layout.rows), tostring(shell.grid_layout.cols)))
    end

    captureScreen("01_bookshelf.png", {
        step = "bookshelf",
        expected_texts = shelf_expected,
    })

    -- Tap first card via real KOReader Gesture event to open Series Detail view.
    local card1 = shell.grid.cards[1]
    assert(card1 and card1.dimen and card1.dimen.w > 0, "first bookshelf card lacks painted dimen")
    UIManager:sendEvent(makeTapEvent(
        card1.dimen.x + card1.dimen.w / 2,
        card1.dimen.y + card1.dimen.h / 2
    ))

    local detail_ready = pumpUiLoop(function()
        local top = UIManager:getTopmostVisibleWidget()
        return top ~= nil and top ~= shell and type(top.books) == "table" and #top.books >= 1
    end, 12.0)
    assert(detail_ready, "series detail view failed to open and load books over real HTTP")

    local detail_widget = UIManager:getTopmostVisibleWidget()
    -- Allow async book cover thumbnails and series detail/versions metadata to finish loading.
    pumpUiLoop(function()
        if not (detail_widget.grid and type(detail_widget.grid.cards) == "table" and #detail_widget.grid.cards >= 1) then
            return false
        end
        local loaded = 0
        for i = 1, #detail_widget.grid.cards do
            if detail_widget.grid.cards[i].cover_bb ~= nil then
                loaded = loaded + 1
            end
        end
        return loaded == #detail_widget.grid.cards
    end, 5.0)
    pumpUiLoop(function() return false end, 0.35)
    -- P0-2: Dynamically extract real series title + full multi-line summary from live detail/API payload.
    local detail_expected = extractDynamicTextsFromSeries(detail_widget.series or detail_widget.item)
    local sid = (type(detail_widget.series) == "table" and detail_widget.series.id)
        or (type(detail_widget.item) == "table" and detail_widget.item.id)
        or detail_widget.series_id
    if type(sid) == "string" and sid ~= "" then
        local ok_sd, st_sd, body_sd = realHttpGet(SERVER_URL .. "/api/v1/series/" .. sid, { ["X-API-Key"] = API_KEY })
        if ok_sd and st_sd == 200 then
            local parsed_sd = decodeJsonSafe(body_sd)
            local api_texts = extractDynamicTextsFromSeries(parsed_sd)
            for i = 1, #api_texts do
                appendNonEmptyText(detail_expected, api_texts[i])
            end
        end
    end

    -- Verify DetailView pagination invariant (never traps hidden volumes at 1/1) & 7.8" 2x3=6 layout
    local d_ps = math.max(1, (detail_widget.grid_layout and detail_widget.grid_layout.page_size) or 1)
    local d_total = tonumber(detail_widget.total_elements) or #(detail_widget.books or {})
    local expected_pages = math.max(1, math.ceil(d_total / d_ps))
    assert(detail_widget.total_pages == expected_pages,
        string.format("DetailView total_pages mismatch: got %s expected %d (total=%d page_size=%d)",
            tostring(detail_widget.total_pages), expected_pages, d_total, d_ps))
    if sw == 1404 and sh == 1872 and detail_widget.grid_layout then
        assert(detail_widget.grid_layout.rows >= 2 and detail_widget.grid_layout.cols >= 3,
            string.format("expected 7.8\" DetailView >= 2x3 grid, got %dx%d",
                tonumber(detail_widget.grid_layout.rows) or 0,
                tonumber(detail_widget.grid_layout.cols) or 0))
    end

    captureScreen("02_detail.png", {
        step = "series_detail",
        expected_texts = detail_expected,
    })

    -- Pick a comic (non-EPUB) volume first for StreamReader verification.
    local comic_idx = 1
    for i = 1, #detail_widget.books do
        if not isEpubBookItem(detail_widget.books[i]) then
            comic_idx = i
            break
        end
    end
    local first_book = detail_widget.books[comic_idx]
    assert(first_book ~= nil, "detail view has no books")
    shell:openBook(first_book, { books = detail_widget.books, index = comic_idx })

    local reader_ready = pumpUiLoop(function()
        local top = UIManager:getTopmostVisibleWidget()
        if top == nil or top == detail_widget or top == shell then
            return false
        end
        if type(top.isCurrentSlotReady) == "function" then
            return top:isCurrentSlotReady()
        end
        if type(top.getDecodedStashCount) == "function" then
            return top:getDecodedStashCount() >= 1
        end
        return top._current_bb ~= nil
    end, 15.0)
    assert(reader_ready, "StreamReader failed to fetch and decode page 1 over real HTTP")
    pumpUiLoop(function() return false end, 0.25)

    local reader_widget = UIManager:getTopmostVisibleWidget()
    captureScreen("03_reader_page.png", {
        step = "reader_page",
        expected_texts = {},
    })
    assert(reader_widget._last_paint_layout ~= nil, "StreamReader did not paint decoded page onto Screen.bb")
    -- Verify default hidden page number (2B) & full-screen upscaling of <1100x1500 comic pages (1B)
    local eff_r = (type(reader_widget.getEffectiveSettings) == "function" and reader_widget:getEffectiveSettings())
        or reader_widget.settings or {}
    assert(eff_r.show_page_number == false,
        "expected default show_page_number == false, got: " .. tostring(eff_r.show_page_number))
    if is_synthetic_server and sw >= 1000 and sh > sw
        and type(reader_widget._last_paint_layout.rect) == "table" then
        local pr = reader_widget._last_paint_layout.rect
        local filled_w = (tonumber(pr.w) or 0) >= math.floor(sw * 0.90)
        local filled_h = (tonumber(pr.h) or 0) >= math.floor(sh * 0.90)
        assert(filled_w or filled_h,
            string.format("expected small synthetic page to upscale flush to %dx%d viewport, got painted %sx%s",
                sw, sh, tostring(pr.w), tostring(pr.h)))
    end

    local function getReaderChrome(rw)
        return rw.chrome or rw._chrome
    end

    -- Center tap opens reader chrome overlay.
    UIManager:sendEvent(makeTapEvent(sw / 2, sh / 2))
    pumpUiLoop(function()
        local ch = getReaderChrome(reader_widget)
        return reader_widget.chrome_visible == true
            or (ch and type(ch.isBarsVisible) == "function" and ch:isBarsVisible())
    end, 2.0)
    captureScreen("04_reader_chrome.png", {
        step = "reader_chrome",
        expected_texts = {},
    })

    -- P0-3: Advance to next page/slot & open 3-Tab reader settings drawer.
    local ch_now = getReaderChrome(reader_widget)
    if ch_now and type(ch_now.hideBars) == "function" then
        ch_now:hideBars()
    elseif reader_widget.chrome_visible and type(reader_widget.hideChrome) == "function" then
        reader_widget:hideChrome()
    end
    if type(reader_widget.nextSlot) == "function" then
        pcall(reader_widget.nextSlot, reader_widget)
        pumpUiLoop(function()
            if type(reader_widget.isCurrentSlotReady) == "function" then
                return reader_widget:isCurrentSlotReady()
            end
            return (type(reader_widget.getDecodedStashCount) == "function" and reader_widget:getDecodedStashCount() >= 1)
                or reader_widget._current_bb ~= nil
        end, 6.0)
        pumpUiLoop(function() return false end, 0.35)
    end

    ch_now = getReaderChrome(reader_widget)
    if ch_now and type(ch_now.openSettingsDrawer) == "function" then
        pcall(ch_now.openSettingsDrawer, ch_now)
        pumpUiLoop(function() return false end, 0.3)
        captureScreen("05_reader_settings_drawer.png", {
            step = "reader_settings_drawer",
            expected_texts = {},
        })
        -- Verify fixed drawer height on page 3/3 (zero stacked-page ghosting) & live Tab switch repaint
        local sheet = ch_now.active_settings_sheet
        if type(sheet) == "table" and type(sheet.sheet_dimen) == "table" then
            local orig_y = sheet.sheet_dimen.y
            local orig_h = sheet.sheet_dimen.h
            local total_p = (type(sheet.pages) == "table" and #sheet.pages)
                or tonumber(sheet.total_pages)
                or 1
            if total_p > 1 and type(sheet.setPage) == "function" then
                sheet:setPage(total_p)
                pumpUiLoop(function() return false end, 0.25)
                assert(sheet.page == total_p, "settings sheet failed to turn to last page")
                assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                    string.format("MonoBottomSheet height jumped on page %d: (%d,%d) -> (%d,%d)",
                        sheet.page, orig_y, orig_h, sheet.sheet_dimen.y, sheet.sheet_dimen.h))
                captureScreen("05b_reader_settings_page3.png", {
                    step = "reader_settings_page3",
                    expected_texts = {},
                })
            end
            if type(ch_now.selectSettingsTab) == "function" then
                ch_now:selectSettingsTab(1) -- Tab 常规
                pumpUiLoop(function() return false end, 0.25)
                assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                    "MonoBottomSheet height jumped switching to 常规 tab")
                captureScreen("05c_reader_settings_general.png", {
                    step = "reader_settings_general",
                    expected_texts = { "分段刷新", "每1页", "显示底部页码" },
                })
                ch_now:selectSettingsTab(2) -- Tab 色彩滤镜
                pumpUiLoop(function() return false end, 0.25)
                assert(sheet.sheet_dimen.y == orig_y and sheet.sheet_dimen.h == orig_h,
                    "MonoBottomSheet height jumped switching to 色彩滤镜 tab")
            end
        end
        if type(ch_now.dismissTopLayer) == "function" then
            pcall(ch_now.dismissTopLayer, ch_now)
        end
    end

    -- Enter quadrant zoom (and apply LUT if supported) to verify rendering.
    if type(reader_widget.enterQuadrantZoom) == "function" then
        pcall(reader_widget.enterQuadrantZoom, reader_widget)
    end
    pumpUiLoop(function() return false end, 0.25)
    captureScreen("06_reader_lut_zoom.png", {
        step = "reader_lut_zoom",
        expected_texts = {},
    })

    -- Close manga reader AND detail view back to 6-Tab EinkShell before opening embedded Settings tab.
    if type(reader_widget.close) == "function" then
        pcall(reader_widget.close, reader_widget)
    elseif type(reader_widget.onClose) == "function" then
        pcall(reader_widget.onClose, reader_widget)
    else
        UIManager:close(reader_widget)
    end
    pumpUiLoop(function() return UIManager:getTopmostVisibleWidget() ~= reader_widget end, 2.0)

    if detail_widget and detail_widget ~= shell then
        if type(detail_widget.onClose) == "function" then
            pcall(detail_widget.onClose, detail_widget)
        else
            UIManager:close(detail_widget)
        end
        pumpUiLoop(function() return UIManager:getTopmostVisibleWidget() == shell end, 2.0)
    end

    -- Verify 6th Tab embedded Settings page (top status bar + [搜索漫画]/[退出 MangaAlpha] + 账户|显示|插件 + 6-Tab).
    if type(shell.switchTab) == "function" then
        shell:switchTab("settings")
        pumpUiLoop(function() return shell.active_tab == "settings" end, 2.0)
        pumpUiLoop(function() return false end, 0.25)
        captureScreen("07_bookshelf_settings.png", {
            step = "bookshelf_settings",
            expected_texts = { "搜索漫画", "退出 MangaAlpha", "账户", "显示", "插件" },
        })
        shell:switchTab("home")
        pumpUiLoop(function() return shell.active_tab == "home" end, 2.0)
    end

    -- P0-3: Online streaming EPUB handoff to native KOReader ReaderUI + return progress check.
    local epub_book = findDynamicEpubBook()
    if epub_book ~= nil then
        groundtruth.epub_book_id = epub_book.id
        local ok_ep, ep_err = pcall(function()
            shell:openBook(epub_book, { books = { epub_book }, index = 1 })
            local ReaderUI = require("apps/reader/readerui")
            local epub_ready = pumpUiLoop(function()
                return ReaderUI.instance ~= nil and ReaderUI.instance.document ~= nil
            end, 20.0)
            assert(epub_ready, "native ReaderUI did not open streaming EPUB")
            local epub_texts = {}
            if is_synthetic_server then
                appendNonEmptyText(epub_texts, "第一章 起点 — Chapter 1: Beginning")
                appendNonEmptyText(epub_texts, "English words, 12345 & 日本語テスト。")
            else
                appendNonEmptyText(epub_texts, epub_book.name)
                if type(epub_book.metadata) == "table" then
                    appendNonEmptyText(epub_texts, epub_book.metadata.title)
                end
            end
            captureScreen("08_epub_reader.png", {
                step = "epub_reader",
                expected_texts = epub_texts,
            })
            UIManager:close(ReaderUI.instance)
            pumpUiLoop(function() return ReaderUI.instance == nil end, 5.0)
            groundtruth.epub_handoff_ok = true
        end)
        if not ok_ep then
            groundtruth.epub_handoff_ok = false
            groundtruth.epub_handoff_error = tostring(ep_err)
            error("EPUB native ReaderUI handoff failed: " .. tostring(ep_err))
        end
    else
        groundtruth.epub_handoff_ok = nil
    end

    -- Trigger diagnostic probe upload over real HTTP.
    local diag = plugin:_getDiag()
    local api_client = plugin:_getApiClient()
    if diag and api_client and type(diag.uploadNow) == "function" then
        local probe_done = false
        local probe_ok = false
        diag:uploadNow(api_client, "e2e-full-" .. PROFILE, nil, function(ok)
            probe_ok = ok == true
            probe_done = true
        end)
        pumpUiLoop(function() return probe_done end, 10.0)
        groundtruth.diag_probe_uploaded = probe_ok
    end

    -- P0-2: Only assert /_test/state on synthetic target server (real MangaAlpha server has no /_test/state).
    if is_synthetic_server then
        local ok_st, code_st, body_st = realHttpGet(SERVER_URL .. "/_test/state")
        assert(ok_st and code_st == 200, "failed to query synthetic /_test/state")
        assert(body_st:find('"forbidden_header_violations":[]', 1, true)
            or body_st:find('"forbidden_header_violations": []', 1, true),
            "INVARIANT §1.3 violation: server observed forbidden Origin/Referer/Sec-Fetch-Site header!")
    end

    if type(plugin.onExit) == "function" then
        plugin:onExit()
    end
    PluginLoader:finalize()
end

local ok_all, err_all = xpcall(function()
    if E2E_MODE == "selftest" then
        runSelfTestMode()
    elseif E2E_MODE == "full" then
        runFullMode()
    else
        error("unsupported MA_E2E_MODE: " .. tostring(E2E_MODE))
    end
end, debug.traceback)

if not ok_all then
    groundtruth.crash_count = 1
    groundtruth.crash_error = tostring(err_all)
    pcall(writeJsonFile, OUT_DIR .. "/journey_groundtruth.json", groundtruth)
    if type(Device.exit) == "function" then
        pcall(Device.exit, Device)
    end
    io.stderr:write("KOREADER E2E FAILED (" .. E2E_MODE .. "):\n" .. tostring(err_all) .. "\n")
    os.exit(1)
end

-- P0-1: Always persist journey_groundtruth.json and flush stdout BEFORE Device:exit() / os.exit(0, false)!
writeJsonFile(OUT_DIR .. "/journey_groundtruth.json", groundtruth)
print(string.format(
    "KOREADER_E2E_OK mode=%s platform=%s profile=%s screen=%dx%d screenshots=%d",
    E2E_MODE, PLATFORM, PROFILE, sw, sh, #groundtruth.screenshots
))
if type(Device.exit) == "function" then
    pcall(Device.exit, Device)
end
io.stdout:flush()
io.stderr:flush()
-- Explicit clean exit avoids glibc 2.36 dlclose() ordering crash on older Kobo ARMv7 .so libs during lua_close().
os.exit(0, false)
