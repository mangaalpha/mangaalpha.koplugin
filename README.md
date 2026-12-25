[English](README_EN.md) | 简体中文

# MangaAlpha KOReader Plugin (`mangaalpha.koplugin`)

官方通用 **KOReader** 插件，直连 [MangaAlpha](https://github.com/xJogger/MangaAlpha)（`v4.8.0+` 向下兼容，`v4.10.0+` 满血解锁自适应抗摩尔纹与服务端 16 阶抖动）在线漫画与电子书服务端，核心界面与设置项与 MangaAlpha 安卓原生墨水屏书架保持统一视觉语言。

## 快速安装（3 步上手）

1. 前往 [Releases](https://github.com/mangaalpha/mangaalpha.koplugin/releases/latest) 下载 `mangaalpha.koplugin.zip`（永久固定直链：`https://github.com/mangaalpha/mangaalpha.koplugin/releases/latest/download/mangaalpha.koplugin.zip`），可搭配 `SHA256SUMS` 校验完整性。
2. 解压得到 `mangaalpha.koplugin/` 目录，拷入设备的 `koreader/plugins/` 目录（Kobo 为 `.adds/koreader/plugins/`，Kindle 为 `extensions/koreader/plugins/` 或 `koreader/plugins/`，Android 为 `/sdcard/koreader/plugins/`）。
3. **免打字快速配对（推荐）**：在设备根目录新建 `mangaalpha.txt`，写入两行（第 1 行服务端地址，第 2 行个人 `X-API-Key`；可选附带 `insecure_tls=1` 与 `proxy_mode`/`proxy_url`/`proxy_username`/`proxy_password`），打开 KOReader 顶部菜单「工具 → MangaAlpha」即可自动导入并焚毁明文文件。

## 核心特性

- **全机型通用适配**：基于物理屏幕尺寸、真实内存探测、驱动波形分流与 `FocusManager` 按键焦点矩阵，兼容 6 寸入门机、7~8 寸主流/彩墨屏、10.3 寸 Kindle Scribe / Kobo Elipsa 大屏、PocketBook、Android 墨水屏及无触屏实体按键机。
- **纯插件级中英双语切换（零宿主污染）**：内置独立 `i18n` 引擎，在「设置 → 显示 → `语言 / Language`」支持 **`跟随系统 / 简体中文 / English`** 母语自命名即点即刷生效，绝不修改 KOReader 宿主全局语言配置，适配 6 寸窄屏与 `1.30x` 超大字号零截断自动分页。
- **全界面白天 / 黑夜模式（防双反 + 零拷贝正像补偿）**：支持「跟随系统 / 白天 / 黑夜」三档，与 KOReader 宿主夜间模式防负负得正双反，并自动对书架封面与漫画内页实施上屏后零拷贝正像补偿（与阅读器「反色模式」独立解耦）。
- **自适应抗摩尔纹与服务端 16 阶抖动（`eink_offload_v1` `pipeline_rev = 2`）**：
  - 协同 MangaAlpha `v4.10.0+`：开放四维可控参数——**算力卸载档位**（`自动 / 锐利黑白 / 平衡 / 极速 / 关`）、**抗摩尔纹**（`智能自适应 / 纯净重采样 / 强力去网 / 关`）、**服务端抖动**（`Floyd / Atkinson / Bayer / 关`，黑白屏默认开启 16 阶无损误差扩散抖动）与**线条锐化**（`标准 / 柔和 / 增强 / 关`）；
  - **新老服务端双向防糊与软硬抖动互斥**：连接未升级的老 `v4.9.0` 服务端时自动识别并注入防糊参数；连接老 `v4.8.0` 时无感降级本机管线；服务端已抖动帧自动关闭 Mk7/MTK 硬件二次抖动，本机渲染或省流 JPEG 帧自动按设备能力补齐硬件抖动。
- **纯 Lua HTTP / SOCKS5 网络代理与自动回退**：零外部二进制依赖实现 HTTP 明文、HTTP `CONNECT` + TLS 与 `SOCKS5`/`SOCKS5H`（含账密认证与自动探活回退），代理凭据仅存本机绝不上云。
- **可选外部远程翻页 / 遥控支持**：兼容 KOReader HTTP Inspector 与社区远程翻页器（默认关闭且绝不暗启 `:8080`），支持 `GotoViewRel` / `GotoView` / `GotoPage` / `FullRefresh` / 旋转事件及弹窗栈顶防穿透。
- **统一墨水屏 6-Tab 书架与低内存漫画阅读器**：
  - 纯黑白 0dp 直角零动画、零滚动自动分页 6-Tab 书架与 3-Tab 阅读设置抽屉（与安卓原生墨水屏客户端共同项分组与命名完全对齐），支持 `koreader.*` 三层配置云同步；
  - 完整支持单页 / 宽幅跨页切半 / 10 寸横屏双页（双页首页单放）/ 超长竖图 85% 分段、四象限 `/raw` 局部 HD 放大、256B LUT 净底色阶、智能残影全刷与无闪扫页、休眠漫画封面锁屏（不改宿主 `lastfile`）、亮屏 Wi-Fi 保活及在线 EPUB 移交原生 `ReaderUI` 阅读；
  - 支持 **Kobo NickelMenu** 与 `MangaAlpha.mangaalpha` 文件一步直达，内置强制脱敏一键诊断上报。

## 开源协议与跨仓边界

- 本插件采用 **`AGPL-3.0`** 开源协议（全文见 [LICENSE](LICENSE)，第三方致谢与版权说明见 [NOTICE](NOTICE)），与 KOReader 插件生态保持一致。
- 本插件为纯 Lua 独立分发包，与服务端主仓 [xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)（`MIT` 协议）严格保持跨仓独立，仅通过标准 HTTP API 通信。

## 本地开发与自检

```bash
bash scripts/verify-fast-ci.sh --no-receipt
python3 scripts/verify-dist-package.py --no-receipt
```

## 相关链接

- 服务端主仓：[xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)
- 官方文档站：[malpha.cc](https://malpha.cc)（[xJogger/MangaAlpha-docs](https://github.com/xJogger/MangaAlpha-docs)）
