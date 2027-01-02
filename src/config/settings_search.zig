//! Search terms are product labels and schema keys, independent of UI nodes.
const std = @import("std");

pub const surface_preferences_terms = "材质风格 现代玻璃 融合主题 原始主题 界面密度 舒展 紧凑 surface_style modern blend_theme use_theme density comfortable compact";

pub const page_terms = [_][]const u8{
    "通用 关于 更新 版本 自动更新 手动 仅提醒 自动下载 自动 检查 下载 偏好 正式版 通道 GitHub release update version auto_check auto_download channel 应用图标 图标背景 透明背景 黑底 白底 Dock icon_background 系统集成 Finder 访达 右键菜单 打开方式 Markdown 默认应用 命令行工具 zw 速记浮窗 system_integration markdown_default cli_tool",
    "界面 外观材质 材质风格 现代玻璃 融合主题 原始主题 界面密度 舒展 紧凑 顶栏 工具栏 常驻 悬停显示 沉浸模式 toolbar_behavior on_hover always 默认隐藏侧栏 sidebar_collapsed 背景 图片 目录 轮播 顺序 随机 间隔 source order interval_minutes 材质 模糊 透明度 fit 对齐 blur_px background path alignment_x alignment_y transparency " ++ surface_preferences_terms,
    "主题 theme 主题库 浅色 深色 收藏 导入 itermcolors",
    "终端 字体 字号 行高 光标 font cursor font_family font_size font_weight line_height 字体平滑 线性校正 字距 连字 增强文本对比度 强制主题色板 广色域 Display P3 font_smoothing text_linear_correction letter_spacing font_ligatures minimum_contrast force_theme_palette use_display_p3 cursor_style 时间戳 高亮 补全 input_line_highlight timestamp_gutter 命令信息 command_info 边缘背景延伸 内边距填充 复制流光 复制闪光 平滑滚动 padding_fill copy_pulse smooth_scroll 最大显示行数 回滚 scrollback_limit completion enabled",
    "笔记 排版 正文字体 代码字体 字号 行高 页面宽度 窄栏 标准 宽屏 铺满 自定义 标题编号 目录 默认目录 悬浮 固定 隐藏 富文本 源码 代码块 自动换行 Markdown 备份 迁移 导入 导出 zwnotes font_family font_size line_height code_font_sync_terminal code_font_family code_font_size page_width page_width_px heading_numbering toc_mode code_wrap default_mode backup",
    "快捷键 页签 分栏 新建 关闭 序号 直达 上一个 下一个 最近使用 聚焦上一个分栏 聚焦下一个分栏 previous_pane next_pane split tab 终端 应用 复制 粘贴 搜索 补全 采纳 快速连接 立即重连 侧栏 AI 上传 广播 笔记 浮窗 目录 notes_float notes_directory terminal",
    "SSH 网络 连接 保活 KeepAlive 超时 终端 TERM 压缩 keepalive_sec connect_timeout_sec compression 自动 会话 初始化 命令 状态 shell integration auto_shell_integration 断线 自动重连 最大次数 退避 输入缓存 auto_reconnect reconnect_max reconnect_backoff buffer_input SOCKS5 默认值 本地端口 绑定地址 socks_port socks_bind 双因素 认证 验证码 OTP TOTP 自动填充 otp_modal totp_autofill",
    "文件传输 连接隔离 独立传输连接 共享通道限速 dedicated_connection shared_pacing_kbps SFTP 引擎 滑动窗口 块大小 断点续传 MD5 完成校验 最大并发任务 window_chunks chunk_kb resume verify_md5 max_tasks 默认行为 默认下载目录 同名 重命名 冲突 每次询问 download_dir conflict_policy",
    "AI 模型 模型服务 Provider API Key 地址 endpoint anthropic OpenAI 兼容 Ollama 服务提供方",
    "AI 助手 助手行为 权限 确认 执行 自动执行 完全控制 permission_mode 运行方式 批处理 交互式 自行判断 每次询问 空闲后关闭 保留任务会话 execution_mode session_retention 默认服务提供方 错误提示 error_hint default_provider 步骤默认显示 聚合 折叠 展开 step_display 对话 跟进行为 排队 引导 follow_up_mode queue steer 交互式批处理回退 interactive_batch_fallback 上下文 隐藏连接身份 来源 脱敏 隐私 IP 主机 用户 redact_ip 附件 图片 本地 文本 文件 引用 attachment",
    "AI 编排 子 Agent 默认上下文 独立 继承 复用策略 每次新建 优先复用 模型决定 预算 并发 上限 child_context_mode child_reuse_policy child_max_active child_request_concurrency model_slots 子任务 停滞 催父 阈值 swarm_stall_minutes swarm_stall_parent_minutes 角色模板 推理强度",
    "技能与 MCP 本地技能 技能 SKILL MCP 服务 工具 导入 stdio HTTP 环境变量 请求头",
    "MCP 服务 对外 MCP Streamable HTTP 127.0.0.1 端口 访问令牌 Bearer Token 审批 急停 审计日志 批处理 交互终端 KVM 笔记 版本 自动备份 enabled port approval_mode approval_timeout_sec allow_host_catalog allow_session_use allow_local_terminal allow_borrowed_session_write allow_batch_exec allow_interactive_terminal allow_remote_files allow_transfers allow_notes_read allow_notes_write note_auto_backup_ratio note_auto_backup_bytes allow_kvm_read allow_kvm_input session_retention idle_close_minutes max_concurrent_sessions max_kvm_screenshot_width max_kvm_screenshot_height audit_log_enabled",
    "协议 插件 Local zsh SSH SFTP 浏览器 Web 标签页 后台 自动休眠 background_hibernation 已内置 随应用提供 权限 版本",
    "应用内通知 通知 弹出位置 通知位置 position 左上 顶部居中 右上 左下 底部居中 右下 事件提醒 传输完成 断线 重连 AI 助手 回合 结束 终端 Bell 声音 transfer_done reconnect ai_ready bell 注意标记 勿扰 非活跃 后台 标签 图标 跳动 圆点 时段 tab_dot quiet_hours",
    "数据 日志 位置 凭据 钥匙串 本地 配置目录 明文 600 config_dir cache_dir logs_dir 会话记录 缓冲 上限 快照 间隔 保留 天数 导出格式 ring_mb checkpoint_sec retention_days export_format 导出 清理 清空 删除 会话 诊断 笔记 备份 迁移 export clear backup",
};

pub fn matches(query: []const u8, text: []const u8) bool {
    const needle = std.mem.trim(u8, query, " \t\r\n");
    if (needle.len == 0) return true;
    if (needle.len > text.len) return false;
    for (0..text.len - needle.len + 1) |start| if (std.ascii.eqlIgnoreCase(needle, text[start..][0..needle.len])) return true;
    return false;
}
pub fn pageMatches(query: []const u8, page: usize) bool {
    return page < page_terms.len and matches(query, page_terms[page]);
}
pub fn firstPage(query: []const u8) ?usize {
    // Scalar settings take precedence over shortcut rows mentioning the same
    // action, e.g. “重连” opens the four SSH fields before its key binding.
    for ([_]usize{ 0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 5 }) |index| if (matches(query, page_terms[index])) return index;
    return null;
}
