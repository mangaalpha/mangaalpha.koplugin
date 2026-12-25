--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Diagnostic ring logger, mandatory secret/LAN redactor, cross-platform
crash.log tail collector, 62 KiB post-JSON payload gate, and /api/v1/eink/probe
reporter (UD-04, AT-07, INVARIANT §1.5 & §1.6).
--]]--

-- INVARIANT(§1.5, §1.6)

local DiagLogger = {}
DiagLogger.__index = DiagLogger

-- Locked by docs/DECISIONS.md (AT-07): ring report ceiling, post-JSON payload cap, crash tail & cooldown.
DiagLogger.DIAG_MAX_REPORT_BYTES = 49152
DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES = 63488
DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES = 16384
DiagLogger.DIAG_AUTO_REPORT_COOLDOWN_SEC = 60

local DEFAULT_RING_CAPACITY = 300
local MAX_FIELD_BYTES = 256
local JSON_ENVELOPE_OVERHEAD_BYTES = 38 -- #('{"deviceId":"","label":"","report":""}')

local unpack_fn = unpack

local function noop() end

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    return nil
end

local ProxyTunnel = safeRequire("net.proxy_tunnel") or safeRequire("net/proxy_tunnel")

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

local REDACT_HEADER_PATTERNS = {
    ciPattern("x-api-key"),
    ciPattern("authorization"),
    ciPattern("proxy-authorization"),
    ciPattern("set-cookie"),
    ciPattern("cookie"),
}

local SENSITIVE_KV_EXACT = {
    ["api_key"] = true,
    ["apikey"] = true,
    ["api-key"] = true,
    ["x-api-key"] = true,
    ["x_api_key"] = true,
    ["authorization"] = true,
    ["proxy-authorization"] = true,
    ["cookie"] = true,
    ["set-cookie"] = true,
    ["token"] = true,
    ["access_token"] = true,
    ["refresh_token"] = true,
    ["auth_token"] = true,
    ["id_token"] = true,
    ["session_token"] = true,
    ["password"] = true,
    ["passwd"] = true,
    ["secret"] = true,
    ["client_secret"] = true,
    ["api_secret"] = true,
}

local function isSensitiveKey(key)
    local lk = key:lower()
    if SENSITIVE_KV_EXACT[lk] then
        return true
    end
    if lk:match("^api_?key$") or lk:match("_api_?key$") then
        return true
    end
    if lk:match("_token$") or lk:match("%-token$") then
        return true
    end
    if lk:match("_password$") or lk:match("%-password$") or lk:match("_passwd$") then
        return true
    end
    if lk:match("_secret$") or lk:match("%-secret$") then
        return true
    end
    return false
end

local function replaceLiteral(text, needle, replacement, case_insensitive)
    if type(text) ~= "string" or type(needle) ~= "string" or needle == "" then
        return text
    end
    local haystack = case_insensitive and text:lower() or text
    local target = case_insensitive and needle:lower() or needle
    local out = {}
    local pos = 1
    while true do
        local s, e = haystack:find(target, pos, true)
        if not s then
            out[#out + 1] = text:sub(pos)
            break
        end
        out[#out + 1] = text:sub(pos, s - 1)
        out[#out + 1] = replacement
        pos = e + 1
    end
    return table.concat(out)
end

local function isPrivateIPv4(a, b, c, d)
    if not (a and b and c and d) then
        return false
    end
    if a < 0 or a > 255 or b < 0 or b > 255 or c < 0 or c > 255 or d < 0 or d > 255 then
        return false
    end
    if a == 10 then
        return true
    end
    if a == 192 and b == 168 then
        return true
    end
    if a == 172 and b >= 16 and b <= 31 then
        return true
    end
    if a == 100 and b >= 64 and b <= 127 then
        return true
    end
    if a == 169 and b == 254 then
        return true
    end
    return false
end

local function isPrivateHostSuffix(host)
    local lh = host:lower()
    if lh:sub(-6) == ".local" then
        return true
    end
    if lh:sub(-4) == ".lan" then
        return true
    end
    if lh:sub(-10) == ".home.arpa" then
        return true
    end
    if lh:sub(-9) == ".internal" then
        return true
    end
    if lh:sub(-7) == ".ts.net" then
        return true
    end
    return false
end

local function extractUrlSensitiveParts(url)
    if type(url) ~= "string" then
        return nil
    end
    local trimmed = url:match("^%s*(.-)%s*$")
    if trimmed == "" then
        return nil
    end
    local rest = trimmed:gsub("^[A-Za-z][A-Za-z0-9%+%.%-]*://", "")
    local authority = rest:match("^([^/%?#]+)")
    if not authority or authority == "" then
        return nil
    end
    local userinfo, hostport = authority:match("^(.*)@([^@]+)$")
    local secrets_literals = {}
    if userinfo and hostport then
        if userinfo ~= "" then
            secrets_literals[#secrets_literals + 1] = userinfo
        end
        local pass = userinfo:match("^[^:]*:(.+)$")
        if pass and pass ~= "" then
            secrets_literals[#secrets_literals + 1] = pass
        end
        authority = hostport
    end
    local host
    local ipv6 = authority:match("^%[([^%]]+)%]")
    if ipv6 then
        host = ipv6
    else
        host = authority:match("^([^:]+):%d+$") or authority
    end
    return {
        authority = authority,
        host = host,
        userinfo_literals = secrets_literals,
    }
end

local function isPrivateIPv6(addr)
    if type(addr) ~= "string" or addr == "" then
        return false
    end
    local base = addr:match("^([^%%]+)") or addr
    if not base:find(":", 1, true) then
        return false
    end
    if base:find(":::", 1, true) then
        return false
    end
    local dbl_s, dbl_e = base:find("::", 1, true)
    if dbl_s and base:find("::", dbl_e + 1, true) then
        return false
    end

    local function countGroups(part)
        if part == "" then
            return 0, nil
        end
        local count = 0
        local first_group = nil
        local pos = 1
        local len = #part
        while pos <= len do
            local next_colon = part:find(":", pos, true)
            local seg = next_colon and part:sub(pos, next_colon - 1) or part:sub(pos)
            if seg == "" then
                return nil, nil
            end
            if not next_colon and seg:find(".", 1, true) then
                local a, b, c, d = seg:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
                a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
                if not (a and b and c and d
                    and a >= 0 and a <= 255 and b >= 0 and b <= 255
                    and c >= 0 and c <= 255 and d >= 0 and d <= 255) then
                    return nil, nil
                end
                count = count + 2
            else
                if not seg:match("^[0-9A-Fa-f][0-9A-Fa-f]?[0-9A-Fa-f]?[0-9A-Fa-f]?$") then
                    return nil, nil
                end
                if first_group == nil then
                    first_group = seg
                end
                count = count + 1
            end
            if not next_colon then
                break
            end
            pos = next_colon + 1
            if pos > len then
                return nil, nil
            end
        end
        return count, first_group
    end

    local first_group
    if dbl_s then
        local left = base:sub(1, dbl_s - 1)
        local right = base:sub(dbl_e + 1)
        local lc, lf = countGroups(left)
        if lc == nil then
            return false
        end
        local rc = countGroups(right)
        if rc == nil or (lc + rc) >= 8 then
            return false
        end
        first_group = lf
    else
        local c, f = countGroups(base)
        if c ~= 8 then
            return false
        end
        first_group = f
    end

    if type(first_group) ~= "string" then
        return false
    end
    local fg = first_group:lower()
    -- Unique local IPv6 (fc00::/7, covering fc00::/8 & fd00::/8) and link-local (fe80::/10).
    if fg:match("^f[cd][0-9a-f][0-9a-f]$") or fg:match("^fe[89ab][0-9a-f]$") then
        return true
    end
    return false
end

local function redactPrivateIPsAndHosts(text)
    -- Scrub bracketed private IPv6 endpoints ([fc00::/7], [fd00::/8], [fe80::/10], optional zone & port)
    -- BEFORE IPv4 scrubbing so IPv4-embedded IPv6 literals are redacted atomically.
    local out = text:gsub("%[([0-9A-Fa-f:%.]+[^%]%s]*)%](:?)(%d*)", function(raw_inner, colon, port_digits)
        local base, zone = raw_inner:match("^([^%%]+)(%%[A-Za-z0-9_%-%.]+)$")
        if zone == nil and raw_inner:find("%", 1, true) then
            return "[" .. raw_inner .. "]" .. colon .. port_digits
        end
        if isPrivateIPv6(base or raw_inner) then
            if colon == ":" and port_digits ~= "" then
                return "[REDACTED_HOST]"
            end
            return "[REDACTED_HOST]" .. colon .. port_digits
        end
        return "[" .. raw_inner .. "]" .. colon .. port_digits
    end)

    -- Scrub unbracketed private IPv6 with zone ID (e.g. fe80::1%wlan0, fe80::1%25eth0).
    out = out:gsub("()([Ff][CcDdEe][0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f:%.]+%%[A-Za-z0-9_%-%.]+)()",
        function(s_pos, token, e_pos)
            local prev_ch = s_pos > 1 and out:sub(s_pos - 1, s_pos - 1) or ""
            local next_ch = e_pos <= #out and out:sub(e_pos, e_pos) or ""
            if prev_ch:match("[%w:%-_]") or next_ch:match("[%w_%-]") then
                return token
            end
            local core = token
            local suffix = ""
            while #core > 0 and core:sub(-1):match("[%.%:]") do
                suffix = core:sub(-1) .. suffix
                core = core:sub(1, -2)
            end
            local base = core:match("^([^%%]+)")
            if isPrivateIPv6(base) then
                return "[REDACTED_HOST]" .. suffix
            end
            return token
        end
    )

    -- Scrub unbracketed private IPv6 (fc00::/7, fd00::/8, fe80::/10).
    out = out:gsub("()([Ff][CcDdEe][0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f:%.]+)()", function(s_pos, token, e_pos)
        local prev_ch = s_pos > 1 and out:sub(s_pos - 1, s_pos - 1) or ""
        local next_ch = e_pos <= #out and out:sub(e_pos, e_pos) or ""
        if prev_ch:match("[%w:%-_]") or next_ch:match("[%w_%-]") then
            return token
        end
        local core = token
        local suffix = ""
        while #core > 0 do
            local last_ch = core:sub(-1)
            if last_ch == "." then
                suffix = "." .. suffix
                core = core:sub(1, -2)
            elseif last_ch == ":" and core:sub(-2) ~= "::" then
                suffix = ":" .. suffix
                core = core:sub(1, -2)
            else
                break
            end
        end
        if isPrivateIPv6(core) then
            return "[REDACTED_HOST]" .. suffix
        end
        return token
    end)

    -- Scrub RFC1918 / CGNAT / link-local IPv4 endpoints without clobbering versions like v10.0.1.2.
    out = out:gsub("()(%d+%.%d+%.%d+%.%d+)(:?)(%d*)()", function(s_pos, ip, colon, port_digits, e_pos)
        local prev_ch = s_pos > 1 and out:sub(s_pos - 1, s_pos - 1) or ""
        local next_ch = e_pos <= #out and out:sub(e_pos, e_pos) or ""
        local suffix = colon .. port_digits
        if prev_ch:match("[%w%.]") or next_ch:match("[%d%.]") then
            return ip .. suffix
        end
        local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        if isPrivateIPv4(tonumber(a), tonumber(b), tonumber(c), tonumber(d)) then
            if colon == ":" and port_digits ~= "" then
                return "[REDACTED_HOST]"
            end
            return "[REDACTED_HOST]" .. suffix
        end
        return ip .. suffix
    end)

    -- Scrub private mDNS/LAN hostnames (*.local, *.lan, *.home.arpa, *.internal, *.ts.net).
    out = out:gsub("()([A-Za-z0-9][A-Za-z0-9%-%.]*%.[A-Za-z][A-Za-z0-9%-]*)(:?)(%d*)()",
        function(s_pos, host, colon, port_digits, e_pos)
            local prev_ch = s_pos > 1 and out:sub(s_pos - 1, s_pos - 1) or ""
            local next_ch = e_pos <= #out and out:sub(e_pos, e_pos) or ""
            local suffix = colon .. port_digits
            if prev_ch:match("[%w_%-%.]") or next_ch:match("[%w_%-]") then
                return host .. suffix
            end
            if isPrivateHostSuffix(host) then
                if colon == ":" and port_digits ~= "" then
                    return "[REDACTED_HOST]"
                end
                return "[REDACTED_HOST]" .. suffix
            end
            return host .. suffix
        end
    )
    return out
end

local function serializeExtra(extra, depth, seen)
    if extra == nil then
        return nil
    end
    local t = type(extra)
    if t == "string" then
        return extra
    end
    if t ~= "table" then
        return tostring(extra)
    end
    depth = depth or 0
    if depth >= 3 then
        return "{...}"
    end
    seen = seen or {}
    if seen[extra] then
        return "{<cycle>}"
    end
    seen[extra] = true
    local keys = {}
    for k in pairs(extra) do
        keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
    end)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        local v = serializeExtra(extra[k], depth + 1, seen)
        parts[#parts + 1] = tostring(k) .. "=" .. tostring(v)
    end
    seen[extra] = nil
    return "{" .. table.concat(parts, ", ") .. "}"
end

local function jsonEscapeString(s)
    return (s:gsub('[%z\1-\31\127"\\/]', function(ch)
        local b = ch:byte(1)
        if b == 34 then
            return '\\"'
        elseif b == 92 then
            return "\\\\"
        elseif b == 47 then
            return "\\/"
        elseif b == 8 then
            return "\\b"
        elseif b == 9 then
            return "\\t"
        elseif b == 10 then
            return "\\n"
        elseif b == 12 then
            return "\\f"
        elseif b == 13 then
            return "\\r"
        end
        return string.format("\\u%04X", b)
    end))
end

local function jsonEscapedByteLen(s)
    local extra = 0
    for i = 1, #s do
        local b = s:byte(i)
        if b == 34 or b == 92 or b == 47 or b == 8 or b == 9 or b == 10 or b == 12 or b == 13 then
            extra = extra + 1
        elseif b < 32 or b == 127 then
            extra = extra + 5
        end
    end
    return #s + extra
end

function DiagLogger.encodeProbeJson(device_id, label, report)
    return '{"deviceId":"' .. jsonEscapeString(tostring(device_id or ""))
        .. '","label":"' .. jsonEscapeString(tostring(label or ""))
        .. '","report":"' .. jsonEscapeString(tostring(report or "")) .. '"}'
end

local function measureProbeJsonBytes(device_id, label, report, custom_json_encode)
    local conservative = JSON_ENVELOPE_OVERHEAD_BYTES
        + jsonEscapedByteLen(device_id)
        + jsonEscapedByteLen(label)
        + jsonEscapedByteLen(report)
    if type(custom_json_encode) == "function" then
        local ok, encoded = pcall(custom_json_encode, {
            deviceId = device_id,
            label = label,
            report = report,
        })
        if ok and type(encoded) == "string" and #encoded > conservative then
            return #encoded
        end
    end
    return conservative
end

local function trimUtf8Suffix(s, max_bytes)
    if #s <= max_bytes then
        return s
    end
    if max_bytes <= 0 then
        return ""
    end
    local start_idx = #s - max_bytes + 1
    -- Advance past UTF-8 continuation bytes (0x80..0xBF) so we never split a codepoint.
    local limit = math.min(#s, start_idx + 3)
    while start_idx <= limit do
        local b = s:byte(start_idx)
        if not b or b < 128 or b >= 192 then
            break
        end
        start_idx = start_idx + 1
    end
    if start_idx > #s then
        return ""
    end
    return s:sub(start_idx)
end

local function trimUtf8Prefix(s, max_bytes)
    if #s <= max_bytes then
        return s
    end
    if max_bytes <= 0 then
        return ""
    end
    local end_idx = max_bytes
    -- If the next byte is a UTF-8 continuation byte, step back to before the leading byte.
    local next_b = s:byte(end_idx + 1)
    if next_b and next_b >= 128 and next_b < 192 then
        while end_idx > 0 do
            local b = s:byte(end_idx)
            end_idx = end_idx - 1
            if b and (b < 128 or b >= 192) then
                break
            end
        end
    end
    if end_idx <= 0 then
        return ""
    end
    return s:sub(1, end_idx)
end

local function parseMeminfo(content)
    if type(content) ~= "string" or content == "" then
        return 0, 0
    end
    local total_kb = tonumber(content:match("MemTotal:%s*(%d+)%s*kB"))
    local avail_kb = tonumber(content:match("MemAvailable:%s*(%d+)%s*kB"))
    if not avail_kb then
        avail_kb = tonumber(content:match("MemFree:%s*(%d+)%s*kB"))
    end
    local ram_mb = total_kb and math.floor(total_kb / 1024) or 0
    local ram_avail_mb = avail_kb and math.floor(avail_kb / 1024) or 0
    return ram_mb, ram_avail_mb
end

local function readFileSafe(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local fh = io.open(path, "rb")
    if not fh then
        return nil
    end
    local ok, content = pcall(fh.read, fh, "*a")
    fh:close()
    if ok then
        return content
    end
    return nil
end

function DiagLogger.new(opts)
    opts = opts or {}
    local cap = math.floor(tonumber(opts.capacity or opts.max_entries) or DEFAULT_RING_CAPACITY)
    if cap < 1 then
        cap = 1
    end
    local self = setmetatable({
        _capacity = cap,
        _ring = {},
        _write_idx = 1,
        _count = 0,
        _seq = 0,
        _cooldowns = {},
        _in_auto_report = false,
        _now_fn = opts.now_fn or os.time,
        _date_fn = opts.date_fn or function(ts)
            return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
        end,
        _device = opts.device,
        _screen = opts.screen,
        _datastorage = opts.datastorage,
        _version = opts.version,
        _android = opts.android,
        _meta = opts.meta,
        _meminfo_path = opts.meminfo_path or "/proc/meminfo",
        _crash_log_path = opts.crash_log_path,
        _secrets = opts.secrets,
        _secrets_provider = opts.secrets_provider,
        _secrets_cache = nil,
        _secrets_cache_loaded = false,
        _api_client = opts.api_client,
        _api_client_provider = opts.api_client_provider,
        _device_id = opts.device_id,
        _device_id_provider = opts.device_id_provider,
        _json_encode = opts.json_encode,
    }, DiagLogger)
    return self
end

local default_instance = nil

function DiagLogger.default()
    if not default_instance then
        default_instance = DiagLogger.new()
    end
    return default_instance
end

function DiagLogger.setDefault(instance)
    default_instance = instance
    return default_instance
end

function DiagLogger.resetDefault()
    default_instance = nil
end

function DiagLogger:setApiClient(client)
    self._api_client = client
end

function DiagLogger:setApiClientProvider(provider_fn)
    self._api_client_provider = provider_fn
end

function DiagLogger:setSecretsProvider(provider_fn)
    self._secrets_provider = provider_fn
    self:invalidateSecretsCache()
end

function DiagLogger:invalidateSecretsCache()
    self._secrets_cache = nil
    self._secrets_cache_loaded = false
end

function DiagLogger:setDeviceIdProvider(provider_fn)
    self._device_id_provider = provider_fn
end

function DiagLogger:_resolveSecrets(override_secrets)
    local merged = {}
    local function copyFrom(src)
        if type(src) ~= "table" then
            return
        end
        for k, v in pairs(src) do
            if type(v) == "string" and v ~= "" then
                merged[k] = v
            end
        end
    end
    copyFrom(self._secrets)
    if type(self._secrets_provider) == "function" then
        if not self._secrets_cache_loaded then
            local ok, provided = pcall(self._secrets_provider)
            if ok then
                if type(provided) == "table" then
                    local cached = {}
                    for k, v in pairs(provided) do
                        if type(v) == "string" and v ~= "" then
                            cached[k] = v
                        end
                    end
                    self._secrets_cache = cached
                else
                    self._secrets_cache = nil
                end
                self._secrets_cache_loaded = true
            end
        end
        copyFrom(self._secrets_cache)
    end
    copyFrom(override_secrets)
    return merged
end

function DiagLogger:_resolveApiClient(override_client)
    if override_client then
        return override_client
    end
    if self._api_client then
        return self._api_client
    end
    if type(self._api_client_provider) == "function" then
        local ok, client = pcall(self._api_client_provider)
        if ok and client then
            return client
        end
    end
    return nil
end

function DiagLogger:_resolveDeviceId(opts)
    local raw = nil
    if opts then
        local direct = opts.deviceId or opts.device_id
        if type(direct) == "string" and direct ~= "" then
            raw = direct
        end
    end
    if raw == nil and type(self._device_id) == "string" and self._device_id ~= "" then
        raw = self._device_id
    end
    if raw == nil and type(self._device_id_provider) == "function" then
        local ok, provided = pcall(self._device_id_provider)
        if ok and type(provided) == "string" and provided ~= "" then
            raw = provided
        end
    end
    if raw == nil and type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local ok_id, setting_id = pcall(G_reader_settings.readSetting, G_reader_settings, "device_id")
        if ok_id and type(setting_id) == "string" and setting_id ~= "" then
            raw = setting_id
        end
    end
    if raw == nil and type(DEVICE_ID) == "string" and DEVICE_ID ~= "" then
        raw = DEVICE_ID
    end
    local OffloadClient = safeRequire("reader/offload_client") or safeRequire("reader.offload_client")
    if type(OffloadClient) == "table" and type(OffloadClient.sanitizeDeviceId) == "function" then
        local clean = OffloadClient.sanitizeDeviceId(raw, "unknown-device")
        return clean
    end
    return raw or "unknown-device"
end

-- Mandatory case-insensitive redaction; never trust KOReader socketutil.redact_headers.
function DiagLogger:redact(text, secrets)
    if text == nil then
        return ""
    end
    local s = tostring(text)
    if s == "" then
        return ""
    end

    local resolved = self:_resolveSecrets(secrets)

    -- 0. Scrub proxy URLs, Proxy-Authorization headers, and known proxy credentials first.
    if ProxyTunnel and type(ProxyTunnel.redactProxyText) == "function" then
        s = ProxyTunnel.redactProxyText(s, resolved)
    end

    -- 1. Quoted/JSON/Lua-table sensitive keys & headers (e.g. "X-API-Key": "val", ["authorization"] = "val").
    s = s:gsub('(%[?)(["\'])([A-Za-z0-9_%-]+)(["\'])(%]?%s*[:=]%s*)(")([^"\r\n]*)(")',
        function(lb, q1, key, q2, sep, q3, val, q4)
            if isSensitiveKey(key) then
                return lb .. q1 .. key .. q2 .. sep .. q3 .. "[REDACTED]" .. q4
            end
            return lb .. q1 .. key .. q2 .. sep .. q3 .. val .. q4
        end
    )
    s = s:gsub("(%[?)([\"'])([A-Za-z0-9_%-]+)([\"'])(%]?%s*[:=]%s*)(')([^'\r\n]*)(')",
        function(lb, q1, key, q2, sep, q3, val, q4)
            if isSensitiveKey(key) then
                return lb .. q1 .. key .. q2 .. sep .. q3 .. "[REDACTED]" .. q4
            end
            return lb .. q1 .. key .. q2 .. sep .. q3 .. val .. q4
        end
    )

    -- 2. Case-insensitive HTTP header lines (X-API-Key, Authorization, Proxy-Authorization, Cookie, Set-Cookie).
    local padded = "\n" .. s
    for i = 1, #REDACT_HEADER_PATTERNS do
        local hpat = REDACT_HEADER_PATTERNS[i]
        padded = padded:gsub("([^%w_%-\"'])(" .. hpat .. ")([ \t]*:[ \t]*)([^\r\n]+)", "%1%2%3[REDACTED]")
    end
    s = padded:sub(2)

    -- 3. URL embedded credentials (https://user:pass@host -> https://[REDACTED]@host).
    s = s:gsub("([A-Za-z][A-Za-z0-9%+%.%-]*://)([^/%s%?#'\"\r\n<>]+@)", "%1[REDACTED]@")

    -- 4. Query parameters & key=value pairs (quoted first, then unquoted).
    s = s:gsub('([A-Za-z][A-Za-z0-9_%-]*)([ \t]*=[ \t]*)(["\'])([^"\r\n\']*)(["\'])',
        function(key, eq, q1, val, q2)
            if isSensitiveKey(key) then
                return key .. eq .. q1 .. "[REDACTED]" .. q2
            end
            return key .. eq .. q1 .. val .. q2
        end
    )
    s = s:gsub("([A-Za-z][A-Za-z0-9_%-]*)([ \t]*=[ \t]*)([^&%s;,%)\"'<>\r\n]+)",
        function(key, eq, val)
            if not isSensitiveKey(key) then
                return key .. eq .. val
            end
            if val:sub(1, 10) == "[REDACTED]" or val:sub(1, 15) == "[REDACTED_HOST]"
                or val:sub(1, 16) == "fk115_[REDACTED]" then
                return key .. eq .. val
            end
            local body, trail_brackets = val:match("^(.-)(%]+)$")
            if body and body ~= "" and val:sub(1, 1) ~= "[" then
                return key .. eq .. "[REDACTED]" .. trail_brackets
            end
            return key .. eq .. "[REDACTED]"
        end
    )

    -- 5. MangaAlpha personal API key token pattern (fk115_...).
    s = s:gsub("[Ff][Kk]115_[A-Za-z0-9_%-]+", "fk115_[REDACTED]")

    -- 6. Literal scrubbing of known runtime secrets via plain string.find(..., 1, true).
    local literal_secret_fields = { "api_key", "token", "password", "secret", "proxy_password" }
    for i = 1, #literal_secret_fields do
        local secret_val = resolved[literal_secret_fields[i]]
        if type(secret_val) == "string" and secret_val ~= "" then
            s = replaceLiteral(s, secret_val, "[REDACTED]", false)
        end
    end

    if type(resolved.server_url) == "string" and resolved.server_url ~= "" then
        local url_parts = extractUrlSensitiveParts(resolved.server_url)
        if url_parts then
            for i = 1, #url_parts.userinfo_literals do
                s = replaceLiteral(s, url_parts.userinfo_literals[i], "[REDACTED]", false)
            end
            if type(url_parts.authority) == "string" and #url_parts.authority >= 3 then
                s = replaceLiteral(s, url_parts.authority, "[REDACTED_HOST]", true)
            end
            if type(url_parts.host) == "string" and #url_parts.host >= 3
                and url_parts.host ~= url_parts.authority then
                s = replaceLiteral(s, url_parts.host, "[REDACTED_HOST]", true)
            end
        end
    end

    -- 7. Generic private LAN IPv4 / mDNS / internal host scrubbing.
    s = redactPrivateIPsAndHosts(s)

    return s
end

function DiagLogger:record(level, tag, message, extra)
    local ts = self._now_fn()
    local iso_ok, iso = pcall(self._date_fn, ts)
    local extra_str = serializeExtra(extra)
    local entry = {
        seq = self._seq + 1,
        ts = ts,
        iso_time = (iso_ok and type(iso) == "string") and iso or tostring(ts),
        level = tostring(level or "INFO"):upper(),
        tag = tostring(tag or "general"),
        message = self:redact(message),
        extra = extra_str and self:redact(extra_str) or nil,
    }
    self._seq = entry.seq
    self._ring[self._write_idx] = entry
    self._write_idx = (self._write_idx % self._capacity) + 1
    if self._count < self._capacity then
        self._count = self._count + 1
    end
    return entry
end

function DiagLogger:info(message, tag, extra)
    return self:record("INFO", tag or "general", message, extra)
end

function DiagLogger:warn(message, tag, extra)
    return self:record("WARN", tag or "general", message, extra)
end

function DiagLogger:error(message, tag, extra)
    return self:record("ERROR", tag or "general", message, extra)
end

function DiagLogger:getEntries()
    local entries = {}
    if self._count == 0 then
        return entries
    end
    local start_idx = (self._count < self._capacity) and 1 or self._write_idx
    for i = 0, self._count - 1 do
        local idx = ((start_idx - 1 + i) % self._capacity) + 1
        local src = self._ring[idx]
        if src then
            entries[#entries + 1] = {
                seq = src.seq,
                ts = src.ts,
                iso_time = src.iso_time,
                level = src.level,
                tag = src.tag,
                message = src.message,
                extra = src.extra,
            }
        end
    end
    return entries
end

function DiagLogger:clear()
    self._ring = {}
    self._write_idx = 1
    self._count = 0
    self._seq = 0
end

local function detectPlatform(dev)
    if not dev then
        return "unknown"
    end
    -- Every Device:is*() probe must use colon-call with parentheses.
    if type(dev.isKobo) == "function" then
        local ok, val = pcall(function() return dev:isKobo() end)
        if ok and val then
            return "kobo"
        end
    end
    if type(dev.isKindle) == "function" then
        local ok, val = pcall(function() return dev:isKindle() end)
        if ok and val then
            return "kindle"
        end
    end
    if type(dev.isPocketBook) == "function" then
        local ok, val = pcall(function() return dev:isPocketBook() end)
        if ok and val then
            return "pocketbook"
        end
    end
    if type(dev.isAndroid) == "function" then
        local ok, val = pcall(function() return dev:isAndroid() end)
        if ok and val then
            return "android"
        end
    end
    if type(dev.isSDL) == "function" then
        local ok, val = pcall(function() return dev:isSDL() end)
        if ok and val then
            return "sdl"
        end
    end
    return "unknown"
end

-- Every Device:has*()/can*()/is*() call uses colon + parentheses (never bare function ref).
function DiagLogger:collectDeviceSnapshot(opts)
    opts = opts or {}
    local dev = opts.device or self._device or safeRequire("device")
    local screen = opts.screen or self._screen or (dev and dev.screen) or nil
    local version_mod = opts.version or self._version or safeRequire("version")
    local meta = opts.meta or self._meta or safeRequire("_meta")

    local model = (dev and dev.model) and tostring(dev.model) or "unknown"
    local screen_w, screen_h, dpi = 0, 0, 0
    if screen then
        if type(screen.getWidth) == "function" then
            local ok, w = pcall(function() return screen:getWidth() end)
            if ok and tonumber(w) then
                screen_w = math.floor(tonumber(w))
            end
        end
        if type(screen.getHeight) == "function" then
            local ok, h = pcall(function() return screen:getHeight() end)
            if ok and tonumber(h) then
                screen_h = math.floor(tonumber(h))
            end
        end
        if type(screen.getDPI) == "function" then
            local ok, d = pcall(function() return screen:getDPI() end)
            if ok and tonumber(d) then
                dpi = math.floor(tonumber(d))
            end
        end
    end

    local is_color = false
    local has_hw_dither = false
    local has_frontlight = false
    local is_touch = false
    local has_keys = false

    if dev then
        if type(dev.hasColorScreen) == "function" then
            local ok, v = pcall(function() return dev:hasColorScreen() end)
            is_color = ok and (v and true or false) or false
        end
        if type(dev.canHWDither) == "function" then
            local ok, v = pcall(function() return dev:canHWDither() end)
            has_hw_dither = ok and (v and true or false) or false
        end
        if type(dev.hasFrontlight) == "function" then
            local ok, v = pcall(function() return dev:hasFrontlight() end)
            has_frontlight = ok and (v and true or false) or false
        end
        if type(dev.isTouchDevice) == "function" then
            local ok, v = pcall(function() return dev:isTouchDevice() end)
            is_touch = ok and (v and true or false) or false
        end
        if type(dev.hasKeys) == "function" then
            local ok, v = pcall(function() return dev:hasKeys() end)
            has_keys = ok and (v and true or false) or false
        end
    end

    local meminfo_text = opts.meminfo_content
    if meminfo_text == nil then
        meminfo_text = readFileSafe(opts.meminfo_path or self._meminfo_path)
    end
    local ram_mb, ram_avail_mb = parseMeminfo(meminfo_text)

    local koreader_version = "unknown"
    if version_mod then
        if type(version_mod.getCurrentRevision) == "function" then
            local ok, rev = pcall(function() return version_mod:getCurrentRevision() end)
            if ok and rev and tostring(rev) ~= "" then
                koreader_version = tostring(rev)
            end
        elseif type(version_mod.getNormalizedCurrentVersion) == "function" then
            local ok, rev = pcall(function() return version_mod:getNormalizedCurrentVersion() end)
            if ok and rev and tostring(rev) ~= "" then
                koreader_version = tostring(rev)
            end
        end
    end

    local plugin_version = (type(meta) == "table" and meta.version) and tostring(meta.version) or "unknown"

    return {
        model = model,
        screen_w = screen_w,
        screen_h = screen_h,
        dpi = dpi,
        is_color = is_color,
        has_hw_dither = has_hw_dither,
        has_frontlight = has_frontlight,
        is_touch = is_touch,
        has_keys = has_keys,
        platform = detectPlatform(dev),
        ram_mb = ram_mb,
        ram_avail_mb = ram_avail_mb,
        lua_mem_kb = math.floor(collectgarbage("count")),
        koreader_version = koreader_version,
        plugin_version = plugin_version,
    }
end

function DiagLogger:readCrashLogTail(opts)
    opts = opts or {}
    local dev = opts.device or self._device or safeRequire("device")
    -- Device:isAndroid() must use colon-call with parentheses.
    local is_android = false
    if dev and type(dev.isAndroid) == "function" then
        local ok, v = pcall(function() return dev:isAndroid() end)
        is_android = ok and (v and true or false) or false
    end
    if is_android then
        pcall(function()
            local android = opts.android or self._android or require("android")
            if android and type(android.dumpLogs) == "function" then
                android.dumpLogs()
            end
        end)
    end

    local crash_path = opts.crash_log_path or self._crash_log_path
    if not crash_path then
        local ds = opts.datastorage or self._datastorage or safeRequire("datastorage")
        if ds and type(ds.getDataDir) == "function" then
            local ok, data_dir = pcall(function() return ds:getDataDir() end)
            if ok and type(data_dir) == "string" and data_dir ~= "" then
                crash_path = data_dir .. "/crash.log"
            end
        end
    end

    if type(crash_path) ~= "string" or crash_path == "" then
        return ""
    end

    local fh = io.open(crash_path, "rb")
    if not fh then
        return ""
    end

    local max_tail = DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES
    local ok_read, raw_tail = pcall(function()
        local size = fh:seek("end") or 0
        if size > max_tail then
            fh:seek("set", size - max_tail)
        else
            fh:seek("set", 0)
        end
        return fh:read("*a") or ""
    end)
    fh:close()

    if not ok_read or type(raw_tail) ~= "string" or raw_tail == "" then
        return ""
    end

    if #raw_tail > max_tail then
        raw_tail = trimUtf8Suffix(raw_tail, max_tail)
    else
        -- If seek landed mid-UTF8 sequence on a larger file, strip up to 3 leading continuation bytes.
        local b1 = raw_tail:byte(1)
        if b1 and b1 >= 128 and b1 < 192 then
            raw_tail = trimUtf8Suffix(raw_tail, #raw_tail - 1)
        end
    end

    local redacted = self:redact(raw_tail, opts.secrets)
    if #redacted > max_tail then
        redacted = trimUtf8Suffix(redacted, max_tail)
    end
    return redacted
end

local function formatSnapshotHeader(snap)
    return table.concat({
        "=== MangaAlpha KOReader Diagnostic Report ===",
        string.format("plugin=%s koreader=%s platform=%s model=%s",
            tostring(snap.plugin_version or "unknown"),
            tostring(snap.koreader_version or "unknown"),
            tostring(snap.platform or "unknown"),
            tostring(snap.model or "unknown")),
        string.format("screen=%dx%d dpi=%d color=%s hw_dither=%s frontlight=%s touch=%s keys=%s",
            tonumber(snap.screen_w) or 0,
            tonumber(snap.screen_h) or 0,
            tonumber(snap.dpi) or 0,
            tostring(snap.is_color and true or false),
            tostring(snap.has_hw_dither and true or false),
            tostring(snap.has_frontlight and true or false),
            tostring(snap.is_touch and true or false),
            tostring(snap.has_keys and true or false)),
        string.format("ram_mb=%d ram_avail_mb=%d lua_mem_kb=%d",
            tonumber(snap.ram_mb) or 0,
            tonumber(snap.ram_avail_mb) or 0,
            tonumber(snap.lua_mem_kb) or 0),
    }, "\n")
end

local function formatRingEntry(entry)
    local line = string.format("[%s] [%s] [%s] %s",
        tostring(entry.iso_time or ""),
        tostring(entry.level or "INFO"),
        tostring(entry.tag or "general"),
        tostring(entry.message or ""))
    if entry.extra and entry.extra ~= "" then
        line = line .. " | " .. tostring(entry.extra)
    end
    return line
end

function DiagLogger:buildProbePayload(opts)
    opts = opts or {}
    local secrets = opts.secrets
    local max_report_bytes = tonumber(opts.max_report_bytes) or DiagLogger.DIAG_MAX_REPORT_BYTES
    local max_json_bytes = tonumber(opts.max_json_payload_bytes) or DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES
    local json_encode = opts.json_encode or self._json_encode

    local device_id = trimUtf8Prefix(self:redact(self:_resolveDeviceId(opts), secrets), MAX_FIELD_BYTES)
    local label = trimUtf8Prefix(self:redact(opts.label or "diag-report", secrets), MAX_FIELD_BYTES)

    local snap = opts.snapshot or self:collectDeviceSnapshot(opts)
    local header_parts = { formatSnapshotHeader(snap) }
    local err_msg = opts.error_message or opts.error
    local tb = opts.traceback or opts.stack
    if err_msg or tb then
        header_parts[#header_parts + 1] = "=== Error ==="
        if opts.error_tag or opts.tag then
            header_parts[#header_parts + 1] = "tag: " .. tostring(opts.error_tag or opts.tag)
        end
        if err_msg then
            header_parts[#header_parts + 1] = tostring(err_msg)
        end
        if tb and tb ~= "" then
            header_parts[#header_parts + 1] = tostring(tb)
        end
    end
    local top_section = self:redact(table.concat(header_parts, "\n"), secrets)

    local ring_entries = self:getEntries()
    local ring_lines = {}
    for i = 1, #ring_entries do
        ring_lines[i] = self:redact(formatRingEntry(ring_entries[i]), secrets)
    end

    local crash_tail = ""
    if opts.include_crash_log ~= false then
        if type(opts.crash_log) == "string" then
            crash_tail = self:redact(opts.crash_log, secrets)
            if #crash_tail > DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES then
                crash_tail = trimUtf8Suffix(crash_tail, DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES)
            end
        elseif opts.crash_log ~= false then
            crash_tail = self:readCrashLogTail(opts)
        end
    end

    local function compose(top_str, keep_ring_count, crash_str)
        local sections = { top_str }
        local total_ring = #ring_lines
        if total_ring > 0 then
            local middle = { "=== Ring Log ===" }
            local dropped = total_ring - keep_ring_count
            if dropped > 0 then
                middle[#middle + 1] = string.format("... [truncated %d ring entries] ...", dropped)
            end
            for i = total_ring - keep_ring_count + 1, total_ring do
                middle[#middle + 1] = ring_lines[i]
            end
            sections[#sections + 1] = table.concat(middle, "\n")
        end
        if crash_str ~= "" then
            sections[#sections + 1] = "=== crash.log (tail) ===\n" .. crash_str
        end
        return table.concat(sections, "\n\n")
    end

    local function checkFit(report_str)
        if #report_str > max_report_bytes then
            return false, nil
        end
        local jb = measureProbeJsonBytes(device_id, label, report_str, json_encode)
        return jb <= max_json_bytes, jb
    end

    local full_report = compose(top_section, #ring_lines, crash_tail)
    local ok_full, jb_full = checkFit(full_report)
    if ok_full then
        return {
            deviceId = device_id,
            label = label,
            report = full_report,
            json_bytes = jb_full,
            truncated = false,
        }
    end

    -- Step A: Binary-search ring entries kept (newest first), preserving top header/stack and bottom crash.log tail.
    if #ring_lines > 0 then
        local zero_report = compose(top_section, 0, crash_tail)
        local ok_zero, jb_zero = checkFit(zero_report)
        if ok_zero then
            local lo = 0
            local hi = #ring_lines - 1
            local best_report = zero_report
            local best_jb = jb_zero
            while lo <= hi do
                local mid = math.floor((lo + hi) / 2)
                local cand = compose(top_section, mid, crash_tail)
                local ok_cand, jb_cand = checkFit(cand)
                if ok_cand then
                    best_report = cand
                    best_jb = jb_cand
                    lo = mid + 1
                else
                    hi = mid - 1
                end
            end
            return {
                deviceId = device_id,
                label = label,
                report = best_report,
                json_bytes = best_jb,
                truncated = true,
            }
        end
    end

    -- Step B: Even with 0 ring entries, top + crash_tail exceeds budget (e.g., extreme escape bloat in crash.log).
    -- Preserve top header/stack first and trim older prefix of crash.log while retaining its newest tail.
    if crash_tail ~= "" then
        local no_crash = compose(top_section, 0, "")
        local ok_no_crash, jb_no_crash = checkFit(no_crash)
        if ok_no_crash then
            local lo = 0
            local hi = #crash_tail
            local best_report = no_crash
            local best_jb = jb_no_crash
            while lo <= hi do
                local mid = math.floor((lo + hi) / 2)
                local sliced = mid > 0 and trimUtf8Suffix(crash_tail, mid) or ""
                local cand = compose(top_section, 0, sliced)
                local ok_cand, jb_cand = checkFit(cand)
                if ok_cand then
                    best_report = cand
                    best_jb = jb_cand
                    lo = mid + 1
                else
                    hi = mid - 1
                end
            end
            return {
                deviceId = device_id,
                label = label,
                report = best_report,
                json_bytes = best_jb,
                truncated = true,
            }
        end
    end

    -- Step C: Extreme fallback where top_section alone exceeds budget; binary-search prefix of top_section.
    local lo = 0
    local hi = #top_section
    local best_report = ""
    local best_jb = measureProbeJsonBytes(device_id, label, "", json_encode)
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        local cand = trimUtf8Prefix(top_section, mid)
        local ok_cand, jb_cand = checkFit(cand)
        if ok_cand then
            best_report = cand
            best_jb = jb_cand
            lo = mid + 1
        else
            hi = mid - 1
        end
    end

    return {
        deviceId = device_id,
        label = label,
        report = best_report,
        json_bytes = best_jb,
        truncated = true,
    }
end

function DiagLogger:_onCapturedError(tag, err_text, tb)
    local safe_tag = tostring(tag or "unknown")
    local safe_err = self:redact(err_text)
    local safe_tb = self:redact(tb)
    self:record("ERROR", safe_tag, safe_err, safe_tb)

    if self._in_auto_report then
        return
    end

    local api_client = self:_resolveApiClient()
    if not api_client or type(api_client.postEinkProbe) ~= "function" then
        return
    end

    local first_line = safe_err:match("^([^\r\n]+)") or safe_err
    local sig = safe_tag .. ":" .. first_line
    local now = self._now_fn()
    local last = self._cooldowns[sig]
    if last and (now - last) < DiagLogger.DIAG_AUTO_REPORT_COOLDOWN_SEC then
        return
    end

    self._cooldowns[sig] = now
    self._in_auto_report = true
    pcall(function()
        local payload = self:buildProbePayload({
            label = "auto:" .. safe_tag,
            error_tag = safe_tag,
            error_message = safe_err,
            traceback = safe_tb,
        })
        api_client:postEinkProbe(payload.deviceId, payload.label, payload.report, noop)
    end)
    self._in_auto_report = false
end

local function finalizeXpcall(self, tag, captured, ok, ...)
    if ok then
        return true, ...
    end
    local err_text = captured.err_text
    if err_text == nil then
        err_text = tostring((...))
    end
    local tb = captured.tb or ""
    self:_onCapturedError(tag, err_text, tb)
    return false, err_text, tb
end

function DiagLogger:xpcall(tag, fn, ...)
    local captured = {}
    local function errHandler(err)
        captured.err_text = tostring(err)
        local raw_tb = debug.traceback("", 2) or ""
        captured.tb = raw_tb:gsub("^[\r\n]+", "")
        return captured.err_text
    end
    local argc = select("#", ...)
    if argc == 0 then
        return finalizeXpcall(self, tag, captured, xpcall(fn, errHandler))
    end
    local args = { ... }
    return finalizeXpcall(self, tag, captured, xpcall(function()
        return fn(unpack_fn(args, 1, argc))
    end, errHandler))
end

function DiagLogger:uploadNow(api_client, label, opts, cb)
    if type(opts) == "function" and cb == nil then
        cb = opts
        opts = nil
    end
    opts = opts or {}
    local client = self:_resolveApiClient(api_client)
    if not client or type(client.postEinkProbe) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false, "api_client_unavailable"
    end

    local build_opts = {}
    for k, v in pairs(opts) do
        build_opts[k] = v
    end
    build_opts.label = label or build_opts.label or "manual-report"

    local payload = self:buildProbePayload(build_opts)
    local ok, err = pcall(function()
        client:postEinkProbe(payload.deviceId, payload.label, payload.report, function(...)
            if type(cb) == "function" then
                cb(...)
            end
        end)
    end)
    if not ok then
        if type(cb) == "function" then
            cb(false, tostring(err))
        end
        return false, tostring(err), payload
    end
    return true, payload
end

return DiagLogger
