//! Pixel layout shared by live projection, replay, drawing and pointer mapping.
//! These values come from workspace/styles.css; they never enter VT text.
pub const margin: f32 = 13;
pub const padding_top: f32 = 9;
pub const padding_bottom: f32 = 10;
pub const result_gap: f32 = 5;
pub const radius: f32 = 8;
pub const padding_inline: f32 = 14;
// Semibold system-font marker width (10px, 5px sides) with symmetrical padding.
pub const marker_width: f32 = 62;
pub const marker_gap: f32 = 10;
pub const command_inset: f32 = padding_inline + marker_width + marker_gap;
pub const result_icon_width: f32 = 12;
pub const result_icon_gap: f32 = 7;
pub const result_inset: f32 = padding_inline + result_icon_width + result_icon_gap;
pub const time_width: f32 = 152;
pub const time_gap: f32 = 8;

pub const SpanX = struct { x: f32, w: f32 };

pub fn cellsForInset(inset: f32, cell_width: f32) u16 {
    if (cell_width <= 0) return 0;
    return @intFromFloat(@min(100, @ceil(inset / cell_width)));
}

pub fn articleSpan(body_x: f32, right: f32) SpanX {
    return .{ .x = body_x, .w = @max(0, right - body_x) };
}

pub fn contentClipRight(body_x: f32, right: f32) f32 {
    return @max(body_x + padding_inline, right - padding_inline);
}

pub fn timeSpan(body_x: f32, right: f32) SpanX {
    const inner_left = body_x + padding_inline;
    const inner_right = @max(inner_left, right - padding_inline);
    const x = @max(inner_left, inner_right - time_width);
    return .{ .x = x, .w = @max(0, inner_right - x) };
}

pub fn headerClipRight(body_x: f32, right: f32) f32 {
    const slot = timeSpan(body_x, right);
    return @max(body_x + padding_inline, slot.x - time_gap);
}

pub fn showRecordTime(body_x: f32, right: f32, has_marker: bool, cell_width: f32) bool {
    const content_left = body_x + (if (has_marker) command_inset else padding_inline);
    const min_command_px = @max(0, cell_width) * 4;
    return content_left + min_command_px <= headerClipRight(body_x, right);
}
pub const Layout = struct {
    donation_qr: ?@import("donation_qr.zig").Slice = null,
    y: ?f32 = null,
    before: f32 = 0,
    after: f32 = 0,
    shift_x: f32 = 0,
    article_y: f32 = 0,
    article_height: f32 = 0,
};
pub fn rowY(layout: Layout, index: usize, height: f32) f32 {
    return layout.y orelse @as(f32, @floatFromInt(index)) * height;
}
