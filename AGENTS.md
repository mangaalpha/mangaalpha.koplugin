# MangaAlpha KOReader Plugin Agent Guide（`AGENTS.md`）

本文件为 `mangaalpha/mangaalpha.koplugin` 公开仓库根目录架构入口（严控 `<= 65` 行），修改任何 Lua 源码或脚本前必须先阅读本文件、[docs/INVARIANTS.md](docs/INVARIANTS.md) 与 [docs/DECISIONS.md](docs/DECISIONS.md)。

## 核心架构红线

1. **AGPL-3.0 单向物理隔离**：本插件独立面向 KOReader（`AGPL-3.0`）生态开发发布，**严禁**将本仓任何 Lua 代码、渲染逻辑或衍生实现反向拷贝进 MangaAlpha 主服务端仓库。
2. **512MB 低内存显式资源释放（`§1.1` / `§1.2`）**：全链路运行于 LuaJIT 2.1 + 512MB RAM 电纸书环境，一切 `Blitbuffer`、C FFI 缓冲、`libturbojpeg`/`libpng16`/`libwebp` 与独立 MuPDF `fz_context` 在正常、提前返回与 `pcall` 异常分支均须显式 `free()`/销毁（禁依赖 GC；`viewport` 存活期内禁先释放父缓冲）；32 位 ARM FFI 指针强转与 `prctl` 变参必转 `unsigned long`；子进程禁触碰 UI/`Device`/`Screen`/`NetworkMgr`/JNI，退出必双杀进程组并配对 `preventStandby`/`allowStandby`。
3. **墨水屏无残影脏区与真原子持久化（`§1.4` / `§1.6`）**：UI 切 Tab、翻页、抽屉展开/收缩或关闭弹层必调 `UIManager:setDirty` 擦除旧区域；休眠 `onSuspend` 与退出必取消全部 `UIManager:scheduleIn` 定时器并恢复 `G_reader_settings`/屏保（禁污染宿主 `lastfile`）；三区隐藏目录严格隔离（`cache/`、`downloads/`、`state/`），配置与状态落盘必走 `.tmp -> fsyncOpenedFile -> rename -> fsyncDirectory`（禁依赖非原子 `LuaSettings:flush()`）；`Device:is*()`/`has*()`/`can*()` 必冒号带括号调用，禁以 `_` 遮蔽 `_()`，禁超 60 Upvalue 巨型闭包，`_meta.lua` 禁含 `name`。
4. **纯内网通信与强制脱敏（`§1.3` / `§1.5`）**：联网触发只用 `NetworkMgr:runWhenConnected`（禁调探外网的 `runWhenOnline`）；所有 HTTP 请求禁发 `Origin`/`Referer`/`Sec-Fetch-Site`；日志落盘/上报必大小写不敏感擦除 `X-API-Key`、`Authorization`、查询令牌与私网地址；严禁向公开仓提交私人路径、内网 IP 或真实凭据。
5. **契约与双栏决策账本纪律（`§1.7`）**：
   - `docs/DECISIONS.md` 上栏 `UD-*` 为维护者主权决策（AI 零权限擅改），下栏 `AT-*` 工程阈值常量增改须同步登记并过校验；
   - 高危跨模块避坑注释使用 `-- INVARIANT(§X.Y)`（入库自动归并至文件头并保留函数注释正文），单条契约子弹项 `<= 1,350 B`，不再适用的旧红线迁入 [docs/INVARIANTS_RETIRED.md](docs/INVARIANTS_RETIRED.md) 留墓碑。

## 目录地图

| 路径 | 职责边界 |
| :--- | :--- |
| `_meta.lua` / `main.lua` / `launcher.lua` | 插件元信息、KOReader 入口注册、休眠/退出生命周期与 NickelMenu 启动桥接 |
| `api_client.lua` / `http_worker.lua` | MangaAlpha REST/Komga 客户端、非阻塞子进程 HTTP 池与无敏感头通信 |
| `storage.lua` / `usb_auth.lua` / `diag_logger.lua` | 三区隐藏目录与真原子落盘、`mangaalpha.txt` 免打字直连、脱敏诊断日志 |
| `ui/` | 电纸书高对比度黑白壳层：`eink_shell.lua`（状态栏 + 6-Tab）、`detail_view.lua`、`settings_view.lua`、`setup_login_view.lua`、`modal_sheet.lua`、`theme.lua`、`widgets.lua` |
| `reader/` | 流式漫画阅读器：`stream_reader.lua`、`image_pipeline.lua`、`page_source.lua`、`reader_chrome.lua`、`reader_settings.lua`、`eink_swipe_governor.lua`、`quadrant_zoom.lua`、`native_epub_bridge.lua` |
| `spec/` | `busted`（LuaJIT 2.1）离线单元测试套件 |
| `scripts/` | 门禁与打包：`verify-fast-ci.sh`、`verify-decisions.py`、`privacy-scan.py`、`package-zip.sh`、`verify-dist-package.py`、`compute-required-gates.py`、`git-hooks/pre-push`、`e2e/`、`fuzz/`、`kobo-shim/`、`heavy-verify/` |

## 改动后必跑验证

```bash
luacheck .
busted --lua=luajit
koreader-headless --self-test
python3 scripts/verify-decisions.py
bash scripts/verify-fast-ci.sh --no-receipt
```
