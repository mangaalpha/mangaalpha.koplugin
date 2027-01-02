-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- 4 MiB horizontal band streaming decoder for oversized un-offloaded PNGs
-- exceeding AT-03 full-frame workspace budgets (no fork(), no /tmp swap files):
--   1. Strict pure-Lua PNG header, chunk-order, critical-chunk, PLTE/tRNS, and
--      IEEE CRC-32 validation + fixed 32 KiB streaming libz IDAT inflate
--      pre-check (exact decompressed byte count, filter byte 0..4, palette index
--      bounds) BEFORE touching libpng16 (zero longjmp/SIGABRT crash surface!)
--   2. Safe Android/Linux symbol probing for libpng16 + fmemopen (missing symbols
--      or missing libz gracefully return attempted=false)
--   3. <= 4 MiB horizontal band decoding via png_read_row directly into
--      FastGrayScaler.downscaleGrayBufferInto -> target TYPE_BB8 BlitBuffer with
--      white-background alpha compositing, /raw region slicing, and unconditional
--      explicit release of band_ptr, png_struct, FILE*, and BlitBuffer (UD-01, UD-03)
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Horizontal band PNG streaming architecture adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, AGPL-3.0)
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

local ok_bit, bit = pcall(require, "bit")
if not ok_bit then
    bit = nil
end

local FastGrayScaler = require("reader.fast_gray_scaler")

local PngBandDecoder = {}

-- Locked by AT-18: 4 MiB horizontal band ceiling & 512 Mpx / 65536 dimension guard.
PngBandDecoder.STREAM_PNG_BAND_BYTES = 4194304
PngBandDecoder.STREAM_PNG_MAX_PIXELS = 536870912
PngBandDecoder.STREAM_PNG_MAX_DIM = 65536

local INFLATE_CHUNK_BYTES = 32768
local Z_OK = 0
local Z_STREAM_END = 1
local Z_BUF_ERROR = -5

-- Ancillary chunks skipped via png_set_keep_unknown_chunks(PNG_HANDLE_CHUNK_NEVER)
-- so malformed metadata chunks never trigger libpng chunk errors.
local IGNORED_ANCILLARY_CHUNKS =
    "bKGD\0cHRM\0cICP\0cLLI\0cLLi\0eXIf\0gAMA\0hIST\0iCCP\0iTXt\0" ..
    "mDCV\0mDCv\0oFFs\0pCAL\0pHYs\0sBIT\0sCAL\0sPLT\0sRGB\0tEXt\0tIME\0zTXt\0"
local IGNORED_ANCILLARY_COUNT = 22

local LOCAL_HOST = {
    zlib_checked = false,
    zlib_lib = nil,
    png_checked = false,
    png_info = nil,
}

local band = bit and bit.band or nil
local bxor = bit and bit.bxor or nil
local rshift = bit and bit.rshift or nil

local function readU32BE(bytes, pos)
    local b1, b2, b3, b4 = bytes:byte(pos, pos + 3)
    if not b1 or not b4 then
        return nil
    end
    return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

local function xor32Pure(a, b)
    local res = 0
    local bit_val = 1
    while a > 0 or b > 0 do
        if (a % 2) ~= (b % 2) then
            res = res + bit_val
        end
        a = math.floor(a / 2)
        b = math.floor(b / 2)
        bit_val = bit_val * 2
    end
    return res
end

local CRC32_TABLE = {}
for idx = 0, 255 do
    local c = idx
    for _b = 1, 8 do
        if (c % 2) == 1 then
            if bit then
                c = bxor(rshift(c, 1), 0xEDB88320)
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
    CRC32_TABLE[idx] = c
end

local function computeCrc32(bytes, start_pos, end_pos)
    if bit then
        local crc = 0xFFFFFFFF
        for i = start_pos, end_pos do
            local b = bytes:byte(i)
            crc = bxor(rshift(crc, 8), CRC32_TABLE[band(bxor(crc, b), 0xFF)])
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
        crc = xor32Pure(math.floor(crc / 256), CRC32_TABLE[t_idx])
    end
    return xor32Pure(crc, 4294967295)
end

local function isValidChunkType(bytes, pos)
    local c1, c2, c3, c4 = bytes:byte(pos, pos + 3)
    if not c4 then
        return false
    end
    local function isAlpha(b)
        return (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
    end
    -- PNG spec reserved bit (byte 3) MUST be uppercase A..Z; lowercase causes libpng png_error/SIGABRT.
    return isAlpha(c1) and isAlpha(c2) and (c3 >= 65 and c3 <= 90) and isAlpha(c4)
end

local function pixelBitsForIhdr(color_type, bit_depth)
    if color_type == 0 then
        if bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16 then
            return bit_depth
        end
    elseif color_type == 2 then
        if bit_depth == 8 or bit_depth == 16 then
            return bit_depth * 3
        end
    elseif color_type == 3 then
        if bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 then
            return bit_depth
        end
    elseif color_type == 4 then
        if bit_depth == 8 or bit_depth == 16 then
            return bit_depth * 2
        end
    elseif color_type == 6 then
        if bit_depth == 8 or bit_depth == 16 then
            return bit_depth * 4
        end
    end
    return nil
end

local function defaultLoadSharedLib(ko_args, fallback_names)
    if not ffi then
        return nil
    end
    if type(ffi.loadlib) == "function" and type(ko_args) == "table" and #ko_args > 0 then
        local ok_ko, lib_ko = pcall(ffi.loadlib, unpack(ko_args))
        if ok_ko and type(lib_ko) ~= "nil" then
            return lib_ko
        end
    end
    local ko_root = os.getenv("KOREADER_ROOT")
    if type(fallback_names) == "table" then
        for i = 1, #fallback_names do
            local name = fallback_names[i]
            if ko_root and ko_root ~= "" and not name:find("/", 1, true) then
                local ok_p, lib_p = pcall(ffi.load, ko_root .. "/libs/" .. name)
                if ok_p and type(lib_p) ~= "nil" then
                    return lib_p
                end
            end
            local ok_s, lib_s = pcall(ffi.load, name)
            if ok_s and type(lib_s) ~= "nil" then
                return lib_s
            end
        end
    end
    return nil
end

local function getHostCache(deps)
    if type(deps) == "table" and type(deps.host) == "table" then
        return deps.host
    end
    return LOCAL_HOST
end

local function getLibLoader(deps)
    if type(deps) == "table" and type(deps.loadSharedLib) == "function" then
        return deps.loadSharedLib
    end
    return defaultLoadSharedLib
end

local function hasSymbol(lib, sym_name)
    if type(lib) == "nil" then
        return false
    end
    local ok, exists = pcall(function()
        return type(lib[sym_name]) ~= "nil"
    end)
    return ok and (exists == true)
end

local function hasAllSymbols(lib, names)
    for i = 1, #names do
        if not hasSymbol(lib, names[i]) then
            return false
        end
    end
    return true
end

local ZLIB_REQUIRED_SYMS = { "zlibVersion", "inflateInit_", "inflate", "inflateEnd" }
local LIBC_REQUIRED_SYMS = { "fmemopen", "fclose", "malloc", "free" }
local PNG_CORE_SYMS = {
    "png_get_libpng_ver", "png_create_read_struct", "png_create_info_struct",
    "png_destroy_read_struct", "png_init_io", "png_set_benign_errors",
    "png_set_keep_unknown_chunks", "png_read_info",
    "png_get_image_width", "png_get_image_height", "png_set_strip_16",
    "png_set_palette_to_rgb", "png_set_expand_gray_1_2_4_to_8",
    "png_set_tRNS_to_alpha", "png_read_update_info", "png_get_rowbytes",
    "png_read_row",
}

local function ensureLibZ(deps)
    local host = getHostCache(deps)
    if host.zlib_checked then
        return host.zlib_lib
    end
    host.zlib_checked = true
    if not ffi then
        return nil
    end

    pcall(ffi.cdef, [[
        typedef struct ma_z_stream_s {
            const unsigned char *next_in;
            unsigned int avail_in;
            unsigned long total_in;
            unsigned char *next_out;
            unsigned int avail_out;
            unsigned long total_out;
            const char *msg;
            void *state;
            void *zalloc;
            void *zfree;
            void *opaque;
            int data_type;
            unsigned long adler;
            unsigned long reserved;
        } ma_z_stream;

        const char *zlibVersion(void);
        int inflateInit_(ma_z_stream *strm, const char *version, int stream_size);
        int inflate(ma_z_stream *strm, int flush);
        int inflateEnd(ma_z_stream *strm);
    ]])

    local loader = getLibLoader(deps)
    local lib = loader({ "z", "1", "z" }, { "libz.so.1", "libz.so", "z" })
    if not hasAllSymbols(lib, ZLIB_REQUIRED_SYMS) then
        lib = nil
    end
    host.zlib_lib = lib
    return lib
end

local function ensureLibPng(deps)
    local host = getHostCache(deps)
    if host.png_checked then
        return host.png_info
    end
    host.png_checked = true
    if not ffi then
        return nil
    end

    pcall(ffi.cdef, [[
        typedef struct ma_png_color_16_s {
            uint8_t index;
            uint16_t red;
            uint16_t green;
            uint16_t blue;
            uint16_t gray;
        } ma_png_color_16;

        void *fmemopen(void *buf, size_t size, const char *mode);
        int fclose(void *fp);
        void *malloc(size_t size);
        void free(void *ptr);

        const char *png_get_libpng_ver(void *png_ptr);
        void *png_create_read_struct(const char *user_png_ver, void *error_ptr, void *error_fn, void *warn_fn);
        void *png_create_info_struct(void *png_ptr);
        void png_destroy_read_struct(void **png_ptr_ptr, void **info_ptr_ptr, void **end_info_ptr_ptr);
        void png_init_io(void *png_ptr, void *fp);
        void png_set_benign_errors(void *png_ptr, int allowed);
        void png_set_keep_unknown_chunks(void *png_ptr, int keep, const uint8_t *chunk_list, int num_chunks);
        void png_read_info(void *png_ptr, void *info_ptr);
        uint32_t png_get_image_width(void *png_ptr, void *info_ptr);
        uint32_t png_get_image_height(void *png_ptr, void *info_ptr);
        void png_set_strip_16(void *png_ptr);
        void png_set_palette_to_rgb(void *png_ptr);
        void png_set_expand_gray_1_2_4_to_8(void *png_ptr);
        void png_set_tRNS_to_alpha(void *png_ptr);
        void png_set_background_fixed(
            void *png_ptr, const ma_png_color_16 *bg, int bg_gamma_code, int need_expand, int32_t bg_gamma
        );
        void png_set_background(
            void *png_ptr, const ma_png_color_16 *bg, int bg_gamma_code, int need_expand, double bg_gamma
        );
        void png_set_rgb_to_gray_fixed(void *png_ptr, int error_action, int32_t red, int32_t green);
        void png_set_rgb_to_gray(void *png_ptr, int error_action, double red, double green);
        void png_read_update_info(void *png_ptr, void *info_ptr);
        size_t png_get_rowbytes(void *png_ptr, void *info_ptr);
        void png_read_row(void *png_ptr, uint8_t *row, uint8_t *display_row);
    ]])

    if not hasAllSymbols(ffi.C, LIBC_REQUIRED_SYMS) then
        return nil
    end

    local loader = getLibLoader(deps)
    local lib = loader({ "png16", "16", "png" }, { "libpng16.so.16", "libpng16.so", "libpng.so" })
    if not hasAllSymbols(lib, PNG_CORE_SYMS) then
        return nil
    end

    local has_bg_fixed = hasSymbol(lib, "png_set_background_fixed")
    local has_bg_float = hasSymbol(lib, "png_set_background")
    local has_gray_fixed = hasSymbol(lib, "png_set_rgb_to_gray_fixed")
    local has_gray_float = hasSymbol(lib, "png_set_rgb_to_gray")
    if (not has_bg_fixed and not has_bg_float) or (not has_gray_fixed and not has_gray_float) then
        return nil
    end

    local info = {
        lib = lib,
        has_bg_fixed = has_bg_fixed,
        has_gray_fixed = has_gray_fixed,
    }
    host.png_info = info
    return info
end

-- ============================================================================
-- Pure-Lua Horizontal Band Partition Planner (`planBands`)
-- ============================================================================

--- Partition a `w x h -> tw x th` decode into contiguous sequential horizontal bands
--- whose source row footprint stays within `band_bytes` (default 4 MiB).
function PngBandDecoder.planBands(w, h, tw, th, band_bytes)
    w = math.floor(tonumber(w) or 0)
    h = math.floor(tonumber(h) or 0)
    tw = math.floor(tonumber(tw) or 0)
    th = math.floor(tonumber(th) or 0)
    if w <= 0 or h <= 0 or tw <= 0 or th <= 0 then
        return {}
    end

    local limit = math.floor(tonumber(band_bytes) or PngBandDecoder.STREAM_PNG_BAND_BYTES)
    if limit < w then
        limit = w
    end
    local max_src_rows = math.max(1, math.floor(limit / w))

    local bands = {}
    local dy0 = 0
    local sy0 = 0
    while dy0 < th do
        local target_sy1 = math.min(h, sy0 + max_src_rows)
        local dy1
        if target_sy1 >= h then
            dy1 = th
        else
            dy1 = math.floor(target_sy1 * th / h)
            if dy1 <= dy0 then
                dy1 = dy0 + 1
            elseif dy1 > th then
                dy1 = th
            end
            while dy1 > dy0 + 1 and math.floor(dy1 * h / th) > target_sy1 do
                dy1 = dy1 - 1
            end
        end

        local sy1 = (dy1 >= th) and h or math.floor(dy1 * h / th)
        if sy1 <= sy0 then
            sy1 = math.min(h, sy0 + 1)
        end
        if dy1 >= th then
            sy1 = h
        end

        bands[#bands + 1] = {
            dy0 = dy0,
            dy1 = dy1,
            sy0 = sy0,
            sy1 = sy1,
        }
        dy0 = dy1
        sy0 = sy1

        if sy0 >= h and dy0 < th then
            bands[#bands].dy1 = th
            break
        end
    end

    return bands
end

-- ============================================================================
-- Pre-Decode Structural + Streaming libz IDAT Pre-Verification Shield
-- ============================================================================

local function paethPredictor(a, b, c)
    local p = a + b - c
    local pa = math.abs(p - a)
    local pb = math.abs(p - b)
    local pc = math.abs(p - c)
    if pa <= pb and pa <= pc then
        return a
    elseif pb <= pc then
        return b
    end
    return c
end

local function unfilterAndVerifyPaletteRow(cur_row, prev_row, filter_type, row_bytes, w, bit_depth, plte_entries)
    if filter_type == 1 then
        for i = 1, row_bytes - 1 do
            cur_row[i] = (cur_row[i] + cur_row[i - 1]) % 256
        end
    elseif filter_type == 2 then
        for i = 0, row_bytes - 1 do
            cur_row[i] = (cur_row[i] + prev_row[i]) % 256
        end
    elseif filter_type == 3 then
        cur_row[0] = (cur_row[0] + math.floor(prev_row[0] / 2)) % 256
        for i = 1, row_bytes - 1 do
            cur_row[i] = (cur_row[i] + math.floor((cur_row[i - 1] + prev_row[i]) / 2)) % 256
        end
    elseif filter_type == 4 then
        cur_row[0] = (cur_row[0] + paethPredictor(0, prev_row[0], 0)) % 256
        for i = 1, row_bytes - 1 do
            cur_row[i] = (cur_row[i] + paethPredictor(cur_row[i - 1], prev_row[i], prev_row[i - 1])) % 256
        end
    end

    if bit_depth == 8 then
        for x = 0, w - 1 do
            if cur_row[x] >= plte_entries then
                return false
            end
        end
    elseif bit_depth == 4 then
        for x = 0, w - 1 do
            local b = cur_row[math.floor(x / 2)]
            local idx = ((x % 2) == 0) and math.floor(b / 16) or (b % 16)
            if idx >= plte_entries then
                return false
            end
        end
    elseif bit_depth == 2 then
        for x = 0, w - 1 do
            local b = cur_row[math.floor(x / 4)]
            local shift = 6 - (x % 4) * 2
            local idx = math.floor(b / (2 ^ shift)) % 4
            if idx >= plte_entries then
                return false
            end
        end
    elseif bit_depth == 1 then
        for x = 0, w - 1 do
            local b = cur_row[math.floor(x / 8)]
            local shift = 7 - (x % 8)
            local idx = math.floor(b / (2 ^ shift)) % 2
            if idx >= plte_entries then
                return false
            end
        end
    end
    return true
end

local function verifyIdatZlibStream(zlib, bytes, idat_chunks, info)
    local w = info.w
    local h = info.h
    local row_bytes = math.floor((w * info.pixel_bits + 7) / 8)
    local stride = 1 + row_bytes
    local expected_total = h * stride

    local check_palette = (info.color_type == 3) and (info.plte_entries < (2 ^ info.bit_depth))
    local strm = ffi.new("ma_z_stream[1]")
    local rc_init = zlib.inflateInit_(strm, zlib.zlibVersion(), ffi.sizeof("ma_z_stream"))
    if rc_init ~= Z_OK then
        return false, "zlib inflateInit failed"
    end

    local ok_call, valid_res, err_res = pcall(function()
        local out_buf = ffi.new("unsigned char[?]", INFLATE_CHUNK_BYTES)
        local prev_row = check_palette and ffi.new("uint8_t[?]", row_bytes) or nil
        local cur_row = check_palette and ffi.new("uint8_t[?]", row_bytes) or nil
        local base_ptr = ffi.cast("const unsigned char *", bytes)

        local total_out = 0
        local row_pos = 0
        local cur_filter = 0
        local stream_ended = false

        for ci = 1, #idat_chunks do
            local chunk = idat_chunks[ci]
            if chunk.len > 0 then
                if stream_ended then
                    return false, "trailing PNG IDAT data after zlib end"
                end
                strm[0].next_in = base_ptr + (chunk.offset - 1)
                strm[0].avail_in = chunk.len

                while true do
                    strm[0].next_out = out_buf
                    strm[0].avail_out = INFLATE_CHUNK_BYTES
                    local rc = zlib.inflate(strm, 0)
                    local produced = INFLATE_CHUNK_BYTES - tonumber(strm[0].avail_out)

                    if produced > 0 then
                        total_out = total_out + produced
                        if total_out > expected_total then
                            return false, "PNG IDAT decompressed size overflow"
                        end
                        local p = 0
                        while p < produced do
                            if row_pos == 0 then
                                local fb = out_buf[p]
                                if fb > 4 then
                                    return false, "invalid PNG scanline filter byte"
                                end
                                cur_filter = fb
                                row_pos = 1
                                p = p + 1
                            else
                                local take = math.min(produced - p, stride - row_pos)
                                if check_palette then
                                    ffi.copy(cur_row + (row_pos - 1), out_buf + p, take)
                                end
                                row_pos = row_pos + take
                                p = p + take
                                if row_pos == stride then
                                    if check_palette then
                                        if not unfilterAndVerifyPaletteRow(
                                            cur_row, prev_row, cur_filter, row_bytes,
                                            w, info.bit_depth, info.plte_entries
                                        ) then
                                            return false, "PNG palette index out of range"
                                        end
                                        prev_row, cur_row = cur_row, prev_row
                                    end
                                    row_pos = 0
                                end
                            end
                        end
                    end

                    if rc == Z_STREAM_END then
                        stream_ended = true
                        if tonumber(strm[0].avail_in) > 0 then
                            return false, "trailing bytes in PNG IDAT zlib stream"
                        end
                        break
                    elseif rc == Z_OK then
                        if tonumber(strm[0].avail_in) == 0 and tonumber(strm[0].avail_out) > 0 then
                            break
                        end
                    elseif rc == Z_BUF_ERROR then
                        if tonumber(strm[0].avail_in) == 0 then
                            break
                        end
                        return false, "corrupt PNG IDAT zlib stream"
                    else
                        return false, "corrupt PNG IDAT zlib stream"
                    end
                end
            end
        end

        if not stream_ended then
            return false, "truncated PNG IDAT zlib stream"
        end
        if total_out ~= expected_total then
            return false, "PNG IDAT decompressed size mismatch"
        end
        return true, nil
    end)

    -- Unconditionally release zlib inflate state on every return & exception path.
    zlib.inflateEnd(strm)

    if not ok_call then
        return false, tostring(valid_res)
    end
    return valid_res, err_res
end

--- Strictly validate that `bytes` is a safe, non-interlaced, CRC-verified, zlib-verified PNG
--- suitable for libpng16 horizontal band streaming without any SIGABRT/longjmp crash surface.
-- @treturn boolean ok
-- @treturn table|nil info
-- @treturn string|nil err
-- @treturn string status ("ok"|"invalid"|"unsupported"|"unavailable")
function PngBandDecoder.validateStreamablePng(bytes, deps)
    if type(bytes) ~= "string" then
        return false, nil, "invalid PNG buffer", "invalid"
    end
    local len = #bytes
    if len < 33 or bytes:sub(1, 8) ~= "\137PNG\r\n\026\n" then
        return false, nil, "truncated or invalid PNG signature", "invalid"
    end

    local pos = 9
    local info = nil
    local saw_plte = false
    local plte_entries = 0
    local saw_trns = false
    local saw_idat = false
    local idat_finished = false
    local idat_bytes = 0
    local idat_chunks = {}
    local saw_iend = false
    local iend_end_pos = nil

    while pos <= len do
        if pos + 11 > len then
            return false, nil, "truncated PNG chunk header", "invalid"
        end
        local chunk_len = readU32BE(bytes, pos)
        if not chunk_len or chunk_len > 2147483647 then
            return false, nil, "invalid PNG chunk length", "invalid"
        end
        local next_pos = pos + 12 + chunk_len
        if next_pos > len + 1 or next_pos <= pos then
            return false, nil, "truncated PNG chunk payload", "invalid"
        end
        if not isValidChunkType(bytes, pos + 4) then
            return false, nil, "invalid PNG chunk type", "invalid"
        end

        local ctype = bytes:sub(pos + 4, pos + 7)
        local stored_crc = readU32BE(bytes, pos + 8 + chunk_len)
        local calc_crc = computeCrc32(bytes, pos + 4, pos + 7 + chunk_len)
        if stored_crc ~= calc_crc then
            return false, nil, "corrupt PNG chunk CRC (" .. ctype .. ")", "invalid"
        end

        if saw_idat and ctype ~= "IDAT" then
            idat_finished = true
        end

        if pos == 9 then
            if ctype ~= "IHDR" or chunk_len ~= 13 then
                return false, nil, "missing or malformed PNG IHDR chunk", "invalid"
            end
            local w = readU32BE(bytes, 17)
            local h = readU32BE(bytes, 21)
            local bit_depth, color_type, compression, filter_m, interlace = bytes:byte(25, 29)
            if not w or not h or w <= 0 or h <= 0 then
                return false, nil, "invalid PNG IHDR dimensions", "invalid"
            end
            if w > PngBandDecoder.STREAM_PNG_MAX_DIM or h > PngBandDecoder.STREAM_PNG_MAX_DIM
                or (w * h) > PngBandDecoder.STREAM_PNG_MAX_PIXELS then
                return false, nil, "png_dimensions_exceed_stream_limit", "invalid"
            end
            local pixel_bits = pixelBitsForIhdr(color_type, bit_depth)
            if not pixel_bits or compression ~= 0 or filter_m ~= 0 or (interlace ~= 0 and interlace ~= 1) then
                return false, nil, "invalid PNG IHDR fields", "invalid"
            end
            if interlace ~= 0 then
                return false, nil, "interlaced_png_unsupported", "unsupported"
            end
            info = {
                w = w,
                h = h,
                bit_depth = bit_depth,
                color_type = color_type,
                pixel_bits = pixel_bits,
                has_trns = false,
                plte_entries = 0,
                iend_end_pos = 0,
            }
        elseif ctype == "IHDR" then
            return false, nil, "duplicate PNG IHDR chunk", "invalid"
        elseif ctype == "PLTE" then
            if saw_plte or saw_trns or saw_idat then
                return false, nil, "misplaced or duplicate PNG PLTE chunk", "invalid"
            end
            if info.color_type == 0 or info.color_type == 4 then
                return false, nil, "invalid PLTE chunk for grayscale PNG", "invalid"
            end
            if chunk_len < 3 or chunk_len > 768 or (chunk_len % 3) ~= 0 then
                return false, nil, "invalid PNG PLTE chunk length", "invalid"
            end
            plte_entries = math.floor(chunk_len / 3)
            if info.color_type == 3 and plte_entries > (2 ^ info.bit_depth) then
                return false, nil, "PNG PLTE exceeds bit depth", "invalid"
            end
            saw_plte = true
            info.plte_entries = plte_entries
        elseif ctype == "tRNS" then
            if saw_trns or saw_idat then
                return false, nil, "misplaced or duplicate PNG tRNS chunk", "invalid"
            end
            if info.color_type == 4 or info.color_type == 6 then
                return false, nil, "invalid tRNS chunk for alpha PNG", "invalid"
            elseif info.color_type == 0 then
                if chunk_len ~= 2 then
                    return false, nil, "invalid grayscale PNG tRNS length", "invalid"
                end
            elseif info.color_type == 2 then
                if chunk_len ~= 6 then
                    return false, nil, "invalid RGB PNG tRNS length", "invalid"
                end
            elseif info.color_type == 3 then
                if not saw_plte or chunk_len < 1 or chunk_len > plte_entries then
                    return false, nil, "invalid palette PNG tRNS chunk", "invalid"
                end
            end
            saw_trns = true
            info.has_trns = true
        elseif ctype == "IDAT" then
            if idat_finished then
                return false, nil, "non-contiguous PNG IDAT chunks", "invalid"
            end
            saw_idat = true
            idat_bytes = idat_bytes + chunk_len
            idat_chunks[#idat_chunks + 1] = { offset = pos + 8, len = chunk_len }
        elseif ctype == "IEND" then
            if chunk_len ~= 0 then
                return false, nil, "malformed PNG IEND chunk", "invalid"
            end
            saw_iend = true
            iend_end_pos = next_pos - 1
            break
        else
            -- Reject any unknown critical chunk (first byte uppercase A..Z) to prevent libpng abort.
            local first_byte = ctype:byte(1)
            if first_byte >= 65 and first_byte <= 90 then
                return false, nil, "unknown critical PNG chunk (" .. ctype .. ")", "invalid"
            end
        end

        pos = next_pos
    end

    if not info then
        return false, nil, "missing PNG IHDR chunk", "invalid"
    end
    if info.color_type == 3 and not saw_plte then
        return false, nil, "missing PNG PLTE chunk for indexed image", "invalid"
    end
    if idat_bytes <= 0 then
        return false, nil, "missing PNG IDAT payload", "invalid"
    end
    if not saw_iend then
        return false, nil, "missing PNG IEND chunk", "invalid"
    end
    info.iend_end_pos = iend_end_pos

    local zlib = ensureLibZ(deps)
    if type(zlib) == "nil" then
        return false, nil, "zlib_precheck_unavailable", "unavailable"
    end

    local ok_z, z_err = verifyIdatZlibStream(zlib, bytes, idat_chunks, info)
    if not ok_z then
        return false, nil, z_err or "corrupt PNG IDAT zlib stream", "invalid"
    end

    return true, info, nil, "ok"
end

-- ============================================================================
-- 4 MiB Horizontal Band Streaming PNG Decoder (`decode`)
-- ============================================================================

local function safeFreeC(ptr)
    if ptr ~= nil then
        ffi.C.free(ptr)
    end
end

--- Stream-decode a large grayscale PNG in <= 4 MiB horizontal bands directly into a
--- budgeted TYPE_BB8 BlitBuffer. Returns `(bb, meta, err, attempted)`.
function PngBandDecoder.decode(deps, bytes, opts)
    opts = type(opts) == "table" and opts or {}
    if opts.want_color == true then
        return nil, nil, "png_band_decoder_grayscale_only", false
    end

    local BB = deps and type(deps.getBlitbuffer) == "function" and deps.getBlitbuffer() or nil
    if not ffi or not BB or type(BB.new) ~= "function" or BB.TYPE_BB8 == nil then
        return nil, nil, "blitbuffer_unavailable", false
    end

    local valid, info, verr, status = PngBandDecoder.validateStreamablePng(bytes, deps)
    if not valid then
        local attempted = (status == "invalid")
        return nil, nil, verr or "invalid PNG", attempted
    end

    local png_env = ensureLibPng(deps)
    if not png_env then
        return nil, nil, "libpng_stream_unavailable", false
    end

    local orig_w = info.w
    local orig_h = info.h
    local clampInt = deps.clampInt or function(v, lo, hi)
        local n = math.floor(tonumber(v) or lo)
        if n < lo then return lo end
        if n > hi then return hi end
        return n
    end

    local slice_x, slice_y, slice_w, slice_h = 0, 0, orig_w, orig_h
    local applied_region = nil
    if type(opts.region) == "table" then
        slice_x = clampInt(opts.region.x or 0, 0, orig_w - 1)
        slice_y = clampInt(opts.region.y or 0, 0, orig_h - 1)
        slice_w = clampInt(opts.region.w or (orig_w - slice_x), 1, orig_w - slice_x)
        slice_h = clampInt(opts.region.h or (orig_h - slice_y), 1, orig_h - slice_y)
        applied_region = { x = slice_x, y = slice_y, w = slice_w, h = slice_h }
    end

    local pipeline = deps.pipeline
    local output_budget = select(1, pipeline.resolveMemoryBudgets(opts))
    local dst_w, dst_h = pipeline.computeBudgetedTarget(
        slice_w, slice_h, 1, opts, opts.max_w, opts.max_h
    )
    if opts.skip_scale then
        dst_w, dst_h = slice_w, slice_h
        if (dst_w * dst_h) > output_budget then
            return nil, nil, "image_exceeds_work_memory_cap", true
        end
    end

    local band_limit = tonumber(opts.stream_png_band_bytes) or PngBandDecoder.STREAM_PNG_BAND_BYTES
    local bands = PngBandDecoder.planBands(slice_w, slice_h, dst_w, dst_h, band_limit)
    if #bands == 0 then
        return nil, nil, "png_band_plan_empty", true
    end

    local png = png_env.lib
    local fp = nil
    local png_ptr = nil
    local info_ptr = nil
    local skip_row = nil
    local band_ptr = nil
    local out_bb = nil

    local ok, res_bb, res_meta, res_err = pcall(function()
        local feed_len = math.min(#bytes, info.iend_end_pos or #bytes)
        fp = ffi.C.fmemopen(ffi.cast("void *", bytes), feed_len, "rb")
        if fp == nil then
            return nil, nil, "fmemopen_failed"
        end

        local ver = png.png_get_libpng_ver(nil)
        png_ptr = png.png_create_read_struct(ver, nil, nil, nil)
        if png_ptr == nil then
            return nil, nil, "png_create_read_struct_failed"
        end
        info_ptr = png.png_create_info_struct(png_ptr)
        if info_ptr == nil then
            return nil, nil, "png_create_info_struct_failed"
        end

        png.png_set_benign_errors(png_ptr, 1)
        png.png_set_keep_unknown_chunks(png_ptr, 1, nil, 0)
        png.png_set_keep_unknown_chunks(png_ptr, 1, IGNORED_ANCILLARY_CHUNKS, IGNORED_ANCILLARY_COUNT)

        png.png_init_io(png_ptr, fp)
        png.png_read_info(png_ptr, info_ptr)

        if info.bit_depth == 16 then
            png.png_set_strip_16(png_ptr)
        end
        if info.color_type == 3 then
            png.png_set_palette_to_rgb(png_ptr)
        end
        if info.color_type == 0 and info.bit_depth < 8 then
            png.png_set_expand_gray_1_2_4_to_8(png_ptr)
        end
        if info.has_trns then
            png.png_set_tRNS_to_alpha(png_ptr)
        end
        if info.color_type == 4 or info.color_type == 6 or info.has_trns then
            local bg = ffi.new("ma_png_color_16[1]")
            bg[0].index = 0
            bg[0].red = 255
            bg[0].green = 255
            bg[0].blue = 255
            bg[0].gray = 255
            if png_env.has_bg_fixed then
                png.png_set_background_fixed(png_ptr, bg, 1, 0, 100000)
            else
                png.png_set_background(png_ptr, bg, 1, 0, 1.0)
            end
        end
        if info.color_type == 2 or info.color_type == 3 or info.color_type == 6 then
            if png_env.has_gray_fixed then
                png.png_set_rgb_to_gray_fixed(png_ptr, 1, -1, -1)
            else
                png.png_set_rgb_to_gray(png_ptr, 1, -1.0, -1.0)
            end
        end

        png.png_read_update_info(png_ptr, info_ptr)
        local lib_w = tonumber(png.png_get_image_width(png_ptr, info_ptr)) or 0
        local lib_h = tonumber(png.png_get_image_height(png_ptr, info_ptr)) or 0
        local rowbytes = tonumber(png.png_get_rowbytes(png_ptr, info_ptr)) or 0
        if lib_w ~= orig_w or lib_h ~= orig_h or rowbytes ~= orig_w then
            return nil, nil, "unexpected_png_gray_rowbytes"
        end

        local need_row_scratch = (slice_y > 0) or (slice_w < orig_w)
        if need_row_scratch then
            skip_row = ffi.C.malloc(orig_w)
            if skip_row == nil then
                return nil, nil, "png_skip_row_malloc_failed"
            end
            local skip_u8 = ffi.cast("uint8_t *", skip_row)
            for _sy = 0, slice_y - 1 do
                png.png_read_row(png_ptr, skip_u8, nil)
            end
        end

        out_bb = BB.new(dst_w, dst_h, BB.TYPE_BB8)
        local out_base = ffi.cast("uint8_t *", out_bb.data)
        local out_stride = tonumber(out_bb.stride) or dst_w
        local skip_u8 = (skip_row ~= nil) and ffi.cast("uint8_t *", skip_row) or nil
        local max_band_alloc = math.min(
            PngBandDecoder.STREAM_PNG_BAND_BYTES * 2,
            math.max(band_limit, slice_w * 16)
        )

        for bi = 1, #bands do
            local b = bands[bi]
            local bh = b.sy1 - b.sy0
            local dh = b.dy1 - b.dy0
            local alloc_bytes = slice_w * bh
            if alloc_bytes <= 0 or alloc_bytes > max_band_alloc then
                return nil, nil, "png_band_exceeds_memory_cap"
            end
            band_ptr = ffi.C.malloc(alloc_bytes)
            if band_ptr == nil then
                return nil, nil, "png_band_malloc_failed"
            end
            local band_u8 = ffi.cast("uint8_t *", band_ptr)

            if slice_w == orig_w and slice_x == 0 then
                for r = 0, bh - 1 do
                    png.png_read_row(png_ptr, band_u8 + r * slice_w, nil)
                end
            else
                for r = 0, bh - 1 do
                    png.png_read_row(png_ptr, skip_u8, nil)
                    ffi.copy(band_u8 + r * slice_w, skip_u8 + slice_x, slice_w)
                end
            end

            local scaled_ok = FastGrayScaler.downscaleGrayBufferInto(
                band_u8, slice_w, slice_w, bh,
                out_base + b.dy0 * out_stride, out_stride, dst_w, dh
            )
            ffi.C.free(band_ptr)
            band_ptr = nil
            if not scaled_ok then
                return nil, nil, "png_band_scale_failed"
            end
        end

        local final_bb = out_bb
        out_bb = nil
        return final_bb, {
            orig_w = orig_w,
            orig_h = orig_h,
            used_lowmem = true,
            decoder = "png-band-stream",
            region_applied = (applied_region ~= nil),
            applied_region = applied_region,
        }, nil
    end)

    -- Unconditionally release all native buffers, libpng handles, FILE*, and uncommitted BlitBuffer.
    safeFreeC(band_ptr)
    safeFreeC(skip_row)
    if png_ptr ~= nil or info_ptr ~= nil then
        local pp = ffi.new("void *[1]", png_ptr)
        local ip = ffi.new("void *[1]", info_ptr)
        png.png_destroy_read_struct(pp, ip, nil)
    end
    if fp ~= nil then
        ffi.C.fclose(fp)
    end
    -- Keep `bytes` referenced until after fclose(fp) so LuaJIT GC cannot collect fmemopen backing storage.
    local _keep_bytes_alive = #bytes
    if type(out_bb) ~= "nil" and deps and type(deps.safeFree) == "function" then
        deps.safeFree(out_bb)
    end

    if not ok or _keep_bytes_alive < 0 then
        return nil, nil, tostring(res_bb), true
    end
    return res_bb, res_meta, res_err, true
end

return PngBandDecoder
