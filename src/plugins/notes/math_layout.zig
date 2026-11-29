//! Platform-independent geometry for the bounded Note math AST. This module
//! does not import the UI or shape glyphs itself. A native measurer supplies
//! ink-safe advances and baseline extents, and the same output plan can drive
//! the eventual view, accessibility coordinates, and vector export.
const std = @import("std");
const math = @import("math_expression.zig");

pub const Style = enum { display, text, script, scriptscript };
pub const Face = enum { math_upright, math_italic, roman, bold };
pub const Font = struct { px: f32, face: Face };
pub const Point = struct { x: f32 = 0, y: f32 = 0 };

/// Coordinates use the root **alphabetic baseline** at y=0; y increases down.
/// A shaped run consumes width >= its painted extent. `origin_inset`
/// reserves any ink left of the font's actual glyph origin: the adapter
/// submits the whole ink-safe width and the plan shifts the drawing origin
/// accordingly. All sizes are in logical pixels.
pub const Metrics = struct { width: f32, ascent: f32, descent: f32, origin_inset: f32 = 0 };
pub const Box = struct {
    width: f32 = 0,
    ascent: f32 = 0,
    descent: f32 = 0,

    pub fn height(self: Box) f32 {
        return self.ascent + self.descent;
    }

    pub fn rect(self: Box, at: Point) Rect {
        return .{ .x = at.x, .y = at.y - self.ascent, .w = self.width, .h = self.height() };
    }

    fn include(self: *Box, child: Box, relative: Point) void {
        self.width = @max(self.width, relative.x + child.width);
        self.ascent = @max(self.ascent, child.ascent - relative.y);
        self.descent = @max(self.descent, child.descent + relative.y);
    }

    fn ink(self: *Box, rectangle: Rect) void {
        self.width = @max(self.width, rectangle.x + rectangle.w);
        self.ascent = @max(self.ascent, -rectangle.y);
        self.descent = @max(self.descent, rectangle.y + rectangle.h);
    }
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
pub const Region = struct { node: math.Ref, source: math.Range, rect: Rect, baseline: f32 };
pub const Measure = struct {
    context: *anyopaque,
    glyph: *const fn (*anyopaque, []const u8, Font) ?Metrics,
};

/// Fallback em fractions. The native adapter can supply measured OpenType
/// MATH design constants per face without changing the ownership of geometry.
pub const Constants = struct {
    axis: f32 = 0.25,
    fraction_rule: f32 = 0.065,
    fraction_pad: f32 = 0.13,
    numerator_gap: f32 = 0.15,
    denominator_gap: f32 = 0.16,
    superscript_shift: f32 = 0.54,
    subscript_shift: f32 = 0.30,
    script_gap: f32 = 0.19,
    side_script_pad: f32 = 0.045,
    script_scale: f32 = 0.72,
    scriptscript_scale: f32 = 0.57,
    radical_gap: f32 = 0.095,
    radical_rule: f32 = 0.065,
    radical_lead: f32 = 0.53,
    accent_gap: f32 = 0.11,
};

pub const Options = struct {
    font_px: f32 = 16,
    style: Style = .text,
    constants: Constants = .{},
    max_width: f32 = 4096,
    max_height: f32 = 4096,
    max_primitives: usize = 4096,
};

pub const RuleKind = enum { fraction, radical_bar, accent_bar };
pub const StrokeKind = enum { radical };
pub const Primitive = struct {
    node: math.Ref,
    source: math.Range,
    value: Value,

    pub const Value = union(enum) {
        glyph: Glyph,
        rule: struct { kind: RuleKind, rect: Rect },
        stroke: struct { kind: StrokeKind, from: Point, to: Point, width: f32 },
    };

    pub const Glyph = struct { text: []const u8, font: Font, baseline: Point, extents: Box, origin_inset: f32 = 0 };

    pub fn rect(self: Primitive) Rect {
        return switch (self.value) {
            .glyph => |glyph| glyph.extents.rect(.{ .x = glyph.baseline.x - glyph.origin_inset, .y = glyph.baseline.y }),
            .rule => |rule| rule.rect,
            .stroke => |segment| strokeRect(segment.from, segment.to, segment.width),
        };
    }
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    size: Box,
    /// Glyph strings borrow the supplied math source or static symbols.
    primitives: []const Primitive,
    /// Entries expose original byte ranges, not visible-substitution offsets.
    regions: []const Region,

    pub fn deinit(self: Plan) void {
        self.allocator.free(self.primitives);
        self.allocator.free(self.regions);
    }
};

pub const LayoutError = std.mem.Allocator.Error || error{ InvalidOptions, InvalidTree, UnavailableGlyph, InvalidMetrics, ExtentLimit, PrimitiveLimit, DepthLimit };

pub fn layout(a: std.mem.Allocator, expr: math.Parsed, source: []const u8, measure: Measure, options: Options) LayoutError!Plan {
    if (!ok(options.font_px, 6, 128) or !ok(options.max_width, 1, 4096) or !ok(options.max_height, 1, 4096) or
        options.max_primitives == 0 or options.max_primitives > 4096 or !validConstants(options.constants)) return error.InvalidOptions;
    if (expr.nodes.len == 0 or expr.nodes.len > (math.Limits{}).nodes or expr.root >= expr.nodes.len or
        source.len > (math.Limits{}).bytes or !std.unicode.utf8ValidateSlice(source)) return error.InvalidTree;
    const entries = try a.alloc(Entry, expr.nodes.len);
    defer a.free(entries);
    @memset(entries, .{});
    var builder: Builder = .{ .a = a, .source = source, .expr = expr, .measure = measure, .options = options, .entries = entries };
    defer builder.primitives.deinit(a);
    defer builder.regions.deinit(a);
    const root = try builder.compute(expr.root, .{ .style = options.style }, 0);
    if (builder.count != expr.nodes.len) return error.InvalidTree;
    // Counts are exact after measurement. No speculative shrink/copy or
    // allocator-address-dependent path at publication.
    try builder.regions.ensureTotalCapacityPrecise(a, builder.count);
    try builder.primitives.ensureTotalCapacityPrecise(a, builder.primitive_count);
    try builder.emit(expr.root, .{}, 0);
    for (builder.primitives.items) |part| if (!contained(root, part.rect())) return error.ExtentLimit;
    for (builder.regions.items) |region| if (!contained(root, region.rect)) return error.ExtentLimit;
    return .{ .allocator = a, .size = root, .primitives = builder.primitives.toOwnedSliceAssert(), .regions = builder.regions.toOwnedSliceAssert() };
}

const Context = struct { style: Style, face: ?Face = null };
const Visit = enum { new, active, ready };
const Entry = struct {
    state: Visit = .new,
    size: Box = .{},
    // Parent-relative origin of this node's own baseline.
    at: Point = .{},
    class: math.AtomClass = .ordinary,
    local: [4]Primitive.Value = undefined,
    used: u8 = 0,
};

const Builder = struct {
    a: std.mem.Allocator,
    source: []const u8,
    expr: math.Parsed,
    measure: Measure,
    options: Options,
    entries: []Entry,
    count: usize = 0,
    primitive_count: usize = 0,
    primitives: std.ArrayList(Primitive) = .empty,
    regions: std.ArrayList(Region) = .empty,

    fn compute(self: *Builder, index: math.Ref, context: Context, depth: usize) LayoutError!Box {
        if (depth > (math.Limits{}).depth) return error.DepthLimit;
        if (index >= self.entries.len) return error.InvalidTree;
        const entry = &self.entries[index];
        const node = self.expr.nodes[index];
        if (entry.state != .new or !self.rangeValid(node.range)) return error.InvalidTree;
        entry.state = .active;
        const px = self.pixelSize(context.style);
        const box = switch (node.value) {
            .row => |child| try self.row(child, context, depth),
            .literal => |literal| rendered: {
                if (!self.rangeValid(literal.display) or literal.display.start < node.range.start or literal.display.end > node.range.end) return error.InvalidTree;
                entry.class = literal.class;
                const face = context.face orelse defaultLiteralFace(literal.class, literal.display.text(self.source));
                break :rendered try self.placeGlyph(index, literal.display.text(self.source), .{ .px = px, .face = face }, .{});
            },
            .symbol => |symbol| rendered: {
                entry.class = symbol.class;
                const face = context.face orelse if (symbol.class == .ordinary and greek(symbol.glyph)) Face.math_italic else Face.math_upright;
                break :rendered try self.placeGlyph(index, symbol.glyph, .{ .px = px, .face = face }, .{});
            },
            .spacing => Box{},
            .fraction => |part| try self.fraction(index, part, context, depth),
            .radical => |part| try self.radical(index, part, context, depth),
            .script => |part| try self.script(index, part, context, depth),
            .styled => |styled| rendered: {
                const face: Face = switch (styled.style) {
                    .roman => .roman,
                    .italic => .math_italic,
                    .bold => .bold,
                };
                const child = try self.compute(styled.body, .{ .style = context.style, .face = face }, depth + 1);
                entry.class = self.entries[styled.body].class;
                break :rendered child;
            },
            .accent => |a| try self.accent(index, a, context, depth),
        };
        try self.bounds(box);
        entry.size = box;
        entry.state = .ready;
        self.count += 1;
        return box;
    }

    fn row(self: *Builder, first: ?math.Ref, context: Context, depth: usize) LayoutError!Box {
        var box: Box = .{};
        var child = first;
        var x: f32 = 0;
        var previous: ?math.AtomClass = null;
        const px = self.pixelSize(context.style);
        while (child) |id| {
            const size = try self.compute(id, context, depth + 1);
            const node = self.expr.nodes[id];
            if (node.value == .spacing) {
                // Explicit negative mu spacing may move ink closer by design;
                // automatic operators never create negative space or overlap.
                x = @max(0, x + @as(f32, @floatFromInt(node.value.spacing)) / 18 * px);
                self.entries[id].at = .{ .x = x };
                box.width = @max(box.width, x);
            } else {
                const class = effectiveClass(self.entries[id].class, previous, node.next != null);
                if (previous) |prior| x += spacing(prior, class, context.style) * px;
                self.entries[id].at = .{ .x = x };
                box.include(size, self.entries[id].at);
                x += size.width;
                previous = class;
            }
            if (!ok(x, 0, self.options.max_width)) return error.ExtentLimit;
            child = node.next;
        }
        return box;
    }

    fn fraction(self: *Builder, index: math.Ref, value: @FieldType(math.Node.Value, "fraction"), context: Context, depth: usize) LayoutError!Box {
        const constants = self.options.constants;
        const mode: Style = switch (value.style) {
            .inherit => context.style,
            .display => .display,
            .text => .text,
        };
        const px = self.pixelSize(mode);
        const nested = Context{ .style = fractionChild(mode), .face = context.face };
        const numerator = try self.compute(value.numerator, nested, depth + 1);
        const denominator = try self.compute(value.denominator, nested, depth + 1);
        const edge = constants.fraction_pad * px;
        const bar_width = @max(numerator.width, denominator.width) + 2 * edge;
        const weight = constants.fraction_rule * px;
        const bar_y = -constants.axis * px - weight / 2;
        const n_at: Point = .{
            .x = (bar_width - numerator.width) / 2,
            .y = bar_y - constants.numerator_gap * px - numerator.descent,
        };
        const d_at: Point = .{
            .x = (bar_width - denominator.width) / 2,
            .y = bar_y + weight + constants.denominator_gap * px + denominator.ascent,
        };
        self.entries[value.numerator].at = n_at;
        self.entries[value.denominator].at = d_at;
        var box: Box = .{};
        box.include(numerator, n_at);
        box.include(denominator, d_at);
        const line: Rect = .{ .x = 0, .y = bar_y, .w = bar_width, .h = weight };
        try self.decorate(index, .{ .rule = .{ .kind = .fraction, .rect = line } });
        box.ink(line);
        return box;
    }

    fn radical(self: *Builder, index: math.Ref, value: @FieldType(math.Node.Value, "radical"), context: Context, depth: usize) LayoutError!Box {
        const c = self.options.constants;
        const px = self.pixelSize(context.style);
        const body = try self.compute(value.body, context, depth + 1);
        const degree: ?Box = if (value.degree) |id| try self.compute(id, .{ .style = .scriptscript, .face = context.face }, depth + 1) else null;
        const width = c.radical_rule * px;
        const pad = c.radical_gap * px;
        const stem = c.radical_lead * px;
        const y = -body.ascent - pad - width;
        const stem_x = if (degree) |basis| basis.width + pad else 0;
        const body_at: Point = .{ .x = stem_x + stem + @max(pad, width / 2) };
        const extra_overhang = pad;
        self.entries[value.body].at = body_at;
        var box: Box = .{};
        box.include(body, body_at);
        if (degree) |power| {
            const at: Point = .{ .x = 0, .y = y + px * 0.23 - power.descent };
            self.entries[value.degree.?].at = at;
            box.include(power, at);
        }
        // Bottom-to-top vector stem stretches with the exact body ascent and
        // descent, not by swapping in an oversized Unicode radical glyph.
        const p0: Point = .{ .x = stem_x + width / 2, .y = px * 0.03 };
        const p1: Point = .{ .x = stem_x + stem * 0.24, .y = -px * 0.08 };
        const p2: Point = .{ .x = stem_x + stem * 0.56, .y = @max(body.descent, px * 0.19) };
        const p3: Point = .{ .x = stem_x + stem, .y = y + width / 2 };
        const path = [_]Point{ p0, p1, p2, p3 };
        for (path[0..3], path[1..]) |from, to| {
            try self.decorate(index, .{ .stroke = .{ .kind = .radical, .from = from, .to = to, .width = width } });
            box.ink(strokeRect(from, to, width));
        }
        const line: Rect = .{ .x = p3.x, .y = y, .w = body_at.x + body.width + extra_overhang - p3.x, .h = width };
        try self.decorate(index, .{ .rule = .{ .kind = .radical_bar, .rect = line } });
        box.ink(line);
        return box;
    }

    fn script(self: *Builder, index: math.Ref, value: @FieldType(math.Node.Value, "script"), context: Context, depth: usize) LayoutError!Box {
        const base = try self.compute(value.base, context, depth + 1);
        self.entries[index].class = self.entries[value.base].class;
        const small: Context = .{ .style = scriptChild(context.style), .face = context.face };
        const upper: ?Box = if (value.upper) |id| try self.compute(id, small, depth + 1) else null;
        const lower: ?Box = if (value.lower) |id| try self.compute(id, small, depth + 1) else null;
        if (upper == null and lower == null) return error.InvalidTree;
        const px = self.pixelSize(context.style);
        const c = self.options.constants;
        if (context.style == .display and useVerticalLimits(self.expr.nodes[value.base].value)) {
            const width = @max(base.width, @max(if (upper) |item| item.width else 0, if (lower) |item| item.width else 0));
            self.entries[value.base].at = .{ .x = (width - base.width) / 2 };
            var box: Box = .{};
            box.include(base, self.entries[value.base].at);
            if (upper) |item| {
                const at: Point = .{ .x = (width - item.width) / 2, .y = -base.ascent - c.script_gap * px - item.descent };
                self.entries[value.upper.?].at = at;
                box.include(item, at);
            }
            if (lower) |item| {
                const at: Point = .{ .x = (width - item.width) / 2, .y = base.descent + c.script_gap * px + item.ascent };
                self.entries[value.lower.?].at = at;
                box.include(item, at);
            }
            return box;
        }
        var up: f32 = if (upper) |item| @max(c.superscript_shift * px, base.ascent * 0.55 + item.descent) else 0;
        var down: f32 = if (lower) |item| @max(c.subscript_shift * px, base.descent * 0.8 + item.ascent * 0.56) else 0;
        if (upper) |a| if (lower) |b| {
            const gap = up + down - a.descent - b.ascent;
            const correction = @max(0, c.script_gap * px - gap) / 2;
            up += correction;
            down += correction;
        };
        const x = base.width + c.side_script_pad * px;
        var box = base;
        if (upper) |item| {
            const at: Point = .{ .x = x, .y = -up };
            self.entries[value.upper.?].at = at;
            box.include(item, at);
        }
        if (lower) |item| {
            const at: Point = .{ .x = x, .y = down };
            self.entries[value.lower.?].at = at;
            box.include(item, at);
        }
        return box;
    }

    fn accent(self: *Builder, index: math.Ref, value: @FieldType(math.Node.Value, "accent"), context: Context, depth: usize) LayoutError!Box {
        const base = try self.compute(value.body, context, depth + 1);
        self.entries[index].class = self.entries[value.body].class;
        const c = self.options.constants;
        const px = self.pixelSize(context.style);
        const gap = c.accent_gap * px;
        var box = base;
        if (value.style == .bar) {
            const h = c.fraction_rule * px;
            const line: Rect = .{ .x = 0, .y = -base.ascent - gap - h, .w = @max(base.width, px * 0.2), .h = h };
            try self.decorate(index, .{ .rule = .{ .kind = .accent_bar, .rect = line } });
            box.ink(line);
            return box;
        }
        const ink = accentGlyph(value.style);
        const font: Font = .{ .px = @max(4, px * 0.74), .face = .math_upright };
        const measured = try self.measureGlyph(ink, font);
        const mark = measured.size;
        const width = @max(base.width, mark.width);
        const body_at: Point = .{ .x = (width - base.width) / 2 };
        self.entries[value.body].at = body_at;
        box.include(base, body_at);
        const glyph_at: Point = .{ .x = (width - mark.width) / 2, .y = -base.ascent - gap - mark.descent };
        try self.decorate(index, .{ .glyph = makeGlyph(ink, font, glyph_at, measured) });
        box.include(mark, glyph_at);
        return box;
    }

    fn placeGlyph(self: *Builder, index: math.Ref, text: []const u8, font: Font, at: Point) LayoutError!Box {
        if (text.len == 0) return .{};
        const metric = try self.measureGlyph(text, font);
        try self.decorate(index, .{ .glyph = makeGlyph(text, font, at, metric) });
        return metric.size;
    }

    const Measured = struct { size: Box, origin_inset: f32 };

    fn makeGlyph(text: []const u8, font: Font, at: Point, metric: Measured) Primitive.Glyph {
        return .{ .text = text, .font = font, .baseline = .{ .x = at.x + metric.origin_inset, .y = at.y }, .extents = metric.size, .origin_inset = metric.origin_inset };
    }

    fn measureGlyph(self: *const Builder, text: []const u8, font: Font) LayoutError!Measured {
        const measured = self.measure.glyph(self.measure.context, text, font) orelse return error.UnavailableGlyph;
        if (!ok(measured.width, 0, 4096) or !ok(measured.ascent, 0, 4096) or !ok(measured.descent, 0, 4096) or
            !ok(measured.origin_inset, 0, measured.width) or measured.ascent + measured.descent <= 0 or measured.width == 0) return error.InvalidMetrics;
        return .{ .size = .{ .width = measured.width, .ascent = measured.ascent, .descent = measured.descent }, .origin_inset = measured.origin_inset };
    }

    fn decorate(self: *Builder, index: math.Ref, primitive: Primitive.Value) LayoutError!void {
        const entry = &self.entries[index];
        if (self.primitive_count >= self.options.max_primitives or entry.used >= entry.local.len) return error.PrimitiveLimit;
        entry.local[entry.used] = primitive;
        entry.used += 1;
        self.primitive_count += 1;
    }

    fn emit(self: *Builder, index: math.Ref, origin: Point, depth: usize) LayoutError!void {
        if (depth > (math.Limits{}).depth) return error.DepthLimit;
        const node = self.expr.nodes[index];
        const entry = &self.entries[index];
        const at = addPoint(origin, entry.at);
        self.regions.appendAssumeCapacity(.{ .node = index, .source = node.range, .rect = entry.size.rect(at), .baseline = at.y });
        for (entry.local[0..entry.used]) |local| {
            var value = local;
            switch (value) {
                .glyph => |*glyph| glyph.baseline = addPoint(glyph.baseline, at),
                .rule => |*rule| {
                    rule.rect.x += at.x;
                    rule.rect.y += at.y;
                },
                .stroke => |*stroke| {
                    stroke.from = addPoint(stroke.from, at);
                    stroke.to = addPoint(stroke.to, at);
                },
            }
            self.primitives.appendAssumeCapacity(.{ .node = index, .source = node.range, .value = value });
        }
        switch (node.value) {
            .row => |first_child| {
                var child = first_child;
                while (child) |idx| {
                    try self.emit(idx, at, depth + 1);
                    child = self.expr.nodes[idx].next;
                }
            },
            .fraction => |value| {
                try self.emit(value.numerator, at, depth + 1);
                try self.emit(value.denominator, at, depth + 1);
            },
            .radical => |value| {
                if (value.degree) |degree| try self.emit(degree, at, depth + 1);
                try self.emit(value.body, at, depth + 1);
            },
            .script => |value| {
                try self.emit(value.base, at, depth + 1);
                if (value.upper) |upper| try self.emit(upper, at, depth + 1);
                if (value.lower) |lower| try self.emit(lower, at, depth + 1);
            },
            .styled => |value| try self.emit(value.body, at, depth + 1),
            .accent => |value| try self.emit(value.body, at, depth + 1),
            .literal, .symbol, .spacing => {},
        }
    }

    fn pixelSize(self: *const Builder, style: Style) f32 {
        const scale: f32 = switch (style) {
            .display, .text => 1,
            .script => self.options.constants.script_scale,
            .scriptscript => self.options.constants.scriptscript_scale,
        };
        return @max(4, self.options.font_px * scale);
    }

    fn bounds(self: *const Builder, box: Box) LayoutError!void {
        if (!ok(box.width, 0, self.options.max_width) or !ok(box.height(), 0, self.options.max_height)) return error.ExtentLimit;
    }

    fn rangeValid(self: *const Builder, range: math.Range) bool {
        return range.start <= range.end and terminalByte(self.source, range.start) and terminalByte(self.source, range.end);
    }
};

fn contained(box: Box, rect: Rect) bool {
    // Inputs are limited to 4096 logical px; tolerate one Float rounding
    // step across nested addition without admitting visible clipping.
    const rounding: f32 = 0.002;
    return ok(rect.w, 0, box.width + rounding) and ok(rect.h, 0, box.height() + rounding) and
        ok(rect.x, -rounding, box.width + rounding) and rect.x + rect.w <= box.width + rounding and
        ok(rect.y, -box.ascent - rounding, box.descent + rounding) and rect.y + rect.h <= box.descent + rounding;
}

fn ok(value: f32, minimum: f32, maximum: f32) bool {
    return std.math.isFinite(value) and value >= minimum and value <= maximum;
}

fn validConstants(constants: Constants) bool {
    inline for (@typeInfo(Constants).@"struct".field_names) |name| {
        if (!ok(@field(constants, name), 0, 2)) return false;
    }
    return constants.fraction_rule >= 0.01 and constants.radical_rule >= 0.01 and
        constants.radical_lead >= constants.radical_rule * 3 and
        constants.script_scale >= 0.4 and constants.script_scale <= 1 and
        constants.scriptscript_scale >= 0.3 and constants.scriptscript_scale <= constants.script_scale;
}

fn terminalByte(source: []const u8, at: usize) bool {
    return at == source.len or (at < source.len and source[at] & 0xc0 != 0x80);
}

fn addPoint(a: Point, b: Point) Point {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn strokeRect(from: Point, to: Point, width: f32) Rect {
    return .{ .x = @min(from.x, to.x) - width / 2, .y = @min(from.y, to.y) - width / 2, .w = @abs(from.x - to.x) + width, .h = @abs(from.y - to.y) + width };
}

fn fractionChild(style: Style) Style {
    return switch (style) {
        .display => .text,
        .text => .script,
        .script, .scriptscript => .scriptscript,
    };
}

fn scriptChild(style: Style) Style {
    return switch (style) {
        .display, .text => .script,
        .script, .scriptscript => .scriptscript,
    };
}

fn defaultLiteralFace(class: math.AtomClass, text: []const u8) Face {
    if (class == .text or class == .operator) return .roman;
    if (class == .ordinary and text.len != 0 and (std.ascii.isAlphabetic(text[0]) or greek(text))) return .math_italic;
    return .math_upright;
}

fn greek(text: []const u8) bool {
    if (text.len != 2) return false;
    const rune = std.unicode.utf8Decode(text) catch return false;
    return rune >= 0x370 and rune <= 0x3ff;
}

fn useVerticalLimits(value: math.Node.Value) bool {
    return switch (value) {
        .symbol => |symbol| symbol.limits == .display_vertical,
        .literal => false,
        else => false,
    };
}

fn effectiveClass(value: math.AtomClass, previous: ?math.AtomClass, has_next: bool) math.AtomClass {
    if (value != .binary) return value;
    if (!has_next) return .ordinary;
    return switch (previous orelse return .ordinary) {
        .open, .operator, .large_operator, .relation, .binary, .punctuation => .ordinary,
        else => value,
    };
}

fn spacing(left: math.AtomClass, right: math.AtomClass, style: Style) f32 {
    if (left == .open or right == .close or right == .punctuation) return 0;
    const shrink: f32 = if (style == .script or style == .scriptscript) 0.65 else 1;
    if (left == .relation or right == .relation) return shrink * 5 / 18;
    if (left == .binary or right == .binary) return shrink * 4 / 18;
    if (left == .operator or left == .large_operator or left == .punctuation or right == .operator or right == .large_operator) return shrink * 3 / 18;
    return 0;
}

fn accentGlyph(value: math.Accent) []const u8 {
    return switch (value) {
        .hat => "ˆ",
        .vector => "→",
        .dot => "˙",
        .double_dot => "¨",
        .tilde => "˜",
        .bar => unreachable,
    };
}

const t = std.testing;
const epsilon: f32 = 0.0005;
const Fixture = struct {
    calls: usize = 0,
    fail: enum { none, nil, invalid } = .none,
    fn glyph(raw: *anyopaque, text: []const u8, font: Font) ?Metrics {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.fail == .nil) return null;
        if (self.fail == .invalid) return .{ .width = std.math.nan(f32), .ascent = 2, .descent = 1 };
        const runes = std.unicode.utf8CountCodepoints(text) catch return null;
        const count: f32 = @floatFromInt(runes);
        const cw: f32 = if (font.face == .bold) 0.64 else if (font.face == .roman) 0.59 else 0.55;
        return .{ .width = @max(0.22, cw * count) * font.px, .ascent = 0.76 * font.px, .descent = 0.21 * font.px };
    }
    fn provider(self: *Fixture) Measure {
        return .{ .context = self, .glyph = glyph };
    }
};

fn regionFor(plan: Plan, id: math.Ref) !Region {
    for (plan.regions) |region| if (region.node == id) return region;
    return error.TestExpectedEqual;
}

fn ruleFor(plan: Plan, id: math.Ref, kind: RuleKind) !Rect {
    for (plan.primitives) |item| {
        if (item.node == id and item.value == .rule and item.value.rule.kind == kind) return item.value.rule.rect;
    }
    return error.TestExpectedEqual;
}

fn sharesRootBounds(plan: Plan, source: []const u8) !void {
    try t.expect(plan.size.width > 0 and plan.size.height() > 0);
    for (plan.primitives) |primitive| {
        const rect = primitive.rect();
        try t.expect(ok(rect.w, 0, plan.size.width + epsilon) and ok(rect.h, 0, plan.size.height() + epsilon));
        try t.expect(rect.x >= -epsilon and rect.x + rect.w <= plan.size.width + epsilon);
        try t.expect(rect.y >= -plan.size.ascent - epsilon and rect.y + rect.h <= plan.size.descent + epsilon);
        try t.expect(std.unicode.utf8ValidateSlice(primitive.source.text(source)));
    }
    for (plan.regions) |region| {
        try t.expect(region.rect.x >= -epsilon and region.rect.x + region.rect.w <= plan.size.width + epsilon);
        try t.expect(region.rect.y >= -plan.size.ascent - epsilon and region.rect.y + region.rect.h <= plan.size.descent + epsilon);
        try t.expect(region.baseline >= region.rect.y - epsilon and region.baseline <= region.rect.y + region.rect.h + epsilon);
        try t.expect(std.unicode.utf8ValidateSlice(region.source.text(source)));
    }
}

test "native math layout fraction rule separates centered numerator and denominator" {
    const source = "\\dfrac{x_i^{2}+\\alpha}{\\sqrt[3]{y}}";
    const expr = try math.parse(t.allocator, source, .{});
    defer expr.deinit();
    var fixture: Fixture = .{};
    const plan = try layout(t.allocator, expr, source, fixture.provider(), .{ .font_px = 20 });
    defer plan.deinit();
    const index = expr.nodes[expr.root].value.row.?;
    const fraction = expr.nodes[index].value.fraction;
    const bar = try ruleFor(plan, index, .fraction);
    const n = try regionFor(plan, fraction.numerator);
    const d = try regionFor(plan, fraction.denominator);
    try t.expect(n.rect.y + n.rect.h < bar.y);
    try t.expect(d.rect.y > bar.y + bar.h);
    try t.expect(n.baseline < 0 and d.baseline > 0 and bar.y < 0);
    try t.expectApproxEqAbs(@as(f32, bar.x + bar.w / 2), n.rect.x + n.rect.w / 2, epsilon);
    try t.expectApproxEqAbs(@as(f32, bar.x + bar.w / 2), d.rect.x + d.rect.w / 2, epsilon);
    try t.expectEqualStrings("{x_i^{2}+\\alpha}", n.source.text(source));
    try t.expectEqualStrings("{\\sqrt[3]{y}}", d.source.text(source));
    try t.expectEqual(plan.regions.len, expr.nodes.len);
    try sharesRootBounds(plan, source);
}

test "native math layout vector radical expands to nested body and excludes root degree ink" {
    const source = "\\sqrt[3]{\\frac{1}{x_0}}";
    const expr = try math.parse(t.allocator, source, .{});
    defer expr.deinit();
    var fixture: Fixture = .{};
    const plan = try layout(t.allocator, expr, source, fixture.provider(), .{ .font_px = 26, .style = .display });
    defer plan.deinit();
    const root = expr.nodes[expr.root].value.row.?;
    const radical_value = expr.nodes[root].value.radical;
    const radical_bar = try ruleFor(plan, root, .radical_bar);
    const body = try regionFor(plan, radical_value.body);
    const degree = try regionFor(plan, radical_value.degree.?);
    try t.expect(radical_bar.y + radical_bar.h < body.rect.y);
    try t.expect(radical_bar.x < body.rect.x and radical_bar.x + radical_bar.w > body.rect.x + body.rect.w);
    var strokes: usize = 0;
    for (plan.primitives) |item| {
        if (item.node == root and item.value == .stroke) {
            const leg = item.rect();
            strokes += 1;
            try t.expect(leg.x >= degree.rect.x + degree.rect.w);
            try t.expect(leg.x + leg.w <= body.rect.x + epsilon);
        }
    }
    try t.expectEqual(@as(usize, 3), strokes);
    try sharesRootBounds(plan, source);
}

test "native math layout paired side scripts avoid ink collision and display sums center their limits" {
    const source = "x_{10}^{ab} + \\sum_{i=0}^{n}";
    const expr = try math.parse(t.allocator, source, .{});
    defer expr.deinit();
    var fixture: Fixture = .{};
    const plan = try layout(t.allocator, expr, source, fixture.provider(), .{ .font_px = 28, .style = .display });
    defer plan.deinit();
    const x = expr.nodes[expr.root].value.row.?;
    const scripts = expr.nodes[x].value.script;
    const x_region = try regionFor(plan, scripts.base);
    const lower = try regionFor(plan, scripts.lower.?);
    const upper = try regionFor(plan, scripts.upper.?);
    try t.expect(lower.rect.x > x_region.rect.x + x_region.rect.w and upper.rect.x > x_region.rect.x + x_region.rect.w);
    try t.expect(upper.rect.y + upper.rect.h < lower.rect.y);
    try t.expect(upper.baseline < x_region.baseline and lower.baseline > x_region.baseline);
    const sum = expr.nodes[expr.nodes[x].next.?].next.?;
    const sum_script = expr.nodes[sum].value.script;
    const large = try regionFor(plan, sum_script.base);
    const above = try regionFor(plan, sum_script.upper.?);
    const below = try regionFor(plan, sum_script.lower.?);
    try t.expect(above.rect.y + above.rect.h < large.rect.y);
    try t.expect(below.rect.y > large.rect.y + large.rect.h);
    try t.expectApproxEqAbs(large.rect.x + large.rect.w / 2, above.rect.x + above.rect.w / 2, epsilon);
    try t.expectApproxEqAbs(large.rect.x + large.rect.w / 2, below.rect.x + below.rect.w / 2, epsilon);
    try sharesRootBounds(plan, source);

    const text_plan = try layout(t.allocator, expr, source, fixture.provider(), .{ .font_px = 28, .style = .text });
    defer text_plan.deinit();
    const text_above = try regionFor(text_plan, sum_script.upper.?);
    const text_base = try regionFor(text_plan, sum_script.base);
    try t.expect(text_above.rect.x > text_base.rect.x + text_base.rect.w);
    try sharesRootBounds(text_plan, source);
}

test "native math layout accents attach to measured bodies and CJK text keeps original bytes" {
    const source = "\\bar{ab}+\\hat{宽}+\\text{汉字😀}";
    const expr = try math.parse(t.allocator, source, .{});
    defer expr.deinit();
    var fixture: Fixture = .{};
    const plan = try layout(t.allocator, expr, source, fixture.provider(), .{});
    defer plan.deinit();
    const first = expr.nodes[expr.root].value.row.?;
    const bar = try ruleFor(plan, first, .accent_bar);
    const bar_body = try regionFor(plan, expr.nodes[first].value.accent.body);
    try t.expect(bar.y + bar.h < bar_body.rect.y);
    try t.expectApproxEqAbs(bar_body.rect.w, bar.w, epsilon);
    var text_seen = false;
    var hat_seen = false;
    for (plan.primitives) |item| switch (item.value) {
        .glyph => |glyph| {
            if (std.mem.eql(u8, glyph.text, "汉字😀")) {
                text_seen = true;
                try t.expectEqual(Face.roman, glyph.font.face);
                try t.expectEqualStrings("\\text{汉字😀}", item.source.text(source));
            }
            if (std.mem.eql(u8, glyph.text, "ˆ")) {
                hat_seen = true;
                const body = try regionFor(plan, expr.nodes[item.node].value.accent.body);
                const measured = item.rect();
                try t.expect(measured.y + measured.h < body.rect.y);
                try t.expectApproxEqAbs(measured.x + measured.w / 2, body.rect.x + body.rect.w / 2, epsilon);
            }
        },
        else => {},
    };
    try t.expect(text_seen and hat_seen);
    try sharesRootBounds(plan, source);
}

test "native math layout fail-closed on malformed metrics cycles and max extent/primitive bounds" {
    const source = "\\sqrt[3]{\\frac{1}{x_0}}";
    const expr = try math.parse(t.allocator, source, .{});
    defer expr.deinit();
    var fixture: Fixture = .{};
    try t.expectError(error.ExtentLimit, layout(t.allocator, expr, source, fixture.provider(), .{ .max_width = 2 }));
    try t.expectError(error.ExtentLimit, layout(t.allocator, expr, source, fixture.provider(), .{ .max_height = 2 }));
    try t.expectError(error.PrimitiveLimit, layout(t.allocator, expr, source, fixture.provider(), .{ .max_primitives = 2 }));
    try t.expectError(error.InvalidOptions, layout(t.allocator, expr, source, fixture.provider(), .{ .font_px = std.math.inf(f32) }));
    try t.expectError(error.InvalidOptions, layout(t.allocator, expr, source, fixture.provider(), .{ .constants = .{ .radical_rule = 1 } }));
    fixture.fail = .invalid;
    try t.expectError(error.InvalidMetrics, layout(t.allocator, expr, source, fixture.provider(), .{}));
    fixture.fail = .nil;
    try t.expectError(error.UnavailableGlyph, layout(t.allocator, expr, source, fixture.provider(), .{}));
    fixture.fail = .none;
    const forged: math.Parsed = .{
        .allocator = t.allocator,
        .nodes = &.{.{ .range = .{ .start = 0, .end = 1 }, .value = .{ .row = 0 } }},
        .root = 0,
    };
    try t.expectError(error.InvalidTree, layout(t.allocator, forged, source, fixture.provider(), .{}));
    const alloc_test = struct {
        fn run(a: std.mem.Allocator, parsed: math.Parsed, text: []const u8) !void {
            var m: Fixture = .{};
            const plan = try layout(a, parsed, text, m.provider(), .{});
            defer plan.deinit();
            try sharesRootBounds(plan, text);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, alloc_test.run, .{ expr, source });
}

test "native math layout measurements scale safely through all script and display styles" {
    const inputs = [_][]const u8{
        "x^{x^x}",                                                    "-x + a = \\frac{\\pi}{2}",                             "\\quad x\\!y", "\\frac{}{x}",
        "\\sqrt{\\sqrt[5]{\\frac{\\alpha_{0}}{\\vec{a}+\\int^1_0}}}", "\\mathrm{abc}+\\hat{a}+\\dot{b}+\\ddot{c}+\\tilde{d}",
    };
    for (inputs) |source| {
        const expr = try math.parse(t.allocator, source, .{});
        defer expr.deinit();
        for ([_]Style{ .display, .text, .script, .scriptscript }) |style| {
            for ([_]f32{ 6, 16, 69 }) |px| {
                var fixture: Fixture = .{};
                const plan = try layout(t.allocator, expr, source, fixture.provider(), .{ .font_px = px, .style = style });
                defer plan.deinit();
                try sharesRootBounds(plan, source);
            }
        }
    }
}

test "native math layout normalizes negative italic bearings without changing source or baseline" {
    const source = "f_1";
    const expr = try math.parse(t.allocator, source, .{});
    defer expr.deinit();
    const Provider = struct {
        fn measure(_: *anyopaque, text: []const u8, _: Font) ?Metrics {
            return if (std.mem.eql(u8, text, "f")) .{ .width = 11, .ascent = 16, .descent = 3, .origin_inset = 2.5 } else .{
                .width = 5,
                .ascent = 7,
                .descent = 2,
            };
        }
    };
    var state: u8 = 0;
    const plan = try layout(t.allocator, expr, source, .{ .context = &state, .glyph = Provider.measure }, .{});
    defer plan.deinit();
    const base = plan.primitives[0];
    try t.expectEqualStrings("f", base.source.text(source));
    try t.expectEqual(@as(f32, 2.5), base.value.glyph.baseline.x);
    try t.expectEqual(@as(f32, 0), base.value.glyph.baseline.y);
    try t.expectEqual(@as(f32, 0), base.rect().x);
    try t.expectEqual(@as(f32, 11), base.rect().w);
    try t.expect(plan.primitives[1].rect().x > base.rect().w);
    try sharesRootBounds(plan, source);
}
