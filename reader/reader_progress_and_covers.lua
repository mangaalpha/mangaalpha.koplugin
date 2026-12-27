--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

MangaReader progress, covers, unlock & error-redaction mixin
(`ReaderProgressAndCovers.attach(target, io_helpers)`):
- Case-insensitive error redaction (`sanitizeErrorText`, `_sanitizeErrorMessage`,
  `_setSlotError`) stripping X-API-Key, Authorization, query tokens & LAN hosts.
- Non-polluting lockscreen screensaver cover sync (`_syncScreensaverCover`).
- 10s `scheduleIn`/`unschedule` progress debounce with atomic outbox-first
  persistence and CAS guard removal (`flushProgressNow`).
- 423 encrypted archive unlock (`_handleArchiveLocked`, `unlockArchive`) and
  admin-gated set-current-page-as-cover (`setCurrentPageAsCover`).
--]]--

-- INVARIANT(§1.1, §1.4, §1.5)

local Theme = require("ui.theme")
local Storage = require("storage")
local RenderSlots = require("reader.render_slots")
local OffloadClient = require("reader.offload_client")

local ok_i18n, I18nMod = pcall(require, "ui.i18n")
local function _(s)
    local mod = package.loaded["ui.i18n"] or (ok_i18n and I18nMod) or nil
    if type(mod) == "table" and type(mod.t) == "function" then
        return mod.t(s)
    end
    return s
end

local function isOffloadMeta(meta)
    if type(meta) ~= "table" then
        return false
    end
    if meta.offload_applied == true then
        return true
    end
    if meta.offload_fallback == true then
        return false
    end
    if type(meta.offload_preset) == "string" and meta.offload_preset ~= "" then
        return true
    end
    local ops = meta.applied_ops
    if type(ops) == "table"
        and (ops.cropped == true or ops.rotated == true or ops.filtered == true
            or ops.fitted == true or ops.dithered == true) then
        return true
    end
    return false
end

local ReaderProgressAndCovers = {}

local PC = {}

function PC.getIO(self)
    if type(self) == "table" and type(self._progress_cover_io) == "table" then
        return self._progress_cover_io
    end
    return nil
end

function PC.getStorage(self)
    if type(self) == "table" and self.storage ~= nil then
        return self.storage
    end
    local io_mod = PC.getIO(self)
    local deps = (io_mod and type(io_mod.getDeps) == "function") and io_mod.getDeps(self)
        or (type(self) == "table" and self._session_io_deps)
    if type(deps) == "table" and deps.Storage ~= nil then
        return deps.Storage
    end
    return Storage
end

function PC.getUIManager(self)
    local io_mod = PC.getIO(self)
    if io_mod and type(io_mod.getUIManager) == "function" then
        return io_mod.getUIManager(self.ui_manager)
    end
    if type(self.ui_manager) ~= "nil" then
        return self.ui_manager
    end
    return Theme.safeRequire("ui/uimanager")
end

function PC.detectMimeFromBytes(self, bytes, fallback_mime)
    local io_mod = PC.getIO(self)
    if io_mod and type(io_mod.detectMimeFromBytes) == "function" then
        return io_mod.detectMimeFromBytes(bytes, fallback_mime)
    end
    return OffloadClient.detectMimeFromBytes(bytes, fallback_mime)
end

-- Redact API keys, Authorization headers, query tokens, and private LAN hosts before UI paint.
function ReaderProgressAndCovers.sanitizeErrorText(raw_err, diag)
    local text = tostring(raw_err or "")
    if text == "" then
        return _("页面加载失败")
    end
    if type(diag) == "table" and type(diag.redact) == "function" then
        local ok, redacted = pcall(diag.redact, diag, text)
        if ok and type(redacted) == "string" then
            text = redacted
        end
    else
        local DiagLogger = Theme.safeRequire("diag_logger")
        if type(DiagLogger) == "table" and type(DiagLogger.default) == "function" then
            local ok_d, dl = pcall(DiagLogger.default)
            if ok_d and type(dl) == "table" and type(dl.redact) == "function" then
                local ok_r, redacted = pcall(dl.redact, dl, text)
                if ok_r and type(redacted) == "string" then
                    text = redacted
                end
            end
        end
    end

    -- Belt-and-suspenders case-insensitive redaction even when diag_logger is absent.
    text = text:gsub("([Xx]%-[Aa][Pp][Ii]%-[Kk][Ee][Yy]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    text = text:gsub(
        "([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*[Bb][Ee][Aa][Rr][Ee][Rr]%s+)([^%s,;\"']+)",
        "%1[REDACTED]"
    )
    text = text:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    text = text:gsub("([?&][Tt][Oo][Kk][Ee][Nn]=)([^&%s]+)", "%1[REDACTED]")
    text = text:gsub("([?&][Aa][Pp][Ii]_?[Kk][Ee][Yy]=)([^&%s]+)", "%1[REDACTED]")
    text = text:gsub("([?&][Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]=)([^&%s]+)", "%1[REDACTED]")
    text = text:gsub("fk115_[A-Za-z0-9_%-]+", "[REDACTED]")
    text = text:gsub("https?://[^/%s]+", "[REDACTED_HOST]")
    text = text:gsub("%d+%.%d+%.%d+%.%d+:?%d*", function(ip)
        local a, b = ip:match("^(%d+)%.(%d+)%.")
        a, b = tonumber(a), tonumber(b)
        if a == 10 or (a == 192 and b == 168) or (a == 172 and b and b >= 16 and b <= 31)
            or (a == 100 and b and b >= 64 and b <= 127) or (a == 169 and b == 254) then
            return "[REDACTED_HOST]"
        end
        return ip
    end)
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Ll][Oo][Cc][Aa][Ll]:?%d*", "[REDACTED_HOST]")
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Ll][Aa][Nn]:?%d*", "[REDACTED_HOST]")
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Ii][Nn][Tt][Ee][Rr][Nn][Aa][Ll]:?%d*", "[REDACTED_HOST]")
    text = text:gsub("[A-Za-z0-9%-%.]+%.[Tt][Ss]%.[Nn][Ee][Tt]:?%d*", "[REDACTED_HOST]")

    text = text:gsub("[%r%n]+", " "):match("^%s*(.-)%s*$") or ""
    if #text > 160 then
        text = text:sub(1, 157) .. "..."
    end
    if text == "" then
        return _("页面加载失败")
    end
    return text
end

local Methods = {}

-- ----------------------------------------------------------------------------
-- Error Sanitization & Screensaver Cover Sync
-- ----------------------------------------------------------------------------

function Methods:_sanitizeErrorMessage(raw_err)
    return ReaderProgressAndCovers.sanitizeErrorText(raw_err, self.diag)
end

function Methods:_setSlotError(raw_err)
    self.last_error = raw_err or "load_failed"
    self._slot_load_state = "error"
    self._slot_error_msg = self:_sanitizeErrorMessage(self.last_error)
    self._error_panel_focus_idx = 1
    self:_setDirty("ui")
end

-- Sync active manga cover for suspend lockscreen without polluting host lastfile.
-- R2: Under user invert_colors or server-offloaded frames, ignore raw page bytes and fall back to positive thumbnail.
function Methods:_syncScreensaverCover(opts)
    local eff = self:getEffectiveSettings()
    if eff.lockscreen_manga_cover == false then
        return false
    end
    local cur_book_id = self:getBookId()
    local cur_series_id = self:getSeriesId()
    local raw_bytes = type(opts) == "table" and opts.bytes or nil
    local opt_meta = type(opts) == "table" and opts.meta or nil
    local offload_applied = (type(opts) == "table" and opts.offload_applied == true)
        or isOffloadMeta(opt_meta)
    if eff.invert_colors == true or offload_applied then
        raw_bytes = nil
    end
    if cur_book_id == "" and not (type(raw_bytes) == "string" and #raw_bytes > 0) then
        return false
    end
    local storage = PC.getStorage(self)
    local pool = self.pool or (type(self.api_client) == "table" and self.api_client.pool) or nil

    if type(raw_bytes) == "string" and #raw_bytes > 0 then
        if cur_book_id ~= "" and self._screensaver_synced_book_id == cur_book_id then
            return false
        end
        if self.plugin and type(self.plugin.updateActiveScreensaverCover) == "function" then
            local ok_c, saved_path = pcall(self.plugin.updateActiveScreensaverCover, self.plugin, {
                book_id = cur_book_id,
                series_id = cur_series_id,
                api_client = self.api_client,
                pool = pool,
                bytes = raw_bytes,
            })
            if ok_c and saved_path ~= false then
                self._screensaver_synced_book_id = cur_book_id
            end
            return ok_c
        elseif storage and type(storage.saveScreensaverCover) == "function" then
            local ok_s, saved_path = pcall(storage.saveScreensaverCover, raw_bytes, self.storage_opts)
            if ok_s and saved_path ~= false then
                self._screensaver_synced_book_id = cur_book_id
            end
            return ok_s
        end
        return false
    end

    if self.plugin and type(self.plugin.updateActiveScreensaverCover) == "function" then
        local ok_c, saved_path = pcall(self.plugin.updateActiveScreensaverCover, self.plugin, {
            book_id = cur_book_id,
            series_id = cur_series_id,
            api_client = self.api_client,
            pool = pool,
            on_done = function(done_path)
                if type(done_path) == "string" and done_path ~= ""
                    and not self._closed and self:getBookId() == cur_book_id then
                    self._screensaver_synced_book_id = cur_book_id
                end
            end,
        })
        if ok_c and type(saved_path) == "string" and saved_path ~= "" then
            self._screensaver_synced_book_id = cur_book_id
        end
        return ok_c
    end
    return false
end

-- ----------------------------------------------------------------------------
-- Atomic Outbox-First Progress Sync (10s scheduleIn/unschedule, NO debounce!)
-- ----------------------------------------------------------------------------

function Methods:_markProgressDirty(page_num, completed)
    local p = tonumber(page_num)
    if not p or math.floor(p) ~= p or p < 1 then
        return
    end
    self._pending_progress_page = p
    if completed == true then
        self._pending_progress_completed = true
    else
        local total = self:getTotalPages()
        self._pending_progress_completed = (total > 0 and p >= total)
    end
    self._progress_dirty = true
    self:_scheduleProgressSave()
end

-- Use scheduleIn/unschedule — NEVER call UIManager:debounce.
function Methods:_scheduleProgressSave()
    local ui = PC.getUIManager(self)
    if type(ui) ~= "table" or type(ui.scheduleIn) ~= "function" then
        return
    end
    if self._progress_timer_scheduled and type(ui.unschedule) == "function" then
        ui:unschedule(self._progress_timer_fn)
    end
    self._progress_timer_scheduled = true
    ui:scheduleIn(self.progress_debounce_sec, self._progress_timer_fn)
end

function Methods:_cancelProgressTimer()
    if not self._progress_timer_scheduled then
        return
    end
    self._progress_timer_scheduled = false
    local ui = PC.getUIManager(self)
    if type(ui) == "table" and type(ui.unschedule) == "function" then
        ui:unschedule(self._progress_timer_fn)
    end
end

function Methods:flushProgressNow(opts)
    self:_cancelProgressTimer()
    local book_id = self:getBookId()
    if book_id == "" then
        return false
    end

    local page = self._pending_progress_page
    if page == nil then
        local slot = self:getCurrentSlot()
        page = slot and slot.progress_page or nil
    end
    page = tonumber(page)
    if not page or math.floor(page) ~= page or page < 1 then
        -- Strictly forbid sending page = 0 or invalid page.
        return false
    end

    local total = self:getTotalPages()
    local completed
    if type(opts) == "table" and opts.completed ~= nil then
        completed = opts.completed == true
    else
        completed = (self._pending_progress_completed == true) or (total > 0 and page >= total)
    end

    self._progress_dirty = false
    self._last_reported_page = page
    self._last_reported_book_id = book_id

    -- Step 1: True atomic write into persistent progress outbox FIRST.
    -- Explicit in-reader navigation (including backward jumps / re-reads) represents
    -- authoritative latest user intent and must force-overwrite stale higher outbox entries.
    local saved_entry = nil
    if self.storage and type(self.storage.enqueueProgress) == "function" then
        local call_ok, enq_ok, enq_err, saved = pcall(self.storage.enqueueProgress, {
            book_id = book_id,
            page = page,
            completed = completed,
            force = true,
        }, self.storage_opts)
        if call_ok and enq_ok and enq_err == nil and type(saved) == "table" then
            saved_entry = saved
        end
    end

    -- Step 2: Patch server with strictly `{ page, completed }` (zero unknown fields).
    -- Pass expected_client_ts + expected_page + expected_completed (+ optional expected_write_seq)
    -- CAS guards to removeProgressOutbox so slow in-flight requests can never evict newer progress.
    local payload = {
        page = page,
        completed = completed,
    }
    if self.api_client and type(self.api_client.patchReadProgress) == "function" then
        local rm_opts = {}
        if type(self.storage_opts) == "table" then
            for k, v in pairs(self.storage_opts) do
                rm_opts[k] = v
            end
        end
        rm_opts.expected_client_ts = saved_entry and saved_entry.client_ts or nil
        rm_opts.expected_page = page
        rm_opts.expected_completed = completed
        rm_opts.expected_write_seq = saved_entry and saved_entry.write_seq or nil

        self.api_client:patchReadProgress(book_id, payload, function(ok)
            if ok and self.storage and type(self.storage.removeProgressOutbox) == "function" then
                pcall(self.storage.removeProgressOutbox, book_id, rm_opts)
            end
            if type(self.on_progress_saved) == "function" then
                pcall(self.on_progress_saved, book_id, payload, ok)
            end
        end)
    elseif type(self.on_progress_saved) == "function" then
        pcall(self.on_progress_saved, book_id, payload, true)
    end
    return true
end

-- ----------------------------------------------------------------------------
-- 423 Encrypted Archive Unlock & Admin Set-Cover
-- ----------------------------------------------------------------------------

function Methods:_handleArchiveLocked(meta, err)
    self._archive_locked = true
    self.last_error = err or (type(meta) == "table" and meta.error) or "archive_locked"
    if self.chrome and type(self.chrome.showUnlockArchiveDialog) == "function" then
        local this = self
        self.chrome:showUnlockArchiveDialog({
            book = self.book,
            on_submit = function(password, done_cb)
                this:unlockArchive(password, done_cb)
            end,
        })
    end
end

function Methods:unlockArchive(password, cb)
    local book_id = self:getBookId()
    if not self.api_client or type(self.api_client.unlockBookArchive) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false
    end
    local box = { password = tostring(password or "") }
    self.api_client:unlockBookArchive(book_id, box.password, function(ok, data, meta)
        if self._closed or book_id ~= self:getBookId() then
            return
        end
        if ok then
            self._archive_locked = false
            self.last_error = nil
            self:loadManifest({ start_page = RenderSlots.extractBookResumePage(self.book) })
            if type(cb) == "function" then
                cb(true, data, meta)
            end
        else
            self.last_error = type(data) == "string" and data or "unlock_failed"
            if type(cb) == "function" then
                cb(false, data, meta)
            end
        end
    end)
    box.password = nil
    return true
end

function Methods:setCurrentPageAsCover(cb)
    if self.is_admin ~= true then
        if type(cb) == "function" then
            cb(false, "forbidden_not_admin")
        end
        return false, "forbidden_not_admin"
    end
    if not self.api_client or type(self.api_client.uploadBookCover) ~= "function" then
        if type(cb) == "function" then
            cb(false, "api_client_unavailable")
        end
        return false, "api_client_unavailable"
    end
    local slot = self:getCurrentSlot()
    if not slot then
        if type(cb) == "function" then
            cb(false, "no_active_slot")
        end
        return false, "no_active_slot"
    end

    local book_id = self:getBookId()
    local page_num = slot.progress_page
    local item = slot.items[1] or { page = page_num }

    local function uploadBytes(bytes)
        local mime, ext = PC.detectMimeFromBytes(self, bytes, item.media_type)
        local filename = "page_" .. tostring(page_num) .. ext
        self.api_client:uploadBookCover(book_id, bytes, filename, mime, function(ok, data, meta)
            if type(cb) == "function" then
                cb(ok, data, meta)
            end
        end)
    end

    -- R1: Never upload server-offloaded/grayscale/dithered cache as book cover; fetch clean original bytes instead.
    local cached = self:_getRawCache(book_id, page_num)
    if cached and type(cached.bytes) == "string" and #cached.bytes > 0
        and not isOffloadMeta(cached.meta) then
        uploadBytes(cached.bytes)
        return true
    end
    if self.page_source and type(self.page_source.fetchSlotBytes) == "function" then
        self.page_source:fetchSlotBytes(book_id, { page = page_num, lane = "interactive" },
            { lane = "interactive", bypass_low_bw = true, disable_offload = true }, function(ok, bytes, _meta, err)
                if not ok or type(bytes) ~= "string" then
                    if type(cb) == "function" then
                        cb(false, err or "fetch_cover_bytes_failed")
                    end
                    return
                end
                uploadBytes(bytes)
            end)
        return true
    end
    if type(cb) == "function" then
        cb(false, "cover_bytes_unavailable")
    end
    return false, "cover_bytes_unavailable"
end

-- ============================================================================
-- Mixin Attachment Entry Point
-- ============================================================================

--- Attach progress debounce/outbox, screensaver cover, 423 unlock, admin cover,
-- and error-redaction methods onto `target`.
function ReaderProgressAndCovers.attach(target, io_helpers)
    assert(type(target) == "table", "ReaderProgressAndCovers.attach requires target class table")
    if type(io_helpers) == "table" then
        target._progress_cover_io = io_helpers
    end
    for name, fn in pairs(Methods) do
        target[name] = fn
    end
    return target
end

return ReaderProgressAndCovers
