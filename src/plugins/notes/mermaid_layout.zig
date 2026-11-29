//! Deterministic, bounded geometry for the native Mermaid flowchart subset.
//! Pure layout: no framework, PDF, SVG, files, assets, or active links.
//! Text measurements must describe the same retained font runs later painted.
const std = @import("std");
const mermaid = @import("mermaid_flowchart.zig");
const A = std.mem.Allocator;

const max_nodes = (mermaid.Limits{}).nodes;
const max_edges = (mermaid.Limits{}).edges;
const max_points = 8;
const clear: f32 = 8;
const pad: f32 = 12;
const rank_gap: f32 = 48;
const lane_gap: f32 = 30;

pub const Point = struct {
    x: f32,
    y: f32,
    fn same(a: Point, b: Point) bool {
        return a.x == b.x and a.y == b.y;
    }
};
pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    pub fn right(r: Rect) f32 {
        return r.x + r.width;
    }
    pub fn bottom(r: Rect) f32 {
        return r.y + r.height;
    }
    fn center(r: Rect) Point {
        return .{ .x = r.x + r.width * 0.5, .y = r.y + r.height * 0.5 };
    }
    fn expanded(r: Rect, space: f32) Rect {
        return .{ .x = r.x - space, .y = r.y - space, .width = r.width + 2 * space, .height = r.height + 2 * space };
    }
    pub fn overlaps(a: Rect, b: Rect) bool {
        return a.x < b.right() and a.right() > b.x and a.y < b.bottom() and a.bottom() > b.y;
    }
    pub fn contains(r: Rect, q: Rect) bool {
        return r.x <= q.x and r.y <= q.y and r.right() >= q.right() and r.bottom() >= q.bottom();
    }
};

pub const TextRole = enum { node, edge };
pub const Metrics = struct {
    width: f32,
    height: f32,
    /// Actual vector command cost of this specific shaped run. Keeping it
    /// here makes the downstream path limit predictable before publication.
    glyph_commands: usize,
};
pub const Measure = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, mermaid.Range, []const u8, TextRole) ?Metrics,
};
pub const Limits = struct {
    /// Must be the inner viewport available to this diagram.
    width: f32 = 1000,
    height: f32 = 384,
    commands: usize = 4096,
    route_probes: usize = 8192,
    cancel: ?*const std.atomic.Value(bool) = null,
};
pub const Label = struct { source: mermaid.Range, bounds: Rect, glyph_commands: usize };
pub const Node = struct {
    index: u8,
    rank: u8,
    shape: mermaid.Shape,
    frame: Rect,
    label: Label,
};
pub const Edge = struct {
    index: u8,
    from: u8,
    to: u8,
    style: mermaid.EdgeStyle,
    /// A deterministic rank-breaker, not a change in direction or style.
    feedback: bool,
    label: ?Label,
    points: [max_points]Point = @splat(.{ .x = 0, .y = 0 }),
    length: u8 = 0,

    pub fn route(e: *const Edge) []const Point {
        return e.points[0..e.length];
    }
};
pub const Plan = struct {
    a: A,
    nodes: []Node,
    edges: []Edge,
    width: f32,
    height: f32,
    path_budget: usize,
    route_probes: usize,

    pub fn deinit(self: *Plan) void {
        self.a.free(self.edges);
        self.a.free(self.nodes);
        self.* = undefined;
    }
};

pub const Error = A.Error || error{
    MermaidInvalidGraph,
    MermaidMissingMetrics,
    MermaidNoFit,
    MermaidPathBudget,
    MermaidRoutingBudget,
    MermaidLayoutCancelled,
};

fn abort(limits: Limits) Error!void {
    if (limits.cancel) |flag| if (flag.load(.acquire)) return error.MermaidLayoutCancelled;
}

fn validNumber(v: f32) bool {
    return std.math.isFinite(v) and v > 0;
}

fn metric(graph: *const mermaid.Graph, m: Measure, range: mermaid.Range, role: TextRole) Error!Metrics {
    if (range.start >= range.end or range.end > graph.source.len or !std.unicode.utf8ValidateSlice(range.text(graph.source)))
        return error.MermaidInvalidGraph;
    var value = m.run(m.context, range, range.text(graph.source), role) orelse return error.MermaidMissingMetrics;
    if (!validNumber(value.width) or !validNumber(value.height) or value.width > 500 or value.height > 96)
        return error.MermaidMissingMetrics;
    if (value.glyph_commands == 0 or value.glyph_commands > (Limits{}).commands)
        return error.MermaidPathBudget;
    value.width = @ceil(value.width);
    value.height = @ceil(value.height);
    return value;
}

pub fn layout(a: A, graph: *const mermaid.Graph, m: Measure, limits: Limits) Error!Plan {
    try abort(limits);
    if (graph.nodes.len == 0 or graph.nodes.len > max_nodes or graph.edges.len > max_edges)
        return error.MermaidInvalidGraph;
    if (!validNumber(limits.width) or !validNumber(limits.height)) return error.MermaidNoFit;
    const axes: Axes = .{ .direction = graph.direction };
    const rank = try ranks(graph);
    const nodes = try a.alloc(Node, graph.nodes.len);
    errdefer a.free(nodes);
    const edges = try a.alloc(Edge, graph.edges.len);
    errdefer a.free(edges);
    var work: Work = .{ .nodes = nodes, .edges = edges, .limits = limits };
    var row_width: [max_nodes]f32 = @splat(0);
    var row_height: [max_nodes]f32 = @splat(0);
    var commands: CommandBudget = .{ .max = @min(limits.commands, (Limits{}).commands) };
    for (graph.nodes, nodes, 0..) |input, *out, index| {
        try abort(limits);
        const label_source = if (input.label) |label| label.source else input.id;
        const measured = axes.measure(try metric(graph, m, label_source, .node));
        const frame = footprint(input.shape, measured);
        const r = rank.depth[index];
        const x = row_width[r] + if (row_width[r] > 0) lane_gap else @as(f32, 0);
        row_width[r] = x + frame.width;
        row_height[r] = @max(row_height[r], frame.height);
        out.* = .{
            .index = @intCast(index),
            .rank = r,
            .shape = input.shape,
            .frame = .{ .x = x, .y = 0, .width = frame.width, .height = frame.height },
            .label = .{ .source = label_source, .bounds = .{ .x = 0, .y = 0, .width = measured.width, .height = measured.height }, .glyph_commands = measured.glyph_commands },
        };
        try commands.spend(measured.glyph_commands + switch (input.shape) {
            .rectangle, .diamond => @as(usize, 12),
            .rounded, .circle => 24,
        });
    }
    const max_width = @reduce(.Max, @as(@Vector(max_nodes, f32), row_width));
    var row_y: [max_nodes]f32 = @splat(0);
    for (1..rank.count) |i| row_y[i] = row_y[i - 1] + row_height[i - 1] + rank_gap;
    const laid_height = row_y[rank.count - 1] + row_height[rank.count - 1];
    const limit_width = @min(limits.width, 2048);
    const limit_height = @min(limits.height, (Limits{}).height);
    const unrotated_w = if (axes.swaps()) limit_height else limit_width;
    const unrotated_h = if (axes.swaps()) limit_width else limit_height;
    if (max_width + 2 * pad > unrotated_w or laid_height + 2 * pad > unrotated_h) return error.MermaidNoFit;
    work.body_width = max_width;
    // Width/height of the graph are exact envelope bounds, not estimates from
    // node counts. Preserve headroom for externally routed feedback lanes.
    for (nodes) |*item| {
        item.frame.x += (max_width - row_width[item.rank]) * 0.5;
        item.frame.y = row_y[item.rank] + (row_height[item.rank] - item.frame.height) * 0.5;
        const center = item.frame.center();
        item.label.bounds.x = center.x - item.label.bounds.width * 0.5;
        item.label.bounds.y = center.y - item.label.bounds.height * 0.5;
    }

    for (graph.edges, edges, 0..) |input, *out, index| {
        try abort(limits);
        const source = input.source;
        if (source.start >= source.end or source.end > graph.source.len) return error.MermaidInvalidGraph;
        var text: ?Label = null;
        if (input.label) |label| {
            const measured = axes.measure(try metric(graph, m, label.source, .edge));
            text = .{
                .source = label.source,
                .bounds = .{ .x = 0, .y = 0, .width = measured.width, .height = measured.height },
                .glyph_commands = measured.glyph_commands,
            };
            try commands.spend(measured.glyph_commands);
        }
        const candidate: Edge = .{
            .index = @intCast(index),
            .from = input.from,
            .to = input.to,
            .style = input.style,
            .feedback = rank.back[index],
            .label = text,
        };
        out.* = try work.edge(candidate);
        try commands.spend(estimateStroke(out));
        work.edge_count += 1;
    }

    var box: Box = .{};
    for (nodes) |item| box.rectangle(item.frame);
    for (edges) |*item| {
        for (item.route()) |p| box.include(p);
        if (item.label) |label| box.rectangle(label.bounds);
    }
    const normal: Rect = .{ .x = box.min.x - pad, .y = box.min.y - pad, .width = box.max.x - box.min.x + 2 * pad, .height = box.max.y - box.min.y + 2 * pad };
    const extent = axes.extent(normal);
    if (extent.width > limit_width or extent.height > limit_height) return error.MermaidNoFit;
    for (nodes) |*item| {
        item.frame = axes.rectangle(item.frame, normal);
        item.label.bounds = axes.rectangle(item.label.bounds, normal);
    }
    for (edges) |*item| {
        for (item.points[0..item.length]) |*p| p.* = axes.point(p.*, normal);
        if (item.label) |*label| label.bounds = axes.rectangle(label.bounds, normal);
    }
    try abort(limits);
    return .{
        .a = a,
        .nodes = nodes,
        .edges = edges,
        .width = extent.width,
        .height = extent.height,
        .path_budget = commands.used,
        .route_probes = work.probes,
    };
}

const CommandBudget = struct {
    max: usize,
    used: usize = 0,
    fn spend(self: *CommandBudget, count: usize) Error!void {
        if (count > self.max -| self.used) return error.MermaidPathBudget;
        self.used += count;
    }
};

fn estimateStroke(edge: *const Edge) usize {
    const points = edge.route();
    var count: usize = if (edge.style != .open) 8 else 0; // arrowhead
    for (points[0 .. points.len - 1], points[1..]) |x, y| {
        count += if (edge.style == .dotted_arrow) (@as(usize, @intFromFloat(@ceil(distance(x, y) / 6))) + 1) * 5 else 10;
    }
    return count;
}

fn footprint(shape: mermaid.Shape, measured: Metrics) Rect {
    const w = @max(64, measured.width + 22);
    const h = @max(30, measured.height + 14);
    return switch (shape) {
        .rectangle, .rounded => .{ .x = 0, .y = 0, .width = w, .height = h },
        // The complete measured label box (plus its inset) must fit in the
        // diamond/circle, not merely its centerline.
        .diamond => .{ .x = 0, .y = 0, .width = @max(64, (measured.width + 10) * 1.75), .height = @max(38, (measured.height + 7) * 2.5) },
        .circle => blk: {
            const diameter = @max(34, @ceil(@sqrt((measured.width + 10) * (measured.width + 10) + (measured.height + 10) * (measured.height + 10))));
            break :blk .{ .x = 0, .y = 0, .width = diameter, .height = diameter };
        },
    };
}

const Axes = struct {
    direction: mermaid.Direction,
    fn swaps(self: Axes) bool {
        return self.direction == .left or self.direction == .right;
    }
    fn measure(self: Axes, value: Metrics) Metrics {
        return if (self.swaps()) .{ .width = value.height, .height = value.width, .glyph_commands = value.glyph_commands } else value;
    }
    fn extent(self: Axes, r: Rect) struct { width: f32, height: f32 } {
        return if (self.swaps()) .{ .width = r.height, .height = r.width } else .{ .width = r.width, .height = r.height };
    }
    fn point(self: Axes, p: Point, canvas: Rect) Point {
        const x = p.x - canvas.x;
        const y = p.y - canvas.y;
        return switch (self.direction) {
            .down => .{ .x = x, .y = y },
            .up => .{ .x = x, .y = canvas.height - y },
            .right => .{ .x = y, .y = x },
            .left => .{ .x = canvas.height - y, .y = x },
        };
    }
    fn rectangle(self: Axes, r: Rect, canvas: Rect) Rect {
        const one = self.point(.{ .x = r.x, .y = r.y }, canvas);
        const two = self.point(.{ .x = r.right(), .y = r.bottom() }, canvas);
        return .{ .x = @min(one.x, two.x), .y = @min(one.y, two.y), .width = @abs(one.x - two.x), .height = @abs(one.y - two.y) };
    }
};

const Box = struct {
    min: Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) },
    max: Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) },
    fn include(b: *Box, p: Point) void {
        b.min = .{ .x = @min(b.min.x, p.x), .y = @min(b.min.y, p.y) };
        b.max = .{ .x = @max(b.max.x, p.x), .y = @max(b.max.y, p.y) };
    }
    fn rectangle(b: *Box, r: Rect) void {
        b.include(.{ .x = r.x, .y = r.y });
        b.include(.{ .x = r.right(), .y = r.bottom() });
    }
};

const Rank = struct { depth: [max_nodes]u8 = @splat(0), count: usize = 1, back: [max_edges]bool = @splat(false) };
fn ranks(graph: *const mermaid.Graph) Error!Rank {
    var result: Rank = .{};
    for (graph.edges) |edge| if (edge.from >= graph.nodes.len or edge.to >= graph.nodes.len) return error.MermaidInvalidGraph;
    const State = enum { missing, active, visited };
    const DFS = struct {
        fn walk(edges: []const mermaid.Edge, node: usize, state: *[max_nodes]State, back: *[max_edges]bool) void {
            state[node] = .active;
            for (edges, 0..) |edge, i| {
                if (edge.from != node) continue;
                switch (state[edge.to]) {
                    .missing => walk(edges, edge.to, state, back),
                    .active => back[i] = true,
                    .visited => {},
                }
            }
            state[node] = .visited;
        }
    };
    var state: [max_nodes]State = @splat(.missing);
    for (0..graph.nodes.len) |i| if (state[i] == .missing) DFS.walk(graph.edges, i, &state, &result.back);
    var indegree: [max_nodes]u8 = @splat(0);
    var ranked: [max_nodes]bool = @splat(false);
    for (graph.edges, 0..) |edge, i| if (!result.back[i]) {
        indegree[edge.to] += 1;
    };
    for (0..graph.nodes.len) |_| {
        var next: ?usize = null;
        for (0..graph.nodes.len) |i| {
            if (!ranked[i] and indegree[i] == 0) {
                next = i;
                break;
            }
        }
        const from = next orelse return error.MermaidInvalidGraph;
        ranked[from] = true;
        for (graph.edges, 0..) |edge, i| {
            if (edge.from != from or result.back[i]) continue;
            result.depth[edge.to] = @max(result.depth[edge.to], result.depth[from] + 1);
            indegree[edge.to] -= 1;
            result.count = @max(result.count, @as(usize, result.depth[edge.to]) + 1);
        }
    }
    return result;
}

const Port = enum { bottom, top, left, right };
const Anchor = struct { inner: Point, outer: Point };
fn port(r: Rect, p: Port) Anchor {
    const c = r.center();
    return switch (p) {
        .bottom => .{ .inner = .{ .x = c.x, .y = r.bottom() }, .outer = .{ .x = c.x, .y = r.bottom() + clear } },
        .top => .{ .inner = .{ .x = c.x, .y = r.y }, .outer = .{ .x = c.x, .y = r.y - clear } },
        .left => .{ .inner = .{ .x = r.x, .y = c.y }, .outer = .{ .x = r.x - clear, .y = c.y } },
        .right => .{ .inner = .{ .x = r.right(), .y = c.y }, .outer = .{ .x = r.right() + clear, .y = c.y } },
    };
}

fn distance(a: Point, b: Point) f32 {
    return @abs(a.x - b.x) + @abs(a.y - b.y);
}

fn segmentBlocked(a: Point, b: Point, r: Rect) bool {
    if (a.x == b.x) return a.x > r.x and a.x < r.right() and @min(a.y, b.y) < r.bottom() and @max(a.y, b.y) > r.y;
    if (a.y == b.y) return a.y > r.y and a.y < r.bottom() and @min(a.x, b.x) < r.right() and @max(a.x, b.x) > r.x;
    return true; // all published routes are orthogonal
}

fn pathBlocked(points: []const Point, r: Rect) bool {
    for (points[0 .. points.len - 1], points[1..]) |a, b| if (segmentBlocked(a, b, r)) return true;
    return false;
}

fn corners(raw: []const Point, out: *[max_points]Point) []const Point {
    var count: usize = 0;
    for (raw, 0..) |p, i| {
        if (i > 0 and i + 1 < raw.len) {
            const a = raw[i - 1];
            const b = raw[i + 1];
            if ((a.x == p.x and b.x == p.x) or (a.y == p.y and b.y == p.y)) continue;
        }
        out[count] = p;
        count += 1;
    }
    return out[0..count];
}

fn samePath(a: []const Point, b: []const Point) bool {
    var ac: [max_points]Point = undefined;
    var bc: [max_points]Point = undefined;
    const ap = corners(a, &ac);
    const bp = corners(b, &bc);
    if (ap.len != bp.len) return false;
    var forward = true;
    var reverse = true;
    for (ap, 0..) |pt, i| {
        forward = forward and pt.same(bp[i]);
        reverse = reverse and pt.same(bp[bp.len - 1 - i]);
    }
    return forward or reverse;
}

fn segmentsTouch(a: Point, b: Point, c: Point, d: Point) bool {
    return @min(a.x, b.x) <= @max(c.x, d.x) and @min(c.x, d.x) <= @max(a.x, b.x) and
        @min(a.y, b.y) <= @max(c.y, d.y) and @min(c.y, d.y) <= @max(a.y, b.y);
}

const Work = struct {
    nodes: []const Node,
    edges: []Edge,
    limits: Limits,
    edge_count: usize = 0,
    probes: usize = 0,
    body_width: f32 = 0,

    fn edge(self: *Work, e: Edge) Error!Edge {
        const from = self.nodes[e.from];
        const to = self.nodes[e.to];
        if (e.from == e.to) {
            const out = port(from.frame, .right);
            const in = port(to.frame, .top);
            // A self-edge enters an adjacent side; its arrow cannot collapse
            // into the launch stub or lie on top of the node's frame.
            for (0..4) |i| {
                const lane: f32 = 12 + @as(f32, @floatFromInt(i)) * 9;
                const x = out.outer.x + lane;
                const y = in.outer.y - lane;
                if (try self.probe(e, out, in, &.{ .{ .x = x, .y = out.outer.y }, .{ .x = x, .y = y }, .{ .x = in.outer.x, .y = y } })) |r| return r;
            }
            return error.MermaidNoFit;
        }
        if (e.feedback) {
            for ([_]Port{ .left, .right }) |side| {
                const out = port(from.frame, side);
                const in = port(to.frame, side);
                for (0..5) |i| {
                    const lane: f32 = 14 + @as(f32, @floatFromInt(i)) * 9;
                    const x = if (side == .left) -lane else self.body_width + lane;
                    if (try self.viaX(e, out, in, x)) |r| return r;
                }
                // Interior stubs may face another node at the same center.
                // Use a vertical departure around the opposite side without
                // reversing the original edge or merging it with a forward route.
                const out_top = port(from.frame, .top);
                const in_bottom = port(to.frame, .bottom);
                for (0..5) |i| {
                    const lane: f32 = 14 + @as(f32, @floatFromInt(i)) * 9;
                    const x = if (side == .left) -lane else self.body_width + lane;
                    if (try self.viaX(e, out_top, in_bottom, x)) |r| return r;
                }
            }
            return error.MermaidNoFit;
        }

        const out = port(from.frame, .bottom);
        const in = port(to.frame, .top);
        if (out.outer.x == in.outer.x and out.outer.y < in.outer.y) {
            if (try self.probe(e, out, in, &.{})) |r| return r;
        }
        const mid_y = (out.outer.y + in.outer.y) * 0.5;
        const mid_x = (out.outer.x + in.outer.x) * 0.5;
        for ([_]f32{ mid_y, out.outer.y + 5, in.outer.y - 5 }) |y| {
            if (try self.viaY(e, out, in, y)) |r| return r;
        }
        for ([_]f32{ mid_x, out.outer.x - 12, out.outer.x + 12, in.outer.x - 12, in.outer.x + 12 }) |x| {
            if (try self.viaX(e, out, in, x)) |r| return r;
        }
        // Deterministically try corridors on both sides of each padded blocker.
        for (self.nodes) |blocker| {
            const f = blocker.frame;
            for ([_]f32{ f.x - clear, f.right() + clear }) |x| {
                if (try self.viaX(e, out, in, x)) |r| return r;
            }
            for ([_]f32{ f.y - clear, f.bottom() + clear }) |y| {
                if (try self.viaY(e, out, in, y)) |r| return r;
            }
        }
        // Final finite outer dogleg. A dense diagram that cannot be routed
        // inside this budget returns source; never omit an edge or label.
        for ([_]f32{ -14, self.body_width + 14 }) |x| {
            if (try self.probe(e, out, in, &.{
                .{ .x = out.outer.x, .y = out.outer.y + 5 },
                .{ .x = x, .y = out.outer.y + 5 },
                .{ .x = x, .y = in.outer.y - 5 },
                .{ .x = in.outer.x, .y = in.outer.y - 5 },
            })) |r| return r;
        }
        return error.MermaidNoFit;
    }

    fn viaX(self: *Work, e: Edge, out: Anchor, in: Anchor, x: f32) Error!?Edge {
        return self.probe(e, out, in, &.{ .{ .x = x, .y = out.outer.y }, .{ .x = x, .y = in.outer.y } });
    }

    fn viaY(self: *Work, e: Edge, out: Anchor, in: Anchor, y: f32) Error!?Edge {
        return self.probe(e, out, in, &.{ .{ .x = out.outer.x, .y = y }, .{ .x = in.outer.x, .y = y } });
    }

    fn probe(self: *Work, input: Edge, out: Anchor, in: Anchor, middle: []const Point) Error!?Edge {
        if (self.probes >= @min(self.limits.route_probes, (Limits{}).route_probes)) return error.MermaidRoutingBudget;
        self.probes += 1;
        if (self.probes % 16 == 0) try abort(self.limits);
        var e = input;
        appendPoint(&e, out.inner);
        appendPoint(&e, out.outer);
        for (middle) |p| appendPoint(&e, p);
        appendPoint(&e, in.outer);
        appendPoint(&e, in.inner);
        const line = e.route();
        if (line.len < 2 or !simple(line)) return null;
        for (self.nodes, 0..) |node, i| {
            const no_go = node.frame.expanded(clear - 0.01);
            for (line[0 .. line.len - 1], line[1..], 0..) |from, to, k| {
                if ((input.from == i and k == 0) or (input.to == i and k + 2 == line.len)) continue;
                if (segmentBlocked(from, to, no_go)) return null;
            }
        }
        for (self.edges[0..self.edge_count]) |*old| {
            if (samePath(line, old.route())) return null;
            if (old.label) |label| if (pathBlocked(line, label.bounds.expanded(3))) return null;
        }
        if (e.label) |*lbl| {
            lbl.bounds = self.placeLabel(line, lbl.bounds) orelse return null;
        }
        return e;
    }

    fn appendPoint(e: *Edge, p: Point) void {
        const i = e.length;
        if (i > 0 and p.same(e.points[i - 1])) return;
        // Collinear stubs must stay as proof of the boundary transition;
        // compacting them would exempt a long line from a node collision.
        std.debug.assert(i < e.points.len);
        e.points[i] = p;
        e.length += 1;
    }

    fn simple(points: []const Point) bool {
        for (points[0 .. points.len - 1], points[1..], 0..) |a, b, i| {
            if (a.x != b.x and a.y != b.y) return false;
            if (i + 2 == points.len) continue;
            const c = points[i + 2];
            if (distance(a, c) < @max(distance(a, b), distance(b, c))) return false;
            if (a.x == b.x and b.x == c.x and (a.y - b.y) * (c.y - b.y) > 0) return false;
            if (a.y == b.y and b.y == c.y and (a.x - b.x) * (c.x - b.x) > 0) return false;
            for (i + 2..points.len - 1) |later| if (segmentsTouch(a, b, points[later], points[later + 1])) return false;
        }
        return true;
    }

    fn placeLabel(self: *const Work, points: []const Point, text: Rect) ?Rect {
        // Prefer long segments away from arrow stubs. Text is always upright,
        // even for RL and BT, because only boxes/routes are mirrored.
        var best: ?Rect = null;
        var best_length: f32 = -1;
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            const length = distance(a, b);
            if (length < 14 or length <= best_length) continue;
            const x = (a.x + b.x) * 0.5;
            const y = (a.y + b.y) * 0.5;
            const label_slots = if (a.y == b.y)
                [_]Rect{
                    .{ .x = x - text.width * 0.5, .y = y - text.height - 5, .width = text.width, .height = text.height },
                    .{ .x = x - text.width * 0.5, .y = y + 5, .width = text.width, .height = text.height },
                }
            else
                [_]Rect{
                    .{ .x = x + 5, .y = y - text.height * 0.5, .width = text.width, .height = text.height },
                    .{ .x = x - text.width - 5, .y = y - text.height * 0.5, .width = text.width, .height = text.height },
                };
            for (label_slots) |slot| {
                if (!self.labelFits(slot, points)) continue;
                best = slot;
                best_length = length;
                break;
            }
        }
        return best;
    }

    fn labelFits(self: *const Work, label: Rect, current: []const Point) bool {
        const spaced = label.expanded(3);
        for (self.nodes) |node| if (spaced.overlaps(node.frame.expanded(2))) return false;
        if (pathBlocked(current, spaced)) return false;
        for (self.edges[0..self.edge_count]) |*e| {
            if (e.label) |old| if (spaced.overlaps(old.bounds.expanded(2))) return false;
            if (pathBlocked(e.route(), spaced)) return false;
        }
        return true;
    }
};

const TestFont = struct {
    calls: usize = 0,
    missing: bool = false,
    heavy: bool = false,

    fn provider(self: *TestFont) Measure {
        return .{ .context = self, .run = measureRun };
    }
    fn measureRun(raw: *anyopaque, range: mermaid.Range, text: []const u8, role: TextRole) ?Metrics {
        const self: *TestFont = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.missing or range.end - range.start != text.len) return null;
        var chars: usize = 0;
        var multibyte: usize = 0;
        for (text) |ch| if (ch & 0xc0 != 0x80) {
            chars += 1;
            if (ch >= 128) multibyte += 1;
        };
        const height: f32 = if (role == .node) 15 else 12;
        return .{
            .width = @floatFromInt((chars - multibyte) * 8 + multibyte * 14),
            .height = height,
            .glyph_commands = if (self.heavy) 4096 else chars * 16,
        };
    }
};

fn containsPoint(r: Rect, p: Point) bool {
    return p.x >= r.x and p.x <= r.right() and p.y >= r.y and p.y <= r.bottom();
}

fn expectClean(plan: *const Plan, graph: *const mermaid.Graph) !void {
    try std.testing.expect(plan.width > 0 and plan.height > 0);
    try std.testing.expectEqual(graph.nodes.len, plan.nodes.len);
    try std.testing.expectEqual(graph.edges.len, plan.edges.len);
    const envelope: Rect = .{ .x = 0, .y = 0, .width = plan.width, .height = plan.height };
    for (plan.nodes, 0..) |node, i| {
        try std.testing.expect(envelope.contains(node.frame));
        try std.testing.expect(node.frame.contains(node.label.bounds));
        try std.testing.expectEqual(i, node.index);
        for (plan.nodes[i + 1 ..]) |other| try std.testing.expect(!node.frame.overlaps(other.frame));
    }
    for (plan.edges, 0..) |*edge, i| {
        try std.testing.expectEqual(i, edge.index);
        try std.testing.expectEqual(graph.edges[i].from, edge.from);
        try std.testing.expectEqual(graph.edges[i].to, edge.to);
        try std.testing.expectEqual(graph.edges[i].style, edge.style);
        const points = edge.route();
        try std.testing.expect(containsPoint(plan.nodes[edge.from].frame, points[0]));
        try std.testing.expect(containsPoint(plan.nodes[edge.to].frame, points[points.len - 1]));
        for (points) |p| try std.testing.expect(containsPoint(envelope, p));
        for (plan.nodes) |node| try std.testing.expect(!pathBlocked(points, node.frame));
        for (plan.edges) |*other| if (other.label) |lbl| {
            try std.testing.expect(envelope.contains(lbl.bounds));
            try std.testing.expect(!pathBlocked(points, lbl.bounds));
            for (plan.nodes) |node| try std.testing.expect(!lbl.bounds.overlaps(node.frame));
        };
        for (plan.edges[i + 1 ..]) |*other| {
            try std.testing.expect(!samePath(points, other.route()));
            if (edge.label) |left| if (other.label) |right| try std.testing.expect(!left.bounds.overlaps(right.bounds));
        }
    }
}

test "Mermaid layout draws every labelled fanout and feedback edge without crossing labels or nodes" {
    const a = std.testing.allocator;
    const source = "flowchart TD\r\nA[开始] --> B{健康?}\r\n" ++
        "B -->|是| C(执行); B -->|否| D(诊断)\r\nC --> E((报告)); D --> E\r\n" ++
        "D -. 重试 .-> B\r\nX[独立节点]\r\n";
    var graph = try mermaid.parse(a, source, .{});
    defer graph.deinit();
    var font: TestFont = .{};
    var result = layout(a, &graph, font.provider(), .{}) catch |err| {
        std.debug.print("branch+feedback layout failed: {s}\n", .{@errorName(err)});
        return err;
    };
    defer result.deinit();
    try expectClean(&result, &graph);
    try std.testing.expectEqual(@as(usize, 9), font.calls);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 2, 3, 0 }, &.{
        result.nodes[0].rank, result.nodes[1].rank, result.nodes[2].rank, result.nodes[3].rank, result.nodes[4].rank, result.nodes[5].rank,
    });
    try std.testing.expect(result.edges[5].feedback);
    try std.testing.expectEqualStrings("重试", result.edges[5].label.?.source.text(source));
    var second = try layout(a, &graph, font.provider(), .{});
    defer second.deinit();
    try std.testing.expectEqual(result.route_probes, second.route_probes);
    try std.testing.expectEqual(result.path_budget, second.path_budget);
    for (result.nodes, second.nodes) |first, copy| try std.testing.expectEqualDeep(first, copy);
    for (result.edges, second.edges) |first, copy| try std.testing.expectEqualDeep(first, copy);
}

test "Mermaid layout keeps two-way cycles, parallel arrows, and a true self-loop distinct" {
    const a = std.testing.allocator;
    var graph = try mermaid.parse(a, "graph LR\nA --> B; B --> A; A --> B; A --> A", .{});
    defer graph.deinit();
    var font: TestFont = .{};
    var result = try layout(a, &graph, font.provider(), .{});
    defer result.deinit();
    try expectClean(&result, &graph);
    try std.testing.expect(result.edges[1].feedback);
    try std.testing.expect(result.edges[3].feedback);
    try std.testing.expect(result.edges[3].length >= 6);
    try std.testing.expect(result.nodes[1].frame.x > result.nodes[0].frame.right());
}

test "Mermaid directions preserve upright measured labels while reversing rank placement" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "TD", "TB", "BT", "LR", "RL" }, 0..) |dir, i| {
        var buf: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf, "flowchart {s}\nA[长节点] -->|中文| B(目标)", .{dir});
        var graph = try mermaid.parse(a, source, .{});
        defer graph.deinit();
        var font: TestFont = .{};
        var result = try layout(a, &graph, font.provider(), .{});
        defer result.deinit();
        try expectClean(&result, &graph);
        const first = result.nodes[0].frame;
        const second = result.nodes[1].frame;
        try std.testing.expect(switch (i) {
            0, 1 => first.bottom() < second.y,
            2 => first.y > second.bottom(),
            3 => first.right() < second.x,
            else => first.x > second.right(),
        });
        try std.testing.expectEqual(@as(f32, 42), result.nodes[0].label.bounds.width);
        try std.testing.expectEqual(@as(f32, 15), result.nodes[0].label.bounds.height);
        try std.testing.expectEqual(@as(f32, 28), result.edges[0].label.?.bounds.width);
        try std.testing.expectEqual(@as(f32, 12), result.edges[0].label.?.bounds.height);
    }
}

test "Mermaid layout returns no partial geometry on limits, missing text metrics or cancellation" {
    const a = std.testing.allocator;
    var graph = try mermaid.parse(a, "flowchart TD\nA[正文] -->|无丢失| B\nB --> A", .{});
    defer graph.deinit();
    var font: TestFont = .{};
    try std.testing.expectError(error.MermaidNoFit, layout(a, &graph, font.provider(), .{ .width = 48 }));
    try std.testing.expectError(error.MermaidNoFit, layout(a, &graph, font.provider(), .{ .height = 80 }));
    try std.testing.expectError(error.MermaidNoFit, layout(a, &graph, font.provider(), .{ .width = std.math.nan(f32) }));
    try std.testing.expectError(error.MermaidPathBudget, layout(a, &graph, font.provider(), .{ .commands = 5 }));
    try std.testing.expectError(error.MermaidRoutingBudget, layout(a, &graph, font.provider(), .{ .route_probes = 0 }));
    font.heavy = true;
    try std.testing.expectError(error.MermaidPathBudget, layout(a, &graph, font.provider(), .{}));
    font.heavy = false;
    font.missing = true;
    try std.testing.expectError(error.MermaidMissingMetrics, layout(a, &graph, font.provider(), .{}));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.MermaidLayoutCancelled, layout(a, &graph, font.provider(), .{ .cancel = &cancelled }));
    try std.testing.expectEqualStrings("无丢失", graph.edges[0].label.?.source.text(graph.source)); // immutable source
}

test "Mermaid seeded mixed graph matrix is either complete and valid or explicitly unfit" {
    const a = std.testing.allocator;
    var randoms = std.Random.DefaultPrng.init(0x3320cafe);
    const r = randoms.random();
    const directions = [_][]const u8{ "TD", "TB", "BT", "LR", "RL" };
    var accepted: usize = 0;
    var refused: usize = 0;
    for (0..96) |case| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(a);
        const dir = directions[case % directions.len];
        const num_nodes = r.intRangeAtMost(usize, 2, 7);
        var scratch: [64]u8 = undefined;
        try source.appendSlice(a, try std.fmt.bufPrint(&scratch, "graph {s}\n", .{dir}));
        for (0..num_nodes) |node| {
            try source.appendSlice(a, try std.fmt.bufPrint(&scratch, "node{d}[项{d}]\n", .{ node, node }));
        }
        for (0..r.intRangeAtMost(usize, 1, 10)) |_| {
            const from = r.uintLessThan(usize, num_nodes);
            const to = r.uintLessThan(usize, num_nodes);
            const op: []const u8 = switch (r.uintLessThan(u8, 4)) {
                0 => "-->",
                1 => "-->|标签|",
                2 => "-.->",
                else => "---",
            };
            try source.appendSlice(a, try std.fmt.bufPrint(&scratch, "node{d} {s} node{d}\n", .{ from, op, to }));
        }
        var graph = try mermaid.parse(a, source.items, .{});
        defer graph.deinit();
        var font: TestFont = .{};
        var result = layout(a, &graph, font.provider(), .{}) catch |err| switch (err) {
            error.MermaidNoFit, error.MermaidPathBudget, error.MermaidRoutingBudget => {
                refused += 1;
                continue;
            },
            else => return err,
        };
        defer result.deinit();
        try expectClean(&result, &graph);
        accepted += 1;
    }
    try std.testing.expect(accepted >= 30 and refused >= 5);
    try std.testing.expectEqual(@as(usize, 96), accepted + refused);
}

test "Mermaid parse and layout release every partial allocation on failure" {
    const Failure = struct {
        fn run(a: A) !void {
            var graph = try mermaid.parse(a, "flowchart TB\nA[源] -->|标签| B(目的); B --> A; A --> A", .{});
            defer graph.deinit();
            var font: TestFont = .{};
            var result = try layout(a, &graph, font.provider(), .{});
            defer result.deinit();
            try expectClean(&result, &graph);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Failure.run, .{});
}
