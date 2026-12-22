-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Cross-platform USB / MTP auth key scanner, parser, and atomic import-and-burn.

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Storage = require("storage")

local UsbAuth = {}

-- Compatible with Windows hidden extensions (.txt.txt) and case-sensitive filesystems.
UsbAuth.CANDIDATE_FILENAMES = {
    "mangaalpha.txt",
    "MangaAlpha.txt",
    "MANGAALPHA.TXT",
    "mangaalpha.txt.txt",
    ".mangaalpha.auth",
}

-- Physical USB/MTP export roots. NEVER include Kindle internal /mnt/base-us.
UsbAuth.DEFAULT_EXPORT_ROOTS = {
    "/mnt/onboard",
    "/mnt/sd",
    "/mnt/us",
    "/mnt/ext1",
    "/mnt/ext2",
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

local function joinPath(dir, name)
    if dir == "/" then
        return "/" .. name
    end
    return dir .. "/" .. name
end

local function isForbiddenRoot(path)
    return path == "/mnt/base-us" or path:match("^/mnt/base%-us/") ~= nil
end

local function getDevice(opts)
    if opts and opts.device ~= nil then
        return opts.device or nil
    end
    local ok, dev = pcall(require, "device")
    if ok and type(dev) == "table" then
        return dev
    end
    return nil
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

local function getReaderSettings(opts)
    if opts and opts.reader_settings ~= nil then
        return opts.reader_settings or nil
    end
    if type(G_reader_settings) == "table" then
        return G_reader_settings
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

local function defaultIsDir(path)
    if not lfs then
        return false
    end
    return lfs.attributes(path, "mode") == "directory"
end

local function defaultIsFile(path)
    if not lfs then
        return false
    end
    return lfs.attributes(path, "mode") == "file"
end

function UsbAuth.getCandidateRoots(opts)
    opts = opts or {}
    local is_dir = opts.is_dir or defaultIsDir
    local include_missing = opts.include_missing == true
    local roots = {}
    local seen = {}

    local function pushRoot(dir)
        if type(dir) ~= "string" or dir == "" then
            return
        end
        local norm = trimTrailingSlashes(dir)
        if norm == "" or isForbiddenRoot(norm) or seen[norm] then
            return
        end
        if include_missing or is_dir(norm) then
            seen[norm] = true
            roots[#roots + 1] = norm
        end
    end

    -- 1. Plugin directory (./mangaalpha.txt)
    pushRoot(opts.plugin_dir)

    -- 2. Device.home_dir property (KOReader Device has no :getHomeDir() method)
    local device = getDevice(opts)
    if type(device) == "table" and type(device.home_dir) == "string" then
        pushRoot(device.home_dir)
    end

    -- 3. Physical USB/MTP export roots fallback (never /mnt/base-us)
    local export_roots = UsbAuth.DEFAULT_EXPORT_ROOTS
    if opts.export_roots ~= nil then
        export_roots = opts.export_roots
    end
    if type(export_roots) == "table" then
        for i = 1, #export_roots do
            pushRoot(export_roots[i])
        end
    end

    -- 4. G_reader_settings:readSetting("home_dir") and DataStorage:getFullDataDir()
    local reader_settings = getReaderSettings(opts)
    if type(reader_settings) == "table" and type(reader_settings.readSetting) == "function" then
        local ok_home, home_dir = pcall(reader_settings.readSetting, reader_settings, "home_dir")
        if ok_home and type(home_dir) == "string" then
            pushRoot(home_dir)
        end
    end

    local ds = getDataStorage(opts)
    if type(ds) == "table" and type(ds.getFullDataDir) == "function" then
        local ok_full, full_dir = pcall(ds.getFullDataDir, ds)
        if ok_full and type(full_dir) == "string" then
            pushRoot(full_dir)
        end
    end

    return roots
end

function UsbAuth.parseAuthContent(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil, "empty_content"
    end

    -- Reject UTF-16 LE (0xFF 0xFE) and UTF-16 BE (0xFE 0xFF) BOMs explicitly.
    local prefix2 = raw:sub(1, 2)
    if prefix2 == "\255\254" or prefix2 == "\254\255" then
        return nil, "utf16_unsupported"
    end

    -- Strip UTF-8 BOM (U+FEFF) and common invisible zero-width characters, then normalize CR/LF.
    local cleaned = raw
        :gsub("\239\187\191", "")
        :gsub("\226\128\139", "")
        :gsub("\226\128\140", "")
        :gsub("\226\128\141", "")
        :gsub("\226\129\160", "")
        :gsub("\r\n", "\n")
        :gsub("\r", "\n")

    local lines = {}
    for line in (cleaned .. "\n"):gmatch("([^\n]*)\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
            lines[#lines + 1] = trimmed
        end
    end

    if #lines == 0 then
        return nil, "empty_content"
    end
    if #lines < 2 then
        return nil, "missing_api_key"
    end

    local scheme, rest = lines[1]:match("^(https?)://(%S+)$")
    if not scheme or not rest then
        return nil, "invalid_server_url"
    end
    local server_url = (scheme .. "://" .. rest):gsub("/+$", "")
    if not server_url:match("^https?://[^/%s]+") then
        return nil, "invalid_server_url"
    end

    local api_key = lines[2]
    if not api_key:match("^fk115_%S+$") then
        return nil, "invalid_api_key"
    end

    local insecure_tls = false
    if lines[3] then
        local opt_key, opt_val = lines[3]:lower():match("^([a-z0-9_]+)%s*=%s*(%S+)$")
        if opt_key == "insecure_tls" then
            if opt_val == "1" or opt_val == "true" then
                insecure_tls = true
            elseif opt_val == "0" or opt_val == "false" then
                insecure_tls = false
            end
        end
    end

    return {
        server_url = server_url,
        api_key = api_key,
        insecure_tls = insecure_tls,
    }, nil
end

local function readFileAll(path)
    local f, open_err = io.open(path, "rb")
    if not f then
        return nil, open_err or "open_failed"
    end
    local content = f:read("*a")
    f:close()
    if type(content) ~= "string" then
        return nil, "read_failed"
    end
    return content, nil
end

-- INVARIANT(§1.4): Burn plaintext USB auth file ONLY after Storage.saveAuth atomically succeeds.
function UsbAuth.scanAndImport(opts)
    opts = opts or {}
    local storage = opts.storage or Storage
    local is_file = opts.is_file or defaultIsFile
    local remove_fn = opts.remove_fn or os.remove
    local filenames = opts.filenames or UsbAuth.CANDIDATE_FILENAMES

    local roots
    if type(opts.roots) == "table" then
        roots = {}
        local seen = {}
        for i = 1, #opts.roots do
            local norm = trimTrailingSlashes(opts.roots[i])
            if norm ~= "" and not isForbiddenRoot(norm) and not seen[norm] then
                seen[norm] = true
                roots[#roots + 1] = norm
            end
        end
    else
        roots = UsbAuth.getCandidateRoots(opts)
    end

    local last_error = nil
    local last_source = nil

    for r = 1, #roots do
        local root = roots[r]
        for f = 1, #filenames do
            local full_path = joinPath(root, filenames[f])
            if is_file(full_path) then
                local raw, read_err = readFileAll(full_path)
                if not raw then
                    last_error = read_err
                    last_source = full_path
                else
                    local parsed, parse_err = UsbAuth.parseAuthContent(raw)
                    if not parsed then
                        last_error = parse_err
                        last_source = full_path
                    else
                        local saved, save_err = storage.saveAuth(parsed, opts)
                        if not saved then
                            return {
                                imported = false,
                                auth = parsed,
                                source_path = full_path,
                                removed = false,
                                error = save_err or "save_auth_failed",
                            }
                        end

                        local rm_ok, rm_err = remove_fn(full_path)
                        local removed = rm_ok == true
                        local ffi_util = getFfiUtil(opts)
                        if removed and ffi_util and type(ffi_util.fsyncDirectory) == "function" then
                            pcall(ffi_util.fsyncDirectory, root)
                        end
                        local err_out = nil
                        if not removed then
                            err_out = rm_err or "remove_failed"
                        end
                        return {
                            imported = true,
                            auth = parsed,
                            source_path = full_path,
                            removed = removed,
                            error = err_out,
                        }
                    end
                end
            end
        end
    end

    return {
        imported = false,
        auth = nil,
        source_path = last_source,
        removed = false,
        error = last_error,
    }
end

return UsbAuth
