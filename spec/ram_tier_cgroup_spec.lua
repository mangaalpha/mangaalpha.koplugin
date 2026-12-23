-- 3-tier RAM adaptation (<384 MiB ultra_low / 384..767 MiB low / >=768 MiB high)
-- and Linux cgroup v2 / cgroup v1 / KOREADER_SIM_RAM_MB awareness contract tests.

local ok_ko_lfs, ko_lfs = pcall(require, "libs/libkoreader-lfs")
local ok_std_lfs, std_lfs = pcall(require, "lfs")
local lfs = assert((ok_ko_lfs and ko_lfs) or (ok_std_lfs and std_lfs), "lfs required for cgroup fixture tests")

local RenderSlots = require("reader.render_slots")
local StreamReader = require("reader.stream_reader")
local HttpWorker = require("http_worker")
local ApiClient = require("api_client")
local ImagePipeline = require("reader.image_pipeline")

local function mkdirP(dir)
    local clean = dir:gsub("/+$", "")
    local attr = lfs.attributes(clean)
    if attr and attr.mode == "directory" then
        return
    end
    local parent = clean:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and parent ~= clean then
        mkdirP(parent)
    end
    assert(lfs.mkdir(clean))
end

local function writeFile(path, content)
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" then
        mkdirP(parent)
    end
    local fh = assert(io.open(path, "wb"))
    assert(fh:write(content))
    fh:close()
end

local function removeRecursive(path)
    local attr = lfs.attributes(path)
    if not attr then
        return
    end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                removeRecursive(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local tmp_seq = 0
local function makeTempDir()
    tmp_seq = tmp_seq + 1
    local dir = "/tmp/mangaalpha_ramtier_" .. tostring(os.time()) .. "_" .. tostring(tmp_seq)
    removeRecursive(dir)
    mkdirP(dir)
    return dir
end

local function makePngHeaderBytes(w, h)
    local function u32be(n)
        return string.char(
            math.floor(n / 16777216) % 256,
            math.floor(n / 65536) % 256,
            math.floor(n / 256) % 256,
            n % 256
        )
    end
    -- PNG signature + IHDR chunk header with target dimensions (sufficient for probeDimensions)
    return "\137PNG\r\n\026\n" .. u32be(13) .. "IHDR" .. u32be(w) .. u32be(h) .. "\008\000\000\000\000\000\000\000\000"
end

local function makeMockBb(w, h, bpp)
    local bb = {
        w = w,
        h = h,
        bpp = bpp or 1,
        free_count = 0,
        data = {},
    }
    function bb:getWidth()
        return self.w
    end
    function bb:getHeight()
        return self.h
    end
    function bb:getBpp()
        return (self.bpp or 1) * 8
    end
    function bb:free()
        self.free_count = self.free_count + 1
    end
    return bb
end

local function loadMainWithMocks()
    local saved = {}
    local mock_modules = {
        ["dispatcher"] = { registerAction = function() end },
        ["document/documentregistry"] = { addProvider = function() end },
        ["ui/widget/infomessage"] = { new = function(_self, o) return o end },
        ["ui/network/manager"] = { isConnected = function() return false end },
        ["ui/uimanager"] = { nextTick = function() end, show = function() end },
        ["ui/widget/container/widgetcontainer"] = {
            extend = function(_self, tbl)
                local cls = tbl or {}
                cls.__index = cls
                function cls:new(o)
                    return setmetatable(o or {}, cls)
                end
                return cls
            end,
        },
        ["gettext"] = function(s) return s end,
    }
    for name, mod in pairs(mock_modules) do
        saved[name] = package.loaded[name]
        package.loaded[name] = mod
    end
    local prev_main = package.loaded["main"]
    package.loaded["main"] = nil
    local ok, mod = pcall(require, "main")
    package.loaded["main"] = prev_main
    for name in pairs(mock_modules) do
        package.loaded[name] = saved[name]
    end
    assert(ok, tostring(mod))
    return mod
end

describe("3-tier RAM adaptation & Linux cgroup v2/v1 awareness (WP-K2)", function()
    local tmp_dir

    before_each(function()
        tmp_dir = makeTempDir()
    end)

    after_each(function()
        removeRecursive(tmp_dir)
    end)

    it("classifies exact 3-tier boundary values (ultra_low / low / high) with all contract fields", function()
        -- Ultra-low (< 384 MiB): 160 / 256 / 383
        for _idx, mb in ipairs({ 160, 256, 383 }) do
            local info = StreamReader.detectRamTier(mb)
            assert.are.equal("ultra_low", info.tier)
            assert.are.equal(mb, info.ram_mb)
            assert.are.equal(mb, info.effective_ram_mb)
            assert.is_false(info.is_high_ram)
            assert.is_true(info.is_ultra_low_ram)
            assert.are.equal(1, info.max_workers)
            assert.are.equal(3, info.raw_cache_mb)
            assert.are.equal(3 * 1024 * 1024, info.raw_cache_bytes)
            assert.are.equal(6, info.stash_mb)
            assert.are.equal(6, info.stash_max_mb)
            assert.are.equal(6 * 1024 * 1024, info.stash_max_bytes)
            assert.are.equal(0, info.prefetch_ahead)
            assert.is_false(info.stash_sibling)
            assert.are.equal(4194304, info.lowmem_output_bytes)
            assert.are.equal(25165824, info.lowmem_work_max_bytes)
            assert.are.equal("explicit", info.source)
        end

        -- Low (384..767 MiB): 384 / 512 / 767
        for _idx, mb in ipairs({ 384, 512, 767 }) do
            local info = StreamReader.detectRamTier(mb)
            assert.are.equal("low", info.tier)
            assert.are.equal(mb, info.effective_ram_mb)
            assert.is_false(info.is_high_ram)
            assert.is_false(info.is_ultra_low_ram)
            assert.are.equal(2, info.max_workers)
            assert.are.equal(8, info.raw_cache_mb)
            assert.are.equal(16, info.stash_mb)
            assert.are.equal(16 * 1024 * 1024, info.stash_max_bytes)
            assert.are.equal(1, info.prefetch_ahead)
            assert.is_true(info.stash_sibling)
            assert.are.equal(8388608, info.lowmem_output_bytes)
            assert.are.equal(67108864, info.lowmem_work_max_bytes)
        end

        -- High (>= 768 MiB): 768 / 1024
        for _idx, mb in ipairs({ 768, 1024 }) do
            local info = StreamReader.detectRamTier(mb)
            assert.are.equal("high", info.tier)
            assert.are.equal(mb, info.effective_ram_mb)
            assert.is_true(info.is_high_ram)
            assert.is_false(info.is_ultra_low_ram)
            assert.are.equal(3, info.max_workers)
            assert.are.equal(24, info.raw_cache_mb)
            assert.are.equal(32, info.stash_mb)
            assert.are.equal(32 * 1024 * 1024, info.stash_max_bytes)
            assert.are.equal(2, info.prefetch_ahead)
            assert.is_true(info.stash_sibling)
            assert.are.equal(16777216, info.lowmem_output_bytes)
            assert.are.equal(67108864, info.lowmem_work_max_bytes)
        end
    end)

    it("walks cgroup v2 parent hierarchy skipping 'max' and invalid values and takes min(cgroup, MemTotal)", function()
        local cg_root = tmp_dir .. "/sys_cgroup"
        local proc_cg = tmp_dir .. "/proc_self_cgroup"
        local meminfo_file = tmp_dir .. "/proc_meminfo"

        writeFile(proc_cg, "0::/user.slice/user-1000.slice/session.scope/koreader\n")
        writeFile(meminfo_file, "MemTotal:       16777216 kB\nMemFree: 8000000 kB\n") -- 16384 MiB host
        -- Leaf is "max", parent is invalid garbage, grandparent is 160 MiB, root is 512 MiB -> min = 160 MiB!
        writeFile(cg_root .. "/memory.max", tostring(512 * 1048576) .. "\n")
        writeFile(cg_root .. "/user.slice/memory.max", tostring(1024 * 1048576) .. "\n")
        writeFile(cg_root .. "/user.slice/user-1000.slice/memory.max", tostring(160 * 1048576) .. "\n")
        writeFile(cg_root .. "/user.slice/user-1000.slice/session.scope/memory.max", "not-a-number\n")
        writeFile(cg_root .. "/user.slice/user-1000.slice/session.scope/koreader/memory.max", "max\n")

        local info = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = proc_cg,
            cgroup_root = cg_root,
            cgroup_v1_limit_path = false,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", info.tier)
        assert.are.equal(160, info.effective_ram_mb)
        assert.are.equal(160, info.cgroup_limit_mb)
        assert.are.equal(16384, info.meminfo_ram_mb)
        assert.are.equal("cgroup_v2", info.source)
        assert.is_true(info.is_ultra_low_ram)
        assert.are.equal(1, info.max_workers)

        -- When MemTotal (256 MiB) is smaller than cgroup v2 limit (512 MiB), min() picks MemTotal (256 MiB)
        writeFile(cg_root .. "/user.slice/user-1000.slice/memory.max", "max\n")
        writeFile(meminfo_file, "MemTotal:       262144 kB\n") -- 256 MiB
        local info_mem_wins = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = proc_cg,
            cgroup_root = cg_root,
            cgroup_v1_limit_path = false,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", info_mem_wins.tier)
        assert.are.equal(256, info_mem_wins.effective_ram_mb)
        assert.are.equal(512, info_mem_wins.cgroup_limit_mb)
        assert.are.equal(256, info_mem_wins.meminfo_ram_mb)
        assert.are.equal("meminfo", info_mem_wins.source)
    end)

    it("honors cgroup v1 limits < 2^60 and ignores unlimited values >= 2^60", function()
        local v1_path = tmp_dir .. "/v1_limit_in_bytes"
        local meminfo_file = tmp_dir .. "/proc_meminfo"
        writeFile(meminfo_file, "MemTotal:       2097152 kB\n") -- 2048 MiB

        -- Valid cgroup v1 cap (200 MiB < 2^60) -> ultra_low
        writeFile(v1_path, tostring(200 * 1048576) .. "\n")
        local capped = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = false,
            cgroup_v1_limit_path = v1_path,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", capped.tier)
        assert.are.equal(200, capped.effective_ram_mb)
        assert.are.equal(200, capped.cgroup_limit_mb)
        assert.are.equal(2048, capped.meminfo_ram_mb)
        assert.are.equal("cgroup_v1", capped.source)

        -- Exact 2^60 (1152921504606846976) and kernel PAGE_ALIGNED unlimited (9223372036854771712) MUST be ignored
        for _idx, unlimited in ipairs({ "1152921504606846976", "9223372036854771712" }) do
            writeFile(v1_path, unlimited .. "\n")
            local uncapped = RenderSlots.detectRamTier({
                ignore_env = true,
                proc_cgroup_path = false,
                cgroup_v1_limit_path = v1_path,
                meminfo_path = meminfo_file,
            })
            assert.are.equal("high", uncapped.tier)
            assert.are.equal(2048, uncapped.effective_ram_mb)
            assert.is_nil(uncapped.cgroup_limit_mb)
            assert.are.equal("meminfo", uncapped.source)
        end

        -- Conservative 512 MiB fallback when neither cgroup nor meminfo is readable
        local fallback = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = tmp_dir .. "/missing_cg",
            cgroup_v1_limit_path = tmp_dir .. "/missing_v1",
            meminfo_path = tmp_dir .. "/missing_meminfo",
        })
        assert.are.equal("low", fallback.tier)
        assert.are.equal(512, fallback.effective_ram_mb)
        assert.are.equal("fallback", fallback.source)
    end)

    it("walks cgroup v1 nested :memory: and multi-controller :cpu,memory: slices upward taking min < 2^60", function()
        local v1_root = tmp_dir .. "/sys_cgroup_v1_mem"
        local proc_cg = tmp_dir .. "/proc_self_cgroup_v1"
        local meminfo_file = tmp_dir .. "/proc_meminfo_v1"

        writeFile(meminfo_file, "MemTotal:       8388608 kB\n") -- 8192 MiB host

        -- Case 1: Single memory controller line (4:memory:/user.slice/user-1000.slice/session-2.scope)
        -- Leaf is unlimited (>= 2^60), parent is 512 MiB, grandparent is 192 MiB, root is 1024 MiB -> picks 192 MiB!
        writeFile(
            proc_cg,
            "11:pids:/user.slice/user-1000.slice\n"
                .. "6:memory_other:/should_ignore\n"
                .. "4:memory:/user.slice/user-1000.slice/session-2.scope\n"
        )
        writeFile(v1_root .. "/memory.limit_in_bytes", tostring(1024 * 1048576) .. "\n")
        writeFile(v1_root .. "/user.slice/memory.limit_in_bytes", tostring(192 * 1048576) .. "\n")
        writeFile(v1_root .. "/user.slice/user-1000.slice/memory.limit_in_bytes", tostring(512 * 1048576) .. "\n")
        writeFile(
            v1_root .. "/user.slice/user-1000.slice/session-2.scope/memory.limit_in_bytes",
            "9223372036854771712\n"
        )

        local nested = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = proc_cg,
            cgroup_v1_memory_root = v1_root,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", nested.tier)
        assert.are.equal(192, nested.effective_ram_mb)
        assert.are.equal(192, nested.cgroup_limit_mb)
        assert.are.equal(8192, nested.meminfo_ram_mb)
        assert.are.equal("cgroup_v1", nested.source)
        assert.is_true(nested.is_ultra_low_ram)
        assert.are.equal(1, nested.max_workers)

        -- Case 2: Multi-controller line (8:cpu,memory:/kubepods/burstable/pod42) with leaf cap 256 MiB < parent 512 MiB
        writeFile(
            proc_cg,
            "1:name=systemd:/kubepods/burstable/pod42\n"
                .. "8:cpu,memory:/kubepods/burstable/pod42\n"
        )
        writeFile(v1_root .. "/kubepods/memory.limit_in_bytes", "1152921504606846976\n") -- exact 2^60 -> ignored
        writeFile(v1_root .. "/kubepods/burstable/memory.limit_in_bytes", tostring(512 * 1048576) .. "\n")
        writeFile(v1_root .. "/kubepods/burstable/pod42/memory.limit_in_bytes", tostring(256 * 1048576) .. "\n")

        local kube = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = proc_cg,
            cgroup_v1_memory_root = v1_root,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", kube.tier)
        assert.are.equal(256, kube.effective_ram_mb)
        assert.are.equal(256, kube.cgroup_limit_mb)
        assert.are.equal("cgroup_v1", kube.source)

        -- Case 3: When MemTotal (200 MiB) is smaller than cgroup v1 slice limit (256 MiB), min() picks MemTotal
        writeFile(meminfo_file, "MemTotal:       204800 kB\n") -- 200 MiB
        local mem_smaller = RenderSlots.detectRamTier({
            ignore_env = true,
            proc_cgroup_path = proc_cg,
            cgroup_v1_memory_root = v1_root,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", mem_smaller.tier)
        assert.are.equal(200, mem_smaller.effective_ram_mb)
        assert.are.equal(256, mem_smaller.cgroup_limit_mb)
        assert.are.equal(200, mem_smaller.meminfo_ram_mb)
        assert.are.equal("meminfo", mem_smaller.source)
    end)

    it("prioritizes KOREADER_SIM_RAM_MB over cgroup and /proc/meminfo", function()
        local meminfo_file = tmp_dir .. "/proc_meminfo"
        writeFile(meminfo_file, "MemTotal:       4194304 kB\n") -- 4096 MiB

        local overridden = RenderSlots.detectRamTier({
            getenv = function(key)
                if key == "KOREADER_SIM_RAM_MB" then
                    return "160"
                end
                return nil
            end,
            proc_cgroup_path = false,
            cgroup_v1_limit_path = false,
            meminfo_path = meminfo_file,
        })
        assert.are.equal("ultra_low", overridden.tier)
        assert.are.equal(160, overridden.effective_ram_mb)
        assert.are.equal("env", overridden.source)
        assert.are.equal(1, overridden.max_workers)
    end)

    it("locks HttpWorker.Pool, ApiClient, and main.lua to 1 worker under ultra_low tier", function()
        local p_by_tier = HttpWorker.Pool.new({ ram_tier = "ultra_low", auto_detect_ram = false })
        assert.are.equal(1, p_by_tier:stats().max_workers)
        p_by_tier:closeAll()

        local p_by_flag = HttpWorker.Pool.new({ is_ultra_low_ram = true, auto_detect_ram = false })
        assert.are.equal(1, p_by_flag:stats().max_workers)
        p_by_flag:closeAll()

        local ultra_info = RenderSlots.detectRamTier(160)
        local p_by_info = HttpWorker.Pool.new({ ram_info = ultra_info, auto_detect_ram = false })
        assert.are.equal(1, p_by_info:stats().max_workers)
        p_by_info:closeAll()

        local p_low = HttpWorker.Pool.new({ ram_tier = "low", auto_detect_ram = false })
        assert.are.equal(2, p_low:stats().max_workers)
        p_low:closeAll()

        local p_high = HttpWorker.Pool.new({ ram_tier = "high", auto_detect_ram = false })
        assert.are.equal(3, p_high:stats().max_workers)
        p_high:closeAll()

        -- ApiClient forwards ultra_low tier into its owned pool
        local api = ApiClient.new({ server_url = "http://127.0.0.1:25600", ram_info = ultra_info })
        assert.are.equal(1, api.pool:stats().max_workers)
        api:close()

        -- main.lua exposes _ram_tier_info and wires 1-worker pool on 160 MiB Kindle cage
        local MangaAlpha = loadMainWithMocks()
        local plugin = MangaAlpha:new({
            ram_tier_opts = { ram_mb = 160 },
            storage = {
                loadConfig = function()
                    return { auth = { server_url = "http://127.0.0.1:25600", api_key = "k" } }
                end,
            },
        })
        plugin:init()
        assert.is_table(plugin._ram_tier_info)
        assert.are.equal("ultra_low", plugin._ram_tier_info.tier)
        assert.are.equal(1, plugin._ram_tier_info.max_workers)
        local client = plugin:_getApiClient()
        assert.is_table(client)
        assert.are.equal(1, client.pool:stats().max_workers)
        plugin:onCloseWidget()
    end)

    it("enforces 4 MiB output & 24 MiB workspace caps in ImagePipeline under ultra_low tier", function()
        -- Output budget: 2500x2500 mono = 6.25 MiB (fits 8 MiB low-RAM, exceeds 4 MiB ultra_low!)
        local ul_w, ul_h, ul_low = ImagePipeline.computeBudgetedTarget(2500, 2500, 1, "ultra_low")
        assert.is_true(ul_low)
        assert.is_true(ul_w * ul_h <= ImagePipeline.LOWMEM_OUTPUT_BYTES_ULTRA_LOW_RAM)

        local lo_w, lo_h, lo_low = ImagePipeline.computeBudgetedTarget(2500, 2500, 1, false)
        assert.is_false(lo_low)
        assert.are.equal(2500, lo_w)
        assert.are.equal(2500, lo_h)

        -- Display viewport upscaling (Step 6) also respects 4 MiB output cap in ultra_low
        local dw, dh = ImagePipeline.computeDisplayTarget(1000, 1000, 4, { ram_tier = "ultra_low" }, 2000, 2000, "fit_screen")
        assert.is_true(dw * dh * 4 <= ImagePipeline.LOWMEM_OUTPUT_BYTES_ULTRA_LOW_RAM)

        -- Workspace cap: 3000x3000 PNG has 4bpp work = 36 MiB (> 24 MiB ultra_low, <= 64 MiB low/high)
        local big_png = makePngHeaderBytes(3000, 3000)
        local bb_ul, meta_ul, err_ul = ImagePipeline.decodeAndTransform(big_png, {
            want_color = false,
            is_ultra_low_ram = true,
        })
        assert.is_nil(bb_ul)
        assert.is_nil(meta_ul)
        assert.are.equal("image_exceeds_work_memory_cap", err_ul)

        -- Explicit lowmem_work_max_bytes override also clamps workspace budget cleanly
        local med_png = makePngHeaderBytes(2000, 2000) -- 16 MiB work
        local bb_ov, meta_ov, err_ov = ImagePipeline.decodeAndTransform(med_png, {
            want_color = false,
            lowmem_work_max_bytes = 8 * 1024 * 1024,
        })
        assert.is_nil(bb_ov)
        assert.is_nil(meta_ov)
        assert.are.equal("image_exceeds_work_memory_cap", err_ov)
    end)

    it("enforces zero prefetch, no sibling-half pre-stash, and aggressive explicit free on turn in ultra_low MangaReader", function()
        local fetched_lanes = {}
        local decoded_sides = {}
        local created_bbs = {}

        local page_source = {
            getManifest = function(_self, book_id, cb)
                cb(true, {
                    book_id = book_id,
                    total_pages = 3,
                    pages = {
                        { number = 1, width = 2000, height = 1200 }, -- wide split page
                        { number = 2, width = 1000, height = 1400 },
                        { number = 3, width = 1000, height = 1400 },
                    },
                })
            end,
            fetchSlotBytes = function(_self, _book_id, item, profile, cb)
                fetched_lanes[#fetched_lanes + 1] = { page = item.page, lane = profile.lane }
                cb(true, "RAW_BYTES_P" .. tostring(item.page), { bypass_low_bw = true })
            end,
            cancelPrefetch = function() end,
        }

        local fake_pipeline = {
            decodeAndTransform = function(_bytes, dec_opts)
                assert.is_true(dec_opts.is_ultra_low_ram)
                assert.are.equal("ultra_low", dec_opts.ram_tier)
                assert.are.equal(4194304, dec_opts.lowmem_output_bytes)
                assert.are.equal(25165824, dec_opts.lowmem_work_max_bytes)
                decoded_sides[#decoded_sides + 1] = dec_opts.side or "single"
                local bb = makeMockBb(800, 1200, 1)
                created_bbs[#created_bbs + 1] = bb
                return bb, { orig_w = 800, orig_h = 1200, width = 800, height = 1200 }
            end,
        }

        local reader = StreamReader.MangaReader:new({
            book = { id = "book-ul-1", title = "UltraLow Test" },
            ram_mb = 160,
            page_source = page_source,
            image_pipeline = fake_pipeline,
            chrome = false,
            swipe_governor = false,
            reader_settings = {
                getEffective = function()
                    return {
                        reading_mode = "default_rtl",
                        split_wide_pages = true,
                        dual_page_mode = "off",
                        keep_wifi_alive = false,
                        lockscreen_manga_cover = false,
                    }
                end,
                getRenderProfileGen = function()
                    return 1
                end,
            },
            screen = {
                getWidth = function() return 800 end,
                getHeight = function() return 1200 end,
            },
            ui_manager = {
                show = function() end,
                setDirty = function() end,
                scheduleIn = function() end,
                unschedule = function() end,
            },
        })

        reader:open({ auto_show = false, start_page = 1 })

        -- 1. Zero prefetch calls in ultra_low mode
        for i = 1, #fetched_lanes do
            assert.are_not.equal("prefetch", fetched_lanes[i].lane)
        end
        -- 2. Wide split page 1 decoded ONLY the active first half ("right"), NEVER sibling half ("left")!
        assert.are.same({ "right" }, decoded_sides)
        assert.are.equal(1, reader:getDecodedStashCount())
        local first_bb = created_bbs[1]
        assert.are.equal(0, first_bb.free_count)

        -- 3. Turning to next slot aggressively frees the previous slot's Blitbuffer explicitly (§1.1)
        reader:nextSlot()
        assert.are.equal(1, first_bb.free_count)
        assert.are.same({ "right", "left" }, decoded_sides)
        assert.are.equal(1, reader:getDecodedStashCount())
        local second_bb = created_bbs[2]
        assert.are.equal(0, second_bb.free_count)

        -- 4. Turning again frees second_bb and keeps zero prefetch
        reader:nextSlot()
        assert.are.equal(1, second_bb.free_count)
        assert.are.equal(1, reader:getDecodedStashCount())
        for i = 1, #fetched_lanes do
            assert.are_not.equal("prefetch", fetched_lanes[i].lane)
        end

        reader:close()
        assert.are.equal(1, created_bbs[3].free_count)
        assert.are.equal(0, reader:getDecodedStashCount())
    end)
end)
