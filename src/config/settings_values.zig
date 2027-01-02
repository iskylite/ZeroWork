const std = @import("std");
const config = @import("config.zig");
const pages = @import("settings_pages.zig");

pub const Value = union(enum) { text: []const u8, boolean: bool, unsigned: u32, decimal: f32 };

pub fn writeValue(writer: *std.Io.Writer, value: Value) !void {
    switch (value) {
        .text => |text| {
            try writer.writeByte('"');
            for (text) |byte| switch (byte) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                else => try writer.writeByte(byte),
            };
            try writer.writeByte('"');
        },
        .boolean => |boolean| try writer.writeAll(if (boolean) "true" else "false"),
        .unsigned => |number| try writer.print("{d}", .{number}),
        .decimal => |number| try writer.print("{d}", .{number}),
    }
}

pub const WriteError = error{ UnknownKey, InvalidType, InvalidValue, OutOfRange, SettingsBusy };

/// Applies one settings-page value to the in-memory config. The UI layer must
/// validate through this boundary before asking the config store to persist it.
pub fn writeConfig(value: *config.Config, section: []const u8, key: []const u8, next: Value) WriteError!void {
    if (next == .text) {
        if (std.mem.eql(u8, section, "ui") and std.mem.eql(u8, key, "font_weight") and !config.validFontWeight(next.text)) return error.InvalidValue;
        if (std.mem.eql(u8, section, "ui") and std.mem.eql(u8, key, "cursor_style") and !config.validCursorStyle(next.text)) return error.InvalidValue;
        if (std.mem.eql(u8, section, "ui") and std.mem.eql(u8, key, "font_family") and std.mem.trim(u8, next.text, " \t\r\n").len == 0) return error.InvalidValue;
        if (std.mem.eql(u8, section, "ssh") and std.mem.eql(u8, key, "term") and next.text.len == 0) return error.InvalidValue;
        if (std.mem.eql(u8, section, "ssh") and std.mem.eql(u8, key, "socks_bind") and !config.validBind(next.text)) return error.InvalidValue;
        if (std.mem.eql(u8, section, "transfer") and std.mem.eql(u8, key, "conflict_policy") and !std.mem.eql(u8, next.text, "ask")) return error.InvalidValue;
        if (std.mem.eql(u8, section, "notify") and std.mem.eql(u8, key, "quiet_hours") and !config.validQuietHours(next.text)) return error.InvalidValue;
        if (std.mem.eql(u8, section, "notes") and (std.mem.eql(u8, key, "font_family") or std.mem.eql(u8, key, "code_font_family")) and !config.validNotesFontFamily(next.text)) return error.InvalidValue;
        if (std.mem.eql(u8, section, "log") and std.mem.eql(u8, key, "export_format") and !std.mem.eql(u8, next.text, "txt") and !std.mem.eql(u8, next.text, "cast") and !std.mem.eql(u8, next.text, "txt_cast")) return error.InvalidValue;
    }
    if (std.mem.eql(u8, section, "updates") and std.mem.eql(u8, key, "auto_check")) return setBool(&value.updates.auto_check, next);
    if (std.mem.eql(u8, section, "updates") and std.mem.eql(u8, key, "auto_download")) return setBool(&value.updates.auto_download, next);
    if (std.mem.eql(u8, section, "completion") and std.mem.eql(u8, key, "enabled")) return setBool(&value.completion.enabled, next);
    if (std.mem.eql(u8, section, "ui.materials")) {
        if (std.mem.eql(u8, key, "blur_px")) return setUnsigned(&value.ui.materials.blur_px, next, 0, 96);
        if (std.mem.eql(u8, key, "surface_style")) return setEnum(config.material.SurfaceStyle, &value.ui.materials.surface_style, next);
    }
    if (std.mem.eql(u8, section, "ui.materials.background")) {
        const background = &value.ui.materials.background;
        if (std.mem.eql(u8, key, "source")) return setEnum(config.material.Source, &background.source, next);
        if (std.mem.eql(u8, key, "order")) return setEnum(config.material.Order, &background.order, next);
        if (std.mem.eql(u8, key, "interval_minutes")) {
            if (next != .unsigned) return error.InvalidValue;
            switch (next.unsigned) {
                1, 5, 15, 30, 60 => {},
                else => return error.OutOfRange,
            }
            return setUnsigned(&background.interval_minutes, next, 1, 60);
        }
        if (std.mem.eql(u8, key, "enabled")) return setBool(&background.enabled, next);
        if (std.mem.eql(u8, key, "path")) return setText(&background.path, next);
        if (std.mem.eql(u8, key, "fit")) return setEnum(config.material.Fit, &background.fit, next);
        if (std.mem.eql(u8, key, "alignment_x")) return setEnum(config.material.Horizontal, &background.alignment_x, next);
        if (std.mem.eql(u8, key, "alignment_y")) return setEnum(config.material.Vertical, &background.alignment_y, next);
        if (std.mem.eql(u8, key, "transparency")) return setDecimal(&background.transparency, next, 0, 100);
    }
    if (std.mem.eql(u8, section, "ui")) {
        if (std.mem.eql(u8, key, "theme")) return setText(&value.ui.theme, next);
        if (std.mem.eql(u8, key, "icon_background")) return setEnum(config.IconBackground, &value.ui.icon_background, next);
        if (std.mem.eql(u8, key, "font_weight")) return setText(&value.ui.font_weight, next);
        if (std.mem.eql(u8, key, "cursor_style")) return setText(&value.ui.cursor_style, next);
        if (std.mem.eql(u8, key, "input_line_highlight")) return setBool(&value.ui.input_line_highlight, next);
        if (std.mem.eql(u8, key, "timestamp_gutter")) return setBool(&value.ui.timestamp_gutter, next);
        if (std.mem.eql(u8, key, "command_info")) return setBool(&value.ui.command_info, next);
        if (std.mem.eql(u8, key, "sidebar_collapsed")) return setBool(&value.ui.sidebar_collapsed, next);
        if (std.mem.eql(u8, key, "scrollback_limit")) return setUnsigned(&value.ui.scrollback_limit, next, 0, std.math.maxInt(u32));
        if (std.mem.eql(u8, key, "font_size")) return setUnsigned(&value.ui.font_size, next, 8, 48);
        if (std.mem.eql(u8, key, "font_family")) return setText(&value.ui.font_family, next);
        if (std.mem.eql(u8, key, "line_height")) return setDecimal(&value.ui.line_height, next, 1.0, 3.0);
        if (std.mem.eql(u8, key, "font_smoothing")) return setBool(&value.ui.font_smoothing, next);
        if (std.mem.eql(u8, key, "font_sync_terminal")) return setBool(&value.ui.font_sync_terminal, next);
        if (std.mem.eql(u8, key, "text_linear_correction")) return setBool(&value.ui.text_linear_correction, next);
        if (std.mem.eql(u8, key, "minimum_contrast")) return setDecimal(&value.ui.minimum_contrast, next, 1, 21);
        if (std.mem.eql(u8, key, "force_theme_palette")) return setBool(&value.ui.force_theme_palette, next);
        if (std.mem.eql(u8, key, "use_display_p3")) return setBool(&value.ui.use_display_p3, next);
        if (std.mem.eql(u8, key, "letter_spacing")) return setDecimal(&value.ui.letter_spacing, next, -1, 4);
        if (std.mem.eql(u8, key, "font_ligatures")) return setBool(&value.ui.font_ligatures, next);
        if (std.mem.eql(u8, key, "padding_fill")) return setBool(&value.ui.padding_fill, next);
        if (std.mem.eql(u8, key, "copy_pulse")) return setBool(&value.ui.copy_pulse, next);
        if (std.mem.eql(u8, key, "smooth_scroll")) return setBool(&value.ui.smooth_scroll, next);
        if (std.mem.eql(u8, key, "toolbar_behavior")) return setEnum(config.ToolbarBehavior, &value.ui.toolbar_behavior, next);
        if (std.mem.eql(u8, key, "density")) return setEnum(config.Density, &value.ui.density, next);
    } else if (std.mem.eql(u8, section, "ssh")) {
        if (std.mem.eql(u8, key, "connect_timeout_sec")) return setUnsigned(&value.ssh.connect_timeout_sec, next, 1, 65535);
        if (std.mem.eql(u8, key, "term")) return setText(&value.ssh.term, next);
        if (std.mem.eql(u8, key, "compression")) return setBool(&value.ssh.compression, next);
        if (std.mem.eql(u8, key, "auto_shell_integration")) return setBool(&value.ssh.auto_shell_integration, next);
        if (std.mem.eql(u8, key, "auto_reconnect")) return setBool(&value.ssh.auto_reconnect, next);
        if (std.mem.eql(u8, key, "buffer_input")) return setBool(&value.ssh.buffer_input, next);
        if (std.mem.eql(u8, key, "socks_port")) return setUnsigned(&value.ssh.socks_port, next, 1, 65535);
        if (std.mem.eql(u8, key, "socks_bind")) return setText(&value.ssh.socks_bind, next);
        if (std.mem.eql(u8, key, "otp_modal")) return setBool(&value.ssh.otp_modal, next);
        if (std.mem.eql(u8, key, "totp_autofill")) return setBool(&value.ssh.totp_autofill, next);

        if (std.mem.eql(u8, key, "reconnect_max")) return setUnsigned(&value.ssh.reconnect_max, next, 0, value.ssh.reconnect_backoff.len);
        if (std.mem.eql(u8, key, "keepalive_sec")) return setUnsigned(&value.ssh.keepalive_sec, next, 1, std.math.maxInt(u16));
        if (std.mem.eql(u8, key, "reconnect_backoff")) return setBackoff(&value.ssh.reconnect_backoff, next);
    } else if (std.mem.eql(u8, section, "transfer")) {
        if (std.mem.eql(u8, key, "resume")) return setBool(&value.transfer.@"resume", next);
        if (std.mem.eql(u8, key, "max_tasks")) return setUnsigned(&value.transfer.max_tasks, next, 1, 255);
        if (std.mem.eql(u8, key, "conflict_policy")) return setText(&value.transfer.conflict_policy, next);

        if (std.mem.eql(u8, key, "shared_pacing_kbps")) return setUnsigned(&value.transfer.shared_pacing_kbps, next, 0, std.math.maxInt(u32));
        if (std.mem.eql(u8, key, "window_chunks")) return setUnsigned(&value.transfer.window_chunks, next, 1, std.math.maxInt(u8));
        if (std.mem.eql(u8, key, "chunk_kb")) return setUnsigned(&value.transfer.chunk_kb, next, 1, std.math.maxInt(u16));
        if (std.mem.eql(u8, key, "download_dir")) return setText(&value.transfer.download_dir, next);
        if (std.mem.eql(u8, key, "verify_md5")) return setBool(&value.transfer.verify_md5, next);
        if (std.mem.eql(u8, key, "dedicated_connection")) return setBool(&value.transfer.dedicated_connection, next);
    } else if (std.mem.eql(u8, section, "ai")) {
        if (std.mem.eql(u8, key, "default_provider")) return setText(&value.ai.default_provider, next);
        if (std.mem.eql(u8, key, "default_effort")) {
            const text = if (next == .text) next.text else return error.InvalidType;
            value.ai.default_effort = std.meta.stringToEnum(@import("../ai/provider.zig").Effort, text) orelse return error.InvalidValue;
            return;
        }
        if (std.mem.eql(u8, key, "execution_mode")) return setEnum(config.ExecutionMode, &value.ai.execution_mode, next);
        if (std.mem.eql(u8, key, "session_retention")) return setEnum(config.SessionRetention, &value.ai.session_retention, next);
        if (std.mem.eql(u8, key, "child_context_mode")) return setEnum(config.ChildContextMode, &value.ai.child_context_mode, next);
        if (std.mem.eql(u8, key, "child_reuse_policy")) return setEnum(config.ChildReusePolicy, &value.ai.child_reuse_policy, next);
        if (std.mem.eql(u8, key, "interactive_batch_fallback")) return setBool(&value.ai.interactive_batch_fallback, next);
        if (std.mem.eql(u8, key, "child_max_active")) return setUnsigned(&value.ai.child_max_active, next, 1, 16);
        if (std.mem.eql(u8, key, "child_request_concurrency")) return setUnsigned(&value.ai.child_request_concurrency, next, 1, 8);
        if (std.mem.eql(u8, key, "model_slots")) return setUnsigned(&value.ai.model_slots, next, 2, 8);
        if (std.mem.eql(u8, key, "max_attached_per_owner")) return setUnsigned(&value.ai.max_attached_per_owner, next, 1, 16);
        if (std.mem.eql(u8, key, "swarm_stall_minutes")) return setUnsigned(&value.ai.swarm_stall_minutes, next, 1, 30);
        if (std.mem.eql(u8, key, "swarm_stall_parent_minutes")) return setUnsigned(&value.ai.swarm_stall_parent_minutes, next, 1, 30);
        if (std.mem.eql(u8, key, "follow_up_mode")) return setEnum(config.FollowUpMode, &value.ai.follow_up_mode, next);
        if (std.mem.eql(u8, key, "step_display")) return setEnum(config.StepDisplay, &value.ai.step_display, next);
        if (std.mem.eql(u8, key, "permission_mode")) {
            const text = switch (next) {
                .text => |v| v,
                else => return error.InvalidType,
            };
            value.ai.permission_mode = std.meta.stringToEnum(config.PermissionMode, text) orelse return error.InvalidValue;
            return;
        }
        if (std.mem.eql(u8, key, "error_hint")) return setEnum(config.ErrorHintMode, &value.ai.error_hint, next);
        if (std.mem.eql(u8, key, "redact_ip")) return setBool(&value.ai.redact_ip, next);
    } else if (std.mem.eql(u8, section, "log")) {
        if (std.mem.eql(u8, key, "retention_days")) return setUnsigned(&value.log.retention_days, next, 1, 65535);
        if (std.mem.eql(u8, key, "export_format")) return setText(&value.log.export_format, next);

        if (std.mem.eql(u8, key, "checkpoint_sec")) return setUnsigned(&value.log.checkpoint_sec, next, 1, std.math.maxInt(u16));
        if (std.mem.eql(u8, key, "ring_mb")) return setUnsigned(&value.log.ring_mb, next, 1, std.math.maxInt(u16));
    }
    if (std.mem.eql(u8, section, "notify")) {
        if (std.mem.eql(u8, key, "transfer_done")) return setBool(&value.notify.transfer_done, next);
        if (std.mem.eql(u8, key, "reconnect")) return setBool(&value.notify.reconnect, next);
        if (std.mem.eql(u8, key, "ai_ready")) return setBool(&value.notify.ai_ready, next);
        if (std.mem.eql(u8, key, "bell")) return setBool(&value.notify.bell, next);
        if (std.mem.eql(u8, key, "position")) return setEnum(config.NotificationPosition, &value.notify.position, next);
        if (std.mem.eql(u8, key, "tab_dot")) return setBool(&value.notify.tab_dot, next);
        if (std.mem.eql(u8, key, "quiet_hours")) return setText(&value.notify.quiet_hours, next);
    }
    if (std.mem.eql(u8, section, "mcp_server")) {
        const m = &value.mcp_server;
        if (std.mem.eql(u8, key, "enabled")) return setBool(&m.enabled, next);
        if (std.mem.eql(u8, key, "port")) return setUnsigned(&m.port, next, 0, 65535);
        if (std.mem.eql(u8, key, "approval_mode")) return setEnum(config.McpApprovalMode, &m.approval_mode, next);
        if (std.mem.eql(u8, key, "approval_timeout_sec")) return setUnsigned(&m.approval_timeout_sec, next, 5, 600);
        if (std.mem.eql(u8, key, "allow_host_catalog")) return setBool(&m.allow_host_catalog, next);
        if (std.mem.eql(u8, key, "allow_session_use")) return setBool(&m.allow_session_use, next);
        if (std.mem.eql(u8, key, "allow_local_terminal")) return setBool(&m.allow_local_terminal, next);
        if (std.mem.eql(u8, key, "allow_borrowed_session_write")) return setBool(&m.allow_borrowed_session_write, next);
        if (std.mem.eql(u8, key, "allow_batch_exec")) return setBool(&m.allow_batch_exec, next);
        if (std.mem.eql(u8, key, "allow_interactive_terminal")) return setBool(&m.allow_interactive_terminal, next);
        if (std.mem.eql(u8, key, "allow_remote_files")) return setBool(&m.allow_remote_files, next);
        if (std.mem.eql(u8, key, "allow_transfers")) return setBool(&m.allow_transfers, next);
        if (std.mem.eql(u8, key, "allow_notes_read")) return setBool(&m.allow_notes_read, next);
        if (std.mem.eql(u8, key, "allow_notes_write")) return setBool(&m.allow_notes_write, next);
        if (std.mem.eql(u8, key, "note_auto_backup_ratio")) return setDecimal(&m.note_auto_backup_ratio, next, 0.01, 1.0);
        if (std.mem.eql(u8, key, "note_auto_backup_bytes")) return setUnsigned(&m.note_auto_backup_bytes, next, 64, 1048576);
        if (std.mem.eql(u8, key, "allow_kvm_read")) return setBool(&m.allow_kvm_read, next);
        if (std.mem.eql(u8, key, "allow_kvm_input")) return setBool(&m.allow_kvm_input, next);
        if (std.mem.eql(u8, key, "session_retention")) return setEnum(config.McpSessionRetention, &m.session_retention, next);
        if (std.mem.eql(u8, key, "idle_close_minutes")) return setUnsigned(&m.idle_close_minutes, next, 1, 1440);
        if (std.mem.eql(u8, key, "max_concurrent_sessions")) return setUnsigned(&m.max_concurrent_sessions, next, 1, 32);
        if (std.mem.eql(u8, key, "max_kvm_screenshot_width")) return setUnsigned(&m.max_kvm_screenshot_width, next, 320, 3840);
        if (std.mem.eql(u8, key, "max_kvm_screenshot_height")) return setUnsigned(&m.max_kvm_screenshot_height, next, 240, 2160);
        if (std.mem.eql(u8, key, "audit_log_enabled")) return setBool(&m.audit_log_enabled, next);
    }
    if (std.mem.eql(u8, section, "notes")) {
        if (std.mem.eql(u8, key, "font_family")) return setText(&value.notes.font_family, next);
        if (std.mem.eql(u8, key, "font_size")) return setUnsigned(&value.notes.font_size, next, 12, 24);
        if (std.mem.eql(u8, key, "line_height")) return setDecimal(&value.notes.line_height, next, 1.4, 2.2);
        if (std.mem.eql(u8, key, "code_font_sync_terminal")) return setBool(&value.notes.code_font_sync_terminal, next);
        if (std.mem.eql(u8, key, "code_font_family")) return setText(&value.notes.code_font_family, next);
        if (std.mem.eql(u8, key, "code_font_size")) return setUnsigned(&value.notes.code_font_size, next, 11, 20);
        if (std.mem.eql(u8, key, "page_width")) return setEnum(config.NotesPageWidth, &value.notes.page_width, next);
        if (std.mem.eql(u8, key, "page_width_px")) return setUnsigned(&value.notes.page_width_px, next, 600, 1600);
        if (std.mem.eql(u8, key, "heading_numbering")) return setBool(&value.notes.heading_numbering, next);
        if (std.mem.eql(u8, key, "toc_mode")) return setEnum(config.NotesTocMode, &value.notes.toc_mode, next);
        if (std.mem.eql(u8, key, "code_wrap")) return setBool(&value.notes.code_wrap, next);
        if (std.mem.eql(u8, key, "default_mode")) return setEnum(config.NotesDefaultMode, &value.notes.default_mode, next);
    }
    return error.UnknownKey;
}

fn setText(target: *[]const u8, next: Value) WriteError!void {
    target.* = switch (next) {
        .text => |v| v,
        else => return error.InvalidType,
    };
}
fn setBool(target: *bool, next: Value) WriteError!void {
    target.* = switch (next) {
        .boolean => |v| v,
        else => return error.InvalidType,
    };
}
fn setUnsigned(target: anytype, next: Value, min: u64, max: u64) WriteError!void {
    const number = switch (next) {
        .unsigned => |v| v,
        else => return error.InvalidType,
    };
    if (number < min or number > max) return error.OutOfRange;
    target.* = @intCast(number);
}
fn setDecimal(target: *f32, next: Value, min: f32, max: f32) WriteError!void {
    const number = switch (next) {
        .decimal => |v| v,
        else => return error.InvalidType,
    };
    if (!std.math.isFinite(number) or number < min or number > max) return error.OutOfRange;
    target.* = number;
}
fn setBackoff(target: *[5]u8, next: Value) WriteError!void {
    const text = switch (next) {
        .text => |v| v,
        else => return error.InvalidType,
    };
    const trimmed = std.mem.trim(u8, text, " \t");
    const body = if (trimmed.len >= 2 and trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') trimmed[1 .. trimmed.len - 1] else trimmed;
    var parsed: [5]u8 = undefined;
    var index: usize = 0;
    var parts = std.mem.splitScalar(u8, body, ',');
    while (parts.next()) |part| {
        if (index == parsed.len) return error.InvalidValue;
        parsed[index] = std.fmt.parseInt(u8, std.mem.trim(u8, part, " \t"), 10) catch return error.InvalidValue;
        index += 1;
    }
    if (index != parsed.len) return error.InvalidValue;
    target.* = parsed;
}

pub fn read(value: config.Config, section: []const u8, key: []const u8) ?Value {
    if (std.mem.eql(u8, section, "ui.materials")) {
        if (std.mem.eql(u8, key, "blur_px")) return .{ .unsigned = value.ui.materials.blur_px };
        if (std.mem.eql(u8, key, "surface_style")) return .{ .text = @tagName(value.ui.materials.surface_style) };
    }
    if (std.mem.eql(u8, section, "ui.materials.background")) {
        const background = value.ui.materials.background;
        if (std.mem.eql(u8, key, "source")) return .{ .text = @tagName(background.source) };
        if (std.mem.eql(u8, key, "order")) return .{ .text = @tagName(background.order) };
        if (std.mem.eql(u8, key, "interval_minutes")) return .{ .unsigned = background.interval_minutes };
        if (std.mem.eql(u8, key, "enabled")) return .{ .boolean = background.enabled };
        if (std.mem.eql(u8, key, "path")) return .{ .text = background.path };
        if (std.mem.eql(u8, key, "fit")) return .{ .text = @tagName(background.fit) };
        if (std.mem.eql(u8, key, "alignment_x")) return .{ .text = @tagName(background.alignment_x) };
        if (std.mem.eql(u8, key, "alignment_y")) return .{ .text = @tagName(background.alignment_y) };
        if (std.mem.eql(u8, key, "transparency")) return .{ .decimal = background.transparency };
    }
    if (std.mem.eql(u8, section, "updates") and std.mem.eql(u8, key, "auto_check")) return .{ .boolean = value.updates.auto_check };
    if (std.mem.eql(u8, section, "updates") and std.mem.eql(u8, key, "auto_download")) return .{ .boolean = value.updates.auto_download };
    if (std.mem.eql(u8, section, "completion") and std.mem.eql(u8, key, "enabled")) return .{ .boolean = value.completion.enabled };
    if (std.mem.eql(u8, section, "ui")) {
        if (std.mem.eql(u8, key, "theme")) return .{ .text = value.ui.theme };
        if (std.mem.eql(u8, key, "icon_background")) return .{ .text = @tagName(value.ui.icon_background) };
        if (std.mem.eql(u8, key, "font_weight")) return .{ .text = value.ui.font_weight };
        if (std.mem.eql(u8, key, "cursor_style")) return .{ .text = value.ui.cursor_style };
        if (std.mem.eql(u8, key, "input_line_highlight")) return .{ .boolean = value.ui.input_line_highlight };
        if (std.mem.eql(u8, key, "timestamp_gutter")) return .{ .boolean = value.ui.timestamp_gutter };
        if (std.mem.eql(u8, key, "command_info")) return .{ .boolean = value.ui.command_info };
        if (std.mem.eql(u8, key, "sidebar_collapsed")) return .{ .boolean = value.ui.sidebar_collapsed };
        if (std.mem.eql(u8, key, "scrollback_limit")) return .{ .unsigned = value.ui.scrollback_limit };
        if (std.mem.eql(u8, key, "font_size")) return .{ .unsigned = value.ui.font_size };
        if (std.mem.eql(u8, key, "font_family")) return .{ .text = value.ui.font_family };
        if (std.mem.eql(u8, key, "line_height")) return .{ .decimal = value.ui.line_height };
        if (std.mem.eql(u8, key, "font_smoothing")) return .{ .boolean = value.ui.font_smoothing };
        if (std.mem.eql(u8, key, "font_sync_terminal")) return .{ .boolean = value.ui.font_sync_terminal };
        if (std.mem.eql(u8, key, "text_linear_correction")) return .{ .boolean = value.ui.text_linear_correction };
        if (std.mem.eql(u8, key, "minimum_contrast")) return .{ .decimal = value.ui.minimum_contrast };
        if (std.mem.eql(u8, key, "force_theme_palette")) return .{ .boolean = value.ui.force_theme_palette };
        if (std.mem.eql(u8, key, "use_display_p3")) return .{ .boolean = value.ui.use_display_p3 };
        if (std.mem.eql(u8, key, "letter_spacing")) return .{ .decimal = value.ui.letter_spacing };
        if (std.mem.eql(u8, key, "font_ligatures")) return .{ .boolean = value.ui.font_ligatures };
        if (std.mem.eql(u8, key, "padding_fill")) return .{ .boolean = value.ui.padding_fill };
        if (std.mem.eql(u8, key, "copy_pulse")) return .{ .boolean = value.ui.copy_pulse };
        if (std.mem.eql(u8, key, "smooth_scroll")) return .{ .boolean = value.ui.smooth_scroll };
        if (std.mem.eql(u8, key, "toolbar_behavior")) return .{ .text = @tagName(value.ui.toolbar_behavior) };
        if (std.mem.eql(u8, key, "density")) return .{ .text = @tagName(value.ui.density) };
    } else if (std.mem.eql(u8, section, "ssh")) {
        if (std.mem.eql(u8, key, "connect_timeout_sec")) return .{ .unsigned = value.ssh.connect_timeout_sec };
        if (std.mem.eql(u8, key, "term")) return .{ .text = value.ssh.term };
        if (std.mem.eql(u8, key, "compression")) return .{ .boolean = value.ssh.compression };
        if (std.mem.eql(u8, key, "auto_shell_integration")) return .{ .boolean = value.ssh.auto_shell_integration };
        if (std.mem.eql(u8, key, "auto_reconnect")) return .{ .boolean = value.ssh.auto_reconnect };
        if (std.mem.eql(u8, key, "buffer_input")) return .{ .boolean = value.ssh.buffer_input };
        if (std.mem.eql(u8, key, "socks_port")) return .{ .unsigned = value.ssh.socks_port };
        if (std.mem.eql(u8, key, "socks_bind")) return .{ .text = value.ssh.socks_bind };
        if (std.mem.eql(u8, key, "otp_modal")) return .{ .boolean = value.ssh.otp_modal };
        if (std.mem.eql(u8, key, "totp_autofill")) return .{ .boolean = value.ssh.totp_autofill };

        if (std.mem.eql(u8, key, "reconnect_max")) return .{ .unsigned = value.ssh.reconnect_max };
        if (std.mem.eql(u8, key, "keepalive_sec")) return .{ .unsigned = value.ssh.keepalive_sec };
        if (std.mem.eql(u8, key, "reconnect_backoff")) return .{ .text = "[1,2,4,8,16]" };
    } else if (std.mem.eql(u8, section, "transfer")) {
        if (std.mem.eql(u8, key, "resume")) return .{ .boolean = value.transfer.@"resume" };
        if (std.mem.eql(u8, key, "max_tasks")) return .{ .unsigned = value.transfer.max_tasks };
        if (std.mem.eql(u8, key, "conflict_policy")) return .{ .text = value.transfer.conflict_policy };

        if (std.mem.eql(u8, key, "shared_pacing_kbps")) return .{ .unsigned = value.transfer.shared_pacing_kbps };
        if (std.mem.eql(u8, key, "window_chunks")) return .{ .unsigned = value.transfer.window_chunks };
        if (std.mem.eql(u8, key, "chunk_kb")) return .{ .unsigned = value.transfer.chunk_kb };
        if (std.mem.eql(u8, key, "download_dir")) return .{ .text = value.transfer.download_dir };
        if (std.mem.eql(u8, key, "verify_md5")) return .{ .boolean = value.transfer.verify_md5 };
        if (std.mem.eql(u8, key, "dedicated_connection")) return .{ .boolean = value.transfer.dedicated_connection };
    } else if (std.mem.eql(u8, section, "ai")) {
        if (std.mem.eql(u8, key, "default_provider")) return .{ .text = value.ai.default_provider };
        if (std.mem.eql(u8, key, "execution_mode")) return .{ .text = @tagName(value.ai.execution_mode) };
        if (std.mem.eql(u8, key, "session_retention")) return .{ .text = @tagName(value.ai.session_retention) };
        if (std.mem.eql(u8, key, "child_context_mode")) return .{ .text = @tagName(value.ai.child_context_mode) };
        if (std.mem.eql(u8, key, "child_reuse_policy")) return .{ .text = @tagName(value.ai.child_reuse_policy) };
        if (std.mem.eql(u8, key, "interactive_batch_fallback")) return .{ .boolean = value.ai.interactive_batch_fallback };
        if (std.mem.eql(u8, key, "child_max_active")) return .{ .unsigned = value.ai.child_max_active };
        if (std.mem.eql(u8, key, "child_request_concurrency")) return .{ .unsigned = value.ai.child_request_concurrency };
        if (std.mem.eql(u8, key, "model_slots")) return .{ .unsigned = value.ai.model_slots };
        if (std.mem.eql(u8, key, "max_attached_per_owner")) return .{ .unsigned = value.ai.max_attached_per_owner };
        if (std.mem.eql(u8, key, "swarm_stall_minutes")) return .{ .unsigned = value.ai.swarm_stall_minutes };
        if (std.mem.eql(u8, key, "swarm_stall_parent_minutes")) return .{ .unsigned = value.ai.swarm_stall_parent_minutes };
        if (std.mem.eql(u8, key, "follow_up_mode")) return .{ .text = @tagName(value.ai.follow_up_mode) };
        if (std.mem.eql(u8, key, "step_display")) return .{ .text = @tagName(value.ai.step_display) };
        if (std.mem.eql(u8, key, "permission_mode")) return .{ .text = @tagName(value.ai.permission_mode) };
        if (std.mem.eql(u8, key, "error_hint")) return .{ .text = @tagName(value.ai.error_hint) };
        if (std.mem.eql(u8, key, "redact_ip")) return .{ .boolean = value.ai.redact_ip };
    } else if (std.mem.eql(u8, section, "log")) {
        if (std.mem.eql(u8, key, "retention_days")) return .{ .unsigned = value.log.retention_days };
        if (std.mem.eql(u8, key, "export_format")) return .{ .text = value.log.export_format };

        if (std.mem.eql(u8, key, "checkpoint_sec")) return .{ .unsigned = value.log.checkpoint_sec };
        if (std.mem.eql(u8, key, "ring_mb")) return .{ .unsigned = value.log.ring_mb };
    }
    if (std.mem.eql(u8, section, "notify")) {
        if (std.mem.eql(u8, key, "transfer_done")) return .{ .boolean = value.notify.transfer_done };
        if (std.mem.eql(u8, key, "reconnect")) return .{ .boolean = value.notify.reconnect };
        if (std.mem.eql(u8, key, "ai_ready")) return .{ .boolean = value.notify.ai_ready };
        if (std.mem.eql(u8, key, "bell")) return .{ .boolean = value.notify.bell };
        if (std.mem.eql(u8, key, "position")) return .{ .text = @tagName(value.notify.position) };
        if (std.mem.eql(u8, key, "tab_dot")) return .{ .boolean = value.notify.tab_dot };
        if (std.mem.eql(u8, key, "quiet_hours")) return .{ .text = value.notify.quiet_hours };
    }
    if (std.mem.eql(u8, section, "mcp_server")) {
        const m = value.mcp_server;
        if (std.mem.eql(u8, key, "enabled")) return .{ .boolean = m.enabled };
        if (std.mem.eql(u8, key, "port")) return .{ .unsigned = m.port };
        if (std.mem.eql(u8, key, "approval_mode")) return .{ .text = @tagName(m.approval_mode) };
        if (std.mem.eql(u8, key, "approval_timeout_sec")) return .{ .unsigned = m.approval_timeout_sec };
        if (std.mem.eql(u8, key, "allow_host_catalog")) return .{ .boolean = m.allow_host_catalog };
        if (std.mem.eql(u8, key, "allow_session_use")) return .{ .boolean = m.allow_session_use };
        if (std.mem.eql(u8, key, "allow_local_terminal")) return .{ .boolean = m.allow_local_terminal };
        if (std.mem.eql(u8, key, "allow_borrowed_session_write")) return .{ .boolean = m.allow_borrowed_session_write };
        if (std.mem.eql(u8, key, "allow_batch_exec")) return .{ .boolean = m.allow_batch_exec };
        if (std.mem.eql(u8, key, "allow_interactive_terminal")) return .{ .boolean = m.allow_interactive_terminal };
        if (std.mem.eql(u8, key, "allow_remote_files")) return .{ .boolean = m.allow_remote_files };
        if (std.mem.eql(u8, key, "allow_transfers")) return .{ .boolean = m.allow_transfers };
        if (std.mem.eql(u8, key, "allow_notes_read")) return .{ .boolean = m.allow_notes_read };
        if (std.mem.eql(u8, key, "allow_notes_write")) return .{ .boolean = m.allow_notes_write };
        if (std.mem.eql(u8, key, "note_auto_backup_ratio")) return .{ .decimal = m.note_auto_backup_ratio };
        if (std.mem.eql(u8, key, "note_auto_backup_bytes")) return .{ .unsigned = m.note_auto_backup_bytes };
        if (std.mem.eql(u8, key, "allow_kvm_read")) return .{ .boolean = m.allow_kvm_read };
        if (std.mem.eql(u8, key, "allow_kvm_input")) return .{ .boolean = m.allow_kvm_input };
        if (std.mem.eql(u8, key, "session_retention")) return .{ .text = @tagName(m.session_retention) };
        if (std.mem.eql(u8, key, "idle_close_minutes")) return .{ .unsigned = m.idle_close_minutes };
        if (std.mem.eql(u8, key, "max_concurrent_sessions")) return .{ .unsigned = m.max_concurrent_sessions };
        if (std.mem.eql(u8, key, "max_kvm_screenshot_width")) return .{ .unsigned = m.max_kvm_screenshot_width };
        if (std.mem.eql(u8, key, "max_kvm_screenshot_height")) return .{ .unsigned = m.max_kvm_screenshot_height };
        if (std.mem.eql(u8, key, "audit_log_enabled")) return .{ .boolean = m.audit_log_enabled };
    }
    if (std.mem.eql(u8, section, "notes")) {
        if (std.mem.eql(u8, key, "font_family")) return .{ .text = value.notes.font_family };
        if (std.mem.eql(u8, key, "font_size")) return .{ .unsigned = value.notes.font_size };
        if (std.mem.eql(u8, key, "line_height")) return .{ .decimal = value.notes.line_height };
        if (std.mem.eql(u8, key, "code_font_sync_terminal")) return .{ .boolean = value.notes.code_font_sync_terminal };
        if (std.mem.eql(u8, key, "code_font_family")) return .{ .text = value.notes.code_font_family };
        if (std.mem.eql(u8, key, "code_font_size")) return .{ .unsigned = value.notes.code_font_size };
        if (std.mem.eql(u8, key, "page_width")) return .{ .text = @tagName(value.notes.page_width) };
        if (std.mem.eql(u8, key, "page_width_px")) return .{ .unsigned = value.notes.page_width_px };
        if (std.mem.eql(u8, key, "heading_numbering")) return .{ .boolean = value.notes.heading_numbering };
        if (std.mem.eql(u8, key, "toc_mode")) return .{ .text = @tagName(value.notes.toc_mode) };
        if (std.mem.eql(u8, key, "code_wrap")) return .{ .boolean = value.notes.code_wrap };
        if (std.mem.eql(u8, key, "default_mode")) return .{ .text = @tagName(value.notes.default_mode) };
    }
    return null;
}

fn setEnum(comptime T: type, target: *T, value: Value) WriteError!void {
    if (value != .text) return error.InvalidType;
    target.* = std.meta.stringToEnum(T, value.text) orelse return error.InvalidValue;
}

test "settings writer validates type and range before mutation" {
    var value: config.Config = .{};
    try writeConfig(&value, "ui", "font_size", .{ .unsigned = 18 });
    try std.testing.expectEqual(@as(u8, 18), value.ui.font_size);
    try std.testing.expectError(error.OutOfRange, writeConfig(&value, "ui", "font_size", .{ .unsigned = 2 }));
    try std.testing.expectEqual(@as(u8, 18), value.ui.font_size);
    try std.testing.expectError(error.InvalidType, writeConfig(&value, "ui", "font_size", .{ .boolean = true }));
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ai", "permission_mode", .{ .text = "unsafe" }));
    try std.testing.expectError(error.UnknownKey, writeConfig(&value, "ui", "not_a_setting", .{ .boolean = true }));
    try writeConfig(&value, "ai", "permission_mode", .{ .text = "auto" });
    try std.testing.expectEqual(config.PermissionMode.auto, value.ai.permission_mode);
    try writeConfig(&value, "ssh", "reconnect_backoff", .{ .text = "[2,3,5,8,13]" });
    try std.testing.expectEqual(@as(u8, 13), value.ssh.reconnect_backoff[4]);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ssh", "reconnect_backoff", .{ .text = "[1,2]" }));
}

test "settings value reader exposes mapped config values" {
    const value = config.Config{};
    try std.testing.expectEqualStrings("dark", read(value, "ui", "theme").?.text);
    try std.testing.expectEqualStrings("smart", read(value, "ai", "error_hint").?.text);
    try std.testing.expectEqual(@as(u32, 30), read(value, "log", "checkpoint_sec").?.unsigned);
    try std.testing.expect(read(value, "ai", "missing") == null);
    _ = pages.pages;
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeValue(&writer, read(value, "ui", "font_size").?);
    try std.testing.expectEqualStrings("12", writer.buffered());
    var escaped: [64]u8 = undefined;
    var escaped_writer = std.Io.Writer.fixed(&escaped);
    try writeValue(&escaped_writer, .{ .text = "a\"b" });
    try std.testing.expectEqualStrings("\"a\\\"b\"", escaped_writer.buffered());
}

test "new settings validate before mutation and completion writes" {
    var value: config.Config = .{};
    try writeConfig(&value, "completion", "enabled", .{ .boolean = false });
    try writeConfig(&value, "ssh", "term", .{ .text = "vt100" });
    try writeConfig(&value, "notify", "quiet_hours", .{ .text = "21:30-06:15" });
    try writeConfig(&value, "transfer", "max_tasks", .{ .unsigned = 8 });
    try std.testing.expect(!read(value, "completion", "enabled").?.boolean);
    try std.testing.expectEqualStrings("vt100", read(value, "ssh", "term").?.text);
    try std.testing.expectEqual(@as(u32, 8), read(value, "transfer", "max_tasks").?.unsigned);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "notify", "quiet_hours", .{ .text = "26:00-07:00" }));
    try std.testing.expectEqualStrings("21:30-06:15", value.notify.quiet_hours);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ssh", "socks_bind", .{ .text = "remote" }));
    try std.testing.expectEqualStrings("127.0.0.1", value.ssh.socks_bind);
    try std.testing.expectError(error.OutOfRange, writeConfig(&value, "transfer", "max_tasks", .{ .unsigned = 0 }));
    try std.testing.expectEqual(@as(u8, 8), value.transfer.max_tasks);
}

test "settings reconnect backoff accepts prototype comma list and legacy brackets" {
    var value = config.Config{};
    try writeConfig(&value, "ssh", "reconnect_backoff", .{ .text = "1, 2, 4, 8, 16" });
    try std.testing.expectEqual([5]u8{ 1, 2, 4, 8, 16 }, value.ssh.reconnect_backoff);
    try writeConfig(&value, "ssh", "reconnect_backoff", .{ .text = "[2,3,5,8,13]" });
    try std.testing.expectEqual([5]u8{ 2, 3, 5, 8, 13 }, value.ssh.reconnect_backoff);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ssh", "reconnect_backoff", .{ .text = "1,2,3,4,256" }));
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ssh", "reconnect_backoff", .{ .text = "1,2" }));
}

test "icon background accepts only supported choices" {
    var value: config.Config = .{};
    try writeConfig(&value, "ui", "icon_background", .{ .text = "light" });
    try std.testing.expectEqual(config.IconBackground.light, value.ui.icon_background);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ui", "icon_background", .{ .text = "auto" }));
    try std.testing.expectEqual(config.IconBackground.light, value.ui.icon_background);
}

test "execution policy settings mutate only validated fields and preserve permission" {
    var value: config.Config = .{};
    try writeConfig(&value, "ai", "execution_mode", .{ .text = "interactive" });
    try writeConfig(&value, "ai", "session_retention", .{ .text = "keep" });
    try std.testing.expectEqual(config.ExecutionMode.interactive, value.ai.execution_mode);
    try std.testing.expectEqual(config.SessionRetention.keep, value.ai.session_retention);
    try std.testing.expectEqual(config.PermissionMode.confirm, value.ai.permission_mode);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ai", "execution_mode", .{ .text = "anything" }));
    try std.testing.expectError(error.InvalidType, writeConfig(&value, "ai", "session_retention", .{ .boolean = true }));
    try std.testing.expectEqualStrings("interactive", read(value, "ai", "execution_mode").?.text);
    try std.testing.expectEqualStrings("keep", read(value, "ai", "session_retention").?.text);
}

test "AI step aggregation settings edit and read the persisted display mode" {
    var value: config.Config = .{};
    try writeConfig(&value, "ai", "step_display", .{ .text = "expanded" });
    try std.testing.expectEqualStrings("expanded", read(value, "ai", "step_display").?.text);
    try std.testing.expectEqual(config.StepDisplay.expanded, value.ai.step_display);
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "ai", "step_display", .{ .text = "other" }));
}

test "notes settings validate ranges, enums, font safety, and expose reads" {
    var value: config.Config = .{};
    try std.testing.expectEqualStrings("wide", read(value, "notes", "page_width").?.text);
    try writeConfig(&value, "notes", "font_family", .{ .text = "Songti SC" });
    try writeConfig(&value, "notes", "font_size", .{ .unsigned = 18 });
    try writeConfig(&value, "notes", "line_height", .{ .decimal = 1.95 });
    try writeConfig(&value, "notes", "code_font_sync_terminal", .{ .boolean = false });
    try writeConfig(&value, "notes", "code_font_family", .{ .text = "Fira Code" });
    try writeConfig(&value, "notes", "code_font_size", .{ .unsigned = 15 });
    try writeConfig(&value, "notes", "page_width", .{ .text = "custom" });
    try writeConfig(&value, "notes", "page_width_px", .{ .unsigned = 1040 });
    try writeConfig(&value, "notes", "heading_numbering", .{ .boolean = false });
    try writeConfig(&value, "notes", "toc_mode", .{ .text = "pinned" });
    try writeConfig(&value, "notes", "code_wrap", .{ .boolean = true });
    try writeConfig(&value, "notes", "default_mode", .{ .text = "source" });

    try std.testing.expectEqualStrings("Songti SC", read(value, "notes", "font_family").?.text);
    try std.testing.expectEqual(@as(u32, 18), read(value, "notes", "font_size").?.unsigned);
    try std.testing.expectApproxEqAbs(@as(f32, 1.95), read(value, "notes", "line_height").?.decimal, 0.001);
    try std.testing.expect(!read(value, "notes", "code_font_sync_terminal").?.boolean);
    try std.testing.expectEqualStrings("Fira Code", read(value, "notes", "code_font_family").?.text);
    try std.testing.expectEqual(@as(u32, 15), read(value, "notes", "code_font_size").?.unsigned);
    try std.testing.expectEqualStrings("custom", read(value, "notes", "page_width").?.text);
    try std.testing.expectEqual(@as(u32, 1040), read(value, "notes", "page_width_px").?.unsigned);
    try std.testing.expect(!read(value, "notes", "heading_numbering").?.boolean);
    try std.testing.expectEqualStrings("pinned", read(value, "notes", "toc_mode").?.text);
    try std.testing.expect(read(value, "notes", "code_wrap").?.boolean);
    try std.testing.expectEqualStrings("source", read(value, "notes", "default_mode").?.text);

    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "notes", "font_family", .{ .text = "Bad;font" }));
    try std.testing.expectError(error.OutOfRange, writeConfig(&value, "notes", "font_size", .{ .unsigned = 11 }));
    try std.testing.expectError(error.OutOfRange, writeConfig(&value, "notes", "line_height", .{ .decimal = 2.5 }));
    try std.testing.expectError(error.OutOfRange, writeConfig(&value, "notes", "code_font_size", .{ .unsigned = 21 }));
    try std.testing.expectError(error.OutOfRange, writeConfig(&value, "notes", "page_width_px", .{ .unsigned = 1700 }));
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "notes", "page_width", .{ .text = "huge" }));
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "notes", "toc_mode", .{ .text = "float" }));
    try std.testing.expectError(error.InvalidValue, writeConfig(&value, "notes", "default_mode", .{ .text = "preview" }));
}
