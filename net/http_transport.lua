-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Subprocess-safe HTTP/HTTPS/self-signed TLS transport layer, length-prefixed pipe IPC codec,
-- POSIX FFI process/pipe adapter, header/URL credential redaction, and 64 KiB streaming disk sink.
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

-- INVARIANT(§1.2, §1.3, §1.4, §1.5, §1.6)

local ProxyTunnel = require("net.proxy_tunnel")

local HttpTransport = {}

-- Default 64 KiB streaming sink chunk ceiling when invoked directly without HttpWorker facade override
-- (authoritative AT-02 binding `STREAM_SINK_CHUNK_BYTES = 65536` stays locked in http_worker.lua).
local DEFAULT_STREAM_SINK_CHUNK_BYTES = 65536
local DEFAULT_BLOCK_TIMEOUT = 5
local DEFAULT_TOTAL_TIMEOUT = 15
local PIPE_READ_SLICE_BYTES = 16384
local PROGRESS_THROTTLE_SEC = 0.10

local PR_SET_PDEATHSIG = 1
local SIGKILL = 9
local WNOHANG = 1
local F_GETFL = 3
local F_SETFL = 4
local POLLIN = 1
local POLLHUP = 16
local POLLERR = 8
local EAGAIN_LINUX = 11
local EINTR = 4

HttpTransport.SIGKILL = SIGKILL

-- Forbidden browser CSRF/origin headers that trigger reverse-proxy 403 rejections.
local FORBIDDEN_HEADERS = {
    origin = true,
    referer = true,
    ["sec-fetch-site"] = true,
}

-- Sensitive headers redacted case-insensitively (never trust socketutil.redact_headers, which misses X-API-Key).
local SENSITIVE_HEADERS = {
    ["x-api-key"] = true,
    ["api-key"] = true,
    ["apikey"] = true,
    ["authorization"] = true,
    ["proxy-authorization"] = true,
    ["cookie"] = true,
    ["set-cookie"] = true,
    ["x-auth-token"] = true,
    ["x-csrf-token"] = true,
}

-- Sensitive query parameter keys redacted case-insensitively from URLs before logging/reporting.
local SENSITIVE_QUERY_KEYS = {
    ["api_key"] = true,
    ["apikey"] = true,
    ["api-key"] = true,
    ["x-api-key"] = true,
    ["x_api_key"] = true,
    ["token"] = true,
    ["access_token"] = true,
    ["refresh_token"] = true,
    ["auth_token"] = true,
    ["id_token"] = true,
    ["session_token"] = true,
    ["authorization"] = true,
    ["auth"] = true,
    ["key"] = true,
    ["password"] = true,
    ["passwd"] = true,
    ["secret"] = true,
    ["client_secret"] = true,
    ["api_secret"] = true,
}

local State = {
    posix_cache = nil,
}

local Util = {}
local Codec = {}
local Posix = {}

HttpTransport.Util = Util
HttpTransport.Codec = Codec
HttpTransport._codec = Codec
HttpTransport.Posix = Posix

-- ============================================================================
-- Low-Level Utilities (Subprocess-Safe, Zero UI/Device Dependencies)
-- ============================================================================

function Util.tryRequire(name)
    local ok, mod = pcall(require, name)
    if ok then
        return mod
    end
    return nil
end

function Util.hasHeaderCI(headers, lower_name)
    if type(headers) ~= "table" then
        return false
    end
    for k in pairs(headers) do
        if type(k) == "string" and string.lower(k) == lower_name then
            return true
        end
    end
    return false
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

function Util.parseHostFromUrl(url)
    if type(url) ~= "string" then
        return nil
    end
    local authority = url:match("^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]+)")
    if not authority then
        return nil
    end
    local hostport = authority:match("^.*@([^@]+)$") or authority
    local ipv6 = hostport:match("^%[([^%]]+)%]")
    if ipv6 then
        return ipv6
    end
    return hostport:match("^([^:]+)")
end

function Util.parentDir(path)
    if type(path) ~= "string" then
        return "."
    end
    return path:match("^(.*)[/\\][^/\\]+$") or "."
end

function Util.fileSize(path)
    local fh = io.open(path, "rb")
    if not fh then
        return nil
    end
    local sz = fh:seek("end")
    fh:close()
    return sz
end

function Util.parseContentRange(headers_tbl)
    local raw = Util.getHeaderCI(headers_tbl, "content-range")
    if type(raw) ~= "string" then
        return nil
    end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if not trimmed or trimmed == "" then
        return nil
    end
    local unit, start_str, end_str, total_str = trimmed:match("^([A-Za-z]+)%s+(%d+)%-(%d+)/([%d%*]+)$")
    if not unit or string.lower(unit) ~= "bytes" then
        return nil
    end
    local range_start = tonumber(start_str)
    local range_end = tonumber(end_str)
    if not range_start or not range_end or range_start < 0 or range_end < range_start then
        return nil
    end
    local total_num = nil
    if total_str ~= "*" then
        if not total_str:match("^%d+$") then
            return nil
        end
        total_num = tonumber(total_str)
        if not total_num or total_num <= 0 or range_end >= total_num then
            return nil
        end
    end
    return {
        start_byte = range_start,
        end_byte = range_end,
        total_str = total_str,
        total_bytes = total_num,
    }
end

function Util.parseTotalBytesFromHeaders(resp_headers)
    local cr = Util.parseContentRange(resp_headers)
    if cr and cr.total_bytes ~= nil then
        return cr.total_bytes
    end
    local content_length = Util.getHeaderCI(resp_headers, "content-length")
    if content_length ~= nil then
        local cl = tonumber(content_length)
        if cl and cl >= 0 then
            return cl
        end
    end
    return nil
end

function Util.defaultClock()
    local ffi_util = Util.tryRequire("ffi/util")
    if ffi_util and ffi_util.getMonotonicTime then
        return function()
            local sec, usec = ffi_util.getMonotonicTime()
            return (sec or 0) + ((usec or 0) * 1e-6)
        end
    end
    local socket_mod = Util.tryRequire("socket")
    if socket_mod and socket_mod.gettime then
        return socket_mod.gettime
    end
    return os.clock
end

-- ============================================================================
-- Binary-Safe, Zero-Eval Length-Prefixed Pipe IPC Codec
-- ============================================================================

function Codec.encodeValue(val, out, depth)
    depth = (depth or 0) + 1
    if depth > 32 then
        out[#out + 1] = "N"
        return
    end
    local tv = type(val)
    if val == nil then
        out[#out + 1] = "N"
    elseif tv == "boolean" then
        out[#out + 1] = val and "T" or "F"
    elseif tv == "number" then
        local ns = string.format("%.17g", val)
        out[#out + 1] = "D" .. tostring(#ns) .. ":" .. ns
    elseif tv == "string" then
        out[#out + 1] = "S" .. tostring(#val) .. ":" .. val
    elseif tv == "table" then
        local keys = {}
        for k in pairs(val) do
            local tk = type(k)
            if tk == "string" or tk == "number" or tk == "boolean" then
                keys[#keys + 1] = k
            end
        end
        out[#out + 1] = "M" .. tostring(#keys) .. ":"
        for i = 1, #keys do
            local k = keys[i]
            Codec.encodeValue(k, out, depth)
            Codec.encodeValue(val[k], out, depth)
        end
    else
        out[#out + 1] = "N"
    end
end

function Codec.decodeValue(buf, pos, depth)
    depth = (depth or 0) + 1
    if depth > 32 then
        return nil, pos, "max decode depth exceeded"
    end
    if pos > #buf then
        return nil, pos, "unexpected EOF"
    end
    local tag = buf:sub(pos, pos)
    pos = pos + 1
    if tag == "N" then
        return nil, pos
    elseif tag == "T" then
        return true, pos
    elseif tag == "F" then
        return false, pos
    elseif tag == "D" or tag == "S" then
        local colon = buf:find(":", pos, true)
        if not colon then
            return nil, pos, "malformed length prefix"
        end
        local len = tonumber(buf:sub(pos, colon - 1))
        if not len or len < 0 then
            return nil, pos, "invalid length prefix"
        end
        local start_idx = colon + 1
        local end_idx = start_idx + len - 1
        if end_idx > #buf then
            return nil, pos, "truncated value"
        end
        local slice = buf:sub(start_idx, end_idx)
        if tag == "D" then
            return tonumber(slice), end_idx + 1
        end
        return slice, end_idx + 1
    elseif tag == "M" then
        local colon = buf:find(":", pos, true)
        if not colon then
            return nil, pos, "malformed table header"
        end
        local count = tonumber(buf:sub(pos, colon - 1))
        if not count or count < 0 then
            return nil, pos, "invalid table count"
        end
        pos = colon + 1
        local tbl = {}
        local rem = count
        while rem > 0 do
            rem = rem - 1
            local k, next_pos, k_err = Codec.decodeValue(buf, pos, depth)
            if k_err then
                return nil, next_pos, k_err
            end
            local v, val_pos, v_err = Codec.decodeValue(buf, next_pos, depth)
            if v_err then
                return nil, val_pos, v_err
            end
            if k ~= nil then
                tbl[k] = v
            end
            pos = val_pos
        end
        return tbl, pos
    end
    return nil, pos, "unknown wire tag: " .. tostring(tag)
end

function Codec.encodeProgressFrame(loaded, total)
    local loaded_num = math.floor(tonumber(loaded) or 0)
    if total ~= nil then
        return "P:" .. tostring(loaded_num) .. ":" .. tostring(math.floor(tonumber(total) or 0)) .. "\n"
    end
    return "P:" .. tostring(loaded_num) .. ":\n"
end

function Codec.encodeResultFrame(res)
    local parts = {}
    Codec.encodeValue(res, parts, 0)
    local payload = table.concat(parts)
    return "R:" .. tostring(#payload) .. "\n" .. payload
end

function Codec.decodeResultPayload(payload)
    if type(payload) ~= "string" or #payload == 0 then
        return nil, "empty result payload"
    end
    local val, next_pos, err = Codec.decodeValue(payload, 1, 0)
    if err then
        return nil, err
    end
    if type(val) ~= "table" then
        return nil, "result payload is not a table"
    end
    return val, nil, next_pos
end

-- ============================================================================
-- Lazy POSIX FFI Adapter (32-bit ARM Safe prctl Varargs & Standard pollfd)
-- ============================================================================

function Posix.getCached()
    if State.posix_cache and State.posix_cache ~= false then
        return State.posix_cache
    end
    return nil
end

-- Lazy POSIX FFI loader guarded against conflicting KOReader cdefs.
function Posix.load()
    if State.posix_cache ~= nil then
        return State.posix_cache or nil
    end
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or not ffi or ffi.os == "Windows" then
        State.posix_cache = false
        return nil
    end
    local C = ffi.C
    local function ensure_cdef(sym, decl)
        local exists = pcall(function()
            return C[sym]
        end)
        if not exists then
            pcall(ffi.cdef, decl)
        end
    end

    -- Pre-load KOReader's official POSIX FFI declarations when running inside KOReader
    -- so `struct pollfd` matches `int poll(struct pollfd *, nfds_t, int)` on all ABIs.
    pcall(require, "ffi/posix_h")

    ensure_cdef("pipe", "int pipe(int pipefd[2]);")
    ensure_cdef("fork", "int fork(void);")
    ensure_cdef("read", "long read(int fd, void *buf, unsigned long count);")
    ensure_cdef("write", "long write(int fd, const void *buf, unsigned long count);")
    ensure_cdef("close", "int close(int fd);")
    ensure_cdef("kill", "int kill(int pid, int sig);")
    ensure_cdef("waitpid", "int waitpid(int pid, int *status, int options);")
    ensure_cdef("getpid", "int getpid(void);")
    ensure_cdef("getppid", "int getppid(void);")
    ensure_cdef("setpgid", "int setpgid(int pid, int pgid);")
    ensure_cdef("fcntl", "int fcntl(int fd, int cmd, ...);")
    ensure_cdef("prctl", "int prctl(int option, ...);")
    ensure_cdef("_exit", "void _exit(int status);")
    local has_pollfd = pcall(ffi.typeof, "struct pollfd")
    if not has_pollfd then
        pcall(ffi.cdef, [[
            struct pollfd {
                int fd;
                short events;
                short revents;
            };
        ]])
    end
    ensure_cdef("poll", "int poll(struct pollfd *fds, unsigned long nfds, int timeout);")

    local o_nonblock = 2048
    if ffi.os == "OSX" then
        o_nonblock = 4
    elseif ffi.arch == "mips" or ffi.arch == "mipsel" then
        o_nonblock = 128
    end
    local ulong_t = ffi.typeof("unsigned long")
    local read_buf = ffi.new("uint8_t[?]", PIPE_READ_SLICE_BYTES)
    local poll_arr = ffi.new("struct pollfd[1]")

    local adapter = {
        is_linux = (ffi.os == "Linux"),
        pipe = function()
            local fds = ffi.new("int[2]")
            if C.pipe(fds) ~= 0 then
                return nil, nil, "pipe failed: errno=" .. tostring(ffi.errno())
            end
            return tonumber(fds[0]), tonumber(fds[1])
        end,
        fork = function()
            return tonumber(C.fork())
        end,
        getpid = function()
            return tonumber(C.getpid())
        end,
        getppid = function()
            return tonumber(C.getppid())
        end,
        setpgid = function(pid, pgid)
            return tonumber(C.setpgid(pid, pgid))
        end,
        setPdeathsigKill = function()
            -- Cast all 4 varargs of prctl() to unsigned long for ARM32/ARM64/x86_64 ABI safety.
            if ffi.os == "Linux" then
                return tonumber(C.prctl(
                    PR_SET_PDEATHSIG,
                    ffi.cast(ulong_t, SIGKILL),
                    ffi.cast(ulong_t, 0),
                    ffi.cast(ulong_t, 0),
                    ffi.cast(ulong_t, 0)
                ))
            end
            return 0
        end,
        setNonBlocking = function(fd)
            local flags = tonumber(C.fcntl(fd, F_GETFL))
            if flags and flags >= 0 then
                C.fcntl(fd, F_SETFL, ffi.cast("int", bit.bor(flags, o_nonblock)))
            end
        end,
        close = function(fd)
            return tonumber(C.close(fd))
        end,
        kill = function(pid, sig)
            return tonumber(C.kill(pid, sig))
        end,
        waitpidNoHang = function(pid)
            local status = ffi.new("int[1]")
            return tonumber(C.waitpid(pid, status, WNOHANG))
        end,
        waitpidBlocking = function(pid)
            local status = ffi.new("int[1]")
            for _attempt = 1, 16 do
                local ret = tonumber(C.waitpid(pid, status, 0))
                if ret ~= -1 then
                    return ret
                end
                if ffi.errno() ~= EINTR then
                    return ret
                end
            end
            return -1
        end,
        writeAll = function(fd, data)
            local total = #data
            local written = 0
            local ptr = ffi.cast("const uint8_t *", data)
            while written < total do
                local n = tonumber(C.write(fd, ptr + written, total - written))
                if n > 0 then
                    written = written + n
                elseif n < 0 then
                    local err = ffi.errno()
                    if err ~= EINTR then
                        return false, err
                    end
                else
                    return false, "short write"
                end
            end
            return true
        end,
        readNonBlocking = function(fd)
            poll_arr[0].fd = fd
            poll_arr[0].events = POLLIN
            poll_arr[0].revents = 0
            local ready = tonumber(C.poll(poll_arr, 1, 0))
            if ready < 0 then
                local err = ffi.errno()
                if err == EINTR then
                    return "", false
                end
                return nil, true, "poll errno=" .. tostring(err)
            end
            if ready == 0 then
                return "", false
            end
            local revents = tonumber(poll_arr[0].revents)
            if bit.band(revents, POLLIN) == 0 then
                if bit.band(revents, bit.bor(POLLHUP, POLLERR)) ~= 0 then
                    return nil, true
                end
                return "", false
            end
            local n = tonumber(C.read(fd, read_buf, PIPE_READ_SLICE_BYTES))
            if n > 0 then
                return ffi.string(read_buf, n), false
            elseif n == 0 then
                return nil, true
            else
                local err = ffi.errno()
                if err == EAGAIN_LINUX or err == EINTR or err == 35 then
                    return "", false
                end
                return nil, true, "read errno=" .. tostring(err)
            end
        end,
        exitImmediate = function(code)
            C._exit(code or 0)
        end,
    }
    State.posix_cache = adapter
    return adapter
end

-- ============================================================================
-- Header Stripping & Case-Insensitive Header/URL Credential Redaction
-- ============================================================================

--- Strip reverse-proxy / CSRF-sensitive headers (`Origin`, `Referer`, `Sec-Fetch-Site`) case-insensitively.
-- Never transmit Origin, Referer, or Sec-Fetch-Site on any HTTP request.
function HttpTransport.stripForbiddenHeaders(headers)
    local out = {}
    if type(headers) ~= "table" then
        return out
    end
    for k, v in pairs(headers) do
        if type(k) == "string" then
            if not FORBIDDEN_HEADERS[string.lower(k)] then
                out[k] = v
            end
        end
    end
    return out
end

--- Return true iff `header_name` carries credentials or session secrets (case-insensitive).
function HttpTransport.isSensitiveHeaderName(header_name)
    if type(header_name) ~= "string" then
        return false
    end
    local low = string.lower(header_name)
    if SENSITIVE_HEADERS[low] then
        return true
    end
    if low:find("api%-?key", 1) or low:find("api_key", 1, true) then
        return true
    end
    if low:find("authorization", 1, true) or low:find("cookie", 1, true) then
        return true
    end
    if low:find("token", 1, true) or low:find("secret", 1, true) or low:find("passwd", 1, true)
        or low:find("password", 1, true)
    then
        return true
    end
    return false
end

--- Return true iff query parameter `key` carries credentials/tokens (case-insensitive).
function HttpTransport.isSensitiveQueryKey(key)
    if type(key) ~= "string" then
        return false
    end
    local low = string.lower(key)
    if SENSITIVE_QUERY_KEYS[low] then
        return true
    end
    if low:match("^api_?key$") or low:match("_api_?key$") or low:match("%-api%-?key$") then
        return true
    end
    if low:match("_token$") or low:match("%-token$") then
        return true
    end
    if low:match("_secret$") or low:match("%-secret$") then
        return true
    end
    if low:match("_password$") or low:match("%-password$") or low:match("_passwd$") then
        return true
    end
    return false
end

--- Redact sensitive HTTP header values case-insensitively without mutating the caller table.
-- Never relies on socketutil.redact_headers (which fails to scrub X-API-Key).
function HttpTransport.redactHeaders(headers)
    local out = {}
    if type(headers) ~= "table" then
        return out
    end
    for k, v in pairs(headers) do
        if type(k) == "string" and HttpTransport.isSensitiveHeaderName(k) then
            out[k] = "[REDACTED]"
        else
            out[k] = v
        end
    end
    return out
end

--- Redact URL authority userinfo (`user:pass@`), proxy URLs, and sensitive query parameter values.
function HttpTransport.redactUrl(url)
    if type(url) ~= "string" or url == "" then
        return url
    end
    if url:match("^[Ss][Oo][Cc][Kk][Ss]5[Hh]?://") then
        return ProxyTunnel.redactProxyUrl(url)
    end
    -- Split off fragment first so query parsing never corrupts #...
    local base_and_query, fragment = url:match("^([^#]*)(#.*)$")
    if not base_and_query then
        base_and_query = url
        fragment = ""
    end

    local before_query, query = base_and_query:match("^([^?]*)%?(.*)$")
    if not before_query then
        before_query = base_and_query
        query = nil
    end

    -- Redact userinfo in `scheme://userinfo@hostport/...` (greedy up to last `@` for passwords with `@`).
    local scheme, authority, path_tail = before_query:match("^([A-Za-z][A-Za-z0-9+.-]*://)([^/]+)(.*)$")
    if scheme and authority then
        local hostport = authority:match("^.*@([^@]+)$")
        if hostport then
            before_query = scheme .. "[REDACTED]@" .. hostport .. (path_tail or "")
        end
    end

    if query == nil then
        return before_query .. fragment
    end

    local parts = {}
    local start_idx = 1
    local q_len = #query
    while start_idx <= q_len do
        local amp = query:find("&", start_idx, true)
        local seg = amp and query:sub(start_idx, amp - 1) or query:sub(start_idx)
        local eq = seg:find("=", 1, true)
        if eq then
            local k = seg:sub(1, eq - 1)
            if HttpTransport.isSensitiveQueryKey(k) then
                parts[#parts + 1] = k .. "=[REDACTED]"
            else
                parts[#parts + 1] = seg
            end
        else
            parts[#parts + 1] = seg
        end
        if not amp then
            break
        end
        start_idx = amp + 1
    end

    return before_query .. "?" .. table.concat(parts, "&") .. fragment
end

--- Redact sensitive headers, proxy credentials/URLs, URL userinfo, and private LAN endpoints in log text.
function HttpTransport.sanitizeLogText(text, proxy_secrets)
    if text == nil then
        return ""
    end
    local s = ProxyTunnel.redactProxyText(tostring(text), proxy_secrets)
    if s == "" then
        return ""
    end
    local padded = "\n" .. s
    for _idx, hpat in ipairs({
        "[Xx]%-[Aa][Pp][Ii]%-[Kk][Ee][Yy]",
        "[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]",
        "[Pp][Rr][Oo][Xx][Yy]%-[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]",
        "[Ss][Ee][Tt]%-[Cc][Oo][Oo][Kk][Ii][Ee]",
        "[Cc][Oo][Oo][Kk][Ii][Ee]",
    }) do
        padded = padded:gsub("([^%w_%-\"'])(" .. hpat .. ")([ \t]*:[ \t]*)([^\r\n]+)", "%1%2%3[REDACTED]")
    end
    s = padded:sub(2)
    s = s:gsub("([A-Za-z][A-Za-z0-9%+%.%-]*://)([^/%s%?#'\"\r\n<>]+@)", "%1[REDACTED]@")
    s = s:gsub("()(%d+%.%d+%.%d+%.%d+)(:?)(%d*)()", function(s_pos, ip, colon, port_digits, e_pos)
        local prev_ch = s_pos > 1 and s:sub(s_pos - 1, s_pos - 1) or ""
        local next_ch = e_pos <= #s and s:sub(e_pos, e_pos) or ""
        local suffix = colon .. port_digits
        if prev_ch:match("[%w%.]") or next_ch:match("[%d%.]") then
            return ip .. suffix
        end
        local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
        if a and b and c and d and a <= 255 and b <= 255 and c <= 255 and d <= 255 and (
            a == 10 or (a == 192 and b == 168) or (a == 172 and b >= 16 and b <= 31)
            or (a == 100 and b >= 64 and b <= 127) or (a == 169 and b == 254)
        ) then
            if colon == ":" and port_digits ~= "" then
                return "[REDACTED_HOST]"
            end
            return "[REDACTED_HOST]" .. suffix
        end
        return ip .. suffix
    end)
    return s
end

--- Build a redacted summary table for safe diagnostic logging of outbound transport requests.
function HttpTransport.redactRequestForLog(req_opts)
    if type(req_opts) ~= "table" then
        return {}
    end
    local redacted_proxy = nil
    if req_opts.proxy ~= nil and req_opts.proxy ~= false and req_opts.proxy ~= "" then
        if type(req_opts.proxy) == "table" then
            local raw_p = req_opts.proxy.proxy_url or req_opts.proxy.proxy or req_opts.proxy.url
            if type(raw_p) == "string" and raw_p ~= "" then
                redacted_proxy = ProxyTunnel.redactProxyUrl(raw_p)
            elseif type(req_opts.proxy.scheme) == "string" and req_opts.proxy.scheme ~= "" then
                redacted_proxy = string.lower(req_opts.proxy.scheme) .. "://<redacted-proxy>"
            else
                redacted_proxy = "<redacted-proxy>"
            end
        else
            redacted_proxy = ProxyTunnel.redactProxyUrl(tostring(req_opts.proxy))
        end
    end
    return {
        method = string.upper(req_opts.method or "GET"),
        url = HttpTransport.redactUrl(req_opts.url),
        headers = HttpTransport.redactHeaders(req_opts.headers),
        has_body = type(req_opts.body) == "string" and #req_opts.body > 0,
        sink_path = req_opts.sink_path,
        insecure_tls = req_opts.insecure_tls == true,
        proxy = redacted_proxy,
    }
end

-- ============================================================================
-- Socket / TLS Factory & Proxy Tunnel Integration (Direct + HTTP/CONNECT/SOCKS5)
-- ============================================================================

--- Parse optional proxy configuration (`opts.proxy`) into a normalized descriptor.
function HttpTransport.parseProxyConfig(proxy_opt)
    return ProxyTunnel.parseConfig(proxy_opt)
end

-- Custom socket.http.request `create` factory for `insecure_tls = true` on HTTPS.
-- Bypasses koreader-base's check_hostname.patch via direct ssl.wrap + sni + dohandshake.
local function makeInsecureTlsCreate(socket_mod, ssl_mod, fallback_host, block_timeout, total_timeout)
    local tls_params = {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
        verify = "none",
    }
    return function()
        local raw_sock, sock_err = socket_mod.tcp()
        if not raw_sock then
            return nil, sock_err
        end
        local conn = {
            sock = raw_sock,
            _block_timeout = block_timeout,
            _total_timeout = total_timeout,
        }
        function conn:settimeout(val, mode)
            if mode == "t" then
                self._total_timeout = val
            else
                self._block_timeout = val
            end
            return self.sock:settimeout(val, mode)
        end
        function conn:connect(host, port)
            if self._block_timeout then
                self.sock:settimeout(self._block_timeout, "b")
            end
            if self._total_timeout then
                self.sock:settimeout(self._total_timeout, "t")
            end
            local ok, err = self.sock:connect(host, port)
            if not ok then
                pcall(self.sock.close, self.sock)
                return nil, err
            end
            local wrapped, wrap_err = ssl_mod.wrap(self.sock, tls_params)
            if not wrapped then
                pcall(self.sock.close, self.sock)
                return nil, wrap_err
            end
            self.sock = wrapped
            if self._block_timeout and self.sock.settimeout then
                self.sock:settimeout(self._block_timeout, "b")
            end
            if self._total_timeout and self.sock.settimeout then
                self.sock:settimeout(self._total_timeout, "t")
            end
            local sni_host = (type(host) == "string" and host ~= "") and host or fallback_host
            if self.sock.sni and type(sni_host) == "string" and sni_host ~= "" then
                pcall(self.sock.sni, self.sock, sni_host)
            end
            local hs_ok, hs_err = self.sock:dohandshake()
            if not hs_ok then
                pcall(self.sock.close, self.sock)
                return nil, hs_err
            end
            return 1
        end
        function conn:send(...)
            return self.sock:send(...)
        end
        function conn:receive(...)
            return self.sock:receive(...)
        end
        function conn:close()
            return self.sock:close()
        end
        function conn:shutdown(...)
            return self.sock:shutdown(...)
        end
        function conn:setoption(...)
            return self.sock:setoption(...)
        end
        function conn:getfd()
            return self.sock:getfd()
        end
        function conn:dirty()
            return self.sock:dirty()
        end
        function conn:getstats()
            return self.sock:getstats()
        end
        function conn:setstats(...)
            return self.sock:setstats(...)
        end
        return setmetatable(conn, {
            __index = function(self, key)
                local target = self.sock
                local fn = target and target[key]
                if type(fn) == "function" then
                    return function(proxy, ...)
                        local receiver = (proxy == self) and self.sock or proxy
                        return fn(receiver, ...)
                    end
                end
                return fn
            end,
        })
    end
end

-- Resolve underlying transport function and socket/TLS options for a single request.
-- Routes valid proxy configs through ProxyTunnel unless `_direct_probe == true`.
local function resolveTransportRequest(url, req, opts, deps, block_timeout, total_timeout)
    if opts._direct_probe ~= true and opts.proxy ~= nil and opts.proxy ~= false and opts.proxy ~= "" then
        local proxy_cfg, proxy_err = ProxyTunnel.parseConfig(opts.proxy)
        if proxy_err then
            return nil, proxy_err
        end
        if proxy_cfg then
            if not deps.http_mod then
                return nil, "missing socket.http"
            end
            if type(opts._proxy_factory) == "function" then
                req.create = opts._proxy_factory(proxy_cfg, url, opts, deps, block_timeout, total_timeout)
                return deps.http_mod.request, nil
            end
            local transport, prep_err = ProxyTunnel.prepareTransport(
                proxy_cfg,
                url,
                opts,
                deps,
                block_timeout,
                total_timeout
            )
            if not transport then
                return nil, prep_err or "proxy transport setup failed"
            end
            req.create = transport.create
            if type(transport.override_uri) == "string" and transport.override_uri ~= "" then
                req.uri = transport.override_uri
            end
            if type(transport.proxy_auth_header) == "string" and transport.proxy_auth_header ~= "" then
                req.headers = req.headers or {}
                req.headers["Proxy-Authorization"] = transport.proxy_auth_header
            end
            return deps.http_mod.request, nil
        end
    end

    local is_https = url:match("^[Hh][Tt][Tt][Pp][Ss]://") ~= nil
    if is_https then
        if opts.insecure_tls == true then
            if not deps.http_mod or not deps.socket_mod or not deps.ssl_mod then
                return nil, "missing socket.http/socket/ssl for insecure_tls"
            end
            req.create = makeInsecureTlsCreate(
                deps.socket_mod,
                deps.ssl_mod,
                Util.parseHostFromUrl(url),
                block_timeout,
                total_timeout
            )
            return deps.http_mod.request, nil
        end
        if not deps.https_mod then
            return nil, "missing ssl.https"
        end
        if type(opts.custom_cafile) == "string" and opts.custom_cafile ~= "" then
            req.cafile = opts.custom_cafile
            req.verify = "peer"
            req.protocol = "any"
            req.options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" }
        end
        return deps.https_mod.request, nil
    end

    if not deps.http_mod then
        return nil, "missing socket.http"
    end
    return deps.http_mod.request, nil
end

HttpTransport._makeInsecureTlsCreate = makeInsecureTlsCreate
HttpTransport._resolveTransportRequest = resolveTransportRequest

-- ============================================================================
-- 64 KiB Streaming Disk Sink & Atomic Resume / Commit
-- ============================================================================

-- Stream-copy up to `max_bytes` (or EOF if nil) from `src_fh` to `dst_fh` in fixed 64 KiB chunks.
local function streamCopyChunks(src_fh, dst_fh, chunk_size, max_bytes)
    local copied = 0
    while true do
        local to_read = chunk_size
        if max_bytes ~= nil then
            local rem = max_bytes - copied
            if rem <= 0 then
                break
            end
            if rem < to_read then
                to_read = rem
            end
        end
        local data = src_fh:read(to_read)
        if not data or #data == 0 then
            break
        end
        local ok_w, err_w = dst_fh:write(data)
        if not ok_w then
            return nil, err_w
        end
        copied = copied + #data
    end
    return copied
end

-- Flush, fsync opened file, close, atomic rename, fsync parent directory.
local function finalizeAtomicFile(fh, part_path, final_path, ffi_util)
    local ok_f, err_f = fh:flush()
    if not ok_f then
        pcall(fh.close, fh)
        return false, err_f
    end
    if ffi_util and ffi_util.fsyncOpenedFile then
        pcall(ffi_util.fsyncOpenedFile, fh, true)
    end
    fh:close()
    local ok_ren, err_ren = os.rename(part_path, final_path)
    if not ok_ren then
        return false, err_ren
    end
    if ffi_util and ffi_util.fsyncDirectory then
        pcall(ffi_util.fsyncDirectory, Util.parentDir(final_path))
    end
    return true
end

local function makeStreamSink(stream_state, chunk_limit, on_progress, clock_fn, progress_interval, base_offset)
    local function flush_block(block)
        local ok_w, err_w = stream_state.fh:write(block)
        if not ok_w then
            stream_state.write_err = tostring(err_w)
            return nil, err_w
        end
        stream_state.streamed_bytes = stream_state.streamed_bytes + #block
        stream_state.write_count = stream_state.write_count + 1
        if #block > stream_state.max_write_chunk then
            stream_state.max_write_chunk = #block
        end
        if type(on_progress) == "function" then
            local now = clock_fn()
            if stream_state.last_progress_t == nil or (now - stream_state.last_progress_t) >= progress_interval then
                stream_state.last_progress_t = now
                pcall(on_progress, base_offset + stream_state.streamed_bytes, stream_state.expected_total)
            end
        end
        return 1
    end

    local function flush_remainder()
        if stream_state.buf_len > 0 then
            local block = table.concat(stream_state.buf_parts)
            stream_state.buf_parts = {}
            stream_state.buf_len = 0
            return flush_block(block)
        end
        return 1
    end

    local function sink(chunk, sink_err)
        if chunk == nil then
            if sink_err then
                -- Distinguish ltn12 source errors (e.g. socket "closed"/"timeout") from disk write_err
                -- so interrupted initial streams can still promote verified prefixes to <sink_path>.part.
                stream_state.source_err = tostring(sink_err)
                return nil, sink_err
            end
            return flush_remainder()
        end
        if chunk == "" then
            return 1
        end
        local remaining = chunk
        while #remaining > 0 do
            local need = chunk_limit - stream_state.buf_len
            if #remaining < need then
                stream_state.buf_parts[#stream_state.buf_parts + 1] = remaining
                stream_state.buf_len = stream_state.buf_len + #remaining
                break
            else
                local head = remaining:sub(1, need)
                stream_state.buf_parts[#stream_state.buf_parts + 1] = head
                local block = table.concat(stream_state.buf_parts)
                stream_state.buf_parts = {}
                stream_state.buf_len = 0
                local ok_w, err_w = flush_block(block)
                if not ok_w then
                    return nil, err_w
                end
                remaining = remaining:sub(need + 1)
            end
        end
        return 1
    end

    return sink, flush_remainder
end

local function commitResume206(part_path, resume_tmp, resume_from, chunk_limit, ffi_util)
    local existing_size = Util.fileSize(part_path)
    -- Fail closed if deterministic .part is missing or shorter than resume_from so a 206 tail
    -- can never be promoted as a headerless complete file.
    if existing_size == nil or existing_size < resume_from then
        pcall(os.remove, resume_tmp)
        return nil, "missing or truncated partial file for 206 resume"
    end
    if existing_size == resume_from then
        local dst_fh, open_err = io.open(part_path, "ab")
        if not dst_fh then
            pcall(os.remove, resume_tmp)
            return nil, open_err
        end
        local src_fh, src_err = io.open(resume_tmp, "rb")
        if not src_fh then
            dst_fh:close()
            pcall(os.remove, resume_tmp)
            return nil, src_err
        end
        local copied, copy_err = streamCopyChunks(src_fh, dst_fh, chunk_limit, nil)
        src_fh:close()
        if not copied then
            dst_fh:close()
            pcall(os.remove, resume_tmp)
            return nil, copy_err
        end
        local ok_fl, fl_err = dst_fh:flush()
        if ffi_util and ffi_util.fsyncOpenedFile then
            pcall(ffi_util.fsyncOpenedFile, dst_fh, true)
        end
        dst_fh:close()
        pcall(os.remove, resume_tmp)
        if not ok_fl then
            return nil, fl_err
        end
        return existing_size + copied
    end
    -- existing_size > resume_from: trim existing prefix to resume_from + append resume_tmp in O(1) RAM.
    local merged_path = part_path .. ".merged"
    local dst_fh, open_err = io.open(merged_path, "wb")
    if not dst_fh then
        pcall(os.remove, resume_tmp)
        return nil, open_err
    end
    local old_fh, old_err = io.open(part_path, "rb")
    if not old_fh then
        dst_fh:close()
        pcall(os.remove, merged_path)
        pcall(os.remove, resume_tmp)
        return nil, old_err
    end
    local copied_old, err_old = streamCopyChunks(old_fh, dst_fh, chunk_limit, resume_from)
    old_fh:close()
    if not copied_old or copied_old < resume_from then
        dst_fh:close()
        pcall(os.remove, merged_path)
        pcall(os.remove, resume_tmp)
        return nil, err_old or "missing or truncated partial file for 206 resume"
    end
    local src_fh, src_err = io.open(resume_tmp, "rb")
    if not src_fh then
        dst_fh:close()
        pcall(os.remove, merged_path)
        pcall(os.remove, resume_tmp)
        return nil, src_err
    end
    local copied_new, err_new = streamCopyChunks(src_fh, dst_fh, chunk_limit, nil)
    src_fh:close()
    if not copied_new then
        dst_fh:close()
        pcall(os.remove, merged_path)
        pcall(os.remove, resume_tmp)
        return nil, err_new
    end
    local ok_fin, fin_err = finalizeAtomicFile(dst_fh, merged_path, part_path, ffi_util)
    pcall(os.remove, resume_tmp)
    if not ok_fin then
        pcall(os.remove, merged_path)
        return nil, fin_err
    end
    return copied_old + copied_new
end

-- Flush buffered bytes, fsync, close, and atomically promote an interrupted initial stream
-- from PID-isolated `.<pid>.tmp` into deterministic `<sink_path>.part` for later Range resume.
local function promoteInterruptedPartial(stream_state, flush_remainder, target_tmp, part_path, ffi_util)
    local ok_rem = flush_remainder()
    if ok_rem and not stream_state.write_err and stream_state.streamed_bytes > 0 and stream_state.fh then
        local ok_fl = stream_state.fh:flush()
        if ok_fl then
            if ffi_util and ffi_util.fsyncOpenedFile then
                pcall(ffi_util.fsyncOpenedFile, stream_state.fh, true)
            end
            local ok_cl = stream_state.fh:close()
            stream_state.fh = nil
            if ok_cl then
                local ok_ren = os.rename(target_tmp, part_path)
                if ok_ren then
                    if ffi_util and ffi_util.fsyncDirectory then
                        pcall(ffi_util.fsyncDirectory, Util.parentDir(part_path))
                    end
                    return true
                end
            end
        end
    end
    if stream_state.fh then
        pcall(stream_state.fh.close, stream_state.fh)
        stream_state.fh = nil
    end
    pcall(os.remove, target_tmp)
    return false
end

-- ============================================================================
-- Subprocess-Safe Synchronous HTTP/HTTPS Request Executor
-- ============================================================================

local function getCurrentPid(posix_opt)
    local p = posix_opt or Posix.getCached() or Posix.load()
    if type(p) == "table" and type(p.getpid) == "function" then
        local ok_pid, pid = pcall(p.getpid)
        if ok_pid and tonumber(pid) then
            return tostring(math.floor(tonumber(pid)))
        end
    end
    return "0"
end

local function hasNon200HeaderHint(headers_tbl)
    if type(headers_tbl) ~= "table" or next(headers_tbl) == nil then
        return false
    end
    local status_hdr = Util.getHeaderCI(headers_tbl, "status")
        or Util.getHeaderCI(headers_tbl, ":status")
    if status_hdr ~= nil then
        local parsed_status = tonumber(tostring(status_hdr):match("^%s*(%d%d%d)"))
        if parsed_status and parsed_status ~= 200 then
            return true
        end
    end
    if Util.getHeaderCI(headers_tbl, "location") ~= nil
        or Util.getHeaderCI(headers_tbl, "www-authenticate") ~= nil
        or Util.getHeaderCI(headers_tbl, "proxy-authenticate") ~= nil
        or Util.getHeaderCI(headers_tbl, "retry-after") ~= nil
        or Util.getHeaderCI(headers_tbl, "content-range") ~= nil
    then
        return true
    end
    return false
end

local function buildErrorResult(status_num, headers_tbl, err_msg)
    return {
        ok = false,
        status = status_num,
        headers = headers_tbl or {},
        body = nil,
        sink_path = nil,
        bytes_written = 0,
        error = err_msg,
    }
end

--- Synchronous HTTP/HTTPS request executor (safe inside forked subprocesses).
-- Must NEVER touch UIManager, Device, Screen, NetworkMgr, or Android JNI.
-- Strips forbidden headers and ALWAYS calls socketutil:reset_timeout() outside pcall.
function HttpTransport.requestSync(opts, chunk_bytes_override)
    if type(opts) ~= "table" or type(opts.url) ~= "string" or opts.url == "" then
        return buildErrorResult(nil, {}, "missing url")
    end

    local url = opts.url
    local method = string.upper(opts.method or "GET")
    local block_timeout = tonumber(opts.block_timeout) or DEFAULT_BLOCK_TIMEOUT
    local total_timeout = tonumber(opts.total_timeout) or DEFAULT_TOTAL_TIMEOUT
    local sink_path = opts.sink_path
    local resume_from = math.max(0, math.floor(tonumber(opts.resume_from_bytes) or 0))
    local on_progress = opts.on_progress
    local chunk_limit = tonumber(chunk_bytes_override)
        or tonumber(opts.stream_sink_chunk_bytes)
        or DEFAULT_STREAM_SINK_CHUNK_BYTES

    local socketutil = opts._socketutil
    if socketutil == nil then
        socketutil = Util.tryRequire("socketutil")
    end
    local ffi_util = opts._ffiutil
    if ffi_util == nil then
        ffi_util = Util.tryRequire("ffi/util")
    end
    local ltn12_mod = opts._ltn12 or Util.tryRequire("ltn12")
    local deps = {
        http_mod = opts._http or Util.tryRequire("socket.http"),
        https_mod = opts._https or Util.tryRequire("ssl.https"),
        socket_mod = opts._socket or Util.tryRequire("socket"),
        ssl_mod = opts._ssl or Util.tryRequire("ssl"),
    }
    local clock_fn = opts._clock or Util.defaultClock()
    local progress_interval = opts._progress_interval_sec
    if progress_interval == nil then
        progress_interval = PROGRESS_THROTTLE_SEC
    end

    local req_headers = HttpTransport.stripForbiddenHeaders(opts.headers)
    local req_source = nil
    if type(opts.body) == "string" then
        if #opts.body > 0 then
            if not Util.hasHeaderCI(req_headers, "content-length") then
                req_headers["Content-Length"] = tostring(#opts.body)
            end
            if ltn12_mod and ltn12_mod.source and ltn12_mod.source.string then
                req_source = ltn12_mod.source.string(opts.body)
            else
                local sent = false
                req_source = function()
                    if sent then
                        return nil
                    end
                    sent = true
                    return opts.body
                end
            end
        elseif (method == "POST" or method == "PATCH" or method == "PUT")
            and not Util.hasHeaderCI(req_headers, "content-length")
        then
            req_headers["Content-Length"] = "0"
        end
    end

    if sink_path and resume_from > 0 and not Util.hasHeaderCI(req_headers, "range") then
        req_headers["Range"] = "bytes=" .. tostring(resume_from) .. "-"
    end

    local stream_state = nil
    local part_path = nil
    local target_tmp = nil

    if socketutil and type(socketutil.set_timeout) == "function" then
        socketutil:set_timeout(block_timeout, total_timeout)
    end

    local function execute_request()
        local req = {
            url = url,
            method = method,
            headers = req_headers,
            source = req_source,
            redirect = false,
        }

        local resp_chunks = nil
        local flush_remainder = nil
        if sink_path then
            local pid_str = getCurrentPid(opts._posix)
            part_path = sink_path .. ".part"
            if resume_from > 0 then
                target_tmp = part_path .. "." .. pid_str .. ".resume"
            else
                target_tmp = sink_path .. "." .. pid_str .. ".tmp"
            end
            local fh, open_err = io.open(target_tmp, "wb")
            if not fh then
                return buildErrorResult(nil, {}, "failed to open sink temp file: " .. tostring(open_err))
            end
            stream_state = {
                fh = fh,
                buf_parts = {},
                buf_len = 0,
                streamed_bytes = 0,
                write_count = 0,
                max_write_chunk = 0,
                write_err = nil,
                source_err = nil,
                last_progress_t = nil,
                expected_total = tonumber(opts.expected_total_bytes),
            }
            req.sink, flush_remainder = makeStreamSink(
                stream_state,
                chunk_limit,
                on_progress,
                clock_fn,
                progress_interval,
                resume_from
            )
        else
            resp_chunks = {}
            local max_resp_bytes = tonumber(opts.max_response_bytes)
            local resp_total_bytes = 0
            if max_resp_bytes and max_resp_bytes > 0 then
                req.sink = function(chunk, err)
                    if chunk == nil then
                        if err then
                            return nil, err
                        end
                        return 1
                    end
                    resp_total_bytes = resp_total_bytes + #chunk
                    if resp_total_bytes > max_resp_bytes then
                        return nil, "response body exceeds max_response_bytes limit"
                    end
                    resp_chunks[#resp_chunks + 1] = chunk
                    return 1
                end
            elseif ltn12_mod and ltn12_mod.sink and ltn12_mod.sink.table then
                req.sink = ltn12_mod.sink.table(resp_chunks)
            else
                req.sink = function(chunk, err)
                    if chunk == nil then
                        if err then
                            return nil, err
                        end
                        return 1
                    end
                    resp_chunks[#resp_chunks + 1] = chunk
                    return 1
                end
            end
        end

        local request_fn, dispatch_err = resolveTransportRequest(
            url,
            req,
            opts,
            deps,
            block_timeout,
            total_timeout
        )
        if not request_fn then
            if stream_state and stream_state.fh then
                pcall(stream_state.fh.close, stream_state.fh)
                stream_state.fh = nil
            end
            if target_tmp then
                pcall(os.remove, target_tmp)
            end
            return buildErrorResult(nil, {}, dispatch_err or "transport unavailable")
        end

        local ok_req, status_or_err, resp_headers = request_fn(req)
        local headers_tbl = (type(resp_headers) == "table") and resp_headers or {}
        local status_num = (type(status_or_err) == "number") and status_or_err or nil

        if sink_path then
            local is_200 = (status_num == 200)
            local is_206 = (status_num == 206)
            local status_valid = (resume_from > 0) and (is_200 or is_206) or is_200
            if not ok_req or not status_valid or stream_state.write_err or stream_state.source_err then
                local err_msg = stream_state.write_err
                    or (status_num and ("HTTP " .. tostring(status_num)))
                    or stream_state.source_err
                    or tostring(status_or_err or "request failed")
                local new_size = stream_state.streamed_bytes + stream_state.buf_len
                local existing_part_size = Util.fileSize(part_path)
                local can_promote = (resume_from == 0)
                    and (status_num == nil)
                    and (not hasNon200HeaderHint(headers_tbl))
                    and (not stream_state.write_err)
                    and (new_size > 0)
                    and (existing_part_size == nil or existing_part_size < new_size)
                if can_promote then
                    promoteInterruptedPartial(stream_state, flush_remainder, target_tmp, part_path, ffi_util)
                else
                    if stream_state.fh then
                        pcall(stream_state.fh.close, stream_state.fh)
                        stream_state.fh = nil
                    end
                    pcall(os.remove, target_tmp)
                end
                return buildErrorResult(status_num, headers_tbl, err_msg)
            end

            -- Flush any trailing bytes if transport did not invoke sink(nil).
            local ok_rem, rem_err = flush_remainder()
            if not ok_rem then
                pcall(stream_state.fh.close, stream_state.fh)
                stream_state.fh = nil
                pcall(os.remove, target_tmp)
                return buildErrorResult(status_num, headers_tbl, tostring(rem_err))
            end

            local final_bytes = stream_state.streamed_bytes
            if is_206 and resume_from > 0 then
                local cr = Util.parseContentRange(headers_tbl)
                local cr_err = nil
                if not cr then
                    cr_err = "invalid or missing 206 Content-Range header"
                elseif cr.start_byte ~= resume_from then
                    cr_err = "mismatched 206 Content-Range start offset"
                elseif stream_state.streamed_bytes ~= (cr.end_byte - cr.start_byte + 1) then
                    cr_err = "206 response body length mismatches Content-Range"
                elseif cr.total_bytes == nil or (cr.end_byte + 1) ~= cr.total_bytes then
                    cr_err = "incomplete 206 Content-Range response"
                end
                if cr_err then
                    pcall(stream_state.fh.close, stream_state.fh)
                    stream_state.fh = nil
                    pcall(os.remove, target_tmp)
                    return buildErrorResult(status_num, headers_tbl, cr_err)
                end

                local ok_fl, fl_err = stream_state.fh:flush()
                if ffi_util and ffi_util.fsyncOpenedFile then
                    pcall(ffi_util.fsyncOpenedFile, stream_state.fh, true)
                end
                stream_state.fh:close()
                stream_state.fh = nil
                if not ok_fl then
                    pcall(os.remove, target_tmp)
                    return buildErrorResult(status_num, headers_tbl, tostring(fl_err))
                end
                local merged_bytes, merge_err = commitResume206(
                    part_path,
                    target_tmp,
                    resume_from,
                    chunk_limit,
                    ffi_util
                )
                if not merged_bytes then
                    pcall(os.remove, target_tmp)
                    return buildErrorResult(status_num, headers_tbl, tostring(merge_err))
                end
                if merged_bytes ~= cr.total_bytes then
                    return buildErrorResult(status_num, headers_tbl, "incomplete 206 Content-Range response")
                end
                local ok_ren, ren_err = os.rename(part_path, sink_path)
                if not ok_ren then
                    return buildErrorResult(status_num, headers_tbl, tostring(ren_err))
                end
                if ffi_util and ffi_util.fsyncDirectory then
                    pcall(ffi_util.fsyncDirectory, Util.parentDir(sink_path))
                end
                final_bytes = merged_bytes
            else
                -- HTTP 200 OK (either fresh download or server ignored Range on resume):
                -- atomically replace sink_path and clean any stale deterministic .part file.
                local ok_fin, fin_err = finalizeAtomicFile(stream_state.fh, target_tmp, sink_path, ffi_util)
                stream_state.fh = nil
                if not ok_fin then
                    pcall(os.remove, target_tmp)
                    return buildErrorResult(status_num, headers_tbl, tostring(fin_err))
                end
                pcall(os.remove, part_path)
            end

            local total_bytes = Util.parseTotalBytesFromHeaders(headers_tbl) or final_bytes
            if type(on_progress) == "function" then
                pcall(on_progress, final_bytes, total_bytes)
            end
            return {
                ok = true,
                status = status_num,
                headers = headers_tbl,
                body = nil,
                sink_path = sink_path,
                bytes_written = final_bytes,
                error = nil,
            }
        end

        -- Standard in-memory response mode.
        if not ok_req or status_num == nil then
            return buildErrorResult(nil, headers_tbl, tostring(status_or_err or "request failed"))
        end
        local body_str = table.concat(resp_chunks)
        local ok_http = (status_num >= 200 and status_num < 300)
        return {
            ok = ok_http,
            status = status_num,
            headers = headers_tbl,
            body = body_str,
            sink_path = nil,
            bytes_written = #body_str,
            error = ok_http and nil or ("HTTP " .. tostring(status_num)),
        }
    end

    local http_mod_ref = deps.http_mod
    local has_saved_proxy = type(http_mod_ref) == "table" and http_mod_ref.PROXY ~= nil
    local saved_global_proxy = has_saved_proxy and http_mod_ref.PROXY or nil
    if has_saved_proxy then
        -- Isolate host socket.http.PROXY (prevents Lua `false or _M.PROXY` fallthrough).
        http_mod_ref.PROXY = nil
    end

    local ok_exec, exec_res = pcall(execute_request)

    -- Unconditionally restore host socket.http.PROXY outside pcall.
    if has_saved_proxy then
        http_mod_ref.PROXY = saved_global_proxy
    end

    -- Always close any leaked file handle and clean up in-flight temp file on unexpected exception.
    if stream_state and stream_state.fh then
        pcall(stream_state.fh.close, stream_state.fh)
        stream_state.fh = nil
        if target_tmp then
            pcall(os.remove, target_tmp)
        end
    elseif not ok_exec and target_tmp then
        pcall(os.remove, target_tmp)
    end

    -- Always call socketutil:reset_timeout() outside pcall on both normal and error paths.
    if socketutil and type(socketutil.reset_timeout) == "function" then
        socketutil:reset_timeout()
    end

    if not ok_exec then
        return buildErrorResult(nil, {}, tostring(exec_res))
    end
    return exec_res
end

return HttpTransport
