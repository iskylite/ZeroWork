//! Geometry and styles for the Rex-style 通用 (General / Update / App Icon) page.
const ui = @import("ui");
const std = @import("std");
const shared = @import("../settings_styles.zig");
pub const theme = shared.theme;

pub fn column(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .direction = .column, .gap = 0, .flex_shrink = 0 };
}
pub fn card(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = column(t);
    style.padding = .all(16);
    style.gap = 12;
    style.background = theme.settingsCard();
    style.border = shared.cardBorder();
    style.shadow = if (theme.currentName() == .dark)
        .{ .blur = 0, .color = ui.Color.TRANSPARENT }
    else
        .{ .blur = 6, .offset_y = 1, .color = ui.Color.BLACK.withAlpha(10) };
    return style;
}
pub fn row(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .direction = .row, .align_items = .center, .gap = 12, .flex_shrink = 0 };
}
pub fn identity(t: *const ui.ThemeTokens) ui.BoxStyle {
    return row(t);
}
pub fn appMark(_: *const ui.ThemeTokens) ui.BoxStyle {
    const colors = theme.current();
    return .{ .width = .{ .px = 42 }, .height = .{ .px = 42 }, .align_items = .center, .justify = .center, .background = colors.action_accent, .border = .{ .width = 0, .radius = 10 }, .overflow_hidden = true, .flex_shrink = 0 };
}
pub fn badge(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = 20 }, .padding = .{ .left = 8, .right = 8 }, .justify = .center, .align_items = .center, .background = theme.current().fg_2.withAlpha(24), .border = .{ .width = 0, .radius = 10 }, .flex_shrink = 0 };
}
pub fn badgeInk(state: []const u8, label: []const u8) ui.Color {
    const colors = theme.current();
    if (std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "draining") or std.mem.eql(u8, state, "manual")) return colors.warn_ink;
    if (std.mem.eql(u8, state, "ready") or std.mem.eql(u8, label, "已是最新") or std.mem.eql(u8, label, "无需更新") or std.mem.eql(u8, label, "校验通过")) return colors.ok_ink;
    if (state.len == 0 or std.mem.eql(u8, state, "idle")) return colors.fg_2;
    return colors.accent_ink;
}
pub fn detail(t: *const ui.ThemeTokens) ui.BoxStyle {
    return row(t);
}
pub fn preferenceRow(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = row(t);
    style.min_height = 40;
    style.padding = .{ .top = 8, .bottom = 2 };
    style.gap = 12;
    return style;
}
pub fn segmentTrack() ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    return .{
        .height = .{ .px = 28 },
        .direction = .row,
        .align_items = .center,
        .padding = ui.Padding.all(2),
        .gap = 2,
        .background = if (dark) ui.Color.WHITE.withAlpha(24) else ui.Color.lerp(c.well.withAlpha(255), c.fg_2.withAlpha(255), 0.12).withAlpha(235),
        .border = .{ .width = 0, .radius = 14 },
        .flex_shrink = 0,
    };
}
pub fn segmentItem(selected: bool) shared.ButtonStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    return .{
        .height = .{ .px = 24 },
        .padding = .{ .left = 12, .right = 12 },
        .background = if (selected) (if (dark) ui.Color.WHITE.withAlpha(42) else ui.Color.WHITE.withAlpha(250)) else ui.Color.TRANSPARENT,
        .text_color = if (selected) c.fg_1 else c.fg_2,
        .corner_radius = 12,
        .border_width = if (selected) 0.5 else 0,
        .border_color = if (dark) ui.Color.WHITE.withAlpha(32) else ui.Color.BLACK.withAlpha(18),
        .font_size = 11.5,
        .font_weight = if (selected) 600 else 450,
        .flex_shrink = 0,
    };
}
pub fn notes(t: *const ui.ThemeTokens) ui.BoxStyle {
    var style = column(t);
    style.padding = .{ .left = 2, .right = 2, .top = 2, .bottom = 2 };
    style.gap = 4;
    return style;
}
pub fn inlinePanel(is_error: bool, is_ok: bool) ui.BoxStyle {
    const c = theme.current();
    const tint = if (is_error) c.danger else if (is_ok) c.ok else c.accent;
    return .{
        .width = .fill(),
        .height = .{ .fit = .{} },
        .direction = .column,
        .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
        .gap = 6,
        .background = tint.withAlpha(if (theme.currentName() == .dark) 26 else 18),
        .border = .{ .width = 0.75, .color = tint.withAlpha(if (theme.currentName() == .dark) 80 else 55), .radius = 9 },
        .flex_shrink = 0,
    };
}
pub fn iconWellFrame(selected: bool) ui.BoxStyle {
    const c = theme.current();
    return .{
        .width = .fill(),
        .height = .{ .px = 90 },
        .padding = ui.Padding.all(2),
        .border = .{
            .width = if (selected) 2 else 1,
            .color = if (selected) c.accent else ui.Color.TRANSPARENT,
            .radius = 14,
        },
        .flex_shrink = 0,
    };
}
pub fn iconWell(_: bool) ui.BoxStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    const stage_bg = if (dark)
        ui.Color.lerp(c.surface_2.withAlpha(255), ui.Color.WHITE, 0.08)
    else
        ui.Color.lerp(c.surface_2.withAlpha(255), c.fg_2.withAlpha(255), 0.12);
    return .{
        .width = .fill(),
        .height = .fill(),
        .direction = .column,
        .align_items = .center,
        .justify = .center,
        .padding = ui.Padding.all(8),
        .background = stage_bg,
        .border = .{
            .width = 0.75,
            .color = if (dark) ui.Color.WHITE.withAlpha(22) else ui.Color.BLACK.withAlpha(14),
            .radius = 12,
        },
        .overflow_hidden = true,
        .flex_shrink = 0,
    };
}
pub fn primaryButton() shared.ButtonStyle {
    const c = theme.current();
    const dark = theme.currentName() == .dark;
    var style = shared.actionControl(false);
    style.height = .{ .px = 28 };
    style.padding = .{ .left = 14, .right = 14 };
    style.background = if (dark) ui.Color.WHITE.withAlpha(32) else ui.Color.lerp(c.well.withAlpha(255), c.fg_2.withAlpha(255), 0.12).withAlpha(235);
    style.text_color = c.fg_1;
    style.font_size = 12;
    style.font_weight = 550;
    style.corner_radius = 14;
    style.width = .{ .fit = .{} };
    return style;
}
pub fn secondaryButton() shared.ButtonStyle {
    var style = shared.actionControl(false);
    style.height = .{ .px = 28 };
    style.padding = .{ .left = 12, .right = 12 };
    style.font_size = 12;
    style.font_weight = 500;
    style.corner_radius = 14;
    style.width = .{ .fit = .{} };
    return style;
}
pub fn textButton() shared.ButtonStyle {
    var style = shared.textButton();
    style.width = .{ .fit = .{} };
    style.height = .{ .px = 22 };
    style.padding = .ZERO;
    style.background = ui.Color.TRANSPARENT;
    style.text_color = theme.current().accent_ink;
    style.font_size = 11.5;
    style.font_weight = 500;
    return style;
}
pub fn sourceButton() shared.ButtonStyle {
    var style = textButton();
    style.height = .{ .px = 18 };
    style.font_weight = 450;
    style.gap = 4;
    return style;
}
