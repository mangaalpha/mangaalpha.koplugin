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
- **发版标签分态防篡改（`pre-push Lock 0`）**：`scripts/git-hooks/pre-push` 默认 100% 阻断远端 `refs/tags/v*` 删除与覆盖；仅当显式传入 `KO_ALLOW_UNPUBLISHED_TAG_RETRACT=1` 与非空 `KO_UNPUBLISHED_TAG_RETRACT_REASON`，且 GitHub Release API 明确返回 `404`（未创建）或 `200` 且严格布尔 `draft=true`（草稿态）时放行并落盘仓外 `0600` `tag-retract-audit.jsonl`（重推标签仍须过全部后续门禁）；已公开正式版（`draft=false`）及一切 API/网络/解析异常严格 Fail-Closed，仅维护者显式破窗（`KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER=1` + 非空原因）可覆盖。
