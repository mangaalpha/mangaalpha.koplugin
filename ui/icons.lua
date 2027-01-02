--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Zero-white-box TYPE_BB8 SVG icon stamp engine for e-ink shells and readers
(UD-05, UD-06, INVARIANT §1.1, §1.6):
- Renders KOReader mdlight SVGs via RenderImage:renderSVGImageFile into
  TYPE_BBRGB32, blends each pixel's alpha channel onto the exact target
  (fg_gray, bg_gray) into a lightweight TYPE_BB8 stamp, and immediately frees
  the intermediate RGB32 buffer on every normal and error path;
- Provides 2x supersampled pure-Lua vector fallback stamps for icons without an
  SVG asset or in offline busted environments;
- Enforces bounded LRU caching (<= 48 stamps, < 30 KiB at 24x24) with explicit
  Blitbuffer :free() on eviction and Icons.freeAll() on teardown.
--]]--

-- INVARIANT(§1.1, §1.6)

local existing_icons = (type(package.loaded["ui.icons"]) == "table" and package.loaded["ui.icons"])
    or (type(package.loaded["ui/icons"]) == "table" and package.loaded["ui/icons"])
    or nil
if type(existing_icons) == "table" then
    package.loaded["ui.icons"] = existing_icons
    package.loaded["ui/icons"] = existing_icons
    return existing_icons
end

local Icons = {}

Icons.MAX_CACHE_ENTRIES = 48

Icons.SVG_MAP = {
    home = "home.svg",
    library = "appbar.filebrowser.svg",
    collections = "star.empty.svg",
    collections_active = "star.full.svg",
    readlists = "bookmark.svg",
    history = false, -- 2x supersampled vector clock stamp
    settings = "appbar.settings.svg",
    search = "appbar.search.svg",
    frontlight = false, -- 2x supersampled vector sun stamp
    offline = false, -- 2x supersampled vector download stamp
    download = false, -- 2x supersampled vector download stamp
    reader_mode = "appbar.pageview.svg",
    rotate = "appbar.rotation.svg",
    crop = "appbar.crop.svg",
    zoom = "zoom.manual.svg",
    contrast = "appbar.contrast.svg",
    star_empty = "star.empty.svg",
    star_full = "star.full.svg",
    check = "check.svg",
    close = "close.svg",
}

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, mod_name:gsub("/", "."))
        if ok_dot then
            return mod_dot
        end
    end
    return nil
end

local function indexField(obj, key)
    return obj[key]
end

local function getMethod(obj, key)
    if not obj then
        return nil
    end
    local t = type(obj)
    if t == "table" then
        local fn = obj[key]
        return type(fn) == "function" and fn or nil
    end
    if t == "cdata" or t == "userdata" then
        local ok, fn = pcall(indexField, obj, key)
        if ok and type(fn) == "function" then
            return fn
        end
    end
    return nil
end

local function safeFree(obj)
    local fn = getMethod(obj, "free")
    if fn then
        pcall(fn, obj)
    end
end

local function clampByte(val)
    local n = math.floor((tonumber(val) or 0) + 0.5)
    if n < 0 then
        return 0
    end
    if n > 255 then
        return 255
    end
    return n
end

local function blendGray(fg_gray, bg_gray, alpha)
    return math.floor((bg_gray * (255 - alpha) + fg_gray * alpha + 127) / 255)
end

-- Convert Blitbuffer Color*, hex string ("#RRGGBB"/"#VV"), or 0..255 byte to 8-bit grayscale.
function Icons.toGrayByte(color, default_gray)
    local fallback = clampByte(default_gray ~= nil and default_gray or 0)
    if not color then
        return fallback
    end
    local t = type(color)
    if t == "number" then
        return clampByte(color)
    end
    if t == "string" then
        local hex = color:gsub("^#", "")
        if #hex == 6 then
            local r = tonumber(hex:sub(1, 2), 16)
            local g = tonumber(hex:sub(3, 4), 16)
            local b = tonumber(hex:sub(5, 6), 16)
            if r and g and b then
                return clampByte(0.299 * r + 0.587 * g + 0.114 * b)
            end
        elseif #hex == 2 then
            local v = tonumber(hex, 16)
            if v then
                return clampByte(v)
            end
        end
        return fallback
    end
    if t == "cdata" or t == "userdata" or t == "table" then
        local get_c8 = getMethod(color, "getColor8")
        if get_c8 then
            local ok_c8, c8 = pcall(get_c8, color)
            if ok_c8 and type(c8) ~= "nil" then
                local ok_a, a_val = pcall(indexField, c8, "a")
                if ok_a and type(a_val) == "number" then
                    return clampByte(a_val)
                end
            end
        end
        if t == "table" then
            if type(color.gray) == "number" then
                return clampByte(color.gray)
            end
            if type(color.a) == "number" then
                return clampByte(color.a)
            end
            if type(color.r) == "number" and type(color.g) == "number" and type(color.b) == "number" then
                return clampByte(0.299 * color.r + 0.587 * color.g + 0.114 * color.b)
            end
        else
            -- Raw Color8 cdata has .a; ColorRGB32 has r/g/b/alpha (never read .a on ColorRGB32).
            local ok_r, r_val = pcall(indexField, color, "r")
            if ok_r and type(r_val) == "number" then
                local ok_g, g_val = pcall(indexField, color, "g")
                local ok_b, b_val = pcall(indexField, color, "b")
                if ok_g and ok_b and type(g_val) == "number" and type(b_val) == "number" then
                    return clampByte(0.299 * r_val + 0.587 * g_val + 0.114 * b_val)
                end
            else
                local ok_a, a_val = pcall(indexField, color, "a")
                if ok_a and type(a_val) == "number" then
                    return clampByte(a_val)
                end
            end
        end
    end
    return fallback
end

-- Extract alpha byte safely from ColorRGB32 (uses :getAlpha() or .alpha, NEVER .a).
local function extractPixelAlpha(pixel)
    if not pixel then
        return 0
    end
    if type(pixel) == "number" then
        return clampByte(pixel)
    end
    local get_alpha = getMethod(pixel, "getAlpha")
    if get_alpha then
        local ok, a = pcall(get_alpha, pixel)
        if ok and type(a) == "number" then
            return clampByte(a)
        end
    end
    local ok_f, a_val = pcall(indexField, pixel, "alpha")
    if ok_f and type(a_val) == "number" then
        return clampByte(a_val)
    end
    return 0
end

-- ============================================================================
-- Offline-Safe Pure-Lua TYPE_BB8 Stamp Buffer Fallback
-- ============================================================================

local MockBB8 = {}
MockBB8.__index = MockBB8

function MockBB8.new(w, h)
    local bw = math.max(1, math.floor(w or 1))
    local bh = math.max(1, math.floor(h or 1))
    local pixels = {}
    for i = 1, bw * bh do
        pixels[i] = 255
    end
    return setmetatable({
        _is_mock_bb8 = true,
        w = bw,
        h = bh,
        bb_type = 1, -- matches Blitbuffer.TYPE_BB8
        pixels = pixels,
        freed = false,
    }, MockBB8)
end

function MockBB8:getWidth()
    return self.w
end

function MockBB8:getHeight()
    return self.h
end

function MockBB8:getPixel(x, y)
    local px = math.floor(x or 0)
    local py = math.floor(y or 0)
    if px < 0 or py < 0 or px >= self.w or py >= self.h then
        return { a = 0, getColor8 = function() return { a = 0 } end }
    end
    local val = self.pixels[py * self.w + px + 1] or 0
    return {
        a = val,
        getColor8 = function()
            return { a = val }
        end,
    }
end

function MockBB8:setPixel(x, y, color)
    local px = math.floor(x or 0)
    local py = math.floor(y or 0)
    if px < 0 or py < 0 or px >= self.w or py >= self.h then
        return
    end
    self.pixels[py * self.w + px + 1] = Icons.toGrayByte(color, 0)
end

function MockBB8:free()
    self.freed = true
    self.pixels = {}
end

local function createBB8Buffer(w, h, Blitbuffer)
    if type(Blitbuffer) == "table" and type(Blitbuffer.new) == "function"
        and type(Blitbuffer.TYPE_BB8) == "number" then
        local ok, bb = pcall(Blitbuffer.new, w, h, Blitbuffer.TYPE_BB8)
        if ok and bb then
            return bb, Blitbuffer.Color8
        end
    end
    return MockBB8.new(w, h), nil
end

-- ============================================================================
-- SVG Path Discovery & Alpha-Blended TYPE_BB8 Rasterizer
-- ============================================================================

local function fileExists(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local lfs = safeRequire("libs/libkoreader-lfs") or safeRequire("lfs")
    if type(lfs) == "table" and type(lfs.attributes) == "function" then
        local ok, mode = pcall(lfs.attributes, path, "mode")
        if ok and mode == "file" then
            return true
        end
    end
    local fh = io.open(path, "rb")
    if fh then
        fh:close()
        return true
    end
    return false
end

function Icons.resolveSvgPath(icon_id, opts)
    local mapped = Icons.SVG_MAP[icon_id]
    if type(mapped) ~= "string" or mapped == "" then
        return nil
    end
    local dirs = {}
    if type(opts) == "table" and type(opts.search_dirs) == "table" then
        for i = 1, #opts.search_dirs do
            dirs[#dirs + 1] = opts.search_dirs[i]
        end
    end
    local DataStorage = safeRequire("datastorage")
    if type(DataStorage) == "table" and type(DataStorage.getDataDir) == "function" then
        local ok_d, d = pcall(DataStorage.getDataDir, DataStorage)
        if ok_d and type(d) == "string" and d ~= "" then
            dirs[#dirs + 1] = d .. "/icons"
        end
    end
    dirs[#dirs + 1] = "resources/icons/mdlight"
    dirs[#dirs + 1] = "resources/icons"
    dirs[#dirs + 1] = "resources"
    for i = 1, #dirs do
        local candidate = dirs[i] .. "/" .. mapped
        if fileExists(candidate) then
            return candidate
        end
    end
    return nil
end

-- Render SVG -> TYPE_BBRGB32 -> alpha-blend into TYPE_BB8 -> immediately free RGB32.
local function renderSvgToBB8(svg_path, size, fg_gray, bg_gray, opts)
    local RenderImage = (type(opts) == "table" and opts.render_image) or safeRequire("ui/renderimage")
    local render_fn = getMethod(RenderImage, "renderSVGImageFile")
    if not render_fn then
        return nil
    end
    local ok_svg, src_bb = pcall(render_fn, RenderImage, svg_path, size, size)
    if not ok_svg or not src_bb then
        return nil
    end

    local Blitbuffer = (type(opts) == "table" and opts.blitbuffer ~= nil)
        and (opts.blitbuffer or nil) or safeRequire("ffi/blitbuffer")
    local dst_bb = nil
    local ok_blend = pcall(function()
        local get_w = getMethod(src_bb, "getWidth")
        local get_h = getMethod(src_bb, "getHeight")
        local get_px = getMethod(src_bb, "getPixel")
        assert(get_w and get_h and get_px, "src_bb missing pixel accessors")
        local sw = math.max(1, math.floor(tonumber(get_w(src_bb)) or size))
        local sh = math.max(1, math.floor(tonumber(get_h(src_bb)) or size))

        local color8_ctor
        dst_bb, color8_ctor = createBB8Buffer(sw, sh, Blitbuffer)
        local set_px = getMethod(dst_bb, "setPixel")
        assert(set_px, "dst_bb missing setPixel")

        for py = 0, sh - 1 do
            for px = 0, sw - 1 do
                local alpha = extractPixelAlpha(get_px(src_bb, px, py))
                local out = blendGray(fg_gray, bg_gray, alpha)
                set_px(dst_bb, px, py, color8_ctor and color8_ctor(out) or out)
            end
        end
    end)

    -- Always free temporary RGB32 Blitbuffer immediately on both normal and error paths (§1.1).
    safeFree(src_bb)
    if not ok_blend then
        safeFree(dst_bb)
        return nil
    end
    return dst_bb
end

-- ============================================================================
-- 2x Supersampled Pure-Lua Vector Fallback Stamps (0 White-Box Halo)
-- ============================================================================

local function distToSeg(px, py, x1, y1, x2, y2)
    local vx, vy = x2 - x1, y2 - y1
    local len2 = vx * vx + vy * vy
    if len2 <= 1e-9 then
        local dx, dy = px - x1, py - y1
        return math.sqrt(dx * dx + dy * dy)
    end
    local t = ((px - x1) * vx + (py - y1) * vy) / len2
    if t < 0 then
        t = 0
    elseif t > 1 then
        t = 1
    end
    local dx = px - (x1 + t * vx)
    local dy = py - (y1 + t * vy)
    return math.sqrt(dx * dx + dy * dy)
end

local function inRing(u, v, cx, cy, r_in, r_out)
    local dx, dy = u - cx, v - cy
    local d = math.sqrt(dx * dx + dy * dy)
    return d >= r_in and d <= r_out
end

local function inRect(u, v, x1, y1, x2, y2)
    return u >= x1 and u <= x2 and v >= y1 and v <= y2
end

local function inRectBorder(u, v, x1, y1, x2, y2, t)
    return inRect(u, v, x1, y1, x2, y2) and not inRect(u, v, x1 + t, y1 + t, x2 - t, y2 - t)
end

local function inStar5(u, v, cx, cy, r_outer, r_inner)
    local dx, dy = u - cx, v - cy
    local r = math.sqrt(dx * dx + dy * dy)
    if r > r_outer then
        return false
    end
    if r <= r_inner then
        return true
    end
    local ang = math.atan2(dy, dx) + math.pi / 2
    local sector = (ang % (2 * math.pi / 5))
    local half = math.pi / 5
    local rel = math.abs(sector - half)
    local k = rel / half -- 0 at valley, 1 at tip
    local edge_r = r_inner + (r_outer - r_inner) * k
    return r <= edge_r
end

local VECTOR_SHAPES = {
    history = function(u, v)
        if inRing(u, v, 0.5, 0.5, 0.31, 0.42) then
            return true
        end
        if distToSeg(u, v, 0.5, 0.5, 0.5, 0.27) <= 0.045 then
            return true
        end
        if distToSeg(u, v, 0.5, 0.5, 0.67, 0.59) <= 0.045 then
            return true
        end
        return inRing(u, v, 0.5, 0.5, 0, 0.06)
    end,
    frontlight = function(u, v)
        if inRing(u, v, 0.5, 0.5, 0, 0.19) then
            return true
        end
        for i = 0, 7 do
            local ang = i * math.pi / 4
            local c, s = math.cos(ang), math.sin(ang)
            if distToSeg(u, v, 0.5 + c * 0.28, 0.5 + s * 0.28, 0.5 + c * 0.43, 0.5 + s * 0.43) <= 0.042 then
                return true
            end
        end
        return false
    end,
    download = function(u, v)
        if distToSeg(u, v, 0.5, 0.16, 0.5, 0.64) <= 0.05 then
            return true
        end
        if distToSeg(u, v, 0.30, 0.48, 0.5, 0.68) <= 0.05 then
            return true
        end
        if distToSeg(u, v, 0.70, 0.48, 0.5, 0.68) <= 0.05 then
            return true
        end
        if distToSeg(u, v, 0.18, 0.82, 0.82, 0.82) <= 0.05 then
            return true
        end
        return distToSeg(u, v, 0.18, 0.68, 0.18, 0.82) <= 0.045
            or distToSeg(u, v, 0.82, 0.68, 0.82, 0.82) <= 0.045
    end,
    search = function(u, v)
        if inRing(u, v, 0.43, 0.43, 0.19, 0.29) then
            return true
        end
        return distToSeg(u, v, 0.62, 0.62, 0.84, 0.84) <= 0.055
    end,
    home = function(u, v)
        local roof = distToSeg(u, v, 0.14, 0.48, 0.5, 0.16) <= 0.05
            or distToSeg(u, v, 0.5, 0.16, 0.86, 0.48) <= 0.05
        if roof then
            return true
        end
        local walls = distToSeg(u, v, 0.24, 0.44, 0.24, 0.84) <= 0.048
            or distToSeg(u, v, 0.76, 0.44, 0.76, 0.84) <= 0.048
            or distToSeg(u, v, 0.24, 0.84, 0.76, 0.84) <= 0.048
        if walls then
            return true
        end
        return inRectBorder(u, v, 0.41, 0.58, 0.59, 0.84, 0.045)
    end,
    library = function(u, v)
        return inRectBorder(u, v, 0.14, 0.18, 0.34, 0.82, 0.05)
            or inRectBorder(u, v, 0.40, 0.18, 0.60, 0.82, 0.05)
            or inRectBorder(u, v, 0.66, 0.24, 0.86, 0.82, 0.05)
    end,
    collections = function(u, v)
        return inStar5(u, v, 0.5, 0.52, 0.40, 0.17) and not inStar5(u, v, 0.5, 0.52, 0.29, 0.11)
    end,
    collections_active = function(u, v)
        return inStar5(u, v, 0.5, 0.52, 0.40, 0.17)
    end,
    readlists = function(u, v)
        return distToSeg(u, v, 0.26, 0.16, 0.74, 0.16) <= 0.048
            or distToSeg(u, v, 0.26, 0.16, 0.26, 0.84) <= 0.048
            or distToSeg(u, v, 0.74, 0.16, 0.74, 0.84) <= 0.048
            or distToSeg(u, v, 0.26, 0.84, 0.50, 0.64) <= 0.048
            or distToSeg(u, v, 0.74, 0.84, 0.50, 0.64) <= 0.048
    end,
    settings = function(u, v)
        if inRing(u, v, 0.5, 0.5, 0.16, 0.28) then
            return true
        end
        for i = 0, 7 do
            local ang = i * math.pi / 4
            local c, s = math.cos(ang), math.sin(ang)
            if distToSeg(u, v, 0.5 + c * 0.25, 0.5 + s * 0.25, 0.5 + c * 0.41, 0.5 + s * 0.41) <= 0.055 then
                return true
            end
        end
        return false
    end,
    reader_mode = function(u, v)
        return inRectBorder(u, v, 0.14, 0.20, 0.50, 0.80, 0.05)
            or inRectBorder(u, v, 0.50, 0.20, 0.86, 0.80, 0.05)
    end,
    rotate = function(u, v)
        local dx, dy = u - 0.5, v - 0.5
        local ang = math.atan2(dy, dx)
        if inRing(u, v, 0.5, 0.5, 0.25, 0.36) and not (ang > -0.7 and ang < 0.2) then
            return true
        end
        return distToSeg(u, v, 0.76, 0.26, 0.82, 0.42) <= 0.048
            or distToSeg(u, v, 0.62, 0.38, 0.82, 0.42) <= 0.048
    end,
    crop = function(u, v)
        return distToSeg(u, v, 0.26, 0.14, 0.26, 0.74) <= 0.048
            or distToSeg(u, v, 0.26, 0.74, 0.86, 0.74) <= 0.048
            or distToSeg(u, v, 0.14, 0.26, 0.74, 0.26) <= 0.048
            or distToSeg(u, v, 0.74, 0.26, 0.74, 0.86) <= 0.048
    end,
    zoom = function(u, v)
        if inRing(u, v, 0.43, 0.43, 0.20, 0.29) then
            return true
        end
        if distToSeg(u, v, 0.62, 0.62, 0.84, 0.84) <= 0.055 then
            return true
        end
        return distToSeg(u, v, 0.34, 0.43, 0.52, 0.43) <= 0.04
            or distToSeg(u, v, 0.43, 0.34, 0.43, 0.52) <= 0.04
    end,
    contrast = function(u, v)
        if inRing(u, v, 0.5, 0.5, 0.30, 0.40) then
            return true
        end
        return inRing(u, v, 0.5, 0.5, 0, 0.31) and u >= 0.5
    end,
    check = function(u, v)
        return distToSeg(u, v, 0.18, 0.54, 0.42, 0.76) <= 0.055
            or distToSeg(u, v, 0.42, 0.76, 0.82, 0.26) <= 0.055
    end,
    close = function(u, v)
        return distToSeg(u, v, 0.22, 0.22, 0.78, 0.78) <= 0.055
            or distToSeg(u, v, 0.78, 0.22, 0.22, 0.78) <= 0.055
    end,
}

VECTOR_SHAPES.offline = VECTOR_SHAPES.download
VECTOR_SHAPES.star_empty = VECTOR_SHAPES.collections
VECTOR_SHAPES.star_full = VECTOR_SHAPES.collections_active

local function defaultShape(u, v)
    return inRectBorder(u, v, 0.18, 0.18, 0.82, 0.82, 0.06) or inRing(u, v, 0.5, 0.5, 0, 0.10)
end

local function renderVectorToBB8(icon_id, size, fg_gray, bg_gray, opts)
    local Blitbuffer = (type(opts) == "table" and opts.blitbuffer ~= nil)
        and (opts.blitbuffer or nil) or safeRequire("ffi/blitbuffer")
    local sz = math.max(8, math.floor(tonumber(size) or 24))
    local dst_bb, color8_ctor = createBB8Buffer(sz, sz, Blitbuffer)
    local set_px = getMethod(dst_bb, "setPixel")
    if not set_px then
        safeFree(dst_bb)
        return nil
    end

    local shape_fn = VECTOR_SHAPES[icon_id] or defaultShape
    local inv = 1.0 / sz
    local offsets = { 0.25, 0.75 }
    for py = 0, sz - 1 do
        for px = 0, sz - 1 do
            local hits = 0
            for oy = 1, 2 do
                local v = (py + offsets[oy]) * inv
                for ox = 1, 2 do
                    local u = (px + offsets[ox]) * inv
                    if shape_fn(u, v) then
                        hits = hits + 1
                    end
                end
            end
            local alpha = math.floor(hits * 255 / 4 + 0.5)
            local out = blendGray(fg_gray, bg_gray, alpha)
            set_px(dst_bb, px, py, color8_ctor and color8_ctor(out) or out)
        end
    end
    return dst_bb
end

-- ============================================================================
-- Bounded LRU Cache & Public Stamp / Paint API
-- ============================================================================

local _cache = {}
local _lru_order = {}
local _stats = {
    hits = 0,
    misses = 0,
    evictions = 0,
    freed = 0,
    svg_renders = 0,
    vector_renders = 0,
}

local function touchLru(key)
    for i = 1, #_lru_order do
        if _lru_order[i] == key then
            if i < #_lru_order then
                table.remove(_lru_order, i)
                _lru_order[#_lru_order + 1] = key
            end
            return
        end
    end
    _lru_order[#_lru_order + 1] = key
end

local function evictOldestIfNeeded()
    local limit = math.max(1, math.floor(tonumber(Icons.MAX_CACHE_ENTRIES) or 48))
    while #_lru_order >= limit do
        local oldest_key = table.remove(_lru_order, 1)
        local entry = _cache[oldest_key]
        _cache[oldest_key] = nil
        if type(entry) == "table" and type(entry.bb) ~= "nil" then
            safeFree(entry.bb)
            _stats.evictions = _stats.evictions + 1
            _stats.freed = _stats.freed + 1
        end
    end
end

function Icons.getStamp(icon_id, size, fg_color, bg_color, opts)
    local id = tostring(icon_id or "")
    local sz = math.max(8, math.floor(tonumber(size) or 24))
    local fg_gray = Icons.toGrayByte(fg_color, 0)
    local bg_gray = Icons.toGrayByte(bg_color, 255)
    local cache_key = string.format("%s|%d|%d|%d", id, sz, fg_gray, bg_gray)

    local use_cache = not (type(opts) == "table" and opts.no_cache == true)
    if use_cache then
        local cached = _cache[cache_key]
        if type(cached) == "table" and type(cached.bb) ~= "nil" then
            _stats.hits = _stats.hits + 1
            touchLru(cache_key)
            return cached.bb, cached.source
        end
    end

    _stats.misses = _stats.misses + 1
    local bb = nil
    local source = "vector"
    local svg_path = (type(opts) == "table" and opts.force_vector == true)
        and nil or Icons.resolveSvgPath(id, opts)
    if svg_path then
        bb = renderSvgToBB8(svg_path, sz, fg_gray, bg_gray, opts)
        if type(bb) ~= "nil" then
            source = "svg"
            _stats.svg_renders = _stats.svg_renders + 1
        end
    end
    if type(bb) == "nil" then
        bb = renderVectorToBB8(id, sz, fg_gray, bg_gray, opts)
        if type(bb) ~= "nil" then
            source = "vector"
            _stats.vector_renders = _stats.vector_renders + 1
        end
    end

    if use_cache and type(bb) ~= "nil" then
        evictOldestIfNeeded()
        _cache[cache_key] = {
            bb = bb,
            w = sz,
            h = sz,
            source = source,
        }
        _lru_order[#_lru_order + 1] = cache_key
    end
    return bb, source
end

function Icons.paint(bb, icon_id, x, y, size, fg_color, bg_color, opts)
    if not bb then
        return false
    end
    local sz = math.max(8, math.floor(tonumber(size) or 24))
    local stamp = Icons.getStamp(icon_id, sz, fg_color, bg_color, opts)
    if type(stamp) == "nil" then
        return false
    end
    local rx = math.floor(x or 0)
    local ry = math.floor(y or 0)

    local ok_paint = true
    if type(bb) == "table" and type(bb.paintIcon) == "function" then
        ok_paint = pcall(bb.paintIcon, bb, rx, ry, sz, tostring(icon_id or ""), fg_color, bg_color, stamp)
    end
    local blit_fn = getMethod(bb, "blitFrom")
    if blit_fn then
        local get_w = getMethod(stamp, "getWidth")
        local get_h = getMethod(stamp, "getHeight")
        local sw = get_w and math.floor(tonumber(get_w(stamp)) or sz) or sz
        local sh = get_h and math.floor(tonumber(get_h(stamp)) or sz) or sz
        pcall(blit_fn, bb, stamp, rx, ry, 0, 0, sw, sh)
    end
    if type(opts) == "table" and opts.no_cache == true then
        safeFree(stamp)
        _stats.freed = _stats.freed + 1
    end
    return ok_paint
end

-- Explicit full cache teardown (§1.1): frees every cached Blitbuffer immediately.
function Icons.freeAll()
    local released = 0
    for i = 1, #_lru_order do
        local key = _lru_order[i]
        local entry = _cache[key]
        _cache[key] = nil
        if type(entry) == "table" and type(entry.bb) ~= "nil" then
            safeFree(entry.bb)
            released = released + 1
            _stats.freed = _stats.freed + 1
        end
    end
    _lru_order = {}
    return released
end

Icons.clearCache = Icons.freeAll

function Icons.getStats()
    local approx_bytes = 0
    for i = 1, #_lru_order do
        local entry = _cache[_lru_order[i]]
        if type(entry) == "table" then
            approx_bytes = approx_bytes + (entry.w or 0) * (entry.h or 0)
        end
    end
    return {
        count = #_lru_order,
        max_entries = Icons.MAX_CACHE_ENTRIES,
        approx_bytes = approx_bytes,
        hits = _stats.hits,
        misses = _stats.misses,
        evictions = _stats.evictions,
        freed = _stats.freed,
        svg_renders = _stats.svg_renders,
        vector_renders = _stats.vector_renders,
    }
end

function Icons.resetStats()
    _stats.hits = 0
    _stats.misses = 0
    _stats.evictions = 0
    _stats.freed = 0
    _stats.svg_renders = 0
    _stats.vector_renders = 0
end

package.loaded["ui.icons"] = Icons
package.loaded["ui/icons"] = Icons

return Icons
