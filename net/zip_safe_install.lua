--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Zip-slip, symlink, and zip-bomb guarded archive extractor plus FAT32-safe
`.bak` rollback directory swap for MangaAlpha KOReader plugin self-updates.
--]]--

-- INVARIANT(§1.1, §1.4, §1.6)

local bit = require("bit")

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local default_lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local ZipSafeInstall = {}

ZipSafeInstall.MAX_SINGLE_FILE_BYTES = 5 * 1024 * 1024
ZipSafeInstall.MAX_TOTAL_EXTRACT_BYTES = 20 * 1024 * 1024
ZipSafeInstall.MAX_ARCHIVE_ENTRIES = 512

local function trimTrailingSlash(path)
    if type(path) ~= "string" or path == "" then
        return ""
    end
    if path == "/" then
        return "/"
    end
    local clean = path:gsub("/+$", "")
    return clean ~= "" and clean or "/"
end

local function parentDir(path)
    local clean = trimTrailingSlash(path)
    if clean == "" or clean == "/" then
        return clean == "/" and "/" or "."
    end
    local p = clean:match("^(.*)/[^/]+$")
    if not p then
        return "."
    end
    return p ~= "" and p or "/"
end

local function getLfs(opts)
    if type(opts) == "table" and opts.lfs ~= nil then
        return opts.lfs or nil
    end
    return default_lfs
end

ZipSafeInstall.trimTrailingSlash = trimTrailingSlash
ZipSafeInstall.parentDir = parentDir
ZipSafeInstall.getLfs = getLfs

function ZipSafeInstall.mkdirRecursive(dir, lfs_mod)
    if not lfs_mod then
        return false, "lfs_unavailable"
    end
    local clean = trimTrailingSlash(dir)
    if clean == "" or clean == "." or clean == "/" then
        return true, nil
    end
    local stat_fn = lfs_mod.symlinkattributes or lfs_mod.attributes
    local attr = stat_fn(clean)
    if attr then
        if attr.mode == "directory" then
            return true, nil
        end
        return false, "path_not_directory"
    end
    local p = parentDir(clean)
    if p ~= clean and p ~= "." and p ~= "" then
        local ok_p, err_p = ZipSafeInstall.mkdirRecursive(p, lfs_mod)
        if not ok_p then
            return false, err_p
        end
    end
    local ok_m, err_m = lfs_mod.mkdir(clean)
    if not ok_m then
        local post = stat_fn(clean)
        if post and post.mode == "directory" then
            return true, nil
        end
        return false, err_m or "mkdir_failed"
    end
    return true, nil
end

function ZipSafeInstall.removeTree(path, lfs_mod)
    if not lfs_mod or type(path) ~= "string" or path == "" or path == "/" then
        return true
    end
    local stat_fn = lfs_mod.symlinkattributes or lfs_mod.attributes
    local attr = stat_fn(path)
    if not attr then
        return true
    end
    if attr.mode ~= "directory" then
        return os.remove(path)
    end
    for entry in lfs_mod.dir(path) do
        if entry ~= "." and entry ~= ".." then
            ZipSafeInstall.removeTree(path .. "/" .. entry, lfs_mod)
        end
    end
    return lfs_mod.rmdir(path)
end

function ZipSafeInstall.validateArchiveEntryPath(raw_path)
    if type(raw_path) ~= "string" or raw_path == "" then
        return nil, "empty archive entry path"
    end
    if raw_path:find("\0", 1, true) or raw_path:find("\\", 1, true) then
        return nil, "unsafe characters in archive path"
    end
    if raw_path:sub(1, 1) == "/" or raw_path:match("^[A-Za-z]:") then
        return nil, "absolute path forbidden in archive"
    end
    local clean = raw_path:gsub("/+$", "")
    if clean == "" then
        return nil, "empty normalized path"
    end
    local segs = {}
    for seg in (clean .. "/"):gmatch("([^/]+)/") do
        if seg == "" or seg == "." or seg == ".." then
            return nil, "path traversal segment forbidden in archive"
        end
        segs[#segs + 1] = seg
    end
    if #segs == 0 then
        return nil, "empty archive segments"
    end
    return table.concat(segs, "/"), nil
end

local function u16le(s, i)
    local b1, b2 = s:byte(i, i + 1)
    return b1 + b2 * 256
end

local function u32le(s, i)
    local b1, b2, b3, b4 = s:byte(i, i + 3)
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

-- Inspect ZIP central directory before extraction (catches symlinks, path traversal & zip bombs).
function ZipSafeInstall.inspectZipCentralDirectory(zip_path, opts)
    local o = type(opts) == "table" and opts or {}
    local max_single = tonumber(o.max_single_file_bytes) or ZipSafeInstall.MAX_SINGLE_FILE_BYTES
    local max_total = tonumber(o.max_total_bytes) or ZipSafeInstall.MAX_TOTAL_EXTRACT_BYTES
    local max_entries = tonumber(o.max_entries) or ZipSafeInstall.MAX_ARCHIVE_ENTRIES

    local fh, open_err = io.open(zip_path, "rb")
    if not fh then
        return nil, "cannot open zip: " .. tostring(open_err)
    end
    local fsize = fh:seek("end") or 0
    if fsize < 22 then
        fh:close()
        return nil, "truncated zip archive"
    end
    local tail_len = math.min(fsize, 65557)
    fh:seek("set", fsize - tail_len)
    local tail = fh:read(tail_len) or ""
    local eocd_pos = nil
    for i = #tail - 21, 1, -1 do
        if tail:sub(i, i + 3) == "PK\5\6" then
            local cmt_len = u16le(tail, i + 20)
            if (i + 21 + cmt_len) == #tail then
                eocd_pos = i
                break
            end
        end
    end
    if not eocd_pos then
        fh:close()
        return nil, "invalid zip: EOCD not found"
    end
    local entry_count = u16le(tail, eocd_pos + 10)
    local cd_size = u32le(tail, eocd_pos + 12)
    local cd_offset = u32le(tail, eocd_pos + 16)
    if entry_count == 0 or entry_count > max_entries then
        fh:close()
        return nil, "zip entry count out of bounds"
    end
    if cd_offset + cd_size > fsize or cd_size > 2 * 1024 * 1024 then
        fh:close()
        return nil, "invalid zip central directory bounds"
    end
    fh:seek("set", cd_offset)
    local cd = fh:read(cd_size)
    fh:close()
    if not cd or #cd ~= cd_size then
        return nil, "truncated zip central directory"
    end

    local pos = 1
    local entries = {}
    local total_uncomp = 0
    local seen = {}
    for idx = 1, entry_count do
        if pos + 45 > #cd or cd:sub(pos, pos + 3) ~= "PK\1\2" then
            return nil, "corrupt zip central directory header"
        end
        local uncomp_size = u32le(cd, pos + 24)
        local name_len = u16le(cd, pos + 28)
        local extra_len = u16le(cd, pos + 30)
        local comment_len = u16le(cd, pos + 32)
        local ext_attr = u32le(cd, pos + 38)
        local entry_end = pos + 45 + name_len + extra_len + comment_len
        if entry_end > #cd then
            return nil, "truncated zip central directory entry"
        end
        local raw_name = cd:sub(pos + 46, pos + 45 + name_len)
        pos = entry_end + 1

        local unix_mode = bit.rshift(ext_attr, 16)
        local ftype = bit.band(unix_mode, 0xF000)
        if ftype == 0xA000 then
            return nil, "symlink entry forbidden in zip: " .. tostring(raw_name)
        end
        if ftype ~= 0 and ftype ~= 0x8000 and ftype ~= 0x4000 then
            return nil, "unsupported special file entry in zip: " .. tostring(raw_name)
        end
        local is_dir = (raw_name:sub(-1) == "/") or (ftype == 0x4000)
        local norm_path, path_err = ZipSafeInstall.validateArchiveEntryPath(raw_name)
        if not norm_path then
            return nil, path_err
        end
        if seen[norm_path] then
            return nil, "duplicate archive entry: " .. norm_path
        end
        seen[norm_path] = true
        if not is_dir then
            if uncomp_size > max_single then
                return nil, "archive entry exceeds max file size: " .. norm_path
            end
            total_uncomp = total_uncomp + uncomp_size
            if total_uncomp > max_total then
                return nil, "archive total uncompressed size exceeds limit"
            end
        end
        entries[idx] = { path = norm_path, raw_name = raw_name, is_dir = is_dir, size = uncomp_size }
    end
    return entries, nil
end

local function resolveRelativeTargetPath(norm_path)
    if norm_path == "mangaalpha.koplugin" then
        return ""
    end
    if norm_path:sub(1, 20) == "mangaalpha.koplugin/" then
        return norm_path:sub(21)
    end
    return nil
end

local function verifyExtractedTree(staging_dir, lfs_mod, max_single, max_total)
    local stat_fn = lfs_mod.symlinkattributes or lfs_mod.attributes
    local total_bytes = 0
    local function walk(cur)
        for entry in lfs_mod.dir(cur) do
            if entry ~= "." and entry ~= ".." then
                local full = cur .. "/" .. entry
                local attr = stat_fn(full)
                if not attr then
                    return false, "unreadable extracted entry"
                end
                if attr.mode == "link" then
                    return false, "symlink detected after extraction"
                elseif attr.mode == "directory" then
                    local ok_d, err_d = walk(full)
                    if not ok_d then return false, err_d end
                elseif attr.mode == "file" then
                    local sz = tonumber(attr.size) or 0
                    if sz > max_single then
                        return false, "extracted file exceeds max size"
                    end
                    total_bytes = total_bytes + sz
                    if total_bytes > max_total then
                        return false, "extracted total bytes exceeds limit"
                    end
                else
                    return false, "unsupported extracted file mode: " .. tostring(attr.mode)
                end
            end
        end
        return true, nil
    end
    local ok_w, err_w = walk(staging_dir)
    if not ok_w then return false, err_w end
    local meta_attr = stat_fn(staging_dir .. "/_meta.lua")
    local main_attr = stat_fn(staging_dir .. "/main.lua")
    if not meta_attr or meta_attr.mode ~= "file" or (meta_attr.size or 0) <= 0 then
        return false, "extracted package missing _meta.lua"
    end
    if not main_attr or main_attr.mode ~= "file" or (main_attr.size or 0) <= 0 then
        return false, "extracted package missing main.lua"
    end
    return true, nil
end

local function extractWithFfiArchiver(archiver_mod, zip_path, staging_dir, lfs_mod, max_single, max_total)
    local reader = archiver_mod.Reader:new()
    if not reader:open(zip_path) then
        pcall(reader.close, reader)
        return false, "archiver open failed: " .. tostring(reader.err)
    end
    local ok_run, run_err = pcall(function()
        local total = 0
        for entry in reader:iterate() do
            if entry.mode == "link" then
                error("symlink entry forbidden in archive")
            end
            if entry.mode ~= "file" and entry.mode ~= "directory" then
                error("unsupported entry type in archive: " .. tostring(entry.mode))
            end
            local norm_path, p_err = ZipSafeInstall.validateArchiveEntryPath(entry.path)
            if not norm_path then
                error(p_err)
            end
            local rel = resolveRelativeTargetPath(norm_path)
            if rel == nil then
                error("entry outside mangaalpha.koplugin root: " .. norm_path)
            end
            if rel ~= "" then
                local dest = staging_dir .. "/" .. rel
                if entry.mode == "directory" then
                    local ok_d, err_d = ZipSafeInstall.mkdirRecursive(dest, lfs_mod)
                    if not ok_d then error(err_d) end
                else
                    local sz = tonumber(entry.size) or 0
                    if sz > max_single then error("archive entry exceeds max file size") end
                    total = total + sz
                    if total > max_total then error("archive total uncompressed size exceeds limit") end
                    local ok_p, err_p = ZipSafeInstall.mkdirRecursive(parentDir(dest), lfs_mod)
                    if not ok_p then error(err_p) end
                    local ok_ex, err_ex = reader:extractToPath(entry.index, dest)
                    if not ok_ex then
                        error("extract failed: " .. tostring(err_ex or reader.err))
                    end
                end
            end
        end
    end)
    pcall(reader.close, reader)
    if not ok_run then
        return false, tostring(run_err)
    end
    return true, nil
end

local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function extractWithUnzipFallback(zip_path, staging_dir, lfs_mod)
    local tmp_unpack = staging_dir .. ".unpack"
    ZipSafeInstall.removeTree(tmp_unpack, lfs_mod)
    local ok_mk, err_mk = ZipSafeInstall.mkdirRecursive(tmp_unpack, lfs_mod)
    if not ok_mk then
        return false, err_mk
    end
    local cmd = "unzip -q -o " .. shellQuote(zip_path) .. " -d " .. shellQuote(tmp_unpack)
    local rc = os.execute(cmd)
    if rc ~= 0 and rc ~= true then
        ZipSafeInstall.removeTree(tmp_unpack, lfs_mod)
        return false, "unzip fallback failed"
    end
    local inner = tmp_unpack .. "/mangaalpha.koplugin"
    local stat_fn = lfs_mod.symlinkattributes or lfs_mod.attributes
    local inner_attr = stat_fn(inner)
    if not inner_attr or inner_attr.mode ~= "directory" then
        ZipSafeInstall.removeTree(tmp_unpack, lfs_mod)
        return false, "zip missing mangaalpha.koplugin root directory"
    end
    ZipSafeInstall.removeTree(staging_dir, lfs_mod)
    local ok_ren, err_ren = os.rename(inner, staging_dir)
    ZipSafeInstall.removeTree(tmp_unpack, lfs_mod)
    if not ok_ren then
        return false, "failed to move unpacked plugin dir: " .. tostring(err_ren)
    end
    return true, nil
end

function ZipSafeInstall.extractZipSafe(zip_path, staging_dir, opts)
    local o = type(opts) == "table" and opts or {}
    local lfs_mod = getLfs(o)
    if not lfs_mod then
        return false, "lfs_unavailable"
    end
    local max_single = tonumber(o.max_single_file_bytes) or ZipSafeInstall.MAX_SINGLE_FILE_BYTES
    local max_total = tonumber(o.max_total_bytes) or ZipSafeInstall.MAX_TOTAL_EXTRACT_BYTES

    local entries, cd_err = ZipSafeInstall.inspectZipCentralDirectory(zip_path, o)
    if not entries then
        return false, cd_err
    end
    for i = 1, #entries do
        if resolveRelativeTargetPath(entries[i].path) == nil then
            return false, "archive entry outside mangaalpha.koplugin/: " .. entries[i].path
        end
    end

    ZipSafeInstall.removeTree(staging_dir, lfs_mod)
    local ok_mk, err_mk = ZipSafeInstall.mkdirRecursive(staging_dir, lfs_mod)
    if not ok_mk then
        return false, err_mk
    end

    local archiver = o.archiver
    if archiver == nil then
        local ok_a, mod_a = pcall(require, "ffi/archiver")
        if ok_a and type(mod_a) == "table" and type(mod_a.Reader) == "table" then
            archiver = mod_a
        end
    end

    local ok_ex, err_ex
    if type(archiver) == "table" and type(archiver.Reader) == "table" then
        ok_ex, err_ex = extractWithFfiArchiver(archiver, zip_path, staging_dir, lfs_mod, max_single, max_total)
    elseif type(o.custom_extractor) == "function" then
        ok_ex, err_ex = o.custom_extractor(zip_path, staging_dir)
    else
        ok_ex, err_ex = extractWithUnzipFallback(zip_path, staging_dir, lfs_mod)
    end
    if not ok_ex then
        ZipSafeInstall.removeTree(staging_dir, lfs_mod)
        return false, err_ex
    end

    local ok_chk, err_chk = verifyExtractedTree(staging_dir, lfs_mod, max_single, max_total)
    if not ok_chk then
        ZipSafeInstall.removeTree(staging_dir, lfs_mod)
        return false, err_chk
    end
    return true, nil
end

-- FAT32-safe atomic directory swap with automatic rollback to `.bak` on any failure.
function ZipSafeInstall.swapPluginDir(plugin_dir, staging_dir, opts)
    local o = type(opts) == "table" and opts or {}
    local lfs_mod = getLfs(o)
    if not lfs_mod then
        return false, "lfs_unavailable"
    end
    local clean_plugin = trimTrailingSlash(plugin_dir)
    local clean_staging = trimTrailingSlash(staging_dir)
    if clean_plugin == "" or clean_plugin == "/" or clean_staging == "" then
        return false, "invalid plugin_dir or staging_dir"
    end
    local stat_fn = lfs_mod.symlinkattributes or lfs_mod.attributes
    local p_attr = stat_fn(clean_plugin)
    local s_attr = stat_fn(clean_staging)
    if not p_attr or p_attr.mode ~= "directory" then
        return false, "plugin_dir does not exist"
    end
    if not s_attr or s_attr.mode ~= "directory" then
        return false, "staging_dir does not exist"
    end
    local m_attr = stat_fn(clean_staging .. "/_meta.lua")
    local n_attr = stat_fn(clean_staging .. "/main.lua")
    if not m_attr or m_attr.mode ~= "file" or not n_attr or n_attr.mode ~= "file" then
        return false, "staging_dir incomplete (missing _meta.lua or main.lua)"
    end

    local parent = parentDir(clean_plugin)
    local bak_dir = parent .. "/.mangaalpha.koplugin.bak"
    local rename_fn = type(o.rename_fn) == "function" and o.rename_fn or os.rename

    ZipSafeInstall.removeTree(bak_dir, lfs_mod)

    local ok_bak, err_bak = rename_fn(clean_plugin, bak_dir)
    if not ok_bak then
        return false, "backup rename failed: " .. tostring(err_bak)
    end

    local ok_promote, err_promote = rename_fn(clean_staging, clean_plugin)
    if not ok_promote then
        local ok_rb, err_rb = rename_fn(bak_dir, clean_plugin)
        if not ok_rb then
            return false, "promote failed (" .. tostring(err_promote) .. ") and rollback failed: " .. tostring(err_rb)
        end
        return false, "promote failed (rolled back safely): " .. tostring(err_promote)
    end

    local ffi_util = o.ffi_util
    if ffi_util == nil then
        local ok_fu, fu = pcall(require, "ffi/util")
        if ok_fu and type(fu) == "table" then
            ffi_util = fu
        end
    end
    if type(ffi_util) == "table" and type(ffi_util.fsyncDirectory) == "function" then
        pcall(ffi_util.fsyncDirectory, parent)
    end
    ZipSafeInstall.removeTree(bak_dir, lfs_mod)
    return true, nil
end

return ZipSafeInstall
