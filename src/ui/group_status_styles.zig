//! Group status bubble metrics: one row per member session.
const ui = @import("ui");
const shared = @import("connection_details_styles.zig");
pub const theme = shared.theme;
const shell = @import("shell_styles.zig");
pub const width: f32 = 311;
pub const margin: f32 = 8;
pub const anchor_gap: f32 = 8;
pub const anchor_outset: f32 = 6;
pub const padding: f32 = 7;
pub const header_height: f32 = 25;
pub const header_gap: f32 = 7;
pub const row_height: f32 = 49;
pub const row_gap: f32 = 2;
pub const row_inset: f32 = 10;
pub const footer_gap: f32 = 6;
pub const footer_height: f32 = 21;
pub const visible_rows: usize = 5;
const extra_line: f32 = 16;
const row_gap_x: f32 = 10;
const status_width: f32 = 57;
pub const icon_size: f32 = 14;
const label_gap: f32 = 4;

/// Bounded card: header, member rows and the optional overflow footer.
pub fn height(rows: usize, footer: bool, stacked: bool) f32 {
    const count: f32 = @floatFromInt(@max(rows, 1));
    return padding * 2 + headerHeight(stacked) + header_gap + count * row_height + (count - 1) * row_gap +
        (if (footer) footer_gap + 1 + footer_height else 0);
}
pub fn wrapper() ui.BoxStyle {
    return shared.wrapper();
}
pub fn panel(h: f32, viewport_width: f32) ui.BoxStyle {
    var result = shared.panel(h, viewport_width);
    result.width = .{ .px = @min(width, @max(0, viewport_width - margin * 2)) };
    result.gap = 0;
    result.padding = ui.Padding.all(padding);
    var border = shell.workspaceBorder();
    border.radius = 14;
    result.border = border;
    result.inset_shadow = shell.workspaceHighlight();
    result.shadow = .{ .offset_y = 10, .blur = 26, .color = theme.current().shadow };
    return result;
}
pub fn content() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .column, .gap = 0 };
}
fn headerHeight(stacked: bool) f32 {
    return if (stacked) header_height + extra_line else header_height;
}
pub fn header(stacked: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = headerHeight(stacked) }, .direction = if (stacked) .column else .row, .align_items = if (stacked) .start else .center, .justify = .center, .padding = .{ .left = 9, .right = 9 }, .gap = if (stacked) 1 else 8, .flex_shrink = 0, .overflow_hidden = true };
}
pub fn title() ui.TextStyle {
    return shared.text(13, 600, 18, false);
}
pub fn titleBox(stacked: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .min_width = 0, .overflow_hidden = true, .flex_shrink = if (stacked) 0 else 1 };
}
pub fn subtitle() ui.TextStyle {
    var result = shared.text(12, 400, 16, false);
    result.color = theme.current().fg_2;
    return result;
}
pub fn subtitleRow() ui.BoxStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = 16 }, .direction = .row, .align_items = .center, .gap = 0, .flex_shrink = 0 };
}
pub fn spacer(h: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = h }, .flex_shrink = 0 };
}
pub fn list() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = row_gap, .flex_shrink = 0 };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = row_height }, .direction = .row, .align_items = .center, .gap = row_gap_x, .padding = .{ .left = row_inset, .right = row_inset }, .border = .{ .radius = 8 }, .background = ui.Color.TRANSPARENT, .flex_shrink = 0, .cursor = .pointer };
}
pub fn currentRow() ui.Color {
    return theme.current().accent.withAlpha(26);
}
pub fn rowHover() ui.Color {
    return theme.states().hover;
}
pub fn identity() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .flex = 1, .direction = .column, .gap = 2 };
}
pub fn nameRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .direction = .row, .align_items = .center, .gap = label_gap, .min_width = 0, .overflow_hidden = true };
}
pub fn name() ui.TextStyle {
    var result = shared.text(13, 500, 18, false);
    result.color = theme.current().fg_1;
    return result;
}
pub fn numberBox(w: f32) ui.BoxStyle {
    return .{ .width = .{ .px = w }, .height = .{ .px = 18 }, .flex_shrink = 0 };
}
pub fn nameBox(panel_width: f32, name_width: f32, number_width: f32, with_path: bool) ui.BoxStyle {
    const reserved = 2 * (padding + row_inset + row_gap_x) + icon_size + status_width + label_gap + number_width + (if (with_path) label_gap else 0);
    const available = @max(0, panel_width - reserved);
    return .{ .width = .{ .px = @min(name_width, available) }, .height = .{ .px = 18 }, .flex_shrink = 0, .overflow_hidden = true };
}
pub fn path() ui.TextStyle {
    var result = shared.text(13, 400, 18, false);
    result.color = theme.current().fg_3;
    return result;
}
pub fn address() ui.TextStyle {
    var result = shared.text(11.5, 400, 16, false);
    result.color = theme.current().fg_3;
    return result;
}
pub fn addressBox() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .min_width = 0, .flex_shrink = 0, .overflow_hidden = true };
}
pub fn right() ui.BoxStyle {
    return .{ .width = .{ .px = status_width }, .height = .{ .fit = .{} }, .direction = .column, .align_items = .end, .gap = 2, .flex_shrink = 0, .hit_behavior = .pass_through };
}
pub fn stateText() ui.TextStyle {
    var result = shared.text(12, 500, 18, false);
    result.color = theme.current().fg_1;
    result.text_align = .end;
    return result;
}
pub fn latency() ui.TextStyle {
    var result = shared.text(11.5, 400, 16, false);
    result.color = theme.current().fg_3;
    result.text_align = .end;
    return result;
}
pub fn fillText() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .min_width = 0 };
}
pub fn fillSmall() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .min_width = 0 };
}
pub fn empty() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = row_height }, .direction = .row, .align_items = .center, .padding = .{ .left = row_inset }, .flex_shrink = 0 };
}
pub fn emptyText() ui.TextStyle {
    var result = shared.text(11.5, 400, 16, false);
    result.color = theme.current().fg_3;
    return result;
}
pub fn footerLine() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 1 }, .background = theme.current().fg_1.withAlpha(18), .flex_shrink = 0, .hit_behavior = .pass_through };
}
pub fn footerBox() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = footer_height }, .direction = .row, .align_items = .center, .padding = .{ .top = 4, .left = 10 }, .flex_shrink = 0 };
}
pub fn footerText() ui.TextStyle {
    var result = shared.text(11, 400, 16, false);
    result.color = theme.current().fg_3;
    return result;
}
pub fn icon(size: f32) ui.Style {
    return shared.icon(size);
}
