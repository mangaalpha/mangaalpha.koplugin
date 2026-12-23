-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Magic-byte routed low-memory FFI image decode pipeline facade assembling
-- reader/image_transforms.lua and reader/image_decoders.lua: FFI shared library
-- discovery, magic-byte sniffing & header-only dimension probing, decode router,
-- applied_ops short-circuiting seam, subregion coordinate mapping,
-- decodeAndTransform, decodeRegionCrop, and decodeCoverFile (UD-01, UD-03, UD-06).
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Low-memory FFI decoding, byte-budget planning, and coarse-grid auto-crop
-- architecture adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, commit 20be364, AGPL-3.0)
--   * KOReader (Copyright (C) KOReader Contributors, AGPL-3.0)
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

-- INVARIANT(§1.1, §1.6)

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    ffi = nil
end

local ImageTransforms = require("reader.image_transforms")
local ImageDecoders = require("reader.image_decoders")

local ImagePipeline = {}

-- Locked by docs/DECISIONS.md (AT-03): output byte budgets & decode workspace caps (ultra_low / low / high).
ImagePipeline.LOWMEM_OUTPUT_BYTES_ULTRA_LOW_RAM = 4194304
ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM = 8388608
ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM = 16777216
ImagePipeline.LOWMEM_WORK_MAX_BYTES_ULTRA_LOW_RAM = 25165824
ImagePipeline.LOWMEM_WORK_MAX_BYTES = 67108864

--- Resolve effective (output_budget_bytes, work_max_bytes) from tier opts or boolean flag.
function ImagePipeline.resolveMemoryBudgets(opts_or_is_high_ram)
    local out_bytes, work_bytes
    if type(opts_or_is_high_ram) == "table" then
        local o = opts_or_is_high_ram
        local rt = type(o.ram_tier) == "table" and o.ram_tier or nil
        local is_ultra = (o.is_ultra_low_ram == true) or (o.ram_tier == "ultra_low")
            or (rt ~= nil and (rt.is_ultra_low_ram == true or rt.tier == "ultra_low"))
        local is_high = (not is_ultra) and ((o.is_high_ram == true) or (o.ram_tier == "high")
            or (rt ~= nil and (rt.is_high_ram == true or rt.tier == "high")))
        if is_ultra then
            out_bytes = ImagePipeline.LOWMEM_OUTPUT_BYTES_ULTRA_LOW_RAM
            work_bytes = ImagePipeline.LOWMEM_WORK_MAX_BYTES_ULTRA_LOW_RAM
        elseif is_high then
            out_bytes = ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM
            work_bytes = ImagePipeline.LOWMEM_WORK_MAX_BYTES
        else
            out_bytes = ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM
            work_bytes = ImagePipeline.LOWMEM_WORK_MAX_BYTES
        end
        local ov_out = tonumber(o.lowmem_output_bytes)
        if ov_out and ov_out > 0 then
            out_bytes = is_ultra and math.min(out_bytes, math.floor(ov_out)) or math.floor(ov_out)
        end
        local ov_work = tonumber(o.lowmem_work_max_bytes)
        if ov_work and ov_work > 0 then
            work_bytes = is_ultra and math.min(work_bytes, math.floor(ov_work)) or math.floor(ov_work)
        end
    elseif opts_or_is_high_ram == "ultra_low" then
        out_bytes = ImagePipeline.LOWMEM_OUTPUT_BYTES_ULTRA_LOW_RAM
        work_bytes = ImagePipeline.LOWMEM_WORK_MAX_BYTES_ULTRA_LOW_RAM
    elseif opts_or_is_high_ram == true or opts_or_is_high_ram == "high" then
        out_bytes = ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM
        work_bytes = ImagePipeline.LOWMEM_WORK_MAX_BYTES
    else
        out_bytes = ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM
        work_bytes = ImagePipeline.LOWMEM_WORK_MAX_BYTES
    end
    return out_bytes, work_bytes
end

-- Built-in 256-byte LUT levels presets (UD-06).
ImagePipeline.PRESETS = {
    original = {
        level_enabled = false,
        level_black = 0,
        level_white = 100,
        level_center = 50,
        invert = false,
    },
    clean_contrast = {
        level_enabled = true,
        level_black = 12,
        level_white = 88,
        level_center = 46,
        invert = false,
    },
}

-- Internal host FFI & module probe cache (grouped to stay far below LuaJIT's 60-upvalue limit).
local HOST = {
    bb_checked = false,
    bb_mod = nil,
    ffi_jpeg_checked = false,
    ffi_jpeg_mod = nil,
    tj_checked = false,
    tj_lib = nil,
    tj_init_fn = nil,
    tj_has_scale = false,
    tj_has_crop = false,
    ko_mupdf_checked = false,
    ko_mupdf_mod = nil,
    webp_checked = false,
    webp_lib = nil,
    ko_webp_checked = false,
    ko_webp_mod = nil,
    mupdf_checked = false,
    mupdf_lib = nil,
    mupdf_ver = nil,
}

-- ============================================================================
-- Safe Host Module & FFI Library Discovery / Loading
-- ============================================================================

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local dot_name = mod_name:gsub("/", ".")
        local ok_dot, mod_dot = pcall(require, dot_name)
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local function discoverLibsDirs()
    local dirs = {}
    local seen = {}
    local ko_root = os.getenv("KOREADER_ROOT")
    if ko_root and ko_root ~= "" then
        local d = ko_root .. "/libs"
        dirs[#dirs + 1] = d
        seen[d] = true
    end
    local cpath = package.cpath or ""
    for entry in cpath:gmatch("[^;]+") do
        local dir = entry:match("^(.+)/%?%.so$")
        if dir and dir:sub(-5) == "/libs" and not seen[dir] then
            dirs[#dirs + 1] = dir
            seen[dir] = true
        end
    end
    return dirs
end

local function loadSharedLib(ko_args, fallback_names)
    if not ffi then
        return nil
    end
    if type(ffi.loadlib) == "function" and type(ko_args) == "table" and #ko_args > 0 then
        local ok_ko, lib_ko = pcall(ffi.loadlib, unpack(ko_args))
        if ok_ko and type(lib_ko) ~= "nil" then
            return lib_ko
        end
    end
    local lib_dirs = discoverLibsDirs()
    if type(fallback_names) == "table" then
        for idx = 1, #fallback_names do
            local name = fallback_names[idx]
            if not name:find("/", 1, true) then
                for didx = 1, #lib_dirs do
                    local ok_path, lib_path = pcall(ffi.load, lib_dirs[didx] .. "/" .. name)
                    if ok_path and type(lib_path) ~= "nil" then
                        return lib_path
                    end
                end
            end
            local ok_sys, lib_sys = pcall(ffi.load, name)
            if ok_sys and type(lib_sys) ~= "nil" then
                return lib_sys
            end
        end
    end
    return nil
end

local function getBlitbuffer()
    if HOST.bb_mod ~= nil then
        return HOST.bb_mod
    end
    local loaded = package.loaded["ffi/blitbuffer"]
    if type(loaded) == "table" then
        return loaded
    end
    if not HOST.bb_checked then
        HOST.bb_checked = true
        HOST.bb_mod = safeRequire("ffi/blitbuffer")
    end
    return HOST.bb_mod
end

-- Device:has*() MUST always be invoked with colon + parentheses.
local function deviceHasColorScreen(dev)
    if type(dev) == "table" and type(dev.hasColorScreen) == "function" then
        local ok, res = pcall(function()
            return dev:hasColorScreen()
        end)
        if ok then
            return res == true
        end
    end
    return false
end

-- Device:has*() MUST always be invoked with colon + parentheses.
local function deviceHasBGRFrameBuffer(dev)
    if type(dev) == "table" and type(dev.hasBGRFrameBuffer) == "function" then
        local ok, res = pcall(function()
            return dev:hasBGRFrameBuffer()
        end)
        if ok then
            return res == true
        end
    end
    return false
end

local function resolveDevice(opts)
    if type(opts) == "table" and opts._device ~= nil then
        return opts._device
    end
    return safeRequire("device")
end

-- ============================================================================
-- Binary Readers, Magic-Byte Sniffing & Header-Only Dimension Probing
-- ============================================================================

local function readU16BE(bytes, pos)
    local b1, b2 = bytes:byte(pos, pos + 1)
    if not b1 or not b2 then
        return nil
    end
    return b1 * 256 + b2
end

local function readU32BE(bytes, pos)
    local b1, b2, b3, b4 = bytes:byte(pos, pos + 3)
    if not b1 or not b4 then
        return nil
    end
    return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

local function readU16LE(bytes, pos)
    local b1, b2 = bytes:byte(pos, pos + 1)
    if not b1 or not b2 then
        return nil
    end
    return b1 + b2 * 256
end

local function readU24LE(bytes, pos)
    local b1, b2, b3 = bytes:byte(pos, pos + 2)
    if not b1 or not b3 then
        return nil
    end
    return b1 + b2 * 256 + b3 * 65536
end

local function readU32LE(bytes, pos)
    local b1, b2, b3, b4 = bytes:byte(pos, pos + 3)
    if not b1 or not b4 then
        return nil
    end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

local function readI32LE(bytes, pos)
    local u = readU32LE(bytes, pos)
    if not u then
        return nil
    end
    if u >= 2147483648 then
        return u - 4294967296
    end
    return u
end

--- Sniff image format strictly from leading magic bytes (never from URL or filename).
-- @tparam string bytes
-- @treturn string "jpeg"|"png"|"webp"|"gif"|"bmp"|"tiff"|"unknown"
function ImagePipeline.sniffFormat(bytes)
    if type(bytes) ~= "string" or #bytes < 2 then
        return "unknown"
    end
    local b1, b2 = bytes:byte(1, 2)
    if b1 == 0xFF and b2 == 0xD8 then
        return "jpeg"
    end
    if #bytes >= 8 and bytes:sub(1, 8) == "\137PNG\r\n\026\n" then
        return "png"
    end
    if #bytes >= 12 and bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
        return "webp"
    end
    if #bytes >= 6 then
        local sig6 = bytes:sub(1, 6)
        if sig6 == "GIF87a" or sig6 == "GIF89a" then
            return "gif"
        end
    end
    if #bytes >= 26 and b1 == 0x42 and b2 == 0x4D then
        return "bmp"
    end
    if #bytes >= 8 then
        local sig4 = bytes:sub(1, 4)
        if sig4 == "II\042\000" or sig4 == "MM\000\042" then
            return "tiff"
        end
    end
    return "unknown"
end

local JPEG_SOF_MARKERS = {
    [0xC0] = true, [0xC1] = true, [0xC2] = true, [0xC3] = true,
    [0xC5] = true, [0xC6] = true, [0xC7] = true,
    [0xC9] = true, [0xCA] = true, [0xCB] = true,
    [0xCD] = true, [0xCE] = true, [0xCF] = true,
}

local function probeJpegDimensions(bytes)
    local len = #bytes
    local pos = 3
    while pos <= len - 1 do
        local b = bytes:byte(pos)
        if b ~= 0xFF then
            -- Resynchronize to next 0xFF marker prefix if padding/junk precedes marker.
            local next_ff = bytes:find("\255", pos, true)
            if not next_ff then
                return nil, nil
            end
            pos = next_ff
        end
        while pos <= len and bytes:byte(pos) == 0xFF do
            pos = pos + 1
        end
        if pos > len then
            return nil, nil
        end
        local marker = bytes:byte(pos)
        pos = pos + 1

        if marker == 0x00 then
            -- Byte-stuffed 0xFF inside entropy stream; skip.
            pos = pos + 0
        elseif marker == 0xD9 or marker == 0xDA then
            -- EOI or SOS reached without SOF.
            return nil, nil
        elseif marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
            -- Standalone markers with zero payload.
            pos = pos + 0
        else
            local seg_len = readU16BE(bytes, pos)
            if not seg_len or seg_len < 2 then
                return nil, nil
            end
            if JPEG_SOF_MARKERS[marker] then
                if seg_len < 7 or pos + 6 > len then
                    return nil, nil
                end
                local h = readU16BE(bytes, pos + 3)
                local w = readU16BE(bytes, pos + 5)
                if w and h and w > 0 and h > 0 then
                    return w, h
                end
                return nil, nil
            end
            pos = pos + seg_len
        end
    end
    return nil, nil
end

local function probePngDimensions(bytes)
    if #bytes < 24 then
        return nil, nil
    end
    if bytes:sub(13, 16) ~= "IHDR" then
        return nil, nil
    end
    local w = readU32BE(bytes, 17)
    local h = readU32BE(bytes, 21)
    if w and h and w > 0 and h > 0 then
        return w, h
    end
    return nil, nil
end

local function probeWebpDimensions(bytes)
    local len = #bytes
    local pos = 13
    while pos + 7 <= len do
        local fourcc = bytes:sub(pos, pos + 3)
        local chunk_size = readU32LE(bytes, pos + 4)
        if not chunk_size then
            return nil, nil
        end
        local data_pos = pos + 8
        if fourcc == "VP8 " then
            if data_pos + 9 <= len then
                local tag0 = bytes:byte(data_pos)
                local sc1, sc2, sc3 = bytes:byte(data_pos + 3, data_pos + 5)
                if (tag0 % 2 == 0) and sc1 == 0x9D and sc2 == 0x01 and sc3 == 0x2A then
                    local raw_w = readU16LE(bytes, data_pos + 6)
                    local raw_h = readU16LE(bytes, data_pos + 8)
                    local w = raw_w and (raw_w % 16384) or 0
                    local h = raw_h and (raw_h % 16384) or 0
                    if w > 0 and h > 0 then
                        return w, h
                    end
                end
            end
            return nil, nil
        elseif fourcc == "VP8L" then
            if data_pos + 4 <= len and bytes:byte(data_pos) == 0x2F then
                local bits = readU32LE(bytes, data_pos + 1)
                if bits then
                    local w = (bits % 16384) + 1
                    local h = (math.floor(bits / 16384) % 16384) + 1
                    if w > 0 and h > 0 then
                        return w, h
                    end
                end
            end
            return nil, nil
        elseif fourcc == "VP8X" then
            if data_pos + 9 <= len then
                local w_m1 = readU24LE(bytes, data_pos + 4)
                local h_m1 = readU24LE(bytes, data_pos + 7)
                if w_m1 and h_m1 then
                    return w_m1 + 1, h_m1 + 1
                end
            end
            return nil, nil
        end
        local step = chunk_size + (chunk_size % 2)
        local next_pos = data_pos + step
        if next_pos <= pos then
            return nil, nil
        end
        pos = next_pos
    end
    return nil, nil
end

local function probeGifDimensions(bytes)
    if #bytes < 10 then
        return nil, nil
    end
    local w = readU16LE(bytes, 7)
    local h = readU16LE(bytes, 9)
    if w and h and w > 0 and h > 0 then
        return w, h
    end
    return nil, nil
end

local function probeBmpDimensions(bytes)
    if #bytes < 26 then
        return nil, nil
    end
    local dib_size = readU32LE(bytes, 15)
    if dib_size == 12 then
        local w = readU16LE(bytes, 19)
        local h = readU16LE(bytes, 21)
        if w and h and w > 0 and h > 0 then
            return w, h
        end
        return nil, nil
    end
    local w = readI32LE(bytes, 19)
    local raw_h = readI32LE(bytes, 23)
    if not w or not raw_h or w <= 0 or w > 2147483647 or raw_h == 0 or raw_h == -2147483648 then
        return nil, nil
    end
    local h = math.abs(raw_h)
    if h <= 0 or h > 2147483647 then
        return nil, nil
    end
    return w, h
end

local function probeTiffDimensions(bytes)
    local len = #bytes
    if len < 8 then
        return nil, nil
    end
    local is_le = (bytes:sub(1, 2) == "II")
    local r16 = is_le and readU16LE or readU16BE
    local r32 = is_le and readU32LE or readU32BE
    local ifd_off = r32(bytes, 5)
    if not ifd_off then
        return nil, nil
    end
    local pos = ifd_off + 1
    if pos < 9 or pos + 1 > len then
        return nil, nil
    end
    local count = r16(bytes, pos)
    if not count or count <= 0 then
        return nil, nil
    end
    local limit = math.min(count, 256)
    local w, h = nil, nil
    local entry_pos = pos + 2
    for _idx = 1, limit do
        if entry_pos + 11 > len then
            break
        end
        local tag = r16(bytes, entry_pos)
        local ftype = r16(bytes, entry_pos + 2)
        local fcnt = r32(bytes, entry_pos + 4)
        if fcnt == 1 and (tag == 256 or tag == 257) then
            local val = nil
            if ftype == 3 then
                val = r16(bytes, entry_pos + 8)
            elseif ftype == 4 then
                val = r32(bytes, entry_pos + 8)
            end
            if val and val > 0 and val <= 2147483647 then
                if tag == 256 then
                    w = val
                else
                    h = val
                end
            end
            if w and h then
                return w, h
            end
        end
        entry_pos = entry_pos + 12
    end
    return nil, nil
end

--- Parse original dimensions & format purely from binary headers (zero pixel decoding).
-- @tparam string bytes
-- @treturn int|nil w
-- @treturn int|nil h
-- @treturn string fmt
function ImagePipeline.probeDimensions(bytes)
    local fmt = ImagePipeline.sniffFormat(bytes)
    if fmt == "jpeg" then
        local w, h = probeJpegDimensions(bytes)
        return w, h, fmt
    elseif fmt == "png" then
        local w, h = probePngDimensions(bytes)
        return w, h, fmt
    elseif fmt == "webp" then
        local w, h = probeWebpDimensions(bytes)
        return w, h, fmt
    elseif fmt == "gif" then
        local w, h = probeGifDimensions(bytes)
        return w, h, fmt
    elseif fmt == "bmp" then
        local w, h = probeBmpDimensions(bytes)
        return w, h, fmt
    elseif fmt == "tiff" then
        local w, h = probeTiffDimensions(bytes)
        return w, h, fmt
    end
    return nil, nil, fmt
end

-- Enforce AT-03 64 MiB workspace cap using zero-allocation header dimensions before entering
-- any decode path that cannot downscale/crop in hardware before allocating full-frame buffers.
local function checkWorkMemoryCap(bytes, opts, known_w, known_h)
    local w = tonumber(known_w)
    local h = tonumber(known_h)
    if (not w or not h or w <= 0 or h <= 0) and type(opts) == "table" then
        w = tonumber(opts.probed_w) or tonumber(opts.orig_w)
        h = tonumber(opts.probed_h) or tonumber(opts.orig_h)
    end
    if (not w or not h or w <= 0 or h <= 0) and type(bytes) == "string" and #bytes > 0 then
        w, h = ImagePipeline.probeDimensions(bytes)
    end
    local work_max_bytes = select(2, ImagePipeline.resolveMemoryBudgets(opts))
    if w and h and w > 0 and h > 0 and (w * h * 4) > work_max_bytes then
        return false, "image_exceeds_work_memory_cap", w, h
    end
    return true, nil, w, h
end

-- ============================================================================
-- Submodule Wiring & Backwards-Compatible Public Re-Exports
-- ============================================================================

local Transforms = ImageTransforms.create({
    pipeline = ImagePipeline,
    safeRequire = safeRequire,
    getBlitbuffer = getBlitbuffer,
})

ImagePipeline.computeBudgetedTarget = Transforms.computeBudgetedTarget
ImagePipeline.computeDisplayTarget = Transforms.computeDisplayTarget
ImagePipeline.buildLevelsLut = Transforms.buildLevelsLut
ImagePipeline.applyLutInPlace = Transforms.applyLutInPlace
ImagePipeline.detectAutoCropRect = Transforms.detectAutoCropRect
ImagePipeline.scaleBlitbufferCopy = Transforms.scaleBlitbufferCopy

local Decoders = ImageDecoders.create({
    pipeline = ImagePipeline,
    host = HOST,
    safeRequire = safeRequire,
    loadSharedLib = loadSharedLib,
    getBlitbuffer = getBlitbuffer,
    safeFree = Transforms.safeFree,
    clampInt = Transforms.clampInt,
    inspectBlitbuffer = Transforms.inspectBlitbuffer,
    cropBlitbuffer = Transforms.cropBlitbuffer,
    checkWorkMemoryCap = checkWorkMemoryCap,
})

ImagePipeline.validatePngIntegrity = Decoders.validatePngIntegrity

-- ============================================================================
-- Magic-Byte Decoder Router
-- ============================================================================

local function dispatchDecode(bytes, fmt, dec_opts, custom_decoders)
    if type(custom_decoders) == "table" then
        local fn = custom_decoders[fmt] or custom_decoders.fallback or custom_decoders.decode
        if type(fn) == "function" then
            local ok, bb, dmeta, derr = pcall(fn, bytes, dec_opts, fmt)
            if not ok then
                return nil, nil, tostring(bb)
            end
            if type(bb) == "nil" then
                return nil, nil, derr or "custom decoder returned nil"
            end
            local meta = type(dmeta) == "table" and dmeta or {
                orig_w = tonumber(dmeta),
                orig_h = tonumber(derr),
                decoder = "injected:" .. fmt,
            }
            return bb, meta, nil
        end
    end

    local bb, meta, err, attempted
    if fmt == "jpeg" then
        bb, meta, err, attempted = Decoders.decodeJpegTurbo(bytes, dec_opts)
        if type(bb) == "nil" and not attempted then
            local cap_ok, cap_err = checkWorkMemoryCap(bytes, dec_opts)
            if not cap_ok then
                err = cap_err
            else
                local ko_attempted
                bb, meta, err, ko_attempted = Decoders.decodeJpegKoFallback(bytes, dec_opts)
                if type(bb) == "nil" and not ko_attempted then
                    bb, meta, err = Decoders.decodeMupdfIsolated(bytes, dec_opts)
                end
            end
        end
    elseif fmt == "png" then
        local cap_ok, cap_err = checkWorkMemoryCap(bytes, dec_opts)
        if not cap_ok then
            err = cap_err
        else
            bb, meta, err = Decoders.decodePngSafe(bytes, dec_opts)
        end
    elseif fmt == "webp" then
        -- Prefer libwebp.so.7 direct scaling/cropping; fall back to KOReader's ffi/webp
        -- (WebPAnimDecoder*, exported in Android libkoreader-monolibtic.so) ONLY when direct
        -- symbols are absent AND full frame stays within AT-03 64 MiB workspace cap.
        -- NEVER fall back to MuPDF on WebP (MuPDF 1.27.2 SIGSEGVs on corrupt WebP).
        bb, meta, err, attempted = Decoders.decodeWebpDirect(bytes, dec_opts)
        if type(bb) == "nil" and not attempted then
            local cap_ok, cap_err = checkWorkMemoryCap(bytes, dec_opts)
            if not cap_ok then
                err = cap_err
            else
                bb, meta, err = Decoders.decodeWebpKoDemux(bytes, dec_opts)
            end
        end
    elseif fmt == "gif" then
        local gw, gh = probeGifDimensions(bytes)
        local work_max_bytes = select(2, ImagePipeline.resolveMemoryBudgets(dec_opts))
        if not gw or not gh or #bytes < 14 then
            err = "malformed GIF header"
        elseif (gw * gh * 4) > work_max_bytes then
            err = "image_exceeds_work_memory_cap"
        else
            bb, meta, err = Decoders.decodeMupdfIsolated(bytes, dec_opts)
        end
    elseif fmt == "bmp" or fmt == "tiff" then
        local cap_ok, cap_err = checkWorkMemoryCap(bytes, dec_opts)
        if not cap_ok then
            err = cap_err
        else
            bb, meta, err = Decoders.decodeMupdfIsolated(bytes, dec_opts)
        end
    else
        -- Reject unknown/non-image magic payloads in Lua before touching native C decoders.
        err = "unsupported or unknown image format"
    end

    return bb, meta, err
end

-- ============================================================================
-- Coordinate Mapping & Server-Side applied_ops Transform-Skip Seam
-- ============================================================================

local function resolveSubRect(rect, cur_w, cur_h, orig_w, orig_h)
    if type(rect) ~= "table" then
        return nil
    end
    local rx = tonumber(rect.x) or 0
    local ry = tonumber(rect.y) or 0
    local rw = tonumber(rect.w)
    local rh = tonumber(rect.h)
    if not rw or not rh or rw <= 0 or rh <= 0 then
        return nil
    end

    local is_norm = (rect.normalized == true)
        or (rect.normalized ~= false and cur_w > 2 and cur_h > 2
            and rx >= 0 and ry >= 0 and rx <= 1.0 and ry <= 1.0 and rw <= 1.0 and rh <= 1.0)
    if is_norm then
        rx = math.floor(rx * cur_w + 0.5)
        ry = math.floor(ry * cur_h + 0.5)
        rw = math.max(1, math.floor(rw * cur_w + 0.5))
        rh = math.max(1, math.floor(rh * cur_h + 0.5))
    elseif orig_w and orig_h and orig_w > 0 and orig_h > 0
        and (cur_w ~= orig_w or cur_h ~= orig_h) and rect.in_decoded_space ~= true then
        local sx = cur_w / orig_w
        local sy = cur_h / orig_h
        rx = math.floor(rx * sx + 0.5)
        ry = math.floor(ry * sy + 0.5)
        rw = math.max(1, math.floor(rw * sx + 0.5))
        rh = math.max(1, math.floor(rh * sy + 0.5))
    else
        rx = math.floor(rx + 0.5)
        ry = math.floor(ry + 0.5)
        rw = math.max(1, math.floor(rw + 0.5))
        rh = math.max(1, math.floor(rh + 0.5))
    end

    rx = Transforms.clampInt(rx, 0, cur_w - 1)
    ry = Transforms.clampInt(ry, 0, cur_h - 1)
    rw = Transforms.clampInt(rw, 1, cur_w - rx)
    rh = Transforms.clampInt(rh, 1, cur_h - ry)
    return { x = rx, y = ry, w = rw, h = rh }
end

local function intersectRect(a, b)
    local x0 = math.max(a.x, b.x)
    local y0 = math.max(a.y, b.y)
    local x1 = math.min(a.x + a.w, b.x + b.w)
    local y1 = math.min(a.y + a.h, b.y + b.h)
    if x1 <= x0 or y1 <= y0 then
        return a
    end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

local REGION_CAPABLE_FORMATS = {
    jpeg = true,
    webp = true,
    png = true,
    gif = true,
    bmp = true,
    tiff = true,
}

-- Promote o.crop_rect (intersected with o.half_rect in original Step 4 order) into original-image-space
-- dec_opts.region so 85% tall-strip segments decode directly at native horizontal clarity instead of
-- downscaling the full tall strip to single-screen height first.
local function planCropRegionPromotion(o, fmt, probed_w, probed_h, rotate_deg)
    if type(o.crop_rect) ~= "table" or o.region ~= nil or rotate_deg ~= 0 then
        return nil
    end
    if o.crop_rect.in_decoded_space == true
        or (type(o.half_rect) == "table" and o.half_rect.in_decoded_space == true) then
        return nil
    end
    if not probed_w or not probed_h or probed_w <= 0 or probed_h <= 0 then
        return nil
    end
    if type(o._decoders) == "table" then
        if o._decoders.supports_region == false then
            return nil
        end
    elseif not REGION_CAPABLE_FORMATS[fmt] then
        return nil
    end

    local rect = { x = 0, y = 0, w = probed_w, h = probed_h }
    if type(o.half_rect) == "table" then
        local hrect = resolveSubRect(o.half_rect, probed_w, probed_h, probed_w, probed_h)
        if hrect then
            rect = intersectRect(rect, hrect)
        end
    end
    local crect = resolveSubRect(o.crop_rect, probed_w, probed_h, probed_w, probed_h)
    if not crect then
        return nil
    end
    rect = intersectRect(rect, crect)
    if rect.x == 0 and rect.y == 0 and rect.w == probed_w and rect.h == probed_h then
        return nil
    end
    return rect
end

local function extractSubRectRatios(rect, probed_w, probed_h)
    if type(rect) ~= "table" then
        return nil, nil
    end
    local rw = tonumber(rect.w)
    local rh = tonumber(rect.h)
    local rx = tonumber(rect.x) or 0
    local ry = tonumber(rect.y) or 0
    local is_norm = (rect.normalized == true)
        or (rect.normalized ~= false and rw and rh and rw > 0 and rh > 0
            and rx >= 0 and ry >= 0 and rx <= 1.0 and ry <= 1.0 and rw <= 1.0 and rh <= 1.0)
    if is_norm then
        return rw, rh
    end
    local wr = (probed_w and probed_w > 0 and rw and rw > 0) and (rw / probed_w) or nil
    local hr = (probed_h and probed_h > 0 and rh and rh > 0) and (rh / probed_h) or nil
    return wr, hr
end

local function detectDecoderAppliedRegion(promoted_region, dec_meta, cur_w, cur_h, orig_w, orig_h)
    local dm = type(dec_meta) == "table" and dec_meta or nil
    local applied_reg = dm and type(dm.applied_region) == "table" and dm.applied_region or nil
    if applied_reg ~= nil then
        return true, applied_reg
    end
    if dm and dm.region_applied ~= nil then
        return (dm.region_applied == true), nil
    end
    -- Custom injected decoder omitted explicit region_applied metadata: infer from returned geometry.
    if cur_w == orig_w and cur_h == orig_h then
        return false, nil
    end
    if cur_w == promoted_region.w and cur_h == promoted_region.h then
        return true, nil
    end
    local cur_asp = cur_w / math.max(1, cur_h)
    local reg_asp = promoted_region.w / math.max(1, promoted_region.h)
    local orig_asp = orig_w / math.max(1, orig_h)
    return (math.abs(cur_asp - reg_asp) < math.abs(cur_asp - orig_asp)), nil
end

local function mapWorkRectToOrigSpace(work_rect, cur_w, cur_h, base_orig, orig_w, orig_h, exact_override)
    if exact_override ~= nil then
        return {
            x = exact_override.x,
            y = exact_override.y,
            w = exact_override.w,
            h = exact_override.h,
        }
    end
    local bx = tonumber(base_orig.x) or 0
    local by = tonumber(base_orig.y) or 0
    local bw = math.max(1, tonumber(base_orig.w) or orig_w)
    local bh = math.max(1, tonumber(base_orig.h) or orig_h)
    if work_rect.x == 0 and work_rect.y == 0 and work_rect.w == cur_w and work_rect.h == cur_h then
        local ox = Transforms.clampInt(bx, 0, math.max(0, orig_w - 1))
        local oy = Transforms.clampInt(by, 0, math.max(0, orig_h - 1))
        local ow = Transforms.clampInt(bw, 1, math.max(1, orig_w - ox))
        local oh = Transforms.clampInt(bh, 1, math.max(1, orig_h - oy))
        return { x = ox, y = oy, w = ow, h = oh }
    end
    local ox = Transforms.clampInt(
        bx + math.floor(work_rect.x * bw / math.max(1, cur_w) + 0.5), 0, math.max(0, orig_w - 1)
    )
    local oy = Transforms.clampInt(
        by + math.floor(work_rect.y * bh / math.max(1, cur_h) + 0.5), 0, math.max(0, orig_h - 1)
    )
    local ow = Transforms.clampInt(
        math.max(1, math.floor(work_rect.w * bw / math.max(1, cur_w) + 0.5)), 1, math.max(1, orig_w - ox)
    )
    local oh = Transforms.clampInt(
        math.max(1, math.floor(work_rect.h * bh / math.max(1, cur_h) + 0.5)), 1, math.max(1, orig_h - oy)
    )
    return { x = ox, y = oy, w = ow, h = oh }
end

-- Transform short-circuit seam: resolves local step skips from server-side applied_ops
-- metadata so server-offloaded crop/rotate/filter/fit/dither passes bypass duplicate client work.
local function resolveAppliedOpsSkipPlan(applied_ops, rotate_deg, auto_crop)
    local applied = type(applied_ops) == "table" and applied_ops or {}
    local skip_crop = (applied.cropped == true)
    local skip_rotate = (applied.rotated == true)
    local skip_fit = (applied.fitted == true) or (applied.dithered == true)
    local skip_filter = (applied.filtered == true)
    local skip_auto_crop = skip_crop or (rotate_deg ~= 0)
    return {
        skip_crop = skip_crop,
        skip_rotate = skip_rotate,
        skip_fit = skip_fit,
        skip_filter = skip_filter,
        skip_auto_crop = skip_auto_crop,
        skipped_ops = {
            crop = skip_crop or (auto_crop == true and rotate_deg ~= 0),
            rotate = skip_rotate,
            filter = skip_filter,
            fit = skip_fit,
        },
    }
end

ImagePipeline.resolveAppliedOpsSkipPlan = resolveAppliedOpsSkipPlan

-- ============================================================================
-- Public High-Level Entrypoints: decodeAndTransform, decodeRegionCrop, decodeCoverFile
-- ============================================================================

--- Full magic-byte routed low-memory decode & transform pipeline with applied_ops
--- short-circuiting and strict step order:
---   1. Magic-byte low-memory decode (zero scaling if applied_ops.fitted/dithered)
---   2. Convert to TYPE_BB8 grayscale when not want_color
---   3. Record uncropped orig_aspect = orig_w / orig_h
---   4. Fused half_rect + crop_rect + auto_crop (skipped if applied_ops.cropped or rotate_deg ~= 0; strictly BEFORE LUT)
---   5. 256-byte LUT levels & invert (skipped if applied_ops.filtered)
---   6. Scale to display size (skipped if applied_ops.fitted/dithered), THEN rotate_deg (90/180/270)
-- @tparam string bytes
-- @tparam table|nil opts
-- @treturn BlitBuffer|nil bb
-- @treturn table|nil meta
-- @treturn string|nil err
function ImagePipeline.decodeAndTransform(bytes, opts)
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, nil, "empty image bytes"
    end

    local o = type(opts) == "table" and opts or {}
    local dev = resolveDevice(o)
    local want_color
    if o.want_color ~= nil then
        want_color = (o.want_color == true)
    else
        want_color = deviceHasColorScreen(dev)
    end
    local has_bgr
    if o.has_bgr ~= nil then
        has_bgr = (o.has_bgr == true)
    else
        has_bgr = deviceHasBGRFrameBuffer(dev)
    end
    local rt_tbl = type(o.ram_tier) == "table" and o.ram_tier or nil
    local is_ultra_low_ram = (o.is_ultra_low_ram == true) or (o.ram_tier == "ultra_low")
        or (rt_tbl ~= nil and (rt_tbl.is_ultra_low_ram == true or rt_tbl.tier == "ultra_low"))
    local is_high_ram = (not is_ultra_low_ram)
        and ((o.is_high_ram == true) or (o.ram_tier == "high")
            or (rt_tbl ~= nil and (rt_tbl.is_high_ram == true or rt_tbl.tier == "high")))
    local eff_out_budget, eff_work_max = ImagePipeline.resolveMemoryBudgets(o)
    local rotate_deg = Transforms.normalizeRotation(o.rotate_deg)

    local skip_plan = resolveAppliedOpsSkipPlan(o.applied_ops, rotate_deg, o.auto_crop)
    local skip_crop = skip_plan.skip_crop
    local skip_rotate = skip_plan.skip_rotate
    local skip_fit = skip_plan.skip_fit
    local skip_filter = skip_plan.skip_filter
    local skip_auto_crop = skip_plan.skip_auto_crop
    local skipped_ops = skip_plan.skipped_ops
    local need_local_rotate = (rotate_deg ~= 0) and (not skip_rotate)

    local fmt = ImagePipeline.sniffFormat(bytes)
    local probed_w, probed_h = ImagePipeline.probeDimensions(bytes)
    -- P0 anti-double-split: when server already applied cropping/splitting, NEVER promote
    -- half_rect/crop_rect into hardware decoder region cropping (prevents 1/4-page double cut).
    local promoted_region = (not skip_crop)
        and planCropRegionPromotion(o, fmt, probed_w, probed_h, rotate_deg) or nil

    -- Compute decode target box (preserve resolution for half_rect / crop_rect / rotation; nil when skip_fit).
    local raw_req_w = o.max_w or o.fit_max_w
    local raw_req_h = o.max_h or o.fit_max_h
    local dec_max_w = raw_req_w
    local dec_max_h = raw_req_h
    if skip_fit or o.scale_type == "original" then
        dec_max_w = nil
        dec_max_h = nil
    else
        if o.scale_type == "fit_width" then
            dec_max_h = nil
        elseif o.scale_type == "fit_height" then
            dec_max_w = nil
        end
        if need_local_rotate and (rotate_deg == 90 or rotate_deg == 270) then
            dec_max_w, dec_max_h = dec_max_h, dec_max_w
        end
        if not skip_crop and promoted_region == nil then
            -- Fallback path (non-region format/decoder or rotate_deg ~= 0): relax decode box by
            -- half_rect / crop_rect ratios (still strictly bounded by AT-03 byte budgets).
            local combined_w_ratio, combined_h_ratio = nil, nil
            if type(o.half_rect) == "table" and type(o.crop_rect) == "table"
                and probed_w and probed_w > 0 and probed_h and probed_h > 0
                and o.half_rect.in_decoded_space ~= true and o.crop_rect.in_decoded_space ~= true then
                local comb = { x = 0, y = 0, w = probed_w, h = probed_h }
                local hr = resolveSubRect(o.half_rect, probed_w, probed_h, probed_w, probed_h)
                if hr then comb = intersectRect(comb, hr) end
                local cr = resolveSubRect(o.crop_rect, probed_w, probed_h, probed_w, probed_h)
                if cr then comb = intersectRect(comb, cr) end
                combined_w_ratio = comb.w / probed_w
                combined_h_ratio = comb.h / probed_h
            else
                if type(o.half_rect) == "table" then
                    local hr_w = extractSubRectRatios(o.half_rect, probed_w, probed_h)
                    combined_w_ratio = hr_w or 0.5
                end
                if type(o.crop_rect) == "table" then
                    local cr_w, cr_h = extractSubRectRatios(o.crop_rect, probed_w, probed_h)
                    if cr_w and (not combined_w_ratio or cr_w < combined_w_ratio) then
                        combined_w_ratio = cr_w
                    end
                    combined_h_ratio = cr_h
                end
            end
            if dec_max_w and combined_w_ratio and combined_w_ratio > 0.005 and combined_w_ratio < 1.0 then
                dec_max_w = math.ceil(dec_max_w / combined_w_ratio)
            end
            if dec_max_h and combined_h_ratio and combined_h_ratio > 0.005 and combined_h_ratio < 1.0 then
                dec_max_h = math.ceil(dec_max_h / combined_h_ratio)
            end
        end
    end

    local dec_opts = {
        max_w = dec_max_w,
        max_h = dec_max_h,
        want_color = want_color,
        has_bgr = has_bgr,
        is_high_ram = is_high_ram,
        is_ultra_low_ram = is_ultra_low_ram,
        ram_tier = is_ultra_low_ram and "ultra_low" or (is_high_ram and "high" or "low"),
        lowmem_output_bytes = eff_out_budget,
        lowmem_work_max_bytes = eff_work_max,
        skip_scale = skip_fit,
        region = o.region or promoted_region,
        probed_w = probed_w,
        probed_h = probed_h,
    }

    -- Step 1: Magic-byte routed low-memory decode.
    local bb, dec_meta, dec_err = dispatchDecode(bytes, fmt, dec_opts, o._decoders)
    if type(bb) == "nil" then
        return nil, nil, dec_err or "image decode failed"
    end

    local ok_pipe, final_bb, final_meta = pcall(function()
        -- Step 2: Enforce grayscale TYPE_BB8 on mono screens.
        if not want_color then
            bb = Transforms.convertToGrayscale(bb, has_bgr)
        end

        -- Step 3: Record original uncropped aspect ratio before any cropping or rotation.
        -- Prefer server X-MA-Orig-Size when provided so /raw zoom & layout metrics use true source dimensions.
        local srv_orig = (type(o.server_orig_size) == "table"
            and tonumber(o.server_orig_size.w) and tonumber(o.server_orig_size.w) > 0
            and tonumber(o.server_orig_size.h) and tonumber(o.server_orig_size.h) > 0)
            and o.server_orig_size or nil
        local srv_crop = (type(o.server_orig_crop_rect) == "table"
            and tonumber(o.server_orig_crop_rect.w) and tonumber(o.server_orig_crop_rect.w) > 0
            and tonumber(o.server_orig_crop_rect.h) and tonumber(o.server_orig_crop_rect.h) > 0)
            and o.server_orig_crop_rect or nil

        local orig_w = (srv_orig and math.floor(tonumber(srv_orig.w)))
            or (dec_meta and tonumber(dec_meta.orig_w)) or probed_w or bb:getWidth()
        local orig_h = (srv_orig and math.floor(tonumber(srv_orig.h)))
            or (dec_meta and tonumber(dec_meta.orig_h)) or probed_h or bb:getHeight()
        local orig_aspect = (orig_h > 0) and (orig_w / orig_h) or 0

        -- Step 4: Fused half_rect + crop_rect + auto_crop (STRICTLY BEFORE LUT).
        -- When applied_ops.cropped == true, short-circuit all local cropping & adopt X-MA-Crop-Rect directly.
        local cur_w, cur_h = bb:getWidth(), bb:getHeight()
        local work_rect = { x = 0, y = 0, w = cur_w, h = cur_h }
        local base_orig = { x = 0, y = 0, w = orig_w, h = orig_h }
        local exact_orig_override = nil
        local hw_crop_applied = false
        local orig_crop

        if skip_crop then
            if srv_crop ~= nil then
                orig_crop = {
                    x = math.max(0, math.floor(tonumber(srv_crop.x) or 0)),
                    y = math.max(0, math.floor(tonumber(srv_crop.y) or 0)),
                    w = math.max(1, math.floor(tonumber(srv_crop.w))),
                    h = math.max(1, math.floor(tonumber(srv_crop.h))),
                }
            else
                orig_crop = { x = 0, y = 0, w = orig_w, h = orig_h }
            end
        else
            if promoted_region ~= nil then
                local applied_ok, applied_reg = detectDecoderAppliedRegion(
                    promoted_region, dec_meta, cur_w, cur_h, orig_w, orig_h
                )
                if applied_ok then
                    hw_crop_applied = true
                    base_orig = applied_reg or promoted_region
                    exact_orig_override = promoted_region
                    if applied_reg ~= nil
                        and (applied_reg.x ~= promoted_region.x or applied_reg.y ~= promoted_region.y
                            or applied_reg.w ~= promoted_region.w or applied_reg.h ~= promoted_region.h) then
                        local aw = math.max(1, tonumber(applied_reg.w) or promoted_region.w)
                        local ah = math.max(1, tonumber(applied_reg.h) or promoted_region.h)
                        local ax = tonumber(applied_reg.x) or 0
                        local ay = tonumber(applied_reg.y) or 0
                        local sx = cur_w / aw
                        local sy = cur_h / ah
                        local rx = Transforms.clampInt(math.floor((promoted_region.x - ax) * sx + 0.5), 0, cur_w - 1)
                        local ry = Transforms.clampInt(math.floor((promoted_region.y - ay) * sy + 0.5), 0, cur_h - 1)
                        local rw = Transforms.clampInt(math.max(1, math.floor(promoted_region.w * sx + 0.5)), 1, cur_w - rx)
                        local rh = Transforms.clampInt(math.max(1, math.floor(promoted_region.h * sy + 0.5)), 1, cur_h - ry)
                        work_rect = { x = rx, y = ry, w = rw, h = rh }
                    end
                end
            elseif type(o.region) == "table" then
                base_orig = (type(dec_meta) == "table" and type(dec_meta.applied_region) == "table")
                    and dec_meta.applied_region or o.region
            end

            if not hw_crop_applied then
                if type(o.half_rect) == "table" then
                    local hrect = resolveSubRect(o.half_rect, cur_w, cur_h, orig_w, orig_h)
                    if hrect then
                        work_rect = intersectRect(work_rect, hrect)
                    end
                end

                if type(o.crop_rect) == "table" then
                    local crect = resolveSubRect(o.crop_rect, cur_w, cur_h, orig_w, orig_h)
                    if crect then
                        work_rect = intersectRect(work_rect, crect)
                    end
                end
            end

            local pre_auto_rect = work_rect
            if o.auto_crop == true and not skip_auto_crop then
                work_rect = ImagePipeline.detectAutoCropRect(bb, {
                    region = work_rect,
                    white_threshold = o.auto_crop_threshold,
                    margin_ratio = o.auto_crop_margin_ratio,
                    min_area_ratio = o.auto_crop_min_area_ratio,
                    has_bgr = has_bgr,
                })
                if work_rect.x ~= pre_auto_rect.x or work_rect.y ~= pre_auto_rect.y
                    or work_rect.w ~= pre_auto_rect.w or work_rect.h ~= pre_auto_rect.h then
                    exact_orig_override = nil
                end
            end

            orig_crop = mapWorkRectToOrigSpace(
                work_rect, cur_w, cur_h, base_orig, orig_w, orig_h, exact_orig_override
            )

            if work_rect.x ~= 0 or work_rect.y ~= 0 or work_rect.w ~= cur_w or work_rect.h ~= cur_h then
                bb = Transforms.cropBlitbuffer(bb, work_rect)
            end
        end

        -- Step 5: 256-byte LUT levels + invert (STRICTLY AFTER auto_crop, BEFORE scale/rotate).
        local levels_cfg = o.levels
        if type(levels_cfg) == "string" then
            levels_cfg = ImagePipeline.PRESETS[levels_cfg]
        end
        local lut_active = type(levels_cfg) == "table"
            and ((levels_cfg.level_enabled == true) or (levels_cfg.invert == true))

        if lut_active and not skip_filter then
            local lut = ImagePipeline.buildLevelsLut(levels_cfg)
            ImagePipeline.applyLutInPlace(bb, lut, {
                want_color = want_color,
                has_bgr = has_bgr,
                invert = (levels_cfg.invert == true),
            })
        end

        -- Step 6: Viewport aspect-preserving display scale (allows scale > 1.0 upscaling after
        -- auto-crop while staying within AT-03 byte budgets; skipped when applied_ops.fitted/dithered),
        -- THEN rotate_deg.
        -- Account for real 32-bit TYPE_BBRGB32 stride (4 bytes/px) on color buffers so Low-RAM
        -- AT-03 byte budgets are strictly respected after upscaling.
        local bb_bpp_bytes = (type(bb.getBpp) == "function" and math.max(1, math.ceil((tonumber(bb:getBpp()) or 8) / 8)))
            or 1
        local target_bpp = want_color and math.max(4, bb_bpp_bytes) or math.max(1, bb_bpp_bytes)
        local used_lowmem = (dec_meta and dec_meta.used_lowmem == true) or false
        local display_scaled = false
        if not skip_fit then
            local raw_fit_w = o.fit_max_w or o.max_w
            local raw_fit_h = o.fit_max_h or o.max_h
            local fit_max_w = (need_local_rotate and (rotate_deg == 90 or rotate_deg == 270)) and raw_fit_h or raw_fit_w
            local fit_max_h = (need_local_rotate and (rotate_deg == 90 or rotate_deg == 270)) and raw_fit_w or raw_fit_h
            local cur_bw, cur_bh = bb:getWidth(), bb:getHeight()
            local scale_type = o.scale_type
            local dst_w, dst_h
            if (fit_max_w or fit_max_h) and scale_type ~= "original" then
                dst_w, dst_h = ImagePipeline.computeDisplayTarget(
                    cur_bw, cur_bh, target_bpp, dec_opts, fit_max_w, fit_max_h, scale_type
                )
            else
                local step_lowmem
                dst_w, dst_h, step_lowmem = ImagePipeline.computeBudgetedTarget(
                    cur_bw, cur_bh, target_bpp, dec_opts,
                    (scale_type == "original") and nil or fit_max_w,
                    (scale_type == "original") and nil or fit_max_h
                )
                if step_lowmem then
                    used_lowmem = true
                end
            end
            if dst_w > 0 and dst_h > 0 and (dst_w ~= cur_bw or dst_h ~= cur_bh) then
                -- Transforms.scaleBlitbuffer immediately frees superseded bb on replacement.
                bb = Transforms.scaleBlitbuffer(bb, dst_w, dst_h)
                display_scaled = true
            end
        end

        -- P0 anti-double-rotation: rotate locally only if server did not already rotate;
        -- meta.rotate_deg ALWAYS records visual rotation angle for /raw QuadrantZoom back-mapping.
        if need_local_rotate then
            bb = Transforms.rotateBlitbuffer(bb, rotate_deg)
        end

        local final_w, final_h = bb:getWidth(), bb:getHeight()
        local meta = {
            format = fmt,
            orig_w = orig_w,
            orig_h = orig_h,
            orig_aspect = orig_aspect,
            out_w = final_w,
            out_h = final_h,
            width = final_w,
            height = final_h,
            display_scaled = display_scaled,
            crop_rect = { x = orig_crop.x, y = orig_crop.y, w = orig_crop.w, h = orig_crop.h },
            orig_crop_rect = { x = orig_crop.x, y = orig_crop.y, w = orig_crop.w, h = orig_crop.h },
            hardware_crop_applied = hw_crop_applied,
            skipped_ops = skipped_ops,
            used_lowmem = used_lowmem,
            decoder = dec_meta and dec_meta.decoder or "unknown",
            want_color = want_color,
            has_bgr = has_bgr,
            rotate_deg = rotate_deg,
        }
        return bb, meta
    end)

    if not ok_pipe then
        -- Never leak Blitbuffer on transform error paths.
        Transforms.safeFree(bb)
        return nil, nil, tostring(final_bb)
    end

    return final_bb, final_meta, nil
end

--- Direct /raw HD partial region decode (forwards region straight to tj3SetCroppingRegion /
--- libwebp use_cropping / safe C fz_try-wrapped MuPDF region slicing without leaking buffers).
-- @tparam string bytes
-- @tparam table region { x, y, w, h }
-- @tparam table|nil opts
-- @treturn BlitBuffer|nil bb
-- @treturn table|nil meta
-- @treturn string|nil err
function ImagePipeline.decodeRegionCrop(bytes, region, opts)
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, nil, "empty image bytes"
    end
    if type(region) ~= "table" then
        return nil, nil, "region table required"
    end

    local rx = math.max(0, math.floor(tonumber(region.x) or 0))
    local ry = math.max(0, math.floor(tonumber(region.y) or 0))
    local rw = math.floor(tonumber(region.w) or 0)
    local rh = math.floor(tonumber(region.h) or 0)
    if rw <= 0 or rh <= 0 then
        return nil, nil, "invalid region dimensions"
    end

    local probed_w, probed_h = ImagePipeline.probeDimensions(bytes)
    if probed_w and probed_h and probed_w > 0 and probed_h > 0 then
        rx = Transforms.clampInt(rx, 0, probed_w - 1)
        ry = Transforms.clampInt(ry, 0, probed_h - 1)
        rw = Transforms.clampInt(rw, 1, probed_w - rx)
        rh = Transforms.clampInt(rh, 1, probed_h - ry)
    end
    local clamped_region = { x = rx, y = ry, w = rw, h = rh }

    local merged = {}
    if type(opts) == "table" then
        for k, v in pairs(opts) do
            merged[k] = v
        end
    end
    merged.region = clamped_region
    -- Partial HD region crops never run auto-crop on top of the requested region.
    merged.auto_crop = false
    merged.half_rect = nil
    merged.crop_rect = nil

    local bb, meta, err = ImagePipeline.decodeAndTransform(bytes, merged)
    if type(bb) == "nil" then
        return nil, nil, err
    end
    meta.region = clamped_region
    return bb, meta, nil
end

--- Safe cover/thumbnail file decoder routed through ImagePipeline.decodeAndTransform.
--- Avoids KOReader's upstream ffi/mupdf.lua 32bpp BGR CMYK/YCCK buffer over-read SIGSEGV
--- on Kobo, MuPDF 1.27.2 malformed-WebP SIGSEGV, and Android monolithic symbol gaps,
--- while scaling small covers up aspect-ratio-preservingly to fit (cover_w, cover_h).
-- @tparam string file_path
-- @tparam number|nil cover_w
-- @tparam number|nil cover_h
-- @tparam table|nil opts
-- @treturn BlitBuffer|nil bb
-- @treturn table|nil meta
-- @treturn string|nil err
function ImagePipeline.decodeCoverFile(file_path, cover_w, cover_h, opts)
    if type(file_path) ~= "string" or file_path == "" then
        return nil, nil, "invalid cover file path"
    end
    local fh = io.open(file_path, "rb")
    if not fh then
        return nil, nil, "cannot open cover file"
    end
    local bytes = fh:read("*a")
    fh:close()
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, nil, "empty cover file"
    end

    local cw = tonumber(cover_w) and math.max(1, math.floor(tonumber(cover_w))) or nil
    local ch = tonumber(cover_h) and math.max(1, math.floor(tonumber(cover_h))) or nil

    local merged = {}
    if type(opts) == "table" then
        for k, v in pairs(opts) do
            merged[k] = v
        end
    end
    merged.max_w = cw
    merged.max_h = ch
    if merged.is_high_ram == nil then
        merged.is_high_ram = false
    end
    merged.auto_crop = false
    merged.half_rect = nil
    merged.crop_rect = nil

    local bb, meta, err = ImagePipeline.decodeAndTransform(bytes, merged)
    if type(bb) == "nil" then
        return nil, nil, err
    end

    if cw and ch then
        local bw = bb.getWidth and bb:getWidth() or bb.w or 0
        local bh = bb.getHeight and bb:getHeight() or bb.h or 0
        if bw > 0 and bh > 0 and bw < cw and bh < ch then
            local scale = math.min(cw / bw, ch / bh)
            local tw = math.max(1, math.min(cw, math.floor(bw * scale + 0.5)))
            local th = math.max(1, math.min(ch, math.floor(bh * scale + 0.5)))
            if tw ~= bw or th ~= bh then
                local ok_scale, scaled = pcall(Transforms.scaleBlitbuffer, bb, tw, th)
                if ok_scale and type(scaled) ~= "nil" then
                    bb = scaled
                    if type(meta) == "table" then
                        meta.out_w = bb.getWidth and bb:getWidth() or tw
                        meta.out_h = bb.getHeight and bb:getHeight() or th
                    end
                end
            end
        end
    end

    return bb, meta, nil
end

return ImagePipeline
