//! App-relative anchors and clearance for the retained notification stack.
const std = @import("std");
const Position = @import("../config/config.zig").NotificationPosition;
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
pub const clearance: f32 = 8;
pub const edge: f32 = 20;
pub const top: f32 = 62;
pub const bottom: f32 = 44;

pub fn separated(a: Rect, b: Rect) bool {
    return a.x + a.w <= b.x - clearance or a.x >= b.x + b.w + clearance or
        a.y + a.h <= b.y - clearance or a.y >= b.y + b.h + clearance;
}

pub fn verticalInset(anchor: Position) f32 {
    return if (isBottom(anchor)) bottom else top;
}

fn isBottom(anchor: Position) bool {
    return switch (anchor) {
        .top_left, .top_center, .top_right => false,
        .bottom_left, .bottom_center, .bottom_right => true,
    };
}

pub fn position(app: Rect, width: f32, height: f32, anchor: Position) Rect {
    const w = @min(@max(0, width), @max(0, app.w - 2 * edge));
    const h = @min(@max(0, height), @max(0, app.h - 2 * clearance));
    const horizontal = @max(0, app.w - w);
    const horizontal_inset = @min(edge, horizontal * 0.5);
    const x = switch (anchor) {
        .top_left, .bottom_left => horizontal_inset,
        .top_center, .bottom_center => horizontal * 0.5,
        .top_right, .bottom_right => horizontal - horizontal_inset,
    };
    const vertical = @max(0, app.h - h);
    const vertical_inset = @min(verticalInset(anchor), @max(vertical * 0.5, vertical - clearance));
    const y = if (isBottom(anchor)) vertical - vertical_inset else vertical_inset;
    return .{ .x = app.x + x, .y = app.y + y, .w = w, .h = h };
}

test "notification position preserves the default and supports the six app-relative anchors" {
    const app: Rect = .{ .x = 30, .y = 20, .w = 860, .h = 480 };
    const cases = [_]struct { Position, f32, f32 }{
        .{ .top_left, 50, 82 },
        .{ .top_center, 290, 82 },
        .{ .top_right, 530, 82 },
        .{ .bottom_left, 50, 256 },
        .{ .bottom_center, 290, 256 },
        .{ .bottom_right, 530, 256 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(Rect{ .x = case[1], .y = case[2], .w = 340, .h = 200 }, position(app, 340, 200, case[0]));
        const compact = position(.{ .x = 30, .y = 20, .w = 160, .h = 96 }, 340, 200, case[0]);
        try std.testing.expectEqual(Rect{ .x = 50, .y = 28, .w = 120, .h = 80 }, compact);
    }
}
