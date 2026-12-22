const ui = @import("ui");
const std = @import("std");
pub const theme = @import("../../ui/app_theme.zig");
const sidebar = @import("../../ui/sidebar_styles.zig");
const shell = @import("../../ui/shell_styles.zig");
pub const shell_styles = shell;

pub const directory_width: f32 = sidebar.expanded_width;
pub const directory_gap: f32 = 12;
pub const compact_width: f32 = 780;
pub const directory_header_height: f32 = 44;
/// L0 content-page toolbar height, shared with shell_styles.floating.
pub const toolbar_height: f32 = 44;
/// L1 floating window header row height; the shell owns the blur, not this row.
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
/// Maximum readable line length for centered document layout on wide windows.
pub const readable_line_width: f32 = 820;
pub const code_line_height_px: f32 = 21;
pub const table_row_height_px: f32 = 34;
pub const body_line_height_px: f32 = 26;

pub fn bodyFontSize(compact: bool) f32 {
    return if (compact) 14 else 15;
}

/// Shared Note tokens for editable text, read-only text and row/object paint.
/// This is a theme snapshot: the document view refreshes it on theme changes.
pub fn markdownOptions(compact: bool) ui.widgets.MarkdownOptions {
    const colors = theme.current();
    return .{
        .base_font_size = bodyFontSize(compact),
        .code_font_size = 13.5,
        .text_color = colors.fg_1,
        .code_color = colors.fg_1,
        .code_bg = colors.well,
        .live_code_block_bg = theme.popupInset(),
        .rule_color = colors.border,
        .link_color = colors.accent_ink,
        .paragraph_gap = 10,
        .line_height = 1.65,
        .code_line_height = 1.5,
        .standalone_tasks = true,
    };
}

pub fn syntaxMutedColor() ui.Color {
    return theme.current().fg_3.withAlpha(165);
}

pub fn quoteBarColor() ui.Color {
    return theme.current().accent_ink.withAlpha(150);
}

pub fn quoteBgColor() ui.Color {
    return theme.current().fg_1.withAlpha(8);
}

pub fn codeBorderColor() ui.Color {
    return theme.current().border.withAlpha(160);
}

pub fn tableHeaderBg() ui.Color {
    return theme.current().fg_1.withAlpha(16);
}

/// Table rules carry the row/column separation, so they need more contrast than
/// the decorative hairlines built from `border`.
pub fn tableBorderColor() ui.Color {
    return theme.current().fg_2.withAlpha(120);
}

pub fn headingRuleColor() ui.Color {
    return theme.current().border.withAlpha(120);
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
    // This is a popover above document text, not a narrower instance of the
    // fixed navigation rail. In particular, keep the popover blur floor.
    return .{
        .position = .absolute,
        .inset = inset,
        .width = .{ .px = width },
        .min_width = 0,
        .max_width = width,
        .height = .{ .px = height },
        .direction = .column,
        .flex_shrink = 0,
        .gap = 0,
        .overflow = .hidden,
        .overflow_hidden = true,
        .hit_behavior = .@"opaque",
        .z_index = 2,
        .background = theme.current().overlay,
        .glass = theme.popoverGlass(),
        .border = .{ .radius = theme.radius.popover, .width = theme.glassRimWidth(), .color = theme.glassRim() },
        .shadow = theme.floatingShadow(),
    };
}

/// Hosted whole-window rail: the shell already places this card on the content
/// card's top edge, so it keeps the host rail's inner recipe unchanged.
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

/// L1 floating window shell: one blurred plate owns the window material, its
/// rim and its shadow. Nothing inside this surface may re-blur the backdrop.
pub fn floatingSurface() ui.BoxStyle {
    return .{
        .background = theme.current().overlay,
        .glass = theme.floatingPaneGlass(),
        .border = .{ .radius = theme.radius.dialog, .width = theme.glassRimWidth(), .color = theme.glassRim() },
        .shadow = theme.floatingPaneShadow(),
    };
}

pub fn floatingDivider() ui.Color {
    var color = theme.current().border;
    color.a /= 2;
    return color;
}

/// Header strip of an L1 floating shell: flat, separated from the content by a
/// hairline instead of a second glass plate.
pub fn floatingHeader() ui.BoxStyle {
    return .{
        .width = .fill(),
        .direction = .column,
        .flex_shrink = 0,
        .z_index = 4,
        .border_bottom_width = 1,
        .border_bottom_color = floatingDivider(),
    };
}

/// Passive chip inside an L1 floating header. The shell already blurs, so this
/// stays a quiet flat fill.
pub fn floatingIsland() ui.BoxStyle {
    var style = row(floating_island_height, 2);
    style.width = .{ .fit = .{} };
    style.padding = .{ .left = 4, .right = 4 };
    style.background = theme.popupInset();
    style.border = .{ .radius = floating_island_height / 2 };
    return style;
}

/// Tool cluster inside an L1 floating header; flat action fill, never glass.
pub fn floatingIslandAction() ui.BoxStyle {
    var style = floatingIsland();
    style.background = theme.popupAction();
    return style;
}

/// L0 content-page toolbar: the same single chrome island the workspace and
/// KVM toolbars use, so a notes tab never nests glass inside glass.
pub fn workspaceToolbar() ui.BoxStyle {
    var style = shell.floating(theme.widgetTheme(theme.currentName()));
    style.width = .fill();
    style.min_width = 0;
    style.padding = .{ .left = floating_header_padding, .right = 8 };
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

test {
    _ = @import("floating_material_tests.zig");
}
