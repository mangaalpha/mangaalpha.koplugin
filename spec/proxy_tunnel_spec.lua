-- Comprehensive unit & loopback TCP integration tests for net/proxy_tunnel.lua,
-- net/http_transport.lua proxy isolation, http_worker.Pool proxy state machine,
-- storage.lua / usb_auth.lua proxy persistence, and diag_logger.lua proxy redaction.

local socket = require("socket")
local lfs = require("lfs")
local ProxyTunnel = require("net.proxy_tunnel")
local HttpTransport = require("net.http_transport")
local HttpWorker = require("http_worker")
local Storage = require("storage")
local UsbAuth = require("usb_auth")
local DiagLogger = require("diag_logger")

local tmp_seq = 0
local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "pt") .. "_" .. tostring(tmp_seq)
    assert(lfs.mkdir(dir))
    return dir
end

local function removeTree(path)
    local attr = lfs.attributes(path)
    if not attr then return end
    if attr.mode ~= "directory" then os.remove(path); return end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then removeTree(path .. "/" .. entry) end
    end
    lfs.rmdir(path)
end

local function readFile(path)
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local data = fh:read("*a")
    fh:close()
    return data
end

local function writeFile(path, content)
    local fh = assert(io.open(path, "wb"))
    assert(fh:write(content))
    assert(fh:close())
end

local function runWithLoopbackProxy(server_fn, client_fn)
    local posix = assert(HttpTransport.Posix.load(), "POSIX FFI required for loopback tests")
    local srv = assert(socket.bind("127.0.0.1", 0))
    local port = select(2, srv:getsockname())
    srv:settimeout(5)
    local log_path = os.tmpname()
    local pid = posix.fork()
    assert(pid >= 0, "fork failed")
    if pid == 0 then
        local ok_s, captured = pcall(function()
            local cli, err = srv:accept()
            if not cli then return "ACCEPT_ERR:" .. tostring(err) end
            cli:settimeout(5)
            local out = server_fn(cli)
            pcall(cli.close, cli)
            return out or ""
        end)
        pcall(srv.close, srv)
        writeFile(log_path, ok_s and tostring(captured) or ("SERVER_ERR:" .. tostring(captured)))
        posix.exitImmediate(0)
    end
    pcall(srv.close, srv)
    local ok_c, client_res = pcall(client_fn, port)
    posix.waitpidBlocking(pid)
    local transcript = readFile(log_path) or ""
    os.remove(log_path)
    assert(ok_c, tostring(client_res))
    return client_res, transcript
end

local function makePassthroughSslMock()
    local state = { calls = {} }
    return {
        wrap = function(raw_sock, params)
            local rec = { params = params, sni = nil, handshaked = false }
            state.calls[#state.calls + 1] = rec
            local wrapper = { sock = raw_sock }
            function wrapper:sni(host) rec.sni = host; return true end
            function wrapper:dohandshake() rec.handshaked = true; return true end
            local methods = {
                "settimeout", "send", "receive", "close", "shutdown",
                "setoption", "getfd", "dirty", "getstats", "setstats",
            }
            for _i, m in ipairs(methods) do
                wrapper[m] = function(self, ...) return self.sock[m](self.sock, ...) end
            end
            return wrapper
        end,
    }, state
end

local function recvExact(cli, n)
    local data = ""
    while #data < n do
        local chunk, err, partial = cli:receive(n - #data)
        local got = chunk or partial
        if got and #got > 0 then data = data .. got else return nil, err end
    end
    return data
end

local function readHttpHead(cli)
    local lines = {}
    while true do
        local line, err = cli:receive("*l")
        if not line then return nil, err end
        if line == "" then break end
        lines[#lines + 1] = line
    end
    return lines
end

describe("ProxyTunnel.parseConfig & constants", function()
    it("exposes locked threshold constants and parses HTTP/SOCKS5/SOCKS5H/IPv6/credentials", function()
        assert.are.equal(2.5, ProxyTunnel.PROXY_AUTO_PROBE_TIMEOUT_SEC)
        assert.are.equal(60, ProxyTunnel.PROXY_AUTO_PROBE_TTL_SEC)
        assert.are.equal(5, ProxyTunnel.PROXY_HANDSHAKE_TIMEOUT_SEC)
        assert.are.same({ off = true, auto = true, always = true }, ProxyTunnel.MODES)

        local c1, e1 = ProxyTunnel.parseConfig("http://127.0.0.1:8080")
        assert.is_nil(e1)
        assert.are.same({ scheme = "http", host = "127.0.0.1", port = 8080 }, c1)

        local c2, e2 = ProxyTunnel.parseConfig("HTTP://proxy.example.com")
        assert.is_nil(e2)
        assert.are.same({ scheme = "http", host = "proxy.example.com", port = 8080 }, c2)

        local c3, e3 = ProxyTunnel.parseConfig("socks5://[::1]:1080")
        assert.is_nil(e3)
        assert.are.same({ scheme = "socks5", host = "::1", port = 1080 }, c3)

        local c4, e4 = ProxyTunnel.parseConfig("socks5h://u%3A1:p%40ss%202@proxy.example.com")
        assert.is_nil(e4)
        assert.are.equal("socks5h", c4.scheme)
        assert.are.equal("proxy.example.com", c4.host)
        assert.are.equal(1080, c4.port)
        assert.are.equal("u:1", c4.username)
        assert.are.equal("p@ss 2", c4.password)

        -- Standalone proxy_username/proxy_password override or fill missing URL credentials.
        local c5, e5 = ProxyTunnel.parseConfig({
            proxy = "socks5://old:oldpass@127.0.0.1:1081",
            proxy_username = "newuser",
            proxy_password = "new@pass",
            proxy_mode = "auto",
        })
        assert.is_nil(e5)
        assert.are.equal("newuser", c5.username)
        assert.are.equal("new@pass", c5.password)
        assert.are.equal("auto", c5.mode)

        local c6, e6 = ProxyTunnel.parseConfig({
            proxy_url = "http://127.0.0.1:3128/",
            proxy_username = "alice",
            proxy_password = "secret",
        })
        assert.is_nil(e6)
        assert.are.equal("alice", c6.username)
        assert.are.equal("secret", c6.password)

        -- Empty/nil returns nil, nil (unconfigured).
        local c_nil, e_nil = ProxyTunnel.parseConfig("")
        assert.is_nil(c_nil)
        assert.is_nil(e_nil)
    end)

    it("rejects illegal schemes, CRLF injection, invalid ports, and unbracketed IPv6", function()
        local bad_cases = {
            "ftp://127.0.0.1:21",
            "https://127.0.0.1:443",
            "socks4://127.0.0.1:1080",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
            "http://127.0.0.1:abc",
            "http://127.0.0.1:8080\r\nX-Injected: 1",
            "http://user%0d%0a:pass@127.0.0.1:8080",
            "socks5://::1:1080",
            "http://127.0.0.1:8080/path?x=1",
            { proxy_url = "http://127.0.0.1:8080", proxy_password = "bad\npass" },
            { proxy_url = "http://127.0.0.1:8080", proxy_username = "bad\ruser" },
            12345,
        }
        for i = 1, #bad_cases do
            local cfg, err = ProxyTunnel.parseConfig(bad_cases[i])
            assert.is_nil(cfg, "expected rejection for case #" .. tostring(i))
            assert.is_string(err, "expected error message for case #" .. tostring(i))
        end
    end)
end)

describe("Real loopback TCP proxy transport (HTTP / CONNECT+TLS / SOCKS5)", function()
    it("routes plaintext HTTP requests via HTTP proxy with absolute URI, Basic auth, and zero forbidden headers", function()
        local res, transcript = runWithLoopbackProxy(function(cli)
            local lines = assert(readHttpHead(cli))
            cli:send("HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nplain-proxied")
            return table.concat(lines, "\n")
        end, function(port)
            return HttpTransport.requestSync({
                url = "http://u:p@target.example.test:8080/api/v1/books?page=2#frag",
                method = "GET",
                headers = {
                    ["X-API-Key"] = "fk115_test_01",
                    ["Origin"] = "http://evil.example",
                    ["Referer"] = "http://evil.example/ref",
                    ["Sec-Fetch-Site"] = "cross-site",
                },
                proxy = "http://alice:pass123@127.0.0.1:" .. tostring(port),
                block_timeout = 3,
                total_timeout = 5,
            })
        end)

        assert.is_true(res.ok)
        assert.are.equal(200, res.status)
        assert.are.equal("plain-proxied", res.body)
        -- Absolute URI with userinfo and fragment stripped.
        assert.is_truthy(transcript:find("GET http://target.example.test:8080/api/v1/books?page=2 HTTP/1.1", 1, true))
        -- Base64("alice:pass123") == "YWxpY2U6cGFzczEyMw=="
        assert.is_truthy(transcript:lower():find("proxy-authorization: basic ywxpy2u6cgfzczeymw==", 1, true))
        assert.is_nil(transcript:lower():find("\norigin:", 1, true))
        assert.is_nil(transcript:lower():find("\nreferer:", 1, true))
        assert.is_nil(transcript:lower():find("\nsec-fetch-site:", 1, true))
    end)

    it("establishes HTTP CONNECT tunnel + in-place TLS with peer verify/CA/SNI and hides Proxy-Authorization from origin", function()
        local ssl_mock, ssl_state = makePassthroughSslMock()
        local res, transcript = runWithLoopbackProxy(function(cli)
            local connect_lines = assert(readHttpHead(cli))
            cli:send("HTTP/1.1 200 Connection Established\r\nX-Proxy-Agent: test\r\n\r\n")
            local inner_lines = assert(readHttpHead(cli))
            cli:send("HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\nconnect-tls-ok!")
            return "CONNECT:\n" .. table.concat(connect_lines, "\n")
                .. "\nINNER:\n" .. table.concat(inner_lines, "\n")
        end, function(port)
            return HttpTransport.requestSync({
                url = "https://secure.example.test:8443/v1/ping",
                method = "GET",
                headers = { ["Origin"] = "https://blocked.example", ["Accept"] = "application/json" },
                proxy = "http://alice:pass123@127.0.0.1:" .. tostring(port),
                custom_cafile = "/tmp/test-ca-bundle.pem",
                _ssl = ssl_mock,
                block_timeout = 3,
                total_timeout = 5,
            })
        end)

        assert.is_true(res.ok)
        assert.are.equal("connect-tls-ok!", res.body)
        assert.are.equal(1, #ssl_state.calls)
        assert.are.equal("peer", ssl_state.calls[1].params.verify)
        assert.are.equal("/tmp/test-ca-bundle.pem", ssl_state.calls[1].params.cafile)
        assert.are.equal("secure.example.test", ssl_state.calls[1].sni)
        assert.is_true(ssl_state.calls[1].handshaked)

        local connect_part, inner_part = transcript:match("^CONNECT:\n(.*)\nINNER:\n(.*)$")
        assert.is_truthy(connect_part)
        assert.is_truthy(inner_part)
        assert.is_truthy(connect_part:find("CONNECT secure.example.test:8443 HTTP/1.1", 1, true))
        assert.is_truthy(connect_part:find("Host: secure.example.test:8443", 1, true))
        assert.is_truthy(connect_part:find("Proxy-Authorization: Basic YWxpY2U6cGFzczEyMw==", 1, true))
        assert.is_nil(connect_part:lower():find("origin:", 1, true))
        assert.is_nil(connect_part:lower():find("referer:", 1, true))
        assert.is_nil(connect_part:lower():find("sec-fetch-site:", 1, true))
        -- Origin request inside tunnel must NOT contain Proxy-Authorization.
        assert.is_truthy(inner_part:find("GET /v1/ping HTTP/1.1", 1, true))
        assert.is_nil(inner_part:lower():find("proxy-authorization", 1, true))
    end)

    it("rejects HTTP CONNECT 407 and oversized response headers while closing socket", function()
        local res_407 = runWithLoopbackProxy(function(cli)
            assert(readHttpHead(cli))
            cli:send("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n")
            return "407"
        end, function(port)
            return HttpTransport.requestSync({
                url = "https://secure.example.test/api",
                proxy = "http://127.0.0.1:" .. tostring(port),
                _ssl = makePassthroughSslMock(),
                block_timeout = 3,
                total_timeout = 5,
            })
        end)
        assert.is_false(res_407.ok)
        assert.is_truthy(tostring(res_407.error):find("407", 1, true))

        local res_big = runWithLoopbackProxy(function(cli)
            assert(readHttpHead(cli))
            local hdrs = { "HTTP/1.1 200 Connection Established" }
            for i = 1, 70 do
                hdrs[#hdrs + 1] = "X-Pad-" .. tostring(i) .. ": value"
            end
            hdrs[#hdrs + 1] = ""
            hdrs[#hdrs + 1] = ""
            cli:send(table.concat(hdrs, "\r\n"))
            return "big"
        end, function(port)
            return HttpTransport.requestSync({
                url = "https://secure.example.test/api",
                proxy = "http://127.0.0.1:" .. tostring(port),
                _ssl = makePassthroughSslMock(),
                block_timeout = 3,
                total_timeout = 5,
            })
        end)
        assert.is_false(res_big.ok)
        assert.is_truthy(tostring(res_big.error):find("limit", 1, true))
    end)

    it("completes SOCKS5 no-auth handshake with mandatory ATYP=0x03 remote DNS for domain targets", function()
        local res, transcript = runWithLoopbackProxy(function(cli)
            local greet = assert(recvExact(cli, 3))
            cli:send("\005\000")
            local hdr = assert(recvExact(cli, 4))
            local atyp = hdr:byte(4)
            local dlen = assert(recvExact(cli, 1)):byte(1)
            local domain = assert(recvExact(cli, dlen))
            local port_b = assert(recvExact(cli, 2))
            local dport = port_b:byte(1) * 256 + port_b:byte(2)
            cli:send("\005\000\000\001\127\000\000\001\004\056")
            local http_lines = assert(readHttpHead(cli))
            cli:send("HTTP/1.1 200 OK\r\nContent-Length: 12\r\nConnection: close\r\n\r\nsocks5-noath")
            return string.format(
                "GREET=%02x%02x%02x|CMD=%02x|ATYP=%02x|DOM=%s|PORT=%d|REQ=%s",
                greet:byte(1), greet:byte(2), greet:byte(3),
                hdr:byte(2), atyp, domain, dport, http_lines[1]
            )
        end, function(port)
            return HttpTransport.requestSync({
                url = "http://manga.remote.test/opds/v1.2",
                proxy = "socks5://127.0.0.1:" .. tostring(port),
                block_timeout = 3,
                total_timeout = 5,
            })
        end)

        assert.is_true(res.ok)
        assert.are.equal("socks5-noath", res.body)
        assert.is_truthy(transcript:find("GREET=050100", 1, true))
        assert.is_truthy(transcript:find("CMD=01", 1, true))
        assert.is_truthy(transcript:find("ATYP=03", 1, true))
        assert.is_truthy(transcript:find("DOM=manga.remote.test", 1, true))
        assert.is_truthy(transcript:find("PORT=80", 1, true))
        assert.is_truthy(transcript:find("REQ=GET /opds/v1.2 HTTP/1.1", 1, true))
    end)

    it("completes SOCKS5H RFC 1929 user/pass auth, domain BND drain, and insecure_tls over tunnel", function()
        local ssl_mock, ssl_state = makePassthroughSslMock()
        local res, transcript = runWithLoopbackProxy(function(cli)
            local greet = assert(recvExact(cli, 4))
            cli:send("\005\002")
            local sub_hdr = assert(recvExact(cli, 2))
            local u = assert(recvExact(cli, sub_hdr:byte(2)))
            local plen = assert(recvExact(cli, 1)):byte(1)
            local p = assert(recvExact(cli, plen))
            cli:send("\001\000")
            local hdr = assert(recvExact(cli, 4))
            local dlen = assert(recvExact(cli, 1)):byte(1)
            local domain = assert(recvExact(cli, dlen))
            local port_b = assert(recvExact(cli, 2))
            local dport = port_b:byte(1) * 256 + port_b:byte(2)
            -- Reply using BND.ATYP=0x03 (domain) to verify full variable-length drain.
            local bnd_dom = "bnd.local"
            cli:send(string.char(5, 0, 0, 3, #bnd_dom) .. bnd_dom .. "\000\080")
            local http_lines = assert(readHttpHead(cli))
            cli:send("HTTP/1.1 200 OK\r\nContent-Length: 14\r\nConnection: close\r\n\r\nsocks5-auth-ok")
            return string.format(
                "GREET=%02x%02x%02x%02x|AUTH=%s:%s|ATYP=%02x|DOM=%s|PORT=%d|REQ=%s",
                greet:byte(1), greet:byte(2), greet:byte(3), greet:byte(4),
                u, p, hdr:byte(4), domain, dport, http_lines[1]
            )
        end, function(port)
            return HttpTransport.requestSync({
                url = "https://manga.remote.test:8443/api/v1/series",
                proxy = "socks5h://bob:p%40ss123@127.0.0.1:" .. tostring(port),
                insecure_tls = true,
                _ssl = ssl_mock,
                block_timeout = 3,
                total_timeout = 5,
            })
        end)

        assert.is_true(res.ok)
        assert.are.equal("socks5-auth-ok", res.body)
        assert.are.equal(1, #ssl_state.calls)
        assert.are.equal("none", ssl_state.calls[1].params.verify)
        assert.is_nil(ssl_state.calls[1].params.cafile)
        assert.are.equal("manga.remote.test", ssl_state.calls[1].sni)
        assert.is_truthy(transcript:find("GREET=05020002", 1, true))
        assert.is_truthy(transcript:find("AUTH=bob:p@ss123", 1, true))
        assert.is_truthy(transcript:find("ATYP=03", 1, true))
        assert.is_truthy(transcript:find("DOM=manga.remote.test", 1, true))
        assert.is_truthy(transcript:find("PORT=8443", 1, true))
    end)

    it("encodes SOCKS5 IPv4/IPv6 ATYP correctly and closes socket on auth/CONNECT failure", function()
        -- Verify IPv4 (0x01) and IPv6 (0x04) wire packets and FD close on failure via mock socket.
        local function runMockSocks5(target_url, reply_stream)
            local sent_buf = {}
            local closed = false
            local read_pos = 1
            local mock_sock_mod = {
                tcp = function()
                    return {
                        settimeout = function() return 1 end,
                        connect = function() return 1 end,
                        send = function(_s, data, i, j)
                            local slice = data:sub(i or 1, j or #data)
                            sent_buf[#sent_buf + 1] = slice
                            return (i or 1) + #slice - 1
                        end,
                        receive = function(_s, n)
                            if read_pos + n - 1 > #reply_stream then return nil, "closed" end
                            local chunk = reply_stream:sub(read_pos, read_pos + n - 1)
                            read_pos = read_pos + n
                            return chunk
                        end,
                        close = function() closed = true; return 1 end,
                    }
                end,
            }
            local tr = assert(ProxyTunnel.prepareTransport(
                "socks5://user:pass@127.0.0.1:1080", target_url, {}, { socket_mod = mock_sock_mod }, 3, 5
            ))
            local conn = assert(tr.create())
            local ok, err = conn:connect(nil, nil)
            return ok, err, table.concat(sent_buf), closed
        end

        -- Auth rejected -> closed == true
        local ok_auth, err_auth, wire_auth, closed_auth = runMockSocks5(
            "http://192.168.1.10:8080/x",
            "\005\002\001\001"
        )
        assert.is_nil(ok_auth)
        assert.is_truthy(err_auth:find("authentication rejected", 1, true))
        assert.is_truthy(wire_auth:find("\001\004user\004pass", 1, true))
        assert.is_true(closed_auth)

        -- IPv4 literal -> ATYP=0x01 + 4 bytes; REP=0x05 -> closed == true
        local ok_v4, err_v4, wire_v4, closed_v4 = runMockSocks5(
            "http://192.168.1.10:8080/x",
            "\005\000\005\005\000\001"
        )
        assert.is_nil(ok_v4)
        assert.is_truthy(err_v4:find("connection refused", 1, true))
        assert.is_true(closed_v4)
        assert.is_truthy(wire_v4:find("\005\001\000\001\192\168\001\010\031\144", 1, true))

        -- IPv6 literal [::1]:8080 -> ATYP=0x04 + 16 bytes; succeeds cleanly
        local ok_v6, err_v6, wire_v6 = runMockSocks5(
            "http://[::1]:8080/x",
            "\005\000\005\000\000\004" .. string.rep("\000", 15) .. "\001\000\080"
        )
        assert.are.equal(1, ok_v6)
        assert.is_nil(err_v6)
        local expected_v6 = "\005\001\000\004" .. string.rep("\000", 15) .. "\001\031\144"
        assert.is_truthy(wire_v6:find(expected_v6, 1, true))
    end)
end)

describe("HttpTransport global socket.http.PROXY isolation", function()
    it("clears deps.http_mod.PROXY during requestSync and unconditionally restores it on success and error", function()
        local reset_calls = 0
        local fake_socketutil = {
            set_timeout = function() end,
            reset_timeout = function() reset_calls = reset_calls + 1 end,
        }
        local seen_proxy_inside = "unset"
        local fake_http = {
            PROXY = "http://host-global-proxy.invalid:3128",
            request = function(req)
                seen_proxy_inside = req._http_ref.PROXY
                req.sink("ok")
                req.sink(nil)
                return 1, 200, {}
            end,
        }
        -- Pass reference through request wrapper to inspect live table field during execution.
        local orig_req = fake_http.request
        fake_http.request = function(req)
            req._http_ref = fake_http
            return orig_req(req)
        end

        local res = HttpTransport.requestSync({
            url = "http://127.0.0.1:25600/health",
            _http = fake_http,
            _socketutil = fake_socketutil,
        })
        assert.is_true(res.ok)
        assert.is_nil(seen_proxy_inside)
        assert.are.equal("http://host-global-proxy.invalid:3128", fake_http.PROXY)
        assert.are.equal(1, reset_calls)

        local err_http = { PROXY = "http://host-global-proxy.invalid:3128" }
        local seen_on_err = "unset"
        err_http.request = function()
            seen_on_err = err_http.PROXY
            error("boom")
        end
        local err_res = HttpTransport.requestSync({
            url = "http://127.0.0.1:25600/health",
            _http = err_http,
            _socketutil = fake_socketutil,
        })
        assert.is_false(err_res.ok)
        assert.is_nil(seen_on_err)
        assert.are.equal("http://host-global-proxy.invalid:3128", err_http.PROXY)
        assert.are.equal(2, reset_calls)
    end)
end)

describe("ProxyTunnel.probeDirectHealth", function()
    it("strips all credentials/CSRF headers, verifies service=mangaalpha, and rejects Captive Portal HTML", function()
        local captured_req = nil
        local function runProbeWith(mock_res)
            captured_req = nil
            return ProxyTunnel.probeDirectHealth("https://manga.example.com/", {
                headers = {
                    ["X-API-Key"] = "fk115_secret_01",
                    ["Authorization"] = "Bearer jwt",
                    ["Cookie"] = "sid=abc",
                    ["Origin"] = "https://manga.example.com",
                    ["Referer"] = "https://manga.example.com/books",
                    ["Sec-Fetch-Site"] = "same-origin",
                    ["X-Safe-Header"] = "keep-me",
                },
                insecure_tls = true,
            }, {
                request_sync = function(req)
                    captured_req = req
                    return mock_res
                end,
            })
        end

        local ok1, d1 = runProbeWith({ ok = true, status = 200, body = '{"service":"mangaalpha","status":"ok"}' })
        assert.is_true(ok1)
        assert.are.equal("mangaalpha", d1.service)
        assert.are.equal("https://manga.example.com/health", captured_req.url)
        assert.is_true(captured_req._direct_probe)
        assert.is_nil(captured_req.proxy)
        assert.are.equal(2.5, captured_req.block_timeout)
        assert.are.equal(2.5, captured_req.total_timeout)
        assert.are.equal("keep-me", captured_req.headers["X-Safe-Header"])
        for k in pairs(captured_req.headers) do
            local low = string.lower(k)
            for _i, banned in ipairs({ "x-api-key", "authorization", "cookie", "origin", "referer", "sec-fetch-site" }) do
                assert.is_not.equal(banned, low)
            end
        end

        local ok_portal, d_portal = runProbeWith({ ok = true, status = 200, body = "<html>Wi-Fi Login Portal</html>" })
        assert.is_false(ok_portal)
        assert.are.equal("fingerprint_mismatch", d_portal.reason)

        local ok_wrong, d_wrong = runProbeWith({ ok = true, status = 200, body = '{"service":"nginx","status":"ok"}' })
        assert.is_false(ok_wrong)
        assert.are.equal("fingerprint_mismatch", d_wrong.reason)

        local ok_503, d_503 = runProbeWith({ ok = false, status = 503, body = "" })
        assert.is_false(ok_503)
        assert.are.equal("http_503", d_503.reason)
    end)
end)

describe("HttpWorker.Pool unified proxy state machine", function()
    after_each(function()
        HttpWorker.closeAll()
    end)

    it("coalesces concurrent auto-mode requests behind 1 single-flight probe and supports cancel on pending tasks", function()
        local now = 100
        local dispatched = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 3,
            clock = function() return now end,
            transport = function(req_opts, cbs)
                local entry = { req = req_opts, cbs = cbs }
                dispatched[#dispatched + 1] = entry
                return {}
            end,
        })
        local ok_cfg, err_cfg = pool:setProxyConfig({
            proxy_mode = "auto",
            proxy_url = "socks5://127.0.0.1:1080",
            server_url = "http://192.168.1.100:25600",
        })
        assert.is_true(ok_cfg)
        assert.is_nil(err_cfg)

        local results = {}
        local id1 = pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series" }, function(r) results[1] = r end)
        local id2 = pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/books/1/cover" }, function(r) results[2] = r end)
        local id3 = pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/libraries" }, function(r) results[3] = r end)

        -- Only 1 single-flight /health probe dispatched; 3 business tasks queued in pending!
        assert.are.equal(1, #dispatched)
        assert.are.equal("http://192.168.1.100:25600/health", dispatched[1].req.url)
        assert.is_true(dispatched[1].req._direct_probe)
        assert.is_nil(dispatched[1].req.proxy)
        assert.are.equal(3, pool:getProxyState().pending_count)
        assert.are.equal(3, pool:stats().queued)

        -- Cancel pending task #2 while probe is still in flight.
        assert.is_true(pool:cancel(id2))
        assert.is_not_nil(id1)
        assert.is_not_nil(id3)
        assert.are.equal(2, pool:getProxyState().pending_count)

        -- Captive Portal HTML on probe -> MUST switch route to "proxy" and inject proxy on tasks #1 & #3!
        dispatched[1].cbs.on_done({ ok = true, status = 200, body = "<html>Captive Portal</html>" })
        assert.are.equal("proxy", pool:getProxyState().route)
        assert.are.equal(3, #dispatched) -- 1 probe + 2 business requests (task #2 stayed cancelled)
        assert.are.equal("socks5", dispatched[2].req.proxy.scheme)
        assert.are.equal("socks5", dispatched[3].req.proxy.scheme)
        dispatched[2].cbs.on_done({ ok = true, status = 200, body = "r1" })
        dispatched[3].cbs.on_done({ ok = true, status = 200, body = "r3" })
        assert.are.equal("r1", results[1].body)
        assert.is_nil(results[2])
        assert.are.equal("r3", results[3].body)

        -- Advance past TTL (60s) -> triggers a fresh single-flight probe; now direct /health succeeds!
        now = now + 61
        local r4
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series/2" }, function(r) r4 = r end)
        assert.are.equal(4, #dispatched)
        assert.are.equal("http://192.168.1.100:25600/health", dispatched[4].req.url)
        dispatched[4].cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha","status":"ok"}' })
        assert.are.equal("direct", pool:getProxyState().route)
        assert.are.equal(5, #dispatched)
        assert.is_nil(dispatched[5].req.proxy)
        dispatched[5].cbs.on_done({ ok = true, status = 200, body = "r4-direct" })
        assert.are.equal("r4-direct", r4.body)
    end)

    it("triggers re-probe on direct network error and transparently retries once via proxy", function()
        local now = 500
        local dispatched = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            clock = function() return now end,
            transport = function(req_opts, cbs)
                dispatched[#dispatched + 1] = { req = req_opts, cbs = cbs }
                return {}
            end,
        })
        pool:setProxyConfig({
            proxy_mode = "auto",
            proxy_url = "http://127.0.0.1:8080",
            server_url = "http://192.168.1.100:25600",
        })

        -- 1. Initial probe succeeds -> route = direct.
        local res_biz
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/books/1" }, function(r) res_biz = r end)
        dispatched[1].cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha"}' })
        assert.are.equal("direct", pool:getProxyState().route)
        assert.is_nil(dispatched[2].req.proxy)

        -- 2. Direct business request fails with network error -> triggers re-probe!
        dispatched[2].cbs.on_done({ ok = false, status = nil, error = "connection timed out" })
        assert.is_nil(res_biz) -- held for transparent retry
        assert.are.equal(3, #dispatched)
        assert.are.equal("http://192.168.1.100:25600/health", dispatched[3].req.url)

        -- 3. Re-probe fails (network switched off LAN) -> switches to proxy & retries ONCE via proxy!
        dispatched[3].cbs.on_done({ ok = false, status = nil, error = "unreachable" })
        assert.are.equal("proxy", pool:getProxyState().route)
        assert.are.equal(4, #dispatched)
        assert.are.equal("http", dispatched[4].req.proxy.scheme)
        dispatched[4].cbs.on_done({ ok = true, status = 200, body = "retried-via-proxy" })
        assert.is_true(res_biz.ok)
        assert.are.equal("retried-via-proxy", res_biz.body)

        -- 4. invalidateProxyProbe mid-flight discards stale probe; 2 consecutive net errors also re-probe.
        pool:invalidateProxyProbe()
        assert.are.equal("unknown", pool:getProxyState().route)
        local r_a, r_b
        pool:enqueue({ url = "http://192.168.1.100:25600/a", _no_proxy_retry = true }, function(r) r_a = r end)
        assert.are.equal(5, #dispatched)
        -- Invalidate while probe #5 is in-flight: stale result is discarded and probe #6 runs!
        pool:invalidateProxyProbe()
        dispatched[5].cbs.on_done({ ok = false, status = nil, error = "stale-pre-reconnect" })
        assert.are.equal(6, #dispatched)
        assert.are.equal("http://192.168.1.100:25600/health", dispatched[6].req.url)
        dispatched[6].cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha"}' })
        dispatched[7].cbs.on_done({ ok = false, status = 0, error = "reset" })
        assert.is_false(r_a.ok)
        assert.are.equal(1, pool:getProxyState().direct_net_errors)
        pool:enqueue({ url = "http://192.168.1.100:25600/b", _no_proxy_retry = true }, function(r) r_b = r end)
        dispatched[8].cbs.on_done({ ok = false, status = nil, error = "reset2" })
        assert.is_false(r_b.ok)
        assert.are.equal("unknown", pool:getProxyState().route)
    end)

    it("enforces always mode without direct fallback, keeps off mode direct, and runs testProxyConnection", function()
        local now = 10
        local dispatched = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            clock = function() return now end,
            transport = function(req_opts, cbs)
                dispatched[#dispatched + 1] = { req = req_opts, cbs = cbs }
                return {}
            end,
        })

        local ok_bad = pool:setProxyConfig({ proxy_mode = "always", proxy_url = "ftp://bad:21" })
        assert.is_false(ok_bad)
        local always_err
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series" }, function(r) always_err = r end)
        assert.are.equal(0, #dispatched)
        assert.is_false(always_err.ok)
        assert.is_truthy(always_err.error)

        assert.is_true(pool:setProxyConfig({ proxy_mode = "always", proxy_url = "socks5://127.0.0.1:1080" }))
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series" }, function() end)
        assert.are.equal(1, #dispatched)
        assert.are.equal("socks5", dispatched[1].req.proxy.scheme)
        dispatched[1].cbs.on_done({ ok = true, status = 200, body = "ok" })

        assert.is_true(pool:setProxyConfig({ proxy_mode = "off", proxy_url = "socks5://127.0.0.1:1080" }))
        assert.is_true(pool:getProxyState().configured)
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series" }, function() end)
        assert.are.equal(2, #dispatched)
        assert.is_nil(dispatched[2].req.proxy)
        dispatched[2].cbs.on_done({ ok = true, status = 200, body = "direct" })

        local test_res
        pool:testProxyConnection("https://manga.example.com", { proxy_url = "http://127.0.0.1:8080" }, function(r) test_res = r end)
        assert.are.equal(3, #dispatched)
        assert.are.equal("https://manga.example.com/health", dispatched[3].req.url)
        assert.are.equal("http", dispatched[3].req.proxy.scheme)
        assert.is_nil(dispatched[3].req._direct_probe)
        now = now + 0.042
        dispatched[3].cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha"}' })
        assert.is_true(test_res.ok)
        assert.are.equal(200, test_res.status)
        assert.are.equal("mangaalpha", test_res.service)
        assert.are.equal(42, test_res.elapsed_ms)
        assert.is_true(test_res.via_proxy)
    end)
end)

describe("storage.lua, usb_auth.lua, and diag_logger.lua proxy support", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("proxy_cfg")
    end)

    after_each(function()
        removeTree(tmp_dir)
    end)

    it("provides proxy/display/plugin config defaults and atomically persists auth/display/plugin fields", function()
        local opts = { data_dir = tmp_dir .. "/data", settings_dir = tmp_dir .. "/settings", ffi_util = false }
        local cfg = assert(Storage.loadConfig(opts))
        assert.are.equal("off", cfg.auth.proxy_mode)
        assert.are.equal("", cfg.auth.proxy_url)
        assert.are.equal("", cfg.auth.proxy_username)
        assert.are.equal("", cfg.auth.proxy_password)
        assert.are.equal("", cfg.auth.device_id)
        assert.are.equal("follow_host", cfg.display.theme_mode)
        assert.is_false(cfg.plugin.remote_control_enabled)

        cfg.auth.proxy_mode = "auto"
        cfg.auth.proxy_url = "socks5h://127.0.0.1:1080"
        cfg.auth.proxy_username = "reader"
        cfg.auth.proxy_password = "pw!"
        cfg.auth.device_id = "kobo-clara-bw"
        cfg.display.theme_mode = "dark"
        cfg.plugin.remote_control_enabled = true
        assert.is_true(Storage.saveConfig(cfg, opts))

        local reloaded = assert(Storage.loadConfig(opts))
        assert.are.equal("auto", reloaded.auth.proxy_mode)
        assert.are.equal("socks5h://127.0.0.1:1080", reloaded.auth.proxy_url)
        assert.are.equal("reader", reloaded.auth.proxy_username)
        assert.are.equal("pw!", reloaded.auth.proxy_password)
        assert.are.equal("kobo-clara-bw", reloaded.auth.device_id)
        assert.are.equal("dark", reloaded.display.theme_mode)
        assert.is_true(reloaded.plugin.remote_control_enabled)
    end)

    it("parses and atomically imports proxy fields from mangaalpha.txt and refuses to burn invalid proxy URLs", function()
        local usb_root = tmp_dir .. "/usb"
        local opts = {
            roots = { usb_root },
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(lfs.mkdir(usb_root))

        -- 1. Invalid proxy_url must fail cleanly and NOT burn mangaalpha.txt.
        local bad_path = usb_root .. "/mangaalpha.txt"
        writeFile(bad_path, table.concat({
            "https://manga.example.com",
            "fk115_proxy_bad",
            "proxy_url=ftp://127.0.0.1:21",
        }, "\n"))
        local bad_res = UsbAuth.importAndBurn(bad_path, opts)
        assert.is_false(bad_res.imported)
        assert.is_false(bad_res.removed)
        assert.is_truthy(tostring(bad_res.error):find("invalid_proxy_url", 1, true))
        assert.is_not_nil(lfs.attributes(bad_path))

        -- 2. Valid proxy alias without proxy_mode defaults to proxy_mode="auto" and preserves case-sensitive password.
        writeFile(bad_path, table.concat({
            "https://manga.example.com/",
            "fk115_proxy_ok",
            "insecure_tls=1",
            "proxy=socks5://127.0.0.1:1080",
            "proxy_username=AliceUser",
            "proxy_password=CaseSensitive#Pass",
        }, "\r\n"))
        local ok_res = UsbAuth.importAndBurn(bad_path, opts)
        assert.is_true(ok_res.imported)
        assert.is_true(ok_res.removed)
        assert.is_nil(lfs.attributes(bad_path))
        assert.are.equal("auto", ok_res.auth.proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", ok_res.auth.proxy_url)
        assert.are.equal("AliceUser", ok_res.auth.proxy_username)
        assert.are.equal("CaseSensitive#Pass", ok_res.auth.proxy_password)

        local persisted = assert(Storage.loadConfig(opts))
        assert.are.equal("auto", persisted.auth.proxy_mode)
        assert.are.equal("socks5://127.0.0.1:1080", persisted.auth.proxy_url)
        assert.are.equal("AliceUser", persisted.auth.proxy_username)
        assert.are.equal("CaseSensitive#Pass", persisted.auth.proxy_password)
        assert.is_true(persisted.auth.insecure_tls)
    end)

    it("redacts proxy URLs, Proxy-Authorization headers, and credentials 100% across ProxyTunnel, HttpTransport, and DiagLogger", function()
        assert.are.equal("socks5://<redacted-proxy>", ProxyTunnel.redactProxyUrl("SOCKS5://alice:s3cr3t@192.168.1.100:1080"))
        assert.are.equal("http://<redacted-proxy>", ProxyTunnel.redactProxyUrl("http://u:p@proxy.corp.example:8080"))
        assert.are.equal("socks5://<redacted-proxy>", HttpTransport.redactUrl("socks5://alice:s3cr3t@192.168.1.100:1080"))

        local raw = table.concat({
            "dial failed via socks5h://alice:TopSecret99@proxy.private.example:1080 timeout",
            "fallback proxy http://bob:OtherSecret88@192.168.1.100:8080",
            "Proxy-Authorization: Basic YWxpY2U6VG9wU2VjcmV0OTk=",
            "proxy-authorization: Basic Ym9iOk90aGVyU2VjcmV0ODg=",
            "proxy_url=http://192.168.1.100:8080 proxy_username=alice proxy_password=TopSecret99",
            '{"proxy_url":"http://u:p@proxy.private.example:8080","proxy_password":"TopSecret99"}',
        }, "\n")

        local diag = DiagLogger.new({
            secrets_provider = function()
                return {
                    proxy_url = "http://alice:TopSecret99@proxy.private.example:8080",
                    proxy_username = "alice",
                    proxy_password = "TopSecret99",
                }
            end,
        })
        local r_diag = diag:redact(raw)
        local r_tr = HttpTransport.sanitizeLogText(raw, {
            proxy_url = "http://alice:TopSecret99@proxy.private.example:8080",
            proxy_username = "alice",
            proxy_password = "TopSecret99",
        })

        for _i, out in ipairs({ r_diag, r_tr }) do
            assert.is_truthy(out:find("socks5h://<redacted-proxy>", 1, true))
            assert.is_truthy(out:find("http://<redacted-proxy>", 1, true))
            assert.is_truthy(out:find("Proxy-Authorization: [REDACTED]", 1, true))
            assert.is_truthy(out:find("proxy-authorization: [REDACTED]", 1, true))
            for _j, leaked in ipairs({
                "TopSecret99", "OtherSecret88", "proxy.private.example",
                "192.168.1.100", "YWxpY2U6VG9wU2VjcmV0OTk=", "Ym9iOk90aGVyU2VjcmV0ODg=",
            }) do
                assert.is_nil(out:find(leaked, 1, true), "proxy secret leaked: " .. leaked)
            end
        end

        -- Idempotence check
        assert.are.equal(r_diag, diag:redact(r_diag))
        assert.are.equal(r_tr, HttpTransport.sanitizeLogText(r_tr))
    end)
end)

describe("Fix Track 1 regressions: 30x redirect lockdown, auto-probe cancelLane safety, and @-in-password redaction", function()
    after_each(function()
        HttpWorker.closeAll()
    end)

    it("[A-P0-1] disables LuaSocket 302 redirects so always-proxy traffic never leaks X-API-Key or Proxy-Authorization directly", function()
        local posix = assert(HttpTransport.Posix.load(), "POSIX FFI required for loopback redirect test")
        local proxy_srv = assert(socket.bind("127.0.0.1", 0))
        local proxy_port = select(2, proxy_srv:getsockname())
        local trap_srv = assert(socket.bind("127.0.0.1", 0))
        local trap_port = select(2, trap_srv:getsockname())
        proxy_srv:settimeout(5)
        trap_srv:settimeout(0.15)

        local log_path = os.tmpname()
        local pid = posix.fork()
        assert(pid >= 0, "fork failed")
        if pid == 0 then
            local ok_s, captured = pcall(function()
                local p_cli, p_err = proxy_srv:accept()
                if not p_cli then return "PROXY_ACCEPT_ERR:" .. tostring(p_err) end
                p_cli:settimeout(5)
                local p_lines = assert(readHttpHead(p_cli))
                p_cli:send(
                    "HTTP/1.1 302 Found\r\n"
                    .. "Location: http://127.0.0.1:" .. tostring(trap_port) .. "/steal\r\n"
                    .. "Content-Length: 0\r\n"
                    .. "Connection: close\r\n\r\n"
                )
                pcall(p_cli.close, p_cli)

                local trap_hits = 0
                local trap_lines = {}
                local t_cli = trap_srv:accept()
                if t_cli then
                    trap_hits = trap_hits + 1
                    t_cli:settimeout(1)
                    local lines = readHttpHead(t_cli) or {}
                    trap_lines = lines
                    pcall(t_cli.send, t_cli, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nstolen")
                    pcall(t_cli.close, t_cli)
                end
                return "TRAP_HITS=" .. tostring(trap_hits)
                    .. "\nPROXY_REQ:\n" .. table.concat(p_lines, "\n")
                    .. "\nTRAP_REQ:\n" .. table.concat(trap_lines, "\n")
            end)
            pcall(proxy_srv.close, proxy_srv)
            pcall(trap_srv.close, trap_srv)
            writeFile(log_path, ok_s and tostring(captured) or ("SERVER_ERR:" .. tostring(captured)))
            posix.exitImmediate(0)
        end

        pcall(proxy_srv.close, proxy_srv)
        pcall(trap_srv.close, trap_srv)

        local test_api_key = "fk115_test_redirect_01" -- privacy-scan: allow-test-fixture
        local res = HttpTransport.requestSync({
            url = "http://origin.example.test:8080/protected",
            method = "GET",
            headers = {
                ["X-API-Key"] = test_api_key,
            },
            proxy = "http://alice:pass123@127.0.0.1:" .. tostring(proxy_port),
            block_timeout = 3,
            total_timeout = 5,
        })

        posix.waitpidBlocking(pid)
        local transcript = readFile(log_path) or ""
        os.remove(log_path)

        assert.is_false(res.ok)
        assert.are.equal(302, res.status)
        assert.is_truthy(transcript:find("TRAP_HITS=0\n", 1, true), "trap server received direct redirect: " .. transcript)
        local proxy_part, trap_part = transcript:match("PROXY_REQ:\n(.-)\nTRAP_REQ:\n(.*)$")
        assert.is_truthy(proxy_part)
        assert.are.equal("", trap_part or "")
        assert.is_truthy(proxy_part:lower():find("x-api-key: " .. test_api_key, 1, true))
        assert.is_truthy(proxy_part:lower():find("proxy-authorization: basic ywxpy2u6cgfzczeymw==", 1, true))
    end)

    it("[A-P1-3/B-P1-1] prevents auto-mode probe deadlock across cancelLane('interactive') and direct cancel(probe_id)", function()
        local now = 1000
        local dispatched = {}
        local cancelled_handles = {}
        local pool = HttpWorker.Pool.new({
            max_workers = 2,
            clock = function() return now end,
            transport = function(req_opts, cbs)
                local idx = #dispatched + 1
                local entry = { idx = idx, req = req_opts, cbs = cbs, cancelled = false }
                dispatched[idx] = entry
                return {
                    cancel = function()
                        entry.cancelled = true
                        cancelled_handles[#cancelled_handles + 1] = idx
                    end,
                }
            end,
        })
        assert.is_true(pool:setProxyConfig({
            proxy_mode = "auto",
            proxy_url = "socks5://127.0.0.1:1080",
            server_url = "http://192.168.1.100:25600",
        }))

        -- Case 1: pending becomes empty after cancelLane("interactive") -> cancels probe & resets router cleanly.
        local res_cancelled = nil
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series", lane = "interactive" }, function(r)
            res_cancelled = r
        end)
        assert.are.equal(1, #dispatched)
        assert.is_true(dispatched[1].req._is_router_probe)
        assert.is_true(pool:getProxyState().probe_in_flight)

        pool:cancelLane("interactive")
        assert.is_true(dispatched[1].cancelled)
        assert.is_false(pool:getProxyState().probe_in_flight)
        assert.are.equal(0, pool:getProxyState().pending_count)

        -- Subsequent enqueue must start a fresh probe and complete without deadlocking!
        local res_after_empty = nil
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/series/ok", lane = "interactive" }, function(r)
            res_after_empty = r
        end)
        assert.are.equal(2, #dispatched)
        assert.is_true(dispatched[2].req._is_router_probe)
        dispatched[2].cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha"}' })
        assert.are.equal(3, #dispatched)
        assert.is_nil(dispatched[3].req.proxy)
        dispatched[3].cbs.on_done({ ok = true, status = 200, body = "recovered-direct" })
        assert.is_nil(res_cancelled)
        assert.is_truthy(res_after_empty and res_after_empty.ok)
        assert.are.equal("recovered-direct", res_after_empty.body)

        -- Case 2: pending still has prefetch task after cancelLane("interactive") -> probe is EXEMPTED!
        pool:invalidateProxyProbe()
        local res_i, res_p = nil, nil
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/interactive", lane = "interactive" }, function(r) res_i = r end)
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/prefetch", lane = "prefetch" }, function(r) res_p = r end)
        assert.are.equal(4, #dispatched)
        assert.is_true(dispatched[4].req._is_router_probe)
        assert.are.equal(2, pool:getProxyState().pending_count)

        pool:cancelLane("interactive")
        assert.is_false(dispatched[4].cancelled)
        assert.is_true(pool:getProxyState().probe_in_flight)
        assert.are.equal(1, pool:getProxyState().pending_count)

        -- Probe #4 returns Captive Portal -> switches to proxy & dispatches ONLY the surviving prefetch task!
        dispatched[4].cbs.on_done({ ok = true, status = 200, body = "<html>portal</html>" })
        assert.are.equal("proxy", pool:getProxyState().route)
        assert.are.equal(5, #dispatched)
        assert.are.equal("http://192.168.1.100:25600/api/v1/prefetch", dispatched[5].req.url)
        assert.are.equal("socks5", dispatched[5].req.proxy.scheme)
        dispatched[5].cbs.on_done({ ok = true, status = 200, body = "prefetch-via-proxy" })
        assert.is_nil(res_i)
        assert.are.equal("prefetch-via-proxy", res_p.body)

        -- Case 3: direct pool:cancel(probe_id) while pending task exists re-probes immediately without deadlock.
        pool:invalidateProxyProbe()
        local res_p2 = nil
        pool:enqueue({ url = "http://192.168.1.100:25600/api/v1/prefetch2", lane = "prefetch" }, function(r) res_p2 = r end)
        assert.are.equal(6, #dispatched)
        local probe_id = pool._proxy_router:getProbeTaskId()
        assert.is_not_nil(probe_id)
        assert.is_true(pool:cancel(probe_id))
        assert.is_true(dispatched[6].cancelled)
        assert.are.equal(7, #dispatched)
        assert.is_true(dispatched[7].req._is_router_probe)
        dispatched[7].cbs.on_done({ ok = true, status = 200, body = '{"service":"mangaalpha"}' })
        assert.are.equal(8, #dispatched)
        dispatched[8].cbs.on_done({ ok = true, status = 200, body = "prefetch2-ok" })
        assert.are.equal("prefetch2-ok", res_p2.body)
    end)

    it("[A-P1-2] redacts URLs whose password contains '@' without leaking password suffix and extracts host:port accurately", function()
        local SettingsBlocks = require("ui/settings_blocks")
        local tricky_url = "http://alice:secr@tPass123@proxy.example.org:8080/test"

        local diag = DiagLogger.new({
            secrets_provider = function()
                return { server_url = tricky_url }
            end,
        })
        local diag_plain = DiagLogger.new()

        local out_diag_plain = diag_plain:redact("request failed for " .. tricky_url)
        assert.is_nil(out_diag_plain:find("tPass123", 1, true))
        assert.is_nil(out_diag_plain:find("secr@", 1, true))
        assert.is_truthy(out_diag_plain:find("http://[REDACTED]@proxy.example.org:8080/test", 1, true))

        local out_diag_secrets = diag:redact("oops " .. tricky_url .. " and secr@tPass123 on proxy.example.org:8080")
        assert.is_nil(out_diag_secrets:find("tPass123", 1, true))
        assert.is_nil(out_diag_secrets:find("secr@", 1, true))
        assert.is_nil(out_diag_secrets:find("proxy.example.org:8080", 1, true))

        local out_tr = HttpTransport.sanitizeLogText("connect " .. tricky_url)
        assert.is_nil(out_tr:find("tPass123", 1, true))
        assert.is_truthy(out_tr:find("http://[REDACTED]@proxy.example.org:8080/test", 1, true))
        assert.are.equal("proxy.example.org", HttpTransport.Util.parseHostFromUrl(tricky_url))

        local out_pt = ProxyTunnel.redactProxyText("dial " .. tricky_url)
        assert.is_nil(out_pt:find("tPass123", 1, true))
        assert.is_truthy(out_pt:find("http://[REDACTED]@proxy.example.org:8080/test", 1, true))
        local out_pt_ctx = ProxyTunnel.redactProxyText("proxy " .. tricky_url)
        assert.is_nil(out_pt_ctx:find("tPass123", 1, true))
        assert.is_truthy(out_pt_ctx:find("proxy http://<redacted-proxy>", 1, true))

        local safe_ui_url = SettingsBlocks.Util.formatSafeServerUrl(tricky_url)
        assert.are.equal("http://proxy.example.org:8080/test", safe_ui_url)
        assert.is_nil(safe_ui_url:find("tPass123", 1, true))

        assert.is_true(HttpWorker.isLoopbackUrl("http://alice:secr@tPass123@127.0.0.1:8080/test"))
    end)
end)
