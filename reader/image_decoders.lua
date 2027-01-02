-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Four native low-memory FFI decode engines for reader/image_pipeline.lua:
--   1. libturbojpeg (DCT scaling, MCU-aligned region crop, Adobe APP14 YCCK/CMYK)
--   2. SIGABRT-immune PNG structural/CRC-32 validator + safe C fz_try MuPDF wrapper
--   3. Direct libwebp.so.7 decoder (cropping/scaling/YUV full-range/alpha over white)
--      + Android monolibtic ffi/webp fallback
--   4. Isolated temporary 32 MiB MuPDF fz_context fallback
-- All normal and error paths explicitly release native handles, scratch buffers,
-- and Blitbuffers (UD-01, UD-03).
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Low-memory FFI decoding architecture adapted from:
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

local ok_bit, bit_mod = pcall(require, "bit")
if not ok_bit then
    bit_mod = nil
end

local PngBandDecoder = require("reader.png_band_decoder")

local ImageDecoders = {}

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

-- Forward declaration for Engine 2 -> Engine 4 fallback when ffi/mupdf is absent.
local decodeMupdfIsolated

-- ============================================================================
-- Engine 1: libturbojpeg Low-Memory JPEG Decoder (DCT Scaling + Region Crop)
-- ============================================================================

local function ensureTurboJpeg(deps)
    local host = deps.host
    if host.tj_checked then
        return host.tj_lib, host.tj_init_fn
    end
    host.tj_checked = true
    if not ffi then
        return nil, nil
    end

    deps.safeRequire("ffi/turbojpeg_h")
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

    local lib = deps.loadSharedLib(
        { "turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg" },
        { "libturbojpeg.so.0.5.0", "libturbojpeg.so.0.4.0", "libturbojpeg.so.0.3.0", "libturbojpeg.so.0", "libturbojpeg.so" }
    )
    if not lib then
        return nil, nil
    end

    local ok_init = pcall(function() return type(lib.tj3Init) ~= "nil" end)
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
        return type(lib.tj3GetScalingFactors) ~= "nil" and type(lib.tj3SetScalingFactor) ~= "nil"
    end)
    local has_crop = pcall(function()
        return type(lib.tj3SetCroppingRegion) ~= "nil"
    end)

    host.tj_lib = lib
    host.tj_init_fn = init_fn
    host.tj_has_scale = has_scale
    host.tj_has_crop = has_crop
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

local function decodeJpegTurbo(deps, bytes, opts)
    local BB = deps.getBlitbuffer()
    local tj, tj_init = ensureTurboJpeg(deps)
    if not BB or not tj or not tj_init or not ffi then
        return nil, nil, "turbojpeg unavailable", false
    end

    local host = deps.host
    local pipeline = deps.pipeline
    local budget_bytes, work_max_bytes = pipeline.resolveMemoryBudgets(opts)

    -- Fast zero-allocation AT-03 workspace pre-check before touching libturbojpeg:
    -- when no region crop is requested and either scaling is unavailable/disabled OR even
    -- JPEG's theoretical minimum 1/8 DCT scaling still exceeds work_max_bytes, refuse deterministically
    -- with attempted=true so dispatchDecode never falls back to uncapped ffi/jpeg or MuPDF.
    if type(opts.region) ~= "table" then
        local pw = tonumber(opts.probed_w)
        local ph = tonumber(opts.probed_h)
        if (not pw or not ph or pw <= 0 or ph <= 0) and type(pipeline.probeDimensions) == "function" then
            pw, ph = pipeline.probeDimensions(bytes)
        end
        if pw and ph and pw > 0 and ph > 0 then
            if opts.skip_scale or not host.tj_has_scale then
                if (pw * ph * 4) > work_max_bytes then
                    return nil, nil, "image_exceeds_work_memory_cap", true
                end
            else
                local min_sw = math.floor((pw + 7) / 8)
                local min_sh = math.floor((ph + 7) / 8)
                if (min_sw * min_sh * 4) > work_max_bytes then
                    return nil, nil, "image_exceeds_work_memory_cap", true
                end
            end
        end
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
    local ok, res_bb, res_meta, res_err, res_attempted = pcall(function()
        -- Memory & progressive scan bomb protection (<=32 MiB ceiling, 100 scans max).
        tj.tj3Set(handle, TJPARAM_MAXMEMORY, math.min(32, math.max(16, math.floor(work_max_bytes / 1048576))))
        tj.tj3Set(handle, TJPARAM_SCANLIMIT, 100)

        local src_ptr = ffi.cast("const unsigned char *", bytes)
        local src_len = #bytes
        if tj.tj3DecompressHeader(handle, src_ptr, src_len) < 0 then
            return nil, nil, "tj3DecompressHeader failed", true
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

        local dst_w, dst_h, needs_lowmem = pipeline.computeBudgetedTarget(
            orig_w, orig_h, bpp, opts, opts.max_w, opts.max_h
        )

        local sf_num, sf_denom = 1, 1
        local dec_w, dec_h = orig_w, orig_h
        local used_lowmem = false

        -- Select DCT scaling factor unless caller forbids scaling (applied_ops.fitted / dithered)
        -- or host TurboJPEG lacks tj3GetScalingFactors (Android libkoreader-monolibtic.so).
        local region_exceeds_budget = false
        if type(opts.region) == "table" then
            if host.tj_has_crop then
                local rrw = math.max(1, math.floor(tonumber(opts.region.w) or orig_w))
                local rrh = math.max(1, math.floor(tonumber(opts.region.h) or orig_h))
                region_exceeds_budget = (rrw * rrh * bpp > budget_bytes)
                    or (rrw * rrh * 4 > work_max_bytes)
            else
                region_exceeds_budget = (orig_w * orig_h * bpp > budget_bytes)
                    or (orig_w * orig_h * 4 > work_max_bytes)
            end
        end
        if host.tj_has_scale and not opts.skip_scale
            and ((not opts.region and (dst_w < orig_w or dst_h < orig_h or needs_lowmem))
                or region_exceeds_budget) then
            local target_w, target_h = dst_w, dst_h
            if region_exceeds_budget and host.tj_has_crop and type(opts.region) == "table" then
                local rrw = math.max(1, math.floor(tonumber(opts.region.w) or orig_w))
                local rrh = math.max(1, math.floor(tonumber(opts.region.h) or orig_h))
                local rdw, rdh = pipeline.computeBudgetedTarget(
                    rrw, rrh, bpp, opts, opts.max_w, opts.max_h
                )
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
                    if region_exceeds_budget and host.tj_has_crop and type(opts.region) == "table" then
                        local crw = tjScaledDim(math.max(1, math.floor(tonumber(opts.region.w) or orig_w)), n, d)
                        local crh = tjScaledDim(math.max(1, math.floor(tonumber(opts.region.h) or orig_h)), n, d)
                        eff_out = crw * crh * bpp
                        eff_work = crw * crh * 4
                    end
                    if eff_out <= budget_bytes and eff_work <= work_max_bytes then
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
        local applied_region = nil
        local want_w, want_h = dec_w, dec_h

        if type(opts.region) == "table" then
            local raw_rx = deps.clampInt(math.floor(tonumber(opts.region.x) or 0), 0, orig_w - 1)
            local raw_ry = deps.clampInt(math.floor(tonumber(opts.region.y) or 0), 0, orig_h - 1)
            local raw_rw = deps.clampInt(
                math.max(1, math.floor(tonumber(opts.region.w) or (orig_w - raw_rx))), 1, orig_w - raw_rx
            )
            local raw_rh = deps.clampInt(
                math.max(1, math.floor(tonumber(opts.region.h) or (orig_h - raw_ry))), 1, orig_h - raw_ry
            )
            applied_region = { x = raw_rx, y = raw_ry, w = raw_rw, h = raw_rh }
            local rx = deps.clampInt(math.floor(raw_rx * dec_w / orig_w), 0, dec_w - 1)
            local ry = deps.clampInt(math.floor(raw_ry * dec_h / orig_h), 0, dec_h - 1)
            local rw = deps.clampInt(math.max(1, math.floor(raw_rw * dec_w / orig_w + 0.5)), 1, dec_w - rx)
            local rh = deps.clampInt(math.max(1, math.floor(raw_rh * dec_h / orig_h + 0.5)), 1, dec_h - ry)

            if host.tj_has_crop then
                -- TurboJPEG requires croppingRegion.x to be evenly divisible by scaled MCU width.
                local mcu_w = math.max(1, tjScaledDim(tjMcuWidthForSubsamp(subsamp), sf_num, sf_denom))
                local aligned_x = math.floor(rx / mcu_w) * mcu_w
                trim_x = rx - aligned_x
                local aligned_w = math.min(dec_w - aligned_x, rw + trim_x)

                local crop_struct = ffi.new("ma_tjregion", { aligned_x, ry, aligned_w, rh })
                if tj.tj3SetCroppingRegion(handle, crop_struct) < 0 then
                    return nil, nil, "tj3SetCroppingRegion failed", true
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

        -- Hard AT-03 workspace cap: NEVER return attempted=false on overflow (prevents
        -- self-defeating fallback to uncapped ffi/jpeg or full-frame MuPDF!).
        local est_work = dec_w * dec_h * 4
        if dec_w <= 0 or dec_h <= 0 or est_work > work_max_bytes then
            return nil, nil, "image_exceeds_work_memory_cap", true
        end

        -- Only allow CMYK/YCCK fallback to MuPDF when full original image fits AT-03 workspace cap.
        local can_cmyk_fallback = (orig_w * orig_h * 4) <= work_max_bytes

        out_bb = BB.new(dec_w, dec_h, bb_type)
        if is_cmyk_family then
            -- Print-scan Japanese manga frequently uses Adobe APP14 YCCK/CMYK JPEGs: TurboJPEG
            -- cannot directly convert YCCK/CMYK->RGB/GRAY, so decode TJPF_CMYK (4 Bpp) into an
            -- explicit C-heap scratch buffer and convert directly into RGB/BGR/GRAY.
            -- Adobe APP14 stores inverted channels (C_inv=255-C_ink, ..., K_inv=255-K_ink), so
            -- RGB = (c*k/255, m*k/255, y*k/255); non-Adobe CMYK uses ((255-c)*(255-k)/255).
            -- Allocate C-heap scratch buffer via malloc and explicitly free in all
            -- branches rather than pinning multi-MiB arrays in LuaJIT's 32-bit GC arena.
            local cmyk_stride = dec_w * 4
            local cmyk_bytes = cmyk_stride * dec_h
            pcall(ffi.cdef, "void *malloc(size_t size); void free(void *ptr);")
            cmyk_ptr = ffi.C.malloc(cmyk_bytes)
            if cmyk_ptr == nil then
                deps.safeFree(out_bb)
                out_bb = nil
                if can_cmyk_fallback then
                    return nil, nil, "ycck scratch malloc failed", false
                end
                return nil, nil, "image_exceeds_work_memory_cap", true
            end
            local cmyk_buf = ffi.cast("uint8_t *", cmyk_ptr)
            if tj.tj3Decompress8(handle, src_ptr, src_len, cmyk_buf, cmyk_stride, TJPF_CMYK) < 0 then
                ffi.C.free(cmyk_ptr)
                cmyk_ptr = nil
                deps.safeFree(out_bb)
                out_bb = nil
                if can_cmyk_fallback then
                    return nil, nil, "tj3Decompress8 (YCCK) failed", false
                end
                return nil, nil, "image_exceeds_work_memory_cap", true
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
        elseif tj.tj3Decompress8(
            handle, src_ptr, src_len, ffi.cast("unsigned char *", out_bb.data), out_bb.stride, pixel_fmt
        ) < 0 then
            deps.safeFree(out_bb)
            out_bb = nil
            return nil, nil, "tj3Decompress8 failed", true
        end

        if post_crop_rect ~= nil then
            local cropped_bb = deps.cropBlitbuffer(out_bb, post_crop_rect)
            out_bb = cropped_bb
        elseif trim_x > 0 or dec_w ~= want_w then
            local cropped_bb = deps.cropBlitbuffer(out_bb, { x = trim_x, y = 0, w = want_w, h = want_h })
            out_bb = cropped_bb
        end

        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = orig_w,
            orig_h = orig_h,
            used_lowmem = used_lowmem,
            decoder = "libturbojpeg",
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }, nil, true
    end)

    -- Always destroy TurboJPEG handle, C scratch buffer, and any uncommitted Blitbuffer.
    if cmyk_ptr ~= nil then
        ffi.C.free(cmyk_ptr)
        cmyk_ptr = nil
    end
    tj.tj3Destroy(handle)
    if type(out_bb) ~= "nil" then
        deps.safeFree(out_bb)
        out_bb = nil
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    local attempted = (res_attempted ~= nil) and (res_attempted == true) or (res_meta ~= nil)
    return res_bb, res_meta, res_err, attempted
end

local function decodeJpegKoFallback(deps, bytes, opts)
    local cap_ok, cap_err = deps.checkWorkMemoryCap(bytes, opts)
    if not cap_ok then
        return nil, nil, cap_err, true
    end
    local host = deps.host
    if not host.ffi_jpeg_checked then
        host.ffi_jpeg_checked = true
        host.ffi_jpeg_mod = deps.safeRequire("ffi/jpeg")
    end
    local ko_jpeg = host.ffi_jpeg_mod
    if type(ko_jpeg) ~= "table" or type(ko_jpeg.openDocumentFromMem) ~= "function" then
        return nil, nil, "ffi/jpeg unavailable", false
    end
    local ok, bb, orig_w, orig_h = pcall(ko_jpeg.openDocumentFromMem, bytes, opts.want_color == true, #bytes)
    if not ok or type(bb) == "nil" then
        return nil, nil, tostring(bb), false
    end
    local ok_post, final_bb, final_meta = pcall(function()
        local ow = orig_w or bb:getWidth()
        local oh = orig_h or bb:getHeight()
        local applied_region = nil
        if type(opts.region) == "table" then
            local bw = bb:getWidth()
            local bh = bb:getHeight()
            local rx = deps.clampInt(opts.region.x or 0, 0, math.max(0, bw - 1))
            local ry = deps.clampInt(opts.region.y or 0, 0, math.max(0, bh - 1))
            local rw = deps.clampInt(opts.region.w or (bw - rx), 1, math.max(1, bw - rx))
            local rh = deps.clampInt(opts.region.h or (bh - ry), 1, math.max(1, bh - ry))
            applied_region = { x = rx, y = ry, w = rw, h = rh }
            bb = deps.cropBlitbuffer(bb, applied_region)
        end
        return bb, {
            orig_w = ow,
            orig_h = oh,
            used_lowmem = (applied_region ~= nil),
            decoder = "ffi/jpeg",
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }
    end)
    if not ok_post then
        deps.safeFree(bb)
        return nil, nil, tostring(final_bb), true
    end
    return final_bb, final_meta, nil, true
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
    -- PNG spec reserved bit (byte 3) MUST be uppercase A..Z.
    return isAlpha(c1) and isAlpha(c2) and (c3 >= 65 and c3 <= 90) and isAlpha(c4)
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

-- Shared direct sample extractor + premultiplied-alpha-over-white compositor + box downscaler.
-- Eliminates any need for unprotected raw fz_scale_pixmap calls or intermediate Blitbuffers.
local function copySamplesToBlitbuffer(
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

local function ensureKoMupdf(deps)
    local host = deps.host
    if host.ko_mupdf_checked then
        return host.ko_mupdf_mod
    end
    host.ko_mupdf_checked = true
    local mod = deps.safeRequire("ffi/mupdf")
    if type(mod) == "table" and type(mod.renderImage) == "function" then
        host.ko_mupdf_mod = mod
    end
    return host.ko_mupdf_mod
end

--- Safe MuPDF decode via KOReader's built-in ffi/mupdf.renderImage (C fz_try/fz_catch wrapped).
--- Invokes renderImage with 2 args ONLY (no width/height) so unprotected fz_scale_pixmap is NEVER called,
--- then composites alpha over white, crops/scales into AT-03 byte budget, and explicitly frees raw_bb (§1.1).
local function decodeViaKoMupdf(deps, bytes, opts)
    local cap_ok, cap_err = deps.checkWorkMemoryCap(bytes, opts)
    if not cap_ok then
        return nil, nil, cap_err, true
    end
    local BB = deps.getBlitbuffer()
    local ko_mupdf = ensureKoMupdf(deps)
    if not BB or not ko_mupdf or not ffi then
        return nil, nil, "ffi/mupdf unavailable", false
    end

    local ok_ren, raw_bb = pcall(ko_mupdf.renderImage, bytes, #bytes)
    if not ok_ren or type(raw_bb) == "nil" then
        return nil, nil, "mupdf.renderImage failed: " .. tostring(raw_bb), true
    end

    local pipeline = deps.pipeline
    local out_bb = nil
    local ok, res_bb, res_meta, res_err = pcall(function()
        local info = deps.inspectBlitbuffer(raw_bb)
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
            slice_x = deps.clampInt(opts.region.x or 0, 0, pw - 1)
            slice_y = deps.clampInt(opts.region.y or 0, 0, ph - 1)
            slice_w = deps.clampInt(opts.region.w or (pw - slice_x), 1, pw - slice_x)
            slice_h = deps.clampInt(opts.region.h or (ph - slice_y), 1, ph - slice_y)
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local src_is_bgr = (ko_mupdf.bgr == true)
        local bpp = want_color and 3 or 1
        local dst_w, dst_h, needs_lowmem = pipeline.computeBudgetedTarget(
            slice_w, slice_h, bpp, opts, opts.max_w, opts.max_h
        )
        if opts.skip_scale then
            dst_w, dst_h = slice_w, slice_h
        end
        local used_lowmem = (type(opts.region) == "table") or needs_lowmem or (dst_w < slice_w) or (dst_h < slice_h)

        local applied_region = (type(opts.region) == "table")
            and { x = slice_x, y = slice_y, w = slice_w, h = slice_h } or nil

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
                region_applied = (applied_region ~= nil),
                applied_region = applied_region,
            }, nil
        end

        local samples = ffi.cast("const uint8_t *", raw_bb.data)
        out_bb = copySamplesToBlitbuffer(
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
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }, nil
    end)

    -- Explicitly release intermediate raw_bb and any uncommitted out_bb on all paths.
    if type(raw_bb) ~= "nil" then
        deps.safeFree(raw_bb)
    end
    if type(out_bb) ~= "nil" then
        deps.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

local function decodePngSafe(deps, bytes, opts)
    local cap_ok, cap_err = deps.checkWorkMemoryCap(bytes, opts)
    local valid, verr = validatePngIntegrity(bytes)
    if not valid then
        if not cap_ok then
            return nil, nil, cap_err or "image_exceeds_work_memory_cap"
        end
        return nil, nil, verr or "invalid PNG"
    end

    if not cap_ok then
        if opts.want_color ~= true then
            local sbb, smeta, serr, sattempted = PngBandDecoder.decode(deps, bytes, opts)
            if type(sbb) ~= "nil" then
                return sbb, smeta, nil
            end
            if sattempted then
                return nil, nil, serr or "PNG band decode failed"
            end
        end
        return nil, nil, cap_err or "image_exceeds_work_memory_cap"
    end

    local bb, meta, err, attempted = decodeViaKoMupdf(deps, bytes, opts)
    if type(bb) ~= "nil" then
        return bb, meta, nil
    end
    if attempted then
        return nil, nil, err or "PNG decode failed"
    end
    return decodeMupdfIsolated(deps, bytes, opts)
end

-- ============================================================================
-- Engine 3: Direct libwebp.so.7 Decoder (FORBIDS KOReader ffi/webp WebPAnimDecoder)
-- ============================================================================

local function ensureLibWebp(deps)
    local host = deps.host
    if host.webp_checked then
        return host.webp_lib
    end
    host.webp_checked = true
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

    local lib = deps.loadSharedLib(
        { "webp", "7", "webp" },
        { "libwebp.so.7", "libwebp.so" }
    )
    -- Android's libkoreader-monolibtic.so only exports WebPAnimDecoder* (ffi/webp.lua),
    -- omitting WebPGetFeaturesInternal / WebPDecode. Verify required direct symbols exist.
    if type(lib) ~= "nil" then
        local has_direct = pcall(function()
            return type(lib.WebPInitDecoderConfigInternal) ~= "nil"
                and type(lib.WebPGetFeaturesInternal) ~= "nil"
                and type(lib.WebPDecode) ~= "nil"
                and type(lib.WebPFreeDecBuffer) ~= "nil"
        end)
        if not has_direct then
            lib = nil
        end
    end
    host.webp_lib = lib
    return lib
end

local function ensureKoWebp(deps)
    local host = deps.host
    if host.ko_webp_checked then
        return host.ko_webp_mod
    end
    host.ko_webp_checked = true
    local mod = deps.safeRequire("ffi/webp")
    if type(mod) == "table" and type(mod.fromData) == "function" then
        host.ko_webp_mod = mod
    end
    return host.ko_webp_mod
end

--- Safe WebP fallback via KOReader's built-in ffi/webp (WebPAnimDecoder*, available in Android
--- libkoreader-monolibtic.so). Explicitly calls webp:close() on all normal & error paths (§1.1).
local function decodeWebpKoDemux(deps, bytes, opts)
    local cap_ok, cap_err = deps.checkWorkMemoryCap(bytes, opts)
    if not cap_ok then
        return nil, nil, cap_err, true
    end
    local BB = deps.getBlitbuffer()
    local ko_webp = ensureKoWebp(deps)
    if not BB or not ko_webp or not ffi then
        return nil, nil, "ffi/webp unavailable", false
    end

    local ok_open, wdoc = pcall(ko_webp.fromData, bytes, #bytes)
    if not ok_open or type(wdoc) == "nil" then
        return nil, nil, "ffi/webp.fromData failed: " .. tostring(wdoc), true
    end

    local pipeline = deps.pipeline
    local out_bb = nil
    local ok, res_bb, res_meta, res_err = pcall(function()
        local frame_bb = wdoc:getFrameImage(1, true)
        local info = deps.inspectBlitbuffer(frame_bb)
        if not info or info.w <= 0 or info.h <= 0 then
            return nil, nil, "empty ffi/webp frame"
        end
        local pw, ph = info.w, info.h
        local slice_x, slice_y, slice_w, slice_h = 0, 0, pw, ph
        if type(opts.region) == "table" then
            slice_x = deps.clampInt(opts.region.x or 0, 0, pw - 1)
            slice_y = deps.clampInt(opts.region.y or 0, 0, ph - 1)
            slice_w = deps.clampInt(opts.region.w or (pw - slice_x), 1, pw - slice_x)
            slice_h = deps.clampInt(opts.region.h or (ph - slice_y), 1, ph - slice_y)
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local bpp = want_color and 3 or 1
        local dst_w, dst_h, needs_lowmem = pipeline.computeBudgetedTarget(
            slice_w, slice_h, bpp, opts, opts.max_w, opts.max_h
        )
        if opts.skip_scale then
            dst_w, dst_h = slice_w, slice_h
        end
        local used_lowmem = (type(opts.region) == "table") or needs_lowmem or (dst_w < slice_w) or (dst_h < slice_h)

        local samples = ffi.cast("const uint8_t *", frame_bb.data)
        out_bb = copySamplesToBlitbuffer(
            samples, info.stride, info.bpp, false,
            slice_x, slice_y, slice_w, slice_h,
            dst_w, dst_h, want_color, has_bgr, BB
        )
        local applied_region = (type(opts.region) == "table")
            and { x = slice_x, y = slice_y, w = slice_w, h = slice_h } or nil
        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = pw,
            orig_h = ph,
            used_lowmem = used_lowmem,
            decoder = "ffi/webp",
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }, nil
    end)

    -- Always close WebPAnimDecoder and free any uncommitted Blitbuffer.
    pcall(wdoc.close, wdoc)
    if type(out_bb) ~= "nil" then
        deps.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

local function decodeWebpDirect(deps, bytes, opts)
    local BB = deps.getBlitbuffer()
    local webp = ensureLibWebp(deps)
    if not BB or not webp or not ffi then
        return nil, nil, "libwebp.so.7 unavailable", false
    end

    -- When scaling is disabled and no hardware crop region is provided, enforce AT-03 64 MiB
    -- workspace cap upfront so oversized WebP frames never fall back to ffi/webp WebPAnimDecoder.
    if opts.skip_scale and type(opts.region) ~= "table" then
        local cap_ok, cap_err = deps.checkWorkMemoryCap(bytes, opts)
        if not cap_ok then
            return nil, nil, cap_err, true
        end
    end

    local pipeline = deps.pipeline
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
        local applied_region = nil
        if type(opts.region) == "table" then
            local rx = deps.clampInt(opts.region.x or 0, 0, orig_w - 1)
            local ry = deps.clampInt(opts.region.y or 0, 0, orig_h - 1)
            local rw = deps.clampInt(opts.region.w or (orig_w - rx), 1, orig_w - rx)
            local rh = deps.clampInt(opts.region.h or (orig_h - ry), 1, orig_h - ry)
            cfg[0].options.use_cropping = 1
            cfg[0].options.crop_left = rx
            cfg[0].options.crop_top = ry
            cfg[0].options.crop_width = rw
            cfg[0].options.crop_height = rh
            eff_w, eff_h = rw, rh
            applied_region = { x = rx, y = ry, w = rw, h = rh }
            used_lowmem = true
        end

        local work_max_bytes = select(2, pipeline.resolveMemoryBudgets(opts))
        local dst_w, dst_h, needs_lowmem = pipeline.computeBudgetedTarget(
            eff_w, eff_h, bpp, opts, opts.max_w, opts.max_h
        )
        if not opts.skip_scale and (dst_w < eff_w or dst_h < eff_h) then
            cfg[0].options.use_scaling = 1
            cfg[0].options.scaled_width = dst_w
            cfg[0].options.scaled_height = dst_h
            used_lowmem = true
        elseif needs_lowmem then
            used_lowmem = true
        end

        local final_dec_w = (cfg[0].options.use_scaling == 1) and dst_w or eff_w
        local final_dec_h = (cfg[0].options.use_scaling == 1) and dst_h or eff_h
        if final_dec_w <= 0 or final_dec_h <= 0
            or (final_dec_w * final_dec_h * 4) > work_max_bytes then
            return nil, nil, "image_exceeds_work_memory_cap"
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
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }, nil
    end)

    -- Always call WebPFreeDecBuffer and release partial Blitbuffer on all paths.
    if dec_allocated then
        webp.WebPFreeDecBuffer(cfg[0].output)
    end
    if type(out_bb) ~= "nil" then
        deps.safeFree(out_bb)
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

local function ensureIsolatedMupdf(deps)
    local host = deps.host
    if host.mupdf_checked then
        return host.mupdf_lib, host.mupdf_ver
    end
    host.mupdf_checked = true
    if not ffi then
        return nil, nil
    end

    -- Mandatory pre-load of KOReader ffi/mupdf_h before loading libwrap-mupdf.so.
    local ok_hdr = pcall(require, "ffi/mupdf_h")
    if not ok_hdr then
        return nil, nil
    end

    local lib = deps.loadSharedLib(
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
            host.mupdf_lib = lib
            host.mupdf_ver = detected
            return lib, detected
        end
    end

    for idx = 1, #MUPDF_CANDIDATE_VERSIONS do
        local ver = MUPDF_CANDIDATE_VERSIONS[idx]
        local test_ctx = lib.fz_new_context_imp(nil, nil, store_bytes, ver)
        if test_ctx ~= nil then
            lib.fz_drop_context(test_ctx)
            host.mupdf_lib = lib
            host.mupdf_ver = ver
            return lib, ver
        end
    end

    return nil, nil
end

decodeMupdfIsolated = function(deps, bytes, opts)
    local cap_ok, cap_err = deps.checkWorkMemoryCap(bytes, opts)
    if not cap_ok then
        return nil, nil, cap_err
    end
    local BB = deps.getBlitbuffer()
    local M, ver = ensureIsolatedMupdf(deps)
    if not BB or not M or not ver or not ffi then
        local fb_bb, fb_meta, fb_err = decodeViaKoMupdf(deps, bytes, opts)
        if type(fb_bb) ~= "nil" then
            return fb_bb, fb_meta, nil
        end
        return nil, nil, fb_err or "isolated MuPDF unavailable"
    end

    local pipeline = deps.pipeline
    local work_max_bytes = select(2, pipeline.resolveMemoryBudgets(opts))
    local MUPDF_CTX_STORE_BYTES = math.min(32 * 1024 * 1024, work_max_bytes)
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
                slice_x = deps.clampInt(opts.region.x or 0, 0, pw - 1)
                slice_y = deps.clampInt(opts.region.y or 0, 0, ph - 1)
                slice_w = deps.clampInt(req_w, 1, pw - slice_x)
                slice_h = deps.clampInt(req_h, 1, ph - slice_y)
            end
        end

        local want_color = (opts.want_color == true)
        local has_bgr = (opts.has_bgr == true)
        local bpp = want_color and 3 or 1
        local dst_w, dst_h, needs_lowmem = pipeline.computeBudgetedTarget(
            slice_w, slice_h, bpp, opts, opts.max_w, opts.max_h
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
        out_bb = copySamplesToBlitbuffer(
            samples, pw * ncomp, ncomp, false,
            slice_x, slice_y, slice_w, slice_h,
            dst_w, dst_h, want_color, has_bgr, BB
        )

        local applied_region = nil
        if type(opts.region) == "table" then
            local ax = deps.clampInt(opts.region.x or 0, 0, math.max(0, orig_w - 1))
            local ay = deps.clampInt(opts.region.y or 0, 0, math.max(0, orig_h - 1))
            local aw = deps.clampInt(opts.region.w or (orig_w - ax), 1, math.max(1, orig_w - ax))
            local ah = deps.clampInt(opts.region.h or (orig_h - ay), 1, math.max(1, orig_h - ay))
            applied_region = { x = ax, y = ay, w = aw, h = ah }
        end

        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = orig_w,
            orig_h = orig_h,
            used_lowmem = used_lowmem,
            decoder = "mupdf-32m-isolated",
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }, nil
    end)

    -- Drop pixmap, image, buffer & isolated 32 MiB fz_context unconditionally.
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
    if type(out_bb) ~= "nil" then
        deps.safeFree(out_bb)
    end

    if not ok then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

-- ============================================================================
-- Public Exports & Context-Bound Factory
-- ============================================================================

ImageDecoders.validatePngIntegrity = validatePngIntegrity

function ImageDecoders.create(deps)
    return {
        validatePngIntegrity = validatePngIntegrity,
        decodeJpegTurbo = function(bytes, opts)
            return decodeJpegTurbo(deps, bytes, opts)
        end,
        decodeJpegKoFallback = function(bytes, opts)
            return decodeJpegKoFallback(deps, bytes, opts)
        end,
        decodeViaKoMupdf = function(bytes, opts)
            return decodeViaKoMupdf(deps, bytes, opts)
        end,
        decodePngSafe = function(bytes, opts)
            return decodePngSafe(deps, bytes, opts)
        end,
        decodeWebpKoDemux = function(bytes, opts)
            return decodeWebpKoDemux(deps, bytes, opts)
        end,
        decodeWebpDirect = function(bytes, opts)
            return decodeWebpDirect(deps, bytes, opts)
        end,
        decodeMupdfIsolated = function(bytes, opts)
            return decodeMupdfIsolated(deps, bytes, opts)
        end,
    }
end

return ImageDecoders
