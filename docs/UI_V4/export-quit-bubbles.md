# 导出专用气泡与程序退出气泡

本规范对应设计总稿 [export-quit-bubbles.svg](export-quit-bubbles.svg)（`1200 × 760`，6 张：笔记导出进行中 / 已完成 / 失败、程序退出确认 / 安全退出进度 / 释放受阻）。

SVG 配色已对齐 [settings.svg](settings.svg) 的 Rex / Orchard Breeze 浅色暖白与鼠尾草绿基准；原生实现始终读取当前主题 token（`src/ui/app_theme.zig`），支持全部浅色与深色主题。

## 1. 跨层遮挡与置顶契约

- 笔记编辑器（含 `富文本 | 源码` 工具栏）与网页连接页签渲染在 macOS 原生 `WKWebView` 上，物理层级高于 Zenit Metal 画布。
- 全局通知（`HostNotificationPresenter`）、导出专用气泡（`notes.export.bubble`）、程序退出气泡（`app.quit.bubble`）与就地反馈（`notifications.local`）均挂载于 `popover_portal_root`，**不注册**进 `cx.overlay_stack`。
- `src/ui/plugin_window_host.zig` 中的 `collectWebOcclusions` 与 `collectNotesWebOcclusions` 必须显式收集上述可见浮层节点矩形与圆角，交由 `ZWWebClipView.applyOcclusionData:` 执行 `CAShapeLayer` 抠洞与 `hitTest:` 透传，确保视觉置顶且悬停/点击不被 WebView 拦截。
- `app.quit.bubble` 使用全窗遮罩作为根容器，显示时覆盖整个 WebView 区域，防止退出确认或收尾期间操作泄露至底层网页或编辑器。

## 2. 笔记导出专用气泡（`notes.export.bubble`）

参考尺寸：宽 `324pt`、圆角 `12pt`、定位右上角（`right: 20pt`, `top: 62pt`，随窗口边界钳制）、`z_index = 2100`。在同一胶囊内就地演进三个状态，不额外重复弹出普通通知卡片：

| 状态 | 核心元素 | 交互与关闭 |
| --- | --- | --- |
| 导出进行中 | 进度环 + `正在导出 {格式}` + 百分比（等宽）+ 文件名 + 阶段文案 + `4pt` 进度条 | 右下角「取消导出」触发 `Job.cancel` 并隐藏气泡 |
| 导出已完成 / 降级提醒 | 成功（或警示）图标 + `{格式} 已导出` + 文件名 + 元信息（体积 · 页数 · 目录名） | 左侧复用 `notification_countdown.zig` 显示 8 秒关闭倒计时（悬停/焦点暂停）；右侧「在访达中显示」与主按钮「打开文件」 |
| 导出失败 | 错误图标 + `{格式} 导出失败` + 文件名 + 错误原因（`danger_ink`） | 右侧「另选位置」（重新打开保存面板）与主按钮「重试导出」（复用上次目标与路径） |

## 3. 程序退出专用气泡（`app.quit.bubble`）

参考尺寸：卡片宽 `324pt`、圆角 `14pt`、全窗半透明遮罩居中、`z_index = 2200`。仅在存在活跃终端会话、进行中文件传输或未保存笔记时弹出确认；完全空闲时保持快速直接退出。

| 状态 | 核心元素 | 交互与边界 |
| --- | --- | --- |
| 退出确认 | 电源图标 + `退出 ZeroWork？` + 汇总卡片（活跃终端 / 进行中传输 / 未保存笔记）+ 恢复会话勾选项 | 「取消」留应用内；危险主按钮「保存并退出」进入安全退出进度 |
| 正在退出 | 进度环 + `正在退出 ZeroWork…` + `已完成 / 3` + `4pt` 进度条 + 3 步实时清单（快照 / SSH 会话与转发 / 传输收尾与释放句柄） | 显示「不会强制结束进程」；支持「取消退出」撤回关闭事务 |
| 释放受阻（超过 5 秒） | 警告图标 + `部分后台任务尚未释放` + 阻塞任务与已耗时秒数 | 提供「继续等待」（顺延 5 秒）、「取消退出」与危险按钮「强制退出」 |

## 4. 实现与主题映射

- 导出气泡：`src/ui/export_bubble.zig`，接入 `src/plugins/notes/view.zig` 与 `src/plugins/notes/document_export.zig`
- 退出气泡：`src/ui/quit_bubble.zig`，接入 `src/main.zig`（`AppNavHost`）
- 跨层打孔：`src/ui/plugin_window_host.zig`
- 原生打开文件：`src/platform/macos_system_integration.m`（`zw_sys_open_file`）与 `src/platform/system_integration.zig`（`openFile`）
- 主题 token：背景 `overlay`、玻璃 `toastGlass` / `floatingPaneGlass`、边框 `glassRim`、主文 `fg_1`、次文 `fg_2`、主绿 `accent` / `ok_ink`、警示 `warn_ink`、危险 `danger` / `danger_ink`。
