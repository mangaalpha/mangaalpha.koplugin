-- MangaAlpha KOReader Zero-Mock LuaJIT FFI / IPC / FSM Fuzz & 512MB Chaos Soak Suite (AGPL-3.0)
-- Runs inside real KOReader runtime (cwd == $KOREADER_ROOT, setupkoenv, G_defaults, G_reader_settings,
-- CanvasContext:init(Device), native ffi/* declarations) against real synthetic_ma_server.py --chaos.
--
-- Anti-Mock Hard Law:
--   * NEVER inject fake transport callbacks (`transport = function(...)`).
--   * NEVER override package.preload for http_worker, api_client, ffi, ffi/posix_h, or KOReader modules.
--   * In MA_HARNESS_SELFTEST=1 mode, NEVER load business plugin modules.

-- INVARIANT(§1.1, §1.3)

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
    package.cpath = "./?.so;common/?.so;libs/?.so;" .. package.cpath
end

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local lfs = (ok_ko_lfs and ko_lfs) or require("lfs")
if ko_root and ko_root ~= "" then
    assert(lfs.chdir(ko_root), "failed to chdir into KOREADER_ROOT: " .. ko_root)
end

local ffi = require("ffi")
ffi.log = function() end
require("setupkoenv")
require("ffi/posix_h")

local C = ffi.C
local ffi_util = require("ffi/util")
local socket = require("socket")
local http = require("socket.http")
local ltn12 = require("ltn12")

local U = {}
local Cfg = {}
local Env = {}
local Selftest = {}
local Formal = {}

local ALL_TARGETS = {
    "fuzz_ffi_ipc",
    "fuzz_image_magic",
    "fuzz_redaction_auth",
    "fuzz_render_slot_fsm",
    "fuzz_outbox_storage",
    "soak_lowram_chaos",
}

local VALID_TARGETS = {}
for i = 1, #ALL_TARGETS do
    VALID_TARGETS[ALL_TARGETS[i]] = true
end

-- ============================================================================
-- General Helpers (OS Introspection, PRNG, JSON, Real HTTP, Real POSIX IPC)
-- ============================================================================

function U.dirname(path)
    if type(path) ~= "string" then
        return "."
    end
    local clean = path:gsub("/+$", "")
    return clean:match("^(.*)/[^/]+$") or "."
end

function U.mkdirRecursive(dir)
    if type(dir) ~= "string" or dir == "" or dir == "." or dir == "/" then
        return true
    end
    local clean = dir:gsub("/+$", "")
    local attr = lfs.attributes(clean)
    if attr then
        return attr.mode == "directory"
    end
    U.mkdirRecursive(U.dirname(clean))
    return lfs.mkdir(clean) ~= nil or lfs.attributes(clean, "mode") == "directory"
end

function U.removeRecursive(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then
        return
    end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                U.removeRecursive(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

function U.nowSec()
    if type(socket.gettime) == "function" then
        return socket.gettime()
    end
    return os.time()
end

function U.usleep(usec)
    if type(ffi_util.usleep) == "function" then
        ffi_util.usleep(usec)
    end
end

function U.countOpenFds()
    local count = 0
    local ok_dir, iter, state = pcall(lfs.dir, "/proc/self/fd")
    if not ok_dir then
        return -1
    end
    for entry in iter, state do
        if entry ~= "." and entry ~= ".." then
            count = count + 1
        end
    end
    return count
end

function U.readVmRssKb()
    local fh = io.open("/proc/self/status", "rb")
    if not fh then
        return 0
    end
    local text = fh:read("*a") or ""
    fh:close()
    return tonumber(text:match("VmRSS:%s*(%d+)%s*kB")) or 0
end

function U.jsonEscape(str)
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

function U.encodeJson(val)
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
        return '"' .. U.jsonEscape(val) .. '"'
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
                parts[i] = U.encodeJson(val[i])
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
            parts[i] = '"' .. U.jsonEscape(k) .. '":' .. U.encodeJson(val[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

function U.writeJsonFile(path, tbl)
    assert(U.mkdirRecursive(U.dirname(path)), "failed to create dir for report: " .. tostring(path))
    local tmp = path .. ".tmp"
    local fh = assert(io.open(tmp, "wb"))
    assert(fh:write(U.encodeJson(tbl) .. "\n"))
    fh:close()
    assert(os.rename(tmp, path))
end

-- Deterministic Xorshift32 PRNG for reproducible fuzzing.
U.rng_state = 20261221

function U.seedRng(seed)
    local s = math.floor(tonumber(seed) or 20261221) % 2147483647
    if s <= 0 then
        s = 20261221
    end
    U.rng_state = s
end

function U.randInt(lo, hi)
    -- LCG with full period mod 2^31-1 (safe in double precision).
    U.rng_state = (U.rng_state * 48271) % 2147483647
    if hi <= lo then
        return lo
    end
    return lo + (U.rng_state % (hi - lo + 1))
end

function U.randChoice(list)
    return list[U.randInt(1, #list)]
end

local ALNUM = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

function U.randAlnum(len)
    local out = {}
    for i = 1, len do
        local idx = U.randInt(1, #ALNUM)
        out[i] = ALNUM:sub(idx, idx)
    end
    return table.concat(out)
end

function U.randBytes(len)
    local out = {}
    for i = 1, len do
        out[i] = string.char(U.randInt(0, 255))
    end
    return table.concat(out)
end

function U.realHttpGet(url, extra_headers)
    local chunks = {}
    local headers = {}
    if type(extra_headers) == "table" then
        for k, v in pairs(extra_headers) do
            headers[k] = v
        end
    end
    local su = Env.socketutil
    if su then
        su:set_timeout(5, 10)
    end
    local ok, _res, code, resp_headers = pcall(http.request, {
        url = url,
        method = "GET",
        headers = headers,
        sink = ltn12.sink.table(chunks),
    })
    -- Always reset shared socketutil timeout outside pcall.
    if su then
        su:reset_timeout()
    end
    if not ok then
        return false, 0, tostring(_res), {}
    end
    return true, tonumber(code) or 0, table.concat(chunks), resp_headers or {}
end

function U.posixForkPipePollRoundtrip(payload)
    local fds = ffi.new("int[2]")
    assert(C.pipe(fds) == 0, "posix pipe() failed")
    local rfd = fds[0]
    local wfd = fds[1]

    local pid = C.fork()
    if pid < 0 then
        C.close(rfd)
        C.close(wfd)
        error("posix fork() failed")
    end

    if pid == 0 then
        C.close(rfd)
        local off = 0
        local total = #payload
        local ptr = ffi.cast("const char*", payload)
        while off < total do
            local n = tonumber(C.write(wfd, ptr + off, total - off))
            if not n or n <= 0 then
                break
            end
            off = off + n
        end
        C.close(wfd)
        C._exit(0)
    end

    C.close(wfd)
    local pfd = ffi.new("struct pollfd[1]")
    pfd[0].fd = rfd
    pfd[0].events = C.POLLIN
    local buf = ffi.new("char[256]")
    local chunks = {}
    local deadline = U.nowSec() + 3.0

    while U.nowSec() < deadline do
        pfd[0].revents = 0
        local prc = C.poll(pfd, 1, 200)
        if prc > 0 then
            local n = tonumber(C.read(rfd, buf, 256))
            if n and n > 0 then
                chunks[#chunks + 1] = ffi.string(buf, n)
            else
                break
            end
        elseif prc < 0 then
            break
        end
    end

    C.close(rfd)
    local st = ffi.new("int[1]")
    local waited = C.waitpid(pid, st, 0)
    if waited <= 0 then
        C.kill(pid, 9)
        C.waitpid(pid, st, 0)
    end
    return table.concat(chunks)
end

function U.parseTargets(raw)
    if type(raw) ~= "string" or raw:match("^%s*$") then
        local copy = {}
        for i = 1, #ALL_TARGETS do
            copy[i] = ALL_TARGETS[i]
        end
        return copy
    end
    local out = {}
    local seen = {}
    for part in raw:gmatch("[^,;: ]+") do
        local name = part:match("^%s*(.-)%s*$")
        if name ~= "" then
            assert(VALID_TARGETS[name], "unknown MA_FUZZ_TARGETS entry: " .. tostring(name))
            if not seen[name] then
                seen[name] = true
                out[#out + 1] = name
            end
        end
    end
    assert(#out > 0, "MA_FUZZ_TARGETS resolved to 0 targets")
    return out
end

function U.snapshotTmpPluginEntries()
    local found = {}
    local ok_dir, iter, state = pcall(lfs.dir, "/tmp")
    if not ok_dir then
        return found
    end
    for entry in iter, state do
        local low = entry:lower()
        if low:find("mangaalpha", 1, true) or low:find("cover_", 1, true) then
            found[entry] = true
        end
    end
    return found
end

function U.pumpPoolUntil(pool, pred_fn, timeout_sec)
    local deadline = U.nowSec() + (timeout_sec or 8.0)
    while U.nowSec() < deadline do
        if Env.UIManager then
            Env.UIManager:_checkTasks()
        end
        if pool and type(pool.pollOnce) == "function" then
            pool:pollOnce()
        end
        if type(pred_fn) == "function" and pred_fn() then
            return true
        end
        U.usleep(5000)
    end
    return type(pred_fn) == "function" and pred_fn() or false
end

-- ============================================================================
-- Configuration & Real KOReader Runtime Bootstrap
-- ============================================================================

local function initEnvironment()
    Cfg.repo = (os.getenv("MA_FUZZ_REPO") or ""):gsub("/+$", "")
    if Cfg.repo == "" then
        local sp = (type(arg) == "table" and arg[0]) or ""
        if sp ~= "" then
            Cfg.repo = U.dirname(U.dirname(U.dirname(sp)))
        end
    end
    Cfg.server_url = assert(os.getenv("MA_FUZZ_SERVER_URL"), "MA_FUZZ_SERVER_URL is required"):gsub("/+$", "")
    Cfg.api_key = os.getenv("MA_FUZZ_API_KEY") or "fk115_synth_01"
    Cfg.targets = U.parseTargets(os.getenv("MA_FUZZ_TARGETS"))
    Cfg.fuzz_seconds = math.max(1, tonumber(os.getenv("MA_FUZZ_SECONDS")) or 5)
    Cfg.soak_seconds = math.max(1, tonumber(os.getenv("MA_SOAK_SECONDS")) or 10)
    Cfg.report_json = os.getenv("MA_FUZZ_REPORT_JSON") or ""
    Cfg.selftest = (os.getenv("MA_HARNESS_SELFTEST") == "1")
    Cfg.inject_fail = (os.getenv("MA_FUZZ_INJECT_FAIL") == "1")
    Cfg.seed = tonumber(os.getenv("MA_FUZZ_SEED")) or 20261221
    U.seedRng(Cfg.seed)

    _G.G_defaults = require("luadefaults"):open()
    local DataStorage = require("datastorage")

    local env_data_root = (os.getenv("MA_FUZZ_DATA_ROOT") or ""):gsub("/+$", "")
    if env_data_root ~= "" then
        Cfg.data_root = env_data_root
    else
        Cfg.data_root = DataStorage:getDataDir() .. "/ma_fuzz_runtime_" .. tostring(tonumber(C.getpid()))
    end
    assert(U.mkdirRecursive(Cfg.data_root), "failed to create isolated data root: " .. Cfg.data_root)
    Cfg.owns_data_root = (env_data_root == "")

    local settings_path = Cfg.data_root .. "/ko_settings.reader.lua"
    _G.G_reader_settings = require("luasettings"):open(settings_path)

    local need_ui_device = false
    for i = 1, #Cfg.targets do
        local t = Cfg.targets[i]
        if t == "fuzz_render_slot_fsm" or t == "soak_lowram_chaos" then
            need_ui_device = true
            break
        end
    end

    if need_ui_device or (os.getenv("MA_FUZZ_32BIT_ABI") or "") == "" then
        local ok_dev, dev_or_err = pcall(require, "device")
        if ok_dev and type(dev_or_err) == "table" then
            Env.Device = dev_or_err
            Env.socketutil = require("socketutil")
            local CanvasContext = require("document/canvascontext")
            CanvasContext:init(Env.Device)
            Env.Screen = Env.Device.screen
            Env.UIManager = require("ui/uimanager")
            Env.UIManager:init()
        elseif need_ui_device then
            error("failed to initialize KOReader Device/UIManager: " .. tostring(dev_or_err))
        else
            Env.Device = nil
            Env.Screen = nil
            Env.UIManager = nil
            local ok_su, su = pcall(require, "socketutil")
            Env.socketutil = (ok_su and type(su) == "table") and su or nil
        end
    else
        -- 32-bit closed-eink headless FFI/magic fuzzing (armhf / softfp under QEMU) skips
        -- hardware /dev/input/event* probing and exercises real 32-bit POSIX FFI & native image codecs.
        assert(ffi.sizeof("void*") == 4, "expected 32-bit pointer width for MA_FUZZ_32BIT_ABI")
        Env.Device = nil
        Env.Screen = nil
        Env.UIManager = nil
        Env.socketutil = nil
    end
    Env.Blitbuffer = require("ffi/blitbuffer")
    Env.DataStorage = DataStorage

    -- Confirm we did NOT tamper with package.preload for core runtime/plugin modules.
    local forbidden_preload = { "http_worker", "api_client", "ffi/posix_h", "device", "ui/uimanager" }
    for i = 1, #forbidden_preload do
        local name = forbidden_preload[i]
        assert(package.preload[name] == nil, "anti-mock violation: package.preload[" .. name .. "] is set")
    end
    if package.preload["ffi"] ~= nil then
        local info = debug.getinfo(package.preload["ffi"])
        assert(info and info.what == "C", "anti-mock violation: package.preload[ffi] overridden by Lua")
    end
end

-- ============================================================================
-- Stage-A Harness Self-Test Mode (Zero Business Plugin Code Loaded)
-- ============================================================================

function Selftest.assertNoBusinessLoaded()
    local business_mods = {
        "http_worker",
        "api_client",
        "storage",
        "usb_auth",
        "diag_logger",
        "main",
        "reader/image_pipeline",
        "reader/stream_reader",
    }
    for i = 1, #business_mods do
        local m = business_mods[i]
        assert(package.loaded[m] == nil, "selftest isolation violation: business module loaded: " .. m)
    end
end

function Selftest.runTarget(name, budget_sec)
    Selftest.assertNoBusinessLoaded()
    local t0 = U.nowSec()
    local base_fd = U.countOpenFds()
    local base_rss = U.readVmRssKb()
    assert(base_fd > 0, "expected /proc/self/fd count > 0, got: " .. tostring(base_fd))
    assert(base_rss > 0, "expected /proc/self/status VmRSS > 0, got: " .. tostring(base_rss))

    local iters = 0
    local ipc_checks = 0
    local http_checks = 0
    local peak_rss = base_rss
    local peak_fd = base_fd

    while true do
        iters = iters + 1

        -- 1. Real TCP HTTP /health probe against synthetic_ma_server.py
        if iters == 1 or (iters % 3 == 0) then
            local ok_h, code_h, body_h = U.realHttpGet(Cfg.server_url .. "/health")
            assert(ok_h and code_h == 200 and body_h:find('"ok"', 1, true),
                "selftest real /health probe failed: status=" .. tostring(code_h) .. " body=" .. tostring(body_h))
            http_checks = http_checks + 1
        end

        -- 2. Real OS fork + pipe + poll + waitpid IPC echo
        if iters == 1 or (iters % 2 == 0) then
            local msg = string.format("MA_SELFTEST_IPC_%s_%d", name, iters)
            local got = U.posixForkPipePollRoundtrip(msg)
            assert(got == msg, string.format("POSIX fork/pipe/poll mismatch: got=%q want=%q", got, msg))
            ipc_checks = ipc_checks + 1
        end

        -- 3. Real KOReader native Blitbuffer alloc + explicit free (INVARIANT §1.1)
        local bb = Env.Blitbuffer.new(64, 64, Env.Blitbuffer.TYPE_BB8)
        assert(bb ~= nil and bb:getWidth() == 64, "native Blitbuffer allocation failed")
        bb:fill(Env.Blitbuffer.COLOR_WHITE)
        bb:free()

        -- 4. Fault injection verification: must abort & exit non-zero when --inject-fail is set.
        if Cfg.inject_fail and iters >= 2 then
            error("MA_FUZZ_INJECTED_FAILURE: intentional fault injection in target " .. name)
        end

        local cur_rss = U.readVmRssKb()
        local cur_fd = U.countOpenFds()
        if cur_rss > peak_rss then
            peak_rss = cur_rss
        end
        if cur_fd > peak_fd then
            peak_fd = cur_fd
        end

        if iters >= 3 and (U.nowSec() - t0) >= budget_sec then
            break
        end
        U.usleep(10000)
    end

    collectgarbage("collect")
    local end_fd = U.countOpenFds()
    local end_rss = U.readVmRssKb()
    assert((end_fd - base_fd) <= 8,
        string.format("selftest FD leak in %s: base=%d end=%d", name, base_fd, end_fd))
    Selftest.assertNoBusinessLoaded()

    return {
        ok = true,
        mode = "selftest",
        iterations = iters,
        ipc_roundtrips = ipc_checks,
        http_probes = http_checks,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
        fd_base = base_fd,
        fd_peak = peak_fd,
        fd_end = end_fd,
        rss_base_kb = base_rss,
        rss_peak_kb = peak_rss,
        rss_end_kb = end_rss,
    }
end

-- ============================================================================
-- Formal Stage-B / Release-Gate Targets (Real Plugin Modules + Real Chaos HTTP)
-- ============================================================================

local Mods = {}

function Formal.loadPluginModules()
    if Mods.loaded then
        return
    end
    assert(Cfg.repo ~= "" and lfs.attributes(Cfg.repo .. "/http_worker.lua", "mode") == "file",
        "MA_FUZZ_REPO does not point to mangaalpha.koplugin root: " .. tostring(Cfg.repo))
    package.path = Cfg.repo .. "/?.lua;" .. Cfg.repo .. "/?/init.lua;" .. package.path

    Mods.HttpWorker = require("http_worker")
    Mods.ApiClient = require("api_client")
    Mods.Storage = require("storage")
    Mods.UsbAuth = require("usb_auth")
    Mods.DiagLogger = require("diag_logger")
    Mods.ImagePipeline = require("reader/image_pipeline")
    Mods.StreamReader = require("reader/stream_reader")
    Mods.ReaderSettings = require("reader/reader_settings")
    Mods.loaded = true
end

function Formal.makeStorageOpts(subdir)
    local base = Cfg.data_root .. "/" .. subdir
    assert(U.mkdirRecursive(base .. "/data"))
    assert(U.mkdirRecursive(base .. "/settings"))
    return {
        data_dir = base .. "/data",
        settings_dir = base .. "/settings",
    }
end

function Formal.fuzz_ffi_ipc(budget_sec)
    Formal.loadPluginModules()
    local HttpWorker = Mods.HttpWorker
    local t0 = U.nowSec()
    local base_fd = U.countOpenFds()
    local base_rss = U.readVmRssKb()

    -- Real subprocess worker pool: ZERO mock transport callback!
    local pool = HttpWorker.Pool.new({ is_high_ram = false })
    local sink_dir = Cfg.data_root .. "/ipc_sinks"
    assert(U.mkdirRecursive(sink_dir))

    local lanes = {
        HttpWorker.LANE_INTERACTIVE,
        HttpWorker.LANE_PREFETCH,
        HttpWorker.LANE_DOWNLOAD,
    }
    local paths = {
        "/health",
        "/api/v1/series",
        "/api/v1/books/book-manga-01/pages",
        "/opds/v1.2/books/book-manga-01/pages/1?convert=jpeg&zero_based=false&updateProgress=false",
        "/opds/v1.2/books/book-manga-01/pages/5?convert=jpeg&zero_based=false&updateProgress=false",
        "/opds/v1.2/books/book-manga-01/pages/6?convert=jpeg&zero_based=false&updateProgress=false",
    }

    local enqueued = 0
    local completed = 0
    local cancelled = 0
    local active_ids = {}

    local ok_run, err_run = pcall(function()
        while true do
            enqueued = enqueued + 1
            local use_sink = (enqueued % 5 == 0)
            local lane = use_sink and HttpWorker.LANE_DOWNLOAD or U.randChoice(lanes)
            local req_path = use_sink and "/api/v1/books/book-epub-01/file" or U.randChoice(paths)
            local sink_path = use_sink and (sink_dir .. "/epub_" .. tostring(enqueued) .. ".bin") or nil

            -- Intentionally attach forbidden headers to prove HttpWorker strips them (INVARIANT §1.3).
            local headers = {
                ["X-API-Key"] = (enqueued % 7 == 0) and "" or Cfg.api_key,
                ["Origin"] = "http://evil.invalid",
                ["Referer"] = "http://evil.invalid/ref",
                ["Sec-Fetch-Site"] = "cross-site",
            }

            local tid = pool:enqueue({
                url = Cfg.server_url .. req_path,
                method = "GET",
                headers = headers,
                lane = lane,
                sink_path = sink_path,
                block_timeout = 3,
                total_timeout = 6,
            }, function(_res)
                completed = completed + 1
            end)

            if tid then
                active_ids[#active_ids + 1] = tid
            end

            -- High-frequency pollOnce + randomized cancellation of in-flight OS subprocesses.
            for _p = 1, 3 do
                pool:pollOnce()
                U.usleep(3000)
            end

            if #active_ids >= 3 and U.randInt(1, 4) == 1 then
                local kill_idx = U.randInt(1, #active_ids)
                local victim = table.remove(active_ids, kill_idx)
                if pool:cancel(victim) then
                    cancelled = cancelled + 1
                end
            end

            if Cfg.inject_fail and enqueued >= 3 then
                error("MA_FUZZ_INJECTED_FAILURE: intentional fault in fuzz_ffi_ipc")
            end

            if enqueued >= 6 and (U.nowSec() - t0) >= budget_sec then
                break
            end
        end

        -- Drain remaining tasks briefly, then force clean pool shutdown.
        U.pumpPoolUntil(pool, function()
            local st = pool:stats()
            return st.active == 0 and st.queued == 0
        end, 4.0)
    end)

    pool:closeAll()
    U.removeRecursive(sink_dir)
    if not ok_run then
        error(err_run)
    end

    local st = pool:stats()
    assert(st.active == 0 and st.queued == 0,
        string.format("HttpWorker pool not drained after closeAll: active=%d queued=%d", st.active, st.queued))

    -- Cross-check server /_test/state for zero forbidden header violations (INVARIANT §1.3).
    local ok_st, code_st, body_st = U.realHttpGet(Cfg.server_url .. "/_test/state")
    assert(ok_st and code_st == 200, "failed to read /_test/state after fuzz_ffi_ipc")
    assert(body_st:find('"forbidden_header_violations":[]', 1, true)
        or body_st:find('"forbidden_header_violations": []', 1, true),
        "INVARIANT §1.3 violation: server saw forbidden header during fuzz_ffi_ipc")

    collectgarbage("collect")
    local end_fd = U.countOpenFds()
    local end_rss = U.readVmRssKb()
    assert((end_fd - base_fd) <= 8,
        string.format("fuzz_ffi_ipc FD leak detected: base=%d end=%d", base_fd, end_fd))

    return {
        ok = true,
        iterations = enqueued,
        completed = completed,
        cancelled = cancelled,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
        fd_base = base_fd,
        fd_end = end_fd,
        rss_base_kb = base_rss,
        rss_end_kb = end_rss,
    }
end

function Formal.fuzz_image_magic(budget_sec)
    Formal.loadPluginModules()
    local ImagePipeline = Mods.ImagePipeline
    local Blitbuffer = Env.Blitbuffer
    local t0 = U.nowSec()
    local base_rss = U.readVmRssKb()

    -- Fetch genuine multi-format seed corpus from synthetic_ma_server.py over real TCP HTTP.
    local corpus = {}
    for page_num = 1, 6 do
        local url = string.format("%s/api/v1/books/book-manga-01/pages/%d/raw", Cfg.server_url, page_num)
        for _try = 1, 5 do
            local ok_g, code_g, body_g = U.realHttpGet(url, { ["X-API-Key"] = Cfg.api_key })
            if ok_g and code_g == 200 and #body_g > 64 then
                corpus[#corpus + 1] = { page = page_num, bytes = body_g }
                break
            end
        end
    end
    assert(#corpus >= 3, "failed to fetch genuine image corpus from synthetic_ma_server.py")

    -- Static adversarial malformed buffers (magic mismatches, GIF, zero/huge dimensions, truncated headers).
    local malformed = {
        "",
        "\0",
        "GIF89a\1\0\1\0\0\0\0;",
        "\137PNG\r\n\26\n\0\0\0\13IHDR\255\255\0\0\0\0\0\1\8\2\0\0\0",
        "\255\216\255\224\0\16JFIF\0\1\1\0\0\1\0\1\0\0\255\192\0\11\8\255\255\0\1\1\1\17\0",
        "RIFF\24\0\0\0WEBPVP8L\10\0\0\0\47\255\255\255\255\0",
        "\255\216" .. corpus[1].bytes, -- JPEG magic prepended to PNG
        "\137PNG\r\n\26\n" .. U.randBytes(48),
    }

    local iters = 0
    local decoded_ok = 0
    local malformed_handled = 0
    local rot_choices = { 0, 90, 180, 270 }

    while true do
        iters = iters + 1
        local want_color = (U.randInt(0, 1) == 1)
        local is_high_ram = (U.randInt(0, 1) == 1)
        local max_w = U.randChoice({ 600, 800, 1264, 1404 })
        local max_h = U.randChoice({ 800, 1200, 1680, 1872 })

        local payload
        local expect_valid = false
        if iters <= #corpus or (iters % 3 ~= 0) then
            local entry = corpus[((iters - 1) % #corpus) + 1]
            if iters <= #corpus or U.randInt(1, 3) ~= 1 then
                payload = entry.bytes
                expect_valid = true
            else
                -- Mutated/truncated copy of a valid image.
                local cut = math.max(1, math.floor(#entry.bytes * U.randInt(1, 60) / 100))
                payload = entry.bytes:sub(1, cut)
            end
        else
            payload = U.randChoice(malformed)
            if U.randInt(0, 1) == 1 then
                payload = payload .. U.randBytes(U.randInt(1, 64))
            end
        end

        local fmt = ImagePipeline.sniffFormat(payload)
        assert(fmt == nil or type(fmt) == "string", "sniffFormat returned non-string")
        local pw, ph = ImagePipeline.probeDimensions(payload)
        assert(pw == nil or type(pw) == "number", "probeDimensions width must be number/nil")
        assert(ph == nil or type(ph) == "number", "probeDimensions height must be number/nil")

        local bb, meta, dec_err = ImagePipeline.decodeAndTransform(payload, {
            want_color = want_color,
            is_high_ram = is_high_ram,
            max_w = max_w,
            max_h = max_h,
            auto_crop = (U.randInt(0, 1) == 1),
            rotate_deg = U.randChoice(rot_choices),
            level_enabled = (U.randInt(0, 1) == 1),
            level_black = U.randInt(0, 30),
            level_white = U.randInt(70, 100),
            level_center = U.randInt(30, 70),
            invert = (U.randInt(0, 1) == 1),
        })

        if bb ~= nil then
            assert(meta == nil or type(meta) == "table", "decodeAndTransform meta must be table/nil")
            decoded_ok = decoded_ok + 1
            local bw, bh = bb:getWidth(), bb:getHeight()
            assert(bw > 0 and bh > 0, "decoded Blitbuffer has non-positive dimensions")
            if not is_high_ram then
                local bpp = want_color and 4 or 1
                assert(bw * bh * bpp <= ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM + 4096,
                    string.format("AT-03 Low-RAM output byte budget exceeded: %dx%d*%d", bw, bh, bpp))
            end
            -- Explicit native Blitbuffer release on every iteration.
            bb:free()
        else
            if expect_valid and iters <= #corpus then
                error(string.format("valid corpus page failed decode: iter=%d err=%s", iters, tostring(dec_err)))
            end
            malformed_handled = malformed_handled + 1
        end

        -- Also fuzz 256-byte LUT on both grayscale TYPE_BB8 and color TYPE_BBRGB32 Blitbuffers.
        if iters % 4 == 0 then
            local lut = ImagePipeline.buildLevelsLut({
                level_enabled = true,
                level_black = U.randInt(0, 35),
                level_white = U.randInt(65, 100),
                level_center = U.randInt(25, 75),
                invert = (U.randInt(0, 1) == 1),
            })
            assert(lut ~= nil, "buildLevelsLut returned nil")
            local gbb = Blitbuffer.new(32, 32, Blitbuffer.TYPE_BB8)
            gbb:fill(Blitbuffer.Color8(128))
            ImagePipeline.applyLutInPlace(gbb, lut, { want_color = false })
            gbb:free()

            local cbb = Blitbuffer.new(32, 32, Blitbuffer.TYPE_BBRGB32)
            cbb:fill(Blitbuffer.ColorRGB32(200, 110, 40, 255))
            ImagePipeline.applyLutInPlace(cbb, lut, { want_color = true })
            cbb:free()
        end

        if Cfg.inject_fail and iters >= 3 then
            error("MA_FUZZ_INJECTED_FAILURE: intentional fault in fuzz_image_magic")
        end

        if iters >= #corpus + 4 and (U.nowSec() - t0) >= budget_sec then
            break
        end
    end

    collectgarbage("collect")
    return {
        ok = true,
        iterations = iters,
        decoded_ok = decoded_ok,
        malformed_handled = malformed_handled,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
        rss_base_kb = base_rss,
        rss_end_kb = U.readVmRssKb(),
    }
end

function Formal.fuzz_redaction_auth(budget_sec)
    Formal.loadPluginModules()
    local UsbAuth = Mods.UsbAuth
    local DiagLogger = Mods.DiagLogger
    local t0 = U.nowSec()
    local iters = 0

    local diag = DiagLogger.new({ device_id = "fuzz-dev-01" })

    while true do
        iters = iters + 1

        -- Generate dynamic synthetic secrets & private endpoints at runtime (zero repo literals).
        local key_secret = "fk" .. "115_" .. U.randAlnum(22)
        local bearer_secret = "tok_" .. U.randAlnum(24)
        local basic_secret = "YmFzZV9" .. U.randAlnum(20)
        local pass_secret = "pw_" .. U.randAlnum(14)
        local lan_ip = string.format("%d.%d.%d.%d", 10, U.randInt(1, 250), U.randInt(1, 250), U.randInt(2, 250))
        local lan_port = U.randInt(8000, 9999)
        local lan_url = string.format("http://%s:%d/api/v1/series", lan_ip, lan_port)
        local host_local = "nas-" .. U.randAlnum(6) .. ".local"

        -- 1. Fuzz UsbAuth.parseAuthContent (valid, BOM, UTF-16 rejection, random garbage).
        local valid_txt = "\239\187\191" .. lan_url .. "\r\n" .. key_secret .. "\r\ninsecure_tls=1\r\n"
        local parsed, perr = UsbAuth.parseAuthContent(valid_txt)
        assert(parsed ~= nil and perr == nil, "UsbAuth failed valid UTF-8 BOM input: " .. tostring(perr))
        assert(parsed.api_key == key_secret and parsed.insecure_tls == true, "UsbAuth parsed fields mismatch")

        local utf16_p, utf16_e = UsbAuth.parseAuthContent("\255\254h\0t\0t\0p\0")
        assert(utf16_p == nil and utf16_e == "utf16_unsupported", "UsbAuth must reject UTF-16 LE BOM")

        local rand_auth = U.randBytes(U.randInt(0, 128))
        local rp, re = UsbAuth.parseAuthContent(rand_auth)
        assert(rp == nil or type(rp) == "table", "parseAuthContent result must be table/nil")
        assert(re == nil or type(re) == "string", "parseAuthContent err must be string/nil")

        -- 2. Fuzz DiagLogger:redact across headers, query tokens, Basic/Bearer, LAN IPs & bad UTF-8.
        local secrets = {
            api_key = key_secret,
            server_url = lan_url,
            password = pass_secret,
        }
        local bad_utf8 = "\128\255\254\192\175\224\128"
        local raw_log = table.concat({
            "X-API-Key: " .. key_secret,
            "x-api-key=" .. key_secret,
            "Authorization: Bearer " .. bearer_secret,
            "Proxy-Authorization: Basic " .. basic_secret,
            "Cookie: ma_session=" .. bearer_secret,
            "GET " .. lan_url .. "?api_key=" .. key_secret .. "&token=" .. bearer_secret,
            "Host: " .. host_local .. ":" .. tostring(lan_port),
            "password=" .. pass_secret,
            "bad=" .. bad_utf8,
        }, "\n")

        local redacted = diag:redact(raw_log, secrets)
        assert(not redacted:find(key_secret, 1, true), "INVARIANT §1.5 leak: X-API-Key survived redaction")
        assert(not redacted:find(bearer_secret, 1, true), "INVARIANT §1.5 leak: Bearer/token survived redaction")
        assert(not redacted:find(basic_secret, 1, true), "INVARIANT §1.5 leak: Basic token survived redaction")
        assert(not redacted:find(pass_secret, 1, true), "INVARIANT §1.5 leak: password survived redaction")
        assert(not redacted:find(lan_ip, 1, true), "INVARIANT §1.5 leak: private LAN IP survived redaction")
        assert(not redacted:find(host_local, 1, true), "INVARIANT §1.5 leak: .local host survived redaction")

        -- 3. Fuzz AT-07 payload bounds under giant stack traces & 100KB crash logs + escape bloat.
        diag:record("WARN", "fuzz", raw_log)
        if iters % 5 == 0 then
            local huge_stack = string.rep('stack frame "quote" \\ ' .. key_secret .. " " .. lan_url .. "\n", 450)
            local huge_crash = string.rep(
                "crash_tail Authorization: Bearer " .. bearer_secret .. " " .. bad_utf8 .. "\n", 600
            )
            local probe = diag:buildProbePayload({
                label = "fuzz-" .. tostring(iters),
                secrets = secrets,
                error_message = "boom " .. key_secret,
                traceback = huge_stack,
                crash_log = huge_crash,
            })
            assert(type(probe) == "table" and type(probe.report) == "string", "buildProbePayload returned nil")
            assert(#probe.report <= DiagLogger.DIAG_MAX_REPORT_BYTES,
                string.format("AT-07 report cap violated: %d > %d", #probe.report, DiagLogger.DIAG_MAX_REPORT_BYTES))
            local json_str = DiagLogger.encodeProbeJson(probe.deviceId, probe.label, probe.report)
            assert(#json_str <= DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES,
                string.format("AT-07 JSON cap violated: %d > %d", #json_str, DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES))
            assert(not json_str:find(key_secret, 1, true), "AT-07 probe JSON leaked api_key")
            assert(not json_str:find(bearer_secret, 1, true), "AT-07 probe JSON leaked bearer token")
            assert(not json_str:find(lan_ip, 1, true), "AT-07 probe JSON leaked private LAN IP")
        end

        if Cfg.inject_fail and iters >= 3 then
            error("MA_FUZZ_INJECTED_FAILURE: intentional fault in fuzz_redaction_auth")
        end

        if iters >= 10 and (U.nowSec() - t0) >= budget_sec then
            break
        end
    end

    return {
        ok = true,
        iterations = iters,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
    }
end

function Formal.fuzz_render_slot_fsm(budget_sec)
    Formal.loadPluginModules()
    local StreamReader = Mods.StreamReader
    local ReaderSettings = Mods.ReaderSettings
    local HttpWorker = Mods.HttpWorker
    local ApiClient = Mods.ApiClient
    local Storage = Mods.Storage

    local t0 = U.nowSec()
    local iters = 0
    local modes = { "default_rtl", "ltr", "rtl", "vertical_paged" }
    local dual_modes = { "off", "landscape_auto", "always" }
    local screens = {
        { w = 600, h = 800, is_landscape = false },
        { w = 1404, h = 1872, is_landscape = false },
        { w = 2480, h = 1860, is_landscape = true },
    }

    -- Phase 1: Pure slot-builder & tap-zone state machine fuzzing across spreads/tall-strips/RTL/dual.
    local pure_deadline = t0 + math.max(0.2, budget_sec * 0.5)
    while true do
        iters = iters + 1
        local n_pages = U.randInt(1, 24)
        local pages = {}
        for p = 1, n_pages do
            local kind = U.randInt(1, 5)
            local pw, ph
            if kind == 1 then
                pw, ph = 800, 1200 -- normal portrait
            elseif kind == 2 then
                pw, ph = 1600, 1000 -- wide spread (1.6x, split eligible)
            elseif kind == 3 then
                pw, ph = 2400, 900 -- ultra-wide (> 2.1x)
            elseif kind == 4 then
                pw, ph = 600, 2400 -- tall vertical strip (85% step)
            else
                pw, ph = 0, 0 -- unknown dimensions (lazy probe)
            end
            pages[p] = { number = p, width = pw, height = ph, mediaType = "image/png" }
        end

        local settings = {
            reading_mode = U.randChoice(modes),
            dual_page_mode = U.randChoice(dual_modes),
            split_wide_pages = (U.randInt(0, 1) == 1),
            reverse_split_order = (U.randInt(0, 1) == 1),
            cover_first = (U.randInt(0, 1) == 1),
            tap_zone_scheme = U.randChoice({ "default_lr", "l_shaped", "kindlish" }),
            tap_zone_invert = U.randChoice({ "none", "horizontal", "vertical", "both" }),
        }
        local sm = U.randChoice(screens)
        local slots, page_to_slot = StreamReader.buildRenderSlots(pages, settings, sm)
        assert(type(slots) == "table" and #slots >= 1, "buildRenderSlots produced 0 slots")
        assert(type(page_to_slot) == "table", "buildRenderSlots missing page_to_slot")

        for s = 1, #slots do
            local sl = slots[s]
            assert(sl.slot_index == s, "slot_index discontinuity")
            assert(type(sl.items) == "table" and #sl.items >= 1, "slot has 0 items")
            assert(sl.progress_page >= 1 and sl.progress_page <= n_pages, "slot progress_page out of range")
        end

        local target_p = U.randInt(1, n_pages)
        local found_idx = StreamReader.findSlotForPage(slots, target_p, U.randInt(0, 1) == 1)
        assert(found_idx >= 1 and found_idx <= #slots, "findSlotForPage out of bounds")

        local act = StreamReader.resolveTapAction(U.randInt(0, 100) / 100, U.randInt(0, 100) / 100, settings)
        assert(act == nil or type(act) == "string", "resolveTapAction must return string/nil")
        local rects = StreamReader.getTapZoneRects(settings)
        assert(type(rects) == "table", "getTapZoneRects returned non-table")

        if Cfg.inject_fail and iters >= 3 then
            error("MA_FUZZ_INJECTED_FAILURE: intentional fault in fuzz_render_slot_fsm")
        end

        if iters >= 12 and U.nowSec() >= pure_deadline then
            break
        end
    end

    -- Phase 2: Live StreamReader FSM + QuadrantZoom + render_profile_gen mutations over real HTTP.
    local storage_opts = Formal.makeStorageOpts("fsm_live")
    local pool = HttpWorker.Pool.new({ is_high_ram = false })
    local api_client = ApiClient.new({
        server_url = Cfg.server_url,
        api_key = Cfg.api_key,
        device_id = "fuzz-fsm-dev",
        storage = Storage,
        storage_opts = storage_opts,
        pool = pool,
    })
    local rsettings = ReaderSettings.new({
        storage = Storage,
        storage_opts = storage_opts,
        api_client = api_client,
        device_id = "fuzz-fsm-dev",
        device = Env.Device,
        screen = Env.Screen,
        ui_manager = Env.UIManager,
    })

    local book = {
        id = "book-manga-01",
        seriesId = "series-manga-01",
        name = "Vol 1",
        number = 1,
        media = { mediaProfile = "DIVINA", pagesCount = 6 },
    }
    local reader = StreamReader.new({
        book = book,
        books = { book },
        api_client = api_client,
        storage = Storage,
        storage_opts = storage_opts,
        reader_settings = rsettings,
        device_id = "fuzz-fsm-dev",
        device = Env.Device,
        screen = Env.Screen,
        ui_manager = Env.UIManager,
    })

    local ok_live, err_live = pcall(function()
        reader:open()
        U.pumpPoolUntil(pool, function()
            return type(reader.slots) == "table" and #reader.slots >= 1
        end, 6.0)

        local live_ops = 0
        while true do
            live_ops = live_ops + 1
            iters = iters + 1
            local op = U.randInt(1, 6)
            if op == 1 then
                reader:nextSlot()
            elseif op == 2 then
                reader:prevSlot()
            elseif op == 3 then
                reader:goToPage(U.randInt(1, 6))
            elseif op == 4 then
                if reader:isQuadrantZoomActive() then
                    reader:panQuadrantZoom(U.randInt(-40, 40), U.randInt(-40, 40))
                    reader:exitQuadrantZoom()
                else
                    reader:enterQuadrantZoom(U.randInt(1, 4))
                end
            elseif op == 5 then
                -- Mutate render_profile_gen via real ReaderSettings and notify StreamReader.
                rsettings:setSetting("series", "series-manga-01", "split_wide_pages", U.randInt(0, 1) == 1)
                rsettings:setSetting("global", nil, "level_enabled", U.randInt(0, 1) == 1)
                reader:onSettingsChanged()
            else
                reader:paintTo(Env.Screen.bb, 0, 0)
            end

            pool:pollOnce()
            Env.UIManager:_checkTasks()
            U.usleep(5000)

            if live_ops >= 6 and (U.nowSec() - t0) >= budget_sec then
                break
            end
        end
    end)

    pcall(reader.close, reader)
    pcall(reader.onCloseWidget, reader)
    pcall(rsettings.close, rsettings)
    pool:closeAll()

    if not ok_live then
        error(err_live)
    end
    assert(reader:getDecodedStashCount() == 0, "StreamReader leaked decoded Blitbuffers after close")

    return {
        ok = true,
        iterations = iters,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
    }
end

function Formal.fuzz_outbox_storage(budget_sec)
    Formal.loadPluginModules()
    local Storage = Mods.Storage
    local t0 = U.nowSec()

    local tmp_before = U.snapshotTmpPluginEntries()
    local storage_opts = Formal.makeStorageOpts("storage_fuzz")
    local data_root = Storage.getDataRoot(storage_opts)
    assert(data_root:sub(1, 5) ~= "/tmp/", "INVARIANT §1.4: storage data_root must NOT reside under /tmp/")

    local zones = assert(Storage.ensureZones(storage_opts))
    assert(zones.covers:sub(1, 5) ~= "/tmp/", "INVARIANT §1.4: cover cache must NOT reside under /tmp/")

    -- Plant sentinel files in downloads/ and state/ to assert clearTempCache NEVER touches them.
    local dl_sentinel = zones.downloads .. "/keep_download.marker"
    local st_sentinel = zones.state .. "/keep_state.marker"
    assert(Storage.atomicWriteFile(dl_sentinel, "DOWNLOAD_SENTINEL", storage_opts))
    assert(Storage.atomicWriteFile(st_sentinel, "STATE_SENTINEL", storage_opts))

    -- 1. Verify 32 MiB AT-06 constant & LRU eviction ordering (oldest evicted first, newest preserved).
    assert(Storage.COVER_DISK_CACHE_MAX_BYTES == 33554432, "AT-06 COVER_DISK_CACHE_MAX_BYTES mismatch")
    local payload_64k = string.rep("C", 65536)
    for idx = 1, 10 do
        local cpath = Storage.getCoverCachePath("series", "lru_" .. tostring(idx), storage_opts)
        assert(Storage.atomicWriteFile(cpath, payload_64k, storage_opts))
        assert(Storage.touchCoverCache(cpath, { now = 1700000000 + idx * 10 }))
    end
    local pruned = Storage.pruneCoverCache({
        data_dir = storage_opts.data_dir,
        settings_dir = storage_opts.settings_dir,
        max_bytes = 262144, -- keep newest 4 x 64 KiB
    })
    assert(pruned.deleted == 6 and pruned.remaining_bytes <= 262144,
        string.format("LRU prune mismatch: deleted=%d remaining=%d", pruned.deleted, pruned.remaining_bytes))
    assert(lfs.attributes(Storage.getCoverCachePath("series", "lru_1", storage_opts)) == nil,
        "LRU failed to evict oldest cover")
    assert(lfs.attributes(Storage.getCoverCachePath("series", "lru_10", storage_opts), "mode") == "file",
        "LRU evicted newest cover")

    -- 2. Fuzz atomic writes, progress outbox monotonicity, and corrupted-file recovery.
    local iters = 0
    while true do
        iters = iters + 1
        local bid = "book-" .. tostring(U.randInt(1, 8))
        local page = U.randInt(1, 50)
        local completed = (U.randInt(1, 6) == 1)
        local ok_enq, err_enq = Storage.enqueueProgress({
            book_id = bid,
            page = page,
            completed = completed,
            client_ts = 1700000000 + iters,
        }, storage_opts)
        assert(ok_enq and err_enq == nil, "enqueueProgress failed: " .. tostring(err_enq))

        local outbox, load_err = Storage.loadProgressOutbox(storage_opts)
        assert(type(outbox) == "table" and load_err == nil, "loadProgressOutbox failed: " .. tostring(load_err))
        assert(type(outbox[bid]) == "table" and outbox[bid].page >= 1, "outbox entry missing/invalid")

        -- Verify no leftover .tmp files in state/.
        for entry in lfs.dir(zones.state) do
            assert(not entry:match("%.tmp$"), "leftover .tmp file in state/: " .. entry)
        end

        -- Corrupt outbox periodically and prove safe recovery without crashing.
        if iters % 10 == 0 then
            local ob_path = Storage.getProgressOutboxPath(storage_opts)
            local fh = assert(io.open(ob_path, "wb"))
            fh:write("return { broken_syntax = [[[ " .. U.randBytes(16))
            fh:close()
            local rec_tbl, rec_err = Storage.loadProgressOutbox(storage_opts)
            assert(type(rec_tbl) == "table" and rec_err ~= nil, "expected error on corrupted outbox")
            -- Re-enqueue cleanly overwrites corrupted file via atomic rename.
            assert(Storage.enqueueProgress({ book_id = bid, page = page, client_ts = 1700000000 + iters }, storage_opts))
        end

        if iters % 12 == 0 then
            local cleared = Storage.clearTempCache(storage_opts)
            assert(cleared and cleared.ok == true, "clearTempCache failed")
            assert(lfs.attributes(dl_sentinel, "mode") == "file", "INVARIANT §1.4: clearTempCache deleted downloads/")
            assert(lfs.attributes(st_sentinel, "mode") == "file", "INVARIANT §1.4: clearTempCache deleted state/")
        end

        if Cfg.inject_fail and iters >= 3 then
            error("MA_FUZZ_INJECTED_FAILURE: intentional fault in fuzz_outbox_storage")
        end

        if iters >= 15 and (U.nowSec() - t0) >= budget_sec then
            break
        end
    end

    -- Assert zero new mangaalpha / cover cache writes appeared in /tmp.
    local tmp_after = U.snapshotTmpPluginEntries()
    for name in pairs(tmp_after) do
        assert(tmp_before[name], "INVARIANT §1.4 violation: plugin wrote cache artifact to /tmp/" .. name)
    end

    return {
        ok = true,
        iterations = iters,
        lru_deleted = pruned.deleted,
        tmp_cache_writes = 0,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
    }
end

function Formal.soak_lowram_chaos(budget_sec)
    Formal.loadPluginModules()
    local HttpWorker = Mods.HttpWorker
    local ApiClient = Mods.ApiClient
    local Storage = Mods.Storage
    local DiagLogger = Mods.DiagLogger
    local ImagePipeline = Mods.ImagePipeline
    local StreamReader = Mods.StreamReader

    local t0 = U.nowSec()
    collectgarbage("collect")
    local base_fd = U.countOpenFds()
    local base_rss = U.readVmRssKb()
    local peak_fd = base_fd
    local peak_rss = base_rss
    local samples = {}

    local storage_opts = Formal.makeStorageOpts("soak_chaos")
    local pool = HttpWorker.Pool.new({ is_high_ram = false })
    local api_client = ApiClient.new({
        server_url = Cfg.server_url,
        api_key = Cfg.api_key,
        device_id = "soak-lowram-01",
        storage = Storage,
        storage_opts = storage_opts,
        pool = pool,
    })
    local diag = DiagLogger.new({ device_id = "soak-lowram-01", api_client = api_client })

    local book = {
        id = "book-manga-01",
        seriesId = "series-manga-01",
        name = "Vol 1",
        number = 1,
        media = { mediaProfile = "DIVINA", pagesCount = 6 },
    }
    local reader = StreamReader.new({
        book = book,
        books = { book },
        api_client = api_client,
        storage = Storage,
        storage_opts = storage_opts,
        device_id = "soak-lowram-01",
        device = Env.Device,
        screen = Env.Screen,
        ui_manager = Env.UIManager,
    })

    local turns = 0
    local http_ok = 0
    local http_chaos_err = 0
    local last_sample_t = t0

    local ok_soak, err_soak = pcall(function()
        reader:open()
        U.pumpPoolUntil(pool, function()
            return type(reader.slots) == "table" and #reader.slots >= 1
        end, 6.0)

        while true do
            turns = turns + 1
            if turns % 2 == 1 then
                reader:nextSlot()
            else
                reader:goToPage(((turns - 1) % 6) + 1)
            end

            -- Concurrent real HTTP page fetch + real decode + explicit free under chaos.
            local page_num = ((turns - 1) % 6) + 1
            local page_url = string.format(
                "%s/opds/v1.2/books/book-manga-01/pages/%d?convert=jpeg&zero_based=false&updateProgress=false",
                Cfg.server_url, page_num
            )
            local done = false
            pool:enqueue({
                url = page_url,
                method = "GET",
                headers = { ["X-API-Key"] = Cfg.api_key },
                lane = HttpWorker.LANE_INTERACTIVE,
                block_timeout = 3,
                total_timeout = 6,
            }, function(res)
                if res and res.ok and type(res.body) == "string" and #res.body > 0 then
                    http_ok = http_ok + 1
                    local bb = ImagePipeline.decodeAndTransform(res.body, {
                        want_color = false,
                        is_high_ram = false,
                        max_w = 1404,
                        max_h = 1872,
                    })
                    if bb ~= nil then
                        -- Immediately free native Blitbuffer.
                        bb:free()
                    end
                else
                    http_chaos_err = http_chaos_err + 1
                end
                done = true
            end)

            U.pumpPoolUntil(pool, function()
                return done
            end, 4.0)

            reader:paintTo(Env.Screen.bb, 0, 0)

            -- Periodically exercise real progress outbox + real PATCH /read-progress & /eink/probe.
            if turns % 4 == 0 then
                Storage.enqueueProgress({
                    book_id = "book-manga-01",
                    page = page_num,
                    completed = false,
                }, storage_opts)
                local flushed = false
                api_client:flushProgressOutbox(Storage, storage_opts, function()
                    flushed = true
                end)
                U.pumpPoolUntil(pool, function()
                    return flushed
                end, 3.0)
            end

            if turns % 8 == 0 then
                local probed = false
                diag:uploadNow(api_client, "soak-turn-" .. tostring(turns), nil, function()
                    probed = true
                end)
                U.pumpPoolUntil(pool, function()
                    return probed
                end, 3.0)
            end

            local now = U.nowSec()
            if (now - last_sample_t) >= 1.0 then
                collectgarbage("collect")
                local fd_n = U.countOpenFds()
                local rss_n = U.readVmRssKb()
                if fd_n > peak_fd then
                    peak_fd = fd_n
                end
                if rss_n > peak_rss then
                    peak_rss = rss_n
                end
                samples[#samples + 1] = {
                    t_sec = math.floor((now - t0) * 100) / 100,
                    fd = fd_n,
                    rss_kb = rss_n,
                }
                last_sample_t = now
            end

            if Cfg.inject_fail and turns >= 2 then
                error("MA_FUZZ_INJECTED_FAILURE: intentional fault in soak_lowram_chaos")
            end

            if turns >= 3 and (now - t0) >= budget_sec then
                break
            end
        end
    end)

    pcall(reader.close, reader)
    pcall(reader.onCloseWidget, reader)
    pool:closeAll()

    if not ok_soak then
        error(err_soak)
    end

    collectgarbage("collect")
    local end_fd = U.countOpenFds()
    local end_rss = U.readVmRssKb()
    if end_fd > peak_fd then
        peak_fd = end_fd
    end
    if end_rss > peak_rss then
        peak_rss = end_rss
    end

    assert((end_fd - base_fd) <= 8,
        string.format("soak_lowram_chaos FD leak: base=%d end=%d peak=%d", base_fd, end_fd, peak_fd))
    assert(end_rss <= base_rss + 96 * 1024,
        string.format("soak_lowram_chaos RSS growth not converged: base=%dKB end=%dKB peak=%dKB",
            base_rss, end_rss, peak_rss))
    assert(peak_rss < 480 * 1024,
        string.format("soak_lowram_chaos peak RSS exceeded 512MB safety ceiling: %dKB", peak_rss))

    return {
        ok = true,
        turns = turns,
        http_ok = http_ok,
        http_chaos_err = http_chaos_err,
        elapsed_sec = math.floor((U.nowSec() - t0) * 1000) / 1000,
        fd_base = base_fd,
        fd_peak = peak_fd,
        fd_end = end_fd,
        rss_base_kb = base_rss,
        rss_peak_kb = peak_rss,
        rss_end_kb = end_rss,
        samples = samples,
    }
end

-- ============================================================================
-- Suite Entrypoint & Target Scheduler
-- ============================================================================

local function runSuite()
    initEnvironment()

    local suite_t0 = U.nowSec()
    local fuzz_count = 0
    for i = 1, #Cfg.targets do
        if Cfg.targets[i] ~= "soak_lowram_chaos" then
            fuzz_count = fuzz_count + 1
        end
    end
    local per_fuzz_budget = fuzz_count > 0 and math.max(0.25, Cfg.fuzz_seconds / fuzz_count) or Cfg.fuzz_seconds

    local report = {
        schema_version = 2,
        mode = Cfg.selftest and "selftest" or "formal",
        fault_injected = Cfg.inject_fail,
        seed = Cfg.seed,
        profile = os.getenv("KOREADER_HEADLESS_PROFILE") or os.getenv("KO_CLOSED_STACK_FLAVOR") or "unknown",
        arch = ffi.arch,
        ptr_size = ffi.sizeof("void*"),
        abi_32bit = os.getenv("MA_FUZZ_32BIT_ABI"),
        screen_w = (Env.Screen and Env.Screen:getWidth()) or tonumber(os.getenv("KO_SHIM_WIDTH")) or 0,
        screen_h = (Env.Screen and Env.Screen:getHeight()) or tonumber(os.getenv("KO_SHIM_HEIGHT")) or 0,
        fuzz_seconds = Cfg.fuzz_seconds,
        soak_seconds = Cfg.soak_seconds,
        targets_requested = Cfg.targets,
        results = {},
        fd_suite_base = U.countOpenFds(),
        rss_suite_base_kb = U.readVmRssKb(),
        ok = false,
        error = nil,
    }

    local all_ok = true
    local first_err = nil

    for i = 1, #Cfg.targets do
        local target_name = Cfg.targets[i]
        local budget = (target_name == "soak_lowram_chaos") and Cfg.soak_seconds or per_fuzz_budget

        local ok_t, res_or_err = xpcall(function()
            if Cfg.selftest then
                return Selftest.runTarget(target_name, budget)
            end
            local fn = assert(Formal[target_name], "unimplemented fuzz target: " .. target_name)
            return fn(budget)
        end, debug.traceback)

        if ok_t then
            report.results[target_name] = res_or_err
        else
            all_ok = false
            first_err = first_err or tostring(res_or_err)
            report.results[target_name] = {
                ok = false,
                error = tostring(res_or_err),
            }
            break
        end
    end

    collectgarbage("collect")
    report.fd_suite_end = U.countOpenFds()
    report.rss_suite_end_kb = U.readVmRssKb()
    report.elapsed_sec = math.floor((U.nowSec() - suite_t0) * 1000) / 1000
    report.ok = all_ok
    report.error = first_err

    if Cfg.report_json ~= "" then
        pcall(U.writeJsonFile, Cfg.report_json, report)
    end
    if Cfg.owns_data_root then
        pcall(U.removeRecursive, Cfg.data_root)
    end

    if not all_ok then
        io.stderr:write("LUA_FUZZ_SUITE_FAILED:\n" .. tostring(first_err) .. "\n")
        os.exit(1)
    end

    print(string.format(
        "LUA_FUZZ_SUITE_OK mode=%s targets=%d elapsed=%.2fs fd=%d->%d rss=%dKB->%dKB",
        report.mode,
        #Cfg.targets,
        report.elapsed_sec,
        report.fd_suite_base,
        report.fd_suite_end,
        report.rss_suite_base_kb,
        report.rss_suite_end_kb
    ))
    io.stdout:flush()
    io.stderr:flush()
    if (os.getenv("MA_FUZZ_32BIT_ABI") or "") ~= "" then
        -- Explicit clean exit avoids glibc 2.36 dlclose() ordering crash on older ARMv7 .so libs during lua_close().
        os.exit(0, false)
    end
end

runSuite()
