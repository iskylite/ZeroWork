const std = @import("std");

pub const Page = struct { name: []const u8, config_section: []const u8, description: []const u8 };
pub const ConfigKey = struct { page: []const u8, section: []const u8, key: []const u8 };
pub const keys = [_]ConfigKey{
    .{ .page = "通用", .section = "ui", .key = "icon_background" },
    .{ .page = "主题", .section = "ui", .key = "theme" },
    .{ .page = "终端", .section = "ui", .key = "font_family" },
    .{ .page = "终端", .section = "ui", .key = "font_size" },
    .{ .page = "终端", .section = "ui", .key = "font_weight" },
    .{ .page = "终端", .section = "ui", .key = "line_height" },
    .{ .page = "终端", .section = "ui", .key = "font_sync_terminal" },
    .{ .page = "终端", .section = "ui", .key = "font_smoothing" },
    .{ .page = "终端", .section = "ui", .key = "text_linear_correction" },
    .{ .page = "终端", .section = "ui", .key = "cursor_style" },
    .{ .page = "界面", .section = "ui", .key = "sidebar_collapsed" },
    .{ .page = "终端", .section = "ui", .key = "input_line_highlight" },
    .{ .page = "终端", .section = "ui", .key = "timestamp_gutter" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "keepalive_sec" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "reconnect_max" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "reconnect_backoff" },
    .{ .page = "文件传输", .section = "transfer", .key = "dedicated_connection" },
    .{ .page = "文件传输", .section = "transfer", .key = "window_chunks" },
    .{ .page = "文件传输", .section = "transfer", .key = "chunk_kb" },
    .{ .page = "文件传输", .section = "transfer", .key = "download_dir" },
    .{ .page = "文件传输", .section = "transfer", .key = "verify_md5" },
    .{ .page = "文件传输", .section = "transfer", .key = "shared_pacing_kbps" },
    .{ .page = "AI 助手", .section = "ai", .key = "default_provider" },
    .{ .page = "AI 助手", .section = "ai", .key = "permission_mode" },
    .{ .page = "AI 助手", .section = "ai", .key = "redact_ip" },
    .{ .page = "AI 助手", .section = "ai", .key = "error_hint" },
    .{ .page = "数据与日志", .section = "log", .key = "ring_mb" },
    .{ .page = "数据与日志", .section = "log", .key = "checkpoint_sec" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "connect_timeout_sec" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "term" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "compression" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "auto_shell_integration" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "auto_reconnect" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "buffer_input" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "socks_port" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "socks_bind" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "otp_modal" },
    .{ .page = "SSH 与网络", .section = "ssh", .key = "totp_autofill" },
    .{ .page = "文件传输", .section = "transfer", .key = "resume" },
    .{ .page = "文件传输", .section = "transfer", .key = "max_tasks" },
    .{ .page = "文件传输", .section = "transfer", .key = "conflict_policy" },
    .{ .page = "通知", .section = "notify", .key = "transfer_done" },
    .{ .page = "通知", .section = "notify", .key = "reconnect" },
    .{ .page = "通知", .section = "notify", .key = "ai_ready" },
    .{ .page = "通知", .section = "notify", .key = "bell" },
    .{ .page = "通知", .section = "notify", .key = "tab_dot" },
    .{ .page = "通知", .section = "notify", .key = "quiet_hours" },
    .{ .page = "数据与日志", .section = "log", .key = "retention_days" },
    .{ .page = "数据与日志", .section = "log", .key = "export_format" },
    .{ .page = "终端", .section = "completion", .key = "enabled" },
    .{ .page = "界面", .section = "ui.materials", .key = "blur_px" },
    .{ .page = "界面", .section = "ui.materials", .key = "surface_style" },
    .{ .page = "界面", .section = "ui", .key = "density" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "enabled" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "path" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "source" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "order" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "interval_minutes" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "fit" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "alignment_x" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "alignment_y" },
    .{ .page = "界面", .section = "ui.materials.background", .key = "transparency" },
    .{ .page = "终端", .section = "ui", .key = "scrollback_limit" },
    .{ .page = "AI 助手", .section = "ai", .key = "execution_mode" },
    .{ .page = "AI 助手", .section = "ai", .key = "session_retention" },
    .{ .page = "终端", .section = "ui", .key = "command_info" },
    .{ .page = "通用", .section = "updates", .key = "auto_check" },
    .{ .page = "通用", .section = "updates", .key = "auto_download" },
    .{ .page = "AI 助手", .section = "ai", .key = "step_display" },
    .{ .page = "AI 助手", .section = "ai", .key = "follow_up_mode" },
    .{ .page = "AI 编排", .section = "ai", .key = "child_context_mode" },
    .{ .page = "AI 编排", .section = "ai", .key = "child_reuse_policy" },
    .{ .page = "AI 助手", .section = "ai", .key = "interactive_batch_fallback" },
    .{ .page = "AI 编排", .section = "ai", .key = "child_max_active" },
    .{ .page = "AI 编排", .section = "ai", .key = "child_request_concurrency" },
    .{ .page = "AI 编排", .section = "ai", .key = "model_slots" },
    .{ .page = "AI 助手", .section = "ai", .key = "max_attached_per_owner" },
    .{ .page = "AI 编排", .section = "ai", .key = "swarm_stall_minutes" },
    .{ .page = "AI 编排", .section = "ai", .key = "swarm_stall_parent_minutes" },
    .{ .page = "终端", .section = "ui", .key = "minimum_contrast" },
    .{ .page = "终端", .section = "ui", .key = "force_theme_palette" },
    .{ .page = "终端", .section = "ui", .key = "use_display_p3" },
    .{ .page = "终端", .section = "ui", .key = "letter_spacing" },
    .{ .page = "终端", .section = "ui", .key = "font_ligatures" },
    .{ .page = "终端", .section = "ui", .key = "padding_fill" },
    .{ .page = "终端", .section = "ui", .key = "copy_pulse" },
    .{ .page = "终端", .section = "ui", .key = "smooth_scroll" },
    .{ .page = "界面", .section = "ui", .key = "toolbar_behavior" },
    .{ .page = "通知", .section = "notify", .key = "position" },
    .{ .page = "笔记", .section = "notes", .key = "font_family" },
    .{ .page = "笔记", .section = "notes", .key = "font_size" },
    .{ .page = "笔记", .section = "notes", .key = "line_height" },
    .{ .page = "笔记", .section = "notes", .key = "code_font_sync_terminal" },
    .{ .page = "笔记", .section = "notes", .key = "code_font_family" },
    .{ .page = "笔记", .section = "notes", .key = "code_font_size" },
    .{ .page = "笔记", .section = "notes", .key = "page_width" },
    .{ .page = "笔记", .section = "notes", .key = "page_width_px" },
    .{ .page = "笔记", .section = "notes", .key = "heading_numbering" },
    .{ .page = "笔记", .section = "notes", .key = "toc_mode" },
    .{ .page = "笔记", .section = "notes", .key = "code_wrap" },
    .{ .page = "笔记", .section = "notes", .key = "default_mode" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "enabled" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "port" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "approval_mode" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "approval_timeout_sec" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_host_catalog" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_session_use" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_local_terminal" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_borrowed_session_write" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_batch_exec" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_interactive_terminal" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_remote_files" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_transfers" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_notes_read" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_notes_write" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "note_auto_backup_ratio" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "note_auto_backup_bytes" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_kvm_read" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "allow_kvm_input" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "session_retention" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "idle_close_minutes" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "max_concurrent_sessions" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "max_kvm_screenshot_width" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "max_kvm_screenshot_height" },
    .{ .page = "MCP 服务", .section = "mcp_server", .key = "audit_log_enabled" },
};
pub const sections = [_][]const u8{ "ui", "ui.materials", "ui.materials.background", "completion", "transfer", "ssh", "ai", "log", "notify", "updates", "notes", "mcp_server" };

pub fn keyExists(section: []const u8, key: []const u8) bool {
    for (keys) |entry| if (std.mem.eql(u8, entry.section, section) and std.mem.eql(u8, entry.key, key)) return true;
    return false;
}

pub fn sectionExists(section: []const u8) bool {
    for (sections) |candidate| if (std.mem.eql(u8, candidate, section)) return true;
    return false;
}

pub fn formatPages(buffer: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    for (pages, 0..) |page, index| {
        if (index != 0) try writer.writeByte('\n');
        try writer.print("{s} [{s}] — {s}", .{ page.name, page.config_section, page.description });
    }
    return writer.buffered();
}

pub const pages = [_]Page{
    .{ .name = "通用", .config_section = "updates", .description = "应用版本、自动更新、Dock 图标与系统集成" },
    .{ .name = "界面", .config_section = "ui", .description = "外观材质、界面密度、顶栏与背景图片；保存后全局生效" },
    .{ .name = "主题", .config_section = "ui", .description = "选择或导入应用与终端配色方案" },
    .{ .name = "终端", .config_section = "ui", .description = "字体排版、色彩渲染、光标与工作区显示；保存后全局生效" },
    .{ .name = "笔记", .config_section = "notes", .description = "正文字体、代码字体、页面宽度、标题编号与目录默认行为；保存后全局生效" },
    .{ .name = "快捷键", .config_section = "ui", .description = "逐项录制应用快捷键；Tab 与 Control 保留给远端" },
    .{ .name = "SSH 与网络", .config_section = "ssh", .description = "连接、重连与认证默认值；保存后用于后续连接" },
    .{ .name = "文件传输", .config_section = "transfer", .description = "连接隔离、传输引擎与下载默认值；运行任务保留原设置" },
    .{ .name = "AI 模型", .config_section = "ai", .description = "配置模型服务连接与可用模型；保存后用于新对话" },
    .{ .name = "AI 助手", .config_section = "ai", .description = "权限、运行方式、对话显示与上下文隐私" },
    .{ .name = "AI 编排", .config_section = "ai", .description = "子 Agent 预算上限、多智能体编排与角色模板" },
    .{ .name = "技能与 MCP", .config_section = "ai", .description = "管理本地技能 SKILL.md 与 MCP 工具服务" },
    .{ .name = "MCP 服务", .config_section = "mcp_server", .description = "管理本机 127.0.0.1 Streamable HTTP 对外 MCP 服务、权限模块、审批策略与审计日志" },
    .{ .name = "协议插件", .config_section = "plugins", .description = "查看内置与随应用提供的协议服务" },
    .{ .name = "通知", .config_section = "notify", .description = "弹出位置、事件提醒、标签标记与勿扰时段" },
    .{ .name = "数据与日志", .config_section = "log", .description = "本地配置、会话记录、日志导出与清理" },
};

pub const general_index = indexOf("通用");
pub const interface_index = indexOf("界面");
pub const themes_index = indexOf("主题");
pub const terminal_index = indexOf("终端");
pub const notes_index = indexOf("笔记");
pub const keys_index = indexOf("快捷键");
pub const ssh_index = indexOf("SSH 与网络");
pub const transfer_index = indexOf("文件传输");
pub const ai_models_index = indexOf("AI 模型");
pub const ai_behavior_index = indexOf("AI 助手");
pub const ai_orchestration_index = indexOf("AI 编排");
pub const ai_extensions_index = indexOf("技能与 MCP");
pub const mcp_server_index = indexOf("MCP 服务");
pub const plugins_index = indexOf("协议插件");
pub const notifications_index = indexOf("通知");
pub const data_index = indexOf("数据与日志");

fn indexOf(comptime name: []const u8) usize {
    for (pages, 0..) |page, index| {
        if (std.mem.eql(u8, page.name, name)) return index;
    }
    @compileError("Unknown settings page: " ++ name);
}

test "settings page map covers sixteen documented pages" {
    try std.testing.expectEqual(@as(usize, 16), pages.len);
    try std.testing.expectEqual(@as(usize, 4), notes_index);
    try std.testing.expectEqual(@as(usize, 12), mcp_server_index);
    try std.testing.expectEqualStrings("notes", pages[notes_index].config_section);
    try std.testing.expectEqualStrings("mcp_server", pages[mcp_server_index].config_section);
    try std.testing.expectEqualStrings("ai", pages[ai_models_index].config_section);
    try std.testing.expectEqualStrings("log", pages[data_index].config_section);
    for (pages) |page| if (!std.mem.eql(u8, page.config_section, "plugins")) try std.testing.expect(sectionExists(page.config_section));
    var buffer: [2048]u8 = undefined;
    const text = try formatPages(&buffer);
    try std.testing.expect(std.mem.indexOf(u8, text, "笔记 [notes]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "AI 模型 [ai]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "技能与 MCP [ai]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "MCP 服务 [mcp_server]") != null);
    try std.testing.expectEqual(@as(usize, 125), keys.len);
    try std.testing.expect(keyExists("notes", "page_width"));
    try std.testing.expect(keyExists("notes", "font_family"));
    try std.testing.expect(keyExists("notes", "code_wrap"));
    try std.testing.expect(keyExists("updates", "auto_download"));
    try std.testing.expect(keyExists("ai", "child_context_mode"));
    try std.testing.expect(keyExists("ai", "child_reuse_policy"));
    try std.testing.expect(keyExists("ai", "step_display"));
    try std.testing.expect(keyExists("ai", "follow_up_mode"));
    try std.testing.expectEqualStrings("line_height", keys[5].key);
    try std.testing.expectEqualStrings("font_sync_terminal", keys[6].key);
    try std.testing.expectEqualStrings("permission_mode", keys[23].key);
    try std.testing.expectEqualStrings("error_hint", keys[25].key);
    try std.testing.expectEqualStrings("checkpoint_sec", keys[27].key);
    try std.testing.expect(keyExists("ai", "error_hint"));
    try std.testing.expect(!keyExists("ai", "not_a_setting"));
}
