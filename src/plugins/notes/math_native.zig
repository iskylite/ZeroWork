//! Native CoreText run adapter for the platform-independent math plan.
//! The RGBA helper is a memory-only acceptance fixture, not a Note renderer.
//! No AppKit window or real clipboard/credential access is performed.
const std = @import("std");
const expression = @import("math_expression.zig");
const layout = @import("math_layout.zig");

const NativeMetrics = extern struct {
    advance: f32,
    ascent: f32,
    descent: f32,
    ink_min_x: f32,
    ink_max_x: f32,
    ink_min_y: f32,
    ink_max_y: f32,
};
extern fn zw_notes_math_run_create([*]const u8, usize, f32, u8, *NativeMetrics) ?*anyopaque;
extern fn zw_notes_math_run_destroy(*anyopaque) void;
const NativePathOp = extern struct { verb: u32, coordinates: [6]f32 };
extern fn zw_notes_math_run_outline(*anyopaque, *anyopaque, *const fn (*anyopaque, *const NativePathOp) callconv(.c) bool, usize) bool;
extern fn zw_notes_math_fixture_canvas([*]u8, usize, usize, usize, f32) ?*anyopaque;
extern fn zw_notes_math_fixture_canvas_destroy(*anyopaque) void;
extern fn zw_notes_math_fixture_ink(*anyopaque, f32, f32, f32, f32) void;
extern fn zw_notes_math_fixture_glyph(*anyopaque, *anyopaque, f32, f32) void;
extern fn zw_notes_math_fixture_rule(*anyopaque, f32, f32, f32, f32) void;
extern fn zw_notes_math_fixture_stroke(*anyopaque, f32, f32, f32, f32, f32) void;

const max_runs = 512;
const max_pixels = 4 * 1024 * 1024;
const max_path_ops = 4096;
const Run = struct { font: layout.Font, text: []u8, handle: *anyopaque, native: NativeMetrics, fixed: layout.Metrics };

pub const Error = std.mem.Allocator.Error || error{ FontCannotDraw, InvalidNativeMetrics, RunBudget, ExtentLimit, MissingExactRun, CannotPaint, NoOutline, OutlineBudget };

pub const FontContext = struct {
    a: std.mem.Allocator,
    runs: std.ArrayList(Run) = .empty,
    failure: ?Error = null,

    pub fn deinit(self: *FontContext) void {
        for (self.runs.items) |run| {
            zw_notes_math_run_destroy(run.handle);
            self.a.free(run.text);
        }
        self.runs.deinit(self.a);
        self.* = undefined;
    }

    pub fn provider(self: *FontContext) layout.Measure {
        self.failure = null;
        return .{ .context = self, .glyph = measure };
    }

    fn measure(raw: *anyopaque, text: []const u8, font: layout.Font) ?layout.Metrics {
        const self: *FontContext = @ptrCast(@alignCast(raw));
        const run = self.prepare(text, font) catch |err| {
            self.failure = err;
            return null;
        };
        return run.fixed;
    }

    /// Borrow the exact shaped line that supplied the layout metrics. No
    /// reshaping, fallback substitution or transfer of ownership on lookup.
    pub fn measuredRun(self: *const FontContext, text: []const u8, font: layout.Font) ?struct { handle: *anyopaque, metrics: layout.Metrics } {
        const existing = self.find(text, font) orelse return null;
        return .{ .handle = existing.handle, .metrics = existing.fixed };
    }

    fn find(self: *const FontContext, text: []const u8, font: layout.Font) ?Run {
        for (self.runs.items) |run| if (std.meta.eql(run.font, font) and std.mem.eql(u8, run.text, text)) return run;
        return null;
    }

    fn prepare(self: *FontContext, text: []const u8, font: layout.Font) Error!Run {
        if (self.find(text, font)) |existing| return existing;
        if (self.runs.items.len >= max_runs) return error.RunBudget;
        const spelling = try self.a.dupe(u8, text);
        errdefer self.a.free(spelling);
        var native: NativeMetrics = undefined;
        const handle = zw_notes_math_run_create(spelling.ptr, spelling.len, font.px, @intCast(@backingInt(font.face)), &native) orelse return error.FontCannotDraw;
        errdefer zw_notes_math_run_destroy(handle);
        const computed = try normalize(native);
        const run: Run = .{ .font = font, .text = spelling, .handle = handle, .native = native, .fixed = computed };
        try self.runs.append(self.a, run);
        return run;
    }
};

/// A measured formula owns its source and CTLine handles together. Production
/// callers should not pool a draw with a different font context solely because
/// its font face/px are equal (font fallback may have changed since measurement).
pub const Prepared = struct {
    source: []u8,
    plan: layout.Plan,
    fonts: FontContext,

    pub fn init(a: std.mem.Allocator, ast: expression.Parsed, source: []const u8, options: layout.Options) (Error || layout.LayoutError)!Prepared {
        if (source.len > (expression.Limits{}).bytes) return error.ExtentLimit;
        const owned = try a.dupe(u8, source);
        errdefer a.free(owned);
        var fonts: FontContext = .{ .a = a };
        errdefer fonts.deinit();
        const plan = layout.layout(a, ast, owned, fonts.provider(), options) catch |err| return fonts.failure orelse err;
        return .{ .source = owned, .plan = plan, .fonts = fonts };
    }

    pub fn deinit(self: *Prepared) void {
        const a = self.fonts.a;
        self.plan.deinit();
        self.fonts.deinit();
        a.free(self.source);
        self.* = undefined;
    }

    /// Local y-down drawing operations from the same CoreText lines used to
    /// measure this exact plan. Empty or unsupported outlines fail atomically.
    pub fn outline(self: *const Prepared, allocator: std.mem.Allocator) Error!Outline {
        var sink: OutlineBuilder = .{ .allocator = allocator };
        errdefer sink.ops.deinit(allocator);
        const y = self.plan.size.ascent;
        for (self.plan.primitives) |primitive| switch (primitive.value) {
            .glyph => |glyph| {
                const run = self.fonts.find(glyph.text, glyph.font) orelse return error.MissingExactRun;
                sink.baseline = .{ .x = glyph.baseline.x, .y = y + glyph.baseline.y };
                const available = max_path_ops - sink.ops.items.len;
                if (available == 0) return error.OutlineBudget;
                if (!zw_notes_math_run_outline(run.handle, &sink, OutlineBuilder.emit, available))
                    return sink.failure orelse error.NoOutline;
            },
            .rule => |rule| try sink.rectangle(rule.rect.x, y + rule.rect.y, rule.rect.w, rule.rect.h),
            .stroke => |stroke| try sink.stroke(.{ .x = stroke.from.x, .y = y + stroke.from.y }, .{
                .x = stroke.to.x,
                .y = y + stroke.to.y,
            }, stroke.width),
        };
        if (sink.ops.items.len == 0) return error.NoOutline;
        return .{ .allocator = allocator, .ops = try sink.ops.toOwnedSlice(allocator), .size = self.plan.size };
    }

    pub fn paintMemoryFixture(self: *const Prepared, a: std.mem.Allocator, scale: f32) Error!Raster {
        return paintFixture(a, &self.fonts, self.plan, scale);
    }
};

pub const Point = struct { x: f32, y: f32 };
pub const PathOp = union(enum) {
    move: Point,
    line: Point,
    quad: struct { control: Point, end: Point },
    cubic: struct { first: Point, second: Point, end: Point },
    close,
};

pub const Outline = struct {
    allocator: std.mem.Allocator,
    ops: []const PathOp,
    size: layout.Box,

    pub fn deinit(self: Outline) void {
        self.allocator.free(self.ops);
    }
};

const OutlineBuilder = struct {
    allocator: std.mem.Allocator,
    ops: std.ArrayList(PathOp) = .empty,
    baseline: Point = .{ .x = 0, .y = 0 },
    failure: ?Error = null,

    fn append(self: *OutlineBuilder, op: PathOp) Error!void {
        if (self.ops.items.len >= max_path_ops) return error.OutlineBudget;
        try self.ops.append(self.allocator, op);
    }

    fn toPoint(self: *const OutlineBuilder, coords: *const [6]f32, index: usize) Point {
        return .{ .x = self.baseline.x + coords[index * 2], .y = self.baseline.y - coords[index * 2 + 1] };
    }

    fn emit(raw: *anyopaque, op: *const NativePathOp) callconv(.c) bool {
        const self: *OutlineBuilder = @ptrCast(@alignCast(raw));
        const operation: PathOp = switch (op.verb) {
            0 => .{ .move = self.toPoint(&op.coordinates, 0) },
            1 => .{ .line = self.toPoint(&op.coordinates, 0) },
            2 => .{ .quad = .{ .control = self.toPoint(&op.coordinates, 0), .end = self.toPoint(&op.coordinates, 1) } },
            3 => .{ .cubic = .{ .first = self.toPoint(&op.coordinates, 0), .second = self.toPoint(&op.coordinates, 1), .end = self.toPoint(&op.coordinates, 2) } },
            4 => .close,
            else => return false,
        };
        self.append(operation) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    fn rectangle(self: *OutlineBuilder, x: f32, y: f32, w: f32, h: f32) Error!void {
        try self.append(.{ .move = .{ .x = x, .y = y } });
        try self.append(.{ .line = .{ .x = x + w, .y = y } });
        try self.append(.{ .line = .{ .x = x + w, .y = y + h } });
        try self.append(.{ .line = .{ .x = x, .y = y + h } });
        try self.append(.close);
    }

    fn point(base: Point, tangent: Point, normal: Point, x: f32, y: f32) Point {
        return .{ .x = base.x + tangent.x * x + normal.x * y, .y = base.y + tangent.y * x + normal.y * y };
    }

    fn stroke(self: *OutlineBuilder, from: Point, to: Point, width: f32) Error!void {
        const dx = to.x - from.x;
        const dy = to.y - from.y;
        const length = @sqrt(dx * dx + dy * dy);
        if (!std.math.isFinite(length) or !std.math.isFinite(width) or width <= 0 or length <= 0) return error.InvalidNativeMetrics;
        const v: Point = .{ .x = dx / length, .y = dy / length };
        const n: Point = .{ .x = -v.y, .y = v.x };
        const r = width / 2;
        const k = r * 0.5522847498; // cubic control distance for a quarter-circle
        try self.append(.{ .move = point(from, v, n, 0, -r) });
        try self.append(.{ .line = point(to, v, n, 0, -r) });
        try self.append(.{ .cubic = .{ .first = point(to, v, n, k, -r), .second = point(to, v, n, r, -k), .end = point(to, v, n, r, 0) } });
        try self.append(.{ .cubic = .{ .first = point(to, v, n, r, k), .second = point(to, v, n, k, r), .end = point(to, v, n, 0, r) } });
        try self.append(.{ .line = point(from, v, n, 0, r) });
        try self.append(.{ .cubic = .{ .first = point(from, v, n, -k, r), .second = point(from, v, n, -r, k), .end = point(from, v, n, -r, 0) } });
        try self.append(.{ .cubic = .{ .first = point(from, v, n, -r, -k), .second = point(from, v, n, -k, -r), .end = point(from, v, n, 0, -r) } });
        try self.append(.close);
    }
};

fn normalize(raw: NativeMetrics) Error!layout.Metrics {
    for ([_]f32{ raw.advance, raw.ascent, raw.descent, raw.ink_min_x, raw.ink_max_x, raw.ink_min_y, raw.ink_max_y }) |value| {
        if (!std.math.isFinite(value) or @abs(value) > 4096) return error.InvalidNativeMetrics;
    }
    if (raw.advance <= 0 or raw.ascent < 0 or raw.descent < 0 or raw.ink_min_x >= raw.ink_max_x or raw.ink_min_y >= raw.ink_max_y) return error.InvalidNativeMetrics;
    // CoreText is y-up from the exact draw baseline; layout's box is y-down.
    const left = @min(0, raw.ink_min_x);
    return .{
        .width = @max(raw.advance, raw.ink_max_x) - left,
        .origin_inset = -left,
        .ascent = @max(raw.ascent, raw.ink_max_y),
        .descent = @max(raw.descent, -raw.ink_min_y),
    };
}

pub const Raster = struct {
    a: std.mem.Allocator,
    width: usize,
    height: usize,
    pixels: []u8,

    pub fn deinit(self: Raster) void {
        self.a.free(self.pixels);
    }
};

pub const fixture_margin: f32 = 6;

/// Reference paint for integration proof. It deliberately refuses to re-shape
/// any glyph outside the measured FontContext, keeping fallback/font metrics
/// and painted glyphs identical. Returned pixels never touch the filesystem.
fn paintFixture(a: std.mem.Allocator, fonts: *const FontContext, plan: layout.Plan, scale: f32) Error!Raster {
    if (!std.math.isFinite(scale) or scale < 1 or scale > 3) return error.ExtentLimit;
    const w = @ceil((plan.size.width + 2 * fixture_margin) * scale);
    const h = @ceil((plan.size.height() + 2 * fixture_margin) * scale);
    if (!std.math.isFinite(w) or !std.math.isFinite(h) or w <= 0 or h <= 0 or w > 4096 or h > 4096) return error.ExtentLimit;
    const width: usize = @intFromFloat(w);
    const height: usize = @intFromFloat(h);
    if (width * height > max_pixels) return error.ExtentLimit;
    const pixels = try a.alloc(u8, width * height * 4);
    errdefer a.free(pixels);
    @memset(pixels, 0);
    const canvas = zw_notes_math_fixture_canvas(pixels.ptr, width, height, width * 4, scale) orelse return error.CannotPaint;
    defer zw_notes_math_fixture_canvas_destroy(canvas);
    zw_notes_math_fixture_ink(canvas, 0.09, 0.13, 0.20, 1);
    const origin_y = @as(f32, @floatFromInt(height)) / scale - fixture_margin - plan.size.ascent;
    for (plan.primitives) |primitive| switch (primitive.value) {
        .glyph => |item| {
            const run = fonts.find(item.text, item.font) orelse return error.MissingExactRun;
            zw_notes_math_fixture_glyph(canvas, run.handle, fixture_margin + item.baseline.x, origin_y - item.baseline.y);
        },
        .rule => |item| zw_notes_math_fixture_rule(canvas, fixture_margin + item.rect.x, origin_y - item.rect.y - item.rect.h, item.rect.w, item.rect.h),
        .stroke => |item| zw_notes_math_fixture_stroke(canvas, fixture_margin + item.from.x, origin_y - item.from.y, fixture_margin + item.to.x, origin_y - item.to.y, item.width),
    };
    return .{ .a = a, .width = width, .height = height, .pixels = pixels };
}

const t = std.testing;

fn alphaAt(raster: Raster, x: usize, y: usize) u8 {
    return raster.pixels[(y * raster.width + x) * 4 + 3];
}

const Bounds = struct { left: usize, top: usize, right: usize, bottom: usize, count: usize };

fn painted(raster: Raster) ?Bounds {
    var box: Bounds = .{ .left = raster.width, .top = raster.height, .right = 0, .bottom = 0, .count = 0 };
    for (0..raster.height) |y| {
        for (0..raster.width) |x| {
            if (alphaAt(raster, x, y) == 0) continue;
            box.left = @min(box.left, x);
            box.top = @min(box.top, y);
            box.right = @max(box.right, x + 1);
            box.bottom = @max(box.bottom, y + 1);
            box.count += 1;
        }
    }
    return if (box.count != 0) box else null;
}

fn expectedBox(plan: layout.Plan, primitive: layout.Primitive, scale: f32) layout.Rect {
    const rect = primitive.rect();
    return .{
        .x = (rect.x + fixture_margin) * scale,
        .y = (rect.y + fixture_margin + plan.size.ascent) * scale,
        .w = rect.w * scale,
        .h = rect.h * scale,
    };
}

fn nearInk(raster: Raster, rect: layout.Rect) bool {
    const left: usize = @intFromFloat(@max(0, @floor(rect.x) - 1));
    const right: usize = @min(raster.width, @as(usize, @intFromFloat(@ceil(rect.x + rect.w) + 1)));
    const top: usize = @intFromFloat(@max(0, @floor(rect.y) - 1));
    const bottom: usize = @min(raster.height, @as(usize, @intFromFloat(@ceil(rect.y + rect.h) + 1)));
    for (top..bottom) |y| for (left..right) |x| {
        if (alphaAt(raster, x, y) != 0) return true;
    };
    return false;
}

test "native math CoreText measures and paints the same actual negative-bearing glyph" {
    var fonts: FontContext = .{ .a = t.allocator };
    defer fonts.deinit();
    const font: layout.Font = .{ .px = 24, .face = .math_italic };
    var sample: ?[]const u8 = null;
    for ([_][]const u8{ "j", "f", "J", "A", "V", "y", "p", "g", "σ", "λ" }) |glyph| {
        const run = try fonts.prepare(glyph, font);
        if (run.native.ink_min_x < -0.2) {
            try t.expectApproxEqAbs(-run.native.ink_min_x, run.fixed.origin_inset, 0.0001);
            try t.expect(run.fixed.width >= run.native.advance + run.fixed.origin_inset);
            try t.expect(run.fixed.ascent >= run.native.ascent and run.fixed.descent >= run.native.descent);
            sample = glyph;
            break;
        }
    }
    const text = sample orelse return error.NoActualNegativeBearing;
    const expr = try expression.parse(t.allocator, text, .{});
    defer expr.deinit();
    const plan = try layout.layout(t.allocator, expr, text, fonts.provider(), .{ .font_px = font.px });
    defer plan.deinit();
    try t.expectEqual(@as(usize, 1), plan.primitives.len);
    const expected = plan.primitives[0].value.glyph;
    try t.expect(expected.origin_inset > 0.2 and expected.baseline.x > 0.2);
    try t.expectApproxEqAbs(@as(f32, 0), plan.primitives[0].rect().x, 0.0001);
    const image = try paintFixture(t.allocator, &fonts, plan, 2);
    defer image.deinit();
    const ink = painted(image) orelse return error.NoNativeGlyphInk;
    // Pixel coverage can straddle the analytical edge by one antialias pixel.
    try t.expect(ink.left >= @as(usize, @intFromFloat(fixture_margin * 2)) - 1);
    try t.expect(ink.right <= image.width - @as(usize, @intFromFloat(fixture_margin * 2)) + 1);
    try t.expect(nearInk(image, expectedBox(plan, plan.primitives[0], 2)));
}

test "native math CoreGraphics draws glyphs fraction rule and radical in bounds at one and two times scale" {
    const text = "\\frac{j^2+\\alpha}{\\sqrt[3]{x_0}}+\\text{中文😀}";
    const expr = try expression.parse(t.allocator, text, .{});
    defer expr.deinit();
    var fonts: FontContext = .{ .a = t.allocator };
    defer fonts.deinit();
    const plan = layout.layout(t.allocator, expr, text, fonts.provider(), .{ .font_px = 26, .style = .display }) catch |err| {
        if (fonts.failure) |native| return native;
        return err;
    };
    defer plan.deinit();
    const planned_runs = fonts.runs.items.len;
    try t.expect(planned_runs >= 8);
    var fraction: ?layout.Primitive = null;
    var radical: ?layout.Primitive = null;
    var cjk: ?layout.Primitive = null;
    for (plan.primitives) |primitive| switch (primitive.value) {
        .glyph => |glyph| if (std.mem.eql(u8, glyph.text, "中文😀")) {
            cjk = primitive;
        },
        .rule => |rule| {
            if (rule.kind == .fraction) fraction = primitive;
            if (rule.kind == .radical_bar) radical = primitive;
        },
        else => {},
    };
    const bar = fraction orelse return error.ExpectedFractionRule;
    const root = radical orelse return error.ExpectedRadicalRule;
    const words = cjk orelse return error.ExpectedChineseGlyphs;
    for ([_]f32{ 1, 2 }) |scale| {
        const image = try paintFixture(t.allocator, &fonts, plan, scale);
        defer image.deinit();
        const ink = painted(image) orelse return error.NoNativeGlyphInk;
        const padding: usize = @intFromFloat(scale * fixture_margin);
        try t.expect(ink.left >= padding - 1 and ink.top >= padding - 1);
        try t.expect(ink.right <= image.width - padding + 1 and ink.bottom <= image.height - padding + 1);
        try t.expect(ink.count > 130);
        try t.expect(nearInk(image, expectedBox(plan, words, scale)));
        for ([_]layout.Primitive{ bar, root }) |primitive| {
            const expected = expectedBox(plan, primitive, scale);
            const x: usize = @intFromFloat(@floor(expected.x + expected.w / 2));
            const y: usize = @intFromFloat(@floor(expected.y + expected.h / 2));
            try t.expect(alphaAt(image, x, y) > 0);
        }
        // Check the fixture reuses rather than chooses a new draw font.
        try t.expectEqual(planned_runs, fonts.runs.items.len);
    }
}

test "native math painting refuses unmeasured font handles and excessive fixture bounds" {
    const source = "x^{2}";
    const expr = try expression.parse(t.allocator, source, .{});
    defer expr.deinit();
    var original: FontContext = .{ .a = t.allocator };
    defer original.deinit();
    const plan = try layout.layout(t.allocator, expr, source, original.provider(), .{});
    defer plan.deinit();
    var other: FontContext = .{ .a = t.allocator };
    defer other.deinit();
    try t.expectError(error.MissingExactRun, paintFixture(t.allocator, &other, plan, 1));
    try t.expectError(error.ExtentLimit, paintFixture(t.allocator, &original, plan, std.math.nan(f32)));
    const unavailable = original.provider();
    try t.expect(unavailable.glyph(unavailable.context, "\xFF", .{ .px = 15, .face = .math_upright }) == null);
    try t.expectEqual(@as(?Error, error.FontCannotDraw), original.failure);
}

test "native prepared formula owns one source and glyph context through repeated paint" {
    var source = "\\frac{x}{2}".*;
    const parsed = try expression.parse(t.allocator, &source, .{});
    defer parsed.deinit();
    var formula = try Prepared.init(t.allocator, parsed, &source, .{});
    defer formula.deinit();
    @memset(&source, '!');
    try t.expectEqualStrings("\\frac{x}{2}", formula.source);
    const image = try formula.paintMemoryFixture(t.allocator, 1);
    defer image.deinit();
    try t.expect(painted(image) != null);
}

test "native paint uses real Markdown formula bytes without consuming a quote or list prefix" {
    const markdown = @import("markdown_document.zig");
    const body = "> - $$\r\n>   \\frac{j^2}{\r\n>   \\sqrt[3]{x}}\r\n>   $$\r\n";
    const original = body.*;
    var parsed = try markdown.parse(t.allocator, body, .{});
    defer parsed.deinit();
    try t.expectEqual(@as(usize, 1), parsed.formulas.len);
    const syntax = parsed.formulas[0];
    try t.expectEqual(markdown.MathForm.block_dollar, syntax.form);
    try t.expectEqual(@as(usize, 2), syntax.parts.len);
    const seam = syntax.parts[0].logical.end;
    const trailing = syntax.sourceBoundary(seam, true) orelse return error.MissingTrailingSourceBoundary;
    const leading = syntax.sourceBoundary(seam, false) orelse return error.MissingLeadingSourceBoundary;
    try t.expectEqualStrings(">   ", body[trailing..leading]);
    // The Markdown document owns this AST; Prepared owns its draw input.
    const ast: expression.Parsed = .{ .allocator = t.allocator, .nodes = syntax.math_nodes, .root = syntax.math_root };
    var formula = try Prepared.init(t.allocator, ast, syntax.expression, .{ .style = .display, .font_px = 22 });
    defer formula.deinit();
    try t.expectEqualStrings("\\frac{j^2}{\r\n\\sqrt[3]{x}}", formula.source);
    const image = try formula.paintMemoryFixture(t.allocator, 2);
    defer image.deinit();
    var rules: usize = 0;
    for (formula.plan.primitives) |primitive| switch (primitive.value) {
        .rule => |rule| if (rule.kind == .fraction or rule.kind == .radical_bar) {
            const region = expectedBox(formula.plan, primitive, 2);
            try t.expect(nearInk(image, region));
            rules += 1;
        },
        else => {},
    };
    try t.expectEqual(@as(usize, 2), rules);
    try t.expectEqualSlices(u8, &original, body);
}

test "native Metal-bound vector resolves the exact prepared glyph and refuses color glyphs" {
    const phrase = "\\frac{j+\\beta}{\\sqrt{x}}";
    const syntax = try expression.parse(t.allocator, phrase, .{});
    defer syntax.deinit();
    var formula = try Prepared.init(t.allocator, syntax, phrase, .{ .font_px = 24, .style = .display });
    defer formula.deinit();
    const vector = try formula.outline(t.allocator);
    defer vector.deinit();
    try t.expectEqual(formula.plan.size, vector.size);
    try t.expect(vector.ops.len > 60);
    var is_curved = false;
    var closed: usize = 0;
    // Contour controls may extend slightly beyond true bezier extrema; the
    // joins either land in the measured formula box or touch its ink edge.
    const limit = struct {
        fn point(at: Point, box: layout.Box) !void {
            try t.expect(std.math.isFinite(at.x) and std.math.isFinite(at.y));
            try t.expect(at.x >= -0.5 and at.x <= box.width + 0.5);
            try t.expect(at.y >= -0.5 and at.y <= box.height() + 0.5);
        }
    };
    for (vector.ops) |op| switch (op) {
        .move, .line => |at| try limit.point(at, vector.size),
        .quad => |curve| {
            is_curved = true;
            try limit.point(curve.end, vector.size);
        },
        .cubic => |curve| {
            is_curved = true;
            try limit.point(curve.end, vector.size);
        },
        .close => closed += 1,
    };
    try t.expect(is_curved and closed >= 9);
    const with_color = "\\text{😀}";
    const colored_syntax = try expression.parse(t.allocator, with_color, .{});
    defer colored_syntax.deinit();
    var colored = try Prepared.init(t.allocator, colored_syntax, with_color, .{});
    defer colored.deinit();
    try t.expectError(error.NoOutline, colored.outline(t.allocator));
}
