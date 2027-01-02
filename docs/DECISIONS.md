# MangaAlpha KOReader 决策账本（`DECISIONS.md`）

> 上栏 `UD-*` 维护者主权铁律（**AI 禁改**）；下栏 `AT-*` 强锁全部 AI 工程常量。

## 一、 用户主权决策区（UD-* · AI 禁改）

- **UD-01（全机型通用）**：按物理英寸、内存探测、驱动分流与 `FocusManager` 适配 6~10.3 寸黑白/彩墨、MTP `/mnt/us`、PocketBook、Android 与按键机，禁按单机型写死像素。
- **UD-02（AGPL-3.0 隔离）**：独立发布纯 Lua `.koplugin`（保留 `opdsforcomic`/KOReader 致谢）；与 MIT 主仓仅走 HTTP，主仓禁 `go:embed`。
- **UD-03（零改动开发与双通道页图）**：开发期零后端改动（`v0.1.0` 依托本地优先配置与 400 静默降级先行独立发版，`v0.2.0` 协同开放服务端 `koreader.*` 云同步白名单）；日常走 `/opds/v1.2/books/{id}/pages/{n}?convert=jpeg&zero_based=false&updateProgress=false`（按魔数解码，切半/双页可附 `low_bw=0`）+ 本地低内存缩放，HD 走 `/raw`，不设省流开关。
- **UD-04（诊断回传）**：脱敏环形日志与堆栈捕获，异常静默回传并支持手动上传 `POST /api/v1/eink/probe`。
- **UD-05（墨水屏在线书架、16阶视觉、直达、EPUB 与离线单卷缓存）**：采用 16 阶墨水屏灰阶层次、微圆角/细分割线与零动画设计复刻电纸书书架、多版本详情与书架设置，**严禁扫 KOReader 本地书**；主屏精简顶栏含系统状态、全局搜索胶囊及具备前光硬件时常驻直显的 `[☀ 亮度]`/`[☀ Light]` 按钮，底置 **6-Tab**（首页 / 书库 / 收藏 / 列表 / 历史 / 设置）默认 `icon_text`（上 SVG 图章+下短字+底部居中 `3dp` 短黑激活条，设置可切 `icon_only`）；支持 `MangaAlpha.mangaalpha` 与 Kobo NickelMenu / KUAL 直达；配对主推 `mangaalpha.txt`（可选 `insecure_tls=1`）导入即焚 + 手输 Key 与账密换签；砍 AI/CV 气泡与连续条漫（长竖图 85% 分段）；`v0.4.0` 起支持写入插件私有隔离目录的单卷/批量流式离线缓存（`LANE_DOWNLOAD` 单并发 `64 KiB` 流式写盘）、离线书架直读及 EPUB 离线交 `ReaderUI`（离线漫画由 `MangaReader` 打开）。
- **UD-06（墨水屏阅读器、双模底栏、三层配置与巧思）**：采用呼出顶栏（具备前光硬件时常驻直显 `[☀ 亮度]`/`[☀ Light]` + 收藏本页，禁网页阅读器按钮）、紧凑无滑块水平跳页条（RTL 镜像）、底栏 5 键（默认 `icon_text` 可切 `icon_only`，第 4 格「看大图」，5 键配语义长按快捷面板）、长按 5 项菜单、自适应零滚动 3-Tab 抽屉与 256B LUT 净底色阶（彩屏等比缩放）+ 反色；采用 `koreader.reader.global` / `series.<id>` / `device.<id>` 三层配置（本地优先、旧服 400 降级）；支持内存预算内放大全屏、保守裁白边、单页/切半/双页（Cover First）、四象限与点按分镜智能放大（Panel Zoom）+`/raw` 局部原图、双路径无闪扫页+`24×32` 残影全刷、实体键/遥控、默认隐藏页码与每页全刷；支持休眠漫画封面锁屏（不改宿主 `lastfile` 自动还原）、亮屏 Wi-Fi 保活、断网重试、离线直读及按 `scope_key` 隔离的进度发件箱重连回放。

## 二、 AI 工程折中透明区（AT-* · 53 常量）

| ID | 常量绑定（`file: CONST = value`） | 理由 |
| :--- | :--- | :--- |
| **AT-01** | `http_worker.lua: MAX_WORKERS_ULTRA_LOW_RAM = 1`<br>`http_worker.lua: MAX_WORKERS_LOW_RAM = 2`<br>`http_worker.lua: MAX_WORKERS_HIGH_RAM = 3`<br>`http_worker.lua: MAX_DOWNLOAD_WORKERS = 1` | Ultra-Low 1 / Low 1+1 / High 2+1 防 COW；download 限 1 |
| **AT-02** | `http_worker.lua: PIPE_POLL_BUDGET_SEC = 0.002`<br>`http_worker.lua: STREAM_SINK_CHUNK_BYTES = 65536` | 全池 `2ms` 排空；`64K` 流式写盘 `O(1)` |
| **AT-03** | `reader/image_pipeline.lua: LOWMEM_OUTPUT_BYTES_ULTRA_LOW_RAM = 4194304`<br>`reader/image_pipeline.lua: LOWMEM_OUTPUT_BYTES_LOW_RAM = 8388608`<br>`reader/image_pipeline.lua: LOWMEM_OUTPUT_BYTES_HIGH_RAM = 16777216`<br>`reader/image_pipeline.lua: LOWMEM_WORK_MAX_BYTES_ULTRA_LOW_RAM = 25165824`<br>`reader/image_pipeline.lua: LOWMEM_WORK_MAX_BYTES = 67108864` | `w*h*bpp` 防 OOM（Ultra-Low 4M/24M，常规 8M/16M/64M） |
| **AT-04** | `reader/stream_reader.lua: RAW_CACHE_MB_ULTRA_LOW_RAM = 3`<br>`reader/stream_reader.lua: RAW_CACHE_MB_LOW_RAM = 8`<br>`reader/stream_reader.lua: RAW_CACHE_MB_HIGH_RAM = 24`<br>`reader/stream_reader.lua: ULTRA_LOW_RAM_TIER_THRESHOLD_MB = 384`<br>`reader/stream_reader.lua: RAM_TIER_THRESHOLD_MB = 768` | 纯内存预取；`<384M` Ultra-Low / `<768M` Low-RAM |
| **AT-05** | `reader/stream_reader.lua: SPREAD_ASPECT_THRESHOLD = 1.15`<br>`reader/stream_reader.lua: SPREAD_MAX_ASPECT = 2.1`<br>`reader/stream_reader.lua: TALL_STRIP_STEP_RATIO = 0.85` | `>=1.15` 宽图（切半 `<=2.1`）；长图 85% |
| **AT-06** | `ui/widgets.lua: COVER_REFRESH_COALESCE_SEC = 0.20`<br>`ui/widgets.lua: COVER_REFRESH_MAX_WAIT_SEC = 0.45`<br>`storage.lua: COVER_DISK_CACHE_MAX_BYTES = 33554432` | `200/450ms` 合并；32M 隐盘缓禁 `/tmp` |
| **AT-07** | `diag_logger.lua: DIAG_MAX_REPORT_BYTES = 49152`<br>`diag_logger.lua: DIAG_MAX_JSON_PAYLOAD_BYTES = 63488`<br>`diag_logger.lua: DIAG_CRASH_LOG_TAIL_BYTES = 16384`<br>`diag_logger.lua: DIAG_AUTO_REPORT_COOLDOWN_SEC = 60` | 48K+62K 防 413 + 16K 尾段 + 60s 冷却 |
| **AT-08** | `launcher.lua: AUTOLAUNCH_MAX_AGE_SEC = 120` | 直达超 120s 丢弃防死循环 |
| **AT-09** | `reader/quadrant_zoom.lua: QUAD_ZOOM_OVERLAP_RATIO = 0.12` | 四象限 12% 重叠带 |
| **AT-10** | `reader/eink_swipe_governor.lua: GHOSTING_GRID_W = 24`<br>`reader/eink_swipe_governor.lua: GHOSTING_GRID_H = 32`<br>`reader/eink_swipe_governor.lua: GHOSTING_DECAY_GAMMA = 0.62`<br>`reader/eink_swipe_governor.lua: GHOSTING_DRIFT_EPSILON = 0.014`<br>`reader/eink_swipe_governor.lua: GHOSTING_MASKING_BETA = 9.0`<br>`reader/eink_swipe_governor.lua: GHOSTING_PEAK_THRESHOLD = 0.34`<br>`reader/eink_swipe_governor.lua: GHOSTING_GLOBAL_THRESHOLD = 0.14`<br>`reader/eink_swipe_governor.lua: GHOSTING_HARD_MAX_PAGES = 36`<br>`reader/eink_swipe_governor.lua: SWIPE_STRIPS_NON_MTK = 8`<br>`reader/eink_swipe_governor.lua: SWIPE_STRIP_INTERVAL_US = 24000` | `24×32` 残影 + 非 MTK 8 条 24ms 扫页 |
| **AT-11** | `reader/native_epub_bridge.lua: EPUB_CACHE_MIN_FREE_MARGIN_BYTES = 33554432`<br>`reader/native_epub_bridge.lua: READER_PROGRESS_DEBOUNCE_SEC = 10` | EPUB 留 32M；10s 防抖回写 |
| **AT-12** | `http_worker.lua: WIFI_KEEPALIVE_INTERVAL_SEC = 90`<br>`http_worker.lua: WIFI_KEEPALIVE_IDLE_THRESHOLD_SEC = 75` | 亮屏心跳（75s 内活跃跳过）< KOReader `150s` 空闲关 Wi-Fi 周期，休眠零唤醒 |
| **AT-13** | `net/proxy_tunnel.lua: PROXY_AUTO_PROBE_TIMEOUT_SEC = 2.5`<br>`net/proxy_tunnel.lua: PROXY_AUTO_PROBE_TTL_SEC = 60`<br>`net/proxy_tunnel.lua: PROXY_HANDSHAKE_TIMEOUT_SEC = 5` | 自动代理 `/health` 2.5s 快探 + 60s 缓存 + 5s 隧道握手超时 |
| **AT-14** | `reader/offload_client.lua: DEVICE_ID_MAX_LEN = 64` | `koreader.reader.device.<deviceId>` 键长上限与清洗边界 |
| **AT-15** | `remote_control.lua: REMOTE_MAX_REL_STEP = 50` | 外部远程单次相对翻页步数上限防异常刷屏 |
| **AT-16** | `storage.lua: ORPHAN_PART_MAX_AGE_SEC = 3600` | 孤儿未完成 .part 临时文件默认过期清扫时长（秒） |
| **AT-17** | `offline/offline_store.lua: OFFLINE_MIN_FREE_MARGIN_BYTES = 33554432`<br>`offline/offline_downloader.lua: OFFLINE_PROGRESS_THROTTLE_SEC = 0.12` | 离线缓存留 32M 安全裕量；下载进度源头节流 `<= 10 Hz` 且保首尾帧 |
| **AT-18** | `reader/panel_zoom.lua: PANEL_DETECT_MAX_SIDE = 768`<br>`reader/png_band_decoder.lua: STREAM_PNG_BAND_BYTES = 4194304`<br>`reader/png_band_decoder.lua: STREAM_PNG_MAX_PIXELS = 536870912` | 分镜连通域检测长边上限 `768`（`<0.5 MiB`）；超大 PNG `4 MiB` 水平条带与 `512 Mpx` 上限保护 |
