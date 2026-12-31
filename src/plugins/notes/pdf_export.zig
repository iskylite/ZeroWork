//! Bounded static Note print plan and in-memory Quartz export. No file path,
//! window/view screenshot, DOM, remote assets, or interpretable source can
//! enter the native writer. The editor, HTML export, and PDF share one AST.
const std = @import("std");
const builtin = @import("builtin");
const md = @import("markdown_document.zig");
const export_image = @import("export_image.zig");
const math_layout = @import("math_layout.zig");
const native_math = @import("math_native.zig");
const flow = @import("mermaid_flowchart.zig");
const diagram = @import("mermaid_layout.zig");
const highlight = @import("code_highlight.zig");
const A = std.mem.Allocator;
const Cancel = std.atomic.Value(bool);

pub const Paper = enum(u8) { a4, letter };
pub const Limits = struct {
    output_bytes: usize = 24 * 1024 * 1024,
    pages: usize = 200,
    print_bytes: usize = 8 * 1024 * 1024,
    block_bytes: usize = 192 * 1024,
    blocks: usize = 32 * 1024,
    vector_marks: usize = 32 * 1024,
    diagram_attempts: usize = 64,
    image_attempts: usize = 24,
    image_bytes: usize = 6 * 1024 * 1024,
    total_image_bytes: usize = 12 * 1024 * 1024,
    image_dimension: usize = 8192,
    image_pixels: usize = 12 * 1024 * 1024,
    total_image_pixels: usize = 20 * 1024 * 1024,
    total_print_image_pixels: usize = 4 * 1024 * 1024,
};
pub const Raster = export_image.Raster;
pub const RasterBudget = export_image.RasterBudget;
pub const RasterLoader = export_image.RasterLoader;
pub const Options = struct {
    paper: Paper = .a4,
    limits: Limits = .{},
    cancel: ?*const Cancel = null,
    images: ?RasterLoader = null,
};
pub const Result = struct {
    bytes: []u8,
    pages: usize,
    source_fallbacks: usize,
    images_embedded: usize = 0,

    pub fn deinit(self: Result, a: A) void {
        a.free(self.bytes);
    }
};

const Role = enum(u8) { body, title, h1, h2, h3, h4, h5, h6, code, literal, rule, caption, table_head, table_cell };
const Face = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    code: bool = false,
    strike: bool = false,
    link_text: bool = false,
    literal: bool = false,
    _: u2 = 0,
};
const Span = extern struct { start: usize, end: usize, face: u8 };
const NativeFigure = extern struct {
    rgba: [*]const u8,
    rgba_len: usize,
    caption: [*]const u8,
    caption_len: usize,
    width: u32,
    height: u32,
    print_width: u32,
    print_height: u32,
};
// Geometry is local, in points, y-down. Glyphs retain the *same CTLine*
// that supplied width/ascent/descent; Quartz embeds text, not screenshots.
const MarkKind = enum(u8) { glyph, rule, stroke, dotted, head, rectangle, rounded, diamond, circle };
const Mark = extern struct {
    run: ?*anyopaque = null,
    x: f32,
    y: f32,
    w: f32 = 0,
    h: f32 = 0,
    a: f32 = 0,
    b: f32 = 0,
    kind: MarkKind,
};
const Vector = extern struct { marks: [*]const Mark, count: usize, width: f32, height: f32, ascent: f32 };
const Inline = extern struct { start: usize, vector: *const Vector };
const NativeTableCell = extern struct {
    text: [*]const u8,
    len: usize,
    spans: [*]const Span,
    span_count: usize,
    inlines: ?[*]const Inline = null,
    inline_count: usize = 0,
    alignment: u8, // 0 = left/none, 1 = center, 2 = right
};
const NativeTable = extern struct {
    cells: [*]const NativeTableCell,
    row_count: usize,
    col_count: usize,
    has_header: bool,
};
const Block = extern struct {
    text: [*]const u8,
    len: usize,
    spans: [*]const Span,
    span_count: usize,
    figure: ?*const NativeFigure = null,
    vector: ?*const Vector = null,
    table: ?*const NativeTable = null,
    inlines: ?[*]const Inline = null,
    inline_count: usize = 0,
    code_lang: ?[*]const u8 = null,
    code_lang_len: usize = 0,
    role: Role,
    quote_depth: u8,
    list_depth: u8,
    /// A hanging indent applies only on wrapped lines, not to the marker.
    marker_bytes: u8,
};
const NativeOutput = extern struct { pages: usize, figures: usize = 0, figure_fallbacks: usize = 0 };
const NativeResult = enum(c_int) { ok, invalid, page_limit, output_failed, cancelled, layout_failed, _ };
extern fn zw_notes_pdf_write(blocks: [*]const Block, count: usize, paper: Paper, page_limit: usize, owner: *anyopaque, sink: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) bool, should_cancel: *const fn (*anyopaque) callconv(.c) bool, out: *NativeOutput) NativeResult;

fn cancelled(token: ?*const Cancel) bool {
    return if (token) |flag| flag.load(.acquire) else false;
}

pub fn render(a: A, title: []const u8, body: []const u8, options: Options) !Result {
    if (builtin.os.tag != .macos) return error.NativePdfUnavailable;
    if (cancelled(options.cancel)) return error.ExportCancelled;
    var plan = try Plan.init(a, title, body, options);
    defer plan.deinit();
    var writer: Writer = .{ .a = a, .limits = options.limits, .cancel = options.cancel };
    defer writer.bytes.deinit(a);
    var info: NativeOutput = .{ .pages = 0 };
    const status = zw_notes_pdf_write(plan.blocks.ptr, plan.blocks.len, options.paper, @min(options.limits.pages, (Limits{}).pages), &writer, Writer.append, Writer.shouldCancel, &info);
    if (writer.failure) |err| return err;
    if (cancelled(options.cancel)) return error.ExportCancelled;
    switch (status) {
        .ok => {},
        .page_limit => return error.PdfPageLimit,
        .cancelled => return error.ExportCancelled,
        .layout_failed => return error.PdfLayoutFailed,
        else => return error.NativePdfWriteFailed,
    }
    if (info.pages == 0 or !std.mem.startsWith(u8, writer.bytes.items, "%PDF-")) return error.NativePdfWriteFailed;
    return .{
        .bytes = try writer.bytes.toOwnedSlice(a),
        .pages = info.pages,
        .source_fallbacks = plan.fallbacks + info.figure_fallbacks,
        .images_embedded = info.figures,
    };
}

const Writer = struct {
    a: A,
    limits: Limits,
    cancel: ?*const Cancel,
    bytes: std.ArrayList(u8) = .empty,
    failure: ?(A.Error || error{PdfOutputLimit}) = null,

    fn append(raw: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) bool {
        const self: *Writer = @ptrCast(@alignCast(raw));
        if (self.failure != null or cancelled(self.cancel)) return false;
        if (len > @min(self.limits.output_bytes, (Limits{}).output_bytes) -| self.bytes.items.len) {
            self.failure = error.PdfOutputLimit;
            return false;
        }
        self.bytes.appendSlice(self.a, ptr[0..len]) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    fn shouldCancel(raw: *anyopaque) callconv(.c) bool {
        return cancelled((@as(*Writer, @ptrCast(@alignCast(raw)))).cancel);
    }
};

const Indent = struct { quote: u8 = 0, list: u8 = 0 };
const LineText = struct {
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    marker_bytes: u8 = 0,
    formulas: std.ArrayList(Inline) = .empty,
    math_px: f32 = 11.2,
    // Account for page margins, quote nesting, list and hanging indents.
    inline_width: f32 = 480,
    fn write(line: *LineText, a: A, segment: []const u8, face: Face, options: Options) !void {
        if (segment.len == 0) return;
        const limit = @min(options.limits.block_bytes, (Limits{}).block_bytes);
        const at = line.text.items.len;
        if (segment.len > limit -| at) return error.PdfBlockLimit;
        // Normalize only the printed representation, never the stored body.
        // Replace non-text ASCII controls that some PDF readers mistake for
        // layout/action delimiters. Valid UTF-8 multibyte segments are intact.
        for (segment, 0..) |byte, index| {
            if (index & 4095 == 0 and cancelled(options.cancel)) return error.ExportCancelled;
            switch (byte) {
                '\r' => if (index + 1 == segment.len or segment[index + 1] != '\n') try line.text.append(a, '\n'),
                0...8, 11, 12, 14...31, 127 => try line.text.appendSlice(a, "\xef\xbf\xbd"),
                else => try line.text.append(a, byte),
            }
            if (line.text.items.len > limit) return error.PdfBlockLimit;
        }
        const end = line.text.items.len;
        if (end == at) return;
        const flags: u8 = @bitCast(face);
        if (flags != 0) {
            if (line.spans.items.len > 0) {
                const last = &line.spans.items[line.spans.items.len - 1];
                if (last.end == at and last.face == flags) {
                    last.end = end;
                    return;
                }
            }
            try line.spans.append(a, .{ .start = at, .end = end, .face = flags });
        }
    }
};

const Plan = struct {
    arena: std.heap.ArenaAllocator,
    blocks: []const Block,
    images: []const Raster,
    fonts: native_math.FontContext,
    fallbacks: usize,

    fn deinit(self: *Plan) void {
        for (self.images) |raster| raster.deinit();
        self.fonts.deinit();
        self.arena.deinit();
    }

    fn init(a: A, title: []const u8, body: []const u8, options: Options) !Plan {
        if (title.len > 4096 or !std.unicode.utf8ValidateSlice(title)) return error.InvalidExportTitle;
        if (cancelled(options.cancel)) return error.ExportCancelled;
        var ast = md.parse(a, body, .{ .cancel = options.cancel }) catch |err| switch (err) {
            error.MarkdownCancelled => return error.ExportCancelled,
            else => return err,
        };
        defer ast.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        var builder: Builder = .{
            .a = alloc,
            .source = body,
            .ast = &ast,
            .options = options,
            .fonts = .{ .a = a },
            .title_trimmed = std.mem.trim(u8, title, " \t\r\n"),
        };
        errdefer builder.fonts.deinit();
        errdefer for (builder.images.items) |raster| raster.deinit();
        var title_line: LineText = .{};
        try title_line.write(alloc, if (title.len != 0) title else "Untitled", .{}, options);
        try builder.finish(title_line, .title, .{});
        try builder.children(0, .{}, 0);
        return .{ .arena = arena, .blocks = builder.blocks.items, .images = builder.images.items, .fonts = builder.fonts, .fallbacks = builder.fallbacks };
    }
};

const Builder = struct {
    a: A,
    source: []const u8,
    ast: *const md.Parsed,
    options: Options,
    blocks: std.ArrayList(Block) = .empty,
    images: std.ArrayList(Raster) = .empty,
    fonts: native_math.FontContext,
    marks: usize = 0,
    diagram_attempts: usize = 0,
    image_attempts: usize = 0,
    image_bytes: usize = 0,
    image_pixels: usize = 0,
    print_image_pixels: usize = 0,
    print_bytes: usize = 0,
    fallbacks: usize = 0,
    title_trimmed: []const u8 = "",
    checked_first_block: bool = false,

    fn finish(self: *Builder, line: LineText, role: Role, indent: Indent) !void {
        if (cancelled(self.options.cancel)) return error.ExportCancelled;
        if (self.blocks.items.len >= @min(self.options.limits.blocks, (Limits{}).blocks)) return error.PdfBlockLimit;
        if (line.text.items.len > @min(self.options.limits.print_bytes, (Limits{}).print_bytes) -| self.print_bytes) return error.PdfPrintLimit;
        self.print_bytes += line.text.items.len;
        if (line.text.items.len == 0 and role != .rule and role != .code) return;
        // Parser's authoritative byte range can point inside a child. Never
        // place source coordinates in the native ABI, only UTF-8 print spans.
        try self.blocks.append(self.a, .{
            .text = line.text.items.ptr,
            .len = line.text.items.len,
            .spans = line.spans.items.ptr,
            .span_count = line.spans.items.len,
            .inlines = if (line.formulas.items.len == 0) null else line.formulas.items.ptr,
            .inline_count = line.formulas.items.len,
            .role = role,
            .quote_depth = indent.quote,
            .list_depth = indent.list,
            .marker_bytes = line.marker_bytes,
        });
    }

    fn children(self: *Builder, parent: usize, indent: Indent, depth: usize) anyerror!void {
        var child = self.ast.nodes[parent].first_child;
        while (child) |id| : (child = self.ast.nodes[id].next_sibling) try self.block(id, indent, depth + 1);
    }

    fn block(self: *Builder, id: usize, indent: Indent, depth: usize) anyerror!void {
        if (cancelled(self.options.cancel)) return error.ExportCancelled;
        if (depth > (md.Limits{}).max_depth * 2 + 8) return error.PdfStructureLimit;
        const n = self.ast.nodes[id];
        switch (n.kind) {
            .paragraph, .heading => {
                if (depth == 1 and !self.checked_first_block) {
                    self.checked_first_block = true;
                    if (n.kind == .heading and n.heading_level == 1) {
                        const h_text = std.mem.trim(u8, n.content.text(self.source), " \t\r\n");
                        if (self.title_trimmed.len > 0 and std.ascii.eqlIgnoreCase(h_text, self.title_trimmed)) {
                            return;
                        }
                    }
                }
                if (n.kind == .paragraph and n.parent == 0 and self.options.images != null) {
                    try self.figureParagraph(id, indent, depth);
                    return;
                }
                var line = self.bodyLine(indent, 0);
                if (n.kind == .heading) line.math_px = switch (n.heading_level) {
                    1 => 18.5,
                    2 => 15,
                    3 => 12.5,
                    4 => 11.2,
                    5 => 10.6,
                    else => 10.2,
                };
                try self.inlines(id, &line, .{}, depth);
                try self.finish(line, if (n.kind == .paragraph) .body else switch (n.heading_level) {
                    1 => .h1,
                    2 => .h2,
                    3 => .h3,
                    4 => .h4,
                    5 => .h5,
                    else => .h6,
                }, indent);
            },
            .block_quote => try self.children(id, .{ .quote = indent.quote +| 1, .list = indent.list }, depth),
            .bullet_list => {
                var child = self.ast.nodes[id].first_child;
                while (child) |cid| : (child = self.ast.nodes[cid].next_sibling) {
                    const cn = self.ast.nodes[cid];
                    if (cn.kind == .list_item) try self.item(cid, cn, indent, depth + 1, null) else try self.block(cid, indent, depth + 1);
                }
            },
            .ordered_list => {
                var ordinal: u32 = n.ordered_start orelse 1;
                var child = self.ast.nodes[id].first_child;
                while (child) |cid| : (child = self.ast.nodes[cid].next_sibling) {
                    const cn = self.ast.nodes[cid];
                    if (cn.kind == .list_item) {
                        try self.item(cid, cn, indent, depth + 1, ordinal);
                        ordinal +|= 1;
                    } else try self.block(cid, indent, depth + 1);
                }
            },
            .list_item => try self.item(id, n, indent, depth, null),
            .fenced_code, .indented_code => {
                const info = if (n.info) |label| label.text(self.source) else "";
                const lang = info[0 .. std.mem.findAny(u8, info, " \t") orelse info.len];
                if (std.ascii.eqlIgnoreCase(lang, "mermaid"))
                    return self.vectorBlock(n, indent, try self.flowFigure(id, n, info));
                if (std.ascii.eqlIgnoreCase(lang, "math"))
                    return self.vectorBlock(n, indent, try self.formula(n, true, 16, self.bodyLine(indent, 0).inline_width));
                const hl_lang = if (n.kind == .fenced_code) highlight.languageOf(info) else null;
                var hl_state: highlight.State = .normal;
                var hl_tokens: [highlight.max_line_tokens]highlight.Token = undefined;
                var line: LineText = .{};
                const first = self.ast.lineAt(n.range.start) orelse return error.InvalidExportSource;
                var seen_body = false;
                for (self.ast.lines[first..]) |physical| {
                    if (physical.block != id) break;
                    if (physical.role != .fence_body) continue;
                    if (seen_body) try line.write(self.a, "\n", .{}, self.options);
                    const raw_line = physical.visible.text(self.source);
                    var col: usize = 0;
                    if (hl_lang) |hlang| {
                        if (highlight.scan(raw_line, hlang, hl_state, &hl_tokens)) |res| {
                            hl_state = res.next;
                            var cursor: usize = 0;
                            for (hl_tokens[0..res.count]) |tok| {
                                if (tok.start > cursor) try self.writeCodeExpanded(&line, raw_line[cursor..tok.start], &col, 0);
                                const code_face: u8 = switch (tok.kind) {
                                    .keyword => 1,
                                    .string => 2,
                                    .number => 3,
                                    .comment => 4,
                                    .literal => 5,
                                };
                                try self.writeCodeExpanded(&line, raw_line[tok.start..tok.end], &col, code_face);
                                cursor = tok.end;
                            }
                            if (cursor < raw_line.len) try self.writeCodeExpanded(&line, raw_line[cursor..], &col, 0);
                        } else |_| {
                            hl_state = .normal;
                            try self.writeCodeExpanded(&line, raw_line, &col, 0);
                        }
                    } else {
                        try self.writeCodeExpanded(&line, raw_line, &col, 0);
                    }
                    seen_body = true;
                }
                try self.finish(line, .code, indent);
                if (n.kind == .fenced_code and lang.len > 0 and lang.len <= 24 and self.blocks.items.len > 0) {
                    var valid_badge = true;
                    for (lang) |ch| {
                        if (ch <= 0x20 or ch >= 0x7f) {
                            valid_badge = false;
                            break;
                        }
                    }
                    if (valid_badge) {
                        const badge = try self.a.dupe(u8, lang);
                        self.blocks.items[self.blocks.items.len - 1].code_lang = badge.ptr;
                        self.blocks.items[self.blocks.items.len - 1].code_lang_len = badge.len;
                    }
                }
            },
            .thematic_break => try self.finish(.{}, .rule, indent),
            .math_block => try self.vectorBlock(n, indent, try self.formula(n, true, 16, self.bodyLine(indent, 0).inline_width)),
            .table => try self.tableBlock(n, indent, depth),
            .html_block => try self.literalBlock(n, indent),
            .link_definition => {},
            else => return error.InvalidExportSource,
        }
    }

    fn bodyLine(_: *Builder, indent: Indent, max_hang: f32) LineText {
        return .{ .inline_width = 480 - 9 * @as(f32, @floatFromInt(@min(indent.quote, 12))) -
            10 * @as(f32, @floatFromInt(@min(indent.list, 16))) - max_hang };
    }

    fn vectorBlock(self: *Builder, n: md.Node, indent: Indent, vector: ?*const Vector) !void {
        const v = vector orelse return self.literalBlock(n, indent);
        var raw: LineText = .{};
        try raw.write(self.a, std.mem.trimEnd(u8, n.range.text(self.source), "\r\n"), .{}, self.options);
        try self.finish(raw, .literal, indent);
        self.blocks.items[self.blocks.items.len - 1].vector = v;
    }

    fn remainingMarks(self: *Builder) usize {
        return @min(self.options.limits.vector_marks, (Limits{}).vector_marks) -| self.marks;
    }

    fn storeVector(self: *Builder, items: []const Mark, width: f32, height: f32, ascent: f32) !?*const Vector {
        if (items.len == 0 or items.len > self.remainingMarks() or
            width <= 0 or height <= 0 or !std.math.isFinite(width) or !std.math.isFinite(height)) return null;
        const v = try self.a.create(Vector);
        v.* = .{ .marks = (try self.a.dupe(Mark, items)).ptr, .count = items.len, .width = width, .height = height, .ascent = ascent };
        self.marks += items.len;
        return v;
    }

    fn formula(self: *Builder, n: md.Node, display: bool, px: f32, max_width: f32) !?*const Vector {
        if (builtin.os.tag != .macos or self.remainingMarks() == 0) return null;
        const f = self.ast.formulas[n.formula orelse return null];
        const a = self.fonts.a;
        const plan = math_layout.layout(a, .{ .allocator = a, .nodes = f.math_nodes, .root = f.math_root }, f.expression, self.fonts.provider(), .{
            .style = if (display) .display else .text,
            .font_px = px,
            .max_width = max_width,
            .max_height = if (display) 360 else 90,
            .max_primitives = @min(self.remainingMarks(), 4096),
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (self.fonts.failure) |cause| if (cause == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        defer plan.deinit();
        var marks: std.ArrayList(Mark) = .empty;
        defer marks.deinit(a);
        for (plan.primitives) |op| {
            if (cancelled(self.options.cancel)) return error.ExportCancelled;
            try marks.append(a, switch (op.value) {
                .glyph => |g| .{ .kind = .glyph, .run = (self.fonts.measuredRun(g.text, g.font) orelse return null).handle, .x = g.baseline.x, .y = plan.size.ascent + g.baseline.y },
                .rule => |r| .{ .kind = .rule, .x = r.rect.x, .y = plan.size.ascent + r.rect.y, .w = r.rect.w, .h = r.rect.h },
                .stroke => |l| .{ .kind = .stroke, .x = l.from.x, .y = plan.size.ascent + l.from.y, .w = l.to.x, .h = plan.size.ascent + l.to.y, .a = l.width },
            });
        }
        return self.storeVector(marks.items, plan.size.width, plan.size.height(), plan.size.ascent);
    }

    fn labelFont(role: diagram.TextRole) math_layout.Font {
        return .{ .face = .roman, .px = if (role == .node) 12 else 10.5 };
    }

    fn measureLabel(raw: *anyopaque, _: flow.Range, text: []const u8, role: diagram.TextRole) ?diagram.Metrics {
        const self: *Builder = @ptrCast(@alignCast(raw));
        const m = self.fonts.provider();
        const size = m.glyph(m.context, text, labelFont(role)) orelse return null;
        return .{ .width = size.width, .height = size.ascent + size.descent, .glyph_commands = std.unicode.utf8CountCodepoints(text) catch return null };
    }

    fn flowLabel(self: *Builder, marks: *std.ArrayList(Mark), label: diagram.Label, source: []const u8, role: diagram.TextRole) !void {
        const text = label.source.text(source);
        const font = labelFont(role);
        // A match returns the identical CTLine including CoreText's fallback face for Chinese.
        if (self.fonts.measuredRun(text, font)) |r| {
            const box = label.bounds;
            try marks.append(self.fonts.a, .{ .kind = .glyph, .run = r.handle, .x = box.x + (box.width - r.metrics.width) * 0.5 + r.metrics.origin_inset, .y = box.y + (box.height - r.metrics.ascent - r.metrics.descent) * 0.5 + r.metrics.ascent });
            return;
        }
        return error.PdfLayoutFailed;
    }

    fn flowFigure(self: *Builder, id: usize, n: md.Node, info: []const u8) !?*const Vector {
        if (builtin.os.tag != .macos or self.remainingMarks() == 0 or n.kind != .fenced_code or
            !std.ascii.eqlIgnoreCase(info, "mermaid") or n.parent != 0 or n.syntax.opening == null or n.syntax.closing == null or
            self.diagram_attempts >= @min(self.options.limits.diagram_attempts, (Limits{}).diagram_attempts)) return null;
        const first = self.ast.lineAt(n.syntax.opening.?.start) orelse return null;
        const last = self.ast.lineAt(n.syntax.closing.?.start) orelse return null;
        if (last <= first + 1 or last - first >= 128 or self.ast.lines[first].role != .fence_open or
            self.ast.lines[last].role != .fence_close or self.ast.lines[last].block != id) return null;
        self.diagram_attempts += 1;
        const source = self.source[self.ast.lines[first + 1].raw.start..self.ast.lines[last].raw.start];
        const a = self.fonts.a;
        var graph = flow.parse(a, source, .{ .cancel = self.options.cancel }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.MermaidCancelled => return error.ExportCancelled,
            else => return null,
        };
        defer graph.deinit();
        var plan = diagram.layout(a, &graph, .{ .context = self, .run = measureLabel }, .{
            // Keep text legible: even the widest accepted figure prints at
            // >= 80% (including the smaller A4 printable area), never clipped.
            .width = if (self.options.paper == .a4) 610 else 632,
            .height = 384,
            .cancel = self.options.cancel,
        }) catch |err| {
            if (err == error.MermaidLayoutCancelled) return error.ExportCancelled;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (self.fonts.failure) |cause| if (cause == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        defer plan.deinit();
        var marks: std.ArrayList(Mark) = .empty;
        defer marks.deinit(a);
        for (plan.edges) |*e| {
            const pts = e.route();
            if (pts.len < 2) return null;
            for (pts[1..], pts[0 .. pts.len - 1]) |to, from| try marks.append(a, .{
                .kind = if (e.style == .dotted_arrow) .dotted else .stroke,
                .x = from.x,
                .y = from.y,
                .w = to.x,
                .h = to.y,
                .a = 1.2,
            });
            if (e.style != .open) {
                const end = pts[pts.len - 1];
                const prev = pts[pts.len - 2];
                const dx = end.x - prev.x;
                const dy = end.y - prev.y;
                const length = @sqrt(dx * dx + dy * dy);
                if (length == 0) return null;
                const ux = dx / length;
                const uy = dy / length;
                const x = end.x - ux * 7;
                const y = end.y - uy * 7;
                try marks.append(a, .{ .kind = .head, .x = end.x, .y = end.y, .w = x + uy * 3, .h = y - ux * 3, .a = x - uy * 3, .b = y + ux * 3 });
            }
        }
        for (plan.nodes) |node| {
            const r = node.frame;
            try marks.append(a, .{ .kind = switch (node.shape) {
                .rectangle => .rectangle,
                .rounded => .rounded,
                .diamond => .diamond,
                .circle => .circle,
            }, .x = r.x, .y = r.y, .w = r.width, .h = r.height });
            try self.flowLabel(&marks, node.label, source, .node);
        }
        for (plan.edges) |e| if (e.label) |l| try self.flowLabel(&marks, l, source, .edge);
        return self.storeVector(marks.items, plan.width, plan.height, plan.height);
    }

    fn tableBlock(self: *Builder, n: md.Node, indent: Indent, depth: usize) anyerror!void {
        if (cancelled(self.options.cancel)) return error.ExportCancelled;
        var row_count: usize = 0;
        var col_count: usize = 0;
        var has_header = false;
        var row_id = n.first_child;
        while (row_id) |rid| : (row_id = self.ast.nodes[rid].next_sibling) {
            const row_node = self.ast.nodes[rid];
            if (row_node.kind != .table_row) continue;
            if (row_count == 0) {
                has_header = row_node.header;
                var cid = row_node.first_child;
                while (cid) |cell_idx| : (cid = self.ast.nodes[cell_idx].next_sibling) {
                    if (self.ast.nodes[cell_idx].kind == .table_cell) col_count += 1;
                }
            }
            row_count += 1;
        }
        if (row_count == 0 or col_count == 0 or col_count > 16 or row_count > 8192 or row_count * col_count > 8192) {
            return self.literalBlock(n, indent);
        }
        if (self.blocks.items.len >= @min(self.options.limits.blocks, (Limits{}).blocks)) return error.PdfBlockLimit;

        const cells = try self.a.alloc(NativeTableCell, row_count * col_count);
        const print_limit = @min(self.options.limits.print_bytes, (Limits{}).print_bytes);
        var r_idx: usize = 0;
        row_id = n.first_child;
        while (row_id) |rid| : (row_id = self.ast.nodes[rid].next_sibling) {
            const row_node = self.ast.nodes[rid];
            if (row_node.kind != .table_row) continue;
            var c_idx: usize = 0;
            var cid = row_node.first_child;
            while (cid) |cell_idx| : (cid = self.ast.nodes[cell_idx].next_sibling) {
                const cell_node = self.ast.nodes[cell_idx];
                if (cell_node.kind != .table_cell) continue;
                if (c_idx >= col_count) break;
                var cell_line: LineText = .{ .math_px = 8.8, .inline_width = 220 };
                try self.inlines(cell_idx, &cell_line, .{}, depth + 2);
                if (cell_line.text.items.len > print_limit -| self.print_bytes) return error.PdfPrintLimit;
                self.print_bytes += cell_line.text.items.len;
                const align_code: u8 = switch (cell_node.alignment) {
                    .center => 1,
                    .right => 2,
                    .none, .left => 0,
                };
                cells[r_idx * col_count + c_idx] = .{
                    .text = cell_line.text.items.ptr,
                    .len = cell_line.text.items.len,
                    .spans = cell_line.spans.items.ptr,
                    .span_count = cell_line.spans.items.len,
                    .inlines = if (cell_line.formulas.items.len == 0) null else cell_line.formulas.items.ptr,
                    .inline_count = cell_line.formulas.items.len,
                    .alignment = align_code,
                };
                c_idx += 1;
            }
            while (c_idx < col_count) : (c_idx += 1) {
                cells[r_idx * col_count + c_idx] = .{
                    .text = "".ptr,
                    .len = 0,
                    .spans = (&[_]Span{}).ptr,
                    .span_count = 0,
                    .alignment = 0,
                };
            }
            r_idx += 1;
        }
        const table_ptr = try self.a.create(NativeTable);
        table_ptr.* = .{
            .cells = cells.ptr,
            .row_count = row_count,
            .col_count = col_count,
            .has_header = has_header,
        };
        try self.blocks.append(self.a, .{
            .text = "".ptr,
            .len = 0,
            .spans = (&[_]Span{}).ptr,
            .span_count = 0,
            .table = table_ptr,
            .role = .body,
            .quote_depth = indent.quote,
            .list_depth = indent.list,
            .marker_bytes = 0,
        });
    }

    fn writeCodeExpanded(self: *Builder, line: *LineText, slice: []const u8, col: *usize, face_code: u8) !void {
        const face: Face = @bitCast(face_code);
        var start: usize = 0;
        for (slice, 0..) |b, idx| {
            if (b == '\t') {
                if (idx > start) {
                    try line.write(self.a, slice[start..idx], face, self.options);
                    col.* += idx - start;
                }
                const spaces_count = 4 - (col.* % 4);
                const spaces = "    ";
                try line.write(self.a, spaces[0..spaces_count], face, self.options);
                col.* += spaces_count;
                start = idx + 1;
            }
        }
        if (slice.len > start) {
            try line.write(self.a, slice[start..], face, self.options);
            col.* += slice.len - start;
        }
    }

    fn writeTextWithBr(self: *Builder, line: *LineText, segment: []const u8, face: Face) !void {
        var i: usize = 0;
        var lit_start: usize = 0;
        while (i < segment.len) {
            if (segment[i] == '<' and i + 3 < segment.len and
                std.ascii.toLower(segment[i + 1]) == 'b' and
                std.ascii.toLower(segment[i + 2]) == 'r')
            {
                var j = i + 3;
                while (j < segment.len and (segment[j] == ' ' or segment[j] == '\t')) : (j += 1) {}
                if (j < segment.len and segment[j] == '/') {
                    j += 1;
                    while (j < segment.len and (segment[j] == ' ' or segment[j] == '\t')) : (j += 1) {}
                }
                if (j < segment.len and segment[j] == '>') {
                    if (i > lit_start) try line.write(self.a, segment[lit_start..i], face, self.options);
                    try line.write(self.a, "\n", face, self.options);
                    i = j + 1;
                    lit_start = i;
                    continue;
                }
            }
            i += 1;
        }
        if (lit_start < segment.len) try line.write(self.a, segment[lit_start..], face, self.options);
    }

    fn literalBlock(self: *Builder, n: md.Node, indent: Indent) !void {
        var line: LineText = .{};
        try line.write(self.a, std.mem.trimEnd(u8, n.range.text(self.source), "\r\n"), .{}, self.options);
        self.fallbacks += 1;
        try self.finish(line, .literal, indent);
    }

    fn item(self: *Builder, id: usize, n: md.Node, indent: Indent, depth: usize, ordered_num: ?u32) !void {
        const inside: Indent = .{ .quote = indent.quote, .list = indent.list +| 1 };
        var next = self.ast.nodes[id].first_child;
        const first_is_para = if (next) |child| self.ast.nodes[child].kind == .paragraph else false;
        if (!first_is_para and n.task_marker == null and next != null) {
            while (next) |child| : (next = self.ast.nodes[child].next_sibling) try self.block(child, inside, depth + 1);
            return;
        }
        var line = self.bodyLine(inside, 100);
        if (ordered_num) |num| {
            var num_buf: [16]u8 = undefined;
            const marker = std.fmt.bufPrint(&num_buf, "{d}. ", .{num}) catch "1. ";
            try line.write(self.a, marker, .{}, self.options);
        } else {
            try line.write(self.a, "• ", .{}, self.options);
        }
        if (n.task_marker != null) try line.write(self.a, if (n.task_checked) "[x] " else "[ ] ", .{}, self.options);
        line.marker_bytes = @intCast(line.text.items.len);
        if (first_is_para) {
            const child = next.?;
            try self.inlines(child, &line, .{}, depth);
            next = self.ast.nodes[child].next_sibling;
        }
        try self.finish(line, .body, inside);
        while (next) |child| : (next = self.ast.nodes[child].next_sibling) try self.block(child, inside, depth + 1);
    }

    fn inlines(self: *Builder, parent: usize, line: *LineText, face: Face, depth: usize) anyerror!void {
        if (depth > (md.Limits{}).max_depth * 2 + 8) return error.PdfStructureLimit;
        var child = self.ast.nodes[parent].first_child;
        while (child) |id| : (child = self.ast.nodes[id].next_sibling) try self.oneInline(id, line, face, depth);
    }

    fn oneInline(self: *Builder, id: usize, line: *LineText, face: Face, depth: usize) anyerror!void {
        if (cancelled(self.options.cancel)) return error.ExportCancelled;
        const n = self.ast.nodes[id];
        var nested = face;
        switch (n.kind) {
            .text => try self.writeTextWithBr(line, n.content.text(self.source), face),
            .escape => try line.write(self.a, n.content.text(self.source), face, self.options),
            .hard_break => try line.write(self.a, "\n", face, self.options),
            .soft_break => try line.write(self.a, " ", face, self.options),
            .strong => {
                nested.bold = true;
                try self.inlines(id, line, nested, depth + 1);
            },
            .emphasis => {
                nested.italic = true;
                try self.inlines(id, line, nested, depth + 1);
            },
            .strikethrough => {
                nested.strike = true;
                try self.inlines(id, line, nested, depth + 1);
            },
            .inline_code => {
                nested.code = true;
                if (n.normalized_literal) |normalized| {
                    try line.write(self.a, normalized, nested, self.options);
                } else if (n.first_child != null) {
                    var start = n.content.start;
                    var child = n.first_child;
                    while (child) |cid| : (child = self.ast.nodes[cid].next_sibling) {
                        const esc = self.ast.nodes[cid];
                        if (esc.kind != .escape or esc.range.start < start or esc.range.end > n.content.end) continue;
                        try line.write(self.a, self.source[start..esc.range.start], nested, self.options);
                        try line.write(self.a, esc.content.text(self.source), nested, self.options);
                        start = esc.range.end;
                    }
                    try line.write(self.a, self.source[start..n.content.end], nested, self.options);
                } else {
                    try line.write(self.a, n.content.text(self.source), nested, self.options);
                }
            },
            .link, .reference_link => {
                // No URI annotations in this version; show the author's
                // label without creating a launch action or reading a URL.
                if (self.ast.linkDestination(id) == null) {
                    try self.inlineLiteral(line, n, nested);
                } else {
                    nested.link_text = true;
                    if (n.first_child != null) {
                        try self.inlines(id, line, nested, depth + 1);
                    } else {
                        try line.write(self.a, n.content.text(self.source), nested, self.options);
                    }
                }
            },
            .math_inline => {
                const vector = try self.formula(n, false, line.math_px, line.inline_width) orelse
                    return self.inlineLiteral(line, n, nested);
                const at = line.text.items.len;
                try line.write(self.a, "\u{fffc}", .{}, self.options);
                try line.formulas.append(self.a, .{ .start = at, .vector = vector });
            },
            .image, .reference_image => try self.inlineLiteral(line, n, nested),
            else => return error.InvalidExportSource,
        }
    }

    fn figureParagraph(self: *Builder, id: usize, indent: Indent, depth: usize) !void {
        var child = self.ast.nodes[id].first_child;
        var line: LineText = .{};
        var after_figure = false;
        while (child) |node| : (child = self.ast.nodes[node].next_sibling) {
            const n = self.ast.nodes[node];
            if (after_figure and (n.kind == .soft_break or n.kind == .hard_break)) {
                after_figure = false;
                continue;
            }
            after_figure = false;
            if (try self.prepareFigure(node)) |figure| {
                try self.finish(line, .body, indent);
                line = .{};
                var raw: LineText = .{};
                try raw.write(self.a, n.range.text(self.source), .{}, self.options);
                try self.finish(raw, .literal, indent);
                self.blocks.items[self.blocks.items.len - 1].figure = figure;
                after_figure = true;
                continue;
            }
            try self.oneInline(node, &line, .{}, depth);
        }
        try self.finish(line, .body, indent);
    }

    fn prepareFigure(self: *Builder, id: usize) !?*const NativeFigure {
        if (cancelled(self.options.cancel)) return error.ExportCancelled;
        const n = self.ast.nodes[id];
        // Match the same typed, standalone direct link the asset authority
        // recognizes. Do not add permissions for inline or reference-only art.
        if (n.kind != .image or n.title != null) return null;
        const destination = self.ast.linkDestination(id) orelse return null;
        const path = destination.text(self.source);
        _ = export_image.kind(path) orelse return null;
        const physical = self.ast.lines[self.ast.lineAt(n.range.start) orelse return null].content;
        if (n.range.start < physical.start or n.range.end > physical.end) return null;
        const indent = self.source[physical.start..n.range.start];
        if (indent.len > 3 or std.mem.trim(u8, indent, " ").len != 0 or
            std.mem.trim(u8, self.source[n.range.end..physical.end], " \t").len != 0) return null;
        if (destination.start < n.range.start + 4 or n.range.end != destination.end + 1 or
            !std.mem.eql(u8, self.source[destination.start - 2 .. destination.start], "](") or
            self.source[destination.end] != ')') return null;
        const hard: Limits = .{};
        const lim = self.options.limits;
        if (self.image_attempts >= @min(hard.image_attempts, lim.image_attempts)) return null;
        const print_available = @min(hard.total_print_image_pixels, lim.total_print_image_pixels) -| self.print_image_pixels;
        const budget: RasterBudget = .{
            .bytes = @min(hard.image_bytes, lim.image_bytes, @min(hard.total_image_bytes, lim.total_image_bytes) -| self.image_bytes),
            .dimension = @min(hard.image_dimension, lim.image_dimension),
            .pixels = @min(hard.image_pixels, lim.image_pixels, @min(hard.total_image_pixels, lim.total_image_pixels) -| self.image_pixels),
        };
        if (budget.bytes < 8 or budget.dimension == 0 or budget.pixels == 0 or print_available == 0) return null;
        self.image_attempts += 1;
        const caption = n.content.text(self.source);
        if (caption.len > 768) return null; // no truncated caption
        const loader = self.options.images orelse return null;
        const raster = (try loader.read(loader.context, path, budget)) orelse return null;
        var kept = false;
        defer if (!kept) raster.deinit();
        if (cancelled(self.options.cancel)) return error.ExportCancelled;
        if (!export_image.verifyRaster(path, raster, budget)) return null;
        // Keep the sum of PDF resources bounded as well; JPEG can be small
        // on disk yet expensive as a PDF bitmap. Plan the exact print raster
        // dimensions once and pass them down, never increasing the source.
        const max_edge = @max(raster.width, raster.height);
        const print_edge = @min(max_edge, 1600);
        const print_width = (raster.width * print_edge + max_edge - 1) / max_edge;
        const print_height = (raster.height * print_edge + max_edge - 1) / max_edge;
        const print_pixels = @as(usize, print_width) * print_height;
        if (print_pixels > print_available) return null;
        var caption_text: LineText = .{};
        try caption_text.write(self.a, caption, .{}, self.options);
        const figure = try self.a.create(NativeFigure);
        figure.* = .{
            .rgba = raster.pixels.ptr,
            .rgba_len = raster.pixels.len,
            .caption = caption_text.text.items.ptr,
            .caption_len = caption_text.text.items.len,
            .width = raster.width,
            .height = raster.height,
            .print_width = print_width,
            .print_height = print_height,
        };
        try self.images.append(self.a, raster);
        self.image_bytes += raster.encoded.len;
        self.image_pixels += @as(usize, raster.width) * raster.height;
        self.print_image_pixels += print_pixels;
        kept = true;
        return figure;
    }

    fn inlineLiteral(self: *Builder, line: *LineText, n: md.Node, face: Face) !void {
        var literal = face;
        literal.literal = true;
        try line.write(self.a, n.range.text(self.source), literal, self.options);
        self.fallbacks += 1;
    }
};

fn expectBytes(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) != null);
}

test "PDF plan is read-only, distinguishes semantic styles, and prints unsupported data literally" {
    const a = std.testing.allocator;
    const source = "## 章节\r\n\r\n中文 **浓淡** *斜字体* ~~划掉~~ `x+y` $x^2$.\r\n\r\n" ++
        "> 3. [x] **完成**\r\n>    - 里边\r\n>\r\n> ```zig\r\n> A < B\r\n>\r\n> SECOND\r\n> ```\r\n\r\n" ++
        "![](https://example.invalid/a.png)\r\n\r\n<!-- <script>不会执行</script> -->\r\n\r\n| X | Y |\r\n|---|---|\r\n| 1 | 2 |\r\n";
    var plan = try Plan.init(a, "标题", source, .{});
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 2), plan.fallbacks);
    const total = plan.blocks;
    try std.testing.expectEqual(@as(usize, 9), total.len);
    try std.testing.expectEqual(Role.title, total[0].role);
    try std.testing.expectEqual(Role.h2, total[1].role);
    try std.testing.expectEqualStrings("中文 浓淡 斜字体 划掉 x+y \u{fffc}.", total[2].text[0..total[2].len]);
    try std.testing.expectEqual(@as(usize, 1), total[2].inline_count);
    const span = total[2].spans[0];
    try std.testing.expectEqualStrings("浓淡", total[2].text[span.start..span.end]);
    try std.testing.expectEqual(@as(u8, @bitCast(Face{ .bold = true })), span.face);
    try expectBytes(total[3].text[0..total[3].len], "3. [x] 完成");
    try std.testing.expectEqual(@as(u8, 2), total[4].list_depth);
    try std.testing.expectEqual(@as(u8, 1), total[5].quote_depth);
    try std.testing.expectEqualStrings("A < B\n\nSECOND", total[5].text[0..total[5].len]);
    try expectBytes(total[6].text[0..total[6].len], "![](https://example.invalid/a.png)");
    try expectBytes(total[7].text[0..total[7].len], "<script>不会执行</script>");
    const tbl = total[8].table orelse return error.ExpectedTable;
    try std.testing.expectEqual(@as(usize, 2), tbl.row_count);
    try std.testing.expectEqual(@as(usize, 2), tbl.col_count);
    try std.testing.expect(tbl.has_header);
    try std.testing.expectEqualStrings("X", tbl.cells[0].text[0..tbl.cells[0].len]);
    try std.testing.expectEqualStrings("Y", tbl.cells[1].text[0..tbl.cells[1].len]);
    try std.testing.expectEqualStrings("1", tbl.cells[2].text[0..tbl.cells[2].len]);
    try std.testing.expectEqualStrings("2", tbl.cells[3].text[0..tbl.cells[3].len]);
}

test "native PDF cancellation during drawing never exposes a partial result" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const CancelAfter = struct {
        progress: usize = 0,
        accepted_bytes: usize = 0,
        fn stop(context: *anyopaque) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.progress += 1;
            return self.progress >= 35;
        }
        fn accept(context: *anyopaque, _: [*]const u8, count: usize) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.accepted_bytes += count;
            return true;
        }
    };
    const para = "A long 中文 paragraph and another sentence.\n\n";
    const source: [200 * para.len]u8 = @bitCast(@as([200][para.len]u8, @splat(para.*)));
    var plan = try Plan.init(a, "Long content", &source, .{});
    defer plan.deinit();
    var capture: CancelAfter = .{};
    var out: NativeOutput = .{ .pages = 0 };
    const status = zw_notes_pdf_write(plan.blocks.ptr, plan.blocks.len, .a4, 200, &capture, CancelAfter.accept, CancelAfter.stop, &out);
    try std.testing.expectEqual(NativeResult.cancelled, status);
    try std.testing.expect(capture.progress >= 35 and capture.accepted_bytes > 0);
    try std.testing.expectEqual(@as(usize, 0), out.pages);
}
