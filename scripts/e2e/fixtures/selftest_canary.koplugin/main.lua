-- MangaAlpha Stage-A SelfTest Canary Plugin (AGPL-3.0)
-- Minimal real KOReader plugin fixture for zero-mock E2E harness verification.

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local http = require("socket.http")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")

local Screen = Device.screen

local CANARY_BANNER = "MANGAALPHA HARNESS SELFTEST CANARY OK"

local function readTriggerFile(path)
    local fh = io.open(path, "rb")
    if not fh then
        return nil
    end
    local content = fh:read("*a")
    fh:close()
    if type(content) ~= "string" then
        return nil
    end
    local cfg = {}
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        local k, v = line:match("^%s*([A-Za-z0-9_]+)%s*=%s*(.-)%s*$")
        if k and v then
            cfg[k] = v
        end
    end
    return cfg
end

local function loadCanaryConfig(plugin_path)
    local cfg = {
        server_url = os.getenv("MA_E2E_SERVER_URL") or "",
        inject_crash = os.getenv("MA_SELFTEST_INJECT_CRASH") or "",
        inject_missing_char = os.getenv("MA_SELFTEST_INJECT_MISSING_CHAR") or "",
        autoshow = os.getenv("MA_SELFTEST_AUTOSHOW") or "",
    }
    local candidates = {
        "/sdcard/koreader/mangaalpha_selftest.cfg",
        "/sdcard/mangaalpha_selftest.cfg",
    }
    if type(plugin_path) == "string" and plugin_path ~= "" then
        candidates[#candidates + 1] = plugin_path .. "/selftest.cfg"
    end
    for i = 1, #candidates do
        local fcfg = readTriggerFile(candidates[i])
        if fcfg then
            if cfg.server_url == "" and fcfg.server_url then
                cfg.server_url = fcfg.server_url
            end
            if cfg.inject_crash == "" and fcfg.inject_crash then
                cfg.inject_crash = fcfg.inject_crash
            end
            if cfg.inject_missing_char == "" and fcfg.inject_missing_char then
                cfg.inject_missing_char = fcfg.inject_missing_char
            end
            if cfg.autoshow == "" and fcfg.autoshow then
                cfg.autoshow = fcfg.autoshow
            end
            break
        end
    end
    return cfg
end

local function probeServerHealth(server_url)
    if type(server_url) ~= "string" or server_url == "" then
        return false, "no_server_url", 0
    end
    local url = server_url:gsub("/+$", "") .. "/health"
    local chunks = {}
    socketutil:set_timeout(3, 5)
    local ok, _res, code = pcall(http.request, {
        url = url,
        method = "GET",
        sink = ltn12.sink.table(chunks),
    })
    -- INVARIANT(§1.3): Always reset shared socketutil timeout outside pcall.
    socketutil:reset_timeout()
    if not ok then
        return false, "http_error:" .. tostring(_res), 0
    end
    local status = tonumber(code) or 0
    local body = table.concat(chunks)
    if status == 200 and body:find('"ok"', 1, true) then
        return true, "OK (200)", status
    end
    return false, "HTTP_" .. tostring(code), status
end

local CanaryWidget = InputContainer:extend{
    name = "selftest_canary_widget",
    covers_fullscreen = true,
}

function CanaryWidget:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.tap_count = 0
    self.health_ok = false
    self.health_status = "PENDING"
    self.rendered_text_mismatch = false
    self.expected_texts = { CANARY_BANNER, "SERVER: OK (200)", "TAPS: 0" }

    local block = math.max(36, math.floor(math.min(sw, sh) * 0.08))
    local pad = math.max(16, math.floor(math.min(sw, sh) * 0.03))
    self.calibration_blocks = {
        red = { x = pad, y = pad, w = block, h = block },
        green = { x = sw - pad - block, y = pad, w = block, h = block },
        blue = { x = pad, y = sh - pad - block, w = block, h = block },
        black = { x = sw - pad - block, y = sh - pad - block, w = block, h = block },
    }

    self.ges_events = {
        TapCanary = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = sw, h = sh },
            },
        },
    }

    self:refreshHealth()
end

function CanaryWidget:refreshHealth()
    local ok, label = probeServerHealth(self.server_url)
    self.health_ok = ok
    self.health_status = label
    self.expected_texts = {
        CANARY_BANNER,
        "SERVER: " .. tostring(label),
        "TAPS: " .. tostring(self.tap_count),
    }
    return ok, label
end

local function writeStateMarker(taps, health_status, rendered_mismatch)
    local fh = io.open("/sdcard/koreader/selftest_canary_state.txt", "wb")
    if fh then
        fh:write(string.format("taps=%d\nhealth=%s\nmismatch=%s\n",
            tonumber(taps) or 0, tostring(health_status or ""), rendered_mismatch and "1" or "0"))
        fh:close()
    end
end

function CanaryWidget:onTapCanary(_arg, _ges)
    if self.inject_crash == "1" or self.inject_crash == "tap" then
        error("MA_SELFTEST_INJECTED_CRASH: intentional tap fault injection")
    end
    self.tap_count = self.tap_count + 1
    self:refreshHealth()
    writeStateMarker(self.tap_count, self.health_status, self.rendered_text_mismatch)
    UIManager:setDirty(self, "full")
    return true
end

function CanaryWidget:paintTo(bb, x, y)
    local sw, sh = self.dimen.w, self.dimen.h
    bb:paintRect(x, y, sw, sh, Blitbuffer.COLOR_WHITE)

    if self.inject_missing_char == "1" then
        -- Fault injection mode: blank white screen + text mismatch marker.
        self.rendered_text_mismatch = true
        writeStateMarker(self.tap_count, self.health_status, true)
        return
    end

    self.rendered_text_mismatch = false
    local border = math.max(4, math.floor(math.min(sw, sh) * 0.008))
    bb:paintBorder(x, y, sw, sh, border, Blitbuffer.COLOR_BLACK, 0)

    local has_bgr = type(Device.hasBGRFrameBuffer) == "function" and Device:hasBGRFrameBuffer() or false
    local function makeColor(r, g, b)
        if has_bgr then
            return Blitbuffer.ColorRGB32(b, g, r, 255)
        end
        return Blitbuffer.ColorRGB32(r, g, b, 255)
    end

    local cb = self.calibration_blocks
    bb:paintRectRGB32(x + cb.red.x, y + cb.red.y, cb.red.w, cb.red.h, makeColor(230, 20, 20))
    bb:paintRectRGB32(x + cb.green.x, y + cb.green.y, cb.green.w, cb.green.h, makeColor(20, 210, 20))
    bb:paintRectRGB32(x + cb.blue.x, y + cb.blue.y, cb.blue.w, cb.blue.h, makeColor(20, 20, 230))
    bb:paintRect(x + cb.black.x, y + cb.black.y, cb.black.w, cb.black.h, Blitbuffer.COLOR_BLACK)

    local base_pt = math.max(12, math.min(22, math.floor(sw / 48)))
    local lines = {
        CANARY_BANNER,
        "SERVER: " .. tostring(self.health_status),
        "TAPS: " .. tostring(self.tap_count),
    }
    local cur_y = y + math.floor(sh * 0.36)
    for i = 1, #lines do
        local tw = TextWidget:new{
            text = lines[i],
            face = Font:getFace("cfont", i == 1 and base_pt or math.max(12, base_pt - 1)),
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = math.max(100, sw - 48),
        }
        local sz = tw:getSize()
        local tx = x + math.max(16, math.floor((sw - sz.w) / 2))
        tw:paintTo(bb, tx, cur_y)
        cur_y = cur_y + sz.h + math.max(18, math.floor(sh * 0.03))
        tw:free()
    end
    writeStateMarker(self.tap_count, self.health_status, false)
end

local SelfTestCanary = WidgetContainer:extend{
    name = "selftest_canary",
    is_doc_only = false,
}

function SelfTestCanary:init()
    self._cfg = loadCanaryConfig(self.path)
    if self.ui and self.ui.menu and type(self.ui.menu.registerToMainMenu) == "function" then
        self.ui.menu:registerToMainMenu(self)
    end
    if self._cfg.autoshow == "1" then
        UIManager:nextTick(function()
            self:showCanary()
        end)
    end
end

function SelfTestCanary:addToMainMenu(menu_items)
    menu_items.selftest_canary = {
        text = "SelfTest Canary",
        sorting_hint = "tools",
        callback = function()
            self:showCanary()
        end,
    }
end

function SelfTestCanary:showCanary(override_cfg)
    local cfg = loadCanaryConfig(self.path)
    if type(override_cfg) == "table" then
        for k, v in pairs(override_cfg) do
            cfg[k] = v
        end
    end
    if cfg.inject_crash == "1" or cfg.inject_crash == "boot" then
        error("MA_SELFTEST_INJECTED_CRASH: intentional boot fault injection")
    end
    local widget = CanaryWidget:new{
        server_url = cfg.server_url,
        inject_crash = cfg.inject_crash,
        inject_missing_char = cfg.inject_missing_char,
    }
    self.active_widget = widget
    UIManager:show(widget)
    return widget
end

return SelfTestCanary
