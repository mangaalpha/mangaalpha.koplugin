--[[--
Live real-server E2E verification for single-page favorites inside koreader-headless.

Exercises the full plugin stack (ApiClient + HttpWorker + RemotePageSource +
StreamReader + ReaderChrome + net/page_favorites_api.lua) against a real
MangaAlpha v4.11.0+ Go server:
  1. Open a real manga book -> background GET /api/v1/books/{id}/page-favorites
  2. Paint top bar & tap "☆ 收藏本页" -> POST /api/v1/books/{id}/page-favorites
  3. Verify GET /api/v1/page-favorites, private Cache-Control & real image/thumb
     bytes, and real files persisted under <dataDir>/page-favorites/{originals,thumbs}
  4. Tap "★ 已收藏本页" -> DELETE /api/v1/page-favorites/{id}
  5. Verify GET /api/v1/page-favorites returns 0 items, GET imageUrl returns 404,
     and on-disk original + thumbnail files are cleaned up.
--]]--

local ko_root = os.getenv("KOREADER_ROOT")
local plugin_dir = os.getenv("MA_E2E_PLUGIN_DIR") or ""
if ko_root and ko_root ~= "" then
    package.path = ko_root .. "/?.lua;"
        .. ko_root .. "/common/?.lua;"
        .. ko_root .. "/frontend/?.lua;"
        .. ko_root .. "/ffi/?.lua;"
        .. package.path
    package.cpath = ko_root .. "/?.so;"
        .. ko_root .. "/common/?.so;"
        .. ko_root .. "/libs/?.so;"
        .. package.cpath
end
if plugin_dir ~= "" then
    package.path = plugin_dir .. "/?.lua;" .. package.path
end

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then
    lfs = require("lfs")
end
if ko_root and ko_root ~= "" then
    assert(lfs.chdir(ko_root), "failed to chdir into KOREADER_ROOT: " .. ko_root)
end

local ffi = require("ffi")
ffi.log = function() end
require("setupkoenv")

local TMP_DIR = (os.getenv("MA_E2E_TMP_DIR") or "/tmp"):gsub("/+$", "")
local function mkdirRecursive(dir)
    if type(dir) ~= "string" or dir == "" or dir == "." or dir == "/" then
        return true
    end
    local clean = dir:gsub("/+$", "")
    local attr = lfs.attributes(clean)
    if attr then
        return attr.mode == "directory"
    end
    local parent = clean:match("^(.*)/[^/]+$")
    if parent and parent ~= "" then
        mkdirRecursive(parent)
    end
    return lfs.mkdir(clean) ~= nil or lfs.attributes(clean, "mode") == "directory"
end
assert(mkdirRecursive(TMP_DIR), "failed to create MA_E2E_TMP_DIR: " .. TMP_DIR)

-- Bootstrap real KOReader subsystems before requiring device / UIManager / plugin modules.
_G.G_defaults = require("luadefaults"):open()
_G.G_reader_settings = require("luasettings"):open(TMP_DIR .. "/_ko_pf_settings.reader.lua")

local socket = require("socket")
local Device = require("device")
local CanvasContext = require("document/canvascontext")
CanvasContext:init(Device)
local Screen = Device.screen
local Blitbuffer = require("ffi/blitbuffer")
local UIManager = require("ui/uimanager")
UIManager:init()

local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local PageSource = require("reader.page_source")
local StreamReader = require("reader.stream_reader")
local ReaderSettings = require("reader.reader_settings")
local I18n = require("ui.i18n")

local SERVER_URL = assert(os.getenv("MA_E2E_SERVER_URL"), "MA_E2E_SERVER_URL required")
local API_KEY = assert(os.getenv("MA_E2E_API_KEY"), "MA_E2E_API_KEY required")
local BOOK_ID = assert(os.getenv("MA_E2E_BOOK_ID"), "MA_E2E_BOOK_ID required")
local DATA_DIR = assert(os.getenv("MA_E2E_DATA_DIR"), "MA_E2E_DATA_DIR required")

local function waitUntil(pool, predicate, timeout_sec, desc)
    local deadline = socket.gettime() + (timeout_sec or 15)
    while socket.gettime() < deadline do
        if pool and type(pool.pollOnce) == "function" then
            pool:pollOnce()
        end
        if predicate() then
            return true
        end
        socket.sleep(0.02)
    end
    error("timeout waiting for: " .. tostring(desc))
end

local function countFilesRecursive(dir)
    local attr = lfs.attributes(dir)
    if not attr or attr.mode ~= "directory" then
        return 0
    end
    local count = 0
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local full = dir .. "/" .. entry
            local sub = lfs.attributes(full)
            if sub then
                if sub.mode == "directory" then
                    count = count + countFilesRecursive(full)
                elseif sub.mode == "file" then
                    count = count + 1
                end
            end
        end
    end
    return count
end

local function isValidImageMagic(bytes)
    if type(bytes) ~= "string" or #bytes < 12 then
        return false
    end
    if bytes:sub(1, 3) == "\255\216\255" then
        return true -- JPEG
    end
    if bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
        return true -- PNG
    end
    if bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
        return true -- WebP
    end
    if bytes:sub(1, 4) == "GIF8" then
        return true -- GIF
    end
    return false
end

local function getHeaderCI(headers, name)
    if type(headers) ~= "table" then
        return nil
    end
    local target = string.lower(name)
    for k, v in pairs(headers) do
        if string.lower(tostring(k)) == target then
            return v
        end
    end
    return nil
end

local function syncApiGet(path)
    local res = HttpWorker.requestSync({
        url = SERVER_URL:gsub("/+$", "") .. path,
        method = "GET",
        headers = {
            ["X-API-Key"] = API_KEY,
            ["Accept"] = "*/*",
        },
        block_timeout = 10,
        total_timeout = 20,
    })
    assert(type(res) == "table", "empty HttpWorker.requestSync result for " .. path)
    return res
end

local function run()
    I18n.setLanguageMode("zh_CN")

    local storage_opts = { data_dir = TMP_DIR .. "/koplugin_pf_e2e_data" }
    local api_client = ApiClient.new({
        server_url = SERVER_URL,
        api_key = API_KEY,
        device_id = "koplugin-live-pf-e2e",
        storage_opts = storage_opts,
    })

    local auth_done = false
    api_client:checkAuthStatus(function(ok, info)
        assert(ok, "checkAuthStatus failed: " .. tostring(info))
        assert(info and info.authenticated == true, "expected authenticated API key")
        auth_done = true
    end)
    waitUntil(api_client.pool, function() return auth_done end, 10, "checkAuthStatus")

    local book_obj = nil
    api_client:getBook(BOOK_ID, function(ok, data)
        assert(ok and type(data) == "table", "getBook failed: " .. tostring(data))
        book_obj = data
    end)
    waitUntil(api_client.pool, function() return book_obj ~= nil end, 10, "getBook")

    local rs = ReaderSettings.new({ storage_opts = storage_opts })
    local page_source = PageSource.RemotePageSource.new(api_client)

    local toasts = {}
    local reader = StreamReader.new({
        book = book_obj,
        books = { book_obj },
        book_index = 1,
        series = { id = book_obj.seriesId or "s1", title = book_obj.seriesTitle or "LiveSeries" },
        api_client = api_client,
        page_source = page_source,
        reader_settings = rs,
        storage_opts = storage_opts,
        ui_manager = UIManager,
        screen = Screen,
        on_page_favorite_toast = function(msg)
            toasts[#toasts + 1] = msg
        end,
    })

    -- 1. Open book -> manifest + background GET /api/v1/books/{id}/page-favorites
    reader:open({ auto_show = false })
    waitUntil(api_client.pool, function()
        return reader._page_favorites_supported == true and #reader.slots >= 1
    end, 15, "book manifest and page favorites support probe")
    assert(not reader:isPageFavorited(1), "page 1 should not be favorited initially")

    reader.chrome:showBars()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local bb = Blitbuffer.new(sw, sh, Blitbuffer.TYPE_BB8)
    reader.chrome:paintTo(bb, 0, 0)
    assert(reader.chrome.page_favorite_button, "top bar page_favorite_button missing")
    assert(reader.chrome.page_favorite_button.text == "☆ 收藏本页",
        "unexpected initial star text: " .. tostring(reader.chrome.page_favorite_button.text))

    -- 2. Tap top-bar star -> POST /api/v1/books/{id}/page-favorites
    local toasts_before_add = #toasts
    reader.chrome.page_favorite_button.callback()
    waitUntil(api_client.pool, function()
        return #toasts > toasts_before_add
            and not (reader._page_favorites_pending and reader._page_favorites_pending[1])
    end, 15, "POST page favorite completion")

    assert(reader:isPageFavorited(1), "page 1 should be favorited after tap")
    assert(reader.chrome.page_favorite_button.text == "★ 已收藏本页",
        "unexpected favorited star text: " .. tostring(reader.chrome.page_favorite_button.text))
    assert(toasts[#toasts] == "已收藏第 1 页", "unexpected add toast: " .. tostring(toasts[#toasts]))

    -- 3. Verify real server GET /api/v1/page-favorites + thumbnail + image + disk persistence
    local list_res = syncApiGet("/api/v1/page-favorites?page=0&size=20")
    assert(list_res.ok and list_res.status == 200, "GET /api/v1/page-favorites failed: " .. tostring(list_res.status))
    local list_json = assert(ApiClient._builtinJson.decode(list_res.body), "decode page-favorites JSON failed")
    assert(tonumber(list_json.totalElements) == 1,
        "expected totalElements==1, got " .. tostring(list_json.totalElements))
    assert(type(list_json.content) == "table" and #list_json.content == 1, "expected 1 content item")
    local fav = list_json.content[1]
    assert(type(fav.id) == "string" and #fav.id >= 8, "missing favorite id")
    assert(tonumber(fav.pageNumber) == 1, "expected pageNumber==1")
    assert(fav.sourceAvailable == true, "expected sourceAvailable==true")
    assert(tonumber(fav.width) > 0 and tonumber(fav.height) > 0 and tonumber(fav.byteSize) > 0,
        "expected valid image dimensions and byteSize")

    local thumb_res = syncApiGet(fav.thumbnailUrl)
    assert(thumb_res.ok and thumb_res.status == 200, "thumbnail GET failed: " .. tostring(thumb_res.status))
    assert(isValidImageMagic(thumb_res.body), "invalid thumbnail image magic")
    local thumb_cc = tostring(getHeaderCI(thumb_res.headers, "cache-control") or "")
    assert(thumb_cc:find("private", 1, true), "thumbnail Cache-Control missing private: " .. thumb_cc)

    local img_res = syncApiGet(fav.imageUrl)
    assert(img_res.ok and img_res.status == 200, "image GET failed: " .. tostring(img_res.status))
    assert(isValidImageMagic(img_res.body), "invalid original image magic")
    assert(#img_res.body == tonumber(fav.byteSize), "image byteSize mismatch")

    local orig_dir = DATA_DIR .. "/page-favorites/originals"
    local thumb_dir = DATA_DIR .. "/page-favorites/thumbs"
    assert(countFilesRecursive(orig_dir) >= 1, "expected persisted original file under " .. orig_dir)
    assert(countFilesRecursive(thumb_dir) >= 1, "expected persisted thumb file under " .. thumb_dir)

    -- 4. Tap top-bar star again -> DELETE /api/v1/page-favorites/{id}
    local toasts_before_del = #toasts
    reader.chrome.page_favorite_button.callback()
    waitUntil(api_client.pool, function()
        return #toasts > toasts_before_del
            and not (reader._page_favorites_pending and reader._page_favorites_pending[1])
    end, 15, "DELETE page favorite completion")

    assert(not reader:isPageFavorited(1), "page 1 should be unfavorited after second tap")
    assert(reader.chrome.page_favorite_button.text == "☆ 收藏本页",
        "unexpected unfavorited star text: " .. tostring(reader.chrome.page_favorite_button.text))
    assert(toasts[#toasts] == "已取消收藏第 1 页", "unexpected remove toast: " .. tostring(toasts[#toasts]))

    -- 5. Verify server removed record, asset returns 404, and disk files cleaned up
    local list_after = syncApiGet("/api/v1/page-favorites?page=0&size=20")
    assert(list_after.ok and list_after.status == 200, "post-delete GET /api/v1/page-favorites failed")
    local after_json = assert(ApiClient._builtinJson.decode(list_after.body), "decode post-delete JSON failed")
    assert(tonumber(after_json.totalElements) == 0,
        "expected totalElements==0 after delete, got " .. tostring(after_json.totalElements))

    local img_after = syncApiGet(fav.imageUrl)
    assert(img_after.status == 404, "expected 404 on deleted favorite image, got " .. tostring(img_after.status))
    assert(countFilesRecursive(orig_dir) == 0, "expected 0 original files after delete")
    assert(countFilesRecursive(thumb_dir) == 0, "expected 0 thumb files after delete")

    bb:free()
    reader:onCloseWidget()
    api_client:close()
    HttpWorker.closeAll()

    io.stdout:write(string.format(
        "LIVE_PAGE_FAVORITES_E2E_OK book=%s fav_id=%s width=%d height=%d thumb_bytes=%d img_bytes=%d disk_cleaned=true\n",
        BOOK_ID, fav.id, tonumber(fav.width), tonumber(fav.height), #thumb_res.body, #img_res.body
    ))
    io.stdout:flush()
end

run()
