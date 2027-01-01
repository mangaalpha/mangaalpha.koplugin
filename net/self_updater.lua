--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Built-in user-initiated plugin self-updater with fail-closed cryptographic
verification and FAT32-safe rollback directory swap:
- Multi-source release discovery (dl.malpha.cc -> malpha.cc -> GitHub Releases)
  using net/http_transport.lua (honors off/auto/always proxy config, zero
  background polling, never leaks server API key or forbidden CSRF headers);
- Strict SemVer upgrade-only comparison (rejects prerelease/draft/downgrade);
- Streaming 64 KiB disk download (< 2 MiB RAM peak) + offline Ed25519
  `SHA256SUMS.sig` & streaming `SHA-256` verification with GitHub fallback;
- Delegates Zip-slip/symlink/zip-bomb extraction & FAT32 `.bak` rollback swap
  to `net/zip_safe_install.lua`.
--]]--

-- INVARIANT(§1.1, §1.3, §1.4, §1.5, §1.6)

local HttpTransport = require("net.http_transport")
local ProxyTunnel = require("net.proxy_tunnel")
local ReleaseCrypto = require("net.release_crypto")
local ZipSafeInstall = require("net.zip_safe_install")
local ApiClient = require("api_client")

local SelfUpdater = {}

SelfUpdater.DEFAULT_SOURCES = {
    { name = "dl.malpha.cc", url = "https://dl.malpha.cc/koplugin/latest.json", kind = "dl_mirror" },
    { name = "malpha.cc", url = "https://malpha.cc/releases/latest.json", kind = "site_manifest" },
    {
        name = "github",
        url = "https://api.github.com/repos/mangaalpha/mangaalpha.koplugin/releases/latest",
        kind = "github_api",
    },
}

SelfUpdater.GITHUB_RELEASE_BASE = "https://github.com/mangaalpha/mangaalpha.koplugin/releases/download"
SelfUpdater.DEFAULT_ASSET_NAME = "mangaalpha.koplugin.zip"
SelfUpdater.MAX_REDIRECTS = 5
SelfUpdater.MAX_SINGLE_FILE_BYTES = ZipSafeInstall.MAX_SINGLE_FILE_BYTES
SelfUpdater.MAX_TOTAL_EXTRACT_BYTES = ZipSafeInstall.MAX_TOTAL_EXTRACT_BYTES
SelfUpdater.MAX_ARCHIVE_ENTRIES = ZipSafeInstall.MAX_ARCHIVE_ENTRIES
SelfUpdater.PROGRESS_THROTTLE_SEC = 0.10

-- Re-export safe archive / rollback swap helpers for single-entry callers & tests.
SelfUpdater.validateArchiveEntryPath = ZipSafeInstall.validateArchiveEntryPath
SelfUpdater.inspectZipCentralDirectory = ZipSafeInstall.inspectZipCentralDirectory
SelfUpdater.extractZipSafe = ZipSafeInstall.extractZipSafe
SelfUpdater.swapPluginDir = ZipSafeInstall.swapPluginDir

local REDIRECT_CODES = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function redactErr(msg, proxy_cfg)
    local s = HttpTransport.redactUrl(tostring(msg or "unknown error"))
    return ProxyTunnel.redactProxyText(s, proxy_cfg)
end

local function isHttpsUrl(url)
    return type(url) == "string" and url:match("^[Hh][Tt][Tt][Pp][Ss]://[^%s]+$") ~= nil
end

local function isAllowedUrl(url, allow_http)
    if isHttpsUrl(url) then
        return true
    end
    if allow_http == true and type(url) == "string" and url:match("^[Hh][Tt][Tt][Pp]://[^%s]+$") ~= nil then
        return true
    end
    return false
end

-- ============================================================================
-- Strict Stable SemVer Comparison & Local Version Reader
-- ============================================================================

function SelfUpdater.parseSemVer(raw)
    if type(raw) ~= "string" then
        return nil, "invalid version"
    end
    local s = trim(raw)
    local maj, min, pat = s:match("^v?(%d+)%.(%d+)%.(%d+)$")
    if not maj then
        return nil, "version must be strict stable MAJOR.MINOR.PATCH"
    end
    if (#maj > 1 and maj:sub(1, 1) == "0")
        or (#min > 1 and min:sub(1, 1) == "0")
        or (#pat > 1 and pat:sub(1, 1) == "0") then
        return nil, "version has leading zeros"
    end
    local n1, n2, n3 = tonumber(maj), tonumber(min), tonumber(pat)
    return {
        major = n1,
        minor = n2,
        patch = n3,
        version = string.format("%d.%d.%d", n1, n2, n3),
        tag = string.format("v%d.%d.%d", n1, n2, n3),
    }, nil
end

function SelfUpdater.compareVersions(a, b)
    local va, ea = SelfUpdater.parseSemVer(a)
    if not va then return nil, ea end
    local vb, eb = SelfUpdater.parseSemVer(b)
    if not vb then return nil, eb end
    if va.major ~= vb.major then return (va.major > vb.major) and 1 or -1 end
    if va.minor ~= vb.minor then return (va.minor > vb.minor) and 1 or -1 end
    if va.patch ~= vb.patch then return (va.patch > vb.patch) and 1 or -1 end
    return 0
end

function SelfUpdater.getCurrentVersion(opts)
    if type(opts) == "table" and type(opts.current_version) == "string" and opts.current_version ~= "" then
        return trim(opts.current_version):gsub("^v", "")
    end
    if type(opts) == "table" and type(opts.plugin_dir) == "string" and opts.plugin_dir ~= "" then
        local meta_path = ZipSafeInstall.trimTrailingSlash(opts.plugin_dir) .. "/_meta.lua"
        local fh = io.open(meta_path, "rb")
        if fh then
            local src = fh:read("*a")
            fh:close()
            local ver = type(src) == "string" and src:match('version%s*=%s*["\']([^"\']+)["\']') or nil
            if type(ver) == "string" and ver ~= "" then
                return ver
            end
        end
    end
    local ok_m, meta = pcall(require, "_meta")
    if ok_m and type(meta) == "table" and type(meta.version) == "string" and meta.version ~= "" then
        return meta.version
    end
    return "0.0.0"
end

-- ============================================================================
-- Proxy-Aware, Redirect-Safe HTTP Helper (Zero Private Credential Leakage)
-- ============================================================================

local function buildProxyParam(opts)
    local src = type(opts) == "table" and (opts.proxy_config or opts.auth) or nil
    if type(src) ~= "table" then
        return "off", nil
    end
    local mode = src.proxy_mode or "off"
    if mode ~= "off" and mode ~= "auto" and mode ~= "always" then
        mode = "off"
    end
    local url = trim(src.proxy_url)
    if url == "" then
        return mode, nil
    end
    return mode, {
        proxy_url = url,
        proxy_username = src.proxy_username,
        proxy_password = src.proxy_password,
    }
end

local function resolveRedirectUrl(base_url, location)
    local loc = trim(location)
    if loc == "" then return nil end
    if loc:match("^[A-Za-z][A-Za-z0-9+.-]*://") then
        return loc
    end
    if loc:sub(1, 2) == "//" then
        local scheme = base_url:match("^([A-Za-z][A-Za-z0-9+.-]*):") or "https"
        return scheme .. ":" .. loc
    end
    local origin = base_url:match("^([A-Za-z][A-Za-z0-9+.-]*://[^/?#]+)")
    if not origin then return nil end
    if loc:sub(1, 1) == "/" then
        return origin .. loc
    end
    local dir_part = base_url:match("^([A-Za-z][A-Za-z0-9+.-]*://[^?#]*/)") or (origin .. "/")
    return dir_part .. loc
end

local function performSingleHttpWithRedirects(url, req_base, opts, use_proxy_tbl)
    local allow_http = type(opts) == "table" and opts._allow_http == true
    local transport_fn = (type(opts) == "table" and type(opts.http_request) == "function")
        and opts.http_request or HttpTransport.requestSync
    local cur_url = url
    local max_hops = SelfUpdater.MAX_REDIRECTS

    for hop = 0, max_hops do
        if not isAllowedUrl(cur_url, allow_http) then
            return { ok = false, status = nil, headers = {}, error = "non-https update URL rejected" }
        end
        local req = {
            url = cur_url,
            method = "GET",
            headers = {
                ["Accept"] = req_base.accept or "*/*",
                ["User-Agent"] = "MangaAlpha-KOReader-Plugin/" .. SelfUpdater.getCurrentVersion(opts),
            },
            block_timeout = req_base.block_timeout or 8,
            total_timeout = req_base.total_timeout or 30,
            insecure_tls = false,
            sink_path = req_base.sink_path,
            max_response_bytes = req_base.sink_path == nil
                and (req_base.max_response_bytes or ReleaseCrypto.MAX_MANIFEST_BYTES)
                or nil,
            on_progress = req_base.on_progress,
            proxy = use_proxy_tbl,
        }
        local res = transport_fn(req)
        if type(res) ~= "table" then
            return { ok = false, status = nil, headers = {}, error = "invalid transport response" }
        end
        if REDIRECT_CODES[res.status] then
            local loc = HttpTransport.Util.getHeaderCI(res.headers, "location")
            local next_url = resolveRedirectUrl(cur_url, loc)
            if not next_url or hop >= max_hops then
                return { ok = false, status = res.status, headers = res.headers, error = "invalid or excessive redirect" }
            end
            if not isAllowedUrl(next_url, allow_http) then
                return { ok = false, status = res.status, headers = res.headers, error = "redirect to non-https rejected" }
            end
            cur_url = next_url
        else
            return res
        end
    end
    return { ok = false, status = nil, headers = {}, error = "too many redirects" }
end

function SelfUpdater._httpGet(url, req_base, opts)
    local mode, proxy_tbl = buildProxyParam(opts)
    if mode == "always" and proxy_tbl ~= nil then
        local res = performSingleHttpWithRedirects(url, req_base, opts, proxy_tbl)
        res.via_proxy = true
        return res
    end
    local direct_res = performSingleHttpWithRedirects(url, req_base, opts, nil)
    direct_res.via_proxy = false
    if direct_res.ok == true then
        return direct_res
    end
    if mode == "auto" and proxy_tbl ~= nil then
        local st = tonumber(direct_res.status)
        if st == nil or st >= 500 or st == 429 or st == 403 then
            local proxy_res = performSingleHttpWithRedirects(url, req_base, opts, proxy_tbl)
            proxy_res.via_proxy = true
            return proxy_res
        end
    end
    return direct_res
end

-- ============================================================================
-- Multi-Source Release Discovery & Manifest Parsing
-- ============================================================================

local function decodeJsonSafe(body)
    if type(body) ~= "string" or body == "" then
        return nil, "empty json body"
    end
    local ok_r, rj = pcall(require, "rapidjson")
    if ok_r and type(rj) == "table" and type(rj.decode) == "function" then
        local ok_d, val = pcall(rj.decode, body)
        if ok_d and type(val) == "table" then
            return val, nil
        end
    end
    local ok_b, val_b, err_b = pcall(ApiClient._builtinJson.decode, body)
    if ok_b and type(val_b) == "table" then
        return val_b, nil
    end
    return nil, tostring(err_b or "invalid json")
end

local function buildGithubFallbackMirror(tag, asset_name)
    local fname = asset_name or SelfUpdater.DEFAULT_ASSET_NAME
    local base = SelfUpdater.GITHUB_RELEASE_BASE .. "/" .. tag
    return {
        name = "github",
        asset_name = fname,
        zip_url = base .. "/" .. fname,
        sha256sums_url = base .. "/SHA256SUMS",
        sig_url = base .. "/SHA256SUMS.sig",
    }
end

local function parseDiscoveryPayload(source, data, allow_http)
    if type(data) ~= "table" then
        return nil, "manifest is not a JSON object"
    end
    local node = data
    if source.kind == "site_manifest" then
        if type(data.koplugin) == "table" then
            node = data.koplugin
        else
            local repo_str = tostring(data.repo or "")
            local target_str = tostring(data.target or "")
            local html_str = string.lower(tostring(data.htmlUrl or data.html_url or ""))
            local is_ko = ReleaseCrypto.ALLOWED_KOPLUGIN_REPOS[repo_str] == true
                or target_str == "koplugin"
                or html_str:find("mangaalpha.koplugin", 1, true) ~= nil
            if not is_ko then
                return nil, "manifest does not belong to mangaalpha.koplugin"
            end
        end
    elseif source.kind == "dl_mirror" then
        if type(data.repo) == "string" and data.repo ~= ""
            and not ReleaseCrypto.ALLOWED_KOPLUGIN_REPOS[data.repo] then
            return nil, "disallowed repo in dl mirror manifest"
        end
        if type(data.target) == "string" and data.target ~= "" and data.target ~= "koplugin" then
            return nil, "unexpected target in dl mirror manifest"
        end
    elseif source.kind == "github_api" then
        if data.draft == true or data.prerelease == true then
            return nil, "skipping draft or prerelease"
        end
    end

    local raw_tag = node.tag or node.tag_name or node.tagName or node.version
    local sv, sv_err = SelfUpdater.parseSemVer(raw_tag)
    if not sv then
        return nil, sv_err or "missing valid semver tag"
    end

    local mirrors = {}
    local asset_name = SelfUpdater.DEFAULT_ASSET_NAME
    local primary_zip, primary_sums, primary_sig = nil, nil, nil

    if type(node.assets) == "table" then
        if #node.assets > 0 then
            for i = 1, #node.assets do
                local a = node.assets[i]
                if type(a) == "table" and type(a.name) == "string" and type(a.browser_download_url) == "string" then
                    if a.name == SelfUpdater.DEFAULT_ASSET_NAME then
                        primary_zip = a.browser_download_url
                        asset_name = a.name
                    elseif a.name == ("mangaalpha.koplugin-" .. sv.tag .. ".zip") and not primary_zip then
                        primary_zip = a.browser_download_url
                        asset_name = a.name
                    elseif a.name == "SHA256SUMS" then
                        primary_sums = a.browser_download_url
                    elseif a.name == "SHA256SUMS.sig" then
                        primary_sig = a.browser_download_url
                    end
                end
            end
        else
            local picked = node.assets[SelfUpdater.DEFAULT_ASSET_NAME]
            if type(picked) == "table" and type(picked.url) == "string" then
                primary_zip = picked.url
                asset_name = SelfUpdater.DEFAULT_ASSET_NAME
            else
                local alt_name = "mangaalpha.koplugin-" .. sv.tag .. ".zip"
                local alt = node.assets[alt_name]
                if type(alt) == "table" and type(alt.url) == "string" then
                    primary_zip = alt.url
                    asset_name = alt_name
                end
            end
            primary_sums = node.sha256sumsUrl or node.sha256sums_url
            primary_sig = node.signatureUrl or node.signature_url
        end
    end

    if isAllowedUrl(primary_zip, allow_http)
        and isAllowedUrl(primary_sums, allow_http)
        and isAllowedUrl(primary_sig, allow_http) then
        mirrors[#mirrors + 1] = {
            name = source.name,
            asset_name = asset_name,
            zip_url = primary_zip,
            sha256sums_url = primary_sums,
            sig_url = primary_sig,
        }
    end
    if source.kind ~= "github_api" or #mirrors == 0 then
        mirrors[#mirrors + 1] = buildGithubFallbackMirror(sv.tag, asset_name)
    end

    return {
        tag = sv.tag,
        version = sv.version,
        source = source.name,
        published_at = tostring(node.publishedAt or node.published_at or ""),
        release_notes = tostring(node.body or node.notes or node.releaseNotes or ""),
        html_url = tostring(node.htmlUrl or node.html_url or ""),
        mirrors = mirrors,
    }, nil
end

function SelfUpdater.checkForUpdate(opts)
    local o = type(opts) == "table" and opts or {}
    local cur_ver = SelfUpdater.getCurrentVersion(o)
    local sources = type(o.sources) == "table" and o.sources or SelfUpdater.DEFAULT_SOURCES
    local allow_http = o._allow_http == true
    local errors = {}

    for i = 1, #sources do
        local src = sources[i]
        local res = SelfUpdater._httpGet(src.url, {
            accept = "application/json",
            block_timeout = o.block_timeout or 8,
            total_timeout = o.total_timeout or 15,
        }, o)
        if res.ok and type(res.body) == "string" and #res.body > 0 then
            local data, jerr = decodeJsonSafe(res.body)
            if data then
                local parsed, perr = parseDiscoveryPayload(src, data, allow_http)
                if parsed then
                    local cmp, cerr = SelfUpdater.compareVersions(parsed.version, cur_ver)
                    if cmp ~= nil then
                        parsed.ok = true
                        parsed.current_version = cur_ver
                        parsed.latest_version = parsed.version
                        parsed.update_available = (cmp > 0)
                        parsed.via_proxy = res.via_proxy == true
                        return parsed, nil
                    end
                    errors[#errors + 1] = src.name .. ": " .. tostring(cerr)
                else
                    errors[#errors + 1] = src.name .. ": " .. tostring(perr)
                end
            else
                errors[#errors + 1] = src.name .. ": " .. tostring(jerr)
            end
        else
            errors[#errors + 1] = src.name .. ": " .. redactErr(res.error or ("HTTP " .. tostring(res.status)), o.proxy_config or o.auth)
        end
    end

    local summary = table.concat(errors, "; ")
    return {
        ok = false,
        current_version = cur_ver,
        update_available = false,
        error = summary ~= "" and summary or "all update sources failed",
    }, summary
end

-- ============================================================================
-- Streaming Download + Offline Ed25519 & SHA-256 Verification + Orchestrator
-- ============================================================================

local function makeThrottledProgress(on_progress, stage, clock_fn)
    if type(on_progress) ~= "function" then
        return nil
    end
    local clk = type(clock_fn) == "function" and clock_fn or HttpTransport.Util.defaultClock()
    local last_t = nil
    local last_loaded = -1
    return function(loaded, total, force)
        local now = clk()
        local is_done = (force == true) or (total ~= nil and loaded >= total)
        if last_t == nil or is_done or (now - last_t) >= SelfUpdater.PROGRESS_THROTTLE_SEC then
            if loaded ~= last_loaded or is_done then
                last_t = now
                last_loaded = loaded
                pcall(on_progress, { stage = stage, loaded = loaded, total = total })
            end
        end
    end
end

local function fetchAndVerifyFromMirror(mirror, tag, dl_dir, opts, on_progress)
    local sums_res = SelfUpdater._httpGet(mirror.sha256sums_url, {
        accept = "text/plain",
        block_timeout = opts.block_timeout or 8,
        total_timeout = opts.total_timeout or 20,
    }, opts)
    if not sums_res.ok or type(sums_res.body) ~= "string" or #sums_res.body == 0 then
        return nil, "failed to download SHA256SUMS: " .. redactErr(sums_res.error, opts.proxy_config or opts.auth)
    end

    local sig_res = SelfUpdater._httpGet(mirror.sig_url, {
        accept = "text/plain",
        block_timeout = opts.block_timeout or 8,
        total_timeout = opts.total_timeout or 20,
    }, opts)
    if not sig_res.ok or type(sig_res.body) ~= "string" or #sig_res.body == 0 then
        return nil, "failed to download SHA256SUMS.sig: " .. redactErr(sig_res.error, opts.proxy_config or opts.auth)
    end

    local verified, ver_err = ReleaseCrypto.verifyReleaseManifest(sums_res.body, sig_res.body, tag, opts.crypto_opts)
    if not verified then
        return nil, "signature verification failed: " .. tostring(ver_err)
    end

    local asset_name = mirror.asset_name or SelfUpdater.DEFAULT_ASSET_NAME
    local expected_sha = verified.entries[asset_name]
        or verified.entries[SelfUpdater.DEFAULT_ASSET_NAME]
        or verified.entries["mangaalpha.koplugin-" .. tag .. ".zip"]
    if type(expected_sha) ~= "string" or #expected_sha ~= 64 then
        return nil, "verified SHA256SUMS missing entry for " .. tostring(asset_name)
    end

    local zip_path = ZipSafeInstall.trimTrailingSlash(dl_dir) .. "/" .. SelfUpdater.DEFAULT_ASSET_NAME
    pcall(os.remove, zip_path)
    pcall(os.remove, zip_path .. ".part")

    local prog_cb = makeThrottledProgress(on_progress, "downloading", opts._clock)
    local dl_res = SelfUpdater._httpGet(mirror.zip_url, {
        accept = "application/zip, application/octet-stream",
        block_timeout = opts.block_timeout or 10,
        total_timeout = opts.download_timeout or 120,
        sink_path = zip_path,
        on_progress = prog_cb,
    }, opts)
    if not dl_res.ok then
        pcall(os.remove, zip_path)
        pcall(os.remove, zip_path .. ".part")
        return nil, "zip download failed: " .. redactErr(dl_res.error, opts.proxy_config or opts.auth)
    end

    if type(on_progress) == "function" then
        pcall(on_progress, { stage = "verifying", loaded = dl_res.bytes_written or 0, total = dl_res.bytes_written })
    end
    local actual_sha, sha_err = ReleaseCrypto.sha256File(zip_path, opts.crypto_opts)
    if not actual_sha then
        pcall(os.remove, zip_path)
        return nil, "zip sha256 compute failed: " .. tostring(sha_err)
    end
    if actual_sha ~= expected_sha then
        pcall(os.remove, zip_path)
        return nil, "zip sha256 mismatch"
    end

    return {
        zip_path = zip_path,
        sha256 = actual_sha,
        mirror = mirror.name,
        backend = verified.backend,
        envelope = verified.envelope,
    }, nil
end

function SelfUpdater.downloadAndVerify(release_info, opts, on_progress)
    local o = type(opts) == "table" and opts or {}
    if type(release_info) ~= "table" or type(release_info.tag) ~= "string" then
        return nil, "missing release info"
    end
    local mirrors = type(release_info.mirrors) == "table" and release_info.mirrors or {}
    if #mirrors == 0 then
        mirrors = { buildGithubFallbackMirror(release_info.tag, SelfUpdater.DEFAULT_ASSET_NAME) }
    end
    local lfs_mod = ZipSafeInstall.getLfs(o)
    local dl_dir = o.dl_dir
    if type(dl_dir) ~= "string" or dl_dir == "" then
        if type(o.plugin_dir) ~= "string" or o.plugin_dir == "" then
            return nil, "missing plugin_dir"
        end
        dl_dir = ZipSafeInstall.parentDir(o.plugin_dir) .. "/.mangaalpha.koplugin.tmp_dl"
    end
    local ok_mk, err_mk = ZipSafeInstall.mkdirRecursive(dl_dir, lfs_mod)
    if not ok_mk then
        return nil, "failed to create download dir: " .. tostring(err_mk)
    end

    local errors = {}
    for i = 1, #mirrors do
        local res, err = fetchAndVerifyFromMirror(mirrors[i], release_info.tag, dl_dir, o, on_progress)
        if res then
            return res, nil
        end
        errors[#errors + 1] = tostring(mirrors[i].name) .. ": " .. tostring(err)
    end
    return nil, table.concat(errors, "; ")
end

function SelfUpdater.performUpdate(release_info, opts, on_progress)
    local o = type(opts) == "table" and opts or {}
    local lfs_mod = ZipSafeInstall.getLfs(o)
    local plugin_dir = ZipSafeInstall.trimTrailingSlash(o.plugin_dir)
    if plugin_dir == "" or plugin_dir == "/" then
        return { ok = false, stage = "init", error = "missing plugin_dir" }
    end
    local parent = ZipSafeInstall.parentDir(plugin_dir)
    local dl_dir = parent .. "/.mangaalpha.koplugin.tmp_dl"
    local staging_dir = parent .. "/.mangaalpha.koplugin.staging"

    local function cleanupTemp()
        ZipSafeInstall.removeTree(dl_dir, lfs_mod)
        ZipSafeInstall.removeTree(staging_dir, lfs_mod)
    end

    local dl_opts = {}
    for k, v in pairs(o) do dl_opts[k] = v end
    dl_opts.dl_dir = dl_dir

    local dl_res, dl_err = SelfUpdater.downloadAndVerify(release_info, dl_opts, on_progress)
    if not dl_res then
        cleanupTemp()
        return { ok = false, stage = "download_verify", error = tostring(dl_err) }
    end

    if type(on_progress) == "function" then
        pcall(on_progress, { stage = "extracting" })
    end
    local ok_ex, err_ex = ZipSafeInstall.extractZipSafe(dl_res.zip_path, staging_dir, o)
    if not ok_ex then
        cleanupTemp()
        return { ok = false, stage = "extract", error = tostring(err_ex) }
    end

    if type(on_progress) == "function" then
        pcall(on_progress, { stage = "installing" })
    end
    local ok_sw, err_sw = ZipSafeInstall.swapPluginDir(plugin_dir, staging_dir, o)
    cleanupTemp()
    if not ok_sw then
        return { ok = false, stage = "swap", error = tostring(err_sw) }
    end

    if type(on_progress) == "function" then
        pcall(on_progress, { stage = "done" })
    end
    return {
        ok = true,
        tag = release_info.tag,
        version = release_info.version,
        mirror = dl_res.mirror,
        backend = dl_res.backend,
        sha256 = dl_res.sha256,
    }
end

return SelfUpdater
