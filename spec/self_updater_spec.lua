--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Offline unit & integration tests for built-in self-updater (`#39`):
- `net/release_crypto.lua`: production `ma-rel-2026-01` Ed25519 verification on
  both `libcrypto` and `pure_lua` backends, RFC 8032 / Wycheproof strict checks,
  text + JSON envelopes, streaming SHA-256;
- `net/self_updater.lua` & `net/zip_safe_install.lua`: multi-source discovery
  with fallback (dl.malpha.cc -> malpha.cc -> GitHub API), non-koplugin filter,
  strict SemVer upgrade-only check, proxy passthrough (off/auto/always) + secret
  redaction, HTTPS redirect handling, SHA-256 tamper block, partial stream drop
  mirror fallback, Zip-slip/symlink/zip-bomb defense, FAT32 `.bak` rollback swap;
- `ui/updater_dialog.lua` & `SettingsView`: zero background silent pulls, full
  state machine -> `UIManager:askForRestart()`, timer cleanup, English i18n.
--]]--

package.preload["gettext"] = package.preload["gettext"] or function()
    return function(s) return s end
end

local lfs = require("lfs")
local ReleaseCrypto = require("net.release_crypto")
local SelfUpdater = require("net.self_updater")
local UpdaterDialog = require("ui/updater_dialog")
local SettingsView = require("ui/settings_view")
local Storage = require("storage")
local Theme = require("ui/theme")
local ModalSheet = require("ui/modal_sheet")
local I18n = require("ui/i18n")

-- Real production v0.3.1 manifest + Ed25519 signature signed by ma-rel-2026-01.
local REAL_V031_SHA256SUMS = table.concat({
    "c9d5138cb6f3d60a83646a2cd05c816f00c2298d0835b599f857aa2b5aa8efb9  mangaalpha.koplugin.zip",
    "c9d5138cb6f3d60a83646a2cd05c816f00c2298d0835b599f857aa2b5aa8efb9  mangaalpha.koplugin-v0.3.1.zip",
    "",
}, "\n")

local REAL_V031_SIG = table.concat({
    "MA-REL-SIG-V1",
    "KeyID: ma-rel-2026-01",
    "Repo: xJogger/mangaalpha.koplugin",
    "Tag: v0.3.1",
    "File: SHA256SUMS",
    "SHA256: cea402137118fe3696d0620f6cc7b3c50586288e20c7c6a2b61b9a1ce9f944bc",
    "Sig: 480a08154d0bce22a56b3b3d85a729fc1ce5bc4d734f733ad0563e96cf4681e8"
        .. "401d9859f1e22d3817338119226b023aac264640d317e2882689ed5909b43b04",
    "",
}, "\n")

local tmp_seq = 0

local function makeTempDir(prefix)
    tmp_seq = tmp_seq + 1
    local base = os.tmpname()
    os.remove(base)
    local dir = base .. "_" .. (prefix or "updater_spec") .. "_" .. tostring(tmp_seq)
    assert(lfs.mkdir(dir))
    return dir
end

local function removeTree(path)
    local stat_fn = lfs.symlinkattributes or lfs.attributes
    local attr = stat_fn(path)
    if not attr then return end
    if attr.mode ~= "directory" then
        os.remove(path)
        return
    end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            removeTree(path .. "/" .. entry)
        end
    end
    lfs.rmdir(path)
end

local function writeFile(path, content)
    local fh = assert(io.open(path, "wb"))
    assert(fh:write(content))
    fh:close()
end

local function readFile(path)
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local data = fh:read("*a")
    fh:close()
    return data
end

local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function runPython(script)
    local cmd = "python3 -c " .. shellQuote(script)
    local ph = assert(io.popen(cmd, "r"))
    local out = ph:read("*a") or ""
    local ok = ph:close()
    assert(ok == true or ok == 0, "python helper failed: " .. out)
    return out
end

-- Generate an ephemeral Ed25519 keypair + signed MA-REL-SIG-V1 envelope & JSON envelope via openssl.
local function signTestManifest(tmp_dir, repo, tag, key_id, raw_sums)
    local sums_path = tmp_dir .. "/test_sums.txt"
    local pre_path = tmp_dir .. "/test_pre.txt"
    local key_path = tmp_dir .. "/test_ed25519.key"
    local sig_path = tmp_dir .. "/test_sig.bin"
    writeFile(sums_path, raw_sums)
    local sum_hex = ReleaseCrypto.sha256Hex(raw_sums)
    local preimage = string.format(
        "mangaalpha-release-sig-v1\nrepo=%s\ntag=%s\nsha256sums_sha256=%s\n",
        repo, tag, sum_hex
    )
    writeFile(pre_path, preimage)
    local out = runPython(string.format([[
import subprocess, base64
subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", %q], check=True)
der = subprocess.run(["openssl", "pkey", "-in", %q, "-pubout", "-outform", "DER"], check=True, capture_output=True).stdout
pub_hex = der[-32:].hex()
subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", %q, "-rawin", "-in", %q, "-out", %q], check=True)
sig_raw = open(%q, "rb").read()
print(pub_hex)
print(sig_raw.hex())
print(base64.b64encode(sig_raw).decode("ascii"))
]], key_path, key_path, key_path, pre_path, sig_path, sig_path))
    local lines = {}
    for ln in out:gmatch("[^\r\n]+") do
        lines[#lines + 1] = ln
    end
    local pub_hex, sig_hex, sig_b64 = lines[1], lines[2], lines[3]
    local text_env = table.concat({
        "MA-REL-SIG-V1",
        "KeyID: " .. key_id,
        "Repo: " .. repo,
        "Tag: " .. tag,
        "File: SHA256SUMS",
        "SHA256: " .. sum_hex,
        "Sig: " .. sig_hex,
        "",
    }, "\n")
    local json_env = string.format(
        '{"schema":"mangaalpha-release-sig-v1","repo":%q,"tag":%q,"keyId":%q,"file":"SHA256SUMS","sha256sumsSha256":%q,"signature":%q}',
        repo, tag, key_id, sum_hex, sig_b64
    )
    return {
        pub_hex = pub_hex,
        sig_hex = sig_hex,
        text_env = text_env,
        json_env = json_env,
        trusted_keys = { [key_id] = pub_hex },
    }
end

local function buildZipWithEntries(zip_path, entries_spec_py)
    runPython(string.format([[
import zipfile
entries = %s
with zipfile.ZipFile(%q, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for name, data, mode in entries:
        zi = zipfile.ZipInfo(name)
        zi.external_attr = mode << 16
        zf.writestr(zi, data)
]], entries_spec_py, zip_path))
end

describe("ReleaseCrypto Ed25519 & SHA-256 verification", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("crypto_spec")
    end)

    after_each(function()
        removeTree(tmp_dir)
    end)

    it("verifies real v0.3.1 production signature with compiled-in ma-rel-2026-01 key on BOTH backends", function()
        local keys1 = ReleaseCrypto.trustedPublicKeys()
        assert.are.equal(ReleaseCrypto.PRODUCTION_PUBLIC_KEY_HEX, keys1[ReleaseCrypto.PRODUCTION_KEY_ID])
        -- Mutating caller copy must never mutate compiled-in production keyring
        keys1[ReleaseCrypto.PRODUCTION_KEY_ID] = "0000"
        assert.are.equal(
            ReleaseCrypto.PRODUCTION_PUBLIC_KEY_HEX,
            ReleaseCrypto.trustedPublicKeys()[ReleaseCrypto.PRODUCTION_KEY_ID]
        )

        local res_lib, err_lib = ReleaseCrypto.verifyReleaseManifest(
            REAL_V031_SHA256SUMS, REAL_V031_SIG, "v0.3.1", { backend = "libcrypto" }
        )
        assert.is_nil(err_lib)
        assert.is_table(res_lib)
        assert.are.equal("libcrypto", res_lib.backend)
        assert.are.equal(
            "c9d5138cb6f3d60a83646a2cd05c816f00c2298d0835b599f857aa2b5aa8efb9",
            res_lib.entries["mangaalpha.koplugin.zip"]
        )

        local res_lua, err_lua = ReleaseCrypto.verifyReleaseManifest(
            REAL_V031_SHA256SUMS, REAL_V031_SIG, "v0.3.1", { backend = "pure_lua", pure_lua_sha = true }
        )
        assert.is_nil(err_lua)
        assert.is_table(res_lua)
        assert.are.equal("pure_lua", res_lua.backend)
        assert.are.equal(res_lib.entries["mangaalpha.koplugin.zip"], res_lua.entries["mangaalpha.koplugin.zip"])
    end)

    it("rejects forged signatures, tampered manifests, tag replays, cross-repo replays & malleable S >= L", function()
        -- Tampered signature hex
        local bad_sig = REAL_V031_SIG:gsub("480a0815", "480b0815", 1)
        local r1, e1 = ReleaseCrypto.verifyReleaseManifest(REAL_V031_SHA256SUMS, bad_sig, "v0.3.1", { backend = "pure_lua" })
        assert.is_nil(r1)
        assert.is_truthy(e1)

        local r1c = ReleaseCrypto.verifyReleaseManifest(REAL_V031_SHA256SUMS, bad_sig, "v0.3.1", { backend = "libcrypto" })
        assert.is_nil(r1c)

        -- Tampered SHA256SUMS
        local r2, e2 = ReleaseCrypto.verifyReleaseManifest(REAL_V031_SHA256SUMS .. " ", REAL_V031_SIG, "v0.3.1")
        assert.is_nil(r2)
        assert.is_truthy(e2:find("SHA256", 1, true))

        -- Downgrade / cross-tag replay
        local r3, e3 = ReleaseCrypto.verifyReleaseManifest(REAL_V031_SHA256SUMS, REAL_V031_SIG, "v0.5.0")
        assert.is_nil(r3)
        assert.is_truthy(e3:find("tag mismatch", 1, true))

        -- Cross-repo replay (server repo xJogger/MangaAlpha forbidden for koplugin updater)
        local server_sig = REAL_V031_SIG:gsub("xJogger/mangaalpha%.koplugin", "xJogger/MangaAlpha", 1)
        local r4, e4 = ReleaseCrypto.verifyReleaseManifest(REAL_V031_SHA256SUMS, server_sig, "v0.3.1")
        assert.is_nil(r4)
        assert.is_truthy(e4:find("disallowed repo", 1, true))

        -- Low-order torsion public key rejected before crypto backend
        local low_order_pub = ReleaseCrypto.hexToBin("0100000000000000000000000000000000000000000000000000000000000000")
        local ok_lo, err_lo = ReleaseCrypto.verifyEd25519(low_order_pub, "abc", string.rep("\0", 64))
        assert.is_false(ok_lo)
        assert.is_truthy(err_lo:find("low%-order"))

        -- Non-canonical scalar S == L rejected
        local pub_bin = ReleaseCrypto.hexToBin(ReleaseCrypto.PRODUCTION_PUBLIC_KEY_HEX)
        local valid_r = ReleaseCrypto.hexToBin("480a08154d0bce22a56b3b3d85a729fc1ce5bc4d734f733ad0563e96cf4681e8")
        local order_l = ReleaseCrypto.hexToBin("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010")
        local ok_mal, err_mal = ReleaseCrypto.verifyEd25519(pub_bin, "abc", valid_r .. order_l)
        assert.is_false(ok_mal)
        assert.is_truthy(err_mal:find("malleable"))

        -- JSON envelope interop with fresh keypair
        local signed = signTestManifest(tmp_dir, "mangaalpha/mangaalpha.koplugin", "v1.2.3", "test-key-01", REAL_V031_SHA256SUMS)
        local rj, ej = ReleaseCrypto.verifyReleaseManifest(
            REAL_V031_SHA256SUMS, signed.json_env, "v1.2.3",
            { trusted_keys = signed.trusted_keys, backend = "pure_lua" }
        )
        assert.is_nil(ej)
        assert.is_table(rj)
        assert.are.equal("v1.2.3", rj.envelope.tag)
    end)

    it("computes identical streaming SHA-256 on files in O(1) chunks", function()
        local fpath = tmp_dir .. "/blob.bin"
        local payload = string.rep("MangaAlpha-Streaming-Check-0123456789", 5000) -- ~185 KiB
        writeFile(fpath, payload)
        local file_hash, err = ReleaseCrypto.sha256File(fpath, { chunk_size = 4096, pure_lua = true })
        assert.is_nil(err)
        assert.are.equal(ReleaseCrypto.sha256Hex(payload, { pure_lua = true }), file_hash)
    end)
end)

describe("SelfUpdater discovery, download fallback, zip safety & FAT32 rollback", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir("self_updater")
    end)

    after_each(function()
        removeTree(tmp_dir)
    end)

    it("enforces multi-source fallback (dl.malpha.cc -> skips non-koplugin malpha.cc -> GitHub API) & strict SemVer", function()
        local seen_urls = {}
        local res = SelfUpdater.checkForUpdate({
            current_version = "0.2.0",
            http_request = function(req)
                seen_urls[#seen_urls + 1] = req.url
                -- Verify no private auth or forbidden CSRF headers are ever sent
                assert.is_nil(req.headers["X-API-Key"])
                assert.is_nil(req.headers["Authorization"])
                assert.is_nil(req.headers["Origin"])
                assert.is_nil(req.headers["Referer"])
                assert.is_nil(req.headers["Sec-Fetch-Site"])
                if req.url:find("dl.malpha.cc", 1, true) then
                    return { ok = false, status = nil, headers = {}, error = "timeout" }
                elseif req.url:find("malpha.cc/releases/latest.json", 1, true) then
                    -- Real-world malpha.cc server release manifest (NOT koplugin) -> must skip!
                    return {
                        ok = true, status = 200, headers = {},
                        body = '{"tagName":"v4.12.0","htmlUrl":"https://github.com/xJogger/MangaAlpha/releases/tag/v4.12.0"}',
                    }
                elseif req.url:find("api.github.com/repos/mangaalpha/mangaalpha.koplugin", 1, true) then
                    local gh_dl = "https://github.com/mangaalpha/mangaalpha.koplugin/releases/download/v1.5.0/"
                    return {
                        ok = true, status = 200, headers = {},
                        body = '{"tag_name":"v1.5.0","draft":false,"prerelease":false,"body":"Release notes","assets":['
                            .. '{"name":"mangaalpha.koplugin.zip","browser_download_url":"' .. gh_dl .. 'mangaalpha.koplugin.zip"},'
                            .. '{"name":"SHA256SUMS","browser_download_url":"' .. gh_dl .. 'SHA256SUMS"},'
                            .. '{"name":"SHA256SUMS.sig","browser_download_url":"' .. gh_dl .. 'SHA256SUMS.sig"}'
                            .. ']}',
                    }
                end
                return { ok = false, status = 404, headers = {}, error = "HTTP 404" }
            end,
        })
        assert.is_true(res.ok)
        assert.are.equal(3, #seen_urls)
        assert.are.equal("github", res.source)
        assert.are.equal("1.5.0", res.latest_version)
        assert.is_true(res.update_available)

        -- Downgrade refused (remote 0.2.0 <= current 1.0.0)
        local no_down = SelfUpdater.checkForUpdate({
            current_version = "1.0.0",
            http_request = function()
                return {
                    ok = true, status = 200, headers = {},
                    body = '{"repo":"mangaalpha/mangaalpha.koplugin","target":"koplugin","tag":"v0.2.0","version":"0.2.0"}',
                }
            end,
        })
        assert.is_true(no_down.ok)
        assert.is_false(no_down.update_available)

        -- Prerelease / invalid semver tags rejected
        local bad_ver = SelfUpdater.parseSemVer("v1.2.3-rc1")
        assert.is_nil(bad_ver)
        assert.is_nil(SelfUpdater.parseSemVer("v01.2.3"))
    end)

    it("passes configured proxy through in always/auto modes and redacts proxy password on errors", function()
        local captured = {}
        local res_always = SelfUpdater.checkForUpdate({
            current_version = "0.2.0",
            proxy_config = {
                proxy_mode = "always",
                proxy_url = "socks5://proxy.example.net:1080",
                proxy_username = "alice",
                proxy_password = "super_secret_proxy_pw",
            },
            http_request = function(req)
                captured[#captured + 1] = req
                return {
                    ok = true, status = 200, headers = {},
                    body = '{"repo":"mangaalpha/mangaalpha.koplugin","target":"koplugin","tag":"v1.1.0","version":"1.1.0"}',
                }
            end,
        })
        assert.is_true(res_always.ok)
        assert.is_true(res_always.via_proxy)
        assert.is_table(captured[1].proxy)
        assert.are.equal("socks5://proxy.example.net:1080", captured[1].proxy.proxy_url)
        assert.are.equal("super_secret_proxy_pw", captured[1].proxy.proxy_password)

        -- Auto mode: tries direct first, retries via proxy on transport failure
        local auto_attempts = {}
        local res_auto = SelfUpdater.checkForUpdate({
            current_version = "0.2.0",
            proxy_config = {
                proxy_mode = "auto",
                proxy_url = "http://proxy.example.net:8080",
                proxy_password = "top_secret_pw_999",
            },
            http_request = function(req)
                auto_attempts[#auto_attempts + 1] = (req.proxy ~= nil)
                if req.proxy == nil then
                    return { ok = false, status = nil, headers = {}, error = "connect timeout" }
                end
                return {
                    ok = true, status = 200, headers = {},
                    body = '{"repo":"mangaalpha/mangaalpha.koplugin","target":"koplugin","tag":"v1.2.0","version":"1.2.0"}',
                }
            end,
        })
        assert.is_true(res_auto.ok)
        assert.are.same({ false, true }, auto_attempts)

        -- Error message redacts proxy password
        local res_err = SelfUpdater.checkForUpdate({
            current_version = "0.2.0",
            proxy_config = {
                proxy_mode = "always",
                proxy_url = "http://alice:top_secret_pw_999@proxy.example.net:8080",
                proxy_password = "top_secret_pw_999",
            },
            http_request = function()
                return {
                    ok = false, status = nil, headers = {},
                    error = "proxy failed http://alice:top_secret_pw_999@proxy.example.net:8080",
                }
            end,
        })
        assert.is_false(res_err.ok)
        assert.is_nil(res_err.error:find("top_secret_pw_999", 1, true))
    end)

    it("falls back to GitHub mirror on partial stream drop or SHA-256 tamper, follows HTTPS 302, and rejects HTTP downgrade", function()
        local valid_zip = tmp_dir .. "/valid.zip"
        buildZipWithEntries(valid_zip, [[
[
    ("mangaalpha.koplugin/_meta.lua", b'return { fullname = "MangaAlpha", description = "ok", version = "1.9.0" }\n', 0o100644),
    ("mangaalpha.koplugin/main.lua", b'return { new = true }\n', 0o100644),
]
]])
        local zip_bytes = assert(readFile(valid_zip))
        local zip_sha = ReleaseCrypto.sha256Hex(zip_bytes)
        local sums_txt = zip_sha .. "  mangaalpha.koplugin.zip\n"
        local signed = signTestManifest(tmp_dir, "mangaalpha/mangaalpha.koplugin", "v1.9.0", "test-k1", sums_txt)

        local plugin_dir = tmp_dir .. "/plugins/mangaalpha.koplugin"
        assert(lfs.mkdir(tmp_dir .. "/plugins"))
        assert(lfs.mkdir(plugin_dir))
        writeFile(plugin_dir .. "/_meta.lua", 'return { version = "0.2.0" }\n')
        writeFile(plugin_dir .. "/main.lua", "return { old = true }\n")
        -- Sibling settings directory must never be touched
        local settings_dir = tmp_dir .. "/settings"
        assert(lfs.mkdir(settings_dir))
        writeFile(settings_dir .. "/mangaalpha.lua", "return { keep = true }\n")

        local release_info = {
            tag = "v1.9.0",
            version = "1.9.0",
            mirrors = {
                {
                    name = "dl.malpha.cc",
                    asset_name = "mangaalpha.koplugin.zip",
                    zip_url = "https://dl.malpha.cc/koplugin/v1.9.0/mangaalpha.koplugin.zip",
                    sha256sums_url = "https://dl.malpha.cc/koplugin/v1.9.0/SHA256SUMS",
                    sig_url = "https://dl.malpha.cc/koplugin/v1.9.0/SHA256SUMS.sig",
                },
                {
                    name = "github",
                    asset_name = "mangaalpha.koplugin.zip",
                    zip_url = "https://github.com/mangaalpha/mangaalpha.koplugin/releases/download/v1.9.0/mangaalpha.koplugin.zip",
                    sha256sums_url = "https://github.com/mangaalpha/mangaalpha.koplugin/releases/download/v1.9.0/SHA256SUMS",
                    sig_url = "https://github.com/mangaalpha/mangaalpha.koplugin/releases/download/v1.9.0/SHA256SUMS.sig",
                },
            },
        }

        local progress_events = {}
        local fake_t = 100.0
        local res = SelfUpdater.performUpdate(release_info, {
            plugin_dir = plugin_dir,
            crypto_opts = { trusted_keys = signed.trusted_keys, backend = "pure_lua" },
            _clock = function() fake_t = fake_t + 0.02; return fake_t end,
            http_request = function(req)
                if req.url:find("SHA256SUMS.sig", 1, true) then
                    return { ok = true, status = 200, headers = {}, body = signed.text_env }
                elseif req.url:find("SHA256SUMS", 1, true) then
                    return { ok = true, status = 200, headers = {}, body = sums_txt }
                elseif req.url:find("dl.malpha.cc", 1, true) then
                    -- Simulate half-downloaded truncated stream on primary mirror
                    writeFile(req.sink_path .. ".part", zip_bytes:sub(1, 32))
                    return { ok = false, status = nil, headers = {}, error = "closed" }
                elseif req.url:find("github.com/", 1, true) then
                    -- Simulate GitHub 302 redirect to CDN
                    return {
                        ok = false, status = 302,
                        headers = { Location = "https://objects.githubusercontent.com/release/mangaalpha.koplugin.zip" },
                        error = "HTTP 302",
                    }
                elseif req.url:find("objects.githubusercontent.com", 1, true) then
                    if type(req.on_progress) == "function" then
                        -- Fire rapid chunks to verify <= 10 Hz throttling + first & completion frames
                        for k = 1, 10 do
                            req.on_progress(math.floor(#zip_bytes * k / 10), #zip_bytes)
                        end
                    end
                    writeFile(req.sink_path, zip_bytes)
                    return { ok = true, status = 200, headers = {}, sink_path = req.sink_path, bytes_written = #zip_bytes }
                end
                return { ok = false, status = 404, headers = {}, error = "HTTP 404" }
            end,
        }, function(ev)
            progress_events[#progress_events + 1] = ev
        end)

        assert.is_true(res.ok, tostring(res.error))
        assert.are.equal("github", res.mirror)
        assert.are.equal("1.9.0", res.version)
        assert.is_truthy(readFile(plugin_dir .. "/main.lua"):find("new = true", 1, true))
        assert.are.equal("return { keep = true }\n", readFile(settings_dir .. "/mangaalpha.lua"))
        -- Temp & backup dirs cleaned up
        assert.is_nil(lfs.attributes(tmp_dir .. "/plugins/.mangaalpha.koplugin.bak"))
        assert.is_nil(lfs.attributes(tmp_dir .. "/plugins/.mangaalpha.koplugin.staging"))
        assert.is_nil(lfs.attributes(tmp_dir .. "/plugins/.mangaalpha.koplugin.tmp_dl"))
        -- Progress events throttled (strictly fewer than 10 download ticks, includes done)
        local dl_ticks = 0
        for i = 1, #progress_events do
            if progress_events[i].stage == "downloading" then dl_ticks = dl_ticks + 1 end
        end
        assert.is_true(dl_ticks >= 2 and dl_ticks < 10)

        -- Verify HTTP downgrade redirect is rejected
        local bad_redir = SelfUpdater._httpGet("https://github.com/a.zip", {}, {
            http_request = function()
                return { ok = false, status = 302, headers = { Location = "http://evil.example/a.zip" } }
            end,
        })
        assert.is_false(bad_redir.ok)
        assert.is_truthy(bad_redir.error:find("non%-https"))

        -- Verify tampered ZIP SHA-256 is rejected and temp file deleted
        local tamper_res = SelfUpdater.performUpdate({
            tag = "v1.9.0",
            version = "1.9.0",
            mirrors = { release_info.mirrors[1] },
        }, {
            plugin_dir = plugin_dir,
            crypto_opts = { trusted_keys = signed.trusted_keys, backend = "pure_lua" },
            http_request = function(req)
                if req.url:find("SHA256SUMS.sig", 1, true) then
                    return { ok = true, status = 200, headers = {}, body = signed.text_env }
                elseif req.url:find("SHA256SUMS", 1, true) then
                    return { ok = true, status = 200, headers = {}, body = sums_txt }
                end
                writeFile(req.sink_path, zip_bytes .. "TAMPERED")
                return { ok = true, status = 200, headers = {}, sink_path = req.sink_path, bytes_written = #zip_bytes + 8 }
            end,
        })
        assert.is_false(tamper_res.ok)
        assert.is_truthy(tamper_res.error:find("sha256 mismatch", 1, true))
    end)

    it("blocks zip-slip path traversal, symlinks, zip bombs, and missing core files", function()
        local staging = tmp_dir .. "/staging"

        -- 1. Path traversal `../escape.lua`
        local slip_zip = tmp_dir .. "/slip.zip"
        buildZipWithEntries(slip_zip, [[
[("mangaalpha.koplugin/../escape.lua", b"evil", 0o100644)]
]])
        local ok1, err1 = SelfUpdater.extractZipSafe(slip_zip, staging)
        assert.is_false(ok1)
        assert.is_truthy(err1:find("traversal", 1, true))

        -- 2. Absolute path `/etc/passwd`
        local abs_zip = tmp_dir .. "/abs.zip"
        buildZipWithEntries(abs_zip, [[
[("/etc/passwd", b"root", 0o100644)]
]])
        local ok2, err2 = SelfUpdater.extractZipSafe(abs_zip, staging)
        assert.is_false(ok2)
        assert.is_truthy(err2:find("absolute", 1, true))

        -- 3. Symlink entry (0120777 << 16)
        local sym_zip = tmp_dir .. "/symlink.zip"
        buildZipWithEntries(sym_zip, [[
[
    ("mangaalpha.koplugin/_meta.lua", b"return { version = '1.0.0' }\n", 0o100644),
    ("mangaalpha.koplugin/main.lua", b"return {}\n", 0o100644),
    ("mangaalpha.koplugin/link.lua", b"/etc/passwd", 0o120777),
]
]])
        local ok3, err3 = SelfUpdater.extractZipSafe(sym_zip, staging)
        assert.is_false(ok3)
        assert.is_truthy(err3:find("symlink", 1, true))

        -- 4. Zip bomb exceeding single-file ceiling
        local bomb_zip = tmp_dir .. "/bomb.zip"
        buildZipWithEntries(bomb_zip, [[
[
    ("mangaalpha.koplugin/_meta.lua", b"return { version = '1.0.0' }\n", 0o100644),
    ("mangaalpha.koplugin/main.lua", b"A" * 4096, 0o100644),
]
]])
        local ok4, err4 = SelfUpdater.extractZipSafe(bomb_zip, staging, { max_single_file_bytes = 1024 })
        assert.is_false(ok4)
        assert.is_truthy(err4:find("exceeds max file size", 1, true))

        -- 5. Incomplete package missing main.lua
        local inc_zip = tmp_dir .. "/incomplete.zip"
        buildZipWithEntries(inc_zip, [[
[("mangaalpha.koplugin/_meta.lua", b"return { version = '1.0.0' }\n", 0o100644)]
]])
        local ok5, err5 = SelfUpdater.extractZipSafe(inc_zip, staging)
        assert.is_false(ok5)
        assert.is_truthy(err5:find("missing main.lua", 1, true))
    end)

    it("rolls back .bak automatically when FAT32 rename fails mid-swap (zero bricking)", function()
        local root = tmp_dir .. "/plugins"
        local plugin_dir = root .. "/mangaalpha.koplugin"
        local staging_dir = root .. "/.mangaalpha.koplugin.staging"
        assert(lfs.mkdir(root))
        assert(lfs.mkdir(plugin_dir))
        assert(lfs.mkdir(staging_dir))
        writeFile(plugin_dir .. "/_meta.lua", 'return { version = "0.2.0" }\n')
        writeFile(plugin_dir .. "/main.lua", "return { old_version = true }\n")
        writeFile(staging_dir .. "/_meta.lua", 'return { version = "1.9.0" }\n')
        writeFile(staging_dir .. "/main.lua", "return { new_version = true }\n")

        local call_idx = 0
        local ok, err = SelfUpdater.swapPluginDir(plugin_dir, staging_dir, {
            rename_fn = function(src, dst)
                call_idx = call_idx + 1
                if call_idx == 2 then
                    -- Fail step 2 (staging -> plugin_dir) to force rollback of .bak -> plugin_dir!
                    return nil, "EIO simulated FAT32 failure"
                end
                return os.rename(src, dst)
            end,
        })
        assert.is_false(ok)
        assert.is_truthy(err:find("rolled back safely", 1, true))
        assert.are.equal(3, call_idx)
        -- Original working plugin is 100% intact!
        assert.is_truthy(readFile(plugin_dir .. "/main.lua"):find("old_version = true", 1, true))
        assert.is_nil(lfs.attributes(root .. "/.mangaalpha.koplugin.bak"))
    end)
end)

describe("UpdaterDialog & SettingsView integration (zero silent pull + askForRestart)", function()
    local tmp_dir
    local storage_opts

    before_each(function()
        tmp_dir = makeTempDir("updater_ui")
        assert(lfs.mkdir(tmp_dir .. "/data"))
        assert(lfs.mkdir(tmp_dir .. "/settings"))
        storage_opts = {
            data_dir = tmp_dir .. "/data",
            settings_dir = tmp_dir .. "/settings",
            ffi_util = false,
        }
        assert(Storage.saveAuth({
            server_url = "https://manga.example.com:8443",
            api_key = "fk115_upd_ui_key_01", -- privacy-scan: allow-test-fixture
        }, storage_opts))
    end)

    after_each(function()
        I18n.setLanguageMode("auto")
        removeTree(tmp_dir)
    end)

    it("never polls updates on SettingsView open, runs explicit check -> install -> askForRestart, and translates cleanly in EN", function()
        local check_calls = 0
        local install_calls = 0
        local restart_msgs = {}
        local run_when_connected_calls = 0
        local ui = {
            shown = {},
            closed = {},
            dirty = 0,
            scheduled = {},
            show = function(s, w) s.shown[#s.shown + 1] = w end,
            close = function(s, w) s.closed[#s.closed + 1] = w end,
            setDirty = function(s) s.dirty = s.dirty + 1 end,
            scheduleIn = function(s, d, fn) s.scheduled[fn] = d end,
            unschedule = function(s, fn) s.scheduled[fn] = nil end,
            askForRestart = function(_s, msg) restart_msgs[#restart_msgs + 1] = msg end,
        }
        local net_mgr = {
            runWhenConnected = function(_s, fn)
                run_when_connected_calls = run_when_connected_calls + 1
                return fn()
            end,
            runWhenOnline = function()
                error("MUST NEVER call runWhenOnline!")
            end,
        }
        local fake_updater = {
            checkForUpdate = function()
                check_calls = check_calls + 1
                return {
                    ok = true,
                    current_version = "0.2.0",
                    latest_version = "1.8.0",
                    tag = "v1.8.0",
                    update_available = true,
                    source = "dl.malpha.cc",
                    release_notes = "Added offline verification & top-bar frontlight.",
                    mirrors = {},
                }, nil
            end,
            performUpdate = function(_info, _opts, on_prog)
                install_calls = install_calls + 1
                on_prog({ stage = "downloading", loaded = 51200, total = 102400 })
                on_prog({ stage = "verifying" })
                return { ok = true, version = "1.8.0", tag = "v1.8.0" }
            end,
        }

        I18n.setLanguageMode("en")
        local sv = SettingsView:new{
            device_id = "dev-upd-01",
            plugin_dir = tmp_dir .. "/plugin",
            storage_opts = storage_opts,
            theme = Theme,
            modal_sheet = ModalSheet,
            ui_manager = ui,
            network_mgr = net_mgr,
            screen = { getWidth = function() return 600 end, getHeight = function() return 800 end, getDPI = function() return 167 end },
        }
        sv:setPage("plugin")
        -- Zero silent background checks on SettingsView construction!
        assert.are.equal(0, check_calls)
        assert.is_not_nil(sv._check_update_button)
        assert.are.equal("Check for Updates", sv._check_update_button.text)

        local ctrl = sv:checkPluginUpdate({
            updater = fake_updater,
            current_version = "0.2.0",
            sync_schedule = true,
        })
        assert.is_table(ctrl)
        assert.are.equal(1, check_calls)
        assert.are.equal(1, run_when_connected_calls)
        assert.are.equal(UpdaterDialog.STATES.AVAILABLE, ctrl.state)
        assert.is_nil(ctrl.active_dialog.title:find("[\228-\233]"))

        -- User clicks Update Now -> installed -> clicks Restart Now -> askForRestart
        ctrl:startInstall()
        assert.are.equal(1, install_calls)
        assert.are.equal(UpdaterDialog.STATES.INSTALLED, ctrl.state)
        assert.is_true(ctrl:requestRestart())
        assert.are.equal(1, #restart_msgs)
        assert.is_nil(restart_msgs[1]:find("[\228-\233]"))

        -- Dynamic _meta.lua version check (never hardcoded literal)
        local meta = dofile("_meta.lua")
        assert.are.equal(meta.version, SelfUpdater.getCurrentVersion())

        sv:onCloseWidget()
    end)

    it("rejects truncated central directory entries, enforces max_response_bytes, and resumes after suspend", function()
        -- 1. Truncated ZIP central directory entry (name_len exceeds remaining bytes)
        local bad_zip = tmp_dir .. "/truncated_cd.zip"
        local cd_entry = "PK\1\2" .. string.rep("\0", 24)
            .. string.char(200, 0) -- name_len = 200, but only 10 bytes follow
            .. string.rep("\0", 16)
            .. "short.lua!"
        local eocd = "PK\5\6" .. string.rep("\0", 4)
            .. string.char(1, 0, 1, 0) -- entries=1
            .. string.char(#cd_entry, 0, 0, 0) -- cd_size
            .. string.char(0, 0, 0, 0) -- cd_offset=0
            .. string.char(0, 0)
        local fh = assert(io.open(bad_zip, "wb"))
        fh:write(cd_entry .. eocd)
        fh:close()
        local entries, cd_err = SelfUpdater.inspectZipCentralDirectory(bad_zip)
        assert.is_nil(entries)
        assert.is_truthy(tostring(cd_err):find("truncated", 1, true))

        -- 2. SelfUpdater passes max_response_bytes cap to transport on non-sink manifest requests
        local seen_max_bytes = nil
        SelfUpdater.checkForUpdate({
            current_version = "0.2.0",
            sources = { { name = "dl.malpha.cc", url = "https://dl.malpha.cc/koplugin/latest.json", kind = "dl_mirror" } },
            http_request = function(req)
                seen_max_bytes = req.max_response_bytes
                return { ok = false, status = 500, headers = {}, error = "response body exceeds max_response_bytes limit" }
            end,
        })
        assert.are.equal(ReleaseCrypto.MAX_MANIFEST_BYTES, seen_max_bytes)

        -- 3. UpdaterDialog onSuspend -> onResume preserves interrupted deferred check
        local scheduled = {}
        local ran_check = 0
        local ui = {
            show = function() end,
            close = function() end,
            setDirty = function() end,
            scheduleIn = function(_s, _delay, fn) scheduled[#scheduled + 1] = fn end,
            unschedule = function(_s, fn)
                for i = #scheduled, 1, -1 do
                    if scheduled[i] == fn then table.remove(scheduled, i) end
                end
            end,
        }
        local ctrl = UpdaterDialog.new({
            plugin_dir = tmp_dir .. "/plugin",
            current_version = "0.2.0",
            ui_manager = ui,
            network_mgr = { isConnected = function() return true end },
            sync_schedule = false,
            auto_show = false,
            updater = {
                checkForUpdate = function()
                    ran_check = ran_check + 1
                    return { ok = true, current_version = "0.2.0", latest_version = "0.2.0", update_available = false }, nil
                end,
            },
        })
        ctrl:startCheck()
        assert.are.equal(1, #scheduled)
        ctrl:onSuspend()
        assert.are.equal(0, #scheduled)
        ctrl:onResume()
        assert.are.equal(1, #scheduled)
        scheduled[1]()
        assert.are.equal(1, ran_check)
        assert.are.equal(UpdaterDialog.STATES.UP_TO_DATE, ctrl.state)
        ctrl:close()
    end)
end)
