//! Group status bubble metrics: one row per member session.
const ui = @import("ui");
const shared = @import("connection_details_styles.zig");
pub const theme = shared.theme;
pub const ButtonStyle = shared.ButtonStyle;
pub const width: f32 = 380;
pub const margin: f32 = 8;
pub const anchor_gap: f32 = 6;
pub const padding: f32 = 16;
pub const header_height: f32 = 34;
pub const header_gap: f32 = 10;
pub const row_height: f32 = 46;
pub const row_gap: f32 = 2;
pub const row_inset: f32 = 12;
pub const footer_gap: f32 = 6;
pub const footer_height: f32 = 21;
pub const visible_rows: usize = 5;
pub const chip_width: f32 = 32;
pub const chip_height: f32 = 16;

/// Bounded card: header, member rows and the optional overflow footer.
pub fn height(rows: usize, footer: bool) f32 {
    const count: f32 = @floatFromInt(@max(rows, 1));
    return padding * 2 + header_height + header_gap + count * row_height + (count - 1) * row_gap +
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
    result.border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = 11 };
    return result;
}
pub fn content() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .column, .gap = 0 };
}
pub fn header() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = header_height }, .direction = .row, .align_items = .start, .gap = 8, .flex_shrink = 0 };
}
pub fn headerText() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = header_height }, .min_width = 0, .flex = 1, .direction = .column, .gap = 0 };
}
pub fn title() ui.TextStyle {
    return shared.text(13, 600, 18, false);
}
pub fn titleBox() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .min_width = 0, .overflow_hidden = true, .flex_shrink = 0 };
}
pub fn subtitle() ui.TextStyle {
    var result = shared.text(11, 400, 16, false);
    result.color = theme.current().fg_2;
    return result;
}
pub fn subtitleRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .direction = .row, .align_items = .center, .gap = 0, .flex_shrink = 0 };
}
pub fn spacer(h: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = h }, .flex_shrink = 0 };
}
pub fn list() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = row_gap, .flex_shrink = 0 };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = row_height }, .direction = .row, .align_items = .center, .gap = 10, .padding = .{ .left = row_inset, .right = 10 }, .border = .{ .radius = 8 }, .background = ui.Color.TRANSPARENT, .flex_shrink = 0, .cursor = .pointer };
}
pub fn currentRow() ui.Color {
    return theme.current().accent.withAlpha(26);
}
pub fn rowHover() ui.Color {
    return theme.states().hover;
}
pub fn currentBar() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 9 } }, .width = .{ .px = 2 }, .height = .{ .px = 28 }, .background = theme.current().accent, .border = .{ .radius = 1 }, .hit_behavior = .pass_through };
}
pub fn dot() ui.BoxStyle {
    return .{ .width = .{ .px = 7 }, .height = .{ .px = 7 }, .border = .{ .radius = 3.5 }, .background = theme.current().fg_3, .flex_shrink = 0, .hit_behavior = .pass_through };
}
pub fn identity() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_width = 0, .flex = 1, .direction = .column, .gap = 2 };
}
pub fn nameRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .direction = .row, .align_items = .center, .gap = 6, .min_width = 0 };
}
pub fn name() ui.TextStyle {
    var result = shared.text(12.5, 600, 18, false);
    result.color = theme.current().fg_1;
    return result;
}
pub fn nameBox() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .min_width = 0, .flex = 1, .overflow_hidden = true };
}
pub fn address() ui.TextStyle {
    var result = shared.text(10.5, 400, 16, false);
    result.color = theme.current().fg_3;
    return result;
}
pub fn addressBox() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .min_width = 0, .flex_shrink = 0, .overflow_hidden = true };
}
pub fn chip() ui.BoxStyle {
    return .{ .width = .{ .px = chip_width }, .height = .{ .px = chip_height }, .border = .{ .radius = 4 }, .background = theme.current().accent.withAlpha(36), .align_items = .center, .justify = .center, .flex_shrink = 0, .hit_behavior = .pass_through };
}
pub fn chipText() ui.TextStyle {
    var result = shared.text(10, 600, 14, false);
    result.color = theme.current().accent_ink;
    result.text_align = .center;
    return result;
}
pub fn right() ui.BoxStyle {
    return .{ .width = .{ .px = 72 }, .height = .{ .fit = .{} }, .direction = .column, .align_items = .end, .gap = 2, .flex_shrink = 0, .hit_behavior = .pass_through };
}
pub fn stateText() ui.TextStyle {
    var result = shared.text(11, 500, 18, false);
    result.color = theme.current().fg_1;
    result.text_align = .end;
    return result;
}
pub fn latency() ui.TextStyle {
    var result = shared.text(10.5, 400, 16, false);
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
    return .{ .width = .fill(), .height = .{ .px = footer_height }, .direction = .row, .align_items = .center, .padding = .{ .top = 4 }, .flex_shrink = 0 };
}
pub fn footerText() ui.TextStyle {
    var result = shared.text(11, 400, 16, false);
    result.color = theme.current().fg_3;
    return result;
}
pub fn icon(size: f32) ui.Style {
    return shared.icon(size);
}
pub fn close(size: f32) ButtonStyle {
    return shared.action(size, false);
}
pub fn hover() ButtonStyle {
    return shared.hover();
}
