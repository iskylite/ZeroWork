//! Compact status badge & kill-switch helper for the external Streamable HTTP MCP server.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
const mcp = @import("../mcp_server/server.zig");

pub const StatusInfo = struct {
    visible: bool = false,
    status: mcp.http.Status = .stopped,
    port: u16 = 0,
    sessions: usize = 0,
    pending: usize = 0,
};

pub fn formatBadgeText(buf: []u8, info: StatusInfo) []const u8 {
    if (info.pending != 0) {
        return std.fmt.bufPrint(buf, "MCP · {d} 待审批", .{info.pending}) catch "MCP";
    }
    return switch (info.status) {
        .running => std.fmt.bufPrint(buf, "MCP :{d} · {d}", .{ info.port, info.sessions }) catch "MCP",
        .paused => "MCP 已暂停",
        .port_conflict => "MCP 端口冲突",
        .failed => "MCP 启动失败",
        .stopped => "MCP",
    };
}

pub fn badgeColor(info: StatusInfo) ui.Color {
    const c = theme.current();
    if (info.pending != 0 or info.status == .paused) return c.warn;
    return switch (info.status) {
        .running => c.ok,
        .port_conflict, .failed => c.danger,
        .stopped => c.fg_2,
    };
}
