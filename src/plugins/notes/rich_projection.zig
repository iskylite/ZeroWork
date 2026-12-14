//! Native Note paint geometry. The parser provides UTF-8 source ranges. A
//! projection may change what is painted, never the editable document bytes.
const std = @import("std");
const ui = @import("ui");
const markdown = @import("markdown_document.zig");
const code_highlight = @import("code_highlight.zig");

pub const Options = ui.widgets.MarkdownOptions;
pub const LiveLine = ui.widgets.markdown.LiveLine;
const Edit = std.meta.Elem(@FieldType(LiveLine, "edits"));
const TextSpan = ui.types.TextSpan;

pub const Range = struct {
    start: usize,
    end: usize,
};

pub const MarkKind = enum {
    emphasis,
    strong,
    strikethrough,
    link,
    inline_code,
    code_body,
    syntax,
    quote_text,
    completed_task,
};

pub const Mark = struct { range: Range, kind: MarkKind };
pub const Replacement = struct { range: Range, visible: []const u8 = "" };
pub const Font = struct { size: f32, weight: u16 = 400 };

const Event = struct {
    byte: u32,
    kind: MarkKind,
    opening: bool,

    fn before(_: void, lhs: Event, rhs: Event) bool {
        return lhs.byte < rhs.byte;
    }
};

const plain: TextSpan = .{ .start = 0, .end = 0 };
const max_line_ops = 4096;
const MarkCount = [@typeInfo(MarkKind).@"enum".field_names.len]usize;

/// Lower half-open range endpoints must be Unicode scalar boundaries; geometry
/// on the native editor side applies the stricter grapheme cursor boundaries.
fn validRange(source: []const u8, range: Range) bool {
    return range.start <= range.end and range.end <= source.len and
        sourceByteAt(source, range.start) & 0xc0 != 0x80 and
        sourceByteAt(source, range.end) & 0xc0 != 0x80;
}

fn sourceByteAt(source: []const u8, byte: usize) u8 {
    return if (byte < source.len) source[byte] else 0;
}

fn bySource(_: void, lhs: Replacement, rhs: Replacement) bool {
    return lhs.range.start < rhs.range.start;
}

/// Inputs are UTF-8 offsets relative to a single physical line. Callers may
/// pass nested or overlapping marks; this converts those interval styles to
/// disjoint, ordered display spans because paint, wrap and caret use them all.
/// Replace ranges are nonoverlapping, possibly adjacent; equal-length paint
/// substitutes still record an edit so a synthetic glyph has no fake source.
pub fn build(
    a: std.mem.Allocator,
    source: []const u8,
    options: Options,
    font: Font,
    marks: []const Mark,
    replacements: []const Replacement,
) !LiveLine {
    if (marks.len > max_line_ops or replacements.len > max_line_ops or source.len > std.math.maxInt(u32)) return error.ProjectionLimit;
    const ordered = try a.dupe(Replacement, replacements);
    defer a.free(ordered);
    std.mem.sort(Replacement, ordered, {}, bySource);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var edits: std.ArrayList(Edit) = .empty;
    defer edits.deinit(a);
    var previous: usize = 0;
    for (ordered) |item| {
        if (item.range.start < previous or item.range.start == item.range.end or !validRange(source, item.range) or
            !std.unicode.utf8ValidateSlice(item.visible)) return error.InvalidProjectionRange;
        try output.appendSlice(a, source[previous..item.range.start]);
        const displayed = output.items.len;
        try output.appendSlice(a, item.visible);
        if (output.items.len > std.math.maxInt(u32)) return error.ProjectionLimit;
        try edits.append(a, .{
            .source_start = item.range.start,
            .source_end = item.range.end,
            .display_start = displayed,
            .display_end = output.items.len,
        });
        previous = item.range.end;
    }
    try output.appendSlice(a, source[previous..]);
    if (output.items.len > std.math.maxInt(u32)) return error.ProjectionLimit;
    const unstyled: LiveLine = .{
        .text = output.items,
        .spans = &.{},
        .edits = edits.items,
        .font_size = font.size,
        .font_weight = font.weight,
    };

    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(a);
    try events.ensureTotalCapacity(a, marks.len * 2);
    for (marks) |mark| {
        if (!validRange(source, mark.range)) return error.InvalidProjectionRange;
        const lo: u32 = @intCast(unstyled.sourceToDisplay(mark.range.start));
        const hi: u32 = @intCast(unstyled.sourceToDisplay(mark.range.end));
        if (lo >= hi) continue;
        events.appendAssumeCapacity(.{ .byte = lo, .kind = mark.kind, .opening = true });
        events.appendAssumeCapacity(.{ .byte = hi, .kind = mark.kind, .opening = false });
    }
    std.mem.sort(Event, events.items, {}, Event.before);

    var spans: std.ArrayList(TextSpan) = .empty;
    defer spans.deinit(a);
    var active: MarkCount = @splat(0);
    var lo: u32 = 0;
    var i: usize = 0;
    while (i < events.items.len) {
        const hi = events.items[i].byte;
        if (hi > lo) try appendSpan(a, &spans, lo, hi, attributes(options, active));
        // Apply all closes before opens at the same offset; grouping keeps
        // ordering independent of sort stability or a caller's node order.
        var end = i;
        while (end < events.items.len and events.items[end].byte == hi) : (end += 1) {
            const event = events.items[end];
            if (!event.opening) active[@backingInt(event.kind)] -= 1;
        }
        for (events.items[i..end]) |event| if (event.opening) {
            active[@backingInt(event.kind)] += 1;
        };
        i = end;
        lo = hi;
    }

    var result = unstyled;
    result.text = try output.toOwnedSlice(a);
    errdefer a.free(result.text);
    result.edits = try edits.toOwnedSlice(a);
    errdefer a.free(result.edits);
    result.spans = try spans.toOwnedSlice(a);
    return result;
}

fn appendSpan(a: std.mem.Allocator, spans: *std.ArrayList(TextSpan), lo: u32, hi: u32, style: TextSpan) !void {
    if (std.meta.eql(style, plain)) return;
    if (spans.items.len > 0 and style.bg_color == null) {
        const last = &spans.items[spans.items.len - 1];
        var previous = last.*;
        previous.start = 0;
        previous.end = 0;
        if (last.end == lo and std.meta.eql(previous, style)) {
            last.end = hi;
            return;
        }
    }
    var placed = style;
    placed.start = lo;
    placed.end = hi;
    try spans.append(a, placed);
}

fn attributes(options: Options, marks: MarkCount) TextSpan {
    var style = plain;
    const inline_code = marks[@backingInt(MarkKind.inline_code)] != 0;
    const code_body = marks[@backingInt(MarkKind.code_body)] != 0;
    const link = marks[@backingInt(MarkKind.link)] != 0;
    const completed_task = marks[@backingInt(MarkKind.completed_task)] != 0;
    const quote_text = marks[@backingInt(MarkKind.quote_text)] != 0;
    style.use_italic_font = marks[@backingInt(MarkKind.emphasis)] != 0;
    style.strikethrough = marks[@backingInt(MarkKind.strikethrough)] != 0 or completed_task;
    style.font_weight = if (marks[@backingInt(MarkKind.strong)] != 0) 700 else null;
    style.underline = link;
    style.use_monospace_font = inline_code or code_body;
    style.color = if (marks[@backingInt(MarkKind.syntax)] != 0)
        options.text_color.withAlpha(90)
    else if (completed_task)
        options.text_color.withAlpha(130)
    else if (inline_code or code_body)
        options.code_color
    else if (link)
        options.link_color
    else if (quote_text)
        options.text_color.withAlpha(185)
    else
        null;
    if (inline_code) {
        style.bg_color = options.code_bg;
        style.inline_box_padding_left = 5;
        style.inline_box_padding_right = 5;
        style.inline_box_inset_top = 1;
        style.inline_box_inset_bottom = 1;
        style.inline_box_corner_radius = 4;
    }
    return style;
}

/// Apply color only to existing monospaced ranges. This cannot replace text,
/// change source offsets, add inline padding or alter font metrics.
pub fn inkCode(a: std.mem.Allocator, line: *LiveLine, code_start: usize, tokens: []const code_highlight.Token, palette: code_highlight.Palette) !void {
    if (tokens.len == 0 or line.spans.len == 0) return;
    var spans: std.ArrayList(TextSpan) = .empty;
    errdefer spans.deinit(a);
    try spans.ensureTotalCapacity(a, line.spans.len + tokens.len * 2);
    var token_cursor: usize = 0;
    for (line.spans) |base| {
        if (!base.use_monospace_font) {
            try spans.append(a, base);
            continue;
        }
        var at: usize = base.start;
        while (at < base.end and token_cursor < tokens.len) {
            const token = tokens[token_cursor];
            const start = line.sourceToDisplay(code_start + token.start);
            const end = line.sourceToDisplay(code_start + token.end);
            if (!validRange(line.text, .{ .start = start, .end = end })) return error.InvalidProjectionRange;
            if (end <= at) {
                token_cursor += 1;
                continue;
            }
            if (start >= base.end) break;
            if (start > at) {
                var plain_span = base;
                plain_span.start = @intCast(at);
                plain_span.end = @intCast(start);
                try spans.append(a, plain_span);
                at = start;
            }
            const end_here = @min(end, base.end);
            if (end_here > at) {
                var ink = base;
                ink.start = @intCast(at);
                ink.end = @intCast(end_here);
                ink.color = ui.Color.hex(palette[@backingInt(token.kind)]);
                try spans.append(a, ink);
                at = end_here;
            }
            if (end_here == end) token_cursor += 1;
        }
        if (at < base.end) {
            var trailing = base;
            trailing.start = @intCast(at);
            try spans.append(a, trailing);
        }
    }
    const changed = try spans.toOwnedSlice(a);
    a.free(line.spans);
    line.spans = changed;
}

pub fn deinit(line: LiveLine, a: std.mem.Allocator) void {
    a.free(line.spans);
    a.free(line.edits);
    a.free(line.text);
}

pub const Interaction = struct {
    source_mode: bool = false,
    reading_mode: bool = false,
    /// A physical line containing marked input must use native composition
    /// geometry without hiding any source characters.
    composing: ?Range = null,
    caret: ?usize = null,
    anchor: ?usize = null,
};

/// A presentation-local cache, owned by exactly one mounted document/session.
/// The viewport never receives a stale AST for new bytes. Small documents parse
/// on the frame budget, while at most one worker owns a large source snapshot.
/// Call only on the UI thread (workers never touch nodes or editor state).
pub const SyntaxCache = struct {
    tree: ?markdown.Parsed = null,
    tree_revision: ?u64 = null,
    fallback_revision: ?u64 = null,
    job: ?*ParseJob = null,

    pub const Update = enum { unchanged, changed, pending };
    const synchronous_bytes = 32 * 1024;
    const synchronous_work = 192 * 1024;

    pub fn get(self: *const SyntaxCache, revision: u64) ?*const markdown.Parsed {
        if (self.tree_revision != revision) return null;
        return if (self.tree) |*tree| tree else null;
    }

    /// Suspension retains just the last completed tree for reuse on reopening.
    /// Host stops polling while hidden; pending source can be submitted again.
    pub fn pause(self: *SyntaxCache) void {
        if (self.job) |job| job.cancel.store(true, .release);
    }

    pub fn deinit(self: *SyntaxCache) void {
        self.pause();
        if (self.job) |job| job.destroy();
        if (self.tree) |*tree| tree.deinit();
        self.* = .{};
    }

    pub fn synchronize(self: *SyntaxCache, a: std.mem.Allocator, revision: u64, source: []const u8) !Update {
        if (self.job) |job| {
            if (job.revision != revision) job.cancel.store(true, .release);
            if (!job.done.load(.acquire)) return .pending;
            self.job = null;
            defer job.destroy();
            if (job.revision == revision and !job.cancel.load(.acquire)) {
                const result = job.result catch {
                    self.fallback_revision = revision;
                    return .changed;
                };
                job.result = error.MarkdownCancelled; // Tree ownership moves to self.
                self.publish(revision, result);
                return .changed;
            }
        }
        if (self.tree_revision == revision or self.fallback_revision == revision) return .unchanged;

        // Never allocate a snapshot for a document already over our budget.
        if (source.len > (markdown.Limits{}).max_bytes) {
            self.fallback_revision = revision;
            return .changed;
        }
        if (source.len <= synchronous_bytes) sync: {
            const parsed = markdown.parse(a, source, .{ .max_scan_steps = synchronous_work }) catch |err| {
                if (err == error.MarkdownWorkLimit) break :sync;
                if (err == error.OutOfMemory) return err;
                self.fallback_revision = revision;
                return .changed;
            };
            self.publish(revision, parsed);
            return .changed;
        }

        self.job = try ParseJob.start(revision, source);
        return .pending;
    }

    fn publish(self: *SyntaxCache, revision: u64, tree: markdown.Parsed) void {
        if (self.tree) |*old| old.deinit();
        self.tree = tree;
        self.tree_revision = revision;
        self.fallback_revision = null;
    }
};

const ParseJob = struct {
    revision: u64,
    source: []u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!markdown.Parsed = error.MarkdownCancelled,
    thread: std.Thread = undefined,

    const a = std.heap.page_allocator;
    fn start(revision: u64, source: []const u8) !*ParseJob {
        const self = try a.create(ParseJob);
        errdefer a.destroy(self);
        self.* = .{ .revision = revision, .source = try a.dupe(u8, source) };
        errdefer a.free(self.source);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn run(self: *ParseJob) void {
        self.result = markdown.parse(a, self.source, .{ .cancel = &self.cancel });
        self.done.store(true, .release);
    }

    fn destroy(self: *ParseJob) void {
        self.thread.join();
        if (self.result) |tree| {
            var owned = tree;
            owned.deinit();
        } else |_| {}
        a.free(self.source);
        a.destroy(self);
    }
};

fn overlaps(a: Range, b: Range) bool {
    // Empty range denotes a caret, not an empty geometric area.
    if (a.start == a.end) return a.start >= b.start and a.start <= b.end;
    if (b.start == b.end) return b.start >= a.start and b.start <= a.end;
    return a.start < b.end and b.start < a.end;
}

fn localize(range: anytype, line: Range) ?Range {
    const lo = @max(range.start, line.start);
    const hi = @min(range.end, line.end);
    if (lo >= hi) return null;
    return .{ .start = lo - line.start, .end = hi - line.start };
}

fn revealed(range: anytype, interaction: Interaction) bool {
    if (interaction.reading_mode) return false;
    // A fully typed construct should immediately look formatted at its end.
    // Reveal delimiters when moving into them, or selecting part of them;
    // a selection of the whole construct need not alter its visual layout.
    if (interaction.caret) |caret| {
        if (caret > range.start and caret < range.end) return true;
        if (interaction.anchor) |anchor| {
            if (anchor > range.start and anchor < range.end) return true;
        }
    }
    return false;
}

fn markSyntax(
    a: std.mem.Allocator,
    marks: *std.ArrayList(Mark),
    replacements: *std.ArrayList(Replacement),
    extent: Range,
    span: markdown.Range,
    reveal: bool,
) !void {
    const range = localize(span, extent) orelse return;
    if (reveal) {
        try marks.append(a, .{ .range = range, .kind = .syntax });
    } else {
        try replacements.append(a, .{ .range = range });
    }
}

fn markDelimiters(a: std.mem.Allocator, marks: *std.ArrayList(Mark), replacements: *std.ArrayList(Replacement), extent: Range, node: markdown.Node, interaction: Interaction) !void {
    const open = node.syntax.opening;
    const close = node.syntax.closing;
    const reveal = (if (open) |span| revealed(span, interaction) else false) or (if (close) |span| revealed(span, interaction) else false);
    if (open) |span| try markSyntax(a, marks, replacements, extent, span, reveal);
    if (close) |span| try markSyntax(a, marks, replacements, extent, span, reveal);
}

/// A native widget acts on these UTF-8 payloads after checking that the
/// active note revision is still the revision of the syntax tree. This does
/// not itself authorize navigation, a filesystem read or a mutation.
pub const Hit = union(enum) {
    task: TaskGlyph,
    link: LinkTarget,
};

pub const TaskGlyph = struct { marker: markdown.Range, glyph_source: markdown.Range, checked: bool };

/// Independent task paragraphs are a Note extension. Only verified prose
/// lines get this presentation; code and link syntax stay literal.
fn standaloneTask(raw: []const u8, absolute: usize) ?TaskGlyph {
    const trimmed = std.mem.trimStart(u8, raw, " \t");
    if (trimmed.len == 0 or trimmed[0] != '[') return null;
    const marker = ui.widgets.markdown.taskPrefix(trimmed, true) orelse return null;
    const start = absolute + raw.len - trimmed.len;
    const range: markdown.Range = .{ .start = start, .end = start + marker.end };
    return .{ .marker = range, .glyph_source = range, .checked = marker.checked };
}

pub const LinkTarget = struct {
    destination: markdown.Range,
    prefix: markdown.LinkPrefix,
    label: ?markdown.Range = null,

    /// User gestures may open ordinary web and email URLs. Markdown parsing
    /// is not an authority to run native handlers or to read local resources.
    pub fn externalUrl(self: LinkTarget, a: std.mem.Allocator, source: []const u8) !?[]u8 {
        if (self.destination.end > source.len or self.destination.end < self.destination.start) return null;
        const raw = self.destination.text(source);
        if (raw.len == 0 or raw.len > 4096) return null;
        for (raw) |c| if (c < 0x21 or c == 0x7f or c == '\\' or c == '<' or c == '>') return null;
        const prefix: []const u8 = switch (self.prefix) {
            .none => "",
            .http => "http://",
            .mailto => "mailto:",
        };
        const url = try std.mem.concat(a, u8, &.{ prefix, raw });
        errdefer a.free(url);
        const target = std.Uri.parse(url) catch {
            a.free(url);
            return null;
        };
        if (std.ascii.eqlIgnoreCase(target.scheme, "http") or std.ascii.eqlIgnoreCase(target.scheme, "https")) {
            if (target.host != null and target.user == null and target.password == null) return url;
        } else if (std.ascii.eqlIgnoreCase(target.scheme, "mailto")) {
            if (std.mem.indexOfScalar(u8, url["mailto:".len..], '@') != null) return url;
        }
        a.free(url);
        return null;
    }
};

fn contains(range: markdown.Range, byte: usize) bool {
    return byte >= range.start and byte < range.end;
}

pub fn quoteDepth(parsed: *const markdown.Parsed, block: ?usize) usize {
    var depth: usize = 0;
    var ancestor = block;
    while (ancestor) |index| {
        const node = parsed.nodes[index];
        if (node.kind == .block_quote) depth += 1;
        ancestor = node.parent;
    }
    return depth;
}

pub fn listDepth(parsed: *const markdown.Parsed, block: ?usize) usize {
    var depth: usize = 0;
    var ancestor = block;
    while (ancestor) |index| {
        const node = parsed.nodes[index];
        if (node.kind == .list_item) depth += 1;
        ancestor = node.parent;
    }
    return depth;
}

fn itemForLine(parsed: *const markdown.Parsed, block: ?usize, extent: Range) ?markdown.Node {
    var ancestor = block;
    while (ancestor) |index| {
        const node = parsed.nodes[index];
        if (node.kind == .list_item) {
            if (node.syntax.opening) |opening| if (opening.start >= extent.start and opening.start < extent.end) return node;
        }
        ancestor = node.parent;
    }
    return null;
}

pub fn hitAt(parsed: *const markdown.Parsed, source: []const u8, byte: usize) ?Hit {
    const index = parsed.lineAt(byte) orelse return null;
    const line = parsed.lines[index];
    if (itemForLine(parsed, line.block, .{ .start = line.content.start, .end = line.content.end })) |item| {
        if (item.task_marker) |marker| {
            const opening = item.syntax.opening.?;
            // A collapsed marker glyph maps back to the start of its opening
            // range, so either the raw task marker or the synthetic hit is valid.
            const span: markdown.Range = .{ .start = opening.start, .end = marker.end };
            if (contains(span, byte)) return .{ .task = .{ .marker = marker, .glyph_source = span, .checked = item.task_checked } };
        }
    }
    if (line.role == .normal and line.visible.end <= source.len) {
        if (line.block) |block| if (parsed.nodes[block].kind == .paragraph) {
            if (standaloneTask(line.visible.text(source), line.visible.start)) |task| {
                if (contains(task.glyph_source, byte)) return .{ .task = task };
            }
        };
    }
    var inline_nodes = parsed.inlinesForLine(index);
    while (inline_nodes.next()) |inline_index| {
        const inline_node = parsed.nodes[inline_index];
        switch (inline_node.kind) {
            .link, .reference_link => {
                if (contains(inline_node.content, byte)) {
                    if (parsed.linkDestination(inline_index)) |destination| return .{ .link = .{ .destination = destination, .prefix = inline_node.link_prefix, .label = inline_node.content } };
                }
            },
            else => {},
        }
    }
    return null;
}

fn projectListMarker(a: std.mem.Allocator, parsed: *const markdown.Parsed, item: markdown.Node, extent: Range, raw: []const u8, interaction: Interaction, marks: *std.ArrayList(Mark), replacements: *std.ArrayList(Replacement)) !void {
    const opening = item.syntax.opening.?;
    if (item.task_marker) |marker| {
        const span: markdown.Range = .{ .start = opening.start, .end = marker.end };
        if (revealed(span, interaction)) {
            try markSyntax(a, marks, replacements, extent, span, true);
        } else if (localize(span, extent)) |range| {
            try replacements.append(a, .{ .range = range, .visible = if (item.task_checked) "☑" else "☐" });
        }
        if (item.task_checked) {
            if (localize(.{ .start = marker.end, .end = extent.end }, extent)) |rest| {
                try marks.append(a, .{ .range = rest, .kind = .completed_task });
            }
        }
        return;
    }
    if (parsed.nodes[item.parent.?].kind == .bullet_list and !revealed(opening, interaction)) {
        if (localize(opening, extent)) |range| {
            // A lone '*' can become strong/emphasis, '-' a separator, and
            // '+' ordinary text. Keep the typed prefix until the following
            // whitespace commits the list, not a transient bullet glyph.
            if (interaction.caret == opening.end and opening.end == item.range.end and
                std.mem.findScalar(u8, "*-+", raw[range.end - 1]) != null) return;
            try replacements.append(a, .{ .range = range, .visible = "• " });
        }
    }
}

pub const TableRow = struct {
    table: usize,
    source: markdown.Range,
    header: bool,
    first_cell: ?usize,

    pub fn cells(self: TableRow, parsed: *const markdown.Parsed) CellIterator {
        return .{ .parsed = parsed, .next_id = self.first_cell };
    }
};

pub const CellIterator = struct {
    parsed: *const markdown.Parsed,
    next_id: ?usize,

    pub fn next(self: *CellIterator) ?markdown.Node {
        const id = self.next_id orelse return null;
        const value = self.parsed.nodes[id];
        self.next_id = value.next_sibling;
        return value;
    }
};

/// Delimiter lines affect alignment/syntax but are not visual table rows.
/// Returns source cell ranges, including missing padded cells as empty ranges
/// at the end of the line; no extra text is injected into the source.
pub fn tableRow(parsed: *const markdown.Parsed, index: usize) ?TableRow {
    if (index >= parsed.lines.len) return null;
    const line = parsed.lines[index];
    const id = line.block orelse return null;
    const row = parsed.nodes[id];
    if (row.kind != .table_row) return null;
    return .{ .table = row.parent.?, .source = row.range, .header = row.header, .first_cell = row.first_child };
}

pub const Column = struct { left: f32, width: f32 };
pub const min_column_width: f32 = 76;
pub const cell_padding_x: f32 = 10;

/// Keep short columns at intrinsic width. Cap the widest columns at a
/// common waterline, leaving surplus to the cells that need it. If even
/// minimum touch widths do not fit, retain the native table-local pan.
pub fn layoutColumns(a: std.mem.Allocator, available: f32, measured: []const f32) ![]Column {
    return layoutColumnsWithFloors(a, available, measured, null);
}

pub fn layoutColumnsWithFloors(a: std.mem.Allocator, available: f32, measured: []const f32, floors: ?[]const f32) ![]Column {
    if (!std.math.isFinite(available) or available < 0 or measured.len > (markdown.Limits{}).max_table_columns) return error.InvalidTableGeometry;
    if (floors) |values| if (values.len != measured.len) return error.InvalidTableGeometry;
    if (measured.len == 0) return &.{};
    const result = try a.alloc(Column, measured.len);
    errdefer a.free(result);
    var minimum: [(markdown.Limits{}).max_table_columns]f32 = undefined;
    var natural: f32 = 0;
    for (result, measured, 0..) |*column, width, i| {
        const floor = if (floors) |values| values[i] else 0;
        if (!std.math.isFinite(width) or width < 0 or !std.math.isFinite(floor) or floor < 0) return error.InvalidTableGeometry;
        minimum[i] = @max(min_column_width, floor + 2 * cell_padding_x);
        column.width = @max(minimum[i], width + 2 * cell_padding_x);
        natural += column.width;
    }
    // A shared cap keeps small labels whole before taking room from
    // the text-heavy columns. Bounds converge below a device pixel.
    var limit = natural;
    if (natural > available) {
        var low: f32 = min_column_width;
        var high = natural;
        while (high - low > 0.01) {
            const mid = (high + low) * 0.5;
            if (mid <= low or mid >= high) break;
            var occupied: f32 = 0;
            for (result, 0..) |column, i| occupied += std.math.clamp(mid, minimum[i], column.width);
            if (occupied > available) high = mid else low = mid;
        }
        limit = low;
    }
    const scale = @max(1, available / natural);
    var left: f32 = 0;
    for (result, 0..) |*column, i| {
        column.left = left;
        column.width = std.math.clamp(limit, minimum[i], column.width) * scale;
        left += column.width;
    }
    return result;
}

pub fn columnAt(columns: []const Column, horizontal_offset: f32, viewport_x: f32) ?usize {
    if (!std.math.isFinite(horizontal_offset) or !std.math.isFinite(viewport_x) or horizontal_offset < 0 or viewport_x < 0) return null;
    const content_x = horizontal_offset + viewport_x;
    var lo: usize = 0;
    var hi = columns.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const column = columns[mid];
        if (content_x < column.left) {
            hi = mid;
        } else if (content_x >= column.left + column.width) {
            lo = mid + 1;
        } else return mid;
    }
    return null;
}

/// Cheap negative proof before asking the block parser about a key. A table
/// needs a delimiter immediately after its header, or prior to its body with
/// no intervening physical blank line. A body row need not contain a pipe.
/// Prefixes and open fences/comments are intentionally *not* inferred here.
/// Exceeding the local byte budget is ambiguous, never a negative result.
pub fn mayNeedTableKey(source: []const u8, caret: usize) bool {
    if (caret > source.len) return false;
    const budget = 16 * 1024;
    const earliest = caret -| budget;
    var latest = @min(source.len, caret +| budget);
    const start = if (std.mem.lastIndexOfAny(u8, source[earliest..caret], "\r\n")) |edge|
        earliest + edge + 1
    else if (earliest != 0) return true else 0;
    const end = if (std.mem.indexOfAny(u8, source[caret..latest], "\r\n")) |edge|
        caret + edge
    else if (latest != source.len) return true else source.len;
    if (std.mem.trim(u8, source[start..end], " \t").len == 0) return false;
    const next = afterLineEnding(source, end);
    if (next < source.len) {
        // Charge both source directions against the bound.
        latest = @min(source.len, next +| (budget -| (end - start)));
        const next_end = if (std.mem.indexOfAny(u8, source[next..latest], "\r\n")) |edge|
            next + edge
        else if (latest != source.len) return true else source.len;
        if (possibleTableDelimiter(source[next..next_end])) return true;
    }

    var prior = start;
    while (prior > earliest) {
        var line_end = prior - 1;
        if (source[line_end] == '\n' and line_end > earliest and source[line_end - 1] == '\r') line_end -= 1;
        const preceding = if (std.mem.lastIndexOfAny(u8, source[earliest..line_end], "\r\n")) |edge|
            earliest + edge + 1
        else if (earliest != 0) return true else 0;
        const line = source[preceding..line_end];
        if (std.mem.trim(u8, line, " \t").len == 0) return false;
        if (possibleTableDelimiter(line)) return true;
        prior = preceding;
    }
    return prior != 0;
}

fn afterLineEnding(source: []const u8, offset: usize) usize {
    if (offset == source.len) return offset;
    if (source[offset] == '\r' and offset + 1 < source.len and source[offset + 1] == '\n') return offset + 2;
    return offset + 1;
}

fn possibleTableDelimiter(physical_line: []const u8) bool {
    return std.mem.indexOfScalar(u8, physical_line, '-') != null and
        std.mem.indexOfNone(u8, physical_line, "|:- \t>") == null;
}

test "notes table keyboard candidate and current block structure match parsed tables" {
    const a = std.testing.allocator;
    const examples = [_][]const u8{
        "先前\n\n| 标题 | H |\n| --- | :-: |\n| \\| 中文 | B |\n只有文字\n\n退出",
        "> | 甲 | 乙 |\r\n> | :-- | --: |\r\n> | 中文 | 行内 |\r\n> 没有管线\r\n>\r\n\r\n后续",
        "- 项目\n\n  | A | B |\n  | --- | --- |\n  | C |   |\n  | D | E |\n  | F | G |\n  单元格只有文字\n\n- 同级项目\n\n退出",
        "| 甲 | 乙 |\r| --- | --- |\r| 丙 | 丁 |\r| 戊 | 己 |\r\r后续",
        "```text\n\n| 代码 | B |\n| --- | --- |\n| 并非表格 | d |\n",
        "<!--\n\n| 注释 | B |\n| --- | --- |\n| 并非表格 | d |\n-->\n",
        "$$\n\n| 公式原文 | B |\n| --- | --- |\n| 并非表格 | d |\n$$\n",
        "前文\n| 看似表头 | B |\n| --- | --- |\n| 仍是普通段落 | d |\n",
    };
    for (examples) |source| {
        var full = try markdown.parse(a, source, .{});
        defer full.deinit();
        for (full.lines, 0..) |line, line_index| {
            const caret = line.content.start;
            const expected = tableRow(&full, line_index);
            if (expected != null) try std.testing.expect(mayNeedTableKey(source, caret));
            if (!mayNeedTableKey(source, caret)) continue;
            var actual = try markdown.tableKeyStructure(a, source, caret);
            defer actual.deinit();
            if (expected == null) {
                try std.testing.expect(tableRow(&actual, line_index) == null);
                continue;
            }
            const row = tableRow(&actual, line_index) orelse return error.TestExpectedEqual;
            try std.testing.expectEqualDeep(expected.?.source, row.source);
            try std.testing.expectEqual(expected.?.header, row.header);
            var original_cells = expected.?.cells(&full);
            var current_cells = row.cells(&actual);
            while (original_cells.next()) |cell| {
                const verified = current_cells.next() orelse return error.TestExpectedEqual;
                try std.testing.expectEqualDeep(cell.content, verified.content);
                try std.testing.expectEqual(cell.alignment, verified.alignment);
                for ([_]usize{ cell.content.start, cell.content.end }) |offset| {
                    for ([_]bool{ false, true }) |backwards|
                        try std.testing.expectEqualDeep(
                            adjacentTableCell(&full, offset, backwards),
                            adjacentTableCell(&actual, offset, backwards),
                        );
                    const first = try appendTableRow(a, &full, source, offset);
                    defer if (first) |command| command.deinit(a);
                    const second = try appendTableRow(a, &actual, source, offset);
                    defer if (second) |command| command.deinit(a);
                    try std.testing.expectEqualDeep(first, second);
                }
            }
            try std.testing.expect(current_cells.next() == null);
        }
    }
    try std.testing.expect(!mayNeedTableKey("x\r\n\r\n普通正文\r\n", 6));
    try std.testing.expect(!mayNeedTableKey("a\nb\n", 2));
    // A long prior row is uncertainty, not a proof that a table cannot exist.
    const wide: [20 * 1024]u8 = @splat('p');
    const long = try std.mem.concat(a, u8, &.{ "| A | B |\n| --- | --- |\n", &wide, "\ncell only" });
    defer a.free(long);
    try std.testing.expect(mayNeedTableKey(long, long.len));
}

/// Table Tab traversal is independent of physical text wrapping, delimiters,
/// and column clipping. It selects only the next source cell in this table.
pub fn adjacentTableCell(parsed: *const markdown.Parsed, source_offset: usize, backwards: bool) ?markdown.Range {
    const line_index = parsed.lineAt(source_offset) orelse return null;
    const row = tableRow(parsed, line_index) orelse return null;
    var iterator = row.cells(parsed);
    var previous: ?markdown.Range = null;
    var matched = false;
    while (iterator.next()) |cell| {
        if (matched) return cell.content;
        if (source_offset <= cell.content.end) {
            if (backwards) {
                if (previous) |range| return range;
                break;
            }
            matched = true;
        }
        previous = cell.content;
    }
    if (backwards and previous != null and parsed.lineAt(previous.?.start) == line_index) return previous;

    var index = line_index;
    while (true) {
        if (backwards) {
            if (index == 0) return null;
            index -= 1;
        } else {
            index += 1;
            if (index >= parsed.lines.len) return null;
        }
        if (parsed.lines[index].role == .table_delimiter and parsed.lines[index].block == row.table) continue;
        const next = tableRow(parsed, index) orelse return null;
        if (next.table != row.table) return null;
        var neighbors = next.cells(parsed);
        var target = (neighbors.next() orelse return null).content;
        if (backwards) while (neighbors.next()) |cell| {
            target = cell.content;
        };
        return target;
    }
}

pub fn codeAncestor(parsed: *const markdown.Parsed, offset: usize) ?usize {
    var parent = parsed.blockAt(offset);
    while (parent) |index| {
        const node = parsed.nodes[index];
        if (node.kind == .fenced_code or node.kind == .indented_code) return index;
        parent = node.parent;
    }
    return null;
}

pub fn copyCodeBlock(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, index: usize) ![]u8 {
    const fenced = parsed.nodes[index].kind == .fenced_code;
    const extent = parsed.nodes[index].range;
    var copied: std.ArrayList(u8) = .empty;
    defer copied.deinit(a);
    var pending_eol: []const u8 = "";
    const first = parsed.lineAt(extent.start) orelse return a.dupe(u8, "");
    for (parsed.lines[first..]) |line| {
        if (line.raw.start >= extent.end) break;
        if (if (fenced) line.role != .fence_body else line.block != index) continue;
        try copied.appendSlice(a, pending_eol);
        try copied.appendSlice(a, line.visible.text(source));
        pending_eol = source[line.content.end..line.raw.end];
    }
    return copied.toOwnedSlice(a);
}

pub const BlockMove = struct {
    text: []u8,
    cut: markdown.Range,
    block: markdown.Range,
    moved_at: usize,
    inserted_at: usize,
    inserted_len: usize,

    /// Keep the grapheme within its original byte segment regardless of
    /// movement order. Offsets in the relocated blank separator map to its
    /// former boundary, not to an unrelated character in the new text.
    pub fn remap(self: BlockMove, from: usize) usize {
        if (from >= self.block.start and from <= self.block.end) return self.moved_at + from - self.block.start;
        const retained = if (from >= self.cut.end) from - self.cut.len() else @min(from, self.cut.start);
        return retained + if (retained >= self.inserted_at) self.inserted_len else 0;
    }
};

/// Move the exact source bytes of a top-level semantic block. Only its
/// adjacent separator travels with it: never reserialize the whole Markdown
/// tree, normalize CRLF, or trim blank lines from unrelated blocks. A single
/// structural line break may need an extra blank line at the new boundary
/// (e.g. dragging a heading away from two otherwise adjacent paragraphs).
pub fn moveBlock(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, moving: usize, target: usize) !?BlockMove {
    if (parsed.nodes.len == 0 or moving == target or target > source.len) return null;
    var previous: ?markdown.Range = null;
    var from: ?markdown.Range = null;
    var from_prev: ?markdown.Range = null;
    var from_next: ?markdown.Range = null;
    var to: ?markdown.Range = null;
    var last: ?markdown.Range = null;
    var node = parsed.nodes[0].first_child;
    while (node) |index| : (node = parsed.nodes[index].next_sibling) {
        var range = parsed.nodes[index].range;
        if (range.end > source.len or range.start >= range.end) return error.InvalidProjectionRange;
        range.end -= range.len() - std.mem.trimEnd(u8, range.text(source), "\r\n").len;
        if (range.start >= range.end or (previous != null and previous.?.end > range.start)) return error.InvalidProjectionRange;
        if (from != null and from_next == null and previous != null and previous.?.start == from.?.start) from_next = range;
        if (range.start == moving) {
            from = range;
            from_prev = previous;
        }
        if (range.start == target) to = range;
        last = range;
        previous = range;
    }
    const block = from orelse return null;
    const append = target == source.len;
    if (append and from_next == null) return null;
    const before = if (append) last.?.end else (to orelse return null).start;
    if (from_next != null and !append and before == from_next.?.start) return null;
    const cut: markdown.Range = if (from_next) |next|
        .{ .start = block.start, .end = next.start }
    else if (from_prev) |prior|
        .{ .start = prior.end, .end = block.end }
    else
        return null;
    if (before >= cut.start and before < cut.end) return null;
    const gap = if (from_next != null) source[block.end..cut.end] else source[cut.start..block.start];
    const eol = originalEol(gap) orelse originalEol(source) orelse "\n";
    const breaks = lineBreaks(gap);
    const extra = if (breaks < 2) eol else "";
    const extra2 = if (breaks == 0) eol else "";
    const payload = block.text(source);
    const bytes = if (append)
        try std.mem.concat(a, u8, &.{ source[0..cut.start], source[cut.end..before], gap, extra, extra2, payload, source[before..] })
    else if (before < cut.start)
        try std.mem.concat(a, u8, &.{ source[0..before], payload, gap, extra, extra2, source[before..cut.start], source[cut.end..] })
    else
        try std.mem.concat(a, u8, &.{ source[0..cut.start], source[cut.end..before], payload, gap, extra, extra2, source[before..] });
    const inserted_at = if (before < cut.start) before else before - cut.len();
    const spacing = gap.len + extra.len + extra2.len;
    return .{
        .text = bytes,
        .cut = cut,
        .block = block,
        .moved_at = inserted_at + if (append) spacing else @as(usize, 0),
        .inserted_at = inserted_at,
        .inserted_len = payload.len + spacing,
    };
}

fn originalEol(raw: []const u8) ?[]const u8 {
    const first = std.mem.indexOfAny(u8, raw, "\r\n") orelse return null;
    return if (raw[first] == '\r' and first + 1 < raw.len and raw[first + 1] == '\n') "\r\n" else if (raw[first] == '\r') "\r" else "\n";
}

fn lineBreaks(raw: []const u8) usize {
    var count: usize = 0;
    for (raw, 0..) |byte, index| {
        if (byte == '\r' or (byte == '\n' and (index == 0 or raw[index - 1] != '\r'))) count += 1;
    }
    return count;
}

pub const SourceCommand = struct {
    range: markdown.Range,
    insert: []u8,
    caret: usize,

    pub fn deinit(self: SourceCommand, a: std.mem.Allocator) void {
        a.free(self.insert);
    }
};

/// Tab / Shift+Tab indentation for list items and code blocks.
pub fn tabIndent(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, caret: usize, backwards: bool) !?SourceCommand {
    const index = parsed.lineAt(caret) orelse return null;
    const line = parsed.lines[index];
    const block_id = line.block orelse return null;
    const block = parsed.nodes[block_id];
    const in_code = line.role == .fence_body or block.kind == .indented_code;
    const in_list = !in_code and listDepth(parsed, block_id) > 0;
    if (!in_code and !in_list) return null;

    const line_start = line.content.start;
    if (backwards) {
        const raw = line.content.text(source);
        var remove: usize = 0;
        if (raw.len > 0 and raw[0] == '\t') {
            remove = 1;
        } else {
            while (remove < 2 and remove < raw.len and raw[remove] == ' ') remove += 1;
        }
        if (remove == 0) return null;
        const next_caret = if (caret > line_start + remove) caret - remove else line_start;
        return .{
            .range = .{ .start = line_start, .end = line_start + remove },
            .insert = try a.alloc(u8, 0),
            .caret = next_caret,
        };
    }

    const insert_at = if (in_list) line_start else caret;
    const spaces = try a.dupe(u8, "  ");
    return .{
        .range = .{ .start = insert_at, .end = insert_at },
        .insert = spaces,
        .caret = caret + spaces.len,
    };
}

/// Enter in a live table creates a row instead of tearing the current cell
/// into unrelated paragraphs. Preserve the table's physical EOL and outer
/// quote/list prefix; the header's syntax line stays paired with its header.
pub fn appendTableRow(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, caret: usize) !?SourceCommand {
    const line_index = parsed.lineAt(caret) orelse return null;
    const row = tableRow(parsed, line_index) orelse return null;
    const row_line = parsed.lines[line_index];
    if (caret < row.source.start or caret > row.source.end) return null;
    var completion = row_line;
    if (row.header) {
        if (line_index + 1 >= parsed.lines.len) return null;
        const delimiter = parsed.lines[line_index + 1];
        if (delimiter.role != .table_delimiter or delimiter.block != row.table) return null;
        completion = delimiter;
    }
    var count: usize = 0;
    var cells = row.cells(parsed);
    while (cells.next() != null) count += 1;
    if (count == 0) return null;

    const existing_eol = source[completion.content.end..completion.raw.end];
    const row_eol = source[row_line.content.end..row_line.raw.end];
    const eol = if (existing_eol.len != 0) existing_eol else if (row_eol.len != 0) row_eol else if (line_index > 0) blk: {
        const previous = parsed.lines[line_index - 1];
        const previous_eol = source[previous.content.end..previous.raw.end];
        break :blk if (previous_eol.len != 0) previous_eol else "\n";
    } else "\n";
    var insertion: std.ArrayList(u8) = .empty;
    defer insertion.deinit(a);
    if (existing_eol.len == 0) try insertion.appendSlice(a, eol);
    try insertion.appendSlice(a, source[row_line.content.start..row_line.visible.start]);
    try insertion.append(a, '|');
    const first_cell = insertion.items.len + 1;
    for (0..count) |_| try insertion.appendSlice(a, "  |");
    if (existing_eol.len != 0) try insertion.appendSlice(a, eol);
    return .{
        .range = .{ .start = completion.raw.end, .end = completion.raw.end },
        .insert = try insertion.toOwnedSlice(a),
        .caret = completion.raw.end + first_cell,
    };
}

fn lineEnding(parsed: *const markdown.Parsed, source: []const u8, index: usize) []const u8 {
    const line = parsed.lines[index];
    if (line.content.end < line.raw.end) return source[line.content.end..line.raw.end];
    if (index > 0) {
        const prior = parsed.lines[index - 1];
        if (prior.content.end < prior.raw.end) return source[prior.content.end..prior.raw.end];
    }
    return "\n";
}

/// The cheap asynchronous-cache guard never authorizes a command. Recognition
/// of the container itself belongs exclusively to the Markdown parser.
pub fn mayNeedMarkupReturn(source: []const u8, caret: usize) bool {
    if (caret > source.len) return false;
    const budget = 16 * 1024;
    const left = caret -| budget;
    var end = caret;
    var primary = true;
    while (true) {
        const start = if (std.mem.findLastAny(u8, source[left..end], "\r\n")) |relative|
            left + relative + 1
        else if (left != 0) return true else 0;
        const prefix = std.mem.trimStart(u8, source[start..end], " \t");
        if (prefix.len != 0) {
            if (prefix[0] == '>') return true;
            if (primary) {
                if (std.mem.findScalar(u8, "-*+", prefix[0]) != null) return true;
                const digits = endOfDecimal(prefix, 0);
                if (digits != 0 and digits <= 9 and digits < prefix.len and (prefix[digits] == '.' or prefix[digits] == ')')) return true;
            }
        } else if (!primary) return false;
        if (start <= left) return false;
        end = start - 1;
        if (source[end] == '\n' and end > left and source[end - 1] == '\r') end -= 1;
        primary = false;
    }
}

/// Pure quotes are not list items. Retain actual nested quote spelling and
/// remove only the innermost `>` when its body is empty. Fences, tables,
/// headings and formula blocks do not masquerade as quote paragraphs.
pub fn enterQuote(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, caret: usize) !?SourceCommand {
    const index = parsed.lineAt(caret) orelse return null;
    const line = parsed.lines[index];
    if (caret < line.visible.start or caret > line.content.end) return null;
    const block = parsed.nodes[line.block orelse return null];
    const quote_index = switch (block.kind) {
        .block_quote => line.block.?,
        .paragraph => block.parent orelse return null,
        else => return null,
    };
    const quote = parsed.nodes[quote_index];
    if (quote.kind != .block_quote) return null;
    var ancestor = quote.parent;
    while (ancestor) |parent| {
        const node = parsed.nodes[parent];
        if (node.kind != .block_quote and node.kind != .document) return null;
        ancestor = node.parent;
    }

    const visible = line.visible.text(source);
    const actual = source[line.content.start..line.visible.start];
    if (line.role == .blank or std.mem.trim(u8, visible, " \t").len == 0) {
        const marker = std.mem.findLastAny(u8, actual, ">") orelse return null;
        const start = line.content.start + marker;
        return .{ .range = .{ .start = start, .end = line.content.end }, .insert = try a.alloc(u8, 0), .caret = start };
    }
    if (line.role != .normal) return null;

    const prefix = if (!line.lazy_continuation)
        actual
    else blk: {
        const opening = quote.syntax.opening orelse return null;
        const first = parsed.lines[parsed.lineAt(opening.start) orelse return null];
        break :blk source[first.content.start..opening.end];
    };
    if (std.mem.findScalar(u8, prefix, '>') == null) return null;
    const text = try std.mem.concat(a, u8, &.{ lineEnding(parsed, source, index), prefix });
    return .{ .range = .{ .start = caret, .end = caret }, .insert = text, .caret = caret + text.len };
}

fn endOfDecimal(source: []const u8, start: usize) usize {
    var end = start;
    while (end < source.len and std.ascii.isDigit(source[end])) : (end += 1) {}
    return end;
}

const max_ordinal: u32 = 999_999_999;

const Ordinal = struct { digits: markdown.Range, value: u32, separator: u8 };

fn ordinalFor(source: []const u8, item: markdown.Node) ?Ordinal {
    const opening = item.syntax.opening orelse return null;
    const raw = opening.text(source);
    const trimmed = std.mem.trimStart(u8, raw, " \t");
    const start = opening.end - trimmed.len;
    const end = endOfDecimal(source[0..opening.end], start);
    if (start == end or end == opening.end or end - start > 9) return null;
    if (source[end] != '.' and source[end] != ')') return null;
    return .{
        .digits = .{ .start = start, .end = end },
        .value = std.fmt.parseInt(u32, source[start..end], 10) catch return null,
        .separator = source[end],
    };
}

fn spellOrdinal(a: std.mem.Allocator, value: u32, prior: []const u8) ![]u8 {
    var tmp: [9]u8 = undefined;
    const digits = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch return error.OrderedNumberLimit;
    const width = if (prior.len > 1 and prior[0] == '0') @max(prior.len, digits.len) else digits.len;
    const owned = try a.alloc(u8, width);
    const zeroes = width - digits.len;
    @memset(owned[0..zeroes], '0');
    @memcpy(owned[zeroes..], digits);
    return owned;
}

fn appendNumberEdit(a: std.mem.Allocator, edits: *std.ArrayList(NumberEdits.Edit), limit: usize, range: markdown.Range, text: []const u8) !void {
    if (edits.items.len == limit) return error.OrderedSequenceTooLarge;
    try edits.append(a, .{ .range = range, .text = text });
}

fn rebaseNumberIndent(
    a: std.mem.Allocator,
    edits: *std.ArrayList(NumberEdits.Edit),
    limit: usize,
    source: []const u8,
    node: markdown.Node,
    row: markdown.Line,
    grow: bool,
) !void {
    if (node.range.end <= row.raw.end) return;
    const proven = node.ordered_indent orelse return error.OrderedIndentationUncertain;
    if (!proven.complete or (!grow and proven.shrink_would_claim_lazy_line)) return error.OrderedIndentationUncertain;
    const required = if (grow) proven.columns + 1 else proven.columns - 1;
    for (proven.prefixes) |prefix| {
        const raw = prefix.text(source);
        var columns: usize = 0;
        var consumed: usize = 0;
        while (consumed < raw.len and columns < required) : (consumed += 1) {
            columns += switch (raw[consumed]) {
                ' ' => @as(usize, 1),
                '\t' => 4 - columns % 4,
                else => return error.OrderedIndentationUncertain,
            };
        }
        // A tab may already span the new requirement. Preserve its original
        // bytes when both markers consume it. Otherwise adjust only syntax.
        if (consumed < raw.len) {
            try appendNumberEdit(a, edits, limit, .{ .start = prefix.start + consumed, .end = prefix.end }, "");
        } else if (columns < required) {
            if (required - columns != 1) return error.OrderedIndentationUncertain;
            try appendNumberEdit(a, edits, limit, .{ .start = prefix.end, .end = prefix.end }, " ");
        }
    }
}

pub const NumberEdits = struct {
    arena: std.heap.ArenaAllocator,
    edits: []const NumberEdits.Edit,
    pub const Edit = struct { range: markdown.Range, text: []const u8 };

    pub fn deinit(self: *NumberEdits) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Produce only the original numeric ranges after the insertion/empty-item
/// exit. Nested child bodies stay untouched. A blank separation, explicit
/// number gap, or different list/delimiter terminates the automatic run.
pub fn renumberAfterEnter(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, caret: usize, command: SourceCommand, limit: usize) !?NumberEdits {
    const index = parsed.lineAt(caret) orelse return null;
    const line = parsed.lines[index];
    const item = itemForLine(parsed, line.block, .{ .start = line.content.start, .end = line.content.end }) orelse return null;
    const parent = item.parent orelse return null;
    if (parsed.nodes[parent].kind != .ordered_list) return null;
    const current = ordinalFor(source, item) orelse return null;
    const exiting = command.range.start != command.range.end;
    var sibling = item.next_sibling;
    var prior_end = item.range.end;
    var expected = current.value + 1;
    var edits: std.ArrayList(NumberEdits.Edit) = .empty;
    var arena: std.heap.ArenaAllocator = .init(a);
    errdefer arena.deinit();
    const work = arena.allocator();
    while (sibling) |node_index| {
        const node = parsed.nodes[node_index];
        if (node.kind != .list_item or node.parent != parent) break;
        const next = ordinalFor(source, node) orelse break;
        if (next.value != expected or next.separator != current.separator) break;
        const next_line = parsed.lines[parsed.lineAt(next.digits.start) orelse break];
        if (next_line.raw.start != prior_end) break;
        if (!exiting and expected >= max_ordinal) return error.OrderedNumberLimit;
        const value = if (exiting) expected - 1 else expected + 1;
        const spelling = try spellOrdinal(work, value, next.digits.text(source));
        try appendNumberEdit(work, &edits, limit, next.digits, spelling);
        if (spelling.len != next.digits.len())
            try rebaseNumberIndent(work, &edits, limit, source, node, next_line, spelling.len > next.digits.len());
        prior_end = node.range.end;
        sibling = node.next_sibling;
        expected += 1;
    }
    if (edits.items.len == 0) {
        arena.deinit();
        return null;
    }
    const owned = try edits.toOwnedSlice(work);
    return .{ .arena = arena, .edits = owned };
}

/// Completing one literal typed space is separate from clipboard, IME
/// commits and all other text. This guard does not interpret the block.
pub fn mayCompleteHeading(source: []const u8, caret: usize) bool {
    if (caret == 0 or caret > source.len or source[caret - 1] != '#') return false;
    if (caret != source.len and source[caret] != '\r' and source[caret] != '\n') return false;
    var start = caret - 1;
    while (start > 0 and source[start - 1] == '#' and caret - start < 7) start -= 1;
    if (caret - start > 6) return false;
    return start == 0 or std.mem.findScalar(u8, " \t>\r\n", source[start - 1]) != null;
}

const HeadingNumber = struct { prefix: []const u8, suffix: []const u8, last: u32 };

fn readHeadingNumber(content: []const u8) ?HeadingNumber {
    var digits: usize = 0;
    var end = endOfDecimal(content, 0);
    if (end == 0) return null;
    while (end + 1 < content.len and content[end] == '.' and std.ascii.isDigit(content[end + 1])) {
        digits = end + 1;
        end = endOfDecimal(content, digits);
    }
    const suffix_end = end + @as(usize, @intFromBool(end < content.len and content[end] == '.'));
    if (suffix_end == end and digits == 0) return null;
    if (suffix_end < content.len and content[suffix_end] != ' ' and content[suffix_end] != '\t') return null;
    if (end - digits > 9) return null;
    const last = std.fmt.parseInt(u32, content[digits..end], 10) catch return null;
    if (last >= max_ordinal) return null;
    return .{ .prefix = content[0..digits], .suffix = content[end..suffix_end], .last = last };
}

pub fn completeHeading(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, caret: usize) !?[]u8 {
    if (!mayCompleteHeading(source, caret)) return null;
    const index = parsed.lineAt(caret) orelse return null;
    const line = parsed.lines[index];
    const current = parsed.nodes[line.block orelse return null];
    if (line.role != .normal or current.kind != .heading or current.content.len() != 0 or current.range.end != caret) return null;
    const opening = current.syntax.opening orelse return null;
    const marker = std.mem.trimStart(u8, opening.text(source), " \t");
    if (marker.len != current.heading_level or std.mem.indexOfNone(u8, marker, "#") != null) return null;
    // Skip nested sections, not the boundary of this section. A user who
    // explicitly gave the latest peer an unnumbered title ended that sequence.
    var previous = index;
    while (previous > 0) {
        previous -= 1;
        const other_id = parsed.lines[previous].block orelse continue;
        const other = parsed.nodes[other_id];
        if (other.kind != .heading or other.parent != current.parent or other.heading_level > current.heading_level) continue;
        if (other.heading_level < current.heading_level) return null;
        const number = readHeadingNumber(other.content.text(source)) orelse return null;
        return try std.fmt.allocPrint(a, " {s}{d}{s} ", .{ number.prefix, number.last + 1, number.suffix });
    }
    return null;
}

/// Enter on a bare heading starts the first numbered section. A numbered
/// parent contributes its existing prefix; an unnumbered parent starts at 1.
pub fn firstHeadingNumber(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, line: usize, level: u8) ![]u8 {
    var previous = line;
    while (previous > 0) {
        previous -= 1;
        const other = parsed.nodes[parsed.lines[previous].block orelse continue];
        if (other.kind != .heading or other.heading_level >= level) continue;
        if (readHeadingNumber(other.content.text(source)) != null) {
            const text = other.content.text(source);
            const end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
            const prefix = std.mem.trimEnd(u8, text[0..end], ".");
            return std.fmt.allocPrint(a, " {s}.1 ", .{prefix});
        }
        break;
    }
    return a.dupe(u8, " 1. ");
}

/// List continuation and empty item exit use the parsed container. They can
/// feed a single edit transaction without manufacturing a second Markdown
/// buffer or rewriting other items in the list.
pub fn enterList(a: std.mem.Allocator, parsed: *const markdown.Parsed, source: []const u8, caret: usize) !?SourceCommand {
    const index = parsed.lineAt(caret) orelse return null;
    const line = parsed.lines[index];
    if (line.role != .normal or caret < line.visible.start or caret > line.content.end) return null;
    if (line.block) |block| if (parsed.nodes[block].kind == .heading) return null;
    const item = itemForLine(parsed, line.block, .{ .start = line.content.start, .end = line.content.end }) orelse return null;
    const prefix = item.syntax.opening.?;
    if (caret < prefix.end) return null;
    if (std.mem.trim(u8, line.visible.text(source), " \t").len == 0 and item.range.end <= line.raw.end) {
        const empty = try a.dupe(u8, "");
        return .{ .range = .{ .start = prefix.start, .end = line.content.end }, .insert = empty, .caret = prefix.start };
    }

    var number_changed_width = false;
    const ordered = parsed.nodes[item.parent.?].kind == .ordered_list;
    if (ordered) {
        var ancestor = parsed.nodes[item.parent.?].parent;
        while (ancestor) |index_in_tree| {
            const parent = parsed.nodes[index_in_tree];
            if (parent.kind == .list_item) if (parent.syntax.opening) |outer| {
                // A same-physical-line outer list marker is not indentation.
                // Until a continuation prefix can be proved, don't copy a
                // second outer marker onto the new inner item.
                if (outer.start >= line.content.start) return error.OrderedIndentationUncertain;
            };
            ancestor = parent.parent;
        }
    }

    var prefix_bytes: std.ArrayList(u8) = .empty;
    defer prefix_bytes.deinit(a);
    try prefix_bytes.appendSlice(a, source[line.content.start..prefix.start]);
    if (ordered) {
        const ordinal = ordinalFor(source, item) orelse return null;
        if (ordinal.value >= max_ordinal) return error.OrderedNumberLimit;
        const spelling = try spellOrdinal(a, ordinal.value + 1, ordinal.digits.text(source));
        defer a.free(spelling);
        number_changed_width = spelling.len != ordinal.digits.len();
        try prefix_bytes.appendSlice(a, source[prefix.start..ordinal.digits.start]);
        try prefix_bytes.appendSlice(a, spelling);
        try prefix_bytes.appendSlice(a, source[ordinal.digits.end..prefix.end]);
    } else try prefix_bytes.appendSlice(a, prefix.text(source));
    if (item.task_marker != null) try prefix_bytes.appendSlice(a, "[ ] ");

    if (ordered and item.range.end > line.raw.end) {
        if (caret == line.content.end) {
            // End-of-item Return creates a sibling after all owned children,
            // not between the first physical line and those children.
            const last = parsed.lineAt(item.range.end - 1) orelse return error.OrderedIndentationUncertain;
            const last_line = parsed.lines[last];
            const eol = lineEnding(parsed, source, last);
            const has_eol = last_line.content.end < last_line.raw.end;
            const insert = try std.mem.concat(a, u8, if (has_eol) &.{ prefix_bytes.items, eol } else &.{ eol, prefix_bytes.items });
            const offset = item.range.end;
            return .{
                .range = .{ .start = offset, .end = offset },
                .insert = insert,
                .caret = offset + prefix_bytes.items.len + (if (has_eol) @as(usize, 0) else eol.len),
            };
        }
        // A mid-item split that changes required indent must not accidentally
        // reinterpret subsequent child blocks or lazy prose.
        if (number_changed_width) return error.OrderedIndentationUncertain;
    }
    const insert = try std.mem.concat(a, u8, &.{ lineEnding(parsed, source, index), prefix_bytes.items });
    return .{ .range = .{ .start = caret, .end = caret }, .insert = insert, .caret = caret + insert.len };
}

fn appendInlineMarks(
    a: std.mem.Allocator,
    parsed: *const markdown.Parsed,
    index: usize,
    extent: Range,
    interaction: Interaction,
    marks: *std.ArrayList(Mark),
    replacements: *std.ArrayList(Replacement),
) !void {
    const descriptor = parsed.lines[index];
    var inline_nodes = parsed.inlinesForLine(index);
    if (inline_nodes.count() > max_line_ops) return error.ProjectionLimit;
    while (inline_nodes.next()) |node_index| {
        const node = parsed.nodes[node_index];
        const kind: MarkKind = switch (node.kind) {
            .strong => .strong,
            .emphasis => .emphasis,
            .strikethrough => .strikethrough,
            .inline_code => .inline_code,
            .link => .link,
            .reference_link => if (parsed.linkDestination(node_index) != null) .link else continue,
            // Keep placeholders/source for images until the host has
            // resolved a safe asset and committed placement geometry.
            .escape => {
                try markDelimiters(a, marks, replacements, extent, node, interaction);
                continue;
            },
            else => continue,
        };
        const visible: Range = .{
            .start = @max(node.content.start, descriptor.visible.start),
            .end = @min(node.content.end, descriptor.visible.end),
        };
        if (localize(visible, extent)) |span| try marks.append(a, .{ .range = span, .kind = kind });
        try markDelimiters(a, marks, replacements, extent, node, interaction);
    }
}

pub fn projectTableCell(a: std.mem.Allocator, parsed: *const markdown.Parsed, index: usize, cell: markdown.Node, raw: []const u8, options: Options, interaction: Interaction) !?LiveLine {
    if (interaction.source_mode or raw.len != cell.content.len() or raw.len == 0) return null;
    const extent: Range = .{ .start = cell.content.start, .end = cell.content.end };
    if (interaction.composing) |marked| if (overlaps(marked, extent)) return null;
    var marks: std.ArrayList(Mark) = .empty;
    defer marks.deinit(a);
    var replacements: std.ArrayList(Replacement) = .empty;
    defer replacements.deinit(a);
    try appendInlineMarks(a, parsed, index, extent, interaction, &marks, &replacements);
    if (!cell.header and marks.items.len == 0 and replacements.items.len == 0) return null;
    return try build(a, raw, options, .{ .size = options.base_font_size, .weight = if (cell.header) 650 else 400 }, marks.items, replacements.items);
}

/// Bridge the source-ranged Note Markdown tree to Zenit's paint carrier.
/// This is only the visual line adapter; structural table/image widgets and
/// user transactions remain separate. Never parse Markdown again here.
pub fn projectParsedLine(
    a: std.mem.Allocator,
    parsed: *const markdown.Parsed,
    index: usize,
    line_start: usize,
    raw_line: []const u8,
    options: Options,
    interaction: Interaction,
) !?LiveLine {
    if (interaction.source_mode or index >= parsed.lines.len or raw_line.len == 0) return null;
    const descriptor = parsed.lines[index];
    if (descriptor.raw.start != line_start or line_start > std.math.maxInt(usize) - raw_line.len) return null;
    const extent: Range = .{ .start = line_start, .end = line_start + raw_line.len };
    if (interaction.composing) |marked| if (overlaps(marked, extent)) return null;

    var marks: std.ArrayList(Mark) = .empty;
    defer marks.deinit(a);
    var replacements: std.ArrayList(Replacement) = .empty;
    defer replacements.deinit(a);
    var font: Font = .{ .size = options.base_font_size };
    const content: Range = .{ .start = descriptor.content.start, .end = descriptor.content.end };
    // Textarea supplies the physical CR in CRLF. Retain it in the coordinate
    // carrier but do not paint it as a glyph in the rich surface.
    if (extent.end > content.end and raw_line[raw_line.len - 1] == '\r') {
        try replacements.append(a, .{ .range = .{ .start = raw_line.len - 1, .end = raw_line.len } });
    }
    switch (descriptor.role) {
        .fence_body => {
            font.size = options.code_font_size;
            if (localize(content, extent)) |range| try marks.append(a, .{ .range = range, .kind = .code_body });
        },
        .fence_open, .fence_close, .heading_underline, .table_delimiter, .reference_definition => {
            if (localize(content, extent)) |range| try marks.append(a, .{ .range = range, .kind = .syntax });
            if (descriptor.role == .fence_open or descriptor.role == .fence_close) font.size = options.code_font_size;
        },
        else => {
            const q_depth = quoteDepth(parsed, descriptor.block);
            if (q_depth > 0) {
                const quote_prefix_end = if (itemForLine(parsed, descriptor.block, extent)) |item|
                    item.syntax.opening.?.start
                else
                    descriptor.visible.start;
                if (quote_prefix_end > descriptor.content.start) {
                    const q_span: markdown.Range = .{ .start = descriptor.content.start, .end = quote_prefix_end };
                    const caret_on_prefix = !interaction.reading_mode and if (interaction.caret) |caret| caret >= q_span.start and caret <= q_span.end else false;
                    const anchor_on_prefix = !interaction.reading_mode and if (interaction.anchor) |anchor| anchor >= q_span.start and anchor <= q_span.end else false;
                    try markSyntax(a, &marks, &replacements, extent, q_span, caret_on_prefix or anchor_on_prefix);
                }
                if (localize(descriptor.visible, extent)) |vis| {
                    try marks.append(a, .{ .range = vis, .kind = .quote_text });
                }
            }
            if (itemForLine(parsed, descriptor.block, extent)) |item| {
                try projectListMarker(a, parsed, item, extent, raw_line, interaction, &marks, &replacements);
            } else if (options.standalone_tasks and descriptor.role == .normal) {
                if (descriptor.block) |block| if (parsed.nodes[block].kind == .paragraph) {
                    if (localize(descriptor.visible, extent)) |visible| if (standaloneTask(raw_line[visible.start..visible.end], extent.start + visible.start)) |task| {
                        if (revealed(task.marker, interaction)) {
                            try markSyntax(a, &marks, &replacements, extent, task.marker, true);
                        } else if (localize(task.marker, extent)) |range| {
                            try replacements.append(a, .{ .range = range, .visible = if (task.checked) "☑" else "☐" });
                        }
                        if (task.checked) {
                            if (localize(.{ .start = task.marker.end, .end = extent.end }, extent)) |rest| {
                                try marks.append(a, .{ .range = rest, .kind = .completed_task });
                            }
                        }
                    };
                };
            }
            if (descriptor.block) |slot| if (slot < parsed.nodes.len) {
                const node = parsed.nodes[slot];
                switch (node.kind) {
                    .heading => {
                        const scale = [_]f32{ 1.0, 1.85, 1.50, 1.28, 1.14, 1.04, 1.0 };
                        // An ATX marker at the insertion point is editable text,
                        // even when the whole line is just "#" or "## ". Its end
                        // is exactly the caret position after typing. A strict
                        // interior hit would hide what the user has just typed.
                        const typing_open = if (!interaction.reading_mode) blk: {
                            break :blk if (node.syntax.opening) |open|
                                if (interaction.caret) |caret| caret >= open.start and caret <= open.end else false
                            else
                                false;
                        } else false;
                        if (!(typing_open and node.content.len() == 0))
                            font = .{ .size = options.base_font_size * scale[node.heading_level], .weight = 700 };
                        if (typing_open) {
                            if (node.syntax.opening) |open| try markSyntax(a, &marks, &replacements, extent, open, true);
                            if (node.syntax.closing) |close| try markSyntax(a, &marks, &replacements, extent, close, revealed(close, interaction));
                        } else try markDelimiters(a, &marks, &replacements, extent, node, interaction);
                    },
                    .indented_code => {
                        font.size = options.code_font_size;
                        if (localize(content, extent)) |range| try marks.append(a, .{ .range = range, .kind = .code_body });
                    },
                    else => {},
                }
            };
            try appendInlineMarks(a, parsed, index, extent, interaction, &marks, &replacements);
        },
    }
    if (marks.items.len == 0 and replacements.items.len == 0 and font.size == options.base_font_size and font.weight == 400) return null;
    return try build(a, raw_line, options, font, marks.items, replacements.items);
}

test "rich projection uses the Note parser and preserves source during IME" {
    const a = std.testing.allocator;
    const head = "# 研究 **数据**\r";
    const link = "[文档][doc] 与 [无效][missing]";
    const source = head ++ "\n\n" ++ link ++ "\n\n[doc]: https://example.com/path\n";
    var parsed = try markdown.parse(a, source, .{});
    defer parsed.deinit();
    const options: Options = .{ .base_font_size = 15 };
    const heading = (try projectParsedLine(a, &parsed, 0, 0, head, options, .{})).?;
    defer deinit(heading, a);
    try std.testing.expectEqualStrings("研究 数据", heading.text);
    try std.testing.expect(heading.font_size > options.base_font_size);
    try std.testing.expectEqual(@as(?u16, 700), heading.spans[0].font_weight);
    const doc_link = (try projectParsedLine(a, &parsed, 2, head.len + 2, link, options, .{})).?;
    defer deinit(doc_link, a);
    try std.testing.expectEqualStrings("文档 与 [无效][missing]", doc_link.text);
    try std.testing.expect(doc_link.spans[0].underline);
    const expand = (try projectParsedLine(a, &parsed, 0, 0, head, options, .{ .caret = "# 研究 *".len })).?;
    defer deinit(expand, a);
    try std.testing.expectEqualStrings("研究 **数据**", expand.text);
    try std.testing.expect((try projectParsedLine(a, &parsed, 0, 0, head, options, .{ .composing = .{ .start = 2, .end = 2 } })) == null);
    try std.testing.expect((try projectParsedLine(a, &parsed, 0, 0, head, options, .{ .source_mode = true })) == null);
}

test "rich projection resolves task and link hits against the canonical source" {
    const a = std.testing.allocator;
    const row = "- [x] 看[说明](https://example.com)";
    var parsed = try markdown.parse(a, row, .{});
    defer parsed.deinit();
    const line = (try projectParsedLine(a, &parsed, 0, 0, row, .{}, .{})).?;
    defer deinit(line, a);
    try std.testing.expectEqualStrings("☑ 看说明", line.text);
    const task = hitAt(&parsed, row, line.displayToSource(0)).?.task;
    try std.testing.expect(task.checked);
    try std.testing.expectEqualStrings("[x]", task.marker.text(row));
    const link = hitAt(&parsed, row, line.displayToSource("☑ 看".len)).?.link;
    try std.testing.expectEqualStrings("https://example.com", link.destination.text(row));
    const url = (try link.externalUrl(a, row)).?;
    defer a.free(url);
    try std.testing.expectEqualStrings("https://example.com", url);
    const local = "file:///tmp/protected";
    try std.testing.expect((try (LinkTarget{ .destination = .{ .start = 0, .end = local.len }, .prefix = .none }).externalUrl(a, local)) == null);
}

test "rich projection table geometry has stable aligned columns and a local scroll range" {
    const a = std.testing.allocator;
    const source = "| 主机 | 日志 | 值 |\n| :--- | ---: | :---: |\n| c0 | a\\|b | 1 |\n| c1 |\n";
    var parsed = try markdown.parse(a, source, .{});
    defer parsed.deinit();
    try std.testing.expect(tableRow(&parsed, 1) == null);
    const header = tableRow(&parsed, 0).?;
    const body = tableRow(&parsed, 2).?;
    try std.testing.expect(header.header and !body.header and header.table == body.table);
    var cells = body.cells(&parsed);
    try std.testing.expectEqualStrings("c0", cells.next().?.content.text(source));
    const second = cells.next().?;
    try std.testing.expectEqual(markdown.Alignment.right, second.alignment);
    try std.testing.expectEqualStrings("a\\|b", second.content.text(source));
    try std.testing.expectEqualStrings("1", cells.next().?.content.text(source));
    const compact = try layoutColumns(a, 140, &.{ 26, 130, 8 });
    defer a.free(compact);
    try std.testing.expectEqual(min_column_width, compact[1].width);
    try std.testing.expectEqual(@as(?usize, 2), columnAt(compact, 105, 52));
    const normal = try layoutColumns(a, 320, &.{ 26, 130, 8 });
    defer a.free(normal);
    try std.testing.expect(normal[1].width > normal[0].width);
    try std.testing.expectApproxEqAbs(@as(f32, 320), normal[2].left + normal[2].width, 0.01);
    const indivisible = try layoutColumnsWithFloors(a, 200, &.{ 28, 400, 24 }, &.{ 0, 180, 0 });
    defer a.free(indivisible);
    try std.testing.expectEqual(@as(f32, 200), indivisible[1].width);
    try std.testing.expect(indivisible[2].left > 200);
    try std.testing.expectError(error.InvalidTableGeometry, layoutColumns(a, std.math.nan(f32), &.{20}));
}

test "rich projection cache fences old bytes and cancels work across visibility changes" {
    const a = std.testing.allocator;
    var cache: SyntaxCache = .{};
    defer cache.deinit();
    try std.testing.expectEqual(SyntaxCache.Update.changed, try cache.synchronize(a, 1, "# 初稿"));
    try std.testing.expect(cache.get(1) != null and cache.get(2) == null);
    try std.testing.expectEqual(SyntaxCache.Update.unchanged, try cache.synchronize(a, 1, "# 初稿"));

    const long = try a.alloc(u8, 48 * 1024);
    defer a.free(long);
    @memset(long, ' ');
    try std.testing.expectEqual(SyntaxCache.Update.pending, try cache.synchronize(a, 2, long));
    cache.pause();
    // Join deterministically inside the acceptance test while leaving the
    // finished result for the public synchronization path to discard.
    while (!cache.job.?.done.load(.acquire)) std.Thread.yield() catch {};
    try std.testing.expectEqual(SyntaxCache.Update.changed, try cache.synchronize(a, 3, "# 下一份"));
    try std.testing.expect(cache.job == null);
    try std.testing.expect(cache.get(2) == null);
    const landed = cache.get(3).?;
    try std.testing.expectEqualStrings("下一份", landed.nodes[1].content.text("# 下一份"));
}

test "rich projection native navigation follows table cells and list prefixes in source" {
    const a = std.testing.allocator;
    const table = "| 主机 | 日志 |\n| --- | --- |\n| c0 | 值 |\n";
    var parsed = try markdown.parse(a, table, .{});
    defer parsed.deinit();
    const log = std.mem.indexOf(u8, table, "日志").?;
    try std.testing.expectEqualStrings("c0", adjacentTableCell(&parsed, log, false).?.text(table));
    const cpu = std.mem.indexOf(u8, table, "c0").?;
    try std.testing.expectEqualStrings("日志", adjacentTableCell(&parsed, cpu, true).?.text(table));
    const first = std.mem.indexOf(u8, table, "主机").?;
    try std.testing.expect(adjacentTableCell(&parsed, first, true) == null);
    const added = (try appendTableRow(a, &parsed, table, first)).?;
    defer added.deinit(a);
    try std.testing.expectEqualStrings("|  |  |\n", added.insert);
    try std.testing.expectEqual(cpu - "| ".len, added.range.start);

    const task = "> 9. [x] 完成\r\n";
    var list = try markdown.parse(a, task, .{});
    defer list.deinit();
    const command = (try enterList(a, &list, task, task.len - 2)).?;
    defer command.deinit(a);
    try std.testing.expectEqualStrings("\r\n> 10. [ ] ", command.insert);
    try std.testing.expectEqual(command.range.start + command.insert.len, command.caret);
    var empty_list = try markdown.parse(a, "- [ ] ", .{});
    defer empty_list.deinit();
    const exit = (try enterList(a, &empty_list, "- [ ] ", "- [ ] ".len)).?;
    defer exit.deinit(a);
    try std.testing.expectEqualStrings("", exit.insert);
    try std.testing.expectEqual(@as(usize, "- [ ] ".len), exit.range.end);
}

test "rich projection code copy removes fence and quote prefix without rewriting code" {
    const a = std.testing.allocator;
    const source = "> ~~~sh\r\n>   echo one\r\n>\r\n>   echo two\r\n> ~~~\r\n";
    var parsed = try markdown.parse(a, source, .{});
    defer parsed.deinit();
    const last = std.mem.indexOf(u8, source, "echo two").?;
    const code = try copyCodeBlock(a, &parsed, source, codeAncestor(&parsed, last).?);
    defer a.free(code);
    try std.testing.expectEqualStrings("  echo one\r\n\r\n  echo two", code);
}

test "rich projection flattens nested marks without moving UTF-8 source" {
    const a = std.testing.allocator;
    const source = "**中*🧪*文**";
    const line = try build(a, source, .{}, .{ .size = 15 }, &.{
        .{ .range = .{ .start = 2, .end = 14 }, .kind = .strong },
        .{ .range = .{ .start = 6, .end = 10 }, .kind = .emphasis },
    }, &.{
        .{ .range = .{ .start = 14, .end = 16 } },
        .{ .range = .{ .start = 0, .end = 2 } },
        .{ .range = .{ .start = 5, .end = 6 } },
        .{ .range = .{ .start = 10, .end = 11 } },
    });
    defer deinit(line, a);
    try std.testing.expectEqualStrings("中🧪文", line.text);
    try std.testing.expectEqual(@as(usize, 3), line.spans.len);
    try std.testing.expectEqual(@as(?u16, 700), line.spans[1].font_weight);
    try std.testing.expect(line.spans[1].use_italic_font);
    try std.testing.expectEqual(@as(usize, 3), line.sourceToDisplay(6));
    try std.testing.expectEqual(@as(usize, 6), line.displayToSource(3));
    try std.testing.expectEqual(@as(usize, 16), line.displayToSource(line.text.len));
}

test "rich projection rejects overlapping replacements and offsets within a scalar" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidProjectionRange, build(a, "甲乙", .{}, .{ .size = 15 }, &.{}, &.{
        .{ .range = .{ .start = 0, .end = 6 } },
        .{ .range = .{ .start = 3, .end = 6 } },
    }));
    try std.testing.expectError(error.InvalidProjectionRange, build(a, "甲乙", .{}, .{ .size = 15 }, &.{
        .{ .range = .{ .start = 1, .end = 3 }, .kind = .link },
    }, &.{}));
}

test "rich projection returns a mapped marker without adding text to source" {
    const a = std.testing.allocator;
    const line = try build(a, "- [ ] 读日志", .{}, .{ .size = 15 }, &.{}, &.{
        .{ .range = .{ .start = 0, .end = 5 }, .visible = "☐" },
    });
    defer deinit(line, a);
    try std.testing.expectEqualStrings("☐ 读日志", line.text);
    try std.testing.expectEqual(@as(usize, 0), line.displayToSource(1));
    try std.testing.expectEqual(@as(usize, 5), line.displayToSource(3));
}

test "notes native block move keeps original CRLF, fenced content and independent blank spacing" {
    const a = std.testing.allocator;
    const first = "前文\r\n\r\n\r\n";
    const fence = "```sh\r\nprintf 'x'\r\n```";
    const gap = "\r\n \r\n";
    const end = "最后\r\n\r\n";
    const source = first ++ fence ++ gap ++ end;
    var parsed = try markdown.parse(a, source, .{});
    defer parsed.deinit();
    const moved = (try moveBlock(a, &parsed, source, first.len, 0)).?;
    defer a.free(moved.text);
    try std.testing.expectEqualStrings(fence ++ gap ++ first ++ end, moved.text);
    try std.testing.expectEqual(@as(usize, 6), moved.remap(first.len + 6));
    try std.testing.expectEqual(@as(usize, fence.len + gap.len + "前".len), moved.remap("前".len));
    const last_to_top = (try moveBlock(a, &parsed, source, first.len + fence.len + gap.len, 0)).?;
    defer a.free(last_to_top.text);
    try std.testing.expectEqualStrings("最后" ++ gap ++ first ++ fence ++ "\r\n\r\n", last_to_top.text);
}

test "notes fenced native ink changes paint but preserves monospace and CRLF source mapping" {
    const a = std.testing.allocator;
    const raw = "> const 名字 = \"字😀\"; // 展示\r";
    const source = "> ```zig\r\n" ++ raw ++ "\n> ```\r\n";
    var tree = try markdown.parse(a, source, .{});
    defer tree.deinit();
    const descriptor = tree.lines[1];
    const code = descriptor.visible.text(source);
    var line = (try projectParsedLine(a, &tree, 1, descriptor.content.start, raw, .{}, .{})).?;
    defer deinit(line, a);
    const old_spans = line.spans.len;
    const original: [raw.len + 1]usize = points: {
        var coordinates: [raw.len + 1]usize = undefined;
        for (&coordinates, 0..) |*offset, i| offset.* = line.sourceToDisplay(i);
        break :points coordinates;
    };
    var tokens: [code_highlight.max_line_tokens]code_highlight.Token = undefined;
    const scan = try code_highlight.scan(code, .zig, .normal, &tokens);
    const ink = code_highlight.palette(0xffffff, 0x222222);
    try inkCode(a, &line, descriptor.visible.start - descriptor.content.start, tokens[0..scan.count], ink);
    try std.testing.expectEqualStrings(raw[0 .. raw.len - 1], line.text);
    try std.testing.expect(line.spans.len > old_spans);
    for (original, 0..) |offset, i| try std.testing.expectEqual(offset, line.sourceToDisplay(i));
    var matched = false;
    for (line.spans) |span| {
        if (std.mem.eql(u8, line.text[span.start..span.end], "\"字😀\"")) {
            try std.testing.expectEqual(ui.Color.hex(ink[@backingInt(code_highlight.Kind.string)]), span.color.?);
            try std.testing.expect(span.use_monospace_font);
            matched = true;
        }
    }
    try std.testing.expect(matched);
}

test "notes math recognition keeps formula syntax visible as source in the current canvas" {
    const a = std.testing.allocator;
    const expression = "\\(x_{1}+\\alpha\\)";
    const raw = "**已验证** " ++ expression ++ " \\(\\input{file}\\)\r";
    const source = raw ++ "\n\n$$\r\n\\frac{1}{\\sqrt{2}}\r\n$$\r\n";
    var parsed = try markdown.parse(a, source, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.formulas.len);
    const shown = (try projectParsedLine(a, &parsed, 0, 0, raw, .{}, .{})).?;
    defer deinit(shown, a);
    try std.testing.expectEqualStrings("已验证 " ++ expression ++ " \\(\\input{file}\\)", shown.text);
    const formula_start = std.mem.indexOf(u8, raw, expression).?;
    const shown_formula_start = shown.sourceToDisplay(formula_start);
    for (0..expression.len + 1) |i| try std.testing.expectEqual(shown_formula_start + i, shown.sourceToDisplay(formula_start + i));
    const block = parsed.lines[3];
    const original_body = source[block.content.start .. block.raw.end - 1];
    const literal = (try projectParsedLine(a, &parsed, 3, block.content.start, original_body, .{}, .{})).?;
    defer deinit(literal, a);
    try std.testing.expectEqualStrings("\\frac{1}{\\sqrt{2}}", literal.text);
}

test "rich projection supports blockquote hiding, completed task strike, and tab indentation" {
    const a = std.testing.allocator;
    const source = "> 引用正文\n\n- [x] 已完成\n- 列表项\n\n```zig\nconst x = 1;\n```\n";
    var parsed = try markdown.parse(a, source, .{});
    defer parsed.deinit();

    const quote_line = (try projectParsedLine(a, &parsed, 0, 0, "> 引用正文", .{}, .{})).?;
    defer deinit(quote_line, a);
    try std.testing.expectEqualStrings("引用正文", quote_line.text);
    try std.testing.expectEqual(@as(usize, 1), quoteDepth(&parsed, parsed.lines[0].block));

    const task_start = parsed.lines[2].raw.start;
    const task_line = (try projectParsedLine(a, &parsed, 2, task_start, "- [x] 已完成", .{}, .{})).?;
    defer deinit(task_line, a);
    try std.testing.expectEqualStrings("☑ 已完成", task_line.text);
    var has_strike = false;
    for (task_line.spans) |span| if (span.strikethrough) {
        has_strike = true;
    };
    try std.testing.expect(has_strike);

    const list_caret = parsed.lines[3].visible.start;
    const indent_list = (try tabIndent(a, &parsed, source, list_caret, false)).?;
    defer indent_list.deinit(a);
    try std.testing.expectEqualStrings("  ", indent_list.insert);
    try std.testing.expectEqual(parsed.lines[3].content.start, indent_list.range.start);

    const code_caret = parsed.lines[6].visible.start;
    const indent_code = (try tabIndent(a, &parsed, source, code_caret, false)).?;
    defer indent_code.deinit(a);
    try std.testing.expectEqualStrings("  ", indent_code.insert);
    try std.testing.expectEqual(code_caret, indent_code.range.start);
}
