-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Hidden 3-zone storage root, true atomic persistence, 3-subtree config tree,
-- bounded 32 MiB disk cover LRU cache, and persistent offline progress outbox.

-- INVARIANT(§1.4)

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Storage = {}

-- Locked by docs/DECISIONS.md (AT-06): bounded disk cover LRU cache ceiling.
Storage.COVER_DISK_CACHE_MAX_BYTES = 33554432
-- Locked by docs/DECISIONS.md (AT-16): default expiry age (seconds) for orphan .part files.
Storage.ORPHAN_PART_MAX_AGE_SEC = 3600

local LUA_KEYWORDS = {
    ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
    ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
    ["function"] = true, ["goto"] = true, ["if"] = true, ["in"] = true,
    ["local"] = true, ["nil"] = true, ["not"] = true, ["or"] = true,
    ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
    ["until"] = true, ["while"] = true,
}

local KEY_TYPE_RANK = {
    number = 1,
    string = 2,
    boolean = 3,
}

local function trimTrailingSlashes(path)
    if type(path) ~= "string" then
        return ""
    end
    if path == "/" then
        return "/"
    end
    local trimmed = path:gsub("/+$", "")
    if trimmed == "" and path:sub(1, 1) == "/" then
        return "/"
    end
    return trimmed
end

local function parentDir(path)
    if type(path) ~= "string" or path == "" then
        return "."
    end
    local clean = trimTrailingSlashes(path)
    if clean == "/" then
        return "/"
    end
    local parent = clean:match("^(.*)/[^/]+$")
    if not parent then
        return "."
    end
    if parent == "" then
        return "/"
    end
    return parent
end

local function getDataStorage(opts)
    if opts and opts.data_storage ~= nil then
        return opts.data_storage or nil
    end
    local ok, ds = pcall(require, "datastorage")
    if ok and type(ds) == "table" then
        return ds
    end
    return nil
end

local function getFfiUtil(opts)
    if opts and opts.ffi_util ~= nil then
        return opts.ffi_util or nil
    end
    local ok, ffi_util = pcall(require, "ffi/util")
    if ok and type(ffi_util) == "table" then
        return ffi_util
    end
    return nil
end

local function fnv1aHex(str)
    local hash = 2166136261
    for i = 1, #str do
        local byte = str:byte(i)
        -- Pure arithmetic 32-bit FNV-1a mix (no bitop dependency required)
        local xored = 0
        local bit_val = 1
        local a = hash
        local b = byte
        for shift = 0, 7 do
            local ab = a % 2
            local bb = b % 2
            if ab ~= bb then
                xored = xored + bit_val
            end
            a = math.floor(a / 2)
            b = math.floor(b / 2)
            bit_val = bit_val * 2
            if shift == 7 then
                xored = xored + a * 256
            end
        end
        hash = (xored * 16777619) % 4294967296
    end
    return string.format("%08x", hash)
end

function Storage.sanitizeId(id)
    local raw = tostring(id or "")
    local clean = raw:gsub("[^A-Za-z0-9_-]", "_")
    if clean == "" then
        return "unknown"
    end
    if #clean > 120 then
        return clean:sub(1, 111) .. "_" .. fnv1aHex(raw)
    end
    return clean
end

local function mkdirRecursive(dir)
    if not lfs then
        return false, "lfs_unavailable"
    end
    local clean = trimTrailingSlashes(dir)
    if clean == "" or clean == "." or clean == "/" then
        return true, nil
    end
    local attr = lfs.attributes(clean)
    if attr then
        if attr.mode == "directory" then
            return true, nil
        end
        return false, "path_exists_not_directory: " .. clean
    end
    local parent = parentDir(clean)
    if parent ~= clean and parent ~= "." and parent ~= "" then
        local ok_parent, err_parent = mkdirRecursive(parent)
        if not ok_parent then
            return false, err_parent
        end
    end
    local ok_mk, err_mk = lfs.mkdir(clean)
    if not ok_mk then
        -- Handle race where directory was created concurrently.
        local post = lfs.attributes(clean)
        if post and post.mode == "directory" then
            return true, nil
        end
        return false, err_mk or ("mkdir_failed: " .. clean)
    end
    return true, nil
end

local function removePathRecursive(target)
    local removed_files = 0
    local removed_dirs = 0
    local freed_bytes = 0

    local stat_fn = (lfs and (lfs.symlinkattributes or lfs.attributes))
    if not stat_fn then
        return false, "lfs_unavailable", removed_files, removed_dirs, freed_bytes
    end
    local attr = stat_fn(target)
    if not attr then
        return true, nil, removed_files, removed_dirs, freed_bytes
    end
    if attr.mode ~= "directory" then
        local size = attr.size or 0
        local ok_rm, err_rm = os.remove(target)
        if not ok_rm then
            return false, err_rm, removed_files, removed_dirs, freed_bytes
        end
        return true, nil, 1, 0, size
    end

    for entry in lfs.dir(target) do
        if entry ~= "." and entry ~= ".." then
            local child = target .. "/" .. entry
            local ok_c, err_c, rf, rd, fb = removePathRecursive(child)
            removed_files = removed_files + rf
            removed_dirs = removed_dirs + rd
            freed_bytes = freed_bytes + fb
            if not ok_c then
                return false, err_c, removed_files, removed_dirs, freed_bytes
            end
        end
    end

    local ok_rd, err_rd = lfs.rmdir(target)
    if not ok_rd then
        return false, err_rd, removed_files, removed_dirs, freed_bytes
    end
    removed_dirs = removed_dirs + 1
    return true, nil, removed_files, removed_dirs, freed_bytes
end

local SCREENSAVER_COVER_EXTS = { "jpg", "png", "webp" }

local PRESERVED_CACHE_FILES = {
    ["screensaver_cover.jpg"] = true,
    ["screensaver_cover.png"] = true,
    ["screensaver_cover.webp"] = true,
}

local function clearDirectoryContents(dir, skip_files)
    local removed_files = 0
    local removed_dirs = 0
    local freed_bytes = 0

    if not lfs then
        return false, "lfs_unavailable", removed_files, removed_dirs, freed_bytes
    end
    local attr = lfs.attributes(dir)
    if not attr or attr.mode ~= "directory" then
        return true, nil, removed_files, removed_dirs, freed_bytes
    end

    local stat_fn = lfs.symlinkattributes or lfs.attributes
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local child = dir .. "/" .. entry
            local should_skip = false
            if type(skip_files) == "table" and skip_files[entry] == true then
                local child_attr = stat_fn and stat_fn(child) or nil
                if child_attr and child_attr.mode == "file" then
                    should_skip = true
                end
            end
            if not should_skip then
                local ok_c, err_c, rf, rd, fb = removePathRecursive(child)
                removed_files = removed_files + rf
                removed_dirs = removed_dirs + rd
                freed_bytes = freed_bytes + fb
                if not ok_c then
                    return false, err_c, removed_files, removed_dirs, freed_bytes
                end
            end
        end
    end

    return true, nil, removed_files, removed_dirs, freed_bytes
end

-- Hidden 3-zone storage root under DataStorage:getDataDir()/mangaalpha
-- (or external SD card sd_override slot). Never route cover cache into /tmp RAM disk.
function Storage.getDataRoot(opts)
    if opts and type(opts.sd_override) == "string" and opts.sd_override ~= "" then
        return trimTrailingSlashes(opts.sd_override)
    end
    local base_dir
    if opts and type(opts.data_dir) == "string" and opts.data_dir ~= "" then
        base_dir = opts.data_dir
    else
        local ds = getDataStorage(opts)
        if ds and type(ds.getDataDir) == "function" then
            base_dir = ds:getDataDir()
        end
    end
    if type(base_dir) ~= "string" or base_dir == "" then
        error("Storage.getDataRoot: data_dir unavailable (DataStorage not loaded)")
    end
    return trimTrailingSlashes(base_dir) .. "/mangaalpha"
end

-- Private isolated offline cache root under DataStorage:getDataDir()/mangaalpha_offline.
-- NEVER writes to or scans KOReader public/local book directories (UD-05).
function Storage.getOfflineRoot(opts)
    if opts and type(opts.offline_root) == "string" and opts.offline_root ~= "" then
        return trimTrailingSlashes(opts.offline_root)
    end
    local base_dir
    if opts and type(opts.data_dir) == "string" and opts.data_dir ~= "" then
        base_dir = opts.data_dir
    else
        local ds = getDataStorage(opts)
        if ds and type(ds.getDataDir) == "function" then
            base_dir = ds:getDataDir()
        end
    end
    if type(base_dir) ~= "string" or base_dir == "" then
        error("Storage.getOfflineRoot: data_dir unavailable (DataStorage not loaded)")
    end
    return trimTrailingSlashes(base_dir) .. "/mangaalpha_offline"
end

function Storage.getSettingsDir(opts)
    if opts and type(opts.settings_dir) == "string" and opts.settings_dir ~= "" then
        return trimTrailingSlashes(opts.settings_dir)
    end
    if opts and type(opts.data_dir) == "string" and opts.data_dir ~= "" then
        return trimTrailingSlashes(opts.data_dir) .. "/settings"
    end
    local ds = getDataStorage(opts)
    if ds and type(ds.getSettingsDir) == "function" then
        local dir = ds:getSettingsDir()
        if type(dir) == "string" and dir ~= "" then
            return trimTrailingSlashes(dir)
        end
    end
    error("Storage.getSettingsDir: settings_dir unavailable (DataStorage not loaded)")
end

-- Fixed 3-zone layout separating volatile cache from downloads and state.
function Storage.getZones(opts)
    local root = Storage.getDataRoot(opts)
    local cache = root .. "/cache"
    return {
        root = root,
        cache = cache,
        covers = cache .. "/covers",
        epub_temp = cache .. "/epub_temp",
        downloads = root .. "/downloads",
        state = root .. "/state",
    }
end

function Storage.ensureZones(opts)
    local zones = Storage.getZones(opts)
    local ordered = {
        zones.root,
        zones.cache,
        zones.covers,
        zones.epub_temp,
        zones.downloads,
        zones.state,
    }
    for i = 1, #ordered do
        local ok, err = mkdirRecursive(ordered[i])
        if not ok then
            return nil, err
        end
    end
    return zones, nil
end

function Storage.getSettingsPath(opts)
    return Storage.getSettingsDir(opts) .. "/mangaalpha.lua"
end

function Storage.getProgressOutboxPath(opts)
    return Storage.getZones(opts).state .. "/progress_outbox.lua"
end

function Storage.getOfflineIndexPath(opts)
    return Storage.getZones(opts).state .. "/offline_index.lua"
end

local function normalizeScreensaverExt(ext)
    if type(ext) ~= "string" then
        return "jpg"
    end
    local clean = string.lower((ext:gsub("^%s+", ""):gsub("%s+$", ""))):gsub("^%.", "")
    if clean == "jpg" or clean == "jpeg" then
        return "jpg"
    elseif clean == "png" then
        return "png"
    elseif clean == "webp" then
        return "webp"
    end
    return "jpg"
end

local function pathExistsAsFile(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    if lfs then
        local attr = lfs.attributes(path)
        return type(attr) == "table" and attr.mode == "file"
    end
    local fh = io.open(path, "rb")
    if not fh then
        return false
    end
    fh:close()
    return true
end

function Storage.detectImageExtension(bytes)
    if type(bytes) ~= "string" then
        return nil
    end
    if #bytes >= 3 and bytes:sub(1, 3) == "\255\216\255" then
        return "jpg"
    end
    if #bytes >= 8 and bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
        return "png"
    end
    if #bytes >= 12 and bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
        return "webp"
    end
    return nil
end

function Storage.getScreensaverCoverPath(ext, opts)
    return Storage.getZones(opts).cache .. "/screensaver_cover." .. normalizeScreensaverExt(ext)
end

function Storage.getScreensaverBackupPath(opts)
    return Storage.getZones(opts).state .. "/screensaver_backup.lua"
end

function Storage.findActiveScreensaverCover(opts)
    local cache_dir = Storage.getZones(opts).cache
    local best_path = nil
    local best_mtime = nil
    for i = 1, #SCREENSAVER_COVER_EXTS do
        local ext = SCREENSAVER_COVER_EXTS[i]
        local candidate = cache_dir .. "/screensaver_cover." .. ext
        if lfs then
            local attr = lfs.attributes(candidate)
            if attr and attr.mode == "file" and (tonumber(attr.size) or 0) > 0 then
                local mtime = tonumber(attr.modification) or 0
                if best_path == nil or mtime > best_mtime then
                    best_path = candidate
                    best_mtime = mtime
                end
            end
        else
            local fh = io.open(candidate, "rb")
            if fh then
                local sz = fh:seek("end") or 0
                fh:close()
                if sz > 0 then
                    return candidate
                end
            end
        end
    end
    return best_path
end

-- Validate image magic bytes and write screensaver cover atomically into cache/
-- before removing stale extension variants so a failed write never destroys the active cover.
function Storage.saveScreensaverCover(bytes, opts)
    local ext = Storage.detectImageExtension(bytes)
    if not ext then
        return nil, "unsupported_image_format"
    end
    local target_path = Storage.getScreensaverCoverPath(ext, opts)
    local ok, err = Storage.atomicWriteFile(target_path, bytes, opts)
    if not ok then
        return nil, err
    end
    local removed_any = false
    for i = 1, #SCREENSAVER_COVER_EXTS do
        local other_ext = SCREENSAVER_COVER_EXTS[i]
        if other_ext ~= ext then
            local stale_path = Storage.getScreensaverCoverPath(other_ext, opts)
            if pathExistsAsFile(stale_path) then
                if os.remove(stale_path) then
                    removed_any = true
                end
            end
        end
    end
    if removed_any then
        local ffi_util = getFfiUtil(opts)
        if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
            pcall(ffi_util.fsyncDirectory, parentDir(target_path))
        end
    end
    return target_path, ext
end

function Storage.saveScreensaverCoverFromFile(src_path, opts)
    if type(src_path) ~= "string" or src_path == "" then
        return nil, "invalid_path"
    end
    local fh, open_err = io.open(src_path, "rb")
    if not fh then
        return nil, open_err or "not_found"
    end
    local bytes = fh:read("*a")
    fh:close()
    if type(bytes) ~= "string" then
        return nil, "read_failed"
    end
    return Storage.saveScreensaverCover(bytes, opts)
end

-- Persist host screensaver backup atomically in state/ and refuse overwriting
-- an existing backup unless opts.force == true (prevents consecutive suspends from clobbering host settings).
function Storage.saveScreensaverBackup(backup_tbl, opts)
    if type(backup_tbl) ~= "table" then
        return false, "expected_table"
    end
    local path = Storage.getScreensaverBackupPath(opts)
    local force = type(opts) == "table" and opts.force == true
    if not force and pathExistsAsFile(path) then
        return true, "already_backed_up"
    end
    return Storage.atomicWriteLuaTable(path, backup_tbl, opts)
end

function Storage.loadScreensaverBackup(opts)
    return Storage.readLuaTable(Storage.getScreensaverBackupPath(opts))
end

function Storage.removeScreensaverBackup(opts)
    local path = Storage.getScreensaverBackupPath(opts)
    if not pathExistsAsFile(path) then
        return true, nil
    end
    local ok, err = os.remove(path)
    if ok then
        local ffi_util = getFfiUtil(opts)
        if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
            pcall(ffi_util.fsyncDirectory, parentDir(path))
        end
        return true, nil
    end
    if not pathExistsAsFile(path) then
        return true, nil
    end
    return false, err or "remove_failed"
end

function Storage.getEpubCachePath(book_id, opts)
    return Storage.getZones(opts).epub_temp .. "/" .. Storage.sanitizeId(book_id) .. ".epub"
end

function Storage.getCoverCachePath(kind, id, opts)
    local ext = ".img"
    if opts and opts.ext ~= nil then
        local raw_ext = tostring(opts.ext)
        if raw_ext == "" then
            ext = ""
        elseif raw_ext:sub(1, 1) == "." then
            ext = raw_ext
        else
            ext = "." .. raw_ext
        end
    end
    local prefix = Storage.sanitizeId(kind or "cover")
    local key = Storage.sanitizeId(id)
    return Storage.getZones(opts).covers .. "/" .. prefix .. "_" .. key .. ext
end

-- True atomic file write (.tmp -> fsyncOpenedFile -> close -> rename -> fsyncDirectory).
-- Cleans up .tmp on every failure path; tolerates missing ffi/util and FUSE/FAT32 directory fsync quirks.
function Storage.atomicWriteFile(path, content, opts)
    if type(path) ~= "string" or path == "" then
        return false, "invalid_path"
    end
    if type(content) ~= "string" then
        return false, "invalid_content"
    end

    local parent = parentDir(path)
    local ok_dir, err_dir = mkdirRecursive(parent)
    if not ok_dir then
        return false, err_dir
    end

    local tmp_path = path .. ".tmp"
    local open_fn = (opts and opts.open_fn) or io.open
    local f, open_err = open_fn(tmp_path, "wb")
    if not f then
        return false, open_err or "open_tmp_failed"
    end

    local write_ok, write_err = f:write(content)
    if not write_ok then
        pcall(f.close, f)
        os.remove(tmp_path)
        return false, write_err or "write_tmp_failed"
    end

    local flush_ok, flush_err = f:flush()
    if not flush_ok then
        pcall(f.close, f)
        os.remove(tmp_path)
        return false, flush_err or "flush_tmp_failed"
    end

    local ffi_util = getFfiUtil(opts)
    if ffi_util and type(ffi_util.fsyncOpenedFile) == "function" then
        pcall(ffi_util.fsyncOpenedFile, f, true)
    end

    local close_ok, close_err = f:close()
    if not close_ok then
        os.remove(tmp_path)
        return false, close_err or "close_tmp_failed"
    end

    local rename_fn = (opts and opts.rename_fn) or os.rename
    local rename_ok, rename_err = rename_fn(tmp_path, path)
    if not rename_ok then
        os.remove(tmp_path)
        return false, rename_err or "rename_tmp_failed"
    end

    if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
        pcall(ffi_util.fsyncDirectory, parent)
    end

    return true, nil
end

local function escapeLuaString(s)
    local escaped = s:gsub('[\\"\n\r\t%z\001-\031\127]', function(ch)
        if ch == "\\" then
            return "\\\\"
        elseif ch == '"' then
            return '\\"'
        elseif ch == "\n" then
            return "\\n"
        elseif ch == "\r" then
            return "\\r"
        elseif ch == "\t" then
            return "\\t"
        end
        return string.format("\\%03d", ch:byte(1))
    end)
    return '"' .. escaped .. '"'
end

local function isValidIdentifier(key)
    return type(key) == "string"
        and key:match("^[A-Za-z_][A-Za-z0-9_]*$") ~= nil
        and not LUA_KEYWORDS[key]
end

local function compareKeys(a, b)
    local ta = type(a)
    local tb = type(b)
    if ta ~= tb then
        return (KEY_TYPE_RANK[ta] or 99) < (KEY_TYPE_RANK[tb] or 99)
    end
    if ta == "boolean" then
        return (a == false) and (b == true)
    end
    return a < b
end

local function isContiguousArray(tbl)
    local count = 0
    local max_idx = 0
    for k in pairs(tbl) do
        if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
            return false, 0
        end
        count = count + 1
        if k > max_idx then
            max_idx = k
        end
    end
    if count > 0 and count == max_idx then
        return true, count
    end
    return false, 0
end

local function serializeValue(val, depth, seen)
    local t = type(val)
    if t == "nil" then
        return "nil"
    elseif t == "boolean" then
        return val and "true" or "false"
    elseif t == "number" then
        if val ~= val then
            return "(0/0)"
        elseif val == math.huge then
            return "(1/0)"
        elseif val == -math.huge then
            return "(-1/0)"
        end
        return string.format("%.17g", val)
    elseif t == "string" then
        return escapeLuaString(val)
    elseif t == "table" then
        if seen[val] then
            error("Storage.serializeLuaTable: cyclic table reference")
        end
        seen[val] = true

        local is_arr, arr_len = isContiguousArray(val)
        local indent = string.rep("    ", depth)
        local child_indent = string.rep("    ", depth + 1)

        if is_arr then
            local parts = {}
            for i = 1, arr_len do
                parts[i] = child_indent .. serializeValue(val[i], depth + 1, seen)
            end
            seen[val] = nil
            return "{\n" .. table.concat(parts, ",\n") .. ",\n" .. indent .. "}"
        end

        local keys = {}
        for k in pairs(val) do
            if not KEY_TYPE_RANK[type(k)] then
                seen[val] = nil
                error("Storage.serializeLuaTable: unsupported key type " .. type(k))
            end
            keys[#keys + 1] = k
        end
        if #keys == 0 then
            seen[val] = nil
            return "{}"
        end
        table.sort(keys, compareKeys)

        local parts = {}
        for i = 1, #keys do
            local k = keys[i]
            local key_expr
            if isValidIdentifier(k) then
                key_expr = k
            else
                key_expr = "[" .. serializeValue(k, depth + 1, seen) .. "]"
            end
            local val_expr = serializeValue(val[k], depth + 1, seen)
            parts[i] = child_indent .. key_expr .. " = " .. val_expr
        end
        seen[val] = nil
        return "{\n" .. table.concat(parts, ",\n") .. ",\n" .. indent .. "}"
    end
    error("Storage.serializeLuaTable: unsupported value type " .. t)
end

function Storage.serializeLuaTable(tbl)
    if type(tbl) ~= "table" then
        return nil, "expected_table"
    end
    local ok, serialized = pcall(serializeValue, tbl, 0, {})
    if not ok then
        return nil, serialized
    end
    return "return " .. serialized .. "\n", nil
end

-- Atomic Lua table persistence without non-atomic LuaSettings:flush().
function Storage.atomicWriteLuaTable(path, tbl, opts)
    local content, ser_err = Storage.serializeLuaTable(tbl)
    if not content then
        return false, ser_err
    end
    return Storage.atomicWriteFile(path, content, opts)
end

function Storage.readLuaTable(path)
    if type(path) ~= "string" or path == "" then
        return nil, "invalid_path"
    end
    if lfs and not lfs.attributes(path) then
        return nil, "not_found"
    end
    local f, open_err = io.open(path, "rb")
    if not f then
        return nil, open_err or "not_found"
    end
    local raw = f:read("*a")
    f:close()
    if type(raw) ~= "string" then
        return nil, "read_failed"
    end
    -- Reject precompiled Lua/LuaJIT bytecode chunks before loading.
    if raw:sub(1, 1) == "\27" then
        return nil, "bytecode_rejected"
    end

    local chunk, load_err = loadstring(raw, "@" .. path)
    if not chunk then
        return nil, load_err or "syntax_error"
    end
    setfenv(chunk, {})
    local ok, result = pcall(chunk)
    if not ok then
        return nil, result or "eval_error"
    end
    if type(result) ~= "table" then
        return nil, "invalid_table"
    end
    return result, nil
end

local function shallowCopyTable(src)
    local out = {}
    if type(src) == "table" then
        for k, v in pairs(src) do
            if type(v) == "table" then
                out[k] = shallowCopyTable(v)
            else
                out[k] = v
            end
        end
    end
    return out
end

local VALID_PROXY_MODES = {
    off = true,
    auto = true,
    always = true,
}

local AUTH_DEFAULTS = {
    username = "",
    proxy_mode = "off",
    proxy_url = "",
    proxy_username = "",
    proxy_password = "",
    device_id = "",
}

local DISPLAY_DEFAULTS = {
    theme_mode = "follow_host",
}

local PLUGIN_DEFAULTS = {
    remote_control_enabled = false,
}

local AUTH_MT = { __index = AUTH_DEFAULTS }
local DISPLAY_MT = { __index = DISPLAY_DEFAULTS }
local PLUGIN_MT = { __index = PLUGIN_DEFAULTS }

local function normalizeProxyMode(val)
    if type(val) == "string" then
        local low = string.lower(val:match("^%s*(.-)%s*$"))
        if VALID_PROXY_MODES[low] then
            return low
        end
    end
    return "off"
end

local function makeLazySectionProxy(parent, section_key, defaults, section_mt)
    return setmetatable({}, {
        __index = function(_tbl, k)
            local existing = rawget(parent, section_key)
            if type(existing) == "table" then
                return existing[k]
            end
            return defaults[k]
        end,
        __newindex = function(tbl, k, v)
            local existing = rawget(parent, section_key)
            if type(existing) ~= "table" then
                existing = setmetatable({}, section_mt)
                rawset(parent, section_key, existing)
            end
            existing[k] = v
            rawset(tbl, k, nil)
        end,
    })
end

local CONFIG_MT = {
    __index = function(self, key)
        if key == "display" then
            return makeLazySectionProxy(self, "display", DISPLAY_DEFAULTS, DISPLAY_MT)
        elseif key == "plugin" then
            return makeLazySectionProxy(self, "plugin", PLUGIN_DEFAULTS, PLUGIN_MT)
        end
        return nil
    end,
}

local function normalizeConfig(raw)
    local cfg = type(raw) == "table" and shallowCopyTable(raw) or {}
    local auth_in = type(cfg.auth) == "table" and cfg.auth or {}
    local auth = {}
    for k, v in pairs(auth_in) do
        auth[k] = v
    end
    auth.server_url = type(auth_in.server_url) == "string" and auth_in.server_url or ""
    auth.api_key = type(auth_in.api_key) == "string" and auth_in.api_key or ""
    auth.insecure_tls = auth_in.insecure_tls == true
    if auth_in.username ~= nil then
        auth.username = type(auth_in.username) == "string" and auth_in.username or ""
    end
    if auth_in.proxy_mode ~= nil then
        auth.proxy_mode = normalizeProxyMode(auth_in.proxy_mode)
    end
    if auth_in.proxy_url ~= nil then
        auth.proxy_url = type(auth_in.proxy_url) == "string" and auth_in.proxy_url or ""
    end
    if auth_in.proxy_username ~= nil then
        auth.proxy_username = type(auth_in.proxy_username) == "string" and auth_in.proxy_username or ""
    end
    if auth_in.proxy_password ~= nil then
        auth.proxy_password = type(auth_in.proxy_password) == "string" and auth_in.proxy_password or ""
    end
    if auth_in.device_id ~= nil then
        auth.device_id = type(auth_in.device_id) == "string" and auth_in.device_id or ""
    end
    setmetatable(auth, AUTH_MT)

    cfg.auth = auth
    cfg.global = type(cfg.global) == "table" and cfg.global or {}
    cfg.devices = type(cfg.devices) == "table" and cfg.devices or {}
    cfg.series = type(cfg.series) == "table" and cfg.series or {}

    local raw_display = rawget(cfg, "display")
    if raw_display ~= nil then
        local display = type(raw_display) == "table" and raw_display or {}
        if display.theme_mode ~= nil and (type(display.theme_mode) ~= "string" or display.theme_mode == "") then
            display.theme_mode = "follow_host"
        end
        setmetatable(display, DISPLAY_MT)
        cfg.display = display
    end

    local raw_plugin = rawget(cfg, "plugin")
    if raw_plugin ~= nil then
        local plugin = type(raw_plugin) == "table" and raw_plugin or {}
        if plugin.remote_control_enabled ~= nil then
            plugin.remote_control_enabled = (plugin.remote_control_enabled == true)
        end
        setmetatable(plugin, PLUGIN_MT)
        cfg.plugin = plugin
    end

    return setmetatable(cfg, CONFIG_MT)
end

function Storage.loadConfig(opts)
    local path = Storage.getSettingsPath(opts)
    local data, err = Storage.readLuaTable(path)
    if not data then
        if err == "not_found" then
            return normalizeConfig(nil), nil
        end
        return normalizeConfig(nil), err
    end
    return normalizeConfig(data), nil
end

function Storage.saveConfig(cfg, opts)
    local normalized = normalizeConfig(cfg)
    return Storage.atomicWriteLuaTable(Storage.getSettingsPath(opts), normalized, opts)
end

function Storage.saveAuth(auth_fields, opts)
    if type(auth_fields) ~= "table" then
        return false, "invalid_auth_fields"
    end
    local cfg = Storage.loadConfig(opts)
    local prev_url = cfg.auth.server_url or ""
    local prev_key = cfg.auth.api_key or ""
    for k, v in pairs(auth_fields) do
        if k == "insecure_tls" then
            cfg.auth.insecure_tls = v == true
        elseif k == "proxy_mode" then
            cfg.auth.proxy_mode = normalizeProxyMode(v)
        elseif k == "username" then
            if type(v) == "string" then
                cfg.auth.username = v
            end
        elseif k == "server_url" or k == "api_key"
            or k == "proxy_url" or k == "proxy_username"
            or k == "proxy_password" or k == "device_id"
        then
            cfg.auth[k] = tostring(v)
        elseif type(v) == "table" then
            cfg.auth[k] = shallowCopyTable(v)
        elseif type(v) == "string" or type(v) == "boolean" or type(v) == "number" then
            cfg.auth[k] = v
        end
    end
    if auth_fields.username == nil
        and ((auth_fields.api_key ~= nil and tostring(auth_fields.api_key) ~= prev_key)
            or (auth_fields.server_url ~= nil and tostring(auth_fields.server_url) ~= prev_url)) then
        cfg.auth.username = ""
    end
    return Storage.saveConfig(cfg, opts)
end

function Storage.clearAuth(opts)
    local cfg = Storage.loadConfig(opts)
    cfg.auth.api_key = ""
    cfg.auth.username = ""
    if opts and opts.clear_server == true then
        cfg.auth.server_url = ""
        cfg.auth.insecure_tls = false
    end
    return Storage.saveConfig(cfg, opts)
end

function Storage.ensureDeviceNode(cfg, device_id, hardware_profile)
    if type(cfg) ~= "table" then
        error("Storage.ensureDeviceNode: cfg must be a table")
    end
    if type(device_id) ~= "string" or device_id == "" then
        error("Storage.ensureDeviceNode: device_id must be a non-empty string")
    end
    if type(cfg.devices) ~= "table" then
        cfg.devices = {}
    end
    local node = cfg.devices[device_id]
    if type(node) ~= "table" then
        node = {}
        cfg.devices[device_id] = node
    end
    if type(hardware_profile) == "table" then
        node.hardware_profile = shallowCopyTable(hardware_profile)
    elseif type(node.hardware_profile) ~= "table" then
        node.hardware_profile = {}
    end
    if type(node.device_prefs) ~= "table" then
        node.device_prefs = {}
    end
    if type(node.server_offload) ~= "table" then
        node.server_offload = {}
    end
    return node
end

function Storage.touchCoverCache(path, opts)
    if type(path) ~= "string" or path == "" then
        return false, "invalid_path"
    end
    if not lfs or type(lfs.touch) ~= "function" then
        return false, "lfs_unavailable"
    end
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then
        return false, "not_found"
    end
    local now_ts = (type(opts) == "table" and tonumber(opts.now)) or nil
    local ok, err
    if now_ts ~= nil then
        ok, err = lfs.touch(path, now_ts, now_ts)
    else
        ok, err = lfs.touch(path)
    end
    if not ok then
        return false, err or "touch_failed"
    end
    return true, nil
end

function Storage.pruneCoverCache(opts)
    local zones = Storage.getZones(opts)
    local max_bytes = (opts and opts.max_bytes) or Storage.COVER_DISK_CACHE_MAX_BYTES
    local result = {
        deleted = 0,
        freed_bytes = 0,
        remaining_bytes = 0,
    }
    if not lfs then
        return result
    end
    local dir_attr = lfs.attributes(zones.covers)
    if not dir_attr or dir_attr.mode ~= "directory" then
        return result
    end

    local files = {}
    local total_bytes = 0
    for entry in lfs.dir(zones.covers) do
        if entry ~= "." and entry ~= ".." and not entry:match("%.tmp$") then
            local full_path = zones.covers .. "/" .. entry
            local attr = lfs.attributes(full_path)
            if attr and attr.mode == "file" then
                local size = attr.size or 0
                total_bytes = total_bytes + size
                files[#files + 1] = {
                    name = entry,
                    path = full_path,
                    size = size,
                    mtime = attr.modification or 0,
                }
            end
        end
    end

    if total_bytes <= max_bytes then
        result.remaining_bytes = total_bytes
        return result
    end

    table.sort(files, function(a, b)
        if a.mtime ~= b.mtime then
            return a.mtime < b.mtime
        end
        return a.name < b.name
    end)

    for i = 1, #files do
        if total_bytes <= max_bytes then
            break
        end
        local item = files[i]
        if os.remove(item.path) then
            total_bytes = total_bytes - item.size
            result.deleted = result.deleted + 1
            result.freed_bytes = result.freed_bytes + item.size
        end
    end

    result.remaining_bytes = total_bytes
    return result
end

-- Sweep orphan streaming temp files (.tmp/.resume/.merged) and stale .part files inside cache/epub_temp/.
-- Strictly restricts deletion to regular files matching temp suffixes; never touches .epub or .sdr/.
function Storage.pruneOrphanTempFiles(opts)
    local removed_count = 0
    local freed_bytes = 0
    if not lfs then
        return removed_count, freed_bytes
    end
    local ok_zones, zones = pcall(Storage.getZones, opts)
    if not ok_zones or type(zones) ~= "table" or type(zones.epub_temp) ~= "string" or zones.epub_temp == "" then
        return removed_count, freed_bytes
    end
    local epub_dir = zones.epub_temp
    local dir_attr = lfs.attributes(epub_dir)
    if not dir_attr or dir_attr.mode ~= "directory" then
        return removed_count, freed_bytes
    end

    local keep_paths = (type(opts) == "table" and type(opts.keep_paths) == "table") and opts.keep_paths or nil
    local part_max_age = (type(opts) == "table" and tonumber(opts.part_max_age_sec))
        or Storage.ORPHAN_PART_MAX_AGE_SEC
    if part_max_age < 0 then
        part_max_age = 0
    end
    local tmp_max_age = (type(opts) == "table" and tonumber(opts.tmp_max_age_sec)) or 0
    if tmp_max_age < 0 then
        tmp_max_age = 0
    end
    local now_fn = (type(opts) == "table" and type(opts.now_fn) == "function") and opts.now_fn or os.time
    local ok_now, now_val = pcall(now_fn)
    local now = (ok_now and tonumber(now_val)) or os.time()

    local stat_fn = lfs.symlinkattributes or lfs.attributes
    local ok_iter, iter, dir_obj = pcall(lfs.dir, epub_dir)
    if not ok_iter or type(iter) ~= "function" then
        return removed_count, freed_bytes
    end
    for entry in iter, dir_obj do
        if entry ~= "." and entry ~= ".." then
            local full_path = epub_dir .. "/" .. entry
            if not (keep_paths and keep_paths[full_path]) then
                local is_tmp = (entry:match("%.tmp$") ~= nil)
                    or (entry:match("%.resume$") ~= nil)
                    or (entry:match("%.merged$") ~= nil)
                local is_part = (not is_tmp) and (entry:match("%.part$") ~= nil)
                if is_tmp or is_part then
                    local attr = stat_fn(full_path)
                    if attr and attr.mode == "file" then
                        local mtime = tonumber(attr.modification) or 0
                        local age = now - mtime
                        local should_remove
                        if is_tmp then
                            should_remove = (tmp_max_age == 0) or (age >= tmp_max_age)
                        else
                            should_remove = (part_max_age == 0) or (age > part_max_age)
                        end
                        if should_remove then
                            local ok_rm, rm_res = pcall(os.remove, full_path)
                            if ok_rm and rm_res then
                                removed_count = removed_count + 1
                                freed_bytes = freed_bytes + (tonumber(attr.size) or 0)
                            end
                        end
                    end
                end
            end
        end
    end

    return removed_count, freed_bytes
end

-- Clear volatile cache/ ONLY (covers/ and epub_temp/ including .sdr sidecars),
-- preserving active screensaver_cover.{jpg,png,webp} and NEVER touching downloads/ or state/.
function Storage.clearTempCache(opts)
    local zones = Storage.getZones(opts)
    local ok, err, removed_files, removed_dirs, freed_bytes = clearDirectoryContents(zones.cache, PRESERVED_CACHE_FILES)
    if not ok then
        return {
            ok = false,
            error = err,
            removed_files = removed_files,
            removed_dirs = removed_dirs,
            freed_bytes = freed_bytes,
        }
    end
    -- Recreate empty cache sub-zones while leaving downloads/ and state/ untouched.
    local ok_c, err_c = mkdirRecursive(zones.covers)
    if not ok_c then
        return {
            ok = false,
            error = err_c,
            removed_files = removed_files,
            removed_dirs = removed_dirs,
            freed_bytes = freed_bytes,
        }
    end
    local ok_e, err_e = mkdirRecursive(zones.epub_temp)
    if not ok_e then
        return {
            ok = false,
            error = err_e,
            removed_files = removed_files,
            removed_dirs = removed_dirs,
            freed_bytes = freed_bytes,
        }
    end
    return {
        ok = true,
        error = nil,
        removed_files = removed_files,
        removed_dirs = removed_dirs,
        freed_bytes = freed_bytes,
    }
end

function Storage.loadOfflineIndex(opts)
    local path = Storage.getOfflineIndexPath(opts)
    local data, err = Storage.readLuaTable(path)
    if not data then
        if err == "not_found" then
            return { schema_version = 1, books = {} }, nil
        end
        return { schema_version = 1, books = {} }, err
    end
    return data, nil
end

function Storage.loadProgressOutbox(opts)
    local path = Storage.getProgressOutboxPath(opts)
    local data, err = Storage.readLuaTable(path)
    if not data then
        if err == "not_found" then
            return {}, nil
        end
        return {}, err
    end
    return data, nil
end

function Storage.loadProgressOutboxForScope(scope_key, opts)
    local outbox, err = Storage.loadProgressOutbox(opts)
    if type(scope_key) ~= "string" or scope_key == "" then
        return outbox, err
    end
    local filtered = {}
    for k, entry in pairs(outbox) do
        if type(entry) == "table" then
            local es = entry.scope_key
            if es == nil or es == "" or es == scope_key then
                filtered[k] = entry
            end
        end
    end
    return filtered, err
end

local function positiveIntPage(val)
    local n = tonumber(val)
    if n and n == n and n ~= math.huge and n ~= -math.huge and n >= 1 then
        return math.floor(n)
    end
    return nil
end

function Storage.enqueueProgress(entry, opts)
    if type(entry) ~= "table" or entry.book_id == nil or tostring(entry.book_id) == "" then
        return false, "invalid_progress_entry"
    end
    local book_id = tostring(entry.book_id)
    local scope_key = (type(entry.scope_key) == "string" and entry.scope_key ~= "") and entry.scope_key or nil
    local storage_key = scope_key and (scope_key .. "::" .. book_id) or book_id
    local outbox = Storage.loadProgressOutbox(opts)
    local prev = type(outbox[storage_key]) == "table" and outbox[storage_key] or nil

    local merged = prev and shallowCopyTable(prev) or {}
    for k, v in pairs(entry) do
        if k ~= "force" then
            if type(v) == "table" then
                merged[k] = shallowCopyTable(v)
            else
                merged[k] = v
            end
        end
    end

    local prev_page = prev and positiveIntPage(prev.page) or nil
    local incoming_page = entry.page ~= nil and positiveIntPage(entry.page) or nil
    local force = entry.force == true

    local resolved_page
    if prev and prev.completed == true then
        if force then
            resolved_page = incoming_page
            if entry.completed ~= nil then
                merged.completed = entry.completed == true
            else
                merged.completed = true
            end
        else
            merged.completed = true
            if prev_page and incoming_page then
                resolved_page = math.max(prev_page, incoming_page)
            else
                resolved_page = incoming_page or prev_page
            end
        end
    else
        merged.completed = entry.completed == true
        if prev and not force then
            if prev_page and incoming_page then
                resolved_page = math.max(prev_page, incoming_page)
            else
                resolved_page = incoming_page or prev_page
            end
        else
            resolved_page = incoming_page
        end
    end
    -- Keep nil when neither entry nor prev holds a valid positive page (never write 0).
    merged.page = resolved_page

    local now_ts = entry.client_ts
    if now_ts == nil then
        if opts and type(opts.now_fn) == "function" then
            now_ts = opts.now_fn()
        else
            now_ts = os.time()
        end
    end
    local prev_seq = prev and tonumber(prev.write_seq) or 0
    if prev_seq ~= prev_seq or prev_seq < 0 then
        prev_seq = 0
    else
        prev_seq = math.floor(prev_seq)
    end
    merged.book_id = book_id
    if scope_key then
        merged.scope_key = scope_key
    end
    merged.client_ts = now_ts
    merged.write_seq = prev_seq + 1

    outbox[storage_key] = merged
    local ok, err = Storage.atomicWriteLuaTable(Storage.getProgressOutboxPath(opts), outbox, opts)
    if not ok then
        return false, err
    end
    return true, nil, merged
end

function Storage.removeProgressOutbox(book_id, opts)
    if book_id == nil or tostring(book_id) == "" then
        return false, "invalid_book_id"
    end
    local raw_key = tostring(book_id)
    local scope_key = (type(opts) == "table" and type(opts.scope_key) == "string" and opts.scope_key ~= "")
        and opts.scope_key or nil
    local outbox = Storage.loadProgressOutbox(opts)
    local key = raw_key
    if scope_key then
        local scoped_key = scope_key .. "::" .. raw_key
        if outbox[scoped_key] ~= nil then
            key = scoped_key
        elseif outbox[raw_key] ~= nil then
            local existing = outbox[raw_key]
            if type(existing) == "table" and existing.scope_key ~= nil
                and existing.scope_key ~= "" and existing.scope_key ~= scope_key then
                return true, nil
            end
        end
    end
    local current = outbox[key]
    if current == nil then
        return true, nil
    end
    if type(opts) == "table" and type(current) == "table" then
        local exp_ts = tonumber(opts.expected_client_ts)
        local cur_ts = tonumber(current.client_ts)
        if exp_ts ~= nil and cur_ts ~= nil and cur_ts > exp_ts then
            return true, "stale_skipped"
        end
        local exp_page = tonumber(opts.expected_page)
        local cur_page = tonumber(current.page)
        if exp_page ~= nil and cur_page ~= nil and cur_page ~= exp_page then
            return true, "stale_skipped"
        end
        if type(opts.expected_completed) == "boolean"
            and (current.completed == true) ~= opts.expected_completed
        then
            return true, "stale_skipped"
        end
        local exp_seq = tonumber(opts.expected_write_seq)
        local cur_seq = tonumber(current.write_seq)
        if exp_seq ~= nil and cur_seq ~= nil and cur_seq ~= exp_seq then
            return true, "stale_skipped"
        end
    end
    outbox[key] = nil
    return Storage.atomicWriteLuaTable(Storage.getProgressOutboxPath(opts), outbox, opts)
end

return Storage
