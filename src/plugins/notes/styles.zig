const ui = @import("ui");
const std = @import("std");
pub const theme = @import("../../ui/app_theme.zig");
const sidebar = @import("../../ui/sidebar_styles.zig");

pub const directory_width: f32 = sidebar.expanded_width;
pub const directory_gap: f32 = 12;
pub const compact_width: f32 = 780;
pub const directory_header_height: f32 = 44;
pub const toolbar_height: f32 = floating_header_height;
pub const floating_header_height: f32 = 52;
pub const floating_header_padding: f32 = 22;
pub const floating_header_icon_size: f32 = 16;
pub const floating_header_gap: f32 = 8;
pub const floating_title_left = floating_header_padding + floating_header_icon_size + floating_header_gap;
pub const floating_island_height: f32 = 36;
pub const floating_header_compact_width: f32 = 680;
pub const outline_width: f32 = 228;
pub const outline_max_height: f32 = 400;
pub const outline_vertical_inset: f32 = 12;
pub const outline_header_height: f32 = 32;
pub const outline_row_height: f32 = 28;
pub const outline_row_gap: f32 = 2;
pub const outline_padding: f32 = 6;
pub const floating_card_top: f32 = 4;
pub const editor_scrollbar_gutter: f32 = 14;

pub fn bodyFontSize(compact: bool) f32 {
    return if (compact) 14 else 15;
}

/// Shared Note tokens for editable text, read-only text and row/object paint.
/// This is a theme snapshot: the document view refreshes it on theme changes.
pub fn markdownOptions(compact: bool) ui.widgets.MarkdownOptions {
    const colors = theme.current();
    return .{
        .base_font_size = bodyFontSize(compact),
        .code_font_size = 13,
        .text_color = colors.fg_1,
        .code_color = colors.fg_1,
        .code_bg = colors.well,
        .live_code_block_bg = theme.popupInset(),
        .rule_color = colors.fg_2,
        .link_color = colors.accent_ink,
        .paragraph_gap = 8,
        .code_line_height = 2.1,
        .standalone_tasks = true,
    };
}

pub fn root() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = directory_gap, .min_width = 0, .min_height = 0, .overflow_hidden = true };
}

pub fn main() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .min_width = 0, .min_height = 0 };
}

pub fn navigation(compact: bool) ui.BoxStyle {
    var panel = sidebar.panel(undefined);
    panel.min_width = 0;
    panel.max_width = directory_width;
    panel.gap = 0;
    panel.position = if (compact) .absolute else .relative;
    panel.inset = if (compact) .{ .top = .{ .px = 0 }, .left = .{ .px = 0 }, .bottom = .{ .px = 0 } } else .{};
    panel.hit_behavior = .@"opaque";
    panel.overflow_hidden = true;
    panel.z_index = if (compact) 2 else 0;
    return panel;
}

pub fn floatingCard(width: f32, height: f32, inset: ui.Inset) ui.BoxStyle {
    var style = navigation(true);
    style.inset = inset;
    style.width = .{ .px = width };
    style.max_width = width;
    style.height = .{ .px = height };
    style.border = .{ .radius = 12 };
    style.shadow = .{ .blur = 16, .offset_y = 6, .color = theme.current().shadow };
    return style;
}

pub fn workspaceNavigation() ui.BoxStyle {
    var panel = sidebar.panel(undefined);
    const full = sidebar.full();
    panel.width = .fill();
    panel.max_width = std.math.inf(f32);
    panel.min_width = 0;
    panel.min_height = 0;
    panel.position = .relative;
    panel.inset = .{};
    panel.z_index = 0;
    panel.padding = full.padding;
    panel.gap = full.gap;
    panel.hit_behavior = .@"opaque";
    panel.overflow_hidden = true;
    return panel;
}

pub fn floatingSurface() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .background = colors.overlay,
        .border = .{ .radius = 12, .width = 0.7, .color = floatingDivider() },
        .shadow = .{ .blur = 16, .offset_x = -3, .color = colors.shadow },
    };
}

pub fn floatingDivider() ui.Color {
    var color = theme.current().border;
    color.a /= 2;
    return color;
}

pub fn floatingIsland() ui.BoxStyle {
    var style = row(floating_island_height, 2);
    style.width = .{ .fit = .{} };
    style.padding = .{ .left = 4, .right = 4 };
    style.background = floatingIslandFill();
    style.glass = theme.chromeIslandGlass();
    style.border = .{ .radius = floating_island_height / 2, .width = 0.75, .color = theme.glassRim() };
    return style;
}

pub fn floatingIslandFill() ui.Color {
    return theme.current().fg_1.withAlpha(12);
}

pub fn workspaceToolbar() ui.BoxStyle {
    var style = row(toolbar_height, 8);
    style.background = floatingIslandFill();
    style.glass = theme.chromeIslandGlass();
    style.border = .{ .radius = 14, .width = 0.75, .color = theme.glassRim() };
    return style;
}

pub fn row(height: f32, gap: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = height }, .flex_shrink = 0, .direction = .row, .gap = gap, .align_items = .center, .min_width = 0 };
}

pub fn stack(gap: f32) ui.BoxStyle {
    return .{ .width = .fill(), .direction = .column, .gap = gap, .min_width = 0, .flex_shrink = 0 };
}

pub fn tool() ui.BoxStyle {
    return .{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .flex_shrink = 0, .padding = .{}, .border = .{ .radius = 14 } };
}

pub fn treeRow(depth: u8, selected: bool) ui.BoxStyle {
    var style = row(32, 6);
    style.padding = .{ .left = 8 + 12 * @as(f32, @floatFromInt(depth)), .right = 6 };
    style.border = .{ .radius = 8 };
    style.background = if (selected) theme.current().selection else ui.Color.TRANSPARENT;
    return style;
}

pub fn editor(rows: u32) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = @as(f32, @floatFromInt(rows)) * 20 },
        .flex_shrink = 0,
        .background = theme.current().well,
        .border = .{ .radius = 8 },
    };
}

pub fn text(size: f32, weight: u16, color: ui.Color) ui.TextStyle {
    return .{ .font_size = size, .font_weight = weight, .line_height = 1.4, .color = color };
}
