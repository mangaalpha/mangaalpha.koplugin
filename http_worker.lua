-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Subprocess HTTP worker pool with 3-tier priority lanes, 64 KiB streaming disk sink,
-- pure-LAN safety, serial session queue, and foreground Wi-Fi keepalive controller.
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

-- INVARIANT(§1.2, §1.3, §1.4, §1.5, §1.6)

local Transport = require("net.http_transport")
local ProxyTunnel = require("net.proxy_tunnel")

local HttpWorker = {}

-- Locked by docs/DECISIONS.md (AT-01, AT-02, AT-12): concurrency, download lane cap, pipe drain budget,
-- streaming chunk, and foreground Wi-Fi keepalive cadence (< KOReader 150s idle Wi-Fi timeout).
HttpWorker.MAX_WORKERS_ULTRA_LOW_RAM = 1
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

local POLL_TICK_DELAY_SEC = 0.01
local SIGKILL = Transport.SIGKILL
local Codec = Transport.Codec
local Posix = Transport.Posix
local TransportUtil = Transport.Util

-- Backward-compatible re-exports of transport codec, header stripping, and credential redaction helpers.
HttpWorker._transport = Transport
HttpWorker._proxy_tunnel = ProxyTunnel
HttpWorker._codec = Codec
HttpWorker.stripForbiddenHeaders = Transport.stripForbiddenHeaders
HttpWorker.redactHeaders = Transport.redactHeaders
HttpWorker.redactUrl = Transport.redactUrl
HttpWorker.redactRequestForLog = Transport.redactRequestForLog
HttpWorker.redactProxyUrl = ProxyTunnel.redactProxyUrl
HttpWorker.redactProxyText = ProxyTunnel.redactProxyText

-- Module-level registries for FD isolation across multiple pools and onExit cleanup.
-- Track every active pipe FD across all pools so forked children close every non-self FD.
local State = {
    active_pools = {},
    active_pipe_fds = {},
    next_pool_id = 0,
    default_clock = nil,
    last_activity_ts = nil,
}

local Util = {}

Util.tryRequire = TransportUtil.tryRequire
Util.defaultClock = TransportUtil.defaultClock

function Util.normalizeLane(lane)
    if type(lane) == "string" and VALID_LANES[lane] then
        return lane
    end
    return HttpWorker.LANE_INTERACTIVE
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

--- Pure-LAN connectivity gate wrapping NetworkMgr:runWhenConnected.
-- Strictly call NetworkMgr:runWhenConnected; NEVER call NetworkMgr:runWhenOnline.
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

--- Synchronous HTTP/HTTPS request executor (delegated to net/http_transport.lua).
-- Preserves AT-02 `HttpWorker.STREAM_SINK_CHUNK_BYTES` override without mutating caller opts.
function HttpWorker.requestSync(opts)
    return Transport.requestSync(opts, HttpWorker.STREAM_SINK_CHUNK_BYTES)
end

-- ============================================================================
-- Bounded Concurrent Subprocess Worker Pool (`HttpWorker.Pool`)
-- ============================================================================

local Pool = {}
Pool.__index = Pool
HttpWorker.Pool = Pool

local function extractOriginFromUrl(url)
    if type(url) ~= "string" then
        return nil
    end
    local trimmed = url:match("^%s*(.-)%s*$")
    local scheme, authority = trimmed:match("^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]+)")
    if not scheme or not authority or authority == "" then
        return nil
    end
    local hostport = authority:match("^.*@([^@]+)$") or authority
    if hostport == "" then
        return nil
    end
    return string.lower(scheme) .. "://" .. hostport
end

local function makePoolErrorResult(err_msg)
    return { ok = false, status = nil, headers = {}, body = nil, sink_path = nil, bytes_written = 0, error = err_msg }
end

local function resolvePoolMaxWorkers(opts)
    local explicit = tonumber(opts.max_workers)
    if explicit and explicit >= 1 then
        return math.floor(explicit)
    end
    local ram_info = type(opts.ram_info) == "table" and opts.ram_info
        or (type(opts.ram_tier) == "table" and opts.ram_tier or nil)
    if ram_info then
        if ram_info.is_ultra_low_ram == true or ram_info.tier == "ultra_low" then
            return HttpWorker.MAX_WORKERS_ULTRA_LOW_RAM
        end
        if ram_info.is_high_ram == true or ram_info.tier == "high" then
            return HttpWorker.MAX_WORKERS_HIGH_RAM
        end
        local info_workers = tonumber(ram_info.max_workers)
        if info_workers and info_workers >= 1 then
            return math.floor(info_workers)
        end
        return HttpWorker.MAX_WORKERS_LOW_RAM
    end
    if opts.is_ultra_low_ram == true or opts.ram_tier == "ultra_low" then
        return HttpWorker.MAX_WORKERS_ULTRA_LOW_RAM
    end
    if opts.ram_tier == "high" or opts.is_high_ram == true then
        return HttpWorker.MAX_WORKERS_HIGH_RAM
    end
    if opts.ram_tier == "low" or opts.is_high_ram == false then
        return HttpWorker.MAX_WORKERS_LOW_RAM
    end
    if opts.auto_detect_ram ~= false then
        local rs = Util.tryRequire("reader.render_slots") or Util.tryRequire("reader/render_slots")
        if type(rs) == "table" and type(rs.detectRamTier) == "function" then
            local ok_dt, detected = pcall(rs.detectRamTier)
            if ok_dt and type(detected) == "table" then
                if detected.is_ultra_low_ram == true or detected.tier == "ultra_low" then
                    return HttpWorker.MAX_WORKERS_ULTRA_LOW_RAM
                elseif detected.is_high_ram == true or detected.tier == "high" then
                    return HttpWorker.MAX_WORKERS_HIGH_RAM
                end
                return HttpWorker.MAX_WORKERS_LOW_RAM
            end
        end
    end
    return HttpWorker.MAX_WORKERS_LOW_RAM
end

function Pool.new(opts)
    opts = type(opts) == "table" and opts or {}
    local max_workers = resolvePoolMaxWorkers(opts)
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

    self._proxy_router = ProxyTunnel.newPoolRouter({
        clock = function() return self._clock() end,
        is_closed = function() return self._closed end,
        alloc_id = function()
            self._next_task_id = self._next_task_id + 1
            return self._next_task_id
        end,
        enqueue_raw = function(job_id, lane, req_opts, on_done, on_progress)
            return self:_enqueueRawJob(job_id, lane, req_opts, on_done, on_progress)
        end,
        lane_interactive = HttpWorker.LANE_INTERACTIVE,
        lane_prefetch = HttpWorker.LANE_PREFETCH,
        lane_download = HttpWorker.LANE_DOWNLOAD,
    })

    if opts.proxy_config ~= nil then
        self:setProxyConfig(opts.proxy_config)
    end

    State.active_pools[self._pool_id] = self
    return self
end

--- Configure unified pool-level proxy routing (`off` / `auto` / `always`) for all traffic.
function Pool:setProxyConfig(proxy_cfg)
    return self._proxy_router:setConfig(proxy_cfg)
end

--- Return non-sensitive diagnostic snapshot of current pool proxy state.
function Pool:getProxyState()
    return self._proxy_router:getState()
end

--- Invalidate cached direct-reachability probe (e.g. on Wi-Fi reconnect or proxy change).
function Pool:invalidateProxyProbe()
    return self._proxy_router:invalidate()
end

--- Test explicit or configured proxy reachability against `<server_url>/health` via worker pool.
function Pool:testProxyConnection(server_url, opts, cb)
    return self._proxy_router:testConnection(server_url, opts, cb)
end

function Pool:_acquireStandby(job)
    -- Strictly 1-to-1 preventStandby/allowStandby pairing tracked per job.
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

local function cleanupInflightSinkTemps(req_opts, pid)
    local sink_path = type(req_opts) == "table" and req_opts.sink_path or nil
    if type(sink_path) ~= "string" or sink_path == "" then
        return
    end
    if pid ~= nil then
        local pid_str = tostring(pid)
        pcall(os.remove, sink_path .. "." .. pid_str .. ".tmp")
        pcall(os.remove, sink_path .. ".part." .. pid_str .. ".resume")
        pcall(os.remove, sink_path .. "." .. pid_str .. ".part")
    end
    -- Preserve deterministic <sink_path>.part on cancel so resumed downloads retain their verified prefix.
    pcall(os.remove, sink_path .. ".part.resume")
    pcall(os.remove, sink_path .. ".part.merged")
end

function Pool:_reapZombies(posix)
    if not posix or not posix.waitpidNoHang then
        return
    end
    local to_clear = {}
    for pid, entry in pairs(self._zombie_pids) do
        local reaped = posix.waitpidNoHang(pid)
        if reaped ~= 0 then
            to_clear[#to_clear + 1] = { pid = pid, entry = entry }
        end
    end
    for i = 1, #to_clear do
        local item = to_clear[i]
        self._zombie_pids[item.pid] = nil
        if type(item.entry) == "table" and item.entry.req_opts ~= nil then
            cleanupInflightSinkTemps(item.entry.req_opts, item.pid)
        end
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
        -- First action in forked worker is closing ALL pool pipe FDs except own write_fd.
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

function Pool:_enqueueRawJob(job_id, lane, req_opts, on_done, on_progress)
    local job = {
        id = job_id, lane = lane, req_opts = req_opts, on_done = on_done,
        on_progress = on_progress or req_opts.on_progress,
        standby = false, cancelled = false, done = false,
    }
    local q = self._queues[lane]
    q[#q + 1] = job
    self:_dispatch()
    return job.id
end

--- Enqueue a request onto the bounded worker pool (`interactive > prefetch > download`).
-- Unifies proxy routing (`off` / `auto` single-flight probe / `always`) for all pool traffic.
function Pool:enqueue(req_opts, on_done, on_progress)
    if self._closed then
        if type(on_done) == "function" then pcall(on_done, makePoolErrorResult("pool closed")) end
        return nil
    end
    req_opts = type(req_opts) == "table" and req_opts or {}
    local lane = Util.normalizeLane(req_opts.lane)
    return self._proxy_router:enqueue(lane, req_opts, on_done, on_progress or req_opts.on_progress)
end

--- Promote an in-flight or queued prefetch task in-place to `LANE_INTERACTIVE`.
function Pool:promoteToInteractive(task_id)
    if self._closed or task_id == nil then return false, "not_found" end
    local active_job = self._active[task_id]
    if active_job and not active_job.done and not active_job.cancelled then
        if active_job.lane == HttpWorker.LANE_INTERACTIVE then return true, "already_interactive" end
        if active_job.lane == HttpWorker.LANE_PREFETCH then
            self._active_by_lane[HttpWorker.LANE_PREFETCH] = math.max(
                0, (self._active_by_lane[HttpWorker.LANE_PREFETCH] or 1) - 1
            )
            self._active_by_lane[HttpWorker.LANE_INTERACTIVE] =
                (self._active_by_lane[HttpWorker.LANE_INTERACTIVE] or 0) + 1
            active_job.lane = HttpWorker.LANE_INTERACTIVE
            if type(active_job.req_opts) == "table" then active_job.req_opts.lane = HttpWorker.LANE_INTERACTIVE end
            return true, "promoted_active"
        end
        return false, "not_found"
    end
    local pf_q = self._queues[HttpWorker.LANE_PREFETCH]
    for idx = 1, #pf_q do
        if pf_q[idx].id == task_id then
            local job = table.remove(pf_q, idx)
            if job.done or job.cancelled then return false, "not_found" end
            job.lane = HttpWorker.LANE_INTERACTIVE
            if type(job.req_opts) == "table" then job.req_opts.lane = HttpWorker.LANE_INTERACTIVE end
            local iq = self._queues[HttpWorker.LANE_INTERACTIVE]
            iq[#iq + 1] = job
            self:_dispatch()
            self:_ensurePollScheduled()
            return true, "promoted_queued"
        end
    end
    local iq = self._queues[HttpWorker.LANE_INTERACTIVE]
    for idx = 1, #iq do
        if iq[idx].id == task_id and not iq[idx].done and not iq[idx].cancelled then
            return true, "already_interactive"
        end
    end
    if self._proxy_router and type(self._proxy_router.promoteToInteractive) == "function" then
        local ok_r, reason_r = self._proxy_router:promoteToInteractive(task_id)
        if ok_r then return true, reason_r end
    end
    return false, "not_found"
end

--- Round-Robin pipe drain loop sharing a single `PIPE_POLL_BUDGET_SEC` (2ms) budget across all active workers.
function Pool:pollOnce()
    local posix = self._posix or Posix.getCached()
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
                            local eof_pid = job.pid
                            if job.in_result and job.result_len > 0 then
                                local payload = table.concat(job.result_chunks)
                                local decoded = Codec.decodeResultPayload(payload)
                                if decoded then
                                    self:_finishJob(job, decoded)
                                else
                                    cleanupInflightSinkTemps(job.req_opts, eof_pid)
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
                                cleanupInflightSinkTemps(job.req_opts, eof_pid)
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
    local pid = job.pid
    job.pid = nil
    if pid ~= nil and posix then
        -- Dual-kill process group (-pid) then pid with SIGKILL, then waitpid reap.
        if posix.kill then
            pcall(posix.kill, -pid, SIGKILL)
            pcall(posix.kill, pid, SIGKILL)
        end
        if posix.waitpidNoHang then
            local reaped = posix.waitpidNoHang(pid)
            if reaped == 0 then
                self._zombie_pids[pid] = (type(job.req_opts) == "table")
                    and { req_opts = job.req_opts }
                    or true
            end
        end
    end
    cleanupInflightSinkTemps(job.req_opts, pid)
    return true
end

--- Cancel a specific queued or active task by ID.
function Pool:cancel(task_id)
    if task_id == nil then
        return false
    end
    local probe_id = self._proxy_router:getProbeTaskId()
    local active_job = self._active[task_id]
    if active_job then
        local is_probe = (probe_id ~= nil and active_job.id == probe_id)
            or (type(active_job.req_opts) == "table" and active_job.req_opts._is_router_probe == true)
        self:_cancelActiveJob(active_job)
        if is_probe then
            self._proxy_router:onProbeCancelled(active_job.id)
        end
        if not self._closed then
            self:_dispatch()
            self:_ensurePollScheduled()
        end
        return true
    end
    if self._proxy_router:cancel(task_id) then
        return true
    end
    for i = 1, #LANE_ORDER do
        local q = self._queues[LANE_ORDER[i]]
        for idx = 1, #q do
            if q[idx].id == task_id then
                local job = q[idx]
                local is_probe = (probe_id ~= nil and job.id == probe_id)
                    or (type(job.req_opts) == "table" and job.req_opts._is_router_probe == true)
                job.cancelled = true
                job.done = true
                table.remove(q, idx)
                if is_probe then
                    self._proxy_router:onProbeCancelled(job.id)
                end
                return true
            end
        end
    end
    return false
end

--- Cancel all queued and active tasks belonging to a specific lane.
function Pool:cancelLane(lane)
    local norm_lane = Util.normalizeLane(lane)
    local count = self._proxy_router:cancelLane(norm_lane)
    local probe_id = self._proxy_router:getProbeTaskId()
    local keep_probe = (probe_id ~= nil) and self._proxy_router:hasPending()
    local cancelled_probe = false

    local q = self._queues[norm_lane]
    local kept_q = {}
    for i = 1, #q do
        local job = q[i]
        local is_probe = (probe_id ~= nil and job.id == probe_id)
            or (type(job.req_opts) == "table" and job.req_opts._is_router_probe == true)
        if is_probe and keep_probe then
            kept_q[#kept_q + 1] = job
        else
            job.cancelled = true
            job.done = true
            if is_probe then
                cancelled_probe = true
            else
                count = count + 1
            end
        end
    end
    self._queues[norm_lane] = kept_q

    local active_ids = {}
    for i = 1, #self._active_order do
        local jid = self._active_order[i]
        local job = self._active[jid]
        if job and job.lane == norm_lane then
            local is_probe = (probe_id ~= nil and job.id == probe_id)
                or (type(job.req_opts) == "table" and job.req_opts._is_router_probe == true)
            if not (is_probe and keep_probe) then
                active_ids[#active_ids + 1] = { id = jid, is_probe = is_probe }
            end
        end
    end
    for i = 1, #active_ids do
        local entry = active_ids[i]
        local job = self._active[entry.id]
        if job and self:_cancelActiveJob(job) then
            if entry.is_probe then
                cancelled_probe = true
            else
                count = count + 1
            end
        end
    end
    if cancelled_probe then
        self._proxy_router:onProbeCancelled(probe_id)
    end
    if not self._closed then
        self:_dispatch()
        self:_ensurePollScheduled()
    end
    return count
end

--- Cancel all queued and active tasks across all lanes.
function Pool:cancelAll()
    local count = self._proxy_router:cancelAll()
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

function Pool:_reapZombiesFinal(posix)
    if not posix then
        return
    end
    self:_reapZombies(posix)
    if next(self._zombie_pids) == nil then
        return
    end
    local remaining = {}
    for pid, entry in pairs(self._zombie_pids) do
        remaining[#remaining + 1] = { pid = pid, entry = entry }
    end
    if type(posix.waitpidBlocking) == "function" then
        for i = 1, #remaining do
            local item = remaining[i]
            local ok_w, reaped = pcall(posix.waitpidBlocking, item.pid)
            if ok_w and reaped ~= 0 then
                self._zombie_pids[item.pid] = nil
                if type(item.entry) == "table" and item.entry.req_opts ~= nil then
                    cleanupInflightSinkTemps(item.entry.req_opts, item.pid)
                end
            end
        end
    elseif type(posix.waitpidNoHang) == "function" then
        for _attempt = 1, 8 do
            self:_reapZombies(posix)
            if next(self._zombie_pids) == nil then
                break
            end
        end
    end
end

--- Permanently shut down the pool, cancel tasks, unschedule timers, reap zombies, and release standby.
function Pool:closeAll()
    self._closed = true
    self:cancelAll()
    if self._poll_scheduled and self._scheduler and self._scheduler.unschedule then
        pcall(self._scheduler.unschedule, self._poll_tick_fn)
    end
    self._poll_scheduled = false
    local posix = self._posix or Posix.getCached()
    if posix then
        self:_reapZombiesFinal(posix)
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
    local pi, pp, pd = self._proxy_router:countPendingByLane()
    local qi = #self._queues[HttpWorker.LANE_INTERACTIVE] + pi
    local qp = #self._queues[HttpWorker.LANE_PREFETCH] + pp
    local qd = #self._queues[HttpWorker.LANE_DOWNLOAD] + pd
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
    local hostport = authority:match("^.*@([^@]+)$") or authority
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
-- Never touches NetworkMgr:runWhenOnline or transmits auth/forbidden headers.
-- Never calls UIManager:debounce; unschedules immediately on suspend/stop.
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
    local state = {
        started = false,
        stopped = false,
        suspended = false,
        scheduled = false,
        enabled = (opts.enabled ~= false),
    }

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

    local function resolveApiClient()
        if type(opts.api_client_fn) == "function" then
            local ok_a, api_val = pcall(opts.api_client_fn)
            if ok_a and type(api_val) == "table" then
                return api_val
            end
        end
        if type(opts.api_client) == "table" then
            return opts.api_client
        end
        return nil
    end

    local function resolveServerUrl()
        if type(opts.server_url_fn) == "function" then
            local ok_u, url_val = pcall(opts.server_url_fn)
            if ok_u and type(url_val) == "string" and url_val ~= "" then
                return url_val
            end
            return nil
        end
        if type(opts.server_url) == "string" and opts.server_url ~= "" then
            return opts.server_url
        end
        local api = resolveApiClient()
        if type(api) == "table" then
            if type(api.getServerUrl) == "function" then
                local ok_gu, u = pcall(api.getServerUrl, api)
                if ok_gu and type(u) == "string" and u ~= "" then
                    return u
                end
            elseif type(api.server_url) == "string" and api.server_url ~= "" then
                return api.server_url
            end
        end
        return nil
    end

    local function resolveEnabled()
        if not state.enabled then
            return false
        end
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
            if ok_p and type(pool_val) == "table" then
                return pool_val
            end
        end
        local api = resolveApiClient()
        if type(api) == "table" then
            if type(api.getPool) == "function" then
                local ok_gp, p = pcall(api.getPool, api)
                if ok_gp and type(p) == "table" then
                    return p
                end
            elseif type(api.pool) == "table" then
                return api.pool
            end
        end
        return nil
    end

    local function resolveInsecureTls()
        if type(opts.insecure_tls_fn) == "function" then
            local ok_i, val_i = pcall(opts.insecure_tls_fn)
            return ok_i and (val_i == true) or false
        end
        if opts.insecure_tls ~= nil then
            return opts.insecure_tls == true
        end
        local api = resolveApiClient()
        if type(api) == "table" then
            if type(api.isInsecureTls) == "function" then
                local ok_it, val_it = pcall(api.isInsecureTls, api)
                return ok_it and (val_it == true) or false
            elseif type(api.getInsecureTls) == "function" then
                local ok_gt, val_gt = pcall(api.getInsecureTls, api)
                return ok_gt and (val_gt == true) or false
            end
            return api.insecure_tls == true
        end
        return false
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
        local api = resolveApiClient()
        if type(api) == "table" then
            if type(api.getCustomCafile) == "function" then
                local ok_gc, ca = pcall(api.getCustomCafile, api)
                if ok_gc and type(ca) == "string" and ca ~= "" then
                    return ca
                end
            elseif type(api.custom_cafile) == "string" and api.custom_cafile ~= "" then
                return api.custom_cafile
            end
        end
        return nil
    end

    local timer_cb

    local function cancelTimer()
        if not state.scheduled then
            return
        end
        state.scheduled = false
        local ui_mgr = resolveUIManager()
        if type(ui_mgr) == "table" and type(ui_mgr.unschedule) == "function" then
            pcall(ui_mgr.unschedule, ui_mgr, timer_cb)
        end
    end

    local function scheduleNext()
        if not state.started or state.stopped or state.suspended or not resolveEnabled() then
            return
        end
        cancelTimer()
        local ui_mgr = resolveUIManager()
        if type(ui_mgr) == "table" and type(ui_mgr.scheduleIn) == "function" then
            state.scheduled = true
            pcall(ui_mgr.scheduleIn, ui_mgr, interval_sec, timer_cb)
        end
    end

    local function executeTick()
        if state.stopped then
            return false, "stopped"
        end
        if state.suspended then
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
        state.scheduled = false
        if not state.started or state.stopped or state.suspended then
            return
        end
        executeTick()
        if state.started and not state.stopped and not state.suspended and resolveEnabled() then
            scheduleNext()
        end
    end

    local controller = {}

    function controller:start()
        state.stopped = false
        state.suspended = false
        state.started = true
        scheduleNext()
        return true
    end

    function controller:stop()
        state.stopped = true
        state.started = false
        state.suspended = false
        cancelTimer()
        return true
    end

    function controller:setEnabled(flag)
        local next_enabled = (flag ~= false)
        state.enabled = next_enabled
        if not next_enabled then
            cancelTimer()
        elseif not state.suspended then
            state.stopped = false
            state.started = true
            if resolveEnabled() then
                scheduleNext()
            end
        end
        return resolveEnabled()
    end

    function controller:onSuspend()
        state.suspended = true
        cancelTimer()
        return true
    end

    function controller:onResume()
        state.suspended = false
        if state.started and not state.stopped and resolveEnabled() then
            scheduleNext()
        end
        return true
    end

    function controller:isRunning()
        return state.started and (not state.stopped) and (not state.suspended) and resolveEnabled()
    end

    function controller:tickNow()
        return executeTick()
    end

    return controller
end

--- Global cleanup hook for main.lua onExit / onCloseWidget.
-- Guarantees all pools kill child workers and release standby locks on exit.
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
