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
pub const TabMetric = struct {
    advance: f32,
    extra_chrome: f32 = 0,
};
/// Floor for a regular tab: icon slot (28pt), short title (22pt) and reserved
/// close slot (26pt). Keeps click and drag-to-group hit zones reliable.
pub const minimum: f32 = 76;
/// Active tab protection floor during tight compression. Never exceeds a tab's
/// own natural width, so short active titles stay compact.
pub const compact: f32 = 104;
/// Upper cap for content-adaptive tabs in normal mode so a single long title
/// cannot dominate the strip or crowd out draggable titlebar space.
pub const maximum: f32 = 260;
/// Cap used once the strip overflows into horizontal scrolling.
pub const overflow_maximum: f32 = 144;
pub const gap: f32 = 3;
/// Title left inset (28) plus reserved close slot (26) plus 2pt rounding safety.
pub const chrome: f32 = 56;
/// Extra horizontal chrome carried by a stacked group tab icon slot (38 - 28).
pub const group_extra_chrome: f32 = 10;

pub fn minimumWidth(extra_chrome: f32) f32 {
    return @min(maximum, minimum + extra_chrome);
}

/// Width a regular tab needs to show its whole title and every control.
pub fn naturalWidth(advance: f32) f32 {
    return naturalWidthWithChrome(advance, 0);
}

/// Width a tab with optional extra chrome (such as a group stack icon) needs
/// to show its whole title and every control.
pub fn naturalWidthWithChrome(advance: f32, extra_chrome: f32) f32 {
    return std.math.clamp(advance + chrome + extra_chrome, minimumWidth(extra_chrome), maximum);
}

/// Until the first native layout supplies the measured track width, allow
/// for traffic lights and toggle (108), six actions + divider (178), and 2pt insets.
pub fn initialBudget(header_width: f32) f32 {
    return @max(0, header_width - 108 - 178 - 4);
}

pub fn calculate(header_width: f32, title_advances: []const f32, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    return calculateBudget(initialBudget(header_width), title_advances, widths, requested_offset, active_index);
}

pub fn calculateBudget(available: f32, title_advances: []const f32, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    return calculateBudgetGeneric(available, title_advances, widths, requested_offset, active_index);
}

pub fn calculateMetrics(header_width: f32, metrics: []const TabMetric, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    return calculateBudgetMetrics(initialBudget(header_width), metrics, widths, requested_offset, active_index);
}

pub fn calculateBudgetMetrics(available: f32, metrics: []const TabMetric, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    return calculateBudgetGeneric(available, metrics, widths, requested_offset, active_index);
}

fn itemAdvance(item: anytype) f32 {
    return if (@TypeOf(item) == f32) item else item.advance;
}

fn itemExtraChrome(item: anytype) f32 {
    return if (@TypeOf(item) == f32) 0 else item.extra_chrome;
}

fn calculateBudgetGeneric(available: f32, items: anytype, widths: []f32, requested_offset: f32, active_index: ?usize) !Result {
    if (!std.math.isFinite(available) or available < 0 or !std.math.isFinite(requested_offset)) return error.InvalidGeometry;
    if (widths.len != items.len) return error.InvalidOutput;
    if (active_index) |index| if (index >= widths.len) return error.InvalidTab;
    var natural: f32 = 0;
    const gaps = if (widths.len > 0) @as(f32, @floatFromInt(widths.len - 1)) * gap else 0;
    var floor_total = gaps;
    for (items, widths, 0..) |item, *width, index| {
        const advance = itemAdvance(item);
        const extra = itemExtraChrome(item);
        if (!std.math.isFinite(advance) or advance < 0 or !std.math.isFinite(extra) or extra < 0) return error.InvalidGeometry;
        width.* = naturalWidthWithChrome(advance, extra);
        natural += width.*;
        floor_total += floorWidthFor(index, active_index, width.*, extra);
    }
    natural += gaps;
    const budget = available;
    var mode: Mode = .normal;
    var content = natural;
    var viewport = budget;
    if (natural > budget) {
        if (floor_total <= budget) {
            // Water-filling compression: lower a shared title cap from the top
            // so the longest tabs trim first while short titles remain intact.
            // Below `compact`, inactive tabs yield down to `minimum` while the
            // active tab keeps its readable prefix (never exceeding natural).
            mode = .compressed;
            var lo: f32 = minimum;
            var hi: f32 = maximum;
            for (0..32) |_| {
                const mid = lo + (hi - lo) * 0.5;
                var total = gaps;
                for (items, widths, 0..) |item, natural_width, index| {
                    const extra = itemExtraChrome(item);
                    const floor = floorWidthFor(index, active_index, natural_width, extra);
                    total += std.math.clamp(mid + extra, floor, natural_width);
                }
                if (total > budget) hi = mid else lo = mid;
            }
            content = gaps;
            for (items, widths, 0..) |item, *width, index| {
                const extra = itemExtraChrome(item);
                const floor = floorWidthFor(index, active_index, width.*, extra);
                width.* = std.math.clamp(lo + extra, floor, width.*);
                content += width.*;
            }
        } else {
            // Scrolling keeps wide titles capped so more tabs stay visible at
            // once, while short titles retain their own compact widths.
            mode = .overflow;
            content = gaps;
            for (items, widths, 0..) |item, *width, index| {
                const extra = itemExtraChrome(item);
                const natural_width = width.*;
                const floor = floorWidthFor(index, active_index, natural_width, extra);
                const cap = @min(maximum, overflow_maximum + extra);
                width.* = std.math.clamp(natural_width, floor, cap);
                content += width.*;
            }
            viewport = @max(0, budget - 88);
        }
    }
    const offset = if (mode == .overflow) std.math.clamp(requested_offset, 0, @max(0, content - viewport)) else 0;
    return .{ .mode = mode, .viewport = viewport, .content = content, .offset = offset, .can_scroll_left = offset > 0, .can_scroll_right = offset < @max(0, content - viewport) };
}

fn floorWidthFor(index: usize, active_index: ?usize, natural_width: f32, extra_chrome: f32) f32 {
    if (active_index) |active| if (active == index) return @min(natural_width, @min(maximum, compact + extra_chrome));
    return minimumWidth(extra_chrome);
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

test "normal mode fits each tab to its title without inflating short tabs" {
    var widths: [3]f32 = undefined;
    const advances = [_]f32{ 16, 84, 240 };
    for ([_]struct { header: f32, budget: f32 }{ .{ .header = 1428, .budget = 1138 }, .{ .header = 1173, .budget = 883 }, .{ .header = 1012, .budget = 722 }, .{ .header = 848, .budget = 558 } }) |sample| {
        const layout = try calculate(sample.header, &advances, &widths, 0, 0);
        try std.testing.expectEqual(Mode.normal, layout.mode);
        try std.testing.expectEqual(sample.budget, layout.viewport);
        try std.testing.expectEqualSlices(f32, &.{ 76, 140, 260 }, &widths);
        try std.testing.expectApproxEqAbs(@as(f32, 76 + 140 + 260 + 2 * gap), layout.content, 0.001);
    }
}

test "group tabs account for extra icon chrome without truncating titles" {
    var widths: [3]f32 = undefined;
    const metrics = [_]TabMetric{
        .{ .advance = 12, .extra_chrome = 0 },
        .{ .advance = 12, .extra_chrome = group_extra_chrome },
        .{ .advance = 60, .extra_chrome = group_extra_chrome },
    };
    const layout = try calculateBudgetMetrics(800, &metrics, &widths, 0, 1);
    try std.testing.expectEqual(Mode.normal, layout.mode);
    try std.testing.expectEqualSlices(f32, &.{ 76, 86, 126 }, &widths);
}

test "water-filling compression trims the longest tabs first and protects short and active titles" {
    // Natural widths: [76, 104, 138, 178, 260], gaps = 12, natural total = 768.
    const advances = [_]f32{ 14, 48, 82, 122, 220 };
    var widths: [advances.len]f32 = undefined;

    // Shed 68pt: only the 260pt peak trims down to 192pt; all shorter tabs stay untouched.
    const peak_trim = try calculateBudget(700, &advances, &widths, 80, 2);
    try std.testing.expectEqual(Mode.compressed, peak_trim.mode);
    try std.testing.expectEqual(@as(f32, 0), peak_trim.offset);
    try std.testing.expectApproxEqAbs(@as(f32, 76), widths[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 104), widths[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 138), widths[2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 178), widths[3], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 192), widths[4], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 700), peak_trim.content, 0.01);

    // Tight compression: active tab (index 2) holds its 104pt readable prefix
    // while inactive tabs yield smoothly toward 76pt and the short tab stays intact.
    const tight = try calculateBudget(480, &advances, &widths, 80, 2);
    try std.testing.expectEqual(Mode.compressed, tight.mode);
    try std.testing.expectEqual(@as(f32, 0), tight.offset);
    try std.testing.expectApproxEqAbs(@as(f32, 76), widths[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 104), widths[2], 0.01);
    for ([_]usize{ 1, 3, 4 }) |index| {
        try std.testing.expect(widths[index] >= minimum and widths[index] < compact);
        try std.testing.expectApproxEqAbs(widths[1], widths[index], 0.01);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 480), tight.content, 0.01);
}

test "overflow caps wide tabs while keeping short tabs compact without inflating active short titles" {
    const advances = [_]f32{ 120, 120, 120, 120, 120, 120, 120, 14 };
    var widths: [advances.len]f32 = undefined;
    const overflow = try calculate(800, &advances, &widths, 0, 7);
    try std.testing.expectEqual(Mode.overflow, overflow.mode);
    try std.testing.expectEqual(@as(f32, 422), overflow.viewport);
    // Seven long titles cap at 144pt; the active short title stays 76pt instead of inflating to 104pt.
    try std.testing.expectEqualSlices(f32, &.{ 144, 144, 144, 144, 144, 144, 144, 76 }, &widths);
    try std.testing.expectApproxEqAbs(@as(f32, 7 * 144 + 76 + 7 * gap), overflow.content, 0.001);
    try std.testing.expect(!overflow.can_scroll_left and overflow.can_scroll_right);
    const end = try calculate(800, &advances, &widths, 9999, 7);
    try std.testing.expect(end.can_scroll_left and !end.can_scroll_right);
    try std.testing.expectEqual(end.offset, try reveal(overflow, &widths, advances.len - 1));
    try std.testing.expectEqual(@as(f32, 0), try reveal(end, &widths, 0));
}

test "short active tab never inflates past its natural width when strip scrolls" {
    var widths: [3]f32 = undefined;
    const layout = try calculateBudget(0, &.{ 10, 10, 100 }, &widths, 0, 1);
    try std.testing.expectEqual(Mode.overflow, layout.mode);
    try std.testing.expectEqual(minimum, widths[0]);
    try std.testing.expectEqual(minimum, widths[1]);
    try std.testing.expectEqual(overflow_maximum, widths[2]);
    try std.testing.expectEqual(@as(f32, 0), layout.viewport);
}

test "one short name stays compact and one extra long name caps cleanly" {
    var widths: [1]f32 = undefined;
    _ = try calculateBudget(1200, &.{20}, &widths, 0, 0);
    try std.testing.expectEqual(minimum, widths[0]);
    _ = try calculateBudget(1200, &.{800}, &widths, 0, 0);
    try std.testing.expectEqual(maximum, widths[0]);
}
