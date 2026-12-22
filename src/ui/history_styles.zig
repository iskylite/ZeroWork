//! Session history styles.
const std = @import("std");
const ui = @import("ui");
const theme = @import("app_theme.zig");
pub const row_height: f32 = 66;
pub const row_gap: f32 = 0;
pub fn card() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .right = .{ .px = 12 }, .top = .{ .px = 50 } }, .width = .{ .px = 480 }, .padding = .{ .left = 16, .right = 16, .top = 12, .bottom = 12 }, .direction = .column, .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .shadow = theme.floatingPaneShadow(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .hit_behavior = .@"opaque", .overflow = .hidden, .flex_shrink = 0 };
}
pub fn header() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .margin = .{ .bottom = 12 }, .gap = 8, .flex_shrink = 0 };
}
pub fn list() ui.BoxStyle {
    return .{ .width = .fill(), .direction = .column, .gap = row_gap, .padding = .ZERO };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = row_height }, .direction = .row, .align_items = .start, .padding = .{ .left = 9, .right = 9, .top = 14, .bottom = 2 }, .gap = 10, .background = ui.Color.TRANSPARENT, .border = .{ .radius = 8 }, .flex_shrink = 0 };
}
pub fn metadata() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .direction = .row, .align_items = .center, .gap = 12, .flex_shrink = 0 };
}
pub fn actions() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 8, .margin = .{ .top = 9 }, .flex_shrink = 0 };
}
pub fn rowActions() ui.BoxStyle {
    return .{ .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 4, .flex_shrink = 0 };
}
pub fn rowAction() ui.BoxStyle {
    return .{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .padding = .ZERO, .border = .{ .radius = 6 }, .flex_shrink = 0 };
}
// Reuse the application's existing static status Tag geometry and state tokens.
pub fn statusTag(tone: u8) ui.BoxStyle {
    if (tone == 0) return .{ .flex_shrink = 0, .padding = .{ .right = 8 } };
    return @import("notification_styles.zig").statusTag(tone);
}
pub fn statusText(tone: u8) ui.TextStyle {
    var result = text(11, 400, true);
    result.color = @import("notification_styles.zig").statusInk(tone);
    return result;
}
pub fn button() ui.BoxStyle {
    return .{ .width = .{ .px = 72 }, .height = .{ .px = 30 }, .padding = ui.Padding.all(0), .border = .{ .radius = 8 }, .font_size = 12, .font_weight = 500, .flex_shrink = 0 };
}
pub fn close() ui.BoxStyle {
    return .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .padding = ui.Padding.all(0), .border = .{ .radius = 8 }, .flex_shrink = 0 };
}
pub fn emptyTitle() ui.TextStyle {
    return text(12, 400, true);
}
pub fn text(size: f32, weight: u16, secondary: bool) ui.TextStyle {
    const line_px: f32 = if (size == 14) 20 else if (size == 13) 18 else if (size == 12) 17 else 16;
    return .{ .font_size = size, .font_weight = weight, .line_height = line_px / size, .color = if (secondary) theme.current().fg_2 else theme.current().fg_1, .text_overflow = .ellipsis, .selectable = false };
}
pub fn chip() ui.BoxStyle {
    return .{ .height = .{ .px = 24 }, .direction = .row, .align_items = .center, .padding = .{ .left = 9, .right = 9 }, .background = theme.popupAction(), .border = .{ .radius = 8 }, .flex_shrink = 0 };
}
const Time = extern struct { sec: c_int, min: c_int, hour: c_int, day: c_int, month: c_int, year: c_int, week_day: c_int, year_day: c_int, daylight: c_int, offset: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(*const c_long, *Time) ?*Time;
/// Real recording start in the system timezone, never a design fixture or raw epoch.
pub fn dateLabel(buffer: []u8, wall_ms: i64) []const u8 {
    const seconds: c_long = @intCast(@divFloor(wall_ms, 1000));
    var value: Time = undefined;
    if (localtime_r(&seconds, &value) == null) return "时间未知";
    if (value.year < -1900 or value.month < 0 or value.day < 1 or value.hour < 0 or value.min < 0) return "时间未知";
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(value.year + 1900)), @as(u32, @intCast(value.month + 1)), @as(u32, @intCast(value.day)), @as(u32, @intCast(value.hour)), @as(u32, @intCast(value.min)) }) catch "时间未知";
}
pub fn durationLabel(buffer: []u8, duration_ms: u64) []const u8 {
    const minutes = duration_ms / std.time.ms_per_min;
    return if (minutes >= 60) std.fmt.bufPrint(buffer, "{d} 小时 {d} 分钟", .{ minutes / 60, minutes % 60 }) catch "时长未知" else if (minutes > 0) std.fmt.bufPrint(buffer, "{d} 分钟", .{minutes}) catch "时长未知" else std.fmt.bufPrint(buffer, "{d} 秒", .{duration_ms / 1000}) catch "时长未知";
}

pub fn repaint(node: *ui.Node, previous: theme.Colors) void {
    node.setBackground(remap(node.getBackground(), previous));
    if (node.getText()) |value| node.setTextColor(theme.remapUiInk(value.color, previous));
    if (node.getIcon()) |value| _ = node.setTint(theme.remapUiInk(value.tint, previous));
    for (node.children.items) |child| repaint(child, previous);
}
fn remap(value: ui.Color, previous: theme.Colors) ui.Color {
    if (theme.remapUiSurface(value, previous)) |surface| return surface;
    const current = theme.current();
    inline for (@typeInfo(theme.Colors).@"struct".field_names) |field| if (ui.Color.eql(value, @field(previous, field))) return @field(current, field);
    return value;
}

pub fn confirmationChrome(tokens: *const ui.ThemeTokens) ui.BoxStyle {
    return @import("ai_close_confirmation_styles.zig").chrome(tokens);
}
pub fn confirmationBody() ui.BoxStyle {
    return .{ .width = .fill(), .direction = .column, .padding = ui.Padding.all(14), .gap = 6, .flex_shrink = 0 };
}
pub fn emptyBody(height: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = height }, .direction = .row, .justify = .center, .align_items = .center, .gap = 12, .flex_shrink = 0 };
}
