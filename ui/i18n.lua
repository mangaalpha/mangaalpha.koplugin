--[[--
MangaAlpha KOReader Plugin (AGPL-3.0)
Copyright (C) 2026 MangaAlpha Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Zero-host-pollution pure-Lua i18n kernel (`auto | zh_CN | en`):
- Avoids KOReader's `require("gettext")` table-with-__call trap by exporting
  genuine Lua functions `I18n.t` and `I18n.f` (`type(I18n.t) == "function"`).
- Never mutates host `G_reader_settings["language"]`.
- O(1) pass-through for `"zh_CN"`; table lookup via `ui/i18n_en.lua` for `"en"`.
--]]--

-- INVARIANT(§1.6)

-- Dual-path anti-split singleton guard (matches ui/theme.lua).
local existing_i18n = (type(package.loaded["ui.i18n"]) == "table" and package.loaded["ui.i18n"])
    or (type(package.loaded["ui/i18n"]) == "table" and package.loaded["ui/i18n"])
    or nil
if type(existing_i18n) == "table" then
    package.loaded["ui.i18n"] = existing_i18n
    package.loaded["ui/i18n"] = existing_i18n
    return existing_i18n
end

local I18n = {}

I18n.MODES = { "auto", "zh_CN", "en" }
I18n.DEFAULT_MODE = "auto"

local function safeRequire(mod_name)
    local ok, mod = pcall(require, mod_name)
    if ok and type(mod) ~= "nil" then
        return mod
    end
    if type(mod_name) == "string" and mod_name:find("/", 1, true) then
        local ok_dot, mod_dot = pcall(require, mod_name:gsub("/", "."))
        if ok_dot and type(mod_dot) ~= "nil" then
            return mod_dot
        end
    end
    return nil
end

local EN_DICT = safeRequire("ui.i18n_en") or safeRequire("ui/i18n_en")
if type(EN_DICT) ~= "table" then
    EN_DICT = {}
end

local current_mode = I18n.DEFAULT_MODE

local function trimStr(raw)
    if type(raw) ~= "string" then
        return ""
    end
    return raw:match("^%s*(.-)%s*$") or ""
end

local function classifyLangCode(raw)
    local clean = trimStr(raw)
    if clean == "" then
        return nil
    end
    local low = string.lower(clean)
    if low:sub(1, 2) == "zh" then
        return "zh_CN"
    end
    return "en"
end

function I18n.normalizeMode(raw)
    if type(raw) ~= "string" then
        return I18n.DEFAULT_MODE
    end
    local clean = trimStr(raw)
    if clean == "" then
        return I18n.DEFAULT_MODE
    end
    local low = string.lower(clean)
    if low == "auto" then
        return "auto"
    end
    if low == "zh_cn" or low == "zh-cn" or low == "zh" or low:sub(1, 2) == "zh" then
        return "zh_CN"
    end
    if low == "en" or low:sub(1, 3) == "en_" or low:sub(1, 3) == "en-" then
        return "en"
    end
    return I18n.DEFAULT_MODE
end

function I18n.setLanguageMode(mode)
    current_mode = I18n.normalizeMode(mode)
    return current_mode
end

function I18n.getLanguageMode()
    return current_mode
end

local function readHostSettingLanguage(reader_settings)
    local rs = reader_settings
    if rs == nil then
        return nil
    end
    local t = type(rs)
    if t ~= "table" and t ~= "userdata" and t ~= "cdata" then
        return nil
    end
    local ok_fn, read_fn = pcall(function()
        return rs.readSetting
    end)
    if not ok_fn or type(read_fn) ~= "function" then
        return nil
    end
    local ok_val, val = pcall(read_fn, rs, "language")
    if ok_val and type(val) == "string" then
        local clean = trimStr(val)
        if clean ~= "" then
            return clean
        end
    end
    return nil
end

--- Resolve effective UI language ("zh_CN" or "en") without ever writing host G_reader_settings.
-- Auto mode read-only probe order:
--   1. G_reader_settings:readSetting("language") (zh* -> zh_CN; any other non-empty incl. "C" -> en)
--   2. package.loaded["gettext"].current_lang (non-empty and ~= "C" -> zh* -> zh_CN else en)
--   3. os.getenv("KO_PLUGIN_LANG") (non-empty -> zh* -> zh_CN else en)
--   4. Default offline fallback -> "zh_CN"
function I18n.getEffectiveLanguage(opts)
    local options = type(opts) == "table" and opts or nil
    local mode = (options and options.mode ~= nil) and I18n.normalizeMode(options.mode) or current_mode
    if mode == "zh_CN" or mode == "en" then
        return mode
    end

    -- 1. Read-only G_reader_settings["language"]
    local rs
    if options and options.reader_settings ~= nil then
        rs = options.reader_settings or nil
    else
        rs = _G.G_reader_settings
    end
    local host_lang = readHostSettingLanguage(rs)
    if host_lang ~= nil then
        local resolved = classifyLangCode(host_lang)
        if resolved then
            return resolved
        end
    end

    -- 2. Read-only package.loaded["gettext"].current_lang (skip headless default "C")
    local gt
    if options and options.gettext_mod ~= nil then
        gt = options.gettext_mod or nil
    else
        gt = package.loaded["gettext"]
    end
    if type(gt) == "table" and type(gt.current_lang) == "string" then
        local gt_lang = trimStr(gt.current_lang)
        if gt_lang ~= "" and gt_lang ~= "C" and gt_lang ~= "POSIX" then
            local resolved = classifyLangCode(gt_lang)
            if resolved then
                return resolved
            end
        end
    end

    -- 3. KO_PLUGIN_LANG env override (tests & E2E)
    local env_lang = nil
    if options and options.env_lang ~= nil then
        env_lang = options.env_lang or nil
    elseif options and type(options.getenv) == "function" then
        local ok_e, v = pcall(options.getenv, "KO_PLUGIN_LANG")
        if ok_e then
            env_lang = v
        end
    elseif type(os) == "table" and type(os.getenv) == "function" then
        env_lang = os.getenv("KO_PLUGIN_LANG")
    end
    if type(env_lang) == "string" and trimStr(env_lang) ~= "" then
        local resolved = classifyLangCode(env_lang)
        if resolved then
            return resolved
        end
    end

    -- 4. Offline default fallback
    return "zh_CN"
end

--- Genuine Lua function translator (`type(I18n.t) == "function"` always).
function I18n.t(msgid)
    if type(msgid) ~= "string" or msgid == "" then
        return msgid
    end
    if I18n.getEffectiveLanguage() == "zh_CN" then
        return msgid
    end
    return EN_DICT[msgid] or msgid
end

--- Format helper equivalent to `string.format(I18n.t(fmt_msgid), ...)`.
function I18n.f(fmt_msgid, ...)
    local tpl = I18n.t(fmt_msgid)
    return string.format(tpl, ...)
end

function I18n.getEnDict()
    return EN_DICT
end

--- Autonym language selector options (title is always "语言 / Language").
function I18n.getLanguageOptions()
    return {
        { key = "auto", label = I18n.t("跟随系统") },
        { key = "zh_CN", label = "简体中文" },
        { key = "en", label = "English" },
    }
end

package.loaded["ui.i18n"] = I18n
package.loaded["ui/i18n"] = I18n

return I18n
