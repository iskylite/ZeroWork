# V0.9 笔记工作台 · 统一设计规范

本规范合并原 `notes.md` 与 `notes-workbench.md`，对应统一融合后的可编辑总稿 [notes.svg](notes.svg)（`3012 × 2424`，5 个面板）及 [V0.5 笔记方案](../DESIGN/V0.5_NOTES_PLUGIN.md)。

现行实现为 **V0.9.0 离线双模态 WebKit 富文本编辑内核**（`nonPersistentDataStore` + `zw-note://` / `zw-note-asset://`，源码位于 `src/plugins/notes/` 与 `web_assets/`），保留 Zenit 原生外壳、主标签页与 `⌥⌘N` 右侧 2/3 浮窗无缝重挂载、AI 工具链路与文档租约。视觉与外壳几何对齐 [workspace.md](workspace.md) 与 [standards.md](standards.md)。

## 1. 总稿面板清单（[notes.svg](notes.svg)）

| 面板 ID | 逻辑视口 | 对应状态 |
| --- | --- | --- |
| `panel_notes_workbench_rich` | `1440×900` | 主工作台富文本态：顶部 `28pt` 胶囊栏、双 L1 玻璃卡片（`y=40`, `gap=8`）、去重编号标题、`#1A1F1A` 深色代码块、右上目录刻尺与右下吉祥物浮岛 |
| `panel_notes_workbench_source_find` | `1440×900` | 侧栏收起态 + 源码模式（`富文本 | 源码`）+ 大文档自动切换横幅（`#zw-tier-banner`）+ 页内查找条（`#zw-find-bar`） |
| `panel_notes_floating_2_3` | `1440×900` | 连接会话上叠加 `⌥⌘N` 右侧 2/3 笔记浮窗（`960×854`）、面包屑下拉目录树与深色代码块 |
| `panel_notes_compact` | `860×480` | 窄窗响应式：顶部紧凑 `...` 工具钮、覆盖展开的 `220pt` 笔记库侧栏与紧凑编辑区 |
| `panel_notes_states_strip` | `1440×440` | 4 张核心真实状态卡：空态引导、知识库 AI 权限设置、只读锁定与保存失败条、恢复同名目录冲突弹窗 |

## 2. 统一双卡布局与材质规范

| 区域 | 逻辑几何（pt） | 材质与层级 | 对齐来源 |
| --- | --- | --- | --- |
| 窗口外留白 / 双卡间距 | `outer=6`, `gap=8`, `title_gap=6` | L0 连续玻璃画布（`orchard-breeze` / 当前主题） | `src/ui/shell_styles.zig` |
| 顶栏与折叠按钮 | `y=6..34`（`h=28`），交通灯 `cx=20/40/60`，唯一折叠按钮 `x=78..106` | 透明常态，26/28pt 圆形反馈；不再在 WebKit 内画第二个 `[|]` | `src/ui/shell_styles.zig` |
| 内容包裹式页签槽 | `x=114, y=6, h=28, r=14` | 单页签隐藏；多页签单层浅槽 + 选中无描边高对比浮起段 | `src/ui/workspace_tab_styles.zig` |
| 右侧全局工具栏 | 6 枚 `26×26` 圆形图标，`+` 与全局组间 `1×12` 细线 | 常态透明无底板，图标 `15×15` | `src/ui/shell_styles.zig` |
| 左侧笔记库卡片 | `x=6, y=40, w=238, h=854, r=12`（窄窗 `w=220`） | L1 磨砂卡片（`#F2F7EE→#EAF1E5`），`0.75px` 外轮廓 + 顶边高光 | `src/ui/sidebar_styles.zig` |
| 侧栏分组与笔记行 | 头 `h=28`（无底线），组 `h=24`，行 `h=28–30, r=8`，引导线 `1px` | 分组彩色圆点（日常 `#74618E`、项目 `#387767`、Cluskit2 `#4C64AC`、超节点 `#93633B`）；选中胶囊 `#DCEDD5→#D1E6C8` | `src/ui/sidebar_styles.zig` |
| 侧栏底部主操作 | `h=30, r=8` | 居中 `+ 新建笔记`，与 `+ 新建连接` 同形 | `src/ui/sidebar_styles.zig` |
| 右侧文档内容卡片 | `x=252, y=40, w=1182, h=854, r=12`（收起 `x=6, w=1428`） | L1 阅读面（`#FAFDF8→#F4F9F0`），与左卡等高等缘 | `src/ui/shell_styles.zig` |
| 无边框文档头栏 | `h=36`（浮窗 `h=52`），无全宽底线 | 左：文件夹 + 面包屑 + 绿点 `已保存`；右：`富文本 | 源码` 分段胶囊 + 圆形图标 | `web_assets/index.html` |
| 深色终端代码块 | `r=10`，底色 `#1A1F1A`，顶栏 `30pt` `#222822` | `shell · host` + 换行/复制/折叠，等宽 `11.5–11.8pt` | `editor.css` |
| 右侧目录刻尺 | 上中部悬停微尺（`y=200..368`） | 避开右下角吉祥物浮岛（`cx=1402, cy=852, r=19`），不展示冗余字数浮标 | `editor.css` |

> **关键对齐要点（V0.9.1）**：
> - 标题自动编号（`data-hnum`）须先检测源文本是否已包含前导数字序号（如 `1.`、`1.1`、`1.1.1.`），命中时跳过注入，避免 `1 1. 测试记录` 重复编号。
> - 宿主顶栏保留唯一侧栏折叠按钮（`sidebar.collapse`），通过命令向笔记视图透传显隐。
> - 右下角吉祥物浮岛独立于目录刻尺；空态保持空白页与「新建笔记 / 新建笔记库」操作，不自动建库。
> - 浮窗与主页面复用同一 `DocumentSession` 与编辑实例，保存失败阻止跳转/销毁并保留草稿。

## 3. 编辑器功能与代码映射

| 区域 / ID | 对应源码模块 | 行为与约束 |
| --- | --- | --- |
| `zw-sidebar` / `zw-tree` / `zw-sidebar-search-wrap` | `src/plugins/notes/view.zig` + `web_src/src/sidebar.js` | 恢复 `workspace_rail_host` 托管左卡片或透出 L0 双卡间距；支持标题/正文检索与树过滤 |
| `zw-topbar` / `zw-breadcrumb` / `zw-btn-mode` | `web_assets/index.html` + `editor.css` | 富文本 / 源码双模态切换，面包屑点击在浮窗内展开全部笔记树（宽 `300`, 上限高 `352`） |
| `zw-tier-banner` | `web_assets/index.html` | 大文档自动切源码极速模式，提供「仍以富文本打开」与关闭入口 |
| `zw-find-bar` | `web_assets/index.html` | 页内查找（`⌘F`）：区分大小写 `Aa`、计数、`↑/↓`（`⇧Enter`/`Enter`）与 `Esc` 关闭 |
| `zw-rich-root` / `zw-source-wrap` | `web_src/src/rich_editor.js` | 标题去重编号、`` ``` `` 配对 fence 自动补全、代码块折叠与异步解析稳定行高、图片原尺寸上限缩放（`scale = min(1, content_width / natural_width)`） |
| `zw-toc-rail` / `zw-toc` | `editor.css` | 右侧上中部微尺与悬浮/固定目录卡片 |
| `zw-empty-state` / `zw-lightbox` / `zw-popover` | `web_assets/index.html` | 空态按钮、图片放大预览与块操作浮层 |

## 4. AI 权限、只读与快捷键

| 状态 | 控制对象 | 生命周期 |
| --- | --- | --- |
| 允许 AI 读取 | 整库及其后代 | 持久化、默认关闭 |
| 允许 AI 创建和更新 | 整库及其后代的笔记 | 持久化、默认关闭；开启连带开启读取，关闭读取一并关闭 |
| 文档只读 | 单篇标题、正文、图片及变更操作 | 持久化，手动解除；设锁先原子保存草稿，失败不伪报锁定 |
| 渲染暂停 | 不可见笔记呈现 | 自动按可见性控制，重开增量恢复 |

AI 写入仅限已授权且已存在的笔记库内创建与更新，不得删除、建库/建目录、移动或解除只读，更新须携带版本防冲突。

| 动作 | 键位／入口 | 行为 |
| --- | --- | --- |
| 笔记浮窗 | `⌥⌘N` | 任意连接会话/组唤出或收起；标准页前台则聚焦 |
| 笔记库开关 | `⌥⌘B`（`⌘B` 保留加粗） | 切换目录树 |
| 页内查找 | `⌘F` | 展开 `#zw-find-bar`，`Enter` / `⇧Enter` 切换匹配 |
| 保存／撤销 | `⌘S`／`⌘Z`、`⇧⌘Z` | 按焦点与只读处理，不透传 PTY/KVM |
| 收起浮窗 | 头部关闭／`⌥⌘N`／最外层 `Escape` | 按 IME → 子弹层 → 窄窗目录 → 块编辑 → 查找 → 收起浮窗分层处理 |

## 5. 验证状态

- **已验证（设计稿与自动化）**：
  - 融合后的 [notes.svg](notes.svg)（5 面板，123 个唯一 ID）已通过 XML 合法性、唯一 ID、无 `<image>` / `<script>` / `<foreignObject>` 与无评审标注检查，并经 headless Chrome 1:1 渲染目视复核。
  - WebKit 编辑内核：`src/plugins/notes/web_src/` 完成 `npm run build`（`web_assets/editor.js`：885.0 KB raw / 290.5 KB gzip）与 `npm test`（`16/16` 通过，含 `hasLeadingHeadingNumber` 去重测试）。
  - 原生壳体与契约：`zig build` 完整构建通过；`test-plugin-fixture` 通过；`test-ui`（3,393 passed / 20 skipped / 5 项未改动模块既有失败）与 `test-appearance`（2,129 passed / 6 skipped / 1 项未改动 `config.web_host_keys` 既有失败）中涉及本次改动的模块（`background_layers.zig` 含新增双卡背景单测、`workspace.zig`、`notes/web_surface.zig` 含 `layout_state` 与新主题 token 编码单测、`notes/view.zig`）均无失败。
- **待实机核对**：macOS 真实运行窗口中的双 L1 玻璃卡片光学质感、深/浅色与 `use_theme` 切换、宽窄窗过渡、侧栏拖拽调宽、滚动条与右下吉祥物避让及中文输入法实机体验尚未执行（本次未打包/覆盖安装 `/Applications/ZeroWork.app`）。
