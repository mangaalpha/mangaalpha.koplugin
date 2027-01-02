--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Private isolated offline cache storage base (`offline/offline_store.lua`):
- Strictly confined to `<DataStorage:getDataDir()>/mangaalpha_offline/<scope_key>/<book_id>/`
  (NEVER scans or writes KOReader public/local book directories, UD-05).
- Per-(server_origin, user_id) SHA-256 scope isolation prevents cross-account leakage.
- Atomic `.part` -> fsync -> rename -> dir-fsync persistence for `manifest.json`,
  `cover.jpg`, comic `pages/NNNN.img`, and reflowable `book.epub`.
- Enforces `>= 32 MiB` free disk margin (`AT-17`) and sweeps stale orphan `.part` files (`AT-16`).
--]]--

-- INVARIANT(§1.4)

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Storage = require("storage")
local ReleaseCrypto = require("net.release_crypto")

local OfflineStore = {}

-- Locked by docs/DECISIONS.md (AT-17): minimum free disk safety margin (32 MiB) for offline downloads.
OfflineStore.OFFLINE_MIN_FREE_MARGIN_BYTES = 33554432
OfflineStore.SCHEMA_VERSION = 1

-- ============================================================================
-- Internal Helpers (Path Hygiene, Atomic FS, JSON Codec, Disk Probe)
-- ============================================================================

local function trim(s)
    return type(s) == "string" and (s:gsub("^%s+", ""):gsub("%s+$", "")) or ""
end

local function trimTrailingSlashes(path)
    if type(path) ~= "string" then return "" end
    if path == "/" then return "/" end
    local clean = path:gsub("/+$", "")
    return (clean == "" and path:sub(1, 1) == "/") and "/" or clean
end

local function parentDir(path)
    if type(path) ~= "string" or path == "" then return "." end
    local clean = trimTrailingSlashes(path)
    if clean == "/" then return "/" end
    local parent = clean:match("^(.*)/[^/]+$")
    if not parent then return "." end
    return parent == "" and "/" or parent
end

local function getFfiUtil(opts)
    if type(opts) == "table" and opts.ffi_util ~= nil then return opts.ffi_util or nil end
    local ok, ffi_util = pcall(require, "ffi/util")
    return (ok and type(ffi_util) == "table") and ffi_util or nil
end

local function mkdirRecursive(dir)
    if not lfs then return false, "lfs_unavailable" end
    local clean = trimTrailingSlashes(dir)
    if clean == "" or clean == "." or clean == "/" then return true, nil end
    local attr = lfs.attributes(clean)
    if attr then
        return attr.mode == "directory", attr.mode ~= "directory" and ("path_exists_not_directory: " .. clean) or nil
    end
    local parent = parentDir(clean)
    if parent ~= clean and parent ~= "." and parent ~= "" then
        local ok_p, err_p = mkdirRecursive(parent)
        if not ok_p then return false, err_p end
    end
    local ok_mk, err_mk = lfs.mkdir(clean)
    if not ok_mk then
        local post = lfs.attributes(clean)
        if post and post.mode == "directory" then return true, nil end
        return false, err_mk or ("mkdir_failed: " .. clean)
    end
    return true, nil
end

function OfflineStore.fileSize(path)
    if type(path) ~= "string" or path == "" then return 0 end
    if lfs then
        local attr = lfs.attributes(path)
        return (attr and attr.mode == "file") and (tonumber(attr.size) or 0) or 0
    end
    local fh = io.open(path, "rb")
    if not fh then return 0 end
    local sz = fh:seek("end") or 0
    fh:close()
    return tonumber(sz) or 0
end

local fileSize = OfflineStore.fileSize

local function measureDirBytes(dir)
    if not lfs or type(dir) ~= "string" or dir == "" then return 0 end
    local attr = (lfs.symlinkattributes or lfs.attributes)(dir)
    if not attr then return 0 end
    if attr.mode == "file" then return tonumber(attr.size) or 0 end
    if attr.mode ~= "directory" then return 0 end
    local total = 0
    local ok_iter, iter, dir_obj = pcall(lfs.dir, dir)
    if not ok_iter or type(iter) ~= "function" then return 0 end
    for entry in iter, dir_obj do
        if entry ~= "." and entry ~= ".." then
            total = total + measureDirBytes(dir .. "/" .. entry)
        end
    end
    return total
end

local function removeRecursive(target)
    local stat_fn = lfs and (lfs.symlinkattributes or lfs.attributes) or nil
    if not stat_fn then return false, 0, "lfs_unavailable" end
    local attr = stat_fn(target)
    if not attr then return true, 0, nil end
    if attr.mode ~= "directory" then
        local sz = tonumber(attr.size) or 0
        local ok_rm, err_rm = os.remove(target)
        return ok_rm == true, ok_rm and sz or 0, ok_rm and nil or (err_rm or "remove_failed")
    end
    local freed = 0
    local ok_iter, iter, dir_obj = pcall(lfs.dir, target)
    if ok_iter and type(iter) == "function" then
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." then
                local ok_c, cf, err_c = removeRecursive(target .. "/" .. entry)
                freed = freed + cf
                if not ok_c then return false, freed, err_c end
            end
        end
    end
    local ok_rd, err_rd = lfs.rmdir(target)
    return ok_rd == true, freed, ok_rd and nil or (err_rd or "rmdir_failed")
end

local function stripNullSentinels(val, null_sentinel, depth)
    if null_sentinel == nil or depth > 32 then return val end
    if val == null_sentinel then return nil end
    if type(val) ~= "table" then return val end
    for k, v in pairs(val) do
        if v == null_sentinel then
            val[k] = nil
        elseif type(v) == "table" then
            stripNullSentinels(v, null_sentinel, depth + 1)
        end
    end
    return val
end

local function resolveJsonCodec()
    local ok_ac, ac = pcall(require, "api_client")
    if ok_ac and type(ac) == "table" and type(ac._builtinJson) == "table" then return ac._builtinJson end
    for _, name in ipairs({ "rapidjson", "json" }) do
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" and type(mod.encode) == "function" and type(mod.decode) == "function" then
            return mod
        end
    end
    return nil
end

local function jsonEncode(val)
    local codec = resolveJsonCodec()
    if not codec then return nil, "json_codec_unavailable" end
    local ok, encoded = pcall(codec.encode, val)
    if not ok or type(encoded) ~= "string" then return nil, tostring(encoded or "json_encode_failed") end
    return encoded, nil
end

local function jsonDecode(raw)
    if type(raw) ~= "string" or raw == "" then return nil, "empty_json" end
    local codec = resolveJsonCodec()
    if not codec then return nil, "json_codec_unavailable" end
    local ok, decoded, err = pcall(codec.decode, raw)
    if not ok then return nil, tostring(decoded) end
    if decoded == nil and err ~= nil then return nil, tostring(err) end
    return stripNullSentinels(decoded, codec.null, 0), nil
end

local function findExistingAncestor(dir)
    if not lfs or type(dir) ~= "string" or dir == "" then return dir end
    local cur = dir
    for _step = 1, 16 do
        local attr = lfs.attributes(cur)
        if attr and attr.mode == "directory" then return cur end
        local p = parentDir(cur)
        if p == cur or p == "" or p == "." then break end
        cur = p
    end
    return dir
end

local function probeFreeBytes(dir, opts)
    if type(opts) == "table" and type(opts.free_bytes_fn) == "function" then
        local ok, bytes = pcall(opts.free_bytes_fn, dir)
        return (ok and type(bytes) == "number") and bytes or nil
    end
    local probe_dir = findExistingAncestor(dir)
    local ffi_util = getFfiUtil(opts)
    if type(ffi_util) == "table" and type(ffi_util.statvfs) == "function" then
        local ok_sv, sv = pcall(ffi_util.statvfs, probe_dir)
        if ok_sv then
            if type(sv) == "number" then return sv end
            if type(sv) == "table" then
                local bavail = tonumber(sv.bavail or sv.f_bavail)
                local frsize = tonumber(sv.frsize or sv.f_frsize or sv.bsize or sv.f_bsize)
                if bavail and frsize then return bavail * frsize end
            end
        end
    end
    if type(probe_dir) == "string" and probe_dir:match("^[A-Za-z0-9_./-]+$") then
        local ok_p, pipe = pcall(io.popen, "df -kP '" .. probe_dir .. "' 2>/dev/null", "r")
        if ok_p and pipe then
            pipe:read("*l")
            local line = pipe:read("*l")
            pipe:close()
            local kb = type(line) == "string" and tonumber(line:match("^%S+%s+%d+%s+%d+%s+(%d+)")) or nil
            if kb then return kb * 1024 end
        end
    end
    return nil
end

-- ============================================================================
-- Scope Isolation, Book ID Sanitization & Magic Validation
-- ============================================================================

function OfflineStore.normalizeOrigin(server_origin)
    local raw = trim(tostring(server_origin or ""))
    if raw == "" then return "" end
    local scheme, authority = raw:match("^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)")
    if scheme and authority and authority ~= "" then
        local hostport = trimTrailingSlashes(authority:match("^.*@([^@]+)$") or authority)
        return string.lower(scheme) .. "://" .. string.lower(hostport)
    end
    return string.lower(trimTrailingSlashes(raw))
end

function OfflineStore.computeScopeKey(server_origin, user_id)
    local norm_origin = OfflineStore.normalizeOrigin(server_origin)
    local uid = (user_id ~= nil and trim(tostring(user_id)) ~= "") and trim(tostring(user_id)) or "default"
    return ReleaseCrypto.sha256Hex(norm_origin .. "|" .. uid)
end

function OfflineStore.sanitizeScopeKey(scope_key)
    if type(scope_key) ~= "string" or scope_key == "" or #scope_key > 128
        or scope_key:find("..", 1, true) or not scope_key:match("^[A-Za-z0-9_%-]+$") then
        return nil, "invalid_scope_key"
    end
    return scope_key, nil
end

function OfflineStore.sanitizeBookId(book_id)
    if type(book_id) ~= "string" and type(book_id) ~= "number" then return nil, "invalid_book_id" end
    local s = tostring(book_id)
    if s == "" or #s > 128 or s == "." or s == ".." or s:sub(1, 1) == "."
        or s:find("..", 1, true) or s:find("/", 1, true) or s:find("\\", 1, true)
        or s:find("\0", 1, true) or s:find("%c") or not s:match("^[A-Za-z0-9][A-Za-z0-9._%-]*$") then
        return nil, "invalid_book_id"
    end
    return s, nil
end

function OfflineStore.validateImageMagic(bytes)
    if type(bytes) ~= "string" or #bytes < 4 then return false end
    return (#bytes >= 3 and bytes:sub(1, 3) == "\255\216\255")
        or (#bytes >= 8 and bytes:sub(1, 8) == "\137PNG\r\n\26\n")
        or (#bytes >= 12 and bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP")
        or (#bytes >= 6 and (bytes:sub(1, 6) == "GIF87a" or bytes:sub(1, 6) == "GIF89a"))
        or (bytes:sub(1, 2) == "BM")
end

function OfflineStore.validateEpubMagic(bytes)
    return type(bytes) == "string" and #bytes >= 4 and bytes:sub(1, 2) == "PK"
end

function OfflineStore.validateFileMagic(path, expected_kind)
    if fileSize(path) <= 0 then return false, "empty_file" end
    if not expected_kind then return true, nil end
    local fh = io.open(path, "rb")
    if not fh then return false, "open_failed" end
    local head = fh:read(16) or ""
    fh:close()
    if expected_kind == "image" then
        return OfflineStore.validateImageMagic(head), (not OfflineStore.validateImageMagic(head)) and "invalid_image_magic" or nil
    elseif expected_kind == "epub" then
        return OfflineStore.validateEpubMagic(head), (not OfflineStore.validateEpubMagic(head)) and "invalid_epub_magic" or nil
    end
    return true, nil
end

-- ============================================================================
-- Private Isolated Path Builders & Atomic .part Persistence
-- ============================================================================

function OfflineStore.getOfflineRoot(opts)
    return Storage.getOfflineRoot(opts)
end

OfflineStore.getRootDir = OfflineStore.getOfflineRoot

function OfflineStore.ensureParentDir(target_path)
    if type(target_path) ~= "string" or target_path == "" then
        return false, "invalid_path"
    end
    return mkdirRecursive(parentDir(target_path))
end

function OfflineStore.getScopeDir(scope_key, opts)
    local safe_scope, err = OfflineStore.sanitizeScopeKey(scope_key)
    if not safe_scope then return nil, err end
    return OfflineStore.getOfflineRoot(opts) .. "/" .. safe_scope, nil
end

function OfflineStore.getBookDir(scope_key, book_id, opts)
    local scope_dir, s_err = OfflineStore.getScopeDir(scope_key, opts)
    if not scope_dir then return nil, s_err end
    local safe_id, b_err = OfflineStore.sanitizeBookId(book_id)
    if not safe_id then return nil, b_err end
    return scope_dir .. "/" .. safe_id, nil
end

function OfflineStore.getPageFilename(page_number)
    local n = tonumber(page_number)
    if not n or math.floor(n) ~= n or n < 1 then return nil, "invalid_page_number" end
    return string.format("pages/%04d.img", n), nil
end

function OfflineStore.getManifestPath(scope_key, book_id, opts)
    local bdir, err = OfflineStore.getBookDir(scope_key, book_id, opts)
    if not bdir then return nil, err end
    return bdir .. "/manifest.json", nil
end

function OfflineStore.atomicWritePart(target_path, content, opts)
    if type(target_path) ~= "string" or target_path == "" then return false, "invalid_path" end
    if type(content) ~= "string" then return false, "invalid_content" end
    local parent = parentDir(target_path)
    local ok_dir, err_dir = mkdirRecursive(parent)
    if not ok_dir then return false, err_dir end

    local part_path = target_path .. ".part"
    local fh, open_err = io.open(part_path, "wb")
    if not fh then return false, open_err or "open_part_failed" end
    local ok_w, err_w = fh:write(content)
    local ok_fl, err_fl = ok_w and fh:flush() or false, nil
    if not ok_w or not ok_fl then
        pcall(fh.close, fh)
        os.remove(part_path)
        return false, err_w or err_fl or "write_part_failed"
    end
    local ffi_util = getFfiUtil(opts)
    if ffi_util and type(ffi_util.fsyncOpenedFile) == "function" then
        pcall(ffi_util.fsyncOpenedFile, fh, true)
    end
    local ok_cl, err_cl = fh:close()
    if not ok_cl then
        os.remove(part_path)
        return false, err_cl or "close_part_failed"
    end
    local ok_rn, err_rn = os.rename(part_path, target_path)
    if not ok_rn then
        os.remove(part_path)
        return false, err_rn or "rename_part_failed"
    end
    if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
        pcall(ffi_util.fsyncDirectory, parent)
    end
    return true, nil
end

function OfflineStore.commitPartFile(part_path, final_path, opts)
    if type(part_path) ~= "string" or part_path == "" or type(final_path) ~= "string" or final_path == "" then
        return false, "invalid_path"
    end
    local ok_magic, magic_err = OfflineStore.validateFileMagic(part_path, type(opts) == "table" and opts.expected_kind or nil)
    if not ok_magic then
        pcall(os.remove, part_path)
        return false, magic_err
    end
    local parent = parentDir(final_path)
    local ok_dir, err_dir = mkdirRecursive(parent)
    if not ok_dir then
        pcall(os.remove, part_path)
        return false, err_dir
    end
    local ok_rn, err_rn = os.rename(part_path, final_path)
    if not ok_rn then
        pcall(os.remove, part_path)
        return false, err_rn or "rename_failed"
    end
    local ffi_util = getFfiUtil(opts)
    if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
        pcall(ffi_util.fsyncDirectory, parent)
    end
    return true, nil
end

-- ============================================================================
-- Disk Space Margin Guard (AT-17) & Stale Orphan .part Sweep (AT-16)
-- ============================================================================

function OfflineStore.checkFreeDiskSpace(opts)
    local required = (type(opts) == "table" and tonumber(opts.min_free_bytes))
        or OfflineStore.OFFLINE_MIN_FREE_MARGIN_BYTES
    local ok_root, root_dir = pcall(OfflineStore.getOfflineRoot, opts)
    local free_bytes = probeFreeBytes((ok_root and type(root_dir) == "string") and root_dir or ".", opts)
    local info = { free_bytes = free_bytes, required_bytes = required }
    if free_bytes ~= nil and free_bytes < required then
        return false, "insufficient_disk_space", info
    end
    return true, nil, info
end

function OfflineStore.sweepOrphanParts(opts)
    local removed_count, freed_bytes = 0, 0
    if not lfs then return removed_count, freed_bytes end
    local ok_root, root_dir = pcall(OfflineStore.getOfflineRoot, opts)
    if not ok_root or type(root_dir) ~= "string" or root_dir == "" then return removed_count, freed_bytes end
    local root_attr = lfs.attributes(root_dir)
    if not root_attr or root_attr.mode ~= "directory" then return removed_count, freed_bytes end

    local max_age = math.max(0, (type(opts) == "table" and tonumber(opts.max_age_sec or opts.part_max_age_sec))
        or Storage.ORPHAN_PART_MAX_AGE_SEC)
    local keep_paths = (type(opts) == "table" and type(opts.keep_paths) == "table") and opts.keep_paths or nil
    local now_fn = (type(opts) == "table" and type(opts.now_fn) == "function") and opts.now_fn or os.time
    local ok_now, now_val = pcall(now_fn)
    local now = (ok_now and tonumber(now_val)) or os.time()
    local stat_fn = lfs.symlinkattributes or lfs.attributes

    local function walk(dir, depth)
        if depth > 8 then return end
        local ok_iter, iter, dir_obj = pcall(lfs.dir, dir)
        if not ok_iter or type(iter) ~= "function" then return end
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." then
                local full = dir .. "/" .. entry
                local attr = stat_fn(full)
                if attr and attr.mode == "directory" then
                    walk(full, depth + 1)
                elseif attr and attr.mode == "file" and not (keep_paths and keep_paths[full]) then
                    local is_orphan = entry:match("%.part$") or entry:match("%.tmp$")
                        or entry:match("%.resume$") or entry:match("%.merged$")
                    if is_orphan and (max_age == 0 or (now - (tonumber(attr.modification) or 0)) > max_age) then
                        local ok_rm, res_rm = pcall(os.remove, full)
                        if ok_rm and res_rm then
                            removed_count = removed_count + 1
                            freed_bytes = freed_bytes + (tonumber(attr.size) or 0)
                        end
                    end
                end
            end
        end
    end

    walk(root_dir, 0)
    return removed_count, freed_bytes
end

-- ============================================================================
-- Manifest Persistence, Query & Management APIs
-- ============================================================================

function OfflineStore.writeManifest(scope_key, book_id, manifest, opts)
    if type(manifest) ~= "table" then return false, "invalid_manifest" end
    local path, p_err = OfflineStore.getManifestPath(scope_key, book_id, opts)
    if not path then return false, p_err end
    local payload = {}
    for k, v in pairs(manifest) do payload[k] = v end
    payload.schema_version = payload.schema_version or OfflineStore.SCHEMA_VERSION
    payload.scope_key = scope_key
    payload.book_id = tostring(book_id)
    local encoded, enc_err = jsonEncode(payload)
    if not encoded then return false, enc_err end
    return OfflineStore.atomicWritePart(path, encoded .. "\n", opts)
end

function OfflineStore.getOfflineBook(scope_key, book_id, opts)
    local path, p_err = OfflineStore.getManifestPath(scope_key, book_id, opts)
    if not path then return nil, p_err end
    local fh = io.open(path, "rb")
    if not fh then return nil, "not_found" end
    local raw = fh:read("*a")
    fh:close()
    local decoded, dec_err = jsonDecode(raw)
    if type(decoded) ~= "table" then return nil, dec_err or "corrupt_manifest" end
    return decoded, nil
end

function OfflineStore.getOfflinePagePath(scope_key, book_id, page_number, opts)
    local bdir = OfflineStore.getBookDir(scope_key, book_id, opts)
    local rel = bdir and OfflineStore.getPageFilename(page_number) or nil
    if not rel then return nil end
    local full = bdir .. "/" .. rel
    return fileSize(full) > 0 and full or nil
end

function OfflineStore.getOfflineEpubPath(scope_key, book_id, opts)
    local bdir = OfflineStore.getBookDir(scope_key, book_id, opts)
    if not bdir then return nil end
    local manifest = OfflineStore.getOfflineBook(scope_key, book_id, opts)
    if type(manifest) ~= "table" or manifest.is_epub ~= true or manifest.complete ~= true then return nil end
    local name = (type(manifest.epub_file) == "string" and manifest.epub_file ~= "") and manifest.epub_file or "book.epub"
    if name:find("..", 1, true) or name:find("/", 1, true) or name:find("\\", 1, true) then return nil end
    local full = bdir .. "/" .. name
    return fileSize(full) > 0 and full or nil
end

function OfflineStore.getOfflineCoverPath(scope_key, book_id, opts)
    local bdir = OfflineStore.getBookDir(scope_key, book_id, opts)
    if not bdir then return nil end
    local full = bdir .. "/cover.jpg"
    return fileSize(full) > 0 and full or nil
end

function OfflineStore.isBookComplete(scope_key, book_id, opts)
    local m = OfflineStore.getOfflineBook(scope_key, book_id, opts)
    if type(m) ~= "table" or m.complete ~= true then return false end
    if m.is_epub == true then
        return OfflineStore.getOfflineEpubPath(scope_key, book_id, opts) ~= nil
    end
    local total, cached = tonumber(m.total_pages) or 0, tonumber(m.cached_pages) or 0
    if total < 1 or cached < total then return false end
    if OfflineStore.getOfflinePagePath(scope_key, book_id, 1, opts) == nil then return false end
    return total == 1 or OfflineStore.getOfflinePagePath(scope_key, book_id, total, opts) ~= nil
end

function OfflineStore.listOfflineBooks(scope_key, opts)
    local scope_dir = OfflineStore.getScopeDir(scope_key, opts)
    if not scope_dir or not lfs then return {} end
    local attr = lfs.attributes(scope_dir)
    if not attr or attr.mode ~= "directory" then return {} end
    local books = {}
    local ok_iter, iter, dir_obj = pcall(lfs.dir, scope_dir)
    if not ok_iter or type(iter) ~= "function" then return {} end
    for entry in iter, dir_obj do
        if entry ~= "." and entry ~= ".." and OfflineStore.sanitizeBookId(entry) ~= nil then
            local child_dir = scope_dir .. "/" .. entry
            local child_attr = lfs.attributes(child_dir)
            if child_attr and child_attr.mode == "directory" then
                local m = OfflineStore.getOfflineBook(scope_key, entry, opts)
                if type(m) == "table" then
                    if (tonumber(m.bytes_size) or 0) <= 0 then m.bytes_size = measureDirBytes(child_dir) end
                    books[#books + 1] = m
                end
            end
        end
    end
    table.sort(books, function(a, b)
        local ta, tb = tonumber(a.downloaded_at) or 0, tonumber(b.downloaded_at) or 0
        if ta ~= tb then return ta > tb end
        local na, nb = tonumber(a.book_number) or 0, tonumber(b.book_number) or 0
        if na ~= nb then return na < nb end
        return tostring(a.book_id or "") < tostring(b.book_id or "")
    end)
    return books
end

function OfflineStore.deleteOfflineBook(scope_key, book_id, opts)
    local bdir, err = OfflineStore.getBookDir(scope_key, book_id, opts)
    if not bdir then return false, 0, err end
    return removeRecursive(bdir)
end

function OfflineStore.clearReadOfflineBooks(scope_key, opts)
    local books = OfflineStore.listOfflineBooks(scope_key, opts)
    local deleted_count, freed_bytes, deleted_ids = 0, 0, {}
    for i = 1, #books do
        local m = books[i]
        if type(m.progress) == "table" and m.progress.completed == true then
            local ok, freed = OfflineStore.deleteOfflineBook(scope_key, m.book_id, opts)
            if ok then
                deleted_count = deleted_count + 1
                freed_bytes = freed_bytes + (tonumber(freed) or 0)
                deleted_ids[#deleted_ids + 1] = m.book_id
            end
        end
    end
    return { deleted_count = deleted_count, freed_bytes = freed_bytes, deleted_ids = deleted_ids }
end

function OfflineStore.updateLocalProgress(scope_key, book_id, page, completed, opts)
    local m, err = OfflineStore.getOfflineBook(scope_key, book_id, opts)
    if not m then return false, err or "not_found" end
    local now_fn = (type(opts) == "table" and type(opts.now_fn) == "function") and opts.now_fn or os.time
    local p = tonumber(page)
    p = (p and p >= 1) and math.floor(p) or (type(m.progress) == "table" and tonumber(m.progress.page) or nil)
    m.progress = { page = p, completed = (completed == true), updated_at = now_fn() }
    local ok_w, err_w = OfflineStore.writeManifest(scope_key, book_id, m, opts)
    if not ok_w then return false, err_w end
    return true, m
end

function OfflineStore.getStorageStats(scope_key, opts)
    local books = OfflineStore.listOfflineBooks(scope_key, opts)
    local stats = {
        book_count = #books, complete_count = 0, partial_count = 0,
        read_count = 0, total_bytes = 0, read_bytes = 0, epub_count = 0, comic_count = 0,
    }
    for i = 1, #books do
        local m = books[i]
        local sz = tonumber(m.bytes_size) or 0
        stats.total_bytes = stats.total_bytes + sz
        if m.complete == true then stats.complete_count = stats.complete_count + 1
        else stats.partial_count = stats.partial_count + 1 end
        if type(m.progress) == "table" and m.progress.completed == true then
            stats.read_count = stats.read_count + 1
            stats.read_bytes = stats.read_bytes + sz
        end
        if m.is_epub == true then stats.epub_count = stats.epub_count + 1
        else stats.comic_count = stats.comic_count + 1 end
    end
    return stats
end

function OfflineStore.buildOfflineShelfPayload(scope_key, opts)
    local books = OfflineStore.listOfflineBooks(scope_key, opts)
    local items = {}
    local include_partial = type(opts) == "table" and opts.include_partial == true
    for i = 1, #books do
        local m = books[i]
        if m.complete == true or include_partial then
            local rp = type(m.progress) == "table" and {
                page = m.progress.page, completed = m.progress.completed == true, readDate = m.progress.updated_at,
            } or nil
            items[#items + 1] = {
                id = m.book_id, book_id = m.book_id, series_id = m.series_id, seriesId = m.series_id,
                series_title = m.series_title, seriesTitle = m.series_title, kind = "book",
                title = m.title or m.book_id, name = m.title or m.book_id, number = m.book_number,
                is_epub = m.is_epub == true, media_profile = m.is_epub and "EPUB" or "DIVINA",
                mediaProfile = m.is_epub and "EPUB" or "DIVINA",
                pages_count = tonumber(m.total_pages) or 0, pagesCount = tonumber(m.total_pages) or 0,
                read_progress = rp, readProgress = rp,
                local_state = m.complete and "ready" or "queued", offline_complete = m.complete == true,
                offline_scope_key = scope_key,
                offline_cover_path = OfflineStore.getOfflineCoverPath(scope_key, m.book_id, opts),
                offline_epub_path = m.is_epub and OfflineStore.getOfflineEpubPath(scope_key, m.book_id, opts) or nil,
                bytes_size = tonumber(m.bytes_size) or 0,
                virtualChapter = m.virtual_chapter == true or nil, virtual_chapter = m.virtual_chapter == true,
                thumbnail_kind = "book", thumbnail_id = m.book_id,
            }
        end
    end
    return items
end

return OfflineStore
