# 运行时、C/FFI 资源释放与 UI/LuaJIT 防呆红线

> 本分册归属 [docs/INVARIANTS.md](../INVARIANTS.md)，承载 `§1.1`、`§1.2`、`§1.6` 全仓运行时铁律；高危源码统一挂 `-- INVARIANT(§1.X)`。

## §1 运行时与语法通用红线

### 1.1 C/FFI 与 Blitbuffer 全路径显式释放
- **原生缓冲全分支释放**：512MB 环境下，凡经 `Blitbuffer` / `libturbojpeg` / `libpng16` / `libleptonica` / `libwebp` / 独立 MuPDF `fz_context` 分配的原生缓冲与句柄，正常、提前返回与 `pcall` 异常路径均须显式 `free()`/销毁，严禁依赖 LuaJIT GC。
- **父子缓冲生命周期**：`viewport` 存活期内严禁先释放父 `Blitbuffer`；UI 切页、清网格、关视图及交接 `ReaderUI` 前须显式释放封面与临时控件缓冲。

### 1.2 后台子进程硬隔离与防孤儿
- **子进程状态隔离**：`runInSubProcess` 子进程内严禁触碰 UI / `Device` / `Screen` / `NetworkMgr` / Android JNI。
- **防 FD 泄漏与防孤儿**：多 Worker `fork()` 首行必关非自身池内 pipe FD，设 `PR_SET_PDEATHSIG`（32 位 ARM 变参必强转 `unsigned long`）；`cancel` 时必执行 `kill(-pid, 9)` + `kill(pid, 9)` 双杀并 `waitpid`。
- **防休眠配对**：`preventStandby` / `allowStandby` 必须按单任务严格成对调用，并在 `onExit` 兜底释放。

### 1.6 KOReader / LuaJIT 语法防呆
- **能力探测调用规范**：`Device:is*()` / `Device:has*()` / `Device:can*()` 必须使用冒号带括号调用（漏括号在 Lua 中恒真）。
- **词法与闭包上限**：严禁以 `_` 命名忽略参数遮蔽全局翻译函数 `_()`；严禁编写超过 60 Upvalue 的巨型闭包；检查 LuaJIT FFI `cdata` 空值须用 `type(val) ~= "nil"`。
- **宿主定时器与元数据避坑**：严禁调用有单位 Bug 的 `UIManager:debounce`（统一改用 `UIManager:scheduleIn`/`unschedule` 并在 `onSuspend`/关闭时全退订）；`_meta.lua` 严禁包含已废弃的 `name` 字段。
