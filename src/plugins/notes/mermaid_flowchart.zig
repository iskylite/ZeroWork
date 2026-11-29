//! A finite, all-or-nothing subset of Mermaid Flowcharts. No config, program,
//! asset, URL, markup, or user style is resolved by this parser. The caller
//! keeps the original Markdown; every span borrows its UTF-8 diagram body.
const std = @import("std");
const A = std.mem.Allocator;

pub const Direction = enum { down, up, right, left };
pub const Shape = enum { rectangle, rounded, diamond, circle };
pub const EdgeStyle = enum { arrow, open, dotted_arrow };
pub const Range = struct {
    start: usize,
    end: usize,
    pub fn text(self: Range, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }
    fn len(self: Range) usize {
        return self.end - self.start;
    }
};

pub const Label = struct { source: Range };
pub const Node = struct {
    id: Range,
    declaration: Range,
    label: ?Label = null,
    shape: Shape = .rectangle,
    explicit_shape: bool = false,

    pub fn text(self: Node, source: []const u8) []const u8 {
        return if (self.label) |label| label.source.text(source) else self.id.text(source);
    }
};
pub const Edge = struct {
    from: u8,
    to: u8,
    style: EdgeStyle,
    label: ?Label,
    /// Starts at the operator, not the previous element of a chain.
    source: Range,
};

pub const Limits = struct {
    bytes: usize = 8192,
    lines: usize = 96,
    nodes: usize = 24,
    edges: usize = 48,
    label_bytes: usize = 96,
    label_total: usize = 1024,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Graph = struct {
    allocator: A,
    source: []const u8,
    nodes: []Node,
    edges: []Edge,
    direction: Direction,
    header: Range,

    pub fn deinit(self: *Graph) void {
        self.allocator.free(self.edges);
        self.allocator.free(self.nodes);
        self.* = undefined;
    }
};

pub const Error = A.Error || error{ MermaidUnsupported, MermaidInvalid, MermaidBudget, MermaidCancelled };

fn abort(limits: Limits) Error!void {
    if (limits.cancel) |flag| if (flag.load(.acquire)) return error.MermaidCancelled;
}

pub fn parse(a: A, source: []const u8, limits: Limits) Error!Graph {
    try abort(limits);
    if (source.len > @min(limits.bytes, (Limits{}).bytes)) return error.MermaidBudget;
    if (!std.unicode.utf8ValidateSlice(source)) return error.MermaidInvalid;
    var bag: Builder = .{ .a = a, .source = source, .limits = limits };
    defer bag.nodes.deinit(a);
    defer bag.edges.deinit(a);
    var pos: usize = 0;
    var lines: usize = 0;
    while (pos < source.len) {
        try abort(limits);
        if (lines == @min(limits.lines, (Limits{}).lines)) return error.MermaidBudget;
        lines += 1;
        const end = pos + (std.mem.indexOfAny(u8, source[pos..], "\r\n") orelse source.len - pos);
        try bag.line(pos, end);
        pos = end;
        if (pos < source.len and source[pos] == '\r') pos += 1;
        if (pos < source.len and source[pos] == '\n') pos += 1;
    }
    const header = bag.header orelse return error.MermaidUnsupported;
    if (bag.nodes.items.len == 0) return error.MermaidInvalid;
    try abort(limits);
    const owned_nodes = try bag.nodes.toOwnedSlice(a);
    errdefer a.free(owned_nodes);
    const owned_edges = try bag.edges.toOwnedSlice(a);
    return .{
        .allocator = a,
        .source = source,
        .nodes = owned_nodes,
        .edges = owned_edges,
        .direction = header.direction,
        .header = header.source,
    };
}

const Header = struct { direction: Direction, source: Range };
const Endpoint = struct { id: u8, span: Range };
const Operator = struct { style: EdgeStyle, label: ?Label = null };

const Builder = struct {
    a: A,
    source: []const u8,
    limits: Limits,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    header: ?Header = null,
    labels_seen: usize = 0,

    fn line(self: *Builder, first: usize, end: usize) Error!void {
        var c = Line{ .source = self.source, .pos = first, .end = end };
        _ = c.space();
        if (c.done()) return;
        if (c.starts("%%")) {
            // Mermaid comments are whole physical lines; init directives are
            // not comments and are unsupported, even in nominal strict mode.
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, c.source[c.pos + 2 .. c.end], " \t"), "{")) return error.MermaidUnsupported;
            return;
        }
        if (self.header == null) {
            const start = c.pos;
            const word = c.word() catch |err| switch (err) {
                error.MermaidInvalid => return error.MermaidUnsupported,
                else => return err,
            };
            const keyword_src = word.text(self.source);
            if (!std.mem.eql(u8, keyword_src, "flowchart") and !std.mem.eql(u8, keyword_src, "graph")) return error.MermaidUnsupported;
            if (!c.space()) return error.MermaidInvalid;
            const direction = (try c.word()).text(self.source);
            const kind = std.StaticStringMap(Direction).initComptime(.{
                .{ "TB", .down }, .{ "TD", .down }, .{ "BT", .up }, .{ "LR", .right }, .{ "RL", .left },
            }).get(direction) orelse return error.MermaidUnsupported;
            self.header = .{ .direction = kind, .source = .{ .start = start, .end = c.pos } };
            _ = c.space();
            if (c.done()) return;
            if (!c.take(";")) return error.MermaidUnsupported;
            _ = c.space();
        }
        while (!c.done()) {
            const from = try self.endpoint(&c);
            try self.chain(&c, from);
            _ = c.space();
            if (c.done()) return;
            if (!c.take(";")) return error.MermaidUnsupported;
            _ = c.space();
        }
    }

    fn endpoint(self: *Builder, c: *Line) Error!Endpoint {
        const start = c.pos;
        const id = try c.word();
        if (reserved(id.text(self.source))) return error.MermaidUnsupported;
        var shape: Shape = .rectangle;
        var label: ?Label = null;
        if (c.take("[") or c.take("((") or c.take("(") or c.take("{")) {
            const marker = c.source[id.end];
            shape = switch (marker) {
                '[' => .rectangle,
                '{' => .diamond,
                '(' => if (c.pos == id.end + 2) .circle else .rounded,
                else => unreachable,
            };
            const close: []const u8 = switch (shape) {
                .rectangle => "]",
                .rounded => ")",
                .diamond => "}",
                .circle => "))",
            };
            label = try self.delimited(c, close);
        }
        const span: Range = .{ .start = start, .end = c.pos };
        for (self.nodes.items, 0..) |*node, idx| {
            if (!std.mem.eql(u8, node.id.text(self.source), id.text(self.source))) continue;
            if (label) |value| {
                if (node.explicit_shape and node.shape != shape) return error.MermaidUnsupported;
                node.label = value;
                node.shape = shape;
                node.explicit_shape = true;
                node.declaration = span;
            }
            return .{ .id = @intCast(idx), .span = span };
        }
        if (self.nodes.items.len >= @min(self.limits.nodes, (Limits{}).nodes)) return error.MermaidBudget;
        const slot = self.nodes.items.len;
        try self.nodes.append(self.a, .{ .id = id, .declaration = span, .label = label, .shape = shape, .explicit_shape = label != null });
        return .{ .id = @intCast(slot), .span = span };
    }

    fn chain(self: *Builder, c: *Line, initial: Endpoint) Error!void {
        var from = initial;
        while (true) {
            _ = c.space();
            if (c.done() or c.starts(";")) return;
            const op_begin = c.pos;
            const op = try self.operator(c);
            const gap = c.space();
            // Mermaid uses adjoining x/o as cross or circle open-link
            // terminals. Do not reinterpret those tokens as node names.
            if (!gap and op.style == .open and op.label == null and
                (c.starts("x") or c.starts("o"))) return error.MermaidUnsupported;
            const to = try self.endpoint(c);
            if (self.edges.items.len >= @min(self.limits.edges, (Limits{}).edges)) return error.MermaidBudget;
            try self.edges.append(self.a, .{
                .from = from.id,
                .to = to.id,
                .style = op.style,
                .label = op.label,
                .source = .{ .start = op_begin, .end = to.span.end },
            });
            from = to;
        }
    }

    fn operator(self: *Builder, c: *Line) Error!Operator {
        if (c.take("-.->")) return .{ .style = .dotted_arrow };
        if (c.take("-.")) {
            if (!c.space()) return error.MermaidUnsupported;
            return .{ .style = .dotted_arrow, .label = try self.delimited(c, ".->") };
        }
        const style: EdgeStyle = if (c.take("-->")) .arrow else if (c.take("---")) .open else return error.MermaidUnsupported;
        const after_operator = c.pos;
        _ = c.space();
        if (c.take("|")) return .{ .style = style, .label = try self.delimited(c, "|") };
        c.pos = after_operator;
        return .{ .style = style };
    }

    fn delimited(self: *Builder, c: *Line, end_marker: []const u8) Error!Label {
        _ = c.space();
        const quoted = c.take("\"");
        const first = c.pos;
        var end: usize = undefined;
        if (quoted) {
            end = first + (std.mem.indexOfScalar(u8, c.source[first..c.end], '"') orelse return error.MermaidInvalid);
            c.pos = end + 1;
            _ = c.space();
            if (!c.take(end_marker)) return error.MermaidInvalid;
        } else {
            end = first + (std.mem.indexOf(u8, c.source[first..c.end], end_marker) orelse return error.MermaidInvalid);
            c.pos = end + end_marker.len;
            while (end > first and horizontal(c.source[end - 1])) end -= 1;
        }
        const span: Range = .{ .start = first, .end = end };
        if (span.len() == 0) return error.MermaidInvalid;
        if (span.len() > @min(self.limits.label_bytes, (Limits{}).label_bytes) or
            span.len() > @min(self.limits.label_total, (Limits{}).label_total) -| self.labels_seen) return error.MermaidBudget;
        const label = span.text(self.source);
        for (label) |ch| {
            if (ch < 32 or ch == 127 or ch == '\\' or ch == '`' or ch == '<' or ch == '>') return error.MermaidUnsupported;
            if (!quoted and (ch == '[' or ch == ']' or ch == '(' or ch == ')' or ch == '{' or ch == '}' or ch == '"' or ch == '|' or ch == ';')) return error.MermaidUnsupported;
        }
        // Do not guess about Mermaid entity escapes or bidi control metadata.
        if (std.mem.indexOfScalar(u8, label, '#') != null or
            std.mem.indexOf(u8, label, "\xef\xbb\xbf") != null or
            hasLayoutControls(label)) return error.MermaidUnsupported;
        self.labels_seen += span.len();
        return .{ .source = span };
    }
};

fn hasLayoutControls(label: []const u8) bool {
    var c1: usize = 0;
    while (c1 + 1 < label.len) : (c1 += 1) if (label[c1] == 0xc2 and label[c1 + 1] >= 0x80 and label[c1 + 1] <= 0x9f) return true;
    var i: usize = 0;
    while (i + 2 < label.len) : (i += 1) {
        if ((label[i] == 0xe2 and label[i + 1] == 0x80 and label[i + 2] >= 0xa8 and label[i + 2] <= 0xae) or
            (label[i] == 0xe2 and label[i + 1] == 0x81 and label[i + 2] >= 0xa6 and label[i + 2] <= 0xa9)) return true;
    }
    return false;
}

fn reserved(word: []const u8) bool {
    const keys = std.StaticStringMap(void).initComptime(.{
        .{"end"},  .{"graph"},     .{"flowchart"}, .{"subgraph"}, .{"direction"}, .{"class"},    .{"classDef"}, .{"click"},
        .{"link"}, .{"linkStyle"}, .{"style"},     .{"href"},     .{"accTitle"},  .{"accDescr"}, .{"default"},  .{"callback"},
    });
    return keys.has(word);
}

fn horizontal(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

const Line = struct {
    source: []const u8,
    pos: usize,
    end: usize,
    fn done(self: Line) bool {
        return self.pos >= self.end;
    }
    fn starts(self: Line, value: []const u8) bool {
        return std.mem.startsWith(u8, self.source[self.pos..self.end], value);
    }
    fn take(self: *Line, value: []const u8) bool {
        if (!self.starts(value)) return false;
        self.pos += value.len;
        return true;
    }
    fn space(self: *Line) bool {
        const start = self.pos;
        while (!self.done() and horizontal(self.source[self.pos])) self.pos += 1;
        return self.pos != start;
    }
    fn word(self: *Line) Error!Range {
        const first = self.pos;
        if (self.done() or !(std.ascii.isAlphabetic(self.source[self.pos]) or self.source[self.pos] == '_')) return error.MermaidInvalid;
        self.pos += 1;
        while (!self.done() and (std.ascii.isAlphanumeric(self.source[self.pos]) or self.source[self.pos] == '_')) self.pos += 1;
        if (self.pos - first > 32) return error.MermaidBudget;
        return .{ .start = first, .end = self.pos };
    }
};

test "Mermaid subset keeps exact CRLF/UTF-8 source and stable node declarations" {
    const a = std.testing.allocator;
    const source = "%% 注释\r\nflowchart TD\r\n" ++
        "A[\"检查 [POD7]; 中文\"] --> B{健康?}; B -->|是| C(执行)\r\n" ++
        "B -. 重试 .-> A\r\nC --- D((结束))\r\nA[最终检查]\r\nD --> D\r\n";
    var graph = try parse(a, source, .{});
    defer graph.deinit();
    try std.testing.expectEqualStrings("flowchart TD", graph.header.text(source));
    try std.testing.expectEqual(Direction.down, graph.direction);
    try std.testing.expectEqual(@as(usize, 4), graph.nodes.len);
    try std.testing.expectEqualStrings("最终检查", graph.nodes[0].text(source));
    try std.testing.expectEqualStrings("A[最终检查]", graph.nodes[0].declaration.text(source));
    try std.testing.expectEqual(Shape.diamond, graph.nodes[1].shape);
    try std.testing.expectEqual(Shape.rounded, graph.nodes[2].shape);
    try std.testing.expectEqual(Shape.circle, graph.nodes[3].shape);
    try std.testing.expectEqual(@as(usize, 5), graph.edges.len);
    try std.testing.expectEqualStrings("是", graph.edges[1].label.?.source.text(source));
    try std.testing.expectEqualStrings("-. 重试 .-> A", graph.edges[2].source.text(source));
    try std.testing.expectEqual(EdgeStyle.dotted_arrow, graph.edges[2].style);
    try std.testing.expectEqual(EdgeStyle.open, graph.edges[3].style);
    try std.testing.expectEqual(graph.edges[4].from, graph.edges[4].to);
}

test "Mermaid accepts five orientation tokens, chained and isolated nodes" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "TB", "TD", "BT", "LR", "RL" }, [_]Direction{ .down, .down, .up, .right, .left }) |dir, mapped| {
        var bytes: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&bytes, "graph {s}; A-->B-->|one|C\nD; E\nA--- ok", .{dir});
        var graph = try parse(a, text, .{});
        defer graph.deinit();
        try std.testing.expectEqual(mapped, graph.direction);
        try std.testing.expectEqual(@as(usize, 6), graph.nodes.len);
        try std.testing.expectEqual(@as(usize, 3), graph.edges.len);
        try std.testing.expectEqualStrings("A", graph.nodes[0].text(text));
        try std.testing.expectEqualStrings("one", graph.edges[1].label.?.source.text(text));
    }
}

test "Mermaid rejects the complete graph on unsupported directives or ambiguous constructs" {
    const a = std.testing.allocator;
    const forbidden = [_][]const u8{
        "flowchart TD\nA-->B\nclick A \"https://example.invalid\"",
        "flowchart TB\nA-->B\n%%{init: {'theme': 'dark'}}%%",
        "%%  {init: {}}%%\ngraph TB\nA",
        "---\nconfig:\n  htmlLabels: true\n---\ngraph TB\nA",
        "sequenceDiagram\nA->>B: reject entire",
        "flowchart TD\nA-->B\nsubgraph secure\nX-->Y\nend",
        "flowchart TD\nA@{img: \"x.png\"}",
        "flowchart TD\nA --> B\nclassDef bad fill:red",
        "flowchart TD\nA[\"<img src=http://example.invalid>\" ]",
        "flowchart TD\nA[\"`**rich**`\" ]",
        "flowchart LR\nA---ok",
        "flowchart LR\nA---xray",
        "flowchart LR\nA[x]-->B\nA(y)",
        "flowchart LR\nA & B --> C",
        "flowchart LR\nA-->B %% comment belongs on its own line",
        "flowchart LR\nA --> end",
    };
    for (forbidden) |source| try std.testing.expectError(error.MermaidUnsupported, parse(a, source, .{}));
    try std.testing.expectError(error.MermaidInvalid, parse(a, "flowchart TD\nA(\"断裂\")-->B{", .{}));
    try std.testing.expectError(error.MermaidInvalid, parse(a, "flowchart TD\nA\x80", .{}));
}

test "Mermaid budgets reject source, labels, lines, nodes, edges and cancellation atomically" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.MermaidBudget, parse(a, "flowchart TD\nA", .{ .bytes = 3 }));
    try std.testing.expectError(error.MermaidBudget, parse(a, "flowchart TD\nA", .{ .lines = 1 }));
    try std.testing.expectError(error.MermaidBudget, parse(a, "flowchart TD\nA-->B-->C", .{ .nodes = 2 }));
    try std.testing.expectError(error.MermaidBudget, parse(a, "flowchart TD\nA-->B-->C", .{ .edges = 1 }));
    try std.testing.expectError(error.MermaidBudget, parse(a, "flowchart TD\nA[中文]", .{ .label_bytes = 5 }));
    try std.testing.expectError(error.MermaidBudget, parse(a, "flowchart TD\nA[中文]-->B[abcd]", .{ .label_total = 9 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.MermaidCancelled, parse(a, "flowchart TD\nA", .{ .cancel = &cancelled }));
}
