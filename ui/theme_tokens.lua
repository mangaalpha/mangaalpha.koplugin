--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

16-level e-ink grayscale semantic palette tokens, DPI-adaptive micro-radius and
3dp active indicator bar drawing primitives (UD-01, UD-05, UD-06).
Safe in both live KOReader (Color8) and offline LuaJIT/busted ("#XXXXXX").
--]]--

-- INVARIANT(§1.1, §1.6)

local existing_tokens = (type(package.loaded["ui.theme_tokens"]) == "table" and package.loaded["ui.theme_tokens"])
    or (type(package.loaded["ui/theme_tokens"]) == "table" and package.loaded["ui/theme_tokens"])
    or nil
if type(existing_tokens) == "table" then
    package.loaded["ui.theme_tokens"] = existing_tokens
    package.loaded["ui/theme_tokens"] = existing_tokens
    return existing_tokens
end

local ThemeTokens = {}

-- Semantic visual geometry & dual-mode navigation constants
ThemeTokens.SUBTLE_RADIUS = 4
ThemeTokens.PILL_RADIUS = 10
ThemeTokens.ACTIVE_BAR_H = 3
ThemeTokens.ICON_LABEL_MODES = { "icon_text", "icon_only" }
ThemeTokens.DEFAULT_ICON_LABEL_MODE = "icon_text"

-- 16-level grayscale byte maps (0x00 = pure black, 0xFF = pure white)
ThemeTokens.LIGHT_BYTES = {
    surface = 0xFF,
    surface_subtle = 0xEE,
    surface_tint = 0xDD,
    divider = 0xDD,
    border_subtle = 0xBB,
    border_strong = 0x00,
    ink_muted = 0x55,
    ink_secondary = 0x22,
    ink = 0x00,
    accent_bg = 0x00,
    accent_ink = 0xFF,
}

ThemeTokens.DARK_BYTES = {
    surface = 0x00,
    surface_subtle = 0x11,
    surface_tint = 0x22,
    divider = 0x33,
    border_subtle = 0x55,
    border_strong = 0xFF,
    ink_muted = 0xAA,
    ink_secondary = 0xDD,
    ink = 0xFF,
    accent_bg = 0xFF,
    accent_ink = 0x00,
}

local TOKEN_KEYS = {
    "surface",
    "surface_subtle",
    "surface_tint",
    "divider",
    "border_subtle",
    "border_strong",
    "ink_muted",
    "ink_secondary",
    "ink",
    "accent_bg",
    "accent_ink",
}

local BLITBUFFER_NAMED_GRAY = {
    [0xFF] = "COLOR_WHITE",
    [0xEE] = "COLOR_GRAY_E",
    [0xDD] = "COLOR_GRAY_D",
    [0xCC] = "COLOR_LIGHT_GRAY",
    [0xBB] = "COLOR_GRAY_B",
    [0xAA] = "COLOR_GRAY",
    [0x99] = "COLOR_GRAY_9",
    [0x88] = "COLOR_DARK_GRAY",
    [0x77] = "COLOR_GRAY_7",
    [0x66] = "COLOR_GRAY_6",
    [0x55] = "COLOR_GRAY_5",
    [0x44] = "COLOR_GRAY_4",
    [0x33] = "COLOR_GRAY_3",
    [0x22] = "COLOR_GRAY_2",
    [0x11] = "COLOR_GRAY_1",
    [0x00] = "COLOR_BLACK",
}

function ThemeTokens.normalizeIconLabelMode(mode)
    if mode == "icon_only" or mode == "icon_text" then
        return mode
    end
    return ThemeTokens.DEFAULT_ICON_LABEL_MODE
end

function ThemeTokens.colorForByte(byte_val, blitbuffer)
    local v = math.max(0, math.min(255, math.floor((tonumber(byte_val) or 0) + 0.5)))
    if type(blitbuffer) == "table" then
        local named_key = BLITBUFFER_NAMED_GRAY[v]
        if named_key and type(blitbuffer[named_key]) ~= "nil" then
            return blitbuffer[named_key]
        end
        if type(blitbuffer.Color8) == "function" or type(blitbuffer.Color8) == "cdata" then
            local ok, c = pcall(blitbuffer.Color8, v)
            if ok and type(c) ~= "nil" then
                return c
            end
        end
    end
    return string.format("#%02X%02X%02X", v, v, v)
end

function ThemeTokens.resolvePaletteTokens(polarity_or_dark, blitbuffer)
    local sw_dark
    if type(polarity_or_dark) == "table" then
        sw_dark = polarity_or_dark.sw_dark_ui == true
    else
        sw_dark = polarity_or_dark == true
    end
    local raw_bytes = sw_dark and ThemeTokens.DARK_BYTES or ThemeTokens.LIGHT_BYTES
    local out = {
        sw_dark_ui = sw_dark,
        bytes = {},
    }
    for i = 1, #TOKEN_KEYS do
        local k = TOKEN_KEYS[i]
        local b = raw_bytes[k]
        out.bytes[k] = b
        out[k] = ThemeTokens.colorForByte(b, blitbuffer)
    end
    return out
end

function ThemeTokens.scaleDp(dp, dpi)
    local d = tonumber(dpi) or 160
    if d < 72 then
        d = 160
    end
    return math.max(1, math.floor((tonumber(dp) or 1) * (d / 160) + 0.5))
end

function ThemeTokens.getActiveBarHeight(dpi)
    return math.max(ThemeTokens.ACTIVE_BAR_H, math.min(6, ThemeTokens.scaleDp(ThemeTokens.ACTIVE_BAR_H, dpi)))
end

-- ============================================================================
-- Drawing Primitives Attached onto Theme
-- ============================================================================

function ThemeTokens.attach(Theme, blitbuffer)
    Theme.SUBTLE_RADIUS = ThemeTokens.SUBTLE_RADIUS
    Theme.PILL_RADIUS = ThemeTokens.PILL_RADIUS
    Theme.ACTIVE_BAR_H = ThemeTokens.ACTIVE_BAR_H
    Theme.ICON_LABEL_MODES = ThemeTokens.ICON_LABEL_MODES
    Theme.DEFAULT_ICON_LABEL_MODE = ThemeTokens.DEFAULT_ICON_LABEL_MODE
    Theme.normalizeIconLabelMode = ThemeTokens.normalizeIconLabelMode

    function Theme.resolvePaletteTokens(screen)
        local pol = Theme.getPolarity(screen)
        return ThemeTokens.resolvePaletteTokens(pol, blitbuffer)
    end

    function Theme.paintSubtleDivider(bb, x, y, w, screen)
        local tokens = Theme.resolvePaletteTokens(screen)
        Theme.paintRect(bb, x, y, w, Theme.BORDER_THIN, tokens.divider)
    end

    function Theme.paintRoundedRect(bb, x, y, w, h, radius, color)
        if not bb then
            return
        end
        local rw = math.floor(w or 0)
        local rh = math.floor(h or 0)
        if rw <= 0 or rh <= 0 then
            return
        end
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        local r = math.max(0, math.min(math.floor(tonumber(radius) or 0), math.floor(rw / 2), math.floor(rh / 2)))
        if r <= 0 then
            Theme.paintRect(bb, rx, ry, rw, rh, color)
            return
        end
        local rr_fn = Theme.getMethod(bb, "paintRoundedRect")
        if rr_fn then
            pcall(rr_fn, bb, rx, ry, rw, rh, color, r)
            return
        end
        -- Safe corner-clipped fallback when mock Blitbuffer only provides paintRect.
        local trim = math.min(r, math.max(1, math.floor(math.min(rw, rh) / 4)))
        if rh > 2 * trim and rw > 2 * trim then
            Theme.paintRect(bb, rx + trim, ry, rw - 2 * trim, trim, color)
            Theme.paintRect(bb, rx, ry + trim, rw, rh - 2 * trim, color)
            Theme.paintRect(bb, rx + trim, ry + rh - trim, rw - 2 * trim, trim, color)
        else
            Theme.paintRect(bb, rx, ry, rw, rh, color)
        end
    end

    function Theme.paintRoundedBorder(bb, x, y, w, h, radius, color, border_w)
        if not bb then
            return
        end
        local rw = math.floor(w or 0)
        local rh = math.floor(h or 0)
        local bw = math.max(1, math.floor(tonumber(border_w) or Theme.BORDER_THIN))
        if rw <= 0 or rh <= 0 then
            return
        end
        local rx = math.floor(x or 0)
        local ry = math.floor(y or 0)
        local r = math.max(0, math.min(math.floor(tonumber(radius) or 0), math.floor(rw / 2), math.floor(rh / 2)))
        if r <= 0 then
            Theme.paintBorder(bb, rx, ry, rw, rh, bw, color)
            return
        end
        -- Native KOReader BlitBuffer:paintBorder(x, y, w, h, bw, color, radius, anti_alias)
        local pb_fn = Theme.getMethod(bb, "paintBorder")
        if pb_fn then
            pcall(pb_fn, bb, rx, ry, rw, rh, bw, color, r, 0)
            return
        end
        -- Safe notched-corner border fallback for offline mock Blitbuffers.
        local notch = math.min(r, 2)
        if rw <= 2 * notch or rh <= 2 * notch then
            Theme.paintBorder(bb, rx, ry, rw, rh, bw, color)
            return
        end
        Theme.paintRect(bb, rx + notch, ry, rw - 2 * notch, bw, color)
        Theme.paintRect(bb, rx + notch, ry + rh - bw, rw - 2 * notch, bw, color)
        Theme.paintRect(bb, rx, ry + notch, bw, rh - 2 * notch, color)
        Theme.paintRect(bb, rx + rw - bw, ry + notch, bw, rh - 2 * notch, color)
        -- Corner pixels bridging the 1-2px notch
        Theme.paintRect(bb, rx + 1, ry + 1, bw, bw, color)
        Theme.paintRect(bb, rx + rw - bw - 1, ry + 1, bw, bw, color)
        Theme.paintRect(bb, rx + 1, ry + rh - bw - 1, bw, bw, color)
        Theme.paintRect(bb, rx + rw - bw - 1, ry + rh - bw - 1, bw, bw, color)
    end

    function Theme.paintActiveIndicatorBar(bb, x, y, w, screen, opts)
        if not bb then
            return nil
        end
        local rw = math.floor(w or 0)
        if rw <= 0 then
            return nil
        end
        local o = type(opts) == "table" and opts or {}
        local metrics = Theme.getScreenMetrics(screen)
        local dpi = metrics and metrics.dpi or 160
        local bar_h = math.max(ThemeTokens.ACTIVE_BAR_H, math.floor(tonumber(o.height) or ThemeTokens.getActiveBarHeight(dpi)))
        local desired_w = math.floor(rw * 0.44 + 0.5)
        local min_w = math.min(24, math.max(4, rw - 4))
        local max_cap = (dpi >= 200) and math.floor(44 * (dpi / 160) + 0.5) or 44
        local max_w = math.min(max_cap, math.max(4, rw - 4))
        local bar_w = math.max(min_w, math.min(max_w, desired_w))
        local bx = math.floor((x or 0) + (rw - bar_w) / 2)
        local by = o.bottom_y and math.floor(o.bottom_y - bar_h) or math.floor(y or 0)
        local tokens = Theme.resolvePaletteTokens(screen)
        local color = type(o.color) ~= "nil" and o.color or tokens.accent_bg
        Theme.paintRect(bb, bx, by, bar_w, bar_h, color)
        return { x = bx, y = by, w = bar_w, h = bar_h, color = color }
    end
end

package.loaded["ui.theme_tokens"] = ThemeTokens
package.loaded["ui/theme_tokens"] = ThemeTokens

return ThemeTokens
