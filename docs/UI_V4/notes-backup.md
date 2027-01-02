# 笔记整库备份与迁移 · 设计规范

本规范定义 ZeroWork「我的笔记」整库导入与导出方案（换机迁移与异地备份），对应功能设计规范 [V0.9.7_PATCH_NOTES_BACKUP.md](../SPEC/V0.9.7_PATCH_NOTES_BACKUP.md) 与可编辑总稿 [notes-backup.svg](notes-backup.svg)（`1600 × 1220`，4 个面板）。视觉风格对齐 [settings.svg](settings.svg)（15 页 7 分组 Rex 偏好设置、卡片外置标题与胶囊按钮）及 [README.md](README.md) 的 Rex / Orchard Breeze 浅色暖白 / 鼠尾草绿基准；原生实现始终读取当前主题 token（`src/ui/app_theme.zig`）。

## 1. 总稿面板清单（[notes-backup.svg](notes-backup.svg)）

| 面板 ID | 区域与尺寸（pt） | 对应界面与状态 |
| --- | --- | --- |
| `panel_settings_notes_backup` | `760 × 572` | `偏好设置 → 笔记`：完整 15 页 7 分组色底徽标侧栏、无底线顶栏（`< | >` + 标题 + 关闭钮），「编辑行为」与新增「备份与迁移」Rex 分组卡片（标题外置、胶囊按钮） |
| `panel_export_backup_dialog` | `760 × 572` | 导出笔记备份弹窗（宽 `468pt`，对齐 `settings.svg` `modal.*`）：汇总条、知识库多选、附加内容勾选、`「本地目录」` 排除说明、导出前草稿保存提示 |
| `panel_import_backup_dialog` | `760 × 568` | 导入笔记备份弹窗（宽 `484pt`，对齐 `settings.svg` `modal.*`）：备份包摘要与校验状态徽标、差异冲突提示条、三种冲突处理策略单选与原子校验说明 |
| `panel_backup_progress_result` | `760 × 568` | 右上角进度与结果气泡（宽 `324pt`，对齐 [export-quit-bubbles.md](export-quit-bubbles.md)）：导出进行中 / 导入已完成（含 `8s` 倒计时） / 校验失败 |

## 2. 入口设计与信息架构

| 入口位置 | 对应模块 | 职责与交互 |
| --- | --- | --- |
| **偏好设置 → 笔记**（主入口） | `src/config/settings_parts/settings_notes.zig` | 新增「备份与迁移」分组卡片，实时展示知识库数 / 笔记数 / 图片数 / 总占用与最近备份时间，提供「导出全部笔记…」与「导入备份包…」两个主入口 |
| **笔记工作台侧栏**（快捷入口） | `src/plugins/notes/web_src/src/sidebar.js` | 侧栏头部更多菜单新增「备份与迁移 → 导出全部笔记… / 导入备份包…」，直接唤起同一套模态弹窗与后台任务 |
| **偏好设置 → 数据与日志**（联动入口） | `src/config/settings_parts/settings_data.zig` | 在「导出与清理」中提供跳转至 `笔记 → 备份与迁移` 的快捷行或联动说明，避免重复维护两套交互 |

## 3. 备份范围与边界

| 类别 | 默认状态 | 存储来源与说明 |
| --- | --- | --- |
| 全部活跃知识库 | 必选（支持勾选子集） | `notes/libraries/<lib_id_hex>/library.json`（含目录树、排序、AI 读写权限） |
| 笔记正文与元信息 | 必选（随所选库） | `notes/libraries/<lib_id_hex>/documents/<note_id_hex>.json`（含 Markdown 正文、只读锁、时间戳） |
| 内容寻址图片资源 | 必选（随所选库） | `notes/libraries/<lib_id_hex>/assets/<sha256>.png` |
| 历史版本 | 默认勾选 | `notes/libraries/<lib_id_hex>/versions/<note_id_hex>/*.json`（界面展示估算体积） |
| 快速便签（5 槽位） | 默认勾选 | `scratchpad/state.json`（与 `notes/libraries/` 隔离存储，导出时可一并打包） |
| 回收站已删除项 | 默认不勾选 | 含已软删除的知识库、目录与笔记记录 |
| 「本地目录」外部文件 | 明确排除 | `notes/local-files.json` 指向外部磁盘路径，换机后路径失效，不随备份打包；导出弹窗中保留真实提示文案 |

**未保存草稿保护**：触发导出前先刷写当前打开的 `DocumentSession` 未保存草稿；若存在保存失败的草稿则阻断导出并提示先处理冲突或保存错误，避免导出过期内容。

## 4. 备份包格式（`.zwnotes`）与存储结构

- **容器格式**：标准 ZIP 归档（默认扩展名 `.zwnotes`，导入同时兼容 `.zip`）。复用项目已链接的 macOS 系统 `libarchive`（`build.zig` 已配置 `linkSystemLibrary("archive")`），无需引入第三方打包依赖。
- **默认文件名**：`ZeroWork-Notes-Backup-YYYYMMDD-HHMM.zwnotes`
- **包内目录结构**：

```text
ZeroWork-Notes-Backup-YYYYMMDD-HHMM.zwnotes
├── manifest.json                         # 清单：schema_version、导出时间、应用版本、统计计数、全部文件 SHA-256
├── libraries/
│   └── <lib_id_hex>/
│       ├── library.json                  # 知识库元数据与目录树
│       ├── documents/
│       │   └── <note_id_hex>.json        # 笔记正文与元信息
│       ├── versions/                     # 可选：历史版本
│       │   └── <note_id_hex>/
│       │       └── <version>.json
│       └── assets/                       # 内容寻址图片
│           └── <sha256>.png
└── scratchpad/
    └── state.json                        # 可选：5 槽位快速便签
```

## 5. 导入冲突策略与原子性保障

### 5.1 三种冲突策略

| 策略 | 行为说明 | 快速便签处理 |
| --- | --- | --- |
| **智能合并（推荐，默认）** | 新项直接导入；同 ID 同内容自动跳过；同 ID 内容有差异时保留本地记录，并将备份版本另存为副本（标题附 `（导入备份 YYYY-MM-DD）`）；同名不同 ID 的知识库自动加 `（导入）` 后缀 | 默认仅填充本地为空的槽位，不覆盖已有内容 |
| **作为新知识库导入** | 为全部导入的知识库、目录与笔记重新生成 UUID，同步重写内部引用并保留结构与图片资源，与现有数据完全隔离 | 按可选设置合并到空槽位或跳过 |
| **以备份覆盖同 ID 笔记** | 覆盖前先将本地旧正文写入该笔记 `versions/` 快照，保证可回退；不删除备份中不存在的本地知识库 | 仅覆盖备份包内非空的对应槽位，保留本地其余槽位 |

### 5.2 安全校验与原子提交

- **导出安全性**：
  - 使用 `createFileAtomic` 写入目标文件（权限 `0600`），写入中途取消或失败不留残余文件。
  - 复用 `document_export.zig` 的 `outsidePrivate` 守卫，禁止导出到 `~/Library/Application Support/com.zerowork.app/` 及其子目录内部。
- **导入安全性与限制**：
  - 先解压至应用私有临时暂存目录，完成全部验证后再提交；任一步失败立即回滚并清理暂存目录，不修改现有笔记。
  - 拒绝 Zip Slip 路径穿越、绝对路径、符号链接、硬链接及加密条目。
  - 硬上限：解压总大小 `1 GiB`、单条笔记复用 `max_note_bytes`（`8 MiB`）、`library.json` 复用 `max_library_bytes`（`1 MiB`）、单张图片 `16 MiB`、总条目数 `50,000`。
  - 完整性校验：解析并校验 `manifest.json` 的 `schema_version`、全部文件 SHA-256 以及图片 `assets/<sha256>.png` 的内容寻址摘要。
  - 并发一致性：提交阶段持有 `Store` 互斥锁，完成后刷新目录树、统计信息与已打开文档视图。

## 6. 进度、取消与反馈气泡

复用并对齐 [export-quit-bubbles.md](export-quit-bubbles.md) 的 `324pt` 右上角气泡规范（`z_index = 2100`，挂载于 `popover_portal_root`，通过 `collectNotesWebOcclusions` 执行跨层抠洞）：

| 状态 | 核心元素 | 操作与关闭 |
| --- | --- | --- |
| **导出 / 导入进行中** | 进度环 + 标题（如 `正在导出笔记备份`）+ 等宽百分比 + 文件名 + 当前阶段（如 `正在打包图片资源 (16/24)`）+ `4pt` 进度条 | 右下角「取消」中止任务并清理临时文件 |
| **已完成** | 成功图标 + 标题（如 `笔记备份已导入`）+ 文件名 + 统计摘要（`新增 63 篇 · 另存副本 5 篇 · 跳过 0 篇`） | 左侧 `8s` 倒计时（悬停/焦点暂停）；右侧「关闭」与主按钮「查看笔记」（导出态可为「在访达中显示」） |
| **失败 / 校验未通过** | 错误图标 + 标题（如 `无法导入备份包`）+ 文件名 + 具体原因（`danger_ink`） | 右侧「关闭」与主按钮「重新选择」 |

## 7. 源码落地映射与回归测试清单

| 模块路径 | 变更类型 | 职责 |
| --- | --- | --- |
| `src/update/archive_abi.h` | 扩展 | 补充 `archive_write_*` 与相关条目属性 C ABI 声明（或独立放在备份模块内） |
| `src/plugins/notes/backup_archive.zig` | 新增 | 基于系统 `libarchive` 封装 `.zwnotes`（ZIP）的流式打包、安全解包与路径/大小/链接限制 |
| `src/plugins/notes/backup.zig` | 新增 | `manifest.json` 生成与 SHA-256 校验、统计汇总、草稿刷写检查、三种冲突策略与原子提交 |
| `src/plugins/notes/view.zig` | 修改 | 挂载导出/导入模态弹窗、文件选择器、后台任务调度与气泡状态联动 |
| `src/plugins/notes/web_src/src/sidebar.js` | 修改 | 侧栏头部更多菜单增加「备份与迁移」入口 |
| `src/config/settings_parts/settings_notes.zig` | 修改 | 新增「备份与迁移」分组卡片与统计读取钩子 |
| `src/config/settings_parts/settings_data.zig` | 修改 | 「导出与清理」区域增加前往笔记备份的联动入口 |
| `src/ui/export_bubble.zig` | 扩展 | 兼容整库备份的阶段文案、结果统计摘要与「查看笔记 / 重新选择」动作 |

**建议回归测试**：
1. 完整导出 → 空库导入往返测试（校验目录树、笔记正文、AI 权限、只读锁、历史版本、图片引用与快速便签）。
2. 草稿保护测试（存在未保存草稿时先刷写再导出；保存失败时阻断导出）。
3. 导出目标目录守卫测试（拒绝写入应用私有数据目录，取消时无残余文件）。
4. 恶意与损坏包拒绝测试（Zip Slip、符号链接、硬链接、加密条目、超限条目、SHA-256 不匹配、图片摘要不匹配）。
5. 三种冲突策略测试（智能合并跳过同内容/另存差异副本、作为新知识库重生成 UUID、覆盖前自动写入 `versions/` 快照）。
6. 「本地目录」外部 Markdown 文件被排除在导出包外且不受导入影响。
