--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

Portions adapted in concept from opdsforcomic.koplugin (AGPL-3.0,
Copyright (C) 2026 hugo1120 / KOReader Contributors) and KOReader
(AGPL-3.0, Copyright (C) KOReader Contributors), specifically lazy
dimension-probed wide-page dual-half stashing and reverse-turn re-anchoring.

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Pure RenderSlot layout engine, RAM tier detector, tap-zone geometry solver,
and slot decode/profile planners for `reader/stream_reader.lua`:
- Standalone RAM tiering (`detectRamTier`, future-ready for cgroup / <384 MiB
  ultra-low-RAM tiers; authoritative AT-04 literals stay locked in
  `reader/stream_reader.lua`).
- Reading direction (`isRtl`) and unified 4-branch `buildRenderSlots`:
  single page, wide spread split (1.15..2.1), 10-inch landscape dual-page
  (Cover First + wide auto-single), and 85% tall vertical strip segmentation.
- 5 Android e-ink tap-zone schemes with automatic RTL mirroring + 4 inversions
  (`resolveTapAction`, `getTapZoneRects`).
- Pure slot cache-key, metadata extraction, lazy-probe trigger, and image
  decode-option / render-profile builders.
--]]--

-- INVARIANT(§1.1, §1.6)

local RenderSlots = {}

-- Fallback defaults when invoked standalone without StreamReader facade overrides
-- (authoritative AT-01 / AT-03 / AT-04 / AT-05 bindings stay locked verbatim in their owner modules).
local DEFAULT_RAW_CACHE_MB_ULTRA_LOW_RAM = 3
local DEFAULT_RAW_CACHE_MB_LOW_RAM = 8
local DEFAULT_RAW_CACHE_MB_HIGH_RAM = 24
local DEFAULT_ULTRA_LOW_RAM_TIER_THRESHOLD_MB = 384
local DEFAULT_RAM_TIER_THRESHOLD_MB = 768
local DEFAULT_SPREAD_ASPECT_THRESHOLD = 1.15
local DEFAULT_SPREAD_MAX_ASPECT = 2.1
local DEFAULT_TALL_STRIP_STEP_RATIO = 0.85

local STASH_MB_ULTRA_LOW_RAM = 6
local STASH_MB_LOW_RAM = 16
local STASH_MB_HIGH_RAM = 32
local CGROUP_V1_UNLIMITED_STR = "1152921504606846976" -- 2^60 bytes
local TALL_STRIP_TRIGGER_HEIGHT_RATIO = 1.35
local TALL_STRIP_LANDSCAPE_MIN_ASPECT = 1.85
local MAX_TALL_STRIP_SEGMENTS = 128

RenderSlots.TALL_STRIP_LANDSCAPE_MIN_ASPECT = TALL_STRIP_LANDSCAPE_MIN_ASPECT

RenderSlots.DEFAULT_SETTINGS = {
    reading_mode = "default_rtl",
    rotation_mode = "follow",
    screen_rotation = "auto",
    scale_type = "fit_screen",
    zoom_start = "auto",
    zoom_start_position = "auto",
    landscape_auto_zoom_wide = false,
    landscape_zoom_wide = false,
    tap_pan_wide_first = true,
    auto_crop = true,
    split_wide_pages = false,
    reverse_split_order = false,
    rotate_wide_pages = false,
    rotate_wide_180 = false,
    rotate_wide_reverse = false,
    dual_page_mode = "landscape_auto",
    cover_first = true,
    tap_zone_scheme = "default_lr",
    tap_zone_invert = "none",
    show_page_number = false,
    always_show_chapter_transition = true,
    show_tap_guide = false,
    show_tap_zone_guide = false,
    invert_hw_keys = false,
    refresh_policy = "every_1",
    full_refresh_policy = "every_1",
    swipe_mode = "off",
    swipe_animation = "off",
    level_enabled = false,
    levels_enabled = false,
    level_black = 12,
    levels_black_point = 12,
    level_white = 88,
    levels_white_point = 88,
    level_center = 46,
    levels_gamma = 46,
    invert_colors = false,
    grayscale_mode = false,
    lockscreen_manga_cover = true,
    keep_wifi_alive = true,
    panel_zoom_enabled = true,
    panel_zoom_autorotate = true,
}

local SETTING_ALIAS_PAIRS = {
    { "screen_rotation", "rotation_mode" },
    { "zoom_start_position", "zoom_start" },
    { "landscape_zoom_wide", "landscape_auto_zoom_wide" },
    { "rotate_wide_reverse", "rotate_wide_180" },
    { "show_tap_zone_guide", "show_tap_guide" },
    { "full_refresh_policy", "refresh_policy" },
    { "swipe_animation", "swipe_mode" },
    { "levels_enabled", "level_enabled" },
    { "levels_black_point", "level_black" },
    { "levels_white_point", "level_white" },
    { "levels_gamma", "level_center" },
}

local function toCanonicalRotation(val)
    if val == "auto" then
        return "follow"
    elseif val == "portrait_reversed" then
        return "portrait_inverted"
    end
    return val
end

local function toUiRotation(val)
    if val == "follow" then
        return "auto"
    elseif val == "portrait_inverted" then
        return "portrait_reversed"
    end
    return val
end

local function readScreenField(scr, key)
    if type(scr) == "table" then
        return scr[key]
    end
    if type(scr) == "cdata" or type(scr) == "userdata" then
        local ok, val = pcall(function()
            return scr[key]
        end)
        if ok then
            return val
        end
    end
    return nil
end

--- Resolve effective rotation setting ("follow"/"auto", "portrait", "landscape",
--- "portrait_inverted"/"portrait_reversed") to KOReader Screen numeric rotation mode.
function RenderSlots.resolveRotationTarget(eff, scr, orig_mode)
    local raw = type(eff) == "table" and (eff.rotation_mode or eff.screen_rotation) or "follow"
    local mode = toCanonicalRotation(raw)
    if mode == "follow" then
        return orig_mode
    elseif mode == "portrait" then
        return readScreenField(scr, "DEVICE_ROTATED_UPRIGHT") or 0
    elseif mode == "landscape" then
        return readScreenField(scr, "DEVICE_ROTATED_CLOCKWISE") or 1
    elseif mode == "portrait_inverted" then
        return readScreenField(scr, "DEVICE_ROTATED_UPSIDE_DOWN") or 2
    end
    return nil
end

-- ============================================================================
-- Pure Utility & Metadata Extraction Helpers
-- ============================================================================

function RenderSlots.clamp(val, lo, hi)
    local n = tonumber(val) or lo
    if n < lo then
        return lo
    end
    if n > hi then
        return hi
    end
    return n
end

function RenderSlots.mergeDefaults(settings, base_defaults)
    local src = type(base_defaults) == "table" and base_defaults or RenderSlots.DEFAULT_SETTINGS
    local out = {}
    for k, v in pairs(src) do
        out[k] = v
    end
    if type(settings) == "table" then
        for k, v in pairs(settings) do
            if type(v) ~= "nil" then
                out[k] = v
            end
        end
        for i = 1, #SETTING_ALIAS_PAIRS do
            local alias_k = SETTING_ALIAS_PAIRS[i][1]
            local canon_k = SETTING_ALIAS_PAIRS[i][2]
            local has_a = settings[alias_k] ~= nil
            local has_c = settings[canon_k] ~= nil
            if has_c and (not has_a or (settings[alias_k] == src[alias_k] and settings[canon_k] ~= src[canon_k])) then
                out[alias_k] = (canon_k == "rotation_mode") and toUiRotation(out[canon_k]) or out[canon_k]
            elseif has_a and (not has_c or (settings[canon_k] == src[canon_k] and settings[alias_k] ~= src[alias_k])) then
                out[canon_k] = (canon_k == "rotation_mode") and toCanonicalRotation(out[alias_k]) or out[alias_k]
            end
        end
    end
    return out
end

function RenderSlots.extractBookId(book)
    if type(book) ~= "table" then
        return tostring(book or "")
    end
    local id = book.id or book.book_id or book.bookId
    return type(id) ~= "nil" and tostring(id) or ""
end

function RenderSlots.extractSeriesId(series, book)
    if type(series) == "table" then
        local sid = series.id or series.series_id or series.seriesId
        if type(sid) ~= "nil" and tostring(sid) ~= "" then
            return tostring(sid)
        end
    elseif type(series) == "string" and series ~= "" then
        return series
    end
    if type(book) == "table" then
        local bsid = book.seriesId or book.series_id
        if type(bsid) ~= "nil" and tostring(bsid) ~= "" then
            return tostring(bsid)
        end
    end
    return nil
end

function RenderSlots.extractBookTitle(book)
    if type(book) ~= "table" then
        return ""
    end
    if type(book.metadata) == "table" and type(book.metadata.title) == "string" and book.metadata.title ~= "" then
        return book.metadata.title
    end
    return tostring(book.title or book.name or book.id or "")
end

function RenderSlots.extractSeriesTitle(series, book)
    if type(series) == "table" then
        if type(series.metadata) == "table" and type(series.metadata.title) == "string" and series.metadata.title ~= "" then
            return series.metadata.title
        end
        if type(series.title) == "string" and series.title ~= "" then
            return series.title
        end
        if type(series.name) == "string" and series.name ~= "" then
            return series.name
        end
    end
    if type(book) == "table" then
        if type(book.seriesTitle) == "string" and book.seriesTitle ~= "" then
            return book.seriesTitle
        end
        if type(book.series_title) == "string" and book.series_title ~= "" then
            return book.series_title
        end
    end
    return ""
end

function RenderSlots.extractBookResumePage(book)
    if type(book) ~= "table" then
        return 1
    end
    local rp = type(book.readProgress) == "table" and book.readProgress
        or (type(book.read_progress) == "table" and book.read_progress or nil)
    if type(rp) == "table" then
        if rp.completed == true then
            return 1
        end
        local p = tonumber(rp.page)
        if p and p >= 1 then
            return math.floor(p)
        end
    end
    local direct = tonumber(book.current_page or book.page)
    if direct and direct >= 1 then
        return math.floor(direct)
    end
    return 1
end

function RenderSlots.slotItemCacheKey(slot, item)
    local p = tostring(item.page or slot.progress_page or 0)
    if slot.kind == "split" then
        return "p" .. p .. ":split:" .. tostring(item.side or item.half or "first")
    elseif slot.kind == "dual" then
        return "p" .. p .. ":dual"
    elseif slot.kind == "strip" then
        return "p" .. p .. ":strip:" .. tostring(slot.strip_index or 1)
    end
    return "p" .. p .. ":single"
end

-- ============================================================================
-- 1. Pure Functions: RAM Tier Detection, Reading Direction, RenderSlot Builder
-- ============================================================================

local function readSmallFile(path, max_bytes)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local content = f:read(max_bytes or 8192)
    f:close()
    return type(content) == "string" and content or nil
end

local function parseMeminfoTotalMb(text)
    if type(text) ~= "string" or text == "" then
        return nil
    end
    local kb = text:match("[Mm]em[Tt]otal:%s*(%d+)%s*[Kk][Bb]")
    if not kb then
        return nil
    end
    local n = tonumber(kb)
    if not n or n <= 0 then
        return nil
    end
    return math.floor(n / 1024)
end

local function parsePositiveIntBytes(raw, enforce_lt_2_60)
    if type(raw) ~= "string" then
        return nil
    end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if not trimmed or trimmed == "" or string.lower(trimmed) == "max" then
        return nil
    end
    if not trimmed:match("^%d+$") then
        return nil
    end
    local digits = trimmed:gsub("^0+", "")
    if digits == "" then
        return nil
    end
    if enforce_lt_2_60 then
        if #digits > #CGROUP_V1_UNLIMITED_STR
            or (#digits == #CGROUP_V1_UNLIMITED_STR and digits >= CGROUP_V1_UNLIMITED_STR) then
            return nil
        end
    end
    local n = tonumber(digits)
    if not n or n <= 0 or n == math.huge then
        return nil
    end
    return n
end

local function probeCgroupV2LimitMb(proc_cgroup_path, cgroup_root)
    local content = readSmallFile(proc_cgroup_path, 8192)
    if not content then
        return nil
    end
    local rel_path = nil
    for line in content:gmatch("[^\r\n]+") do
        local matched = line:match("^0::(.*)$")
        if matched ~= nil then
            rel_path = matched:match("^%s*(.-)%s*$")
            break
        end
    end
    if rel_path == nil then
        return nil
    end

    local root = (type(cgroup_root) == "string" and cgroup_root ~= "") and cgroup_root or "/sys/fs/cgroup"
    root = root:gsub("/+$", "")
    if root == "" then
        root = "/"
    end

    local segments = {}
    for seg in rel_path:gmatch("[^/]+") do
        if seg ~= "." and seg ~= ".." then
            segments[#segments + 1] = seg
        end
    end

    local min_bytes = nil
    for depth = #segments, 0, -1 do
        local dir = root
        if depth > 0 then
            local joined = table.concat(segments, "/", 1, depth)
            dir = (root == "/") and ("/" .. joined) or (root .. "/" .. joined)
        end
        local max_path = (dir == "/") and "/memory.max" or (dir .. "/memory.max")
        local bytes = parsePositiveIntBytes(readSmallFile(max_path, 256), false)
        if bytes ~= nil and (min_bytes == nil or bytes < min_bytes) then
            min_bytes = bytes
        end
    end

    if min_bytes == nil then
        return nil
    end
    return math.max(1, math.floor(min_bytes / 1048576))
end

local function parseCgroupV1MemoryRelPath(proc_cgroup_path)
    local content = readSmallFile(proc_cgroup_path, 8192)
    if not content then
        return nil
    end
    for line in content:gmatch("[^\r\n]+") do
        local controllers, matched = line:match("^%d+:([^:]+):(.*)$")
        if controllers and matched ~= nil then
            for ctrl in controllers:gmatch("[^,]+") do
                if ctrl == "memory" then
                    return matched:match("^%s*(.-)%s*$")
                end
            end
        end
    end
    return nil
end

local function probeCgroupV1LimitMb(v1_limit_path, proc_cgroup_path, v1_memory_root, allow_root_fallback)
    if type(v1_limit_path) == "string" and v1_limit_path ~= "" then
        local bytes = parsePositiveIntBytes(readSmallFile(v1_limit_path, 256), true)
        if bytes == nil then
            return nil
        end
        return math.max(1, math.floor(bytes / 1048576))
    end

    local root = (type(v1_memory_root) == "string" and v1_memory_root ~= "")
        and v1_memory_root or "/sys/fs/cgroup/memory"
    root = root:gsub("/+$", "")
    if root == "" then
        root = "/"
    end

    local rel_path = nil
    if type(proc_cgroup_path) == "string" and proc_cgroup_path ~= "" then
        rel_path = parseCgroupV1MemoryRelPath(proc_cgroup_path)
    end

    if rel_path == nil then
        if not allow_root_fallback then
            return nil
        end
        local root_file = (root == "/") and "/memory.limit_in_bytes" or (root .. "/memory.limit_in_bytes")
        local bytes = parsePositiveIntBytes(readSmallFile(root_file, 256), true)
        if bytes == nil then
            return nil
        end
        return math.max(1, math.floor(bytes / 1048576))
    end

    local segments = {}
    for seg in rel_path:gmatch("[^/]+") do
        if seg ~= "." and seg ~= ".." then
            segments[#segments + 1] = seg
        end
    end

    local min_bytes = nil
    for depth = #segments, 0, -1 do
        local dir = root
        if depth > 0 then
            local joined = table.concat(segments, "/", 1, depth)
            dir = (root == "/") and ("/" .. joined) or (root .. "/" .. joined)
        end
        local lim_path = (dir == "/") and "/memory.limit_in_bytes" or (dir .. "/memory.limit_in_bytes")
        local bytes = parsePositiveIntBytes(readSmallFile(lim_path, 256), true)
        if bytes ~= nil and (min_bytes == nil or bytes < min_bytes) then
            min_bytes = bytes
        end
    end

    if min_bytes == nil then
        return nil
    end
    return math.max(1, math.floor(min_bytes / 1048576))
end

--- Detect 3-tier RAM profile (`ultra_low` <384 MiB, `low` 384..767 MiB, `high` >=768 MiB).
-- Priority: explicit value/table/KOREADER_SIM_RAM_MB -> Linux cgroup v2 hierarchy walk
-- (and cgroup v1 <2^60) -> /proc/meminfo MemTotal; takes min(cgroup, MemTotal) when both exist.
function RenderSlots.detectRamTier(opts_or_meminfo, thresholds)
    local probe_opts = type(opts_or_meminfo) == "table" and opts_or_meminfo or {}
    local th = type(thresholds) == "table" and thresholds or {}
    local ultra_low_threshold_mb = tonumber(th.ultra_low_ram_tier_threshold_mb)
        or tonumber(probe_opts.ultra_low_ram_tier_threshold_mb)
        or DEFAULT_ULTRA_LOW_RAM_TIER_THRESHOLD_MB
    local high_threshold_mb = tonumber(th.ram_tier_threshold_mb)
        or tonumber(probe_opts.ram_tier_threshold_mb)
        or DEFAULT_RAM_TIER_THRESHOLD_MB
    local ultra_raw_mb = tonumber(th.raw_cache_mb_ultra_low_ram)
        or tonumber(probe_opts.raw_cache_mb_ultra_low_ram)
        or DEFAULT_RAW_CACHE_MB_ULTRA_LOW_RAM
    local low_raw_mb = tonumber(th.raw_cache_mb_low_ram)
        or tonumber(probe_opts.raw_cache_mb_low_ram)
        or DEFAULT_RAW_CACHE_MB_LOW_RAM
    local high_raw_mb = tonumber(th.raw_cache_mb_high_ram)
        or tonumber(probe_opts.raw_cache_mb_high_ram)
        or DEFAULT_RAW_CACHE_MB_HIGH_RAM
    local ultra_stash_mb = tonumber(th.stash_mb_ultra_low_ram)
        or tonumber(probe_opts.stash_mb_ultra_low_ram)
        or STASH_MB_ULTRA_LOW_RAM
    local low_stash_mb = tonumber(th.stash_mb_low_ram)
        or tonumber(probe_opts.stash_mb_low_ram)
        or STASH_MB_LOW_RAM
    local high_stash_mb = tonumber(th.stash_mb_high_ram)
        or tonumber(probe_opts.stash_mb_high_ram)
        or STASH_MB_HIGH_RAM

    local effective_ram_mb = nil
    local meminfo_ram_mb = nil
    local cgroup_limit_mb = nil
    local source = nil

    if type(opts_or_meminfo) == "number" then
        local n = math.floor(opts_or_meminfo)
        if n > 0 then
            effective_ram_mb = n
            source = "explicit"
        end
    elseif type(opts_or_meminfo) == "string" then
        local parsed_mi = parseMeminfoTotalMb(opts_or_meminfo)
        if parsed_mi then
            effective_ram_mb = parsed_mi
            meminfo_ram_mb = parsed_mi
            source = "meminfo"
        else
            local plain = tonumber(opts_or_meminfo:match("^%s*(%d+)%s*$"))
            if plain and plain > 0 then
                effective_ram_mb = math.floor(plain)
                source = "explicit"
            end
        end
    else
        -- nil or table options: check explicit ram_mb -> KOREADER_SIM_RAM_MB -> cgroup & meminfo.
        if type(probe_opts.ram_mb) == "number" and probe_opts.ram_mb > 0 then
            effective_ram_mb = math.floor(probe_opts.ram_mb)
            source = "explicit"
        else
            local env_raw = nil
            if type(probe_opts.getenv) == "function" then
                env_raw = probe_opts.getenv("KOREADER_SIM_RAM_MB")
            elseif probe_opts.sim_ram_mb ~= nil then
                env_raw = probe_opts.sim_ram_mb
            elseif probe_opts.ignore_env ~= true and type(probe_opts.meminfo) ~= "string" then
                env_raw = os.getenv("KOREADER_SIM_RAM_MB")
            end
            local sim_num = tonumber(env_raw)
            if sim_num and sim_num > 0 then
                effective_ram_mb = math.floor(sim_num)
                source = "env"
            else
                local cgroup_source = nil
                if probe_opts.proc_cgroup_path ~= false then
                    local v2_mb = probeCgroupV2LimitMb(
                        probe_opts.proc_cgroup_path or "/proc/self/cgroup",
                        probe_opts.cgroup_root or "/sys/fs/cgroup"
                    )
                    if v2_mb then
                        cgroup_limit_mb = v2_mb
                        cgroup_source = "cgroup_v2"
                    end
                end
                if probe_opts.cgroup_v1_limit_path ~= false then
                    local has_explicit_v1 = (type(probe_opts.cgroup_v1_limit_path) == "string")
                        or (type(probe_opts.cgroup_v1_memory_root) == "string")
                    local should_probe_v1 = has_explicit_v1
                        or (probe_opts.cgroup_root == nil and cgroup_limit_mb == nil)
                    if should_probe_v1 then
                        local v1_proc_cg = (probe_opts.proc_cgroup_path ~= false)
                            and (probe_opts.proc_cgroup_path or "/proc/self/cgroup") or nil
                        local allow_root_fb = (probe_opts.proc_cgroup_path == nil)
                            or (type(probe_opts.cgroup_v1_memory_root) == "string")
                        local v1_mb = probeCgroupV1LimitMb(
                            probe_opts.cgroup_v1_limit_path,
                            v1_proc_cg,
                            probe_opts.cgroup_v1_memory_root,
                            allow_root_fb
                        )
                        if v1_mb and (cgroup_limit_mb == nil or v1_mb < cgroup_limit_mb) then
                            cgroup_limit_mb = v1_mb
                            cgroup_source = "cgroup_v1"
                        end
                    end
                end

                if type(probe_opts.meminfo) == "string" then
                    meminfo_ram_mb = parseMeminfoTotalMb(probe_opts.meminfo)
                elseif probe_opts.meminfo_path ~= false then
                    meminfo_ram_mb = parseMeminfoTotalMb(
                        readSmallFile(probe_opts.meminfo_path or "/proc/meminfo", 4096)
                    )
                end

                if cgroup_limit_mb and meminfo_ram_mb then
                    if cgroup_limit_mb <= meminfo_ram_mb then
                        effective_ram_mb = cgroup_limit_mb
                        source = cgroup_source or "cgroup_v2"
                    else
                        effective_ram_mb = meminfo_ram_mb
                        source = "meminfo"
                    end
                elseif cgroup_limit_mb then
                    effective_ram_mb = cgroup_limit_mb
                    source = cgroup_source or "cgroup_v2"
                elseif meminfo_ram_mb then
                    effective_ram_mb = meminfo_ram_mb
                    source = "meminfo"
                end
            end
        end
    end

    if effective_ram_mb == nil or effective_ram_mb <= 0 then
        effective_ram_mb = 512
        source = "fallback"
    end

    local is_ultra_low_ram = effective_ram_mb < ultra_low_threshold_mb
    local is_high_ram = (not is_ultra_low_ram) and (effective_ram_mb >= high_threshold_mb)
    local tier = is_ultra_low_ram and "ultra_low" or (is_high_ram and "high" or "low")
    local raw_cache_mb = is_ultra_low_ram and ultra_raw_mb or (is_high_ram and high_raw_mb or low_raw_mb)
    local stash_mb = is_ultra_low_ram and ultra_stash_mb or (is_high_ram and high_stash_mb or low_stash_mb)
    local max_workers = is_ultra_low_ram and 1 or (is_high_ram and 3 or 2)
    local prefetch_ahead = is_ultra_low_ram and 0 or (is_high_ram and 2 or 1)
    local stash_sibling = not is_ultra_low_ram
    local lowmem_output_bytes = is_ultra_low_ram and 4194304 or (is_high_ram and 16777216 or 8388608)
    local lowmem_work_max_bytes = is_ultra_low_ram and 25165824 or 67108864

    return {
        tier = tier,
        ram_mb = effective_ram_mb,
        effective_ram_mb = effective_ram_mb,
        meminfo_ram_mb = meminfo_ram_mb,
        cgroup_limit_mb = cgroup_limit_mb,
        is_high_ram = is_high_ram,
        is_ultra_low_ram = is_ultra_low_ram,
        max_workers = max_workers,
        raw_cache_mb = raw_cache_mb,
        raw_cache_bytes = raw_cache_mb * 1024 * 1024,
        stash_mb = stash_mb,
        stash_max_mb = stash_mb,
        stash_max_bytes = stash_mb * 1024 * 1024,
        prefetch_ahead = prefetch_ahead,
        stash_sibling = stash_sibling,
        lowmem_output_bytes = lowmem_output_bytes,
        lowmem_work_max_bytes = lowmem_work_max_bytes,
        source = source,
    }
end

function RenderSlots.isRtl(settings)
    if type(settings) ~= "table" then
        return true
    end
    local mode = settings.reading_mode
    if mode == "ltr" or mode == "vertical" or mode == "vertical_paged" then
        return false
    end
    if mode == "default_rtl" then
        local dir = settings.series_reading_direction
        if type(dir) == "string" and string.upper(dir:match("^%s*(.-)%s*$")) == "LEFT_TO_RIGHT" then
            return false
        end
    end
    return true
end

local function normalizePageDescriptor(entry, fallback_idx)
    if type(entry) ~= "table" then
        local n = tonumber(entry) or fallback_idx
        return {
            number = math.max(1, math.floor(n)),
            width = 0,
            height = 0,
            media_type = nil,
            aspect = nil,
        }
    end
    local num = tonumber(entry.number or entry.page) or fallback_idx
    local w = tonumber(entry.width) or 0
    local h = tonumber(entry.height) or 0
    local aspect = (w > 0 and h > 0) and (w / h) or nil
    return {
        number = math.max(1, math.floor(num)),
        width = w,
        height = h,
        media_type = entry.media_type or entry.mediaType,
        aspect = aspect,
    }
end

local function buildTallStripWindows(pw, ph, sw, sh, tall_step_ratio)
    local scaled_h = ph * (sw / pw)
    local win_ratio = sh / scaled_h
    if win_ratio >= 1.0 then
        return nil
    end
    local step_ratio = tall_step_ratio * win_ratio
    if step_ratio <= 1e-6 then
        return nil
    end
    local windows = {}
    local y = 0.0
    local eps = 1e-6
    for _seg = 1, MAX_TALL_STRIP_SEGMENTS do
        if (y + win_ratio) >= (1.0 - eps) then
            local final_y = math.max(0.0, 1.0 - win_ratio)
            windows[#windows + 1] = {
                y = final_y,
                h = math.min(1.0, win_ratio),
            }
            break
        end
        windows[#windows + 1] = {
            y = y,
            h = win_ratio,
        }
        y = y + step_ratio
    end
    if #windows < 2 then
        return nil
    end
    return windows
end

local function computeTallStripWindowsIfEligible(pw, ph, sw, sh, is_landscape, spread_min, tall_step)
    if pw <= 0 or ph <= 0 then
        return nil
    end
    if (pw / ph) >= spread_min then
        return nil
    end
    local scaled_ratio = (ph * (sw / pw)) / sh
    local tall_aspect = ph / pw
    if scaled_ratio > TALL_STRIP_TRIGGER_HEIGHT_RATIO
        and (not is_landscape or tall_aspect >= TALL_STRIP_LANDSCAPE_MIN_ASPECT) then
        local windows = buildTallStripWindows(pw, ph, sw, sh, tall_step)
        if windows and #windows >= 2 then
            return windows
        end
    end
    return nil
end

--- Build unified virtual RenderSlots and reverse physical-page index.
-- Supports 4 layout branches:
--   1. Dual-page (10" landscape / always): Cover First + wide (>=1.15) auto-single + max(p1,p2) progress.
--   2. Wide split (1.15 <= aspect <= 2.1): two halves with RTL/LTR & reverse_split_order; >2.1 never cut.
--   3. Tall vertical strip (scaled_h > 1.35 * sh): 85% screen-height stepping (15% overlap), shared progress_page.
--   4. Standard single page.
function RenderSlots.buildRenderSlots(pages, settings, screen_metrics, opts)
    local options = type(opts) == "table" and opts or {}
    local spread_min = tonumber(options.spread_aspect_threshold) or DEFAULT_SPREAD_ASPECT_THRESHOLD
    local spread_max = tonumber(options.spread_max_aspect) or DEFAULT_SPREAD_MAX_ASPECT
    local tall_step = tonumber(options.tall_strip_step_ratio) or DEFAULT_TALL_STRIP_STEP_RATIO

    local eff = RenderSlots.mergeDefaults(settings)
    local metrics = type(screen_metrics) == "table" and screen_metrics or {}
    local sw = math.max(1, math.floor(tonumber(metrics.w) or 1404))
    local sh = math.max(1, math.floor(tonumber(metrics.h) or 1872))
    local is_landscape = metrics.is_landscape
    if is_landscape == nil then
        is_landscape = sw > sh
    end

    local is_rtl = RenderSlots.isRtl(eff)
    local dual_mode = eff.dual_page_mode or "off"
    local dual_active = (dual_mode == "always") or (dual_mode == "landscape_auto" and is_landscape == true)
    local split_active = (not dual_active) and (eff.split_wide_pages == true)
    local cover_first = eff.cover_first ~= false

    local norm_pages = {}
    if type(pages) == "table" then
        for i = 1, #pages do
            norm_pages[i] = normalizePageDescriptor(pages[i], i)
        end
    end

    local slots = {}
    local page_to_slot = {}

    local function pushSlot(slot)
        local idx = #slots + 1
        slot.slot_index = idx
        slots[idx] = slot
        for j = 1, #slot.items do
            local p = slot.items[j].page
            if p and page_to_slot[p] == nil then
                page_to_slot[p] = idx
            end
        end
        return idx
    end

    local i = 1
    local count = #norm_pages
    while i <= count do
        local p1 = norm_pages[i]
        local is_wide_1 = p1.aspect ~= nil and p1.aspect >= spread_min

        if dual_active then
            if is_wide_1 then
                pushSlot({
                    kind = "single",
                    is_wide = true,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
                i = i + 1
            elseif cover_first and i == 1 then
                pushSlot({
                    kind = "single",
                    is_cover = true,
                    lazy_probe = (p1.aspect == nil) or nil,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
                i = i + 1
            elseif (i + 1) <= count then
                local p2 = norm_pages[i + 1]
                local is_wide_2 = p2.aspect ~= nil and p2.aspect >= spread_min
                if is_wide_2 then
                    pushSlot({
                        kind = "single",
                        lazy_probe = (p1.aspect == nil) or nil,
                        items = {
                            {
                                page = p1.number,
                                width = p1.width,
                                height = p1.height,
                                media_type = p1.media_type,
                            },
                        },
                        progress_page = p1.number,
                        label = tostring(p1.number),
                    })
                    i = i + 1
                else
                    local max_page = math.max(p1.number, p2.number)
                    pushSlot({
                        kind = "dual",
                        lazy_probe = (p1.aspect == nil or p2.aspect == nil) or nil,
                        items = {
                            {
                                page = p1.number,
                                width = p1.width,
                                height = p1.height,
                                media_type = p1.media_type,
                            },
                            {
                                page = p2.number,
                                width = p2.width,
                                height = p2.height,
                                media_type = p2.media_type,
                            },
                        },
                        progress_page = max_page,
                        label = tostring(p1.number) .. "-" .. tostring(p2.number),
                    })
                    i = i + 2
                end
            else
                pushSlot({
                    kind = "single",
                    lazy_probe = (p1.aspect == nil) or nil,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
                i = i + 1
            end
        elseif split_active and is_wide_1 and p1.aspect <= spread_max then
            local first_side = is_rtl and "right" or "left"
            local second_side = is_rtl and "left" or "right"
            if eff.reverse_split_order == true then
                first_side, second_side = second_side, first_side
            end
            pushSlot({
                kind = "split",
                items = {
                    {
                        page = p1.number,
                        half = "first",
                        side = first_side,
                        width = p1.width,
                        height = p1.height,
                        media_type = p1.media_type,
                    },
                },
                progress_page = p1.number,
                label = tostring(p1.number) .. "①",
            })
            pushSlot({
                kind = "split",
                items = {
                    {
                        page = p1.number,
                        half = "second",
                        side = second_side,
                        width = p1.width,
                        height = p1.height,
                        media_type = p1.media_type,
                    },
                },
                progress_page = p1.number,
                label = tostring(p1.number) .. "②",
            })
            i = i + 1
        else
            local emitted_strip = false
            if p1.aspect ~= nil and not is_wide_1 then
                local windows = computeTallStripWindowsIfEligible(
                    p1.width, p1.height, sw, sh, is_landscape, spread_min, tall_step
                )
                if windows then
                    local seg_total = #windows
                    for k = 1, seg_total do
                        local win = windows[k]
                        pushSlot({
                            kind = "strip",
                            strip_index = k,
                            strip_total = seg_total,
                            items = {
                                {
                                    page = p1.number,
                                    strip_y_ratio = win.y,
                                    strip_h_ratio = win.h,
                                    width = p1.width,
                                    height = p1.height,
                                    media_type = p1.media_type,
                                },
                            },
                            progress_page = p1.number,
                            label = string.format("%d(%d/%d)", p1.number, k, seg_total),
                        })
                    end
                    emitted_strip = true
                end
            end

            if not emitted_strip then
                pushSlot({
                    kind = "single",
                    is_wide = is_wide_1 or nil,
                    is_ultra_wide = (p1.aspect ~= nil and p1.aspect > spread_max) or nil,
                    lazy_probe = (p1.aspect == nil) or nil,
                    items = {
                        {
                            page = p1.number,
                            width = p1.width,
                            height = p1.height,
                            media_type = p1.media_type,
                        },
                    },
                    progress_page = p1.number,
                    label = tostring(p1.number),
                })
            end
            i = i + 1
        end
    end

    return slots, page_to_slot
end

--- Find the appropriate slot index for a physical page.
-- When `prefer_second_half == true` (reverse-turn re-anchoring), lands on the last slot
-- belonging to that physical page (e.g. `p②` for split wide pages or `p(M/M)` for strips).
function RenderSlots.findSlotForPage(slots, page_num, prefer_second_half)
    if type(slots) ~= "table" or #slots == 0 then
        return 1
    end
    local target = tonumber(page_num)
    if not target then
        return 1
    end
    local first_match = nil
    local last_match = nil
    for idx = 1, #slots do
        local slot = slots[idx]
        local matched = (slot.progress_page == target)
        if not matched and type(slot.items) == "table" then
            for j = 1, #slot.items do
                if slot.items[j].page == target then
                    matched = true
                    break
                end
            end
        end
        if matched then
            if not first_match then
                first_match = idx
            end
            last_match = idx
        end
    end
    if prefer_second_half == true and last_match then
        return last_match
    end
    if first_match then
        return first_match
    end
    return RenderSlots.clamp(math.floor(target), 1, #slots)
end

-- ============================================================================
-- 2. Pure Functions: 5 Tap-Zone Schemes + RTL Mirroring + 4 Inversions
-- ============================================================================

local function resolveTapFlipFlags(settings)
    local flip_x = RenderSlots.isRtl(settings)
    local flip_y = false
    local inv = type(settings) == "table" and settings.tap_zone_invert or "none"
    if inv == "horizontal" or inv == "both" then
        flip_x = not flip_x
    end
    if inv == "vertical" or inv == "both" then
        flip_y = not flip_y
    end
    return flip_x, flip_y
end

local function transformTapCoords(norm_x, norm_y, settings)
    local x = RenderSlots.clamp(norm_x, 0.0, 1.0)
    local y = RenderSlots.clamp(norm_y, 0.0, 1.0)
    local flip_x, flip_y = resolveTapFlipFlags(settings)
    if flip_x then
        x = 1.0 - x
    end
    if flip_y then
        y = 1.0 - y
    end
    return x, y
end

function RenderSlots.resolveTapAction(norm_x, norm_y, settings)
    local scheme = type(settings) == "table" and settings.tap_zone_scheme or "default_lr"
    local x, y = transformTapCoords(norm_x, norm_y, settings)

    if scheme == "off" then
        if x >= 0.25 and x <= 0.75 and y >= 0.25 and y <= 0.75 then
            return "menu"
        end
        return "none"
    elseif scheme == "kindle" then
        if y < 0.20 then
            return "menu"
        elseif x < 0.25 then
            return "prev"
        end
        return "next"
    elseif scheme == "l_shape" then
        if x >= (1 / 3) and x < (2 / 3) and y >= (1 / 3) and y < (2 / 3) then
            return "menu"
        elseif x >= (2 / 3) or y >= (2 / 3) then
            return "next"
        end
        return "prev"
    elseif scheme == "edge" then
        if x < 0.20 then
            return "prev"
        elseif x > 0.80 then
            return "next"
        elseif y >= 0.20 and y <= 0.80 then
            return "menu"
        end
        return "none"
    end

    -- Default: default_lr (left 1/3 prev, center 1/3 menu, right 1/3 next)
    if x < (1 / 3) then
        return "prev"
    elseif x > (2 / 3) then
        return "next"
    end
    return "menu"
end

--- Return normalized wireframe rectangles `{ x, y, w, h, action }` matching `resolveTapAction`.
function RenderSlots.getTapZoneRects(settings)
    local scheme = type(settings) == "table" and settings.tap_zone_scheme or "default_lr"
    local flip_x, flip_y = resolveTapFlipFlags(settings)

    local base
    if scheme == "off" then
        base = {
            { x = 0.25, y = 0.25, w = 0.50, h = 0.50, action = "menu" },
        }
    elseif scheme == "kindle" then
        base = {
            { x = 0.00, y = 0.00, w = 1.00, h = 0.20, action = "menu" },
            { x = 0.00, y = 0.20, w = 0.25, h = 0.80, action = "prev" },
            { x = 0.25, y = 0.20, w = 0.75, h = 0.80, action = "next" },
        }
    elseif scheme == "l_shape" then
        base = {
            { x = 0.00, y = 0.00, w = 2 / 3, h = 1 / 3, action = "prev" },
            { x = 0.00, y = 1 / 3, w = 1 / 3, h = 1 / 3, action = "prev" },
            { x = 1 / 3, y = 1 / 3, w = 1 / 3, h = 1 / 3, action = "menu" },
            { x = 2 / 3, y = 0.00, w = 1 / 3, h = 2 / 3, action = "next" },
            { x = 0.00, y = 2 / 3, w = 1.00, h = 1 / 3, action = "next" },
        }
    elseif scheme == "edge" then
        base = {
            { x = 0.00, y = 0.00, w = 0.20, h = 1.00, action = "prev" },
            { x = 0.20, y = 0.20, w = 0.60, h = 0.60, action = "menu" },
            { x = 0.80, y = 0.00, w = 0.20, h = 1.00, action = "next" },
        }
    else
        base = {
            { x = 0.00, y = 0.00, w = 1 / 3, h = 1.00, action = "prev" },
            { x = 1 / 3, y = 0.00, w = 1 / 3, h = 1.00, action = "menu" },
            { x = 2 / 3, y = 0.00, w = 1 / 3, h = 1.00, action = "next" },
        }
    end

    local out = {}
    for i = 1, #base do
        local r = base[i]
        local rx = flip_x and (1.0 - (r.x + r.w)) or r.x
        local ry = flip_y and (1.0 - (r.y + r.h)) or r.y
        out[i] = {
            x = rx,
            y = ry,
            w = r.w,
            h = r.h,
            action = r.action,
        }
    end
    return out
end

-- ============================================================================
-- 3. Pure Slot Render-Profile, Decode-Options & Lazy-Probe Geometry Helpers
-- ============================================================================

--- Build PageDataSource render profile table for a slot fetch.
-- Single-page, split, and dual slots ALL default to bypass_low_bw=true (300 PPI),
-- falling back once to bypass_low_bw=false (server JPEG transcode) on unsupported formats.
function RenderSlots.buildRenderProfile(eff, ctx)
    local cfg = type(eff) == "table" and eff or RenderSlots.DEFAULT_SETTINGS
    local c = type(ctx) == "table" and ctx or {}
    local force_transcode = c.force_transcode == true
    local bypass = not force_transcode
    local lvl_en = (cfg.level_enabled == true) or (cfg.levels_enabled == true)
    local lvl_blk = cfg.level_black ~= nil and cfg.level_black or cfg.levels_black_point
    local lvl_wht = cfg.level_white ~= nil and cfg.level_white or cfg.levels_white_point
    local lvl_ctr = cfg.level_center ~= nil and cfg.level_center or cfg.levels_gamma
    return {
        lane = c.lane or "interactive",
        bypass_low_bw = bypass,
        prefer_high_res = bypass,
        force_transcode = force_transcode,
        render_profile_gen = c.render_profile_gen,
        auto_crop = cfg.auto_crop == true,
        level_enabled = lvl_en,
        level_black = lvl_blk,
        level_white = lvl_wht,
        level_center = lvl_ctr,
        levels_enabled = lvl_en,
        levels_black_point = lvl_blk,
        levels_white_point = lvl_wht,
        levels_gamma = lvl_ctr,
        invert_colors = cfg.invert_colors == true,
        grayscale_mode = cfg.grayscale_mode == true,
        offload_plan = c.offload_plan,
        raw_cache_key = c.raw_cache_key,
    }
end

--- Build ImagePipeline.decodeAndTransform options from slot geometry and effective settings.
function RenderSlots.buildDecodeOpts(slot, item, eff, metrics, ctx)
    local cfg = type(eff) == "table" and eff or RenderSlots.DEFAULT_SETTINGS
    local m = type(metrics) == "table" and metrics or { w = 1404, h = 1872 }
    local c = type(ctx) == "table" and ctx or {}
    local spread_min = tonumber(c.spread_aspect_threshold) or DEFAULT_SPREAD_ASPECT_THRESHOLD

    local target_w = m.w
    local target_h = m.h
    if slot.kind == "dual" then
        target_w = math.max(1, math.floor(m.w / 2))
    end

    local is_color = c.is_color == true
    local want_color = is_color and (cfg.grayscale_mode ~= true)

    local half_rect = nil
    if slot.kind == "split" and (item.side == "left" or item.side == "right") then
        half_rect = {
            x = (item.side == "right") and 0.5 or 0.0,
            y = 0.0,
            w = 0.5,
            h = 1.0,
            normalized = true,
        }
    end

    local crop_rect = nil
    if slot.kind == "strip" and item.strip_y_ratio ~= nil and item.strip_h_ratio ~= nil then
        crop_rect = {
            x = 0.0,
            y = item.strip_y_ratio,
            w = 1.0,
            h = item.strip_h_ratio,
            normalized = true,
        }
    end

    local rotate_deg = 0
    if cfg.rotate_wide_pages == true and slot.kind == "single" then
        local iw = tonumber(item.width) or 0
        local ih = tonumber(item.height) or 0
        if iw > 0 and ih > 0 and (iw / ih) >= spread_min then
            local rev_rot = (cfg.rotate_wide_180 == true) or (cfg.rotate_wide_reverse == true)
            rotate_deg = rev_rot and 270 or 90
        end
    end

    local lvl_en = (cfg.level_enabled == true) or (cfg.levels_enabled == true)
    local lvl_blk = cfg.level_black ~= nil and cfg.level_black or (cfg.levels_black_point or 12)
    local lvl_wht = cfg.level_white ~= nil and cfg.level_white or (cfg.levels_white_point or 88)
    local lvl_ctr = cfg.level_center ~= nil and cfg.level_center or (cfg.levels_gamma or 46)
    local inv_col = cfg.invert_colors == true

    return {
        max_w = target_w,
        max_h = target_h,
        fit_max_w = target_w,
        fit_max_h = target_h,
        target_w = target_w,
        target_h = target_h,
        screen_w = m.w,
        screen_h = m.h,
        slot_kind = slot.kind,
        half = item.half,
        side = item.side,
        half_rect = half_rect,
        crop_rect = crop_rect,
        strip_y_ratio = item.strip_y_ratio,
        strip_h_ratio = item.strip_h_ratio,
        scale_type = cfg.scale_type,
        auto_crop = cfg.auto_crop == true,
        rotate_deg = rotate_deg,
        rotate_wide_pages = cfg.rotate_wide_pages == true,
        rotate_wide_reverse = (cfg.rotate_wide_180 == true) or (cfg.rotate_wide_reverse == true),
        levels = {
            level_enabled = lvl_en,
            level_black = lvl_blk,
            level_white = lvl_wht,
            level_center = lvl_ctr,
            invert = inv_col,
        },
        levels_enabled = lvl_en,
        levels_black_point = lvl_blk,
        levels_white_point = lvl_wht,
        levels_gamma = lvl_ctr,
        invert_colors = inv_col,
        grayscale_mode = cfg.grayscale_mode == true,
        want_color = want_color,
        is_high_ram = c.is_high_ram == true,
        is_ultra_low_ram = c.is_ultra_low_ram == true,
        ram_tier = c.ram_tier,
        lowmem_output_bytes = c.lowmem_output_bytes,
        lowmem_work_max_bytes = c.lowmem_work_max_bytes,
        is_color_screen = is_color,
        device = c.device,
        applied_ops = c.applied_ops,
        server_orig_size = c.server_orig_size,
        server_orig_crop_rect = c.server_orig_crop_rect,
        media_type = item.media_type,
    }
end

--- Determine whether newly probed image dimensions require rebuilding RenderSlots.
-- Accepts both `shouldRebuildAfterLazyProbe(slot, probed_w, probed_h, cfg, screen_metrics, opts)`
-- and legacy `shouldRebuildAfterLazyProbe(probed_w, probed_h, cfg, opts)`.
function RenderSlots.shouldRebuildAfterLazyProbe(slot, probed_w, probed_h, cfg, screen_metrics, opts)
    local pw, ph, eff_in, metrics_in, options
    if type(slot) == "number" then
        pw, ph, eff_in, options = slot, probed_w, probed_h, cfg
        metrics_in = type(options) == "table" and options.screen_metrics or nil
    else
        pw, ph, eff_in, metrics_in, options = probed_w, probed_h, cfg, screen_metrics, opts
    end
    if type(pw) ~= "number" or type(ph) ~= "number" or pw <= 0 or ph <= 0 then
        return false
    end
    local eff = RenderSlots.mergeDefaults(eff_in)
    local o = type(options) == "table" and options or {}
    local metrics = type(metrics_in) == "table" and metrics_in or {}
    local sw = math.max(1, math.floor(tonumber(metrics.w) or 1404))
    local sh = math.max(1, math.floor(tonumber(metrics.h) or 1872))
    local is_landscape = metrics.is_landscape
    if is_landscape == nil then
        is_landscape = sw > sh
    end
    local spread_min = tonumber(o.spread_aspect_threshold) or DEFAULT_SPREAD_ASPECT_THRESHOLD
    local spread_max = tonumber(o.spread_max_aspect) or DEFAULT_SPREAD_MAX_ASPECT
    local tall_step = tonumber(o.tall_strip_step_ratio) or DEFAULT_TALL_STRIP_STEP_RATIO

    local aspect = pw / ph
    local dual_mode = eff.dual_page_mode or "off"
    local dual_active = (dual_mode == "always") or (dual_mode == "landscape_auto" and is_landscape == true)

    if dual_active then
        return aspect >= spread_min
    end
    if eff.split_wide_pages == true and aspect >= spread_min and aspect <= spread_max then
        return true
    end
    return computeTallStripWindowsIfEligible(pw, ph, sw, sh, is_landscape, spread_min, tall_step) ~= nil
end

return RenderSlots
