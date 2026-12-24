# MangaAlpha KOReader 全局铁律（`INVARIANTS.md`）

> 跨全仓必防硬红线路由总纲（不重复 `DECISIONS.md`）；源码高危处挂 `-- INVARIANT(§1.X)`，由 `scripts/verify-invariants.py` 强校验。

## 分册路由表

| 节号范围 | 分册文件 | 核心领域 |
| :--- | :--- | :--- |
| `§1.1`、`§1.2`、`§1.6` | [01-runtime-ffi-and-ui.md](invariants/01-runtime-ffi-and-ui.md) | C/FFI 与 Blitbuffer 显式释放、子进程硬隔离、LuaJIT/KOReader 防呆 |
| `§1.3`、`§1.4`、`§1.5` | [02-net-storage-and-privacy.md](invariants/02-net-storage-and-privacy.md) | 纯内网与反代红线、三区隐藏存储与真原子落盘、强制脱敏与零隐私 |

## 入册、容量与退役纪律

- **按需入册**：仅跨模块隐藏假设挂 `-- INVARIANT(§X.Y)` 入册，且每条须满足 `ref_count >= 1`（零僵尸条款）。
- **分册水位**：已启用 `docs/invariants/*.md` 分册水位——总纲 `<= 24,000 B`、单分册 `<= 40,960 B`、单节 `<= 8,500 B`、单子弹项 `<= 1,350 B`（超 `90%` 输出非阻断软黄灯预警）。
- **退役留碑**：废止条款从现役分册移除并迁入 [INVARIANTS_RETIRED.md](INVARIANTS_RETIRED.md)，严禁复用旧节号。
