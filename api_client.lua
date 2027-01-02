-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- REST/JSON client for MangaAlpha server APIs with pure-Lua JSON fallback,
-- zero-CSRF-header enforcement, strict read-progress sanitization, conflict-aware
-- outbox flushing, and legacy-server 400 silent degradation for koreader.* cloud sync.
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

local HttpWorker = require("http_worker")
local OffloadClient = require("reader.offload_client")

local ApiClient = {}
ApiClient.__index = ApiClient

-- Three-layer independent KOReader cloud-settings keys (NEVER use webui.*).
ApiClient.KEY_GLOBAL = "koreader.reader.global"

function ApiClient.seriesKey(series_id)
    return "koreader.reader.series." .. tostring(series_id)
end

function ApiClient.deviceKey(device_id)
    return "koreader.device." .. tostring(device_id)
end

-- ============================================================================
-- Pure-Lua RFC 8259 JSON Fallback (used when rapidjson/json are unavailable)
-- ============================================================================

local BuiltinJson = {}
local Util = {}

local ESCAPE_MAP = {
    ["\""] = "\\\"",
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t",
}

local UNESCAPE_MAP = {
    ["\""] = "\"",
    ["\\"] = "\\",
    ["/"] = "/",
    b = "\b",
    f = "\f",
    n = "\n",
    r = "\r",
    t = "\t",
}

local function encodeUtf8Codepoint(cp)
    if cp <= 0x7F then
        return string.char(cp)
    elseif cp <= 0x7FF then
        local b1 = 0xC0 + math.floor(cp / 0x40)
        local b2 = 0x80 + (cp % 0x40)
        return string.char(b1, b2)
    elseif cp <= 0xFFFF then
        local b1 = 0xE0 + math.floor(cp / 0x1000)
        local b2 = 0x80 + (math.floor(cp / 0x40) % 0x40)
        local b3 = 0x80 + (cp % 0x40)
        return string.char(b1, b2, b3)
    elseif cp <= 0x10FFFF then
        local b1 = 0xF0 + math.floor(cp / 0x40000)
        local b2 = 0x80 + (math.floor(cp / 0x1000) % 0x40)
        local b3 = 0x80 + (math.floor(cp / 0x40) % 0x40)
        local b4 = 0x80 + (cp % 0x40)
        return string.char(b1, b2, b3, b4)
    end
    return "?"
end

local function jsonEscapeString(s)
    local escaped = s:gsub("[%z\1-\31\"\\]", function(ch)
        return ESCAPE_MAP[ch] or string.format("\\u%04x", string.byte(ch))
    end)
    return "\"" .. escaped .. "\""
end

local function isJsonArray(tbl)
    local count = 0
    local max_idx = 0
    for k in pairs(tbl) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
            return false, 0
        end
        count = count + 1
        if k > max_idx then
            max_idx = k
        end
    end
    if count == 0 then
        return false, 0
    end
    return count == max_idx, max_idx
end

local function jsonEncodeValue(val, out, depth)
    depth = depth + 1
    if depth > 64 then
        error("json encode depth exceeded")
    end
    local tv = type(val)
    if val == nil then
        out[#out + 1] = "null"
    elseif tv == "boolean" then
        out[#out + 1] = val and "true" or "false"
    elseif tv == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            error("cannot encode NaN or Infinity as JSON")
        end
        if math.floor(val) == val and math.abs(val) < 9007199254740992 then
            out[#out + 1] = string.format("%.0f", val)
        else
            out[#out + 1] = string.format("%.17g", val)
        end
    elseif tv == "string" then
        out[#out + 1] = jsonEscapeString(val)
    elseif tv == "table" then
        local is_arr, arr_len = isJsonArray(val)
        if is_arr then
            out[#out + 1] = "["
            for i = 1, arr_len do
                if i > 1 then
                    out[#out + 1] = ","
                end
                jsonEncodeValue(val[i], out, depth)
            end
            out[#out + 1] = "]"
        else
            local keys = {}
            for k in pairs(val) do
                if type(k) == "string" then
                    keys[#keys + 1] = k
                end
            end
            table.sort(keys)
            out[#out + 1] = "{"
            for i = 1, #keys do
                if i > 1 then
                    out[#out + 1] = ","
                end
                local k = keys[i]
                out[#out + 1] = jsonEscapeString(k)
                out[#out + 1] = ":"
                jsonEncodeValue(val[k], out, depth)
            end
            out[#out + 1] = "}"
        end
    else
        error("unsupported JSON value type: " .. tv)
    end
end

function BuiltinJson.encode(val)
    local out = {}
    jsonEncodeValue(val, out, 0)
    return table.concat(out)
end

local function skipWs(str, pos)
    local next_pos = str:find("[^ \t\r\n]", pos)
    return next_pos or (#str + 1)
end

local jsonDecodeValue

local function jsonDecodeString(str, pos)
    -- pos points at opening '"'
    pos = pos + 1
    local parts = {}
    local start = pos
    local len = #str
    while pos <= len do
        local ch = str:sub(pos, pos)
        if ch == "\"" then
            if pos > start then
                parts[#parts + 1] = str:sub(start, pos - 1)
            end
            return table.concat(parts), pos + 1
        elseif ch == "\\" then
            if pos > start then
                parts[#parts + 1] = str:sub(start, pos - 1)
            end
            local esc = str:sub(pos + 1, pos + 1)
            if esc == "" then
                return nil, pos, "unterminated escape sequence"
            end
            if UNESCAPE_MAP[esc] then
                parts[#parts + 1] = UNESCAPE_MAP[esc]
                pos = pos + 2
                start = pos
            elseif esc == "u" then
                local hex = str:sub(pos + 2, pos + 5)
                if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
                    return nil, pos, "invalid unicode escape"
                end
                local code = tonumber(hex, 16)
                pos = pos + 6
                if code >= 0xD800 and code <= 0xDBFF and str:sub(pos, pos + 1) == "\\u" then
                    local hex2 = str:sub(pos + 2, pos + 5)
                    if hex2:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
                        local low = tonumber(hex2, 16)
                        if low >= 0xDC00 and low <= 0xDFFF then
                            code = 0x10000 + ((code - 0xD800) * 0x400) + (low - 0xDC00)
                            pos = pos + 6
                        end
                    end
                end
                parts[#parts + 1] = encodeUtf8Codepoint(code)
                start = pos
            else
                return nil, pos, "invalid escape char: " .. esc
            end
        elseif string.byte(ch) < 32 then
            return nil, pos, "unescaped control character in string"
        else
            pos = pos + 1
        end
    end
    return nil, pos, "unterminated string"
end

local function jsonDecodeNumber(str, pos)
    local int_part = str:match("^%-?[1-9]%d*", pos) or str:match("^%-?0", pos)
    if not int_part then
        return nil, pos, "invalid number"
    end
    local next_pos = pos + #int_part
    if str:sub(next_pos, next_pos) == "." then
        local frac = str:match("^%.%d+", next_pos)
        if not frac then
            return nil, pos, "malformed number fraction"
        end
        next_pos = next_pos + #frac
    end
    local exp_ch = str:sub(next_pos, next_pos)
    if exp_ch == "e" or exp_ch == "E" then
        local exp = str:match("^[eE][+-]?%d+", next_pos)
        if not exp then
            return nil, pos, "malformed number exponent"
        end
        next_pos = next_pos + #exp
    end
    local num_str = str:sub(pos, next_pos - 1)
    local n = tonumber(num_str)
    if not n then
        return nil, pos, "unparseable number: " .. num_str
    end
    return n, next_pos
end

local function jsonDecodeArray(str, pos, depth)
    pos = skipWs(str, pos + 1)
    local arr = {}
    if str:sub(pos, pos) == "]" then
        return arr, pos + 1
    end
    local idx = 0
    while true do
        local val, next_pos, err = jsonDecodeValue(str, pos, depth)
        if err then
            return nil, next_pos, err
        end
        idx = idx + 1
        arr[idx] = val
        pos = skipWs(str, next_pos)
        local ch = str:sub(pos, pos)
        if ch == "]" then
            return arr, pos + 1
        elseif ch == "," then
            pos = skipWs(str, pos + 1)
        else
            return nil, pos, "expected ',' or ']' in array"
        end
    end
end

local function jsonDecodeObject(str, pos, depth)
    pos = skipWs(str, pos + 1)
    local obj = {}
    if str:sub(pos, pos) == "}" then
        return obj, pos + 1
    end
    while true do
        if str:sub(pos, pos) ~= "\"" then
            return nil, pos, "expected string key in object"
        end
        local key, next_pos, k_err = jsonDecodeString(str, pos)
        if k_err then
            return nil, next_pos, k_err
        end
        pos = skipWs(str, next_pos)
        if str:sub(pos, pos) ~= ":" then
            return nil, pos, "expected ':' after object key"
        end
        pos = skipWs(str, pos + 1)
        local val, val_pos, v_err = jsonDecodeValue(str, pos, depth)
        if v_err then
            return nil, val_pos, v_err
        end
        obj[key] = val
        pos = skipWs(str, val_pos)
        local ch = str:sub(pos, pos)
        if ch == "}" then
            return obj, pos + 1
        elseif ch == "," then
            pos = skipWs(str, pos + 1)
        else
            return nil, pos, "expected ',' or '}' in object"
        end
    end
end

jsonDecodeValue = function(str, pos, depth)
    depth = depth + 1
    if depth > 64 then
        return nil, pos, "json decode depth exceeded"
    end
    pos = skipWs(str, pos)
    if pos > #str then
        return nil, pos, "unexpected end of JSON"
    end
    local ch = str:sub(pos, pos)
    if ch == "\"" then
        return jsonDecodeString(str, pos)
    elseif ch == "{" then
        return jsonDecodeObject(str, pos, depth)
    elseif ch == "[" then
        return jsonDecodeArray(str, pos, depth)
    elseif ch == "t" and str:sub(pos, pos + 3) == "true" then
        return true, pos + 4
    elseif ch == "f" and str:sub(pos, pos + 4) == "false" then
        return false, pos + 5
    elseif ch == "n" and str:sub(pos, pos + 3) == "null" then
        return nil, pos + 4
    elseif ch == "-" or (ch >= "0" and ch <= "9") then
        return jsonDecodeNumber(str, pos)
    end
    return nil, pos, "unexpected character in JSON: " .. ch
end

function BuiltinJson.decode(str)
    if type(str) ~= "string" then
        return nil, "expected JSON string"
    end
    local val, pos, err = jsonDecodeValue(str, 1, 0)
    if err then
        return nil, err
    end
    pos = skipWs(str, pos)
    if pos <= #str then
        return nil, "trailing characters after JSON value"
    end
    return val
end

ApiClient._builtinJson = BuiltinJson

-- ============================================================================
-- Internal Helpers (URL encoding, Cookie parsing, ISO-8601 UTC math, JSON wrap)
-- ============================================================================

local boundary_seq = 0

function Util.resolveJson(injected)
    local mod = injected
    if not mod then
        local ok_r, rj = pcall(require, "rapidjson")
        if ok_r and type(rj) == "table" and rj.encode and rj.decode then
            mod = rj
        else
            local ok_j, j = pcall(require, "json")
            if ok_j and type(j) == "table" and j.encode and j.decode then
                mod = j
            else
                mod = BuiltinJson
            end
        end
    end
    return mod
end

local function stripNullSentinels(val, null_sentinel, depth)
    if null_sentinel == nil then
        return val
    end
    if val == null_sentinel then
        return nil
    end
    if type(val) ~= "table" or depth > 32 then
        return val
    end
    for k, v in pairs(val) do
        if v == null_sentinel then
            val[k] = nil
        elseif type(v) == "table" then
            stripNullSentinels(v, null_sentinel, depth + 1)
        end
    end
    return val
end

function Util.jsonEncode(codec, val)
    local ok, encoded = pcall(codec.encode, val)
    if not ok then
        return nil, tostring(encoded)
    end
    return encoded
end

function Util.jsonDecode(codec, str)
    local ok, decoded, err = pcall(codec.decode, str)
    if not ok then
        return nil, tostring(decoded)
    end
    if decoded == nil and err ~= nil then
        return nil, tostring(err)
    end
    return stripNullSentinels(decoded, codec.null, 0)
end

function Util.urlEncodePath(str)
    return (tostring(str):gsub("([^A-Za-z0-9%-_%.~])", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end

function Util.urlEncodeQuery(str)
    return (tostring(str):gsub("([^A-Za-z0-9%-_%.~,])", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end

function Util.buildQuery(params)
    if type(params) ~= "table" then
        return ""
    end
    local keys = {}
    for k in pairs(params) do
        if type(k) == "string" then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        local v = params[k]
        local enc_k = Util.urlEncodePath(k)
        if type(v) == "table" then
            for idx = 1, #v do
                if v[idx] ~= nil then
                    local sv = (type(v[idx]) == "boolean") and (v[idx] and "true" or "false") or tostring(v[idx])
                    parts[#parts + 1] = enc_k .. "=" .. Util.urlEncodeQuery(sv)
                end
            end
        elseif v ~= nil then
            local sv = (type(v) == "boolean") and (v and "true" or "false") or tostring(v)
            parts[#parts + 1] = enc_k .. "=" .. Util.urlEncodeQuery(sv)
        end
    end
    return table.concat(parts, "&")
end

function Util.copyTable(tbl)
    local out = {}
    if type(tbl) == "table" then
        for k, v in pairs(tbl) do
            out[k] = v
        end
    end
    return out
end

function Util.getHeaderCI(headers, lower_name)
    if type(headers) ~= "table" then
        return nil
    end
    for k, v in pairs(headers) do
        if type(k) == "string" and string.lower(k) == lower_name then
            return v
        end
    end
    return nil
end

--- Extract `Cookie` request header string from HTTP response `Set-Cookie` header(s).
function Util.extractCookieHeader(resp_headers)
    local raw = Util.getHeaderCI(resp_headers, "set-cookie")
    if raw == nil then
        return nil
    end
    local entries = {}
    if type(raw) == "table" then
        for i = 1, #raw do
            if type(raw[i]) == "string" then
                entries[#entries + 1] = raw[i]
            end
        end
    elseif type(raw) == "string" then
        -- Mask commas inside `Expires=Wed, 21 Oct 2026 ...` before splitting LuaSocket comma-joined headers.
        local masked = raw:gsub("([Ee][Xx][Pp][Ii][Rr][Ee][Ss]%s*=%s*[A-Za-z][A-Za-z][A-Za-z]),", "%1\1")
        for seg in masked:gmatch("[^,]+") do
            entries[#entries + 1] = seg:gsub("\1", ",")
        end
    end

    local pairs_list = {}
    for i = 1, #entries do
        local first = entries[i]:match("^%s*([^;]+)")
        if first then
            local trimmed = first:match("^%s*(.-)%s*$")
            if trimmed:find("=", 1, true) then
                pairs_list[#pairs_list + 1] = trimmed
            end
        end
    end
    if #pairs_list == 0 then
        return nil
    end
    return table.concat(pairs_list, "; ")
end

-- Howard Hinnant's days-from-civil algorithm: exact UTC Unix epoch without local timezone/DST drift.
local function daysFromCivil(y, m, d)
    if m <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m > 2) and (m - 3) or (m + 9)
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

--- Parse numeric Unix seconds/milliseconds or ISO-8601 timestamp into UTC Unix seconds.
function Util.parseTimestampSec(val)
    if type(val) == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            return nil
        end
        if val > 1e12 then
            return val / 1000
        end
        return val
    end
    if type(val) ~= "string" or val == "" then
        return nil
    end
    local as_num = tonumber(val)
    if as_num then
        if as_num > 1e12 then
            return as_num / 1000
        end
        return as_num
    end
    local ys, ms, ds, hs, mins, secs, rest =
        val:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
    if not ys then
        return nil
    end
    local frac_sec = 0
    local frac_str, after_frac = rest:match("^(%.%d+)(.*)$")
    if frac_str then
        frac_sec = tonumber("0" .. frac_str) or 0
        rest = after_frac
    end
    local offset_sec
    if rest == "" or rest == "Z" or rest == "z" then
        offset_sec = 0
    else
        local sign, tzh, tzm = rest:match("^([+-])(%d%d):?(%d%d)$")
        if not sign then
            return nil
        end
        offset_sec = tonumber(tzh) * 3600 + tonumber(tzm) * 60
        if sign == "+" then
            offset_sec = -offset_sec
        end
    end
    local days = daysFromCivil(tonumber(ys), tonumber(ms), tonumber(ds))
    return days * 86400 + tonumber(hs) * 3600 + tonumber(mins) * 60 + tonumber(secs) + frac_sec + offset_sec
end

function Util.extractErrorMessage(decoded, res)
    if type(decoded) == "table" then
        local msg = decoded.message or decoded.error or decoded.detail or decoded.code
        if type(msg) == "string" and msg ~= "" then
            return msg
        end
    end
    if type(res) == "table" then
        if type(res.error) == "string" and res.error ~= "" then
            return res.error
        end
        if res.status then
            return "HTTP " .. tostring(res.status)
        end
    end
    return "request failed"
end

function Util.generateBoundary(payload)
    boundary_seq = boundary_seq + 1
    local candidate = "----MangaAlphaBoundary" .. tostring(boundary_seq) .. "X9K4"
    while type(payload) == "string" and payload:find(candidate, 1, true) do
        boundary_seq = boundary_seq + 1
        candidate = "----MangaAlphaBoundary" .. tostring(boundary_seq) .. "X9K4"
    end
    return candidate
end

local progress_writer_fallback_seq = 0

--- Generate a 32-character lowercase hex progress-writer session ID (`^[0-9a-f]{32}$`).
function Util.generateProgressWriterId()
    local fh = io.open("/dev/urandom", "rb")
    if fh then
        local bytes = fh:read(16)
        fh:close()
        if type(bytes) == "string" and #bytes == 16 then
            local hex = {}
            for i = 1, 16 do
                hex[i] = string.format("%02x", bytes:byte(i))
            end
            return table.concat(hex)
        end
    end
    progress_writer_fallback_seq = progress_writer_fallback_seq + 1
    local seed_str = tostring(os.time()) .. ":" .. tostring(os.clock())
        .. ":" .. tostring({}) .. ":" .. tostring(progress_writer_fallback_seq)
    local h1, h2, h3, h4 = 2166136261, 3735928559, 1779033703, 3144134277
    for i = 1, #seed_str do
        local b = seed_str:byte(i)
        h1 = ((h1 * 16777619) + b) % 4294967296
        h2 = ((h2 * 1103515245) + b + 12345) % 4294967296
        h3 = ((h3 * 2246822519) + b + 3266489917) % 4294967296
        h4 = ((h4 * 668265263) + b + 374761393) % 4294967296
    end
    return string.format("%08x%08x%08x%08x", h1, h2, h3, h4)
end

-- ============================================================================
-- Read Progress Sanitizer (Strict Anti-400 Guard)
-- ============================================================================

--- Sanitize read-progress payload to strictly `{ page, completed }` with `page >= 1` integer validation.
function ApiClient.sanitizeReadProgressPayload(payload)
    if type(payload) ~= "table" then
        return nil, "invalid read progress payload: expected table"
    end
    local clean = {}
    if payload.page ~= nil then
        local p = payload.page
        if type(p) ~= "number" or p ~= p or p == math.huge or p == -math.huge or math.floor(p) ~= p or p < 1 then
            return nil, "invalid read progress page: must be integer >= 1"
        end
        clean.page = p
    end
    if payload.completed ~= nil then
        if type(payload.completed) ~= "boolean" then
            return nil, "invalid read progress completed: must be boolean"
        end
        clean.completed = payload.completed
    end
    if clean.page == nil and clean.completed == nil then
        return nil, "read progress payload must include page or completed"
    end
    return clean
end

-- ============================================================================
-- Constructor & Runtime Configuration
-- ============================================================================

function ApiClient.new(opts)
    opts = type(opts) == "table" and opts or {}
    local owns_pool = false
    local pool = opts.pool
    if not pool then
        pool = HttpWorker.Pool.new({
            max_workers = opts.max_workers,
            is_high_ram = opts.is_high_ram,
            is_ultra_low_ram = opts.is_ultra_low_ram,
            ram_tier = opts.ram_tier,
            ram_info = opts.ram_info,
        })
        owns_pool = true
    end
    local server_url = type(opts.server_url) == "string" and opts.server_url:gsub("/+$", "") or ""
    local username = (type(opts.username) == "string" and opts.username ~= "") and opts.username or nil
    local scope_key = (type(opts.scope_key) == "string" and opts.scope_key ~= "") and opts.scope_key or nil
    if scope_key == nil and server_url ~= "" and username ~= nil then
        local ok_os, OfflineStore = pcall(require, "offline.offline_store")
        if ok_os and type(OfflineStore) == "table" and type(OfflineStore.computeScopeKey) == "function" then
            scope_key = OfflineStore.computeScopeKey(server_url, username)
        end
    end
    local writer_id
    if type(opts.progress_writer_id) == "string"
        and #opts.progress_writer_id == 32
        and opts.progress_writer_id:match("^[0-9a-f]+$") then
        writer_id = opts.progress_writer_id
    else
        writer_id = Util.generateProgressWriterId()
    end
    local client = setmetatable({
        server_url = server_url,
        api_key = opts.api_key,
        username = username,
        device_id = opts.device_id,
        scope_key = scope_key,
        insecure_tls = opts.insecure_tls == true,
        custom_cafile = opts.custom_cafile,
        pool = pool,
        _owns_pool = owns_pool,
        _storage = opts.storage,
        _storage_opts = opts.storage_opts,
        diag_logger = opts.diag_logger or opts.diag,
        json = Util.resolveJson(opts.json),
        server_capabilities = {},
        parsed_capabilities = OffloadClient.parseCapabilities(nil),
        cloud_settings_supported = true,
        proxy_config = nil,
        _progress_writer_id = writer_id,
        _progress_order_seq = 0,
    }, ApiClient)
    if type(opts.proxy_config) == "table" then
        client:setProxyConfig(opts.proxy_config)
    elseif type(opts.proxy) == "table" then
        client:setProxyConfig(opts.proxy)
    elseif opts.proxy_mode ~= nil or opts.proxy_url ~= nil
        or opts.proxy_username ~= nil or opts.proxy_password ~= nil then
        client:setProxyConfig({
            mode = opts.proxy_mode,
            url = opts.proxy_url,
            username = opts.proxy_username,
            password = opts.proxy_password,
        })
    end
    return client
end

function ApiClient:setProxyConfig(proxy_cfg)
    self.proxy_config = type(proxy_cfg) == "table" and Util.copyTable(proxy_cfg) or nil
    if type(self.pool) == "table" and type(self.pool.setProxyConfig) == "function" then
        self.pool:setProxyConfig(self.proxy_config)
    end
end

function ApiClient:_syncScopeKey()
    if type(self.server_url) ~= "string" or self.server_url == "" then
        self.scope_key = nil
        return nil
    end
    local ok_os, OfflineStore = pcall(require, "offline.offline_store")
    if ok_os and type(OfflineStore) == "table" and type(OfflineStore.computeScopeKey) == "function" then
        self.scope_key = OfflineStore.computeScopeKey(self.server_url, self.username)
        return self.scope_key
    end
    return self.scope_key
end

function ApiClient:applyAuthConfig(auth)
    if type(auth) ~= "table" then
        return
    end
    local prev_url = self.server_url
    local prev_key = self.api_key
    if type(auth.server_url) == "string" then
        local normalized = auth.server_url:gsub("/+$", "")
        if normalized ~= self.server_url then
            self:setServerUrl(normalized)
        end
    end
    if auth.api_key ~= nil then
        self:setApiKey(auth.api_key)
    end
    local creds_changed = (self.server_url ~= prev_url)
        or (auth.api_key ~= nil and auth.api_key ~= prev_key)
    if auth.username ~= nil then
        self.username = (type(auth.username) == "string" and auth.username ~= "") and auth.username or nil
    elseif self.api_key == "" or creds_changed then
        self.username = nil
    end
    if type(auth.scope_key) == "string" and auth.scope_key ~= "" then
        self.scope_key = auth.scope_key
    elseif self.server_url == "" or self.api_key == "" then
        self.scope_key = nil
    elseif self.username ~= nil or creds_changed or auth.username == "" then
        self:_syncScopeKey()
    end
    if auth.insecure_tls ~= nil then
        self:setInsecureTls(auth.insecure_tls == true)
    end
    if type(auth.proxy) == "table" then
        self:setProxyConfig(auth.proxy)
    elseif auth.proxy_mode ~= nil or auth.proxy_url ~= nil
        or auth.proxy_username ~= nil or auth.proxy_password ~= nil then
        self:setProxyConfig({
            mode = auth.proxy_mode,
            url = auth.proxy_url,
            username = auth.proxy_username,
            password = auth.proxy_password,
        })
    end
end

function ApiClient:onNetworkConnected()
    if type(self.pool) == "table" and type(self.pool.invalidateProxyProbe) == "function" then
        self.pool:invalidateProxyProbe()
    end
    return true
end

function ApiClient:testProxyConnection(server_url, opts, cb)
    if type(opts) == "function" and cb == nil then
        cb = opts
        opts = {}
    end
    opts = type(opts) == "table" and Util.copyTable(opts) or {}
    local target = (type(server_url) == "string" and server_url ~= "") and server_url or self.server_url
    if opts.insecure_tls == nil then
        opts.insecure_tls = self.insecure_tls
    end
    if opts.custom_cafile == nil then
        opts.custom_cafile = self.custom_cafile
    end
    if type(self.pool) == "table" and type(self.pool.testProxyConnection) == "function" then
        return self.pool:testProxyConnection(target, opts, cb)
    end
    if type(cb) == "function" then
        cb(false, { ok = false, route = "direct", error = "proxy test unavailable" })
    end
    return nil
end

function ApiClient:setServerUrl(url)
    local next_url = type(url) == "string" and url:gsub("/+$", "") or ""
    if next_url ~= self.server_url then
        self.scope_key = nil
    end
    self.server_url = next_url
    self.server_capabilities = {}
    self.parsed_capabilities = OffloadClient.parseCapabilities(nil)
    self.cloud_settings_supported = true
    if type(self.pool) == "table" and type(self.pool.invalidateProxyProbe) == "function" then
        self.pool:invalidateProxyProbe()
    end
end

function ApiClient:setApiKey(api_key)
    if api_key == nil or api_key == "" then
        self.api_key = api_key
        self.username = nil
        self.scope_key = nil
        return
    end
    if self.api_key ~= api_key then
        self.username = nil
    end
    self.api_key = api_key
end

function ApiClient:setDeviceId(device_id)
    self.device_id = device_id
end

function ApiClient:setInsecureTls(flag)
    self.insecure_tls = flag == true
end

function ApiClient:resetCloudSyncSupport()
    self.cloud_settings_supported = true
end

function ApiClient:close()
    self._closed = true
    if self._owns_pool and self.pool and self.pool.closeAll then
        self.pool:closeAll()
    end
end

function ApiClient:_logWarn(msg)
    -- INVARIANT(§1.5): Never log raw API keys, passwords, cookies, or tokens.
    if not self.diag_logger then
        return
    end
    if type(self.diag_logger.record) == "function" then
        pcall(self.diag_logger.record, self.diag_logger, "WARN", "api_client", msg)
    elseif type(self.diag_logger.warn) == "function" then
        pcall(self.diag_logger.warn, self.diag_logger, msg)
    end
end

function ApiClient:_buildUrl(path, query_params)
    local base = self.server_url or ""
    local full = base .. path
    local qs = Util.buildQuery(query_params)
    if qs ~= "" then
        if full:find("?", 1, true) then
            full = full .. "&" .. qs
        else
            full = full .. "?" .. qs
        end
    end
    return full
end

--- Build sanitized request headers with X-API-Key & X-FK115-Device-Id and zero forbidden headers.
-- INVARIANT(§1.3): Strictly omits Origin, Referer, and Sec-Fetch-Site on every API call.
function ApiClient:_buildHeaders(extra_headers, opts)
    local headers = {
        Accept = "application/json",
    }
    local omit_api_key = type(opts) == "table" and opts.omit_api_key == true
    if not omit_api_key and type(self.api_key) == "string" and self.api_key ~= "" then
        headers["X-API-Key"] = self.api_key
    end
    if type(self.device_id) == "string" and self.device_id ~= "" then
        headers["X-FK115-Device-Id"] = self.device_id
    end
    if type(extra_headers) == "table" then
        for k, v in pairs(extra_headers) do
            headers[k] = v
        end
    end
    return HttpWorker.stripForbiddenHeaders(headers)
end

function ApiClient:_requestJson(method, path, req_cfg, cb)
    req_cfg = type(req_cfg) == "table" and req_cfg or {}
    local extra_headers = Util.copyTable(req_cfg.headers)
    local body_str = req_cfg.raw_body
    if body_str == nil and req_cfg.body ~= nil then
        local encoded, enc_err = Util.jsonEncode(self.json, req_cfg.body)
        if not encoded then
            if type(cb) == "function" then
                cb(false, "json encode error: " .. tostring(enc_err), { encode_error = true })
            end
            return nil
        end
        body_str = encoded
        if extra_headers["Content-Type"] == nil then
            extra_headers["Content-Type"] = "application/json"
        end
    end

    local headers = self:_buildHeaders(extra_headers, { omit_api_key = req_cfg.omit_api_key })
    local url = self:_buildUrl(path, req_cfg.query)

    return self.pool:enqueue({
        url = url,
        method = method,
        headers = headers,
        body = body_str,
        lane = req_cfg.lane or HttpWorker.LANE_INTERACTIVE,
        block_timeout = req_cfg.block_timeout,
        total_timeout = req_cfg.total_timeout,
        insecure_tls = self.insecure_tls,
        custom_cafile = self.custom_cafile,
    }, function(res)
        res = type(res) == "table" and res or { ok = false, error = "empty worker result" }
        local decoded = nil
        local decode_err = nil
        if type(res.body) == "string" and res.body ~= "" then
            decoded, decode_err = Util.jsonDecode(self.json, res.body)
        end
        local meta = {
            status = res.status,
            headers = res.headers or {},
            body = decoded,
            raw_body = res.body,
        }
        if not res.ok then
            if type(cb) == "function" then
                cb(false, Util.extractErrorMessage(decoded, res), meta)
            end
            return
        end
        if decode_err then
            if type(cb) == "function" then
                cb(false, "invalid json response: " .. tostring(decode_err), meta)
            end
            return
        end
        if type(cb) == "function" then
            cb(true, decoded ~= nil and decoded or {}, meta)
        end
    end)
end

-- ============================================================================
-- 1. Auth & Server Capability Discovery
-- ============================================================================

function ApiClient:checkAuthStatus(cb)
    return self:_requestJson("GET", "/admin/api/auth/status", nil, function(ok, data, meta)
        if not ok then
            if type(cb) == "function" then
                cb(false, data, meta)
            end
            return
        end
        local caps = (type(data) == "table" and type(data.capabilities) == "table") and data.capabilities or {}
        local parsed_caps = OffloadClient.parseCapabilities(caps)
        self.server_capabilities = caps
        self.parsed_capabilities = parsed_caps
        if type(data) == "table" and type(data.username) == "string" and data.username ~= "" then
            self.username = data.username
            self:_syncScopeKey()
        end
        if type(cb) == "function" then
            cb(true, {
                claimed = data.claimed == true,
                authenticated = data.authenticated == true,
                username = data.username,
                isAdmin = data.isAdmin == true,
                capabilities = caps,
                parsed_capabilities = parsed_caps,
            }, meta)
        end
    end)
end

function ApiClient:loginWithPasswordAndMintKey(username, password, device_label, cb)
    local label = (type(device_label) == "string" and device_label ~= "") and device_label or "e-ink"
    local login_body = {
        username = username,
        password = password,
        remember = true,
    }

    local task_id = self:_requestJson("POST", "/admin/api/auth/login", {
        body = login_body,
        omit_api_key = true,
    }, function(login_ok, login_data, login_meta)
        if not login_ok then
            if type(cb) == "function" then
                cb(false, login_data, login_meta)
            end
            return
        end

        local cookie_header = Util.extractCookieHeader(login_meta and login_meta.headers)
        if not cookie_header then
            if type(cb) == "function" then
                cb(false, "login response missing Set-Cookie header", login_meta)
            end
            return
        end

        local function revokeSessionAndFinish(final_ok, final_payload, final_meta)
            local logout_headers = { Cookie = cookie_header }
            cookie_header = nil
            local logout_task = self:_requestJson("POST", "/admin/api/auth/logout", {
                headers = logout_headers,
                omit_api_key = true,
            }, function()
                if type(cb) == "function" then
                    cb(final_ok, final_payload, final_meta)
                end
            end)
            logout_headers.Cookie = nil
            return logout_task
        end

        self:_requestJson("POST", "/admin/api/auth/api-keys", {
            body = { name = "KOReader (" .. label .. ")" },
            headers = { Cookie = cookie_header },
            omit_api_key = true,
        }, function(mint_ok, mint_data, mint_meta)
            if not mint_ok then
                revokeSessionAndFinish(false, mint_data, mint_meta)
                return
            end
            local record = (type(mint_data) == "table" and type(mint_data.record) == "table")
                and mint_data.record or mint_data
            local minted_key = nil
            if type(mint_data) == "table" then
                minted_key = mint_data.key or mint_data.apiKey or mint_data.api_key or mint_data.token
            end
            if (not minted_key or minted_key == "") and type(record) == "table" then
                minted_key = record.key or record.apiKey or record.api_key
            end
            if type(minted_key) ~= "string" or minted_key == "" then
                revokeSessionAndFinish(false, "api-keys response missing minted key", mint_meta)
                return
            end
            revokeSessionAndFinish(true, {
                api_key = minted_key,
                username = (type(login_data) == "table" and login_data.username) or username,
                isAdmin = (type(login_data) == "table" and login_data.isAdmin == true) or false,
                record = record,
            }, mint_meta)
        end)
    end)
    login_body.password = nil
    return task_id
end

-- ============================================================================
-- 2. 5-Tab Bookshelf & Series Detail
-- ============================================================================

function ApiClient:listLibraries(cb)
    return self:_requestJson("GET", "/api/v1/libraries", nil, cb)
end

function ApiClient:listBookshelfSeries(params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    local query = {}
    if type(params) == "table" then
        local allowed = { "library_id", "merge_bangumi", "sort", "search", "page", "size" }
        for i = 1, #allowed do
            local key = allowed[i]
            if params[key] ~= nil then
                query[key] = params[key]
            end
        end
    end
    return self:_requestJson("GET", "/admin/api/bookshelf/series", { query = query }, cb)
end

function ApiClient:listContinueReading(params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    local query = Util.copyTable(params)
    if query.sort == nil then
        query.sort = "readDate,desc"
    end
    if query.read_status == nil then
        query.read_status = "IN_PROGRESS"
    end
    return self:_requestJson("GET", "/api/v1/books", { query = query }, cb)
end

function ApiClient:listCollections(params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    return self:_requestJson("GET", "/api/v1/collections", { query = params }, cb)
end

function ApiClient:listCollectionSeries(col_id, params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    local path = "/api/v1/collections/" .. Util.urlEncodePath(col_id) .. "/series"
    return self:_requestJson("GET", path, { query = params }, cb)
end

function ApiClient:listReadLists(params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    return self:_requestJson("GET", "/api/v1/readlists", { query = params }, cb)
end

function ApiClient:listReadListBooks(rl_id, params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    local path = "/api/v1/readlists/" .. Util.urlEncodePath(rl_id) .. "/books"
    return self:_requestJson("GET", path, { query = params }, cb)
end

function ApiClient:listHistory(params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    local query = Util.copyTable(params)
    if query.sort == nil then
        query.sort = "readDate,desc"
    end
    if query.read_status == nil then
        query.read_status = { "IN_PROGRESS", "READ" }
    end
    return self:_requestJson("GET", "/api/v1/books", { query = query }, cb)
end

function ApiClient:getSeriesDetail(series_id, cb)
    local path = "/api/v1/series/" .. Util.urlEncodePath(series_id)
    return self:_requestJson("GET", path, nil, cb)
end

function ApiClient:getSeriesVersions(series_id, cb)
    local path = "/admin/api/bookshelf/versions/" .. Util.urlEncodePath(series_id)
    return self:_requestJson("GET", path, nil, cb)
end

function ApiClient:listSeriesBooks(series_id, params, cb)
    if type(params) == "function" and cb == nil then
        cb = params
        params = nil
    end
    local path = "/api/v1/series/" .. Util.urlEncodePath(series_id) .. "/books"
    return self:_requestJson("GET", path, { query = params }, cb)
end

function ApiClient:buildThumbnailUrl(kind, id)
    if kind == "series" then
        return self:_buildUrl("/api/v1/series/" .. Util.urlEncodePath(id) .. "/thumbnail?placeholder=0&defer=1")
    elseif kind == "book" or kind == "books" then
        return self:_buildUrl("/api/v1/books/" .. Util.urlEncodePath(id) .. "/thumbnail?placeholder=0&defer=1")
    end
    return nil, "invalid thumbnail kind: " .. tostring(kind)
end

-- ============================================================================
-- 3. Manga Page List & Single Page Request Router (Phase 2 Seam)
-- ============================================================================

function ApiClient:getBookPages(book_id, cb)
    local path = "/api/v1/books/" .. Util.urlEncodePath(book_id) .. "/pages"
    return self:_requestJson("GET", path, nil, cb)
end

function ApiClient:buildPageRequest(book_id, slot_item, render_profile)
    local is_tbl = type(slot_item) == "table"
    local page = is_tbl and (slot_item.page or slot_item.number or slot_item.page_number) or slot_item
    local page_num = tonumber(page)
    if not page_num or math.floor(page_num) ~= page_num or page_num < 1 then
        return nil, "invalid page number: " .. tostring(page)
    end
    local is_raw = is_tbl and slot_item.raw == true
    local offload_plan = (not is_raw and type(render_profile) == "table"
        and type(render_profile.offload_plan) == "table"
        and render_profile.offload_plan.enabled == true)
        and render_profile.offload_plan or nil
    local enc_id = Util.urlEncodePath(book_id)
    local url
    if is_raw then
        url = (self.server_url or "") .. "/api/v1/books/" .. enc_id .. "/pages/" .. tostring(page_num) .. "/raw"
    elseif offload_plan then
        local offload_query = Util.copyTable(offload_plan.query)
        offload_query.convert = nil
        offload_query.low_bw = nil
        offload_query.zero_based = nil
        offload_query.updateProgress = nil
        if offload_query.eink == nil then
            offload_query.eink = 1
        end
        local qs = Util.buildQuery(offload_query)
        url = (self.server_url or "")
            .. "/opds/v1.2/books/" .. enc_id .. "/pages/" .. tostring(page_num)
            .. "?zero_based=false&updateProgress=false"
        if qs ~= "" then
            url = url .. "&" .. qs
        end
    else
        url = (self.server_url or "")
            .. "/opds/v1.2/books/" .. enc_id .. "/pages/" .. tostring(page_num)
            .. "?convert=jpeg&zero_based=false&updateProgress=false"
        if type(render_profile) == "table" and render_profile.bypass_low_bw then
            url = url .. "&low_bw=0"
        end
    end

    local lane = (is_tbl and slot_item.lane)
        or (type(render_profile) == "table" and render_profile.lane)
        or HttpWorker.LANE_INTERACTIVE

    -- Never pre-assume server ops succeeded; actual applied_ops are decided strictly from X-MA-* response headers.
    local default_applied_ops = offload_plan and {
        cropped = false,
        rotated = false,
        filtered = false,
        fitted = false,
        dithered = false,
    } or {
        cropped = false,
        filtered = false,
        fitted = false,
        dithered = false,
    }

    return {
        url = url,
        method = "GET",
        headers = self:_buildHeaders({ Accept = "*/*" }),
        lane = lane,
        insecure_tls = self.insecure_tls,
        custom_cafile = self.custom_cafile,
        eink_offload = offload_plan ~= nil,
        applied_ops = default_applied_ops,
    }
end

function ApiClient:getBookLoadStatus(book_id, page, cb)
    if type(page) == "function" and cb == nil then
        cb = page
        page = nil
    end
    local path = "/api/v1/books/" .. Util.urlEncodePath(book_id) .. "/load-status"
    local query = (page ~= nil) and { page = page } or nil
    return self:_requestJson("GET", path, { query = query }, cb)
end

function ApiClient:unlockBookArchive(book_id, password, cb)
    local path = "/admin/api/books/" .. Util.urlEncodePath(book_id) .. "/unlock"
    local body = { password = password }
    local task_id = self:_requestJson("POST", path, { body = body }, cb)
    body.password = nil
    return task_id
end

function ApiClient:getBook(book_id, cb)
    local path = "/api/v1/books/" .. Util.urlEncodePath(book_id)
    return self:_requestJson("GET", path, nil, cb)
end

-- ============================================================================
-- 4. Progress Sync, Conflict-Aware Outbox Flush, Cover Upload & EPUB Download
-- ============================================================================

function ApiClient:_nextProgressOrder()
    if type(self._progress_writer_id) ~= "string"
        or #self._progress_writer_id ~= 32
        or not self._progress_writer_id:match("^[0-9a-f]+$") then
        self._progress_writer_id = Util.generateProgressWriterId()
    end
    local next_seq = (tonumber(self._progress_order_seq) or 0) + 1
    self._progress_order_seq = next_seq
    return self._progress_writer_id .. ":" .. string.format("%.0f", next_seq)
end

function ApiClient:patchReadProgress(book_id, payload, cb)
    local clean, err = ApiClient.sanitizeReadProgressPayload(payload)
    if not clean then
        if type(cb) == "function" then
            cb(false, err, { validation_error = true })
        end
        return nil, err
    end
    local path = "/api/v1/books/" .. Util.urlEncodePath(book_id) .. "/read-progress"
    local headers = {
        ["X-FK115-Progress-Order"] = self:_nextProgressOrder(),
    }
    return self:_requestJson("PATCH", path, {
        body = clean,
        headers = headers,
    }, cb)
end

local function normalizeOutboxEntries(raw)
    if type(raw) ~= "table" then
        return {}, "map", {}
    end
    local is_arr, arr_len = isJsonArray(raw)
    local list = {}
    if is_arr then
        for i = 1, arr_len do
            local entry = raw[i]
            if type(entry) == "table" then
                local bid = entry.book_id or entry.bookId
                if bid ~= nil then
                    list[#list + 1] = {
                        book_id = tostring(bid),
                        entry = entry,
                    }
                end
            end
        end
        return list, "array", raw
    end
    local keys = {}
    for k, entry in pairs(raw) do
        if type(entry) == "table" then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
    end)
    for i = 1, #keys do
        local k = keys[i]
        local entry = raw[k]
        local bid = entry.book_id or entry.bookId or k
        list[#list + 1] = {
            book_id = tostring(bid),
            map_key = k,
            entry = entry,
        }
    end
    return list, "map", raw
end

local function buildCasRemoveOpts(storage_opts, entry)
    local remove_opts = Util.copyTable(storage_opts)
    if type(entry) == "table" then
        if entry.client_ts ~= nil then
            remove_opts.expected_client_ts = entry.client_ts
        end
        if entry.page ~= nil then
            remove_opts.expected_page = entry.page
        end
        if entry.completed ~= nil then
            remove_opts.expected_completed = entry.completed == true
        end
        if entry.write_seq ~= nil then remove_opts.expected_write_seq = entry.write_seq end
        if type(entry.scope_key) == "string" and entry.scope_key ~= "" then remove_opts.scope_key = entry.scope_key end
    end
    return remove_opts
end

local function removeFromOutboxStorage(storage_mod, storage_opts, item, raw_outbox, shape)
    local remove_opts = buildCasRemoveOpts(storage_opts, item and item.entry)
    if type(storage_mod.removeProgressOutboxEntry) == "function" then
        storage_mod.removeProgressOutboxEntry(item.book_id, remove_opts)
        return
    end
    if type(storage_mod.removeFromProgressOutbox) == "function" then
        storage_mod.removeFromProgressOutbox(item.book_id, remove_opts)
        return
    end
    if type(storage_mod.removeProgressOutbox) == "function" then
        storage_mod.removeProgressOutbox(item.book_id, remove_opts)
        return
    end
    if shape == "map" then
        raw_outbox[item.map_key] = nil
        raw_outbox[item.book_id] = nil
    else
        for i = #raw_outbox, 1, -1 do
            local e = raw_outbox[i]
            if type(e) == "table" and tostring(e.book_id or e.bookId) == item.book_id then
                table.remove(raw_outbox, i)
            end
        end
    end
    if type(storage_mod.saveProgressOutbox) == "function" then
        storage_mod.saveProgressOutbox(raw_outbox, storage_opts)
    end
end

local function isCloudProgressNewerOrCompleted(book_data, local_entry)
    local rp = type(book_data) == "table" and (book_data.readProgress or book_data.read_progress) or nil
    if type(rp) ~= "table" then
        return false
    end
    if rp.completed == true then
        return true
    end
    local ts_mod = Util.parseTimestampSec(rp.lastModified or rp.last_modified)
    local ts_read = Util.parseTimestampSec(rp.readDate or rp.read_date)
    local cloud_ts = ts_mod
    if ts_read and (not cloud_ts or ts_read > cloud_ts) then
        cloud_ts = ts_read
    end
    local local_ts = Util.parseTimestampSec(
        local_entry.client_ts or local_entry.updated_at or local_entry.timestamp
    )
    local cloud_page = tonumber(rp.page) or 0
    local local_page = tonumber(local_entry.page) or 0
    if cloud_ts ~= nil and local_ts ~= nil and cloud_ts > local_ts and cloud_page >= local_page then
        return true
    end
    return false
end

function ApiClient:flushProgressOutbox(storage_mod, storage_opts, cb)
    if type(storage_mod) == "function" and storage_opts == nil and cb == nil then
        cb = storage_mod
        storage_mod = self._storage
        storage_opts = self._storage_opts
    elseif storage_mod == nil and storage_opts == nil and cb == nil then
        storage_mod = self._storage
        storage_opts = self._storage_opts
    elseif type(storage_opts) == "function" and cb == nil then
        cb = storage_opts
        storage_opts = nil
    end
    if type(storage_mod) ~= "table" or type(storage_mod.loadProgressOutbox) ~= "function" then
        if type(cb) == "function" then
            cb(false, "invalid storage module: missing loadProgressOutbox")
        end
        return
    end
    local raw_outbox = storage_mod.loadProgressOutbox(storage_opts)
    local items, shape, backing = normalizeOutboxEntries(raw_outbox)
    local summary = {
        total = #items,
        flushed = 0,
        discarded = 0,
        failed = 0,
    }
    if #items == 0 then
        if type(cb) == "function" then
            cb(true, summary)
        end
        return
    end

    local idx = 0
    local function processNext()
        idx = idx + 1
        if idx > #items then
            if type(cb) == "function" then
                cb(summary.failed == 0, summary)
            end
            return
        end
        local item = items[idx]
        local item_scope = type(item.entry) == "table" and item.entry.scope_key or nil
        if type(self.scope_key) == "string" and self.scope_key ~= ""
            and type(item_scope) == "string" and item_scope ~= ""
            and item_scope ~= self.scope_key then
            summary.skipped = (summary.skipped or 0) + 1
            processNext()
            return
        end
        self:getBook(item.book_id, function(get_ok, book_data)
            if not get_ok then
                summary.failed = summary.failed + 1
                processNext()
                return
            end
            if isCloudProgressNewerOrCompleted(book_data, item.entry) then
                removeFromOutboxStorage(storage_mod, storage_opts, item, backing, shape)
                summary.discarded = summary.discarded + 1
                processNext()
                return
            end
            local clean = ApiClient.sanitizeReadProgressPayload(item.entry)
            if not clean then
                removeFromOutboxStorage(storage_mod, storage_opts, item, backing, shape)
                summary.discarded = summary.discarded + 1
                processNext()
                return
            end
            self:patchReadProgress(item.book_id, clean, function(patch_ok)
                if patch_ok then
                    removeFromOutboxStorage(storage_mod, storage_opts, item, backing, shape)
                    summary.flushed = summary.flushed + 1
                else
                    summary.failed = summary.failed + 1
                end
                processNext()
            end)
        end)
    end

    processNext()
end

function ApiClient:uploadBookCover(book_id, image_bytes, filename, mime_type, cb)
    if type(image_bytes) ~= "string" or #image_bytes == 0 then
        if type(cb) == "function" then
            cb(false, "empty cover image bytes")
        end
        return nil
    end
    local safe_name = (type(filename) == "string" and filename ~= "") and filename or "cover.jpg"
    safe_name = safe_name:gsub("[\r\n\"\\]", "_")
    local safe_mime = (type(mime_type) == "string" and mime_type ~= "") and mime_type or "image/jpeg"
    safe_mime = safe_mime:gsub("[\r\n]", "")
    local boundary = Util.generateBoundary(image_bytes)
    local multipart_body = table.concat({
        "--", boundary, "\r\n",
        "Content-Disposition: form-data; name=\"file\"; filename=\"", safe_name, "\"\r\n",
        "Content-Type: ", safe_mime, "\r\n\r\n",
        image_bytes, "\r\n",
        "--", boundary, "--\r\n",
    })
    local path = "/api/v1/books/" .. Util.urlEncodePath(book_id) .. "/cover"
    return self:_requestJson("POST", path, {
        raw_body = multipart_body,
        headers = {
            ["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
        },
    }, cb)
end

function ApiClient:downloadEpub(book_id, sink_path, opts, cb, on_progress)
    if type(opts) == "function" then
        on_progress = cb
        cb = opts
        opts = nil
    end
    opts = type(opts) == "table" and opts or {}
    if type(sink_path) ~= "string" or sink_path == "" then
        if type(cb) == "function" then
            cb(false, "missing sink_path")
        end
        return nil
    end
    local url = self:_buildUrl("/api/v1/books/" .. Util.urlEncodePath(book_id) .. "/file")
    local headers = self:_buildHeaders({
        Accept = "application/epub+zip, application/octet-stream, */*",
    })
    return self.pool:enqueue({
        url = url,
        method = "GET",
        headers = headers,
        lane = HttpWorker.LANE_DOWNLOAD,
        sink_path = sink_path,
        resume_from_bytes = opts.resume_from_bytes,
        block_timeout = opts.block_timeout or 15,
        total_timeout = opts.total_timeout or 300,
        insecure_tls = self.insecure_tls,
        custom_cafile = self.custom_cafile,
    }, function(res)
        res = type(res) == "table" and res or { ok = false, error = "empty worker result" }
        local meta = {
            status = res.status,
            headers = res.headers or {},
        }
        if not res.ok then
            if type(cb) == "function" then
                cb(false, res.error or "download failed", meta)
            end
            return
        end
        if type(cb) == "function" then
            cb(true, {
                sink_path = res.sink_path,
                bytes_written = res.bytes_written or 0,
                status = res.status,
                headers = res.headers or {},
            }, meta)
        end
    end, on_progress)
end

-- ============================================================================
-- 5. Three-Layer Independent Cloud Settings Sync (`koreader.*`)
-- ============================================================================

function ApiClient:fetchClientSettings(cb)
    return self:_requestJson("GET", "/api/v1/client-settings/user/list", nil, cb)
end

function ApiClient:_serverSupportsKoreaderSettings()
    return (type(self.server_capabilities) == "table"
        and self.server_capabilities.koreader_settings == true)
        or (type(self.parsed_capabilities) == "table"
            and self.parsed_capabilities.koreader_settings == true)
end

function ApiClient:patchClientSettings(patch_map, cb)
    if self.cloud_settings_supported == false then
        if type(cb) == "function" then
            cb(true, { skipped = true, degraded = true }, { degraded = true })
        end
        return nil
    end
    return self:_requestJson("PATCH", "/api/v1/client-settings/user", {
        body = patch_map,
    }, function(ok, data, meta)
        if not ok and meta and meta.status == 400 then
            if self:_serverSupportsKoreaderSettings() then
                self:_logWarn("cloud client-settings PATCH returned HTTP 400 on capable server; keeping sync enabled")
                if type(cb) == "function" then
                    cb(false, data, meta)
                end
                return
            end
            self.cloud_settings_supported = false
            self:_logWarn("cloud client-settings returned HTTP 400; degrading silently for this session")
            if type(cb) == "function" then
                cb(true, { degraded = true, status = 400 }, meta)
            end
            return
        end
        if type(cb) == "function" then
            cb(ok, data, meta)
        end
    end)
end

function ApiClient:deleteClientSettings(keys_list, cb)
    if self.cloud_settings_supported == false then
        if type(cb) == "function" then
            cb(true, { skipped = true, degraded = true }, { degraded = true })
        end
        return nil
    end
    local req_cfg = {}
    if type(keys_list) == "table" and #keys_list == 0 then
        req_cfg.raw_body = "[]"
        req_cfg.headers = { ["Content-Type"] = "application/json" }
    else
        req_cfg.body = keys_list
    end
    return self:_requestJson("DELETE", "/api/v1/client-settings/user", req_cfg, function(ok, data, meta)
        if not ok and meta and meta.status == 400 then
            if self:_serverSupportsKoreaderSettings() then
                self:_logWarn("cloud client-settings DELETE returned HTTP 400 on capable server; keeping sync enabled")
                if type(cb) == "function" then
                    cb(false, data, meta)
                end
                return
            end
            self.cloud_settings_supported = false
            self:_logWarn("cloud client-settings DELETE returned HTTP 400; degrading silently for this session")
            if type(cb) == "function" then
                cb(true, { degraded = true, status = 400 }, meta)
            end
            return
        end
        if type(cb) == "function" then
            cb(ok, data, meta)
        end
    end)
end

-- ============================================================================
-- 6. E-Ink Diagnostic Probe Upload
-- ============================================================================

function ApiClient:postEinkProbe(device_id, label, report, cb)
    local payload = {
        deviceId = device_id ~= nil and device_id or (self.device_id or ""),
        label = label ~= nil and label or "",
        report = report ~= nil and report or "",
    }
    return self:_requestJson("POST", "/api/v1/eink/probe", {
        body = payload,
    }, cb)
end

return ApiClient
