-- Black-box regression tests for HTTP 206 resume Fail-Closed, PID-isolated temp cleanup,
-- Storage.pruneOrphanTempFiles, main.lua startup sweep, and same-second outbox write_seq CAS.

local lfs = require("lfs")
local ApiClient = require("api_client")
local HttpWorker = require("http_worker")
local Storage = require("storage")
local DiagLogger = require("diag_logger")

local function makeTempDir(prefix)
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "reg")
    assert(lfs.mkdir(dir))
    return dir
end

local function removeTree(path)
    if type(path) ~= "string" or path == "" then
        return
    end
    local stat_fn = lfs.symlinkattributes or lfs.attributes
    local attr = stat_fn(path)
    if not attr then
        return
    end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                removeTree(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function readAllFile(path)
    local fh = io.open(path, "rb")
    if not fh then
        return nil
    end
    local data = fh:read("*a")
    fh:close()
    return data
end

local function writeAllFile(path, data)
    local fh = assert(io.open(path, "wb"))
    assert(fh:write(data))
    fh:close()
end

local function fileExists(path)
    return lfs.attributes(path) ~= nil
end

local function buildDistinct200KiBPayload()
    -- 200 KiB = 204800 bytes: 64 KiB (65536 B) prefix + 136 KiB (139264 B) suffix
    -- with distinct boundary signatures so truncation/shift bugs cannot pass silently.
    local head_tag = "EPUB_HEADER_START_PK\003\004"
    local mid_tag = "_BOUNDARY_64K_MARKER_"
    local tail_tag = "_EPUB_TRAILER_END_OK"
    local prefix = head_tag .. string.rep("H", 65536 - #head_tag - #mid_tag) .. mid_tag
    local suffix = "TAIL_START_" .. string.rep("T", 139264 - #"TAIL_START_" - #tail_tag) .. tail_tag
    assert(#prefix == 65536)
    assert(#suffix == 139264)
    return prefix, suffix, prefix .. suffix
end

describe("HTTP 206 resume Fail-Closed and temp lifecycle regressions", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("http_resume_reg")
    end)

    after_each(function()
        HttpWorker.closeAll()
        removeTree(tmp_dir)
    end)

    it("promotes interrupted 64 KiB stream from .<pid>.tmp to .part and resumes 206 to exact 200 KiB", function()
        local prefix, suffix, full_payload = buildDistinct200KiBPayload()
        local sink_path = tmp_dir .. "/book_200k.epub"
        local pid1_tmp = sink_path .. ".4321.tmp"
        local pid1_old_part = sink_path .. ".4321.part"
        local det_part = sink_path .. ".part"
        local pid2_resume = det_part .. ".4322.resume"

        local saw_pid1_tmp_during_stream = false
        -- Step 1: Initial download (resume_from_bytes = 0) streams 64 KiB then drops mid-stream (LuaSocket ltn12 style).
        local res1 = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b200/file",
            sink_path = sink_path,
            resume_from_bytes = 0,
            _posix = { getpid = function() return 4321 end },
            _http = {
                request = function(req)
                    req.sink(prefix)
                    saw_pid1_tmp_during_stream = fileExists(pid1_tmp)
                    -- Mirror real LuaSocket ltn12.pump.step error notification on mid-stream disconnect.
                    req.sink(nil, "closed")
                    return nil, "closed"
                end,
            },
        })

        assert.is_false(res1.ok)
        assert.is_true(saw_pid1_tmp_during_stream)
        assert.is_false(fileExists(sink_path))
        assert.is_false(fileExists(pid1_tmp))
        assert.is_false(fileExists(pid1_old_part))
        assert.is_true(fileExists(det_part))
        assert.are.equal(prefix, readAllFile(det_part))

        -- Step 2: Resume from 65536 with HTTP 206 Partial Content returning remaining 136 KiB.
        local saw_range_header = nil
        local saw_pid2_resume_during_stream = false
        local res2 = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b200/file",
            sink_path = sink_path,
            resume_from_bytes = #prefix,
            _posix = { getpid = function() return 4322 end },
            _http = {
                request = function(req)
                    saw_range_header = req.headers["Range"]
                    req.sink(suffix:sub(1, 70000))
                    saw_pid2_resume_during_stream = fileExists(pid2_resume)
                    req.sink(suffix:sub(70001))
                    req.sink(nil)
                    return 1, 206, {
                        ["content-range"] = string.format("bytes %d-%d/%d", #prefix, #full_payload - 1, #full_payload),
                    }
                end,
            },
        })

        assert.are.equal("bytes=65536-", saw_range_header)
        assert.is_true(saw_pid2_resume_during_stream)
        assert.is_true(res2.ok)
        assert.are.equal(206, res2.status)
        assert.are.equal(#full_payload, res2.bytes_written)
        assert.are.equal(full_payload, readAllFile(sink_path))
        assert.is_false(fileExists(det_part))
        assert.is_false(fileExists(pid2_resume))
        assert.is_false(fileExists(det_part .. ".resume"))
        assert.is_false(fileExists(det_part .. ".merged"))
    end)

    it("flushes sub-64KiB buffered bytes on mid-stream drop without promoting 0-byte failures", function()
        -- Sub-64KiB drop (still buffered inside makeStreamSink) must flush before promoting to .part.
        local sink_small = tmp_dir .. "/small_drop.epub"
        local small_prefix = "PK\003\004" .. string.rep("S", 20000)
        local res_small = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_small/file",
            sink_path = sink_small,
            _posix = { getpid = function() return 4401 end },
            _http = {
                request = function(req)
                    req.sink(small_prefix)
                    return nil, "timeout"
                end,
            },
        })
        assert.is_false(res_small.ok)
        assert.is_false(fileExists(sink_small))
        assert.is_false(fileExists(sink_small .. ".4401.tmp"))
        assert.are.equal(small_prefix, readAllFile(sink_small .. ".part"))

        -- 0-byte drop must delete .<pid>.tmp and leave no .part behind.
        local sink_zero = tmp_dir .. "/zero_drop.epub"
        local res_zero = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_zero/file",
            sink_path = sink_zero,
            _posix = { getpid = function() return 4402 end },
            _http = {
                request = function()
                    return nil, "closed"
                end,
            },
        })
        assert.is_false(res_zero.ok)
        assert.is_false(fileExists(sink_zero))
        assert.is_false(fileExists(sink_zero .. ".4402.tmp"))
        assert.is_false(fileExists(sink_zero .. ".part"))
    end)

    it("fails closed when HTTP 206 resume arrives with missing or truncated .part file", function()
        -- Case A: .part missing (existing_size == nil) -> MUST refuse to rename tail as complete file.
        local sink_missing = tmp_dir .. "/missing_part.epub"
        local part_missing = sink_missing .. ".part"
        local resume_tmp_a = part_missing .. ".5100.resume"
        local tail_bytes = string.rep("Z", 4096)

        local res_missing = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_miss/file",
            sink_path = sink_missing,
            resume_from_bytes = 65536,
            _posix = { getpid = function() return 5100 end },
            _http = {
                request = function(req)
                    req.sink(tail_bytes)
                    req.sink(nil)
                    return 1, 206, { ["content-range"] = "bytes 65536-69631/69632" }
                end,
            },
        })

        assert.is_false(res_missing.ok)
        assert.is_truthy(res_missing.error:find("missing or truncated partial file for 206 resume", 1, true))
        assert.is_false(fileExists(sink_missing))
        assert.is_false(fileExists(part_missing))
        assert.is_false(fileExists(resume_tmp_a))
        assert.is_false(fileExists(part_missing .. ".resume"))

        -- Case B: .part shorter than resume_from (existing_size < resume_from) -> MUST fail closed.
        local sink_trunc = tmp_dir .. "/trunc_part.epub"
        local part_trunc = sink_trunc .. ".part"
        local resume_tmp_b = part_trunc .. ".5101.resume"
        writeAllFile(part_trunc, string.rep("P", 1024))

        local res_trunc = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_trunc/file",
            sink_path = sink_trunc,
            resume_from_bytes = 65536,
            _posix = { getpid = function() return 5101 end },
            _http = {
                request = function(req)
                    req.sink(tail_bytes)
                    req.sink(nil)
                    return 1, 206, { ["content-range"] = "bytes 65536-69631/69632" }
                end,
            },
        })

        assert.is_false(res_trunc.ok)
        assert.is_truthy(res_trunc.error:find("missing or truncated partial file for 206 resume", 1, true))
        assert.is_false(fileExists(sink_trunc))
        assert.is_false(fileExists(resume_tmp_b))
        assert.is_false(fileExists(part_trunc .. ".resume"))
    end)

    it("rejects unexpected HTTP 206 when resume_from == 0 and leaves zero temp files", function()
        local sink_path = tmp_dir .. "/unexpected_206.epub"
        local pid_tmp = sink_path .. ".5200.tmp"
        local det_part = sink_path .. ".part"

        local res = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_206_zero/file",
            sink_path = sink_path,
            resume_from_bytes = 0,
            _posix = { getpid = function() return 5200 end },
            _http = {
                request = function(req)
                    req.sink(string.rep("Q", 8192))
                    req.sink(nil)
                    return 1, 206, { ["content-range"] = "bytes 0-8191/65536" }
                end,
            },
        })

        assert.is_false(res.ok)
        assert.are.equal(206, res.status)
        assert.is_false(fileExists(sink_path))
        assert.is_false(fileExists(pid_tmp))
        assert.is_false(fileExists(det_part))
    end)

    it("fails closed on invalid, mismatched, partial-slice, length-mismatch, or wildcard 206 Content-Range", function()
        local prefix, suffix, full_payload = buildDistinct200KiBPayload()
        local cases = {
            {
                name = "missing_header",
                headers = {},
                body = suffix,
                err_substr = "Content-Range",
            },
            {
                name = "wrong_start_offset",
                headers = { ["Content-Range"] = string.format("bytes 0-%d/%d", #suffix - 1, #suffix) },
                body = suffix,
                err_substr = "start offset",
            },
            {
                name = "bounded_mid_slice",
                headers = { ["Content-Range"] = "bytes 65536-131071/204800" },
                body = suffix:sub(1, 65536),
                err_substr = "incomplete 206 Content-Range response",
            },
            {
                name = "body_length_mismatch",
                headers = { ["content-range"] = string.format("bytes %d-%d/%d", #prefix, #full_payload - 1, #full_payload) },
                body = suffix:sub(1, #suffix - 10),
                err_substr = "mismatches Content-Range",
            },
            {
                name = "wildcard_total",
                headers = { ["CONTENT-RANGE"] = string.format("BYTES %d-%d/*", #prefix, #full_payload - 1) },
                body = suffix,
                err_substr = "incomplete 206 Content-Range response",
            },
        }

        for idx, tc in ipairs(cases) do
            local sink_path = tmp_dir .. "/bad_206_" .. tc.name .. ".epub"
            local part_path = sink_path .. ".part"
            local pid = 5300 + idx
            local resume_tmp = part_path .. "." .. tostring(pid) .. ".resume"
            writeAllFile(part_path, prefix)

            local res = HttpWorker.requestSync({
                url = "http://192.168.1.100:8080/api/v1/books/b_206_" .. tc.name .. "/file",
                sink_path = sink_path,
                resume_from_bytes = #prefix,
                _posix = { getpid = function() return pid end },
                _http = {
                    request = function(req)
                        req.sink(tc.body)
                        req.sink(nil)
                        return 1, 206, tc.headers
                    end,
                },
            })

            assert.is_false(res.ok, tc.name .. " must fail closed")
            assert.are.equal(206, res.status, tc.name)
            assert.is_truthy(res.error and res.error:find(tc.err_substr, 1, true), tc.name .. ": " .. tostring(res.error))
            assert.is_false(fileExists(sink_path), tc.name .. " must not promote sink_path")
            assert.is_false(fileExists(resume_tmp), tc.name .. " must clean target_tmp")
            assert.is_true(fileExists(part_path), tc.name .. " must keep existing .part")
            assert.are.equal(prefix, readAllFile(part_path), tc.name .. " must not corrupt existing .part")
        end
    end)

    it("never overwrites a longer existing .part on shorter interrupted stream or non-200 header hints", function()
        local prefix = buildDistinct200KiBPayload()
        local sink_path = tmp_dir .. "/keep_longer_part.epub"
        local part_path = sink_path .. ".part"
        local pid_tmp = sink_path .. ".5401.tmp"
        writeAllFile(part_path, prefix)

        -- Interrupted resume_from == 0 delivering only 1 KiB (e.g. truncated error body) must NOT clobber 64 KiB .part.
        local res_short = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_longer/file",
            sink_path = sink_path,
            resume_from_bytes = 0,
            _posix = { getpid = function() return 5401 end },
            _http = {
                request = function(req)
                    req.sink(string.rep("E", 1024))
                    req.sink(nil, "closed")
                    return nil, "closed"
                end,
            },
        })

        assert.is_false(res_short.ok)
        assert.is_false(fileExists(sink_path))
        assert.is_false(fileExists(pid_tmp))
        assert.are.equal(prefix, readAllFile(part_path))

        -- Non-200 header hint (e.g. proxy redirect/auth/status header) must never promote to .part even when absent.
        local sink_hint = tmp_dir .. "/non200_hint.epub"
        local res_hint = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_hint/file",
            sink_path = sink_hint,
            resume_from_bytes = 0,
            _posix = { getpid = function() return 5402 end },
            _http = {
                request = function(req)
                    req.sink("<html>502 Bad Gateway</html>")
                    return nil, "closed", { [":status"] = "502" }
                end,
            },
        })

        assert.is_false(res_hint.ok)
        assert.is_false(fileExists(sink_hint))
        assert.is_false(fileExists(sink_hint .. ".5402.tmp"))
        assert.is_false(fileExists(sink_hint .. ".part"))
    end)

    it("cleans stale .part after a full HTTP 200 download with resume_from == 0", function()
        local sink_path = tmp_dir .. "/clean_stale_part.epub"
        local det_part = sink_path .. ".part"
        writeAllFile(det_part, "OLD_STALE_PREFIX")

        local body = "PK\003\004FRESH_FULL_EPUB_CONTENT"
        local res = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b_fresh/file",
            sink_path = sink_path,
            resume_from_bytes = 0,
            _posix = { getpid = function() return 5250 end },
            _http = {
                request = function(req)
                    req.sink(body)
                    req.sink(nil)
                    return 1, 200, { ["content-length"] = tostring(#body) }
                end,
            },
        })

        assert.is_true(res.ok)
        assert.are.equal(body, readAllFile(sink_path))
        assert.is_false(fileExists(det_part))
        assert.is_false(fileExists(sink_path .. ".5250.tmp"))
    end)

    it("removes worker temp files on Pool:cancel while preserving deterministic .part on resume cancel", function()
        local next_fd = 100
        local fork_pids = { 4321, 4322 }
        local fork_idx = 0
        local kills = {}

        local fake_posix = {
            pipe = function()
                local r, w = next_fd, next_fd + 1
                next_fd = next_fd + 2
                return r, w
            end,
            fork = function()
                fork_idx = fork_idx + 1
                return fork_pids[fork_idx]
            end,
            getpid = function() return 1000 end,
            setNonBlocking = function() end,
            close = function() return 0 end,
            kill = function(pid, sig)
                kills[#kills + 1] = { pid = pid, sig = sig }
                return 0
            end,
            waitpidNoHang = function(pid) return pid end,
            readNonBlocking = function() return "", false end,
        }

        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            max_download_workers = 2,
            _posix = fake_posix,
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            },
        })

        -- Case A: Fresh download cancelled (pid = 4321) -> cleans .4321.tmp, .4321.part, .part.resume, .part.merged.
        local sink_a = tmp_dir .. "/cancel_fresh.epub"
        writeAllFile(sink_a .. ".4321.tmp", "inflight-tmp")
        writeAllFile(sink_a .. ".4321.part", "legacy-pid-part")
        writeAllFile(sink_a .. ".part.resume", "legacy-resume")
        writeAllFile(sink_a .. ".part.merged", "stale-merged")

        local id_a = pool:enqueue({
            url = "http://192.168.1.100:8080/api/v1/books/c1/file",
            lane = HttpWorker.LANE_DOWNLOAD,
            sink_path = sink_a,
        })
        assert.is_true(pool:cancel(id_a))
        assert.is_false(fileExists(sink_a .. ".4321.tmp"))
        assert.is_false(fileExists(sink_a .. ".4321.part"))
        assert.is_false(fileExists(sink_a .. ".part.resume"))
        assert.is_false(fileExists(sink_a .. ".part.merged"))

        -- Case B: Resume download cancelled (pid = 4322, resume_from_bytes = 1024)
        -- -> cleans .part.4322.resume while keeping deterministic <sink_path>.part prefix intact!
        local sink_b = tmp_dir .. "/cancel_resume.epub"
        local valid_prefix = string.rep("R", 1024)
        writeAllFile(sink_b .. ".part", valid_prefix)
        writeAllFile(sink_b .. ".part.4322.resume", "inflight-resume-tail")

        local id_b = pool:enqueue({
            url = "http://192.168.1.100:8080/api/v1/books/c2/file",
            lane = HttpWorker.LANE_DOWNLOAD,
            sink_path = sink_b,
            resume_from_bytes = 1024,
        })
        assert.is_true(pool:cancel(id_b))
        assert.is_false(fileExists(sink_b .. ".part.4322.resume"))
        assert.is_true(fileExists(sink_b .. ".part"))
        assert.are.equal(valid_prefix, readAllFile(sink_b .. ".part"))

        -- Verify dual-kill SIGKILL occurred for both cancelled workers.
        assert.are.equal(4, #kills)
        assert.are.equal(-4321, kills[1].pid)
        assert.are.equal(4321, kills[2].pid)
        assert.are.equal(-4322, kills[3].pid)
        assert.are.equal(4322, kills[4].pid)
    end)

    it("re-cleans late-created worker .<pid>.tmp after delayed zombie reap in pollOnce and closeAll", function()
        local next_fd = 200
        local fork_pids = { 6101, 6102 }
        local fork_idx = 0
        local reap_ready = { [6101] = false, [6102] = false }
        local blocking_reaped = {}

        local fake_posix = {
            pipe = function()
                local r, w = next_fd, next_fd + 1
                next_fd = next_fd + 2
                return r, w
            end,
            fork = function()
                fork_idx = fork_idx + 1
                return fork_pids[fork_idx]
            end,
            getpid = function() return 1000 end,
            setNonBlocking = function() end,
            close = function() return 0 end,
            kill = function() return 0 end,
            waitpidNoHang = function(pid)
                return reap_ready[pid] and pid or 0
            end,
            waitpidBlocking = function(pid)
                blocking_reaped[#blocking_reaped + 1] = pid
                reap_ready[pid] = true
                return pid
            end,
            readNonBlocking = function() return "", false end,
        }

        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            max_download_workers = 2,
            _posix = fake_posix,
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            },
        })

        -- Path A: _reapZombies via pollOnce cleans late-created .6101.tmp while keeping deterministic .part.
        local sink_poll = tmp_dir .. "/zombie_poll.epub"
        local part_poll = sink_poll .. ".part"
        local late_tmp_poll = sink_poll .. ".6101.tmp"
        local late_resume_poll = part_poll .. ".6101.resume"
        writeAllFile(part_poll, "KEEP_ME_PREFIX")

        local id1 = pool:enqueue({
            url = "http://192.168.1.100:8080/api/v1/books/z1/file",
            lane = HttpWorker.LANE_DOWNLOAD,
            sink_path = sink_poll,
        })
        assert.is_true(pool:cancel(id1))
        assert.is_table(pool._zombie_pids[6101])
        -- Simulate multi-core race: child created temp files between kill() and exit.
        writeAllFile(late_tmp_poll, "late-orphan-tmp")
        writeAllFile(late_resume_poll, "late-orphan-resume")
        assert.is_true(fileExists(late_tmp_poll))
        assert.is_true(fileExists(late_resume_poll))

        reap_ready[6101] = true
        pool:pollOnce()
        assert.is_nil(pool._zombie_pids[6101])
        assert.is_false(fileExists(late_tmp_poll))
        assert.is_false(fileExists(late_resume_poll))
        assert.are.equal("KEEP_ME_PREFIX", readAllFile(part_poll))

        -- Path B: _reapZombiesFinal via closeAll (waitpidBlocking) cleans late-created .6102.tmp.
        local sink_close = tmp_dir .. "/zombie_close.epub"
        local late_tmp_close = sink_close .. ".6102.tmp"
        local id2 = pool:enqueue({
            url = "http://192.168.1.100:8080/api/v1/books/z2/file",
            lane = HttpWorker.LANE_DOWNLOAD,
            sink_path = sink_close,
        })
        assert.is_true(pool:cancel(id2))
        assert.is_table(pool._zombie_pids[6102])
        writeAllFile(late_tmp_close, "late-close-tmp")
        assert.is_true(fileExists(late_tmp_close))

        pool:closeAll()
        assert.are.same({ 6102 }, blocking_reaped)
        assert.is_nil(next(pool._zombie_pids))
        assert.is_false(fileExists(late_tmp_close))
    end)
end)

describe("Storage.pruneOrphanTempFiles and main.lua startup sweep", function()
    local tmp_dir
    local saved_preload = {}
    local saved_loaded = {}
    local mocked_names = {
        "main",
        "dispatcher",
        "document/documentregistry",
        "ui/widget/infomessage",
        "ui/network/manager",
        "ui/uimanager",
        "ui/widget/container/widgetcontainer",
        "gettext",
        "launcher",
        "usb_auth",
        "http_worker",
        "api_client",
        "ui/eink_shell",
        "reader/native_epub_bridge",
    }

    local function makeWidgetBase()
        local WidgetContainer = {}
        WidgetContainer.__index = WidgetContainer
        function WidgetContainer:extend(subclass)
            subclass = subclass or {}
            subclass.__index = subclass
            setmetatable(subclass, { __index = self })
            return subclass
        end
        function WidgetContainer:new(o)
            o = o or {}
            setmetatable(o, self)
            if type(o.init) == "function" then
                o:init()
            end
            return o
        end
        return WidgetContainer
    end

    local function installMainMocks()
        local WidgetContainer = makeWidgetBase()
        package.preload["gettext"] = function() return function(s) return s end end
        package.preload["ui/widget/container/widgetcontainer"] = function() return WidgetContainer end
        package.preload["dispatcher"] = function() return { registerAction = function() end } end
        package.preload["document/documentregistry"] = function() return { addProvider = function() end } end
        package.preload["ui/widget/infomessage"] = function() return { new = function(_s, o) return o end } end
        package.preload["ui/uimanager"] = function()
            return { nextTick = function() end, show = function() end }
        end
        package.preload["ui/network/manager"] = function()
            return { isConnected = function() return false end }
        end
        package.preload["launcher"] = function()
            return {
                buildShortcutProviderSpec = function(name)
                    return { provider = name, enabled_func = function() return false end }
                end,
                consumeReturnToBookshelf = function() return nil end,
                consumeDirectLaunch = function() return nil end,
            }
        end
        package.preload["usb_auth"] = function()
            return { scanAndImport = function() return { imported = false } end }
        end
        package.preload["http_worker"] = function()
            return { closeAll = function() end }
        end
        package.preload["api_client"] = function() return {} end
        package.preload["ui/eink_shell"] = nil
        package.preload["reader/native_epub_bridge"] = nil
        for i = 1, #mocked_names do
            package.loaded[mocked_names[i]] = nil
        end
        DiagLogger.resetDefault()
    end

    before_each(function()
        tmp_dir = makeTempDir("orphan_sweep")
        saved_preload = {}
        saved_loaded = {}
        for i = 1, #mocked_names do
            local name = mocked_names[i]
            saved_preload[name] = package.preload[name]
            saved_loaded[name] = package.loaded[name]
        end
    end)

    after_each(function()
        for i = 1, #mocked_names do
            local name = mocked_names[i]
            package.preload[name] = saved_preload[name]
            package.loaded[name] = saved_loaded[name]
        end
        DiagLogger.resetDefault()
        removeTree(tmp_dir)
    end)

    it("prunes orphan .tmp/.resume/.merged and stale .part while sparing fresh .part, keep_paths, .epub, and .sdr", function()
        local data_dir = tmp_dir .. "/data"
        local opts = { data_dir = data_dir, ffi_util = false }

        -- Non-existent epub_temp directory returns (0, 0) safely without throwing.
        local rm0, bytes0 = Storage.pruneOrphanTempFiles(opts)
        assert.are.equal(0, rm0)
        assert.are.equal(0, bytes0)

        local zones = assert(Storage.ensureZones(opts))
        local epub_dir = zones.epub_temp
        local now = 1700010000

        local f_tmp = epub_dir .. "/b1.epub.1111.tmp"
        local f_resume = epub_dir .. "/b1.epub.part.2222.resume"
        local f_merged = epub_dir .. "/b1.epub.part.merged"
        local f_stale_part = epub_dir .. "/stale.epub.part"
        local f_fresh_part = epub_dir .. "/fresh.epub.part"
        local f_kept_part = epub_dir .. "/kept.epub.part"
        local f_kept_tmp = epub_dir .. "/kept.epub.9999.tmp"
        local f_complete_epub = epub_dir .. "/complete.epub"
        local d_sdr = epub_dir .. "/complete.sdr"
        local f_sdr_meta = d_sdr .. "/metadata.epub.lua"

        writeAllFile(f_tmp, string.rep("1", 100))
        writeAllFile(f_resume, string.rep("2", 200))
        writeAllFile(f_merged, string.rep("3", 300))
        writeAllFile(f_stale_part, string.rep("4", 400))
        writeAllFile(f_fresh_part, string.rep("5", 500))
        writeAllFile(f_kept_part, string.rep("6", 600))
        writeAllFile(f_kept_tmp, string.rep("7", 700))
        writeAllFile(f_complete_epub, string.rep("E", 800))
        assert(lfs.mkdir(d_sdr))
        writeAllFile(f_sdr_meta, "return { percent_finished = 0.5 }\n")

        assert(lfs.touch(f_tmp, now - 10, now - 10))
        assert(lfs.touch(f_resume, now - 5, now - 5))
        assert(lfs.touch(f_merged, now - 1, now - 1))
        assert(lfs.touch(f_stale_part, now - 4000, now - 4000))
        assert(lfs.touch(f_fresh_part, now - 120, now - 120))
        assert(lfs.touch(f_kept_part, now - 9000, now - 9000))
        assert(lfs.touch(f_kept_tmp, now - 9000, now - 9000))

        local removed, freed = Storage.pruneOrphanTempFiles({
            data_dir = data_dir,
            now_fn = function() return now end,
            part_max_age_sec = 3600,
            tmp_max_age_sec = 0,
            keep_paths = {
                [f_kept_part] = true,
                [f_kept_tmp] = true,
            },
        })

        assert.are.equal(4, removed)
        assert.are.equal(1000, freed)
        assert.is_false(fileExists(f_tmp))
        assert.is_false(fileExists(f_resume))
        assert.is_false(fileExists(f_merged))
        assert.is_false(fileExists(f_stale_part))

        assert.is_true(fileExists(f_fresh_part))
        assert.is_true(fileExists(f_kept_part))
        assert.is_true(fileExists(f_kept_tmp))
        assert.is_true(fileExists(f_complete_epub))
        assert.is_true(fileExists(f_sdr_meta))

        -- Passing part_max_age_sec = 0 immediately prunes unprotected fresh .part while still obeying keep_paths.
        local removed2, freed2 = Storage.pruneOrphanTempFiles({
            data_dir = data_dir,
            now_fn = function() return now end,
            part_max_age_sec = 0,
            keep_paths = {
                [f_kept_part] = true,
                [f_kept_tmp] = true,
            },
        })
        assert.are.equal(1, removed2)
        assert.are.equal(500, freed2)
        assert.is_false(fileExists(f_fresh_part))
        assert.is_true(fileExists(f_kept_part))
        assert.is_true(fileExists(f_kept_tmp))
        assert.is_true(fileExists(f_complete_epub))
        assert.is_true(fileExists(f_sdr_meta))
    end)

    it("triggers orphan temp cleanup automatically during MangaAlpha:init() in FileManager", function()
        installMainMocks()
        local MangaAlpha = require("main")
        local data_dir = tmp_dir .. "/init_data"
        local settings_dir = tmp_dir .. "/init_settings"
        local now = 1700020000
        local storage_opts = {
            data_dir = data_dir,
            settings_dir = settings_dir,
            ffi_util = false,
            now_fn = function() return now end,
        }
        local zones = assert(Storage.ensureZones(storage_opts))
        local epub_dir = zones.epub_temp

        local orphan_tmp = epub_dir .. "/crash.epub.8888.tmp"
        local orphan_resume = epub_dir .. "/crash.epub.part.8888.resume"
        local stale_part = epub_dir .. "/old.epub.part"
        local fresh_part = epub_dir .. "/recent.epub.part"
        local complete_epub = epub_dir .. "/good.epub"
        local sdr_dir = epub_dir .. "/good.sdr"
        local sdr_meta = sdr_dir .. "/metadata.epub.lua"

        writeAllFile(orphan_tmp, "orphan-tmp")
        writeAllFile(orphan_resume, "orphan-resume")
        writeAllFile(stale_part, "stale-part")
        writeAllFile(fresh_part, "fresh-part")
        writeAllFile(complete_epub, "good-epub")
        assert(lfs.mkdir(sdr_dir))
        writeAllFile(sdr_meta, "return { page = 9 }\n")

        assert(lfs.touch(orphan_tmp, now - 5, now - 5))
        assert(lfs.touch(orphan_resume, now - 5, now - 5))
        assert(lfs.touch(stale_part, now - 7200, now - 7200))
        assert(lfs.touch(fresh_part, now - 60, now - 60))

        -- ReaderUI init (ui.document present) must NOT wipe in-flight .tmp files.
        MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = { document = { file = complete_epub } },
            storage = Storage,
            storage_opts = storage_opts,
        }
        assert.is_true(fileExists(orphan_tmp))

        -- FileManager init sweeps orphan .tmp/.resume and stale .part while keeping fresh .part, .epub, and .sdr.
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            storage = Storage,
            storage_opts = storage_opts,
        }
        assert.is_truthy(plugin)
        assert.is_false(fileExists(orphan_tmp))
        assert.is_false(fileExists(orphan_resume))
        assert.is_false(fileExists(stale_part))
        assert.is_true(fileExists(fresh_part))
        assert.is_true(fileExists(complete_epub))
        assert.is_true(fileExists(sdr_meta))
        -- Caller storage_opts table must not have been mutated with prune options.
        assert.is_nil(storage_opts.part_max_age_sec)
        assert.is_nil(storage_opts.tmp_max_age_sec)
    end)
end)

describe("Storage progress outbox same-second backward jump write_seq CAS", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("outbox_seq")
    end)

    after_each(function()
        removeTree(tmp_dir)
    end)

    it("prevents stale same-second high-page callback from deleting newer force-rewound lower page", function()
        local opts = { data_dir = tmp_dir .. "/data", ffi_util = false }
        local same_ts = 1700030000

        -- 1. First write: page 15 at T = same_ts -> write_seq = 1.
        local ok1, err1, saved1 = Storage.enqueueProgress({
            book_id = "book_jump",
            page = 15,
            completed = false,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok1)
        assert.is_nil(err1)
        assert.are.equal(15, saved1.page)
        assert.are.equal(1, saved1.write_seq)

        -- 2. Second write within the exact same second: explicit backward jump to page 5 with force = true -> write_seq = 2.
        local ok2, err2, saved2 = Storage.enqueueProgress({
            book_id = "book_jump",
            page = 5,
            completed = false,
            force = true,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok2)
        assert.is_nil(err2)
        assert.are.equal(5, saved2.page)
        assert.are.equal(2, saved2.write_seq)

        -- 3. Slow callback for old page-15 write arrives with expected_write_seq = 1 -> MUST return stale_skipped!
        local ok_stale, reason_stale = Storage.removeProgressOutbox("book_jump", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = same_ts,
            expected_page = 15,
            expected_completed = false,
            expected_write_seq = saved1.write_seq,
        })
        assert.is_true(ok_stale)
        assert.are.equal("stale_skipped", reason_stale)

        local outbox_after_stale = Storage.loadProgressOutbox(opts)
        assert.is_table(outbox_after_stale["book_jump"])
        assert.are.equal(5, outbox_after_stale["book_jump"].page)
        assert.are.equal(2, outbox_after_stale["book_jump"].write_seq)

        -- 4. Matching callback for newer page-5 write arrives with expected_write_seq = 2 -> removes cleanly.
        local ok_fresh, reason_fresh = Storage.removeProgressOutbox("book_jump", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = same_ts,
            expected_page = 5,
            expected_completed = false,
            expected_write_seq = saved2.write_seq,
        })
        assert.is_true(ok_fresh)
        assert.is_nil(reason_fresh)
        assert.is_nil(Storage.loadProgressOutbox(opts)["book_jump"])
    end)

    it("protects same-second backward jump during background ApiClient:flushProgressOutbox and handles 3-step ABA", function()
        local opts = { data_dir = tmp_dir .. "/data_bg", ffi_util = false }
        local same_ts = 1700030500

        -- Scenario 1: Background flushProgressOutbox flushes old page=15 (write_seq=1) while user rewinds to page=5 (write_seq=2).
        local ok_init, err_init, saved_p15 = Storage.enqueueProgress({
            book_id = "book_bg",
            page = 15,
            completed = false,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok_init)
        assert.is_nil(err_init)
        assert.are.equal(1, saved_p15.write_seq)

        local queued = {}
        local mock_pool = {
            enqueue = function(_self, req, on_done)
                queued[#queued + 1] = { req = req, on_done = on_done }
                return #queued
            end,
            cancelAll = function() end,
            closeAll = function() end,
        }

        local remove_records = {}
        local spy_storage = setmetatable({}, { __index = Storage })
        function spy_storage.removeProgressOutbox(book_id, rm_opts)
            local ok_rm, status_rm = Storage.removeProgressOutbox(book_id, rm_opts)
            remove_records[#remove_records + 1] = { book_id = book_id, opts = rm_opts, ok = ok_rm, status = status_rm }
            return ok_rm, status_rm
        end

        local client = ApiClient.new({
            server_url = "http://192.168.1.100:8080",
            api_key = "fk115_test_key",
            pool = mock_pool,
            storage = spy_storage,
            storage_opts = opts,
        })

        local flush_done_ok = nil
        client:flushProgressOutbox(spy_storage, opts, function(ok)
            flush_done_ok = ok
        end)

        -- Step 1a: Resolve GET /api/v1/books/book_bg with older cloud progress so PATCH proceeds.
        assert.are.equal(1, #queued)
        assert.are.equal("GET", queued[1].req.method)
        queued[1].on_done({
            ok = true,
            status = 200,
            headers = { ["content-type"] = "application/json" },
            body = '{"id":"book_bg","readProgress":{"page":10,"completed":false}}',
        })

        -- Step 1b: PATCH for page=15 is now in-flight; user rewinds to page=5 (force=true, same_ts -> write_seq=2).
        assert.are.equal(2, #queued)
        assert.are.equal("PATCH", queued[2].req.method)
        local ok_bw, _, saved_p5 = Storage.enqueueProgress({
            book_id = "book_bg",
            page = 5,
            completed = false,
            force = true,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok_bw)
        assert.are.equal(2, saved_p5.write_seq)

        -- Step 1c: Slow background PATCH for page=15 finishes ok=true -> MUST NOT evict page=5!
        queued[2].on_done({ ok = true, status = 204, headers = {}, body = "" })
        assert.is_true(flush_done_ok)
        assert.are.equal(1, #remove_records)
        assert.are.equal(1, remove_records[1].opts.expected_write_seq)
        assert.are.equal(15, remove_records[1].opts.expected_page)
        assert.are.equal("stale_skipped", remove_records[1].status)

        local after_bg = Storage.loadProgressOutbox(opts)
        assert.is_table(after_bg["book_bg"])
        assert.are.equal(5, after_bg["book_bg"].page)
        assert.are.equal(2, after_bg["book_bg"].write_seq)

        -- Scenario 2: Same-second 3-step ABA (p15 seq=1 slow -> p5 seq=2 removed -> p3 re-enqueued with seq=1).
        local ok_rm_p5, reason_rm_p5 = Storage.removeProgressOutbox("book_bg", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = same_ts,
            expected_page = 5,
            expected_completed = false,
            expected_write_seq = 2,
        })
        assert.is_true(ok_rm_p5)
        assert.is_nil(reason_rm_p5)
        assert.is_nil(Storage.loadProgressOutbox(opts)["book_bg"])

        -- Re-enqueue page=3 in the same second -> key was absent so write_seq resets to 1 (ABA!).
        local ok_p3, _, saved_p3 = Storage.enqueueProgress({
            book_id = "book_bg",
            page = 3,
            completed = false,
            force = true,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok_p3)
        assert.are.equal(1, saved_p3.write_seq)

        -- Late p15(exp_seq=1, exp_page=15) matches write_seq=1 AND client_ts, but exact cur_page ~= exp_page catches it!
        local ok_aba, reason_aba = Storage.removeProgressOutbox("book_bg", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = same_ts,
            expected_page = 15,
            expected_completed = false,
            expected_write_seq = 1,
        })
        assert.is_true(ok_aba)
        assert.are.equal("stale_skipped", reason_aba)
        assert.are.equal(3, Storage.loadProgressOutbox(opts)["book_bg"].page)

        -- Also verify bidirectional completed CAS guard: true -> false force re-read cannot be evicted by expected_completed=true.
        local ok_reread_done = Storage.enqueueProgress({
            book_id = "book_cmp",
            page = 20,
            completed = true,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok_reread_done)
        local ok_reread_reset = Storage.enqueueProgress({
            book_id = "book_cmp",
            page = 20,
            completed = false,
            force = true,
            client_ts = same_ts,
        }, opts)
        assert.is_true(ok_reread_reset)
        local ok_cmp_stale, reason_cmp_stale = Storage.removeProgressOutbox("book_cmp", {
            data_dir = opts.data_dir,
            ffi_util = false,
            expected_client_ts = same_ts,
            expected_page = 20,
            expected_completed = true,
        })
        assert.is_true(ok_cmp_stale)
        assert.are.equal("stale_skipped", reason_cmp_stale)
        assert.is_false(Storage.loadProgressOutbox(opts)["book_cmp"].completed)
    end)
end)
