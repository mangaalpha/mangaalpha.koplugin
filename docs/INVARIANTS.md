# MangaAlpha KOReader 全局铁律（`INVARIANTS.md`）

> 总纲严控 `<= 2.5 KB`，仅留跨全仓必防红线（不重复 `DECISIONS.md`，不塞单文件施工细节）；高危注释挂 `-- INVARIANT(§1.X)`。

## §1 全仓通用红线

### 1.1 C/FFI 与 Blitbuffer 全路径显式释放
512MB 环境下，凡经 `Blitbuffer` / `libturbojpeg` / `libpng16` / `libleptonica` / `libwebp` / 独立 MuPDF `fz_context` 分配的原生缓冲与句柄，所有正常与异常路径必须显式 `free()`/销毁，禁依赖 LuaJIT GC；`viewport` 存活期内禁先释放父缓冲。

### 1.2 后台子进程硬隔离与防孤儿
`runInSubProcess` 子进程内禁触碰 UI / `Device` / `Screen` / `NetworkMgr` / Android JNI；多 Worker `fork()` 首行必关非自身池内 pipe FD，设 `PR_SET_PDEATHSIG`（变参转 `unsigned long`），`cancel` 时 `kill(-pid,9)`+`kill(pid,9)` 双杀并 `waitpid`；`preventStandby`/`allowStandby` 单任务成对并挂 `onExit`。

### 1.3 纯内网与反代网络红线
联网唤醒一律用 `NetworkMgr:runWhenConnected`（禁调探外网 `dns.msftncsi.com` 的 `runWhenOnline`）；所有 HTTP 请求禁发 `Origin` / `Referer` / `Sec-Fetch-Site`（防反代 403）；自定义 TLS 请求在 `pcall` 外必调 `socketutil:reset_timeout()`。

### 1.4 隐藏三区存储与真原子落盘
数据根固定于 `DataStorage:getDataDir() .. "/mangaalpha/{cache,downloads,state}"`（禁把封面写 `/tmp` 内存盘；清临时缓存只清 `cache/`，永不碰 `downloads/` 与 `state/`）；凭据/配置/进度发件箱统一走 `.tmp -> fsyncOpenedFile -> rename -> fsyncDirectory`，禁靠非原子 `LuaSettings:flush()`。

### 1.5 强制脱敏与公开仓零隐私
禁信任 `socketutil.redact_headers`（漏 `X-API-Key`）；日志落盘/上报前必大小写不敏感擦除 `X-API-Key`、`Authorization`、查询令牌与私网 Host；公开仓全历史零私人路径、内网 IP 与真实凭据。

### 1.6 KOReader / LuaJIT 语法防呆
`Device:has*()` / `can*()` 必须冒号带括号调用（不带括号恒真）；禁以 `_` 命名忽略参数遮蔽 `_()`；禁超 60 Upvalue 巨型闭包；禁调有单位 Bug 的 `UIManager:debounce`；`_meta.lua` 禁含 `name`。

### 1.7 按需入册反膨胀纪律
单文件自明逻辑与模块接口留在源码注释与 `busted` 单测；仅当「改 A 会静默破坏 B」的跨模块隐藏假设才挂 `-- INVARIANT(§X.Y)` 入册（总纲近 `6 KB` 再拆 `docs/invariants/*.md`）。
