--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Server-side E-Ink image offload v1 (contract v1.2) & koreader.* cloud-settings
protocol client:
- Parses `/admin/api/auth/status` capability advertisements (`eink_offload_v1`,
  `koreader_settings`).
- Sanitizes device IDs strictly to `^koreader\.device\.[a-zA-Z0-9._-]+$`
  without path-traversal `..` segments, falling back to persisted or random
  16-char lowercase hex IDs.
- Recursively strips local-only secret/transport fields before cloud sync.
- Builds deterministic per-slot offload query plans & collision-free raw-cache
  keys (Q2A auto preset, manual-levels avoidance, Screen.night_mode decoupling,
  un-swapped physical viewport dimensions under rotation).
- Parses `X-MA-*` offload response headers case-insensitively with 100% local
  pipeline fallback when headers are absent, `"none"`, or `Fallback: 1`.
--]]--

-- INVARIANT(§1.1, §1.3, §1.5)

local OffloadClient = {}

-- Locked constants (registered in docs/DECISIONS.md AT-14).
OffloadClient.DEVICE_ID_MAX_LEN = 64
OffloadClient.MODES = { "auto", "crisp_bw", "balanced", "fast", "custom", "off" }
OffloadClient.ANTI_MOIRE_MODES = { "auto", "pure", "strong", "off" }
OffloadClient.DITHER_MODES = { "floyd16", "atkinson16", "bayer16", "none", "preset" }
OffloadClient.SHARPEN_MODES = { "standard", "soft", "strong", "off" }

local DEFAULT_MAX_EDGE = 3200
local DEFAULT_MAX_PIXELS = 40000000
local MIN_EDGE = 64
local MAX_SETTING_KEY_LEN = 256
local DEFAULT_SPREAD_ASPECT_THRESHOLD = 1.15

local VALID_MODES = {
    auto = true,
    crisp_bw = true,
    balanced = true,
    fast = true,
    custom = true,
    off = true,
}

local VALID_PRESETS = {
    balanced = true,
    crisp_bw = true,
    fast = true,
    custom = true,
}

local VALID_RESAMPLERS = {
    catmullrom = true,
    bicubic = true,
    mitchell = true,
    lanczos3 = true,
    spline36 = true,
    area = true,
    bilinear = true,
}

local VALID_DITHERS = {
    none = true,
    floyd16 = true,
    atkinson16 = true,
    bayer16 = true,
}

local VALID_CONFIG_DITHERS = {
    none = true,
    floyd16 = true,
    atkinson16 = true,
    bayer16 = true,
    preset = true,
}

local VALID_ANTI_MOIRE = {
    auto = true,
    pure = true,
    strong = true,
    off = true,
}

local VALID_SHARPEN = {
    standard = true,
    soft = true,
    strong = true,
    off = true,
}

local VALID_FORMATS = {
    auto = true,
    png = true,
    jpeg = true,
}

-- 100% coverage of schema_manifest.json forbiddenLocalOnlyFields + remote_control_enabled.
OffloadClient.FORBIDDEN_LOCAL_ONLY_FIELDS = {
    api_key = true,
    proxy_mode = true,
    proxy_url = true,
    proxy_username = true,
    proxy_password = true,
    insecure_tls = true,
    remote_control_enabled = true,
}

-- ============================================================================
-- Internal Pure Helpers
-- ============================================================================

local function trimStr(val)
    if type(val) ~= "string" then
        return ""
    end
    return val:match("^%s*(.-)%s*$") or ""
end

local function clampInt(val, lo, hi)
    local n = math.floor(tonumber(val) or lo)
    if n < lo then
        return lo
    end
    if n > hi then
        return hi
    end
    return n
end

local function clamp01(val)
    local n = tonumber(val)
    if not n or n ~= n or n <= 0 then
        return 0.0
    end
    if n >= 1.0 then
        return 1.0
    end
    return n
end

local function normalizeRotation(deg)
    local n = math.floor(tonumber(deg) or 0) % 360
    if n < 0 then
        n = n + 360
    end
    if n == 90 or n == 180 or n == 270 then
        return n
    end
    return 0
end

local function copyStringArray(src)
    local out = {}
    local set = {}
    if type(src) == "table" then
        for i = 1, #src do
            if type(src[i]) == "string" and src[i] ~= "" then
                out[#out + 1] = src[i]
                set[src[i]] = true
            end
        end
    end
    return out, set
end

local function deepCopy(val, depth)
    if type(val) ~= "table" then
        return val
    end
    local d = (depth or 0) + 1
    if d > 32 then
        return {}
    end
    local out = {}
    for k, v in pairs(val) do
        out[k] = deepCopy(v, d)
    end
    return out
end

local function getHeaderCI(headers, lower_name)
    if type(headers) ~= "table" then
        return nil
    end
    for k, v in pairs(headers) do
        if type(k) == "string" and string.lower(k) == lower_name then
            if type(v) == "table" then
                if #v > 0 then
                    return tostring(v[#v])
                end
                return nil
            end
            return tostring(v)
        end
    end
    return nil
end

local function parseSizePair(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local s = trimStr(raw)
    local ws, hs = s:match("^(%d+)[xX](%d+)$")
    if not ws or not hs then
        return nil
    end
    local w = tonumber(ws)
    local h = tonumber(hs)
    if not w or not h or w <= 0 or h <= 0 then
        return nil
    end
    return { w = math.floor(w), h = math.floor(h) }
end

local function parseCropRectHeader(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local s = trimStr(raw)
    local xs, ys, ws, hs = s:match("^(%d+),(%d+),(%d+),(%d+)$")
    if not xs or not ys or not ws or not hs then
        return nil
    end
    local x = tonumber(xs)
    local y = tonumber(ys)
    local w = tonumber(ws)
    local h = tonumber(hs)
    if not x or not y or not w or not h or w <= 0 or h <= 0 then
        return nil
    end
    return { x = math.floor(x), y = math.floor(y), w = math.floor(w), h = math.floor(h) }
end

local function defaultRandHex16()
    local fh = io.open("/dev/urandom", "rb")
    if fh then
        local bytes = fh:read(8)
        fh:close()
        if type(bytes) == "string" and #bytes == 8 then
            local hex = {}
            for i = 1, 8 do
                hex[i] = string.format("%02x", bytes:byte(i))
            end
            return table.concat(hex)
        end
    end
    -- Fallback mix when /dev/urandom is unavailable (always 16 lowercase hex chars).
    local seed_str = tostring(os.time()) .. ":" .. tostring(os.clock()) .. ":" .. tostring({})
    local h1, h2 = 2166136261, 3735928559
    for i = 1, #seed_str do
        local b = seed_str:byte(i)
        h1 = ((h1 * 16777619) + b) % 4294967296
        h2 = ((h2 * 1103515245) + b + 12345) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

local function cleanDeviceIdCandidate(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local s = trimStr(raw)
    if s == "" then
        return nil
    end
    -- 1. Replace every non-[A-Za-z0-9._-] character with '_'.
    s = s:gsub("[^A-Za-z0-9%.%_%-]", "_")
    -- 2. Repeatedly collapse consecutive ".." into "_" to prevent path-traversal rejection.
    while s:find("..", 1, true) do
        s = s:gsub("%.%.", "_")
    end
    -- 3. Trim leading/trailing '.', '_', and whitespace; clamp length <= DEVICE_ID_MAX_LEN.
    s = s:gsub("^[%._%s]+", ""):gsub("[%._%s]+$", "")
    if #s > OffloadClient.DEVICE_ID_MAX_LEN then
        s = s:sub(1, OffloadClient.DEVICE_ID_MAX_LEN)
        s = s:gsub("[%.]+$", "")
    end
    if s == "" or s:find("..", 1, true) or not s:match("^[A-Za-z0-9%.%_%-]+$") then
        return nil
    end
    return s
end

local function buildDeterministicSig(query)
    if type(query) ~= "table" then
        return ""
    end
    local keys = {}
    for k in pairs(query) do
        if type(k) == "string" and query[k] ~= nil then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        parts[i] = k .. "=" .. tostring(query[k])
    end
    return table.concat(parts, "&")
end

-- ============================================================================
-- 1. Capabilities Parsing & koreader.* Key Validation
-- ============================================================================

--- Parse `/admin/api/auth/status` `capabilities` table into normalized flags and limits.
function OffloadClient.parseCapabilities(caps_tbl)
    local caps = nil
    if type(caps_tbl) == "table" then
        if caps_tbl.koreader_settings == nil and caps_tbl.eink_offload_v1 == nil
            and type(caps_tbl.capabilities) == "table" then
            caps = caps_tbl.capabilities
        else
            caps = caps_tbl
        end
    end
    caps = type(caps) == "table" and caps or {}

    local eov1 = type(caps.eink_offload_v1) == "table" and caps.eink_offload_v1 or nil
    local ver = eov1 and tonumber(eov1.version) or 0
    local offload_enabled = (eov1 ~= nil and eov1.enabled == true and ver == 1)
    local raw_rev = eov1 and tonumber(eov1.pipeline_rev) or nil
    local pipeline_rev = (raw_rev and raw_rev >= 1) and math.floor(raw_rev) or 1

    local presets, presets_set = copyStringArray(eov1 and eov1.presets)
    local ops, ops_set = copyStringArray(eov1 and eov1.ops)
    local dithers, dithers_set = copyStringArray(eov1 and eov1.dithers)
    local resamplers, resamplers_set = copyStringArray(eov1 and eov1.resamplers)
    local formats = copyStringArray(eov1 and eov1.formats)
    local endpoints = copyStringArray(eov1 and eov1.endpoints)
    local applied_ops_tokens = copyStringArray(eov1 and eov1.applied_ops_tokens)

    local max_edge = eov1 and tonumber(eov1.max_edge) or nil
    if not max_edge or max_edge < MIN_EDGE then
        max_edge = DEFAULT_MAX_EDGE
    else
        max_edge = math.floor(max_edge)
    end

    local max_pixels = eov1 and tonumber(eov1.max_pixels) or nil
    if not max_pixels or max_pixels < (MIN_EDGE * MIN_EDGE) then
        max_pixels = DEFAULT_MAX_PIXELS
    else
        max_pixels = math.floor(max_pixels)
    end

    return {
        koreader_settings = (caps.koreader_settings == true),
        offload_enabled = offload_enabled,
        version = ver,
        pipeline_rev = pipeline_rev,
        presets = presets,
        presets_set = presets_set,
        ops = ops,
        ops_set = ops_set,
        dithers = dithers,
        dithers_set = dithers_set,
        resamplers = resamplers,
        resamplers_set = resamplers_set,
        formats = formats,
        endpoints = endpoints,
        applied_ops_tokens = applied_ops_tokens,
        max_edge = max_edge,
        max_pixels = max_pixels,
    }
end

--- Resolve parsed capabilities from an ApiClient / PageDataSource pair.
function OffloadClient.resolveClientCapabilities(api_client, page_source)
    local client = type(api_client) == "table" and api_client
        or (type(page_source) == "table" and type(page_source.api_client) == "table"
            and page_source.api_client)
        or nil
    if type(client) ~= "table" then
        return OffloadClient.parseCapabilities(nil)
    end
    if type(client.parsed_capabilities) == "table"
        and client.parsed_capabilities.offload_enabled ~= nil then
        return client.parsed_capabilities
    end
    return OffloadClient.parseCapabilities(client.server_capabilities)
end

--- Validate a `koreader.*` client-settings key strictly against contract v1.2 whitelist.
function OffloadClient.isValidClientSettingKey(key)
    if type(key) ~= "string" or key == "" or #key > MAX_SETTING_KEY_LEN then
        return false
    end
    if key:find("..", 1, true) then
        return false
    end
    if key == "koreader.reader.global" then
        return true
    end
    if key:match("^koreader%.reader%.series%.[A-Za-z0-9_%-]+$") ~= nil then
        return true
    end
    if key:match("^koreader%.device%.[A-Za-z0-9%._%-]+$") ~= nil then
        return true
    end
    return false
end

-- ============================================================================
-- 2. Device ID Sanitization & Local-Only Field Stripping
-- ============================================================================

--- Sanitize a device ID to strictly fit `koreader.device.<id>` without `..` traversal.
-- Falls back to `persisted_id`, then generates a 16-char lowercase hex random ID.
-- @tparam string|nil raw_id
-- @tparam string|nil persisted_id
-- @tparam function|nil rand_hex_fn optional 16-char lowercase hex generator for tests
-- @treturn string clean_id
-- @treturn boolean generated true only when a new random ID was minted
function OffloadClient.sanitizeDeviceId(raw_id, persisted_id, rand_hex_fn)
    local clean = cleanDeviceIdCandidate(raw_id)
    if clean then
        return clean, false
    end
    local clean_persisted = cleanDeviceIdCandidate(persisted_id)
    if clean_persisted then
        return clean_persisted, false
    end
    local generated = nil
    if type(rand_hex_fn) == "function" then
        local ok, cand = pcall(rand_hex_fn, 16)
        if ok and type(cand) == "string" then
            generated = cleanDeviceIdCandidate(string.lower(cand))
        end
    end
    if not generated then
        generated = defaultRandHex16()
    end
    return generated, true
end

--- Recursively deep-copy `tbl` while stripping every forbidden local-only secret/transport field.
function OffloadClient.stripLocalOnlyFields(tbl, depth)
    if type(tbl) ~= "table" then
        return tbl
    end
    local d = (depth or 0) + 1
    if d > 32 then
        return {}
    end
    local out = {}
    for k, v in pairs(tbl) do
        local forbidden = (type(k) == "string")
            and (OffloadClient.FORBIDDEN_LOCAL_ONLY_FIELDS[string.lower(k)] == true)
        if not forbidden then
            if type(v) == "table" then
                out[k] = OffloadClient.stripLocalOnlyFields(v, d)
            else
                out[k] = v
            end
        end
    end
    return out
end

--- Normalize device `server_offload` setting into
-- `{ mode, anti_moire, dither, sharpen, anti_rainbow, custom }` (auto-migrating v0.2.0 saves).
function OffloadClient.normalizeOffloadConfig(raw)
    if raw == false then
        return {
            mode = "off",
            anti_moire = "auto",
            dither = "floyd16",
            sharpen = "standard",
            anti_rainbow = false,
            custom = {},
        }
    end
    if type(raw) == "string" then
        local m = VALID_MODES[raw] and raw or "auto"
        return {
            mode = m,
            anti_moire = "auto",
            dither = "floyd16",
            sharpen = "standard",
            anti_rainbow = false,
            custom = {},
        }
    end
    if type(raw) ~= "table" then
        return {
            mode = "auto",
            anti_moire = "auto",
            dither = "floyd16",
            sharpen = "standard",
            anti_rainbow = false,
            custom = {},
        }
    end
    local mode = "auto"
    if type(raw.mode) == "string" and VALID_MODES[raw.mode] then
        mode = raw.mode
    elseif raw.enabled == false then
        mode = "off"
    end
    local anti_moire = (type(raw.anti_moire) == "string" and VALID_ANTI_MOIRE[raw.anti_moire])
        and raw.anti_moire or "auto"
    local dither = (type(raw.dither) == "string" and VALID_CONFIG_DITHERS[raw.dither])
        and raw.dither or "floyd16"
    local sharpen = (type(raw.sharpen) == "string" and VALID_SHARPEN[raw.sharpen])
        and raw.sharpen or "standard"
    local custom = type(raw.custom) == "table" and deepCopy(raw.custom) or {}
    return {
        mode = mode,
        anti_moire = anti_moire,
        dither = dither,
        sharpen = sharpen,
        anti_rainbow = (raw.anti_rainbow == true),
        custom = custom,
    }
end

-- ============================================================================
-- 3. Per-Slot Offload Query Plan & Collision-Free Raw Cache Key Builder
-- ============================================================================

local function resolveSubrectString(slot, item)
    if type(slot) == "table" and type(slot.subrect) == "string" and trimStr(slot.subrect) ~= "" then
        return trimStr(slot.subrect)
    end
    local rect = nil
    if type(slot) == "table" and type(slot.subrect) == "table" then
        rect = slot.subrect
    elseif type(slot) == "table" and slot.kind == "strip" then
        if type(item) == "table" and type(item.crop_rect) == "table" then
            rect = item.crop_rect
        elseif type(item) == "table" and item.strip_y_ratio ~= nil and item.strip_h_ratio ~= nil then
            rect = { x = 0.0, y = item.strip_y_ratio, w = 1.0, h = item.strip_h_ratio }
        end
    elseif type(item) == "table" and type(item.crop_rect) == "table" and item.crop_rect.is_strip == true then
        rect = item.crop_rect
    end
    if type(rect) ~= "table" then
        return nil
    end
    local x = clamp01(rect.x or 0)
    local y = clamp01(rect.y or 0)
    local w = clamp01(rect.w or (1.0 - x))
    local h = clamp01(rect.h or (1.0 - y))
    if w <= 0 or h <= 0 then
        return nil
    end
    if x + w > 1.0 then
        w = math.max(0.000001, 1.0 - x)
    end
    if y + h > 1.0 then
        h = math.max(0.000001, 1.0 - y)
    end
    return string.format("%.6f,%.6f,%.6f,%.6f", x, y, w, h)
end

local function resolveSlotRotation(slot, item, eff, ctx)
    if ctx.rotate_deg ~= nil then
        return normalizeRotation(ctx.rotate_deg)
    end
    if type(item) == "table" and item.rotate_deg ~= nil then
        return normalizeRotation(item.rotate_deg)
    end
    if type(slot) == "table" and slot.rotate_deg ~= nil then
        return normalizeRotation(slot.rotate_deg)
    end
    if eff.rotate_wide_pages == true and (type(slot) ~= "table" or slot.kind == nil or slot.kind == "single") then
        local iw = type(item) == "table" and tonumber(item.width) or 0
        local ih = type(item) == "table" and tonumber(item.height) or 0
        local spread_min = tonumber(ctx.spread_aspect_threshold) or DEFAULT_SPREAD_ASPECT_THRESHOLD
        if iw and ih and iw > 0 and ih > 0 and (iw / ih) >= spread_min then
            local rev_rot = (eff.rotate_wide_180 == true) or (eff.rotate_wide_reverse == true)
            return rev_rot and 270 or 90
        end
    end
    return 0
end

local function applyCustomQueryParams(query, custom, caps)
    if type(custom) ~= "table" then
        return
    end
    local dithers_set = (type(caps) == "table" and type(caps.dithers_set) == "table") and caps.dithers_set or {}
    local resamplers_set = (type(caps) == "table" and type(caps.resamplers_set) == "table")
        and caps.resamplers_set or {}

    local descreen = tonumber(custom.descreen)
    if descreen ~= nil then
        query.descreen = clampInt(descreen, 0, 100)
    end
    if custom.descreen_adaptive ~= nil then
        query.descreen_adaptive = (custom.descreen_adaptive == true or tonumber(custom.descreen_adaptive) == 1)
            and 1 or 0
    elseif descreen ~= nil then
        -- Contract §3.1.A.1: explicit custom.descreen without descreen_adaptive uses fixed descreen.
        query.descreen_adaptive = nil
    end

    if type(custom.resample) == "string" and VALID_RESAMPLERS[custom.resample] then
        local eff_resample = custom.resample
        if eff_resample == "spline36" and not resamplers_set.spline36 then
            eff_resample = "mitchell"
        elseif eff_resample == "bilinear" and not resamplers_set.bilinear then
            eff_resample = "catmullrom"
        elseif eff_resample == "bicubic" and not resamplers_set.bicubic then
            eff_resample = "catmullrom"
        end
        if next(resamplers_set) ~= nil and not resamplers_set[eff_resample] then
            eff_resample = resamplers_set.mitchell and "mitchell"
                or (resamplers_set.catmullrom and "catmullrom" or eff_resample)
        end
        query.resample = eff_resample
    end

    local usm = tonumber(custom.usm)
    if usm ~= nil then
        query.usm = clampInt(usm, 0, 200)
    end
    local usm_r = tonumber(custom.usm_r)
    if usm_r ~= nil and usm_r > 0 then
        query.usm_r = string.format("%.3g", math.min(10, usm_r))
    end
    local usm_t = tonumber(custom.usm_t)
    if usm_t ~= nil then
        query.usm_t = clampInt(usm_t, 0, 255)
    end

    if type(custom.fmt) == "string" and VALID_FORMATS[custom.fmt] then
        query.fmt = custom.fmt
    end

    if type(custom.dither) == "string" and VALID_DITHERS[custom.dither] then
        local eff_dither = custom.dither
        if eff_dither == "atkinson16" and not dithers_set.atkinson16 then
            eff_dither = "floyd16"
        end
        if next(dithers_set) ~= nil and not dithers_set[eff_dither] then
            eff_dither = dithers_set.floyd16 and "floyd16" or "none"
        end
        query.dither = eff_dither
    elseif query.fmt == "jpeg" and custom.dither == nil then
        -- Contract §2.4.2: disable server dither when custom fmt=jpeg has no explicit dither to avoid DCT artifacts.
        query.dither = "none"
    end

    local q = tonumber(custom.q)
    if q ~= nil then
        query.q = clampInt(q, 1, 100)
    end
    if query.levels == nil and custom.auto_levels ~= nil then
        query.auto_levels = (custom.auto_levels == true or tonumber(custom.auto_levels) == 1) and 1 or 0
    end
    local gamma = tonumber(custom.gamma)
    if query.gamma == nil and gamma ~= nil and gamma > 0 and math.abs(gamma - 1.0) > 1e-4 then
        local cg = math.max(0.2, math.min(5.0, gamma))
        query.gamma = string.format("%.3g", cg)
    end
end

-- Apply 3A legacy-server antiblur fallback & 4B four-axis (anti_moire / dither / sharpen) mapping.
local function applySpatialAndDitherParams(query, offload_cfg, caps, pipeline_rev)
    local anti_moire = offload_cfg.anti_moire or "auto"
    local sharpen = offload_cfg.sharpen or "standard"
    local dither = offload_cfg.dither or "floyd16"
    local dithers_set = type(caps.dithers_set) == "table" and caps.dithers_set or {}
    local resamplers_set = type(caps.resamplers_set) == "table" and caps.resamplers_set or {}

    if pipeline_rev < 2 then
        -- 3A legacy v4.9.0 server guard: bypass preFactor*descreen blur unless user explicitly wants strong descreen.
        if anti_moire == "strong" then
            query.resample = "mitchell"
            query.descreen = 20
        elseif anti_moire == "off" then
            query.resample = "catmullrom"
            query.descreen = 0
        else
            -- "auto" and "pure" both disable legacy preFactor descreen blur cleanly.
            query.resample = "mitchell"
            query.descreen = 0
        end

        if sharpen == "off" then
            query.usm = 0
        elseif sharpen == "soft" then
            query.usm = 20
        elseif sharpen == "strong" then
            query.usm = 65
        elseif query.descreen == 0 then
            -- Avoid empty-sharpening white halos when descreen is forced off on legacy server.
            query.usm = 0
        end
    else
        -- pipeline_rev >= 2: scale-adaptive anti-moiré & full 6-kernel + Atkinson16 support.
        if anti_moire == "auto" then
            query.resample = "mitchell"
            query.descreen_adaptive = 1
            query.descreen = 25
        elseif anti_moire == "pure" then
            query.resample = "mitchell"
            query.descreen = 0
            query.usm = 0
        elseif anti_moire == "strong" then
            query.resample = "mitchell"
            query.descreen_adaptive = 0
            query.descreen = 45
        elseif anti_moire == "off" then
            query.resample = resamplers_set.bilinear and "bilinear" or "catmullrom"
            query.descreen = 0
            query.usm = 0
        end

        if sharpen == "soft" then
            query.usm = 20
        elseif sharpen == "strong" then
            query.usm = 65
        elseif sharpen == "off" then
            query.usm = 0
        elseif anti_moire == "pure" or anti_moire == "off" then
            query.usm = 0
        end
    end

    -- Monochrome / forced-grayscale 16-level server dither override (never emit grayscale dither for color frames).
    if query.gray == 1 and dither ~= "preset" and VALID_DITHERS[dither] then
        local eff_dither = dither
        if eff_dither == "atkinson16" and not dithers_set.atkinson16 then
            eff_dither = "floyd16"
        end
        query.dither = eff_dither
    end
end

--- Build per-slot server offload plan (`enabled`, `preset`, `query`, `cache_sig`, `is_sliced`, `compat_antiblur_active`).
function OffloadClient.buildSlotOffloadPlan(slot, item, eff_settings, ctx)
    local s = type(slot) == "table" and slot or {}
    local it = type(item) == "table" and item or (type(s.items) == "table" and s.items[1]) or {}
    local eff = type(eff_settings) == "table" and eff_settings or {}
    local c = type(ctx) == "table" and ctx or {}

    local caps = c.capabilities
    if type(caps) == "table" and caps.offload_enabled ~= nil then
        caps = caps
    else
        caps = OffloadClient.parseCapabilities(caps)
    end

    local raw_offload_cfg = c.offload_cfg
    if raw_offload_cfg == nil then
        raw_offload_cfg = eff.server_offload
    end
    local offload_cfg = OffloadClient.normalizeOffloadConfig(raw_offload_cfg)

    if caps.offload_enabled ~= true
        or offload_cfg.mode == "off"
        or it.raw == true
        or c.disable_offload == true
        or c.force_transcode == true then
        return {
            enabled = false,
            preset = nil,
            query = {},
            cache_sig = "",
            is_sliced = false,
            compat_antiblur_active = false,
        }
    end

    local pipeline_rev = tonumber(caps.pipeline_rev) or 1
    if pipeline_rev < 1 then
        pipeline_rev = 1
    end
    local compat_antiblur_active = (pipeline_rev < 2)

    local is_color_screen = (c.is_color_screen == true) or (c.is_color == true)
    local grayscale_mode = (eff.grayscale_mode == true)
    local want_color = is_color_screen and (not grayscale_mode)

    -- Q2A: auto selects balanced on color e-ink (when not forced grayscale) and crisp_bw on mono.
    local preset
    if offload_cfg.mode == "auto" or not VALID_PRESETS[offload_cfg.mode] then
        preset = want_color and "balanced" or "crisp_bw"
    else
        preset = offload_cfg.mode
    end
    if type(caps.presets_set) == "table" and next(caps.presets_set) ~= nil and not caps.presets_set[preset] then
        preset = (type(caps.presets) == "table" and caps.presets[1]) or "balanced"
    end

    local max_edge = tonumber(caps.max_edge) or DEFAULT_MAX_EDGE
    local max_pixels = tonumber(caps.max_pixels) or DEFAULT_MAX_PIXELS
    local sw = tonumber(c.screen_w) or (type(c.metrics) == "table" and tonumber(c.metrics.w))
        or tonumber(c.w) or 1404
    local sh = tonumber(c.screen_h) or (type(c.metrics) == "table" and tonumber(c.metrics.h))
        or tonumber(c.h) or 1872

    -- Contract §3.2: NEVER swap w/h for rotate=90/270; always pass final physical display viewport.
    local raw_w = (s.kind == "dual") and math.floor(sw / 2) or math.floor(sw)
    local raw_h = math.floor(sh)
    local target_w = clampInt(raw_w, MIN_EDGE, max_edge)
    local target_h = clampInt(raw_h, MIN_EDGE, max_edge)
    if (target_w * target_h) > max_pixels then
        local ratio = math.sqrt(max_pixels / (target_w * target_h))
        target_w = clampInt(math.floor(target_w * ratio), MIN_EDGE, max_edge)
        target_h = clampInt(math.floor(target_h * ratio), MIN_EDGE, max_edge)
    end

    local fit = "contain"
    if eff.scale_type == "fit_width" then
        fit = "width"
    elseif eff.scale_type == "fit_height" then
        fit = "height"
    elseif eff.scale_type == "original" then
        fit = "original"
    end

    local query = {
        eink = 1,
        eink_preset = preset,
        w = target_w,
        h = target_h,
        fit = fit,
        crop = (eff.auto_crop == true) and 1 or 0,
        gray = want_color and 0 or 1,
    }

    if query.gray == 0 and offload_cfg.anti_rainbow == true then
        query.anti_rainbow = 1
    end

    local subrect = resolveSubrectString(s, it)
    local half_side = s.half_side or (s.kind == "split" and it.side) or it.half_side
    if subrect ~= nil then
        query.subrect = subrect
    elseif half_side == "left" or half_side == "right" then
        query.part = half_side
    end

    local rotate_deg = resolveSlotRotation(s, it, eff, c)
    if rotate_deg == 90 or rotate_deg == 180 or rotate_deg == 270 then
        query.rotate = rotate_deg
    end

    -- Contract §5.3: NEVER emit levels when level_enabled ~= true so server preset auto_levels stays intact.
    local level_enabled
    if eff.level_enabled ~= nil then
        level_enabled = (eff.level_enabled == true)
    else
        level_enabled = (eff.levels_enabled == true)
    end
    if level_enabled then
        local black = clampInt(
            eff.level_black ~= nil and eff.level_black or (eff.levels_black_point or 12), 0, 95
        )
        local white = clampInt(
            eff.level_white ~= nil and eff.level_white or (eff.levels_white_point or 88), 5, 100
        )
        if white <= black then
            if black < 95 then
                white = black + 1
            else
                black = white - 1
            end
        end
        local center = clampInt(
            eff.level_center ~= nil and eff.level_center or (eff.levels_gamma or 46), 5, 95
        )
        query.levels = string.format("%d,%d,%d", black, white, center)

        local gamma = tonumber(eff.gamma)
        if gamma ~= nil and gamma > 0 and math.abs(gamma - 1.0) > 1e-4 then
            local cg = math.max(0.2, math.min(5.0, gamma))
            query.gamma = string.format("%.3g", cg)
        end
    end

    -- Strictly decoupled from host Screen.night_mode: only honor explicit user invert_colors.
    if eff.invert_colors == true then
        query.invert = 1
    end

    applySpatialAndDitherParams(query, offload_cfg, caps, pipeline_rev)

    if preset == "custom" then
        applyCustomQueryParams(query, offload_cfg.custom, caps)
    end

    local cache_sig = buildDeterministicSig(query)
    local is_sliced = (query.part == "left" or query.part == "right" or query.subrect ~= nil)

    return {
        enabled = true,
        preset = preset,
        query = query,
        cache_sig = cache_sig,
        is_sliced = is_sliced,
        part = query.part,
        subrect = query.subrect,
        rotate_deg = rotate_deg,
        target_w = target_w,
        target_h = target_h,
        pipeline_rev = pipeline_rev,
        compat_antiblur_active = compat_antiblur_active,
        effective_dither = query.dither,
    }
end

--- Build collision-free raw-cache key; preserves legacy format when offload is disabled.
function OffloadClient.makeRawCacheKey(book_id, page_num, offload_plan)
    local base
    if book_id ~= nil and tostring(book_id) ~= "" then
        base = tostring(book_id) .. ":" .. tostring(page_num)
    else
        base = tostring(page_num)
    end
    if type(offload_plan) == "table" and offload_plan.enabled == true
        and type(offload_plan.cache_sig) == "string" and offload_plan.cache_sig ~= "" then
        return base .. ":eink:" .. offload_plan.cache_sig
    end
    return base
end

-- ============================================================================
-- 4. Case-Insensitive Response Header Parser & Session Helpers
-- ============================================================================

--- Parse `X-MA-*` offload response headers case-insensitively.
-- Guarantees all 5 `applied_ops` booleans are `false` when headers are missing,
-- `"none"`, or `X-MA-Offload-Fallback == "1"`.
function OffloadClient.parseResponseHeaders(headers)
    local raw_ops = getHeaderCI(headers, "x-ma-applied-ops")
    local raw_orig = getHeaderCI(headers, "x-ma-orig-size")
    local raw_crop = getHeaderCI(headers, "x-ma-crop-rect")
    local raw_out = getHeaderCI(headers, "x-ma-out-size")
    local raw_preset = getHeaderCI(headers, "x-ma-offload-preset")
    local raw_fb = getHeaderCI(headers, "x-ma-offload-fallback")

    local fallback = (trimStr(raw_fb) == "1")
    local applied_ops = {
        cropped = false,
        rotated = false,
        filtered = false,
        fitted = false,
        dithered = false,
    }

    if not fallback and type(raw_ops) == "string" then
        local ops_str = string.lower(trimStr(raw_ops))
        if ops_str ~= "" and ops_str ~= "none" then
            for tok in ops_str:gmatch("[^,]+") do
                local clean = trimStr(tok)
                if applied_ops[clean] ~= nil then
                    applied_ops[clean] = true
                end
            end
        end
    end

    local preset = trimStr(raw_preset)
    if preset == "" then
        preset = nil
    end

    return {
        applied_ops = applied_ops,
        orig_size = parseSizePair(raw_orig),
        crop_rect = parseCropRectHeader(raw_crop),
        out_size = parseSizePair(raw_out),
        preset = preset,
        offload_preset = preset,
        fallback = fallback,
        offload_fallback = fallback,
    }
end

--- Build a complete PageDataSource render profile enriched with offload_plan & raw_cache_key.
function OffloadClient.buildSlotRenderProfile(slot, item, eff, metrics, ctx)
    local c = type(ctx) == "table" and ctx or {}
    local target_item = item
    if target_item == nil and type(slot) == "table" and type(slot.items) == "table" then
        if c.page_num ~= nil then
            for i = 1, #slot.items do
                if slot.items[i].page == c.page_num then
                    target_item = slot.items[i]
                    break
                end
            end
        end
        target_item = target_item or slot.items[1]
    end
    local pno = c.page_num or (type(target_item) == "table" and target_item.page) or 0
    local offload_plan = OffloadClient.buildSlotOffloadPlan(slot, target_item, eff, {
        capabilities = c.capabilities,
        screen_w = type(metrics) == "table" and metrics.w or nil,
        screen_h = type(metrics) == "table" and metrics.h or nil,
        is_color_screen = c.is_color_screen == true,
        force_transcode = c.force_transcode == true,
        spread_aspect_threshold = c.spread_aspect_threshold,
    })
    local raw_cache_key = OffloadClient.makeRawCacheKey(c.book_id, pno, offload_plan)
    local profile_ctx = {
        lane = c.lane or "interactive",
        force_transcode = c.force_transcode == true,
        render_profile_gen = c.render_profile_gen,
        offload_plan = offload_plan,
        raw_cache_key = raw_cache_key,
    }
    if type(c.build_base_profile_fn) == "function" then
        return c.build_base_profile_fn(eff, profile_ctx)
    end
    return profile_ctx
end

--- Resolve original uncropped image dimensions for lazy probing, preferring server `meta.orig_size`.
function OffloadClient.extractOriginalDimensions(meta, bytes, probe_fn)
    if type(meta) == "table" and type(meta.orig_size) == "table" then
        local ow = tonumber(meta.orig_size.w)
        local oh = tonumber(meta.orig_size.h)
        if ow and oh and ow > 0 and oh > 0 then
            return math.floor(ow), math.floor(oh)
        end
    end
    if type(probe_fn) == "function" and type(bytes) == "string" and #bytes > 0 then
        local ok, pw, ph = pcall(probe_fn, bytes)
        if ok and type(pw) == "number" and type(ph) == "number" and pw > 0 and ph > 0 then
            return math.floor(pw), math.floor(ph)
        end
    end
    return nil, nil
end

--- Merge decode options geometry metadata into decoded stash meta for `/raw` zoom back-mapping.
function OffloadClient.enrichDecodeMeta(dec_meta, decode_opts)
    local out = {}
    if type(dec_meta) == "table" then
        for k, v in pairs(dec_meta) do
            out[k] = v
        end
    end
    if type(decode_opts) == "table" then
        if decode_opts.half_rect ~= nil and out.half_rect == nil then
            out.half_rect = decode_opts.half_rect
        end
        if decode_opts.crop_rect ~= nil and out.strip_crop_rect == nil then
            out.strip_crop_rect = decode_opts.crop_rect
        end
        if out.rotate_deg == nil then
            out.rotate_deg = decode_opts.rotate_deg or 0
        end
        if out.auto_crop == nil then
            out.auto_crop = (decode_opts.auto_crop == true)
        end
        if out.applied_ops == nil and type(decode_opts.applied_ops) == "table" then
            out.applied_ops = deepCopy(decode_opts.applied_ops)
        end
    end
    return out
end

--- Sniff image MIME type and canonical extension from magic bytes with fallback.
function OffloadClient.detectMimeFromBytes(bytes, fallback_mime)
    if type(bytes) == "string" and #bytes >= 12 then
        if bytes:sub(1, 3) == "\255\216\255" then
            return "image/jpeg", ".jpg"
        elseif bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
            return "image/png", ".png"
        elseif bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
            return "image/webp", ".webp"
        elseif bytes:sub(1, 6) == "GIF87a" or bytes:sub(1, 6) == "GIF89a" then
            return "image/gif", ".gif"
        end
    end
    if type(fallback_mime) == "string" and fallback_mime ~= "" then
        if fallback_mime:find("png", 1, true) then
            return fallback_mime, ".png"
        elseif fallback_mime:find("webp", 1, true) then
            return fallback_mime, ".webp"
        end
        return fallback_mime, ".jpg"
    end
    return "image/jpeg", ".jpg"
end

--- Check whether a local decode error signals an unsupported rare format (AVIF/HEIC/JXL).
function OffloadClient.isUnsupportedFormatError(err)
    if type(err) ~= "string" or err == "" then
        return false
    end
    local low = string.lower(err)
    return low:find("unsupported", 1, true) ~= nil
        or low:find("unknown", 1, true) ~= nil
        or low:find("format", 1, true) ~= nil
end

return OffloadClient
