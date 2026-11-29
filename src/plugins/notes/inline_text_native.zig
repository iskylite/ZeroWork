//! Isolated native text-run prerequisite for inline math. A prepared segment
//! owns one CoreText line and canonical UTF-8. Every caret and vector outline
//! comes from that retained handle. This is not integrated into Note or
//! Textarea, and does not choose a production font resolver by itself.
const std = @import("std");
const inline_types = @import("note_inline_geometry");
const inline_geometry = if (@hasDecl(inline_types, "inline_attachments")) inline_types.inline_attachments else inline_types;

pub const Face = enum(u8) { regular, emphasized, italic };
pub const Error = std.mem.Allocator.Error || error{
    InvalidText,
    InvalidSize,
    TextBudget,
    UnsupportedDirection,
    InvalidNativeGeometry,
    NoOutline,
    OutlineBudget,
};

const NativeMetrics = extern struct {
    advance: f32,
    ascent: f32,
    descent: f32,
    leading: f32,
    ink_min_x: f32,
    ink_max_x: f32,
    ink_min_y: f32,
    ink_max_y: f32,
    has_ink: u32,
};
const NativePathOp = extern struct { verb: u32, coordinates: [6]f32 };
extern fn zw_notes_inline_text_create([*]const u8, usize, f32, u8, ?*anyopaque, [*]const u32, usize, [*]f32, *NativeMetrics, *u8) ?*anyopaque;
extern fn zw_notes_math_run_destroy(*anyopaque) void;
extern fn zw_notes_math_run_outline(*anyopaque, *anyopaque, *const fn (*anyopaque, *const NativePathOp) callconv(.c) bool, usize) bool;

const max_source = 32 * 1024;
const max_caret = 8192;
const max_commands = 4096;

pub const Ink = struct {
    /// Bounds are relative to the retained native line's draw origin. x may
    /// be negative; y is down and the alphabetic baseline is exactly zero.
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
};

pub const Metrics = struct {
    /// Logical advance, not the width of the ink bounding box.
    advance: f32,
    ascent: f32,
    descent: f32,
    leading: f32,
    ink: ?Ink,

    /// Subject to caller policy, code can reserve these horizontal insets, use
    /// native overhang or preserve raw presentation. Do not silently clamp
    /// real caret or path positions to the ink rectangle.
    pub fn overhang(self: Metrics) struct { before: f32, after: f32 } {
        const ink = self.ink orelse return .{ .before = 0, .after = 0 };
        return .{ .before = @max(0, -ink.left), .after = @max(0, ink.right - self.advance) };
    }
};

pub const Stop = struct {
    /// UTF-8 grapheme boundary in source; never UTF-16 or glyph index.
    byte: usize,
    x: f32,
};

pub const Point = struct { x: f32, y: f32 };
pub const Path = union(enum) {
    move: Point,
    line: Point,
    quadratic: struct { control: Point, end: Point },
    cubic: struct { first: Point, second: Point, end: Point },
    close,
};

pub const PreparedLine = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    carets: []const Stop,
    metrics: Metrics,
    native: *anyopaque,

    pub fn init(allocator: std.mem.Allocator, source: []const u8, size: f32, face: Face) Error!PreparedLine {
        return initImpl(allocator, source, size, face, null);
    }

    /// Real Note rows must use their current window font; the system-face
    /// constructor is intended only for the independent native tests.
    pub fn initWithWindowFont(allocator: std.mem.Allocator, source: []const u8, size: f32, font: *anyopaque) Error!PreparedLine {
        return initImpl(allocator, source, size, .regular, font);
    }

    fn initImpl(allocator: std.mem.Allocator, source: []const u8, size: f32, face: Face, window_font: ?*anyopaque) Error!PreparedLine {
        if (!std.math.isFinite(size) or size < 6 or size > 96) return error.InvalidSize;
        if (source.len > max_source) return error.TextBudget;
        if (source.len == 0 or !std.unicode.utf8ValidateSlice(source)) return error.InvalidText;

        var offsets: std.ArrayList(u32) = .empty;
        defer offsets.deinit(allocator);
        var carets: std.ArrayList(Stop) = .empty;
        defer carets.deinit(allocator);
        var byte: usize = 0;
        var units: u32 = 0;
        var boundaries = inline_geometry.BoundaryCursor.init(source);
        while (true) {
            if (carets.items.len == max_caret) return error.TextBudget;
            try carets.append(allocator, .{ .byte = byte, .x = undefined });
            try offsets.append(allocator, units);
            if (byte == source.len) break;
            const next = boundaries.next(byte);
            while (byte < next) {
                const length = std.unicode.utf8ByteSequenceLength(source[byte]) catch return error.InvalidText;
                const scalar = std.unicode.utf8Decode(source[byte .. byte + length]) catch return error.InvalidText;
                if (scalar < 0x20 or (scalar >= 0x7f and scalar < 0xa0) or scalar == 0x2028 or scalar == 0x2029) return error.InvalidText;
                switch (scalar) {
                    0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => return error.UnsupportedDirection,
                    else => {},
                }
                units += if (scalar > 0xffff) @as(u32, 2) else 1;
                byte += length;
            }
        }

        const x = try allocator.alloc(f32, carets.items.len);
        defer allocator.free(x);
        const owned = try allocator.dupe(u8, source);
        errdefer allocator.free(owned);
        var data: NativeMetrics = undefined;
        var native_status: u8 = 0;
        const native = zw_notes_inline_text_create(
            owned.ptr,
            owned.len,
            size,
            @backingInt(face),
            window_font,
            offsets.items.ptr,
            offsets.items.len,
            x.ptr,
            &data,
            &native_status,
        ) orelse return if (native_status == 2) error.UnsupportedDirection else error.InvalidNativeGeometry;
        errdefer zw_notes_math_run_destroy(native);

        const measured = try normalize(data);
        for (carets.items, x) |*item, at| item.x = at;
        return .{
            .allocator = allocator,
            .source = owned,
            .carets = try carets.toOwnedSlice(allocator),
            .metrics = measured,
            .native = native,
        };
    }

    pub fn deinit(self: *PreparedLine) void {
        zw_notes_math_run_destroy(self.native);
        self.allocator.free(self.source);
        self.allocator.free(self.carets);
        self.* = undefined;
    }

    pub fn caret(self: *const PreparedLine, byte: usize) ?Stop {
        const index = std.sort.lowerBound(Stop, self.carets, byte, struct {
            fn compare(target: usize, item: Stop) std.math.Order {
                return std.math.order(target, item.byte);
            }
        }.compare);
        if (index == self.carets.len or self.carets[index].byte != byte) return null;
        return self.carets[index];
    }

    /// Geometry sidecar keyed to this paint handle. The owner must decide
    /// whether horizontal ink overhang at fragment boundaries is safe; this
    /// deliberately does not pretend it changes logical advance.
    pub fn visualLine(self: *const PreparedLine, storage: []inline_geometry.CaretStop) Error!inline_geometry.VisualLine {
        if (storage.len < self.carets.len) return error.TextBudget;
        const stops = storage[0..self.carets.len];
        for (stops, self.carets) |*out, item| {
            out.* = .{ .position = .{ .byte = .{ .value = item.byte } }, .x = .{ .value = item.x }, .strong_direction = .ltr };
        }
        const ink = self.metrics.ink;
        return .{
            .source_start = .{ .value = 0 },
            .source_end = .{ .value = self.source.len },
            .caret_stops = stops,
            .width = self.metrics.advance,
            .ascent = if (ink) |bounds| @max(self.metrics.ascent, -bounds.top) else self.metrics.ascent,
            .descent = if (ink) |bounds| @max(self.metrics.descent, bounds.bottom) else self.metrics.descent,
            .leading = self.metrics.leading,
        };
    }

    /// Original-source glyphs from this exact handle; no other font resolve,
    /// no reshaping or bitmap, independent of whether the formula is open.
    /// A color/unsupported glyph fails this whole preview, never disappears.
    /// Whitespace has advance/caret but no paint op; allocator owns the slice.
    pub fn outline(self: *const PreparedLine, allocator: std.mem.Allocator) Error![]const Path {
        if (self.metrics.ink == null) return allocator.alloc(Path, 0);
        var capture: Capture = .{ .allocator = allocator };
        errdefer capture.paths.deinit(allocator);
        if (!zw_notes_math_run_outline(self.native, &capture, Capture.emit, max_commands))
            return capture.failure orelse error.NoOutline;
        return capture.paths.toOwnedSlice(allocator);
    }
};

fn normalize(raw: NativeMetrics) Error!Metrics {
    for ([_]f32{ raw.advance, raw.ascent, raw.descent, raw.leading }) |value|
        if (!std.math.isFinite(value) or @abs(value) > 32768) return error.InvalidNativeGeometry;
    if (raw.advance < 0 or raw.ascent < 0 or raw.descent < 0 or raw.ascent + raw.descent <= 0) return error.InvalidNativeGeometry;
    var ink: ?Ink = null;
    if (raw.has_ink != 0) {
        for ([_]f32{ raw.ink_min_x, raw.ink_max_x, raw.ink_min_y, raw.ink_max_y }) |value|
            if (!std.math.isFinite(value) or @abs(value) > 32768) return error.InvalidNativeGeometry;
        if (raw.ink_min_x >= raw.ink_max_x or raw.ink_min_y >= raw.ink_max_y) return error.InvalidNativeGeometry;
        ink = .{ .left = raw.ink_min_x, .right = raw.ink_max_x, .top = -raw.ink_max_y, .bottom = -raw.ink_min_y };
    }
    return .{ .advance = raw.advance, .ascent = raw.ascent, .descent = raw.descent, .leading = raw.leading, .ink = ink };
}

const Capture = struct {
    allocator: std.mem.Allocator,
    paths: std.ArrayList(Path) = .empty,
    failure: ?Error = null,

    fn point(values: *const [6]f32, index: usize) Point {
        return .{ .x = values[index * 2], .y = -values[index * 2 + 1] };
    }

    fn emit(raw: *anyopaque, op: *const NativePathOp) callconv(.c) bool {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.paths.items.len >= max_commands) {
            self.failure = error.OutlineBudget;
            return false;
        }
        const path: Path = switch (op.verb) {
            0 => .{ .move = point(&op.coordinates, 0) },
            1 => .{ .line = point(&op.coordinates, 0) },
            2 => .{ .quadratic = .{ .control = point(&op.coordinates, 0), .end = point(&op.coordinates, 1) } },
            3 => .{ .cubic = .{ .first = point(&op.coordinates, 0), .second = point(&op.coordinates, 1), .end = point(&op.coordinates, 2) } },
            4 => .close,
            else => return false,
        };
        self.paths.append(self.allocator, path) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }
};

const testing = std.testing;

fn pathPoint(path: Path) ?Point {
    return switch (path) {
        .move, .line => |p| p,
        .quadratic => |curve| curve.end,
        .cubic => |curve| curve.end,
        .close => null,
    };
}

test "inline native advance caret and outlines use the same prepared Chinese combining text line" {
    var source = "  office e\u{301} 中文  ".*;
    var run = try PreparedLine.init(testing.allocator, &source, 20, .regular);
    defer run.deinit();
    const original = source;
    @memset(&source, '!');
    try testing.expectEqualStrings(&original, run.source);
    const expected = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13, 16, 19, 20, 21 };
    try testing.expectEqual(expected.len, run.carets.len);
    for (expected, run.carets) |byte, stop| try testing.expectEqual(byte, stop.byte);
    try testing.expect(run.caret(10) == null and run.caret(11) == null and run.caret(14) == null);
    try testing.expectEqual(@as(f32, 0), run.caret(0).?.x);
    const width = run.metrics.advance;
    try testing.expect(width > 80 and run.metrics.ascent > 10 and run.metrics.descent > 0);
    try testing.expectApproxEqAbs(width, run.caret(run.source.len).?.x, 0.02);
    const boundary = run.caret(13).?.x;
    try testing.expect(boundary > 20 and boundary < run.caret(16).?.x);
    const ink = run.metrics.ink orelse return error.ExpectedInk;
    var left: f32 = 10000;
    var right: f32 = -10000;
    const vector = try run.outline(testing.allocator);
    defer testing.allocator.free(vector);
    try testing.expect(vector.len > 120);
    for (vector) |op| if (pathPoint(op)) |point| {
        left = @min(left, point.x);
        right = @max(right, point.x);
        try testing.expect(point.x >= ink.left - 0.5 and point.x <= ink.right + 0.5);
        try testing.expect(point.y >= ink.top - 0.5 and point.y <= ink.bottom + 0.5);
    };
    try testing.expect(left > run.caret(1).?.x and right < run.caret(run.source.len - 1).?.x);
    try testing.expect(boundary > left and boundary < right);
    var exact: [16]inline_geometry.CaretStop = undefined;
    const visual = try run.visualLine(&exact);
    try visual.validate(run.source);
    try testing.expectApproxEqAbs(boundary, (try visual.positionToCaret(.{ .byte = .{ .value = 13 } })).x.value, 0.02);
}

test "inline native caret converts supplementary emoji ZWJ as one grapheme but never loses unsupported color ink" {
    const source = "A 👩‍💻 汉";
    var run = try PreparedLine.init(testing.allocator, source, 22, .regular);
    defer run.deinit();
    const boundaries = [_]usize{ 0, 1, 2, 13, 14, 17 };
    try testing.expectEqual(boundaries.len, run.carets.len);
    for (run.carets, boundaries) |stop, byte| {
        try testing.expectEqual(byte, stop.byte);
    }
    for (3..13) |inside| try testing.expect(run.caret(inside) == null);
    try testing.expect(run.caret(13).?.x > run.caret(2).?.x);
    try testing.expectError(error.NoOutline, run.outline(testing.allocator));
}

test "inline native does not turn RTL, directional overrides, or tabs into approximate geometry" {
    const a = testing.allocator;
    try testing.expectError(error.UnsupportedDirection, PreparedLine.init(a, "alpha שלום tail", 20, .regular));
    try testing.expectError(error.UnsupportedDirection, PreparedLine.init(a, "مرحبا", 20, .regular));
    try testing.expectError(error.UnsupportedDirection, PreparedLine.init(a, "A\u{2067}字\u{2069}Z", 20, .regular));
    try testing.expectError(error.InvalidText, PreparedLine.init(a, "x\tx", 20, .regular));
    try testing.expectError(error.InvalidText, PreparedLine.init(a, "x\xFFx", 20, .regular));
    try testing.expectError(error.InvalidSize, PreparedLine.init(a, "A", std.math.inf(f32), .regular));
}

test "inline native accepts blank advances and reports signed italic ink separately from the caret advance" {
    const a = testing.allocator;
    var blank = try PreparedLine.init(a, "   ", 20, .regular);
    defer blank.deinit();
    try testing.expectEqual(@as(usize, 4), blank.carets.len);
    try testing.expect(blank.metrics.advance > 0);
    try testing.expect(blank.metrics.ink == null);
    const empty = try blank.outline(a);
    defer a.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);

    var negative = false;
    for ([_][]const u8{ "j", "f", "J", "/", "š", "Á" }) |source| {
        var slanted = try PreparedLine.init(a, source, 36, .italic);
        defer slanted.deinit();
        if (slanted.metrics.overhang().before <= 0.1) continue;
        const ink = slanted.metrics.ink.?;
        const vector = try slanted.outline(a);
        defer a.free(vector);
        negative = true;
        var seen_left = false;
        for (vector) |op| if (pathPoint(op)) |p| {
            if (p.x < 0) seen_left = true;
            try testing.expect(p.x >= ink.left - 0.5);
        };
        try testing.expect(seen_left);
        try testing.expectEqual(@as(f32, 0), slanted.caret(0).?.x);
        try testing.expectApproxEqAbs(slanted.metrics.advance, slanted.caret(source.len).?.x, 0.02);
        break;
    }
    try testing.expect(negative);
}

test "inline native shaping and exact formula vectors share one baseline and source ledger" {
    const math = @import("math_native.zig");
    const math_expression = @import("math_expression.zig");
    const a = testing.allocator;
    const prefix = "中文 ";
    const expr_bytes = "\\frac{j^2}{x}";
    const spelling = "$" ++ expr_bytes ++ "$";
    const suffix = " e\u{301} right";
    const source = prefix ++ spelling ++ suffix;
    var left = try PreparedLine.init(a, prefix, 20, .regular);
    defer left.deinit();
    var right = try PreparedLine.init(a, suffix, 20, .emphasized);
    defer right.deinit();
    const left_path = try left.outline(a);
    defer a.free(left_path);
    const right_path = try right.outline(a);
    defer a.free(right_path);
    const expression = try math_expression.parse(a, expr_bytes, .{});
    defer expression.deinit();
    var formula = try math.Prepared.init(a, expression, expr_bytes, .{ .font_px = 20 });
    defer formula.deinit();
    const path = try formula.outline(a);
    defer path.deinit();
    try testing.expect(left_path.len > 20 and right_path.len > 25 and path.ops.len > 40);

    var lc: [16]inline_geometry.CaretStop = undefined;
    var rc: [16]inline_geometry.CaretStop = undefined;
    const p0 = prefix.len;
    const p1 = prefix.len + spelling.len;
    const f = path.size;
    const parts = [_]inline_geometry.Fragment{
        .{ .source = .{ .start = 0, .end = p0 }, .paint_token = 1, .wrap_after = .preferred, .body = .{ .text = try left.visualLine(&lc) } },
        .{
            .source = .{ .start = p0, .end = p1 },
            .paint_token = 2,
            .wrap_after = .preferred,
            .body = .{ .object = .{ .size = .{ .advance = f.width, .ascent = f.ascent, .descent = f.descent }, .edit_at = p0 + 1 } },
        },
        .{ .source = .{ .start = p1, .end = source.len }, .paint_token = 3, .body = .{ .text = try right.visualLine(&rc) } },
    };
    const min_line: inline_geometry.Options = .{ .width = 480, .min_ascent = 15, .min_descent = 4, .leading = 2 };
    const key: inline_geometry.Key = .{ .revision = 1, .line_start = 9000 };
    const whole = try inline_geometry.build(a, key, source, &parts, min_line);
    defer whole.deinit();
    try testing.expectEqual(@as(usize, 1), whole.rows.len);
    try testing.expectApproxEqAbs(whole.rows[0].baseline, whole.placements[0].baseline, 0.003);
    try testing.expectApproxEqAbs(whole.rows[0].baseline, whole.placements[1].rect.y + f.ascent, 0.003);
    try testing.expectApproxEqAbs(whole.rows[0].baseline, whole.placements[2].baseline, 0.003);
    try testing.expectApproxEqAbs(left.metrics.advance, whole.placements[1].rect.x, 0.003);
    try testing.expectApproxEqAbs(left.metrics.advance + f.width, whole.placements[2].rect.x, 0.003);
    const formula_rect = whole.placements[1].rect;
    const hit = whole.hit(formula_rect.x + f.width * 0.66, formula_rect.y + f.height() * 0.5).?;
    try testing.expectEqual(p0 + 1, hit.edit_at.?);
    try testing.expectEqual(p1, hit.caret.byte.value);
    try testing.expectEqual(9000 + p0 + 1, whole.toDocument(hit.edit_at.?).?);
    const coverage = try whole.coverage(a, .{ .start = p0, .end = p1 });
    defer a.free(coverage);
    try testing.expectEqual(formula_rect, coverage[0].rect);
    var narrow = min_line;
    narrow.width = @max(@max(left.metrics.advance, right.metrics.advance), f.width) + 1;
    const wrapped = try inline_geometry.build(a, key, source, &parts, narrow);
    defer wrapped.deinit();
    try testing.expect(wrapped.rows.len >= 2);
    try testing.expectEqual(formula_rect.width, wrapped.placements[1].rect.width);
    try testing.expectEqual(formula_rect.height, wrapped.placements[1].rect.height);
}
