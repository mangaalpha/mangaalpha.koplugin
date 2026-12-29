# MangaAlpha KOReader Plugin Agent Guide（`AGENTS.md`）

本文件为 `mangaalpha/mangaalpha.koplugin` 公开仓库根目录架构入口（严控 `<= 65` 行），修改任何 Lua 源码或脚本前必须先阅读本文件、[docs/INVARIANTS.md](docs/INVARIANTS.md) 与 [docs/DECISIONS.md](docs/DECISIONS.md)。

## 核心架构红线

1. **AGPL-3.0 单向物理隔离**：本插件独立面向 KOReader（`AGPL-3.0`）生态开发发布，**严禁**将本仓任何 Lua 代码、渲染逻辑或衍生实现反向拷贝进 MangaAlpha 主服务端仓库。
2. **512MB 低内存显式资源释放（`§1.1` / `§1.2`）**：全链路运行于 LuaJIT 2.1 + 512MB RAM 电纸书环境，一切 `Blitbuffer`、C FFI 缓冲、`libturbojpeg`/`libpng16`/`libwebp` 与独立 MuPDF `fz_context` 在正常、提前返回与 `pcall` 异常分支均须显式 `free()`/销毁（禁依赖 GC；`viewport` 存活期内禁先释放父缓冲）；32 位 ARM FFI 指针强转与 `prctl` 变参必转 `unsigned long`；子进程禁触碰 UI/`Device`/`Screen`/`NetworkMgr`/JNI，退出必双杀进程组并配对 `preventStandby`/`allowStandby`。
3. **墨水屏无残影脏区与真原子持久化（`§1.4` / `§1.6`）**：UI 切 Tab、翻页、抽屉展开/收缩或关闭弹层必调 `UIManager:setDirty` 擦除旧区域；休眠 `onSuspend` 与退出必取消全部 `UIManager:scheduleIn` 定时器并恢复 `G_reader_settings`/屏保（禁污染宿主 `lastfile`）；三区隐藏目录严格隔离（`cache/`、`downloads/`、`state/`），配置与状态落盘必走 `.tmp -> fsyncOpenedFile -> rename -> fsyncDirectory`（禁依赖非原子 `LuaSettings:flush()`）；`Device:is*()`/`has*()`/`can*()` 必冒号带括号调用，禁以 `_` 遮蔽 `_()`，禁超 60 Upvalue 巨型闭包，`_meta.lua` 禁含 `name`。
4. **纯内网通信与强制脱敏（`§1.3` / `§1.5`）**：联网触发只用 `NetworkMgr:runWhenConnected`（禁调探外网的 `runWhenOnline`）；所有 HTTP 请求禁发 `Origin`/`Referer`/`Sec-Fetch-Site`；日志落盘/上报必大小写不敏感擦除 `X-API-Key`、`Authorization`、查询令牌与私网地址；严禁向公开仓提交私人路径、内网 IP 或真实凭据。
5. **契约与双栏决策账本纪律**：
   - `docs/DECISIONS.md` 上栏 `UD-*` 为维护者主权决策（AI 零权限擅改），下栏 `AT-*` 工程阈值常量增改须同步登记并过校验；
   - 高危跨模块避坑注释使用 `-- INVARIANT(§X.Y)`（入库自动归并至文件头并保留函数注释正文），单条契约子弹项 `<= 1,350 B`，不再适用的旧红线迁入 [docs/INVARIANTS_RETIRED.md](docs/INVARIANTS_RETIRED.md) 留墓碑。
6. **发版标签分态防篡改（`pre-push Lock 0`）**：默认 100% 阻断远端 `refs/tags/v*` 删除与覆盖；仅未公开预发态（GitHub Release `404` 或 `draft=true`）经 `KO_ALLOW_UNPUBLISHED_TAG_RETRACT=1` + 非空原因可审计自愈并落盘 `0600` `tag-retract-audit.jsonl`；已公开正式版（`draft=false`）及一切 API/网络异常严格 Fail-Closed（人类破窗仅限维护者显式 `KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER=1`）。

## Deliberately Out of Scope（明确不做边界）

- **禁提议/实现延迟记进度与无痕试读**：不做「翻满 N 页才记阅读进度」，也不做 `Peek` 无痕试读按钮。
- **禁自动隐藏「继续阅读」旧书**：首页「继续阅读」是完整阅读时间线，严禁按近期时间窗自动隐藏陈年老书。
- **禁内置重型文字型轻小说阅读器**：不投入文字型 EPUB 排版/改色引擎开发（在线 EPUB 仅移交宿主 `ReaderUI`）。

## AI 编码 8 条硬禁令

1. **反胶布补丁**：终态架构纯度优先于小 diff，严禁叠加局部特判、补偿布尔或 `sleep` 遮丑。
2. **严守不做边界**：主动拒绝并拦截一切触及 `Deliberately Out of Scope` 的需求或顺手镀金。
3. **先查源码再断言**：断言 KOReader、LuaJIT 或任何第三方依赖库行为前，必须先查阅对应源码核实。
4. **临时兼容必标退役**：凡引入临时兼容层必须标注 `-- BESTBEFORE: <具体版本或退役触发条件>`（严禁日历定时炸弹）。
5. **封死逃生舱与多布尔**：禁止静默强转、吞异常或裸 `error` 逃生；互斥状态一律使用窄枚举替代多布尔变量。
6. **UI 禁硬钉死像素**：严禁写死固定像素宽高遮盖排版缺陷，须按屏幕物理尺寸与自适应流式布局计算。
7. **高频进度源头节流**：下载、扫库与搜索等高频进度必须在数据源头节流至 `<= 10 Hz`，且必保首帧与完成帧。
8. **局部覆写默认即删**：单系列/设备局部覆写设置改回与全局默认一致时立即物理删除覆写键，并按 MRU 容量封顶裁剪。

## 目录地图

| 路径 | 职责边界 |
| :--- | :--- |
| `_meta.lua` / `main.lua` / `launcher.lua` | 插件元信息、KOReader 入口注册、休眠/退出生命周期与 NickelMenu 启动桥接 |
| `api_client.lua` / `http_worker.lua` / `net/` | MangaAlpha REST/Komga 客户端、非阻塞子进程 HTTP 池与无敏感头子进程传输层 |
| `storage.lua` / `usb_auth.lua` / `diag_logger.lua` | 三区隐藏目录与真原子落盘、`mangaalpha.txt` 免打字直连、脱敏诊断日志 |
| `ui/` | 电纸书高对比度黑白壳层（见 [ui/AGENTS.md](ui/AGENTS.md)，单生产文件 `<= 1,800` 行） |
| `reader/` | 流式漫画阅读器与图像管线（见 [reader/AGENTS.md](reader/AGENTS.md)，单生产文件 `<= 1,800` 行） |
| `spec/` | `busted`（LuaJIT 2.1）离线单元测试套件（单文件 `<= 2,000` 行） |
| `scripts/` | 门禁与打包：`verify-fast-ci.sh`、`verify-invariants.py`、`verify-decisions.py`、`privacy-scan.py`、`package-zip.sh`、`verify-dist-package.py`、`compute-required-gates.py`、`git-hooks/pre-push`、`e2e/`、`fuzz/`、`kobo-shim/`、`heavy-verify/` |

## 改动后必跑验证

```bash
luacheck .
busted --lua=luajit
koreader-headless --self-test
python3 scripts/verify-decisions.py
python3 scripts/verify-invariants.py
bash scripts/verify-fast-ci.sh --no-receipt
```
