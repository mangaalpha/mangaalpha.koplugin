# `reader/` Sub-Agent Rules（流式漫画阅读器与图像管线）

修改 `reader/` 下任何 Lua 模块前，必须先读本指南与 [docs/INVARIANTS.md](../docs/INVARIANTS.md)（单生产文件硬上限 **`<= 1,800` 行**）。

## 模块职责边界

| 模块 | 职责与边界 |
| :--- | :--- |
| `stream_reader.lua` | `StreamReader` 门面（保留 `AT-04`/`AT-05` 常量字面量并重导出纯函数）、`MangaReader` 生命周期、翻页/手势分发、双页零合成 `paintTo` 与销毁清理 |
| `reader_remote_and_zoom.lua` | `MangaReader` 外部遥控绑定分发（`_bindRemoteControl`）与分镜智能放大 / 四象限放大 / `/raw` 原图升级渲染混入 |
| `render_slots.lua` | 纯函数 `detectRamTier`、`isRtl`、`buildRenderSlots`（单页/切半/双页/85% 长图）与 5 套点击区方案 + RTL 镜像 + 4 向翻转计算 |
| `reader_session_io.lua` | `MangaReader` 双层缓存（`raw_cache` + `decoded_stash`）、预取、Wi-Fi 保活/重连、清单与宽图探测混入 |
| `reader_progress_and_covers.lua` | `MangaReader` 10s 进度防抖与原子发件箱回写、锁屏封面同步、423 解锁、管理员设封面与错误脱敏混入 |
| `image_pipeline.lua` | `ImagePipeline` 门面（保留 `AT-03` 常量）、FFI 库探测、魔数与头尺寸探测、解码路由、`decodeAndTransform` 与 `decodeRegionCrop` |
| `image_transforms.lua` | 字节预算与 Step 6 显示视口放大规划（`computeDisplayTarget`）、256B 色阶/反色 LUT、保守贴边裁白边、`Blitbuffer` 变换与 `safeFree` |
| `fast_gray_scaler.lua` | 无卸载 `TYPE_BB8` 定点流式 `k×k` 盒式抗摩尔纹 + 双线性快缩（仅单行 `~2~4 KiB` 缓冲）及裸灰阶条带直缩 |
| `png_band_decoder.lua` | 超 `work_max_bytes` 大尺寸灰阶 PNG `<= 4 MiB` 水平条带流式解码（先纯 Lua CRC + `libz` 预校验护盾，零 `fork()`、零 `/tmp`） |
| `image_decoders.lua` | 四大原生解码器（`libturbojpeg`、`libpng16` 校验 + 条带流/MuPDF、`libwebp`、`32 MiB` 独立 MuPDF `fz_context` 兜底） |
| `reader_chrome.lua` / `reader_bars.lua` / `reader_drawer_blocks.lua` | 唤醒顶底栏与双模 5 键 SVG 栏+5 项语义长按面板、跳页/长按/解锁弹窗与手势栈；自适应高度 3-Tab 抽屉组装 |
| `page_source.lua` / `reader_settings.lua` | `PageDataSource` 契约与远程页源（预留离线切换点）；三层配置空间（`global`/`series`/`device`）与旧服 400 本地降级 |
| `offload_client.lua` | 服务端算力卸载 v1（`eink_offload_v1`）能力解析、设备 ID 清洗、每槽卸载参数/缓存键规划与 `X-MA-*` 响应头解析 |
| `eink_swipe_governor.lua` / `quadrant_zoom.lua` / `panel_zoom.lua` / `native_epub_bridge.lua` | `24×32` 残影全刷与非 MTK 扫页治理；四象限与分镜区域 `/raw` 局部放大；低内存连通域漫画分镜智能放大（`liblept` + 纯 LuaJIT 双引擎）；在线 EPUB 移交 `ReaderUI` 与 `onEndOfBook` 续读 |

## 五条硬红线

1. **双层缓存与 `Blitbuffer` 显式释放顺序（`§1.1`）**：`raw_cache`（压缩字节）与 `decoded_stash`（已解码 `Blitbuffer`）所有权归 `MangaReader`；关闭或切页前**必须先关 `quadrant_zoom` viewport 再释放父 `Blitbuffer`**，所有正常/异常分支禁依赖 GC。
2. **缩放两段分工与实际 `bpp` 预算**：解码期 `computeBudgetedTarget` 严格 `<= 1.0`（只缩不放）；Step 6 `computeDisplayTarget` 负责满屏等比放大，且必须按实际输出像素字节（彩屏 `4bpp` `TYPE_BBRGB32` / 灰阶 `1bpp`）严守 `AT-03` 字节预算防 OOM。
3. **非 MTK 默认刷新与扫页铁律**：默认刷新策略 `every_1`（每页全刷），「分段刷新」默认 `off`；阅读器默认隐藏底部页码（`show_page_number = false`），单页请求附 `low_bw=0` 且冷门格式（AVIF/HEIC/JXL）触发一次性 `bypass_low_bw=false` JPEG 兜底。
4. **定时器与现场恢复（`§1.6`）**：`onSuspend` / 退出必退订 Wi-Fi 保活、10s 进度防抖、5s 引导等全部 `UIManager:scheduleIn` 定时器，并原子恢复原生屏保设置（零 `lastfile` 污染）。
5. **黑夜画布、反底片补偿与卸载响应头真相源**：画布必走 `Theme.readerCanvasBg`，全 5 模式（`single`/`split`/`strip`/`dual`/`quadrant_zoom`）在 `blitFrom` 后、叠层前调用零拷贝 `Theme.applyMediaInvertCompensation`；切黑夜禁清 `decoded_stash` 且不改 `eink=1&invert=1`；`eink_offload_v1` 以 `X-MA-Applied-Ops`/`X-MA-Offload-Fallback` 响应头为唯一真相源（缺头或 `Fallback=1` 全量回落本地管线）。
