const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const ButtonStyle = @FieldType(ui.widgets.ControlShellConfig, "style");

pub const width: f32 = 344;
pub const row_height: f32 = 34;
pub const row_gap: f32 = 2;
pub const visible_rows: usize = 9;
pub const fixed_height: f32 = 28 + 26 + 3 * 8 + 1 + @import("theme_browser.zig").fixed_height;

pub fn panel() ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .padding = ui.Padding.all(14), .background = c.overlay, .glass = theme.popoverGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover }, .shadow = .{ .offset_y = 24, .blur = 32, .color = c.shadow }, .overflow_hidden = true };
}
pub fn content() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 8, .min_height = 0 };
}
pub fn divider() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 1 }, .background = theme.current().border.withAlpha(110), .flex_shrink = 0 };
}
pub fn header() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 26 }, .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 };
}
pub fn title() ui.TextStyle {
    return .{ .font_size = 13, .font_weight = 600, .line_height = 20.0 / 13.0, .color = theme.current().fg_1, .selectable = false };
}
pub fn body() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = row_gap, .min_height = 0 };
}
pub fn listContent() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = row_gap, .padding = .{ .right = 12 }, .min_height = 0 };
}
pub fn row() ButtonStyle {
    return .{ .width = .fill(), .height = .{ .px = row_height }, .direction = .row, .align_items = .center, .justify = .start, .gap = 0, .padding = .{}, .background = ui.Color.TRANSPARENT, .corner_radius = 8, .border_width = 0, .flex_shrink = 0 };
}
pub fn hover() ButtonStyle {
    return .{ .background = theme.states().hover };
}
pub fn rowContent() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .flex = 1, .min_width = 0, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 7, .right = 7 } };
}
pub fn passiveRow() ui.BoxStyle {
    var result = rowContent();
    result.height = .{ .px = row_height };
    result.flex = 0;
    result.flex_shrink = 0;
    return result;
}
pub fn label() ui.TextStyle {
    return .{ .font_size = 12, .line_height = 16.0 / 12.0, .color = theme.current().fg_1, .text_overflow = .ellipsis, .selectable = false };
}
pub fn tag() ui.TextStyle {
    return .{ .font_size = 10.5, .font_weight = 500, .line_height = 16.0 / 10.5, .color = theme.current().accent_ink, .text_align = .end, .selectable = false };
}
pub fn labelBox() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 16 }, .flex = 1, .min_width = 0, .overflow_hidden = true };
}
pub fn close() ButtonStyle {
    return .{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .padding = .{}, .gap = 0, .corner_radius = 7, .background = ui.Color.TRANSPARENT, .border_width = 0, .flex_shrink = 0 };
}
pub fn icon(size: f32) ui.Style {
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 };
}
pub fn fade() ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .fill(), .height = .{ .px = 72 }, .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 }, .right = .{ .px = 0 } }, .gradient = .{ .from = c.well_border.withAlpha(48), .to = ui.Color.lerp(c.surface_1, c.overlay, 0.6) }, .border = .{ .radius = theme.radius.popover }, .hit_behavior = .pass_through, .z_index = -1 };
}
pub fn scrollHint(left: f32) ui.BoxStyle {
    return .{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .position = .absolute, .inset = .{ .left = .{ .px = left }, .bottom = .{ .px = 2 } }, .hit_behavior = .pass_through };
}

/// Theme tokens are stored as 0xRRGGBBAA, the encoding the Settings
/// theme strip decodes for its preview card.
pub fn rgba(value: u32) ui.Color {
    return ui.Color.rgba(@truncate(value >> 24), @truncate(value >> 16), @truncate(value >> 8), @truncate(value));
}
/// Compact card mirroring the Settings theme strip: the real background, the
/// sidebar strip and the palette bars, scaled for the 34pt row.
pub const preview_width: f32 = 30;
pub const preview_height: f32 = 19;
pub fn previewCard(background: ui.Color) ui.BoxStyle {
    return .{ .width = .{ .px = preview_width }, .height = .{ .px = preview_height }, .direction = .row, .padding = ui.Padding.all(2), .gap = 2, .background = background, .border = .{ .radius = 5, .width = 1, .color = theme.current().border }, .overflow = .hidden, .flex_shrink = 0 };
}
pub fn previewSidebar(color: ui.Color) ui.BoxStyle {
    return .{ .width = .{ .px = 5 }, .height = .fill(), .background = color, .border = .{ .radius = 1.5 }, .flex_shrink = 0 };
}
pub fn previewSwatches() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .flex = 1, .min_width = 0, .direction = .row, .align_items = .stretch, .gap = 1 };
}
pub fn previewSwatch(color: ui.Color) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .flex = 1, .min_width = 0, .background = color, .border = .{ .radius = 1 } };
}
pub fn previewThumbnail(cx: *ui.Cx, record: *const @import("../config/theme_registry.zig").Record) !*ui.Node {
    const preview = try ui.box(cx, previewCard(rgba(record.theme.bg)), .{});
    try preview.appendChild(cx.allocator, try ui.box(cx, previewSidebar(rgba(record.ui_tokens.surface_2)), .{}));
    const swatches = try ui.box(cx, previewSwatches(), .{});
    for (@import("theme_browser.zig").swatches(record)) |color| try swatches.appendChild(cx.allocator, try ui.box(cx, previewSwatch(color), .{}));
    try preview.appendChild(cx.allocator, swatches);
    return preview;
}
pub fn appearanceBadge() ui.BoxStyle {
    return .{ .height = .{ .px = 18 }, .padding = .{ .left = 6, .right = 6 }, .align_items = .center, .justify = .center, .background = theme.states().control.withAlpha(72), .border = .{ .radius = 9, .width = 0 }, .flex_shrink = 0 };
}
pub fn appearanceLabel() ui.TextStyle {
    return .{ .font_size = 10, .font_weight = 500, .line_height = 1.3, .color = theme.current().fg_2, .selectable = false };
}
