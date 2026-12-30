# V0.6 / V0.9 网页连接 · SVG 设计

当前产品与实施依据为 [V0.6 网页连接插件](../DESIGN/V0.6_WEB_CONNECTION.md) 及 [V0.8 §4 原生独立子窗口](../DESIGN/V0.8_WORKSPACE_AI_WEB.md#4-浏览器连接支持打开新窗口方案-3独立-macos-原生子窗口)。[V0.6.1 AI 浏览器交互](../DESIGN/V0.6.1_WEB_AI_CONTROL.md) 为可选扩展。

- **设计总稿**：[web-connection.svg](web-connection.svg)（`3012 × 2184`，6 个面板，对齐 ZeroWork 0.9.1 三行浏览器 Chrome 与 `ZWWebPopupWindow` 实现）。

## 1. 总稿面板清单

| 面板 ID | 逻辑视口 | 对应状态 |
| --- | --- | --- |
| `panel_v091_web_multitab_bookmarks` | `1440×900` | 多标签浏览器（`web.tabs` 内部页签条 + `32pt` 地址栏含 `★` 与 `子窗口 2` 徽标 + 可选 `24pt` 书签栏 `web.bookmark.bar`） |
| `panel_v091_web_manual_blank` | `1440×900` | 手动输入空白页：单内部页签时自动隐藏 `web.tabs` 并把 `＋` 移至工具栏；居中展示快捷书签芯片 `web.blank_bookmarks` |
| `panel_v091_web_popup_window` | `960×600` | 独立 macOS 原生子窗口 `ZWWebPopupWindow`（`38pt` 顶栏：交通灯、归属/代理徽标、只读 URL+复制、刷新/全屏/关闭）与远端 BMC HTML5 控制台 |
| `panel_v091_web_route_states` | `1440×480` | 正在连接 SSH（3 跳链路 + 取消）与 SSH 转发已断开（重连清除登录态提示 + 重新连接 / 查看路径） |
| `panel_v091_web_bookmarks_and_menus` | `1440×440` | 书签右键菜单、编辑书签浮层、修复书签弹窗（上限 16 项校验）、子窗口列表与浏览器 `⋯` 更多菜单 |
| `panel_v091_web_editors` | `1440×500` | 编辑浏览器连接向导：预设网址 vs 手动输入 |

主机名、网址、站点内容和图表均为演示数据。Ops Monitor 是站点自身界面，不属于 ZeroWork 控件。

## 2. 现行三行浏览器 Chrome（`src/plugins/web/renderer.zig`）

1. **Row 1 · 内部页签条 `web.tabs`**：当内部页签数 `≥2` 时显示（含各页签标题、关闭与末尾 `＋` 新建内部页签）；仅 1 个页签时自动隐藏，`＋` 移入 `web.toolbar`。
2. **Row 2 · 压缩工具栏 `web.toolbar`（高 `32pt`）**：依次为 后退 `←`、前进 `→`、刷新/停止 `↻`、竖向细分隔线、地址胶囊（域名图标、可编辑 URL、右端收藏星标 `★`、有子窗口时显示 `子窗口 N` 徽标）、书签栏开关 `🔖`、（单页签时 `＋`）、更多 `⋯`。
3. **Row 3 · 可选书签栏 `web.bookmark.bar`（高 `24pt`）**：默认收起，通过书签开关或 `⋯` 菜单展开/隐藏，支持横向滚动与右键编辑/移除；空白页同时提供居中可点击 `web.blank_bookmarks` 芯片。

## 3. 网址模式、路径与书签规则

- **预设网址 / 手动输入**：预设必填起始网址并打开即建链；手动无起始网址，提交有效 URL 或点击书签后建链。两处共用地址解析，接受 HTTP/HTTPS，无协议补 HTTPS，不转搜索、不降级。
- **连接路径**：支持「直接连接」或「经 SSH 跳板」（1–8 个有序 SSH 资产，最后一台为出口）；路径配置复用 [connection-wizard.svg](connection-wizard.svg)。
- **状态文案来源**：唯一来源为 `src/plugins/web/renderer.zig` 的 `View.status` 与 `forwardingStatus`。
- **重连重置**：断线前提示「重新连接将清除网页登录、未提交内容和浏览历史。」使用全新非持久 `WKWebsiteDataStore`，仅恢复普通 GET，不重放 POST/未知请求。
- **书签**：每连接（含临时）最多 16 个书签；第 17 个提示「最多保存 16 个书签，请先移除一个」。左键直接打开，空心星收藏，右键编辑/移除；仅损坏/超限数据时进入「修复书签」。
- **独立原生子窗口 `ZWWebPopupWindow`**：原样消费 `WKUIDelegate` 传入的 `WKWebViewConfiguration` 以继承非持久数据仓、`window.opener` 与 SSH SOCKS5 代理；单会话上限 8 个，父会话关闭或重连时级联关闭并等待资源回收归零。

## 4. 原生接入与验收

| 边界 | 做法 |
| --- | --- |
| 插件注册 | 参考 [BMC 注册方式](../../src/plugins/bmc_ikvm/plugin.zig)，贡献编辑器、payload、session factory 与 content renderer |
| Zenit / AppKit | 主线程挂载真实 `WKWebView`（`NSView`），按宿主浮层/弹窗相交范围实时裁剪 `occlusions` |
| 路线与代理 | 非回环多跳：`WKWebView → 会话自有本地 SOCKS5（127.0.0.1 临时端口 + 随机代次凭证）→ SSH 出口 → 网站`；回环目标保留本机语义 |
| 回收终态 | 撤销输入/代次、结清回调、释放强引用、派生子窗口归零、transport 返回 `released` 后发布终态 |

端到端验收入口见 [端到端测试说明](../../e2e/README.md#网页连接的原生验收)。
