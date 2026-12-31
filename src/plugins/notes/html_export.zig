//! Single-file, static Note export. The Markdown AST is the only syntax
//! authority. Note source never becomes HTML, CSS, script, or automatic I/O.
const std = @import("std");
const md = @import("markdown_document.zig");
const math = @import("math_expression.zig");
const flow = @import("mermaid_flowchart.zig");
const diagram = @import("mermaid_layout.zig");
const export_image = @import("export_image.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Encoder = std.base64.standard.Encoder;
const Cancellation = std.atomic.Value(bool);

pub const Limits = struct {
    html_bytes: usize = 32 * 1024 * 1024,
    image_bytes: usize = 8 * 1024 * 1024,
    total_image_bytes: usize = 16 * 1024 * 1024,
    image_uses: usize = 32,
    diagram_attempts: usize = 32,
};

pub const Image = export_image.Encoded;
pub const AssetLoader = export_image.EncodedLoader;

pub const Options = struct {
    limits: Limits = .{},
    cancel: ?*const Cancellation = null,
    assets: ?AssetLoader = null,
};

pub const Result = struct {
    bytes: []u8,
    source_fallbacks: usize,
    images_embedded: usize,

    pub fn deinit(self: Result, a: Allocator) void {
        a.free(self.bytes);
    }
};

const css =
    "*{box-sizing:border-box}html{color-scheme:light dark;background:#fff;color:#182234}" ++
    "body{margin:0;font:1rem/1.6 system-ui,sans-serif}" ++
    "main{max-inline-size:52rem;margin-inline:auto;padding:clamp(1rem,5vw,4rem);overflow-wrap:anywhere}" ++
    ".document-title{font-size:2.35rem;font-weight:750;line-height:1.15;margin:0 0 2rem}" ++
    "h1,h2,h3,h4,h5,h6{line-height:1.24;margin:1.5em 0 .55em}p,figure{margin:.8em 0}" ++
    "a{color:#1659b1;text-decoration-thickness:.08em;text-underline-offset:.18em}" ++
    "blockquote{margin:.85em 0;padding:.2em 1em;border-inline-start:.22em solid #8aa8c8;color:#435771}" ++
    "code,pre{font:95%/1.6 ui-monospace,monospace}code{background:#edf3f8;border-radius:.28em;padding:.09em .26em}" ++
    "pre{overflow:auto;background:#edf3f8;padding:.85em 1em;border-radius:.55em;white-space:pre-wrap}" ++
    "pre code{padding:0;background:transparent}li>p:first-child{margin-top:0}" ++
    ".table-scroll{overflow:auto}table{border-collapse:collapse;min-inline-size:55%;margin:.8em 0}" ++
    "th,td{border:1px solid #b9c9dc;padding:.35em .65em;text-align:start;vertical-align:middle}th{background:#edf3f8}" ++
    ".center{text-align:center}.right{text-align:right}.left{text-align:left}" ++
    "img{max-inline-size:100%;height:auto}.task{accent-color:#1659b1;margin-inline-end:.44em}" ++
    ".task+p{display:inline}.math-block{overflow-x:auto;margin:.8em 0;padding:.25em 0}" ++
    ".flow-figure{overflow-x:auto}.flow-figure svg{display:block;margin:auto}.flow-node,.flow-edge{fill:none;stroke:currentColor;stroke-width:1.4}" ++
    ".flow-edge{stroke-linejoin:round;stroke-linecap:round}.flow-dotted{stroke-dasharray:3 3}.flow-head,.flow-label{fill:currentColor}" ++
    ".flow-label{font:14px system-ui,sans-serif;text-anchor:middle;dominant-baseline:central}.flow-label-edge{font-size:12px}" ++
    ".math-tight{margin-inline-start:-.167em}.math-bold{font-weight:bold}.math-italic{font-style:italic}" ++
    ".math-roman{font-style:normal;font-weight:normal}.fallback{color:#536980}@media(prefers-color-scheme:dark){html{color:#e5edf7;background:#182234}" ++
    "a{color:#9fc9ff}pre,code,th{background:#253751}th,td{border-color:#526882}blockquote,.fallback{color:#a9bed9}}" ++
    "@media print{html{background:#fff;color:#182234}main{padding:0;max-inline-size:none}" ++
    "h1,h2,h3,h4,h5,h6{break-after:avoid}tr,img{break-inside:avoid}thead{display:table-header-group}" ++
    "pre,code,th{background:#f1f5fa}a{color:#1659b1}blockquote,.fallback{color:#435771}}";

fn checkCancelled(token: ?*const Cancellation) !void {
    if (token) |cancel| if (cancel.load(.acquire)) return error.ExportCancelled;
}

pub fn render(a: Allocator, title: []const u8, body: []const u8, options: Options) !Result {
    try checkCancelled(options.cancel);
    if (title.len > 4096 or !std.unicode.utf8ValidateSlice(title)) return error.InvalidExportTitle;
    var parsed = md.parse(a, body, .{ .cancel = options.cancel }) catch |err| switch (err) {
        error.MarkdownCancelled => return error.ExportCancelled,
        else => return err,
    };
    defer parsed.deinit();
    var out: Renderer = .{ .a = a, .title = title, .source = body, .tree = &parsed, .options = options };
    defer out.buffer.deinit(a);
    try out.shell();
    try out.children(0, 0);
    try out.add("</main>\n</body>\n</html>\n");
    try checkCancelled(options.cancel);
    return .{
        .bytes = try out.buffer.toOwnedSlice(a),
        .source_fallbacks = out.fallbacks,
        .images_embedded = out.images,
    };
}

const Renderer = struct {
    a: Allocator,
    title: []const u8,
    source: []const u8,
    tree: *const md.Parsed,
    options: Options,
    buffer: std.ArrayList(u8) = .empty,
    fallbacks: usize = 0,
    headings: usize = 0,
    images: usize = 0,
    image_attempts: usize = 0,
    image_bytes: usize = 0,
    diagram_attempts: usize = 0,

    fn reserve(self: *Renderer, additional: usize) !void {
        try checkCancelled(self.options.cancel);
        if (additional > @min(self.options.limits.html_bytes, (Limits{}).html_bytes) -| self.buffer.items.len) return error.HtmlExportTooLarge;
        try self.buffer.ensureUnusedCapacity(self.a, additional);
    }

    fn add(self: *Renderer, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.reserve(bytes.len);
        self.buffer.appendSliceAssumeCapacity(bytes);
    }

    fn number(self: *Renderer, value: usize) !void {
        var buf: [32]u8 = undefined;
        try self.add(try std.fmt.bufPrint(&buf, "{d}", .{value}));
    }

    fn escaped(self: *Renderer, input: []const u8) !void {
        var start: usize = 0;
        for (input, 0..) |c, index| {
            if (index & 4095 == 0) try checkCancelled(self.options.cancel);
            const entity: []const u8 = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => "&#39;",
                0...8, 11, 12, 14...31, 127 => "&#xfffd;",
                else => continue,
            };
            try self.add(input[start..index]);
            try self.add(entity);
            start = index + 1;
        }
        try self.add(input[start..]);
    }

    fn shell(self: *Renderer) !void {
        // Hash the fixed, bundled CSS rather than enabling arbitrary inline
        // style execution. No other host or file is a loadable resource.
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(css, &digest, .{});
        var code: [Encoder.calcSize(digest.len)]u8 = undefined;
        try self.add("<!doctype html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n" ++
            "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; base-uri 'none'; form-action 'none'; img-src data:; style-src 'sha256-");
        try self.add(Encoder.encode(&code, &digest));
        try self.add("'\">\n<meta name=\"referrer\" content=\"no-referrer\">\n" ++
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
        try self.escaped(self.title);
        try self.add("</title>\n<style>");
        try self.add(css);
        try self.add("</style>\n</head>\n<body>\n<main>\n<header><p class=\"document-title\">");
        try self.escaped(self.title);
        try self.add("</p></header>\n");
    }

    fn children(self: *Renderer, id: usize, depth: usize) anyerror!void {
        var child = self.tree.nodes[id].first_child;
        while (child) |index| : (child = self.tree.nodes[index].next_sibling) try self.node(index, depth + 1);
    }

    fn wrapped(self: *Renderer, id: usize, depth: usize, start: []const u8, end: []const u8) !void {
        try self.add(start);
        try self.children(id, depth);
        try self.add(end);
    }

    fn fallback(self: *Renderer, node_desc: md.Node, block: bool) !void {
        self.fallbacks +|= 1;
        try self.add(if (block) "<pre class=\"fallback\"><code>" else "<span class=\"fallback\">");
        try self.escaped(node_desc.range.text(self.source));
        try self.add(if (block) "</code></pre>\n" else "</span>");
    }

    fn node(self: *Renderer, id: usize, depth: usize) anyerror!void {
        try checkCancelled(self.options.cancel);
        if (depth > (md.Limits{}).max_depth * 2 + 8) return error.HtmlExportDepth;
        const n = self.tree.nodes[id];
        switch (n.kind) {
            .document => try self.children(id, depth),
            .paragraph => try self.wrapped(id, depth, "<p>", "</p>\n"),
            .heading => {
                self.headings += 1;
                const level: usize = std.math.clamp(n.heading_level, 1, 6);
                try self.add("<h");
                try self.number(level);
                try self.add(" id=\"heading-");
                try self.number(self.headings);
                try self.add("\">");
                try self.children(id, depth);
                try self.add("</h");
                try self.number(level);
                try self.add(">\n");
            },
            .block_quote => try self.wrapped(id, depth, "<blockquote>\n", "</blockquote>\n"),
            .bullet_list => try self.wrapped(id, depth, "<ul>\n", "</ul>\n"),
            .ordered_list => {
                try self.add("<ol start=\"");
                try self.number(n.ordered_start orelse 1);
                try self.add("\">\n");
                try self.children(id, depth);
                try self.add("</ol>\n");
            },
            .list_item => {
                try self.add("<li");
                if (n.parent) |parent| if (self.tree.nodes[parent].kind == .ordered_list) {
                    if (orderedValue(self.source, n)) |value| {
                        try self.add(" value=\"");
                        try self.number(value);
                        try self.add("\"");
                    }
                };
                try self.add(">");
                if (n.task_marker != null) {
                    // A disabled checkbox conveys checked state without forms
                    // or interactivity. Never reflect a source attribute.
                    try self.add(if (n.task_checked)
                        "<input type=\"checkbox\" class=\"task\" aria-label=\"Completed task\" disabled checked>"
                    else
                        "<input type=\"checkbox\" class=\"task\" aria-label=\"Incomplete task\" disabled>");
                }
                try self.children(id, depth);
                try self.add("</li>\n");
            },
            .fenced_code, .indented_code => try self.codeBlock(id, n),
            .thematic_break => try self.add("<hr>\n"),
            .table => try self.table(id, depth),
            .table_row => try self.wrapped(id, depth, "<tr>", "</tr>\n"),
            .table_cell => {
                try self.add(if (n.header) "<th scope=\"col\"" else "<td");
                try self.add(switch (n.alignment) {
                    .none => ">",
                    .left => " class=\"left\">",
                    .center => " class=\"center\">",
                    .right => " class=\"right\">",
                });
                try self.children(id, depth);
                try self.add(if (n.header) "</th>" else "</td>");
            },
            .link_definition => {}, // A semantic reference, not visible text.
            .html_block => try self.fallback(n, true),
            .math_block => try self.formula(n, true),
            .text, .escape => try self.escaped(n.content.text(self.source)),
            .soft_break => try self.add("\n"),
            .hard_break => try self.add("<br>\n"),
            .emphasis => try self.wrapped(id, depth, "<em>", "</em>"),
            .strong => try self.wrapped(id, depth, "<strong>", "</strong>"),
            .strikethrough => try self.wrapped(id, depth, "<del>", "</del>"),
            .inline_code => try self.inlineCode(n),
            .math_inline => try self.formula(n, false),
            .link, .reference_link => try self.link(id, depth, n),
            .image, .reference_image => try self.image(id, n),
        }
    }

    fn codeBlock(self: *Renderer, id: usize, n: md.Node) !void {
        const info = if (n.info) |value| value.text(self.source) else "";
        const label = info[0 .. std.mem.findAny(u8, info, " \t") orelse info.len];
        if (std.ascii.eqlIgnoreCase(label, "mermaid")) return self.flowFigure(id, n, info);
        if (std.ascii.eqlIgnoreCase(label, "math")) return self.formula(n, true);
        try self.add("<pre><code>");
        const first = self.tree.lineAt(n.range.start) orelse return error.InvalidExportSource;
        for (self.tree.lines[first..]) |line| {
            if (line.block != id) break;
            if (line.role != .fence_body) continue;
            try self.escaped(line.visible.text(self.source));
            try self.escaped(self.source[line.content.end..line.raw.end]);
        }
        try self.add("</code></pre>\n");
    }

    // The preview and export share grammar, ranking, collision detection, and route
    // budgets. SVG textLength makes the label width supplied to the layout engine
    // authoritative in the browser, without loading fonts or executing Mermaid.
    fn measureSvgText(_: *anyopaque, _: flow.Range, bytes: []const u8, role: diagram.TextRole) ?diagram.Metrics {
        const px: f32 = if (role == .node) 14 else 12;
        var em: f32 = 0;
        var count: usize = 0;
        const view = std.unicode.Utf8View.init(bytes) catch return null;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            count += 1;
            em += switch (cp) {
                ' ', '.', ',', ':', ';', 'i', 'l', 'I' => 0.34,
                'M', 'W', 'm', 'w' => 0.87,
                0x300...0x36f, 0x200d, 0xfe00...0xfe0f => 0,
                0x1100...0x11ff, 0x2e80...0xa4cf, 0xac00...0xd7af, 0xf900...0xfaff, 0xff01...0xff60, 0x1f300...0x1faff, 0x20000...0x3ffff => 1,
                else => 0.62,
            };
        }
        if (em <= 0) return null;
        return .{ .width = @ceil(em * px), .height = px + 5, .glyph_commands = count };
    }

    fn svgNumbers(self: *Renderer, comptime format: []const u8, args: anytype) !void {
        var buf: [320]u8 = undefined;
        try self.add(try std.fmt.bufPrint(&buf, format, args));
    }

    fn flowFigure(self: *Renderer, id: usize, n: md.Node, info: []const u8) !void {
        if (n.kind != .fenced_code or !std.ascii.eqlIgnoreCase(info, "mermaid") or
            n.parent == null or self.tree.nodes[n.parent.?].kind != .document or n.syntax.opening == null or n.syntax.closing == null)
            return self.fallback(n, true);
        const first = self.tree.lineAt(n.syntax.opening.?.start) orelse return self.fallback(n, true);
        const last = self.tree.lineAt(n.syntax.closing.?.start) orelse return self.fallback(n, true);
        if (last <= first + 1 or last - first >= 128 or self.tree.lines[first].role != .fence_open or
            self.tree.lines[last].role != .fence_close or self.tree.lines[last].block != id) return self.fallback(n, true);
        if (self.diagram_attempts >= @min(self.options.limits.diagram_attempts, (Limits{}).diagram_attempts)) return self.fallback(n, true);
        self.diagram_attempts += 1;
        const body = self.source[self.tree.lines[first + 1].raw.start..self.tree.lines[last].raw.start];
        var graph = flow.parse(self.a, body, .{ .cancel = self.options.cancel }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.MermaidCancelled => return error.ExportCancelled,
            else => return self.fallback(n, true),
        };
        defer graph.deinit();
        var plan = diagram.layout(self.a, &graph, .{ .context = self, .run = measureSvgText }, .{
            .width = 1000,
            .cancel = self.options.cancel,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.MermaidLayoutCancelled => return error.ExportCancelled,
            else => return self.fallback(n, true),
        };
        defer plan.deinit();
        // Only fixed tags and finite numeric geometry are emitted. Source strings
        // enter escaped text nodes, never IDs, paths, styles, hrefs or attributes.
        try self.add("<figure class=\"flow-figure\"><svg xmlns=\"http://www.w3.org/2000/svg\" role=\"img\"");
        try self.svgNumbers(" width=\"{d:.2}\" height=\"{d:.2}\" viewBox=\"0 0 {d:.2} {d:.2}\">", .{ plan.width, plan.height, plan.width, plan.height });
        try self.add("<title>流程图</title><desc>");
        try self.escaped(body);
        try self.add("</desc>");
        for (plan.edges) |*edge| {
            const points = edge.route();
            try self.add(if (edge.style == .dotted_arrow) "<polyline class=\"flow-edge flow-dotted\" points=\"" else "<polyline class=\"flow-edge\" points=\"");
            for (points) |p| try self.svgNumbers("{d:.2},{d:.2} ", .{ p.x, p.y });
            try self.add("\"/>");
            if (edge.style != .open and points.len >= 2) {
                const end = points[points.len - 1];
                const prev = points[points.len - 2];
                const dx = end.x - prev.x;
                const dy = end.y - prev.y;
                const length = @sqrt(dx * dx + dy * dy);
                if (length > 0) {
                    const ux = dx / length;
                    const uy = dy / length;
                    const x = end.x - ux * 7;
                    const y = end.y - uy * 7;
                    try self.svgNumbers("<polygon class=\"flow-head\" points=\"{d:.2},{d:.2} {d:.2},{d:.2} {d:.2},{d:.2}\"/>", .{
                        end.x, end.y, x + uy * 3.4, y - ux * 3.4, x - uy * 3.4, y + ux * 3.4,
                    });
                }
            }
        }
        for (plan.nodes) |node_desc| {
            const r = node_desc.frame;
            const cx = r.x + r.width * 0.5;
            const cy = r.y + r.height * 0.5;
            switch (node_desc.shape) {
                .rectangle, .rounded => try self.svgNumbers("<rect class=\"flow-node\" x=\"{d:.2}\" y=\"{d:.2}\" width=\"{d:.2}\" height=\"{d:.2}\" rx=\"{d}\"/>", .{ r.x, r.y, r.width, r.height, @as(u8, if (node_desc.shape == .rounded) 8 else 0) }),
                .circle => try self.svgNumbers("<circle class=\"flow-node\" cx=\"{d:.2}\" cy=\"{d:.2}\" r=\"{d:.2}\"/>", .{ cx, cy, @min(r.width, r.height) * 0.5 }),
                .diamond => try self.svgNumbers("<polygon class=\"flow-node\" points=\"{d:.2},{d:.2} {d:.2},{d:.2} {d:.2},{d:.2} {d:.2},{d:.2}\"/>", .{ cx, r.y, r.right(), cy, cx, r.bottom(), r.x, cy }),
            }
            try self.flowLabel(node_desc.label, body, false);
        }
        for (plan.edges) |edge| if (edge.label) |label| try self.flowLabel(label, body, true);
        try self.add("</svg></figure>\n");
    }

    fn flowLabel(self: *Renderer, label: diagram.Label, body: []const u8, edge: bool) !void {
        const r = label.bounds;
        try self.add(if (edge) "<text class=\"flow-label flow-label-edge\"" else "<text class=\"flow-label\"");
        try self.svgNumbers(" x=\"{d:.2}\" y=\"{d:.2}\" textLength=\"{d:.2}\" lengthAdjust=\"spacingAndGlyphs\">", .{ r.x + r.width * 0.5, r.y + r.height * 0.5, r.width });
        try self.escaped(label.source.text(body));
        try self.add("</text>");
    }

    fn inlineCode(self: *Renderer, n: md.Node) !void {
        try self.add("<code>");
        if (n.normalized_literal) |normalized| {
            try self.escaped(normalized);
        } else {
            var start = n.content.start;
            var child = n.first_child;
            while (child) |id| : (child = self.tree.nodes[id].next_sibling) {
                const escaped_mark = self.tree.nodes[id];
                if (escaped_mark.kind != .escape or escaped_mark.range.start < start or escaped_mark.range.end > n.content.end) continue;
                try self.escaped(self.source[start..escaped_mark.range.start]);
                try self.escaped(escaped_mark.content.text(self.source));
                start = escaped_mark.range.end;
            }
            try self.escaped(self.source[start..n.content.end]);
        }
        try self.add("</code>");
    }

    /// Reuse the Markdown parser's accepted notation tree, never interpret raw
    /// TeX in the browser. Only elements/attributes chosen below can be emitted.
    fn formula(self: *Renderer, n: md.Node, display: bool) !void {
        const id = n.formula orelse return self.fallback(n, display);
        const f = self.tree.formulas[id];
        try self.add(if (display)
            "<div class=\"math-block\"><math xmlns=\"http://www.w3.org/1998/Math/MathML\" display=\"block\"><semantics>"
        else
            "<math xmlns=\"http://www.w3.org/1998/Math/MathML\" display=\"inline\"><semantics>");
        try self.mathNode(f, f.math_root, display, null);
        try self.add("<annotation encoding=\"application/x-tex\">");
        try self.escaped(f.expression);
        try self.add(if (display) "</annotation></semantics></math></div>\n" else "</annotation></semantics></math>");
    }

    fn mathNode(self: *Renderer, f: md.Formula, id: math.Ref, display: bool, face: ?math.FontStyle) anyerror!void {
        const value = f.math_nodes[id].value;
        switch (value) {
            .row => |first| {
                try self.add("<mrow>");
                var child = first;
                while (child) |index| : (child = f.math_nodes[index].next) try self.mathNode(f, index, display, face);
                try self.add("</mrow>");
            },
            .literal => |atom| try self.mathToken(atom.class, atom.display.text(f.expression), face),
            .symbol => |sym| try self.mathToken(sym.class, sym.glyph, face),
            .spacing => |mu| try self.add(switch (mu) {
                -3 => "<mspace class=\"math-tight\" width=\"0em\"></mspace>",
                3 => "<mspace width=\".167em\"></mspace>",
                4 => "<mspace width=\".222em\"></mspace>",
                5 => "<mspace width=\".278em\"></mspace>",
                6 => "<mspace width=\".333em\"></mspace>",
                9 => "<mspace width=\".5em\"></mspace>",
                18 => "<mspace width=\"1em\"></mspace>",
                36 => "<mspace width=\"2em\"></mspace>",
                else => return error.InvalidExportSource,
            }),
            .fraction => |x| {
                try self.add(switch (x.style) {
                    .inherit => "<mfrac>",
                    .text => "<mfrac displaystyle=\"false\">",
                    .display => "<mfrac displaystyle=\"true\">",
                });
                try self.mathNode(f, x.numerator, false, face);
                try self.mathNode(f, x.denominator, false, face);
                try self.add("</mfrac>");
            },
            .radical => |x| {
                try self.add(if (x.degree != null) "<mroot>" else "<msqrt>");
                try self.mathNode(f, x.body, display, face);
                if (x.degree) |d| try self.mathNode(f, d, false, face);
                try self.add(if (x.degree != null) "</mroot>" else "</msqrt>");
            },
            .script => |x| {
                const base = f.math_nodes[x.base].value;
                const stack = display and base == .symbol and base.symbol.limits == .display_vertical;
                const tag: []const u8 = if (x.lower == null) (if (stack) "mover" else "msup") else if (x.upper == null) (if (stack) "munder" else "msub") else (if (stack) "munderover" else "msubsup");
                try self.add("<");
                try self.add(tag);
                try self.add(">");
                try self.mathNode(f, x.base, display, face);
                if (x.lower) |i| try self.mathNode(f, i, false, face);
                if (x.upper) |i| try self.mathNode(f, i, false, face);
                try self.add("</");
                try self.add(tag);
                try self.add(">");
            },
            .styled => |x| try self.mathNode(f, x.body, display, x.style),
            .accent => |x| {
                try self.add("<mover accent=\"true\">");
                try self.mathNode(f, x.body, display, face);
                try self.add("<mo>");
                try self.add(switch (x.style) {
                    .hat => "^",
                    .bar => "¯",
                    .vector => "→",
                    .dot => "˙",
                    .double_dot => "¨",
                    .tilde => "~",
                });
                try self.add("</mo></mover>");
            },
        }
    }

    fn mathToken(self: *Renderer, class: math.AtomClass, token: []const u8, face: ?math.FontStyle) !void {
        const tag: []const u8 = switch (class) {
            .text => "mtext",
            .ordinary => "mi",
            .number => "mn",
            else => "mo",
        };
        try self.add("<");
        try self.add(tag);
        if (face) |style| try self.add(switch (style) {
            .roman => " mathvariant=\"normal\" class=\"math-roman\"",
            .bold => " mathvariant=\"normal\" class=\"math-bold\"",
            .italic => " mathvariant=\"normal\" class=\"math-italic\"",
        });
        try self.add(">");
        try self.escaped(token);
        try self.add("</");
        try self.add(tag);
        try self.add(">");
    }

    fn table(self: *Renderer, id: usize, depth: usize) !void {
        try self.add("<div class=\"table-scroll\"><table>\n");
        var child = self.tree.nodes[id].first_child;
        var body_open = false;
        while (child) |index| : (child = self.tree.nodes[index].next_sibling) {
            const row = self.tree.nodes[index];
            if (row.header) {
                try self.add("<thead>\n");
                try self.node(index, depth + 1);
                try self.add("</thead>\n");
            } else {
                if (!body_open) {
                    try self.add("<tbody>\n");
                    body_open = true;
                }
                try self.node(index, depth + 1);
            }
        }
        if (body_open) try self.add("</tbody>\n");
        try self.add("</table></div>\n");
    }

    fn link(self: *Renderer, id: usize, depth: usize, n: md.Node) !void {
        const destination = self.tree.linkDestination(id) orelse return self.fallback(n, false);
        const raw = destination.text(self.source);
        const candidate = (try safeLink(self.a, raw, n.link_prefix)) orelse return self.fallback(n, false);
        defer self.a.free(candidate);
        try self.add("<a rel=\"noreferrer\" href=\"");
        try self.escaped(candidate);
        try self.add("\">");
        try self.children(id, depth);
        try self.add("</a>");
    }

    fn image(self: *Renderer, id: usize, n: md.Node) !void {
        const loader = self.options.assets orelse return self.fallback(n, false);
        const destination = self.tree.linkDestination(id) orelse return self.fallback(n, false);
        const path = destination.text(self.source);
        const kind = export_image.kind(path) orelse return self.fallback(n, false);
        const limit = @min(@min(self.options.limits.image_bytes, (Limits{}).image_bytes), @min(self.options.limits.total_image_bytes, (Limits{}).total_image_bytes) -| self.image_bytes);
        if (limit == 0 or self.image_attempts >= @min(self.options.limits.image_uses, (Limits{}).image_uses)) return self.fallback(n, false);
        self.image_attempts += 1;
        const image_data = (try loader.read(loader.context, self.a, path, limit)) orelse return self.fallback(n, false);
        defer self.a.free(image_data.bytes);
        if (!export_image.verify(path, image_data.bytes, image_data.width, image_data.height, limit)) return self.fallback(n, false);
        self.image_bytes += image_data.bytes.len;
        self.images += 1;
        try self.add(if (kind == .png) "<img src=\"data:image/png;base64," else "<img src=\"data:image/jpeg;base64,");
        const encoded = Encoder.calcSize(image_data.bytes.len);
        try self.reserve(encoded);
        _ = Encoder.encode(self.buffer.addManyAsSliceAssumeCapacity(encoded), image_data.bytes);
        try self.add("\" width=\"");
        try self.number(image_data.width);
        try self.add("\" height=\"");
        try self.number(image_data.height);
        try self.add("\" alt=\"");
        try self.escaped(n.content.text(self.source));
        try self.add("\">");
    }
};

fn orderedValue(source: []const u8, item: md.Node) ?u32 {
    const marker = item.syntax.opening orelse return null;
    const typed = std.mem.trimStart(u8, marker.text(source), " \t");
    var end: usize = 0;
    while (end < typed.len and std.ascii.isDigit(typed[end])) : (end += 1) {}
    // Only read the already parsed item's original marker. Do not infer a
    // Markdown list from loose source text or renumber intentional gaps.
    if (end == 0 or end > 9 or end == typed.len or (typed[end] != '.' and typed[end] != ')')) return null;
    return std.fmt.parseInt(u32, typed[0..end], 10) catch null;
}

fn safeLink(a: Allocator, raw: []const u8, prefix: md.LinkPrefix) !?[]u8 {
    if (raw.len == 0 or raw.len > 4096) return null;
    for (raw) |c| if (c < 0x21 or c == 0x7f or c == '\\' or c == '<' or c == '>') return null;
    const prepended: []const u8 = switch (prefix) {
        .none => "",
        .mailto => "mailto:",
        .http => "http://",
    };
    const value = try std.mem.concat(a, u8, &.{ prepended, raw });
    errdefer a.free(value);
    const url = std.Uri.parse(value) catch {
        a.free(value);
        return null;
    };
    if ((std.ascii.eqlIgnoreCase(url.scheme, "https") or std.ascii.eqlIgnoreCase(url.scheme, "http")) and
        url.host != null and url.user == null and url.password == null) return value;
    if (std.ascii.eqlIgnoreCase(url.scheme, "mailto") and
        std.mem.findScalar(u8, value["mailto:".len..], '@') != null and std.mem.findAny(u8, value, "?#%") == null) return value;
    a.free(value);
    return null;
}

/// Standalone static export fixtures use the same product atomic publisher.
pub fn publishNew(io: std.Io, directory: std.Io.Dir, name: []const u8, bytes: []const u8, cancel: ?*const Cancellation) !void {
    try @import("export_file.zig").publishNew(io, directory, name, .html, bytes, (Limits{}).html_bytes, cancel, null);
}

fn includes(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("export missing {s}\nHTML: {s}\n", .{ needle, haystack });
        return error.MissingTestHtml;
    }
}

test "notes HTML export uses semantic AST, exact code and unique headings" {
    const a = std.testing.allocator;
    const body =
        "## 重复\n\n## 重复\n\n" ++
        "Alpha **短文** and *重点* ~~obsolete~~ `x<y` 🙂.  \n下一行\n\n" ++
        "> 引用\n>\n> 3. [x] 任务\n>    - 子项\n> 8. 保留断号\n\n" ++
        "| Col | 值 |\n| --- | ---: |\n| name | 42 |\n\n" ++
        "> ~~~zig\n>   A & B\n> ~~~\n\n" ++
        "[参考][docs] and [web](https://example.test/?x=4&y=5)\n\n[docs]: https://example.test/doc\n";
    const result = try render(a, "标题 & <报告>", body, .{});
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), result.source_fallbacks);
    try includes(result.bytes, "<title>标题 &amp; &lt;报告&gt;</title>");
    try includes(result.bytes, "<h2 id=\"heading-1\">重复</h2>\n<h2 id=\"heading-2\">重复</h2>");
    try includes(result.bytes, "<strong>短文</strong> and <em>重点</em> <del>obsolete</del> <code>x&lt;y</code> 🙂.<br>\n下一行");
    try includes(result.bytes, "<blockquote>");
    try includes(result.bytes, "<ol start=\"3\">");
    try includes(result.bytes, "<li value=\"8\"><p>保留断号</p>");
    try includes(result.bytes, " disabled checked>");
    try includes(result.bytes, "<ul>");
    try includes(result.bytes, "th,td{border:1px solid #b9c9dc;padding:.35em .65em;text-align:start;vertical-align:middle}");
    try includes(result.bytes, "<thead>\n<tr>");
    try includes(result.bytes, "<th scope=\"col\" class=\"right\">值</th>");
    try includes(result.bytes, "<tbody>\n<tr><td>name</td><td class=\"right\">42</td>");
    try includes(result.bytes, "<pre><code>  A &amp; B\n</code></pre>");
    try includes(result.bytes, "href=\"https://example.test/?x=4&amp;y=5\">web</a>");
    try includes(result.bytes, "href=\"https://example.test/doc\">参考</a>");
}

test "notes HTML preserves unsupported footnote markers and bodies as visible selectable text" {
    const a = std.testing.allocator;
    const body = "正文[^甲][^b] 与 [资料][doc]\n\n" ++
        "[^甲]: 定义\n[^b]: word\n[doc]: https://example.test/doc\n";
    const html = try render(a, "Note", body, .{});
    defer html.deinit(a);
    try includes(html.bytes, "正文[^甲][^b] 与 <a");
    try includes(html.bytes, "<p>[^甲]: 定义</p>");
    try includes(html.bytes, "<p>[^b]: word</p>");
    try includes(html.bytes, "href=\"https://example.test/doc\">资料</a>");
    try std.testing.expect(std.mem.find(u8, html.bytes, "[doc]:") == null);
}

test "notes HTML export is inert with malformed untrusted literals and abusive destinations" {
    const a = std.testing.allocator;
    const source =
        "不执行 <script>alert(1)</script> <img src=\"https://tracker.example/render\" onerror=\"alert(2)\">\n\n" ++
        "[脚本](javascript:alert%281%29) [私有](file:///etc/passwd) [相对](../secret) [逃逸](//example.test/file)\n\n" ++
        "![remote](https://tracker.example/render)\n\n![one](data:image/svg+xml,evil)\n\n" ++
        "~~~mermaid\nclick A \"https://example.test\"\n~~~\n\n" ++
        "$$\\unknown{x}$$\n\n<!-- <iframe src=file:///private> -->\n";
    const html = try render(a, "\"><script>bad</script>&", source, .{});
    defer html.deinit(a);
    try std.testing.expect(html.source_fallbacks >= 8);
    for ([_][]const u8{ "<script", "<iframe", "<img src=\"https", "href=\"javascript:", "href=\"file:", "<base", "<form", "src=\"../../" }) |bad|
        try std.testing.expect(std.mem.find(u8, html.bytes, bad) == null);
    try includes(html.bytes, "<meta charset=\"utf-8\">\n<meta http-equiv=\"Content-Security-Policy\"");
    try includes(html.bytes, "default-src 'none'; base-uri 'none'; form-action 'none'; img-src data:; style-src 'sha256-");
    try includes(html.bytes, "&quot;&gt;&lt;script&gt;bad&lt;/script&gt;&amp;");
    try includes(html.bytes, "~~~mermaid");
    try includes(html.bytes, "$$\\unknown{x}$$");
    try includes(html.bytes, "&lt;script&gt;alert(1)&lt;/script&gt;");
    try includes(html.bytes, "&lt;!-- &lt;iframe");
}

test "notes HTML exports accepted Markdown math with native MathML and no script interpreter" {
    const a = std.testing.allocator;
    const source =
        "行内 $x_1^2$ and \\(\\alpha+\\sqrt[3]{y}\\).\n\n" ++
        "$$\\sum_{i=1}^{n}\\dfrac{\\mathbf{x}}{\\sqrt{y}}$$\n\n" ++
        "~~~math\n\\vec{v}\\quad \\text{中文 <image/onload=alert(1)> & 字}\n~~~\n\n" ++
        "~~~mermaid\nsequenceDiagram\nA->>B: Hi\n~~~\n\n|式子|\n|---|\n|$z^3$|\n";
    const output = try render(a, "笔记", source, .{});
    defer output.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), output.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, output.bytes, "<math xmlns="));
    try includes(output.bytes, "<td><math xmlns=");
    try includes(output.bytes, "<msubsup><mi>x</mi><mn>1</mn><mn>2</mn></msubsup>");
    try includes(output.bytes, "<mi>α</mi><mo>+</mo><mroot><mrow><mi>y</mi></mrow><mrow><mn>3</mn></mrow></mroot>");
    try includes(output.bytes, "<munderover><mo>∑</mo>");
    try includes(output.bytes, "<mfrac displaystyle=\"true\">");
    try includes(output.bytes, "<mi mathvariant=\"normal\" class=\"math-bold\">x</mi>");
    try includes(output.bytes, "<mover accent=\"true\">");
    try includes(output.bytes, "<mspace width=\"1em\"></mspace>");
    try includes(output.bytes, "<mtext>中文 &lt;image/onload=alert(1)&gt; &amp; 字</mtext>");
    try includes(output.bytes, "<annotation encoding=\"application/x-tex\">x_1^2</annotation>");
    try std.testing.expect(std.mem.find(u8, output.bytes, "<image") == null);
    try includes(output.bytes, "~~~mermaid");
}

test "notes HTML renders only closed bounded top-level flowcharts and never uses source IDs or hrefs" {
    const a = std.testing.allocator;
    const valid =
        "~~~mermaid\nflowchart LR\nA[起点] -->|检查| B(读取); B -.-> C{验证}; C --- D((完成))\n~~~\n";
    const ignored =
        "\n~~~mermaid\nsequenceDiagram\nA->>B: later\n~~~\n\n" ++
        "~~~mermaid\nflowchart LR\nA-->B\nclick A \"https://never.example/\"\n~~~\n\n" ++
        "~~~mermaid\nflowchart TD\nA[\"<svg onload=bad()>\"]\n~~~\n\n" ++
        "> ~~~mermaid\n> graph TD\n> A-->B\n> ~~~\n\n" ++
        "~~~mermaid extra\ngraph TD\nA-->B\n~~~\n\n~~~mermaid\ngraph TD\nA-->B";
    const out = try render(a, "图", valid ++ ignored, .{});
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 6), out.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.bytes, "<svg "));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, out.bytes, "class=\"flow-node\""));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.bytes, "class=\"flow-head\""));
    try includes(out.bytes, "role=\"img\"");
    try includes(out.bytes, "<polyline class=\"flow-edge flow-dotted\"");
    try includes(out.bytes, "<circle class=\"flow-node\"");
    try includes(out.bytes, "<polygon class=\"flow-node\"");
    try includes(out.bytes, ">检查</text>");
    try includes(out.bytes, ">完成</text>");
    try includes(out.bytes, "&lt;svg onload=bad()&gt;");
    try std.testing.expect(std.mem.find(u8, out.bytes, "href=\"https://never") == null);
    try std.testing.expect(std.mem.find(u8, out.bytes, "id=\"A\"") == null);
    const exhausted = try render(a, "限制", valid ++ "\n" ++ valid, .{ .limits = .{ .diagram_attempts = 1 } });
    defer exhausted.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), exhausted.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, exhausted.bytes, "<svg "));
}

test "notes HTML leaves rejected and over-budget math as source without executing it" {
    const a = std.testing.allocator;
    const long: [(math.Limits{}).bytes + 1]u8 = @splat('x');
    const source = try std.mem.concat(a, u8, &.{
        "$$\\href{https://never.example/}{x}$$\n\n~~~math\n",
        &long,
        "\n~~~\n\n~~~math extra\nx^2\n~~~\n\n~~~math\n1+1",
    });
    defer a.free(source);
    const output = try render(a, "限额", source, .{});
    defer output.deinit(a);
    try std.testing.expect(std.mem.find(u8, output.bytes, "<math xmlns=") == null);
    try includes(output.bytes, "\\href{https://never.example/}{x}");
    try std.testing.expect(std.mem.find(u8, output.bytes, "href=\"https://never") == null);
    try includes(output.bytes, "~~~math extra\nx^2");
    try includes(output.bytes, "~~~math\n1+1");
    try includes(output.bytes, &long);
    const math_document = try render(a, "限额", "$x^3$", .{});
    defer math_document.deinit(a);
    const cutoff = (std.mem.find(u8, math_document.bytes, "<annotation") orelse return error.TestUnexpectedResult) + 4;
    try std.testing.expectError(error.HtmlExportTooLarge, render(a, "限额", "$x^3$", .{ .limits = .{ .html_bytes = cutoff } }));
}

test "notes HTML export embeds only digest-bound local raster with limits" {
    const a = std.testing.allocator;
    const Fixture = struct {
        const pixels = "\x89PNG\r\n\x1a\nfixture";
        calls: usize = 0,
        fn load(raw: *anyopaque, allocator: Allocator, _: []const u8, limit: usize) !?Image {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (pixels.len > limit) return null;
            return .{ .bytes = try allocator.dupe(u8, pixels), .width = 2, .height = 3 };
        }
    };
    var fixture: Fixture = .{};
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(Fixture.pixels, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const invalid_digest: [64]u8 = @splat('0');
    const source = try std.fmt.allocPrint(a, "![甲 \"乙](assets/{s}.png)\n\n![seal](assets/{s}.png)\n\n![outside](../{s}.png)\n\n![remote](https://node.example/{s}.png)", .{ &hex, &invalid_digest, &hex, &hex });
    defer a.free(source);
    const result = try render(a, "图", source, .{ .assets = .{ .context = &fixture, .read = Fixture.load } });
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    try std.testing.expectEqual(@as(usize, 1), result.images_embedded);
    try std.testing.expectEqual(@as(usize, 3), result.source_fallbacks);
    try includes(result.bytes, "<img src=\"data:image/png;base64,");
    try includes(result.bytes, "width=\"2\" height=\"3\" alt=\"甲 &quot;乙\">");
    try std.testing.expect(std.mem.find(u8, result.bytes, "src=\"https:") == null);
    fixture.calls = 0;
    const capped = try render(a, "图", source, .{
        .limits = .{ .image_uses = 0 },
        .assets = .{ .context = &fixture, .read = Fixture.load },
    });
    defer capped.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), capped.images_embedded);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}

test "notes HTML export fails whole before partial output on text and parse bounds" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidExportTitle, render(a, "\x80", "ok", .{}));
    try std.testing.expectError(error.MarkdownInvalidUtf8, render(a, "title", "no \x80", .{}));
    try std.testing.expectError(error.HtmlExportTooLarge, render(a, "title", "body", .{ .limits = .{ .html_bytes = 240 } }));
    var cancel: Cancellation = .init(true);
    try std.testing.expectError(error.ExportCancelled, render(a, "title", "body", .{ .cancel = &cancel }));
}

test "notes HTML publish only creates a new private file, never follows or overwrites" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const d = temporary.dir;
    var cancel: Cancellation = .init(true);
    try std.testing.expectError(error.ExportCancelled, publishNew(io, d, "cancel.html", "body", &cancel));
    try std.testing.expectError(error.InvalidHtmlExportName, publishNew(io, d, "../danger.html", "body", null));
    try std.testing.expectError(error.InvalidHtmlExportName, publishNew(io, d, "other.pdf", "body", null));
    try publishNew(io, d, "note.html", "<!doctype html>\n中文\n", null);
    try std.testing.expectError(error.ExportDestinationExists, publishNew(io, d, "note.html", "corrupt", null));
    try d.symLink(io, "note.html", "alias.html", .{});
    try std.testing.expectError(error.ExportDestinationExists, publishNew(io, d, "alias.html", "corrupt", null));
    const data = try d.readFileAlloc(io, "note.html", a, .limited(1024));
    defer a.free(data);
    try std.testing.expectEqualStrings("<!doctype html>\n中文\n", data);
    try std.testing.expectError(error.FileNotFound, d.statFile(io, "cancel.html", .{}));
    var entries = d.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "note.html") or std.mem.eql(u8, entry.name, "alias.html"));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    const info = try d.statFile(io, "note.html", .{ .follow_symlinks = false });
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt(info.permissions))) & 0o777);
}
