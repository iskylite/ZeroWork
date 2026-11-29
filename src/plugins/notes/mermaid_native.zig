//! Paint a bounded, validated Mermaid subset using the very same CoreText
//! outlines that supplied the flowchart's label metrics. The result is one
//! trusted native fill; it contains no diagram-side executable behavior.
const std = @import("std");
const grammar = @import("mermaid_flowchart.zig");
const layout = @import("mermaid_layout.zig");
const text_native = @import("inline_text_native.zig");
const A = std.mem.Allocator;
const Point = text_native.Point;
const Rect = layout.Rect;
pub const Path = text_native.Path;

pub const Font = struct {
    context: *anyopaque,
    resolve: *const fn (*anyopaque, []const u8, f32) ?*anyopaque,
};
pub const Prepared = struct {
    width: f32,
    height: f32,
    commands: []const Path,
    glyph_commands: usize,

    pub fn deinit(self: Prepared, a: A) void {
        a.free(self.commands);
    }
};

pub const Error = grammar.Error || layout.Error || text_native.Error || error{ MermaidPaintBudget, MermaidInvalidPaint };

/// Passing no font uses the actual macOS system face for headless tests only.
/// Production callers provide the current window's resolver, never a default
/// font on failure. The arena releases shapers as well as temporary geometry
/// before returning. Each label is rendered from its original measured path.
pub fn prepare(a: A, diagram: []const u8, font_px: f32, width: f32, font: ?Font) Error!Prepared {
    if (!std.math.isFinite(font_px) or font_px < 6 or font_px > 96) return error.InvalidSize;
    if (!std.math.isFinite(width) or width < 64) return error.MermaidNoFit;
    var transient = std.heap.ArenaAllocator.init(a);
    defer transient.deinit();
    const work = transient.allocator();
    var graph = try grammar.parse(work, diagram, .{});
    defer graph.deinit();
    var labels: Measurer = .{ .a = work, .font_px = font_px, .font = font };
    var plan = layout.layout(work, &graph, .{ .context = &labels, .run = Measurer.run }, .{ .width = width }) catch |err| return labels.failure orelse err;
    defer plan.deinit();
    var commands: std.ArrayList(Path) = .empty;
    try commands.ensureTotalCapacity(work, plan.path_budget);
    var pen: Pen = .{ .cmd = &commands, .a = work, .limit = plan.path_budget };
    for (plan.edges) |*edge| try pen.edge(edge);
    for (plan.nodes) |node| try pen.node(node);
    for (plan.nodes) |node| try pen.label(&labels, node.label, .node);
    for (plan.edges) |edge| if (edge.label) |label| try pen.label(&labels, label, .edge);
    for (commands.items) |path| if (!inside(path, plan.width, plan.height)) return error.MermaidInvalidPaint;
    if (commands.items.len == 0 or commands.items.len > (layout.Limits{}).commands) return error.MermaidPaintBudget;
    return .{ .width = plan.width, .height = plan.height, .commands = try a.dupe(Path, commands.items), .glyph_commands = labels.cost };
}

const LabelPath = struct {
    source: grammar.Range,
    role: layout.TextRole,
    left: f32,
    top: f32,
    paths: []const Path,
    dimensions: layout.Metrics,
};
const Measurer = struct {
    a: A,
    font_px: f32,
    font: ?Font,
    items: std.ArrayList(LabelPath) = .empty,
    cost: usize = 0,
    failure: ?Error = null,

    fn get(m: *const Measurer, range: grammar.Range, role: layout.TextRole) ?LabelPath {
        for (m.items.items) |entry| if (std.meta.eql(entry.source, range) and entry.role == role) return entry;
        return null;
    }
    fn run(raw: *anyopaque, range: grammar.Range, bytes: []const u8, role: layout.TextRole) ?layout.Metrics {
        const m: *Measurer = @ptrCast(@alignCast(raw));
        if (m.get(range, role)) |entry| return entry.dimensions;
        return m.measure(range, bytes, role) catch |err| {
            m.failure = err;
            return null;
        };
    }
    fn measure(m: *Measurer, range: grammar.Range, bytes: []const u8, role: layout.TextRole) Error!layout.Metrics {
        const px = @max(9, m.font_px * if (role == .node) @as(f32, 1) else 0.90);
        var line = if (m.font) |font| blk: {
            const actual = font.resolve(font.context, bytes, px) orelse return error.NoOutline;
            break :blk try text_native.PreparedLine.initWithWindowFont(m.a, bytes, px, actual);
        } else try text_native.PreparedLine.init(m.a, bytes, px, .regular);
        defer line.deinit();
        const metrics = line.metrics;
        const ink = metrics.ink orelse return error.NoOutline;
        const paths = try line.outline(m.a);
        if (paths.len == 0 or paths.len > (layout.Limits{}).commands -| m.cost) return error.MermaidPaintBudget;
        const left = @min(0, ink.left);
        const top = @min(-metrics.ascent, ink.top);
        const dimensions: layout.Metrics = .{
            .width = @max(metrics.advance, ink.right) - left,
            .height = @max(metrics.descent, ink.bottom) - top,
            .glyph_commands = paths.len,
        };
        m.cost += paths.len;
        try m.items.append(m.a, .{ .source = range, .role = role, .left = left, .top = top, .paths = paths, .dimensions = dimensions });
        return dimensions;
    }
};

fn point(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}
fn at(p: Point, dx: f32, dy: f32) Point {
    return point(p.x + dx, p.y + dy);
}
fn inView(p: Point, w: f32, h: f32) bool {
    return std.math.isFinite(p.x) and std.math.isFinite(p.y) and p.x >= 0 and p.y >= 0 and p.x <= w and p.y <= h;
}
fn inside(cmd: Path, w: f32, h: f32) bool {
    return switch (cmd) {
        .move, .line => |p| inView(p, w, h),
        .quadratic => |q| inView(q.control, w, h) and inView(q.end, w, h),
        .cubic => |c| inView(c.first, w, h) and inView(c.second, w, h) and inView(c.end, w, h),
        .close => true,
    };
}

const Pen = struct {
    cmd: *std.ArrayList(Path),
    a: A,
    limit: usize,

    fn add(p: Pen, op: Path) Error!void {
        if (p.cmd.items.len >= p.limit) return error.MermaidPaintBudget;
        try p.cmd.append(p.a, op);
    }
    fn polygon(p: Pen, points: []const Point, reverse: bool) Error!void {
        if (points.len < 3) return error.MermaidInvalidPaint;
        for (0..points.len) |i| {
            const q = points[if (reverse) points.len - 1 - i else i];
            try p.add(if (i == 0) .{ .move = q } else .{ .line = q });
        }
        try p.add(.close);
    }
    fn label(p: Pen, m: *const Measurer, item: layout.Label, role: layout.TextRole) Error!void {
        const glyph = m.get(item.source, role) orelse return error.MermaidInvalidPaint;
        if (glyph.paths.len != item.glyph_commands or glyph.dimensions.width > item.bounds.width or glyph.dimensions.height > item.bounds.height) return error.MermaidInvalidPaint;
        const x = item.bounds.x + (item.bounds.width - glyph.dimensions.width) * 0.5 - glyph.left;
        const y = item.bounds.y + (item.bounds.height - glyph.dimensions.height) * 0.5 - glyph.top;
        for (glyph.paths) |op| try p.add(switch (op) {
            .move => |q| .{ .move = at(q, x, y) },
            .line => |q| .{ .line = at(q, x, y) },
            .quadratic => |q| .{ .quadratic = .{ .control = at(q.control, x, y), .end = at(q.end, x, y) } },
            .cubic => |q| .{ .cubic = .{ .first = at(q.first, x, y), .second = at(q.second, x, y), .end = at(q.end, x, y) } },
            .close => .close,
        });
    }
    fn reversePoint(rect: Rect, q: Point, reverse: bool) Point {
        return point(if (reverse) rect.right() - (q.x - rect.x) else q.x, q.y);
    }
    fn roundRect(p: Pen, r: Rect, radius: f32, reverse: bool) Error!void {
        const d = radius * 0.55228475;
        const left = r.x;
        const right = r.right();
        const top = r.y;
        const bottom = r.bottom();
        const start = point(left + radius, top);
        try p.add(.{ .move = reversePoint(r, start, reverse) });
        const corners = [_][4]Point{
            .{ point(right - radius, top), point(right - radius + d, top), point(right, top + radius - d), point(right, top + radius) },
            .{ point(right, bottom - radius), point(right, bottom - radius + d), point(right - radius + d, bottom), point(right - radius, bottom) },
            .{ point(left + radius, bottom), point(left + radius - d, bottom), point(left, bottom - radius + d), point(left, bottom - radius) },
            .{ point(left, top + radius), point(left, top + radius - d), point(left + radius - d, top), start },
        };
        for (corners) |turn| {
            try p.add(.{ .line = reversePoint(r, turn[0], reverse) });
            try p.add(.{ .cubic = .{ .first = reversePoint(r, turn[1], reverse), .second = reversePoint(r, turn[2], reverse), .end = reversePoint(r, turn[3], reverse) } });
        }
        try p.add(.close);
    }
    fn contour(p: Pen, shape: grammar.Shape, r: Rect, reverse: bool) Error!void {
        const cx = r.x + r.width * 0.5;
        const cy = r.y + r.height * 0.5;
        switch (shape) {
            .rectangle => try p.polygon(&.{ point(r.x, r.y), point(r.right(), r.y), point(r.right(), r.bottom()), point(r.x, r.bottom()) }, reverse),
            .diamond => try p.polygon(&.{ point(cx, r.y), point(r.right(), cy), point(cx, r.bottom()), point(r.x, cy) }, reverse),
            .rounded => try p.roundRect(r, if (reverse) 6.75 else 8, reverse),
            .circle => try p.roundRect(r, @min(r.width, r.height) * 0.5, reverse), // circle footprint is square
        }
    }
    fn node(p: Pen, item: layout.Node) Error!void {
        const r = item.frame;
        const line: f32 = if (item.shape == .diamond) 1.8 else 1.25;
        try p.contour(item.shape, r, false);
        // Opposite winding makes the open fill identical in paint and hit;
        // the box itself is a drawing, never a UI button or a clickable URL.
        try p.contour(item.shape, .{ .x = r.x + line, .y = r.y + line, .width = r.width - 2 * line, .height = r.height - 2 * line }, true);
    }
    fn stroke(p: Pen, a: Point, b: Point, half: f32) Error!void {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const d = @sqrt(dx * dx + dy * dy);
        if (d <= 0) return;
        const x = -dy * half / d;
        const y = dx * half / d;
        try p.polygon(&.{ at(a, x, y), at(a, -x, -y), at(b, -x, -y), at(b, x, y) }, false);
    }
    fn edge(p: Pen, item: *const layout.Edge) Error!void {
        const route = item.route();
        if (route.len < 2) return error.MermaidInvalidPaint;
        for (route[0 .. route.len - 1], route[1..], 0..) |v, w, index| {
            const a = point(v.x, v.y);
            const b = point(w.x, w.y);
            const dx = b.x - a.x;
            const dy = b.y - a.y;
            const d = @sqrt(dx * dx + dy * dy);
            if (d <= 0) return error.MermaidInvalidPaint;
            if (item.style == .dotted_arrow) {
                var from: f32 = 0;
                while (from < d) : (from += 6) {
                    const to = @min(d, from + 2);
                    try p.stroke(at(a, dx * from / d, dy * from / d), at(a, dx * to / d, dy * to / d), 0.85);
                }
            } else {
                try p.stroke(a, b, 0.75);
                if (index + 2 < route.len) try p.polygon(&.{ at(b, -0.75, -0.75), at(b, 0.75, -0.75), at(b, 0.75, 0.75), at(b, -0.75, 0.75) }, false);
            }
            if (index + 2 == route.len and item.style != .open) {
                const back = @min(7, d);
                const u = at(b, -dx * back / d, -dy * back / d);
                try p.polygon(&.{ b, at(u, -dy * 3.4 / d, dx * 3.4 / d), at(u, dy * 3.4 / d, -dx * 3.4 / d) }, false);
            }
        }
    }
};

const fixture = "flowchart LR\n  A(开始) -->|正常| B{核验}\n  B -. 重试 .-> A\n  B --- C((完成))";

test "notes Mermaid measures exact native CJK outlines and the entire diagram fits the unchanged path cap" {
    const a = std.testing.allocator;
    const picture = try prepare(a, fixture, 15, 650, null);
    defer picture.deinit(a);
    try std.testing.expect(picture.width > 250 and picture.width <= 650 and picture.height > 90 and picture.height <= 384);
    try std.testing.expect(picture.glyph_commands > 150 and picture.commands.len > picture.glyph_commands and picture.commands.len <= 4096);
    const again = try prepare(a, fixture, 15, 650, null);
    defer again.deinit(a);
    try std.testing.expectEqualDeep(picture.commands, again.commands);
    for (picture.commands) |command| try std.testing.expect(inside(command, picture.width, picture.height));
    try std.testing.expectError(error.MermaidNoFit, prepare(a, fixture, 15, 90, null));
}

test "notes Mermaid unsupported content and unavailable actual fonts stay literal" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.MermaidUnsupported, prepare(a, "graph LR\nA-->B\nclick A \"https://example.com\"", 14, 500, null));
    var evaluated: usize = 0;
    const f: Font = .{ .context = &evaluated, .resolve = struct {
        fn deny(raw: *anyopaque, _: []const u8, _: f32) ?*anyopaque {
            const number: *usize = @ptrCast(@alignCast(raw));
            number.* += 1;
            return null;
        }
    }.deny };
    try std.testing.expectError(error.MermaidUnsupported, prepare(a, "graph LR\n%%{init:{}}%%\nA-->B", 14, 500, f));
    try std.testing.expectEqual(@as(usize, 0), evaluated);
    try std.testing.expectError(error.NoOutline, prepare(a, fixture, 14, 500, f));
    try std.testing.expectEqual(@as(usize, 1), evaluated);
    try std.testing.expectError(error.UnsupportedDirection, prepare(a, "graph LR\nA[مخطط]-->B", 14, 500, null));
}

test "notes Mermaid rejects aggregate real outlines before making an over-budget native path" {
    const a = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "flowchart LR\n");
    const label = "这是一张原生流程图中文轮廓笔画用于检验总指令边界";
    for (0..12) |i| {
        var bytes: [128]u8 = undefined;
        try source.appendSlice(a, try std.fmt.bufPrint(&bytes, "N{d}[{s}]\n", .{ i, label }));
    }
    try std.testing.expectError(error.MermaidPaintBudget, prepare(a, source.items, 15, 1900, null));
}
