# 偏好设置与全应用更新重构设计

本规范对应基于 Rex 风格重构的 ZeroWork 偏好设置（15 页）与全应用更新交互设计，同时作为 `docs/UI_V4/` 统一浅色暖白 / 鼠尾草绿配色的基准稿。

- **设计总稿**：[settings.svg](settings.svg)（`3792 × 6364`，共 65 个界面，仅含最终产品文案）

## 视觉规范（Rex 双栏 + 光学卡片边缘）

- **外壳布局**：左侧全高导航栏（宽 `212px`，紧凑窗 `176px`）顶部放置胶囊搜索框 `搜索设置…`；右侧内容区顶部为 `52px` 导航栏（`< | >` 后退/前进分段胶囊、当前页标题、页面级主操作槽及关闭按钮）。
- **分组导航**：15 个分类分为 7 个视觉组（组间留白 `10px`），每项左侧为 `20 × 20` 圆角矩形语义色底徽标（`radius = 5.5`）与 `12px` 白色图标。
- **卡片样式**：分组标题位于卡片外上方（`12.5px` semibold）；卡片本体圆角 `12px`，浅色玻璃态下相对底层（`#ECEFE9` / `#F0F4EB`）抬亮至 `#F8FBF5`–`#FAFDF7`，保留细外发丝描边（`#D7DDD0`）与顶部高光边缘；行间使用 `1px` 分隔线，字段说明直接显示在标题下方，保留关键 `?` / `ⓘ` 帮助入口与原有 `test_id`。

## 15 页信息架构与旧版 13 页映射

| 新序号 | 页面 | 分组 | 配置域 | 迁移来源（旧版 13 页） |
| ---: | --- | --- | --- | --- |
| 0 | 通用 | 1 | `updates` | 合并旧「关于与更新」+ 旧「外观主题」中的应用图标 |
| 1 | 界面 | 2 | `ui` | 旧「外观主题」中的外观材质、界面密度、顶栏工具、默认隐藏侧栏与背景图片 |
| 2 | 主题 | 2 | `ui` | 旧「外观主题」中的主题库，按浅色/深色分组横向滚动浏览 |
| 3 | 终端 | 3 | `ui` | 旧「终端配置」中的排版与字体、色彩渲染、光标与工作区显示 |
| 4 | 笔记 | 3 | `notes` | 新增：正文字体、字号、行高、代码字体与字号、页面宽度（默认宽屏 `1240px`）、标题编号、默认目录模式与编辑行为；保存后同步应用到主笔记、浮窗、外部 `.md` 与速记浮窗 |
| 5 | 快捷键 | 3 | `ui` | 旧「快捷键」，增加筛选框、右上角 `…` 菜单与 `⌘1–⌘9` 折叠浮层 |
| 6 | SSH 与网络 | 4 | `ssh` | 旧「SSH 与网络」 |
| 7 | 文件传输 | 4 | `transfer` | 旧「文件传输」 |
| 8 | AI 模型 | 5 | `ai` | 旧「AI 模型服务」 |
| 9 | AI 助手 | 5 | `ai` | 旧「AI 助手行为」+ 旧「AI 上下文」中的隐藏连接身份与附件上限 |
| 10 | AI 编排 | 5 | `ai` | 旧「AI 子 Agent」 |
| 11 | 技能与 MCP | 5 | `ai` | 旧「AI 上下文」中的本地技能与 MCP 服务，独立成页 |
| 12 | MCP 服务 | 5 | `mcp_server` | 新增（0.9.9）：本机 `127.0.0.1` Streamable HTTP 对外 MCP 服务设置、能力模块、审批策略与审计日志 |
| 13 | 协议插件 | 6 | `plugins` | 旧「协议插件」（已内置 / 随应用提供） |
| 14 | 通知 | 7 | `notify` | 旧「通知」，弹出位置采用 Rex 六宫格视觉选择器 |
| 15 | 数据与日志 | 7 | `log` | 旧「数据与日志」 |

## 二次操作浮层与弹窗（27 个）

- **AI 模型与服务**：`modal.ai_model_add`、`modal.ai_model_edit`、`popover.ai_model_catalog`、`card.ai_provider_new`、`modal.ai_model_delete`、`modal.ai_provider_delete`、`modal.ai_role_template`
- **技能与 MCP**：`modal.mcp_add_http`、`modal.mcp_edit_stdio`、`modal.mcp_detail`、`popover.mcp_menu`、`modal.skill_detail`、`popover.skill_menu`
- **外观、终端与快捷键**：`overlay.material_preview_bar`、`popover.font_chooser`、`popover.alignment`、`popover.shortcuts_tabs_1_9`、`popover.shortcuts_menu`、`modal.keybinding.capture`、`modal.keybinding.conflict`
- **插件、网络与数据确认**：`modal.plugin_info`、`modal.custom_term`、`modal.credential_switch`、`modal.record_cleanup`、`modal.data_cleanup_all`、`modal.reset_confirm`、`modal.unsaved_confirm`

## 全应用更新流程精简

- **常规状态全部页内化**：`通用` 页面顶卡直接承载 7 种状态（已是最新、检查中、发现新版本与更新说明、下载与校验进度、已就绪、下载/检查失败、需手动安装），并提供三档分段控件「自动更新」（`手动` / `仅提醒` / `自动下载`，映射到 `auto_check` 与 `auto_download`）。常规检查与下载不再弹出模态窗。
- **模态窗仅保留重启前安全确认（6 态）**：`draft_blocked`（未保存内容阻断与强制安装入口）、`confirm`（活跃工作清单确认）、`draining`（逐项结束进度）、`blocked`（超时 15 秒等待释放）、`handoff`（三步交接流水线）、`cancel_pending`（不可取消等待安装程序确认）。
- **工作区与系统入口**：
  - macOS 应用菜单与状态文案联动（检查更新 / 发现新版本 / 正在下载 / 重启并更新），常规条目打开「偏好设置 → 通用」，就绪态直接触发重启前安全确认。
  - 通知中心与 Toast 同步四类更新提示（发现新版本、正在后台下载、已下载完成、下载失败）。
  - 取消更新后仍有收尾任务时，工作区展示非阻塞 `draining_pill`（`更新已取消 · 仍有 N 项工作正在收尾` + `查看进度`）。
- **包外独立安装与启动恢复窗口**：升级 `ZeroWorkUpdater`（安装中四步清单、已恢复原版本、需要兼容版本修复）及启动被未完成事务暂停时的提示窗，保留原有事务锁、原子替换、签名校验与数据隔离契约。
