-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Cross-platform direct-launch trigger (Kobo NickelMenu / Kindle KUAL),
-- process-lifetime session state, exit routing, and safe file-shortcut provider spec.

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = (ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs) or nil

local Storage = require("storage")

local Launcher = {}

-- Locked by docs/DECISIONS.md (AT-08): one-shot autolaunch freshness ceiling.
Launcher.AUTOLAUNCH_MAX_AGE_SEC = 120

Launcher.NICKELMENU_DIR = "/mnt/onboard/.adds/nm"
Launcher.NICKELMENU_FILE = "/mnt/onboard/.adds/nm/mangaalpha"
-- Explicit /bin/sh wrapper protects against FAT32 /mnt/onboard mounts lacking +x bits.
Launcher.NICKELMENU_ENTRY = table.concat({
    "menu_item :main :MangaAlpha :cmd_spawn :quiet:",
    "mkdir -p /mnt/onboard/.adds/koreader/settings && ",
    "touch /mnt/onboard/.adds/koreader/settings/mangaalpha.autolaunch && ",
    "exec /bin/sh /mnt/onboard/.adds/koreader/koreader.sh /mnt/onboard\n",
})

-- Process-lifetime session state preserved across FileManager <-> ReaderUI rebuilds.
Launcher.state = {
    direct_launch = false,
    return_to_bookshelf = false,
    env_consumed = false,
}

local function trimTrailingSlashes(path)
    if type(path) ~= "string" then
        return ""
    end
    if path == "/" then
        return "/"
    end
    local trimmed = path:gsub("/+$", "")
    if trimmed == "" and path:sub(1, 1) == "/" then
        return "/"
    end
    return trimmed
end

local function parentDir(path)
    if type(path) ~= "string" or path == "" then
        return "."
    end
    local clean = trimTrailingSlashes(path)
    if clean == "/" then
        return "/"
    end
    local parent = clean:match("^(.*)/[^/]+$")
    if not parent then
        return "."
    end
    if parent == "" then
        return "/"
    end
    return parent
end

local function getDevice(opts)
    if opts and opts.device ~= nil then
        return opts.device or nil
    end
    local ok, dev = pcall(require, "device")
    if ok and type(dev) == "table" then
        return dev
    end
    return nil
end

local function getFfiUtil(opts)
    if opts and opts.ffi_util ~= nil then
        return opts.ffi_util or nil
    end
    local ok, ffi_util = pcall(require, "ffi/util")
    if ok and type(ffi_util) == "table" then
        return ffi_util
    end
    return nil
end

local function getNickelMenuDir(opts)
    if opts and type(opts.nm_dir) == "string" and opts.nm_dir ~= "" then
        return trimTrailingSlashes(opts.nm_dir)
    end
    return Launcher.NICKELMENU_DIR
end

local function getNickelMenuFile(opts)
    if opts and type(opts.nm_file) == "string" and opts.nm_file ~= "" then
        return opts.nm_file
    end
    if opts and type(opts.nm_dir) == "string" and opts.nm_dir ~= "" then
        return trimTrailingSlashes(opts.nm_dir) .. "/mangaalpha"
    end
    return Launcher.NICKELMENU_FILE
end

function Launcher.getState()
    return Launcher.state
end

function Launcher.resetState()
    Launcher.state.direct_launch = false
    Launcher.state.return_to_bookshelf = false
    Launcher.state.env_consumed = false
    return Launcher.state
end

function Launcher.setReturnToBookshelf(enabled)
    Launcher.state.return_to_bookshelf = enabled == true
    return Launcher.state.return_to_bookshelf
end

function Launcher.consumeReturnToBookshelf()
    local should_return = Launcher.state.return_to_bookshelf == true
    Launcher.state.return_to_bookshelf = false
    return should_return
end

function Launcher.isDirectLaunch()
    return Launcher.state.direct_launch == true
end

function Launcher.getAutolaunchFlagPath(opts)
    if opts and type(opts.flag_path) == "string" and opts.flag_path ~= "" then
        return opts.flag_path
    end
    return Storage.getSettingsDir(opts) .. "/mangaalpha.autolaunch"
end

function Launcher.consumeDirectLaunch(opts)
    opts = opts or {}
    local now = opts.now
    if now == nil then
        if type(opts.now_fn) == "function" then
            now = opts.now_fn()
        else
            now = os.time()
        end
    end
    local max_age = opts.max_age_sec or Launcher.AUTOLAUNCH_MAX_AGE_SEC
    local stat_fn = opts.stat_fn or (lfs and lfs.attributes)
    local remove_fn = opts.remove_fn or os.remove
    local getenv_fn = opts.getenv or os.getenv

    -- 1. One-shot flag file (consumed & deleted immediately before evaluating freshness
    --    to prevent startup crash or KOReader RC=85 restart loops).
    local ok_flag_path, flag_path = pcall(Launcher.getAutolaunchFlagPath, opts)
    if ok_flag_path and type(flag_path) == "string" and stat_fn then
        local attr = stat_fn(flag_path)
        if attr then
            local mtime = attr.modification
            remove_fn(flag_path)
            local ffi_util = getFfiUtil(opts)
            if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
                pcall(ffi_util.fsyncDirectory, parentDir(flag_path))
            end

            -- Allow up to 5s clock/FAT32 2-second mtime rounding skew, while still rejecting genuine future timestamps.
            if type(mtime) ~= "number" or mtime > (now + 5) then
                return false, "future_flag"
            end
            local age = math.max(0, now - mtime)
            if age <= max_age then
                Launcher.state.direct_launch = true
                return true, "flag_file"
            end
            return false, "stale_flag"
        end
    end

    -- 2. Environment variable trigger guarded by one-shot latch against in-process re-entry.
    if not Launcher.state.env_consumed and getenv_fn("MANGAALPHA_AUTO_LAUNCH") == "1" then
        Launcher.state.env_consumed = true
        Launcher.state.direct_launch = true
        return true, "env"
    end

    return false, nil
end

function Launcher.resolveExitAction(opts)
    opts = opts or {}
    if opts.switch_to_koreader == true then
        Launcher.state.direct_launch = false
        return "return_fm"
    end
    if Launcher.state.direct_launch == true and opts.exit_to_native ~= false then
        return "quit_host"
    end
    return "return_fm"
end

-- INVARIANT(§1.6): Device:isKobo() MUST be called with colon + parentheses (truthy if uncalled).
function Launcher.isNickelMenuSupported(opts)
    opts = opts or {}
    local is_kobo
    if opts.is_kobo ~= nil then
        is_kobo = opts.is_kobo == true
    else
        local device = getDevice(opts)
        is_kobo = type(device) == "table"
            and type(device.isKobo) == "function"
            and device:isKobo() == true
    end
    if not is_kobo then
        return false
    end
    if not lfs then
        return false
    end
    local nm_dir = getNickelMenuDir(opts)
    return lfs.attributes(nm_dir, "mode") == "directory"
end

function Launcher.isNickelMenuInstalled(opts)
    if not lfs then
        return false
    end
    local nm_file = getNickelMenuFile(opts)
    return lfs.attributes(nm_file, "mode") == "file"
end

-- INVARIANT(§1.4): Atomically write dedicated NickelMenu drop-in without touching sibling user configs.
function Launcher.installNickelMenu(opts)
    opts = opts or {}
    if not Launcher.isNickelMenuSupported(opts) then
        return false, "nickelmenu_unsupported"
    end
    local nm_file = getNickelMenuFile(opts)
    local entry = opts.entry or Launcher.NICKELMENU_ENTRY
    local storage = opts.storage or Storage
    return storage.atomicWriteFile(nm_file, entry, opts)
end

function Launcher.uninstallNickelMenu(opts)
    opts = opts or {}
    local nm_file = getNickelMenuFile(opts)
    if lfs and not lfs.attributes(nm_file) then
        return true, nil
    end
    local remove_fn = opts.remove_fn or os.remove
    local ok, err = remove_fn(nm_file)
    if not ok then
        return false, err or "remove_failed"
    end
    local ffi_util = getFfiUtil(opts)
    if ffi_util and type(ffi_util.fsyncDirectory) == "function" then
        pcall(ffi_util.fsyncDirectory, parentDir(nm_file))
    end
    return true, nil
end

function Launcher.buildShortcutProviderSpec(plugin_name)
    return {
        provider_name = "MangaAlpha",
        provider = plugin_name,
        order = 30,
        disable_file = true,
        disable_type = false,
        enabled_func = function()
            return false
        end,
    }
end

return Launcher
