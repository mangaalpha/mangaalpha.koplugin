-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Subprocess HTTP worker pool with 3-tier priority lanes, 64 KiB streaming disk sink,
-- pure-LAN safety, and serial session queue.
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Session cancellation (`session.obsolete`) and serial worker queue architecture adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, AGPL-3.0)
--   * KOReader opds.koplugin (Copyright (C) KOReader Contributors, AGPL-3.0)
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

local HttpWorker = {}

-- Locked by docs/DECISIONS.md (AT-01, AT-02, AT-12): concurrency, download lane cap, pipe drain budget,
-- streaming chunk, and foreground Wi-Fi keepalive cadence (< KOReader 150s idle Wi-Fi timeout).
HttpWorker.MAX_WORKERS_LOW_RAM = 2
HttpWorker.MAX_WORKERS_HIGH_RAM = 3
HttpWorker.MAX_DOWNLOAD_WORKERS = 1
HttpWorker.PIPE_POLL_BUDGET_SEC = 0.002
HttpWorker.STREAM_SINK_CHUNK_BYTES = 65536
HttpWorker.WIFI_KEEPALIVE_INTERVAL_SEC = 90
HttpWorker.WIFI_KEEPALIVE_IDLE_THRESHOLD_SEC = 75

-- Three-tier priority lanes (strict order: interactive > prefetch > download).
HttpWorker.LANE_INTERACTIVE = "interactive"
HttpWorker.LANE_PREFETCH = "prefetch"
HttpWorker.LANE_DOWNLOAD = "download"

local LANE_ORDER = {
    HttpWorker.LANE_INTERACTIVE,
    HttpWorker.LANE_PREFETCH,
    HttpWorker.LANE_DOWNLOAD,
}

local VALID_LANES = {
    [HttpWorker.LANE_INTERACTIVE] = true,
    [HttpWorker.LANE_PREFETCH] = true,
    [HttpWorker.LANE_DOWNLOAD] = true,
}

-- INVARIANT(§1.3): Forbidden browser CSRF/origin headers that trigger reverse-proxy 403 rejections.
local FORBIDDEN_HEADERS = {
    origin = true,
    referer = true,
    ["sec-fetch-site"] = true,
}

local DEFAULT_BLOCK_TIMEOUT = 5
local DEFAULT_TOTAL_TIMEOUT = 15
local PIPE_READ_SLICE_BYTES = 16384
local POLL_TICK_DELAY_SEC = 0.01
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

-- Module-level registries for FD isolation across multiple pools and onExit cleanup.
-- INVARIANT(§1.2): Track every active pipe FD across all pools so forked children close every non-self FD.
local State = {
    active_pools = {},
    active_pipe_fds = {},
    next_pool_id = 0,
    posix_cache = nil,
    default_clock = nil,
    last_activity_ts = nil,
}

local Util = {}
local Codec = {}
local Posix = {}

function Util.tryRequire(name)
    local ok, mod = pcall(require, name)
    if ok then
        return mod
    end
    return nil
end

function Util.normalizeLane(lane)
    if type(lane) == "string" and VALID_LANES[lane] then
        return lane
    end
    return HttpWorker.LANE_INTERACTIVE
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
    local hostport = authority:match("@(.+)$") or authority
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

function Util.parseTotalBytesFromHeaders(resp_headers)
    local content_range = Util.getHeaderCI(resp_headers, "content-range")
    if type(content_range) == "string" then
        local total_str = content_range:match("bytes%s+%d+%-%d+/(%d+)")
        if total_str then
            return tonumber(total_str)
        end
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

function Util.defaultScheduler()
    local ui_mgr = Util.tryRequire("ui/uimanager")
    if ui_mgr and ui_mgr.scheduleIn then
        return {
            scheduleIn = function(delay, cb)
                ui_mgr:scheduleIn(delay, cb)
            end,
            unschedule = function(cb)
                if ui_mgr.unschedule then
                    ui_mgr:unschedule(cb)
                end
            end,
            preventStandby = function()
                if ui_mgr.preventStandby then
                    ui_mgr:preventStandby()
                end
            end,
            allowStandby = function()
                if ui_mgr.allowStandby then
                    ui_mgr:allowStandby()
                end
            end,
        }
    end
    return {
        scheduleIn = function() end,
        unschedule = function() end,
        preventStandby = function() end,
        allowStandby = function() end,
    }
end

-- Binary-safe, zero-eval wire codec for subprocess pipe result frames.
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

HttpWorker._codec = Codec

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
            -- INVARIANT(§1.2): Cast all 4 varargs of prctl() to unsigned long for ARM32/ARM64/x86_64 ABI safety.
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

--- Strip reverse-proxy / CSRF-sensitive headers (`Origin`, `Referer`, `Sec-Fetch-Site`) case-insensitively.
-- INVARIANT(§1.3): Never transmit Origin, Referer, or Sec-Fetch-Site on any HTTP request.
function HttpWorker.stripForbiddenHeaders(headers)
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

--- Pure-LAN connectivity gate wrapping NetworkMgr:runWhenConnected.
-- INVARIANT(§1.3): Strictly call NetworkMgr:runWhenConnected; NEVER call NetworkMgr:runWhenOnline.
function HttpWorker.runWhenConnected(callback, opts)
    if type(callback) ~= "function" then
        return nil
    end
    local net_mgr = (type(opts) == "table" and opts._network_mgr) or Util.tryRequire("ui/network/manager")
    if net_mgr and type(net_mgr.runWhenConnected) == "function" then
        return net_mgr:runWhenConnected(callback)
    end
    return callback()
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

-- INVARIANT(§1.4): Flush, fsync opened file, close, atomic rename, fsync parent directory.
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
                stream_state.write_err = tostring(sink_err)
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
    if existing_size == nil then
        local ok_ren, err_ren = os.rename(resume_tmp, part_path)
        if not ok_ren then
            return nil, err_ren
        end
        return Util.fileSize(part_path) or 0
    end
    if existing_size < resume_from then
        os.remove(resume_tmp)
        return nil, "resume offset exceeds existing partial file size"
    end
    if existing_size == resume_from then
        local dst_fh, open_err = io.open(part_path, "ab")
        if not dst_fh then
            os.remove(resume_tmp)
            return nil, open_err
        end
        local src_fh, src_err = io.open(resume_tmp, "rb")
        if not src_fh then
            dst_fh:close()
            os.remove(resume_tmp)
            return nil, src_err
        end
        local copied, copy_err = streamCopyChunks(src_fh, dst_fh, chunk_limit, nil)
        src_fh:close()
        if not copied then
            dst_fh:close()
            os.remove(resume_tmp)
            return nil, copy_err
        end
        local ok_fl, fl_err = dst_fh:flush()
        if ffi_util and ffi_util.fsyncOpenedFile then
            pcall(ffi_util.fsyncOpenedFile, dst_fh, true)
        end
        dst_fh:close()
        os.remove(resume_tmp)
        if not ok_fl then
            return nil, fl_err
        end
        return existing_size + copied
    end
    -- existing_size > resume_from: trim existing prefix to resume_from + append resume_tmp in O(1) RAM.
    local merged_path = part_path .. ".merged"
    local dst_fh, open_err = io.open(merged_path, "wb")
    if not dst_fh then
        os.remove(resume_tmp)
        return nil, open_err
    end
    local old_fh, old_err = io.open(part_path, "rb")
    if not old_fh then
        dst_fh:close()
        os.remove(merged_path)
        os.remove(resume_tmp)
        return nil, old_err
    end
    local copied_old, err_old = streamCopyChunks(old_fh, dst_fh, chunk_limit, resume_from)
    old_fh:close()
    if not copied_old then
        dst_fh:close()
        os.remove(merged_path)
        os.remove(resume_tmp)
        return nil, err_old
    end
    local src_fh, src_err = io.open(resume_tmp, "rb")
    if not src_fh then
        dst_fh:close()
        os.remove(merged_path)
        os.remove(resume_tmp)
        return nil, src_err
    end
    local copied_new, err_new = streamCopyChunks(src_fh, dst_fh, chunk_limit, nil)
    src_fh:close()
    if not copied_new then
        dst_fh:close()
        os.remove(merged_path)
        os.remove(resume_tmp)
        return nil, err_new
    end
    local ok_fin, fin_err = finalizeAtomicFile(dst_fh, merged_path, part_path, ffi_util)
    os.remove(resume_tmp)
    if not ok_fin then
        os.remove(merged_path)
        return nil, fin_err
    end
    return copied_old + copied_new
end

--- Synchronous HTTP/HTTPS request executor (safe inside forked subprocesses).
-- INVARIANT(§1.2): Must NEVER touch UIManager, Device, Screen, NetworkMgr, or Android JNI.
-- INVARIANT(§1.3): Strips forbidden headers and ALWAYS calls socketutil:reset_timeout() outside pcall.
function HttpWorker.requestSync(opts)
    if type(opts) ~= "table" or type(opts.url) ~= "string" or opts.url == "" then
        return {
            ok = false,
            status = nil,
            headers = {},
            body = nil,
            sink_path = nil,
            bytes_written = 0,
            error = "missing url",
        }
    end

    local url = opts.url
    local method = string.upper(opts.method or "GET")
    local block_timeout = tonumber(opts.block_timeout) or DEFAULT_BLOCK_TIMEOUT
    local total_timeout = tonumber(opts.total_timeout) or DEFAULT_TOTAL_TIMEOUT
    local sink_path = opts.sink_path
    local resume_from = math.max(0, math.floor(tonumber(opts.resume_from_bytes) or 0))
    local on_progress = opts.on_progress
    local chunk_limit = HttpWorker.STREAM_SINK_CHUNK_BYTES

    local socketutil = opts._socketutil
    if socketutil == nil then
        socketutil = Util.tryRequire("socketutil")
    end
    local ffi_util = opts._ffiutil
    if ffi_util == nil then
        ffi_util = Util.tryRequire("ffi/util")
    end
    local ltn12_mod = opts._ltn12 or Util.tryRequire("ltn12")
    local http_mod = opts._http or Util.tryRequire("socket.http")
    local https_mod = opts._https or Util.tryRequire("ssl.https")
    local socket_mod = opts._socket or Util.tryRequire("socket")
    local ssl_mod = opts._ssl or Util.tryRequire("ssl")
    local clock_fn = opts._clock or Util.defaultClock()
    local progress_interval = opts._progress_interval_sec
    if progress_interval == nil then
        progress_interval = PROGRESS_THROTTLE_SEC
    end

    local req_headers = HttpWorker.stripForbiddenHeaders(opts.headers)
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
        local is_https = url:match("^[Hh][Tt][Tt][Pp][Ss]://") ~= nil
        local req = {
            url = url,
            method = method,
            headers = req_headers,
            source = req_source,
        }

        local resp_chunks = nil
        local flush_remainder = nil
        if sink_path then
            part_path = sink_path .. ".part"
            target_tmp = (resume_from > 0) and (part_path .. ".resume") or part_path
            local fh, open_err = io.open(target_tmp, "wb")
            if not fh then
                return {
                    ok = false,
                    status = nil,
                    headers = {},
                    body = nil,
                    sink_path = nil,
                    bytes_written = 0,
                    error = "failed to open sink temp file: " .. tostring(open_err),
                }
            end
            stream_state = {
                fh = fh,
                buf_parts = {},
                buf_len = 0,
                streamed_bytes = 0,
                write_count = 0,
                max_write_chunk = 0,
                write_err = nil,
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
            if ltn12_mod and ltn12_mod.sink and ltn12_mod.sink.table then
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

        local request_fn
        if is_https then
            if opts.insecure_tls == true then
                if not http_mod or not socket_mod or not ssl_mod then
                    return {
                        ok = false,
                        status = nil,
                        headers = {},
                        body = nil,
                        sink_path = nil,
                        bytes_written = 0,
                        error = "missing socket.http/socket/ssl for insecure_tls",
                    }
                end
                req.create = makeInsecureTlsCreate(
                    socket_mod,
                    ssl_mod,
                    Util.parseHostFromUrl(url),
                    block_timeout,
                    total_timeout
                )
                request_fn = http_mod.request
            else
                if not https_mod then
                    return {
                        ok = false,
                        status = nil,
                        headers = {},
                        body = nil,
                        sink_path = nil,
                        bytes_written = 0,
                        error = "missing ssl.https",
                    }
                end
                if type(opts.custom_cafile) == "string" and opts.custom_cafile ~= "" then
                    req.cafile = opts.custom_cafile
                    req.verify = "peer"
                    req.protocol = "any"
                    req.options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" }
                end
                request_fn = https_mod.request
            end
        else
            if not http_mod then
                return {
                    ok = false,
                    status = nil,
                    headers = {},
                    body = nil,
                    sink_path = nil,
                    bytes_written = 0,
                    error = "missing socket.http",
                }
            end
            request_fn = http_mod.request
        end

        local ok_req, status_or_err, resp_headers = request_fn(req)
        local headers_tbl = (type(resp_headers) == "table") and resp_headers or {}
        local status_num = (type(status_or_err) == "number") and status_or_err or nil

        if sink_path then
            local is_200 = (status_num == 200)
            local is_206 = (status_num == 206)
            if not ok_req or (not is_200 and not is_206) or stream_state.write_err then
                if stream_state.fh then
                    pcall(stream_state.fh.close, stream_state.fh)
                    stream_state.fh = nil
                end
                if resume_from > 0 then
                    os.remove(target_tmp)
                elseif status_num ~= nil or stream_state.streamed_bytes == 0 then
                    os.remove(part_path)
                end
                local err_msg = stream_state.write_err
                    or (status_num and ("HTTP " .. tostring(status_num)))
                    or tostring(status_or_err or "request failed")
                return {
                    ok = false,
                    status = status_num,
                    headers = headers_tbl,
                    body = nil,
                    sink_path = nil,
                    bytes_written = 0,
                    error = err_msg,
                }
            end

            -- Flush any trailing bytes if transport did not invoke sink(nil).
            local ok_rem, rem_err = flush_remainder()
            if not ok_rem then
                pcall(stream_state.fh.close, stream_state.fh)
                stream_state.fh = nil
                os.remove(target_tmp)
                return {
                    ok = false,
                    status = status_num,
                    headers = headers_tbl,
                    body = nil,
                    sink_path = nil,
                    bytes_written = 0,
                    error = tostring(rem_err),
                }
            end

            local final_bytes = stream_state.streamed_bytes
            if is_206 and resume_from > 0 then
                local ok_fl, fl_err = stream_state.fh:flush()
                if ffi_util and ffi_util.fsyncOpenedFile then
                    pcall(ffi_util.fsyncOpenedFile, stream_state.fh, true)
                end
                stream_state.fh:close()
                stream_state.fh = nil
                if not ok_fl then
                    os.remove(target_tmp)
                    return {
                        ok = false,
                        status = status_num,
                        headers = headers_tbl,
                        body = nil,
                        sink_path = nil,
                        bytes_written = 0,
                        error = tostring(fl_err),
                    }
                end
                local merged_bytes, merge_err = commitResume206(part_path, target_tmp, resume_from, chunk_limit, ffi_util)
                if not merged_bytes then
                    return {
                        ok = false,
                        status = status_num,
                        headers = headers_tbl,
                        body = nil,
                        sink_path = nil,
                        bytes_written = 0,
                        error = tostring(merge_err),
                    }
                end
                local ok_ren, ren_err = os.rename(part_path, sink_path)
                if not ok_ren then
                    return {
                        ok = false,
                        status = status_num,
                        headers = headers_tbl,
                        body = nil,
                        sink_path = nil,
                        bytes_written = 0,
                        error = tostring(ren_err),
                    }
                end
                if ffi_util and ffi_util.fsyncDirectory then
                    pcall(ffi_util.fsyncDirectory, Util.parentDir(sink_path))
                end
                final_bytes = merged_bytes
            else
                if resume_from > 0 then
                    -- Server ignored Range and returned full 200 OK: replace stale .part atomically.
                    local ok_part, part_err = finalizeAtomicFile(stream_state.fh, target_tmp, part_path, ffi_util)
                    stream_state.fh = nil
                    if not ok_part then
                        os.remove(target_tmp)
                        return {
                            ok = false,
                            status = status_num,
                            headers = headers_tbl,
                            body = nil,
                            sink_path = nil,
                            bytes_written = 0,
                            error = tostring(part_err),
                        }
                    end
                    local ok_ren, ren_err = os.rename(part_path, sink_path)
                    if not ok_ren then
                        return {
                            ok = false,
                            status = status_num,
                            headers = headers_tbl,
                            body = nil,
                            sink_path = nil,
                            bytes_written = 0,
                            error = tostring(ren_err),
                        }
                    end
                    if ffi_util and ffi_util.fsyncDirectory then
                        pcall(ffi_util.fsyncDirectory, Util.parentDir(sink_path))
                    end
                else
                    local ok_fin, fin_err = finalizeAtomicFile(stream_state.fh, part_path, sink_path, ffi_util)
                    stream_state.fh = nil
                    if not ok_fin then
                        return {
                            ok = false,
                            status = status_num,
                            headers = headers_tbl,
                            body = nil,
                            sink_path = nil,
                            bytes_written = 0,
                            error = tostring(fin_err),
                        }
                    end
                end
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
            return {
                ok = false,
                status = nil,
                headers = headers_tbl,
                body = nil,
                sink_path = nil,
                bytes_written = 0,
                error = tostring(status_or_err or "request failed"),
            }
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

    local ok_exec, exec_res = pcall(execute_request)

    -- Always close any leaked file handle on unexpected exception.
    if stream_state and stream_state.fh then
        pcall(stream_state.fh.close, stream_state.fh)
        stream_state.fh = nil
        if target_tmp then
            pcall(os.remove, target_tmp)
        end
    end

    -- INVARIANT(§1.3): Always call socketutil:reset_timeout() outside pcall on both normal and error paths.
    if socketutil and type(socketutil.reset_timeout) == "function" then
        socketutil:reset_timeout()
    end

    if not ok_exec then
        return {
            ok = false,
            status = nil,
            headers = {},
            body = nil,
            sink_path = nil,
            bytes_written = 0,
            error = tostring(exec_res),
        }
    end
    return exec_res
end

-- ============================================================================
-- Bounded Concurrent Subprocess Worker Pool (`HttpWorker.Pool`)
-- ============================================================================

local Pool = {}
Pool.__index = Pool
HttpWorker.Pool = Pool

function Pool.new(opts)
    opts = type(opts) == "table" and opts or {}
    local max_workers = tonumber(opts.max_workers)
    if not max_workers or max_workers < 1 then
        max_workers = opts.is_high_ram and HttpWorker.MAX_WORKERS_HIGH_RAM or HttpWorker.MAX_WORKERS_LOW_RAM
    else
        max_workers = math.floor(max_workers)
    end
    local max_download_workers = tonumber(opts.max_download_workers)
    if not max_download_workers or max_download_workers < 1 then
        max_download_workers = HttpWorker.MAX_DOWNLOAD_WORKERS
    else
        max_download_workers = math.floor(max_download_workers)
    end
    local poll_budget_sec = tonumber(opts.poll_budget_sec) or HttpWorker.PIPE_POLL_BUDGET_SEC

    State.next_pool_id = State.next_pool_id + 1
    local self = setmetatable({
        _pool_id = State.next_pool_id,
        _max_workers = max_workers,
        _max_download_workers = max_download_workers,
        _poll_budget_sec = poll_budget_sec,
        _transport = opts.transport,
        _posix = opts._posix,
        _clock = opts.clock or Util.defaultClock(),
        _scheduler = opts.scheduler or Util.defaultScheduler(),
        _closed = false,
        _next_task_id = 0,
        _rr_index = 1,
        _poll_scheduled = false,
        _standby_holds = 0,
        _queues = {
            [HttpWorker.LANE_INTERACTIVE] = {},
            [HttpWorker.LANE_PREFETCH] = {},
            [HttpWorker.LANE_DOWNLOAD] = {},
        },
        _active = {},
        _active_order = {},
        _active_by_lane = {
            [HttpWorker.LANE_INTERACTIVE] = 0,
            [HttpWorker.LANE_PREFETCH] = 0,
            [HttpWorker.LANE_DOWNLOAD] = 0,
        },
        _active_fds = {},
        _zombie_pids = {},
    }, Pool)

    self._poll_tick_fn = function()
        self._poll_scheduled = false
        self:pollOnce()
    end

    State.active_pools[self._pool_id] = self
    return self
end

function Pool:_acquireStandby(job)
    -- INVARIANT(§1.2): Strictly 1-to-1 preventStandby/allowStandby pairing tracked per job.
    if not job.standby then
        job.standby = true
        self._standby_holds = self._standby_holds + 1
        if self._scheduler and self._scheduler.preventStandby then
            pcall(self._scheduler.preventStandby)
        end
    end
end

function Pool:_releaseStandby(job)
    if job.standby then
        job.standby = false
        self._standby_holds = math.max(0, self._standby_holds - 1)
        if self._scheduler and self._scheduler.allowStandby then
            pcall(self._scheduler.allowStandby)
        end
    end
end

function Pool:_registerFd(fd)
    if fd ~= nil then
        self._active_fds[fd] = true
        State.active_pipe_fds[fd] = true
    end
end

function Pool:_unregisterAndCloseFd(fd, posix)
    if fd == nil then
        return
    end
    self._active_fds[fd] = nil
    State.active_pipe_fds[fd] = nil
    if posix and posix.close then
        pcall(posix.close, fd)
    end
end

function Pool:_ensurePollScheduled()
    if self._closed or self._poll_scheduled then
        return
    end
    if #self._active_order > 0 or next(self._zombie_pids) ~= nil then
        self._poll_scheduled = true
        if self._scheduler and self._scheduler.scheduleIn then
            self._scheduler.scheduleIn(POLL_TICK_DELAY_SEC, self._poll_tick_fn)
        end
    end
end

function Pool:_removeActiveJob(job)
    if not self._active[job.id] then
        return false
    end
    self._active[job.id] = nil
    self._active_by_lane[job.lane] = math.max(0, (self._active_by_lane[job.lane] or 1) - 1)
    for i = 1, #self._active_order do
        if self._active_order[i] == job.id then
            table.remove(self._active_order, i)
            if i < self._rr_index then
                self._rr_index = self._rr_index - 1
            end
            break
        end
    end
    if #self._active_order == 0 or self._rr_index > #self._active_order or self._rr_index < 1 then
        self._rr_index = 1
    end
    return true
end

function Pool:_reapZombies(posix)
    if not posix or not posix.waitpidNoHang then
        return
    end
    local to_clear = {}
    for pid in pairs(self._zombie_pids) do
        local reaped = posix.waitpidNoHang(pid)
        if reaped ~= 0 then
            to_clear[#to_clear + 1] = pid
        end
    end
    for i = 1, #to_clear do
        self._zombie_pids[to_clear[i]] = nil
    end
end

function Pool:_finishJob(job, result)
    if job.done then
        return
    end
    job.done = true
    self:_removeActiveJob(job)
    self:_releaseStandby(job)

    local posix = job._posix
    if job.read_fd ~= nil then
        self:_unregisterAndCloseFd(job.read_fd, posix)
        job.read_fd = nil
    end
    if job.pid ~= nil and posix and posix.waitpidNoHang then
        local reaped = posix.waitpidNoHang(job.pid)
        if reaped == 0 then
            self._zombie_pids[job.pid] = true
        end
        job.pid = nil
    end

    if not job.cancelled and type(job.on_done) == "function" then
        pcall(job.on_done, result)
    end
    if not self._closed then
        self:_dispatch()
        self:_ensurePollScheduled()
    end
end

function Pool:_feedPipeChunk(job, chunk)
    if type(chunk) ~= "string" or #chunk == 0 then
        return false
    end
    if not job.in_result then
        job.line_buf = job.line_buf .. chunk
        while not job.in_result do
            local nl = job.line_buf:find("\n", 1, true)
            if not nl then
                break
            end
            local line = job.line_buf:sub(1, nl - 1)
            job.line_buf = job.line_buf:sub(nl + 1)
            if line:sub(1, 2) == "P:" then
                local loaded_s, total_s = line:match("^P:(%d+):(%-?%d*)$")
                if loaded_s and not job.cancelled and type(job.on_progress) == "function" then
                    local loaded = tonumber(loaded_s)
                    local total = (total_s ~= "" and tonumber(total_s) and tonumber(total_s) >= 0)
                        and tonumber(total_s) or nil
                    pcall(job.on_progress, loaded, total)
                end
            elseif line:sub(1, 2) == "R:" then
                local expected_len = tonumber(line:match("^R:(%d+)$"))
                job.in_result = true
                job.result_expected_len = expected_len or 0
                if #job.line_buf > 0 then
                    job.result_chunks[#job.result_chunks + 1] = job.line_buf
                    job.result_len = job.result_len + #job.line_buf
                    job.line_buf = ""
                end
            end
        end
    else
        job.result_chunks[#job.result_chunks + 1] = chunk
        job.result_len = job.result_len + #chunk
    end

    if job.in_result and job.result_expected_len ~= nil and job.result_len >= job.result_expected_len then
        local payload = table.concat(job.result_chunks):sub(1, job.result_expected_len)
        local decoded, err = Codec.decodeResultPayload(payload)
        if decoded then
            self:_finishJob(job, decoded)
        else
            self:_finishJob(job, {
                ok = false,
                status = nil,
                headers = {},
                body = nil,
                sink_path = nil,
                bytes_written = 0,
                error = "pipe decode error: " .. tostring(err),
            })
        end
        return true
    end
    return false
end

function Pool:_startSubprocessJob(job, posix)
    local read_fd, write_fd, pipe_err = posix.pipe()
    if not read_fd or not write_fd then
        self:_finishJob(job, {
            ok = false,
            status = nil,
            headers = {},
            body = nil,
            sink_path = nil,
            bytes_written = 0,
            error = tostring(pipe_err or "pipe failed"),
        })
        return
    end
    self:_registerFd(read_fd)
    self:_registerFd(write_fd)

    local parent_pid = posix.getpid()
    local pid = posix.fork()
    if pid < 0 then
        self:_unregisterAndCloseFd(read_fd, posix)
        self:_unregisterAndCloseFd(write_fd, posix)
        self:_finishJob(job, {
            ok = false,
            status = nil,
            headers = {},
            body = nil,
            sink_path = nil,
            bytes_written = 0,
            error = "fork failed",
        })
        return
    end

    if pid == 0 then
        -- CHILD PROCESS
        -- INVARIANT(§1.2): First action in forked worker is closing ALL pool pipe FDs except own write_fd.
        for fd in pairs(State.active_pipe_fds) do
            if fd ~= write_fd then
                pcall(posix.close, fd)
            end
        end
        if posix.setpgid then
            pcall(posix.setpgid, 0, 0)
        end
        if posix.setPdeathsigKill then
            pcall(posix.setPdeathsigKill)
        end
        if posix.getppid and parent_pid and posix.getppid() ~= parent_pid then
            posix.exitImmediate(127)
            return
        end

        -- Build child-safe request options (zero UI/Device/Screen/NetworkMgr access).
        local child_opts = {}
        for k, v in pairs(job.req_opts) do
            if k ~= "on_progress" and k ~= "lane" and k ~= "_activity_ts" then
                child_opts[k] = v
            end
        end
        child_opts.on_progress = function(loaded, total)
            posix.writeAll(write_fd, Codec.encodeProgressFrame(loaded, total))
        end

        local ok_call, res = pcall(HttpWorker.requestSync, child_opts)
        if not ok_call then
            res = {
                ok = false,
                status = nil,
                headers = {},
                body = nil,
                sink_path = nil,
                bytes_written = 0,
                error = tostring(res),
            }
        end
        posix.writeAll(write_fd, Codec.encodeResultFrame(res))
        pcall(posix.close, write_fd)
        posix.exitImmediate(0)
        return
    end

    -- PARENT PROCESS
    self:_unregisterAndCloseFd(write_fd, posix)
    if posix.setNonBlocking then
        pcall(posix.setNonBlocking, read_fd)
    end
    job._posix = posix
    job.pid = pid
    job.read_fd = read_fd
    job.line_buf = ""
    job.in_result = false
    job.result_expected_len = nil
    job.result_chunks = {}
    job.result_len = 0
    self:_ensurePollScheduled()
end

function Pool:_startJob(job)
    self._active[job.id] = job
    self._active_order[#self._active_order + 1] = job.id
    self._active_by_lane[job.lane] = (self._active_by_lane[job.lane] or 0) + 1
    self:_acquireStandby(job)
    local activity_ts = job.req_opts and job.req_opts._activity_ts or nil
    if activity_ts == nil and type(self._clock) == "function" then
        activity_ts = self._clock()
    end
    HttpWorker.noteActivity(activity_ts)

    if type(self._transport) == "function" then
        local callbacks = {
            on_progress = function(loaded, total)
                if not job.done and not job.cancelled and type(job.on_progress) == "function" then
                    pcall(job.on_progress, loaded, total)
                end
            end,
            on_done = function(result)
                self:_finishJob(job, result)
            end,
        }
        local ok_t, handle_or_err = pcall(self._transport, job.req_opts, callbacks)
        if not ok_t then
            self:_finishJob(job, {
                ok = false,
                status = nil,
                headers = {},
                body = nil,
                sink_path = nil,
                bytes_written = 0,
                error = tostring(handle_or_err),
            })
            return
        end
        if not job.done and type(handle_or_err) == "table" then
            job.handle = handle_or_err
            if type(handle_or_err.poll) == "function" then
                self:_ensurePollScheduled()
            end
        end
        return
    end

    local posix = self._posix or Posix.load()
    if posix then
        self:_startSubprocessJob(job, posix)
        return
    end

    -- Non-POSIX fallback (e.g., unit test without FFI/fork): synchronous execution.
    local sync_opts = {}
    for k, v in pairs(job.req_opts) do
        sync_opts[k] = v
    end
    sync_opts.on_progress = job.on_progress
    local res = HttpWorker.requestSync(sync_opts)
    self:_finishJob(job, res)
end

function Pool:_popNextRunnableJob()
    for i = 1, #LANE_ORDER do
        local lane = LANE_ORDER[i]
        local q = self._queues[lane]
        if #q > 0 then
            if lane ~= HttpWorker.LANE_DOWNLOAD
                or (self._active_by_lane[HttpWorker.LANE_DOWNLOAD] or 0) < self._max_download_workers
            then
                return table.remove(q, 1)
            end
        end
    end
    return nil
end

function Pool:_dispatch()
    if self._closed then
        return
    end
    while #self._active_order < self._max_workers do
        local job = self:_popNextRunnableJob()
        if not job then
            break
        end
        self:_startJob(job)
    end
end

--- Enqueue a request onto the bounded worker pool (`interactive > prefetch > download`).
function Pool:enqueue(req_opts, on_done, on_progress)
    if self._closed then
        if type(on_done) == "function" then
            pcall(on_done, {
                ok = false,
                status = nil,
                headers = {},
                body = nil,
                sink_path = nil,
                bytes_written = 0,
                error = "pool closed",
            })
        end
        return nil
    end
    req_opts = type(req_opts) == "table" and req_opts or {}
    local lane = Util.normalizeLane(req_opts.lane)
    self._next_task_id = self._next_task_id + 1
    local job = {
        id = self._next_task_id,
        lane = lane,
        req_opts = req_opts,
        on_done = on_done,
        on_progress = on_progress or req_opts.on_progress,
        standby = false,
        cancelled = false,
        done = false,
    }
    local q = self._queues[lane]
    q[#q + 1] = job
    self:_dispatch()
    return job.id
end

--- Round-Robin pipe drain loop sharing a single `PIPE_POLL_BUDGET_SEC` (2ms) budget across all active workers.
function Pool:pollOnce()
    local posix = self._posix or State.posix_cache or nil
    if posix == false then
        posix = nil
    end
    if posix then
        self:_reapZombies(posix)
    end

    local start_t = self._clock()
    local budget = self._poll_budget_sec
    local drained_chunks = 0

    while #self._active_order > 0 do
        local active_count = #self._active_order
        if self._rr_index > active_count or self._rr_index < 1 then
            self._rr_index = 1
        end
        local any_activity = false
        local visited = 0
        while visited < active_count and #self._active_order > 0 do
            if (self._clock() - start_t) >= budget then
                self:_ensurePollScheduled()
                return drained_chunks
            end
            if self._rr_index > #self._active_order then
                self._rr_index = 1
            end
            local job_id = self._active_order[self._rr_index]
            local job = self._active[job_id]
            visited = visited + 1
            -- Advance round-robin cursor BEFORE potential removal so fairness holds across ticks.
            self._rr_index = self._rr_index + 1
            if self._rr_index > #self._active_order then
                self._rr_index = 1
            end

            if job and not job.done then
                if job.read_fd ~= nil and job._posix and job._posix.readNonBlocking then
                    local data, is_eof, read_err = job._posix.readNonBlocking(job.read_fd)
                    if type(data) == "string" and #data > 0 then
                        any_activity = true
                        drained_chunks = drained_chunks + 1
                        self:_feedPipeChunk(job, data)
                    elseif is_eof then
                        any_activity = true
                        if not job.done then
                            local err_msg = read_err or "worker exited unexpectedly"
                            if job.in_result and job.result_len > 0 then
                                local payload = table.concat(job.result_chunks)
                                local decoded = Codec.decodeResultPayload(payload)
                                if decoded then
                                    self:_finishJob(job, decoded)
                                else
                                    self:_finishJob(job, {
                                        ok = false,
                                        status = nil,
                                        headers = {},
                                        body = nil,
                                        sink_path = nil,
                                        bytes_written = 0,
                                        error = err_msg,
                                    })
                                end
                            else
                                self:_finishJob(job, {
                                    ok = false,
                                    status = nil,
                                    headers = {},
                                    body = nil,
                                    sink_path = nil,
                                    bytes_written = 0,
                                    error = err_msg,
                                })
                            end
                        end
                    end
                elseif job.handle and type(job.handle.poll) == "function" then
                    local ok_p, did_work = pcall(job.handle.poll)
                    if ok_p and did_work then
                        any_activity = true
                        drained_chunks = drained_chunks + 1
                    end
                end
            end
        end
        if not any_activity then
            break
        end
    end

    self:_ensurePollScheduled()
    return drained_chunks
end

function Pool:_cancelActiveJob(job)
    if job.done then
        return false
    end
    job.cancelled = true
    job.done = true
    self:_removeActiveJob(job)
    self:_releaseStandby(job)

    if job.handle and type(job.handle.cancel) == "function" then
        pcall(job.handle.cancel)
    end
    local posix = job._posix
    if job.read_fd ~= nil then
        self:_unregisterAndCloseFd(job.read_fd, posix)
        job.read_fd = nil
    end
    if job.pid ~= nil and posix then
        -- INVARIANT(§1.2): Dual-kill process group (-pid) then pid with SIGKILL, then waitpid reap.
        local pid = job.pid
        job.pid = nil
        if posix.kill then
            pcall(posix.kill, -pid, SIGKILL)
            pcall(posix.kill, pid, SIGKILL)
        end
        if posix.waitpidNoHang then
            local reaped = posix.waitpidNoHang(pid)
            if reaped == 0 then
                self._zombie_pids[pid] = true
            end
        end
    end
    return true
end

--- Cancel a specific queued or active task by ID.
function Pool:cancel(task_id)
    if task_id == nil then
        return false
    end
    local active_job = self._active[task_id]
    if active_job then
        self:_cancelActiveJob(active_job)
        if not self._closed then
            self:_dispatch()
            self:_ensurePollScheduled()
        end
        return true
    end
    for i = 1, #LANE_ORDER do
        local q = self._queues[LANE_ORDER[i]]
        for idx = 1, #q do
            if q[idx].id == task_id then
                q[idx].cancelled = true
                q[idx].done = true
                table.remove(q, idx)
                return true
            end
        end
    end
    return false
end

--- Cancel all queued and active tasks belonging to a specific lane.
function Pool:cancelLane(lane)
    local norm_lane = Util.normalizeLane(lane)
    local count = 0
    local q = self._queues[norm_lane]
    count = count + #q
    for i = 1, #q do
        q[i].cancelled = true
        q[i].done = true
    end
    self._queues[norm_lane] = {}

    local active_ids = {}
    for i = 1, #self._active_order do
        local jid = self._active_order[i]
        local job = self._active[jid]
        if job and job.lane == norm_lane then
            active_ids[#active_ids + 1] = jid
        end
    end
    for i = 1, #active_ids do
        local job = self._active[active_ids[i]]
        if job and self:_cancelActiveJob(job) then
            count = count + 1
        end
    end
    if not self._closed then
        self:_dispatch()
        self:_ensurePollScheduled()
    end
    return count
end

--- Cancel all queued and active tasks across all lanes.
function Pool:cancelAll()
    local count = 0
    for i = 1, #LANE_ORDER do
        local lane = LANE_ORDER[i]
        local q = self._queues[lane]
        count = count + #q
        for idx = 1, #q do
            q[idx].cancelled = true
            q[idx].done = true
        end
        self._queues[lane] = {}
    end
    local active_ids = {}
    for i = 1, #self._active_order do
        active_ids[i] = self._active_order[i]
    end
    for i = 1, #active_ids do
        local job = self._active[active_ids[i]]
        if job and self:_cancelActiveJob(job) then
            count = count + 1
        end
    end
    self:_ensurePollScheduled()
    return count
end

--- Permanently shut down the pool, cancel tasks, unschedule timers, reap zombies, and release standby.
function Pool:closeAll()
    self._closed = true
    self:cancelAll()
    if self._poll_scheduled and self._scheduler and self._scheduler.unschedule then
        pcall(self._scheduler.unschedule, self._poll_tick_fn)
    end
    self._poll_scheduled = false
    local posix = self._posix or State.posix_cache or nil
    if posix and posix ~= false then
        self:_reapZombies(posix)
    end
    for fd in pairs(self._active_fds) do
        self._active_fds[fd] = nil
        State.active_pipe_fds[fd] = nil
    end
    -- Defensive safety net: guarantee zero leaked standby locks on exit.
    while self._standby_holds > 0 do
        self._standby_holds = self._standby_holds - 1
        if self._scheduler and self._scheduler.allowStandby then
            pcall(self._scheduler.allowStandby)
        end
    end
    State.active_pools[self._pool_id] = nil
end

function Pool:stats()
    local qi = #self._queues[HttpWorker.LANE_INTERACTIVE]
    local qp = #self._queues[HttpWorker.LANE_PREFETCH]
    local qd = #self._queues[HttpWorker.LANE_DOWNLOAD]
    return {
        active = #self._active_order,
        active_by_lane = {
            [HttpWorker.LANE_INTERACTIVE] = self._active_by_lane[HttpWorker.LANE_INTERACTIVE] or 0,
            [HttpWorker.LANE_PREFETCH] = self._active_by_lane[HttpWorker.LANE_PREFETCH] or 0,
            [HttpWorker.LANE_DOWNLOAD] = self._active_by_lane[HttpWorker.LANE_DOWNLOAD] or 0,
        },
        queued = qi + qp + qd,
        queued_by_lane = {
            [HttpWorker.LANE_INTERACTIVE] = qi,
            [HttpWorker.LANE_PREFETCH] = qp,
            [HttpWorker.LANE_DOWNLOAD] = qd,
        },
        max_workers = self._max_workers,
        max_download_workers = self._max_download_workers,
        standby_holds = self._standby_holds,
    }
end

-- ============================================================================
-- Serial Session Queue (`HttpWorker.Queue`)
-- Preserves opdsforcomic_worker.lua's `session.obsolete` invalidation pattern.
-- ============================================================================

local Queue = {}
Queue.__index = Queue
HttpWorker.Queue = Queue

function Queue.new(pool_or_opts)
    local pool
    local owns_pool = false
    if type(pool_or_opts) == "table" and type(pool_or_opts.enqueue) == "function" then
        pool = pool_or_opts
    elseif type(pool_or_opts) == "table" and type(pool_or_opts.pool) == "table" then
        pool = pool_or_opts.pool
    else
        pool = Pool.new(type(pool_or_opts) == "table" and pool_or_opts or {})
        owns_pool = true
    end
    return setmetatable({
        _pool = pool,
        _owns_pool = owns_pool,
        _session = { obsolete = false },
        _pending = {},
        _in_flight = nil,
        _closed = false,
    }, Queue)
end

function Queue:currentSession()
    return self._session
end

--- Invalidate the current session (marking `session.obsolete = true`) and start a fresh session.
function Queue:newSession()
    self._session.obsolete = true
    if self._in_flight and self._in_flight.pool_task_id then
        self._pool:cancel(self._in_flight.pool_task_id)
    end
    self._in_flight = nil
    self._pending = {}
    self._session = { obsolete = false }
    return self._session
end

Queue.invalidate = Queue.newSession

function Queue:_pump()
    if self._closed or self._pumping then
        return
    end
    self._pumping = true
    while not self._closed and self._in_flight == nil and #self._pending > 0 do
        local item = table.remove(self._pending, 1)
        if not item.session.obsolete then
            self._in_flight = item
            local pool_task_id = self._pool:enqueue(
                item.req_opts,
                function(res)
                    if self._in_flight == item then
                        self._in_flight = nil
                    end
                    if not item.session.obsolete and type(item.on_done) == "function" then
                        pcall(item.on_done, res)
                    end
                    if not self._pumping then
                        self:_pump()
                    end
                end,
                function(loaded, total)
                    if not item.session.obsolete and type(item.on_progress) == "function" then
                        pcall(item.on_progress, loaded, total)
                    end
                end
            )
            if self._in_flight == item then
                item.pool_task_id = pool_task_id
            end
        end
    end
    self._pumping = false
end

function Queue:enqueue(req_opts, on_done, on_progress)
    if self._closed then
        if type(on_done) == "function" then
            pcall(on_done, {
                ok = false,
                status = nil,
                headers = {},
                body = nil,
                sink_path = nil,
                bytes_written = 0,
                error = "queue closed",
            })
        end
        return nil
    end
    local session = self._session
    local item = {
        session = session,
        req_opts = req_opts,
        on_done = on_done,
        on_progress = on_progress,
        pool_task_id = nil,
    }
    self._pending[#self._pending + 1] = item
    self:_pump()
    return session
end

function Queue:cancelAll()
    return self:newSession()
end

function Queue:closeAll()
    self._closed = true
    self:newSession()
    if self._owns_pool then
        self._pool:closeAll()
    end
end

Queue.close = Queue.closeAll

function Queue:stats()
    return {
        active = self._in_flight ~= nil and 1 or 0,
        queued = #self._pending,
    }
end

-- ============================================================================
-- Activity Tracking & Foreground Wi-Fi Keepalive Controller (AT-12)
-- ============================================================================

local function getDefaultClock()
    if not State.default_clock then
        State.default_clock = Util.defaultClock()
    end
    return State.default_clock
end

local function keepaliveNoop() end

local function extractOriginFromUrl(url)
    if type(url) ~= "string" then
        return nil
    end
    local trimmed = url:match("^%s*(.-)%s*$")
    local scheme, authority = trimmed:match("^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]+)")
    if not scheme or not authority or authority == "" then
        return nil
    end
    local hostport = authority:match("@(.+)$") or authority
    if hostport == "" then
        return nil
    end
    return string.lower(scheme) .. "://" .. hostport
end

--- Record the monotonic timestamp of the latest HTTP request dispatch.
function HttpWorker.noteActivity(ts)
    local v = tonumber(ts)
    if v == nil then
        v = getDefaultClock()()
    end
    if type(v) == "number" and v == v then
        State.last_activity_ts = v
    end
    return State.last_activity_ts
end

function HttpWorker.getLastActivityTs()
    return State.last_activity_ts
end

--- Return true iff `url` targets a loopback host (`127.0.0.1`, `localhost`, `::1`, or `[::1]`).
function HttpWorker.isLoopbackUrl(url)
    if type(url) ~= "string" or url == "" then
        return false
    end
    local trimmed = url:match("^%s*(.-)%s*$")
    local authority = trimmed:match("^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]+)")
    if not authority then
        return false
    end
    local hostport = authority:match("@(.+)$") or authority
    local host = hostport:match("^%[([^%]]+)%]")
    if not host then
        if hostport == "::1" then
            host = "::1"
        else
            host = hostport:match("^([^:]+)")
        end
    end
    if not host then
        return false
    end
    local low = string.lower(host)
    return low == "127.0.0.1" or low == "localhost" or low == "::1" or low == "[::1]"
end

--- Create a foreground-only Wi-Fi keepalive controller using UIManager:scheduleIn/unschedule.
-- INVARIANT(§1.3): Never touches NetworkMgr:runWhenOnline or transmits auth/forbidden headers.
-- INVARIANT(§1.6): Never calls UIManager:debounce; unschedules immediately on suspend/stop.
function HttpWorker.createWifiKeepaliveController(opts)
    opts = type(opts) == "table" and opts or {}

    local interval_sec = tonumber(opts.interval_sec) or HttpWorker.WIFI_KEEPALIVE_INTERVAL_SEC
    if interval_sec <= 0 then
        interval_sec = HttpWorker.WIFI_KEEPALIVE_INTERVAL_SEC
    end
    local idle_threshold_sec = tonumber(opts.idle_threshold_sec) or HttpWorker.WIFI_KEEPALIVE_IDLE_THRESHOLD_SEC
    if idle_threshold_sec < 0 then
        idle_threshold_sec = 0
    end

    local clock_fn = type(opts.clock_fn) == "function" and opts.clock_fn or getDefaultClock()
    local started = false
    local stopped = false
    local suspended = false
    local scheduled = false

    local function resolveUIManager()
        if opts.ui_manager ~= nil then
            return opts.ui_manager or nil
        end
        return Util.tryRequire("ui/uimanager")
    end

    local function resolveNetworkMgr()
        if opts.network_mgr ~= nil then
            return opts.network_mgr or nil
        end
        return Util.tryRequire("ui/network/manager")
    end

    local function resolveServerUrl()
        if type(opts.server_url_fn) == "function" then
            local ok_u, url_val = pcall(opts.server_url_fn)
            if ok_u then
                return url_val
            end
            return nil
        end
        return opts.server_url
    end

    local function resolveEnabled()
        if type(opts.enabled_fn) == "function" then
            local ok_e, enabled_val = pcall(opts.enabled_fn)
            if not ok_e then
                return false
            end
            return enabled_val ~= false
        end
        if opts.enabled_fn == false then
            return false
        end
        return true
    end

    local function resolvePool()
        if type(opts.pool) == "table" then
            return opts.pool
        end
        if type(opts.pool_fn) == "function" then
            local ok_p, pool_val = pcall(opts.pool_fn)
            if ok_p then
                return pool_val
            end
        end
        return nil
    end

    local function resolveInsecureTls()
        if type(opts.insecure_tls_fn) == "function" then
            local ok_i, val_i = pcall(opts.insecure_tls_fn)
            return ok_i and (val_i == true) or false
        end
        return opts.insecure_tls == true
    end

    local function resolveCustomCafile()
        if type(opts.custom_cafile_fn) == "function" then
            local ok_c, val_c = pcall(opts.custom_cafile_fn)
            if ok_c and type(val_c) == "string" and val_c ~= "" then
                return val_c
            end
            return nil
        end
        if type(opts.custom_cafile) == "string" and opts.custom_cafile ~= "" then
            return opts.custom_cafile
        end
        return nil
    end

    local timer_cb

    local function cancelTimer()
        if not scheduled then
            return
        end
        scheduled = false
        local ui_mgr = resolveUIManager()
        if type(ui_mgr) == "table" and type(ui_mgr.unschedule) == "function" then
            pcall(ui_mgr.unschedule, ui_mgr, timer_cb)
        end
    end

    local function scheduleNext()
        if not started or stopped or suspended then
            return
        end
        cancelTimer()
        local ui_mgr = resolveUIManager()
        if type(ui_mgr) == "table" and type(ui_mgr.scheduleIn) == "function" then
            scheduled = true
            pcall(ui_mgr.scheduleIn, ui_mgr, interval_sec, timer_cb)
        end
    end

    local function executeTick()
        if stopped then
            return false, "stopped"
        end
        if suspended then
            return false, "suspended"
        end
        if not resolveEnabled() then
            return false, "disabled"
        end
        local url = resolveServerUrl()
        if type(url) ~= "string" or url == "" then
            return false, "empty_url"
        end
        if HttpWorker.isLoopbackUrl(url) then
            return false, "loopback"
        end
        local origin = extractOriginFromUrl(url)
        if not origin then
            return false, "invalid_url"
        end
        local net_mgr = resolveNetworkMgr()
        if type(net_mgr) ~= "table" or type(net_mgr.isConnected) ~= "function" then
            return false, "offline"
        end
        local ok_conn, connected = pcall(net_mgr.isConnected, net_mgr)
        if not ok_conn or connected ~= true then
            return false, "offline"
        end
        local now = clock_fn()
        local last_ts = HttpWorker.getLastActivityTs()
        if type(last_ts) == "number" and type(now) == "number" and now >= last_ts
            and (now - last_ts) < idle_threshold_sec then
            return false, "recently_active"
        end
        local pool = resolvePool()
        if type(pool) ~= "table" or type(pool.enqueue) ~= "function" or pool._closed == true then
            return false, "no_pool"
        end

        local health_url = origin .. "/health"
        pool:enqueue({
            url = health_url,
            method = "GET",
            headers = HttpWorker.stripForbiddenHeaders({}),
            lane = HttpWorker.LANE_PREFETCH,
            block_timeout = 3,
            total_timeout = 5,
            insecure_tls = resolveInsecureTls(),
            custom_cafile = resolveCustomCafile(),
            _activity_ts = now,
        }, keepaliveNoop)
        HttpWorker.noteActivity(now)
        return true, nil
    end

    timer_cb = function()
        scheduled = false
        if not started or stopped or suspended then
            return
        end
        executeTick()
        if started and not stopped and not suspended then
            scheduleNext()
        end
    end

    local controller = {}

    function controller:start()
        stopped = false
        suspended = false
        started = true
        scheduleNext()
        return true
    end

    function controller:stop()
        stopped = true
        started = false
        suspended = false
        cancelTimer()
        return true
    end

    function controller:onSuspend()
        suspended = true
        cancelTimer()
        return true
    end

    function controller:onResume()
        suspended = false
        if started and not stopped then
            scheduleNext()
        end
        return true
    end

    function controller:isRunning()
        return started and (not stopped) and (not suspended)
    end

    function controller:tickNow()
        return executeTick()
    end

    return controller
end

--- Global cleanup hook for main.lua onExit / onCloseWidget.
-- INVARIANT(§1.2): Guarantees all pools kill child workers and release standby locks on exit.
function HttpWorker.closeAll()
    local pools = {}
    for id, pool in pairs(State.active_pools) do
        pools[#pools + 1] = { id = id, pool = pool }
    end
    for i = 1, #pools do
        pcall(pools[i].pool.closeAll, pools[i].pool)
    end
    State.last_activity_ts = nil
end

return HttpWorker
