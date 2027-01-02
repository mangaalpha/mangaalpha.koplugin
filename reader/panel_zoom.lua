-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Low-memory manga panel connected-component smart zoom (Panel Zoom) detector:
--   * Fast <= 768px long-side grayscale downsampling (< 0.5 MiB scratch, freed
--     explicitly on normal and error paths; rotation & alpha-over-white aware)
--   * Dual-engine 8-connected-component bounding-box extractor:
--       1. Primary: KOReader built-in liblept (pixConnCompBB) with full symbol
--          probing and unconditional PIX/BOXA release
--       2. Fallback: Pure LuaJIT FFI / Lua single-pass scanline Union-Find
--          (two-row ~6 KiB scratch) ensuring 100% Android/Linux/Kobo/Kindle safety
--   * Dual-pass bright-page (black frames) + dark-page (black gutters) detection,
--     largest-enclosing-panel selection (tapping inside bubbles selects whole panel),
--     1.5% padding, 52% bleed-page fallback, >= 1.15x 90-degree auto-rotate gain,
--     and per-decoded-entry candidate caching (UD-01, UD-06, AT-18).
--
-- Copyright (C) 2026 MangaAlpha Contributors
--
-- Panel connected-component detection and smart zoom heuristics adapted from:
--   * opdsforcomic.koplugin (Copyright (C) 2026 hugo1120 / hugo2233, AGPL-3.0)
--   * KOReader (Copyright (C) KOReader Contributors, AGPL-3.0)
--
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as published by
-- the Free Software Foundation, either version 3 of the License, or
-- (at your option) any later version.

-- INVARIANT(§1.1)

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    ffi = nil
end

local PanelZoom = {}

-- Locked by docs/DECISIONS.md (AT-18): max downsampled long side for panel detection (< 0.5 MiB).
PanelZoom.PANEL_DETECT_MAX_SIDE = 768

-- Adaptive dual-pass thresholding & geometry heuristics.
PanelZoom.BRIGHT_GAP = 35
PanelZoom.DARK_GAP = 35
PanelZoom.MIN_CONTRAST = 40
PanelZoom.BRIGHT_PASS_MIN_P95 = 120
PanelZoom.DARK_PASS_MAX_P05 = 55
PanelZoom.DARK_PASS_MIN_CONTRAST = 80
PanelZoom.DARK_PASS_MIN_RATIO = 0.25
PanelZoom.PAD_FRACTION = 0.015
PanelZoom.FALLBACK_FRACTION = 0.52
PanelZoom.ROTATE_GAIN_MIN = 1.15

local DARK_LUMA_CUTOFF = 64

-- Internal FFI probe cache (grouped to stay far below LuaJIT's 60-upvalue ceiling).
local HOST = {
    bb_checked = false,
    bb_mod = nil,
    libc_checked = false,
    has_malloc = false,
    lept_checked = false,
    lept_lib = nil,
}

local LEPT_REQUIRED_SYMS = {
    "pixCreate",
    "pixDestroy",
    "pixGetData",
    "pixGetWpl",
    "pixEndianByteSwap",
    "pixThresholdToBinary",
    "pixInvert",
    "pixConnCompBB",
    "boxaGetCount",
    "boxaGetBoxGeometry",
    "boxaDestroy",
}

-- ============================================================================
-- Pure Scalar Helpers & Safe FFI Probing
-- ============================================================================

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, (mod_name:gsub("/", ".")))
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local function clampInt(v, lo, hi)
    local n = math.floor(tonumber(v) or lo)
    if n < lo then
        return lo
    end
    if n > hi then
        return hi
    end
    return n
end

local function getBlitbufferMod()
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

local function ensureMalloc()
    if HOST.libc_checked then
        return HOST.has_malloc
    end
    HOST.libc_checked = true
    if not ffi then
        return false
    end
    pcall(ffi.cdef, [[
        void *malloc(size_t size);
        void free(void *ptr);
    ]])
    local ok_m = pcall(function()
        return type(ffi.C.malloc) ~= "nil" and type(ffi.C.free) ~= "nil"
    end)
    HOST.has_malloc = (ok_m == true)
    return HOST.has_malloc
end

local function allocGrayScratch(count)
    if ffi and ensureMalloc() then
        local ptr = ffi.C.malloc(count)
        if ptr ~= nil then
            return ffi.cast("uint8_t *", ptr), true
        end
    end
    if ffi then
        return ffi.new("uint8_t[?]", count), false
    end
    local tbl = {}
    for i = 1, count do
        tbl[i] = 255
    end
    return tbl, false
end

local function freeGrayScratch(buf, is_malloc)
    if is_malloc and ffi and buf ~= nil then
        pcall(ffi.C.free, buf)
    end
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

local function hasAllSymbols(lib, syms)
    if type(lib) == "nil" then
        return false
    end
    for i = 1, #syms do
        local name = syms[i]
        local ok, exists = pcall(function()
            return type(lib[name]) ~= "nil"
        end)
        if not (ok and exists == true) then
            return false
        end
    end
    return true
end

local function loadLeptonicaLib()
    if not ffi then
        return nil
    end
    if type(ffi.loadlib) == "function" then
        local pairs_to_try = {
            { "leptonica", "6" },
            { "leptonica", "5" },
            { "lept", "5" },
            { "leptonica" },
            { "lept" },
        }
        for i = 1, #pairs_to_try do
            local ok, lib = pcall(ffi.loadlib, unpack(pairs_to_try[i]))
            if ok and type(lib) ~= "nil" then
                return lib
            end
        end
    end
    local lib_dirs = discoverLibsDirs()
    local names = {
        "libleptonica.so.6",
        "libleptonica.so.5",
        "liblept.so.5",
        "libleptonica.so",
        "liblept.so",
    }
    for i = 1, #names do
        local name = names[i]
        for j = 1, #lib_dirs do
            local ok_p, lib_p = pcall(ffi.load, lib_dirs[j] .. "/" .. name)
            if ok_p and type(lib_p) ~= "nil" then
                return lib_p
            end
        end
        local ok_s, lib_s = pcall(ffi.load, name)
        if ok_s and type(lib_s) ~= "nil" then
            return lib_s
        end
    end
    return nil
end

-- Safely probe KOReader's liblept with zero crash on Android libkoreader-monolibtic.so
-- when extra symbols (pixCreate/pixGetData/pixGetWpl/pixEndianByteSwap) are stripped.
local function ensureLeptonica()
    if HOST.lept_checked then
        return HOST.lept_lib
    end
    HOST.lept_checked = true
    if not ffi then
        return nil
    end

    safeRequire("ffi/leptonica_h")
    -- Declare typedefs, core functions, and extra PIX creation/accessors in separate
    -- pcall(ffi.cdef) groups so pre-loaded KOReader ffi/leptonica_h never blocks new decls.
    pcall(ffi.cdef, [[
        typedef int l_int32;
        typedef unsigned int l_uint32;
        typedef int l_ok;
        typedef struct Box BOX;
        typedef struct Boxa BOXA;
        typedef struct Pix PIX;
    ]])
    pcall(ffi.cdef, [[
        void pixDestroy(PIX **ppix);
        PIX *pixThresholdToBinary(PIX *pixs, l_int32 thresh);
        PIX *pixInvert(PIX *pixd, PIX *pixs);
        BOXA *pixConnCompBB(PIX *pixs, l_int32 connectivity);
        l_int32 boxaGetCount(const BOXA *boxa);
        l_ok boxaGetBoxGeometry(BOXA *boxa, l_int32 index, l_int32 *px, l_int32 *py, l_int32 *pw, l_int32 *ph);
        void boxaDestroy(BOXA **pboxa);
    ]])
    pcall(ffi.cdef, [[
        PIX *pixCreate(l_int32 width, l_int32 height, l_int32 depth);
        l_uint32 *pixGetData(PIX *pix);
        l_int32 pixGetWpl(const PIX *pix);
        l_ok pixEndianByteSwap(PIX *pixs);
    ]])

    local lib = loadLeptonicaLib()
    if lib ~= nil and hasAllSymbols(lib, LEPT_REQUIRED_SYMS) then
        HOST.lept_lib = lib
    end
    return HOST.lept_lib
end

function PanelZoom.isLeptonicaAvailable()
    return ensureLeptonica() ~= nil
end

-- ============================================================================
-- BlitBuffer Inspection & <= 768px Low-Memory Grayscale Downsampling
-- ============================================================================

local function inspectBlitbuffer(bb)
    if type(bb) == "nil" or bb == false then
        return nil
    end
    local w = (type(bb.getWidth) == "function") and tonumber(bb:getWidth()) or tonumber(bb.w) or 0
    local h = (type(bb.getHeight) == "function") and tonumber(bb:getHeight()) or tonumber(bb.h) or 0
    w = math.floor(w)
    h = math.floor(h)
    if w <= 0 or h <= 0 then
        return nil
    end

    local BB = getBlitbufferMod()
    local bb_type = (type(bb.getType) == "function") and bb:getType() or bb.bbtype
    local bytes_per_px = nil
    local is_rgb = false
    local has_alpha = false

    if BB and bb_type ~= nil then
        if bb_type == BB.TYPE_BB8 then
            bytes_per_px, is_rgb, has_alpha = 1, false, false
        elseif bb_type == BB.TYPE_BB8A then
            bytes_per_px, is_rgb, has_alpha = 2, false, true
        elseif bb_type == BB.TYPE_BBRGB24 then
            bytes_per_px, is_rgb, has_alpha = 3, true, false
        elseif bb_type == BB.TYPE_BBRGB32 then
            bytes_per_px, is_rgb, has_alpha = 4, true, true
        end
    end

    if bytes_per_px == nil then
        if type(bb.getBytesPerPixel) == "function" then
            bytes_per_px = tonumber(bb:getBytesPerPixel())
        elseif bb.bpp ~= nil then
            local raw_bpp = tonumber(bb.bpp)
            if raw_bpp and raw_bpp <= 4 then
                bytes_per_px = raw_bpp
            elseif raw_bpp and raw_bpp >= 8 then
                bytes_per_px = math.floor(raw_bpp / 8)
            end
        elseif type(bb.getBpp) == "function" then
            local bits = tonumber(bb:getBpp())
            if bits and bits >= 8 then
                bytes_per_px = math.floor(bits / 8)
            end
        end
        if type(bb.isRGB) == "function" then
            is_rgb = (bb:isRGB() == true)
        elseif bb.is_color ~= nil then
            is_rgb = (bb.is_color == true)
        elseif bytes_per_px and bytes_per_px >= 3 then
            is_rgb = true
        end
        if bytes_per_px == 2 and not is_rgb then
            has_alpha = true
        elseif bytes_per_px == 4 and is_rgb then
            has_alpha = true
        end
    end

    local rot = 0
    if type(bb.getRotation) == "function" then
        local ok_r, r = pcall(bb.getRotation, bb)
        if ok_r and type(r) == "number" then
            rot = r
        end
    end

    local is_cdata = (type(bb) == "cdata") or (ffi ~= nil and type(bb.data) == "cdata")
    local is_table_bytes = (not is_cdata) and (type(bb.data) == "table")
    local stride = tonumber(bb.stride) or (bytes_per_px and (w * bytes_per_px) or w)
    local direct_ok = (rot == 0)
        and (bytes_per_px == 1 or bytes_per_px == 2 or bytes_per_px == 3 or bytes_per_px == 4)
        and (is_cdata or is_table_bytes)
        and (stride >= w * bytes_per_px)

    return {
        w = w,
        h = h,
        bpp = bytes_per_px or 1,
        is_rgb = is_rgb,
        has_alpha = has_alpha,
        rot = rot,
        is_cdata = is_cdata,
        is_table_bytes = is_table_bytes,
        stride = stride,
        direct_ok = direct_ok,
        has_get_pixel = (type(bb.getPixel) == "function"),
    }
end

local function sampleViaGetPixel(bb, sx, sy)
    local px = bb:getPixel(sx, sy)
    if type(px) == "number" then
        return clampInt(px, 0, 255)
    end
    if type(px) == "table" or type(px) == "cdata" then
        if type(px.getColor8) == "function" then
            local c8 = px:getColor8()
            if type(c8) ~= "nil" and type(c8.a) == "number" then
                return clampInt(c8.a, 0, 255)
            end
        elseif type(px.r) == "number" and type(px.g) == "number" and type(px.b) == "number" then
            local luma = math.floor((77 * px.r + 150 * px.g + 29 * px.b) / 256)
            if type(px.alpha) == "number" and px.alpha < 255 then
                luma = math.floor((luma * px.alpha + 255 * (255 - px.alpha) + 127) / 255)
            end
            return clampInt(luma, 0, 255)
        elseif type(px.a) == "number" then
            return clampInt(px.a, 0, 255)
        end
    end
    return 255
end

-- Downsample BlitBuffer to <= PANEL_DETECT_MAX_SIDE (768px) grayscale scratch buffer
-- while accumulating a 256-bin luminance histogram in one pass.
local function downsampleToGray(bb, info, has_bgr)
    local bw, bh = info.w, info.h
    local max_side = math.max(bw, bh)
    local dw, dh = bw, bh
    if max_side > PanelZoom.PANEL_DETECT_MAX_SIDE then
        local scale = PanelZoom.PANEL_DETECT_MAX_SIDE / max_side
        dw = math.max(1, math.floor(bw * scale + 0.5))
        dh = math.max(1, math.floor(bh * scale + 0.5))
    end

    local total = dw * dh
    local gray_buf, is_malloc = allocGrayScratch(total)
    local is_buf_cdata = (type(gray_buf) == "cdata")
    local hist = {}
    for i = 0, 255 do
        hist[i] = 0
    end

    local ok_fill, fill_err = pcall(function()
        local bpp = info.bpp
        local stride = info.stride
        local r_off = has_bgr and 2 or 0
        local b_off = has_bgr and 0 or 2

        if info.direct_ok and info.is_cdata and ffi then
            local base = ffi.cast("uint8_t *", bb.data)
            for dy = 0, dh - 1 do
                local sy = math.min(bh - 1, math.floor((dy + 0.5) * bh / dh))
                local srow = base + sy * stride
                local dbase = dy * dw
                for dx = 0, dw - 1 do
                    local sx = math.min(bw - 1, math.floor((dx + 0.5) * bw / dw))
                    local luma
                    if bpp == 1 then
                        luma = srow[sx]
                    elseif bpp == 2 then
                        local off = sx * 2
                        local g = srow[off]
                        local a = srow[off + 1]
                        if a < 255 then
                            luma = math.floor((g * a + 255 * (255 - a) + 127) / 255)
                        else
                            luma = g
                        end
                    elseif bpp == 3 then
                        local off = sx * 3
                        luma = math.floor((77 * srow[off + r_off] + 150 * srow[off + 1] + 29 * srow[off + b_off]) / 256)
                    else -- bpp == 4
                        local off = sx * 4
                        local g = math.floor((77 * srow[off + r_off] + 150 * srow[off + 1] + 29 * srow[off + b_off]) / 256)
                        local a = srow[off + 3]
                        if a < 255 then
                            luma = math.floor((g * a + 255 * (255 - a) + 127) / 255)
                        else
                            luma = g
                        end
                    end
                    if is_buf_cdata then
                        gray_buf[dbase + dx] = luma
                    else
                        gray_buf[dbase + dx + 1] = luma
                    end
                    hist[luma] = hist[luma] + 1
                end
            end
        elseif info.direct_ok and info.is_table_bytes then
            local data = bb.data
            for dy = 0, dh - 1 do
                local sy = math.min(bh - 1, math.floor((dy + 0.5) * bh / dh))
                local sbase = sy * stride
                local dbase = dy * dw
                for dx = 0, dw - 1 do
                    local sx = math.min(bw - 1, math.floor((dx + 0.5) * bw / dw))
                    local luma
                    if bpp == 1 then
                        luma = data[sbase + sx + 1] or 255
                    elseif bpp == 2 then
                        local off = sbase + sx * 2 + 1
                        local g = data[off] or 255
                        local a = data[off + 1] or 255
                        if a < 255 then
                            luma = math.floor((g * a + 255 * (255 - a) + 127) / 255)
                        else
                            luma = g
                        end
                    elseif bpp == 3 then
                        local off = sbase + sx * 3 + 1
                        local r = data[off + r_off] or 255
                        local g = data[off + 1] or 255
                        local b = data[off + b_off] or 255
                        luma = math.floor((77 * r + 150 * g + 29 * b) / 256)
                    else -- bpp == 4
                        local off = sbase + sx * 4 + 1
                        local r = data[off + r_off] or 255
                        local g = data[off + 1] or 255
                        local b = data[off + b_off] or 255
                        local a = data[off + 3] or 255
                        local yv = math.floor((77 * r + 150 * g + 29 * b) / 256)
                        if a < 255 then
                            luma = math.floor((yv * a + 255 * (255 - a) + 127) / 255)
                        else
                            luma = yv
                        end
                    end
                    if luma < 0 then luma = 0 elseif luma > 255 then luma = 255 end
                    if is_buf_cdata then
                        gray_buf[dbase + dx] = luma
                    else
                        gray_buf[dbase + dx + 1] = luma
                    end
                    hist[luma] = hist[luma] + 1
                end
            end
        elseif info.has_get_pixel then
            for dy = 0, dh - 1 do
                local sy = math.min(bh - 1, math.floor((dy + 0.5) * bh / dh))
                local dbase = dy * dw
                for dx = 0, dw - 1 do
                    local sx = math.min(bw - 1, math.floor((dx + 0.5) * bw / dw))
                    local luma = sampleViaGetPixel(bb, sx, sy)
                    if is_buf_cdata then
                        gray_buf[dbase + dx] = luma
                    else
                        gray_buf[dbase + dx + 1] = luma
                    end
                    hist[luma] = hist[luma] + 1
                end
            end
        else
            error("no_pixel_access")
        end
    end)

    if not ok_fill then
        freeGrayScratch(gray_buf, is_malloc)
        return nil, false, 0, 0, nil, fill_err
    end

    return gray_buf, is_malloc, dw, dh, hist, nil
end

-- ============================================================================
-- 256-Bin Luminance Histogram Statistics
-- ============================================================================

--- Compute p05, p95, and dark_ratio (luma <= 64) from a 256-bin luminance histogram (0..255).
-- @tparam table|cdata hist histogram indexed 0..255
-- @tparam int|nil total total pixel count (auto-summed if nil)
-- @treturn int p05
-- @treturn int p95
-- @treturn number dark_ratio
function PanelZoom.histogramStats(hist, total)
    if type(hist) ~= "table" and type(hist) ~= "cdata" then
        return 0, 255, 0.0
    end
    local tot = tonumber(total)
    if not tot or tot <= 0 then
        tot = 0
        for i = 0, 255 do
            tot = tot + (tonumber(hist[i]) or 0)
        end
    end
    if tot <= 0 then
        return 0, 255, 0.0
    end

    local target005 = math.max(1, math.ceil(tot * 0.005))
    local target05 = math.max(1, math.ceil(tot * 0.05))
    local target95 = math.max(1, math.ceil(tot * 0.95))
    local acc = 0
    local p005, p05, p95 = nil, nil, nil
    local dark_cnt = 0

    for v = 0, 255 do
        local c = tonumber(hist[v]) or 0
        if c > 0 then
            acc = acc + c
            if v <= DARK_LUMA_CUTOFF then
                dark_cnt = dark_cnt + c
            end
            if p005 == nil and acc >= target005 then
                p005 = v
            end
            if p05 == nil and acc >= target05 then
                p05 = v
            end
            if p95 == nil and acc >= target95 then
                p95 = v
            end
        end
    end

    return p05 or 0, p95 or 255, dark_cnt / tot, p005 or (p05 or 0)
end

-- ============================================================================
-- Dual-Engine 8-Connected Component Bounding Box Extractors
-- ============================================================================

--- Built-in pure LuaJIT FFI / Lua single-pass scanline 8-connected-component extractor.
--- Uses only two row buffers (<= 6 KiB for 768px width) + Union-Find bounding boxes,
--- guaranteeing 100% parity with liblept pixConnCompBB(bin, 8) on Android & offline hosts.
-- @tparam cdata|table gray_buf 8-bit grayscale pixel buffer (w * h)
-- @tparam int w
-- @tparam int h
-- @tparam int thresh binary threshold (0..255)
-- @tparam boolean|nil invert false/nil -> fg is (v < thresh); true -> fg is (v >= thresh)
-- @treturn table array of { x, y, w, h }
function PanelZoom.extractBoxesLua(gray_buf, w, h, thresh, invert)
    local iw = math.floor(tonumber(w) or 0)
    local ih = math.floor(tonumber(h) or 0)
    if iw <= 0 or ih <= 0 or gray_buf == nil then
        return {}
    end

    local is_cdata = (type(gray_buf) == "cdata")
    local base_off = 0
    if not is_cdata then
        base_off = (gray_buf[0] ~= nil and gray_buf[iw * ih] == nil) and 0 or 1
    end
    local inv = (invert == true)
    local thr = tonumber(thresh) or 128

    local prev_row = ffi and ffi.new("int32_t[?]", iw) or {}
    local curr_row = ffi and ffi.new("int32_t[?]", iw) or {}
    if not ffi then
        for x = 0, iw - 1 do
            prev_row[x] = 0
            curr_row[x] = 0
        end
    end

    local parent = {}
    local min_x = {}
    local max_x = {}
    local min_y = {}
    local max_y = {}
    local num_labels = 0

    local function find(id)
        local r = id
        while parent[r] ~= r do
            r = parent[r]
        end
        local c = id
        while parent[c] ~= r do
            local nxt = parent[c]
            parent[c] = r
            c = nxt
        end
        return r
    end

    local function union(a, b)
        local ra = find(a)
        local rb = find(b)
        if ra == rb then
            return ra
        end
        if ra > rb then
            ra, rb = rb, ra
        end
        parent[rb] = ra
        if min_x[rb] < min_x[ra] then min_x[ra] = min_x[rb] end
        if max_x[rb] > max_x[ra] then max_x[ra] = max_x[rb] end
        if min_y[rb] < min_y[ra] then min_y[ra] = min_y[rb] end
        if max_y[rb] > max_y[ra] then max_y[ra] = max_y[rb] end
        return ra
    end

    for y = 0, ih - 1 do
        local row_off = y * iw + base_off
        local x = 0
        while x < iw do
            local v = gray_buf[row_off + x]
            local is_fg
            if inv then
                is_fg = (v >= thr)
            else
                is_fg = (v < thr)
            end
            if not is_fg then
                curr_row[x] = 0
                x = x + 1
            else
                local x0 = x
                x = x + 1
                while x < iw do
                    local vx = gray_buf[row_off + x]
                    local run_fg
                    if inv then
                        run_fg = (vx >= thr)
                    else
                        run_fg = (vx < thr)
                    end
                    if not run_fg then
                        break
                    end
                    x = x + 1
                end
                local x1 = x - 1

                local root = 0
                if y > 0 then
                    local scan_l = (x0 > 0) and (x0 - 1) or 0
                    local scan_r = (x1 + 1 < iw) and (x1 + 1) or (iw - 1)
                    local last_lbl = 0
                    for sx = scan_l, scan_r do
                        local lbl = prev_row[sx]
                        if lbl ~= 0 and lbl ~= last_lbl then
                            last_lbl = lbl
                            if root == 0 then
                                root = find(lbl)
                            else
                                root = union(root, lbl)
                            end
                        end
                    end
                end

                if root == 0 then
                    num_labels = num_labels + 1
                    root = num_labels
                    parent[root] = root
                    min_x[root] = x0
                    max_x[root] = x1
                    min_y[root] = y
                    max_y[root] = y
                else
                    if x0 < min_x[root] then min_x[root] = x0 end
                    if x1 > max_x[root] then max_x[root] = x1 end
                    if y > max_y[root] then max_y[root] = y end
                end

                for fx = x0, x1 do
                    curr_row[fx] = root
                end
            end
        end
        prev_row, curr_row = curr_row, prev_row
    end

    local boxes = {}
    for id = 1, num_labels do
        if parent[id] == id then
            boxes[#boxes + 1] = {
                x = min_x[id],
                y = min_y[id],
                w = max_x[id] - min_x[id] + 1,
                h = max_y[id] - min_y[id] + 1,
            }
        end
    end
    return boxes
end

-- Extract bright and/or dark pass boxes via KOReader liblept with unconditional PIX/BOXA release.
local function extractPassesLeptonica(lept, gray_buf, dw, dh, bright_thresh, dark_thresh)
    local is_buf_cdata = (type(gray_buf) == "cdata")
    local pix_gray = nil
    local bright_boxes = nil
    local dark_boxes = nil

    local function runSinglePass(thresh, invert)
        local pix_bin = nil
        local pix_inv = nil
        local boxa = nil
        local out = nil
        local ok_p = pcall(function()
            pix_bin = lept.pixThresholdToBinary(pix_gray, thresh)
            if pix_bin == nil then
                return
            end
            local target_pix = pix_bin
            if invert then
                pix_inv = lept.pixInvert(nil, pix_bin)
                if pix_inv == nil then
                    return
                end
                target_pix = pix_inv
            end
            boxa = lept.pixConnCompBB(target_pix, 8)
            if boxa == nil then
                return
            end
            local cnt = tonumber(lept.boxaGetCount(boxa)) or 0
            local gx = ffi.new("l_int32[1]")
            local gy = ffi.new("l_int32[1]")
            local gw = ffi.new("l_int32[1]")
            local gh = ffi.new("l_int32[1]")
            out = {}
            for i = 0, cnt - 1 do
                if lept.boxaGetBoxGeometry(boxa, i, gx, gy, gw, gh) == 0 then
                    out[#out + 1] = {
                        x = tonumber(gx[0]),
                        y = tonumber(gy[0]),
                        w = tonumber(gw[0]),
                        h = tonumber(gh[0]),
                    }
                end
            end
        end)
        if boxa ~= nil then
            pcall(lept.boxaDestroy, ffi.new("BOXA *[1]", boxa))
        end
        if pix_inv ~= nil then
            pcall(lept.pixDestroy, ffi.new("PIX *[1]", pix_inv))
        end
        if pix_bin ~= nil then
            pcall(lept.pixDestroy, ffi.new("PIX *[1]", pix_bin))
        end
        if not ok_p then
            return nil
        end
        return out
    end

    local ok_all = pcall(function()
        pix_gray = lept.pixCreate(dw, dh, 8)
        if pix_gray == nil then
            error("pixCreate_failed")
        end
        local pdata = ffi.cast("uint8_t *", lept.pixGetData(pix_gray))
        local stride = tonumber(lept.pixGetWpl(pix_gray)) * 4
        if pdata == nil or stride < dw then
            error("pixGetData_failed")
        end
        for y = 0, dh - 1 do
            local dst_row = pdata + y * stride
            if is_buf_cdata then
                ffi.copy(dst_row, gray_buf + y * dw, dw)
            else
                local sbase = y * dw
                for x = 0, dw - 1 do
                    dst_row[x] = gray_buf[sbase + x + 1] or 255
                end
            end
        end
        if ffi.abi("le") then
            lept.pixEndianByteSwap(pix_gray)
        end
        if bright_thresh ~= nil then
            bright_boxes = runSinglePass(bright_thresh, false)
        end
        if dark_thresh ~= nil then
            dark_boxes = runSinglePass(dark_thresh, true)
        end
    end)

    if pix_gray ~= nil then
        pcall(lept.pixDestroy, ffi.new("PIX *[1]", pix_gray))
    end
    if not ok_all then
        return false, nil, nil
    end
    return true, bright_boxes, dark_boxes
end

-- ============================================================================
-- Candidate Filtering, Panel Selection, Fallback, Rotation & Coordinate Mapping
-- ============================================================================

local function isCandidatePanel(b, img_w, img_h, min_w, min_h, min_area, max_area)
    if type(b) ~= "table" then
        return false
    end
    local bw = tonumber(b.w) or 0
    local bh = tonumber(b.h) or 0
    if bw < min_w or bh < min_h then
        return false
    end
    local area = bw * bh
    if area < min_area or area >= max_area then
        return false
    end
    if bw >= img_w * 0.90 and bh >= img_h * 0.90 then
        return false
    end
    return true
end

local function scaleAndFilterCandidates(raw_boxes, dw, dh, img_w, img_h)
    if type(raw_boxes) ~= "table" or #raw_boxes == 0 then
        return {}
    end
    local is_spread = (img_w > img_h)
    local total_area = img_w * img_h
    local min_w = img_w / (is_spread and 20 or 10)
    local min_h = img_h / 12
    local min_area = total_area / (is_spread and 80 or 45)
    local max_area = total_area * 0.78

    local scaled = {}
    local same_size = (dw == img_w and dh == img_h)
    for i = 1, #raw_boxes do
        local rb = raw_boxes[i]
        local b
        if same_size then
            b = { x = rb.x, y = rb.y, w = rb.w, h = rb.h }
        else
            local ox = math.floor(rb.x * img_w / dw)
            local oy = math.floor(rb.y * img_h / dh)
            local ox2 = math.min(img_w, math.ceil((rb.x + rb.w) * img_w / dw))
            local oy2 = math.min(img_h, math.ceil((rb.y + rb.h) * img_h / dh))
            b = { x = ox, y = oy, w = math.max(1, ox2 - ox), h = math.max(1, oy2 - oy) }
        end
        if isCandidatePanel(b, img_w, img_h, min_w, min_h, min_area, max_area) then
            scaled[#scaled + 1] = b
        end
    end
    return scaled
end

--- Select the largest valid panel box enclosing (px, py), filtering noise & full-page frames,
--- and expanding by PAD_FRACTION (1.5%) clamped inside [0, img_w] x [0, img_h].
function PanelZoom.selectBox(boxes, img_w, img_h, px, py)
    local iw = math.floor(tonumber(img_w) or 0)
    local ih = math.floor(tonumber(img_h) or 0)
    if type(boxes) ~= "table" or #boxes == 0 or iw <= 0 or ih <= 0 then
        return nil
    end

    local tx = tonumber(px) or (iw * 0.5)
    local ty = tonumber(py) or (ih * 0.5)
    local is_spread = (iw > ih)
    local total_area = iw * ih
    local min_w = iw / (is_spread and 20 or 10)
    local min_h = ih / 12
    local min_area = total_area / (is_spread and 80 or 45)
    local max_area = total_area * 0.78

    local best = nil
    local best_area = -1
    for i = 1, #boxes do
        local b = boxes[i]
        if isCandidatePanel(b, iw, ih, min_w, min_h, min_area, max_area) then
            if tx >= b.x and tx <= (b.x + b.w) and ty >= b.y and ty <= (b.y + b.h) then
                local area = b.w * b.h
                if area > best_area then
                    best = b
                    best_area = area
                end
            end
        end
    end

    if not best then
        return nil
    end

    local pad_x = math.max(1, math.floor(best.w * PanelZoom.PAD_FRACTION + 0.5))
    local pad_y = math.max(1, math.floor(best.h * PanelZoom.PAD_FRACTION + 0.5))
    local x0 = clampInt(best.x - pad_x, 0, iw - 1)
    local y0 = clampInt(best.y - pad_y, 0, ih - 1)
    local x1 = clampInt(best.x + best.w + pad_x, x0 + 1, iw)
    local y1 = clampInt(best.y + best.h + pad_y, y0 + 1, ih)
    return {
        x = x0,
        y = y0,
        w = x1 - x0,
        h = y1 - y0,
    }
end

--- Bleed / borderless fallback: ~52% W x H local zoom centered around (px, py), clamped inside bounds.
function PanelZoom.fallbackBox(img_w, img_h, px, py)
    local iw = math.max(1, math.floor(tonumber(img_w) or 1))
    local ih = math.max(1, math.floor(tonumber(img_h) or 1))
    local fw = clampInt(math.floor(iw * PanelZoom.FALLBACK_FRACTION + 0.5), 1, iw)
    local fh = clampInt(math.floor(ih * PanelZoom.FALLBACK_FRACTION + 0.5), 1, ih)
    local cx = tonumber(px) or (iw * 0.5)
    local cy = tonumber(py) or (ih * 0.5)
    local fx = clampInt(math.floor(cx - fw * 0.5 + 0.5), 0, math.max(0, iw - fw))
    local fy = clampInt(math.floor(cy - fh * 0.5 + 0.5), 0, math.max(0, ih - fh))
    return { x = fx, y = fy, w = fw, h = fh }
end

--- Return true only when rotating a wide/tall panel 90 degrees yields >= ROTATE_GAIN_MIN (1.15x) scale gain.
function PanelZoom.shouldRotate(panel_w, panel_h, screen_w, screen_h, viewer_rotated, auto_rotate)
    if auto_rotate == false or viewer_rotated == true then
        return false
    end
    local pw = tonumber(panel_w) or 0
    local ph = tonumber(panel_h) or 0
    local sw = tonumber(screen_w) or 0
    local sh = tonumber(screen_h) or 0
    if pw <= 0 or ph <= 0 or sw <= 0 or sh <= 0 then
        return false
    end
    local scale_normal = math.min(sw / pw, sh / ph)
    local scale_rot = math.min(sw / ph, sh / pw)
    if scale_normal <= 0 then
        return false
    end
    return (scale_rot / scale_normal) >= PanelZoom.ROTATE_GAIN_MIN
end

--- Map screen coordinates (sx, sy) into decoded BlitBuffer coordinates; returns nil when outside layout_rect.
function PanelZoom.screenToBufferPos(layout_rect, sx, sy, buf_w, buf_h)
    if type(layout_rect) ~= "table" then
        return nil, nil
    end
    local rx = tonumber(layout_rect.x)
    local ry = tonumber(layout_rect.y)
    local rw = tonumber(layout_rect.w)
    local rh = tonumber(layout_rect.h)
    local px = tonumber(sx)
    local py = tonumber(sy)
    local bw = math.floor(tonumber(buf_w) or 0)
    local bh = math.floor(tonumber(buf_h) or 0)
    if not rx or not ry or not rw or not rh or not px or not py or rw <= 0 or rh <= 0 or bw <= 0 or bh <= 0 then
        return nil, nil
    end
    if px < rx or px >= (rx + rw) or py < ry or py >= (ry + rh) then
        return nil, nil
    end

    local src_x = tonumber(layout_rect.sx) or 0
    local src_y = tonumber(layout_rect.sy) or 0
    local bx, by
    if layout_rect.sx ~= nil or layout_rect.sy ~= nil then
        bx = clampInt(math.floor(src_x + (px - rx)), 0, bw - 1)
        by = clampInt(math.floor(src_y + (py - ry)), 0, bh - 1)
    else
        bx = clampInt(math.floor((px - rx) * bw / rw), 0, bw - 1)
        by = clampInt(math.floor((py - ry) * bh / rh), 0, bh - 1)
    end
    return bx, by
end

-- ============================================================================
-- Main Detection Entrypoint (With Per-Page Candidate Caching)
-- ============================================================================

--- Detect the comic panel enclosing (px, py) on decoded BlitBuffer `bb`.
--- Caches candidate bright/dark box lists on `opts.cache_host` keyed by (w, h) so
--- repeated taps on the same page reuse extracted boxes without re-running CC.
-- @tparam BlitBuffer|table bb
-- @tparam number|nil px buffer x coordinate (defaults to center)
-- @tparam number|nil py buffer y coordinate (defaults to center)
-- @tparam table|nil opts { cache_host, force_lua_backend, has_bgr }
-- @treturn table|nil rect { x, y, w, h }
-- @treturn string mode "panel_bright"|"panel_dark"|"fallback"|"invalid"
-- @treturn table|nil info { backend, cache_hit, stats }
function PanelZoom.detectPanel(bb, px, py, opts)
    local info = inspectBlitbuffer(bb)
    if not info then
        return nil, "invalid", nil
    end

    local o = type(opts) == "table" and opts or {}
    local bw, bh = info.w, info.h
    local cx = clampInt(px ~= nil and px or (bw * 0.5), 0, bw - 1)
    local cy = clampInt(py ~= nil and py or (bh * 0.5), 0, bh - 1)
    local force_lua = (o.force_lua_backend == true)

    local cache_host = type(o.cache_host) == "table" and o.cache_host or nil
    local cached = cache_host and cache_host._panel_zoom_cache or nil
    local cache_hit = (type(cached) == "table"
        and cached.w == bw
        and cached.h == bh
        and cached.force_lua == force_lua)

    if not cache_hit then
        local gray_buf, is_malloc, dw, dh, hist = downsampleToGray(bb, info, o.has_bgr == true)
        if gray_buf == nil then
            -- Minimal mock Blitbuffer without raw pixel access: gracefully use fallbackBox.
            cached = {
                w = bw,
                h = bh,
                force_lua = force_lua,
                backend = "none",
                low_contrast = true,
                bright = nil,
                dark = nil,
                stats = { p05 = 0, p95 = 255, dark_ratio = 0.0 },
            }
        else
            local p05, p95, dark_ratio, p005 = PanelZoom.histogramStats(hist, dw * dh)
            local contrast = p95 - p05
            local sparse_contrast = p95 - (p005 or p05)
            local backend = "none"
            local bright_candidates = nil
            local dark_candidates = nil

            local bright_thresh = nil
            if p95 >= PanelZoom.BRIGHT_PASS_MIN_P95 then
                if contrast >= PanelZoom.MIN_CONTRAST then
                    bright_thresh = clampInt(math.max(p05 + 25, p95 - PanelZoom.BRIGHT_GAP), 1, 255)
                elseif sparse_contrast >= PanelZoom.MIN_CONTRAST then
                    -- Clean white manga pages with thin/sparse black frames (< 5% ink) still have
                    -- high p95 - p005 contrast; clamp strictly below p95 so white gutters stay background.
                    bright_thresh = clampInt(
                        math.max((p005 or 0) + 25, p95 - PanelZoom.BRIGHT_GAP), 1, math.max(1, p95 - 1)
                    )
                end
            end

            local dark_thresh = nil
            if p05 <= PanelZoom.DARK_PASS_MAX_P05
                and contrast >= PanelZoom.DARK_PASS_MIN_CONTRAST
                and dark_ratio >= PanelZoom.DARK_PASS_MIN_RATIO then
                dark_thresh = clampInt(math.min(p95 - 25, p05 + PanelZoom.DARK_GAP), 0, 254)
            end

            local low_contrast = (bright_thresh == nil and dark_thresh == nil)

            local ok_cc = pcall(function()
                if low_contrast then
                    return
                end

                local raw_bright, raw_dark = nil, nil
                local used_lept = false
                if not force_lua then
                    local lept = ensureLeptonica()
                    if lept ~= nil then
                        local ok_l, lb, ld = extractPassesLeptonica(
                            lept, gray_buf, dw, dh, bright_thresh, dark_thresh
                        )
                        if ok_l then
                            raw_bright = lb
                            raw_dark = ld
                            used_lept = true
                            backend = "liblept"
                        end
                    end
                end
                if not used_lept then
                    backend = "lua"
                    if bright_thresh ~= nil then
                        raw_bright = PanelZoom.extractBoxesLua(gray_buf, dw, dh, bright_thresh, false)
                    end
                    if dark_thresh ~= nil then
                        raw_dark = PanelZoom.extractBoxesLua(gray_buf, dw, dh, dark_thresh, true)
                    end
                end

                if type(raw_bright) == "table" then
                    bright_candidates = scaleAndFilterCandidates(raw_bright, dw, dh, bw, bh)
                end
                if type(raw_dark) == "table" then
                    dark_candidates = scaleAndFilterCandidates(raw_dark, dw, dh, bw, bh)
                end
            end)

            -- Unconditionally free C scratch buffer on normal and error paths (INVARIANT §1.1).
            freeGrayScratch(gray_buf, is_malloc)

            if not ok_cc then
                low_contrast = true
            end
            cached = {
                w = bw,
                h = bh,
                force_lua = force_lua,
                backend = backend,
                low_contrast = low_contrast,
                bright = bright_candidates,
                dark = dark_candidates,
                stats = { p05 = p05, p95 = p95, dark_ratio = dark_ratio },
            }
        end

        if cache_host then
            cache_host._panel_zoom_cache = cached
        end
    end

    local meta_info = {
        backend = cached.backend,
        cache_hit = cache_hit,
        stats = cached.stats,
    }

    if not cached.low_contrast then
        local bright_hit = cached.bright and PanelZoom.selectBox(cached.bright, bw, bh, cx, cy) or nil
        local dark_hit = cached.dark and PanelZoom.selectBox(cached.dark, bw, bh, cx, cy) or nil
        if bright_hit and dark_hit then
            -- When both passes produce a valid enclosing box (e.g. a dark figure inside a bright
            -- panel on a dark-gutter page, or a white interior inside a black frame on a bright
            -- page), the larger enclosing box is the true panel boundary.
            if (dark_hit.w * dark_hit.h) > (bright_hit.w * bright_hit.h) then
                return dark_hit, "panel_dark", meta_info
            end
            return bright_hit, "panel_bright", meta_info
        elseif bright_hit then
            return bright_hit, "panel_bright", meta_info
        elseif dark_hit then
            return dark_hit, "panel_dark", meta_info
        end
    end

    return PanelZoom.fallbackBox(bw, bh, cx, cy), "fallback", meta_info
end

return PanelZoom
