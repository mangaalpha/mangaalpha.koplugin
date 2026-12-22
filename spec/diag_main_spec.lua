-- Unit tests for diag_logger.lua and main.lua (Wave K-1 Track 3).

local DiagLogger = require("diag_logger")

local function writeTempFile(content)
    local path = os.tmpname()
    local fh = assert(io.open(path, "wb"))
    fh:write(content)
    fh:close()
    return path
end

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

describe("DiagLogger", function()
    describe("AT-07 constants, ring buffer, and singleton", function()
        it("exposes locked AT-07 constants and default singleton", function()
            assert.are.equal(49152, DiagLogger.DIAG_MAX_REPORT_BYTES)
            assert.are.equal(63488, DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES)
            assert.are.equal(16384, DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES)
            assert.are.equal(60, DiagLogger.DIAG_AUTO_REPORT_COOLDOWN_SEC)

            DiagLogger.resetDefault()
            local d1 = DiagLogger.default()
            local d2 = DiagLogger.default()
            assert.are.equal(d1, d2)
            DiagLogger.resetDefault()
        end)

        it("overwrites oldest entries in O(1) ring order and clears cleanly", function()
            local now = 1700000000
            local diag = DiagLogger.new({
                capacity = 5,
                now_fn = function()
                    now = now + 1
                    return now
                end,
            })

            for i = 1, 12 do
                diag:record("info", "ring", "msg-" .. tostring(i))
            end

            local entries = diag:getEntries()
            assert.are.equal(5, #entries)
            assert.are.equal("msg-8", entries[1].message)
            assert.are.equal("msg-12", entries[5].message)
            assert.are.equal("INFO", entries[1].level)

            -- Mutating returned array must not corrupt internal ring.
            entries[1].message = "mutated"
            assert.are.equal("msg-8", diag:getEntries()[1].message)

            diag:clear()
            assert.are.equal(0, #diag:getEntries())
            diag:record("warn", "ring", "after-clear")
            local after = diag:getEntries()
            assert.are.equal(1, #after)
            assert.are.equal("WARN", after[1].level)
            assert.are.equal("after-clear", after[1].message)
        end)

        it("defaults ring buffer capacity to 300 and safely serializes cyclic extra tables", function()
            local diag = DiagLogger.new({ now_fn = function() return 1700000000 end })
            for i = 1, 350 do
                diag:record("DEBUG", "perf", "e-" .. tostring(i))
            end
            local entries = diag:getEntries()
            assert.are.equal(300, #entries)
            assert.are.equal("e-51", entries[1].message)
            assert.are.equal("e-350", entries[300].message)

            local cyclic = { status = 502, token = "raw-secret-val" }
            cyclic.self_ref = cyclic
            local rec = diag:record("ERROR", "net", "failed", cyclic)
            assert.is_string(rec.extra)
            assert.is_truthy(rec.extra:find("status=502", 1, true))
            assert.is_truthy(rec.extra:find("token=[REDACTED]", 1, true))
            assert.is_nil(rec.extra:find("raw-secret-val", 1, true))
            assert.is_truthy(rec.extra:find("<cycle>", 1, true))
        end)
    end)

    describe("mandatory case-insensitive redaction (INVARIANT §1.5)", function()
        it("redacts headers case-insensitively including X-API-Key, Authorization, Cookie, Set-Cookie", function()
            local diag = DiagLogger.new()
            local raw = table.concat({
                "X-API-Key: super-key-1",
                "x-api-key: super-key-2",
                "X-Api-KEY:   super-key-3",
                "Authorization: Bearer jwt.payload.sig",
                "authorization: Basic dXNlcjpwYXNz",
                "Cookie: session=abc123; theme=eink",
                "Set-Cookie: sid=xyz789; Path=/; HttpOnly",
                "Accept: image/jpeg",
                '{"X-API-Key":"json-key","Authorization":"Bearer j2","safe":"ok"}',
                '["x-api-key"] = "lua-key"',
            }, "\n")

            local redacted = diag:redact(raw)
            assert.is_truthy(redacted:find("X-API-Key: [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("x-api-key: [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("X-Api-KEY:   [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("Authorization: [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("authorization: [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("Cookie: [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("Set-Cookie: [REDACTED]", 1, true))
            assert.is_truthy(redacted:find("Accept: image/jpeg", 1, true))
            assert.is_truthy(redacted:find('"X-API-Key":"[REDACTED]"', 1, true))
            assert.is_truthy(redacted:find('"Authorization":"[REDACTED]"', 1, true))
            assert.is_truthy(redacted:find('"safe":"ok"', 1, true))
            assert.is_truthy(redacted:find('["x-api-key"] = "[REDACTED]"', 1, true))

            for _idx, leaked in ipairs({
                "super-key-1", "super-key-2", "super-key-3",
                "jwt.payload.sig", "dXNlcjpwYXNz", "abc123", "xyz789", "json-key", "lua-key",
            }) do
                assert.is_nil(redacted:find(leaked, 1, true), "secret leaked: " .. leaked)
            end
        end)

        it("redacts URL embedded credentials, query secrets, and fk115 tokens without breaking normal params", function()
            local diag = DiagLogger.new()
            local raw = table.concat({
                "GET https://alice:p%40ssword@example.org:8443/opds/v1.2/books/1/pages/2"
                    .. "?convert=jpeg&zero_based=false&updateProgress=false&api_key=k1&token=t2&password=p3&secret=s4",
                "also apikey=k5 and access_token=t6 and email=user@example.org",
                "key=fk115_TestToken1234567890_ab in body", -- privacy-scan: allow-test-fixture
            }, "\n")

            local redacted = diag:redact(raw)
            assert.is_truthy(redacted:find("https://[REDACTED]@example.org:8443/opds/v1.2/books/1/pages/2", 1, true))
            assert.is_truthy(redacted:find("convert=jpeg&zero_based=false&updateProgress=false", 1, true))
            assert.is_truthy(redacted:find("api_key=[REDACTED]", 1, true))
            assert.is_truthy(redacted:find("token=[REDACTED]", 1, true))
            assert.is_truthy(redacted:find("password=[REDACTED]", 1, true))
            assert.is_truthy(redacted:find("secret=[REDACTED]", 1, true))
            assert.is_truthy(redacted:find("apikey=[REDACTED]", 1, true))
            assert.is_truthy(redacted:find("access_token=[REDACTED]", 1, true))
            assert.is_truthy(redacted:find("email=user@example.org", 1, true))
            assert.is_truthy(redacted:find("fk115_[REDACTED]", 1, true))
            assert.is_nil(redacted:find("TestToken1234567890", 1, true))
            assert.is_nil(redacted:find("alice:p%40ssword", 1, true))

            -- Idempotence check.
            assert.are.equal(redacted, diag:redact(redacted))
        end)

        it("scrubs known api_key and server_url literally via plain string.find plus private LAN hosts", function()
            local diag = DiagLogger.new()
            local special_key = "rawKey%1(a+b)[c].d-e$f^g?"
            local secrets = {
                api_key = special_key,
                server_url = "https://manga.private-box.example:8443/prefix",
            }
            local syn_ip10 = "10." .. "0.0.1"
            local syn_ip192 = "192.168." .. "1.100"
            local syn_ip172 = "172.16." .. "0.1"
            local raw = table.concat({
                "failed auth with " .. special_key .. " at https://manga.private-box.example:8443/prefix/api/v1/books",
                "fallback host MANGA.PRIVATE-BOX.EXAMPLE unreachable",
                "lan peer " .. syn_ip192 .. ":8080 and " .. syn_ip10 .. ":9000 and "
                    .. syn_ip172 .. ":443 and my-nas.local:8080",
                "keep KOReader v10.0.1.2 public 8.8.8.8 /home/test/.local/share/app reader.local.lua",
            }, "\n")

            local redacted = diag:redact(raw, secrets)
            assert.is_nil(redacted:find(special_key, 1, true))
            assert.is_nil(redacted:lower():find("manga.private-box.example", 1, true))
            assert.is_nil(redacted:find(syn_ip192, 1, true))
            assert.is_nil(redacted:find(syn_ip10, 1, true))
            assert.is_nil(redacted:find(syn_ip172, 1, true))
            assert.is_nil(redacted:lower():find("my-nas.local", 1, true))

            -- Preserve debugging paths, version numbers, public IPs, and non-host paths.
            assert.is_truthy(redacted:find("/prefix/api/v1/books", 1, true))
            assert.is_truthy(redacted:find("v10.0.1.2", 1, true))
            assert.is_truthy(redacted:find("8.8.8.8", 1, true))
            assert.is_truthy(redacted:find("/home/test/.local/share/app", 1, true))
            assert.is_truthy(redacted:find("reader.local.lua", 1, true))
        end)

        it("redacts private IPv6 (fc00::/7, fd00::/8, fe80::/10) while keeping public IPv6 and MAC addresses", function()
            local diag = DiagLogger.new()
            local raw = table.concat({
                "ula1=http://[fc00::1]:8443/api ula2=http://[fd12:3456:789a::1]:8080/x",
                "ll1=http://[fe80::1%25eth0]:9000/h bare_fc=fc01:ab::1 bare_fd=FD00::42",
                "bare_ll=fe80::1ff:fe23:4567:890a%wlan0 boundary_hi=febf::1",
                "embedded=fd00::192.168.1.100 punct=fd00::99: timeout",
                "keep public 2001:db8::1 [2606:4700::1111]:443 2001:fd00::1 fec0::1 fe7f::1 fb00::1 ::1 mac=fd:12:34:56:78:9a",
            }, "\n")

            local redacted = diag:redact(raw)
            for _idx, leaked in ipairs({
                "fc00::1", "fd12:3456:789a::1", "fe80::1%25eth0", "fc01:ab::1",
                "FD00::42", "fe80::1ff:fe23:4567:890a", "febf::1", "fd00::192.168.1.100", "fd00::99",
            }) do
                assert.is_nil(redacted:find(leaked, 1, true), "private IPv6 leaked: " .. leaked)
            end

            assert.is_truthy(redacted:find("ula1=http://[REDACTED_HOST]/api", 1, true))
            assert.is_truthy(redacted:find("ula2=http://[REDACTED_HOST]/x", 1, true))
            assert.is_truthy(redacted:find("ll1=http://[REDACTED_HOST]/h", 1, true))
            assert.is_truthy(redacted:find("punct=[REDACTED_HOST]: timeout", 1, true))
            assert.is_truthy(redacted:find("2001:db8::1", 1, true))
            assert.is_truthy(redacted:find("[2606:4700::1111]:443", 1, true))
            assert.is_truthy(redacted:find("2001:fd00::1", 1, true))
            assert.is_truthy(redacted:find("fec0::1", 1, true))
            assert.is_truthy(redacted:find("fe7f::1", 1, true))
            assert.is_truthy(redacted:find("fb00::1", 1, true))
            assert.is_truthy(redacted:find("::1", 1, true))
            assert.is_truthy(redacted:find("mac=fd:12:34:56:78:9a", 1, true))
            assert.are.equal(redacted, diag:redact(redacted))
        end)

        it("caches secrets_provider results and reloads only after invalidateSecretsCache()", function()
            local provider_calls = 0
            local current_key = "secret-alpha-01"
            local diag = DiagLogger.new({
                secrets_provider = function()
                    provider_calls = provider_calls + 1
                    return { api_key = current_key }
                end,
            })

            assert.are.equal("token [REDACTED]", diag:redact("token secret-alpha-01"))
            assert.are.equal("again [REDACTED]", diag:redact("again secret-alpha-01"))
            assert.are.equal(1, provider_calls)

            current_key = "secret-beta-02"
            -- Still cached until explicitly invalidated.
            assert.are.equal("still secret-beta-02", diag:redact("still secret-beta-02"))
            assert.are.equal(1, provider_calls)

            diag:invalidateSecretsCache()
            assert.are.equal("now [REDACTED]", diag:redact("now secret-beta-02"))
            assert.are.equal(2, provider_calls)
        end)
    end)

    describe("hardware snapshot collection (INVARIANT §1.6)", function()
        it("calls all Device:has*()/can*()/is*() methods with colon semantics and parses /proc/meminfo", function()
            local calls = {}
            local mock_screen = {
                getWidth = function(self_s)
                    assert.is_table(self_s)
                    return 1404
                end,
                getHeight = function(self_s)
                    assert.is_table(self_s)
                    return 1872
                end,
                getDPI = function(self_s)
                    assert.is_table(self_s)
                    return 300
                end,
            }
            local mock_dev
            mock_dev = {
                model = "Kobo_elipsa_2e",
                screen = mock_screen,
                hasColorScreen = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    calls.hasColorScreen = true
                    return false
                end,
                canHWDither = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    calls.canHWDither = true
                    return true
                end,
                hasFrontlight = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    calls.hasFrontlight = true
                    return true
                end,
                isTouchDevice = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    calls.isTouchDevice = true
                    return true
                end,
                hasKeys = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    calls.hasKeys = true
                    return false
                end,
                isKobo = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    calls.isKobo = true
                    return true
                end,
            }
            local mock_version = {
                getCurrentRevision = function()
                    return "v2025.10-12"
                end,
            }
            local meminfo_path = writeTempFile(table.concat({
                "MemTotal:         524288 kB",
                "MemFree:          102400 kB",
                "MemAvailable:     262144 kB",
            }, "\n"))

            local diag = DiagLogger.new({
                device = mock_dev,
                version = mock_version,
                meta = { version = "0.1.0-dev" },
                meminfo_path = meminfo_path,
            })

            local snap = diag:collectDeviceSnapshot()
            os.remove(meminfo_path)

            assert.is_true(calls.hasColorScreen)
            assert.is_true(calls.canHWDither)
            assert.is_true(calls.hasFrontlight)
            assert.is_true(calls.isTouchDevice)
            assert.is_true(calls.hasKeys)
            assert.is_true(calls.isKobo)

            assert.are.equal("Kobo_elipsa_2e", snap.model)
            assert.are.equal(1404, snap.screen_w)
            assert.are.equal(1872, snap.screen_h)
            assert.are.equal(300, snap.dpi)
            assert.is_false(snap.is_color)
            assert.is_true(snap.has_hw_dither)
            assert.is_true(snap.has_frontlight)
            assert.is_true(snap.is_touch)
            assert.is_false(snap.has_keys)
            assert.are.equal("kobo", snap.platform)
            assert.are.equal(512, snap.ram_mb)
            assert.are.equal(256, snap.ram_avail_mb)
            assert.is_true(snap.lua_mem_kb > 0)
            assert.are.equal("v2025.10-12", snap.koreader_version)
            assert.are.equal("0.1.0-dev", snap.plugin_version)
        end)

        it("falls back to MemFree when MemAvailable is absent and detects all platforms", function()
            local platforms = {
                { method = "isKindle", expected = "kindle" },
                { method = "isPocketBook", expected = "pocketbook" },
                { method = "isAndroid", expected = "android" },
                { method = "isSDL", expected = "sdl" },
            }
            for _i, p in ipairs(platforms) do
                local dev = { model = "M-" .. p.expected }
                dev[p.method] = function(self_d)
                    assert.are.equal(dev, self_d)
                    return true
                end
                local diag = DiagLogger.new({ device = dev })
                local snap = diag:collectDeviceSnapshot({
                    meminfo_content = "MemTotal: 1048576 kB\nMemFree: 524288 kB\n",
                })
                assert.are.equal(p.expected, snap.platform)
                assert.are.equal(1024, snap.ram_mb)
                assert.are.equal(512, snap.ram_avail_mb)
            end
        end)
    end)

    describe("crash.log tail collection", function()
        it("calls android.dumpLogs() before reading crash.log on Android and truncates to 16 KiB tail", function()
            local events = {}
            local crash_path = writeTempFile("initial")

            local mock_android = {
                dumpLogs = function()
                    events[#events + 1] = "dumpLogs"
                    -- Write > 32 KiB log with secrets in tail during dumpLogs().
                    local fh = assert(io.open(crash_path, "wb"))
                    fh:write("HEAD_MARKER_" .. string.rep("A", 25000))
                    fh:write("\nTAIL_START X-API-Key: topsecret123 ")
                    fh:write(string.rep("B", 12000))
                    fh:write("\nVERY_END_MARKER\n")
                    fh:close()
                end,
            }
            local mock_dev
            mock_dev = {
                isAndroid = function(self_d)
                    assert.are.equal(mock_dev, self_d)
                    events[#events + 1] = "isAndroid"
                    return true
                end,
            }

            local diag = DiagLogger.new({
                device = mock_dev,
                android = mock_android,
                crash_log_path = crash_path,
            })

            local tail = diag:readCrashLogTail()
            os.remove(crash_path)

            assert.are.same({ "isAndroid", "dumpLogs" }, events)
            assert.is_true(#tail <= DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES)
            assert.is_nil(tail:find("HEAD_MARKER_", 1, true))
            assert.is_truthy(tail:find("TAIL_START", 1, true))
            assert.is_truthy(tail:find("X-API-Key: [REDACTED]", 1, true))
            assert.is_nil(tail:find("topsecret123", 1, true))
            assert.is_truthy(tail:find("VERY_END_MARKER", 1, true))
        end)

        it("returns empty string cleanly when crash.log does not exist", function()
            local dump_called = false
            local mock_dev = {
                isAndroid = function() return false end,
            }
            local diag = DiagLogger.new({
                device = mock_dev,
                android = { dumpLogs = function() dump_called = true end },
                crash_log_path = "/tmp/nonexistent-mangaalpha-crash-log-999999.log",
            })

            assert.are.equal("", diag:readCrashLogTail())
            assert.is_false(dump_called)
        end)
    end)

    describe("62 KiB post-JSON hard gate (buildProbePayload)", function()
        it("enforces json_bytes <= 63488 under extreme quote/backslash/newline escape bloat while preserving head & tail",
            function()
                local diag = DiagLogger.new({
                    device_id = "dev-kobo-01",
                    now_fn = function() return 1700000000 end,
                    meminfo_content = "MemTotal: 524288 kB\nMemAvailable: 262144 kB\n",
                })

                -- Add 250 ring entries heavily packed with quotes, backslashes, slashes & newlines
                -- so raw bytes stay under 48 KiB while JSON-escaped bytes explode past 85 KiB.
                local tricky_chunk = string.rep('"\\\n/', 42)
                for i = 1, 250 do
                    diag:record("INFO", "escape", string.format("entry-%03d:%s", i, tricky_chunk))
                end

                local crash_tail = "CRASH_TAIL_FIRST\n" .. string.rep("crash-line\n", 300) .. "CRASH_TAIL_FINAL_SENTINEL"
                local payload = diag:buildProbePayload({
                    label = "escape-torture",
                    error_tag = "reader.decode",
                    error_message = "TOP_ERROR_SENTINEL: decode failed",
                    traceback = "stack traceback:\n\tTOP_STACK_SENTINEL:42",
                    crash_log = crash_tail,
                })

                assert.are.equal("dev-kobo-01", payload.deviceId)
                assert.are.equal("escape-torture", payload.label)
                assert.is_true(payload.truncated)
                assert.is_true(#payload.report <= DiagLogger.DIAG_MAX_REPORT_BYTES)
                assert.is_true(payload.json_bytes <= DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES)

                -- Verify actual JSON encoding length stays strictly within 63488 bytes.
                local encoded = DiagLogger.encodeProbeJson(payload.deviceId, payload.label, payload.report)
                assert.are.equal(payload.json_bytes, #encoded)
                assert.is_true(#encoded <= 63488)

                -- If rapidjson or json is available in runtime, verify they also stay <= 63488.
                local ok_rj, rj = pcall(require, "rapidjson")
                if ok_rj and type(rj.encode) == "function" then
                    local rj_str = rj.encode({
                        deviceId = payload.deviceId,
                        label = payload.label,
                        report = payload.report,
                    })
                    assert.is_true(#rj_str <= 63488)
                end
                local ok_j, jmod = pcall(require, "json")
                if ok_j and type(jmod.encode) == "function" then
                    local j_str = jmod.encode({
                        deviceId = payload.deviceId,
                        label = payload.label,
                        report = payload.report,
                    })
                    assert.is_true(#j_str <= 63488)
                end

                -- Top error stack and bottom crash.log tail must both survive truncation!
                assert.is_truthy(payload.report:find("TOP_ERROR_SENTINEL", 1, true))
                assert.is_truthy(payload.report:find("TOP_STACK_SENTINEL", 1, true))
                assert.is_truthy(payload.report:find("CRASH_TAIL_FINAL_SENTINEL", 1, true))
                assert.is_truthy(payload.report:find("truncated", 1, true))
            end
        )

        it("still respects json_bytes <= 63488 even when crash.log alone contains 6x-expanding control bytes", function()
            local diag = DiagLogger.new({
                device_id = "dev-ctrl-01",
                now_fn = function() return 1700000000 end,
                meminfo_content = "",
            })
            -- 16 KiB of 0x01 expands to 96 KiB (\u0001) in JSON!
            local pathological_crash = string.rep("\001", 16300) .. "FINAL_CRASH_BYTE"
            local payload = diag:buildProbePayload({
                label = "ctrl-bloat",
                error_tag = "ctrl",
                error_message = "HEAD_SURVIVES",
                crash_log = pathological_crash,
            })

            assert.is_true(payload.truncated)
            assert.is_true(#payload.report <= DiagLogger.DIAG_MAX_REPORT_BYTES)
            assert.is_true(payload.json_bytes <= DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES)
            assert.is_truthy(payload.report:find("HEAD_SURVIVES", 1, true))
            assert.is_truthy(payload.report:find("FINAL_CRASH_BYTE", 1, true))
            local encoded = DiagLogger.encodeProbeJson(payload.deviceId, payload.label, payload.report)
            assert.is_true(#encoded <= 63488)
        end)
    end)

    describe("xpcall auto-report cooldown and manual uploadNow", function()
        it("captures stacktrace, enforces 60s per-signature cooldown, swallows failures, and bypasses via uploadNow",
            function()
                local current_time = 1000
                local uploads = {}
                local fail_next_sync = false
                local mock_api = {
                    postEinkProbe = function(_self, device_id, label, report, cb)
                        if fail_next_sync then
                            fail_next_sync = false
                            error("network driver explosion")
                        end
                        uploads[#uploads + 1] = {
                            device_id = device_id,
                            label = label,
                            report = report,
                        }
                        if type(cb) == "function" then
                            cb(true, { status = 200 })
                        end
                    end,
                }

                local diag = DiagLogger.new({
                    device_id = "dev-cool-1",
                    api_client = mock_api,
                    now_fn = function() return current_time end,
                    crash_log_path = "/tmp/nonexistent-mangaalpha-crash-log-999999.log",
                    meminfo_content = "",
                })

                -- Happy path preserves multiple returns including embedded nil.
                local ok_val, a, b, c = diag:xpcall("ok.tag", function(x, y)
                    return x + y, nil, "third"
                end, 4, 5)
                assert.is_true(ok_val)
                assert.are.equal(9, a)
                assert.is_nil(b)
                assert.are.equal("third", c)
                assert.are.equal(0, #uploads)

                local function failDecode(extra_line)
                    error("decode failed X-API-Key: hidden999\n" .. tostring(extra_line or ""))
                end

                -- First error triggers auto-report.
                local ok1, err1, tb1 = diag:xpcall("reader.load", failDecode, "detail line 2")
                assert.is_false(ok1)
                assert.is_truthy(err1:find("decode failed", 1, true))
                assert.is_truthy(tb1:find("stack traceback:", 1, true))
                assert.are.equal(1, #uploads)
                assert.is_nil(uploads[1].report:find("hidden999", 1, true))
                assert.is_truthy(uploads[1].report:find("X-API-Key: [REDACTED]", 1, true))

                -- Same tag + first line within 60s (t = 1059) is suppressed by cooldown, but still logged in ring.
                current_time = 1059
                local ok2 = diag:xpcall("reader.load", failDecode, "different second line")
                assert.is_false(ok2)
                assert.are.equal(1, #uploads)
                assert.are.equal(2, #diag:getEntries())

                -- Different signature within 60s is NOT blocked by first signature's cooldown.
                local ok3 = diag:xpcall("bookshelf.sync", function()
                    error("timeout")
                end)
                assert.is_false(ok3)
                assert.are.equal(2, #uploads)

                -- Manual uploadNow MUST bypass 60s cooldown immediately!
                local cb_ok, cb_res
                local up_ok, up_payload = diag:uploadNow(mock_api, "manual-user-click", function(ok, res)
                    cb_ok = ok
                    cb_res = res
                end)
                assert.is_true(up_ok)
                assert.is_true(cb_ok)
                assert.are.same({ status = 200 }, cb_res)
                assert.are.equal("manual-user-click", up_payload.label)
                assert.are.equal(3, #uploads)

                -- At t = 1060 (60s elapsed), first signature can auto-report again.
                current_time = 1060
                local ok4 = diag:xpcall("reader.load", failDecode, "after cooldown")
                assert.is_false(ok4)
                assert.are.equal(4, #uploads)

                -- Synchronous error inside postEinkProbe must be silently swallowed with no crash/recursion.
                current_time = 2000
                fail_next_sync = true
                local ok5 = diag:xpcall("reader.load", failDecode, "sync probe throw")
                assert.is_false(ok5)
                assert.are.equal(4, #uploads)
            end
        )
    end)
end)

describe("main.lua (MangaAlpha plugin entrypoint)", function()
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
        "storage",
        "ui/eink_shell",
        "reader/native_epub_bridge",
    }

    local env

    local function installMocks(overrides)
        overrides = overrides or {}
        env = {
            dispatcher_actions = {},
            registered_providers = {},
            next_ticks = {},
            shown_widgets = {},
            usb_scans = {},
            http_close_all_count = 0,
            api_client_close_count = 0,
            bridge_on_exit_count = 0,
            outbox_flushes = 0,
            api_network_notified = 0,
            network_connected = false,
            run_when_connected_called = false,
            run_when_online_called = false,
            epub_events = {},
            launcher_return_state = nil,
            launcher_direct_state = nil,
            launcher_calls = {},
        }

        local WidgetContainer = makeWidgetBase()

        package.preload["gettext"] = function()
            return function(s) return s end
        end
        package.preload["ui/widget/container/widgetcontainer"] = function()
            return WidgetContainer
        end
        package.preload["dispatcher"] = function()
            return {
                registerAction = function(_self, name, def)
                    env.dispatcher_actions[name] = def
                end,
            }
        end
        package.preload["document/documentregistry"] = function()
            return {
                addProvider = function(_self, ext, mime, spec, priority)
                    env.registered_providers[#env.registered_providers + 1] = {
                        ext = ext,
                        mime = mime,
                        spec = spec,
                        priority = priority,
                    }
                end,
            }
        end
        package.preload["ui/widget/infomessage"] = function()
            return {
                new = function(_self, opts)
                    return { _kind = "InfoMessage", text = opts.text, timeout = opts.timeout }
                end,
            }
        end
        package.preload["ui/uimanager"] = function()
            return {
                nextTick = function(_self, fn)
                    env.next_ticks[#env.next_ticks + 1] = fn
                end,
                show = function(_self, widget)
                    env.shown_widgets[#env.shown_widgets + 1] = widget
                end,
            }
        end
        package.preload["ui/network/manager"] = function()
            return {
                isConnected = function()
                    return env.network_connected
                end,
                runWhenConnected = function()
                    env.run_when_connected_called = true
                end,
                runWhenOnline = function()
                    env.run_when_online_called = true
                end,
            }
        end
        package.preload["launcher"] = function()
            return overrides.launcher or {
                buildShortcutProviderSpec = function(plugin_name)
                    return {
                        provider = plugin_name,
                        provider_name = "MangaAlpha",
                        mimetype = "application/x-mangaalpha",
                        enabled_func = function() return false end,
                    }
                end,
                consumeReturnToBookshelf = function()
                    env.launcher_calls[#env.launcher_calls + 1] = "consumeReturnToBookshelf"
                    return env.launcher_return_state
                end,
                consumeDirectLaunch = function()
                    env.launcher_calls[#env.launcher_calls + 1] = "consumeDirectLaunch"
                    return env.launcher_direct_state
                end,
            }
        end
        package.preload["usb_auth"] = function()
            return overrides.usb_auth or {
                scanAndImport = function(opts)
                    env.usb_scans[#env.usb_scans + 1] = opts
                    return true
                end,
            }
        end
        package.preload["http_worker"] = function()
            return {
                closeAll = function()
                    env.http_close_all_count = env.http_close_all_count + 1
                end,
            }
        end
        package.preload["api_client"] = function()
            return {
                default = function()
                    return {
                        onNetworkConnected = function()
                            env.api_network_notified = env.api_network_notified + 1
                        end,
                        flushProgressOutbox = function(_self, cb)
                            env.outbox_flushes = env.outbox_flushes + 1
                            if type(cb) == "function" then
                                cb(true)
                            end
                        end,
                        postEinkProbe = function(_self, _dev, _lbl, _rep, cb)
                            if type(cb) == "function" then
                                cb(true)
                            end
                        end,
                        close = function()
                            env.api_client_close_count = env.api_client_close_count + 1
                        end,
                    }
                end,
            }
        end
        package.preload["storage"] = function()
            return {
                loadCredentials = function()
                    return { api_key = "stored-secret-key", server_url = "http://192.168.1.100:8080" }
                end,
            }
        end
        if overrides.eink_shell then
            package.preload["ui/eink_shell"] = function()
                return overrides.eink_shell
            end
        else
            package.preload["ui/eink_shell"] = nil
        end
        if overrides.native_epub_bridge ~= false then
            package.preload["reader/native_epub_bridge"] = function()
                return overrides.native_epub_bridge or {
                    onReadSettings = function(_self, plugin, ds)
                        env.epub_events[#env.epub_events + 1] = { "onReadSettings", plugin, ds }
                        return true
                    end,
                    onDocSettingsLoad = function(_self, plugin, ds)
                        env.epub_events[#env.epub_events + 1] = { "onDocSettingsLoad", plugin, ds }
                        return true
                    end,
                    onReaderReady = function(_self, plugin, ds)
                        env.epub_events[#env.epub_events + 1] = { "onReaderReady", plugin, ds }
                        return true
                    end,
                    onPageUpdate = function(_self, plugin, page)
                        env.epub_events[#env.epub_events + 1] = { "onPageUpdate", plugin, page }
                        return true
                    end,
                    onPosUpdate = function(_self, plugin, pos, page)
                        env.epub_events[#env.epub_events + 1] = { "onPosUpdate", plugin, pos, page }
                        return true
                    end,
                    onEndOfBook = function(_self, plugin)
                        env.epub_events[#env.epub_events + 1] = { "onEndOfBook", plugin }
                        return true
                    end,
                    onCloseDocument = function(_self, plugin)
                        env.epub_events[#env.epub_events + 1] = { "onCloseDocument", plugin }
                        return true
                    end,
                    onSuspend = function(_self, plugin)
                        env.epub_events[#env.epub_events + 1] = { "onSuspend", plugin }
                        return true
                    end,
                    onResume = function(_self, plugin)
                        env.epub_events[#env.epub_events + 1] = { "onResume", plugin }
                        return true
                    end,
                    onExit = function()
                        env.bridge_on_exit_count = env.bridge_on_exit_count + 1
                    end,
                }
            end
        end

        for _i, name in ipairs(mocked_names) do
            package.loaded[name] = nil
        end
        DiagLogger.resetDefault()
    end

    before_each(function()
        saved_preload = {}
        saved_loaded = {}
        for _i, name in ipairs(mocked_names) do
            saved_preload[name] = package.preload[name]
            saved_loaded[name] = package.loaded[name]
        end
    end)

    after_each(function()
        for _i, name in ipairs(mocked_names) do
            package.preload[name] = saved_preload[name]
            package.loaded[name] = saved_loaded[name]
        end
        DiagLogger.resetDefault()
    end)

    it("registers shortcut provider once, disables isFileTypeSupported, registers menu only in FileManager", function()
        installMocks()
        local MangaAlpha = require("main")

        assert.are.equal("mangaalpha", MangaAlpha.name)
        assert.is_false(MangaAlpha.is_doc_only)
        assert.is_nil(MangaAlpha.is_fm_only)

        local menu_registered = {}
        local fm_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {
                menu = {
                    registerToMainMenu = function(_self, mod)
                        menu_registered[#menu_registered + 1] = mod
                    end,
                },
            },
        }

        -- Dispatcher hotkey action registered.
        assert.is_table(env.dispatcher_actions["open_mangaalpha"])
        assert.are.equal("OpenMangaAlpha", env.dispatcher_actions["open_mangaalpha"].event)

        -- DocumentRegistry shortcut provider registered exactly once with safe disabled enabled_func.
        assert.are.equal(1, #env.registered_providers)
        assert.are.equal("mangaalpha", env.registered_providers[1].ext)
        assert.are.equal("application/x-mangaalpha", env.registered_providers[1].mime)
        assert.are.equal(100, env.registered_providers[1].priority)
        assert.is_false(env.registered_providers[1].spec.enabled_func())
        assert.is_false(fm_plugin:isFileTypeSupported("/any/book.epub"))

        -- Main menu registered in FileManager with sorting_hint = "search".
        assert.are.equal(1, #menu_registered)
        local items = {}
        fm_plugin:addToMainMenu(items)
        assert.is_table(items.mangaalpha)
        assert.are.equal("search", items.mangaalpha.sorting_hint)

        -- Startup UsbAuth scan ran with plugin_dir.
        assert.are.equal(1, #env.usb_scans)
        assert.are.same({ plugin_dir = "/plugins/mangaalpha.koplugin" }, env.usb_scans[1])

        -- Instantiating a second time in ReaderUI must NOT re-register provider or main menu.
        local reader_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {
                document = { file = "/cache/book.epub" },
                menu = {
                    registerToMainMenu = function(_self, mod)
                        menu_registered[#menu_registered + 1] = mod
                    end,
                },
            },
        }
        assert.are.equal(1, #env.registered_providers)
        assert.are.equal(1, #menu_registered)
        assert.is_false(reader_plugin:isFileTypeSupported("/any/book.cbz"))
    end)

    it("supports NickelMenu direct launch and EPUB return_to_bookshelf recovery preserving direct_launch", function()
        -- Case 1: EPUB return_to_bookshelf takes priority over consumeDirectLaunch and preserves direct_launch.
        installMocks()
        env.launcher_return_state = { direct_launch = true, book_id = "b42" }
        env.launcher_direct_state = true
        local MangaAlpha = require("main")

        local opened_opts = {}
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            shell_factory = function(opts)
                opened_opts[#opened_opts + 1] = opts
                return { _kind = "MockShell" }
            end,
        }

        assert.are.same({ "consumeReturnToBookshelf" }, env.launcher_calls)
        assert.are.equal(1, #env.next_ticks)
        env.next_ticks[1]()
        assert.are.equal(1, #opened_opts)
        assert.is_true(opened_opts[1].direct_launch)
        assert.are.equal("return_to_bookshelf", opened_opts[1].launch_context.reason)
        assert.is_false(env.run_when_connected_called)
        assert.is_false(env.run_when_online_called)
        assert.is_truthy(plugin)

        -- Case 2: Fresh NickelMenu/KUAL direct launch when return_to_bookshelf is nil.
        installMocks()
        env.launcher_return_state = nil
        env.launcher_direct_state = { source = "nickelmenu" }
        local MangaAlpha2 = require("main")

        local opened_opts2 = {}
        MangaAlpha2:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            shell_factory = function(opts)
                opened_opts2[#opened_opts2 + 1] = opts
                return { _kind = "MockShell2" }
            end,
        }

        assert.are.same({ "consumeReturnToBookshelf", "consumeDirectLaunch" }, env.launcher_calls)
        assert.are.equal(1, #env.next_ticks)
        env.next_ticks[1]()
        assert.are.equal(1, #opened_opts2)
        assert.is_true(opened_opts2[1].direct_launch)
        assert.are.equal("direct_launch", opened_opts2[1].launch_context.reason)

        -- Case 3: ReaderUI must NOT consume FileManager-only return_to_bookshelf,
        -- while still honoring explicit one-shot direct launch (e.g. Android/Kobo/Kindle QuickStart boot).
        installMocks()
        env.launcher_return_state = { direct_launch = true }
        env.launcher_direct_state = nil
        local MangaAlpha3 = require("main")
        MangaAlpha3:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = { document = { file = "/cache/online.epub" } },
        }
        assert.are.same({ "consumeDirectLaunch" }, env.launcher_calls)
        assert.are.equal(0, #env.next_ticks)

        -- Case 4: ReaderUI honors explicit one-shot direct launch trigger when present.
        installMocks()
        env.launcher_return_state = { direct_launch = true }
        env.launcher_direct_state = { source = "flag_file" }
        local opened_opts4 = {}
        local MangaAlpha4 = require("main")
        MangaAlpha4:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = { document = { file = "/cache/quickstart.epub" } },
            shell_factory = function(opts)
                opened_opts4[#opened_opts4 + 1] = opts
                return { _kind = "MockShell4" }
            end,
        }
        assert.are.same({ "consumeDirectLaunch" }, env.launcher_calls)
        assert.are.equal(1, #env.next_ticks)
        env.next_ticks[1]()
        assert.are.equal(1, #opened_opts4)
        assert.is_true(opened_opts4[1].direct_launch)
        assert.are.equal("direct_launch", opened_opts4[1].launch_context.reason)
    end)

    it("opens bookshelf offline without NetworkMgr gating, supports ui/eink_shell and placeholder fallback", function()
        -- Fallback when ui/eink_shell is not installed yet (Wave K-1).
        installMocks()
        package.loaded["ui/eink_shell"] = nil
        package.loaded["ui.eink_shell"] = nil
        package.preload["ui/eink_shell"] = function()
            error("simulated missing ui/eink_shell")
        end
        package.preload["ui.eink_shell"] = function()
            error("simulated missing ui.eink_shell")
        end
        env.network_connected = false
        local MangaAlpha = require("main")
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
        }

        plugin:openFile("/mnt/onboard/MangaAlpha.mangaalpha")
        assert.is_false(env.run_when_connected_called)
        assert.is_false(env.run_when_online_called)
        assert.are.equal(2, #env.usb_scans) -- init + openBookshelf
        assert.are.equal(1, #env.shown_widgets)
        assert.are.equal("InfoMessage", env.shown_widgets[1]._kind)

        -- With ui/eink_shell present (Wave K-2+).
        local shell_created_opts
        installMocks({
            eink_shell = {
                new = function(_self, opts)
                    shell_created_opts = opts
                    return { _kind = "EinkShell" }
                end,
            },
        })
        env.network_connected = false
        local MangaAlpha2 = require("main")
        local plugin2 = MangaAlpha2:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
        }
        local shell = plugin2:onOpenMangaAlpha()
        assert.is_true(shell)
        assert.is_table(shell_created_opts)
        assert.are.equal("EinkShell", env.shown_widgets[1]._kind)
        assert.is_false(env.run_when_connected_called)
        assert.is_false(env.run_when_online_called)
    end)

    it("handles onResume, onNetworkConnected, onCloseWidget (own client only), and onExit -> HttpWorker.closeAll()", function()
        installMocks()
        local MangaAlpha = require("main")
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
        }

        -- Offline resume: re-scans USB auth, does NOT flush outbox, returns nil.
        env.network_connected = false
        assert.is_nil(plugin:onResume())
        assert.are.equal(2, #env.usb_scans)
        assert.are.equal(0, env.outbox_flushes)

        -- Online resume: re-scans USB auth AND flushes outbox silently.
        env.network_connected = true
        assert.is_nil(plugin:onResume())
        assert.are.equal(3, #env.usb_scans)
        assert.are.equal(1, env.outbox_flushes)

        -- onNetworkConnected notifies api_client and flushes outbox.
        plugin:onNetworkConnected()
        assert.are.equal(1, env.api_network_notified)
        assert.are.equal(2, env.outbox_flushes)

        -- onCloseWidget MUST close ONLY self._api_client and NEVER invoke global HttpWorker.closeAll().
        assert.are_not.equal(MangaAlpha.onCloseWidget, MangaAlpha.onExit)
        assert.is_not_nil(plugin._api_client)
        plugin:onCloseWidget()
        assert.is_nil(plugin._api_client)
        assert.are.equal(1, env.api_client_close_count)
        assert.are.equal(0, env.http_close_all_count)

        -- onExit cleans up own client, notifies EPUB bridge, and calls global HttpWorker.closeAll().
        plugin:onExit()
        assert.are.equal(1, env.bridge_on_exit_count)
        assert.are.equal(1, env.http_close_all_count)
    end)

    it("invalidates DiagLogger secrets cache immediately after successful USB credential import", function()
        local invalidate_calls = 0
        installMocks({
            usb_auth = {
                scanAndImport = function()
                    return {
                        imported = true,
                        auth = { server_url = "https://imported.example.com", api_key = "fk115_imported" },
                    }
                end,
            },
        })
        local MangaAlpha = require("main")
        local custom_diag = DiagLogger.new()
        local orig_inv = custom_diag.invalidateSecretsCache
        custom_diag.invalidateSecretsCache = function(self_d)
            invalidate_calls = invalidate_calls + 1
            return orig_inv(self_d)
        end

        MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            diag = custom_diag,
            ui = {},
        }
        assert.are.equal(1, invalidate_calls)
    end)

    it("forwards ReaderUI EPUB lifecycle hooks without swallowing observation events and passes through onEndOfBook", function()
        installMocks()
        local MangaAlpha = require("main")

        -- FileManager instance must NOT forward EPUB events.
        local fm_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
        }
        assert.is_nil(fm_plugin:onReadSettings({ doc = 1 }))
        assert.is_nil(fm_plugin:onDocSettingsLoad({ doc = 1 }))
        assert.is_nil(fm_plugin:onReaderReady({ doc = 1 }))
        assert.is_nil(fm_plugin:onPageUpdate(5))
        assert.is_nil(fm_plugin:onPosUpdate(0.42, 5))
        assert.is_nil(fm_plugin:onEndOfBook())
        assert.is_nil(fm_plugin:onCloseDocument())
        assert.is_nil(fm_plugin:onSuspend())
        assert.are.equal(0, #env.epub_events)

        -- ReaderUI instance forwards all hooks: observation hooks MUST return nil even if bridge returns true;
        -- ONLY onEndOfBook passes through true!
        local reader_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = { document = { file = "/cache/online.epub" } },
        }
        assert.is_nil(reader_plugin:onReadSettings({ id = "rs1" }))
        assert.is_nil(reader_plugin:onDocSettingsLoad({ id = "ds1" }))
        assert.is_nil(reader_plugin:onReaderReady({ id = "ds1" }))
        assert.is_nil(reader_plugin:onPageUpdate(12))
        assert.is_nil(reader_plugin:onPosUpdate(0.75, 12))
        assert.is_true(reader_plugin:onEndOfBook())
        assert.is_nil(reader_plugin:onCloseDocument())
        assert.is_nil(reader_plugin:onSuspend())
        assert.is_nil(reader_plugin:onResume())

        assert.are.equal(9, #env.epub_events)
        assert.are.equal("onReadSettings", env.epub_events[1][1])
        assert.are.same({ id = "rs1" }, env.epub_events[1][3])
        assert.are.equal("onDocSettingsLoad", env.epub_events[2][1])
        assert.are.equal(reader_plugin, env.epub_events[2][2])
        assert.are.same({ id = "ds1" }, env.epub_events[2][3])
        assert.are.equal("onReaderReady", env.epub_events[3][1])
        assert.are.equal("onPageUpdate", env.epub_events[4][1])
        assert.are.equal(12, env.epub_events[4][3])
        assert.are.equal("onPosUpdate", env.epub_events[5][1])
        assert.are.equal(0.75, env.epub_events[5][3])
        assert.are.equal(12, env.epub_events[5][4])
        assert.are.equal("onEndOfBook", env.epub_events[6][1])
        assert.are.equal("onCloseDocument", env.epub_events[7][1])
        assert.are.equal("onSuspend", env.epub_events[8][1])
        assert.are.equal("onResume", env.epub_events[9][1])
    end)

    it("survives UsbAuth errors during init via diag:xpcall without breaking startup", function()
        installMocks({
            usb_auth = {
                scanAndImport = function()
                    error("usb mount unreadable")
                end,
            },
        })
        local MangaAlpha = require("main")
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
        }
        local entries = plugin:_getDiag():getEntries()
        assert.are.equal(1, #entries)
        assert.are.equal("ERROR", entries[1].level)
        assert.are.equal("usb_auth.init", entries[1].tag)
        assert.is_truthy(entries[1].message:find("usb mount unreadable", 1, true))
    end)

    it("degrades gracefully against Day-0 skeletons and missing Wave K-1/K-2/K-3 sibling modules", function()
        installMocks()
        -- Unload mocks for sibling modules so real Day-0 skeletons (or absent modules) are exercised.
        for _i, name in ipairs({
            "launcher", "usb_auth", "http_worker", "api_client", "storage",
            "ui/eink_shell", "reader/native_epub_bridge",
        }) do
            package.preload[name] = nil
            package.loaded[name] = nil
        end

        local MangaAlpha = require("main")
        local fm_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
        }
        -- Fallback shortcut provider spec still enforces enabled_func() == false.
        assert.are.equal(1, #env.registered_providers)
        assert.is_false(env.registered_providers[1].spec.enabled_func())

        -- Lifecycle calls must be completely crash-free on Day-0 skeletons.
        fm_plugin:openBookshelf()
        env.network_connected = true
        fm_plugin:onResume()
        fm_plugin:onNetworkConnected()
        fm_plugin:onCloseWidget()
        fm_plugin:onExit()

        local reader_plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = { document = { file = "/cache/day0.epub" } },
        }
        reader_plugin:onDocSettingsLoad({})
        reader_plugin:onReaderReady({})
        reader_plugin:onPageUpdate(1)
        reader_plugin:onPosUpdate(0.1, 1)
        reader_plugin:onCloseDocument()
        reader_plugin:onSuspend()
    end)

    it("manages lockscreen manga cover lifecycle, crash recovery, consecutive-suspend guard, and cover updates", function()
        local lfs = require("lfs")
        local RealStorage = require("storage")

        local tmp_base = os.tmpname()
        os.remove(tmp_base)
        local tmp_dir = tmp_base .. "_main_lockscreen"
        assert(lfs.mkdir(tmp_dir))

        local function rmTree(p)
            local stat_fn = lfs.symlinkattributes or lfs.attributes
            local attr = stat_fn(p)
            if not attr then
                return
            end
            if attr.mode ~= "directory" then
                os.remove(p)
                return
            end
            for entry in lfs.dir(p) do
                if entry ~= "." and entry ~= ".." then
                    rmTree(p .. "/" .. entry)
                end
            end
            lfs.rmdir(p)
        end

        local function makeReaderSettings(initial)
            local data = {}
            for k, v in pairs(initial or {}) do
                data[k] = v
            end
            return {
                _data = data,
                has = function(_self, key)
                    return data[key] ~= nil
                end,
                readSetting = function(_self, key)
                    return data[key]
                end,
                saveSetting = function(_self, key, val)
                    data[key] = val
                end,
                delSetting = function(_self, key)
                    data[key] = nil
                end,
            }
        end

        local ok_test, test_err = pcall(function()
            local storage_opts = {
                data_dir = tmp_dir .. "/data",
                settings_dir = tmp_dir .. "/settings",
                ffi_util = false,
            }
            assert(RealStorage.ensureZones(storage_opts))

            local jpg1 = "\255\216\255\224\000\016JFIFcover-1"
            local png2 = "\137PNG\r\n\26\n\000\000\000\rIHDRcover-2"
            local webp3 = "RIFF\020\000\000\000WEBPVP8 cover-3"

            -- 1. Crash/power-loss fallback restore inside MangaAlpha:init().
            local host_settings = makeReaderSettings({
                lastfile = "/mnt/onboard/host-novel.epub",
                screensaver_type = "document_cover",
                screensaver_document_cover = "/stale/screensaver_cover.jpg",
                screensaver_cover_prefix = "stale_prefix",
            })
            assert.is_true(RealStorage.saveScreensaverBackup({
                had_type = true,
                screensaver_type = "random_image",
                had_cover = false,
                had_prefix = true,
                screensaver_cover_prefix = "orig_prefix",
            }, storage_opts))

            installMocks()
            local MangaAlpha = require("main")
            local plugin = MangaAlpha:new{
                path = "/plugins/mangaalpha.koplugin",
                ui = {},
                storage = RealStorage,
                storage_opts = storage_opts,
                reader_settings = host_settings,
                device_id = "kobo-test-1",
            }

            -- init() MUST immediately restore host screensaver settings & remove stale backup without touching lastfile.
            assert.are.equal("random_image", host_settings._data.screensaver_type)
            assert.is_nil(host_settings._data.screensaver_document_cover)
            assert.are.equal("orig_prefix", host_settings._data.screensaver_cover_prefix)
            assert.are.equal("/mnt/onboard/host-novel.epub", host_settings._data.lastfile)
            assert.is_nil(RealStorage.loadScreensaverBackup(storage_opts))

            -- 2. Device pref defaults (nil -> true) and explicit false override.
            assert.is_true(plugin:isLockscreenCoverEnabled())
            assert.is_true(plugin:isKeepWifiAliveEnabled())
            local cfg = RealStorage.loadConfig(storage_opts)
            local node = RealStorage.ensureDeviceNode(cfg, "kobo-test-1", {})
            node.device_prefs.lockscreen_manga_cover = false
            node.device_prefs.keep_wifi_alive = false
            assert.is_true(RealStorage.saveConfig(cfg, storage_opts))
            assert.is_false(plugin:isLockscreenCoverEnabled())
            assert.is_false(plugin:isKeepWifiAliveEnabled())

            node.device_prefs.lockscreen_manga_cover = true
            node.device_prefs.keep_wifi_alive = true
            assert.is_true(RealStorage.saveConfig(cfg, storage_opts))
            assert.is_true(plugin:isLockscreenCoverEnabled())
            assert.is_true(plugin:isKeepWifiAliveEnabled())

            -- 3. updateActiveScreensaverCover: bytes, file_path, local cache, async book download & series fallback.
            local saved_p1, saved_ext1 = plugin:updateActiveScreensaverCover({ bytes = jpg1 })
            assert.are.equal("jpg", saved_ext1)
            assert.are.equal(RealStorage.getScreensaverCoverPath("jpg", storage_opts), saved_p1)

            local local_src = tmp_dir .. "/from_file.png"
            local fh_src = assert(io.open(local_src, "wb"))
            fh_src:write(png2)
            fh_src:close()
            local saved_p2, saved_ext2 = plugin:updateActiveScreensaverCover({ file_path = local_src })
            assert.are.equal("png", saved_ext2)
            assert.are.equal(RealStorage.getScreensaverCoverPath("png", storage_opts), saved_p2)

            -- Local book cover cache hit.
            local cached_book_cover = RealStorage.getCoverCachePath("book", "bk-cached", storage_opts)
            local fh_bk = assert(io.open(cached_book_cover, "wb"))
            fh_bk:write(webp3)
            fh_bk:close()
            local saved_p3, saved_ext3 = plugin:updateActiveScreensaverCover({ book_id = "bk-cached" })
            assert.are.equal("webp", saved_ext3)
            assert.are.equal(RealStorage.getScreensaverCoverPath("webp", storage_opts), saved_p3)

            -- Async book thumbnail miss -> falls back to series thumbnail on 404.
            local async_reqs = {}
            local fake_pool = {
                enqueue = function(_self, req, cb)
                    async_reqs[#async_reqs + 1] = req
                    if req.url:find("/api/v1/books/bk-miss/thumbnail?placeholder=0", 1, true) then
                        cb({ ok = false, status = 404, body = "" })
                    elseif req.url:find("/api/v1/series/ser-fb/thumbnail?placeholder=0", 1, true) then
                        cb({ ok = true, status = 200, body = jpg1 })
                    end
                end,
            }
            local fake_client = {
                server_url = "https://manga.example.com",
                api_key = "fk115_demo_01",
                device_id = "kobo-test-1",
                insecure_tls = true,
                pool = fake_pool,
            }
            plugin:updateActiveScreensaverCover({
                book_id = "bk-miss",
                series_id = "ser-fb",
                api_client = fake_client,
                pool = fake_pool,
            })
            assert.are.equal(2, #async_reqs)
            assert.are.equal("https://manga.example.com/api/v1/books/bk-miss/thumbnail?placeholder=0", async_reqs[1].url)
            assert.are.equal("prefetch", async_reqs[1].lane)
            assert.are.equal("https://manga.example.com/api/v1/series/ser-fb/thumbnail?placeholder=0", async_reqs[2].url)
            assert.are.equal(RealStorage.getScreensaverCoverPath("jpg", storage_opts),
                RealStorage.findActiveScreensaverCover(storage_opts))

            -- 4. Inactive plugin stack MUST NOT hijack host screensaver on onSuspend.
            assert.is_false(plugin:isPluginStackActive())
            assert.is_nil(plugin:onSuspend())
            assert.are.equal("random_image", host_settings._data.screensaver_type)
            assert.is_nil(host_settings._data.screensaver_document_cover)

            -- 5. Active shell -> updateActiveScreensaverCover immediately applies cover (before Suspend, since
            -- real KOReader runs Screensaver:setup/show before emitting Suspend); onSuspend stays idempotent and
            -- consecutive suspends preserve original host backup.
            local shell_events = {}
            local mock_shell = {
                _closed = false,
                device_id = "kobo-test-1",
                onSuspend = function()
                    shell_events[#shell_events + 1] = "suspend"
                end,
                onResume = function()
                    shell_events[#shell_events + 1] = "resume"
                end,
            }
            plugin._active_shell = mock_shell
            assert.is_true(plugin:isPluginStackActive())

            assert.is_nil(plugin:onSuspend())
            assert.are.equal("document_cover", host_settings._data.screensaver_type)
            assert.are.equal(RealStorage.getScreensaverCoverPath("jpg", storage_opts),
                host_settings._data.screensaver_document_cover)
            assert.are.equal("/mnt/onboard/host-novel.epub", host_settings._data.lastfile)
            assert.are.same({ "suspend" }, shell_events)

            -- Change active cover while plugin stack is active: MUST apply immediately even before onSuspend,
            -- and backup MUST retain original host "random_image", NOT "document_cover"!
            plugin:updateActiveScreensaverCover({ bytes = png2 })
            assert.are.equal("document_cover", host_settings._data.screensaver_type)
            assert.are.equal(RealStorage.getScreensaverCoverPath("png", storage_opts),
                host_settings._data.screensaver_document_cover)
            assert.is_nil(plugin:onSuspend())
            local bk_mid = RealStorage.loadScreensaverBackup(storage_opts)
            assert.are.equal("random_image", bk_mid.screensaver_type)
            assert.is_false(bk_mid.had_cover)

            -- 6. onResume while plugin stack is active keeps lockscreen cover armed for next sleep
            -- (KOReader runs Screensaver:setup/show BEFORE emitting Suspend) and forwards onResume to shell.
            assert.is_nil(plugin:onResume())
            assert.are.equal("document_cover", host_settings._data.screensaver_type)
            assert.are.equal(RealStorage.getScreensaverCoverPath("png", storage_opts),
                host_settings._data.screensaver_document_cover)
            assert.is_table(RealStorage.loadScreensaverBackup(storage_opts))
            assert.are.same({ "suspend", "suspend", "resume" }, shell_events)

            -- 7. onShellClosed clears _active_shell and restores host screensaver settings atomically.
            plugin:onShellClosed(mock_shell)
            assert.is_nil(plugin._active_shell)
            assert.is_false(plugin:isPluginStackActive())
            assert.are.equal("random_image", host_settings._data.screensaver_type)
            assert.is_nil(host_settings._data.screensaver_document_cover)
            assert.are.equal("orig_prefix", host_settings._data.screensaver_cover_prefix)
            assert.is_nil(RealStorage.loadScreensaverBackup(storage_opts))

            -- 7b. onResume when plugin stack is INACTIVE still acts as safety-net restore.
            assert.is_true(RealStorage.saveScreensaverBackup({
                had_type = true,
                screensaver_type = "random_image",
                had_cover = false,
                had_prefix = true,
                screensaver_cover_prefix = "orig_prefix",
            }, storage_opts))
            host_settings:saveSetting("screensaver_type", "document_cover")
            host_settings:saveSetting("screensaver_document_cover", RealStorage.getScreensaverCoverPath("png", storage_opts))
            assert.is_nil(plugin:onResume())
            assert.are.equal("random_image", host_settings._data.screensaver_type)
            assert.is_nil(host_settings._data.screensaver_document_cover)
            assert.is_nil(RealStorage.loadScreensaverBackup(storage_opts))

            -- 8. Active online EPUB ReaderUI session also counts as active plugin stack (while local book does NOT).
            local epub_plugin = MangaAlpha:new{
                path = "/plugins/mangaalpha.koplugin",
                ui = { document = { file = "/cache/epub_temp/b1.epub" } },
                storage = RealStorage,
                storage_opts = storage_opts,
                reader_settings = host_settings,
                device_id = "kobo-test-1",
                native_epub_bridge = {
                    getActiveSession = function()
                        return { epub_path = "/cache/epub_temp/b1.epub", closing = false }
                    end,
                },
            }
            assert.is_true(epub_plugin:isPluginStackActive())

            local local_doc_plugin = MangaAlpha:new{
                path = "/plugins/mangaalpha.koplugin",
                ui = { document = { file = "/mnt/onboard/other-local.epub" } },
                storage = RealStorage,
                storage_opts = storage_opts,
                reader_settings = host_settings,
                device_id = "kobo-test-1",
                native_epub_bridge = {
                    getActiveSession = function()
                        return { epub_path = "/cache/epub_temp/b1.epub", closing = false }
                    end,
                },
            }
            assert.is_false(local_doc_plugin:isPluginStackActive())

            -- 9. onCloseWidget restores backup without calling HttpWorker.closeAll().
            plugin._active_shell = mock_shell
            assert.is_nil(plugin:onSuspend())
            assert.are.equal("document_cover", host_settings._data.screensaver_type)
            plugin:onCloseWidget()
            assert.are.equal("random_image", host_settings._data.screensaver_type)
            assert.is_nil(host_settings._data.screensaver_document_cover)
            assert.are.equal(0, env.http_close_all_count)
        end)

        rmTree(tmp_dir)
        assert.is_true(ok_test, tostring(test_err))
    end)

    it("reuses active EinkShell instance on repeated openBookshelf calls until closed", function()
        installMocks()
        local MangaAlpha = require("main")
        local created = 0
        local plugin = MangaAlpha:new{
            path = "/plugins/mangaalpha.koplugin",
            ui = {},
            shell_factory = function()
                created = created + 1
                return { id = created, _closed = false }
            end,
        }

        local first = plugin:openBookshelf()
        local second = plugin:openBookshelf()
        assert.are.equal(1, created)
        assert.are.equal(first, second)
        assert.are.equal(1, #env.shown_widgets)

        -- Once marked closed, openBookshelf creates a fresh shell instance.
        first._closed = true
        local third = plugin:openBookshelf()
        assert.are.equal(2, created)
        assert.are.equal(2, third.id)
        assert.are.equal(2, #env.shown_widgets)
    end)
end)
