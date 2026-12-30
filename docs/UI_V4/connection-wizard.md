# SSH 连接向导

对应 V0.1.3 SSH 连接设计，总稿 [connection-wizard.svg](connection-wizard.svg)（`3436 × 3874`，共 15 张，覆盖新建／编辑连接的三步流程、保存错误与代理配置）。SVG 配色已统一对齐 [settings.svg](settings.svg) 的 Rex 浅色暖白 / 鼠尾草绿基准；原生实现按当前主题 token 渲染。

| 状态 | 逻辑视口 | 对应总稿 |
| --- | --- | --- |
| 连接与认证 | `824 × 508` | [connection-wizard.svg](connection-wizard.svg) |
| 连接与认证 · 高级选项 | `824 × 644` | [connection-wizard.svg](connection-wizard.svg) |
| 连接路径 · 直连／跳板卡片 | `760 × 352` | [connection-wizard.svg](connection-wizard.svg) |
| 连接路径 · 纵向拓扑 | `760 × 596` | [connection-wizard.svg](connection-wizard.svg) |
| 连接路径 · 插入跳板选择 | `760 × 386` | [connection-wizard.svg](connection-wizard.svg) |
| 核对与测试 | `824 × 540` | [connection-wizard.svg](connection-wizard.svg) |
| 核对与测试 · 多跳 | `824 × 540` | [connection-wizard.svg](connection-wizard.svg) |
| 保存错误 · 名称重复 | `824 × 612` | [connection-wizard.svg](connection-wizard.svg) |
| 保存错误 · 配置文件写入失败（窄窗） | `860 × 480` | [connection-wizard.svg](connection-wizard.svg) |

网页连接复用同一套连接路径卡片与拓扑布局，见 [web-connection.md](web-connection.md)。
