//! Geometry contract for the opt-in native inline attachment pipeline.
//!
//! No source replacement or synthetic glyph. A client passes the exact
//! immutable fragments it will paint (tokens may refer to retained native
//! glyph runs or vector paths). Layout, mouse hit, caret, range/AX and paint
//! consumers all use one plan. This module does not yet change Textarea.
const std = @import("std");
const coordinates = @import("text_coordinates.zig");
const grapheme = @import("grapheme.zig");
const Allocator = std.mem.Allocator;

pub const CaretStop = coordinates.CaretStop;
pub const VisualLine = coordinates.VisualLine;
pub const BoundaryCursor = grapheme.BoundaryCursor;

pub const Range = struct {
    start: usize,
    end: usize,

    pub fn intersects(self: Range, other: Range) bool {
        return @max(self.start, other.start) < @min(self.end, other.end);
    }
};
pub const Key = struct { revision: u64, line_start: usize };
pub const Break = enum { forbidden, emergency, preferred };
pub const Size = struct { advance: f32, ascent: f32, descent: f32 };
pub const Rect = struct { x: f32, y: f32, width: f32, height: f32 };
pub const Object = struct {
    size: Size,
    /// A real mouse press reveals the source at this canonical grapheme
    /// boundary, never sets the caret to a generated/display byte index.
    edit_at: usize,
};
pub const Fragment = struct {
    /// Relative to the caller's original physical line, no trailing LF.
    source: Range,
    paint_token: u64,
    wrap_after: Break = .forbidden,
    body: union(enum) { text: coordinates.VisualLine, object: Object },

    fn size(self: Fragment) Size {
        return switch (self.body) {
            .text => |t| .{ .advance = t.width, .ascent = t.ascent, .descent = t.descent },
            .object => |o| o.size,
        };
    }
};

pub const Options = struct {
    width: f32,
    min_ascent: f32,
    min_descent: f32,
    leading: f32,
    /// The caller has verified physical source ends in CR immediately
    /// before a canonical LF outside this physical-line slice. CR is
    /// included in the final row's source range, not a paint fragment or
    /// real caret stop inside the document's CRLF grapheme.
    trailing_crlf_cr: bool = false,
};

pub const Interaction = struct {
    caret: ?usize = null,
    anchor: ?usize = null,
    composing: ?Range = null,
};

/// A caret at an outside edge is a valid opaque placement. Any caret inside,
/// explicit selection intersecting the object or IME replacement inside it
/// requires source mode for that object before the next layout/render pass.
pub fn sourceRequired(object: Range, action: Interaction) bool {
    if (action.composing) |marked| {
        if (object.intersects(marked) or (marked.start == marked.end and
            marked.start > object.start and marked.start < object.end)) return true;
    }
    const caret = action.caret orelse return false;
    if (caret > object.start and caret < object.end) return true;
    const anchor = action.anchor orelse caret;
    const selection: Range = .{ .start = @min(caret, anchor), .end = @max(caret, anchor) };
    return selection.start < selection.end and object.intersects(selection);
}

pub const Placement = struct {
    source: Range,
    paint_token: u64,
    row: usize,
    baseline: f32,
    rect: Rect,
    body: union(enum) {
        text: Range, // absolute index into the Plan's owned text caret array
        object: usize, // exact canonical source point for entering the object
    },
};

pub const Row = struct {
    source: Range,
    placements: Range,
    top: f32,
    baseline: f32,
    width: f32,
    height: f32,
};

pub const Hit = struct {
    /// Geometry boundary for normal left/right and selection operations.
    caret: coordinates.TextPosition,
    /// A click on visible native ink may request editing at this point.
    edit_at: ?usize = null,
    /// Whole canonical source range read by accessibility.
    object: ?Range = null,
};

pub const Caret = struct { row: usize, x: f32, top: f32, height: f32 };
pub const Coverage = struct { source: Range, rect: Rect };

pub const Plan = struct {
    allocator: Allocator,
    key: Key,
    rows: []const Row,
    placements: []const Placement,
    text_carets: []const coordinates.CaretStop,
    height: f32,

    pub fn deinit(self: Plan) void {
        self.allocator.free(self.rows);
        self.allocator.free(self.placements);
        self.allocator.free(self.text_carets);
    }

    pub fn toDocument(self: Plan, local: usize) ?usize {
        if (local > self.placements[self.placements.len - 1].source.end) return null;
        return self.key.line_start + local;
    }

    /// Row boundaries are a prefix of exact heights, not split-line guesses.
    pub fn rowAtY(self: Plan, y: f32) ?usize {
        if (!std.math.isFinite(y)) return null;
        const rows = self.rows;
        const bounded_y = @max(0, y);
        if (bounded_y >= self.height) return rows.len - 1;
        var lo: usize = 0;
        var hi: usize = rows.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (bounded_y < rows[mid].top + rows[mid].height) hi = mid else lo = mid + 1;
        }
        return @min(lo, rows.len - 1);
    }

    pub fn hit(self: Plan, x: f32, y: f32) ?Hit {
        if (!std.math.isFinite(x)) return null;
        const row_index = self.rowAtY(y) orelse return null;
        const row = self.rows[row_index];
        const pieces = self.placements[row.placements.start..row.placements.end];
        var lo: usize = 0;
        var hi: usize = pieces.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const rect = pieces[mid].rect;
            if (x <= rect.x + rect.width) hi = mid else lo = mid + 1;
        }
        const found = pieces[@min(lo, pieces.len - 1)];
        switch (found.body) {
            .text => |span| {
                const nearest = self.shape(found, span).xToPosition(.{ .value = x - found.rect.x });
                return .{ .caret = .{
                    .byte = .{ .value = found.source.start + nearest.byte.value },
                    .affinity = nearest.affinity,
                } };
            },
            .object => |edit_at| {
                const after = x >= found.rect.x + found.rect.width / 2;
                const inside = x >= found.rect.x and x <= found.rect.x + found.rect.width and
                    y >= found.rect.y and y <= found.rect.y + found.rect.height;
                return .{
                    .caret = .{
                        .byte = .{ .value = if (after) found.source.end else found.source.start },
                        .affinity = if (after) .upstream else .downstream,
                    },
                    .edit_at = if (inside) edit_at else null,
                    .object = if (inside) found.source else null,
                };
            },
        }
    }

    /// A soft-wrap cut has two caret rectangles. Affinity selects its row.
    /// An object has only two external caret boundaries when it is opaque.
    pub fn caret(self: Plan, position: coordinates.TextPosition) ?Caret {
        const byte = position.byte.value;
        var maybe: ?Caret = null;
        for (self.placements) |place| {
            if (byte < place.source.start) break;
            if (byte > place.source.end) continue;
            const local = byte - place.source.start;
            const piece_x: f32 = switch (place.body) {
                .text => |span| block: {
                    const line = self.shape(place, span);
                    const want: coordinates.TextPosition = .{ .byte = .{ .value = local }, .affinity = position.affinity };
                    if (line.positionToCaret(want) catch null) |stop| break :block stop.x.value;
                    for (line.caret_stops) |stop| if (stop.position.byte.value == local) break :block stop.x.value;
                    continue;
                },
                .object => if (byte == place.source.start) 0 else if (byte == place.source.end) place.rect.width else continue,
            };
            const row = self.rows[place.row];
            const value: Caret = .{ .row = place.row, .x = place.rect.x + piece_x, .top = row.top, .height = row.height };
            if (maybe == null) maybe = value;
            if ((position.affinity == .upstream and byte == place.source.end) or
                (position.affinity == .downstream and byte == place.source.start) or
                (byte > place.source.start and byte < place.source.end)) return value;
        }
        return maybe;
    }

    /// Same geometry consumes original source ranges for selection and AX.
    /// Object ink is an atomic frame. Selection revealing its source is a
    /// separate interaction decision handled before the next plan is built.
    pub fn coverage(self: Plan, allocator: Allocator, target: Range) ![]Coverage {
        if (target.start >= target.end or target.end > self.rows[self.rows.len - 1].source.end) return error.InvalidRange;
        var out: std.ArrayList(Coverage) = .empty;
        errdefer out.deinit(allocator);
        for (self.placements) |place| {
            if (place.source.start >= target.end) break;
            if (!place.source.intersects(target)) continue;
            switch (place.body) {
                .object => try out.append(allocator, .{ .source = place.source, .rect = place.rect }),
                .text => |span| {
                    var ranges = self.shape(place, span).selectionSegments();
                    while (ranges.next()) |segment| {
                        const selected: Range = .{ .start = segment.start.value + place.source.start, .end = segment.end.value + place.source.start };
                        if (segment.rect.width > 0 and selected.intersects(target)) {
                            try out.append(allocator, .{
                                .source = selected,
                                .rect = .{ .x = place.rect.x + segment.rect.x, .y = place.rect.y, .width = segment.rect.width, .height = place.rect.height },
                            });
                        }
                    }
                },
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Build the Textarea's existing VisualLine view of this exact row.
    /// Native glyphs are not shaped here; both text and objects contribute
    /// only the carets already established during layout.
    pub fn visualRow(self: Plan, allocator: Allocator, index: usize) !VisualLine {
        if (index >= self.rows.len) return error.InvalidRange;
        const row = self.rows[index];
        var stops: std.ArrayList(CaretStop) = .empty;
        errdefer stops.deinit(allocator);
        for (self.placements[row.placements.start..row.placements.end]) |place| {
            switch (place.body) {
                .text => |span| for (self.text_carets[span.start..span.end]) |stop| {
                    var mapped = stop;
                    mapped.position.byte.value += place.source.start - row.source.start;
                    mapped.x.value += place.rect.x;
                    try appendClippedCaret(allocator, &stops, mapped);
                },
                .object => {
                    try appendClippedCaret(allocator, &stops, .{
                        .position = .{ .byte = .{ .value = place.source.start - row.source.start } },
                        .x = .{ .value = place.rect.x },
                        .strong_direction = .ltr,
                    });
                    try appendClippedCaret(allocator, &stops, .{
                        .position = .{ .byte = .{ .value = place.source.end - row.source.start }, .affinity = .upstream },
                        .x = .{ .value = place.rect.x + place.rect.width },
                        .strong_direction = .ltr,
                    });
                },
            }
        }
        return .{
            .source_start = .{ .value = 0 },
            .source_end = .{ .value = row.source.end - row.source.start },
            .caret_stops = try stops.toOwnedSlice(allocator),
            .width = row.width,
            .ascent = row.baseline - row.top,
            .descent = row.height - (row.baseline - row.top),
        };
    }

    fn appendClippedCaret(a: Allocator, list: *std.ArrayList(CaretStop), item: CaretStop) !void {
        if (list.items.len != 0) {
            const last = list.items[list.items.len - 1];
            if (last.position.byte.value == item.position.byte.value and @abs(last.x.value - item.x.value) < 0.02) return;
        }
        try list.append(a, item);
    }

    fn shape(self: Plan, piece: Placement, span: Range) coordinates.VisualLine {
        return .{
            .source_start = .{ .value = 0 },
            .source_end = .{ .value = piece.source.end - piece.source.start },
            .caret_stops = self.text_carets[span.start..span.end],
            .width = piece.rect.width,
        };
    }
};

const max_source_bytes = 32 * 1024;
const max_fragments = 4096;
const max_objects = 32;
const max_text_carets = 32 * 1024;
const max_height = 65_536.0;
const max_advance = 32_768.0;
const max_box_vertical = 2048.0;

pub const BuildError = Allocator.Error || error{
    InvalidOptions,
    InvalidRange,
    InvalidGeometry,
    BudgetExceeded,
    Unfittable,
    Unbreakable,
    UnsupportedDirection,
};

fn valid(value: f32, min: f32, max: f32) bool {
    return std.math.isFinite(value) and value >= min and value <= max;
}

pub fn build(allocator: Allocator, key: Key, source: []const u8, fragments: []const Fragment, options: Options) BuildError!Plan {
    if (!valid(options.width, 1, max_advance) or !valid(options.min_ascent, 0.5, max_box_vertical) or
        !valid(options.min_descent, 0, max_box_vertical) or !valid(options.leading, 0, max_box_vertical)) return error.InvalidOptions;
    if (source.len > max_source_bytes or fragments.len > max_fragments) return error.BudgetExceeded;
    if (source.len == 0 or fragments.len == 0 or key.line_start > std.math.maxInt(usize) - source.len or
        !std.unicode.utf8ValidateSlice(source) or std.mem.indexOfScalar(u8, source, '\n') != null) return error.InvalidRange;
    const contents_end = if (options.trailing_crlf_cr) blk: {
        if (source.len < 2 or source[source.len - 1] != '\r') return error.InvalidRange;
        break :blk source.len - 1;
    } else source.len;
    if (std.mem.indexOfScalar(u8, source[0..contents_end], '\r') != null) return error.InvalidRange;
    const advances = try allocator.alloc(f64, fragments.len + 1);
    defer allocator.free(advances);
    advances[0] = 0;

    var object_count: usize = 0;
    var caret_count: usize = 0;
    var prev_end: usize = 0;
    var boundary = grapheme.BoundaryCursor.init(source[0..contents_end]);
    for (fragments, 0..) |fragment, i| {
        const range = fragment.source;
        if (range.start != prev_end or range.end <= range.start or range.end > contents_end) return error.InvalidRange;
        const size = fragment.size();
        if (!valid(size.advance, 0, max_advance) or !valid(size.ascent, 0, max_box_vertical) or !valid(size.descent, 0, max_box_vertical) or
            size.ascent + size.descent <= 0) return error.InvalidGeometry;
        if (size.advance > options.width) return error.Unfittable;
        advances[i + 1] = advances[i] + @as(f64, size.advance);
        switch (fragment.body) {
            .object => |object| {
                object_count += 1;
                if (object_count > max_objects) return error.BudgetExceeded;
                if (size.advance <= 0 or object.edit_at <= range.start or object.edit_at >= range.end) return error.InvalidRange;
                try advanceBoundary(&boundary, &prev_end, object.edit_at);
            },
            .text => |shape| {
                if (shape.base_direction != .ltr) return error.UnsupportedDirection;
                if (shape.source_start.value != 0 or shape.source_end.value != range.end - range.start) return error.InvalidRange;
                if (shape.caret_stops.len < 2 or shape.caret_stops.len > max_text_carets - caret_count) return error.BudgetExceeded;
                const first = shape.caret_stops[0];
                const last = shape.caret_stops[shape.caret_stops.len - 1];
                if (first.position.byte.value != 0 or last.position.byte.value != range.end - range.start or
                    @abs(first.x.value) > 0.02 or @abs(last.x.value - size.advance) > 0.02) return error.InvalidGeometry;
                var prev_x: f32 = 0;
                for (shape.caret_stops) |stop| {
                    if (stop.strong_direction != .ltr) return error.UnsupportedDirection;
                    if (stop.position.byte.value > range.end - range.start or !valid(stop.x.value, prev_x, size.advance + 0.02) or
                        range.start + stop.position.byte.value < prev_end) return error.InvalidGeometry;
                    const wanted = range.start + stop.position.byte.value;
                    if (wanted != prev_end) {
                        if (boundary.next(prev_end) != wanted) return error.InvalidRange;
                        prev_end = wanted;
                    }
                    prev_x = stop.x.value;
                }
                caret_count += shape.caret_stops.len;
            },
        }
        try advanceBoundary(&boundary, &prev_end, range.end);
    }
    if (prev_end != contents_end) return error.InvalidRange;

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(allocator);
    const places = try allocator.alloc(Placement, fragments.len);
    errdefer allocator.free(places);
    const carets = try allocator.alloc(coordinates.CaretStop, caret_count);
    errdefer allocator.free(carets);
    var carets_used: usize = 0;
    var first: usize = 0;
    var top: f32 = 0;
    while (first < fragments.len) {
        const proposed = fitEnd(advances, first, options.width);
        if (proposed == first) return error.Unfittable;
        const end = chooseBreak(fragments, first, proposed) orelse return error.Unbreakable;
        var ascent = options.min_ascent;
        var descent = options.min_descent;
        for (fragments[first..end]) |fragment| {
            const size = fragment.size();
            ascent = @max(ascent, size.ascent);
            descent = @max(descent, size.descent);
        }
        const baseline = top + options.leading / 2 + ascent;
        const height = ascent + descent + options.leading;
        if (top + height > max_height) return error.BudgetExceeded;
        const row = rows.items.len;
        try rows.append(allocator, .{
            .source = .{ .start = fragments[first].source.start, .end = if (end == fragments.len) source.len else fragments[end - 1].source.end },
            .placements = .{ .start = first, .end = end },
            .top = top,
            .baseline = baseline,
            .width = @floatCast(advances[end] - advances[first]),
            .height = height,
        });
        for (first..end) |i| {
            const fragment = fragments[i];
            const size = fragment.size();
            places[i] = .{
                .source = fragment.source,
                .paint_token = fragment.paint_token,
                .row = row,
                .baseline = baseline,
                .rect = .{
                    .x = @floatCast(advances[i] - advances[first]),
                    .y = baseline - size.ascent,
                    .width = size.advance,
                    .height = size.ascent + size.descent,
                },
                .body = switch (fragment.body) {
                    .object => |object| .{ .object = object.edit_at },
                    .text => |t| scope: {
                        const begin = carets_used;
                        carets_used += t.caret_stops.len;
                        @memcpy(carets[begin..carets_used], t.caret_stops);
                        break :scope .{ .text = .{ .start = begin, .end = carets_used } };
                    },
                },
            };
        }
        first = end;
        top += height;
    }
    return .{
        .allocator = allocator,
        .key = key,
        .rows = try rows.toOwnedSlice(allocator),
        .placements = places,
        .text_carets = carets,
        .height = top,
    };
}

fn advanceBoundary(cursor: *grapheme.BoundaryCursor, prior: *usize, requested: usize) error{InvalidRange}!void {
    if (requested < prior.*) return error.InvalidRange;
    while (prior.* < requested) prior.* = cursor.next(prior.*);
    if (prior.* != requested) return error.InvalidRange;
}

fn fitEnd(advances: []const f64, first: usize, width: f32) usize {
    const cap = advances[first] + @as(f64, width);
    var left = first + 1;
    var right = advances.len;
    while (left < right) {
        const mid = left + (right - left) / 2;
        if (advances[mid] <= cap) left = mid + 1 else right = mid;
    }
    return left - 1;
}

fn chooseBreak(fragments: []const Fragment, first: usize, proposed: usize) ?usize {
    if (proposed == fragments.len) return proposed;
    var emergency: ?usize = null;
    var cut = proposed;
    while (cut > first) : (cut -= 1) {
        switch (fragments[cut - 1].wrap_after) {
            .preferred => return cut,
            .emergency => if (emergency == null) {
                emergency = cut;
            },
            .forbidden => {},
        }
    }
    return emergency;
}

const testing = std.testing;
const probe_line = "前$\\frac{j}{x}$右🙂";
const probe_start = "前".len;
const probe_end = "前$\\frac{j}{x}$".len;
const preferred: Break = .preferred;

fn makeStop(byte: usize, x: f32) coordinates.CaretStop {
    return .{ .position = .{ .byte = .{ .value = byte } }, .x = .{ .value = x }, .strong_direction = .ltr };
}

fn fixtureText(start: usize, end: usize, stops: []const coordinates.CaretStop, height: Size, wrap_after: Break) Fragment {
    return .{
        .source = .{ .start = start, .end = end },
        .paint_token = @intCast(start + 1),
        .wrap_after = wrap_after,
        .body = .{ .text = .{
            .source_start = .{ .value = 0 },
            .source_end = .{ .value = end - start },
            .caret_stops = stops,
            .width = height.advance,
            .ascent = height.ascent,
            .descent = height.descent,
        } },
    };
}

fn viewOptions(width: f32) Options {
    return .{ .width = width, .min_ascent = 12, .min_descent = 4, .leading = 2 };
}

const left_stops = [_]coordinates.CaretStop{ makeStop(0, 0), makeStop(3, 15) };
const right_stops = [_]coordinates.CaretStop{ makeStop(0, 0), makeStop(3, 15), makeStop(7, 35) };
const sample = [_]Fragment{
    fixtureText(0, probe_start, &left_stops, .{ .advance = 15, .ascent = 12, .descent = 5 }, preferred),
    .{
        .source = .{ .start = probe_start, .end = probe_end },
        .paint_token = 77,
        .wrap_after = preferred,
        .body = .{ .object = .{ .size = .{ .advance = 42, .ascent = 23, .descent = 12 }, .edit_at = probe_start + 1 } },
    },
    fixtureText(probe_end, probe_line.len, &right_stops, .{ .advance = 35, .ascent = 14, .descent = 6 }, .forbidden),
};

test "native inline attachment lays out CJK formula emoji with exact source and one shared baseline" {
    const key: Key = .{ .revision = 7, .line_start = 128 };
    const plan = try build(testing.allocator, key, probe_line, &sample, viewOptions(120));
    defer plan.deinit();
    try testing.expectEqual(key, plan.key);
    try testing.expectEqual(@as(usize, 1), plan.rows.len);
    const row = plan.rows[0];
    try testing.expectEqual(@as(f32, 24), row.baseline);
    try testing.expectEqual(@as(f32, 37), row.height);
    try testing.expectEqual(@as(f32, 92), row.width);
    try testing.expectEqual(@as(f32, 12), plan.placements[0].rect.y);
    try testing.expectEqual(@as(f32, 10), plan.placements[2].rect.y);
    for (plan.placements) |p| try testing.expectEqual(row.baseline, p.baseline);
    const object = plan.placements[1];
    try testing.expectEqual(@as(u64, 77), object.paint_token);
    try testing.expectEqual(Rect{ .x = 15, .y = 1, .width = 42, .height = 35 }, object.rect);
    const at_left = plan.hit(17, 20).?;
    const at_right = plan.hit(50, 20).?;
    try testing.expectEqual(probe_start, at_left.caret.byte.value);
    try testing.expectEqual(probe_end, at_right.caret.byte.value);
    try testing.expectEqual(probe_start + 1, at_left.edit_at.?);
    try testing.expectEqual(probe_start + 1, at_right.edit_at.?);
    try testing.expectEqual(Range{ .start = probe_start, .end = probe_end }, at_left.object.?);
    try testing.expectEqual(@as(?usize, null), plan.hit(30, 0).?.edit_at);
    try testing.expectEqual(@as(?Range, null), plan.hit(70, 24).?.object);
    try testing.expectEqual(plan.toDocument(probe_start + 1).?, 128 + probe_start + 1);
    try testing.expectEqual(plan.hit(72, 20).?.caret.byte.value, probe_end + 3);
    try testing.expectEqual(@as(?Caret, null), plan.caret(.{ .byte = .{ .value = probe_start + 1 } }));
    const cover = try plan.coverage(testing.allocator, .{ .start = probe_start + 1, .end = probe_end - 1 });
    defer testing.allocator.free(cover);
    try testing.expectEqual(@as(usize, 1), cover.len);
    try testing.expectEqual(object.rect, cover[0].rect);
    try testing.expectEqual(object.source, cover[0].source);
    try testing.expectEqualStrings(probe_line, "前$\\frac{j}{x}$右🙂");
}

test "native inline attachment wraps atomically and exact affinity picks both sides of a wrap" {
    const plan = try build(testing.allocator, .{ .revision = 1, .line_start = 0 }, probe_line, &sample, viewOptions(54));
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 3), plan.rows.len);
    try testing.expectEqual(@as(f32, 19), plan.rows[0].height);
    try testing.expectEqual(@as(f32, 19), plan.rows[1].top);
    try testing.expectEqual(@as(f32, 56), plan.rows[2].top);
    try testing.expectEqual(@as(?usize, 0), plan.rowAtY(0));
    try testing.expectEqual(@as(?usize, 1), plan.rowAtY(19));
    try testing.expectEqual(@as(?usize, 2), plan.rowAtY(56));
    try testing.expectEqual(@as(?usize, 2), plan.rowAtY(133));
    try testing.expect(plan.rowAtY(std.math.nan(f32)) == null);
    const leading = plan.caret(.{ .byte = .{ .value = probe_start }, .affinity = .upstream }).?;
    const trailing = plan.caret(.{ .byte = .{ .value = probe_start }, .affinity = .downstream }).?;
    try testing.expectEqual(@as(usize, 0), leading.row);
    try testing.expectEqual(@as(f32, 15), leading.x);
    try testing.expectEqual(@as(usize, 1), trailing.row);
    try testing.expectEqual(@as(f32, 0), trailing.x);
    const start = plan.placements[1].rect;
    const h = plan.hit(start.x + start.width * 0.8, start.y + start.height / 2).?;
    try testing.expectEqual(probe_end, h.caret.byte.value);
    try testing.expectEqual(probe_start + 1, h.edit_at.?);
}

test "native inline attachment raw reveal checks actual caret selection and IME intersection" {
    const object = sample[1].source;
    try testing.expect(!sourceRequired(object, .{ .caret = object.start }));
    try testing.expect(!sourceRequired(object, .{ .caret = object.end }));
    try testing.expect(sourceRequired(object, .{ .caret = object.start + 1 }));
    try testing.expect(sourceRequired(object, .{ .anchor = object.end, .caret = object.start }));
    try testing.expect(sourceRequired(object, .{ .anchor = 0, .caret = probe_line.len }));
    try testing.expect(!sourceRequired(object, .{ .anchor = 0, .caret = object.start }));
    try testing.expect(sourceRequired(object, .{ .composing = .{ .start = object.start + 1, .end = object.start + 1 } }));
    try testing.expect(!sourceRequired(object, .{ .composing = .{ .start = object.end, .end = probe_line.len } }));
}

test "native inline attachment fails closed instead of distorting bidi or unfit or split UTF8" {
    const key: Key = .{ .revision = 1, .line_start = 0 };
    try testing.expectError(error.Unfittable, build(testing.allocator, key, probe_line, &sample, viewOptions(40)));
    var no_break = sample;
    no_break[0].wrap_after = .forbidden;
    try testing.expectError(error.Unbreakable, build(testing.allocator, key, probe_line, &no_break, viewOptions(54)));
    no_break[0].wrap_after = .emergency;
    var emergency = try build(testing.allocator, key, probe_line, &no_break, viewOptions(54));
    defer emergency.deinit();
    try testing.expectEqual(@as(usize, 3), emergency.rows.len);

    var bidi = sample;
    bidi[2].body.text.base_direction = .rtl;
    try testing.expectError(error.UnsupportedDirection, build(testing.allocator, key, probe_line, &bidi, viewOptions(120)));
    var split = sample;
    split[2].body.text.caret_stops = &.{ makeStop(0, 0), makeStop(4, 20), makeStop(7, 35) };
    try testing.expectError(error.InvalidRange, build(testing.allocator, key, probe_line, &split, viewOptions(120)));
    split[2].body.text.caret_stops = &.{ makeStop(0, 0), makeStop(7, 35) }; // silently skipped valid caret
    try testing.expectError(error.InvalidRange, build(testing.allocator, key, probe_line, &split, viewOptions(120)));
    split = sample;
    split[1].body.object.edit_at = probe_end;
    try testing.expectError(error.InvalidRange, build(testing.allocator, key, probe_line, &split, viewOptions(120)));
    try testing.expectError(error.InvalidRange, build(testing.allocator, .{ .revision = 1, .line_start = std.math.maxInt(usize) }, probe_line, &sample, viewOptions(120)));
    try testing.expectError(error.InvalidOptions, build(testing.allocator, key, probe_line, &sample, viewOptions(std.math.inf(f32))));
}

test "native inline attachment build releases all owned data after failures and owns its shaping sidecar" {
    const fixture = struct {
        fn verify(a: std.mem.Allocator) !void {
            var prefix = left_stops;
            var parts = sample;
            parts[0].body.text.caret_stops = &prefix;
            const plan = try build(a, .{ .revision = 8, .line_start = 0 }, probe_line, &parts, viewOptions(54));
            defer plan.deinit();
            prefix[0].x.value = 100;
            try testing.expectEqual(@as(f32, 0), plan.text_carets[0].x.value);
            const cover = try plan.coverage(a, .{ .start = 0, .end = probe_line.len });
            defer a.free(cover);
            try testing.expectEqual(@as(usize, 4), cover.len);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, fixture.verify, .{});
}

test "native inline widths baselines caret and object coverage stay consistent across a bounded grid" {
    var cases: usize = 0;
    for ([_]f32{ 42, 53, 57, 70, 77, 92, 110 }) |width| {
        for ([_]f32{ 9, 12, 20, 30, 45 }) |ascent| {
            for ([_]f32{ 2, 5, 12, 24 }) |descent| {
                var parts = sample;
                parts[1].body.object.size.ascent = ascent;
                parts[1].body.object.size.descent = descent;
                const plan = try build(testing.allocator, .{ .revision = cases + 1, .line_start = 0 }, probe_line, &parts, viewOptions(width));
                defer plan.deinit();
                cases += 1;
                var sum: f32 = 0;
                var expected_source: usize = 0;
                for (plan.rows, 0..) |row, index| {
                    try testing.expectEqual(sum, row.top);
                    try testing.expectEqual(expected_source, row.source.start);
                    try testing.expect(row.width <= width and row.height > 0);
                    try testing.expectEqual(index, plan.rowAtY(row.top).?);
                    expected_source = row.source.end;
                    sum += row.height;
                    for (plan.placements[row.placements.start..row.placements.end]) |p| {
                        try testing.expect(p.rect.x >= 0 and p.rect.x + p.rect.width <= row.width);
                        try testing.expect(p.rect.y >= row.top and p.rect.y + p.rect.height <= row.top + row.height);
                        try testing.expectEqual(row.baseline, p.baseline);
                    }
                }
                try testing.expectEqual(probe_line.len, expected_source);
                try testing.expectEqual(sum, plan.height);
                const placement = plan.placements[1];
                const center = plan.hit(placement.rect.x + placement.rect.width / 2, placement.rect.y + placement.rect.height / 2).?;
                try testing.expectEqual(placement.source, center.object.?);
                const coverage = try plan.coverage(testing.allocator, placement.source);
                defer testing.allocator.free(coverage);
                try testing.expectEqual(@as(usize, 1), coverage.len);
                try testing.expectEqual(placement.rect, coverage[0].rect);
            }
        }
    }
    try testing.expectEqual(@as(usize, 140), cases);
}

test "native inline retains wrapped CRLF range without adding a caret between CR and LF" {
    const key: Key = .{ .revision = 4, .line_start = 800 };
    const bare = try build(testing.allocator, key, probe_line, &sample, viewOptions(54));
    defer bare.deinit();
    var options = viewOptions(54);
    options.trailing_crlf_cr = true;
    try testing.expectError(error.InvalidRange, build(testing.allocator, key, probe_line, &sample, options));
    try testing.expectError(error.InvalidRange, build(testing.allocator, key, probe_line ++ "\r", &sample, viewOptions(54)));
    try testing.expectError(error.InvalidRange, build(testing.allocator, key, probe_line ++ "\r\r", &sample, options));
    const ending = try build(testing.allocator, key, probe_line ++ "\r", &sample, options);
    defer ending.deinit();
    try testing.expectEqual(bare.rows.len, ending.rows.len);
    try testing.expectEqual(bare.height, ending.height);
    try testing.expectEqualSlices(Placement, bare.placements, ending.placements);
    const tail = ending.rows[ending.rows.len - 1];
    try testing.expectEqual(probe_line.len + 1, tail.source.end);
    try testing.expectEqual(@as(?usize, null), ending.toDocument(probe_line.len + 1));
    try testing.expectEqual(@as(?usize, 800 + probe_line.len), ending.toDocument(probe_line.len));
    try testing.expect(ending.caret(.{ .byte = .{ .value = probe_line.len + 1 } }) == null);
    try testing.expectEqual(probe_line.len, ending.hit(tail.width + 12, tail.top + 6).?.caret.byte.value);
    const line = try ending.visualRow(testing.allocator, ending.rows.len - 1);
    defer testing.allocator.free(line.caret_stops);
    try line.validate((probe_line ++ "\r")[tail.source.start..tail.source.end]);
    try testing.expectEqual(line.source_end.value - 1, line.caret_stops[line.caret_stops.len - 1].position.byte.value);
    const coverage_cr = try ending.coverage(testing.allocator, .{ .start = probe_line.len, .end = probe_line.len + 1 });
    defer testing.allocator.free(coverage_cr);
    try testing.expectEqual(@as(usize, 0), coverage_cr.len);
}
