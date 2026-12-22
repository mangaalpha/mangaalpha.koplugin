-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Magic-byte routed low-memory FFI image decode pipeline (libturbojpeg,
-- SIGABRT-immune PNG validation + C fz_try-wrapped MuPDF, libwebp.so.7 direct,
-- isolated 32 MiB MuPDF fallback), applied_ops short-circuiting, 96x96
-- coarse-grid auto-crop, and 256-byte LUT levels/invert with hue-preserving
-- luminance scaling for color e-ink screens (UD-01, UD-03, UD-06).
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

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    ffi = nil
end

local ok_bit, bit_mod = pcall(require, "bit")
if not ok_bit then
    bit_mod = nil
end

local ImagePipeline = {}

-- Locked by docs/DECISIONS.md (AT-03): output byte budgets & decode workspace cap.
ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM = 8388608
ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM = 16777216
ImagePipeline.LOWMEM_WORK_MAX_BYTES = 67108864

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

-- Internal state & helper namespaces (grouped to stay far below LuaJIT's 60-upvalue limit; INVARIANT §1.6).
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

local UTIL = {}
local DEC = {}

-- ============================================================================
-- Safe Host Module & FFI Library Loaders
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
        if ok_ko and lib_ko then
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
                    if ok_path and lib_path then
                        return lib_path
                    end
                end
            end
            local ok_sys, lib_sys = pcall(ffi.load, name)
            if ok_sys and lib_sys then
                return lib_sys
            end
        end
    end
    return nil
end

function UTIL.getBlitbuffer()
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

-- INVARIANT(§1.1): Explicit Blitbuffer release helper for all normal & error paths.
function UTIL.safeFree(bb)
    if bb ~= nil and (type(bb) == "table" or type(bb) == "cdata") then
        local ok_fn, free_fn = pcall(function()
            return bb.free
        end)
        if ok_fn and type(free_fn) == "function" then
            pcall(free_fn, bb)
        end
    end
end

-- INVARIANT(§1.6): Device:has*() MUST always be invoked with colon + parentheses.
function UTIL.deviceHasColorScreen(dev)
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

-- INVARIANT(§1.6): Device:has*() MUST always be invoked with colon + parentheses.
function UTIL.deviceHasBGRFrameBuffer(dev)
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

function UTIL.resolveDevice(opts)
    if type(opts) == "table" and opts._device ~= nil then
        return opts._device
    end
    return safeRequire("device")
end

function UTIL.clampInt(v, lo, hi)
    local n = math.floor(tonumber(v) or lo)
    if n < lo then
        return lo
    end
    if n > hi then
        return hi
    end
    return n
end

function UTIL.clampByte(v)
    if v <= 0 then
        return 0
    end
    if v >= 255 then
        return 255
    end
    return math.floor(v + 0.5)
end

function UTIL.normalizeRotation(deg)
    local n = math.floor(tonumber(deg) or 0) % 360
    if n < 0 then
        n = n + 360
    end
    if n == 90 or n == 180 or n == 270 then
        return n
    end
    return 0
end

function UTIL.rgbToLuma(r, g, b)
    return math.floor((77 * r + 150 * g + 29 * b) / 256)
end

-- Precomputed BT.601 studio-range [16, 235] -> full-range [0, 255] table for libwebp MODE_YUV.
local YUV_STUDIO_TO_FULL = {}
for idx = 0, 255 do
    if idx <= 16 then
        YUV_STUDIO_TO_FULL[idx] = 0
    elseif idx >= 235 then
        YUV_STUDIO_TO_FULL[idx] = 255
    else
        YUV_STUDIO_TO_FULL[idx] = math.floor((idx - 16) * 255 / 219 + 0.5)
    end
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

--- Sniff image format strictly from leading magic bytes (never from URL or filename).
-- @tparam string bytes
-- @treturn string "jpeg"|"png"|"webp"|"gif"|"unknown"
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
    end
    return nil, nil, fmt
end

-- ============================================================================
-- Byte-Budget Scaling Planner (AT-03)
-- ============================================================================

--- Compute budgeted target dimensions respecting 512MB/1GB output byte budgets,
--- 64 MiB workspace cap, optional max_w/max_h bounds, and narrow-strip >= 1px floor.
-- @treturn int dst_w
-- @treturn int dst_h
-- @treturn boolean needs_lowmem
-- @treturn number est_bytes
function ImagePipeline.computeBudgetedTarget(src_w, src_h, target_bpp, is_high_ram, max_w, max_h)
    local sw = math.floor(tonumber(src_w) or 0)
    local sh = math.floor(tonumber(src_h) or 0)
    if sw <= 0 or sh <= 0 then
        return 0, 0, false, 0
    end

    local bpp = tonumber(target_bpp) or 1
    if bpp < 1 then
        bpp = 1
    end

    local est_bytes = sw * sh * bpp
    local output_budget = is_high_ram and ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM
        or ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM
    local work_bpp = math.max(bpp, 4)
    local est_work_bytes = sw * sh * work_bpp
    local needs_lowmem = (est_bytes > output_budget) or (est_work_bytes > ImagePipeline.LOWMEM_WORK_MAX_BYTES)

    local max_pixels_out = math.max(1, math.floor(output_budget / bpp))
    local max_pixels_work = math.max(1, math.floor(ImagePipeline.LOWMEM_WORK_MAX_BYTES / work_bpp))
    local max_pixels = math.min(max_pixels_out, max_pixels_work)

    local scale = 1.0
    local mw = tonumber(max_w)
    if mw and mw > 0 and sw > mw then
        scale = math.min(scale, mw / sw)
    end
    local mh = tonumber(max_h)
    if mh and mh > 0 and sh > mh then
        scale = math.min(scale, mh / sh)
    end

    local scaled_pixels = (sw * scale) * (sh * scale)
    if scaled_pixels > max_pixels then
        local budget_scale = math.sqrt(max_pixels / (sw * sh))
        scale = math.min(scale, budget_scale)
    end

    -- Narrow-strip single-axis floor protection: never collapse thin strips to 0px.
    local dst_w = math.max(1, math.min(sw, math.floor(sw * scale)))
    local dst_h = math.max(1, math.min(sh, math.floor(sh * scale)))

    if mw and mw > 0 and dst_w > math.floor(mw) then
        dst_w = math.max(1, math.floor(mw))
    end
    if mh and mh > 0 and dst_h > math.floor(mh) then
        dst_h = math.max(1, math.floor(mh))
    end

    -- Re-enforce pixel budget if narrow-side clamping to 1px pushed area over budget.
    if (dst_w * dst_h) > max_pixels then
        if dst_w >= dst_h then
            dst_w = math.max(1, math.floor(max_pixels / dst_h))
        else
            dst_h = math.max(1, math.floor(max_pixels / dst_w))
        end
    end

    return dst_w, dst_h, needs_lowmem, est_bytes
end

--- Compute display target dimensions for Step 6 viewport scaling (allows scale > 1.0 upscaling
--- so small or auto-cropped pages fill screen edges cleanly while strictly obeying AT-03 byte budgets).
-- @tparam int cur_bw
-- @tparam int cur_bh
-- @tparam int target_bpp
-- @tparam boolean is_high_ram
-- @tparam number|nil fit_max_w
-- @tparam number|nil fit_max_h
-- @tparam string|nil scale_type "fit_screen"|"smart_fit"|"fit_width"|"fit_height"|"original"
-- @treturn int out_w
-- @treturn int out_h
-- @treturn number scale
function ImagePipeline.computeDisplayTarget(cur_bw, cur_bh, target_bpp, is_high_ram, fit_max_w, fit_max_h, scale_type)
    local sw = math.floor(tonumber(cur_bw) or 0)
    local sh = math.floor(tonumber(cur_bh) or 0)
    if sw <= 0 or sh <= 0 then
        return 0, 0, 1.0
    end

    local bpp = tonumber(target_bpp) or 1
    if bpp < 1 then
        bpp = 1
    end

    local fw = tonumber(fit_max_w)
    local fh = tonumber(fit_max_h)
    local mode = scale_type or "fit_screen"

    local scale = 1.0
    if mode == "original" then
        scale = 1.0
    elseif mode == "fit_width" then
        if fw and fw > 0 then
            scale = fw / sw
        end
    elseif mode == "fit_height" then
        if fh and fh > 0 then
            scale = fh / sh
        end
    else
        -- fit_screen / smart_fit / default: aspect-preserving fit to viewport (allows scale > 1.0).
        if fw and fw > 0 and fh and fh > 0 then
            scale = math.min(fw / sw, fh / sh)
        elseif fw and fw > 0 then
            scale = fw / sw
        elseif fh and fh > 0 then
            scale = fh / sh
        end
    end

    local out_w = math.max(1, math.floor(sw * scale + 0.5))
    local out_h = math.max(1, math.floor(sh * scale + 0.5))

    if mode ~= "original" and mode ~= "fit_width" and mode ~= "fit_height" then
        if fw and fw >= 1 and out_w > math.floor(fw) then
            out_w = math.max(1, math.floor(fw))
        end
        if fh and fh >= 1 and out_h > math.floor(fh) then
            out_h = math.max(1, math.floor(fh))
        end
    elseif mode == "fit_width" and fw and fw >= 1 then
        out_w = math.max(1, math.floor(fw))
    elseif mode == "fit_height" and fh and fh >= 1 then
        out_h = math.max(1, math.floor(fh))
    end

    -- Hard AT-03 byte-budget cap across both output bytes and 4bpp working memory.
    local output_budget = is_high_ram and ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM
        or ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM
    local work_bpp = math.max(bpp, 4)
    local max_pixels_out = math.max(1, math.floor(output_budget / bpp))
    local max_pixels_work = math.max(1, math.floor(ImagePipeline.LOWMEM_WORK_MAX_BYTES / work_bpp))
    local max_pixels = math.min(max_pixels_out, max_pixels_work)
    local budget_bytes = max_pixels * bpp

    local est_out_bytes = out_w * out_h * bpp
    if est_out_bytes > budget_bytes then
        local clamp_ratio = math.sqrt(budget_bytes / est_out_bytes)
        scale = scale * clamp_ratio
        out_w = math.max(1, math.floor(out_w * clamp_ratio))
        out_h = math.max(1, math.floor(out_h * clamp_ratio))
        if (out_w * out_h) > max_pixels then
            if out_w >= out_h then
                out_w = math.max(1, math.floor(max_pixels / out_h))
            else
                out_h = math.max(1, math.floor(max_pixels / out_w))
            end
        end
    end

    return out_w, out_h, scale
end

-- ============================================================================
-- 256-Byte LUT Levels & Invert + Color E-Ink Hue-Preserving Scaling (UD-06)
-- ============================================================================

--- Build a 256-entry lookup table indexed 0..255 with integer values 0..255.
-- @tparam table|string|nil opts preset name or { level_enabled, level_black, level_white, level_center, invert }
-- @treturn table lut (0..255 -> 0..255, with metadata _invert/_enabled)
function ImagePipeline.buildLevelsLut(opts)
    local cfg = opts
    if type(cfg) == "string" then
        cfg = ImagePipeline.PRESETS[cfg] or ImagePipeline.PRESETS.original
    elseif type(cfg) ~= "table" then
        cfg = ImagePipeline.PRESETS.original
    end

    local enabled = (cfg.level_enabled == true)
    local invert = (cfg.invert == true)

    local black = tonumber(cfg.level_black) or 0
    if black < 0 then
        black = 0
    elseif black > 95 then
        black = 95
    end

    local white = tonumber(cfg.level_white) or 100
    if white < 5 then
        white = 5
    elseif white > 100 then
        white = 100
    end
    if white <= black then
        if black < 95 then
            white = black + 1
        else
            black = white - 1
        end
    end

    local center = tonumber(cfg.level_center) or 50
    if center < 5 then
        center = 5
    elseif center > 95 then
        center = 95
    end

    local b_norm = black / 100.0
    local span = (white - black) / 100.0
    local gamma = 1.0
    if center ~= 50 then
        gamma = math.log(center / 100.0) / math.log(0.5)
    end

    local lut = {
        _enabled = enabled,
        _invert = invert,
    }
    for idx = 0, 255 do
        local out_v
        if not enabled then
            out_v = idx
        else
            local x = ((idx / 255.0) - b_norm) / span
            if x <= 0 then
                out_v = 0
            elseif x >= 1 then
                out_v = 255
            else
                local mapped = (gamma == 1.0) and x or (x ^ gamma)
                out_v = UTIL.clampByte(mapped * 255.0)
            end
        end
        if invert then
            out_v = 255 - out_v
        end
        lut[idx] = out_v
    end

    return lut
end

-- Inspect Blitbuffer geometry, pixel layout, and backing storage (supports both live KOReader cdata & offline mock tables).
function UTIL.inspectBlitbuffer(bb)
    if bb == nil then
        return nil
    end
    local w = (type(bb.getWidth) == "function") and bb:getWidth() or bb.w or 0
    local h = (type(bb.getHeight) == "function") and bb:getHeight() or bb.h or 0
    if w <= 0 or h <= 0 then
        return nil
    end

    local BB = UTIL.getBlitbuffer()
    local bb_type = (type(bb.getType) == "function") and bb:getType() or bb.bbtype
    local bpp = (type(bb.getBytesPerPixel) == "function") and bb:getBytesPerPixel() or bb.bpp
    local is_rgb = false

    if type(bb.isRGB) == "function" then
        is_rgb = bb:isRGB() == true
    elseif BB and bb_type ~= nil then
        is_rgb = (bb_type == BB.TYPE_BBRGB24 or bb_type == BB.TYPE_BBRGB32 or bb_type == BB.TYPE_BBRGB16)
    elseif bb.is_color ~= nil then
        is_rgb = (bb.is_color == true)
    elseif bpp and bpp >= 3 then
        is_rgb = true
    end

    if not bpp then
        if BB and bb_type ~= nil and BB.TYPE_TO_BPP and BB.TYPE_TO_BPP[bb_type] then
            bpp = BB.TYPE_TO_BPP[bb_type] / 8
        else
            bpp = is_rgb and 3 or 1
        end
    end

    local is_cdata = (type(bb) == "cdata") or (ffi ~= nil and type(bb.data) == "cdata")
    local raw_w = (type(bb) == "cdata") and tonumber(bb.w) or w
    local raw_h = (type(bb) == "cdata") and tonumber(bb.h) or h
    local stride = tonumber(bb.stride) or math.floor(raw_w * bpp)

    return {
        w = w,
        h = h,
        raw_w = raw_w,
        raw_h = raw_h,
        bb_type = bb_type,
        bpp = bpp,
        is_rgb = is_rgb,
        is_cdata = is_cdata,
        is_table_bytes = (not is_cdata) and (type(bb.data) == "table"),
        stride = stride,
        has_alpha = (bpp == 2 and not is_rgb) or (bpp == 4 and is_rgb),
    }
end

--- Apply a 256-entry LUT in-place on a Blitbuffer with zero heap allocation.
--- Grayscale: direct single-byte LUT lookup.
--- Color RGB24/RGB32: hue-preserving luminance ratio scaling (never independent per-channel curves).
-- @tparam BlitBuffer bb
-- @tparam table lut (0..255 -> 0..255)
-- @tparam table|nil opts { want_color, has_bgr, invert }
function ImagePipeline.applyLutInPlace(bb, lut, opts)
    if bb == nil or lut == nil then
        return bb
    end
    local info = UTIL.inspectBlitbuffer(bb)
    if not info then
        return bb
    end
    local o = type(opts) == "table" and opts or {}
    local want_color = (o.want_color == true) and info.is_rgb and (info.bpp == 3 or info.bpp == 4)
    local has_bgr = (o.has_bgr == true)
    local lut_has_invert = (type(lut) == "table" and lut._invert == true)
    local post_invert = (o.invert == true) or lut_has_invert

    if info.is_cdata and ffi then
        local base = ffi.cast("uint8_t *", bb.data)
        local stride = info.stride
        local bw = info.raw_w
        local bh = info.raw_h

        if not want_color and info.bpp == 1 then
            for y = 0, bh - 1 do
                local row = base + y * stride
                for x = 0, bw - 1 do
                    row[x] = lut[row[x]]
                end
            end
            return bb
        elseif not want_color and info.bpp == 2 and info.has_alpha then
            for y = 0, bh - 1 do
                local row = base + y * stride
                for x = 0, bw - 1 do
                    local off = x * 2
                    row[off] = lut[row[off]]
                end
            end
            return bb
        elseif info.bpp == 3 or info.bpp == 4 then
            local bpp = info.bpp
            local r_off = has_bgr and 2 or 0
            local b_off = has_bgr and 0 or 2
            for y = 0, bh - 1 do
                local row = base + y * stride
                for x = 0, bw - 1 do
                    local off = x * bpp
                    local r = row[off + r_off]
                    local g = row[off + 1]
                    local b = row[off + b_off]
                    if not want_color then
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_out = lut[y_in]
                        row[off + r_off] = y_out
                        row[off + 1] = y_out
                        row[off + b_off] = y_out
                    else
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_mapped = lut[y_in]
                        if lut_has_invert then
                            -- Recover pre-invert luminance curve so hue is preserved before inverting.
                            y_mapped = 255 - y_mapped
                        end
                        local nr, ng, nb
                        if y_in == 0 then
                            if y_mapped > 0 then
                                nr, ng, nb = y_mapped, y_mapped, y_mapped
                            else
                                nr, ng, nb = 0, 0, 0
                            end
                        else
                            local scale = y_mapped / y_in
                            nr = UTIL.clampByte(r * scale)
                            ng = UTIL.clampByte(g * scale)
                            nb = UTIL.clampByte(b * scale)
                        end
                        if post_invert then
                            nr = 255 - nr
                            ng = 255 - ng
                            nb = 255 - nb
                        end
                        row[off + r_off] = nr
                        row[off + 1] = ng
                        row[off + b_off] = nb
                    end
                end
            end
            return bb
        end
    elseif info.is_table_bytes then
        local data = bb.data
        local stride = info.stride
        local bw = info.w
        local bh = info.h
        local bpp = info.bpp

        if not want_color and bpp == 1 then
            for y = 0, bh - 1 do
                local row_base = y * stride
                for x = 0, bw - 1 do
                    local idx = row_base + x + 1
                    data[idx] = lut[data[idx] or 0]
                end
            end
            return bb
        elseif bpp == 3 or bpp == 4 then
            local r_off = has_bgr and 2 or 0
            local b_off = has_bgr and 0 or 2
            for y = 0, bh - 1 do
                local row_base = y * stride
                for x = 0, bw - 1 do
                    local off = row_base + x * bpp + 1
                    local r = data[off + r_off] or 0
                    local g = data[off + 1] or 0
                    local b = data[off + b_off] or 0
                    if not want_color then
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_out = lut[y_in]
                        data[off + r_off] = y_out
                        data[off + 1] = y_out
                        data[off + b_off] = y_out
                    else
                        local y_in = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        local y_mapped = lut[y_in]
                        if lut_has_invert then
                            y_mapped = 255 - y_mapped
                        end
                        local nr, ng, nb
                        if y_in == 0 then
                            if y_mapped > 0 then
                                nr, ng, nb = y_mapped, y_mapped, y_mapped
                            else
                                nr, ng, nb = 0, 0, 0
                            end
                        else
                            local scale = y_mapped / y_in
                            nr = UTIL.clampByte(r * scale)
                            ng = UTIL.clampByte(g * scale)
                            nb = UTIL.clampByte(b * scale)
                        end
                        if post_invert then
                            nr = 255 - nr
                            ng = 255 - ng
                            nb = 255 - nb
                        end
                        data[off + r_off] = nr
                        data[off + 1] = ng
                        data[off + b_off] = nb
                    end
                end
            end
            return bb
        end
    end

    return bb
end

-- ============================================================================
-- 96x96 Coarse-Grid Auto-Crop White Margins
-- ============================================================================

local function samplePixelLuma(bb, info, base_ptr, x, y, has_bgr)
    if info.is_cdata and base_ptr ~= nil then
        if info.bpp == 1 then
            return base_ptr[y * info.stride + x]
        elseif info.bpp == 2 and info.has_alpha then
            return base_ptr[y * info.stride + x * 2]
        elseif info.bpp == 3 or info.bpp == 4 then
            local off = y * info.stride + x * info.bpp
            local r = base_ptr[off + (has_bgr and 2 or 0)]
            local g = base_ptr[off + 1]
            local b = base_ptr[off + (has_bgr and 0 or 2)]
            return math.floor((77 * r + 150 * g + 29 * b) / 256)
        end
    elseif info.is_table_bytes then
        local data = bb.data
        if info.bpp == 1 then
            return data[y * info.stride + x + 1] or 255
        elseif info.bpp == 3 or info.bpp == 4 then
            local off = y * info.stride + x * info.bpp + 1
            local r = data[off + (has_bgr and 2 or 0)] or 255
            local g = data[off + 1] or 255
            local b = data[off + (has_bgr and 0 or 2)] or 255
            return math.floor((77 * r + 150 * g + 29 * b) / 256)
        end
    elseif type(bb.getPixel) == "function" then
        local px = bb:getPixel(x, y)
        if type(px) == "number" then
            return px
        elseif type(px) == "table" or type(px) == "cdata" then
            if type(px.getColor8) == "function" then
                return px:getColor8().a
            elseif px.a ~= nil then
                return px.a
            elseif px.r ~= nil then
                return math.floor((77 * px.r + 150 * px.g + 29 * px.b) / 256)
            end
        end
    end
    return 255
end

--- Detect non-white content bounding box by sampling a <= 96x96 coarse grid.
-- @tparam BlitBuffer bb
-- @tparam table|nil opts { white_threshold, grid_size, margin_ratio, min_area_ratio, has_bgr, region }
-- @treturn table { x, y, w, h }
function ImagePipeline.detectAutoCropRect(bb, opts)
    local info = UTIL.inspectBlitbuffer(bb)
    if not info then
        return { x = 0, y = 0, w = 0, h = 0 }
    end
    local bw, bh = info.w, info.h
    local o = type(opts) == "table" and opts or {}

    local rx, ry, rw, rh = 0, 0, bw, bh
    if type(o.region) == "table" then
        rx = UTIL.clampInt(o.region.x or 0, 0, bw - 1)
        ry = UTIL.clampInt(o.region.y or 0, 0, bh - 1)
        rw = UTIL.clampInt(o.region.w or (bw - rx), 1, bw - rx)
        rh = UTIL.clampInt(o.region.h or (bh - ry), 1, bh - ry)
    end
    local fallback_rect = { x = rx, y = ry, w = rw, h = rh }
    if rw <= 2 or rh <= 2 then
        return fallback_rect
    end

    local white_threshold = UTIL.clampInt(o.white_threshold or 242, 1, 255)
    local grid_max = UTIL.clampInt(o.grid_size or 96, 4, 96)
    local explicit_margin = (o.margin_ratio ~= nil)
    local margin_ratio = explicit_margin and tonumber(o.margin_ratio) or 0.002
    if not margin_ratio or margin_ratio < 0 then
        margin_ratio = 0
    elseif margin_ratio > 0.15 then
        margin_ratio = 0.15
    end
    local min_area_ratio = tonumber(o.min_area_ratio) or 0.05
    local has_bgr = (o.has_bgr == true)

    local cols = math.min(grid_max, rw)
    local rows = math.min(grid_max, rh)
    local base_ptr = (info.is_cdata and ffi) and ffi.cast("uint8_t *", bb.data) or nil

    local min_x, max_x = rw, -1
    local min_y, max_y = rh, -1
    local dark_samples = 0

    for gy = 0, rows - 1 do
        local py = ry + math.min(rh - 1, math.floor((gy + 0.5) * rh / rows))
        for gx = 0, cols - 1 do
            local px = rx + math.min(rw - 1, math.floor((gx + 0.5) * rw / cols))
            local luma = samplePixelLuma(bb, info, base_ptr, px, py, has_bgr)
            if luma < white_threshold then
                dark_samples = dark_samples + 1
                local lx = px - rx
                local ly = py - ry
                if lx < min_x then min_x = lx end
                if lx > max_x then max_x = lx end
                if ly < min_y then min_y = ly end
                if ly > max_y then max_y = ly end
            end
        end
    end

    -- Pure white page or isolated single-pixel dust speck -> fall back to full bounds.
    if dark_samples < 2 or max_x < min_x or max_y < min_y then
        return fallback_rect
    end

    -- Conservative edge-hugging fine scan (Decision 1B):
    -- Preserve 100% of ink (including small printed page numbers outside the main panel)
    -- while tightening all 4 edges to exact ink boundaries before applying a narrow safety margin.
    local step_x = math.max(1, math.ceil(rw / cols))
    local step_y = math.max(1, math.ceil(rh / rows))
    local outer_step = ((rw * rh) > 4000000) and 2 or 1

    local function rowHasInk(ly, x_step)
        local py = ry + ly
        for lx = 0, rw - 1, x_step do
            if samplePixelLuma(bb, info, base_ptr, rx + lx, py, has_bgr) < white_threshold then
                return true
            end
        end
        return false
    end

    local function colHasInk(lx, y_start, y_end, y_step)
        local px = rx + lx
        for ly = y_start, y_end, y_step do
            if samplePixelLuma(bb, info, base_ptr, px, ry + ly, has_bgr) < white_threshold then
                return true
            end
        end
        return false
    end

    local fine_x0, fine_x1 = min_x, max_x
    local fine_y0, fine_y1 = min_y, max_y

    -- Refine top edge: outer margin scan (catches tiny headers/page numbers) + 1px narrow band.
    if min_y > 0 then
        local band_top = math.max(0, min_y - step_y)
        local hit_outer = nil
        if band_top > 0 then
            for ly = 0, band_top - 1, outer_step do
                if rowHasInk(ly, outer_step) then
                    hit_outer = ly
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_y0 = hit_outer
            local ref_start = math.max(0, hit_outer - outer_step + 1)
            for ly = ref_start, hit_outer do
                if rowHasInk(ly, 1) then
                    fine_y0 = ly
                    break
                end
            end
        else
            for ly = band_top, min_y - 1 do
                if rowHasInk(ly, 1) then
                    fine_y0 = ly
                    break
                end
            end
        end
    end

    -- Refine bottom edge: outer margin scan (catches tiny printed page numbers) + 1px narrow band.
    if max_y < rh - 1 then
        local band_bot = math.min(rh - 1, max_y + step_y)
        local hit_outer = nil
        if band_bot < rh - 1 then
            for ly = rh - 1, band_bot + 1, -outer_step do
                if rowHasInk(ly, outer_step) then
                    hit_outer = ly
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_y1 = hit_outer
            local ref_end = math.min(rh - 1, hit_outer + outer_step - 1)
            for ly = ref_end, hit_outer, -1 do
                if rowHasInk(ly, 1) then
                    fine_y1 = ly
                    break
                end
            end
        else
            for ly = band_bot, max_y + 1, -1 do
                if rowHasInk(ly, 1) then
                    fine_y1 = ly
                    break
                end
            end
        end
    end

    -- Refine left edge over [fine_y0, fine_y1].
    if min_x > 0 then
        local band_left = math.max(0, min_x - step_x)
        local hit_outer = nil
        if band_left > 0 then
            for lx = 0, band_left - 1, outer_step do
                if colHasInk(lx, fine_y0, fine_y1, outer_step) then
                    hit_outer = lx
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_x0 = hit_outer
            local ref_start = math.max(0, hit_outer - outer_step + 1)
            for lx = ref_start, hit_outer do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x0 = lx
                    break
                end
            end
        else
            for lx = band_left, min_x - 1 do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x0 = lx
                    break
                end
            end
        end
    end

    -- Refine right edge over [fine_y0, fine_y1].
    if max_x < rw - 1 then
        local band_right = math.min(rw - 1, max_x + step_x)
        local hit_outer = nil
        if band_right < rw - 1 then
            for lx = rw - 1, band_right + 1, -outer_step do
                if colHasInk(lx, fine_y0, fine_y1, outer_step) then
                    hit_outer = lx
                    break
                end
            end
        end
        if hit_outer ~= nil then
            fine_x1 = hit_outer
            local ref_end = math.min(rw - 1, hit_outer + outer_step - 1)
            for lx = ref_end, hit_outer, -1 do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x1 = lx
                    break
                end
            end
        else
            for lx = band_right, max_x + 1, -1 do
                if colHasInk(lx, fine_y0, fine_y1, 1) then
                    fine_x1 = lx
                    break
                end
            end
        end
    end

    local pad_x = (margin_ratio == 0) and 0 or math.max(1, math.floor(rw * margin_ratio + 0.5))
    local pad_y = (margin_ratio == 0) and 0 or math.max(1, math.floor(rh * margin_ratio + 0.5))
    if not explicit_margin then
        pad_x = math.min(4, pad_x)
        pad_y = math.min(4, pad_y)
    end

    local x0 = math.max(0, fine_x0 - pad_x)
    local y0 = math.max(0, fine_y0 - pad_y)
    local x1 = math.min(rw, fine_x1 + 1 + pad_x)
    local y1 = math.min(rh, fine_y1 + 1 + pad_y)
    local cw = x1 - x0
    local ch = y1 - y0

    if cw <= 0 or ch <= 0 or ((cw * ch) / (rw * rh)) < min_area_ratio then
        return fallback_rect
    end

    return {
        x = rx + x0,
        y = ry + y0,
        w = cw,
        h = ch,
    }
end

-- ============================================================================
-- Blitbuffer Transforms (Grayscale, Crop, Scale, Rotate) with Explicit Free
-- ============================================================================

local function allocLikeBlitbuffer(src_bb, w, h, want_type, want_bpp, want_color)
    local BB = UTIL.getBlitbuffer()
    if (type(src_bb) == "cdata" or (ffi and type(src_bb) == "table" and type(src_bb.data) == "cdata"))
        and BB and type(BB.new) == "function" then
        local t = want_type or src_bb:getType()
        return BB.new(w, h, t)
    end
    if type(src_bb) == "table" and type(src_bb.newLike) == "function" then
        return src_bb:newLike(w, h, want_bpp, want_color)
    end
    local bpp = want_bpp or (want_color and 3 or 1)
    local stride = w * bpp
    local data = {}
    for idx = 1, stride * h do
        data[idx] = 0
    end
    local out = {
        w = w,
        h = h,
        bpp = bpp,
        stride = stride,
        is_color = (want_color == true) or (bpp >= 3),
        bbtype = want_type or ((bpp == 1) and "BB8" or ((bpp == 4) and "BBRGB32" or "BBRGB24")),
        data = data,
        free_count = 0,
        freed = false,
    }
    function out:getWidth() return self.w end
    function out:getHeight() return self.h end
    function out:getBytesPerPixel() return self.bpp end
    function out:isRGB() return self.is_color end
    function out:getType() return self.bbtype end
    function out:free()
        self.free_count = self.free_count + 1
        self.freed = true
    end
    return out
end

function UTIL.convertToGrayscale(bb, has_bgr)
    local info = UTIL.inspectBlitbuffer(bb)
    if not info or (not info.is_rgb and info.bpp == 1) then
        return bb, false
    end

    local BB = UTIL.getBlitbuffer()
    local gray_type = (type(bb) == "cdata" and BB) and BB.TYPE_BB8 or "BB8"
    local out = allocLikeBlitbuffer(bb, info.w, info.h, gray_type, 1, false)

    if info.is_cdata and ffi then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local src_stride = info.stride
        local dst_stride = out.stride
        local bpp = info.bpp
        local r_off = has_bgr and 2 or 0
        local b_off = has_bgr and 0 or 2

        if bpp == 3 or bpp == 4 then
            for y = 0, info.raw_h - 1 do
                local srow = src_base + y * src_stride
                local drow = dst_base + y * dst_stride
                for x = 0, info.raw_w - 1 do
                    local off = x * bpp
                    drow[x] = math.floor((77 * srow[off + r_off] + 150 * srow[off + 1] + 29 * srow[off + b_off]) / 256)
                end
            end
        elseif type(out.blitFrom) == "function" then
            out:blitFrom(bb, 0, 0, 0, 0, info.w, info.h)
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local sstride = info.stride
        local dstride = out.stride
        local bpp = info.bpp
        local r_off = has_bgr and 2 or 0
        local b_off = has_bgr and 0 or 2
        for y = 0, info.h - 1 do
            local sbase = y * sstride
            local dbase = y * dstride
            for x = 0, info.w - 1 do
                if bpp >= 3 then
                    local off = sbase + x * bpp + 1
                    local r = sdata[off + r_off] or 0
                    local g = sdata[off + 1] or 0
                    local b = sdata[off + b_off] or 0
                    ddata[dbase + x + 1] = math.floor((77 * r + 150 * g + 29 * b) / 256)
                else
                    ddata[dbase + x + 1] = sdata[sbase + x * bpp + 1] or 0
                end
            end
        end
    end

    -- INVARIANT(§1.1): Explicitly free superseded Blitbuffer immediately.
    UTIL.safeFree(bb)
    return out, true
end

function UTIL.cropBlitbuffer(bb, rect)
    local info = UTIL.inspectBlitbuffer(bb)
    if not info or type(rect) ~= "table" then
        return bb, false
    end
    local rx = UTIL.clampInt(rect.x or 0, 0, info.w - 1)
    local ry = UTIL.clampInt(rect.y or 0, 0, info.h - 1)
    local rw = UTIL.clampInt(rect.w or (info.w - rx), 1, info.w - rx)
    local rh = UTIL.clampInt(rect.h or (info.h - ry), 1, info.h - ry)
    if rx == 0 and ry == 0 and rw == info.w and rh == info.h then
        return bb, false
    end

    if type(bb) == "table" and type(bb.crop) == "function" then
        local cropped = bb:crop(rx, ry, rw, rh)
        if cropped and cropped ~= bb then
            UTIL.safeFree(bb)
            return cropped, true
        end
    end

    -- Tight row-by-row copy (avoids Blitbuffer viewport:copy() stride over-read past parent end).
    local out = allocLikeBlitbuffer(bb, rw, rh, info.bb_type, info.bpp, info.is_rgb)
    if info.is_cdata and ffi then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local row_bytes = rw * info.bpp
        local x_byte = rx * info.bpp
        for y = 0, rh - 1 do
            ffi.copy(dst_base + y * out.stride, src_base + (ry + y) * info.stride + x_byte, row_bytes)
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local bpp = info.bpp
        local row_bytes = rw * bpp
        local x_byte = rx * bpp
        for y = 0, rh - 1 do
            local sbase = (ry + y) * info.stride + x_byte
            local dbase = y * out.stride
            for idx = 1, row_bytes do
                ddata[dbase + idx] = sdata[sbase + idx]
            end
        end
    end

    -- INVARIANT(§1.1): Explicitly free superseded Blitbuffer immediately.
    UTIL.safeFree(bb)
    return out, true
end

--- Non-destructive Blitbuffer scaler (returns a newly allocated Blitbuffer, NEVER frees `bb`).
--- Uses box/area-averaging when downscaling and smooth bilinear interpolation when upscaling
--- (e.g. quadrant zoom fill-screen upscaling), safely respecting viewport stride & bounds.
-- @tparam BlitBuffer bb source Blitbuffer (remains owned by caller)
-- @tparam int dst_w
-- @tparam int dst_h
-- @treturn BlitBuffer|nil scaled_bb
function ImagePipeline.scaleBlitbufferCopy(bb, dst_w, dst_h)
    local info = UTIL.inspectBlitbuffer(bb)
    if not info then
        return nil
    end
    local tw = math.max(1, math.floor(tonumber(dst_w) or info.w))
    local th = math.max(1, math.floor(tonumber(dst_h) or info.h))

    -- Allow mock/test Blitbuffers to intercept scale via :scale(tw, th).
    if type(bb) == "table" and type(bb.scale) == "function" then
        return bb:scale(tw, th)
    end

    -- For rotated KOReader cdata BlitBuffers or exotic bpp (e.g. BB4/RGB565), delegate to native :scale().
    local sw, sh = info.w, info.h
    local bpp = info.bpp
    local rot = 0
    if info.is_cdata then
        local ok_rot, r = pcall(function()
            return type(bb.getRotation) == "function" and bb:getRotation() or 0
        end)
        if ok_rot and type(r) == "number" then
            rot = r
        end
    end
    if info.is_cdata and (rot ~= 0 or (bpp ~= 1 and bpp ~= 3 and bpp ~= 4)) then
        local ok_sc, scaled = pcall(function()
            return bb:scale(tw, th)
        end)
        if ok_sc and scaled ~= nil then
            return scaled
        end
    end

    local out = allocLikeBlitbuffer(bb, tw, th, info.bb_type, bpp, info.is_rgb)

    if info.is_cdata and ffi and (bpp == 1 or bpp == 3 or bpp == 4) then
        local src_base = ffi.cast("uint8_t *", bb.data)
        local dst_base = ffi.cast("uint8_t *", out.data)
        local sstride = info.stride
        local dstride = out.stride

        if tw <= sw and th <= sh then
            -- Fast box/area-averaged downsampling for crisp manga lines & screentones.
            for dy = 0, th - 1 do
                local sy0 = math.floor(dy * sh / th)
                local sy1 = math.max(sy0 + 1, math.min(sh, math.floor((dy + 1) * sh / th)))
                local drow = dst_base + dy * dstride
                for dx = 0, tw - 1 do
                    local sx0 = math.floor(dx * sw / tw)
                    local sx1 = math.max(sx0 + 1, math.min(sw, math.floor((dx + 1) * sw / tw)))
                    local count = (sy1 - sy0) * (sx1 - sx0)
                    if bpp == 1 then
                        local acc = 0
                        for sy = sy0, sy1 - 1 do
                            local srow = src_base + sy * sstride
                            for sx = sx0, sx1 - 1 do
                                acc = acc + srow[sx]
                            end
                        end
                        drow[dx] = math.floor((acc + count * 0.5) / count)
                    else
                        local c0, c1, c2, c3 = 0, 0, 0, 0
                        for sy = sy0, sy1 - 1 do
                            local srow = src_base + sy * sstride
                            for sx = sx0, sx1 - 1 do
                                local off = sx * bpp
                                c0 = c0 + srow[off]
                                c1 = c1 + srow[off + 1]
                                c2 = c2 + srow[off + 2]
                                if bpp == 4 then
                                    c3 = c3 + srow[off + 3]
                                end
                            end
                        end
                        local doff = dx * bpp
                        drow[doff] = math.floor((c0 + count * 0.5) / count)
                        drow[doff + 1] = math.floor((c1 + count * 0.5) / count)
                        drow[doff + 2] = math.floor((c2 + count * 0.5) / count)
                        if bpp == 4 then
                            drow[doff + 3] = math.floor((c3 + count * 0.5) / count)
                        end
                    end
                end
            end
        else
            -- Smooth bilinear interpolation when upscaling (e.g. quadrant zoom on screen).
            -- Strictly clamps coordinates inside [0, sw-1] x [0, sh-1] for viewport safety.
            local max_sx = sw - 1
            local max_sy = sh - 1
            for dy = 0, th - 1 do
                local fy = (dy + 0.5) * sh / th - 0.5
                if fy < 0 then
                    fy = 0
                elseif fy > max_sy then
                    fy = max_sy
                end
                local y0 = math.floor(fy)
                local y1 = (y0 < max_sy) and (y0 + 1) or max_sy
                local wy = fy - y0
                local wy0 = 1.0 - wy
                local srow0 = src_base + y0 * sstride
                local srow1 = src_base + y1 * sstride
                local drow = dst_base + dy * dstride
                for dx = 0, tw - 1 do
                    local fx = (dx + 0.5) * sw / tw - 0.5
                    if fx < 0 then
                        fx = 0
                    elseif fx > max_sx then
                        fx = max_sx
                    end
                    local x0 = math.floor(fx)
                    local x1 = (x0 < max_sx) and (x0 + 1) or max_sx
                    local wx = fx - x0
                    local wx0 = 1.0 - wx
                    if bpp == 1 then
                        local top = srow0[x0] * wx0 + srow0[x1] * wx
                        local bot = srow1[x0] * wx0 + srow1[x1] * wx
                        drow[dx] = math.floor(top * wy0 + bot * wy + 0.5)
                    else
                        local o0 = x0 * bpp
                        local o1 = x1 * bpp
                        local doff = dx * bpp
                        for ch = 0, bpp - 1 do
                            local top = srow0[o0 + ch] * wx0 + srow0[o1 + ch] * wx
                            local bot = srow1[o0 + ch] * wx0 + srow1[o1 + ch] * wx
                            drow[doff + ch] = math.floor(top * wy0 + bot * wy + 0.5)
                        end
                    end
                end
            end
        end
    elseif info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local sstride = info.stride
        local dstride = out.stride
        for dy = 0, th - 1 do
            local sy = math.min(sh - 1, math.floor(dy * sh / th))
            local sbase = sy * sstride
            local dbase = dy * dstride
            for dx = 0, tw - 1 do
                local sx = math.min(sw - 1, math.floor(dx * sw / tw))
                local soff = sbase + sx * bpp + 1
                local doff = dbase + dx * bpp + 1
                for ch = 0, bpp - 1 do
                    ddata[doff + ch] = sdata[soff + ch] or 0
                end
            end
        end
    else
        local ok_sc, scaled = pcall(function()
            return type(bb.scale) == "function" and bb:scale(tw, th) or nil
        end)
        if not (ok_sc and scaled ~= nil) then
            local RenderImage = safeRequire("ui/renderimage")
            if type(RenderImage) == "table" and type(RenderImage.scaleBlitBuffer) == "function" then
                ok_sc, scaled = pcall(RenderImage.scaleBlitBuffer, RenderImage, bb, tw, th, false)
            end
        end
        if ok_sc and scaled ~= nil then
            UTIL.safeFree(out)
            out = scaled
        end
    end

    return out
end

function UTIL.scaleBlitbuffer(bb, dst_w, dst_h)
    local info = UTIL.inspectBlitbuffer(bb)
    if not info then
        return bb, false
    end
    local tw = math.max(1, math.floor(tonumber(dst_w) or info.w))
    local th = math.max(1, math.floor(tonumber(dst_h) or info.h))
    if tw == info.w and th == info.h then
        return bb, false
    end

    local out = ImagePipeline.scaleBlitbufferCopy(bb, tw, th)
    if out == nil or out == bb then
        return bb, false
    end

    -- INVARIANT(§1.1): Explicitly free superseded Blitbuffer immediately.
    UTIL.safeFree(bb)
    return out, true
end

function UTIL.rotateBlitbuffer(bb, deg)
    local rot = UTIL.normalizeRotation(deg)
    if rot == 0 or bb == nil then
        return bb, false
    end

    if type(bb.rotatedCopy) == "function" then
        local rotated = bb:rotatedCopy(rot)
        if rotated and rotated ~= bb then
            UTIL.safeFree(bb)
            return rotated, true
        end
    end

    local info = UTIL.inspectBlitbuffer(bb)
    if not info then
        return bb, false
    end
    local sw, sh = info.w, info.h
    local dw = (rot == 90 or rot == 270) and sh or sw
    local dh = (rot == 90 or rot == 270) and sw or sh
    local out = allocLikeBlitbuffer(bb, dw, dh, info.bb_type, info.bpp, info.is_rgb)

    if info.is_table_bytes then
        local sdata = bb.data
        local ddata = out.data
        local bpp = info.bpp
        for sy = 0, sh - 1 do
            for sx = 0, sw - 1 do
                local dx, dy
                if rot == 90 then
                    dx = sh - 1 - sy
                    dy = sx
                elseif rot == 180 then
                    dx = sw - 1 - sx
                    dy = sh - 1 - sy
                else -- 270
                    dx = sy
                    dy = sw - 1 - sx
                end
                local soff = sy * info.stride + sx * bpp + 1
                local doff = dy * out.stride + dx * bpp + 1
                for ch = 0, bpp - 1 do
                    ddata[doff + ch] = sdata[soff + ch] or 0
                end
            end
        end
    end

    -- INVARIANT(§1.1): Explicitly free superseded Blitbuffer immediately.
    UTIL.safeFree(bb)
    return out, true
end

-- ============================================================================
-- Engine 1: libturbojpeg Low-Memory JPEG Decoder (DCT Scaling + Region Crop)
-- ============================================================================

local function ensureTurboJpeg()
    if HOST.tj_checked then
        return HOST.tj_lib, HOST.tj_init_fn
    end
    HOST.tj_checked = true
    if not ffi then
        return nil, nil
    end

    safeRequire("ffi/turbojpeg_h")
    -- Safely add missing declarations without colliding with KOReader's ffi/turbojpeg_h.
    pcall(ffi.cdef, [[
        typedef void *tjhandle;
        tjhandle tj3Init(int);
        tjhandle tj3InitVersion(int, int);
        int tj3Set(tjhandle, int, int);
        int tj3Get(tjhandle, int);
        char *tj3GetErrorStr(tjhandle);
        int tj3DecompressHeader(tjhandle, const unsigned char *, size_t);
        int tj3Decompress8(tjhandle, const unsigned char *, size_t, unsigned char *, int, int);
        void tj3Destroy(tjhandle);
    ]])
    pcall(ffi.cdef, [[
        typedef struct { int num; int denom; } ma_tjscalingfactor;
        typedef struct { int x; int y; int w; int h; } ma_tjregion;
        ma_tjscalingfactor *tj3GetScalingFactors(int *numScalingFactors);
        int tj3SetScalingFactor(tjhandle handle, ma_tjscalingfactor scalingFactor);
        int tj3SetCroppingRegion(tjhandle handle, ma_tjregion croppingRegion);
    ]])

    local lib = loadSharedLib(
        { "turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg" },
        { "libturbojpeg.so.0.5.0", "libturbojpeg.so.0.4.0", "libturbojpeg.so.0.3.0", "libturbojpeg.so.0", "libturbojpeg.so" }
    )
    if not lib then
        return nil, nil
    end

    local ok_init = pcall(function() return lib.tj3Init ~= nil end)
    local init_fn
    if ok_init then
        init_fn = function(init_type)
            return lib.tj3Init(init_type)
        end
    else
        init_fn = function(init_type)
            return lib.tj3InitVersion(init_type, 3002000)
        end
    end

    -- Android's libkoreader-monolibtic.so only exports the core 11 tj3* symbols declared
    -- in KOReader's ffi/turbojpeg_h.lua, omitting tj3GetScalingFactors / tj3SetScalingFactor
    -- and tj3SetCroppingRegion. Probe them safely so Android degrades cleanly to direct
    -- tj3Decompress8 + Blitbuffer crop/scale instead of failing with undefined symbol.
    local has_scale = pcall(function()
        return lib.tj3GetScalingFactors ~= nil and lib.tj3SetScalingFactor ~= nil
    end)
    local has_crop = pcall(function()
        return lib.tj3SetCroppingRegion ~= nil
    end)

    HOST.tj_lib = lib
    HOST.tj_init_fn = init_fn
    HOST.tj_has_scale = has_scale
    HOST.tj_has_crop = has_crop
    return lib, init_fn
end

--- Scan JPEG header segments (before SOS) for an Adobe APP14 ("Adobe\0") marker.
-- Adobe APP14 CMYK/YCCK JPEGs store inverted (255-C, 255-M, 255-Y, 255-K) channels in libjpeg-turbo.
local function hasAdobeApp14Marker(bytes)
    local len = #bytes
    local pos = 3
    while pos <= len - 1 do
        if bytes:byte(pos) ~= 0xFF then
            local next_ff = bytes:find("\255", pos, true)
            if not next_ff then
                return false
            end
            pos = next_ff
        end
        while pos <= len and bytes:byte(pos) == 0xFF do
            pos = pos + 1
        end
        if pos > len then
            return false
        end
        local marker = bytes:byte(pos)
        pos = pos + 1
        if marker == 0xDA or marker == 0xD9 then
            return false
        elseif marker == 0x00 or marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
            pos = pos + 0
        else
            local seg_len = readU16BE(bytes, pos)
            if not seg_len or seg_len < 2 then
                return false
            end
            if marker == 0xEE and seg_len >= 14 and pos + 13 <= len then
                if bytes:sub(pos + 2, pos + 7) == "Adobe\0" then
                    return true
                end
            end
            pos = pos + seg_len
        end
    end
    return false
end

local function tjScaledDim(dim, num, denom)
    return math.floor((dim * num + denom - 1) / denom)
end

local function tjMcuWidthForSubsamp(subsamp)
    -- TJSAMP_422=1, TJSAMP_420=2, TJSAMP_410=7 -> 16; TJSAMP_411=5 -> 32; others -> 8.
    if subsamp == 1 or subsamp == 2 or subsamp == 7 then
        return 16
    elseif subsamp == 5 then
        return 32
    end
    return 8
end

function DEC.decodeJpegTurbo(bytes, opts)
    local BB = UTIL.getBlitbuffer()
    local tj, tj_init = ensureTurboJpeg()
    if not BB or not tj or not tj_init or not ffi then
        return nil, nil, "turbojpeg unavailable", false
    end

    local TJINIT_DECOMPRESS = 1
    local TJPF_RGB = 0
    local TJPF_BGR = 1
    local TJPF_GRAY = 6
    local TJPF_CMYK = 11
    local TJPARAM_SUBSAMP = 4
    local TJPARAM_JPEGWIDTH = 5
    local TJPARAM_JPEGHEIGHT = 6
    local TJPARAM_COLORSPACE = 8
    local TJPARAM_SCANLIMIT = 13
    local TJPARAM_MAXMEMORY = 23
    local TJCS_CMYK = 3
    local TJCS_YCCK = 4

    local handle = tj_init(TJINIT_DECOMPRESS)
    if handle == nil then
        return nil, nil, "tj3Init failed", false
    end

    local out_bb = nil
    local cmyk_ptr = nil
    local ok, res_bb, res_meta, res_err = pcall(function()
        -- Memory & progressive scan bomb protection (32 MiB ceiling, 100 scans max).
        tj.tj3Set(handle, TJPARAM_MAXMEMORY, 32)
        tj.tj3Set(handle, TJPARAM_SCANLIMIT, 100)

        local src_ptr = ffi.cast("const unsigned char *", bytes)
        local src_len = #bytes
        if tj.tj3DecompressHeader(handle, src_ptr, src_len) < 0 then
            return nil, nil, "tj3DecompressHeader failed"
        end

        local orig_w = tonumber(tj.tj3Get(handle, TJPARAM_JPEGWIDTH)) or 0
        local orig_h = tonumber(tj.tj3Get(handle, TJPARAM_JPEGHEIGHT)) or 0
        local subsamp = tonumber(tj.tj3Get(handle, TJPARAM_SUBSAMP)) or 2
        local colorspace = tonumber(tj.tj3Get(handle, TJPARAM_COLORSPACE)) or 0
        if orig_w <= 0 or orig_h <= 0 then
            return nil, nil, "invalid JPEG dimensions", true
        end
        local is_cmyk_family = (colorspace == TJCS_YCCK or colorspace == TJCS_CMYK)
        local is_adobe_cmyk = is_cmyk_family and ((colorspace == TJCS_YCCK) or hasAdobeApp14Marker(bytes))

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local bpp = want_color and 3 or 1
        local bb_type = want_color and BB.TYPE_BBRGB24 or BB.TYPE_BB8
        local pixel_fmt = want_color and (has_bgr and TJPF_BGR or TJPF_RGB) or TJPF_GRAY

        local dst_w, dst_h, needs_lowmem = ImagePipeline.computeBudgetedTarget(
            orig_w, orig_h, bpp, opts.is_high_ram, opts.max_w, opts.max_h
        )
        local budget_bytes = opts.is_high_ram and ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM
            or ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM

        local sf_num, sf_denom = 1, 1
        local dec_w, dec_h = orig_w, orig_h
        local used_lowmem = false

        -- Select DCT scaling factor unless caller forbids scaling (applied_ops.fitted / dithered)
        -- or host TurboJPEG lacks tj3GetScalingFactors (Android libkoreader-monolibtic.so).
        local region_exceeds_budget = false
        if type(opts.region) == "table" then
            local rrw = math.max(1, math.floor(tonumber(opts.region.w) or orig_w))
            local rrh = math.max(1, math.floor(tonumber(opts.region.h) or orig_h))
            region_exceeds_budget = (rrw * rrh * bpp > budget_bytes)
                or (rrw * rrh * 4 > ImagePipeline.LOWMEM_WORK_MAX_BYTES)
        end
        if HOST.tj_has_scale and not opts.skip_scale
            and ((not opts.region and (dst_w < orig_w or dst_h < orig_h or needs_lowmem))
                or region_exceeds_budget) then
            local target_w, target_h = dst_w, dst_h
            if region_exceeds_budget and type(opts.region) == "table" then
                local rrw = math.max(1, math.floor(tonumber(opts.region.w) or orig_w))
                local rrh = math.max(1, math.floor(tonumber(opts.region.h) or orig_h))
                local rdw, rdh = ImagePipeline.computeBudgetedTarget(rrw, rrh, bpp, opts.is_high_ram, opts.max_w, opts.max_h)
                target_w = math.max(1, math.floor(orig_w * (rdw / rrw)))
                target_h = math.max(1, math.floor(orig_h * (rdh / rrh)))
            end
            local nsf = ffi.new("int[1]")
            local sfs = tj.tj3GetScalingFactors(nsf)
            local count = tonumber(nsf[0]) or 0
            local best_num, best_denom = nil, nil
            local best_area = nil
            local fallback_num, fallback_denom = nil, nil
            local fallback_area = 0

            for idx = 0, count - 1 do
                local n = tonumber(sfs[idx].num)
                local d = tonumber(sfs[idx].denom)
                if n and d and d > 0 and n <= d then
                    local sw = tjScaledDim(orig_w, n, d)
                    local sh = tjScaledDim(orig_h, n, d)
                    local eff_out = sw * sh * bpp
                    local eff_work = sw * sh * 4
                    if region_exceeds_budget and type(opts.region) == "table" then
                        local crw = tjScaledDim(math.max(1, math.floor(tonumber(opts.region.w) or orig_w)), n, d)
                        local crh = tjScaledDim(math.max(1, math.floor(tonumber(opts.region.h) or orig_h)), n, d)
                        eff_out = crw * crh * bpp
                        eff_work = crw * crh * 4
                    end
                    if eff_out <= budget_bytes and eff_work <= ImagePipeline.LOWMEM_WORK_MAX_BYTES then
                        local area = sw * sh
                        if sw >= target_w and sh >= target_h then
                            if best_area == nil or area < best_area then
                                best_area = area
                                best_num, best_denom = n, d
                            end
                        end
                        if area > fallback_area then
                            fallback_area = area
                            fallback_num, fallback_denom = n, d
                        end
                    end
                end
            end

            if best_num then
                sf_num, sf_denom = best_num, best_denom
            elseif fallback_num then
                sf_num, sf_denom = fallback_num, fallback_denom
            end

            if sf_num ~= sf_denom then
                local sf = ffi.new("ma_tjscalingfactor", { sf_num, sf_denom })
                if tj.tj3SetScalingFactor(handle, sf) == 0 then
                    dec_w = tjScaledDim(orig_w, sf_num, sf_denom)
                    dec_h = tjScaledDim(orig_h, sf_num, sf_denom)
                    used_lowmem = true
                else
                    sf_num, sf_denom = 1, 1
                end
            end
        end

        local trim_x = 0
        local post_crop_rect = nil
        local want_w, want_h = dec_w, dec_h

        if type(opts.region) == "table" then
            local raw_rx = math.max(0, math.floor(tonumber(opts.region.x) or 0))
            local raw_ry = math.max(0, math.floor(tonumber(opts.region.y) or 0))
            local raw_rw = math.max(1, math.floor(tonumber(opts.region.w) or orig_w))
            local raw_rh = math.max(1, math.floor(tonumber(opts.region.h) or orig_h))
            local rx = UTIL.clampInt(math.floor(raw_rx * dec_w / orig_w), 0, dec_w - 1)
            local ry = UTIL.clampInt(math.floor(raw_ry * dec_h / orig_h), 0, dec_h - 1)
            local rw = UTIL.clampInt(math.max(1, math.floor(raw_rw * dec_w / orig_w + 0.5)), 1, dec_w - rx)
            local rh = UTIL.clampInt(math.max(1, math.floor(raw_rh * dec_h / orig_h + 0.5)), 1, dec_h - ry)

            if HOST.tj_has_crop then
                -- TurboJPEG requires croppingRegion.x to be evenly divisible by scaled MCU width.
                local mcu_w = math.max(1, tjScaledDim(tjMcuWidthForSubsamp(subsamp), sf_num, sf_denom))
                local aligned_x = math.floor(rx / mcu_w) * mcu_w
                trim_x = rx - aligned_x
                local aligned_w = math.min(dec_w - aligned_x, rw + trim_x)

                local crop_struct = ffi.new("ma_tjregion", { aligned_x, ry, aligned_w, rh })
                if tj.tj3SetCroppingRegion(handle, crop_struct) < 0 then
                    return nil, nil, "tj3SetCroppingRegion failed"
                end
                dec_w = aligned_w
                dec_h = rh
                want_w = rw
                want_h = rh
                used_lowmem = true
            else
                -- Android libkoreader-monolibtic.so omits tj3SetCroppingRegion: crop after decode.
                post_crop_rect = { x = rx, y = ry, w = rw, h = rh }
                used_lowmem = true
            end
        end

        -- Guard against OOM when host TurboJPEG lacks DCT scaling (e.g. Android monolibtic).
        local est_work = dec_w * dec_h * (is_cmyk_family and 4 or bpp)
        if est_work <= 0 or est_work > ImagePipeline.LOWMEM_WORK_MAX_BYTES then
            return nil, nil, "ycck scratch buffer exceeds work memory cap", false
        end

        out_bb = BB.new(dec_w, dec_h, bb_type)
        if is_cmyk_family then
            -- Print-scan Japanese manga frequently uses Adobe APP14 YCCK/CMYK JPEGs: TurboJPEG
            -- cannot directly convert YCCK/CMYK->RGB/GRAY, so decode TJPF_CMYK (4 Bpp) into an
            -- explicit C-heap scratch buffer and convert directly into RGB/BGR/GRAY.
            -- Adobe APP14 stores inverted channels (C_inv=255-C_ink, ..., K_inv=255-K_ink), so
            -- RGB = (c*k/255, m*k/255, y*k/255); non-Adobe CMYK uses ((255-c)*(255-k)/255).
            -- INVARIANT(§1.1): Allocate C-heap scratch buffer via malloc and explicitly free in all
            -- branches rather than pinning multi-MiB arrays in LuaJIT's 32-bit GC arena.
            local cmyk_stride = dec_w * 4
            local cmyk_bytes = cmyk_stride * dec_h
            pcall(ffi.cdef, "void *malloc(size_t size); void free(void *ptr);")
            cmyk_ptr = ffi.C.malloc(cmyk_bytes)
            if cmyk_ptr == nil then
                UTIL.safeFree(out_bb)
                out_bb = nil
                return nil, nil, "ycck scratch malloc failed", false
            end
            local cmyk_buf = ffi.cast("uint8_t *", cmyk_ptr)
            if tj.tj3Decompress8(handle, src_ptr, src_len, cmyk_buf, cmyk_stride, TJPF_CMYK) < 0 then
                ffi.C.free(cmyk_ptr)
                cmyk_ptr = nil
                UTIL.safeFree(out_bb)
                out_bb = nil
                return nil, nil, "tj3Decompress8 (YCCK) failed", false
            end
            local dst_base = ffi.cast("uint8_t *", out_bb.data)
            local dst_stride = out_bb.stride
            if want_color then
                local r_off = has_bgr and 2 or 0
                local b_off = has_bgr and 0 or 2
                for y = 0, dec_h - 1 do
                    local srow = cmyk_buf + y * cmyk_stride
                    local drow = dst_base + y * dst_stride
                    for x = 0, dec_w - 1 do
                        local so = x * 4
                        local r, g, b
                        if is_adobe_cmyk then
                            local k = srow[so + 3]
                            r = math.floor(srow[so] * k / 255)
                            g = math.floor(srow[so + 1] * k / 255)
                            b = math.floor(srow[so + 2] * k / 255)
                        else
                            local nk = 255 - srow[so + 3]
                            r = math.floor((255 - srow[so]) * nk / 255)
                            g = math.floor((255 - srow[so + 1]) * nk / 255)
                            b = math.floor((255 - srow[so + 2]) * nk / 255)
                        end
                        local doff = x * 3
                        drow[doff + r_off] = r
                        drow[doff + 1] = g
                        drow[doff + b_off] = b
                    end
                end
            else
                for y = 0, dec_h - 1 do
                    local srow = cmyk_buf + y * cmyk_stride
                    local drow = dst_base + y * dst_stride
                    for x = 0, dec_w - 1 do
                        local so = x * 4
                        local r, g, b
                        if is_adobe_cmyk then
                            local k = srow[so + 3]
                            r = math.floor(srow[so] * k / 255)
                            g = math.floor(srow[so + 1] * k / 255)
                            b = math.floor(srow[so + 2] * k / 255)
                        else
                            local nk = 255 - srow[so + 3]
                            r = math.floor((255 - srow[so]) * nk / 255)
                            g = math.floor((255 - srow[so + 1]) * nk / 255)
                            b = math.floor((255 - srow[so + 2]) * nk / 255)
                        end
                        drow[x] = math.floor((77 * r + 150 * g + 29 * b) / 256)
                    end
                end
            end
            ffi.C.free(cmyk_ptr)
            cmyk_ptr = nil
        elseif tj.tj3Decompress8(handle, src_ptr, src_len, ffi.cast("unsigned char *", out_bb.data), out_bb.stride, pixel_fmt) < 0 then
            UTIL.safeFree(out_bb)
            out_bb = nil
            return nil, nil, "tj3Decompress8 failed", true
        end

        if post_crop_rect ~= nil then
            local cropped_bb = UTIL.cropBlitbuffer(out_bb, post_crop_rect)
            out_bb = cropped_bb
        elseif trim_x > 0 or dec_w ~= want_w then
            local cropped_bb = UTIL.cropBlitbuffer(out_bb, { x = trim_x, y = 0, w = want_w, h = want_h })
            out_bb = cropped_bb
        end

        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = orig_w,
            orig_h = orig_h,
            used_lowmem = used_lowmem,
            decoder = "libturbojpeg",
        }, nil
    end)

    -- INVARIANT(§1.1): Always destroy TurboJPEG handle, C scratch buffer, and any uncommitted Blitbuffer.
    if cmyk_ptr ~= nil then
        ffi.C.free(cmyk_ptr)
        cmyk_ptr = nil
    end
    tj.tj3Destroy(handle)
    if out_bb ~= nil then
        UTIL.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    local attempted = (res_meta ~= nil)
        or (res_err ~= "cmyk_fallback_to_mupdf"
            and res_err ~= "tj3Decompress8 (YCCK) failed"
            and res_err ~= "ycck scratch buffer exceeds work memory cap"
            and res_err ~= "ycck scratch malloc failed")
    return res_bb, res_meta, res_err, attempted
end

function DEC.decodeJpegKoFallback(bytes, opts)
    if not HOST.ffi_jpeg_checked then
        HOST.ffi_jpeg_checked = true
        HOST.ffi_jpeg_mod = safeRequire("ffi/jpeg")
    end
    local ko_jpeg = HOST.ffi_jpeg_mod
    if type(ko_jpeg) ~= "table" or type(ko_jpeg.openDocumentFromMem) ~= "function" then
        return nil, nil, "ffi/jpeg unavailable"
    end
    local ok, bb, orig_w, orig_h = pcall(ko_jpeg.openDocumentFromMem, bytes, opts.want_color == true, #bytes)
    if not ok or bb == nil then
        return nil, nil, tostring(bb)
    end
    if type(opts.region) == "table" then
        bb = UTIL.cropBlitbuffer(bb, opts.region)
    end
    return bb, {
        orig_w = orig_w or bb:getWidth(),
        orig_h = orig_h or bb:getHeight(),
        used_lowmem = false,
        decoder = "ffi/jpeg",
    }, nil
end

-- ============================================================================
-- Engine 2: SIGABRT-Immune PNG Integrity Validator + Safe MuPDF Wrapper
-- (NEVER invokes unprotected libpng png_read_* without C setjmp/longjmp!)
-- ============================================================================

local function xor32Pure(a, b)
    local res = 0
    local bit_val = 1
    while a > 0 or b > 0 do
        local ab = a % 2
        local bb = b % 2
        if ab ~= bb then
            res = res + bit_val
        end
        a = math.floor(a / 2)
        b = math.floor(b / 2)
        bit_val = bit_val * 2
    end
    return res
end

local PNG_CRC32_TABLE = {}
for idx = 0, 255 do
    local c = idx
    for _bit = 1, 8 do
        if (c % 2) == 1 then
            if bit_mod then
                c = bit_mod.bxor(bit_mod.rshift(c, 1), 0xEDB88320)
                if c < 0 then
                    c = c + 4294967296
                end
            else
                c = xor32Pure(math.floor(c / 2), 3988292384)
            end
        else
            c = math.floor(c / 2)
        end
    end
    PNG_CRC32_TABLE[idx] = c
end

local function computePngCrc32(bytes, start_pos, end_pos)
    if bit_mod then
        local bxor = bit_mod.bxor
        local band = bit_mod.band
        local rshift = bit_mod.rshift
        local crc = 0xFFFFFFFF
        for i = start_pos, end_pos do
            local b = bytes:byte(i)
            crc = bxor(rshift(crc, 8), PNG_CRC32_TABLE[band(bxor(crc, b), 0xFF)])
        end
        crc = bxor(crc, 0xFFFFFFFF)
        if crc < 0 then
            crc = crc + 4294967296
        end
        return crc
    end
    local crc = 4294967295
    for i = start_pos, end_pos do
        local b = bytes:byte(i)
        local t_idx = xor32Pure(crc % 256, b)
        crc = xor32Pure(math.floor(crc / 256), PNG_CRC32_TABLE[t_idx])
    end
    return xor32Pure(crc, 4294967295)
end

local function isValidPngChunkType(bytes, pos)
    local c1, c2, c3, c4 = bytes:byte(pos, pos + 3)
    if not c4 then
        return false
    end
    local function isAlpha(b)
        return (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
    end
    return isAlpha(c1) and isAlpha(c2) and isAlpha(c3) and isAlpha(c4)
end

local function isValidPngIhdrFormat(color_type, bit_depth)
    if color_type == 0 then
        return bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16
    elseif color_type == 2 or color_type == 4 or color_type == 6 then
        return bit_depth == 8 or bit_depth == 16
    elseif color_type == 3 then
        return bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8
    end
    return false
end

--- Strictly validate PNG signature, IHDR metadata, chunk bounds, IEEE CRC-32 of every chunk,
--- presence of non-empty IDAT payload, and terminating IEND chunk BEFORE calling any C decoder.
-- @tparam string bytes
-- @treturn boolean valid
-- @treturn string|nil err
local function validatePngIntegrity(bytes)
    if type(bytes) ~= "string" then
        return false, "invalid PNG buffer"
    end
    local len = #bytes
    if len < 33 or bytes:sub(1, 8) ~= "\137PNG\r\n\026\n" then
        return false, "truncated or invalid PNG signature"
    end

    local pos = 9
    local saw_ihdr = false
    local saw_iend = false
    local idat_bytes = 0

    while pos <= len do
        if pos + 11 > len then
            return false, "truncated PNG chunk header"
        end
        local chunk_len = readU32BE(bytes, pos)
        if not chunk_len or chunk_len > 2147483647 then
            return false, "invalid PNG chunk length"
        end
        local next_pos = pos + 12 + chunk_len
        if next_pos > len + 1 or next_pos <= pos then
            return false, "truncated PNG chunk payload"
        end
        if not isValidPngChunkType(bytes, pos + 4) then
            return false, "invalid PNG chunk type"
        end

        local ctype = bytes:sub(pos + 4, pos + 7)
        local stored_crc = readU32BE(bytes, pos + 8 + chunk_len)
        local calc_crc = computePngCrc32(bytes, pos + 4, pos + 7 + chunk_len)
        if stored_crc ~= calc_crc then
            return false, "corrupt PNG chunk CRC (" .. ctype .. ")"
        end

        if pos == 9 then
            if ctype ~= "IHDR" or chunk_len ~= 13 then
                return false, "missing or malformed PNG IHDR chunk"
            end
            local w = readU32BE(bytes, 17)
            local h = readU32BE(bytes, 21)
            local bit_depth, color_type, compression, filter_m, interlace = bytes:byte(25, 29)
            if not w or not h or w <= 0 or h <= 0 or w > 2147483647 or h > 2147483647 then
                return false, "invalid PNG IHDR dimensions"
            end
            if not isValidPngIhdrFormat(color_type, bit_depth)
                or compression ~= 0 or filter_m ~= 0 or (interlace ~= 0 and interlace ~= 1) then
                return false, "invalid PNG IHDR fields"
            end
            saw_ihdr = true
        elseif ctype == "IHDR" then
            return false, "duplicate PNG IHDR chunk"
        elseif ctype == "IDAT" then
            idat_bytes = idat_bytes + chunk_len
        elseif ctype == "IEND" then
            if chunk_len ~= 0 then
                return false, "malformed PNG IEND chunk"
            end
            saw_iend = true
            break
        end

        pos = next_pos
    end

    if not saw_ihdr then
        return false, "missing PNG IHDR chunk"
    end
    if idat_bytes <= 0 then
        return false, "missing PNG IDAT payload"
    end
    if not saw_iend then
        return false, "missing PNG IEND chunk"
    end
    return true, nil
end

ImagePipeline.validatePngIntegrity = validatePngIntegrity

-- Shared direct sample extractor + premultiplied-alpha-over-white compositor + box downscaler.
-- Eliminates any need for unprotected raw fz_scale_pixmap calls or intermediate Blitbuffers.
function UTIL.copySamplesToBlitbuffer(
    samples, src_stride, ncomp, src_is_bgr,
    slice_x, slice_y, slice_w, slice_h,
    dst_w, dst_h, want_color, has_bgr, BB
)
    local bb_type = want_color and BB.TYPE_BBRGB24 or BB.TYPE_BB8
    local out_bb = BB.new(dst_w, dst_h, bb_type)
    local dst_base = ffi.cast("uint8_t *", out_bb.data)
    local src_r_off = src_is_bgr and 2 or 0
    local src_b_off = src_is_bgr and 0 or 2
    local dst_r_off = has_bgr and 2 or 0
    local dst_b_off = has_bgr and 0 or 2

    if dst_w == slice_w and dst_h == slice_h then
        for dy = 0, slice_h - 1 do
            local srow = samples + (slice_y + dy) * src_stride
            local drow = dst_base + dy * out_bb.stride
            for dx = 0, slice_w - 1 do
                local sx = slice_x + dx
                local r, g, b
                if ncomp == 1 then
                    r = srow[sx]
                    g, b = r, r
                elseif ncomp == 2 then
                    local off = sx * 2
                    local a = srow[off + 1]
                    local v = (a == 255) and srow[off] or math.min(255, srow[off] + (255 - a))
                    r, g, b = v, v, v
                elseif ncomp == 3 then
                    local off = sx * 3
                    r = srow[off + src_r_off]
                    g = srow[off + 1]
                    b = srow[off + src_b_off]
                else -- ncomp == 4 (premultiplied RGBA/BGRA composited over pure white)
                    local off = sx * 4
                    local inv_a = 255 - srow[off + 3]
                    r = math.min(255, srow[off + src_r_off] + inv_a)
                    g = math.min(255, srow[off + 1] + inv_a)
                    b = math.min(255, srow[off + src_b_off] + inv_a)
                end
                if want_color then
                    local doff = dx * 3
                    drow[doff + dst_r_off] = r
                    drow[doff + 1] = g
                    drow[doff + dst_b_off] = b
                else
                    drow[dx] = math.floor((77 * r + 150 * g + 29 * b) / 256)
                end
            end
        end
    else
        -- Area-averaged downscale directly into budgeted output Blitbuffer (zero fz_scale_pixmap!).
        local sy_lim = slice_y + slice_h
        local sx_lim = slice_x + slice_w
        for dy = 0, dst_h - 1 do
            local sy0 = slice_y + math.floor(dy * slice_h / dst_h)
            local sy1 = math.max(sy0 + 1, math.min(sy_lim, slice_y + math.floor((dy + 1) * slice_h / dst_h)))
            local drow = dst_base + dy * out_bb.stride
            for dx = 0, dst_w - 1 do
                local sx0 = slice_x + math.floor(dx * slice_w / dst_w)
                local sx1 = math.max(sx0 + 1, math.min(sx_lim, slice_x + math.floor((dx + 1) * slice_w / dst_w)))
                local count = (sy1 - sy0) * (sx1 - sx0)
                if want_color then
                    local ar, ag, ab = 0, 0, 0
                    for sy = sy0, sy1 - 1 do
                        local srow = samples + sy * src_stride
                        for sx = sx0, sx1 - 1 do
                            local r, g, b
                            if ncomp == 1 then
                                r = srow[sx]
                                g, b = r, r
                            elseif ncomp == 2 then
                                local off = sx * 2
                                local a = srow[off + 1]
                                local v = (a == 255) and srow[off] or math.min(255, srow[off] + (255 - a))
                                r, g, b = v, v, v
                            elseif ncomp == 3 then
                                local off = sx * 3
                                r = srow[off + src_r_off]
                                g = srow[off + 1]
                                b = srow[off + src_b_off]
                            else
                                local off = sx * 4
                                local inv_a = 255 - srow[off + 3]
                                r = math.min(255, srow[off + src_r_off] + inv_a)
                                g = math.min(255, srow[off + 1] + inv_a)
                                b = math.min(255, srow[off + src_b_off] + inv_a)
                            end
                            ar = ar + r
                            ag = ag + g
                            ab = ab + b
                        end
                    end
                    local doff = dx * 3
                    drow[doff + dst_r_off] = math.floor((ar + count * 0.5) / count)
                    drow[doff + 1] = math.floor((ag + count * 0.5) / count)
                    drow[doff + dst_b_off] = math.floor((ab + count * 0.5) / count)
                else
                    local aluma = 0
                    for sy = sy0, sy1 - 1 do
                        local srow = samples + sy * src_stride
                        for sx = sx0, sx1 - 1 do
                            local luma
                            if ncomp == 1 then
                                luma = srow[sx]
                            elseif ncomp == 2 then
                                local off = sx * 2
                                local a = srow[off + 1]
                                luma = (a == 255) and srow[off] or math.min(255, srow[off] + (255 - a))
                            elseif ncomp == 3 then
                                local off = sx * 3
                                local r = srow[off + src_r_off]
                                local g = srow[off + 1]
                                local b = srow[off + src_b_off]
                                luma = math.floor((77 * r + 150 * g + 29 * b) / 256)
                            else
                                local off = sx * 4
                                local inv_a = 255 - srow[off + 3]
                                local r = math.min(255, srow[off + src_r_off] + inv_a)
                                local g = math.min(255, srow[off + 1] + inv_a)
                                local b = math.min(255, srow[off + src_b_off] + inv_a)
                                luma = math.floor((77 * r + 150 * g + 29 * b) / 256)
                            end
                            aluma = aluma + luma
                        end
                    end
                    drow[dx] = math.floor((aluma + count * 0.5) / count)
                end
            end
        end
    end

    return out_bb
end

local function ensureKoMupdf()
    if HOST.ko_mupdf_checked then
        return HOST.ko_mupdf_mod
    end
    HOST.ko_mupdf_checked = true
    local mod = safeRequire("ffi/mupdf")
    if type(mod) == "table" and type(mod.renderImage) == "function" then
        HOST.ko_mupdf_mod = mod
    end
    return HOST.ko_mupdf_mod
end

--- Safe MuPDF decode via KOReader's built-in ffi/mupdf.renderImage (C fz_try/fz_catch wrapped).
--- Invokes renderImage with 2 args ONLY (no width/height) so unprotected fz_scale_pixmap is NEVER called,
--- then composites alpha over white, crops/scales into AT-03 byte budget, and explicitly frees raw_bb (§1.1).
function DEC.decodeViaKoMupdf(bytes, opts)
    local BB = UTIL.getBlitbuffer()
    local ko_mupdf = ensureKoMupdf()
    if not BB or not ko_mupdf or not ffi then
        return nil, nil, "ffi/mupdf unavailable", false
    end

    local ok_ren, raw_bb = pcall(ko_mupdf.renderImage, bytes, #bytes)
    if not ok_ren or raw_bb == nil then
        return nil, nil, "mupdf.renderImage failed: " .. tostring(raw_bb), true
    end

    local out_bb = nil
    local ok, res_bb, res_meta, res_err = pcall(function()
        local info = UTIL.inspectBlitbuffer(raw_bb)
        if not info or info.w <= 0 or info.h <= 0 then
            return nil, nil, "empty mupdf.renderImage output"
        end
        local pw, ph = info.w, info.h
        local ncomp = info.bpp
        if ncomp < 1 or ncomp > 4 then
            return nil, nil, "unsupported mupdf.renderImage components"
        end

        local slice_x, slice_y, slice_w, slice_h = 0, 0, pw, ph
        if type(opts.region) == "table" then
            slice_x = UTIL.clampInt(opts.region.x or 0, 0, pw - 1)
            slice_y = UTIL.clampInt(opts.region.y or 0, 0, ph - 1)
            slice_w = UTIL.clampInt(opts.region.w or (pw - slice_x), 1, pw - slice_x)
            slice_h = UTIL.clampInt(opts.region.h or (ph - slice_y), 1, ph - slice_y)
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local src_is_bgr = (ko_mupdf.bgr == true)
        local bpp = want_color and 3 or 1
        local dst_w, dst_h, needs_lowmem = ImagePipeline.computeBudgetedTarget(
            slice_w, slice_h, bpp, opts.is_high_ram, opts.max_w, opts.max_h
        )
        if opts.skip_scale then
            dst_w, dst_h = slice_w, slice_h
        end
        local used_lowmem = (type(opts.region) == "table") or needs_lowmem or (dst_w < slice_w) or (dst_h < slice_h)

        -- Zero-copy fast path when raw_bb already matches exact opaque output geometry & pixel order.
        if slice_x == 0 and slice_y == 0 and slice_w == pw and slice_h == ph
            and dst_w == pw and dst_h == ph
            and ((not want_color and ncomp == 1 and not info.has_alpha)
                or (want_color and ncomp == 3 and info.is_rgb and src_is_bgr == has_bgr)) then
            local direct_bb = raw_bb
            raw_bb = nil
            return direct_bb, {
                orig_w = pw,
                orig_h = ph,
                used_lowmem = used_lowmem,
                decoder = "mupdf-safe",
            }, nil
        end

        local samples = ffi.cast("const uint8_t *", raw_bb.data)
        out_bb = UTIL.copySamplesToBlitbuffer(
            samples, info.stride, ncomp, src_is_bgr,
            slice_x, slice_y, slice_w, slice_h,
            dst_w, dst_h, want_color, has_bgr, BB
        )
        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = pw,
            orig_h = ph,
            used_lowmem = used_lowmem,
            decoder = "mupdf-safe",
        }, nil
    end)

    -- INVARIANT(§1.1): Explicitly release intermediate raw_bb and any uncommitted out_bb on all paths.
    if raw_bb ~= nil then
        UTIL.safeFree(raw_bb)
    end
    if out_bb ~= nil then
        UTIL.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

function DEC.decodePngSafe(bytes, opts)
    local valid, verr = validatePngIntegrity(bytes)
    if not valid then
        return nil, nil, verr or "invalid PNG"
    end

    local bb, meta, err, attempted = DEC.decodeViaKoMupdf(bytes, opts)
    if bb then
        return bb, meta, nil
    end
    if attempted then
        return nil, nil, err or "PNG decode failed"
    end
    return DEC.decodeMupdfIsolated(bytes, opts)
end

-- ============================================================================
-- Engine 3: Direct libwebp.so.7 Decoder (FORBIDS KOReader ffi/webp WebPAnimDecoder)
-- ============================================================================

local function ensureLibWebp()
    if HOST.webp_checked then
        return HOST.webp_lib
    end
    HOST.webp_checked = true
    if not ffi then
        return nil
    end

    -- Direct libwebp.so.7 decode.h ABI (0x0209); NEVER load ffi/webp WebPAnimDecoder (3x RGBA OOM trap).
    pcall(ffi.cdef, [[
        typedef struct {
            uint8_t *rgba;
            int stride;
            size_t size;
        } ma_WebPRGBABuffer;

        typedef struct {
            uint8_t *y;
            uint8_t *u;
            uint8_t *v;
            uint8_t *a;
            int y_stride;
            int u_stride;
            int v_stride;
            int a_stride;
            size_t y_size;
            size_t u_size;
            size_t v_size;
            size_t a_size;
        } ma_WebPYUVABuffer;

        typedef struct {
            int colorspace;
            int width, height;
            int is_external_memory;
            union {
                ma_WebPRGBABuffer RGBA;
                ma_WebPYUVABuffer YUVA;
            } u;
            uint32_t pad[4];
            uint8_t *private_memory;
        } ma_WebPDecBuffer;

        typedef struct {
            int width;
            int height;
            int has_alpha;
            int has_animation;
            int format;
            uint32_t pad[5];
        } ma_WebPBitstreamFeatures;

        typedef struct {
            int bypass_filtering;
            int no_fancy_upsampling;
            int use_cropping;
            int crop_left, crop_top;
            int crop_width, crop_height;
            int use_scaling;
            int scaled_width, scaled_height;
            int use_threads;
            int dithering_strength;
            int flip;
            int alpha_dithering_strength;
            uint32_t pad[5];
        } ma_WebPDecoderOptions;

        typedef struct {
            ma_WebPBitstreamFeatures input;
            ma_WebPDecBuffer output;
            ma_WebPDecoderOptions options;
        } ma_WebPDecoderConfig;

        int WebPInitDecoderConfigInternal(ma_WebPDecoderConfig *config, int version);
        int WebPGetFeaturesInternal(const uint8_t *data, size_t data_size,
                                    ma_WebPBitstreamFeatures *features, int version);
        int WebPDecode(const uint8_t *data, size_t data_size, ma_WebPDecoderConfig *config);
        void WebPFreeDecBuffer(ma_WebPDecBuffer *buffer);
    ]])

    local lib = loadSharedLib(
        { "webp", "7", "webp" },
        { "libwebp.so.7", "libwebp.so" }
    )
    -- Android's libkoreader-monolibtic.so only exports WebPAnimDecoder* (ffi/webp.lua),
    -- omitting WebPGetFeaturesInternal / WebPDecode. Verify required direct symbols exist.
    if lib ~= nil then
        local has_direct = pcall(function()
            return lib.WebPInitDecoderConfigInternal ~= nil
                and lib.WebPGetFeaturesInternal ~= nil
                and lib.WebPDecode ~= nil
                and lib.WebPFreeDecBuffer ~= nil
        end)
        if not has_direct then
            lib = nil
        end
    end
    HOST.webp_lib = lib
    return lib
end

local function ensureKoWebp()
    if HOST.ko_webp_checked then
        return HOST.ko_webp_mod
    end
    HOST.ko_webp_checked = true
    local mod = safeRequire("ffi/webp")
    if type(mod) == "table" and type(mod.fromData) == "function" then
        HOST.ko_webp_mod = mod
    end
    return HOST.ko_webp_mod
end

--- Safe WebP fallback via KOReader's built-in ffi/webp (WebPAnimDecoder*, available in Android
--- libkoreader-monolibtic.so). Explicitly calls webp:close() on all normal & error paths (§1.1).
function DEC.decodeWebpKoDemux(bytes, opts)
    local BB = UTIL.getBlitbuffer()
    local ko_webp = ensureKoWebp()
    if not BB or not ko_webp or not ffi then
        return nil, nil, "ffi/webp unavailable", false
    end

    local ok_open, wdoc = pcall(ko_webp.fromData, bytes, #bytes)
    if not ok_open or wdoc == nil then
        return nil, nil, "ffi/webp.fromData failed: " .. tostring(wdoc), true
    end

    local out_bb = nil
    local ok, res_bb, res_meta, res_err = pcall(function()
        local frame_bb = wdoc:getFrameImage(1, true)
        local info = UTIL.inspectBlitbuffer(frame_bb)
        if not info or info.w <= 0 or info.h <= 0 then
            return nil, nil, "empty ffi/webp frame"
        end
        local pw, ph = info.w, info.h
        local slice_x, slice_y, slice_w, slice_h = 0, 0, pw, ph
        if type(opts.region) == "table" then
            slice_x = UTIL.clampInt(opts.region.x or 0, 0, pw - 1)
            slice_y = UTIL.clampInt(opts.region.y or 0, 0, ph - 1)
            slice_w = UTIL.clampInt(opts.region.w or (pw - slice_x), 1, pw - slice_x)
            slice_h = UTIL.clampInt(opts.region.h or (ph - slice_y), 1, ph - slice_y)
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local bpp = want_color and 3 or 1
        local dst_w, dst_h, needs_lowmem = ImagePipeline.computeBudgetedTarget(
            slice_w, slice_h, bpp, opts.is_high_ram, opts.max_w, opts.max_h
        )
        if opts.skip_scale then
            dst_w, dst_h = slice_w, slice_h
        end
        local used_lowmem = (type(opts.region) == "table") or needs_lowmem or (dst_w < slice_w) or (dst_h < slice_h)

        local samples = ffi.cast("const uint8_t *", frame_bb.data)
        out_bb = UTIL.copySamplesToBlitbuffer(
            samples, info.stride, info.bpp, false,
            slice_x, slice_y, slice_w, slice_h,
            dst_w, dst_h, want_color, has_bgr, BB
        )
        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = pw,
            orig_h = ph,
            used_lowmem = used_lowmem,
            decoder = "ffi/webp",
        }, nil
    end)

    -- INVARIANT(§1.1): Always close WebPAnimDecoder and free any uncommitted Blitbuffer.
    pcall(wdoc.close, wdoc)
    if out_bb ~= nil then
        UTIL.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

function DEC.decodeWebpDirect(bytes, opts)
    local BB = UTIL.getBlitbuffer()
    local webp = ensureLibWebp()
    if not BB or not webp or not ffi then
        return nil, nil, "libwebp.so.7 unavailable", false
    end

    local WEBP_DECODER_ABI_VERSION = 0x0209
    local MODE_RGB = 0
    local MODE_BGR = 2
    local MODE_rgbA = 7
    local MODE_bgrA = 8
    local MODE_YUV = 11
    local MODE_YUVA = 12

    local cfg = ffi.new("ma_WebPDecoderConfig[1]")
    if webp.WebPInitDecoderConfigInternal(cfg, WEBP_DECODER_ABI_VERSION) == 0 then
        return nil, nil, "WebPInitDecoderConfigInternal failed", false
    end

    local out_bb = nil
    local dec_allocated = false

    local ok, res_bb, res_meta, res_err = pcall(function()
        local src_ptr = ffi.cast("const uint8_t *", bytes)
        local src_len = #bytes
        if webp.WebPGetFeaturesInternal(src_ptr, src_len, cfg[0].input, WEBP_DECODER_ABI_VERSION) ~= 0 then
            return nil, nil, "WebPGetFeaturesInternal failed"
        end
        local orig_w = tonumber(cfg[0].input.width) or 0
        local orig_h = tonumber(cfg[0].input.height) or 0
        local has_alpha = (tonumber(cfg[0].input.has_alpha) or 0) ~= 0
        local has_anim = (tonumber(cfg[0].input.has_animation) or 0) ~= 0
        if orig_w <= 0 or orig_h <= 0 or has_anim then
            return nil, nil, has_anim and "animated webp unsupported by single-frame decoder" or "invalid webp dimensions"
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local bpp = want_color and 3 or 1
        local bb_type = want_color and BB.TYPE_BBRGB24 or BB.TYPE_BB8
        local used_lowmem = false

        local eff_w, eff_h = orig_w, orig_h
        if type(opts.region) == "table" then
            local rx = UTIL.clampInt(opts.region.x or 0, 0, orig_w - 1)
            local ry = UTIL.clampInt(opts.region.y or 0, 0, orig_h - 1)
            local rw = UTIL.clampInt(opts.region.w or (orig_w - rx), 1, orig_w - rx)
            local rh = UTIL.clampInt(opts.region.h or (orig_h - ry), 1, orig_h - ry)
            cfg[0].options.use_cropping = 1
            cfg[0].options.crop_left = rx
            cfg[0].options.crop_top = ry
            cfg[0].options.crop_width = rw
            cfg[0].options.crop_height = rh
            eff_w, eff_h = rw, rh
            used_lowmem = true
        end

        local dst_w, dst_h, needs_lowmem = ImagePipeline.computeBudgetedTarget(
            eff_w, eff_h, bpp, opts.is_high_ram, opts.max_w, opts.max_h
        )
        if not opts.skip_scale and (dst_w < eff_w or dst_h < eff_h) then
            cfg[0].options.use_scaling = 1
            cfg[0].options.scaled_width = dst_w
            cfg[0].options.scaled_height = dst_h
            used_lowmem = true
        elseif needs_lowmem then
            used_lowmem = true
        end

        if not want_color then
            cfg[0].output.colorspace = has_alpha and MODE_YUVA or MODE_YUV
        elseif has_alpha then
            cfg[0].output.colorspace = has_bgr and MODE_bgrA or MODE_rgbA
        else
            cfg[0].output.colorspace = has_bgr and MODE_BGR or MODE_RGB
        end

        local status = webp.WebPDecode(src_ptr, src_len, cfg)
        dec_allocated = true
        if status ~= 0 then
            return nil, nil, "WebPDecode failed with status " .. tostring(status)
        end

        local out_w = tonumber(cfg[0].output.width) or 0
        local out_h = tonumber(cfg[0].output.height) or 0
        if out_w <= 0 or out_h <= 0 then
            return nil, nil, "WebPDecode empty output"
        end

        out_bb = BB.new(out_w, out_h, bb_type)
        local dst_base = ffi.cast("uint8_t *", out_bb.data)

        if not want_color then
            local y_ptr = cfg[0].output.u.YUVA.y
            local y_stride = tonumber(cfg[0].output.u.YUVA.y_stride) or out_w
            local a_ptr = has_alpha and cfg[0].output.u.YUVA.a or nil
            local a_stride = tonumber(cfg[0].output.u.YUVA.a_stride) or out_w
            if y_ptr == nil then
                return nil, nil, "WebP YUV plane missing"
            end
            for y = 0, out_h - 1 do
                local yrow = y_ptr + y * y_stride
                local drow = dst_base + y * out_bb.stride
                if a_ptr ~= nil then
                    local arow = a_ptr + y * a_stride
                    for x = 0, out_w - 1 do
                        local yfull = YUV_STUDIO_TO_FULL[yrow[x]]
                        local a = arow[x]
                        if a == 255 then
                            drow[x] = yfull
                        elseif a == 0 then
                            drow[x] = 255
                        else
                            drow[x] = math.floor((yfull * a + 255 * (255 - a) + 127) / 255)
                        end
                    end
                else
                    for x = 0, out_w - 1 do
                        drow[x] = YUV_STUDIO_TO_FULL[yrow[x]]
                    end
                end
            end
        elseif has_alpha then
            -- MODE_rgbA / MODE_bgrA: premultiplied channels composited onto pure white (255).
            local src_rgba = cfg[0].output.u.RGBA.rgba
            local src_stride = tonumber(cfg[0].output.u.RGBA.stride) or (out_w * 4)
            if src_rgba == nil then
                return nil, nil, "WebP rgbA buffer missing"
            end
            for y = 0, out_h - 1 do
                local srow = src_rgba + y * src_stride
                local drow = dst_base + y * out_bb.stride
                for x = 0, out_w - 1 do
                    local soff = x * 4
                    local doff = x * 3
                    local inv_a = 255 - srow[soff + 3]
                    local c0 = srow[soff] + inv_a
                    local c1 = srow[soff + 1] + inv_a
                    local c2 = srow[soff + 2] + inv_a
                    drow[doff] = (c0 > 255) and 255 or c0
                    drow[doff + 1] = (c1 > 255) and 255 or c1
                    drow[doff + 2] = (c2 > 255) and 255 or c2
                end
            end
        else
            local src_rgb = cfg[0].output.u.RGBA.rgba
            local src_stride = tonumber(cfg[0].output.u.RGBA.stride) or (out_w * 3)
            if src_rgb == nil then
                return nil, nil, "WebP RGB buffer missing"
            end
            local row_bytes = out_w * 3
            for y = 0, out_h - 1 do
                ffi.copy(dst_base + y * out_bb.stride, src_rgb + y * src_stride, row_bytes)
            end
        end

        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = orig_w,
            orig_h = orig_h,
            used_lowmem = used_lowmem,
            decoder = "libwebp",
        }, nil
    end)

    -- INVARIANT(§1.1): Always call WebPFreeDecBuffer and release partial Blitbuffer on all paths.
    if dec_allocated then
        webp.WebPFreeDecBuffer(cfg[0].output)
    end
    if out_bb ~= nil then
        UTIL.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

-- ============================================================================
-- Engine 4: Isolated Temporary 32 MiB MuPDF fz_context Fallback
-- ============================================================================

local MUPDF_CANDIDATE_VERSIONS = {
    "1.27.2", "1.27.1", "1.27.0", "1.26.0",
    "1.25.6", "1.25.5", "1.25.4", "1.25.2",
    "1.24.11", "1.24.10", "1.24.9", "1.24.8", "1.24.6",
    "1.23.11", "1.23.10", "1.28.0",
}

local function detectMupdfVersionFromSource()
    local search_paths = package.path or ""
    for pattern in search_paths:gmatch("[^;]+") do
        local candidate = pattern:gsub("%?", "ffi/mupdf")
        local fh = io.open(candidate, "r")
        if fh then
            local head = fh:read(4096) or ""
            fh:close()
            local ver = head:match('FZ_VERSION%s*=%s*"([0-9%.]+)"')
            if ver and ver ~= "" then
                return ver
            end
        end
    end
    return nil
end

local function ensureIsolatedMupdf()
    if HOST.mupdf_checked then
        return HOST.mupdf_lib, HOST.mupdf_ver
    end
    HOST.mupdf_checked = true
    if not ffi then
        return nil, nil
    end

    -- Mandatory pre-load of KOReader ffi/mupdf_h before loading libwrap-mupdf.so.
    local ok_hdr = pcall(require, "ffi/mupdf_h")
    if not ok_hdr then
        return nil, nil
    end

    local lib = loadSharedLib(
        { "wrap-mupdf" },
        { "libwrap-mupdf.so" }
    )
    if not lib then
        return nil, nil
    end

    local detected = detectMupdfVersionFromSource()
    local store_bytes = 32 * 1024 * 1024
    if detected then
        local test_ctx = lib.fz_new_context_imp(nil, nil, store_bytes, detected)
        if test_ctx ~= nil then
            lib.fz_drop_context(test_ctx)
            HOST.mupdf_lib = lib
            HOST.mupdf_ver = detected
            return lib, detected
        end
    end

    for idx = 1, #MUPDF_CANDIDATE_VERSIONS do
        local ver = MUPDF_CANDIDATE_VERSIONS[idx]
        local test_ctx = lib.fz_new_context_imp(nil, nil, store_bytes, ver)
        if test_ctx ~= nil then
            lib.fz_drop_context(test_ctx)
            HOST.mupdf_lib = lib
            HOST.mupdf_ver = ver
            return lib, ver
        end
    end

    return nil, nil
end

function DEC.decodeMupdfIsolated(bytes, opts)
    local BB = UTIL.getBlitbuffer()
    local M, ver = ensureIsolatedMupdf()
    if not BB or not M or not ver or not ffi then
        local fb_bb, fb_meta, fb_err = DEC.decodeViaKoMupdf(bytes, opts)
        if fb_bb then
            return fb_bb, fb_meta, nil
        end
        return nil, nil, fb_err or "isolated MuPDF unavailable"
    end

    local MUPDF_CTX_STORE_BYTES = 32 * 1024 * 1024
    local ctx = M.fz_new_context_imp(nil, nil, MUPDF_CTX_STORE_BYTES, ver)
    if ctx == nil then
        return nil, nil, "fz_new_context_imp failed"
    end

    local buf = nil
    local img = nil
    local pix = nil
    local out_bb = nil

    local ok, res_bb, res_meta, res_err = pcall(function()
        -- Only invoke C fz_try/fz_catch-wrapped mupdf_* entrypoints; NEVER invoke unprotected fz_scale_pixmap.
        buf = M.mupdf_new_buffer_from_shared_data(ctx, ffi.cast("const unsigned char *", bytes), #bytes)
        if buf == nil then
            return nil, nil, "mupdf_new_buffer_from_shared_data failed"
        end
        img = M.mupdf_new_image_from_buffer(ctx, buf)
        M.fz_drop_buffer(ctx, buf)
        buf = nil
        if img == nil then
            return nil, nil, "mupdf_new_image_from_buffer failed"
        end

        local w_ref = ffi.new("int[1]")
        local h_ref = ffi.new("int[1]")
        local subarea = nil
        if type(opts.region) == "table" then
            subarea = ffi.new("fz_irect[1]")
            subarea[0].x0 = math.max(0, math.floor(opts.region.x or 0))
            subarea[0].y0 = math.max(0, math.floor(opts.region.y or 0))
            subarea[0].x1 = subarea[0].x0 + math.max(1, math.floor(opts.region.w or 1))
            subarea[0].y1 = subarea[0].y0 + math.max(1, math.floor(opts.region.h or 1))
        end

        pix = M.mupdf_get_pixmap_from_image(ctx, img, subarea, nil, w_ref, h_ref)
        M.fz_drop_image(ctx, img)
        img = nil
        if pix == nil then
            return nil, nil, "mupdf_get_pixmap_from_image failed"
        end

        local pw = tonumber(M.fz_pixmap_width(ctx, pix)) or 0
        local ph = tonumber(M.fz_pixmap_height(ctx, pix)) or 0
        local orig_w = (tonumber(w_ref[0]) and tonumber(w_ref[0]) > 0) and tonumber(w_ref[0]) or pw
        local orig_h = (tonumber(h_ref[0]) and tonumber(h_ref[0]) > 0) and tonumber(h_ref[0]) or ph
        if pw <= 0 or ph <= 0 then
            return nil, nil, "empty MuPDF pixmap"
        end

        -- If MuPDF ignored subarea and returned the full image, slice requested region during copy.
        local slice_x, slice_y, slice_w, slice_h = 0, 0, pw, ph
        if type(opts.region) == "table" then
            local req_w = math.max(1, math.floor(tonumber(opts.region.w) or pw))
            local req_h = math.max(1, math.floor(tonumber(opts.region.h) or ph))
            if pw == orig_w and ph == orig_h and (req_w < pw or req_h < ph) then
                slice_x = UTIL.clampInt(opts.region.x or 0, 0, pw - 1)
                slice_y = UTIL.clampInt(opts.region.y or 0, 0, ph - 1)
                slice_w = UTIL.clampInt(req_w, 1, pw - slice_x)
                slice_h = UTIL.clampInt(req_h, 1, ph - slice_y)
            end
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local bpp = want_color and 3 or 1
        local dst_w, dst_h, needs_lowmem = ImagePipeline.computeBudgetedTarget(
            slice_w, slice_h, bpp, opts.is_high_ram, opts.max_w, opts.max_h
        )
        if opts.skip_scale then
            dst_w, dst_h = slice_w, slice_h
        end
        local used_lowmem = (subarea ~= nil) or needs_lowmem or (dst_w < slice_w) or (dst_h < slice_h)

        local ncomp = tonumber(M.fz_pixmap_components(ctx, pix)) or 0
        local samples = M.fz_pixmap_samples(ctx, pix)
        if samples == nil or ncomp < 1 or ncomp > 4 then
            return nil, nil, "unsupported MuPDF pixmap components"
        end

        -- Direct copy / box-downscale into target Blitbuffer (zero raw fz_scale_pixmap OOM abort risk!).
        out_bb = UTIL.copySamplesToBlitbuffer(
            samples, pw * ncomp, ncomp, false,
            slice_x, slice_y, slice_w, slice_h,
            dst_w, dst_h, want_color, has_bgr, BB
        )

        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = orig_w,
            orig_h = orig_h,
            used_lowmem = used_lowmem,
            decoder = "mupdf-32m-isolated",
        }, nil
    end)

    -- INVARIANT(§1.1): Drop pixmap, image, buffer & isolated 32 MiB fz_context unconditionally.
    if pix ~= nil then
        M.fz_drop_pixmap(ctx, pix)
    end
    if img ~= nil then
        M.fz_drop_image(ctx, img)
    end
    if buf ~= nil then
        M.fz_drop_buffer(ctx, buf)
    end
    M.fz_drop_context(ctx)
    if out_bb ~= nil then
        UTIL.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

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
            if bb == nil then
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
        bb, meta, err, attempted = DEC.decodeJpegTurbo(bytes, dec_opts)
        if not bb and not attempted then
            bb, meta, err = DEC.decodeJpegKoFallback(bytes, dec_opts)
            if not bb then
                bb, meta, err = DEC.decodeMupdfIsolated(bytes, dec_opts)
            end
        end
    elseif fmt == "png" then
        bb, meta, err = DEC.decodePngSafe(bytes, dec_opts)
    elseif fmt == "webp" then
        -- Prefer libwebp.so.7 direct scaling/cropping; fall back to KOReader's ffi/webp
        -- (WebPAnimDecoder*, exported in Android libkoreader-monolibtic.so) ONLY when direct
        -- symbols are absent. NEVER fall back to MuPDF on WebP (MuPDF 1.27.2 SIGSEGVs on corrupt WebP).
        bb, meta, err, attempted = DEC.decodeWebpDirect(bytes, dec_opts)
        if not bb and not attempted then
            bb, meta, err = DEC.decodeWebpKoDemux(bytes, dec_opts)
        end
    elseif fmt == "gif" then
        local gw, gh = probeGifDimensions(bytes)
        if gw and gh and #bytes >= 14 then
            bb, meta, err = DEC.decodeMupdfIsolated(bytes, dec_opts)
        else
            err = "malformed GIF header"
        end
    elseif fmt == "bmp" or fmt == "tiff" then
        bb, meta, err = DEC.decodeMupdfIsolated(bytes, dec_opts)
    else
        -- Reject unknown/non-image magic payloads in Lua before touching native C decoders.
        err = "unsupported or unknown image format"
    end

    return bb, meta, err
end

-- ============================================================================
-- Coordinate Mapping Helpers for half_rect & crop_rect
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
        or (cur_w > 2 and cur_h > 2 and rx >= 0 and ry >= 0 and rx <= 1.0 and ry <= 1.0 and rw <= 1.0 and rh <= 1.0)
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

    rx = UTIL.clampInt(rx, 0, cur_w - 1)
    ry = UTIL.clampInt(ry, 0, cur_h - 1)
    rw = UTIL.clampInt(rw, 1, cur_w - rx)
    rh = UTIL.clampInt(rh, 1, cur_h - ry)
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

-- ============================================================================
-- Public High-Level Entrypoints: decodeAndTransform & decodeRegionCrop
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
    local dev = UTIL.resolveDevice(o)
    local want_color
    if o.want_color ~= nil then
        want_color = (o.want_color == true)
    else
        want_color = UTIL.deviceHasColorScreen(dev)
    end
    local has_bgr
    if o.has_bgr ~= nil then
        has_bgr = (o.has_bgr == true)
    else
        has_bgr = UTIL.deviceHasBGRFrameBuffer(dev)
    end
    local is_high_ram = (o.is_high_ram == true)
    local rotate_deg = UTIL.normalizeRotation(o.rotate_deg)

    local applied = type(o.applied_ops) == "table" and o.applied_ops or {}
    local skip_fit = (applied.fitted == true) or (applied.dithered == true)
    local skip_filter = (applied.filtered == true)
    local skip_auto_crop = (applied.cropped == true) or (rotate_deg ~= 0)

    local skipped_ops = {
        crop = (applied.cropped == true) or (o.auto_crop == true and rotate_deg ~= 0),
        filter = skip_filter,
        fit = skip_fit,
    }

    local fmt = ImagePipeline.sniffFormat(bytes)
    local probed_w, probed_h = ImagePipeline.probeDimensions(bytes)

    -- Compute decode target box (preserve resolution for half_rect / rotation; strictly nil when skip_fit).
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
        if rotate_deg == 90 or rotate_deg == 270 then
            dec_max_w, dec_max_h = dec_max_h, dec_max_w
        end
        if type(o.half_rect) == "table" and dec_max_w then
            local hr_ratio = 0.5
            if probed_w and probed_w > 0 and tonumber(o.half_rect.w) then
                local hw = tonumber(o.half_rect.w)
                hr_ratio = (hw <= 1.0 and o.half_rect.normalized ~= false) and hw or (hw / probed_w)
            end
            if hr_ratio > 0.1 and hr_ratio < 1.0 then
                dec_max_w = math.ceil(dec_max_w / hr_ratio)
            end
        end
    end

    local dec_opts = {
        max_w = dec_max_w,
        max_h = dec_max_h,
        want_color = want_color,
        has_bgr = has_bgr,
        is_high_ram = is_high_ram,
        skip_scale = skip_fit,
        region = o.region,
    }

    -- Step 1: Magic-byte routed low-memory decode.
    local bb, dec_meta, dec_err = dispatchDecode(bytes, fmt, dec_opts, o._decoders)
    if not bb then
        return nil, nil, dec_err or "image decode failed"
    end

    local ok_pipe, final_bb, final_meta = pcall(function()
        -- Step 2: Enforce grayscale TYPE_BB8 on mono screens.
        if not want_color then
            bb = UTIL.convertToGrayscale(bb, has_bgr)
        end

        -- Step 3: Record original uncropped aspect ratio before any cropping or rotation.
        local orig_w = (dec_meta and tonumber(dec_meta.orig_w)) or probed_w or bb:getWidth()
        local orig_h = (dec_meta and tonumber(dec_meta.orig_h)) or probed_h or bb:getHeight()
        local orig_aspect = (orig_h > 0) and (orig_w / orig_h) or 0

        -- Step 4: Fused half_rect + crop_rect + auto_crop (STRICTLY BEFORE LUT).
        local cur_w, cur_h = bb:getWidth(), bb:getHeight()
        local work_rect = { x = 0, y = 0, w = cur_w, h = cur_h }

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

        if o.auto_crop == true and not skip_auto_crop then
            work_rect = ImagePipeline.detectAutoCropRect(bb, {
                region = work_rect,
                white_threshold = o.auto_crop_threshold,
                margin_ratio = o.auto_crop_margin_ratio,
                min_area_ratio = o.auto_crop_min_area_ratio,
                has_bgr = has_bgr,
            })
        end

        if work_rect.x ~= 0 or work_rect.y ~= 0 or work_rect.w ~= cur_w or work_rect.h ~= cur_h then
            bb = UTIL.cropBlitbuffer(bb, work_rect)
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
            local fit_max_w = (rotate_deg == 90 or rotate_deg == 270) and raw_fit_h or raw_fit_w
            local fit_max_h = (rotate_deg == 90 or rotate_deg == 270) and raw_fit_w or raw_fit_h
            local cur_bw, cur_bh = bb:getWidth(), bb:getHeight()
            local scale_type = o.scale_type
            local dst_w, dst_h
            if (fit_max_w or fit_max_h) and scale_type ~= "original" then
                dst_w, dst_h = ImagePipeline.computeDisplayTarget(
                    cur_bw, cur_bh, target_bpp, is_high_ram, fit_max_w, fit_max_h, scale_type
                )
            else
                local step_lowmem
                dst_w, dst_h, step_lowmem = ImagePipeline.computeBudgetedTarget(
                    cur_bw, cur_bh, target_bpp, is_high_ram,
                    (scale_type == "original") and nil or fit_max_w,
                    (scale_type == "original") and nil or fit_max_h
                )
                if step_lowmem then
                    used_lowmem = true
                end
            end
            if dst_w > 0 and dst_h > 0 and (dst_w ~= cur_bw or dst_h ~= cur_bh) then
                -- INVARIANT(§1.1): UTIL.scaleBlitbuffer immediately frees superseded bb on replacement.
                bb = UTIL.scaleBlitbuffer(bb, dst_w, dst_h)
                display_scaled = true
            end
        end

        if rotate_deg ~= 0 then
            bb = UTIL.rotateBlitbuffer(bb, rotate_deg)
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
            crop_rect = { x = work_rect.x, y = work_rect.y, w = work_rect.w, h = work_rect.h },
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
        -- INVARIANT(§1.1): Never leak Blitbuffer on transform error paths.
        UTIL.safeFree(bb)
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
        rx = UTIL.clampInt(rx, 0, probed_w - 1)
        ry = UTIL.clampInt(ry, 0, probed_h - 1)
        rw = UTIL.clampInt(rw, 1, probed_w - rx)
        rh = UTIL.clampInt(rh, 1, probed_h - ry)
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
    if not bb then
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
    if not bb then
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
                local ok_scale, scaled = pcall(UTIL.scaleBlitbuffer, bb, tw, th)
                if ok_scale and scaled ~= nil then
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
