# 纯内网通信、三区原子存储与脱敏红线

> 本分册归属 [docs/INVARIANTS.md](../INVARIANTS.md)，承载 `§1.3`、`§1.4`、`§1.5` 网络、存储与隐私铁律；高危源码统一挂 `-- INVARIANT(§1.X)`。

## §1 网络、存储与隐私通用红线

### 1.3 纯内网与反代网络红线
- **纯内网联网触发**：联网唤醒一律使用 `NetworkMgr:runWhenConnected`，严禁调用探测外网 `dns.msftncsi.com` 的 `NetworkMgr:runWhenOnline`。
- **反代无敏感头**：所有 HTTP 请求严禁发送 `Origin` / `Referer` / `Sec-Fetch-Site` 请求头（防止反向代理返回 403）。
- **超时句柄还原**：自定义 TLS / Socket 请求必须在 `pcall` 之外显式调用 `socketutil:reset_timeout()`，避免异常路径污染后续连接超时。

### 1.4 隐藏三区存储与真原子落盘
- **三区严格隔离**：插件数据根固定于 `DataStorage:getDataDir() .. "/mangaalpha/{cache,downloads,state}"`；严禁把封面或临时文件写入 `/tmp` 内存盘；清理临时缓存仅清 `cache/`，永不触碰 `downloads/` 与 `state/`。
- **真原子持久化**：凭据、配置与离线进度发件箱落盘统一走 `.tmp -> fsyncOpenedFile -> rename -> fsyncDirectory`，严禁依赖非原子的 `LuaSettings:flush()`。

### 1.5 强制脱敏与公开仓零隐私
- **禁止信任宿主脱敏**：严禁依赖 `socketutil.redact_headers`（会遗漏 `X-API-Key`）；日志落盘、UI 报错回显与诊断上报前必须大小写不敏感擦除 `X-API-Key`、`Authorization`、查询令牌与私网 Host。
- **公开仓零隐私**：公开仓库全历史严禁出现私人路径、真实内网 IP、代理账密或真实凭据。
