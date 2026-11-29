//! Native source-ranged Markdown syntax. Never rewrites the source or interprets
//! HTML; clients decide what to display and which targets are safe to activate.
//! Every range indexes the same UTF-8 snapshot, including original line endings.
//! The syntax model is intentionally separate from mutable note buffers and UI.
const std = @import("std");
const Allocator = std.mem.Allocator;
const casefold = @import("markdown_casefold.zig");
const math = @import("math_expression.zig");

pub const Range = struct {
    start: usize,
    end: usize,

    pub fn text(self: Range, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }

    pub fn len(self: Range) usize {
        return self.end - self.start;
    }
};

pub const Limits = struct {
    max_bytes: usize = 8 * 1024 * 1024,
    max_lines: usize = 512 * 1024,
    max_nodes: usize = 256 * 1024,
    max_references: usize = 64 * 1024,
    max_table_columns: usize = 256,
    max_depth: usize = 32,
    max_scan_steps: usize = 32 * 1024 * 1024,
    max_projection_indices: usize = 1024 * 1024,
    /// Optional syntax cannot crowd out ordinary Markdown. After this budget
    /// is exhausted, candidates stay raw rather than failing the document.
    max_math_expressions: usize = 512,
    max_math_source_bytes: usize = 128 * 1024,
    max_math_nodes: usize = 24 * 1024,
    max_math_probe_steps: usize = 1024 * 1024,
    /// Block ownership must not depend on optional inline math scanning; a
    /// structure-only pass must always reach the same answer as the full AST.
    max_block_math_probe_steps: usize = 1024 * 1024,
    /// Optional cooperative abort for background parse jobs. The owner must
    /// keep this token alive until the parser returns.
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Kind = enum {
    document,
    paragraph,
    heading,
    block_quote,
    bullet_list,
    ordered_list,
    list_item,
    fenced_code,
    indented_code,
    thematic_break,
    table,
    table_row,
    table_cell,
    link_definition,
    html_block,
    math_block,

    text,
    math_inline,
    escape,
    soft_break,
    hard_break,
    emphasis,
    strong,
    strikethrough,
    inline_code,
    link,
    image,
    reference_link,
    reference_image,
};

pub const Alignment = enum { none, left, center, right };

/// Destination adornments from syntax, not authorization. Apply any necessary
/// scheme only when constructing a display target; gate separately before
/// navigation, export, fetch, or opening an attachment.
pub const LinkPrefix = enum { none, mailto, http };

pub const Node = struct {
    kind: Kind,
    range: Range,
    content: Range,
    parent: ?usize = null,
    first_child: ?usize = null,
    next_sibling: ?usize = null,
    heading_level: u3 = 0,
    alignment: Alignment = .none,
    reference: ?usize = null,
    destination: ?Range = null,
    link_prefix: LinkPrefix = .none,
    title: ?Range = null,
    info: ?Range = null,
    /// Index into Parsed.formulas only after the safe notation parser accepts
    /// the complete candidate. Syntax alone never authorizes interpretation.
    formula: ?usize = null,
    /// Normalized display/copy literal for a spanning inline code node. Only
    /// physical newlines become spaces; original bytes always remain in range.
    normalized_literal: ?[]const u8 = null,
    task_marker: ?Range = null,
    task_checked: bool = false,
    ordered_start: ?u32 = null,
    /// Only multi-line items at a decimal-width boundary need rebase data.
    ordered_indent: ?*const OrderedIndent = null,
    header: bool = false,
    syntax: struct { opening: ?Range = null, closing: ?Range = null } = .{},
    last_child: ?usize = null,
};

pub const OrderedIndent = struct {
    columns: usize,
    /// Precisely the indentation consumed by this list item, after its
    /// outer containers and before any child block consumes further bytes.
    prefixes: []const Range,
    complete: bool,
    shrink_would_claim_lazy_line: bool,
};

pub const Line = struct {
    raw: Range,
    content: Range,
    visible: Range,
    block: ?usize = null,
    role: enum { normal, blank, heading_underline, fence_open, fence_body, fence_close, table_delimiter, reference_definition, math_open, math_body, math_close } = .normal,
    first_inline: ?usize = null,
    inline_end: ?usize = null,
    // Spanning nodes can be far from this line's leaf nodes in preorder.
    // Parsed.inlinesForLine supplies the sparse index without walking the tree.
    inline_sparse: ?[]const usize = null,
    /// True when an open paragraph consumed this line without all container prefixes.
    /// The actual stored bytes and visible prefix remain independently available.
    lazy_continuation: bool = false,
};

pub const InlineIterator = struct {
    contiguous_start: usize = 0,
    contiguous_end: usize = 0,
    sparse: ?[]const usize = null,
    offset: usize = 0,

    pub fn count(self: InlineIterator) usize {
        return if (self.sparse) |items| items.len else self.contiguous_end - self.contiguous_start;
    }

    pub fn next(self: *InlineIterator) ?usize {
        if (self.offset == self.count()) return null;
        const current = self.offset;
        self.offset += 1;
        return if (self.sparse) |items| items[current] else self.contiguous_start + current;
    }
};

pub const Definition = struct {
    node: usize,
    range: Range,
    label: Range,
    destination: Range,
    title: ?Range,
    key: []const u8,
};

pub const ReferenceUse = struct {
    node: usize,
    label: Range,
    key: []const u8,
    definition: ?usize = null,
    next_same_key: ?usize = null,
};

pub const MathForm = enum { inline_dollar, inline_latex, block_dollar, block_latex, fenced_math };

pub const MathPart = struct {
    /// Bytes in the formula expression passed to the mathematical AST.
    logical: Range,
    /// The identical UTF-8 bytes in the canonical note. A quote/list prefix
    /// intervening between parts belongs to Markdown, not to the formula.
    source: Range,
};

pub const Formula = struct {
    node: usize,
    form: MathForm,
    expression: []const u8,
    parts: []const MathPart,
    math_nodes: []const math.Node,
    math_root: math.Ref,

    /// Convert an exact logical boundary without swallowing container text.
    /// At a seam the leading side starts after the next physical prefix, and
    /// a trailing side ends before it (half-open range semantics).
    pub fn sourceBoundary(self: Formula, logical: usize, trailing: bool) ?usize {
        if (logical > self.expression.len) return null;
        if (logical < self.expression.len and self.expression[logical] & 0xc0 == 0x80) return null;
        for (self.parts, 0..) |part, index| {
            if (logical < part.logical.start or logical > part.logical.end) continue;
            if (!trailing and logical == part.logical.end and index + 1 < self.parts.len) continue;
            return part.source.start + logical - part.logical.start;
        }
        return null;
    }
};

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []const Node,
    lines: []const Line,
    definitions: []const Definition,
    references: []const ReferenceUse,
    formulas: []const Formula,
    winning_definitions: std.StringHashMapUnmanaged(usize),
    reference_heads: std.StringHashMapUnmanaged(usize),

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Physical line, including an empty last line after a trailing newline.
    pub fn lineAt(self: *const Parsed, byte: usize) ?usize {
        if (byte > self.nodes[0].range.end) return null;
        return physicalLineAt(self.lines, byte);
    }

    pub fn blockAt(self: *const Parsed, byte: usize) ?usize {
        return self.lines[self.lineAt(byte) orelse return null].block;
    }

    /// Source-ordered indexes into nodes. For a spanning mark, the same
    /// semantic index is returned on each visible line rather than copied.
    pub fn inlinesForLine(self: *const Parsed, index: usize) InlineIterator {
        if (index >= self.lines.len) return .{};
        const line = self.lines[index];
        const first = line.first_inline orelse 0;
        return .{
            .contiguous_start = first,
            .contiguous_end = line.inline_end orelse first,
            .sparse = line.inline_sparse,
        };
    }

    pub fn formulaAtNode(self: *const Parsed, node: usize) ?*const Formula {
        if (node >= self.nodes.len) return null;
        const index = self.nodes[node].formula orelse return null;
        return &self.formulas[index];
    }

    /// Null for non-links and for unresolved reference uses. The result is a
    /// source range, not an authorized URL or filesystem path.
    pub fn linkDestination(self: *const Parsed, node: usize) ?Range {
        const item = self.nodes[node];
        if (item.destination) |direct| return direct;
        const use = self.references[item.reference orelse return null];
        return self.definitions[use.definition orelse return null].destination;
    }

    /// Traverse through ReferenceUse.next_same_key to invalidate only use sites
    /// for a changed definition (including previously unresolved uses).
    pub fn firstReferenceForKey(self: *const Parsed, key: []const u8) ?usize {
        return self.reference_heads.get(key);
    }

    /// A reference definition is global, not scoped to the edited line. This
    /// compares the active target/title, so movement/edits to shadowed
    /// duplicates do not unnecessarily invalidate all matching use sites.
    /// Returns keys borrowed from either parsed snapshot; free the outer slice.
    pub fn changedReferenceKeys(self: *const Parsed, newer: *const Parsed, a: Allocator, old_source: []const u8, new_source: []const u8) ![][]const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        errdefer keys.deinit(a);
        var previous = self.winning_definitions.iterator();
        while (previous.next()) |entry| {
            const key = entry.key_ptr.*;
            const next_index = newer.winning_definitions.get(key) orelse {
                try keys.append(a, key);
                continue;
            };
            const lhs = self.definitions[entry.value_ptr.*];
            const rhs = newer.definitions[next_index];
            const same_title = if (lhs.title) |title|
                if (rhs.title) |next_title| std.mem.eql(u8, title.text(old_source), next_title.text(new_source)) else false
            else
                rhs.title == null;
            if (!same_title or !std.mem.eql(u8, lhs.destination.text(old_source), rhs.destination.text(new_source))) try keys.append(a, key);
        }
        var next = newer.winning_definitions.keyIterator();
        while (next.next()) |key| if (!self.winning_definitions.contains(key.*)) try keys.append(a, key.*);
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.order(u8, lhs, rhs) == .lt;
            }
        }.less);
        return keys.toOwnedSlice(a);
    }
};

/// Parse an immutable snapshot. Budget failures return no partial tree; callers
/// can keep the previous (revision-fenced) tree or display the original source.
pub fn parse(a: Allocator, source: []const u8, limits: Limits) !Parsed {
    try checkCancelled(limits.cancel);
    if (source.len > limits.max_bytes) return error.MarkdownSizeLimit;
    if (!std.unicode.utf8ValidateSlice(source)) return error.MarkdownInvalidUtf8;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    var parser: Parser = .{
        .a = arena.allocator(),
        .scratch_allocator = a,
        .source = source,
        .limits = limits,
        .scan_steps = limits.max_scan_steps,
        .math_probe_steps = @min(limits.max_math_probe_steps, (Limits{}).max_math_probe_steps),
        .block_math_probe_steps = @min(limits.max_block_math_probe_steps, (Limits{}).max_block_math_probe_steps),
    };
    defer parser.scratch_text.deinit(a);
    defer parser.scratch_segments.deinit(a);
    defer parser.scratch_offsets.deinit(a);
    try parser.splitLines();
    const all = rr(0, source.len);
    const root = try parser.add(.{ .kind = .document, .range = all, .content = all });
    const consumed = try parser.flow(0, parser.lines.items.len, root, 0);
    std.debug.assert(consumed == parser.lines.items.len);
    var reference_heads: std.StringHashMapUnmanaged(usize) = .empty;
    var use_index = parser.references.items.len;
    while (use_index > 0) {
        try parser.spend(1);
        use_index -= 1;
        const use = &parser.references.items[use_index];
        use.definition = parser.winners.get(use.key);
        const entry = try reference_heads.getOrPut(parser.a, use.key);
        if (entry.found_existing) use.next_same_key = entry.value_ptr.*;
        entry.value_ptr.* = use_index;
    }
    try checkCancelled(limits.cancel);
    return .{
        .arena = arena,
        .nodes = parser.nodes.items,
        .lines = parser.lines.items,
        .definitions = parser.definitions.items,
        .references = parser.references.items,
        .formulas = parser.formulas.items,
        .winning_definitions = parser.winners,
        .reference_heads = reference_heads,
    };
}

pub const KeyboardPurpose = enum {
    table,
    continue_markup,
    heading,
};

pub fn tableKeyStructure(a: Allocator, source: []const u8, byte: usize) !Parsed {
    return keyboardStructure(a, source, byte, .table);
}

/// Current-source block grammar for a missing async projection. No inline
/// spans, references, formulas, or stale ranges may drive structural edits.
/// Tables retain only neighboring rows. An ordered continuation retains its
/// enclosing sibling list so it can renumber one exact run atomically. It
/// never accepts positions from a previous revision.
pub fn keyboardStructure(a: Allocator, source: []const u8, byte: usize, purpose: KeyboardPurpose) !Parsed {
    const limits: Limits = .{};
    if (source.len > limits.max_bytes) return error.MarkdownSizeLimit;
    if (byte > source.len) return error.MarkdownInvalidRange;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    var parser: Parser = .{
        .a = arena.allocator(),
        .scratch_allocator = a,
        .source = source,
        .limits = limits,
        .scan_steps = limits.max_scan_steps,
        .block_math_probe_steps = limits.max_block_math_probe_steps,
    };
    // Textarea supplies already validated UTF-8. Protect parser's independent
    // entry point as well; unlike semantic parsing this never duplicates it.
    if (!std.unicode.utf8ValidateSlice(source)) return error.MarkdownInvalidUtf8;
    try parser.splitLines();
    parser.keyboard = .{ .line = physicalLineAt(parser.lines.items, byte), .purpose = purpose };
    const all = rr(0, source.len);
    const root = try parser.add(.{ .kind = .document, .range = all, .content = all });
    _ = try parser.flow(0, parser.lines.items.len, root, 0);
    return .{
        .arena = arena,
        .nodes = parser.nodes.items,
        .lines = parser.lines.items,
        .definitions = &.{},
        .references = &.{},
        .formulas = &.{},
        .winning_definitions = .empty,
        .reference_heads = .empty,
    };
}

fn physicalLineAt(lines: []const Line, byte: usize) usize {
    var lo: usize = 0;
    var hi: usize = lines.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (lines[mid].raw.start <= byte) lo = mid else hi = mid;
    }
    return lo;
}

/// Match either byte in one pass. Ordinary ASCII/CJK prose should not
/// require allocating or visiting a byte at a time just to find newlines.
fn physicalEnding(bytes: []const u8) ?usize {
    const step = comptime std.simd.suggestVectorLength(u8) orelse 16;
    const Vector = @Vector(step, u8);
    const cr: Vector = @splat('\r');
    const lf: Vector = @splat('\n');
    var i: usize = 0;
    while (bytes.len - i >= step) : (i += step) {
        const values: Vector = bytes[i..][0..step].*;
        const endings = @select(bool, values == cr, @as(@Vector(step, bool), @splat(true)), values == lf);
        if (@reduce(.Or, endings)) return i + std.simd.firstTrue(endings).?;
    }
    return if (std.mem.findAny(u8, bytes[i..], "\r\n")) |end| i + end else null;
}

fn checkCancelled(cancel: ?*const std.atomic.Value(bool)) error{MarkdownCancelled}!void {
    if (cancel) |token| if (token.load(.acquire)) return error.MarkdownCancelled;
}

fn rr(start: usize, end: usize) Range {
    return .{ .start = start, .end = end };
}

fn horizontal(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn labelWhitespace(c: u8) bool {
    return horizontal(c) or c == '\r' or c == '\n';
}

fn skipSpaces(source: []const u8, start: usize, end: usize) usize {
    var i = start;
    while (i < end and horizontal(source[i])) : (i += 1) {}
    return i;
}

fn trim(source: []const u8, range: Range) Range {
    const start = skipSpaces(source, range.start, range.end);
    var end = range.end;
    while (end > start and horizontal(source[end - 1])) : (end -= 1) {}
    return rr(start, end);
}

fn indentColumns(source: []const u8, range: Range) usize {
    var columns: usize = 0;
    for (range.text(source)) |c| switch (c) {
        ' ' => columns += 1,
        '\t' => columns += 4 - columns % 4,
        else => break,
    };
    return columns;
}

fn stripIndent(source: []const u8, range: Range, count: usize) Range {
    var columns: usize = 0;
    var start = range.start;
    while (start < range.end and columns < count) : (start += 1) switch (source[start]) {
        ' ' => columns += 1,
        '\t' => columns += 4 - columns % 4,
        else => break,
    };
    return rr(start, range.end);
}

const Fence = struct { marker: u8, count: usize, marker_range: Range, info: Range, indent: usize };
const Heading = struct { level: u3, opening: Range, content: Range, closing: ?Range };
const ListMarker = struct { marker: u8, number: ?u32, range: Range, content: Range, indent: usize };
const LinkTail = struct { destination: Range, title: ?Range, end: usize };

fn readFence(source: []const u8, range: Range) ?Fence {
    const indent = indentColumns(source, range);
    if (indent > 3) return null;
    const start = skipSpaces(source, range.start, range.end);
    if (start == range.end) return null;
    const marker = source[start];
    if (marker != '`' and marker != '~') return null;
    var end = start;
    while (end < range.end and source[end] == marker) : (end += 1) {}
    if (end - start < 3) return null;
    const info = trim(source, rr(end, range.end));
    if (marker == '`' and std.mem.indexOfScalar(u8, info.text(source), marker) != null) return null;
    return .{ .marker = marker, .count = end - start, .marker_range = rr(start, end), .info = info, .indent = indent };
}

fn readAtx(source: []const u8, range: Range) ?Heading {
    if (indentColumns(source, range) > 3) return null;
    const start = skipSpaces(source, range.start, range.end);
    var marker_end = start;
    while (marker_end < range.end and source[marker_end] == '#') : (marker_end += 1) {}
    if (marker_end == start or marker_end - start > 6 or
        (marker_end < range.end and !horizontal(source[marker_end]))) return null;
    const body = trim(source, rr(marker_end, range.end));
    var ending = body.end;
    while (ending > body.start and source[ending - 1] == '#') : (ending -= 1) {}
    const closed = ending != body.end and ending > start and horizontal(source[ending - 1]);
    return .{
        .level = @intCast(marker_end - start),
        .opening = rr(range.start, body.start),
        .content = if (closed) trim(source, rr(body.start, ending)) else body,
        .closing = if (closed) rr(ending, range.end) else null,
    };
}

fn setext(source: []const u8, range: Range) ?u3 {
    if (indentColumns(source, range) > 3) return null;
    const value = trim(source, range).text(source);
    if (value.len == 0 or (value[0] != '=' and value[0] != '-')) return null;
    for (value) |c| if (c != value[0]) return null;
    return if (value[0] == '=') 1 else 2;
}

fn thematic(source: []const u8, range: Range) bool {
    if (indentColumns(source, range) > 3) return false;
    const value = trim(source, range).text(source);
    if (value.len < 3 or (value[0] != '-' and value[0] != '_' and value[0] != '*')) return false;
    var count: usize = 0;
    for (value) |c| {
        if (c == value[0]) count += 1 else if (!horizontal(c)) return false;
    }
    return count >= 3;
}

fn quotePrefix(source: []const u8, range: Range) ?Range {
    if (indentColumns(source, range) > 3) return null;
    const start = skipSpaces(source, range.start, range.end);
    if (start == range.end or source[start] != '>') return null;
    const end = start + 1;
    return rr(range.start, if (end < range.end and horizontal(source[end])) end + 1 else end);
}

fn listMarker(source: []const u8, range: Range) ?ListMarker {
    const base_indent = indentColumns(source, range);
    if (base_indent > 3) return null;
    const start = skipSpaces(source, range.start, range.end);
    if (start == range.end) return null;
    var end = start;
    while (end < range.end and std.ascii.isDigit(source[end])) : (end += 1) {}
    const number: ?u32 = if (end == start) null else blk: {
        if (end - start > 9) return null;
        break :blk std.fmt.parseInt(u32, source[start..end], 10) catch return null;
    };
    if (end == range.end) return null;
    const marker = source[end];
    if (number != null) {
        if (marker != '.' and marker != ')') return null;
    } else if (marker != '-' and marker != '+' and marker != '*') return null;
    end += 1;
    if (end < range.end and !horizontal(source[end])) return null;
    const gap = skipSpaces(source, end, range.end) - end;
    const padding = if (gap >= 1 and gap <= 4) gap else 1;
    return .{
        .marker = marker,
        .number = number,
        .range = rr(range.start, end),
        .content = rr(@min(end + padding, range.end), range.end),
        .indent = base_indent + (end - start) + padding,
    };
}

const Parser = struct {
    a: Allocator,
    source: []const u8,
    limits: Limits,
    scan_steps: usize,
    scratch_allocator: Allocator = undefined,
    scratch_text: std.ArrayList(u8) = .empty,
    scratch_segments: std.ArrayList(LogicalSegment) = .empty,
    scratch_offsets: std.ArrayList(usize) = .empty,
    logical_inlines: bool = false,
    /// Structural keyboard probe only. Inline styles do not change ownership,
    /// though block delimiters must still be fully recognized.
    keyboard: ?struct { line: usize, purpose: KeyboardPurpose } = null,
    // Optional edit provenance is never allowed to crowd out Markdown
    // parsing or build unbounded metadata in deeply nested lists.
    ordered_indent_bytes: usize = 2 * 1024 * 1024,
    ordered_indent_prefixes: usize = 16 * 1024,
    projection_indices: usize = 0,
    steps_until_poll: usize = 1024,
    lines: std.ArrayList(Line) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    definitions: std.ArrayList(Definition) = .empty,
    references: std.ArrayList(ReferenceUse) = .empty,
    formulas: std.ArrayList(Formula) = .empty,
    math_byte_count: usize = 0,
    math_node_count: usize = 0,
    math_probe_steps: usize = 0,
    block_math_probe_steps: usize = 0,
    winners: std.StringHashMapUnmanaged(usize) = .empty,

    // Scoped reversible input projections while trying potential container
    // continuations. Only the actual paragraph parser can consume a lazy line.
    line_states: std.ArrayList(LineState) = .empty,

    const LineState = struct { visible: Range, lazy: bool };

    fn spend(self: *Parser, amount: usize) !void {
        if (amount > self.scan_steps) return error.MarkdownWorkLimit;
        self.scan_steps -= amount;
        // No atomic load on the common per-character work path.
        if (self.limits.cancel != null) {
            if (amount >= self.steps_until_poll) {
                try checkCancelled(self.limits.cancel);
                self.steps_until_poll = 1024;
            } else {
                self.steps_until_poll -= amount;
            }
        }
    }

    fn splitLines(self: *Parser) !void {
        var start: usize = 0;
        while (true) {
            if (self.lines.items.len >= self.limits.max_lines) return error.MarkdownLineLimit;
            var end = start;
            while (end < self.source.len) {
                try checkCancelled(self.limits.cancel);
                // Jobs must remain cancellable during a huge line, while the
                // keyboard probe can use the entire remaining window.
                const scan_end = if (self.limits.cancel == null) self.source.len else @min(end + 1024, self.source.len);
                if (physicalEnding(self.source[end..scan_end])) |relative| {
                    end += relative;
                    break;
                }
                end = scan_end;
            }
            var next = end;
            if (next < self.source.len) {
                if (self.source[next] == '\r' and next + 1 < self.source.len and self.source[next + 1] == '\n') next += 1;
                next += 1;
            }
            try self.spend(next - start);
            const content = rr(start, end);
            try self.lines.append(self.a, .{ .raw = rr(start, next), .content = content, .visible = content });
            if (end == self.source.len) break;
            start = next;
        }
    }

    fn add(self: *Parser, node: Node) !usize {
        if (self.nodes.items.len >= self.limits.max_nodes) return error.MarkdownNodeLimit;
        const index = self.nodes.items.len;
        try self.nodes.append(self.a, node);
        if (node.parent) |p| {
            if (self.nodes.items[p].last_child) |sibling| {
                self.nodes.items[sibling].next_sibling = index;
            } else {
                self.nodes.items[p].first_child = index;
            }
            self.nodes.items[p].last_child = index;
        }
        return index;
    }

    fn lineRange(self: *const Parser, start: usize, end: usize) Range {
        return rr(self.lines.items[start].visible.start, self.lines.items[end - 1].content.end);
    }

    fn saveLine(self: *Parser, index: usize) !void {
        const line = self.lines.items[index];
        try self.line_states.append(self.a, .{ .visible = line.visible, .lazy = line.lazy_continuation });
    }

    fn restoreLines(self: *Parser, checkpoint: usize, start: usize, used: usize) void {
        for (self.line_states.items[checkpoint + (used - start) ..], used..) |state, line_index| {
            const line = &self.lines.items[line_index];
            line.visible = state.visible;
            line.lazy_continuation = state.lazy;
        }
        self.line_states.shrinkRetainingCapacity(checkpoint);
    }

    fn quote(self: *Parser, i: usize, limit: usize, parent: usize, depth: usize) anyerror!usize {
        const first_prefix = quotePrefix(self.source, self.lines.items[i].visible).?;
        const checkpoint = self.line_states.items.len;
        var end = i;
        while (end < limit) : (end += 1) {
            const line = &self.lines.items[end];
            const range = line.visible;
            try self.spend(range.len() + 1);
            if (quotePrefix(self.source, range)) |prefix| {
                try self.saveLine(end);
                line.visible.start = prefix.end;
            } else {
                if (trim(self.source, range).len() == 0 or self.interrupts(range)) break;
                try self.saveLine(end);
                line.lazy_continuation = true;
            }
        }
        const outer = rr(first_prefix.start, self.lines.items[end - 1].raw.end);
        const id = try self.add(.{ .kind = .block_quote, .range = outer, .content = self.lineRange(i, end), .parent = parent, .syntax = .{ .opening = first_prefix } });
        const used = try self.flow(i, end, id, depth + 1);
        self.restoreLines(checkpoint, i, used);
        self.nodes.items[id].range.end = self.lines.items[used - 1].raw.end;
        self.nodes.items[id].content.end = self.lines.items[used - 1].content.end;
        return used;
    }

    fn list(self: *Parser, i: usize, limit: usize, parent: usize, depth: usize, first: ListMarker) anyerror!usize {
        const outer = self.lines.items[i].visible;
        const list_id = try self.add(.{ .kind = if (first.number != null) .ordered_list else .bullet_list, .range = outer, .content = outer, .parent = parent, .ordered_start = first.number });
        var cursor = i;
        while (cursor < limit) {
            if (self.keyboard) |probe| if (probe.purpose != .continue_markup and cursor > probe.line) break;
            const line = &self.lines.items[cursor];
            if (line.lazy_continuation) break;
            const marker = listMarker(self.source, line.visible) orelse break;
            if (marker.marker != first.marker or (marker.number == null) != (first.number == null) or thematic(self.source, line.visible)) break;
            const checkpoint = self.line_states.items.len;
            try self.saveLine(cursor);
            line.visible = marker.content;
            var end = cursor + 1;
            var pending_blanks: ?usize = null;
            while (end < limit) : (end += 1) {
                const next = &self.lines.items[end];
                const range = next.visible;
                try self.spend(range.len() + 1);
                if (trim(self.source, range).len() == 0) {
                    if (pending_blanks == null) pending_blanks = end;
                    try self.saveLine(end);
                    next.visible = stripIndent(self.source, range, marker.indent);
                    continue;
                }
                if (!next.lazy_continuation and indentColumns(self.source, range) >= marker.indent) {
                    pending_blanks = null;
                    try self.saveLine(end);
                    next.visible = stripIndent(self.source, range, marker.indent);
                    continue;
                }
                if (pending_blanks != null or self.interrupts(range)) break;
                if (listMarker(self.source, range)) |sibling| {
                    // A subsequent ordered item with the same delimiter need
                    // not start at 1; it still ends the current item's text.
                    if (sibling.marker == first.marker) break;
                }
                try self.saveLine(end);
                next.lazy_continuation = true;
            }
            if (pending_blanks) |blank_start| end = blank_start;
            const item_range = rr(marker.range.start, self.lines.items[end - 1].raw.end);
            var item: Node = .{ .kind = .list_item, .range = item_range, .content = self.lineRange(cursor, end), .parent = list_id, .syntax = .{ .opening = rr(marker.range.start, marker.content.start) } };
            if (taskMarker(self.source, line.visible)) |task| {
                item.task_marker = task;
                item.task_checked = self.source[task.start + 1] != ' ';
                line.visible.start = skipSpaces(self.source, task.end, line.visible.end);
                item.content.start = line.visible.start;
            }
            const item_id = try self.add(item);
            const used = try self.flow(cursor, end, item_id, depth + 1);
            if (self.keyboard == null or self.keyboard.?.purpose == .continue_markup)
                self.nodes.items[item_id].ordered_indent = try self.recordOrderedIndent(marker, checkpoint, used - cursor);
            self.restoreLines(checkpoint, cursor, used);
            self.nodes.items[item_id].range.end = self.lines.items[used - 1].raw.end;
            self.nodes.items[item_id].content.end = self.lines.items[used - 1].content.end;
            self.nodes.items[list_id].range.end = self.nodes.items[item_id].range.end;
            self.nodes.items[list_id].content.end = self.nodes.items[item_id].range.end;
            cursor = used;
            var next_item = cursor;
            while (next_item < limit and trim(self.source, self.lines.items[next_item].visible).len() == 0) : (next_item += 1) {}
            if (next_item == limit or self.lines.items[next_item].lazy_continuation) break;
            const next_marker = listMarker(self.source, self.lines.items[next_item].visible) orelse break;
            if (next_marker.marker != first.marker or thematic(self.source, self.lines.items[next_item].visible)) break;
            for (self.lines.items[cursor..next_item]) |*blank_line| blank_line.role = .blank;
            cursor = next_item;
        }
        return cursor;
    }

    fn recordOrderedIndent(self: *Parser, marker: ListMarker, checkpoint: usize, owned_lines: usize) !?*const OrderedIndent {
        const number = marker.number orelse return null;
        if (owned_lines <= 1) return null;
        // The relative width can only change when crossing a power of ten.
        // Leading-zero spellings keep their existing minimum width.
        var power: u32 = 10;
        while (power <= 1_000_000_000 and number > power) : (power *= 10) {}
        if (number != power and number + 1 != power) return null;

        var prefixes: std.ArrayList(Range) = .empty;
        const max_prefixes = 4096;
        var complete = true;
        var shrink_would_claim_lazy_line = false;
        for (self.line_states.items[checkpoint + 1 .. checkpoint + owned_lines]) |state| {
            if (state.lazy) continue; // Inherited from an outer container.
            const range = state.visible;
            const cost = range.len() + 1;
            if (cost > self.ordered_indent_bytes) {
                complete = false;
                break;
            }
            self.ordered_indent_bytes -= cost;
            const empty = trim(self.source, range).len() == 0;
            const columns = indentColumns(self.source, range);
            if (!empty and columns < marker.indent) {
                // Narrowing the marker could reinterpret literal, lazy prose
                // as an explicit child. Do not recut that prose speculatively.
                shrink_would_claim_lazy_line = shrink_would_claim_lazy_line or columns + 1 == marker.indent;
                continue;
            }
            const stripped_end = stripIndent(self.source, range, marker.indent).start;
            if (stripped_end == range.start or (empty and stripped_end == range.end)) continue;
            if (prefixes.items.len == max_prefixes or self.ordered_indent_prefixes == 0) {
                complete = false;
                break;
            }
            self.ordered_indent_prefixes -= 1;
            try prefixes.append(self.a, rr(range.start, stripped_end));
        }
        const result = try self.a.create(OrderedIndent);
        result.* = .{
            .columns = marker.indent,
            .prefixes = prefixes.items,
            .complete = complete,
            .shrink_would_claim_lazy_line = shrink_would_claim_lazy_line,
        };
        return result;
    }

    const max_math_lines = 96;
    const InlineCandidate = struct { form: MathForm, outer: Range, expression: Range };

    fn canCompileMath(self: *const Parser, bytes: usize) bool {
        return bytes <= (math.Limits{}).bytes and
            self.formulas.items.len < self.limits.max_math_expressions and
            bytes <= self.limits.max_math_source_bytes -| self.math_byte_count and
            self.math_node_count < self.limits.max_math_nodes;
    }

    fn compileMath(self: *Parser, form: MathForm, expression: []const u8, parts: []const MathPart) !?usize {
        if (!self.canCompileMath(expression.len) or parts.len == 0) return null;
        try self.spend(expression.len + 1);
        try checkCancelled(self.limits.cancel);
        // Rejected formulas never accumulate temporary AST allocations inside
        // the long-lived Markdown arena. Copy only accepted bounded output.
        const accepted = math.parse(self.scratch_allocator, expression, .{
            .nodes = self.limits.max_math_nodes - self.math_node_count,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        defer accepted.deinit();
        const index = self.formulas.items.len;
        try self.formulas.append(self.a, .{
            .node = undefined,
            .form = form,
            .expression = try self.a.dupe(u8, expression),
            .parts = try self.a.dupe(MathPart, parts),
            .math_nodes = try self.a.dupe(math.Node, accepted.nodes),
            .math_root = accepted.root,
        });
        self.math_byte_count += expression.len;
        self.math_node_count += accepted.nodes.len;
        return index;
    }

    fn attachDisplayMath(self: *Parser, node: usize, form: MathForm, first: usize, end: usize, single: ?Range) !void {
        if (self.keyboard != null) return;
        var index: ?usize = null;
        if (single) |spelling| {
            index = try self.compileMath(form, spelling.text(self.source), &.{.{ .logical = rr(0, spelling.len()), .source = spelling }});
        } else if (end > first and end - first <= max_math_lines and self.canCompileMath(0)) {
            var parts: [max_math_lines]MathPart = undefined;
            var bytes: usize = 0;
            for (self.lines.items[first..end], 0..) |line, position| {
                const part = rr(line.visible.start, if (first + position + 1 < end) line.raw.end else line.visible.end);
                parts[position] = .{ .logical = rr(bytes, bytes + part.len()), .source = part };
                bytes += part.len();
                if (!self.canCompileMath(bytes)) return;
            }
            const payload = try self.scratch_allocator.alloc(u8, bytes);
            defer self.scratch_allocator.free(payload);
            for (parts[0 .. end - first]) |part| @memcpy(payload[part.logical.start..part.logical.end], part.source.text(self.source));
            index = try self.compileMath(form, payload, parts[0 .. end - first]);
        }
        if (index) |formula| {
            self.nodes.items[node].formula = formula;
            self.formulas.items[formula].node = node;
        }
    }

    const DisplayStart = struct { form: MathForm, opener: Range, tail: ?Range = null, payload: ?Range = null };

    fn displayStart(self: *const Parser, visible: Range) ?DisplayStart {
        if (indentColumns(self.source, visible) > 3) return null;
        const trimmed = trim(self.source, visible);
        const raw = trimmed.text(self.source);
        if (raw.len < 2) return null;
        const form: MathForm = if (std.mem.startsWith(u8, raw, "$$")) .block_dollar else if (std.mem.startsWith(u8, raw, "\\[")) .block_latex else return null;
        const open = rr(trimmed.start, trimmed.start + 2);
        if (raw.len == 2) return .{ .form = form, .opener = open };
        const close_marker: []const u8 = if (form == .block_dollar) "$$" else "\\]";
        if (raw.len <= 4 or !std.mem.endsWith(u8, raw, close_marker) or escapedAt(self.source, trimmed.end - 2, open.end)) return null;
        const closing = rr(trimmed.end - 2, trimmed.end);
        const payload = rr(open.end, closing.start);
        // Three or more adjacent dollar signs are not a math delimiter.
        if (form == .block_dollar and (raw[2] == '$' or raw[raw.len - 3] == '$')) return null;
        return .{ .form = form, .opener = open, .tail = closing, .payload = payload };
    }

    fn displayEnd(self: *Parser, first: usize, limit: usize, form: MathForm) !?usize {
        const wanted: math.DisplayMarker = if (form == .block_dollar) .dollar else .latex_close;
        var scanned: usize = 0;
        const end = @min(limit, first + 1 + max_math_lines);
        for (first + 1..end) |i| {
            if (self.lines.items[i].lazy_continuation) return null;
            const range = self.lines.items[i].visible;
            const cost = range.len() + 1;
            if (cost > (math.Limits{}).bytes -| scanned or cost > self.block_math_probe_steps) return null;
            scanned += cost;
            self.block_math_probe_steps -= cost;
            try checkCancelled(self.limits.cancel);
            if (indentColumns(self.source, range) <= 3) {
                const marker = math.displayMarker(range.text(self.source));
                if (marker == wanted) return i;
                if (marker != null or readFence(self.source, range) != null) return null;
            }
        }
        return null;
    }

    fn displayMath(self: *Parser, i: usize, limit: usize, parent: usize, start: DisplayStart) !?usize {
        const single = start.payload != null;
        const last = if (single) i else (try self.displayEnd(i, limit, start.form)) orelse return null;
        const closing = if (single) start.tail.? else trim(self.source, self.lines.items[last].visible);
        const payload = if (single) start.payload.? else if (last > i + 1)
            rr(self.lines.items[i + 1].visible.start, self.lines.items[last - 1].visible.end)
        else
            rr(start.opener.end, start.opener.end);
        const id = try self.add(.{
            .kind = .math_block,
            .range = rr(start.opener.start, self.lines.items[last].raw.end),
            .content = payload,
            .parent = parent,
            .syntax = .{ .opening = start.opener, .closing = closing },
        });
        for (self.lines.items[i .. last + 1], i..) |*line, at| {
            line.block = id;
            line.role = if (single) .math_body else if (at == i) .math_open else if (at == last) .math_close else .math_body;
        }
        try self.attachDisplayMath(id, start.form, i + 1, last, start.payload);
        return last + 1;
    }

    fn fenced(self: *Parser, i: usize, limit: usize, parent: usize, opening: Fence) !usize {
        var closing: ?Fence = null;
        var end = i + 1;
        while (end < limit) : (end += 1) {
            if (self.lines.items[end].lazy_continuation) break;
            const next = self.lines.items[end].visible;
            try self.spend(next.len());
            if (readFence(self.source, next)) |fence| if (fence.marker == opening.marker and fence.count >= opening.count and fence.info.len() == 0) {
                closing = fence;
                break;
            };
        }
        const next = if (closing != null) end + 1 else end;
        const content = if (end > i + 1)
            rr(self.lines.items[i + 1].visible.start, self.lines.items[end - 1].raw.end)
        else
            rr(self.lines.items[i].raw.end, self.lines.items[i].raw.end);
        const id = try self.add(.{
            .kind = .fenced_code,
            .range = rr(self.lines.items[i].visible.start, self.lines.items[next - 1].raw.end),
            .content = content,
            .parent = parent,
            .info = if (opening.info.len() == 0) null else opening.info,
            .syntax = .{ .opening = opening.marker_range, .closing = if (closing) |value| value.marker_range else null },
        });
        self.lines.items[i].role = .fence_open;
        self.lines.items[i].block = id;
        for (self.lines.items[i + 1 .. end]) |*line| {
            line.role = .fence_body;
            line.block = id;
            line.visible = stripIndent(self.source, line.visible, opening.indent);
        }
        if (closing != null) {
            self.lines.items[end].role = .fence_close;
            self.lines.items[end].block = id;
            // Keep the code-fence node/roles while the product only presents
            // literal source; the formula metadata gives future rendering an
            // unambiguous purpose without removing working code controls.
            if (std.ascii.eqlIgnoreCase(opening.info.text(self.source), "math")) try self.attachDisplayMath(id, .fenced_math, i + 1, end, null);
        }
        // The synthetic final physical line must still exist after a terminal EOL.
        return next;
    }

    fn indented(self: *Parser, i: usize, limit: usize, parent: usize) !usize {
        var end = i + 1;
        var last = end;
        while (end < limit) : (end += 1) {
            if (self.lines.items[end].lazy_continuation) break;
            const next = self.lines.items[end].visible;
            if (trim(self.source, next).len() == 0) continue;
            if (indentColumns(self.source, next) < 4) break;
            last = end + 1;
        }
        const outer = self.lineRange(i, last);
        const id = try self.add(.{ .kind = .indented_code, .range = outer, .content = outer, .parent = parent });
        for (self.lines.items[i..last]) |*line| {
            line.role = .fence_body;
            line.block = id;
            line.visible = stripIndent(self.source, line.visible, 4);
        }
        return last;
    }

    fn heading(self: *Parser, i: usize, parent: usize, fields: Heading) !void {
        const line = &self.lines.items[i];
        const id = try self.add(.{
            .kind = .heading,
            .range = line.visible,
            .content = fields.content,
            .parent = parent,
            .heading_level = fields.level,
            .syntax = .{ .opening = fields.opening, .closing = fields.closing },
        });
        line.block = id;
        line.visible = fields.content;
        try self.inlineLine(i, fields.content, id);
    }

    fn interrupts(self: *const Parser, range: Range) bool {
        if (readAtx(self.source, range) != null or
            readFence(self.source, range) != null or
            quotePrefix(self.source, range) != null or
            thematic(self.source, range) or
            (indentColumns(self.source, range) <= 3 and
                std.mem.startsWith(u8, trim(self.source, range).text(self.source), "<!--"))) return true;
        if (listMarker(self.source, range)) |marker| return (marker.number == null or marker.number == 1) and marker.content.len() != 0;
        return false;
    }

    fn flow(self: *Parser, first: usize, limit: usize, parent: usize, depth: usize) anyerror!usize {
        if (depth > self.limits.max_depth) return error.MarkdownDepthLimit;
        var i = first;
        while (i < limit) {
            if (self.keyboard) |probe| {
                if ((probe.purpose != .continue_markup or depth == 0) and i > probe.line) break;
            }
            if (self.lines.items[i].lazy_continuation) break;
            const range = self.lines.items[i].visible;
            try self.spend(range.len() + 1);
            const compact = trim(self.source, range);
            if (compact.len() == 0) {
                if (first == i and self.nodes.items[parent].kind == .list_item) {
                    // Empty items still need a semantic anchor so Enter can
                    // remove the marker without creating a second blank item.
                    self.lines.items[i].block = parent;
                } else {
                    self.lines.items[i].role = .blank;
                    if (self.nodes.items[parent].kind == .block_quote)
                        self.lines.items[i].block = parent;
                }
                i += 1;
                continue;
            }
            if (indentColumns(self.source, range) >= 4) {
                i = try self.indented(i, limit, parent);
                continue;
            }
            if (readFence(self.source, range)) |open| {
                i = try self.fenced(i, limit, parent, open);
                continue;
            }
            if (self.displayStart(range)) |start| if (try self.displayMath(i, limit, parent, start)) |next| {
                i = next;
                continue;
            };
            if (readAtx(self.source, range)) |data| {
                try self.heading(i, parent, data);
                i += 1;
                continue;
            }
            if (quotePrefix(self.source, range) != null) {
                i = try self.quote(i, limit, parent, depth);
                continue;
            }
            if (thematic(self.source, range)) {
                const id = try self.add(.{ .kind = .thematic_break, .range = range, .content = rr(range.end, range.end), .parent = parent, .syntax = .{ .opening = compact } });
                self.lines.items[i].block = id;
                i += 1;
                continue;
            }
            if (listMarker(self.source, range)) |marker| {
                i = try self.list(i, limit, parent, depth, marker);
                continue;
            }
            if (try self.definition(i, limit, parent)) |next| {
                i = next;
                continue;
            }
            if (std.mem.startsWith(u8, compact.text(self.source), "<!--")) {
                var end = i;
                while (end < limit) : (end += 1) {
                    if (self.lines.items[end].lazy_continuation) break;
                    const part = self.lines.items[end].visible;
                    try self.spend(part.len());
                    if (std.mem.indexOf(u8, part.text(self.source), "-->") != null) {
                        end += 1;
                        break;
                    }
                }
                const outer = self.lineRange(i, end);
                const id = try self.add(.{ .kind = .html_block, .range = outer, .content = outer, .parent = parent });
                for (self.lines.items[i..end]) |*line| line.block = id;
                i = end;
                continue;
            }
            if (i + 1 < limit) if (try self.table(i, limit, parent)) |next| {
                i = next;
                continue;
            };
            i = try self.paragraph(i, limit, parent);
        }
        return i;
    }

    fn paragraph(self: *Parser, i: usize, limit: usize, parent: usize) anyerror!usize {
        var end = i + 1;
        var underline: ?u3 = null;
        while (end < limit) : (end += 1) {
            const next = self.lines.items[end].visible;
            try self.spend(next.len() + 1);
            if (trim(self.source, next).len() == 0) break;
            if (!self.lines.items[end].lazy_continuation) {
                if (setext(self.source, next)) |level| {
                    underline = level;
                    break;
                }
            }
            if (self.interrupts(next)) break;
            if (!self.lines.items[end].lazy_continuation) if (self.displayStart(next)) |start| {
                if (start.payload != null or (try self.displayEnd(end, limit, start.form)) != null) break;
            };
        }
        const content = self.lineRange(i, end);
        const start = self.lines.items[i].visible.start;
        const outer = rr(start, if (underline != null) self.lines.items[end].content.end else content.end);
        const id = try self.add(.{
            .kind = if (underline != null) .heading else .paragraph,
            .range = outer,
            .content = content,
            .parent = parent,
            .heading_level = underline orelse 0,
            .syntax = .{ .closing = if (underline != null) self.lines.items[end].visible else null },
        });
        for (i..end) |line| self.lines.items[line].block = id;
        if (self.keyboard == null) {
            if (end - i > 1 and self.hasSpanningMarkup(i, end)) {
                try self.multilineInlines(i, end, id);
            } else for (i..end) |line| {
                var visible = self.lines.items[line].visible;
                var hard = false;
                if (line + 1 < end) {
                    const cleaned = trim(self.source, visible);
                    if (visible.end - cleaned.end >= 2 and self.source[visible.end - 1] == ' ' and self.source[visible.end - 2] == ' ') {
                        visible.end = cleaned.end;
                        hard = true;
                    } else if (visible.len() != 0 and self.source[visible.end - 1] == '\\' and !escapedAt(self.source, visible.end - 1, visible.start)) {
                        visible.end -= 1;
                        hard = true;
                    }
                }
                try self.inlineLine(line, visible, id);
                if (line + 1 < end) {
                    const eol = self.lines.items[line].raw.end;
                    const marker = rr(visible.end, eol);
                    _ = try self.add(.{ .kind = if (hard) .hard_break else .soft_break, .range = marker, .content = marker, .parent = id });
                    self.lines.items[line].inline_end = self.nodes.items.len;
                }
            }
        }
        if (underline != null) {
            self.lines.items[end].block = id;
            self.lines.items[end].role = .heading_underline;
            return end + 1;
        }
        return end;
    }

    const LogicalSegment = struct {
        start: usize,
        original: Range,
        raw_end: usize,
    };

    fn hasSpanningMarkup(self: *Parser, first: usize, end: usize) bool {
        // Preserve the original no-copy path for ordinary multiline prose.
        for (self.lines.items[first..end]) |line| {
            if (std.mem.indexOfAny(u8, line.visible.text(self.source), "*_~\x60[") != null) return true;
        }
        return false;
    }

    fn segmentAt(segments: []const LogicalSegment, logical: usize) usize {
        var lo: usize = 0;
        var hi: usize = segments.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (segments[mid].start <= logical) lo = mid else hi = mid;
        }
        return lo;
    }

    fn originalBoundary(segments: []const LogicalSegment, logical: usize, trailing: bool) usize {
        const index = segmentAt(segments, logical);
        const found = segments[index];
        // At a virtual line seam the prior byte belongs to CR/LF; the
        // following byte is after all quote/list structure. Keep this
        // difference instead of letting a delimiter absorb the prefix.
        if (trailing and logical == found.start and index != 0) return segments[index - 1].raw_end;
        return found.original.start + @min(logical - found.start, found.original.len());
    }

    fn originalRange(segments: []const LogicalSegment, input: Range) Range {
        const start = originalBoundary(segments, input.start, false);
        return rr(start, if (input.start == input.end) start else originalBoundary(segments, input.end, true));
    }

    fn toOriginalNode(segments: []const LogicalSegment, node: *Node) void {
        node.range = originalRange(segments, node.range);
        node.content = originalRange(segments, node.content);
        if (node.syntax.opening) |spelling| node.syntax.opening = originalRange(segments, spelling);
        if (node.syntax.closing) |spelling| node.syntax.closing = originalRange(segments, spelling);
        if (node.destination) |spelling| node.destination = originalRange(segments, spelling);
        if (node.title) |spelling| node.title = originalRange(segments, spelling);
    }

    fn multilineInlines(self: *Parser, first: usize, end: usize, parent: usize) !void {
        const original = self.source;
        self.scratch_text.clearRetainingCapacity();
        self.scratch_segments.clearRetainingCapacity();
        for (self.lines.items[first..end], first..) |line, physical| {
            try self.spend(line.visible.len() + 1);
            try self.scratch_segments.append(self.scratch_allocator, .{
                .start = self.scratch_text.items.len,
                .original = line.visible,
                .raw_end = line.raw.end,
            });
            try self.scratch_text.appendSlice(self.scratch_allocator, line.visible.text(original));
            if (physical + 1 < end) try self.scratch_text.append(self.scratch_allocator, '\n');
        }
        const first_node = self.nodes.items.len;
        const first_reference = self.references.items.len;
        const first_formula = self.formulas.items.len;
        {
            self.source = self.scratch_text.items;
            self.logical_inlines = true;
            defer {
                self.logical_inlines = false;
                self.source = original;
            }
            try self.inlines(rr(0, self.source.len), parent, 0, false);
        }
        const segments = self.scratch_segments.items;
        const offsets = &self.scratch_offsets;
        // Count view hits before storing. Index only overlapping spans, never
        // give a row a contiguous slice reaching distant unrelated leaves.
        try offsets.resize(self.scratch_allocator, end - first + 1);
        @memset(offsets.items, 0);
        for (self.nodes.items[first_node..]) |*node| {
            const from = segmentAt(segments, node.range.start);
            const through = segmentAt(segments, if (node.range.len() != 0) node.range.end - 1 else node.range.end);
            try self.spend(through - from + 1);
            for (offsets.items[from + 1 .. through + 2]) |*count| count.* += 1;
            toOriginalNode(segments, node);
        }
        for (self.references.items[first_reference..]) |*use| use.label = originalRange(segments, use.label);
        for (self.formulas.items[first_formula..]) |*formula| for (@constCast(formula.parts)) |*part| {
            // Formula parts are still owned by the building arena here.
            part.source = originalRange(segments, part.source);
        };
        for (1..offsets.items.len) |index| offsets.items[index] += offsets.items[index - 1];
        const count = offsets.getLast();
        if (count > self.limits.max_projection_indices -| self.projection_indices) return error.MarkdownProjectionLimit;
        self.projection_indices += count;
        const indices = try self.a.alloc(usize, count);
        for (self.lines.items[first..end], 0..) |*line, index| line.inline_sparse = indices[offsets.items[index]..offsets.items[index + 1]];
        for (self.nodes.items[first_node..], first_node..) |node, index| {
            const from = self.physicalInBlock(first, end, node.range.start);
            const through = self.physicalInBlock(first, end, if (node.range.len() != 0) node.range.end - 1 else node.range.end);
            for (offsets.items[from .. through + 1]) |*write| {
                indices[write.*] = index;
                write.* += 1;
            }
        }
    }

    fn physicalInBlock(self: *const Parser, first: usize, end: usize, position: usize) usize {
        var lo: usize = first;
        var hi: usize = end;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.lines.items[mid].raw.start <= position) lo = mid else hi = mid;
        }
        return lo - first;
    }

    fn inlineLine(self: *Parser, line: usize, visible: Range, node: usize) !void {
        if (self.keyboard != null) return;
        const existing = self.lines.items[line].first_inline;
        const begin = self.nodes.items.len;
        try self.inlines(visible, node, 0, false);
        if (existing == null and begin < self.nodes.items.len) self.lines.items[line].first_inline = begin;
        if (begin < self.nodes.items.len or existing != null) self.lines.items[line].inline_end = self.nodes.items.len;
    }

    fn table(self: *Parser, i: usize, limit: usize, parent: usize) anyerror!?usize {
        const header = self.lines.items[i].visible;
        if (std.mem.indexOfScalar(u8, header.text(self.source), '|') == null) return null;
        if (self.lines.items[i + 1].lazy_continuation) return null;
        const delimiter = self.lines.items[i + 1].visible;
        if (indentColumns(self.source, delimiter) > 3) return null;
        const delim_text = delimiter.text(self.source);
        if (std.mem.indexOfNone(u8, delim_text, "|:- \t") != null) return null;
        const header_count = countCells(self.source, header);
        const delimiter_count = countCells(self.source, delimiter);
        if (header_count == 0 or header_count != delimiter_count) return null;
        if (header_count > self.limits.max_table_columns) return error.MarkdownTableColumnLimit;
        var alignment_scratch: [(Limits{}).max_table_columns]Alignment = undefined;
        // Full parse may accept an explicitly increased column cap.
        const alignments = if (delimiter_count <= alignment_scratch.len)
            alignment_scratch[0..delimiter_count]
        else
            try self.a.alloc(Alignment, delimiter_count);
        var delimiters = CellIterator.init(self.source, delimiter);
        for (alignments) |*alignment| alignment.* = tableAlignment(delimiters.next().?.text(self.source)) orelse return null;

        var end = i + 2;
        while (end < limit) : (end += 1) {
            // Return needs the header's separator; Tab can additionally jump
            // across it to the first data row. No key uses rows beyond that.
            if (self.keyboard) |probe| if (probe.purpose != .continue_markup and end > probe.line + 2) break;
            if (self.lines.items[end].lazy_continuation) break;
            const next = self.lines.items[end].visible;
            try self.spend(next.len() + 1);
            if (trim(self.source, next).len() == 0 or self.interrupts(next)) break;
        }
        if (self.keyboard) |probe| if (probe.line < i or probe.line >= end) return end;
        const range = self.lineRange(i, end);
        const id = try self.add(.{ .kind = .table, .range = range, .content = range, .parent = parent });
        for (i..end) |line| {
            if (line == i + 1) {
                self.lines.items[line].block = id;
                self.lines.items[line].role = .table_delimiter;
                continue;
            }
            if (self.keyboard) |probe| if (line != i and line + 1 < probe.line) continue;
            const row_range = self.lines.items[line].visible;
            const row = try self.add(.{ .kind = .table_row, .range = row_range, .content = row_range, .parent = id, .header = line == i });
            self.lines.items[line].block = row;
            var cells = CellIterator.init(self.source, row_range);
            for (alignments) |alignment| {
                const cell_range = cells.next() orelse rr(row_range.end, row_range.end);
                const cell = try self.add(.{ .kind = .table_cell, .range = cell_range, .content = cell_range, .parent = row, .alignment = alignment, .header = line == i });
                try self.inlineLine(line, cell_range, cell);
            }
        }
        return end;
    }

    fn definition(self: *Parser, i: usize, limit: usize, parent: usize) anyerror!?usize {
        const source = self.source;
        const range = trim(source, self.lines.items[i].visible);
        if (range.len() == 0 or source[range.start] != '[') return null;
        const parsed_label = (try self.definitionLabel(i, limit, range.start)) orelse return null;
        const label = parsed_label.range;
        // Footnotes are not link definitions. Keep the definition visible, and
        // do not absorb a real link definition on the following line.
        if (isFootnoteLabel(label.text(source))) return try self.paragraph(i, i + 1, parent);
        const key = parsed_label.key;
        var line = parsed_label.line;
        const label_line = trim(source, self.lines.items[line].visible);
        var start = skipSpaces(source, parsed_label.after_colon, label_line.end);
        if (start == label_line.end) {
            if (line + 1 >= limit or self.lines.items[line + 1].lazy_continuation) return null;
            line += 1;
            start = self.lines.items[line].visible.start;
        }
        const dest_line = trim(source, self.lines.items[line].visible);
        start = skipSpaces(source, start, dest_line.end);
        const parsed_destination = (try self.destination(start, dest_line.end, false)) orelse return null;
        var title: ?Range = null;
        const tail_start = skipSpaces(source, parsed_destination.end, dest_line.end);
        if (tail_start != dest_line.end) {
            if (tail_start == parsed_destination.end) return null;
            const parsed_title = (try self.readTitle(tail_start, dest_line.end)) orelse return null;
            if (skipSpaces(source, parsed_title.end, dest_line.end) != dest_line.end) return null;
            title = parsed_title.range;
        } else if (line + 1 < limit and !self.lines.items[line + 1].lazy_continuation) {
            const next_range = trim(source, self.lines.items[line + 1].visible);
            if (try self.readTitle(next_range.start, next_range.end)) |parsed_title| {
                if (skipSpaces(source, parsed_title.end, next_range.end) == next_range.end) {
                    title = parsed_title.range;
                    line += 1;
                }
            }
        }
        if (self.definitions.items.len >= self.limits.max_references) return error.MarkdownReferenceLimit;
        const outer = rr(self.lines.items[i].visible.start, self.lines.items[line].raw.end);
        const id = try self.add(.{
            .kind = .link_definition,
            .range = outer,
            .content = label,
            .parent = parent,
            .destination = parsed_destination.range,
            .title = title,
        });
        if (self.keyboard == null) {
            const index = self.definitions.items.len;
            try self.definitions.append(self.a, .{ .node = id, .range = outer, .label = label, .destination = parsed_destination.range, .title = title, .key = key });
            const winner = try self.winners.getOrPut(self.a, key);
            if (!winner.found_existing) winner.value_ptr.* = index;
        }
        for (self.lines.items[i .. line + 1]) |*physical| {
            physical.block = id;
            physical.role = .reference_definition;
        }
        return line + 1;
    }

    const DefinitionLabel = struct { range: Range, key: []const u8, line: usize, after_colon: usize };

    fn definitionLabel(self: *Parser, first: usize, limit: usize, opening: usize) !?DefinitionLabel {
        // Normalization operates on logical lines. A nested quote/list prefix
        // is not part of a multiline label, but the label's source range
        // still covers the literal CRLF and prefix from the original note.
        const room = 3996;
        var value: [room]u8 = undefined;
        var len: usize = 0;
        var start = opening + 1;
        for (first..limit) |line| {
            if (self.lines.items[line].lazy_continuation) return null;
            const end = self.lines.items[line].visible.end;
            if (line != first and trim(self.source, rr(start, end)).len() == 0) return null;
            var pos = start;
            while (pos < end) : (pos += 1) {
                try self.spend(1);
                const c = self.source[pos];
                if (c == '\\' and pos + 1 < end and std.ascii.isPunctuation(self.source[pos + 1])) {
                    if (room - len < 2) return null;
                    value[len..][0..2].* = self.source[pos..][0..2].*;
                    len += 2;
                    pos += 1;
                    continue;
                }
                if (c == '[') return null;
                if (c == ']') {
                    if (pos + 1 >= end or self.source[pos + 1] != ':') return null;
                    const key = try normalizeLabel(self.a, value[0..len]) orelse return null;
                    return .{ .range = rr(opening + 1, pos), .key = key, .line = line, .after_colon = pos + 2 };
                }
                if (len >= room) return null;
                value[len] = c;
                len += 1;
            }
            if (line + 1 == limit or len >= room) return null;
            value[len] = ' ';
            len += 1;
            start = self.lines.items[line + 1].visible.start;
        }
        return null;
    }

    fn labelEnd(self: *Parser, opening: usize, limit: usize, allow_nested: bool) !?usize {
        var i = opening + 1;
        var level: usize = 0;
        // At most 999 Unicode scalar values per reference label. A UTF-8
        // candidate cannot exceed 4× that many bytes. Account for repeated
        // label scans on malformed input against the whole parse budget.
        const end = @min(limit, i +| if (allow_nested) @as(usize, 16 * 1024) else 3997);
        while (i < end) : (i += 1) {
            try self.spend(1);
            const c = self.source[i];
            if (c == '\\' and i + 1 < end and std.ascii.isPunctuation(self.source[i + 1])) {
                i += 1;
                continue;
            }
            if (c == '[') {
                if (!allow_nested) return null;
                level += 1;
            } else if (c == ']') {
                if (level == 0) return i;
                level -= 1;
            }
        }
        return null;
    }

    fn destination(self: *Parser, start: usize, end: usize, inline_link: bool) !?PositionedRange {
        if (start == end) return null;
        var i = start;
        if (self.source[i] == '<') {
            i += 1;
            while (i < end) : (i += 1) {
                try self.spend(1);
                const c = self.source[i];
                if (c == '\\' and i + 1 < end and std.ascii.isPunctuation(self.source[i + 1])) {
                    i += 1;
                    continue;
                }
                if (c == '>') return .{ .range = rr(start + 1, i), .end = i + 1 };
                if (c == '<' or c == '\n' or c == '\r') return null;
            }
            return null;
        }
        var depth: usize = 0;
        while (i < end) : (i += 1) {
            try self.spend(1);
            const c = self.source[i];
            if (c == '\\' and i + 1 < end and std.ascii.isPunctuation(self.source[i + 1])) {
                i += 1;
                continue;
            }
            if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) break;
            if (c == '(') depth += 1;
            if (c == ')') {
                if (depth == 0) {
                    if (!inline_link) return null;
                    break;
                }
                depth -= 1;
            }
        }
        if (i == start or depth != 0) return null;
        return .{ .range = rr(start, i), .end = i };
    }

    fn readTitle(self: *Parser, start: usize, end: usize) !?PositionedRange {
        if (start == end) return null;
        const opener = self.source[start];
        if (opener != '"' and opener != '\'' and opener != '(') return null;
        const closer: u8 = if (opener == '(') ')' else opener;
        var i = start + 1;
        while (i < end) : (i += 1) {
            try self.spend(1);
            if (self.source[i] == '\\' and i + 1 < end and std.ascii.isPunctuation(self.source[i + 1])) {
                i += 1;
                continue;
            }
            if (self.source[i] == closer) return .{ .range = rr(start + 1, i), .end = i + 1 };
            if (opener == '(' and self.source[i] == '(') return null;
        }
        return null;
    }

    fn inlineTail(self: *Parser, opening: usize, end: usize) !?LinkTail {
        const source = self.source;
        const start = skipSpaces(source, opening + 1, end);
        if (start == end) return null;
        if (source[start] == ')') return .{ .destination = rr(start, start), .title = null, .end = start + 1 };
        const link = (try self.destination(start, end, true)) orelse return null;
        const tail = skipSpaces(source, link.end, end);
        if (tail < end and source[tail] == ')') return .{ .destination = link.range, .title = null, .end = tail + 1 };
        if (tail == link.end) return null;
        const parsed_title = (try self.readTitle(tail, end)) orelse return null;
        const close = skipSpaces(source, parsed_title.end, end);
        if (close == end or source[close] != ')') return null;
        return .{ .destination = link.range, .title = parsed_title.range, .end = close + 1 };
    }

    fn inlineLink(self: *Parser, first: usize, opening: usize, limit: usize, parent: usize, depth: usize) anyerror!?usize {
        const close = (try self.labelEnd(opening, limit, true)) orelse return null;
        const display = rr(opening + 1, close);
        const image = first != opening;
        var end = close + 1;
        if (end < limit and self.source[end] == '(') {
            if (try self.inlineTail(end, limit)) |tail| {
                const id = try self.add(.{
                    .kind = if (image) .image else .link,
                    .range = rr(first, tail.end),
                    .content = display,
                    .parent = parent,
                    .destination = tail.destination,
                    .title = tail.title,
                    .syntax = .{ .opening = rr(first, display.start), .closing = rr(close, tail.end) },
                });
                try self.inlines(display, id, depth + 1, true);
                return tail.end;
            }
        }
        // A bare footnote marker stays selectable source, not a reference
        // whose label or brackets could disappear. Explicit ordinary links
        // still work, including [^text](url) and [^text][doc].
        if (!image and isFootnoteLabel(display.text(self.source)) and (end == limit or
            self.source[end] != '[' or std.mem.startsWith(u8, self.source[end..limit], "[^")))
        {
            try self.textRun(parent, first, end);
            return end;
        }
        var label = display;
        if (end < limit and self.source[end] == '[') if (try self.labelEnd(end, limit, false)) |label_end| {
            if (label_end > end + 1) label = rr(end + 1, label_end);
            end = label_end + 1;
        };
        const key = try normalizeLabel(self.a, label.text(self.source)) orelse return null;
        if (self.references.items.len >= self.limits.max_references) return error.MarkdownReferenceLimit;
        const use_index = self.references.items.len;
        const id = try self.add(.{
            .kind = if (image) .reference_image else .reference_link,
            .range = rr(first, end),
            .content = display,
            .parent = parent,
            .reference = use_index,
            .syntax = .{ .opening = rr(first, display.start), .closing = rr(close, end) },
        });
        try self.references.append(self.a, .{ .node = id, .label = label, .key = key });
        try self.inlines(display, id, depth + 1, true);
        return end;
    }

    fn runEnd(self: *Parser, start: usize, limit: usize) !usize {
        const marker = self.source[start];
        var end = start + 1;
        while (end < limit and self.source[end] == marker) : (end += 1) try self.spend(1);
        return end;
    }

    fn inlineCodeEnd(self: *Parser, start: usize, limit: usize, count: usize) !?usize {
        var i = start;
        while (i < limit) {
            try self.spend(1);
            if (self.source[i] != '`') {
                i += 1;
                continue;
            }
            const end = try self.runEnd(i, limit);
            if (end - i == count) return i;
            i = end;
        }
        return null;
    }

    fn inlineMarkEnd(self: *Parser, position: usize, limit: usize, marker: u8, count: usize, outer: usize, initial_end: usize, from: usize, in_link: bool) !?usize {
        const source = self.source;
        const original = initial_end - outer;
        const outer_facing = delimiterFacing(source, from, outer, initial_end, limit, marker);
        var pending: [64]usize = undefined;
        var pending_len: usize = 0;
        if (outer + count < initial_end) {
            pending[0] = initial_end - (outer + count);
            pending_len = 1;
        }
        var i = @max(position, initial_end);
        while (i < limit) {
            try self.spend(1);
            if (!in_link) if (try self.inlineMathCandidate(i, rr(from, limit))) |formula| {
                i = formula.outer.end;
                continue;
            };
            if (source[i] == '<') if (try self.opaqueInlineEnd(i, limit)) |end| {
                i = end;
                continue;
            };
            if (source[i] == '\\' and i + 1 < limit and std.ascii.isPunctuation(source[i + 1])) {
                i += 2;
                continue;
            }
            if (source[i] == '\x60') {
                const open_end = try self.runEnd(i, limit);
                if (try self.inlineCodeEnd(open_end, limit, open_end - i)) |close| {
                    i = close + (open_end - i);
                    continue;
                }
                i = open_end;
                continue;
            }
            // An explicit link brackets its entire label and destination;
            // delimiter runs inside it cannot close an enclosing mark.
            if (source[i] == '[') {
                if (try self.labelEnd(i, limit, true)) |close| {
                    if (close + 1 < limit and source[close + 1] == '(') {
                        if (try self.inlineTail(close + 1, limit)) |tail| {
                            i = tail.end;
                            continue;
                        }
                    }
                }
            }
            if (source[i] != marker) {
                i += 1;
                continue;
            }
            const end = try self.runEnd(i, limit);
            const facing = delimiterFacing(source, from, i, end, limit, marker);
            if (marker == '~' and end - i != 2) {
                i = end;
                continue;
            }
            var available = end - i;
            if (facing.close) {
                while (available > 0 and pending_len > 0) {
                    const last = pending_len - 1;
                    const take = if (marker == '~')
                        @as(usize, 2)
                    else
                        @min(@min(pending[last], available), 2);
                    pending[last] -= take;
                    available -= take;
                    if (pending[last] == 0) pending_len -= 1;
                }
                if (available >= count and pending_len == 0) {
                    const rule_three = marker != '~' and (outer_facing.close or facing.open) and
                        (original + end - i) % 3 == 0 and (original % 3 != 0 or (end - i) % 3 != 0);
                    const delimiter = end - available;
                    if (!rule_three and delimiter > position) return delimiter;
                }
            }
            if (facing.open and available != 0) {
                if (pending_len == pending.len) return error.MarkdownDepthLimit;
                pending[pending_len] = available;
                pending_len += 1;
            }
            i = end;
        }
        return null;
    }

    fn addText(self: *Parser, parent: usize, start: usize, end: usize) !void {
        if (end == start) return;
        const range = rr(start, end);
        _ = try self.add(.{ .kind = .text, .range = range, .content = range, .parent = parent });
    }

    fn textRun(self: *Parser, parent: usize, start: usize, end: usize) !void {
        if (!self.logical_inlines) return self.addText(parent, start, end);
        var next = start;
        while (std.mem.indexOfScalarPos(u8, self.source[0..end], next, '\n')) |newline| {
            var word_end = newline;
            var hard = false;
            if (newline - next >= 2 and self.source[newline - 1] == ' ' and self.source[newline - 2] == ' ') {
                word_end = trim(self.source, rr(next, newline)).end;
                hard = true;
            } else if (newline > next and self.source[newline - 1] == '\\' and !escapedAt(self.source, newline - 1, next)) {
                word_end -= 1;
                hard = true;
            }
            try self.addText(parent, next, word_end);
            const range = rr(word_end, newline + 1);
            _ = try self.add(.{ .kind = if (hard) .hard_break else .soft_break, .range = range, .content = range, .parent = parent });
            next = newline + 1;
        }
        return self.addText(parent, next, end);
    }

    fn codeTableEscapes(self: *Parser, parent: usize, range: Range) !void {
        var ancestor = self.nodes.items[parent].parent;
        while (ancestor) |id| {
            if (self.nodes.items[id].kind == .table_cell) break;
            ancestor = self.nodes.items[id].parent;
        }
        if (ancestor == null) return;
        // GFM accepts escaped pipes inside inline code in table cells,
        // even though ordinary code spans do not interpret backslashes.
        var scan = range.start;
        var literal = scan;
        while (scan < range.end) : (scan += 1) {
            try self.spend(1);
            if (self.source[scan] != '\\' or scan + 1 >= range.end or self.source[scan + 1] != '|') continue;
            try self.textRun(parent, literal, scan);
            _ = try self.add(.{
                .kind = .escape,
                .range = rr(scan, scan + 2),
                .content = rr(scan + 1, scan + 2),
                .parent = parent,
                .syntax = .{ .opening = rr(scan, scan + 1) },
            });
            scan += 1;
            literal = scan + 1;
        }
        if (literal != range.start) try self.textRun(parent, literal, range.end);
    }

    const AutoLink = struct { outer: Range, destination: Range, prefix: LinkPrefix = .none };

    fn angleAutolink(self: *Parser, start: usize, limit: usize) !?AutoLink {
        var end = start + 1;
        while (end < limit) : (end += 1) {
            try self.spend(1);
            const c = self.source[end];
            if (c == '>') break;
            if (c == '<' or std.ascii.isWhitespace(c) or std.ascii.isControl(c)) return null;
        }
        if (end == limit or end == start + 1) return null;
        const target = rr(start + 1, end);
        const value = target.text(self.source);
        if (isAngleUri(value)) return .{ .outer = rr(start, end + 1), .destination = target };
        if (isEmail(value)) return .{ .outer = rr(start, end + 1), .destination = target, .prefix = .mailto };
        return null;
    }

    fn bareAutolink(self: *Parser, start: usize, from: usize, limit: usize) !?AutoLink {
        const source = self.source;
        if (start > from and !std.ascii.isWhitespace(source[start - 1]) and
            std.mem.indexOfScalar(u8, "*_~(", source[start - 1]) == null) return null;
        const tail = source[start..limit];
        const prefix: LinkPrefix = if (std.mem.startsWith(u8, tail, "www."))
            .http
        else if (std.mem.startsWith(u8, tail, "https://") or std.mem.startsWith(u8, tail, "http://"))
            .none
        else
            return null;
        var end = start;
        while (end < limit and !std.ascii.isWhitespace(source[end]) and !std.ascii.isControl(source[end]) and source[end] != '<' and source[end] != '>') : (end += 1) try self.spend(1);
        while (end > start and std.mem.indexOfScalar(u8, "?!.,:*_~", source[end - 1]) != null) end -= 1;
        if (end == start) return null;
        if (source[end - 1] == ')') {
            var balance: isize = 0;
            for (source[start..end]) |c| {
                if (c == '(') balance += 1 else if (c == ')') balance -= 1;
            }
            while (balance < 0 and end > start and source[end - 1] == ')') : (balance += 1) end -= 1;
        }
        const host_start = if (prefix == .http) start else start + (if (tail[4] == 's') @as(usize, 8) else 7);
        if (end <= host_start) return null;
        const host_tail = source[host_start..end];
        const host_end = std.mem.indexOfAny(u8, host_tail, "/?#:") orelse host_tail.len;
        if (!validDomain(host_tail[0..host_end], true)) return null;
        const range = rr(start, end);
        return .{ .outer = range, .destination = range, .prefix = prefix };
    }

    /// Math is never discovered inside HTML attributes or a raw inline
    /// comment. No HTML is interpreted or executed; this only advances the
    /// Markdown lexer past a bounded opaque source spelling.
    fn opaqueInlineEnd(self: *Parser, open: usize, limit: usize) !?usize {
        const source = self.source;
        const raw = source[open..limit];
        const past = @min(limit, open + 4096);
        if (std.mem.startsWith(u8, raw, "<!--")) {
            if (std.mem.indexOfPos(u8, source[0..past], open + 4, "-->")) |end| {
                try self.spend(end + 3 - open);
                return end + 3;
            }
            return null;
        }
        var name = open + 1;
        if (name < past and source[name] == '/') name += 1;
        if (name == past or !std.ascii.isAlphabetic(source[name])) return null;
        var i = name + 1;
        while (i < past and (std.ascii.isAlphanumeric(source[i]) or source[i] == '-')) : (i += 1) {}
        if (i == past or (!horizontal(source[i]) and source[i] != '/' and source[i] != '>')) return null;
        var quote_byte: ?u8 = null;
        while (i < past) : (i += 1) {
            try self.spend(1);
            const byte = source[i];
            if (byte == '\r' or byte == '\n') return null;
            if (quote_byte) |active| {
                if (byte == active) quote_byte = null;
            } else switch (byte) {
                '\'', '"' => quote_byte = byte,
                '>' => return i + 1,
                '<' => return null,
                else => {},
            }
        }
        return null;
    }

    fn inlineMathCandidate(self: *Parser, start: usize, range: Range) !?InlineCandidate {
        const source = self.source;
        const tail = source[start..range.end];
        if (tail.len < 3 or (tail[0] != '$' and !std.mem.startsWith(u8, tail, "\\("))) return null;
        // Optional recognition has its own budget; repetitive dollars cannot
        // make the whole Markdown snapshot unusable. The math scanner counts
        // both successful and failed lookahead and stops at physical EOL.
        const readable = source[range.start..range.end];
        const position = start - range.start;
        const candidate = math.probeInline(readable, position, &self.math_probe_steps) orelse return null;
        const expression = rr(range.start + candidate.expression.start, range.start + candidate.expression.end);
        const payload = expression.text(source);
        // An earlier unmatched currency delimiter must not consume a code
        // span or explicit link before the Markdown lexer reaches it.
        if (std.mem.indexOfScalar(u8, payload, '`') != null or
            (std.mem.indexOfScalar(u8, payload, '[') != null and std.mem.indexOf(u8, payload, "](") != null)) return null;
        return .{
            .form = if (candidate.form == .dollar) .inline_dollar else .inline_latex,
            .outer = rr(start, range.start + candidate.outer.end),
            .expression = expression,
        };
    }

    fn inlines(self: *Parser, range: Range, parent: usize, depth: usize, in_link: bool) anyerror!void {
        if (depth > self.limits.max_depth) return error.MarkdownDepthLimit;
        const source = self.source;
        var i = range.start;
        var literal = i;
        while (i < range.end) {
            try self.spend(1);
            const marker = source[i];
            if (!in_link) if (try self.inlineMathCandidate(i, range)) |candidate| {
                try self.textRun(parent, literal, i);
                const expression = candidate.expression;
                const index = try self.compileMath(candidate.form, expression.text(source), &.{.{ .logical = rr(0, expression.len()), .source = expression }});
                if (index) |formula| {
                    const id = try self.add(.{
                        .kind = .math_inline,
                        .range = candidate.outer,
                        .content = expression,
                        .parent = parent,
                        .formula = formula,
                        .syntax = .{ .opening = rr(i, expression.start), .closing = rr(expression.end, candidate.outer.end) },
                    });
                    self.formulas.items[formula].node = id;
                } else {
                    // A complete but unsupported notation span stays byte-for-
                    // byte visible; no inner Markdown formatting consumes it.
                    try self.addText(parent, i, candidate.outer.end);
                }
                i = candidate.outer.end;
                literal = i;
                continue;
            };
            if (marker == '\\' and i + 1 < range.end and std.ascii.isPunctuation(source[i + 1])) {
                try self.textRun(parent, literal, i);
                _ = try self.add(.{ .kind = .escape, .range = rr(i, i + 2), .content = rr(i + 1, i + 2), .parent = parent, .syntax = .{ .opening = rr(i, i + 1) } });
                i += 2;
                literal = i;
                continue;
            }
            const auto: ?AutoLink = if (in_link)
                null
            else if (marker == '<')
                try self.angleAutolink(i, range.end)
            else if (marker == 'w' or marker == 'h')
                try self.bareAutolink(i, range.start, range.end)
            else
                null;
            if (auto) |link| {
                try self.textRun(parent, literal, i);
                _ = try self.add(.{
                    .kind = .link,
                    .range = link.outer,
                    .content = link.destination,
                    .parent = parent,
                    .destination = link.destination,
                    .link_prefix = link.prefix,
                    .syntax = .{
                        .opening = if (link.outer.start != link.destination.start) rr(link.outer.start, link.destination.start) else null,
                        .closing = if (link.outer.end != link.destination.end) rr(link.destination.end, link.outer.end) else null,
                    },
                });
                i = link.outer.end;
                literal = i;
                continue;
            }
            if (marker == '<') if (try self.opaqueInlineEnd(i, range.end)) |end| {
                i = end;
                continue;
            };
            if (marker == '`') {
                const start = try self.runEnd(i, range.end);
                const count = start - i;
                if (try self.inlineCodeEnd(start, range.end, count)) |close| {
                    try self.textRun(parent, literal, i);
                    const end = close + count;
                    var visible = rr(start, close);
                    const parts = visible.text(source);
                    const spans_rows = self.logical_inlines and std.mem.indexOfScalar(u8, parts, '\n') != null;
                    const code_whitespace = if (spans_rows) " \n" else " ";
                    if (parts.len > 1 and
                        std.mem.indexOfScalar(u8, code_whitespace, parts[0]) != null and
                        std.mem.indexOfScalar(u8, code_whitespace, parts[parts.len - 1]) != null and
                        std.mem.indexOfNone(u8, parts, code_whitespace) != null)
                    {
                        visible = rr(start + 1, close - 1);
                    }
                    const normalized: ?[]const u8 = if (spans_rows) norm: {
                        const body = try self.a.dupe(u8, visible.text(source));
                        for (body) |*c| if (c.* == '\n') {
                            c.* = ' ';
                        };
                        break :norm body;
                    } else null;
                    const code = try self.add(.{
                        .kind = .inline_code,
                        .range = rr(i, end),
                        .content = visible,
                        .parent = parent,
                        .normalized_literal = normalized,
                        .syntax = .{ .opening = rr(i, visible.start), .closing = rr(visible.end, end) },
                    });
                    try self.codeTableEscapes(code, visible);
                    i = end;
                    literal = i;
                } else i = start;
                continue;
            }
            if ((marker == '*' or marker == '_' or marker == '~') and i + 1 < range.end) {
                const start = try self.runEnd(i, range.end);
                const run_len = start - i;
                const count = if (marker == '~')
                    @as(usize, 2)
                else if (run_len == 3) @as(usize, 1) else @min(run_len, 2);
                if ((marker != '~' or run_len == 2) and delimiterFacing(source, range.start, i, start, range.end, marker).open) {
                    if (try self.inlineMarkEnd(i + count, range.end, marker, count, i, start, range.start, in_link)) |close| {
                        try self.textRun(parent, literal, i);
                        const end = close + count;
                        const content = rr(i + count, close);
                        const id = try self.add(.{
                            .kind = if (marker == '~') .strikethrough else if (count == 2) .strong else .emphasis,
                            .range = rr(i, end),
                            .content = content,
                            .parent = parent,
                            .syntax = .{ .opening = rr(i, content.start), .closing = rr(close, end) },
                        });
                        try self.inlines(content, id, depth + 1, in_link);
                        i = end;
                        literal = i;
                        continue;
                    }
                }
                i = start;
                continue;
            }
            const opening: ?usize = if (marker == '[' and !in_link)
                i
            else if (marker == '!' and i + 1 < range.end and source[i + 1] == '[')
                i + 1
            else
                null;
            if (opening) |bracket| {
                // Probe first so an invalid bracket does not produce fragmented
                // text nodes; roll the literal out before any child is added.
                if (try self.labelEnd(bracket, range.end, true)) |_| {
                    try self.textRun(parent, literal, i);
                    literal = i;
                    if (try self.inlineLink(i, bracket, range.end, parent, depth)) |next| {
                        i = next;
                        literal = next;
                        continue;
                    }
                }
            }
            i += 1;
        }
        try self.textRun(parent, literal, range.end);
    }
};

const PositionedRange = struct { range: Range, end: usize };

fn isFootnoteLabel(label: []const u8) bool {
    return label.len > 1 and label[0] == '^' and std.mem.findAny(u8, label[1..], " \t\r\n[]") == null;
}

fn isAngleUri(value: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return false;
    if (colon < 2 or colon > 32 or !std.ascii.isAlphabetic(value[0])) return false;
    for (value[1..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    return true;
}

fn validDomain(domain: []const u8, needs_dot: bool) bool {
    if (domain.len == 0 or domain.len > 255) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    var count: usize = 0;
    while (labels.next()) |part| {
        if (part.len == 0 or part.len > 63 or !std.ascii.isAlphanumeric(part[0]) or !std.ascii.isAlphanumeric(part[part.len - 1])) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        count += 1;
    }
    return !needs_dot or count >= 2;
}

fn isEmail(value: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, value, '@') orelse return false;
    if (at == 0) return false;
    for (value[0..at]) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_\x60{|}~-", c) == null) return false;
    }
    return validDomain(value[at + 1 ..], false);
}

fn taskMarker(source: []const u8, range: Range) ?Range {
    if (range.len() < 4) return null;
    const at = range.start;
    if (source[at] != '[' or source[at + 2] != ']' or !horizontal(source[at + 3])) return null;
    if (source[at + 1] != ' ' and source[at + 1] != 'x' and source[at + 1] != 'X') return null;
    return rr(at, at + 3);
}

fn escapedAt(source: []const u8, at: usize, minimum: usize) bool {
    var start = at;
    while (start > minimum and source[start - 1] == '\\') : (start -= 1) {}
    return (at - start) % 2 == 1;
}

const CellIterator = struct {
    source: []const u8,
    next_start: ?usize,
    end: usize,

    fn init(source: []const u8, raw: Range) CellIterator {
        const range = trim(source, raw);
        if (range.len() == 0) return .{ .source = source, .next_start = null, .end = range.end };
        const start = range.start + @intFromBool(source[range.start] == '|');
        const end = range.end - @intFromBool(range.end > start and source[range.end - 1] == '|' and !escapedAt(source, range.end - 1, start));
        return .{ .source = source, .next_start = start, .end = end };
    }

    fn next(self: *CellIterator) ?Range {
        const start = self.next_start orelse return null;
        var end = start;
        while (end < self.end) : (end += 1) {
            if (self.source[end] == '|' and !escapedAt(self.source, end, start)) break;
        }
        self.next_start = if (end < self.end) end + 1 else null;
        return trim(self.source, rr(start, end));
    }
};

fn countCells(source: []const u8, range: Range) usize {
    var result: usize = 0;
    var cells = CellIterator.init(source, range);
    while (cells.next()) |_| result += 1;
    return result;
}

fn tableAlignment(text: []const u8) ?Alignment {
    if (text.len == 0) return null;
    const left = text[0] == ':';
    const right = text[text.len - 1] == ':';
    const start: usize = @intFromBool(left);
    const end = text.len - @intFromBool(right);
    if (end <= start) return null;
    if (std.mem.indexOfNone(u8, text[start..end], "-") != null) return null;
    return if (left and right) .center else if (left) .left else if (right) .right else .none;
}

fn normalizeLabel(a: Allocator, input: []const u8) !?[]const u8 {
    if (input.len == 0 or input.len > 3996) return null;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var it = (std.unicode.Utf8View.initUnchecked(input)).iterator();
    var pending_space = false;
    var count: usize = 0;
    while (it.nextCodepoint()) |cp| {
        count += 1;
        if (count > 999) {
            result.deinit(a);
            return null;
        }
        if (cp <= 0x7f and labelWhitespace(@intCast(cp))) {
            pending_space = result.items.len != 0;
            continue;
        }
        if (pending_space) {
            try result.append(a, ' ');
            pending_space = false;
        }
        const folded = casefold.fold(cp);
        for (folded.points[0..folded.len]) |point| {
            var bytes: [4]u8 = undefined;
            const number = std.unicode.utf8Encode(point, &bytes) catch unreachable;
            try result.appendSlice(a, bytes[0..number]);
        }
    }
    if (result.items.len == 0) {
        result.deinit(a);
        return null;
    }
    return try result.toOwnedSlice(a);
}

fn pointAt(source: []const u8, index: usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(source[index]) catch unreachable;
    return std.unicode.utf8Decode(source[index..][0..len]) catch unreachable;
}

fn delimiterFacing(source: []const u8, from: usize, start: usize, end: usize, limit: usize, marker: u8) struct { open: bool, close: bool } {
    var previous = start;
    if (previous > from) {
        previous -= 1;
        while (previous > from and source[previous] & 0xc0 == 0x80) previous -= 1;
    }
    const before = if (start == from) @as(u21, ' ') else pointAt(source, previous);
    const after = if (end == limit) @as(u21, ' ') else pointAt(source, end);
    const before_space = casefold.whitespace(before);
    const after_space = casefold.whitespace(after);
    const before_punc = casefold.punctuation(before);
    const after_punc = casefold.punctuation(after);
    const left = !after_space and (!after_punc or before_space or before_punc);
    const right = !before_space and (!before_punc or after_space or after_punc);
    return .{
        .open = left and (marker != '_' or !right or before_punc),
        .close = right and (marker != '_' or !left or after_punc),
    };
}

const test_allocator = std.testing.allocator;

fn expectValidRanges(parsed: *const Parsed, source: []const u8) !void {
    for (parsed.nodes, 0..) |node, index| {
        try std.testing.expect(node.range.start <= node.range.end and node.range.end <= source.len);
        try std.testing.expect(node.range.start <= node.content.start and node.content.end <= node.range.end);
        try std.testing.expect(std.unicode.utf8ValidateSlice(node.range.text(source)));
        try std.testing.expect(std.unicode.utf8ValidateSlice(node.content.text(source)));
        if (node.parent) |parent| {
            try std.testing.expect(parent < index);
            const range = parsed.nodes[parent].range;
            try std.testing.expect(range.start <= node.range.start and node.range.end <= range.end);
        }
        if (node.first_child) |child| try std.testing.expectEqual(index, parsed.nodes[child].parent.?);
        if (node.next_sibling) |sibling| {
            try std.testing.expect(sibling > index);
            try std.testing.expectEqual(node.parent, parsed.nodes[sibling].parent);
        }
    }
    var cursor: usize = 0;
    for (parsed.lines) |line| {
        try std.testing.expectEqual(cursor, line.raw.start);
        try std.testing.expect(line.visible.start >= line.content.start and line.visible.end <= line.content.end);
        if (line.first_inline) |first| {
            try std.testing.expect(first < line.inline_end.?);
            try std.testing.expect(line.inline_end.? <= parsed.nodes.len);
        }
        cursor = line.raw.end;
    }
    try std.testing.expectEqual(source.len, cursor);
}

test "CRLF Setext heading and Chinese references retain exact original byte spans" {
    const original = "项目 🦤\r\n=======\r\n\r\n请看 [说明][guide]。\r\n\r\n[guide]: https://first.example \"甲\"\r\n[guide]: https://second.example\r\n";
    const mutable = try test_allocator.dupe(u8, original);
    defer test_allocator.free(mutable);
    var first = try parse(test_allocator, mutable, .{});
    defer first.deinit();
    try expectValidRanges(&first, mutable);
    try std.testing.expectEqualStrings(original, mutable);
    const heading_node = first.nodes[first.nodes[0].first_child.?];
    try std.testing.expectEqual(Kind.heading, heading_node.kind);
    try std.testing.expectEqual(@as(u3, 1), heading_node.heading_level);
    try std.testing.expectEqualStrings("项目 🦤", heading_node.content.text(original));
    try std.testing.expectEqualStrings("项目 🦤\r\n", first.lines[0].raw.text(original));
    try std.testing.expectEqualStrings("=======", heading_node.syntax.closing.?.text(original));
    try std.testing.expectEqual(@as(usize, 2), first.definitions.len);
    try std.testing.expectEqual(@as(usize, 1), first.references.len);
    const use = first.references[0];
    try std.testing.expectEqualStrings("guide", use.label.text(original));
    try std.testing.expectEqualStrings("说明", first.nodes[use.node].content.text(original));
    try std.testing.expectEqual(@as(usize, 0), use.definition.?);
    try std.testing.expectEqualStrings("https://first.example", first.linkDestination(use.node).?.text(original));

    const deleted = first.definitions[0].range;
    const changed = try std.mem.concat(test_allocator, u8, &.{ original[0..deleted.start], original[deleted.end..] });
    defer test_allocator.free(changed);
    var second = try parse(test_allocator, changed, .{});
    defer second.deinit();
    try expectValidRanges(&second, changed);
    try std.testing.expectEqual(first.nodes[use.node].range, second.nodes[second.references[0].node].range);
    try std.testing.expectEqualStrings("https://second.example", second.linkDestination(second.references[0].node).?.text(changed));
    const keys = try first.changedReferenceKeys(&second, test_allocator, original, changed);
    defer test_allocator.free(keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("guide", keys[0]);

    const edited_shadow = "项目 🦤\r\n=======\r\n\r\n请看 [说明][guide]。\r\n\r\n[guide]: https://first.example \"甲\"\r\n[guide]: https://elsewhere.example\r\n";
    var shadow = try parse(test_allocator, edited_shadow, .{});
    defer shadow.deinit();
    const no_change = try first.changedReferenceKeys(&shadow, test_allocator, original, edited_shadow);
    defer test_allocator.free(no_change);
    try std.testing.expectEqual(@as(usize, 0), no_change.len);
}

test "reference matching case folds Unicode and collapses label whitespace" {
    const source = "[去看看][Straße  Ü]、[Foo][]、[缺失]\n\n[STRASSE ü]: /折叠\n[FOO]: </a/b(c)> '标题'\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    try std.testing.expectEqual(@as(usize, 3), parsed.references.len);
    try std.testing.expectEqualStrings("strasse ü", parsed.references[0].key);
    try std.testing.expectEqualStrings("/折叠", parsed.linkDestination(parsed.references[0].node).?.text(source));
    try std.testing.expectEqualStrings("/a/b(c)", parsed.linkDestination(parsed.references[1].node).?.text(source));
    try std.testing.expectEqualStrings("标题", parsed.definitions[1].title.?.text(source));
    try std.testing.expect(parsed.references[2].definition == null);
}

test "unsupported footnotes stay visible without claiming adjacent link definitions" {
    const source = "See [^en][^中] and [doc].\r\n\r\n" ++
        "[^en]: word\r\n[^中]: 定义\r\n[doc]: https://example.test/docs\r\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    try std.testing.expectEqual(@as(usize, 1), parsed.definitions.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.references.len);
    try std.testing.expectEqualStrings("https://example.test/docs", parsed.linkDestination(parsed.references[0].node).?.text(source));
    for ([_]usize{ 2, 3 }) |line| {
        try std.testing.expectEqual(Kind.paragraph, parsed.nodes[parsed.lines[line].block.?].kind);
        try std.testing.expectEqual(.normal, parsed.lines[line].role);
    }
}

test "a definition is not read out of code, a comment, or an uninterrupted paragraph" {
    const source =
        "[guide]\n\n" ++
        "连续段落\n[guide]: /para\n\n" ++
        "    [guide]: /indented\n\n" ++
        "\x60\x60\x60\x60md\n[guide]: /code\n\x60\x60\x60\n" ++
        "\x60\x60\x60\x60\n\n" ++
        "<!--\n[guide]: /comment\n-->\n\n" ++
        "> [guide]: /active\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    try std.testing.expectEqual(@as(usize, 1), parsed.definitions.len);
    try std.testing.expectEqualStrings("/active", parsed.linkDestination(parsed.references[0].node).?.text(source));
    const code = parsed.nodes[parsed.lines[7].block.?];
    try std.testing.expectEqual(Kind.fenced_code, code.kind);
    try std.testing.expectEqualStrings("md", code.info.?.text(source));
}

test "GFM table preserves a quoted pipe, GFM column alignment, missing cells and caret ranges" {
    const source = "名 | 描述 | 数值\r\n:--- | :---: | ---:\r\n甲\\|乙 | **强调** | 42\r\n空格\r\n\r\n尾声";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const top = parsed.nodes[0].first_child.?;
    try std.testing.expectEqual(Kind.table, parsed.nodes[top].kind);
    const header = parsed.nodes[top].first_child.?;
    const body = parsed.nodes[header].next_sibling.?;
    const empty = parsed.nodes[body].next_sibling.?;
    const a = parsed.nodes[body].first_child.?;
    const b = parsed.nodes[a].next_sibling.?;
    const c = parsed.nodes[b].next_sibling.?;
    try std.testing.expectEqualStrings("甲\\|乙", parsed.nodes[a].content.text(source));
    try std.testing.expectEqual(Alignment.left, parsed.nodes[a].alignment);
    try std.testing.expectEqual(Alignment.center, parsed.nodes[b].alignment);
    try std.testing.expectEqual(Alignment.right, parsed.nodes[c].alignment);
    const escaped = parsed.nodes[parsed.nodes[a].first_child.?].next_sibling.?;
    try std.testing.expectEqual(Kind.escape, parsed.nodes[escaped].kind);
    try std.testing.expectEqualStrings("|", parsed.nodes[escaped].content.text(source));
    const empty_cell = parsed.nodes[parsed.nodes[empty].first_child.?].next_sibling.?;
    try std.testing.expectEqual(@as(usize, 0), parsed.nodes[empty_cell].range.len());
    try std.testing.expectEqual(body, parsed.blockAt(std.mem.indexOf(u8, source, "42").?).?);
    try std.testing.expectEqual(@as(usize, 1), parsed.lineAt(parsed.lines[0].raw.end).?);
}

test "containers preserve list task source without consuming nested structures" {
    const source = "> - [x] 检查\n>   - 子项\n> - 继续\n\n1. First\n2. Next\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const quote = parsed.nodes[0].first_child.?;
    const bullet = parsed.nodes[quote].first_child.?;
    const item_id = parsed.nodes[bullet].first_child.?;
    const item = parsed.nodes[item_id];
    try std.testing.expectEqual(Kind.block_quote, parsed.nodes[quote].kind);
    try std.testing.expectEqual(Kind.bullet_list, parsed.nodes[bullet].kind);
    try std.testing.expectEqualStrings("[x]", item.task_marker.?.text(source));
    try std.testing.expect(item.task_checked);
    const nested = parsed.nodes[item.first_child.?].next_sibling.?;
    try std.testing.expectEqual(Kind.bullet_list, parsed.nodes[nested].kind);
    const ordered = parsed.nodes[quote].next_sibling.?;
    try std.testing.expectEqual(@as(u32, 1), parsed.nodes[ordered].ordered_start.?);
}

test "all endings are preserved; invalid input and parser budgets fail explicitly" {
    const source = "甲\r\n乙\r\xc2\xa9\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    try std.testing.expectEqual(@as(usize, 4), parsed.lines.len);
    try std.testing.expectEqualStrings("乙\r", parsed.lines[1].raw.text(source));
    try std.testing.expectEqual(@as(usize, 3), parsed.lineAt(source.len).?);
    try std.testing.expect(parsed.lineAt(source.len + 1) == null);
    try std.testing.expectError(error.MarkdownInvalidUtf8, parse(test_allocator, "\x80", .{}));
    try std.testing.expectError(error.MarkdownSizeLimit, parse(test_allocator, source, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.MarkdownLineLimit, parse(test_allocator, source, .{ .max_lines = 3 }));
    try std.testing.expectError(error.MarkdownNodeLimit, parse(test_allocator, "# head", .{ .max_nodes = 2 }));
    try std.testing.expectError(error.MarkdownWorkLimit, parse(test_allocator, "**text**", .{ .max_scan_steps = 8 }));
    try std.testing.expectError(error.MarkdownDepthLimit, parse(test_allocator, ">>> 深", .{ .max_depth = 1 }));
    try std.testing.expectError(error.MarkdownReferenceLimit, parse(test_allocator, "[a]\n\n[a]: /1\n", .{ .max_references = 0 }));
    try std.testing.expectError(error.MarkdownTableColumnLimit, parse(test_allocator, "a | b\n- | -\n", .{ .max_table_columns = 1 }));
}

test "multiline definition label under a quote keeps byte range and ignores the quote prefixes in its key" {
    const source = "[查看][guide 中文]\r\n[guide 中文]\r\n\r\n> [\r\n>   guide\r\n>   中文\r\n> ]:\r\n>   /查看\r\n>   \"可选标题\"\r\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    try std.testing.expectEqual(@as(usize, 1), parsed.definitions.len);
    const d = parsed.definitions[0];
    try std.testing.expectEqualStrings("guide 中文", d.key);
    try std.testing.expectEqualStrings("\r\n>   guide\r\n>   中文\r\n> ", d.label.text(source));
    try std.testing.expectEqualStrings("可选标题", d.title.?.text(source));
    const first = parsed.firstReferenceForKey(d.key).?;
    try std.testing.expectEqualStrings("/查看", parsed.linkDestination(parsed.references[first].node).?.text(source));
    try std.testing.expectEqual(@as(usize, 1), parsed.references[first].next_same_key.?);
    try std.testing.expect(parsed.references[1].next_same_key == null);
}

test "adding the first definition invalidates all previously unresolved matching sites" {
    const source = "[using][Ref]\n\n[ref]\n\n[unrelated]\n";
    const defined = source ++ "\n[REF]: /target\n";
    var old = try parse(test_allocator, source, .{});
    defer old.deinit();
    var new = try parse(test_allocator, defined, .{});
    defer new.deinit();
    const keys = try old.changedReferenceKeys(&new, test_allocator, source, defined);
    defer test_allocator.free(keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    var site = new.firstReferenceForKey(keys[0]);
    var count: usize = 0;
    while (site) |index| {
        try std.testing.expect(old.references[index].definition == null);
        try std.testing.expectEqualStrings("/target", new.linkDestination(new.references[index].node).?.text(defined));
        site = new.references[index].next_same_key;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "generated mixed text keeps every range inside source and owning container" {
    const tokens = [_][]const u8{ "字", "🦤", " ", "\t", "\n", "\r", "\r\n", "-", ">", "(", ")", "[", "]", ":", "_", "*", "~", "\\", "\x60", "#", "=", "x", "1", "|", "\x22" };
    var storage: [1600]u8 = undefined;
    var random_state = std.Random.DefaultPrng.init(0x20261125);
    const random = random_state.random();
    for (0..600) |_| {
        var length: usize = 0;
        for (0..random.intRangeAtMost(usize, 4, 240)) |_| {
            const item = tokens[random.uintLessThan(usize, tokens.len)];
            @memcpy(storage[length..][0..item.len], item);
            length += item.len;
        }
        var parsed = try parse(test_allocator, storage[0..length], .{});
        defer parsed.deinit();
        try expectValidRanges(&parsed, storage[0..length]);
    }
}

test "same-marker nesting, Unicode punctuation and explicit link precedence" {
    const source = "*甲 **乙** 丙*、***丁***、（_戊_） [甲 *乙*](/x) *[甲*](/y)";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    var emphasis: usize = 0;
    var strong: usize = 0;
    var explicit_links: usize = 0;
    for (parsed.nodes) |node| {
        if (node.kind == .emphasis) {
            emphasis += 1;
            const content = node.content.text(source);
            try std.testing.expect(!std.mem.eql(u8, content, "[甲"));
        }
        if (node.kind == .strong) {
            strong += 1;
            try std.testing.expectEqual(Kind.emphasis, parsed.nodes[node.parent.?].kind);
        }
        if (node.kind == .link) explicit_links += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), emphasis);
    try std.testing.expectEqual(@as(usize, 2), strong);
    try std.testing.expectEqual(@as(usize, 2), explicit_links);
}

test "autolinks preserve syntax and destination, with no implicit authorization" {
    const source = "<https://example.org/a> <local@example.org> www.example.org/a(b)). rawhttps://example.org <file:///etc/hosts>";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const first = parsed.nodes[parsed.nodes[0].first_child.?].first_child.?;
    const item = parsed.nodes[first];
    try std.testing.expectEqual(Kind.link, item.kind);
    try std.testing.expectEqualStrings("https://example.org/a", item.destination.?.text(source));
    try std.testing.expectEqualStrings("<", item.syntax.opening.?.text(source));
    const second = parsed.nodes[item.next_sibling.?].next_sibling.?;
    try std.testing.expectEqual(LinkPrefix.mailto, parsed.nodes[second].link_prefix);
    const third = parsed.nodes[parsed.nodes[second].next_sibling.?].next_sibling.?;
    try std.testing.expectEqual(LinkPrefix.http, parsed.nodes[third].link_prefix);
    try std.testing.expectEqualStrings("www.example.org/a(b)", parsed.nodes[third].destination.?.text(source));
    const fourth = parsed.nodes[parsed.nodes[third].next_sibling.?].next_sibling.?;
    try std.testing.expectEqualStrings("file:///etc/hosts", parsed.nodes[fourth].destination.?.text(source));
    try std.testing.expect(parsed.nodes[fourth].next_sibling == null);
}

test "escaped pipe inside code span of a GFM table is a mapped escaped character" {
    const source = "| 表 |\n| -- |\n| \x60\\|\x60 |\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const table = parsed.nodes[0].first_child.?;
    const header = parsed.nodes[table].first_child.?;
    const row = parsed.nodes[header].next_sibling.?;
    const cell = parsed.nodes[row].first_child.?;
    const code = parsed.nodes[cell].first_child.?;
    const escaped = parsed.nodes[code].first_child.?;
    try std.testing.expectEqual(Kind.escape, parsed.nodes[escaped].kind);
    try std.testing.expectEqualStrings("\\|", parsed.nodes[escaped].range.text(source));
    try std.testing.expectEqualStrings("|", parsed.nodes[escaped].content.text(source));
}

test "background cancellation is checked before parsing and after a bounded work batch" {
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.MarkdownCancelled, parse(test_allocator, "# 无输出", .{ .cancel = &cancel }));
    cancel.store(false, .release);
    var parser: Parser = .{ .source = "", .a = test_allocator, .limits = .{ .cancel = &cancel }, .scan_steps = 4096 };
    try parser.spend(511);
    cancel.store(true, .release);
    try parser.spend(512);
    try std.testing.expectError(error.MarkdownCancelled, parser.spend(1));
}

test "a megabyte-scale source snapshot stays side-effect-free and unmapped syntax stops within work budget" {
    const line = "长文档 🦤 **强调**、[链接][文档]。\r\n\r\n";
    const definitions = "[文档]: https://example.org\r\n";
    const count = (1024 * 1024) / line.len;
    const source = try test_allocator.alloc(u8, count * line.len + definitions.len);
    defer test_allocator.free(source);
    for (0..count) |i| @memcpy(source[i * line.len ..][0..line.len], line);
    @memcpy(source[count * line.len ..], definitions);
    const before = std.hash.Wyhash.hash(0, source);
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(before, std.hash.Wyhash.hash(0, source));
    try std.testing.expectEqual(count, parsed.references.len);
    try std.testing.expectEqualStrings("https://example.org", parsed.linkDestination(parsed.references[count - 1].node).?.text(source));
    try std.testing.expectEqualStrings("\r\n", parsed.lines[parsed.lines.len - 2].raw.text(source)[definitions.len - 2 ..]);

    const bracket_barrage = try test_allocator.alloc(u8, 32 * 1024);
    defer test_allocator.free(bracket_barrage);
    @memset(bracket_barrage, '[');
    try std.testing.expectError(error.MarkdownWorkLimit, parse(test_allocator, bracket_barrage, .{ .max_scan_steps = 245 * 1024 }));
}

fn expectFlow(source: []const u8, expected: []const Kind) !void {
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    var cursor = parsed.nodes[0].first_child;
    for (expected) |kind| {
        const node = parsed.nodes[cursor orelse return error.MissingExpectedBlock];
        try std.testing.expectEqual(kind, node.kind);
        cursor = node.next_sibling;
    }
    try std.testing.expect(cursor == null);
}

test "CommonMark block quotes preserve lazy nested paragraph containment" {
    // 0.31.2 section 5.1, examples 232–233 and 250–251.
    const source = ">>> 第一行 🦤\r\n> 第二行\r\n>>第三行\r\n\r\n外部";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    var owner = parsed.nodes[0].first_child.?;
    for (0..3) |_| {
        try std.testing.expectEqual(Kind.block_quote, parsed.nodes[owner].kind);
        owner = parsed.nodes[owner].first_child.?;
    }
    try std.testing.expectEqual(Kind.paragraph, parsed.nodes[owner].kind);
    for (0..3) |line| try std.testing.expectEqual(owner, parsed.lines[line].block.?);
    try std.testing.expectEqualStrings("第二行", parsed.lines[1].visible.text(source));
    try std.testing.expectEqualStrings("第三行", parsed.lines[2].visible.text(source));
    try std.testing.expect(!parsed.lines[0].lazy_continuation);
    try std.testing.expect(parsed.lines[1].lazy_continuation);
    try std.testing.expect(parsed.lines[2].lazy_continuation);
    try std.testing.expectEqualStrings("> 第二行\r\n", parsed.lines[1].raw.text(source));

    try expectFlow("> # 标题\n> 内容\n省略\n> 显式\n", &.{.block_quote});
    try expectFlow("> 正文\n中间\n> 最后\n", &.{.block_quote});
    try expectFlow("> 正文\n\n外部\n", &.{ .block_quote, .paragraph });
    try expectFlow("> 正文\n>\n外部\n", &.{ .block_quote, .paragraph });
    try expectFlow("> # 标题\n外部\n> 仍有显式标记\n", &.{ .block_quote, .paragraph, .block_quote });
}

test "CommonMark list and quote opens only existing paragraph to lazy continuation" {
    // 0.31.2 section 5.2, examples 289 and 292: continuation may omit
    // indentation and one or more block quote markers at once.
    const source = "> 1. > 开头\r\n继续这里。\r\n> 2. 下一个\r\n\r\n外部";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const quote = parsed.nodes[0].first_child.?;
    const ordered = parsed.nodes[quote].first_child.?;
    const first_item = parsed.nodes[ordered].first_child.?;
    const nested_quote = parsed.nodes[first_item].first_child.?;
    const paragraph = parsed.nodes[nested_quote].first_child.?;
    try std.testing.expectEqual(Kind.block_quote, parsed.nodes[nested_quote].kind);
    try std.testing.expectEqual(Kind.paragraph, parsed.nodes[paragraph].kind);
    try std.testing.expectEqual(paragraph, parsed.lines[0].block.?);
    try std.testing.expectEqual(paragraph, parsed.lines[1].block.?);
    try std.testing.expectEqualStrings("继续这里。", parsed.lines[1].visible.text(source));
    try std.testing.expect(parsed.lines[1].lazy_continuation);
    const other_item = parsed.nodes[first_item].next_sibling.?;
    try std.testing.expectEqual(Kind.list_item, parsed.nodes[other_item].kind);
    try std.testing.expectEqualStrings("下一个", parsed.lines[2].visible.text(source));

    try expectFlow("1. 第一段\n省略缩进\n2. 第二个\n", &.{.ordered_list});
    try expectFlow("- # 项目标题\n没有打开的段落\n", &.{ .bullet_list, .paragraph });
    try expectFlow("- 段落\n\n不再是列表\n", &.{ .bullet_list, .paragraph });
    try expectFlow("> - 列表\n- 新的外层列表\n", &.{ .block_quote, .bullet_list });
}

test "omitted prefixes do not absorb fences, reference definitions, table rows, or setext markup" {
    // 0.31.2 section 4.3 (92–94) and 5.1 (234–238).
    try expectFlow("> 段落\n---\n", &.{ .block_quote, .thematic_break });
    try expectFlow("- 项目\n---\n", &.{ .bullet_list, .thematic_break });
    try expectFlow("> \x60\x60\x60\n> shell\n外部\n", &.{ .block_quote, .paragraph });
    try expectFlow(">     代码\n外部\n", &.{ .block_quote, .paragraph });
    try expectFlow("> <!--\n> 仍在注释\n外部\n", &.{ .block_quote, .paragraph });
    // An already valid definition is not a paragraph and cannot gain a
    // title from a lazy line. An incomplete "[a]:" instead remains prose.
    try expectFlow("> [a]: /doc\n\"外部标题\"\n", &.{ .block_quote, .paragraph });
    try expectFlow("> [a]:\n合法的段落续行\n", &.{.block_quote});
    try expectFlow("> 名字 | 数值\n> --- | ---\n不是表格的新行\n", &.{ .block_quote, .paragraph });
    const source = "> 行一\n行二\n===\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const quote = parsed.nodes[0].first_child.?;
    const paragraph = parsed.nodes[quote].first_child.?;
    try std.testing.expectEqual(Kind.paragraph, parsed.nodes[paragraph].kind);
    try std.testing.expectEqual(paragraph, parsed.lines[2].block.?);
    try std.testing.expectEqualStrings("===", parsed.lines[2].visible.text(source));
}

test "spanning Setext emphasis reuses one semantic node with native CRLF byte ranges" {
    // CommonMark 0.31.2 example 81 with a quote container and CJK text.
    const source = "> Foo *甲🦤\r\n> 乙*\r\n> ====\r\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const quote = parsed.nodes[0].first_child.?;
    const heading = parsed.nodes[quote].first_child.?;
    const first_text = parsed.nodes[heading].first_child.?;
    const emphasis = parsed.nodes[first_text].next_sibling.?;
    try std.testing.expectEqual(Kind.heading, parsed.nodes[heading].kind);
    try std.testing.expectEqual(Kind.emphasis, parsed.nodes[emphasis].kind);
    try std.testing.expectEqualStrings("*甲🦤\r\n> 乙*", parsed.nodes[emphasis].range.text(source));
    try std.testing.expectEqualStrings("*", parsed.nodes[emphasis].syntax.opening.?.text(source));
    try std.testing.expectEqualStrings("*", parsed.nodes[emphasis].syntax.closing.?.text(source));
    const following_break = parsed.nodes[parsed.nodes[emphasis].first_child.?].next_sibling.?;
    try std.testing.expectEqual(Kind.soft_break, parsed.nodes[following_break].kind);
    try std.testing.expectEqualStrings("\r\n", parsed.nodes[following_break].range.text(source));
    for (0..2) |i| {
        var iter = parsed.inlinesForLine(i);
        var found: usize = 0;
        while (iter.next()) |idx| {
            if (emphasis == idx) found += 1;
            const node = parsed.nodes[idx];
            try std.testing.expect(node.range.start < parsed.lines[i].raw.end);
            try std.testing.expect(node.range.end > parsed.lines[i].raw.start);
        }
        try std.testing.expectEqual(@as(usize, 1), found);
    }
    try std.testing.expectEqual(@as(usize, 0), parsed.inlinesForLine(2).count());
}

test "multiline code normalizes logical endings and ignores omitted structure bytes" {
    // CommonMark 0.31.2 examples 335–337.
    const source = "> \x60foo\r\n> bar  \r\n> baz\x60 and *visible\\\r\n> **inline** text*\r\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const quote = parsed.nodes[0].first_child.?;
    const paragraph = parsed.nodes[quote].first_child.?;
    const code = parsed.nodes[paragraph].first_child.?;
    const emphasis = parsed.nodes[parsed.nodes[code].next_sibling.?].next_sibling.?;
    try std.testing.expectEqual(Kind.inline_code, parsed.nodes[code].kind);
    try std.testing.expectEqualStrings("foo bar   baz", parsed.nodes[code].normalized_literal.?);
    try std.testing.expectEqualStrings("foo\r\n> bar  \r\n> baz", parsed.nodes[code].content.text(source));
    try std.testing.expectEqual(Kind.emphasis, parsed.nodes[emphasis].kind);
    const break_idx = parsed.nodes[parsed.nodes[emphasis].first_child.?].next_sibling.?;
    try std.testing.expectEqual(Kind.hard_break, parsed.nodes[break_idx].kind);
    try std.testing.expectEqualStrings("\\\r\n", parsed.nodes[break_idx].range.text(source));
    const strong = parsed.nodes[break_idx].next_sibling.?;
    try std.testing.expectEqual(Kind.strong, parsed.nodes[strong].kind);
}

test "multiline reference index and link target survive a sparse source projection" {
    const source = "> [说明\r\n> 以及例子][guide]\r\n\r\n[Guide]: /destination\r\n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    const link = parsed.references[0].node;
    try std.testing.expectEqualStrings("guide", parsed.references[0].label.text(source));
    try std.testing.expectEqualStrings("/destination", parsed.linkDestination(link).?.text(source));
    for (0..2) |i| {
        var it = parsed.inlinesForLine(i);
        try std.testing.expectEqual(link, it.next().?);
    }
}

test "long shared spans keep each physical line index sparse with a global limit" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(test_allocator);
    try source.appendSlice(test_allocator, "*首行\n");
    for (0..800) |_| try source.appendSlice(test_allocator, "emoji 🦤 and text\n");
    try source.appendSlice(test_allocator, "最后*\n");
    var parsed = try parse(test_allocator, source.items, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source.items);
    const last_line = parsed.lines.len - 2;
    var early = parsed.inlinesForLine(0);
    const semantic = early.next().?;
    try std.testing.expectEqual(Kind.emphasis, parsed.nodes[semantic].kind);
    var late = parsed.inlinesForLine(last_line);
    try std.testing.expectEqual(@as(usize, 2), late.count());
    try std.testing.expectEqual(semantic, late.next().?);
    try std.testing.expect(parsed.lines[last_line].inline_sparse != null);
    try std.testing.expectError(error.MarkdownProjectionLimit, parse(test_allocator, source.items, .{ .max_projection_indices = 16 }));
}

test "empty list entries still map to their structural owner for native editing commands" {
    const source = "- \n- [ ] \n- [x]  \n";
    var parsed = try parse(test_allocator, source, .{});
    defer parsed.deinit();
    try expectValidRanges(&parsed, source);
    for (0..3) |i| {
        const line = parsed.lines[i];
        try std.testing.expectEqual(Kind.list_item, parsed.nodes[line.block.?].kind);
        try std.testing.expect(line.role == .normal);
        try std.testing.expectEqual(@as(usize, 0), line.visible.len());
    }
    try std.testing.expectEqualStrings("[ ]", parsed.nodes[parsed.lines[1].block.?].task_marker.?.text(source));
    try std.testing.expect(parsed.nodes[parsed.lines[2].block.?].task_checked);
}

fn expectMathParts(formula: Formula, source: []const u8) !void {
    var logical: usize = 0;
    for (formula.parts) |part| {
        try std.testing.expectEqual(logical, part.logical.start);
        try std.testing.expectEqual(part.source.len(), part.logical.len());
        try std.testing.expectEqualStrings(part.logical.text(formula.expression), part.source.text(source));
        logical = part.logical.end;
    }
    try std.testing.expectEqual(formula.expression.len, logical);
    for (formula.math_nodes) |node| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(node.range.text(formula.expression)));
        try std.testing.expect(formula.sourceBoundary(node.range.start, false) != null);
        try std.testing.expect(formula.sourceBoundary(node.range.end, true) != null);
    }
}

test "notes math inline grammar protects links code raw HTML and ordinary prices" {
    const a = std.testing.allocator;
    const source = "前 $\\alpha+汉$ 和 \\(x^2\\)，价格 $12.50 与 $7，\\$x$，`$no$`。\r\n" ++
        "[链接 $not$](https://example.org/$target$ \"$title$\") 和 <https://example.org/$url$>。\r\n" ++
        "https://example.org/$auto$ <span data-x=\"$attribute$\">字</span> <!-- $comment$ -->\r\n" ++
        "价格 $7，然后 $x+1$。 临界 $x`$protected$` $c$ 尾。\r\n" ++
        "\r\n" ++
        "    $$\r\n" ++
        "    $indented$\r\n" ++
        "    $$\r\n" ++
        "\r\n```sh\r\n$$\r\n$code$\r\n$$\r\n```\r\n";
    var parsed = try parse(a, source, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 4), parsed.formulas.len);
    const first = parsed.formulas[0];
    const second = parsed.formulas[1];
    try std.testing.expectEqual(MathForm.inline_dollar, first.form);
    try std.testing.expectEqual(MathForm.inline_latex, second.form);
    try std.testing.expectEqual(Kind.math_inline, parsed.nodes[first.node].kind);
    try std.testing.expectEqualStrings("$\\alpha+汉$", parsed.nodes[first.node].range.text(source));
    try std.testing.expectEqualStrings("\\(x^2\\)", parsed.nodes[second.node].range.text(source));
    try std.testing.expectEqualStrings("\\(", parsed.nodes[second.node].syntax.opening.?.text(source));
    try std.testing.expectEqualStrings("\\)", parsed.nodes[second.node].syntax.closing.?.text(source));
    try std.testing.expectEqualStrings("\\alpha+汉", first.expression);
    try std.testing.expectEqualStrings("x+1", parsed.formulas[2].expression);
    try std.testing.expectEqualStrings("c", parsed.formulas[3].expression);
    try std.testing.expect(parsed.formulaAtNode(first.node) != null);
    try std.testing.expect(parsed.formulaAtNode(0) == null);
    try std.testing.expect(first.sourceBoundary(first.expression.len - 1, false) == null); // inside a CJK scalar
    for (parsed.formulas) |formula| try expectMathParts(formula, source);
    var retained_url = false;
    for (parsed.nodes) |node| if (node.destination) |destination| {
        if (std.mem.eql(u8, destination.text(source), "https://example.org/$target$")) retained_url = true;
    };
    try std.testing.expect(retained_url);
}

test "notes math multiline quote and list retain logical segments and real CRLF byte seams" {
    const a = std.testing.allocator;
    const source = "> - $$\r\n>   \\frac{a}{\r\n>   \\sqrt[3]{x}}\r\n>   $$\r\n\r\n" ++
        "> **读下面\r\n> $\\alpha+\\beta$**。\r\n\r\n" ++
        "\\[\r\n\\sum_{i=0}^{n}a_i\r\n\\]\r\n" ++
        "\r\n$$E=mc^2$$\r\n\r\n```math\r\nx^2+y^2\r\n```\r\n";
    var parsed = try parse(a, source, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 5), parsed.formulas.len);
    const nested = parsed.formulas[0];
    const block = parsed.nodes[nested.node];
    try std.testing.expectEqual(MathForm.block_dollar, nested.form);
    try std.testing.expectEqual(Kind.math_block, block.kind);
    try std.testing.expectEqual(Kind.list_item, parsed.nodes[block.parent.?].kind);
    try std.testing.expectEqualStrings("\\frac{a}{\r\n\\sqrt[3]{x}}", nested.expression);
    try std.testing.expectEqual(@as(usize, 2), nested.parts.len);
    try std.testing.expectEqualStrings("\\frac{a}{\r\n", nested.parts[0].source.text(source));
    try std.testing.expectEqualStrings("\\sqrt[3]{x}}", nested.parts[1].source.text(source));
    const seam = nested.parts[0].logical.end;
    try std.testing.expectEqual(nested.parts[0].source.end, nested.sourceBoundary(seam, true).?);
    try std.testing.expectEqual(nested.parts[1].source.start, nested.sourceBoundary(seam, false).?);
    try std.testing.expectEqualStrings(">   ", source[nested.sourceBoundary(seam, true).?..nested.sourceBoundary(seam, false).?]);
    try std.testing.expectEqual(.math_open, parsed.lines[0].role);
    try std.testing.expectEqual(.math_body, parsed.lines[1].role);
    try std.testing.expectEqual(.math_close, parsed.lines[3].role);
    const logical = parsed.formulas[1];
    try std.testing.expectEqual(MathForm.inline_dollar, logical.form);
    try std.testing.expectEqualStrings("$\\alpha+\\beta$", parsed.nodes[logical.node].range.text(source));
    try std.testing.expectEqualStrings("\\alpha+\\beta", logical.parts[0].source.text(source));
    var line_nodes = parsed.inlinesForLine(parsed.lineAt(parsed.nodes[logical.node].range.start).?);
    var found = false;
    while (line_nodes.next()) |id| found = found or id == logical.node;
    try std.testing.expect(found);
    try std.testing.expectEqual(MathForm.block_latex, parsed.formulas[2].form);
    try std.testing.expectEqualStrings("\\sum_{i=0}^{n}a_i", parsed.formulas[2].expression);
    try std.testing.expectEqualStrings("E=mc^2", parsed.formulas[3].expression);
    try std.testing.expectEqual(MathForm.fenced_math, parsed.formulas[4].form);
    try std.testing.expectEqual(Kind.fenced_code, parsed.nodes[parsed.formulas[4].node].kind);
    for (parsed.formulas) |formula| try expectMathParts(formula, source);
}

test "notes math invalid and inaccessible forms preserve source without taking later prose or markdown" {
    const a = std.testing.allocator;
    const source = "坏数学 \\(\\input{file}\\) 与 $\\unknown{_a_}$，以及 $x\r\ny$。\r\n\r\n" ++
        "$$\r\n\\write{文件}\r\n$$\r\n\r\n" ++
        "> $$\r\n> x^2\r\n\r\n不在引用内的 $$\r\n\r\n" ++
        "```math\r\n\\href{http://example.org}{x}\r\n```\r\n\r\n" ++
        "# 后面是 $x+1$\r\n";
    var parsed = try parse(a, source, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.formulas.len);
    try std.testing.expectEqualStrings("x+1", parsed.formulas[0].expression);
    try std.testing.expectEqual(Kind.heading, parsed.nodes[parsed.nodes[parsed.formulas[0].node].parent.?].kind);
    var raw_inline = false;
    var raw_block = false;
    var raw_fence = false;
    for (parsed.nodes) |node| switch (node.kind) {
        .text => if (std.mem.eql(u8, node.range.text(source), "\\(\\input{file}\\)")) {
            raw_inline = true;
        },
        .math_block => if (node.formula == null and std.mem.indexOf(u8, node.range.text(source), "\\write") != null) {
            raw_block = true;
        },
        .fenced_code => if (node.formula == null and std.mem.indexOf(u8, node.range.text(source), "\\href") != null) {
            raw_fence = true;
        },
        else => {},
    };
    try std.testing.expect(raw_inline and raw_block and raw_fence);
}

test "notes table key structure stays within resource budget for a full-size note" {
    const a = std.testing.allocator;
    const body = try a.alloc(u8, (Limits{}).max_bytes);
    defer a.free(body);
    @memset(body, 'p');
    const table = "\n\n| A | B |\n| --- | --- |\n| 中文 | cell |\n\n";
    for ([_]usize{ 0, body.len - table.len }) |start| {
        @memcpy(body[start..][0..table.len], table);
        const byte = start + std.mem.indexOf(u8, table, "中文").?;
        var structure = try tableKeyStructure(a, body, byte);
        defer structure.deinit();
        const row = structure.blockAt(byte) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(Kind.table_row, structure.nodes[row].kind);
        try std.testing.expect(structure.nodes.len < 12);
        @memset(body[start..][0..table.len], 'p');
    }
    // Lots of physical lines, not just one huge paragraph with a long tail.
    const line = "ordinary prose with a long word\n";
    for (0..(body.len - table.len) / line.len) |index| @memcpy(body[index * line.len ..][0..line.len], line);
    const start = body.len - table.len;
    @memcpy(body[start..][0..table.len], table);
    const byte = start + std.mem.indexOf(u8, table, "中文").?;
    var structure = try tableKeyStructure(a, body, byte);
    defer structure.deinit();
    const row = structure.blockAt(byte) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(Kind.table_row, structure.nodes[row].kind);
}

test "notes table key structure retains only neighbors in a very long table" {
    const a = std.testing.allocator;
    const header = "| First | Second |\n| --- | --- |\n";
    const row = "| 甲 | 乙 |\n";
    const rows = 64 * 1024;
    const body = try a.alloc(u8, header.len + row.len * rows);
    defer a.free(body);
    @memcpy(body[0..header.len], header);
    for (0..rows) |index| @memcpy(body[header.len + index * row.len ..][0..row.len], row);
    for ([_]usize{ 0, 16, rows / 2, rows - 1 }) |index| {
        const byte = header.len + index * row.len + "| ".len;
        var structure = try tableKeyStructure(a, body, byte);
        defer structure.deinit();
        const current = structure.blockAt(byte) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(Kind.table_row, structure.nodes[current].kind);
        try std.testing.expect(structure.nodes.len <= 18);
        const physical = structure.lineAt(byte).?;
        if (index != 0) try std.testing.expectEqual(Kind.table_row, structure.nodes[structure.lines[physical - 1].block.?].kind);
        if (index != rows - 1) try std.testing.expectEqual(Kind.table_row, structure.nodes[structure.lines[physical + 1].block.?].kind);
    }
}

test "notes math probes cannot crowd out unrelated Markdown parsing" {
    const a = std.testing.allocator;
    const bait: [12_000]u8 = @bitCast(@as([4000][3]u8, @splat("$7 ".*)));
    const source = "最先 $x$ 次项 $y$\n\n" ++ bait ++ "\n\n# **末尾标题**\n";
    var parsed = try parse(a, source, .{ .max_math_expressions = 1, .max_math_probe_steps = 64 });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.formulas.len);
    try std.testing.expectEqualStrings("x", parsed.formulas[0].expression);
    const heading = parsed.blockAt(std.mem.indexOf(u8, source, "# **").?).?;
    try std.testing.expectEqual(Kind.heading, parsed.nodes[heading].kind);
    try std.testing.expectEqual(Kind.strong, parsed.nodes[parsed.nodes[heading].first_child.?].kind);
}
