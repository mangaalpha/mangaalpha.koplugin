--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Dual-path flashless e-ink swipe governor & 24x32 spatial ghosting smart
full-refresh state machine (UD-01, UD-06, AT-10).
--]]--

-- INVARIANT(§1.6)

local EinkSwipeGovernor = {}
EinkSwipeGovernor.__index = EinkSwipeGovernor

-- Locked by docs/DECISIONS.md (AT-10): 24x32 ghosting model & non-MTK strip parameters.
EinkSwipeGovernor.GHOSTING_GRID_W = 24
EinkSwipeGovernor.GHOSTING_GRID_H = 32
EinkSwipeGovernor.GHOSTING_DECAY_GAMMA = 0.62
EinkSwipeGovernor.GHOSTING_DRIFT_EPSILON = 0.014
EinkSwipeGovernor.GHOSTING_MASKING_BETA = 9.0
EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD = 0.34
EinkSwipeGovernor.GHOSTING_GLOBAL_THRESHOLD = 0.14
EinkSwipeGovernor.GHOSTING_HARD_MAX_PAGES = 36
EinkSwipeGovernor.SWIPE_STRIPS_NON_MTK = 8
EinkSwipeGovernor.SWIPE_STRIP_INTERVAL_US = 24000

-- Swipe speed presets (step counts).
EinkSwipeGovernor.SWIPE_STEPS = {
    off = 0,
    fast = 6,
    standard = 12,
    slow = 20,
}

-- Supported full-refresh policies.
EinkSwipeGovernor.REFRESH_POLICIES = {
    "smart_ghosting",
    "every_1",
    "every_3",
    "every_5",
    "every_10",
    "follow_koreader",
}

local GRID_W = EinkSwipeGovernor.GHOSTING_GRID_W
local GRID_H = EinkSwipeGovernor.GHOSTING_GRID_H
local GRID_CELLS = GRID_W * GRID_H

-- Dark (<80/255) to bright (>200/255) transition thresholds for ghosting emphasis.
local DARK_LUMA_THRESHOLD = 80 / 255
local BRIGHT_LUMA_THRESHOLD = 200 / 255
local MILD_JUMP_WEIGHT = 0.25
local BORDER_SPATIAL_WEIGHT = 0.35
local INNER_SPATIAL_WEIGHT = 1.0

-- Precompute fixed 24x32 spatial weights (outer 1-cell border = 0.35, inner frame = 1.0).
local SPATIAL_WEIGHTS = {}
local SPATIAL_WEIGHT_SUM = 0
for gy = 1, GRID_H do
    local is_y_border = (gy == 1 or gy == GRID_H)
    for gx = 1, GRID_W do
        local idx = (gy - 1) * GRID_W + gx
        local w = (is_y_border or gx == 1 or gx == GRID_W) and BORDER_SPATIAL_WEIGHT or INNER_SPATIAL_WEIGHT
        SPATIAL_WEIGHTS[idx] = w
        SPATIAL_WEIGHT_SUM = SPATIAL_WEIGHT_SUM + w
    end
end

-- ============================================================================
-- Internal Helpers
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

local function indexField(obj, key)
    return obj[key]
end

local function getMethod(obj, key)
    if type(obj) == "nil" or obj == false then
        return nil
    end
    local t = type(obj)
    if t == "table" then
        local fn = obj[key]
        return type(fn) == "function" and fn or nil
    end
    if t == "userdata" or t == "cdata" then
        local ok, fn = pcall(indexField, obj, key)
        if ok and type(fn) == "function" then
            return fn
        end
    end
    return nil
end

local function clamp01(v)
    if v ~= v or v <= 0 then
        return 0
    end
    if v >= 1 then
        return 1
    end
    return v
end

local function makeRegionRect(x, y, w, h)
    local Geom = safeRequire("ui/geometry")
    if type(Geom) == "table" and type(Geom.new) == "function" then
        return Geom:new{ x = x, y = y, w = w, h = h }
    end
    return { x = x, y = y, w = w, h = h }
end

local function makeDefaultWhiteGrid()
    local grid = {}
    for i = 1, GRID_CELLS do
        grid[i] = 1.0
    end
    return grid
end

local function makeZeroGrid()
    local grid = {}
    for i = 1, GRID_CELLS do
        grid[i] = 0.0
    end
    return grid
end

local function copyGrid(src)
    local out = {}
    for i = 1, GRID_CELLS do
        out[i] = clamp01(tonumber(src[i]) or 0)
    end
    return out
end

-- Probe pixel extractor strategy once per Blitbuffer to avoid per-pixel pcall/closure overhead (<0.5ms).
local function probePixelExtractor(sample_px)
    local t = type(sample_px)
    if t == "number" then
        return "number"
    end
    if t == "table" or t == "cdata" then
        local ok_c8, c8 = pcall(function()
            return sample_px:getColor8()
        end)
        -- Use type() instead of ~= nil: KOReader FFI Color cdata __eq crashes when compared against nil.
        if ok_c8 and type(c8) ~= "nil" then
            local ok_a, a_val = pcall(function()
                return c8.a
            end)
            if ok_a and type(a_val) == "number" then
                return "color8"
            end
        end
        local ok_rgb, r, g, b = pcall(function()
            return sample_px.r, sample_px.g, sample_px.b
        end)
        if ok_rgb and type(r) == "number" and type(g) == "number" and type(b) == "number" then
            return "rgb"
        end
        local ok_a, a_val = pcall(function()
            return sample_px.a
        end)
        if ok_a and type(a_val) == "number" then
            return "alpha_luma"
        end
        local ok_v, v_val = pcall(function()
            return sample_px.v
        end)
        if ok_v and type(v_val) == "number" then
            return "val_v"
        end
        local ok_l, l_val = pcall(function()
            return sample_px.luma
        end)
        if ok_l and type(l_val) == "number" then
            return "val_luma"
        end
    end
    return "fallback"
end

-- ============================================================================
-- Alignment, Platform Path Detection, Grid Sampling & Strip Geometry
-- ============================================================================

--- Compute horizontal pixel alignment constraint (covers i.MX 8px and Kobo MTK 16px).
function EinkSwipeGovernor.computeAlignment(screen)
    local dither_align = (type(screen) == "table" and tonumber(screen.dither_alignment_constraint)) or 8
    local base_align = (type(screen) == "table" and tonumber(screen.alignment_constraint)) or 8
    local align = math.max(8, math.floor(dither_align), math.floor(base_align))
    if align < 8 then
        align = 8
    end
    return align
end

--- Detect optimal flashless swipe path for the active e-ink platform.
-- All Device:is*()/has*() queries MUST use colon + parentheses (uncalled methods are truthy).
-- Never use unofficial Kaleido waveform hacks (hasKaleidoWfm); color screens always take standard waveform path.
function EinkSwipeGovernor.detectSwipePath(device, screen)
    local has_device = (type(device) == "table")
    local has_screen = (type(screen) == "table")

    local is_color = has_device
        and type(device.hasColorScreen) == "function"
        and device:hasColorScreen() == true
    if is_color then
        return "standard"
    end

    local is_kindle = has_device
        and type(device.isKindle) == "function"
        and device:isKindle() == true
    local is_mtk = has_device
        and type(device.isMTK) == "function"
        and device:isMTK() == true

    if is_kindle and is_mtk and has_screen and type(screen._MTK_ToggleFastMode) == "function" then
        return "mtk_p2sw"
    end

    local is_android = has_device
        and type(device.isAndroid) == "function"
        and device:isAndroid() == true
    local is_pocketbook = has_device
        and type(device.isPocketBook) == "function"
        and device:isPocketBook() == true
    local is_sunxi = has_device
        and type(device.isSunxi) == "function"
        and device:isSunxi() == true
    local is_sdl = has_device
        and type(device.isSDL) == "function"
        and device:isSDL() == true

    if not is_android
        and not is_pocketbook
        and not is_sunxi
        and not is_sdl
        and has_screen
        and type(screen.refreshPartial) == "function" then
        return "mxcfb_strips"
    end

    return "standard"
end

--- Sample a 24x32 (768-cell) normalized luma grid [0.0..1.0] from a Blitbuffer or mock { w, h, getPixel }.
-- Supports both dot-call `EinkSwipeGovernor.sampleGrid24x32(bb)` and colon-call `gov:sampleGrid24x32(bb)`.
function EinkSwipeGovernor.sampleGrid24x32(bb, maybe_bb)
    if maybe_bb ~= nil and type(bb) == "table" and getmetatable(bb) == EinkSwipeGovernor then
        bb = maybe_bb
    end
    if type(bb) ~= "table" and type(bb) ~= "cdata" then
        return makeDefaultWhiteGrid()
    end

    local bw = 0
    local bh = 0
    local ok_dim = pcall(function()
        if type(bb.getWidth) == "function" then
            bw = tonumber(bb:getWidth()) or 0
        else
            bw = tonumber(bb.w or bb.width) or 0
        end
        if type(bb.getHeight) == "function" then
            bh = tonumber(bb:getHeight()) or 0
        else
            bh = tonumber(bb.h or bb.height) or 0
        end
    end)
    if not ok_dim or bw <= 0 or bh <= 0 then
        return makeDefaultWhiteGrid()
    end

    local ok_gp, get_pixel = pcall(function()
        return bb.getPixel
    end)
    if not ok_gp or type(get_pixel) ~= "function" then
        return makeDefaultWhiteGrid()
    end

    -- Precompute center sample coordinates for each column and row.
    local xs = {}
    for gx = 1, GRID_W do
        local sx = math.floor(((gx - 0.5) * bw) / GRID_W)
        if sx < 0 then
            sx = 0
        elseif sx >= bw then
            sx = bw - 1
        end
        xs[gx] = sx
    end
    local ys = {}
    for gy = 1, GRID_H do
        local sy = math.floor(((gy - 0.5) * bh) / GRID_H)
        if sy < 0 then
            sy = 0
        elseif sy >= bh then
            sy = bh - 1
        end
        ys[gy] = sy
    end

    -- Detect calling convention (bb:getPixel(x, y) vs bb.getPixel(x, y)) and pixel format once.
    -- Use type() ~= "nil" because KOReader FFI Color cdata __eq crashes when compared to nil.
    local use_method = true
    local ok_first, first_px = pcall(get_pixel, bb, xs[1], ys[1])
    if (not ok_first) or type(first_px) == "nil" then
        local ok_plain, plain_px = pcall(get_pixel, xs[1], ys[1])
        if ok_plain and type(plain_px) ~= "nil" then
            use_method = false
            first_px = plain_px
        else
            return makeDefaultWhiteGrid()
        end
    end

    local kind = probePixelExtractor(first_px)
    local grid = {}
    local max_numeric = 0
    local force_u8 = false
    if type(bb) == "table" and (bb.pixel_scale == 255 or bb.is_u8 == true) then
        force_u8 = true
    end

    local idx = 0
    for gy = 1, GRID_H do
        local sy = ys[gy]
        for gx = 1, GRID_W do
            idx = idx + 1
            local px
            if idx == 1 then
                px = first_px
            elseif use_method then
                px = get_pixel(bb, xs[gx], sy)
            else
                px = get_pixel(xs[gx], sy)
            end

            if kind == "number" then
                local v = tonumber(px) or 0
                if v > max_numeric then
                    max_numeric = v
                end
                grid[idx] = v
            elseif kind == "color8" then
                local c8 = px:getColor8()
                grid[idx] = clamp01((c8.a or 0) / 255)
            elseif kind == "rgb" then
                local r = px.r or 0
                local g = px.g or 0
                local b = px.b or 0
                local luma = 0.299 * r + 0.587 * g + 0.114 * b
                if r > 1 or g > 1 or b > 1 or luma > 1 then
                    luma = luma / 255
                end
                grid[idx] = clamp01(luma)
            elseif kind == "alpha_luma" then
                local a_val = px.a or 0
                if a_val > max_numeric then
                    max_numeric = a_val
                end
                grid[idx] = a_val
            elseif kind == "val_v" then
                local v_val = px.v or 0
                if v_val > max_numeric then
                    max_numeric = v_val
                end
                grid[idx] = v_val
            elseif kind == "val_luma" then
                local l_val = px.luma or 0
                if l_val > max_numeric then
                    max_numeric = l_val
                end
                grid[idx] = l_val
            else
                grid[idx] = 1.0
            end
        end
    end

    -- Normalize numeric/u8 channels cleanly to [0.0..1.0].
    if kind == "number" or kind == "alpha_luma" or kind == "val_v" or kind == "val_luma" then
        local div = (force_u8 or max_numeric > 1.0) and 255.0 or 1.0
        for i = 1, GRID_CELLS do
            grid[i] = clamp01(grid[i] / div)
        end
    end

    return grid
end

local function buildAlignedStrips(screen_w, screen_h, direction, align, strip_count)
    local sw = math.floor(tonumber(screen_w) or 0)
    local sh = math.floor(tonumber(screen_h) or 0)
    if sw <= 0 or sh <= 0 then
        return {}
    end

    local step_align = math.max(8, math.floor(tonumber(align) or 8))
    local count = math.max(1, math.floor(tonumber(strip_count) or 1))
    local total_units = math.floor(sw / step_align)

    local strips = {}
    if total_units <= 0 then
        strips[1] = { x = 0, y = 0, w = sw, h = sh }
        return strips
    end

    local actual_count = math.min(count, total_units)
    for i = 1, actual_count do
        local start_u = math.floor(((i - 1) * total_units) / actual_count)
        local end_u = math.floor((i * total_units) / actual_count)
        local x = start_u * step_align
        local w
        if i == actual_count then
            w = sw - x
        else
            w = (end_u - start_u) * step_align
        end
        if w > 0 then
            strips[#strips + 1] = {
                x = x,
                y = 0,
                w = w,
                h = sh,
            }
        end
    end

    if direction == "rtl" then
        local rev = {}
        for i = #strips, 1, -1 do
            rev[#rev + 1] = strips[i]
        end
        return rev
    end
    return strips
end

--- Compute <= SWIPE_STRIPS_NON_MTK (8) alignment-safe non-MTK strips covering 100% of screen width.
function EinkSwipeGovernor.computeNonMtkStrips(screen_w, screen_h, direction, align, strip_count)
    local req_count = math.floor(tonumber(strip_count) or EinkSwipeGovernor.SWIPE_STRIPS_NON_MTK)
    local clamped_count = math.min(EinkSwipeGovernor.SWIPE_STRIPS_NON_MTK, math.max(1, req_count))
    return buildAlignedStrips(screen_w, screen_h, direction or "rtl", align, clamped_count)
end

-- ============================================================================
-- Stateful Ghosting & Dual-Path Swipe Governor Instance
-- ============================================================================

local function parseEveryPolicy(policy)
    if type(policy) ~= "string" then
        return nil
    end
    local n_str = policy:match("^every_(%d+)$")
    if not n_str then
        return nil
    end
    local n = tonumber(n_str)
    if n and n >= 1 then
        return math.floor(n)
    end
    return nil
end

function EinkSwipeGovernor.new(opts)
    opts = type(opts) == "table" and opts or {}
    local self = setmetatable({
        device = opts.device,
        screen = opts.screen,
        ui_manager = opts.ui_manager,
        scheduler = opts.scheduler,
        reader_settings = opts.reader_settings,
        want_dark_ui = opts.want_dark_ui,
        refresh_policy = opts.refresh_policy or "every_1",
        swipe_mode = opts.swipe_mode or "off",
        ghost_grid = makeZeroGrid(),
        pages_since_full = 0,
        _prev_grid = nil,
        _pending_swipe_cb = nil,
        _pending_swipe_gen = 0,
        _mtk_fast_active = false,
        _mtk_screen = nil,
        _mtk_saved_widget = nil,
        _mtk_saved_dithered = nil,
        _mtk_has_saved_dithered = false,
    }, EinkSwipeGovernor)
    return self
end

function EinkSwipeGovernor:_getDevice(opts)
    if type(opts) == "table" and type(opts.device) ~= "nil" then
        return opts.device
    end
    if type(self.device) ~= "nil" then
        return self.device
    end
    return safeRequire("device")
end

function EinkSwipeGovernor:_getScreen(opts, device)
    if type(opts) == "table" and type(opts.screen) ~= "nil" then
        return opts.screen
    end
    if type(self.screen) ~= "nil" then
        return self.screen
    end
    if type(device) == "table" and type(device.screen) ~= "nil" and device.screen ~= false then
        return device.screen
    end
    return nil
end

function EinkSwipeGovernor:_getReaderSettings(opts)
    if type(opts) == "table" and type(opts.reader_settings) ~= "nil" then
        return opts.reader_settings or nil
    end
    if type(self.reader_settings) ~= "nil" then
        return self.reader_settings or nil
    end
    if type(G_reader_settings) ~= "nil" then
        return G_reader_settings
    end
    return nil
end

function EinkSwipeGovernor:_isDarkUi(opts)
    if type(opts) == "table" and type(opts.want_dark_ui) == "boolean" then
        return opts.want_dark_ui
    end
    if type(self.want_dark_ui) == "boolean" then
        return self.want_dark_ui
    end
    local Theme = safeRequire("ui.theme")
    if type(Theme) == "table" and type(Theme.getPolarity) == "function" then
        local device = self:_getDevice(opts)
        local screen = self:_getScreen(opts, device)
        local ok, pol = pcall(Theme.getPolarity, screen)
        if ok and type(pol) == "table" and pol.want_dark_ui == true then
            return true
        end
    end
    return false
end

function EinkSwipeGovernor:_readNightFullRefreshCount(opts)
    local settings = self:_getReaderSettings(opts)
    local read_fn = getMethod(settings, "readSetting")
    if not read_fn then
        return nil
    end
    local ok, raw = pcall(read_fn, settings, "night_full_refresh_count")
    if not ok then
        return nil
    end
    local n = tonumber(raw)
    if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
        return nil
    end
    if math.floor(n) ~= n or n < 1 then
        return nil
    end
    return n
end

function EinkSwipeGovernor:_getUIManager(opts)
    if opts and opts.ui_manager ~= nil then
        return opts.ui_manager
    end
    if self.ui_manager ~= nil then
        return self.ui_manager
    end
    return safeRequire("ui/uimanager")
end

-- Never call UIManager:debounce; schedule/unschedule timers explicitly.
function EinkSwipeGovernor:_scheduleIn(delay_sec, fn, opts)
    local sched = (opts and opts.scheduler) or self.scheduler
    if type(sched) == "table" and type(sched.scheduleIn) == "function" then
        sched:scheduleIn(delay_sec, fn)
        return true
    elseif type(sched) == "function" then
        sched(delay_sec, fn)
        return true
    end
    local ui_mgr = self:_getUIManager(opts)
    if type(ui_mgr) == "table" and type(ui_mgr.scheduleIn) == "function" then
        ui_mgr:scheduleIn(delay_sec, fn)
        return true
    end
    return false
end

function EinkSwipeGovernor:_unschedule(fn, opts)
    if fn == nil then
        return
    end
    local sched = (opts and opts.scheduler) or self.scheduler
    if type(sched) == "table" and type(sched.unschedule) == "function" then
        pcall(sched.unschedule, sched, fn)
        return
    end
    local ui_mgr = self:_getUIManager(opts)
    if type(ui_mgr) == "table" and type(ui_mgr.unschedule) == "function" then
        pcall(ui_mgr.unschedule, ui_mgr, fn)
    end
end

function EinkSwipeGovernor:resetGhosting(opts)
    for i = 1, GRID_CELLS do
        self.ghost_grid[i] = 0.0
    end
    self.pages_since_full = 0
    if opts == true then
        -- Keep _prev_grid as current displayed frame.
        return
    elseif type(opts) == "table" then
        if type(opts.curr_grid) == "table" and #opts.curr_grid >= GRID_CELLS then
            self._prev_grid = copyGrid(opts.curr_grid)
            return
        elseif opts.keep_prev == true then
            return
        end
    end
    self._prev_grid = nil
end

function EinkSwipeGovernor:getGhostingState()
    return {
        pages_since_full = self.pages_since_full,
        has_prev_grid = self._prev_grid ~= nil,
        swipe_pending = self._pending_swipe_cb ~= nil,
    }
end

function EinkSwipeGovernor:isSwipePending()
    return self._pending_swipe_cb ~= nil
end

local function normalizeInputGrid(curr_luma_grid)
    if type(curr_luma_grid) == "table" and #curr_luma_grid >= GRID_CELLS and type(curr_luma_grid[1]) == "number" then
        return copyGrid(curr_luma_grid)
    end
    if curr_luma_grid ~= nil then
        return EinkSwipeGovernor.sampleGrid24x32(curr_luma_grid)
    end
    return nil
end

--- Evaluate whether the current page turn requires a full e-ink refresh.
function EinkSwipeGovernor:evaluateTurn(curr_luma_grid, policy, opts)
    if type(policy) == "table" and opts == nil then
        opts = policy
        policy = opts.policy
    end
    opts = type(opts) == "table" and opts or nil

    local eff_policy = policy or self.refresh_policy or "every_1"
    if eff_policy == "koreader" then
        eff_policy = "follow_koreader"
    elseif eff_policy == "smart" or eff_policy == "smart_ghost" then
        eff_policy = "smart_ghosting"
    end
    local curr = normalizeInputGrid(curr_luma_grid)

    if eff_policy == "follow_koreader" then
        self.pages_since_full = self.pages_since_full + 1
        if curr then
            self._prev_grid = curr
        end
        return {
            need_full_refresh = false,
            reason = nil,
            policy = eff_policy,
            peak_ghost = 0,
            global_ghost = 0,
            pages_since_full = self.pages_since_full,
        }
    end

    local every_n = parseEveryPolicy(eff_policy)
    if every_n then
        self.pages_since_full = self.pages_since_full + 1
        if curr then
            self._prev_grid = curr
        end
        local need_full = (self.pages_since_full >= every_n)
        return {
            need_full_refresh = need_full,
            reason = need_full and eff_policy or nil,
            policy = eff_policy,
            peak_ghost = 0,
            global_ghost = 0,
            pages_since_full = self.pages_since_full,
        }
    end

    -- Default: "smart_ghosting" 24x32 spatial texture-masked ghosting recurrence.
    if not curr then
        curr = self._prev_grid and copyGrid(self._prev_grid) or makeDefaultWhiteGrid()
    end

    local prev = self._prev_grid
    local G = self.ghost_grid
    local gamma = EinkSwipeGovernor.GHOSTING_DECAY_GAMMA
    local eps = EinkSwipeGovernor.GHOSTING_DRIFT_EPSILON
    local beta = EinkSwipeGovernor.GHOSTING_MASKING_BETA

    -- Step 1-3: Compute dark->bright jump energy, 4-neighbor local contrast mask, and update G.
    for gy = 1, GRID_H do
        local row_off = (gy - 1) * GRID_W
        for gx = 1, GRID_W do
            local idx = row_off + gx
            local c = curr[idx]
            local jump = 0.0
            if prev ~= nil then
                local p = prev[idx]
                local delta = c - p
                if delta > 0 then
                    if p < DARK_LUMA_THRESHOLD and c > BRIGHT_LUMA_THRESHOLD then
                        jump = delta
                    else
                        jump = delta * MILD_JUMP_WEIGHT
                    end
                end
            end

            local diff_sum = 0.0
            local nb_count = 0
            if gx > 1 then
                diff_sum = diff_sum + math.abs(curr[idx - 1] - c)
                nb_count = nb_count + 1
            end
            if gx < GRID_W then
                diff_sum = diff_sum + math.abs(curr[idx + 1] - c)
                nb_count = nb_count + 1
            end
            if gy > 1 then
                diff_sum = diff_sum + math.abs(curr[idx - GRID_W] - c)
                nb_count = nb_count + 1
            end
            if gy < GRID_H then
                diff_sum = diff_sum + math.abs(curr[idx + GRID_W] - c)
                nb_count = nb_count + 1
            end

            local local_contrast = (nb_count > 0) and (diff_sum / nb_count) or 0.0
            local mask = 1.0 / (1.0 + beta * local_contrast)
            G[idx] = gamma * G[idx] + eps + jump * mask
        end
    end

    -- Step 4 & 5: 3x3 box smoothing S and spatial-weighted peak / global metrics.
    local peak_ghost = 0.0
    local weighted_sum = 0.0
    for gy = 1, GRID_H do
        local y0 = (gy > 1) and (gy - 1) or 1
        local y1 = (gy < GRID_H) and (gy + 1) or GRID_H
        local row_off = (gy - 1) * GRID_W
        for gx = 1, GRID_W do
            local x0 = (gx > 1) and (gx - 1) or 1
            local x1 = (gx < GRID_W) and (gx + 1) or GRID_W
            local box_sum = 0.0
            local box_cnt = 0
            for ny = y0, y1 do
                local n_off = (ny - 1) * GRID_W
                for nx = x0, x1 do
                    box_sum = box_sum + G[n_off + nx]
                    box_cnt = box_cnt + 1
                end
            end
            local s_val = box_sum / box_cnt
            local idx = row_off + gx
            local w = SPATIAL_WEIGHTS[idx]
            local weighted_val = w * s_val
            if weighted_val > peak_ghost then
                peak_ghost = weighted_val
            end
            weighted_sum = weighted_sum + weighted_val
        end
    end

    local global_ghost = weighted_sum / SPATIAL_WEIGHT_SUM
    self.pages_since_full = self.pages_since_full + 1
    self._prev_grid = curr

    local hard_max = EinkSwipeGovernor.GHOSTING_HARD_MAX_PAGES
    local soft_min_pages = 1
    local night_refresh_count = nil
    if self:_isDarkUi(opts) then
        night_refresh_count = self:_readNightFullRefreshCount(opts)
        if night_refresh_count ~= nil and night_refresh_count > soft_min_pages then
            soft_min_pages = night_refresh_count
        end
    end

    local need_full = false
    local reason = nil
    local allow_soft = (self.pages_since_full >= soft_min_pages)
    if allow_soft and peak_ghost >= EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD then
        need_full = true
        reason = "peak"
    elseif allow_soft and global_ghost >= EinkSwipeGovernor.GHOSTING_GLOBAL_THRESHOLD then
        need_full = true
        reason = "global"
    elseif self.pages_since_full >= hard_max then
        need_full = true
        reason = "hard_max"
    end

    return {
        need_full_refresh = need_full,
        reason = reason,
        policy = "smart_ghosting",
        peak_ghost = peak_ghost,
        global_ghost = global_ghost,
        pages_since_full = self.pages_since_full,
        soft_min_pages = math.min(soft_min_pages, hard_max),
        night_full_refresh_count = night_refresh_count,
    }
end

function EinkSwipeGovernor:_releaseMtkFastMode()
    if self._mtk_has_saved_dithered then
        local w = self._mtk_saved_widget
        local prev = self._mtk_saved_dithered
        self._mtk_has_saved_dithered = false
        self._mtk_saved_widget = nil
        self._mtk_saved_dithered = nil
        if type(w) == "table" then
            w.dithered = prev
        end
    end
    if self._mtk_fast_active then
        local scr = self._mtk_screen
        self._mtk_fast_active = false
        self._mtk_screen = nil
        if type(scr) == "table" and type(scr._MTK_ToggleFastMode) == "function" then
            pcall(scr._MTK_ToggleFastMode, scr, false)
        end
    end
end

function EinkSwipeGovernor:cancelPendingSwipe(opts)
    self._pending_swipe_gen = self._pending_swipe_gen + 1
    local cb = self._pending_swipe_cb
    self._pending_swipe_cb = nil
    if cb ~= nil then
        self:_unschedule(cb, opts)
    end
    self:_releaseMtkFastMode()
    return cb ~= nil
end

local function resolveRefreshDither(opts, widget, default_val)
    if type(opts) == "table" and type(opts.refresh_dither) == "boolean" then
        return opts.refresh_dither
    end
    if type(widget) == "table" and type(widget.dithered) == "boolean" then
        return widget.dithered
    end
    return default_val == true
end

local function refreshSingleStrip(strip, path, widget, ui_mgr, screen, on_strip, idx, total, want_dither)
    if type(on_strip) == "function" then
        on_strip(strip, idx, total, path)
        return
    end
    local region = makeRegionRect(strip.x, strip.y, strip.w, strip.h)
    if type(ui_mgr) == "table" and type(ui_mgr.setDirty) == "function" then
        local mode = (path == "mtk_p2sw") and "fast" or "partial"
        if mode == "fast" then
            local target = (idx == 1) and widget or nil
            ui_mgr:setDirty(target, mode, region)
        else
            ui_mgr:setDirty(widget, mode, region, want_dither)
        end
        return
    end
    if type(screen) == "table" then
        if path == "mtk_p2sw" and type(screen.refreshFast) == "function" then
            screen:refreshFast(widget, strip.x, strip.y, strip.w, strip.h)
        elseif type(screen.refreshPartial) == "function" then
            screen:refreshPartial(widget, strip.x, strip.y, strip.w, strip.h)
        end
    end
end

--- Execute page-turn screen refresh: single-frame full refresh, MTK P2SW swipe, non-MTK 8-strip swipe,
--- or standard/Kaleido partial refresh. Always cancels any in-flight swipe timer first.
function EinkSwipeGovernor:performTurnRefresh(opts)
    opts = type(opts) == "table" and opts or {}
    local had_mtk_saved = (self._mtk_has_saved_dithered == true) and (self._mtk_saved_widget == opts.widget)
    self:cancelPendingSwipe(opts)

    local device = self:_getDevice(opts)
    local screen = self:_getScreen(opts, device)
    local ui_mgr = self:_getUIManager(opts)
    local widget = opts.widget
    if had_mtk_saved and type(widget) == "table" and type(opts.refresh_dither) == "boolean" then
        widget.dithered = opts.refresh_dither
    end

    local eval_res = nil
    local need_full = opts.need_full_refresh
    if need_full == nil and opts.curr_luma_grid ~= nil then
        eval_res = self:evaluateTurn(opts.curr_luma_grid, opts.policy, opts)
        need_full = eval_res.need_full_refresh
    end

    if need_full == true then
        local want_dither = resolveRefreshDither(opts, widget, true)
        if type(ui_mgr) == "table" and type(ui_mgr.setDirty) == "function" then
            ui_mgr:setDirty(widget or "all", "full", nil, want_dither)
        elseif type(screen) == "table" and type(screen.refreshFull) == "function" then
            screen:refreshFull(widget)
        end
        self:resetGhosting({ keep_prev = true })
        return {
            mode = "full",
            path = "full",
            steps = 1,
            refresh_dither = want_dither,
            eval = eval_res,
        }
    end

    local want_dither = resolveRefreshDither(opts, widget, false)
    local swipe_mode = opts.swipe_mode or opts.swipe_animation or self.swipe_mode or "off"
    local steps = EinkSwipeGovernor.SWIPE_STEPS[swipe_mode] or 0
    local path = EinkSwipeGovernor.detectSwipePath(device, screen)
    local is_color = type(device) == "table"
        and type(device.hasColorScreen) == "function"
        and device:hasColorScreen() == true

    if swipe_mode == "off" or steps <= 0 or path == "standard" then
        local dirty_mode = is_color and "partial" or "ui"
        if type(ui_mgr) == "table" and type(ui_mgr.setDirty) == "function" then
            ui_mgr:setDirty(widget, dirty_mode, nil, want_dither)
        elseif type(screen) == "table" and type(screen.refreshPartial) == "function" then
            screen:refreshPartial(widget)
        end
        return {
            mode = dirty_mode,
            path = "standard",
            steps = 0,
            refresh_dither = want_dither,
            eval = eval_res,
        }
    end

    local sw = tonumber(opts.screen_w)
        or (type(screen) == "table" and ((type(screen.getWidth) == "function" and screen:getWidth()) or screen.w))
        or 0
    local sh = tonumber(opts.screen_h)
        or (type(screen) == "table" and ((type(screen.getHeight) == "function" and screen:getHeight()) or screen.h))
        or 0
    local align = EinkSwipeGovernor.computeAlignment(screen)
    local direction = opts.direction or "rtl"

    local strips
    if path == "mtk_p2sw" then
        strips = buildAlignedStrips(sw, sh, direction, align, steps)
    else
        strips = EinkSwipeGovernor.computeNonMtkStrips(sw, sh, direction, align, steps)
    end

    if #strips == 0 then
        local dirty_mode = is_color and "partial" or "ui"
        if type(ui_mgr) == "table" and type(ui_mgr.setDirty) == "function" then
            ui_mgr:setDirty(widget, dirty_mode, nil, want_dither)
        end
        return {
            mode = dirty_mode,
            path = "standard",
            steps = 0,
            refresh_dither = want_dither,
            eval = eval_res,
        }
    end

    local interval_sec = EinkSwipeGovernor.SWIPE_STRIP_INTERVAL_US / 1000000
    local gen = self._pending_swipe_gen
    local on_strip = opts.on_strip

    if path == "mtk_p2sw" and type(screen) == "table" and type(screen._MTK_ToggleFastMode) == "function" then
        local ok_fast = pcall(screen._MTK_ToggleFastMode, screen, true)
        if ok_fast then
            self._mtk_fast_active = true
            self._mtk_screen = screen
            if type(widget) == "table" then
                self._mtk_saved_widget = widget
                self._mtk_saved_dithered = widget.dithered
                self._mtk_has_saved_dithered = true
                widget.dithered = false
            end
        end
    end

    local current_idx = 1
    local function runNextStrip()
        if gen ~= self._pending_swipe_gen then
            return
        end
        self._pending_swipe_cb = nil

        local strip = strips[current_idx]
        if strip then
            refreshSingleStrip(strip, path, widget, ui_mgr, screen, on_strip, current_idx, #strips, want_dither)
        end

        current_idx = current_idx + 1
        if current_idx <= #strips then
            self._pending_swipe_cb = runNextStrip
            local scheduled = self:_scheduleIn(interval_sec, runNextStrip, opts)
            if not scheduled then
                -- Synchronous fallback when no event loop/scheduler is attached.
                self._pending_swipe_cb = nil
                while current_idx <= #strips and gen == self._pending_swipe_gen do
                    refreshSingleStrip(
                        strips[current_idx], path, widget, ui_mgr, screen, on_strip, current_idx, #strips, want_dither
                    )
                    current_idx = current_idx + 1
                end
                self:_releaseMtkFastMode()
            end
        else
            self:_releaseMtkFastMode()
        end
    end

    runNextStrip()

    return {
        mode = "swipe",
        path = path,
        steps = #strips,
        strips = strips,
        interval_sec = interval_sec,
        refresh_dither = (path ~= "mtk_p2sw") and want_dither or false,
        eval = eval_res,
    }
end

return EinkSwipeGovernor
