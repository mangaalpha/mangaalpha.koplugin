-- Unit tests for http_worker.lua and api_client.lua (Wave K-1, Lane 2).

local HttpWorker = require("http_worker")
local ApiClient = require("api_client")

local function assertNoForbiddenHeaders(headers)
    assert.is_table(headers)
    for k in pairs(headers) do
        local low = string.lower(tostring(k))
        assert.is_not.equal("origin", low)
        assert.is_not.equal("referer", low)
        assert.is_not.equal("sec-fetch-site", low)
    end
end

local function makeTempFilePath(suffix)
    local base = os.tmpname()
    os.remove(base)
    return base .. (suffix or ".bin")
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

describe("HttpWorker core utilities & sync transport", function()
    after_each(function()
        HttpWorker.closeAll()
    end)

    it("strips Origin, Referer, and Sec-Fetch-Site case-insensitively without mutating input", function()
        local input = {
            ["Origin"] = "https://manga.example.com",
            ["REFERER"] = "https://manga.example.com/books",
            ["sec-fetch-site"] = "same-origin",
            ["oRiGiN"] = "https://evil.example.com",
            ["X-API-Key"] = "fk115_test_01",
            ["X-FK115-Device-Id"] = "dev-kobo-1",
            ["Accept"] = "application/json",
        }
        local cleaned = HttpWorker.stripForbiddenHeaders(input)
        assertNoForbiddenHeaders(cleaned)
        assert.are.equal("fk115_test_01", cleaned["X-API-Key"])
        assert.are.equal("dev-kobo-1", cleaned["X-FK115-Device-Id"])
        assert.are.equal("application/json", cleaned["Accept"])
        -- Input must remain untouched.
        assert.are.equal("https://manga.example.com", input["Origin"])
    end)

    it("uses NetworkMgr:runWhenConnected and never runWhenOnline", function()
        local called_connected = 0
        local called_online = 0
        local ran_cb = false
        local fake_net = {
            runWhenConnected = function(self, cb)
                called_connected = called_connected + 1
                cb()
            end,
            runWhenOnline = function(self, cb)
                called_online = called_online + 1
                cb()
            end,
        }
        HttpWorker.runWhenConnected(function()
            ran_cb = true
        end, { _network_mgr = fake_net })
        assert.is_true(ran_cb)
        assert.are.equal(1, called_connected)
        assert.are.equal(0, called_online)
    end)

    it("auto-populates Content-Length, strips forbidden headers, and resets socketutil timeout on success and error", function()
        local set_calls = {}
        local reset_calls = 0
        local fake_socketutil = {
            set_timeout = function(self, blk, tot)
                set_calls[#set_calls + 1] = { blk = blk, tot = tot }
            end,
            reset_timeout = function(self)
                reset_calls = reset_calls + 1
            end,
        }

        local captured_req = nil
        local fake_http = {
            request = function(req)
                captured_req = req
                local sent_parts = {}
                if req.source then
                    while true do
                        local chunk = req.source()
                        if not chunk then
                            break
                        end
                        sent_parts[#sent_parts + 1] = chunk
                    end
                end
                captured_req._sent_body = table.concat(sent_parts)
                req.sink("{\"ok\":true}")
                req.sink(nil)
                return 1, 200, { ["content-type"] = "application/json" }
            end,
        }

        local res = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/test",
            method = "patch",
            headers = {
                Origin = "http://192.168.1.100:8080",
                Referer = "http://192.168.1.100:8080/x",
                ["Sec-Fetch-Site"] = "same-origin",
                ["X-API-Key"] = "fk115_test_02",
            },
            body = "{\"page\":3}",
            block_timeout = 7,
            total_timeout = 21,
            _http = fake_http,
            _socketutil = fake_socketutil,
        })

        assert.is_true(res.ok)
        assert.are.equal(200, res.status)
        assert.are.equal("{\"ok\":true}", res.body)
        assert.are.equal("PATCH", captured_req.method)
        assert.are.equal("10", captured_req.headers["Content-Length"])
        assert.are.equal("{\"page\":3}", captured_req._sent_body)
        assertNoForbiddenHeaders(captured_req.headers)
        assert.are.equal(1, #set_calls)
        assert.are.equal(7, set_calls[1].blk)
        assert.are.equal(21, set_calls[1].tot)
        assert.are.equal(1, reset_calls)

        -- Error path: throwing inside http.request MUST still invoke socketutil:reset_timeout() outside pcall.
        local err_res = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/crash",
            _http = {
                request = function()
                    error("simulated socket explosion")
                end,
            },
            _socketutil = fake_socketutil,
        })
        assert.is_false(err_res.ok)
        assert.is_nil(err_res.status)
        assert.is_truthy(err_res.error:find("simulated socket explosion", 1, true))
        assert.are.equal(2, reset_calls)
    end)

    it("bypasses hostname verification with custom ssl.wrap + sni + dohandshake when insecure_tls=true", function()
        local trace = {}
        local wrapped_params = nil
        local sni_host_seen = nil
        local reset_calls = 0

        local fake_socketutil = {
            set_timeout = function() end,
            reset_timeout = function()
                reset_calls = reset_calls + 1
            end,
        }
        local fake_socket = {
            tcp = function()
                return {
                    settimeout = function(self, v, mode)
                        trace[#trace + 1] = "tcp.settimeout:" .. tostring(mode) .. ":" .. tostring(v)
                    end,
                    connect = function(self, host, port)
                        trace[#trace + 1] = "tcp.connect:" .. host .. ":" .. tostring(port)
                        return 1
                    end,
                    close = function()
                        trace[#trace + 1] = "tcp.close"
                    end,
                }
            end,
        }
        local fake_ssl = {
            wrap = function(sock, params)
                wrapped_params = params
                trace[#trace + 1] = "ssl.wrap"
                return {
                    settimeout = function() end,
                    sni = function(self, host)
                        sni_host_seen = host
                        trace[#trace + 1] = "ssl.sni:" .. host
                        return true
                    end,
                    dohandshake = function()
                        trace[#trace + 1] = "ssl.dohandshake"
                        return true
                    end,
                    close = function() end,
                }
            end,
        }
        local fake_http = {
            request = function(req)
                assert.is_function(req.create)
                local conn = req.create()
                conn:settimeout(5, "b")
                local ok_c = conn:connect("manga.example.com", 443)
                assert.are.equal(1, ok_c)
                req.sink("tls-ok")
                req.sink(nil)
                return 1, 200, {}
            end,
        }

        local res = HttpWorker.requestSync({
            url = "https://manga.example.com/api/v1/libraries",
            insecure_tls = true,
            _http = fake_http,
            _socket = fake_socket,
            _ssl = fake_ssl,
            _socketutil = fake_socketutil,
        })

        assert.is_true(res.ok)
        assert.are.equal("tls-ok", res.body)
        assert.are.equal("client", wrapped_params.mode)
        assert.are.equal("any", wrapped_params.protocol)
        assert.are.equal("none", wrapped_params.verify)
        assert.are.same({ "all", "no_sslv2", "no_sslv3", "no_tlsv1" }, wrapped_params.options)
        assert.are.equal("manga.example.com", sni_host_seen)
        assert.are.equal(1, reset_calls)
    end)

    it("streams disk downloads in 64 KiB fixed chunks with fsync, atomic rename, and progress callbacks", function()
        local sink_path = makeTempFilePath(".epub")
        local part_path = sink_path .. ".part"
        local payload = string.rep("A", 70000) .. string.rep("B", 70000) .. string.rep("C", 12345)
        local fsync_file_calls = 0
        local fsync_dir_calls = 0
        local progress_events = {}
        local fake_now = 0

        local fake_ffiutil = {
            fsyncOpenedFile = function(fh, sync_data)
                assert.is_truthy(fh)
                assert.is_true(sync_data)
                fsync_file_calls = fsync_file_calls + 1
                return true
            end,
            fsyncDirectory = function(dir)
                assert.is_string(dir)
                fsync_dir_calls = fsync_dir_calls + 1
                return true
            end,
        }
        local fake_http = {
            request = function(req)
                -- Feed mixed huge (>64KiB) and small (<64KiB) chunks to test strict 64 KiB buffering.
                req.sink(payload:sub(1, 100000))
                req.sink(payload:sub(100001, 120000))
                req.sink(payload:sub(120001))
                req.sink(nil)
                return 1, 200, { ["content-length"] = tostring(#payload) }
            end,
        }

        local res = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b1/file",
            sink_path = sink_path,
            on_progress = function(loaded, total)
                progress_events[#progress_events + 1] = { loaded = loaded, total = total }
            end,
            _http = fake_http,
            _ffiutil = fake_ffiutil,
            _clock = function()
                fake_now = fake_now + 0.2
                return fake_now
            end,
        })

        local content = readAllFile(sink_path)
        local leftover_part = readAllFile(part_path)
        os.remove(sink_path)
        os.remove(part_path)

        assert.is_true(res.ok)
        assert.are.equal(200, res.status)
        assert.are.equal(sink_path, res.sink_path)
        assert.are.equal(#payload, res.bytes_written)
        assert.is_nil(res.body)
        assert.are.equal(payload, content)
        assert.is_nil(leftover_part)
        assert.is_true(fsync_file_calls >= 1)
        assert.is_true(fsync_dir_calls >= 1)
        assert.is_true(#progress_events >= 2)
        assert.are.equal(HttpWorker.STREAM_SINK_CHUNK_BYTES, progress_events[1].loaded)
        assert.are.equal(#payload, progress_events[#progress_events].loaded)
        assert.are.equal(#payload, progress_events[#progress_events].total)
    end)

    it("supports Range resume: appends on HTTP 206 and overwrites cleanly on HTTP 200", function()
        -- Case 1: 206 Partial Content appends onto existing .part file.
        local sink_206 = makeTempFilePath("_206.epub")
        local part_206 = sink_206 .. ".part"
        local prefix = string.rep("X", 50000)
        local suffix = string.rep("Y", 80000)
        writeAllFile(part_206, prefix)

        local seen_range_206 = nil
        local res_206 = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b2/file",
            sink_path = sink_206,
            resume_from_bytes = #prefix,
            _http = {
                request = function(req)
                    seen_range_206 = req.headers["Range"]
                    req.sink(suffix)
                    req.sink(nil)
                    return 1, 206, {
                        ["content-range"] = string.format("bytes %d-%d/%d", #prefix, #prefix + #suffix - 1, #prefix + #suffix),
                    }
                end,
            },
        })
        local data_206 = readAllFile(sink_206)
        os.remove(sink_206)
        os.remove(part_206)

        assert.are.equal("bytes=50000-", seen_range_206)
        assert.is_true(res_206.ok)
        assert.are.equal(206, res_206.status)
        assert.are.equal(#prefix + #suffix, res_206.bytes_written)
        assert.are.equal(prefix .. suffix, data_206)

        -- Case 2: Server ignores Range and responds 200 OK -> stale .part MUST be overwritten from byte 0.
        local sink_200 = makeTempFilePath("_200.epub")
        local part_200 = sink_200 .. ".part"
        writeAllFile(part_200, "STALE_CORRUPT_PREFIX")
        local full_body = string.rep("Z", 75000)

        local res_200 = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/api/v1/books/b3/file",
            sink_path = sink_200,
            resume_from_bytes = 20,
            _http = {
                request = function(req)
                    req.sink(full_body)
                    req.sink(nil)
                    return 1, 200, { ["content-length"] = tostring(#full_body) }
                end,
            },
        })
        local data_200 = readAllFile(sink_200)
        os.remove(sink_200)
        os.remove(part_200)

        assert.is_true(res_200.ok)
        assert.are.equal(200, res_200.status)
        assert.are.equal(#full_body, res_200.bytes_written)
        assert.are.equal(full_body, data_200)
    end)

    it("encodes and decodes binary result frames without corruption", function()
        local sample = {
            ok = true,
            status = 200,
            headers = { ["content-type"] = "image/jpeg", ["x-seq"] = "42" },
            body = "\255\216\255\224\0\16JFIF\0\1\2\n\rEND\0",
            bytes_written = 18,
        }
        local frame = HttpWorker._codec.encodeResultFrame(sample)
        local len_str, payload = frame:match("^R:(%d+)\n(.*)$")
        assert.are.equal(tonumber(len_str), #payload)
        local decoded, err = HttpWorker._codec.decodeResultPayload(payload)
        assert.is_nil(err)
        assert.are.same(sample, decoded)
    end)
end)

describe("HttpWorker.Pool 3-tier priority lanes, subprocess safety, and Queue", function()
    after_each(function()
        HttpWorker.closeAll()
    end)

    it("enforces interactive > prefetch > download scheduling and caps download lane to <= 1", function()
        local started = {}
        local pending = {}
        local standby_prevent = 0
        local standby_allow = 0

        local pool = HttpWorker.Pool.new({
            is_high_ram = true, -- max_workers = 3, max_download_workers = 1
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function()
                    standby_prevent = standby_prevent + 1
                end,
                allowStandby = function()
                    standby_allow = standby_allow + 1
                end,
            },
            transport = function(req_opts, cbs)
                started[#started + 1] = req_opts.tag
                local entry = { tag = req_opts.tag, cbs = cbs, cancelled = false }
                pending[req_opts.tag] = entry
                return {
                    cancel = function()
                        entry.cancelled = true
                    end,
                }
            end,
        })

        -- Enqueue 2 downloads first: ONLY dl-1 may start because MAX_DOWNLOAD_WORKERS == 1!
        pool:enqueue({ url = "http://192.168.1.100:8080/dl1", lane = HttpWorker.LANE_DOWNLOAD, tag = "dl-1" })
        pool:enqueue({ url = "http://192.168.1.100:8080/dl2", lane = HttpWorker.LANE_DOWNLOAD, tag = "dl-2" })

        local st1 = pool:stats()
        assert.are.equal(1, st1.active)
        assert.are.equal(1, st1.active_by_lane.download)
        assert.are.equal(1, st1.queued_by_lane.download)
        assert.are.same({ "dl-1" }, started)

        -- Remaining 2 slots accept prefetch & interactive immediately.
        pool:enqueue({ url = "http://192.168.1.100:8080/p1", lane = HttpWorker.LANE_PREFETCH, tag = "pf-1" })
        pool:enqueue({ url = "http://192.168.1.100:8080/i1", lane = HttpWorker.LANE_INTERACTIVE, tag = "int-1" })
        assert.are.equal(3, pool:stats().active)

        -- Now all 3 slots are full. Queue download, prefetch, interactive in reverse priority order.
        pool:enqueue({ url = "http://192.168.1.100:8080/dl3", lane = HttpWorker.LANE_DOWNLOAD, tag = "dl-3" })
        pool:enqueue({ url = "http://192.168.1.100:8080/p2", lane = HttpWorker.LANE_PREFETCH, tag = "pf-2" })
        pool:enqueue({ url = "http://192.168.1.100:8080/i2", lane = HttpWorker.LANE_INTERACTIVE, tag = "int-2" })

        -- Finish int-1 -> int-2 MUST start before pf-2 and dl-2!
        pending["int-1"].cbs.on_done({ ok = true, status = 200, body = "" })
        assert.are.equal("int-2", started[#started])

        -- Finish pf-1 -> pf-2 MUST start before dl-2!
        pending["pf-1"].cbs.on_done({ ok = true, status = 200, body = "" })
        assert.are.equal("pf-2", started[#started])

        -- Finish int-2 while dl-1 is STILL running -> dl-2 STILL blocked because download cap == 1!
        pending["int-2"].cbs.on_done({ ok = true, status = 200, body = "" })
        assert.are.equal(1, pool:stats().active_by_lane.download)
        assert.are.equal("pf-2", started[#started])

        -- Finish dl-1 -> NOW dl-2 starts!
        pending["dl-1"].cbs.on_done({ ok = true, status = 200, body = "" })
        assert.are.equal("dl-2", started[#started])

        -- Cancel remaining download lane & finish pf-2 -> standby holds must pair 1-to-1 to 0.
        local cancelled_dl = pool:cancelLane(HttpWorker.LANE_DOWNLOAD)
        assert.are.equal(2, cancelled_dl) -- active dl-2 + queued dl-3
        assert.is_true(pending["dl-2"].cancelled)
        pending["pf-2"].cbs.on_done({ ok = true, status = 200, body = "" })

        assert.are.equal(0, pool:stats().active)
        assert.are.equal(0, pool:stats().standby_holds)
        assert.are.equal(standby_prevent, standby_allow)
    end)

    it("enforces FD isolation, PR_SET_PDEATHSIG, pipe protocol, 2ms RR poll budget, and dual-kill cancel", function()
        local next_fd = 10
        local next_pid = 4000
        local closed_fds = {}
        local kills = {}
        local waited = {}
        local pdeathsig_called = 0
        local pipe_streams = {}
        local fake_time = 0

        local fake_posix = {
            pipe = function()
                local r = next_fd
                local w = next_fd + 1
                next_fd = next_fd + 2
                pipe_streams[r] = {}
                return r, w
            end,
            fork = function()
                next_pid = next_pid + 1
                return next_pid
            end,
            getpid = function()
                return 1000
            end,
            getppid = function()
                return 1000
            end,
            setpgid = function()
                return 0
            end,
            setPdeathsigKill = function()
                pdeathsig_called = pdeathsig_called + 1
                return 0
            end,
            setNonBlocking = function() end,
            close = function(fd)
                closed_fds[#closed_fds + 1] = fd
                return 0
            end,
            kill = function(pid, sig)
                kills[#kills + 1] = { pid = pid, sig = sig }
                return 0
            end,
            waitpidNoHang = function(pid)
                waited[#waited + 1] = pid
                return pid
            end,
            writeAll = function()
                return true
            end,
            readNonBlocking = function(fd)
                local chunks = pipe_streams[fd]
                if chunks and #chunks > 0 then
                    fake_time = fake_time + 0.001
                    local next_chunk = table.remove(chunks, 1)
                    if next_chunk == "EOF" then
                        return nil, true
                    end
                    return next_chunk, false
                end
                return "", false
            end,
            exitImmediate = function() end,
        }

        local pool = HttpWorker.Pool.new({
            max_workers = 3,
            poll_budget_sec = HttpWorker.PIPE_POLL_BUDGET_SEC, -- 0.002s
            _posix = fake_posix,
            clock = function()
                return fake_time
            end,
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            },
        })

        local progress_seen = {}
        local results = {}
        local id1 = pool:enqueue({ url = "http://192.168.1.100:8080/1" }, function(r)
            results[1] = r
        end, function(loaded, total)
            progress_seen[#progress_seen + 1] = { loaded, total }
        end)
        local id2 = pool:enqueue({ url = "http://192.168.1.100:8080/2" }, function(r)
            results[2] = r
        end)
        local id3 = pool:enqueue({ url = "http://192.168.1.100:8080/3" }, function(r)
            results[3] = r
        end)
        assert.is_truthy(id1 and id2 and id3)

        -- Feed chunks on all 3 pipes: read_fds are 10, 12, 14.
        local frame1 = HttpWorker._codec.encodeResultFrame({ ok = true, status = 200, headers = {}, body = "one", bytes_written = 3 })
        local frame2 = HttpWorker._codec.encodeResultFrame({ ok = true, status = 200, headers = {}, body = "two", bytes_written = 3 })
        pipe_streams[10] = { "P:65536:131072\n", frame1 }
        pipe_streams[12] = { frame2 }
        pipe_streams[14] = { "P:1024:4096\n" }

        -- First pollOnce hits 0.002s budget after 2 reads (fd 10 progress + fd 12 result),
        -- leaving fd 14 next in round-robin order.
        local drained1 = pool:pollOnce()
        assert.are.equal(2, drained1)
        assert.are.same({ { 65536, 131072 } }, progress_seen)
        assert.are.equal("two", results[2].body)
        assert.is_nil(results[1])

        -- Cancel task 3 -> MUST dual-kill (-pid, 9) then (pid, 9) and waitpid!
        assert.is_true(pool:cancel(id3))
        assert.are.equal(2, #kills)
        assert.are.equal(-4003, kills[1].pid)
        assert.are.equal(9, kills[1].sig)
        assert.are.equal(4003, kills[2].pid)
        assert.are.equal(9, kills[2].sig)

        -- Second pollOnce finishes task 1.
        pool:pollOnce()
        assert.are.equal("one", results[1].body)
        assert.are.equal(0, pool:stats().active)

        -- Verify child-branch FD isolation & PR_SET_PDEATHSIG by simulating fork() == 0 with an active peer FD!
        local child_closed = {}
        local child_wrote = {}
        local child_exited = nil
        local peer_pool = HttpWorker.Pool.new({
            max_workers = 2,
            _posix = {
                pipe = function()
                    return 50, 51
                end,
                fork = function()
                    return 5001
                end,
                getpid = function()
                    return 1000
                end,
                close = function()
                    return 0
                end,
                kill = function()
                    return 0
                end,
                waitpidNoHang = function(p)
                    return p
                end,
            },
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            },
        })
        peer_pool:enqueue({ url = "http://192.168.1.100:8080/peer" })

        local child_pool = HttpWorker.Pool.new({
            max_workers = 2,
            _posix = {
                pipe = function()
                    return 60, 61
                end,
                fork = function()
                    return 0 -- Simulate forked child process path
                end,
                getpid = function()
                    return 1000
                end,
                getppid = function()
                    return 1000
                end,
                setpgid = function()
                    return 0
                end,
                setPdeathsigKill = function()
                    pdeathsig_called = pdeathsig_called + 1
                    return 0
                end,
                close = function(fd)
                    child_closed[fd] = true
                    return 0
                end,
                writeAll = function(fd, data)
                    child_wrote[#child_wrote + 1] = { fd = fd, data = data }
                    return true
                end,
                exitImmediate = function(code)
                    child_exited = code
                end,
            },
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            },
        })
        child_pool:enqueue({
            url = "http://192.168.1.100:8080/child",
            _http = {
                request = function(req)
                    req.sink("child-ok")
                    req.sink(nil)
                    return 1, 200, {}
                end,
            },
        })

        -- Child closed peer FD 50 and its own read FD 60, wrote result to FD 61, called PR_SET_PDEATHSIG, exited 0.
        assert.is_true(child_closed[50])
        assert.is_true(child_closed[60])
        assert.is_true(child_closed[61]) -- closed after writing result frame
        assert.are.equal(1, pdeathsig_called)
        assert.are.equal(0, child_exited)
        assert.is_true(#child_wrote >= 1)
        assert.are.equal(61, child_wrote[#child_wrote].fd)
        assert.is_truthy(child_wrote[#child_wrote].data:find("^R:%d+\n"))
        peer_pool:closeAll()
        child_pool:closeAll()
    end)

    it("serializes requests in HttpWorker.Queue and suppresses callbacks on obsolete sessions", function()
        local active = {}
        local order = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 3,
            transport = function(req_opts, cbs)
                order[#order + 1] = req_opts.tag
                local slot = { cbs = cbs, cancelled = false }
                active[req_opts.tag] = slot
                return {
                    cancel = function()
                        slot.cancelled = true
                    end,
                }
            end,
        })

        local queue = HttpWorker.Queue.new(pool)
        local s1 = queue:currentSession()
        local got = {}
        queue:enqueue({ url = "http://192.168.1.100:8080/a", tag = "a" }, function(r)
            got[#got + 1] = "a:" .. r.body
        end)
        queue:enqueue({ url = "http://192.168.1.100:8080/b", tag = "b" }, function(r)
            got[#got + 1] = "b:" .. r.body
        end)

        -- Strictly serial: only "a" started while "b" waits.
        assert.are.same({ "a" }, order)
        assert.are.equal(1, queue:stats().active)
        assert.are.equal(1, queue:stats().queued)

        -- Invalidate session before "a" completes -> s1.obsolete = true, "a" cancelled, "b" dropped.
        local s2 = queue:newSession()
        assert.is_true(s1.obsolete)
        assert.is_false(s2.obsolete)
        assert.is_true(active["a"].cancelled)
        -- Late stale callback from "a" must be ignored.
        active["a"].cbs.on_done({ ok = true, status = 200, body = "stale" })
        assert.are.same({}, got)

        queue:enqueue({ url = "http://192.168.1.100:8080/c", tag = "c" }, function(r)
            got[#got + 1] = "c:" .. r.body
        end)
        assert.are.same({ "a", "c" }, order)
        active["c"].cbs.on_done({ ok = true, status = 200, body = "fresh" })
        assert.are.same({ "c:fresh" }, got)
    end)

    it("executes real POSIX fork/pipe subprocess with PR_SET_PDEATHSIG and binary payload transfer", function()
        local ok_ffi, ffi = pcall(require, "ffi")
        if not ok_ffi or ffi.os ~= "Linux" then
            return
        end
        local pool = HttpWorker.Pool.new({ is_high_ram = false })
        assert.are.equal(HttpWorker.MAX_WORKERS_LOW_RAM, pool:stats().max_workers)

        local done_res = nil
        local binary_body = "\255\216\255\224\0\16JFIF\0\1\n\rBINARY"
        pool:enqueue({
            url = "http://192.168.1.100:8080/real-fork",
            _http = {
                request = function(req)
                    req.sink(binary_body)
                    req.sink(nil)
                    return 1, 200, { ["content-type"] = "image/jpeg" }
                end,
            },
        }, function(res)
            done_res = res
        end)

        local deadline = os.clock() + 3.0
        while not done_res and os.clock() < deadline do
            pool:pollOnce()
        end
        pool:closeAll()

        assert.is_table(done_res)
        assert.is_true(done_res.ok)
        assert.are.equal(200, done_res.status)
        assert.are.equal(binary_body, done_res.body)
        assert.are.equal(0, pool:stats().standby_holds)
    end)
end)

describe("ApiClient pure-Lua JSON fallback & full MangaAlpha REST contract", function()
    local function makeMockClient(handler, extra_opts)
        local recorded = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 3,
            transport = function(req_opts, cbs)
                recorded[#recorded + 1] = req_opts
                assertNoForbiddenHeaders(req_opts.headers)
                local res = handler(req_opts, #recorded)
                cbs.on_done(res)
            end,
        })
        local opts = {
            server_url = "https://manga.example.com/",
            api_key = "fk115_test_key1",
            device_id = "dev-kobo-libra",
            insecure_tls = true,
            pool = pool,
        }
        if type(extra_opts) == "table" then
            for k, v in pairs(extra_opts) do
                opts[k] = v
            end
        end
        return ApiClient.new(opts), recorded
    end

    after_each(function()
        HttpWorker.closeAll()
    end)

    it("round-trips complex JSON via built-in pure-Lua codec including UTF-16 surrogates", function()
        local obj = {
            title = "漫画 \"Vol.1\"\nLine2",
            empty_obj = {},
            nums = { 0, -42, 3.14, 1.5e3 },
            flags = { true, false },
            nested = { a = "b", c = 123 },
        }
        local encoded = ApiClient._builtinJson.encode(obj)
        local decoded, err = ApiClient._builtinJson.decode(encoded)
        assert.is_nil(err)
        assert.are.same(obj, decoded)

        local emoji, e_err = ApiClient._builtinJson.decode("{\"s\":\"\\uD83D\\uDE00\"}")
        assert.is_nil(e_err)
        assert.are.equal("\240\159\152\128", emoji.s)

        local bad, bad_err = ApiClient._builtinJson.decode("{\"a\": 01}")
        assert.is_nil(bad)
        assert.is_truthy(bad_err)
    end)

    it("caches server_capabilities on checkAuthStatus", function()
        local client, reqs = makeMockClient(function()
            return {
                ok = true,
                status = 200,
                headers = {},
                body = "{\"claimed\":true,\"authenticated\":true,\"username\":\"alice\",\"isAdmin\":true,"
                    .. "\"capabilities\":{\"page_ops\":[\"crop\",\"fit\"]}}",
            }
        end)

        local out_ok, out_data
        client:checkAuthStatus(function(ok, data)
            out_ok, out_data = ok, data
        end)

        assert.is_true(out_ok)
        assert.are.equal("https://manga.example.com/admin/api/auth/status", reqs[1].url)
        assert.are.equal("fk115_test_key1", reqs[1].headers["X-API-Key"])
        assert.are.equal("dev-kobo-libra", reqs[1].headers["X-FK115-Device-Id"])
        assert.is_true(out_data.claimed)
        assert.is_true(out_data.authenticated)
        assert.are.equal("alice", out_data.username)
        assert.is_true(out_data.isAdmin)
        assert.are.same({ page_ops = { "crop", "fit" } }, client.server_capabilities)
    end)

    it("mints personal API key via login -> api-keys -> immediate logout with zero CSRF headers", function()
        local client, reqs = makeMockClient(function(req)
            if req.url:find("/admin/api/auth/login", 1, true) then
                return {
                    ok = true,
                    status = 200,
                    headers = {
                        ["set-cookie"] = "fk115_sess=sess_abc; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/; HttpOnly",
                    },
                    body = "{\"username\":\"alice\",\"isAdmin\":true}",
                }
            elseif req.url:find("/admin/api/auth/api-keys", 1, true) then
                return {
                    ok = true,
                    status = 201,
                    headers = {},
                    body = "{\"key\":\"fk115_minted_01\",\"record\":{\"id\":\"k1\",\"name\":\"KOReader (Kobo Libra)\"}}",
                }
            elseif req.url:find("/admin/api/auth/logout", 1, true) then
                return {
                    ok = true,
                    status = 204,
                    headers = {},
                    body = "",
                }
            end
            return { ok = false, status = 404, body = "" }
        end, { api_key = nil })

        local out_ok, out_data
        client:loginWithPasswordAndMintKey("alice", "s3cr3t-pass", "Kobo Libra", function(ok, data)
            out_ok, out_data = ok, data
        end)

        assert.is_true(out_ok)
        assert.are.equal("fk115_minted_01", out_data.api_key)
        assert.are.equal("alice", out_data.username)
        assert.is_true(out_data.isAdmin)
        assert.are.equal("k1", out_data.record.id)

        assert.are.equal(3, #reqs)
        assert.are.equal("POST", reqs[1].method)
        assert.are.equal("https://manga.example.com/admin/api/auth/login", reqs[1].url)
        assert.is_nil(reqs[1].headers["X-API-Key"])
        local login_payload = ApiClient._builtinJson.decode(reqs[1].body)
        assert.are.equal("alice", login_payload.username)
        assert.are.equal("s3cr3t-pass", login_payload.password)
        assert.is_true(login_payload.remember)

        assert.are.equal("POST", reqs[2].method)
        assert.are.equal("https://manga.example.com/admin/api/auth/api-keys", reqs[2].url)
        assert.are.equal("fk115_sess=sess_abc", reqs[2].headers["Cookie"])
        local mint_payload = ApiClient._builtinJson.decode(reqs[2].body)
        assert.are.equal("KOReader (Kobo Libra)", mint_payload.name)

        assert.are.equal("POST", reqs[3].method)
        assert.are.equal("https://manga.example.com/admin/api/auth/logout", reqs[3].url)
        assert.are.equal("fk115_sess=sess_abc", reqs[3].headers["Cookie"])

        for i = 1, #reqs do
            assertNoForbiddenHeaders(reqs[i].headers)
        end
    end)

    it("covers all 5-Tab bookshelf, series detail, versions, and thumbnail endpoints", function()
        local client, reqs = makeMockClient(function()
            return { ok = true, status = 200, headers = {}, body = "{\"content\":[]}" }
        end)

        client:listLibraries(function() end)
        client:listBookshelfSeries({
            library_id = "lib1",
            merge_bangumi = true,
            sort = "recent",
            search = "one piece",
            page = 0,
            size = 24,
        }, function() end)
        client:listContinueReading({ page = 0, size = 10 }, function() end)
        client:listCollections({ page = 0 }, function() end)
        client:listCollectionSeries("col-1", { page = 1 }, function() end)
        client:listReadLists({ page = 0 }, function() end)
        client:listReadListBooks("rl-9", { page = 0 }, function() end)
        client:listHistory({ size = 20 }, function() end)
        client:getSeriesDetail("ser-7", function() end)
        client:getSeriesVersions("ser-7", function() end)
        client:listSeriesBooks("ser-7", { page = 0, size = 50 }, function() end)
        client:getBookPages("bk-1", function() end)
        client:getBookLoadStatus("bk-1", 4, function() end)
        client:unlockBookArchive("bk-1", "zip-pw", function() end)
        client:getBook("bk-1", function() end)

        assert.are.equal("https://manga.example.com/api/v1/libraries", reqs[1].url)
        assert.is_truthy(reqs[2].url:find("/admin/api/bookshelf/series?", 1, true))
        assert.is_truthy(reqs[2].url:find("library_id=lib1", 1, true))
        assert.is_truthy(reqs[2].url:find("merge_bangumi=true", 1, true))
        assert.is_truthy(reqs[2].url:find("search=one%20piece", 1, true))
        assert.is_truthy(reqs[3].url:find("/api/v1/books?", 1, true))
        assert.is_truthy(reqs[3].url:find("sort=readDate,desc", 1, true))
        assert.is_truthy(reqs[3].url:find("read_status=IN_PROGRESS", 1, true))
        assert.is_truthy(reqs[4].url:find("/api/v1/collections", 1, true))
        assert.is_truthy(reqs[5].url:find("/api/v1/collections/col-1/series", 1, true))
        assert.is_truthy(reqs[6].url:find("/api/v1/readlists", 1, true))
        assert.is_truthy(reqs[7].url:find("/api/v1/readlists/rl-9/books", 1, true))
        assert.is_truthy(reqs[8].url:find("read_status=IN_PROGRESS&read_status=READ", 1, true))
        assert.are.equal("https://manga.example.com/api/v1/series/ser-7", reqs[9].url)
        assert.are.equal("https://manga.example.com/admin/api/bookshelf/versions/ser-7", reqs[10].url)
        assert.is_truthy(reqs[11].url:find("/api/v1/series/ser-7/books?", 1, true))
        assert.are.equal("https://manga.example.com/api/v1/books/bk-1/pages", reqs[12].url)
        assert.are.equal("https://manga.example.com/api/v1/books/bk-1/load-status?page=4", reqs[13].url)
        assert.are.equal("POST", reqs[14].method)
        assert.are.equal("https://manga.example.com/admin/api/books/bk-1/unlock", reqs[14].url)
        assert.are.equal("https://manga.example.com/api/v1/books/bk-1", reqs[15].url)

        assert.are.equal(
            "https://manga.example.com/api/v1/series/ser-7/thumbnail?placeholder=0&defer=1",
            client:buildThumbnailUrl("series", "ser-7")
        )
        assert.are.equal(
            "https://manga.example.com/api/v1/books/bk-1/thumbnail?placeholder=0&defer=1",
            client:buildThumbnailUrl("book", "bk-1")
        )
    end)

    it("builds page requests via single Phase-2-ready router (default, bypass_low_bw, raw)", function()
        local client = makeMockClient(function()
            return { ok = true, status = 200, body = "{}" }
        end)

        local r_default = client:buildPageRequest("bk-9", { page = 3, lane = HttpWorker.LANE_PREFETCH })
        assert.are.equal(
            "https://manga.example.com/opds/v1.2/books/bk-9/pages/3?convert=jpeg&zero_based=false&updateProgress=false",
            r_default.url
        )
        assert.are.equal("GET", r_default.method)
        assert.are.equal(HttpWorker.LANE_PREFETCH, r_default.lane)
        assert.are.same({ cropped = false, filtered = false, fitted = false, dithered = false }, r_default.applied_ops)
        assertNoForbiddenHeaders(r_default.headers)
        assert.are.equal("fk115_test_key1", r_default.headers["X-API-Key"])

        local r_hi = client:buildPageRequest("bk-9", { page = 4 }, { bypass_low_bw = true })
        assert.are.equal(
            "https://manga.example.com/opds/v1.2/books/bk-9/pages/4"
                .. "?convert=jpeg&zero_based=false&updateProgress=false&low_bw=0",
            r_hi.url
        )

        local r_raw = client:buildPageRequest("bk-9", { page = 5, raw = true }, { bypass_low_bw = true })
        assert.are.equal("https://manga.example.com/api/v1/books/bk-9/pages/5/raw", r_raw.url)

        local bad, err = client:buildPageRequest("bk-9", { page = 0 })
        assert.is_nil(bad)
        assert.is_truthy(err)
    end)

    it("strictly sanitizes read-progress payloads and refuses invalid page=0 before network", function()
        local clean, err = ApiClient.sanitizeReadProgressPayload({
            page = 12,
            completed = false,
            xpointer = "/body/DocFragment[1]",
            percent = 0.55,
            client_ts = 1700000000,
        })
        assert.is_nil(err)
        assert.are.same({ page = 12, completed = false }, clean)

        assert.is_nil(ApiClient.sanitizeReadProgressPayload({ page = 0 }))
        assert.is_nil(ApiClient.sanitizeReadProgressPayload({ page = -2 }))
        assert.is_nil(ApiClient.sanitizeReadProgressPayload({ page = 1.5 }))
        assert.is_nil(ApiClient.sanitizeReadProgressPayload({ xpointer = "only-unknown" }))

        local client, reqs = makeMockClient(function()
            return { ok = true, status = 204, body = "" }
        end)

        local bad_ok, bad_err
        client:patchReadProgress("bk-1", { page = 0, xpointer = "abc" }, function(ok, msg)
            bad_ok, bad_err = ok, msg
        end)
        assert.is_false(bad_ok)
        assert.is_truthy(bad_err)
        assert.are.equal(0, #reqs)

        local ok_send
        client:patchReadProgress("bk-1", { page = 9, completed = false, percent = 0.4, xpointer = "/x" }, function(ok)
            ok_send = ok
        end)
        assert.is_true(ok_send)
        assert.are.equal(1, #reqs)
        assert.are.equal("PATCH", reqs[1].method)
        assert.are.equal("https://manga.example.com/api/v1/books/bk-1/read-progress", reqs[1].url)
        assert.are.same({ page = 9, completed = false }, ApiClient._builtinJson.decode(reqs[1].body))
    end)

    it("flushes progress outbox with cloud conflict check (discards completed or newer>=page, patches fresher local)", function()
        local outbox = {
            ["b_done"] = { book_id = "b_done", page = 10, completed = false, client_ts = 1766300000 },
            ["b_stale"] = { book_id = "b_stale", page = 15, completed = false, client_ts = 1766300000 },
            ["b_ahead"] = { book_id = "b_ahead", page = 30, completed = false, client_ts = 1766300000, xpointer = "strip" },
            ["b_retry"] = { book_id = "b_retry", page = 5, completed = false, client_ts = 1766305000 },
        }
        local removed = {}
        local fake_storage = {
            loadProgressOutbox = function()
                return outbox
            end,
            removeProgressOutboxEntry = function(bid)
                removed[bid] = true
                outbox[bid] = nil
            end,
        }

        local patched = {}
        local client = makeMockClient(function(req)
            if req.method == "GET" and req.url:find("/books/b_done", 1, true) then
                return {
                    ok = true,
                    status = 200,
                    body = "{\"id\":\"b_done\",\"readProgress\":"
                        .. "{\"page\":100,\"completed\":true,\"lastModified\":\"2025-12-20T00:00:00Z\"}}",
                }
            elseif req.method == "GET" and req.url:find("/books/b_stale", 1, true) then
                -- Cloud timestamp 2026-12-21T00:00:00Z > client_ts (1766300000) and page 20 >= 15 -> discard!
                return {
                    ok = true,
                    status = 200,
                    body = "{\"id\":\"b_stale\",\"readProgress\":"
                        .. "{\"page\":20,\"completed\":false,\"lastModified\":\"2026-12-21T00:00:00Z\"}}",
                }
            elseif req.method == "GET" and req.url:find("/books/b_ahead", 1, true) then
                -- Cloud timestamp newer, but cloud page 12 < local page 30 -> local wins and MUST PATCH!
                return {
                    ok = true,
                    status = 200,
                    body = "{\"id\":\"b_ahead\",\"readProgress\":"
                        .. "{\"page\":12,\"completed\":false,\"readDate\":\"2026-12-21T00:00:00Z\"}}",
                }
            elseif req.method == "GET" and req.url:find("/books/b_retry", 1, true) then
                return { ok = true, status = 200, body = "{\"id\":\"b_retry\"}" }
            elseif req.method == "PATCH" and req.url:find("/books/b_ahead/read-progress", 1, true) then
                patched["b_ahead"] = ApiClient._builtinJson.decode(req.body)
                return { ok = true, status = 204, body = "" }
            elseif req.method == "PATCH" and req.url:find("/books/b_retry/read-progress", 1, true) then
                return { ok = false, status = 503, body = "{\"error\":\"busy\"}" }
            end
            return { ok = false, status = 404, body = "" }
        end)

        local flush_ok, summary
        client:flushProgressOutbox(fake_storage, { data_dir = "/tmp" }, function(ok, res)
            flush_ok, summary = ok, res
        end)

        assert.is_false(flush_ok) -- b_retry failed with 503
        assert.are.equal(4, summary.total)
        assert.are.equal(2, summary.discarded) -- b_done + b_stale
        assert.are.equal(1, summary.flushed) -- b_ahead
        assert.are.equal(1, summary.failed) -- b_retry
        assert.is_true(removed["b_done"])
        assert.is_true(removed["b_stale"])
        assert.is_true(removed["b_ahead"])
        assert.is_nil(removed["b_retry"])
        assert.is_truthy(outbox["b_retry"])
        assert.are.same({ page = 30, completed = false }, patched["b_ahead"])
    end)

    it("preserves newer local outbox writes via CAS during flush and flushes completed-only EPUB without page", function()
        local lfs = require("lfs")
        local Storage = require("storage")
        local tmp_dir = makeTempFilePath("_outbox_cas")
        assert(lfs.mkdir(tmp_dir))
        local storage_opts = { data_dir = tmp_dir, settings_dir = tmp_dir .. "/settings", ffi_util = false }

        -- Seed outbox with completed-only EPUB (page = nil) + book that advances while PATCH is in-flight.
        assert.is_true(Storage.enqueueProgress({
            book_id = "epub_done_only",
            completed = true,
            client_ts = 1766300000,
        }, storage_opts))
        assert.is_true(Storage.enqueueProgress({
            book_id = "book_race",
            page = 10,
            completed = false,
            client_ts = 1766300000,
        }, storage_opts))

        local patched = {}
        local client = makeMockClient(function(req)
            if req.method == "GET" and req.url:find("/books/epub_done_only", 1, true) then
                return { ok = true, status = 200, body = "{\"id\":\"epub_done_only\"}" }
            elseif req.method == "PATCH" and req.url:find("/books/epub_done_only/read-progress", 1, true) then
                patched["epub_done_only"] = ApiClient._builtinJson.decode(req.body)
                return { ok = true, status = 204, body = "" }
            elseif req.method == "GET" and req.url:find("/books/book_race", 1, true) then
                return { ok = true, status = 200, body = "{\"id\":\"book_race\"}" }
            elseif req.method == "PATCH" and req.url:find("/books/book_race/read-progress", 1, true) then
                patched["book_race"] = ApiClient._builtinJson.decode(req.body)
                -- Simulate user turning to page 25 while page-10 PATCH is in-flight!
                assert.is_true(Storage.enqueueProgress({
                    book_id = "book_race",
                    page = 25,
                    completed = false,
                    client_ts = 1766300010,
                }, storage_opts))
                return { ok = true, status = 204, body = "" }
            end
            return { ok = false, status = 404, body = "" }
        end)

        local flush_ok, summary
        client:flushProgressOutbox(Storage, storage_opts, function(ok, res)
            flush_ok, summary = ok, res
        end)

        local remaining = Storage.loadProgressOutbox(storage_opts)

        -- Cleanup temp directory recursively before assertions.
        local function rmTree(p)
            local attr = lfs.symlinkattributes(p)
            if not attr then return end
            if attr.mode == "directory" then
                for entry in lfs.dir(p) do
                    if entry ~= "." and entry ~= ".." then
                        rmTree(p .. "/" .. entry)
                    end
                end
                lfs.rmdir(p)
            else
                os.remove(p)
            end
        end
        rmTree(tmp_dir)

        assert.is_true(flush_ok)
        assert.are.equal(2, summary.flushed)
        assert.are.equal(0, summary.discarded)
        assert.are.same({ completed = true }, patched["epub_done_only"])
        assert.are.same({ page = 10, completed = false }, patched["book_race"])
        assert.is_nil(remaining["epub_done_only"])
        assert.is_table(remaining["book_race"])
        assert.are.equal(25, remaining["book_race"].page)
        assert.are.equal(1766300010, remaining["book_race"].client_ts)
    end)

    it("still revokes temporary session on logout even when api-keys minting fails or logout returns 500", function()
        local client_fail, reqs_fail = makeMockClient(function(req)
            if req.url:find("/auth/login", 1, true) then
                return {
                    ok = true,
                    status = 200,
                    headers = { ["Set-Cookie"] = "fk115_sess=tmp99; Path=/" },
                    body = "{\"username\":\"bob\",\"isAdmin\":false}",
                }
            elseif req.url:find("/auth/api-keys", 1, true) then
                return { ok = false, status = 403, body = "{\"error\":\"forbidden\"}" }
            elseif req.url:find("/auth/logout", 1, true) then
                return { ok = true, status = 204, body = "" }
            end
            return { ok = false, status = 404, body = "" }
        end, { api_key = nil })

        local fail_ok, fail_err
        client_fail:loginWithPasswordAndMintKey("bob", "pw", nil, function(ok, err)
            fail_ok, fail_err = ok, err
        end)
        assert.is_false(fail_ok)
        assert.are.equal("forbidden", fail_err)
        assert.are.equal(3, #reqs_fail)
        assert.is_truthy(reqs_fail[3].url:find("/admin/api/auth/logout", 1, true))
        local mint_req_body = ApiClient._builtinJson.decode(reqs_fail[2].body)
        assert.are.equal("KOReader (e-ink)", mint_req_body.name)

        local client_lo500 = makeMockClient(function(req)
            if req.url:find("/auth/login", 1, true) then
                return {
                    ok = true,
                    status = 200,
                    headers = { ["set-cookie"] = "fk115_sess=tmp77; Path=/" },
                    body = "{\"username\":\"alice\",\"isAdmin\":false}",
                }
            elseif req.url:find("/auth/api-keys", 1, true) then
                return { ok = true, status = 201, body = "{\"key\":\"fk115_minted_02\"}" }
            elseif req.url:find("/auth/logout", 1, true) then
                return { ok = false, status = 500, body = "{\"error\":\"logout hiccup\"}" }
            end
            return { ok = false, status = 404, body = "" }
        end, { api_key = nil })

        local lo_ok, lo_data
        client_lo500:loginWithPasswordAndMintKey("alice", "pw", "Kindle", function(ok, data)
            lo_ok, lo_data = ok, data
        end)
        assert.is_true(lo_ok)
        assert.are.equal("fk115_minted_02", lo_data.api_key)
    end)

    it("silently degrades koreader.* cloud settings on legacy HTTP 400 and stops subsequent calls until reset", function()
        assert.are.equal("koreader.reader.global", ApiClient.KEY_GLOBAL)
        assert.are.equal("koreader.reader.series.ser-42", ApiClient.seriesKey("ser-42"))
        assert.are.equal("koreader.device.dev-1", ApiClient.deviceKey("dev-1"))

        local client, reqs = makeMockClient(function(req)
            if req.method == "GET" then
                return { ok = true, status = 200, body = "{}" }
            elseif req.method == "PATCH" then
                return {
                    ok = false,
                    status = 400,
                    body = "{\"code\":\"INVALID_CLIENT_SETTING\",\"message\":\"key not allowed\"}",
                }
            end
            return { ok = true, status = 204, body = "" }
        end)

        client:fetchClientSettings(function(ok)
            assert.is_true(ok)
        end)
        assert.are.equal("https://manga.example.com/api/v1/client-settings/user/list", reqs[1].url)

        local ok1, data1
        client:patchClientSettings({ [ApiClient.KEY_GLOBAL] = { value = "{\"rtl\":true}" } }, function(ok, data)
            ok1, data1 = ok, data
        end)
        assert.is_true(ok1)
        assert.is_true(data1.degraded)
        assert.are.equal(400, data1.status)
        assert.is_false(client.cloud_settings_supported)
        assert.are.equal(2, #reqs)

        -- Subsequent PATCH and DELETE must short-circuit without touching the server!
        local ok2, data2
        client:patchClientSettings({ [ApiClient.seriesKey("s1")] = { value = "{}" } }, function(ok, data)
            ok2, data2 = ok, data
        end)
        assert.is_true(ok2)
        assert.is_true(data2.skipped)
        assert.is_true(data2.degraded)

        local ok3, data3
        client:deleteClientSettings({ ApiClient.KEY_GLOBAL }, function(ok, data)
            ok3, data3 = ok, data
        end)
        assert.is_true(ok3)
        assert.is_true(data3.skipped)
        assert.are.equal(2, #reqs)

        -- Switching server or calling resetCloudSyncSupport() re-enables cloud sync.
        client:resetCloudSyncSupport()
        assert.is_true(client.cloud_settings_supported)
        client:deleteClientSettings({ ApiClient.KEY_GLOBAL }, function(ok)
            assert.is_true(ok)
        end)
        assert.are.equal(3, #reqs)
        assert.are.equal("DELETE", reqs[3].method)
        assert.are.equal("[\"koreader.reader.global\"]", reqs[3].body)
    end)

    it("uploads book cover multipart, streams EPUB on download lane, and posts strict 3-field eink probe", function()
        local client, reqs = makeMockClient(function(req)
            if req.sink_path then
                return {
                    ok = true,
                    status = 200,
                    headers = { ["content-length"] = "4096" },
                    sink_path = req.sink_path,
                    bytes_written = 4096,
                }
            end
            return { ok = true, status = 200, headers = {}, body = "{\"ok\":true}" }
        end)

        local cover_ok
        client:uploadBookCover("bk-7", "\255\216COVERDATA\255\217", "page1.jpg", "image/jpeg", function(ok)
            cover_ok = ok
        end)
        assert.is_true(cover_ok)
        assert.are.equal("POST", reqs[1].method)
        assert.are.equal("https://manga.example.com/api/v1/books/bk-7/cover", reqs[1].url)
        assert.is_truthy(reqs[1].headers["Content-Type"]:find("^multipart/form%-data; boundary="))
        assert.is_truthy(reqs[1].body:find("name=\"file\"; filename=\"page1.jpg\"", 1, true))
        assert.is_truthy(reqs[1].body:find("\255\216COVERDATA\255\217", 1, true))

        local dl_ok, dl_res
        client:downloadEpub("bk-epub", "/tmp/test.epub", { resume_from_bytes = 512 }, function(ok, res)
            dl_ok, dl_res = ok, res
        end)
        assert.is_true(dl_ok)
        assert.are.equal(4096, dl_res.bytes_written)
        assert.are.equal("https://manga.example.com/api/v1/books/bk-epub/file", reqs[2].url)
        assert.are.equal(HttpWorker.LANE_DOWNLOAD, reqs[2].lane)
        assert.are.equal("/tmp/test.epub", reqs[2].sink_path)
        assert.are.equal(512, reqs[2].resume_from_bytes)

        local probe_ok
        client:postEinkProbe("dev-kobo-libra", "manual-upload", "log line 1\nlog line 2", function(ok)
            probe_ok = ok
        end)
        assert.is_true(probe_ok)
        assert.are.equal("POST", reqs[3].method)
        assert.are.equal("https://manga.example.com/api/v1/eink/probe", reqs[3].url)
        local probe_body = ApiClient._builtinJson.decode(reqs[3].body)
        local key_count = 0
        for _k in pairs(probe_body) do
            key_count = key_count + 1
        end
        assert.are.equal(3, key_count)
        assert.are.equal("dev-kobo-libra", probe_body.deviceId)
        assert.are.equal("manual-upload", probe_body.label)
        assert.are.equal("log line 1\nlog line 2", probe_body.report)
    end)
end)

describe("HttpWorker foreground Wi-Fi keepalive controller (AT-12)", function()
    after_each(function()
        HttpWorker.closeAll()
    end)

    it("detects loopback URLs accurately and tracks Pool:enqueue activity timestamps", function()
        assert.is_true(HttpWorker.isLoopbackUrl("http://127.0.0.1:8080/api"))
        assert.is_true(HttpWorker.isLoopbackUrl("https://127.0.0.1"))
        assert.is_true(HttpWorker.isLoopbackUrl("http://localhost:3000/v1"))
        assert.is_true(HttpWorker.isLoopbackUrl("https://LOCALHOST/health"))
        assert.is_true(HttpWorker.isLoopbackUrl("http://[::1]:8080/api"))
        assert.is_true(HttpWorker.isLoopbackUrl("http://[::1]"))
        assert.is_true(HttpWorker.isLoopbackUrl("http://::1/health"))
        assert.is_true(HttpWorker.isLoopbackUrl("https://user:pass@localhost:8443/sub"))

        assert.is_false(HttpWorker.isLoopbackUrl("http://192.168.1.100:8080"))
        assert.is_false(HttpWorker.isLoopbackUrl("https://manga.example.com"))
        assert.is_false(HttpWorker.isLoopbackUrl("http://localhost.example.com"))
        assert.is_false(HttpWorker.isLoopbackUrl(""))
        assert.is_false(HttpWorker.isLoopbackUrl(nil))

        local fake_clock = 500
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            clock = function()
                return fake_clock
            end,
            transport = function(_req_opts, cbs)
                cbs.on_done({ ok = true, status = 200, body = "" })
            end,
        })
        assert.is_nil(HttpWorker.getLastActivityTs())
        pool:enqueue({ url = "http://192.168.1.100:8080/api/v1/libraries" })
        assert.are.equal(500, HttpWorker.getLastActivityTs())

        fake_clock = 625
        pool:closeAll()
        -- Closed pool must not update activity timestamp on rejected enqueue.
        assert.are.equal(500, HttpWorker.getLastActivityTs())
        pool:enqueue({ url = "http://192.168.1.100:8080/api/v1/libraries" })
        assert.are.equal(500, HttpWorker.getLastActivityTs())
    end)

    it("schedules 90s /health keepalive, skips active/loopback/offline/disabled, and unschedules on suspend/stop", function()
        local fake_now = 1000
        local server_url = "https://manga.example.com:8443/subpath/ignored"
        local enabled = true
        local connected = true
        local insecure_tls = true
        local custom_cafile = "/etc/ssl/custom-ca.pem"

        local scheduled = {}
        local unscheduled_count = 0
        local debounce_called = false
        local fake_ui = {
            scheduleIn = function(_self, delay, cb)
                scheduled[#scheduled + 1] = { delay = delay, cb = cb }
            end,
            unschedule = function(_self, cb)
                unscheduled_count = unscheduled_count + 1
                for i = #scheduled, 1, -1 do
                    if scheduled[i].cb == cb then
                        table.remove(scheduled, i)
                    end
                end
            end,
            debounce = function()
                debounce_called = true
            end,
        }
        local fake_net = {
            isConnected = function()
                return connected
            end,
        }

        local enqueued = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            clock = function()
                return fake_now
            end,
            transport = function(req_opts, cbs)
                enqueued[#enqueued + 1] = req_opts
                cbs.on_done({ ok = true, status = 200, body = "ok" })
            end,
        })

        local ctrl = HttpWorker.createWifiKeepaliveController({
            pool = pool,
            server_url_fn = function()
                return server_url
            end,
            enabled_fn = function()
                return enabled
            end,
            ui_manager = fake_ui,
            network_mgr = fake_net,
            clock_fn = function()
                return fake_now
            end,
            insecure_tls_fn = function()
                return insecure_tls
            end,
            custom_cafile_fn = function()
                return custom_cafile
            end,
        })

        assert.is_false(ctrl:isRunning())
        ctrl:start()
        assert.is_true(ctrl:isRunning())
        assert.is_false(debounce_called)
        assert.are.equal(1, #scheduled)
        assert.are.equal(90, scheduled[1].delay)

        -- Recent activity (74s ago < 75s threshold) MUST skip keepalive ping and re-arm next 90s timer.
        HttpWorker.noteActivity(1000)
        fake_now = 1074
        local cb1 = scheduled[1].cb
        scheduled = {}
        cb1()
        assert.are.equal(0, #enqueued)
        assert.are.equal(1, #scheduled)
        assert.are.equal(90, scheduled[1].delay)

        -- Idle >= 75s MUST send anonymous GET <origin>/health on LANE_PREFETCH with 3s/5s timeouts and zero auth headers.
        fake_now = 1075
        local cb2 = scheduled[1].cb
        scheduled = {}
        cb2()
        assert.are.equal(1, #enqueued)
        assert.are.equal("https://manga.example.com:8443/health", enqueued[1].url)
        assert.are.equal("GET", enqueued[1].method)
        assert.are.equal(HttpWorker.LANE_PREFETCH, enqueued[1].lane)
        assert.are.equal(3, enqueued[1].block_timeout)
        assert.are.equal(5, enqueued[1].total_timeout)
        assert.is_true(enqueued[1].insecure_tls)
        assert.are.equal("/etc/ssl/custom-ca.pem", enqueued[1].custom_cafile)
        assertNoForbiddenHeaders(enqueued[1].headers)
        assert.is_nil(enqueued[1].headers["X-API-Key"])
        assert.is_nil(enqueued[1].headers["Cookie"])
        assert.is_nil(enqueued[1].headers["Authorization"])
        assert.are.equal(1075, HttpWorker.getLastActivityTs())
        assert.are.equal(1, #scheduled)
        assert.are.equal(90, scheduled[1].delay)

        -- Skip when loopback URL, disabled, or offline.
        fake_now = 1200
        server_url = "http://127.0.0.1:8080"
        local sent_lb, reason_lb = ctrl:tickNow()
        assert.is_false(sent_lb)
        assert.are.equal("loopback", reason_lb)

        server_url = "https://manga.example.com:8443"
        enabled = false
        local sent_dis, reason_dis = ctrl:tickNow()
        assert.is_false(sent_dis)
        assert.are.equal("disabled", reason_dis)

        enabled = true
        connected = false
        local sent_off, reason_off = ctrl:tickNow()
        assert.is_false(sent_off)
        assert.are.equal("offline", reason_off)
        assert.are.equal(1, #enqueued)

        -- onSuspend MUST immediately unschedule timer and suppress ticks (0 wakeups while asleep).
        connected = true
        ctrl:onSuspend()
        assert.is_false(ctrl:isRunning())
        assert.are.equal(0, #scheduled)
        assert.is_true(unscheduled_count >= 1)
        local sent_sus, reason_sus = ctrl:tickNow()
        assert.is_false(sent_sus)
        assert.are.equal("suspended", reason_sus)

        -- onResume re-arms the 90s timer and allows pinging again.
        ctrl:onResume()
        assert.is_true(ctrl:isRunning())
        assert.are.equal(1, #scheduled)
        assert.are.equal(90, scheduled[1].delay)
        local sent_res = ctrl:tickNow()
        assert.is_true(sent_res)
        assert.are.equal(2, #enqueued)

        -- stop() immediately unschedules timer and stays stopped across onResume().
        ctrl:stop()
        assert.is_false(ctrl:isRunning())
        assert.are.equal(0, #scheduled)
        ctrl:onResume()
        assert.is_false(ctrl:isRunning())
        assert.are.equal(0, #scheduled)
        assert.is_false(debounce_called)
    end)

    it("resolves keepalive params from opts.api_client dynamically and honors opts.enabled + setEnabled()", function()
        local fake_now = 2000
        local scheduled = {}
        local unscheduled_count = 0
        local fake_ui = {
            scheduleIn = function(_self, delay, cb)
                scheduled[#scheduled + 1] = { delay = delay, cb = cb }
            end,
            unschedule = function(_self, cb)
                unscheduled_count = unscheduled_count + 1
                for i = #scheduled, 1, -1 do
                    if scheduled[i].cb == cb then
                        table.remove(scheduled, i)
                    end
                end
            end,
        }
        local fake_net = { isConnected = function() return true end }
        local enqueued = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            clock = function() return fake_now end,
            transport = function(req_opts, cbs)
                enqueued[#enqueued + 1] = req_opts
                cbs.on_done({ ok = true, status = 200, body = "ok" })
            end,
        })
        local api_client = {
            server_url = "https://nas-one.example.com:8443/base",
            pool = pool,
            insecure_tls = true,
            custom_cafile = "/etc/ssl/ca-one.pem",
        }

        -- Created with enabled = false: start() does NOT schedule and tickNow() returns disabled.
        local ctrl = HttpWorker.createWifiKeepaliveController({
            api_client = api_client,
            enabled = false,
            ui_manager = fake_ui,
            network_mgr = fake_net,
            clock_fn = function() return fake_now end,
        })
        ctrl:start()
        assert.is_false(ctrl:isRunning())
        assert.are.equal(0, #scheduled)
        local ok_dis, reason_dis = ctrl:tickNow()
        assert.is_false(ok_dis)
        assert.are.equal("disabled", reason_dis)

        -- setEnabled(true) immediately schedules timer and resolves url/pool/tls from api_client.
        assert.is_true(ctrl:setEnabled(true))
        assert.is_true(ctrl:isRunning())
        assert.are.equal(1, #scheduled)
        assert.is_true((ctrl:tickNow()))
        assert.are.equal(1, #enqueued)
        assert.are.equal("https://nas-one.example.com:8443/health", enqueued[1].url)
        assert.is_true(enqueued[1].insecure_tls)
        assert.are.equal("/etc/ssl/ca-one.pem", enqueued[1].custom_cafile)

        -- Switching server on api_client is picked up dynamically on next idle tick.
        fake_now = 2100
        api_client.server_url = "https://nas-two.example.com:9443"
        api_client.insecure_tls = false
        api_client.custom_cafile = nil
        assert.is_true((ctrl:tickNow()))
        assert.are.equal(2, #enqueued)
        assert.are.equal("https://nas-two.example.com:9443/health", enqueued[2].url)
        assert.is_false(enqueued[2].insecure_tls)
        assert.is_nil(enqueued[2].custom_cafile)

        -- setEnabled(false) immediately cancels timer and blocks ticks.
        assert.is_false(ctrl:setEnabled(false))
        assert.is_false(ctrl:isRunning())
        assert.are.equal(0, #scheduled)
        assert.is_true(unscheduled_count >= 1)
        fake_now = 2200
        local ok_off, reason_off = ctrl:tickNow()
        assert.is_false(ok_off)
        assert.are.equal("disabled", reason_off)
    end)

    it("isolates resume_from=0 streaming temp files per PID and reaps residual zombies on Pool:closeAll()", function()
        -- 1. PID-isolated .<pid>.part temp file when resume_from == 0
        local sink_path = makeTempFilePath("_pid_iso.img")
        local observed_part_exists = false
        local expected_pid_part = sink_path .. ".4242.part"
        local res = HttpWorker.requestSync({
            url = "http://192.168.1.100:8080/cover",
            sink_path = sink_path,
            _posix = { getpid = function() return 4242 end },
            _http = {
                request = function(req)
                    req.sink("IMAGE_BYTES")
                    req.sink(nil)
                    local fh = io.open(expected_pid_part, "rb")
                    if fh then
                        observed_part_exists = true
                        fh:close()
                    end
                    return 1, 200, { ["content-length"] = "11" }
                end,
            },
        })
        local final_content = readAllFile(sink_path)
        local leftover_pid_part = readAllFile(expected_pid_part)
        os.remove(sink_path)
        os.remove(expected_pid_part)
        assert.is_true(res.ok)
        assert.is_true(observed_part_exists)
        assert.are.equal("IMAGE_BYTES", final_content)
        assert.is_nil(leftover_pid_part)

        -- 2. Pool:closeAll() reaps residual _zombie_pids via waitpidBlocking
        local blocking_reaped = {}
        local next_fd = 30
        local pool = HttpWorker.Pool.new({
            max_workers = 1,
            _posix = {
                pipe = function()
                    local r, w = next_fd, next_fd + 1
                    next_fd = next_fd + 2
                    return r, w
                end,
                fork = function() return 7777 end,
                getpid = function() return 1000 end,
                setNonBlocking = function() end,
                close = function() return 0 end,
                kill = function() return 0 end,
                waitpidNoHang = function() return 0 end,
                waitpidBlocking = function(pid)
                    blocking_reaped[#blocking_reaped + 1] = pid
                    return pid
                end,
            },
            scheduler = {
                scheduleIn = function() end,
                unschedule = function() end,
                preventStandby = function() end,
                allowStandby = function() end,
            },
        })
        pool:enqueue({ url = "http://192.168.1.100:8080/slow" })
        pool:closeAll()
        assert.are.same({ 7777 }, blocking_reaped)
        assert.is_nil(next(pool._zombie_pids))
    end)
end)
