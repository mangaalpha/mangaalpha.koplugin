-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Subprocess-safe pure-Lua HTTP / HTTP CONNECT / SOCKS5 proxy tunnel,
-- zero-credential /health fingerprint probe, pool proxy router, and redaction.
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

-- INVARIANT(§1.2, §1.3, §1.5, §1.6)

local ProxyTunnel = {}

-- Engineering threshold constants (coordinated under AT-13).
ProxyTunnel.PROXY_AUTO_PROBE_TIMEOUT_SEC = 2.5
ProxyTunnel.PROXY_AUTO_PROBE_TTL_SEC = 60
ProxyTunnel.PROXY_HANDSHAKE_TIMEOUT_SEC = 5
ProxyTunnel.MODES = { off = true, auto = true, always = true }

local SUPPORTED_SCHEMES = { http = true, socks5 = true, socks5h = true }
local DEFAULT_PORTS = { http = 8080, socks5 = 1080, socks5h = 1080 }
local MAX_CONNECT_HEADER_LINES = 64
local MAX_CONNECT_HEADER_BYTES = 16384
local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local PROBE_STRIPPED_HEADERS = {
    ["x-api-key"] = true, ["api-key"] = true, ["apikey"] = true,
    ["authorization"] = true, ["proxy-authorization"] = true,
    ["cookie"] = true, ["set-cookie"] = true,
    ["origin"] = true, ["referer"] = true, ["sec-fetch-site"] = true,
    ["x-auth-token"] = true, ["x-csrf-token"] = true,
}

local SOCKS5_REP_NAMES = {
    [0] = "succeeded", [1] = "general server failure", [2] = "connection not allowed",
    [3] = "network unreachable", [4] = "host unreachable", [5] = "connection refused",
    [6] = "TTL expired", [7] = "command not supported", [8] = "address type not supported",
}

local PROXY_URL_KEYS = {
    proxy_url = true, proxy = true, http_proxy = true, https_proxy = true, all_proxy = true,
}
local PROXY_SECRET_KEYS = {
    proxy_username = true, proxy_password = true, proxy_user = true,
    proxy_pass = true, proxy_authorization = true, ["proxy-authorization"] = true,
}

local function tryRequire(name)
    local ok, mod = pcall(require, name)
    return ok and mod or nil
end

local function hasControlChars(s)
    return type(s) == "string" and s:find("[%z\r\n]") ~= nil
end

local function base64Encode(data)
    if type(data) ~= "string" or #data == 0 then
        return ""
    end
    local out, len, i = {}, #data, 1
    while i <= len do
        local b1, b2, b3 = data:byte(i) or 0, data:byte(i + 1), data:byte(i + 2)
        local n = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local c1 = math.floor(n / 262144) % 64 + 1
        local c2 = math.floor(n / 4096) % 64 + 1
        local c3 = math.floor(n / 64) % 64 + 1
        local c4 = n % 64 + 1
        out[#out + 1] = B64_ALPHABET:sub(c1, c1) .. B64_ALPHABET:sub(c2, c2)
            .. (b2 and B64_ALPHABET:sub(c3, c3) or "=") .. (b3 and B64_ALPHABET:sub(c4, c4) or "=")
        i = i + 3
    end
    return table.concat(out)
end

local function percentDecode(str)
    if type(str) ~= "string" then return nil end
    return (str:gsub("%%([0-9A-Fa-f][0-9A-Fa-f])", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function parseIPv4Bytes(host)
    if type(host) ~= "string" then return nil end
    local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    local n1, n2, n3, n4 = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if not (n1 and n2 and n3 and n4) or n1 > 255 or n2 > 255 or n3 > 255 or n4 > 255 then
        return nil
    end
    return string.char(n1, n2, n3, n4)
end

local function parseIPv6Half(part)
    if part == "" then return {} end
    local groups, pos, len = {}, 1, #part
    while pos <= len do
        local nc = part:find(":", pos, true)
        local seg = nc and part:sub(pos, nc - 1) or part:sub(pos)
        if seg == "" then return nil end
        if not nc and seg:find(".", 1, true) then
            local ipv4 = parseIPv4Bytes(seg)
            if not ipv4 then return nil end
            local b1, b2, b3, b4 = ipv4:byte(1, 4)
            groups[#groups + 1] = b1 * 256 + b2
            groups[#groups + 1] = b3 * 256 + b4
        elseif seg:match("^[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?$") then
            groups[#groups + 1] = tonumber(seg, 16)
        else
            return nil
        end
        if not nc then break end
        pos = nc + 1
        if pos > len then return nil end
    end
    return groups
end

local function parseIPv6Bytes(host)
    if type(host) ~= "string" or host == "" then return nil end
    local clean = (host:match("^%[(.+)%]$") or host):match("^([^%%]+)") or host
    if not clean:find(":", 1, true) or clean:find(":::", 1, true) then return nil end
    local ds, de = clean:find("::", 1, true)
    if ds and clean:find("::", de + 1, true) then return nil end
    local full = {}
    if ds then
        local left, right = parseIPv6Half(clean:sub(1, ds - 1)), parseIPv6Half(clean:sub(de + 1))
        if not left or not right or (#left + #right) >= 8 then return nil end
        for i = 1, #left do full[#full + 1] = left[i] end
        for _z = 1, (8 - #left - #right) do full[#full + 1] = 0 end
        for i = 1, #right do full[#full + 1] = right[i] end
    else
        local groups = parseIPv6Half(clean)
        if not groups or #groups ~= 8 then return nil end
        full = groups
    end
    local bytes = {}
    for i = 1, 8 do
        bytes[#bytes + 1] = string.char(math.floor(full[i] / 256), full[i] % 256)
    end
    return table.concat(bytes)
end

local function normalizeMode(raw_mode)
    if type(raw_mode) == "string" then
        local low = string.lower(raw_mode:match("^%s*(.-)%s*$"))
        if ProxyTunnel.MODES[low] then return low end
    end
    return nil
end

local function validateHostPort(scheme, host, port)
    if type(host) ~= "string" or host == "" or host:find("[%z\r\n%s/?#@]") then
        return nil, nil, "invalid proxy host"
    end
    local p = tonumber(port)
    if p == nil then p = DEFAULT_PORTS[scheme] end
    if not p or p < 1 or p > 65535 or math.floor(p) ~= p then
        return nil, nil, "invalid proxy port"
    end
    return host, p, nil
end

local function parseHostPortAuthority(scheme, hostport)
    if type(hostport) ~= "string" or hostport == "" then return nil, nil, "missing proxy host" end
    local host, port_str
    if hostport:sub(1, 1) == "[" then
        host, port_str = hostport:match("^%[([^%]]+)%]:(%d+)$")
        if not host then
            host = hostport:match("^%[([^%]]+)%]$")
            if not host then return nil, nil, "invalid IPv6 proxy host/port" end
        end
    else
        local first_colon = hostport:find(":", 1, true)
        if first_colon then
            if hostport:find(":", first_colon + 1, true) then
                return nil, nil, "IPv6 proxy host must be bracketed"
            end
            host, port_str = hostport:match("^([^:]+):(%d+)$")
            if not host then return nil, nil, "invalid proxy host/port" end
        else
            host = hostport
        end
    end
    return validateHostPort(scheme, host, port_str and tonumber(port_str) or nil)
end

--- Parse proxy configuration from URL string or config/auth table.
-- Supports http://, socks5://, socks5h://, IPv6 [::1]:port, URL-decoded user:pass,
-- and standalone proxy_username/proxy_password fields (overriding/filling URL credentials).
function ProxyTunnel.parseConfig(auth_or_url)
    if auth_or_url == nil or auth_or_url == false or auth_or_url == "" then
        return nil, nil
    end

    local raw_url, extra_user, extra_pass, mode
    if type(auth_or_url) == "string" then
        if hasControlChars(auth_or_url) then
            return nil, "proxy url contains illegal control characters"
        end
        raw_url = auth_or_url:match("^%s*(.-)%s*$")
        if raw_url == "" then return nil, nil end
    elseif type(auth_or_url) == "table" then
        mode = normalizeMode(auth_or_url.proxy_mode or auth_or_url.mode)
        local u_field = auth_or_url.proxy_username
        if u_field == nil then u_field = auth_or_url.username end
        local p_field = auth_or_url.proxy_password
        if p_field == nil then p_field = auth_or_url.password end
        if u_field ~= nil then
            if type(u_field) ~= "string" or hasControlChars(u_field) then return nil, "invalid proxy username" end
            if u_field ~= "" then extra_user = u_field end
        end
        if p_field ~= nil then
            if type(p_field) ~= "string" or hasControlChars(p_field) then return nil, "invalid proxy password" end
            if p_field ~= "" then extra_pass = p_field end
        end
        local url_field = auth_or_url.proxy_url
        if url_field == nil or url_field == "" then url_field = auth_or_url.proxy end
        if url_field == nil or url_field == "" then url_field = auth_or_url.url end

        if url_field ~= nil and url_field ~= "" then
            if type(url_field) ~= "string" then return nil, "invalid proxy url type" end
            if hasControlChars(url_field) then return nil, "proxy url contains illegal control characters" end
            raw_url = url_field:match("^%s*(.-)%s*$")
            if raw_url == "" then return nil, nil end
        elseif type(auth_or_url.scheme) == "string" and type(auth_or_url.host) == "string" then
            if hasControlChars(auth_or_url.scheme) or hasControlChars(auth_or_url.host) then
                return nil, "proxy config contains illegal control characters"
            end
            local scheme = string.lower(auth_or_url.scheme:match("^%s*(.-)%s*$"))
            if not SUPPORTED_SCHEMES[scheme] then return nil, "unsupported proxy scheme: " .. scheme end
            local host, port, hp_err = validateHostPort(scheme, auth_or_url.host, auth_or_url.port)
            if not host then return nil, hp_err end
            return {
                scheme = scheme, host = host, port = port,
                username = extra_user, password = extra_pass, mode = mode,
            }, nil
        else
            return nil, nil
        end
    else
        return nil, "unsupported proxy config type"
    end

    if raw_url:find("[%z\r\n%s]") then return nil, "proxy url contains whitespace or control characters" end
    local scheme, rest = raw_url:match("^([A-Za-z][A-Za-z0-9+.-]*)://(.+)$")
    if not scheme or not rest then return nil, "malformed proxy url" end
    scheme = string.lower(scheme)
    if not SUPPORTED_SCHEMES[scheme] then return nil, "unsupported proxy scheme: " .. scheme end

    local authority, trailing = rest:match("^([^/?#]+)(.*)$")
    if not authority or authority == "" then return nil, "missing proxy authority" end
    if trailing ~= "" and trailing ~= "/" then return nil, "proxy url must not include path, query, or fragment" end

    local userinfo, hostport = authority:match("^(.*)@([^@]+)$")
    if not hostport then hostport = authority end

    local url_user, url_pass
    if userinfo ~= nil then
        local u_raw, p_raw = userinfo:match("^([^:]*):(.*)$")
        if u_raw ~= nil then
            url_user, url_pass = percentDecode(u_raw), percentDecode(p_raw)
        else
            url_user, url_pass = percentDecode(userinfo), ""
        end
        if hasControlChars(url_user) or hasControlChars(url_pass) then
            return nil, "proxy credentials contain illegal control characters"
        end
    end

    local host, port, hp_err = parseHostPortAuthority(scheme, hostport)
    if not host then return nil, hp_err end

    local final_user, final_pass = extra_user or url_user, extra_pass or url_pass
    if final_user == "" and (final_pass == nil or final_pass == "") then
        final_user, final_pass = nil, nil
    end
    return {
        scheme = scheme, host = host, port = port,
        username = final_user, password = final_pass, mode = mode,
    }, nil
end

local function hasProxyAuth(proxy_cfg)
    if type(proxy_cfg) ~= "table" then return false end
    return (type(proxy_cfg.username) == "string" and proxy_cfg.username ~= "")
        or (type(proxy_cfg.password) == "string" and proxy_cfg.password ~= "")
end

local function buildProxyAuthHeader(proxy_cfg)
    if not hasProxyAuth(proxy_cfg) then return nil end
    return "Basic " .. base64Encode(tostring(proxy_cfg.username or "") .. ":" .. tostring(proxy_cfg.password or ""))
end

local function parseTargetUrl(target_url)
    if type(target_url) ~= "string" or target_url == "" or hasControlChars(target_url) then
        return nil, "invalid target url"
    end
    local no_frag = target_url:match("^([^#]*)") or target_url
    local scheme, rest = no_frag:match("^([Hh][Tt][Tt][Pp][Ss]?)://(.+)$")
    if not scheme or not rest then return nil, "unsupported target url scheme" end
    scheme = string.lower(scheme)
    local authority, path_query = rest:match("^([^/?]+)(.*)$")
    if not authority or authority == "" then return nil, "missing target authority" end
    local hostport = authority:match("^.*@([^@]+)$") or authority
    local host, port_str
    if hostport:sub(1, 1) == "[" then
        host, port_str = hostport:match("^%[([^%]]+)%]:(%d+)$")
        if not host then host = hostport:match("^%[([^%]]+)%]$") end
    else
        host, port_str = hostport:match("^([^:]+):(%d+)$")
        if not host and not hostport:find(":", 1, true) then host = hostport end
    end
    if not host or host == "" or host:find("[%z\r\n%s]") then return nil, "invalid target host" end
    local port = port_str and tonumber(port_str) or (scheme == "https" and 443 or 80)
    if not port or port < 1 or port > 65535 or math.floor(port) ~= port then return nil, "invalid target port" end
    local norm_path = path_query or ""
    if norm_path == "" then norm_path = "/" elseif norm_path:sub(1, 1) == "?" then norm_path = "/" .. norm_path end
    return { scheme = scheme, host = host, port = port, clean_absolute_uri = scheme .. "://" .. hostport .. norm_path }
end

local function sendAll(sock, data)
    local total, sent = #data, 0
    while sent < total do
        local ok, err, partial = sock:send(data, sent + 1, total)
        if ok then
            sent = ok
        elseif partial and partial > sent then
            sent = partial
        else
            return nil, err or "send failed"
        end
    end
    return true
end

local function receiveExact(sock, n)
    if n <= 0 then return "" end
    local parts, got = {}, 0
    while got < n do
        local chunk, err, partial = sock:receive(n - got)
        if chunk and #chunk > 0 then
            parts[#parts + 1], got = chunk, got + #chunk
        elseif partial and #partial > 0 then
            parts[#parts + 1], got = partial, got + #partial
            if err and err ~= "timeout" then return nil, err end
        else
            return nil, err or "closed"
        end
    end
    return table.concat(parts)
end

local function buildTlsParams(opts)
    local params = {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
        verify = (opts and opts.insecure_tls == true) and "none" or "peer",
    }
    if opts and opts.insecure_tls ~= true and type(opts.custom_cafile) == "string" and opts.custom_cafile ~= "" then
        params.cafile = opts.custom_cafile
    end
    return params
end

local function applyDataTimeouts(conn)
    if conn._block_timeout and conn.sock.settimeout then conn.sock:settimeout(conn._block_timeout, "b") end
    if conn._total_timeout and conn.sock.settimeout then conn.sock:settimeout(conn._total_timeout, "t") end
end

local function resolveHandshakeTimeout(total_timeout)
    local hs, tot = ProxyTunnel.PROXY_HANDSHAKE_TIMEOUT_SEC, tonumber(total_timeout)
    return (tot and tot > 0 and tot < hs) and tot or hs
end

local function upgradeSocketTls(conn, sni_host, opts, ssl_mod)
    if not ssl_mod or type(ssl_mod.wrap) ~= "function" then return nil, "missing ssl module" end
    local wrapped, wrap_err = ssl_mod.wrap(conn.sock, buildTlsParams(opts))
    if not wrapped then return nil, "proxy TLS wrap failed: " .. tostring(wrap_err) end
    conn.sock = wrapped
    applyDataTimeouts(conn)
    if conn.sock.sni and type(sni_host) == "string" and sni_host ~= "" then
        pcall(conn.sock.sni, conn.sock, sni_host)
    end
    local hs_ok, hs_err = conn.sock:dohandshake()
    if not hs_ok then return nil, "proxy TLS handshake failed: " .. tostring(hs_err) end
    return true
end

local function performHttpConnectHandshake(conn, proxy_cfg, target_host, target_port, hs_timeout)
    if type(target_host) ~= "string" or target_host == "" or target_host:find("[%z\r\n%s]") then
        return nil, "invalid CONNECT target host"
    end
    local port_num = math.floor(tonumber(target_port) or 443)
    if port_num < 1 or port_num > 65535 then return nil, "invalid CONNECT target port" end

    if conn.sock.settimeout then
        conn.sock:settimeout(hs_timeout, "b")
        conn.sock:settimeout(hs_timeout, "t")
    end
    local ok_c, err_c = conn.sock:connect(proxy_cfg.host, proxy_cfg.port)
    if not ok_c then return nil, "proxy connect failed: " .. tostring(err_c) end

    local auth_host = target_host:find(":", 1, true) and ("[" .. target_host .. "]") or target_host
    local authority = auth_host .. ":" .. tostring(port_num)
    local req_lines = { "CONNECT " .. authority .. " HTTP/1.1", "Host: " .. authority }
    local auth_hdr = buildProxyAuthHeader(proxy_cfg)
    if auth_hdr then req_lines[#req_lines + 1] = "Proxy-Authorization: " .. auth_hdr end
    req_lines[#req_lines + 1], req_lines[#req_lines + 2] = "", ""

    local ok_s, err_s = sendAll(conn.sock, table.concat(req_lines, "\r\n"))
    if not ok_s then return nil, "proxy CONNECT send failed: " .. tostring(err_s) end

    local status_line, err_st = conn.sock:receive("*l")
    if not status_line then return nil, "proxy CONNECT status read failed: " .. tostring(err_st) end
    local total_bytes = #status_line + 2
    if total_bytes > MAX_CONNECT_HEADER_BYTES then return nil, "proxy CONNECT response header too large" end
    local code = tonumber(status_line:match("^HTTP/%d+%.%d+%s+(%d%d%d)"))
    if code ~= 200 then return nil, "proxy CONNECT rejected: HTTP " .. tostring(code or "malformed") end

    local line_count = 0
    while true do
        local line, err_h = conn.sock:receive("*l")
        if not line then return nil, "proxy CONNECT header read failed: " .. tostring(err_h) end
        if line == "" then break end
        line_count = line_count + 1
        total_bytes = total_bytes + #line + 2
        if line_count > MAX_CONNECT_HEADER_LINES or total_bytes > MAX_CONNECT_HEADER_BYTES then
            return nil, "proxy CONNECT response headers exceeded limit"
        end
    end
    return true
end

local function performSocks5Handshake(conn, proxy_cfg, target_host, target_port, hs_timeout)
    if type(target_host) ~= "string" or target_host == "" or hasControlChars(target_host) then
        return nil, "invalid SOCKS5 target host"
    end
    local port_num = math.floor(tonumber(target_port) or 80)
    if port_num < 1 or port_num > 65535 then return nil, "invalid SOCKS5 target port" end

    local use_auth = hasProxyAuth(proxy_cfg)
    local user_str = use_auth and tostring(proxy_cfg.username or "") or ""
    local pass_str = use_auth and tostring(proxy_cfg.password or "") or ""
    if use_auth and (#user_str > 255 or #pass_str > 255) then
        return nil, "socks5 credentials exceed 255 bytes"
    end

    if conn.sock.settimeout then
        conn.sock:settimeout(hs_timeout, "b")
        conn.sock:settimeout(hs_timeout, "t")
    end
    local ok_c, err_c = conn.sock:connect(proxy_cfg.host, proxy_cfg.port)
    if not ok_c then return nil, "socks5 connect failed: " .. tostring(err_c) end

    local ok_g, err_g = sendAll(conn.sock, use_auth and "\005\002\000\002" or "\005\001\000")
    if not ok_g then return nil, "socks5 greeting failed: " .. tostring(err_g) end
    local greet_resp, err_gr = receiveExact(conn.sock, 2)
    if not greet_resp then return nil, "socks5 greeting reply failed: " .. tostring(err_gr) end
    local ver, method = greet_resp:byte(1, 2)
    if ver ~= 5 then return nil, "socks5 unexpected version: " .. tostring(ver) end
    if method == 255 then
        return nil, "socks5 no acceptable auth method"
    elseif method == 2 then
        if not use_auth then return nil, "socks5 server requires authentication" end
        local auth_pkt = string.char(1, #user_str) .. user_str .. string.char(#pass_str) .. pass_str
        local ok_a, err_a = sendAll(conn.sock, auth_pkt)
        if not ok_a then return nil, "socks5 auth send failed: " .. tostring(err_a) end
        local auth_resp, err_ar = receiveExact(conn.sock, 2)
        if not auth_resp then return nil, "socks5 auth reply failed: " .. tostring(err_ar) end
        local sub_ver, status = auth_resp:byte(1, 2)
        if sub_ver ~= 1 or status ~= 0 then return nil, "socks5 authentication rejected" end
    elseif method ~= 0 then
        return nil, "socks5 unsupported auth method: " .. tostring(method)
    end

    -- Destination encoding: IPv4 -> 0x01, IPv6 -> 0x04, ALL domains -> 0x03 (remote DNS).
    local atyp, addr_payload
    local ipv4 = parseIPv4Bytes(target_host)
    if ipv4 then
        atyp, addr_payload = 1, ipv4
    else
        local ipv6 = parseIPv6Bytes(target_host)
        if ipv6 then
            atyp, addr_payload = 4, ipv6
        else
            if #target_host > 255 then return nil, "socks5 domain name exceeds 255 bytes" end
            atyp, addr_payload = 3, string.char(#target_host) .. target_host
        end
    end

    local port_bytes = string.char(math.floor(port_num / 256), port_num % 256)
    local ok_req, err_req = sendAll(conn.sock, string.char(5, 1, 0, atyp) .. addr_payload .. port_bytes)
    if not ok_req then return nil, "socks5 CONNECT send failed: " .. tostring(err_req) end

    local rep_hdr, err_rh = receiveExact(conn.sock, 4)
    if not rep_hdr then return nil, "socks5 CONNECT reply failed: " .. tostring(err_rh) end
    local r_ver, rep, bnd_atyp = rep_hdr:byte(1), rep_hdr:byte(2), rep_hdr:byte(4)
    if r_ver ~= 5 then return nil, "socks5 unexpected reply version: " .. tostring(r_ver) end
    if rep ~= 0 then
        return nil, "socks5 CONNECT rejected: " .. (SOCKS5_REP_NAMES[rep] or ("code " .. tostring(rep)))
    end

    local drain_err
    if bnd_atyp == 1 then
        drain_err = select(2, receiveExact(conn.sock, 6))
    elseif bnd_atyp == 4 then
        drain_err = select(2, receiveExact(conn.sock, 18))
    elseif bnd_atyp == 3 then
        local dlen_b, e1 = receiveExact(conn.sock, 1)
        drain_err = dlen_b and select(2, receiveExact(conn.sock, dlen_b:byte(1) + 2)) or e1
    else
        return nil, "socks5 invalid reply atyp: " .. tostring(bnd_atyp)
    end
    if drain_err then return nil, "socks5 reply drain failed: " .. tostring(drain_err) end
    return true
end

local function makeWrappedSocketFactory(socket_mod, block_timeout, total_timeout, connect_impl)
    return function()
        local raw_sock, sock_err = socket_mod.tcp()
        if not raw_sock then return nil, sock_err end
        local conn = { sock = raw_sock, _block_timeout = block_timeout, _total_timeout = total_timeout }
        function conn:settimeout(val, mode)
            if mode == "t" then self._total_timeout = val elseif mode == "b" then self._block_timeout = val end
            return self.sock:settimeout(val, mode)
        end
        function conn:connect(host, port)
            local ok_call, ok_res, err_res = pcall(connect_impl, self, host, port)
            if not ok_call then
                pcall(self.sock.close, self.sock)
                return nil, tostring(ok_res)
            end
            if not ok_res then
                pcall(self.sock.close, self.sock)
                return nil, err_res
            end
            return 1
        end
        for _i, m in ipairs({ "send", "receive", "close", "shutdown", "setoption", "getfd", "dirty", "getstats", "setstats" }) do
            conn[m] = function(self, ...) return self.sock[m](self.sock, ...) end
        end
        return setmetatable(conn, {
            __index = function(self, key)
                local target = self.sock
                local fn = target and target[key]
                if type(fn) == "function" then
                    return function(receiver, ...)
                        return fn((receiver == self) and self.sock or receiver, ...)
                    end
                end
                return fn
            end,
        })
    end
end

--- Prepare LuaSocket transport options for HTTP plain proxy, HTTP CONNECT + TLS, or SOCKS5/5h.
function ProxyTunnel.prepareTransport(proxy_cfg, target_url, opts, deps, block_timeout, total_timeout)
    opts = type(opts) == "table" and opts or {}
    deps = type(deps) == "table" and deps or {}

    local parsed_proxy, cfg_err = ProxyTunnel.parseConfig(proxy_cfg)
    if not parsed_proxy then return nil, cfg_err or "invalid proxy configuration" end
    local target, target_err = parseTargetUrl(target_url)
    if not target then return nil, target_err end

    local socket_mod = deps.socket_mod or tryRequire("socket")
    if not socket_mod or type(socket_mod.tcp) ~= "function" then return nil, "missing socket module" end
    local ssl_mod = deps.ssl_mod
    if target.scheme == "https" and ssl_mod == nil then ssl_mod = tryRequire("ssl") end
    if target.scheme == "https" and (not ssl_mod or type(ssl_mod.wrap) ~= "function") then
        return nil, "missing ssl module for HTTPS proxy tunnel"
    end

    local hs_timeout = resolveHandshakeTimeout(total_timeout)
    if parsed_proxy.scheme == "http" and target.scheme == "http" then
        return {
            create = makeWrappedSocketFactory(socket_mod, block_timeout, total_timeout, function(conn)
                applyDataTimeouts(conn)
                local ok_c, err_c = conn.sock:connect(parsed_proxy.host, parsed_proxy.port)
                if not ok_c then return nil, "proxy connect failed: " .. tostring(err_c) end
                return true
            end),
            override_uri = target.clean_absolute_uri,
            proxy_auth_header = buildProxyAuthHeader(parsed_proxy),
        }, nil
    end

    if parsed_proxy.scheme == "http" and target.scheme == "https" then
        return {
            create = makeWrappedSocketFactory(socket_mod, block_timeout, total_timeout, function(conn, host, port)
                local t_host = (type(host) == "string" and host ~= "") and host or target.host
                local t_port = tonumber(port) or target.port or 443
                local ok_hs, err_hs = performHttpConnectHandshake(conn, parsed_proxy, t_host, t_port, hs_timeout)
                if not ok_hs then return nil, err_hs end
                return upgradeSocketTls(conn, t_host, opts, ssl_mod)
            end),
            override_uri = nil,
            proxy_auth_header = nil,
        }, nil
    end

    return {
        create = makeWrappedSocketFactory(socket_mod, block_timeout, total_timeout, function(conn, host, port)
            local t_host = (type(host) == "string" and host ~= "") and host or target.host
            local t_port = tonumber(port) or target.port or (target.scheme == "https" and 443 or 80)
            local ok_s5, err_s5 = performSocks5Handshake(conn, parsed_proxy, t_host, t_port, hs_timeout)
            if not ok_s5 then return nil, err_s5 end
            if target.scheme == "https" then return upgradeSocketTls(conn, t_host, opts, ssl_mod) end
            applyDataTimeouts(conn)
            return true
        end),
        override_uri = nil,
        proxy_auth_header = nil,
    }, nil
end

-- ============================================================================
-- Zero-Credential /health Fingerprint Probe (Captive Portal Resistant)
-- ============================================================================

local function buildHealthUrl(server_url)
    if type(server_url) ~= "string" then return nil end
    local trimmed = server_url:match("^%s*(.-)%s*$")
    if trimmed == "" or hasControlChars(trimmed) then return nil end
    local no_qf = trimmed:match("^([^?#]+)") or trimmed
    if not no_qf:match("^[Hh][Tt][Tt][Pp][Ss]?://[^/%s]+") then return nil end
    local clean = no_qf:gsub("/+$", "")
    return clean:sub(-7) == "/health" and clean or (clean .. "/health")
end

local function decodeJsonBody(body, deps)
    if type(body) ~= "string" or body == "" then return nil end
    if type(deps) == "table" and type(deps.json_decode) == "function" then
        local ok, val = pcall(deps.json_decode, body)
        return ok and val or nil
    end
    for _i, name in ipairs({ "rapidjson", "json" }) do
        local mod = tryRequire(name)
        if mod and type(mod.decode) == "function" then
            local ok, val = pcall(mod.decode, body)
            return ok and val or nil
        end
    end
    local trimmed = body:match("^%s*(.-)%s*$")
    if trimmed:sub(1, 1) ~= "{" or trimmed:sub(-1) ~= "}" then return nil end
    local out = {}
    for k, v in trimmed:gmatch('"([^"\\]+)"%s*:%s*"([^"\\]*)"') do out[k] = v end
    for k, v in trimmed:gmatch('"([^"\\]+)"%s*:%s*(%a+)') do
        if v == "true" then out[k] = true elseif v == "false" then out[k] = false end
    end
    return next(out) ~= nil and out or nil
end

local function buildSafeProbeHeaders(raw_headers)
    local out = { Accept = "application/json" }
    if type(raw_headers) == "table" then
        for k, v in pairs(raw_headers) do
            if type(k) == "string" then
                local low = string.lower(k)
                if not PROBE_STRIPPED_HEADERS[low] and not low:find("api%-?key", 1)
                    and not low:find("authorization", 1, true) and not low:find("cookie", 1, true)
                then
                    out[k] = v
                end
            end
        end
    end
    return out
end

--- Construct a sanitized zero-credential /health probe request table.
function ProxyTunnel.buildHealthProbeRequest(server_url, opts, deps)
    opts = type(opts) == "table" and opts or {}
    deps = type(deps) == "table" and deps or {}
    local health_url = buildHealthUrl(server_url)
    if not health_url then return nil, "invalid_server_url" end
    local timeout = tonumber(opts.timeout) or ProxyTunnel.PROXY_AUTO_PROBE_TIMEOUT_SEC
    return {
        url = health_url,
        method = "GET",
        headers = buildSafeProbeHeaders(opts.headers),
        block_timeout = tonumber(opts.block_timeout) or timeout,
        total_timeout = tonumber(opts.total_timeout) or timeout,
        insecure_tls = opts.insecure_tls == true,
        custom_cafile = opts.custom_cafile,
        proxy = nil,
        _direct_probe = true,
        _http = deps.http_mod or opts._http,
        _https = deps.https_mod or opts._https,
        _socket = deps.socket_mod or opts._socket,
        _ssl = deps.ssl_mod or opts._ssl,
        _socketutil = deps.socketutil or opts._socketutil,
        _ltn12 = deps.ltn12 or opts._ltn12,
    }, nil
end

--- Verify strong MangaAlpha /health fingerprint (`status == 200` and `body.service == "mangaalpha"`).
function ProxyTunnel.evaluateHealthResponse(res, deps)
    if type(res) ~= "table" then
        return false, { ok = false, status = nil, reason = "empty_response", error = "empty response" }
    end
    if res.status ~= 200 then
        local reason = res.status and ("http_" .. tostring(res.status)) or "network_error"
        return false, { ok = false, status = res.status, reason = reason, error = res.error or reason }
    end
    local parsed = decodeJsonBody(res.body, deps)
    if type(parsed) == "table" and parsed.service == "mangaalpha" then
        return true, { ok = true, status = 200, service = parsed.service, body = parsed, reason = "direct_health_ok" }
    end
    return false, {
        ok = false, status = 200, reason = "fingerprint_mismatch",
        error = "health response missing service=mangaalpha",
    }
end

--- Execute synchronous zero-credential direct /health fingerprint probe.
function ProxyTunnel.probeDirectHealth(server_url, opts, deps)
    deps = type(deps) == "table" and deps or {}
    local probe_req, req_err = ProxyTunnel.buildHealthProbeRequest(server_url, opts, deps)
    if not probe_req then
        return false, { ok = false, status = nil, reason = req_err, error = req_err }
    end
    local request_sync = deps.request_sync
    if type(request_sync) ~= "function" then
        local transport = tryRequire("net.http_transport")
        request_sync = transport and transport.requestSync or nil
    end
    if type(request_sync) ~= "function" then
        return false, { ok = false, status = nil, reason = "transport_unavailable", error = "transport unavailable" }
    end
    return ProxyTunnel.evaluateHealthResponse(request_sync(probe_req), deps)
end

-- ============================================================================
-- Pool-Level Proxy Router State Machine (used by http_worker.Pool)
-- ============================================================================

local function extractOriginFromUrl(url)
    if type(url) ~= "string" then return nil end
    local trimmed = url:match("^%s*(.-)%s*$")
    local scheme, authority = trimmed:match("^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]+)")
    if not scheme or not authority or authority == "" then return nil end
    local hostport = authority:match("^.*@([^@]+)$") or authority
    return hostport ~= "" and (string.lower(scheme) .. "://" .. hostport) or nil
end

local function cloneReqWithProxy(req_opts, proxy_cfg)
    local out = {}
    for k, v in pairs(req_opts) do out[k] = v end
    out.proxy = proxy_cfg
    return out
end

local function makeErrorResult(err_msg)
    return { ok = false, status = nil, headers = {}, body = nil, sink_path = nil, bytes_written = 0, error = err_msg }
end

function ProxyTunnel.isNetworkLayerError(res)
    if type(res) ~= "table" then return true end
    if res.ok then return false end
    local st = tonumber(res.status)
    return st == nil or st == 0
end

function ProxyTunnel.normalizePoolProxyConfig(proxy_cfg)
    if proxy_cfg == nil or proxy_cfg == false then
        return { mode = "off", cfg = nil, err = nil, server_url = nil, insecure_tls = false, custom_cafile = nil }, true
    end
    local cfg_tbl = type(proxy_cfg) == "string" and { proxy_url = proxy_cfg, proxy_mode = "always" } or proxy_cfg
    if type(cfg_tbl) ~= "table" then
        return {
            mode = "off", cfg = nil, err = "invalid proxy config",
            server_url = nil, insecure_tls = false, custom_cafile = nil,
        }, false
    end
    local raw_mode = cfg_tbl.proxy_mode
    if raw_mode == nil then raw_mode = cfg_tbl.mode end
    local mode = normalizeMode(raw_mode)
    if not mode then
        local has_url = (type(cfg_tbl.proxy_url) == "string" and cfg_tbl.proxy_url ~= "")
            or (type(cfg_tbl.proxy) == "string" and cfg_tbl.proxy ~= "")
            or (type(cfg_tbl.host) == "string" and cfg_tbl.host ~= "")
        mode = (raw_mode == nil and has_url) and "auto" or "off"
    end
    local parsed, parse_err = ProxyTunnel.parseConfig(cfg_tbl)
    if mode == "always" and not parsed and not parse_err then
        parse_err = "proxy configuration missing for always mode"
    end
    local norm = {
        mode = mode,
        cfg = parsed,
        err = parse_err,
        server_url = (type(cfg_tbl.server_url) == "string" and cfg_tbl.server_url ~= "") and cfg_tbl.server_url or nil,
        insecure_tls = cfg_tbl.insecure_tls == true,
        custom_cafile = (type(cfg_tbl.custom_cafile) == "string" and cfg_tbl.custom_cafile ~= "")
            and cfg_tbl.custom_cafile or nil,
    }
    return norm, (mode == "off" or (parsed ~= nil and parse_err == nil))
end

function ProxyTunnel.buildProxyTestRequest(server_url, opts, fallback_cfg, fallback_err)
    opts = type(opts) == "table" and opts or {}
    local test_cfg, cfg_err
    if opts.proxy ~= nil or opts.proxy_url ~= nil or opts.scheme ~= nil then
        test_cfg, cfg_err = ProxyTunnel.parseConfig(opts.proxy or opts)
    else
        test_cfg, cfg_err = fallback_cfg, fallback_err
    end
    if not test_cfg then return nil, cfg_err or "invalid proxy configuration" end
    local probe_req, req_err = ProxyTunnel.buildHealthProbeRequest(server_url, opts)
    if not probe_req then return nil, req_err or "invalid server url" end
    probe_req._direct_probe = nil
    probe_req._bypass_proxy_gate = true
    probe_req.proxy = test_cfg
    if opts.timeout == nil and opts.block_timeout == nil then
        probe_req.block_timeout = ProxyTunnel.PROXY_HANDSHAKE_TIMEOUT_SEC
    end
    if opts.timeout == nil and opts.total_timeout == nil then
        probe_req.total_timeout = ProxyTunnel.PROXY_HANDSHAKE_TIMEOUT_SEC * 2
    end
    return probe_req, nil
end

local PoolRouter = {}
PoolRouter.__index = PoolRouter

--- Create a single-flight pool proxy router (`off` / `auto` / `always`) bound to worker pool hooks.
function ProxyTunnel.newPoolRouter(hooks)
    return setmetatable({
        _h = hooks,
        _mode = "off",
        _cfg = nil,
        _err = nil,
        _server_url = nil,
        _insecure_tls = false,
        _custom_cafile = nil,
        _route = "unknown",
        _probe_ts = nil,
        _probe_gen = 0,
        _probe_in_flight = false,
        _probe_task_id = nil,
        _pending = {},
        _direct_net_errors = 0,
    }, PoolRouter)
end

function PoolRouter:getProbeTaskId()
    return self._probe_task_id
end

function PoolRouter:hasPending()
    return #self._pending > 0
end

function PoolRouter:onProbeCancelled(probe_id)
    if probe_id ~= nil and self._probe_task_id ~= probe_id then
        return false
    end
    self._probe_in_flight = false
    self._probe_task_id = nil
    self._probe_gen = self._probe_gen + 1
    if #self._pending > 0 and not self._h.is_closed() then
        self:_flushPendingForCurrentMode()
    end
    return true
end

function PoolRouter:invalidate()
    self._probe_gen = self._probe_gen + 1
    self._route = "unknown"
    self._probe_ts = nil
    self._direct_net_errors = 0
end

function PoolRouter:getState()
    return {
        mode = self._mode,
        route = self._route,
        configured = self._cfg ~= nil,
        valid = (self._cfg ~= nil and self._err == nil),
        error = self._err,
        scheme = self._cfg and self._cfg.scheme or nil,
        probe_in_flight = self._probe_in_flight,
        last_probe_ts = self._probe_ts,
        direct_net_errors = self._direct_net_errors,
        pending_count = #self._pending,
    }
end

function PoolRouter:_isProbeFresh()
    if self._route == "unknown" or self._probe_ts == nil or self._direct_net_errors >= 2 then
        return false
    end
    return (self._h.clock() - self._probe_ts) < ProxyTunnel.PROXY_AUTO_PROBE_TTL_SEC
end

function PoolRouter:_flushPendingForCurrentMode()
    if self._mode == "auto" and self._cfg ~= nil then
        if not self._probe_in_flight and #self._pending > 0 then
            self:_startProbe(self._pending[1].req_opts)
        end
        return
    end
    local pending = self._pending
    self._pending = {}
    for i = 1, #pending do
        local item = pending[i]
        if not item.cancelled then
            if self._mode == "always" then
                if self._cfg and not self._err then
                    self._h.enqueue_raw(
                        item.id, item.lane, cloneReqWithProxy(item.req_opts, self._cfg), item.on_done, item.on_progress
                    )
                elseif type(item.on_done) == "function" then
                    pcall(item.on_done, makeErrorResult(self._err or "proxy configuration missing or invalid"))
                end
            else
                self._h.enqueue_raw(item.id, item.lane, item.req_opts, item.on_done, item.on_progress)
            end
        end
    end
end

function PoolRouter:setConfig(proxy_cfg)
    local norm, ok_cfg = ProxyTunnel.normalizePoolProxyConfig(proxy_cfg)
    self._mode = norm.mode
    self._cfg = norm.cfg
    self._err = norm.err
    self._server_url = norm.server_url
    self._insecure_tls = norm.insecure_tls
    self._custom_cafile = norm.custom_cafile
    self:invalidate()
    if #self._pending > 0 and not self._h.is_closed() then
        self:_flushPendingForCurrentMode()
    end
    return ok_cfg, self._err
end

function PoolRouter:_enqueueAutoDirect(job_id, lane, req_opts, on_done, on_progress, already_retried)
    local dispatched_req = cloneReqWithProxy(req_opts, nil)
    dispatched_req.lane = lane
    local wrapped_done = function(res)
        if not ProxyTunnel.isNetworkLayerError(res) then
            self._direct_net_errors = 0
            if type(on_done) == "function" then pcall(on_done, res) end
            return
        end
        self._direct_net_errors = self._direct_net_errors + 1
        if not already_retried and req_opts._no_proxy_retry ~= true and not self._h.is_closed()
            and self._mode == "auto" and self._cfg ~= nil
        then
            self._route, self._probe_ts = "unknown", nil
            -- Preserve Pool:promoteToInteractive lane upgrades recorded on dispatched_req.
            local cur_lane = dispatched_req.lane or lane
            local pending_req = req_opts
            if type(req_opts) == "table" and req_opts.lane ~= cur_lane then
                pending_req = cloneReqWithProxy(req_opts, req_opts.proxy)
                pending_req.lane = cur_lane
            end
            local item = {
                id = job_id, lane = cur_lane, req_opts = pending_req, on_done = on_done, on_progress = on_progress,
                retry_only_on_proxy = true, fallback_res = res, cancelled = false,
            }
            if cur_lane == self._h.lane_interactive then
                local insert_pos = #self._pending + 1
                for j = 1, #self._pending do
                    if self._pending[j].lane ~= self._h.lane_interactive then
                        insert_pos = j
                        break
                    end
                end
                table.insert(self._pending, insert_pos, item)
            else
                self._pending[#self._pending + 1] = item
            end
            if not self._probe_in_flight then self:_startProbe(pending_req) end
            return
        end
        if self._direct_net_errors >= 2 then
            self._route, self._probe_ts = "unknown", nil
        end
        if type(on_done) == "function" then pcall(on_done, res) end
    end
    return self._h.enqueue_raw(job_id, lane, dispatched_req, wrapped_done, on_progress)
end

function PoolRouter:_finishProbe(gen, is_direct)
    if self._h.is_closed() or gen ~= self._probe_gen then return end
    self._route = is_direct and "direct" or "proxy"
    self._probe_ts = self._h.clock()
    self._direct_net_errors = 0
    local pending = self._pending
    self._pending = {}
    for i = 1, #pending do
        local item = pending[i]
        if not item.cancelled then
            if self._route == "direct" then
                if item.retry_only_on_proxy then
                    if type(item.on_done) == "function" then pcall(item.on_done, item.fallback_res) end
                else
                    self:_enqueueAutoDirect(item.id, item.lane, item.req_opts, item.on_done, item.on_progress, false)
                end
            elseif self._cfg then
                self._h.enqueue_raw(
                    item.id, item.lane, cloneReqWithProxy(item.req_opts, self._cfg), item.on_done, item.on_progress
                )
            elseif type(item.on_done) == "function" then
                pcall(item.on_done, makeErrorResult(self._err or "proxy configuration missing"))
            end
        end
    end
end

function PoolRouter:_startProbe(sample_req)
    if self._h.is_closed() or self._probe_in_flight then return end
    self._probe_in_flight = true
    local gen = self._probe_gen
    local s = type(sample_req) == "table" and sample_req or nil
    local base_url = self._server_url or (s and extractOriginFromUrl(s.url))
    local probe_req = base_url and ProxyTunnel.buildHealthProbeRequest(base_url, {
        insecure_tls = self._insecure_tls or (s ~= nil and s.insecure_tls == true),
        custom_cafile = self._custom_cafile or (s and s.custom_cafile or nil),
        _http = s and s._http, _https = s and s._https, _socket = s and s._socket,
        _ssl = s and s._ssl, _socketutil = s and s._socketutil, _ltn12 = s and s._ltn12,
    }) or nil
    if not probe_req then
        self._probe_in_flight = false
        self._probe_task_id = nil
        self:_finishProbe(gen, false)
        return
    end
    local probe_id = self._h.alloc_id()
    self._probe_task_id = probe_id
    probe_req.lane = self._h.lane_interactive
    probe_req._is_router_probe = true
    self._h.enqueue_raw(probe_id, self._h.lane_interactive, probe_req, function(res)
        if self._probe_task_id == probe_id then
            self._probe_in_flight = false
            self._probe_task_id = nil
        end
        if self._h.is_closed() then return end
        if gen ~= self._probe_gen then
            if #self._pending > 0 then self:_flushPendingForCurrentMode() end
            return
        end
        self:_finishProbe(gen, ProxyTunnel.evaluateHealthResponse(res))
    end, nil)
end

function PoolRouter:enqueue(lane, req_opts, on_done, on_progress)
    if req_opts._direct_probe == true or req_opts._bypass_proxy_gate == true or self._mode == "off" then
        return self._h.enqueue_raw(self._h.alloc_id(), lane, req_opts, on_done, on_progress)
    end
    if self._mode == "always" then
        if not self._cfg or self._err then
            if type(on_done) == "function" then
                pcall(on_done, makeErrorResult(self._err or "proxy configuration missing or invalid"))
            end
            return nil
        end
        return self._h.enqueue_raw(
            self._h.alloc_id(), lane, cloneReqWithProxy(req_opts, self._cfg), on_done, on_progress
        )
    end
    if not self._cfg and not self._err then
        return self._h.enqueue_raw(self._h.alloc_id(), lane, cloneReqWithProxy(req_opts, nil), on_done, on_progress)
    end
    local task_id = self._h.alloc_id()
    if self._probe_in_flight or not self:_isProbeFresh() then
        self._pending[#self._pending + 1] = {
            id = task_id, lane = lane, req_opts = req_opts, on_done = on_done, on_progress = on_progress,
            retry_only_on_proxy = false, cancelled = false,
        }
        if not self._probe_in_flight then self:_startProbe(req_opts) end
        return task_id
    end
    if self._route == "proxy" then
        if not self._cfg then
            if type(on_done) == "function" then
                pcall(on_done, makeErrorResult(self._err or "proxy configuration invalid"))
            end
            return nil
        end
        return self._h.enqueue_raw(task_id, lane, cloneReqWithProxy(req_opts, self._cfg), on_done, on_progress)
    end
    return self:_enqueueAutoDirect(task_id, lane, req_opts, on_done, on_progress, false)
end

function PoolRouter:testConnection(server_url, opts, cb)
    if type(opts) == "function" and cb == nil then cb, opts = opts, {} end
    local start_t = self._h.clock()
    local probe_req, req_err = ProxyTunnel.buildProxyTestRequest(server_url, opts, self._cfg, self._err)
    if not probe_req then
        if type(cb) == "function" then
            pcall(cb, { ok = false, status = nil, error = req_err, elapsed_ms = 0, via_proxy = true })
        end
        return nil
    end
    probe_req.lane = self._h.lane_interactive
    return self:enqueue(self._h.lane_interactive, probe_req, function(res)
        local ok_h, detail = ProxyTunnel.evaluateHealthResponse(res)
        if type(cb) == "function" then
            pcall(cb, {
                ok = ok_h, status = res and res.status or nil,
                service = detail and detail.service or nil, reason = detail and detail.reason or nil,
                error = ok_h and nil or (detail and detail.error or (res and res.error) or "proxy test failed"),
                elapsed_ms = math.floor(((self._h.clock() - start_t) * 1000) + 0.5), via_proxy = true,
            })
        end
    end, nil)
end

function PoolRouter:cancel(task_id)
    for i = 1, #self._pending do
        if self._pending[i].id == task_id then
            self._pending[i].cancelled = true
            table.remove(self._pending, i)
            return true
        end
    end
    return false
end

function PoolRouter:promoteToInteractive(task_id)
    if task_id == nil then
        return false, "not_found"
    end
    for i = 1, #self._pending do
        local item = self._pending[i]
        if item.id == task_id and not item.cancelled then
            if item.lane == self._h.lane_interactive then
                return true, "already_interactive"
            end
            if item.lane == self._h.lane_prefetch then
                item.lane = self._h.lane_interactive
                if type(item.req_opts) == "table" then
                    item.req_opts.lane = self._h.lane_interactive
                end
                table.remove(self._pending, i)
                local insert_pos = #self._pending + 1
                for j = 1, #self._pending do
                    if self._pending[j].lane ~= self._h.lane_interactive then
                        insert_pos = j
                        break
                    end
                end
                table.insert(self._pending, insert_pos, item)
                return true, "promoted_router"
            end
            return false, "not_found"
        end
    end
    return false, "not_found"
end

function PoolRouter:cancelLane(norm_lane)
    local count = 0
    for i = #self._pending, 1, -1 do
        if self._pending[i].lane == norm_lane then
            self._pending[i].cancelled = true
            table.remove(self._pending, i)
            count = count + 1
        end
    end
    return count
end

function PoolRouter:cancelAll()
    local count = #self._pending
    for i = 1, count do self._pending[i].cancelled = true end
    self._pending = {}
    self._probe_gen = self._probe_gen + 1
    self._probe_in_flight = false
    self._probe_task_id = nil
    return count
end

function PoolRouter:countPendingByLane()
    local pi, pp, pd = 0, 0, 0
    for i = 1, #self._pending do
        local pl = self._pending[i].lane
        if pl == self._h.lane_interactive then
            pi = pi + 1
        elseif pl == self._h.lane_prefetch then
            pp = pp + 1
        elseif pl == self._h.lane_download then
            pd = pd + 1
        end
    end
    return pi, pp, pd
end

-- ============================================================================
-- Case-Insensitive Proxy URL & Credential Redaction (INVARIANT §1.5)
-- ============================================================================

local function ciPattern(word)
    local out = {}
    for i = 1, #word do
        local ch = word:sub(i, i)
        if ch:match("%a") then
            out[#out + 1] = "[" .. ch:upper() .. ch:lower() .. "]"
        elseif ch:match("[%(%)%.%%%+%-%*%?%[%]%^%$]") then
            out[#out + 1] = "%" .. ch
        else
            out[#out + 1] = ch
        end
    end
    return table.concat(out)
end

local function replaceLiteral(text, needle, replacement, case_insensitive)
    if type(text) ~= "string" or type(needle) ~= "string" or needle == "" then return text end
    local hay = case_insensitive and text:lower() or text
    local target = case_insensitive and needle:lower() or needle
    local out, pos = {}, 1
    while true do
        local s, e = hay:find(target, pos, true)
        if not s then
            out[#out + 1] = text:sub(pos)
            break
        end
        out[#out + 1], out[#out + 2], pos = text:sub(pos, s - 1), replacement, e + 1
    end
    return table.concat(out)
end

local PAT_PROXY_AUTH_HDR = ciPattern("proxy-authorization")
local PAT_SOCKS5_URL = "([Ss][Oo][Cc][Kk][Ss]5[Hh]?)://([^%s\"'|;,%)]+)"
local PAT_PROXY_CTX_URL = "(" .. ciPattern("proxy") .. "[ \t:=]+)([Hh][Tt][Tt][Pp][Ss]?://[^%s\"'|;,%)]+)"

--- Redact a single proxy URL to `<scheme>://<redacted-proxy>` (stripping user:pass, host, port).
function ProxyTunnel.redactProxyUrl(raw_url)
    if raw_url == nil then return nil end
    local trimmed = tostring(raw_url):match("^%s*(.-)%s*$")
    if trimmed == "" then return "" end
    local scheme = trimmed:match("^([A-Za-z][A-Za-z0-9+.-]*)://")
    return scheme and (string.lower(scheme) .. "://<redacted-proxy>") or "<redacted-proxy>"
end

local function trimUrlPunctuation(token)
    local core, suffix = token, ""
    while #core > 0 do
        if core:sub(-16) == "<redacted-proxy>" or core:sub(-10) == "[REDACTED]" then break end
        local last = core:sub(-1)
        if last == "." or last == "," or last == ";" or last == ")" or last == "]" or last == ">" then
            suffix, core = last .. suffix, core:sub(1, -2)
        else
            break
        end
    end
    return core, suffix
end

local function isLoopbackHost(host)
    if type(host) ~= "string" then return false end
    local low = string.lower(host)
    return low == "127.0.0.1" or low == "localhost" or low == "::1" or low == "[::1]"
end

--- Scrub proxy URLs, Proxy-Authorization headers, proxy KV credentials, and optional runtime proxy secrets.
function ProxyTunnel.redactProxyText(text, proxy_secrets)
    if text == nil then return "" end
    local s = tostring(text)
    if s == "" then return "" end

    s = s:gsub(PAT_SOCKS5_URL, function(scheme, rest)
        local suffix = select(2, trimUrlPunctuation(rest))
        return string.lower(scheme) .. "://<redacted-proxy>" .. suffix
    end)

    for _i, qpat in ipairs({
        '(%[?)(["\'])([A-Za-z0-9_%-]+)(["\'])(%]?%s*[:=]%s*)(")([^"\r\n]*)(")',
        "(%[?)([\"'])([A-Za-z0-9_%-]+)([\"'])(%]?%s*[:=]%s*)(')([^'\r\n]*)(')",
    }) do
        s = s:gsub(qpat, function(lb, q1, key, q2, sep, q3, val, q4)
            local lk = string.lower(key)
            if PROXY_SECRET_KEYS[lk] then
                return lb .. q1 .. key .. q2 .. sep .. q3 .. "[REDACTED]" .. q4
            end
            if PROXY_URL_KEYS[lk] and val ~= "" then
                return lb .. q1 .. key .. q2 .. sep .. q3 .. ProxyTunnel.redactProxyUrl(val) .. q4
            end
            return lb .. q1 .. key .. q2 .. sep .. q3 .. val .. q4
        end)
    end

    local padded = "\n" .. s
    padded = padded:gsub("([^%w_%-\"'])(" .. PAT_PROXY_AUTH_HDR .. ")([ \t]*:[ \t]*)([^\r\n]+)", "%1%2%3[REDACTED]")
    s = padded:sub(2)

    s = s:gsub("([A-Za-z][A-Za-z0-9_%-]*)([ \t]*=[ \t]*)([^&%s;,%)\"'\r\n]+)", function(key, eq, val)
        local lk = string.lower(key)
        if PROXY_SECRET_KEYS[lk] then
            if val == "[REDACTED]" then return key .. eq .. val end
            return key .. eq .. "[REDACTED]" .. select(2, trimUrlPunctuation(val))
        end
        if PROXY_URL_KEYS[lk] then
            local core, suffix = trimUrlPunctuation(val)
            return key .. eq .. ProxyTunnel.redactProxyUrl(core) .. suffix
        end
        return key .. eq .. val
    end)

    s = s:gsub(PAT_PROXY_CTX_URL, function(prefix, url_tok)
        local core, suffix = trimUrlPunctuation(url_tok)
        return prefix .. ProxyTunnel.redactProxyUrl(core) .. suffix
    end)

    s = s:gsub("([A-Za-z][A-Za-z0-9%+%.%-]*://)([^/%s%?#'\"\r\n<>]+@)", "%1[REDACTED]@")

    if type(proxy_secrets) == "table" then
        local parsed = ProxyTunnel.parseConfig(proxy_secrets)
        local raw_pu = proxy_secrets.proxy_url or proxy_secrets.proxy
        if type(raw_pu) == "string" and raw_pu ~= "" then
            s = replaceLiteral(s, raw_pu, ProxyTunnel.redactProxyUrl(raw_pu), true)
        end
        local pp = proxy_secrets.proxy_password or (parsed and parsed.password)
        if type(pp) == "string" and pp ~= "" then
            s = replaceLiteral(s, pp, "[REDACTED]", false)
        end
        if parsed then
            if type(parsed.username) == "string" and parsed.username ~= ""
                and type(parsed.password) == "string" and parsed.password ~= ""
            then
                s = replaceLiteral(s, parsed.username .. ":" .. parsed.password, "[REDACTED]", false)
            end
            local b64_hdr = buildProxyAuthHeader(parsed)
            if b64_hdr then
                s = replaceLiteral(s, b64_hdr, "[REDACTED]", false)
                local b64_tok = b64_hdr:sub(7)
                if #b64_tok >= 4 then s = replaceLiteral(s, b64_tok, "[REDACTED]", false) end
            end
            local host_port = parsed.host:find(":", 1, true)
                and ("[" .. parsed.host .. "]:" .. tostring(parsed.port))
                or (parsed.host .. ":" .. tostring(parsed.port))
            s = replaceLiteral(s, host_port, "<redacted-proxy>", true)
            if #parsed.host >= 3 and not isLoopbackHost(parsed.host) then
                s = replaceLiteral(s, parsed.host, "<redacted-proxy>", true)
            end
        end
    end
    return s
end

return ProxyTunnel
