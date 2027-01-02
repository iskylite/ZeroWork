# UI_V4 · 设计总览与索引

本目录采用**平铺结构**，统一存放全部可编辑 `.svg` 设计稿与配套 `.md` 规范（共 **13 份总稿 + 12 份文档 = 25 个文件**，无子目录、无独立的根目录 `design/`）。所有逻辑单位均为点（pt），且已对齐 ZeroWork 0.9.1 现行落地实现与后续迭代设计。

## 设计总稿与配套规范

| 设计总稿（SVG） | 画布与内容 | 配套规范（MD） |
| --- | --- | --- |
| [settings.svg](settings.svg) | `3792 × 6364` · 偏好设置 14 页、27 个二次操作弹窗/浮层及全应用更新重构（65 个界面，配色基准） | [settings.md](settings.md) |
| [workspace.svg](workspace.svg) | `3012 × 3272` · 主工作区双卡、单页签隐藏槽与混合组、沉浸态、窄窗展开、命令面板/查找/端口转发及组件标本（12 张） | [workspace.md](workspace.md) |
| [connection-wizard.svg](connection-wizard.svg) | `3436 × 3874` · SSH 连接向导（连接认证、路由、核对、保存错误）与代理配置（15 张） | [connection-wizard.md](connection-wizard.md) |
| [web-connection.svg](web-connection.svg) | `3012 × 2184` · 浏览器多标签三行工具栏、空白页书签芯片、`ZWWebPopupWindow` 独立子窗口、路线态、书签维护与编辑器（6 张） | [web-connection.md](web-connection.md) |
| [notes.svg](notes.svg) | `3012 × 2424` · 离线双模态 WebKit 笔记工作台（富文本 / 源码+查找+大文档横幅、2/3 浮窗、窄窗覆盖、空态/设置/只读/保存失败/冲突，5 张） | [notes.md](notes.md) |
| [notes-backup.svg](notes-backup.svg) | `1600 × 1220` · 笔记整库备份与迁移（偏好设置入口、导出弹窗、导入预览与冲突策略弹窗、进度/完成/失败气泡，4 张） | [notes-backup.md](notes-backup.md) |
| [mcp-server.svg](mcp-server.svg) | `1600 × 980` · 对外 MCP 服务（偏好设置 → MCP 服务、外部操作确认弹窗、状态栏徽标与急停浮层，3 张） | [mcp-server.md](mcp-server.md) |
| [ai.svg](ai.svg) | `3416 × 3046` · 附加式 AI 助手（右侧停靠双卡、窄窗待审批）、Swarm/Boost 编排、本地工作区、技能选择器、沙箱与 MCP（23 张） | [ai.md](ai.md) |
| [ai-session-history.svg](ai-session-history.svg) | `1120 × 620` · AI 会话历史下拉列表（搜索、筛选、时间分组、最后活跃时间与悬停完整时间）及欢迎页最近会话（2 张） | [ai.md](ai.md#5-ai-会话历史列表与最近会话) |
| [kvm.svg](kvm.svg) | `2200 × 576` · BMC iKVM 工具栏响应式布局与控制台界面（2 张，保留黑色视频画面） | [standards.md](standards.md) |
| [transfers-notifications.svg](transfers-notifications.svg) | `1722 × 396` · 传输进度条、命令失败倒计时与多行粘贴确认（3 张） | [transfers-notifications.md](transfers-notifications.md) |
| [export-quit-bubbles.svg](export-quit-bubbles.svg) | `1200 × 760` · 笔记导出专用气泡（进行中 / 已完成 / 失败）与程序退出专用气泡（确认 / 进度 / 释放受阻）（6 张） | [export-quit-bubbles.md](export-quit-bubbles.md) |
| [overlays.svg](overlays.svg) | `3544 × 5756` · 工作区菜单、工具栏、广播、快速连接、主机确认、认证与传输冲突弹窗（20 张） | [standards.md](standards.md#遮罩范围审查) |
| [builtin-commands.svg](builtin-commands.svg) | `2352 × 2088` · 终端内容页内置指令体系：`@` 分组面板、中文模糊搜索、行内着色与校验、四类参数浮层、内嵌执行卡片、交互式 `@help` 速查与 `⌘K`/窄分栏响应（6 张） | [builtin-commands.md](builtin-commands.md) |

## 全局规范

- [standards.md](standards.md)：目录边界、SVG 设计要求、视觉风格指南（含统一色板、投影与字体映射）及全应用遮罩范围审查。

## 统一配色基准（Rex / Orchard Breeze 浅色暖白 / 鼠尾草绿）

全部设计总稿 SVG 均已统一采用 Rex / Orchard Breeze 浅色暖白 / 鼠尾草绿视觉体系（[settings.svg](settings.svg) 为设置与浮层配色基准）。原生应用仍以主题系统 token（`src/config/theme_presets.zig` 与 `src/config/rex_theme_presets.zig`）为准，不硬编码浅色色值。

| 语义角色 | Hex | 用途 |
| --- | --- | --- |
| 画板底色 | `#ECEFE9` | SVG 总稿背景 |
| 外壳 / 导航底 | `#F0F4EB` | 设置左侧栏、窗口底壳 |
| 浅表层 | `#F8FBF5` | 内容区与浮层背景 |
| 卡片表面 | `#FAFDF7` / `#FAFDF8` | 玻璃态分组卡片抬亮面 |
| 纯白高光面 | `#FFFFFF` | 选中分段、输入框、弹层 |
| 凹槽 / 控件底 | `#E6EBE0` / `#E1E7D9` | 搜索框、次级按钮、分段槽 |
| 细描边 / 分隔线 | `#D7DDD0` / `#CCD3C5` | 卡片外发丝边、行分隔线 |
| 主 / 次 / 弱文字 | `#1F291E` / `#546050` / `#7B8577` | 标题正文、说明、辅助元信息 |
| 品牌主绿 | `#3E7B27` / `#2D5E1E` / `#4F9440` | 主按钮、开关、选中描边与编号 |
| 主绿柔底 | `#DCE9D5` | 选中行、状态浅底 |
| 危险色 | `#E0443E` / `#A8352A` / `#FDECEB` | 错误提示、破坏性操作 |
| 警告色 | `#D89E24` / `#B56812` / `#EFE5D3` | 警示态与次要提醒 |
| 交通灯 | `#FF5F57` / `#FEBC2E` / `#28C840` | macOS 窗口控制按钮 |
| 柔和投影 | `#1A2218` / `#1E2B1C`（α ≤ 0.10） | 卡片与浮层阴影 |

> 真实语义暗色区域（如 [notes.svg](notes.svg) 中的 `#1A1F1A` 终端代码块、[web-connection.svg](web-connection.svg) 的 BMC 远程控制台与 [kvm.svg](kvm.svg) 的黑色视频画面）按内容本身保留。

## 目录与维护约束

- **`docs/UI_V4/` 仅允许平铺 `.svg` 和 `.md` 文件**：不再创建子目录，不再维护独立的根目录 `design/`，不保留已被合并或替代的旧稿副本。
- **严禁存放** PNG/JPG/WebP/GIF 等栅格图片、截图、验证报告、日志、JSON 或脚本。临时渲染、测量与验证文件统一写入仓库外临时目录（如 `/tmp`）或已忽略的 `artifacts/ui-v4/`，用完即清理。
- 本目录仅保留最新设计总稿与有效规范，不堆积历史方案或逐次变更流水。
