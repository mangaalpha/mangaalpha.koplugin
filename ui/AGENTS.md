# `ui/` Sub-Agent Rules（电纸书高对比度黑白壳层）

修改 `ui/` 下任何 Lua 模块前，必须先读本指南与 [docs/INVARIANTS.md](../docs/INVARIANTS.md)（单生产文件硬上限 **`<= 1,800` 行**）。

## 模块职责边界

| 模块 | 职责与边界 |
| :--- | :--- |
| `eink_shell.lua` / `shell_subviews.lua` | `EinkShell` 主类、筛选持久化、黑夜极性/远程翻页绑定与退出清理；配对向导装配、第 6 Tab 内嵌 `SettingsView`、顶栏状态栏与子筛选栏混入 |
| `shell_fallbacks.lua` | 通用工具函数与离线无头兜底组件（`FallbackTheme` / `Widgets` / `Coalescer` / `StaticGrid` / `PagerBar` / `ModalSheet`） |
| `shell_catalog_io.lua` | 在途请求取消与封面 `Blitbuffer` 显式释放、列表归一化/分页、离线重连、5-Tab/书库数据拉取、冷封面磁盘缓存与子视图跳转混入 |
| `detail_view.lua` / `detail_helpers.lua` | 作品详情控制器、多版本与分卷加载（含 `req_page_size` 竞态自愈与远程翻页）；纯工具、`StatusBarWidget`、封面零拷贝补偿与组件拼装 |
| `settings_view.lua` / `settings_actions.lua` / `settings_blocks.lua` | 6-Tab 内嵌设置主控制器与零滚动分页；代理保存/探活、设备偏好/卸载写盘与登出/清缓存/诊断上传动作混入；脱敏与三子栏块构造 |
| `modal_sheet.lua` / `bottom_sheet.lua` | `paginateBlocks`、`MonoDialog` 双线框弹窗与 4 大工厂；`MonoBottomSheet` 定高零滚动底置抽屉与物理键翻页 |
| `theme.lua` / `mono_controls.lua` | 双环境宿主加载器、1-bit `0dp` 极性色板/边框常量、离线几何焦点基类与物理英寸度量；`MonoButton`/`Chip`/`ToggleRow`/`Stepper`/`Header`/`Divider` 六大控件 |
| `widgets.lua` / `setup_login_view.lua` | 静态翻页封面网格（`prefer_min_rows = 2`）、分页栏与 `200/450ms` 封面合批刷屏；首次配对页（`mangaalpha.txt` 导入 / 换签 / 密钥 / 网络代理配置） |

## 五条硬红线

1. **状态栏与定时器退订（`§1.6`）**：顶部紧凑系统状态栏时钟按整分钟边界调度（非 1s 轮询），桌面 SDL 假 `0%` 电量不显示；`onSuspend` 与关闭壳层必退订时钟与 Wi-Fi 保活定时器，严禁后台唤醒或悬空回调。
2. **底置抽屉防墨水屏叠影（`§1.1` / `§1.6`）**：`MonoBottomSheet` 切 Tab / 改内容时 `setBlocks`/`setPinnedBlocks` 必触发 `_requestRepaint()`；多页抽屉启用 `fixed_height = true`，关闭或高度收缩时必调 `UIManager:setDirty("all", "ui")` 清全屏残影。
3. **`FocusManager` 零空行焦点矩阵与 FFI 判空**：所有含 `layout` 的视图严禁出现空焦点行或越界索引；凡检查可能为 LuaJIT FFI `cdata`（如 `Color8`）的值，一律用 `type(val) ~= "nil"` 替代 `val ~= nil`。
4. **纯黑白 1:1 壳层与封面显式释放（`§1.1` / `§1.4`）**：主壳按需显隐筛选子栏并持久化 4 项书架偏好，封面缓冲在切页/清网格/关视图时必显式 `:free()`，磁盘缓存严禁写入 `/tmp`。
5. **黑夜模式 XOR 语义色板、封面零拷贝补偿与远程翻页（`§1.1` / `§1.6`）**：全视图统一走 `Theme.surface/ink/accentBg/accentInk`（禁硬编码黑白），`onToggleNightMode`/`onSetNightMode` 必经 `nextTick` 全刷并返回 `nil`（不吞宿主事件）；封面在 `blitFrom` 后、画边框前调用 `Theme.applyMediaInvertCompensation` 就地 `invertRect`（禁 `copy():invert()`）；书架/详情统一经 `RemoteControl.bindView` 绑定远程翻页与旋屏（默认关闭，仅 `cfg.plugin.remote_control_enabled == true` 生效）。
