-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Offline contract & anti-mock verification for the extended E2E driver
-- (scripts/e2e/run_koreader_e2e.lua) and synthetic test server
-- (scripts/e2e/synthetic_ma_server.py): night-mode anti-double-invert & cover
-- compensation, external remote-control events, eink_offload_v1 / koreader.*
-- capability perception, and local HTTP proxy tunnel health probe.

local function readWholeFile(path)
    local fh = assert(io.open(path, "rb"), "failed to open file: " .. tostring(path))
    local data = fh:read("*a")
    fh:close()
    return data
end

local function countLines(text)
    local n = 0
    for _line in (text .. "\n"):gmatch("(.-)\n") do
        n = n + 1
    end
    if text:sub(-1) == "\n" then
        n = n - 1
    end
    return n
end

describe("E2E Driver & Synthetic Server Contract Guards", function()
    describe("scripts/e2e/run_koreader_e2e.lua invariants", function()
        local driver_path = "scripts/e2e/run_koreader_e2e.lua"
        local src = readWholeFile(driver_path)

        it("compiles cleanly under LuaJIT 2.1 (<= 60 upvalues) and stays within the 1,750-line cap", function()
            local chunk, load_err = loadfile(driver_path)
            assert.is_function(chunk, tostring(load_err))
            local line_count = countLines(src)
            assert.is_true(line_count <= 1750, "run_koreader_e2e.lua exceeded 1750 lines: " .. tostring(line_count))
        end)

        it("enforces zero-mock hard law (never requires source plugin modules or overrides package.preload)", function()
            assert.is_nil(src:find("package.preload[", 1, true))
            assert.is_nil(src:find('require("api_client")', 1, true))
            assert.is_nil(src:find('require("http_worker")', 1, true))
            assert.is_nil(src:find('require("ui/eink_shell")', 1, true))
            assert.is_nil(src:find('require("ui.theme")', 1, true))
            assert.is_nil(src:find('require("reader/stream_reader")', 1, true))
            assert.is_nil(src:find('require("remote_control")', 1, true))
            assert.is_nil(src:find('require("net/proxy_tunnel")', 1, true))
        end)

        it("wires all four live checks, groundtruth flags, and cleanup restorations", function()
            local required_symbols = {
                "function H.verifyNightModeAndMediaInvert",
                "function H.verifyReaderNightModePreserveStash",
                "function H.verifyRemoteControlEvents",
                "function H.verifyServerOffloadAndCloudSync",
                "function H.verifyProxyTunnelLive",
                "MA_E2E_PROXY_URL",
                "night_mode_checked",
                "remote_control_checked",
                "server_capabilities",
                "offload_live_verified",
                "koreader_cloud_sync_verified",
                "proxy_tunnel_e2e_ok",
                "07b_bookshelf_night.png",
                'Event:new("GotoViewRel", "0")',
                'Event:new("GotoViewRel", 1)',
                'Event:new("GotoViewRel", -1)',
                'Event:new("FullRefresh")',
                'api_client:setProxyConfig({ mode = "off" })',
            }
            for i = 1, #required_symbols do
                local sym = required_symbols[i]
                assert.is_truthy(src:find(sym, 1, true), "missing expected E2E driver symbol: " .. sym)
            end
        end)
    end)

    describe("scripts/e2e/synthetic_ma_server.py contract alignment", function()
        local srv_src = readWholeFile("scripts/e2e/synthetic_ma_server.py")

        it("exposes backward-compatible --offload-mode flag, /health service fingerprint, and X-MA-* headers", function()
            local required_tokens = {
                "--offload-mode",
                'default="disabled"',
                '"service": "mangaalpha"',
                '"koreader_settings": True',
                '"eink_offload_v1"',
                "X-MA-Applied-Ops",
                "X-MA-Orig-Size",
                "X-MA-Out-Size",
                "X-MA-Offload-Preset",
                "X-MA-Crop-Rect",
            }
            for i = 1, #required_tokens do
                local tok = required_tokens[i]
                assert.is_truthy(srv_src:find(tok, 1, true), "missing synthetic server token: " .. tok)
            end
        end)

        it("aligns synthetic offload headers and /health payload with plugin OffloadClient and ProxyTunnel", function()
            local OffloadClient = require("reader.offload_client")
            local ProxyTunnel = require("net.proxy_tunnel")

            local parsed = OffloadClient.parseResponseHeaders({
                ["X-MA-Applied-Ops"] = "cropped,filtered,fitted,dithered",
                ["X-MA-Orig-Size"] = "800x1200",
                ["X-MA-Out-Size"] = "1237x1872",
                ["X-MA-Offload-Preset"] = "crisp_bw",
                ["X-MA-Crop-Rect"] = "10,10,780,1180",
            })
            assert.is_true(parsed.applied_ops.cropped)
            assert.is_true(parsed.applied_ops.filtered)
            assert.is_true(parsed.applied_ops.fitted)
            assert.is_true(parsed.applied_ops.dithered)
            assert.is_false(parsed.applied_ops.rotated)
            assert.are.equal("crisp_bw", parsed.offload_preset)
            assert.is_false(parsed.offload_fallback)
            assert.are.same({ w = 800, h = 1200 }, parsed.orig_size)
            assert.are.same({ w = 1237, h = 1872 }, parsed.out_size)

            local ok_h, detail_h = ProxyTunnel.evaluateHealthResponse({
                ok = true,
                status = 200,
                body = '{"status":"ok","service":"mangaalpha","upgrading":false,"synthetic":true}',
            })
            assert.is_true(ok_h)
            assert.are.equal("mangaalpha", detail_h.service)
        end)
    end)
end)
