//! Tab-strip arithmetic shared by drawing, hit testing and scrolling.
//! Callers supply actual shaped title advances, never UTF-8 byte counts.
const std = @import("std");

pub const Mode = enum { normal, compressed, overflow };
pub const Result = struct {
    mode: Mode,
    viewport: f32,
    content: f32,
    offset: f32,
    can_scroll_left: bool,
    can_scroll_right: bool,
};
/// Floor that still fits the icon slot, a hostname prefix and the reserved
/// close slot. Only the second compression stage goes below `compact`.
pub const minimum: f32 = 92;
/// The active tab keeps a longer readable prefix in a compressed track.
pub const compact: f32 = 112;
pub const maximum: f32 = 282;
pub const preferred: f32 = 228;
/// A scrolling strip never returns to natural width: wide tabs stay capped so
/// more of them stay visible with a readable hostname prefix.
pub const overflow_maximum: f32 = 128;
pub const gap: f32 = 4;
/// Title inset plus the reserved close slot, both side paddings included.
pub const chrome: f32 = 63;

/// Width a tab needs to show its whole title and every control.
pub fn naturalWidth(advance: f32) f32 {
    return std.math.clamp(advance + chrome, compact, maximum);
}

/// Until the first native layout supplies the measured track width, allow
/// for traffic lights and toggle (120), six actions (198), and 2pt insets.
pub fn initialBudget(header_width: f32) f32 {
    return @max(0, header_width - 120 - 198 - 4);
}

pub fn calculate(header_width: f32, title_advances: []const f32, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    return calculateBudget(initialBudget(header_width), title_advances, widths, requested_offset, active_index);
}

pub fn calculateBudget(available: f32, title_advances: []const f32, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    if (!std.math.isFinite(available) or available < 0 or !std.math.isFinite(requested_offset)) return error.InvalidGeometry;
    if (widths.len != title_advances.len) return error.InvalidOutput;
    if (active_index) |index| if (index >= widths.len) return error.InvalidTab;
    var natural: f32 = 0;
    for (title_advances, widths) |advance, *width| {
        if (!std.math.isFinite(advance) or advance < 0) return error.InvalidGeometry;
        width.* = naturalWidth(advance);
        natural += width.*;
    }
    const gaps = if (widths.len > 0) @as(f32, @floatFromInt(widths.len - 1)) * gap else 0;
    natural += gaps;
    const budget = available;
    const full_total = @as(f32, @floatFromInt(widths.len)) * compact + gaps;
    var floor_total = gaps;
    for (0..widths.len) |index| floor_total += floorWidth(index, active_index);
    var mode: Mode = .normal;
    var content = natural;
    var viewport = budget;
    if (natural <= budget and widths.len != 0) {
        // Fill the track evenly when possible. Reserve long hostnames
        // before distributing the remaining space to short titles.
        const share = @min(if (widths.len == 1) preferred else maximum, (budget - gaps) / @as(f32, @floatFromInt(widths.len)));
        var wanted: f32 = 0;
        for (widths) |width| wanted += @max(0, share - width);
        if (wanted > 0) {
            const factor = @min(1, (budget - natural) / wanted);
            for (widths) |*width| width.* += @max(0, share - width.*) * factor;
            content = @min(budget, natural + wanted);
        }
    } else if (natural > budget) {
        if (full_total <= budget) {
            // First stage: every tab keeps its whole control set and gives up
            // only the flexible part of its natural width.
            mode = .compressed;
            const remaining = budget - full_total;
            const flexibility = natural - full_total;
            for (widths) |*width| width.* = compact + (width.* - compact) * remaining / flexibility;
            content = budget;
        } else if (floor_total <= budget) {
            // Second stage: shrink inactive titles first. Both states
            // reserve the same space for the close button on hover.
            mode = .compressed;
            const remaining = budget - floor_total;
            const flexibility = full_total - floor_total;
            const amount = if (flexibility > 0) remaining / flexibility else 1;
            for (widths, 0..) |*width, index| {
                const floor = floorWidth(index, active_index);
                width.* = floor + (compact - floor) * amount;
            }
            content = budget;
        } else {
            // Scrolling never bounces back to natural width: the cap keeps a
            // readable prefix and more tabs visible at once.
            mode = .overflow;
            content = gaps;
            for (title_advances, widths, 0..) |advance, *width, index| {
                width.* = std.math.clamp(advance + chrome, floorWidth(index, active_index), overflow_maximum);
                content += width.*;
            }
            viewport = @max(0, budget - 88);
        }
    }
    const offset = if (mode == .overflow) std.math.clamp(requested_offset, 0, @max(0, content - viewport)) else 0;
    return .{ .mode = mode, .viewport = viewport, .content = content, .offset = offset, .can_scroll_left = offset > 0, .can_scroll_right = offset < @max(0, content - viewport) };
}

fn floorWidth(index: usize, active_index: ?usize) f32 {
    if (active_index) |active| if (active == index) return compact;
    return minimum;
}

/// Use for explicit activation, rename and resize. Output-only status changes
/// should retain Result.offset so background traffic never steals scrolling.
pub fn reveal(layout: Result, widths: []const f32, index: usize) !f32 {
    if (index >= widths.len) return error.InvalidTab;
    if (layout.mode != .overflow) return 0;
    var left: f32 = 0;
    for (widths[0..index]) |width| left += width + gap;
    const right = left + widths[index];
    var offset = layout.offset;
    if (left < offset) offset = left else if (right > offset + layout.viewport) offset = right - layout.viewport;
    return std.math.clamp(offset, 0, @max(0, layout.content - layout.viewport));
}

test "header budgets follow logical card width at default and compact sizes" {
    var widths: [3]f32 = undefined;
    for ([_]struct { header: f32, budget: f32 }{ .{ .header = 1424, .budget = 1102 }, .{ .header = 1169, .budget = 847 }, .{ .header = 1008, .budget = 686 }, .{ .header = 844, .budget = 522 } }) |sample| {
        const layout = try calculate(sample.header, &.{ 72, 84, 47 }, &widths, 0, null);
        try std.testing.expectEqual(Mode.normal, layout.mode);
        try std.testing.expectEqual(sample.budget, layout.viewport);
        const share = @min(maximum, (sample.budget - 2 * gap) / 3);
        for (widths) |width| try std.testing.expectApproxEqAbs(share, width, 0.001);
        try std.testing.expectApproxEqAbs(3 * share + 2 * gap, layout.content, 0.001);
    }
}

test "compression keeps the active title readable before scrolling" {
    const advances = [_]f32{ 124, 104, 84, 64, 44 };
    var widths: [advances.len]f32 = undefined;
    // First stage: natural widths down to 112 with room for every control.
    const full = try calculate(910, &advances, &widths, 80, null);
    try std.testing.expectEqual(Mode.compressed, full.mode);
    try std.testing.expectEqual(@as(f32, 0), full.offset);
    var sum: f32 = 0;
    for (widths) |width| {
        try std.testing.expect(width >= compact and width <= maximum);
        sum += width;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 588), sum + 4 * gap, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 588), full.content, 0.001);

    // Second stage: inactive tabs drop to the
    // 92pt floor, while the selected tab keeps the full-control width.
    const narrow = try calculate(850, &advances, &widths, 80, 2);
    try std.testing.expectEqual(Mode.compressed, narrow.mode);
    try std.testing.expectEqual(@as(f32, 0), narrow.offset);
    sum = 0;
    for (widths, 0..) |width, index| {
        sum += width;
        if (index == 2) {
            try std.testing.expectEqual(compact, width);
        } else {
            try std.testing.expect(width >= minimum and width < compact);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f32, 528), sum + 4 * gap, 0.001);
}

test "overflow keeps the compressed cap instead of restoring natural width" {
    const advances = [_]f32{ 100, 100, 100, 100, 100, 100, 100, 20 };
    var widths: [advances.len]f32 = undefined;
    const overflow = try calculate(844, &advances, &widths, 0, 0);
    try std.testing.expectEqual(Mode.overflow, overflow.mode);
    try std.testing.expectEqual(@as(f32, 434), overflow.viewport);
    // Seven long titles stay at the compressed cap; the short one keeps its
    // own narrow width instead of padding out to a natural 112pt segment.
    try std.testing.expectEqualSlices(f32, &.{ 128, 128, 128, 128, 128, 128, 128, 92 }, &widths);
    try std.testing.expectApproxEqAbs(@as(f32, 1016), overflow.content, 0.001);
    try std.testing.expect(!overflow.can_scroll_left and overflow.can_scroll_right);
    const end = try calculate(844, &advances, &widths, 9999, 0);
    try std.testing.expect(end.can_scroll_left and !end.can_scroll_right);
    try std.testing.expectEqual(end.offset, try reveal(overflow, &widths, advances.len - 1));
    try std.testing.expectEqual(@as(f32, 0), try reveal(end, &widths, 0));
}

test "an active tab keeps its full-control floor once the strip scrolls" {
    var widths: [3]f32 = undefined;
    const layout = try calculateBudget(0, &.{ 10, 10, 10 }, &widths, 0, 1);
    try std.testing.expectEqual(Mode.overflow, layout.mode);
    try std.testing.expectEqual(compact, widths[1]);
    try std.testing.expectEqual(minimum, widths[0]);
    try std.testing.expectEqual(minimum, widths[2]);
    try std.testing.expectEqual(@as(f32, 0), layout.viewport);
}
test "one short name and one extra long name both leave draggable track space" {
    var widths: [1]f32 = undefined;
    _ = try calculateBudget(1200, &.{40}, &widths, 0, 0);
    try std.testing.expectEqual(preferred, widths[0]);
    _ = try calculateBudget(1200, &.{800}, &widths, 0, 0);
    try std.testing.expectEqual(maximum, widths[0]);
}
