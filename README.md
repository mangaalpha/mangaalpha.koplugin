# MangaAlpha KOReader Plugin (`mangaalpha.koplugin`)

官方通用 **KOReader** 插件，直连 [MangaAlpha](https://github.com/xJogger/MangaAlpha)（`v4.8.0+` 开箱即用）在线漫画与电子书服务端，界面与交互 1:1 对齐 MangaAlpha 安卓电纸书专版。

## 快速安装（3 步上手）

1. 前往 [Releases](https://github.com/mangaalpha/mangaalpha.koplugin/releases/latest) 下载 `mangaalpha.koplugin.zip`（永久固定直链：`https://github.com/mangaalpha/mangaalpha.koplugin/releases/latest/download/mangaalpha.koplugin.zip`），可搭配 `SHA256SUMS` 校验完整性。
2. 解压得到 `mangaalpha.koplugin/` 目录，拷入设备的 `koreader/plugins/` 目录（Kobo 为 `.adds/koreader/plugins/`，Kindle 为 `extensions/koreader/plugins/` 或 `koreader/plugins/`，Android 为 `/sdcard/koreader/plugins/`）。
3. **免打字快速配对（推荐）**：在设备根目录新建 `mangaalpha.txt`，写入两行（第 1 行服务端地址，第 2 行个人 `X-API-Key`；自签内网 HTTPS 可附第 3 行 `insecure_tls=1`），打开 KOReader 顶部菜单「工具 → MangaAlpha」即可自动导入并焚毁明文文件。

## 核心特性

- **全机型通用适配**：基于物理屏幕尺寸、真实内存探测、驱动波形分流与 `FocusManager` 按键焦点矩阵，兼容 6 寸入门机、7~8 寸主流/彩墨屏、10.3 寸 Kindle Scribe / Kobo Elipsa 大屏、PocketBook、Android 墨水屏及无触屏实体按键机。
- **零打字快速配对**：支持全平台优盘 / MTP 根目录放入两行 `mangaalpha.txt`（服务地址 + 个人 `X-API-Key`，可选第 3 行 `insecure_tls=1`），导入后真原子落盘并自动焚毁明文；亦支持手动输入 API Key 或账号密码一键换签个人密钥。
- **一步直达入口**：
  - **Kobo NickelMenu 一步直达**：支持在 Kobo 原生主界面的 NickelMenu 菜单添加独立 `MangaAlpha` 入口，点击直接进入插件书架，退出默认直返 Kobo 原生桌面（插件内置一键安装/卸载）；Kindle KUAL 等启动器可复用同一跨平台直达机制；
  - **文件列表快捷入口**：在主目录放入 0 字节 `MangaAlpha.mangaalpha` 文件即可在 KOReader 文件列表一键直达。
- **1:1 安卓电纸书纯在线 6-Tab 书架**：严格纯黑白直角零动画，精简顶栏系统状态栏（电量 / Wi-Fi / 时间）搭配按需子栏与浏览状态持久记忆；底置 6-Tab（首页 / 书库 / 收藏 / 列表 / 历史 / 内嵌设置，内嵌设置集齐账户/显示/插件及「搜索漫画」「退出 MangaAlpha」快捷操作）、多书库版本切换、冷封面虚线占位与脏区合并刷新。
- **低内存流畅漫画阅读器**：
  - 1:1 复刻安卓电纸书阅读器无滑块底部水平跳页条（RTL 自动镜像）、底栏 5 图标、底部零滚动自动分页 3-Tab 设置抽屉（采用 `koreader.reader.global` / `series.<id>` / `device.<id>` 三层独立配置空间，本地真原子优先并支持服务端云同步）与 256B LUT 净底强对比色阶（彩墨屏亮度比例保真）；
  - 首版配齐三档显示模式：**单页适配** / **宽幅跨页自动切半** / **10 寸横屏双页对开拼版（含 Cover First）**，并支持超长竖图 85% 屏高分段翻页；
  - 图像管线支持内存预算内等比放大全屏、保守贴边自动裁白边、单页高清原图（`low_bw=0`）与冷门格式自动转 JPEG 兜底；按字节魔数分发全格式低内存缩放解码（JPEG / PNG / WebP），黑白与彩墨屏统一按输出字节预算保护内存，配合纯内存环形预取与持久化离线进度发件箱；
  - 零拷贝四象限放大 + 按需拉取 `/raw` 局部裁剪 HD 原图；
  - 默认隐藏页码保持沉浸画幅、默认 `every_1` 每页全刷清零残影且「分段刷新」默认关闭（可按需切换双路径无闪扫页 + `24×32` 空间残影智能全刷）、直调设备原生前光/冷暖光面板、实体翻页键与遥控器兼容；
  - **插件内休眠漫画封面锁屏与 Wi-Fi 保活**：在插件内合盖/休眠时自动展示当前阅读漫画封面（真原子备份宿主屏保配置且绝不篡改宿主 `lastfile`，唤醒、退出插件或异常重启后自动精确还原）；亮屏状态下轻量心跳保活 Wi-Fi（休眠期立即停表零唤醒），并在断网或页图加载失败时提供就地重连与重试面板；
  - 在线文本 EPUB 自动下载至隐藏缓存目录移交 KOReader 原生 `ReaderUI` 排版阅读并回写进度。
- **一键诊断上报**：内置强制脱敏内存环形日志，异常自动静默回传服务端，并在插件设置中提供手动一键上传按钮。

## 开源协议与跨仓边界

- 本插件采用 **`AGPL-3.0`** 开源协议（全文见 [LICENSE](LICENSE)，第三方致谢与版权说明见 [NOTICE](NOTICE)），与 KOReader 插件生态保持一致。
- 本插件为纯 Lua 独立分发包，与服务端主仓 [xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)（`MIT` 协议）严格保持跨仓独立，仅通过标准 HTTP API 通信。

## 本地开发与自检

```bash
luacheck .
busted
python3 scripts/verify-decisions.py
```

## 相关链接

- 服务端主仓：[xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)
- 官方文档站：[malpha.cc](https://malpha.cc)（[xJogger/MangaAlpha-docs](https://github.com/xJogger/MangaAlpha-docs)）
