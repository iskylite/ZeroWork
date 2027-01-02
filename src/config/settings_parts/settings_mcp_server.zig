//! Production External MCP Server preferences page: MCP 服务 (127.0.0.1 Streamable HTTP).
const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");
const controls = @import("settings_controls.zig");
const S = @import("appearance_styles.zig");

const service_terms = "服务与连接 对外 MCP Streamable HTTP 127.0.0.1 端口 访问令牌 Bearer Token 轮换 复制 客户端配置 暂停 断开 急停 enabled port";
const modules_terms = "能力模块 主机目录 会话使用 本机终端 已有会话写入 批处理 交互终端 远端文件 SFTP 传输 笔记 版本 自动备份 KVM 键鼠 allow_host_catalog allow_session_use allow_local_terminal allow_borrowed_session_write allow_batch_exec allow_interactive_terminal allow_remote_files allow_transfers allow_notes_read allow_notes_write note_auto_backup_ratio note_auto_backup_bytes allow_kvm_read allow_kvm_input";
const policy_terms = "审批 回收 配额 弹窗确认 自动放行 全局只读 超时 闲置 关闭 最大并发 截图 分辨率 approval_mode approval_timeout_sec session_retention idle_close_minutes max_concurrent_sessions max_kvm_screenshot_width max_kvm_screenshot_height";
const audit_terms = "审计日志 调用记录 清空 audit_log_enabled";

fn stateLabel(state: @FieldType(binding.McpServerSnapshot, "state")) []const u8 {
    return switch (state) {
        .stopped => "已停止",
        .running => "运行中",
        .paused => "已暂停",
        .port_conflict => "端口冲突",
        .failed => "启动失败",
    };
}

pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.mcp_server");
    const query = bound.controller.search_query;
    const snap: binding.McpServerSnapshot = if (bound.hooks.mcp_server_snapshot) |read|
        read(bound.hooks.context)
    else
        .{};

    if (query.len == 0 or binding.matches(query, service_terms)) {
        var sum_buf: [96]u8 = undefined;
        const summary = if (snap.state == .running or snap.state == .paused)
            std.fmt.bufPrint(&sum_buf, "{s} · 127.0.0.1:{d} · {d} 个连接", .{ stateLabel(snap.state), snap.port, snap.active_sessions }) catch stateLabel(snap.state)
        else
            stateLabel(snap.state);
        const section = try page.section("服务与连接", summary, ui.icons.get("server") orelse ui.icons.network, 40, "settings.mcp_server.service", null);
        try section.toggle(.{ .section = "mcp_server", .key = "enabled" }, "启用对外 MCP 服务", "默认关闭。开启后在主进程内提供仅限本机访问的标准 Streamable HTTP 接口。", null);
        try section.readonly("监听地址", "127.0.0.1（固定回环）");
        try section.readonly("协议端点", "POST / GET / DELETE /mcp");
        try section.input(.{ .section = "mcp_server", .key = "port" }, "监听端口", "1–65535（填 0 自动分配），默认 19680。", null);
        try section.iconActionWithSubtitle("访问令牌", if (snap.has_token) "已安全保存于系统凭据存储，不在配置文件中明文落盘。" else "首次启用后将自动生成高熵随机令牌。", "复制 Token", ui.icons.get("copy") orelse ui.icons.file_text, "settings.mcp_server.copy_token", .mcp_copy_token);
        try section.iconActionWithSubtitle("轮换令牌", "立即生成新令牌并断开所有现有外部连接，旧令牌即时失效。", "重新生成", ui.icons.refresh_cw, "settings.mcp_server.rotate_token", .mcp_rotate_token);
        try section.iconActionWithSubtitle("客户端配置", "复制标准 Streamable HTTP JSON 配置片段（含当前端口与授权头）。", "复制配置", ui.icons.get("code") orelse ui.icons.file_text, "settings.mcp_server.copy_client_config", .mcp_copy_client_config);
        try section.iconActionWithSubtitle("急停控制", if (snap.state == .paused) "当前已暂停接收新请求，可恢复或断开所有连接。" else "暂停新请求或立即断开全部外部 MCP 连接。", if (snap.state == .paused) "恢复接收" else "暂停接收", if (snap.state == .paused) (ui.icons.get("play") orelse ui.icons.refresh_cw) else (ui.icons.get("pause") orelse ui.icons.shield), "settings.mcp_server.toggle_pause", .mcp_toggle_pause);
        try section.iconActionWithSubtitle("断开全部连接", "立即终止所有活跃 SSE 流、撤销待审批操作并回收临时租约。", "断开全部", ui.icons.x, "settings.mcp_server.disconnect_all", .mcp_disconnect_all);
        if (snap.error_message.len != 0) {
            try section.readonly("服务错误", snap.error_message);
        }
        if (snap.feedback) |fb| {
            const note = try ui.text(cx, try controls.owned(bound.scope, fb), .{ .font_size = 11.5, .color = S.theme.current().fg_2, .wrap = .word });
            S.theme.bindInk(note, "fg_2");
            try section.body.appendChild(cx.allocator, note);
        }
    }

    if (query.len == 0 or binding.matches(query, modules_terms)) {
        const section = try page.section("能力模块", "全量模式，不含主机/分组/凭据管理与浏览器交互", ui.icons.shield, 41, "settings.mcp_server.modules", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_host_catalog" }, "主机目录与会话查看", "允许只读查询已保存主机（无凭据）、当前会话与分组元数据。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_session_use" }, "会话使用", "允许打开、等待就绪、重连、断开与关闭 MCP 自建会话。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_local_terminal" }, "允许打开本机终端", "默认关闭。开启后外部 MCP 可通过 source_ref=\"local\" 启动本机 zsh 终端。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_borrowed_session_write" }, "允许写入用户已有会话", "默认关闭。关闭时外部 MCP 仅可操作自身创建的会话，用户终端保持只读。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_batch_exec" }, "批处理执行", "允许 run_command 并发执行与 host.read_command_output 分页读取。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_interactive_terminal" }, "交互式终端会话", "允许执行、等待、发送受控输入、停止及读取/搜索终端内容。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_remote_files" }, "远端文本文件", "允许 file.read_text / write_text / edit_text。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_transfers" }, "SFTP 文件传输", "允许 upload / download / list / get / wait / cancel_transfer。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_notes_read" }, "笔记读取与版本查看", "遵守各知识库 ai_readable 授权，支持列出与读取历史版本。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_notes_write" }, "笔记新建、更新与回溯", "遵守 ai_writable 与 read_only 锁；不含删除/移动/库管理。", null);
        try section.input(.{ .section = "mcp_server", .key = "note_auto_backup_ratio" }, "自动备份比例阈值", "0.01–1.00（默认 0.25），局部编辑超过此比例时写入前强制归档版本。", null);
        try section.input(.{ .section = "mcp_server", .key = "note_auto_backup_bytes" }, "自动备份字节阈值", "64–1048576（默认 2048），超过此字节数时写入前强制归档版本。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_kvm_read" }, "KVM 状态与画面观察", "包含只读电源/启动项与标准 Base64 图片截图。", null);
        try section.toggle(.{ .section = "mcp_server", .key = "allow_kvm_input" }, "KVM 键鼠交互", "绑定新鲜 observation_id 执行有界键鼠动作；不含电源写入。", null);
    }

    if (query.len == 0 or binding.matches(query, policy_terms)) {
        const section = try page.section("审批、回收与配额", "", ui.icons.settings, 42, "settings.mcp_server.policy", null);
        try section.segmented(.{ .section = "mcp_server", .key = "approval_mode" }, "审批策略", "确认后执行：桌面端弹出统一审批卡。自动放行：免弹窗执行已开启模块。全局只读：拒绝一切写与输入。", &[_]ui.widgets.SelectOption{
            .{ .value = "confirm", .label = "确认后执行" },
            .{ .value = "auto", .label = "自动放行" },
            .{ .value = "readonly", .label = "全局只读" },
        }, null);
        try section.input(.{ .section = "mcp_server", .key = "approval_timeout_sec" }, "审批超时（秒）", "5–600，默认 60；超时自动拒绝。", null);
        try section.select(.{ .section = "mcp_server", .key = "session_retention" }, "自建会话回收策略", "控制外部 MCP 断开或闲置后如何处理由其打开的标签页。", &[_]ui.widgets.SelectOption{
            .{ .value = "close_on_disconnect", .label = "断开后立即关闭" },
            .{ .value = "idle_timeout", .label = "闲置后自动关闭" },
            .{ .value = "keep", .label = "保留标签页" },
        }, null);
        try section.input(.{ .section = "mcp_server", .key = "idle_close_minutes" }, "闲置关闭时长（分钟）", "1–1440，默认 30（仅 idle_timeout 策略生效）。", null);
        try section.input(.{ .section = "mcp_server", .key = "max_concurrent_sessions" }, "最大并发连接数", "1–32，默认 8。", null);
        try section.input(.{ .section = "mcp_server", .key = "max_kvm_screenshot_width" }, "KVM 截图最大宽度", "320–3840，默认 1920。", null);
        try section.input(.{ .section = "mcp_server", .key = "max_kvm_screenshot_height" }, "KVM 截图最大高度", "240–2160，默认 1200。", null);
    }

    if (query.len == 0 or binding.matches(query, audit_terms)) {
        var aud_buf: [64]u8 = undefined;
        const aud_sum = std.fmt.bufPrint(&aud_buf, "已记录 {d} 条", .{snap.audit_total}) catch "";
        const section = try page.section("审计日志", aud_sum, ui.icons.file_text, 43, "settings.mcp_server.audit", null);
        try section.toggle(.{ .section = "mcp_server", .key = "audit_log_enabled" }, "记录对外调用审计", "敏感参数自动脱敏，仅保存在本机内存环形缓冲区（最多 256 条）。", null);
        try section.iconActionWithSubtitle("清理审计记录", "清空当前会话期间记录的所有 MCP 调用摘要。", "清空记录", ui.icons.trash_2, "settings.mcp_server.clear_audit", .mcp_clear_audit);
        const take = @min(snap.audit_entries.len, 12);
        for (snap.audit_entries[0..take]) |entry| {
            var detail_buf: [160]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buf, "{s} · {s} · {s} · {d}ms", .{ entry.client_name, entry.target, entry.approval, entry.duration_ms }) catch entry.target;
            try section.readonly(try controls.owned(bound.scope, entry.tool_name), try controls.owned(bound.scope, detail));
        }
        if (take == 0) {
            try section.readonly("最近调用", "暂无记录");
        }
    }

    if (query.len == 0) try page.footnote("修改端口或启停开关后点击「保存」立即应用。仅支持标准 Streamable HTTP（127.0.0.1），不开放 stdio 或旧版 /sse。");
    return page.finish();
}
