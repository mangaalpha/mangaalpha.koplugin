--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Offline cryptographic verification for MangaAlpha plugin releases:
- Compiled-in production Ed25519 public key (`ma-rel-2026-01`, isolated copy);
- Byte-exact `mangaalpha-release-sig-v1` canonical preimage & `MA-REL-SIG-V1`
  text / JSON envelope verification matching MangaAlpha `internal/releasesig`;
- RFC 8032 / Wycheproof strict Ed25519 checks (canonical y < p, no negative-zero x,
  no low-order torsion pubkey or R, canonical scalar S < L);
- Dual Ed25519 verification backend: KOReader libcrypto FFI (`EVP_DigestVerify`
  via dynamic RFC 8410 OID `1.3.101.112` + `ED25519_verify`) with zero-C-dep
  pure-LuaJIT RFC 8032 fallback for older softfp firmware;
- Streaming O(1)-RAM SHA-256 (`ffi/sha2` / pure-LuaJIT) & SHA-512 for Ed25519.
--]]--

-- INVARIANT(§1.1, §1.6)

local bit = require("bit")

local band = bit.band
local bor = bit.bor
local bxor = bit.bxor
local bnot = bit.bnot
local rshift = bit.rshift
local lshift = bit.lshift
local ror = bit.ror
local tobit = bit.tobit

local ReleaseCrypto = {}

-- Authoritative production release signing trust root (mirrored from MangaAlpha releasesig/keys.go).
ReleaseCrypto.PRODUCTION_KEY_ID = "ma-rel-2026-01"
ReleaseCrypto.PRODUCTION_PUBLIC_KEY_HEX = "0df87567b3446ab2f4f424d2bcc30b67f34a53cd1802f513b7f69f1b29be9ac1"

ReleaseCrypto.DOMAIN = "mangaalpha-release-sig-v1"
ReleaseCrypto.ENVELOPE_HEADER = "MA-REL-SIG-V1"
ReleaseCrypto.DEFAULT_MANIFEST_FILENAME = "SHA256SUMS"
ReleaseCrypto.MAX_ENVELOPE_BYTES = 4096
ReleaseCrypto.MAX_MANIFEST_BYTES = 524288 -- 512 KiB
ReleaseCrypto.SHA256_STREAM_CHUNK_BYTES = 65536

-- Official koplugin repositories allowlisted for plugin self-updates (blocks cross-repo server replay).
ReleaseCrypto.ALLOWED_KOPLUGIN_REPOS = {
    ["mangaalpha/mangaalpha.koplugin"] = true,
    ["xJogger/mangaalpha.koplugin"] = true,
}

function ReleaseCrypto.trustedPublicKeys()
    return {
        [ReleaseCrypto.PRODUCTION_KEY_ID] = ReleaseCrypto.PRODUCTION_PUBLIC_KEY_HEX,
    }
end

-- ============================================================================
-- Encoding & Validation Helpers
-- ============================================================================

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function isLowerHex64(s)
    return type(s) == "string" and #s == 64 and s:match("^[0-9a-f]+$") ~= nil
end

local function hexToBin(hex_str)
    if type(hex_str) ~= "string" or (#hex_str % 2) ~= 0 or not hex_str:match("^[0-9A-Fa-f]*$") then
        return nil
    end
    local out = {}
    for i = 1, #hex_str, 2 do
        out[#out + 1] = string.char(tonumber(hex_str:sub(i, i + 1), 16))
    end
    return table.concat(out)
end

local function binToHex(bin_str)
    if type(bin_str) ~= "string" then
        return ""
    end
    local out = {}
    for i = 1, #bin_str do
        out[i] = string.format("%02x", bin_str:byte(i))
    end
    return table.concat(out)
end

local B64_MAP = {}
do
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    for i = 1, #alphabet do
        B64_MAP[alphabet:byte(i)] = i - 1
    end
end

local function base64DecodeStrict(raw)
    if type(raw) ~= "string" or #raw == 0 or (#raw % 4) ~= 0 then
        return nil
    end
    local out = {}
    local len = #raw
    for i = 1, len, 4 do
        local b1, b2, b3, b4 = raw:byte(i, i + 3)
        local c1 = B64_MAP[b1]
        local c2 = B64_MAP[b2]
        if c1 == nil or c2 == nil then
            return nil
        end
        local pad3 = (b3 == 61)
        local pad4 = (b4 == 61)
        if pad3 and not pad4 then
            return nil
        end
        if (pad3 or pad4) and (i + 3 ~= len) then
            return nil
        end
        if pad3 then
            -- Strict canonical check: unused low 4 bits of c2 must be 0.
            if band(c2, 0x0f) ~= 0 then
                return nil
            end
            out[#out + 1] = string.char(bor(lshift(c1, 2), rshift(c2, 4)))
        elseif pad4 then
            local c3 = B64_MAP[b3]
            if c3 == nil or band(c3, 0x03) ~= 0 then
                return nil
            end
            local n = bor(lshift(c1, 18), lshift(c2, 12), lshift(c3, 6))
            out[#out + 1] = string.char(band(rshift(n, 16), 0xff), band(rshift(n, 8), 0xff))
        else
            local c3 = B64_MAP[b3]
            local c4 = B64_MAP[b4]
            if c3 == nil or c4 == nil then
                return nil
            end
            local n = bor(lshift(c1, 18), lshift(c2, 12), lshift(c3, 6), c4)
            out[#out + 1] = string.char(
                band(rshift(n, 16), 0xff),
                band(rshift(n, 8), 0xff),
                band(n, 0xff)
            )
        end
    end
    return table.concat(out)
end

ReleaseCrypto.hexToBin = hexToBin
ReleaseCrypto.binToHex = binToHex

function ReleaseCrypto.validateKeyId(key_id)
    if type(key_id) ~= "string" or #key_id < 2 or #key_id > 64 then
        return false, "invalid key_id length"
    end
    if not key_id:match("^[A-Za-z0-9][A-Za-z0-9%.%-_]+$") then
        return false, "invalid key_id characters"
    end
    return true
end

function ReleaseCrypto.validateTag(tag)
    if type(tag) ~= "string" then
        return false, "invalid tag"
    end
    local maj, min, pat = tag:match("^v(%d+)%.(%d+)%.(%d+)$")
    if not maj then
        return false, "tag is not stable vMAJOR.MINOR.PATCH"
    end
    if (#maj > 1 and maj:sub(1, 1) == "0")
        or (#min > 1 and min:sub(1, 1) == "0")
        or (#pat > 1 and pat:sub(1, 1) == "0") then
        return false, "tag has leading zeros"
    end
    return true
end

function ReleaseCrypto.validateRepo(repo, allowed_repos)
    if type(repo) ~= "string" or repo == "" then
        return false, "missing repo"
    end
    local allow = type(allowed_repos) == "table" and allowed_repos or ReleaseCrypto.ALLOWED_KOPLUGIN_REPOS
    if allow[repo] ~= true then
        return false, "disallowed repo: " .. repo
    end
    return true
end

function ReleaseCrypto.validateSafeAssetBasename(name)
    if type(name) ~= "string" or name == "" or name == "." or name == ".." then
        return false, "unsafe asset basename"
    end
    if name:find("..", 1, true) or name:find("/", 1, true) or name:find("\\", 1, true) or name:find("\0", 1, true) then
        return false, "path traversal forbidden in asset name"
    end
    return true
end

-- ============================================================================
-- Streaming SHA-256 & One-Shot SHA-512 (Prefers KOReader ffi/sha2, Pure-LuaJIT Fallback)
-- ============================================================================

local function tryLoadFfiSha2()
    local ok, mod = pcall(require, "ffi/sha2")
    if ok and type(mod) == "table" and type(mod.sha256) == "function" and type(mod.sha512) == "function" then
        return mod
    end
    return nil
end

local SHA256_K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function newPureSha256()
    local h1, h2, h3, h4 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
    local h5, h6, h7, h8 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    local buf = ""
    local total_len = 0
    local w = {}

    local function processBlock(block, offset)
        for i = 1, 16 do
            local idx = offset + (i - 1) * 4
            local b1, b2, b3, b4 = block:byte(idx, idx + 3)
            w[i] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
        end
        for i = 17, 64 do
            local w15 = w[i - 15]
            local w2 = w[i - 2]
            local s0 = bxor(ror(w15, 7), ror(w15, 18), rshift(w15, 3))
            local s1 = bxor(ror(w2, 17), ror(w2, 19), rshift(w2, 10))
            w[i] = tobit(w[i - 16] + s0 + w[i - 7] + s1)
        end
        local a, b, c, d, e, f, g, h = h1, h2, h3, h4, h5, h6, h7, h8
        for i = 1, 64 do
            local s1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
            local ch = bxor(band(e, f), band(bnot(e), g))
            local temp1 = tobit(h + s1 + ch + SHA256_K[i] + w[i])
            local s0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
            local maj = bxor(band(a, b), band(a, c), band(b, c))
            local temp2 = tobit(s0 + maj)
            h, g, f, e = g, f, e, tobit(d + temp1)
            d, c, b, a = c, b, a, tobit(temp1 + temp2)
        end
        h1, h2, h3, h4 = tobit(h1 + a), tobit(h2 + b), tobit(h3 + c), tobit(h4 + d)
        h5, h6, h7, h8 = tobit(h5 + e), tobit(h6 + f), tobit(h7 + g), tobit(h8 + h)
    end

    local function update(chunk)
        if type(chunk) ~= "string" or #chunk == 0 then
            return
        end
        total_len = total_len + #chunk
        local data = (buf ~= "") and (buf .. chunk) or chunk
        local pos = 1
        local limit = #data - 63
        while pos <= limit do
            processBlock(data, pos)
            pos = pos + 64
        end
        buf = data:sub(pos)
    end

    local function finish()
        local bit_len = total_len * 8
        local hi_len = math.floor(bit_len / 4294967296)
        local lo_len = bit_len % 4294967296
        local pad_zero_count = (55 - (#buf % 64)) % 64
        local tail = buf .. "\128" .. string.rep("\0", pad_zero_count) .. string.char(
            band(rshift(hi_len, 24), 0xff), band(rshift(hi_len, 16), 0xff),
            band(rshift(hi_len, 8), 0xff), band(hi_len, 0xff),
            band(rshift(lo_len, 24), 0xff), band(rshift(lo_len, 16), 0xff),
            band(rshift(lo_len, 8), 0xff), band(lo_len, 0xff)
        )
        for pos = 1, #tail, 64 do
            processBlock(tail, pos)
        end
        local function u32(v)
            if v < 0 then
                return v + 4294967296
            end
            return v
        end
        return string.format(
            "%08x%08x%08x%08x%08x%08x%08x%08x",
            u32(h1), u32(h2), u32(h3), u32(h4), u32(h5), u32(h6), u32(h7), u32(h8)
        )
    end

    return { update = update, finish = finish }
end

function ReleaseCrypto.newSha256(opts)
    local force_pure = type(opts) == "table" and opts.pure_lua == true
    if not force_pure then
        local sha2 = tryLoadFfiSha2()
        if sha2 then
            local hasher = sha2.sha256()
            return {
                update = function(chunk)
                    if type(chunk) == "string" and #chunk > 0 then
                        hasher(chunk)
                    end
                end,
                finish = function()
                    return hasher()
                end,
            }
        end
    end
    return newPureSha256()
end

function ReleaseCrypto.sha256Hex(data, opts)
    local h = ReleaseCrypto.newSha256(opts)
    h.update(tostring(data or ""))
    return h.finish()
end

function ReleaseCrypto.sha256File(path, opts)
    if type(path) ~= "string" or path == "" then
        return nil, "invalid file path"
    end
    local fh, open_err = io.open(path, "rb")
    if not fh then
        return nil, "cannot open file: " .. tostring(open_err)
    end
    local h = ReleaseCrypto.newSha256(opts)
    local chunk_size = (type(opts) == "table" and tonumber(opts.chunk_size))
        or ReleaseCrypto.SHA256_STREAM_CHUNK_BYTES
    local ok, res = pcall(function()
        while true do
            local chunk = fh:read(chunk_size)
            if not chunk or #chunk == 0 then
                break
            end
            h.update(chunk)
        end
        return h.finish()
    end)
    pcall(fh.close, fh)
    if not ok then
        return nil, tostring(res)
    end
    return res, nil
end

-- Pure-LuaJIT SHA-512 using split 32-bit unsigned pairs (works on every LuaJIT arch without 64-bit FFI).
local SHA512_K_HI = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    0xca273ece, 0xd186b8c7, 0xeada7dd6, 0xf57d4f7f, 0x06f067aa, 0x0a637dc5, 0x113f9804, 0x1b710b35,
    0x28db77f5, 0x32caab7b, 0x3c9ebe0a, 0x431d67c4, 0x4cc5d4be, 0x597f299c, 0x5fcb6fab, 0x6c44198c,
}
local SHA512_K_LO = {
    0xd728ae22, 0x23ef65cd, 0xec4d3b2f, 0x8189dbbc, 0xf348b538, 0xb605d019, 0xaf194f9b, 0xda6d8118,
    0xa3030242, 0x45706fbe, 0x4ee4b28c, 0xd5ffb4e2, 0xf27b896f, 0x3b1696b1, 0x25c71235, 0xcf692694,
    0x9ef14ad2, 0x384f25e3, 0x8b8cd5b5, 0x77ac9c65, 0x592b0275, 0x6ea6e483, 0xbd41fbd4, 0x831153b5,
    0xee66dfab, 0x2db43210, 0x98fb213f, 0xbeef0ee4, 0x3da88fc2, 0x930aa725, 0xe003826f, 0x0a0e6e70,
    0x46d22ffc, 0x5c26c926, 0x5ac42aed, 0x9d95b3df, 0x8baf63de, 0x3c77b2a8, 0x47edaee6, 0x1482353b,
    0x4cf10364, 0xbc423001, 0xd0f89791, 0x0654be30, 0xd6ef5218, 0x5565a910, 0x5771202a, 0x32bbd1b8,
    0xb8d2d0c8, 0x5141ab53, 0xdf8eeb99, 0xe19b48a8, 0xc5c95a63, 0xe3418acb, 0x7763e373, 0xd6b2b8a3,
    0x5defb2fc, 0x43172f60, 0xa1f0ab72, 0x1a6439ec, 0x23631e28, 0xde82bde9, 0xb2c67915, 0xe372532b,
    0xea26619c, 0x21c0c207, 0xcde0eb1e, 0xee6ed178, 0x72176fba, 0xa2c898a6, 0xbef90dae, 0x131c471b,
    0x23047d84, 0x40c72493, 0x15c9bebc, 0x9c100d4c, 0xcb3e42b6, 0xfc657e2a, 0x3ad6faec, 0x4a475817,
}

local function u32Norm(v)
    return v % 4294967296
end

local function add64(ah, al, bh, bl)
    local lo = u32Norm(al) + u32Norm(bl)
    local carry = (lo >= 4294967296) and 1 or 0
    if carry == 1 then
        lo = lo - 4294967296
    end
    local hi = (u32Norm(ah) + u32Norm(bh) + carry) % 4294967296
    return tobit(hi), tobit(lo)
end

local function rotr64(hi, lo, n)
    if n < 32 then
        return bor(rshift(hi, n), lshift(lo, 32 - n)), bor(rshift(lo, n), lshift(hi, 32 - n))
    end
    local s = n - 32
    return bor(rshift(lo, s), lshift(hi, 32 - s)), bor(rshift(hi, s), lshift(lo, 32 - s))
end

local function shr64(hi, lo, n)
    return rshift(hi, n), bor(rshift(lo, n), lshift(hi, 32 - n))
end

local function pureSha512Bin(msg)
    local H_hi = {
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    }
    local H_lo = {
        0xf3bcc908, 0x84caa73b, 0xfe94f82b, 0x5f1d36f1,
        0xade682d1, 0x2b3e6c1f, 0xfb41bd6b, 0x137e2179,
    }
    local bit_len = #msg * 8
    local hi_len = math.floor(bit_len / 4294967296)
    local lo_len = bit_len % 4294967296
    local pad_zeros = (111 - (#msg % 128)) % 128
    local padded = msg .. "\128" .. string.rep("\0", pad_zeros) .. string.rep("\0", 8) .. string.char(
        band(rshift(hi_len, 24), 0xff), band(rshift(hi_len, 16), 0xff),
        band(rshift(hi_len, 8), 0xff), band(hi_len, 0xff),
        band(rshift(lo_len, 24), 0xff), band(rshift(lo_len, 16), 0xff),
        band(rshift(lo_len, 8), 0xff), band(lo_len, 0xff)
    )
    local wh, wl = {}, {}
    for pos = 1, #padded, 128 do
        for i = 1, 16 do
            local idx = pos + (i - 1) * 8
            local b1, b2, b3, b4, b5, b6, b7, b8 = padded:byte(idx, idx + 7)
            wh[i] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
            wl[i] = bor(lshift(b5, 24), lshift(b6, 16), lshift(b7, 8), b8)
        end
        for i = 17, 80 do
            local a1h, a1l = rotr64(wh[i - 15], wl[i - 15], 1)
            local a2h, a2l = rotr64(wh[i - 15], wl[i - 15], 8)
            local a3h, a3l = shr64(wh[i - 15], wl[i - 15], 7)
            local s0h, s0l = bxor(a1h, a2h, a3h), bxor(a1l, a2l, a3l)

            local c1h, c1l = rotr64(wh[i - 2], wl[i - 2], 19)
            local c2h, c2l = rotr64(wh[i - 2], wl[i - 2], 61)
            local c3h, c3l = shr64(wh[i - 2], wl[i - 2], 6)
            local s1h, s1l = bxor(c1h, c2h, c3h), bxor(c1l, c2l, c3l)

            local t1h, t1l = add64(wh[i - 16], wl[i - 16], s0h, s0l)
            local t2h, t2l = add64(wh[i - 7], wl[i - 7], s1h, s1l)
            wh[i], wl[i] = add64(t1h, t1l, t2h, t2l)
        end
        local ah, al = H_hi[1], H_lo[1]
        local bh, bl = H_hi[2], H_lo[2]
        local ch, cl = H_hi[3], H_lo[3]
        local dh, dl = H_hi[4], H_lo[4]
        local eh, el = H_hi[5], H_lo[5]
        local fh, fl = H_hi[6], H_lo[6]
        local gh, gl = H_hi[7], H_lo[7]
        local hh, hl = H_hi[8], H_lo[8]
        for i = 1, 80 do
            local e1h, e1l = rotr64(eh, el, 14)
            local e2h, e2l = rotr64(eh, el, 18)
            local e3h, e3l = rotr64(eh, el, 41)
            local S1h, S1l = bxor(e1h, e2h, e3h), bxor(e1l, e2l, e3l)
            local chh = bxor(band(eh, fh), band(bnot(eh), gh))
            local chl = bxor(band(el, fl), band(bnot(el), gl))
            local t1h, t1l = add64(hh, hl, S1h, S1l)
            t1h, t1l = add64(t1h, t1l, chh, chl)
            t1h, t1l = add64(t1h, t1l, SHA512_K_HI[i], SHA512_K_LO[i])
            t1h, t1l = add64(t1h, t1l, wh[i], wl[i])

            local a1h, a1l = rotr64(ah, al, 28)
            local a2h, a2l = rotr64(ah, al, 34)
            local a3h, a3l = rotr64(ah, al, 39)
            local S0h, S0l = bxor(a1h, a2h, a3h), bxor(a1l, a2l, a3l)
            local majh = bxor(band(ah, bh), band(ah, ch), band(bh, ch))
            local majl = bxor(band(al, bl), band(al, cl), band(bl, cl))
            local t2h, t2l = add64(S0h, S0l, majh, majl)

            hh, hl, gh, gl, fh, fl = gh, gl, fh, fl, eh, el
            eh, el = add64(dh, dl, t1h, t1l)
            dh, dl, ch, cl, bh, bl = ch, cl, bh, bl, ah, al
            ah, al = add64(t1h, t1l, t2h, t2l)
        end
        local vals_h = { ah, bh, ch, dh, eh, fh, gh, hh }
        local vals_l = { al, bl, cl, dl, el, fl, gl, hl }
        for i = 1, 8 do
            H_hi[i], H_lo[i] = add64(H_hi[i], H_lo[i], vals_h[i], vals_l[i])
        end
    end
    local out = {}
    for i = 1, 8 do
        local hi, lo = H_hi[i], H_lo[i]
        out[#out + 1] = string.char(
            band(rshift(hi, 24), 0xff), band(rshift(hi, 16), 0xff),
            band(rshift(hi, 8), 0xff), band(hi, 0xff),
            band(rshift(lo, 24), 0xff), band(rshift(lo, 16), 0xff),
            band(rshift(lo, 8), 0xff), band(lo, 0xff)
        )
    end
    return table.concat(out)
end

local function sha512Bin(msg, force_pure)
    if not force_pure then
        local sha2 = tryLoadFfiSha2()
        if sha2 then
            return hexToBin(sha2.sha512(msg))
        end
    end
    return pureSha512Bin(msg)
end

-- ============================================================================
-- RFC 8032 / Wycheproof Strict Ed25519 Pre-Checks (Mirrors releasesig/keys.go)
-- ============================================================================

local ED25519_ORDER_L_LE = {
    0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58,
    0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
}

local LOW_ORDER_POINTS = {
    [hexToBin("0100000000000000000000000000000000000000000000000000000000000000")] = true,
    [hexToBin("ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f")] = true,
    [hexToBin("0000000000000000000000000000000000000000000000000000000000000000")] = true,
    [hexToBin("0000000000000000000000000000000000000000000000000000000000000080")] = true,
    [hexToBin("c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a")] = true,
    [hexToBin("c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa")] = true,
    [hexToBin("26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05")] = true,
    [hexToBin("26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85")] = true,
}

local NEG_ZERO_POINTS = {
    [hexToBin("0100000000000000000000000000000000000000000000000000000000000080")] = true,
    [hexToBin("ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")] = true,
}

local function isCanonicalPointY(encoded)
    if type(encoded) ~= "string" or #encoded ~= 32 then
        return false
    end
    if band(encoded:byte(32), 0x7f) ~= 0x7f then
        return true
    end
    for i = 31, 2, -1 do
        if encoded:byte(i) ~= 0xff then
            return true
        end
    end
    return encoded:byte(1) < 0xed
end

local function isCanonicalScalarS(s_bytes)
    if type(s_bytes) ~= "string" or #s_bytes ~= 32 then
        return false
    end
    for i = 32, 1, -1 do
        local sb = s_bytes:byte(i)
        local lb = ED25519_ORDER_L_LE[i]
        if sb < lb then
            return true
        end
        if sb > lb then
            return false
        end
    end
    return false
end

local function validateStrictPointBytes(pt_bytes, label)
    if type(pt_bytes) ~= "string" or #pt_bytes ~= 32 then
        return false, label .. " must be 32 bytes"
    end
    if not isCanonicalPointY(pt_bytes) then
        return false, label .. " non-canonical y >= p"
    end
    if NEG_ZERO_POINTS[pt_bytes] then
        return false, label .. " non-canonical negative-zero x"
    end
    if LOW_ORDER_POINTS[pt_bytes] then
        return false, label .. " low-order torsion point rejected"
    end
    return true
end

local function validateStrictSignatureBytes(sig_bytes)
    if type(sig_bytes) ~= "string" or #sig_bytes ~= 64 then
        return false, "signature must be 64 bytes"
    end
    local ok_r, err_r = validateStrictPointBytes(sig_bytes:sub(1, 32), "signature R")
    if not ok_r then
        return false, err_r
    end
    if not isCanonicalScalarS(sig_bytes:sub(33, 64)) then
        return false, "malleable signature scalar S >= L"
    end
    return true
end

-- ============================================================================
-- Pure-LuaJIT RFC 8032 Ed25519 Verifier (Zero C Dependency, softfp Safe)
-- ============================================================================

local function gfNew(init0)
    local r = {}
    for i = 0, 15 do
        r[i] = 0
    end
    if init0 then
        r[0] = init0
    end
    return r
end

local function gfCarry(o)
    for i = 0, 15 do
        o[i] = o[i] + 65536
        local c = math.floor(o[i] / 65536)
        if i < 15 then
            o[i + 1] = o[i + 1] + (c - 1)
        else
            o[0] = o[0] + 38 * (c - 1)
        end
        o[i] = o[i] - c * 65536
    end
end

local function gfAdd(a, b)
    local o = {}
    for i = 0, 15 do
        o[i] = a[i] + b[i]
    end
    return o
end

local function gfSub(a, b)
    local o = {}
    for i = 0, 15 do
        o[i] = a[i] - b[i]
    end
    return o
end

local function gfMul(a, b)
    local t = {}
    for i = 0, 30 do
        t[i] = 0
    end
    for i = 0, 15 do
        local ai = a[i]
        for j = 0, 15 do
            t[i + j] = t[i + j] + ai * b[j]
        end
    end
    local o = {}
    for i = 0, 14 do
        o[i] = t[i] + 38 * t[i + 16]
    end
    o[15] = t[15]
    gfCarry(o)
    gfCarry(o)
    return o
end

local function gfSq(a)
    return gfMul(a, a)
end

local function gfPack(n)
    local t = {}
    for i = 0, 15 do
        t[i] = n[i]
    end
    gfCarry(t)
    gfCarry(t)
    gfCarry(t)
    local m = {}
    for pass = 1, 2 do
        local borrow = 0
        m[0] = t[0] - 0xffed
        if m[0] < 0 then
            m[0] = m[0] + 65536
            borrow = 1
        end
        for i = 1, 14 do
            m[i] = t[i] - 0xffff - borrow
            if m[i] < 0 then
                m[i] = m[i] + 65536
                borrow = 1
            else
                borrow = 0
            end
        end
        m[15] = t[15] - 0x7fff - borrow
        if m[15] >= 0 then
            for i = 0, 15 do
                t[i] = m[i]
            end
        end
    end
    local bytes = {}
    for i = 0, 15 do
        bytes[#bytes + 1] = string.char(t[i] % 256, math.floor(t[i] / 256))
    end
    return table.concat(bytes)
end

local function gfUnpack(s)
    local o = {}
    for i = 0, 15 do
        o[i] = s:byte(2 * i + 1) + 256 * s:byte(2 * i + 2)
    end
    o[15] = o[15] % 32768
    return o
end

local function gfInv(i_val)
    local c = i_val
    for a = 253, 0, -1 do
        c = gfSq(c)
        if a ~= 2 and a ~= 4 then
            c = gfMul(c, i_val)
        end
    end
    return c
end

local function gfPow2523(i_val)
    local c = i_val
    for a = 250, 0, -1 do
        c = gfSq(c)
        if a ~= 1 then
            c = gfMul(c, i_val)
        end
    end
    return c
end

local GF_ZERO = gfNew(0)
local GF_ONE = gfNew(1)
local GF_D = {
    0x78a3, 0x1359, 0x4dca, 0x75eb, 0xd8ab, 0x4141, 0x0a4d, 0x0070,
    0xe898, 0x7779, 0x4079, 0x8cc7, 0xfe73, 0x2b6f, 0x6cee, 0x5203,
}
GF_D[0] = GF_D[1]; for idx = 1, 15 do GF_D[idx] = GF_D[idx + 1] end; GF_D[16] = nil

local GF_D2 = {
    0xf159, 0x26b2, 0x9b94, 0xebd6, 0xb156, 0x8283, 0x149a, 0x00e0,
    0xd130, 0xeef3, 0x80f2, 0x198e, 0xfce7, 0x56df, 0xd9dc, 0x2406,
}
GF_D2[0] = GF_D2[1]; for idx = 1, 15 do GF_D2[idx] = GF_D2[idx + 1] end; GF_D2[16] = nil

local GF_I = {
    0xa0b0, 0x4a0e, 0x1b27, 0xc4ee, 0xe478, 0xad2f, 0x1806, 0x2f43,
    0xd7a7, 0x3dfb, 0x0099, 0x2b4d, 0xdf0b, 0x4fc1, 0x2480, 0x2b83,
}
GF_I[0] = GF_I[1]; for idx = 1, 15 do GF_I[idx] = GF_I[idx + 1] end; GF_I[16] = nil

local GF_BX = {
    0xd51a, 0x8f25, 0x2d60, 0xc956, 0xa7b2, 0x9525, 0xc760, 0x692c,
    0xdc5c, 0xfdd6, 0xe231, 0xc0a4, 0x53fe, 0xcd6e, 0x36d3, 0x2169,
}
GF_BX[0] = GF_BX[1]; for idx = 1, 15 do GF_BX[idx] = GF_BX[idx + 1] end; GF_BX[16] = nil

local GF_BY = {
    0x6658, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
    0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
}
GF_BY[0] = GF_BY[1]; for idx = 1, 15 do GF_BY[idx] = GF_BY[idx + 1] end; GF_BY[16] = nil

local ED_BASE = { GF_BX, GF_BY, GF_ONE, gfMul(GF_BX, GF_BY) }
local ZERO_BYTES_32 = string.rep("\0", 32)

local function pointAdd(p, q)
    local a = gfMul(gfSub(p[2], p[1]), gfSub(q[2], q[1]))
    local b = gfMul(gfAdd(p[2], p[1]), gfAdd(q[2], q[1]))
    local c = gfMul(gfMul(p[4], q[4]), GF_D2)
    local d = gfMul(p[3], q[3])
    d = gfAdd(d, d)
    local e = gfSub(b, a)
    local f = gfSub(d, c)
    local g = gfAdd(d, c)
    local h = gfAdd(b, a)
    return { gfMul(e, f), gfMul(h, g), gfMul(g, f), gfMul(e, h) }
end

local function scalarMult(q, s_bytes)
    local p = { GF_ZERO, GF_ONE, GF_ONE, GF_ZERO }
    local cur = q
    for i = 1, 32 do
        local byte_val = s_bytes:byte(i)
        for bit_idx = 0, 7 do
            if band(rshift(byte_val, bit_idx), 1) == 1 then
                p = pointAdd(p, cur)
            end
            cur = pointAdd(cur, cur)
        end
    end
    return p
end

local function pointPack(p)
    local zi = gfInv(p[3])
    local tx = gfMul(p[1], zi)
    local ty = gfMul(p[2], zi)
    local px = gfPack(tx)
    local py = gfPack(ty)
    local sign_bit = (px:byte(1) % 2) * 128
    return py:sub(1, 31) .. string.char(bor(band(py:byte(32), 0x7f), sign_bit))
end

local function pointUnpack(s)
    local y = gfUnpack(s)
    local y2 = gfSq(y)
    local u = gfSub(y2, GF_ONE)
    local v = gfAdd(gfMul(y2, GF_D), GF_ONE)
    local v3 = gfMul(gfSq(v), v)
    local v7 = gfMul(gfSq(v3), v)
    local x = gfMul(gfMul(u, v3), gfPow2523(gfMul(u, v7)))
    local vx2 = gfMul(v, gfSq(x))
    local p_vx2 = gfPack(vx2)
    local p_u = gfPack(u)
    if p_vx2 ~= p_u then
        if p_vx2 == gfPack(gfSub(GF_ZERO, u)) then
            x = gfMul(x, GF_I)
        else
            return nil
        end
    end
    local px = gfPack(x)
    local sign = rshift(s:byte(32), 7)
    if px == ZERO_BYTES_32 and sign == 1 then
        return nil
    end
    if (px:byte(1) % 2) ~= sign then
        x = gfSub(GF_ZERO, x)
    end
    return { x, y, GF_ONE, gfMul(x, y) }
end

local function reduceModL(bytes64)
    local x = {}
    for i = 0, 63 do
        x[i] = bytes64:byte(i + 1)
    end
    for i = 63, 32, -1 do
        local carry = 0
        local k = i - 32
        for j = k, i - 13 do
            x[j] = x[j] + carry - 16 * x[i] * ED25519_ORDER_L_LE[j - k + 1]
            carry = math.floor((x[j] + 128) / 256)
            x[j] = x[j] - carry * 256
        end
        x[i - 12] = x[i - 12] + carry
        x[i] = 0
    end
    local carry = 0
    for j = 0, 31 do
        x[j] = x[j] + carry
        carry = math.floor((x[j] + 128) / 256)
        x[j] = x[j] - carry * 256
    end
    x[31] = x[31] + carry * 256
    local q = math.floor(x[31] / 16)
    carry = 0
    for j = 0, 31 do
        x[j] = x[j] + carry - q * ED25519_ORDER_L_LE[j + 1]
        carry = math.floor(x[j] / 256)
        x[j] = x[j] - carry * 256
    end
    -- At this point x is in [-L, 2L); adjust into [0, L).
    for pass = 1, 2 do
        if carry < 0 then
            local add_c = 0
            for j = 0, 31 do
                local sum = x[j] + ED25519_ORDER_L_LE[j + 1] + add_c
                x[j] = sum % 256
                add_c = math.floor(sum / 256)
            end
            carry = carry + add_c
        else
            local ge = true
            for j = 31, 0, -1 do
                local lb = ED25519_ORDER_L_LE[j + 1]
                if x[j] < lb then
                    ge = false
                    break
                elseif x[j] > lb then
                    break
                end
            end
            if not ge then
                break
            end
            local borrow = 0
            for j = 0, 31 do
                local diff = x[j] - ED25519_ORDER_L_LE[j + 1] - borrow
                if diff < 0 then
                    x[j] = diff + 256
                    borrow = 1
                else
                    x[j] = diff
                    borrow = 0
                end
            end
        end
    end
    local out = {}
    for j = 0, 31 do
        out[j + 1] = string.char(x[j] % 256)
    end
    return table.concat(out)
end

local function verifyEd25519PureLua(pub_bytes, msg, sig_bytes, opts)
    local pt_a = pointUnpack(pub_bytes)
    if not pt_a then
        return false, "public key not on Ed25519 curve"
    end
    local r_bytes = sig_bytes:sub(1, 32)
    local s_bytes = sig_bytes:sub(33, 64)
    local pt_r = pointUnpack(r_bytes)
    if not pt_r then
        return false, "signature R not on Ed25519 curve"
    end
    local force_pure_sha = type(opts) == "table" and opts.pure_lua_sha == true
    local h_bin = sha512Bin(r_bytes .. pub_bytes .. msg, force_pure_sha)
    if not h_bin or #h_bin ~= 64 then
        return false, "sha512 failed"
    end
    local k_scalar = reduceModL(h_bin)
    local neg_a = { gfSub(GF_ZERO, pt_a[1]), pt_a[2], pt_a[3], gfSub(GF_ZERO, pt_a[4]) }
    local sb = scalarMult(ED_BASE, s_bytes)
    local neg_ka = scalarMult(neg_a, k_scalar)
    local check_r = pointPack(pointAdd(sb, neg_ka))
    if check_r ~= r_bytes then
        return false, "Ed25519 signature verification failed"
    end
    return true, nil
end

-- ============================================================================
-- Native libcrypto FFI Backend (EVP_DigestVerify + LibreSSL ED25519_verify)
-- ============================================================================

local LibCryptoCache = {
    probed = false,
    lib = nil,
    evp_nid = nil,
    has_evp = false,
    has_direct = false,
}

local function probeLibCrypto(override_lib)
    if override_lib ~= nil then
        return override_lib or nil
    end
    if LibCryptoCache.probed then
        return LibCryptoCache
    end
    LibCryptoCache.probed = true
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or not ffi then
        return LibCryptoCache
    end

    -- Guard cdef calls against conflicting declarations already loaded by ffi/crypto_h.
    pcall(ffi.cdef, [[
        typedef struct evp_pkey_st EVP_PKEY;
        typedef struct evp_md_ctx_st EVP_MD_CTX;
        typedef struct evp_md_st EVP_MD;
        typedef struct engine_st ENGINE;
    ]])
    pcall(ffi.cdef, [[
        int OBJ_txt2nid(const char *s);
        EVP_PKEY *EVP_PKEY_new_raw_public_key(int type, ENGINE *e, const unsigned char *key, size_t keylen);
        void EVP_PKEY_free(EVP_PKEY *pkey);
        EVP_MD_CTX *EVP_MD_CTX_new(void);
        void EVP_MD_CTX_free(EVP_MD_CTX *ctx);
        int EVP_DigestVerifyInit(EVP_MD_CTX *ctx, void **pctx, const EVP_MD *type, ENGINE *e, EVP_PKEY *pkey);
        int EVP_DigestVerify(EVP_MD_CTX *ctx, const unsigned char *sigret, size_t siglen,
                             const unsigned char *tbs, size_t tbslen);
    ]])
    pcall(ffi.cdef, [[
        int ED25519_verify(const uint8_t *message, size_t message_len,
                           const uint8_t signature[64], const uint8_t public_key[32]);
    ]])

    local lib = nil
    if type(ffi.loadlib) == "function" then
        local versions = { "57", "3", "1.1", false }
        for i = 1, #versions do
            local ok_l, loaded
            if versions[i] then
                ok_l, loaded = pcall(ffi.loadlib, "crypto", versions[i])
            else
                ok_l, loaded = pcall(ffi.loadlib, "crypto")
            end
            if ok_l and loaded ~= nil then
                lib = loaded
                break
            end
        end
    end
    if not lib then
        local candidates = { "libcrypto.so.57", "libcrypto.so.3", "libcrypto.so.1.1", "crypto" }
        for i = 1, #candidates do
            local ok_l, loaded = pcall(ffi.load, candidates[i])
            if ok_l and loaded then
                lib = loaded
                break
            end
        end
    end
    if not lib then
        return LibCryptoCache
    end

    LibCryptoCache.lib = lib
    local ok_nid, nid = pcall(function()
        local n = lib.OBJ_txt2nid("1.3.101.112")
        if n == 0 then n = lib.OBJ_txt2nid("ED25519") end
        if n == 0 then n = lib.OBJ_txt2nid("Ed25519") end
        return n
    end)
    if ok_nid and type(nid) == "number" and nid > 0 then
        local ok_syms = pcall(function()
            return lib.EVP_PKEY_new_raw_public_key and lib.EVP_PKEY_free
                and lib.EVP_MD_CTX_new and lib.EVP_MD_CTX_free
                and lib.EVP_DigestVerifyInit and lib.EVP_DigestVerify
        end)
        if ok_syms then
            LibCryptoCache.evp_nid = nid
            LibCryptoCache.has_evp = true
        end
    end
    local ok_dir = pcall(function()
        return lib.ED25519_verify
    end)
    if ok_dir then
        LibCryptoCache.has_direct = true
    end
    return LibCryptoCache
end

local function verifyEd25519LibCrypto(pub_bytes, msg, sig_bytes, opts)
    local info = probeLibCrypto(type(opts) == "table" and opts._libcrypto or nil)
    if type(info) ~= "table" or not info.lib then
        return nil, "libcrypto_unavailable"
    end
    local lib = info.lib
    if info.has_evp and info.evp_nid then
        local pkey = nil
        local ctx = nil
        local ok_call, rc = pcall(function()
            pkey = lib.EVP_PKEY_new_raw_public_key(info.evp_nid, nil, pub_bytes, 32)
            if pkey == nil then
                return -2
            end
            ctx = lib.EVP_MD_CTX_new()
            if ctx == nil then
                return -3
            end
            if lib.EVP_DigestVerifyInit(ctx, nil, nil, nil, pkey) ~= 1 then
                return -4
            end
            return lib.EVP_DigestVerify(ctx, sig_bytes, 64, msg, #msg)
        end)
        -- Always free EVP_MD_CTX and EVP_PKEY on normal, early-return, and error paths (§1.1).
        if ctx ~= nil then
            pcall(lib.EVP_MD_CTX_free, ctx)
        end
        if pkey ~= nil then
            pcall(lib.EVP_PKEY_free, pkey)
        end
        if ok_call and (rc == 1 or rc == 0) then
            if rc == 1 then
                return true, nil
            end
            return false, "Ed25519 signature verification failed"
        end
        -- Negative internal error codes fall through to direct ED25519_verify or pure Lua fallback.
    end
    if info.has_direct then
        local ok_d, rc_d = pcall(lib.ED25519_verify, msg, #msg, sig_bytes, pub_bytes)
        if ok_d and (rc_d == 1 or rc_d == 0) then
            if rc_d == 1 then
                return true, nil
            end
            return false, "Ed25519 signature verification failed"
        end
    end
    return nil, "libcrypto_ed25519_unavailable"
end

function ReleaseCrypto.verifyEd25519(pub_bytes, msg, sig_bytes, opts)
    local o = type(opts) == "table" and opts or {}
    local ok_pk, err_pk = validateStrictPointBytes(pub_bytes, "public key")
    if not ok_pk then
        return false, err_pk, "precheck"
    end
    local ok_sig, err_sig = validateStrictSignatureBytes(sig_bytes)
    if not ok_sig then
        return false, err_sig, "precheck"
    end
    if type(msg) ~= "string" then
        return false, "message must be string", "precheck"
    end

    local backend = o.backend or "auto"
    if backend == "pure_lua" then
        local ok_p, err_p = verifyEd25519PureLua(pub_bytes, msg, sig_bytes, o)
        return ok_p, err_p, "pure_lua"
    end
    if backend == "libcrypto" then
        local ok_c, err_c = verifyEd25519LibCrypto(pub_bytes, msg, sig_bytes, o)
        if ok_c == nil then
            return false, err_c or "libcrypto_unavailable", "libcrypto"
        end
        return ok_c, err_c, "libcrypto"
    end
    -- Auto: try native libcrypto first, seamlessly fall back to pure-LuaJIT RFC 8032.
    local ok_c, err_c = verifyEd25519LibCrypto(pub_bytes, msg, sig_bytes, o)
    if ok_c ~= nil then
        return ok_c, err_c, "libcrypto"
    end
    local ok_p, err_p = verifyEd25519PureLua(pub_bytes, msg, sig_bytes, o)
    return ok_p, err_p, "pure_lua"
end

-- ============================================================================
-- SHA256SUMS, MA-REL-SIG-V1 / JSON Envelope, and Canonical Preimage Verifier
-- ============================================================================

function ReleaseCrypto.buildCanonicalPreimage(repo, tag, raw_sha256sums, opts)
    local ok_r, err_r = ReleaseCrypto.validateRepo(repo, type(opts) == "table" and opts.allowed_repos or nil)
    if not ok_r then
        return nil, nil, err_r
    end
    local ok_t, err_t = ReleaseCrypto.validateTag(tag)
    if not ok_t then
        return nil, nil, err_t
    end
    if type(raw_sha256sums) ~= "string" or #raw_sha256sums == 0 then
        return nil, nil, "empty SHA256SUMS manifest"
    end
    if #raw_sha256sums > ReleaseCrypto.MAX_MANIFEST_BYTES then
        return nil, nil, "SHA256SUMS exceeds max size"
    end
    local sum_hex = ReleaseCrypto.sha256Hex(raw_sha256sums, opts)
    local preimage = string.format(
        "%s\nrepo=%s\ntag=%s\nsha256sums_sha256=%s\n",
        ReleaseCrypto.DOMAIN,
        repo,
        tag,
        sum_hex
    )
    return preimage, sum_hex, nil
end

function ReleaseCrypto.parseSha256Sums(raw)
    if type(raw) ~= "string" or #raw == 0 then
        return nil, "empty SHA256SUMS manifest"
    end
    if #raw > ReleaseCrypto.MAX_MANIFEST_BYTES then
        return nil, "SHA256SUMS exceeds max size"
    end
    if raw:find("\0", 1, true) then
        return nil, "invalid NUL byte in SHA256SUMS"
    end
    local entries = {}
    local count = 0
    local norm = raw:gsub("\r\n", "\n") .. "\n"
    for line in norm:gmatch("([^\n]*)\n") do
        local trimmed = trim(line)
        if trimmed ~= "" then
            local parts = {}
            for tok in trimmed:gmatch("%S+") do
                parts[#parts + 1] = tok
            end
            if #parts ~= 2 then
                return nil, "malformed SHA256SUMS line"
            end
            local digest = string.lower(parts[1])
            if not isLowerHex64(digest) then
                return nil, "invalid sha256 digest in SHA256SUMS"
            end
            local fname = parts[2]:gsub("^%*", "")
            local ok_n, err_n = ReleaseCrypto.validateSafeAssetBasename(fname)
            if not ok_n then
                return nil, err_n
            end
            if entries[fname] ~= nil then
                return nil, "duplicate asset in SHA256SUMS: " .. fname
            end
            entries[fname] = digest
            count = count + 1
        end
    end
    if count == 0 then
        return nil, "empty SHA256SUMS manifest"
    end
    return entries, nil
end

local function decodeSignatureValue(raw)
    local s = trim(raw)
    if #s == 128 and s:match("^[0-9A-Fa-f]+$") then
        local b = hexToBin(s)
        if b and #b == 64 then
            return b, nil
        end
    elseif #s == 88 then
        local b = base64DecodeStrict(s)
        if b and #b == 64 then
            return b, nil
        end
    end
    return nil, "malformed Ed25519 signature encoding"
end

local function finalizeEnvelope(env, opts)
    local ok_k, err_k = ReleaseCrypto.validateKeyId(env.key_id)
    if not ok_k then return nil, err_k end
    local ok_r, err_r = ReleaseCrypto.validateRepo(env.repo, type(opts) == "table" and opts.allowed_repos or nil)
    if not ok_r then return nil, err_r end
    local ok_t, err_t = ReleaseCrypto.validateTag(env.tag)
    if not ok_t then return nil, err_t end
    if env.file ~= ReleaseCrypto.DEFAULT_MANIFEST_FILENAME then
        return nil, "envelope File must be SHA256SUMS"
    end
    if not isLowerHex64(env.sha256) then
        return nil, "envelope SHA256 must be 64 lowercase hex chars"
    end
    local sig_bytes, sig_err = decodeSignatureValue(env.sig_hex)
    if not sig_bytes then
        return nil, sig_err
    end
    env.sig_bytes = sig_bytes
    env.sig_hex = binToHex(sig_bytes)
    return env, nil
end

local function parseStrictFlatJsonStringMap(s)
    local pos = 1
    local len = #s
    local function skipWs()
        while pos <= len do
            local c = s:byte(pos)
            if c == 32 or c == 9 or c == 10 or c == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end
    local function readStr()
        if s:byte(pos) ~= 34 then return nil, "expected JSON string" end
        pos = pos + 1
        local out = {}
        while pos <= len do
            local c = s:byte(pos)
            if c == 34 then
                pos = pos + 1
                return table.concat(out), nil
            elseif c == 92 then
                pos = pos + 1
                if pos > len then return nil, "unterminated escape" end
                local esc = s:sub(pos, pos)
                pos = pos + 1
                if esc == '"' or esc == "\\" or esc == "/" then
                    out[#out + 1] = esc
                elseif esc == "n" then out[#out + 1] = "\n"
                elseif esc == "r" then out[#out + 1] = "\r"
                elseif esc == "t" then out[#out + 1] = "\t"
                else return nil, "unsupported JSON escape" end
            elseif c < 32 then
                return nil, "control char in JSON string"
            else
                out[#out + 1] = string.char(c)
                pos = pos + 1
            end
        end
        return nil, "unterminated JSON string"
    end
    skipWs()
    if s:byte(pos) ~= 123 then return nil, "expected JSON object" end
    pos = pos + 1
    local map = {}
    local first = true
    while true do
        skipWs()
        if s:byte(pos) == 125 then
            pos = pos + 1
            break
        end
        if not first then
            if s:byte(pos) ~= 44 then return nil, "expected comma in JSON object" end
            pos = pos + 1
            skipWs()
        end
        first = false
        local k, ke = readStr()
        if not k then return nil, ke end
        if map[k] ~= nil then return nil, "duplicate JSON key: " .. k end
        skipWs()
        if s:byte(pos) ~= 58 then return nil, "expected colon in JSON object" end
        pos = pos + 1
        skipWs()
        local v, ve = readStr()
        if not v then return nil, ve end
        map[k] = v
    end
    skipWs()
    if pos <= len then return nil, "trailing data after JSON object" end
    return map, nil
end

function ReleaseCrypto.parseEnvelope(raw, opts)
    if type(raw) ~= "string" or #raw == 0 or #raw > ReleaseCrypto.MAX_ENVELOPE_BYTES then
        return nil, "invalid envelope size"
    end
    if raw:find("\0", 1, true) then
        return nil, "NUL byte forbidden in envelope"
    end
    local trimmed = trim(raw)
    if trimmed == "" then
        return nil, "empty envelope"
    end
    if trimmed:sub(1, 1) == "{" then
        local map, jerr = parseStrictFlatJsonStringMap(trimmed)
        if not map then
            return nil, "malformed JSON envelope: " .. tostring(jerr)
        end
        local allowed_keys = {
            schema = true, repo = true, tag = true, keyId = true,
            signedAt = true, file = true, sha256sumsSha256 = true, signature = true,
        }
        for k in pairs(map) do
            if not allowed_keys[k] then
                return nil, "unknown JSON envelope field: " .. tostring(k)
            end
        end
        if trim(map.schema) ~= ReleaseCrypto.DOMAIN then
            return nil, "unsupported JSON envelope schema"
        end
        return finalizeEnvelope({
            schema = trim(map.schema),
            key_id = trim(map.keyId),
            repo = trim(map.repo),
            tag = trim(map.tag),
            file = (map.file and trim(map.file) ~= "") and trim(map.file) or ReleaseCrypto.DEFAULT_MANIFEST_FILENAME,
            sha256 = string.lower(trim(map.sha256sumsSha256)),
            sig_hex = trim(map.signature),
            signed_at = map.signedAt and trim(map.signedAt) or nil,
        }, opts)
    end

    local norm = raw:gsub("\r\n", "\n")
    local lines = {}
    for line in (norm .. "\n"):gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line
    end
    while #lines > 0 and trim(lines[#lines]) == "" do
        lines[#lines] = nil
    end
    if #lines < 2 or trim(lines[1]) ~= ReleaseCrypto.ENVELOPE_HEADER then
        return nil, "missing MA-REL-SIG-V1 header"
    end
    local seen = {}
    local env = { schema = ReleaseCrypto.ENVELOPE_HEADER }
    for i = 2, #lines do
        local ln = lines[i]
        if trim(ln) == "" then
            return nil, "blank line inside envelope"
        end
        local colon = ln:find(":", 1, true)
        if not colon or colon <= 1 then
            return nil, "malformed envelope header line"
        end
        local key = trim(ln:sub(1, colon - 1))
        local val = trim(ln:sub(colon + 1))
        if val == "" then
            return nil, "empty envelope value for " .. key
        end
        if seen[key] then
            return nil, "duplicate envelope field: " .. key
        end
        seen[key] = true
        if key == "KeyID" then env.key_id = val
        elseif key == "Repo" then env.repo = val
        elseif key == "Tag" then env.tag = val
        elseif key == "File" then env.file = val
        elseif key == "SHA256" then env.sha256 = string.lower(val)
        elseif key == "Sig" then env.sig_hex = val
        elseif key == "SignedAt" then env.signed_at = val
        else return nil, "unknown envelope field: " .. key end
    end
    return finalizeEnvelope(env, opts)
end

function ReleaseCrypto.verifyReleaseManifest(raw_sha256sums, raw_envelope, expected_tag, opts)
    local o = type(opts) == "table" and opts or {}
    local ok_t, err_t = ReleaseCrypto.validateTag(expected_tag)
    if not ok_t then
        return nil, err_t
    end
    if type(raw_sha256sums) ~= "string" or #raw_sha256sums == 0 then
        return nil, "empty SHA256SUMS manifest"
    end
    if #raw_sha256sums > ReleaseCrypto.MAX_MANIFEST_BYTES then
        return nil, "SHA256SUMS exceeds max size"
    end
    local env, env_err = ReleaseCrypto.parseEnvelope(raw_envelope, o)
    if not env then
        return nil, env_err
    end
    if type(o.expected_repo) == "string" and o.expected_repo ~= "" and env.repo ~= o.expected_repo then
        return nil, "envelope repo mismatch"
    end
    if env.tag ~= expected_tag then
        return nil, "envelope tag mismatch"
    end
    local actual_sum = ReleaseCrypto.sha256Hex(raw_sha256sums, o)
    if env.sha256 ~= actual_sum then
        return nil, "envelope SHA256 does not match SHA256SUMS bytes"
    end
    local keyring = type(o.trusted_keys) == "table" and o.trusted_keys or ReleaseCrypto.trustedPublicKeys()
    local pub_hex = keyring[env.key_id]
    if type(pub_hex) ~= "string" or #trim(pub_hex) ~= 64 then
        return nil, "unknown or invalid release signing key_id: " .. tostring(env.key_id)
    end
    local pub_bytes = hexToBin(trim(pub_hex))
    if not pub_bytes or #pub_bytes ~= 32 then
        return nil, "malformed trusted public key hex"
    end
    local preimage, pre_sum, pre_err = ReleaseCrypto.buildCanonicalPreimage(env.repo, env.tag, raw_sha256sums, o)
    if not preimage then
        return nil, pre_err
    end
    if pre_sum ~= actual_sum then
        return nil, "internal sha256 mismatch"
    end
    local sig_ok, sig_err, backend_used = ReleaseCrypto.verifyEd25519(pub_bytes, preimage, env.sig_bytes, o)
    if not sig_ok then
        return nil, sig_err or "Ed25519 signature verification failed"
    end
    local entries, parse_err = ReleaseCrypto.parseSha256Sums(raw_sha256sums)
    if not entries then
        return nil, parse_err
    end
    return {
        envelope = env,
        entries = entries,
        backend = backend_used,
    }, nil
end

return ReleaseCrypto
